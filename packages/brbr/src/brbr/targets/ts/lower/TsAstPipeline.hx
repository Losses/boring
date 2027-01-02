package brbr.targets.ts.lower;

import bir.IrAst.IrExpr;
import bir.IrModule;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.EmitPlan.EmitPlanBuilder;
import brbr.pipeline.ModulePathResolver;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsDeclExt;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;
import brbr.targets.ts.ast.TsPrinterDecl;
import brbr.targets.ts.lower.TsLowerControlAndDecl.TsLowerCtx;
import brbr.targets.ts.ExternBindings;
import brbr.targets.ts.TsTestBinding;
import brbr.targets.ts.passes.TsAstPasses;
import haxe.ds.StringMap;

private typedef ExportedSymbol = {
	fullName:String,
	shortName:String,
	moduleName:String,
	pkgName:String,
	isValue:Bool,
	?isExtern:Bool
}

private typedef StaticMethodOwner = {
	className:String,
	moduleName:String,
	pkgName:String
}

private typedef SymbolIndex = {
	all:Array<ExportedSymbol>,
	byFullName:StringMap<ExportedSymbol>,
	byShortName:StringMap<Array<ExportedSymbol>>,
	collidingValueShortNames:Array<String>
}

private typedef CollectedImportRef = {
	moduleName:String,
	canonicalPath:String,
	name:String,
	alias:Null<String>,
	isValue:Bool
}

private typedef ImportCollectCtx = {
	selfModule:String,
	localDecls:StringMap<Bool>,
	symbols:SymbolIndex,
	aliasByName:StringMap<{sym:ExportedSymbol, alias:String}>,
	plan:EmitPlan,
	fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
	fromDir:String,
	runtimeSpec:String,
	testSpec:String,
	refs:Array<CollectedImportRef>,
	refMap:StringMap<CollectedImportRef>,
	externBindings:Null<ExternBindings>
}

/**
 * End-to-end TypeScript Target AST pipeline connecting `TsLowerType`,
 * `TsLowerExpr`, and `TsLowerControlAndDecl` through `TsAstPasses`,
 * deterministic cross-module import collection, and `TsPrinterDecl.printFile`.
 */
class TsAstPipeline {
	static final RUNTIME_VALUE_SYMBOLS:Array<String> = [
		"doubleToI64",
		"i64ToDouble",
		"floatToI32",
		"i32ToFloat",
		"FPHelper",
		"Int64",
		"boringParseInt",
		"boringParseFloat",
		"boringToString",
		"boringDeepFreeze",
		"boringCharCodeAt",
		"boringCreateEnum",
		"formatFloatRuntime",
		"readUnit",
		"StringBuf",
		"BytesBuffer",
		"dictKey",
		"__boring_array_remove",
		"setBoringCaptureStack",
		"getBoringCaptureStack",
		"_BoringErr",
		"boringCapture",
		"hex",
		"lpad",
		"isSpace",
		"compareSortedInts",
		"compareSortedStrings",
		"compareSortedKeys",
		"compareStrings",
		"mapBuilder",
		"setBuilder",
		"SortedTable",
		"boringSha256",
		"SortedMap",
		"SortedMapTable",
		"SortedMapTableBuilder",
		"SortedSetTable",
		"SortedSetTableBuilder",
		"StringTools",
		"Lambda",
		"UString",
		"Graphemes",
		"Bytes",
		"Sha256",
		"Fs",
		"Env",
		"Process",
		"withoutDirectory",
		"Test",
		"boringArgs",
		"boringExit",
		"boringPathNormalize",
		"boringPathDirname",
		"boringPathJoin",
		"UStringPlatform",
		"TestPlatform"
	];

	static final RUNTIME_TYPE_SYMBOLS:Array<String> = [
		"Int64Halves",
		"BoringResult",
		"SortedTableCompare",
		"ProcessEnv",
		"ProcessResult"
	];

	static final TS_BUILTIN_NAMES:Array<String> = [
		"Array",
		"ReadonlyArray",
		"Map",
		"Set",
		"WeakMap",
		"WeakSet",
		"Promise",
		"Date",
		"RegExp",
		"Error",
		"TypeError",
		"RangeError",
		"SyntaxError",
		"Uint8Array",
		"Int8Array",
		"Int16Array",
		"Int32Array",
		"Uint16Array",
		"Uint32Array",
		"Float32Array",
		"Float64Array",
		"ArrayBuffer",
		"DataView",
		"BigInt",
		"Symbol",
		"Object",
		"Function",
		"Number",
		"String",
		"Boolean",
		"Math",
		"JSON",
		"Reflect",
		"console",
		"process",
		"globalThis",
		"undefined",
		"null",
		"true",
		"false",
		"this",
		"super",
		"NaN",
		"Infinity",
		"parseInt",
		"parseFloat",
		"isNaN",
		"isFinite",
		"encodeURIComponent",
		"decodeURIComponent",
		"void",
		"never",
		"unknown",
		"any"
	];

	static var runtimeValueSet:Null<StringMap<Bool>> = null;
	static var runtimeTypeSet:Null<StringMap<Bool>> = null;
	static var tsBuiltinSet:Null<StringMap<Bool>> = null;

	static function isStdRuntimeExtern(cls:bir.IrAst.IrClassDecl):Bool {
		return cls.pack.length == 1 && cls.pack[0] == "std" && RUNTIME_VALUE_SYMBOLS.indexOf(cls.name) >= 0;
	}

	static function buildStringSet(items:Array<String>):StringMap<Bool> {
		var m = new StringMap<Bool>();
		var i = 0;
		while (i < items.length) {
			m.set(items[i], true);
			i = i + 1;
		}
		return m;
	}

	static function isRuntimeValue(name:String):Bool {
		if (runtimeValueSet == null) {
			runtimeValueSet = buildStringSet(RUNTIME_VALUE_SYMBOLS);
		}
		return runtimeValueSet.exists(name);
	}

	static function isRuntimeType(name:String):Bool {
		if (runtimeTypeSet == null) {
			runtimeTypeSet = buildStringSet(RUNTIME_TYPE_SYMBOLS);
		}
		return runtimeTypeSet.exists(name);
	}

	static function isTsBuiltin(name:String):Bool {
		if (tsBuiltinSet == null) {
			tsBuiltinSet = buildStringSet(TS_BUILTIN_NAMES);
		}
		return tsBuiltinSet.exists(name);
	}

	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan,
		?runtimeRelPath:String = "runtime.ts",
		?externBindings:ExternBindings
	):TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var files:Array<TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		var modules = view.program.modules;
		var symbols = buildSymbolIndex(view);
		var ctx = buildCtx(view, ownership);
		var i = 0;
		while (i < modules.length) {
			if (modules[i].name != "__extern__" && modules[i].name != "runtime.Graphemes") {
				files.push(lowerModuleWithIndex(modules[i], symbols, ctx, plan));
			}
			i = i + 1;
		}
		var helperSyms = collectEmittedHelperSymbols(files, symbols.all);
		if (helperSyms.length > symbols.all.length) {
			symbols = indexSymbols(helperSyms);
		}
		var staticOwners = collectStaticMethodOwners(files);
		var ifaceImpls = buildInterfaceImplMap(view);
		activeExternRenames = buildExternNativeRenames(view);
		var fi = 0;
		while (fi < files.length) {
			var rewritten = rewriteInterfaceInstanceOfFile(files[fi], ifaceImpls);
			var qualified = qualifyStaticCallsInFile(rewritten, staticOwners, symbols);
			files[fi] = attachImportsWithIndex(qualified, symbols, plan, runtimeRelPath, externBindings);
			fi = fi + 1;
		}
		activeExternRenames = null;
		return {
			target: TTTypeScript,
			files: files,
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
	}

	public static function lowerModule(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var symbols = buildSymbolIndex(view);
		var ctx = buildCtx(view, ownership);
		return lowerModuleWithIndex(mod, symbols, ctx, plan);
	}

	static function lowerModuleWithIndex(
		mod:IrModule,
		symbols:SymbolIndex,
		ctx:TsLowerCtx,
		plan:EmitPlan
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var aliases = computeModuleAliases(mod.name, symbols);
		TsLowerExpr.setActiveTypeAliases(aliases);
		var res = TsLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
		TsLowerExpr.setActiveTypeAliases([]);
		return res;
	}

	static function computeModuleAliases(
		selfModule:String,
		symbols:SymbolIndex
	):Array<{fullName:String, alias:String}> {
		var out:Array<{fullName:String, alias:String}> = [];
		var selfPkg = packageOfModule(selfModule);
		var ci = 0;
		while (ci < symbols.collidingValueShortNames.length) {
			var shortName = symbols.collidingValueShortNames[ci];
			var bucket = symbols.byShortName.get(shortName);
			if (bucket != null) {
				var selfCount = 0;
				var selfPkgCount = 0;
				var bi = 0;
				while (bi < bucket.length) {
					var o = bucket[bi];
					if (o.isValue) {
						if (o.moduleName == selfModule) {
							selfCount = selfCount + 1;
						}
						if (o.pkgName == selfPkg) {
							selfPkgCount = selfPkgCount + 1;
						}
					}
					bi = bi + 1;
				}
				var seenExternal = 0;
				bi = 0;
				while (bi < bucket.length) {
					var s = bucket[bi];
					if (s.isValue && s.moduleName != selfModule) {
						var hasCollision = selfCount > 0 || (selfPkgCount > 0 && s.pkgName != selfPkg) || seenExternal > 0;
						if (hasCollision) {
							var alias = s.fullName.split(".").join("_");
							out.push({fullName: s.fullName, alias: alias});
						}
						seenExternal = seenExternal + 1;
					}
					bi = bi + 1;
				}
			}
			ci = ci + 1;
		}
		return out;
	}

	static function packageOfModule(modName:String):String {
		var idx = modName.lastIndexOf(".");
		return idx >= 0 ? modName.substr(0, idx) : "";
	}

	public static function optimizeProgram(
		prog:TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>
	):TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		return TsAstPasses.run(prog);
	}

	public static function optimizeFile(
		file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		return TsAstPasses.runFile(file);
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):String {
		var symbols = buildSymbolIndex(view);
		var ctx = buildCtx(view, ownership);
		var lowered = lowerModuleWithIndex(mod, symbols, ctx, plan);
		var optimized = optimizeFile(lowered);
		var rewritten = rewriteInterfaceInstanceOfFile(optimized, buildInterfaceImplMap(view));
		var withImports = attachImportsWithIndex(rewritten, symbols, plan, "runtime.ts");
		return TsPrinterDecl.printFile(withImports);
	}

	public static function buildCtx(
		view:IrView,
		ownership:SymbolOwnershipTable
	):TsLowerCtx {
		var typeLowerer = new TsLowerType(view, ownership);
		var lowerTypeFn:IrType->TType<TsTyExt> = function(t:IrType):TType<TsTyExt> {
			return typeLowerer.lowerType(t);
		};
		var ctx:TsLowerCtx = null;
		var lowerBlockStmtsFn:IrExpr->Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = function(e:IrExpr):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
			return TsLowerControlAndDecl.lowerBlockStmts(e, ctx);
		};
		var lowerExprFn:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt> = null;
		lowerExprFn = function(e:IrExpr):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
			return TsLowerExpr.lower(e, lowerExprFn, lowerTypeFn, ownership, lowerBlockStmtsFn, view);
		};
		ctx = {
			lowerType: lowerTypeFn,
			lowerExpr: lowerExprFn,
			lowerBlockStmts: lowerBlockStmtsFn,
			ownership: ownership,
			view: view
		};
		return ctx;
	}

	/**
	 * Collects all cross-module and runtime imports referenced by a lowered
	 * `TFile` and attaches them deterministically using
	 * `ModulePathResolver.relativeImport`.
	 */
	public static function attachImports(
		file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		runtimeRelPath:String
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		return attachImportsWithIndex(file, indexSymbols(symbols), plan, runtimeRelPath);
	}

	static function attachImportsWithIndex(
		file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		symbols:SymbolIndex,
		plan:EmitPlan,
		runtimeRelPath:String,
		?externBindings:ExternBindings
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var localDecls = new StringMap<Bool>();
		var i = 0;
		while (i < file.decls.length) {
			collectLocalDeclNames(file.decls[i], localDecls);
			i = i + 1;
		}

		var refs:Array<CollectedImportRef> = [];
		var refMap = new StringMap<CollectedImportRef>();
		var aliasList = computeModuleAliases(file.moduleName, symbols);
		var aliasByName = new StringMap<{sym:ExportedSymbol, alias:String}>();
		var ai = 0;
		while (ai < aliasList.length) {
			var asym = symbols.byFullName.get(aliasList[ai].fullName);
			if (asym != null && asym.moduleName != file.moduleName && asym.isValue) {
				aliasByName.set(aliasList[ai].alias, {sym: asym, alias: aliasList[ai].alias});
			}
			ai = ai + 1;
		}

		var fromRoute = EmitPlanBuilder.routeFor(plan, file.moduleName);
		var fromAbs = fromRoute != null
			? fromRoute.canonicalAbsPath
			: ModulePathResolver.canonicalize(plan.rootOutDir, file.outputPath);
		var fromDir = ModulePathResolver.dirname(fromAbs);
		var runtimeAbs = ModulePathResolver.canonicalize(plan.rootOutDir, runtimeRelPath);
		var runtimeSpec = ModulePathResolver.relativeFromTo(fromDir, runtimeAbs);
		var testRelPath = StringTools.endsWith(runtimeRelPath, "/runtime.ts")
			? runtimeRelPath.substr(0, runtimeRelPath.length - "runtime.ts".length) + "test.ts"
			: "test.ts";
		var testAbs = ModulePathResolver.canonicalize(plan.rootOutDir, testRelPath);
		var testSpec = ModulePathResolver.relativeFromTo(fromDir, testAbs);

		var ictx:ImportCollectCtx = {
			selfModule: file.moduleName,
			localDecls: localDecls,
			symbols: symbols,
			aliasByName: aliasByName,
			plan: plan,
			fromRoute: fromRoute,
			fromDir: fromDir,
			runtimeSpec: runtimeSpec,
			testSpec: testSpec,
			refs: refs,
			refMap: refMap,
			externBindings: externBindings
		};

		var di = 0;
		while (di < file.decls.length) {
			collectDeclRefs(file.decls[di], ictx);
			di = di + 1;
		}

		var imports:Array<TImport> = [];
		var ri = 0;
		while (ri < file.imports.length) {
			imports.push(file.imports[ri]);
			ri = ri + 1;
		}

		// Group refs by canonicalPath in O(R), separating value vs type-only imports.
		var pathSet = new StringMap<Bool>();
		var paths:Array<String> = [];
		var byPath = new StringMap<Array<CollectedImportRef>>();
		var k = 0;
		while (k < refs.length) {
			var ref = refs[k];
			var p = ref.canonicalPath;
			if (!pathSet.exists(p)) {
				pathSet.set(p, true);
				paths.push(p);
				byPath.set(p, [ref]);
			} else {
				byPath.get(p).push(ref);
			}
			k = k + 1;
		}
		sortStrings(paths);

		var pi = 0;
		while (pi < paths.length) {
			var p = paths[pi];
			var group = byPath.get(p);
			var valueItems:Array<TImportItem> = [];
			var typeItems:Array<TImportItem> = [];
			var valuePlainNames = new StringMap<Bool>();
			if (group != null) {
				var r = 0;
				while (r < group.length) {
					var ref = group[r];
					if (ref.isValue) {
						addUniqueImportItem(valueItems, ref.name, ref.alias);
						if (ref.alias == null) {
							valuePlainNames.set(ref.name, true);
						}
					} else {
						addUniqueImportItem(typeItems, ref.name, ref.alias);
					}
					r = r + 1;
				}
			}
			// Remove any type-only item that is already imported as a value.
			var filteredTypeItems:Array<TImportItem> = [];
			var ti = 0;
			while (ti < typeItems.length) {
				var item = typeItems[ti];
				if (!(item.alias == null && valuePlainNames.exists(item.name))) {
					filteredTypeItems.push(item);
				}
				ti = ti + 1;
			}
			if (valueItems.length > 0) {
				sortImportItems(valueItems);
				imports.push({
					canonicalPath: p,
					kind: TIKNamed(valueItems),
					sortKey: p,
					isTestOnly: false
				});
			}
			if (filteredTypeItems.length > 0) {
				sortImportItems(filteredTypeItems);
				imports.push({
					canonicalPath: p,
					kind: TIKTypeOnly(filteredTypeItems),
					sortKey: p,
					isTestOnly: false
				});
			}
			pi = pi + 1;
		}

		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: imports,
			requiredHelpers: file.requiredHelpers,
			decls: file.decls
		};
	}

	static function collectEmittedHelperSymbols(
		files:Array<TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>>,
		baseSymbols:Array<ExportedSymbol>
	):Array<ExportedSymbol> {
		var out = baseSymbols.copy();
		var fi = 0;
		while (fi < files.length) {
			var f = files[fi];
			var pkgName = packageOfModule(f.moduleName);
			var di = 0;
			while (di < f.decls.length) {
				switch (f.decls[di]) {
					case DExt(TDRuntimeHelperDecl(helperKey, _)):
						if (StringTools.startsWith(helperKey, "compare:")) {
							var name = "compare" + helperKey.substr(8);
							out.push({
								fullName: f.moduleName + "." + name,
								shortName: name,
								moduleName: f.moduleName,
								pkgName: pkgName,
								isValue: true
							});
						}
					case _:
				}
				di = di + 1;
			}
			fi = fi + 1;
		}
		return out;
	}

	static function indexSymbols(list:Array<ExportedSymbol>):SymbolIndex {
		var byFullName = new StringMap<ExportedSymbol>();
		var byShortName = new StringMap<Array<ExportedSymbol>>();
		var valueModsByShort = new StringMap<String>();
		var collidingSet = new StringMap<Bool>();
		var collidingValueShortNames:Array<String> = [];

		var i = 0;
		while (i < list.length) {
			var sym = list[i];
			if (!byFullName.exists(sym.fullName)) {
				byFullName.set(sym.fullName, sym);
			}
			var bucket = byShortName.get(sym.shortName);
			if (bucket == null) {
				bucket = [sym];
				byShortName.set(sym.shortName, bucket);
			} else {
				bucket.push(sym);
			}
			if (sym.isValue) {
				var firstMod = valueModsByShort.get(sym.shortName);
				if (firstMod == null) {
					valueModsByShort.set(sym.shortName, sym.moduleName);
				} else if (firstMod != sym.moduleName && !collidingSet.exists(sym.shortName)) {
					collidingSet.set(sym.shortName, true);
					collidingValueShortNames.push(sym.shortName);
				}
			}
			i = i + 1;
		}

		return {
			all: list,
			byFullName: byFullName,
			byShortName: byShortName,
			collidingValueShortNames: collidingValueShortNames
		};
	}

	static function buildSymbolIndex(view:IrView):SymbolIndex {
		var out:Array<ExportedSymbol> = [];
		var modules = view.program.modules;
		var mi = 0;
		while (mi < modules.length) {
			var mod = modules[mi];
			if (mod.name == "__extern__" || mod.name == "runtime.Graphemes") {
				mi = mi + 1;
				continue;
			}
			var modPkg = packageOfModule(mod.name);
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN) && !TsTestBinding.isTestExtern(cls) && !isStdRuntimeExtern(cls)) {
							var refName = ExternBindings.referenceName(cls);
							out.push({
								fullName: cls.fullName,
								shortName: refName,
								moduleName: mod.name,
								pkgName: modPkg,
								isValue: true,
								isExtern: true
							});
						} else {
							if (cls.classKind == CKTopLevel) {
								var si = 0;
								while (si < cls.statics.length) {
									var sf = cls.statics[si];
									if (!sf.isExtern) {
										out.push({
											fullName: cls.fullName + "." + sf.name,
											shortName: sf.name,
											moduleName: mod.name,
											pkgName: modPkg,
											isValue: true
										});
									}
									si = si + 1;
								}
							} else {
								out.push({
									fullName: cls.fullName,
									shortName: cls.name,
									moduleName: mod.name,
									pkgName: modPkg,
									isValue: true
								});
							}
						}
					case IDInterface(iface):
						if (!IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
							out.push({
								fullName: iface.fullName,
								shortName: iface.name,
								moduleName: mod.name,
								pkgName: modPkg,
								isValue: false
							});
						}
					case IDEnum(en):
						if (!IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.EXTERN)) {
							out.push({
								fullName: en.fullName,
								shortName: en.name,
								moduleName: mod.name,
								pkgName: modPkg,
								isValue: en.ctors.length > 0
							});
						}
					case IDTypedef(def):
						if (!IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.EXTERN)) {
							out.push({
								fullName: def.fullName,
								shortName: def.name,
								moduleName: mod.name,
								pkgName: modPkg,
								isValue: false
							});
						}
					case IDAbstract(abs):
						if (!IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
							out.push({
								fullName: abs.fullName,
								shortName: abs.name,
								moduleName: mod.name,
								pkgName: modPkg,
								isValue: false
							});
							out.push({
								fullName: abs.fullName + "_Impl_",
								shortName: abs.name + "_Impl_",
								moduleName: mod.name,
								pkgName: modPkg,
								isValue: true
							});
						}
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return indexSymbols(out);
	}

	static function collectLocalDeclNames(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		out:StringMap<Bool>
	):Void {
		switch (decl) {
			case DClass(c): out.set(c.name, true);
			case DInterface(i): out.set(i.name, true);
			case DEnum(e): out.set(e.name, true);
			case DFunc(fn): out.set(fn.name, true);
			case DConst(f): out.set(f.name, true);
			case DTypeAlias(name, _, _, _, _): out.set(name, true);
			case DTestSuite(name, _, _, _, _): out.set(name, true);
			case DExt(ext):
				switch (ext) {
					case TDExportModifier(_, inner): collectLocalDeclNames(inner, out);
					case TDTypeAliasExport(name, _, _): out.set(name, true);
					case TDTaggedUnionDecl(name, _, _): out.set(name, true);
					case TDGenericEnumCompanion(name, _, _): out.set(name, true);
					case TDRuntimeHelperDecl(_, _), TDExternBinding(_, _, _):
				}
		}
	}

	static function recordTypeRef(
		fullName:String,
		localName:String,
		ictx:ImportCollectCtx
	):Void {
		if (ictx.localDecls.exists(localName) || isTsBuiltin(localName)) {
			return;
		}
		if (isRuntimeType(localName)) {
			addRef(ictx, "__runtime__", ictx.runtimeSpec, localName, false);
			return;
		}
		if (isRuntimeValue(localName)) {
			addRef(ictx, "__runtime__", ictx.runtimeSpec, localName, true);
			return;
		}
		if (fullName == "std.FsError" || localName == "FsError") {
			var fsRoute = EmitPlanBuilder.routeFor(ictx.plan, "std.FsError");
			var spec = (ictx.fromRoute != null && fsRoute != null)
				? ModulePathResolver.relativeImport(ictx.fromRoute, fsRoute)
				: ModulePathResolver.relativeFromTo(ictx.fromDir, ModulePathResolver.canonicalize(ictx.plan.rootOutDir, "std/FsError.ts"));
			addRef(ictx, "std.FsError", spec, "FsError", false);
			return;
		}
		if (fullName == "std.UStringFault" || localName == "UStringFault") {
			var uRoute = EmitPlanBuilder.routeFor(ictx.plan, "std.UStringFault");
			var spec = (ictx.fromRoute != null && uRoute != null)
				? ModulePathResolver.relativeImport(ictx.fromRoute, uRoute)
				: ModulePathResolver.relativeFromTo(ictx.fromDir, ModulePathResolver.canonicalize(ictx.plan.rootOutDir, "std/UStringFault.ts"));
			addRef(ictx, "std.UStringFault", spec, "UStringFault", false);
			return;
		}
		var sym = findSymbol(ictx.symbols, fullName, localName);
		if (sym == null || sym.moduleName == ictx.selfModule) {
			return;
		}
		var targetRoute = EmitPlanBuilder.routeFor(ictx.plan, sym.moduleName);
		if (targetRoute == null) {
			return;
		}
		var spec = ictx.fromRoute != null
			? ModulePathResolver.relativeImport(ictx.fromRoute, targetRoute)
			: ModulePathResolver.relativeFromTo(ictx.fromDir, targetRoute.canonicalAbsPath);
		addRef(ictx, sym.moduleName, spec, sym.shortName, false);
	}

	static function recordValueRef(
		name:String,
		ictx:ImportCollectCtx
	):Void {
		if (name.length == 0 || ictx.localDecls.exists(name) || isTsBuiltin(name)) {
			return;
		}
		if (name == "Test") {
			addRef(ictx, "__runtime_test__", ictx.testSpec, name, true);
			return;
		}
		if (isRuntimeValue(name)) {
			addRef(ictx, "__runtime__", ictx.runtimeSpec, name, true);
			return;
		}
		var aliasEntry = ictx.aliasByName.get(name);
		if (aliasEntry != null) {
			var asym = aliasEntry.sym;
			var aTargetRoute = EmitPlanBuilder.routeFor(ictx.plan, asym.moduleName);
			if (aTargetRoute != null) {
				var aSpec = ictx.fromRoute != null
					? ModulePathResolver.relativeImport(ictx.fromRoute, aTargetRoute)
					: ModulePathResolver.relativeFromTo(ictx.fromDir, aTargetRoute.canonicalAbsPath);
				addRef(ictx, asym.moduleName, aSpec, asym.shortName, true, aliasEntry.alias);
				if (asym.isExtern == true && ictx.externBindings != null) {
					ictx.externBindings.note(asym.moduleName, asym.shortName);
				}
				return;
			}
		}
		var sym = findSymbolByShortName(ictx.symbols, name, ictx.selfModule);
		if (sym == null || sym.moduleName == ictx.selfModule || !sym.isValue) {
			return;
		}
		var targetRoute = EmitPlanBuilder.routeFor(ictx.plan, sym.moduleName);
		if (targetRoute == null) {
			return;
		}
		var spec = ictx.fromRoute != null
			? ModulePathResolver.relativeImport(ictx.fromRoute, targetRoute)
			: ModulePathResolver.relativeFromTo(ictx.fromDir, targetRoute.canonicalAbsPath);
		addRef(ictx, sym.moduleName, spec, sym.shortName, true);
		if (sym.isExtern == true && ictx.externBindings != null) {
			ictx.externBindings.note(sym.moduleName, sym.shortName);
		}
	}

	static function collectDeclRefs(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		ictx:ImportCollectCtx
	):Void {
		switch (decl) {
			case DClass(c):
				var tparams:Array<String> = [];
				collectTypeParamListRefs(c.typeParams, tparams, ictx);
				if (c.superType != null) {
					collectTypeRefs(c.superType, tparams, ictx);
					switch (c.superType) {
						case TTyNamed(_, localName, _):
							if (!containsString(tparams, localName)) {
								recordValueRef(localName, ictx);
							}
						case _:
					}
				}
				for (iface in c.interfaces) {
					collectTypeRefs(iface, tparams, ictx);
				}
				for (f in c.statics) {
					collectFieldRefs(f, tparams, ictx);
				}
				for (f in c.fields) {
					collectFieldRefs(f, tparams, ictx);
				}
				if (c.ctor != null) {
					collectFuncRefs(c.ctor, tparams, ictx);
				}
				for (m in c.staticMethods) {
					collectFuncRefs(m, tparams, ictx);
				}
				for (m in c.methods) {
					collectFuncRefs(m, tparams, ictx);
				}
			case DInterface(i):
				var tparams:Array<String> = [];
				collectTypeParamListRefs(i.typeParams, tparams, ictx);
				for (si in i.superInterfaces) {
					collectTypeRefs(si, tparams, ictx);
				}
				for (f in i.fields) {
					collectTypeRefs(f.ty, tparams, ictx);
				}
				for (m in i.methods) {
					collectFuncRefs(m, tparams, ictx);
				}
			case DEnum(en):
				var tparams:Array<String> = [];
				collectTypeParamListRefs(en.typeParams, tparams, ictx);
				for (v in en.variants) {
					for (f in v.fields) {
						collectTypeRefs(f.ty, tparams, ictx);
					}
				}
			case DFunc(fn):
				collectFuncRefs(fn, [], ictx);
			case DConst(f):
				collectFieldRefs(f, [], ictx);
			case DTypeAlias(_, _, typeParams, target, _):
				var tparams:Array<String> = [];
				collectTypeParamListRefs(typeParams, tparams, ictx);
				collectTypeRefs(target, tparams, ictx);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in staticHelpers) {
					collectFuncRefs(h, [], ictx);
				}
				for (h in helpers) {
					collectFuncRefs(h, [], ictx);
				}
				for (tc in cases) {
					collectStmtListRefs(tc.body, [], ictx);
				}
			case DExt(ext):
				switch (ext) {
					case TDExportModifier(_, inner):
						collectDeclRefs(inner, ictx);
					case TDTypeAliasExport(_, typeParams, target):
						var tparams:Array<String> = [];
						collectTypeParamListRefs(typeParams, tparams, ictx);
						collectTypeRefs(target, tparams, ictx);
					case TDTaggedUnionDecl(_, typeParams, variants):
						var tparams:Array<String> = [];
						collectTypeParamListRefs(typeParams, tparams, ictx);
						for (v in variants) {
							for (f in v.fields) {
								collectTypeRefs(f.ty, tparams, ictx);
							}
						}
					case TDGenericEnumCompanion(_, typeParams, variants):
						var tparams:Array<String> = [];
						collectTypeParamListRefs(typeParams, tparams, ictx);
						for (v in variants) {
							for (f in v.fields) {
								collectTypeRefs(f.ty, tparams, ictx);
							}
						}
					case TDRuntimeHelperDecl(_, _), TDExternBinding(_, _, _):
				}
		}
	}

	static function collectTypeParamListRefs(
		params:Array<TTypeParam<TsTyExt>>,
		tparamsOut:Array<String>,
		ictx:ImportCollectCtx
	):Void {
		for (p in params) {
			addUniqueString(tparamsOut, p.name);
		}
		for (p in params) {
			for (b in p.bounds) {
				collectTypeRefs(b, tparamsOut, ictx);
			}
		}
	}

	static function collectFieldRefs(
		field:TField<TsStmtExt, TsExprExt, TsTyExt>,
		tparams:Array<String>,
		ictx:ImportCollectCtx
	):Void {
		collectTypeRefs(field.ty, tparams, ictx);
		if (field.init != null) {
			collectExprRefs(field.init, tparams, ictx);
		}
	}

	static function collectFuncRefs(
		fn:TFunc<TsStmtExt, TsExprExt, TsTyExt>,
		outerTParams:Array<String>,
		ictx:ImportCollectCtx
	):Void {
		var tparams = outerTParams.copy();
		collectTypeParamListRefs(fn.typeParams, tparams, ictx);
		for (p in fn.params) {
			collectTypeRefs(p.ty, tparams, ictx);
		}
		collectTypeRefs(fn.retType, tparams, ictx);
		if (fn.body != null) {
			collectStmtListRefs(fn.body, tparams, ictx);
		}
	}

	static function collectTypeRefs(
		ty:TType<TsTyExt>,
		tparams:Array<String>,
		ictx:ImportCollectCtx
	):Void {
		switch (ty) {
			case TTyScalar(_) | TTyFloat(_, _) | TTyParam(_):
			case TTyNamed(fullName, localName, args):
				if (!containsString(tparams, localName)) {
					recordTypeRef(fullName, localName, ictx);
				}
				for (a in args) {
					collectTypeRefs(a, tparams, ictx);
				}
			case TTyNullable(inner) | TTyArray(inner, _):
				collectTypeRefs(inner, tparams, ictx);
			case TTyTuple(elems):
				for (e in elems) {
					collectTypeRefs(e, tparams, ictx);
				}
			case TTyFn(params, ret):
				for (p in params) {
					collectTypeRefs(p.ty, tparams, ictx);
				}
				collectTypeRefs(ret, tparams, ictx);
			case TTyResult(ok, err):
				addRef(ictx, "__runtime__", ictx.runtimeSpec, "BoringResult", false);
				collectTypeRefs(ok, tparams, ictx);
				collectTypeRefs(err, tparams, ictx);
			case TTyExt(ext):
				switch (ext) {
					case TTUnion(members) | TTIntersection(members):
						for (m in members) {
							collectTypeRefs(m, tparams, ictx);
						}
					case TTReadonly(inner):
						collectTypeRefs(inner, tparams, ictx);
					case TTRecordType(fields):
						for (f in fields) {
							collectTypeRefs(f.ty, tparams, ictx);
						}
					case TTLiteralStr(_) | TTUnknown | TTVoid:
				}
		}
	}

	static function collectStmtListRefs(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		tparams:Array<String>,
		ictx:ImportCollectCtx
	):Void {
		for (s in stmts) {
			collectStmtRefs(s, tparams, ictx);
		}
	}

	static function collectStmtRefs(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		tparams:Array<String>,
		ictx:ImportCollectCtx
	):Void {
		switch (stmt) {
			case SLocal(_, ty, _, init, _):
				if (ty != null) {
					collectTypeRefs(ty, tparams, ictx);
				}
				if (init != null) {
					collectExprRefs(init, tparams, ictx);
				}
			case SAssign(target, _, value, _):
				collectExprRefs(target, tparams, ictx);
				collectExprRefs(value, tparams, ictx);
			case SExpr(expr, _):
				collectExprRefs(expr, tparams, ictx);
			case SIf(cond, thenBranch, elseBranch, _):
				collectExprRefs(cond, tparams, ictx);
				collectStmtListRefs(thenBranch, tparams, ictx);
				if (elseBranch != null) {
					collectStmtListRefs(elseBranch, tparams, ictx);
				}
			case SWhile(cond, body, _):
				collectExprRefs(cond, tparams, ictx);
				collectStmtListRefs(body, tparams, ictx);
			case SDoWhile(body, cond, _):
				collectStmtListRefs(body, tparams, ictx);
				collectExprRefs(cond, tparams, ictx);
			case SForIter(_, iter, body, _):
				collectExprRefs(iter, tparams, ictx);
				collectStmtListRefs(body, tparams, ictx);
			case SForRange(_, start, end, _, body, _):
				collectExprRefs(start, tparams, ictx);
				collectExprRefs(end, tparams, ictx);
				collectStmtListRefs(body, tparams, ictx);
			case SSwitch(subject, arms, defaultArm, _):
				collectExprRefs(subject, tparams, ictx);
				for (arm in arms) {
					if (arm.guard != null) {
						collectExprRefs(arm.guard, tparams, ictx);
					}
					collectStmtListRefs(arm.body, tparams, ictx);
				}
				if (defaultArm != null) {
					collectStmtListRefs(defaultArm, tparams, ictx);
				}
			case STryCatch(tryBody, _, catchType, catchBody, finallyBody, _):
				collectStmtListRefs(tryBody, tparams, ictx);
				if (catchType != null) {
					collectTypeRefs(catchType, tparams, ictx);
				}
				collectStmtListRefs(catchBody, tparams, ictx);
				if (finallyBody != null) {
					collectStmtListRefs(finallyBody, tparams, ictx);
				}
			case SReturn(value, _):
				if (value != null) {
					collectExprRefs(value, tparams, ictx);
				}
			case SThrow(value, _):
				collectExprRefs(value, tparams, ictx);
			case SBreak(_) | SContinue(_) | SComment(_):
			case SBlock(stmts, _):
				collectStmtListRefs(stmts, tparams, ictx);
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(_, init):
						collectExprRefs(init, tparams, ictx);
					case TSTaggedUnionSwitch(subject, _, cases, defaultBody):
						collectExprRefs(subject, tparams, ictx);
						for (c in cases) {
							collectStmtListRefs(c.body, tparams, ictx);
						}
						if (defaultBody != null) {
							collectStmtListRefs(defaultBody, tparams, ictx);
						}
					case TSForOf(_, iter, body):
						collectExprRefs(iter, tparams, ictx);
						collectStmtListRefs(body, tparams, ictx);
					case TSStringBufReturnThread(_, callExpr):
						collectExprRefs(callExpr, tparams, ictx);
					case TSLabeledLoop(_, loop):
						collectStmtRefs(loop, tparams, ictx);
					case TSLabeledBreak(_):
				}
		}
	}

	static function collectExprRefs(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		tparams:Array<String>,
		ictx:ImportCollectCtx
	):Void {
		switch (expr.kind) {
			case ELit(_):
			case EIdent(name):
				recordValueRef(name, ictx);
			case EQualifiedIdent(qualifier, _):
				recordValueRef(qualifier, ictx);
			case EField(recv, _):
				collectExprRefs(recv, tparams, ictx);
			case EIndex(recv, index):
				collectExprRefs(recv, tparams, ictx);
				collectExprRefs(index, tparams, ictx);
			case ECall(target, args):
				switch (target) {
					case TCTFreeFunc(name, _):
						recordValueRef(name, ictx);
					case TCTMethod(recv, _):
						collectExprRefs(recv, tparams, ictx);
					case TCTStaticMethod(typeName, _):
						recordValueRef(typeName, ictx);
					case TCTClosure(callee):
						collectExprRefs(callee, tparams, ictx);
					case TCTNew(typeName, typeArgs):
						recordValueRef(typeName, ictx);
						for (ta in typeArgs) {
							collectTypeRefs(ta, tparams, ictx);
						}
				}
				for (a in args) {
					collectExprRefs(a, tparams, ictx);
				}
			case EUnary(_, operand):
				collectExprRefs(operand, tparams, ictx);
			case EBinary(_, left, right):
				collectExprRefs(left, tparams, ictx);
				collectExprRefs(right, tparams, ictx);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) {
					collectExprRefs(el, tparams, ictx);
				}
			case ERecordLit(_, fields):
				for (f in fields) {
					collectExprRefs(f.value, tparams, ictx);
				}
			case ECond(cond, thenExpr, elseExpr):
				collectExprRefs(cond, tparams, ictx);
				collectExprRefs(thenExpr, tparams, ictx);
				collectExprRefs(elseExpr, tparams, ictx);
			case ECast(inner, targetType, _):
				collectExprRefs(inner, tparams, ictx);
				collectTypeRefs(targetType, tparams, ictx);
			case ELambda(params, retType, body):
				for (p in params) {
					collectTypeRefs(p.ty, tparams, ictx);
				}
				collectTypeRefs(retType, tparams, ictx);
				switch (body) {
					case TLBExpr(e):
						collectExprRefs(e, tparams, ictx);
					case TLBBlock(stmts):
						collectStmtListRefs(stmts, tparams, ictx);
				}
			case EBlockExpr(stmts, tail):
				collectStmtListRefs(stmts, tparams, ictx);
				if (tail != null) {
					collectExprRefs(tail, tparams, ictx);
				}
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner) | TETypeof(inner) | TEMathFround(inner) | TEIncDec(inner, _, _) | TERelNullEq(inner, _):
						collectExprRefs(inner, tparams, ictx);
					case TEInstanceOf(left, right):
						collectExprRefs(left, tparams, ictx);
						collectExprRefs(right, tparams, ictx);
					case TEInlineObjectLit(fields):
						for (f in fields) {
							collectExprRefs(f.value, tparams, ictx);
						}
					case TERuntimeHelperCall(helperKey, args):
						if (isRuntimeValue(helperKey)) {
							addRef(ictx, "__runtime__", ictx.runtimeSpec, helperKey, true);
						}
						for (a in args) {
							collectExprRefs(a, tparams, ictx);
						}
					case TEOptionalChain(recv, _):
						collectExprRefs(recv, tparams, ictx);
					case TENullishCoalesce(left, right) | TEStrictEq(left, right, _):
						collectExprRefs(left, tparams, ictx);
						collectExprRefs(right, tparams, ictx);
					case TETemplateLit(_, exprs):
						for (e in exprs) {
							collectExprRefs(e, tparams, ictx);
						}
				}
		}
	}

	static function findSymbol(symbols:SymbolIndex, fullName:String, shortName:String):Null<ExportedSymbol> {
		var exact = symbols.byFullName.get(fullName);
		if (exact != null) {
			return exact;
		}
		return findSymbolByShortName(symbols, shortName);
	}

	static function findSymbolByShortName(
		symbols:SymbolIndex,
		shortName:String,
		?selfModule:String
	):Null<ExportedSymbol> {
		var bucket = symbols.byShortName.get(shortName);
		if (bucket == null || bucket.length == 0) {
			return null;
		}
		if (selfModule != null) {
			var dot = selfModule.lastIndexOf(".");
			if (dot > 0) {
				var selfPkg = selfModule.substr(0, dot + 1);
				var i = 0;
				while (i < bucket.length) {
					if (StringTools.startsWith(bucket[i].moduleName, selfPkg)) {
						return bucket[i];
					}
					i = i + 1;
				}
			}
		}
		return bucket[0];
	}

	static function addRef(
		ictx:ImportCollectCtx,
		moduleName:String,
		canonicalPath:String,
		name:String,
		isValue:Bool,
		?alias:String
	):Void {
		var key = alias != null ? (name + "\x01" + alias) : name;
		var existing = ictx.refMap.get(key);
		if (existing != null) {
			if (existing.canonicalPath == canonicalPath) {
				if (isValue) {
					existing.isValue = true;
				}
				return;
			}
			var baseAlias = moduleName.split(".").join("_") + "_" + name;
			var disambigAlias = baseAlias;
			var suffix = 2;
			while (ictx.refMap.exists(name + "\x01" + disambigAlias)) {
				disambigAlias = baseAlias + "_" + Std.string(suffix);
				suffix = suffix + 1;
			}
			var disambigEntry:CollectedImportRef = {
				moduleName: moduleName,
				canonicalPath: canonicalPath,
				name: name,
				alias: disambigAlias,
				isValue: isValue
			};
			ictx.refMap.set(name + "\x01" + disambigAlias, disambigEntry);
			ictx.refs.push(disambigEntry);
			return;
		}
		var entry:CollectedImportRef = {
			moduleName: moduleName,
			canonicalPath: canonicalPath,
			name: name,
			alias: alias,
			isValue: isValue
		};
		ictx.refMap.set(key, entry);
		ictx.refs.push(entry);
	}

	static function addUniqueImportItem(items:Array<TImportItem>, name:String, ?alias:String):Void {
		var i = 0;
		while (i < items.length) {
			if (items[i].name == name && items[i].alias == alias) {
				return;
			}
			i = i + 1;
		}
		items.push({name: name, alias: alias});
	}

	static function sortImportItems(items:Array<TImportItem>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b].name > cur.name) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}

	static function containsString(items:Array<String>, value:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function addUniqueString(items:Array<String>, value:String):Void {
		if (!containsString(items, value)) {
			items.push(value);
		}
	}

	static function sortStrings(items:Array<String>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b] > cur) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}

	static function collectStaticMethodOwners(
		files:Array<TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>>
	):StringMap<Array<StaticMethodOwner>> {
		var owners = new StringMap<Array<StaticMethodOwner>>();
		var fi = 0;
		while (fi < files.length) {
			var f = files[fi];
			var pkgName = packageOfModule(f.moduleName);
			var di = 0;
			while (di < f.decls.length) {
				collectStaticMethodOwnersFromDecl(f.decls[di], f.moduleName, pkgName, owners);
				di = di + 1;
			}
			fi = fi + 1;
		}
		return owners;
	}

	static function collectStaticMethodOwnersFromDecl(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		moduleName:String,
		pkgName:String,
		owners:StringMap<Array<StaticMethodOwner>>
	):Void {
		switch (decl) {
			case DExt(TDExportModifier(_, inner)):
				collectStaticMethodOwnersFromDecl(inner, moduleName, pkgName, owners);
			case DClass(c):
				var mi = 0;
				while (mi < c.staticMethods.length) {
					var m = c.staticMethods[mi];
					var entry:StaticMethodOwner = {
						className: c.name,
						moduleName: moduleName,
						pkgName: pkgName
					};
					var bucket = owners.get(m.name);
					if (bucket == null) {
						owners.set(m.name, [entry]);
					} else {
						bucket.push(entry);
					}
					mi = mi + 1;
				}
			case _:
		}
	}

	static function resolveStaticOwner(
		name:String,
		selfModule:String,
		selfPkg:String,
		localDecls:StringMap<Bool>,
		localScope:StringMap<Int>,
		staticOwners:StringMap<Array<StaticMethodOwner>>,
		symbols:SymbolIndex
	):Null<StaticMethodOwner> {
		if (name.length == 0
			|| localDecls.exists(name)
			|| localScope.exists(name)
			|| isTsBuiltin(name)
			|| isRuntimeValue(name)
			|| isRuntimeType(name)
			|| symbols.byShortName.exists(name)) {
			return null;
		}
		var bucket = staticOwners.get(name);
		if (bucket == null || bucket.length == 0) {
			return null;
		}
		if (bucket.length == 1) {
			var only = bucket[0];
			if (only.moduleName != selfModule && localDecls.exists(only.className)) {
				return null;
			}
			return only;
		}
		var sameModMatch:Null<StaticMethodOwner> = null;
		var sameModCount = 0;
		var samePkgMatch:Null<StaticMethodOwner> = null;
		var samePkgCount = 0;
		var i = 0;
		while (i < bucket.length) {
			var o = bucket[i];
			if (o.moduleName == selfModule) {
				sameModMatch = o;
				sameModCount = sameModCount + 1;
			}
			if (o.pkgName == selfPkg) {
				samePkgMatch = o;
				samePkgCount = samePkgCount + 1;
			}
			i = i + 1;
		}
		if (sameModCount == 1 && sameModMatch != null) {
			return sameModMatch;
		}
		if (samePkgCount == 1 && samePkgMatch != null) {
			if (samePkgMatch.moduleName != selfModule && localDecls.exists(samePkgMatch.className)) {
				return null;
			}
			return samePkgMatch;
		}
		return null;
	}

	static function scopePush(scope:StringMap<Int>, name:String):Void {
		if (name.length == 0) {
			return;
		}
		var prev = scope.get(name);
		scope.set(name, prev == null ? 1 : prev + 1);
	}

	static function scopePop(scope:StringMap<Int>, name:String):Void {
		if (name.length == 0) {
			return;
		}
		var prev = scope.get(name);
		if (prev == null || prev <= 1) {
			scope.remove(name);
		} else {
			scope.set(name, prev - 1);
		}
	}

	static function qualifyStaticCallsInFile(
		file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		staticOwners:StringMap<Array<StaticMethodOwner>>,
		symbols:SymbolIndex
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var localDecls = new StringMap<Bool>();
		var di = 0;
		while (di < file.decls.length) {
			collectLocalDeclNames(file.decls[di], localDecls);
			di = di + 1;
		}
		var selfPkg = packageOfModule(file.moduleName);
		var newDecls:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		di = 0;
		while (di < file.decls.length) {
			newDecls.push(qualifyDecl(file.decls[di], file.moduleName, selfPkg, localDecls, staticOwners, symbols));
			di = di + 1;
		}
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: newDecls
		};
	}

	static function qualifyDecl(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		selfModule:String,
		selfPkg:String,
		localDecls:StringMap<Bool>,
		staticOwners:StringMap<Array<StaticMethodOwner>>,
		symbols:SymbolIndex
	):TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		return switch (decl) {
			case DClass(c):
				var newStatics:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (f in c.statics) {
					var init = f.init != null ? qualifyExpr(f.init, selfModule, selfPkg, localDecls, new StringMap<Int>(), staticOwners, symbols) : null;
					newStatics.push({name: f.name, ty: f.ty, visibility: f.visibility, mutability: f.mutability, isStatic: f.isStatic, init: init, span: f.span});
				}
				var newFields:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (f in c.fields) {
					var init = f.init != null ? qualifyExpr(f.init, selfModule, selfPkg, localDecls, new StringMap<Int>(), staticOwners, symbols) : null;
					newFields.push({name: f.name, ty: f.ty, visibility: f.visibility, mutability: f.mutability, isStatic: f.isStatic, init: init, span: f.span});
				}
				var newCtor = c.ctor != null ? qualifyFunc(c.ctor, selfModule, selfPkg, localDecls, staticOwners, symbols) : null;
				var newStaticMethods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (m in c.staticMethods) {
					newStaticMethods.push(qualifyFunc(m, selfModule, selfPkg, localDecls, staticOwners, symbols));
				}
				var newMethods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (m in c.methods) {
					newMethods.push(qualifyFunc(m, selfModule, selfPkg, localDecls, staticOwners, symbols));
				}
				DClass({
					fullName: c.fullName,
					name: c.name,
					visibility: c.visibility,
					isValueType: c.isValueType,
					isDataClass: c.isDataClass,
					isFinal: c.isFinal,
					typeParams: c.typeParams,
					superType: c.superType,
					interfaces: c.interfaces,
					ctor: newCtor,
					fields: newFields,
					methods: newMethods,
					statics: newStatics,
					staticMethods: newStaticMethods,
					span: c.span
				});
			case DFunc(fn):
				DFunc(qualifyFunc(fn, selfModule, selfPkg, localDecls, staticOwners, symbols));
			case DConst(f):
				var init = f.init != null ? qualifyExpr(f.init, selfModule, selfPkg, localDecls, new StringMap<Int>(), staticOwners, symbols) : null;
				DConst({name: f.name, ty: f.ty, visibility: f.visibility, mutability: f.mutability, isStatic: f.isStatic, init: init, span: f.span});
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var newStaticHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (h in staticHelpers) {
					newStaticHelpers.push(qualifyFunc(h, selfModule, selfPkg, localDecls, staticOwners, symbols));
				}
				var newHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (h in helpers) {
					newHelpers.push(qualifyFunc(h, selfModule, selfPkg, localDecls, staticOwners, symbols));
				}
				var newCases:Array<TTestCase<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (tc in cases) {
					newCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: qualifyStmtList(tc.body, selfModule, selfPkg, localDecls, new StringMap<Int>(), staticOwners, symbols),
						span: tc.span
					});
				}
				DTestSuite(name, newHelpers, newStaticHelpers, newCases, span);
			case DExt(TDExportModifier(kind, inner)):
				DExt(TDExportModifier(kind, qualifyDecl(inner, selfModule, selfPkg, localDecls, staticOwners, symbols)));
			case _:
				decl;
		};
	}

	static function qualifyFunc(
		fn:TFunc<TsStmtExt, TsExprExt, TsTyExt>,
		selfModule:String,
		selfPkg:String,
		localDecls:StringMap<Bool>,
		staticOwners:StringMap<Array<StaticMethodOwner>>,
		symbols:SymbolIndex
	):TFunc<TsStmtExt, TsExprExt, TsTyExt> {
		var scope = new StringMap<Int>();
		for (p in fn.params) {
			scopePush(scope, p.name);
		}
		var newBody = fn.body != null ? qualifyStmtList(fn.body, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: newBody,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function qualifyStmtList(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		selfModule:String,
		selfPkg:String,
		localDecls:StringMap<Bool>,
		scope:StringMap<Int>,
		staticOwners:StringMap<Array<StaticMethodOwner>>,
		symbols:SymbolIndex
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var pushed:Array<String> = [];
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			out.push(qualifyStmt(s, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
			switch (s) {
				case SLocal(name, _, _, _, _):
					scopePush(scope, name);
					pushed.push(name);
				case SExt(TSConstDestruct(names, _)):
					for (n in names) {
						scopePush(scope, n);
						pushed.push(n);
					}
				case _:
			}
			i = i + 1;
		}
		var pi = pushed.length - 1;
		while (pi >= 0) {
			scopePop(scope, pushed[pi]);
			pi = pi - 1;
		}
		return out;
	}

	static function qualifyStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		selfModule:String,
		selfPkg:String,
		localDecls:StringMap<Bool>,
		scope:StringMap<Int>,
		staticOwners:StringMap<Array<StaticMethodOwner>>,
		symbols:SymbolIndex
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, isMutable, init, pos):
				var newInit = init != null ? qualifyExpr(init, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null;
				SLocal(name, ty, isMutable, newInit, pos);
			case SAssign(target, op, value, pos):
				SAssign(
					qualifyExpr(target, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					op,
					qualifyExpr(value, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					pos
				);
			case SExpr(expr, pos):
				SExpr(qualifyExpr(expr, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), pos);
			case SIf(cond, thenBranch, elseBranch, pos):
				SIf(
					qualifyExpr(cond, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					qualifyStmtList(thenBranch, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					elseBranch != null ? qualifyStmtList(elseBranch, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null,
					pos
				);
			case SWhile(cond, body, pos):
				SWhile(
					qualifyExpr(cond, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					qualifyStmtList(body, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					pos
				);
			case SDoWhile(body, cond, pos):
				SDoWhile(
					qualifyStmtList(body, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					qualifyExpr(cond, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					pos
				);
			case SForIter(binding, iter, body, pos):
				var newIter = qualifyExpr(iter, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
				scopePush(scope, binding);
				var newBody = qualifyStmtList(body, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
				scopePop(scope, binding);
				SForIter(binding, newIter, newBody, pos);
			case SForRange(binding, start, end, inclusive, body, pos):
				var newStart = qualifyExpr(start, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
				var newEnd = qualifyExpr(end, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
				scopePush(scope, binding);
				var newBody = qualifyStmtList(body, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
				scopePop(scope, binding);
				SForRange(binding, newStart, newEnd, inclusive, newBody, pos);
			case SSwitch(subject, arms, defaultArm, pos):
				var newSubject = qualifyExpr(subject, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
				var newArms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (arm in arms) {
					newArms.push({
						pattern: arm.pattern,
						guard: arm.guard != null ? qualifyExpr(arm.guard, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null,
						body: qualifyStmtList(arm.body, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)
					});
				}
				var newDefault = defaultArm != null ? qualifyStmtList(defaultArm, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null;
				SSwitch(newSubject, newArms, newDefault, pos);
			case STryCatch(tryBody, catchName, catchType, catchBody, finallyBody, pos):
				var newTry = qualifyStmtList(tryBody, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
				scopePush(scope, catchName);
				var newCatch = qualifyStmtList(catchBody, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
				scopePop(scope, catchName);
				var newFinally = finallyBody != null ? qualifyStmtList(finallyBody, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null;
				STryCatch(newTry, catchName, catchType, newCatch, newFinally, pos);
			case SReturn(value, pos):
				SReturn(value != null ? qualifyExpr(value, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null, pos);
			case SThrow(value, pos):
				SThrow(qualifyExpr(value, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), pos);
			case SBreak(_) | SContinue(_) | SComment(_):
				stmt;
			case SBlock(stmts, pos):
				SBlock(qualifyStmtList(stmts, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), pos);
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(names, init):
						SExt(TSConstDestruct(names, qualifyExpr(init, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)));
					case TSTaggedUnionSwitch(subject, disc, cases, defaultBody):
						var newSubject = qualifyExpr(subject, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
						var newCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
						for (c in cases) {
							var cBody = qualifyStmtList(c.body, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
							newCases.push({tag: c.tag, body: cBody});
						}
						var newDefault = defaultBody != null ? qualifyStmtList(defaultBody, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null;
						SExt(TSTaggedUnionSwitch(newSubject, disc, newCases, newDefault));
					case TSForOf(binding, iter, body):
						var newIter = qualifyExpr(iter, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
						scopePush(scope, binding);
						var newBody = qualifyStmtList(body, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
						scopePop(scope, binding);
						SExt(TSForOf(binding, newIter, newBody));
					case TSStringBufReturnThread(bufName, callExpr):
						SExt(TSStringBufReturnThread(bufName, qualifyExpr(callExpr, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)));
					case TSLabeledLoop(label, loop):
						SExt(TSLabeledLoop(label, qualifyStmt(loop, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)));
					case TSLabeledBreak(_):
						stmt;
				}
		};
	}

	static function qualifyExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		selfModule:String,
		selfPkg:String,
		localDecls:StringMap<Bool>,
		scope:StringMap<Int>,
		staticOwners:StringMap<Array<StaticMethodOwner>>,
		symbols:SymbolIndex
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var newKind:TExprKind<TsStmtExt, TsExprExt, TsTyExt> = switch (expr.kind) {
			case ELit(_):
				expr.kind;
			case EIdent(name):
				var extRename = activeExternRenames != null ? activeExternRenames.get(name) : null;
				if (extRename != null && !localDecls.exists(name) && !scope.exists(name)) {
					EIdent(extRename);
				} else {
					var owner = resolveStaticOwner(name, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
					owner != null ? EQualifiedIdent(owner.className, name) : expr.kind;
				}
			case EQualifiedIdent(_, _):
				expr.kind;
			case EField(recv, name):
				EField(qualifyExpr(recv, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), name);
			case EIndex(recv, index):
				EIndex(
					qualifyExpr(recv, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					qualifyExpr(index, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)
				);
			case ECall(target, args):
				var newTarget:TCallTarget<TsStmtExt, TsExprExt, TsTyExt> = switch (target) {
					case TCTFreeFunc(name, targs):
						var owner = resolveStaticOwner(name, selfModule, selfPkg, localDecls, scope, staticOwners, symbols);
						owner != null ? TCTStaticMethod(owner.className, name) : TCTFreeFunc(name, targs);
					case TCTMethod(recv, mName):
						TCTMethod(qualifyExpr(recv, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), mName);
					case TCTStaticMethod(typeName, mName):
						var extRename = activeExternRenames != null ? activeExternRenames.get(typeName) : null;
						var implName = typeName + "_Impl_";
						if (extRename != null && !localDecls.exists(typeName) && !scope.exists(typeName)) {
							TCTStaticMethod(extRename, mName);
						} else
						if (!localDecls.exists(typeName) && symbols.byShortName.exists(implName)) {
							var typeSym = findSymbolByShortName(symbols, typeName, selfModule);
							if (typeSym != null && !typeSym.isValue) {
								TCTStaticMethod(implName, mName);
							} else {
								target;
							}
						} else {
							target;
						}
					case TCTClosure(callee):
						TCTClosure(qualifyExpr(callee, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
					case TCTNew(_, _):
						target;
				};
				var newArgs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (a in args) {
					newArgs.push(qualifyExpr(a, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
				}
				ECall(newTarget, newArgs);
			case EUnary(op, operand):
				EUnary(op, qualifyExpr(operand, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
			case EBinary(op, left, right):
				EBinary(
					op,
					qualifyExpr(left, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					qualifyExpr(right, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)
				);
			case EArrayLit(elems):
				var ne:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (el in elems) {
					ne.push(qualifyExpr(el, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
				}
				EArrayLit(ne);
			case ETupleLit(elems):
				var ne:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (el in elems) {
					ne.push(qualifyExpr(el, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
				}
				ETupleLit(ne);
			case ERecordLit(typeName, fields):
				var nf:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>}> = [];
				for (f in fields) {
					nf.push({
						name: f.name,
						value: qualifyExpr(f.value, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)
					});
				}
				ERecordLit(typeName, nf);
			case ECond(cond, thenExpr, elseExpr):
				ECond(
					qualifyExpr(cond, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					qualifyExpr(thenExpr, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
					qualifyExpr(elseExpr, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)
				);
			case ECast(inner, targetType, castKind):
				ECast(qualifyExpr(inner, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), targetType, castKind);
			case ELambda(params, retType, body):
				for (p in params) {
					scopePush(scope, p.name);
				}
				var newBody:TLambdaBody<TsStmtExt, TsExprExt, TsTyExt> = switch (body) {
					case TLBExpr(e):
						TLBExpr(qualifyExpr(e, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
					case TLBBlock(stmts):
						TLBBlock(qualifyStmtList(stmts, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
				};
				for (p in params) {
					scopePop(scope, p.name);
				}
				ELambda(params, retType, newBody);
			case EBlockExpr(stmts, tail):
				var pushed:Array<String> = [];
				var ns:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (s in stmts) {
					ns.push(qualifyStmt(s, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
					switch (s) {
						case SLocal(n, _, _, _, _):
							scopePush(scope, n);
							pushed.push(n);
						case SExt(TSConstDestruct(names, _)):
							for (n in names) {
								scopePush(scope, n);
								pushed.push(n);
							}
						case _:
					}
				}
				var newTail = tail != null ? qualifyExpr(tail, selfModule, selfPkg, localDecls, scope, staticOwners, symbols) : null;
				var pi = pushed.length - 1;
				while (pi >= 0) {
					scopePop(scope, pushed[pi]);
					pi = pi - 1;
				}
				EBlockExpr(ns, newTail);
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner):
						EExt(TENonNullAssert(qualifyExpr(inner, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)));
					case TETypeof(inner):
						EExt(TETypeof(qualifyExpr(inner, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)));
					case TEMathFround(inner):
						EExt(TEMathFround(qualifyExpr(inner, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)));
					case TEIncDec(operand, isInc, isPostfix):
						EExt(TEIncDec(qualifyExpr(operand, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), isInc, isPostfix));
					case TEInstanceOf(left, right):
						EExt(TEInstanceOf(
							qualifyExpr(left, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
							qualifyExpr(right, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)
						));
					case TEInlineObjectLit(fields):
						var nf:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [];
						for (f in fields) {
							nf.push({
								name: f.name,
								value: qualifyExpr(f.value, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
								isShorthand: f.isShorthand
							});
						}
						EExt(TEInlineObjectLit(nf));
					case TERuntimeHelperCall(hName, args):
						var na:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (a in args) {
							na.push(qualifyExpr(a, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
						}
						EExt(TERuntimeHelperCall(hName, na));
					case TEOptionalChain(recv, path):
						EExt(TEOptionalChain(qualifyExpr(recv, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), path));
					case TERelNullEq(inner, negated):
						EExt(TERelNullEq(qualifyExpr(inner, selfModule, selfPkg, localDecls, scope, staticOwners, symbols), negated));
					case TENullishCoalesce(left, right):
						EExt(TENullishCoalesce(
							qualifyExpr(left, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
							qualifyExpr(right, selfModule, selfPkg, localDecls, scope, staticOwners, symbols)
						));
					case TEStrictEq(left, right, negated):
						EExt(TEStrictEq(
							qualifyExpr(left, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
							qualifyExpr(right, selfModule, selfPkg, localDecls, scope, staticOwners, symbols),
							negated
						));
					case TETemplateLit(parts, exprs):
						var ne:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (e in exprs) {
							ne.push(qualifyExpr(e, selfModule, selfPkg, localDecls, scope, staticOwners, symbols));
						}
						EExt(TETemplateLit(parts, ne));
				}
		};
		return {kind: newKind, ty: expr.ty, span: expr.span};
	}

	static function buildInterfaceImplMap(view:IrView):StringMap<Array<String>> {
		var out = new StringMap<Array<String>>();
		var ifaceNames = new StringMap<Bool>();
		var shortNameCounts = new StringMap<Int>();
		var seenFullNames = new StringMap<Bool>();
		var modules = view.program.modules;
		for (mod in modules) {
			if (mod.name == "__extern__") continue;
			for (d in mod.decls) {
				switch (d) {
					case IDInterface(iface):
						if (!IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
							ifaceNames.set(iface.fullName, true);
							if (!seenFullNames.exists(iface.fullName)) {
								seenFullNames.set(iface.fullName, true);
								var dot = iface.fullName.lastIndexOf(".");
								var sn = dot >= 0 ? iface.fullName.substr(dot + 1) : iface.fullName;
								var prev = shortNameCounts.get(sn);
								shortNameCounts.set(sn, prev != null ? prev + 1 : 1);
							}
						}
					case _:
				}
			}
		}
		var ambiguousShort = new StringMap<Bool>();
		for (sn in shortNameCounts.keys()) {
			var cnt = shortNameCounts.get(sn);
			if (cnt != null && cnt > 1) {
				ambiguousShort.set(sn, true);
			}
		}
		for (mod in modules) {
			if (mod.name == "__extern__") continue;
			for (d in mod.decls) {
				switch (d) {
					case IDClass(cls):
						if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) continue;
						if (cls.classKind == CKTopLevel) continue;
						for (it in cls.interfaces) {
							switch (it) {
								case TInterface(fullName, _) | TClass(fullName, _):
									var resolvedFull = ifaceNames.exists(fullName) ? fullName : null;
									if (resolvedFull == null) {
										var dot0 = fullName.lastIndexOf(".");
										var sn0 = dot0 >= 0 ? fullName.substr(dot0 + 1) : fullName;
										if (!ambiguousShort.exists(sn0) && shortNameCounts.get(sn0) == 1) {
											for (fn in seenFullNames.keys()) {
												var fd = fn.lastIndexOf(".");
												var fsn = fd >= 0 ? fn.substr(fd + 1) : fn;
												if (fsn == sn0) { resolvedFull = fn; break; }
											}
										}
									}
									if (resolvedFull != null) {
										var list = out.get(resolvedFull);
										if (list == null) { list = []; out.set(resolvedFull, list); }
										if (list.indexOf(cls.name) < 0) list.push(cls.name);
										var dot = resolvedFull.lastIndexOf(".");
										var shortName = dot >= 0 ? resolvedFull.substr(dot + 1) : resolvedFull;
										if (!ambiguousShort.exists(shortName)) {
											var slist = out.get(shortName);
											if (slist == null) { slist = []; out.set(shortName, slist); }
											if (slist.indexOf(cls.name) < 0) slist.push(cls.name);
										}
									}
								case _:
							}
						}
					case _:
				}
			}
		}
		for (sn in ambiguousShort.keys()) {
			out.remove(sn);
		}
		return out;
	}

	static function rewriteInterfaceInstanceOfFile(
		file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		ifaceImpls:StringMap<Array<String>>
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var outDecls:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		for (d in file.decls) {
			outDecls.push(rewriteIfaceDecl(d, ifaceImpls));
		}
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: outDecls
		};
	}

	static function rewriteIfaceDecl(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		ifaceImpls:StringMap<Array<String>>
	):TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		return switch (decl) {
			case DExt(TDExportModifier(isDef, inner)):
				DExt(TDExportModifier(isDef, rewriteIfaceDecl(inner, ifaceImpls)));
			case DClass(s):
				var nc = s.ctor != null ? rewriteIfaceFunc(s.ctor, ifaceImpls) : null;
				var nf = [for (f in s.fields) {name: f.name, ty: f.ty, visibility: f.visibility, mutability: f.mutability, isStatic: f.isStatic, init: f.init != null ? rewriteIfaceExpr(f.init, ifaceImpls) : null, span: f.span}];
				var nm = [for (m in s.methods) rewriteIfaceFunc(m, ifaceImpls)];
				var ns = [for (f in s.statics) {name: f.name, ty: f.ty, visibility: f.visibility, mutability: f.mutability, isStatic: f.isStatic, init: f.init != null ? rewriteIfaceExpr(f.init, ifaceImpls) : null, span: f.span}];
				var nsm = [for (m in s.staticMethods) rewriteIfaceFunc(m, ifaceImpls)];
				DClass({
					fullName: s.fullName, name: s.name, visibility: s.visibility,
					isValueType: s.isValueType, isDataClass: s.isDataClass, isFinal: s.isFinal,
					typeParams: s.typeParams, superType: s.superType, interfaces: s.interfaces,
					ctor: nc, fields: nf, methods: nm, statics: ns, staticMethods: nsm, span: s.span
				});
			case DFunc(fn):
				DFunc(rewriteIfaceFunc(fn, ifaceImpls));
			case DConst(f):
				DConst({name: f.name, ty: f.ty, visibility: f.visibility, mutability: f.mutability, isStatic: f.isStatic, init: f.init != null ? rewriteIfaceExpr(f.init, ifaceImpls) : null, span: f.span});
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var newHelpers = [for (h in helpers) rewriteIfaceFunc(h, ifaceImpls)];
				var newStaticHelpers = [for (h in staticHelpers) rewriteIfaceFunc(h, ifaceImpls)];
				var newCases:Array<TTestCase<TsStmtExt, TsExprExt, TsTyExt>> = [for (tc in cases) {
					suiteName: tc.suiteName,
					name: tc.name,
					returnsResult: tc.returnsResult,
					body: rewriteIfaceStmts(tc.body, ifaceImpls),
					span: tc.span
				}];
				DTestSuite(name, newHelpers, newStaticHelpers, newCases, span);
			case _:
				decl;
		};
	}

	static function rewriteIfaceFunc(
		fn:TFunc<TsStmtExt, TsExprExt, TsTyExt>,
		ifaceImpls:StringMap<Array<String>>
	):TFunc<TsStmtExt, TsExprExt, TsTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name, visibility: fn.visibility, typeParams: fn.typeParams,
			params: fn.params, retType: fn.retType,
			body: rewriteIfaceStmts(fn.body, ifaceImpls),
			isStatic: fn.isStatic, isAsync: fn.isAsync, isOverride: fn.isOverride, span: fn.span
		};
	}

	static function rewriteIfaceStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		ifaceImpls:StringMap<Array<String>>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		return [for (st in stmts) rewriteIfaceStmt(st, ifaceImpls)];
	}

	static function rewriteIfaceStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		ifaceImpls:StringMap<Array<String>>
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (stmt) {
			case SLocal(n, ty, m, init, sp): SLocal(n, ty, m, init != null ? rewriteIfaceExpr(init, ifaceImpls) : null, sp);
			case SAssign(t, op, v, sp): SAssign(rewriteIfaceExpr(t, ifaceImpls), op, rewriteIfaceExpr(v, ifaceImpls), sp);
			case SExpr(e, sp): SExpr(rewriteIfaceExpr(e, ifaceImpls), sp);
			case SReturn(e, sp): SReturn(e != null ? rewriteIfaceExpr(e, ifaceImpls) : null, sp);
			case SThrow(e, sp): SThrow(rewriteIfaceExpr(e, ifaceImpls), sp);
			case SIf(c, tb, eb, sp): SIf(rewriteIfaceExpr(c, ifaceImpls), rewriteIfaceStmts(tb, ifaceImpls), eb != null ? rewriteIfaceStmts(eb, ifaceImpls) : null, sp);
			case SWhile(c, b, sp): SWhile(rewriteIfaceExpr(c, ifaceImpls), rewriteIfaceStmts(b, ifaceImpls), sp);
			case SDoWhile(b, c, sp): SDoWhile(rewriteIfaceStmts(b, ifaceImpls), rewriteIfaceExpr(c, ifaceImpls), sp);
			case SForIter(n, it, b, sp): SForIter(n, rewriteIfaceExpr(it, ifaceImpls), rewriteIfaceStmts(b, ifaceImpls), sp);
			case SForRange(n, st, en, inc, b, sp): SForRange(n, rewriteIfaceExpr(st, ifaceImpls), rewriteIfaceExpr(en, ifaceImpls), inc, rewriteIfaceStmts(b, ifaceImpls), sp);
			case SBlock(b, sp): SBlock(rewriteIfaceStmts(b, ifaceImpls), sp);
			case STryCatch(tb, en, et, cb, fb, sp): STryCatch(rewriteIfaceStmts(tb, ifaceImpls), en, et, rewriteIfaceStmts(cb, ifaceImpls), fb != null ? rewriteIfaceStmts(fb, ifaceImpls) : null, sp);
			case SSwitch(subj, arms, def, sp):
				var na = [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? rewriteIfaceExpr(a.guard, ifaceImpls) : null, body: rewriteIfaceStmts(a.body, ifaceImpls)}];
				SSwitch(rewriteIfaceExpr(subj, ifaceImpls), na, def != null ? rewriteIfaceStmts(def, ifaceImpls) : null, sp);
			case SExt(TSConstDestruct(names, init)):
				SExt(TSConstDestruct(names, rewriteIfaceExpr(init, ifaceImpls)));
			case SExt(TSTaggedUnionSwitch(subj, tf, cases, def)):
				var nc = [for (c in cases) {tag: c.tag, body: rewriteIfaceStmts(c.body, ifaceImpls)}];
				SExt(TSTaggedUnionSwitch(rewriteIfaceExpr(subj, ifaceImpls), tf, nc, def != null ? rewriteIfaceStmts(def, ifaceImpls) : null));
			case SExt(TSForOf(n, it, b)):
				SExt(TSForOf(n, rewriteIfaceExpr(it, ifaceImpls), rewriteIfaceStmts(b, ifaceImpls)));
			case SExt(TSStringBufReturnThread(vns, callE)):
				SExt(TSStringBufReturnThread(vns, rewriteIfaceExpr(callE, ifaceImpls)));
			case SExt(TSLabeledLoop(lbl, lp)):
				SExt(TSLabeledLoop(lbl, rewriteIfaceStmt(lp, ifaceImpls)));
			case SExt(TSLabeledBreak(_)):
				stmt;
			case SBreak(_) | SContinue(_) | SComment(_):
				stmt;
		};
	}

	static function rewriteIfaceExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		ifaceImpls:StringMap<Array<String>>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var kind = switch (expr.kind) {
			case EBinary(op, l, r): EBinary(op, rewriteIfaceExpr(l, ifaceImpls), rewriteIfaceExpr(r, ifaceImpls));
			case EUnary(op, inner): EUnary(op, rewriteIfaceExpr(inner, ifaceImpls));
			case ECast(inner, ty, k): ECast(rewriteIfaceExpr(inner, ifaceImpls), ty, k);
			case EField(recv, f): EField(rewriteIfaceExpr(recv, ifaceImpls), f);
			case EIndex(recv, idx): EIndex(rewriteIfaceExpr(recv, ifaceImpls), rewriteIfaceExpr(idx, ifaceImpls));
			case ECond(c, t, e): ECond(rewriteIfaceExpr(c, ifaceImpls), rewriteIfaceExpr(t, ifaceImpls), rewriteIfaceExpr(e, ifaceImpls));
			case EArrayLit(elems): EArrayLit([for (el in elems) rewriteIfaceExpr(el, ifaceImpls)]);
			case ETupleLit(elems): ETupleLit([for (el in elems) rewriteIfaceExpr(el, ifaceImpls)]);
			case ERecordLit(typeName, fields): ERecordLit(typeName, [for (f in fields) {name: f.name, value: rewriteIfaceExpr(f.value, ifaceImpls)}]);
			case ELambda(params, retTy, body):
				var nb = switch (body) {
					case TLBExpr(be): TLBExpr(rewriteIfaceExpr(be, ifaceImpls));
					case TLBBlock(bs): TLBBlock(rewriteIfaceStmts(bs, ifaceImpls));
				};
				ELambda(params, retTy, nb);
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(rewriteIfaceExpr(recv, ifaceImpls), m);
					case TCTClosure(callee): TCTClosure(rewriteIfaceExpr(callee, ifaceImpls));
					case _: target;
				};
				ECall(nt, [for (a in args) rewriteIfaceExpr(a, ifaceImpls)]);
			case EBlockExpr(stmts, tail):
				EBlockExpr(rewriteIfaceStmts(stmts, ifaceImpls), tail != null ? rewriteIfaceExpr(tail, ifaceImpls) : null);
			case EExt(ext):
				switch (ext) {
					case TEInstanceOf(left, right):
						var nl = rewriteIfaceExpr(left, ifaceImpls);
						var nr = rewriteIfaceExpr(right, ifaceImpls);
						var impls:Null<Array<String>> = switch (nr.kind) {
							case EIdent(n): ifaceImpls.get(n);
							case _: null;
						};
						if (impls != null && impls.length > 0) {
							if (impls.length == 1) {
								EExt(TEInstanceOf(nl, CoreAst.mkExpr(EIdent(impls[0]), nr.ty, nr.span)));
							} else {
								var tmpName = "__ifaceVal";
								var tmpTy = TTyExt(TTUnknown);
								var tmpRef = CoreAst.mkExpr(EIdent(tmpName), tmpTy, nl.span);
								var check = CoreAst.mkExpr(EExt(TEInstanceOf(tmpRef, CoreAst.mkExpr(EIdent(impls[0]), nr.ty, nr.span))), CoreAst.boolType(), expr.span);
								var ci = 1;
								while (ci < impls.length) {
									var nextCheck = CoreAst.mkExpr(EExt(TEInstanceOf(tmpRef, CoreAst.mkExpr(EIdent(impls[ci]), nr.ty, nr.span))), CoreAst.boolType(), expr.span);
									check = CoreAst.mkExpr(EBinary(TBBoolOr, check, nextCheck), CoreAst.boolType(), expr.span);
									ci = ci + 1;
								}
								var lam = CoreAst.mkExpr(ELambda([{name: tmpName, label: null, ty: tmpTy, isOptional: false, isInout: false, isMutable: false, span: nl.span}], CoreAst.boolType(), TLBExpr(check)), TTyExt(TTUnknown), expr.span);
								ECall(TCTClosure(lam), [nl]);
							}
						} else {
							EExt(TEInstanceOf(nl, nr));
						}
					case TENonNullAssert(inner): EExt(TENonNullAssert(rewriteIfaceExpr(inner, ifaceImpls)));
					case TETypeof(inner): EExt(TETypeof(rewriteIfaceExpr(inner, ifaceImpls)));
					case TEMathFround(inner): EExt(TEMathFround(rewriteIfaceExpr(inner, ifaceImpls)));
					case TEIncDec(inner, a, b): EExt(TEIncDec(rewriteIfaceExpr(inner, ifaceImpls), a, b));
					case TERelNullEq(inner, neg): EExt(TERelNullEq(rewriteIfaceExpr(inner, ifaceImpls), neg));
					case TENullishCoalesce(l, r): EExt(TENullishCoalesce(rewriteIfaceExpr(l, ifaceImpls), rewriteIfaceExpr(r, ifaceImpls)));
					case TEStrictEq(l, r, neg): EExt(TEStrictEq(rewriteIfaceExpr(l, ifaceImpls), rewriteIfaceExpr(r, ifaceImpls), neg));
					case TEOptionalChain(recv, path): EExt(TEOptionalChain(rewriteIfaceExpr(recv, ifaceImpls), path));
					case TEInlineObjectLit(fields): EExt(TEInlineObjectLit([for (f in fields) {name: f.name, value: rewriteIfaceExpr(f.value, ifaceImpls), isShorthand: f.isShorthand}]));
					case TERuntimeHelperCall(k, args): EExt(TERuntimeHelperCall(k, [for (a in args) rewriteIfaceExpr(a, ifaceImpls)]));
					case TETemplateLit(parts, args): EExt(TETemplateLit(parts, [for (a in args) rewriteIfaceExpr(a, ifaceImpls)]));
				};
			case _: expr.kind;
		};
		return {kind: kind, ty: expr.ty, span: expr.span};
	}

	static var activeExternRenames:Null<StringMap<String>> = null;

	static function buildExternNativeRenames(view:IrView):StringMap<String> {
		var renames = new StringMap<String>();
		var modules = view.program.modules;
		var mi = 0;
		while (mi < modules.length) {
			var mod = modules[mi];
			if (mod.name != "__extern__" && mod.name != "runtime.Graphemes") {
				var di = 0;
				while (di < mod.decls.length) {
					switch (mod.decls[di]) {
						case IDClass(cls):
							if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN) && !TsTestBinding.isTestExtern(cls) && !isStdRuntimeExtern(cls)) {
								var refName = ExternBindings.referenceName(cls);
								if (refName != cls.name && !renames.exists(cls.name)) {
									renames.set(cls.name, refName);
								}
							}
						case _:
					}
					di = di + 1;
				}
			}
			mi = mi + 1;
		}
		return renames;
	}
}

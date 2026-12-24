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
import brbr.targets.ts.passes.TsAstPasses;

private typedef ExportedSymbol = {
	fullName:String,
	shortName:String,
	moduleName:String,
	isValue:Bool
}

private typedef CollectedImportRef = {
	moduleName:String,
	canonicalPath:String,
	name:String,
	alias:Null<String>,
	isValue:Bool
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
		"formatFloatRuntime",
		"readUnit",
		"StringBuf",
		"BytesBuffer",
		"dictKey",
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
		"boringSha256",
		"SortedMapTable",
		"SortedMapTableBuilder",
		"SortedSetTable",
		"SortedSetTableBuilder",
		"StringTools",
		"Bytes",
		"Sha256",
		"Fs",
		"boringArgs",
		"boringExit",
		"boringPathNormalize",
		"boringPathDirname",
		"boringPathJoin"
	];

	static final RUNTIME_TYPE_SYMBOLS:Array<String> = [
		"Int64Halves",
		"BoringResult",
		"SortedTableCompare"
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

	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var files:Array<TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		var modules = view.program.modules;
		var i = 0;
		while (i < modules.length) {
			if (modules[i].name != "__extern__") {
				files.push(lowerModule(modules[i], view, ownership, plan));
			}
			i = i + 1;
		}
		var symbols = buildSymbolIndex(view);
		var fi = 0;
		while (fi < files.length) {
			files[fi] = attachImports(files[fi], symbols, plan, "runtime.ts");
			fi = fi + 1;
		}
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
		var aliases = computeModuleAliases(mod.name, symbols);
		TsLowerExpr.setActiveTypeAliases(aliases);
		var ctx = buildCtx(view, ownership);
		var res = TsLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
		TsLowerExpr.setActiveTypeAliases([]);
		return res;
	}

	static function computeModuleAliases(
		selfModule:String,
		symbols:Array<ExportedSymbol>
	):Array<{fullName:String, alias:String}> {
		var out:Array<{fullName:String, alias:String}> = [];
		var selfPkg = packageOfModule(selfModule);
		var i = 0;
		while (i < symbols.length) {
			var s = symbols[i];
			if (s.isValue && s.moduleName != selfModule) {
				var sPkg = packageOfModule(s.moduleName);
				// Check if another value symbol shares the same shortName and is preferred (same package or selfModule)
				var hasCollision = false;
				var j = 0;
				while (j < symbols.length) {
					var o = symbols[j];
					if (j != i && o.isValue && o.shortName == s.shortName && o.moduleName != s.moduleName) {
						var oPkg = packageOfModule(o.moduleName);
						if (o.moduleName == selfModule || (oPkg == selfPkg && sPkg != selfPkg)) {
							hasCollision = true;
							break;
						}
					}
					j = j + 1;
				}
				if (hasCollision) {
					var alias = s.fullName.split(".").join("_");
					out.push({fullName: s.fullName, alias: alias});
				}
			}
			i = i + 1;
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
		var lowered = lowerModule(mod, view, ownership, plan);
		var optimized = optimizeFile(lowered);
		var symbols = buildSymbolIndex(view);
		var withImports = attachImports(optimized, symbols, plan, "runtime.ts");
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
		var localDecls:Array<String> = [];
		var i = 0;
		while (i < file.decls.length) {
			collectLocalDeclNames(file.decls[i], localDecls);
			i = i + 1;
		}

		var refs:Array<CollectedImportRef> = [];
		var fromRoute = EmitPlanBuilder.routeFor(plan, file.moduleName);
		var fromAbs = fromRoute != null
			? fromRoute.canonicalAbsPath
			: ModulePathResolver.canonicalize(plan.rootOutDir, file.outputPath);
		var fromDir = ModulePathResolver.dirname(fromAbs);
		var runtimeAbs = ModulePathResolver.canonicalize(plan.rootOutDir, runtimeRelPath);
		var runtimeSpec = ModulePathResolver.relativeFromTo(fromDir, runtimeAbs);

		var di = 0;
		while (di < file.decls.length) {
			collectDeclRefs(file.decls[di], file.moduleName, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			di = di + 1;
		}

		var imports:Array<TImport> = [];
		var ri = 0;
		while (ri < file.imports.length) {
			imports.push(file.imports[ri]);
			ri = ri + 1;
		}

		// Group refs by canonicalPath, separating value vs type-only imports.
		var paths:Array<String> = [];
		var k = 0;
		while (k < refs.length) {
			addUniqueString(paths, refs[k].canonicalPath);
			k = k + 1;
		}
		sortStrings(paths);

		var pi = 0;
		while (pi < paths.length) {
			var p = paths[pi];
			var valueItems:Array<TImportItem> = [];
			var typeItems:Array<TImportItem> = [];
			var r = 0;
			while (r < refs.length) {
				var ref = refs[r];
				if (ref.canonicalPath == p) {
					if (ref.isValue) {
						addUniqueImportItem(valueItems, ref.name, ref.alias);
					} else {
						addUniqueImportItem(typeItems, ref.name, ref.alias);
					}
				}
				r = r + 1;
			}
			// Remove any type-only item that is already imported as a value.
			var filteredTypeItems:Array<TImportItem> = [];
			var ti = 0;
			while (ti < typeItems.length) {
				if (!hasImportItem(valueItems, typeItems[ti].name)) {
					filteredTypeItems.push(typeItems[ti]);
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

	static function buildSymbolIndex(view:IrView):Array<ExportedSymbol> {
		var out:Array<ExportedSymbol> = [];
		var modules = view.program.modules;
		var mi = 0;
		while (mi < modules.length) {
			var mod = modules[mi];
			if (mod.name == "__extern__") {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
							if (cls.classKind == CKTopLevel) {
								var si = 0;
								while (si < cls.statics.length) {
									var sf = cls.statics[si];
									if (!sf.isExtern) {
										out.push({
											fullName: cls.fullName + "." + sf.name,
											shortName: sf.name,
											moduleName: mod.name,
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
								isValue: false
							});
						}
					case IDEnum(en):
						if (!IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.EXTERN)) {
							out.push({
								fullName: en.fullName,
								shortName: en.name,
								moduleName: mod.name,
								isValue: en.ctors.length > 0
							});
						}
					case IDTypedef(def):
						if (!IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.EXTERN)) {
							out.push({
								fullName: def.fullName,
								shortName: def.name,
								moduleName: mod.name,
								isValue: false
							});
						}
					case IDAbstract(abs):
						if (!IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
							out.push({
								fullName: abs.fullName,
								shortName: abs.name,
								moduleName: mod.name,
								isValue: false
							});
						}
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function collectLocalDeclNames(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		out:Array<String>
	):Void {
		switch (decl) {
			case DClass(c): addUniqueString(out, c.name);
			case DInterface(i): addUniqueString(out, i.name);
			case DEnum(e): addUniqueString(out, e.name);
			case DFunc(fn): addUniqueString(out, fn.name);
			case DConst(f): addUniqueString(out, f.name);
			case DTypeAlias(name, _, _, _, _): addUniqueString(out, name);
			case DTestSuite(name, _, _, _, _): addUniqueString(out, name);
			case DExt(ext):
				switch (ext) {
					case TDExportModifier(_, inner): collectLocalDeclNames(inner, out);
					case TDTypeAliasExport(name, _, _): addUniqueString(out, name);
					case TDTaggedUnionDecl(name, _, _): addUniqueString(out, name);
					case TDGenericEnumCompanion(name, _, _): addUniqueString(out, name);
					case TDRuntimeHelperDecl(_, _), TDExternBinding(_, _, _):
				}
		}
	}

	static function recordTypeRef(
		fullName:String,
		localName:String,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		if (containsString(localDecls, localName) || containsString(TS_BUILTIN_NAMES, localName)) {
			return;
		}
		if (containsString(RUNTIME_TYPE_SYMBOLS, localName)) {
			addRef(refs, "__runtime__", runtimeSpec, localName, false);
			return;
		}
		if (containsString(RUNTIME_VALUE_SYMBOLS, localName)) {
			addRef(refs, "__runtime__", runtimeSpec, localName, true);
			return;
		}
		if (fullName == "std.FsError" || localName == "FsError") {
			var fsRoute = EmitPlanBuilder.routeFor(plan, "std.FsError");
			var spec = (fromRoute != null && fsRoute != null)
				? ModulePathResolver.relativeImport(fromRoute, fsRoute)
				: ModulePathResolver.relativeFromTo(fromDir, ModulePathResolver.canonicalize(plan.rootOutDir, "std/FsError.ts"));
			addRef(refs, "std.FsError", spec, "FsError", false);
			return;
		}
		if (fullName == "std.UStringFault" || localName == "UStringFault") {
			var uRoute = EmitPlanBuilder.routeFor(plan, "std.UStringFault");
			var spec = (fromRoute != null && uRoute != null)
				? ModulePathResolver.relativeImport(fromRoute, uRoute)
				: ModulePathResolver.relativeFromTo(fromDir, ModulePathResolver.canonicalize(plan.rootOutDir, "std/UStringFault.ts"));
			addRef(refs, "std.UStringFault", spec, "UStringFault", false);
			return;
		}
		var sym = findSymbol(symbols, fullName, localName);
		if (sym == null || sym.moduleName == selfModule) {
			return;
		}
		var targetRoute = EmitPlanBuilder.routeFor(plan, sym.moduleName);
		if (targetRoute == null) {
			return;
		}
		var spec = fromRoute != null
			? ModulePathResolver.relativeImport(fromRoute, targetRoute)
			: ModulePathResolver.relativeFromTo(fromDir, targetRoute.canonicalAbsPath);
		addRef(refs, sym.moduleName, spec, sym.shortName, false);
	}

	static function recordValueRef(
		name:String,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		if (name.length == 0 || containsString(localDecls, name) || containsString(TS_BUILTIN_NAMES, name)) {
			return;
		}
		if (containsString(RUNTIME_VALUE_SYMBOLS, name)) {
			addRef(refs, "__runtime__", runtimeSpec, name, true);
			return;
		}
		var aliases = computeModuleAliases(selfModule, symbols);
		var ai = 0;
		while (ai < aliases.length) {
			if (aliases[ai].alias == name) {
				var asym = findSymbol(symbols, aliases[ai].fullName, "");
				if (asym != null && asym.moduleName != selfModule && asym.isValue) {
					var aTargetRoute = EmitPlanBuilder.routeFor(plan, asym.moduleName);
					if (aTargetRoute != null) {
						var aSpec = fromRoute != null
							? ModulePathResolver.relativeImport(fromRoute, aTargetRoute)
							: ModulePathResolver.relativeFromTo(fromDir, aTargetRoute.canonicalAbsPath);
						addRef(refs, asym.moduleName, aSpec, asym.shortName, true, aliases[ai].alias);
						return;
					}
				}
			}
			ai = ai + 1;
		}
		var sym = findSymbolByShortName(symbols, name, selfModule);
		if (sym == null || sym.moduleName == selfModule || !sym.isValue) {
			return;
		}
		var targetRoute = EmitPlanBuilder.routeFor(plan, sym.moduleName);
		if (targetRoute == null) {
			return;
		}
		var spec = fromRoute != null
			? ModulePathResolver.relativeImport(fromRoute, targetRoute)
			: ModulePathResolver.relativeFromTo(fromDir, targetRoute.canonicalAbsPath);
		addRef(refs, sym.moduleName, spec, sym.shortName, true);
	}

	static function collectDeclRefs(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		switch (decl) {
			case DClass(c):
				var tparams:Array<String> = [];
				collectTypeParamListRefs(c.typeParams, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				if (c.superType != null) {
					collectTypeRefs(c.superType, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (iface in c.interfaces) {
					collectTypeRefs(iface, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (f in c.statics) {
					collectFieldRefs(f, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (f in c.fields) {
					collectFieldRefs(f, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				if (c.ctor != null) {
					collectFuncRefs(c.ctor, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (m in c.staticMethods) {
					collectFuncRefs(m, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (m in c.methods) {
					collectFuncRefs(m, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case DInterface(i):
				var tparams:Array<String> = [];
				collectTypeParamListRefs(i.typeParams, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				for (si in i.superInterfaces) {
					collectTypeRefs(si, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (f in i.fields) {
					collectTypeRefs(f.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (m in i.methods) {
					collectFuncRefs(m, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case DEnum(en):
				var tparams:Array<String> = [];
				collectTypeParamListRefs(en.typeParams, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				for (v in en.variants) {
					for (f in v.fields) {
						collectTypeRefs(f.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					}
				}
			case DFunc(fn):
				collectFuncRefs(fn, [], selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case DConst(f):
				collectFieldRefs(f, [], selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case DTypeAlias(_, _, typeParams, target, _):
				var tparams:Array<String> = [];
				collectTypeParamListRefs(typeParams, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectTypeRefs(target, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in staticHelpers) {
					collectFuncRefs(h, [], selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (h in helpers) {
					collectFuncRefs(h, [], selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (tc in cases) {
					collectStmtListRefs(tc.body, [], selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case DExt(ext):
				switch (ext) {
					case TDExportModifier(_, inner):
						collectDeclRefs(inner, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TDTypeAliasExport(_, typeParams, target):
						var tparams:Array<String> = [];
						collectTypeParamListRefs(typeParams, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						collectTypeRefs(target, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TDTaggedUnionDecl(_, typeParams, variants):
						var tparams:Array<String> = [];
						collectTypeParamListRefs(typeParams, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						for (v in variants) {
							for (f in v.fields) {
								collectTypeRefs(f.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
							}
						}
					case TDGenericEnumCompanion(_, typeParams, variants):
						var tparams:Array<String> = [];
						collectTypeParamListRefs(typeParams, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						for (v in variants) {
							for (f in v.fields) {
								collectTypeRefs(f.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
							}
						}
					case TDRuntimeHelperDecl(_, _), TDExternBinding(_, _, _):
				}
		}
	}

	static function collectTypeParamListRefs(
		params:Array<TTypeParam<TsTyExt>>,
		tparamsOut:Array<String>,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		for (p in params) {
			addUniqueString(tparamsOut, p.name);
		}
		for (p in params) {
			for (b in p.bounds) {
				collectTypeRefs(b, tparamsOut, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			}
		}
	}

	static function collectFieldRefs(
		field:TField<TsStmtExt, TsExprExt, TsTyExt>,
		tparams:Array<String>,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		collectTypeRefs(field.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
		if (field.init != null) {
			collectExprRefs(field.init, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
		}
	}

	static function collectFuncRefs(
		fn:TFunc<TsStmtExt, TsExprExt, TsTyExt>,
		outerTParams:Array<String>,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		var tparams = outerTParams.copy();
		collectTypeParamListRefs(fn.typeParams, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
		for (p in fn.params) {
			collectTypeRefs(p.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
		}
		collectTypeRefs(fn.retType, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
		if (fn.body != null) {
			collectStmtListRefs(fn.body, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
		}
	}

	static function collectTypeRefs(
		ty:TType<TsTyExt>,
		tparams:Array<String>,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		switch (ty) {
			case TTyScalar(_) | TTyFloat(_, _) | TTyParam(_):
			case TTyNamed(fullName, localName, args):
				if (!containsString(tparams, localName)) {
					recordTypeRef(fullName, localName, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				for (a in args) {
					collectTypeRefs(a, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case TTyNullable(inner) | TTyArray(inner, _):
				collectTypeRefs(inner, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case TTyTuple(elems):
				for (e in elems) {
					collectTypeRefs(e, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case TTyFn(params, ret):
				for (p in params) {
					collectTypeRefs(p.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				collectTypeRefs(ret, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case TTyResult(ok, err):
				addRef(refs, "__runtime__", runtimeSpec, "BoringResult", false);
				collectTypeRefs(ok, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectTypeRefs(err, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case TTyExt(ext):
				switch (ext) {
					case TTUnion(members) | TTIntersection(members):
						for (m in members) {
							collectTypeRefs(m, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						}
					case TTReadonly(inner):
						collectTypeRefs(inner, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TTRecordType(fields):
						for (f in fields) {
							collectTypeRefs(f.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						}
					case TTLiteralStr(_) | TTUnknown | TTVoid:
				}
		}
	}

	static function collectStmtListRefs(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		tparams:Array<String>,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		for (s in stmts) {
			collectStmtRefs(s, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
		}
	}

	static function collectStmtRefs(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		tparams:Array<String>,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		switch (stmt) {
			case SLocal(_, ty, _, init, _):
				if (ty != null) {
					collectTypeRefs(ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				if (init != null) {
					collectExprRefs(init, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case SAssign(target, _, value, _):
				collectExprRefs(target, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectExprRefs(value, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case SExpr(expr, _):
				collectExprRefs(expr, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case SIf(cond, thenBranch, elseBranch, _):
				collectExprRefs(cond, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectStmtListRefs(thenBranch, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				if (elseBranch != null) {
					collectStmtListRefs(elseBranch, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case SWhile(cond, body, _):
				collectExprRefs(cond, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectStmtListRefs(body, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case SDoWhile(body, cond, _):
				collectStmtListRefs(body, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectExprRefs(cond, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case SForIter(_, iter, body, _):
				collectExprRefs(iter, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectStmtListRefs(body, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case SForRange(_, start, end, _, body, _):
				collectExprRefs(start, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectExprRefs(end, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectStmtListRefs(body, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case SSwitch(subject, arms, defaultArm, _):
				collectExprRefs(subject, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				for (arm in arms) {
					if (arm.guard != null) {
						collectExprRefs(arm.guard, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					}
					collectStmtListRefs(arm.body, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				if (defaultArm != null) {
					collectStmtListRefs(defaultArm, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case STryCatch(tryBody, _, catchType, catchBody, finallyBody, _):
				collectStmtListRefs(tryBody, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				if (catchType != null) {
					collectTypeRefs(catchType, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				collectStmtListRefs(catchBody, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				if (finallyBody != null) {
					collectStmtListRefs(finallyBody, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case SReturn(value, _):
				if (value != null) {
					collectExprRefs(value, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case SThrow(value, _):
				collectExprRefs(value, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case SBreak(_) | SContinue(_) | SComment(_):
			case SBlock(stmts, _):
				collectStmtListRefs(stmts, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(_, init):
						collectExprRefs(init, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TSTaggedUnionSwitch(subject, _, cases, defaultBody):
						collectExprRefs(subject, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						for (c in cases) {
							collectStmtListRefs(c.body, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						}
						if (defaultBody != null) {
							collectStmtListRefs(defaultBody, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						}
					case TSForOf(_, iter, body):
						collectExprRefs(iter, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						collectStmtListRefs(body, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TSStringBufReturnThread(_, callExpr):
						collectExprRefs(callExpr, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TSLabeledLoop(_, loop):
						collectStmtRefs(loop, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TSLabeledBreak(_):
				}
		}
	}

	static function collectExprRefs(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		tparams:Array<String>,
		selfModule:String,
		localDecls:Array<String>,
		symbols:Array<ExportedSymbol>,
		plan:EmitPlan,
		fromRoute:Null<brbr.pipeline.EmitPlan.ModuleRoute>,
		fromDir:String,
		runtimeSpec:String,
		refs:Array<CollectedImportRef>
	):Void {
		switch (expr.kind) {
			case ELit(_):
			case EIdent(name):
				recordValueRef(name, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case EQualifiedIdent(qualifier, _):
				recordValueRef(qualifier, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case EField(recv, _):
				collectExprRefs(recv, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case EIndex(recv, index):
				collectExprRefs(recv, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectExprRefs(index, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case ECall(target, args):
				switch (target) {
					case TCTFreeFunc(name, _):
						recordValueRef(name, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TCTMethod(recv, _):
						collectExprRefs(recv, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TCTStaticMethod(typeName, _):
						recordValueRef(typeName, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TCTClosure(callee):
						collectExprRefs(callee, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TCTNew(typeName, typeArgs):
						recordValueRef(typeName, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						for (ta in typeArgs) {
							collectTypeRefs(ta, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						}
				}
				for (a in args) {
					collectExprRefs(a, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case EUnary(_, operand):
				collectExprRefs(operand, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case EBinary(_, left, right):
				collectExprRefs(left, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectExprRefs(right, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) {
					collectExprRefs(el, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case ERecordLit(_, fields):
				for (f in fields) {
					collectExprRefs(f.value, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case ECond(cond, thenExpr, elseExpr):
				collectExprRefs(cond, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectExprRefs(thenExpr, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectExprRefs(elseExpr, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case ECast(inner, targetType, _):
				collectExprRefs(inner, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				collectTypeRefs(targetType, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
			case ELambda(params, retType, body):
				for (p in params) {
					collectTypeRefs(p.ty, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
				collectTypeRefs(retType, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				switch (body) {
					case TLBExpr(e):
						collectExprRefs(e, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TLBBlock(stmts):
						collectStmtListRefs(stmts, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case EBlockExpr(stmts, tail):
				collectStmtListRefs(stmts, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				if (tail != null) {
					collectExprRefs(tail, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
				}
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner) | TETypeof(inner) | TEMathFround(inner):
						collectExprRefs(inner, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TEInlineObjectLit(fields):
						for (f in fields) {
							collectExprRefs(f.value, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						}
					case TERuntimeHelperCall(_, args):
						for (a in args) {
							collectExprRefs(a, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						}
					case TEOptionalChain(recv, _):
						collectExprRefs(recv, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TENullishCoalesce(left, right) | TEStrictEq(left, right, _):
						collectExprRefs(left, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						collectExprRefs(right, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
					case TETemplateLit(_, exprs):
						for (e in exprs) {
							collectExprRefs(e, tparams, selfModule, localDecls, symbols, plan, fromRoute, fromDir, runtimeSpec, refs);
						}
				}
		}
	}

	static function findSymbol(symbols:Array<ExportedSymbol>, fullName:String, shortName:String):Null<ExportedSymbol> {
		var i = 0;
		while (i < symbols.length) {
			if (symbols[i].fullName == fullName) {
				return symbols[i];
			}
			i = i + 1;
		}
		return findSymbolByShortName(symbols, shortName);
	}

	static function findSymbolByShortName(
		symbols:Array<ExportedSymbol>,
		shortName:String,
		?selfModule:String
	):Null<ExportedSymbol> {
		var selfPkg = "";
		if (selfModule != null) {
			var dot = selfModule.lastIndexOf(".");
			if (dot > 0) {
				selfPkg = selfModule.substr(0, dot + 1);
			}
		}
		var firstMatch:Null<ExportedSymbol> = null;
		var i = 0;
		while (i < symbols.length) {
			var s = symbols[i];
			if (s.shortName == shortName) {
				if (selfPkg != "" && StringTools.startsWith(s.moduleName, selfPkg)) {
					return s;
				}
				if (firstMatch == null) {
					firstMatch = s;
				}
			}
			i = i + 1;
		}
		return firstMatch;
	}

	static function addRef(
		refs:Array<CollectedImportRef>,
		moduleName:String,
		canonicalPath:String,
		name:String,
		isValue:Bool,
		?alias:String
	):Void {
		var i = 0;
		while (i < refs.length) {
			var r = refs[i];
			if (r.name == name && r.alias == alias) {
				if (r.canonicalPath == canonicalPath) {
					if (isValue) {
						r.isValue = true;
					}
				} else if (isValue && !r.isValue) {
					r.moduleName = moduleName;
					r.canonicalPath = canonicalPath;
					r.isValue = true;
				}
				return;
			}
			i = i + 1;
		}
		refs.push({
			moduleName: moduleName,
			canonicalPath: canonicalPath,
			name: name,
			alias: alias,
			isValue: isValue
		});
	}

	static function hasImportItem(items:Array<TImportItem>, name:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i].name == name && items[i].alias == null) {
				return true;
			}
			i = i + 1;
		}
		return false;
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
}

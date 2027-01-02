package brbr.targets.kotlin.lower;

import bir.IrAst.IrExpr;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.EmitSink.EmittedFile;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinEmitOrigin;
import brbr.targets.kotlin.KotlinEmitOrigin.KotlinCoerceEvent;
import brbr.targets.kotlin.ast.KotlinExt.KotlinDeclExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinExprExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinStmtExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt;
import brbr.targets.kotlin.ast.KotlinPrinterDecl;
import brbr.targets.kotlin.lower.KotlinLowerControlAndDecl.KotlinLowerCtx;
import brbr.targets.kotlin.lower.KotlinLowerExpr.KotlinLowerExprCallbacks;
import brbr.targets.kotlin.passes.KotlinAstPasses;
import brbr.targets.kotlin.passes.KotlinSmartCast;

/**
 * End-to-end Kotlin Target AST pipeline connecting `SymbolOwnershipTable`,
 * `EmitPlan`, `KotlinLowerType`, `KotlinLowerExpr`, `KotlinLowerControlAndDecl`,
 * `KotlinAstPasses`, and `KotlinPrinterDecl.printFile`.
 */
class KotlinAstPipeline {
	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan,
		float32:Bool = false
	):TProgram<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var files:Array<TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var modules = view.program.modules;
		var i = 0;
		while (i < modules.length) {
			files.push(lowerModule(modules[i], view, ownership, plan, null, float32));
			i = i + 1;
		}
		KotlinLowerControlAndDecl.downgradeCrossModulePrivateTypeAliases(files, KotlinLowerControlAndDecl.collectProgramInternalTypes(view));
		return {
			target: TTKotlin,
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
		plan:EmitPlan,
		?runtimePackage:String,
		float32:Bool = false
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var ctx = buildCtx(view, ownership, float32);
		var prevFloatBits = KotlinLowerExpr.activeFloatBits;
		var prevRuntimePkg = KotlinLowerExpr.activeRuntimePackage;
		KotlinLowerExpr.activeFloatBits = float32 ? 32 : 64;
		KotlinLowerExpr.activeRuntimePackage = (runtimePackage != null && runtimePackage != "") ? runtimePackage : "boring.runtime";
		var file = KotlinLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
		KotlinLowerExpr.activeFloatBits = prevFloatBits;
		KotlinLowerExpr.activeRuntimePackage = prevRuntimePkg;
		var imports = collectCrossPackageImports(mod, view, plan, runtimePackage);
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

	public static function optimizeProgram(
		prog:TProgram<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TProgram<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return KotlinAstPasses.run(prog);
	}

	public static function optimizeFile(
		file:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return KotlinAstPasses.runFile(file);
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan,
		?runtimePackage:String,
		float32:Bool = false
	):String {
		return emitModuleWithOrigin(mod, view, ownership, plan, runtimePackage, float32).content;
	}

	public static function emitModuleWithOrigin(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan,
		?runtimePackage:String,
		float32:Bool = false,
		?dropSmartCast:String
	):{content:String, coerceEvents:Array<KotlinCoerceEvent>} {
		var lowered = lowerModule(mod, view, ownership, plan, runtimePackage, float32);
		var optimized = optimizeFile(lowered);
		optimized = KotlinSmartCast.runFile(optimized, buildSmartCastEnv(mod, view, plan, lowered.isTest, dropSmartCast));
		KotlinEmitOrigin.begin();
		var printed = KotlinPrinterDecl.printFile(optimized);
		var events = KotlinEmitOrigin.end();
		if (runtimePackage != null && runtimePackage.length > 0 && printed.length > 0) {
			printed = ensureRuntimeImports(printed, runtimePackage, view, mod, events);
		}
		return {content: printed, coerceEvents: events};
	}


	static function buildSmartCastEnv(
		selfMod:IrModule,
		view:IrView,
		plan:EmitPlan,
		selfIsTest:Bool,
		dropClause:Null<String>
	):brbr.targets.kotlin.passes.KotlinSmartCast.SmartCastEnv {
		var selfPkg = packageOf(selfMod.name);
		function resolveClass(name:String):Null<{fullName:String, cls:bir.IrAst.IrClassDecl}> {
			var direct = view.getClass(name);
			if (direct != null) return {fullName: name, cls: direct};
			if (selfPkg.length > 0) {
				var pkgName = selfPkg + "." + name;
				var c = view.getClass(pkgName);
				if (c != null) return {fullName: pkgName, cls: c};
			}
			for (imp in selfMod.imports) {
				if (shortNameOf(imp) == name) {
					var c = view.getClass(imp);
					if (c != null) return {fullName: imp, cls: c};
				}
			}
			for (m in view.program.modules) {
				for (d in m.decls) {
					switch (d) {
						case IDClass(cls) if (cls.name == name):
							var fn = (packageOf(m.name).length > 0 ? packageOf(m.name) + "." : "") + cls.name;
							return {fullName: fn, cls: cls};
						case _:
					}
				}
			}
			return null;
		}
		return {
			isFinalField: function(clsName:String, fieldName:String):Bool {
				var resolved = resolveClass(clsName);
				if (resolved == null) return false;
				for (f in resolved.cls.fields) {
					if (f.name == fieldName) {
						return switch (f.kind) {
							case IFKVar(isFinal, _): f.isFinal || isFinal;
							case IFKMethod(_): false;
						};
					}
				}
				return false;
			},
			isSameUnit: function(clsName:String):Bool {
				var resolved = resolveClass(clsName);
				if (resolved == null) return false;
				var entry = view.getType(resolved.fullName);
				if (entry == null) return false;
				var route = EmitPlanBuilder.routeFor(plan, entry.moduleName);
				if (route == null) return false;
				return route.isTest == selfIsTest;
			},
			dropClause: dropClause
		};
	}

	static function ensureRuntimeImports(
		source:String,
		runtimePackage:String,
		view:IrView,
		selfMod:IrModule,
		?events:Array<KotlinCoerceEvent>
	):String {
		var symbols = [
			"BoringResult",
			"UString",
			"UStringFault",
			"SortedSetTable",
			"SortedMapTable",
			"SortedSetTableBuilder",
			"SortedMapTableBuilder",
			"SortedMap",
			"SortedSet",
			"SortedTable",
			"mapBuilder",
			"setBuilder",
			"compareInts",
			"compareStrings"
		];
		var extra:Array<String> = [];
		var i = 0;
		while (i < symbols.length) {
			var sym = symbols[i];
			var impLine = "import " + runtimePackage + "." + sym;
			if (source.indexOf(impLine + "\n") < 0 && hasIdentToken(source, sym) && source.indexOf("fun " + sym + "(") < 0) {
				extra.push(impLine);
			}
			i = i + 1;
		}
		var selfDot = selfMod.name.lastIndexOf(".");
		var selfPkg = selfDot >= 0 ? selfMod.name.substr(0, selfDot) : "";
		var mi = 0;
		while (mi < view.program.modules.length) {
			var m = view.program.modules[mi];
			var mDot = m.name.lastIndexOf(".");
			var mPkg = mDot >= 0 ? m.name.substr(0, mDot) : "";
			if (mPkg.length > 0 && mPkg != selfPkg) {
				var di = 0;
				while (di < m.decls.length) {
					switch (m.decls[di]) {
						case IDAbstract(abs):
							var absImpLine = "import " + mPkg + "." + abs.name;
							if (source.indexOf(absImpLine + "\n") < 0 && hasIdentToken(source, abs.name)) {
								extra.push(absImpLine);
							}
							var implName = abs.name + "_Impl_";
							var impLine = "import " + mPkg + "." + implName;
							if (source.indexOf(impLine) < 0 && hasIdentToken(source, implName)) {
								extra.push(impLine);
							}
						case _:
					}
					di = di + 1;
				}
			}
			mi = mi + 1;
		}
		if (extra.length == 0) {
			return source;
		}
		var pkgIdx = source.indexOf("\npackage ");
		if (pkgIdx < 0) {
			if (StringTools.startsWith(source, "package ")) {
				pkgIdx = 0;
			} else {
				if (events != null) {
					KotlinEmitOrigin.shiftAfterLine(events, 0, extra.length);
				}
				return extra.join("\n") + "\n" + source;
			}
		} else {
			pkgIdx = pkgIdx + 1;
		}
		var lineEnd = source.indexOf("\n", pkgIdx);
		if (lineEnd < 0) {
			return source + "\n" + extra.join("\n") + "\n";
		}
		if (events != null) {
			var headerLine = 1;
			var li = 0;
			while (li < lineEnd) {
				if (source.charCodeAt(li) == 10) {
					headerLine = headerLine + 1;
				}
				li = li + 1;
			}
			KotlinEmitOrigin.shiftAfterLine(events, headerLine, extra.length + 1);
		}
		return source.substr(0, lineEnd + 1) + "\n" + extra.join("\n") + "\n" + source.substr(lineEnd + 1);
	}

	static function hasIdentToken(text:String, ident:String):Bool {
		var pos = 0;
		while (pos < text.length) {
			var idx = text.indexOf(ident, pos);
			if (idx < 0) {
				return false;
			}
			var beforeOk = idx == 0 || !isIdentChar(text.charCodeAt(idx - 1));
			var afterIdx = idx + ident.length;
			var afterOk = afterIdx >= text.length || !isIdentChar(text.charCodeAt(afterIdx));
			if (beforeOk && afterOk) {
				return true;
			}
			pos = idx + ident.length;
		}
		return false;
	}

	static function isIdentChar(code:Null<Int>):Bool {
		if (code == null) {
			return false;
		}
		return (code >= 48 && code <= 57)
			|| (code >= 65 && code <= 90)
			|| (code >= 97 && code <= 122)
			|| code == 95;
	}

	public static function emitModule(
		mod:IrModule,
		view:IrView,
		?ownership:SymbolOwnershipTable
	):String {
		var effectiveOwnership = ownership != null
			? ownership
			: SymbolOwnershipTable.buildFromIrView(view, TTKotlin);
		var builder = new EmitPlanBuilder(TTKotlin, ".", null, false);
		builder.addModule(mod.name, false, modulePath(mod.name));
		var plan = builder.build();
		return emitModuleToString(mod, view, effectiveOwnership, plan);
	}

	public static function emitProgram(
		prog:IrProgram,
		?view:IrView
	):Array<EmittedFile> {
		var effectiveView = view != null ? view : new IrView(prog);
		var ownership = SymbolOwnershipTable.buildFromIrView(effectiveView, TTKotlin);
		var builder = new EmitPlanBuilder(TTKotlin, ".", null, false);
		var i = 0;
		while (i < prog.modules.length) {
			var mod = prog.modules[i];
			builder.addModule(mod.name, false, modulePath(mod.name));
			i = i + 1;
		}
		var plan = builder.build();
		var lowered = lowerProgram(effectiveView, ownership, plan);
		var optimized = optimizeProgram(lowered);
		var out:Array<EmittedFile> = [];
		var j = 0;
		while (j < optimized.files.length) {
			var file = optimized.files[j];
			out.push({
				path: file.outputPath,
				content: KotlinPrinterDecl.printFile(file)
			});
			j = j + 1;
		}
		return out;
	}

	public static function buildCtx(
		view:IrView,
		ownership:SymbolOwnershipTable,
		float32:Bool = false
	):KotlinLowerCtx {
		var typeLowerer = new KotlinLowerType(view, ownership, float32);
		var lowerTypeNullFn:Null<IrType>->TType<KotlinTyExt> = function(t:Null<IrType>):TType<KotlinTyExt> {
			return typeLowerer.lowerType(t);
		};
		var lowerTypeFn:IrType->TType<KotlinTyExt> = function(t:IrType):TType<KotlinTyExt> {
			return typeLowerer.lowerType(t);
		};
		var isSealedFn:String->Bool = function(fullName:String):Bool {
			var decl = view.getEnum(fullName);
			if (decl == null) {
				return false;
			}
			var idx = 0;
			while (idx < decl.ctors.length) {
				if (decl.ctors[idx].args.length > 0) {
					return true;
				}
				idx = idx + 1;
			}
			return false;
		};
		var lowerExprFn:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = null;
		var ctxRef:Null<KotlinLowerCtx> = null;
		var lowerStmtFn:IrExpr->TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = function(e:IrExpr):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
			var activeCtx = ctxRef;
			if (activeCtx == null) {
				return SExpr(lowerExprFn(e), e.span);
			}
			return KotlinLowerControlAndDecl.lowerStmt(e, activeCtx);
		};
		var callbacks:KotlinLowerExprCallbacks = {
			lowerExpr: function(e:IrExpr):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
				return lowerExprFn(e);
			},
			lowerType: lowerTypeNullFn,
			ownership: ownership,
			lowerStmt: lowerStmtFn,
			view: view
		};
		lowerExprFn = function(e:IrExpr):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
			return KotlinLowerExpr.lowerExpr(e, callbacks);
		};
		ctxRef = {
			lowerType: lowerTypeFn,
			lowerExpr: lowerExprFn,
			ownership: ownership,
			isSealedEnum: isSealedFn,
			isPrivateType: KotlinLowerControlAndDecl.collectProgramInternalTypes(view),
			view: view
		};
		return ctxRef;
	}

	public static function modulePath(moduleName:String):String {
		return moduleName.split(".").join("/") + ".kt";
	}

	static function packageOf(moduleName:String):String {
		var dot = moduleName.lastIndexOf(".");
		return dot > 0 ? moduleName.substr(0, dot) : "";
	}

	static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot >= 0 && dot + 1 < fullName.length ? fullName.substr(dot + 1) : fullName;
	}

	public static function isRuntimeShimType(name:String):Bool {
		return switch (name) {
			case "FPHelper" | "BytesBuffer" | "Console" | "Env" | "Process" | "ProcessEnv" | "ProcessResult" | "Fs"
				| "Sha256" | "EReg" | "BoringResult" | "SortedMap" | "SortedMapBuilder"
				| "SortedSet" | "SortedSetBuilder" | "SortedTable" | "SortedMapTable" | "SortedMapTableBuilder"
				| "SortedSetTable" | "SortedSetTableBuilder"
				| "Test" | "TestTraceRecorder" | "UStringRT" | "UStringCodec" | "UString" | "UStringFault" | "ListFill":
				true;
			case _:
				false;
		};
	}

	/**
	 * Returns true when `moduleName` is backed by a Kotlin runtime shim
	 * and must not be emitted as a standalone generated file in either
	 * the main or test source tree.
	 */
	public static function isRuntimeShimModule(moduleName:String):Bool {
		if (KotlinImports.isShimModule(moduleName)) {
			return true;
		}
		var shortName = shortNameOf(moduleName);
		if (shortName == "TestTraceRecorder" || !isRuntimeShimType(shortName)) {
			return false;
		}
		var pkg = packageOf(moduleName);
		return pkg == "std" || pkg == "haxe.io" || pkg == "haxe.crypto";
	}

	static function collectCrossPackageImports(
		mod:IrModule,
		view:IrView,
		plan:EmitPlan,
		runtimePackage:Null<String>
	):Array<TImport> {
		var selfPkg = packageOf(mod.name);
		var importPaths:Array<String> = [];
		var importSymbols:Array<String> = [];
		var usedRuntime = false;
		var usedTestRuntime = false;

		function addImport(pkg:String, symbol:String):Void {
			if (pkg.length == 0 || pkg == selfPkg || symbol.length == 0) {
				return;
			}
			var fullKey = pkg + "." + symbol;
			if (view != null && view.getModule(fullKey) != null && view.getClass(fullKey) == null && view.getEnum(fullKey) == null && view.getTypedef(fullKey) == null) {
				return;
			}
			if (importPaths.indexOf(fullKey) < 0) {
				importPaths.push(fullKey);
				importSymbols.push(symbol);
			}
		}

		function recordFullName(fullName:String):Void {
			switch (fullName) {
				case "Array" | "std.Array" | "Float32" | "std.Float32" | "BytesView" | "std.BytesView"
					| "ReadOnlyInt32View" | "std.ReadOnlyInt32View" | "ReadOnlySlice" | "std.ReadOnlySlice":
					return;
				case _:
			}
			var shortSym = shortNameOf(fullName);
			if (shortSym == "Test") {
				usedTestRuntime = true;
				return;
			}
			if (fullName == "std.IntRange" || fullName == "IntRange") {
				return;
			}
			if (shortSym == "Graphemes") {
				if (mod.name != "runtime.Graphemes" && selfPkg != "runtime") {
					addImport("runtime", "Graphemes");
				}
				return;
			}
			if (isRuntimeShimType(shortSym) && runtimePackage != null && runtimePackage != "") {
				if (shortSym == "TestTraceRecorder") {
					var trEntry = view.getType(fullName);
					if (trEntry != null) {
						var trPkg = packageOf(trEntry.moduleName);
						if (trPkg != selfPkg && trPkg.length > 0) {
							addImport(trPkg, shortSym);
						}
					}
					return;
				}
				usedRuntime = true;
				var mappedSym = switch (shortSym) {
					case "SortedMapBuilder": "SortedMapTableBuilder";
					case "SortedSetBuilder": "SortedSetTableBuilder";
					case "UStringRT" | "UStringCodec": "UString";
					case _: shortSym;
				};
				addImport(runtimePackage, mappedSym);
				return;
			}
			var entry = view.getType(fullName);
			if (entry != null) {
				if (entry.moduleName == mod.name) {
					return;
				}
				var targetRoute = EmitPlanBuilder.routeFor(plan, entry.moduleName);
				if (targetRoute != null) {
					var targetPkg = packageOf(entry.moduleName);
					if (targetPkg.length > 0 && targetPkg != selfPkg) {
						addImport(targetPkg, shortNameOf(fullName));
					}
				}
			} else {
				var modPkg = packageOf(fullName);
				if (modPkg.length > 0 && modPkg != selfPkg) {
					var modRoute = EmitPlanBuilder.routeFor(plan, fullName);
					if (modRoute != null) {
						addImport(modPkg, shortSym);
					}
				}
			}
		}

		function visitType(ty:Null<IrType>):Void {
			if (ty == null) {
				return;
			}
			switch (ty) {
				case TClass(fullName, params) | TInterface(fullName, params) | TEnum(fullName, params):
					recordFullName(fullName);
					var i = 0;
					while (i < params.length) {
						visitType(params[i]);
						i = i + 1;
					}
				case TAbstract(fullName, params, underlying):
					recordFullName(fullName);
					var i = 0;
					while (i < params.length) {
						visitType(params[i]);
						i = i + 1;
					}
					visitType(underlying);
				case TTypedef(_, fullName, params, target):
					recordFullName(fullName);
					var i = 0;
					while (i < params.length) {
						visitType(params[i]);
						i = i + 1;
					}
					visitType(target);
				case TNull(inner) | TTypeRef(inner):
					visitType(inner);
				case TFn(args, ret):
					var i = 0;
					while (i < args.length) {
						visitType(args[i].ty);
						i = i + 1;
					}
					visitType(ret);
				case TAnon(_, fields):
					var i = 0;
					while (i < fields.length) {
						visitType(fields[i].ty);
						i = i + 1;
					}
				case _:
			}
		}

		function visitExpr(e:IrExpr):Void {
			visitType(e.ty);
			switch (e.kind) {
				case ETypeExpr(fullName):
					recordFullName(fullName);
				case ENew(classFullName, _, args):
					recordFullName(classFullName);
					var i = 0;
					while (i < args.length) {
						visitExpr(args[i]);
						i = i + 1;
					}
				case ELocal(v):
					visitType(v.ty);
				case EArray(target, index):
					visitExpr(target);
					visitExpr(index);
				case EBinOp(_, lhs, rhs):
					visitExpr(lhs);
					visitExpr(rhs);
				case EUnOp(_, _, op):
					visitExpr(op);
				case EField(target, fieldName, isStatic):
					if (isStatic) {
						switch (target.kind) {
							case ETypeExpr(fullName):
								var tCls = view.getClass(fullName);
								if (tCls != null) {
									for (sf in tCls.statics) {
										if (sf.name == fieldName && IrView.hasMeta(sf.meta, ":topLevel")) {
											var isHoistedConst = switch (sf.kind) {
												case IFKVar(isFinalStatic, isConstStatic):
													isFinalStatic || isConstStatic || sf.isFinal;
												case _: false;
											};
											if (isHoistedConst) {
												var tEntry = view.getType(fullName);
												var tPkg = tEntry != null ? packageOf(tEntry.moduleName) : packageOf(fullName);
												if (tPkg != "" && tPkg != selfPkg) {
													addImport(tPkg, KotlinNameEscape.escape(fieldName));
												}
												return;
											}
										}
									}
								}
							case _:
						}
					}
					visitExpr(target);
				case ECall(callee, args):
					visitExpr(callee);
					var i = 0;
					while (i < args.length) {
						visitExpr(args[i]);
						i = i + 1;
					}
				case EFunction(func):
					var i = 0;
					while (i < func.args.length) {
						visitType(func.args[i].ty);
						i = i + 1;
					}
					visitType(func.retTy);
					if (func.body != null) {
						visitExpr(func.body);
					}
				case EVar(v, init):
					visitType(v.ty);
					if (init != null) {
						visitExpr(init);
					}
				case EBlock(stmts):
					var i = 0;
					while (i < stmts.length) {
						visitExpr(stmts[i]);
						i = i + 1;
					}
				case EIf(cond, thenB, elseB):
					visitExpr(cond);
					visitExpr(thenB);
					if (elseB != null) {
						visitExpr(elseB);
					}
				case EWhile(cond, body, _):
					visitExpr(cond);
					visitExpr(body);
				case ERangeFor(iterVar, startExpr, endExpr, body):
					visitType(iterVar.ty);
					visitExpr(startExpr);
					visitExpr(endExpr);
					visitExpr(body);
				case ESwitch(subj, cases, defBody, _):
					visitExpr(subj);
					var ci = 0;
					while (ci < cases.length) {
						var vi = 0;
						while (vi < cases[ci].values.length) {
							visitExpr(cases[ci].values[vi]);
							vi = vi + 1;
						}
						visitExpr(cases[ci].body);
						ci = ci + 1;
					}
					if (defBody != null) {
						visitExpr(defBody);
					}
				case ETry(body, catches):
					visitExpr(body);
					var ki = 0;
					while (ki < catches.length) {
						visitType(catches[ki].local.ty);
						visitExpr(catches[ki].body);
						ki = ki + 1;
					}
				case EReturn(val):
					if (val != null) {
						visitExpr(val);
					}
				case EThrow(val):
					visitExpr(val);
				case ECast(inner, targetTy, _):
					visitExpr(inner);
					visitType(targetTy);
				case EArrayDecl(elems):
					var i = 0;
					while (i < elems.length) {
						visitExpr(elems[i]);
						i = i + 1;
					}
				case EObjectDecl(_, fields):
					var i = 0;
					while (i < fields.length) {
						visitExpr(fields[i].expr);
						i = i + 1;
					}
				case EEnumIndex(inner):
					visitExpr(inner);
				case EEnumParameter(inner, enumFullName, _, _):
					visitExpr(inner);
					recordFullName(enumFullName);
				case EMeta(_, inner):
					visitExpr(inner);
				case EConst(_) | EBreak | EContinue:
			}
		}

		function visitField(f:bir.IrAst.IrField):Void {
			visitType(f.ty);
			if (f.init != null) {
				visitExpr(f.init);
			}
			switch (f.kind) {
				case IFKMethod(func):
					var i = 0;
					while (i < func.args.length) {
						visitType(func.args[i].ty);
						i = i + 1;
					}
					visitType(func.retTy);
					if (func.body != null) {
						visitExpr(func.body);
					}
				case IFKVar(_, _):
			}
		}

		var ii = 0;
		while (ii < mod.imports.length) {
			var impMod = mod.imports[ii];
			if (impMod != "std.decimal" && impMod != "std.json" && impMod != "std.bytes"
				&& impMod != "std.unicode" && impMod != "std.time" && impMod != "std.typed") {
				var impCls = view.getClass(impMod);
				var allTopLevel = impCls != null && impCls.ctor == null && impCls.fields.length == 0 && impCls.statics.length > 0;
				if (allTopLevel) {
					for (sf in impCls.statics) {
						var isHoistedConst = IrView.hasMeta(sf.meta, ":topLevel") && switch (sf.kind) {
							case IFKVar(isFinalStatic, isConstStatic):
								isFinalStatic || isConstStatic || sf.isFinal;
							case _: false;
						};
						if (!isHoistedConst) {
							allTopLevel = false;
							break;
						}
					}
				}
				if (!allTopLevel) {
					recordFullName(impMod);
				}
			}
			ii = ii + 1;
		}
		var di = 0;
		while (di < mod.decls.length) {
			switch (mod.decls[di]) {
				case IDClass(cls) | IDInterface(cls):
					if (cls.superClass != null) {
						visitType(cls.superClass);
					}
					var ifi = 0;
					while (ifi < cls.interfaces.length) {
						visitType(cls.interfaces[ifi]);
						ifi = ifi + 1;
					}
					if (cls.ctor != null) {
						visitField(cls.ctor);
					}
					var fi = 0;
					while (fi < cls.fields.length) {
						visitField(cls.fields[fi]);
						fi = fi + 1;
					}
					var si = 0;
					while (si < cls.statics.length) {
						visitField(cls.statics[si]);
						si = si + 1;
					}
				case IDEnum(en):
					var ci = 0;
					while (ci < en.ctors.length) {
						var ai = 0;
						while (ai < en.ctors[ci].args.length) {
							visitType(en.ctors[ci].args[ai].ty);
							ai = ai + 1;
						}
						ci = ci + 1;
					}
				case IDTypedef(def):
					visitType(def.target);
				case IDAbstract(abs):
					visitType(abs.underlying);
			}
			di = di + 1;
		}

		if (usedTestRuntime && runtimePackage != null && runtimePackage != "") {
			addImport(runtimePackage + ".test", "Test");
		}
		if (usedRuntime && runtimePackage != null && runtimePackage != "") {
			// Already added per-symbol above.
		}

		// Deterministic insertion sort by full import key.
		var a = 1;
		while (a < importPaths.length) {
			var curP = importPaths[a];
			var curS = importSymbols[a];
			var b = a - 1;
			while (b >= 0 && importPaths[b] > curP) {
				importPaths[b + 1] = importPaths[b];
				importSymbols[b + 1] = importSymbols[b];
				b = b - 1;
			}
			importPaths[b + 1] = curP;
			importSymbols[b + 1] = curS;
			a = a + 1;
		}

		var out:Array<TImport> = [];
		var oi = 0;
		while (oi < importPaths.length) {
			var full = importPaths[oi];
			out.push({
				kind: TIKModule,
				canonicalPath: full,
				sortKey: full,
				isTestOnly: false
			});
			oi = oi + 1;
		}
		return out;
	}
}

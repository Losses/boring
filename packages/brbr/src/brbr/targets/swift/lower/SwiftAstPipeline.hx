package brbr.targets.swift.lower;

import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;
import brbr.targets.swift.ast.SwiftPrinterDecl;
import brbr.targets.swift.ast.SwiftPrinterExpr;
import brbr.targets.swift.ast.SwiftPrinterType;
import brbr.targets.swift.lower.SwiftLowerControlAndDecl.SwiftLowerCtx;
import brbr.targets.swift.passes.SwiftAstPasses;

typedef EmittedFile = {
	path:String,
	content:String
}

/**
 * End-to-end Swift Target AST pipeline connecting `SymbolOwnershipTable`,
 * `EmitPlanBuilder`, `SwiftLowerType`, `SwiftLowerExpr`,
 * `SwiftLowerControlAndDecl`, `SwiftAstPasses`, and
 * `SwiftPrinterDecl.printFile`.
 */
class SwiftAstPipeline {
	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan,
		?testImportModule:String,
		?isTestModuleFn:String->Bool,
		useF32:Bool = false
	):TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var files = new Array<TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		SwiftLowerControlAndDecl.canonicalStructTypedefs = new Map();
		SwiftLowerControlAndDecl.canonicalStructTypedefVis = new Map();
		var prevImport = SwiftLowerType.activeTestImportModule;
		var prevLibCheck = SwiftLowerType.activeLibraryModuleCheck;
		var i = 0;
		while (i < view.program.modules.length) {
			var mod = view.program.modules[i];
			if (testImportModule != null && testImportModule.length > 0 && isTestModuleFn != null && isTestModuleFn(mod.name)) {
				SwiftLowerType.activeTestImportModule = testImportModule;
				SwiftLowerType.activeLibraryModuleCheck = function(m:String):Bool {
					return !isTestModuleFn(m)
						&& !brbr.targets.swift.SwiftImports.isResidentModule(m)
						&& !brbr.targets.swift.SwiftImports.isTestResidentModule(m)
						&& !brbr.pipeline.SymbolOwnershipTable.isRuntimeProvidedStdModule(m);
				};
			} else {
				SwiftLowerType.activeTestImportModule = "";
				SwiftLowerType.activeLibraryModuleCheck = null;
			}
			files.push(lowerModule(mod, view, ownership, plan, useF32));
			i = i + 1;
		}
		SwiftLowerType.activeTestImportModule = prevImport;
		SwiftLowerType.activeLibraryModuleCheck = prevLibCheck;
		SwiftLowerControlAndDecl.downgradeCrossModulePrivateTypeAliases(files);
		var grants = new Array<TAccessGrant>();
		var gmi = 0;
		while (gmi < view.program.modules.length) {
			var gmod = view.program.modules[gmi];
			var gdi = 0;
			while (gdi < gmod.decls.length) {
				switch (gmod.decls[gdi]) {
					case IDClass(gcls) | IDInterface(gcls):
						var mei = 0;
						while (mei < gcls.meta.length) {
							var entry = gcls.meta[mei];
							if (entry.name == ":access" && entry.params.length > 0) {
								var raw = StringTools.trim(entry.params[0]);
								if (raw.length > 0) {
									grants.push({moduleName: gmod.name, targetSymbol: raw, kind: "access"});
								}
							}
							mei = mei + 1;
						}
					case _:
				}
				gdi = gdi + 1;
			}
			gmi = gmi + 1;
		}
		return {
			target: TTSwift,
			files: files,
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: grants,
			externBindings: []
		};
	}

	public static function lowerModule(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan,
		useF32:Bool = false
	):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var prevBeepMode = SwiftLowerType.activeBeepFloatRoleMode;
		SwiftLowerType.activeBeepFloatRoleMode = isBeepModule(mod, view != null ? view.program : null);
		var ctx = buildCtx(view, ownership, useF32);
		var file = SwiftLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
		SwiftLowerType.activeBeepFloatRoleMode = prevBeepMode;
		return file;
	}

	static function hasBeepMeta(meta:Null<Array<bir.IrAst.IrMetaEntry>>):Bool {
		if (meta == null) return false;
		for (m in meta) {
			if (m.name == "beep" || m.name == ":beep" || m.name == "beep_module" || m.name == ":beep_module" || m.name == "host" || m.name == ":host") {
				return true;
			}
		}
		return false;
	}

	public static function isBeepModule(mod:IrModule, ?prog:IrProgram):Bool {
		if (mod == null) {
			return false;
		}
		if (mod.filePath != null && StringTools.endsWith(mod.filePath.toLowerCase(), ".beep")) {
			return true;
		}
		if (mod.name == "__beep_builtins__") {
			return true;
		}
		if (mod.decls != null) {
			for (d in mod.decls) {
				var matched = switch (d) {
					case IDClass(cls): hasBeepMeta(cls.meta);
					case IDInterface(iface): hasBeepMeta(iface.meta);
					case IDEnum(en): hasBeepMeta(en.meta);
					case IDAbstract(abs): hasBeepMeta(abs.meta);
					case IDTypedef(td): hasBeepMeta(td.meta);
				};
				if (matched) {
					return true;
				}
			}
		}
		if (mod.filePath != null && StringTools.endsWith(mod.filePath.toLowerCase(), ".hx")) {
			return false;
		}
		if (prog != null && (prog.resultEscape == bir.IrTypes.ResultEscapeKind.REValueResult || prog.ownership != null)) {
			return true;
		}
		return false;
	}

	public static function programHasBeepModules(prog:Null<IrProgram>):Bool {
		if (prog == null || prog.modules == null) return false;
		for (m in prog.modules) {
			if (isBeepModule(m, prog)) {
				return true;
			}
		}
		return false;
	}

	public static function programHasNonBeepModules(prog:Null<IrProgram>):Bool {
		if (prog == null || prog.modules == null) return false;
		for (m in prog.modules) {
			if (!isBeepModule(m, prog)) {
				return true;
			}
		}
		return false;
	}

	public static function optimizeProgram(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return SwiftAstPasses.run(prog);
	}

	public static function optimizeFile(
		file:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return SwiftAstPasses.runFile(file);
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):String {
		var lowered = lowerModule(mod, view, ownership, plan);
		var optimized = optimizeFile(lowered);
		return SwiftPrinterDecl.printFile(optimized);
	}

	public static function emitModule(
		mod:IrModule,
		view:IrView,
		?ownership:SymbolOwnershipTable
	):String {
		var resolvedOwnership = ownership != null ? ownership : SymbolOwnershipTable.buildFromIrView(view, TTSwift);
		var planBuilder = new EmitPlanBuilder(TTSwift, ".", null, false);
		planBuilder.addModule(mod.name, false, moduleRelPath(mod.name));
		var plan = planBuilder.build();
		return emitModuleToString(mod, view, resolvedOwnership, plan);
	}

	public static function emitProgram(
		prog:IrProgram,
		?view:IrView,
		?testImportModule:String,
		?isTestModuleFn:String->Bool,
		useF32:Bool = false
	):Array<EmittedFile> {
		var resolvedView = view != null ? view : new IrView(prog);
		var ownership = SymbolOwnershipTable.buildFromIrView(resolvedView, TTSwift);
		var planBuilder = new EmitPlanBuilder(TTSwift, ".", null, false);
		var i = 0;
		while (i < prog.modules.length) {
			var mod = prog.modules[i];
			var modIsTest = isTestModuleFn != null && isTestModuleFn(mod.name);
			planBuilder.addModule(mod.name, modIsTest, moduleRelPath(mod.name));
			i = i + 1;
		}
		var plan = planBuilder.build();
		var lowered = lowerProgram(resolvedView, ownership, plan, testImportModule, isTestModuleFn, useF32);
		var prevPassImport = brbr.targets.swift.passes.SwiftAstPasses.activeTestImportModule;
		brbr.targets.swift.passes.SwiftAstPasses.activeTestImportModule = (testImportModule != null) ? testImportModule : "";
		var optimized = optimizeProgram(lowered);
		brbr.targets.swift.passes.SwiftAstPasses.activeTestImportModule = prevPassImport;
		if (testImportModule != null && testImportModule.length > 0 && isTestModuleFn != null) {
			promoteSplitPackageVisibility(optimized, isTestModuleFn);
		}
		SwiftPrinterDecl.computeEquatableTypes(optimized.files);
		var out = new Array<EmittedFile>();
		var fi = 0;
		while (fi < optimized.files.length) {
			var f = optimized.files[fi];
			if (f.moduleName != "__extern__") {
				var body = SwiftPrinterDecl.printFile(f);
				var modExts = collectAbstractStaticExtensions(prog, function(m:String):Bool {
					return m == f.moduleName;
				}, useF32);
				if (modExts.length > 0) {
					body = body + "\n" + modExts.join("\n");
				}
				out.push({
					path: f.outputPath,
					content: body
				});
			}
			fi = fi + 1;
		}
		return out;
	}

	static function packagePrefixOf(moduleName:String):String {
		var dot = moduleName.lastIndexOf(".");
		return dot >= 0 ? moduleName.substr(0, dot) : "";
	}

	static function promoteVis(vis:TVisibility):TVisibility {
		return switch (vis) {
			case TVInternal | TVPackage: TVPublic;
			case _: vis;
		};
	}

	static function promoteSplitPackageVisibility(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		isTestModuleFn:String->Bool
	):Void {
		var testPackages = new Map<String, Bool>();
		for (f in prog.files) {
			if (isTestModuleFn(f.moduleName)) {
				testPackages.set(packagePrefixOf(f.moduleName), true);
			}
		}
		for (f in prog.files) {
			if (f.moduleName == "__extern__" || isTestModuleFn(f.moduleName)) continue;
			if (!testPackages.exists(packagePrefixOf(f.moduleName))) continue;
			for (decl in f.decls) {
				switch (decl) {
					case DClass(c):
						c.visibility = promoteVis(c.visibility);
						if (c.ctor != null) c.ctor.visibility = promoteVis(c.ctor.visibility);
						for (fld in c.fields) fld.visibility = promoteVis(fld.visibility);
						for (st in c.statics) st.visibility = promoteVis(st.visibility);
						for (m in c.methods) m.visibility = promoteVis(m.visibility);
						for (sm in c.staticMethods) sm.visibility = promoteVis(sm.visibility);
					case DInterface(iface):
						iface.visibility = promoteVis(iface.visibility);
						for (m in iface.methods) m.visibility = promoteVis(m.visibility);
					case DEnum(en):
						en.visibility = promoteVis(en.visibility);
					case DFunc(fn):
						fn.visibility = promoteVis(fn.visibility);
					case DConst(fld):
						fld.visibility = promoteVis(fld.visibility);
					case DExt(SDIndirectEnum(en)):
						en.visibility = promoteVis(en.visibility);
					case _:
				}
			}
		}
		// Fixed-point promotion: any module-private/internal type referenced
		// directly or transitively by a public declaration or public member is
		// promoted to public so split-package public APIs stay visible.
		var collectTypeNames:TType<SwiftTyExt>->Map<String, Bool>->Void = null;
		collectTypeNames = function(ty:Null<TType<SwiftTyExt>>, out:Map<String, Bool>):Void {
			if (ty == null) return;
			switch (ty) {
				case TTyNamed(full, raw, args):
					if (full != null && full.length > 0) {
						out.set(full, true);
						var dot = full.lastIndexOf(".");
						if (dot >= 0) out.set(full.substr(dot + 1), true);
					}
					if (raw != null && raw.length > 0) {
						out.set(raw, true);
						var rdot = raw.lastIndexOf(".");
						if (rdot >= 0) out.set(raw.substr(rdot + 1), true);
					}
					for (a in args) collectTypeNames(a, out);
				case TTyNullable(inner) | TTyArray(inner, _):
					collectTypeNames(inner, out);
				case TTyResult(ok, err):
					collectTypeNames(ok, out);
					collectTypeNames(err, out);
				case TTyTuple(items):
					for (it in items) collectTypeNames(it, out);
				case TTyFn(params, ret):
					for (p in params) collectTypeNames(p.ty, out);
					collectTypeNames(ret, out);
				case _:
			}
		};
		var collectFuncNames = function(fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, out:Map<String, Bool>):Void {
			collectTypeNames(fn.retType, out);
			for (p in fn.params) collectTypeNames(p.ty, out);
		};
		var required = new Map<String, Bool>();
		var changed = true;
		while (changed) {
			changed = false;
			for (f in prog.files) {
				if (f.moduleName == "__extern__" || isTestModuleFn(f.moduleName)) continue;
				for (decl in f.decls) {
					switch (decl) {
						case DTypeAlias(name, vis, _, target, _):
							if (vis == TVPublic) collectTypeNames(target, required);
						case DClass(c):
							if (c.visibility == TVPublic) {
								if (c.ctor != null && c.ctor.visibility == TVPublic) collectFuncNames(c.ctor, required);
								for (fld in c.fields) if (fld.visibility == TVPublic) collectTypeNames(fld.ty, required);
								for (st in c.statics) if (st.visibility == TVPublic) collectTypeNames(st.ty, required);
								for (m in c.methods) if (m.visibility == TVPublic) collectFuncNames(m, required);
								for (sm in c.staticMethods) if (sm.visibility == TVPublic) collectFuncNames(sm, required);
							}
						case DInterface(iface):
							if (iface.visibility == TVPublic) {
								for (m in iface.methods) if (m.visibility == TVPublic) collectFuncNames(m, required);
							}
						case DFunc(fn):
							if (fn.visibility == TVPublic) collectFuncNames(fn, required);
						case DConst(fld):
							if (fld.visibility == TVPublic) collectTypeNames(fld.ty, required);
						case _:
					}
				}
			}
			for (f in prog.files) {
				if (f.moduleName == "__extern__" || isTestModuleFn(f.moduleName)) continue;
				var i = 0;
				while (i < f.decls.length) {
					switch (f.decls[i]) {
						case DTypeAlias(name, vis, tps, target, span) if (vis != TVPublic && required.exists(name)):
							f.decls[i] = DTypeAlias(name, TVPublic, tps, target, span);
							collectTypeNames(target, required);
							changed = true;
						case DClass(c) if (c.visibility != TVPublic && required.exists(c.name)):
							c.visibility = TVPublic;
							if (c.ctor != null) c.ctor.visibility = promoteVis(c.ctor.visibility);
							for (fld in c.fields) fld.visibility = promoteVis(fld.visibility);
							for (st in c.statics) st.visibility = promoteVis(st.visibility);
							for (m in c.methods) m.visibility = promoteVis(m.visibility);
							for (sm in c.staticMethods) sm.visibility = promoteVis(sm.visibility);
							changed = true;
						case DInterface(iface) if (iface.visibility != TVPublic && required.exists(iface.name)):
							iface.visibility = TVPublic;
							for (m in iface.methods) m.visibility = promoteVis(m.visibility);
							changed = true;
						case DEnum(en) if (en.visibility != TVPublic && required.exists(en.name)):
							en.visibility = TVPublic;
							changed = true;
						case DExt(SDIndirectEnum(en)) if (en.visibility != TVPublic && required.exists(en.name)):
							en.visibility = TVPublic;
							changed = true;
						case _:
					}
					i = i + 1;
				}
			}
		}
	}

	public static function buildCtx(
		view:IrView,
		ownership:SymbolOwnershipTable,
		useF32:Bool = false
	):SwiftLowerCtx {
		var typeLowerer = new SwiftLowerType(view, ownership, useF32);
		var lowerTypeNullable:Null<IrType>->TType<SwiftTyExt> = function(t:Null<IrType>):TType<SwiftTyExt> {
			return typeLowerer.lowerType(t);
		};
		var lowerTypeNonNull:IrType->TType<SwiftTyExt> = function(t:IrType):TType<SwiftTyExt> {
			return typeLowerer.lowerType(t);
		};

		var recursiveNames = collectProgramRecursiveEnums(view);
		var isRecursiveEnumFn:String->Bool = function(fullName:String):Bool {
			var idx = 0;
			while (idx < recursiveNames.length) {
				if (recursiveNames[idx] == fullName) {
					return true;
				}
				idx = idx + 1;
			}
			return false;
		};

		var throwingNames = collectThrowingMethods(view);
		var inoutMasks = collectCalleeInoutMasks(view);
		var localClosureInoutMasks = new Map<Int, Int>();
		var localVarTypes = new Map<Int, IrType>();
		collectLocalInoutAndVarTypes(view, localClosureInoutMasks, localVarTypes);

		var resolveCalleeInoutMask:IrExpr->Int = function(callee:IrExpr):Int {
			return switch (callee.kind) {
				case ELocal(v):
					var localMask = localClosureInoutMasks.get(v.id);
					if (localMask != null && localMask != 0) {
						return localMask;
					}
					var fnMask = fnTypeInoutMask(v.ty);
					if (fnMask != 0) {
						return fnMask;
					}
					var topMask = inoutMasks.get(v.name);
					topMask != null ? topMask : 0;
				case EField(target, fieldName, isStatic):
					var ownerName = switch (target.kind) {
						case ETypeExpr(fullName): fullName;
						case ELocal(v):
							var vt = localVarTypes.get(v.id);
							typeClassFullName(vt != null ? vt : target.ty);
						case _:
							typeClassFullName(target.ty);
					};
					if (ownerName != null) {
						var m = lookupInoutMaskInHierarchy(view, inoutMasks, ownerName, fieldName, isStatic);
						if (m != 0) return m;
					}
					var ftMask = fnTypeInoutMask(callee.ty);
					if (ftMask != 0) return ftMask;
					0;
				case _:
					fnTypeInoutMask(callee.ty);
			};
		};

		var lowerExprFn:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = null;
		var ctx:SwiftLowerCtx = {
			lowerType: lowerTypeNonNull,
			lowerExpr: function(e:IrExpr):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
				return lowerExprFn(e);
			},
			ownership: ownership,
			isRecursiveEnum: isRecursiveEnumFn
		};

		lowerExprFn = function(e:IrExpr):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return switch (e.kind) {
				case EFunction(func):
					SwiftLowerControlAndDecl.lowerFunctionExpr(func, e.ty, e.span, ctx);
				case EBlock(stmts):
					CoreAst.mkExpr(
						EBlockExpr(SwiftLowerControlAndDecl.lowerBlock(stmts, ctx), null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case ESwitch(subj, cases, defBody, _):
					CoreAst.mkExpr(
						EBlockExpr([SwiftLowerControlAndDecl.lowerReturnSwitch(subj, cases, defBody, e.span, ctx)], null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case EVar(_, _) | EWhile(_, _, _) | ERangeFor(_, _, _, _) | ETry(_, _) | EReturn(_) | EBreak | EContinue | EThrow(_):
					CoreAst.mkExpr(
						EBlockExpr([SwiftLowerControlAndDecl.lowerStmt(e, ctx)], null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case ECall(callee, args):
					if (SwiftLowerExpr.isVmOnlyOpExpr(e)) {
						var isMove = switch (callee.kind) {
							case ELocal(v): SwiftLowerExpr.isVmMoveOpName(v.name);
							case EField(_, fieldName, _): SwiftLowerExpr.isVmMoveOpName(fieldName);
							case ETypeExpr(fullName):
								var dot = fullName.lastIndexOf(".");
								var shortName = dot < 0 ? fullName : fullName.substr(dot + 1);
								SwiftLowerExpr.isVmMoveOpName(shortName);
							case _: false;
						};
						if (isMove && args.length > 0) {
							lowerExprFn(args[0]);
						} else {
							CoreAst.mkExpr(ETupleLit([]), CoreAst.voidType(), e.span);
						}
					} else {
						var interopExpr = lowerInteropCall(callee, args, e.ty, e.span, view, ownership, lowerExprFn, lowerTypeNullable);
						if (interopExpr != null) {
							interopExpr;
						} else {
							var callExpr = SwiftLowerExpr.lower(e, lowerExprFn, lowerTypeNullable, ownership, resolveCalleeInoutMask);
							var key = callKey(callee);
							if (key != null && containsStr(throwingNames, key)) {
								SwiftLowerExpr.lowerTry(STKTrying, callExpr, callExpr.ty, e.span);
							} else {
								callExpr;
							}
						}
					}
				case EField(target, fieldName, true):
					var interopField = lowerInteropStaticField(target, fieldName, e.ty, e.span, view, lowerTypeNullable);
					if (interopField != null) {
						interopField;
					} else {
						SwiftLowerExpr.lower(e, lowerExprFn, lowerTypeNullable, ownership, resolveCalleeInoutMask);
					}
				case EMeta(meta, inner):
					if (SwiftLowerExpr.isVmMoveMetaName(meta.name)) {
						lowerExprFn(inner);
					} else if (SwiftLowerExpr.isVmOnlyOpExpr(e)) {
						CoreAst.mkExpr(ETupleLit([]), CoreAst.voidType(), e.span);
					} else {
						lowerExprFn(inner);
					}
				case _:
					SwiftLowerExpr.lower(e, lowerExprFn, lowerTypeNullable, ownership, resolveCalleeInoutMask);
			};
		};

		return ctx;
	}

	/**
	 * Generates compact Swift runtime support for TAST-emitted programs:
	 * string/array helpers, String Error conformance, and inline enum
	 * index/parameter helpers for every enum declared in `prog`.
	 */

	static function extractMetaStringParam(meta:Array<bir.IrAst.IrMetaEntry>, name:String):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < meta.length) {
			var m = meta[i];
			if (m.name == name) {
				var j = 0;
				while (j < m.params.length) {
					out.push(m.params[j]);
					j = j + 1;
				}
			}
			i = i + 1;
		}
		return out;
	}

	static function unwrapIrNull(ty:Null<IrType>):Null<IrType> {
		if (ty == null) return null;
		return switch (ty) {
			case TNull(inner): unwrapIrNull(inner);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				unwrapIrNull(params[0]);
			case _: ty;
		};
	}

	static function lowerInteropStaticField(
		target:IrExpr,
		fieldName:String,
		fieldTy:IrType,
		span:bir.IrAst.IrSpan,
		view:IrView,
		lowerTypeNullable:Null<IrType>->TType<SwiftTyExt>
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var ownerName = switch (target.kind) {
			case ETypeExpr(fn): fn;
			case _: null;
		};
		if (ownerName == null) return null;
		var cls = view.getClass(ownerName);
		if (cls == null || !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) return null;
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (sf.name == fieldName) {
				if (IrView.hasMeta(sf.meta, ":topLevel")) {
					var swiftNames = extractMetaStringParam(sf.meta, ":swiftName");
					if (swiftNames.length == 1 && swiftNames[0].length > 0) {
						return CoreAst.mkExpr(EIdent(swiftNames[0]), lowerTypeNullable(fieldTy), span);
					}
				}
				break;
			}
			si = si + 1;
		}
		return null;
	}

	static function isSwiftOutType(ty:Null<IrType>):Bool {
		var inner = unwrapIrNull(ty);
		if (inner == null) return false;
		return switch (inner) {
			case TClass(fullName, _): fullName == "swift.Out" || fullName == "Out";
			case TAbstract(fullName, _, _): fullName == "swift.Out" || fullName == "Out";
			case _: false;
		};
	}

	static function isIrNullLit(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICNull): true;
			case _: false;
		};
	}

	static function isIrAbstractOf(ty:Null<IrType>, targetAbsName:String):Bool {
		var inner = unwrapIrNull(ty);
		if (inner == null) return false;
		return switch (inner) {
			case TAbstract(absName, _, _): absName == targetAbsName;
			case _: false;
		};
	}

	static function parseBracketMethodName(bracketTemplate:String):Null<String> {
		if (StringTools.startsWith(bracketTemplate, "$0.")) {
			var rest = bracketTemplate.substr(3);
			var sp = rest.indexOf(" ");
			if (sp > 0) return rest.substr(0, sp);
			var lp = rest.indexOf("(");
			if (lp > 0) return rest.substr(0, lp);
		}
		return null;
	}

	static function lowerInteropCall(
		callee:IrExpr,
		args:Array<IrExpr>,
		retTy:IrType,
		span:bir.IrAst.IrSpan,
		view:IrView,
		ownership:SymbolOwnershipTable,
		lowerExprFn:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerTypeNullable:Null<IrType>->TType<SwiftTyExt>
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var opaqueMethod:Null<String> = switch (callee.kind) {
			case EField(target, fieldName, true):
				var owner = switch (target.kind) {
					case ETypeExpr(fn): fn;
					case _: null;
				};
				(owner == "swift.Opaque" || owner == "Opaque") ? fieldName : null;
			case ETypeExpr(fullName):
				if (StringTools.startsWith(fullName, "swift.Opaque.")) fullName.substr("swift.Opaque.".length);
				else if (StringTools.startsWith(fullName, "Opaque.")) fullName.substr("Opaque.".length);
				else null;
			case _: null;
		};
		if (opaqueMethod != null && args.length == 1) {
			if (opaqueMethod == "passUnretained") {
				var outTy = lowerTypeNullable(retTy);
				var arg0 = lowerExprFn(args[0]);
				var arg0IsNullable = switch (args[0].ty) {
					case TNull(_): true;
					case TAbstract(n, _, _): n == "Null" || n == "StdTypes.Null";
					case _: false;
				};
				if (arg0IsNullable) {
					var arg0Str = SwiftPrinterExpr.printRootExpr(arg0);
					if (!StringTools.endsWith(arg0Str, "!")) {
						arg0 = CoreAst.mkExpr(EIdent(arg0Str + "!"), arg0.ty, args[0].span);
					}
				}
				var unmanagedCall = CoreAst.mkExpr(ECall(TCTStaticMethod("Unmanaged", "passUnretained"), [arg0]), outTy, span);
				var toOpaqueCall = CoreAst.mkExpr(ECall(TCTMethod(unmanagedCall, "toOpaque"), []), outTy, span);
				return CoreAst.mkExpr(ECall(TCTFreeFunc("UnsafeRawPointer", null), [toOpaqueCall]), outTy, span);
			}
			if (opaqueMethod == "takeUnretained") {
				var outTy = lowerTypeNullable(retTy);
				var arg0 = lowerExprFn(args[0]);
				var arg0IsNullable = switch (args[0].ty) {
					case TNull(_): true;
					case TAbstract(n, _, _): n == "Null" || n == "StdTypes.Null";
					case _: false;
				};
				var arg0IsOutValue = switch (args[0].kind) {
					case EField(recv, "value", false): isSwiftOutType(recv.ty);
					case _: false;
				};
				if (arg0IsNullable || arg0IsOutValue) {
					var arg0Str = SwiftPrinterExpr.printRootExpr(arg0);
					if (!StringTools.endsWith(arg0Str, "!")) {
						arg0 = CoreAst.mkExpr(EIdent(arg0Str + "!"), arg0.ty, args[0].span);
					}
				}
				var innerIr = unwrapIrNull(retTy);
				var targetName:Null<String> = null;
				if (innerIr != null) {
					switch (innerIr) {
						case TAbstract(absName, _, _):
							var absDecl = view.getAbstract(absName);
							if (absDecl != null) {
								var nt = extractMetaStringParam(absDecl.meta, ":swiftNativeType");
								if (nt.length == 1 && nt[0].length > 0) targetName = nt[0];
							}
						case _:
					}
				}
				if (targetName == null) {
					var unwrapped = switch (outTy) {
						case TTyNullable(inner): inner;
						case _: outTy;
					};
					targetName = SwiftPrinterType.printType(unwrapped);
				}
				var fromOpTy = TTyNamed("Unmanaged<" + targetName + ">", "Unmanaged<" + targetName + ">", []);
				var fromOp = CoreAst.mkExpr(ECall(TCTStaticMethod("Unmanaged<" + targetName + ">", "fromOpaque"), [arg0]), fromOpTy, span);
				return CoreAst.mkExpr(ECall(TCTMethod(fromOp, "takeUnretainedValue"), []), outTy, span);
			}
		}

		// Handle swift.Buffer<T> static/instance operations.
		switch (callee.kind) {
			case ETypeExpr(fn) if (args.length == 2 && (fn == "swift.Buffer.alloc" || fn == "Buffer.alloc")):
				var elemTyStr = switch (unwrapIrNull(retTy)) {
					case TClass(_, params) | TAbstract(_, params, _) if (params.length == 1):
						SwiftPrinterType.printType(lowerTypeNullable(params[0]));
					case _: "Any";
				};
				var countStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(args[0]));
				var outTy = lowerTypeNullable(retTy);
				return CoreAst.mkExpr(
					EIdent("UnsafeMutablePointer<" + elemTyStr + ">.allocate(capacity: Int(" + countStr + "))"),
					outTy,
					span
				);
			case EField(target, "alloc", true) if (args.length == 2):
				var owner = switch (target.kind) {
					case ETypeExpr(fn): fn;
					case _: null;
				};
				if (owner == "swift.Buffer" || owner == "Buffer") {
					var elemTyStr = switch (unwrapIrNull(retTy)) {
						case TClass(_, params) | TAbstract(_, params, _) if (params.length == 1):
							SwiftPrinterType.printType(lowerTypeNullable(params[0]));
						case _: "Any";
					};
					var countStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(args[0]));
					var outTy = lowerTypeNullable(retTy);
					return CoreAst.mkExpr(
						EIdent("UnsafeMutablePointer<" + elemTyStr + ">.allocate(capacity: Int(" + countStr + "))"),
						outTy,
						span
					);
				}
			case EField(target, "get", false) if (args.length == 1):
				var tInner = unwrapIrNull(target.ty);
				var isBuf = switch (tInner) {
					case TClass(fn, _) | TAbstract(fn, _, _): fn == "swift.Buffer" || fn == "Buffer";
					case _: false;
				};
				if (isBuf) {
					var tStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(target));
					var iStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(args[0]));
					var elemTy = switch (tInner) {
						case TClass(_, params) | TAbstract(_, params, _) if (params.length == 1):
							lowerTypeNullable(params[0]);
						case _: lowerTypeNullable(retTy);
					};
					return CoreAst.mkExpr(EIdent(tStr + "[Int(" + iStr + ")]"), elemTy, span);
				}
			case EField(target, "set", false) if (args.length == 2):
				var tInner = unwrapIrNull(target.ty);
				var isBuf = switch (tInner) {
					case TClass(fn, _) | TAbstract(fn, _, _): fn == "swift.Buffer" || fn == "Buffer";
					case _: false;
				};
				if (isBuf) {
					var tStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(target));
					var iStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(args[0]));
					var vStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(args[1]));
					return CoreAst.mkExpr(EIdent(tStr + "[Int(" + iStr + ")] = " + vStr), CoreAst.voidType(), span);
				}
			case EField(target, "free", false) if (args.length == 1):
				var tInner = unwrapIrNull(target.ty);
				var isBuf = switch (tInner) {
					case TClass(fn, _) | TAbstract(fn, _, _): fn == "swift.Buffer" || fn == "Buffer";
					case _: false;
				};
				if (isBuf) {
					var tStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(target));
					var cStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(args[0]));
					return CoreAst.mkExpr(
						EIdent(tStr + ".deinitialize(count: Int(" + cStr + ")); " + tStr + ".deallocate()"),
						CoreAst.voidType(),
						span
					);
				}
			case _:
		}

		switch (callee.kind) {
			case EField(target, fieldName, true):
				var ownerName = switch (target.kind) {
					case ETypeExpr(fn): fn;
					case _: null;
				};
				if (ownerName == null) return null;
				var cls = view.getClass(ownerName);
				if (cls == null || !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) return null;
				var field:Null<IrField> = null;
				var si = 0;
				while (si < cls.statics.length) {
					if (cls.statics[si].name == fieldName) {
						field = cls.statics[si];
						break;
					}
					si = si + 1;
				}
				if (field == null) return null;
				var isTopLevel = IrView.hasMeta(field.meta, ":topLevel");
				var swiftNames = extractMetaStringParam(field.meta, ":swiftName");
				var hasSwiftName = isTopLevel && swiftNames.length == 1 && swiftNames[0].length > 0;
				var paramArgs = switch (field.ty) {
					case TFn(pTys, _): pTys;
					case _: [];
				};
				var rawLabels = extractMetaStringParam(field.meta, ":swiftLabels");
				var labels:Array<String> = (rawLabels.length == 1 && rawLabels[0].length > 0) ? rawLabels[0].split("|") : [];
				var bridges:Array<Null<{value:String, bound:String, argExpr:String, nativeTy:String, methodName:Null<String>}>> = [];
				var valueBridges:Array<Null<String>> = [];
				var outFlags:Array<Bool> = [];
				var anyBridge = false;
				var anyOut = false;
				var pi = 0;
				while (pi < args.length && pi < paramArgs.length) {
					var pIr = unwrapIrNull(paramArgs[pi].ty);
					var bEntry:Null<{value:String, bound:String, argExpr:String, nativeTy:String, methodName:Null<String>}> = null;
					var vbExpr:Null<String> = null;
					var isOut = isSwiftOutType(paramArgs[pi].ty) && !isIrNullLit(args[pi]);
					if (isOut) anyOut = true;
					if (!isOut && pIr != null && !isIrNullLit(args[pi])) {
						switch (pIr) {
							case TAbstract(absName, _, _):
								var absDecl = view.getAbstract(absName);
								if (absDecl != null && !isIrAbstractOf(args[pi].ty, absName)) {
									var bp = extractMetaStringParam(absDecl.meta, ":swiftBridge");
									if (bp.length == 2 && bp[1].length > 0) {
										var loweredStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(args[pi]));
										var argIsStr = switch (unwrapIrNull(args[pi].ty)) {
											case TString: true;
											case TClass(fn, _): fn == "String" || fn == "StdTypes.String" || fn == "std.String";
											case _: false;
										};
										var sub = (argIsStr && StringTools.contains(bp[1], "String(decoding: $0, as: UTF16.self)"))
											? "Array(" + loweredStr + ".utf16)"
											: loweredStr;
										vbExpr = StringTools.replace(bp[1], "$0", sub);
										anyBridge = true;
									} else if (bp.length == 4) {
										var nt = extractMetaStringParam(absDecl.meta, ":swiftNativeType");
										var nativeName = (nt.length == 1 && nt[0].length > 0) ? nt[0] : "Any";
										var bName = "_b" + pi;
										var loweredStr = SwiftPrinterExpr.printRootExpr(lowerExprFn(args[pi]));
										var argIsStr = switch (unwrapIrNull(args[pi].ty)) {
											case TString: true;
											case TClass(fn, _): fn == "String" || fn == "StdTypes.String" || fn == "std.String";
											case _: false;
										};
										var bSub = (argIsStr && StringTools.contains(bp[1], "String(decoding: $0, as: UTF16.self)"))
											? "Array(" + loweredStr + ".utf16)"
											: loweredStr;
										var valStr = StringTools.replace(bp[1], "$0", bSub);
										if (StringTools.contains(bp[2], "withUnsafePointer(to: $0)")) {
											bEntry = {
												value: bp[1],
												bound: bName,
												argExpr: StringTools.replace(bp[3], "$1", bName),
												nativeTy: nativeName,
												methodName: null
											};
											anyBridge = true;
										} else {
											var methodName = parseBracketMethodName(bp[2]);
											if (methodName != null) {
												if (methodName == "withUnsafeBufferPointer" && argIsStr && !StringTools.contains(valStr, ".utf16")) {
													valStr = "Array(" + valStr + ".utf16)";
												}
												bEntry = {
													value: valStr,
													bound: bName,
													argExpr: StringTools.replace(bp[3], "$1", bName),
													nativeTy: nativeName,
													methodName: methodName
												};
												anyBridge = true;
											}
										}
									}
								}
							case _:
						}
					}
					bridges.push(bEntry);
					valueBridges.push(vbExpr);
					outFlags.push(isOut);
					pi = pi + 1;
				}
				if (!hasSwiftName && !anyBridge && !anyOut && labels.length == 0) return null;
				var outTy = lowerTypeNullable(retTy);
				var anyTy:TType<SwiftTyExt> = TTyNamed("", "Any", []);
				var loweredArgs:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
				var ai = 0;
				while (ai < args.length) {
					var b = ai < bridges.length ? bridges[ai] : null;
					var vb = ai < valueBridges.length ? valueBridges[ai] : null;
					var isOut = ai < outFlags.length ? outFlags[ai] : false;
					if (b != null) {
						loweredArgs.push(CoreAst.mkExpr(EIdent(b.argExpr), TTyNamed("", b.nativeTy, []), args[ai].span));
					} else if (vb != null) {
						loweredArgs.push(CoreAst.mkExpr(EIdent(vb), anyTy, args[ai].span));
					} else if (isOut) {
						var loweredArg = lowerExprFn(args[ai]);
						loweredArgs.push(CoreAst.mkExpr(EIdent("&" + SwiftPrinterExpr.printRootExpr(loweredArg) + ".value"), loweredArg.ty, args[ai].span));
					} else {
						loweredArgs.push(lowerExprFn(args[ai]));
					}
					ai = ai + 1;
				}
				var fnName = hasSwiftName ? swiftNames[0] : fieldName;
				var callTarget = isTopLevel
					? TCTFreeFunc(SwiftNameEscape.escape(fnName), null)
					: TCTStaticMethod(SymbolOwnershipTable.shortNameOf(ownerName), SwiftNameEscape.escape(fnName));
				var curExpr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>;
				if (labels.length == loweredArgs.length && labels.length > 0) {
					var labeledArgs:Array<{label:Null<String>, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}> = [];
					var li = 0;
					while (li < loweredArgs.length) {
						var lbl = labels[li];
						labeledArgs.push({label: (lbl == "" || lbl == "_") ? null : lbl, value: loweredArgs[li]});
						li = li + 1;
					}
					curExpr = CoreAst.mkExpr(EExt(SELabeledCall(callTarget, labeledArgs)), outTy, span);
				} else {
					curExpr = CoreAst.mkExpr(ECall(callTarget, loweredArgs), outTy, span);
				}
				var bi = bridges.length - 1;
				while (bi >= 0) {
					var b = bridges[bi];
					if (b != null) {
						var closureParam:TParam<SwiftTyExt> = {
							name: b.bound,
							label: null,
							ty: TTyNamed("", b.nativeTy, []),
							isOptional: false,
							isMutable: false,
							isInout: false,
							defaultExpr: null,
							span: span
						};
						var closure = CoreAst.mkExpr(
							EExt(SESwiftClosure([closureParam], null, false, [SReturn(curExpr, span)])),
							outTy,
							span
						);
						if (b.methodName != null) {
							var bodyStr = SwiftPrinterExpr.printRootExpr(curExpr);
							var tcStr = b.value + "." + b.methodName + " { " + b.bound + " in\n      return " + bodyStr + "\n    }";
							curExpr = CoreAst.mkExpr(EIdent(tcStr), outTy, span);
						} else {
							curExpr = CoreAst.mkExpr(
								EExt(SELabeledCall(TCTFreeFunc("withUnsafePointer", null), [
									{label: "to", value: CoreAst.mkExpr(EIdent(b.value), anyTy, span)},
									{label: null, value: closure}
								])),
								outTy,
								span
							);
						}
					}
					bi = bi - 1;
				}
				return curExpr;
			case _:
				return null;
		}
	}

	public static function emitTastHelpers(prog:IrProgram, ?includeModule:String->Bool, useF32:Bool = false):String {
		var swiftResultTy = (programHasBeepModules(prog) && !programHasNonBeepModules(prog)) ? "Swift.Result" : "Result";
		var swiftRealTy = useF32 ? "Float" : "Double";
		var lines:Array<String> = [
			"// Generated by the brbr Swift Target AST pipeline. Do not edit.",
			"",
			"import Foundation",
			"#if canImport(Darwin)",
			"import Darwin",
			"#endif",
			"",
			"extension String: @retroactive Error {}",
			"extension Array: @retroactive Error where Element: Error {}",
			"extension String { @inline(__always) public func get_length() -> Int32 { return boringStrLen(self) } }",
			"",
			"@inline(__always) public func boringSplit(_ s: String, _ sep: String) -> [String] {",
			"  if sep.isEmpty {",
			"    return s.utf16.map { String(decoding: [$0], as: UTF16.self) }",
			"  }",
			"  var out: [String] = []",
			"  var start = s.startIndex",
			"  while let r = s.range(of: sep, range: start..<s.endIndex) {",
			"    out.append(String(s[start..<r.lowerBound]))",
			"    start = r.upperBound",
			"  }",
			"  out.append(String(s[start..<s.endIndex]))",
			"  return out",
			"}",
			"",
			"private final class _BoringStrMeta {",
			"  let str: String",
			"  let basePtr: UnsafePointer<UInt8>",
			"  let byteLen: Int",
			"  let isAscii: Bool",
			"  let utf16Len: Int32",
			"  init(_ s: String, _ ptr: UnsafePointer<UInt8>, _ buf: UnsafeBufferPointer<UInt8>) {",
			"    self.str = s",
			"    self.basePtr = ptr",
			"    self.byteLen = buf.count",
			"    var ascii = true",
			"    var n: Int32 = 0",
			"    var i = 0",
			"    let len = buf.count",
			"    while i < len {",
			"      let b = buf[i]",
			"      if b < 0x80 { n += 1; i += 1 }",
			"      else if b < 0xE0 { ascii = false; n += 1; i += 2 }",
			"      else if b < 0xF0 { ascii = false; n += 1; i += 3 }",
			"      else { ascii = false; n += 2; i += 4 }",
			"    }",
			"    self.isAscii = ascii",
			"    self.utf16Len = n",
			"  }",
			"  var utf16Cache: [UInt16]? = nil",
			"}",
			"private let _boringStrLock = NSLock()",
			"private var _boringStrCache: [_BoringStrMeta] = []",
			"@inline(__always) private func _boringGetMeta(_ s: String, _ buf: UnsafeBufferPointer<UInt8>) -> _BoringStrMeta? {",
			"  if buf.count < 64 { return nil }",
			"  guard let ptr = buf.baseAddress else { return nil }",
			"  _boringStrLock.lock()",
			"  for i in 0..<_boringStrCache.count {",
			"    let m = _boringStrCache[i]",
			"    if m.byteLen == buf.count && m.basePtr == ptr {",
			"      if i > 0 { _boringStrCache.remove(at: i); _boringStrCache.insert(m, at: 0) }",
			"      _boringStrLock.unlock()",
			"      return m",
			"    }",
			"  }",
			"  let created = _BoringStrMeta(s, ptr, buf)",
			"  _boringStrCache.insert(created, at: 0)",
			"  if _boringStrCache.count > 4 { _boringStrCache.removeLast() }",
			"  _boringStrLock.unlock()",
			"  return created",
			"}",
			"",
			"@inline(__always) public func boringIndexOf(_ s: String, _ sub: String, _ startIndex: Int32 = 0) -> Int32 {",
			"  if sub.isEmpty { return startIndex }",
			"  if startIndex <= 0 {",
			"    guard let r = s.range(of: sub) else { return -1 }",
			"    return Int32(s.utf16.distance(from: s.startIndex, to: r.lowerBound))",
			"  }",
			"  if let fast = s.utf8.withContiguousStorageIfAvailable({ sBuf -> Int32? in",
			"    guard let m = _boringGetMeta(s, sBuf), m.isAscii else { return nil }",
			"    return sub.utf8.withContiguousStorageIfAvailable({ nBuf -> Int32? in",
			"      let from = max(0, Int(startIndex))",
			"      let nLen = nBuf.count",
			"      if nLen > sBuf.count || from > sBuf.count - nLen { return -1 }",
			"      if nLen == 0 { return Int32(from) }",
			"      let first = nBuf[0]",
			"      let limit = sBuf.count - nLen",
			"      var i = from",
			"      while i <= limit {",
			"        if sBuf[i] == first {",
			"          var ok = true",
			"          var j = 1",
			"          while j < nLen { if sBuf[i + j] != nBuf[j] { ok = false; break }; j += 1 }",
			"          if ok { return Int32(i) }",
			"        }",
			"        i += 1",
			"      }",
			"      return -1",
			"    }) ?? nil",
			"  }), let out = fast { return out }",
			"  let units = Array(s.utf16)",
			"  let needle = Array(sub.utf16)",
			"  let from = max(0, Int(startIndex))",
			"  if needle.count > units.count || from > units.count - needle.count { return -1 }",
			"  var i = from",
			"  let limit = units.count - needle.count",
			"  while i <= limit {",
			"    var ok = true",
			"    var j = 0",
			"    while j < needle.count {",
			"      if units[i + j] != needle[j] { ok = false; break }",
			"      j += 1",
			"    }",
			"    if ok { return Int32(i) }",
			"    i += 1",
			"  }",
			"  return -1",
			"}",
			"",
			"@inline(__always) public func boringStrLen(_ s: String) -> Int32 {",
			"  if let n = s.utf8.withContiguousStorageIfAvailable({ buf -> Int32 in",
			"    if let m = _boringGetMeta(s, buf) { return m.utf16Len }",
			"    let len = buf.count",
			"    var n: Int32 = 0",
			"    var i = 0",
			"    while i < len {",
			"      let b = buf[i]",
			"      if b < 0x80 { n += 1; i += 1 }",
			"      else if b < 0xE0 { n += 1; i += 2 }",
			"      else if b < 0xF0 { n += 1; i += 3 }",
			"      else { n += 2; i += 4 }",
			"    }",
			"    return n",
			"  }) { return n }",
			"  return Int32(s.utf16.count)",
			"}",
			"",
			"@inline(__always) public func boringSubstr(_ s: String, _ pos: Int32, _ len: Int32? = nil) -> String {",
			"  if let l = len, l <= 0 { return \"\" }",
			"  if let res = s.utf8.withContiguousStorageIfAvailable({ buf -> String? in",
			"    let byteLen = buf.count",
			"    var startUnit = Int(pos)",
			"    if let m = _boringGetMeta(s, buf), m.isAscii {",
			"      if startUnit < 0 { startUnit = max(0, byteLen + startUnit) }",
			"      if startUnit >= byteLen { return \"\" }",
			"      let endByte = len.map { min(byteLen, startUnit + max(0, Int($0))) } ?? byteLen",
			"      if endByte <= startUnit { return \"\" }",
			"      return String(decoding: buf[startUnit..<endByte], as: UTF8.self)",
			"    }",
			"    if startUnit < 0 {",
			"      var uLen = 0",
			"      var k = 0",
			"      while k < byteLen {",
			"        let b = buf[k]",
			"        if b < 0x80 { uLen += 1; k += 1 }",
			"        else if b < 0xE0 { uLen += 1; k += 2 }",
			"        else if b < 0xF0 { uLen += 1; k += 3 }",
			"        else { uLen += 2; k += 4 }",
			"      }",
			"      startUnit = max(0, uLen + startUnit)",
			"    }",
			"    let endUnit = len.map { startUnit + Int($0) }",
			"    var u = 0",
			"    var i = 0",
			"    var startByte = -1",
			"    if startUnit == 0 { startByte = 0 }",
			"    var endByte = byteLen",
			"    while i < byteLen {",
			"      if startByte < 0 && u == startUnit { startByte = i }",
			"      if let eu = endUnit, u == eu { endByte = i; break }",
			"      let b = buf[i]",
			"      if b < 0x80 { u += 1; i += 1 }",
			"      else if b < 0xE0 { u += 1; i += 2 }",
			"      else if b < 0xF0 { u += 1; i += 3 }",
			"      else {",
			"        if (startByte < 0 && u + 1 == startUnit) || (endUnit != nil && u + 1 == endUnit!) { return nil }",
			"        u += 2; i += 4",
			"      }",
			"    }",
			"    if startByte < 0 { return \"\" }",
			"    if endByte <= startByte { return \"\" }",
			"    return String(decoding: buf[startByte..<endByte], as: UTF8.self)",
			"  }), let out = res { return out }",
			"  let units = Array(s.utf16)",
			"  var start = Int(pos)",
			"  if start < 0 { start = max(0, units.count + start) }",
			"  if start >= units.count { return \"\" }",
			"  let end = len.map { min(units.count, start + max(0, Int($0))) } ?? units.count",
			"  if end <= start { return \"\" }",
			"  return String(decoding: units[start..<end], as: UTF16.self)",
			"}",
			"",
			"@inline(__always) public func boringSubstring(_ s: String, _ startIndex: Int32, _ endIndex: Int32? = nil) -> String {",
			"  if let res = s.utf8.withContiguousStorageIfAvailable({ buf -> String? in",
			"    let byteLen = buf.count",
			"    var a = max(0, Int(startIndex))",
			"    var b = endIndex.map { max(0, Int($0)) } ?? Int.max",
			"    if a > b { let tmp = a; a = b; b = tmp }",
			"    if b <= a { return \"\" }",
			"    if let m = _boringGetMeta(s, buf), m.isAscii {",
			"      if a >= byteLen { return \"\" }",
			"      let eb = min(byteLen, b)",
			"      if eb <= a { return \"\" }",
			"      return String(decoding: buf[a..<eb], as: UTF8.self)",
			"    }",
			"    var u = 0",
			"    var i = 0",
			"    var startByte = -1",
			"    if a == 0 { startByte = 0 }",
			"    var endByte = byteLen",
			"    while i < byteLen {",
			"      if startByte < 0 && u == a { startByte = i }",
			"      if u == b { endByte = i; break }",
			"      let byte = buf[i]",
			"      if byte < 0x80 { u += 1; i += 1 }",
			"      else if byte < 0xE0 { u += 1; i += 2 }",
			"      else if byte < 0xF0 { u += 1; i += 3 }",
			"      else {",
			"        if (startByte < 0 && u + 1 == a) || u + 1 == b { return nil }",
			"        u += 2; i += 4",
			"      }",
			"    }",
			"    if startByte < 0 { return \"\" }",
			"    if endByte <= startByte { return \"\" }",
			"    return String(decoding: buf[startByte..<endByte], as: UTF8.self)",
			"  }), let out = res { return out }",
			"  let units = Array(s.utf16)",
			"  let len = units.count",
			"  var a = max(0, min(len, Int(startIndex)))",
			"  var b = endIndex.map { max(0, min(len, Int($0))) } ?? len",
			"  if a > b { let tmp = a; a = b; b = tmp }",
			"  if b <= a { return \"\" }",
			"  return String(decoding: units[a..<b], as: UTF16.self)",
			"}",
			"",
			"@inline(__always) public func boringLastIndexOf(_ s: String, _ sub: String, _ startIndex: Int32? = nil) -> Int32 {",
			"  let units = Array(s.utf16)",
			"  let needle = Array(sub.utf16)",
			"  let maxStart = units.count - needle.count",
			"  if maxStart < 0 { return -1 }",
			"  let from = startIndex.map { min(maxStart, Int($0)) } ?? maxStart",
			"  if from < 0 { return -1 }",
			"  if needle.isEmpty { return Int32(from) }",
			"  var i = from",
			"  while i >= 0 {",
			"    var ok = true",
			"    var j = 0",
			"    while j < needle.count {",
			"      if units[i + j] != needle[j] { ok = false; break }",
			"      j += 1",
			"    }",
			"    if ok { return Int32(i) }",
			"    i -= 1",
			"  }",
			"  return -1",
			"}",
			"",
			"@inline(__always) public func boringEnumIndex<T, E: Error>(_ v: " + swiftResultTy + "<T, E>) -> Int32 {",
			"  switch v {",
			"  case .success: return 0",
			"  case .failure: return 1",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringEnumParam_Result_Ok_0<T, E: Error>(_ v: " + swiftResultTy + "<T, E>) -> T {",
			"  switch v {",
			"  case .success(let p): return p",
			"  case .failure: fatalError(\"enum param mismatch\")",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringEnumParam_Result_Err_0<T, E: Error>(_ v: " + swiftResultTy + "<T, E>) -> E {",
			"  switch v {",
			"  case .failure(let p): return p",
			"  case .success: fatalError(\"enum param mismatch\")",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringCharAt(_ s: String, _ idx: Int32) -> String {",
			"  return boringSubstr(s, idx, 1)",
			"}",
			"",
			"@inline(__always) public func boringCharCodeAtOpt(_ s: String, _ idx: Int32) -> Int32? {",
			"  let c = boringCharCodeAt(s, idx)",
			"  return c < 0 ? nil : c",
			"}",
			"",
			"@inline(__always) public func boringCharCodeAt(_ s: String, _ idx: Int32) -> Int32 {",
			"  let target = Int(idx)",
			"  if target < 0 { return -1 }",
			"  if let code = s.utf8.withContiguousStorageIfAvailable({ buf -> Int32 in",
			"    let byteLen = buf.count",
			"    if let m = _boringGetMeta(s, buf), m.isAscii {",
			"      return target < byteLen ? Int32(buf[target]) : -1",
			"    }",
			"    var u = 0",
			"    var i = 0",
			"    while i < byteLen {",
			"      let b0 = buf[i]",
			"      if b0 < 0x80 {",
			"        if u == target { return Int32(b0) }",
			"        u += 1; i += 1",
			"      } else if b0 < 0xE0 {",
			"        if u == target {",
			"          let b1 = buf[i + 1]",
			"          return Int32((UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F))",
			"        }",
			"        u += 1; i += 2",
			"      } else if b0 < 0xF0 {",
			"        if u == target {",
			"          let b1 = buf[i + 1]",
			"          let b2 = buf[i + 2]",
			"          let unit = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)",
			"          if unit >= 0xF000 && unit <= 0xF7FF { return Int32(0xD800 + (unit - 0xF000)) }",
			"          return Int32(unit)",
			"        }",
			"        u += 1; i += 3",
			"      } else {",
			"        if u == target || u + 1 == target {",
			"          let b1 = buf[i + 1]",
			"          let b2 = buf[i + 2]",
			"          let b3 = buf[i + 3]",
			"          let cp = ((UInt32(b0 & 0x07) << 18) | (UInt32(b1 & 0x3F) << 12) | (UInt32(b2 & 0x3F) << 6) | UInt32(b3 & 0x3F)) - 0x10000",
			"          return u == target ? Int32(0xD800 + (cp >> 10)) : Int32(0xDC00 + (cp & 0x3FF))",
			"        }",
			"        u += 2; i += 4",
			"      }",
			"    }",
			"    return -1",
			"  }) { return code }",
			"  var cur = 0",
			"  for unit in s.utf16 {",
			"    if cur == target {",
			"      if unit >= 0xF000 && unit <= 0xF7FF { return Int32(0xD800 + (unit - 0xF000)) }",
			"      return Int32(unit)",
			"    }",
			"    cur += 1",
			"  }",
			"  return -1",
			"}",
			"",
			"@inline(__always) public func boringToUtf16(_ s: String) -> [UInt16] {",
			"  if let units = s.utf8.withContiguousStorageIfAvailable({ buf -> [UInt16] in",
			"    let meta = _boringGetMeta(s, buf)",
			"    if let m = meta {",
			"      _boringStrLock.lock()",
			"      let cached = m.utf16Cache",
			"      _boringStrLock.unlock()",
			"      if let c = cached { return c }",
			"    }",
			"    let byteLen = buf.count",
			"    var out: [UInt16] = []",
			"    out.reserveCapacity(byteLen)",
			"    var i = 0",
			"    while i < byteLen {",
			"      let b0 = buf[i]",
			"      if b0 < 0x80 {",
			"        out.append(UInt16(b0))",
			"        i += 1",
			"      } else if b0 < 0xE0 {",
			"        let b1 = buf[i + 1]",
			"        out.append(UInt16((UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)))",
			"        i += 2",
			"      } else if b0 < 0xF0 {",
			"        let b1 = buf[i + 1]",
			"        let b2 = buf[i + 2]",
			"        let unit = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)",
			"        if unit >= 0xF000 && unit <= 0xF7FF { out.append(UInt16(0xD800 + (unit - 0xF000))) }",
			"        else { out.append(UInt16(unit)) }",
			"        i += 3",
			"      } else {",
			"        let b1 = buf[i + 1]",
			"        let b2 = buf[i + 2]",
			"        let b3 = buf[i + 3]",
			"        let cp = ((UInt32(b0 & 0x07) << 18) | (UInt32(b1 & 0x3F) << 12) | (UInt32(b2 & 0x3F) << 6) | UInt32(b3 & 0x3F)) - 0x10000",
			"        out.append(UInt16(0xD800 + (cp >> 10)))",
			"        out.append(UInt16(0xDC00 + (cp & 0x3FF)))",
			"        i += 4",
			"      }",
			"    }",
			"    if let m = meta {",
			"      _boringStrLock.lock()",
			"      m.utf16Cache = out",
			"      _boringStrLock.unlock()",
			"    }",
			"    return out",
			"  }) { return units }",
			"  return Array(s.utf16)",
			"}",
			"",
			"@inline(__always) public func boringUtf16At(_ units: [UInt16], _ idx: Int32) -> Int32 {",
			"  let i = Int(idx)",
			"  return (i >= 0 && i < units.count) ? Int32(units[i]) : -1",
			"}",
			"",
			"public let boringAsciiChars: [String] = (0..<128).map { String(decoding: [UInt8($0)], as: UTF8.self) }",
			"",
			"@inline(__always) public func boringFromCharCode(_ code: Int32) -> String {",
			"  let u = UInt32(bitPattern: code)",
			"  if u < 128 { return boringAsciiChars[Int(u)] }",
			"  if u >= 0xD800 && u <= 0xDFFF {",
			"    return \"\\u{FFFD}\"",
			"  }",
			"  if u <= 0xFFFF {",
			"    return String(decoding: [UInt16(u)], as: UTF16.self)",
			"  }",
			"  if let scalar = UnicodeScalar(u) {",
			"    return String(scalar)",
			"  }",
			"  return \"\"",
			"}",
			"",
			"@_disfavoredOverload @inline(__always) public func boringFromCharCode(_ code: Double) -> String {",
			"  if !code.isFinite { return boringFromCharCode(Int32(0)) }",
			"  let truncated = code.rounded(.towardZero)",
			"  if truncated < -2147483648.0 || truncated > 4294967295.0 { return \"\" }",
			"  return boringFromCharCode(Int32(truncatingIfNeeded: Int64(truncated)))",
			"}",
			"",
			"public struct BoringStringBuf: Equatable, CustomStringConvertible {",
			"  public var units: [UInt16] = []",
			"  public init() {}",
			"  public mutating func append(_ s: String) {",
			"    units.append(contentsOf: s.utf16)",
			"  }",
			"  public mutating func addChar(_ code: Int32) {",
			"    if code < 0 { return }",
			"    let u = UInt32(code)",
			"    if u <= 0xFFFF {",
			"      units.append(UInt16(u))",
			"    } else if let scalar = UnicodeScalar(u) {",
			"      units.append(contentsOf: String(scalar).utf16)",
			"    }",
			"  }",
			"  public func get_length() -> Int32 {",
			"    return Int32(units.count)",
			"  }",
			"  public var description: String {",
			"    return String(decoding: units, as: UTF16.self)",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringStringBufAddChar(_ buf: inout BoringStringBuf, _ code: Int32) {",
			"  buf.addChar(code)",
			"}",
			"",
			"@inline(__always) public func boringRange(_ start: Int32, _ end: Int32) -> Range<Int32> {",
			"  return start < end ? start..<end : 0..<0",
			"}",
			"",
			"@inline(__always) public func boringRange(_ start: Int64, _ end: Int64) -> Range<Int64> {",
			"  return start < end ? start..<end : 0..<0",
			"}",
			"",
			"@inline(__always) public func boringArraySet<T>(_ arr: inout [T], _ idx: Int, _ val: T) {",
			"  if idx == arr.count {",
			"    arr.append(val)",
			"  } else {",
			"    arr[idx] = val",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringArraySet<T>(_ arr: inout [T?], _ idx: Int, _ val: T?) {",
			"  if idx >= arr.count {",
			"    arr.append(contentsOf: repeatElement(nil, count: idx - arr.count))",
			"    arr.append(val)",
			"  } else {",
			"    arr[idx] = val",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringArrayRemove<T: Equatable>(_ arr: inout [T], _ val: T) -> Bool {",
			"  if let idx = arr.firstIndex(of: val) {",
			"    arr.remove(at: idx)",
			"    return true",
			"  }",
			"  return false",
			"}",
			"",
			"@inline(__always) public func boringArrayJoin(_ arr: [String], _ sep: String) -> String {",
			"  return arr.joined(separator: sep)",
			"}",
			"",
			"@inline(__always) public func boringArrayJoin<T>(_ arr: [T], _ sep: String) -> String {",
			"  return arr.map { String(describing: $0) }.joined(separator: sep)",
			"}",
			"",
			"@inline(__always) public func boringEprintln(_ value: Any) {",
			"  let line = String(describing: value) + \"\\n\"",
			"  if let data = line.data(using: .utf8) {",
			"    FileHandle.standardError.write(data)",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringResultIsOk<T, E>(_ r: " + swiftResultTy + "<T, E>) -> Bool {",
			"  if case .success = r { return true }",
			"  return false",
			"}",
			"",
			"@inline(__always) public func boringResultIsErr<T, E>(_ r: " + swiftResultTy + "<T, E>) -> Bool {",
			"  if case .failure = r { return true }",
			"  return false",
			"}",
			"",
			"@inline(__always) public func boringEnvGet(_ key: String) -> String? {",
			"  #if canImport(Glibc) || canImport(Darwin)",
			"  return key.withCString { k in",
			"    guard let value = getenv(k) else { return nil }",
			"    return String(cString: value)",
			"  }",
			"  #elseif canImport(CRT)",
			"  return key.withCString { k in",
			"    var buffer: UnsafeMutablePointer<CChar>? = nil",
			"    var count: Int = 0",
			"    if _dupenv_s(&buffer, &count, k) == 0, let buffer {",
			"      defer { free(buffer) }",
			"      return String(cString: buffer)",
			"    }",
			"    return nil",
			"  }",
			"  #else",
			"  return nil",
			"  #endif",
			"}",
			"",
			"@inline(__always) public func boringEnvSet(_ key: String, _ value: String) {",
			"  #if canImport(Glibc) || canImport(Darwin)",
			"  _ = key.withCString { k in",
			"    value.withCString { v in setenv(k, v, 1) }",
			"  }",
			"  #elseif canImport(CRT)",
			"  _ = key.withCString { k in",
			"    value.withCString { v in _putenv_s(k, v) }",
			"  }",
			"  #endif",
			"}",
			"",
			"@inline(__always) public func boringEnvRemove(_ key: String) {",
			"  #if canImport(Glibc) || canImport(Darwin)",
			"  _ = key.withCString { k in unsetenv(k) }",
			"  #elseif canImport(CRT)",
			"  let pair = key + \"=\"",
			"  _ = pair.withCString { k in _putenv(k) }",
			"  #endif",
			"}",
			"",
			"extension Array where Element: Equatable {",
			"  @inline(__always) public func indexOf(_ x: Element, _ fromIndex: Int32 = 0) -> Int32 {",
			"    let raw = Int(fromIndex); let start = Swift.max(0, raw < 0 ? self.count + raw : raw)",
			"    if start >= self.count { return -1 }",
			"    var i = start",
			"    while i < self.count {",
			"      if self[i] == x { return Int32(i) }",
			"      i += 1",
			"    }",
			"    return -1",
			"  }",
			"}",
			"",
			"public enum Test {",
			"  @inline(never) public static func ok(_ cond: Bool, _ msg: String? = nil) {",
			"    if !cond { fatalError(msg ?? \"Test.ok failed\") }",
			"  }",
			"  @inline(never) public static func fail(_ msg: String? = nil) {",
			"    fatalError(msg ?? \"Test.fail\")",
			"  }",
			"  @inline(never) public static func equals<T: Equatable>(_ expected: T, _ actual: T, _ msg: String? = nil) {",
			"    if expected != actual { fatalError(msg ?? \"Test.equals failed: expected \\(expected), got \\(actual)\") }",
			"  }",
			"  @inline(never) public static func equals(_ expected: Double, _ actual: Int32, _ msg: String? = nil) {",
			"    equals(expected, Double(actual), msg)",
			"  }",
			"  @inline(never) public static func equals(_ expected: Int32, _ actual: Double, _ msg: String? = nil) {",
			"    equals(Double(expected), actual, msg)",
			"  }",
			"  @inline(never) public static func equals<T>(_ expected: T, _ actual: T, _ msg: String? = nil) {",
			"    if String(describing: expected) != String(describing: actual) {",
			"      fatalError(msg ?? \"Test.equals failed: expected \\(expected), got \\(actual)\")",
			"    }",
			"  }",
			"  @inline(never) public static func equalsFloat(_ expected: " + swiftRealTy + ", _ actual: " + swiftRealTy + ", _ eps: " + swiftRealTy + " = 1e-6, _ msg: String? = nil) {",
			"    if abs(expected - actual) > eps { fatalError(msg ?? \"Test.equalsFloat failed: expected \\(expected), got \\(actual)\") }",
			"  }",
			"  @discardableResult @inline(never) public static func expectErr<T, E: Error>(_ result: " + swiftResultTy + "<T, E>, _ msg: String? = nil) -> E {",
			"    if case .failure(let err) = result { return err }",
			"    fatalError(msg ?? \"Test.expectErr failed: expected failure, got success\")",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringEnumConstructor<T>(_ e: T) -> String {",
			"  let s = String(describing: e)",
			"  if let idx = s.firstIndex(of: \"(\") { return String(s[..<idx]) }",
			"  return s",
			"}",
			"@inline(__always) public func boringEnumConstructor<T>(_ e: T?) -> String {",
			"  guard let unwrapped = e else { return \"\" }",
			"  return boringEnumConstructor(unwrapped)",
			"}",
			"",
			"public enum Type {",
			"  @inline(__always) public static func enumConstructor<T>(_ e: T) -> String {",
			"    return boringEnumConstructor(e)",
			"  }",
			"  @inline(__always) public static func enumConstructor<T>(_ e: T?) -> String {",
			"    guard let unwrapped = e else { return \"\" }",
			"    return boringEnumConstructor(unwrapped)",
			"  }",
			"}",
			"",
			"public enum Std {",
			"  @inline(__always) public static func isOfType<T, U>(_ value: T, _ type: U.Type) -> Bool { return value is U }",
			"  @inline(__always) public static func int(_ x: Double) -> Int32 { return x.isFinite ? Int32(x) : 0 }",
			"  @inline(__always) public static func string(_ x: Double) -> String { return boringFormatFloat(x) }",
			"  @inline(__always) public static func string(_ x: Float) -> String { return boringFormatFloat(Double(x)) }",
			"  @inline(__always) public static func string(_ x: Double?) -> String { guard let v = x else { return \"null\" }; return string(v) }",
			"  @inline(__always) public static func string(_ x: Float?) -> String { guard let v = x else { return \"null\" }; return string(v) }",
			"  @inline(__always) public static func string(_ x: String) -> String { return x }",
			"  @inline(__always) public static func string(_ x: String?) -> String { return x ?? \"null\" }",
			"  @inline(__always) public static func string<T>(_ x: [T]) -> String { return \"[\" + x.map { string($0) }.joined(separator: \", \") + \"]\" }",
			"  @inline(__always) public static func string<T>(_ x: [T]?) -> String { guard let v = x else { return \"null\" }; return string(v) }",
			"  @inline(__always) public static func string<K, V>(_ x: Dictionary<K, V>) -> String { return \"{}\" }",
			"  @inline(__always) public static func string<K, V>(_ x: Dictionary<K, V>?) -> String { guard x != nil else { return \"null\" }; return \"{}\" }",
			"  @inline(__always) public static func string<T>(_ x: T) -> String { return String(describing: x) }",
			"  @inline(__always) public static func string<T>(_ x: T?) -> String { guard let v = x else { return \"null\" }; return String(describing: v) }",
			"  public static func parseInt(_ s: String) -> Int32? {",
			"    let bytes = Array(s.utf8)",
			"    var start = 0",
			"    var end = bytes.count",
			"    while start < end && (bytes[start] == 32 || bytes[start] == 9 || bytes[start] == 10 || bytes[start] == 11 || bytes[start] == 12 || bytes[start] == 13) { start += 1 }",
			"    while end > start && (bytes[end - 1] == 32 || bytes[end - 1] == 9 || bytes[end - 1] == 10 || bytes[end - 1] == 11 || bytes[end - 1] == 12 || bytes[end - 1] == 13) { end -= 1 }",
			"    if start >= end { return nil }",
			"    var neg = false",
			"    var i = start",
			"    if bytes[i] == 45 { neg = true; i += 1 } else if bytes[i] == 43 { i += 1 }",
			"    if i >= end { return nil }",
			"    var radix: Int64 = 10",
			"    if i + 1 < end && bytes[i] == 48 && (bytes[i + 1] == 120 || bytes[i + 1] == 88) { radix = 16; i += 2 }",
			"    if i >= end { return nil }",
			"    var val: Int64 = 0",
			"    var anyDigit = false",
			"    let limit: Int64 = neg ? 2147483648 : 2147483647",
			"    while i < end {",
			"      let b = bytes[i]",
			"      let d: Int64",
			"      if b >= 48 && b <= 57 { d = Int64(b - 48) }",
			"      else if radix == 16 && b >= 65 && b <= 70 { d = Int64(b - 55) }",
			"      else if radix == 16 && b >= 97 && b <= 102 { d = Int64(b - 87) }",
			"      else { return nil }",
			"      val = val * radix + d",
			"      if val > limit { return nil }",
			"      anyDigit = true",
			"      i += 1",
			"    }",
			"    if !anyDigit { return nil }",
			"    if neg { return val == 2147483648 ? Int32.min : Int32(-val) }",
			"    return Int32(val)",
			"  }",
			useF32 ? "  public static func parseFloat(_ s: String) -> Float {" : "  public static func parseFloat(_ s: String) -> Double {",
			"    let bytes = Array(s.utf8)",
			"    var start = 0",
			"    var end = bytes.count",
			"    while start < end && (bytes[start] == 32 || bytes[start] == 9 || bytes[start] == 10 || bytes[start] == 11 || bytes[start] == 12 || bytes[start] == 13) { start += 1 }",
			"    while end > start && (bytes[end - 1] == 32 || bytes[end - 1] == 9 || bytes[end - 1] == 10 || bytes[end - 1] == 11 || bytes[end - 1] == 12 || bytes[end - 1] == 13) { end -= 1 }",
			"    if start >= end { return .nan }",
			"    var i = start",
			"    if bytes[i] == 45 || bytes[i] == 43 { i += 1 }",
			"    var intDigits = 0",
			"    while i < end && bytes[i] >= 48 && bytes[i] <= 57 { intDigits += 1; i += 1 }",
			"    var fracDigits = 0",
			"    if i < end && bytes[i] == 46 {",
			"      i += 1",
			"      while i < end && bytes[i] >= 48 && bytes[i] <= 57 { fracDigits += 1; i += 1 }",
			"    }",
			"    if intDigits == 0 && fracDigits == 0 { return .nan }",
			"    if i < end && (bytes[i] == 101 || bytes[i] == 69) {",
			"      i += 1",
			"      if i < end && (bytes[i] == 45 || bytes[i] == 43) { i += 1 }",
			"      var expDigits = 0",
			"      while i < end && bytes[i] >= 48 && bytes[i] <= 57 { expDigits += 1; i += 1 }",
			"      if expDigits == 0 { return .nan }",
			"    }",
			"    if i != end { return .nan }",
			"    let t = String(decoding: bytes[start..<end], as: UTF8.self)",
			useF32 ? "    return Float(t) ?? .nan" : "    return Double(t) ?? .nan",
			"  }",
			"}",
			"",
			"public enum StringTools {",
			"  @inline(__always) public static func startsWith(_ s: String, _ prefix: String) -> Bool { return prefix.isEmpty || s.hasPrefix(prefix) }",
			"  @inline(__always) public static func endsWith(_ s: String, _ suffix: String) -> Bool { return suffix.isEmpty || s.hasSuffix(suffix) }",
			"  @inline(__always) public static func trim(_ s: String) -> String { return ltrim(rtrim(s)) }",
			"  @inline(__always) public static func ltrim(_ s: String) -> String {",
			"    let us = s.unicodeScalars",
			"    var i = us.startIndex",
			"    while i < us.endIndex {",
			"      let v = us[i].value",
			"      if v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D { i = us.index(after: i) } else { break }",
			"    }",
			"    return String(us[i...])",
			"  }",
			"  @inline(__always) public static func rtrim(_ s: String) -> String {",
			"    let us = s.unicodeScalars",
			"    var i = us.endIndex",
			"    while i > us.startIndex {",
			"      let prev = us.index(before: i)",
			"      let v = us[prev].value",
			"      if v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D { i = prev } else { break }",
			"    }",
			"    return String(us[..<i])",
			"  }",
			"  @inline(__always) public static func replace(_ s: String, _ sub: String, _ by: String) -> String {",
			"    return sub.isEmpty ? s : s.replacingOccurrences(of: sub, with: by)",
			"  }",
			"  @inline(__always) public static func isSpace(_ s: String, _ pos: Int32) -> Bool {",
			"    let c = boringCharCodeAt(s, pos)",
			"    return (c >= 9 && c <= 13) || c == 32",
			"  }",
			"  @inline(__always) public static func fastCodeAt(_ s: String, _ pos: Int32) -> Int32 {",
			"    return boringCharCodeAt(s, pos)",
			"  }",
			"  @inline(__always) public static func hex(_ n: Int32, _ digits: Int32 = 0) -> String {",
			"    let u = UInt32(bitPattern: n)",
			"    var s = String(u, radix: 16, uppercase: true)",
			"    let d = Int(digits)",
			"    while s.count < d { s = \"0\" + s }",
			"    return s",
			"  }",
			"  @inline(__always) public static func lpad(_ s: String, _ c: String, _ l: Int32) -> String {",
			"    if c.isEmpty { return s }",
			"    var out = s",
			"    let target = Int(l)",
			"    while Int(boringStrLen(out)) < target { out = c + out }",
			"    return out",
			"  }",
			"  @inline(__always) public static func rpad(_ s: String, _ c: String, _ l: Int32) -> String {",
			"    if c.isEmpty { return s }",
			"    var out = s",
			"    let target = Int(l)",
			"    while Int(boringStrLen(out)) < target { out = out + c }",
			"    return out",
			"  }",
			"}",
			"",
			"public typealias Bytes = [UInt8]",
			"public extension Array where Element == UInt8 {",
			"  @inline(__always) static func concat(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { return a + b }",
			"  @inline(__always) static func ofString(_ s: String) -> [UInt8] { return Array(s.utf8) }",
			"  @inline(__always) static func alloc(_ length: Int32) -> [UInt8] { return Array(repeating: 0, count: Swift.max(0, Int(length))) }",
			"  @inline(__always) static func ofData(_ d: [UInt8]) -> [UInt8] { return d }",
			"}",
			"",
			"extension Array {",
			"  @inline(__always) public func concat(_ other: [Element]) -> [Element] {",
			"    var out = self",
			"    out.append(contentsOf: other)",
			"    return out",
			"  }",
			"  @inline(__always) public mutating func unshift(_ x: Element) {",
			"    self.insert(x, at: 0)",
			"  }",
			"  @inline(__always) public mutating func shift() -> Element? {",
			"    if self.isEmpty { return nil }",
			"    return self.removeFirst()",
			"  }",
			"  @inline(__always) public func slice(_ pos: Int32, _ end: Int32? = nil) -> [Element] {",
			"    let n = self.count",
			"    var s = Int(pos)",
			"    if s < 0 { s = Swift.max(0, n + s) }",
			"    if s > n { return [] }",
			"    var e = end.map { Int($0) } ?? n",
			"    if e < 0 { e = n + e }",
			"    e = Swift.min(n, e)",
			"    if e <= s { return [] }",
			"    return Array(self[s..<e])",
			"  }",
			"  @inline(__always) public mutating func splice(_ pos: Int32, _ len: Int32) -> [Element] {",
			"    let n = self.count",
			"    if len <= 0 { return [] }",
			"    var s = Int(pos)",
			"    if s < 0 { s = Swift.max(0, n + s) }",
			"    if s >= n { return [] }",
			"    let e = Swift.min(n, s + Int(len))",
			"    let removed = Array(self[s..<e])",
			"    self.removeSubrange(s..<e)",
			"    return removed",
			"  }",
			"}",
			"",
			"public typealias Map<K: Hashable, V> = Dictionary<K, V>",
			"",
			"extension Dictionary {",
			"  @inline(__always) public static func new() -> [Key: Value] { return [:] }",
			"  @inline(__always) public mutating func set(_ key: Key, _ value: Value) { self[key] = value }",
			"  @inline(__always) public mutating func remove(_ key: Key) { self.removeValue(forKey: key) }",
			"  @inline(__always) public func insert(_ key: Key, _ value: Value) -> [Key: Value] { var next = self; next[key] = value; return next }",
			"  @inline(__always) public func get(_ key: Key) -> Value? { return self[key] }",
			"  @inline(__always) public func exists(_ key: Key) -> Bool { return self[key] != nil }",
			"  @inline(__always) public var length: Int32 { return Int32(self.count) }",
			"}",
			"",
			"extension Set {",
			"  @inline(__always) public static func new() -> Set<Element> { return Set<Element>() }",
			"  @inline(__always) public func insert(_ member: Element) -> Set<Element> { return self.union([member]) }",
			"  @inline(__always) public var length: Int32 { return Int32(self.count) }",
			"}",
			"",
			"public final class BoringDictRef<Key: Hashable, Value> {",
			"  public var value: Dictionary<Key, Value>",
			"  public init(_ value: Dictionary<Key, Value> = [:]) { self.value = value }",
			"  public subscript(key: Key) -> Value? {",
			"    get { return value[key] }",
			"    set { value[key] = newValue }",
			"  }",
			"}",
			"",
			"public final class BoringArrayRef<Element> {",
			"  public var value: [Element]",
			"  public init(_ value: [Element] = []) { self.value = value }",
			"  public var count: Int { return value.count }",
			"  public func append(_ element: Element) { value.append(element) }",
			"  public subscript(index: Int) -> Element {",
			"    get { return value[index] }",
			"    set { value[index] = newValue }",
			"  }",
			"}",
			"",
			"extension Array where Element == UInt8 {",
			"  @inline(__always) public func get(_ pos: Int32) -> Int32 { return Int32(self[Int(pos)]) }",
			"  @inline(__always) public mutating func set(_ pos: Int32, _ value: Int32) { self[Int(pos)] = UInt8(value & 0xFF) }",
			"  @inline(__always) public func getFloat(_ pos: Int32) -> Double {",
			"    let i = Int(pos)",
			"    let u = UInt32(self[i]) | (UInt32(self[i + 1]) << 8) | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24)",
			"    return Double(Float(bitPattern: u))",
			"  }",
			"  @inline(__always) public mutating func setFloat(_ pos: Int32, _ value: Double) {",
			"    let i = Int(pos)",
			"    let u = Float(value).bitPattern",
			"    self[i] = UInt8(u & 0xFF)",
			"    self[i + 1] = UInt8((u >> 8) & 0xFF)",
			"    self[i + 2] = UInt8((u >> 16) & 0xFF)",
			"    self[i + 3] = UInt8((u >> 24) & 0xFF)",
			"  }",
			"  @inline(__always) public func getDouble(_ pos: Int32) -> Double {",
			"    let i = Int(pos)",
			"    var u: UInt64 = 0",
			"    for k in 0..<8 { u |= UInt64(self[i + k]) << UInt64(k * 8) }",
			"    return Double(bitPattern: u)",
			"  }",
			"  @inline(__always) public mutating func setDouble(_ pos: Int32, _ value: Double) {",
			"    let i = Int(pos)",
			"    let u = value.bitPattern",
			"    for k in 0..<8 { self[i + k] = UInt8((u >> UInt64(k * 8)) & 0xFF) }",
			"  }",
			"  @inline(__always) public func getString(_ pos: Int32, _ len: Int32) -> String {",
			"    let start = Int(pos)",
			"    let end = Swift.min(self.count, start + Int(len))",
			"    if end <= start { return \"\" }",
			"    return String(decoding: self[start..<end], as: UTF8.self)",
			"  }",
			"  @inline(__always) public func sub(_ pos: Int32, _ len: Int32) -> [UInt8] {",
			"    let start = Int(pos)",
			"    let end = Swift.min(self.count, start + Int(len))",
			"    if end <= start { return [] }",
			"    return Swift.Array(self[start..<end])",
			"  }",
			"  @inline(__always) public func toHex() -> String {",
			"    let hex: [Character] = Swift.Array<Character>(\"0123456789abcdef\")",
			"    var out = \"\"",
			"    out.reserveCapacity(self.count * 2)",
			"    for b in self {",
			"      out.append(hex[Int(b >> 4)])",
			"      out.append(hex[Int(b & 0x0f)])",
			"    }",
			"    return out",
			"  }",
			"  @inline(__always) public mutating func fill(_ pos: Int32, _ len: Int32, _ value: Int32) {",
			"    let start = Int(pos)",
			"    let end = Swift.min(self.count, start + Int(len))",
			"    let byte = UInt8(truncatingIfNeeded: value)",
			"    var i = start",
			"    while i < end { self[i] = byte; i += 1 }",
			"  }",
			"  @inline(__always) public mutating func blit(_ pos: Int32, _ src: [UInt8], _ srcpos: Int32, _ len: Int32) {",
			"    let n = Int(len)",
			"    if n <= 0 { return }",
			"    let dstStart = Int(pos)",
			"    let srcStart = Int(srcpos)",
			"    let copy = Swift.Array(src[srcStart..<(srcStart + n)])",
			"    for i in 0..<n { self[dstStart + i] = copy[i] }",
			"  }",
			"}",
			"",
			"extension Int64 {",
			"  @inline(__always) public static func make(_ high: Int32, _ low: Int32) -> Int64 {",
			"    return Int64(bitPattern: (UInt64(UInt32(bitPattern: high)) << 32) | UInt64(UInt32(bitPattern: low)))",
			"  }",
			"  @inline(__always) public static func get_low(_ v: Int64) -> Int32 { return Int32(truncatingIfNeeded: v) }",
			"  @inline(__always) public static func get_high(_ v: Int64) -> Int32 { return Int32(truncatingIfNeeded: v >> 32) }",
			"  @inline(__always) public static func getLow(_ v: Int64) -> Int32 { return Int32(truncatingIfNeeded: v) }",
			"  @inline(__always) public static func getHigh(_ v: Int64) -> Int32 { return Int32(truncatingIfNeeded: v >> 32) }",
			"  @inline(__always) public static func mul(_ a: Int64, _ b: Int64) -> Int64 { return a &* b }",
			"  @inline(__always) public static func and(_ a: Int64, _ b: Int64) -> Int64 { return a & b }",
			"  @inline(__always) public static func or(_ a: Int64, _ b: Int64) -> Int64 { return a | b }",
			"  @inline(__always) public static func xor(_ a: Int64, _ b: Int64) -> Int64 { return a ^ b }",
			"  @inline(__always) public static func complement(_ a: Int64) -> Int64 { return ~a }",
			"  @inline(__always) public static func neg(_ a: Int64) -> Int64 { return 0 &- a }",
			"  @inline(__always) public static func shr(_ a: Int64, _ b: Int32) -> Int64 { return a &>> Int64(b) }",
			"  @inline(__always) public static func eq(_ a: Int64, _ b: Int64) -> Bool { return a == b }",
			"  @inline(__always) public static func neq(_ a: Int64, _ b: Int64) -> Bool { return a != b }",
			"  @inline(__always) public static func lt(_ a: Int64, _ b: Int64) -> Bool { return a < b }",
			"  @inline(__always) public static func lte(_ a: Int64, _ b: Int64) -> Bool { return a <= b }",
			"  @inline(__always) public static func gt(_ a: Int64, _ b: Int64) -> Bool { return a > b }",
			"}",
			"",
			"public enum Console {",
			"  public static func log(_ message: Any) { print(message) }",
			"  public static func println(_ message: Any) { print(message) }",
			"  public static func error(_ message: Any) {",
			"    if let data = (String(describing: message) + \"\\n\").data(using: .utf8) {",
			"      FileHandle.standardError.write(data)",
			"    }",
			"  }",
			"}",
			"",
			"public struct ProcessEnv {",
			"  public let name: String",
			"  public let value: String",
			"  public init(name: String, value: String) { self.name = name; self.value = value }",
			"}",
			"",
			"public struct ProcessResult {",
			"  public let exitCode: Int32",
			"  public var code: Int32 { return exitCode }",
			"  public let stdout: String",
			"  public let stderr: String",
			"  public let ok: Bool",
			"  public init(exitCode: Int32, stdout: String, stderr: String) {",
			"    self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr; self.ok = exitCode == 0",
			"  }",
			"}",
			"",
			"public enum Process {",
			"  public static func args() -> [String] { return Array(CommandLine.arguments.dropFirst()) }",
			"  public static func exit(_ code: Int32) -> Never { Foundation.exit(code) }",
			"  public static func cwd() -> String { return FileManager.default.currentDirectoryPath }",
			"  public static func platform() -> String {",
			"    #if os(Windows)",
			"    return \"windows\"",
			"    #elseif os(macOS)",
			"    return \"darwin\"",
			"    #else",
			"    return \"linux\"",
			"    #endif",
			"  }",
			"  public static func run(_ command: String, _ args: [String], _ cwd: String, _ env: [ProcessEnv]) -> ProcessResult {",
			"    let proc = Foundation.Process()",
			"    let fm = FileManager.default",
			"    var envMap = ProcessInfo.processInfo.environment",
			"    if !env.isEmpty {",
			"      for entry in env {",
			"        #if os(Windows)",
			"        if let existingKey = envMap.keys.first(where: { $0.lowercased() == entry.name.lowercased() }) {",
			"          envMap.removeValue(forKey: existingKey)",
			"        }",
			"        #endif",
			"        envMap[entry.name] = entry.value",
			"      }",
			"      proc.environment = envMap",
			"    }",
			"    var executable = command",
			"    if !executable.contains(\"/\") && !executable.contains(\"\\\\\") {",
			"      #if os(Windows)",
			"      let cmdLower = command.lowercased()",
			"      if cmdLower == \"cmd\" || cmdLower == \"cmd.exe\",",
			"         let comspec = envMap[\"COMSPEC\"] ?? envMap.first(where: { $0.key.lowercased() == \"comspec\" })?.value,",
			"         fm.fileExists(atPath: comspec) {",
			"        executable = comspec",
			"      }",
			"      #endif",
			"    }",
			"    if !executable.contains(\"/\") && !executable.contains(\"\\\\\") {",
			"      let pathVal = envMap[\"PATH\"] ?? envMap.first(where: { $0.key.lowercased() == \"path\" })?.value ?? \"\"",
			"      let separator: Character = pathVal.contains(\";\") ? \";\" : \":\"",
			"      var names = [command]",
			"      #if os(Windows)",
			"      let pathExt = envMap[\"PATHEXT\"] ?? envMap.first(where: { $0.key.lowercased() == \"pathext\" })?.value ?? \".COM;.EXE;.BAT;.CMD\"",
			"      for ext in pathExt.split(separator: \";\") where !ext.isEmpty {",
			"        names.append(command + ext.lowercased())",
			"        names.append(command + ext.uppercased())",
			"      }",
			"      #endif",
			"      search: for rawDir in pathVal.split(separator: separator) {",
			"        var dir = rawDir.trimmingCharacters(in: .whitespaces)",
			"        if dir.count >= 2 && dir.hasPrefix(\"\\\"\") && dir.hasSuffix(\"\\\"\") {",
			"          dir = String(dir.dropFirst().dropLast())",
			"        }",
			"        if dir.isEmpty { continue }",
			"        for name in names {",
			"          #if os(Windows)",
			"          let sep = (dir.hasSuffix(\"\\\\\") || dir.hasSuffix(\"/\")) ? \"\" : \"\\\\\"",
			"          let candidate = dir + sep + name",
			"          var isDir: ObjCBool = false",
			"          if fm.fileExists(atPath: candidate, isDirectory: &isDir) && !isDir.boolValue { executable = candidate; break search }",
			"          #else",
			"          let candidate = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(name).path",
			"          if fm.isExecutableFile(atPath: candidate) { executable = candidate; break search }",
			"          #endif",
			"        }",
			"      }",
			"    }",
			"    proc.executableURL = URL(fileURLWithPath: executable)",
			"    proc.arguments = args",
			"    if !cwd.isEmpty { proc.currentDirectoryURL = URL(fileURLWithPath: cwd) }",
			"    let outPipe = Pipe(); let errPipe = Pipe()",
			"    proc.standardOutput = outPipe; proc.standardError = errPipe",
			"    do {",
			"      try proc.run()",
			"      final class _ErrBuf: @unchecked Sendable { var data = Data() }",
			"      let errBuf = _ErrBuf()",
			"      let errGroup = DispatchGroup()",
			"      errGroup.enter()",
			"      DispatchQueue.global().async {",
			"        errBuf.data = errPipe.fileHandleForReading.readDataToEndOfFile()",
			"        errGroup.leave()",
			"      }",
			"      let outData = outPipe.fileHandleForReading.readDataToEndOfFile()",
			"      errGroup.wait()",
			"      proc.waitUntilExit()",
			"      let outStr = String(data: outData, encoding: .utf8) ?? \"\"",
			"      let errStr = String(data: errBuf.data, encoding: .utf8) ?? \"\"",
			"      return ProcessResult(exitCode: proc.terminationStatus, stdout: outStr, stderr: errStr)",
			"    } catch {",
			"      return ProcessResult(exitCode: -1, stdout: \"\", stderr: String(describing: error))",
			"    }",
			"  }",
			"}",
			"",
			"public enum Graphemes {",
			"  public static func count(_ text: String) -> Int32 { return Int32(text.count) }",
			"  public static func parts(_ text: String) -> [String] { return text.map { String($0) } }",
			"  public static func at(_ text: String, _ index: Int32) -> String? {",
			"    let i = Int(index)",
			"    if i < 0 || i >= text.count { return nil }",
			"    return String(text[text.index(text.startIndex, offsetBy: i)])",
			"  }",
			"  public static func slice(_ text: String, _ from: Int32, _ to: Int32) -> String {",
			"    let len = text.count",
			"    let start = Swift.max(0, Swift.min(len, Int(from)))",
			"    let end = Swift.max(start, Swift.min(len, Int(to)))",
			"    let s = text.index(text.startIndex, offsetBy: start)",
			"    let e = text.index(text.startIndex, offsetBy: end)",
			"    return String(text[s..<e])",
			"  }",
			"  public static func boundaries(_ text: String) -> [Int32] {",
			"    var out: [Int32] = [0]",
			"    var offset: Int32 = 0",
			"    for ch in text {",
			"      offset += Int32(ch.utf16.count)",
			"      out.append(offset)",
			"    }",
			"    return out",
			"  }",
			"}",
			""
		];
		if (!hasDeclaredShortType(prog, "Fs")) {
			var fsLines:Array<String> = [
			"public enum Fs {",
			"  public static func exists(_ path: String) -> Bool {",
			"    return FileManager.default.fileExists(atPath: path)",
			"  }",
			"  public static func isDirectory(_ path: String) -> Bool {",
			"    var isDir: ObjCBool = false",
			"    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue",
			"  }",
			programUsesFsError(prog)
				? "  private static func fsErr(_ op: String, _ path: String, _ error: Error) -> FsError {"
				: "  private static func fsErr(_ op: String, _ path: String, _ error: Error) -> BoringException {",
			programUsesFsError(prog)
				? "    let ns = error as NSError"
				: "    return BoringException(String(describing: error))",
			programUsesFsError(prog)
				? "    let detail = ns.localizedDescription"
				: "  }",
			programUsesFsError(prog)
				? "    if ns.domain == NSCocoaErrorDomain {"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError { return FsError.NotFound(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError { return FsError.PermissionDenied(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == NSFileWriteFileExistsError { return FsError.AlreadyExists(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "    } else if ns.domain == NSPOSIXErrorDomain {"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == Int(ENOENT) { return FsError.NotFound(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == Int(ENOTDIR) { return FsError.NotDirectory(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == Int(EACCES) || ns.code == Int(EPERM) { return FsError.PermissionDenied(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == Int(EEXIST) { return FsError.AlreadyExists(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == Int(EINVAL) { return FsError.InvalidInput(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "      if ns.code == Int(EISDIR) { return FsError.IsDirectory(op, path, detail) }"
				: "",
			programUsesFsError(prog)
				? "    }"
				: "",
			programUsesFsError(prog)
				? "    return FsError.Other(op, path, detail)"
				: "",
			programUsesFsError(prog)
				? "  }"
				: "",
			programUsesFsError(prog)
				? "  public static func readDir(_ path: String) -> " + swiftResultTy + "<[String], FsError> {"
				: "  public static func readDir(_ path: String) -> " + swiftResultTy + "<[String], BoringException> {",
			"    do {",
			"      return .success(try FileManager.default.contentsOfDirectory(atPath: path).sorted())",
			"    } catch {",
			"      return .failure(fsErr(\"readDir\", path, error))",
			"    }",
			"  }",
			programUsesFsError(prog)
				? "  public static func readText(_ path: String) -> " + swiftResultTy + "<String, FsError> {"
				: "  public static func readText(_ path: String) -> " + swiftResultTy + "<String, BoringException> {",
			"    do {",
			"      return .success(try String(contentsOfFile: path, encoding: .utf8))",
			"    } catch {",
			"      return .failure(fsErr(\"readText\", path, error))",
			"    }",
			"  }",
			programUsesFsError(prog)
				? "  public static func makeDirs(_ path: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func makeDirs(_ path: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"makeDirs\", path, error))",
			"    }",
			"  }",
			programUsesFsError(prog)
				? "  public static func writeText(_ path: String, _ content: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func writeText(_ path: String, _ content: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      try content.write(toFile: path, atomically: true, encoding: .utf8)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"writeText\", path, error))",
			"    }",
			"  }",
			programUsesFsError(prog)
				? "  public static func appendText(_ path: String, _ content: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func appendText(_ path: String, _ content: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      let existing = FileManager.default.fileExists(atPath: path) ? (try String(contentsOfFile: path, encoding: .utf8)) : \"\"",
			"      try (existing + content).write(toFile: path, atomically: true, encoding: .utf8)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"appendText\", path, error))",
			"    }",
			"  }",
			programUsesFsError(prog)
				? "  public static func deleteFile(_ path: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func deleteFile(_ path: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      try FileManager.default.removeItem(atPath: path)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"deleteFile\", path, error))",
			"    }",
			"  }",
			programUsesFsError(prog)
				? "  public static func deleteTree(_ path: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func deleteTree(_ path: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      #if canImport(Glibc)",
			"      var info = Glibc.stat()",
			"      if path.withCString({ Glibc.lstat($0, &info) }) != 0 {",
			"        let e = errno",
			programUsesFsError(prog)
				? "        return .failure(e == ENOENT ? FsError.NotFound(\"deleteTree\", path, \"ENOENT\") : (e == ENOTDIR ? FsError.NotDirectory(\"deleteTree\", path, \"ENOTDIR\") : FsError.Other(\"deleteTree\", path, String(e))))"
				: "        return .failure(fsErr(\"deleteTree\", path, NSError(domain: NSPOSIXErrorDomain, code: Int(e), userInfo: nil)))",
			"      }",
			"      if (info.st_mode & mode_t(Glibc.S_IFMT)) != mode_t(Glibc.S_IFDIR) {",
			programUsesFsError(prog)
				? "        return .failure(FsError.NotDirectory(\"deleteTree\", path, \"ENOTDIR\"))"
				: "        return .failure(fsErr(\"deleteTree\", path, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: nil)))",
			"      }",
			"      #elseif canImport(Darwin)",
			"      var info = Darwin.stat()",
			"      if path.withCString({ Darwin.lstat($0, &info) }) != 0 {",
			"        let e = errno",
			programUsesFsError(prog)
				? "        return .failure(e == ENOENT ? FsError.NotFound(\"deleteTree\", path, \"ENOENT\") : (e == ENOTDIR ? FsError.NotDirectory(\"deleteTree\", path, \"ENOTDIR\") : FsError.Other(\"deleteTree\", path, String(e))))"
				: "        return .failure(fsErr(\"deleteTree\", path, NSError(domain: NSPOSIXErrorDomain, code: Int(e), userInfo: nil)))",
			"      }",
			"      if (info.st_mode & mode_t(Darwin.S_IFMT)) != mode_t(Darwin.S_IFDIR) {",
			programUsesFsError(prog)
				? "        return .failure(FsError.NotDirectory(\"deleteTree\", path, \"ENOTDIR\"))"
				: "        return .failure(fsErr(\"deleteTree\", path, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: nil)))",
			"      }",
			"      #else",
			"      var isDir: ObjCBool = false",
			"      if !FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {",
			programUsesFsError(prog)
				? "        return .failure(FsError.NotFound(\"deleteTree\", path, \"ENOENT\"))"
				: "        return .failure(fsErr(\"deleteTree\", path, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT), userInfo: nil)))",
			"      }",
			"      if !isDir.boolValue {",
			programUsesFsError(prog)
				? "        return .failure(FsError.NotDirectory(\"deleteTree\", path, \"ENOTDIR\"))"
				: "        return .failure(fsErr(\"deleteTree\", path, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: nil)))",
			"      }",
			"      #endif",
			"      try FileManager.default.removeItem(atPath: path)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"deleteTree\", path, error))",
			"    }",
			"  }",
			programUsesFsError(prog)
				? "  public static func rename(_ src: String, _ dst: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func rename(_ src: String, _ dst: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      if FileManager.default.fileExists(atPath: dst) {",
			"        try FileManager.default.removeItem(atPath: dst)",
			"      }",
			"      try FileManager.default.moveItem(atPath: src, toPath: dst)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"rename\", src, error))",
			"    }",
			"  }",
			"}"
			];
			for (fl in fsLines) lines.push(fl);
		}
		var helperTailLines:Array<String> = [
			"",
			"public enum FPHelper {",
			"  @inline(__always) public static func doubleToI64(_ v: Double) -> Int64 { return Int64(bitPattern: v.bitPattern) }",
			"  @inline(__always) public static func doubleToI64(_ v: Float) -> Int64 { return Int64(bitPattern: Double(v).bitPattern) }",
			useF32 ? "  @inline(__always) public static func i64ToDouble(_ low: Int32, _ high: Int32) -> Float {" : "  @inline(__always) public static func i64ToDouble(_ low: Int32, _ high: Int32) -> Double {",
			"    let bits = (UInt64(UInt32(bitPattern: high)) << 32) | UInt64(UInt32(bitPattern: low))",
			useF32 ? "    return Float(Double(bitPattern: bits))" : "    return Double(bitPattern: bits)",
			"  }",
			"  @inline(__always) public static func floatToI32(_ v: Float) -> Int32 { return Int32(bitPattern: v.bitPattern) }",
			"  @inline(__always) public static func floatToI32(_ v: Double) -> Int32 { return Int32(bitPattern: Float(v).bitPattern) }",
			useF32 ? "  @inline(__always) public static func i32ToFloat(_ v: Int32) -> Float { return Float(bitPattern: UInt32(bitPattern: v)) }" : "  @inline(__always) public static func i32ToFloat(_ v: Int32) -> Double { return Double(Float(bitPattern: UInt32(bitPattern: v))) }",
			"}",
			"",
			"@inline(__always) private func boringFloatToI32Wrapping(_ x: Double) -> Int32 {",
			"  if x.isNaN || !x.isFinite { return 0 }",
			"  if x >= -2147483648.0 && x <= 2147483647.0 { return Int32(x) }",
			"  let m = x.truncatingRemainder(dividingBy: 4294967296.0)",
			"  let u = m < 0.0 ? m + 4294967296.0 : m",
			"  return u >= 2147483648.0 ? Int32(u - 4294967296.0) : Int32(u)",
			"}",
			"@_disfavoredOverload @inline(__always) public func floor(_ x: Double) -> Double { return Foundation.floor(x) }",
			"@_disfavoredOverload @inline(__always) public func floor(_ x: Double) -> Int32 { return boringFloatToI32Wrapping(Foundation.floor(x)) }",
			"@_disfavoredOverload @inline(__always) public func floor(_ x: Float) -> Float { return Foundation.floor(x) }",
			"@_disfavoredOverload @inline(__always) public func floor(_ x: Float) -> Int32 { return boringFloatToI32Wrapping(Double(Foundation.floor(x))) }",
			"@_disfavoredOverload @inline(__always) public func ceil(_ x: Double) -> Double { return Foundation.ceil(x) }",
			"@_disfavoredOverload @inline(__always) public func ceil(_ x: Double) -> Int32 { return boringFloatToI32Wrapping(Foundation.ceil(x)) }",
			"@_disfavoredOverload @inline(__always) public func ceil(_ x: Float) -> Float { return Foundation.ceil(x) }",
			"@_disfavoredOverload @inline(__always) public func ceil(_ x: Float) -> Int32 { return boringFloatToI32Wrapping(Double(Foundation.ceil(x))) }",
			"@_disfavoredOverload @inline(__always) public func sqrt(_ x: Double) -> Double { return Foundation.sqrt(x) }",
			"@_disfavoredOverload @inline(__always) public func pow(_ x: Double, _ y: Double) -> Double { return Foundation.pow(x, y) }",
			"@_disfavoredOverload @inline(__always) public func round(_ x: Double) -> Double { return Foundation.round(x) }",
			"@_disfavoredOverload @inline(__always) public func round(_ x: Double) -> Int32 { return boringFloatToI32Wrapping(Foundation.round(x)) }",
			"@_disfavoredOverload @inline(__always) public func round(_ x: Float) -> Float { return Foundation.round(x) }",
			"@_disfavoredOverload @inline(__always) public func round(_ x: Float) -> Int32 { return boringFloatToI32Wrapping(Double(Foundation.round(x))) }",
			""
		];
		for (hl in helperTailLines) lines.push(hl);
		if (programHasBeepModules(prog) && !programHasNonBeepModules(prog)) {
			lines.push("open class BoringException: Error, @unchecked Sendable {");
			lines.push("  public let message: String");
			lines.push("  public init(_ message: String) { self.message = message }");
			lines.push("}");
			lines.push("public protocol BoringSortedComparable {");
			lines.push("  func boringCompareTo(_ other: Any) -> Int32");
			lines.push("}");
			lines.push("");
		}
		if (!hasModule(prog, "haxe.crypto.Sha256")) {
			var shaLines = buildSha256EnumSwift(true);
			var shi = 0;
			while (shi < shaLines.length) {
				lines.push(shaLines[shi]);
				shi = shi + 1;
			}
		}
		var scoped = emitModuleScopedHelpers(prog, includeModule, useF32);
		var si = 0;
		while (si < scoped.length) {
			lines.push(scoped[si]);
			si = si + 1;
		}
		return lines.join("\n");
	}

	/**
	 * Generates only the module-scoped per-enum, Result error, Hashable key,
	 * and abstract static helpers for modules matching `includeModule`.
	 * Used to emit `TestTastHelpers.swift` in split-output mode without
	 * duplicating the shared prelude from `TastHelpers.swift`.
	 */
	public static function emitScopedTastHelpers(prog:IrProgram, includeModule:String->Bool, useF32:Bool = false):String {
		var lines = emitModuleScopedHelpers(prog, includeModule, useF32);
		if (lines.length == 0) {
			return "";
		}
		var out:Array<String> = [
			"// Generated by the brbr Swift Target AST pipeline. Do not edit.",
			""
		];
		var i = 0;
		while (i < lines.length) {
			out.push(lines[i]);
			i = i + 1;
		}
		return out.join("\n");
	}

	static function irEnumCtorsMatch(a:bir.IrAst.IrEnumDecl, b:bir.IrAst.IrEnumDecl):Bool {
		if (a.ctors.length != b.ctors.length) return false;
		var i = 0;
		while (i < a.ctors.length) {
			var ca = a.ctors[i];
			var cb = b.ctors[i];
			if (ca.name != cb.name || ca.index != cb.index || ca.args.length != cb.args.length) return false;
			var ai = 0;
			while (ai < ca.args.length) {
				if (ca.args[ai].name != cb.args[ai].name) return false;
				if (Std.string(ca.args[ai].ty) != Std.string(cb.args[ai].ty)) return false;
				ai = ai + 1;
			}
			i = i + 1;
		}
		return true;
	}

	static function isDuplicatePublicIrEnum(prog:IrProgram, modIdx:Int, declIdx:Int, en:bir.IrAst.IrEnumDecl):Bool {
		if (IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.PRIVATE)) return false;
		var shortName = en.name;
		var dot = shortName.lastIndexOf(".");
		if (dot >= 0) shortName = shortName.substr(dot + 1);
		var mi = 0;
		while (mi <= modIdx) {
			var mod = prog.modules[mi];
			var limit = mi == modIdx ? declIdx : mod.decls.length;
			var di = 0;
			while (di < limit) {
				switch (mod.decls[di]) {
					case IDEnum(prev) if (!IrTypeUtil.hasFlag(prev.metaFlags, DeclMetaFlags.PRIVATE)):
						var prevShort = prev.name;
						var pdot = prevShort.lastIndexOf(".");
						if (pdot >= 0) prevShort = prevShort.substr(pdot + 1);
						if (prevShort == shortName && irEnumCtorsMatch(prev, en)) {
							return true;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return false;
	}

	static function emitModuleScopedHelpers(prog:IrProgram, includeModule:Null<String->Bool>, useF32:Bool = false):Array<String> {
		var lines:Array<String> = [];
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (includeModule != null && !includeModule(mod.name)) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDEnum(en) if (en.ctors.length > 0 && !SwiftLowerType.isStdResultEnum(en.fullName) && !isDuplicatePublicIrEnum(prog, mi, di, en)):
						var tParams = "";
						if (en.typeParams.length > 0) {
							var names:Array<String> = [];
							var ti = 0;
							while (ti < en.typeParams.length) {
								names.push(en.typeParams[ti].name);
								ti = ti + 1;
							}
							tParams = "<" + names.join(", ") + ">";
						}
						var enumAccess = IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.PRIVATE) ? "internal" : "public";
						var shortEnumName = en.name;
						var eDot = shortEnumName.lastIndexOf(".");
						if (eDot >= 0) shortEnumName = shortEnumName.substr(eDot + 1);
						var enumSig = shortEnumName + tParams;
						lines.push("@inline(__always) " + enumAccess + " func boringEnumIndex" + tParams + "(_ v: " + enumSig + ") -> Int32 {");
						lines.push("  switch v {");
						var ci = 0;
						while (ci < en.ctors.length) {
							var ct = en.ctors[ci];
							lines.push("  case ." + ct.name + ": return " + Std.string(ct.index));
							ci = ci + 1;
						}
						lines.push("  }");
						lines.push("}");
						var hasPayload = false;
						ci = 0;
						while (ci < en.ctors.length) {
							if (en.ctors[ci].args.length > 0) hasPayload = true;
							ci = ci + 1;
						}
						if (hasPayload) {
							var typeLower = new SwiftLowerType(null, null, useF32);
							ci = 0;
							while (ci < en.ctors.length) {
								var ct = en.ctors[ci];
								if (ct.args.length > 0) {
									var ai = 0;
									while (ai < ct.args.length) {
										var binds:Array<String> = [];
										var bi = 0;
										while (bi < ct.args.length) {
											binds.push(bi == ai ? "let p" : "_");
											bi = bi + 1;
										}
										var argTyStr = SwiftPrinterType.printType(typeLower.lowerType(ct.args[ai].ty));
										var fnName = "boringEnumParam_" + shortEnumName + "_" + ct.name + "_" + Std.string(ai);
										lines.push("@inline(__always) " + enumAccess + " func " + fnName + tParams + "(_ v: " + enumSig + ") -> " + argTyStr + " {");
										lines.push("  switch v {");
										lines.push("  case ." + ct.name + "(" + binds.join(", ") + "): return p");
										if (en.ctors.length > 1) {
											lines.push("  default: fatalError(\"enum param mismatch\")");
										}
										lines.push("  }");
										lines.push("}");
										ai = ai + 1;
									}
								}
								ci = ci + 1;
							}
						}
						lines.push("");
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		var resultErrEnums = collectResultErrorTypes(prog, includeModule);
		var rei = 0;
		while (rei < resultErrEnums.length) {
			lines.push("extension " + resultErrEnums[rei] + ": Error {}");
			rei = rei + 1;
		}
		if (resultErrEnums.length > 0) {
			lines.push("");
		}
		var hashableExts = collectHashableKeyExtensions(prog, includeModule);
		var hei = 0;
		while (hei < hashableExts.length) {
			lines.push(hashableExts[hei]);
			hei = hei + 1;
		}
		// Abstract static extensions are emitted in their owning module file.
		return lines;
	}

	static function collectAbstractStaticExtensions(prog:IrProgram, ?includeModule:Null<String->Bool>, useF32:Bool = false):Array<String> {
		var absNames:Array<String> = [];
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDAbstract(abs):
						if (!containsStr(absNames, abs.name)) absNames.push(abs.name);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		var out:Array<String> = [];
		var typeLower = new SwiftLowerType(null, null, useF32);
		var emitted:Array<String> = [];
		mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (includeModule != null && !includeModule(mod.name)) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls) if (cls.name.length > 6 && cls.name.substr(cls.name.length - 6) == "_Impl_"):
						var baseName = cls.name.substr(0, cls.name.length - 6);
						if (containsStr(absNames, baseName) && cls.statics.length > 0) {
							var bodyLines:Array<String> = [];
							var si = 0;
							while (si < cls.statics.length) {
								var sf = cls.statics[si];
								switch (sf.kind) {
									case IFKVar(_, _):
										var key = baseName + "." + sf.name;
										if (!containsStr(emitted, key)) {
											emitted.push(key);
											var tyStr = SwiftPrinterType.printType(typeLower.lowerType(sf.ty));
											bodyLines.push("  public static var " + sf.name + ": " + tyStr + " { return " + cls.name + "." + sf.name + " }");
										}
									case _:
								}
								si = si + 1;
							}
							if (bodyLines.length > 0) {
								out.push("extension " + baseName + " {\n" + bodyLines.join("\n") + "\n}\n");
							}
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function collectHashableKeyExtensions(prog:IrProgram, ?includeModule:Null<String->Bool>):Array<String> {
		var keyNames:Array<String> = [];
		function isHashableScalar(ty:IrType):Bool {
			return switch (ty) {
				case TBool | TInt(_) | TFloat(_) | TString: true;
				case _: false;
			};
		}
		function visitType(ty:Null<IrType>):Void {
			if (ty == null) return;
			switch (ty) {
				case TClass(fullName, params):
					if ((fullName == "haxe.ds.HashMap" || fullName == "HashMap" || fullName == "std.HashMap" || fullName == "Dictionary") && params.length == 2) {
						switch (params[0]) {
							case TClass(keyFull, _):
								var dot = keyFull.lastIndexOf(".");
								var shortName = dot >= 0 ? keyFull.substr(dot + 1) : keyFull;
								if (!containsStr(keyNames, shortName)) keyNames.push(shortName);
							case _:
						}
					}
					var pi = 0;
					while (pi < params.length) {
						visitType(params[pi]);
						pi = pi + 1;
					}
				case TEnum(_, params) | TInterface(_, params) | TAbstract(_, params, _) | TTypedef(_, _, params, _):
					var pi = 0;
					while (pi < params.length) {
						visitType(params[pi]);
						pi = pi + 1;
					}
				case TNull(inner):
					visitType(inner);
				case TFn(args, ret):
					var ai = 0;
					while (ai < args.length) {
						visitType(args[ai].ty);
						ai = ai + 1;
					}
					visitType(ret);
				case _:
			}
		}
		function visitExpr(expr:Null<IrExpr>):Void {
			if (expr == null) return;
			visitType(expr.ty);
			switch (expr.kind) {
				case EVar(v, init):
					visitType(v.ty);
					visitExpr(init);
				case ELocal(v):
					visitType(v.ty);
				case EBlock(exprs):
					for (e in exprs) visitExpr(e);
				case ECall(callee, args):
					visitExpr(callee);
					for (a in args) visitExpr(a);
				case ENew(_, tparams, args):
					for (tp in tparams) visitType(tp);
					for (a in args) visitExpr(a);
				case EField(target, _, _):
					visitExpr(target);
				case EArray(target, idx):
					visitExpr(target);
					visitExpr(idx);
				case EBinOp(_, l, r):
					visitExpr(l);
					visitExpr(r);
				case EUnOp(_, _, e):
					visitExpr(e);
				case EIf(c, t, e):
					visitExpr(c);
					visitExpr(t);
					visitExpr(e);
				case EWhile(c, b, _):
					visitExpr(c);
					visitExpr(b);
				case ERangeFor(iterVar, s, e, b):
					visitType(iterVar.ty);
					visitExpr(s);
					visitExpr(e);
					visitExpr(b);
				case ESwitch(subj, cases, def, _):
					visitExpr(subj);
					for (c in cases) {
						for (cv in c.values) visitExpr(cv);
						visitExpr(c.body);
					}
					visitExpr(def);
				case EReturn(v):
					visitExpr(v);
				case EThrow(v):
					visitExpr(v);
				case ETry(b, catches):
					visitExpr(b);
					for (ct in catches) {
						visitType(ct.local.ty);
						visitExpr(ct.body);
					}
				case EFunction(fn):
					visitType(fn.retTy);
					for (a in fn.args) visitType(a.ty);
					visitExpr(fn.body);
				case EArrayDecl(elems):
					for (e in elems) visitExpr(e);
				case ECast(e, ty, _):
					visitType(ty);
					visitExpr(e);
				case EObjectDecl(_, fields):
					for (f in fields) visitExpr(f.expr);
				case EMeta(_, inner):
					visitExpr(inner);
				case EEnumIndex(e) | EEnumParameter(e, _, _, _):
					visitExpr(e);
				case _:
			}
		}
		function visitField(f:IrField):Void {
			visitType(f.ty);
			switch (f.kind) {
				case IFKMethod(fn):
					visitType(fn.retTy);
					for (a in fn.args) visitType(a.ty);
					visitExpr(fn.body);
				case IFKVar(_, _):
					visitExpr(f.init);
				case _:
			}
		}
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						var fi = 0;
						while (fi < cls.fields.length) {
							visitField(cls.fields[fi]);
							fi = fi + 1;
						}
						fi = 0;
						while (fi < cls.statics.length) {
							visitField(cls.statics[fi]);
							fi = fi + 1;
						}
						if (cls.ctor != null) visitField(cls.ctor);
					case IDTypedef(def):
						visitType(def.target);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		var out:Array<String> = [];
		mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (includeModule != null && !includeModule(mod.name)) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls) if (containsStr(keyNames, cls.name)):
						if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)
							&& cls.superClass == null
							&& cls.typeParams.length == 0) {
							di = di + 1;
							continue;
						}
						var stored:Array<String> = [];
						var allOk = true;
						var fi = 0;
						while (fi < cls.fields.length) {
							var f = cls.fields[fi];
							switch (f.kind) {
								case IFKVar(_, _):
									if (isHashableScalar(f.ty)) {
										stored.push(f.name);
									} else {
										allOk = false;
									}
								case _:
							}
							fi = fi + 1;
						}
						var hasPrinterEq = !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE)
							&& cls.superClass == null
							&& cls.typeParams.length == 0
							&& cls.name != "BoringException"
							&& cls.name != "Test";
						if (allOk && stored.length > 0) {
							var eqParts:Array<String> = [];
							var hashLines:Array<String> = [];
							var si = 0;
							while (si < stored.length) {
								var fn = stored[si];
								eqParts.push("lhs." + fn + " == rhs." + fn);
								hashLines.push("    hasher.combine(" + fn + ")");
								si = si + 1;
							}
							var eqBlock = hasPrinterEq ? "" : (
								"  public static func == (lhs: " + cls.name + ", rhs: " + cls.name + ") -> Bool {\n"
								+ "    return " + eqParts.join(" && ") + "\n"
								+ "  }\n"
							);
							out.push(
								"extension " + cls.name + ": Hashable {\n"
								+ eqBlock
								+ "  public func hash(into hasher: inout Hasher) {\n"
								+ hashLines.join("\n") + "\n"
								+ "  }\n"
								+ "}\n"
							);
						} else if (!allOk) {
							var hasToStringMethod = false;
							var tfi = 0;
							while (tfi < cls.fields.length) {
								if (cls.fields[tfi].name == "toString") {
									hasToStringMethod = true;
									break;
								}
								tfi = tfi + 1;
							}
							var isDataCls = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS);
							var hashExpr = (isDataCls && cls.superClass == null && cls.typeParams.length == 0 && hasToStringMethod)
								? "self.toString()"
								: "ObjectIdentifier(self)";
							var eqExpr = (isDataCls && cls.superClass == null && cls.typeParams.length == 0 && hasToStringMethod)
								? "lhs.toString() == rhs.toString()"
								: "lhs === rhs";
							var eqBlock = hasPrinterEq ? "" : (
								"  public static func == (lhs: " + cls.name + ", rhs: " + cls.name + ") -> Bool {\n"
								+ "    return " + eqExpr + "\n"
								+ "  }\n"
							);
							out.push(
								"extension " + cls.name + ": Hashable {\n"
								+ eqBlock
								+ "  public func hash(into hasher: inout Hasher) {\n"
								+ "    hasher.combine(" + hashExpr + ")\n"
								+ "  }\n"
								+ "}\n"
							);
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function collectResultErrorTypes(prog:IrProgram, ?includeModule:Null<String->Bool>):Array<String> {
		var out:Array<String> = [];
		var declared:Array<String> = [];
		var aliasTargets = new Map<String, String>();
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (includeModule != null && !includeModule(mod.name)) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDEnum(en) if (!SwiftLowerType.isStdResultEnum(en.fullName)):
						if (!containsStr(declared, en.name)) declared.push(en.name);
					case IDClass(cls):
						if (!containsStr(declared, cls.name)) declared.push(cls.name);
					case IDTypedef(def):
						switch (def.target) {
							case TAnon(_):
								if (!containsStr(declared, def.name)) declared.push(def.name);
							case TTypedef(_, tgtFull, _, _) | TEnum(tgtFull, _) | TClass(tgtFull, _):
								var dot = tgtFull.lastIndexOf(".");
								aliasTargets.set(def.name, dot >= 0 ? tgtFull.substr(dot + 1) : tgtFull);
							case _:
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		function addErrType(errFull:String):Void {
			var lastDot = errFull.lastIndexOf(".");
			var shortName = lastDot >= 0 ? errFull.substr(lastDot + 1) : errFull;
			var hops = 0;
			while (aliasTargets.exists(shortName) && hops < 8) {
				shortName = aliasTargets.get(shortName);
				hops = hops + 1;
			}
			var skipFaultAlias = shortName == "BoringUStringFault"
				|| (shortName == "UStringFault" && !hasModule(prog, "std.UStringFault"))
				|| (shortName == "VmError" && programHasBeepModules(prog))
				|| (shortName == "ArithErr" && programHasBeepModules(prog) && !programHasEnum(prog, "ArithErr"));
			if (!skipFaultAlias && containsStr(declared, shortName) && !containsStr(out, shortName)) {
				out.push(shortName);
			}
		}
		function addErrFromType(errTy:IrType):Void {
			switch (errTy) {
				case TEnum(errFull, _) | TTypedef(_, errFull, _, _):
					addErrType(errFull);
				case TClass(errFull, errParams):
					if ((errFull == "Array" || errFull == "std.Array" || errFull == "std.Vec") && errParams.length == 1) {
						addErrFromType(errParams[0]);
					} else {
						addErrType(errFull);
					}
				case TNull(inner):
					addErrFromType(inner);
				case _:
			}
		}
		function visitType(ty:Null<IrType>):Void {
			if (ty == null) return;
			switch (ty) {
				case TEnum(fullName, params):
					if (SwiftLowerType.isStdResultEnum(fullName) && params.length == 2) {
						addErrFromType(params[1]);
					}
					var pi = 0;
					while (pi < params.length) {
						visitType(params[pi]);
						pi = pi + 1;
					}
				case TClass(_, params) | TTypedef(_, _, params, _) | TAbstract(_, params, _) | TInterface(_, params):
					var pi = 0;
					while (pi < params.length) {
						visitType(params[pi]);
						pi = pi + 1;
					}
				case TNull(inner):
					visitType(inner);
				case TFn(args, ret):
					var ai = 0;
					while (ai < args.length) {
						visitType(args[ai].ty);
						ai = ai + 1;
					}
					visitType(ret);
				case _:
			}
		}
		function visitExpr(expr:Null<IrExpr>):Void {
			if (expr == null) return;
			visitType(expr.ty);
			switch (expr.kind) {
				case EConst(_) | ETypeExpr(_) | EBreak | EContinue:
				case ELocal(v):
					visitType(v.ty);
				case EArray(t, i):
					visitExpr(t);
					visitExpr(i);
				case EBinOp(_, l, r):
					visitExpr(l);
					visitExpr(r);
				case EUnOp(_, _, o):
					visitExpr(o);
				case EField(t, _, _):
					visitExpr(t);
				case ECall(callee, args):
					visitExpr(callee);
					for (a in args) visitExpr(a);
				case ENew(_, tps, args):
					for (tp in tps) visitType(tp);
					for (a in args) visitExpr(a);
				case EFunction(fn):
					for (a in fn.args) visitType(a.ty);
					visitType(fn.retTy);
					visitExpr(fn.body);
				case EVar(v, init):
					visitType(v.ty);
					visitExpr(init);
				case EBlock(stmts):
					for (st in stmts) visitExpr(st);
				case EIf(cond, th, el):
					visitExpr(cond);
					visitExpr(th);
					visitExpr(el);
				case ERangeFor(iterVar, st, en, body):
					visitType(iterVar.ty);
					visitExpr(st);
					visitExpr(en);
					visitExpr(body);
				case EWhile(cond, body, _):
					visitExpr(cond);
					visitExpr(body);
				case ESwitch(subj, cases, defB, _):
					visitExpr(subj);
					for (cs in cases) {
						for (cv in cs.values) visitExpr(cv);
						visitExpr(cs.body);
					}
					visitExpr(defB);
				case ETry(body, catches):
					visitExpr(body);
					for (ct in catches) {
						visitType(ct.local.ty);
						visitExpr(ct.body);
					}
				case EReturn(v):
					visitExpr(v);
				case EThrow(v):
					visitExpr(v);
				case ECast(inner, targetTy, _):
					visitExpr(inner);
					visitType(targetTy);
				case EArrayDecl(elems):
					for (el in elems) visitExpr(el);
				case EObjectDecl(_, fields):
					for (fl in fields) visitExpr(fl.expr);
				case EMeta(_, inner):
					visitExpr(inner);
				case EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
					visitExpr(inner);
			}
		}
		mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						function visitField(fl:IrField):Void {
							visitType(fl.ty);
							visitExpr(fl.init);
							switch (fl.kind) {
								case IFKMethod(fn):
									for (a in fn.args) visitType(a.ty);
									visitType(fn.retTy);
									visitExpr(fn.body);
								case IFKVar(_, _):
							}
						}
						var fi = 0;
						while (fi < cls.fields.length) {
							visitField(cls.fields[fi]);
							fi = fi + 1;
						}
						fi = 0;
						while (fi < cls.statics.length) {
							visitField(cls.statics[fi]);
							fi = fi + 1;
						}
						if (cls.ctor != null) {
							visitField(cls.ctor);
						}
					case IDEnum(en):
						var ci = 0;
						while (ci < en.ctors.length) {
							visitType(en.ctors[ci].ty);
							var ai = 0;
							while (ai < en.ctors[ci].args.length) {
								visitType(en.ctors[ci].args[ai].ty);
								ai = ai + 1;
							}
							ci = ci + 1;
						}
					case IDTypedef(def):
						visitType(def.target);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function isUntypedIrCatch(ty:IrType):Bool {
		return switch (ty) {
			case TError: true;
			case TClass(fullName, _): fullName == "Object" || fullName == "Exception";
			case _: false;
		};
	}

	static function containsStr(items:Array<String>, val:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == val) return true;
			i = i + 1;
		}
		return false;
	}

	static function callKey(callee:IrExpr):Null<String> {
		return switch (callee.kind) {
			case EField(target, fieldName, true):
				switch (target.kind) {
					case ETypeExpr(fullName): fullName + "." + fieldName;
					case _: null;
				}
			case EField(target, fieldName, false):
				switch (target.ty) {
					case TClass(fullName, _): fullName + "." + fieldName;
					case _: null;
				}
			case EMeta(_, inner): callKey(inner);
			case _: null;
		};
	}

	static function exprHasDirectThrow(e:IrExpr):Bool {
		return switch (e.kind) {
			case EThrow(_): true;
			case ETry(_, catches):
				var i = 0;
				while (i < catches.length) {
					if (!isUntypedIrCatch(catches[i].local.ty)) return true;
					if (exprHasDirectThrow(catches[i].body)) return true;
					i = i + 1;
				}
				false;
			case EFunction(_): false;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasDirectThrow(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, f): exprHasDirectThrow(c) || exprHasDirectThrow(t) || (f != null && exprHasDirectThrow(f));
			case EWhile(c, b, _): exprHasDirectThrow(c) || exprHasDirectThrow(b);
			case ERangeFor(_, s, en, b): exprHasDirectThrow(s) || exprHasDirectThrow(en) || exprHasDirectThrow(b);
			case ESwitch(subj, cases, def, _):
				if (exprHasDirectThrow(subj)) return true;
				var i = 0;
				while (i < cases.length) {
					if (exprHasDirectThrow(cases[i].body)) return true;
					i = i + 1;
				}
				def != null && exprHasDirectThrow(def);
			case EVar(_, init): init != null && exprHasDirectThrow(init);
			case EReturn(v): v != null && exprHasDirectThrow(v);
			case EBinOp(_, l, r): exprHasDirectThrow(l) || exprHasDirectThrow(r);
			case EUnOp(_, _, o): exprHasDirectThrow(o);
			case ECall(c, args):
				if (exprHasDirectThrow(c)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprHasDirectThrow(args[i])) return true;
					i = i + 1;
				}
				false;
			case EArray(t, idx): exprHasDirectThrow(t) || exprHasDirectThrow(idx);
			case EField(t, _, _): exprHasDirectThrow(t);
			case ECast(inner, _, _): exprHasDirectThrow(inner);
			case EEnumIndex(inner) | EEnumParameter(inner, _, _, _): exprHasDirectThrow(inner);
			case ENew(_, _, args) | EArrayDecl(args):
				var i = 0;
				while (i < args.length) {
					if (exprHasDirectThrow(args[i])) return true;
					i = i + 1;
				}
				false;
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (exprHasDirectThrow(fields[i].expr)) return true;
					i = i + 1;
				}
				false;
			case EMeta(_, inner): exprHasDirectThrow(inner);
			case _: false;
		};
	}

	static function exprCallsAny(e:IrExpr, targets:Array<String>):Bool {
		return switch (e.kind) {
			case ECall(callee, args):
				var k = callKey(callee);
				if (k != null && containsStr(targets, k)) return true;
				if (exprCallsAny(callee, targets)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprCallsAny(args[i], targets)) return true;
					i = i + 1;
				}
				false;
			case ETry(_, catches):
				var i = 0;
				while (i < catches.length) {
					if (exprCallsAny(catches[i].body, targets)) return true;
					i = i + 1;
				}
				false;
			case EFunction(_): false;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprCallsAny(stmts[i], targets)) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, f): exprCallsAny(c, targets) || exprCallsAny(t, targets) || (f != null && exprCallsAny(f, targets));
			case EWhile(c, b, _): exprCallsAny(c, targets) || exprCallsAny(b, targets);
			case ERangeFor(_, s, en, b): exprCallsAny(s, targets) || exprCallsAny(en, targets) || exprCallsAny(b, targets);
			case ESwitch(subj, cases, def, _):
				if (exprCallsAny(subj, targets)) return true;
				var i = 0;
				while (i < cases.length) {
					if (exprCallsAny(cases[i].body, targets)) return true;
					i = i + 1;
				}
				def != null && exprCallsAny(def, targets);
			case EVar(_, init): init != null && exprCallsAny(init, targets);
			case EReturn(v): v != null && exprCallsAny(v, targets);
			case EBinOp(_, l, r): exprCallsAny(l, targets) || exprCallsAny(r, targets);
			case EUnOp(_, _, o): exprCallsAny(o, targets);
			case EThrow(v): exprCallsAny(v, targets);
			case EArray(t, idx): exprCallsAny(t, targets) || exprCallsAny(idx, targets);
			case EField(t, _, _): exprCallsAny(t, targets);
			case ECast(inner, _, _): exprCallsAny(inner, targets);
			case EEnumIndex(inner) | EEnumParameter(inner, _, _, _): exprCallsAny(inner, targets);
			case ENew(_, _, args) | EArrayDecl(args):
				var i = 0;
				while (i < args.length) {
					if (exprCallsAny(args[i], targets)) return true;
					i = i + 1;
				}
				false;
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (exprCallsAny(fields[i].expr, targets)) return true;
					i = i + 1;
				}
				false;
			case EMeta(_, inner): exprCallsAny(inner, targets);
			case _: false;
		};
	}

	static function collectThrowingMethods(view:IrView):Array<String> {
		var out:Array<String> = [];
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						var si = 0;
						while (si < cls.statics.length) {
							var sf = cls.statics[si];
							switch (sf.kind) {
								case IFKMethod(func) if (func.body != null && exprHasDirectThrow(func.body)):
									var key = cls.fullName + "." + sf.name;
									if (!containsStr(out, key)) out.push(key);
								case _:
							}
							si = si + 1;
						}
						var fi = 0;
						while (fi < cls.fields.length) {
							var mf = cls.fields[fi];
							switch (mf.kind) {
								case IFKMethod(func) if (func.body != null && exprHasDirectThrow(func.body)):
									var key = cls.fullName + "." + mf.name;
									if (!containsStr(out, key)) out.push(key);
								case _:
							}
							fi = fi + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		var changed = true;
		while (changed) {
			changed = false;
			mi = 0;
			while (mi < view.program.modules.length) {
				var mod = view.program.modules[mi];
				var di = 0;
				while (di < mod.decls.length) {
					switch (mod.decls[di]) {
						case IDClass(cls):
							var si = 0;
							while (si < cls.statics.length) {
								var sf = cls.statics[si];
								switch (sf.kind) {
									case IFKMethod(func) if (func.body != null):
										var key = cls.fullName + "." + sf.name;
										if (!containsStr(out, key) && exprCallsAny(func.body, out)) {
											out.push(key);
											changed = true;
										}
									case _:
								}
								si = si + 1;
							}
							var fi = 0;
							while (fi < cls.fields.length) {
								var mf = cls.fields[fi];
								switch (mf.kind) {
									case IFKMethod(func) if (func.body != null):
										var key = cls.fullName + "." + mf.name;
										if (!containsStr(out, key) && exprCallsAny(func.body, out)) {
											out.push(key);
											changed = true;
										}
									case _:
								}
								fi = fi + 1;
							}
						case _:
					}
					di = di + 1;
				}
				mi = mi + 1;
			}
		}
		return out;
	}

	public static function moduleRelPath(moduleName:String):String {
		var parts = moduleName.split(".");
		return parts.join("/") + ".swift";
	}

	static function collectProgramRecursiveEnums(view:IrView):Array<String> {
		var out = new Array<String>();
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDEnum(en):
						if (isEnumSelfRecursive(en.fullName, en.ctors)) {
							out.push(en.fullName);
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function isEnumSelfRecursive(enumFullName:String, ctors:Array<bir.IrAst.IrEnumCtor>):Bool {
		var ci = 0;
		while (ci < ctors.length) {
			var ai = 0;
			while (ai < ctors[ci].args.length) {
				if (typeMentionsEnum(ctors[ci].args[ai].ty, enumFullName)) {
					return true;
				}
				ai = ai + 1;
			}
			ci = ci + 1;
		}
		return false;
	}

	static function typeMentionsEnum(ty:Null<IrType>, enumFullName:String):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TEnum(fullName, params):
				if (fullName == enumFullName) {
					return true;
				}
				var i = 0;
				while (i < params.length) {
					if (typeMentionsEnum(params[i], enumFullName)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TNull(inner):
				typeMentionsEnum(inner, enumFullName);
			case TClass(_, params) | TInterface(_, params) | TTypedef(_, _, params, _):
				var i = 0;
				while (i < params.length) {
					if (typeMentionsEnum(params[i], enumFullName)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TAbstract(_, params, underlying):
				if (typeMentionsEnum(underlying, enumFullName)) {
					return true;
				}
				var i = 0;
				while (i < params.length) {
					if (typeMentionsEnum(params[i], enumFullName)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TTypeRef(target):
				typeMentionsEnum(target, enumFullName);
			case _:
				false;
		};
	}

	private static function buildSha256EnumSwift(includeEncode:Bool):Array<String> {
		var out:Array<String> = [
			"public enum Sha256 {",
			"  private static let k: [UInt32] = [",
			"    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,",
			"    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,",
			"    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,",
			"    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,",
			"    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,",
			"    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,",
			"    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,",
			"    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2",
			"  ]",
			"  @inline(__always) private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { return (x >> n) | (x << (32 - n)) }",
			"  public static func make(_ input: [UInt8]) -> [UInt8] {",
			"    var msg = input",
			"    let bitLen = UInt64(msg.count) * 8",
			"    msg.append(0x80)",
			"    while (msg.count % 64) != 56 { msg.append(0) }",
			"    for shift in stride(from: 56, through: 0, by: -8) { msg.append(UInt8(truncatingIfNeeded: bitLen >> UInt64(shift))) }",
			"    var h0: UInt32 = 0x6a09e667",
			"    var h1: UInt32 = 0xbb67ae85",
			"    var h2: UInt32 = 0x3c6ef372",
			"    var h3: UInt32 = 0xa54ff53a",
			"    var h4: UInt32 = 0x510e527f",
			"    var h5: UInt32 = 0x9b05688c",
			"    var h6: UInt32 = 0x1f83d9ab",
			"    var h7: UInt32 = 0x5be0cd19",
			"    var w = [UInt32](repeating: 0, count: 64)",
			"    var off = 0",
			"    while off < msg.count {",
			"      for i in 0..<16 {",
			"        let b = off + i * 4",
			"        w[i] = (UInt32(msg[b]) << 24) | (UInt32(msg[b + 1]) << 16) | (UInt32(msg[b + 2]) << 8) | UInt32(msg[b + 3])",
			"      }",
			"      for i in 16..<64 {",
			"        let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)",
			"        let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)",
			"        w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1",
			"      }",
			"      var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7",
			"      for i in 0..<64 {",
			"        let S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)",
			"        let ch = (e & f) ^ ((~e) & g)",
			"        let temp1 = h &+ S1 &+ ch &+ k[i] &+ w[i]",
			"        let S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)",
			"        let maj = (a & b) ^ (a & c) ^ (b & c)",
			"        let temp2 = S0 &+ maj",
			"        h = g; g = f; f = e; e = d &+ temp1; d = c; c = b; b = a; a = temp1 &+ temp2",
			"      }",
			"      h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d",
			"      h4 = h4 &+ e; h5 = h5 &+ f; h6 = h6 &+ g; h7 = h7 &+ h",
			"      off += 64",
			"    }",
			"    let words = [h0, h1, h2, h3, h4, h5, h6, h7]",
			"    var out = [UInt8]()",
			"    out.reserveCapacity(32)",
			"    for word in words {",
			"      out.append(UInt8((word >> 24) & 0xff))",
			"      out.append(UInt8((word >> 16) & 0xff))",
			"      out.append(UInt8((word >> 8) & 0xff))",
			"      out.append(UInt8(word & 0xff))",
			"    }",
			"    return out",
			"  }"
		];
		if (includeEncode) {
			out.push("  public static func encode(_ s: String) -> String { return make(Array(s.utf8)).toHex() }");
		}
		out.push("}");
		out.push("");
		return out;
	}

	public static function emitBeepRuntimeSource(standalone:Bool = true, includeStringError:Bool = true, includeReadError:Bool = true, includeOption:Bool = false, includeJsonError:Bool = false, includeArithErr:Bool = false, includeFs:Bool = false, hasFsType:Bool = false, includeVmPlugin:Bool = false, ?program:bir.IrModule.IrProgram):String {
		var lines:Array<String> = [
			"// Generated by the brbr Swift target (Beep runtime). Do not edit.",
			"",
			"import Foundation",
			"import Dispatch",
			"",
			"public enum BeepResult<T, E> {",
			"  case ok(T)",
			"  case err(E)",
			"",
			"  public func isOk() -> Bool {",
			"    switch self {",
			"    case .ok: return true",
			"    case .err: return false",
			"    }",
			"  }",
			"",
			"  public func isErr() -> Bool {",
			"    switch self {",
			"    case .ok: return false",
			"    case .err: return true",
			"    }",
			"  }",
			"",
			"  public func okValue() -> T? {",
			"    switch self {",
			"    case .ok(let v): return v",
			"    case .err: return nil",
			"    }",
			"  }",
			"",
			"  public func errValue() -> E? {",
			"    switch self {",
			"    case .ok: return nil",
			"    case .err(let e): return e",
			"    }",
			"  }",
			"}",
			"",
			"extension BeepResult where E: Error {",
			"  public func toSwiftResult() -> Swift.Result<T, E> {",
			"    switch self {",
			"    case .ok(let v): return .success(v)",
			"    case .err(let e): return .failure(e)",
			"    }",
			"  }",
			"",
			"  public func get() throws(E) -> T {",
			"    switch self {",
			"    case .ok(let v): return v",
			"    case .err(let e): throw e",
			"    }",
			"  }",
			"}",
			""
		];
		if (standalone && includeStringError) {
			lines.push("extension String: @retroactive Error {}");
			lines.push("extension Array: @retroactive Error where Element: Error {}");
			lines.push("");
		}
		var pageAndOps:Array<String> = [
			"public final class Page {",
			"  public static let pageSize: Int = 65536",
			"  public var bytes: [UInt8]",
			"",
			"  public init(size: Int = Page.pageSize) {",
			"    let clamped = size < 0 ? 0 : size",
			"    self.bytes = [UInt8](repeating: 0, count: clamped)",
			"  }",
			"",
			"  public init(bytes: [UInt8]) {",
			"    self.bytes = bytes",
			"  }",
			"",
			"  public var count: Int32 {",
			"    return Int32(self.bytes.count)",
			"  }",
			"",
			"  public func readU8(_ offset: Int) -> UInt8? {",
			"    if offset < 0 || offset >= self.bytes.count { return nil }",
			"    return self.bytes[offset]",
			"  }",
			"",
			"  public func writeU8(_ offset: Int, _ value: UInt8) -> Bool {",
			"    if offset < 0 || offset >= self.bytes.count { return false }",
			"    self.bytes[offset] = value",
			"    return true",
			"  }",
			"",
			"  public func readU32LE(_ offset: Int) -> UInt32? {",
			"    if offset < 0 || offset > self.bytes.count - 4 { return nil }",
			"    let b0 = UInt32(self.bytes[offset])",
			"    let b1 = UInt32(self.bytes[offset + 1]) << 8",
			"    let b2 = UInt32(self.bytes[offset + 2]) << 16",
			"    let b3 = UInt32(self.bytes[offset + 3]) << 24",
			"    return b0 | b1 | b2 | b3",
			"  }",
			"",
			"  public func writeU32LE(_ offset: Int, _ value: UInt32) -> Bool {",
			"    if offset < 0 || offset > self.bytes.count - 4 { return false }",
			"    self.bytes[offset] = UInt8(value & 0xFF)",
			"    self.bytes[offset + 1] = UInt8((value >> 8) & 0xFF)",
			"    self.bytes[offset + 2] = UInt8((value >> 16) & 0xFF)",
			"    self.bytes[offset + 3] = UInt8((value >> 24) & 0xFF)",
			"    return true",
			"  }",
			"",
			"  public func readBytes(_ offset: Int, _ length: Int) -> [UInt8]? {",
			"    if offset < 0 || length < 0 || offset > self.bytes.count - length { return nil }",
			"    return Array(self.bytes[offset..<(offset + length)])",
			"  }",
			"",
			"  public func writeBytes(_ offset: Int, _ data: [UInt8]) -> Bool {",
			"    if offset < 0 || offset > self.bytes.count - data.count { return false }",
			"    var i = 0",
			"    while i < data.count {",
			"      self.bytes[offset + i] = data[i]",
			"      i += 1",
			"    }",
			"    return true",
			"  }",
			"}",
			""
		];
		for (line in pageAndOps) {
			lines.push(line);
		}
		if (standalone) {
			lines.push("@inline(__always) public func boringAdd(_ a: Int32, _ b: Int32) -> Int32 { return a &+ b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringAdd(_ a: Float, _ b: Float) -> Float { return a + b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringAdd(_ a: Double, _ b: Double) -> Double { return a + b }");
			lines.push("@inline(__always) public func boringSub(_ a: Int32, _ b: Int32) -> Int32 { return a &- b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Int64, _ b: Int64) -> Int64 { return a &- b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Float, _ b: Float) -> Float { return a - b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Double, _ b: Double) -> Double { return a - b }");
			lines.push("@inline(__always) public func boringMul(_ a: Int32, _ b: Int32) -> Int32 { return a &* b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Float, _ b: Float) -> Float { return a * b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Double, _ b: Double) -> Double { return a * b }");
			lines.push("@inline(__always) public func boringUShr(_ a: Int32, _ b: Int32) -> Int32 { return Int32(bitPattern: UInt32(bitPattern: a) >> UInt32(b & 31)) }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringUShr(_ a: Int64, _ b: Int32) -> Int64 { return Int64(bitPattern: UInt64(bitPattern: a) >> UInt64(b & 63)) }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringUShr(_ a: UInt32, _ b: Int32) -> UInt32 { return a >> UInt32(b & 31) }");
			lines.push("@_disfavoredOverload @inline(__always) public func ^ (lhs: UInt32, rhs: Int32) -> UInt32 { return lhs ^ UInt32(bitPattern: rhs) }");
			lines.push("public protocol BoringSortedComparable {");
			lines.push("  func boringCompareTo(_ other: Any) -> Int32");
			lines.push("}");
			lines.push("public func boringSortedCompare<K>(_ a: K, _ b: K) -> Int32 {");
			lines.push("  if let x = a as? Int32, let y = b as? Int32 { return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? Int64, let y = b as? Int64 { return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? String, let y = b as? String { return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? Double, let y = b as? Double { if x.isNaN && y.isNaN { return 0 }; if x.isNaN { return 1 }; if y.isNaN { return -1 }; return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? Float, let y = b as? Float { if x.isNaN && y.isNaN { return 0 }; if x.isNaN { return 1 }; if y.isNaN { return -1 }; return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? Bool, let y = b as? Bool { return x == y ? 0 : (x ? 1 : -1) }");
			lines.push("  if let x = a as? BoringSortedComparable { return x.boringCompareTo(b) }");
			lines.push("  return 0");
			lines.push("}");
			lines.push("public func boringHashSortedValue(_ value: Any, into hasher: inout Hasher) {");
			lines.push("  if let x = value as? Int32 { hasher.combine(UInt8(1)); hasher.combine(x); return }");
			lines.push("  if let x = value as? Int64 { hasher.combine(UInt8(2)); hasher.combine(x); return }");
			lines.push("  if let x = value as? [UInt16] { hasher.combine(UInt8(3)); hasher.combine(x); return }");
			lines.push("  if let x = value as? String { hasher.combine(UInt8(4)); hasher.combine(Array(x.utf16)); return }");
			lines.push("  if let x = value as? Double { hasher.combine(UInt8(5)); if x.isNaN { hasher.combine(UInt8(1)) } else { hasher.combine(UInt8(0)); hasher.combine(x == 0.0 ? 0.0 : x) }; return }");
			lines.push("  if let x = value as? Float { hasher.combine(UInt8(6)); if x.isNaN { hasher.combine(UInt8(1)) } else { hasher.combine(UInt8(0)); hasher.combine(x == 0.0 ? Float(0.0) : x) }; return }");
			lines.push("  if let x = value as? Bool { hasher.combine(UInt8(7)); hasher.combine(x); return }");
			lines.push("  let m = Mirror(reflecting: value)");
			lines.push("  if m.displayStyle == .optional { if let child = m.children.first { hasher.combine(UInt8(8)); boringHashSortedValue(child.value, into: &hasher) } else { hasher.combine(UInt8(0)) }; return }");
			lines.push("  if m.displayStyle == .collection || m.displayStyle == .tuple { hasher.combine(m.displayStyle == .collection ? UInt8(9) : UInt8(10)); let elems = Array(m.children); hasher.combine(elems.count); for el in elems { boringHashSortedValue(el.value, into: &hasher) }; return }");
			lines.push("  if value is BoringSortedComparable { hasher.combine(UInt8(11)); let fields = Array(m.children); hasher.combine(fields.count); for fld in fields { boringHashSortedValue(fld.value, into: &hasher) }; return }");
			lines.push("  hasher.combine(UInt8(12)); hasher.combine(String(describing: type(of: value)))");
			lines.push("}");
			lines.push("public struct Decimal128: Equatable, Hashable, Comparable, CustomStringConvertible, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral {");
			lines.push("  public var value: Decimal");
			lines.push("  public var scale: Int32");
			lines.push("  public init(_ value: Decimal = 0, scale: Int32 = 0) { self.value = value; self.scale = scale }");
			lines.push("  public init(integerLiteral value: Int) { self.value = Decimal(value); self.scale = 0 }");
			lines.push("  public init(floatLiteral value: Double) { self.value = Decimal(value); self.scale = 0 }");
			lines.push("  public func hash(into hasher: inout Hasher) { hasher.combine(value) }");
			lines.push("  public static func fromInt(_ v: Int32) -> Decimal128 { return Decimal128(Decimal(v), scale: 0) }");
			lines.push("  public static func parse(_ s: String) -> Decimal128? {");
			lines.push("    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)");
			lines.push("    guard let d = Decimal(string: t) else { return nil }");
			lines.push("    let sc: Int32 = if let dot = t.firstIndex(of: \".\") { Int32(t.distance(from: t.index(after: dot), to: t.endIndex)) } else { 0 }");
			lines.push("    return Decimal128(d, scale: sc)");
			lines.push("  }");
			lines.push("  public static func fromString(_ s: String) -> Decimal128 { return parse(s) ?? Decimal128(0, scale: 0) }");
			lines.push("  public static func < (lhs: Decimal128, rhs: Decimal128) -> Bool { return lhs.value < rhs.value }");
			lines.push("  public static func == (lhs: Decimal128, rhs: Decimal128) -> Bool { return lhs.value == rhs.value }");
			lines.push("  private static func _decAdd(_ a: Decimal, _ b: Decimal) -> (Decimal, NSDecimalNumber.CalculationError) { var l = a; var r = b; var out = Decimal(); let err = NSDecimalAdd(&out, &l, &r, .plain); return (out, err) }");
			lines.push("  private static func _decSub(_ a: Decimal, _ b: Decimal) -> (Decimal, NSDecimalNumber.CalculationError) { var l = a; var r = b; var out = Decimal(); let err = NSDecimalSubtract(&out, &l, &r, .plain); return (out, err) }");
			lines.push("  private static func _decMul(_ a: Decimal, _ b: Decimal) -> (Decimal, NSDecimalNumber.CalculationError) { var l = a; var r = b; var out = Decimal(); let err = NSDecimalMultiply(&out, &l, &r, .plain); return (out, err) }");
			lines.push("  private static func _decDiv(_ a: Decimal, _ b: Decimal) -> (Decimal, NSDecimalNumber.CalculationError) { var l = a; var r = b; var out = Decimal(); let err = NSDecimalDivide(&out, &l, &r, .plain); return (out, err) }");
			lines.push("  public static func + (lhs: Decimal128, rhs: Decimal128) -> Decimal128 { let (r, err) = _decAdd(lhs.value, rhs.value); if err == .overflow { preconditionFailure(\"Decimal128 overflow\") }; return Decimal128(r, scale: max(lhs.scale, rhs.scale)) }");
			lines.push("  public static func - (lhs: Decimal128, rhs: Decimal128) -> Decimal128 { let (r, err) = _decSub(lhs.value, rhs.value); if err == .overflow { preconditionFailure(\"Decimal128 overflow\") }; return Decimal128(r, scale: max(lhs.scale, rhs.scale)) }");
			lines.push("  public static func * (lhs: Decimal128, rhs: Decimal128) -> Decimal128 { let (r, err) = _decMul(lhs.value, rhs.value); if err == .overflow { preconditionFailure(\"Decimal128 overflow\") }; return Decimal128(r, scale: lhs.scale + rhs.scale) }");
			lines.push("  public func div(_ other: Decimal128, _ target: Int32, _ mode: Any) -> Decimal128 {");
			lines.push("    if other.value == 0 { preconditionFailure(\"Decimal128 division by zero\") }");
			lines.push("    let (q, err) = Self._decDiv(self.value, other.value)");
			lines.push("    if err == .divideByZero { preconditionFailure(\"Decimal128 division by zero\") }");
			lines.push("    if err == .overflow { preconditionFailure(\"Decimal128 division overflow\") }");
			lines.push("    return Decimal128(q, scale: max(self.scale, max(0, target))).setScale(target, mode)");
			lines.push("  }");
			lines.push("  public func divExact(_ other: Decimal128) -> BeepResult<Decimal128, String> {");
			lines.push("    if other.value == 0 { return .err(\"DivByZero\") }");
			lines.push("    let (q, derr) = Self._decDiv(self.value, other.value)");
			lines.push("    if derr == .divideByZero { return .err(\"DivByZero\") }");
			lines.push("    if derr == .overflow || derr == .underflow || derr == .lossOfPrecision { return .err(\"UnevenExactDiv\") }");
			lines.push("    let (prod, merr) = Self._decMul(q, other.value)");
			lines.push("    if merr == .noError && prod == self.value { return .ok(Decimal128(q, scale: max(0, self.scale - other.scale))) }");
			lines.push("    return .err(\"UnevenExactDiv\")");
			lines.push("  }");
			lines.push("  private static func _fitsDec34(_ d: Decimal) -> Bool {");
			lines.push("    if d.isNaN { return false }");
			lines.push("    var s = \"\\(d)\"");
			lines.push("    if s.hasPrefix(\"-\") { s.removeFirst() }");
			lines.push("    if let e = s.firstIndex(where: { $0 == \"e\" || $0 == \"E\" }) { s = String(s[..<e]) }");
			lines.push("    s = s.replacingOccurrences(of: \".\", with: \"\")");
			lines.push("    while s.hasPrefix(\"0\") { s.removeFirst() }");
			lines.push("    while s.hasSuffix(\"0\") { s.removeLast() }");
			lines.push("    return s.count <= 34");
			lines.push("  }");
			lines.push("  public func checkedAdd(_ other: Decimal128) -> BeepResult<Decimal128, ArithErr> { let (r, err) = Self._decAdd(self.value, other.value); if err == .overflow || err == .underflow || !Self._fitsDec34(r) { return .err(.Overflow) }; return .ok(Decimal128(r, scale: max(self.scale, other.scale))) }");
			lines.push("  public func checkedSub(_ other: Decimal128) -> BeepResult<Decimal128, ArithErr> { let (r, err) = Self._decSub(self.value, other.value); if err == .overflow || err == .underflow || !Self._fitsDec34(r) { return .err(.Overflow) }; return .ok(Decimal128(r, scale: max(self.scale, other.scale))) }");
			lines.push("  public func checkedMul(_ other: Decimal128) -> BeepResult<Decimal128, ArithErr> { let (r, err) = Self._decMul(self.value, other.value); if err == .overflow || err == .underflow || !Self._fitsDec34(r) { return .err(.Overflow) }; return .ok(Decimal128(r, scale: self.scale + other.scale)) }");
			lines.push("  private static func _expandDecimal(_ input: String) -> (neg: Bool, intPart: String, fracPart: String) {");
			lines.push("    var raw = input");
			lines.push("    var neg = false");
			lines.push("    if raw.hasPrefix(\"-\") { neg = true; raw.removeFirst() }");
			lines.push("    else if raw.hasPrefix(\"+\") { raw.removeFirst() }");
			lines.push("    var mant = raw");
			lines.push("    var exp = 0");
			lines.push("    if let eIdx = raw.firstIndex(where: { $0 == \"e\" || $0 == \"E\" }) {");
			lines.push("      mant = String(raw[..<eIdx])");
			lines.push("      let expStr = String(raw[raw.index(after: eIdx)...])");
			lines.push("      exp = Int(expStr) ?? 0");
			lines.push("    }");
			lines.push("    let parts = mant.split(separator: \".\", maxSplits: 1, omittingEmptySubsequences: false)");
			lines.push("    let mInt = String(parts[0])");
			lines.push("    let mFrac = parts.count > 1 ? String(parts[1]) : \"\"");
			lines.push("    if exp == 0 { return (neg, mInt.isEmpty ? \"0\" : mInt, mFrac) }");
			lines.push("    let digits = mInt + mFrac");
			lines.push("    let dotPos = mInt.count + exp");
			lines.push("    var intP = \"\"");
			lines.push("    var fracP = \"\"");
			lines.push("    if dotPos <= 0 {");
			lines.push("      intP = \"0\"");
			lines.push("      fracP = String(repeating: \"0\", count: -dotPos) + digits");
			lines.push("    } else if dotPos >= digits.count {");
			lines.push("      intP = digits + String(repeating: \"0\", count: dotPos - digits.count)");
			lines.push("      fracP = \"\"");
			lines.push("    } else {");
			lines.push("      intP = String(digits.prefix(dotPos))");
			lines.push("      fracP = String(digits.dropFirst(dotPos))");
			lines.push("    }");
			lines.push("    while intP.count > 1 && intP.hasPrefix(\"0\") { intP.removeFirst() }");
			lines.push("    return (neg, intP.isEmpty ? \"0\" : intP, fracP)");
			lines.push("  }");
			lines.push("  public func setScale(_ target: Int32, _ mode: Any) -> Decimal128 {");
			lines.push("    let s = max(0, Int(target))");
			lines.push("    let mName = String(describing: mode)");
			lines.push("    let expd = Self._expandDecimal(\"\\(value)\")");
			lines.push("    let neg = expd.neg");
			lines.push("    let intP = expd.intPart");
			lines.push("    let fracP = expd.fracPart");
			lines.push("    if fracP.count <= s {");
			lines.push("      let padded = fracP + String(repeating: \"0\", count: s - fracP.count)");
			lines.push("      let outStr = (neg ? \"-\" : \"\") + intP + (s > 0 ? \".\" + padded : \"\")");
			lines.push("      return Decimal128(Decimal(string: outStr) ?? 0, scale: Int32(s))");
			lines.push("    }");
			lines.push("    let kept = String(fracP.prefix(s))");
			lines.push("    let drop = String(fracP.dropFirst(s))");
			lines.push("    let hasRem = drop.contains { $0 != \"0\" }");
			lines.push("    var inc = false");
			lines.push("    if hasRem, let first = drop.first {");
			lines.push("      let tailNonZero = drop.dropFirst().contains { $0 != \"0\" }");
			lines.push("      let cmpHalf = first > \"5\" ? 1 : (first < \"5\" ? -1 : (tailNonZero ? 1 : 0))");
			lines.push("      let lastDigit = (kept.last ?? intP.last ?? \"0\").wholeNumberValue ?? 0");
			lines.push("      if mName.contains(\"HalfEven\") || mName == \"1\" { inc = cmpHalf > 0 || (cmpHalf == 0 && (lastDigit % 2 != 0)) }");
			lines.push("      else if mName.contains(\"HalfDown\") || mName == \"2\" { inc = cmpHalf > 0 }");
			lines.push("      else if mName.contains(\"Floor\") || mName == \"3\" { inc = neg }");
			lines.push("      else if mName.contains(\"Ceil\") || mName == \"4\" { inc = !neg }");
			lines.push("      else if mName.contains(\"Trunc\") || mName.contains(\"Down\") || mName == \"5\" || mName == \"7\" { inc = false }");
			lines.push("      else if mName.contains(\"Up\") && !mName.contains(\"Half\") || mName == \"6\" { inc = true }");
			lines.push("      else { inc = cmpHalf >= 0 }");
			lines.push("    }");
			lines.push("    var digits = Array(intP + kept)");
			lines.push("    if inc {");
			lines.push("      var carry = 1; var idx = digits.count - 1");
			lines.push("      while idx >= 0 && carry > 0 { let v = (digits[idx].wholeNumberValue ?? 0) + carry; digits[idx] = Character(String(v % 10)); carry = v / 10; idx -= 1 }");
			lines.push("      if carry > 0 { digits.insert(\"1\", at: 0) }");
			lines.push("    }");
			lines.push("    let allStr = String(digits)");
			lines.push("    let splitAt = allStr.count - s");
			lines.push("    let resInt = splitAt > 0 ? String(allStr.prefix(splitAt)) : \"0\"");
			lines.push("    let resFrac = s > 0 ? String(allStr.suffix(s)) : \"\"");
			lines.push("    let isZero = resInt.allSatisfy({ $0 == \"0\" }) && resFrac.allSatisfy({ $0 == \"0\" })");
			lines.push("    let outStr = (neg && !isZero ? \"-\" : \"\") + resInt + (s > 0 ? \".\" + resFrac : \"\")");
			lines.push("    return Decimal128(Decimal(string: outStr) ?? 0, scale: Int32(s))");
			lines.push("  }");
			lines.push("  public var description: String {");
			lines.push("    let expd = Self._expandDecimal(\"\\(value)\")");
			lines.push("    let sign = (expd.neg && !(expd.intPart == \"0\" && expd.fracPart.allSatisfy({ $0 == \"0\" }))) ? \"-\" : \"\"");
			lines.push("    let frac = expd.fracPart");
			lines.push("    if scale <= 0 { return sign + expd.intPart + (frac.isEmpty ? \"\" : \".\" + frac) }");
			lines.push("    let need = Int(scale) - frac.count");
			lines.push("    if need <= 0 { return sign + expd.intPart + (frac.isEmpty ? \"\" : \".\" + frac) }");
			lines.push("    return sign + expd.intPart + \".\" + frac + String(repeating: \"0\", count: need)");
			lines.push("  }");
			lines.push("}");
			lines.push("public typealias BytesView = ArraySlice<UInt8>");
			lines.push("public extension ArraySlice where Element == UInt8 { var length: Int32 { return Int32(self.count) } }");
			lines.push("public final class Buffer { public var data: [UInt8]; public init(_ data: [UInt8] = []) { self.data = data }; public static func writer(_ cap: Int32 = 64) -> ByteWriter { return ByteWriter() }; public static func fromUtf8(_ s: String) -> [UInt8] { return Array(s.utf8) } }");
			lines.push("public typealias std__bytes__Buffer = Buffer");
			lines.push("public final class ByteWriter { public var data: [UInt8] = []; public init() {}; public func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }; public func u8(_ v: Int32) { data.append(UInt8(truncatingIfNeeded: v)) }; @_disfavoredOverload public func u8(_ v: Int8) { data.append(UInt8(bitPattern: v)) }; @_disfavoredOverload public func u8(_ v: UInt8) { data.append(v) }; public func u16le(_ v: Int32) { let u = UInt16(truncatingIfNeeded: v); data.append(UInt8(u & 0xFF)); data.append(UInt8((u >> 8) & 0xFF)) }; @_disfavoredOverload public func u16le(_ v: UInt16) { data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF)) }; @_disfavoredOverload public func u16le(_ v: Int16) { let u = UInt16(bitPattern: v); data.append(UInt8(u & 0xFF)); data.append(UInt8((u >> 8) & 0xFF)) }; public func u32le(_ v: Int32) { let u = UInt32(bitPattern: v); data.append(UInt8(u & 0xFF)); data.append(UInt8((u >> 8) & 0xFF)); data.append(UInt8((u >> 16) & 0xFF)); data.append(UInt8((u >> 24) & 0xFF)) }; @_disfavoredOverload public func u32le(_ v: UInt32) { data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF)); data.append(UInt8((v >> 16) & 0xFF)); data.append(UInt8((v >> 24) & 0xFF)) }; public func f32le(_ v: Double) { u32le(Float(v).bitPattern) }; public func f64le(_ v: Double) { let b = v.bitPattern; u32le(UInt32(truncatingIfNeeded: b)); u32le(UInt32(truncatingIfNeeded: b >> 32)) }; public func utf8(_ s: String) { data.append(contentsOf: s.utf8) }; public func writtenView() -> BytesView { return data[...] }; public func finish() -> Buffer { return Buffer(data) } }");
			if (includeReadError) {
				lines.push(buildByteReaderSwift());
				lines.push("public extension Array where Element == UInt8 { func sliceView(_ start: Int32, _ len: Int32) -> BytesView { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return self[s..<e] }; func sliceCopy(_ start: Int32, _ len: Int32) -> [UInt8] { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return Array(self[s..<e]) }; func u32leAt(_ at: Int32) -> BeepResult<UInt32, ReadError> { let i = Int(at); if i < 0 || i + 4 > self.count { return .err(.Truncated(at, 4)) }; let u = UInt32(self[i]) | (UInt32(self[i + 1]) << 8) | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24); return .ok(u) } }");
			} else {
				lines.push("public extension Array where Element == UInt8 { func sliceView(_ start: Int32, _ len: Int32) -> BytesView { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return self[s..<e] }; func sliceCopy(_ start: Int32, _ len: Int32) -> [UInt8] { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return Array(self[s..<e]) } }");
			}
			lines.push("public extension Int32 { func toI32Checked() -> BeepResult<Int32, String> { return self >= 0 ? .ok(self) : .err(\"overflow\") }; func checkedAdd(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.addingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(v) }; func checkedSub(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.subtractingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(v) }; func checkedMul(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.multipliedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedDiv(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.dividedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedMod(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.remainderReportingOverflow(dividingBy: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedRem(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.remainderReportingOverflow(dividingBy: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedNeg() -> BeepResult<Int32, ArithErr> { let (v, ov) = (0 as Int32).subtractingReportingOverflow(self); return ov ? .err(.Overflow) : .ok(v) } }");
			if (!includeArithErr) {
				lines.push("public enum ArithErr: Error, Equatable { case Overflow; case DivByZero }");
			}
			lines.push("public typealias Int32Array = [Int32]");
			lines.push("public typealias Float32Array = [Float]");
			lines.push("public typealias std__typed__Int32Array = [Int32]");
			lines.push("public typealias std__typed__Float32Array = [Float]");
			lines.push("public extension Array { var length: Int32 { return Int32(self.count) }; static func of(_ items: Element...) -> [Element] { return items } }");
			lines.push("public extension Float { func toF64() -> Double { return Double(self) }; func toF32() -> Float { return self } }");
			lines.push("public extension Double { func toF64() -> Double { return self }; func toF32() -> Float { return Float(self) } }");
			lines.push("public typealias ReadOnlySlice<T> = [T]");
			lines.push("public typealias Iso<T> = T");
			lines.push("public typealias extern__Buffer = Buffer");
			lines.push("public extension Buffer { var length: Int32 { return Int32(self.data.count) } }");
			lines.push("public struct BeepInstant { public let ns: Int64; public init(ns: Int64 = 0) { self.ns = ns } }");
			lines.push("public struct BeepDuration { public let ns: Int64; public init(ns: Int64 = 0) { self.ns = ns } }");
			lines.push("public typealias extern__Instant = BeepInstant");
			lines.push("public typealias extern__Duration = BeepDuration");
			lines.push("public typealias std__sys__Instant = BeepInstant");
			lines.push("public typealias std__sys__Duration = BeepDuration");
			lines.push("public struct CompiledModule { public let raw: [UInt8]; public init(_ raw: [UInt8] = []) { self.raw = raw } }");
			lines.push("public typealias beep__vm__CompiledModule = CompiledModule");
			lines.push("public typealias beep__vm__VmFuel = VmFuel");
			lines.push("public typealias beep__vm__VmError = VmError");
			lines.push("public typealias std__sys__Clock = Clock");
			lines.push("public typealias std__sys__Path = Path");
			lines.push("public typealias std__sys__FsError = FsError");
			lines.push("public typealias extern__VmFuel = VmFuel");
			lines.push("public typealias extern__VmError = VmError");
			lines.push("public typealias extern__Clock = Clock");
			lines.push("public typealias extern__Path = Path");
			if (includeFs) {
				lines.push("public struct Fs { public init() {}; public func read(_ path: Path) -> BeepResult<[UInt8], FsError> { do { let data = try Data(contentsOf: URL(fileURLWithPath: path.raw)); return .ok([UInt8](data)) } catch { return .err(.notFound(operation: [], path: Array(path.raw.utf16), nativeDetail: Array(String(describing: error).utf16))) } } }");
				lines.push("public typealias extern__Fs = Fs");
				lines.push("public typealias std__sys__Fs = Fs");
			} else if (hasFsType) {
				lines.push("extension Fs { func read(_ path: Path) -> BeepResult<[UInt8], FsError> { do { let data = try Data(contentsOf: URL(fileURLWithPath: path.raw)); return .ok([UInt8](data)) } catch { return .err(.notFound(operation: [], path: Array(path.raw.utf16), nativeDetail: Array(String(describing: error).utf16))) } } }");
				lines.push("internal typealias extern__Fs = Fs");
				lines.push("internal typealias std__sys__Fs = Fs");
			}
			lines.push("public typealias Bytes = [UInt8]");
			lines.push("public typealias std__Bytes = [UInt8]");
			lines.push("public typealias std__BytesView = [UInt8]");
			lines.push("public typealias std__bytes__Bytes = [UInt8]");
			lines.push("public typealias std__bytes__BytesView = [UInt8]");
			lines.push("@inline(__always) public func boringArraySet<T>(_ arr: inout [T], _ idx: Int, _ val: T) { if idx == arr.count { arr.append(val) } else { arr[idx] = val } }");
			lines.push("@inline(__always) public func boringArraySet<T>(_ arr: inout [T?], _ idx: Int, _ val: T?) { if idx >= arr.count { arr.append(contentsOf: repeatElement(nil, count: idx - arr.count)); arr.append(val) } else { arr[idx] = val } }");
			lines.push("@inline(__always) public func boringArrayJoin(_ arr: [String], _ sep: String) -> String { return arr.joined(separator: sep) }");
			lines.push("@inline(__always) public func boringArrayJoin<T>(_ arr: [T], _ sep: String) -> String { return arr.map { String(describing: $0) }.joined(separator: sep) }");
			lines.push("@inline(__always) public func boringStrLen(_ s: String) -> Int32 { if let n = s.utf8.withContiguousStorageIfAvailable({ buf -> Int32 in let len = buf.count; var n: Int32 = 0; var i = 0; while i < len { let b = buf[i]; if b < 0x80 { n += 1; i += 1 } else if b < 0xE0 { n += 1; i += 2 } else if b < 0xF0 { n += 1; i += 3 } else { n += 2; i += 4 } }; return n }) { return n }; return Int32(s.utf16.count) }");
			lines.push("@inline(__always) public func boringSplit(_ s: String, _ sep: String) -> [String] { if sep.isEmpty { return s.utf16.map { String(decoding: [$0], as: UTF16.self) } }; var out: [String] = []; var start = s.startIndex; while let r = s.range(of: sep, range: start..<s.endIndex) { out.append(String(s[start..<r.lowerBound])); start = r.upperBound }; out.append(String(s[start..<s.endIndex])); return out }");
			lines.push("@inline(__always) public func boringSubstring(_ s: String, _ startIndex: Int32, _ endIndex: Int32? = nil) -> String { let units = Array(s.utf16); let len = units.count; var a = max(0, min(len, Int(startIndex))); var b = endIndex.map { max(0, min(len, Int($0))) } ?? len; if a > b { let tmp = a; a = b; b = tmp }; if b <= a { return \"\" }; return String(decoding: units[a..<b], as: UTF16.self) }");
			lines.push("public extension Dictionary { mutating func set(_ key: Key, _ value: Value) { self[key] = value }; mutating func remove(_ key: Key) { self.removeValue(forKey: key) }; func get(_ key: Key) -> Value? { return self[key] } }");
			if (includeStringError) {
				lines.push("public typealias Map<K: Hashable, V> = Dictionary<K, V>");
				lines.push("public extension Dictionary { @inline(__always) static func new() -> [Key: Value] { return [:] }; @inline(__always) func insert(_ key: Key, _ value: Value) -> [Key: Value] { var next = self; next[key] = value; return next }; @inline(__always) var length: Int32 { return Int32(self.count) } }");
				lines.push("public extension Set { @inline(__always) static func new() -> Set<Element> { return Set<Element>() }; @inline(__always) func insert(_ member: Element) -> Set<Element> { return self.union([member]) }; @inline(__always) var length: Int32 { return Int32(self.count) } }");
			}
			if (program == null || !hasModule(program, "haxe.crypto.Sha256")) {
				for (shl in buildSha256EnumSwift(false)) {
					lines.push(shl);
				}
			}
			lines.push("public enum BeepCrypto {");
			lines.push("  private static func sha256First16Parts(_ parts: [[UInt8]]) -> [UInt8] {");
			lines.push("    var data: [UInt8] = []; for p in parts { data.append(contentsOf: p) }");
			lines.push("    return Array(Sha256.make(data).prefix(16))");
			lines.push("  }");
			lines.push("  public static func sha256First16(_ a: [UInt8]) -> [UInt8] { return sha256First16Parts([a]) }");
			lines.push("  public static func sha256First16(_ a: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a)]) }");
			lines.push("  public static func sha256First16Pair(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { return sha256First16Parts([a, b]) }");
			lines.push("  public static func sha256First16Pair(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a), Array(b)]) }");
			lines.push("  public static func sha256First16Triple(_ a: [UInt8], _ b: [UInt8], _ c: [UInt8]) -> [UInt8] { return sha256First16Parts([a, b, c]) }");
			lines.push("  public static func sha256First16Triple(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>, _ c: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a), Array(b), Array(c)]) }");
			lines.push("}");
			lines.push("public struct VmError: Error, Equatable { public let message: String; public init(_ message: String = \"\") { self.message = message } }");
			lines.push("@inline(__always) public func boringRange(_ start: Int32, _ end: Int32) -> Range<Int32> { return start < end ? start..<end : 0..<0 }");
			lines.push("@inline(__always) public func boringRange(_ start: Int64, _ end: Int64) -> Range<Int64> { return start < end ? start..<end : 0..<0 }");
			lines.push("public func boringFormatFloat(_ value: Double) -> String { if value.isNaN { return \"NaN\" }; if value.isInfinite { return value < 0 ? \"-Infinity\" : \"Infinity\" }; if value == 0.0 { return \"0\" }; let raw = String(value); return raw.hasSuffix(\".0\") ? String(raw.dropLast(2)) : raw }");
			lines.push("public func boringToString(_ value: Double) -> String { return boringFormatFloat(value) }");
			lines.push("public func boringToString(_ value: Float) -> String { return boringFormatFloat(Double(value)) }");
			lines.push("public func boringToString(_ value: Double?) -> String { guard let v = value else { return \"null\" }; return boringFormatFloat(v) }");
			lines.push("public func boringToString(_ value: Float?) -> String { guard let v = value else { return \"null\" }; return boringFormatFloat(Double(v)) }");
			lines.push("public func boringToString(_ value: String) -> String { return value }");
			lines.push("public func boringToString(_ value: String?) -> String { return value ?? \"null\" }");
			lines.push("public func boringToString(_ value: Bool) -> String { return value ? \"true\" : \"false\" }");
			lines.push("public func boringToString<T>(_ value: [T]) -> String { return \"[\" + value.map { boringToString($0) }.joined(separator: \", \") + \"]\" }");
			lines.push("public func boringToString<K, V>(_ value: [K: V]) -> String { return \"{}\" }");
			lines.push("public func boringToString<K, V>(_ value: [K: V]?) -> String { return value == nil ? \"null\" : \"{}\" }");
			lines.push("public func boringToString<T>(_ value: T?) -> String { guard let v = value else { return \"null\" }; return boringToString(v) }");
			lines.push("public func boringToString<T>(_ value: T) -> String { if let d = value as? Double { return boringFormatFloat(d) }; if let f = value as? Float { return boringFormatFloat(Double(f)) }; if let b = value as? Bool { return b ? \"true\" : \"false\" }; if let s = value as? String { return s }; return String(describing: value) }");
			lines.push("public extension String { func toLowerCase() -> String { return self.lowercased() }; func toLowerAscii() -> String { return self.lowercased() } }");
			if (includeOption) {
				lines.push("public extension String { func utf8ByteLength() -> Int32 { return Int32(self.utf8.count) }; func utf16ToCodePointOffset(_ at: Utf16Offset) -> Int32 { let target = max(0, min(self.utf16.count, Int(at.value))); let idx = self.utf16.index(self.utf16.startIndex, offsetBy: target); return Int32(self.unicodeScalars.distance(from: self.unicodeScalars.startIndex, to: idx.samePosition(in: self.unicodeScalars) ?? self.unicodeScalars.endIndex)) }; func codePointAt(_ cpOffset: Int32) -> Option<CodePoint> { let i = Int(cpOffset); if i < 0 || i >= self.unicodeScalars.count { return .None }; let idx = self.unicodeScalars.index(self.unicodeScalars.startIndex, offsetBy: i); return .Some(CodePoint(self.unicodeScalars[idx].value)) } }");
				lines.push("public extension Array { func find(_ pred: (Element) -> Bool) -> Option<Element> { for x in self { if pred(x) { return .Some(x) } }; return .None } }");
			} else {
				lines.push("public extension String { func utf8ByteLength() -> Int32 { return Int32(self.utf8.count) }; func utf16ToCodePointOffset(_ at: Utf16Offset) -> Int32 { let target = max(0, min(self.utf16.count, Int(at.value))); let idx = self.utf16.index(self.utf16.startIndex, offsetBy: target); return Int32(self.unicodeScalars.distance(from: self.unicodeScalars.startIndex, to: idx.samePosition(in: self.unicodeScalars) ?? self.unicodeScalars.endIndex)) }; func codePointAt(_ cpOffset: Int32) -> CodePoint? { let i = Int(cpOffset); if i < 0 || i >= self.unicodeScalars.count { return nil }; let idx = self.unicodeScalars.index(self.unicodeScalars.startIndex, offsetBy: i); return CodePoint(self.unicodeScalars[idx].value) } }");
			}
			lines.push("public struct CodePoint: Equatable, Hashable { public let value: UInt32; public init(_ value: UInt32) { self.value = value }; public static func tryFrom(_ raw: Int32) -> CodePoint? { return raw >= 0 && raw <= 0x10FFFF ? CodePoint(UInt32(raw)) : nil }; public static func tryFrom(_ raw: UInt32) -> CodePoint? { return raw <= 0x10FFFF ? CodePoint(raw) : nil } }");
			lines.push("public struct Utf16Offset: Equatable, Hashable { public let value: Int32; public init(_ value: Int32) { self.value = value } }");
			lines.push("public typealias Enum = Any");
			for (erl in buildEnumRecordRuntimeSwift(includeOption, true)) lines.push(erl);
			if (!includeJsonError) {
				lines.push("public enum JsonError { case Invalid(String); case InvalidJson(String); case TypeMismatch(String); case DepthExceeded; public func message() -> String { switch self { case .Invalid(let m), .InvalidJson(let m), .TypeMismatch(let m): return m; case .DepthExceeded: return \"depth exceeded\" } } }");
			} else {
				lines.push("public extension JsonError { func message() -> String { switch self { case .Invalid(let m), .InvalidJson(let m), .TypeMismatch(let m): return m; case .DepthExceeded: return \"depth exceeded\" } } }");
			}
			lines.push(buildParseJsonStrictExtSwift(".InvalidJson"));
			lines.push("public protocol Record {}");
			lines.push("public typealias Union = Any");
			lines.push(buildHtmlStructSwift());
			lines.push("public final class BeepWeakRef<T: AnyObject> { public weak var value: T?; public init(_ value: T?) { self.value = value } }");
			lines.push("@inline(__always) public func boringWeakCapture<T: AnyObject>(_ target: T, _ body: @escaping (T) -> Void) -> () -> Void { return { [weak target] in guard let obj = target else { return }; body(obj) } }");
			lines.push("@inline(__always) public func boringWeakCapture<T: AnyObject, A>(_ target: T, _ body: @escaping (T, A) -> Void) -> (A) -> Void { return { [weak target] arg in guard let obj = target else { return }; body(obj, arg) } }");
			lines.push("@inline(__always) public func boringUnownedCapture<T: AnyObject>(_ target: T, _ body: @escaping (T) -> Void) -> () -> Void { return { [unowned target] in body(target) } }");
			lines.push("public enum IntOps { public static func from(_ v: Int32) -> Int32 { return v }; public static func from(_ v: UInt8) -> Int32 { return Int32(v) }; public static func from(_ v: UInt16) -> Int32 { return Int32(v) }; public static func from(_ v: Int8) -> Int32 { return Int32(v) }; public static func from(_ v: Int16) -> Int32 { return Int32(v) }; public static func tryFrom(_ v: Int32) -> Int32? { return v >= 0 ? v : nil }; public static func parse(_ s: String) -> Int32? { return Int32(s) } }");
			lines.push("public enum Int64Ops { public static func from(_ v: Int32) -> Int64 { return Int64(v) }; public static func from(_ v: UInt32) -> Int64 { return Int64(v) }; public static func from(_ v: UInt8) -> Int64 { return Int64(v) }; public static func from(_ v: Int64) -> Int64 { return v }; public static func tryFrom(_ v: Int32) -> Int64? { return v >= 0 ? Int64(v) : nil }; public static func parse(_ s: String) -> Int64? { return Int64(s) } }");
			lines.push("public struct VmFuel { public let limit: Int64; public init(_ limit: Int64 = 0) { self.limit = limit } }");
			lines.push("public typealias beep__vm__BeepVm = BeepVm");
			lines.push("public typealias extern__BeepVm = BeepVm");
			lines.push(buildBeepVmStructSwift(includeVmPlugin, false));
			if (includeVmPlugin) {
				var swAdapters = brbr.BeepSessionAdapters.collectAdapters(program);
				for (al in brbr.BeepSessionAdapters.emitSwiftAdapterClasses(swAdapters)) lines.push(al);
				for (fl in brbr.BeepSessionAdapters.emitSwiftFactoryMethods(swAdapters)) lines.push(fl);
			}
			lines.push("public struct Clock { public init() {}; public func monotonic() -> BeepInstant { return BeepInstant(ns: Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)) }; public func now() -> BeepInstant { return BeepInstant(ns: Int64(Date().timeIntervalSince1970 * 1_000_000_000.0)) } }");
			lines.push("public struct Path: CustomStringConvertible { public let raw: String; public init(_ raw: String = \"\") { self.raw = raw }; public var description: String { return raw }; public func toString() -> String { return raw } }");
			lines.push("public extension Int64 { func toI32Checked() -> BeepResult<Int32, String> { return self >= 0 && self <= Int64(Int32.max) ? .ok(Int32(self)) : .err(\"overflow\") }; func checkedAdd(_ other: Int64) -> BeepResult<Int64, ArithErr> { let (r, ov) = self.addingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(r) }; func checkedMul(_ other: Int64) -> BeepResult<Int64, ArithErr> { let (r, ov) = self.multipliedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(r) } }");
			lines.push("public extension Int { func checkedAdd(_ other: Int64) -> BeepResult<Int64, ArithErr> { return Int64(self).checkedAdd(other) }; func checkedMul(_ other: Int64) -> BeepResult<Int64, ArithErr> { return Int64(self).checkedMul(other) } }");
			lines.push("public extension UInt32 { func toI32Checked() -> BeepResult<Int32, String> { return self <= UInt32(Int32.max) ? .ok(Int32(self)) : .err(\"overflow\") } }");
			lines.push("public extension Optional { func okOr<E>(_ err: E) -> BeepResult<Wrapped, E> { switch self { case .some(let v): return .ok(v); case .none: return .err(err) } } }");
			if (includeOption) {
				lines.push("public extension Option { func okOr<E>(_ err: E) -> BeepResult<T, E> { switch self { case .Some(let v): return .ok(v); case .None: return .err(err) } } }");
			}
			lines.push("public extension BeepResult { func mapErr<F>(_ f: (E) -> F) -> BeepResult<T, F> { switch self { case .ok(let v): return .ok(v); case .err(let e): return .err(f(e)) } } }");
			lines.push("public func boringEnumIndex<T, E>(_ r: BeepResult<T, E>) -> Int32 { switch r { case .ok: return 0; case .err: return 1 } }");
			lines.push("@inline(__always) public func boringEnumParam_Result_Ok_0<T, E>(_ r: BeepResult<T, E>) -> T { switch r { case .ok(let v): return v; case .err: fatalError(\"enum param mismatch\") } }");
			lines.push("@inline(__always) public func boringEnumParam_Result_Err_0<T, E>(_ r: BeepResult<T, E>) -> E { switch r { case .err(let e): return e; case .ok: fatalError(\"enum param mismatch\") } }");
		} else {
			// Runtime.swift already declares Int32/Double overloads; supply Float and Int64 sub overloads for Beep.
			lines.push("@_disfavoredOverload @inline(__always) public func boringAdd(_ a: Float, _ b: Float) -> Float { return a + b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Int64, _ b: Int64) -> Int64 { return a &- b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Float, _ b: Float) -> Float { return a - b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Float, _ b: Float) -> Float { return a * b }");
			var emittedEnumRecord = false;
			if (programHasBeepModules(program)) {
				for (erl in buildEnumRecordRuntimeSwift(includeOption, includeVmPlugin)) lines.push(erl);
				emittedEnumRecord = true;
			}
			if (includeVmPlugin) {
				lines.push("public typealias BytesView = ArraySlice<UInt8>");
				lines.push("public extension ArraySlice where Element == UInt8 { var length: Int32 { return Int32(self.count) } }");
				if (includeReadError) {
					lines.push(buildByteReaderSwift());
					lines.push("public extension Array where Element == UInt8 { func sliceView(_ start: Int32, _ len: Int32) -> BytesView { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return self[s..<e] }; func sliceCopy(_ start: Int32, _ len: Int32) -> [UInt8] { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return Array(self[s..<e]) }; func u32leAt(_ at: Int32) -> BeepResult<UInt32, ReadError> { let i = Int(at); if i < 0 || i + 4 > self.count { return .err(.Truncated(at, 4)) }; let u = UInt32(self[i]) | (UInt32(self[i + 1]) << 8) | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24); return .ok(u) } }");
				} else {
					lines.push("public extension Array where Element == UInt8 { func sliceView(_ start: Int32, _ len: Int32) -> BytesView { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return self[s..<e] }; func sliceCopy(_ start: Int32, _ len: Int32) -> [UInt8] { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return Array(self[s..<e]) } }");
				}
				lines.push("public extension Int32 { func toI32Checked() -> BeepResult<Int32, String> { return self >= 0 ? .ok(self) : .err(\"overflow\") }; func checkedAdd(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.addingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(v) }; func checkedSub(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.subtractingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(v) }; func checkedMul(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.multipliedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedDiv(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.dividedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedMod(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.remainderReportingOverflow(dividingBy: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedRem(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.remainderReportingOverflow(dividingBy: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedNeg() -> BeepResult<Int32, ArithErr> { let (v, ov) = (0 as Int32).subtractingReportingOverflow(self); return ov ? .err(.Overflow) : .ok(v) } }");
				if (!includeArithErr) {
					lines.push("public enum ArithErr: Error, Equatable { case Overflow; case DivByZero }");
				}
				lines.push("public extension Int64 { func toI32Checked() -> BeepResult<Int32, String> { return self >= 0 && self <= Int64(Int32.max) ? .ok(Int32(self)) : .err(\"overflow\") }; func checkedAdd(_ other: Int64) -> BeepResult<Int64, ArithErr> { let (r, ov) = self.addingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(r) }; func checkedMul(_ other: Int64) -> BeepResult<Int64, ArithErr> { let (r, ov) = self.multipliedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(r) } }");
				lines.push("public extension Int { func checkedAdd(_ other: Int64) -> BeepResult<Int64, ArithErr> { return Int64(self).checkedAdd(other) }; func checkedMul(_ other: Int64) -> BeepResult<Int64, ArithErr> { return Int64(self).checkedMul(other) } }");
				lines.push("public extension UInt32 { func toI32Checked() -> BeepResult<Int32, String> { return self <= UInt32(Int32.max) ? .ok(Int32(self)) : .err(\"overflow\") } }");
				lines.push("public extension Optional { func okOr<E>(_ err: E) -> BeepResult<Wrapped, E> { switch self { case .some(let v): return .ok(v); case .none: return .err(err) } } }");
				if (includeOption) {
					lines.push("public extension Option { func okOr<E>(_ err: E) -> BeepResult<T, E> { switch self { case .Some(let v): return .ok(v); case .None: return .err(err) } } }");
				}
				lines.push("public extension BeepResult { func mapErr<F>(_ f: (E) -> F) -> BeepResult<T, F> { switch self { case .ok(let v): return .ok(v); case .err(let e): return .err(f(e)) } } }");
				lines.push("public enum IntOps { public static func from(_ v: Int32) -> Int32 { return v }; public static func from(_ v: UInt8) -> Int32 { return Int32(v) }; public static func from(_ v: UInt16) -> Int32 { return Int32(v) }; public static func from(_ v: Int8) -> Int32 { return Int32(v) }; public static func from(_ v: Int16) -> Int32 { return Int32(v) }; public static func tryFrom(_ v: Int32) -> Int32? { return v >= 0 ? v : nil }; public static func parse(_ s: String) -> Int32? { return Int32(s) } }");
				lines.push("public enum Int64Ops { public static func from(_ v: Int32) -> Int64 { return Int64(v) }; public static func from(_ v: Int64) -> Int64 { return v }; public static func from(_ v: UInt8) -> Int64 { return Int64(v) }; public static func from(_ v: Int8) -> Int64 { return Int64(UInt8(bitPattern: v)) }; public static func from(_ v: Int16) -> Int64 { return Int64(UInt16(bitPattern: v)) }; public static func from(_ v: UInt32) -> Int64 { return Int64(v) }; public static func tryFrom(_ v: Int32) -> Int64? { return v >= 0 ? Int64(v) : nil }; public static func parse(_ s: String) -> Int64? { return Int64(s) } }");
				if (includeJsonError) {
					lines.push("public extension JsonError { func message() -> String { switch self { case .Invalid(let m), .InvalidJson(let m), .TypeMismatch(let m): return m; case .DepthExceeded: return \"depth exceeded\" } } }");
				} else {
					lines.push("public enum JsonError { case Invalid(String); case InvalidJson(String); case TypeMismatch(String); case DepthExceeded; public func message() -> String { switch self { case .Invalid(let m), .InvalidJson(let m), .TypeMismatch(let m): return m; case .DepthExceeded: return \"depth exceeded\" } } }");
				}
				if (!emittedEnumRecord) {
					for (erl in buildEnumRecordRuntimeSwift(includeOption, true)) lines.push(erl);
				}
				lines.push(buildParseJsonStrictExtSwift(".InvalidJson"));
				lines.push("public enum BeepCrypto {");
				lines.push("  private static func sha256First16Parts(_ parts: [[UInt8]]) -> [UInt8] {");
				lines.push("    var data: [UInt8] = []; for p in parts { data.append(contentsOf: p) }");
				lines.push("    return Array(Sha256.make(data).prefix(16))");
				lines.push("  }");
				lines.push("  public static func sha256First16(_ a: [UInt8]) -> [UInt8] { return sha256First16Parts([a]) }");
				lines.push("  public static func sha256First16(_ a: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a)]) }");
				lines.push("  public static func sha256First16Pair(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { return sha256First16Parts([a, b]) }");
				lines.push("  public static func sha256First16Pair(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a), Array(b)]) }");
				lines.push("  public static func sha256First16Triple(_ a: [UInt8], _ b: [UInt8], _ c: [UInt8]) -> [UInt8] { return sha256First16Parts([a, b, c]) }");
				lines.push("  public static func sha256First16Triple(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>, _ c: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a), Array(b), Array(c)]) }");
				lines.push("}");
				lines.push("public struct BeepInstant { public let ns: Int64; public init(ns: Int64 = 0) { self.ns = ns } }");
				lines.push("public struct BeepDuration { public let ns: Int64; public init(ns: Int64 = 0) { self.ns = ns } }");
				lines.push("public typealias extern__Instant = BeepInstant");
				lines.push("public typealias extern__Duration = BeepDuration");
				lines.push("public typealias std__sys__Instant = BeepInstant");
				lines.push("public typealias std__sys__Duration = BeepDuration");
				lines.push("public typealias std__Bytes = [UInt8]");
				lines.push("public typealias std__BytesView = [UInt8]");
				lines.push("public typealias std__bytes__Bytes = [UInt8]");
				lines.push("public struct VmError: Error, Equatable { public let message: String; public init(_ message: String = \"\") { self.message = message } }");
				lines.push("public struct CompiledModule { public let raw: [UInt8]; public init(_ raw: [UInt8] = []) { self.raw = raw } }");
				lines.push("public struct VmFuel { public let limit: Int64; public init(_ limit: Int64 = 0) { self.limit = limit } }");
				lines.push("public typealias beep__vm__CompiledModule = CompiledModule");
				lines.push("public typealias beep__vm__VmFuel = VmFuel");
				lines.push("public typealias beep__vm__VmError = VmError");
				lines.push("public typealias extern__VmFuel = VmFuel");
				lines.push("public typealias extern__VmError = VmError");
				lines.push("public typealias beep__vm__BeepVm = BeepVm");
				lines.push("public typealias extern__BeepVm = BeepVm");
				lines.push("public struct Clock { public init() {}; public func monotonic() -> BeepInstant { return BeepInstant(ns: Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)) }; public func now() -> BeepInstant { return BeepInstant(ns: Int64(Date().timeIntervalSince1970 * 1_000_000_000.0)) } }");
				lines.push("public struct Path: CustomStringConvertible { public let raw: String; public init(_ raw: String = \"\") { self.raw = raw }; public var description: String { return raw }; public func toString() -> String { return raw } }");
				lines.push("public typealias std__sys__Clock = Clock");
				lines.push("public typealias std__sys__Path = Path");
				lines.push("public typealias std__sys__FsError = FsError");
				lines.push("public typealias extern__Clock = Clock");
				lines.push("public typealias extern__Path = Path");
				lines.push("public struct BeepFs { public init() {}; public func read(_ path: Path) -> BeepResult<[UInt8], FsError> { do { let data = try Data(contentsOf: URL(fileURLWithPath: path.raw)); return .ok([UInt8](data)) } catch { return .err(.NotFound(\"\", path.raw, String(describing: error))) } } }");
				lines.push("public typealias extern__Fs = BeepFs");
				lines.push("public typealias std__sys__Fs = BeepFs");
				if (collectResultErrorTypes(program).indexOf("FsError") < 0) {
					lines.push("extension FsError: Error {}");
				}
				lines.push("public extension String { func toLowerCase() -> String { return self.lowercased() }; func toLowerAscii() -> String { return self.lowercased() } }");
				lines.push("public func boringEnumIndex<T, E>(_ r: BeepResult<T, E>) -> Int32 { switch r { case .ok: return 0; case .err: return 1 } }");
				lines.push("@inline(__always) public func boringEnumParam_Result_Ok_0<T, E>(_ r: BeepResult<T, E>) -> T { switch r { case .ok(let v): return v; case .err: fatalError(\"enum param mismatch\") } }");
				lines.push("@inline(__always) public func boringEnumParam_Result_Err_0<T, E>(_ r: BeepResult<T, E>) -> E { switch r { case .err(let e): return e; case .ok: fatalError(\"enum param mismatch\") } }");
				lines.push(buildBeepVmStructSwift(includeVmPlugin, true));
				var swAdapters2 = brbr.BeepSessionAdapters.collectAdapters(program);
				for (al in brbr.BeepSessionAdapters.emitSwiftAdapterClasses(swAdapters2)) lines.push(al);
				for (fl in brbr.BeepSessionAdapters.emitSwiftFactoryMethods(swAdapters2)) lines.push(fl);
			}
		}
		lines.push("");
		return lines.join("\n");
	}

	static function fnArgsInoutMask(args:Array<bir.IrAst.IrVar>):Int {
		var mask = 0;
		var i = 0;
		while (i < args.length && i < 31) {
			if (args[i].isInout || args[i].ownership == bir.IrTypes.OwnershipKind.OKInout) {
				mask = mask | (1 << i);
			}
			i = i + 1;
		}
		return mask;
	}

	static function fnTypeInoutMask(ty:Null<IrType>):Int {
		if (ty == null) return 0;
		return switch (ty) {
			case TFn(args, _):
				var mask = 0;
				var i = 0;
				while (i < args.length && i < 31) {
					var a = args[i];
					var isInoutArg = (a.isInout == true)
						|| (a.ownership == bir.IrTypes.OwnershipKind.OKInout);
					if (isInoutArg) {
						mask = mask | (1 << i);
					}
					i = i + 1;
				}
				mask;
			case TNull(inner):
				fnTypeInoutMask(inner);
			case _: 0;
		};
	}

	static function typeClassFullName(ty:Null<IrType>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TClass(fullName, _) | TInterface(fullName, _): fullName;
			case TNull(inner) | TTypeRef(inner) | TTypedef(_, _, _, inner): typeClassFullName(inner);
			case _: null;
		};
	}

	static function collectCalleeInoutMasks(view:IrView):Map<String, Int> {
		var masks = new Map<String, Int>();
		if (view == null || view.program == null) return masks;
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						var isTop = cls.classKind == CKTopLevel;
						for (sf in cls.statics) {
							switch (sf.kind) {
								case IFKMethod(fn):
									var m = fnArgsInoutMask(fn.args);
									if (m != 0) {
										masks.set(cls.fullName + "." + sf.name, m);
										masks.set(cls.name + "." + sf.name, m);
										if (isTop) {
											masks.set(sf.name, m);
										}
									}
								case _:
							}
						}
						for (f in cls.fields) {
							switch (f.kind) {
								case IFKMethod(fn):
									var m = fnArgsInoutMask(fn.args);
									if (m != 0) {
										masks.set(cls.fullName + "#" + f.name, m);
										masks.set(cls.name + "#" + f.name, m);
									}
								case _:
							}
						}
					case IDInterface(iface):
						for (f in iface.fields) {
							switch (f.kind) {
								case IFKMethod(fn):
									var m = fnArgsInoutMask(fn.args);
									if (m != 0) {
										masks.set(iface.fullName + "#" + f.name, m);
										masks.set(iface.name + "#" + f.name, m);
									}
								case _:
							}
						}
					case _:
				}
			}
		}
		return masks;
	}

	static function lookupInoutMaskInHierarchy(
		view:IrView,
		masks:Map<String, Int>,
		ownerFullName:String,
		methodName:String,
		isStatic:Bool
	):Int {
		if (isStatic) {
			var sm = masks.get(ownerFullName + "." + methodName);
			return sm != null ? sm : 0;
		}
		var cur:Null<String> = ownerFullName;
		var depth = 0;
		while (cur != null && depth < 16) {
			var m = masks.get(cur + "#" + methodName);
			if (m != null && m != 0) {
				return m;
			}
			var cls = view != null ? view.getClass(cur) : null;
			if (cls == null) {
				break;
			}
			var nextCur:Null<String> = null;
			if (cls.superClass != null) {
				nextCur = typeClassFullName(cls.superClass);
			}
			if (nextCur == null && cls.interfaces != null) {
				for (ifaceTy in cls.interfaces) {
					var iName = typeClassFullName(ifaceTy);
					if (iName != null) {
						var im = masks.get(iName + "#" + methodName);
						if (im != null && im != 0) {
							return im;
						}
					}
				}
			}
			cur = nextCur;
			depth = depth + 1;
		}
		return 0;
	}

	static function collectLocalInoutAndVarTypes(
		view:IrView,
		closureMasks:Map<Int, Int>,
		varTypes:Map<Int, IrType>
	):Void {
		if (view == null || view.program == null) return;
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.ctor != null) {
							switch (cls.ctor.kind) {
								case IFKMethod(fn): walkFuncInoutLocals(fn, closureMasks, varTypes);
								case _:
							}
						}
						for (f in cls.fields) {
							switch (f.kind) {
								case IFKMethod(fn): walkFuncInoutLocals(fn, closureMasks, varTypes);
								case _:
							}
						}
						for (sf in cls.statics) {
							switch (sf.kind) {
								case IFKMethod(fn): walkFuncInoutLocals(fn, closureMasks, varTypes);
								case _:
							}
						}
					case _:
				}
			}
		}
	}

	static function walkFuncInoutLocals(
		fn:bir.IrAst.IrFunc,
		closureMasks:Map<Int, Int>,
		varTypes:Map<Int, IrType>
	):Void {
		if (fn == null) return;
		for (a in fn.args) {
			if (a.ty != null) {
				varTypes.set(a.id, a.ty);
				var fm = fnTypeInoutMask(a.ty);
				if (fm != 0) {
					closureMasks.set(a.id, fm);
				}
			}
		}
		if (fn.body != null) {
			walkExprInoutLocals(fn.body, closureMasks, varTypes);
		}
	}

	static function walkExprInoutLocals(
		e:Null<IrExpr>,
		closureMasks:Map<Int, Int>,
		varTypes:Map<Int, IrType>
	):Void {
		if (e == null) return;
		switch (e.kind) {
			case EVar(v, init):
				if (v.ty != null) {
					varTypes.set(v.id, v.ty);
					var fm = fnTypeInoutMask(v.ty);
					if (fm != 0) {
						closureMasks.set(v.id, fm);
					}
				}
				if (init != null) {
					switch (init.kind) {
						case EFunction(fn):
							var im = fnArgsInoutMask(fn.args);
							if (im != 0) {
								closureMasks.set(v.id, im);
							}
						case _:
					}
					walkExprInoutLocals(init, closureMasks, varTypes);
				}
			case EBlock(stmts):
				for (s in stmts) walkExprInoutLocals(s, closureMasks, varTypes);
			case EIf(cond, thenE, elseE):
				walkExprInoutLocals(cond, closureMasks, varTypes);
				walkExprInoutLocals(thenE, closureMasks, varTypes);
				walkExprInoutLocals(elseE, closureMasks, varTypes);
			case EWhile(cond, body, _):
				walkExprInoutLocals(cond, closureMasks, varTypes);
				walkExprInoutLocals(body, closureMasks, varTypes);
			case ERangeFor(v, startE, endE, body):
				if (v.ty != null) varTypes.set(v.id, v.ty);
				walkExprInoutLocals(startE, closureMasks, varTypes);
				walkExprInoutLocals(endE, closureMasks, varTypes);
				walkExprInoutLocals(body, closureMasks, varTypes);
			case ECall(callee, args):
				walkExprInoutLocals(callee, closureMasks, varTypes);
				for (a in args) walkExprInoutLocals(a, closureMasks, varTypes);
			case EBinOp(_, l, r):
				walkExprInoutLocals(l, closureMasks, varTypes);
				walkExprInoutLocals(r, closureMasks, varTypes);
			case EUnOp(_, _, inner) | ECast(inner, _, _) | EMeta(_, inner) | EThrow(inner) | EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				walkExprInoutLocals(inner, closureMasks, varTypes);
			case EReturn(inner):
				walkExprInoutLocals(inner, closureMasks, varTypes);
			case EField(t, _, _):
				walkExprInoutLocals(t, closureMasks, varTypes);
			case EArray(t, idx):
				walkExprInoutLocals(t, closureMasks, varTypes);
				walkExprInoutLocals(idx, closureMasks, varTypes);
			case EArrayDecl(elems):
				for (el in elems) walkExprInoutLocals(el, closureMasks, varTypes);
			case ENew(_, _, args):
				for (a in args) walkExprInoutLocals(a, closureMasks, varTypes);
			case EObjectDecl(_, fields):
				for (f in fields) walkExprInoutLocals(f.expr, closureMasks, varTypes);
			case ESwitch(subj, cases, defBody, _):
				walkExprInoutLocals(subj, closureMasks, varTypes);
				for (c in cases) {
					for (val in c.values) walkExprInoutLocals(val, closureMasks, varTypes);
					walkExprInoutLocals(c.body, closureMasks, varTypes);
				}
				walkExprInoutLocals(defBody, closureMasks, varTypes);
			case ETry(body, catches):
				walkExprInoutLocals(body, closureMasks, varTypes);
				for (c in catches) walkExprInoutLocals(c.body, closureMasks, varTypes);
			case EFunction(fn):
				walkFuncInoutLocals(fn, closureMasks, varTypes);
			case _:
		}
	}

	public static function programHasEnum(prog:Null<IrProgram>, enumName:String):Bool {
		if (prog == null || prog.modules == null) return false;
		for (mod in prog.modules) {
			if (mod.decls == null) continue;
			for (d in mod.decls) {
				switch (d) {
					case IDEnum(en) if (en.name == enumName):
						return true;
					case _:
				}
			}
		}
		return false;
	}

	public static function hasDeclaredShortType(prog:IrProgram, shortName:String):Bool {
		var i = 0;
		while (i < prog.modules.length) {
			var mod = prog.modules[i];
			if (mod.name.indexOf("std.") != 0) {
				var di = 0;
				while (di < mod.decls.length) {
					var dName = switch (mod.decls[di]) {
						case IDClass(c):
							if ((c.metaFlags & DeclMetaFlags.EXTERN) != 0) "" else c.name;
						case IDInterface(iface): iface.name;
						case IDEnum(en): en.name;
						case IDTypedef(td): td.name;
						case IDAbstract(ab): ab.name;
					};
					if (dName == "") {
						di = di + 1;
						continue;
					}
					var dot = dName.lastIndexOf(".");
					var sn = dot >= 0 ? dName.substr(dot + 1) : dName;
					if (sn == shortName) {
						return true;
					}
					di = di + 1;
				}
			}
			i = i + 1;
		}
		return false;
	}

	public static function programUsesFsError(prog:IrProgram):Bool {
		if (hasModule(prog, "std.FsError")) {
			return true;
		}
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (StringTools.startsWith(mod.name, "std.")) {
				mi = mi + 1;
				continue;
			}
			if (mod.imports != null) {
				var ii = 0;
				while (ii < mod.imports.length) {
					var imp = mod.imports[ii];
					if (imp == "std.Fs" || imp == "std.FsError" || imp == "std.FsException") {
						return true;
					}
					ii = ii + 1;
				}
			}
			mi = mi + 1;
		}
		return false;
	}

	public static function hasModule(prog:IrProgram, moduleName:String):Bool {
		if (moduleName == "std.FsError") {
			var j = 0;
			while (j < prog.modules.length) {
				if (prog.modules[j].name == moduleName) return true;
				j = j + 1;
			}
			return false;
		}
		var i = 0;
		while (i < prog.modules.length) {
			if (prog.modules[i].name == moduleName) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
	static function buildByteReaderSwift():String {
		return "public final class ByteReader { public var data: [UInt8]; public var pos: Int = 0; public init(_ data: BytesView) { self.data = Array(data) }; public static func fromView(_ v: BytesView) -> ByteReader { return ByteReader(v) }; public static func fromBytes(_ b: [UInt8]) -> ByteReader { return ByteReader(b[...]) }; public func bytes(_ n: Int32) -> BeepResult<[UInt8], ReadError> { if n < 0 { return .err(.Truncated(Int32(pos), n)) }; let c = Int(n); if c > data.count - pos { return .err(.Truncated(Int32(pos), n)) }; let out = Array(data[pos..<(pos + c)]); pos += c; return .ok(out) }; public func u8() -> BeepResult<UInt8, ReadError> { if 1 > data.count - pos { return .err(.Truncated(Int32(pos), 1)) }; let v = data[pos]; pos += 1; return .ok(v) }; public func u16le() -> BeepResult<UInt16, ReadError> { if 2 > data.count - pos { return .err(.Truncated(Int32(pos), 2)) }; let v = UInt16(data[pos]) | (UInt16(data[pos + 1]) << 8); pos += 2; return .ok(v) }; public func u32le() -> BeepResult<UInt32, ReadError> { if 4 > data.count - pos { return .err(.Truncated(Int32(pos), 4)) }; let u = UInt32(data[pos]) | (UInt32(data[pos + 1]) << 8) | (UInt32(data[pos + 2]) << 16) | (UInt32(data[pos + 3]) << 24); pos += 4; return .ok(u) }; public func f32le() -> BeepResult<Double, ReadError> { switch u32le() { case .ok(let b): return .ok(Double(Float(bitPattern: b))); case .err(let e): return .err(e) } }; public func f64le() -> BeepResult<Double, ReadError> { if 8 > data.count - pos { return .err(.Truncated(Int32(pos), 8)) }; let lo = UInt64(data[pos]) | (UInt64(data[pos + 1]) << 8) | (UInt64(data[pos + 2]) << 16) | (UInt64(data[pos + 3]) << 24); let hi = UInt64(data[pos + 4]) | (UInt64(data[pos + 5]) << 8) | (UInt64(data[pos + 6]) << 16) | (UInt64(data[pos + 7]) << 24); pos += 8; return .ok(Double(bitPattern: lo | (hi << 32))) }; public func utf8(_ n: Int32) -> BeepResult<String, ReadError> { if n < 0 { return .err(.Truncated(Int32(pos), n)) }; let c = Int(n); if c > data.count - pos { return .err(.Truncated(Int32(pos), n)) }; let at = Int32(pos); guard let s = String(bytes: data[pos..<(pos + c)], encoding: .utf8) else { return .err(.BadUtf8(at)) }; pos += c; return .ok(s) } }";
	}

	static function buildHtmlStructSwift():String {
		return "public struct Html: CustomStringConvertible { public let raw: String; public let onChange: ((String) -> Void)?; public init(_ raw: String = \"\", onChange: ((String) -> Void)? = nil) { self.raw = raw; self.onChange = onChange }; public var description: String { return raw }; private static func escapeHtml(_ s: String) -> String { return s.replacingOccurrences(of: \"&\", with: \"&amp;\").replacingOccurrences(of: \"<\", with: \"&lt;\").replacingOccurrences(of: \">\", with: \"&gt;\").replacingOccurrences(of: \"\\\"\", with: \"&quot;\").replacingOccurrences(of: \"'\", with: \"&#39;\") }; public static func option(_ value: String, _ label: String) -> Html { return Html(\"<option value=\\\"\\(escapeHtml(value))\\\">\\(escapeHtml(label))</option>\") }; public static func select(_ value: String, _ options: [Html], _ onChange: ((String) -> Void)? = nil) -> Html { let inner = options.map { $0.raw }.joined(); return Html(\"<select value=\\\"\\(escapeHtml(value))\\\">\\(inner)</select>\", onChange: onChange) }; public static func select(_ value: String, _ placeholder: String, _ options: [Html], _ onChange: ((String) -> Void)? = nil) -> Html { let inner = options.map { $0.raw }.joined(); return Html(\"<select value=\\\"\\(escapeHtml(value))\\\" placeholder=\\\"\\(escapeHtml(placeholder))\\\">\\(inner)</select>\", onChange: onChange) }; public static func select_opt(_ value: String?, _ placeholder: String, _ options: [Html], _ onChange: ((String) -> Void)? = nil) -> Html { return select(value ?? \"\", placeholder, options, onChange) }; public static func select_opt(_ value: String?, _ options: [Html], _ onChange: ((String) -> Void)? = nil) -> Html { return select(value ?? \"\", options, onChange) } }";
	}

	static function buildBeepVmStructSwift(includeVmPlugin:Bool, optionalArgs:Bool):String {
		var loadSig = optionalArgs
			? "public func loadBbc(_ raw: [UInt8], _ meta: Any? = nil, _ pool: Any? = nil, _ body: Any? = nil) -> BeepResult<CompiledModule, VmError>"
			: "public func loadBbc(_ raw: [UInt8], _ meta: Any, _ pool: Any, _ body: Any) -> BeepResult<CompiledModule, VmError>";
		if (includeVmPlugin) {
			return "public struct BeepVm { public init() {}; " + loadSig + " { let cfg = VmPlugin.defaultConfig(true, 100000, 16); switch VmPlugin.loadFromBbc(raw, cfg) { case .success: return .ok(CompiledModule(raw)); case .failure(let e): return .err(VmError(\"\\(e.detailCode): \\(e.message)\")) } }; public func instantiateSession<S>(_ mod: CompiledModule, _ fuel: VmFuel) -> BeepResult<S, VmError> { if fuel.limit <= 0 || fuel.limit > Int64(Int32.max) { return .err(VmError(\"INVALID_LIMIT: fuel limit must be > 0\")) }; let cfg = VmPlugin.defaultConfig(true, Int32(fuel.limit), 16); switch VmPlugin.loadFromBbc(mod.raw, cfg) { case .success: return .err(VmError(\"PLUGIN_SESSION_ADAPTER_REQUIRED: BeepVm instantiated plugin module without typed session adapter\")); case .failure(let e): return .err(VmError(\"\\(e.detailCode): \\(e.message)\")) } } }";
		}
		return "public struct BeepVm { public init() {}; " + loadSig + " { return .err(VmError(\"VM_PLUGIN_UNAVAILABLE: VmPlugin module is not linked\")) }; public func instantiateSession<S>(_ mod: CompiledModule, _ fuel: VmFuel) -> BeepResult<S, VmError> { return .err(VmError(\"VM_PLUGIN_UNAVAILABLE: VmPlugin module is not linked\")) } }";
	}

	static function buildEnumRecordRuntimeSwift(includeOption:Bool, includeDecoderRegistry:Bool):Array<String> {
		var out:Array<String> = [];
		out.push("public protocol BeepEnumCase { var beepCaseName: String { get } }");
		out.push("public final class _BeepEnumStore: @unchecked Sendable { private let lock = NSLock(); private var enums: [String: [Any]] = [:]; private var decoders: [String: (String) -> Any] = [:]; private init() {}; public static let shared = _BeepEnumStore(); public func registerEnum(_ typeName: String, _ casesList: [Any]) { lock.lock(); defer { lock.unlock() }; enums[typeName] = casesList }; public func cases<E>(_ typeName: String? = nil) -> [E] { lock.lock(); defer { lock.unlock() }; if let tn = typeName, let list = enums[tn] { return list.compactMap { $0 as? E } }; let qualified = String(reflecting: E.self); if let list = enums[qualified] { return list.compactMap { $0 as? E } }; let shortName = qualified.split(separator: \".\").last.map(String.init) ?? qualified; if let list = enums[shortName] { return list.compactMap { $0 as? E } }; return [] }; public func registerDecoder(_ typeName: String, _ decoder: @escaping (String) -> Any) { lock.lock(); defer { lock.unlock() }; decoders[typeName] = decoder }; public func decoder(for typeName: String) -> ((String) -> Any)? { lock.lock(); defer { lock.unlock() }; return decoders[typeName] } }");
		out.push("public func _beepEnumCaseName(_ value: Any) -> String { if let s = value as? String { return s }; if let c = value as? BeepEnumCase { return c.beepCaseName }; if let c = value as? CustomStringConvertible { return c.description }; return \"\\(value)\" }");
		out.push(buildEnumRecordStructSwift());
		var ext = "public extension EnumRecord where K == Any, V == Any { static func registerEnum(_ typeName: String, _ casesList: [Any]) { _BeepEnumStore.shared.registerEnum(typeName, casesList) }";
		if (includeDecoderRegistry) {
			ext += "; static func registerDecoder(_ typeName: String, _ decoder: @escaping (String) -> Any) { _BeepEnumStore.shared.registerDecoder(typeName, decoder) }";
		}
		ext += "; static func cases<E>(_ typeName: String? = nil) -> [E] { return _BeepEnumStore.shared.cases(typeName) }; static func keys(_ rec: Any) -> [String] { return Mirror(reflecting: rec).children.compactMap { $0.label } }; static func name(_ e: Any) -> String { return _beepEnumCaseName(e) } }";
		out.push(ext);
		if (includeOption) {
			out.push("public extension EnumRecord where K == Any, V == Any { static func fromName<E>(_ name: String, _ typeName: String? = nil) -> Option<E> { let pool: [E] = _BeepEnumStore.shared.cases(typeName); let low = name.lowercased(); for c in pool { let k = _beepEnumCaseName(c); if k == name || k.lowercased() == low { return .Some(c) } }; return .None } }");
		}
		out.push("public func _beepErKey(_ k: Any) -> String { let s = _beepEnumCaseName(k); return s.isEmpty ? s : s.prefix(1).lowercased() + s.dropFirst() }");
		out.push("public extension EnumRecord { static func keys(_ rec: EnumRecord<K, V>) -> [String] { return Array(rec.data.keys) }; static func fromKeys(_ keys: [K], _ f: (K) -> V) -> EnumRecord<K, V> { var m: [String: V] = [:]; for k in keys { m[_beepErKey(k)] = f(k) }; return EnumRecord<K, V>(m) }; static func fromEntries(_ entries: [[Any]]) -> EnumRecord<K, V> { var m: [String: V] = [:]; for e in entries where e.count >= 2 { if let v = e[1] as? V { m[_beepErKey(e[0])] = v } }; return EnumRecord<K, V>(m) }; static func get(_ rec: EnumRecord<K, V>, _ key: Any) -> V { let raw = _beepEnumCaseName(key); let low = _beepErKey(key); guard let v = rec.data[raw] ?? rec.data[low] ?? rec.data[raw.lowercased()] else { fatalError(\"EnumRecord missing key: \\(raw)\") }; return v } }");
		return out;
	}

	static function buildEnumRecordStructSwift():String {
		return "public struct EnumRecord<K, V> { public let data: [String: V]; public init(_ data: [String: V] = [:]) { self.data = data } }";
	}

	static function buildParseJsonStrictExtSwift(jsonErrCase:String):String {
		return "public extension EnumRecord where K == Any, V == Any { static func get(_ rec: Any, _ key: Any) -> Any { let raw = _beepEnumCaseName(key); let low = _beepErKey(key); let mirror = Mirror(reflecting: rec); for child in mirror.children { if child.label == raw || child.label == low { return child.value } }; fatalError(\"EnumRecord missing key: \\(raw)\") }; static func fmtCell(_ x: Any) -> String { if let b = x as? Bool { return b ? \"Yes\" : \"No\" }; return _beepEnumCaseName(x) }; static func compareCell(_ a: Any, _ b: Any) -> Int32 { if let ai = a as? Int32, let bi = b as? Int32 { return ai < bi ? -1 : (ai > bi ? 1 : 0) }; if let ab = a as? Bool, let bb = b as? Bool { return ab == bb ? 0 : (!ab ? -1 : 1) }; let sa = _beepEnumCaseName(a); let sb = _beepEnumCaseName(b); return sa < sb ? -1 : (sa > sb ? 1 : 0) }; static func parseJsonStrict(_ raw: String, _ maxDepth: Int32) -> BeepResult<String, JsonError> { let b = Array(raw.utf8); var i = 0; func ws() { while i < b.count && (b[i] == 32 || b[i] == 9 || b[i] == 10 || b[i] == 13) { i += 1 } }; func isHex(_ c: UInt8) -> Bool { return (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102) }; func parseStr() -> String? { if i >= b.count || b[i] != 34 { return \"expected quote\" }; i += 1; while i < b.count { let c = b[i]; i += 1; if c == 34 { return nil }; if c < 32 { return \"unescaped control character\" }; if c == 92 { if i >= b.count { return \"unterminated escape\" }; let e = b[i]; i += 1; if e == 34 || e == 92 || e == 47 || e == 98 || e == 102 || e == 110 || e == 114 || e == 116 { continue }; if e == 117 { if i + 4 > b.count { return \"incomplete unicode escape\" }; for k in 0..<4 { if !isHex(b[i + k]) { return \"invalid unicode escape\" } }; i += 4; continue }; return \"invalid escape\" } }; return \"unterminated string\" }; func parseNum() -> String? { if i < b.count && b[i] == 45 { i += 1 }; if i >= b.count { return \"invalid number\" }; if b[i] == 48 { i += 1 } else if b[i] >= 49 && b[i] <= 57 { while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } } else { return \"invalid number\" }; if i < b.count && b[i] == 46 { i += 1; if i >= b.count || b[i] < 48 || b[i] > 57 { return \"invalid fraction\" }; while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } }; if i < b.count && (b[i] == 101 || b[i] == 69) { i += 1; if i < b.count && (b[i] == 43 || b[i] == 45) { i += 1 }; if i >= b.count || b[i] < 48 || b[i] > 57 { return \"invalid exponent\" }; while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } }; return nil }; func matchBytes(_ lit: [UInt8]) -> Bool { if i + lit.count > b.count { return false }; for k in 0..<lit.count { if b[i + k] != lit[k] { return false } }; i += lit.count; return true }; func parseVal(_ depth: Int32) -> JsonError? { ws(); if i >= b.count { return " + jsonErrCase + "(\"unexpected end of input\") }; let ch = b[i]; if ch == 123 { if depth >= maxDepth { return .DepthExceeded }; i += 1; ws(); if i < b.count && b[i] == 125 { i += 1; return nil }; while true { ws(); if let ke = parseStr() { return " + jsonErrCase + "(ke) }; ws(); if i >= b.count || b[i] != 58 { return " + jsonErrCase + "(\"expected colon\") }; i += 1; if let ve = parseVal(depth + 1) { return ve }; ws(); if i >= b.count { return " + jsonErrCase + "(\"unterminated object\") }; let sep = b[i]; if sep == 44 { i += 1; continue }; if sep == 125 { i += 1; return nil }; return " + jsonErrCase + "(\"expected ',' or '}'\") } }; if ch == 91 { if depth >= maxDepth { return .DepthExceeded }; i += 1; ws(); if i < b.count && b[i] == 93 { i += 1; return nil }; while true { if let ve = parseVal(depth + 1) { return ve }; ws(); if i >= b.count { return " + jsonErrCase + "(\"unterminated array\") }; let sep = b[i]; if sep == 44 { i += 1; continue }; if sep == 93 { i += 1; return nil }; return " + jsonErrCase + "(\"expected ',' or ']'\") } }; if ch == 34 { return parseStr().map { " + jsonErrCase + "($0) } }; if ch == 45 || (ch >= 48 && ch <= 57) { return parseNum().map { " + jsonErrCase + "($0) } }; if matchBytes([116,114,117,101]) || matchBytes([102,97,108,115,101]) || matchBytes([110,117,108,108]) { return nil }; return " + jsonErrCase + "(\"unexpected token\") }; if let err = parseVal(0) { return .err(err) }; ws(); if i != b.count { return .err(" + jsonErrCase + "(\"trailing characters\")) }; return .ok(raw) }; static func decodeAs<T>(_ doc: String, _ typeName: String? = nil) -> BeepResult<T, JsonError> { switch parseJsonStrict(doc, 64) { case .err(let e): return .err(e); case .ok: let key = typeName ?? String(reflecting: T.self); if let dec = _BeepEnumStore.shared.decoder(for: key), let res = dec(doc) as? BeepResult<T, JsonError> { return res }; return .err(.TypeMismatch(\"schema decoder not registered\")) } } }";
	}

}

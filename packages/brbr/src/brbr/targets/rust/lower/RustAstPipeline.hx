package brbr.targets.rust.lower;

import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;
import bir.IrModule;
import bir.IrTypes.CastKind;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;
import brbr.targets.rust.ast.RustPrinterDecl;
import brbr.targets.rust.lower.RustLowerControl.RustControlCallbacks;
import brbr.targets.rust.lower.RustLowerDecl.RustLowerDeclCtx;
import brbr.targets.rust.passes.RustArcPassthroughPass;
import brbr.targets.rust.passes.RustAutoClonePass;
import brbr.targets.rust.passes.RustBorrowRewritePass;
import brbr.targets.rust.passes.RustCallNormalizePass;
import brbr.targets.rust.passes.RustClosureBorrowPass;
import brbr.targets.rust.passes.RustCloneElidePass;
import brbr.targets.rust.passes.RustConstPromotePass;
import brbr.targets.rust.passes.RustDeadStorePass;
import brbr.targets.rust.passes.RustMathFloatWidenPass;
import brbr.targets.rust.passes.RustImmutableRcPass;
import brbr.targets.rust.passes.RustInlineRefCellPass;
import brbr.targets.rust.passes.RustMutInferPass;
import brbr.targets.rust.passes.RustNullableParamPass;
import brbr.targets.rust.passes.RustPassState;
import brbr.targets.rust.passes.RustRcStrPass;
import brbr.targets.rust.passes.RustRecClosurePass;
import brbr.targets.rust.passes.RustSharedCapturePass;
import brbr.targets.rust.passes.RustSharedCellPass;
import brbr.targets.rust.passes.RustSharedLocalPass;
import brbr.targets.rust.passes.RustStaticStrPass;
import brbr.targets.rust.passes.RustStrViewPass;
import brbr.targets.rust.passes.RustSumFoldPass;
import brbr.targets.rust.passes.RustVecOptPass;

/**
 * End-to-end Rust Target AST pipeline connecting all five lowering modules,
 * all five AST transform passes, and `RustPrinterDecl.printModule`.
 */
class RustAstPipeline {
	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan,
		useF32:Bool = false
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (mod in view.program.modules) {
			files.push(lowerModule(mod, view, ownership, plan, useF32));
		}
		return {
			target: TTRust,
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
		useF32:Bool = false
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var beepMode = isBeepModule(mod, view != null ? view.program : null);
		var ctx = buildDeclCtx(view, ownership, useF32, beepMode);
		return RustLowerDecl.lowerModuleWithPlan(mod, plan, ctx);
	}

	static function hasBeepMeta(meta:Null<Array<IrMetaEntry>>):Bool {
		if (meta == null) return false;
		for (m in meta) {
			if (m.name == "beep" || m.name == ":beep" || m.name == "beep_module" || m.name == ":beep_module" || m.name == "host" || m.name == ":host") {
				return true;
			}
		}
		return false;
	}

	public static function isBeepModule(mod:IrModule, ?prog:bir.IrModule.IrProgram):Bool {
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

	public static function optimizeProgram(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var st = state != null ? state : new RustPassState();
		var p = RustMathFloatWidenPass.run(prog);
		p = RustMutInferPass.run(p, st);
		var borrowIter = 0;
		while (borrowIter < 12) {
			p = RustBorrowRewritePass.run(p, st);
			if (st.lastBorrowRewrittenCount == 0 && borrowIter >= 2) {
				break;
			}
			p = RustMutInferPass.run(p, st);
			if (st.lastBorrowRewrittenCount == 0) {
				break;
			}
			borrowIter = borrowIter + 1;
		}
		p = RustNullableParamPass.run(p);
		p = RustCallNormalizePass.run(p, st);
		p = RustClosureBorrowPass.run(p, st);
		var postNormIter = 0;
		while (postNormIter < 4) {
			p = RustBorrowRewritePass.run(p, st, true);
			if (st.lastBorrowRewrittenCount == 0) {
				break;
			}
			postNormIter = postNormIter + 1;
		}
		p = RustBorrowRewritePass.syncMutRefCallArgs(p, st);
		p = RustMutInferPass.run(p, st, true);
		p = RustCloneElidePass.run(p);
		p = RustAutoClonePass.run(p);
		p = RustBorrowRewritePass.syncMutRefCallArgs(p, st);
		p = RustBorrowRewritePass.rewriteOptionRefParams(p, st);
		p = RustBorrowRewritePass.rewriteLocalBorrows(p, st);
		p = RustBorrowRewritePass.rewriteOptionRefParams(p, st);
		var postLocalBorrowIter = 0;
		while (postLocalBorrowIter < 6) {
			p = RustBorrowRewritePass.run(p, st);
			if (st.lastBorrowRewrittenCount == 0) {
				break;
			}
			postLocalBorrowIter = postLocalBorrowIter + 1;
		}
		if (postLocalBorrowIter > 0) {
			p = RustAutoClonePass.run(p);
			p = RustBorrowRewritePass.syncMutRefCallArgs(p, st);
			p = RustMutInferPass.run(p, st, true);
		}
		p = RustBorrowRewritePass.rewriteTraitVecParams(p, st);
		p = RustVecOptPass.run(p);
		p = RustMutInferPass.run(p, st, true);
		p = RustConstPromotePass.run(p, st);
		p = RustSharedCellPass.run(p, st);
		p = RustStaticStrPass.run(p, st);
		p = RustImmutableRcPass.run(p, st);
		p = RustRcStrPass.run(p, st);
		p = RustStrViewPass.run(p, st);
		p = RustSharedCapturePass.run(p, st);
		p = RustSharedLocalPass.run(p, st);
		p = RustBorrowRewritePass.run(p, st);
		p = RustBorrowRewritePass.syncMutRefCallArgs(p, st);
		p = RustSharedCapturePass.fixMutBorrowOfIndexedClone(p);
		p = RustMutInferPass.run(p, st, true);
		p = RustRecClosurePass.run(p);
		p = RustCloneElidePass.addCopyDerivesAndElide(p);
		p = RustArcPassthroughPass.run(p, st);
		p = RustInlineRefCellPass.run(p, st);
		p = RustClosureBorrowPass.demoteNonEscapingRcRefCells(p);
		p = RustSumFoldPass.run(p);
		p = RustClosureBorrowPass.elideOptionCloneMatches(p);
		p = RustCloneElidePass.run(p);
		p = RustDeadStorePass.run(p);
		return p;
	}

	public static function optimizeFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var f = RustMutInferPass.runFile(file);
		f = RustBorrowRewritePass.runFile(f);
		f = RustCloneElidePass.runFile(f);
		f = RustVecOptPass.runFile(f);
		f = RustConstPromotePass.runFile(f);
		var singleProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [f],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		return RustCloneElidePass.addCopyDerivesAndElide(singleProg).files[0];
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):String {
		var lowered = lowerModule(mod, view, ownership, plan);
		var optimized = optimizeFile(lowered);
		return RustPrinterDecl.printFile(brbr.targets.rust.ast.RustPrintContext.create(), optimized);
	}

	public static function buildDeclCtx(
		view:IrView,
		ownership:SymbolOwnershipTable,
		useF32:Bool = false,
		activeBeepFloatRoleMode:Bool = false,
		?canonicalStructTypedefs:Map<String, String>
	):RustLowerDeclCtx {
		var typeLowerer = new RustLowerType(view, ownership, useF32);
		typeLowerer.activeBeepFloatRoleMode = activeBeepFloatRoleMode;
		var mutableStatics = collectMutableStaticVars(view);
		var lowerTypeFn:Null<IrType>->TType<RustTyExt> = function(t:Null<IrType>):TType<RustTyExt> {
			return typeLowerer.lowerType(t, false);
		};
		var lowerParamTypeFn:Null<IrType>->TType<RustTyExt> = function(t:Null<IrType>):TType<RustTyExt> {
			return typeLowerer.lowerType(t, true);
		};
		var lowerExprFn:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt> = null;
		var lowerPatternFn:IrExpr->TPattern<RustStmtExt, RustExprExt, RustTyExt> = null;

		var resolveEnumCtorFieldNameFn:String->String->Int->String = function(eFull:String, cName:String, pIdx:Int):String {
			var en = view.getEnum(eFull);
			if (en != null) {
				for (ctor in en.ctors) {
					if (ctor.name == cName && pIdx >= 0 && pIdx < ctor.args.length) {
						return ctor.args[pIdx].name;
					}
				}
			}
			return "p" + Std.string(pIdx);
		};

		var resolveEnumCtorByIndexFn:String->Int->{name:String, hasFields:Bool} = function(eFull:String, idx:Int):Null<{name:String, hasFields:Bool}> {
			var en = view.getEnum(eFull);
			if (en != null) {
				for (ctor in en.ctors) {
					if (ctor.index == idx) {
						return {name: ctor.name, hasFields: ctor.args.length > 0};
					}
				}
			}
			return null;
		};

		var localThisIds = new Map<Int, Bool>();
		var localClosureInoutMasks = new Map<Int, Int>();
		var activeLocalClosureImplicitInoutMask:Int = 0;
		var topLevelInoutMasks = collectTopLevelInoutMasks(view);
		var topLevelFreeFuncNames = collectTopLevelFreeFuncNames(view);
		var controlCb:RustControlCallbacks = {
			lowerExpr: function(e:IrExpr):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
				return lowerExprFn(e);
			},
			lowerType: lowerTypeFn,
			lowerPattern: function(e:IrExpr):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
				return lowerPatternFn(e);
			},
			resolveEnumCtorFieldName: resolveEnumCtorFieldNameFn,
			resolveEnumCtorByIndex: resolveEnumCtorByIndexFn,
			onLocalThis: function(id:Int):Void {
				localThisIds.set(id, true);
			},
			onVarDecl: function(v:bir.IrAst.IrVar, init:Null<IrExpr>):Void {
				if (init != null) {
					switch (init.kind) {
						case EFunction(func):
							var m = buildInoutMaskFromVars(func.args);
							var extraMask = computeImplicitArrayInoutMask(func);
							m = m | extraMask;
							if (m != 0) localClosureInoutMasks.set(v.id, m);
							activeLocalClosureImplicitInoutMask = extraMask;
						case ELocal(src) if (localClosureInoutMasks.exists(src.id)):
							localClosureInoutMasks.set(v.id, localClosureInoutMasks.get(src.id));
						case _:
							var fnMask = resolveInoutMaskFromType(v.ty);
							if (fnMask != 0) localClosureInoutMasks.set(v.id, fnMask);
					}
				} else {
					var fnMask = resolveInoutMaskFromType(v.ty);
					if (fnMask != 0) localClosureInoutMasks.set(v.id, fnMask);
				}
			}
		};

		lowerPatternFn = function(e:IrExpr):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (e.kind) {
				case EConst(ICNull):
					PWildcard;
				case EConst(c):
					PLit(RustLowerLitAndOp.lowerConst(c, e.ty, e.floatRole, e.span, lowerTypeFn));
				case EEnumIndex(inner):
					lowerPatternFn(inner);
				case ELocal(v):
					v.name == "_" ? PWildcard : PBind(RustImports.toSnakeCase(v.name), v.isMutable);
				case EField(target, fieldName, _):
					var enumName = switch (target.kind) {
						case ETypeExpr(fullName): RustLowerType.shortNameOf(fullName);
						case _: "";
					};
					PEnum(enumName, fieldName, []);
				case ECall(callee, args):
					var pArgs:Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (a in args) {
						pArgs.push(lowerPatternFn(a));
					}
					switch (callee.kind) {
						case EField(target, fieldName, _):
							var enumName = switch (target.kind) {
								case ETypeExpr(fullName): RustLowerType.shortNameOf(fullName);
								case _: "";
							};
							PEnum(enumName, fieldName, pArgs);
						case _:
							RustLowerControl.lowerDefaultPattern(e, controlCb);
					}
				case _:
					RustLowerControl.lowerDefaultPattern(e, controlCb);
			};
		};

		lowerExprFn = function(e:IrExpr):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (e.kind) {
				case EConst(ICString(s)):
					var lit = RustLowerLitAndOp.lowerConst(ICString(s), e.ty, e.floatRole, e.span, lowerTypeFn);
					CoreAst.mkExpr(ECall(TCTMethod(lit, "to_string"), []), CoreAst.stringType(), e.span);
				case EConst(c):
					RustLowerLitAndOp.lowerConst(c, e.ty, e.floatRole, e.span, lowerTypeFn);
				case ELocal(v):
					var name = v.name == "this"
						? (localThisIds.exists(v.id) ? "this_val" : "self")
						: RustImports.toSnakeCase(v.name);
					var ident = CoreAst.mkExpr(EIdent(name), lowerTypeFn(e.ty), e.span);
					(v.isInout && v.name != "this") ? CoreAst.mkExpr(EExt(REDeref(ident)), lowerTypeFn(e.ty), e.span) : ident;
				case EArray(target, index):
					RustLowerCallAndHost.lowerArrayAccess(target, index, e.ty, e.span, lowerExprFn, lowerTypeFn);
				case EBinOp(op, lhs, rhs):
					switch (op) {
						case BOAssign:
							var staticKey = resolveMutableStaticKey(lhs, mutableStatics);
							if (staticKey != null) {
								CoreAst.mkExpr(EExt(REStaticMutexSet(staticKey, lowerExprFn(rhs))), CoreAst.unitType(), e.span);
							} else {
								var cowAssign = tryLowerSendableFieldAssign(lhs, rhs, e.span, lowerExprFn, lowerTypeFn);
								if (cowAssign != null) {
									cowAssign;
								} else {
									RustLowerLitAndOp.lowerBinOp(op, lhs, rhs, e.ty, e.span, lowerExprFn, lowerTypeFn);
								}
							}
						case BOEq | BONotEq:
							var enumIdxMatch:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
							var targetInner:Null<IrExpr> = null;
							var targetIdx:Null<Int> = null;
							switch ([lhs.kind, rhs.kind]) {
								case [EEnumIndex(inner), EConst(ICInt(iv))]:
									targetInner = inner;
									targetIdx = iv;
								case [EConst(ICInt(iv)), EEnumIndex(inner)]:
									targetInner = inner;
									targetIdx = iv;
								case _:
							}
							if (targetInner != null && targetIdx != null) {
								var enumFull:Null<String> = switch (targetInner.ty) {
									case TEnum(fn, _): fn;
									case TNull(TEnum(fn, _)): fn;
									case _: null;
								};
								if (enumFull != null) {
									var info = resolveEnumCtorByIndexFn(enumFull, targetIdx);
									if (info == null && (enumFull == "std.Result" || enumFull == "Result")) {
										info = targetIdx == 0 ? {name: "Ok", hasFields: true} : targetIdx == 1 ? {name: "Err", hasFields: true} : null;
									} else if (info == null && (enumFull == "std.Option" || enumFull == "Option")) {
										info = targetIdx == 0 ? {name: "Some", hasFields: true} : targetIdx == 1 ? {name: "None", hasFields: false} : null;
									}
									if (info != null) {
										var shortEn = RustLowerType.shortNameOf(enumFull);
										if (enumFull == "std.Result" || enumFull == "Result") shortEn = "Result";
										else if (enumFull == "std.Option" || enumFull == "Option") shortEn = "Option";
										var isEq = op == BOEq;
										var fields:Array<{name:String, bind:String}> = info.hasFields ? [{name: "..", bind: ".."}] : [];
										enumIdxMatch = CoreAst.mkExpr(
											EExt(REStructEnumMatch(lowerExprFn(targetInner), [
												{enumName: shortEn, variantName: info.name, fields: fields, isWildcard: false, value: CoreAst.mkExpr(ELit(TLBool(isEq)), CoreAst.boolType(), e.span)},
												{enumName: "", variantName: "", fields: [], isWildcard: true, value: CoreAst.mkExpr(ELit(TLBool(!isEq)), CoreAst.boolType(), e.span)}
											])),
											CoreAst.boolType(),
											e.span
										);
									}
								}
							}
							enumIdxMatch != null ? enumIdxMatch : RustLowerLitAndOp.lowerBinOp(op, lhs, rhs, e.ty, e.span, lowerExprFn, lowerTypeFn);
						case _:
							RustLowerLitAndOp.lowerBinOp(op, lhs, rhs, e.ty, e.span, lowerExprFn, lowerTypeFn);
					}
				case EUnOp(op, isPostfix, operand):
					RustLowerLitAndOp.lowerUnOp(op, isPostfix, operand, e.ty, e.span, lowerExprFn, lowerTypeFn);
				case EField(target, fieldName, isStatic):
					var staticKey = isStatic ? resolveMutableStaticKey(e, mutableStatics) : null;
					if (staticKey != null) {
						CoreAst.mkExpr(EExt(REStaticMutexGet(staticKey)), lowerTypeFn(e.ty), e.span);
					} else if (!isStatic && isPureComputedFieldRead(target.ty, fieldName, view)) {
						var recvExpr = lowerExprFn(target);
						CoreAst.mkExpr(ECall(TCTMethod(recvExpr, RustImports.toSnakeCase("get_" + fieldName)), []), lowerTypeFn(e.ty), e.span);
					} else {
						RustLowerCallAndHost.lowerField(target, fieldName, isStatic, e.ty, e.span, lowerExprFn, lowerTypeFn, ownership);
					}
				case ETypeExpr(fullName):
					CoreAst.mkExpr(EIdent(RustLowerType.shortNameOf(fullName)), lowerTypeFn(e.ty), e.span);
				case ECall(callee, args):
					var movedInner = RustLowerControl.tryUnwrapVmMoveExpr(e);
					if (movedInner != null) {
						lowerExprFn(movedInner);
					} else if (RustLowerControl.isVmDropExpr(e)) {
						CoreAst.mkExpr(EBlockExpr([], null), CoreAst.unitType(), e.span);
					} else {
						var enumCtor = tryLowerEnumCtorCall(callee, args, e.ty, e.span, view, typeLowerer, lowerExprFn, lowerTypeFn);
						if (enumCtor != null) {
							enumCtor;
						} else {
							var sendableWrite = tryLowerSendableWriteCall(callee, args, e.span, lowerExprFn, lowerTypeFn);
							if (sendableWrite != null) {
								sendableWrite;
							} else {
								var loweredCall = RustLowerCallAndHost.lowerCall(callee, args, e.ty, e.span, lowerExprFn, lowerTypeFn, ownership, topLevelFreeFuncNames);
								var inoutMask = resolveCallInoutMask(callee, view, localClosureInoutMasks, topLevelInoutMasks);
								if (inoutMask != 0) {
									loweredCall = applyInoutCallMask(loweredCall, inoutMask);
								}
								loweredCall;
							}
						}
					}
				case ENew(classFullName, typeParams, args):
					RustLowerCallAndHost.lowerNew(classFullName, typeParams, args, e.ty, e.span, lowerExprFn, lowerTypeFn, ownership);
				case EFunction(func):
					var implMask = activeLocalClosureImplicitInoutMask;
					activeLocalClosureImplicitInoutMask = 0;
					var params:Array<TParam<RustTyExt>> = [];
					var ai = 0;
					for (a in func.args) {
						var isImplicitInout = ai < 31 && ((implMask & (1 << ai)) != 0);
						var effInout = a.isInout || isImplicitInout;
						var pTy = lowerTypeFn(a.ty);
						if (effInout) {
							var alreadyMutRef = switch (pTy) {
								case TTyExt(RTRef(true, _, _)): true;
								case _: false;
							};
							if (!alreadyMutRef) {
								pTy = TTyExt(RTRef(true, null, pTy));
							}
						}
						params.push({
							name: RustImports.toSnakeCase(a.name),
							label: null,
							ty: pTy,
							isMutable: effInout ? false : a.isMutable,
							isOptional: false,
							isInout: effInout,
							span: a.span
						});
						ai = ai + 1;
					}
					var retTy = lowerTypeFn(func.retTy);
					var bodyStmts = func.body == null ? [] : RustLowerControl.lowerBlockStmts(func.body, controlCb);
					var closureExpr = CoreAst.mkExpr(EExt(REMoveClosure(params, retTy, bodyStmts)), lowerTypeFn(e.ty), e.span);
					CoreAst.mkExpr(EExt(RERcRefCellNew(closureExpr)), lowerTypeFn(e.ty), e.span);
				case EVar(v, init):
					if (v.name == "this") {
						localThisIds.set(v.id, true);
					}
					var prevImplicitMask = activeLocalClosureImplicitInoutMask;
					if (init != null) {
						switch (init.kind) {
							case EFunction(func):
								var m = buildInoutMaskFromVars(func.args);
								var extraMask = computeImplicitArrayInoutMask(func);
								m = m | extraMask;
								if (m != 0) localClosureInoutMasks.set(v.id, m);
								activeLocalClosureImplicitInoutMask = extraMask;
							case ELocal(src) if (localClosureInoutMasks.exists(src.id)):
								localClosureInoutMasks.set(v.id, localClosureInoutMasks.get(src.id));
							case _:
								var fnMask = resolveInoutMaskFromType(v.ty);
								if (fnMask != 0) localClosureInoutMasks.set(v.id, fnMask);
						}
					} else {
						var fnMask = resolveInoutMaskFromType(v.ty);
						if (fnMask != 0) localClosureInoutMasks.set(v.id, fnMask);
					}
					var loweredVar = CoreAst.mkExpr(EBlockExpr([RustLowerControl.lowerStmt(e, controlCb)], null), lowerTypeFn(e.ty), e.span);
					activeLocalClosureImplicitInoutMask = prevImplicitMask;
					loweredVar;
				case EBlock(stmts):
					var isVoidBlock = e.ty == null || switch (e.ty) {
						case TVoid: true;
						case _: false;
					};
					if (!isVoidBlock && stmts.length > 0) {
						var prefixStmts:Array<IrExpr> = [];
						for (bi in 0...(stmts.length - 1)) {
							prefixStmts.push(stmts[bi]);
						}
						var bStmts = RustLowerControl.lowerBlock(prefixStmts, controlCb);
						var tailExpr = lowerExprFn(stmts[stmts.length - 1]);
						CoreAst.mkExpr(EBlockExpr(bStmts, tailExpr), lowerTypeFn(e.ty), e.span);
					} else {
						var bStmts = RustLowerControl.lowerBlock(stmts, controlCb);
						CoreAst.mkExpr(EBlockExpr(bStmts, null), lowerTypeFn(e.ty), e.span);
					}
				case EIf(cond, thenBranch, elseBranch):
					RustLowerControl.lowerIfExpr(cond, thenBranch, elseBranch, e.ty, e.span, controlCb);
				case ERangeFor(_, _, _, _):
					CoreAst.mkExpr(EBlockExpr([RustLowerControl.lowerStmt(e, controlCb)], null), lowerTypeFn(e.ty), e.span);
				case EWhile(_, _, _):
					CoreAst.mkExpr(EBlockExpr([RustLowerControl.lowerStmt(e, controlCb)], null), lowerTypeFn(e.ty), e.span);
				case ESwitch(subject, cases, defaultBody, _isExhaustive):
					RustLowerControl.lowerSwitchExpr(subject, cases, defaultBody, e.ty, e.span, controlCb);
				case ETry(_, _):
					CoreAst.mkExpr(EBlockExpr([RustLowerControl.lowerStmt(e, controlCb)], null), lowerTypeFn(e.ty), e.span);
				case EReturn(_) | EBreak | EContinue | EThrow(_):
					CoreAst.mkExpr(EBlockExpr([RustLowerControl.lowerStmt(e, controlCb)], null), lowerTypeFn(e.ty), e.span);
				case ECast(inner, targetTy, castKind):
					RustLowerLitAndOp.lowerCast(inner, targetTy, castKind, e.span, lowerExprFn, lowerTypeFn);
				case EArrayDecl(elements):
					RustLowerCallAndHost.lowerArrayDecl(elements, e.ty, e.span, lowerExprFn, lowerTypeFn);
				case EObjectDecl(typeId, fields):
					RustLowerCallAndHost.lowerObjectDecl(typeId, fields, e.ty, e.span, lowerExprFn, lowerTypeFn);
				case EMeta(meta, inner):
					if (meta != null && (meta.name == "drop_local" || meta.name == ":drop_local")) {
						CoreAst.mkExpr(EBlockExpr([], null), CoreAst.unitType(), e.span);
					} else {
						lowerExprFn(inner);
					}
				case EEnumIndex(inner):
					var loweredInner = lowerExprFn(inner);
					var innerTy = lowerTypeFn(inner.ty);
					switch (innerTy) {
						case TTyResult(_, _):
							CoreAst.mkExpr(
								EExt(REMatchArm(loweredInner, [
									{pat: PEnum("Result", "Ok", [PWildcard]), guard: null, value: CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), e.span)},
									{pat: PEnum("Result", "Err", [PWildcard]), guard: null, value: CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), e.span)}
								])),
								CoreAst.int32Type(),
								e.span
							);
						case TTyNullable(_) if (!(switch (inner.ty) { case TNull(TEnum(_, _)): true; case _: false; })):
							CoreAst.mkExpr(
								EExt(REMatchArm(loweredInner, [
									{pat: PEnum("Option", "Some", [PWildcard]), guard: null, value: CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), e.span)},
									{pat: PEnum("Option", "None", []), guard: null, value: CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), e.span)}
								])),
								CoreAst.int32Type(),
								e.span
							);
						case _:
							var enDeclIdx = switch (inner.ty) {
								case TEnum(efn, _): view.getEnum(efn);
								case TNull(TEnum(efn, _)): view.getEnum(efn);
								case _: null;
							};
							if (enDeclIdx != null && enDeclIdx.ctors.length > 0) {
								var shortEn = RustLowerType.shortNameOf(enDeclIdx.fullName);
								var sArms = [];
								var ci = 0;
								for (ct in enDeclIdx.ctors) {
									var fBindings:Array<{name:String, bind:String}> = [];
									for (a in ct.args) {
										fBindings.push({name: RustImports.toSnakeCase(a.name), bind: "_"});
									}
									sArms.push({
										enumName: shortEn,
										variantName: ct.name,
										fields: fBindings,
										isWildcard: false,
										value: CoreAst.mkExpr(ELit(TLInt(Std.string(ci), 32, true)), CoreAst.int32Type(), e.span)
									});
									ci = ci + 1;
								}
								CoreAst.mkExpr(EExt(REStructEnumMatch(loweredInner, sArms)), CoreAst.int32Type(), e.span);
							} else {
								CoreAst.mkExpr(
									ECall(TCTStaticMethod("std::mem", "discriminant"), [CoreAst.mkExpr(EExt(RERef(false, loweredInner)), innerTy, inner.span)]),
									lowerTypeFn(e.ty),
									e.span
								);
							}
					}
				case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
					var enDecl = view.getEnum(enumFullName);
					var ctorInfo = null;
					if (enDecl != null) {
						for (c in enDecl.ctors) {
							if (c.name == ctorName) {
								ctorInfo = c;
								break;
							}
						}
					}
					if (ctorInfo != null && paramIndex >= 0 && paramIndex < ctorInfo.args.length) {
						var fName = RustImports.toSnakeCase(ctorInfo.args[paramIndex].name);
						CoreAst.mkExpr(
							EExt(REStructEnumMatch(lowerExprFn(inner), [
								{
									enumName: RustLowerType.shortNameOf(enumFullName),
									variantName: ctorName,
									fields: [{name: fName, bind: "__p"}],
									isWildcard: false,
									value: CoreAst.mkExpr(EIdent("__p"), lowerTypeFn(e.ty), e.span)
								},
								{
									enumName: "",
									variantName: "",
									fields: [],
									isWildcard: true,
									value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), CoreAst.neverType(), e.span)
								}
							])),
							lowerTypeFn(e.ty),
							e.span
						);
					} else {
						var armPat = PEnum(
							RustLowerType.shortNameOf(enumFullName),
							ctorName,
							buildParamExtractPattern(paramIndex)
						);
						CoreAst.mkExpr(
							EExt(REMatchArm(lowerExprFn(inner), [
								{pat: armPat, guard: null, value: CoreAst.mkExpr(EIdent("__p"), lowerTypeFn(e.ty), e.span)},
								{pat: PWildcard, guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), CoreAst.neverType(), e.span)}
							])),
							lowerTypeFn(e.ty),
							e.span
						);
					}
			};
		};

		var lowerStmtsFn:IrExpr->Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = function(body:IrExpr):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
			return switch (body.kind) {
				case EBlock(stmts):
					RustLowerControl.lowerBlock(stmts, controlCb);
				case _:
					[RustLowerControl.lowerStmt(body, controlCb)];
			};
		};

		var isRecursiveEnumFieldFn:String->IrType->Bool = function(enumFullName:String, fieldTy:IrType):Bool {
			var en = view.getEnum(enumFullName);
			if (en == null) {
				return false;
			}
			return typeLowerer.needsRcBox(fieldTy, en);
		};

		var getInterfaceMethodNamesFn:String->Array<String> = function(ifaceFull:String):Array<String> {
			var out:Array<String> = [];
			var iface = view.getClass(ifaceFull);
			if (iface != null) {
				for (f in iface.fields) {
					switch (f.kind) {
						case IFKMethod(_):
							if (out.indexOf(f.name) < 0) {
								out.push(f.name);
							}
						case IFKVar(_, _):
					}
				}
			}
			return out;
		};

		var mutatingTraitMethods = collectMutatingTraitMethods(view);
		var isOrdTypeFn:IrType->Bool = function(ty:IrType):Bool {
			return isOrdIrType(ty, view, []);
		};
		var isHashWithFloatBitsFn:IrType->Bool = function(ty:IrType):Bool {
			return isHashWithFloatBitsIrType(ty, view, []);
		};
		var resolveHashFieldTyFn:IrType->TType<RustTyExt> = function(ty:IrType):TType<RustTyExt> {
			return resolveHashFieldIrType(ty, lowerTypeFn);
		};
		return {
			lowerType: lowerTypeFn,
			lowerParamType: lowerParamTypeFn,
			lowerExpr: lowerExprFn,
			lowerStmts: lowerStmtsFn,
			ownership: ownership,
			isRecursiveEnumField: isRecursiveEnumFieldFn,
			staticMode: null,
			getInterfaceMethodNames: getInterfaceMethodNamesFn,
			isMutatingTraitMethod: function(ifaceFull:String, methodName:String):Bool {
				return mutatingTraitMethods.indexOf(ifaceFull + "::" + methodName) >= 0;
			},
			isOrdType: isOrdTypeFn,
			isHashWithFloatBits: isHashWithFloatBitsFn,
			resolveHashFieldTy: resolveHashFieldTyFn,
			getSuperFields: function(classFullName:String):Array<bir.IrAst.IrField> {
				var out:Array<bir.IrAst.IrField> = [];
				var seen = new Map<String, Bool>();
				var selfCls = view.getClass(classFullName);
				if (selfCls == null) return out;
				for (f in selfCls.fields) seen.set(f.name, true);
				var curSuper:Null<String> = switch (selfCls.superClass) {
					case TClass(sfn, _): sfn;
					case _: null;
				};
				var depth = 0;
				while (curSuper != null && depth < 16) {
					var sc = view.getClass(curSuper);
					if (sc == null) break;
					for (sf in sc.fields) {
						if (!sf.isExtern && !seen.exists(sf.name)) {
							switch (sf.kind) {
								case IFKVar(_, _):
									seen.set(sf.name, true);
									out.push(sf);
								case IFKMethod(_):
							}
						}
					}
					curSuper = switch (sc.superClass) {
						case TClass(sfn, _): sfn;
						case _: null;
					};
					depth++;
				}
				return out;
			},
			getSuperMethods: function(classFullName:String):Array<bir.IrAst.IrField> {
				var out:Array<bir.IrAst.IrField> = [];
				var seen = new Map<String, Bool>();
				var selfCls = view.getClass(classFullName);
				if (selfCls == null) {
					return out;
				}
				for (f in selfCls.fields) {
					seen.set(f.name, true);
				}
				var curSuper:Null<String> = switch (selfCls.superClass) {
					case TClass(sfn, _): sfn;
					case _: null;
				};
				var depth = 0;
				while (curSuper != null && depth < 16) {
					var sc = view.getClass(curSuper);
					if (sc == null) {
						break;
					}
					for (sf in sc.fields) {
						if (!sf.isExtern && !seen.exists(sf.name)) {
							switch (sf.kind) {
								case IFKMethod(_):
									seen.set(sf.name, true);
									out.push(sf);
								case IFKVar(_, _):
							}
						}
					}
					curSuper = switch (sc.superClass) {
						case TClass(sfn, _): sfn;
						case _: null;
					};
					depth = depth + 1;
				}
				return out;
			},
			isHandleClassType: function(t:Null<IrType>):Bool {
				return t != null && brbr.targets.rust.RustCompiler.isHandleClassStaticType(t, view.symtab);
			}
		};
	}

	static function isSendableType(t:Null<IrType>):Bool {
		if (t == null) return false;
		return switch (t) {
			case TAbstract(fn, _, _):
				fn == "std.Sendable" || fn == "Sendable" || fn == "std.CowValue" || fn == "CowValue";
			case TClass(fn, _):
				fn == "std.Sendable" || fn == "Sendable" || fn == "std.CowValue" || fn == "CowValue";
			case _: false;
		};
	}

	static function tryLowerSendableFieldAssign(
		lhs:IrExpr,
		rhs:IrExpr,
		span:IrSpan,
		lowerExprFn:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerTypeFn:Null<IrType>->TType<RustTyExt>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (lhs.kind) {
			case EField(target, fieldName, false) if (isSendableType(target.ty)):
				var loweredTarget = lowerExprFn(target);
				var mutRefTarget = CoreAst.mkExpr(EExt(RERef(true, loweredTarget)), TTyExt(RTRef(true, null, loweredTarget.ty)), target.span);
				var makeMutCall = CoreAst.mkExpr(
					EExt(REPathCall(["std", "sync", "Arc", "make_mut"], [mutRefTarget])),
					loweredTarget.ty,
					target.span
				);
				var fieldLhs = CoreAst.mkExpr(EField(makeMutCall, RustImports.toSnakeCase(fieldName)), lowerTypeFn(lhs.ty), lhs.span);
				var loweredRhs = lowerExprFn(rhs);
				CoreAst.mkExpr(EBlockExpr([SAssign(fieldLhs, null, loweredRhs, span)], null), CoreAst.unitType(), span);
			case _: null;
		};
	}

	static function tryLowerSendableWriteCall(
		callee:IrExpr,
		args:Array<IrExpr>,
		span:IrSpan,
		lowerExprFn:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerTypeFn:Null<IrType>->TType<RustTyExt>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (args.length != 1) return null;
		return switch (callee.kind) {
			case EField(target, methodName, false)
				if (isSendableType(target.ty) && (methodName == "writeMut" || methodName == "write_mut" || methodName == "setValue" || methodName == "set")):
				var loweredTarget = lowerExprFn(target);
				var mutRefTarget = CoreAst.mkExpr(EExt(RERef(true, loweredTarget)), TTyExt(RTRef(true, null, loweredTarget.ty)), target.span);
				var makeMutCall = CoreAst.mkExpr(
					EExt(REPathCall(["std", "sync", "Arc", "make_mut"], [mutRefTarget])),
					loweredTarget.ty,
					target.span
				);
				var derefLhs = CoreAst.mkExpr(EExt(REDeref(makeMutCall)), lowerTypeFn(args[0].ty), callee.span);
				var loweredVal = lowerExprFn(args[0]);
				CoreAst.mkExpr(EBlockExpr([SAssign(derefLhs, null, loweredVal, span)], null), CoreAst.unitType(), span);
			case _: null;
		};
	}

	static function buildInoutMaskFromVars(args:Array<bir.IrAst.IrVar>):Int {
		var mask = 0;
		var ai = 0;
		while (ai < args.length && ai < 31) {
			if (args[ai].isInout || args[ai].ownership == bir.IrTypes.OwnershipKind.OKInout) {
				mask = mask | (1 << ai);
			}
			ai = ai + 1;
		}
		return mask;
	}

	static function resolveInoutMaskFromType(ty:Null<IrType>):Int {
		if (ty == null) return 0;
		return switch (ty) {
			case TFn(args, _):
				var mask = 0;
				var ai = 0;
				while (ai < args.length && ai < 31) {
					var a = args[ai];
					var isInoutArg = (a.isInout == true)
						|| (a.ownership == bir.IrTypes.OwnershipKind.OKInout);
					if (isInoutArg) {
						mask = mask | (1 << ai);
					}
					ai = ai + 1;
				}
				mask;
			case TNull(inner):
				resolveInoutMaskFromType(inner);
			case _: 0;
		};
	}

	static function collectTopLevelInoutMasks(view:IrView):Map<String, Int> {
		var out = new Map<String, Int>();
		if (view == null || view.program == null) return out;
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.classKind == CKTopLevel) {
							for (f in cls.fields) {
								switch (f.kind) {
									case IFKMethod(fn):
										var m = buildInoutMaskFromVars(fn.args);
										if (m != 0) {
											out.set(f.name, m);
											out.set(RustImports.toSnakeCase(f.name), m);
										}
									case _:
								}
							}
						}
						for (sf in cls.statics) {
							switch (sf.kind) {
								case IFKMethod(fn):
									var m = buildInoutMaskFromVars(fn.args);
									if (m != 0) {
										if (!out.exists(sf.name)) out.set(sf.name, m);
										var sn = RustImports.toSnakeCase(sf.name);
										if (!out.exists(sn)) out.set(sn, m);
									}
								case _:
							}
						}
					case _:
				}
			}
		}
		return out;
	}

	static function collectTopLevelFreeFuncNames(view:IrView):Map<String, Bool> {
		var out = new Map<String, Bool>();
		if (view == null || view.program == null) return out;
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.classKind == CKTopLevel) {
							for (f in cls.fields) {
								switch (f.kind) {
									case IFKMethod(_): out.set(f.name, true);
									case _:
								}
							}
							for (sf in cls.statics) {
								switch (sf.kind) {
									case IFKMethod(_): out.set(sf.name, true);
									case _:
								}
							}
						}
					case _:
				}
			}
		}
		return out;
	}

	static function resolveCallInoutMask(
		callee:IrExpr,
		view:IrView,
		?localClosureMasks:Map<Int, Int>,
		?topLevelMasks:Map<String, Int>
	):Int {
		if (callee == null) {
			return 0;
		}
		var typeMask = resolveInoutMaskFromType(callee.ty);
		if (typeMask != 0) {
			return typeMask;
		}
		var ownerFull:Null<String> = null;
		var methodName:Null<String> = null;
		var isStaticCall = false;
		switch (callee.kind) {
			case ELocal(v):
				if (localClosureMasks != null && localClosureMasks.exists(v.id)) {
					return localClosureMasks.get(v.id);
				}
				var vMask = resolveInoutMaskFromType(v.ty);
				if (vMask != 0) {
					return vMask;
				}
				if (topLevelMasks != null) {
					if (topLevelMasks.exists(v.name)) {
						return topLevelMasks.get(v.name);
					}
					var sn = RustImports.toSnakeCase(v.name);
					if (topLevelMasks.exists(sn)) {
						return topLevelMasks.get(sn);
					}
				}
				return 0;
			case EField(target, fName, isStatic):
				methodName = fName;
				isStaticCall = isStatic;
				if (isStatic) {
					ownerFull = switch (target.kind) {
						case ETypeExpr(fn): fn;
						case _: null;
					};
				} else {
					ownerFull = switch (target.ty) {
						case TClass(fn, _): fn;
						case TInterface(fn, _): fn;
						case TNull(TClass(fn, _)): fn;
						case TNull(TInterface(fn, _)): fn;
						case _: null;
					};
				}
			case _:
				return 0;
		}
		if (view == null || ownerFull == null || methodName == null) {
			return 0;
		}
		var curOwner:Null<String> = ownerFull;
		var depth = 0;
		while (curOwner != null && depth < 16) {
			var cls = view.getClass(curOwner);
			if (cls == null) {
				break;
			}
			var searchFields = isStaticCall ? cls.statics : cls.fields;
			for (f in searchFields) {
				if (f.name == methodName) {
					switch (f.kind) {
						case IFKMethod(fn):
							return buildInoutMaskFromVars(fn.args);
						case _:
					}
				}
			}
			if (isStaticCall) {
				break;
			}
			curOwner = switch (cls.superClass) {
				case TClass(sfn, _): sfn;
				case _: null;
			};
			depth = depth + 1;
		}
		return 0;
	}

	static function applyInoutCallMask(
		callExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		inoutMask:Int
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (callExpr.kind) {
			case EBlockExpr(stmts, tail) if (tail != null):
				var newStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (st in stmts) {
					switch (st) {
						case SLocal(lName, lTy, lMut, lInit, lSp)
							if (lInit != null && StringTools.startsWith(lName, "__arg")):
							var idxStr = lName.substr("__arg".length);
							var idx = Std.parseInt(idxStr);
							if (idx != null && idx >= 0 && idx < 31 && ((inoutMask & (1 << idx)) != 0)) {
								var wrapped = switch (lInit.kind) {
									case EExt(REDeref(inner)): inner;
									case EExt(RERef(true, _)): lInit;
									case _:
										var alreadyMutRef = switch (lInit.ty) {
											case TTyExt(RTRef(true, _, _)): true;
											case _: false;
										};
										alreadyMutRef ? lInit : CoreAst.mkExpr(EExt(RERef(true, lInit)), TTyExt(RTRef(true, null, lInit.ty)), lInit.span);
								};
								newStmts.push(SLocal(lName, wrapped.ty, lMut, wrapped, lSp));
							} else {
								newStmts.push(st);
							}
						case _:
							newStmts.push(st);
					}
				}
				CoreAst.mkExpr(EBlockExpr(newStmts, tail), callExpr.ty, callExpr.span);
			case ECall(target, args):
				var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var i = 0;
				while (i < args.length) {
					var a = args[i];
					if (i < 31 && ((inoutMask & (1 << i)) != 0)) {
						switch (a.kind) {
							case EExt(REDeref(inner)):
								newArgs.push(inner);
							case EExt(RERef(true, _)):
								newArgs.push(a);
							case _:
								var alreadyMutRef = switch (a.ty) {
									case TTyExt(RTRef(true, _, _)): true;
									case _: false;
								};
								newArgs.push(alreadyMutRef ? a : CoreAst.mkExpr(EExt(RERef(true, a)), TTyExt(RTRef(true, null, a.ty)), a.span));
						}
					} else {
						newArgs.push(a);
					}
					i = i + 1;
				}
				CoreAst.mkExpr(ECall(target, newArgs), callExpr.ty, callExpr.span);
			case _:
				callExpr;
		};
	}

	static function collectMutatingTraitMethods(view:IrView):Array<String> {
		var out:Array<String> = [];
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.interfaces.length == 0) {
							continue;
						}
						for (f in cls.fields) {
							switch (f.kind) {
								case IFKMethod(fn):
									if (fn.body != null && exprMutatesThis(fn.body)) {
										for (ifaceTy in cls.interfaces) {
											var ifaceFull = switch (ifaceTy) {
												case TInterface(fullName, _) | TClass(fullName, _): fullName;
												case _: "";
											};
											if (ifaceFull.length > 0) {
												var key = ifaceFull + "::" + f.name;
												if (out.indexOf(key) < 0) {
													out.push(key);
												}
											}
										}
									}
								case _:
							}
						}
					case _:
				}
			}
		}
		return out;
	}

	static function isThisRootedLValue(e:IrExpr):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EConst(ICThis): true;
			case ELocal(v): v.name == "this" || v.name == "self";
			case EField(target, _, false): isThisRootedLValue(target);
			case EArray(target, _): isThisRootedLValue(target);
			case ECast(inner, _, _) | EMeta(_, inner): isThisRootedLValue(inner);
			case _: false;
		};
	}

	static function exprMutatesThis(e:IrExpr):Bool {
		if (e == null) {
			return false;
		}
		return switch (e.kind) {
			case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
				var writesThis = switch (lhs.kind) {
					case EField(target, _, false) | EArray(target, _):
						isThisRootedLValue(target);
					case _: false;
				};
				writesThis || exprMutatesThis(lhs) || exprMutatesThis(rhs);
			case EBinOp(_, lhs, rhs): exprMutatesThis(lhs) || exprMutatesThis(rhs);
			case EUnOp(UOIncrement | UODecrement, _, operand):
				isThisRootedLValue(operand) || exprMutatesThis(operand);
			case EUnOp(_, _, operand): exprMutatesThis(operand);
			case EBlock(stmts):
				for (s in stmts) {
					if (exprMutatesThis(s)) return true;
				}
				false;
			case EIf(cond, eThen, eElse):
				exprMutatesThis(cond) || exprMutatesThis(eThen) || (eElse != null && exprMutatesThis(eElse));
			case EWhile(cond, body, _):
				exprMutatesThis(cond) || exprMutatesThis(body);
			case ERangeFor(_, startE, endE, body):
				exprMutatesThis(startE) || exprMutatesThis(endE) || exprMutatesThis(body);
			case ESwitch(subj, cases, def, _):
				if (exprMutatesThis(subj)) return true;
				for (c in cases) {
					if (exprMutatesThis(c.body)) return true;
				}
				def != null && exprMutatesThis(def);
			case ETry(body, catches):
				if (exprMutatesThis(body)) return true;
				for (c in catches) {
					if (exprMutatesThis(c.body)) return true;
				}
				false;
			case EVar(_, init): init != null && exprMutatesThis(init);
			case EReturn(val) | EThrow(val): val != null && exprMutatesThis(val);
			case EMeta(_, inner) | ECast(inner, _, _) | EField(inner, _, _): exprMutatesThis(inner);
			case EArray(target, index): exprMutatesThis(target) || exprMutatesThis(index);
			case ECall(callee, args):
				var mutCallOnThis = switch (callee.kind) {
					case EField(target, fName, false):
						var isMut = fName == "push" || fName == "pop" || fName == "shift" || fName == "unshift" || fName == "splice" || fName == "insert" || fName == "remove" || fName == "sort" || fName == "reverse" || fName == "set" || fName == "clear" || fName == "add" || fName == "delete";
						isMut && isThisRootedLValue(target);
					case _: false;
				};
				if (mutCallOnThis || exprMutatesThis(callee)) return true;
				for (a in args) {
					if (exprMutatesThis(a)) return true;
				}
				false;
			case _: false;
		};
	}

	static function isOrdIrType(ty:IrType, view:IrView, visiting:Array<String>):Bool {
		return switch (ty) {
			case TInt(_) | TBool | TString: true;
			case TNull(inner): isOrdIrType(inner, view, visiting);
			case TAbstract(fullName, params, underlying):
				if ((fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray" || fullName == "haxe.ds.ReadOnlyArray") && params.length == 1) {
					isOrdIrType(params[0], view, visiting);
				} else if (params.length == 0) {
					isOrdIrType(underlying, view, visiting);
				} else {
					false;
				}
			case TTypedef(_, _, params, target):
				params.length == 0 && isOrdIrType(target, view, visiting);
			case TAnon(_, anonFields):
				var aOrd = anonFields.length > 0;
				for (af in anonFields) {
					if (!isOrdIrType(af.ty, view, visiting)) {
						aOrd = false;
						break;
					}
				}
				aOrd;
			case TClass(fullName, params):
				if ((fullName == "Array" || fullName == "std.Array" || fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray" || fullName == "haxe.ds.ReadOnlyArray") && params.length == 1) {
					isOrdIrType(params[0], view, visiting);
				} else if (params.length > 0 || visiting.indexOf(fullName) >= 0) {
					false;
				} else if (fullName == "String" || fullName == "std.String" || fullName == "std.UString" || fullName == "UString" || fullName == "Decimal128" || fullName == "std.Decimal128" || fullName == "beep.Decimal128" || fullName == "std.decimal.Decimal128" || fullName == "CodePoint" || fullName == "std.unicode.CodePoint" || fullName == "Utf16Offset" || fullName == "std.unicode.Utf16Offset") {
					true;
				} else {
					var cls = view.getClass(fullName);
					if (cls == null || cls.typeParams.length > 0 || (cls.metaFlags & bir.IrTypes.DeclMetaFlags.INTERFACE) != 0 || (cls.metaFlags & bir.IrTypes.DeclMetaFlags.EXTERN) != 0 || cls.superClass != null) {
						false;
					} else {
						var nextVisiting = visiting.copy();
						nextVisiting.push(fullName);
						var allOrd = cls.fields.length > 0;
						var hasVar = false;
						for (f in cls.fields) {
							if (!f.isExtern) {
								switch (f.kind) {
									case IFKVar(_, _):
										hasVar = true;
										if (!isOrdIrType(f.ty, view, nextVisiting)) {
											allOrd = false;
											break;
										}
									case IFKMethod(_):
								}
							}
						}
						hasVar && allOrd;
					}
				}
			case TEnum(fullName, params):
				if (params.length > 0 || visiting.indexOf(fullName) >= 0) {
					false;
				} else {
					var en = view.getEnum(fullName);
					if (en == null || en.ctors.length == 0 || en.typeParams.length > 0) {
						false;
					} else {
						var plain = true;
						for (c in en.ctors) {
							if (c.args.length > 0) {
								plain = false;
								break;
							}
						}
						plain;
					}
				}
			case _: false;
		};
	}

	static function isSortedMapTypeName(fullName:String):Bool {
		return fullName == "std.SortedMap"
			|| fullName == "SortedMap"
			|| fullName == "runtime.SortedMapTable"
			|| fullName == "SortedMapTable"
			|| StringTools.endsWith(fullName, ".SortedMapTable");
	}

	static function isSortedSetTypeName(fullName:String):Bool {
		return fullName == "std.SortedSet"
			|| fullName == "SortedSet"
			|| fullName == "runtime.SortedSetTable"
			|| fullName == "SortedSetTable"
			|| StringTools.endsWith(fullName, ".SortedSetTable");
	}

	static function isHashWithFloatBitsIrType(ty:IrType, view:IrView, visiting:Array<String>):Bool {
		return switch (ty) {
			case TInt(_) | TFloat(_) | TBool | TString: true;
			case TNull(inner): isHashWithFloatBitsIrType(inner, view, visiting);
			case TAbstract(fullName, params, underlying):
				if ((fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray" || fullName == "haxe.ds.ReadOnlyArray") && params.length == 1) {
					isHashWithFloatBitsIrType(params[0], view, visiting);
				} else if (isSortedMapTypeName(fullName) && params.length == 2) {
					isOrdIrType(params[0], view, visiting) && (isOrdIrType(params[1], view, visiting) || switch (params[1]) {
						case TClass(vName, vParams) if (isSortedSetTypeName(vName) && vParams.length == 1):
							isOrdIrType(vParams[0], view, visiting);
						case _: false;
					});
				} else if (isSortedSetTypeName(fullName) && params.length == 1) {
					isOrdIrType(params[0], view, visiting);
				} else if (params.length == 0) {
					isHashWithFloatBitsIrType(underlying, view, visiting);
				} else {
					false;
				}
			case TTypedef(_, _, params, target):
				params.length == 0 && isHashWithFloatBitsIrType(target, view, visiting);
			case TClass(fullName, params):
				if ((fullName == "Array" || fullName == "std.Array" || fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray" || fullName == "haxe.ds.ReadOnlyArray") && params.length == 1) {
					isHashWithFloatBitsIrType(params[0], view, visiting);
				} else if (isSortedMapTypeName(fullName) && params.length == 2) {
					isOrdIrType(params[0], view, visiting) && (isOrdIrType(params[1], view, visiting) || switch (params[1]) {
						case TClass(vName, vParams) if (isSortedSetTypeName(vName) && vParams.length == 1):
							isOrdIrType(vParams[0], view, visiting);
						case _: false;
					});
				} else if (isSortedSetTypeName(fullName) && params.length == 1) {
					isOrdIrType(params[0], view, visiting);
				} else if (params.length > 0 || visiting.indexOf(fullName) >= 0) {
					false;
				} else if (fullName == "String" || fullName == "std.String" || fullName == "std.UString" || fullName == "UString" || fullName == "Decimal128" || fullName == "std.Decimal128" || fullName == "beep.Decimal128" || fullName == "std.decimal.Decimal128" || fullName == "CodePoint" || fullName == "std.unicode.CodePoint" || fullName == "Utf16Offset" || fullName == "std.unicode.Utf16Offset") {
					true;
				} else {
					var cls = view.getClass(fullName);
					if (cls == null || cls.typeParams.length > 0 || (cls.metaFlags & bir.IrTypes.DeclMetaFlags.INTERFACE) != 0 || (cls.metaFlags & bir.IrTypes.DeclMetaFlags.EXTERN) != 0 || cls.superClass != null) {
						false;
					} else {
						var nextVisiting = visiting.copy();
						nextVisiting.push(fullName);
						var allHash = cls.fields.length > 0;
						var hasVar = false;
						for (f in cls.fields) {
							if (!f.isExtern) {
								switch (f.kind) {
									case IFKVar(_, _) if (!RustLowerDecl.isPureComputedProperty(cls, f)):
										hasVar = true;
										if (!isHashWithFloatBitsIrType(f.ty, view, nextVisiting)) {
											allHash = false;
											break;
										}
									case _:
								}
							}
						}
						hasVar && allHash;
					}
				}
			case TEnum(fullName, params):
				if (params.length > 0 || visiting.indexOf(fullName) >= 0) {
					false;
				} else {
					var en = view.getEnum(fullName);
					if (en == null || en.ctors.length == 0 || en.typeParams.length > 0) {
						false;
					} else {
						var plain = true;
						for (c in en.ctors) {
							if (c.args.length > 0) {
								plain = false;
								break;
							}
						}
						plain;
					}
				}
			case _: false;
		};
	}

	static function resolveHashFieldIrType(ty:IrType, lowerTypeFn:IrType->TType<RustTyExt>):TType<RustTyExt> {
		return switch (ty) {
			case TFloat(bits): lowerTypeFn(TFloat(bits));
			case TNull(inner): TTyNullable(resolveHashFieldIrType(inner, lowerTypeFn));
			case TAbstract(fullName, params, underlying):
				if ((fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray" || fullName == "haxe.ds.ReadOnlyArray") && params.length == 1) {
					TTyArray(resolveHashFieldIrType(params[0], lowerTypeFn), true);
				} else if (params.length == 0) {
					resolveHashFieldIrType(underlying, lowerTypeFn);
				} else {
					lowerTypeFn(ty);
				}
			case TTypedef(_, _, params, target):
				params.length == 0 ? resolveHashFieldIrType(target, lowerTypeFn) : lowerTypeFn(ty);
			case TClass(fullName, params) if ((fullName == "Array" || fullName == "std.Array" || fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray" || fullName == "haxe.ds.ReadOnlyArray") && params.length == 1):
				TTyArray(resolveHashFieldIrType(params[0], lowerTypeFn), fullName != "Array" && fullName != "std.Array");
			case _: lowerTypeFn(ty);
		};
	}

	static function collectMutableStaticVars(view:IrView):Map<String, String> {
		var out = new Map<String, String>();
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						for (sf in cls.statics) {
							switch (sf.kind) {
								case IFKVar(isFinal, isConst):
									if (!sf.isFinal && !sf.isInline && !isFinal && !isConst) {
										var canonKey = cls.fullName + "::" + sf.name;
										var emitKey = RustImports.toScreamingSnakeCase(cls.name) + "_" + RustImports.toScreamingSnakeCase(sf.name);
										out.set(canonKey, emitKey);
									}
								case IFKMethod(_):
							}
						}
					case _:
				}
			}
		}
		return out;
	}

	static function isPureComputedFieldRead(targetTy:IrType, fieldName:String, view:IrView):Bool {
		var fullName = switch (targetTy) {
			case TClass(name, _): name;
			case _: return false;
		};
		var cls = view.getClass(fullName);
		if (cls == null) {
			return false;
		}
		for (f in cls.fields) {
			if (!f.isExtern && f.name == fieldName) {
				switch (f.kind) {
					case IFKVar(_, _):
						return RustLowerDecl.isPureComputedProperty(cls, f);
					case IFKMethod(_):
						return false;
				}
			}
		}
		return false;
	}

	static function resolveMutableStaticKey(expr:IrExpr, mutableStatics:Map<String, String>):Null<String> {
		return switch (expr.kind) {
			case EField(target, fieldName, true):
				var fullOwner = switch (target.kind) {
					case ETypeExpr(fullName): fullName;
					case _: "";
				};
				if (fullOwner.length > 0) {
					mutableStatics.get(fullOwner + "::" + fieldName);
				} else {
					null;
				}
			case _:
				null;
		};
	}

	static function tryLowerEnumCtorCall(
		callee:IrExpr,
		args:Array<IrExpr>,
		resultTy:IrType,
		span:IrSpan,
		view:IrView,
		typeLowerer:RustLowerType,
		lowerExprFn:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerTypeFn:Null<IrType>->TType<RustTyExt>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var enumFull = "";
		var ctorName = "";
		switch (callee.kind) {
			case EField(target, fieldName, _):
				switch (target.kind) {
					case ETypeExpr(fullName):
						enumFull = fullName;
						ctorName = fieldName;
					case _:
						return null;
				}
			case _:
				return null;
		}
		if (RustLowerType.isStdResultEnum(enumFull)) {
			return null;
		}
		var en = view.getEnum(enumFull);
		if (en == null) {
			return null;
		}
		var matchedCtor = null;
		for (c in en.ctors) {
			if (c.name == ctorName) {
				matchedCtor = c;
				break;
			}
		}
		if (matchedCtor == null) {
			return null;
		}
		var fields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
		var i = 0;
		while (i < args.length) {
			var fName = i < matchedCtor.args.length ? RustImports.toSnakeCase(matchedCtor.args[i].name) : ("p" + Std.string(i));
			var valExpr = lowerExprFn(args[i]);
			if (i < matchedCtor.args.length) {
				var ctorTy = lowerTypeFn(matchedCtor.args[i].ty);
				var ctorIsOpt = switch (ctorTy) { case TTyNullable(_): true; case _: false; };
				var valIsOpt = valExpr.ty != null && switch (valExpr.ty) { case TTyNullable(_): true; case _: false; };
				var isNoneLit = switch (valExpr.kind) {
					case ELit(TLNull): true;
					case ECall(TCTFreeFunc("None", _), []): true;
					case EIdent("None"): true;
					case _: false;
				};
				var isAlreadySome = switch (valExpr.kind) {
					case ECall(TCTFreeFunc("Some", _), _): true;
					case EExt(REPathCall(["Option", "Some"], _)): true;
					case _: false;
				};
				if (ctorIsOpt && !valIsOpt && !isNoneLit && !isAlreadySome) {
					valExpr = CoreAst.mkExpr(
						ECall(TCTFreeFunc("Some", null), [valExpr]),
						ctorTy,
						args[i].span
					);
				}
			}
			var isRecursive = i < matchedCtor.args.length && typeLowerer.needsRcBox(matchedCtor.args[i].ty, en);
			if (isRecursive) {
				valExpr = CoreAst.mkExpr(EExt(REBoxNew(valExpr)), TTyExt(RTBox(valExpr.ty)), args[i].span);
			}
			fields.push({name: fName, value: valExpr});
			i++;
		}
		var variantPath = RustLowerType.shortNameOf(enumFull) + "::" + ctorName;
		return CoreAst.mkExpr(EExt(REStructLit(variantPath, fields, null)), lowerTypeFn(resultTy), span);
	}

	static function buildParamExtractPattern(
		paramIndex:Int
	):Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i <= paramIndex) {
			out.push(i == paramIndex ? PBind("__p", false) : PWildcard);
			i++;
		}
		return out;
	}

	static function computeImplicitArrayInoutMask(func:bir.IrAst.IrFunc):Int {
		if (func == null || func.body == null) return 0;
		var mask = 0;
		var i = 0;
		while (i < func.args.length && i < 31) {
			var a = func.args[i];
			var isArr = switch (a.ty) {
				case TClass(fn, _) if (fn == "Array" || fn == "std.Array"): true;
				case _: false;
			};
			if (isArr && !a.isInout && irExprDirectlyMutatesArrayVar(func.body, a.id)) {
				mask = mask | (1 << i);
			}
			i = i + 1;
		}
		return mask;
	}

	static function irExprDirectlyMutatesArrayVar(expr:IrExpr, varId:Int):Bool {
		if (expr == null) return false;
		return switch (expr.kind) {
			case EFunction(func):
				func != null && func.body != null && irExprDirectlyMutatesArrayVar(func.body, varId);
			case ECall(callee, args):
				var hit = switch (callee.kind) {
					case EField(target, fName, false):
						var isMutMethod = fName == "push" || fName == "pop" || fName == "shift" || fName == "unshift" || fName == "splice" || fName == "insert" || fName == "remove" || fName == "sort" || fName == "reverse";
						isMutMethod && switch (target.kind) {
							case ELocal(v): v.id == varId;
							case _: false;
						};
					case _: false;
				};
				if (hit) {
					true;
				} else if (irExprDirectlyMutatesArrayVar(callee, varId)) {
					true;
				} else {
					var found = false;
					for (a in args) {
						if (irExprDirectlyMutatesArrayVar(a, varId)) { found = true; break; }
					}
					found;
				}
			case EBlock(stmts):
				var found = false;
				for (s in stmts) {
					if (irExprDirectlyMutatesArrayVar(s, varId)) { found = true; break; }
				}
				found;
			case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
				var lhsHit = switch (lhs.kind) {
					case EArray(arr, _):
						switch (arr.kind) {
							case ELocal(v): v.id == varId;
							case _: false;
						};
					case _: false;
				};
				lhsHit || irExprDirectlyMutatesArrayVar(lhs, varId) || irExprDirectlyMutatesArrayVar(rhs, varId);
			case EBinOp(_, lhs, rhs):
				irExprDirectlyMutatesArrayVar(lhs, varId) || irExprDirectlyMutatesArrayVar(rhs, varId);
			case EUnOp(_, _, operand):
				irExprDirectlyMutatesArrayVar(operand, varId);
			case EIf(cond, thenB, elseB):
				irExprDirectlyMutatesArrayVar(cond, varId) || irExprDirectlyMutatesArrayVar(thenB, varId) || (elseB != null && irExprDirectlyMutatesArrayVar(elseB, varId));
			case EWhile(cond, body, _):
				irExprDirectlyMutatesArrayVar(cond, varId) || irExprDirectlyMutatesArrayVar(body, varId);
			case ERangeFor(_, startE, endE, body):
				irExprDirectlyMutatesArrayVar(startE, varId) || irExprDirectlyMutatesArrayVar(endE, varId) || irExprDirectlyMutatesArrayVar(body, varId);
			case ESwitch(subj, cases, def, _):
				if (irExprDirectlyMutatesArrayVar(subj, varId)) return true;
				for (c in cases) {
					if (irExprDirectlyMutatesArrayVar(c.body, varId)) return true;
				}
				def != null && irExprDirectlyMutatesArrayVar(def, varId);
			case ETry(body, catches):
				if (irExprDirectlyMutatesArrayVar(body, varId)) return true;
				for (c in catches) {
					if (irExprDirectlyMutatesArrayVar(c.body, varId)) return true;
				}
				false;
			case ECast(inner, _, _) | EMeta(_, inner) | EField(inner, _, _):
				irExprDirectlyMutatesArrayVar(inner, varId);
			case EArray(target, index):
				irExprDirectlyMutatesArrayVar(target, varId) || irExprDirectlyMutatesArrayVar(index, varId);
			case ENew(_, _, args):
				var found = false;
				for (a in args) {
					if (irExprDirectlyMutatesArrayVar(a, varId)) { found = true; break; }
				}
				found;
			case EArrayDecl(elements):
				var found = false;
				for (el in elements) {
					if (irExprDirectlyMutatesArrayVar(el, varId)) { found = true; break; }
				}
				found;
			case EObjectDecl(_, fields):
				var found = false;
				for (f in fields) {
					if (irExprDirectlyMutatesArrayVar(f.expr, varId)) { found = true; break; }
				}
				found;
			case EVar(_, init):
				init != null && irExprDirectlyMutatesArrayVar(init, varId);
			case EReturn(val) | EThrow(val):
				val != null && irExprDirectlyMutatesArrayVar(val, varId);
			case _:
				false;
		};
	}
}

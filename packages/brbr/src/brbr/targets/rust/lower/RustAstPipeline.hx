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
import brbr.targets.rust.passes.RustBorrowRewritePass;
import brbr.targets.rust.passes.RustCloneElidePass;
import brbr.targets.rust.passes.RustConstPromotePass;
import brbr.targets.rust.passes.RustMutInferPass;
import brbr.targets.rust.passes.RustVecOptPass;

/**
 * End-to-end Rust Target AST pipeline connecting all five lowering modules,
 * all five AST transform passes, and `RustPrinterDecl.printModule`.
 */
class RustAstPipeline {
	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (mod in view.program.modules) {
			files.push(lowerModule(mod, view, ownership, plan));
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
		plan:EmitPlan
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var ctx = buildDeclCtx(view, ownership);
		return RustLowerDecl.lowerModuleWithPlan(mod, plan, ctx);
	}

	public static function optimizeProgram(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var p = RustMutInferPass.run(prog);
		p = RustBorrowRewritePass.run(p);
		p = RustCloneElidePass.run(p);
		p = RustVecOptPass.run(p);
		p = RustConstPromotePass.run(p);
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
		return f;
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):String {
		var lowered = lowerModule(mod, view, ownership, plan);
		var optimized = optimizeFile(lowered);
		return RustPrinterDecl.printFile(optimized);
	}

	public static function buildDeclCtx(
		view:IrView,
		ownership:SymbolOwnershipTable
	):RustLowerDeclCtx {
		var typeLowerer = new RustLowerType(view, ownership);
		var lowerTypeFn:Null<IrType>->TType<RustTyExt> = function(t:Null<IrType>):TType<RustTyExt> {
			return typeLowerer.lowerType(t, false);
		};
		var lowerExprFn:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt> = null;
		var lowerPatternFn:IrExpr->TPattern<RustStmtExt, RustExprExt, RustTyExt> = null;

		var controlCb:RustControlCallbacks = {
			lowerExpr: function(e:IrExpr):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
				return lowerExprFn(e);
			},
			lowerType: lowerTypeFn,
			lowerPattern: function(e:IrExpr):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
				return lowerPatternFn(e);
			}
		};

		lowerPatternFn = function(e:IrExpr):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (e.kind) {
				case EConst(c):
					PLit(RustLowerLitAndOp.lowerConst(c, e.ty, e.floatRole, e.span, lowerTypeFn));
				case ELocal(v):
					PBind(v.name, v.isMutable);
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
				case EConst(c):
					RustLowerLitAndOp.lowerConst(c, e.ty, e.floatRole, e.span, lowerTypeFn);
				case ELocal(v):
					CoreAst.mkExpr(EIdent(v.name), lowerTypeFn(e.ty), e.span);
				case EArray(target, index):
					RustLowerCallAndHost.lowerArrayAccess(target, index, e.ty, e.span, lowerExprFn, lowerTypeFn);
				case EBinOp(op, lhs, rhs):
					RustLowerLitAndOp.lowerBinOp(op, lhs, rhs, e.ty, e.span, lowerExprFn, lowerTypeFn);
				case EUnOp(op, isPostfix, operand):
					RustLowerLitAndOp.lowerUnOp(op, isPostfix, operand, e.ty, e.span, lowerExprFn, lowerTypeFn);
				case EField(target, fieldName, isStatic):
					RustLowerCallAndHost.lowerField(target, fieldName, isStatic, e.ty, e.span, lowerExprFn, lowerTypeFn, ownership);
				case ETypeExpr(fullName):
					CoreAst.mkExpr(EIdent(RustLowerType.shortNameOf(fullName)), lowerTypeFn(e.ty), e.span);
				case ECall(callee, args):
					RustLowerCallAndHost.lowerCall(callee, args, e.ty, e.span, lowerExprFn, lowerTypeFn, ownership);
				case ENew(classFullName, typeParams, args):
					RustLowerCallAndHost.lowerNew(classFullName, typeParams, args, e.ty, e.span, lowerExprFn, lowerTypeFn, ownership);
				case EFunction(func):
					var params:Array<TParam<RustTyExt>> = [];
					for (a in func.args) {
						params.push({
							name: a.name,
							label: null,
							ty: lowerTypeFn(a.ty),
							isMutable: a.isMutable,
							isOptional: false,
							isInout: a.isInout,
							span: a.span
						});
					}
					var retTy = lowerTypeFn(func.retTy);
					var bodyStmts = func.body == null ? [] : RustLowerControl.lowerBlockStmts(func.body, controlCb);
					CoreAst.mkExpr(ELambda(params, retTy, TLBBlock(bodyStmts)), lowerTypeFn(e.ty), e.span);
				case EVar(_, _):
					CoreAst.mkExpr(EBlockExpr([RustLowerControl.lowerStmt(e, controlCb)], null), lowerTypeFn(e.ty), e.span);
				case EBlock(stmts):
					var bStmts = RustLowerControl.lowerBlock(stmts, controlCb);
					CoreAst.mkExpr(EBlockExpr(bStmts, null), lowerTypeFn(e.ty), e.span);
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
				case EMeta(_meta, inner):
					lowerExprFn(inner);
				case EEnumIndex(inner):
					CoreAst.mkExpr(
						ECall(TCTStaticMethod("std::mem", "discriminant"), [CoreAst.mkExpr(EExt(RERef(false, lowerExprFn(inner))), lowerTypeFn(inner.ty), inner.span)]),
						lowerTypeFn(e.ty),
						e.span
					);
				case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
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

		return {
			lowerType: lowerTypeFn,
			lowerExpr: lowerExprFn,
			lowerStmts: lowerStmtsFn,
			ownership: ownership,
			isRecursiveEnumField: isRecursiveEnumFieldFn,
			staticMode: null
		};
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
}

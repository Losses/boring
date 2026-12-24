package brbr.targets.rust.lower;

import bir.IrAst.IrCatch;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrVar;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

typedef RustLowerExprFn = IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>;
typedef RustLowerTypeFn = IrType->TType<RustTyExt>;
typedef RustLowerPatternFn = IrExpr->TPattern<RustStmtExt, RustExprExt, RustTyExt>;

typedef RustControlCallbacks = {
	lowerExpr:RustLowerExprFn,
	lowerType:RustLowerTypeFn,
	lowerPattern:RustLowerPatternFn
}

/**
 * Lowers structured BIR control-flow expressions and statements into Rust
 * Target AST statement and expression nodes. Uses injected callbacks to avoid
 * circular dependencies with other Rust lowering modules.
 */
class RustLowerControl {
	public static function lowerStmt(
		expr:IrExpr,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (expr.kind) {
			case EBlock(stmts):
				SBlock(lowerBlock(stmts, cb), expr.span);
			case EVar(v, init):
				lowerVar(v, init, expr.span, cb);
			case EIf(cond, thenBranch, elseBranch):
				lowerIfStmt(cond, thenBranch, elseBranch, expr.span, cb);
			case EWhile(cond, body, isDoWhile):
				lowerWhile(cond, body, isDoWhile, expr.span, cb);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				lowerRangeFor(iterVar, startExpr, endExpr, body, expr.span, cb);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				lowerSwitchStmt(subject, cases, defaultBody, isExhaustive, expr.span, cb);
			case ETry(body, catches):
				lowerTry(body, catches, expr.span, cb);
			case EThrow(value):
				SThrow(cb.lowerExpr(value), expr.span);
			case EReturn(value):
				SReturn(value != null ? cb.lowerExpr(value) : null, expr.span);
			case EBreak:
				SBreak(expr.span);
			case EContinue:
				SContinue(expr.span);
			case EMeta(_, inner):
				lowerStmt(inner, cb);
			case _:
				SExpr(cb.lowerExpr(expr), expr.span);
		};
	}

	public static function lowerBlockStmts(
		expr:IrExpr,
		cb:RustControlCallbacks
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (expr.kind) {
			case EBlock(stmts):
				lowerBlock(stmts, cb);
			case EMeta(_, inner):
				lowerBlockStmts(inner, cb);
			case _:
				[lowerStmt(expr, cb)];
		};
	}

	public static function lowerBlock(
		stmts:Array<IrExpr>,
		cb:RustControlCallbacks
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
		for (stmt in stmts) {
			out.push(lowerStmt(stmt, cb));
		}
		return out;
	}

	public static function lowerVar(
		v:IrVar,
		init:Null<IrExpr>,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var loweredTy:Null<TType<RustTyExt>> = cb.lowerType(v.ty);
		var loweredInit:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = init != null ? cb.lowerExpr(init) : null;
		// Default conservatively to immutable unless explicitly mutable in BIR;
		// RustMutInferPass refines mutability across assignments and borrows.
		var mutability:TMutability = v.isMutable ? TMVar : TMLet;
		return SLocal(v.name, loweredTy, mutability, loweredInit, span);
	}

	public static function lowerIfStmt(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var loweredCond = cb.lowerExpr(cond);
		var thenStmts = lowerBlockStmts(thenBranch, cb);
		var elseStmts:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = elseBranch != null
			? lowerBlockStmts(elseBranch, cb)
			: null;
		return SIf(loweredCond, thenStmts, elseStmts, span);
	}

	public static function lowerIfExpr(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		resultTy:IrType,
		span:IrSpan,
		cb:RustControlCallbacks
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var loweredCond = cb.lowerExpr(cond);
		var loweredThen = branchToExpr(thenBranch, cb);
		var loweredElse:TExpr<RustStmtExt, RustExprExt, RustTyExt> = elseBranch != null
			? branchToExpr(elseBranch, cb)
			: CoreAst.mkExpr(ETupleLit([]), CoreAst.unitType(), span);
		var ty = cb.lowerType(resultTy);
		return CoreAst.mkExpr(EExt(REIfExpr(loweredCond, loweredThen, loweredElse)), ty, span);
	}

	public static function lowerWhile(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var bodyStmts = lowerBlockStmts(body, cb);
		if (isDoWhile) {
			return SDoWhile(bodyStmts, cb.lowerExpr(cond), span);
		}
		switch (cond.kind) {
			case EConst(ICBool(true)):
				return SExt(RSLoop(bodyStmts));
			case _:
		}
		return SWhile(cb.lowerExpr(cond), bodyStmts, span);
	}

	public static function lowerRangeFor(
		iterVar:IrVar,
		startExpr:IrExpr,
		endExpr:IrExpr,
		body:IrExpr,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var start = cb.lowerExpr(startExpr);
		var end = cb.lowerExpr(endExpr);
		var bodyStmts = lowerBlockStmts(body, cb);
		return SForRange(iterVar.name, start, end, false, bodyStmts, span);
	}

	public static function lowerIterFor(
		itemName:String,
		iterExpr:IrExpr,
		body:IrExpr,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var iter = cb.lowerExpr(iterExpr);
		var bodyStmts = lowerBlockStmts(body, cb);
		return SForIter(itemName, iter, bodyStmts, span);
	}

	public static function lowerSwitchStmt(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		_isExhaustive:Bool,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var loweredSubj = cb.lowerExpr(subject);
		var arms = new Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>>();
		for (c in cases) {
			var pat = lowerCasePattern(c.values, cb);
			var bodyStmts = lowerBlockStmts(c.body, cb);
			arms.push({
				pattern: pat,
				guard: null,
				body: bodyStmts
			});
		}
		var defaultArm:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = defaultBody != null
			? lowerBlockStmts(defaultBody, cb)
			: null;
		return SSwitch(loweredSubj, arms, defaultArm, span);
	}

	public static function lowerSwitchExpr(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		resultTy:IrType,
		span:IrSpan,
		cb:RustControlCallbacks
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var loweredSubj = cb.lowerExpr(subject);
		var arms = new Array<{
			pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
			guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
			value:TExpr<RustStmtExt, RustExprExt, RustTyExt>
		}>();
		for (c in cases) {
			arms.push({
				pat: lowerCasePattern(c.values, cb),
				guard: null,
				value: branchToExpr(c.body, cb)
			});
		}
		if (defaultBody != null) {
			arms.push({
				pat: PWildcard,
				guard: null,
				value: branchToExpr(defaultBody, cb)
			});
		}
		return CoreAst.mkExpr(EExt(REMatchArm(loweredSubj, arms)), cb.lowerType(resultTy), span);
	}

	public static function lowerTry(
		body:IrExpr,
		catches:Array<IrCatch>,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var tryBody = lowerBlockStmts(body, cb);
		if (catches.length == 0) {
			return SBlock(tryBody, span);
		}
		var first = catches[0];
		if (catches.length == 1) {
			var catchTy = cb.lowerType(first.local.ty);
			var catchBody = lowerBlockStmts(first.body, cb);
			return STryCatch(tryBody, first.local.name, catchTy, catchBody, null, span);
		}
		// Multiple catch clauses: bind the error once and dispatch in order.
		var errName = "__err";
		var catchStmts = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
		for (c in catches) {
			var cBody = lowerBlockStmts(c.body, cb);
			var cTy = cb.lowerType(c.local.ty);
			var binding = SLocal(c.local.name, cTy, c.local.isMutable ? TMVar : TMLet, CoreAst.mkExpr(EIdent(errName), cTy, c.span), c.span);
			var wrapped = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
			wrapped.push(binding);
			for (st in cBody) {
				wrapped.push(st);
			}
			catchStmts.push(SBlock(wrapped, c.span));
		}
		return STryCatch(tryBody, errName, null, catchStmts, null, span);
	}

	public static function lowerFunction(
		func:IrFunc,
		resultTy:IrType,
		span:IrSpan,
		cb:RustControlCallbacks,
		?isMove:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var params = new Array<TParam<RustTyExt>>();
		for (arg in func.args) {
			params.push({
				name: arg.name,
				label: null,
				ty: cb.lowerType(arg.ty),
				isMutable: arg.isMutable,
				isOptional: false,
				isInout: arg.isInout,
				span: arg.span
			});
		}
		var retTy = cb.lowerType(func.retTy);
		var bodyStmts = func.body != null ? lowerBlockStmts(func.body, cb) : [];
		var fnTy = cb.lowerType(resultTy);
		if (isMove == true) {
			return CoreAst.mkExpr(EExt(REMoveClosure(params, retTy, bodyStmts)), fnTy, span);
		}
		return CoreAst.mkExpr(ELambda(params, retTy, TLBBlock(bodyStmts)), fnTy, span);
	}

	public static function lowerDefaultPattern(
		expr:IrExpr,
		cb:RustControlCallbacks
	):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (expr.kind) {
			case EConst(ICInt(v)):
				PLit(CoreAst.mkExpr(ELit(TLInt(Std.string(v), 32, true)), CoreAst.int32Type(), expr.span));
			case EConst(ICFloat(v)):
				PLit(CoreAst.mkExpr(ELit(TLFloat(v, 64)), CoreAst.floatType(64, FloatRole.FRValue), expr.span));
			case EConst(ICString(v)):
				PLit(CoreAst.mkExpr(ELit(TLString(v)), CoreAst.stringType(), expr.span));
			case EConst(ICBool(v)):
				PLit(CoreAst.mkExpr(ELit(TLBool(v)), CoreAst.boolType(), expr.span));
			case EConst(ICNull):
				PLit(CoreAst.mkExpr(ELit(TLNull), CoreAst.voidType(), expr.span));
			case ELocal(v):
				v.name == "_" ? PWildcard : PBind(v.name, v.isMutable);
			case EField(target, fieldName, _):
				var enumName = extractEnumName(target);
				PEnum(enumName, fieldName, []);
			case ECall(callee, args):
				switch (callee.kind) {
					case EField(target, ctorName, _):
						var enumName = extractEnumName(target);
						var patArgs = new Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>>();
						for (arg in args) {
							patArgs.push(lowerDefaultPattern(arg, cb));
						}
						PEnum(enumName, ctorName, patArgs);
					case _:
						PWildcard;
				}
			case EMeta(_, inner):
				lowerDefaultPattern(inner, cb);
			case _:
				PLit(cb.lowerExpr(expr));
		};
	}

	static function lowerCasePattern(
		values:Array<IrExpr>,
		cb:RustControlCallbacks
	):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
		if (values.length == 0) {
			return PWildcard;
		}
		if (values.length == 1) {
			return cb.lowerPattern(values[0]);
		}
		var pats = new Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>>();
		for (v in values) {
			pats.push(cb.lowerPattern(v));
		}
		return POr(pats);
	}

	static function branchToExpr(
		branch:IrExpr,
		cb:RustControlCallbacks
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (branch.kind) {
			case EBlock(stmts):
				if (stmts.length == 0) {
					CoreAst.mkExpr(ETupleLit([]), CoreAst.unitType(), branch.span);
				} else if (stmts.length == 1) {
					cb.lowerExpr(stmts[0]);
				} else {
					var prefix = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
					for (i in 0...(stmts.length - 1)) {
						prefix.push(lowerStmt(stmts[i], cb));
					}
					var tail = cb.lowerExpr(stmts[stmts.length - 1]);
					CoreAst.mkExpr(EBlockExpr(prefix, tail), cb.lowerType(branch.ty), branch.span);
				}
			case EMeta(_, inner):
				branchToExpr(inner, cb);
			case _:
				cb.lowerExpr(branch);
		};
	}

	static function extractEnumName(target:IrExpr):String {
		return switch (target.kind) {
			case ETypeExpr(fullName): fullName;
			case ELocal(v): v.name;
			case _: "";
		};
	}
}

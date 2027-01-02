package brbr.policy;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrExpr;

/**
 * Ordered declaration/assignment fusion record.
 */
typedef VarFusionPlanEntry = {
	declIdx:Int,
	assignIdx:Int,
	varId:Int,
	rhs:IrExpr
}

/**
 * Shared analysis for fusing an uninitialized local (`EVar(v, null)`) with
 * its first subsequent assignment (`EBinOp(BOAssign, ELocal(v), rhs)`).
 * Uses plain Array bookkeeping (zero `haxe.ds.Map`).
 */
class VarFusionPlan {
	/** Build ordered declaration/assignment pairs without mutating `stmts`. */
	public static function plan(stmts:Array<IrExpr>, unwrap:IrExpr->IrExpr):Array<VarFusionPlanEntry> {
		var plans:Array<VarFusionPlanEntry> = [];
		var removed:Array<Int> = [];
		var i = 0;
		while (i < stmts.length) {
			if (containsInt(removed, i)) {
				i = i + 1;
				continue;
			}
			switch (stmts[i].kind) {
				case EVar(v, init) if (init == null):
					var assignIdx = -1;
					var rhs:Null<IrExpr> = null;
					var blocked = false;
					var hasInterveningRead = false;
					var interveningDecls:Array<Int> = [];
					var j = i + 1;
					while (j < stmts.length) {
						if (containsInt(removed, j)) {
							j = j + 1;
							continue;
						}
						var cur = unwrap(stmts[j]);
						var matched = false;
						switch (cur.kind) {
							case EBinOp(BOAssign, lhs, value):
								switch (unwrap(lhs).kind) {
									case ELocal(assigned) if (assigned.id == v.id):
										assignIdx = j;
										rhs = value;
										matched = true;
									case _:
								}
							case _:
						}
						if (matched) {
							break;
						}
						if (stmtBlocksFusion(cur, v.id, unwrap)) {
							blocked = true;
							break;
						}
						if (!hasInterveningRead && stmtReadsStateOrThrows(cur, unwrap)) {
							hasInterveningRead = true;
						}
						switch (cur.kind) {
							case EVar(other, _):
								interveningDecls.push(other.id);
							case _:
						}
						j = j + 1;
					}
					if (!blocked && hasInterveningRead && rhs != null && exprBlocksFusion(rhs, v.id, unwrap)) {
						blocked = true;
					}
					var mentionsIntervening = false;
					if (!blocked && assignIdx != -1 && rhs != null) {
						var k = 0;
						while (k < interveningDecls.length) {
							if (exprMentionsVar(rhs, interveningDecls[k], unwrap)) {
								mentionsIntervening = true;
								break;
							}
							k = k + 1;
						}
					}
					if (!blocked && assignIdx != -1 && rhs != null && !exprMentionsVar(rhs, v.id, unwrap) && !mentionsIntervening) {
						plans.push({
							declIdx: i,
							assignIdx: assignIdx,
							varId: v.id,
							rhs: rhs
						});
						removed.push(assignIdx);
					}
				case _:
			}
			i = i + 1;
		}
		return plans;
	}

	static function stmtBlocksFusion(stmt:IrExpr, varId:Int, unwrap:IrExpr->IrExpr):Bool {
		return switch (unwrap(stmt).kind) {
			case EVar(other, init):
				if (other.id == varId) return true;
				if (init != null && exprBlocksFusion(init, varId, unwrap)) return true;
				false;
			case _:
				exprBlocksFusion(stmt, varId, unwrap);
		};
	}

	static function stmtReadsStateOrThrows(stmt:IrExpr, unwrap:IrExpr->IrExpr):Bool {
		return switch (unwrap(stmt).kind) {
			case EVar(_, init):
				init != null && exprReadsStateOrThrows(init, unwrap);
			case _:
				exprReadsStateOrThrows(stmt, unwrap);
		};
	}

	static function exprReadsStateOrThrows(expr:IrExpr, unwrap:IrExpr->IrExpr):Bool {
		if (expr == null) {
			return false;
		}
		var e = unwrap(expr);
		return switch (e.kind) {
			case EConst(_) | ETypeExpr(_):
				false;
			case ELocal(v):
				v.isCaptured;
			case EField(_, _, _) | EArray(_, _) | EArrayDecl(_) | EObjectDecl(_, _)
				| EEnumIndex(_) | EEnumParameter(_, _, _, _)
				| ECall(_, _) | ENew(_, _, _) | EIf(_, _, _) | ESwitch(_, _, _, _)
				| ETry(_, _) | EWhile(_, _, _) | ERangeFor(_, _, _, _)
				| EReturn(_) | EThrow(_) | EBreak | EContinue
				| EBinOp(BOAssign, _, _) | EBinOp(BOAssignOp(_), _, _)
				| EBinOp(BODiv, _, _) | EBinOp(BOMod, _, _)
				| EUnOp(UOIncrement, _, _) | EUnOp(UODecrement, _, _)
				| EFunction(_):
				true;
			case EBinOp(_, l, r):
				exprReadsStateOrThrows(l, unwrap) || exprReadsStateOrThrows(r, unwrap);
			case EUnOp(_, _, operand):
				exprReadsStateOrThrows(operand, unwrap);
			case ECast(inner, _, _) | EMeta(_, inner):
				exprReadsStateOrThrows(inner, unwrap);
			case EBlock(stmts):
				for (s in stmts) if (stmtReadsStateOrThrows(s, unwrap)) return true;
				false;
			case _:
				true;
		};
	}

	static function exprBlocksFusion(expr:IrExpr, varId:Int, unwrap:IrExpr->IrExpr):Bool {
		if (expr == null) {
			return false;
		}
		var e = unwrap(expr);
		return switch (e.kind) {
			case ELocal(v):
				v.id == varId;
			case EConst(_) | ETypeExpr(_):
				false;
			case ECall(_, _) | ENew(_, _, _) | EIf(_, _, _) | ESwitch(_, _, _, _)
				| ETry(_, _) | EWhile(_, _, _) | ERangeFor(_, _, _, _)
				| EReturn(_) | EThrow(_) | EBreak | EContinue
				| EBinOp(BOAssign, _, _) | EBinOp(BOAssignOp(_), _, _)
				| EUnOp(UOIncrement, _, _) | EUnOp(UODecrement, _, _):
				true;
			case EBinOp(_, l, r):
				exprBlocksFusion(l, varId, unwrap) || exprBlocksFusion(r, varId, unwrap);
			case EUnOp(_, _, operand):
				exprBlocksFusion(operand, varId, unwrap);
			case EField(subj, _, _):
				exprBlocksFusion(subj, varId, unwrap);
			case EArray(subj, idx):
				exprBlocksFusion(subj, varId, unwrap) || exprBlocksFusion(idx, varId, unwrap);
			case EArrayDecl(elems):
				for (el in elems) if (exprBlocksFusion(el, varId, unwrap)) return true;
				false;
			case EObjectDecl(_, fields):
				for (f in fields) if (exprBlocksFusion(f.expr, varId, unwrap)) return true;
				false;
			case ECast(inner, _, _) | EMeta(_, inner):
				exprBlocksFusion(inner, varId, unwrap);
			case EBlock(stmts):
				for (s in stmts) if (stmtBlocksFusion(s, varId, unwrap)) return true;
				false;
			case _:
				true;
		};
	}

	static function exprMentionsVar(expr:IrExpr, varId:Int, unwrap:IrExpr->IrExpr):Bool {
		if (expr == null) {
			return false;
		}
		var e = unwrap(expr);
		return switch (e.kind) {
			case ELocal(v):
				v.id == varId;
			case EConst(_) | ETypeExpr(_) | EBreak | EContinue:
				false;
			case EBinOp(_, l, r):
				exprMentionsVar(l, varId, unwrap) || exprMentionsVar(r, varId, unwrap);
			case EUnOp(_, _, operand):
				exprMentionsVar(operand, varId, unwrap);
			case ECall(c, args):
				if (exprMentionsVar(c, varId, unwrap)) return true;
				for (a in args) if (exprMentionsVar(a, varId, unwrap)) return true;
				false;
			case ENew(_, _, args):
				for (a in args) if (exprMentionsVar(a, varId, unwrap)) return true;
				false;
			case EField(subj, _, _):
				exprMentionsVar(subj, varId, unwrap);
			case EArray(subj, idx):
				exprMentionsVar(subj, varId, unwrap) || exprMentionsVar(idx, varId, unwrap);
			case EArrayDecl(elems):
				for (el in elems) if (exprMentionsVar(el, varId, unwrap)) return true;
				false;
			case EObjectDecl(_, fields):
				for (f in fields) if (exprMentionsVar(f.expr, varId, unwrap)) return true;
				false;
			case EIf(cond, thenB, elseB):
				exprMentionsVar(cond, varId, unwrap)
					|| exprMentionsVar(thenB, varId, unwrap)
					|| (elseB != null && exprMentionsVar(elseB, varId, unwrap));
			case ESwitch(subj, cases, def, _):
				if (exprMentionsVar(subj, varId, unwrap)) return true;
				for (cs in cases) {
					for (cv in cs.values) if (exprMentionsVar(cv, varId, unwrap)) return true;
					if (exprMentionsVar(cs.body, varId, unwrap)) return true;
				}
				def != null && exprMentionsVar(def, varId, unwrap);
			case ETry(body, catches):
				if (exprMentionsVar(body, varId, unwrap)) return true;
				for (ct in catches) {
					if (ct.local.id != varId && exprMentionsVar(ct.body, varId, unwrap)) return true;
				}
				false;
			case EWhile(cond, body, _):
				exprMentionsVar(cond, varId, unwrap) || exprMentionsVar(body, varId, unwrap);
			case ERangeFor(iv, s, en, body):
				exprMentionsVar(s, varId, unwrap)
					|| exprMentionsVar(en, varId, unwrap)
					|| (iv.id != varId && exprMentionsVar(body, varId, unwrap));
			case EVar(_, init):
				init != null && exprMentionsVar(init, varId, unwrap);
			case EReturn(v):
				v != null && exprMentionsVar(v, varId, unwrap);
			case EThrow(v):
				exprMentionsVar(v, varId, unwrap);
			case EBlock(stmts):
				for (s in stmts) if (exprMentionsVar(s, varId, unwrap)) return true;
				false;
			case ECast(inner, _, _) | EMeta(_, inner):
				exprMentionsVar(inner, varId, unwrap);
			case EFunction(fn):
				for (a in fn.args) {
					if (a.defaultExpr != null && exprMentionsVar(a.defaultExpr, varId, unwrap)) return true;
				}
				fn.body != null && exprMentionsVar(fn.body, varId, unwrap);
			case EEnumIndex(inner):
				exprMentionsVar(inner, varId, unwrap);
			case EEnumParameter(target, _, _, _):
				exprMentionsVar(target, varId, unwrap);
			case _:
				true;
		};
	}

	static function containsInt(items:Array<Int>, value:Int):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
}

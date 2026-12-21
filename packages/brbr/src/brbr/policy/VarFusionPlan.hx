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
					var j = i + 1;
					while (j < stmts.length) {
						if (containsInt(removed, j)) {
							j = j + 1;
							continue;
						}
						switch (unwrap(stmts[j]).kind) {
							case EBinOp(BOAssign, lhs, value):
								switch (unwrap(lhs).kind) {
									case ELocal(assigned) if (assigned.id == v.id):
										assignIdx = j;
										rhs = value;
									case _:
								}
							case _:
						}
						if (assignIdx != -1) {
							break;
						}
						j = j + 1;
					}
					if (assignIdx != -1 && rhs != null) {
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

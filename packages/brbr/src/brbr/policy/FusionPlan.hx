package brbr.policy;

import bir.IrAst.IrExpr;
import bir.IrAst.IrVar;
import bir.IrTypes.IrType;

/**
 * One step in a fused fill-loop plan.
 */
enum FusionStep {
	NonStoreBatch(stmts:Array<IrExpr>);
	StoreValue(value:IrExpr);
	PushValue(arg:IrExpr);
}

typedef LoopInterval = {
	index:IrVar,
	start:IrExpr,
	bound:IrExpr,
	body:Array<IrExpr>
}

typedef FusionAlloc = {
	arr:IrVar,
	elem:IrType
}

typedef Plan = {
	arr:IrVar,
	loop:LoopInterval,
	steps:Array<FusionStep>,
	readsIndex:Bool,
	pushFill:Bool
}

/**
 * Shared fill-loop fusion analysis over `bir.IrAst.IrExpr`.
 * Recognizes `var arr = new Array<T>()` whose loop body only stores into
 * `arr[index]` or pushes to `arr`, returning an ordered step list.
 */
class FusionPlan {
	/**
	 * Matches `var arr = new Array<T>()` with zero constructor arguments at `stmts[i]`.
	 */
	public static function allocOf(stmts:Array<IrExpr>, i:Int):Null<FusionAlloc> {
		if (i + 1 >= stmts.length) {
			return null;
		}
		return switch (stmts[i].kind) {
			case EVar(v, init) if (init != null):
				switch (init.kind) {
					case ENew(clsName, typeParams, args) if (args.length == 0 && clsName == "Array" && typeParams.length == 1):
						{arr: v, elem: typeParams[0]};
					case _:
						null;
				}
			case _:
				null;
		};
	}

	/**
	 * Single ordered walk over the loop body producing batched non-store steps
	 * interleaved with the single store or push step.
	 */
	public static function plan(alloc:FusionAlloc, loop:LoopInterval):Null<Plan> {
		var storeValue:Null<IrExpr> = null;
		var pushArg:Null<IrExpr> = null;
		var steps:Array<FusionStep> = [];
		var pending:Array<IrExpr> = [];
		var readsIndex = false;
		var i = 0;
		while (i < loop.body.length) {
			var s = loop.body[i];
			var store = PolicyQueries.indexedStoreOf(s);
			if (store != null) {
				if (store.arr.id == alloc.arr.id && store.idx.id == loop.index.id) {
					if (storeValue != null || pushArg != null || PolicyQueries.mentionsLocal(store.value, alloc.arr)) {
						return null;
					}
					flush(steps, pending);
					steps.push(StoreValue(store.value));
					storeValue = store.value;
					if (PolicyQueries.mentionsLocal(store.value, loop.index)) {
						readsIndex = true;
					}
				} else {
					return null;
				}
				i = i + 1;
				continue;
			}
			var push = PolicyQueries.pushOf(s);
			if (push != null) {
				if (push.arr.id == alloc.arr.id) {
					if (pushArg != null || storeValue != null || PolicyQueries.mentionsLocal(push.arg, alloc.arr)) {
						return null;
					}
					flush(steps, pending);
					steps.push(PushValue(push.arg));
					pushArg = push.arg;
					if (PolicyQueries.mentionsLocal(push.arg, loop.index)) {
						readsIndex = true;
					}
				} else {
					return null;
				}
				i = i + 1;
				continue;
			}
			if (PolicyQueries.mentionsLocal(s, alloc.arr)) {
				return null;
			}
			if (blocksNonStoreBatch(s, loop.index)) {
				return null;
			}
			if (PolicyQueries.mentionsLocal(s, loop.index)) {
				readsIndex = true;
			}
			pending.push(s);
			i = i + 1;
		}
		if (storeValue == null && pushArg == null) {
			return null;
		}
		flush(steps, pending);
		return {
			arr: alloc.arr,
			loop: loop,
			steps: steps,
			readsIndex: readsIndex,
			pushFill: storeValue == null
		};
	}

	static function blocksNonStoreBatch(expr:IrExpr, indexVar:IrVar):Bool {
		if (expr == null) {
			return false;
		}
		return switch (expr.kind) {
			case EContinue | EBreak | EReturn(_) | EThrow(_):
				true;
			case EConst(_) | ELocal(_) | ETypeExpr(_):
				false;
			case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
				isLocalVar(lhs, indexVar) || blocksNonStoreBatch(lhs, indexVar) || blocksNonStoreBatch(rhs, indexVar);
			case EBinOp(_, l, r):
				blocksNonStoreBatch(l, indexVar) || blocksNonStoreBatch(r, indexVar);
			case EUnOp(UOIncrement | UODecrement, _, operand):
				isLocalVar(operand, indexVar) || blocksNonStoreBatch(operand, indexVar);
			case EUnOp(_, _, operand):
				blocksNonStoreBatch(operand, indexVar);
			case EField(subj, _, _):
				blocksNonStoreBatch(subj, indexVar);
			case EArray(subj, idx):
				blocksNonStoreBatch(subj, indexVar) || blocksNonStoreBatch(idx, indexVar);
			case EArrayDecl(elems):
				anyBlocksNonStoreBatch(elems, indexVar);
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (blocksNonStoreBatch(fields[i].expr, indexVar)) return true;
					i = i + 1;
				}
				false;
			case ECall(callee, args):
				blocksNonStoreBatch(callee, indexVar) || anyBlocksNonStoreBatch(args, indexVar);
			case ENew(_, _, args):
				anyBlocksNonStoreBatch(args, indexVar);
			case EVar(_, init):
				init != null && blocksNonStoreBatch(init, indexVar);
			case EBlock(stmts):
				anyBlocksNonStoreBatch(stmts, indexVar);
			case EIf(cond, thenB, elseB):
				blocksNonStoreBatch(cond, indexVar)
					|| blocksNonStoreBatch(thenB, indexVar)
					|| (elseB != null && blocksNonStoreBatch(elseB, indexVar));
			case ESwitch(subj, cases, def, _):
				if (blocksNonStoreBatch(subj, indexVar)) return true;
				var i = 0;
				while (i < cases.length) {
					if (anyBlocksNonStoreBatch(cases[i].values, indexVar) || blocksNonStoreBatch(cases[i].body, indexVar)) {
						return true;
					}
					i = i + 1;
				}
				def != null && blocksNonStoreBatch(def, indexVar);
			case ETry(body, catches):
				if (blocksNonStoreBatch(body, indexVar)) return true;
				var i = 0;
				while (i < catches.length) {
					if (blocksNonStoreBatch(catches[i].body, indexVar)) return true;
					i = i + 1;
				}
				false;
			case EWhile(cond, body, _):
				blocksNonStoreBatch(cond, indexVar) || blocksNonStoreBatch(body, indexVar);
			case ERangeFor(_, s, en, body):
				blocksNonStoreBatch(s, indexVar) || blocksNonStoreBatch(en, indexVar) || blocksNonStoreBatch(body, indexVar);
			case ECast(inner, _, _) | EMeta(_, inner) | EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				blocksNonStoreBatch(inner, indexVar);
			case EFunction(fn):
				var i = 0;
				while (i < fn.args.length) {
					if (fn.args[i].defaultExpr != null && blocksNonStoreBatch(fn.args[i].defaultExpr, indexVar)) return true;
					i = i + 1;
				}
				fn.body != null && mutatesLocal(fn.body, indexVar);
		};
	}

	static function anyBlocksNonStoreBatch(items:Array<IrExpr>, indexVar:IrVar):Bool {
		var i = 0;
		while (i < items.length) {
			if (blocksNonStoreBatch(items[i], indexVar)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function mutatesLocal(expr:IrExpr, target:IrVar):Bool {
		if (expr == null) {
			return false;
		}
		return switch (expr.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
				false;
			case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
				isLocalVar(lhs, target) || mutatesLocal(lhs, target) || mutatesLocal(rhs, target);
			case EBinOp(_, l, r):
				mutatesLocal(l, target) || mutatesLocal(r, target);
			case EUnOp(UOIncrement | UODecrement, _, operand):
				isLocalVar(operand, target) || mutatesLocal(operand, target);
			case EUnOp(_, _, operand):
				mutatesLocal(operand, target);
			case EField(subj, _, _):
				mutatesLocal(subj, target);
			case EArray(subj, idx):
				mutatesLocal(subj, target) || mutatesLocal(idx, target);
			case EArrayDecl(elems):
				anyMutatesLocal(elems, target);
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (mutatesLocal(fields[i].expr, target)) return true;
					i = i + 1;
				}
				false;
			case ECall(callee, args):
				mutatesLocal(callee, target) || anyMutatesLocal(args, target);
			case ENew(_, _, args):
				anyMutatesLocal(args, target);
			case EVar(_, init):
				init != null && mutatesLocal(init, target);
			case EBlock(stmts):
				anyMutatesLocal(stmts, target);
			case EIf(cond, thenB, elseB):
				mutatesLocal(cond, target) || mutatesLocal(thenB, target) || (elseB != null && mutatesLocal(elseB, target));
			case ESwitch(subj, cases, def, _):
				if (mutatesLocal(subj, target)) return true;
				var i = 0;
				while (i < cases.length) {
					if (anyMutatesLocal(cases[i].values, target) || mutatesLocal(cases[i].body, target)) return true;
					i = i + 1;
				}
				def != null && mutatesLocal(def, target);
			case ETry(body, catches):
				if (mutatesLocal(body, target)) return true;
				var i = 0;
				while (i < catches.length) {
					if (mutatesLocal(catches[i].body, target)) return true;
					i = i + 1;
				}
				false;
			case EWhile(cond, body, _):
				mutatesLocal(cond, target) || mutatesLocal(body, target);
			case ERangeFor(_, s, en, body):
				mutatesLocal(s, target) || mutatesLocal(en, target) || mutatesLocal(body, target);
			case EReturn(v):
				v != null && mutatesLocal(v, target);
			case EThrow(v):
				mutatesLocal(v, target);
			case ECast(inner, _, _) | EMeta(_, inner) | EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				mutatesLocal(inner, target);
			case EFunction(fn):
				var i = 0;
				while (i < fn.args.length) {
					if (fn.args[i].defaultExpr != null && mutatesLocal(fn.args[i].defaultExpr, target)) return true;
					i = i + 1;
				}
				fn.body != null && mutatesLocal(fn.body, target);
		};
	}

	static function anyMutatesLocal(items:Array<IrExpr>, target:IrVar):Bool {
		var i = 0;
		while (i < items.length) {
			if (mutatesLocal(items[i], target)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isLocalVar(expr:IrExpr, target:IrVar):Bool {
		return switch (PolicyQueries.stripWrap(expr).kind) {
			case ELocal(v): v.id == target.id;
			case _: false;
		};
	}

	static function flush(steps:Array<FusionStep>, pending:Array<IrExpr>):Void {
		if (pending.length == 0) {
			return;
		}
		steps.push(NonStoreBatch(pending.copy()));
		pending.resize(0);
	}
}

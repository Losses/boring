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

	static function flush(steps:Array<FusionStep>, pending:Array<IrExpr>):Void {
		if (pending.length == 0) {
			return;
		}
		steps.push(NonStoreBatch(pending.copy()));
		pending.resize(0);
	}
}

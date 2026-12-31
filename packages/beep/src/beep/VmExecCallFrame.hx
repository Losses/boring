package beep;

import haxe.io.FPHelper;
import std.HashMap;
import std.Result;
import beep.VmExec.VmExecError;
import beep.VmExec.VmSliceTable;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory.VmL1Slots;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

typedef VmSavedSlot = {
	tag:Int,
	lo:Int,
	hi:Int,
	f64:Float
}

typedef VmInoutBinding = {
	calleeParam:Int,
	callerDepth:Int,
	callerSlot:Int
}

typedef VmCallFrame = {
	fn:FlatFunction,
	locals:VmL1Slots,
	returnPc:Int,
	stackBase:Int,
	inoutBindings:Array<VmInoutBinding>
}

typedef VmHostFn = Array<VmSavedSlot> -> Null<VmSlabHeap> -> VmSandboxMeter -> Result<VmSavedSlot, VmExecError>;

class VmHostTable {
	var handlers:HashMap<Int, VmHostFn>;

	public function new() {
		this.handlers = new HashMap<Int, VmHostFn>();
	}

	public function register(hostFnId:Int, fn:VmHostFn):Void {
		this.handlers.set(hostFnId, fn);
	}

	public function get(hostFnId:Int):Null<VmHostFn> {
		return this.handlers.get(hostFnId);
	}

	public function has(hostFnId:Int):Bool {
		return this.handlers.get(hostFnId) != null;
	}
}

/**
 * Pure Boring helpers for control flow and call opcodes Part 1 (0x15-0x1A):
 *   call (direct, indirect, host, tail), block, if_expr, while_loop,
 *   switch_scalar, return_expr.
 * Enforces maxCallDepth (default 1024), inout pass-by-reference write-back,
 * zero-growth tail calls with fuel metering, backward-branch fuel metering,
 * canonical scalar switch equality, and leak-free unwind cleanup.
 *
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmExecCallFrame {
	public static inline var DEFAULT_MAX_CALL_DEPTH:Int = 1024;

	public static function findFunctionIn(mod:FlatModule, fnIdx:Int):Null<FlatFunction> {
		if (fnIdx < 0) {
			return null;
		}
		var byIdx:Null<Array<Null<FlatFunction>>> = mod.fnByIdx != null ? mod.fnByIdx : null;
		if (byIdx != null) {
			if (fnIdx < byIdx.length) {
				var cached = byIdx[fnIdx];
				if (cached != null) {
					return cached;
				}
			}
			return null;
		}
		var i = 0;
		while (i < mod.functions.length) {
			if (mod.functions[i].fnIdx == fnIdx) {
				return mod.functions[i];
			}
			i = i + 1;
		}
		return null;
	}

	public static function findFunction(mod:Null<FlatModule>, fnIdx:Int):Null<FlatFunction> {
		if (mod == null) {
			return null;
		}
		return findFunctionIn(mod, fnIdx);
	}

	public static function makeEmptySlot():VmSavedSlot {
		return {
			tag: VmMemory.TAG_UNIT,
			lo: 0,
			hi: 0,
			f64: 0.0
		};
	}

	public static function readSlot(slots:VmL1Slots, idx:Int):VmSavedSlot {
		return {
			tag: slots.tags[idx],
			lo: slots.lo[idx],
			hi: slots.hi[idx],
			f64: slots.f64[idx]
		};
	}

	public static function clearSlot(slots:VmL1Slots, idx:Int):Void {
		slots.tags[idx] = VmMemory.TAG_UNIT;
		slots.lo[idx] = 0;
		slots.hi[idx] = 0;
		slots.f64[idx] = 0.0;
	}

	public static function measureSlot(heap:Null<VmSlabHeap>, val:VmSavedSlot):{depth:Int, nodes:Int} {
		if (heap != null && val.tag == VmMemory.TAG_HEAP_REF && val.lo != VmSlabHeap.NULL_HEAP_REF) {
			return {
				depth: 1 + heap.getNestingDepth(val.lo),
				nodes: 1 + heap.getNodeCount(val.lo)
			};
		}
		return { depth: 1, nodes: 1 };
	}

	public static function measureSlots(heap:Null<VmSlabHeap>, vals:Array<VmSavedSlot>):{depth:Int, nodes:Int} {
		var maxChildDepth = 0;
		var sumChildNodes = 0;
		if (heap != null) {
			var i = 0;
			while (i < vals.length) {
				var v = vals[i];
				if (v.tag == VmMemory.TAG_HEAP_REF && v.lo != VmSlabHeap.NULL_HEAP_REF) {
					var cd = heap.getNestingDepth(v.lo);
					if (cd > maxChildDepth) {
						maxChildDepth = cd;
					}
					sumChildNodes = sumChildNodes + heap.getNodeCount(v.lo);
				}
				i = i + 1;
			}
		}
		return { depth: 1 + maxChildDepth, nodes: 1 + sumChildNodes };
	}

	public static function measureSlotPairs(heap:Null<VmSlabHeap>, keys:Array<VmSavedSlot>, vals:Array<VmSavedSlot>):{depth:Int, nodes:Int} {
		var maxChildDepth = 0;
		var sumChildNodes = 0;
		if (heap != null) {
			var i = 0;
			while (i < keys.length) {
				var k = keys[i];
				if (k.tag == VmMemory.TAG_HEAP_REF && k.lo != VmSlabHeap.NULL_HEAP_REF) {
					var kd = heap.getNestingDepth(k.lo);
					if (kd > maxChildDepth) {
						maxChildDepth = kd;
					}
					sumChildNodes = sumChildNodes + heap.getNodeCount(k.lo);
				}
				i = i + 1;
			}
			var j = 0;
			while (j < vals.length) {
				var v = vals[j];
				if (v.tag == VmMemory.TAG_HEAP_REF && v.lo != VmSlabHeap.NULL_HEAP_REF) {
					var vd = heap.getNestingDepth(v.lo);
					if (vd > maxChildDepth) {
						maxChildDepth = vd;
					}
					sumChildNodes = sumChildNodes + heap.getNodeCount(v.lo);
				}
				j = j + 1;
			}
		}
		return { depth: 1 + maxChildDepth, nodes: 1 + sumChildNodes };
	}

	public static function writeSlot(slots:VmL1Slots, idx:Int, val:VmSavedSlot):Void {
		slots.tags[idx] = val.tag;
		slots.lo[idx] = val.lo;
		slots.hi[idx] = val.hi;
		slots.f64[idx] = val.f64;
	}

	public static function pushSavedFast(slots:VmL1Slots, val:VmSavedSlot):Bool {
		return if (val.tag == VmMemory.TAG_UNIT) {
			slots.pushUnitFast();
		} else if (val.tag == VmMemory.TAG_BOOL) {
			slots.pushBoolFast(val.lo != 0);
		} else if (val.tag == VmMemory.TAG_I32) {
			slots.pushI32Fast(val.lo);
		} else if (val.tag == VmMemory.TAG_I64) {
			slots.pushI64Fast(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_U64) {
			slots.pushU64Fast(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_F32) {
			slots.pushF32Fast(FPHelper.i32ToFloat(val.lo));
		} else if (val.tag == VmMemory.TAG_F64) {
			slots.pushF64Fast(val.f64);
		} else if (val.tag == VmMemory.TAG_HEAP_REF) {
			slots.pushHeapRefFast(val.lo);
		} else if (val.tag == VmMemory.TAG_ARENA_HANDLE) {
			slots.pushArenaHandleFast(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_SLICE_VIEW) {
			slots.pushSliceViewFast(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_EXTERNAL_BUF) {
			slots.pushExternalBufFast(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_OPTION_NONE) {
			slots.pushOptionNoneFast();
		} else if (val.tag == VmMemory.TAG_OPTION_SOME) {
			slots.pushOptionSomeFast(val.hi, val.lo, val.f64);
		} else {
			slots.pushUnitFast();
		};
	}

	public static function pushSaved(slots:VmL1Slots, val:VmSavedSlot):Result<Bool, VmMemory.VmMemoryLimitError> {
		return if (val.tag == VmMemory.TAG_UNIT) {
			slots.pushUnit();
		} else if (val.tag == VmMemory.TAG_BOOL) {
			slots.pushBool(val.lo != 0);
		} else if (val.tag == VmMemory.TAG_I32) {
			slots.pushI32(val.lo);
		} else if (val.tag == VmMemory.TAG_I64) {
			slots.pushI64(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_U64) {
			slots.pushU64(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_F32) {
			slots.pushF32(FPHelper.i32ToFloat(val.lo));
		} else if (val.tag == VmMemory.TAG_F64) {
			slots.pushF64(val.f64);
		} else if (val.tag == VmMemory.TAG_HEAP_REF) {
			slots.pushHeapRef(val.lo);
		} else if (val.tag == VmMemory.TAG_ARENA_HANDLE) {
			slots.pushArenaHandle(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_SLICE_VIEW) {
			slots.pushSliceView(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_EXTERNAL_BUF) {
			slots.pushExternalBuf(val.lo, val.hi);
		} else if (val.tag == VmMemory.TAG_OPTION_NONE) {
			slots.pushOptionNone();
		} else if (val.tag == VmMemory.TAG_OPTION_SOME) {
			slots.pushOptionSome(val.hi, val.lo, val.f64);
		} else {
			slots.pushUnit();
		};
	}

	public static function popSaved(slots:VmL1Slots):Null<VmSavedSlot> {
		if (slots.top < 1) {
			return null;
		}
		var idx = slots.top - 1;
		var saved = readSlot(slots, idx);
		clearSlot(slots, idx);
		slots.top = idx;
		return saved;
	}

	public static function isScalarTag(tag:Int):Bool {
		return tag == VmMemory.TAG_BOOL
			|| tag == VmMemory.TAG_I32
			|| tag == VmMemory.TAG_I64
			|| tag == VmMemory.TAG_U64
			|| tag == VmMemory.TAG_F32
			|| tag == VmMemory.TAG_F64;
	}

	/**
	 * Canonical scalar equality for OP_SWITCH_SCALAR:
	 *   - Exact tag match required
	 *   - Float -0.0 equals +0.0, all NaNs equal each other (canonical quiet NaN)
	 *   - I64/U64 compare both 32-bit words
	 */
	public static function scalarsEqual(a:VmSavedSlot, b:VmSavedSlot):Bool {
		if (a.tag != b.tag) {
			return false;
		}
		if (a.tag == VmMemory.TAG_BOOL || a.tag == VmMemory.TAG_I32) {
			return a.lo == b.lo;
		}
		if (a.tag == VmMemory.TAG_I64 || a.tag == VmMemory.TAG_U64) {
			return a.lo == b.lo && a.hi == b.hi;
		}
		if (a.tag == VmMemory.TAG_F32) {
			var fa = FPHelper.i32ToFloat(a.lo);
			var fb = FPHelper.i32ToFloat(b.lo);
			var ca = VmExec.canonicalF64Bits(fa);
			var cb = VmExec.canonicalF64Bits(fb);
			return ca.lo == cb.lo && ca.hi == cb.hi;
		}
		if (a.tag == VmMemory.TAG_F64) {
			var ca = VmExec.canonicalF64Bits(a.f64);
			var cb = VmExec.canonicalF64Bits(b.f64);
			return ca.lo == cb.lo && ca.hi == cb.hi;
		}
		return false;
	}

	public static function releaseSlotRaw(
		tag:Int,
		lo:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Void {
		if (tag == VmMemory.TAG_HEAP_REF) {
			if (heap != null && lo != VmSlabHeap.NULL_HEAP_REF) {
				heap.decRef(lo);
			}
		} else if (tag == VmMemory.TAG_SLICE_VIEW) {
			var view = slices.get(lo);
			if (view != null && view.kind == VmLower.SLICE_KIND_HEAP_BYTES && heap != null && view.backingId != VmSlabHeap.NULL_HEAP_REF) {
				heap.decRef(view.backingId);
			}
		}
	}

	public static function releaseArgs(
		args:Array<VmSavedSlot>,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Void {
		var i = 0;
		while (i < args.length) {
			releaseSlotRaw(args[i].tag, args[i].lo, slices, heap);
			i = i + 1;
		}
	}

	public static function writeBackInout(
		bindings:Array<VmInoutBinding>,
		calleeLocals:VmL1Slots,
		callStack:Array<VmCallFrame>,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Void {
		var i = 0;
		while (i < bindings.length) {
			var b = bindings[i];
			var val = readSlot(calleeLocals, b.calleeParam);
			clearSlot(calleeLocals, b.calleeParam);
			if (b.callerDepth >= 0 && b.callerDepth < callStack.length) {
				var callerFrame = callStack[b.callerDepth];
				var prevTag = callerFrame.locals.tags[b.callerSlot];
				var prevLo = callerFrame.locals.lo[b.callerSlot];
				writeSlot(callerFrame.locals, b.callerSlot, val);
				callStack[b.callerDepth] = callerFrame;
				releaseSlotRaw(prevTag, prevLo, slices, heap);
			} else {
				releaseSlotRaw(val.tag, val.lo, slices, heap);
			}
			i = i + 1;
		}
	}

	public static function writeBackInoutWithLocal(
		bindings:Array<VmInoutBinding>,
		calleeLocals:VmL1Slots,
		localCaller:VmL1Slots,
		callStack:Array<VmCallFrame>,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Void {
		var i = 0;
		while (i < bindings.length) {
			var b = bindings[i];
			var val = readSlot(calleeLocals, b.calleeParam);
			clearSlot(calleeLocals, b.calleeParam);
			if (b.callerDepth >= 0 && b.callerDepth < callStack.length) {
				var callerFrame = callStack[b.callerDepth];
				var prevTag = callerFrame.locals.tags[b.callerSlot];
				var prevLo = callerFrame.locals.lo[b.callerSlot];
				writeSlot(callerFrame.locals, b.callerSlot, val);
				callStack[b.callerDepth] = callerFrame;
				releaseSlotRaw(prevTag, prevLo, slices, heap);
			} else {
				var prevTag = localCaller.tags[b.callerSlot];
				var prevLo = localCaller.lo[b.callerSlot];
				writeSlot(localCaller, b.callerSlot, val);
				releaseSlotRaw(prevTag, prevLo, slices, heap);
			}
			i = i + 1;
		}
	}

	public static function releaseFrameLocals(
		locals:VmL1Slots,
		localCount:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Void {
		var limit = localCount < locals.top ? localCount : locals.top;
		var i = 0;
		while (i < limit) {
			var tag = locals.tags[i];
			var lo = locals.lo[i];
			clearSlot(locals, i);
			releaseSlotRaw(tag, lo, slices, heap);
			i = i + 1;
		}
		locals.top = 0;
	}

	/**
	 * Allocates a fresh local slot frame filled with TAG_UNIT up to localCount.
	 */
	public static function allocFrameLocals(
		localCount:Int,
		pageSize:Int
	):Result<VmL1Slots, VmMemory.VmMemoryLimitError> {
		var locals = new VmL1Slots(localCount, pageSize);
		var i = 0;
		while (i < localCount) {
			switch (locals.pushUnit()) {
				case Err(me): return Err(me);
				case Ok(_):
			}
			i = i + 1;
		}
		return Ok(locals);
	}

	/**
	 * Finds an existing inout binding on the current frame for local slot `slot`.
	 */
	public static function findInoutBinding(
		bindings:Array<VmInoutBinding>,
		slot:Int
	):Int {
		var i = 0;
		while (i < bindings.length) {
			if (bindings[i].calleeParam == slot) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	/**
	 * Sweeps operand-stack slots down to `baseTop`, clearing slots and releasing
	 * any owned L2 heap references or heap-backed slice views.
	 */
	public static function sweepOperandStack(
		slots:VmL1Slots,
		baseTop:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Void {
		var target = baseTop < 0 ? 0 : baseTop;
		while (slots.top > target) {
			var idx = slots.top - 1;
			var tag = slots.tags[idx];
			var lo = slots.lo[idx];
			clearSlot(slots, idx);
			slots.top = idx;
			releaseSlotRaw(tag, lo, slices, heap);
		}
	}

	/**
	 * Preserves the top return value (if any) above `curStackBase`, releases all
	 * leftover callee operand-stack slots down to `curStackBase`, and places the
	 * return value at `curStackBase`.
	 */
	public static function returnFromCallee(
		slots:VmL1Slots,
		curStackBase:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Void {
		if (slots.top > curStackBase) {
			var retVal = popSaved(slots);
			sweepOperandStack(slots, curStackBase, slices, heap);
			if (retVal != null) {
				switch (pushSaved(slots, retVal)) {
					case Err(_):
						releaseSlotRaw(retVal.tag, retVal.lo, slices, heap);
					case Ok(_):
				}
			}
		}
	}

	/**
	 * Filters out inout bindings already forwarded to a tail callee so unwind
	 * paths never double-decRef or clobber transferred ownership.
	 */
	public static function remainingBindingsForUnwind(
		isTail:Bool,
		curBindings:Array<VmInoutBinding>,
		forwarded:Null<Array<Bool>>
	):Array<VmInoutBinding> {
		if (!isTail || forwarded == null) {
			return curBindings;
		}
		var kept:Array<VmInoutBinding> = [];
		var i = 0;
		while (i < curBindings.length) {
			if (i >= forwarded.length || !forwarded[i]) {
				kept.push(curBindings[i]);
			}
			i = i + 1;
		}
		return kept;
	}

	/**
	 * Unwinds the current frame and all caller frames on error so zero L2 refs leak
	 * and zero double-decRefs occur. Caller's original locals frame (at callStack[0],
	 * or curLocals when callStack is empty) is only released when ownsEntryLocals is true.
	 */
	public static function unwindAll(
		curFn:FlatFunction,
		curLocals:VmL1Slots,
		curBindings:Array<VmInoutBinding>,
		callStack:Array<VmCallFrame>,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		ownsEntryLocals:Bool = false
	):Void {
		if (callStack.length > 0) {
			writeBackInout(curBindings, curLocals, callStack, slices, heap);
			releaseFrameLocals(curLocals, curFn.localCount, slices, heap);
		} else if (ownsEntryLocals) {
			releaseFrameLocals(curLocals, curFn.localCount, slices, heap);
		}
		var idx = callStack.length - 1;
		while (idx >= 0) {
			var frame = callStack[idx];
			if (idx > 0) {
				writeBackInout(frame.inoutBindings, frame.locals, callStack, slices, heap);
				releaseFrameLocals(frame.locals, frame.fn.localCount, slices, heap);
				callStack[idx] = frame;
			} else if (ownsEntryLocals) {
				releaseFrameLocals(frame.locals, frame.fn.localCount, slices, heap);
				callStack[idx] = frame;
			}
			idx = idx - 1;
		}
	}
}

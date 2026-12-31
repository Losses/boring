package beep;

import haxe.io.Bytes;
import haxe.io.FPHelper;
import std.Result;
import beep.VmExec.VmExecError;
import beep.VmExec.VmExecErrorCode;
import beep.VmExec.VmSliceTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmMemory.VmL1Slots;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

typedef VmClosureData = {
	fnIdx:Int,
	captures:Array<VmSavedSlot>
}

/**
 * Pure Boring runtime helpers for closure and loop-exit opcodes Part 2
 * (0x21 lambda, 0x23 break, 0x24 continue).
 *
 * OBJ_CLOSURE layout inside L2 VmSlabHeap:
 *   bytes 0 .. childRefCount * 4 - 1                 : contiguous owned child HeapRefs
 *   bytes childRefCount * 4 .. childRefCount * 4 + 7 : fnIdx (i32 LE), captureCount (i32 LE)
 *   bytes childRefCount * 4 + 8 .. + captureCount*24 : capture slots
 *     (tag:i32, lo:i32, hi:i32, f64Lo:i32, f64Hi:i32, reserved:i32)
 *
 * Because child HeapRefs are stored contiguously at payload offset 0 and meta16
 * equals childRefCount, VmSlabHeap.decRef iteratively frees arbitrarily nested
 * acyclic closure graphs with zero host recursion.
 *
 * Hard invariants:
 * - No-L3-in-L2: capturing TAG_ARENA_HANDLE fails with VM_EXEC_ARENA_IN_L2.
 * - Acyclic env: recursive closures reference static fnIdx via LAMBDA_FN_REF
 *   without self-capture; captures are popped before allocating OBJ_CLOSURE.
 * - Exact alloc metering before heap allocation.
 * - Zero leaks and zero double-decRef on every error path.
 *
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmExecClosureLoop {
	public static inline var CLOSURE_META_BYTES:Int = 8;
	public static inline var CLOSURE_SLOT_BYTES:Int = 24;

	static function makeErr(
		code:VmExecErrorCode,
		message:String,
		fnIdx:Int,
		pc:Int,
		opcode:Int
	):VmExecError {
		return {
			code: code,
			message: message,
			fnIdx: fnIdx,
			pc: pc,
			opcode: opcode
		};
	}

	static function writeI32LE(buf:Bytes, offset:Int, val:Int):Void {
		buf.set(offset, val & 0xFF);
		buf.set(offset + 1, (val >>> 8) & 0xFF);
		buf.set(offset + 2, (val >>> 16) & 0xFF);
		buf.set(offset + 3, (val >>> 24) & 0xFF);
	}

	static function readI32LE(buf:Bytes, offset:Int):Int {
		var b0 = buf.get(offset) & 0xFF;
		var b1 = buf.get(offset + 1) & 0xFF;
		var b2 = buf.get(offset + 2) & 0xFF;
		var b3 = buf.get(offset + 3) & 0xFF;
		return (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) | 0;
	}

	static function ownedHeapRef(val:VmSavedSlot, slices:VmSliceTable):Int {
		if (val.tag == VmMemory.TAG_HEAP_REF) {
			return val.lo;
		}
		if (val.tag == VmMemory.TAG_SLICE_VIEW) {
			var view = slices.get(val.lo);
			if (view != null && view.kind == VmLower.SLICE_KIND_HEAP_BYTES && view.backingId != VmSlabHeap.NULL_HEAP_REF) {
				return view.backingId;
			}
		}
		return VmSlabHeap.NULL_HEAP_REF;
	}

	/**
	 * Returns true when `ref` is a live L2 slab object tagged OBJ_CLOSURE.
	 */
	public static function isClosureRef(heap:Null<VmSlabHeap>, ref:Int):Bool {
		if (heap == null || ref == VmSlabHeap.NULL_HEAP_REF) {
			return false;
		}
		var tagOk = switch (heap.getObjTag(ref)) {
			case Err(_): false;
			case Ok(t): t == VmSlabHeap.OBJ_CLOSURE;
		};
		if (!tagOk) {
			return false;
		}
		return switch (heap.getRefCount(ref)) {
			case Err(_): false;
			case Ok(rc): rc != 0;
		};
	}

	/**
	 * Executes OP_LAMBDA (0x21):
	 *   - LAMBDA_FN_REF (0): pushes static fnIdx as TAG_I32 (zero allocation, acyclic).
	 *   - LAMBDA_CLOSURE (1): pops fnIdx (TAG_I32) and captureCount captures, enforces
	 *     No-L3-in-L2, meters alloc, allocates OBJ_CLOSURE on L2 heap, and pushes TAG_HEAP_REF.
	 */
	public static function execLambda(
		lambdaKind:Int,
		operand:Int,
		slots:VmL1Slots,
		curStackBase:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		meter:VmSandboxMeter,
		curFnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (lambdaKind == BbcWriter.LAMBDA_FN_REF) {
			if (operand < 0) {
				return Err(makeErr(VM_EXEC_INVALID_OPCODE, "invalid lambda fnIdx: " + operand, curFnIdx, pc, op));
			}
			return switch (slots.pushI32(operand)) {
				case Err(me): Err(makeErr(VM_EXEC_MEMORY_ERROR, me.message, curFnIdx, pc, op));
				case Ok(_): Ok(true);
			};
		}
		if (lambdaKind != BbcWriter.LAMBDA_CLOSURE) {
			return Err(makeErr(VM_EXEC_INVALID_LAMBDA_KIND, "invalid lambdaKind: " + lambdaKind, curFnIdx, pc, op));
		}
		var captureCount = operand;
		if (captureCount < 0 || captureCount > VmSlabHeap.MAX_CHILD_REFS_U16) {
			return Err(makeErr(VM_EXEC_INVALID_OPCODE, "invalid closure captureCount: " + captureCount, curFnIdx, pc, op));
		}
		if (heap == null) {
			return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required for closure allocation", curFnIdx, pc, op));
		}
		if (slots.top - curStackBase < captureCount + 1) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "lambda closure requires " + (captureCount + 1) + " stack slots", curFnIdx, pc, op));
		}
		var fnSlot = VmExecCallFrame.popSaved(slots);
		if (fnSlot == null) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "lambda closure missing fnIdx", curFnIdx, pc, op));
		}
		if (fnSlot.tag != VmMemory.TAG_I32) {
			VmExecCallFrame.releaseSlotRaw(fnSlot.tag, fnSlot.lo, slices, heap);
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "lambda closure fnIdx must be i32", curFnIdx, pc, op));
		}
		var targetFnIdx = fnSlot.lo;
		if (targetFnIdx < 0) {
			return Err(makeErr(VM_EXEC_INVALID_OPCODE, "lambda closure fnIdx must be non-negative: " + targetFnIdx, curFnIdx, pc, op));
		}

		var captures:Array<VmSavedSlot> = [];
		var ci = 0;
		while (ci < captureCount) {
			captures.push(VmExecCallFrame.makeEmptySlot());
			ci = ci + 1;
		}
		var pi = captureCount - 1;
		while (pi >= 0) {
			var popped = VmExecCallFrame.popSaved(slots);
			if (popped == null) {
				VmExecCallFrame.releaseArgs(captures, slices, heap);
				return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "lambda closure capture underflow", curFnIdx, pc, op));
			}
			captures[pi] = popped;
			pi = pi - 1;
		}

		var childRefs:Array<Int> = [];
		var vi = 0;
		while (vi < captureCount) {
			var cap = captures[vi];
			if (cap.tag == VmMemory.TAG_ARENA_HANDLE) {
				VmExecCallFrame.releaseArgs(captures, slices, heap);
				return Err(makeErr(VM_EXEC_ARENA_IN_L2, "cannot capture L3 arena handle in L2 closure env", curFnIdx, pc, op));
			}
			var hRef = ownedHeapRef(cap, slices);
			if (hRef != VmSlabHeap.NULL_HEAP_REF) {
				childRefs.push(hRef);
			}
			vi = vi + 1;
		}

		var childCount = childRefs.length;
		if (childCount > VmSlabHeap.MAX_CHILD_REFS_U16) {
			VmExecCallFrame.releaseArgs(captures, slices, heap);
			return Err(makeErr(VM_EXEC_HEAP_ERROR, "closure childRefCount exceeds u16 cap", curFnIdx, pc, op));
		}

		var payloadBytesF:Float = (childCount : Float) * 4.0 + (CLOSURE_META_BYTES : Float) + (captureCount : Float) * (CLOSURE_SLOT_BYTES : Float);
		if (payloadBytesF > 2147483647.0) {
			VmExecCallFrame.releaseArgs(captures, slices, heap);
			return Err(makeErr(VM_EXEC_MEMORY_ERROR, "closure payload size overflow", curFnIdx, pc, op));
		}
		var payloadBytes = childCount * 4 + CLOSURE_META_BYTES + captureCount * CLOSURE_SLOT_BYTES;
		var chargedBytes = heap.allocBytesForPayload(payloadBytes);

		var metrics = VmExecCallFrame.measureSlots(heap, captures);
		switch (meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				VmExecCallFrame.releaseArgs(captures, slices, heap);
				return Err(makeErr(VM_EXEC_MEMORY_ERROR, se.message, curFnIdx, pc, op));
			case Ok(_):
		}

		var flags = childCount > 0 ? VmSlabHeap.FLAG_HAS_CHILD_REFS : 0;
		var closureRef = switch (heap.alloc(VmSlabHeap.OBJ_CLOSURE, payloadBytes, flags, childCount)) {
			case Err(he):
				meter.releaseAlloc(chargedBytes);
				VmExecCallFrame.releaseArgs(captures, slices, heap);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, he.message, curFnIdx, pc, op));
			case Ok(r): r;
		};
		heap.setGraphMetrics(closureRef, metrics.depth, metrics.nodes);
		var actualBytes = heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = heap.onFreeBytes;
					heap.onFreeBytes = null;
					heap.free(closureRef);
					heap.onFreeBytes = prevCb;
					meter.releaseAlloc(chargedBytes);
					VmExecCallFrame.releaseArgs(captures, slices, heap);
					return Err(makeErr(VM_EXEC_MEMORY_ERROR, se.message, curFnIdx, pc, op));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}

		var buf = Bytes.alloc(payloadBytes);
		var ri = 0;
		while (ri < childCount) {
			writeI32LE(buf, ri * 4, childRefs[ri]);
			ri = ri + 1;
		}
		var metaOff = childCount * 4;
		writeI32LE(buf, metaOff, targetFnIdx);
		writeI32LE(buf, metaOff + 4, captureCount);

		var slotOff = metaOff + CLOSURE_META_BYTES;
		var wi = 0;
		while (wi < captureCount) {
			var c = captures[wi];
			var base = slotOff + wi * CLOSURE_SLOT_BYTES;
			var fBits = FPHelper.doubleToI64(c.f64);
			writeI32LE(buf, base, c.tag);
			writeI32LE(buf, base + 4, c.lo);
			writeI32LE(buf, base + 8, c.hi);
			writeI32LE(buf, base + 12, fBits.low);
			writeI32LE(buf, base + 16, fBits.high);
			writeI32LE(buf, base + 20, 0);
			wi = wi + 1;
		}

		switch (heap.writePayloadBytes(closureRef, 0, buf, 0, payloadBytes)) {
			case Err(he):
				VmExecCallFrame.releaseArgs(captures, slices, heap);
				heap.decRef(closureRef);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, he.message, curFnIdx, pc, op));
			case Ok(_):
		}

		switch (slots.pushHeapRef(closureRef)) {
			case Err(me):
				heap.decRef(closureRef);
				return Err(makeErr(VM_EXEC_MEMORY_ERROR, me.message, curFnIdx, pc, op));
			case Ok(_):
		}

		return Ok(true);
	}

	/**
	 * Unpacks an OBJ_CLOSURE from L2 heap for OP_CALL, incRef'ing every captured
	 * L2 HeapRef (or heap-backed SliceView) so the callee frame owns its copy
	 * independently of the caller's closure reference.
	 */
	public static function unpackClosure(
		heap:VmSlabHeap,
		closureRef:Int,
		slices:VmSliceTable,
		curFnIdx:Int,
		pc:Int,
		op:Int
	):Result<VmClosureData, VmExecError> {
		var objTag = switch (heap.getObjTag(closureRef)) {
			case Err(he):
				return Err(makeErr(VM_EXEC_HEAP_ERROR, he.message, curFnIdx, pc, op));
			case Ok(t): t;
		};
		var refCount = switch (heap.getRefCount(closureRef)) {
			case Err(he):
				return Err(makeErr(VM_EXEC_HEAP_ERROR, he.message, curFnIdx, pc, op));
			case Ok(rc): rc;
		};
		if (objTag != VmSlabHeap.OBJ_CLOSURE || refCount == 0) {
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "indirect call heap ref is not a live closure", curFnIdx, pc, op));
		}
		var meta16 = switch (heap.getMeta16(closureRef)) {
			case Err(he):
				return Err(makeErr(VM_EXEC_HEAP_ERROR, he.message, curFnIdx, pc, op));
			case Ok(m): m;
		};
		var childCount = meta16 & 0xFFFF;
		var metaOff = childCount * 4;
		var metaBuf = switch (heap.readPayloadBytes(closureRef, metaOff, CLOSURE_META_BYTES)) {
			case Err(he):
				return Err(makeErr(VM_EXEC_HEAP_ERROR, he.message, curFnIdx, pc, op));
			case Ok(b): b;
		};
		var targetFnIdx = readI32LE(metaBuf, 0);
		var captureCount = readI32LE(metaBuf, 4);
		if (targetFnIdx < 0 || captureCount < 0 || captureCount > VmSlabHeap.MAX_CHILD_REFS_U16) {
			return Err(makeErr(VM_EXEC_HEAP_ERROR, "corrupt closure metadata", curFnIdx, pc, op));
		}

		var captures:Array<VmSavedSlot> = [];
		if (captureCount > 0) {
			var slotsBytes = captureCount * CLOSURE_SLOT_BYTES;
			var slotBuf = switch (heap.readPayloadBytes(closureRef, metaOff + CLOSURE_META_BYTES, slotsBytes)) {
				case Err(he):
					return Err(makeErr(VM_EXEC_HEAP_ERROR, he.message, curFnIdx, pc, op));
				case Ok(b): b;
			};
			var i = 0;
			while (i < captureCount) {
				var base = i * CLOSURE_SLOT_BYTES;
				var cap:VmSavedSlot = {
					tag: readI32LE(slotBuf, base),
					lo: readI32LE(slotBuf, base + 4),
					hi: readI32LE(slotBuf, base + 8),
					f64: FPHelper.i64ToDouble(readI32LE(slotBuf, base + 12), readI32LE(slotBuf, base + 16))
				};
				var hRef = ownedHeapRef(cap, slices);
				if (hRef != VmSlabHeap.NULL_HEAP_REF) {
					switch (heap.incRef(hRef)) {
						case Err(he):
							VmExecCallFrame.releaseArgs(captures, slices, heap);
							return Err(makeErr(VM_EXEC_HEAP_ERROR, he.message, curFnIdx, pc, op));
						case Ok(_):
					}
				}
				captures.push(cap);
				i = i + 1;
			}
		}

		return Ok({
			fnIdx: targetFnIdx,
			captures: captures
		});
	}
}

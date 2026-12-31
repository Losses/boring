package beep;

import haxe.io.FPHelper;
import std.Result;
import beep.VmExec.VmExecError;
import beep.VmExec.VmExecErrorCode;
import beep.VmExec.VmSliceTable;
import beep.VmExecEnumTupleMap;
import beep.VmExecCallFrame;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmMemory.VmL1Slots;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

typedef VmFaultFrame = {
	callDepth:Int,
	stackBase:Int,
	enterPc:Int,
	exitPc:Int
}

/**
 * Pure Boring runtime helpers for Beep native ADT, pattern matching, and
 * recoverable fault-boundary opcodes (0x1B-0x20):
 *   0x1B option_none
 *   0x1C option_some (inline unboxed L1 slot when payload fits)
 *   0x1D result_ok
 *   0x1E result_err (stores static SourceMapOriginSpan index)
 *   0x1F match_variant (tag-only mode arg==0, or exact tag+arity check)
 *   0x20 fault_boundary (recoverable faults only; never catches panic)
 *
 * Result OBJ_VARIANT layout inside L2 VmSlabHeap extends VmExecEnumTupleMap's layout
 * with a trailing 4-byte originSpanIdx field at:
 *   argCount * 4 + ENUM_META_BYTES + argCount * ENUM_ENTRY_BYTES
 * so VmExecEnumTupleMap.readEnumTag and readEnumPayload continue to work unchanged
 * while Result.Err retains its exact static SourceMapOriginSpan index.
 *
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmExecErr {
	public static inline var VARIANT_OPTION_NONE:Int = 0;
	public static inline var VARIANT_OPTION_SOME:Int = 1;
	public static inline var VARIANT_RESULT_OK:Int = 0;
	public static inline var VARIANT_RESULT_ERR:Int = 1;

	public static inline var MATCH_MODE_TAG_ONLY:Int = 0;

	public static inline var FAULT_CODE_FUEL_EXHAUSTED:Int = 1;
	public static inline var FAULT_CODE_DIV_BY_ZERO:Int = 2;

	public static inline var RESULT_ORIGIN_BYTES:Int = 4;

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

	/**
	 * Returns true when an Option payload fits inside a single unboxed L1 slot
	 * without allocating on the L2 slab heap.
	 */
	public static function isInlineOptionPayload(tag:Int):Bool {
		return tag == VmMemory.TAG_UNIT
			|| tag == VmMemory.TAG_BOOL
			|| tag == VmMemory.TAG_I32
			|| tag == VmMemory.TAG_F32;
	}

	/**
	 * Extracts the inner value from an inline TAG_OPTION_SOME slot.
	 */
	public static function readOptionInlinePayload(slot:VmSavedSlot):VmSavedSlot {
		return {
			tag: slot.hi,
			lo: slot.lo,
			hi: 0,
			f64: slot.f64
		};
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

	static function retainSlotRaw(tag:Int, lo:Int, slices:VmSliceTable, heap:Null<VmSlabHeap>):Result<Int, String> {
		var ref = VmSlabHeap.NULL_HEAP_REF;
		if (tag == VmMemory.TAG_HEAP_REF) {
			ref = lo;
		} else if (tag == VmMemory.TAG_SLICE_VIEW) {
			var view = slices.get(lo);
			if (view != null && view.kind == VmLower.SLICE_KIND_HEAP_BYTES && view.backingId != VmSlabHeap.NULL_HEAP_REF) {
				ref = view.backingId;
			}
		}
		if (ref == VmSlabHeap.NULL_HEAP_REF) {
			return Ok(VmSlabHeap.NULL_HEAP_REF);
		}
		if (heap == null) {
			return Err("L2 slab heap required to retain heap ref");
		}
		return switch (heap.incRef(ref)) {
			case Err(e): Err(e.message);
			case Ok(_): Ok(ref);
		};
	}

	static function writeSlotAt(heap:VmSlabHeap, objRef:Int, offset:Int, val:VmSavedSlot, fnIdx:Int, pc:Int, op:Int):Result<Bool, VmExecError> {
		var f64Bits = FPHelper.doubleToI64(val.f64);
		switch (heap.writePayloadI32LE(objRef, offset, val.tag)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, offset + 4, val.lo)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, offset + 8, val.hi)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, offset + 12, f64Bits.low)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, offset + 16, f64Bits.high)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		return Ok(true);
	}

	static function allocSingleVariant(
		variantTag:Int,
		payload:VmSavedSlot,
		originSpanIdx:Int,
		includeOrigin:Bool,
		slices:VmSliceTable,
		heap:VmSlabHeap,
		meter:VmSandboxMeter,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Int, VmExecError> {
		if (payload.tag == VmMemory.TAG_ARENA_HANDLE) {
			return Err(makeErr(VM_EXEC_ARENA_IN_L2, "cannot store L3 ArenaHandle inside L2 variant object", fnIdx, pc, op));
		}
		var metaBase = 4;
		var entriesBase = metaBase + VmExecEnumTupleMap.ENUM_META_BYTES;
		var originBytes = includeOrigin ? RESULT_ORIGIN_BYTES : 0;
		var payloadBytes = entriesBase + VmExecEnumTupleMap.ENUM_ENTRY_BYTES + originBytes;
		var chargedBytes = heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlot(heap, payload);
		switch (meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				VmExecCallFrame.releaseSlotRaw(payload.tag, payload.lo, slices, heap);
				return Err(makeErr(VM_EXEC_MEMORY_ERROR, se.message, fnIdx, pc, op));
			case Ok(_):
		}
		var flags = VmSlabHeap.FLAG_HAS_CHILD_REFS | VmSlabHeap.FLAG_FROZEN;
		var objRef = switch (heap.alloc(VmSlabHeap.OBJ_VARIANT, payloadBytes, flags, 1)) {
			case Err(e):
				meter.releaseAlloc(chargedBytes);
				VmExecCallFrame.releaseSlotRaw(payload.tag, payload.lo, slices, heap);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(r): r;
		};
		heap.setGraphMetrics(objRef, metrics.depth, metrics.nodes);
		var actualBytes = heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = heap.onFreeBytes;
					heap.onFreeBytes = null;
					heap.free(objRef);
					heap.onFreeBytes = prevCb;
					meter.releaseAlloc(chargedBytes);
					VmExecCallFrame.releaseSlotRaw(payload.tag, payload.lo, slices, heap);
					return Err(makeErr(VM_EXEC_MEMORY_ERROR, se.message, fnIdx, pc, op));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}
		switch (heap.writePayloadI32LE(objRef, 0, ownedHeapRef(payload, slices))) {
			case Err(e):
				heap.free(objRef);
				VmExecCallFrame.releaseSlotRaw(payload.tag, payload.lo, slices, heap);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, metaBase, 1)) {
			case Err(e):
				heap.free(objRef);
				VmExecCallFrame.releaseSlotRaw(payload.tag, payload.lo, slices, heap);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, metaBase + 4, variantTag)) {
			case Err(e):
				heap.free(objRef);
				VmExecCallFrame.releaseSlotRaw(payload.tag, payload.lo, slices, heap);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (writeSlotAt(heap, objRef, entriesBase, payload, fnIdx, pc, op)) {
			case Err(e):
				heap.free(objRef);
				VmExecCallFrame.releaseSlotRaw(payload.tag, payload.lo, slices, heap);
				return Err(e);
			case Ok(_):
		}
		if (includeOrigin) {
			var originOff = entriesBase + VmExecEnumTupleMap.ENUM_ENTRY_BYTES;
			switch (heap.writePayloadI32LE(objRef, originOff, originSpanIdx)) {
				case Err(e):
					heap.free(objRef);
					VmExecCallFrame.releaseSlotRaw(payload.tag, payload.lo, slices, heap);
					return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
				case Ok(_):
			}
		}
		return Ok(objRef);
	}

	/**
	 * Executes OP_OPTION_NONE (0x1B) inline on unboxed L1 slot with zero heap allocation.
	 */
	public static function execOptionNone(
		slots:VmL1Slots,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		return switch (slots.pushOptionNone()) {
			case Err(me): Err(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, fnIdx, pc, op));
			case Ok(_): Ok(true);
		};
	}

	/**
	 * Executes OP_OPTION_SOME (0x1C): stores payload inline on an unboxed L1 slot
	 * when it fits (unit, bool, i32, f32); otherwise allocates OBJ_VARIANT on L2 slab heap.
	 */
	public static function execOptionSome(
		slots:VmL1Slots,
		curStackBase:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		meter:VmSandboxMeter,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (slots.top - curStackBase < 1) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "option_some requires 1 payload value on stack", fnIdx, pc, op));
		}
		var payload = VmExecCallFrame.popSaved(slots);
		if (payload == null) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "option_some payload underflow", fnIdx, pc, op));
		}
		if (isInlineOptionPayload(payload.tag)) {
			return switch (slots.pushOptionSome(payload.tag, payload.lo, payload.f64)) {
				case Err(me): Err(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, fnIdx, pc, op));
				case Ok(_): Ok(true);
			};
		}
		if (heap == null) {
			if (payload.tag == VmMemory.TAG_ARENA_HANDLE) {
				return Err(makeErr(VM_EXEC_ARENA_IN_L2, "cannot store L3 ArenaHandle inside L2 Option.Some", fnIdx, pc, op));
			}
			return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required for non-inline option_some", fnIdx, pc, op));
		}
		var objRef = switch (allocSingleVariant(VARIANT_OPTION_SOME, payload, 0, false, slices, heap, meter, fnIdx, pc, op)) {
			case Err(e): return Err(e);
			case Ok(r): r;
		};
		return switch (slots.pushHeapRef(objRef)) {
			case Err(me):
				heap.decRef(objRef);
				Err(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, fnIdx, pc, op));
			case Ok(_): Ok(true);
		};
	}

	/**
	 * Executes OP_RESULT_OK (0x1D) and OP_RESULT_ERR (0x1E).
	 * Carries static SourceMapOriginSpan index in originSpanIdx for Result.Err.
	 */
	public static function execResultCtor(
		isErr:Bool,
		originSpanIdx:Int,
		slots:VmL1Slots,
		curStackBase:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		meter:VmSandboxMeter,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (slots.top - curStackBase < 1) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, BbcWriter.opcodeName(op) + " requires 1 payload value on stack", fnIdx, pc, op));
		}
		var payload = VmExecCallFrame.popSaved(slots);
		if (payload == null) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, BbcWriter.opcodeName(op) + " payload underflow", fnIdx, pc, op));
		}
		if (heap == null) {
			if (payload.tag == VmMemory.TAG_ARENA_HANDLE) {
				return Err(makeErr(VM_EXEC_ARENA_IN_L2, "cannot store L3 ArenaHandle inside L2 Result", fnIdx, pc, op));
			}
			return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required for " + BbcWriter.opcodeName(op), fnIdx, pc, op));
		}
		var variantTag = isErr ? VARIANT_RESULT_ERR : VARIANT_RESULT_OK;
		var objRef = switch (allocSingleVariant(variantTag, payload, originSpanIdx, true, slices, heap, meter, fnIdx, pc, op)) {
			case Err(e): return Err(e);
			case Ok(r): r;
		};
		return switch (slots.pushHeapRef(objRef)) {
			case Err(me):
				heap.decRef(objRef);
				Err(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, fnIdx, pc, op));
			case Ok(_): Ok(true);
		};
	}

	/**
	 * Reads the static SourceMapOriginSpan index attached to a Result OBJ_VARIANT.
	 */
	public static function readOriginSpanIdx(objRef:Int, heap:VmSlabHeap):Result<Int, VmExecError> {
		var objTag = switch (heap.getObjTag(objRef)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, 0, 0, BbcWriter.OP_RESULT_ERR));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_VARIANT) {
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "expected OBJ_VARIANT for originSpanIdx, got tag " + objTag, 0, 0, BbcWriter.OP_RESULT_ERR));
		}
		var argCount = switch (heap.getMeta16(objRef)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, 0, 0, BbcWriter.OP_RESULT_ERR));
			case Ok(m): m;
		};
		var originOff = argCount * 4 + VmExecEnumTupleMap.ENUM_META_BYTES + argCount * VmExecEnumTupleMap.ENUM_ENTRY_BYTES;
		return switch (heap.readPayloadI32LE(objRef, originOff)) {
			case Err(e): Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, 0, 0, BbcWriter.OP_RESULT_ERR));
			case Ok(v): Ok(v);
		};
	}

	static function inspectSubject(
		subject:VmSavedSlot,
		heap:Null<VmSlabHeap>,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<{ variantTag:Int, arity:Int, isInlineSome:Bool, isNone:Bool }, VmExecError> {
		if (subject.tag == VmMemory.TAG_OPTION_NONE) {
			return Ok({ variantTag: VARIANT_OPTION_NONE, arity: 0, isInlineSome: false, isNone: true });
		}
		if (subject.tag == VmMemory.TAG_OPTION_SOME) {
			return Ok({ variantTag: VARIANT_OPTION_SOME, arity: 1, isInlineSome: true, isNone: false });
		}
		if (subject.tag != VmMemory.TAG_HEAP_REF) {
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "match_variant requires Option or OBJ_VARIANT subject", fnIdx, pc, op));
		}
		if (heap == null) {
			return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required for match_variant on heap object", fnIdx, pc, op));
		}
		var vTag = switch (VmExecEnumTupleMap.readEnumTag(subject.lo, heap)) {
			case Err(e): return Err(makeErr(VM_EXEC_TYPE_ERROR, e.message, fnIdx, pc, op));
			case Ok(t): t;
		};
		var arity = switch (heap.getMeta16(subject.lo)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(m): m;
		};
		return Ok({ variantTag: vTag, arity: arity, isInlineSome: false, isNone: false });
	}

	/**
	 * Executes OP_MATCH_VARIANT (0x1F):
	 *   - arg == 0 (MATCH_MODE_TAG_ONLY): pops subject, verifies valid Option/OBJ_VARIANT,
	 *     releases subject, and pushes variant tag as TAG_I32 (compatible with BirToBbc).
	 *   - arg > 0: unpacks expectedArity = (arg - 1) & 0xFF and expectedTag = (arg - 1) >>> 8,
	 *     verifies exact tag and arity match, retains & pushes payload values, and releases subject.
	 */
	public static function execMatchVariant(
		arg:Int,
		slots:VmL1Slots,
		curStackBase:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (slots.top - curStackBase < 1) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "match_variant requires 1 subject value on stack", fnIdx, pc, op));
		}
		var subject = VmExecCallFrame.popSaved(slots);
		if (subject == null) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "match_variant subject underflow", fnIdx, pc, op));
		}
		var info = switch (inspectSubject(subject, heap, fnIdx, pc, op)) {
			case Err(e):
				VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
				return Err(e);
			case Ok(i): i;
		};
		if (arg == MATCH_MODE_TAG_ONLY) {
			VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
			return switch (slots.pushI32(info.variantTag)) {
				case Err(me): Err(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, fnIdx, pc, op));
				case Ok(_): Ok(true);
			};
		}
		var packed = arg - 1;
		var expectedArity = packed & 0xFF;
		var expectedTag = packed >>> 8;
		if (info.variantTag != expectedTag) {
			VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
			return Err(makeErr(VM_EXEC_INVALID_ENUM_TAG, "match_variant tag mismatch: expected " + expectedTag + ", got " + info.variantTag, fnIdx, pc, op));
		}
		if (info.arity != expectedArity) {
			VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
			return Err(makeErr(VM_EXEC_MATCH_ARITY_MISMATCH, "match_variant arity mismatch: expected " + expectedArity + ", got " + info.arity, fnIdx, pc, op));
		}
		if (info.isNone) {
			return Ok(true);
		}
		if (info.isInlineSome) {
			var inner = readOptionInlinePayload(subject);
			return switch (VmExecCallFrame.pushSaved(slots, inner)) {
				case Err(me): Err(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, fnIdx, pc, op));
				case Ok(_): Ok(true);
			};
		}
		if (heap == null) {
			VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
			return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required for match_variant payload extraction", fnIdx, pc, op));
		}
		var extracted:Array<VmSavedSlot> = [];
		var ei = 0;
		while (ei < info.arity) {
			var pVal = switch (VmExecEnumTupleMap.readEnumPayload(subject.lo, ei, heap)) {
				case Err(e):
					VmExecCallFrame.releaseArgs(extracted, slices, heap);
					VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
					return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
				case Ok(v): v;
			};
			var pSaved:VmSavedSlot = { tag: pVal.tag, lo: pVal.lo, hi: pVal.hi, f64: pVal.f64 };
			switch (retainSlotRaw(pSaved.tag, pSaved.lo, slices, heap)) {
				case Err(e):
					VmExecCallFrame.releaseArgs(extracted, slices, heap);
					VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
					return Err(makeErr(VM_EXEC_HEAP_ERROR, e, fnIdx, pc, op));
				case Ok(_):
			}
			extracted.push(pSaved);
			ei = ei + 1;
		}
		VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
		var pi = 0;
		while (pi < extracted.length) {
			switch (VmExecCallFrame.pushSaved(slots, extracted[pi])) {
				case Err(me):
					var ri = pi;
					while (ri < extracted.length) {
						VmExecCallFrame.releaseSlotRaw(extracted[ri].tag, extracted[ri].lo, slices, heap);
						ri = ri + 1;
					}
					return Err(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, fnIdx, pc, op));
				case Ok(_):
			}
			pi = pi + 1;
		}
		return Ok(true);
	}

	/**
	 * Verifies variant tag and exact bind arity, binds local slots (releasing any
	 * previously held L2 refs via iterative decRef), and drops unused bindings when
	 * bindSlots[i] == -1.
	 */
	public static function execMatchVariantBind(
		expectedTag:Int,
		bindSlots:Array<Int>,
		frameLocals:VmL1Slots,
		slots:VmL1Slots,
		curStackBase:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (slots.top - curStackBase < 1) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "match_variant requires 1 subject value on stack", fnIdx, pc, op));
		}
		var subject = VmExecCallFrame.popSaved(slots);
		if (subject == null) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "match_variant subject underflow", fnIdx, pc, op));
		}
		var info = switch (inspectSubject(subject, heap, fnIdx, pc, op)) {
			case Err(e):
				VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
				return Err(e);
			case Ok(i): i;
		};
		if (info.variantTag != expectedTag) {
			VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
			return Err(makeErr(VM_EXEC_INVALID_ENUM_TAG, "match_variant tag mismatch: expected " + expectedTag + ", got " + info.variantTag, fnIdx, pc, op));
		}
		if (info.arity != bindSlots.length) {
			VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
			return Err(makeErr(VM_EXEC_MATCH_ARITY_MISMATCH, "match_variant arity mismatch: expected " + bindSlots.length + ", got " + info.arity, fnIdx, pc, op));
		}
		var bi = 0;
		while (bi < bindSlots.length) {
			var targetSlot = bindSlots[bi];
			if (targetSlot >= 0) {
				if (targetSlot >= frameLocals.top) {
					VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
					return Err(makeErr(VM_EXEC_LOCAL_SLOT_OOB, "match_variant bind slot out of bounds: " + targetSlot, fnIdx, pc, op));
				}
				var val:VmSavedSlot = VmExecCallFrame.makeEmptySlot();
				if (info.isInlineSome) {
					val = readOptionInlinePayload(subject);
				} else if (heap != null) {
					var pVal = switch (VmExecEnumTupleMap.readEnumPayload(subject.lo, bi, heap)) {
						case Err(e):
							VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
							return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
						case Ok(v): v;
					};
					val = { tag: pVal.tag, lo: pVal.lo, hi: pVal.hi, f64: pVal.f64 };
					switch (retainSlotRaw(val.tag, val.lo, slices, heap)) {
						case Err(e):
							VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
							return Err(makeErr(VM_EXEC_HEAP_ERROR, e, fnIdx, pc, op));
						case Ok(_):
					}
				} else {
					VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
					return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required for match_variant bind", fnIdx, pc, op));
				}
				var prev = VmExecCallFrame.readSlot(frameLocals, targetSlot);
				VmExecCallFrame.releaseSlotRaw(prev.tag, prev.lo, slices, heap);
				VmExecCallFrame.writeSlot(frameLocals, targetSlot, val);
			}
			bi = bi + 1;
		}
		VmExecCallFrame.releaseSlotRaw(subject.tag, subject.lo, slices, heap);
		return Ok(true);
	}

	/**
	 * Recoverable faults routed to enclosing fault_boundary.
	 * Unrecoverable traps (especially VM_EXEC_PANIC) ALWAYS return false.
	 */
	public static function isRecoverableFault(code:VmExecErrorCode):Bool {
		return switch (code) {
			case VM_EXEC_FUEL_EXHAUSTED: true;
			case VM_EXEC_DIV_BY_ZERO: true;
			case VM_EXEC_INVALID_OPCODE: false;
			case VM_EXEC_INVALID_BOOL: false;
			case VM_EXEC_STACK_OVERFLOW: false;
			case VM_EXEC_STACK_UNDERFLOW: false;
			case VM_EXEC_MEMORY_ERROR: false;
			case VM_EXEC_FN_NOT_FOUND: false;
			case VM_EXEC_PANIC: false;
			case VM_EXEC_TYPE_ERROR: false;
			case VM_EXEC_CONST_ERROR: false;
			case VM_EXEC_HEAP_REQUIRED: false;
			case VM_EXEC_HEAP_ERROR: false;
			case VM_EXEC_LOCAL_SLOT_OOB: false;
			case VM_EXEC_FRAME_TOO_LARGE: false;
			case VM_EXEC_SLICE_OOB: false;
			case VM_EXEC_SLICE_INVALID: false;
			case VM_INDEX_OOB: false;
			case VM_STALE_ARENA_HANDLE: false;
			case VM_EXEC_IMMUTABLE_RECORD: false;
			case VM_EXEC_FIELD_NOT_FOUND: false;
			case VM_EXEC_ARENA_IN_L2: false;
			case VM_EXEC_INVALID_ENUM_TAG: false;
			case VM_EXEC_INVALID_CALL_KIND: false;
			case VM_EXEC_INVALID_BRANCH_KIND: false;
			case VM_EXEC_INVALID_JUMP_TARGET: false;
			case VM_EXEC_HOST_UNMAPPED: false;
			case VM_EXEC_INVALID_LAMBDA_KIND: false;
			case VM_EXEC_INVALID_LOOP_DEPTH: false;
			case VM_EXEC_MATCH_ARITY_MISMATCH: false;
			case VM_EXEC_INVALID_FAULT_BOUNDARY: false;
			case VM_EXEC_DYN_IFACE_MISMATCH: false;
			case VM_EXEC_DYN_METHOD_NOT_FOUND: false;
		};
	}

	public static function faultCodeToI32(code:VmExecErrorCode):Int {
		return switch (code) {
			case VM_EXEC_FUEL_EXHAUSTED: FAULT_CODE_FUEL_EXHAUSTED;
			case VM_EXEC_DIV_BY_ZERO: FAULT_CODE_DIV_BY_ZERO;
			case VM_EXEC_INVALID_OPCODE: 0;
			case VM_EXEC_INVALID_BOOL: 0;
			case VM_EXEC_STACK_OVERFLOW: 0;
			case VM_EXEC_STACK_UNDERFLOW: 0;
			case VM_EXEC_MEMORY_ERROR: 0;
			case VM_EXEC_FN_NOT_FOUND: 0;
			case VM_EXEC_PANIC: 0;
			case VM_EXEC_TYPE_ERROR: 0;
			case VM_EXEC_CONST_ERROR: 0;
			case VM_EXEC_HEAP_REQUIRED: 0;
			case VM_EXEC_HEAP_ERROR: 0;
			case VM_EXEC_LOCAL_SLOT_OOB: 0;
			case VM_EXEC_FRAME_TOO_LARGE: 0;
			case VM_EXEC_SLICE_OOB: 0;
			case VM_EXEC_SLICE_INVALID: 0;
			case VM_INDEX_OOB: 0;
			case VM_STALE_ARENA_HANDLE: 0;
			case VM_EXEC_IMMUTABLE_RECORD: 0;
			case VM_EXEC_FIELD_NOT_FOUND: 0;
			case VM_EXEC_ARENA_IN_L2: 0;
			case VM_EXEC_INVALID_ENUM_TAG: 0;
			case VM_EXEC_INVALID_CALL_KIND: 0;
			case VM_EXEC_INVALID_BRANCH_KIND: 0;
			case VM_EXEC_INVALID_JUMP_TARGET: 0;
			case VM_EXEC_HOST_UNMAPPED: 0;
			case VM_EXEC_INVALID_LAMBDA_KIND: 0;
			case VM_EXEC_INVALID_LOOP_DEPTH: 0;
			case VM_EXEC_MATCH_ARITY_MISMATCH: 0;
			case VM_EXEC_INVALID_FAULT_BOUNDARY: 0;
			case VM_EXEC_DYN_IFACE_MISMATCH: 0;
			case VM_EXEC_DYN_METHOD_NOT_FOUND: 0;
		};
	}
}

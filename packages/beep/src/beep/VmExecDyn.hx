package beep;

import haxe.io.FPHelper;
import std.Result;
import beep.VmExec.VmExecError;
import beep.VmExec.VmExecErrorCode;
import beep.VmExec.VmSliceTable;
import beep.VmExecCallFrame;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmMemory.VmL1Slots;
import beep.VmSlabHeap;

typedef VmDynMethodEntry = {
	fnIdx:Int,
	argCount:Int
}

typedef VmDynVtableEntry = {
	ifaceTypeIdx:Int,
	concreteTypeIdx:Int,
	methodIdx:Int,
	fnIdx:Int,
	argCount:Int
}

typedef VmDynObject = {
	ifaceTypeIdx:Int,
	concreteTypeIdx:Int,
	inner:VmSavedSlot
}

/**
 * Pure Boring runtime vtable lookup table for Beep dynamic interface dispatch.
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmDynVtableTable {
	public var entries:Array<VmDynVtableEntry>;

	public function new() {
		this.entries = [];
	}

	public function register(
		ifaceTypeIdx:Int,
		concreteTypeIdx:Int,
		methodIdx:Int,
		fnIdx:Int,
		argCount:Int
	):Void {
		var i = 0;
		while (i < this.entries.length) {
			var e = this.entries[i];
			if (e.ifaceTypeIdx == ifaceTypeIdx
				&& e.concreteTypeIdx == concreteTypeIdx
				&& e.methodIdx == methodIdx) {
				this.entries[i] = {
					ifaceTypeIdx: ifaceTypeIdx,
					concreteTypeIdx: concreteTypeIdx,
					methodIdx: methodIdx,
					fnIdx: fnIdx,
					argCount: argCount
				};
				return;
			}
			i = i + 1;
		}
		this.entries.push({
			ifaceTypeIdx: ifaceTypeIdx,
			concreteTypeIdx: concreteTypeIdx,
			methodIdx: methodIdx,
			fnIdx: fnIdx,
			argCount: argCount
		});
	}

	public function lookup(
		ifaceTypeIdx:Int,
		concreteTypeIdx:Int,
		methodIdx:Int
	):Null<VmDynMethodEntry> {
		var i = 0;
		while (i < this.entries.length) {
			var e = this.entries[i];
			if (e.ifaceTypeIdx == ifaceTypeIdx
				&& e.concreteTypeIdx == concreteTypeIdx
				&& e.methodIdx == methodIdx) {
				return {
					fnIdx: e.fnIdx,
					argCount: e.argCount
				};
			}
			i = i + 1;
		}
		return null;
	}
}

/**
 * Pure Boring runtime helpers for Beep dynamic dispatch and unrecoverable panic
 * opcodes (0x2A-0x2C):
 *   0x2A dyn_box        (4B u32 ifaceTypeIdx; stack [value, concreteTypeIdx:i32])
 *   0x2B interface_call (8B u32 ifaceTypeIdx, u32 methodIdx; stack [args..., dyn])
 *   0x2C panic          (0B; stack [reason]; unrecoverable VM Trap, never caught)
 *
 * OBJ_DYN L2 slab payload layout (32 bytes):
 *   [0..3]   child HeapRef (NULL_HEAP_REF when inner does not own an L2 ref)
 *   [4..7]   ifaceTypeIdx (i32 LE)
 *   [8..11]  concreteTypeIdx (i32 LE)
 *   [12..31] inner VmSavedSlot (tag i32, lo i32, hi i32, f64.lo i32, f64.hi i32)
 *
 * When inner owns an L2 HeapRef, FLAG_HAS_CHILD_REFS is set with meta16=1
 * so VmSlabHeap's iterative decRef releases inner automatically.
 */
class VmExecDyn {
	public static inline var DYN_CHILD_OFFSET:Int = 0;
	public static inline var DYN_IFACE_OFFSET:Int = 4;
	public static inline var DYN_CONCRETE_OFFSET:Int = 8;
	public static inline var DYN_SLOT_OFFSET:Int = 12;
	public static inline var DYN_PAYLOAD_BYTES:Int = 32;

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

	public static function retainSlotRaw(
		tag:Int,
		lo:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Result<Int, String> {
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

	static function writeSlotAt(
		heap:VmSlabHeap,
		objRef:Int,
		offset:Int,
		val:VmSavedSlot,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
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

	static function readSlotAt(
		heap:VmSlabHeap,
		objRef:Int,
		offset:Int,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<VmSavedSlot, VmExecError> {
		var tag = switch (heap.readPayloadI32LE(objRef, offset)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(v): v;
		};
		var lo = switch (heap.readPayloadI32LE(objRef, offset + 4)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(v): v;
		};
		var hi = switch (heap.readPayloadI32LE(objRef, offset + 8)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(v): v;
		};
		var fLo = switch (heap.readPayloadI32LE(objRef, offset + 12)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(v): v;
		};
		var fHi = switch (heap.readPayloadI32LE(objRef, offset + 16)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(v): v;
		};
		return Ok({
			tag: tag,
			lo: lo,
			hi: hi,
			f64: FPHelper.i64ToDouble(fLo, fHi)
		});
	}

	public static function execDynBox(
		ifaceTypeIdx:Int,
		slots:VmL1Slots,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (slots.top < 2) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "dyn_box requires value and concreteTypeIdx", fnIdx, pc, op));
		}
		var concreteSlot = VmExecCallFrame.readSlot(slots, slots.top - 1);
		var innerSlot = VmExecCallFrame.readSlot(slots, slots.top - 2);
		slots.top = slots.top - 2;

		if (concreteSlot.tag != VmMemory.TAG_I32 || concreteSlot.lo < 0) {
			VmExecCallFrame.releaseSlotRaw(concreteSlot.tag, concreteSlot.lo, slices, heap);
			VmExecCallFrame.releaseSlotRaw(innerSlot.tag, innerSlot.lo, slices, heap);
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "dyn_box concreteTypeIdx must be non-negative i32", fnIdx, pc, op));
		}
		if (ifaceTypeIdx < 0) {
			VmExecCallFrame.releaseSlotRaw(innerSlot.tag, innerSlot.lo, slices, heap);
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "dyn_box ifaceTypeIdx must be non-negative", fnIdx, pc, op));
		}
		if (innerSlot.tag == VmMemory.TAG_ARENA_HANDLE || innerSlot.tag == VmMemory.TAG_SLICE_VIEW) {
			VmExecCallFrame.releaseSlotRaw(innerSlot.tag, innerSlot.lo, slices, heap);
			return Err(makeErr(VM_EXEC_ARENA_IN_L2, "cannot box non-escaping arena handle or slice view inside L2 dyn object", fnIdx, pc, op));
		}
		if (heap == null) {
			VmExecCallFrame.releaseSlotRaw(innerSlot.tag, innerSlot.lo, slices, heap);
			return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required for dyn_box", fnIdx, pc, op));
		}

		var childRef = ownedHeapRef(innerSlot, slices);
		var hasChild = childRef != VmSlabHeap.NULL_HEAP_REF;
		var flags = hasChild ? VmSlabHeap.FLAG_HAS_CHILD_REFS : 0;
		var childCount = hasChild ? 1 : 0;

		var objRef = switch (heap.alloc(VmSlabHeap.OBJ_DYN, DYN_PAYLOAD_BYTES, flags, childCount)) {
			case Err(e):
				VmExecCallFrame.releaseSlotRaw(innerSlot.tag, innerSlot.lo, slices, heap);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(r): r;
		};

		switch (heap.writePayloadI32LE(objRef, DYN_CHILD_OFFSET, childRef)) {
			case Err(e):
				VmExecCallFrame.releaseSlotRaw(innerSlot.tag, innerSlot.lo, slices, heap);
				heap.decRef(objRef);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, DYN_IFACE_OFFSET, ifaceTypeIdx)) {
			case Err(e):
				heap.decRef(objRef);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, DYN_CONCRETE_OFFSET, concreteSlot.lo)) {
			case Err(e):
				heap.decRef(objRef);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		switch (writeSlotAt(heap, objRef, DYN_SLOT_OFFSET, innerSlot, fnIdx, pc, op)) {
			case Err(e):
				heap.decRef(objRef);
				return Err(e);
			case Ok(_):
		}

		switch (slots.pushHeapRef(objRef)) {
			case Err(me):
				heap.decRef(objRef);
				return Err(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, fnIdx, pc, op));
			case Ok(_):
		}
		return Ok(true);
	}

	public static function readDynObject(
		objRef:Int,
		heap:VmSlabHeap,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<VmDynObject, VmExecError> {
		var objTag = switch (heap.getObjTag(objRef)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_DYN) {
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "interface_call receiver is not OBJ_DYN (tag=" + objTag + ")", fnIdx, pc, op));
		}
		var ifaceTypeIdx = switch (heap.readPayloadI32LE(objRef, DYN_IFACE_OFFSET)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(v): v;
		};
		var concreteTypeIdx = switch (heap.readPayloadI32LE(objRef, DYN_CONCRETE_OFFSET)) {
			case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(v): v;
		};
		var inner = switch (readSlotAt(heap, objRef, DYN_SLOT_OFFSET, fnIdx, pc, op)) {
			case Err(e): return Err(e);
			case Ok(s): s;
		};
		return Ok({
			ifaceTypeIdx: ifaceTypeIdx,
			concreteTypeIdx: concreteTypeIdx,
			inner: inner
		});
	}

	public static function readPanicReason(
		reasonSlot:VmSavedSlot,
		heap:Null<VmSlabHeap>
	):String {
		if (reasonSlot.tag == VmMemory.TAG_HEAP_REF && heap != null && reasonSlot.lo != VmSlabHeap.NULL_HEAP_REF) {
			switch (heap.getObjTag(reasonSlot.lo)) {
				case Ok(objTag):
					if (objTag == VmSlabHeap.OBJ_STRING) {
						switch (heap.readPayloadI32LE(reasonSlot.lo, 0)) {
							case Ok(byteLen):
								if (byteLen >= 0 && byteLen <= 1024) {
									switch (heap.readPayloadBytes(reasonSlot.lo, 4, byteLen)) {
										case Ok(b): return b.getString(0, byteLen);
										case Err(_):
									}
								}
							case Err(_):
						}
					}
				case Err(_):
			}
		}
		return "panic (tag=" + reasonSlot.tag + ", lo=" + reasonSlot.lo + ")";
	}
}

package beep;

import haxe.io.FPHelper;
import std.Result;
import beep.VmArena.VmArenaHandle;
import beep.VmArena.VmArenaTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmMemory.VmL1Slots;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

typedef VmAggError = {
	kind:String,
	message:String
}

typedef VmClassField = {
	fieldPoolIdx:Int,
	tag:Int,
	lo:Int,
	hi:Int,
	f64:Float
}

class VmClassFieldTable {
	public var instances:Array<Array<VmClassField>>;

	public function new() {
		this.instances = [];
	}

	public function createInstance(fields:Array<VmClassField>):Int {
		var idx = this.instances.length;
		var copy:Array<VmClassField> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			copy.push({
				fieldPoolIdx: f.fieldPoolIdx,
				tag: f.tag,
				lo: f.lo,
				hi: f.hi,
				f64: f.f64
			});
			i = i + 1;
		}
		this.instances.push(copy);
		return idx;
	}

	public function getFields(instIdx:Int):Null<Array<VmClassField>> {
		if (instIdx < 0 || instIdx >= this.instances.length) {
			return null;
		}
		return this.instances[instIdx];
	}
}

/**
 * Pure Boring runtime helpers for aggregate opcodes Part 1 (0x0D-0x12):
 *   field_get, field_set, record_new, array_new, index_get, index_set.
 *
 * Layout inside L2 Slab heap places child HeapRefs contiguously at payload
 * offset 0 .. count * 4 - 1 so VmSlabHeap's iterative worklist decRef frees
 * nested L2 graphs with zero host recursion.
 *
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmExecRecordArray {
	public static inline var REC_ENTRY_BYTES:Int = 24;
	public static inline var ARR_ENTRY_BYTES:Int = 20;
	public static inline var META_BYTES:Int = 8;
	public static inline var AGG_KIND_RECORD:Int = 0;

	static function makeErr(kind:String, message:String):VmAggError {
		return { kind: kind, message: message };
	}

	static function popSlot(slots:VmL1Slots):Result<VmSavedSlot, VmAggError> {
		if (slots.top < 1) {
			return Err(makeErr("STACK_UNDERFLOW", "operand stack underflow"));
		}
		var idx = slots.top - 1;
		var saved:VmSavedSlot = {
			tag: slots.tags[idx],
			lo: slots.lo[idx],
			hi: slots.hi[idx],
			f64: slots.f64[idx]
		};
		slots.tags[idx] = VmMemory.TAG_UNIT;
		slots.lo[idx] = 0;
		slots.hi[idx] = 0;
		slots.f64[idx] = 0.0;
		slots.top = idx;
		return Ok(saved);
	}

	static function pushSaved(slots:VmL1Slots, val:VmSavedSlot):Result<Bool, VmAggError> {
		if (
			val.tag != VmMemory.TAG_UNIT
			&& val.tag != VmMemory.TAG_BOOL
			&& val.tag != VmMemory.TAG_I32
			&& val.tag != VmMemory.TAG_I64
			&& val.tag != VmMemory.TAG_U64
			&& val.tag != VmMemory.TAG_F32
			&& val.tag != VmMemory.TAG_F64
			&& val.tag != VmMemory.TAG_HEAP_REF
			&& val.tag != VmMemory.TAG_ARENA_HANDLE
			&& val.tag != VmMemory.TAG_SLICE_VIEW
			&& val.tag != VmMemory.TAG_EXTERNAL_BUF
			&& val.tag != VmMemory.TAG_OPTION_NONE
			&& val.tag != VmMemory.TAG_OPTION_SOME
		) {
			return Err(makeErr("TYPE_ERROR", "unknown slot tag"));
		}
		var res = if (val.tag == VmMemory.TAG_UNIT) {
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
		} else if (val.tag == VmMemory.TAG_OPTION_NONE) {
			slots.pushOptionNone();
		} else if (val.tag == VmMemory.TAG_OPTION_SOME) {
			slots.pushOptionSome(val.hi, val.lo, val.f64);
		} else {
			slots.pushExternalBuf(val.lo, val.hi);
		};
		return switch (res) {
			case Ok(_): Ok(true);
			case Err(me): Err(makeErr("STACK_OVERFLOW", me.message));
		};
	}

	static function ownedHeapRef(val:VmSavedSlot, slices:VmExec.VmSliceTable):Int {
		if (val.tag == VmMemory.TAG_HEAP_REF) {
			return val.lo;
		}
		if (val.tag == VmMemory.TAG_SLICE_VIEW) {
			var view = slices.get(val.lo);
			if (view != null && view.kind == VmLower.SLICE_KIND_HEAP_BYTES) {
				return view.backingId;
			}
		}
		return VmSlabHeap.NULL_HEAP_REF;
	}

	static function releaseSaved(val:VmSavedSlot, slices:VmExec.VmSliceTable, heap:Null<VmSlabHeap>):Void {
		var hRef = ownedHeapRef(val, slices);
		if (hRef != VmSlabHeap.NULL_HEAP_REF && heap != null) {
			heap.decRef(hRef);
		}
	}

	static function releaseSavedArray(vals:Array<VmSavedSlot>, slices:VmExec.VmSliceTable, heap:Null<VmSlabHeap>):Void {
		var i = 0;
		while (i < vals.length) {
			releaseSaved(vals[i], slices, heap);
			i = i + 1;
		}
	}

	static function retainSaved(val:VmSavedSlot, slices:VmExec.VmSliceTable, heap:Null<VmSlabHeap>):Result<Int, VmAggError> {
		var hRef = ownedHeapRef(val, slices);
		if (hRef == VmSlabHeap.NULL_HEAP_REF) {
			return Ok(VmSlabHeap.NULL_HEAP_REF);
		}
		if (heap == null) {
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required to retain heap reference"));
		}
		return switch (heap.incRef(hRef)) {
			case Ok(_): Ok(hRef);
			case Err(e): Err(makeErr("HEAP_ERROR", e.message));
		};
	}

	static function writeValAt(heap:VmSlabHeap, objRef:Int, baseOff:Int, val:VmSavedSlot):Result<Bool, VmAggError> {
		var fBits = FPHelper.doubleToI64(val.f64);
		switch (heap.writePayloadI32LE(objRef, baseOff, val.tag)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, baseOff + 4, val.lo)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, baseOff + 8, val.hi)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, baseOff + 12, fBits.low)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, baseOff + 16, fBits.high)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		return Ok(true);
	}

	static function readValAt(heap:VmSlabHeap, objRef:Int, baseOff:Int):Result<VmSavedSlot, VmAggError> {
		var tag = switch (heap.readPayloadI32LE(objRef, baseOff)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		var lo = switch (heap.readPayloadI32LE(objRef, baseOff + 4)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		var hi = switch (heap.readPayloadI32LE(objRef, baseOff + 8)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		var fLo = switch (heap.readPayloadI32LE(objRef, baseOff + 12)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		var fHi = switch (heap.readPayloadI32LE(objRef, baseOff + 16)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		return Ok({
			tag: tag,
			lo: lo,
			hi: hi,
			f64: FPHelper.i64ToDouble(fLo, fHi)
		});
	}

	static function resolveArenaHandle(
		arena:Null<VmArenaTable>,
		arenaId:Int,
		index:Int,
		gen:Int
	):Result<Int, VmAggError> {
		if (arena == null) {
			return Err(makeErr("VM_STALE_ARENA_HANDLE", "L3 arena table not available"));
		}
		var handle:VmArenaHandle = {
			arenaId: arenaId,
			arenaGen: arena.getArenaGen(arenaId),
			index: index,
			gen: gen
		};
		return switch (arena.getSlot(handle)) {
			case Err(ae): Err(makeErr("VM_STALE_ARENA_HANDLE", ae.message));
			case Ok(slot): Ok(slot.lo);
		};
	}

	public static function execRecordNew(
		fieldCount:Int,
		layout:Array<Int>,
		slots:VmL1Slots,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable
	):Result<Bool, VmAggError> {
		if (fieldCount < 0 || layout.length != fieldCount) {
			return Err(makeErr("INVALID_OPCODE", "record_new field layout count mismatch"));
		}
		if (slots.top < fieldCount) {
			return Err(makeErr("STACK_UNDERFLOW", "record_new requires " + fieldCount + " stack values"));
		}
		var vals:Array<VmSavedSlot> = [];
		var k = 0;
		while (k < fieldCount) {
			vals.push({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			k = k + 1;
		}
		var idx = fieldCount - 1;
		while (idx >= 0) {
			switch (popSlot(slots)) {
				case Err(e):
					releaseSavedArray(vals, slices, heap);
					return Err(e);
				case Ok(v):
					vals[idx] = v;
			}
			idx = idx - 1;
		}

		// Hard No-L3-in-L2 invariant check before allocation
		var c = 0;
		while (c < fieldCount) {
			switch (VmArena.assertNotArenaHandleForL2(vals[c].tag)) {
				case Ok(_):
				case Err(ae):
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("VM_EXEC_ARENA_IN_L2", ae.message));
			}
			c = c + 1;
		}
		if (heap == null) {
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for record_new"));
		}
		if (fieldCount > VmSlabHeap.MAX_CHILD_REFS_U16) {
			releaseSavedArray(vals, slices, heap);
			return Err(makeErr("HEAP_ERROR", "record_new field count exceeds u16 child ref capacity"));
		}

		var metaBase = fieldCount * 4;
		var entriesBase = metaBase + META_BYTES;
		var payloadBytes = entriesBase + fieldCount * REC_ENTRY_BYTES;
		var chargedBytes = heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlots(heap, vals);
		switch (meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("FUEL_OR_ALLOC", se.message));
			case Ok(_):
		}

		var flags = VmSlabHeap.FLAG_HAS_CHILD_REFS | VmSlabHeap.FLAG_FROZEN;
		var recRef = switch (heap.alloc(VmSlabHeap.OBJ_RECORD, payloadBytes, flags, fieldCount)) {
			case Err(e):
				meter.releaseAlloc(chargedBytes);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(r): r;
		};
		heap.setGraphMetrics(recRef, metrics.depth, metrics.nodes);
		var actualBytes = heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = heap.onFreeBytes;
					heap.onFreeBytes = null;
					heap.free(recRef);
					heap.onFreeBytes = prevCb;
					meter.releaseAlloc(chargedBytes);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("FUEL_OR_ALLOC", se.message));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}

		switch (heap.writePayloadI32LE(recRef, metaBase, fieldCount)) {
			case Err(e):
				heap.free(recRef);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(recRef, metaBase + 4, AGG_KIND_RECORD)) {
			case Err(e):
				heap.free(recRef);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}

		var i = 0;
		while (i < fieldCount) {
			var childRef = ownedHeapRef(vals[i], slices);
			switch (heap.writePayloadI32LE(recRef, i * 4, childRef)) {
				case Err(e):
					heap.free(recRef);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			var eBase = entriesBase + i * REC_ENTRY_BYTES;
			switch (heap.writePayloadI32LE(recRef, eBase, layout[i])) {
				case Err(e):
					heap.free(recRef);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			switch (writeValAt(heap, recRef, eBase + 4, vals[i])) {
				case Err(e):
					heap.free(recRef);
					releaseSavedArray(vals, slices, heap);
					return Err(e);
				case Ok(_):
			}
			i = i + 1;
		}

		return switch (slots.pushHeapRef(recRef)) {
			case Err(me):
				heap.decRef(recRef);
				Err(makeErr("STACK_OVERFLOW", me.message));
			case Ok(_): Ok(true);
		};
	}

	public static function execFieldGet(
		fieldPoolIdx:Int,
		slots:VmL1Slots,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable,
		arena:Null<VmArenaTable>,
		arenaId:Int,
		classTable:Null<VmClassFieldTable>
	):Result<Bool, VmAggError> {
		var recv = switch (popSlot(slots)) {
			case Err(e): return Err(e);
			case Ok(v): v;
		};

		if (recv.tag == VmMemory.TAG_ARENA_HANDLE) {
			var instIdx = switch (resolveArenaHandle(arena, arenaId, recv.lo, recv.hi)) {
				case Err(e): return Err(e);
				case Ok(id): id;
			};
			if (classTable == null) {
				return Err(makeErr("VM_STALE_ARENA_HANDLE", "class field table not available"));
			}
			var fields = classTable.getFields(instIdx);
			if (fields == null) {
				return Err(makeErr("VM_STALE_ARENA_HANDLE", "class instance not found: " + instIdx));
			}
			var fi = 0;
			while (fi < fields.length) {
				if (fields[fi].fieldPoolIdx == fieldPoolIdx) {
					var f = fields[fi];
					var outVal:VmSavedSlot = { tag: f.tag, lo: f.lo, hi: f.hi, f64: f.f64 };
					var retained = switch (retainSaved(outVal, slices, heap)) {
						case Err(e): return Err(e);
						case Ok(r): r;
					};
					return switch (pushSaved(slots, outVal)) {
						case Err(e):
							if (retained != VmSlabHeap.NULL_HEAP_REF && heap != null) {
								heap.decRef(retained);
							}
							Err(e);
						case Ok(_): Ok(true);
					};
				}
				fi = fi + 1;
			}
			return Err(makeErr("FIELD_NOT_FOUND", "field not found on class handle: " + fieldPoolIdx));
		}

		if (recv.tag != VmMemory.TAG_HEAP_REF) {
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "field_get requires record HeapRef or class ArenaHandle"));
		}
		if (heap == null) {
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for field_get"));
		}
		var objTag = switch (heap.getObjTag(recv.lo)) {
			case Err(e):
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(t): t;
		};
		if (objTag == VmSlabHeap.OBJ_ARRAY) {
			var arrLen = switch (heap.getMeta16(recv.lo)) {
				case Err(e):
					releaseSaved(recv, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(n): n;
			};
			releaseSaved(recv, slices, heap);
			return switch (pushSaved(slots, { tag: VmMemory.TAG_I32, lo: arrLen, hi: 0, f64: 0.0 })) {
				case Err(e): Err(e);
				case Ok(_): Ok(true);
			};
		}
		if (objTag == VmSlabHeap.OBJ_BYTES || objTag == VmSlabHeap.OBJ_STRING) {
			var byteLen = switch (heap.readPayloadI32LE(recv.lo, 0)) {
				case Err(e):
					releaseSaved(recv, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(n): n;
			};
			releaseSaved(recv, slices, heap);
			return switch (pushSaved(slots, { tag: VmMemory.TAG_I32, lo: byteLen, hi: 0, f64: 0.0 })) {
				case Err(e): Err(e);
				case Ok(_): Ok(true);
			};
		}
		if (objTag != VmSlabHeap.OBJ_RECORD) {
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "field_get on L2 requires OBJ_RECORD, got tag " + objTag));
		}
		var count = switch (heap.getMeta16(recv.lo)) {
			case Err(e):
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(m): m;
		};
		var aggKind = switch (heap.readPayloadI32LE(recv.lo, count * 4 + 4)) {
			case Err(e):
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		if (aggKind != AGG_KIND_RECORD) {
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "field_get requires a named record, not a tuple"));
		}
		var entriesBase = count * 4 + META_BYTES;
		var i = 0;
		while (i < count) {
			var eBase = entriesBase + i * REC_ENTRY_BYTES;
			var fIdx = switch (heap.readPayloadI32LE(recv.lo, eBase)) {
				case Err(e):
					releaseSaved(recv, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(v): v;
			};
			if (fIdx == fieldPoolIdx) {
				var outVal = switch (readValAt(heap, recv.lo, eBase + 4)) {
					case Err(e):
						releaseSaved(recv, slices, heap);
						return Err(e);
					case Ok(v): v;
				};
				// Retain child BEFORE releasing receiver in case receiver is the sole owner
				var retained = switch (retainSaved(outVal, slices, heap)) {
					case Err(e):
						releaseSaved(recv, slices, heap);
						return Err(e);
					case Ok(r): r;
				};
				releaseSaved(recv, slices, heap);
				return switch (pushSaved(slots, outVal)) {
					case Err(e):
						if (retained != VmSlabHeap.NULL_HEAP_REF && heap != null) {
							heap.decRef(retained);
						}
						Err(e);
					case Ok(_): Ok(true);
				};
			}
			i = i + 1;
		}
		releaseSaved(recv, slices, heap);
		return Err(makeErr("FIELD_NOT_FOUND", "field not found on record: " + fieldPoolIdx));
	}

	public static function execFieldSet(
		fieldPoolIdx:Int,
		slots:VmL1Slots,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable,
		arena:Null<VmArenaTable>,
		arenaId:Int,
		classTable:Null<VmClassFieldTable>
	):Result<Bool, VmAggError> {
		if (slots.top < 2) {
			return Err(makeErr("STACK_UNDERFLOW", "field_set requires receiver and value on stack"));
		}
		var val = switch (popSlot(slots)) {
			case Err(e): return Err(e);
			case Ok(v): v;
		};
		var recv = switch (popSlot(slots)) {
			case Err(e):
				releaseSaved(val, slices, heap);
				return Err(e);
			case Ok(v): v;
		};

		if (recv.tag == VmMemory.TAG_HEAP_REF) {
			var objTag = -1;
			if (heap != null) {
				switch (heap.getObjTag(recv.lo)) {
					case Ok(t): objTag = t;
					case Err(_):
				}
			}
			releaseSaved(val, slices, heap);
			releaseSaved(recv, slices, heap);
			if (objTag == VmSlabHeap.OBJ_RECORD) {
				return Err(makeErr("IMMUTABLE_RECORD", "field_set is forbidden on immutable record"));
			}
			return Err(makeErr("TYPE_ERROR", "field_set requires mutable class handle, not L2 object"));
		}

		if (recv.tag != VmMemory.TAG_ARENA_HANDLE) {
			releaseSaved(val, slices, heap);
			return Err(makeErr("TYPE_ERROR", "field_set requires mutable class ArenaHandle"));
		}

		var instIdx = switch (resolveArenaHandle(arena, arenaId, recv.lo, recv.hi)) {
			case Err(e):
				releaseSaved(val, slices, heap);
				return Err(e);
			case Ok(id): id;
		};
		if (classTable == null) {
			releaseSaved(val, slices, heap);
			return Err(makeErr("VM_STALE_ARENA_HANDLE", "class field table not available"));
		}
		var fields = classTable.getFields(instIdx);
		if (fields == null) {
			releaseSaved(val, slices, heap);
			return Err(makeErr("VM_STALE_ARENA_HANDLE", "class instance not found: " + instIdx));
		}

		var fi = 0;
		while (fi < fields.length) {
			if (fields[fi].fieldPoolIdx == fieldPoolIdx) {
				var oldF = fields[fi];
				var oldSaved:VmSavedSlot = { tag: oldF.tag, lo: oldF.lo, hi: oldF.hi, f64: oldF.f64 };
				oldF.tag = val.tag;
				oldF.lo = val.lo;
				oldF.hi = val.hi;
				oldF.f64 = val.f64;
				releaseSaved(oldSaved, slices, heap);
				return Ok(true);
			}
			fi = fi + 1;
		}
		releaseSaved(val, slices, heap);
		return Err(makeErr("FIELD_NOT_FOUND", "field not found on class handle: " + fieldPoolIdx));
	}

	public static function execArrayNew(
		collKind:Int,
		count:Int,
		slots:VmL1Slots,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable
	):Result<Bool, VmAggError> {
		if (collKind < 0 || collKind > BbcWriter.COLL_SET) {
			return Err(makeErr("INVALID_OPCODE", "array_new collKind must be 0..2, got " + collKind));
		}
		if (count < 0) {
			return Err(makeErr("INVALID_OPCODE", "array_new count must be >= 0"));
		}
		if (slots.top < count) {
			return Err(makeErr("STACK_UNDERFLOW", "array_new requires " + count + " stack values"));
		}
		var vals:Array<VmSavedSlot> = [];
		var k = 0;
		while (k < count) {
			vals.push({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			k = k + 1;
		}
		var idx = count - 1;
		while (idx >= 0) {
			switch (popSlot(slots)) {
				case Err(e):
					releaseSavedArray(vals, slices, heap);
					return Err(e);
				case Ok(v):
					vals[idx] = v;
			}
			idx = idx - 1;
		}

		// Hard No-L3-in-L2 invariant check before allocation
		var c = 0;
		while (c < count) {
			switch (VmArena.assertNotArenaHandleForL2(vals[c].tag)) {
				case Ok(_):
				case Err(ae):
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("VM_EXEC_ARENA_IN_L2", ae.message));
			}
			c = c + 1;
		}
		if (heap == null) {
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for array_new"));
		}
		if (count > VmSlabHeap.MAX_CHILD_REFS_U16) {
			releaseSavedArray(vals, slices, heap);
			return Err(makeErr("HEAP_ERROR", "array_new count exceeds u16 child ref capacity"));
		}

		var metaBase = count * 4;
		var entriesBase = metaBase + META_BYTES;
		var payloadBytes = entriesBase + count * ARR_ENTRY_BYTES;
		var chargedBytes = heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlots(heap, vals);
		switch (meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("FUEL_OR_ALLOC", se.message));
			case Ok(_):
		}

		var flags = VmSlabHeap.FLAG_HAS_CHILD_REFS | VmSlabHeap.FLAG_CONTAINS_COW;
		var arrRef = switch (heap.alloc(VmSlabHeap.OBJ_ARRAY, payloadBytes, flags, count)) {
			case Err(e):
				meter.releaseAlloc(chargedBytes);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(r): r;
		};
		heap.setGraphMetrics(arrRef, metrics.depth, metrics.nodes);
		var actualBytes = heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = heap.onFreeBytes;
					heap.onFreeBytes = null;
					heap.free(arrRef);
					heap.onFreeBytes = prevCb;
					meter.releaseAlloc(chargedBytes);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("FUEL_OR_ALLOC", se.message));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}

		switch (heap.writePayloadI32LE(arrRef, metaBase, count)) {
			case Err(e):
				heap.free(arrRef);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(arrRef, metaBase + 4, collKind)) {
			case Err(e):
				heap.free(arrRef);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}

		var i = 0;
		while (i < count) {
			var childRef = ownedHeapRef(vals[i], slices);
			switch (heap.writePayloadI32LE(arrRef, i * 4, childRef)) {
				case Err(e):
					heap.free(arrRef);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			var eBase = entriesBase + i * ARR_ENTRY_BYTES;
			switch (writeValAt(heap, arrRef, eBase, vals[i])) {
				case Err(e):
					heap.free(arrRef);
					releaseSavedArray(vals, slices, heap);
					return Err(e);
				case Ok(_):
			}
			i = i + 1;
		}

		return switch (slots.pushHeapRef(arrRef)) {
			case Err(me):
				heap.decRef(arrRef);
				Err(makeErr("STACK_OVERFLOW", me.message));
			case Ok(_): Ok(true);
		};
	}

	public static function execIndexGet(
		slots:VmL1Slots,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable
	):Result<Bool, VmAggError> {
		if (slots.top < 2) {
			return Err(makeErr("STACK_UNDERFLOW", "index_get requires receiver and index on stack"));
		}
		var idxVal = switch (popSlot(slots)) {
			case Err(e): return Err(e);
			case Ok(v): v;
		};
		var recv = switch (popSlot(slots)) {
			case Err(e):
				releaseSaved(idxVal, slices, heap);
				return Err(e);
			case Ok(v): v;
		};

		if (idxVal.tag != VmMemory.TAG_I32) {
			releaseSaved(idxVal, slices, heap);
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "index_get index must be i32"));
		}
		if (recv.tag != VmMemory.TAG_HEAP_REF) {
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "index_get receiver must be HeapRef"));
		}
		if (heap == null) {
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for index_get"));
		}
		var objTag = switch (heap.getObjTag(recv.lo)) {
			case Err(e):
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_ARRAY) {
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "index_get requires OBJ_ARRAY, got tag " + objTag));
		}
		var count = switch (heap.getMeta16(recv.lo)) {
			case Err(e):
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(m): m;
		};
		if (idxVal.lo < 0 || idxVal.lo >= count) {
			releaseSaved(recv, slices, heap);
			return Err(makeErr("VM_INDEX_OOB", "index_get out of bounds: " + idxVal.lo + " (len=" + count + ")"));
		}

		var eBase = count * 4 + META_BYTES + idxVal.lo * ARR_ENTRY_BYTES;
		var outVal = switch (readValAt(heap, recv.lo, eBase)) {
			case Err(e):
				releaseSaved(recv, slices, heap);
				return Err(e);
			case Ok(v): v;
		};
		var retained = switch (retainSaved(outVal, slices, heap)) {
			case Err(e):
				releaseSaved(recv, slices, heap);
				return Err(e);
			case Ok(r): r;
		};
		releaseSaved(recv, slices, heap);
		return switch (pushSaved(slots, outVal)) {
			case Err(e):
				if (retained != VmSlabHeap.NULL_HEAP_REF && heap != null) {
					heap.decRef(retained);
				}
				Err(e);
			case Ok(_): Ok(true);
		};
	}

	public static function execIndexSet(
		slots:VmL1Slots,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable
	):Result<Bool, VmAggError> {
		if (slots.top < 3) {
			return Err(makeErr("STACK_UNDERFLOW", "index_set requires receiver, index, and value on stack"));
		}
		var newVal = switch (popSlot(slots)) {
			case Err(e): return Err(e);
			case Ok(v): v;
		};
		var idxVal = switch (popSlot(slots)) {
			case Err(e):
				releaseSaved(newVal, slices, heap);
				return Err(e);
			case Ok(v): v;
		};
		var recv = switch (popSlot(slots)) {
			case Err(e):
				releaseSaved(newVal, slices, heap);
				releaseSaved(idxVal, slices, heap);
				return Err(e);
			case Ok(v): v;
		};

		if (idxVal.tag != VmMemory.TAG_I32) {
			releaseSaved(newVal, slices, heap);
			releaseSaved(idxVal, slices, heap);
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "index_set index must be i32"));
		}
		if (recv.tag != VmMemory.TAG_HEAP_REF) {
			releaseSaved(newVal, slices, heap);
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "index_set receiver must be HeapRef"));
		}
		switch (VmArena.assertNotArenaHandleForL2(newVal.tag)) {
			case Ok(_):
			case Err(ae):
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("VM_EXEC_ARENA_IN_L2", ae.message));
		}
		if (heap == null) {
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for index_set"));
		}
		var objTag = switch (heap.getObjTag(recv.lo)) {
			case Err(e):
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_ARRAY) {
			releaseSaved(newVal, slices, heap);
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "index_set requires OBJ_ARRAY, got tag " + objTag));
		}
		var count = switch (heap.getMeta16(recv.lo)) {
			case Err(e):
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(m): m;
		};
		if (idxVal.lo < 0 || idxVal.lo >= count) {
			releaseSaved(newVal, slices, heap);
			releaseSaved(recv, slices, heap);
			return Err(makeErr("VM_INDEX_OOB", "index_set out of bounds: " + idxVal.lo + " (len=" + count + ")"));
		}

		var rc = switch (heap.getRefCount(recv.lo)) {
			case Err(e):
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(r): r;
		};
		var flags = switch (heap.getFlags(recv.lo)) {
			case Err(e):
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(f): f;
		};

		var metaBase = count * 4;
		var entriesBase = metaBase + META_BYTES;
		var isUniqueUnshared = (rc == 1) && ((flags & VmSlabHeap.FLAG_SHARED) == 0);

		if (isUniqueUnshared) {
			var eBase = entriesBase + idxVal.lo * ARR_ENTRY_BYTES;
			var oldElem = switch (readValAt(heap, recv.lo, eBase)) {
				case Err(e):
					releaseSaved(newVal, slices, heap);
					releaseSaved(recv, slices, heap);
					return Err(e);
				case Ok(v): v;
			};
			var newChild = ownedHeapRef(newVal, slices);
			switch (heap.writePayloadI32LE(recv.lo, idxVal.lo * 4, newChild)) {
				case Err(e):
					releaseSaved(newVal, slices, heap);
					releaseSaved(recv, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			switch (writeValAt(heap, recv.lo, eBase, newVal)) {
				case Err(e):
					releaseSaved(oldElem, slices, heap);
					releaseSaved(recv, slices, heap);
					return Err(e);
				case Ok(_):
			}
			releaseSaved(oldElem, slices, heap);
			return switch (slots.pushHeapRef(recv.lo)) {
				case Err(me):
					heap.decRef(recv.lo);
					Err(makeErr("STACK_OVERFLOW", me.message));
				case Ok(_): Ok(true);
			};
		}

		// CoW clone path when refCount > 1 or FLAG_SHARED is set
		var collKind = switch (heap.readPayloadI32LE(recv.lo, metaBase + 4)) {
			case Err(e):
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(ck): ck;
		};
		var payloadBytes = entriesBase + count * ARR_ENTRY_BYTES;
		var chargedBytes = heap.allocBytesForPayload(payloadBytes);
		var newM = VmExecCallFrame.measureSlot(heap, newVal);
		var recvD = heap.getNestingDepth(recv.lo);
		var recvN = heap.getNodeCount(recv.lo);
		var cloneDepth = newM.depth > recvD ? newM.depth : recvD;
		var cloneNodes = recvN + newM.nodes;
		switch (meter.chargeAlloc(chargedBytes, cloneDepth, cloneNodes)) {
			case Err(se):
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("FUEL_OR_ALLOC", se.message));
			case Ok(_):
		}

		var cloneFlags = VmSlabHeap.FLAG_HAS_CHILD_REFS | VmSlabHeap.FLAG_CONTAINS_COW;
		var cloneRef = switch (heap.alloc(VmSlabHeap.OBJ_ARRAY, payloadBytes, cloneFlags, count)) {
			case Err(e):
				meter.releaseAlloc(chargedBytes);
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(r): r;
		};
		heap.setGraphMetrics(cloneRef, cloneDepth, cloneNodes);
		var actualBytes = heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = heap.onFreeBytes;
					heap.onFreeBytes = null;
					heap.free(cloneRef);
					heap.onFreeBytes = prevCb;
					meter.releaseAlloc(chargedBytes);
					releaseSaved(newVal, slices, heap);
					releaseSaved(recv, slices, heap);
					return Err(makeErr("FUEL_OR_ALLOC", se.message));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}

		switch (heap.writePayloadI32LE(cloneRef, metaBase, count)) {
			case Err(e):
				heap.free(cloneRef);
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(cloneRef, metaBase + 4, collKind)) {
			case Err(e):
				heap.free(cloneRef);
				releaseSaved(newVal, slices, heap);
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}

		var newValTransferred = false;
		var i = 0;
		while (i < count) {
			var eBase = entriesBase + i * ARR_ENTRY_BYTES;
			if (i == idxVal.lo) {
				var newChild = ownedHeapRef(newVal, slices);
				switch (heap.writePayloadI32LE(cloneRef, i * 4, newChild)) {
					case Err(e):
						heap.decRef(cloneRef);
						if (!newValTransferred) {
							releaseSaved(newVal, slices, heap);
						}
						releaseSaved(recv, slices, heap);
						return Err(makeErr("HEAP_ERROR", e.message));
					case Ok(_):
				}
				newValTransferred = true;
				switch (writeValAt(heap, cloneRef, eBase, newVal)) {
					case Err(e):
						heap.decRef(cloneRef);
						if (!newValTransferred) {
							releaseSaved(newVal, slices, heap);
						}
						releaseSaved(recv, slices, heap);
						return Err(e);
					case Ok(_):
				}
			} else {
				var elem = switch (readValAt(heap, recv.lo, eBase)) {
					case Err(e):
						heap.decRef(cloneRef);
						if (!newValTransferred) {
							releaseSaved(newVal, slices, heap);
						}
						releaseSaved(recv, slices, heap);
						return Err(e);
					case Ok(v): v;
				};
				var retainedChild = switch (retainSaved(elem, slices, heap)) {
					case Err(e):
						heap.decRef(cloneRef);
						if (!newValTransferred) {
							releaseSaved(newVal, slices, heap);
						}
						releaseSaved(recv, slices, heap);
						return Err(e);
					case Ok(r): r;
				};
				switch (heap.writePayloadI32LE(cloneRef, i * 4, retainedChild)) {
					case Err(e):
						if (retainedChild != VmSlabHeap.NULL_HEAP_REF) {
							heap.decRef(retainedChild);
						}
						heap.decRef(cloneRef);
						if (!newValTransferred) {
							releaseSaved(newVal, slices, heap);
						}
						releaseSaved(recv, slices, heap);
						return Err(makeErr("HEAP_ERROR", e.message));
					case Ok(_):
				}
				switch (writeValAt(heap, cloneRef, eBase, elem)) {
					case Err(e):
						heap.decRef(cloneRef);
						if (!newValTransferred) {
							releaseSaved(newVal, slices, heap);
						}
						releaseSaved(recv, slices, heap);
						return Err(e);
					case Ok(_):
				}
			}
			i = i + 1;
		}

		// Ownership of newVal transferred to cloneRef; release original receiver ref
		releaseSaved(recv, slices, heap);
		return switch (slots.pushHeapRef(cloneRef)) {
			case Err(me):
				heap.decRef(cloneRef);
				Err(makeErr("STACK_OVERFLOW", me.message));
			case Ok(_): Ok(true);
		};
	}
}

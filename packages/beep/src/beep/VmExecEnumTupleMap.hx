package beep;

import haxe.io.Bytes;
import haxe.io.FPHelper;
import std.Result;
import beep.VmExecRecordArray.VmAggError;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmMemory.VmL1Slots;
import beep.VmSandbox.SipHash24;
import beep.VmSandbox.SipHashKey;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

/**
 * Pure Boring runtime helpers for aggregate opcodes Part 2 (0x26-0x29):
 *   enum_new, tuple_new, tuple_get, map_new (SipHash-2-4 seeded).
 *
 * Layout inside L2 Slab heap places child HeapRefs contiguously at payload
 * offset 0 .. childCount * 4 - 1 so VmSlabHeap's iterative worklist decRef
 * frees nested L2 graphs with zero host recursion.
 *
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmExecEnumTupleMap {
	public static inline var AGG_KIND_TUPLE:Int = 1;
	public static inline var ENUM_META_BYTES:Int = 8;
	public static inline var ENUM_ENTRY_BYTES:Int = 20;
	public static inline var TUPLE_META_BYTES:Int = 8;
	public static inline var TUPLE_ENTRY_BYTES:Int = 24;
	public static inline var MAP_META_BYTES:Int = 16;
	public static inline var MAP_ENTRY_BYTES:Int = 48;
	public static inline var MAP_MIN_CAPACITY:Int = 8;
	public static inline var MAP_SEED_TAG_SIPHASH24:Int = 1;
	public static inline var INVALID_ENUM_TAG_SENTINEL:Int = 0xFFFF;
	public static inline var MAX_VALID_ENUM_TAG:Int = 0xFFFE;
	public static inline var MAX_ENUM_ARGS:Int = 0x7FFF;

	static function makeErr(kind:String, message:String):VmAggError {
		return { kind: kind, message: message };
	}

	static var cachedDefaultSipKey:Null<SipHashKey> = null;
	static var defaultSipFallbackSeq:Int = 0;

	static function readCachedDefaultSipKey():Null<SipHashKey> {
		return cachedDefaultSipKey;
	}

	static function readDefaultSipFallbackSeq():Int {
		return defaultSipFallbackSeq;
	}

	static inline function readI32LE(b:Bytes, off:Int):Int {
		return b.get(off) | (b.get(off + 1) << 8) | (b.get(off + 2) << 16) | (b.get(off + 3) << 24);
	}

	/**
	 * Generates a fresh 128-bit SipHash-2-4 seed from the host CSPRNG when
	 * available, or falls back to a SHA-256 mix of a monotonic sequence counter
	 * and golden-ratio state mixing so keys remain portable across all targets.
	 */
	public static function randomSipKey():SipHashKey {
		#if sys
		if (sys.FileSystem.exists("/dev/urandom")) {
			var inp = sys.io.File.read("/dev/urandom", true);
			var keyBytes = inp.read(16);
			inp.close();
			if (keyBytes.length == 16) {
				switch (SipHash24.keyFromBytes(keyBytes)) {
					case Ok(k): return k;
					case Err(_):
				}
			}
		}
		#end
		// Split read from write to satisfy Rust P-1a static compound-op check.
		var seq = readDefaultSipFallbackSeq() + 1;
		defaultSipFallbackSeq = seq;
		var s0 = (seq * 0x9E3779B1) ^ 0x243F6A88;
		var s1 = ((seq + 1) * 0x85EBCA6B) ^ 0x85A308D3;
		var seedStr = "beep-sip:" + Std.string(seq) + ":" + Std.string(s0) + ":" + Std.string(s1);
		var digest = haxe.crypto.Sha256.make(Bytes.ofString(seedStr));
		return {
			k0Lo: readI32LE(digest, 0),
			k0Hi: readI32LE(digest, 4),
			k1Lo: readI32LE(digest, 8),
			k1Hi: readI32LE(digest, 12)
		};
	}

	/**
	 * Process-scoped default 128-bit SipHash-2-4 seed sourced from
	 * `randomSipKey()` on first access so maps created without an explicit
	 * key stay randomized across runs while sharing one default per process.
	 */
	public static function defaultSipKey():SipHashKey {
		var existing = readCachedDefaultSipKey();
		if (existing != null) {
			return existing;
		}
		var generated = randomSipKey();
		cachedDefaultSipKey = generated;
		return generated;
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

	static function writeI32LE(buf:Bytes, offset:Int, val:Int):Void {
		buf.set(offset, val & 0xFF);
		buf.set(offset + 1, (val >>> 8) & 0xFF);
		buf.set(offset + 2, (val >>> 16) & 0xFF);
		buf.set(offset + 3, (val >>> 24) & 0xFF);
	}

	static function bytesEqual(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) {
			return false;
		}
		var i = 0;
		while (i < a.length) {
			if ((a.get(i) & 0xFF) != (b.get(i) & 0xFF)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	/**
	 * Produces a canonical byte representation for map/set keys.
	 * - Float32/Float64: normalizes -0.0 to +0.0 and any NaN to canonical quiet NaN.
	 * - String/Bytes: length-prefixed UTF-8 or raw byte payload read from L2 heap.
	 * - ArenaHandle: strictly rejected under the No-L3-in-L2 invariant.
	 */
	public static function encodeCanonicalKey(
		keyVal:VmSavedSlot,
		heap:Null<VmSlabHeap>
	):Result<Bytes, VmAggError> {
		if (keyVal.tag == VmMemory.TAG_ARENA_HANDLE) {
			return Err(makeErr("VM_EXEC_ARENA_IN_L2", "cannot use L3 arena handle as L2 map key"));
		}
		if (keyVal.tag == VmMemory.TAG_UNIT) {
			var out = Bytes.alloc(1);
			out.set(0, 0x00);
			return Ok(out);
		}
		if (keyVal.tag == VmMemory.TAG_BOOL) {
			var out = Bytes.alloc(2);
			out.set(0, 0x01);
			out.set(1, keyVal.lo != 0 ? 1 : 0);
			return Ok(out);
		}
		if (keyVal.tag == VmMemory.TAG_I32) {
			var out = Bytes.alloc(5);
			out.set(0, 0x02);
			writeI32LE(out, 1, keyVal.lo);
			return Ok(out);
		}
		if (keyVal.tag == VmMemory.TAG_I64 || keyVal.tag == VmMemory.TAG_U64) {
			var out = Bytes.alloc(9);
			out.set(0, keyVal.tag == VmMemory.TAG_I64 ? 0x03 : 0x04);
			writeI32LE(out, 1, keyVal.lo);
			writeI32LE(out, 5, keyVal.hi);
			return Ok(out);
		}
		if (keyVal.tag == VmMemory.TAG_F32) {
			var bits = keyVal.lo;
			var exp = (bits >>> 23) & 0xFF;
			var mant = bits & 0x7FFFFF;
			if (exp == 0xFF && mant != 0) {
				// Canonical quiet NaN (f32)
				bits = 0x7FC00000;
			} else if ((bits & 0x7FFFFFFF) == 0) {
				// Normalize -0.0 and +0.0 to +0.0
				bits = 0;
			}
			var out = Bytes.alloc(5);
			out.set(0, 0x05);
			writeI32LE(out, 1, bits);
			return Ok(out);
		}
		if (keyVal.tag == VmMemory.TAG_F64) {
			var fBits = FPHelper.doubleToI64(keyVal.f64);
			var fLo = fBits.low;
			var fHi = fBits.high;
			var exp = (fHi >>> 20) & 0x7FF;
			var mantHi = fHi & 0xFFFFF;
			if (exp == 0x7FF && (mantHi != 0 || fLo != 0)) {
				// Canonical quiet NaN (f64)
				fLo = 0;
				fHi = 0x7FF80000;
			} else if ((fHi & 0x7FFFFFFF) == 0 && fLo == 0) {
				// Normalize -0.0 and +0.0 to +0.0
				fLo = 0;
				fHi = 0;
			}
			var out = Bytes.alloc(9);
			out.set(0, 0x06);
			writeI32LE(out, 1, fLo);
			writeI32LE(out, 5, fHi);
			return Ok(out);
		}
		if (keyVal.tag == VmMemory.TAG_OPTION_NONE) {
			var out = Bytes.alloc(1);
			out.set(0, 0x09);
			return Ok(out);
		}
		if (keyVal.tag == VmMemory.TAG_OPTION_SOME) {
			var payloadTag = keyVal.hi;
			if (payloadTag == VmMemory.TAG_UNIT) {
				var out = Bytes.alloc(2);
				out.set(0, 0x0A);
				out.set(1, 0x00);
				return Ok(out);
			}
			if (payloadTag == VmMemory.TAG_BOOL) {
				var out = Bytes.alloc(3);
				out.set(0, 0x0A);
				out.set(1, 0x01);
				out.set(2, keyVal.lo != 0 ? 1 : 0);
				return Ok(out);
			}
			if (payloadTag == VmMemory.TAG_I32) {
				var out = Bytes.alloc(6);
				out.set(0, 0x0A);
				out.set(1, 0x02);
				writeI32LE(out, 2, keyVal.lo);
				return Ok(out);
			}
			if (payloadTag == VmMemory.TAG_F32) {
				var bits = keyVal.lo;
				var exp = (bits >>> 23) & 0xFF;
				var mant = bits & 0x7FFFFF;
				if (exp == 0xFF && mant != 0) {
					// Canonical quiet NaN (f32)
					bits = 0x7FC00000;
				} else if ((bits & 0x7FFFFFFF) == 0) {
					// Normalize -0.0 and +0.0 to +0.0
					bits = 0;
				}
				var out = Bytes.alloc(6);
				out.set(0, 0x0A);
				out.set(1, 0x05);
				writeI32LE(out, 2, bits);
				return Ok(out);
			}
			return Err(makeErr("TYPE_ERROR", "unsupported inline option_some payload tag: " + payloadTag));
		}
		if (keyVal.tag == VmMemory.TAG_HEAP_REF) {
			if (heap == null) {
				return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required to hash heap key"));
			}
			var objTag = switch (heap.getObjTag(keyVal.lo)) {
				case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(t): t;
			};
			if (objTag != VmSlabHeap.OBJ_STRING && objTag != VmSlabHeap.OBJ_BYTES && objTag != VmSlabHeap.OBJ_DECIMAL128) {
				return Err(makeErr("TYPE_ERROR", "map key HeapRef must be OBJ_STRING, OBJ_BYTES, or OBJ_DECIMAL128, got tag " + objTag));
			}
			var dataLen = switch (heap.readPayloadI32LE(keyVal.lo, 0)) {
				case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(n): n;
			};
			if (dataLen < 0) {
				return Err(makeErr("HEAP_ERROR", "negative length in string/bytes key"));
			}
			var raw = switch (heap.readPayloadBytes(keyVal.lo, 4, dataLen)) {
				case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(b): b;
			};
			if (objTag == VmSlabHeap.OBJ_DECIMAL128) {
				var decRes = VmDecimal.parseBytes(raw);
				var canonBytes = switch (decRes) {
					case Ok(dv): Bytes.ofString(VmDecimal.canonicalKeyString(dv));
					case Err(_): raw;
				};
				var cLen = canonBytes.length;
				var out = Bytes.alloc(5 + cLen);
				out.set(0, 0x0B);
				writeI32LE(out, 1, cLen);
				if (cLen > 0) {
					out.blit(5, canonBytes, 0, cLen);
				}
				return Ok(out);
			}
			var out = Bytes.alloc(5 + dataLen);
			out.set(0, objTag == VmSlabHeap.OBJ_STRING ? 0x07 : 0x08);
			writeI32LE(out, 1, dataLen);
			if (dataLen > 0) {
				out.blit(5, raw, 0, dataLen);
			}
			return Ok(out);
		}
		return Err(makeErr("TYPE_ERROR", "unsupported map key slot tag: " + keyVal.tag));
	}

	/**
	 * Executes OP_ENUM_NEW (0x26).
	 * Operand packing: variantIdx = packed & 0xFFFF, argCount = (packed >>> 16) & 0xFFFF.
	 * Rejects variantIdx == 0xFFFF or argCount > MAX_ENUM_ARGS deterministically.
	 */
	public static function execEnumNew(
		variantIdx:Int,
		argCount:Int,
		slots:VmL1Slots,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable
	):Result<Bool, VmAggError> {
		if (variantIdx < 0 || variantIdx > MAX_VALID_ENUM_TAG) {
			return Err(makeErr("INVALID_ENUM_TAG", "enum_new invalid variant tag: " + variantIdx));
		}
		if (argCount < 0 || argCount > MAX_ENUM_ARGS || argCount > VmSlabHeap.MAX_CHILD_REFS_U16) {
			return Err(makeErr("INVALID_OPCODE", "enum_new argCount out of bounds: " + argCount));
		}
		if (slots.top < argCount) {
			return Err(makeErr("STACK_UNDERFLOW", "enum_new requires " + argCount + " stack values"));
		}

		var vals:Array<VmSavedSlot> = [];
		var k = 0;
		while (k < argCount) {
			vals.push({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			k = k + 1;
		}
		var idx = argCount - 1;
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

		var c = 0;
		while (c < argCount) {
			switch (VmArena.assertNotArenaHandleForL2(vals[c].tag)) {
				case Ok(_):
				case Err(ae):
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("VM_EXEC_ARENA_IN_L2", ae.message));
			}
			c = c + 1;
		}

		if (heap == null) {
			releaseSavedArray(vals, slices, heap);
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for enum_new"));
		}

		var metaBase = argCount * 4;
		var entriesBase = metaBase + ENUM_META_BYTES;
		var payloadBytes = entriesBase + argCount * ENUM_ENTRY_BYTES;
		var chargedBytes = heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlots(heap, vals);
		switch (meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("FUEL_OR_ALLOC", se.message));
			case Ok(_):
		}

		var flags = (argCount > 0 ? VmSlabHeap.FLAG_HAS_CHILD_REFS : 0) | VmSlabHeap.FLAG_FROZEN;
		var objRef = switch (heap.alloc(VmSlabHeap.OBJ_VARIANT, payloadBytes, flags, argCount)) {
			case Err(e):
				meter.releaseAlloc(chargedBytes);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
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
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("FUEL_OR_ALLOC", se.message));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}

		switch (heap.writePayloadI32LE(objRef, metaBase, argCount)) {
			case Err(e):
				heap.free(objRef);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(objRef, metaBase + 4, variantIdx)) {
			case Err(e):
				heap.free(objRef);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}

		var i = 0;
		while (i < argCount) {
			var childRef = ownedHeapRef(vals[i], slices);
			switch (heap.writePayloadI32LE(objRef, i * 4, childRef)) {
				case Err(e):
					heap.free(objRef);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			switch (writeValAt(heap, objRef, entriesBase + i * ENUM_ENTRY_BYTES, vals[i])) {
				case Err(e):
					heap.free(objRef);
					releaseSavedArray(vals, slices, heap);
					return Err(e);
				case Ok(_):
			}
			i = i + 1;
		}

		return switch (slots.pushHeapRef(objRef)) {
			case Err(me):
				heap.decRef(objRef);
				Err(makeErr("STACK_OVERFLOW", me.message));
			case Ok(_): Ok(true);
		};
	}

	/**
	 * Reads the variant tag of an OBJ_VARIANT on the L2 heap.
	 */
	public static function readEnumTag(enumRef:Int, heap:VmSlabHeap):Result<Int, VmAggError> {
		var objTag = switch (heap.getObjTag(enumRef)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_VARIANT) {
			return Err(makeErr("TYPE_ERROR", "expected OBJ_VARIANT, got tag " + objTag));
		}
		var argCount = switch (heap.getMeta16(enumRef)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(m): m;
		};
		return switch (heap.readPayloadI32LE(enumRef, argCount * 4 + 4)) {
			case Err(e): Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): Ok(v);
		};
	}

	/**
	 * Reads the payload value at payloadIdx of an OBJ_VARIANT on the L2 heap.
	 */
	public static function readEnumPayload(enumRef:Int, payloadIdx:Int, heap:VmSlabHeap):Result<VmSavedSlot, VmAggError> {
		var objTag = switch (heap.getObjTag(enumRef)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_VARIANT) {
			return Err(makeErr("TYPE_ERROR", "expected OBJ_VARIANT, got tag " + objTag));
		}
		var argCount = switch (heap.getMeta16(enumRef)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(m): m;
		};
		if (payloadIdx < 0 || payloadIdx >= argCount) {
			return Err(makeErr("VM_INDEX_OOB", "enum payload index out of bounds: " + payloadIdx + " (len=" + argCount + ")"));
		}
		return readValAt(heap, enumRef, argCount * 4 + ENUM_META_BYTES + payloadIdx * ENUM_ENTRY_BYTES);
	}

	/**
	 * Executes OP_TUPLE_NEW (0x27).
	 * Stored as OBJ_RECORD with AGG_KIND_TUPLE (1) so tuple_get distinguishes
	 * tuples from named records while preserving iterative decRef cleanup.
	 */
	public static function execTupleNew(
		elemCount:Int,
		layout:Array<Int>,
		slots:VmL1Slots,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable
	):Result<Bool, VmAggError> {
		if (elemCount < 0 || layout.length != elemCount) {
			return Err(makeErr("INVALID_OPCODE", "tuple_new field layout count mismatch"));
		}
		if (slots.top < elemCount) {
			return Err(makeErr("STACK_UNDERFLOW", "tuple_new requires " + elemCount + " stack values"));
		}

		var vals:Array<VmSavedSlot> = [];
		var k = 0;
		while (k < elemCount) {
			vals.push({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			k = k + 1;
		}
		var idx = elemCount - 1;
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

		var c = 0;
		while (c < elemCount) {
			switch (VmArena.assertNotArenaHandleForL2(vals[c].tag)) {
				case Ok(_):
				case Err(ae):
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("VM_EXEC_ARENA_IN_L2", ae.message));
			}
			c = c + 1;
		}

		if (heap == null) {
			releaseSavedArray(vals, slices, heap);
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for tuple_new"));
		}
		if (elemCount > VmSlabHeap.MAX_CHILD_REFS_U16) {
			releaseSavedArray(vals, slices, heap);
			return Err(makeErr("HEAP_ERROR", "tuple_new element count exceeds u16 child ref capacity"));
		}

		var metaBase = elemCount * 4;
		var entriesBase = metaBase + TUPLE_META_BYTES;
		var payloadBytes = entriesBase + elemCount * TUPLE_ENTRY_BYTES;
		var chargedBytes = heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlots(heap, vals);
		switch (meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("FUEL_OR_ALLOC", se.message));
			case Ok(_):
		}

		var flags = (elemCount > 0 ? VmSlabHeap.FLAG_HAS_CHILD_REFS : 0) | VmSlabHeap.FLAG_FROZEN;
		var tupRef = switch (heap.alloc(VmSlabHeap.OBJ_RECORD, payloadBytes, flags, elemCount)) {
			case Err(e):
				meter.releaseAlloc(chargedBytes);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(r): r;
		};
		heap.setGraphMetrics(tupRef, metrics.depth, metrics.nodes);
		var actualBytes = heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = heap.onFreeBytes;
					heap.onFreeBytes = null;
					heap.free(tupRef);
					heap.onFreeBytes = prevCb;
					meter.releaseAlloc(chargedBytes);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("FUEL_OR_ALLOC", se.message));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}

		switch (heap.writePayloadI32LE(tupRef, metaBase, elemCount)) {
			case Err(e):
				heap.free(tupRef);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(tupRef, metaBase + 4, AGG_KIND_TUPLE)) {
			case Err(e):
				heap.free(tupRef);
				releaseSavedArray(vals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}

		var i = 0;
		while (i < elemCount) {
			var childRef = ownedHeapRef(vals[i], slices);
			switch (heap.writePayloadI32LE(tupRef, i * 4, childRef)) {
				case Err(e):
					heap.free(tupRef);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			var eBase = entriesBase + i * TUPLE_ENTRY_BYTES;
			switch (heap.writePayloadI32LE(tupRef, eBase, layout[i])) {
				case Err(e):
					heap.free(tupRef);
					releaseSavedArray(vals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			switch (writeValAt(heap, tupRef, eBase + 4, vals[i])) {
				case Err(e):
					heap.free(tupRef);
					releaseSavedArray(vals, slices, heap);
					return Err(e);
				case Ok(_):
			}
			i = i + 1;
		}

		return switch (slots.pushHeapRef(tupRef)) {
			case Err(me):
				heap.decRef(tupRef);
				Err(makeErr("STACK_OVERFLOW", me.message));
			case Ok(_): Ok(true);
		};
	}

	/**
	 * Executes OP_TUPLE_GET (0x28).
	 * Traps deterministically on non-tuple receiver or out-of-bounds elemIdx.
	 */
	public static function execTupleGet(
		elemIdx:Int,
		slots:VmL1Slots,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable
	):Result<Bool, VmAggError> {
		var recv = switch (popSlot(slots)) {
			case Err(e): return Err(e);
			case Ok(v): v;
		};
		if (recv.tag == VmMemory.TAG_OPTION_SOME && elemIdx == 0) {
			return switch (slots.pushRaw(recv.hi, recv.lo, 0, recv.f64)) {
				case Err(e):
					releaseSaved(recv, slices, heap);
					Err(makeErr("STACK_OVERFLOW", e.message));
				case Ok(_): Ok(true);
			};
		}
		if (recv.tag != VmMemory.TAG_HEAP_REF) {
			releaseSaved(recv, slices, heap);
			return Err(makeErr("TYPE_ERROR", "tuple_get requires tuple HeapRef"));
		}
		if (heap == null) {
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for tuple_get"));
		}
		var objTag = switch (heap.getObjTag(recv.lo)) {
			case Err(e):
				releaseSaved(recv, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(t): t;
		};
		var outVal:VmSavedSlot;
		if (objTag == VmSlabHeap.OBJ_VARIANT) {
			outVal = switch (readEnumPayload(recv.lo, elemIdx, heap)) {
				case Err(e):
					releaseSaved(recv, slices, heap);
					return Err(e);
				case Ok(v): v;
			};
		} else {
			if (objTag != VmSlabHeap.OBJ_RECORD) {
				releaseSaved(recv, slices, heap);
				return Err(makeErr("TYPE_ERROR", "tuple_get requires tuple object, got tag " + objTag));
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
				case Ok(k): k;
			};
			if (aggKind != AGG_KIND_TUPLE) {
				releaseSaved(recv, slices, heap);
				return Err(makeErr("TYPE_ERROR", "tuple_get requires tuple object, got aggKind " + aggKind));
			}
			if (elemIdx < 0 || elemIdx >= count) {
				releaseSaved(recv, slices, heap);
				return Err(makeErr("VM_INDEX_OOB", "tuple_get index out of bounds: " + elemIdx + " (len=" + count + ")"));
			}
			var entriesBase = count * 4 + TUPLE_META_BYTES;
			outVal = switch (readValAt(heap, recv.lo, entriesBase + elemIdx * TUPLE_ENTRY_BYTES + 4)) {
				case Err(e):
					releaseSaved(recv, slices, heap);
					return Err(e);
				case Ok(v): v;
			};
		}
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

	/**
	 * Executes OP_MAP_NEW (0x29) using SipHash-2-4 seeded hashing and canonical
	 * key encoding (-0.0 -> +0.0, all NaNs -> canonical quiet NaN).
	 * Duplicate canonical keys overwrite earlier values and release superseded refs.
	 */
	public static function execMapNew(
		entryCount:Int,
		sipKey:SipHashKey,
		slots:VmL1Slots,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap>,
		slices:VmExec.VmSliceTable
	):Result<Bool, VmAggError> {
		if (entryCount < 0) {
			return Err(makeErr("INVALID_OPCODE", "map_new entryCount must be >= 0"));
		}
		if (entryCount > (VmSlabHeap.MAX_CHILD_REFS_U16 >>> 1)) {
			return Err(makeErr("HEAP_ERROR", "map_new entry count exceeds u16 child ref capacity"));
		}
		var needed = entryCount * 2;
		if (slots.top < needed) {
			return Err(makeErr("STACK_UNDERFLOW", "map_new requires " + needed + " stack values"));
		}

		var rawKeys:Array<VmSavedSlot> = [];
		var rawVals:Array<VmSavedSlot> = [];
		var k = 0;
		while (k < entryCount) {
			rawKeys.push({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			rawVals.push({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			k = k + 1;
		}
		var idx = entryCount - 1;
		while (idx >= 0) {
			switch (popSlot(slots)) {
				case Err(e):
					releaseSavedArray(rawKeys, slices, heap);
					releaseSavedArray(rawVals, slices, heap);
					return Err(e);
				case Ok(v):
					rawVals[idx] = v;
			}
			switch (popSlot(slots)) {
				case Err(e):
					releaseSavedArray(rawKeys, slices, heap);
					releaseSavedArray(rawVals, slices, heap);
					return Err(e);
				case Ok(kv):
					rawKeys[idx] = kv;
			}
			idx = idx - 1;
		}

		// Hard No-L3-in-L2 check for all keys and values before any allocation
		var c = 0;
		while (c < entryCount) {
			switch (VmArena.assertNotArenaHandleForL2(rawKeys[c].tag)) {
				case Ok(_):
				case Err(ae):
					releaseSavedArray(rawKeys, slices, heap);
					releaseSavedArray(rawVals, slices, heap);
					return Err(makeErr("VM_EXEC_ARENA_IN_L2", ae.message));
			}
			switch (VmArena.assertNotArenaHandleForL2(rawVals[c].tag)) {
				case Ok(_):
				case Err(ae):
					releaseSavedArray(rawKeys, slices, heap);
					releaseSavedArray(rawVals, slices, heap);
					return Err(makeErr("VM_EXEC_ARENA_IN_L2", ae.message));
			}
			c = c + 1;
		}

		if (heap == null) {
			releaseSavedArray(rawKeys, slices, heap);
			releaseSavedArray(rawVals, slices, heap);
			return Err(makeErr("HEAP_REQUIRED", "L2 Slab heap required for map_new"));
		}

		// Canonicalize, SipHash-2-4 hash, and deduplicate entries
		var uniqKeys:Array<VmSavedSlot> = [];
		var uniqVals:Array<VmSavedSlot> = [];
		var uniqCanon:Array<Bytes> = [];
		var uniqHashLo:Array<Int> = [];
		var uniqHashHi:Array<Int> = [];

		var ei = 0;
		while (ei < entryCount) {
			var canon = switch (encodeCanonicalKey(rawKeys[ei], heap)) {
				case Err(e):
					// Release remaining raw entries not yet moved into uniq*
					var r = ei;
					while (r < entryCount) {
						releaseSaved(rawKeys[r], slices, heap);
						releaseSaved(rawVals[r], slices, heap);
						r = r + 1;
					}
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(e);
				case Ok(b): b;
			};
			var hash = SipHash24.hashBytes(sipKey, canon);
			var foundIdx = -1;
			var ui = 0;
			while (ui < uniqCanon.length) {
				if (uniqHashLo[ui] == hash.lo && uniqHashHi[ui] == hash.hi && bytesEqual(uniqCanon[ui], canon)) {
					foundIdx = ui;
					break;
				}
				ui = ui + 1;
			}
			if (foundIdx >= 0) {
				// Release superseded key and value; retain newest pair
				releaseSaved(uniqKeys[foundIdx], slices, heap);
				releaseSaved(uniqVals[foundIdx], slices, heap);
				uniqKeys[foundIdx] = rawKeys[ei];
				uniqVals[foundIdx] = rawVals[ei];
			} else {
				uniqKeys.push(rawKeys[ei]);
				uniqVals.push(rawVals[ei]);
				uniqCanon.push(canon);
				uniqHashLo.push(hash.lo);
				uniqHashHi.push(hash.hi);
			}
			ei = ei + 1;
		}

		var uniqCount = uniqKeys.length;
		var childCount = uniqCount * 2;
		var capacity = MAP_MIN_CAPACITY;
		var neededCap = uniqCount * 2 + 1;
		while (capacity < neededCap) {
			capacity = capacity << 1;
		}

		var metaBase = childCount * 4;
		var entriesBase = metaBase + MAP_META_BYTES;
		var hashBase = entriesBase + uniqCount * MAP_ENTRY_BYTES;
		var payloadBytes = hashBase + capacity * 4;
		var chargedBytes = heap.allocBytesForPayload(payloadBytes);

		var metrics = VmExecCallFrame.measureSlotPairs(heap, uniqKeys, uniqVals);
		switch (meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				releaseSavedArray(uniqKeys, slices, heap);
				releaseSavedArray(uniqVals, slices, heap);
				return Err(makeErr("FUEL_OR_ALLOC", se.message));
			case Ok(_):
		}

		var flags = (childCount > 0 ? VmSlabHeap.FLAG_HAS_CHILD_REFS : 0) | VmSlabHeap.FLAG_FROZEN;
		var mapRef = switch (heap.alloc(VmSlabHeap.OBJ_MAP, payloadBytes, flags, childCount)) {
			case Err(e):
				meter.releaseAlloc(chargedBytes);
				releaseSavedArray(uniqKeys, slices, heap);
				releaseSavedArray(uniqVals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(r): r;
		};
		heap.setGraphMetrics(mapRef, metrics.depth, metrics.nodes);
		var actualBytes = heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = heap.onFreeBytes;
					heap.onFreeBytes = null;
					heap.free(mapRef);
					heap.onFreeBytes = prevCb;
					meter.releaseAlloc(chargedBytes);
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(makeErr("FUEL_OR_ALLOC", se.message));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}

		// Write metadata header
		switch (heap.writePayloadI32LE(mapRef, metaBase, uniqCount)) {
			case Err(e):
				heap.free(mapRef);
				releaseSavedArray(uniqKeys, slices, heap);
				releaseSavedArray(uniqVals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(mapRef, metaBase + 4, MAP_SEED_TAG_SIPHASH24)) {
			case Err(e):
				heap.free(mapRef);
				releaseSavedArray(uniqKeys, slices, heap);
				releaseSavedArray(uniqVals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(mapRef, metaBase + 8, capacity)) {
			case Err(e):
				heap.free(mapRef);
				releaseSavedArray(uniqKeys, slices, heap);
				releaseSavedArray(uniqVals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}
		switch (heap.writePayloadI32LE(mapRef, metaBase + 12, hashBase)) {
			case Err(e):
				heap.free(mapRef);
				releaseSavedArray(uniqKeys, slices, heap);
				releaseSavedArray(uniqVals, slices, heap);
				return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(_):
		}

		// Initialize hash table slots to -1 (empty)
		var hi = 0;
		while (hi < capacity) {
			switch (heap.writePayloadI32LE(mapRef, hashBase + hi * 4, -1)) {
				case Err(e):
					heap.free(mapRef);
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			hi = hi + 1;
		}

		// Write contiguous child refs, entry payloads, and probe slots
		var mask = capacity - 1;
		var i = 0;
		while (i < uniqCount) {
			var kChild = ownedHeapRef(uniqKeys[i], slices);
			var vChild = ownedHeapRef(uniqVals[i], slices);
			switch (heap.writePayloadI32LE(mapRef, (i * 2) * 4, kChild)) {
				case Err(e):
					heap.free(mapRef);
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			switch (heap.writePayloadI32LE(mapRef, (i * 2 + 1) * 4, vChild)) {
				case Err(e):
					heap.free(mapRef);
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			var eBase = entriesBase + i * MAP_ENTRY_BYTES;
			switch (heap.writePayloadI32LE(mapRef, eBase, uniqHashLo[i])) {
				case Err(e):
					heap.free(mapRef);
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			switch (heap.writePayloadI32LE(mapRef, eBase + 4, uniqHashHi[i])) {
				case Err(e):
					heap.free(mapRef);
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(_):
			}
			switch (writeValAt(heap, mapRef, eBase + 8, uniqKeys[i])) {
				case Err(e):
					heap.free(mapRef);
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(e);
				case Ok(_):
			}
			switch (writeValAt(heap, mapRef, eBase + 28, uniqVals[i])) {
				case Err(e):
					heap.free(mapRef);
					releaseSavedArray(uniqKeys, slices, heap);
					releaseSavedArray(uniqVals, slices, heap);
					return Err(e);
				case Ok(_):
			}

			var slotIdx = uniqHashLo[i] & mask;
			var probes = 0;
			while (probes < capacity) {
				var cur = switch (heap.readPayloadI32LE(mapRef, hashBase + slotIdx * 4)) {
					case Err(e):
						heap.free(mapRef);
						releaseSavedArray(uniqKeys, slices, heap);
						releaseSavedArray(uniqVals, slices, heap);
						return Err(makeErr("HEAP_ERROR", e.message));
					case Ok(v): v;
				};
				if (cur == -1) {
					switch (heap.writePayloadI32LE(mapRef, hashBase + slotIdx * 4, i)) {
						case Err(e):
							heap.free(mapRef);
							releaseSavedArray(uniqKeys, slices, heap);
							releaseSavedArray(uniqVals, slices, heap);
							return Err(makeErr("HEAP_ERROR", e.message));
						case Ok(_):
					}
					break;
				}
				slotIdx = (slotIdx + 1) & mask;
				probes = probes + 1;
			}
			i = i + 1;
		}

		return switch (slots.pushHeapRef(mapRef)) {
			case Err(me):
				heap.decRef(mapRef);
				Err(makeErr("STACK_OVERFLOW", me.message));
			case Ok(_): Ok(true);
		};
	}

	/**
	 * Looks up a canonical key inside an OBJ_MAP using the supplied SipHash-2-4 seed.
	 * Returns Ok(null) when the key is absent.
	 */
	public static function mapLookup(
		mapRef:Int,
		keyVal:VmSavedSlot,
		sipKey:SipHashKey,
		heap:VmSlabHeap
	):Result<Null<VmSavedSlot>, VmAggError> {
		var objTag = switch (heap.getObjTag(mapRef)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_MAP) {
			return Err(makeErr("TYPE_ERROR", "expected OBJ_MAP, got tag " + objTag));
		}
		var childCount = switch (heap.getMeta16(mapRef)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(m): m;
		};
		var metaBase = childCount * 4;
		var uniqCount = switch (heap.readPayloadI32LE(mapRef, metaBase)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		if (uniqCount == 0) {
			return Ok(null);
		}
		var capacity = switch (heap.readPayloadI32LE(mapRef, metaBase + 8)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		var hashBase = switch (heap.readPayloadI32LE(mapRef, metaBase + 12)) {
			case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
			case Ok(v): v;
		};
		var canon = switch (encodeCanonicalKey(keyVal, heap)) {
			case Err(e): return Err(e);
			case Ok(b): b;
		};
		var hash = SipHash24.hashBytes(sipKey, canon);
		var mask = capacity - 1;
		var entriesBase = metaBase + MAP_META_BYTES;
		var slotIdx = hash.lo & mask;
		var probes = 0;
		while (probes < capacity) {
			var eIdx = switch (heap.readPayloadI32LE(mapRef, hashBase + slotIdx * 4)) {
				case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(v): v;
			};
			if (eIdx == -1) {
				return Ok(null);
			}
			var eBase = entriesBase + eIdx * MAP_ENTRY_BYTES;
			var hLo = switch (heap.readPayloadI32LE(mapRef, eBase)) {
				case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(v): v;
			};
			var hHi = switch (heap.readPayloadI32LE(mapRef, eBase + 4)) {
				case Err(e): return Err(makeErr("HEAP_ERROR", e.message));
				case Ok(v): v;
			};
			if (hLo == hash.lo && hHi == hash.hi) {
				var storedKey = switch (readValAt(heap, mapRef, eBase + 8)) {
					case Err(e): return Err(e);
					case Ok(v): v;
				};
				var storedCanon = switch (encodeCanonicalKey(storedKey, heap)) {
					case Err(e): return Err(e);
					case Ok(b): b;
				};
				if (bytesEqual(storedCanon, canon)) {
					var val = switch (readValAt(heap, mapRef, eBase + 28)) {
						case Err(e): return Err(e);
						case Ok(v): v;
					};
					return Ok(val);
				}
			}
			slotIdx = (slotIdx + 1) & mask;
			probes = probes + 1;
		}
		return Ok(null);
	}
}

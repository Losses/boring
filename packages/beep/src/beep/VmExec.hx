package beep;

import haxe.io.Bytes;
import haxe.io.FPHelper;
import std.Result;
import beep.VmArena.VmArenaTable;
import beep.VmDefer;
import beep.VmDefer.DeferStack;
import beep.VmExecRecordArray.VmAggError;
import beep.VmExecRecordArray.VmClassFieldTable;
import beep.VmExecRecordArray;
import beep.VmExecEnumTupleMap;
import beep.VmExecCallFrame;
import beep.VmExecClosureLoop;
import beep.VmExecDyn;
import beep.VmExecDyn.VmDynVtableTable;
import beep.VmExecErr;
import beep.VmExecErr.VmFaultFrame;
import beep.VmExecCallFrame.VmCallFrame;
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmInoutBinding;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmMemoryLimitError;
import beep.VmSandbox.ExternalBufHandle;
import beep.VmSandbox.ExternalBufTable;
import beep.VmSandbox.SandboxError;
import beep.VmSandbox.SipHashKey;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

enum VmExecErrorCode {
	VM_EXEC_INVALID_OPCODE;
	VM_EXEC_INVALID_BOOL;
	VM_EXEC_FUEL_EXHAUSTED;
	VM_EXEC_STACK_OVERFLOW;
	VM_EXEC_STACK_UNDERFLOW;
	VM_EXEC_MEMORY_ERROR;
	VM_EXEC_FN_NOT_FOUND;
	VM_EXEC_PANIC;
	VM_EXEC_DIV_BY_ZERO;
	VM_EXEC_TYPE_ERROR;
	VM_EXEC_CONST_ERROR;
	VM_EXEC_HEAP_REQUIRED;
	VM_EXEC_HEAP_ERROR;
	VM_EXEC_LOCAL_SLOT_OOB;
	VM_EXEC_FRAME_TOO_LARGE;
	VM_EXEC_SLICE_OOB;
	VM_EXEC_SLICE_INVALID;
	VM_INDEX_OOB;
	VM_STALE_ARENA_HANDLE;
	VM_EXEC_IMMUTABLE_RECORD;
	VM_EXEC_FIELD_NOT_FOUND;
	VM_EXEC_ARENA_IN_L2;
	VM_EXEC_INVALID_ENUM_TAG;
	VM_EXEC_INVALID_CALL_KIND;
	VM_EXEC_INVALID_BRANCH_KIND;
	VM_EXEC_INVALID_JUMP_TARGET;
	VM_EXEC_HOST_UNMAPPED;
	VM_EXEC_INVALID_LAMBDA_KIND;
	VM_EXEC_INVALID_LOOP_DEPTH;
	VM_EXEC_MATCH_ARITY_MISMATCH;
	VM_EXEC_INVALID_FAULT_BOUNDARY;
	VM_EXEC_DYN_IFACE_MISMATCH;
	VM_EXEC_DYN_METHOD_NOT_FOUND;
}

typedef VmSliceView = {
	kind:Int,
	backingId:Int,
	backingGen:Int,
	start:Int,
	len:Int,
	readOnly:Bool
}

class VmSliceTable {
	public var views:Array<VmSliceView>;

	public function new() {
		this.views = [];
	}

	public function add(view:VmSliceView):Int {
		var idx = this.views.length;
		this.views.push(view);
		return idx;
	}

	public function get(idx:Int):Null<VmSliceView> {
		if (idx < 0 || idx >= this.views.length) {
			return null;
		}
		return this.views[idx];
	}

	public function count():Int {
		return this.views.length;
	}
}

typedef VmExecError = {
	code:VmExecErrorCode,
	message:String,
	fnIdx:Int,
	pc:Int,
	opcode:Int
}

typedef VmExecStats = {
	executedOps:Int,
	finalPc:Int,
	remainingFuel:Int,
	stackTop:Int
}

typedef VmExecResult = {
	slots:VmL1Slots,
	stats:VmExecStats
}

/**
 * Flat integer dispatch loop for BeepVM writing directly into unboxed L1
 * parallel-array frame slots (tags, lo, hi, f64) and L2 Slab heap with zero
 * per-instruction closure allocation and strict vmFuel metering.
 * Zero std.StringBuf, zero Int/String switch, explicit invalid-opcode trap fallback,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports,
 * zero OP_NOP, zero OP_FMA.
 */
class VmExec {
	public static inline var INT32_MIN:Int = -2147483647 - 1;
	public static inline var INT32_MAX:Int = 2147483647;
	static inline var INT32_MIN_F:Float = -2147483648.0;
	static inline var INT32_MAX_F:Float = 2147483647.0;
	static inline var TWO_POW_32:Float = 4294967296.0;

	public static function errorCodeName(code:VmExecErrorCode):String {
		return switch (code) {
			case VM_EXEC_INVALID_OPCODE: "VM_EXEC_INVALID_OPCODE";
			case VM_EXEC_INVALID_BOOL: "VM_EXEC_INVALID_BOOL";
			case VM_EXEC_FUEL_EXHAUSTED: "VM_EXEC_FUEL_EXHAUSTED";
			case VM_EXEC_STACK_OVERFLOW: "VM_EXEC_STACK_OVERFLOW";
			case VM_EXEC_STACK_UNDERFLOW: "VM_EXEC_STACK_UNDERFLOW";
			case VM_EXEC_MEMORY_ERROR: "VM_EXEC_MEMORY_ERROR";
			case VM_EXEC_FN_NOT_FOUND: "VM_EXEC_FN_NOT_FOUND";
			case VM_EXEC_PANIC: "VM_EXEC_PANIC";
			case VM_EXEC_DIV_BY_ZERO: "VM_EXEC_DIV_BY_ZERO";
			case VM_EXEC_TYPE_ERROR: "VM_EXEC_TYPE_ERROR";
			case VM_EXEC_CONST_ERROR: "VM_EXEC_CONST_ERROR";
			case VM_EXEC_HEAP_REQUIRED: "VM_EXEC_HEAP_REQUIRED";
			case VM_EXEC_HEAP_ERROR: "VM_EXEC_HEAP_ERROR";
			case VM_EXEC_LOCAL_SLOT_OOB: "VM_EXEC_LOCAL_SLOT_OOB";
			case VM_EXEC_FRAME_TOO_LARGE: "VM_EXEC_FRAME_TOO_LARGE";
			case VM_EXEC_SLICE_OOB: "VM_EXEC_SLICE_OOB";
			case VM_EXEC_SLICE_INVALID: "VM_EXEC_SLICE_INVALID";
			case VM_INDEX_OOB: "VM_INDEX_OOB";
			case VM_STALE_ARENA_HANDLE: "VM_STALE_ARENA_HANDLE";
			case VM_EXEC_IMMUTABLE_RECORD: "VM_EXEC_IMMUTABLE_RECORD";
			case VM_EXEC_FIELD_NOT_FOUND: "VM_EXEC_FIELD_NOT_FOUND";
			case VM_EXEC_ARENA_IN_L2: "VM_EXEC_ARENA_IN_L2";
			case VM_EXEC_INVALID_ENUM_TAG: "VM_EXEC_INVALID_ENUM_TAG";
			case VM_EXEC_INVALID_CALL_KIND: "VM_EXEC_INVALID_CALL_KIND";
			case VM_EXEC_INVALID_BRANCH_KIND: "VM_EXEC_INVALID_BRANCH_KIND";
			case VM_EXEC_INVALID_JUMP_TARGET: "VM_EXEC_INVALID_JUMP_TARGET";
			case VM_EXEC_HOST_UNMAPPED: "VM_EXEC_HOST_UNMAPPED";
			case VM_EXEC_INVALID_LAMBDA_KIND: "VM_EXEC_INVALID_LAMBDA_KIND";
			case VM_EXEC_INVALID_LOOP_DEPTH: "VM_EXEC_INVALID_LOOP_DEPTH";
			case VM_EXEC_MATCH_ARITY_MISMATCH: "VM_EXEC_MATCH_ARITY_MISMATCH";
			case VM_EXEC_INVALID_FAULT_BOUNDARY: "VM_EXEC_INVALID_FAULT_BOUNDARY";
			case VM_EXEC_DYN_IFACE_MISMATCH: "VM_EXEC_DYN_IFACE_MISMATCH";
			case VM_EXEC_DYN_METHOD_NOT_FOUND: "VM_EXEC_DYN_METHOD_NOT_FOUND";
		};
	}

	static function mapAggErr(err:VmAggError, fnIdx:Int, pc:Int, opcode:Int):VmExecError {
		var code = if (err.kind == "VM_INDEX_OOB") {
			VM_INDEX_OOB;
		} else if (err.kind == "VM_STALE_ARENA_HANDLE") {
			VM_STALE_ARENA_HANDLE;
		} else if (err.kind == "IMMUTABLE_RECORD") {
			VM_EXEC_IMMUTABLE_RECORD;
		} else if (err.kind == "FIELD_NOT_FOUND") {
			VM_EXEC_FIELD_NOT_FOUND;
		} else if (err.kind == "VM_EXEC_ARENA_IN_L2") {
			VM_EXEC_ARENA_IN_L2;
		} else if (err.kind == "INVALID_ENUM_TAG") {
			VM_EXEC_INVALID_ENUM_TAG;
		} else if (err.kind == "STACK_UNDERFLOW") {
			VM_EXEC_STACK_UNDERFLOW;
		} else if (err.kind == "STACK_OVERFLOW") {
			VM_EXEC_STACK_OVERFLOW;
		} else if (err.kind == "HEAP_REQUIRED") {
			VM_EXEC_HEAP_REQUIRED;
		} else if (err.kind == "TYPE_ERROR") {
			VM_EXEC_TYPE_ERROR;
		} else if (err.kind == "FUEL_OR_ALLOC") {
			VM_EXEC_MEMORY_ERROR;
		} else if (err.kind == "INVALID_OPCODE") {
			VM_EXEC_INVALID_OPCODE;
		} else {
			VM_EXEC_HEAP_ERROR;
		};
		return makeErr(code, err.message, fnIdx, pc, opcode);
	}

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

	static function mapMemoryErr(err:VmMemoryLimitError, fnIdx:Int, pc:Int, opcode:Int):VmExecError {
		var code = switch (err.code) {
			case VM_MEM_STACK_OVERFLOW: VM_EXEC_STACK_OVERFLOW;
			case VM_MEM_STACK_UNDERFLOW: VM_EXEC_STACK_UNDERFLOW;
			case VM_MEM_INVALID_CONFIG: VM_EXEC_MEMORY_ERROR;
			case VM_MEM_OUT_OF_MEMORY: VM_EXEC_MEMORY_ERROR;
			case VM_MEM_INVALID_PAGE: VM_EXEC_MEMORY_ERROR;
			case VM_MEM_OOB_ACCESS: VM_EXEC_MEMORY_ERROR;
			case VM_MEM_REF_OUT_OF_RANGE: VM_EXEC_MEMORY_ERROR;
			case VM_MEM_INVALID_SLOT: VM_EXEC_MEMORY_ERROR;
			case VM_MEM_TYPE_MISMATCH: VM_EXEC_MEMORY_ERROR;
		};
		return makeErr(code, err.message, fnIdx, pc, opcode);
	}

	static function mapFuelErr(err:SandboxError, fnIdx:Int, pc:Int, opcode:Int):VmExecError {
		var code = switch (err.code) {
			case VM_FUEL_EXHAUSTED: VM_EXEC_FUEL_EXHAUSTED;
			case VM_INVALID_CONFIG: VM_EXEC_MEMORY_ERROR;
			case VM_NATIVE_EPOCH_CANCELLED: VM_EXEC_PANIC;
			case VM_ALLOC_LIMIT_EXCEEDED: VM_EXEC_MEMORY_ERROR;
			case VM_ALLOC_DEPTH_EXCEEDED: VM_EXEC_MEMORY_ERROR;
			case VM_ALLOC_NODE_LIMIT_EXCEEDED: VM_EXEC_MEMORY_ERROR;
			case VM_EXT_BUF_INVALID_HANDLE: VM_EXEC_MEMORY_ERROR;
			case VM_EXT_BUF_STALE_HANDLE: VM_EXEC_MEMORY_ERROR;
			case VM_EXT_BUF_READ_ONLY: VM_EXEC_MEMORY_ERROR;
			case VM_EXT_BUF_OOB: VM_EXEC_MEMORY_ERROR;
			case VM_EXT_BUF_QUOTA_EXCEEDED: VM_EXEC_MEMORY_ERROR;
		};
		return makeErr(code, err.message, fnIdx, pc, opcode);
	}

	public static function toF32(v:Float):Float {
		return FPHelper.i32ToFloat(FPHelper.floatToI32(v));
	}

	public static function normalizeZero(v:Float):Float {
		return v == 0.0 ? 0.0 : v;
	}

	/**
	 * Canonical IEEE-754 binary64 bit pair for equality/hashing:
	 * -0.0 -> +0.0 (lo=0, hi=0), all NaNs -> quiet NaN (lo=0, hi=0x7FF80000).
	 */
	public static function canonicalF64Bits(v:Float):{ lo:Int, hi:Int } {
		if (Math.isNaN(v)) {
			return { lo: 0, hi: 0x7FF80000 };
		}
		if (v == 0.0) {
			return { lo: 0, hi: 0 };
		}
		var bits = FPHelper.doubleToI64(v);
		return { lo: bits.low, hi: bits.high };
	}

	static function i64ToFloat(lo:Int, hi:Int):Float {
		var loU:Float = VmMemory.u32ToFloat(lo);
		var hiS:Float = hi * 1.0;
		return hiS * TWO_POW_32 + loU;
	}

	static function u64ToFloat(lo:Int, hi:Int):Float {
		var loU:Float = VmMemory.u32ToFloat(lo);
		var hiU:Float = VmMemory.u32ToFloat(hi);
		return hiU * TWO_POW_32 + loU;
	}

	static function u32FloatToI32(u:Float):Int {
		var clamped = Math.floor(u);
		if (clamped >= 2147483648.0) {
			return Std.int(clamped - TWO_POW_32);
		}
		return Std.int(clamped);
	}

	static function floatToU64WrappingParts(v:Float):{ lo:Int, hi:Int } {
		if (Math.isNaN(v) || !Math.isFinite(v)) {
			return { lo: 0, hi: 0 };
		}
		var trunc = v >= 0.0 ? Math.floor(v) : Math.ceil(v);
		var twoPow64 = TWO_POW_32 * TWO_POW_32;
		var m = trunc % twoPow64;
		if (m < 0.0) {
			m = m + twoPow64;
		}
		var hiU = Math.floor(m / TWO_POW_32);
		var loU = m - hiU * TWO_POW_32;
		return { lo: u32FloatToI32(loU), hi: u32FloatToI32(hiU) };
	}

	static final EMPTY_INOUT_BINDINGS:Array<VmInoutBinding> = [];

	static function i64AddInto(aLo:Int, aHi:Int, bLo:Int, bHi:Int, slots:VmL1Slots, outIdx:Int):Bool {
		var rLo = (aLo + bLo) | 0;
		var aLoU = VmMemory.u32ToFloat(aLo);
		var bLoU = VmMemory.u32ToFloat(bLo);
		var carry = (aLoU + bLoU) >= TWO_POW_32 ? 1 : 0;
		var rHi = (aHi + bHi + carry) | 0;
		var sameSign = ((aHi ^ bHi) & INT32_MIN) == 0;
		var diffResult = ((aHi ^ rHi) & INT32_MIN) != 0;
		if (sameSign && diffResult) {
			return false;
		}
		slots.lo[outIdx] = rLo;
		slots.hi[outIdx] = rHi;
		return true;
	}

	static function i64SubInto(aLo:Int, aHi:Int, bLo:Int, bHi:Int, slots:VmL1Slots, outIdx:Int):Bool {
		var rLo = (aLo - bLo) | 0;
		var aLoU = VmMemory.u32ToFloat(aLo);
		var bLoU = VmMemory.u32ToFloat(bLo);
		var borrow = aLoU < bLoU ? 1 : 0;
		var rHi = (aHi - bHi - borrow) | 0;
		var diffSign = ((aHi ^ bHi) & INT32_MIN) != 0;
		var diffResult = ((aHi ^ rHi) & INT32_MIN) != 0;
		if (diffSign && diffResult) {
			return false;
		}
		slots.lo[outIdx] = rLo;
		slots.hi[outIdx] = rHi;
		return true;
	}

	static function i64CmpSigned(aLo:Int, aHi:Int, bLo:Int, bHi:Int):Int {
		if (aHi < bHi) return -1;
		if (aHi > bHi) return 1;
		var aLoU = VmMemory.u32ToFloat(aLo);
		var bLoU = VmMemory.u32ToFloat(bLo);
		if (aLoU < bLoU) return -1;
		if (aLoU > bLoU) return 1;
		return 0;
	}

	static function i64NegInto(lo:Int, hi:Int, slots:VmL1Slots, outIdx:Int):Bool {
		if (lo == 0 && hi == INT32_MIN) {
			return false;
		}
		var invLo = ~lo;
		var invHi = ~hi;
		var rLo = (invLo + 1) | 0;
		var carry = invLo == -1 ? 1 : 0;
		var rHi = (invHi + carry) | 0;
		slots.lo[outIdx] = rLo;
		slots.hi[outIdx] = rHi;
		return true;
	}

	static function u32Lt(x:Int, y:Int):Bool {
		var mask = INT32_MIN;
		var ux = (x ^ mask) | 0;
		var uy = (y ^ mask) | 0;
		return ux < uy;
	}

	static function u64AddCarry(aLo:Int, aHi:Int, bLo:Int, bHi:Int):{ lo:Int, hi:Int, carry:Bool } {
		var rLo = (aLo + bLo) | 0;
		var cLo = u32Lt(rLo, aLo) ? 1 : 0;
		var tHi = (aHi + bHi) | 0;
		var cHi1 = u32Lt(tHi, aHi) ? 1 : 0;
		var rHi = (tHi + cLo) | 0;
		var cHi2 = (cLo != 0 && rHi == 0) ? 1 : 0;
		return { lo: rLo, hi: rHi, carry: (cHi1 + cHi2) != 0 };
	}

	static function u64SubUnchecked(aLo:Int, aHi:Int, bLo:Int, bHi:Int):{ lo:Int, hi:Int } {
		var rLo = (aLo - bLo) | 0;
		var borrow = u32Lt(aLo, bLo) ? 1 : 0;
		var rHi = (aHi - bHi - borrow) | 0;
		return { lo: rLo, hi: rHi };
	}

	static function u64Cmp(aLo:Int, aHi:Int, bLo:Int, bHi:Int):Int {
		if (aHi != bHi) {
			return u32Lt(aHi, bHi) ? -1 : 1;
		}
		if (aLo != bLo) {
			return u32Lt(aLo, bLo) ? -1 : 1;
		}
		return 0;
	}

	static function i64AbsUnsigned(lo:Int, hi:Int):{ lo:Int, hi:Int } {
		if (hi < 0) {
			var invLo = ~lo;
			var invHi = ~hi;
			var rLo = (invLo + 1) | 0;
			var carry = invLo == -1 ? 1 : 0;
			var rHi = (invHi + carry) | 0;
			return { lo: rLo, hi: rHi };
		}
		return { lo: lo, hi: hi };
	}

	static function i64NegateUnchecked(lo:Int, hi:Int):{ lo:Int, hi:Int } {
		var invLo = ~lo;
		var invHi = ~hi;
		var rLo = (invLo + 1) | 0;
		var carry = invLo == -1 ? 1 : 0;
		var rHi = (invHi + carry) | 0;
		return { lo: rLo, hi: rHi };
	}

	static function i64MulInto(aLo:Int, aHi:Int, bLo:Int, bHi:Int, slots:VmL1Slots, outIdx:Int):Bool {
		if ((aLo == 0 && aHi == 0) || (bLo == 0 && bHi == 0)) {
			slots.lo[outIdx] = 0;
			slots.hi[outIdx] = 0;
			return true;
		}
		var negRes = (aHi < 0) != (bHi < 0);
		var uaLo = aLo;
		var uaHi = aHi;
		if (aHi < 0) {
			var invALo = ~aLo;
			var invAHi = ~aHi;
			uaLo = (invALo + 1) | 0;
			uaHi = (invAHi + (invALo == -1 ? 1 : 0)) | 0;
		}
		var ubLo = bLo;
		var ubHi = bHi;
		if (bHi < 0) {
			var invBLo = ~bLo;
			var invBHi = ~bHi;
			ubLo = (invBLo + 1) | 0;
			ubHi = (invBHi + (invBLo == -1 ? 1 : 0)) | 0;
		}

		// 16-bit limbs in [0, 65535]; max partial sum < 4 * 2^32 = 2^34 << 2^53 (exact Float).
		var a0:Float = (uaLo & 0xFFFF) * 1.0;
		var a1:Float = ((uaLo >>> 16) & 0xFFFF) * 1.0;
		var a2:Float = (uaHi & 0xFFFF) * 1.0;
		var a3:Float = ((uaHi >>> 16) & 0xFFFF) * 1.0;
		var b0:Float = (ubLo & 0xFFFF) * 1.0;
		var b1:Float = ((ubLo >>> 16) & 0xFFFF) * 1.0;
		var b2:Float = (ubHi & 0xFFFF) * 1.0;
		var b3:Float = ((ubHi >>> 16) & 0xFFFF) * 1.0;

		if ((a3 != 0.0 && (b1 != 0.0 || b2 != 0.0 || b3 != 0.0))
			|| (a2 != 0.0 && (b2 != 0.0 || b3 != 0.0))
			|| (a1 != 0.0 && b3 != 0.0)) {
			return false;
		}

		var p0 = a0 * b0;
		var c0 = Math.floor(p0 / 65536.0);
		var r0 = Std.int(p0 - c0 * 65536.0);

		var p1 = a0 * b1 + a1 * b0 + c0;
		var c1 = Math.floor(p1 / 65536.0);
		var r1 = Std.int(p1 - c1 * 65536.0);

		var p2 = a0 * b2 + a1 * b1 + a2 * b0 + c1;
		var c2 = Math.floor(p2 / 65536.0);
		var r2 = Std.int(p2 - c2 * 65536.0);

		var p3 = a0 * b3 + a1 * b2 + a2 * b1 + a3 * b0 + c2;
		if (p3 >= 65536.0) {
			return false;
		}
		var r3 = Std.int(p3);

		var resLo = (r0 | (r1 << 16)) | 0;
		var resHi = (r2 | (r3 << 16)) | 0;

		if (negRes) {
			if ((resHi & INT32_MIN) != 0 && !(resHi == INT32_MIN && resLo == 0)) {
				return false;
			}
			if (resHi == INT32_MIN && resLo == 0) {
				slots.lo[outIdx] = 0;
				slots.hi[outIdx] = INT32_MIN;
				return true;
			}
			var invRLo = ~resLo;
			var invRHi = ~resHi;
			slots.lo[outIdx] = (invRLo + 1) | 0;
			slots.hi[outIdx] = (invRHi + (invRLo == -1 ? 1 : 0)) | 0;
			return true;
		}
		if ((resHi & INT32_MIN) != 0) {
			return false;
		}
		slots.lo[outIdx] = resLo;
		slots.hi[outIdx] = resHi;
		return true;
	}

	static function u64DivRem(nLo:Int, nHi:Int, dLo:Int, dHi:Int):{ qLo:Int, qHi:Int, rLo:Int, rHi:Int } {
		var qLo = 0;
		var qHi = 0;
		var rLo = 0;
		var rHi = 0;
		var bit = 63;
		while (bit >= 0) {
			rHi = ((rHi << 1) | (rLo >>> 31)) | 0;
			rLo = (rLo << 1) | 0;
			var nBit = bit >= 32 ? ((nHi >>> (bit - 32)) & 1) : ((nLo >>> bit) & 1);
			rLo = (rLo | nBit) | 0;
			if (u64Cmp(rLo, rHi, dLo, dHi) >= 0) {
				var sub = u64SubUnchecked(rLo, rHi, dLo, dHi);
				rLo = sub.lo;
				rHi = sub.hi;
				if (bit >= 32) {
					qHi = (qHi | (1 << (bit - 32))) | 0;
				} else {
					qLo = (qLo | (1 << bit)) | 0;
				}
			}
			bit = bit - 1;
		}
		return { qLo: qLo, qHi: qHi, rLo: rLo, rHi: rHi };
	}

	static function i64Shl(lo:Int, hi:Int, count:Int):{ lo:Int, hi:Int } {
		var s = count & 63;
		if (s == 0) return { lo: lo, hi: hi };
		if (s < 32) {
			return {
				lo: (lo << s) | 0,
				hi: ((hi << s) | (lo >>> (32 - s))) | 0
			};
		}
		if (s == 32) return { lo: 0, hi: lo };
		return { lo: 0, hi: (lo << (s - 32)) | 0 };
	}

	static function i64Shr(lo:Int, hi:Int, count:Int):{ lo:Int, hi:Int } {
		var s = count & 63;
		if (s == 0) return { lo: lo, hi: hi };
		if (s < 32) {
			return {
				lo: ((lo >>> s) | (hi << (32 - s))) | 0,
				hi: (hi >> s) | 0
			};
		}
		var signFill = (hi >> 31) | 0;
		if (s == 32) return { lo: hi, hi: signFill };
		return { lo: (hi >> (s - 32)) | 0, hi: signFill };
	}

	static function i64Ushr(lo:Int, hi:Int, count:Int):{ lo:Int, hi:Int } {
		var s = count & 63;
		if (s == 0) return { lo: lo, hi: hi };
		if (s < 32) {
			return {
				lo: ((lo >>> s) | (hi << (32 - s))) | 0,
				hi: (hi >>> s) | 0
			};
		}
		if (s == 32) return { lo: hi, hi: 0 };
		return { lo: (hi >>> (s - 32)) | 0, hi: 0 };
	}

	public static function allocLengthPrefixed(
		heap:Null<VmSlabHeap>,
		meter:VmSandboxMeter,
		objTag:Int,
		payload:Bytes,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Int, VmExecError> {
		if (heap == null) {
			return Err(makeErr(
				VM_EXEC_HEAP_REQUIRED,
				"L2 Slab heap required for " + BbcWriter.opcodeName(op),
				fnIdx,
				pc,
				op
			));
		}
		var totalLen = 4 + payload.length;
		var chargedBytes = heap.allocBytesForPayload(totalLen);
		switch (meter.chargeAlloc(chargedBytes, 1, 1)) {
			case Err(se):
				return Err(mapFuelErr(se, fnIdx, pc, op));
			case Ok(_):
		}
		var refRes = heap.alloc(objTag, totalLen, 0, 0);
		var heapRef = switch (refRes) {
			case Err(e):
				meter.releaseAlloc(chargedBytes);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(r): r;
		};
		var actualBytes = heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = heap.onFreeBytes;
					heap.onFreeBytes = null;
					heap.free(heapRef);
					heap.onFreeBytes = prevCb;
					meter.releaseAlloc(chargedBytes);
					return Err(mapFuelErr(se, fnIdx, pc, op));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}
		var buf = Bytes.alloc(totalLen);
		var pLen = payload.length;
		buf.set(0, pLen & 0xFF);
		buf.set(1, (pLen >>> 8) & 0xFF);
		buf.set(2, (pLen >>> 16) & 0xFF);
		buf.set(3, (pLen >>> 24) & 0xFF);
		if (pLen > 0) {
			buf.blit(4, payload, 0, pLen);
		}
		switch (heap.writePayloadBytes(heapRef, 0, buf, 0, totalLen)) {
			case Err(e):
				heap.free(heapRef);
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_):
		}
		return Ok(heapRef);
	}

	public static function readLengthPrefixed(heap:VmSlabHeap, heapRef:Int):Result<Bytes, VmExecError> {
		var hdrRes = heap.readPayloadBytes(heapRef, 0, 4);
		var hdr = switch (hdrRes) {
			case Err(e):
				return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, 0, 0, 0));
			case Ok(b): b;
		};
		var b0 = hdr.get(0) & 0xFF;
		var b1 = hdr.get(1) & 0xFF;
		var b2 = hdr.get(2) & 0xFF;
		var b3 = hdr.get(3) & 0xFF;
		var pLen = (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) | 0;
		if (pLen < 0) {
			return Err(makeErr(VM_EXEC_HEAP_ERROR, "negative length prefix in L2 object", 0, 0, 0));
		}
		return switch (heap.readPayloadBytes(heapRef, 4, pLen)) {
			case Err(e): Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, 0, 0, 0));
			case Ok(b): Ok(b);
		};
	}

	static function i32AddChecked(a:Int, b:Int):Result<Int, String> {
		if ((b > 0 && a > INT32_MAX - b) || (b < 0 && a < INT32_MIN - b)) {
			return Err("i32 addition overflow");
		}
		return Ok((a + b) | 0);
	}

	static function i32SubChecked(a:Int, b:Int):Result<Int, String> {
		if ((b < 0 && a > INT32_MAX + b) || (b > 0 && a < INT32_MIN + b)) {
			return Err("i32 subtraction overflow");
		}
		return Ok((a - b) | 0);
	}

	static function i32MulExact(a:Int, b:Int):Int {
		var aLo = a & 0xFFFF;
		var aHi = (a >>> 16) & 0xFFFF;
		return (((aLo * b) | 0) + (((aHi * b) << 16) | 0)) | 0;
	}

	static function i32MulChecked(a:Int, b:Int):Result<Int, String> {
		if (a == 0 || b == 0) {
			return Ok(0);
		}
		if ((a == -1 && b == INT32_MIN) || (b == -1 && a == INT32_MIN)) {
			return Err("i32 multiplication overflow");
		}
		if (a > 0) {
			if (b > 0) {
				if (a > Std.int(INT32_MAX / b)) {
					return Err("i32 multiplication overflow");
				}
			} else {
				if (b < Std.int(INT32_MIN / a)) {
					return Err("i32 multiplication overflow");
				}
			}
		} else {
			if (b > 0) {
				if (a < Std.int(INT32_MIN / b)) {
					return Err("i32 multiplication overflow");
				}
			} else {
				if (a < Std.int(INT32_MAX / b)) {
					return Err("i32 multiplication overflow");
				}
			}
		}
		return Ok(i32MulExact(a, b));
	}

	static function floatToI32Wrapping(v:Float):Int {
		if (Math.isNaN(v) || !Math.isFinite(v)) {
			return 0;
		}
		var trunc = v >= 0.0 ? Math.floor(v) : Math.ceil(v);
		var m = trunc % TWO_POW_32;
		if (m < 0.0) {
			m = m + TWO_POW_32;
		}
		if (m >= 2147483648.0) {
			m = m - TWO_POW_32;
		}
		return Std.int(m);
	}

	static function execUnop(
		uKind:Int,
		slots:VmL1Slots,
		fnIdx:Int,
		pc:Int,
		op:Int,
		?heap:Null<VmSlabHeap>,
		?meter:Null<VmSandboxMeter>
	):Result<Bool, VmExecError> {
		if (slots.top < 1) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "unop requires 1 operand", fnIdx, pc, op));
		}
		var idx = slots.top - 1;
		var tag = slots.tags[idx];
		var lo = slots.lo[idx];
		var hi = slots.hi[idx];
		var f64 = slots.f64[idx];

		if (uKind == BbcWriter.UNOP_NEG) {
			if (tag == VmMemory.TAG_I32) {
				if (lo == INT32_MIN) {
					return Err(makeErr(VM_EXEC_PANIC, "integer negation overflow: -Int32.min", fnIdx, pc, op));
				}
				slots.lo[idx] = (-lo) | 0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_I64) {
				if (!i64NegInto(lo, hi, slots, idx)) {
					return Err(makeErr(VM_EXEC_PANIC, "i64 negation overflow: -Int64.min", fnIdx, pc, op));
				}
				return Ok(true);
			} else if (tag == VmMemory.TAG_F32) {
				slots.lo[idx] = (lo ^ INT32_MIN) | 0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_F64) {
				slots.f64[idx] = -f64;
				return Ok(true);
			} else if (tag == VmMemory.TAG_HEAP_REF && heap != null) {
				var oTag = switch (heap.getObjTag(lo)) { case Ok(t): t; case Err(_): -1; };
				if (oTag == VmSlabHeap.OBJ_DECIMAL128) {
					var raw = switch (readLengthPrefixed(heap, lo)) {
						case Err(e): return Err(e);
						case Ok(b): b;
					};
					var dv = switch (VmDecimal.parseBytes(raw)) {
						case Err(msg): return Err(makeErr(VM_EXEC_PANIC, "invalid Decimal128 payload: " + msg, fnIdx, pc, op));
						case Ok(v): v;
					};
					var negBytes = VmDecimal.toBytes(VmDecimal.neg(dv));
					var newRef = switch (allocLengthPrefixed(heap, meter, VmSlabHeap.OBJ_DECIMAL128, negBytes, fnIdx, pc, op)) {
						case Err(e): return Err(e);
						case Ok(r): r;
					};
					heap.decRef(lo);
					slots.lo[idx] = newRef;
					slots.hi[idx] = 0;
					slots.f64[idx] = 0.0;
					return Ok(true);
				}
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "unop neg requires numeric operand", fnIdx, pc, op));
			} else {
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "unop neg requires numeric operand", fnIdx, pc, op));
			}
		} else if (uKind == BbcWriter.UNOP_NOT) {
			if (tag == VmMemory.TAG_BOOL) {
				slots.lo[idx] = lo == 0 ? 1 : 0;
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "unop not requires Bool operand", fnIdx, pc, op));
		} else if (uKind == BbcWriter.UNOP_BIT_NOT) {
			if (tag == VmMemory.TAG_I32) {
				slots.lo[idx] = ~lo;
				return Ok(true);
			} else if (tag == VmMemory.TAG_I64) {
				slots.lo[idx] = ~lo;
				slots.hi[idx] = ~hi;
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "unop bit_not requires integer operand", fnIdx, pc, op));
		}
		return Err(makeErr(VM_EXEC_INVALID_OPCODE, "invalid unop kind: " + uKind, fnIdx, pc, op));
	}

	static function cmpToInt(lhs:Float, rhs:Float):Int {
		var a = normalizeZero(lhs);
		var b = normalizeZero(rhs);
		if (a < b) return -1;
		if (a > b) return 1;
		return 0;
	}

	static function execBinopI32(
		bKind:Int,
		a:Int,
		b:Int,
		slots:VmL1Slots,
		lIdx:Int,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (bKind == BbcWriter.BINOP_ADD) {
			return switch (i32AddChecked(a, b)) {
				case Err(msg): Err(makeErr(VM_EXEC_PANIC, msg, fnIdx, pc, op));
				case Ok(r):
					slots.lo[lIdx] = r;
					Ok(true);
			};
		} else if (bKind == BbcWriter.BINOP_SUB) {
			return switch (i32SubChecked(a, b)) {
				case Err(msg): Err(makeErr(VM_EXEC_PANIC, msg, fnIdx, pc, op));
				case Ok(r):
					slots.lo[lIdx] = r;
					Ok(true);
			};
		} else if (bKind == BbcWriter.BINOP_MUL) {
			return switch (i32MulChecked(a, b)) {
				case Err(msg): Err(makeErr(VM_EXEC_PANIC, msg, fnIdx, pc, op));
				case Ok(r):
					slots.lo[lIdx] = r;
					Ok(true);
			};
		} else if (bKind == BbcWriter.BINOP_DIV) {
			if (b == 0) {
				return Err(makeErr(VM_EXEC_DIV_BY_ZERO, "i32 division by zero", fnIdx, pc, op));
			}
			if (a == INT32_MIN && b == -1) {
				return Err(makeErr(VM_EXEC_PANIC, "i32 division overflow: Int32.min / -1", fnIdx, pc, op));
			}
			slots.lo[lIdx] = Std.int(a / b);
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_REM) {
			if (b == 0) {
				return Err(makeErr(VM_EXEC_DIV_BY_ZERO, "i32 remainder by zero", fnIdx, pc, op));
			}
			if (a == INT32_MIN && b == -1) {
				return Err(makeErr(VM_EXEC_PANIC, "i32 remainder overflow: Int32.min % -1", fnIdx, pc, op));
			}
			slots.lo[lIdx] = a % b;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_EQ) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = a == b ? 1 : 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_NE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = a != b ? 1 : 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_LT) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = a < b ? 1 : 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_LE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = a <= b ? 1 : 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_GT) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = a > b ? 1 : 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_GE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = a >= b ? 1 : 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_SPACESHIP) {
			slots.lo[lIdx] = a < b ? -1 : (a > b ? 1 : 0);
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_BIT_AND) {
			slots.lo[lIdx] = a & b;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_BIT_OR) {
			slots.lo[lIdx] = a | b;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_BIT_XOR) {
			slots.lo[lIdx] = a ^ b;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_SHL) {
			slots.lo[lIdx] = a << (b & 31);
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_SHR) {
			slots.lo[lIdx] = a >> (b & 31);
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_USHR) {
			slots.lo[lIdx] = a >>> (b & 31);
			return Ok(true);
		}
		return Err(makeErr(VM_EXEC_TYPE_ERROR, "unsupported i32 binop kind: " + bKind, fnIdx, pc, op));
	}

	static function execBinopI64(
		bKind:Int,
		aLo:Int,
		aHi:Int,
		bLo:Int,
		bHi:Int,
		slots:VmL1Slots,
		lIdx:Int,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (bKind == BbcWriter.BINOP_ADD) {
			if (!i64AddInto(aLo, aHi, bLo, bHi, slots, lIdx)) {
				return Err(makeErr(VM_EXEC_PANIC, "i64 addition overflow", fnIdx, pc, op));
			}
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_SUB) {
			if (!i64SubInto(aLo, aHi, bLo, bHi, slots, lIdx)) {
				return Err(makeErr(VM_EXEC_PANIC, "i64 subtraction overflow", fnIdx, pc, op));
			}
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_MUL) {
			if (!i64MulInto(aLo, aHi, bLo, bHi, slots, lIdx)) {
				return Err(makeErr(VM_EXEC_PANIC, "i64 multiplication overflow", fnIdx, pc, op));
			}
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_DIV) {
			if (bLo == 0 && bHi == 0) {
				return Err(makeErr(VM_EXEC_DIV_BY_ZERO, "i64 division by zero", fnIdx, pc, op));
			}
			if (aLo == 0 && aHi == INT32_MIN && bLo == -1 && bHi == -1) {
				return Err(makeErr(VM_EXEC_PANIC, "i64 division overflow: Int64.min / -1", fnIdx, pc, op));
			}
			var ua = i64AbsUnsigned(aLo, aHi);
			var ub = i64AbsUnsigned(bLo, bHi);
			var dr = u64DivRem(ua.lo, ua.hi, ub.lo, ub.hi);
			var negQ = (aHi < 0) != (bHi < 0);
			var q = negQ ? i64NegateUnchecked(dr.qLo, dr.qHi) : { lo: dr.qLo, hi: dr.qHi };
			slots.lo[lIdx] = q.lo;
			slots.hi[lIdx] = q.hi;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_REM) {
			if (bLo == 0 && bHi == 0) {
				return Err(makeErr(VM_EXEC_DIV_BY_ZERO, "i64 remainder by zero", fnIdx, pc, op));
			}
			if (aLo == 0 && aHi == INT32_MIN && bLo == -1 && bHi == -1) {
				return Err(makeErr(VM_EXEC_PANIC, "i64 remainder overflow: Int64.min % -1", fnIdx, pc, op));
			}
			var ua = i64AbsUnsigned(aLo, aHi);
			var ub = i64AbsUnsigned(bLo, bHi);
			var dr = u64DivRem(ua.lo, ua.hi, ub.lo, ub.hi);
			var rem = aHi < 0 ? i64NegateUnchecked(dr.rLo, dr.rHi) : { lo: dr.rLo, hi: dr.rHi };
			slots.lo[lIdx] = rem.lo;
			slots.hi[lIdx] = rem.hi;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_EQ) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = (aLo == bLo && aHi == bHi) ? 1 : 0;
			slots.hi[lIdx] = 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_NE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = (aLo != bLo || aHi != bHi) ? 1 : 0;
			slots.hi[lIdx] = 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_LT) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = i64CmpSigned(aLo, aHi, bLo, bHi) < 0 ? 1 : 0;
			slots.hi[lIdx] = 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_LE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = i64CmpSigned(aLo, aHi, bLo, bHi) <= 0 ? 1 : 0;
			slots.hi[lIdx] = 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_GT) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = i64CmpSigned(aLo, aHi, bLo, bHi) > 0 ? 1 : 0;
			slots.hi[lIdx] = 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_GE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = i64CmpSigned(aLo, aHi, bLo, bHi) >= 0 ? 1 : 0;
			slots.hi[lIdx] = 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_SPACESHIP) {
			slots.tags[lIdx] = VmMemory.TAG_I32;
			slots.lo[lIdx] = i64CmpSigned(aLo, aHi, bLo, bHi);
			slots.hi[lIdx] = 0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_BIT_AND) {
			slots.lo[lIdx] = aLo & bLo;
			slots.hi[lIdx] = aHi & bHi;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_BIT_OR) {
			slots.lo[lIdx] = aLo | bLo;
			slots.hi[lIdx] = aHi | bHi;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_BIT_XOR) {
			slots.lo[lIdx] = aLo ^ bLo;
			slots.hi[lIdx] = aHi ^ bHi;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_SHL) {
			var r = i64Shl(aLo, aHi, bLo);
			slots.lo[lIdx] = r.lo;
			slots.hi[lIdx] = r.hi;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_SHR) {
			var r = i64Shr(aLo, aHi, bLo);
			slots.lo[lIdx] = r.lo;
			slots.hi[lIdx] = r.hi;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_USHR) {
			var r = i64Ushr(aLo, aHi, bLo);
			slots.lo[lIdx] = r.lo;
			slots.hi[lIdx] = r.hi;
			return Ok(true);
		}
		return Err(makeErr(VM_EXEC_TYPE_ERROR, "unsupported i64 binop kind: " + bKind, fnIdx, pc, op));
	}

	static function execBinopFloat(
		bKind:Int,
		a:Float,
		b:Float,
		isF32:Bool,
		slots:VmL1Slots,
		lIdx:Int,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (bKind == BbcWriter.BINOP_ADD || bKind == BbcWriter.BINOP_SUB || bKind == BbcWriter.BINOP_MUL
			|| bKind == BbcWriter.BINOP_DIV || bKind == BbcWriter.BINOP_REM) {
			var res:Float = 0.0;
			if (bKind == BbcWriter.BINOP_ADD) {
				res = a + b;
			} else if (bKind == BbcWriter.BINOP_SUB) {
				res = a - b;
			} else if (bKind == BbcWriter.BINOP_MUL) {
				res = a * b;
			} else if (bKind == BbcWriter.BINOP_DIV) {
				res = a / b;
			} else {
				res = a % b;
			}
			if (isF32) {
				slots.tags[lIdx] = VmMemory.TAG_F32;
				slots.lo[lIdx] = FPHelper.floatToI32(res);
				slots.hi[lIdx] = 0;
				slots.f64[lIdx] = 0.0;
			} else {
				slots.tags[lIdx] = VmMemory.TAG_F64;
				slots.lo[lIdx] = 0;
				slots.hi[lIdx] = 0;
				slots.f64[lIdx] = res;
			}
			return Ok(true);
		}
		var na = normalizeZero(a);
		var nb = normalizeZero(b);
		if (bKind == BbcWriter.BINOP_EQ) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = na == nb ? 1 : 0;
			slots.hi[lIdx] = 0;
			slots.f64[lIdx] = 0.0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_NE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = na != nb ? 1 : 0;
			slots.hi[lIdx] = 0;
			slots.f64[lIdx] = 0.0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_LT) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = na < nb ? 1 : 0;
			slots.hi[lIdx] = 0;
			slots.f64[lIdx] = 0.0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_LE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = na <= nb ? 1 : 0;
			slots.hi[lIdx] = 0;
			slots.f64[lIdx] = 0.0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_GT) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = na > nb ? 1 : 0;
			slots.hi[lIdx] = 0;
			slots.f64[lIdx] = 0.0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_GE) {
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = na >= nb ? 1 : 0;
			slots.hi[lIdx] = 0;
			slots.f64[lIdx] = 0.0;
			return Ok(true);
		} else if (bKind == BbcWriter.BINOP_SPACESHIP) {
			if (Math.isNaN(na) || Math.isNaN(nb)) {
				return Err(makeErr(
					VM_EXEC_PANIC,
					"unordered NaN operand in float spaceship (<=>)",
					fnIdx,
					pc,
					op
				));
			}
			slots.tags[lIdx] = VmMemory.TAG_I32;
			slots.lo[lIdx] = cmpToInt(na, nb);
			slots.hi[lIdx] = 0;
			slots.f64[lIdx] = 0.0;
			return Ok(true);
		}
		return Err(makeErr(VM_EXEC_TYPE_ERROR, "unsupported float binop kind: " + bKind, fnIdx, pc, op));
	}

	static function execBinop(
		bKind:Int,
		slots:VmL1Slots,
		fnIdx:Int,
		pc:Int,
		op:Int,
		?heap:Null<VmSlabHeap>,
		?meter:Null<VmSandboxMeter>
	):Result<Bool, VmExecError> {
		if (slots.top < 2) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "binop requires 2 operands", fnIdx, pc, op));
		}
		var rIdx = slots.top - 1;
		var lIdx = slots.top - 2;
		var lTag = slots.tags[lIdx];
		var rTag = slots.tags[rIdx];
		var lLo = slots.lo[lIdx];
		var lHi = slots.hi[lIdx];
		var lF64 = slots.f64[lIdx];
		var rLo = slots.lo[rIdx];
		var rHi = slots.hi[rIdx];
		var rF64 = slots.f64[rIdx];

		// Clear top slot before returning result in lIdx
		slots.tags[rIdx] = VmMemory.TAG_UNIT;
		slots.lo[rIdx] = 0;
		slots.hi[rIdx] = 0;
		slots.f64[rIdx] = 0.0;
		slots.top = rIdx;

		if (lTag == VmMemory.TAG_I32 && rTag == VmMemory.TAG_I32) {
			return execBinopI32(bKind, lLo, rLo, slots, lIdx, fnIdx, pc, op);
		}
		if (lTag == VmMemory.TAG_I64 && rTag == VmMemory.TAG_I64) {
			return execBinopI64(bKind, lLo, lHi, rLo, rHi, slots, lIdx, fnIdx, pc, op);
		}
		if (lTag == VmMemory.TAG_F32 && rTag == VmMemory.TAG_F32) {
			var af = FPHelper.i32ToFloat(lLo);
			var bf = FPHelper.i32ToFloat(rLo);
			return execBinopFloat(bKind, af, bf, true, slots, lIdx, fnIdx, pc, op);
		}
		if (lTag == VmMemory.TAG_F64 && rTag == VmMemory.TAG_F64) {
			return execBinopFloat(bKind, lF64, rF64, false, slots, lIdx, fnIdx, pc, op);
		}
		if (lTag == VmMemory.TAG_BOOL && rTag == VmMemory.TAG_BOOL) {
			if (bKind == BbcWriter.BINOP_EQ) {
				slots.lo[lIdx] = lLo == rLo ? 1 : 0;
				return Ok(true);
			} else if (bKind == BbcWriter.BINOP_NE) {
				slots.lo[lIdx] = lLo != rLo ? 1 : 0;
				return Ok(true);
			}
		}
		if ((lTag == VmMemory.TAG_OPTION_NONE || lTag == VmMemory.TAG_OPTION_SOME)
			&& (rTag == VmMemory.TAG_OPTION_NONE || rTag == VmMemory.TAG_OPTION_SOME)) {
			if (bKind == BbcWriter.BINOP_EQ || bKind == BbcWriter.BINOP_NE) {
				var eq = false;
				var cmpErrOpt:Null<VmExecError> = null;
				if (lTag == VmMemory.TAG_OPTION_NONE && rTag == VmMemory.TAG_OPTION_NONE) {
					eq = true;
				} else if (lTag == VmMemory.TAG_OPTION_SOME && rTag == VmMemory.TAG_OPTION_SOME) {
					if (lHi == rHi) {
						if (lHi == VmMemory.TAG_UNIT) {
							eq = true;
						} else if (lHi == VmMemory.TAG_BOOL || lHi == VmMemory.TAG_I32) {
							eq = lLo == rLo;
						} else if (lHi == VmMemory.TAG_I64) {
							eq = lLo == rLo && lF64 == rF64;
						} else if (lHi == VmMemory.TAG_F32) {
							var af = normalizeZero(FPHelper.i32ToFloat(lLo));
							var bf = normalizeZero(FPHelper.i32ToFloat(rLo));
							eq = af == bf;
						} else if (lHi == VmMemory.TAG_F64) {
							eq = normalizeZero(lF64) == normalizeZero(rF64);
						} else if (lHi == VmMemory.TAG_HEAP_REF) {
							if (lLo == rLo) {
								eq = true;
							} else if (heap != null) {
								var ltOpt = switch (heap.getObjTag(lLo)) { case Ok(t): t; case Err(_): -1; };
								var rtOpt = switch (heap.getObjTag(rLo)) { case Ok(t): t; case Err(_): -1; };
								if (ltOpt == rtOpt && (ltOpt == VmSlabHeap.OBJ_STRING || ltOpt == VmSlabHeap.OBJ_BYTES || ltOpt == VmSlabHeap.OBJ_DECIMAL128)) {
									var lRawOpt = readLengthPrefixed(heap, lLo);
									var rRawOpt = readLengthPrefixed(heap, rLo);
									switch (lRawOpt) {
										case Ok(ba):
											switch (rRawOpt) {
												case Ok(bb):
													if (ltOpt == VmSlabHeap.OBJ_DECIMAL128) {
														switch (VmDecimal.parseBytes(ba)) {
															case Ok(da):
																switch (VmDecimal.parseBytes(bb)) {
																	case Ok(db): eq = VmDecimal.cmp(da, db) == 0;
																	case Err(msg): cmpErrOpt = makeErr(VM_EXEC_PANIC, "invalid rhs Decimal128: " + msg, fnIdx, pc, op);
																}
															case Err(msg): cmpErrOpt = makeErr(VM_EXEC_PANIC, "invalid lhs Decimal128: " + msg, fnIdx, pc, op);
														}
													} else if (ba.length == bb.length) {
														eq = true;
														var bi = 0;
														while (bi < ba.length) {
															if (ba.get(bi) != bb.get(bi)) {
																eq = false;
																break;
															}
															bi = bi + 1;
														}
													}
												case Err(he): cmpErrOpt = he;
											}
										case Err(he): cmpErrOpt = he;
									}
								}
							}
						}
					}
				}
				if (heap != null) {
					var decErrOpt:Null<VmExecError> = null;
					if (lTag == VmMemory.TAG_OPTION_SOME && lHi == VmMemory.TAG_HEAP_REF && lLo != VmSlabHeap.NULL_HEAP_REF) {
						switch (heap.decRef(lLo)) {
							case Err(he): decErrOpt = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
							case Ok(_):
						}
					}
					if (rTag == VmMemory.TAG_OPTION_SOME && rHi == VmMemory.TAG_HEAP_REF && rLo != VmSlabHeap.NULL_HEAP_REF) {
						switch (heap.decRef(rLo)) {
							case Err(he):
								if (decErrOpt == null) {
									decErrOpt = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
								}
							case Ok(_):
						}
					}
					if (cmpErrOpt != null) {
						var ceO:VmExecError = cmpErrOpt;
						return Err(ceO);
					}
					if (decErrOpt != null) {
						var deO:VmExecError = decErrOpt;
						return Err(deO);
					}
				} else if (cmpErrOpt != null) {
					var ceO2:VmExecError = cmpErrOpt;
					return Err(ceO2);
				}
				slots.tags[lIdx] = VmMemory.TAG_BOOL;
				slots.lo[lIdx] = (bKind == BbcWriter.BINOP_EQ ? eq : !eq) ? 1 : 0;
				slots.hi[lIdx] = 0;
				slots.f64[lIdx] = 0.0;
				return Ok(true);
			}
		}
		if (lTag == VmMemory.TAG_HEAP_REF && rTag == VmMemory.TAG_HEAP_REF) {
			if (heap != null) {
				var ltDec = switch (heap.getObjTag(lLo)) { case Ok(t): t; case Err(_): -1; };
				var rtDec = switch (heap.getObjTag(rLo)) { case Ok(t): t; case Err(_): -1; };
				if (ltDec == VmSlabHeap.OBJ_DECIMAL128 && rtDec == VmSlabHeap.OBJ_DECIMAL128) {
					var lRaw = switch (readLengthPrefixed(heap, lLo)) {
						case Err(e):
							heap.decRef(lLo);
							heap.decRef(rLo);
							return Err(e);
						case Ok(b): b;
					};
					var rRaw = switch (readLengthPrefixed(heap, rLo)) {
						case Err(e):
							heap.decRef(lLo);
							heap.decRef(rLo);
							return Err(e);
						case Ok(b): b;
					};
					var lDec = switch (VmDecimal.parseBytes(lRaw)) {
						case Err(msg):
							heap.decRef(lLo);
							heap.decRef(rLo);
							return Err(makeErr(VM_EXEC_PANIC, "invalid lhs Decimal128: " + msg, fnIdx, pc, op));
						case Ok(v): v;
					};
					var rDec = switch (VmDecimal.parseBytes(rRaw)) {
						case Err(msg):
							heap.decRef(lLo);
							heap.decRef(rLo);
							return Err(makeErr(VM_EXEC_PANIC, "invalid rhs Decimal128: " + msg, fnIdx, pc, op));
						case Ok(v): v;
					};
					if (bKind == BbcWriter.BINOP_EQ || bKind == BbcWriter.BINOP_NE
						|| bKind == BbcWriter.BINOP_LT || bKind == BbcWriter.BINOP_LE
						|| bKind == BbcWriter.BINOP_GT || bKind == BbcWriter.BINOP_GE
						|| bKind == BbcWriter.BINOP_SPACESHIP) {
						var c = VmDecimal.cmp(lDec, rDec);
						heap.decRef(lLo);
						heap.decRef(rLo);
						if (bKind == BbcWriter.BINOP_SPACESHIP) {
							slots.tags[lIdx] = VmMemory.TAG_I32;
							slots.lo[lIdx] = c;
						} else {
							var bRes = if (bKind == BbcWriter.BINOP_EQ) c == 0
								else if (bKind == BbcWriter.BINOP_NE) c != 0
								else if (bKind == BbcWriter.BINOP_LT) c < 0
								else if (bKind == BbcWriter.BINOP_LE) c <= 0
								else if (bKind == BbcWriter.BINOP_GT) c > 0
								else c >= 0;
							slots.tags[lIdx] = VmMemory.TAG_BOOL;
							slots.lo[lIdx] = bRes ? 1 : 0;
						}
						slots.hi[lIdx] = 0;
						slots.f64[lIdx] = 0.0;
						return Ok(true);
					}
					var arithRes = if (bKind == BbcWriter.BINOP_ADD) {
						VmDecimal.add(lDec, rDec);
					} else if (bKind == BbcWriter.BINOP_SUB) {
						VmDecimal.sub(lDec, rDec);
					} else if (bKind == BbcWriter.BINOP_MUL) {
						VmDecimal.mul(lDec, rDec);
					} else if (bKind == BbcWriter.BINOP_DIV) {
						VmDecimal.div(lDec, rDec);
					} else if (bKind == BbcWriter.BINOP_REM) {
						VmDecimal.rem(lDec, rDec);
					} else {
						Err("unsupported Decimal128 binop kind: " + bKind);
					};
					var outDec = switch (arithRes) {
						case Err(msg):
							heap.decRef(lLo);
							heap.decRef(rLo);
							return Err(makeErr(VM_EXEC_PANIC, msg, fnIdx, pc, op));
						case Ok(v): v;
					};
					var outBytes = VmDecimal.toBytes(outDec);
					var newRef = switch (allocLengthPrefixed(heap, meter, VmSlabHeap.OBJ_DECIMAL128, outBytes, fnIdx, pc, op)) {
						case Err(e):
							heap.decRef(lLo);
							heap.decRef(rLo);
							return Err(e);
						case Ok(r): r;
					};
					heap.decRef(lLo);
					heap.decRef(rLo);
					slots.tags[lIdx] = VmMemory.TAG_HEAP_REF;
					slots.lo[lIdx] = newRef;
					slots.hi[lIdx] = 0;
					slots.f64[lIdx] = 0.0;
					return Ok(true);
				}
			}
			if (bKind == BbcWriter.BINOP_ADD && heap != null) {
				var ltAdd = switch (heap.getObjTag(lLo)) { case Ok(t): t; case Err(_): -1; };
				var rtAdd = switch (heap.getObjTag(rLo)) { case Ok(t): t; case Err(_): -1; };
				if ((ltAdd == VmSlabHeap.OBJ_BYTES || ltAdd == VmSlabHeap.OBJ_STRING)
					&& (rtAdd == VmSlabHeap.OBJ_BYTES || rtAdd == VmSlabHeap.OBJ_STRING)) {
					var llAdd = switch (heap.readPayloadI32LE(lLo, 0)) { case Ok(n): n; case Err(_): -1; };
					var rlAdd = switch (heap.readPayloadI32LE(rLo, 0)) { case Ok(n): n; case Err(_): -1; };
					if (llAdd >= 0 && rlAdd >= 0) {
						var lBytesAdd = llAdd > 0 ? heap.readPayloadBytes(lLo, 4, llAdd) : Ok(Bytes.alloc(0));
						var rBytesAdd = rlAdd > 0 ? heap.readPayloadBytes(rLo, 4, rlAdd) : Ok(Bytes.alloc(0));
						switch (lBytesAdd) {
							case Ok(ba):
								switch (rBytesAdd) {
									case Ok(bb):
										if (llAdd > INT32_MAX - rlAdd) {
											heap.decRef(lLo);
											heap.decRef(rLo);
											return Err(makeErr(VM_EXEC_HEAP_ERROR, "concat length overflow", fnIdx, pc, op));
										}
										var outStrBytes = Bytes.alloc(llAdd + rlAdd);
										if (llAdd > 0) outStrBytes.blit(0, ba, 0, llAdd);
										if (rlAdd > 0) outStrBytes.blit(llAdd, bb, 0, rlAdd);
										var outTag = (ltAdd == VmSlabHeap.OBJ_STRING || rtAdd == VmSlabHeap.OBJ_STRING)
											? VmSlabHeap.OBJ_STRING
											: VmSlabHeap.OBJ_BYTES;
										var newStrRef = switch (allocLengthPrefixed(heap, meter, outTag, outStrBytes, fnIdx, pc, op)) {
											case Err(e):
												heap.decRef(lLo);
												heap.decRef(rLo);
												return Err(e);
											case Ok(r): r;
										};
										heap.decRef(lLo);
										heap.decRef(rLo);
										slots.tags[lIdx] = VmMemory.TAG_HEAP_REF;
										slots.lo[lIdx] = newStrRef;
										slots.hi[lIdx] = 0;
										slots.f64[lIdx] = 0.0;
										return Ok(true);
									case Err(_):
								}
							case Err(_):
						}
					}
				}
				if (ltAdd == VmSlabHeap.OBJ_STRING && rtAdd == VmSlabHeap.OBJ_DECIMAL128) {
					var lRawS = switch (readLengthPrefixed(heap, lLo)) { case Ok(b): b; case Err(_): null; };
					var rRawD = switch (readLengthPrefixed(heap, rLo)) { case Ok(b): b; case Err(_): null; };
					if (lRawS != null && rRawD != null) {
						switch (VmDecimal.parseBytes(rRawD)) {
							case Ok(decV):
								var decBytes = Bytes.ofString(VmDecimal.toString(decV));
								var outSD = Bytes.alloc(lRawS.length + decBytes.length);
								if (lRawS.length > 0) outSD.blit(0, lRawS, 0, lRawS.length);
								if (decBytes.length > 0) outSD.blit(lRawS.length, decBytes, 0, decBytes.length);
								var newRefSD = switch (allocLengthPrefixed(heap, meter, VmSlabHeap.OBJ_STRING, outSD, fnIdx, pc, op)) {
									case Err(e):
										heap.decRef(lLo);
										heap.decRef(rLo);
										return Err(e);
									case Ok(r): r;
								};
								heap.decRef(lLo);
								heap.decRef(rLo);
								slots.tags[lIdx] = VmMemory.TAG_HEAP_REF;
								slots.lo[lIdx] = newRefSD;
								slots.hi[lIdx] = 0;
								slots.f64[lIdx] = 0.0;
								return Ok(true);
							case Err(_):
						}
					}
				}
			}
			if (bKind == BbcWriter.BINOP_EQ || bKind == BbcWriter.BINOP_NE) {
				var eq = lLo == rLo;
				var cmpErr:Null<VmExecError> = null;
				if (!eq && heap != null) {
					var lt = switch (heap.getObjTag(lLo)) { case Ok(t): t; case Err(_): -1; };
					var rt = switch (heap.getObjTag(rLo)) { case Ok(t): t; case Err(_): -1; };
					if (lt == rt && (lt == VmSlabHeap.OBJ_BYTES || lt == VmSlabHeap.OBJ_STRING)) {
						var ll = switch (heap.readPayloadI32LE(lLo, 0)) {
							case Ok(n): n;
							case Err(he):
								cmpErr = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
								-1;
						};
						var rl = cmpErr == null ? switch (heap.readPayloadI32LE(rLo, 0)) {
							case Ok(n): n;
							case Err(he):
								cmpErr = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
								-1;
						} : -1;
						if (cmpErr == null && ll >= 0 && ll == rl) {
							var lb = heap.readPayloadBytes(lLo, 4, ll);
							var rb = heap.readPayloadBytes(rLo, 4, rl);
							switch (lb) {
								case Ok(ba):
									switch (rb) {
										case Ok(bb):
											eq = true;
											var bi = 0;
											while (bi < ll) {
												if (ba.get(bi) != bb.get(bi)) {
													eq = false;
													break;
												}
												bi = bi + 1;
											}
										case Err(he):
											cmpErr = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
									}
								case Err(he):
									cmpErr = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
							}
						}
					}
				}
				if (heap != null) {
					var decErr:Null<VmExecError> = null;
					switch (heap.decRef(lLo)) {
						case Err(he): decErr = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
						case Ok(_):
					}
					switch (heap.decRef(rLo)) {
						case Err(he):
							if (decErr == null) {
								decErr = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
							}
						case Ok(_):
					}
					if (cmpErr != null) {
						var ceNN:VmExecError = cmpErr;
						return Err(ceNN);
					}
					if (decErr != null) {
						var deNN:VmExecError = decErr;
						return Err(deNN);
					}
				} else if (cmpErr != null) {
					var ceNN2:VmExecError = cmpErr;
					return Err(ceNN2);
				}
				slots.tags[lIdx] = VmMemory.TAG_BOOL;
				slots.lo[lIdx] = (bKind == BbcWriter.BINOP_EQ ? eq : !eq) ? 1 : 0;
				slots.hi[lIdx] = 0;
				slots.f64[lIdx] = 0.0;
				return Ok(true);
			}
		}
		if ((bKind == BbcWriter.BINOP_EQ || bKind == BbcWriter.BINOP_NE)
			&& (((lTag == VmMemory.TAG_OPTION_NONE || lTag == VmMemory.TAG_OPTION_SOME) && rTag == VmMemory.TAG_HEAP_REF)
				|| (lTag == VmMemory.TAG_HEAP_REF && (rTag == VmMemory.TAG_OPTION_NONE || rTag == VmMemory.TAG_OPTION_SOME)))) {
			if (heap != null) {
				var decErrOH:Null<VmExecError> = null;
				if ((lTag == VmMemory.TAG_HEAP_REF || (lTag == VmMemory.TAG_OPTION_SOME && lHi == VmMemory.TAG_HEAP_REF)) && lLo != VmSlabHeap.NULL_HEAP_REF) {
					switch (heap.decRef(lLo)) {
						case Err(he): decErrOH = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
						case Ok(_):
					}
				}
				if ((rTag == VmMemory.TAG_HEAP_REF || (rTag == VmMemory.TAG_OPTION_SOME && rHi == VmMemory.TAG_HEAP_REF)) && rLo != VmSlabHeap.NULL_HEAP_REF) {
					switch (heap.decRef(rLo)) {
						case Err(he):
							if (decErrOH == null) {
								decErrOH = makeErr(VM_EXEC_HEAP_ERROR, he.message, fnIdx, pc, op);
							}
						case Ok(_):
					}
				}
				if (decErrOH != null) {
					var deOH:VmExecError = decErrOH;
					return Err(deOH);
				}
			}
			slots.tags[lIdx] = VmMemory.TAG_BOOL;
			slots.lo[lIdx] = bKind == BbcWriter.BINOP_NE ? 1 : 0;
			slots.hi[lIdx] = 0;
			slots.f64[lIdx] = 0.0;
			return Ok(true);
		}
		if (bKind == BbcWriter.BINOP_ADD && heap != null
			&& lTag == VmMemory.TAG_HEAP_REF && rTag == VmMemory.TAG_I32) {
			var ltSI = switch (heap.getObjTag(lLo)) { case Ok(t): t; case Err(_): -1; };
			if (ltSI == VmSlabHeap.OBJ_STRING) {
				var lRawSI = switch (readLengthPrefixed(heap, lLo)) {
					case Err(e):
						heap.decRef(lLo);
						return Err(e);
					case Ok(b): b;
				};
				var iBytes = Bytes.ofString(Std.string(rLo));
				if (lRawSI.length > INT32_MAX - iBytes.length) {
					heap.decRef(lLo);
					return Err(makeErr(VM_EXEC_HEAP_ERROR, "concat length overflow", fnIdx, pc, op));
				}
				var outSI = Bytes.alloc(lRawSI.length + iBytes.length);
				if (lRawSI.length > 0) outSI.blit(0, lRawSI, 0, lRawSI.length);
				if (iBytes.length > 0) outSI.blit(lRawSI.length, iBytes, 0, iBytes.length);
				var newRefSI = switch (allocLengthPrefixed(heap, meter, VmSlabHeap.OBJ_STRING, outSI, fnIdx, pc, op)) {
					case Err(e):
						heap.decRef(lLo);
						return Err(e);
					case Ok(r): r;
				};
				heap.decRef(lLo);
				slots.tags[lIdx] = VmMemory.TAG_HEAP_REF;
				slots.lo[lIdx] = newRefSI;
				slots.hi[lIdx] = 0;
				slots.f64[lIdx] = 0.0;
				return Ok(true);
			}
		}
		if (bKind == BbcWriter.BINOP_ADD && heap != null
			&& lTag == VmMemory.TAG_HEAP_REF && rTag == VmMemory.TAG_I64) {
			var ltSI64 = switch (heap.getObjTag(lLo)) { case Ok(t): t; case Err(_): -1; };
			if (ltSI64 == VmSlabHeap.OBJ_STRING) {
				var lRawSI64 = switch (readLengthPrefixed(heap, lLo)) {
					case Err(e):
						heap.decRef(lLo);
						return Err(e);
					case Ok(b): b;
				};
				var i64Bytes = Bytes.ofString(i64ToDecimalString(rLo, rHi));
				if (lRawSI64.length > INT32_MAX - i64Bytes.length) {
					heap.decRef(lLo);
					return Err(makeErr(VM_EXEC_HEAP_ERROR, "concat length overflow", fnIdx, pc, op));
				}
				var outSI64 = Bytes.alloc(lRawSI64.length + i64Bytes.length);
				if (lRawSI64.length > 0) outSI64.blit(0, lRawSI64, 0, lRawSI64.length);
				if (i64Bytes.length > 0) outSI64.blit(lRawSI64.length, i64Bytes, 0, i64Bytes.length);
				var newRefSI64 = switch (allocLengthPrefixed(heap, meter, VmSlabHeap.OBJ_STRING, outSI64, fnIdx, pc, op)) {
					case Err(e):
						heap.decRef(lLo);
						return Err(e);
					case Ok(r): r;
				};
				heap.decRef(lLo);
				slots.tags[lIdx] = VmMemory.TAG_HEAP_REF;
				slots.lo[lIdx] = newRefSI64;
				slots.hi[lIdx] = 0;
				slots.f64[lIdx] = 0.0;
				return Ok(true);
			}
		}
		if (bKind == BbcWriter.BINOP_ADD && heap != null
			&& lTag == VmMemory.TAG_I64 && rTag == VmMemory.TAG_HEAP_REF) {
			var rtI64S = switch (heap.getObjTag(rLo)) { case Ok(t): t; case Err(_): -1; };
			if (rtI64S == VmSlabHeap.OBJ_STRING) {
				var rRawI64S = switch (readLengthPrefixed(heap, rLo)) {
					case Err(e):
						heap.decRef(rLo);
						return Err(e);
					case Ok(b): b;
				};
				var i64BytesL = Bytes.ofString(i64ToDecimalString(lLo, lHi));
				if (i64BytesL.length > INT32_MAX - rRawI64S.length) {
					heap.decRef(rLo);
					return Err(makeErr(VM_EXEC_HEAP_ERROR, "concat length overflow", fnIdx, pc, op));
				}
				var outI64S = Bytes.alloc(i64BytesL.length + rRawI64S.length);
				if (i64BytesL.length > 0) outI64S.blit(0, i64BytesL, 0, i64BytesL.length);
				if (rRawI64S.length > 0) outI64S.blit(i64BytesL.length, rRawI64S, 0, rRawI64S.length);
				var newRefI64S = switch (allocLengthPrefixed(heap, meter, VmSlabHeap.OBJ_STRING, outI64S, fnIdx, pc, op)) {
					case Err(e):
						heap.decRef(rLo);
						return Err(e);
					case Ok(r): r;
				};
				heap.decRef(rLo);
				slots.tags[lIdx] = VmMemory.TAG_HEAP_REF;
				slots.lo[lIdx] = newRefI64S;
				slots.hi[lIdx] = 0;
				slots.f64[lIdx] = 0.0;
				return Ok(true);
			}
		}
		return Err(makeErr(
			VM_EXEC_TYPE_ERROR,
			"binop operand type mismatch (lTag=" + lTag + ", rTag=" + rTag + ")",
			fnIdx,
			pc,
			op
		));
	}

	static function i64ToDecimalString(lo:Int, hi:Int):String {
		if (lo == 0 && hi == 0) {
			return "0";
		}
		var neg = hi < 0;
		var u = i64AbsUnsigned(lo, hi);
		var curLo = u.lo;
		var curHi = u.hi;
		var out = "";
		while (curLo != 0 || curHi != 0) {
			var dr = u64DivRem(curLo, curHi, 10, 0);
			out = Std.string(dr.rLo) + out;
			curLo = dr.qLo;
			curHi = dr.qHi;
		}
		return neg ? ("-" + out) : out;
	}

	static function execCastNumeric(
		castKind:Int,
		slots:VmL1Slots,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (slots.top < 1) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "cast_numeric requires 1 operand", fnIdx, pc, op));
		}
		var idx = slots.top - 1;
		var tag = slots.tags[idx];
		var lo = slots.lo[idx];
		var hi = slots.hi[idx];
		var f64 = slots.f64[idx];

		if (castKind == BbcWriter.CAST_FROM) {
			if (tag == VmMemory.TAG_I32 || tag == VmMemory.TAG_I64 || tag == VmMemory.TAG_U64 || tag == VmMemory.TAG_F32 || tag == VmMemory.TAG_F64) {
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric from requires numeric operand", fnIdx, pc, op));
		} else if (castKind == BbcWriter.CAST_TO_F32) {
			var fv:Float = 0.0;
			if (tag == VmMemory.TAG_I32) {
				fv = lo * 1.0;
			} else if (tag == VmMemory.TAG_I64) {
				fv = i64ToFloat(lo, hi);
			} else if (tag == VmMemory.TAG_U64) {
				fv = u64ToFloat(lo, hi);
			} else if (tag == VmMemory.TAG_F32) {
				return Ok(true);
			} else if (tag == VmMemory.TAG_F64) {
				fv = f64;
			} else {
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric toF32 requires numeric operand", fnIdx, pc, op));
			}
			slots.tags[idx] = VmMemory.TAG_F32;
			slots.lo[idx] = FPHelper.floatToI32(fv);
			slots.hi[idx] = 0;
			slots.f64[idx] = 0.0;
			return Ok(true);
		} else if (castKind == BbcWriter.CAST_TO_F64) {
			var fv:Float = 0.0;
			if (tag == VmMemory.TAG_I32) {
				fv = lo * 1.0;
			} else if (tag == VmMemory.TAG_I64) {
				fv = i64ToFloat(lo, hi);
			} else if (tag == VmMemory.TAG_U64) {
				fv = u64ToFloat(lo, hi);
			} else if (tag == VmMemory.TAG_F32) {
				fv = FPHelper.i32ToFloat(lo);
			} else if (tag == VmMemory.TAG_F64) {
				return Ok(true);
			} else {
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric toF64 requires numeric operand", fnIdx, pc, op));
			}
			slots.tags[idx] = VmMemory.TAG_F64;
			slots.lo[idx] = 0;
			slots.hi[idx] = 0;
			slots.f64[idx] = fv;
			return Ok(true);
		} else if (castKind == BbcWriter.CAST_TO_I32_CHECKED) {
			if (tag == VmMemory.TAG_I32) {
				return Ok(true);
			} else if (tag == VmMemory.TAG_I64) {
				var expectedHi = lo >> 31;
				if (hi != expectedHi) {
					return Err(makeErr(VM_EXEC_PANIC, "i64 to i32 checked overflow", fnIdx, pc, op));
				}
				slots.tags[idx] = VmMemory.TAG_I32;
				slots.hi[idx] = 0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_U64) {
				if (hi != 0 || lo < 0) {
					return Err(makeErr(VM_EXEC_PANIC, "u64 to i32 checked overflow", fnIdx, pc, op));
				}
				slots.tags[idx] = VmMemory.TAG_I32;
				slots.hi[idx] = 0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_F32 || tag == VmMemory.TAG_F64) {
				var fv = tag == VmMemory.TAG_F32 ? FPHelper.i32ToFloat(lo) : f64;
				if (Math.isNaN(fv) || !Math.isFinite(fv) || fv < INT32_MIN_F || fv > INT32_MAX_F) {
					return Err(makeErr(VM_EXEC_PANIC, "float to i32 checked overflow or non-finite", fnIdx, pc, op));
				}
				var trunc = fv >= 0.0 ? Math.floor(fv) : Math.ceil(fv);
				slots.tags[idx] = VmMemory.TAG_I32;
				slots.lo[idx] = Std.int(trunc);
				slots.hi[idx] = 0;
				slots.f64[idx] = 0.0;
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric toI32Checked requires numeric operand", fnIdx, pc, op));
		} else if (castKind == BbcWriter.CAST_TO_I32_WRAPPING) {
			if (tag == VmMemory.TAG_I32) {
				return Ok(true);
			} else if (tag == VmMemory.TAG_I64 || tag == VmMemory.TAG_U64) {
				slots.tags[idx] = VmMemory.TAG_I32;
				slots.hi[idx] = 0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_F32 || tag == VmMemory.TAG_F64) {
				var fv = tag == VmMemory.TAG_F32 ? FPHelper.i32ToFloat(lo) : f64;
				slots.tags[idx] = VmMemory.TAG_I32;
				slots.lo[idx] = floatToI32Wrapping(fv);
				slots.hi[idx] = 0;
				slots.f64[idx] = 0.0;
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric toI32Wrapping requires numeric operand", fnIdx, pc, op));
		} else if (castKind == BbcWriter.CAST_TO_I64_CHECKED) {
			if (tag == VmMemory.TAG_I64) {
				return Ok(true);
			} else if (tag == VmMemory.TAG_I32) {
				slots.tags[idx] = VmMemory.TAG_I64;
				slots.lo[idx] = lo;
				slots.hi[idx] = lo >> 31;
				slots.f64[idx] = 0.0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_U64) {
				if (hi < 0) {
					return Err(makeErr(VM_EXEC_PANIC, "u64 to i64 checked overflow", fnIdx, pc, op));
				}
				slots.tags[idx] = VmMemory.TAG_I64;
				slots.lo[idx] = lo;
				slots.hi[idx] = hi;
				slots.f64[idx] = 0.0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_F32 || tag == VmMemory.TAG_F64) {
				var fv = tag == VmMemory.TAG_F32 ? FPHelper.i32ToFloat(lo) : f64;
				var twoPow63 = TWO_POW_32 * 2147483648.0;
				if (Math.isNaN(fv) || !Math.isFinite(fv)) {
					return Err(makeErr(VM_EXEC_PANIC, "float to i64 checked non-finite", fnIdx, pc, op));
				}
				var trunc = fv >= 0.0 ? Math.floor(fv) : Math.ceil(fv);
				if (trunc < -twoPow63 || trunc >= twoPow63) {
					return Err(makeErr(VM_EXEC_PANIC, "float to i64 checked overflow", fnIdx, pc, op));
				}
				var parts = floatToU64WrappingParts(trunc);
				slots.tags[idx] = VmMemory.TAG_I64;
				slots.lo[idx] = parts.lo;
				slots.hi[idx] = parts.hi;
				slots.f64[idx] = 0.0;
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric toI64Checked requires numeric operand", fnIdx, pc, op));
		} else if (castKind == BbcWriter.CAST_TO_I64_WRAPPING) {
			if (tag == VmMemory.TAG_I64) {
				return Ok(true);
			} else if (tag == VmMemory.TAG_I32) {
				slots.tags[idx] = VmMemory.TAG_I64;
				slots.lo[idx] = lo;
				slots.hi[idx] = lo >> 31;
				slots.f64[idx] = 0.0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_U64) {
				slots.tags[idx] = VmMemory.TAG_I64;
				slots.lo[idx] = lo;
				slots.hi[idx] = hi;
				slots.f64[idx] = 0.0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_F32 || tag == VmMemory.TAG_F64) {
				var fv = tag == VmMemory.TAG_F32 ? FPHelper.i32ToFloat(lo) : f64;
				var parts = floatToU64WrappingParts(fv);
				slots.tags[idx] = VmMemory.TAG_I64;
				slots.lo[idx] = parts.lo;
				slots.hi[idx] = parts.hi;
				slots.f64[idx] = 0.0;
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric toI64Wrapping requires numeric operand", fnIdx, pc, op));
		} else if (castKind == BbcWriter.CAST_TO_U64_CHECKED) {
			if (tag == VmMemory.TAG_U64) {
				return Ok(true);
			} else if (tag == VmMemory.TAG_I32) {
				if (lo < 0) {
					return Err(makeErr(VM_EXEC_PANIC, "i32 to u64 checked negative", fnIdx, pc, op));
				}
				slots.tags[idx] = VmMemory.TAG_U64;
				slots.lo[idx] = lo;
				slots.hi[idx] = 0;
				slots.f64[idx] = 0.0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_I64) {
				if (hi < 0) {
					return Err(makeErr(VM_EXEC_PANIC, "i64 to u64 checked negative", fnIdx, pc, op));
				}
				slots.tags[idx] = VmMemory.TAG_U64;
				slots.lo[idx] = lo;
				slots.hi[idx] = hi;
				slots.f64[idx] = 0.0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_F32 || tag == VmMemory.TAG_F64) {
				var fv = tag == VmMemory.TAG_F32 ? FPHelper.i32ToFloat(lo) : f64;
				var twoPow64 = TWO_POW_32 * TWO_POW_32;
				if (Math.isNaN(fv) || !Math.isFinite(fv)) {
					return Err(makeErr(VM_EXEC_PANIC, "float to u64 checked non-finite", fnIdx, pc, op));
				}
				var trunc = fv >= 0.0 ? Math.floor(fv) : Math.ceil(fv);
				if (trunc < 0.0 || trunc >= twoPow64) {
					return Err(makeErr(VM_EXEC_PANIC, "float to u64 checked overflow", fnIdx, pc, op));
				}
				var parts = floatToU64WrappingParts(trunc);
				slots.tags[idx] = VmMemory.TAG_U64;
				slots.lo[idx] = parts.lo;
				slots.hi[idx] = parts.hi;
				slots.f64[idx] = 0.0;
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric toU64Checked requires numeric operand", fnIdx, pc, op));
		} else if (castKind == BbcWriter.CAST_TO_U64_WRAPPING) {
			if (tag == VmMemory.TAG_U64) {
				return Ok(true);
			} else if (tag == VmMemory.TAG_I32) {
				slots.tags[idx] = VmMemory.TAG_U64;
				slots.lo[idx] = lo;
				slots.hi[idx] = lo >> 31;
				slots.f64[idx] = 0.0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_I64) {
				slots.tags[idx] = VmMemory.TAG_U64;
				slots.lo[idx] = lo;
				slots.hi[idx] = hi;
				slots.f64[idx] = 0.0;
				return Ok(true);
			} else if (tag == VmMemory.TAG_F32 || tag == VmMemory.TAG_F64) {
				var fv = tag == VmMemory.TAG_F32 ? FPHelper.i32ToFloat(lo) : f64;
				var parts = floatToU64WrappingParts(fv);
				slots.tags[idx] = VmMemory.TAG_U64;
				slots.lo[idx] = parts.lo;
				slots.hi[idx] = parts.hi;
				slots.f64[idx] = 0.0;
				return Ok(true);
			}
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "cast_numeric toU64Wrapping requires numeric operand", fnIdx, pc, op));
		}
		return Err(makeErr(VM_EXEC_INVALID_OPCODE, "invalid cast_numeric kind: " + castKind, fnIdx, pc, op));
	}

	public static function readSliceBytes(
		sliceIdx:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap> = null,
		extTable:Null<ExternalBufTable> = null,
		dataTables:Null<Array<Bytes>> = null
	):Result<Bytes, VmExecError> {
		var view = slices.get(sliceIdx);
		if (view == null) {
			return Err(makeErr(VM_EXEC_SLICE_INVALID, "slice view index out of bounds: " + sliceIdx, 0, 0, BbcWriter.OP_SLICE_VIEW));
		}
		if (view.start < 0 || view.len < 0) {
			return Err(makeErr(VM_EXEC_SLICE_OOB, "slice view has negative range", 0, 0, BbcWriter.OP_SLICE_VIEW));
		}
		if (view.kind == VmLower.SLICE_KIND_HEAP_BYTES) {
			if (heap == null) {
				return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 Slab heap required to read heap bytes slice", 0, 0, BbcWriter.OP_SLICE_VIEW));
			}
			var tagRes = heap.getObjTag(view.backingId);
			var objTag = switch (tagRes) {
				case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, 0, 0, BbcWriter.OP_SLICE_VIEW));
				case Ok(t): t;
			};
			if (objTag != VmSlabHeap.OBJ_STRING && objTag != VmSlabHeap.OBJ_BYTES) {
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "heap bytes slice requires OBJ_STRING or OBJ_BYTES, got tag " + objTag, 0, 0, BbcWriter.OP_SLICE_VIEW));
			}
			var hdrRes = heap.readPayloadBytes(view.backingId, 0, 4);
			var hdr = switch (hdrRes) {
				case Err(e): return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, 0, 0, BbcWriter.OP_SLICE_VIEW));
				case Ok(b): b;
			};
			var pLen = ((hdr.get(0) & 0xFF) | ((hdr.get(1) & 0xFF) << 8) | ((hdr.get(2) & 0xFF) << 16) | ((hdr.get(3) & 0xFF) << 24)) | 0;
			if (pLen < 0 || view.start > pLen || view.len > pLen - view.start) {
				return Err(makeErr(VM_EXEC_SLICE_OOB, "heap bytes slice out of backing bounds", 0, 0, BbcWriter.OP_SLICE_VIEW));
			}
			return switch (heap.readPayloadBytes(view.backingId, 4 + view.start, view.len)) {
				case Err(e): Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, 0, 0, BbcWriter.OP_SLICE_VIEW));
				case Ok(b): Ok(b);
			};
		} else if (view.kind == VmLower.SLICE_KIND_EXTERNAL_BUF) {
			if (extTable == null) {
				return Err(makeErr(VM_EXEC_SLICE_INVALID, "ExternalBufTable required to read external slice", 0, 0, BbcWriter.OP_SLICE_VIEW));
			}
			var handle:ExternalBufHandle = {
				index: view.backingId,
				gen: view.backingGen,
				byteLength: 0,
				readOnly: view.readOnly
			};
			switch (extTable.readSlice(handle, view.start, view.len)) {
				case Err(se):
					var code = se.code == VM_EXT_BUF_OOB ? VM_EXEC_SLICE_OOB : VM_EXEC_SLICE_INVALID;
					return Err(makeErr(code, se.message, 0, 0, BbcWriter.OP_SLICE_VIEW));
				case Ok(_):
			}
			var out = Bytes.alloc(view.len);
			var i = 0;
			while (i < view.len) {
				var bRes = extTable.readByte(handle, view.start + i);
				switch (bRes) {
					case Err(se):
						var code = se.code == VM_EXT_BUF_OOB ? VM_EXEC_SLICE_OOB : VM_EXEC_SLICE_INVALID;
						return Err(makeErr(code, se.message, 0, 0, BbcWriter.OP_SLICE_VIEW));
					case Ok(byteVal):
						out.set(i, byteVal);
				}
				i = i + 1;
			}
			return Ok(out);
		} else if (view.kind == VmLower.SLICE_KIND_DATA_TABLE) {
			if (dataTables == null || view.backingId < 0 || view.backingId >= dataTables.length) {
				return Err(makeErr(VM_EXEC_SLICE_INVALID, "DATA table index out of bounds: " + view.backingId, 0, 0, BbcWriter.OP_SLICE_VIEW));
			}
			var tbl = dataTables[view.backingId];
			if (view.start > tbl.length || view.len > tbl.length - view.start) {
				return Err(makeErr(VM_EXEC_SLICE_OOB, "DATA table slice out of bounds", 0, 0, BbcWriter.OP_SLICE_VIEW));
			}
			var out = Bytes.alloc(view.len);
			if (view.len > 0) {
				out.blit(0, tbl, view.start, view.len);
			}
			return Ok(out);
		}
		return Err(makeErr(VM_EXEC_SLICE_INVALID, "invalid slice view kind: " + view.kind, 0, 0, BbcWriter.OP_SLICE_VIEW));
	}

	static function resolveOwnedHeapRef(
		tag:Int,
		loVal:Int,
		slices:VmSliceTable
	):Int {
		if (tag == VmMemory.TAG_HEAP_REF) {
			return loVal;
		}
		if (tag == VmMemory.TAG_SLICE_VIEW) {
			var view = slices.get(loVal);
			if (view != null && view.kind == VmLower.SLICE_KIND_HEAP_BYTES) {
				return view.backingId;
			}
		}
		return VmSlabHeap.NULL_HEAP_REF;
	}

	static function retainSlotOwnership(
		tag:Int,
		loVal:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Int, VmExecError> {
		var hRef = resolveOwnedHeapRef(tag, loVal, slices);
		if (hRef == VmSlabHeap.NULL_HEAP_REF) {
			return Ok(VmSlabHeap.NULL_HEAP_REF);
		}
		if (heap == null) {
			return Err(makeErr(
				VM_EXEC_HEAP_REQUIRED,
				"L2 Slab heap required to incRef local slot in " + BbcWriter.opcodeName(op),
				fnIdx,
				pc,
				op
			));
		}
		return switch (heap.incRef(hRef)) {
			case Err(e): Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_): Ok(hRef);
		};
	}

	static function releaseSlotOwnership(
		tag:Int,
		loVal:Int,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		var hRef = resolveOwnedHeapRef(tag, loVal, slices);
		if (hRef == VmSlabHeap.NULL_HEAP_REF) {
			return Ok(true);
		}
		if (heap == null) {
			return Err(makeErr(
				VM_EXEC_HEAP_REQUIRED,
				"L2 Slab heap required to decRef local slot in " + BbcWriter.opcodeName(op),
				fnIdx,
				pc,
				op
			));
		}
		return switch (heap.decRef(hRef)) {
			case Err(e): Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
			case Ok(_): Ok(true);
		};
	}

	static function execSliceView(
		sliceKind:Int,
		slots:VmL1Slots,
		heap:Null<VmSlabHeap>,
		extTable:Null<ExternalBufTable>,
		dataTables:Null<Array<Bytes>>,
		slices:VmSliceTable,
		fnIdx:Int,
		pc:Int,
		op:Int
	):Result<Bool, VmExecError> {
		if (slots.top < 3) {
			return Err(makeErr(VM_EXEC_STACK_UNDERFLOW, "slice_view requires 3 operands (base, start, len)", fnIdx, pc, op));
		}
		var lenIdx = slots.top - 1;
		var startIdx = slots.top - 2;
		var baseIdx = slots.top - 3;

		var lenTag = slots.tags[lenIdx];
		var startTag = slots.tags[startIdx];
		var baseTag = slots.tags[baseIdx];
		var sliceLen = slots.lo[lenIdx];
		var sliceStart = slots.lo[startIdx];
		var baseLo = slots.lo[baseIdx];
		var baseHi = slots.hi[baseIdx];

		// Clear top two operands and base slot
		slots.tags[lenIdx] = VmMemory.TAG_UNIT;
		slots.lo[lenIdx] = 0;
		slots.hi[lenIdx] = 0;
		slots.f64[lenIdx] = 0.0;
		slots.tags[startIdx] = VmMemory.TAG_UNIT;
		slots.lo[startIdx] = 0;
		slots.hi[startIdx] = 0;
		slots.f64[startIdx] = 0.0;
		slots.tags[baseIdx] = VmMemory.TAG_UNIT;
		slots.lo[baseIdx] = 0;
		slots.hi[baseIdx] = 0;
		slots.f64[baseIdx] = 0.0;
		slots.top = baseIdx;

		if (startTag != VmMemory.TAG_I32 || lenTag != VmMemory.TAG_I32) {
			releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
			return Err(makeErr(VM_EXEC_TYPE_ERROR, "slice_view start and len must be i32", fnIdx, pc, op));
		}
		if (sliceStart < 0 || sliceLen < 0) {
			releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
			return Err(makeErr(VM_EXEC_SLICE_OOB, "slice_view start and len must be >= 0", fnIdx, pc, op));
		}

		var view:VmSliceView;
		if (sliceKind == VmLower.SLICE_KIND_HEAP_BYTES) {
			if (baseTag != VmMemory.TAG_HEAP_REF) {
				releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "slice_view(heap_bytes) base must be HeapRef", fnIdx, pc, op));
			}
			if (heap == null) {
				return Err(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 Slab heap required for heap bytes slice_view", fnIdx, pc, op));
			}
			var tagRes = heap.getObjTag(baseLo);
			var objTag = switch (tagRes) {
				case Err(e):
					releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
					return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
				case Ok(t): t;
			};
			if (objTag != VmSlabHeap.OBJ_STRING && objTag != VmSlabHeap.OBJ_BYTES) {
				releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "slice_view(heap_bytes) requires OBJ_STRING or OBJ_BYTES, got tag " + objTag, fnIdx, pc, op));
			}
			var hdrRes = heap.readPayloadBytes(baseLo, 0, 4);
			var hdr = switch (hdrRes) {
				case Err(e):
					releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
					return Err(makeErr(VM_EXEC_HEAP_ERROR, e.message, fnIdx, pc, op));
				case Ok(b): b;
			};
			var pLen = ((hdr.get(0) & 0xFF) | ((hdr.get(1) & 0xFF) << 8) | ((hdr.get(2) & 0xFF) << 16) | ((hdr.get(3) & 0xFF) << 24)) | 0;
			if (pLen < 0 || sliceStart > pLen || sliceLen > pLen - sliceStart) {
				releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
				return Err(makeErr(VM_EXEC_SLICE_OOB, "slice_view exceeds L2 bytes backing length " + pLen, fnIdx, pc, op));
			}
			// Ownership of baseLo transfers from popped stack slot to the new TAG_SLICE_VIEW.
			view = {
				kind: VmLower.SLICE_KIND_HEAP_BYTES,
				backingId: baseLo,
				backingGen: 0,
				start: sliceStart,
				len: sliceLen,
				readOnly: true
			};
		} else if (sliceKind == VmLower.SLICE_KIND_EXTERNAL_BUF) {
			if (baseTag != VmMemory.TAG_EXTERNAL_BUF) {
				releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "slice_view(external_buf) base must be TAG_EXTERNAL_BUF", fnIdx, pc, op));
			}
			if (extTable == null) {
				return Err(makeErr(VM_EXEC_SLICE_INVALID, "ExternalBufTable required for external slice_view", fnIdx, pc, op));
			}
			var handle:ExternalBufHandle = {
				index: baseLo,
				gen: baseHi,
				byteLength: 0,
				readOnly: true
			};
			switch (extTable.readSlice(handle, sliceStart, sliceLen)) {
				case Err(se):
					var code = se.code == VM_EXT_BUF_OOB ? VM_EXEC_SLICE_OOB : VM_EXEC_SLICE_INVALID;
					return Err(makeErr(code, se.message, fnIdx, pc, op));
				case Ok(s):
					view = {
						kind: VmLower.SLICE_KIND_EXTERNAL_BUF,
						backingId: baseLo,
						backingGen: baseHi,
						start: sliceStart,
						len: sliceLen,
						readOnly: s.readOnly
					};
			}
		} else if (sliceKind == VmLower.SLICE_KIND_DATA_TABLE) {
			if (baseTag != VmMemory.TAG_I32) {
				releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
				return Err(makeErr(VM_EXEC_TYPE_ERROR, "slice_view(data_table) base must be i32 table index", fnIdx, pc, op));
			}
			if (dataTables == null || baseLo < 0 || baseLo >= dataTables.length) {
				return Err(makeErr(VM_EXEC_SLICE_INVALID, "DATA table index out of bounds: " + baseLo, fnIdx, pc, op));
			}
			var tbl = dataTables[baseLo];
			if (sliceStart > tbl.length || sliceLen > tbl.length - sliceStart) {
				return Err(makeErr(VM_EXEC_SLICE_OOB, "slice_view exceeds DATA table length " + tbl.length, fnIdx, pc, op));
			}
			view = {
				kind: VmLower.SLICE_KIND_DATA_TABLE,
				backingId: baseLo,
				backingGen: 0,
				start: sliceStart,
				len: sliceLen,
				readOnly: true
			};
		} else {
			releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
			return Err(makeErr(VM_EXEC_SLICE_INVALID, "invalid slice_view kind: " + sliceKind, fnIdx, pc, op));
		}

		var sliceIdx = slices.add(view);
		return switch (slots.pushSliceView(sliceIdx, view.kind)) {
			case Err(me):
				releaseSlotOwnership(baseTag, baseLo, slices, heap, fnIdx, pc, op);
				Err(mapMemoryErr(me, fnIdx, pc, op));
			case Ok(_): Ok(true);
		};
	}

	static function popExitedFaultFrames(
		faultStack:Array<VmFaultFrame>,
		callDepth:Int,
		targetPc:Int
	):Void {
		while (faultStack.length > 0) {
			var top = faultStack[faultStack.length - 1];
			if (top.callDepth == callDepth && (targetPc <= top.enterPc || targetPc > top.exitPc)) {
				faultStack.pop();
			} else {
				break;
			}
		}
	}

	static function checkBackEdgeFuel(meter:VmSandboxMeter, fnIdx:Int, pc:Int, op:Int):Null<VmExecError> {
		if (meter.checkEpochFast() && meter.chargeFuelFast(1)) {
			return null;
		}
		var beRes = meter.checkEpochFast() ? meter.chargeFuel(1) : meter.checkEpoch();
		return switch (beRes) {
			case Ok(_): null;
			case Err(se): mapFuelErr(se, fnIdx, pc, op);
		};
	}

	static function chargeBackEdgeOrRecover(
		meter:VmSandboxMeter,
		faultStack:Array<VmFaultFrame>,
		curFn:FlatFunction,
		frameLocals:VmL1Slots,
		curBindings:Array<VmInoutBinding>,
		callStack:Array<VmCallFrame>,
		curStackBase:Int,
		frameSlices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		slots:VmL1Slots,
		deferStack:Null<DeferStack>,
		pc:Int,
		op:Int
	):Null<{
		recovered:Null<{
			fn:FlatFunction,
			locals:VmL1Slots,
			bindings:Array<VmInoutBinding>,
			stackBase:Int,
			exitPc:Int,
			faultCode:Int
		}>,
		err:VmExecError
	}> {
		var fErr = checkBackEdgeFuel(meter, curFn.fnIdx, pc, op);
		if (fErr == null) {
			return null;
		}
		var rf = recoverFaultFrame(fErr, faultStack, curFn, frameLocals, curBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack);
		return { recovered: rf, err: fErr };
	}

	static function recoverFaultFrame(
		err:VmExecError,
		faultStack:Array<VmFaultFrame>,
		curFn:FlatFunction,
		frameLocals:VmL1Slots,
		curBindings:Array<VmInoutBinding>,
		callStack:Array<VmCallFrame>,
		curStackBase:Int,
		frameSlices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		slots:VmL1Slots,
		deferStack:Null<DeferStack>
	):Null<{
		fn:FlatFunction,
		locals:VmL1Slots,
		bindings:Array<VmInoutBinding>,
		stackBase:Int,
		exitPc:Int,
		faultCode:Int
	}> {
		if (faultStack.length == 0 || !VmExecErr.isRecoverableFault(err.code)) {
			return null;
		}
		var ff = faultStack.pop();
		if (ff == null) {
			return null;
		}
		var uwFn = curFn;
		var uwLocals = frameLocals;
		var uwBindings = curBindings;
		var uwStackBase = curStackBase;
		while (callStack.length > ff.callDepth) {
			if (deferStack != null) {
				deferStack.popFrameEntries(callStack.length);
			}
			VmExecCallFrame.sweepOperandStack(slots, uwStackBase, frameSlices, heap);
			VmExecCallFrame.writeBackInout(uwBindings, uwLocals, callStack, frameSlices, heap);
			VmExecCallFrame.releaseFrameLocals(uwLocals, uwFn.localCount, frameSlices, heap);
			var uwFrame:Null<VmCallFrame> = callStack.pop();
			if (uwFrame == null) {
				break;
			}
			uwFn = uwFrame.fn;
			uwLocals = uwFrame.locals;
			uwBindings = uwFrame.inoutBindings;
			uwStackBase = uwFrame.stackBase;
		}
		VmExecCallFrame.sweepOperandStack(slots, ff.stackBase, frameSlices, heap);
		return {
			fn: uwFn,
			locals: uwLocals,
			bindings: uwBindings,
			stackBase: uwStackBase,
			exitPc: ff.exitPc,
			faultCode: VmExecErr.faultCodeToI32(err.code)
		};
	}

	static function recoverThrownFrame(
		faultStack:Array<VmFaultFrame>,
		curFn:FlatFunction,
		frameLocals:VmL1Slots,
		curBindings:Array<VmInoutBinding>,
		callStack:Array<VmCallFrame>,
		curStackBase:Int,
		frameSlices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		slots:VmL1Slots,
		deferStack:Null<DeferStack>
	):Null<{
		fn:FlatFunction,
		locals:VmL1Slots,
		bindings:Array<VmInoutBinding>,
		stackBase:Int,
		exitPc:Int
	}> {
		if (faultStack.length == 0) {
			return null;
		}
		var ff = faultStack.pop();
		if (ff == null) {
			return null;
		}
		var uwFn = curFn;
		var uwLocals = frameLocals;
		var uwBindings = curBindings;
		var uwStackBase = curStackBase;
		while (callStack.length > ff.callDepth) {
			if (deferStack != null) {
				deferStack.popFrameEntries(callStack.length);
			}
			VmExecCallFrame.sweepOperandStack(slots, uwStackBase, frameSlices, heap);
			VmExecCallFrame.writeBackInout(uwBindings, uwLocals, callStack, frameSlices, heap);
			VmExecCallFrame.releaseFrameLocals(uwLocals, uwFn.localCount, frameSlices, heap);
			var uwFrame:Null<VmCallFrame> = callStack.pop();
			if (uwFrame == null) {
				break;
			}
			uwFn = uwFrame.fn;
			uwLocals = uwFrame.locals;
			uwBindings = uwFrame.inoutBindings;
			uwStackBase = uwFrame.stackBase;
		}
		VmExecCallFrame.sweepOperandStack(slots, ff.stackBase, frameSlices, heap);
		return {
			fn: uwFn,
			locals: uwLocals,
			bindings: uwBindings,
			stackBase: uwStackBase,
			exitPc: ff.exitPc
		};
	}

	static function unwindAndFail(
		err:VmExecError,
		curFn:FlatFunction,
		frameLocals:VmL1Slots,
		curBindings:Array<VmInoutBinding>,
		callStack:Array<VmCallFrame>,
		frameSlices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		slots:VmL1Slots,
		entryStackBase:Int,
		ownsEntryLocals:Bool,
		deferStack:Null<DeferStack>,
		arena:Null<VmArenaTable>,
		arenaId:Int
	):Result<VmExecStats, VmExecError> {
		VmDefer.unwindTrap(
			err,
			curFn,
			frameLocals,
			curBindings,
			callStack,
			frameSlices,
			heap,
			slots,
			entryStackBase,
			ownsEntryLocals,
			deferStack,
			arena,
			arenaId
		);
		return Err(err);
	}

	public static function execFunction(
		fn:FlatFunction,
		slots:VmL1Slots,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap> = null
	):Result<VmExecStats, VmExecError> {
		return execFunctionEx(fn, slots, meter, heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
	}

	public static function execFunctionEx(
		fn:FlatFunction,
		slots:VmL1Slots,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap>,
		locals:Null<VmL1Slots>,
		extTable:Null<ExternalBufTable>,
		dataTables:Null<Array<Bytes>>,
		slices:Null<VmSliceTable>,
		maxFrameBytes:Int,
		arena:Null<VmArenaTable> = null,
		arenaId:Int = 0,
		classTable:Null<VmClassFieldTable> = null,
		sipKey:Null<SipHashKey> = null,
		mod:Null<FlatModule> = null,
		hostTable:Null<VmHostTable> = null,
		maxCallDepth:Int = 1024,
		vtable:Null<VmDynVtableTable> = null,
		deferStack:Null<DeferStack> = null
	):Result<VmExecStats, VmExecError> {
		var resolvedSipKey = sipKey != null ? sipKey : VmExecEnumTupleMap.defaultSipKey();
		if (maxFrameBytes <= 0) {
			return Err(makeErr(VM_EXEC_FRAME_TOO_LARGE, "maxFrameBytes must be > 0", fn.fnIdx, 0, 0));
		}
		if (maxCallDepth <= 0) {
			return Err(makeErr(VM_EXEC_STACK_OVERFLOW, "maxCallDepth must be > 0", fn.fnIdx, 0, 0));
		}
		var maxLocalSlots = Std.int(maxFrameBytes / VmMemory.LOCAL_SLOT_BYTES);
		if (fn.localCount < 0 || fn.localCount > maxLocalSlots) {
			return Err(makeErr(
				VM_EXEC_FRAME_TOO_LARGE,
				"frame localCount " + fn.localCount + " exceeds maxFrameBytes " + maxFrameBytes,
				fn.fnIdx,
				0,
				0
			));
		}
		var frameLocals:VmL1Slots;
		if (locals != null) {
			if (locals.top < fn.localCount) {
				var fill = locals.top;
				while (fill < fn.localCount) {
					switch (locals.pushUnit()) {
						case Err(me): return Err(mapMemoryErr(me, fn.fnIdx, 0, 0));
						case Ok(_):
					}
					fill = fill + 1;
				}
			}
			frameLocals = locals;
		} else {
			frameLocals = new VmL1Slots(fn.localCount, slots.pageSize);
			var li = 0;
			while (li < fn.localCount) {
				switch (frameLocals.pushUnit()) {
					case Err(me): return Err(mapMemoryErr(me, fn.fnIdx, 0, 0));
					case Ok(_):
				}
				li = li + 1;
			}
		}
		var frameSlices:VmSliceTable = slices != null ? slices : new VmSliceTable();
		var ownsEntryLocals:Bool = locals == null;
		var curFn = fn;
		var curBindings:Array<VmInoutBinding> = [];
		var callStack:Array<VmCallFrame> = [];
		var faultStack:Array<VmFaultFrame> = [];
		var entryStackBase:Int = 0;
		var curStackBase:Int = 0;

		var ops = curFn.ops;
		var arg0 = curFn.arg0;
		var arg1 = curFn.arg1;
		var fuelCost = curFn.fuelCost;
		var count = ops.length;
		var pc = 0;
		var executed = 0;

		while (true) {
			if (pc >= count) {
				if (callStack.length == 0) {
					break;
				}
				VmExecCallFrame.returnFromCallee(slots, curStackBase, frameSlices, heap);
				VmExecCallFrame.writeBackInout(curBindings, frameLocals, callStack, frameSlices, heap);
				VmExecCallFrame.releaseFrameLocals(frameLocals, curFn.localCount, frameSlices, heap);
				while (faultStack.length > 0 && faultStack[faultStack.length - 1].callDepth >= callStack.length) {
					faultStack.pop();
				}
				var impFrame = callStack.pop();
				if (impFrame == null) {
					break;
				}
				curFn = impFrame.fn;
				frameLocals = impFrame.locals;
				curBindings = impFrame.inoutBindings;
				curStackBase = impFrame.stackBase;
				ops = curFn.ops;
				arg0 = curFn.arg0;
				arg1 = curFn.arg1;
				fuelCost = curFn.fuelCost;
				count = ops.length;
				pc = impFrame.returnPc;
				continue;
			}
			var op = ops[pc];
			var a0 = arg0[pc];
			var a1 = arg1[pc];
			var cost = fuelCost[pc];

			if (!meter.chargeFuelFast(cost)) {
				switch (meter.chargeFuel(cost)) {
					case Err(se):
						var fErr = mapFuelErr(se, curFn.fnIdx, pc, op);
						var rf = recoverFaultFrame(fErr, faultStack, curFn, frameLocals, curBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack);
						if (rf != null) {
							curFn = rf.fn;
							frameLocals = rf.locals;
							curBindings = rf.bindings;
							curStackBase = rf.stackBase;
							ops = curFn.ops;
							arg0 = curFn.arg0;
							arg1 = curFn.arg1;
							fuelCost = curFn.fuelCost;
							count = ops.length;
							if (!slots.pushI32Fast(rf.faultCode)) {
								return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							}
							executed = executed + 1;
							pc = rf.exitPc + 1;
							continue;
						}
						return unwindAndFail(fErr, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					case Ok(_):
				}
			}

			switch (op) {
				case BbcWriter.OP_CONST_UNIT:
					if (!slots.pushUnitFast()) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
				case BbcWriter.OP_CONST_BOOL:
					if (a0 != 0 && a0 != 1) {
						return unwindAndFail(makeErr(
							VM_EXEC_INVALID_BOOL,
							"const_bool operand must be 0 or 1, got " + a0,
							curFn.fnIdx,
							pc,
							op
						), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (!slots.pushBoolFast(a0 == 1)) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
				case BbcWriter.OP_CONST_I32:
					if (!slots.pushI32Fast(a0)) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
				case BbcWriter.OP_CONST_I64:
					if (!slots.pushI64Fast(a0, a1)) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
				case BbcWriter.OP_CONST_F32:
					var f32Val = FPHelper.i32ToFloat(a0);
					if (!slots.pushF32Fast(f32Val)) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
				case BbcWriter.OP_CONST_F64:
					var f64Val = FPHelper.i64ToDouble(a0, a1);
					if (!slots.pushF64Fast(f64Val)) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
				case BbcWriter.OP_CONST_DECIMAL128:
					var payload:Null<Bytes> = null;
					if (a0 == BbcWriter.DEC128_TAG_BID128) {
						if (a1 < 0 || a1 >= curFn.decPool.length) {
							return unwindAndFail(makeErr(VM_EXEC_CONST_ERROR, "decPool index out of bounds: " + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						payload = curFn.decPool[a1];
					} else if (a0 == BbcWriter.DEC128_TAG_POOL_STR) {
						if (a1 < 0 || a1 >= curFn.bodyConsts.length) {
							return unwindAndFail(makeErr(VM_EXEC_CONST_ERROR, "BODY.ConstPool index out of bounds: " + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						var dc = curFn.bodyConsts[a1];
						if (dc.kind != BbcWriter.CONST_DECIMAL128) {
							return unwindAndFail(makeErr(VM_EXEC_CONST_ERROR, "BODY.ConstPool entry is not CONST_DECIMAL128", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						payload = dc.data;
					} else {
						return unwindAndFail(makeErr(VM_EXEC_CONST_ERROR, "invalid const_decimal128 tag: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var refRes = allocLengthPrefixed(heap, meter, VmSlabHeap.OBJ_DECIMAL128, payload, curFn.fnIdx, pc, op);
					var hRef = switch (refRes) {
						case Err(e): return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(r): r;
					};
					switch (slots.pushHeapRef(hRef)) {
						case Err(me):
							if (heap != null) {
								heap.free(hRef);
							}
							return unwindAndFail(mapMemoryErr(me, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_CONST_STRING, BbcWriter.OP_CONST_BYTES:
					if (a0 < 0 || a0 >= curFn.bodyConsts.length) {
						return unwindAndFail(makeErr(VM_EXEC_CONST_ERROR, "BODY.ConstPool index out of bounds: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var entry = curFn.bodyConsts[a0];
					var isStr = op == BbcWriter.OP_CONST_STRING;
					var expectedKind = isStr ? BbcWriter.CONST_STRING : BbcWriter.CONST_BYTES;
					if (entry.kind != expectedKind) {
						return unwindAndFail(makeErr(VM_EXEC_CONST_ERROR, "BODY.ConstPool kind mismatch for " + BbcWriter.opcodeName(op), curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var objTag = isStr ? VmSlabHeap.OBJ_STRING : VmSlabHeap.OBJ_BYTES;
					var refRes = allocLengthPrefixed(heap, meter, objTag, entry.data, curFn.fnIdx, pc, op);
					var hRef = switch (refRes) {
						case Err(e): return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(r): r;
					};
					switch (slots.pushHeapRef(hRef)) {
						case Err(me):
							if (heap != null) {
								heap.free(hRef);
							}
							return unwindAndFail(mapMemoryErr(me, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_UNOP:
					if (slots.top - curStackBase < 1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "unop requires 1 operand", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (execUnop(a0, slots, curFn.fnIdx, pc, op, heap, meter)) {
						case Err(e): return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_BINOP:
					if (slots.top - curStackBase < 2) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "binop requires 2 operands", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (execBinop(a0, slots, curFn.fnIdx, pc, op, heap, meter)) {
						case Err(e):
							var rf = recoverFaultFrame(e, faultStack, curFn, frameLocals, curBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack);
							if (rf != null) {
								curFn = rf.fn;
								frameLocals = rf.locals;
								curBindings = rf.bindings;
								curStackBase = rf.stackBase;
								ops = curFn.ops;
								arg0 = curFn.arg0;
								arg1 = curFn.arg1;
								fuelCost = curFn.fuelCost;
								count = ops.length;
								if (!slots.pushI32Fast(rf.faultCode)) {
									return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
								}
								executed = executed + 1;
								pc = rf.exitPc + 1;
								continue;
							}
							return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_CAST_NUMERIC:
					if (slots.top - curStackBase < 1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "cast_numeric requires 1 operand", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (execCastNumeric(a0, slots, curFn.fnIdx, pc, op)) {
						case Err(e): return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_LOCAL_GET:
					if (a0 < 0 || a0 >= frameLocals.top) {
						return unwindAndFail(makeErr(VM_EXEC_LOCAL_SLOT_OOB, "local_get slot out of bounds: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var lTag = frameLocals.tags[a0];
					var lLo = frameLocals.lo[a0];
					var lHi = frameLocals.hi[a0];
					var lF64 = frameLocals.f64[a0];
					var retainedRef = switch (retainSlotOwnership(lTag, lLo, frameSlices, heap, curFn.fnIdx, pc, op)) {
						case Err(e): return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(r): r;
					};
					var pushed = if (lTag == VmMemory.TAG_UNIT) {
						slots.pushUnitFast();
					} else if (lTag == VmMemory.TAG_BOOL) {
						slots.pushBoolFast(lLo != 0);
					} else if (lTag == VmMemory.TAG_I32) {
						slots.pushI32Fast(lLo);
					} else if (lTag == VmMemory.TAG_I64) {
						slots.pushI64Fast(lLo, lHi);
					} else if (lTag == VmMemory.TAG_U64) {
						slots.pushU64Fast(lLo, lHi);
					} else if (lTag == VmMemory.TAG_F32) {
						slots.pushF32Fast(FPHelper.i32ToFloat(lLo));
					} else if (lTag == VmMemory.TAG_F64) {
						slots.pushF64Fast(lF64);
					} else if (lTag == VmMemory.TAG_HEAP_REF) {
						slots.pushHeapRefFast(lLo);
					} else if (lTag == VmMemory.TAG_ARENA_HANDLE) {
						slots.pushArenaHandleFast(lLo, lHi);
					} else if (lTag == VmMemory.TAG_SLICE_VIEW) {
						slots.pushSliceViewFast(lLo, lHi);
					} else if (lTag == VmMemory.TAG_EXTERNAL_BUF) {
						slots.pushExternalBufFast(lLo, lHi);
					} else if (lTag == VmMemory.TAG_OPTION_NONE) {
						slots.pushOptionNoneFast();
					} else if (lTag == VmMemory.TAG_OPTION_SOME) {
						slots.pushOptionSomeFast(lHi, lLo, lF64);
					} else {
						slots.pushUnitFast();
					};
					if (!pushed) {
						if (retainedRef != VmSlabHeap.NULL_HEAP_REF && heap != null) {
							heap.decRef(retainedRef);
						}
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
				case BbcWriter.OP_LOCAL_LET, BbcWriter.OP_LOCAL_SET:
					if (a0 < 0 || a0 >= frameLocals.top) {
						return unwindAndFail(makeErr(VM_EXEC_LOCAL_SLOT_OOB, BbcWriter.opcodeName(op) + " slot out of bounds: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (slots.top - curStackBase < 1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, BbcWriter.opcodeName(op) + " requires 1 value on stack", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var vIdx = slots.top - 1;
					var vTag = slots.tags[vIdx];
					var vLo = slots.lo[vIdx];
					var vHi = slots.hi[vIdx];
					var vF64 = slots.f64[vIdx];
					slots.tags[vIdx] = VmMemory.TAG_UNIT;
					slots.lo[vIdx] = 0;
					slots.hi[vIdx] = 0;
					slots.f64[vIdx] = 0.0;
					slots.top = vIdx;
	
					var prevTag = frameLocals.tags[a0];
					var prevLo = frameLocals.lo[a0];
					frameLocals.tags[a0] = vTag;
					frameLocals.lo[a0] = vLo;
					frameLocals.hi[a0] = vHi;
					frameLocals.f64[a0] = vF64;
	
					switch (releaseSlotOwnership(prevTag, prevLo, frameSlices, heap, curFn.fnIdx, pc, op)) {
						case Err(e): return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_DROP_LOCAL:
					if (a0 < 0 || a0 >= frameLocals.top) {
						return unwindAndFail(makeErr(VM_EXEC_LOCAL_SLOT_OOB, "drop_local slot out of bounds: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (!VmDefer.shouldSuppressDrop(deferStack, callStack.length, a0)) {
						var dTag = frameLocals.tags[a0];
						var dLo = frameLocals.lo[a0];
						frameLocals.tags[a0] = VmMemory.TAG_UNIT;
						frameLocals.lo[a0] = 0;
						frameLocals.hi[a0] = 0;
						frameLocals.f64[a0] = 0.0;
						switch (releaseSlotOwnership(dTag, dLo, frameSlices, heap, curFn.fnIdx, pc, op)) {
							case Err(e): return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							case Ok(_):
						}
					}
				case BbcWriter.OP_MOVE_LOCAL:
					if (a0 < 0 || a0 >= frameLocals.top) {
						return unwindAndFail(makeErr(VM_EXEC_LOCAL_SLOT_OOB, "move_local slot out of bounds: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var mTag = frameLocals.tags[a0];
					var mLo = frameLocals.lo[a0];
					var mHi = frameLocals.hi[a0];
					var mF64 = frameLocals.f64[a0];
					var pushed = if (mTag == VmMemory.TAG_UNIT) {
						slots.pushUnitFast();
					} else if (mTag == VmMemory.TAG_BOOL) {
						slots.pushBoolFast(mLo != 0);
					} else if (mTag == VmMemory.TAG_I32) {
						slots.pushI32Fast(mLo);
					} else if (mTag == VmMemory.TAG_I64) {
						slots.pushI64Fast(mLo, mHi);
					} else if (mTag == VmMemory.TAG_U64) {
						slots.pushU64Fast(mLo, mHi);
					} else if (mTag == VmMemory.TAG_F32) {
						slots.pushF32Fast(FPHelper.i32ToFloat(mLo));
					} else if (mTag == VmMemory.TAG_F64) {
						slots.pushF64Fast(mF64);
					} else if (mTag == VmMemory.TAG_HEAP_REF) {
						slots.pushHeapRefFast(mLo);
					} else if (mTag == VmMemory.TAG_ARENA_HANDLE) {
						slots.pushArenaHandleFast(mLo, mHi);
					} else if (mTag == VmMemory.TAG_SLICE_VIEW) {
						slots.pushSliceViewFast(mLo, mHi);
					} else if (mTag == VmMemory.TAG_EXTERNAL_BUF) {
						slots.pushExternalBufFast(mLo, mHi);
					} else if (mTag == VmMemory.TAG_OPTION_NONE) {
						slots.pushOptionNoneFast();
					} else if (mTag == VmMemory.TAG_OPTION_SOME) {
						slots.pushOptionSomeFast(mHi, mLo, mF64);
					} else {
						slots.pushUnitFast();
					};
					if (!pushed) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (VmDefer.shouldSuppressDrop(deferStack, callStack.length, a0)) {
						// Captured by active defer: retain ownership on the returned copy
						// and keep the local slot live until after defer completes.
						switch (VmExecDyn.retainSlotRaw(mTag, mLo, frameSlices, heap)) {
							case Err(re):
								return unwindAndFail(makeErr(VM_EXEC_HEAP_ERROR, re, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							case Ok(_):
						}
					} else {
						// Ownership transferred: clear source slot so subsequent drop_local is a no-op
						frameLocals.tags[a0] = VmMemory.TAG_UNIT;
						frameLocals.lo[a0] = 0;
						frameLocals.hi[a0] = 0;
						frameLocals.f64[a0] = 0.0;
					}
				case BbcWriter.OP_SLICE_VIEW:
					if (slots.top - curStackBase < 3) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "slice_view requires 3 operands (base, start, len)", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (execSliceView(a0, slots, heap, extTable, dataTables, frameSlices, curFn.fnIdx, pc, op)) {
						case Err(e): return unwindAndFail(e, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_FIELD_GET:
					if (slots.top - curStackBase < 1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "field_get requires 1 operand", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecRecordArray.execFieldGet(a0, slots, heap, frameSlices, arena, arenaId, classTable)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_FIELD_SET:
					if (slots.top - curStackBase < 2) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "field_set requires 2 operands", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecRecordArray.execFieldSet(a0, slots, heap, frameSlices, arena, arenaId, classTable)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_RECORD_NEW:
					if (a1 < 0 || a1 >= curFn.recordLayouts.length) {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_OPCODE, "record_new layout index out of bounds: " + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (a0 < 0 || slots.top - curStackBase < a0) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "record_new stack underflow", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecRecordArray.execRecordNew(a0, curFn.recordLayouts[a1], slots, meter, heap, frameSlices)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_ARRAY_NEW:
					if (a1 < 0 || slots.top - curStackBase < a1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "array_new stack underflow", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecRecordArray.execArrayNew(a0, a1, slots, meter, heap, frameSlices)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_INDEX_GET:
					if (slots.top - curStackBase < 2) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "index_get requires 2 operands", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecRecordArray.execIndexGet(slots, heap, frameSlices)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_INDEX_SET:
					if (slots.top - curStackBase < 3) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "index_set requires 3 operands", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecRecordArray.execIndexSet(slots, meter, heap, frameSlices)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_ENUM_NEW:
					if (a1 < 0 || slots.top - curStackBase < a1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "enum_new stack underflow", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecEnumTupleMap.execEnumNew(a0, a1, slots, meter, heap, frameSlices)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_TUPLE_NEW:
					if (a1 < 0 || a1 >= curFn.recordLayouts.length) {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_OPCODE, "tuple_new layout index out of bounds: " + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (a0 < 0 || slots.top - curStackBase < a0) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "tuple_new stack underflow", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecEnumTupleMap.execTupleNew(a0, curFn.recordLayouts[a1], slots, meter, heap, frameSlices)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_TUPLE_GET:
					if (slots.top - curStackBase < 1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "tuple_get requires 1 operand", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecEnumTupleMap.execTupleGet(a0, slots, heap, frameSlices)) {
						case Err(e): return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_MAP_NEW:
					if (a0 < 0 || slots.top - curStackBase < a0 * 2) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "map_new stack underflow", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					switch (VmExecEnumTupleMap.execMapNew(a0, resolvedSipKey, slots, meter, heap, frameSlices)) {
						case Err(e):
							return unwindAndFail(mapAggErr(e, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_BLOCK:
					// Block scope marker; metered by fuelCost[pc].
				case BbcWriter.OP_IF_EXPR:
					if (a1 < 0 || a1 > count) {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_JUMP_TARGET, "if_expr target out of bounds: " + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var doJump = false;
					if (a0 == BbcWriter.IF_JUMP) {
						doJump = true;
					} else if (a0 == BbcWriter.IF_BRANCH_FALSE || a0 == BbcWriter.IF_BRANCH_TRUE) {
						if (slots.top - curStackBase < 1) {
							return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "if_expr requires boolean condition", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						var cond = VmExecCallFrame.popSaved(slots);
						if (cond == null) {
							return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "if_expr requires boolean condition", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						if (cond.tag != VmMemory.TAG_BOOL) {
							VmExecCallFrame.releaseSlotRaw(cond.tag, cond.lo, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "if_expr condition must be bool", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						doJump = (a0 == BbcWriter.IF_BRANCH_FALSE && cond.lo == 0)
							|| (a0 == BbcWriter.IF_BRANCH_TRUE && cond.lo != 0);
					} else {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_BRANCH_KIND, "invalid if_expr branchKind: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (doJump) {
						if (a1 <= pc) {
							var beFail = chargeBackEdgeOrRecover(meter, faultStack, curFn, frameLocals, curBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack, pc, op);
							if (beFail != null) {
								var rf = beFail.recovered;
								if (rf != null) {
									curFn = rf.fn;
									frameLocals = rf.locals;
									curBindings = rf.bindings;
									curStackBase = rf.stackBase;
									ops = curFn.ops;
									arg0 = curFn.arg0;
									arg1 = curFn.arg1;
									fuelCost = curFn.fuelCost;
									count = ops.length;
									if (!slots.pushI32Fast(rf.faultCode)) {
										return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
									}
									executed = executed + 1;
									pc = rf.exitPc + 1;
									continue;
								}
								return unwindAndFail(beFail.err, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							}
						}
						executed = executed + 1;
						pc = a1;
						continue;
					}
				case BbcWriter.OP_WHILE_LOOP:
					if (a0 < 0 || a0 > count) {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_JUMP_TARGET, "while_loop target out of bounds: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (slots.top - curStackBase < 1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "while_loop requires boolean condition", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var wCond = VmExecCallFrame.popSaved(slots);
					if (wCond == null) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "while_loop requires boolean condition", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (wCond.tag != VmMemory.TAG_BOOL) {
						VmExecCallFrame.releaseSlotRaw(wCond.tag, wCond.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "while_loop condition must be bool", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var isBackEdge = a0 <= pc;
					var takeWhile = isBackEdge ? (wCond.lo != 0) : (wCond.lo == 0);
					if (takeWhile) {
						if (isBackEdge) {
							var beFail = chargeBackEdgeOrRecover(meter, faultStack, curFn, frameLocals, curBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack, pc, op);
							if (beFail != null) {
								var rf = beFail.recovered;
								if (rf != null) {
									curFn = rf.fn;
									frameLocals = rf.locals;
									curBindings = rf.bindings;
									curStackBase = rf.stackBase;
									ops = curFn.ops;
									arg0 = curFn.arg0;
									arg1 = curFn.arg1;
									fuelCost = curFn.fuelCost;
									count = ops.length;
									if (!slots.pushI32Fast(rf.faultCode)) {
										return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
									}
									executed = executed + 1;
									pc = rf.exitPc + 1;
									continue;
								}
								return unwindAndFail(beFail.err, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							}
						}
						executed = executed + 1;
						pc = a0;
						continue;
					}
				case BbcWriter.OP_SWITCH_SCALAR:
					if (a0 < 0 || a0 > count) {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_JUMP_TARGET, "switch_scalar target out of bounds: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (slots.top - curStackBase < 2) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "switch_scalar requires scrutinee and case literal", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var caseVal = VmExecCallFrame.readSlot(slots, slots.top - 1);
					var scrutVal = VmExecCallFrame.readSlot(slots, slots.top - 2);
					VmExecCallFrame.popSaved(slots);
					if (!VmExecCallFrame.isScalarTag(scrutVal.tag) || !VmExecCallFrame.isScalarTag(caseVal.tag)) {
						VmExecCallFrame.releaseSlotRaw(caseVal.tag, caseVal.lo, frameSlices, heap);
						VmExecCallFrame.popSaved(slots);
						VmExecCallFrame.releaseSlotRaw(scrutVal.tag, scrutVal.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "switch_scalar requires scalar operands", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (VmExecCallFrame.scalarsEqual(scrutVal, caseVal)) {
						VmExecCallFrame.popSaved(slots);
						if (a0 <= pc) {
							var beFail = chargeBackEdgeOrRecover(meter, faultStack, curFn, frameLocals, curBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack, pc, op);
							if (beFail != null) {
								var rf = beFail.recovered;
								if (rf != null) {
									curFn = rf.fn;
									frameLocals = rf.locals;
									curBindings = rf.bindings;
									curStackBase = rf.stackBase;
									ops = curFn.ops;
									arg0 = curFn.arg0;
									arg1 = curFn.arg1;
									fuelCost = curFn.fuelCost;
									count = ops.length;
									if (!slots.pushI32Fast(rf.faultCode)) {
										return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
									}
									executed = executed + 1;
									pc = rf.exitPc + 1;
									continue;
								}
								return unwindAndFail(beFail.err, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							}
						}
						executed = executed + 1;
						pc = a0;
						continue;
					}
				case BbcWriter.OP_RETURN_EXPR:
					executed = executed + 1;
					if (callStack.length == 0) {
						if (deferStack != null) {
							var entryDefers = deferStack.popFrameEntries(0);
							var edi = 0;
							while (edi < entryDefers.length) {
								VmDefer.releaseUnpinnedAfterDefer(entryDefers[edi], frameLocals, curFn.localCount, deferStack, frameSlices, heap);
								edi = edi + 1;
							}
						}
						if (ownsEntryLocals) {
							VmExecCallFrame.releaseFrameLocals(frameLocals, curFn.localCount, frameSlices, heap);
						}
						return Ok({
							executedOps: executed,
							finalPc: pc + 1,
							remainingFuel: meter.remainingFuel(),
							stackTop: slots.top
						});
					}
					VmExecCallFrame.returnFromCallee(slots, curStackBase, frameSlices, heap);
					VmExecCallFrame.writeBackInout(curBindings, frameLocals, callStack, frameSlices, heap);
					if (deferStack != null) {
						var exitingDefers = deferStack.popFrameEntries(callStack.length);
						var xdi = 0;
						while (xdi < exitingDefers.length) {
							VmDefer.releaseUnpinnedAfterDefer(exitingDefers[xdi], frameLocals, curFn.localCount, deferStack, frameSlices, heap);
							xdi = xdi + 1;
						}
					}
					VmExecCallFrame.releaseFrameLocals(frameLocals, curFn.localCount, frameSlices, heap);
					while (faultStack.length > 0 && faultStack[faultStack.length - 1].callDepth >= callStack.length) {
						faultStack.pop();
					}
					var retFrame = callStack.pop();
					if (retFrame == null) {
						return Ok({
							executedOps: executed,
							finalPc: pc + 1,
							remainingFuel: meter.remainingFuel(),
							stackTop: slots.top
						});
					}
					curFn = retFrame.fn;
					frameLocals = retFrame.locals;
					curBindings = retFrame.inoutBindings;
					curStackBase = retFrame.stackBase;
					ops = curFn.ops;
					arg0 = curFn.arg0;
					arg1 = curFn.arg1;
					fuelCost = curFn.fuelCost;
					count = ops.length;
					pc = retFrame.returnPc;
					continue;
				case BbcWriter.OP_OPTION_NONE:
					switch (VmExecErr.execOptionNone(slots, curFn.fnIdx, pc, op)) {
						case Err(oe):
							return unwindAndFail(oe, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_OPTION_SOME:
					switch (VmExecErr.execOptionSome(slots, curStackBase, frameSlices, heap, meter, curFn.fnIdx, pc, op)) {
						case Err(oe):
							return unwindAndFail(oe, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_RESULT_OK:
					switch (VmExecErr.execResultCtor(false, a0, slots, curStackBase, frameSlices, heap, meter, curFn.fnIdx, pc, op)) {
						case Err(re):
							return unwindAndFail(re, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_RESULT_ERR:
					switch (VmExecErr.execResultCtor(true, a0, slots, curStackBase, frameSlices, heap, meter, curFn.fnIdx, pc, op)) {
						case Err(re):
							return unwindAndFail(re, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_MATCH_VARIANT:
					switch (VmExecErr.execMatchVariant(a0, slots, curStackBase, frameSlices, heap, curFn.fnIdx, pc, op)) {
						case Err(me):
							return unwindAndFail(me, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_FAULT_BOUNDARY:
					if (a0 == BbcWriter.FAULT_ENTER) {
						if (a1 < 0 || a1 >= count) {
							return unwindAndFail(makeErr(VM_EXEC_INVALID_FAULT_BOUNDARY, "fault_boundary exit pc out of bounds: " + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						faultStack.push({
							callDepth: callStack.length,
							stackBase: slots.top,
							enterPc: pc,
							exitPc: a1
						});
					} else if (a0 == BbcWriter.FAULT_EXIT) {
						if (faultStack.length == 0 || faultStack[faultStack.length - 1].callDepth != callStack.length) {
							return unwindAndFail(makeErr(VM_EXEC_INVALID_FAULT_BOUNDARY, "unmatched fault_boundary FAULT_EXIT at runtime", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						faultStack.pop();
					} else if (a0 == BbcWriter.FAULT_THROW) {
						var thrownSlot:VmSavedSlot = { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
						if (slots.top > curStackBase) {
							var poppedThrown = VmExecCallFrame.popSaved(slots);
							if (poppedThrown != null) {
								thrownSlot = poppedThrown;
							}
						}
						var rtf = recoverThrownFrame(faultStack, curFn, frameLocals, curBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack);
						if (rtf == null) {
							var trapMsg = VmExecDyn.readPanicReason(thrownSlot, heap);
							VmExecCallFrame.releaseSlotRaw(thrownSlot.tag, thrownSlot.lo, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_PANIC, trapMsg, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						curFn = rtf.fn;
						frameLocals = rtf.locals;
						curBindings = rtf.bindings;
						curStackBase = rtf.stackBase;
						ops = curFn.ops;
						arg0 = curFn.arg0;
						arg1 = curFn.arg1;
						fuelCost = curFn.fuelCost;
						count = ops.length;
						switch (VmExecCallFrame.pushSaved(slots, thrownSlot)) {
							case Err(me):
								VmExecCallFrame.releaseSlotRaw(thrownSlot.tag, thrownSlot.lo, frameSlices, heap);
								return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, me.message, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							case Ok(_):
						}
						executed = executed + 1;
						pc = rtf.exitPc + 1;
						continue;
					} else {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_FAULT_BOUNDARY, "invalid fault_boundary flag: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
				case BbcWriter.OP_LAMBDA:
					switch (VmExecClosureLoop.execLambda(a0, a1, slots, curStackBase, frameSlices, heap, meter, curFn.fnIdx, pc, op)) {
						case Err(le):
							return unwindAndFail(le, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_BREAK:
					if (a1 < 0 || a1 > count) {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_LOOP_DEPTH, "break target out of bounds: " + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					executed = executed + 1;
					pc = a1;
					popExitedFaultFrames(faultStack, callStack.length, pc);
					continue;
				case BbcWriter.OP_CONTINUE:
					if (a1 < 0 || a1 > count) {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_LOOP_DEPTH, "continue target out of bounds: " + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var contFail = chargeBackEdgeOrRecover(meter, faultStack, curFn, frameLocals, curBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack, pc, op);
					if (contFail != null) {
						var rf = contFail.recovered;
						if (rf != null) {
							curFn = rf.fn;
							frameLocals = rf.locals;
							curBindings = rf.bindings;
							curStackBase = rf.stackBase;
							ops = curFn.ops;
							arg0 = curFn.arg0;
							arg1 = curFn.arg1;
							fuelCost = curFn.fuelCost;
							count = ops.length;
							if (!slots.pushI32Fast(rf.faultCode)) {
								return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							}
							executed = executed + 1;
							pc = rf.exitPc + 1;
							continue;
						}
						return unwindAndFail(contFail.err, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					executed = executed + 1;
					pc = a1;
					popExitedFaultFrames(faultStack, callStack.length, pc);
					continue;
				case BbcWriter.OP_CALL:
					if (a0 != BbcWriter.CALL_DIRECT
						&& a0 != BbcWriter.CALL_INDIRECT
						&& a0 != BbcWriter.CALL_HOST
						&& a0 != BbcWriter.CALL_TAIL) {
						return unwindAndFail(makeErr(VM_EXEC_INVALID_CALL_KIND, "invalid callKind: " + a0, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (a1 < 0 || slots.top - curStackBase < a1 + 1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "call requires " + (a1 + 1) + " stack slots", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var calleeSlot = VmExecCallFrame.popSaved(slots);
					if (calleeSlot == null) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "call missing callee", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var isClosureCallee = (a0 == BbcWriter.CALL_INDIRECT || a0 == BbcWriter.CALL_TAIL) && calleeSlot.tag == VmMemory.TAG_HEAP_REF;
					if (calleeSlot.tag != VmMemory.TAG_I32 && !isClosureCallee) {
						VmExecCallFrame.releaseSlotRaw(calleeSlot.tag, calleeSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "call callee must be i32 index or closure ref", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var rawArgs:Array<VmSavedSlot> = [];
					var ai = 0;
					while (ai < a1) {
						rawArgs.push({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						ai = ai + 1;
					}
					var pi = a1 - 1;
					while (pi >= 0) {
						var poppedArg = VmExecCallFrame.popSaved(slots);
						if (poppedArg == null) {
							VmExecCallFrame.releaseSlotRaw(calleeSlot.tag, calleeSlot.lo, frameSlices, heap);
							VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "call argument underflow", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						rawArgs[pi] = poppedArg;
						pi = pi - 1;
					}
					if (a0 == BbcWriter.CALL_HOST) {
						var hostFn = hostTable != null ? hostTable.get(calleeSlot.lo) : null;
						var hVal:Null<VmSavedSlot> = null;
						var hErr:Null<VmExecError> = null;
						var hHandled = false;
						if (hostFn != null) {
							hHandled = true;
							switch (meter.checkEpoch()) {
								case Err(se):
									VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
									return unwindAndFail(mapFuelErr(se, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
								case Ok(_):
							}
							switch (meter.chargeHostCall()) {
								case Err(se):
									VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
									return unwindAndFail(mapFuelErr(se, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
								case Ok(_):
							}
							switch (hostFn(rawArgs, heap, meter)) {
								case Err(he): hErr = he;
								case Ok(rv): hVal = rv;
							}
						}
						if (!hHandled) {
							var hostLabel = (curFn.poolStrings != null && calleeSlot.lo >= 0 && calleeSlot.lo < curFn.poolStrings.length)
								? " (" + curFn.poolStrings[calleeSlot.lo] + ")"
								: "";
							VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_HOST_UNMAPPED, "unmapped host function id: " + calleeSlot.lo + hostLabel, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
						if (hErr != null) {
							var heNN:VmExecError = hErr;
							return unwindAndFail(heNN, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						} else if (hVal != null) {
							var retVal:VmSavedSlot = hVal;
							switch (meter.checkEpoch()) {
								case Err(se):
									VmExecCallFrame.releaseSlotRaw(retVal.tag, retVal.lo, frameSlices, heap);
									return unwindAndFail(mapFuelErr(se, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
								case Ok(_):
							}
							if (!VmExecCallFrame.pushSavedFast(slots, retVal)) {
								VmExecCallFrame.releaseSlotRaw(retVal.tag, retVal.lo, frameSlices, heap);
								return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							}
						}
					} else {
						var targetFnIdx = calleeSlot.lo;
						var closureCaps:Array<VmSavedSlot> = [];
						if (isClosureCallee) {
							if (heap == null) {
								VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
								return unwindAndFail(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required to invoke closure", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							}
							var unpackRes = VmExecClosureLoop.unpackClosure(heap, calleeSlot.lo, frameSlices, curFn.fnIdx, pc, op);
							VmExecCallFrame.releaseSlotRaw(calleeSlot.tag, calleeSlot.lo, frameSlices, heap);
							switch (unpackRes) {
								case Err(ue):
									VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
									return unwindAndFail(ue, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
								case Ok(cd):
									targetFnIdx = cd.fnIdx;
									closureCaps = cd.captures;
							}
						}
						if (mod == null) {
							VmExecCallFrame.releaseArgs(closureCaps, frameSlices, heap);
							VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_FN_NOT_FOUND, "module required for call opcode", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						var calleeFn = VmExecCallFrame.findFunctionIn(mod, targetFnIdx);
						if (calleeFn == null) {
							VmExecCallFrame.releaseArgs(closureCaps, frameSlices, heap);
							VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_FN_NOT_FOUND, "callee function index not found: " + targetFnIdx, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						if (calleeFn.localCount < 0 || calleeFn.localCount > maxLocalSlots) {
							VmExecCallFrame.releaseArgs(closureCaps, frameSlices, heap);
							VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_FRAME_TOO_LARGE, "callee localCount exceeds maxFrameBytes", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						var capCount = closureCaps.length;
						if (capCount + a1 > calleeFn.localCount) {
							VmExecCallFrame.releaseArgs(closureCaps, frameSlices, heap);
							VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "call argCount + captureCount exceeds callee localCount", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						var isTail = a0 == BbcWriter.CALL_TAIL;
						if (isTail && faultStack.length > 0 && faultStack[faultStack.length - 1].callDepth == callStack.length) {
							isTail = false;
						}
						if (isTail && deferStack != null && deferStack.countForFrame(callStack.length) > 0) {
							isTail = false;
						}
						if (!isTail && callStack.length + 1 >= maxCallDepth) {
							VmExecCallFrame.releaseArgs(closureCaps, frameSlices, heap);
							VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "call stack overflow (maxCallDepth=" + maxCallDepth + ")", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						}
						var newLocalsRes = VmExecCallFrame.allocFrameLocals(calleeFn.localCount, slots.pageSize);
						var newLocals = switch (newLocalsRes) {
							case Err(me):
								VmExecCallFrame.releaseArgs(closureCaps, frameSlices, heap);
								VmExecCallFrame.releaseArgs(rawArgs, frameSlices, heap);
								return unwindAndFail(mapMemoryErr(me, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							case Ok(nl): nl;
						};
						var capI = 0;
						while (capI < capCount) {
							VmExecCallFrame.writeSlot(newLocals, capI, closureCaps[capI]);
							capI = capI + 1;
						}
						var hasInout = calleeFn.inoutMask != 0;
						var newBindings:Array<VmInoutBinding> = hasInout ? [] : EMPTY_INOUT_BINDINGS;
						var forwarded:Null<Array<Bool>> = null;
						var seenInoutSlots:Null<Array<Int>> = null;
						if (hasInout) {
							seenInoutSlots = [];
							if (isTail && curBindings.length > 0) {
								forwarded = [];
								var bi = 0;
								while (bi < curBindings.length) {
									forwarded.push(false);
									bi = bi + 1;
								}
							}
						}
						var argI = 0;
						while (argI < a1) {
							var paramSlot = capCount + argI;
							var isInout = hasInout && paramSlot < 31 && ((calleeFn.inoutMask >>> paramSlot) & 1) != 0;
							if (isInout) {
								if (rawArgs[argI].tag != VmMemory.TAG_I32) {
									VmExecCallFrame.writeBackInoutWithLocal(newBindings, newLocals, frameLocals, callStack, frameSlices, heap);
									VmExecCallFrame.releaseFrameLocals(newLocals, calleeFn.localCount, frameSlices, heap);
									var rem = argI;
									while (rem < a1) {
										VmExecCallFrame.releaseSlotRaw(rawArgs[rem].tag, rawArgs[rem].lo, frameSlices, heap);
										rem = rem + 1;
									}
									var unwBindingsType = VmExecCallFrame.remainingBindingsForUnwind(isTail, curBindings, forwarded);
									return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "inout argument must be i32 slot index", curFn.fnIdx, pc, op), curFn, frameLocals, unwBindingsType, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
								}
								var cSlot = rawArgs[argI].lo;
								if (cSlot < 0 || cSlot >= frameLocals.top) {
									VmExecCallFrame.writeBackInoutWithLocal(newBindings, newLocals, frameLocals, callStack, frameSlices, heap);
									VmExecCallFrame.releaseFrameLocals(newLocals, calleeFn.localCount, frameSlices, heap);
									var rem2 = argI + 1;
									while (rem2 < a1) {
										VmExecCallFrame.releaseSlotRaw(rawArgs[rem2].tag, rawArgs[rem2].lo, frameSlices, heap);
										rem2 = rem2 + 1;
									}
									var unwBindingsOob = VmExecCallFrame.remainingBindingsForUnwind(isTail, curBindings, forwarded);
									return unwindAndFail(makeErr(VM_EXEC_LOCAL_SLOT_OOB, "inout caller slot out of bounds: " + cSlot, curFn.fnIdx, pc, op), curFn, frameLocals, unwBindingsOob, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
								}
								var seenDup = false;
								if (seenInoutSlots != null) {
									var si = 0;
									while (si < seenInoutSlots.length) {
										if (seenInoutSlots[si] == cSlot) {
											seenDup = true;
											break;
										}
										si = si + 1;
									}
								}
								if (seenDup) {
									VmExecCallFrame.writeBackInoutWithLocal(newBindings, newLocals, frameLocals, callStack, frameSlices, heap);
									VmExecCallFrame.releaseFrameLocals(newLocals, calleeFn.localCount, frameSlices, heap);
									var remDup = argI + 1;
									while (remDup < a1) {
										VmExecCallFrame.releaseSlotRaw(rawArgs[remDup].tag, rawArgs[remDup].lo, frameSlices, heap);
										remDup = remDup + 1;
									}
									var unwBindingsDup = VmExecCallFrame.remainingBindingsForUnwind(isTail, curBindings, forwarded);
									return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "duplicate inout slot aliasing in call: " + cSlot, curFn.fnIdx, pc, op), curFn, frameLocals, unwBindingsDup, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
								}
								if (seenInoutSlots != null) {
									seenInoutSlots.push(cSlot);
								}
								var moved = VmExecCallFrame.readSlot(frameLocals, cSlot);
								VmExecCallFrame.clearSlot(frameLocals, cSlot);
								VmExecCallFrame.writeSlot(newLocals, paramSlot, moved);
								if (isTail) {
									var bIdx = VmExecCallFrame.findInoutBinding(curBindings, cSlot);
									if (bIdx >= 0) {
										if (forwarded != null) {
											forwarded[bIdx] = true;
										}
										var outer = curBindings[bIdx];
										newBindings.push({ calleeParam: paramSlot, callerDepth: outer.callerDepth, callerSlot: outer.callerSlot });
									} else {
										newBindings.push({ calleeParam: paramSlot, callerDepth: callStack.length, callerSlot: cSlot });
									}
								} else {
									newBindings.push({ calleeParam: paramSlot, callerDepth: callStack.length, callerSlot: cSlot });
								}
							} else {
								VmExecCallFrame.writeSlot(newLocals, paramSlot, rawArgs[argI]);
							}
							argI = argI + 1;
						}
						if (isTail) {
							var keptBindings = VmExecCallFrame.remainingBindingsForUnwind(true, curBindings, forwarded);
							var tailErr = checkBackEdgeFuel(meter, curFn.fnIdx, pc, op);
							if (tailErr != null) {
								VmExecCallFrame.writeBackInoutWithLocal(newBindings, newLocals, frameLocals, callStack, frameSlices, heap);
								VmExecCallFrame.releaseFrameLocals(newLocals, calleeFn.localCount, frameSlices, heap);
								var rf = recoverFaultFrame(tailErr, faultStack, curFn, frameLocals, keptBindings, callStack, curStackBase, frameSlices, heap, slots, deferStack);
								if (rf != null) {
									curFn = rf.fn;
									frameLocals = rf.locals;
									curBindings = rf.bindings;
									curStackBase = rf.stackBase;
									ops = curFn.ops;
									arg0 = curFn.arg0;
									arg1 = curFn.arg1;
									fuelCost = curFn.fuelCost;
									count = ops.length;
									if (!slots.pushI32Fast(rf.faultCode)) {
										return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "L1 operand stack exceeded maxStackDepth", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
									}
									executed = executed + 1;
									pc = rf.exitPc + 1;
									continue;
								}
								return unwindAndFail(tailErr, curFn, frameLocals, keptBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
							}
							VmExecCallFrame.sweepOperandStack(slots, curStackBase, frameSlices, heap);
							VmExecCallFrame.writeBackInout(keptBindings, frameLocals, callStack, frameSlices, heap);
							if (callStack.length > 0 || ownsEntryLocals) {
								VmExecCallFrame.releaseFrameLocals(frameLocals, curFn.localCount, frameSlices, heap);
							}
						} else {
							callStack.push({
								fn: curFn,
								locals: frameLocals,
								returnPc: pc + 1,
								stackBase: curStackBase,
								inoutBindings: curBindings
							});
							curStackBase = slots.top;
						}
						curFn = calleeFn;
						if (isTail && callStack.length == 0) {
							ownsEntryLocals = true;
						}
						frameLocals = newLocals;
						curBindings = newBindings;
						ops = curFn.ops;
						arg0 = curFn.arg0;
						arg1 = curFn.arg1;
						fuelCost = curFn.fuelCost;
						count = ops.length;
						executed = executed + 1;
						pc = 0;
						continue;
					}
				case BbcWriter.OP_DYN_BOX:
					switch (VmExecDyn.execDynBox(a0, slots, frameSlices, heap, curFn.fnIdx, pc, op)) {
						case Err(de):
							return unwindAndFail(de, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
				case BbcWriter.OP_INTERFACE_CALL:
					if (slots.top - curStackBase < 1) {
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "interface_call requires dyn receiver", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var dynSlot = VmExecCallFrame.readSlot(slots, slots.top - 1);
					slots.top = slots.top - 1;
					if (dynSlot.tag != VmMemory.TAG_HEAP_REF || dynSlot.lo == VmSlabHeap.NULL_HEAP_REF) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "interface_call receiver must be a HeapRef to OBJ_DYN", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (heap == null) {
						return unwindAndFail(makeErr(VM_EXEC_HEAP_REQUIRED, "L2 slab heap required for interface_call", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var dynObj = switch (VmExecDyn.readDynObject(dynSlot.lo, heap, curFn.fnIdx, pc, op)) {
						case Err(de):
							VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
							return unwindAndFail(de, curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(o): o;
					};
					if (dynObj.ifaceTypeIdx != a0) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_DYN_IFACE_MISMATCH, "interface_call iface mismatch: expected " + a0 + ", got " + dynObj.ifaceTypeIdx, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (vtable == null) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_DYN_METHOD_NOT_FOUND, "vtable required for interface_call", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var mEntry = vtable.lookup(a0, dynObj.concreteTypeIdx, a1);
					if (mEntry == null) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_DYN_METHOD_NOT_FOUND, "dyn method not found: iface=" + a0 + " concrete=" + dynObj.concreteTypeIdx + " method=" + a1, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (mod == null) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_FN_NOT_FOUND, "module required for interface_call", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var icCalleeFn = VmExecCallFrame.findFunctionIn(mod, mEntry.fnIdx);
					if (icCalleeFn == null) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_FN_NOT_FOUND, "interface_call target function index not found: " + mEntry.fnIdx, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (icCalleeFn.inoutMask != 0) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "interface_call does not support inout parameters (inoutMask=" + icCalleeFn.inoutMask + ")", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (mEntry.argCount < 0 || slots.top - curStackBase < mEntry.argCount) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_STACK_UNDERFLOW, "interface_call argument underflow", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (icCalleeFn.localCount < 0 || icCalleeFn.localCount > maxLocalSlots) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_FRAME_TOO_LARGE, "interface_call callee localCount exceeds maxFrameBytes", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (1 + mEntry.argCount > icCalleeFn.localCount) {
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_TYPE_ERROR, "interface_call self + argCount exceeds callee localCount", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					if (callStack.length + 1 >= maxCallDepth) {
						var ovfAi = 0;
						while (ovfAi < mEntry.argCount && slots.top > curStackBase) {
							var ovfArg = VmExecCallFrame.readSlot(slots, slots.top - 1);
							slots.top = slots.top - 1;
							VmExecCallFrame.releaseSlotRaw(ovfArg.tag, ovfArg.lo, frameSlices, heap);
							ovfAi = ovfAi + 1;
						}
						VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
						return unwindAndFail(makeErr(VM_EXEC_STACK_OVERFLOW, "call stack overflow (maxCallDepth=" + maxCallDepth + ")", curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
					}
					var icArgs:Array<VmSavedSlot> = [];
					var icAi = 0;
					while (icAi < mEntry.argCount) {
						icArgs.push({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						icAi = icAi + 1;
					}
					var icRi = mEntry.argCount - 1;
					while (icRi >= 0) {
						icArgs[icRi] = VmExecCallFrame.readSlot(slots, slots.top - 1);
						slots.top = slots.top - 1;
						icRi = icRi - 1;
					}
					switch (VmExecDyn.retainSlotRaw(dynObj.inner.tag, dynObj.inner.lo, frameSlices, heap)) {
						case Err(re):
							VmExecCallFrame.releaseArgs(icArgs, frameSlices, heap);
							VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
							return unwindAndFail(makeErr(VM_EXEC_HEAP_ERROR, re, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(_):
					}
					VmExecCallFrame.releaseSlotRaw(dynSlot.tag, dynSlot.lo, frameSlices, heap);
					var icNewLocals = switch (VmExecCallFrame.allocFrameLocals(icCalleeFn.localCount, slots.pageSize)) {
						case Err(me):
							VmExecCallFrame.releaseSlotRaw(dynObj.inner.tag, dynObj.inner.lo, frameSlices, heap);
							VmExecCallFrame.releaseArgs(icArgs, frameSlices, heap);
							return unwindAndFail(mapMemoryErr(me, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
						case Ok(nl): nl;
					};
					VmExecCallFrame.writeSlot(icNewLocals, 0, dynObj.inner);
					var icWi = 0;
					while (icWi < mEntry.argCount) {
						VmExecCallFrame.writeSlot(icNewLocals, 1 + icWi, icArgs[icWi]);
						icWi = icWi + 1;
					}
					callStack.push({
						fn: curFn,
						locals: frameLocals,
						returnPc: pc + 1,
						stackBase: curStackBase,
						inoutBindings: curBindings
					});
					curStackBase = slots.top;
					curFn = icCalleeFn;
					frameLocals = icNewLocals;
					curBindings = [];
					ops = curFn.ops;
					arg0 = curFn.arg0;
					arg1 = curFn.arg1;
					fuelCost = curFn.fuelCost;
					count = ops.length;
					executed = executed + 1;
					pc = 0;
					continue;
				case BbcWriter.OP_PANIC:
					var panicMsg = "panic";
					if (slots.top > curStackBase) {
						var reasonSlot = VmExecCallFrame.readSlot(slots, slots.top - 1);
						slots.top = slots.top - 1;
						panicMsg = VmExecDyn.readPanicReason(reasonSlot, heap);
						VmExecCallFrame.releaseSlotRaw(reasonSlot.tag, reasonSlot.lo, frameSlices, heap);
					}
					// Unrecoverable VM Trap: ALWAYS bypass fault_boundary and unwind all frames.
					return unwindAndFail(makeErr(VM_EXEC_PANIC, panicMsg, curFn.fnIdx, pc, op), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
				default:
					return unwindAndFail(makeErr(
						VM_EXEC_INVALID_OPCODE,
						"invalid or unsupported flat opcode 0x" + StringTools.hex(op, 2),
						curFn.fnIdx,
						pc,
						op
					), curFn, frameLocals, curBindings, callStack, frameSlices, heap, slots, entryStackBase, ownsEntryLocals, deferStack, arena, arenaId);
			}

			executed = executed + 1;
			pc = pc + 1;
		}

		if (callStack.length > 0) {
			return unwindAndFail(
				makeErr(
					VM_EXEC_PANIC,
					"callee fell off end without OP_RET (pc=" + pc + ", count=" + count + ")",
					curFn.fnIdx,
					pc,
					-1
				),
				curFn,
				frameLocals,
				curBindings,
				callStack,
				frameSlices,
				heap,
				slots,
				entryStackBase,
				ownsEntryLocals,
				deferStack,
				arena,
				arenaId
			);
		}
		if (callStack.length == 0 && deferStack != null) {
			var fallDefers = deferStack.popFrameEntries(0);
			var fdi = 0;
			while (fdi < fallDefers.length) {
				VmDefer.releaseUnpinnedAfterDefer(fallDefers[fdi], frameLocals, curFn.localCount, deferStack, frameSlices, heap);
				fdi = fdi + 1;
			}
		}
		if (ownsEntryLocals && callStack.length == 0) {
			VmExecCallFrame.releaseFrameLocals(frameLocals, curFn.localCount, frameSlices, heap);
		}
		return Ok({
			executedOps: executed,
			finalPc: pc,
			remainingFuel: meter.remainingFuel(),
			stackTop: slots.top
		});
	}

	public static function execModule(
		mod:FlatModule,
		fnIdx:Int,
		cfg:ValidatedVmMemoryConfig,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap> = null
	):Result<VmExecResult, VmExecError> {
		return execModuleEx(mod, fnIdx, cfg, meter, heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null);
	}

	public static function execModuleEx(
		mod:FlatModule,
		fnIdx:Int,
		cfg:ValidatedVmMemoryConfig,
		meter:VmSandboxMeter,
		heap:Null<VmSlabHeap>,
		locals:Null<VmL1Slots>,
		extTable:Null<ExternalBufTable>,
		dataTables:Null<Array<Bytes>>,
		slices:Null<VmSliceTable>,
		maxFrameBytes:Int,
		arena:Null<VmArenaTable> = null,
		arenaId:Int = 0,
		classTable:Null<VmClassFieldTable> = null,
		sipKey:Null<SipHashKey> = null,
		hostTable:Null<VmHostTable> = null,
		maxCallDepth:Int = 1024,
		vtable:Null<VmDynVtableTable> = null,
		deferStack:Null<DeferStack> = null
	):Result<VmExecResult, VmExecError> {
		var target = VmExecCallFrame.findFunctionIn(mod, fnIdx);
		if (target == null) {
			return Err(makeErr(
				VM_EXEC_FN_NOT_FOUND,
				"function index not found: " + fnIdx,
				fnIdx,
				0,
				0
			));
		}
		var slots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		var statsRes = execFunctionEx(target, slots, meter, heap, locals, extTable, dataTables, slices, maxFrameBytes, arena, arenaId, classTable, sipKey, mod, hostTable, maxCallDepth, vtable, deferStack);
		return switch (statsRes) {
			case Err(e): Err(e);
			case Ok(stats): Ok({ slots: slots, stats: stats });
		};
	}
}

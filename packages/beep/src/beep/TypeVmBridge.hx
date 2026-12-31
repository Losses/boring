package beep;

import haxe.io.Bytes;
import haxe.io.FPHelper;
import std.HashMap;
import std.Result;
import beep.BbcReader;
import beep.BbcReader.BbcDecodedModule;
import beep.BbcWriter;
import beep.TypeVm;
import beep.TypeVm.TypeFieldInfo;
import beep.TypeVm.TypeVal;
import beep.TypeVm.TypeVmConfig;
import beep.TypeVm.TypeVmError;
import beep.TypeVm.TypeVmErrorCode;
import beep.VmExec;
import beep.VmExec.VmExecError;
import beep.VmExec.VmExecErrorCode;
import beep.VmExec.VmSliceTable;
import beep.VmExecRecordArray;
import beep.VmExecEnumTupleMap;
import beep.VmExecCallFrame;
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmExecDyn.VmDynVtableTable;
import beep.VmExecErr;
import beep.VmLower;
import beep.VmLower.FlatModule;
import beep.VmMemory;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmMemoryConfig;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxConfig;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

typedef ComptimeRecordField = {
	fieldPoolIdx:Int,
	name:String,
	value:ComptimeLiteral
}

enum ComptimeLiteral {
	CLUnit;
	CLBool(b:Bool);
	CLInt(n:Int);
	CLInt64(lo:Int, hi:Int);
	CLUInt64(lo:Int, hi:Int);
	CLFloat32(bits:Int);
	CLFloat64(v:Float);
	CLString(s:String);
	CLBytes(b:Bytes);
	CLOptionNone;
	CLOptionSome(val:ComptimeLiteral);
	CLArray(elems:Array<ComptimeLiteral>);
	CLRecord(fields:Array<ComptimeRecordField>);
	CLTuple(elems:Array<ComptimeLiteral>);
	CLVariant(tag:Int, args:Array<ComptimeLiteral>);
}

typedef ComptimeEvalResult = {
	literal:ComptimeLiteral,
	remainingFuel:Int,
	executedOps:Int,
	liveObjectsAfterCleanup:Int
}

/**
 * Bounded cache for compile-time function evaluation results.
 * Enforces TypeVmConfig.maxCacheEntries and TypeVmConfig.maxKeyLength.
 */
class ComptimeEvalCache {
	public var maxEntries:Int;
	public var maxKeyLength:Int;
	public var entries:HashMap<String, ComptimeLiteral>;
	public var count:Int;
	public var hits:Int;
	public var misses:Int;

	public function new(cfg:Null<TypeVmConfig> = null) {
		var eff = cfg != null ? cfg : TypeVm.defaultConfig();
		this.maxEntries = eff.maxCacheEntries;
		this.maxKeyLength = eff.maxKeyLength;
		this.entries = new HashMap<String, ComptimeLiteral>();
		this.count = 0;
		this.hits = 0;
		this.misses = 0;
	}

	public function lookup(key:String):Result<Null<ComptimeLiteral>, TypeVmError> {
		if (key.length > this.maxKeyLength) {
			return Err({
				code: TYPE_VM_KEY_TOO_LONG,
				message: "comptime cache key length " + key.length + " exceeds maxKeyLength " + this.maxKeyLength
			});
		}
		if (this.entries.exists(key)) {
			this.hits = this.hits + 1;
			return Ok(this.entries.get(key));
		}
		this.misses = this.misses + 1;
		return Ok(null);
	}

	public function store(key:String, lit:ComptimeLiteral):Result<Bool, TypeVmError> {
		if (key.length > this.maxKeyLength) {
			return Err({
				code: TYPE_VM_KEY_TOO_LONG,
				message: "comptime cache key length " + key.length + " exceeds maxKeyLength " + this.maxKeyLength
			});
		}
		if (!this.entries.exists(key)) {
			if (this.count >= this.maxEntries) {
				return Err({
					code: TYPE_VM_CACHE_EXCEEDED,
					message: "comptime cache reached maxCacheEntries " + this.maxEntries
				});
			}
			this.count = this.count + 1;
		}
		this.entries.set(key, lit);
		return Ok(true);
	}
}

/**
 * Isolated compile-time sandbox bridge for evalComptimeFnToLiteral.
 *
 * Lives strictly above TypeVm.hx so TypeVmEvaluator keeps zero reverse
 * imports of Vm, VmExec, VmLower, VmSlabHeap, BbcWriter, or BbcReader.
 * Every invocation constructs a fresh, isolated pure-only VmExec instance
 * with zero host capabilities (no CAP_PURE_HOST, no CAP_EXTERN, no
 * CAP_WRITES, no L3 arena, no IO, no shared mutable state).
 *
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg.
 */
class TypeVmBridge {
	public static inline var ALLOWED_PURE_CAP_MASK:Int = 0x0018;
	static inline var MAX_LITERAL_NODES:Int = 4096;

	static function mkErr(code:TypeVmErrorCode, message:String):TypeVmError {
		return { code: code, message: message };
	}

	public static function validateConfig(cfg:Null<TypeVmConfig>):Result<TypeVmConfig, TypeVmError> {
		var eff = cfg != null ? cfg : TypeVm.defaultConfig();
		if (eff.maxRecursionDepth <= 0) {
			return Err(mkErr(TYPE_VM_DEPTH_EXCEEDED, "maxRecursionDepth must be > 0"));
		}
		if (eff.maxFuel <= 0) {
			return Err(mkErr(TYPE_VM_FUEL_EXCEEDED, "maxFuel must be > 0"));
		}
		if (eff.maxCacheEntries <= 0) {
			return Err(mkErr(TYPE_VM_CACHE_EXCEEDED, "maxCacheEntries must be > 0"));
		}
		if (eff.maxKeyLength <= 0) {
			return Err(mkErr(TYPE_VM_KEY_TOO_LONG, "maxKeyLength must be > 0"));
		}
		return Ok(eff);
	}

	static function makeSandboxMemoryConfig(eff:TypeVmConfig):VmMemoryConfig {
		var stackDepth = eff.maxRecursionDepth * 16;
		if (stackDepth < 256) {
			stackDepth = 256;
		}
		if (stackDepth > VmMemory.DEFAULT_MAX_STACK_DEPTH) {
			stackDepth = VmMemory.DEFAULT_MAX_STACK_DEPTH;
		}
		return {
			pageSize: VmMemory.DEFAULT_PAGE_SIZE,
			initialPages: 2,
			maxPages: 64,
			maxIslandPages: 1,
			maxMemoryBytesLo: 4194304,
			maxMemoryBytesHi: 0,
			maxCallDepth: eff.maxRecursionDepth,
			maxCompiledBytes: VmMemory.DEFAULT_MAX_COMPILED_BYTES,
			maxStackDepth: stackDepth,
			shrinkHighWatermark: VmMemory.DEFAULT_SHRINK_HIGH_WATERMARK,
			shrinkLowWatermark: VmMemory.DEFAULT_SHRINK_LOW_WATERMARK,
			shrinkIdleTicks: VmMemory.DEFAULT_SHRINK_IDLE_TICKS,
			minRetainedPages: 1
		};
	}

	static function makeSandboxMeterConfig(eff:TypeVmConfig):VmSandboxConfig {
		return {
			initialFuel: eff.maxFuel,
			hostCallFuelCost: eff.maxFuel + 1,
			defaultLinearUnitScale: 1,
			maxAllocBytes: 4194304,
			maxNestingDepth: eff.maxRecursionDepth,
			maxNodeCount: MAX_LITERAL_NODES,
			maxExternalBytes: 0
		};
	}

	static function mapExecError(err:VmExecError):TypeVmError {
		var code = switch (err.code) {
			case VM_EXEC_FUEL_EXHAUSTED: TYPE_VM_FUEL_EXCEEDED;
			case VM_EXEC_STACK_OVERFLOW: TYPE_VM_DEPTH_EXCEEDED;
			case VM_EXEC_HOST_UNMAPPED: TYPE_VM_FORBIDDEN_CAP;
			case VM_EXEC_PANIC: COMPILE_ERROR;
			case VM_EXEC_INVALID_OPCODE
				| VM_EXEC_INVALID_BOOL
				| VM_EXEC_STACK_UNDERFLOW
				| VM_EXEC_MEMORY_ERROR
				| VM_EXEC_FN_NOT_FOUND
				| VM_EXEC_DIV_BY_ZERO
				| VM_EXEC_TYPE_ERROR
				| VM_EXEC_CONST_ERROR
				| VM_EXEC_HEAP_REQUIRED
				| VM_EXEC_HEAP_ERROR
				| VM_EXEC_LOCAL_SLOT_OOB
				| VM_EXEC_FRAME_TOO_LARGE
				| VM_EXEC_SLICE_OOB
				| VM_EXEC_SLICE_INVALID
				| VM_INDEX_OOB
				| VM_STALE_ARENA_HANDLE
				| VM_EXEC_IMMUTABLE_RECORD
				| VM_EXEC_FIELD_NOT_FOUND
				| VM_EXEC_ARENA_IN_L2
				| VM_EXEC_INVALID_ENUM_TAG
				| VM_EXEC_INVALID_CALL_KIND
				| VM_EXEC_INVALID_BRANCH_KIND
				| VM_EXEC_INVALID_JUMP_TARGET
				| VM_EXEC_INVALID_LAMBDA_KIND
				| VM_EXEC_INVALID_LOOP_DEPTH
				| VM_EXEC_MATCH_ARITY_MISMATCH
				| VM_EXEC_INVALID_FAULT_BOUNDARY
				| VM_EXEC_DYN_IFACE_MISMATCH
				| VM_EXEC_DYN_METHOD_NOT_FOUND:
				TYPE_VM_INVALID_OP;
		};
		var msg = VmExec.errorCodeName(err.code) + ": " + err.message;
		if (err.code == VM_EXEC_MEMORY_ERROR && err.message.indexOf("node count") != -1) {
			msg = "comptime literal node count exceeded " + MAX_LITERAL_NODES + " (" + msg + ")";
		}
		return mkErr(code, msg);
	}

	static function readSavedSlotAt(heap:VmSlabHeap, objRef:Int, baseOff:Int):Result<VmSavedSlot, TypeVmError> {
		var tag = switch (heap.readPayloadI32LE(objRef, baseOff)) {
			case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
			case Ok(v): v;
		};
		var lo = switch (heap.readPayloadI32LE(objRef, baseOff + 4)) {
			case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
			case Ok(v): v;
		};
		var hi = switch (heap.readPayloadI32LE(objRef, baseOff + 8)) {
			case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
			case Ok(v): v;
		};
		var fLo = switch (heap.readPayloadI32LE(objRef, baseOff + 12)) {
			case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
			case Ok(v): v;
		};
		var fHi = switch (heap.readPayloadI32LE(objRef, baseOff + 16)) {
			case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
			case Ok(v): v;
		};
		return Ok({
			tag: tag,
			lo: lo,
			hi: hi,
			f64: FPHelper.i64ToDouble(fLo, fHi)
		});
	}

	static function lookupPoolString(poolStrings:Null<Array<String>>, idx:Int):String {
		if (poolStrings != null && idx >= 0 && idx < poolStrings.length) {
			return poolStrings[idx];
		}
		return "f" + idx;
	}

	public static function decodeSlotToLiteral(
		slot:VmSavedSlot,
		heap:VmSlabHeap,
		poolStrings:Null<Array<String>>,
		depth:Int,
		maxDepth:Int,
		budget:Array<Int>
	):Result<ComptimeLiteral, TypeVmError> {
		if (depth > maxDepth) {
			return Err(mkErr(TYPE_VM_DEPTH_EXCEEDED, "comptime literal nesting exceeded maxRecursionDepth " + maxDepth));
		}
		if (budget[0] <= 0) {
			return Err(mkErr(TYPE_VM_INVALID_OP, "comptime literal node count exceeded " + MAX_LITERAL_NODES));
		}
		budget[0] = budget[0] - 1;

		if (slot.tag == VmMemory.TAG_UNIT) {
			return Ok(CLUnit);
		}
		if (slot.tag == VmMemory.TAG_BOOL) {
			return Ok(CLBool(slot.lo != 0));
		}
		if (slot.tag == VmMemory.TAG_I32) {
			return Ok(CLInt(slot.lo));
		}
		if (slot.tag == VmMemory.TAG_I64) {
			return Ok(CLInt64(slot.lo, slot.hi));
		}
		if (slot.tag == VmMemory.TAG_U64) {
			return Ok(CLUInt64(slot.lo, slot.hi));
		}
		if (slot.tag == VmMemory.TAG_F32) {
			return Ok(CLFloat32(slot.lo));
		}
		if (slot.tag == VmMemory.TAG_F64) {
			return Ok(CLFloat64(slot.f64));
		}
		if (slot.tag == VmMemory.TAG_OPTION_NONE) {
			return Ok(CLOptionNone);
		}
		if (slot.tag == VmMemory.TAG_OPTION_SOME) {
			var innerSlot = VmExecErr.readOptionInlinePayload(slot);
			var innerRes = decodeSlotToLiteral(innerSlot, heap, poolStrings, depth + 1, maxDepth, budget);
			return switch (innerRes) {
				case Err(e): Err(e);
				case Ok(lit): Ok(CLOptionSome(lit));
			};
		}
		if (slot.tag == VmMemory.TAG_ARENA_HANDLE) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "L3 arena handle cannot be returned as a comptime literal"));
		}
		if (slot.tag == VmMemory.TAG_EXTERNAL_BUF) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "external buffer handle cannot be returned as a comptime literal"));
		}
		if (slot.tag == VmMemory.TAG_SLICE_VIEW) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "slice view cannot be returned as a comptime literal"));
		}
		if (slot.tag != VmMemory.TAG_HEAP_REF) {
			return Err(mkErr(TYPE_VM_INVALID_OP, "unsupported comptime return slot tag: " + slot.tag));
		}

		var objRef = slot.lo;
		var objTag = switch (heap.getObjTag(objRef)) {
			case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
			case Ok(t): t;
		};

		if (objTag == VmSlabHeap.OBJ_STRING) {
			var strBytes = switch (VmExec.readLengthPrefixed(heap, objRef)) {
				case Err(e): return Err(mapExecError(e));
				case Ok(b): b;
			};
			return Ok(CLString(strBytes.getString(0, strBytes.length)));
		}
		if (objTag == VmSlabHeap.OBJ_BYTES) {
			var rawBytes = switch (VmExec.readLengthPrefixed(heap, objRef)) {
				case Err(e): return Err(mapExecError(e));
				case Ok(b): b;
			};
			return Ok(CLBytes(rawBytes));
		}
		if (objTag == VmSlabHeap.OBJ_ARRAY) {
			var count = switch (heap.getMeta16(objRef)) {
				case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
				case Ok(c): c;
			};
			var entriesBase = count * 4 + VmExecRecordArray.META_BYTES;
			var elems:Array<ComptimeLiteral> = [];
			var i = 0;
			while (i < count) {
				var elemSlot = switch (readSavedSlotAt(heap, objRef, entriesBase + i * VmExecRecordArray.ARR_ENTRY_BYTES)) {
					case Err(e): return Err(e);
					case Ok(s): s;
				};
				var elemLit = switch (decodeSlotToLiteral(elemSlot, heap, poolStrings, depth + 1, maxDepth, budget)) {
					case Err(e): return Err(e);
					case Ok(l): l;
				};
				elems.push(elemLit);
				i = i + 1;
			}
			return Ok(CLArray(elems));
		}
		if (objTag == VmSlabHeap.OBJ_RECORD) {
			var fieldCount = switch (heap.getMeta16(objRef)) {
				case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
				case Ok(c): c;
			};
			var metaBase = fieldCount * 4;
			var aggKind = switch (heap.readPayloadI32LE(objRef, metaBase + 4)) {
				case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
				case Ok(k): k;
			};
			var entriesBase = metaBase + VmExecRecordArray.META_BYTES;
			if (aggKind == VmExecEnumTupleMap.AGG_KIND_TUPLE) {
				var tupleElems:Array<ComptimeLiteral> = [];
				var ti = 0;
				while (ti < fieldCount) {
					var tSlot = switch (readSavedSlotAt(heap, objRef, entriesBase + ti * VmExecRecordArray.REC_ENTRY_BYTES + 4)) {
						case Err(e): return Err(e);
						case Ok(s): s;
					};
					var tLit = switch (decodeSlotToLiteral(tSlot, heap, poolStrings, depth + 1, maxDepth, budget)) {
						case Err(e): return Err(e);
						case Ok(l): l;
					};
					tupleElems.push(tLit);
					ti = ti + 1;
				}
				return Ok(CLTuple(tupleElems));
			}
			if (aggKind != VmExecRecordArray.AGG_KIND_RECORD) {
				return Err(mkErr(TYPE_VM_INVALID_OP, "invalid aggregate kind in OBJ_RECORD: " + aggKind));
			}
			var fields:Array<ComptimeRecordField> = [];
			var fi = 0;
			while (fi < fieldCount) {
				var eBase = entriesBase + fi * VmExecRecordArray.REC_ENTRY_BYTES;
				var poolIdx = switch (heap.readPayloadI32LE(objRef, eBase)) {
					case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
					case Ok(p): p;
				};
				var fSlot = switch (readSavedSlotAt(heap, objRef, eBase + 4)) {
					case Err(e): return Err(e);
					case Ok(s): s;
				};
				var fLit = switch (decodeSlotToLiteral(fSlot, heap, poolStrings, depth + 1, maxDepth, budget)) {
					case Err(e): return Err(e);
					case Ok(l): l;
				};
				fields.push({
					fieldPoolIdx: poolIdx,
					name: lookupPoolString(poolStrings, poolIdx),
					value: fLit
				});
				fi = fi + 1;
			}
			return Ok(CLRecord(fields));
		}
		if (objTag == VmSlabHeap.OBJ_VARIANT) {
			var vTag = switch (VmExecEnumTupleMap.readEnumTag(objRef, heap)) {
				case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
				case Ok(t): t;
			};
			var argCount = switch (heap.getMeta16(objRef)) {
				case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
				case Ok(c): c;
			};
			var args:Array<ComptimeLiteral> = [];
			var ai = 0;
			while (ai < argCount) {
				var aSlot = switch (VmExecEnumTupleMap.readEnumPayload(objRef, ai, heap)) {
					case Err(e): return Err(mkErr(TYPE_VM_INVALID_OP, e.message));
					case Ok(s): s;
				};
				var aLit = switch (decodeSlotToLiteral(aSlot, heap, poolStrings, depth + 1, maxDepth, budget)) {
					case Err(e): return Err(e);
					case Ok(l): l;
				};
				args.push(aLit);
				ai = ai + 1;
			}
			return Ok(CLVariant(vTag, args));
		}
		if (objTag == VmSlabHeap.OBJ_CLOSURE) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "closure object cannot be returned as a comptime literal"));
		}
		if (objTag == VmSlabHeap.OBJ_DYN) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "dyn trait object cannot be returned as a comptime literal"));
		}
		if (objTag == VmSlabHeap.OBJ_MAP) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "map object cannot be returned as a comptime literal"));
		}
		return Err(mkErr(TYPE_VM_INVALID_OP, "unsupported L2 heap object tag for comptime literal: " + objTag));
	}

	/**
	 * Converts a comptime literal into a TypeVm TypeVal when directly representable.
	 */
	public static function literalToTypeVal(lit:ComptimeLiteral):Result<TypeVal, TypeVmError> {
		return switch (lit) {
			case CLUnit: Ok(TVPrim("Unit"));
			case CLBool(b): Ok(TVLitBool(b));
			case CLInt(n): Ok(TVLitInt(n));
			case CLInt64(_, _): Ok(TVPrim("Int64"));
			case CLUInt64(_, _): Ok(TVPrim("UInt64"));
			case CLFloat32(_): Ok(TVPrim("Float32"));
			case CLFloat64(_): Ok(TVPrim("Float64"));
			case CLString(s): Ok(TVLitStr(s));
			case CLBytes(_): Ok(TVPrim("Bytes"));
			case CLOptionNone: Ok(TVNamed("Option<Never>"));
			case CLOptionSome(inner):
				var innerTy = switch (literalToTypeVal(inner)) {
					case Err(e): return Err(e);
					case Ok(v): v;
				};
				Ok(TVNamed("Option<" + TypeVm.valToString(innerTy) + ">"));
			case CLArray(elems):
				if (elems.length == 0) {
					return Ok(TVNamed("Array<Never>"));
				}
				var unique:Array<TypeVal> = [];
				var i = 0;
				while (i < elems.length) {
					var ev = switch (literalToTypeVal(elems[i])) {
						case Err(e): return Err(e);
						case Ok(v): v;
					};
					var seen = false;
					var j = 0;
					while (j < unique.length) {
						if (TypeVm.valsEqual(unique[j], ev)) {
							seen = true;
							break;
						}
						j = j + 1;
					}
					if (!seen) {
						unique.push(ev);
					}
					i = i + 1;
				}
				var elemTy = unique.length == 1 ? unique[0] : TVUnion(unique);
				Ok(TVNamed("Array<" + TypeVm.valToString(elemTy) + ">"));
			case CLTuple(elems):
				var tElems:Array<TypeVal> = [];
				var ti = 0;
				while (ti < elems.length) {
					var tv = switch (literalToTypeVal(elems[ti])) {
						case Err(e): return Err(e);
						case Ok(v): v;
					};
					tElems.push(tv);
					ti = ti + 1;
				}
				Ok(TVTuple(tElems));
			case CLVariant(tag, args):
				if (args.length == 0) {
					return Ok(TVNamed("Variant#" + tag));
				}
				var argStrs:Array<String> = [];
				var ai = 0;
				while (ai < args.length) {
					var av = switch (literalToTypeVal(args[ai])) {
						case Err(e): return Err(e);
						case Ok(v): v;
					};
					argStrs.push(TypeVm.valToString(av));
					ai = ai + 1;
				}
				Ok(TVNamed("Variant#" + tag + "(" + argStrs.join(", ") + ")"));
			case CLRecord(fields):
				var tFields:Array<TypeFieldInfo> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					var fv = switch (literalToTypeVal(f.value)) {
						case Err(e): return Err(e);
						case Ok(v): v;
					};
					tFields.push({
						name: f.name,
						ty: fv,
						isPrivate: false,
						declOrder: i,
						originModule: "<comptime>"
					});
					i = i + 1;
				}
				Ok(TVRecord(tFields));
		};
	}

	/**
	 * Formats a VM trap error while preserving the original mapped error code
	 * and message even when L2 objects remain live at the trap point.
	 */
	public static function formatTrapError(ve:VmExecError, leakOnErr:Int):TypeVmError {
		var mapped = mapExecError(ve);
		if (leakOnErr != 0) {
			return mkErr(
				mapped.code,
				mapped.message + " [leaked " + leakOnErr + " L2 objects on trap]"
			);
		}
		return mapped;
	}

	static function releaseAllSlots(slots:VmL1Slots, slices:VmSliceTable, heap:VmSlabHeap):Void {
		while (slots.top > 0) {
			var topSlot = VmExecCallFrame.readSlot(slots, slots.top - 1);
			slots.top = slots.top - 1;
			VmExecCallFrame.releaseSlotRaw(topSlot.tag, topSlot.lo, slices, heap);
		}
	}

	/**
	 * Executes a pure compile-time function inside a brand-new isolated VmExec
	 * sandbox configured strictly from TypeVmConfig with zero host capabilities.
	 */
	public static function evalComptimeFnToLiteral(
		mod:FlatModule,
		fnIdx:Int,
		cfg:Null<TypeVmConfig> = null,
		vtable:Null<VmDynVtableTable> = null
	):Result<ComptimeEvalResult, TypeVmError> {
		var eff = switch (validateConfig(cfg)) {
			case Err(e): return Err(e);
			case Ok(c): c;
		};
		var targetFn = VmExecCallFrame.findFunction(mod, fnIdx);
		if (targetFn == null) {
			return Err(mkErr(TYPE_VM_UNKNOWN_SYMBOL, "comptime function index not found: " + fnIdx));
		}

		var memCfgRes = VmMemory.validateConfig(makeSandboxMemoryConfig(eff));
		var memCfg:ValidatedVmMemoryConfig = switch (memCfgRes) {
			case Err(me): return Err(mkErr(TYPE_VM_INVALID_OP, me.message));
			case Ok(vc): vc;
		};
		var meterRes = VmSandboxMeter.create(makeSandboxMeterConfig(eff));
		var meter = switch (meterRes) {
			case Err(se): return Err(mkErr(TYPE_VM_INVALID_OP, se.message));
			case Ok(m): m;
		};

		// Fresh isolated L2 slab heap, slice table, and deny-all host table.
		// Zero L3 arena, zero external buffers, zero shared mutable state.
		var mem = new VmPagedMemory(memCfg);
		var heap = new VmSlabHeap(mem);
		var slices = new VmSliceTable();
		var emptyHostTable = new VmHostTable();
		var maxFrameBytes = VmMemory.MAX_FRAME_BYTES;

		var execRes = VmExec.execModuleEx(
			mod,
			fnIdx,
			memCfg,
			meter,
			heap,
			null,
			null,
			null,
			slices,
			maxFrameBytes,
			null,
			0,
			null,
			null,
			emptyHostTable,
			eff.maxRecursionDepth,
			vtable
		);

		var run = switch (execRes) {
			case Err(ve):
				return Err(formatTrapError(ve, heap.getStats().liveObjects));
			case Ok(r): r;
		};

		var literal:ComptimeLiteral = CLUnit;
		var decodeErr:Null<TypeVmError> = null;
		if (run.slots.top > 0) {
			var topSlot = VmExecCallFrame.readSlot(run.slots, run.slots.top - 1);
			var budget = [MAX_LITERAL_NODES];
			switch (decodeSlotToLiteral(topSlot, heap, targetFn.poolStrings, 0, eff.maxRecursionDepth, budget)) {
				case Err(de): decodeErr = de;
				case Ok(lit): literal = lit;
			}
		} else {
			// Normal return with an empty L1 result stack represents Unit (void return).
			literal = CLUnit;
		}

		releaseAllSlots(run.slots, slices, heap);
		var liveAfter = heap.getStats().liveObjects;

		if (decodeErr != null) {
			return Err(decodeErr);
		}
		if (liveAfter != 0) {
			return Err(mkErr(TYPE_VM_INVALID_OP, "comptime sandbox leaked " + liveAfter + " L2 objects after cleanup"));
		}

		return Ok({
			literal: literal,
			remainingFuel: run.stats.remainingFuel,
			executedOps: run.stats.executedOps,
			liveObjectsAfterCleanup: liveAfter
		});
	}

	/**
	 * Cached wrapper over evalComptimeFnToLiteral honoring maxCacheEntries and maxKeyLength.
	 */
	public static function evalComptimeFnCached(
		cache:ComptimeEvalCache,
		cacheKey:String,
		mod:FlatModule,
		fnIdx:Int,
		cfg:Null<TypeVmConfig> = null,
		vtable:Null<VmDynVtableTable> = null
	):Result<ComptimeEvalResult, TypeVmError> {
		var eff = switch (validateConfig(cfg)) {
			case Err(e): return Err(e);
			case Ok(c): c;
		};
		var hitRes = cache.lookup(cacheKey);
		var hit = switch (hitRes) {
			case Err(e): return Err(e);
			case Ok(v): v;
		};
		if (hit != null) {
			return Ok({
				literal: hit,
				remainingFuel: eff.maxFuel,
				executedOps: 0,
				liveObjectsAfterCleanup: 0
			});
		}
		var evalRes = evalComptimeFnToLiteral(mod, fnIdx, eff, vtable);
		return switch (evalRes) {
			case Err(e): Err(e);
			case Ok(r):
				switch (cache.store(cacheKey, r.literal)) {
					case Err(se): Err(se);
					case Ok(_): Ok(r);
				}
		};
	}

	/**
	 * Allows only pure semantic marker flags (CAP_SENDABLE, CAP_SEALED).
	 * Rejects CAP_PURE_HOST, CAP_EXTERN, CAP_WRITES, and any unknown/reserved bits.
	 */
	public static function validatePureComptimeCapabilities(dm:BbcDecodedModule):Result<Bool, TypeVmError> {
		var i = 0;
		while (i < dm.metaDecls.length) {
			var decl = dm.metaDecls[i];
			var disallowed = decl.capFlags & ~ALLOWED_PURE_CAP_MASK;
			if (disallowed != 0) {
				var capMsg = "forbidden capability flags 0x" + StringTools.hex(disallowed, 4);
				if ((disallowed & BbcWriter.CAP_PURE_HOST) != 0) {
					capMsg = "CAP_PURE_HOST forbidden in pure comptime sandbox";
				} else if ((disallowed & BbcWriter.CAP_EXTERN) != 0) {
					capMsg = "CAP_EXTERN forbidden in pure comptime sandbox";
				} else if ((disallowed & BbcWriter.CAP_WRITES) != 0) {
					capMsg = "CAP_WRITES forbidden in pure comptime sandbox";
				}
				return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, capMsg + " on decl " + decl.declOrder));
			}
			i = i + 1;
		}
		return Ok(true);
	}

	/**
	 * End-to-end .bbc -> BbcReader.decode -> capability gate -> VmLower -> isolated VmExec bridge.
	 */
	public static function evalBbcComptimeFnToLiteral(
		bbcBytes:Bytes,
		fnIdx:Int,
		cfg:Null<TypeVmConfig> = null
	):Result<ComptimeEvalResult, TypeVmError> {
		var opts = BbcReader.defaultLoadOptions();
		opts.untrusted = false;
		var decodeRes = BbcReader.decodeWithOptions(bbcBytes, opts);
		var dm = switch (decodeRes) {
			case Err(de):
				var code = de.code == "UNTRUSTED_PURE_HOST" ? TYPE_VM_FORBIDDEN_CAP : TYPE_VM_INVALID_OP;
				return Err(mkErr(code, "bbc decode failed [" + de.code + "]: " + de.message));
			case Ok(m): m;
		};
		if (dm.executeTypeFns) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "runtime .bbc decode must keep executeTypeFns = false"));
		}
		switch (validatePureComptimeCapabilities(dm)) {
			case Err(e): return Err(e);
			case Ok(_):
		}
		if (fnIdx < 0 || fnIdx >= dm.functions.length) {
			return Err(mkErr(TYPE_VM_INVALID_OP, "comptime fnIdx out of bounds: " + fnIdx));
		}
		var targetFnName = dm.functions[fnIdx].name;
		var isListedTypeFn = false;
		var tfi = 0;
		while (tfi < dm.typeFns.length) {
			if (dm.typeFns[tfi].name == targetFnName) {
				isListedTypeFn = true;
				break;
			}
			tfi = tfi + 1;
		}
		if (!isListedTypeFn) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "function '" + targetFnName + "' (fnIdx=" + fnIdx + ") is not listed in META.typeFns"));
		}
		var lowerRes = VmLower.lowerModule(dm, VmLower.DEFAULT_MAX_COMPILED_BYTES);
		var flatMod = switch (lowerRes) {
			case Err(le): return Err(mkErr(TYPE_VM_INVALID_OP, "bbc lowering failed [" + VmLower.errorCodeName(le.code) + "]: " + le.message));
			case Ok(fm): fm;
		};
		return evalComptimeFnToLiteral(flatMod, fnIdx, cfg);
	}

	/**
	 * Verifies that decoding a .bbc module refuses to execute META.typeFns on runtime load.
	 */
	public static function checkRuntimeRefusesTypeFns(bbcBytes:Bytes, untrusted:Bool):Result<Bool, TypeVmError> {
		var opts = BbcReader.defaultLoadOptions();
		opts.untrusted = untrusted;
		var decodeRes = BbcReader.decodeWithOptions(bbcBytes, opts);
		var dm = switch (decodeRes) {
			case Err(de):
				var code = de.code == "UNTRUSTED_PURE_HOST" ? TYPE_VM_FORBIDDEN_CAP : TYPE_VM_INVALID_OP;
				return Err(mkErr(code, "bbc decode failed [" + de.code + "]: " + de.message));
			case Ok(m): m;
		};
		if (dm.executeTypeFns) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "expected executeTypeFns == false on runtime .bbc load"));
		}
		if (untrusted && dm.typeFns.length != 0) {
			return Err(mkErr(TYPE_VM_FORBIDDEN_CAP, "expected META.typeFns stripped for untrusted plugin"));
		}
		return Ok(true);
	}
}

package beep;

import haxe.io.Bytes;
import std.Result;
import beep.BbcReader;
import beep.BbcWriter;

enum VmValue {
	VUnit;
	VBool(v:Bool);
	VI32(v:Int);
	VF64(v:Float);
	VString(v:String);
	VRecord(keys:Array<String>, vals:Array<VmValue>);
	VArray(items:Array<VmValue>);
	VFn(fnIdx:Int);
	VResultOk(v:VmValue);
	VResultErr(v:VmValue);
	VArenaHandle(index:Int, gen:Int);
}

enum VmErrorCode {
	VM_FUEL_EXHAUSTED;
	VM_STACK_OVERFLOW;
	VM_MEMORY_LIMIT;
	VM_DIV_BY_ZERO;
	VM_STALE_ARENA_HANDLE;
	VM_PANIC;
	VM_INVALID_OPCODE;
	VM_TYPE_ERROR;
	VM_INDEX_OOB;
	VM_FIELD_NOT_FOUND;
	VM_LOAD_ERROR;
	VM_UNTRUSTED_CAP;
}

typedef VmError = {
	code:VmErrorCode,
	message:String,
	fnIdx:Int,
	pc:Int
}

typedef VmConfig = {
	maxFuel:Int,
	maxCallDepth:Int,
	maxMemoryBytes:Int,
	untrustedPlugin:Bool
}

private typedef VmFrame = {
	fnIdx:Int,
	pc:Int,
	locals:Array<VmValue>
}

private typedef ArenaSlot = {
	gen:Int,
	alive:Bool,
	value:VmValue
}

private typedef RecordPair = {
	keys:Array<String>,
	vals:Array<VmValue>
}

/**
 * Pure Boring stack-machine bytecode VM for Beep 1.0 (.bbc).
 * Zero std.StringBuf, zero Int/String switch, zero default:, zero loop closures,
 * zero throw/try/catch/unwrap/expect, zero sys.* / Sys.*.
 */
class Vm {
	static function noop():Void {}

	static function errOf<T>(r:Result<T, VmError>):Null<VmError> {
		return switch (r) {
			case Ok(_): null;
			case Err(e): e;
		};
	}

	static function okOf<T>(r:Result<T, VmError>, fallback:T):T {
		return switch (r) {
			case Ok(v): v;
			case Err(_): fallback;
		};
	}

	static function asBoolVal(v:VmValue):Null<Bool> {
		return switch (v) {
			case VBool(b): b;
			case VUnit | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
		};
	}

	static function asI32Val(v:VmValue):Null<Int> {
		return switch (v) {
			case VI32(n): n;
			case VUnit | VBool(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
		};
	}

	static function asF64Val(v:VmValue):Null<Float> {
		return switch (v) {
			case VF64(f): f;
			case VUnit | VBool(_) | VI32(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
		};
	}

	static function asFnIdx(v:VmValue):Int {
		return switch (v) {
			case VFn(idx): idx;
			case VUnit | VBool(_) | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): -1;
		};
	}

	static function asRecordPair(v:VmValue):Null<RecordPair> {
		var out:Null<RecordPair> = null;
		switch (v) {
			case VRecord(ks, vs):
				var p:RecordPair = {keys: ks, vals: vs};
				out = p;
			case VUnit | VBool(_) | VI32(_) | VF64(_) | VString(_) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _):
				out = null;
		}
		return out;
	}

	static function asArrayItems(v:VmValue):Null<Array<VmValue>> {
		return switch (v) {
			case VArray(items): items;
			case VUnit | VBool(_) | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
		};
	}

	var arenaSlots:Array<ArenaSlot>;

	public function new() {
		arenaSlots = [];
	}

	public static function defaultConfig():VmConfig {
		return {
			maxFuel: 100000,
			maxCallDepth: 1024,
			maxMemoryBytes: 67108864,
			untrustedPlugin: false
		};
	}

	public static function errorCodeName(c:VmErrorCode):String {
		return switch (c) {
			case VM_FUEL_EXHAUSTED: "VM_FUEL_EXHAUSTED";
			case VM_STACK_OVERFLOW: "VM_STACK_OVERFLOW";
			case VM_MEMORY_LIMIT: "VM_MEMORY_LIMIT";
			case VM_DIV_BY_ZERO: "VM_DIV_BY_ZERO";
			case VM_STALE_ARENA_HANDLE: "VM_STALE_ARENA_HANDLE";
			case VM_PANIC: "VM_PANIC";
			case VM_INVALID_OPCODE: "VM_INVALID_OPCODE";
			case VM_TYPE_ERROR: "VM_TYPE_ERROR";
			case VM_INDEX_OOB: "VM_INDEX_OOB";
			case VM_FIELD_NOT_FOUND: "VM_FIELD_NOT_FOUND";
			case VM_LOAD_ERROR: "VM_LOAD_ERROR";
			case VM_UNTRUSTED_CAP: "VM_UNTRUSTED_CAP";
		};
	}

	public static function valueToString(v:VmValue):String {
		return switch (v) {
			case VUnit: "()";
			case VBool(b): b ? "true" : "false";
			case VI32(n): "" + n;
			case VF64(f): "" + f;
			case VString(s): s;
			case VRecord(keys, _): "<record:" + keys.length + ">";
			case VArray(items): "<array:" + items.length + ">";
			case VFn(idx): "<fn:" + idx + ">";
			case VResultOk(inner): "Ok(" + valueToString(inner) + ")";
			case VResultErr(inner): "Err(" + valueToString(inner) + ")";
			case VArenaHandle(idx, gen): "<arena:" + idx + "@" + gen + ">";
		};
	}

	static function mkErr(code:VmErrorCode, message:String, fnIdx:Int, pc:Int):Result<VmValue, VmError> {
		return Err({
			code: code,
			message: message,
			fnIdx: fnIdx,
			pc: pc
		});
	}

	static function readU32LE(bytes:Bytes, pos:Int):Int {
		return bytes.get(pos)
			| (bytes.get(pos + 1) << 8)
			| (bytes.get(pos + 2) << 16)
			| (bytes.get(pos + 3) << 24);
	}

	static function ensureLocal(locals:Array<VmValue>, slot:Int):Void {
		while (locals.length <= slot) {
			locals.push(VUnit);
		}
	}

	static function isUnit(v:VmValue):Bool {
		return switch (v) {
			case VUnit: true;
			case VBool(_) | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
		};
	}

	static function eqBool(av:Bool, b:VmValue):Bool {
		return switch (b) {
			case VBool(bv): av == bv;
			case VUnit | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
		};
	}

	static function eqI32(av:Int, b:VmValue):Bool {
		return switch (b) {
			case VI32(bv): av == bv;
			case VF64(bf): av == bf;
			case VUnit | VBool(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
		};
	}

	static function eqF64(av:Float, b:VmValue):Bool {
		return switch (b) {
			case VF64(bv): av == bv;
			case VI32(bi): av == bi;
			case VUnit | VBool(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
		};
	}

	static function eqString(av:String, b:VmValue):Bool {
		return switch (b) {
			case VString(bv): av == bv;
			case VUnit | VBool(_) | VI32(_) | VF64(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
		};
	}

	static function eqFn(av:Int, b:VmValue):Bool {
		return switch (b) {
			case VFn(bv): av == bv;
			case VUnit | VBool(_) | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
		};
	}

	static function eqArena(ai:Int, ag:Int, b:VmValue):Bool {
		return switch (b) {
			case VArenaHandle(bi, bg): ai == bi && ag == bg;
			case VUnit | VBool(_) | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_): false;
		};
	}

	static function valuesEqual(a:VmValue, b:VmValue):Bool {
		return switch (a) {
			case VUnit: isUnit(b);
			case VBool(av): eqBool(av, b);
			case VI32(av): eqI32(av, b);
			case VF64(av): eqF64(av, b);
			case VString(av): eqString(av, b);
			case VFn(av): eqFn(av, b);
			case VArenaHandle(ai, ag): eqArena(ai, ag, b);
			case VRecord(_, _) | VArray(_) | VResultOk(_) | VResultErr(_): false;
		};
	}

	static function evalCmp(kind:Int, a:VmValue, b:VmValue, fnIdx:Int, pc:Int):Result<VmValue, VmError> {
		if (kind == BbcWriter.CMP_EQ) {
			return Ok(VBool(valuesEqual(a, b)));
		} else if (kind == BbcWriter.CMP_NE) {
			return Ok(VBool(!valuesEqual(a, b)));
		}

		var aNum:Null<Float> = null;
		var bNum:Null<Float> = null;
		switch (a) {
			case VI32(av): aNum = av;
				noop();
			case VF64(av): aNum = av;
				noop();
			case VUnit | VBool(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): noop();
		}
		switch (b) {
			case VI32(bv): bNum = bv;
				noop();
			case VF64(bv): bNum = bv;
				noop();
			case VUnit | VBool(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): noop();
		}
		if (aNum == null || bNum == null) {
			return mkErr(VM_TYPE_ERROR, "ordered comparison requires numeric operands", fnIdx, pc);
		}
		var af:Float = aNum;
		var bf:Float = bNum;
		if (kind == BbcWriter.CMP_LT) {
			return Ok(VBool(af < bf));
		} else if (kind == BbcWriter.CMP_LE) {
			return Ok(VBool(af <= bf));
		} else if (kind == BbcWriter.CMP_GT) {
			return Ok(VBool(af > bf));
		} else if (kind == BbcWriter.CMP_GE) {
			return Ok(VBool(af >= bf));
		}
		return mkErr(VM_INVALID_OPCODE, "unknown OP_CMP kind " + kind, fnIdx, pc);
	}

	/**
	 * L3 Generational Arena allocation.
	 */
	public function arenaAlloc(val:VmValue):VmValue {
		var idx = arenaSlots.length;
		var gen = 1;
		arenaSlots.push({
			gen: gen,
			alive: true,
			value: val
		});
		return VArenaHandle(idx, gen);
	}

	/**
	 * L3 Generational Arena read with generation check.
	 */
	public function arenaGet(handle:VmValue):Result<VmValue, VmError> {
		var hIdx = -1;
		var hGen = -1;
		switch (handle) {
			case VArenaHandle(i, g):
				hIdx = i;
				hGen = g;
				noop();
			case VUnit | VBool(_) | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_):
			noop();
		}
		if (hIdx < 0) {
			return mkErr(VM_TYPE_ERROR, "expected VArenaHandle", -1, 0);
		}
		if (hIdx >= arenaSlots.length) {
			return mkErr(VM_STALE_ARENA_HANDLE, "arena handle index out of bounds", -1, 0);
		}
		var slot = arenaSlots[hIdx];
		if (!slot.alive || slot.gen != hGen) {
			return mkErr(VM_STALE_ARENA_HANDLE, "stale arena handle " + hIdx + "@" + hGen, -1, 0);
		}
		return Ok(slot.value);
	}

	/**
	 * L3 Generational Arena free: increments generation so all prior handles become stale.
	 */
	public function arenaFree(handle:VmValue):Result<Bool, VmError> {
		var hIdx = -1;
		var hGen = -1;
		switch (handle) {
			case VArenaHandle(i, g):
				hIdx = i;
				hGen = g;
				noop();
			case VUnit | VBool(_) | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_):
			noop();
		}
		if (hIdx < 0) {
			return Err({code: VM_TYPE_ERROR, message: "expected VArenaHandle", fnIdx: -1, pc: 0});
		}
		if (hIdx >= arenaSlots.length) {
			return Err({code: VM_STALE_ARENA_HANDLE, message: "arena handle index out of bounds", fnIdx: -1, pc: 0});
		}
		var slot = arenaSlots[hIdx];
		if (!slot.alive || slot.gen != hGen) {
			return Err({code: VM_STALE_ARENA_HANDLE, message: "double-free or stale arena handle " + hIdx + "@" + hGen, fnIdx: -1, pc: 0});
		}
		slot.alive = false;
		slot.gen = slot.gen + 1;
		slot.value = VUnit;
		return Ok(true);
	}

	public static function runFunction(
		bbcBytes:Bytes,
		fnName:String,
		args:Array<VmValue>,
		cfg:Null<VmConfig>
	):Result<VmValue, VmError> {
		var effCfg = cfg == null ? defaultConfig() : cfg;
		var decRes = BbcReader.decode(bbcBytes);
		var mod:Null<BbcDecodedModule> = null;
		var decErr:Null<BbcError> = null;
		switch (decRes) {
			case Ok(m):
				mod = m;
				noop();
			case Err(err):
				decErr = err;
				noop();
		}
		if (decErr != null) {
			return mkErr(VM_LOAD_ERROR, decErr.code + ": " + decErr.message, -1, decErr.offset);
		}
		if (mod == null) {
			return mkErr(VM_LOAD_ERROR, "failed to decode .bbc module", -1, 0);
		}
		var dm:BbcDecodedModule = mod;

		// Enforce untrusted plugin capability policy
		if (effCfg.untrustedPlugin) {
			var di = 0;
			while (di < dm.metaDecls.length) {
				if ((dm.metaDecls[di].capFlags & BbcWriter.CAP_PURE_HOST) != 0) {
					return mkErr(VM_UNTRUSTED_CAP, "untrusted plugin carries CAP_PURE_HOST", -1, 0);
				}
				di = di + 1;
			}
		}

		// Find entry function by name
		var entryFnIdx = -1;
		var fi = 0;
		while (fi < dm.functions.length) {
			if (dm.functions[fi].name == fnName) {
				entryFnIdx = fi;
			}
			fi = fi + 1;
		}
		if (entryFnIdx < 0) {
			return mkErr(VM_LOAD_ERROR, "function not found: " + fnName, -1, 0);
		}

		var entryFn = dm.functions[entryFnIdx];
		var initLocals:Array<VmValue> = [];
		var li = 0;
		while (li < entryFn.localCount) {
			initLocals.push(VUnit);
			li = li + 1;
		}
		var ai = 0;
		while (ai < args.length) {
			ensureLocal(initLocals, ai);
			initLocals[ai] = args[ai];
			ai = ai + 1;
		}

		var fuel = effCfg.maxFuel;
		var memUsed = 0;
		var stack:Array<VmValue> = [];
		var frames:Array<VmFrame> = [];

		var curFnIdx = entryFnIdx;
		var curFn = entryFn;
		var code = curFn.code;
		var pc = 0;
		var locals = initLocals;

		var flowDepth = 0;

		while (true) {
			if (pc < 0 || pc >= code.length) {
				var retVal = stack.length > 0 ? stack.pop() : VUnit;
				if (frames.length == 0) {
					return Ok(retVal);
				}
				var callerFrame = frames.pop();
				curFnIdx = callerFrame.fnIdx;
				curFn = dm.functions[curFnIdx];
				code = curFn.code;
				pc = callerFrame.pc;
				locals = callerFrame.locals;
				stack.push(retVal);
				continue;
			}

			var opPc = pc;
			var op = code.get(pc);
			pc = pc + 1;

			if (op == BbcWriter.OP_NOP) {
				// no-op
			} else if (op == BbcWriter.OP_CONST_UNIT) {
				stack.push(VUnit);
			} else if (op == BbcWriter.OP_CONST_BOOL) {
				if (pc >= code.length) return mkErr(VM_INVALID_OPCODE, "OP_CONST_BOOL truncated", curFnIdx, opPc);
				var bv = code.get(pc) != 0;
				pc = pc + 1;
				stack.push(VBool(bv));
			} else if (op == BbcWriter.OP_CONST_I32 || op == BbcWriter.OP_CONST_I64 || op == BbcWriter.OP_CONST_U64) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_CONST_INT truncated", curFnIdx, opPc);
				var iv = readU32LE(code, pc);
				pc = pc + 4;
				stack.push(VI32(iv));
			} else if (op == BbcWriter.OP_CONST_F64 || op == BbcWriter.OP_CONST_F32) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_CONST_FLOAT truncated", curFnIdx, opPc);
				var cIdx = readU32LE(code, pc);
				pc = pc + 4;
				if (cIdx < 0 || cIdx >= dm.bodyConsts.length) return mkErr(VM_INDEX_OOB, "float const index OOB", curFnIdx, opPc);
				var rawFBytes = dm.bodyConsts[cIdx].data;
				var rawF = rawFBytes.getString(0, rawFBytes.length);
				var parsedF = Std.parseFloat(rawF);
				stack.push(VF64(parsedF));
			} else if (op == BbcWriter.OP_CONST_STRING || op == BbcWriter.OP_CONST_DECIMAL128 || op == BbcWriter.OP_CONST_BYTES) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_CONST_STRING truncated", curFnIdx, opPc);
				var sIdx = readU32LE(code, pc);
				pc = pc + 4;
				if (sIdx < 0 || sIdx >= dm.bodyConsts.length) return mkErr(VM_INDEX_OOB, "string const index OOB", curFnIdx, opPc);
				var svBytes = dm.bodyConsts[sIdx].data;
				var sv = svBytes.getString(0, svBytes.length);
				memUsed = memUsed + sv.length;
				if (memUsed > effCfg.maxMemoryBytes) return mkErr(VM_MEMORY_LIMIT, "memory limit exceeded", curFnIdx, opPc);
				stack.push(VString(sv));
			} else if (op == BbcWriter.OP_CONST_FN) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_CONST_FN truncated", curFnIdx, opPc);
				var targetFnIdx = readU32LE(code, pc);
				pc = pc + 4;
				if (targetFnIdx < 0 || targetFnIdx >= dm.functions.length) return mkErr(VM_INDEX_OOB, "fn index OOB", curFnIdx, opPc);
				stack.push(VFn(targetFnIdx));
			} else if (op == BbcWriter.OP_LOCAL_GET) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_LOCAL_GET truncated", curFnIdx, opPc);
				var slot = readU32LE(code, pc);
				pc = pc + 4;
				ensureLocal(locals, slot);
				stack.push(locals[slot]);
			} else if (op == BbcWriter.OP_LOCAL_SET || op == BbcWriter.OP_LOCAL_LET) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_LOCAL_SET/LET truncated", curFnIdx, opPc);
				var slot = readU32LE(code, pc);
				pc = pc + 4;
				if (stack.length == 0) return mkErr(VM_TYPE_ERROR, "stack underflow on local set/let", curFnIdx, opPc);
				var val = stack.pop();
				ensureLocal(locals, slot);
				locals[slot] = val;
			} else if (op == BbcWriter.OP_DROP_LOCAL) {
				if (stack.length > 0) stack.pop();
			} else if (op == BbcWriter.OP_MOVE_LOCAL) {
				if (stack.length == 0) return mkErr(VM_TYPE_ERROR, "stack underflow on move", curFnIdx, opPc);
			} else if (op == BbcWriter.OP_ADD || op == BbcWriter.OP_SUB || op == BbcWriter.OP_MUL || op == BbcWriter.OP_DIV || op == BbcWriter.OP_REM) {
				if (stack.length < 2) return mkErr(VM_TYPE_ERROR, "stack underflow on arithmetic op", curFnIdx, opPc);
				var rhs = stack.pop();
				var lhs = stack.pop();
				if (lhs == null || rhs == null) {
					return mkErr(VM_TYPE_ERROR, "stack underflow on arithmetic op", curFnIdx, opPc);
				}
				var lhsVal:VmValue = lhs;
				var rhsVal:VmValue = rhs;
				var isIntPair = false;
				var li32 = 0;
				var ri32 = 0;
				var lf64 = 0.0;
				var rf64 = 0.0;
				var lhsOk = false;
				var rhsOk = false;
				switch (lhsVal) {
					case VI32(v): li32 = v; lf64 = v; lhsOk = true; isIntPair = true;
						noop();
					case VF64(v): lf64 = v; lhsOk = true;
						noop();
					case VUnit | VBool(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): noop();
				}
				switch (rhsVal) {
					case VI32(v): ri32 = v; rf64 = v; rhsOk = true;
						noop();
					case VF64(v): rf64 = v; rhsOk = true; isIntPair = false;
						noop();
					case VUnit | VBool(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): noop();
				}
				if (!lhsOk || !rhsOk) {
					return mkErr(VM_TYPE_ERROR, "arithmetic requires numeric operands", curFnIdx, opPc);
				}
				if (op == BbcWriter.OP_ADD) {
					stack.push(isIntPair ? VI32(li32 + ri32) : VF64(lf64 + rf64));
				} else if (op == BbcWriter.OP_SUB) {
					stack.push(isIntPair ? VI32(li32 - ri32) : VF64(lf64 - rf64));
				} else if (op == BbcWriter.OP_MUL) {
					stack.push(isIntPair ? VI32(li32 * ri32) : VF64(lf64 * rf64));
				} else if (op == BbcWriter.OP_DIV) {
					if (isIntPair) {
						if (ri32 == 0) return mkErr(VM_DIV_BY_ZERO, "integer division by zero", curFnIdx, opPc);
						stack.push(VI32(Std.int(li32 / ri32)));
					} else {
						if (rf64 == 0.0) return mkErr(VM_DIV_BY_ZERO, "float division by zero", curFnIdx, opPc);
						stack.push(VF64(lf64 / rf64));
					}
				} else {
					if (isIntPair) {
						if (ri32 == 0) return mkErr(VM_DIV_BY_ZERO, "integer remainder by zero", curFnIdx, opPc);
						stack.push(VI32(li32 % ri32));
					} else {
						if (rf64 == 0.0) return mkErr(VM_DIV_BY_ZERO, "float remainder by zero", curFnIdx, opPc);
						stack.push(VF64(lf64 % rf64));
					}
				}
			} else if (op == BbcWriter.OP_NEG) {
				if (stack.length < 1) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_NEG", curFnIdx, opPc);
				var uv = stack.pop();
				var negI = asI32Val(uv);
				var negF = asF64Val(uv);
				if (negI != null) {
					stack.push(VI32(-negI));
				} else if (negF != null) {
					stack.push(VF64(-negF));
				} else {
					return mkErr(VM_TYPE_ERROR, "OP_NEG requires numeric operand", curFnIdx, opPc);
				}
			} else if (op == BbcWriter.OP_LOGIC_NOT) {
				if (stack.length < 1) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_LOGIC_NOT", curFnIdx, opPc);
				var nv = stack.pop();
				var nb = asBoolVal(nv);
				if (nb == null) {
					return mkErr(VM_TYPE_ERROR, "OP_LOGIC_NOT requires Bool", curFnIdx, opPc);
				}
				stack.push(VBool(!nb));
			} else if (op == BbcWriter.OP_CMP) {
				if (pc >= code.length) return mkErr(VM_INVALID_OPCODE, "OP_CMP missing kind byte", curFnIdx, opPc);
				var cmpKind = code.get(pc);
				pc = pc + 1;
				if (stack.length < 2) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_CMP", curFnIdx, opPc);
				var crhs = stack.pop();
				var clhs = stack.pop();
				var cmpRes = evalCmp(cmpKind, clhs, crhs, curFnIdx, opPc);
				var cmpErr = errOf(cmpRes);
				if (cmpErr != null) return Err(cmpErr);
				stack.push(okOf(cmpRes, VUnit));
			} else if (op == BbcWriter.OP_JUMP) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_JUMP truncated", curFnIdx, opPc);
				var target = readU32LE(code, pc);
				pc = pc + 4;
				if (target < 0 || target > code.length) return mkErr(VM_INDEX_OOB, "OP_JUMP target OOB", curFnIdx, opPc);
				if (target <= opPc) {
					fuel = fuel - 1;
					if (fuel <= 0) return mkErr(VM_FUEL_EXHAUSTED, "fuel exhausted on backward jump", curFnIdx, opPc);
				}
				pc = target;
			} else if (op == BbcWriter.OP_BRANCH_TRUE || op == BbcWriter.OP_BRANCH_FALSE) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_BRANCH truncated", curFnIdx, opPc);
				var target = readU32LE(code, pc);
				pc = pc + 4;
				if (stack.length < 1) return mkErr(VM_TYPE_ERROR, "stack underflow on branch", curFnIdx, opPc);
				var condVal = stack.pop();
				var condB = asBoolVal(condVal);
				if (condB == null) {
					return mkErr(VM_TYPE_ERROR, "branch condition must be Bool", curFnIdx, opPc);
				}
				var condBool:Bool = condB;
				var shouldJump = (op == BbcWriter.OP_BRANCH_TRUE) ? condBool : !condBool;
				if (shouldJump) {
					if (target < 0 || target > code.length) return mkErr(VM_INDEX_OOB, "branch target OOB", curFnIdx, opPc);
					if (target <= opPc) {
						fuel = fuel - 1;
						if (fuel <= 0) return mkErr(VM_FUEL_EXHAUSTED, "fuel exhausted on branch", curFnIdx, opPc);
					}
					pc = target;
				}
			} else if (op == BbcWriter.OP_CALL) {
				if (pc + 8 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_CALL truncated", curFnIdx, opPc);
				var argCount = readU32LE(code, pc);
				// typeArgCount skipped (erased at runtime)
				pc = pc + 8;
				if (stack.length < argCount + 1) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_CALL", curFnIdx, opPc);
				var callee = stack.pop();
				var targetIdx = asFnIdx(callee);
				if (targetIdx < 0) {
					return mkErr(VM_TYPE_ERROR, "callee is not a function", curFnIdx, opPc);
				}
				if (targetIdx < 0 || targetIdx >= dm.functions.length) return mkErr(VM_INDEX_OOB, "call target fnIdx OOB", curFnIdx, opPc);
				fuel = fuel - 1;
				if (fuel <= 0) return mkErr(VM_FUEL_EXHAUSTED, "fuel exhausted on call", curFnIdx, opPc);
				if (frames.length + 1 >= effCfg.maxCallDepth) return mkErr(VM_STACK_OVERFLOW, "maxCallDepth exceeded", curFnIdx, opPc);

				var callArgs:Array<VmValue> = [];
				var ci = 0;
				while (ci < argCount) {
					callArgs.push(VUnit);
					ci = ci + 1;
				}
				ci = argCount - 1;
				while (ci >= 0) {
					callArgs[ci] = stack.pop();
					ci = ci - 1;
				}

				frames.push({
					fnIdx: curFnIdx,
					pc: pc,
					locals: locals
				});

				var targetFn = dm.functions[targetIdx];
				var newLocals:Array<VmValue> = [];
				var nl = 0;
				while (nl < targetFn.localCount) {
					newLocals.push(VUnit);
					nl = nl + 1;
				}
				var cai = 0;
				while (cai < callArgs.length) {
					ensureLocal(newLocals, cai);
					newLocals[cai] = callArgs[cai];
					cai = cai + 1;
				}

				curFnIdx = targetIdx;
				curFn = targetFn;
				code = curFn.code;
				pc = 0;
				locals = newLocals;
			} else if (op == BbcWriter.OP_RETURN) {
				var retVal = stack.length > 0 ? stack.pop() : VUnit;
				if (frames.length == 0) {
					return Ok(retVal);
				}
				var callerFrame = frames.pop();
				curFnIdx = callerFrame.fnIdx;
				curFn = dm.functions[curFnIdx];
				code = curFn.code;
				pc = callerFrame.pc;
				locals = callerFrame.locals;
				stack.push(retVal);
			} else if (op == BbcWriter.OP_MAKE_RECORD) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_MAKE_RECORD truncated", curFnIdx, opPc);
				var fCount = readU32LE(code, pc);
				pc = pc + 4;
				if (pc + fCount * 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_MAKE_RECORD field pool indices truncated", curFnIdx, opPc);
				if (stack.length < fCount) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_MAKE_RECORD", curFnIdx, opPc);
				var keys:Array<String> = [];
				var fi = 0;
				while (fi < fCount) {
					var kpIdx = readU32LE(code, pc);
					pc = pc + 4;
					if (kpIdx < 0 || kpIdx >= dm.poolStrings.length) return mkErr(VM_INDEX_OOB, "record field pool index OOB", curFnIdx, opPc);
					keys.push(dm.poolStrings[kpIdx]);
					fi = fi + 1;
				}
				var vals:Array<VmValue> = [];
				fi = 0;
				while (fi < fCount) {
					vals.push(VUnit);
					fi = fi + 1;
				}
				fi = fCount - 1;
				while (fi >= 0) {
					vals[fi] = stack.pop();
					fi = fi - 1;
				}
				memUsed = memUsed + fCount * 16;
				if (memUsed > effCfg.maxMemoryBytes) return mkErr(VM_MEMORY_LIMIT, "memory limit exceeded", curFnIdx, opPc);
				stack.push(VRecord(keys, vals));
			} else if (op == BbcWriter.OP_FIELD_GET) {
				if (pc + 8 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_FIELD_GET truncated", curFnIdx, opPc);
				var fPoolIdx = readU32LE(code, pc);
				// fConstIdx skipped
				pc = pc + 8;
				if (fPoolIdx < 0 || fPoolIdx >= dm.poolStrings.length) return mkErr(VM_INDEX_OOB, "field pool index OOB", curFnIdx, opPc);
				var fieldName = dm.poolStrings[fPoolIdx];
				if (stack.length < 1) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_FIELD_GET", curFnIdx, opPc);
				var recVal = stack.pop();
				var rec = asRecordPair(recVal);
				if (rec == null) {
					return mkErr(VM_TYPE_ERROR, "OP_FIELD_GET target is not a record", curFnIdx, opPc);
				}
				var found = false;
				var ki = 0;
				while (ki < rec.keys.length) {
					if (rec.keys[ki] == fieldName) {
						stack.push(rec.vals[ki]);
						found = true;
						break;
					}
					ki = ki + 1;
				}
				if (!found) {
					return mkErr(VM_FIELD_NOT_FOUND, "field not found: " + fieldName, curFnIdx, opPc);
				}
			} else if (op == BbcWriter.OP_FIELD_SET) {
				if (pc + 8 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_FIELD_SET truncated", curFnIdx, opPc);
				var fPoolIdx = readU32LE(code, pc);
				pc = pc + 8;
				if (fPoolIdx < 0 || fPoolIdx >= dm.poolStrings.length) return mkErr(VM_INDEX_OOB, "field pool index OOB", curFnIdx, opPc);
				var fieldName = dm.poolStrings[fPoolIdx];
				if (stack.length < 2) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_FIELD_SET", curFnIdx, opPc);
				var recVal = stack.pop();
				var newVal = stack.pop();
				var rec = asRecordPair(recVal);
				if (rec == null) {
					return mkErr(VM_TYPE_ERROR, "OP_FIELD_SET target is not a record", curFnIdx, opPc);
				}
				var updated = false;
				var ki = 0;
				while (ki < rec.keys.length) {
					if (rec.keys[ki] == fieldName) {
						rec.vals[ki] = newVal;
						updated = true;
						break;
					}
					ki = ki + 1;
				}
				if (!updated) {
					return mkErr(VM_FIELD_NOT_FOUND, "field not found for set: " + fieldName, curFnIdx, opPc);
				}
			} else if (op == BbcWriter.OP_MAKE_ARRAY) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_MAKE_ARRAY truncated", curFnIdx, opPc);
				var count = readU32LE(code, pc);
				pc = pc + 4;
				if (stack.length < count) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_MAKE_ARRAY", curFnIdx, opPc);
				var items:Array<VmValue> = [];
				var ii = 0;
				while (ii < count) {
					items.push(VUnit);
					ii = ii + 1;
				}
				ii = count - 1;
				while (ii >= 0) {
					items[ii] = stack.pop();
					ii = ii - 1;
				}
				memUsed = memUsed + count * 16;
				if (memUsed > effCfg.maxMemoryBytes) return mkErr(VM_MEMORY_LIMIT, "memory limit exceeded", curFnIdx, opPc);
				stack.push(VArray(items));
			} else if (op == BbcWriter.OP_INDEX_GET) {
				if (stack.length < 2) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_INDEX_GET", curFnIdx, opPc);
				var idxVal = stack.pop();
				var arrVal = stack.pop();
				var idx = asI32Val(idxVal);
				if (idx == null) {
					return mkErr(VM_TYPE_ERROR, "array index must be Int", curFnIdx, opPc);
				}
				var items = asArrayItems(arrVal);
				if (items == null) {
					return mkErr(VM_TYPE_ERROR, "OP_INDEX_GET target is not an array", curFnIdx, opPc);
				}
				if (idx < 0 || idx >= items.length) return mkErr(VM_INDEX_OOB, "array index OOB: " + idx, curFnIdx, opPc);
				stack.push(items[idx]);
			} else if (op == BbcWriter.OP_INDEX_SET) {
				if (stack.length < 3) return mkErr(VM_TYPE_ERROR, "stack underflow on OP_INDEX_SET", curFnIdx, opPc);
				var idxVal = stack.pop();
				var arrVal = stack.pop();
				var newVal = stack.pop();
				var idx = asI32Val(idxVal);
				if (idx == null) {
					return mkErr(VM_TYPE_ERROR, "array index must be Int", curFnIdx, opPc);
				}
				var items = asArrayItems(arrVal);
				if (items == null) {
					return mkErr(VM_TYPE_ERROR, "OP_INDEX_SET target is not an array", curFnIdx, opPc);
				}
				if (idx < 0 || idx >= items.length) return mkErr(VM_INDEX_OOB, "array index OOB: " + idx, curFnIdx, opPc);
				items[idx] = newVal;
			} else if (op == BbcWriter.OP_PANIC) {
				var msg = stack.length > 0 ? valueToString(stack.pop()) : "panic";
				return mkErr(VM_PANIC, msg, curFnIdx, opPc);
			} else if (op == BbcWriter.OP_FLOW_BEGIN) {
				if (pc + 8 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_FLOW_BEGIN truncated", curFnIdx, opPc);
				pc = pc + 8;
				flowDepth = flowDepth + 1;
			} else if (op == BbcWriter.OP_FLOW_END) {
				if (flowDepth > 0) flowDepth = flowDepth - 1;
			} else if (op == BbcWriter.OP_FLOW_SPAWN) {
				// Cooperative stub: target remains on stack as handle
			} else if (op == BbcWriter.OP_FLOW_CANCEL) {
				if (pc + 4 > code.length) return mkErr(VM_INVALID_OPCODE, "OP_FLOW_CANCEL truncated", curFnIdx, opPc);
				pc = pc + 4;
			} else if (op == BbcWriter.OP_FLOW_JOIN) {
				// Cooperative stub: handle resolves to itself on stack
			} else {
				return mkErr(VM_INVALID_OPCODE, "invalid/unsupported opcode 0x" + StringTools.hex(op, 2), curFnIdx, opPc);
			}
		}

		return Ok(VUnit);
	}
}

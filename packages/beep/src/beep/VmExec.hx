package beep;

import haxe.io.FPHelper;
import std.Result;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmMemoryLimitError;
import beep.VmSandbox.SandboxError;
import beep.VmSandbox.VmSandboxMeter;

enum VmExecErrorCode {
	VM_EXEC_INVALID_OPCODE;
	VM_EXEC_INVALID_BOOL;
	VM_EXEC_FUEL_EXHAUSTED;
	VM_EXEC_STACK_OVERFLOW;
	VM_EXEC_STACK_UNDERFLOW;
	VM_EXEC_MEMORY_ERROR;
	VM_EXEC_FN_NOT_FOUND;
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
 * parallel-array frame slots (tags, lo, hi, f64) with zero per-instruction
 * closure allocation and strict vmFuel metering.
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmExec {
	public static function errorCodeName(code:VmExecErrorCode):String {
		return switch (code) {
			case VM_EXEC_INVALID_OPCODE: "VM_EXEC_INVALID_OPCODE";
			case VM_EXEC_INVALID_BOOL: "VM_EXEC_INVALID_BOOL";
			case VM_EXEC_FUEL_EXHAUSTED: "VM_EXEC_FUEL_EXHAUSTED";
			case VM_EXEC_STACK_OVERFLOW: "VM_EXEC_STACK_OVERFLOW";
			case VM_EXEC_STACK_UNDERFLOW: "VM_EXEC_STACK_UNDERFLOW";
			case VM_EXEC_MEMORY_ERROR: "VM_EXEC_MEMORY_ERROR";
			case VM_EXEC_FN_NOT_FOUND: "VM_EXEC_FN_NOT_FOUND";
		};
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
		return makeErr(VM_EXEC_FUEL_EXHAUSTED, err.message, fnIdx, pc, opcode);
	}

	public static function execFunction(
		fn:FlatFunction,
		slots:VmL1Slots,
		meter:VmSandboxMeter
	):Result<VmExecStats, VmExecError> {
		var ops = fn.ops;
		var arg0 = fn.arg0;
		var arg1 = fn.arg1;
		var fuelCost = fn.fuelCost;
		var count = ops.length;
		var pc = 0;
		var executed = 0;

		while (pc < count) {
			var op = ops[pc];
			var a0 = arg0[pc];
			var a1 = arg1[pc];
			var cost = fuelCost[pc];

			var fuelRes = meter.chargeFuel(cost);
			switch (fuelRes) {
				case Err(se):
					return Err(mapFuelErr(se, fn.fnIdx, pc, op));
				case Ok(_):
			}

			if (op == BbcWriter.OP_CONST_UNIT) {
				switch (slots.pushUnit()) {
					case Err(me): return Err(mapMemoryErr(me, fn.fnIdx, pc, op));
					case Ok(_):
				}
			} else if (op == BbcWriter.OP_CONST_BOOL) {
				if (a0 != 0 && a0 != 1) {
					return Err(makeErr(
						VM_EXEC_INVALID_BOOL,
						"const_bool operand must be 0 or 1, got " + a0,
						fn.fnIdx,
						pc,
						op
					));
				}
				switch (slots.pushBool(a0 == 1)) {
					case Err(me): return Err(mapMemoryErr(me, fn.fnIdx, pc, op));
					case Ok(_):
				}
			} else if (op == BbcWriter.OP_CONST_I32) {
				switch (slots.pushI32(a0)) {
					case Err(me): return Err(mapMemoryErr(me, fn.fnIdx, pc, op));
					case Ok(_):
				}
			} else if (op == BbcWriter.OP_CONST_I64) {
				switch (slots.pushI64(a0, a1)) {
					case Err(me): return Err(mapMemoryErr(me, fn.fnIdx, pc, op));
					case Ok(_):
				}
			} else if (op == BbcWriter.OP_CONST_F32) {
				var f32Val = FPHelper.i32ToFloat(a0);
				switch (slots.pushF32(f32Val)) {
					case Err(me): return Err(mapMemoryErr(me, fn.fnIdx, pc, op));
					case Ok(_):
				}
			} else if (op == BbcWriter.OP_CONST_F64) {
				var f64Val = FPHelper.i64ToDouble(a0, a1);
				switch (slots.pushF64(f64Val)) {
					case Err(me): return Err(mapMemoryErr(me, fn.fnIdx, pc, op));
					case Ok(_):
				}
			} else {
				return Err(makeErr(
					VM_EXEC_INVALID_OPCODE,
					"invalid or unsupported flat opcode 0x" + StringTools.hex(op, 2),
					fn.fnIdx,
					pc,
					op
				));
			}

			executed = executed + 1;
			pc = pc + 1;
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
		meter:VmSandboxMeter
	):Result<VmExecResult, VmExecError> {
		var target:Null<FlatFunction> = null;
		var i = 0;
		while (i < mod.functions.length) {
			if (mod.functions[i].fnIdx == fnIdx) {
				target = mod.functions[i];
				break;
			}
			i = i + 1;
		}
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
		var statsRes = execFunction(target, slots, meter);
		return switch (statsRes) {
			case Err(e): Err(e);
			case Ok(stats): Ok({ slots: slots, stats: stats });
		};
	}
}

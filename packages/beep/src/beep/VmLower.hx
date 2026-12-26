package beep;

import haxe.io.Bytes;
import std.Result;
import beep.BbcReader.BbcDecodedFn;
import beep.BbcReader.BbcDecodedModule;

enum VmLowerErrorCode {
	LOWER_INVALID_LIMIT;
	LOWER_COMPILED_BYTES_EXCEEDED;
	LOWER_INVALID_OPCODE;
	LOWER_UNSUPPORTED_OPCODE;
	LOWER_TRUNCATED_OPCODE;
	LOWER_INVALID_BOOL;
}

typedef VmLowerError = {
	code:VmLowerErrorCode,
	message:String,
	fnIdx:Int,
	byteOffset:Int,
	opcode:Int
}

typedef FlatFunction = {
	name:String,
	fnIdx:Int,
	paramCount:Int,
	localCount:Int,
	inoutMask:Int,
	ops:Array<Int>,
	arg0:Array<Int>,
	arg1:Array<Int>,
	fuelCost:Array<Int>,
	pcMap:Array<Int>,
	compiledBytes:Int
}

typedef FlatModule = {
	moduleName:String,
	functions:Array<FlatFunction>,
	totalCompiledBytes:Int,
	maxCompiledBytes:Int
}

/**
 * Deterministic .bbc -> flat integer VM bytecode lowering pass.
 * Enforces maxCompiledBytes (default 16 MiB), records exact pcMap for jump
 * resolution, and rejects invalid/truncated/unsupported opcodes without stubs.
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmLower {
	public static inline var DEFAULT_MAX_COMPILED_BYTES:Int = 16777216;
	public static inline var BYTES_PER_INSN:Int = 16;

	public static function errorCodeName(code:VmLowerErrorCode):String {
		return switch (code) {
			case LOWER_INVALID_LIMIT: "LOWER_INVALID_LIMIT";
			case LOWER_COMPILED_BYTES_EXCEEDED: "LOWER_COMPILED_BYTES_EXCEEDED";
			case LOWER_INVALID_OPCODE: "LOWER_INVALID_OPCODE";
			case LOWER_UNSUPPORTED_OPCODE: "LOWER_UNSUPPORTED_OPCODE";
			case LOWER_TRUNCATED_OPCODE: "LOWER_TRUNCATED_OPCODE";
			case LOWER_INVALID_BOOL: "LOWER_INVALID_BOOL";
		};
	}

	static function makeErr(
		code:VmLowerErrorCode,
		message:String,
		fnIdx:Int,
		byteOffset:Int,
		opcode:Int
	):VmLowerError {
		return {
			code: code,
			message: message,
			fnIdx: fnIdx,
			byteOffset: byteOffset,
			opcode: opcode
		};
	}

	static function readI32LE(bytes:Bytes, offset:Int):Int {
		var b0 = bytes.get(offset) & 0xFF;
		var b1 = bytes.get(offset + 1) & 0xFF;
		var b2 = bytes.get(offset + 2) & 0xFF;
		var b3 = bytes.get(offset + 3) & 0xFF;
		return (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) | 0;
	}

	/**
	 * Resolves an original .bbc byte offset to its flat instruction index.
	 * Returns -1 when no instruction begins at the given byte offset.
	 */
	public static function resolveJumpTarget(fn:FlatFunction, rawByteOffset:Int):Int {
		var lo = 0;
		var hi = fn.pcMap.length - 1;
		while (lo <= hi) {
			var mid = lo + ((hi - lo) >>> 1);
			var cur = fn.pcMap[mid];
			if (cur == rawByteOffset) {
				return mid;
			} else if (cur < rawByteOffset) {
				lo = mid + 1;
			} else {
				hi = mid - 1;
			}
		}
		return -1;
	}

	public static function lowerCode(
		name:String,
		fnIdx:Int,
		paramCount:Int,
		localCount:Int,
		inoutMask:Int,
		code:Bytes,
		maxCompiledBytes:Int = DEFAULT_MAX_COMPILED_BYTES
	):Result<FlatFunction, VmLowerError> {
		if (maxCompiledBytes <= 0) {
			return Err(makeErr(
				LOWER_INVALID_LIMIT,
				"maxCompiledBytes must be > 0",
				fnIdx,
				0,
				0
			));
		}

		var ops:Array<Int> = [];
		var arg0:Array<Int> = [];
		var arg1:Array<Int> = [];
		var fuelCost:Array<Int> = [];
		var pcMap:Array<Int> = [];
		var compiledBytes = 0;

		var pc = 0;
		var len = code.length;
		while (pc < len) {
			var opPc = pc;
			var op = code.get(pc) & 0xFF;
			if (op < 0x01 || op > 0x2E) {
				return Err(makeErr(
					LOWER_INVALID_OPCODE,
					"non-canonical opcode 0x" + StringTools.hex(op, 2) + " (allowed 0x01..0x2E)",
					fnIdx,
					opPc,
					op
				));
			}
			if (BYTES_PER_INSN > maxCompiledBytes - compiledBytes) {
				return Err(makeErr(
					LOWER_COMPILED_BYTES_EXCEEDED,
					"flat bytecode exceeded maxCompiledBytes " + maxCompiledBytes,
					fnIdx,
					opPc,
					op
				));
			}
			pc = pc + 1;

			if (op == BbcWriter.OP_CONST_UNIT) {
				ops.push(op);
				arg0.push(0);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
			} else if (op == BbcWriter.OP_CONST_BOOL) {
				if (pc + 1 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"const_bool operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var bv = code.get(pc) & 0xFF;
				if (bv > 1) {
					return Err(makeErr(
						LOWER_INVALID_BOOL,
						"const_bool byte must be 0 or 1, got " + bv,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(bv);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 1;
			} else if (op == BbcWriter.OP_CONST_I32 || op == BbcWriter.OP_CONST_F32) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						BbcWriter.opcodeName(op) + " operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var word = readI32LE(code, pc);
				ops.push(op);
				arg0.push(word);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_CONST_I64 || op == BbcWriter.OP_CONST_F64) {
				if (pc + 8 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						BbcWriter.opcodeName(op) + " operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var lo = readI32LE(code, pc);
				var hi = readI32LE(code, pc + 4);
				ops.push(op);
				arg0.push(lo);
				arg1.push(hi);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 8;
			} else {
				return Err(makeErr(
					LOWER_UNSUPPORTED_OPCODE,
					"opcode not supported in flat literal lowering: " + BbcWriter.opcodeName(op),
					fnIdx,
					opPc,
					op
				));
			}
		}

		return Ok({
			name: name,
			fnIdx: fnIdx,
			paramCount: paramCount,
			localCount: localCount,
			inoutMask: inoutMask,
			ops: ops,
			arg0: arg0,
			arg1: arg1,
			fuelCost: fuelCost,
			pcMap: pcMap,
			compiledBytes: compiledBytes
		});
	}

	public static function lowerFunction(
		fn:BbcDecodedFn,
		maxCompiledBytes:Int = DEFAULT_MAX_COMPILED_BYTES
	):Result<FlatFunction, VmLowerError> {
		return lowerCode(
			fn.name,
			fn.fnIdx,
			fn.paramCount,
			fn.localCount,
			fn.inoutMask,
			fn.code,
			maxCompiledBytes
		);
	}

	public static function lowerModule(
		mod:BbcDecodedModule,
		maxCompiledBytes:Int = DEFAULT_MAX_COMPILED_BYTES
	):Result<FlatModule, VmLowerError> {
		if (maxCompiledBytes <= 0) {
			return Err(makeErr(
				LOWER_INVALID_LIMIT,
				"maxCompiledBytes must be > 0",
				0,
				0,
				0
			));
		}

		var outFns:Array<FlatFunction> = [];
		var totalBytes = 0;
		var i = 0;
		while (i < mod.functions.length) {
			var remaining = maxCompiledBytes - totalBytes;
			if (remaining <= 0) {
				return Err(makeErr(
					LOWER_COMPILED_BYTES_EXCEEDED,
					"module bytecode exceeded maxCompiledBytes " + maxCompiledBytes,
					mod.functions[i].fnIdx,
					0,
					0
				));
			}
			var res = lowerFunction(mod.functions[i], remaining);
			switch (res) {
				case Err(e):
					return Err(e);
				case Ok(flat):
					outFns.push(flat);
					totalBytes = totalBytes + flat.compiledBytes;
			}
			i = i + 1;
		}

		return Ok({
			moduleName: mod.moduleName,
			functions: outFns,
			totalCompiledBytes: totalBytes,
			maxCompiledBytes: maxCompiledBytes
		});
	}
}

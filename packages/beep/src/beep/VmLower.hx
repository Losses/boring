package beep;

import haxe.io.Bytes;
import std.Result;
import beep.BbcReader.BbcDecodedFn;
import beep.BbcReader.BbcDecodedModule;
import beep.BbcWriter.BbcBodyConst;

enum VmLowerErrorCode {
	LOWER_INVALID_LIMIT;
	LOWER_COMPILED_BYTES_EXCEEDED;
	LOWER_INVALID_OPCODE;
	LOWER_UNSUPPORTED_OPCODE;
	LOWER_TRUNCATED_OPCODE;
	LOWER_INVALID_BOOL;
	LOWER_INVALID_DECIMAL_TAG;
	LOWER_BODY_CONST_OOB;
	LOWER_BODY_CONST_KIND_MISMATCH;
	LOWER_INVALID_UNOP_KIND;
	LOWER_INVALID_BINOP_KIND;
	LOWER_INVALID_CAST_KIND;
	LOWER_LOCAL_SLOT_OOB;
	LOWER_FRAME_TOO_LARGE;
	LOWER_INVALID_SLICE_KIND;
	LOWER_INVALID_COLL_KIND;
	LOWER_INVALID_FIELD_INDEX;
	LOWER_INVALID_COUNT;
	LOWER_INVALID_ENUM_TAG;
	LOWER_INVALID_CALL_KIND;
	LOWER_INVALID_BRANCH_KIND;
	LOWER_INVALID_JUMP_TARGET;
	LOWER_INVALID_LAMBDA_KIND;
	LOWER_INVALID_LOOP_DEPTH;
	LOWER_INVALID_FAULT_BOUNDARY;
}

typedef VmLoopRange = {
	condPc:Int,
	continuePc:Int,
	endPc:Int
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
	?arg2:Array<Int>,
	fuelCost:Array<Int>,
	pcMap:Array<Int>,
	bodyConsts:Array<BbcBodyConst>,
	decPool:Array<Bytes>,
	recordLayouts:Array<Array<Int>>,
	poolStrings:Array<String>,
	compiledBytes:Int
}

typedef FlatModule = {
	moduleName:String,
	functions:Array<FlatFunction>,
	?fnByIdx:Array<Null<FlatFunction>>,
	totalCompiledBytes:Int,
	maxCompiledBytes:Int
}

/**
 * Deterministic .bbc -> flat integer VM bytecode lowering pass.
 * Legacy vm0 responsibilities are consolidated into VmLower.hx and VmExec*.hx;
 * there is no separate Vm0*.hx module.
 * Enforces maxCompiledBytes (default 16 MiB), records exact pcMap for jump
 * resolution, validates BODY.ConstPool and operator/cast tags, and rejects
 * invalid/truncated/unsupported opcodes without stubs.
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmLower {
	public static inline var DEFAULT_MAX_COMPILED_BYTES:Int = 16777216;
	public static inline var BYTES_PER_INSN:Int = 16;

	public static inline var SLICE_KIND_HEAP_BYTES:Int = 0;
	public static inline var SLICE_KIND_EXTERNAL_BUF:Int = 1;
	public static inline var SLICE_KIND_DATA_TABLE:Int = 2;

	public static function errorCodeName(code:VmLowerErrorCode):String {
		return switch (code) {
			case LOWER_INVALID_LIMIT: "LOWER_INVALID_LIMIT";
			case LOWER_COMPILED_BYTES_EXCEEDED: "LOWER_COMPILED_BYTES_EXCEEDED";
			case LOWER_INVALID_OPCODE: "LOWER_INVALID_OPCODE";
			case LOWER_UNSUPPORTED_OPCODE: "LOWER_UNSUPPORTED_OPCODE";
			case LOWER_TRUNCATED_OPCODE: "LOWER_TRUNCATED_OPCODE";
			case LOWER_INVALID_BOOL: "LOWER_INVALID_BOOL";
			case LOWER_INVALID_DECIMAL_TAG: "LOWER_INVALID_DECIMAL_TAG";
			case LOWER_BODY_CONST_OOB: "LOWER_BODY_CONST_OOB";
			case LOWER_BODY_CONST_KIND_MISMATCH: "LOWER_BODY_CONST_KIND_MISMATCH";
			case LOWER_INVALID_UNOP_KIND: "LOWER_INVALID_UNOP_KIND";
			case LOWER_INVALID_BINOP_KIND: "LOWER_INVALID_BINOP_KIND";
			case LOWER_INVALID_CAST_KIND: "LOWER_INVALID_CAST_KIND";
			case LOWER_LOCAL_SLOT_OOB: "LOWER_LOCAL_SLOT_OOB";
			case LOWER_FRAME_TOO_LARGE: "LOWER_FRAME_TOO_LARGE";
			case LOWER_INVALID_SLICE_KIND: "LOWER_INVALID_SLICE_KIND";
			case LOWER_INVALID_COLL_KIND: "LOWER_INVALID_COLL_KIND";
			case LOWER_INVALID_FIELD_INDEX: "LOWER_INVALID_FIELD_INDEX";
			case LOWER_INVALID_COUNT: "LOWER_INVALID_COUNT";
			case LOWER_INVALID_ENUM_TAG: "LOWER_INVALID_ENUM_TAG";
			case LOWER_INVALID_CALL_KIND: "LOWER_INVALID_CALL_KIND";
			case LOWER_INVALID_BRANCH_KIND: "LOWER_INVALID_BRANCH_KIND";
			case LOWER_INVALID_JUMP_TARGET: "LOWER_INVALID_JUMP_TARGET";
			case LOWER_INVALID_LAMBDA_KIND: "LOWER_INVALID_LAMBDA_KIND";
			case LOWER_INVALID_LOOP_DEPTH: "LOWER_INVALID_LOOP_DEPTH";
			case LOWER_INVALID_FAULT_BOUNDARY: "LOWER_INVALID_FAULT_BOUNDARY";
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
		maxCompiledBytes:Int = DEFAULT_MAX_COMPILED_BYTES,
		bodyConsts:Null<Array<BbcBodyConst>> = null,
		poolStrings:Null<Array<String>> = null
	):Result<FlatFunction, VmLowerError> {
		return lowerCodeWithFrame(
			name,
			fnIdx,
			paramCount,
			localCount,
			inoutMask,
			code,
			maxCompiledBytes,
			bodyConsts,
			VmMemory.MAX_FRAME_BYTES,
			poolStrings
		);
	}

	public static function lowerCodeWithFrame(
		name:String,
		fnIdx:Int,
		paramCount:Int,
		localCount:Int,
		inoutMask:Int,
		code:Bytes,
		maxCompiledBytes:Int,
		bodyConsts:Null<Array<BbcBodyConst>>,
		maxFrameBytes:Int,
		poolStrings:Null<Array<String>> = null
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
		if (maxFrameBytes <= 0) {
			return Err(makeErr(
				LOWER_INVALID_LIMIT,
				"maxFrameBytes must be > 0",
				fnIdx,
				0,
				0
			));
		}
		var maxLocalSlots = Std.int(maxFrameBytes / VmMemory.LOCAL_SLOT_BYTES);
		if (localCount < 0 || localCount > maxLocalSlots) {
			return Err(makeErr(
				LOWER_FRAME_TOO_LARGE,
				"localCount " + localCount + " exceeds maxFrameBytes " + maxFrameBytes + " (max " + maxLocalSlots + " slots)",
				fnIdx,
				0,
				0
			));
		}

		var resolvedConsts:Array<BbcBodyConst> = bodyConsts != null ? bodyConsts : [];
		var resolvedPool:Array<String> = poolStrings != null ? poolStrings : [];
		var decPool:Array<Bytes> = [];
		var recordLayouts:Array<Array<Int>> = [];
		var ops:Array<Int> = [];
		var arg0:Array<Int> = [];
		var arg1:Array<Int> = [];
		var fuelCost:Array<Int> = [];
		var pcMap:Array<Int> = [];
		var compiledBytes = 0;

		var callAuxEntries:Array<{ insnIdx:Int, aux:Int }> = [];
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
			} else if (op == BbcWriter.OP_CONST_DECIMAL128) {
				if (pc + 1 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"const_decimal128 tag truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var tag = code.get(pc) & 0xFF;
				pc = pc + 1;
				if (tag == BbcWriter.DEC128_TAG_BID128) {
					if (pc + 16 > len) {
						return Err(makeErr(
							LOWER_TRUNCATED_OPCODE,
							"const_decimal128 BID128 payload truncated",
							fnIdx,
							opPc,
							op
						));
					}
					var bid = Bytes.alloc(16);
					bid.blit(0, code, pc, 16);
					var dPoolIdx = decPool.length;
					decPool.push(bid);
					ops.push(op);
					arg0.push(tag);
					arg1.push(dPoolIdx);
					fuelCost.push(1);
					pcMap.push(opPc);
					compiledBytes = compiledBytes + BYTES_PER_INSN;
					pc = pc + 16;
				} else if (tag == BbcWriter.DEC128_TAG_POOL_STR) {
					if (pc + 4 > len) {
						return Err(makeErr(
							LOWER_TRUNCATED_OPCODE,
							"const_decimal128 BODY.ConstPool index truncated",
							fnIdx,
							opPc,
							op
						));
					}
					var dIdx = readI32LE(code, pc);
					if (dIdx < 0 || dIdx >= resolvedConsts.length) {
						return Err(makeErr(
							LOWER_BODY_CONST_OOB,
							"const_decimal128 index out of BODY.ConstPool bounds: " + dIdx,
							fnIdx,
							pc,
							op
						));
					}
					if (resolvedConsts[dIdx].kind != BbcWriter.CONST_DECIMAL128) {
						return Err(makeErr(
							LOWER_BODY_CONST_KIND_MISMATCH,
							"const_decimal128 index points to non-decimal BODY.ConstPool entry",
							fnIdx,
							pc,
							op
						));
					}
					ops.push(op);
					arg0.push(tag);
					arg1.push(dIdx);
					fuelCost.push(1);
					pcMap.push(opPc);
					compiledBytes = compiledBytes + BYTES_PER_INSN;
					pc = pc + 4;
				} else {
					return Err(makeErr(
						LOWER_INVALID_DECIMAL_TAG,
						"const_decimal128 tag must be 1 or 2, got " + tag,
						fnIdx,
						pc - 1,
						op
					));
				}
			} else if (op == BbcWriter.OP_CONST_STRING || op == BbcWriter.OP_CONST_BYTES) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						BbcWriter.opcodeName(op) + " operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var cIdx = readI32LE(code, pc);
				if (cIdx < 0 || cIdx >= resolvedConsts.length) {
					return Err(makeErr(
						LOWER_BODY_CONST_OOB,
						BbcWriter.opcodeName(op) + " index out of BODY.ConstPool bounds: " + cIdx,
						fnIdx,
						pc,
						op
					));
				}
				var expectedKind = op == BbcWriter.OP_CONST_STRING ? BbcWriter.CONST_STRING : BbcWriter.CONST_BYTES;
				if (resolvedConsts[cIdx].kind != expectedKind) {
					return Err(makeErr(
						LOWER_BODY_CONST_KIND_MISMATCH,
						BbcWriter.opcodeName(op) + " index points to wrong BODY.ConstPool kind",
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(cIdx);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_UNOP) {
				if (pc + 1 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"unop operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var uKind = code.get(pc) & 0xFF;
				if (uKind > BbcWriter.UNOP_BIT_NOT) {
					return Err(makeErr(
						LOWER_INVALID_UNOP_KIND,
						"unop kind must be 0..2, got " + uKind,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(uKind);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 1;
			} else if (op == BbcWriter.OP_BINOP) {
				if (pc + 1 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"binop operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var bKind = code.get(pc) & 0xFF;
				if (bKind > BbcWriter.BINOP_IS) {
					return Err(makeErr(
						LOWER_INVALID_BINOP_KIND,
						"binop kind must be 0..22, got " + bKind,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(bKind);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 1;
			} else if (op == BbcWriter.OP_CAST_NUMERIC) {
				if (pc + 1 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"cast_numeric operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var castKind = code.get(pc) & 0xFF;
				if (castKind > BbcWriter.CAST_MAX) {
					return Err(makeErr(
						LOWER_INVALID_CAST_KIND,
						"cast_numeric kind must be 0.." + BbcWriter.CAST_MAX + ", got " + castKind,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(castKind);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 1;
			} else if (op == BbcWriter.OP_LOCAL_GET || op == BbcWriter.OP_LOCAL_LET || op == BbcWriter.OP_LOCAL_SET
				|| op == BbcWriter.OP_DROP_LOCAL || op == BbcWriter.OP_MOVE_LOCAL) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						BbcWriter.opcodeName(op) + " operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var highBitSet = (code.get(pc + 3) & 0x80) != 0;
				var slot = readI32LE(code, pc);
				if (highBitSet || slot < 0 || slot >= localCount) {
					return Err(makeErr(
						LOWER_LOCAL_SLOT_OOB,
						BbcWriter.opcodeName(op) + " local slot out of bounds: " + slot + " (localCount=" + localCount + ")",
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(slot);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_SLICE_VIEW) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"slice_view operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var highBitSet = (code.get(pc + 3) & 0x80) != 0;
				var sliceKind = readI32LE(code, pc);
				if (highBitSet || sliceKind < 0 || sliceKind > SLICE_KIND_DATA_TABLE) {
					return Err(makeErr(
						LOWER_INVALID_SLICE_KIND,
						"slice_view kind must be 0..2, got " + sliceKind,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(sliceKind);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_FIELD_GET || op == BbcWriter.OP_FIELD_SET) {
				if (pc + 8 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						BbcWriter.opcodeName(op) + " operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var pHighBit = (code.get(pc + 3) & 0x80) != 0;
				var fieldPoolIdx = readI32LE(code, pc);
				if (pHighBit || fieldPoolIdx < 0) {
					return Err(makeErr(
						LOWER_INVALID_FIELD_INDEX,
						BbcWriter.opcodeName(op) + " field pool index invalid: " + fieldPoolIdx,
						fnIdx,
						pc,
						op
					));
				}
				if (poolStrings != null && fieldPoolIdx >= resolvedPool.length) {
					return Err(makeErr(
						LOWER_INVALID_FIELD_INDEX,
						BbcWriter.opcodeName(op) + " field pool index out of bounds: " + fieldPoolIdx,
						fnIdx,
						pc,
						op
					));
				}
				var cHighBit = (code.get(pc + 7) & 0x80) != 0;
				var fieldConstIdx = readI32LE(code, pc + 4);
				if (cHighBit || fieldConstIdx < 0) {
					return Err(makeErr(
						LOWER_INVALID_FIELD_INDEX,
						BbcWriter.opcodeName(op) + " field body const index invalid: " + fieldConstIdx,
						fnIdx,
						pc + 4,
						op
					));
				}
				if (bodyConsts != null) {
					if (fieldConstIdx >= resolvedConsts.length) {
						return Err(makeErr(
							LOWER_BODY_CONST_OOB,
							BbcWriter.opcodeName(op) + " field const index out of BODY.ConstPool bounds: " + fieldConstIdx,
							fnIdx,
							pc + 4,
							op
						));
					}
					if (resolvedConsts[fieldConstIdx].kind != BbcWriter.CONST_STRING) {
						return Err(makeErr(
							LOWER_BODY_CONST_KIND_MISMATCH,
							BbcWriter.opcodeName(op) + " field const index points to non-string BODY.ConstPool entry",
							fnIdx,
							pc + 4,
							op
						));
					}
				}
				ops.push(op);
				arg0.push(fieldPoolIdx);
				arg1.push(fieldConstIdx);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 8;
			} else if (op == BbcWriter.OP_RECORD_NEW) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"record_new field count truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var fcHighBit = (code.get(pc + 3) & 0x80) != 0;
				var fCount = readI32LE(code, pc);
				pc = pc + 4;
				if (fcHighBit || fCount < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"record_new field count invalid: " + fCount,
						fnIdx,
						opPc + 1,
						op
					));
				}
				var maxFields = (len - pc) >>> 2;
				if (fCount > maxFields) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"record_new field indices truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var layout:Array<Int> = [];
				var fi = 0;
				while (fi < fCount) {
					var fPos = pc + fi * 4;
					var fHighBit = (code.get(fPos + 3) & 0x80) != 0;
					var fPoolIdx = readI32LE(code, fPos);
					if (fHighBit || fPoolIdx < 0) {
						return Err(makeErr(
							LOWER_INVALID_FIELD_INDEX,
							"record_new field pool index invalid: " + fPoolIdx,
							fnIdx,
							fPos,
							op
						));
					}
					if (poolStrings != null && fPoolIdx >= resolvedPool.length) {
						return Err(makeErr(
							LOWER_INVALID_FIELD_INDEX,
							"record_new field pool index out of bounds: " + fPoolIdx,
							fnIdx,
							fPos,
							op
						));
					}
					layout.push(fPoolIdx);
					fi = fi + 1;
				}
				var layoutIdx = recordLayouts.length;
				recordLayouts.push(layout);
				ops.push(op);
				arg0.push(fCount);
				arg1.push(layoutIdx);
				fuelCost.push(1 + fCount);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + fCount * 4;
			} else if (op == BbcWriter.OP_ARRAY_NEW) {
				if (pc + 5 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"array_new operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var collKind = code.get(pc) & 0xFF;
				if (collKind > BbcWriter.COLL_SET) {
					return Err(makeErr(
						LOWER_INVALID_COLL_KIND,
						"array_new collKind must be 0..2, got " + collKind,
						fnIdx,
						pc,
						op
					));
				}
				var acHighBit = (code.get(pc + 4) & 0x80) != 0;
				var aCount = readI32LE(code, pc + 1);
				if (acHighBit || aCount < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"array_new count invalid: " + aCount,
						fnIdx,
						pc + 1,
						op
					));
				}
				ops.push(op);
				arg0.push(collKind);
				arg1.push(aCount);
				fuelCost.push(1 + aCount);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 5;
			} else if (op == BbcWriter.OP_INDEX_GET || op == BbcWriter.OP_INDEX_SET) {
				ops.push(op);
				arg0.push(0);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
			} else if (op == BbcWriter.OP_ENUM_NEW) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"enum_new operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var packed = readI32LE(code, pc);
				var variantIdx = packed & 0xFFFF;
				var argCount = (packed >>> 16) & 0xFFFF;
				if (variantIdx > VmExecEnumTupleMap.MAX_VALID_ENUM_TAG) {
					return Err(makeErr(
						LOWER_INVALID_ENUM_TAG,
						"enum_new invalid variant tag: " + variantIdx,
						fnIdx,
						pc,
						op
					));
				}
				if (argCount > VmExecEnumTupleMap.MAX_ENUM_ARGS) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"enum_new argCount out of bounds: " + argCount,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(variantIdx);
				arg1.push(argCount);
				fuelCost.push(1 + argCount);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_TUPLE_NEW) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"tuple_new element count truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var tcHighBit = (code.get(pc + 3) & 0x80) != 0;
				var tCount = readI32LE(code, pc);
				pc = pc + 4;
				if (tcHighBit || tCount < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"tuple_new element count invalid: " + tCount,
						fnIdx,
						opPc + 1,
						op
					));
				}
				var maxElems = (len - pc) >>> 2;
				if (tCount > maxElems) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"tuple_new field indices truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var tLayout:Array<Int> = [];
				var ti = 0;
				while (ti < tCount) {
					var tPos = pc + ti * 4;
					var tHighBit = (code.get(tPos + 3) & 0x80) != 0;
					var tPoolIdx = readI32LE(code, tPos);
					if (tHighBit || tPoolIdx < 0) {
						return Err(makeErr(
							LOWER_INVALID_FIELD_INDEX,
							"tuple_new field pool index invalid: " + tPoolIdx,
							fnIdx,
							tPos,
							op
						));
					}
					if (poolStrings != null && tPoolIdx >= resolvedPool.length) {
						return Err(makeErr(
							LOWER_INVALID_FIELD_INDEX,
							"tuple_new field pool index out of bounds: " + tPoolIdx,
							fnIdx,
							tPos,
							op
						));
					}
					tLayout.push(tPoolIdx);
					ti = ti + 1;
				}
				var tLayoutIdx = recordLayouts.length;
				recordLayouts.push(tLayout);
				ops.push(op);
				arg0.push(tCount);
				arg1.push(tLayoutIdx);
				fuelCost.push(1 + tCount);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + tCount * 4;
			} else if (op == BbcWriter.OP_TUPLE_GET) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"tuple_get operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var tgHighBit = (code.get(pc + 3) & 0x80) != 0;
				var elemIdx = readI32LE(code, pc);
				if (tgHighBit || elemIdx < 0) {
					return Err(makeErr(
						LOWER_INVALID_FIELD_INDEX,
						"tuple_get element index invalid: " + elemIdx,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(elemIdx);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_MAP_NEW) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"map_new operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var mcHighBit = (code.get(pc + 3) & 0x80) != 0;
				var entryCount = readI32LE(code, pc);
				if (mcHighBit || entryCount < 0 || entryCount > (VmSlabHeap.MAX_CHILD_REFS_U16 >>> 1)) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"map_new entry count invalid: " + entryCount,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(entryCount);
				arg1.push(0);
				fuelCost.push(1 + entryCount);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_CALL) {
				if (pc + 9 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"call operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var callKind = code.get(pc) & 0xFF;
				if (callKind > BbcWriter.CALL_TAIL) {
					return Err(makeErr(
						LOWER_INVALID_CALL_KIND,
						"call callKind must be 0..3, got " + callKind,
						fnIdx,
						pc,
						op
					));
				}
				var argcHighBit = (code.get(pc + 4) & 0x80) != 0;
				var argCount = readI32LE(code, pc + 1);
				if (argcHighBit || argCount < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"call argCount invalid: " + argCount,
						fnIdx,
						pc + 1,
						op
					));
				}
				var auxHighBit = (code.get(pc + 8) & 0x80) != 0;
				var aux = readI32LE(code, pc + 5);
				if (auxHighBit || aux < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"call aux operand invalid: " + aux,
						fnIdx,
						pc + 5,
						op
					));
				}
				if (callKind != BbcWriter.CALL_HOST && aux != 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"call aux operand must be 0 for callKind " + callKind + ": " + aux,
						fnIdx,
						pc + 5,
						op
					));
				}
				if (aux != 0) {
					callAuxEntries.push({ insnIdx: ops.length, aux: aux });
				}
				ops.push(op);
				arg0.push(callKind);
				arg1.push(argCount);
				fuelCost.push(1 + argCount);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 9;
			} else if (op == BbcWriter.OP_BLOCK) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"block operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var blkHighBit = (code.get(pc + 3) & 0x80) != 0;
				var stmtCount = readI32LE(code, pc);
				if (blkHighBit || stmtCount < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"block stmtCount invalid: " + stmtCount,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(stmtCount);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_IF_EXPR) {
				if (pc + 5 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"if_expr operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var brKind = code.get(pc) & 0xFF;
				if (brKind > BbcWriter.IF_JUMP) {
					return Err(makeErr(
						LOWER_INVALID_BRANCH_KIND,
						"if_expr branchKind must be 0..2, got " + brKind,
						fnIdx,
						pc,
						op
					));
				}
				var jtHighBit = (code.get(pc + 4) & 0x80) != 0;
				var targetOff = readI32LE(code, pc + 1);
				if (jtHighBit || targetOff < 0 || targetOff > len) {
					return Err(makeErr(
						LOWER_INVALID_JUMP_TARGET,
						"if_expr jump target out of bounds: " + targetOff + " (len=" + len + ")",
						fnIdx,
						pc + 1,
						op
					));
				}
				ops.push(op);
				arg0.push(brKind);
				// Raw byte offset resolved to flat instruction index in pass 2 below.
				arg1.push(targetOff);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 5;
			} else if (op == BbcWriter.OP_WHILE_LOOP) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"while_loop operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var wtHighBit = (code.get(pc + 3) & 0x80) != 0;
				var wTargetOff = readI32LE(code, pc);
				if (wtHighBit || wTargetOff < 0 || wTargetOff > len) {
					return Err(makeErr(
						LOWER_INVALID_JUMP_TARGET,
						"while_loop jump target out of bounds: " + wTargetOff + " (len=" + len + ")",
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(wTargetOff);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_SWITCH_SCALAR) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"switch_scalar operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var stHighBit = (code.get(pc + 3) & 0x80) != 0;
				var sTargetOff = readI32LE(code, pc);
				if (stHighBit || sTargetOff < 0 || sTargetOff > len) {
					return Err(makeErr(
						LOWER_INVALID_JUMP_TARGET,
						"switch_scalar jump target out of bounds: " + sTargetOff + " (len=" + len + ")",
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(sTargetOff);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_RETURN_EXPR) {
				ops.push(op);
				arg0.push(0);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
			} else if (op == BbcWriter.OP_LAMBDA) {
				if (pc + 5 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"lambda operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var lKind = code.get(pc) & 0xFF;
				if (lKind > BbcWriter.LAMBDA_CLOSURE) {
					return Err(makeErr(
						LOWER_INVALID_LAMBDA_KIND,
						"lambda kind must be 0 or 1, got " + lKind,
						fnIdx,
						pc,
						op
					));
				}
				var lvHighBit = (code.get(pc + 4) & 0x80) != 0;
				var lVal = readI32LE(code, pc + 1);
				if (lvHighBit || lVal < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"lambda operand invalid: " + lVal,
						fnIdx,
						pc + 1,
						op
					));
				}
				if (lKind == BbcWriter.LAMBDA_CLOSURE && lVal > VmSlabHeap.MAX_CHILD_REFS_U16) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"lambda closure captureCount exceeds u16 cap: " + lVal,
						fnIdx,
						pc + 1,
						op
					));
				}
				ops.push(op);
				arg0.push(lKind);
				arg1.push(lVal);
				fuelCost.push(lKind == BbcWriter.LAMBDA_CLOSURE ? 1 + lVal : 1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 5;
			} else if (op == BbcWriter.OP_BREAK || op == BbcWriter.OP_CONTINUE) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						BbcWriter.opcodeName(op) + " operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var ldHighBit = (code.get(pc + 3) & 0x80) != 0;
				var loopDepth = readI32LE(code, pc);
				if (ldHighBit || loopDepth < 0) {
					return Err(makeErr(
						LOWER_INVALID_LOOP_DEPTH,
						BbcWriter.opcodeName(op) + " loopDepth invalid: " + loopDepth,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(loopDepth);
				// Patched to target instruction index in pass 2 below.
				arg1.push(-1);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_OPTION_NONE
				|| op == BbcWriter.OP_OPTION_SOME
				|| op == BbcWriter.OP_RESULT_OK
				|| op == BbcWriter.OP_RESULT_ERR
				|| op == BbcWriter.OP_MATCH_VARIANT) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						BbcWriter.opcodeName(op) + " operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var adtHighBit = (code.get(pc + 3) & 0x80) != 0;
				var adtVal = readI32LE(code, pc);
				if (adtHighBit || adtVal < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						BbcWriter.opcodeName(op) + " operand invalid: " + adtVal,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(adtVal);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_FAULT_BOUNDARY) {
				if (pc + 1 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"fault_boundary operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var fFlag = code.get(pc) & 0xFF;
				if (fFlag > BbcWriter.FAULT_THROW) {
					return Err(makeErr(
						LOWER_INVALID_FAULT_BOUNDARY,
						"fault_boundary flag must be 0..2, got " + fFlag,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(fFlag);
				// For FAULT_ENTER, patched to matching FAULT_EXIT pc in pass 4 below.
				arg1.push(fFlag == BbcWriter.FAULT_THROW ? 0 : -1);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 1;
			} else if (op == BbcWriter.OP_DYN_BOX) {
				if (pc + 4 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"dyn_box operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var ifaceHighBit = (code.get(pc + 3) & 0x80) != 0;
				var ifaceIdx = readI32LE(code, pc);
				if (ifaceHighBit || ifaceIdx < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"dyn_box ifaceTypeIdx invalid: " + ifaceIdx,
						fnIdx,
						pc,
						op
					));
				}
				ops.push(op);
				arg0.push(ifaceIdx);
				arg1.push(0);
				fuelCost.push(2);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 4;
			} else if (op == BbcWriter.OP_INTERFACE_CALL) {
				if (pc + 8 > len) {
					return Err(makeErr(
						LOWER_TRUNCATED_OPCODE,
						"interface_call operand truncated",
						fnIdx,
						opPc,
						op
					));
				}
				var icIfaceHigh = (code.get(pc + 3) & 0x80) != 0;
				var icIfaceIdx = readI32LE(code, pc);
				if (icIfaceHigh || icIfaceIdx < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"interface_call ifaceTypeIdx invalid: " + icIfaceIdx,
						fnIdx,
						pc,
						op
					));
				}
				var icMethodHigh = (code.get(pc + 7) & 0x80) != 0;
				var icMethodIdx = readI32LE(code, pc + 4);
				if (icMethodHigh || icMethodIdx < 0) {
					return Err(makeErr(
						LOWER_INVALID_COUNT,
						"interface_call methodIdx invalid: " + icMethodIdx,
						fnIdx,
						pc + 4,
						op
					));
				}
				ops.push(op);
				arg0.push(icIfaceIdx);
				arg1.push(icMethodIdx);
				fuelCost.push(2);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
				pc = pc + 8;
			} else if (op == BbcWriter.OP_PANIC) {
				ops.push(op);
				arg0.push(0);
				arg1.push(0);
				fuelCost.push(1);
				pcMap.push(opPc);
				compiledBytes = compiledBytes + BYTES_PER_INSN;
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

		var arg2:Array<Int> = [];
		var a2i = 0;
		while (a2i < ops.length) {
			arg2.push(0);
			a2i = a2i + 1;
		}
		var caei = 0;
		while (caei < callAuxEntries.length) {
			var entry = callAuxEntries[caei];
			arg2[entry.insnIdx] = entry.aux;
			caei = caei + 1;
		}

		var flatFn:FlatFunction = {
			name: name,
			fnIdx: fnIdx,
			paramCount: paramCount,
			localCount: localCount,
			inoutMask: inoutMask,
			ops: ops,
			arg0: arg0,
			arg1: arg1,
			arg2: arg2,
			fuelCost: fuelCost,
			pcMap: pcMap,
			bodyConsts: resolvedConsts,
			decPool: decPool,
			recordLayouts: recordLayouts,
			poolStrings: resolvedPool,
			compiledBytes: compiledBytes
		};

		// Pass 2: patch all jump targets from raw .bbc byte offsets to flat instruction indices
		// and collect OP_WHILE_LOOP ranges for OP_BREAK / OP_CONTINUE loopDepth validation.
		var loops:Array<VmLoopRange> = [];
		var insnIdx = 0;
		var insnCount = ops.length;
		while (insnIdx < insnCount) {
			var curOp = ops[insnIdx];
			if (curOp == BbcWriter.OP_IF_EXPR) {
				var rawIfTarget = arg1[insnIdx];
				var patchedIf = rawIfTarget == len ? insnCount : resolveJumpTarget(flatFn, rawIfTarget);
				if (patchedIf < 0) {
					return Err(makeErr(
						LOWER_INVALID_JUMP_TARGET,
						"if_expr jump target does not align to instruction boundary: " + rawIfTarget,
						fnIdx,
						pcMap[insnIdx],
						curOp
					));
				}
				arg1[insnIdx] = patchedIf;
			} else if (curOp == BbcWriter.OP_WHILE_LOOP) {
				var rawWhileTarget = arg0[insnIdx];
				var patchedWhile = rawWhileTarget == len ? insnCount : resolveJumpTarget(flatFn, rawWhileTarget);
				if (patchedWhile < 0) {
					return Err(makeErr(
						LOWER_INVALID_JUMP_TARGET,
						"while_loop jump target does not align to instruction boundary: " + rawWhileTarget,
						fnIdx,
						pcMap[insnIdx],
						curOp
					));
				}
				if (patchedWhile <= insnIdx) {
					return Err(makeErr(
						LOWER_INVALID_JUMP_TARGET,
						"while_loop jump target must move forward past current instruction: " + rawWhileTarget,
						fnIdx,
						pcMap[insnIdx],
						curOp
					));
				}
				arg0[insnIdx] = patchedWhile;
				loops.push({
					condPc: insnIdx,
					continuePc: insnIdx,
					endPc: patchedWhile
				});
			} else if (curOp == BbcWriter.OP_SWITCH_SCALAR) {
				var rawSwTarget = arg0[insnIdx];
				var patchedSw = rawSwTarget == len ? insnCount : resolveJumpTarget(flatFn, rawSwTarget);
				if (patchedSw < 0) {
					return Err(makeErr(
						LOWER_INVALID_JUMP_TARGET,
						"switch_scalar jump target does not align to instruction boundary: " + rawSwTarget,
						fnIdx,
						pcMap[insnIdx],
						curOp
					));
				}
				arg0[insnIdx] = patchedSw;
			}
			insnIdx = insnIdx + 1;
		}

		// Resolve true condition re-evaluation header for each while_loop from its trailing backward IF_JUMP.
		var li = 0;
		while (li < loops.length) {
			var lr = loops[li];
			var tailPc = lr.endPc - 1;
			if (tailPc > lr.condPc
				&& ops[tailPc] == BbcWriter.OP_IF_EXPR
				&& arg0[tailPc] == BbcWriter.IF_JUMP
				&& arg1[tailPc] <= lr.condPc) {
				loops[li] = {
					condPc: lr.condPc,
					continuePc: arg1[tailPc],
					endPc: lr.endPc
				};
			}
			li = li + 1;
		}

		// Pass 3: validate loopDepth and patch OP_BREAK / OP_CONTINUE target instruction indices.
		var bcIdx = 0;
		while (bcIdx < insnCount) {
			var bcOp = ops[bcIdx];
			if (bcOp == BbcWriter.OP_BREAK || bcOp == BbcWriter.OP_CONTINUE) {
				var reqDepth = arg0[bcIdx];
				var enclosing:Array<VmLoopRange> = [];
				var lj = 0;
				while (lj < loops.length) {
					var cand = loops[lj];
					if (cand.condPc < bcIdx && bcIdx < cand.endPc) {
						enclosing.push(cand);
					}
					lj = lj + 1;
				}
				// Sort enclosing loops innermost-first (largest condPc first).
				var sa = 0;
				while (sa < enclosing.length) {
					var sb = sa + 1;
					while (sb < enclosing.length) {
						if (enclosing[sb].condPc > enclosing[sa].condPc) {
							var tmp = enclosing[sa];
							enclosing[sa] = enclosing[sb];
							enclosing[sb] = tmp;
						}
						sb = sb + 1;
					}
					sa = sa + 1;
				}
				if (reqDepth < 0 || reqDepth >= enclosing.length) {
					return Err(makeErr(
						LOWER_INVALID_LOOP_DEPTH,
						BbcWriter.opcodeName(bcOp) + " loopDepth " + reqDepth + " exceeds enclosing loop count " + enclosing.length,
						fnIdx,
						pcMap[bcIdx],
						bcOp
					));
				}
				var targetLoop = enclosing[reqDepth];
				arg1[bcIdx] = bcOp == BbcWriter.OP_BREAK ? targetLoop.endPc : targetLoop.continuePc;
			}
			bcIdx = bcIdx + 1;
		}

		// Pass 4: validate and pair OP_FAULT_BOUNDARY FAULT_ENTER / FAULT_EXIT.
		var faultOpen:Array<Int> = [];
		var fbIdx = 0;
		while (fbIdx < insnCount) {
			if (ops[fbIdx] == BbcWriter.OP_FAULT_BOUNDARY) {
				if (arg0[fbIdx] == BbcWriter.FAULT_ENTER) {
					faultOpen.push(fbIdx);
				} else if (arg0[fbIdx] == BbcWriter.FAULT_EXIT) {
					if (faultOpen.length == 0) {
						return Err(makeErr(
							LOWER_INVALID_FAULT_BOUNDARY,
							"unmatched fault_boundary FAULT_EXIT",
							fnIdx,
							pcMap[fbIdx],
							BbcWriter.OP_FAULT_BOUNDARY
						));
					}
					var enterPc = faultOpen.pop();
					if (enterPc != null) {
						arg1[enterPc] = fbIdx;
					}
				}
			}
			fbIdx = fbIdx + 1;
		}
		if (faultOpen.length > 0) {
			var openPc = faultOpen[faultOpen.length - 1];
			return Err(makeErr(
				LOWER_INVALID_FAULT_BOUNDARY,
				"unclosed fault_boundary FAULT_ENTER",
				fnIdx,
				pcMap[openPc],
				BbcWriter.OP_FAULT_BOUNDARY
			));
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
			arg2: arg2,
			fuelCost: fuelCost,
			pcMap: pcMap,
			bodyConsts: resolvedConsts,
			decPool: decPool,
			recordLayouts: recordLayouts,
			poolStrings: resolvedPool,
			compiledBytes: compiledBytes
		});
	}

	public static function lowerFunction(
		fn:BbcDecodedFn,
		maxCompiledBytes:Int = DEFAULT_MAX_COMPILED_BYTES,
		bodyConsts:Null<Array<BbcBodyConst>> = null,
		poolStrings:Null<Array<String>> = null
	):Result<FlatFunction, VmLowerError> {
		return lowerCode(
			fn.name,
			fn.fnIdx,
			fn.paramCount,
			fn.localCount,
			fn.inoutMask,
			fn.code,
			maxCompiledBytes,
			bodyConsts,
			poolStrings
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
		var fnByIdx:Array<Null<FlatFunction>> = [];
		var totalBytes = 0;
		var i = 0;
		while (i < mod.functions.length) {
			var curFn = mod.functions[i];
			if (curFn.fnIdx < 0 || curFn.fnIdx >= mod.functions.length) {
				return Err(makeErr(
					LOWER_INVALID_COUNT,
					"function index out of bounds: " + curFn.fnIdx + " (module function count: " + mod.functions.length + ")",
					curFn.fnIdx,
					0,
					0
				));
			}
			var remaining = maxCompiledBytes - totalBytes;
			if (remaining <= 0) {
				return Err(makeErr(
					LOWER_COMPILED_BYTES_EXCEEDED,
					"module bytecode exceeded maxCompiledBytes " + maxCompiledBytes,
					curFn.fnIdx,
					0,
					0
				));
			}
			var res = lowerFunction(curFn, remaining, mod.bodyConsts, mod.poolStrings);
			switch (res) {
				case Err(e):
					return Err(e);
				case Ok(flat):
					outFns.push(flat);
					while (fnByIdx.length <= flat.fnIdx) {
						fnByIdx.push(null);
					}
					fnByIdx[flat.fnIdx] = flat;
					totalBytes = totalBytes + flat.compiledBytes;
			}
			i = i + 1;
		}

		return Ok({
			moduleName: mod.moduleName,
			functions: outFns,
			fnByIdx: fnByIdx,
			totalCompiledBytes: totalBytes,
			maxCompiledBytes: maxCompiledBytes
		});
	}
}

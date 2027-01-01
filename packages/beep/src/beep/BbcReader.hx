package beep;

import haxe.io.Bytes;
import std.HashMap;
import std.Result;
import beep.BbcWriter.BbcSigDesc;
import beep.BbcWriter.BbcBodyConst;

typedef BbcError = {
	code:String,
	message:String,
	offset:Int
}

typedef BbcLoadOptions = {
	untrusted:Bool,
	maxSections:Int,
	maxTlvNodes:Int,
	maxTlvDepth:Int,
	maxCodeBytes:Int
}

typedef BbcSectionEntry = {
	sectionId:Int,
	sectionFlags:Int,
	offset:Int,
	length:Int,
	reserved:Int
}

typedef BbcMetaDeclInfo = {
	declOrder:Int,
	declKind:Int,
	namePoolIdx:Int,
	capFlags:Int,
	isPub:Bool
}

typedef BbcSigInfo = BbcSigDesc;

typedef BbcFnSummary = {
	fnIdx:Int,
	localCount:Int,
	inoutMask:Int,
	codeLength:Int
}

typedef BbcDecodedConst = BbcBodyConst;

typedef BbcDecodedFn = {
	name:String,
	fnIdx:Int,
	paramCount:Int,
	localCount:Int,
	inoutMask:Int,
	code:Bytes
}

typedef BbcMetaTypeFnInfo = {
	namePoolIdx:Int,
	name:String,
	irDigest:String,
	isExported:Bool,
	paramCount:Int
}

typedef BbcMetaDataDigestInfo = {
	namePoolIdx:Int,
	name:String,
	digest:String
}

typedef BbcDecodedModule = {
	formatVersion:Int,
	flags:Int,
	sectionCount:Int,
	sections:Array<BbcSectionEntry>,
	moduleNameIdx:Int,
	moduleName:String,
	metaDecls:Array<BbcMetaDeclInfo>,
	compilerSemanticsHash:String,
	typeVmConfigDigest:String,
	typeFns:Array<BbcMetaTypeFnInfo>,
	strippedTypeFnCount:Int,
	executeTypeFns:Bool,
	exportedDataDigests:Array<BbcMetaDataDigestInfo>,
	poolStrings:Array<String>,
	poolSigs:Array<BbcSigInfo>,
	bodyConsts:Array<BbcDecodedConst>,
	functions:Array<BbcDecodedFn>,
	hasSmap:Bool,
	smapFile:Null<String>,
	smapEntryCount:Int,
	dataTableCount:Int,
	signatureHash:String,
	bodyHash:String,
	contentHash:String
}

typedef BbcModule = {
	formatVersion:Int,
	flags:Int,
	sectionCount:Int,
	sections:Array<BbcSectionEntry>,
	moduleNameIdx:Int,
	moduleName:String,
	decls:Array<BbcMetaDeclInfo>,
	poolStrings:Array<String>,
	poolSigs:Array<BbcSigInfo>,
	bodyConstCount:Int,
	functions:Array<BbcFnSummary>,
	hasSmap:Bool,
	smapFile:Null<String>,
	smapEntryCount:Int,
	dataTableCount:Int,
	signatureHash:String,
	bodyHash:String,
	contentHash:String
}

/**
 * Strict validator and reader for Beep 1.0 Sectioned Binary IR (.bbc, formatVersion = 1).
 * Uses Boring's official haxe.io.Bytes, std.HashMap, and std.Result.
 */
class BbcReader {
	public static inline var DEFAULT_MAX_SECTIONS:Int = 64;
	public static inline var DEFAULT_MAX_TLV_NODES:Int = 65536;
	public static inline var DEFAULT_MAX_TLV_DEPTH:Int = 128;
	public static inline var DEFAULT_MAX_CODE_BYTES:Int = 16777216;

	public static function defaultLoadOptions():BbcLoadOptions {
		return {
			untrusted: false,
			maxSections: DEFAULT_MAX_SECTIONS,
			maxTlvNodes: DEFAULT_MAX_TLV_NODES,
			maxTlvDepth: DEFAULT_MAX_TLV_DEPTH,
			maxCodeBytes: DEFAULT_MAX_CODE_BYTES
		};
	}

	/**
	 * Strict RFC 3629 UTF-8 validator (fatal: true, zero U+FFFD replacement).
	 * Returns -1 when valid, or the exact offending byte offset relative to `start`.
	 */
	public static function validateUtf8(bytes:Bytes, start:Int, len:Int):Int {
		if (len < 0 || start < 0 || start > bytes.length || len > bytes.length - start) {
			return 0;
		}
		var end = start + len;
		var i = start;
		while (i < end) {
			var b0 = bytes.get(i);
			if (b0 <= 0x7F) {
				i = i + 1;
			} else if (b0 <= 0xBF) {
				// Isolated continuation byte (0x80..0xBF)
				return i - start;
			} else if (b0 <= 0xC1) {
				// Overlong 2-byte lead (0xC0, 0xC1)
				return i - start;
			} else if (b0 <= 0xDF) {
				// 2-byte sequence: U+0080..U+07FF
				if (i + 1 >= end) {
					return i - start;
				}
				var b1 = bytes.get(i + 1);
				if ((b1 & 0xC0) != 0x80) {
					return (i + 1) - start;
				}
				i = i + 2;
			} else if (b0 <= 0xEF) {
				// 3-byte sequence: U+0800..U+FFFF excluding surrogates U+D800..U+DFFF
				if (i + 2 >= end) {
					return i - start;
				}
				var b1 = bytes.get(i + 1);
				var b2 = bytes.get(i + 2);
				if (b0 == 0xE0) {
					if (b1 < 0xA0 || b1 > 0xBF) {
						return i - start;
					}
				} else if (b0 == 0xED) {
					if (b1 < 0x80 || b1 > 0x9F) {
						return i - start;
					}
				} else {
					if ((b1 & 0xC0) != 0x80) {
						return (i + 1) - start;
					}
				}
				if ((b2 & 0xC0) != 0x80) {
					return (i + 2) - start;
				}
				i = i + 3;
			} else if (b0 <= 0xF4) {
				// 4-byte sequence: U+10000..U+10FFFF
				if (i + 3 >= end) {
					return i - start;
				}
				var b1 = bytes.get(i + 1);
				var b2 = bytes.get(i + 2);
				var b3 = bytes.get(i + 3);
				if (b0 == 0xF0) {
					if (b1 < 0x90 || b1 > 0xBF) {
						return i - start;
					}
				} else if (b0 == 0xF4) {
					if (b1 < 0x80 || b1 > 0x8F) {
						return i - start;
					}
				} else {
					if ((b1 & 0xC0) != 0x80) {
						return (i + 1) - start;
					}
				}
				if ((b2 & 0xC0) != 0x80) {
					return (i + 2) - start;
				}
				if ((b3 & 0xC0) != 0x80) {
					return (i + 3) - start;
				}
				i = i + 4;
			} else {
				// Invalid leading byte (0xF5..0xFF)
				return i - start;
			}
		}
		return -1;
	}

	public static function isForbiddenIdentifier(s:String):Bool {
		return s == "__proto__"
			|| s == "constructor"
			|| s == "prototype"
			|| s == "__defineGetter__"
			|| s == "__defineSetter__"
			|| s == "__lookupGetter__"
			|| s == "__lookupSetter__";
	}

	static function mkErr(code:String, message:String, offset:Int):Result<BbcDecodedModule, BbcError> {
		return Err({
			code: code,
			message: message,
			offset: offset
		});
	}

	static function countFnParams(sig:String):Int {
		if (sig == "handler") {
			return 0;
		}
		var openIdx = sig.indexOf("(");
		if (openIdx < 0) {
			return 0;
		}
		var depth = 0;
		var angleDepth = 0;
		var commaCount = 0;
		var hasAnyChar = false;
		var i = openIdx + 1;
		while (i < sig.length) {
			var ch = sig.charCodeAt(i);
			if (ch == 40) { // '('
				depth = depth + 1;
				hasAnyChar = true;
			} else if (ch == 41) { // ')'
				if (depth == 0) {
					return hasAnyChar ? commaCount + 1 : 0;
				}
				depth = depth - 1;
			} else if (ch == 60) { // '<'
				angleDepth = angleDepth + 1;
				hasAnyChar = true;
			} else if (ch == 62) { // '>'
				if (angleDepth > 0) angleDepth = angleDepth - 1;
				hasAnyChar = true;
			} else if (ch == 44 && depth == 0 && angleDepth == 0) { // ','
				commaCount = commaCount + 1;
			} else if (ch != 32 && ch != 9) {
				hasAnyChar = true;
			}
			i = i + 1;
		}
		return hasAnyChar ? commaCount + 1 : 0;
	}

	static function readU16LE(bytes:Bytes, pos:Int):Int {
		return bytes.get(pos) | (bytes.get(pos + 1) << 8);
	}

	static function readU32LE(bytes:Bytes, pos:Int):Int {
		return bytes.get(pos)
			| (bytes.get(pos + 1) << 8)
			| (bytes.get(pos + 2) << 16)
			| (bytes.get(pos + 3) << 24);
	}

	static function isU32HighBitSet(bytes:Bytes, pos:Int):Bool {
		return bytes.get(pos + 3) >= 0x80;
	}

	public static function verifyDigests(
		dm:BbcDecodedModule,
		expectedSig:String,
		expectedBody:String,
		expectedContent:String
	):Result<Bool, BbcError> {
		if (dm.signatureHash != expectedSig) {
			return Err({
				code: "SIGNATURE_HASH_MISMATCH",
				message: "signatureHash mismatch: expected " + expectedSig + ", got " + dm.signatureHash,
				offset: 0
			});
		}
		if (dm.bodyHash != expectedBody) {
			return Err({
				code: "BODY_HASH_MISMATCH",
				message: "bodyHash mismatch: expected " + expectedBody + ", got " + dm.bodyHash,
				offset: 0
			});
		}
		if (dm.contentHash != expectedContent) {
			return Err({
				code: "CONTENT_HASH_MISMATCH",
				message: "contentHash mismatch: expected " + expectedContent + ", got " + dm.contentHash,
				offset: 0
			});
		}
		return Ok(true);
	}

	public static function validateCodeStream(code:Bytes, baseOffset:Int):Null<BbcError> {
		return validateCodeStreamWithPools(code, baseOffset, null, null);
	}

	public static function validateCodeStreamWithPools(
		code:Bytes,
		baseOffset:Int,
		poolStrings:Null<Array<String>>,
		bodyConsts:Null<Array<BbcDecodedConst>>
	):Null<BbcError> {
		return validateCodeStreamWithBounds(code, baseOffset, poolStrings, bodyConsts, -1);
	}

	public static function validateCodeStreamWithBounds(
		code:Bytes,
		baseOffset:Int,
		poolStrings:Null<Array<String>>,
		bodyConsts:Null<Array<BbcDecodedConst>>,
		localCount:Int
	):Null<BbcError> {
		return validateCodeStreamWithLimits(code, baseOffset, poolStrings, bodyConsts, localCount, DEFAULT_MAX_TLV_DEPTH, 0);
	}

	static function isValidDecimalLiteral(s:String):Bool {
		if (s.length == 0) return false;
		var i = 0;
		var n = s.length;
		var c0 = s.charCodeAt(i);
		if (c0 == 45 || c0 == 43) {
			i = i + 1;
			if (i >= n) return false;
		}
		var digits = 0;
		while (i < n) {
			var c = s.charCodeAt(i);
			if (c >= 48 && c <= 57) {
				digits = digits + 1;
				i = i + 1;
			} else {
				break;
			}
		}
		if (i < n && s.charCodeAt(i) == 46) {
			i = i + 1;
			while (i < n) {
				var c = s.charCodeAt(i);
				if (c >= 48 && c <= 57) {
					digits = digits + 1;
					i = i + 1;
				} else {
					break;
				}
			}
		}
		if (digits == 0) return false;
		if (i < n) {
			var ec = s.charCodeAt(i);
			if (ec != 101 && ec != 69) return false;
			i = i + 1;
			if (i < n && (s.charCodeAt(i) == 45 || s.charCodeAt(i) == 43)) {
				i = i + 1;
			}
			var expDigits = 0;
			while (i < n) {
				var c = s.charCodeAt(i);
				if (c >= 48 && c <= 57) {
					expDigits = expDigits + 1;
					i = i + 1;
				} else {
					break;
				}
			}
			if (expDigits == 0) return false;
		}
		return i == n;
	}

	public static function validateCodeStreamWithLimits(
		code:Bytes,
		baseOffset:Int,
		poolStrings:Null<Array<String>>,
		bodyConsts:Null<Array<BbcDecodedConst>>,
		localCount:Int,
		maxDepth:Int,
		baseDepth:Int,
		fnCount:Int = -1,
		ifaceCount:Int = -1,
		ifaceMethodCount:Int = -1
	):Null<BbcError> {
		var pc = 0;
		var len = code.length;
		var faultDepth = 0;
		var validOpStarts = new Map<Int, Bool>();
		var jumpTargets:Array<{target:Int, offset:Int}> = [];
		if (maxDepth >= 0 && baseDepth > maxDepth) {
			return {
				code: "MAX_TLV_DEPTH_EXCEEDED",
				message: "code nesting depth " + baseDepth + " exceeds maxTlvDepth " + maxDepth,
				offset: baseOffset
			};
		}
		while (pc < len) {
			var opPc = pc;
			validOpStarts.set(opPc, true);
			var op = code.get(pc);
			if (!BbcWriter.isCanonicalOpcode(op)) {
				return {
					code: "INVALID_OPCODE",
					message: "non-canonical opcode 0x" + StringTools.hex(op, 2) + " (allowed 0x01..0x2E)",
					offset: baseOffset + opPc
				};
			}
			pc = pc + 1;
			if (op == BbcWriter.OP_CONST_UNIT || op == BbcWriter.OP_INDEX_GET || op == BbcWriter.OP_INDEX_SET
				|| op == BbcWriter.OP_RETURN_EXPR || op == BbcWriter.OP_PANIC) {
				// 0 operand bytes
			} else if (op == BbcWriter.OP_CONST_BOOL) {
				if (pc + 1 > len) return {code: "TRUNCATED_OPCODE", message: "const_bool operand truncated", offset: baseOffset + opPc};
				var bv = code.get(pc);
				if (bv > 1) {
					return {code: "INVALID_BOOL_CONST", message: "const_bool byte must be 0 or 1, got " + bv, offset: baseOffset + pc};
				}
				pc = pc + 1;
			} else if (op == BbcWriter.OP_CONST_DECIMAL128) {
				if (pc + 1 > len) return {code: "TRUNCATED_OPCODE", message: "const_decimal128 tag truncated", offset: baseOffset + opPc};
				var tag = code.get(pc);
				pc = pc + 1;
				if (tag == BbcWriter.DEC128_TAG_BID128) {
					if (pc + 16 > len) return {code: "TRUNCATED_OPCODE", message: "const_decimal128 BID128 truncated", offset: baseOffset + opPc};
					var b14 = code.get(pc + 14);
					var b15 = code.get(pc + 15);
					var biasedExp = ((b14 >>> 1) & 0x7F) | ((b15 & 0x7F) << 7);
					if (biasedExp > 12287) {
						return {code: "INVALID_DECIMAL_CONST", message: "const_decimal128 BID128 biasedExp out of range: " + biasedExp, offset: baseOffset + opPc};
					}
					pc = pc + 16;
				} else if (tag == BbcWriter.DEC128_TAG_POOL_STR) {
					if (pc + 4 > len) return {code: "TRUNCATED_OPCODE", message: "const_decimal128 pool idx truncated", offset: baseOffset + opPc};
					if (bodyConsts != null) {
						var dIdx = readU32LE(code, pc);
						if (isU32HighBitSet(code, pc) || dIdx < 0 || dIdx >= bodyConsts.length) {
							return {code: "BODY_CONST_INDEX_OOB", message: "const_decimal128 index out of BODY.ConstPool bounds: " + dIdx, offset: baseOffset + pc};
						}
						if (bodyConsts[dIdx].kind != BbcWriter.CONST_DECIMAL128) {
							return {code: "BODY_CONST_KIND_MISMATCH", message: "const_decimal128 index points to non-decimal BODY.ConstPool entry", offset: baseOffset + pc};
						}
						var decData = bodyConsts[dIdx].data;
						var decStr = decData.getString(0, decData.length);
						if (!isValidDecimalLiteral(decStr)) {
							return {code: "INVALID_DECIMAL_CONST", message: "const_decimal128 BODY.ConstPool entry is not a valid decimal literal: " + decStr, offset: baseOffset + pc};
						}
					}
					pc = pc + 4;
				} else {
					return {code: "INVALID_DECIMAL_TAG", message: "const_decimal128 tag must be 1 or 2, got " + tag, offset: baseOffset + opPc + 1};
				}
			} else if (op == BbcWriter.OP_CONST_I64 || op == BbcWriter.OP_CONST_F64) {
				if (pc + 8 > len) return {code: "TRUNCATED_OPCODE", message: BbcWriter.opcodeName(op) + " operand truncated", offset: baseOffset + opPc};
				pc = pc + 8;
			} else if (op == BbcWriter.OP_UNOP) {
				if (pc + 1 > len) return {code: "TRUNCATED_OPCODE", message: "unop operand truncated", offset: baseOffset + opPc};
				var uKind = code.get(pc);
				if (uKind > BbcWriter.UNOP_BIT_NOT) {
					return {code: "INVALID_UNOP_KIND", message: "unop kind must be 0..2, got " + uKind, offset: baseOffset + pc};
				}
				pc = pc + 1;
			} else if (op == BbcWriter.OP_BINOP) {
				if (pc + 1 > len) return {code: "TRUNCATED_OPCODE", message: "binop operand truncated", offset: baseOffset + opPc};
				var bOpKind = code.get(pc);
				if (bOpKind > BbcWriter.BINOP_IS) {
					return {code: "INVALID_BINOP_KIND", message: "binop kind must be 0..22, got " + bOpKind, offset: baseOffset + pc};
				}
				pc = pc + 1;
			} else if (op == BbcWriter.OP_CAST_NUMERIC) {
				if (pc + 1 > len) return {code: "TRUNCATED_OPCODE", message: "cast_numeric operand truncated", offset: baseOffset + opPc};
				var cKind = code.get(pc);
				if (cKind > BbcWriter.CAST_MAX) {
					return {code: "INVALID_CAST_KIND", message: "cast_numeric kind must be 0.." + BbcWriter.CAST_MAX + ", got " + cKind, offset: baseOffset + pc};
				}
				pc = pc + 1;
			} else if (op == BbcWriter.OP_FAULT_BOUNDARY) {
				if (pc + 1 > len) return {code: "TRUNCATED_OPCODE", message: "fault_boundary operand truncated", offset: baseOffset + opPc};
				var fKind = code.get(pc);
				if (fKind > BbcWriter.FAULT_THROW) {
					return {code: "INVALID_FAULT_BOUNDARY", message: "fault_boundary flag must be 0..2, got " + fKind, offset: baseOffset + pc};
				}
				if (fKind == BbcWriter.FAULT_ENTER) {
					faultDepth = faultDepth + 1;
					var curDepth = baseDepth + faultDepth;
					if (maxDepth >= 0 && curDepth > maxDepth) {
						return {
							code: "MAX_TLV_DEPTH_EXCEEDED",
							message: "fault_boundary nesting depth " + curDepth + " exceeds maxTlvDepth " + maxDepth,
							offset: baseOffset + opPc
						};
					}
				} else if (fKind == BbcWriter.FAULT_EXIT) {
					if (faultDepth == 0) {
						return {
							code: "UNBALANCED_FAULT_BOUNDARY",
							message: "fault_boundary exit without matching enter",
							offset: baseOffset + opPc
						};
					}
					faultDepth = faultDepth - 1;
				}
				pc = pc + 1;
			} else if (op == BbcWriter.OP_CONST_STRING || op == BbcWriter.OP_CONST_BYTES) {
				if (pc + 4 > len) return {code: "TRUNCATED_OPCODE", message: BbcWriter.opcodeName(op) + " operand truncated", offset: baseOffset + opPc};
				if (bodyConsts != null) {
					var cIdx = readU32LE(code, pc);
					if (isU32HighBitSet(code, pc) || cIdx < 0 || cIdx >= bodyConsts.length) {
						return {code: "BODY_CONST_INDEX_OOB", message: BbcWriter.opcodeName(op) + " index out of BODY.ConstPool bounds: " + cIdx, offset: baseOffset + pc};
					}
					if (op == BbcWriter.OP_CONST_STRING && bodyConsts[cIdx].kind != BbcWriter.CONST_STRING) {
						return {code: "BODY_CONST_KIND_MISMATCH", message: "const_string index points to non-string BODY.ConstPool entry", offset: baseOffset + pc};
					}
					if (op == BbcWriter.OP_CONST_BYTES && bodyConsts[cIdx].kind != BbcWriter.CONST_BYTES) {
						return {code: "BODY_CONST_KIND_MISMATCH", message: "const_bytes index points to non-bytes BODY.ConstPool entry", offset: baseOffset + pc};
					}
				}
				pc = pc + 4;
			} else if (op == BbcWriter.OP_LOCAL_GET || op == BbcWriter.OP_LOCAL_LET || op == BbcWriter.OP_LOCAL_SET
				|| op == BbcWriter.OP_DROP_LOCAL || op == BbcWriter.OP_MOVE_LOCAL) {
				if (pc + 4 > len) return {code: "TRUNCATED_OPCODE", message: BbcWriter.opcodeName(op) + " operand truncated", offset: baseOffset + opPc};
				if (localCount >= 0) {
					var slot = readU32LE(code, pc);
					if (isU32HighBitSet(code, pc) || slot < 0 || slot >= localCount) {
						return {code: "LOCAL_SLOT_OOB", message: BbcWriter.opcodeName(op) + " local slot out of bounds: " + slot + " (localCount=" + localCount + ")", offset: baseOffset + pc};
					}
				}
				pc = pc + 4;
			} else if (op == BbcWriter.OP_CONST_I32 || op == BbcWriter.OP_CONST_F32
				|| op == BbcWriter.OP_BLOCK || op == BbcWriter.OP_WHILE_LOOP || op == BbcWriter.OP_SWITCH_SCALAR
				|| op == BbcWriter.OP_OPTION_NONE || op == BbcWriter.OP_OPTION_SOME
				|| op == BbcWriter.OP_RESULT_OK || op == BbcWriter.OP_RESULT_ERR
				|| op == BbcWriter.OP_MATCH_VARIANT || op == BbcWriter.OP_BREAK || op == BbcWriter.OP_CONTINUE
				|| op == BbcWriter.OP_ENUM_NEW
				|| op == BbcWriter.OP_TUPLE_GET || op == BbcWriter.OP_MAP_NEW
				|| op == BbcWriter.OP_DYN_BOX || op == BbcWriter.OP_SLICE_VIEW) {
				if (pc + 4 > len) return {code: "TRUNCATED_OPCODE", message: BbcWriter.opcodeName(op) + " operand truncated", offset: baseOffset + opPc};
				pc = pc + 4;
			} else if (op == BbcWriter.OP_ARRAY_NEW) {
				if (pc + 5 > len) return {code: "TRUNCATED_OPCODE", message: "array_new operand truncated", offset: baseOffset + opPc};
				var collKind = code.get(pc);
				if (collKind > BbcWriter.COLL_SET) {
					return {code: "INVALID_COLL_KIND", message: "array_new collKind must be 0..2, got " + collKind, offset: baseOffset + pc};
				}
				pc = pc + 5;
			} else if (op == BbcWriter.OP_IF_EXPR) {
				if (pc + 5 > len) return {code: "TRUNCATED_OPCODE", message: "if_expr operand truncated", offset: baseOffset + opPc};
				var bKind = code.get(pc);
				if (bKind > BbcWriter.IF_JUMP) {
					return {code: "INVALID_BRANCH_KIND", message: "if_expr branchKind must be 0..2, got " + bKind, offset: baseOffset + pc};
				}
				var target = readU32LE(code, pc + 1);
				if (isU32HighBitSet(code, pc + 1) || target < 0 || target > len) {
					return {code: "INVALID_JUMP_TARGET", message: "if_expr jump target out of bounds: " + target + " (len=" + len + ")", offset: baseOffset + pc + 1};
				}
				jumpTargets.push({target: target, offset: baseOffset + pc + 1});
				pc = pc + 5;
			} else if (op == BbcWriter.OP_LAMBDA) {
				if (pc + 5 > len) return {code: "TRUNCATED_OPCODE", message: "lambda operand truncated", offset: baseOffset + opPc};
				var lKind = code.get(pc);
				if (lKind > BbcWriter.LAMBDA_CLOSURE) {
					return {code: "INVALID_LAMBDA_KIND", message: "lambda kind must be 0 or 1, got " + lKind, offset: baseOffset + pc};
				}
				var lamVal = readU32LE(code, pc + 1);
				if (lKind == BbcWriter.LAMBDA_FN_REF) {
					if (isU32HighBitSet(code, pc + 1) || lamVal < 0) {
						return {code: "LAMBDA_FN_INDEX_OOB", message: "lambda fnIdx invalid: " + lamVal, offset: baseOffset + pc + 1};
					}
					if (fnCount >= 0 && lamVal >= fnCount) {
						return {code: "LAMBDA_FN_INDEX_OOB", message: "lambda fnIdx out of bounds: " + lamVal + " (fnCount=" + fnCount + ")", offset: baseOffset + pc + 1};
					}
				} else {
					if (isU32HighBitSet(code, pc + 1) || lamVal < 0 || lamVal > VmSlabHeap.MAX_CHILD_REFS_U16) {
						return {code: "INVALID_LAMBDA_CAPTURE_COUNT", message: "lambda closure captureCount invalid: " + lamVal, offset: baseOffset + pc + 1};
					}
				}
				pc = pc + 5;
			} else if (op == BbcWriter.OP_FIELD_GET || op == BbcWriter.OP_FIELD_SET || op == BbcWriter.OP_INTERFACE_CALL) {
				if (pc + 8 > len) return {code: "TRUNCATED_OPCODE", message: BbcWriter.opcodeName(op) + " operand truncated", offset: baseOffset + opPc};
				if (op == BbcWriter.OP_FIELD_GET || op == BbcWriter.OP_FIELD_SET) {
					if (poolStrings != null) {
						var fieldPoolIdx = readU32LE(code, pc);
						if (isU32HighBitSet(code, pc) || fieldPoolIdx < 0 || fieldPoolIdx >= poolStrings.length) {
							return {code: "POOL_INDEX_OOB", message: BbcWriter.opcodeName(op) + " field name index out of POOL bounds: " + fieldPoolIdx, offset: baseOffset + pc};
						}
					}
					if (bodyConsts != null) {
						var fieldBodyConstIdx = readU32LE(code, pc + 4);
						if (isU32HighBitSet(code, pc + 4) || fieldBodyConstIdx < 0 || fieldBodyConstIdx >= bodyConsts.length) {
							return {code: "BODY_CONST_INDEX_OOB", message: BbcWriter.opcodeName(op) + " field name index out of BODY.ConstPool bounds: " + fieldBodyConstIdx, offset: baseOffset + pc + 4};
						}
						if (bodyConsts[fieldBodyConstIdx].kind != BbcWriter.CONST_STRING) {
							return {code: "BODY_CONST_KIND_MISMATCH", message: BbcWriter.opcodeName(op) + " field name index points to non-string BODY.ConstPool entry", offset: baseOffset + pc + 4};
						}
					}
				} else {
					var ifaceIdx = readU32LE(code, pc);
					var methodIdx = readU32LE(code, pc + 4);
					if (isU32HighBitSet(code, pc) || ifaceIdx < 0) {
						return {code: "INTERFACE_CALL_INDEX_OOB", message: "interface_call ifaceIdx invalid: " + ifaceIdx, offset: baseOffset + pc};
					}
					if (isU32HighBitSet(code, pc + 4) || methodIdx < 0) {
						return {code: "INTERFACE_CALL_METHOD_OOB", message: "interface_call methodIdx invalid: " + methodIdx, offset: baseOffset + pc + 4};
					}
					if (ifaceCount >= 0 && ifaceIdx >= ifaceCount) {
						return {code: "INTERFACE_CALL_INDEX_OOB", message: "interface_call ifaceIdx out of bounds: " + ifaceIdx + " (ifaceCount=" + ifaceCount + ")", offset: baseOffset + pc};
					}
					if (ifaceMethodCount >= 0 && methodIdx >= ifaceMethodCount) {
						return {code: "INTERFACE_CALL_METHOD_OOB", message: "interface_call methodIdx out of bounds: " + methodIdx + " (ifaceMethodCount=" + ifaceMethodCount + ")", offset: baseOffset + pc + 4};
					}
				}
				pc = pc + 8;
			} else if (op == BbcWriter.OP_CALL) {
				if (pc + 9 > len) return {code: "TRUNCATED_OPCODE", message: "call operand truncated", offset: baseOffset + opPc};
				var callKind = code.get(pc);
				if (callKind > BbcWriter.CALL_TAIL) {
					return {code: "INVALID_CALL_KIND", message: "call callKind must be 0..3, got " + callKind, offset: baseOffset + pc};
				}
				if (isU32HighBitSet(code, pc + 1) || isU32HighBitSet(code, pc + 5)) {
					return {code: "INVALID_CALL_OPERAND", message: "call operand reserved high bit set", offset: baseOffset + pc + 1};
				}
				var callAux = readU32LE(code, pc + 5);
				if (callKind != BbcWriter.CALL_HOST && callAux != 0) {
					return {code: "INVALID_CALL_OPERAND", message: "call aux operand must be 0 for callKind " + callKind + ": " + callAux, offset: baseOffset + pc + 5};
				}
				pc = pc + 9;
			} else if (op == BbcWriter.OP_RECORD_NEW || op == BbcWriter.OP_TUPLE_NEW) {
				if (pc + 4 > len) return {code: "TRUNCATED_OPCODE", message: BbcWriter.opcodeName(op) + " count truncated", offset: baseOffset + opPc};
				var fCount = readU32LE(code, pc);
				pc = pc + 4;
				var maxFields = (len - pc) >>> 2;
				if (fCount < 0 || fCount > maxFields) {
					return {code: "TRUNCATED_OPCODE", message: BbcWriter.opcodeName(op) + " field indices truncated", offset: baseOffset + opPc};
				}
				if (poolStrings != null) {
					var fi = 0;
					while (fi < fCount) {
						var fPos = pc + fi * 4;
						var fPoolIdx = readU32LE(code, fPos);
						if (isU32HighBitSet(code, fPos) || fPoolIdx < 0 || fPoolIdx >= poolStrings.length) {
							return {code: "POOL_INDEX_OOB", message: BbcWriter.opcodeName(op) + " field name index out of POOL bounds: " + fPoolIdx, offset: baseOffset + fPos};
						}
						fi = fi + 1;
					}
				}
				pc = pc + fCount * 4;
			}
		}
		var ji = 0;
		while (ji < jumpTargets.length) {
			var jt = jumpTargets[ji];
			if (jt.target != len && !validOpStarts.exists(jt.target)) {
				return {
					code: "INVALID_JUMP_TARGET",
					message: "if_expr jump target " + jt.target + " does not land on an instruction boundary",
					offset: jt.offset
				};
			}
			ji = ji + 1;
		}
		if (faultDepth != 0) {
			return {
				code: "UNBALANCED_FAULT_BOUNDARY",
				message: "unclosed fault_boundary enter count: " + faultDepth,
				offset: baseOffset + len
			};
		}
		return null;
	}

	public static function read(bytes:Bytes):Result<BbcModule, BbcError> {
		return readWithOptions(bytes, defaultLoadOptions());
	}

	public static function readWithOptions(bytes:Bytes, opts:BbcLoadOptions):Result<BbcModule, BbcError> {
		var res = decodeWithOptions(bytes, opts);
		var dm:Null<BbcDecodedModule> = null;
		var err:Null<BbcError> = null;
		switch (res) {
			case Err(e):
				err = e;
			case Ok(m):
				dm = m;
		}
		if (err != null) {
			return Err(err);
		}
		if (dm == null) {
			return Err({code: "INTERNAL_ERROR", message: "null decoded module", offset: 0});
		}
		return Ok(decodedToBbcModule(dm));
	}

	static function decodedToBbcModule(dm:BbcDecodedModule):BbcModule {
		var fns:Array<BbcFnSummary> = [];
		var fi = 0;
		while (fi < dm.functions.length) {
			var df = dm.functions[fi];
			var s:BbcFnSummary = {
				fnIdx: df.fnIdx,
				localCount: df.localCount,
				inoutMask: df.inoutMask,
				codeLength: df.code.length
			};
			fns.push(s);
			fi = fi + 1;
		}
		var mod:BbcModule = {
			formatVersion: dm.formatVersion,
			flags: dm.flags,
			sectionCount: dm.sectionCount,
			sections: dm.sections,
			moduleNameIdx: dm.moduleNameIdx,
			moduleName: dm.moduleName,
			decls: dm.metaDecls,
			poolStrings: dm.poolStrings,
			poolSigs: dm.poolSigs,
			bodyConstCount: dm.bodyConsts.length,
			functions: fns,
			hasSmap: dm.hasSmap,
			smapFile: dm.smapFile,
			smapEntryCount: dm.smapEntryCount,
			dataTableCount: dm.dataTableCount,
			signatureHash: dm.signatureHash,
			bodyHash: dm.bodyHash,
			contentHash: dm.contentHash
		};
		return mod;
	}

	public static function decode(bytes:Bytes):Result<BbcDecodedModule, BbcError> {
		return decodeWithOptions(bytes, defaultLoadOptions());
	}

	public static function decodeWithOptions(bytes:Bytes, opts:BbcLoadOptions):Result<BbcDecodedModule, BbcError> {
		if (bytes == null || bytes.length < BbcWriter.HEADER_SIZE) {
			return mkErr("TRUNCATED_HEADER", "file shorter than 12-byte BBBC header", 0);
		}
		if ((bytes.length & 3) != 0) {
			return mkErr("FILE_UNALIGNED", "file length must be a multiple of 4 bytes", bytes.length);
		}
		var maxSections = opts.maxSections;
		var maxTlvNodes = opts.maxTlvNodes;
		var maxTlvDepth = opts.maxTlvDepth;
		var maxCodeBytes = opts.maxCodeBytes;
		if (maxSections < 1) {
			return mkErr("INVALID_LOAD_OPTIONS", "maxSections must be >= 1", 0);
		}
		if (maxTlvNodes < 1) {
			return mkErr("INVALID_LOAD_OPTIONS", "maxTlvNodes must be >= 1", 0);
		}
		if (maxTlvDepth < 1) {
			return mkErr("INVALID_LOAD_OPTIONS", "maxTlvDepth must be >= 1", 0);
		}
		if (maxCodeBytes < 1) {
			return mkErr("INVALID_LOAD_OPTIONS", "maxCodeBytes must be >= 1", 0);
		}
		var tlvNodeCount = 0;

		// 1. Header validation
		if (bytes.get(0) != BbcWriter.MAGIC_0
			|| bytes.get(1) != BbcWriter.MAGIC_1
			|| bytes.get(2) != BbcWriter.MAGIC_2
			|| bytes.get(3) != BbcWriter.MAGIC_3) {
			return mkErr("BAD_MAGIC", "expected ASCII BBBC magic at offset 0", 0);
		}

		var formatVersion = readU16LE(bytes, 4);
		if (formatVersion != BbcWriter.FORMAT_VERSION) {
			return mkErr("BAD_VERSION", "unsupported formatVersion " + formatVersion + ", expected 1", 4);
		}

		var flags = readU16LE(bytes, 6);
		if ((flags & ~0x0003) != 0) {
			return mkErr("BAD_HEADER_FLAGS", "reserved header flag bits 2..15 must be 0", 6);
		}
		var isUntrusted = ((flags & BbcWriter.FLAG_UNTRUSTED_PLUGIN) != 0) || opts.untrusted;

		var sectionCount = readU16LE(bytes, 8);
		if (sectionCount < 3) {
			return mkErr("TOO_FEW_SECTIONS", "sectionCount must be >= 3, got " + sectionCount, 8);
		}
		if (sectionCount > maxSections) {
			return mkErr("TOO_MANY_SECTIONS", "sectionCount " + sectionCount + " exceeds maxSections " + maxSections, 8);
		}

		var headerReserved = readU16LE(bytes, 10);
		if (headerReserved != 0) {
			return mkErr("BAD_HEADER_RESERVED", "header reserved u16 must be 0", 10);
		}

		// 2. Section Directory validation
		var dirEnd = BbcWriter.HEADER_SIZE + BbcWriter.DIR_ENTRY_SIZE * sectionCount;
		if (bytes.length < dirEnd) {
			return mkErr("TRUNCATED_DIR", "file shorter than section directory (" + dirEnd + " bytes)", BbcWriter.HEADER_SIZE);
		}

		var sections:Array<BbcSectionEntry> = [];
		var seenIds = new HashMap<Int, Bool>();
		var prevEnd = dirEnd;
		var metaEntry:Null<BbcSectionEntry> = null;
		var poolEntry:Null<BbcSectionEntry> = null;
		var bodyEntry:Null<BbcSectionEntry> = null;
		var smapEntry:Null<BbcSectionEntry> = null;
		var dataEntry:Null<BbcSectionEntry> = null;

		var i = 0;
		while (i < sectionCount) {
			var ePos = BbcWriter.HEADER_SIZE + i * BbcWriter.DIR_ENTRY_SIZE;
			var secId = readU16LE(bytes, ePos);
			var secFlags = readU16LE(bytes, ePos + 2);
			var secOffset = readU32LE(bytes, ePos + 4);
			var secLength = readU32LE(bytes, ePos + 8);
			var secReserved = readU32LE(bytes, ePos + 12);

			if ((secFlags & ~BbcWriter.SEC_FLAG_OPTIONAL) != 0) {
				return mkErr("BAD_SECTION_FLAGS", "reserved sectionFlags bits 1..15 must be 0", ePos + 2);
			}
			if (secReserved != 0) {
				return mkErr("BAD_SECTION_RESERVED", "section reserved u32 must be 0", ePos + 12);
			}
			if (seenIds.exists(secId)) {
				return mkErr("DUPLICATE_SECTION_ID", "duplicate sectionId " + secId, ePos);
			}
			seenIds.set(secId, true);

			if (secOffset < 0 || secLength < 0 || isU32HighBitSet(bytes, ePos + 4) || isU32HighBitSet(bytes, ePos + 8)) {
				return mkErr("SECTION_OOB", "section offset/length out of range", ePos + 4);
			}
			if (secOffset < dirEnd) {
				return mkErr("SECTION_BEFORE_DIR_END", "section offset before end of directory", ePos + 4);
			}
			if ((secOffset & 3) != 0) {
				return mkErr("SECTION_UNALIGNED", "section offset is not 4-byte aligned", ePos + 4);
			}
			if (i > 0 && secOffset <= sections[i - 1].offset) {
				return mkErr("SECTION_ORDER", "section offsets must be strictly ascending", ePos + 4);
			}
			if (secOffset < prevEnd) {
				return mkErr("SECTION_OVERLAP", "section overlaps previous section", ePos + 4);
			}
			if (secOffset > bytes.length || secLength > bytes.length - secOffset) {
				return mkErr("SECTION_OOB", "section extends past end of file", ePos + 8);
			}

			var padPos = prevEnd;
			while (padPos < secOffset) {
				if (bytes.get(padPos) != 0) {
					return mkErr("NONZERO_PADDING", "inter-section padding byte must be 0", padPos);
				}
				padPos = padPos + 1;
			}

			var entry:BbcSectionEntry = {
				sectionId: secId,
				sectionFlags: secFlags,
				offset: secOffset,
				length: secLength,
				reserved: secReserved
			};
			sections.push(entry);
			prevEnd = secOffset + secLength;

			if (secId == BbcWriter.SEC_META) {
				metaEntry = entry;
			} else if (secId == BbcWriter.SEC_POOL) {
				poolEntry = entry;
			} else if (secId == BbcWriter.SEC_BODY) {
				bodyEntry = entry;
			} else if (secId == BbcWriter.SEC_SMAP) {
				smapEntry = entry;
			} else if (secId == BbcWriter.SEC_DATA) {
				dataEntry = entry;
			} else {
				if (secId < 0x0100) {
					return mkErr("UNKNOWN_RESERVED_SECTION_ID", "unknown sectionId in reserved range 0x0000..0x00FF: 0x" + StringTools.hex(secId, 4), ePos);
				}
				if ((secFlags & BbcWriter.SEC_FLAG_OPTIONAL) == 0) {
					return mkErr("UNKNOWN_REQUIRED_SECTION", "unknown required sectionId " + secId, ePos);
				}
			}
			i = i + 1;
		}

		var finalAlignedEnd = BbcWriter.align4(prevEnd);
		if (finalAlignedEnd != bytes.length) {
			return mkErr("TRAILING_BYTES", "unexpected trailing bytes after final aligned section", prevEnd);
		}
		var trailPos = prevEnd;
		while (trailPos < bytes.length) {
			if (bytes.get(trailPos) != 0) {
				return mkErr("NONZERO_PADDING", "trailing alignment padding byte must be 0", trailPos);
			}
			trailPos = trailPos + 1;
		}

		if (metaEntry == null || poolEntry == null || bodyEntry == null) {
			return mkErr("MISSING_MANDATORY_SECTION", "META, POOL, and BODY sections are mandatory", 0);
		}
		if (((flags & BbcWriter.FLAG_HAS_DEBUG_SMAP) != 0) != (smapEntry != null)) {
			return mkErr("SMAP_FLAG_MISMATCH", "header FLAG_HAS_DEBUG_SMAP does not match SEC_SMAP presence", 0);
		}

		var metaBytes = bytes.sub(metaEntry.offset, metaEntry.length);
		var poolBytes = bytes.sub(poolEntry.offset, poolEntry.length);
		var bodyBytes = bytes.sub(bodyEntry.offset, bodyEntry.length);

		// 3. Decode POOL (0x0002)
		var pCur = 0;
		if (poolBytes.length < 4) {
			return mkErr("POOL_TRUNCATED", "POOL missing stringCount", poolEntry.offset);
		}
		var strCount = readU32LE(poolBytes, pCur);
		if (strCount < 0 || isU32HighBitSet(poolBytes, pCur)) {
			return mkErr("POOL_BAD_COUNT", "POOL stringCount out of range", poolEntry.offset);
		}
		pCur = pCur + 4;
		if (strCount > maxTlvNodes - tlvNodeCount) {
			return mkErr("MAX_TLV_NODES_EXCEEDED", "POOL stringCount exceeds maxTlvNodes " + maxTlvNodes, poolEntry.offset);
		}
		tlvNodeCount = tlvNodeCount + strCount;
		var poolStrings:Array<String> = [];
		i = 0;
		while (i < strCount) {
			if (pCur + 4 > poolBytes.length) {
				return mkErr("POOL_TRUNCATED", "POOL string length truncated", poolEntry.offset + pCur);
			}
			var sLen = readU32LE(poolBytes, pCur);
			if (sLen < 0 || isU32HighBitSet(poolBytes, pCur) || sLen > poolBytes.length - (pCur + 4)) {
				return mkErr("POOL_OOB", "POOL string exceeds section bounds", poolEntry.offset + pCur);
			}
			pCur = pCur + 4;
			var badPoolUtf8 = validateUtf8(poolBytes, pCur, sLen);
			if (badPoolUtf8 >= 0) {
				return mkErr("INVALID_UTF8", "invalid UTF-8 byte sequence in POOL string", poolEntry.offset + pCur + badPoolUtf8);
			}
			var ps = poolBytes.getString(pCur, sLen);
			if (isForbiddenIdentifier(ps)) {
				return mkErr("FORBIDDEN_IDENTIFIER", "forbidden prototype-pollution identifier in POOL: " + ps, poolEntry.offset + pCur);
			}
			poolStrings.push(ps);
			pCur = pCur + sLen;
			i = i + 1;
		}
		if (pCur + 4 > poolBytes.length) {
			return mkErr("POOL_TRUNCATED", "POOL missing sigCount", poolEntry.offset + pCur);
		}
		var sigCount = readU32LE(poolBytes, pCur);
		if (sigCount < 0 || isU32HighBitSet(poolBytes, pCur)) {
			return mkErr("POOL_BAD_COUNT", "POOL sigCount out of range", poolEntry.offset + pCur);
		}
		pCur = pCur + 4;
		if (sigCount > maxTlvNodes - tlvNodeCount) {
			return mkErr("MAX_TLV_NODES_EXCEEDED", "POOL sigCount exceeds maxTlvNodes " + maxTlvNodes, poolEntry.offset + pCur);
		}
		tlvNodeCount = tlvNodeCount + sigCount;
		var poolSigs:Array<BbcSigInfo> = [];
		i = 0;
		while (i < sigCount) {
			if (pCur + 9 > poolBytes.length) {
				return mkErr("POOL_TRUNCATED", "POOL sig descriptor truncated", poolEntry.offset + pCur);
			}
			var sKind = poolBytes.get(pCur);
			if (sKind < BbcWriter.SIG_TYPE || sKind > BbcWriter.SIG_FN) {
				return mkErr("POOL_INVALID_SIG_KIND", "POOL sig kind must be SIG_TYPE(1)..SIG_FN(3), got " + sKind, poolEntry.offset + pCur);
			}
			var sNameIdx = readU32LE(poolBytes, pCur + 1);
			var sDetailIdx = readU32LE(poolBytes, pCur + 5);
			var nameHigh = isU32HighBitSet(poolBytes, pCur + 1);
			var detailHigh = isU32HighBitSet(poolBytes, pCur + 5);
			pCur = pCur + 9;
			if (sNameIdx < 0 || nameHigh || sNameIdx >= poolStrings.length) {
				return mkErr("POOL_INDEX_OOB", "POOL sig nameIdx out of bounds", poolEntry.offset + pCur);
			}
			if (sDetailIdx < 0 || detailHigh || sDetailIdx >= poolStrings.length) {
				return mkErr("POOL_INDEX_OOB", "POOL sig detailIdx out of bounds", poolEntry.offset + pCur);
			}
			poolSigs.push({
				kind: sKind,
				nameIdx: sNameIdx,
				detailIdx: sDetailIdx
			});
			i = i + 1;
		}
		if (pCur != poolBytes.length) {
			return mkErr("POOL_TRAILING", "unexpected trailing bytes in POOL", poolEntry.offset + pCur);
		}

		// 4. Decode META (0x0001)
		var mCur = 0;
		if (metaBytes.length < 8) {
			return mkErr("META_TRUNCATED", "META shorter than 8-byte header", metaEntry.offset);
		}
		var moduleNameIdx = readU32LE(metaBytes, mCur);
		var declCount = readU32LE(metaBytes, mCur + 4);
		var modNameHigh = isU32HighBitSet(metaBytes, mCur);
		var declCountHigh = isU32HighBitSet(metaBytes, mCur + 4);
		mCur = mCur + 8;
		if (moduleNameIdx < 0 || modNameHigh || moduleNameIdx >= poolStrings.length) {
			return mkErr("META_INDEX_OOB", "META moduleNameIdx out of bounds", metaEntry.offset);
		}
		if (declCount < 0 || declCountHigh) {
			return mkErr("META_BAD_COUNT", "META declCount out of range", metaEntry.offset + 4);
		}
		if (declCount > maxTlvNodes - tlvNodeCount) {
			return mkErr("MAX_TLV_NODES_EXCEEDED", "META declCount exceeds maxTlvNodes " + maxTlvNodes, metaEntry.offset + 4);
		}
		tlvNodeCount = tlvNodeCount + declCount;
		var decls:Array<BbcMetaDeclInfo> = [];
		i = 0;
		while (i < declCount) {
			if (mCur + 12 > metaBytes.length) {
				return mkErr("META_TRUNCATED", "META decl entry truncated", metaEntry.offset + mCur);
			}
			var declOrder = readU32LE(metaBytes, mCur);
			var declKind = metaBytes.get(mCur + 4);
			var namePoolIdx = readU32LE(metaBytes, mCur + 5);
			var nameIdxHigh = isU32HighBitSet(metaBytes, mCur + 5);
			var capFlags = readU16LE(metaBytes, mCur + 9);
			var isPubByte = metaBytes.get(mCur + 11);
			if (declOrder < 0 || isU32HighBitSet(metaBytes, mCur)) {
				return mkErr("META_BAD_DECL_ORDER", "META declOrder out of range (bit 31 set)", metaEntry.offset + mCur);
			}
			if (declKind < BbcWriter.DK_FN || declKind > BbcWriter.DK_LET) {
				return mkErr("META_INVALID_DECL_KIND", "META declKind must be DK_FN(1)..DK_LET(21), got " + declKind, metaEntry.offset + mCur + 4);
			}
			var validCapMask = BbcWriter.CAP_EXTERN | BbcWriter.CAP_PURE_HOST | BbcWriter.CAP_WRITES | BbcWriter.CAP_SENDABLE | BbcWriter.CAP_SEALED | BbcWriter.CAP_ASYNC;
			if ((capFlags & ~validCapMask) != 0) {
				return mkErr("META_RESERVED_CAP_FLAG", "META capFlags has reserved bits set: 0x" + StringTools.hex(capFlags, 4), metaEntry.offset + mCur + 9);
			}
			if (isPubByte > 1) {
				return mkErr("META_INVALID_IS_PUB", "META isPub byte must be 0 or 1, got " + isPubByte, metaEntry.offset + mCur + 11);
			}
			mCur = mCur + 12;
			if (namePoolIdx < 0 || nameIdxHigh || namePoolIdx >= poolStrings.length) {
				return mkErr("META_INDEX_OOB", "META namePoolIdx out of bounds", metaEntry.offset + mCur);
			}
			if (isUntrusted && (capFlags & BbcWriter.CAP_PURE_HOST) != 0) {
				return mkErr("UNTRUSTED_PURE_HOST", "untrusted plugin declaration carries CAP_PURE_HOST", metaEntry.offset + mCur);
			}
			decls.push({
				declOrder: declOrder,
				declKind: declKind,
				namePoolIdx: namePoolIdx,
				capFlags: capFlags,
				isPub: isPubByte != 0
			});
			i = i + 1;
		}
		// Decode canonical META trailer: compilerSemanticsHash (16B), typeVmConfigDigest (16B),
		// typeFns table, exportedDataDigests table
		if (mCur + BbcWriter.DIGEST_BYTES * 2 > metaBytes.length) {
			return mkErr("META_TRUNCATED", "META missing compilerSemanticsHash or typeVmConfigDigest", metaEntry.offset + mCur);
		}
		var compilerSemanticsHash = BbcWriter.bytesToHex(metaBytes.sub(mCur, BbcWriter.DIGEST_BYTES), BbcWriter.DIGEST_BYTES);
		mCur = mCur + BbcWriter.DIGEST_BYTES;
		var typeVmConfigDigest = BbcWriter.bytesToHex(metaBytes.sub(mCur, BbcWriter.DIGEST_BYTES), BbcWriter.DIGEST_BYTES);
		mCur = mCur + BbcWriter.DIGEST_BYTES;

		if (mCur + 4 > metaBytes.length) {
			return mkErr("META_TYPEFN_TRUNCATED", "META missing typeFnCount", metaEntry.offset + mCur);
		}
		var typeFnCount = readU32LE(metaBytes, mCur);
		if (typeFnCount < 0 || isU32HighBitSet(metaBytes, mCur)) {
			return mkErr("META_TYPEFN_BAD_COUNT", "META typeFnCount out of range", metaEntry.offset + mCur);
		}
		mCur = mCur + 4;
		if (typeFnCount > maxTlvNodes - tlvNodeCount) {
			return mkErr("MAX_TLV_NODES_EXCEEDED", "META typeFnCount exceeds maxTlvNodes " + maxTlvNodes, metaEntry.offset + mCur - 4);
		}
		tlvNodeCount = tlvNodeCount + typeFnCount;
		var maxTypeFns = (metaBytes.length - mCur) < 23 ? 0 : Std.int((metaBytes.length - mCur) / 23);
		if (typeFnCount > maxTypeFns) {
			return mkErr("META_TYPEFN_TRUNCATED", "META typeFnCount exceeds remaining META bytes", metaEntry.offset + mCur);
		}
		var typeFns:Array<BbcMetaTypeFnInfo> = [];
		var strippedTypeFnCount = 0;
		i = 0;
		while (i < typeFnCount) {
			if (mCur + 23 > metaBytes.length) {
				return mkErr("META_TYPEFN_TRUNCATED", "META typeFn entry truncated", metaEntry.offset + mCur);
			}
			var tfNameIdx = readU32LE(metaBytes, mCur);
			if (tfNameIdx < 0 || isU32HighBitSet(metaBytes, mCur) || tfNameIdx >= poolStrings.length) {
				return mkErr("META_TYPEFN_INDEX_OOB", "META typeFn namePoolIdx out of bounds", metaEntry.offset + mCur);
			}
			var tfDigest = BbcWriter.bytesToHex(metaBytes.sub(mCur + 4, BbcWriter.DIGEST_BYTES), BbcWriter.DIGEST_BYTES);
			var tfExportedByte = metaBytes.get(mCur + 20);
			if (tfExportedByte > 1) {
				return mkErr("META_TYPEFN_BAD_FLAG", "META typeFn isExported must be 0 or 1, got " + tfExportedByte, metaEntry.offset + mCur + 20);
			}
			var tfParamCount = readU16LE(metaBytes, mCur + 21);
			mCur = mCur + 23;
			// Untrusted plugin rule: strip META.typeFns; runtime never executes type functions.
			if (!isUntrusted) {
				typeFns.push({
					namePoolIdx: tfNameIdx,
					name: poolStrings[tfNameIdx],
					irDigest: tfDigest,
					isExported: tfExportedByte != 0,
					paramCount: tfParamCount
				});
			} else {
				strippedTypeFnCount = strippedTypeFnCount + 1;
			}
			i = i + 1;
		}

		if (mCur + 4 > metaBytes.length) {
			return mkErr("META_DATA_DIGEST_TRUNCATED", "META missing exportedDataCount", metaEntry.offset + mCur);
		}
		var exportedDataCount = readU32LE(metaBytes, mCur);
		if (exportedDataCount < 0 || isU32HighBitSet(metaBytes, mCur)) {
			return mkErr("META_DATA_DIGEST_BAD_COUNT", "META exportedDataCount out of range", metaEntry.offset + mCur);
		}
		mCur = mCur + 4;
		if (exportedDataCount > maxTlvNodes - tlvNodeCount) {
			return mkErr("MAX_TLV_NODES_EXCEEDED", "META exportedDataCount exceeds maxTlvNodes " + maxTlvNodes, metaEntry.offset + mCur - 4);
		}
		tlvNodeCount = tlvNodeCount + exportedDataCount;
		var maxDataDigests = (metaBytes.length - mCur) < 20 ? 0 : Std.int((metaBytes.length - mCur) / 20);
		if (exportedDataCount > maxDataDigests) {
			return mkErr("META_DATA_DIGEST_TRUNCATED", "META exportedDataCount exceeds remaining META bytes", metaEntry.offset + mCur);
		}
		var exportedDataDigests:Array<BbcMetaDataDigestInfo> = [];
		i = 0;
		while (i < exportedDataCount) {
			if (mCur + 20 > metaBytes.length) {
				return mkErr("META_DATA_DIGEST_TRUNCATED", "META data digest entry truncated", metaEntry.offset + mCur);
			}
			var ddNameIdx = readU32LE(metaBytes, mCur);
			if (ddNameIdx < 0 || isU32HighBitSet(metaBytes, mCur) || ddNameIdx >= poolStrings.length) {
				return mkErr("META_DATA_DIGEST_INDEX_OOB", "META data digest namePoolIdx out of bounds", metaEntry.offset + mCur);
			}
			var ddDigest = BbcWriter.bytesToHex(metaBytes.sub(mCur + 4, BbcWriter.DIGEST_BYTES), BbcWriter.DIGEST_BYTES);
			mCur = mCur + 20;
			exportedDataDigests.push({
				namePoolIdx: ddNameIdx,
				name: poolStrings[ddNameIdx],
				digest: ddDigest
			});
			i = i + 1;
		}
		if (mCur != metaBytes.length) {
			return mkErr("META_TRAILING", "unexpected trailing bytes in META", metaEntry.offset + mCur);
		}

		// Build fn sig lookup from POOL.sigDescs (SIG_FN entries appear in fnIdx order)
		var fnSigNames:Array<String> = [];
		var fnSigParams:Array<Int> = [];
		var ifaceCount = 0;
		var ifaceMethodCount = 0;
		i = 0;
		while (i < poolSigs.length) {
			var sd = poolSigs[i];
			if (sd.kind == BbcWriter.SIG_FN) {
				fnSigNames.push(poolStrings[sd.nameIdx]);
				fnSigParams.push(countFnParams(poolStrings[sd.detailIdx]));
				ifaceMethodCount = ifaceMethodCount + 1;
			} else if (sd.kind == BbcWriter.SIG_TYPE) {
				var detail = poolStrings[sd.detailIdx];
				if (detail == "interface" || detail == "extern_interface") {
					ifaceCount = ifaceCount + 1;
				}
			}
			i = i + 1;
		}

		// 5. Decode BODY (0x0003)
		var bCur = 0;
		if (bodyBytes.length < 4) {
			return mkErr("BODY_TRUNCATED", "BODY missing constCount", bodyEntry.offset);
		}
		var bodyConstCount = readU32LE(bodyBytes, bCur);
		if (bodyConstCount < 0 || isU32HighBitSet(bodyBytes, bCur)) {
			return mkErr("BODY_BAD_COUNT", "BODY constCount out of range", bodyEntry.offset);
		}
		bCur = bCur + 4;
		if (bodyConstCount > maxTlvNodes - tlvNodeCount) {
			return mkErr("MAX_TLV_NODES_EXCEEDED", "BODY constCount exceeds maxTlvNodes " + maxTlvNodes, bodyEntry.offset);
		}
		tlvNodeCount = tlvNodeCount + bodyConstCount;
		var bodyConsts:Array<BbcDecodedConst> = [];
		i = 0;
		while (i < bodyConstCount) {
			if (bCur + 5 > bodyBytes.length) {
				return mkErr("BODY_TRUNCATED", "BODY const entry truncated", bodyEntry.offset + bCur);
			}
			var cKind = bodyBytes.get(bCur);
			if (cKind < BbcWriter.CONST_STRING || cKind > BbcWriter.CONST_BYTES) {
				return mkErr("BODY_BAD_CONST_KIND", "BODY const kind must be in 1..3, got " + cKind, bodyEntry.offset + bCur);
			}
			var cLen = readU32LE(bodyBytes, bCur + 1);
			if (cLen < 0 || isU32HighBitSet(bodyBytes, bCur + 1) || cLen > bodyBytes.length - (bCur + 5)) {
				return mkErr("BODY_OOB", "BODY const exceeds section bounds", bodyEntry.offset + bCur);
			}
			bCur = bCur + 5;
			if (cKind == BbcWriter.CONST_STRING || cKind == BbcWriter.CONST_DECIMAL128) {
				var badConstUtf8 = validateUtf8(bodyBytes, bCur, cLen);
				if (badConstUtf8 >= 0) {
					return mkErr("INVALID_UTF8", "invalid UTF-8 byte sequence in BODY.ConstPool entry", bodyEntry.offset + bCur + badConstUtf8);
				}
			}
			bodyConsts.push({
				kind: cKind,
				data: bodyBytes.sub(bCur, cLen)
			});
			bCur = bCur + cLen;
			i = i + 1;
		}
		if (bCur + 4 > bodyBytes.length) {
			return mkErr("BODY_TRUNCATED", "BODY missing fnCount", bodyEntry.offset + bCur);
		}
		var fnCount = readU32LE(bodyBytes, bCur);
		if (fnCount < 0 || isU32HighBitSet(bodyBytes, bCur)) {
			return mkErr("BODY_BAD_COUNT", "BODY fnCount out of range", bodyEntry.offset + bCur);
		}
		bCur = bCur + 4;
		if (fnCount > maxTlvNodes - tlvNodeCount) {
			return mkErr("MAX_TLV_NODES_EXCEEDED", "BODY fnCount exceeds maxTlvNodes " + maxTlvNodes, bodyEntry.offset + bCur);
		}
		tlvNodeCount = tlvNodeCount + fnCount;
		var totalCodeBytes = 0;
		var functions:Array<BbcDecodedFn> = [];
		var seenFnIdx = new Map<Int, Bool>();
		i = 0;
		while (i < fnCount) {
			if (bCur + 16 > bodyBytes.length) {
				return mkErr("BODY_TRUNCATED", "BODY fn header truncated", bodyEntry.offset + bCur);
			}
			var fnIdx = readU32LE(bodyBytes, bCur);
			var localCount = readU32LE(bodyBytes, bCur + 4);
			var inoutMask = readU32LE(bodyBytes, bCur + 8);
			var codeLen = readU32LE(bodyBytes, bCur + 12);
			if (fnIdx < 0 || isU32HighBitSet(bodyBytes, bCur)) {
				return mkErr("BODY_BAD_FN_INDEX", "BODY fnIdx out of range (bit 31 set)", bodyEntry.offset + bCur);
			}
			if (seenFnIdx.exists(fnIdx)) {
				return mkErr("BODY_DUPLICATE_FN_INDEX", "duplicate BODY fnIdx: " + fnIdx, bodyEntry.offset + bCur);
			}
			seenFnIdx.set(fnIdx, true);
			if (localCount < 0 || isU32HighBitSet(bodyBytes, bCur + 4)) {
				return mkErr("BODY_BAD_LOCAL_COUNT", "BODY localCount out of range (bit 31 set)", bodyEntry.offset + bCur + 4);
			}
			if (inoutMask < 0 || isU32HighBitSet(bodyBytes, bCur + 8)) {
				return mkErr("BODY_BAD_INOUT_MASK", "BODY inoutMask out of range (bit 31 set)", bodyEntry.offset + bCur + 8);
			}
			if (codeLen < 0 || isU32HighBitSet(bodyBytes, bCur + 12) || codeLen > bodyBytes.length - (bCur + 16)) {
				return mkErr("BODY_OOB", "BODY fn code exceeds section bounds", bodyEntry.offset + bCur + 16);
			}
			bCur = bCur + 16;
			if (codeLen > maxCodeBytes - totalCodeBytes) {
				return mkErr("MAX_CODE_BYTES_EXCEEDED", "BODY total code bytes exceeds maxCodeBytes " + maxCodeBytes, bodyEntry.offset + bCur);
			}
			totalCodeBytes = totalCodeBytes + codeLen;
			var codeBytes = bodyBytes.sub(bCur, codeLen);
			var opErr = validateCodeStreamWithLimits(codeBytes, bodyEntry.offset + bCur, poolStrings, bodyConsts, localCount, maxTlvDepth, 2, fnCount, ifaceCount, ifaceMethodCount);
			if (opErr != null) {
				return Err(opErr);
			}
			bCur = bCur + codeLen;
			if (fnIdx < 0 || fnIdx >= fnSigNames.length) {
				return mkErr("BODY_FN_SIG_MISSING", "missing POOL SIG_FN entry for fnIdx: " + fnIdx, bodyEntry.offset + bCur);
			}
			var fnName = fnSigNames[fnIdx];
			var paramCount = fnSigParams[fnIdx];
			functions.push({
				name: fnName,
				fnIdx: fnIdx,
				paramCount: paramCount,
				localCount: localCount,
				inoutMask: inoutMask,
				code: codeBytes
			});
			i = i + 1;
		}
		if (bCur != bodyBytes.length) {
			return mkErr("BODY_TRAILING", "unexpected trailing bytes in BODY", bodyEntry.offset + bCur);
		}

		// 6. Decode optional SMAP (0x0004)
		var smapFile:Null<String> = null;
		var smapEntryCount = 0;
		if (smapEntry != null) {
			var smapBytes = bytes.sub(smapEntry.offset, smapEntry.length);
			var sCur = 0;
			if (smapBytes.length < 4) {
				return mkErr("SMAP_TRUNCATED", "SMAP missing file path length", smapEntry.offset);
			}
			var fLen = readU32LE(smapBytes, sCur);
			if (fLen < 0 || isU32HighBitSet(smapBytes, sCur) || fLen > smapBytes.length - (sCur + 4)) {
				return mkErr("SMAP_OOB", "SMAP file path exceeds section bounds", smapEntry.offset + sCur);
			}
			sCur = sCur + 4;
			var badSmapUtf8 = validateUtf8(smapBytes, sCur, fLen);
			if (badSmapUtf8 >= 0) {
				return mkErr("INVALID_UTF8", "invalid UTF-8 byte sequence in SMAP file path", smapEntry.offset + sCur + badSmapUtf8);
			}
			smapFile = smapBytes.getString(sCur, fLen);
			sCur = sCur + fLen;
			if (sCur + 4 > smapBytes.length) {
				return mkErr("SMAP_TRUNCATED", "SMAP missing entryCount", smapEntry.offset + sCur);
			}
			smapEntryCount = readU32LE(smapBytes, sCur);
			if (smapEntryCount < 0 || isU32HighBitSet(smapBytes, sCur)) {
				return mkErr("SMAP_BAD_SIZE", "SMAP entryCount out of range", smapEntry.offset + sCur);
			}
			sCur = sCur + 4;
			if (smapEntryCount > maxTlvNodes - tlvNodeCount) {
				return mkErr("MAX_TLV_NODES_EXCEEDED", "SMAP entryCount exceeds maxTlvNodes " + maxTlvNodes, smapEntry.offset + sCur - 4);
			}
			tlvNodeCount = tlvNodeCount + smapEntryCount;
			var smapRem = smapBytes.length - sCur;
			if (smapRem % 13 != 0 || Std.int(smapRem / 13) != smapEntryCount) {
				return mkErr("SMAP_BAD_SIZE", "SMAP entry array length mismatch", smapEntry.offset + sCur);
			}
			var si = 0;
			while (si < smapEntryCount) {
				var seOff = sCur + si * 13;
				var seKind = smapBytes.get(seOff);
				if (seKind != BbcWriter.SMAP_DECL && seKind != BbcWriter.SMAP_STMT) {
					return mkErr("SMAP_INVALID_ENTRY", "SMAP entry kind must be SMAP_DECL(1) or SMAP_STMT(2), got " + seKind, smapEntry.offset + seOff);
				}
				if (isU32HighBitSet(smapBytes, seOff + 1)) {
					return mkErr("SMAP_INVALID_ENTRY", "SMAP entry itemIdx has reserved bit 31 set", smapEntry.offset + seOff + 1);
				}
				var seLine = readU32LE(smapBytes, seOff + 5);
				var seCol = readU32LE(smapBytes, seOff + 9);
				if (isU32HighBitSet(smapBytes, seOff + 5) || seLine < 1) {
					return mkErr("SMAP_INVALID_ENTRY", "SMAP entry line must be >= 1, got " + seLine, smapEntry.offset + seOff + 5);
				}
				if (isU32HighBitSet(smapBytes, seOff + 9) || seCol < 1) {
					return mkErr("SMAP_INVALID_ENTRY", "SMAP entry col must be >= 1, got " + seCol, smapEntry.offset + seOff + 9);
				}
				si = si + 1;
			}
		}

		// 6b. Decode and validate optional DATA (0x0005)
		var dataTableCount = 0;
		var dataTablePayloads = new Map<String, Bytes>();
		if (dataEntry != null) {
			var dataBytes = bytes.sub(dataEntry.offset, dataEntry.length);
			var dCur = 0;
			if (dataBytes.length < 4) {
				return mkErr("DATA_TRUNCATED", "DATA missing tableCount", dataEntry.offset);
			}
			var tblCount = readU32LE(dataBytes, dCur);
			if (tblCount < 0 || isU32HighBitSet(dataBytes, dCur)) {
				return mkErr("DATA_BAD_COUNT", "DATA tableCount out of range", dataEntry.offset);
			}
			dCur = dCur + 4;
			if (tblCount > maxTlvNodes - tlvNodeCount) {
				return mkErr("MAX_TLV_NODES_EXCEEDED", "DATA tableCount exceeds maxTlvNodes " + maxTlvNodes, dataEntry.offset);
			}
			tlvNodeCount = tlvNodeCount + tblCount;
			var ti = 0;
			while (ti < tblCount) {
				if (dCur + 4 > dataBytes.length) {
					return mkErr("DATA_TRUNCATED", "DATA table name length truncated", dataEntry.offset + dCur);
				}
				var nLen = readU32LE(dataBytes, dCur);
				if (nLen < 0 || isU32HighBitSet(dataBytes, dCur) || nLen > dataBytes.length - (dCur + 4)) {
					return mkErr("DATA_OOB", "DATA table name exceeds section bounds", dataEntry.offset + dCur);
				}
				dCur = dCur + 4;
				var badDataNameUtf8 = validateUtf8(dataBytes, dCur, nLen);
				if (badDataNameUtf8 >= 0) {
					return mkErr("INVALID_UTF8", "invalid UTF-8 byte sequence in DATA table name", dataEntry.offset + dCur + badDataNameUtf8);
				}
				var dtName = dataBytes.getString(dCur, nLen);
				if (isForbiddenIdentifier(dtName)) {
					return mkErr("FORBIDDEN_IDENTIFIER", "forbidden prototype-pollution identifier in DATA table name: " + dtName, dataEntry.offset + dCur);
				}
				if (dataTablePayloads.exists(dtName)) {
					return mkErr("DATA_DUPLICATE_TABLE", "duplicate DATA table name: " + dtName, dataEntry.offset + dCur);
				}
				dCur = dCur + nLen;
				if (dCur + 9 > dataBytes.length) {
					return mkErr("DATA_TRUNCATED", "DATA table header truncated", dataEntry.offset + dCur);
				}
				var dKind = dataBytes.get(dCur);
				if (dKind < 1 || dKind > 4) {
					return mkErr("DATA_BAD_KIND", "DATA kind tag must be 1..4, got " + dKind, dataEntry.offset + dCur);
				}
				var dOrder = readU32LE(dataBytes, dCur + 1);
				if (dOrder < 0 || isU32HighBitSet(dataBytes, dCur + 1)) {
					return mkErr("DATA_BAD_DECL_ORDER", "DATA declOrder out of range", dataEntry.offset + dCur + 1);
				}
				var dPayloadLen = readU32LE(dataBytes, dCur + 5);
				dCur = dCur + 9;
				if (dPayloadLen < 0 || isU32HighBitSet(dataBytes, dCur - 4) || dPayloadLen > dataBytes.length - dCur) {
					return mkErr("DATA_OOB", "DATA table payload exceeds section bounds", dataEntry.offset + dCur);
				}
				if (dKind == 2 || dKind == 3) {
					if (2 > maxTlvDepth) {
						return mkErr("MAX_TLV_DEPTH_EXCEEDED", "DATA nested string table exceeds maxTlvDepth " + maxTlvDepth, dataEntry.offset + dCur);
					}
					var pEnd = dCur + dPayloadLen;
					var dp = dCur;
					while (dp < pEnd) {
						if (tlvNodeCount >= maxTlvNodes) {
							return mkErr("MAX_TLV_NODES_EXCEEDED", "DATA string element count exceeds maxTlvNodes " + maxTlvNodes, dataEntry.offset + dp);
						}
						tlvNodeCount = tlvNodeCount + 1;
						if (dp + 4 > pEnd) {
							return mkErr("DATA_TRUNCATED", "DATA string entry length truncated", dataEntry.offset + dp);
						}
						var elemLen = readU32LE(dataBytes, dp);
						if (elemLen < 0 || isU32HighBitSet(dataBytes, dp) || elemLen > pEnd - (dp + 4)) {
							return mkErr("DATA_OOB", "DATA string entry exceeds payload bounds", dataEntry.offset + dp);
						}
						dp = dp + 4;
						var badElemUtf8 = validateUtf8(dataBytes, dp, elemLen);
						if (badElemUtf8 >= 0) {
							return mkErr("INVALID_UTF8", "invalid UTF-8 byte sequence in DATA string payload", dataEntry.offset + dp + badElemUtf8);
						}
						dp = dp + elemLen;
					}
				}
				dataTablePayloads.set(dtName, dataBytes.sub(dCur, dPayloadLen));
				dCur = dCur + dPayloadLen;
				ti = ti + 1;
			}
			if (dCur != dataBytes.length) {
				return mkErr("DATA_TRAILING", "unexpected trailing bytes in DATA", dataEntry.offset + dCur);
			}
			dataTableCount = tblCount;
		}

		var ddi = 0;
		while (ddi < exportedDataDigests.length) {
			var dd = exportedDataDigests[ddi];
			var tablePayload = dataTablePayloads.get(dd.name);
			if (tablePayload == null) {
				return mkErr("DATA_DIGEST_MISSING_TABLE", "META exported data digest references missing DATA table: " + dd.name, metaEntry.offset);
			}
			var actualDigest = BbcWriter.sha256Prefix16Hex([tablePayload]);
			if (actualDigest != dd.digest) {
				return mkErr("DATA_DIGEST_MISMATCH", "DATA table digest mismatch for " + dd.name + ": expected " + dd.digest + ", got " + actualDigest, dataEntry != null ? dataEntry.offset : metaEntry.offset);
			}
			ddi = ddi + 1;
		}

		// 7. Compute incremental SHA-256 hashes (first 16 bytes / 32 hex chars).
		// In untrustedPlugin mode, signatureHash hashes the raw wire META+POOL bytes
		// prior to stripping META.typeFns so host signature checks remain invariant.
		var signatureHash = BbcWriter.sha256Prefix16Hex([metaBytes, poolBytes]);
		var bodyHash = BbcWriter.sha256Prefix16Hex([bodyBytes]);
		var contentHash = BbcWriter.sha256Prefix16Hex([metaBytes, poolBytes, bodyBytes]);

		return Ok({
			formatVersion: formatVersion,
			flags: flags,
			sectionCount: sectionCount,
			sections: sections,
			moduleNameIdx: moduleNameIdx,
			moduleName: poolStrings[moduleNameIdx],
			metaDecls: decls,
			compilerSemanticsHash: compilerSemanticsHash,
			typeVmConfigDigest: typeVmConfigDigest,
			typeFns: typeFns,
			strippedTypeFnCount: strippedTypeFnCount,
			executeTypeFns: false,
			exportedDataDigests: exportedDataDigests,
			poolStrings: poolStrings,
			poolSigs: poolSigs,
			bodyConsts: bodyConsts,
			functions: functions,
			hasSmap: smapEntry != null,
			smapFile: smapFile,
			smapEntryCount: smapEntryCount,
			dataTableCount: dataTableCount,
			signatureHash: signatureHash,
			bodyHash: bodyHash,
			contentHash: contentHash
		});
	}
}

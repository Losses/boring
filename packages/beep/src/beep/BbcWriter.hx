package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.crypto.Sha256;
import std.Result;

typedef BbcEmitOptions = {
	includeSmap:Bool,
	untrustedPlugin:Bool
}

typedef BbcEmitResult = {
	bytes:Bytes,
	signatureHash:String,
	bodyHash:String,
	contentHash:String,
	declCount:Int,
	fnCount:Int,
	poolStringCount:Int,
	bodyConstCount:Int,
	smapEntryCount:Int,
	hasSmap:Bool
}

typedef BbcSigDesc = {
	kind:Int,
	nameIdx:Int,
	detailIdx:Int
}

typedef BbcMetaTypeFnEntry = {
	namePoolIdx:Int,
	irDigest:Bytes,
	isExported:Int,
	paramCount:Int
}

typedef BbcMetaDataDigestEntry = {
	namePoolIdx:Int,
	digest:Bytes
}


typedef BbcBodyConst = {
	kind:Int,
	data:Bytes
}


/**
 * Canonical single-source-of-truth for Beep 1.0 Sectioned Binary IR (.bbc, formatVersion = 1)
 * format constants, opcode definitions, binary writers, digest/meta-trailer helpers, and exact
 * numeric encoders. All `.bbc` module emission MUST go through `BirToBbc.emit`.
 */
class BbcWriter {
	// Magic "BBBC" (0x42, 0x42, 0x42, 0x43 -> LE u32 0x43424242)
	public static inline var MAGIC_0:Int = 0x42;
	public static inline var MAGIC_1:Int = 0x42;
	public static inline var MAGIC_2:Int = 0x42;
	public static inline var MAGIC_3:Int = 0x43;

	public static inline var FORMAT_VERSION:Int = 1;
	public static inline var HEADER_SIZE:Int = 12;
	public static inline var DIR_ENTRY_SIZE:Int = 16;

	// Header flags
	public static inline var FLAG_HAS_DEBUG_SMAP:Int = 0x0001;
	public static inline var FLAG_UNTRUSTED_PLUGIN:Int = 0x0002;

	// Section IDs
	public static inline var SEC_META:Int = 0x0001;
	public static inline var SEC_POOL:Int = 0x0002;
	public static inline var SEC_BODY:Int = 0x0003;
	public static inline var SEC_SMAP:Int = 0x0004;
	public static inline var SEC_DATA:Int = 0x0005;

	// Section flags
	public static inline var SEC_FLAG_OPTIONAL:Int = 0x0001;

	// Capability flags (META)
	public static inline var CAP_EXTERN:Int = 0x0001;
	public static inline var CAP_PURE_HOST:Int = 0x0002;
	public static inline var CAP_WRITES:Int = 0x0004;
	public static inline var CAP_SENDABLE:Int = 0x0008;
	public static inline var CAP_SEALED:Int = 0x0010;
	public static inline var CAP_ASYNC:Int = 0x0020;

	// Declaration kind tags (META)
	public static inline var DK_FN:Int = 1;
	public static inline var DK_RECORD:Int = 2;
	public static inline var DK_ENUM:Int = 3;
	public static inline var DK_INTERFACE:Int = 4;
	public static inline var DK_IMPL:Int = 5;
	public static inline var DK_TYPE_ALIAS:Int = 6;
	public static inline var DK_CONST:Int = 7;
	public static inline var DK_ISLAND:Int = 8;
	public static inline var DK_GRAPH:Int = 9;
	public static inline var DK_EXTERN:Int = 10;
	public static inline var DK_HOST_CLASS:Int = 11;
	public static inline var DK_HOST:Int = 12;
	public static inline var DK_FROM:Int = 13;
	public static inline var DK_BUDGET:Int = 14;
	public static inline var DK_DOMAIN:Int = 15;
	public static inline var DK_SLOT:Int = 16;
	public static inline var DK_ADAPTER:Int = 17;
	public static inline var DK_PLUGIN:Int = 18;
	public static inline var DK_LOAD:Int = 19;
	public static inline var DK_PROJECT:Int = 20;
	public static inline var DK_LET:Int = 21;

	// POOL signature descriptor kinds
	public static inline var SIG_TYPE:Int = 1;
	public static inline var SIG_FIELD:Int = 2;
	public static inline var SIG_FN:Int = 3;

	// BODY.ConstPool entry kinds
	public static inline var CONST_STRING:Int = 1;
	public static inline var CONST_DECIMAL128:Int = 2;
	public static inline var CONST_BYTES:Int = 3;

	// SMAP entry kinds
	public static inline var SMAP_DECL:Int = 1;
	public static inline var SMAP_STMT:Int = 2;

	// Canonical 46 native 1-byte opcodes (0x01 - 0x2E) from docs/bbc-binary.md §7
	public static inline var OP_CONST_UNIT:Int = 0x01;
	public static inline var OP_CONST_BOOL:Int = 0x02;
	public static inline var OP_CONST_I32:Int = 0x03;
	public static inline var OP_CONST_I64:Int = 0x04;
	public static inline var OP_CONST_F32:Int = 0x05;
	public static inline var OP_CONST_F64:Int = 0x06;
	public static inline var OP_CONST_DECIMAL128:Int = 0x07;
	public static inline var OP_CONST_STRING:Int = 0x08;
	public static inline var OP_CONST_BYTES:Int = 0x09;
	public static inline var OP_LOCAL_GET:Int = 0x0A;
	public static inline var OP_LOCAL_LET:Int = 0x0B;
	public static inline var OP_LOCAL_SET:Int = 0x0C;
	public static inline var OP_FIELD_GET:Int = 0x0D;
	public static inline var OP_FIELD_SET:Int = 0x0E;
	public static inline var OP_RECORD_NEW:Int = 0x0F;
	public static inline var OP_ARRAY_NEW:Int = 0x10;
	public static inline var OP_INDEX_GET:Int = 0x11;
	public static inline var OP_INDEX_SET:Int = 0x12;
	public static inline var OP_UNOP:Int = 0x13;
	public static inline var OP_BINOP:Int = 0x14;
	public static inline var OP_CALL:Int = 0x15;
	public static inline var OP_BLOCK:Int = 0x16;
	public static inline var OP_IF_EXPR:Int = 0x17;
	public static inline var OP_WHILE_LOOP:Int = 0x18;
	public static inline var OP_SWITCH_SCALAR:Int = 0x19;
	public static inline var OP_RETURN_EXPR:Int = 0x1A;
	public static inline var OP_OPTION_NONE:Int = 0x1B;
	public static inline var OP_OPTION_SOME:Int = 0x1C;
	public static inline var OP_RESULT_OK:Int = 0x1D;
	public static inline var OP_RESULT_ERR:Int = 0x1E;
	public static inline var OP_MATCH_VARIANT:Int = 0x1F;
	public static inline var OP_FAULT_BOUNDARY:Int = 0x20;
	public static inline var OP_LAMBDA:Int = 0x21;
	public static inline var OP_CAST_NUMERIC:Int = 0x22;
	public static inline var OP_BREAK:Int = 0x23;
	public static inline var OP_CONTINUE:Int = 0x24;
	public static inline var OP_DROP_LOCAL:Int = 0x25;
	public static inline var OP_ENUM_NEW:Int = 0x26;
	public static inline var OP_TUPLE_NEW:Int = 0x27;
	public static inline var OP_TUPLE_GET:Int = 0x28;
	public static inline var OP_MAP_NEW:Int = 0x29;
	public static inline var OP_DYN_BOX:Int = 0x2A;
	public static inline var OP_INTERFACE_CALL:Int = 0x2B;
	public static inline var OP_PANIC:Int = 0x2C;
	public static inline var OP_SLICE_VIEW:Int = 0x2D;
	public static inline var OP_MOVE_LOCAL:Int = 0x2E;

	// OP_CONST_DECIMAL128 (0x07) 1-byte payload tags
	public static inline var DEC128_TAG_BID128:Int = 0x01;
	public static inline var DEC128_TAG_POOL_STR:Int = 0x02;

	// OP_ARRAY_NEW (0x10) 1-byte collKind tags
	public static inline var COLL_ARRAY:Int = 0;
	public static inline var COLL_MUT_ARRAY:Int = 1;
	public static inline var COLL_SET:Int = 2;

	// OP_CALL (0x15) 1-byte callKind tags
	public static inline var CALL_DIRECT:Int = 0;
	public static inline var CALL_INDIRECT:Int = 1;
	public static inline var CALL_HOST:Int = 2;
	public static inline var CALL_TAIL:Int = 3;

	// OP_IF_EXPR (0x17) 1-byte branchKind tags
	public static inline var IF_BRANCH_FALSE:Int = 0;
	public static inline var IF_BRANCH_TRUE:Int = 1;
	public static inline var IF_JUMP:Int = 2;

	// OP_LAMBDA (0x21) fixed 5-byte operand: [lKind:u8, operand:i32 LE]
	//   LAMBDA_FN_REF (0): operand = static fnIdx (>= 0); pushes TAG_I32(fnIdx).
	//   LAMBDA_CLOSURE (1): operand = captureCount (0..65535); stack before op
	//     is [cap_0, ..., cap_{captureCount-1}, fnIdx(TAG_I32)]; pushes TAG_HEAP_REF.
	public static inline var LAMBDA_FN_REF:Int = 0;
	public static inline var LAMBDA_CLOSURE:Int = 1;

	// OP_UNOP (0x13) 1-byte unary operator kind tags
	public static inline var UNOP_NEG:Int = 0;
	public static inline var UNOP_NOT:Int = 1;
	public static inline var UNOP_BIT_NOT:Int = 2;

	// OP_BINOP (0x14) 1-byte binary operator kind tags
	public static inline var BINOP_ADD:Int = 0;
	public static inline var BINOP_SUB:Int = 1;
	public static inline var BINOP_MUL:Int = 2;
	public static inline var BINOP_DIV:Int = 3;
	public static inline var BINOP_REM:Int = 4;
	public static inline var BINOP_EQ:Int = 5;
	public static inline var BINOP_NE:Int = 6;
	public static inline var BINOP_LT:Int = 7;
	public static inline var BINOP_LE:Int = 8;
	public static inline var BINOP_GT:Int = 9;
	public static inline var BINOP_GE:Int = 10;
	public static inline var BINOP_BIT_AND:Int = 11;
	public static inline var BINOP_BIT_OR:Int = 12;
	public static inline var BINOP_BIT_XOR:Int = 13;
	public static inline var BINOP_SHL:Int = 14;
	public static inline var BINOP_SHR:Int = 15;
	public static inline var BINOP_USHR:Int = 16;
	public static inline var BINOP_PIPE:Int = 17;
	public static inline var BINOP_RANGE:Int = 18;
	public static inline var BINOP_RANGE_EQ:Int = 19;
	public static inline var BINOP_SPACESHIP:Int = 20;
	public static inline var BINOP_COALESCE:Int = 21;
	public static inline var BINOP_IS:Int = 22;

	// OP_CAST_NUMERIC (0x22) 1-byte castKind tags
	public static inline var CAST_FROM:Int = 0;
	public static inline var CAST_TO_F32:Int = 1;
	public static inline var CAST_TO_F64:Int = 2;
	public static inline var CAST_TO_I32_CHECKED:Int = 3;
	public static inline var CAST_TO_I32_WRAPPING:Int = 4;
	public static inline var CAST_TO_I64_CHECKED:Int = 5;
	public static inline var CAST_TO_I64_WRAPPING:Int = 6;
	public static inline var CAST_TO_U64_CHECKED:Int = 7;
	public static inline var CAST_TO_U64_WRAPPING:Int = 8;
	public static inline var CAST_MAX:Int = 8;

	// OP_FAULT_BOUNDARY (0x20) 1-byte boundaryFlags tags
	public static inline var FAULT_ENTER:Int = 0;
	public static inline var FAULT_EXIT:Int = 1;
	public static inline var FAULT_THROW:Int = 2;

	// Comparison kind tags (retained for Vm.evalCmp compatibility)
	public static inline var CMP_EQ:Int = 0;
	public static inline var CMP_NE:Int = 1;
	public static inline var CMP_LT:Int = 2;
	public static inline var CMP_LE:Int = 3;
	public static inline var CMP_GT:Int = 4;
	public static inline var CMP_GE:Int = 5;

	public static inline var MAX_OPCODE:Int = 0x2E;

	public static function isCanonicalOpcode(op:Int):Bool {
		return op >= OP_CONST_UNIT && op <= OP_MOVE_LOCAL;
	}

	public static function opcodeName(op:Int):String {
		if (op == OP_CONST_UNIT) return "const_unit";
		if (op == OP_CONST_BOOL) return "const_bool";
		if (op == OP_CONST_I32) return "const_i32";
		if (op == OP_CONST_I64) return "const_i64";
		if (op == OP_CONST_F32) return "const_f32";
		if (op == OP_CONST_F64) return "const_f64";
		if (op == OP_CONST_DECIMAL128) return "const_decimal128";
		if (op == OP_CONST_STRING) return "const_string";
		if (op == OP_CONST_BYTES) return "const_bytes";
		if (op == OP_LOCAL_GET) return "local_get";
		if (op == OP_LOCAL_LET) return "local_let";
		if (op == OP_LOCAL_SET) return "local_set";
		if (op == OP_FIELD_GET) return "field_get";
		if (op == OP_FIELD_SET) return "field_set";
		if (op == OP_RECORD_NEW) return "record_new";
		if (op == OP_ARRAY_NEW) return "array_new";
		if (op == OP_INDEX_GET) return "index_get";
		if (op == OP_INDEX_SET) return "index_set";
		if (op == OP_UNOP) return "unop";
		if (op == OP_BINOP) return "binop";
		if (op == OP_CALL) return "call";
		if (op == OP_BLOCK) return "block";
		if (op == OP_IF_EXPR) return "if_expr";
		if (op == OP_WHILE_LOOP) return "while_loop";
		if (op == OP_SWITCH_SCALAR) return "switch_scalar";
		if (op == OP_RETURN_EXPR) return "return_expr";
		if (op == OP_OPTION_NONE) return "option_none";
		if (op == OP_OPTION_SOME) return "option_some";
		if (op == OP_RESULT_OK) return "result_ok";
		if (op == OP_RESULT_ERR) return "result_err";
		if (op == OP_MATCH_VARIANT) return "match_variant";
		if (op == OP_FAULT_BOUNDARY) return "fault_boundary";
		if (op == OP_LAMBDA) return "lambda";
		if (op == OP_CAST_NUMERIC) return "cast_numeric";
		if (op == OP_BREAK) return "break";
		if (op == OP_CONTINUE) return "continue";
		if (op == OP_DROP_LOCAL) return "drop_local";
		if (op == OP_ENUM_NEW) return "enum_new";
		if (op == OP_TUPLE_NEW) return "tuple_new";
		if (op == OP_TUPLE_GET) return "tuple_get";
		if (op == OP_MAP_NEW) return "map_new";
		if (op == OP_DYN_BOX) return "dyn_box";
		if (op == OP_INTERFACE_CALL) return "interface_call";
		if (op == OP_PANIC) return "panic";
		if (op == OP_SLICE_VIEW) return "slice_view";
		if (op == OP_MOVE_LOCAL) return "move_local";
		return "invalid";
	}


	public static function writeU16LE(buf:BytesBuffer, v:Int):Void {
		buf.addByte(v & 0xFF);
		buf.addByte((v >>> 8) & 0xFF);
	}

	public static function writeU32LE(buf:BytesBuffer, v:Int):Void {
		buf.addByte(v & 0xFF);
		buf.addByte((v >>> 8) & 0xFF);
		buf.addByte((v >>> 16) & 0xFF);
		buf.addByte((v >>> 24) & 0xFF);
	}

	public static function writeI32LE(buf:BytesBuffer, v:Int):Void {
		buf.addByte(v & 0xFF);
		buf.addByte((v >>> 8) & 0xFF);
		buf.addByte((v >>> 16) & 0xFF);
		buf.addByte((v >>> 24) & 0xFF);
	}

	public static function writeLengthPrefixedBytes(buf:BytesBuffer, data:Bytes):Void {
		writeU32LE(buf, data.length);
		buf.add(data);
	}

	public static function writeLengthPrefixedString(buf:BytesBuffer, s:String):Void {
		var data = Bytes.ofString(s);
		writeLengthPrefixedBytes(buf, data);
	}

	public static function align4(n:Int):Int {
		var rem = n & 3;
		return rem == 0 ? n : n + (4 - rem);
	}

	public static inline var DEFAULT_COMPILER_SEMANTICS_VERSION:String = "beep-typevm-v1";
	public static inline var DEFAULT_TVM_MAX_DEPTH:Int = 64;
	public static inline var DEFAULT_TVM_MAX_FUEL:Int = 100000;
	public static inline var DEFAULT_TVM_MAX_CACHE:Int = 4096;
	public static inline var DEFAULT_TVM_MAX_KEY_LEN:Int = 1024;
	public static inline var DIGEST_BYTES:Int = 16;

	public static function sha256Prefix16Bytes(parts:Array<Bytes>):Bytes {
		var combined = new BytesBuffer();
		var i = 0;
		while (i < parts.length) {
			combined.add(parts[i]);
			i = i + 1;
		}
		var digest = Sha256.make(combined.getBytes());
		return digest.sub(0, DIGEST_BYTES);
	}

	public static function sha256Prefix16Hex(parts:Array<Bytes>):String {
		return bytesToHex(sha256Prefix16Bytes(parts), DIGEST_BYTES);
	}

	public static function computeCompilerSemanticsDigest(version:String):Bytes {
		return sha256Prefix16Bytes([Bytes.ofString(version)]);
	}

	public static function computeTypeVmConfigDigest(
		maxDepth:Int,
		maxFuel:Int,
		maxCache:Int,
		maxKeyLen:Int
	):Bytes {
		var spec = maxDepth + ":" + maxFuel + ":" + maxCache + ":" + maxKeyLen;
		return sha256Prefix16Bytes([Bytes.ofString(spec)]);
	}

	public static function writeMetaTrailer(
		buf:BytesBuffer,
		compilerSemDigest:Bytes,
		typeVmCfgDigest:Bytes,
		typeFns:Array<BbcMetaTypeFnEntry>,
		dataDigests:Array<BbcMetaDataDigestEntry>
	):Result<Bool, String> {
		if (compilerSemDigest.length != DIGEST_BYTES) {
			return Err("META_DIGEST_LENGTH_MISMATCH: compilerSemDigest length=" + Std.string(compilerSemDigest.length) + " expected=" + Std.string(DIGEST_BYTES));
		}
		if (typeVmCfgDigest.length != DIGEST_BYTES) {
			return Err("META_DIGEST_LENGTH_MISMATCH: typeVmCfgDigest length=" + Std.string(typeVmCfgDigest.length) + " expected=" + Std.string(DIGEST_BYTES));
		}
		var i = 0;
		while (i < typeFns.length) {
			var tf = typeFns[i];
			if (tf.irDigest.length != DIGEST_BYTES) {
				return Err("META_TYPE_FN_DIGEST_LENGTH_MISMATCH: index=" + Std.string(i) + " length=" + Std.string(tf.irDigest.length) + " expected=" + Std.string(DIGEST_BYTES));
			}
			if (tf.paramCount < 0 || tf.paramCount > 0xFFFF) {
				return Err("META_TYPE_FN_PARAM_COUNT_OVERFLOW: paramCount=" + Std.string(tf.paramCount) + " exceeds 0xFFFF");
			}
			i = i + 1;
		}
		i = 0;
		while (i < dataDigests.length) {
			var dd = dataDigests[i];
			if (dd.digest.length != DIGEST_BYTES) {
				return Err("META_DATA_DIGEST_LENGTH_MISMATCH: index=" + Std.string(i) + " length=" + Std.string(dd.digest.length) + " expected=" + Std.string(DIGEST_BYTES));
			}
			i = i + 1;
		}
		buf.add(compilerSemDigest);
		buf.add(typeVmCfgDigest);
		writeU32LE(buf, typeFns.length);
		i = 0;
		while (i < typeFns.length) {
			var tf = typeFns[i];
			writeU32LE(buf, tf.namePoolIdx);
			buf.add(tf.irDigest);
			buf.addByte(tf.isExported & 0xFF);
			writeU16LE(buf, tf.paramCount);
			i = i + 1;
		}
		writeU32LE(buf, dataDigests.length);
		i = 0;
		while (i < dataDigests.length) {
			var dd = dataDigests[i];
			writeU32LE(buf, dd.namePoolIdx);
			buf.add(dd.digest);
			i = i + 1;
		}
		return Ok(true);
	}

	public static function bytesToHex(bytes:Bytes, maxBytes:Int):String {
		var hex = "0123456789abcdef";
		var count = maxBytes < bytes.length ? maxBytes : bytes.length;
		var sb = "";
		var i = 0;
		while (i < count) {
			var b = bytes.get(i);
			sb = sb + hex.charAt((b >>> 4) & 0x0F);
			sb = sb + hex.charAt(b & 0x0F);
			i = i + 1;
		}
		return sb;
	}


	static function digitValueForBase(ch:Int, base:Int):Int {
		var d = -1;
		if (ch >= 48 && ch <= 57) {
			d = ch - 48;
		} else if (ch >= 97 && ch <= 102) {
			d = 10 + (ch - 97);
		} else if (ch >= 65 && ch <= 70) {
			d = 10 + (ch - 65);
		}
		if (d < 0 || d >= base) return -1;
		return d;
	}

	/**
	 * Parses a decimal, hex (0x), binary (0b), or octal (0o) integer literal string
	 * into an exact 64-bit little-endian (lo, hi) pair using 4x16-bit limbs.
	 */
	public static function parseExactInt64Pair(raw:String, isUnsigned:Bool):Result<{lo:Int, hi:Int}, String> {
		var s = raw;
		var i = 0;
		var neg = false;
		if (i < s.length) {
			var first = s.charCodeAt(i);
			if (first == 45) {
				neg = true;
				i = i + 1;
			} else if (first == 43) {
				i = i + 1;
			}
		}
		if (neg && isUnsigned) {
			return Err("NEGATIVE_UINT64: " + raw);
		}
		var base = 10;
		if (i + 1 < s.length && s.charCodeAt(i) == 48) {
			var prefix = s.charCodeAt(i + 1);
			if (prefix == 120 || prefix == 88) {
				base = 16;
				i = i + 2;
			} else if (prefix == 98 || prefix == 66) {
				base = 2;
				i = i + 2;
			} else if (prefix == 111 || prefix == 79) {
				base = 8;
				i = i + 2;
			}
		}
		var w0 = 0;
		var w1 = 0;
		var w2 = 0;
		var w3 = 0;
		var sawDigit = false;
		while (i < s.length) {
			var ch = s.charCodeAt(i);
			if (ch == 95) {
				i = i + 1;
				continue;
			}
			var d = digitValueForBase(ch, base);
			if (d < 0) {
				return Err("INVALID_INT64_LITERAL: " + raw);
			}
			sawDigit = true;
			var carry = d;
			var p0 = w0 * base + carry;
			w0 = p0 & 0xFFFF;
			carry = p0 >>> 16;
			var p1 = w1 * base + carry;
			w1 = p1 & 0xFFFF;
			carry = p1 >>> 16;
			var p2 = w2 * base + carry;
			w2 = p2 & 0xFFFF;
			carry = p2 >>> 16;
			var p3 = w3 * base + carry;
			w3 = p3 & 0xFFFF;
			carry = p3 >>> 16;
			if (carry != 0) {
				return Err("INT64_OVERFLOW: " + raw);
			}
			i = i + 1;
		}
		if (!sawDigit) {
			return Err("EMPTY_INT64_LITERAL: " + raw);
		}
		if (!isUnsigned) {
			if (!neg) {
				if (w3 > 0x7FFF) {
					return Err("INT64_POSITIVE_OVERFLOW: " + raw);
				}
			} else {
				if (w3 > 0x8000 || (w3 == 0x8000 && (w2 != 0 || w1 != 0 || w0 != 0))) {
					return Err("INT64_NEGATIVE_OVERFLOW: " + raw);
				}
				// Two's complement negate across 4x16-bit limbs
				var t0 = (w0 ^ 0xFFFF) + 1;
				w0 = t0 & 0xFFFF;
				var c = t0 >>> 16;
				var t1 = (w1 ^ 0xFFFF) + c;
				w1 = t1 & 0xFFFF;
				c = t1 >>> 16;
				var t2 = (w2 ^ 0xFFFF) + c;
				w2 = t2 & 0xFFFF;
				c = t2 >>> 16;
				var t3 = (w3 ^ 0xFFFF) + c;
				w3 = t3 & 0xFFFF;
			}
		}
		var lo = ((w1 & 0xFFFF) << 16) | (w0 & 0xFFFF);
		var hi = ((w3 & 0xFFFF) << 16) | (w2 & 0xFFFF);
		return Ok({lo: lo, hi: hi});
	}

	/**
	 * Encodes a decimal literal string into exact 16-byte little-endian IEEE 754-2008 BID128 format.
	 * Standard encoding for coefficients < 2^113 (covers all 34-digit decimal significands):
	 * bits [0..112]: unsigned coefficient, bits [113..126]: biased exponent (exp + 6176), bit 127: sign.
	 */
	public static function encodeBid128(raw:String):Result<Bytes, String> {
		var i = 0;
		var neg = false;
		if (i < raw.length) {
			var c0 = raw.charCodeAt(i);
			if (c0 == 45) {
				neg = true;
				i = i + 1;
			} else if (c0 == 43) {
				i = i + 1;
			}
		}
		var digits = "";
		var seenDot = false;
		var fracDigits = 0;
		while (i < raw.length) {
			var ch = raw.charCodeAt(i);
			if (ch == 95) {
				i = i + 1;
				continue;
			}
			if (ch == 46) {
				if (seenDot) return Err("INVALID_DECIMAL128: multiple dots in " + raw);
				seenDot = true;
				i = i + 1;
				continue;
			}
			if (ch == 101 || ch == 69) {
				i = i + 1;
				break;
			}
			if (ch < 48 || ch > 57) {
				return Err("INVALID_DECIMAL128: unexpected char in " + raw);
			}
			digits = digits + raw.charAt(i);
			if (seenDot) fracDigits = fracDigits + 1;
			i = i + 1;
		}
		var expPart = 0;
		if (i < raw.length) {
			var expNeg = false;
			var ec0 = raw.charCodeAt(i);
			if (ec0 == 45) {
				expNeg = true;
				i = i + 1;
			} else if (ec0 == 43) {
				i = i + 1;
			}
			var sawExpDigit = false;
			while (i < raw.length) {
				var ec = raw.charCodeAt(i);
				if (ec < 48 || ec > 57) return Err("INVALID_DECIMAL128: bad exponent in " + raw);
				sawExpDigit = true;
				expPart = expPart * 10 + (ec - 48);
				if (expPart > 100000) return Err("DECIMAL128_EXP_OVERFLOW: " + raw);
				i = i + 1;
			}
			if (!sawExpDigit) return Err("INVALID_DECIMAL128: empty exponent in " + raw);
			if (expNeg) expPart = -expPart;
		}
		if (digits.length == 0) {
			return Err("INVALID_DECIMAL128: no digits in " + raw);
		}
		// Strip leading zeros
		var nz = 0;
		while (nz < digits.length - 1 && digits.charCodeAt(nz) == 48) {
			nz = nz + 1;
		}
		digits = digits.substring(nz, digits.length);
		if (digits.length > 34) {
			return Err("DECIMAL128_PRECISION_OVERFLOW: exceeds 34 digits in " + raw);
		}
		var exp = expPart - fracDigits;
		var biasedExp = exp + 6176;
		if (biasedExp < 0 || biasedExp > 12287) {
			return Err("DECIMAL128_EXP_OUT_OF_RANGE: " + raw);
		}
		// Convert decimal digits into 8x16-bit little-endian limbs (113 bits max)
		var limbs = [0, 0, 0, 0, 0, 0, 0, 0];
		var di = 0;
		while (di < digits.length) {
			var carry = digits.charCodeAt(di) - 48;
			var li = 0;
			while (li < 8) {
				var prod = limbs[li] * 10 + carry;
				limbs[li] = prod & 0xFFFF;
				carry = prod >>> 16;
				li = li + 1;
			}
			if (carry != 0 || (limbs[7] & 0xFFFE) != 0) {
				return Err("DECIMAL128_COEFF_OVERFLOW: " + raw);
			}
			di = di + 1;
		}
		var out = Bytes.alloc(16);
		var bi = 0;
		while (bi < 7) {
			out.set(bi * 2, limbs[bi] & 0xFF);
			out.set(bi * 2 + 1, (limbs[bi] >>> 8) & 0xFF);
			bi = bi + 1;
		}
		var signBit = neg ? 1 : 0;
		out.set(14, ((biasedExp & 0x7F) << 1) | (limbs[7] & 1));
		out.set(15, (signBit << 7) | ((biasedExp >>> 7) & 0x7F));
		return Ok(out);
	}

}

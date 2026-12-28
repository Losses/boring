package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.FPHelper;
import haxe.crypto.Sha256;
import std.Console;
import std.HashMap;
import std.Result;
import beep.Ast.AssignOp;
import beep.Ast.Attr;
import beep.Ast.BinOp;
import beep.Ast.EffectKind;
import beep.Ast.EnumDecl;
import beep.Ast.Expr;
import beep.Ast.ExternDecl;
import beep.Ast.FieldDecl;
import beep.Ast.FnBody;
import beep.Ast.FnDecl;
import beep.Ast.InterfaceDecl;
import beep.Ast.IslandDecl;
import beep.Ast.IslandMember;
import beep.Ast.ModuleDecl;
import beep.Ast.NumSuffix;
import beep.Ast.Param;
import beep.Ast.Pattern;
import beep.Ast.Stmt;
import beep.Ast.StringPart;
import beep.Ast.TopDecl;
import beep.Ast.TypeExpr;
import beep.Ast.UnOp;
import beep.Ast.Visibility;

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

private typedef BbcMetaDecl = {
	declOrder:Int,
	declKind:Int,
	namePoolIdx:Int,
	capFlags:Int,
	isPub:Int
}

typedef BbcBodyConst = {
	kind:Int,
	data:Bytes
}

private typedef BbcFnBody = {
	fnIdx:Int,
	localCount:Int,
	inoutMask:Int,
	code:Bytes,
	sigName:Null<String>,
	sigDetail:Null<String>
}

private typedef BbcSmapEntry = {
	kind:Int,
	itemIdx:Int,
	line:Int,
	col:Int
}

private typedef BbcSection = {
	id:Int,
	flags:Int,
	payload:Bytes
}

private typedef CodeBuf = {
	bytes:Array<Int>,
	closureBodies:Null<Array<BbcFnBody>>,
	closureBaseIdx:Int,
	errors:Null<Array<String>>
}

/**
 * Emits Beep 1.0 Sectioned Binary IR (.bbc, formatVersion = 1) directly from Ast.ModuleDecl.
 * Uses Boring's official haxe.io.Bytes / BytesBuffer / haxe.crypto.Sha256 and std.HashMap.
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

	static function cbCreate():CodeBuf {
		return {bytes: [], closureBodies: null, closureBaseIdx: 0, errors: null};
	}

	static function countIslandFns(pisl:IslandDecl):Int {
		var count = 0;
		var pmi = 0;
		while (pmi < pisl.members.length) {
			var pm = pisl.members[pmi];
			switch (pm) {
				case IMHandler(_, _, _, _, _) | IMMethod(_):
					count = count + 1;
				case IMState(_, _) | IMInPort(_, _, _) | IMUses(_, _, _) | IMOutPort(_, _, _) | IMConst(_):
					count = count + 0;
			}
			pmi = pmi + 1;
		}
		return count;
	}

	static function preIndexExtern(pex:ExternDecl, topFnIndices:HashMap<String, Int>, preFnIdx:Int):Int {
		var next = preFnIdx;
		switch (pex.inner) {
			case DFn(pefn):
				topFnIndices.set(pefn.name, next);
				next = next + 1;
			case DRecord(_) | DEnum(_) | DInterface(_) | DImpl(_) | DTypeAlias(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
				0;
		}
		return next;
	}

	static function preIndexTopDecl(pd:TopDecl, topFnIndices:HashMap<String, Int>, preFnIdx:Int):Int {
		var next = preFnIdx;
		switch (pd) {
			case DFn(pfn):
				topFnIndices.set(pfn.name, preFnIdx);
				next = preFnIdx + 1;
			case DRecord(pr):
				next = preFnIdx + pr.methods.length;
			case DEnum(pe):
				next = preFnIdx + pe.methods.length;
			case DInterface(pi):
				next = preFnIdx + pi.methods.length;
			case DImpl(pimp):
				next = preFnIdx + pimp.methods.length;
			case DIsland(pisl):
				next = preFnIdx + countIslandFns(pisl);
			case DExtern(pex):
				next = preIndexExtern(pex, topFnIndices, preFnIdx);
			case DHostClass(phc):
				next = preFnIdx + phc.methods.length;
			case DTypeAlias(_) | DConst(_) | DGraph(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
				next = preFnIdx;
		}
		return next;
	}

	static function cbPos(cb:CodeBuf):Int {
		return cb.bytes.length;
	}

	static function cbByte(cb:CodeBuf, v:Int):Void {
		cb.bytes.push(v & 0xFF);
	}

	static function cbU32LE(cb:CodeBuf, v:Int):Void {
		cb.bytes.push(v & 0xFF);
		cb.bytes.push((v >>> 8) & 0xFF);
		cb.bytes.push((v >>> 16) & 0xFF);
		cb.bytes.push((v >>> 24) & 0xFF);
	}

	static function cbI32LE(cb:CodeBuf, v:Int):Void {
		cb.bytes.push(v & 0xFF);
		cb.bytes.push((v >>> 8) & 0xFF);
		cb.bytes.push((v >>> 16) & 0xFF);
		cb.bytes.push((v >>> 24) & 0xFF);
	}

	static function cbEmitJump(cb:CodeBuf, branchKind:Int):Int {
		cbByte(cb, OP_IF_EXPR);
		cbByte(cb, branchKind & 0xFF);
		var patchPos = cb.bytes.length;
		cbU32LE(cb, 0);
		return patchPos;
	}

	static function cbPatchJump(cb:CodeBuf, patchPos:Int, targetOffset:Int):Void {
		cb.bytes[patchPos] = targetOffset & 0xFF;
		cb.bytes[patchPos + 1] = (targetOffset >>> 8) & 0xFF;
		cb.bytes[patchPos + 2] = (targetOffset >>> 16) & 0xFF;
		cb.bytes[patchPos + 3] = (targetOffset >>> 24) & 0xFF;
	}

	static function cbToBytes(cb:CodeBuf):Bytes {
		var buf = new BytesBuffer();
		var i = 0;
		while (i < cb.bytes.length) {
			buf.addByte(cb.bytes[i]);
			i = i + 1;
		}
		return buf.getBytes();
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
		var i = 0;
		while (i < typeFns.length) {
			var tf = typeFns[i];
			if (tf.paramCount < 0 || tf.paramCount > 0xFFFF) {
				return Err("META_TYPE_FN_PARAM_COUNT_OVERFLOW: paramCount=" + Std.string(tf.paramCount) + " exceeds 0xFFFF");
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

	public static function emitDefault(mod:ModuleDecl, includeSmap:Bool):BbcEmitResult {
		return emit(mod, {
			includeSmap: includeSmap,
			untrustedPlugin: false
		});
	}

	public static function emit(mod:ModuleDecl, options:BbcEmitOptions):BbcEmitResult {
		var poolStrings:Array<String> = [];
		var poolStringMap = new HashMap<String, Int>();
		var sigDescs:Array<BbcSigDesc> = [];
		var metaDecls:Array<BbcMetaDecl> = [];
		var bodyConsts:Array<BbcBodyConst> = [];
		var bodyConstMap = new HashMap<String, Int>();
		var fnBodies:Array<BbcFnBody> = [];
		var closureBodies:Array<BbcFnBody> = [];
		var errors:Array<String> = [];
		var smapEntries:Array<BbcSmapEntry> = [];
		var stmtCounter:Int = 0;

		// Pre-pass: map top-level function names -> fnIdx matching exact lowering order
		var topFnIndices = new HashMap<String, Int>();
		var preFnIdx = 0;
		var pdi = 0;
		while (pdi < mod.decls.length) {
			var pd = mod.decls[pdi];
			preFnIdx = preIndexTopDecl(pd, topFnIndices, preFnIdx);
			pdi = pdi + 1;
		}

		var internPool = function(s:String):Int {
			var existing = poolStringMap.get(s);
			if (existing != null) {
				return existing;
			}
			var idx = poolStrings.length;
			poolStrings.push(s);
			poolStringMap.set(s, idx);
			return idx;
		};

		var addSig = function(kind:Int, name:String, detail:String):Void {
			var nIdx = internPool(name);
			var dIdx = internPool(detail);
			sigDescs.push({
				kind: kind,
				nameIdx: nIdx,
				detailIdx: dIdx
			});
		};

		var internBodyConst = function(kind:Int, raw:String):Int {
			var key = kind + ":" + raw;
			var existing = bodyConstMap.get(key);
			if (existing != null) {
				return existing;
			}
			var idx = bodyConsts.length;
			bodyConsts.push({
				kind: kind,
				data: Bytes.ofString(raw)
			});
			bodyConstMap.set(key, idx);
			return idx;
		};

		var recordStmtSmap = function(line:Int, col:Int):Void {
			if (options.includeSmap) {
				smapEntries.push({
					kind: SMAP_STMT,
					itemIdx: stmtCounter,
					line: line,
					col: col
				});
			}
			stmtCounter = stmtCounter + 1;
		};

		var lowerFn = function(fn:FnDecl, ownerName:Null<String>):Void {
			var fnIdx = fnBodies.length;
			var fullName = ownerName == null ? fn.name : (ownerName + "." + fn.name);
			var sig = formatFnSignature(fn);
			addSig(SIG_FN, fullName, sig);

			var locals = new HashMap<String, Int>();
			var nextLocal = 0;
			var inoutMask = 0;

			var pIdx = 0;
			while (pIdx < fn.params.length) {
				var p = fn.params[pIdx];
				var slot = nextLocal;
				nextLocal = nextLocal + 1;
				locals.set(p.name, slot);
				if (p.isInout) {
					if (slot >= 31) {
						errors.push("INOUT_SLOT_OVERFLOW: inout parameter slot exceeds 31-bit mask: " + Std.string(slot));
						return;
					}
					inoutMask = inoutMask | (1 << slot);
				}
				pIdx = pIdx + 1;
			}

			var code = cbCreate();
			code.closureBodies = closureBodies;
			code.closureBaseIdx = preFnIdx;
			code.errors = errors;
			var allocLocal = function(name:String):Int {
				var existing = locals.get(name);
				if (existing != null) {
					return existing;
				}
				var slot = nextLocal;
				nextLocal = nextLocal + 1;
				locals.set(name, slot);
				return slot;
			};
			var resolveFn = function(name:String):Null<Int> {
				if (locals.get(name) != null) {
					return null;
				}
				return topFnIndices.get(name);
			};

			var fnBody = fn.body;
			if (fnBody != null) {
				var nonNullBody:FnBody = fnBody;
				var blockStmts:Null<Array<Stmt>> = null;
				var retExpr:Null<Expr> = null;
				switch (nonNullBody) {
					case FBlock(stmts):
						blockStmts = stmts;
					case FExpr(expr):
						retExpr = expr;
				}
				if (blockStmts != null) {
					var stmtsNN:Array<Stmt> = blockStmts;
					if (stmtsNN.length == 0) {
						cbByte(code, OP_CONST_UNIT);
					} else {
						var sIdx = 0;
						while (sIdx < stmtsNN.length) {
							lowerStmt(stmtsNN[sIdx], code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
							sIdx = sIdx + 1;
						}
					}
					cbByte(code, OP_RETURN_EXPR);
				} else if (retExpr != null) {
					var exprNN:Expr = retExpr;
					lowerExpr(exprNN, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
					cbByte(code, OP_RETURN_EXPR);
				}
			} else {
				cbByte(code, OP_CONST_UNIT);
				cbByte(code, OP_RETURN_EXPR);
			}

			fnBodies.push({
				fnIdx: fnIdx,
				localCount: nextLocal,
				inoutMask: inoutMask,
				code: cbToBytes(code),
				sigName: fullName,
				sigDetail: sig
			});
		};

		var lowerHandler = function(islName:String, port:String, param:Null<Param>, body:Array<Stmt>):Void {
			var fnIdx = fnBodies.length;
			var code = cbCreate();
			code.closureBodies = closureBodies;
			code.closureBaseIdx = preFnIdx;
			code.errors = errors;
			var hLocals = new HashMap<String, Int>();
			var hNext = 0;
			var hAlloc = function(n:String):Int {
				var ex = hLocals.get(n);
				if (ex != null) return ex;
				var s = hNext;
				hNext = hNext + 1;
				hLocals.set(n, s);
				return s;
			};
			var hResolveFn = function(n:String):Null<Int> {
				if (hLocals.get(n) != null) {
					return null;
				}
				return topFnIndices.get(n);
			};
			if (param != null) {
				hAlloc(param.name);
			}
			var sIdx = 0;
			while (sIdx < body.length) {
				lowerStmt(body[sIdx], code, hAlloc, internBodyConst, recordStmtSmap, internPool, hResolveFn);
				sIdx = sIdx + 1;
			}
			cbByte(code, OP_CONST_UNIT);
			cbByte(code, OP_RETURN_EXPR);
			addSig(SIG_FN, islName + ".on_" + port, "handler");
			fnBodies.push({
				fnIdx: fnIdx,
				localCount: hNext,
				inoutMask: 0,
				code: cbToBytes(code),
				sigName: islName + ".on_" + port,
				sigDetail: "handler"
			});
		};

		var modName = mod.name == null ? "<anon>" : mod.name.join(".");
		var moduleNameIdx = internPool(modName);

		var _memFn = function(islName:String, mem:IslandMember):Int {
			var stateFields:Null<Array<FieldDecl>> = null;
			switch (mem) {
				case IMState(fields, _):
					stateFields = fields;
				case IMInPort(name, ty, _): addSig(SIG_FIELD, islName + ".in." + name, formatTypeExpr(ty));
				case IMUses(name, ty, _): addSig(SIG_FIELD, islName + ".uses." + name, formatTypeExpr(ty));
				case IMOutPort(name, ty, _): addSig(SIG_FIELD, islName + ".out." + name, formatTypeExpr(ty));
				case IMHandler(_, port, param, body, _): lowerHandler(islName, port, param, body);
				case IMMethod(fn): lowerFn(fn, islName);
				case IMConst(c): addSig(SIG_FIELD, islName + "." + c.name, c.ty == null ? "const" : formatTypeExpr(c.ty));
			}
			if (stateFields != null) {
				var fieldsNN:Array<FieldDecl> = stateFields;
				var fIdx = 0;
				while (fIdx < fieldsNN.length) {
					addSig(SIG_FIELD, islName + "." + fieldsNN[fIdx].name, formatTypeExpr(fieldsNN[fIdx].ty));
					fIdx = fIdx + 1;
				}
			}
			return 0;
		};

		var _exFn = function(dInner:TopDecl):Int {
			return switch (dInner) {
				case DFn(fn): lowerFn(fn, null); 0;
				case DInterface(iface): addSig(SIG_TYPE, iface.name, "extern_interface"); 0;
				case DHostClass(hc): addSig(SIG_TYPE, hc.name, "extern_host_class"); 0;
				case DRecord(_) | DEnum(_) | DImpl(_) | DTypeAlias(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_): 0;
			};
		};

		var lowerFields = function(owner:String, fields:Array<FieldDecl>):Void {
			var fIdx = 0;
			while (fIdx < fields.length) {
				var f = fields[fIdx];
				addSig(SIG_FIELD, owner + "." + f.name, formatTypeExpr(f.ty));
				fIdx = fIdx + 1;
			}
		};

		var lowerMethods = function(owner:String, methods:Array<FnDecl>):Void {
			var mIdx = 0;
			while (mIdx < methods.length) {
				lowerFn(methods[mIdx], owner);
				mIdx = mIdx + 1;
			}
		};

		var lowerIslandMembers = function(islName:String, members:Array<IslandMember>):Void {
			var memIdx = 0;
			while (memIdx < members.length) {
				_memFn(islName, members[memIdx]);
				memIdx = memIdx + 1;
			}
		};

		var lowerEnumDecl = function(e:beep.Ast.EnumDecl):Void {
			addSig(SIG_TYPE, e.name, e.isOpen ? "open_enum" : "enum");
			var vIdx = 0;
			while (vIdx < e.variants.length) {
				var v = e.variants[vIdx];
				addSig(SIG_FIELD, e.name + "." + v.name, "variant:" + v.declOrder);
				vIdx = vIdx + 1;
			}
			lowerMethods(e.name, e.methods);
		};

		var declIdx = 0;
		while (declIdx < mod.decls.length) {
			var d = mod.decls[declIdx];
			var dk = topDeclKindTag(d);
			var dName = topDeclName(d);
			var namePoolIdx = internPool(dName);
			var capFlags = topDeclCapFlags(d);
			var isPub = topDeclIsPub(d) ? 1 : 0;

			metaDecls.push({
				declOrder: declIdx,
				declKind: dk,
				namePoolIdx: namePoolIdx,
				capFlags: capFlags,
				isPub: isPub
			});

			if (options.includeSmap) {
				var sp = topDeclSpan(d);
				smapEntries.push({
					kind: SMAP_DECL,
					itemIdx: declIdx,
					line: sp.line,
					col: sp.col
				});
			}

			switch (d) {
				case DFn(fn):
					lowerFn(fn, null);
				case DRecord(r):
					addSig(SIG_TYPE, r.name, "record");
					lowerFields(r.name, r.fields);
					lowerMethods(r.name, r.methods);
				case DEnum(e):
					lowerEnumDecl(e);
				case DInterface(iface):
					addSig(SIG_TYPE, iface.name, iface.isExtern ? "extern_interface" : "interface");
					lowerMethods(iface.name, iface.methods);
				case DImpl(imp):
					var tName = formatTypeExpr(imp.target);
					addSig(SIG_TYPE, "<impl>", tName);
					lowerMethods(tName, imp.methods);
				case DTypeAlias(ta):
					addSig(SIG_TYPE, ta.name, formatTypeExpr(ta.target));
				case DIsland(isl):
					addSig(SIG_TYPE, isl.name, "island");
					lowerIslandMembers(isl.name, isl.members);
				case DExtern(ex):
					_exFn(ex.inner);
				case DHostClass(hc):
					addSig(SIG_TYPE, hc.name, "host_class");
					lowerFields(hc.name, hc.fields);
					lowerMethods(hc.name, hc.methods);
				case DConst(c):
					addSig(SIG_FIELD, c.name, c.ty == null ? "const" : formatTypeExpr(c.ty));
				case DLet(l):
					addSig(SIG_FIELD, l.name, l.ty == null ? "let" : formatTypeExpr(l.ty));
				case DGraph(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_):
					0;
			}
			declIdx = declIdx + 1;
		}

		var cbi = 0;
		while (cbi < closureBodies.length) {
			var cBody = closureBodies[cbi];
			var cName = cBody.sigName != null ? cBody.sigName : ("<lambda_" + cBody.fnIdx + ">");
			var cDetail = cBody.sigDetail != null ? cBody.sigDetail : "() -> Dyn";
			addSig(SIG_FN, cName, cDetail);
			fnBodies.push(cBody);
			cbi = cbi + 1;
		}

		if (errors.length > 0) {
			var ei = 0;
			while (ei < errors.length) {
				Console.log("BbcWriter ERROR: " + errors[ei]);
				ei = ei + 1;
			}
			return {
				bytes: Bytes.alloc(0),
				signatureHash: "",
				bodyHash: "",
				contentHash: "",
				declCount: 0,
				fnCount: 0,
				poolStringCount: 0,
				bodyConstCount: 0,
				smapEntryCount: 0,
				hasSmap: options.includeSmap
			};
		}

		// Encode META (0x0001)
		var metaBuf = new BytesBuffer();
		writeU32LE(metaBuf, moduleNameIdx);
		writeU32LE(metaBuf, metaDecls.length);
		var i = 0;
		while (i < metaDecls.length) {
			var md = metaDecls[i];
			writeU32LE(metaBuf, md.declOrder);
			metaBuf.addByte(md.declKind & 0xFF);
			writeU32LE(metaBuf, md.namePoolIdx);
			writeU16LE(metaBuf, md.capFlags);
			metaBuf.addByte(md.isPub & 0xFF);
			i = i + 1;
		}
		writeMetaTrailer(
			metaBuf,
			computeCompilerSemanticsDigest(DEFAULT_COMPILER_SEMANTICS_VERSION),
			computeTypeVmConfigDigest(DEFAULT_TVM_MAX_DEPTH, DEFAULT_TVM_MAX_FUEL, DEFAULT_TVM_MAX_CACHE, DEFAULT_TVM_MAX_KEY_LEN),
			[],
			[]
		);
		var metaBytes = metaBuf.getBytes();

		// Encode POOL (0x0002)
		var poolBuf = new BytesBuffer();
		writeU32LE(poolBuf, poolStrings.length);
		i = 0;
		while (i < poolStrings.length) {
			writeLengthPrefixedString(poolBuf, poolStrings[i]);
			i = i + 1;
		}
		writeU32LE(poolBuf, sigDescs.length);
		i = 0;
		while (i < sigDescs.length) {
			var sd = sigDescs[i];
			poolBuf.addByte(sd.kind & 0xFF);
			writeU32LE(poolBuf, sd.nameIdx);
			writeU32LE(poolBuf, sd.detailIdx);
			i = i + 1;
		}
		var poolBytes = poolBuf.getBytes();

		// Encode BODY (0x0003)
		var bodyBuf = new BytesBuffer();
		writeU32LE(bodyBuf, bodyConsts.length);
		i = 0;
		while (i < bodyConsts.length) {
			var bc = bodyConsts[i];
			bodyBuf.addByte(bc.kind & 0xFF);
			writeLengthPrefixedBytes(bodyBuf, bc.data);
			i = i + 1;
		}
		writeU32LE(bodyBuf, fnBodies.length);
		i = 0;
		while (i < fnBodies.length) {
			var fb = fnBodies[i];
			writeU32LE(bodyBuf, fb.fnIdx);
			writeU32LE(bodyBuf, fb.localCount);
			writeU32LE(bodyBuf, fb.inoutMask);
			writeLengthPrefixedBytes(bodyBuf, fb.code);
			i = i + 1;
		}
		var bodyBytes = bodyBuf.getBytes();

		// Build section list in strict order
		var sections:Array<BbcSection> = [
			{id: SEC_META, flags: 0, payload: metaBytes},
			{id: SEC_POOL, flags: 0, payload: poolBytes},
			{id: SEC_BODY, flags: 0, payload: bodyBytes}
		];

		var headerFlags = 0;
		if (options.untrustedPlugin) {
			headerFlags = headerFlags | FLAG_UNTRUSTED_PLUGIN;
		}
		if (options.includeSmap) {
			headerFlags = headerFlags | FLAG_HAS_DEBUG_SMAP;
			var smapBuf = new BytesBuffer();
			writeLengthPrefixedString(smapBuf, mod.span.file);
			writeU32LE(smapBuf, smapEntries.length);
			i = 0;
			while (i < smapEntries.length) {
				var se = smapEntries[i];
				smapBuf.addByte(se.kind & 0xFF);
				writeU32LE(smapBuf, se.itemIdx);
				writeU32LE(smapBuf, se.line);
				writeU32LE(smapBuf, se.col);
				i = i + 1;
			}
			sections.push({id: SEC_SMAP, flags: SEC_FLAG_OPTIONAL, payload: smapBuf.getBytes()});
		}

		// Compute section offsets (4-byte aligned, strictly ascending, zero padding)
		var dirEnd = HEADER_SIZE + DIR_ENTRY_SIZE * sections.length;
		var cursor = dirEnd;
		var offsets:Array<Int> = [];
		i = 0;
		while (i < sections.length) {
			offsets.push(cursor);
			cursor = align4(cursor + sections[i].payload.length);
			i = i + 1;
		}

		// Write full binary file
		var out = new BytesBuffer();
		out.addByte(MAGIC_0);
		out.addByte(MAGIC_1);
		out.addByte(MAGIC_2);
		out.addByte(MAGIC_3);
		writeU16LE(out, FORMAT_VERSION);
		writeU16LE(out, headerFlags);
		writeU16LE(out, sections.length);
		writeU16LE(out, 0);

		i = 0;
		while (i < sections.length) {
			var sec = sections[i];
			writeU16LE(out, sec.id);
			writeU16LE(out, sec.flags);
			writeU32LE(out, offsets[i]);
			writeU32LE(out, sec.payload.length);
			writeU32LE(out, 0);
			i = i + 1;
		}

		var written = dirEnd;
		i = 0;
		while (i < sections.length) {
			var sec = sections[i];
			out.add(sec.payload);
			written = written + sec.payload.length;
			var isLast = (i == sections.length - 1);
			if (!isLast) {
				var target = offsets[i + 1];
				while (written < target) {
					out.addByte(0);
					written = written + 1;
				}
			} else {
				var finalTarget = align4(written);
				while (written < finalTarget) {
					out.addByte(0);
					written = written + 1;
				}
			}
			i = i + 1;
		}

		var signatureHash = sha256Prefix16Hex([metaBytes, poolBytes]);
		var bodyHash = sha256Prefix16Hex([bodyBytes]);
		var contentHash = sha256Prefix16Hex([metaBytes, poolBytes, bodyBytes]);

		return {
			bytes: out.getBytes(),
			signatureHash: signatureHash,
			bodyHash: bodyHash,
			contentHash: contentHash,
			declCount: metaDecls.length,
			fnCount: fnBodies.length,
			poolStringCount: poolStrings.length,
			bodyConstCount: bodyConsts.length,
			smapEntryCount: smapEntries.length,
			hasSmap: options.includeSmap
		};
	}

	static function lowerStmtList(
		stmts:Array<Stmt>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var i = 0;
		while (i < stmts.length) {
			lowerStmt(stmts[i], code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			i = i + 1;
		}
	}

	static function lowerMaybeStmtList(
		stmts:Null<Array<Stmt>>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		if (stmts != null) {
			var stmtsNN:Array<Stmt> = stmts;
			lowerStmtList(stmtsNN, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
		}
	}

	static function lowerMaybeExpr(
		expr:Null<Expr>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		if (expr != null) {
			var exprNN:Expr = expr;
			lowerExpr(exprNN, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
		}
	}

	static function emitAssignOpIfNotEq(code:CodeBuf, op:AssignOp):Void {
		if (op != AEq) {
			cbByte(code, OP_BINOP);
			cbByte(code, assignBinopKind(op));
		}
	}

	static function lowerStmt(
		stmt:Stmt,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		switch (stmt) {
			case SLet(pat, _, init, elseBlock, span):
				recordStmtSmap(span.line, span.col);
				lowerExpr(init, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				var slot = allocPatternLocal(pat, allocLocal);
				cbByte(code, OP_LOCAL_LET);
				cbU32LE(code, slot);
				lowerMaybeStmtList(elseBlock, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case SVar(name, _, init, span):
				recordStmtSmap(span.line, span.col);
				lowerExpr(init, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				var slot = allocLocal(name);
				cbByte(code, OP_LOCAL_LET);
				cbU32LE(code, slot);
			case SAssign(target, op, value, span):
				recordStmtSmap(span.line, span.col);
				lowerAssignStmt(target, op, value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case SExpr(expr, span):
				recordStmtSmap(span.line, span.col);
				lowerExpr(expr, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case SReturn(value, span):
				recordStmtSmap(span.line, span.col);
				lowerMaybeExpr(value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_RETURN_EXPR);
			case SBreak(value, span):
				recordStmtSmap(span.line, span.col);
				lowerMaybeExpr(value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_BREAK);
				cbU32LE(code, 0);
			case SContinue(span):
				recordStmtSmap(span.line, span.col);
				cbByte(code, OP_CONTINUE);
				cbU32LE(code, 0);
			case SDefer(inner, span):
				recordStmtSmap(span.line, span.col);
				cbByte(code, OP_BLOCK);
				cbU32LE(code, 1);
				lowerStmt(inner, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case SFor(pat, iter, body, span):
				recordStmtSmap(span.line, span.col);
				lowerExpr(iter, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				allocPatternLocal(pat, allocLocal);
				var loopStart = cbPos(code);
				var exitJumpPos = cbEmitJump(code, IF_BRANCH_FALSE);
				lowerStmtList(body, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				var backJumpPos = cbEmitJump(code, IF_JUMP);
				cbPatchJump(code, backJumpPos, loopStart);
				var loopEnd = cbPos(code);
				cbPatchJump(code, exitJumpPos, loopEnd);
			case SWhile(cond, body, span):
				recordStmtSmap(span.line, span.col);
				var loopStart = cbPos(code);
				lowerExpr(cond, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				var exitJumpPos = cbEmitJump(code, IF_BRANCH_FALSE);
				lowerStmtList(body, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				var backJumpPos = cbEmitJump(code, IF_JUMP);
				cbPatchJump(code, backJumpPos, loopStart);
				var loopEnd = cbPos(code);
				cbPatchJump(code, exitJumpPos, loopEnd);
			case SLoop(body, span):
				recordStmtSmap(span.line, span.col);
				var loopStart = cbPos(code);
				lowerStmtList(body, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				var backJumpPos = cbEmitJump(code, IF_JUMP);
				cbPatchJump(code, backJumpPos, loopStart);
			case SCheckpoint(label, span):
				recordStmtSmap(span.line, span.col);
				lowerExpr(label, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_CALL);
				cbByte(code, CALL_HOST);
				cbU32LE(code, 1);
				cbU32LE(code, 0);
			case SEmit(port, value, span):
				recordStmtSmap(span.line, span.col);
				lowerExpr(port, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				lowerExpr(value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_CALL);
				cbByte(code, CALL_HOST);
				cbU32LE(code, 2);
				cbU32LE(code, 0);
		}
	}

	static function lowerInterpParts(
		parts:Array<StringPart>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var i = 0;
		while (i < parts.length) {
			switch (parts[i]) {
				case SPLit(text):
					var cIdx = internBodyConst(CONST_STRING, text);
					cbByte(code, OP_CONST_STRING);
					cbU32LE(code, cIdx);
				case SPExpr(sub):
					lowerExpr(sub, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			}
			i = i + 1;
		}
	}

	static function lowerCallArgs(
		args:Array<beep.Ast.NamedOrPosArg>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var i = 0;
		while (i < args.length) {
			lowerExpr(args[i].value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			i = i + 1;
		}
	}

	static function lowerExprList(
		items:Array<Expr>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var i = 0;
		while (i < items.length) {
			lowerExpr(items[i], code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			i = i + 1;
		}
	}

	static function lowerMatchArms(
		arms:Array<beep.Ast.MatchArm>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var endJumps:Array<Int> = [];
		var i = 0;
		while (i < arms.length) {
			var nextArmJump = cbEmitJump(code, IF_BRANCH_FALSE);
			lowerExpr(arms[i].body, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			var ej = cbEmitJump(code, IF_JUMP);
			endJumps.push(ej);
			var nextStart = cbPos(code);
			cbPatchJump(code, nextArmJump, nextStart);
			i = i + 1;
		}
		var matchEnd = cbPos(code);
		var j = 0;
		while (j < endJumps.length) {
			cbPatchJump(code, endJumps[j], matchEnd);
			j = j + 1;
		}
	}

	static function lowerRaceArms(
		arms:Array<beep.Ast.MatchArm>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var i = 0;
		while (i < arms.length) {
			lowerExpr(arms[i].body, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			i = i + 1;
		}
	}

	static function lowerFieldInits(
		fields:Array<beep.Ast.FieldInit>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var i = 0;
		while (i < fields.length) {
			lowerExpr(fields[i].value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			i = i + 1;
		}
	}

	static function lowerMapEntries(
		entries:Array<beep.Ast.MapEntry>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var i = 0;
		while (i < entries.length) {
			lowerExpr(entries[i].key, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			lowerExpr(entries[i].value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			i = i + 1;
		}
	}

	static function lowerIfExpr(
		cond:Expr,
		thenBranch:Array<Stmt>,
		elseBranch:Null<Expr>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		lowerExpr(cond, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
		var elseJumpPos = cbEmitJump(code, IF_BRANCH_FALSE);
		lowerStmtList(thenBranch, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
		if (elseBranch != null) {
			var endJumpPos = cbEmitJump(code, IF_JUMP);
			var elseStart = cbPos(code);
			cbPatchJump(code, elseJumpPos, elseStart);
			var elseNN:Expr = elseBranch;
			lowerExpr(elseNN, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			var endPos = cbPos(code);
			cbPatchJump(code, endJumpPos, endPos);
		} else {
			var afterThen = cbPos(code);
			cbPatchJump(code, elseJumpPos, afterThen);
		}
	}

	static function pushCodeError(code:CodeBuf, msg:String):Void {
		if (code.errors == null) {
			code.errors = [];
		}
		code.errors.push(msg);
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

	static function emitBid128OrError(raw:String, code:CodeBuf, internBodyConst:Int->String->Int):Void {
		var bidRes = encodeBid128(raw);
		switch (bidRes) {
			case Ok(bid16):
				cbByte(code, OP_CONST_DECIMAL128);
				cbByte(code, DEC128_TAG_BID128);
				var bi = 0;
				while (bi < 16) {
					cbByte(code, bid16.get(bi));
					bi = bi + 1;
				}
			case Err(msg):
				pushCodeError(code, msg);
				var cIdx = internBodyConst(CONST_DECIMAL128, raw);
				cbByte(code, OP_CONST_DECIMAL128);
				cbByte(code, DEC128_TAG_POOL_STR);
				cbU32LE(code, cIdx);
		}
	}

	static function lowerIntSuffix(raw:String, val:Int, suffix:NumSuffix, code:CodeBuf, internBodyConst:Int->String->Int):Void {
		switch (suffix) {
			case SI64:
				var pairRes = parseExactInt64Pair(raw, false);
				switch (pairRes) {
					case Ok(p):
						cbByte(code, OP_CONST_I64);
						cbI32LE(code, p.lo);
						cbI32LE(code, p.hi);
					case Err(msg):
						pushCodeError(code, msg);
						cbByte(code, OP_CONST_I64);
						cbI32LE(code, 0);
						cbI32LE(code, 0);
				}
			case SU64:
				var pairRes = parseExactInt64Pair(raw, true);
				switch (pairRes) {
					case Ok(p):
						cbByte(code, OP_CONST_I64);
						cbI32LE(code, p.lo);
						cbI32LE(code, p.hi);
					case Err(msg):
						pushCodeError(code, msg);
						cbByte(code, OP_CONST_I64);
						cbI32LE(code, 0);
						cbI32LE(code, 0);
				}
			case SF32:
				var fv32 = Std.parseFloat(raw);
				if (Math.isNaN(fv32)) {
					pushCodeError(code, "INVALID_FLOAT_LITERAL: " + raw);
					fv32 = 0.0;
				}
				var bits32 = FPHelper.floatToI32(fv32);
				cbByte(code, OP_CONST_F32);
				cbI32LE(code, bits32);
			case SF64:
				var fv64 = Std.parseFloat(raw);
				if (Math.isNaN(fv64)) {
					pushCodeError(code, "INVALID_FLOAT_LITERAL: " + raw);
					fv64 = 0.0;
				}
				var bits64 = FPHelper.doubleToI64(fv64);
				cbByte(code, OP_CONST_F64);
				cbI32LE(code, bits64.low);
				cbI32LE(code, bits64.high);
			case SDecimal:
				emitBid128OrError(raw, code, internBodyConst);
			case SNone | SMs | SSec | STick | STicks:
				cbByte(code, OP_CONST_I32);
				cbI32LE(code, val);
		}
	}

	static function lowerFloatSuffix(raw:String, suffix:NumSuffix, code:CodeBuf, internBodyConst:Int->String->Int):Void {
		switch (suffix) {
			case SDecimal:
				emitBid128OrError(raw, code, internBodyConst);
			case SF32:
				var fv32 = Std.parseFloat(raw);
				if (Math.isNaN(fv32)) {
					pushCodeError(code, "INVALID_FLOAT_LITERAL: " + raw);
					fv32 = 0.0;
				}
				var bits32 = FPHelper.floatToI32(fv32);
				cbByte(code, OP_CONST_F32);
				cbI32LE(code, bits32);
			case SNone | SMs | SSec | STick | STicks | SI64 | SU64 | SF64:
				var fv64 = Std.parseFloat(raw);
				if (Math.isNaN(fv64)) {
					pushCodeError(code, "INVALID_FLOAT_LITERAL: " + raw);
					fv64 = 0.0;
				}
				var bits64 = FPHelper.doubleToI64(fv64);
				cbByte(code, OP_CONST_F64);
				cbI32LE(code, bits64.low);
				cbI32LE(code, bits64.high);
		}
	}

	static function lowerUnaryOp(op:UnOp, code:CodeBuf):Void {
		cbByte(code, OP_UNOP);
		switch (op) {
			case UNeg:
				cbByte(code, UNOP_NEG);
			case UNot:
				cbByte(code, UNOP_NOT);
			case UBitNot:
				cbByte(code, UNOP_BIT_NOT);
		}
	}

	static function lowerBinaryExpr(
		op:BinOp,
		left:Expr,
		right:Expr,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		if (op == OpAnd) {
			lowerExpr(left, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			var shortPos = cbEmitJump(code, IF_BRANCH_FALSE);
			lowerExpr(right, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			var endPos = cbEmitJump(code, IF_JUMP);
			var falseTarget = cbPos(code);
			cbPatchJump(code, shortPos, falseTarget);
			cbByte(code, OP_CONST_BOOL);
			cbByte(code, 0);
			var endTarget = cbPos(code);
			cbPatchJump(code, endPos, endTarget);
		} else if (op == OpOr) {
			lowerExpr(left, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			var shortPos = cbEmitJump(code, IF_BRANCH_TRUE);
			lowerExpr(right, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			var endPos = cbEmitJump(code, IF_JUMP);
			var trueTarget = cbPos(code);
			cbPatchJump(code, shortPos, trueTarget);
			cbByte(code, OP_CONST_BOOL);
			cbByte(code, 1);
			var endTarget = cbPos(code);
			cbPatchJump(code, endPos, endTarget);
		} else {
			lowerExpr(left, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			lowerExpr(right, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			cbByte(code, OP_BINOP);
			cbByte(code, binopKind(op));
		}
	}

	static function lowerAssignStmt(
		target:Expr,
		op:AssignOp,
		value:Expr,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		if (op != AEq) {
			lowerExpr(target, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
		}
		lowerExpr(value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
		emitAssignOpIfNotEq(code, op);
		switch (target) {
			case EIdent(name, _):
				cbByte(code, OP_LOCAL_SET);
				cbU32LE(code, allocLocal(name));
			case EField(obj, field, _):
				lowerExpr(obj, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				var fPoolIdx = internPool(field);
				var fConstIdx = internBodyConst(CONST_STRING, field);
				cbByte(code, OP_FIELD_SET);
				cbU32LE(code, fPoolIdx);
				cbU32LE(code, fConstIdx);
			case EIndex(obj, idx, _):
				lowerExpr(obj, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				lowerExpr(idx, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_INDEX_SET);
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | ESpecial(_, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
				cbByte(code, OP_DROP_LOCAL);
				cbU32LE(code, 0);
		}
	}

	static function lowerIdentExpr(
		name:String,
		code:CodeBuf,
		allocLocal:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var fnIdx = resolveFn(name);
		if (fnIdx != null) {
			var fnIdxNN:Int = fnIdx;
			cbByte(code, OP_LAMBDA);
			cbByte(code, LAMBDA_FN_REF);
			cbU32LE(code, fnIdxNN);
		} else {
			var slot = allocLocal(name);
			cbByte(code, OP_LOCAL_GET);
			cbU32LE(code, slot);
		}
	}

	static function isPanicCallee(callee:Expr, resolveFn:String->Null<Int>):Bool {
		var isPanic = false;
		switch (callee) {
			case EIdent(cname, _):
				isPanic = (cname == "panic" && resolveFn(cname) == null);
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
				isPanic = false;
		}
		return isPanic;
	}

	static function lowerCallExpr(
		callee:Expr,
		typeArgs:Array<TypeExpr>,
		args:Array<beep.Ast.NamedOrPosArg>,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		if (isPanicCallee(callee, resolveFn)) {
			if (args.length > 0) {
				lowerExpr(args[0].value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			} else {
				cbByte(code, OP_CONST_UNIT);
			}
			cbByte(code, OP_PANIC);
		} else {
			lowerCallArgs(args, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			lowerExpr(callee, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			cbByte(code, OP_CALL);
			cbByte(code, CALL_DIRECT);
			cbU32LE(code, args.length);
			cbU32LE(code, typeArgs.length);
		}
	}

	static function lowerEInt(
		raw:String,
		suffix:beep.Ast.NumSuffix,
		code:CodeBuf,
		internBodyConst:Int->String->Int
	):Void {
		var parsed = Std.parseInt(raw);
		var val = parsed == null ? 0 : parsed;
		lowerIntSuffix(raw, val, suffix, code, internBodyConst);
	}

	static function lowerExpr(
		expr:Expr,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		switch (expr) {
			case EInt(raw, suffix, _):
				lowerEInt(raw, suffix, code, internBodyConst);
			case EFloat(raw, suffix, _):
				lowerFloatSuffix(raw, suffix, code, internBodyConst);
			case EBool(value, _):
				cbByte(code, OP_CONST_BOOL);
				cbByte(code, value ? 1 : 0);
			case EString(value, _, _):
				var cIdx = internBodyConst(CONST_STRING, value);
				cbByte(code, OP_CONST_STRING);
				cbU32LE(code, cIdx);
			case EInterpString(parts, _):
				lowerInterpParts(parts, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case EChar(value, _):
				var cIdx = internBodyConst(CONST_STRING, value);
				cbByte(code, OP_CONST_STRING);
				cbU32LE(code, cIdx);
			case EUnit(_):
				cbByte(code, OP_CONST_UNIT);
			case EIdent(name, _):
				lowerIdentExpr(name, code, allocLocal, resolveFn);
			case ESpecial(name, _):
				var cIdx = internBodyConst(CONST_STRING, name);
				cbByte(code, OP_CONST_STRING);
				cbU32LE(code, cIdx);
			case EField(obj, field, _):
				lowerExpr(obj, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				var fPoolIdx = internPool(field);
				var fConstIdx = internBodyConst(CONST_STRING, field);
				cbByte(code, OP_FIELD_GET);
				cbU32LE(code, fPoolIdx);
				cbU32LE(code, fConstIdx);
			case EIndex(obj, index, _):
				lowerExpr(obj, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				lowerExpr(index, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_INDEX_GET);
			case ECall(callee, typeArgs, args, _):
				lowerCallExpr(callee, typeArgs, args, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case EUnary(op, operand, _):
				lowerExpr(operand, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				lowerUnaryOp(op, code);
			case EBinary(op, left, right, _):
				lowerBinaryExpr(op, left, right, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case ETry(operand, _):
				lowerExpr(operand, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_RESULT_ERR);
				cbU32LE(code, 0);
			case EAwait(operand, _):
				lowerExpr(operand, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_CALL);
				cbByte(code, CALL_HOST);
				cbU32LE(code, 1);
				cbU32LE(code, 0);
			case EBlock(stmts, tail, _):
				lowerStmtList(stmts, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				lowerMaybeExpr(tail, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case EIf(cond, thenBranch, elseBranch, _):
				lowerIfExpr(cond, thenBranch, elseBranch, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case EMatch(scrutinee, arms, _):
				lowerExpr(scrutinee, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_MATCH_VARIANT);
				cbU32LE(code, arms.length);
				lowerMatchArms(arms, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case ERace(arms, _):
				cbByte(code, OP_FAULT_BOUNDARY);
				cbByte(code, 0);
				lowerRaceArms(arms, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case EClosure(params, _, _, body, _):
				lowerClosureExpr(params, body, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case ERecordInit(_, fields, _):
				lowerFieldInits(fields, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_RECORD_NEW);
				cbU32LE(code, fields.length);
				emitRecordFieldNames(fields, code, internPool);
			case EArray(items, _):
				lowerExprList(items, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_ARRAY_NEW);
				cbByte(code, COLL_ARRAY);
				cbU32LE(code, items.length);
			case ETuple(items, _):
				lowerExprList(items, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_TUPLE_NEW);
				cbU32LE(code, items.length);
				emitTupleFieldNames(items.length, code, internPool);
			case EMap(entries, _):
				lowerMapEntries(entries, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_MAP_NEW);
				cbU32LE(code, entries.length);
			case EReturn(value, _):
				lowerMaybeExpr(value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_RETURN_EXPR);
			case EBreak(value, _):
				lowerMaybeExpr(value, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_BREAK);
				cbU32LE(code, 0);
			case EContinue(_):
				cbByte(code, OP_CONTINUE);
				cbU32LE(code, 0);
			case EAs(inner, _, _):
				lowerExpr(inner, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_CAST_NUMERIC);
				cbByte(code, CAST_FROM);
			case EFlowBlock(name, mode, body, _):
				var nameIdx = internBodyConst(CONST_STRING, name);
				var modeStr = mode == null ? "" : mode;
				var modeIdx = internBodyConst(CONST_STRING, modeStr);
				cbByte(code, OP_CONST_STRING);
				cbU32LE(code, nameIdx);
				cbByte(code, OP_CONST_STRING);
				cbU32LE(code, modeIdx);
				cbByte(code, OP_BLOCK);
				cbU32LE(code, body.length);
				lowerStmtList(body, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
			case ESpawn(target, _):
				lowerExpr(target, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_CALL);
				cbByte(code, CALL_HOST);
				cbU32LE(code, 1);
				cbU32LE(code, 0);
			case ECancelFlow(name, _):
				var nameIdx = internBodyConst(CONST_STRING, name);
				cbByte(code, OP_CONST_STRING);
				cbU32LE(code, nameIdx);
				cbByte(code, OP_CALL);
				cbByte(code, CALL_HOST);
				cbU32LE(code, 1);
				cbU32LE(code, 0);
			case EJoin(handle, _):
				lowerExpr(handle, code, allocLocal, internBodyConst, recordStmtSmap, internPool, resolveFn);
				cbByte(code, OP_CALL);
				cbByte(code, CALL_HOST);
				cbU32LE(code, 1);
				cbU32LE(code, 0);
		}
	}

	static function cloneStrBound(src:HashMap<String, Bool>, keys:Array<String>):{map:HashMap<String, Bool>, keys:Array<String>} {
		var dst = new HashMap<String, Bool>();
		var dstKeys:Array<String> = [];
		var i = 0;
		while (i < keys.length) {
			var k = keys[i];
			if (src.exists(k)) {
				dst.set(k, true);
				dstKeys.push(k);
			}
			i = i + 1;
		}
		return {map: dst, keys: dstKeys};
	}

	static function addStrBound(map:HashMap<String, Bool>, keys:Array<String>, name:String):Void {
		if (!map.exists(name)) {
			map.set(name, true);
			keys.push(name);
		}
	}

	static function collectPatBindings(pat:Pattern, map:HashMap<String, Bool>, keys:Array<String>):Void {
		switch (pat) {
			case PWildcard(_) | PLit(_, _):
			case PIdent(name, _):
				addStrBound(map, keys, name);
			case PTuple(items, _):
				var i = 0;
				while (i < items.length) {
					collectPatBindings(items[i], map, keys);
					i = i + 1;
				}
			case PVariant(_, args, named, _):
				var i = 0;
				while (i < args.length) {
					collectPatBindings(args[i], map, keys);
					i = i + 1;
				}
				i = 0;
				while (i < named.length) {
					var p = named[i].pat;
					if (p != null) {
						var pNN:Pattern = p;
						collectPatBindings(pNN, map, keys);
					} else {
						addStrBound(map, keys, named[i].name);
					}
					i = i + 1;
				}
			case PRecord(_, fields, _, _):
				var i = 0;
				while (i < fields.length) {
					var p = fields[i].pat;
					if (p != null) {
						var pNN:Pattern = p;
						collectPatBindings(pNN, map, keys);
					} else {
						addStrBound(map, keys, fields[i].name);
					}
					i = i + 1;
				}
			case POr(left, right, _):
				collectPatBindings(left, map, keys);
				collectPatBindings(right, map, keys);
		}
	}

	static function collectStmtFreeVars(
		stmts:Array<Stmt>,
		bound:HashMap<String, Bool>,
		boundKeys:Array<String>,
		seen:HashMap<String, Bool>,
		captures:Array<String>,
		resolveFn:String->Null<Int>
	):Void {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SLet(pat, _, init, elseBlock, _):
					collectExprFreeVars(init, bound, boundKeys, seen, captures, resolveFn);
					if (elseBlock != null) {
						var elseNN:Array<Stmt> = elseBlock;
						var elseScope = cloneStrBound(bound, boundKeys);
						collectStmtFreeVars(elseNN, elseScope.map, elseScope.keys, seen, captures, resolveFn);
					}
					collectPatBindings(pat, bound, boundKeys);
				case SVar(name, _, init, _):
					collectExprFreeVars(init, bound, boundKeys, seen, captures, resolveFn);
					addStrBound(bound, boundKeys, name);
				case SAssign(target, _, value, _):
					collectExprFreeVars(target, bound, boundKeys, seen, captures, resolveFn);
					collectExprFreeVars(value, bound, boundKeys, seen, captures, resolveFn);
				case SExpr(expr, _):
					collectExprFreeVars(expr, bound, boundKeys, seen, captures, resolveFn);
				case SReturn(value, _):
					if (value != null) {
						var valNN:Expr = value;
						collectExprFreeVars(valNN, bound, boundKeys, seen, captures, resolveFn);
					}
				case SBreak(value, _):
					if (value != null) {
						var valNN:Expr = value;
						collectExprFreeVars(valNN, bound, boundKeys, seen, captures, resolveFn);
					}
				case SContinue(_):
				case SDefer(inner, _):
					var one:Array<Stmt> = [inner];
					var deferScope = cloneStrBound(bound, boundKeys);
					collectStmtFreeVars(one, deferScope.map, deferScope.keys, seen, captures, resolveFn);
				case SFor(pat, iter, body, _):
					collectExprFreeVars(iter, bound, boundKeys, seen, captures, resolveFn);
					var forScope = cloneStrBound(bound, boundKeys);
					collectPatBindings(pat, forScope.map, forScope.keys);
					collectStmtFreeVars(body, forScope.map, forScope.keys, seen, captures, resolveFn);
				case SWhile(cond, body, _):
					collectExprFreeVars(cond, bound, boundKeys, seen, captures, resolveFn);
					var whileScope = cloneStrBound(bound, boundKeys);
					collectStmtFreeVars(body, whileScope.map, whileScope.keys, seen, captures, resolveFn);
				case SLoop(body, _):
					var loopScope = cloneStrBound(bound, boundKeys);
					collectStmtFreeVars(body, loopScope.map, loopScope.keys, seen, captures, resolveFn);
				case SCheckpoint(label, _):
					collectExprFreeVars(label, bound, boundKeys, seen, captures, resolveFn);
				case SEmit(port, value, _):
					collectExprFreeVars(port, bound, boundKeys, seen, captures, resolveFn);
					collectExprFreeVars(value, bound, boundKeys, seen, captures, resolveFn);
			}
			i = i + 1;
		}
	}

	static function collectExprFreeVars(
		expr:Expr,
		bound:HashMap<String, Bool>,
		boundKeys:Array<String>,
		seen:HashMap<String, Bool>,
		captures:Array<String>,
		resolveFn:String->Null<Int>
	):Void {
		switch (expr) {
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EChar(_, _) | EUnit(_) | ESpecial(_, _) | EContinue(_):
			case EIdent(name, _):
				if (!bound.exists(name) && !seen.exists(name) && resolveFn(name) == null) {
					seen.set(name, true);
					captures.push(name);
				}
			case EInterpString(parts, _):
				var i = 0;
				while (i < parts.length) {
					switch (parts[i]) {
						case SPLit(_):
						case SPExpr(sub):
							collectExprFreeVars(sub, bound, boundKeys, seen, captures, resolveFn);
					}
					i = i + 1;
				}
			case EField(obj, _, _):
				collectExprFreeVars(obj, bound, boundKeys, seen, captures, resolveFn);
			case EIndex(obj, idx, _):
				collectExprFreeVars(obj, bound, boundKeys, seen, captures, resolveFn);
				collectExprFreeVars(idx, bound, boundKeys, seen, captures, resolveFn);
			case ECall(callee, _, args, _):
				collectExprFreeVars(callee, bound, boundKeys, seen, captures, resolveFn);
				var i = 0;
				while (i < args.length) {
					collectExprFreeVars(args[i].value, bound, boundKeys, seen, captures, resolveFn);
					i = i + 1;
				}
			case EUnary(_, operand, _):
				collectExprFreeVars(operand, bound, boundKeys, seen, captures, resolveFn);
			case EBinary(_, left, right, _):
				collectExprFreeVars(left, bound, boundKeys, seen, captures, resolveFn);
				collectExprFreeVars(right, bound, boundKeys, seen, captures, resolveFn);
			case ETry(operand, _) | EAwait(operand, _) | EAs(operand, _, _) | ESpawn(operand, _) | EJoin(operand, _):
				collectExprFreeVars(operand, bound, boundKeys, seen, captures, resolveFn);
			case ECancelFlow(_, _):
			case EBlock(stmts, tail, _):
				var blockScope = cloneStrBound(bound, boundKeys);
				collectStmtFreeVars(stmts, blockScope.map, blockScope.keys, seen, captures, resolveFn);
				if (tail != null) {
					var tailNN:Expr = tail;
					collectExprFreeVars(tailNN, blockScope.map, blockScope.keys, seen, captures, resolveFn);
				}
			case EIf(cond, thenBranch, elseBranch, _):
				collectExprFreeVars(cond, bound, boundKeys, seen, captures, resolveFn);
				var thenScope = cloneStrBound(bound, boundKeys);
				collectStmtFreeVars(thenBranch, thenScope.map, thenScope.keys, seen, captures, resolveFn);
				if (elseBranch != null) {
					var elseNN:Expr = elseBranch;
					var elseScope = cloneStrBound(bound, boundKeys);
					collectExprFreeVars(elseNN, elseScope.map, elseScope.keys, seen, captures, resolveFn);
				}
			case EMatch(scrutinee, arms, _):
				collectExprFreeVars(scrutinee, bound, boundKeys, seen, captures, resolveFn);
				var i = 0;
				while (i < arms.length) {
					var armScope = cloneStrBound(bound, boundKeys);
					collectPatBindings(arms[i].pattern, armScope.map, armScope.keys);
					var g = arms[i].guard;
					if (g != null) {
						var gNN:Expr = g;
						collectExprFreeVars(gNN, armScope.map, armScope.keys, seen, captures, resolveFn);
					}
					collectExprFreeVars(arms[i].body, armScope.map, armScope.keys, seen, captures, resolveFn);
					i = i + 1;
				}
			case ERace(arms, _):
				var i = 0;
				while (i < arms.length) {
					var armScope = cloneStrBound(bound, boundKeys);
					collectPatBindings(arms[i].pattern, armScope.map, armScope.keys);
					collectExprFreeVars(arms[i].body, armScope.map, armScope.keys, seen, captures, resolveFn);
					i = i + 1;
				}
			case EClosure(innerParams, _, _, innerBody, _):
				var innerScope = cloneStrBound(bound, boundKeys);
				var i = 0;
				while (i < innerParams.length) {
					addStrBound(innerScope.map, innerScope.keys, innerParams[i].name);
					i = i + 1;
				}
				switch (innerBody) {
					case FBlock(stmts):
						collectStmtFreeVars(stmts, innerScope.map, innerScope.keys, seen, captures, resolveFn);
					case FExpr(e):
						collectExprFreeVars(e, innerScope.map, innerScope.keys, seen, captures, resolveFn);
				}
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					collectExprFreeVars(fields[i].value, bound, boundKeys, seen, captures, resolveFn);
					i = i + 1;
				}
			case EArray(items, _) | ETuple(items, _):
				var i = 0;
				while (i < items.length) {
					collectExprFreeVars(items[i], bound, boundKeys, seen, captures, resolveFn);
					i = i + 1;
				}
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					collectExprFreeVars(entries[i].key, bound, boundKeys, seen, captures, resolveFn);
					collectExprFreeVars(entries[i].value, bound, boundKeys, seen, captures, resolveFn);
					i = i + 1;
				}
			case EReturn(value, _) | EBreak(value, _):
				if (value != null) {
					var valNN:Expr = value;
					collectExprFreeVars(valNN, bound, boundKeys, seen, captures, resolveFn);
				}
			case EFlowBlock(_, _, body, _):
				var flowScope = cloneStrBound(bound, boundKeys);
				collectStmtFreeVars(body, flowScope.map, flowScope.keys, seen, captures, resolveFn);
		}
	}

	static function lowerClosureExpr(
		params:Array<Param>,
		body:FnBody,
		code:CodeBuf,
		allocLocal:String->Int,
		internBodyConst:Int->String->Int,
		recordStmtSmap:Int->Int->Void,
		internPool:String->Int,
		resolveFn:String->Null<Int>
	):Void {
		var cBodies = code.closureBodies;
		if (cBodies == null) {
			cbByte(code, OP_CONST_UNIT);
			return;
		}
		var bound = new HashMap<String, Bool>();
		var boundKeys:Array<String> = [];
		var pi = 0;
		while (pi < params.length) {
			addStrBound(bound, boundKeys, params[pi].name);
			pi = pi + 1;
		}
		var seen = new HashMap<String, Bool>();
		var captures:Array<String> = [];
		switch (body) {
			case FBlock(stmts):
				collectStmtFreeVars(stmts, bound, boundKeys, seen, captures, resolveFn);
			case FExpr(expr):
				collectExprFreeVars(expr, bound, boundKeys, seen, captures, resolveFn);
		}

		var closureFnIdx = code.closureBaseIdx + cBodies.length;
		var sigParts:Array<String> = [];
		var sci = 0;
		while (sci < captures.length) {
			sigParts.push("Dyn");
			sci = sci + 1;
		}
		var spi = 0;
		while (spi < params.length) {
			var pty = params[spi].ty;
			sigParts.push(pty == null ? "Dyn" : formatTypeExpr(pty));
			spi = spi + 1;
		}
		var placeholder:BbcFnBody = {
			fnIdx: closureFnIdx,
			localCount: 0,
			inoutMask: 0,
			code: Bytes.alloc(0),
			sigName: "<lambda_" + closureFnIdx + ">",
			sigDetail: "(" + sigParts.join(", ") + ") -> Dyn"
		};
		cBodies.push(placeholder);

		var cLocals = new HashMap<String, Int>();
		var cNext = 0;
		var cInoutMask = 0;
		var ci = 0;
		while (ci < captures.length) {
			cLocals.set(captures[ci], cNext);
			cNext = cNext + 1;
			ci = ci + 1;
		}
		pi = 0;
		while (pi < params.length) {
			var p = params[pi];
			var slot = cNext;
			cNext = cNext + 1;
			cLocals.set(p.name, slot);
			if (p.isInout) {
				if (slot >= 31) {
					var errs = code.errors;
					if (errs != null) {
						errs.push("INOUT_SLOT_OVERFLOW: inout parameter slot exceeds 31-bit mask: " + Std.string(slot));
					}
					return;
				}
				cInoutMask = cInoutMask | (1 << slot);
			}
			pi = pi + 1;
		}

		var cCode = cbCreate();
		cCode.closureBodies = cBodies;
		cCode.closureBaseIdx = code.closureBaseIdx;
		cCode.errors = code.errors;
		var cAlloc = function(n:String):Int {
			var ex = cLocals.get(n);
			if (ex != null) return ex;
			var s = cNext;
			cNext = cNext + 1;
			cLocals.set(n, s);
			return s;
		};
		var cResolveFn = function(n:String):Null<Int> {
			if (cLocals.get(n) != null) return null;
			return resolveFn(n);
		};
		switch (body) {
			case FBlock(stmts):
				if (stmts.length == 0) {
					cbByte(cCode, OP_CONST_UNIT);
				} else {
					lowerStmtList(stmts, cCode, cAlloc, internBodyConst, recordStmtSmap, internPool, cResolveFn);
				}
				cbByte(cCode, OP_RETURN_EXPR);
			case FExpr(expr):
				lowerExpr(expr, cCode, cAlloc, internBodyConst, recordStmtSmap, internPool, cResolveFn);
				cbByte(cCode, OP_RETURN_EXPR);
		}

		placeholder.localCount = cNext;
		placeholder.inoutMask = cInoutMask;
		placeholder.code = cbToBytes(cCode);

		if (captures.length == 0) {
			cbByte(code, OP_LAMBDA);
			cbByte(code, LAMBDA_FN_REF);
			cbU32LE(code, closureFnIdx);
		} else {
			ci = 0;
			while (ci < captures.length) {
				cbByte(code, OP_LOCAL_GET);
				cbU32LE(code, allocLocal(captures[ci]));
				ci = ci + 1;
			}
			cbByte(code, OP_CONST_I32);
			cbU32LE(code, closureFnIdx);
			cbByte(code, OP_LAMBDA);
			cbByte(code, LAMBDA_CLOSURE);
			cbU32LE(code, captures.length);
		}
	}

	static function emitRecordFieldNames(fields:Array<beep.Ast.FieldInit>, code:CodeBuf, internPool:String->Int):Void {
		var fi = 0;
		while (fi < fields.length) {
			cbU32LE(code, internPool(fields[fi].name));
			fi = fi + 1;
		}
	}

	static function emitTupleFieldNames(count:Int, code:CodeBuf, internPool:String->Int):Void {
		var ti = 0;
		while (ti < count) {
			cbU32LE(code, internPool("_" + ti));
			ti = ti + 1;
		}
	}

	static function cmpOpKind(op:BinOp):Int {
		return switch (op) {
			case OpEq: CMP_EQ;
			case OpNotEq: CMP_NE;
			case OpLt: CMP_LT;
			case OpLtEq: CMP_LE;
			case OpGt: CMP_GT;
			case OpGtEq: CMP_GE;
			case OpIs | OpSpaceship | OpAdd | OpSub | OpMul | OpDiv | OpMod | OpPipe | OpRange | OpRangeEq | OpOr | OpAnd | OpBitOr | OpBitXor | OpBitAnd | OpShl | OpShr | OpUShr | OpNullCoalesce: CMP_EQ;
		};
	}

	static function allocPatternLocal(pat:Pattern, allocLocal:String->Int):Int {
		return switch (pat) {
			case PIdent(name, _): allocLocal(name);
			case PWildcard(_) | PLit(_, _) | PTuple(_, _) | PVariant(_, _, _, _) | PRecord(_, _, _, _) | POr(_, _, _): allocLocal("_");
		};
	}

	static function assignBinopKind(op:AssignOp):Int {
		return switch (op) {
			case AEq: BINOP_ADD;
			case APlusEq: BINOP_ADD;
			case AMinusEq: BINOP_SUB;
			case AStarEq: BINOP_MUL;
			case ASlashEq: BINOP_DIV;
			case APercentEq: BINOP_REM;
		};
	}

	static function binopKind(op:BinOp):Int {
		return switch (op) {
			case OpAdd: BINOP_ADD;
			case OpSub: BINOP_SUB;
			case OpMul: BINOP_MUL;
			case OpDiv: BINOP_DIV;
			case OpMod: BINOP_REM;
			case OpEq: BINOP_EQ;
			case OpNotEq: BINOP_NE;
			case OpLt: BINOP_LT;
			case OpLtEq: BINOP_LE;
			case OpGt: BINOP_GT;
			case OpGtEq: BINOP_GE;
			case OpBitAnd: BINOP_BIT_AND;
			case OpBitOr: BINOP_BIT_OR;
			case OpBitXor: BINOP_BIT_XOR;
			case OpShl: BINOP_SHL;
			case OpShr: BINOP_SHR;
			case OpUShr: BINOP_USHR;
			case OpPipe: BINOP_PIPE;
			case OpRange: BINOP_RANGE;
			case OpRangeEq: BINOP_RANGE_EQ;
			case OpSpaceship: BINOP_SPACESHIP;
			case OpNullCoalesce: BINOP_COALESCE;
			case OpIs: BINOP_IS;
			case OpOr | OpAnd: BINOP_EQ;
		};
	}

	static function hasAttr(attrs:Array<Attr>, name:String):Bool {
		var i = 0;
		while (i < attrs.length) {
			if (attrs[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function attrCapFlags(attrs:Array<Attr>):Int {
		var flags = 0;
		if (hasAttr(attrs, "pureHost")) flags = flags | CAP_PURE_HOST;
		if (hasAttr(attrs, "sendable")) flags = flags | CAP_SENDABLE;
		if (hasAttr(attrs, "sealed")) flags = flags | CAP_SEALED;
		return flags;
	}

	static function fnCapFlags(fn:FnDecl):Int {
		var f = attrCapFlags(fn.attrs);
		if (fn.isExtern) f = f | CAP_EXTERN;
		if (fn.effect == EWrites) f = f | CAP_WRITES;
		return f;
	}

	static function enumCapFlags(e:EnumDecl):Int {
		var f = attrCapFlags(e.attrs);
		if (!e.isOpen) f = f | CAP_SEALED;
		return f;
	}

	static function ifaceCapFlags(iface:InterfaceDecl):Int {
		var f = attrCapFlags(iface.attrs);
		if (iface.isExtern) f = f | CAP_EXTERN;
		return f;
	}

	static function externCapFlags(ex:ExternDecl):Int {
		return CAP_EXTERN | attrCapFlags(ex.attrs) | topDeclCapFlags(ex.inner);
	}

	static function topDeclCapFlags(d:TopDecl):Int {
		var out = 0;
		switch (d) {
			case DFn(fn): out = fnCapFlags(fn);
			case DRecord(r): out = attrCapFlags(r.attrs);
			case DEnum(e): out = enumCapFlags(e);
			case DInterface(iface): out = ifaceCapFlags(iface);
			case DImpl(imp): out = attrCapFlags(imp.attrs);
			case DTypeAlias(ta): out = attrCapFlags(ta.attrs);
			case DConst(c): out = attrCapFlags(c.attrs);
			case DIsland(isl): out = attrCapFlags(isl.attrs);
			case DGraph(g): out = attrCapFlags(g.attrs);
			case DExtern(ex): out = externCapFlags(ex);
			case DHostClass(hc): out = attrCapFlags(hc.attrs);
			case DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_): out = 0;
		}
		return out;
	}

	static function topDeclIsPub(d:TopDecl):Bool {
		var vis:Visibility = switch (d) {
			case DFn(x): x.vis;
			case DRecord(x): x.vis;
			case DEnum(x): x.vis;
			case DInterface(x): x.vis;
			case DTypeAlias(x): x.vis;
			case DConst(x): x.vis;
			case DIsland(x): x.vis;
			case DGraph(x): x.vis;
			case DExtern(x): x.vis;
			case DHostClass(x): x.vis;
			case DHost(x): x.vis;
			case DBudget(x): x.vis;
			case DLet(x): x.vis;
			case DImpl(_) | DFrom(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_): VPrivate;
		};
		return vis == VPublic;
	}

	static function topDeclKindTag(d:TopDecl):Int {
		return switch (d) {
			case DFn(_): DK_FN;
			case DRecord(_): DK_RECORD;
			case DEnum(_): DK_ENUM;
			case DInterface(_): DK_INTERFACE;
			case DImpl(_): DK_IMPL;
			case DTypeAlias(_): DK_TYPE_ALIAS;
			case DConst(_): DK_CONST;
			case DIsland(_): DK_ISLAND;
			case DGraph(_): DK_GRAPH;
			case DExtern(_): DK_EXTERN;
			case DHostClass(_): DK_HOST_CLASS;
			case DHost(_): DK_HOST;
			case DFrom(_): DK_FROM;
			case DBudget(_): DK_BUDGET;
			case DDomain(_): DK_DOMAIN;
			case DSlot(_): DK_SLOT;
			case DAdapter(_): DK_ADAPTER;
			case DPlugin(_): DK_PLUGIN;
			case DLoad(_): DK_LOAD;
			case DProject(_): DK_PROJECT;
			case DLet(_): DK_LET;
		};
	}

	static function topDeclName(d:TopDecl):String {
		return switch (d) {
			case DFn(x): x.name;
			case DRecord(x): x.name;
			case DEnum(x): x.name;
			case DInterface(x): x.name;
			case DImpl(_): "<impl>";
			case DTypeAlias(x): x.name;
			case DConst(x): x.name;
			case DIsland(x): x.name;
			case DGraph(x): x.name;
			case DExtern(x): topDeclName(x.inner);
			case DHostClass(x): x.name;
			case DHost(x): x.name;
			case DFrom(_): "<from>";
			case DBudget(x): x.name;
			case DDomain(x): x.name;
			case DSlot(x): x.name;
			case DAdapter(x): x.name;
			case DPlugin(x): x.name;
			case DLoad(x): x.pluginName + "->" + x.slotName;
			case DProject(_): "<project>";
			case DLet(x): x.name;
		};
	}

	static function topDeclSpan(d:TopDecl):beep.Ast.Span {
		return switch (d) {
			case DFn(x): x.span;
			case DRecord(x): x.span;
			case DEnum(x): x.span;
			case DInterface(x): x.span;
			case DImpl(x): x.span;
			case DTypeAlias(x): x.span;
			case DConst(x): x.span;
			case DIsland(x): x.span;
			case DGraph(x): x.span;
			case DExtern(x): x.span;
			case DHostClass(x): x.span;
			case DHost(x): x.span;
			case DFrom(x): x.span;
			case DBudget(x): x.span;
			case DDomain(x): x.span;
			case DSlot(x): x.span;
			case DAdapter(x): x.span;
			case DPlugin(x): x.span;
			case DLoad(x): x.span;
			case DProject(x): x.span;
			case DLet(x): x.span;
		};
	}

	static function formatFnSignature(fn:FnDecl):String {
		var sb = "";
		if (fn.isFlow) sb = sb + "flow ";
		sb = sb + "fn(";
		var i = 0;
		while (i < fn.params.length) {
			if (i > 0) sb = sb + ",";
			var p = fn.params[i];
			if (p.isInout) sb = sb + "inout ";
			sb = sb + (p.ty == null ? "_" : formatTypeExpr(p.ty));
			i = i + 1;
		}
		sb = sb + ")->";
		sb = sb + (fn.retType == null ? "Unit" : formatTypeExpr(fn.retType));
		return sb;
	}

	static function formatTypeList(items:Array<TypeExpr>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < items.length) {
			parts.push(formatTypeExpr(items[i]));
			i = i + 1;
		}
		return parts.join(",");
	}

	static function formatFieldList(fields:Array<FieldDecl>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			parts.push(f.name + ":" + formatTypeExpr(f.ty));
			i = i + 1;
		}
		return parts.join(",");
	}

	static function formatTypeMatchArms(arms:Array<beep.Ast.TypeMatchArm>):String {
		var ap:Array<String> = [];
		var ai = 0;
		while (ai < arms.length) {
			ap.push(formatTypeExpr(arms[ai].pattern) + "=>" + formatTypeExpr(arms[ai].body));
			ai = ai + 1;
		}
		return ap.join(",");
	}

	static function formatTypeExpr(ty:TypeExpr):String {
		var out = "";
		switch (ty) {
			case TyNamed(path, args, _):
				var base = path.join(".");
				out = args.length == 0 ? base : base + "<" + formatTypeList(args) + ">";
			case TyFn(params, ret, isFlow, _):
				out = (isFlow ? "flow " : "") + "(" + formatTypeList(params) + ")->" + formatTypeExpr(ret);
			case TyTuple(items, _):
				out = "(" + formatTypeList(items) + ")";
			case TyDyn(iface, _):
				out = "dyn " + formatTypeExpr(iface);
			case TyRecord(fields, _):
				out = "{" + formatFieldList(fields) + "}";
			case TyUnion(left, right, _):
				out = formatTypeExpr(left) + "|" + formatTypeExpr(right);
			case TyPlus(left, right, _):
				out = formatTypeExpr(left) + "+" + formatTypeExpr(right);
			case TyMinus(left, keys, _):
				out = formatTypeExpr(left) + "-{" + keys.join(",") + "}";
			case TyLiteral(raw, _):
				out = raw;
			case TyInout(inner, _):
				out = "inout " + formatTypeExpr(inner);
			case TyCall(name, args, _):
				out = name + "(" + formatTypeList(args) + ")";
			case TyArrayLit(items, _):
				out = "[" + formatTypeList(items) + "]";
			case TyMatch(scrutinee, arms, _):
				out = "match " + formatTypeExpr(scrutinee) + "{" + formatTypeMatchArms(arms) + "}";
			case TySelf(_):
				out = "Self";
			case TyUnit(_):
				out = "Unit";
		}
		return out;
	}
}

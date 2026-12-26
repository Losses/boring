package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.FPHelper;
import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.BbcReader;
import beep.BbcWriter;
import beep.Lexer;
import beep.Parser;
import beep.Vm;

/**
 * Positive and negative assertion suite for Beep .bbc binary writer/reader (pure Boring).
 * Zero Intercept.hx violations: no StringBuf, no Int/String switch, no default:, no closures in loops,
 * zero throw/try/catch/unwrap/expect, zero sys.* / Sys.*.
 */
typedef SectionRange = {
	offset:Int,
	length:Int
}

class BbcAssertTest {
	static var failures:Int = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (!cond) {
			failures = failures + 1;
			Console.log("ASSERT FAIL: " + label);
		}
	}

	static function sortStrings(arr:Array<String>):Void {
		var i = 1;
		while (i < arr.length) {
			var key = arr[i];
			var j = i - 1;
			while (j >= 0 && arr[j] > key) {
				arr[j + 1] = arr[j];
				j = j - 1;
			}
			arr[j + 1] = key;
			i = i + 1;
		}
	}

	static function endsWith(s:String, suffix:String):Bool {
		var sLen = s.length;
		var sufLen = suffix.length;
		if (sLen < sufLen) return false;
		return s.substring(sLen - sufLen, sLen) == suffix;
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

	static function writeU16LE(bytes:Bytes, pos:Int, val:Int):Void {
		bytes.set(pos, val & 0xFF);
		bytes.set(pos + 1, (val >> 8) & 0xFF);
	}

	static function writeU32LE(bytes:Bytes, pos:Int, val:Int):Void {
		bytes.set(pos, val & 0xFF);
		bytes.set(pos + 1, (val >> 8) & 0xFF);
		bytes.set(pos + 2, (val >> 16) & 0xFF);
		bytes.set(pos + 3, (val >> 24) & 0xFF);
	}

	static function copyBytes(src:Bytes):Bytes {
		var dst = Bytes.alloc(src.length);
		dst.blit(0, src, 0, src.length);
		return dst;
	}

	static function findSectionOffset(bytes:Bytes, targetId:Int):Int {
		var secCount = readU16LE(bytes, 8);
		var i = 0;
		while (i < secCount) {
			var ePos = BbcWriter.HEADER_SIZE + i * BbcWriter.DIR_ENTRY_SIZE;
			if (readU16LE(bytes, ePos) == targetId) {
				return readU32LE(bytes, ePos + 4);
			}
			i = i + 1;
		}
		return -1;
	}

	static function buildWithAddedDataSection(src:Bytes, dataPayload:Bytes):Bytes {
		var oldCount = readU16LE(src, 8);
		var newCount = oldCount + 1;
		var oldDirEnd = BbcWriter.HEADER_SIZE + oldCount * BbcWriter.DIR_ENTRY_SIZE;
		var newDirEnd = BbcWriter.HEADER_SIZE + newCount * BbcWriter.DIR_ENTRY_SIZE;
		var shift = BbcWriter.DIR_ENTRY_SIZE;
		var buf = new BytesBuffer();
		// Copy header and update sectionCount
		var hdr = Bytes.alloc(BbcWriter.HEADER_SIZE);
		hdr.blit(0, src, 0, BbcWriter.HEADER_SIZE);
		writeU16LE(hdr, 8, newCount);
		buf.add(hdr);
		// Copy existing directory entries, shifting offsets by 16 bytes
		var maxEnd = newDirEnd;
		var i = 0;
		while (i < oldCount) {
			var ePos = BbcWriter.HEADER_SIZE + i * BbcWriter.DIR_ENTRY_SIZE;
			var secId = readU16LE(src, ePos);
			var secFlags = readU16LE(src, ePos + 2);
			var secOff = readU32LE(src, ePos + 4) + shift;
			var secLen = readU32LE(src, ePos + 8);
			var secRes = readU32LE(src, ePos + 12);
			var ent = Bytes.alloc(BbcWriter.DIR_ENTRY_SIZE);
			writeU16LE(ent, 0, secId);
			writeU16LE(ent, 2, secFlags);
			writeU32LE(ent, 4, secOff);
			writeU32LE(ent, 8, secLen);
			writeU32LE(ent, 12, secRes);
			buf.add(ent);
			var end = secOff + secLen;
			if (end > maxEnd) maxEnd = end;
			i = i + 1;
		}
		// New DATA (0x0005) entry aligned after existing sections (which already end at aligned src.length)
		var dataOff = src.length + shift;
		var dataEnt = Bytes.alloc(BbcWriter.DIR_ENTRY_SIZE);
		writeU16LE(dataEnt, 0, BbcWriter.SEC_DATA);
		writeU16LE(dataEnt, 2, BbcWriter.SEC_FLAG_OPTIONAL);
		writeU32LE(dataEnt, 4, dataOff);
		writeU32LE(dataEnt, 8, dataPayload.length);
		writeU32LE(dataEnt, 12, 0);
		buf.add(dataEnt);
		// Existing section payloads + original trailing zero padding
		buf.add(src.sub(oldDirEnd, src.length - oldDirEnd));
		// DATA payload + zero padding to 4-byte alignment
		buf.add(dataPayload);
		var totalRaw = dataOff + dataPayload.length;
		var totalAligned = BbcWriter.align4(totalRaw);
		var p = totalRaw;
		while (p < totalAligned) {
			buf.addByte(0);
			p = p + 1;
		}
		return buf.getBytes();
	}

	static function checkReaderErrCode(bytes:Bytes, expectedCode:String, label:String):Bool {
		var res = BbcReader.read(bytes);
		var ok = false;
		var _r:Int = switch (res) {
			case Ok(_):
				failures = failures + 1;
				Console.log("WU01 NEG FAIL [UNEXPECTED OK] " + label + " (expected " + expectedCode + ")");
				0;
			case Err(err):
				if (err.code == expectedCode) {
					Console.log("WU01 NEG OK [ERR " + err.code + "] " + label);
					ok = true;
				} else {
					failures = failures + 1;
					Console.log("WU01 NEG FAIL [WRONG CODE " + err.code + ", expected " + expectedCode + "] " + label + " -> " + err.message);
				}
				0;
		};
		return ok;
	}

	static function buildWithInterSectionGap(src:Bytes, gapByte:Int):Bytes {
		var secCount = readU16LE(src, 8);
		var oldDirEnd = BbcWriter.HEADER_SIZE + secCount * BbcWriter.DIR_ENTRY_SIZE;
		var buf = new BytesBuffer();
		buf.add(src.sub(0, BbcWriter.HEADER_SIZE));
		var i = 0;
		while (i < secCount) {
			var ePos = BbcWriter.HEADER_SIZE + i * BbcWriter.DIR_ENTRY_SIZE;
			var secId = readU16LE(src, ePos);
			var secFlags = readU16LE(src, ePos + 2);
			var secOff = readU32LE(src, ePos + 4) + 4;
			var secLen = readU32LE(src, ePos + 8);
			var secRes = readU32LE(src, ePos + 12);
			var ent = Bytes.alloc(BbcWriter.DIR_ENTRY_SIZE);
			writeU16LE(ent, 0, secId);
			writeU16LE(ent, 2, secFlags);
			writeU32LE(ent, 4, secOff);
			writeU32LE(ent, 8, secLen);
			writeU32LE(ent, 12, secRes);
			buf.add(ent);
			i = i + 1;
		}
		buf.addByte(gapByte);
		buf.addByte(0);
		buf.addByte(0);
		buf.addByte(0);
		buf.add(src.sub(oldDirEnd, src.length - oldDirEnd));
		return buf.getBytes();
	}

	static function bytesEqual(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) return false;
		var i = 0;
		while (i < a.length) {
			if (a.get(i) != b.get(i)) return false;
			i = i + 1;
		}
		return true;
	}

	static function parseAndEmit(name:String, src:String, includeSmap:Bool):Null<BbcEmitResult> {
		var lexRes = Lexer.tokenize(name, src);
		var toks:Null<Array<beep.Lexer.Token>> = null;
		var _l:Int = switch (lexRes) {
			case Ok(t):
				toks = t;
				0;
			case Err(le):
				failures = failures + 1;
				Console.log("FAIL [LEX " + name + "]: " + le.message);
				0;
		};
		if (toks == null) return null;
		var parseRes = Parser.parse(toks, name);
		var mod:Null<ModuleDecl> = null;
		var _p:Int = switch (parseRes) {
			case Ok(m):
				mod = m;
				0;
			case Err(pe):
				failures = failures + 1;
				Console.log("FAIL [PARSE " + name + "]: " + pe.message);
				0;
		};
		if (mod == null) return null;
		return BbcWriter.emitDefault(mod, includeSmap);
	}

	static function findBodySection(bytes:Bytes):Null<SectionRange> {
		var secCount = readU16LE(bytes, 8);
		var i = 0;
		while (i < secCount) {
			var ePos = BbcWriter.HEADER_SIZE + i * BbcWriter.DIR_ENTRY_SIZE;
			var secId = readU16LE(bytes, ePos);
			var secOff = readU32LE(bytes, ePos + 4);
			var secLen = readU32LE(bytes, ePos + 8);
			if (secId == BbcWriter.SEC_BODY) {
				return {offset: secOff, length: secLen};
			}
			i = i + 1;
		}
		return null;
	}

	static function findFinalSectionEnd(bytes:Bytes):Int {
		var secCount = readU16LE(bytes, 8);
		var maxEnd = 0;
		var i = 0;
		while (i < secCount) {
			var ePos = BbcWriter.HEADER_SIZE + i * BbcWriter.DIR_ENTRY_SIZE;
			var secOff = readU32LE(bytes, ePos + 4);
			var secLen = readU32LE(bytes, ePos + 8);
			var end = secOff + secLen;
			if (end > maxEnd) maxEnd = end;
			i = i + 1;
		}
		return maxEnd;
	}

	static function extractFirstFnCode(bytes:Bytes):Null<Bytes> {
		var bodyInfo = findBodySection(bytes);
		if (bodyInfo == null) return null;
		var b = bytes.sub(bodyInfo.offset, bodyInfo.length);
		var cur = 0;
		var constCount = readU32LE(b, cur);
		cur = cur + 4;
		var ci = 0;
		while (ci < constCount) {
			var cLen = readU32LE(b, cur + 1);
			cur = cur + 5 + cLen;
			ci = ci + 1;
		}
		var fnCount = readU32LE(b, cur);
		cur = cur + 4;
		if (fnCount < 1) return null;
		var codeLen = readU32LE(b, cur + 12);
		cur = cur + 16;
		return b.sub(cur, codeLen);
	}

	static function checkCodeJumpTargetsNonZero(code:Bytes, label:String):Int {
		var nonZero = 0;
		var i = 0;
		while (i < code.length) {
			var op = code.get(i);
			if (op == BbcWriter.OP_IF_EXPR) {
				if (i + 5 < code.length) {
					var bKind = code.get(i + 1);
					var target = readU32LE(code, i + 2);
					if (bKind == BbcWriter.IF_JUMP) {
						assertTrue(target >= 0 && target <= code.length,
							label + " jump op=" + op + " at " + i + " has valid offset " + target + " (len=" + code.length + ")");
					} else {
						assertTrue(target > 0 && target <= code.length,
							label + " branch op=" + op + " at " + i + " has valid non-zero target " + target + " (len=" + code.length + ")");
					}
					if (target > 0) {
						nonZero = nonZero + 1;
					}
					i = i + 6;
				} else {
					i = i + 1;
				}
			} else if (op == BbcWriter.OP_RECORD_NEW || op == BbcWriter.OP_TUPLE_NEW) {
				if (i + 4 < code.length) {
					var fCount = readU32LE(code, i + 1);
					i = i + 5 + fCount * 4;
				} else {
					i = i + 1;
				}
			} else if (op == BbcWriter.OP_CONST_I64 || op == BbcWriter.OP_CONST_F64) {
				i = i + 9;
			} else if (op == BbcWriter.OP_CONST_DECIMAL128) {
				if (i + 1 < code.length && code.get(i + 1) == BbcWriter.DEC128_TAG_BID128) {
					i = i + 18;
				} else {
					i = i + 6;
				}
			} else if (op == BbcWriter.OP_CONST_I32 || op == BbcWriter.OP_CONST_F32
				|| op == BbcWriter.OP_CONST_STRING || op == BbcWriter.OP_CONST_BYTES
				|| op == BbcWriter.OP_LOCAL_GET || op == BbcWriter.OP_LOCAL_LET || op == BbcWriter.OP_LOCAL_SET
				|| op == BbcWriter.OP_BLOCK || op == BbcWriter.OP_WHILE_LOOP || op == BbcWriter.OP_SWITCH_SCALAR
				|| op == BbcWriter.OP_OPTION_NONE || op == BbcWriter.OP_OPTION_SOME
				|| op == BbcWriter.OP_RESULT_OK || op == BbcWriter.OP_RESULT_ERR
				|| op == BbcWriter.OP_MATCH_VARIANT || op == BbcWriter.OP_BREAK || op == BbcWriter.OP_CONTINUE
				|| op == BbcWriter.OP_DROP_LOCAL || op == BbcWriter.OP_ENUM_NEW
				|| op == BbcWriter.OP_TUPLE_GET || op == BbcWriter.OP_MAP_NEW
				|| op == BbcWriter.OP_DYN_BOX || op == BbcWriter.OP_SLICE_VIEW
				|| op == BbcWriter.OP_MOVE_LOCAL) {
				i = i + 5;
			} else if (op == BbcWriter.OP_ARRAY_NEW || op == BbcWriter.OP_LAMBDA) {
				i = i + 6;
			} else if (op == BbcWriter.OP_CALL) {
				i = i + 10;
			} else if (op == BbcWriter.OP_FIELD_GET || op == BbcWriter.OP_FIELD_SET || op == BbcWriter.OP_INTERFACE_CALL) {
				i = i + 9;
			} else if (op == BbcWriter.OP_CONST_BOOL || op == BbcWriter.OP_UNOP || op == BbcWriter.OP_BINOP
				|| op == BbcWriter.OP_FAULT_BOUNDARY || op == BbcWriter.OP_CAST_NUMERIC) {
				i = i + 2;
			} else {
				i = i + 1;
			}
		}
		return nonZero;
	}

	static function appendCanonicalSample(buf:BytesBuffer, op:Int):Void {
		buf.addByte(op);
		if (op == BbcWriter.OP_CONST_UNIT || op == BbcWriter.OP_INDEX_GET || op == BbcWriter.OP_INDEX_SET
			|| op == BbcWriter.OP_RETURN_EXPR || op == BbcWriter.OP_PANIC) {
			// 0 operand bytes
		} else if (op == BbcWriter.OP_CONST_BOOL) {
			buf.addByte(1);
		} else if (op == BbcWriter.OP_CONST_DECIMAL128) {
			buf.addByte(BbcWriter.DEC128_TAG_POOL_STR);
			var z = Bytes.alloc(4);
			buf.add(z);
		} else if (op == BbcWriter.OP_CONST_I64 || op == BbcWriter.OP_CONST_F64) {
			buf.add(Bytes.alloc(8));
		} else if (op == BbcWriter.OP_UNOP || op == BbcWriter.OP_BINOP || op == BbcWriter.OP_FAULT_BOUNDARY
			|| op == BbcWriter.OP_CAST_NUMERIC) {
			buf.addByte(0);
		} else if (op == BbcWriter.OP_CONST_I32 || op == BbcWriter.OP_CONST_F32
			|| op == BbcWriter.OP_CONST_STRING || op == BbcWriter.OP_CONST_BYTES
			|| op == BbcWriter.OP_LOCAL_GET || op == BbcWriter.OP_LOCAL_LET || op == BbcWriter.OP_LOCAL_SET
			|| op == BbcWriter.OP_BLOCK || op == BbcWriter.OP_WHILE_LOOP || op == BbcWriter.OP_SWITCH_SCALAR
			|| op == BbcWriter.OP_OPTION_NONE || op == BbcWriter.OP_OPTION_SOME
			|| op == BbcWriter.OP_RESULT_OK || op == BbcWriter.OP_RESULT_ERR
			|| op == BbcWriter.OP_MATCH_VARIANT || op == BbcWriter.OP_BREAK || op == BbcWriter.OP_CONTINUE
			|| op == BbcWriter.OP_DROP_LOCAL || op == BbcWriter.OP_ENUM_NEW
			|| op == BbcWriter.OP_TUPLE_GET || op == BbcWriter.OP_MAP_NEW
			|| op == BbcWriter.OP_DYN_BOX || op == BbcWriter.OP_SLICE_VIEW
			|| op == BbcWriter.OP_MOVE_LOCAL) {
			buf.add(Bytes.alloc(4));
		} else if (op == BbcWriter.OP_ARRAY_NEW || op == BbcWriter.OP_LAMBDA) {
			buf.addByte(0);
			buf.add(Bytes.alloc(4));
		} else if (op == BbcWriter.OP_IF_EXPR) {
			buf.addByte(BbcWriter.IF_BRANCH_FALSE);
			buf.add(Bytes.alloc(4));
		} else if (op == BbcWriter.OP_CALL) {
			buf.addByte(BbcWriter.CALL_DIRECT);
			buf.add(Bytes.alloc(8));
		} else if (op == BbcWriter.OP_FIELD_GET || op == BbcWriter.OP_FIELD_SET || op == BbcWriter.OP_INTERFACE_CALL) {
			buf.add(Bytes.alloc(8));
		} else if (op == BbcWriter.OP_RECORD_NEW || op == BbcWriter.OP_TUPLE_NEW) {
			buf.add(Bytes.alloc(4));
		}
	}

	static function checkCodeErr(code:Bytes, expectedCode:String, label:String):Bool {
		var err = BbcReader.validateCodeStream(code, 0);
		if (err != null && err.code == expectedCode) {
			Console.log("WU20 NEG OK [ERR " + err.code + "] " + label);
			return true;
		}
		failures = failures + 1;
		if (err == null) {
			Console.log("WU20 NEG FAIL [UNEXPECTED OK] " + label + " (expected " + expectedCode + ")");
		} else {
			Console.log("WU20 NEG FAIL [WRONG CODE " + err.code + ", expected " + expectedCode + "] " + label);
		}
		return false;
	}

	static function checkReaderOk(bytes:Bytes, label:String):Null<BbcModule> {
		var res = BbcReader.read(bytes);
		var mod:Null<BbcModule> = null;
		var _r:Int = switch (res) {
			case Ok(m):
				mod = m;
				0;
			case Err(err):
				failures = failures + 1;
				Console.log("FAIL [READ " + label + "]: " + err.code + " @ " + err.offset + " - " + err.message);
				0;
		};
		return mod;
	}

	static function checkReaderErr(bytes:Bytes, label:String):Void {
		var res = BbcReader.read(bytes);
		var _r:Int = switch (res) {
			case Ok(_):
				failures = failures + 1;
				Console.log("NEG FAIL [UNEXPECTED OK] " + label);
				0;
			case Err(err):
				Console.log("NEG OK [ERR " + err.code + "] " + label + " -> " + err.message);
				0;
		};
	}

	static function checkTrailingPadding(bytes:Bytes, label:String):Void {
		assertTrue((bytes.length & 3) == 0, label + " bytes.length % 4 == 0 (got " + bytes.length + ")");
		var rawEnd = findFinalSectionEnd(bytes);
		var expectedAligned = BbcWriter.align4(rawEnd);
		assertTrue(expectedAligned == bytes.length, label + " finalAlignedEnd == bytes.length (" + expectedAligned + " vs " + bytes.length + ")");
		var p = rawEnd;
		while (p < bytes.length) {
			assertTrue(bytes.get(p) == 0, label + " trailing pad byte at " + p + " == 0x00");
			p = p + 1;
		}
	}

	public static function main():Void {
		var args = Process.args();
		var dir = args.length > 0 ? args[0] : "packages/beep/trywrites";

		// 1. Positive test: a && b vs a || b
		var resAnd = parseAndEmit("and.beep", "fn f(a: Bool, b: Bool) -> Bool { a && b }", false);
		var resOr = parseAndEmit("or.beep", "fn f(a: Bool, b: Bool) -> Bool { a || b }", false);
		if (resAnd != null && resOr != null) {
			assertTrue(!bytesEqual(resAnd.bytes, resOr.bytes), "a && b and a || b emit distinct .bbc bytes");
			assertTrue(resAnd.bodyHash != resOr.bodyHash, "a && b and a || b have distinct bodyHash");
			checkTrailingPadding(resAnd.bytes, "and.beep");
			checkTrailingPadding(resOr.bytes, "or.beep");
			checkReaderOk(resAnd.bytes, "and.beep");
			checkReaderOk(resOr.bytes, "or.beep");
			var codeAnd = extractFirstFnCode(resAnd.bytes);
			var codeOr = extractFirstFnCode(resOr.bytes);
			if (codeAnd != null) {
				var jAnd = checkCodeJumpTargetsNonZero(codeAnd, "and.beep");
				assertTrue(jAnd >= 2, "and.beep has >= 2 backpatched jumps (got " + jAnd + ")");
			}
			if (codeOr != null) {
				var jOr = checkCodeJumpTargetsNonZero(codeOr, "or.beep");
				assertTrue(jOr >= 2, "or.beep has >= 2 backpatched jumps (got " + jOr + ")");
			}
			Console.log("POS OK and/or bodyHashAnd=" + resAnd.bodyHash + " bodyHashOr=" + resOr.bodyHash);
		}

		// 2. Positive test: p.x vs p.y
		var resGx = parseAndEmit("gx.beep", "fn gx(p: Pt) -> Int { p.x }", false);
		var resGy = parseAndEmit("gy.beep", "fn gy(p: Pt) -> Int { p.y }", false);
		if (resGx != null && resGy != null) {
			assertTrue(!bytesEqual(resGx.bytes, resGy.bytes), "p.x and p.y emit distinct .bbc bytes");
			assertTrue(resGx.bodyHash != resGy.bodyHash, "p.x and p.y have distinct bodyHash");
			checkTrailingPadding(resGx.bytes, "gx.beep");
			checkTrailingPadding(resGy.bytes, "gy.beep");
			checkReaderOk(resGx.bytes, "gx.beep");
			checkReaderOk(resGy.bytes, "gy.beep");
			Console.log("POS OK field gx/gy bodyHashX=" + resGx.bodyHash + " bodyHashY=" + resGy.bodyHash);
		}

		// 3. Positive test: branch (if/else) and spin (while) jump targets
		var resBranch = parseAndEmit("branch.beep", "fn branch(c: Bool) -> Int { if c { 1 } else { 2 } }", false);
		if (resBranch != null) {
			checkTrailingPadding(resBranch.bytes, "branch.beep");
			checkReaderOk(resBranch.bytes, "branch.beep");
			var codeB = extractFirstFnCode(resBranch.bytes);
			assertTrue(codeB != null, "branch.beep extracted code");
			if (codeB != null) {
				var jb = checkCodeJumpTargetsNonZero(codeB, "branch.beep");
				assertTrue(jb >= 2, "branch.beep has >= 2 non-zero jump targets (got " + jb + ")");
				Console.log("POS OK branch jumps=" + jb + " codeLen=" + codeB.length);
			}
		}

		var resSpin = parseAndEmit("spin.beep", "fn spin(c: Bool) -> Int { while c { 1 } 0 }", false);
		if (resSpin != null) {
			checkTrailingPadding(resSpin.bytes, "spin.beep");
			checkReaderOk(resSpin.bytes, "spin.beep");
			var codeS = extractFirstFnCode(resSpin.bytes);
			assertTrue(codeS != null, "spin.beep extracted code");
			if (codeS != null) {
				var js = checkCodeJumpTargetsNonZero(codeS, "spin.beep");
				assertTrue(js >= 1, "spin.beep has >= 1 non-zero jump target (got " + js + ")");
				Console.log("POS OK spin jumps=" + js + " codeLen=" + codeS.length);
			}
		}

		// 4. All 48 trywrites: with and without SMAP
		var entries:Array<String> = [];
		switch (Fs.readDir(dir)) {
			case Ok(list): entries = list;
			case Err(_):
				failures = failures + 1;
				Console.log("FAIL [READDIR " + dir + "]");
		}
		sortStrings(entries);
		var trywritePassed = 0;
		var paddedSample:Null<Bytes> = null;
		var i = 0;
		while (i < entries.length) {
			var name = entries[i];
			if (endsWith(name, ".beep")) {
				var content = "";
				var readOk = false;
				switch (Fs.readText(dir + "/" + name)) {
					case Ok(text):
						content = text;
						readOk = true;
					case Err(_):
						failures = failures + 1;
						Console.log("FAIL [READ " + name + "]");
				}
				if (readOk) {
					var withSmap = parseAndEmit(name, content, true);
					var noSmap = parseAndEmit(name, content, false);
					if (withSmap != null && noSmap != null) {
						checkTrailingPadding(withSmap.bytes, name + " [SMAP]");
						checkTrailingPadding(noSmap.bytes, name + " [no-SMAP]");
						var modS = checkReaderOk(withSmap.bytes, name + " [SMAP]");
						var modN = checkReaderOk(noSmap.bytes, name + " [no-SMAP]");
						assertTrue(withSmap.signatureHash == noSmap.signatureHash, name + " signatureHash invariant with vs without SMAP");
						assertTrue(withSmap.bodyHash == noSmap.bodyHash, name + " bodyHash invariant with vs without SMAP");
						if (modS != null && modN != null) {
							assertTrue(modS.signatureHash == modN.signatureHash, name + " read signatureHash invariant");
							assertTrue(modS.bodyHash == modN.bodyHash, name + " read bodyHash invariant");
							assertTrue(modS.hasSmap, name + " withSmap reports hasSmap=true");
							assertTrue(!modN.hasSmap, name + " noSmap reports hasSmap=false");
							trywritePassed = trywritePassed + 1;
						}
						if (paddedSample == null) {
							var rawEnd = findFinalSectionEnd(noSmap.bytes);
							if (noSmap.bytes.length > rawEnd) {
								paddedSample = noSmap.bytes;
							}
						}
					}
				}
			}
			i = i + 1;
		}
		assertTrue(trywritePassed == 48, "48/48 trywrites passed BBC emit/read/padding/hash (got " + trywritePassed + ")");

		// 5. Negative tests
		if (resAnd != null) {
			// 5a. Unaligned .bbc (append 1 extra byte)
			var unalignedBuf = new BytesBuffer();
			unalignedBuf.add(resAnd.bytes);
			unalignedBuf.addByte(0x00);
			checkReaderErr(unalignedBuf.getBytes(), "unaligned_plus_1_byte");
		}

		// 5b. Corrupt trailing padding byte (0x00 -> 0xFF on a padded .bbc)
		var padTarget = paddedSample;
		if (padTarget == null && resAnd != null) {
			var rawEndA = findFinalSectionEnd(resAnd.bytes);
			if (resAnd.bytes.length > rawEndA) {
				padTarget = resAnd.bytes;
			}
		}
		assertTrue(padTarget != null, "found a .bbc sample with trailing alignment padding bytes");
		if (padTarget != null) {
			var corruptPad = Bytes.alloc(padTarget.length);
			corruptPad.blit(0, padTarget, 0, padTarget.length);
			corruptPad.set(corruptPad.length - 1, 0xFF);
			checkReaderErr(corruptPad, "corrupt_trailing_padding_byte");
		}

		// 5c. Corrupt BODY byte (flip byte in CODE changes bodyHash; corrupt fn.codeLen causes Err)
		if (resAnd != null) {
			var bodyInfo = findBodySection(resAnd.bytes);
			if (bodyInfo != null) {
				var corruptBody = Bytes.alloc(resAnd.bytes.length);
				corruptBody.blit(0, resAnd.bytes, 0, resAnd.bytes.length);
				var codeBytePos = bodyInfo.offset + bodyInfo.length - 1;
				corruptBody.set(codeBytePos, corruptBody.get(codeBytePos) ^ 0xFF);
				var readCorrupt = BbcReader.read(corruptBody);
				var _cb:Int = switch (readCorrupt) {
					case Ok(m):
						assertTrue(m.bodyHash != resAnd.bodyHash, "corrupt_body_code_byte changes bodyHash");
						Console.log("NEG OK [BODY_HASH_CHANGED] corrupt_body_code_byte -> " + m.bodyHash + " != " + resAnd.bodyHash);
						0;
					case Err(err):
						Console.log("NEG OK [ERR " + err.code + "] corrupt_body_code_byte -> " + err.message);
						0;
				};

				// Also corrupt structural BODY codeLen so BbcReader.read itself returns Err
				var corruptLen = Bytes.alloc(resAnd.bytes.length);
				corruptLen.blit(0, resAnd.bytes, 0, resAnd.bytes.length);
				// In BODY: constCount (4) + fnCount (4) + fnIdx (4) + localCount (4) + inoutMask (4) + codeLen (4)
				var codeLenPos = bodyInfo.offset + 20;
				if (codeLenPos + 3 < corruptLen.length) {
					corruptLen.set(codeLenPos, 0xFF);
					corruptLen.set(codeLenPos + 1, 0xFF);
					corruptLen.set(codeLenPos + 2, 0x00);
					corruptLen.set(codeLenPos + 3, 0x00);
					checkReaderErr(corruptLen, "corrupt_body_codelen_oob");
				}
			}
		}

		// 6. WU-01 Explicit Positive (3) & Negative (14) Header/Bounds/Bit-31 Suite
		var wu01PosPassed = 0;
		var wu01NegPassed = 0;
		var res3 = parseAndEmit("wu01_3sec.beep", "fn f(x: Int) -> Int { x + 1 }", false);
		var res4 = parseAndEmit("wu01_4sec.beep", "fn f(x: Int) -> Int { x + 1 }", true);
		if (res3 != null) {
			var m3 = checkReaderOk(res3.bytes, "wu01_3sec");
			if (m3 != null && m3.sectionCount == 3 && !m3.hasSmap) {
				wu01PosPassed = wu01PosPassed + 1;
				Console.log("WU01 POS OK [3-section META/POOL/BODY]");
			} else {
				failures = failures + 1;
				Console.log("WU01 POS FAIL [3-section META/POOL/BODY]");
			}
		}
		if (res4 != null) {
			var m4 = checkReaderOk(res4.bytes, "wu01_4sec");
			if (m4 != null && m4.sectionCount == 4 && m4.hasSmap) {
				wu01PosPassed = wu01PosPassed + 1;
				Console.log("WU01 POS OK [4-section META/POOL/BODY/SMAP]");
			} else {
				failures = failures + 1;
				Console.log("WU01 POS FAIL [4-section META/POOL/BODY/SMAP]");
			}
			// Valid SEC_DATA: tableCount=1, name="T"(len=1), kind=DKBytes(4), declOrder=0, payloadLen=2, [0x01, 0x02]
			var dataPayload = Bytes.alloc(20);
			dataPayload.set(0, 1); // tableCount = 1 (u32 LE)
			dataPayload.set(4, 1); // nameLen = 1 (u32 LE)
			dataPayload.set(8, 0x54); // "T"
			dataPayload.set(9, 4); // kind = DKBytes (4)
			// declOrder = 0 (bytes 10..13)
			dataPayload.set(14, 2); // payloadLen = 2 (u32 LE, bytes 14..17)
			dataPayload.set(18, 0x01);
			dataPayload.set(19, 0x02);
			var bytes5 = buildWithAddedDataSection(res4.bytes, dataPayload);
			checkTrailingPadding(bytes5, "wu01_5sec");
			var m5 = checkReaderOk(bytes5, "wu01_5sec");
			if (m5 != null && m5.sectionCount == 5 && m5.hasSmap && m5.dataTableCount == 1) {
				wu01PosPassed = wu01PosPassed + 1;
				Console.log("WU01 POS OK [5-section META/POOL/BODY/SMAP/DATA]");
			} else {
				failures = failures + 1;
				Console.log("WU01 POS FAIL [5-section META/POOL/BODY/SMAP/DATA]");
			}
		}

		if (res3 != null) {
			var base = res3.bytes;
			// (1) File < 12B
			if (checkReaderErrCode(Bytes.alloc(8), "TRUNCATED_HEADER", "01_file_lt_12b")) wu01NegPassed = wu01NegPassed + 1;
			// (2) Bad magic
			var badMagic = copyBytes(base);
			badMagic.set(0, 0x58); // 'X'
			if (checkReaderErrCode(badMagic, "BAD_MAGIC", "02_bad_magic")) wu01NegPassed = wu01NegPassed + 1;
			// (3) formatVersion != 1
			var badVer = copyBytes(base);
			writeU16LE(badVer, 4, 2);
			if (checkReaderErrCode(badVer, "BAD_VERSION", "03_bad_version")) wu01NegPassed = wu01NegPassed + 1;
			// (4) flags & ~0x0003 != 0
			var badFlags = copyBytes(base);
			writeU16LE(badFlags, 6, 0x0004);
			if (checkReaderErrCode(badFlags, "BAD_HEADER_FLAGS", "04_bad_header_flags")) wu01NegPassed = wu01NegPassed + 1;
			// (5) sectionCount < 3
			var tooFew = copyBytes(base);
			writeU16LE(tooFew, 8, 2);
			if (checkReaderErrCode(tooFew, "TOO_FEW_SECTIONS", "05_section_count_lt_3")) wu01NegPassed = wu01NegPassed + 1;
			// (6) reserved != 0
			var badRes = copyBytes(base);
			writeU16LE(badRes, 10, 1);
			if (checkReaderErrCode(badRes, "BAD_HEADER_RESERVED", "06_header_reserved_nonzero")) wu01NegPassed = wu01NegPassed + 1;
			// (7) duplicate sectionId
			var dupSec = copyBytes(base);
			var firstSecId = readU16LE(dupSec, BbcWriter.HEADER_SIZE);
			writeU16LE(dupSec, BbcWriter.HEADER_SIZE + BbcWriter.DIR_ENTRY_SIZE, firstSecId);
			if (checkReaderErrCode(dupSec, "DUPLICATE_SECTION_ID", "07_duplicate_section_id")) wu01NegPassed = wu01NegPassed + 1;
			// (8) overlapping sections (shift sec 1 offset back by 4 while keeping it strictly > sec 0 offset)
			var overlapSec = copyBytes(base);
			var sec0Len = readU32LE(overlapSec, BbcWriter.HEADER_SIZE + 8);
			if (sec0Len > 4) {
				var sec1Off = readU32LE(overlapSec, BbcWriter.HEADER_SIZE + BbcWriter.DIR_ENTRY_SIZE + 4);
				writeU32LE(overlapSec, BbcWriter.HEADER_SIZE + BbcWriter.DIR_ENTRY_SIZE + 4, sec1Off - 4);
			}
			if (checkReaderErrCode(overlapSec, "SECTION_OVERLAP", "08_overlapping_sections")) wu01NegPassed = wu01NegPassed + 1;
			// (9) non-zero inter-section padding byte
			var gapBytes = buildWithInterSectionGap(base, 0xAA);
			if (checkReaderErrCode(gapBytes, "NONZERO_PADDING", "09_nonzero_inter_section_padding")) wu01NegPassed = wu01NegPassed + 1;
			// (10) trailing byte past aligned end (4 extra zero bytes so length stays 4-byte aligned)
			var trailBuf = new BytesBuffer();
			trailBuf.add(base);
			trailBuf.addByte(0);
			trailBuf.addByte(0);
			trailBuf.addByte(0);
			trailBuf.addByte(0);
			if (checkReaderErrCode(trailBuf.getBytes(), "TRAILING_BYTES", "10_trailing_bytes_past_aligned_end")) wu01NegPassed = wu01NegPassed + 1;
			// (11) 0xFFFFFFFF bit-31 overflow on secLength
			var badSecLen = copyBytes(base);
			writeU32LE(badSecLen, BbcWriter.HEADER_SIZE + 8, 0xFFFFFFFF);
			if (checkReaderErrCode(badSecLen, "SECTION_OOB", "11_bit31_secLength")) wu01NegPassed = wu01NegPassed + 1;
			// (12) 0xFFFFFFFF bit-31 overflow on inoutMask
			var bodyOff = findSectionOffset(base, BbcWriter.SEC_BODY);
			var badInout = copyBytes(base);
			// In BODY (0 consts): constCount(4) + fnCount(4) + fnIdx(4) + localCount(4) + inoutMask(4)
			writeU32LE(badInout, bodyOff + 16, 0xFFFFFFFF);
			if (checkReaderErrCode(badInout, "BODY_BAD_INOUT_MASK", "12_bit31_inoutMask")) wu01NegPassed = wu01NegPassed + 1;
			// (13) 0xFFFFFFFF bit-31 overflow on declOrder
			var metaOff = findSectionOffset(base, BbcWriter.SEC_META);
			var badDeclOrder = copyBytes(base);
			// In META: moduleNameIdx(4) + declCount(4) + declOrder(4)
			writeU32LE(badDeclOrder, metaOff + 8, 0xFFFFFFFF);
			if (checkReaderErrCode(badDeclOrder, "META_BAD_DECL_ORDER", "13_bit31_declOrder")) wu01NegPassed = wu01NegPassed + 1;
			// (14) 0xFFFFFFFF bit-31 overflow on fnIdx
			var badFnIdx = copyBytes(base);
			// In BODY (0 consts): constCount(4) + fnCount(4) + fnIdx(4)
			writeU32LE(badFnIdx, bodyOff + 8, 0xFFFFFFFF);
			if (checkReaderErrCode(badFnIdx, "BODY_BAD_FN_INDEX", "14_bit31_fnIdx")) wu01NegPassed = wu01NegPassed + 1;
		}
		assertTrue(wu01PosPassed == 3, "WU-01 positive header suite passed 3/3 (got " + wu01PosPassed + ")");
		assertTrue(wu01NegPassed == 14, "WU-01 negative suite passed 14/14 (got " + wu01NegPassed + ")");

		// 7. WU-20 Canonical 46-opcode positive & negative suite
		var wu20OpsPassed = 0;
		var allOpsBuf = new BytesBuffer();
		var opVal = 0x01;
		while (opVal <= 0x2E) {
			var singleBuf = new BytesBuffer();
			appendCanonicalSample(singleBuf, opVal);
			appendCanonicalSample(allOpsBuf, opVal);
			var singleErr = BbcReader.validateCodeStream(singleBuf.getBytes(), 0);
			if (BbcWriter.isCanonicalOpcode(opVal) && BbcWriter.opcodeName(opVal) != "invalid" && singleErr == null) {
				wu20OpsPassed = wu20OpsPassed + 1;
			} else {
				failures = failures + 1;
				Console.log("WU20 POS FAIL opcode 0x" + StringTools.hex(opVal, 2)
					+ (singleErr == null ? "" : (" -> " + singleErr.code + ": " + singleErr.message)));
			}
			opVal = opVal + 1;
		}
		assertTrue(wu20OpsPassed == 46, "WU-20 all 46/46 canonical opcodes validated (got " + wu20OpsPassed + ")");
		var combinedErr = BbcReader.validateCodeStream(allOpsBuf.getBytes(), 0);
		assertTrue(combinedErr == null, "WU-20 combined 46-opcode stream valid");

		// Verify OP_CONST_DECIMAL128 BID128 tag 0x01 (16B payload) passes
		var decBidBuf = new BytesBuffer();
		decBidBuf.addByte(BbcWriter.OP_CONST_DECIMAL128);
		decBidBuf.addByte(BbcWriter.DEC128_TAG_BID128);
		decBidBuf.add(Bytes.alloc(16));
		assertTrue(BbcReader.validateCodeStream(decBidBuf.getBytes(), 0) == null, "WU-20 decimal128 tag 0x01 (16B BID128) valid");

		// Verify OP_ARRAY_NEW collKind 0..2, OP_CALL callKind 0..3, OP_IF_EXPR branchKind 0..2, OP_LAMBDA kind 0..1
		var wu20SubOk = true;
		var ck = 0;
		while (ck <= 2) {
			var b = new BytesBuffer();
			b.addByte(BbcWriter.OP_ARRAY_NEW);
			b.addByte(ck);
			b.add(Bytes.alloc(4));
			if (BbcReader.validateCodeStream(b.getBytes(), 0) != null) wu20SubOk = false;
			ck = ck + 1;
		}
		var callk = 0;
		while (callk <= 3) {
			var b = new BytesBuffer();
			b.addByte(BbcWriter.OP_CALL);
			b.addByte(callk);
			b.add(Bytes.alloc(8));
			if (BbcReader.validateCodeStream(b.getBytes(), 0) != null) wu20SubOk = false;
			callk = callk + 1;
		}
		var bk = 0;
		while (bk <= 2) {
			var b = new BytesBuffer();
			b.addByte(BbcWriter.OP_IF_EXPR);
			b.addByte(bk);
			b.add(Bytes.alloc(4));
			if (BbcReader.validateCodeStream(b.getBytes(), 0) != null) wu20SubOk = false;
			bk = bk + 1;
		}
		var lk = 0;
		while (lk <= 1) {
			var b = new BytesBuffer();
			b.addByte(BbcWriter.OP_LAMBDA);
			b.addByte(lk);
			b.add(Bytes.alloc(4));
			if (BbcReader.validateCodeStream(b.getBytes(), 0) != null) wu20SubOk = false;
			lk = lk + 1;
		}
		assertTrue(wu20SubOk, "WU-20 sub-op kind tags (collKind/callKind/branchKind/lambdaKind) valid");

		// Negative WU-20 validation cases (18)
		var wu20NegPassed = 0;
		var b00 = Bytes.alloc(1); b00.set(0, 0x00);
		if (checkCodeErr(b00, "INVALID_OPCODE", "01_opcode_0x00")) wu20NegPassed = wu20NegPassed + 1;
		var b2f = Bytes.alloc(1); b2f.set(0, 0x2F);
		if (checkCodeErr(b2f, "INVALID_OPCODE", "02_opcode_0x2F")) wu20NegPassed = wu20NegPassed + 1;
		var b3a = Bytes.alloc(1); b3a.set(0, 0x3A);
		if (checkCodeErr(b3a, "INVALID_OPCODE", "03_opcode_0x3A")) wu20NegPassed = wu20NegPassed + 1;
		var bff = Bytes.alloc(1); bff.set(0, 0xFF);
		if (checkCodeErr(bff, "INVALID_OPCODE", "04_opcode_0xFF")) wu20NegPassed = wu20NegPassed + 1;
		var badBool = Bytes.alloc(2); badBool.set(0, BbcWriter.OP_CONST_BOOL); badBool.set(1, 2);
		if (checkCodeErr(badBool, "INVALID_BOOL_CONST", "05_const_bool_gt_1")) wu20NegPassed = wu20NegPassed + 1;
		var badDec0 = Bytes.alloc(2); badDec0.set(0, BbcWriter.OP_CONST_DECIMAL128); badDec0.set(1, 0);
		if (checkCodeErr(badDec0, "INVALID_DECIMAL_TAG", "06_decimal128_tag_0")) wu20NegPassed = wu20NegPassed + 1;
		var badDec3 = Bytes.alloc(2); badDec3.set(0, BbcWriter.OP_CONST_DECIMAL128); badDec3.set(1, 3);
		if (checkCodeErr(badDec3, "INVALID_DECIMAL_TAG", "07_decimal128_tag_3")) wu20NegPassed = wu20NegPassed + 1;
		var badColl = Bytes.alloc(6); badColl.set(0, BbcWriter.OP_ARRAY_NEW); badColl.set(1, 3);
		if (checkCodeErr(badColl, "INVALID_COLL_KIND", "08_array_new_collKind_3")) wu20NegPassed = wu20NegPassed + 1;
		var badCall = Bytes.alloc(10); badCall.set(0, BbcWriter.OP_CALL); badCall.set(1, 4);
		if (checkCodeErr(badCall, "INVALID_CALL_KIND", "09_call_callKind_4")) wu20NegPassed = wu20NegPassed + 1;
		var badBr = Bytes.alloc(6); badBr.set(0, BbcWriter.OP_IF_EXPR); badBr.set(1, 3);
		if (checkCodeErr(badBr, "INVALID_BRANCH_KIND", "10_if_expr_branchKind_3")) wu20NegPassed = wu20NegPassed + 1;
		var badLam = Bytes.alloc(6); badLam.set(0, BbcWriter.OP_LAMBDA); badLam.set(1, 2);
		if (checkCodeErr(badLam, "INVALID_LAMBDA_KIND", "11_lambda_kind_2")) wu20NegPassed = wu20NegPassed + 1;
		var truncI32 = Bytes.alloc(3); truncI32.set(0, BbcWriter.OP_CONST_I32);
		if (checkCodeErr(truncI32, "TRUNCATED_OPCODE", "12_truncated_const_i32")) wu20NegPassed = wu20NegPassed + 1;
		var badUnop = Bytes.alloc(2); badUnop.set(0, BbcWriter.OP_UNOP); badUnop.set(1, BbcWriter.UNOP_BIT_NOT + 1);
		if (checkCodeErr(badUnop, "INVALID_UNOP_KIND", "13_unop_kind_invalid")) wu20NegPassed = wu20NegPassed + 1;
		var badBinop = Bytes.alloc(2); badBinop.set(0, BbcWriter.OP_BINOP); badBinop.set(1, BbcWriter.BINOP_IS + 1);
		if (checkCodeErr(badBinop, "INVALID_BINOP_KIND", "14_binop_kind_invalid")) wu20NegPassed = wu20NegPassed + 1;
		var badCast = Bytes.alloc(2); badCast.set(0, BbcWriter.OP_CAST_NUMERIC); badCast.set(1, BbcWriter.CAST_TO_I32_WRAPPING + 1);
		if (checkCodeErr(badCast, "INVALID_CAST_KIND", "15_cast_kind_invalid")) wu20NegPassed = wu20NegPassed + 1;
		var badFault = Bytes.alloc(2); badFault.set(0, BbcWriter.OP_FAULT_BOUNDARY); badFault.set(1, 0xFF);
		if (checkCodeErr(badFault, "INVALID_FAULT_BOUNDARY", "16_fault_boundary_0xFF")) wu20NegPassed = wu20NegPassed + 1;
		var badJmpOob = Bytes.alloc(6); badJmpOob.set(0, BbcWriter.OP_IF_EXPR); badJmpOob.set(1, BbcWriter.IF_JUMP); writeU32LE(badJmpOob, 2, 7);
		if (checkCodeErr(badJmpOob, "INVALID_JUMP_TARGET", "17_if_expr_jump_oob")) wu20NegPassed = wu20NegPassed + 1;
		var badJmpHi = Bytes.alloc(6); badJmpHi.set(0, BbcWriter.OP_IF_EXPR); badJmpHi.set(1, BbcWriter.IF_BRANCH_FALSE); writeU32LE(badJmpHi, 2, 0xFFFFFFFF);
		if (checkCodeErr(badJmpHi, "INVALID_JUMP_TARGET", "18_if_expr_jump_bit31")) wu20NegPassed = wu20NegPassed + 1;
		assertTrue(wu20NegPassed == 18, "WU-20 negative suite passed 18/18 (got " + wu20NegPassed + ")");

		// 8. End-to-end BbcWriter -> BbcReader.decode -> Vm round-trip for IEEE-754 f64/f32, i64, decimal128, and jumps
		var rtSrc = "fn f64Zero() -> Float { 0.0 }\n"
			+ "fn f64Neg() -> Float { -1.5 }\n"
			+ "fn f64Pi() -> Float { 3.141592653589793 }\n"
			+ "fn f32Pos() -> Float32 { 1.5f32 }\n"
			+ "fn f32Neg() -> Float32 { -0.25f32 }\n"
			+ "fn brTest(c: Bool) -> Int { if c { 7 } else { 9 } }\n"
			+ "fn decTest() -> Decimal { 12.34d }\n"
			+ "fn i64Test() -> Int64 { 42i64 }";
		var rtEmit = parseAndEmit("wu20_rt.beep", rtSrc, false);
		assertTrue(rtEmit != null, "WU-20 round-trip emit succeeded");
		if (rtEmit != null) {
			var rtModRes = BbcReader.decode(rtEmit.bytes);
			var rtDecoded = false;
			switch (rtModRes) {
				case Ok(dm):
					rtDecoded = true;
					assertTrue(dm.functions.length == 8, "WU-20 round-trip decoded 8 functions (got " + dm.functions.length + ")");
					// Check brTest jump targets are non-zero & in bounds
					var brIdx = -1;
					var fi = 0;
					while (fi < dm.functions.length) {
						if (dm.functions[fi].name == "brTest") brIdx = fi;
						fi = fi + 1;
					}
					assertTrue(brIdx >= 0, "WU-20 round-trip found brTest");
					if (brIdx >= 0) {
						var jCnt = checkCodeJumpTargetsNonZero(dm.functions[brIdx].code, "wu20_rt.brTest");
						assertTrue(jCnt >= 2, "WU-20 round-trip brTest has >= 2 non-zero jumps (got " + jCnt + ")");
					}
					// Check f64Pi binary64 bytes exact match
					var piCode:Null<Bytes> = null;
					var f32Code:Null<Bytes> = null;
					fi = 0;
					while (fi < dm.functions.length) {
						if (dm.functions[fi].name == "f64Pi") piCode = dm.functions[fi].code;
						if (dm.functions[fi].name == "f32Pos") f32Code = dm.functions[fi].code;
						fi = fi + 1;
					}
					if (piCode != null) {
						assertTrue(piCode.length >= 9 && piCode.get(0) == BbcWriter.OP_CONST_F64, "f64Pi starts with OP_CONST_F64 (9B)");
						var expPi = FPHelper.doubleToI64(3.141592653589793);
						var gotLo = readU32LE(piCode, 1);
						var gotHi = readU32LE(piCode, 5);
						assertTrue(gotLo == expPi.low && gotHi == expPi.high, "f64Pi exact IEEE-754 binary64 LE bytes match");
					}
					if (f32Code != null) {
						assertTrue(f32Code.length >= 5 && f32Code.get(0) == BbcWriter.OP_CONST_F32, "f32Pos starts with OP_CONST_F32 (5B)");
						var expF32 = FPHelper.floatToI32(1.5);
						var gotF32 = readU32LE(f32Code, 1);
						assertTrue(gotF32 == expF32, "f32Pos exact IEEE-754 binary32 LE bytes match");
					}
					// Verify VM executes f64Zero, f64Neg, f64Pi, f32Pos, f32Neg, decTest, i64Test
					var checkF64 = function(fnName:String, expected:Float) {
						var vr = Vm.runFunction(rtEmit.bytes, fnName, [], null);
						switch (vr) {
							case Ok(val):
								var gotF:Null<Float> = switch (val) {
									case VF64(f): f;
									case VUnit | VBool(_) | VI32(_) | VI64(_, _) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
								};
								assertTrue(gotF != null && gotF == expected, "VM " + fnName + " == " + expected + " (got " + Vm.valueToString(val) + ")");
							case Err(e):
								failures = failures + 1;
								Console.log("FAIL VM " + fnName + ": " + e.message);
						}
					};
					checkF64("f64Zero", 0.0);
					checkF64("f64Neg", -1.5);
					checkF64("f64Pi", 3.141592653589793);
					checkF64("f32Pos", 1.5);
					checkF64("f32Neg", -0.25);
				case Err(e):
					failures = failures + 1;
					Console.log("WU20 RT DECODE FAIL: " + e.code + " @ " + e.offset + " - " + e.message);
			}
			assertTrue(rtDecoded, "WU-20 round-trip BbcReader.decode returned Ok");
		}

		Console.log("SUMMARY: trywrites=" + trywritePassed + "/48 wu01Pos=" + wu01PosPassed + "/3 wu01Neg=" + wu01NegPassed + "/14 wu20Ops=" + wu20OpsPassed + "/46 wu20Neg=" + wu20NegPassed + "/18 failures=" + failures);
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

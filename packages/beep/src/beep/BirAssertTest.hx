package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.BirReader;
import beep.BirWriter;
import beep.Lexer;
import beep.Parser;

/**
 * Positive and negative assertion suite for Beep .bir binary writer/reader (pure Boring).
 * Zero Intercept.hx violations: no StringBuf, no Int/String switch, no default:, no closures in loops,
 * zero throw/try/catch/unwrap/expect, zero sys.* / Sys.*.
 */
typedef SectionRange = {
	offset:Int,
	length:Int
}

class BirAssertTest {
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

	static function bytesEqual(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) return false;
		var i = 0;
		while (i < a.length) {
			if (a.get(i) != b.get(i)) return false;
			i = i + 1;
		}
		return true;
	}

	static function parseAndEmit(name:String, src:String, includeSmap:Bool):Null<BirEmitResult> {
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
		return BirWriter.emitDefault(mod, includeSmap);
	}

	static function findBodySection(bytes:Bytes):Null<SectionRange> {
		var secCount = readU16LE(bytes, 8);
		var i = 0;
		while (i < secCount) {
			var ePos = BirWriter.HEADER_SIZE + i * BirWriter.DIR_ENTRY_SIZE;
			var secId = readU16LE(bytes, ePos);
			var secOff = readU32LE(bytes, ePos + 4);
			var secLen = readU32LE(bytes, ePos + 8);
			if (secId == BirWriter.SEC_BODY) {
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
			var ePos = BirWriter.HEADER_SIZE + i * BirWriter.DIR_ENTRY_SIZE;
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
			if (op == BirWriter.OP_BRANCH_TRUE || op == BirWriter.OP_BRANCH_FALSE || op == BirWriter.OP_JUMP) {
				if (i + 4 < code.length) {
					var target = readU32LE(code, i + 1);
					if (op == BirWriter.OP_JUMP) {
						assertTrue(target >= 0 && target <= code.length,
							label + " jump op=" + op + " at " + i + " has valid offset " + target + " (len=" + code.length + ")");
					} else {
						assertTrue(target > 0 && target <= code.length,
							label + " branch op=" + op + " at " + i + " has valid non-zero target " + target + " (len=" + code.length + ")");
					}
					if (target > 0) {
						nonZero = nonZero + 1;
					}
					i = i + 5;
				} else {
					i = i + 1;
				}
			} else if (op == BirWriter.OP_MAKE_RECORD) {
				if (i + 4 < code.length) {
					var fCount = readU32LE(code, i + 1);
					i = i + 5 + fCount * 4;
				} else {
					i = i + 1;
				}
			} else if (op == BirWriter.OP_CONST_I32 || op == BirWriter.OP_CONST_I64 || op == BirWriter.OP_CONST_U64
				|| op == BirWriter.OP_CONST_F32 || op == BirWriter.OP_CONST_F64 || op == BirWriter.OP_CONST_STRING
				|| op == BirWriter.OP_CONST_DECIMAL128 || op == BirWriter.OP_CONST_FN || op == BirWriter.OP_LOCAL_GET
				|| op == BirWriter.OP_LOCAL_SET || op == BirWriter.OP_LOCAL_LET || op == BirWriter.OP_MATCH_VARIANT
				|| op == BirWriter.OP_MAKE_CLOSURE || op == BirWriter.OP_MAKE_ARRAY || op == BirWriter.OP_MAKE_MAP
				|| op == BirWriter.OP_FLOW_CANCEL) {
				i = i + 5;
			} else if (op == BirWriter.OP_FIELD_GET || op == BirWriter.OP_FIELD_SET || op == BirWriter.OP_CALL
				|| op == BirWriter.OP_FLOW_BEGIN) {
				i = i + 9;
			} else if (op == BirWriter.OP_CONST_BOOL || op == BirWriter.OP_CMP) {
				i = i + 2;
			} else {
				i = i + 1;
			}
		}
		return nonZero;
	}

	static function checkReaderOk(bytes:Bytes, label:String):Null<BirModule> {
		var res = BirReader.read(bytes);
		var mod:Null<BirModule> = null;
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
		var res = BirReader.read(bytes);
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
		var expectedAligned = BirWriter.align4(rawEnd);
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
			assertTrue(!bytesEqual(resAnd.bytes, resOr.bytes), "a && b and a || b emit distinct .bir bytes");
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
			assertTrue(!bytesEqual(resGx.bytes, resGy.bytes), "p.x and p.y emit distinct .bir bytes");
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
		assertTrue(trywritePassed == 48, "48/48 trywrites passed BIR emit/read/padding/hash (got " + trywritePassed + ")");

		// 5. Negative tests
		if (resAnd != null) {
			// 5a. Unaligned .bir (append 1 extra byte)
			var unalignedBuf = new BytesBuffer();
			unalignedBuf.add(resAnd.bytes);
			unalignedBuf.addByte(0x00);
			checkReaderErr(unalignedBuf.getBytes(), "unaligned_plus_1_byte");
		}

		// 5b. Corrupt trailing padding byte (0x00 -> 0xFF on a padded .bir)
		var padTarget = paddedSample;
		if (padTarget == null && resAnd != null) {
			var rawEndA = findFinalSectionEnd(resAnd.bytes);
			if (resAnd.bytes.length > rawEndA) {
				padTarget = resAnd.bytes;
			}
		}
		assertTrue(padTarget != null, "found a .bir sample with trailing alignment padding bytes");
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
				var readCorrupt = BirReader.read(corruptBody);
				var _cb:Int = switch (readCorrupt) {
					case Ok(m):
						assertTrue(m.bodyHash != resAnd.bodyHash, "corrupt_body_code_byte changes bodyHash");
						Console.log("NEG OK [BODY_HASH_CHANGED] corrupt_body_code_byte -> " + m.bodyHash + " != " + resAnd.bodyHash);
						0;
					case Err(err):
						Console.log("NEG OK [ERR " + err.code + "] corrupt_body_code_byte -> " + err.message);
						0;
				};

				// Also corrupt structural BODY codeLen so BirReader.read itself returns Err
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

		Console.log("SUMMARY: trywrites=" + trywritePassed + "/48 failures=" + failures);
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

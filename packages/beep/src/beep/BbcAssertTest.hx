package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.FPHelper;
import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast.FnBody;
import beep.Ast.ModuleDecl;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BirToBbc;
import beep.Lexer;
import beep.Parser;
import beep.Typer;
import beep.TyperLowerSync;
import beep.TyperSymbols;
import beep.VmExec;
import beep.VmExecCtrl;
import beep.VmLower;
import beep.VmMemory;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;
import beep.BeepTestPaths;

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
			failures++;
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

	static function fnNameMatches(got:String, target:String):Bool {
		return got == target || endsWith(got, "." + target) || endsWith(got, "::" + target);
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

	static function bytesFromInts(vals:Array<Int>):Bytes {
		var out = Bytes.alloc(vals.length);
		var i = 0;
		while (i < vals.length) {
			out.set(i, vals[i] & 0xFF);
			i = i + 1;
		}
		return out;
	}

	static function buildWithAddedSection(src:Bytes, secId:Int, secFlags:Int, payload:Bytes):Bytes {
		var oldCount = readU16LE(src, 8);
		var newCount = oldCount + 1;
		var oldDirEnd = BbcWriter.HEADER_SIZE + oldCount * BbcWriter.DIR_ENTRY_SIZE;
		var shift = BbcWriter.DIR_ENTRY_SIZE;
		var buf = new BytesBuffer();
		var hdr = Bytes.alloc(BbcWriter.HEADER_SIZE);
		hdr.blit(0, src, 0, BbcWriter.HEADER_SIZE);
		writeU16LE(hdr, 8, newCount);
		buf.add(hdr);
		var i = 0;
		while (i < oldCount) {
			var ePos = BbcWriter.HEADER_SIZE + i * BbcWriter.DIR_ENTRY_SIZE;
			var sId = readU16LE(src, ePos);
			var sFl = readU16LE(src, ePos + 2);
			var sOff = readU32LE(src, ePos + 4) + shift;
			var sLen = readU32LE(src, ePos + 8);
			var sRes = readU32LE(src, ePos + 12);
			var ent = Bytes.alloc(BbcWriter.DIR_ENTRY_SIZE);
			writeU16LE(ent, 0, sId);
			writeU16LE(ent, 2, sFl);
			writeU32LE(ent, 4, sOff);
			writeU32LE(ent, 8, sLen);
			writeU32LE(ent, 12, sRes);
			buf.add(ent);
			i = i + 1;
		}
		var newOff = src.length + shift;
		var newEnt = Bytes.alloc(BbcWriter.DIR_ENTRY_SIZE);
		writeU16LE(newEnt, 0, secId);
		writeU16LE(newEnt, 2, secFlags);
		writeU32LE(newEnt, 4, newOff);
		writeU32LE(newEnt, 8, payload.length);
		writeU32LE(newEnt, 12, 0);
		buf.add(newEnt);
		buf.add(src.sub(oldDirEnd, src.length - oldDirEnd));
		buf.add(payload);
		var totalRaw = newOff + payload.length;
		var totalAligned = BbcWriter.align4(totalRaw);
		var p = totalRaw;
		while (p < totalAligned) {
			buf.addByte(0);
			p = p + 1;
		}
		return buf.getBytes();
	}

	static function buildWithReplacedSection(src:Bytes, targetId:Int, newPayload:Bytes):Bytes {
		var count = readU16LE(src, 8);
		var payloads:Array<Bytes> = [];
		var ids:Array<Int> = [];
		var flagsList:Array<Int> = [];
		var i = 0;
		while (i < count) {
			var ePos = BbcWriter.HEADER_SIZE + i * BbcWriter.DIR_ENTRY_SIZE;
			var sId = readU16LE(src, ePos);
			var sFl = readU16LE(src, ePos + 2);
			var sOff = readU32LE(src, ePos + 4);
			var sLen = readU32LE(src, ePos + 8);
			ids.push(sId);
			flagsList.push(sFl);
			if (sId == targetId) {
				payloads.push(newPayload);
			} else {
				payloads.push(src.sub(sOff, sLen));
			}
			i = i + 1;
		}
		var buf = new BytesBuffer();
		var hdr = Bytes.alloc(BbcWriter.HEADER_SIZE);
		hdr.blit(0, src, 0, BbcWriter.HEADER_SIZE);
		buf.add(hdr);
		var dirEnd = BbcWriter.HEADER_SIZE + count * BbcWriter.DIR_ENTRY_SIZE;
		var cur = dirEnd;
		var offsets:Array<Int> = [];
		i = 0;
		while (i < count) {
			offsets.push(cur);
			var ent = Bytes.alloc(BbcWriter.DIR_ENTRY_SIZE);
			writeU16LE(ent, 0, ids[i]);
			writeU16LE(ent, 2, flagsList[i]);
			writeU32LE(ent, 4, cur);
			writeU32LE(ent, 8, payloads[i].length);
			writeU32LE(ent, 12, 0);
			buf.add(ent);
			cur = BbcWriter.align4(cur + payloads[i].length);
			i = i + 1;
		}
		i = 0;
		while (i < count) {
			buf.add(payloads[i]);
			var rawEnd = offsets[i] + payloads[i].length;
			var alignedEnd = BbcWriter.align4(rawEnd);
			var p = rawEnd;
			while (p < alignedEnd) {
				buf.addByte(0);
				p = p + 1;
			}
			i = i + 1;
		}
		return buf.getBytes();
	}

	static function checkDecodeErrWithOpts(bytes:Bytes, opts:BbcLoadOptions, expectedCode:String, label:String):Bool {
		var res = BbcReader.decodeWithOptions(bytes, opts);
		var ok = false;
		var _r:Int = switch (res) {
			case Ok(_):
				failures++;
				Console.log("WU23 NEG FAIL [UNEXPECTED OK] " + label + " (expected " + expectedCode + ")");
				0;
			case Err(err):
				if (err.code == expectedCode) {
					Console.log("WU23 NEG OK [ERR " + err.code + "] " + label);
					ok = true;
				} else {
					failures++;
					Console.log("WU23 NEG FAIL [WRONG CODE " + err.code + ", expected " + expectedCode + "] " + label + " -> " + err.message);
				}
				0;
		};
		return ok;
	}

	static function checkDecodeErr(bytes:Bytes, expectedCode:String, label:String):Bool {
		return checkDecodeErrWithOpts(bytes, BbcReader.defaultLoadOptions(), expectedCode, label);
	}

	static function buildWithAddedDataSection(src:Bytes, dataPayload:Bytes):Bytes {
		return buildWithAddedSection(src, BbcWriter.SEC_DATA, BbcWriter.SEC_FLAG_OPTIONAL, dataPayload);
	}

	static function checkReaderErrCode(bytes:Bytes, expectedCode:String, label:String):Bool {
		var res = BbcReader.read(bytes);
		var ok = false;
		var _r:Int = switch (res) {
			case Ok(_):
				failures++;
				Console.log("WU01 NEG FAIL [UNEXPECTED OK] " + label + " (expected " + expectedCode + ")");
				0;
			case Err(err):
				if (err.code == expectedCode) {
					Console.log("WU01 NEG OK [ERR " + err.code + "] " + label);
					ok = true;
				} else {
					failures++;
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

	static function lowerModuleToBir(name:String, mod:ModuleDecl, logErrors:Bool = true):Null<bir.IrModule.IrProgram> {
		var modName = (mod.name != null && mod.name.length > 0) ? mod.name.join(".") : name;
		var inputs:Array<ModuleInput> = [{
			file: name,
			packageName: modName,
			moduleName: modName,
			ast: mod
		}];
		switch (TyperSymbols.build(inputs)) {
			case Ok(syms):
				switch (Typer.typeCheck(syms)) {
					case Ok(typed):
						switch (TyperLowerSync.lowerProgram(syms, typed)) {
							case Ok(birProg):
								return birProg;
							case Err(le):
								if (logErrors) {
									failures++;
									Console.log("FAIL [LOWER " + name + "]: " + (le.length > 0 ? le[0].message : "lower error"));
								}
								return null;
						}
					case Err(te):
						if (logErrors) {
							failures++;
							Console.log("FAIL [TYPE " + name + "]: " + (te.length > 0 ? te[0].message : "type error"));
						}
						return null;
				}
			case Err(se):
				if (logErrors) {
					failures++;
					Console.log("FAIL [SYMS " + name + "]: " + (se.length > 0 ? se[0].message : "symbol error"));
				}
				return null;
		}
	}

	static function emitBirToBbc(name:String, birProg:bir.IrModule.IrProgram, includeSmap:Bool, logErrors:Bool = true):Null<BbcEmitResult> {
		switch (BirToBbc.emit(birProg, {includeSmap: includeSmap})) {
			case Ok(out):
				return out;
			case Err(be):
				if (logErrors) {
					failures++;
					Console.log("FAIL [BIR2BBC " + name + "]: " + be.message);
				}
				return null;
		}
	}

	static function emitModuleViaBir(name:String, mod:ModuleDecl, includeSmap:Bool, logErrors:Bool = true):Null<BbcEmitResult> {
		var birProg = lowerModuleToBir(name, mod, logErrors);
		if (birProg == null) return null;
		return emitBirToBbc(name, birProg, includeSmap, logErrors);
	}

	static function parseAndEmit(name:String, src:String, includeSmap:Bool):Null<BbcEmitResult> {
		var lexRes = Lexer.tokenize(name, src);
		var toks:Null<Array<beep.Lexer.Token>> = null;
		var _l:Int = switch (lexRes) {
			case Ok(t):
				toks = t;
				0;
			case Err(le):
				failures++;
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
				failures++;
				Console.log("FAIL [PARSE " + name + "]: " + pe.message);
				0;
		};
		if (mod == null) return null;
		return emitModuleViaBir(name, mod, includeSmap);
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
		} else if (op == BbcWriter.OP_FAULT_BOUNDARY) {
			// Pair FAULT_ENTER with FAULT_EXIT to satisfy R5-06 balance validation.
			buf.addByte(BbcWriter.FAULT_ENTER);
			buf.addByte(BbcWriter.OP_FAULT_BOUNDARY);
			buf.addByte(BbcWriter.FAULT_EXIT);
		} else if (op == BbcWriter.OP_UNOP || op == BbcWriter.OP_BINOP || op == BbcWriter.OP_CAST_NUMERIC) {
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
		failures++;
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
				failures++;
				Console.log("FAIL [READ " + label + "]: " + err.code + " @ " + err.offset + " - " + err.message);
				0;
		};
		return mod;
	}

	static function checkReaderErr(bytes:Bytes, label:String):Void {
		var res = BbcReader.read(bytes);
		var _r:Int = switch (res) {
			case Ok(_):
				failures++;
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

	static function runSuite(dir:String):Void {
		failures = 0;
		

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
		var resGx = parseAndEmit("gx.beep", "record Pt { x: Int, y: Int }\nfn gx(p: Pt) -> Int { p.x }", false);
		var resGy = parseAndEmit("gy.beep", "record Pt { x: Int, y: Int }\nfn gy(p: Pt) -> Int { p.y }", false);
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

		// 4. All 48 trywrites: parse all 48, emit via unified BIR pipeline for self-contained sync modules
		var entries:Array<String> = [];
		switch (Fs.readDir(dir)) {
			case Ok(list): entries = list;
			case Err(_):
				failures++;
				Console.log("FAIL [READDIR " + dir + "]");
		}
		sortStrings(entries);
		var trywriteParsed = 0;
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
						failures++;
						Console.log("FAIL [READ " + name + "]");
				}
				if (readOk) {
					var lexRes = Lexer.tokenize(name, content);
					var toks:Null<Array<beep.Lexer.Token>> = null;
					switch (lexRes) {
						case Ok(t): toks = t;
						case Err(le):
							failures++;
							Console.log("FAIL [LEX " + name + "]: " + le.message);
					}
					var mod:Null<ModuleDecl> = null;
					if (toks != null) {
						switch (Parser.parse(toks, name)) {
							case Ok(m):
								mod = m;
								trywriteParsed = trywriteParsed + 1;
							case Err(pe):
								failures++;
								Console.log("FAIL [PARSE " + name + "]: " + pe.message);
						}
					}
					if (mod != null) {
						var birProg = lowerModuleToBir(name, mod, false);
						var withSmap = birProg != null ? emitBirToBbc(name, birProg, true, false) : null;
						var noSmap = birProg != null ? emitBirToBbc(name, birProg, false, false) : null;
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
			}
			i = i + 1;
		}
		assertTrue(trywriteParsed == 48, "48/48 trywrites parsed (got " + trywriteParsed + ")");
		assertTrue(trywritePassed >= 13, "sync BIR trywrites passed BBC emit/read/padding/hash (got " + trywritePassed + "/48)");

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
				failures++;
				Console.log("WU01 POS FAIL [3-section META/POOL/BODY]");
			}
		}
		if (res4 != null) {
			var m4 = checkReaderOk(res4.bytes, "wu01_4sec");
			if (m4 != null && m4.sectionCount == 4 && m4.hasSmap) {
				wu01PosPassed = wu01PosPassed + 1;
				Console.log("WU01 POS OK [4-section META/POOL/BODY/SMAP]");
			} else {
				failures++;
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
				failures++;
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
				failures++;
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
		var badCast = Bytes.alloc(2); badCast.set(0, BbcWriter.OP_CAST_NUMERIC); badCast.set(1, BbcWriter.CAST_MAX + 1);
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
						if (fnNameMatches(dm.functions[fi].name, "brTest")) brIdx = fi;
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
						if (fnNameMatches(dm.functions[fi].name, "f64Pi")) piCode = dm.functions[fi].code;
						if (fnNameMatches(dm.functions[fi].name, "f32Pos")) f32Code = dm.functions[fi].code;
						fi = fi + 1;
					}
					if (piCode != null) {
						var piOff = (piCode.length >= 14 && piCode.get(0) == BbcWriter.OP_BLOCK) ? 5 : 0;
						assertTrue(piCode.length >= piOff + 9 && piCode.get(piOff) == BbcWriter.OP_CONST_F64, "f64Pi emits OP_CONST_F64 (9B)");
						var expPi = FPHelper.doubleToI64(3.141592653589793);
						var gotLo = readU32LE(piCode, piOff + 1);
						var gotHi = readU32LE(piCode, piOff + 5);
						assertTrue(gotLo == expPi.low && gotHi == expPi.high, "f64Pi exact IEEE-754 binary64 LE bytes match");
					}
					if (f32Code != null) {
						var f32Off = (f32Code.length >= 10 && f32Code.get(0) == BbcWriter.OP_BLOCK) ? 5 : 0;
						assertTrue(f32Code.length >= f32Off + 5 && f32Code.get(f32Off) == BbcWriter.OP_CONST_F32, "f32Pos emits OP_CONST_F32 (5B)");
						var expF32 = FPHelper.floatToI32(1.5);
						var gotF32 = readU32LE(f32Code, f32Off + 1);
						assertTrue(gotF32 == expF32, "f32Pos exact IEEE-754 binary32 LE bytes match");
					}
					// Verify VmExec executes f64Zero, f64Neg, f64Pi, f32Pos, f32Neg
					var checkF64 = function(fnName:String, expected:Float) {
						var fnIdx = -1;
						var fi2 = 0;
						while (fi2 < dm.functions.length) {
							if (fnNameMatches(dm.functions[fi2].name, fnName)) {
								fnIdx = fi2;
								break;
							}
							fi2 = fi2 + 1;
						}
						if (fnIdx < 0) {
							failures++;
							Console.log("FAIL VM " + fnName + ": function not found");
							return;
						}
						var flatRes = VmLower.lowerModule(dm, VmLower.DEFAULT_MAX_COMPILED_BYTES);
						var cfgRes = VmMemory.validateConfig(VmMemory.defaultConfig());
						var meterRes = VmSandboxMeter.create(VmSandboxMeter.defaultConfig());
						switch (flatRes) {
							case Err(e):
								failures++;
								Console.log("FAIL VM " + fnName + " lower: " + e.message);
							case Ok(flatMod):
								switch (cfgRes) {
									case Err(e):
										failures++;
										Console.log("FAIL VM " + fnName + " cfg: " + e.message);
									case Ok(cfg):
										switch (meterRes) {
											case Err(e):
												failures++;
												Console.log("FAIL VM " + fnName + " meter: " + e.message);
											case Ok(meter):
												var mem = new VmPagedMemory(cfg);
												var heap = new VmSlabHeap(mem);
												switch (VmExec.execModule(flatMod, fnIdx, cfg, meter, heap)) {
													case Err(e):
														failures++;
														Console.log("FAIL VM " + fnName + ": " + e.message);
													case Ok(res):
														var top = VmExecCtrl.popSaved(res.slots);
														var gotF:Null<Float> = if (top == null) {
															null;
														} else if (top.tag == VmMemory.TAG_F64) {
															top.f64;
														} else if (top.tag == VmMemory.TAG_F32) {
															FPHelper.i32ToFloat(top.lo);
														} else {
															null;
														};
														assertTrue(gotF != null && gotF == expected, "VM " + fnName + " == " + expected + " (got " + (gotF != null ? Std.string(gotF) : "non-float") + ")");
												}
										}
								}
						}
					};
					checkF64("f64Zero", 0.0);
					checkF64("f64Neg", -1.5);
					checkF64("f64Pi", 3.141592653589793);
					checkF64("f32Pos", 1.5);
					checkF64("f32Neg", -0.25);
				case Err(e):
					failures++;
					Console.log("WU20 RT DECODE FAIL: " + e.code + " @ " + e.offset + " - " + e.message);
			}
			assertTrue(rtDecoded, "WU-20 round-trip BbcReader.decode returned Ok");
		}

		// 9. WU-23 Strict RFC 3629 UTF-8, EXT_* safe-skip, forbidden identifiers, limits, and untrusted gate
		var wu23PosPassed = 0;
		var wu23NegPassed = 0;

		// 9a. Valid RFC 3629 UTF-8 boundary cases
		var validUtf8Samples:Array<Array<Int>> = [
			[], // empty
			[0x00, 0x41, 0x7F], // ASCII boundaries
			[0xC2, 0x80], // U+0080
			[0xC3, 0xA9], // Latin e-acute
			[0xCE, 0xB1], // Greek alpha
			[0xD0, 0x9F], // Cyrillic Pe
			[0xDF, 0xBF], // U+07FF
			[0xE0, 0xA0, 0x80], // U+0800
			[0xE4, 0xB8, 0xAD], // CJK Zhong
			[0xED, 0x9F, 0xBF], // U+D7FF
			[0xEE, 0x80, 0x80], // U+E000
			[0xEF, 0xBF, 0xBF], // U+FFFF
			[0xF0, 0x90, 0x80, 0x80], // U+10000
			[0xF0, 0x9F, 0x98, 0x80], // U+1F600 emoji
			[0xF4, 0x8F, 0xBF, 0xBF] // U+10FFFF
		];
		var ui = 0;
		while (ui < validUtf8Samples.length) {
			var vb = bytesFromInts(validUtf8Samples[ui]);
			if (BbcReader.validateUtf8(vb, 0, vb.length) == -1) {
				wu23PosPassed = wu23PosPassed + 1;
			} else {
				failures++;
				Console.log("WU23 POS FAIL valid UTF-8 sample #" + ui);
			}
			ui = ui + 1;
		}

		// 9b. Invalid RFC 3629 UTF-8 cases (all 6 classes)
		var invalidUtf8Samples:Array<Array<Int>> = [
			[0x80], // isolated continuation low
			[0xBF], // isolated continuation high
			[0xC0, 0x80], // invalid lead 0xC0
			[0xC1, 0xBF], // invalid lead 0xC1
			[0xF5, 0x80, 0x80, 0x80], // invalid lead 0xF5
			[0xFF], // invalid lead 0xFF
			[0xC0, 0xAF], // overlong 2-byte '/'
			[0xE0, 0x80, 0xAF], // overlong 3-byte '/'
			[0xF0, 0x80, 0x80, 0xAF], // overlong 4-byte '/'
			[0xED, 0xA0, 0x80], // surrogate U+D800
			[0xED, 0xBF, 0xBF], // surrogate U+DFFF
			[0xF4, 0x90, 0x80, 0x80], // > U+10FFFF
			[0xC2], // truncated 2-byte
			[0xE2, 0x82], // truncated 3-byte
			[0xF0, 0x9F, 0x98] // truncated 4-byte
		];
		ui = 0;
		while (ui < invalidUtf8Samples.length) {
			var ib = bytesFromInts(invalidUtf8Samples[ui]);
			if (BbcReader.validateUtf8(ib, 0, ib.length) >= 0) {
				wu23NegPassed = wu23NegPassed + 1;
			} else {
				failures++;
				Console.log("WU23 NEG FAIL invalid UTF-8 sample #" + ui + " accepted");
			}
			ui = ui + 1;
		}

		if (res3 != null && res4 != null) {
			// 9c. EXT_* safe-skip (optional=1) with garbage bytes
			var extGarbage = bytesFromInts([0xFF, 0xFE, 0xED, 0xA0, 0x80, 0xC0, 0xAF]);
			var withOptExt = buildWithAddedSection(res3.bytes, 0x0100, BbcWriter.SEC_FLAG_OPTIONAL, extGarbage);
			switch (BbcReader.decode(withOptExt)) {
				case Ok(dm):
					if (dm.sectionCount == 4 && !dm.executeTypeFns) {
						wu23PosPassed = wu23PosPassed + 1;
						Console.log("WU23 POS OK [optional EXT_0x0100 skipped safely]");
					} else {
						failures++;
						Console.log("WU23 POS FAIL [optional EXT_0x0100 unexpected state]");
					}
				case Err(e):
					failures++;
					Console.log("WU23 POS FAIL [optional EXT_0x0100] " + e.code + ": " + e.message);
			}

			// 9d. EXT_* required (optional=0) must fail closed
			var withReqExt = buildWithAddedSection(res3.bytes, 0x0100, 0, extGarbage);
			if (checkDecodeErr(withReqExt, "UNKNOWN_REQUIRED_SECTION", "ext_required_0x0100")) wu23NegPassed = wu23NegPassed + 1;

			// 9e. Invalid UTF-8 in POOL string (locate first entry with len >= 3)
			var poolOff = findSectionOffset(res3.bytes, BbcWriter.SEC_POOL);
			var pCount = readU32LE(res3.bytes, poolOff);
			var pScan = poolOff + 4;
			var pStrLen = 0;
			var pDataOff = -1;
			var piScan = 0;
			while (piScan < pCount) {
				var curLen = readU32LE(res3.bytes, pScan);
				if (curLen >= 3) {
					pStrLen = curLen;
					pDataOff = pScan + 4;
					break;
				}
				pScan = pScan + 4 + curLen;
				piScan = piScan + 1;
			}
			var badPoolUtf8 = copyBytes(res3.bytes);
			if (pDataOff >= 0 && pStrLen >= 1) {
				badPoolUtf8.set(pDataOff, 0xFF);
			}
			if (checkDecodeErr(badPoolUtf8, "INVALID_UTF8", "pool_invalid_utf8_0xFF")) wu23NegPassed = wu23NegPassed + 1;

			// 9f. Invalid UTF-8 in POOL (overlong C0 AF)
			if (pDataOff >= 0 && pStrLen >= 2) {
				var badPoolOverlong = copyBytes(res3.bytes);
				badPoolOverlong.set(pDataOff, 0xC0);
				badPoolOverlong.set(pDataOff + 1, 0xAF);
				if (checkDecodeErr(badPoolOverlong, "INVALID_UTF8", "pool_invalid_utf8_overlong")) wu23NegPassed = wu23NegPassed + 1;
			}

			// 9g. Invalid UTF-8 in POOL (surrogate ED A0 80)
			if (pDataOff >= 0 && pStrLen >= 3) {
				var badPoolSurr = copyBytes(res3.bytes);
				badPoolSurr.set(pDataOff, 0xED);
				badPoolSurr.set(pDataOff + 1, 0xA0);
				badPoolSurr.set(pDataOff + 2, 0x80);
				if (checkDecodeErr(badPoolSurr, "INVALID_UTF8", "pool_invalid_utf8_surrogate")) wu23NegPassed = wu23NegPassed + 1;
			}

			// 9h. Invalid UTF-8 in BODY.ConstPool (CONST_STRING and CONST_DECIMAL128)
			var strBodyBuf = new BytesBuffer();
			// constCount = 1, kind = CONST_STRING (1), len = 2, bytes = [0xC0, 0xAF], fnCount = 0
			strBodyBuf.add(bytesFromInts([1, 0, 0, 0, BbcWriter.CONST_STRING, 2, 0, 0, 0, 0xC0, 0xAF, 0, 0, 0, 0]));
			var badBodyStr = buildWithReplacedSection(res3.bytes, BbcWriter.SEC_BODY, strBodyBuf.getBytes());
			if (checkDecodeErr(badBodyStr, "INVALID_UTF8", "body_const_string_invalid_utf8")) wu23NegPassed = wu23NegPassed + 1;

			var decBodyBuf = new BytesBuffer();
			decBodyBuf.add(bytesFromInts([1, 0, 0, 0, BbcWriter.CONST_DECIMAL128, 3, 0, 0, 0, 0xED, 0xA0, 0x80, 0, 0, 0, 0]));
			var badBodyDec = buildWithReplacedSection(res3.bytes, BbcWriter.SEC_BODY, decBodyBuf.getBytes());
			if (checkDecodeErr(badBodyDec, "INVALID_UTF8", "body_const_decimal128_invalid_utf8")) wu23NegPassed = wu23NegPassed + 1;

			// 9i. Invalid UTF-8 in SMAP file path
			var smapOff = findSectionOffset(res4.bytes, BbcWriter.SEC_SMAP);
			var badSmap = copyBytes(res4.bytes);
			if (smapOff >= 0 && readU32LE(badSmap, smapOff) >= 1) {
				badSmap.set(smapOff + 4, 0xFF);
			}
			if (checkDecodeErr(badSmap, "INVALID_UTF8", "smap_path_invalid_utf8")) wu23NegPassed = wu23NegPassed + 1;

			// 9j. Invalid UTF-8 in DATA table name & DKStrings payload
			var badDataName = bytesFromInts([1, 0, 0, 0, 1, 0, 0, 0, 0xFF, 4, 0, 0, 0, 0, 0, 0, 0, 0]);
			var withBadDataName = buildWithAddedDataSection(res3.bytes, badDataName);
			if (checkDecodeErr(withBadDataName, "INVALID_UTF8", "data_table_name_invalid_utf8")) wu23NegPassed = wu23NegPassed + 1;

			// DKStrings (kind = 2), name = "S", payload = [len=2, 0xC0, 0xAF]
			var badDataStrPayload = bytesFromInts([1, 0, 0, 0, 1, 0, 0, 0, 0x53, 2, 0, 0, 0, 0, 6, 0, 0, 0, 2, 0, 0, 0, 0xC0, 0xAF]);
			var withBadDataStr = buildWithAddedDataSection(res3.bytes, badDataStrPayload);
			if (checkDecodeErr(withBadDataStr, "INVALID_UTF8", "data_strings_payload_invalid_utf8")) wu23NegPassed = wu23NegPassed + 1;

			// 9k. Forbidden prototype-pollution identifiers (__proto__ in POOL, constructor in DATA)
			var protoName = "__proto__";
			var protoBytes = Bytes.ofString(protoName);
			var protoPoolBuf = new BytesBuffer();
			var protoPoolHdr = Bytes.alloc(8);
			writeU32LE(protoPoolHdr, 0, 1);
			writeU32LE(protoPoolHdr, 4, protoBytes.length);
			protoPoolBuf.add(protoPoolHdr);
			protoPoolBuf.add(protoBytes);
			protoPoolBuf.add(Bytes.alloc(4)); // sigCount = 0
			var withProtoPool = buildWithReplacedSection(res3.bytes, BbcWriter.SEC_POOL, protoPoolBuf.getBytes());
			if (checkDecodeErr(withProtoPool, "FORBIDDEN_IDENTIFIER", "pool_forbidden_proto")) wu23NegPassed = wu23NegPassed + 1;

			var ctorBytes = Bytes.ofString("constructor");
			var ctorDataBuf = new BytesBuffer();
			var ctorHdr = Bytes.alloc(8);
			writeU32LE(ctorHdr, 0, 1);
			writeU32LE(ctorHdr, 4, ctorBytes.length);
			ctorDataBuf.add(ctorHdr);
			ctorDataBuf.add(ctorBytes);
			ctorDataBuf.addByte(4); // DKBytes
			ctorDataBuf.add(Bytes.alloc(8)); // declOrder=0, payloadLen=0
			var withCtorData = buildWithAddedDataSection(res3.bytes, ctorDataBuf.getBytes());
			if (checkDecodeErr(withCtorData, "FORBIDDEN_IDENTIFIER", "data_forbidden_constructor")) wu23NegPassed = wu23NegPassed + 1;

			// 9l. Hardening limits: maxSections = 65, maxTlvNodes, maxCodeBytes, drop_local OOB
			var tooManyHdr = Bytes.alloc(12);
			tooManyHdr.set(0, BbcWriter.MAGIC_0);
			tooManyHdr.set(1, BbcWriter.MAGIC_1);
			tooManyHdr.set(2, BbcWriter.MAGIC_2);
			tooManyHdr.set(3, BbcWriter.MAGIC_3);
			writeU16LE(tooManyHdr, 4, 1);
			writeU16LE(tooManyHdr, 6, 0);
			writeU16LE(tooManyHdr, 8, 65);
			writeU16LE(tooManyHdr, 10, 0);
			if (checkDecodeErr(tooManyHdr, "TOO_MANY_SECTIONS", "max_sections_65")) wu23NegPassed = wu23NegPassed + 1;

			var lowNodesOpts = BbcReader.defaultLoadOptions();
			lowNodesOpts.maxTlvNodes = 1;
			if (checkDecodeErrWithOpts(res3.bytes, lowNodesOpts, "MAX_TLV_NODES_EXCEEDED", "max_tlv_nodes_exceeded")) wu23NegPassed = wu23NegPassed + 1;

			var lowCodeOpts = BbcReader.defaultLoadOptions();
			lowCodeOpts.maxCodeBytes = 1;
			if (checkDecodeErrWithOpts(res3.bytes, lowCodeOpts, "MAX_CODE_BYTES_EXCEEDED", "max_code_bytes_exceeded")) wu23NegPassed = wu23NegPassed + 1;

			// 9l-bis. P2-1: explicit <= 0 load options rejected with INVALID_LOAD_OPTIONS (no dead ternary guard)
			var zeroDepthOpts = BbcReader.defaultLoadOptions();
			zeroDepthOpts.maxTlvDepth = 0;
			if (checkDecodeErrWithOpts(res3.bytes, zeroDepthOpts, "INVALID_LOAD_OPTIONS", "invalid_opts_max_tlv_depth_0")) wu23NegPassed = wu23NegPassed + 1;

			var negDepthOpts = BbcReader.defaultLoadOptions();
			negDepthOpts.maxTlvDepth = -1;
			if (checkDecodeErrWithOpts(res3.bytes, negDepthOpts, "INVALID_LOAD_OPTIONS", "invalid_opts_max_tlv_depth_neg")) wu23NegPassed = wu23NegPassed + 1;

			var zeroSecOpts = BbcReader.defaultLoadOptions();
			zeroSecOpts.maxSections = 0;
			if (checkDecodeErrWithOpts(res3.bytes, zeroSecOpts, "INVALID_LOAD_OPTIONS", "invalid_opts_max_sections_0")) wu23NegPassed = wu23NegPassed + 1;

			var zeroNodesOpts = BbcReader.defaultLoadOptions();
			zeroNodesOpts.maxTlvNodes = 0;
			if (checkDecodeErrWithOpts(res3.bytes, zeroNodesOpts, "INVALID_LOAD_OPTIONS", "invalid_opts_max_tlv_nodes_0")) wu23NegPassed = wu23NegPassed + 1;

			var zeroCodeOpts = BbcReader.defaultLoadOptions();
			zeroCodeOpts.maxCodeBytes = 0;
			if (checkDecodeErrWithOpts(res3.bytes, zeroCodeOpts, "INVALID_LOAD_OPTIONS", "invalid_opts_max_code_bytes_0")) wu23NegPassed = wu23NegPassed + 1;

			// 9l-ter. P2-1: active maxTlvDepth enforcement (BODY fn depth=2 > 1, nested OP_FAULT_BOUNDARY depth=4 > 3)
			var depth1Opts = BbcReader.defaultLoadOptions();
			depth1Opts.maxTlvDepth = 1;
			if (checkDecodeErrWithOpts(res3.bytes, depth1Opts, "MAX_TLV_DEPTH_EXCEEDED", "max_tlv_depth_1_body_fn")) wu23NegPassed = wu23NegPassed + 1;

			var nestedFaultBody = new BytesBuffer();
			// constCount=0, fnCount=1, fnIdx=0, localCount=0, inoutMask=0, codeLen=9
			// code: FAULT_ENTER, FAULT_ENTER, FAULT_EXIT, FAULT_EXIT, OP_CONST_UNIT
			nestedFaultBody.add(bytesFromInts([
				0, 0, 0, 0,
				1, 0, 0, 0,
				0, 0, 0, 0,
				0, 0, 0, 0,
				0, 0, 0, 0,
				9, 0, 0, 0,
				BbcWriter.OP_FAULT_BOUNDARY, BbcWriter.FAULT_ENTER,
				BbcWriter.OP_FAULT_BOUNDARY, BbcWriter.FAULT_ENTER,
				BbcWriter.OP_FAULT_BOUNDARY, BbcWriter.FAULT_EXIT,
				BbcWriter.OP_FAULT_BOUNDARY, BbcWriter.FAULT_EXIT,
				BbcWriter.OP_CONST_UNIT
			]));
			var nestedFaultBbc = buildWithReplacedSection(res3.bytes, BbcWriter.SEC_BODY, nestedFaultBody.getBytes());
			var depth3Opts = BbcReader.defaultLoadOptions();
			depth3Opts.maxTlvDepth = 3;
			if (checkDecodeErrWithOpts(nestedFaultBbc, depth3Opts, "MAX_TLV_DEPTH_EXCEEDED", "max_tlv_depth_3_nested_fault_boundary")) wu23NegPassed = wu23NegPassed + 1;

			// 9l-quater. P2-2: META.typeFnCount and META.exportedDataCount accounted in maxTlvNodes
			var baseNodes = 0;
			switch (BbcReader.decode(res3.bytes)) {
				case Ok(bm):
					baseNodes = bm.poolStrings.length + bm.poolSigs.length + bm.metaDecls.length;
				case Err(_):
					failures++;
			}
			var origMetaOff = findSectionOffset(res3.bytes, BbcWriter.SEC_META);
			var origMetaLen = 0;
			var msIdx = 0;
			var msCount = readU16LE(res3.bytes, 8);
			while (msIdx < msCount) {
				var mep = BbcWriter.HEADER_SIZE + msIdx * BbcWriter.DIR_ENTRY_SIZE;
				if (readU16LE(res3.bytes, mep) == BbcWriter.SEC_META) {
					origMetaLen = readU32LE(res3.bytes, mep + 8);
				}
				msIdx = msIdx + 1;
			}
			var origMeta = res3.bytes.sub(origMetaOff, origMetaLen);
			var metaTypeFnBypass = copyBytes(origMeta);
			// In META: trailer is typeFnCount(4) + exportedDataCount(4) when both are 0
			writeU32LE(metaTypeFnBypass, metaTypeFnBypass.length - 8, 10);
			var typeFnBypassBbc = buildWithReplacedSection(res3.bytes, BbcWriter.SEC_META, metaTypeFnBypass);
			var tightMetaOpts = BbcReader.defaultLoadOptions();
			tightMetaOpts.maxTlvNodes = baseNodes + 2;
			if (checkDecodeErrWithOpts(typeFnBypassBbc, tightMetaOpts, "MAX_TLV_NODES_EXCEEDED", "meta_typefn_count_exceeds_max_tlv_nodes")) wu23NegPassed = wu23NegPassed + 1;

			var metaDataDigestBypass = copyBytes(origMeta);
			writeU32LE(metaDataDigestBypass, metaDataDigestBypass.length - 4, 10);
			var dataDigestBypassBbc = buildWithReplacedSection(res3.bytes, BbcWriter.SEC_META, metaDataDigestBypass);
			if (checkDecodeErrWithOpts(dataDigestBypassBbc, tightMetaOpts, "MAX_TLV_NODES_EXCEEDED", "meta_exported_data_count_exceeds_max_tlv_nodes")) wu23NegPassed = wu23NegPassed + 1;

			// drop_local (0x25) slot 5 when localCount = 1
			var oobDropCode = bytesFromInts([BbcWriter.OP_DROP_LOCAL, 5, 0, 0, 0]);
			var oobDropErr = BbcReader.validateCodeStreamWithBounds(oobDropCode, 0, null, null, 1);
			if (oobDropErr != null && oobDropErr.code == "LOCAL_SLOT_OOB") {
				wu23NegPassed = wu23NegPassed + 1;
				Console.log("WU23 NEG OK [ERR LOCAL_SLOT_OOB] drop_local_oob");
			} else {
				failures++;
				Console.log("WU23 NEG FAIL drop_local_oob");
			}

			// 9m. Untrusted plugin gate: CAP_PURE_HOST rejected under both header flag & host option; typeFns stripped
			var pureHostBytes = copyBytes(res3.bytes);
			var metaOff2 = findSectionOffset(pureHostBytes, BbcWriter.SEC_META);
			// META: moduleNameIdx(4) + declCount(4) + declOrder(4) + declKind(1) + namePoolIdx(4) + capFlags(2)
			writeU16LE(pureHostBytes, metaOff2 + 17, BbcWriter.CAP_PURE_HOST);
			var untrustedOpts = BbcReader.defaultLoadOptions();
			untrustedOpts.untrusted = true;
			if (checkDecodeErrWithOpts(pureHostBytes, untrustedOpts, "UNTRUSTED_PURE_HOST", "untrusted_opt_rejects_cap_pure_host")) wu23NegPassed = wu23NegPassed + 1;

			var flaggedPureHost = copyBytes(pureHostBytes);
			writeU16LE(flaggedPureHost, 6, BbcWriter.FLAG_UNTRUSTED_PLUGIN);
			if (checkDecodeErr(flaggedPureHost, "UNTRUSTED_PURE_HOST", "untrusted_flag_rejects_cap_pure_host")) wu23NegPassed = wu23NegPassed + 1;

			// Clean untrusted module decodes Ok with executeTypeFns == false and typeFns.length == 0
			switch (BbcReader.decodeWithOptions(res3.bytes, untrustedOpts)) {
				case Ok(dm):
					if (!dm.executeTypeFns && dm.typeFns.length == 0) {
						wu23PosPassed = wu23PosPassed + 1;
						Console.log("WU23 POS OK [untrusted plugin loads with executeTypeFns=false & typeFns stripped]");
					} else {
						failures++;
						Console.log("WU23 POS FAIL [untrusted plugin typeFns/executeTypeFns]");
					}
				case Err(e):
					failures++;
					Console.log("WU23 POS FAIL [untrusted clean load] " + e.code + ": " + e.message);
			}
		}
		assertTrue(wu23PosPassed == 17, "WU-23 positive suite passed 17/17 (got " + wu23PosPassed + ")");
		assertTrue(wu23NegPassed == 41, "WU-23 negative suite passed 41/41 (got " + wu23NegPassed + ")");

		// RM-28: exact Int64/UInt64, BID128 16B vector, paramCount overflow
		switch (BbcWriter.parseExactInt64Pair("0xFFFFFFFF", true)) {
			case Ok(p):
				assertTrue(p.lo == -1 && p.hi == 0, "RM-28 0xFFFFFFFFu64 exact (lo=0xFFFFFFFF, hi=0)");
			case Err(e):
				assertTrue(false, "RM-28 0xFFFFFFFFu64 failed: " + e);
		}
		switch (BbcWriter.parseExactInt64Pair("9223372036854775807", false)) {
			case Ok(p):
				assertTrue(p.lo == -1 && p.hi == 0x7FFFFFFF, "RM-28 INT64_MAX exact (lo=0xFFFFFFFF, hi=0x7FFFFFFF)");
			case Err(e):
				assertTrue(false, "RM-28 INT64_MAX failed: " + e);
		}
		switch (BbcWriter.parseExactInt64Pair("-9223372036854775808", false)) {
			case Ok(p):
				assertTrue(p.lo == 0 && p.hi == -2147483648, "RM-28 INT64_MIN exact (lo=0, hi=0x80000000)");
			case Err(e):
				assertTrue(false, "RM-28 INT64_MIN failed: " + e);
		}
		switch (BbcWriter.parseExactInt64Pair("9223372036854775808", false)) {
			case Ok(_):
				assertTrue(false, "RM-28 INT64_MAX+1 signed should overflow");
			case Err(_):
				assertTrue(true, "RM-28 INT64_MAX+1 signed rejected");
		}
		switch (BbcWriter.encodeBid128("1")) {
			case Ok(b):
				assertTrue(b.length == 16 && b.get(0) == 0x01 && b.get(14) == 0x40 && b.get(15) == 0x30, "RM-28 BID128(1) matches IEEE 754-2008 16B LE vector");
			case Err(e):
				assertTrue(false, "RM-28 BID128(1) failed: " + e);
		}
		switch (BbcWriter.encodeBid128("12.34")) {
			case Ok(b):
				assertTrue(b.length == 16 && b.get(0) == 0xD2 && b.get(1) == 0x04 && b.get(14) == 0x3C && b.get(15) == 0x30, "RM-28 BID128(12.34) matches IEEE 754-2008 16B LE vector");
			case Err(e):
				assertTrue(false, "RM-28 BID128(12.34) failed: " + e);
		}
		var rm28MetaBuf = new haxe.io.BytesBuffer();
		var rm28Sem = BbcWriter.computeCompilerSemanticsDigest(BbcWriter.DEFAULT_COMPILER_SEMANTICS_VERSION);
		var rm28Cfg = BbcWriter.computeTypeVmConfigDigest(BbcWriter.DEFAULT_TVM_MAX_DEPTH, BbcWriter.DEFAULT_TVM_MAX_FUEL, BbcWriter.DEFAULT_TVM_MAX_CACHE, BbcWriter.DEFAULT_TVM_MAX_KEY_LEN);
		var rm28Over = BbcWriter.writeMetaTrailer(rm28MetaBuf, rm28Sem, rm28Cfg, [{namePoolIdx: 0, irDigest: rm28Sem, isExported: 1, paramCount: 70000}], []);
		switch (rm28Over) {
			case Ok(_):
				assertTrue(false, "RM-28 paramCount=70000 should fail");
			case Err(_):
				assertTrue(true, "RM-28 paramCount=70000 rejected");
		}
		// RM-28: 1f32, 1f64, invalid float string emit checks
		var rm28Src = "pub fn f32One() -> Float32 { return 1f32 }\npub fn f64One() -> Float { return 1f64 }\n";
		switch (Lexer.tokenize("rm28.beep", rm28Src)) {
			case Err(le):
				assertTrue(false, "RM-28 1f32/1f64 lex failed: " + le.message);
			case Ok(rm28Tokens):
				switch (Parser.parse(rm28Tokens, "rm28.beep")) {
					case Err(pe):
						assertTrue(false, "RM-28 1f32/1f64 parse failed: " + pe.message);
					case Ok(rm28Mod):
						var rm28Emit = emitModuleViaBir("rm28.beep", rm28Mod, false);
						assertTrue(rm28Emit != null, "RM-28 1f32/1f64 emit via BIR succeeded");
						if (rm28Emit != null) {
							switch (BbcReader.decode(rm28Emit.bytes)) {
								case Ok(dm):
									var sawF32 = false;
									var sawF64 = false;
									var ri = 0;
									while (ri < dm.functions.length) {
										var fn = dm.functions[ri];
										var off = (fn.code.length >= 6 && fn.code.get(0) == BbcWriter.OP_BLOCK) ? 5 : 0;
										if (fnNameMatches(fn.name, "f32One") && fn.code.length > off && fn.code.get(off) == BbcWriter.OP_CONST_F32) sawF32 = true;
										if (fnNameMatches(fn.name, "f64One") && fn.code.length > off && fn.code.get(off) == BbcWriter.OP_CONST_F64) sawF64 = true;
										ri = ri + 1;
									}
									assertTrue(sawF32, "RM-28 1f32 emits OP_CONST_F32");
									assertTrue(sawF64, "RM-28 1f64 emits OP_CONST_F64");
								case Err(e):
									assertTrue(false, "RM-28 1f32/1f64 decode failed: " + e.code + ": " + e.message);
							}
						}
						// RM-28 negative case: invalid float literal string rejected by BIR pipeline
						var rm28BadDecls = rm28Mod.decls.slice(0, 0);
						var di = 0;
						while (di < rm28Mod.decls.length) {
							switch (rm28Mod.decls[di]) {
								case DFn(fd) if (fd.name == "f32One"):
									var badBody:FnBody = FBlock([SReturn(EFloat("not_a_float", SF32, fd.span), fd.span)]);
									rm28BadDecls.push(DFn({
										vis: fd.vis,
										attrs: fd.attrs,
										effect: fd.effect,
										isFlow: fd.isFlow,
										isExtern: fd.isExtern,
										name: fd.name,
										typeParams: fd.typeParams,
										params: fd.params,
										retType: fd.retType,
										fromParam: fd.fromParam,
										whereBounds: fd.whereBounds,
										body: badBody,
										span: fd.span
									}));
								case _:
							}
							di = di + 1;
						}
						var rm28BadMod:ModuleDecl = {name: rm28Mod.name, imports: rm28Mod.imports, decls: rm28BadDecls, span: rm28Mod.span};
						var rm28BadEmit = emitModuleViaBir("rm28_bad.beep", rm28BadMod, false, false);
						assertTrue(rm28BadEmit == null, "RM-28 invalid f32 float literal rejected by BIR pipeline");
				}
		}

		Console.log("SUMMARY: trywrites=" + trywritePassed + "/48 wu01Pos=" + wu01PosPassed + "/3 wu01Neg=" + wu01NegPassed + "/14 wu20Ops=" + wu20OpsPassed + "/46 wu20Neg=" + wu20NegPassed + "/18 wu23Pos=" + wu23PosPassed + "/17 wu23Neg=" + wu23NegPassed + "/41 rm25b=" + runRm25bSuite() + "/6 rm29Neg=" + runRm29Suite() + "/7 waveV23=" + runWaveV23Suite() + "/25 failures=" + failures);
	}

	@:test("BbcAssertTest")
	public static function testSuite():Void {
		runSuite(BeepTestPaths.resolveRepoPath("packages/beep/trywrites"));
		Test.equals(0, failures, "BbcAssertTest failures");
	}

	public static function main():Void {
		var args = Process.args();
		var dir = args.length > 0 ? args[0] : BeepTestPaths.resolveRepoPath("packages/beep/trywrites");
		runSuite(dir);
		if (failures > 0) {
			Process.exit(1);
		}
	}

	static function buildMinimalRm29Bbc(
		consts:Array<{kind:Int, data:Bytes}>,
		fns:Array<{fnIdx:Int, localCount:Int, code:Bytes}>,
		includeSigFn:Bool,
		extraInterfaceCount:Int
	):Bytes {
		var pool = new BytesBuffer();
		var strs:Array<String> = ["test_mod", "main", "() -> Int"];
		if (extraInterfaceCount > 0) {
			strs.push("IFoo");
			strs.push("interface");
		}
		BbcWriter.writeU32LE(pool, strs.length);
		var si = 0;
		while (si < strs.length) {
			BbcWriter.writeLengthPrefixedString(pool, strs[si]);
			si = si + 1;
		}
		var sigCount = (includeSigFn ? 1 : 0) + extraInterfaceCount;
		BbcWriter.writeU32LE(pool, sigCount);
		if (includeSigFn) {
			pool.addByte(BbcWriter.SIG_FN);
			BbcWriter.writeU32LE(pool, 1);
			BbcWriter.writeU32LE(pool, 2);
		}
		var ii = 0;
		while (ii < extraInterfaceCount) {
			pool.addByte(BbcWriter.SIG_TYPE);
			BbcWriter.writeU32LE(pool, 3);
			BbcWriter.writeU32LE(pool, 4);
			ii = ii + 1;
		}
		var poolBytes = pool.getBytes();

		var meta = new BytesBuffer();
		BbcWriter.writeU32LE(meta, 0);
		BbcWriter.writeU32LE(meta, 0);
		var z16 = Bytes.alloc(16);
		meta.add(z16);
		meta.add(z16);
		BbcWriter.writeU32LE(meta, 0);
		BbcWriter.writeU32LE(meta, 0);
		var metaBytes = meta.getBytes();

		var body = new BytesBuffer();
		BbcWriter.writeU32LE(body, consts.length);
		var ci = 0;
		while (ci < consts.length) {
			body.addByte(consts[ci].kind);
			BbcWriter.writeU32LE(body, consts[ci].data.length);
			body.add(consts[ci].data);
			ci = ci + 1;
		}
		BbcWriter.writeU32LE(body, fns.length);
		var fi = 0;
		while (fi < fns.length) {
			var fn = fns[fi];
			BbcWriter.writeU32LE(body, fn.fnIdx);
			BbcWriter.writeU32LE(body, fn.localCount);
			BbcWriter.writeU32LE(body, 0);
			BbcWriter.writeU32LE(body, fn.code.length);
			body.add(fn.code);
			fi = fi + 1;
		}
		var bodyBytes = body.getBytes();

		var secIds:Array<Int> = [BbcWriter.SEC_META, BbcWriter.SEC_POOL, BbcWriter.SEC_BODY];
		var secPayloads:Array<Bytes> = [metaBytes, poolBytes, bodyBytes];
		var dirEnd = BbcWriter.HEADER_SIZE + secIds.length * BbcWriter.DIR_ENTRY_SIZE;
		var cur = dirEnd;
		var offs:Array<Int> = [];
		var di = 0;
		while (di < secIds.length) {
			offs.push(cur);
			var next = cur + secPayloads[di].length;
			while ((next & 3) != 0) next = next + 1;
			cur = next;
			di = di + 1;
		}
		var out = new BytesBuffer();
		out.addByte(BbcWriter.MAGIC_0);
		out.addByte(BbcWriter.MAGIC_1);
		out.addByte(BbcWriter.MAGIC_2);
		out.addByte(BbcWriter.MAGIC_3);
		BbcWriter.writeU16LE(out, BbcWriter.FORMAT_VERSION);
		BbcWriter.writeU16LE(out, 0);
		BbcWriter.writeU16LE(out, secIds.length);
		BbcWriter.writeU16LE(out, 0);
		di = 0;
		while (di < secIds.length) {
			BbcWriter.writeU16LE(out, secIds[di]);
			BbcWriter.writeU16LE(out, 0);
			BbcWriter.writeU32LE(out, offs[di]);
			BbcWriter.writeU32LE(out, secPayloads[di].length);
			BbcWriter.writeU32LE(out, 0);
			di = di + 1;
		}
		var written = dirEnd;
		di = 0;
		while (di < secIds.length) {
			out.add(secPayloads[di]);
			written = written + secPayloads[di].length;
			var target = (di + 1 < secIds.length) ? offs[di + 1] : cur;
			while (written < target) {
				out.addByte(0);
				written = written + 1;
			}
			di = di + 1;
		}
		return out.getBytes();
	}

	static function runRm29Suite():Int {
		var negPassed = 0;
		// Positive baseline: valid OP_IF_EXPR jumping to instruction boundary + valid OP_CONST_DECIMAL128
		var goodCode = new BytesBuffer();
		goodCode.addByte(BbcWriter.OP_IF_EXPR);
		goodCode.addByte(BbcWriter.IF_JUMP);
		BbcWriter.writeU32LE(goodCode, 6);
		goodCode.addByte(BbcWriter.OP_CONST_DECIMAL128);
		goodCode.addByte(BbcWriter.DEC128_TAG_POOL_STR);
		BbcWriter.writeU32LE(goodCode, 0);
		goodCode.addByte(BbcWriter.OP_CONST_UNIT);
		var goodBbc = buildMinimalRm29Bbc(
			[{kind: BbcWriter.CONST_DECIMAL128, data: Bytes.ofString("123.45e-2")}],
			[{fnIdx: 0, localCount: 0, code: goodCode.getBytes()}],
			true,
			0
		);
		switch (BbcReader.decode(goodBbc)) {
			case Ok(_):
				Console.log("RM29 POS OK [valid jump boundary + valid decimal128 literal]");
			case Err(e):
				failures++;
				Console.log("RM29 POS FAIL: " + e.code + " " + e.message);
		}

		// Case 1: jump into operand middle (target = 2 inside OP_IF_EXPR)
		var badJump = new BytesBuffer();
		badJump.addByte(BbcWriter.OP_IF_EXPR);
		badJump.addByte(BbcWriter.IF_JUMP);
		BbcWriter.writeU32LE(badJump, 2);
		badJump.addByte(BbcWriter.OP_CONST_UNIT);
		var bbc1 = buildMinimalRm29Bbc([], [{fnIdx: 0, localCount: 0, code: badJump.getBytes()}], true, 0);
		if (checkDecodeErr(bbc1, "INVALID_JUMP_TARGET", "rm29_01_jump_into_operand_middle")) negPassed = negPassed + 1;

		// Case 2: BODY.ConstPool cKind = 99
		var unitCode = Bytes.alloc(1);
		unitCode.set(0, BbcWriter.OP_CONST_UNIT);
		var bbc2 = buildMinimalRm29Bbc(
			[{kind: 99, data: Bytes.ofString("x")}],
			[{fnIdx: 0, localCount: 0, code: unitCode}],
			true,
			0
		);
		if (checkDecodeErr(bbc2, "BODY_BAD_CONST_KIND", "rm29_02_bad_const_kind_99")) negPassed = negPassed + 1;

		// Case 3: duplicate fnIdx
		var bbc3 = buildMinimalRm29Bbc([], [
			{fnIdx: 0, localCount: 0, code: unitCode},
			{fnIdx: 0, localCount: 0, code: unitCode}
		], true, 0);
		if (checkDecodeErr(bbc3, "BODY_DUPLICATE_FN_INDEX", "rm29_03_duplicate_fn_idx")) negPassed = negPassed + 1;

		// Case 4: out-of-bounds OP_LAMBDA fnIdx
		var badLam = new BytesBuffer();
		badLam.addByte(BbcWriter.OP_LAMBDA);
		badLam.addByte(BbcWriter.LAMBDA_CLOSURE);
		BbcWriter.writeU32LE(badLam, 5);
		var bbc4 = buildMinimalRm29Bbc([], [{fnIdx: 0, localCount: 0, code: badLam.getBytes()}], true, 0);
		if (checkDecodeErr(bbc4, "LAMBDA_FN_INDEX_OOB", "rm29_04_oob_op_lambda")) negPassed = negPassed + 1;

		// Case 5: out-of-bounds OP_INTERFACE_CALL ifaceIdx
		var badIc = new BytesBuffer();
		badIc.addByte(BbcWriter.OP_INTERFACE_CALL);
		BbcWriter.writeU32LE(badIc, 3);
		BbcWriter.writeU32LE(badIc, 0);
		var bbc5 = buildMinimalRm29Bbc([], [{fnIdx: 0, localCount: 0, code: badIc.getBytes()}], true, 1);
		if (checkDecodeErr(bbc5, "INTERFACE_CALL_INDEX_OOB", "rm29_05_oob_op_interface_call")) negPassed = negPassed + 1;

		// Case 6: invalid decimal ConstPool literal
		var badDecCode = new BytesBuffer();
		badDecCode.addByte(BbcWriter.OP_CONST_DECIMAL128);
		badDecCode.addByte(BbcWriter.DEC128_TAG_POOL_STR);
		BbcWriter.writeU32LE(badDecCode, 0);
		var bbc6 = buildMinimalRm29Bbc(
			[{kind: BbcWriter.CONST_DECIMAL128, data: Bytes.ofString("12.34.56")}],
			[{fnIdx: 0, localCount: 0, code: badDecCode.getBytes()}],
			true,
			0
		);
		if (checkDecodeErr(bbc6, "INVALID_DECIMAL_CONST", "rm29_06_invalid_decimal_const")) negPassed = negPassed + 1;

		// Case 7: missing SIG_FN rejected (no fallback name)
		var bbc7 = buildMinimalRm29Bbc([], [{fnIdx: 0, localCount: 0, code: unitCode}], false, 0);
		if (checkDecodeErr(bbc7, "BODY_FN_SIG_MISSING", "rm29_07_missing_sig_fn")) negPassed = negPassed + 1;

		assertTrue(negPassed == 7, "RM-29 negative suite passed 7/7 (got " + negPassed + ")");
		return negPassed;
	}

	static function runRm25bSuite():Int {
		var ok = 0;
		// Verify all 64-bit cast kinds decode cleanly and FAULT_THROW is accepted.
		var castKinds = [
			BbcWriter.CAST_TO_I64_CHECKED,
			BbcWriter.CAST_TO_I64_WRAPPING,
			BbcWriter.CAST_TO_U64_CHECKED,
			BbcWriter.CAST_TO_U64_WRAPPING
		];
		var ci = 0;
		while (ci < castKinds.length) {
			var codeBuf = new BytesBuffer();
			codeBuf.addByte(BbcWriter.OP_CONST_I32);
			BbcWriter.writeU32LE(codeBuf, 42);
			codeBuf.addByte(BbcWriter.OP_CAST_NUMERIC);
			codeBuf.addByte(castKinds[ci]);
			var bbc = buildMinimalRm29Bbc([], [{fnIdx: 0, localCount: 0, code: codeBuf.getBytes()}], true, 0);
			switch (BbcReader.decode(bbc)) {
				case Ok(_):
					ok = ok + 1;
				case Err(e):
					assertTrue(false, "rm25b castKind " + castKinds[ci] + " decode failed: " + e.message);
			}
			ci = ci + 1;
		}
		// Reject castKind > CAST_MAX
		var badCastBuf = new BytesBuffer();
		badCastBuf.addByte(BbcWriter.OP_CAST_NUMERIC);
		badCastBuf.addByte(BbcWriter.CAST_MAX + 1);
		var badBbc = buildMinimalRm29Bbc([], [{fnIdx: 0, localCount: 0, code: badCastBuf.getBytes()}], true, 0);
		if (checkDecodeErr(badBbc, "INVALID_CAST_KIND", "rm25b_cast_max_plus_1")) ok = ok + 1;
		// Accept FAULT_THROW in OP_FAULT_BOUNDARY
		var throwBuf = new BytesBuffer();
		throwBuf.addByte(BbcWriter.OP_CONST_I32);
		BbcWriter.writeU32LE(throwBuf, 7);
		throwBuf.addByte(BbcWriter.OP_FAULT_BOUNDARY);
		throwBuf.addByte(BbcWriter.FAULT_THROW);
		var throwBbc = buildMinimalRm29Bbc([], [{fnIdx: 0, localCount: 0, code: throwBuf.getBytes()}], true, 0);
		switch (BbcReader.decode(throwBbc)) {
			case Ok(_):
				ok = ok + 1;
			case Err(e):
				assertTrue(false, "rm25e FAULT_THROW decode failed: " + e.message);
		}
		assertTrue(ok == 6, "RM-25b/25e suite passed 6/6 (got " + ok + ")");
		return ok;
	}

	static function buildV23Bbc(
		headerFlags:Int,
		poolStrings:Array<String>,
		poolSigs:Array<{kind:Int, nameIdx:Int, detailIdx:Int}>,
		metaDecls:Array<{declOrder:Int, declKind:Int, namePoolIdx:Int, capFlags:Int, isPub:Int}>,
		dataDigests:Array<{namePoolIdx:Int, digest:Bytes}>,
		fns:Array<{fnIdx:Int, localCount:Int, code:Bytes}>,
		extraSecIds:Array<Int>,
		extraSecFlags:Array<Int>,
		extraSecPayloads:Array<Bytes>
	):Bytes {
		var pool = new BytesBuffer();
		BbcWriter.writeU32LE(pool, poolStrings.length);
		var si = 0;
		while (si < poolStrings.length) {
			BbcWriter.writeLengthPrefixedString(pool, poolStrings[si]);
			si = si + 1;
		}
		BbcWriter.writeU32LE(pool, poolSigs.length);
		si = 0;
		while (si < poolSigs.length) {
			var sg = poolSigs[si];
			pool.addByte(sg.kind);
			BbcWriter.writeU32LE(pool, sg.nameIdx);
			BbcWriter.writeU32LE(pool, sg.detailIdx);
			si = si + 1;
		}
		var poolBytes = pool.getBytes();

		var meta = new BytesBuffer();
		BbcWriter.writeU32LE(meta, 0);
		BbcWriter.writeU32LE(meta, metaDecls.length);
		var di = 0;
		while (di < metaDecls.length) {
			var md = metaDecls[di];
			BbcWriter.writeU32LE(meta, md.declOrder);
			meta.addByte(md.declKind);
			BbcWriter.writeU32LE(meta, md.namePoolIdx);
			BbcWriter.writeU16LE(meta, md.capFlags);
			meta.addByte(md.isPub);
			di = di + 1;
		}
		var z16 = Bytes.alloc(BbcWriter.DIGEST_BYTES);
		meta.add(z16);
		meta.add(z16);
		BbcWriter.writeU32LE(meta, 0);
		BbcWriter.writeU32LE(meta, dataDigests.length);
		di = 0;
		while (di < dataDigests.length) {
			BbcWriter.writeU32LE(meta, dataDigests[di].namePoolIdx);
			meta.add(dataDigests[di].digest);
			di = di + 1;
		}
		var metaBytes = meta.getBytes();

		var body = new BytesBuffer();
		BbcWriter.writeU32LE(body, 0);
		BbcWriter.writeU32LE(body, fns.length);
		var fi = 0;
		while (fi < fns.length) {
			var fn = fns[fi];
			BbcWriter.writeU32LE(body, fn.fnIdx);
			BbcWriter.writeU32LE(body, fn.localCount);
			BbcWriter.writeU32LE(body, 0);
			BbcWriter.writeU32LE(body, fn.code.length);
			body.add(fn.code);
			fi = fi + 1;
		}
		var bodyBytes = body.getBytes();

		var secIds:Array<Int> = [BbcWriter.SEC_META, BbcWriter.SEC_POOL, BbcWriter.SEC_BODY];
		var secFlags:Array<Int> = [0, 0, 0];
		var secPayloads:Array<Bytes> = [metaBytes, poolBytes, bodyBytes];
		var ei = 0;
		while (ei < extraSecIds.length) {
			secIds.push(extraSecIds[ei]);
			secFlags.push(extraSecFlags[ei]);
			secPayloads.push(extraSecPayloads[ei]);
			ei = ei + 1;
		}

		var dirEnd = BbcWriter.HEADER_SIZE + secIds.length * BbcWriter.DIR_ENTRY_SIZE;
		var cur = dirEnd;
		var offs:Array<Int> = [];
		var i = 0;
		while (i < secIds.length) {
			offs.push(cur);
			var next = cur + secPayloads[i].length;
			while ((next & 3) != 0) next = next + 1;
			cur = next;
			i = i + 1;
		}
		var out = new BytesBuffer();
		out.addByte(BbcWriter.MAGIC_0);
		out.addByte(BbcWriter.MAGIC_1);
		out.addByte(BbcWriter.MAGIC_2);
		out.addByte(BbcWriter.MAGIC_3);
		BbcWriter.writeU16LE(out, BbcWriter.FORMAT_VERSION);
		BbcWriter.writeU16LE(out, headerFlags);
		BbcWriter.writeU16LE(out, secIds.length);
		BbcWriter.writeU16LE(out, 0);
		i = 0;
		while (i < secIds.length) {
			BbcWriter.writeU16LE(out, secIds[i]);
			BbcWriter.writeU16LE(out, secFlags[i]);
			BbcWriter.writeU32LE(out, offs[i]);
			BbcWriter.writeU32LE(out, secPayloads[i].length);
			BbcWriter.writeU32LE(out, 0);
			i = i + 1;
		}
		var written = dirEnd;
		i = 0;
		while (i < secIds.length) {
			out.add(secPayloads[i]);
			written = written + secPayloads[i].length;
			var target = (i + 1 < secIds.length) ? offs[i + 1] : cur;
			while (written < target) {
				out.addByte(0);
				written = written + 1;
			}
			i = i + 1;
		}
		return out.getBytes();
	}

	static function buildSmapSection(fileName:String, entries:Array<{kind:Int, itemIdx:Int, line:Int, col:Int}>):Bytes {
		var buf = new BytesBuffer();
		BbcWriter.writeLengthPrefixedString(buf, fileName);
		BbcWriter.writeU32LE(buf, entries.length);
		var i = 0;
		while (i < entries.length) {
			var e = entries[i];
			buf.addByte(e.kind);
			BbcWriter.writeU32LE(buf, e.itemIdx);
			BbcWriter.writeU32LE(buf, e.line);
			BbcWriter.writeU32LE(buf, e.col);
			i = i + 1;
		}
		return buf.getBytes();
	}

	static function buildDataSection(tables:Array<{name:String, kind:Int, declOrder:Int, payload:Bytes}>):Bytes {
		var buf = new BytesBuffer();
		BbcWriter.writeU32LE(buf, tables.length);
		var i = 0;
		while (i < tables.length) {
			var t = tables[i];
			BbcWriter.writeLengthPrefixedString(buf, t.name);
			buf.addByte(t.kind);
			BbcWriter.writeU32LE(buf, t.declOrder);
			BbcWriter.writeU32LE(buf, t.payload.length);
			buf.add(t.payload);
			i = i + 1;
		}
		return buf.getBytes();
	}

	static function checkDecodeOk(bbc:Bytes, label:String):Bool {
		switch (BbcReader.decode(bbc)) {
			case Ok(_):
				return true;
			case Err(e):
				failures++;
				Console.log("V23 POS FAIL " + label + " -> " + e.code + ": " + e.message);
				return false;
		}
	}

	static function runWaveV23Suite():Int {
		var ok = 0;
		var unitBuf = new BytesBuffer();
		unitBuf.addByte(BbcWriter.OP_CONST_UNIT);
		var unitCode = unitBuf.getBytes();
		var baseStrings = ["v23_mod", "main", "0", "tbl"];
		var baseSigs = [{kind: BbcWriter.SIG_FN, nameIdx: 1, detailIdx: 2}];
		var baseFns = [{fnIdx: 0, localCount: 0, code: unitCode}];

		// R5-02: DATA duplicate table, digest mismatch, missing table, valid digest
		var p1 = Bytes.ofString("hello");
		var p1Digest = BbcWriter.sha256Prefix16Bytes([p1]);
		var goodData = buildDataSection([{name: "tbl", kind: 4, declOrder: 0, payload: p1}]);
		var dupData = buildDataSection([
			{name: "tbl", kind: 4, declOrder: 0, payload: p1},
			{name: "tbl", kind: 4, declOrder: 1, payload: p1}
		]);
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], baseFns, [BbcWriter.SEC_DATA], [BbcWriter.SEC_FLAG_OPTIONAL], [dupData]),
			"DATA_DUPLICATE_TABLE", "v23_r502_dup_table"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [{namePoolIdx: 3, digest: Bytes.alloc(BbcWriter.DIGEST_BYTES)}], baseFns, [BbcWriter.SEC_DATA], [BbcWriter.SEC_FLAG_OPTIONAL], [goodData]),
			"DATA_DIGEST_MISMATCH", "v23_r502_digest_mismatch"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [{namePoolIdx: 3, digest: p1Digest}], baseFns, [], [], []),
			"DATA_DIGEST_MISSING_TABLE", "v23_r502_missing_table"
		)) ok = ok + 1;
		if (checkDecodeOk(
			buildV23Bbc(0, baseStrings, baseSigs, [], [{namePoolIdx: 3, digest: p1Digest}], baseFns, [BbcWriter.SEC_DATA], [BbcWriter.SEC_FLAG_OPTIONAL], [goodData]),
			"v23_r502_valid_digest"
		)) ok = ok + 1;

		// R5-03: FLAG_HAS_DEBUG_SMAP vs SEC_SMAP consistency
		var goodSmap = buildSmapSection("m.beep", [{kind: BbcWriter.SMAP_DECL, itemIdx: 0, line: 1, col: 1}]);
		if (checkDecodeErr(
			buildV23Bbc(BbcWriter.FLAG_HAS_DEBUG_SMAP, baseStrings, baseSigs, [], [], baseFns, [], [], []),
			"SMAP_FLAG_MISMATCH", "v23_r503_flag_without_smap"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], baseFns, [BbcWriter.SEC_SMAP], [BbcWriter.SEC_FLAG_OPTIONAL], [goodSmap]),
			"SMAP_FLAG_MISMATCH", "v23_r503_smap_without_flag"
		)) ok = ok + 1;
		if (checkDecodeOk(
			buildV23Bbc(BbcWriter.FLAG_HAS_DEBUG_SMAP, baseStrings, baseSigs, [], [], baseFns, [BbcWriter.SEC_SMAP], [BbcWriter.SEC_FLAG_OPTIONAL], [goodSmap]),
			"v23_r503_valid_smap"
		)) ok = ok + 1;

		// R5-04: SMAP 13-byte entry validation
		var badSmapKind = buildSmapSection("m.beep", [{kind: 9, itemIdx: 0, line: 1, col: 1}]);
		var badSmapItem = buildSmapSection("m.beep", [{kind: BbcWriter.SMAP_STMT, itemIdx: 0x80000000, line: 1, col: 1}]);
		var badSmapLine = buildSmapSection("m.beep", [{kind: BbcWriter.SMAP_DECL, itemIdx: 0, line: 0, col: 1}]);
		var badSmapCol = buildSmapSection("m.beep", [{kind: BbcWriter.SMAP_DECL, itemIdx: 0, line: 1, col: 0}]);
		if (checkDecodeErr(
			buildV23Bbc(BbcWriter.FLAG_HAS_DEBUG_SMAP, baseStrings, baseSigs, [], [], baseFns, [BbcWriter.SEC_SMAP], [BbcWriter.SEC_FLAG_OPTIONAL], [badSmapKind]),
			"SMAP_INVALID_ENTRY", "v23_r504_bad_kind"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(BbcWriter.FLAG_HAS_DEBUG_SMAP, baseStrings, baseSigs, [], [], baseFns, [BbcWriter.SEC_SMAP], [BbcWriter.SEC_FLAG_OPTIONAL], [badSmapItem]),
			"SMAP_INVALID_ENTRY", "v23_r504_bad_item_bit31"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(BbcWriter.FLAG_HAS_DEBUG_SMAP, baseStrings, baseSigs, [], [], baseFns, [BbcWriter.SEC_SMAP], [BbcWriter.SEC_FLAG_OPTIONAL], [badSmapLine]),
			"SMAP_INVALID_ENTRY", "v23_r504_bad_line"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(BbcWriter.FLAG_HAS_DEBUG_SMAP, baseStrings, baseSigs, [], [], baseFns, [BbcWriter.SEC_SMAP], [BbcWriter.SEC_FLAG_OPTIONAL], [badSmapCol]),
			"SMAP_INVALID_ENTRY", "v23_r504_bad_col"
		)) ok = ok + 1;

		// R5-05: POOL.sigDescs.kind & META.decls kind/capFlags/isPub
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, [{kind: 0, nameIdx: 1, detailIdx: 2}], [], [], baseFns, [], [], []),
			"POOL_INVALID_SIG_KIND", "v23_r505_bad_sig_kind"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [{declOrder: 0, declKind: 22, namePoolIdx: 1, capFlags: 0, isPub: 1}], [], baseFns, [], [], []),
			"META_INVALID_DECL_KIND", "v23_r505_bad_decl_kind"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [{declOrder: 0, declKind: BbcWriter.DK_FN, namePoolIdx: 1, capFlags: 0x0040, isPub: 1}], [], baseFns, [], [], []),
			"META_RESERVED_CAP_FLAG", "v23_r505_bad_cap_flag"
		)) ok = ok + 1;
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [{declOrder: 0, declKind: BbcWriter.DK_FN, namePoolIdx: 1, capFlags: 0, isPub: 2}], [], baseFns, [], [], []),
			"META_INVALID_IS_PUB", "v23_r505_bad_is_pub"
		)) ok = ok + 1;
		if (checkDecodeOk(
			buildV23Bbc(0, baseStrings, baseSigs, [{declOrder: 0, declKind: BbcWriter.DK_FN, namePoolIdx: 1, capFlags: BbcWriter.CAP_ASYNC, isPub: 1}], [], baseFns, [], [], []),
			"v23_r505_cap_async_valid"
		)) ok = ok + 1;

		// R5-06: OP_FAULT_BOUNDARY balance
		var fExit = new BytesBuffer();
		fExit.addByte(BbcWriter.OP_FAULT_BOUNDARY);
		fExit.addByte(BbcWriter.FAULT_EXIT);
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], [{fnIdx: 0, localCount: 0, code: fExit.getBytes()}], [], [], []),
			"UNBALANCED_FAULT_BOUNDARY", "v23_r506_extra_exit"
		)) ok = ok + 1;
		var fEnter = new BytesBuffer();
		fEnter.addByte(BbcWriter.OP_FAULT_BOUNDARY);
		fEnter.addByte(BbcWriter.FAULT_ENTER);
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], [{fnIdx: 0, localCount: 0, code: fEnter.getBytes()}], [], [], []),
			"UNBALANCED_FAULT_BOUNDARY", "v23_r506_unclosed_enter"
		)) ok = ok + 1;
		var fBal = new BytesBuffer();
		fBal.addByte(BbcWriter.OP_FAULT_BOUNDARY);
		fBal.addByte(BbcWriter.FAULT_ENTER);
		fBal.addByte(BbcWriter.OP_FAULT_BOUNDARY);
		fBal.addByte(BbcWriter.FAULT_EXIT);
		if (checkDecodeOk(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], [{fnIdx: 0, localCount: 0, code: fBal.getBytes()}], [], [], []),
			"v23_r506_balanced"
		)) ok = ok + 1;

		// R5-09: unknown sectionId in reserved range < 0x0100 vs >= 0x0100
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], baseFns, [0x00FF], [BbcWriter.SEC_FLAG_OPTIONAL], [Bytes.alloc(4)]),
			"UNKNOWN_RESERVED_SECTION_ID", "v23_r509_reserved_sec_id"
		)) ok = ok + 1;
		if (checkDecodeOk(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], baseFns, [0x0100], [BbcWriter.SEC_FLAG_OPTIONAL], [Bytes.alloc(4)]),
			"v23_r509_custom_optional_sec_id"
		)) ok = ok + 1;

		// R5-10: BID128 biasedExp >= 12288 rejected
		var badBid = Bytes.alloc(16);
		badBid.set(14, 0x00);
		badBid.set(15, 0x60); // biasedExp = 0x60 << 7 = 12288
		var bidCode = new BytesBuffer();
		bidCode.addByte(BbcWriter.OP_CONST_DECIMAL128);
		bidCode.addByte(BbcWriter.DEC128_TAG_BID128);
		bidCode.add(badBid);
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], [{fnIdx: 0, localCount: 0, code: bidCode.getBytes()}], [], [], []),
			"INVALID_DECIMAL_CONST", "v23_r510_bid128_exp_12288"
		)) ok = ok + 1;

		// R5-11: OP_CALL CALL_DIRECT / CALL_TAIL out-of-range fnIdx
		var badCall = new BytesBuffer();
		badCall.addByte(BbcWriter.OP_CALL);
		badCall.addByte(BbcWriter.CALL_DIRECT);
		BbcWriter.writeU32LE(badCall, 1);
		BbcWriter.writeU32LE(badCall, 0);
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], [{fnIdx: 0, localCount: 0, code: badCall.getBytes()}], [], [], []),
			"CALL_FN_INDEX_OUT_OF_RANGE", "v23_r511_call_direct_oob"
		)) ok = ok + 1;
		var badTail = new BytesBuffer();
		badTail.addByte(BbcWriter.OP_CALL);
		badTail.addByte(BbcWriter.CALL_TAIL);
		BbcWriter.writeU32LE(badTail, 5);
		BbcWriter.writeU32LE(badTail, 0);
		if (checkDecodeErr(
			buildV23Bbc(0, baseStrings, baseSigs, [], [], [{fnIdx: 0, localCount: 0, code: badTail.getBytes()}], [], [], []),
			"CALL_FN_INDEX_OUT_OF_RANGE", "v23_r511_call_tail_oob"
		)) ok = ok + 1;

		// V2-14: BbcWriter.writeMetaTrailer rejects bad digest length
		var mtBuf = new BytesBuffer();
		var mtRes = BbcWriter.writeMetaTrailer(mtBuf, Bytes.alloc(15), Bytes.alloc(16), [], []);
		switch (mtRes) {
			case Err(msg):
				if (msg.indexOf("META_DIGEST_LENGTH_MISMATCH") >= 0) ok = ok + 1;
				else assertTrue(false, "v214 unexpected err: " + msg);
			case Ok(_):
				assertTrue(false, "v214 writeMetaTrailer accepted 15-byte digest");
		}

		assertTrue(ok == 25, "Wave V2-3 suite passed 25/25 (got " + ok + ")");
		return ok;
	}
}

package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.FPHelper;
import std.Console;
import std.Process;
import std.Result;
import beep.BbcReader.BbcDecodedModule;
import beep.BbcWriter.BbcBodyConst;
import beep.VmExec.VmExecError;
import beep.VmExec.VmExecErrorCode;
import beep.VmExec.VmExecStats;
import beep.VmExec.VmSliceTable;
import beep.VmLower.FlatFunction;
import beep.VmLower.VmLowerError;
import beep.VmLower.VmLowerErrorCode;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.ExternalBufTable;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;

/**
 * Positive and negative tests for VmLower.hx and VmExec.hx covering
 * WU-29 and WU-30: deterministic .bbc -> flat integer bytecode lowering,
 * maxCompiledBytes enforcement, pcMap jump target resolution, vmFuel
 * metering, unboxed L1 literal opcodes (0x01..0x06), L2 BODY.ConstPool &
 * decimal128 opcodes (0x07..0x09), unop (0x1F), binop (0x20) across
 * i32/i64/f32/f64/bool, and cast_numeric (0x22).
 * Zero throw/try/catch/unwrap/expect, zero EReg, zero default:, zero StringBuf.
 */
class VmExecTest {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function check(cond:Bool, label:String):Void {
		if (cond) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL: " + label);
		}
	}

	static function checkEqInt(actual:Int, expected:Int, label:String):Void {
		if (actual == expected) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL: " + label + " (got " + Std.string(actual) + ", expected " + Std.string(expected) + ")");
		}
	}

	static function writeU32LE(buf:BytesBuffer, v:Int):Void {
		buf.addByte(v & 0xFF);
		buf.addByte((v >>> 8) & 0xFF);
		buf.addByte((v >>> 16) & 0xFF);
		buf.addByte((v >>> 24) & 0xFF);
	}

	static function writeF32LE(buf:BytesBuffer, v:Float):Void {
		writeU32LE(buf, FPHelper.floatToI32(v));
	}

	static function writeF64LE(buf:BytesBuffer, v:Float):Void {
		var bits = FPHelper.doubleToI64(v);
		writeU32LE(buf, bits.low);
		writeU32LE(buf, bits.high);
	}

	static function buildMinimalBbc(modName:String, fnName:String, code:Bytes):Bytes {
		var metaBuf = new BytesBuffer();
		BbcWriter.writeU32LE(metaBuf, 0);
		BbcWriter.writeU32LE(metaBuf, 1);
		BbcWriter.writeU32LE(metaBuf, 0);
		metaBuf.addByte(BbcWriter.DK_FN & 0xFF);
		BbcWriter.writeU32LE(metaBuf, 1);
		BbcWriter.writeU16LE(metaBuf, 0);
		metaBuf.addByte(1);
		BbcWriter.writeMetaTrailer(
			metaBuf,
			BbcWriter.computeCompilerSemanticsDigest(BbcWriter.DEFAULT_COMPILER_SEMANTICS_VERSION),
			BbcWriter.computeTypeVmConfigDigest(
				BbcWriter.DEFAULT_TVM_MAX_DEPTH,
				BbcWriter.DEFAULT_TVM_MAX_FUEL,
				BbcWriter.DEFAULT_TVM_MAX_CACHE,
				BbcWriter.DEFAULT_TVM_MAX_KEY_LEN
			),
			[],
			[]
		);
		var metaBytes = metaBuf.getBytes();

		var poolBuf = new BytesBuffer();
		BbcWriter.writeU32LE(poolBuf, 3);
		BbcWriter.writeLengthPrefixedString(poolBuf, modName);
		BbcWriter.writeLengthPrefixedString(poolBuf, fnName);
		BbcWriter.writeLengthPrefixedString(poolBuf, "()");
		BbcWriter.writeU32LE(poolBuf, 1);
		poolBuf.addByte(BbcWriter.SIG_FN & 0xFF);
		BbcWriter.writeU32LE(poolBuf, 1);
		BbcWriter.writeU32LE(poolBuf, 2);
		var poolBytes = poolBuf.getBytes();

		var bodyBuf = new BytesBuffer();
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeU32LE(bodyBuf, 1);
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeLengthPrefixedBytes(bodyBuf, code);
		var bodyBytes = bodyBuf.getBytes();

		var secIds = [BbcWriter.SEC_META, BbcWriter.SEC_POOL, BbcWriter.SEC_BODY];
		var secPayloads = [metaBytes, poolBytes, bodyBytes];

		var dirEnd = BbcWriter.HEADER_SIZE + BbcWriter.DIR_ENTRY_SIZE * 3;
		var cursor = dirEnd;
		var offsets:Array<Int> = [];
		var i = 0;
		while (i < 3) {
			offsets.push(cursor);
			cursor = BbcWriter.align4(cursor + secPayloads[i].length);
			i = i + 1;
		}

		var out = new BytesBuffer();
		out.addByte(BbcWriter.MAGIC_0);
		out.addByte(BbcWriter.MAGIC_1);
		out.addByte(BbcWriter.MAGIC_2);
		out.addByte(BbcWriter.MAGIC_3);
		BbcWriter.writeU16LE(out, BbcWriter.FORMAT_VERSION);
		BbcWriter.writeU16LE(out, 0);
		BbcWriter.writeU32LE(out, 3);

		i = 0;
		while (i < 3) {
			BbcWriter.writeU16LE(out, secIds[i]);
			BbcWriter.writeU16LE(out, 0);
			BbcWriter.writeU32LE(out, offsets[i]);
			BbcWriter.writeU32LE(out, secPayloads[i].length);
			BbcWriter.writeU32LE(out, 0);
			i = i + 1;
		}

		i = 0;
		while (i < 3) {
			out.add(secPayloads[i]);
			var padded = BbcWriter.align4(secPayloads[i].length) - secPayloads[i].length;
			var p = 0;
			while (p < padded) {
				out.addByte(0);
				p = p + 1;
			}
			i = i + 1;
		}
		return out.getBytes();
	}

	static function buildLiteralStream():Bytes {
		var buf = new BytesBuffer();
		buf.addByte(BbcWriter.OP_CONST_UNIT);
		buf.addByte(BbcWriter.OP_CONST_BOOL);
		buf.addByte(0);
		buf.addByte(BbcWriter.OP_CONST_BOOL);
		buf.addByte(1);
		buf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(buf, 0);
		buf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(buf, 42);
		buf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(buf, -1);
		buf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(buf, 0x7FFFFFFF);
		buf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(buf, 0x80000000);
		buf.addByte(BbcWriter.OP_CONST_I64);
		writeU32LE(buf, 0xDEADBEEF);
		writeU32LE(buf, 0xCAFEBABE);
		buf.addByte(BbcWriter.OP_CONST_I64);
		writeU32LE(buf, 0xFFFFFFFF);
		writeU32LE(buf, 0x80000000);
		buf.addByte(BbcWriter.OP_CONST_F32);
		writeF32LE(buf, 1.5);
		buf.addByte(BbcWriter.OP_CONST_F32);
		writeU32LE(buf, 0x80000000);
		buf.addByte(BbcWriter.OP_CONST_F32);
		writeF32LE(buf, -3.25);
		buf.addByte(BbcWriter.OP_CONST_F64);
		writeF64LE(buf, 3.141592653589793);
		buf.addByte(BbcWriter.OP_CONST_F64);
		writeU32LE(buf, 0);
		writeU32LE(buf, 0x80000000);
		buf.addByte(BbcWriter.OP_CONST_F64);
		writeF64LE(buf, -12345.6789);
		return buf.getBytes();
	}

	static function makeValidMemConfig():ValidatedVmMemoryConfig {
		var cfg = VmMemory.defaultConfig();
		return switch (VmMemory.validateConfig(cfg)) {
			case Ok(v): v;
			case Err(e):
				Console.log("FAIL: validateConfig failed: " + e.message);
				{
					config: cfg,
					pageShift: 16,
					pageMask: 65535,
					effectiveMaxPages: 1024,
					effectiveMaxBytes: 67108864.0,
					isExtended64: false,
					maxCompactPageId: 65535
				};
		};
	}

	static function makeMeter(fuel:Int):VmSandboxMeter {
		var cfg = VmSandboxMeter.defaultConfig(fuel);
		return switch (VmSandboxMeter.create(cfg)) {
			case Ok(m): m;
			case Err(_): new VmSandboxMeter(cfg);
		};
	}

	static function assertLowerErr(res:Result<FlatFunction, VmLowerError>, expected:VmLowerErrorCode, label:String):Void {
		switch (res) {
			case Ok(_):
				check(false, label + " (expected Err " + VmLower.errorCodeName(expected) + ", got Ok)");
			case Err(e):
				check(e.code == expected, label + " (got " + VmLower.errorCodeName(e.code) + ", expected " + VmLower.errorCodeName(expected) + ")");
		}
	}

	static function assertExecErr(res:Result<VmExecStats, VmExecError>, expected:VmExecErrorCode, label:String):Void {
		switch (res) {
			case Ok(_):
				check(false, label + " (expected Err " + VmExec.errorCodeName(expected) + ", got Ok)");
			case Err(e):
				check(e.code == expected, label + " (got " + VmExec.errorCodeName(e.code) + ", expected " + VmExec.errorCodeName(expected) + ")");
		}
	}

	static function testRoundTripBbcAndLiterals():Void {
		var code = buildLiteralStream();
		var bbcBytes = buildMinimalBbc("lit_mod", "literals", code);
		var decoded = BbcReader.decode(bbcBytes);
		var mod:Null<BbcDecodedModule> = switch (decoded) {
			case Ok(m): m;
			case Err(e):
				check(false, "BbcReader.decode failed: " + e.code + " " + e.message);
				null;
		};
		if (mod == null) return;
		checkEqInt(mod.functions.length, 1, "decoded function count");

		var flatModRes = VmLower.lowerModule(mod, VmLower.DEFAULT_MAX_COMPILED_BYTES);
		var flatMod = switch (flatModRes) {
			case Ok(fm): fm;
			case Err(e):
				check(false, "VmLower.lowerModule failed: " + VmLower.errorCodeName(e.code) + " " + e.message);
				null;
		};
		if (flatMod == null) return;

		checkEqInt(flatMod.functions.length, 1, "flat module function count");
		checkEqInt(flatMod.totalCompiledBytes, 16 * VmLower.BYTES_PER_INSN, "flat module compiled bytes");

		var fn = flatMod.functions[0];
		checkEqInt(fn.ops.length, 16, "lowered op count");
		checkEqInt(VmLower.resolveJumpTarget(fn, 0), 0, "pcMap offset 0");
		checkEqInt(VmLower.resolveJumpTarget(fn, 1), 1, "pcMap offset 1");
		checkEqInt(VmLower.resolveJumpTarget(fn, 3), 2, "pcMap offset 3");
		checkEqInt(VmLower.resolveJumpTarget(fn, 5), 3, "pcMap offset 5");
		checkEqInt(VmLower.resolveJumpTarget(fn, 30), 8, "pcMap offset 30");
		checkEqInt(VmLower.resolveJumpTarget(fn, 48), 10, "pcMap offset 48");
		checkEqInt(VmLower.resolveJumpTarget(fn, 63), 13, "pcMap offset 63");
		checkEqInt(VmLower.resolveJumpTarget(fn, 81), 15, "pcMap offset 81");
		checkEqInt(VmLower.resolveJumpTarget(fn, 2), -1, "pcMap non-boundary offset 2");
		checkEqInt(VmLower.resolveJumpTarget(fn, 999), -1, "pcMap out-of-range offset");

		var secondRes = VmLower.lowerModule(mod, VmLower.DEFAULT_MAX_COMPILED_BYTES);
		switch (secondRes) {
			case Err(e):
				check(false, "second lowerModule failed: " + e.message);
			case Ok(fm2):
				var fn2 = fm2.functions[0];
				checkEqInt(fn2.ops.length, fn.ops.length, "determinism op count");
				checkEqInt(fm2.totalCompiledBytes, flatMod.totalCompiledBytes, "determinism compiled bytes");
				var i = 0;
				while (i < fn.ops.length) {
					checkEqInt(fn2.ops[i], fn.ops[i], "determinism op[" + Std.string(i) + "]");
					checkEqInt(fn2.arg0[i], fn.arg0[i], "determinism arg0[" + Std.string(i) + "]");
					checkEqInt(fn2.arg1[i], fn.arg1[i], "determinism arg1[" + Std.string(i) + "]");
					checkEqInt(fn2.pcMap[i], fn.pcMap[i], "determinism pcMap[" + Std.string(i) + "]");
					i = i + 1;
				}
		}

		var memCfg = makeValidMemConfig();
		var meter = makeMeter(100);
		var execRes = VmExec.execModule(flatMod, 0, memCfg, meter);
		switch (execRes) {
			case Err(e):
				check(false, "VmExec.execModule failed: " + VmExec.errorCodeName(e.code) + " " + e.message);
			case Ok(res):
				var s = res.slots;
				checkEqInt(res.stats.executedOps, 16, "executed ops");
				checkEqInt(res.stats.finalPc, 16, "final pc");
				checkEqInt(res.stats.stackTop, 16, "stack top");
				checkEqInt(res.stats.remainingFuel, 84, "remaining fuel");
				checkEqInt(meter.consumedFuel(), 16, "consumed fuel");

				switch (s.getTag(0)) { case Ok(t): checkEqInt(t, VmMemory.TAG_UNIT, "slot 0 unit tag"); case Err(_): check(false, "slot 0 getTag"); }
				switch (s.getBool(1)) { case Ok(b): check(b == false, "slot 1 bool false"); case Err(_): check(false, "slot 1 getBool"); }
				switch (s.getBool(2)) { case Ok(b): check(b == true, "slot 2 bool true"); case Err(_): check(false, "slot 2 getBool"); }
				switch (s.getI32(3)) { case Ok(v): checkEqInt(v, 0, "slot 3 i32 0"); case Err(_): check(false, "slot 3 getI32"); }
				switch (s.getI32(4)) { case Ok(v): checkEqInt(v, 42, "slot 4 i32 42"); case Err(_): check(false, "slot 4 getI32"); }
				switch (s.getI32(5)) { case Ok(v): checkEqInt(v, -1, "slot 5 i32 -1"); case Err(_): check(false, "slot 5 getI32"); }
				switch (s.getI32(6)) { case Ok(v): checkEqInt(v, 0x7FFFFFFF, "slot 6 i32 max"); case Err(_): check(false, "slot 6 getI32"); }
				switch (s.getI32(7)) { case Ok(v): checkEqInt(v, 0x80000000, "slot 7 i32 min"); case Err(_): check(false, "slot 7 getI32"); }
				switch (s.getI64(8)) {
					case Ok(p):
						checkEqInt(p.lo, 0xDEADBEEF | 0, "slot 8 i64 lo");
						checkEqInt(p.hi, 0xCAFEBABE | 0, "slot 8 i64 hi");
					case Err(_): check(false, "slot 8 getI64");
				}
				switch (s.getI64(9)) {
					case Ok(p):
						checkEqInt(p.lo, 0xFFFFFFFF | 0, "slot 9 i64 min lo");
						checkEqInt(p.hi, 0x80000000 | 0, "slot 9 i64 min hi");
					case Err(_): check(false, "slot 9 getI64");
				}
				switch (s.getF32(10)) {
					case Ok(f):
						check(f == 1.5, "slot 10 f32 1.5");
						checkEqInt(FPHelper.floatToI32(f), FPHelper.floatToI32(1.5), "slot 10 f32 bits");
					case Err(_): check(false, "slot 10 getF32");
				}
				switch (s.getF32(11)) {
					case Ok(f):
						checkEqInt(FPHelper.floatToI32(f), 0x80000000 | 0, "slot 11 f32 -0.0 sign bit");
					case Err(_): check(false, "slot 11 getF32");
				}
				switch (s.getF32(12)) {
					case Ok(f):
						check(f == -3.25, "slot 12 f32 -3.25");
					case Err(_): check(false, "slot 12 getF32");
				}
				switch (s.getF64(13)) {
					case Ok(d):
						check(d == 3.141592653589793, "slot 13 f64 pi");
						var gotBits = FPHelper.doubleToI64(d);
						var expBits = FPHelper.doubleToI64(3.141592653589793);
						checkEqInt(gotBits.low, expBits.low, "slot 13 f64 pi lo");
						checkEqInt(gotBits.high, expBits.high, "slot 13 f64 pi hi");
					case Err(_): check(false, "slot 13 getF64");
				}
				switch (s.getF64(14)) {
					case Ok(d):
						var gotNegZero = FPHelper.doubleToI64(d);
						checkEqInt(gotNegZero.low, 0, "slot 14 f64 -0.0 lo");
						checkEqInt(gotNegZero.high, 0x80000000 | 0, "slot 14 f64 -0.0 hi");
					case Err(_): check(false, "slot 14 getF64");
				}
				switch (s.getF64(15)) {
					case Ok(d):
						check(d == -12345.6789, "slot 15 f64 -12345.6789");
					case Err(_): check(false, "slot 15 getF64");
				}
		}

		var missingRes = VmExec.execModule(flatMod, 99, memCfg, makeMeter(10));
		switch (missingRes) {
			case Ok(_): check(false, "missing fnIdx should fail");
			case Err(e): check(e.code == VM_EXEC_FN_NOT_FOUND, "missing fnIdx code");
		}
	}

	static function testLowerNegativeAndBounds():Void {
		var maxBytes = VmLower.DEFAULT_MAX_COMPILED_BYTES;
		var unitBytes = Bytes.alloc(1);
		unitBytes.set(0, BbcWriter.OP_CONST_UNIT);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, unitBytes, 0), LOWER_INVALID_LIMIT, "maxCompiledBytes=0");
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, unitBytes, -16), LOWER_INVALID_LIMIT, "maxCompiledBytes=-16");

		var twoUnits = Bytes.alloc(2);
		twoUnits.set(0, BbcWriter.OP_CONST_UNIT);
		twoUnits.set(1, BbcWriter.OP_CONST_UNIT);
		var exactLimit = 2 * VmLower.BYTES_PER_INSN;
		switch (VmLower.lowerCode("f", 0, 0, 0, 0, twoUnits, exactLimit)) {
			case Ok(fn): checkEqInt(fn.compiledBytes, exactLimit, "exact maxCompiledBytes pass");
			case Err(e): check(false, "exact maxCompiledBytes should pass: " + e.message);
		}
		assertLowerErr(
			VmLower.lowerCode("f", 0, 0, 0, 0, twoUnits, exactLimit - 1),
			LOWER_COMPILED_BYTES_EXCEEDED,
			"maxCompiledBytes exceeded by 1"
		);

		var mod:BbcDecodedModule = {
			formatVersion: 1,
			flags: 0,
			sectionCount: 3,
			sections: [],
			moduleNameIdx: 0,
			moduleName: "cap_mod",
			metaDecls: [],
			compilerSemanticsHash: "",
			typeVmConfigDigest: "",
			typeFns: [],
			strippedTypeFnCount: 0,
			executeTypeFns: false,
			exportedDataDigests: [],
			poolStrings: ["cap_mod"],
			poolSigs: [],
			bodyConsts: [],
			functions: [
				{ name: "f0", fnIdx: 0, paramCount: 0, localCount: 0, inoutMask: 0, code: twoUnits },
				{ name: "f1", fnIdx: 1, paramCount: 0, localCount: 0, inoutMask: 0, code: twoUnits }
			],
			hasSmap: false,
			smapFile: null,
			smapEntryCount: 0,
			dataTableCount: 0,
			signatureHash: "",
			bodyHash: "",
			contentHash: ""
		};
		switch (VmLower.lowerModule(mod, 3 * VmLower.BYTES_PER_INSN)) {
			case Ok(_): check(false, "cumulative module cap should reject");
			case Err(e): check(e.code == LOWER_COMPILED_BYTES_EXCEEDED, "cumulative module cap code");
		}

		var bad0 = Bytes.alloc(1);
		bad0.set(0, 0x00);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, bad0, maxBytes), LOWER_INVALID_OPCODE, "opcode 0x00");
		var bad2f = Bytes.alloc(1);
		bad2f.set(0, 0x2F);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, bad2f, maxBytes), LOWER_INVALID_OPCODE, "opcode 0x2F");

		var truncDynBox = Bytes.alloc(3);
		truncDynBox.set(0, BbcWriter.OP_DYN_BOX);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, truncDynBox, maxBytes), LOWER_TRUNCATED_OPCODE, "truncated opcode 0x2A dyn_box");

		var bool2 = Bytes.alloc(2);
		bool2.set(0, BbcWriter.OP_CONST_BOOL);
		bool2.set(1, 2);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, bool2, maxBytes), LOWER_INVALID_BOOL, "const_bool=2");
		var bool255 = Bytes.alloc(2);
		bool255.set(0, BbcWriter.OP_CONST_BOOL);
		bool255.set(1, 255);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, bool255, maxBytes), LOWER_INVALID_BOOL, "const_bool=255");

		var truncBool = Bytes.alloc(1);
		truncBool.set(0, BbcWriter.OP_CONST_BOOL);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, truncBool, maxBytes), LOWER_TRUNCATED_OPCODE, "truncated const_bool");
		var truncI32 = Bytes.alloc(4);
		truncI32.set(0, BbcWriter.OP_CONST_I32);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, truncI32, maxBytes), LOWER_TRUNCATED_OPCODE, "truncated const_i32");
		var truncF32 = Bytes.alloc(3);
		truncF32.set(0, BbcWriter.OP_CONST_F32);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, truncF32, maxBytes), LOWER_TRUNCATED_OPCODE, "truncated const_f32");
		var truncI64 = Bytes.alloc(8);
		truncI64.set(0, BbcWriter.OP_CONST_I64);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, truncI64, maxBytes), LOWER_TRUNCATED_OPCODE, "truncated const_i64");
		var truncF64 = Bytes.alloc(5);
		truncF64.set(0, BbcWriter.OP_CONST_F64);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, truncF64, maxBytes), LOWER_TRUNCATED_OPCODE, "truncated const_f64");
	}

	static function testExecNegativeAndFuel():Void {
		var forgedBool:FlatFunction = {
			name: "forged_bool",
			fnIdx: 0,
			paramCount: 0,
			localCount: 0,
			inoutMask: 0,
			ops: [BbcWriter.OP_CONST_BOOL],
			arg0: [2],
			arg1: [0],
			fuelCost: [1],
			pcMap: [0],
			bodyConsts: [],
			decPool: [],
			recordLayouts: [],
			poolStrings: [],
			compiledBytes: VmLower.BYTES_PER_INSN
		};
		assertExecErr(
			VmExec.execFunction(forgedBool, new VmL1Slots(8, 65536), makeMeter(10)),
			VM_EXEC_INVALID_BOOL,
			"forged const_bool=2 trapped"
		);

		var forgedOp:FlatFunction = {
			name: "forged_op",
			fnIdx: 0,
			paramCount: 0,
			localCount: 0,
			inoutMask: 0,
			ops: [0x2F],
			arg0: [0],
			arg1: [0],
			fuelCost: [1],
			pcMap: [0],
			bodyConsts: [],
			decPool: [],
			recordLayouts: [],
			poolStrings: [],
			compiledBytes: VmLower.BYTES_PER_INSN
		};
		assertExecErr(
			VmExec.execFunction(forgedOp, new VmL1Slots(8, 65536), makeMeter(10)),
			VM_EXEC_INVALID_OPCODE,
			"forged opcode 0x2F trapped"
		);

		var threeI32:FlatFunction = {
			name: "three_i32",
			fnIdx: 0,
			paramCount: 0,
			localCount: 0,
			inoutMask: 0,
			ops: [BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32],
			arg0: [11, 22, 33],
			arg1: [0, 0, 0],
			fuelCost: [1, 1, 1],
			pcMap: [0, 5, 10],
			bodyConsts: [],
			decPool: [],
			recordLayouts: [],
			poolStrings: [],
			compiledBytes: 3 * VmLower.BYTES_PER_INSN
		};
		var slots = new VmL1Slots(8, 65536);
		var meter = makeMeter(2);
		assertExecErr(VmExec.execFunction(threeI32, slots, meter), VM_EXEC_FUEL_EXHAUSTED, "fuel exhausted on 3rd op");
		checkEqInt(slots.top, 2, "prior slots intact on fuel trap");
		switch (slots.getI32(0)) { case Ok(v): checkEqInt(v, 11, "slot 0 intact"); case Err(_): check(false, "slot 0 intact"); }
		switch (slots.getI32(1)) { case Ok(v): checkEqInt(v, 22, "slot 1 intact"); case Err(_): check(false, "slot 1 intact"); }

		var smallSlots = new VmL1Slots(2, 65536);
		assertExecErr(VmExec.execFunction(threeI32, smallSlots, makeMeter(10)), VM_EXEC_STACK_OVERFLOW, "stack overflow on 3rd push");
		checkEqInt(smallSlots.top, 2, "stack top capped at maxStackDepth");
	}

	static function makeHeap():VmSlabHeap {
		var cfg = makeValidMemConfig();
		var mem = new VmPagedMemory(cfg);
		return new VmSlabHeap(mem);
	}

	static function runLowerAndExec(
		code:Bytes,
		consts:Null<Array<BbcBodyConst>>,
		heap:Null<VmSlabHeap>,
		fuel:Int = 100
	):Result<{ slots:VmL1Slots, stats:VmExecStats }, VmExecError> {
		var lRes = VmLower.lowerCode("test", 0, 0, 0, 0, code, VmLower.DEFAULT_MAX_COMPILED_BYTES, consts);
		var fn = switch (lRes) {
			case Ok(f): f;
			case Err(e):
				check(false, "unexpected lower error: " + VmLower.errorCodeName(e.code) + " " + e.message);
				return Err({ code: VM_EXEC_INVALID_OPCODE, message: e.message, fnIdx: 0, pc: 0, opcode: e.opcode });
		};
		var slots = new VmL1Slots(16, 65536);
		var meter = makeMeter(fuel);
		return switch (VmExec.execFunction(fn, slots, meter, heap)) {
			case Ok(st): Ok({ slots: slots, stats: st });
			case Err(e): Err(e);
		};
	}

	static function emitI32(buf:BytesBuffer, v:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(buf, v);
	}

	static function emitI64(buf:BytesBuffer, lo:Int, hi:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_I64);
		writeU32LE(buf, lo);
		writeU32LE(buf, hi);
	}

	static function emitF32(buf:BytesBuffer, v:Float):Void {
		buf.addByte(BbcWriter.OP_CONST_F32);
		writeF32LE(buf, v);
	}

	static function emitF64(buf:BytesBuffer, v:Float):Void {
		buf.addByte(BbcWriter.OP_CONST_F64);
		writeF64LE(buf, v);
	}

	static function emitBool(buf:BytesBuffer, v:Bool):Void {
		buf.addByte(BbcWriter.OP_CONST_BOOL);
		buf.addByte(v ? 1 : 0);
	}

	static function checkTopI32(res:Result<{ slots:VmL1Slots, stats:VmExecStats }, VmExecError>, expected:Int, label:String):Void {
		switch (res) {
			case Err(e): check(false, label + " err: " + VmExec.errorCodeName(e.code) + " " + e.message);
			case Ok(o):
				checkEqInt(o.slots.top, 1, label + " top=1");
				switch (o.slots.getI32(0)) {
					case Ok(v): checkEqInt(v, expected, label);
					case Err(me): check(false, label + " tag: " + me.message);
				}
		}
	}

	static function checkTopBool(res:Result<{ slots:VmL1Slots, stats:VmExecStats }, VmExecError>, expected:Bool, label:String):Void {
		switch (res) {
			case Err(e): check(false, label + " err: " + VmExec.errorCodeName(e.code) + " " + e.message);
			case Ok(o):
				checkEqInt(o.slots.top, 1, label + " top=1");
				switch (o.slots.getBool(0)) {
					case Ok(v): check(v == expected, label);
					case Err(me): check(false, label + " tag: " + me.message);
				}
		}
	}

	static function checkTopI64(res:Result<{ slots:VmL1Slots, stats:VmExecStats }, VmExecError>, expLo:Int, expHi:Int, label:String):Void {
		switch (res) {
			case Err(e): check(false, label + " err: " + VmExec.errorCodeName(e.code) + " " + e.message);
			case Ok(o):
				checkEqInt(o.slots.top, 1, label + " top=1");
				switch (o.slots.getI64(0)) {
					case Ok(p):
						checkEqInt(p.lo, expLo, label + " lo");
						checkEqInt(p.hi, expHi, label + " hi");
					case Err(me): check(false, label + " tag: " + me.message);
				}
		}
	}

	static function checkTopF32Bits(res:Result<{ slots:VmL1Slots, stats:VmExecStats }, VmExecError>, expBits:Int, label:String):Void {
		switch (res) {
			case Err(e): check(false, label + " err: " + VmExec.errorCodeName(e.code) + " " + e.message);
			case Ok(o):
				checkEqInt(o.slots.top, 1, label + " top=1");
				switch (o.slots.getF32(0)) {
					case Ok(v): checkEqInt(FPHelper.floatToI32(v), expBits, label);
					case Err(me): check(false, label + " tag: " + me.message);
				}
		}
	}

	static function checkTopF64(res:Result<{ slots:VmL1Slots, stats:VmExecStats }, VmExecError>, expected:Float, label:String):Void {
		switch (res) {
			case Err(e): check(false, label + " err: " + VmExec.errorCodeName(e.code) + " " + e.message);
			case Ok(o):
				checkEqInt(o.slots.top, 1, label + " top=1");
				switch (o.slots.getF64(0)) {
					case Ok(v):
						var a = FPHelper.doubleToI64(v);
						var b = FPHelper.doubleToI64(expected);
						checkEqInt(a.low, b.low, label + " f64 lo");
						checkEqInt(a.high, b.high, label + " f64 hi");
					case Err(me): check(false, label + " tag: " + me.message);
				}
		}
	}

	static function checkResErr(
		res:Result<{ slots:VmL1Slots, stats:VmExecStats }, VmExecError>,
		expected:VmExecErrorCode,
		label:String
	):Void {
		switch (res) {
			case Ok(_): check(false, label + " expected error " + VmExec.errorCodeName(expected));
			case Err(e): check(e.code == expected, label + " (got " + VmExec.errorCodeName(e.code) + ")");
		}
	}

	static function testConstPoolAndDecimal128():Void {
		var strBytes = Bytes.ofString("hello beep");
		var rawBytes = Bytes.alloc(4);
		rawBytes.set(0, 0xDE);
		rawBytes.set(1, 0xAD);
		rawBytes.set(2, 0xBE);
		rawBytes.set(3, 0xEF);
		var decStrBytes = Bytes.ofString("123.456789");

		var consts:Array<BbcBodyConst> = [
			{ kind: BbcWriter.CONST_STRING, data: strBytes },
			{ kind: BbcWriter.CONST_BYTES, data: rawBytes },
			{ kind: BbcWriter.CONST_DECIMAL128, data: decStrBytes }
		];

		var buf = new BytesBuffer();
		buf.addByte(BbcWriter.OP_CONST_DECIMAL128);
		buf.addByte(BbcWriter.DEC128_TAG_BID128);
		var bi = 0;
		while (bi < 16) {
			buf.addByte((bi + 0x10) & 0xFF);
			bi = bi + 1;
		}
		buf.addByte(BbcWriter.OP_CONST_DECIMAL128);
		buf.addByte(BbcWriter.DEC128_TAG_POOL_STR);
		writeU32LE(buf, 2);
		buf.addByte(BbcWriter.OP_CONST_STRING);
		writeU32LE(buf, 0);
		buf.addByte(BbcWriter.OP_CONST_BYTES);
		writeU32LE(buf, 1);

		var heap = makeHeap();
		var res = runLowerAndExec(buf.getBytes(), consts, heap);
		switch (res) {
			case Err(e): check(false, "const pool exec failed: " + VmExec.errorCodeName(e.code) + " " + e.message);
			case Ok(o):
				checkEqInt(o.slots.top, 4, "const pool pushed 4 HeapRefs");
				checkEqInt(heap.liveObjects, 4, "heap liveObjects=4");

				var r0 = switch (o.slots.getHeapRef(0)) { case Ok(r): r; case Err(_): 0; };
				switch (VmExec.readLengthPrefixed(heap, r0)) {
					case Ok(b):
						checkEqInt(b.length, 16, "bid128 length=16");
						checkEqInt(b.get(0), 0x10, "bid128 byte 0");
						checkEqInt(b.get(15), 0x1F, "bid128 byte 15");
					case Err(_): check(false, "read bid128");
				}
				var r1 = switch (o.slots.getHeapRef(1)) { case Ok(r): r; case Err(_): 0; };
				switch (VmExec.readLengthPrefixed(heap, r1)) {
					case Ok(b):
						checkEqInt(b.length, decStrBytes.length, "dec128 pool string length");
						var dm = true;
						var di = 0;
						while (di < decStrBytes.length && di < b.length) {
							if (b.get(di) != decStrBytes.get(di)) dm = false;
							di = di + 1;
						}
						check(dm, "dec128 pool string exact");
					case Err(_): check(false, "read dec128 pool string");
				}
				var r2 = switch (o.slots.getHeapRef(2)) { case Ok(r): r; case Err(_): 0; };
				switch (heap.getObjTag(r2)) {
					case Ok(t): checkEqInt(t, VmSlabHeap.OBJ_STRING, "const_string OBJ_STRING tag");
					case Err(_): check(false, "const_string objTag");
				}
				switch (VmExec.readLengthPrefixed(heap, r2)) {
					case Ok(b):
						checkEqInt(b.length, strBytes.length, "const_string length");
						var sm = true;
						var si = 0;
						while (si < strBytes.length && si < b.length) {
							if (b.get(si) != strBytes.get(si)) sm = false;
							si = si + 1;
						}
						check(sm, "const_string UTF-8 exact");
					case Err(_): check(false, "read const_string");
				}
				var r3 = switch (o.slots.getHeapRef(3)) { case Ok(r): r; case Err(_): 0; };
				switch (VmExec.readLengthPrefixed(heap, r3)) {
					case Ok(b):
						checkEqInt(b.length, 4, "const_bytes length=4");
						checkEqInt(b.get(0), 0xDE, "const_bytes[0]");
						checkEqInt(b.get(3), 0xEF, "const_bytes[3]");
					case Err(_): check(false, "read const_bytes");
				}
				heap.decRef(r0);
				heap.decRef(r1);
				heap.decRef(r2);
				heap.decRef(r3);
				checkEqInt(heap.liveObjects, 0, "all const pool objects freed cleanly");
		}

		var strOnly = new BytesBuffer();
		strOnly.addByte(BbcWriter.OP_CONST_STRING);
		writeU32LE(strOnly, 0);
		checkResErr(runLowerAndExec(strOnly.getBytes(), consts, null), VM_EXEC_HEAP_REQUIRED, "const_string without heap trapped");

		var badDecTag = new BytesBuffer();
		badDecTag.addByte(BbcWriter.OP_CONST_DECIMAL128);
		badDecTag.addByte(0x03);
		assertLowerErr(VmLower.lowerCode("bad_dec", 0, 0, 0, 0, badDecTag.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES), LOWER_INVALID_DECIMAL_TAG, "decimal128 tag 3 rejected");

		var badStrIdx = new BytesBuffer();
		badStrIdx.addByte(BbcWriter.OP_CONST_STRING);
		writeU32LE(badStrIdx, 9);
		assertLowerErr(VmLower.lowerCode("oob_str", 0, 0, 0, 0, badStrIdx.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts), LOWER_BODY_CONST_OOB, "const_string OOB rejected");

		var badStrKind = new BytesBuffer();
		badStrKind.addByte(BbcWriter.OP_CONST_STRING);
		writeU32LE(badStrKind, 1);
		assertLowerErr(VmLower.lowerCode("kind_str", 0, 0, 0, 0, badStrKind.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts), LOWER_BODY_CONST_KIND_MISMATCH, "const_string kind mismatch rejected");

		var badDecKind = new BytesBuffer();
		badDecKind.addByte(BbcWriter.OP_CONST_DECIMAL128);
		badDecKind.addByte(BbcWriter.DEC128_TAG_POOL_STR);
		writeU32LE(badDecKind, 0);
		assertLowerErr(VmLower.lowerCode("kind_dec", 0, 0, 0, 0, badDecKind.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts), LOWER_BODY_CONST_KIND_MISMATCH, "const_decimal128 kind mismatch rejected");

		var truncBid = new BytesBuffer();
		truncBid.addByte(BbcWriter.OP_CONST_DECIMAL128);
		truncBid.addByte(BbcWriter.DEC128_TAG_BID128);
		truncBid.addByte(1);
		assertLowerErr(VmLower.lowerCode("trunc_bid", 0, 0, 0, 0, truncBid.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES), LOWER_TRUNCATED_OPCODE, "truncated BID128 rejected");
	}

	static function testUnopPositiveAndNegative():Void {
		var b = new BytesBuffer();
		emitI32(b, 42);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_NEG);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), -42, "unop neg i32");

		b = new BytesBuffer();
		emitF32(b, 0.0);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_NEG);
		checkTopF32Bits(runLowerAndExec(b.getBytes(), null, null), -2147483647 - 1, "unop neg f32 +0.0 -> -0.0");

		b = new BytesBuffer();
		emitF64(b, 3.5);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_NEG);
		checkTopF64(runLowerAndExec(b.getBytes(), null, null), -3.5, "unop neg f64");

		b = new BytesBuffer();
		emitI64(b, 5, 0);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_NEG);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), -5, -1, "unop neg i64");

		b = new BytesBuffer();
		emitBool(b, true);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_NOT);
		checkTopBool(runLowerAndExec(b.getBytes(), null, null), false, "unop not bool");

		b = new BytesBuffer();
		emitI32(b, 0);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_BIT_NOT);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), -1, "unop bit_not i32");

		b = new BytesBuffer();
		emitI32(b, VmExec.INT32_MIN);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_NEG);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "-Int32.min traps VM_EXEC_PANIC");

		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_NEG);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "-Int64.min traps VM_EXEC_PANIC");

		b = new BytesBuffer();
		emitI32(b, 1);
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(BbcWriter.UNOP_NOT);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_TYPE_ERROR, "unop not on i32 type error");

		b = new BytesBuffer();
		b.addByte(BbcWriter.OP_UNOP);
		b.addByte(3);
		assertLowerErr(VmLower.lowerCode("bad_unop", 0, 0, 0, 0, b.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES), LOWER_INVALID_UNOP_KIND, "unop kind 3 rejected");
	}

	static function testBinopPositiveAndNegative():Void {
		var b = new BytesBuffer();
		emitI32(b, 17);
		emitI32(b, 25);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_ADD);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), 42, "i32 add");

		b = new BytesBuffer();
		emitI32(b, 20);
		emitI32(b, 6);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_DIV);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), 3, "i32 div");

		b = new BytesBuffer();
		emitI32(b, 20);
		emitI32(b, 6);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_REM);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), 2, "i32 rem");

		b = new BytesBuffer();
		emitI32(b, 6);
		emitI32(b, 7);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), 42, "i32 mul");

		b = new BytesBuffer();
		emitI32(b, 10);
		emitI32(b, 20);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SPACESHIP);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), -1, "i32 spaceship");

		b = new BytesBuffer();
		emitI32(b, 1);
		emitI32(b, 4);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHL);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), 16, "i32 shl");

		b = new BytesBuffer();
		emitI64(b, -1, 0);
		emitI64(b, 1, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_ADD);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0, 1, "i64 add carry");

		b = new BytesBuffer();
		emitF32(b, -0.0);
		emitF32(b, 0.0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_EQ);
		checkTopBool(runLowerAndExec(b.getBytes(), null, null), true, "f32 -0.0 == +0.0");

		var zBits = VmExec.canonicalF64Bits(-0.0);
		checkEqInt(zBits.lo, 0, "canonical -0.0 lo=0");
		checkEqInt(zBits.hi, 0, "canonical -0.0 hi=0");
		var nanBits = VmExec.canonicalF64Bits(Math.NaN);
		checkEqInt(nanBits.lo, 0, "canonical NaN lo=0");
		checkEqInt(nanBits.hi, 0x7FF80000, "canonical NaN hi=0x7FF80000");

		b = new BytesBuffer();
		emitF32(b, 0.1);
		emitF32(b, 0.2);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_ADD);
		var expF32Bits = FPHelper.floatToI32(VmExec.toF32(0.1) + VmExec.toF32(0.2));
		checkTopF32Bits(runLowerAndExec(b.getBytes(), null, null), expF32Bits, "f32 add single narrowing");

		b = new BytesBuffer();
		emitI32(b, VmExec.INT32_MAX);
		emitI32(b, 1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_ADD);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int32.max + 1 traps VM_EXEC_PANIC");

		b = new BytesBuffer();
		emitI32(b, VmExec.INT32_MIN);
		emitI32(b, 1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SUB);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int32.min - 1 traps VM_EXEC_PANIC");

		b = new BytesBuffer();
		emitI32(b, VmExec.INT32_MAX);
		emitI32(b, 2);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int32.max * 2 traps VM_EXEC_PANIC");

		b = new BytesBuffer();
		emitI32(b, 1);
		emitI32(b, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_DIV);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_DIV_BY_ZERO, "1 / 0 traps VM_EXEC_DIV_BY_ZERO");

		b = new BytesBuffer();
		emitI32(b, 1);
		emitI32(b, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_REM);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_DIV_BY_ZERO, "1 % 0 traps VM_EXEC_DIV_BY_ZERO");

		b = new BytesBuffer();
		emitI32(b, VmExec.INT32_MIN);
		emitI32(b, -1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_DIV);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int32.min / -1 traps VM_EXEC_PANIC");

		b = new BytesBuffer();
		emitI64(b, -1, VmExec.INT32_MAX);
		emitI64(b, 1, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_ADD);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int64.max + 1 traps VM_EXEC_PANIC");

		b = new BytesBuffer();
		emitI32(b, 1);
		emitF64(b, 1.0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_ADD);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_TYPE_ERROR, "i32 + f64 type error");

		b = new BytesBuffer();
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(23);
		assertLowerErr(VmLower.lowerCode("bad_binop", 0, 0, 0, 0, b.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES), LOWER_INVALID_BINOP_KIND, "binop kind 23 rejected");
	}

	static function testCastNumericPositiveAndNegative():Void {
		var b = new BytesBuffer();
		emitI32(b, 7);
		b.addByte(BbcWriter.OP_CAST_NUMERIC);
		b.addByte(BbcWriter.CAST_TO_F64);
		checkTopF64(runLowerAndExec(b.getBytes(), null, null), 7.0, "cast i32 -> f64");

		b = new BytesBuffer();
		emitF64(b, 3.141592653589793);
		b.addByte(BbcWriter.OP_CAST_NUMERIC);
		b.addByte(BbcWriter.CAST_TO_F32);
		checkTopF32Bits(runLowerAndExec(b.getBytes(), null, null), FPHelper.floatToI32(3.141592653589793), "cast f64 -> f32");

		b = new BytesBuffer();
		emitF64(b, 42.9);
		b.addByte(BbcWriter.OP_CAST_NUMERIC);
		b.addByte(BbcWriter.CAST_TO_I32_CHECKED);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), 42, "cast f64 -> i32 checked");

		b = new BytesBuffer();
		emitI64(b, 0, 1);
		b.addByte(BbcWriter.OP_CAST_NUMERIC);
		b.addByte(BbcWriter.CAST_TO_I32_WRAPPING);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), 0, "cast i64 -> i32 wrapping");

		b = new BytesBuffer();
		emitF64(b, Math.NaN);
		b.addByte(BbcWriter.OP_CAST_NUMERIC);
		b.addByte(BbcWriter.CAST_TO_I32_CHECKED);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "NaN -> i32 checked traps");

		b = new BytesBuffer();
		emitF64(b, 2147483648.0);
		b.addByte(BbcWriter.OP_CAST_NUMERIC);
		b.addByte(BbcWriter.CAST_TO_I32_CHECKED);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "2147483648.0 -> i32 checked traps");

		b = new BytesBuffer();
		emitI64(b, 0, 1);
		b.addByte(BbcWriter.OP_CAST_NUMERIC);
		b.addByte(BbcWriter.CAST_TO_I32_CHECKED);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "i64 OOR -> i32 checked traps");

		b = new BytesBuffer();
		b.addByte(BbcWriter.OP_CAST_NUMERIC);
		b.addByte(BbcWriter.CAST_MAX + 1);
		assertLowerErr(VmLower.lowerCode("bad_cast", 0, 0, 0, 0, b.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES), LOWER_INVALID_CAST_KIND, "castKind > CAST_MAX rejected");
	}

	static function testI64ArithmeticAndShifts():Void {
		// i64 SUB overflow: Int64.min - 1 -> VM_EXEC_PANIC
		var b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, 1, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SUB);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int64.min - 1 traps VM_EXEC_PANIC");

		// i64 MUL positive
		b = new BytesBuffer();
		emitI64(b, 6, 0);
		emitI64(b, 7, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 42, 0, "i64 mul 6*7");

		// i64 MUL negative * positive
		b = new BytesBuffer();
		emitI64(b, -6, -1);
		emitI64(b, 7, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), -42, -1, "i64 mul -6*7");

		// i64 MUL negative * negative
		b = new BytesBuffer();
		emitI64(b, -6, -1);
		emitI64(b, -7, -1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 42, 0, "i64 mul -6*-7");

		// i64 MUL large 64-bit: 0x100000000 * 0x12345 = 0x12345_00000000
		b = new BytesBuffer();
		emitI64(b, 0, 1);
		emitI64(b, 0x12345, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0, 0x12345, "i64 mul 2^32 * 0x12345");

		// i64 MUL exact Int64.min boundary: -2^62 * 2 = Int64.min
		b = new BytesBuffer();
		emitI64(b, 0, 0xC0000000 | 0);
		emitI64(b, 2, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0, VmExec.INT32_MIN, "i64 mul -2^62 * 2 == Int64.min");

		// i64 MUL overflow: Int64.max * 2 -> VM_EXEC_PANIC
		b = new BytesBuffer();
		emitI64(b, -1, VmExec.INT32_MAX);
		emitI64(b, 2, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int64.max * 2 traps VM_EXEC_PANIC");

		// i64 MUL overflow: Int64.min * -1 -> VM_EXEC_PANIC
		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, -1, -1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int64.min * -1 traps VM_EXEC_PANIC");

		// i64 DIV positive
		b = new BytesBuffer();
		emitI64(b, 43, 0);
		emitI64(b, 6, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_DIV);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 7, 0, "i64 div 43/6");

		// i64 DIV negative dividend (trunc toward zero)
		b = new BytesBuffer();
		emitI64(b, -43, -1);
		emitI64(b, 6, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_DIV);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), -7, -1, "i64 div -43/6");

		// i64 REM negative dividend (sign matches dividend)
		b = new BytesBuffer();
		emitI64(b, -43, -1);
		emitI64(b, 6, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_REM);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), -1, -1, "i64 rem -43%6");

		// i64 REM negative divisor (sign matches dividend)
		b = new BytesBuffer();
		emitI64(b, 43, 0);
		emitI64(b, -6, -1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_REM);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 1, 0, "i64 rem 43%-6");

		// i64 DIV large 64-bit: 0x0000000A_00000005 / 0x00000002_00000001 = 5
		b = new BytesBuffer();
		emitI64(b, 5, 10);
		emitI64(b, 1, 2);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_DIV);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 5, 0, "i64 div large");

		// i64 DIV/REM by zero
		b = new BytesBuffer();
		emitI64(b, 42, 0);
		emitI64(b, 0, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_DIV);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_DIV_BY_ZERO, "i64 div by zero");

		b = new BytesBuffer();
		emitI64(b, 42, 0);
		emitI64(b, 0, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_REM);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_DIV_BY_ZERO, "i64 rem by zero");

		// i64 Int64.min / -1 and Int64.min % -1
		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, -1, -1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_DIV);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int64.min / -1 traps VM_EXEC_PANIC");

		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, -1, -1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_REM);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int64.min % -1 traps VM_EXEC_PANIC");

		// i64 SHL: 0, 31, 32, 63, 64 (& 63 == 0)
		b = new BytesBuffer();
		emitI64(b, 0x12345678, 0x9ABCDEF0 | 0);
		emitI64(b, 0, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0x12345678, 0x9ABCDEF0 | 0, "i64 shl 0");

		b = new BytesBuffer();
		emitI64(b, 1, 0);
		emitI64(b, 31, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), VmExec.INT32_MIN, 0, "i64 shl 31");

		b = new BytesBuffer();
		emitI64(b, 0x12345678, 0);
		emitI64(b, 32, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0, 0x12345678, "i64 shl 32");

		b = new BytesBuffer();
		emitI64(b, 1, 0);
		emitI64(b, 63, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0, VmExec.INT32_MIN, "i64 shl 63");

		b = new BytesBuffer();
		emitI64(b, 0x12345678, 0x01020304);
		emitI64(b, 64, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHL);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0x12345678, 0x01020304, "i64 shl 64 masks to 0");

		// i64 SHR (arithmetic sign-extending): 31, 32, 63
		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, 31, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHR);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0, -1, "i64 shr 31 sign-extend");

		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, 32, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHR);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), VmExec.INT32_MIN, -1, "i64 shr 32 sign-extend");

		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, 63, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SHR);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), -1, -1, "i64 shr 63 sign-extend");

		// i64 USHR (logical zero-filling): 31, 32, 63
		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, 31, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_USHR);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 0, 1, "i64 ushr 31 zero-fill");

		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, 32, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_USHR);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), VmExec.INT32_MIN, 0, "i64 ushr 32 zero-fill");

		b = new BytesBuffer();
		emitI64(b, 0, VmExec.INT32_MIN);
		emitI64(b, 63, 0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_USHR);
		checkTopI64(runLowerAndExec(b.getBytes(), null, null), 1, 0, "i64 ushr 63 zero-fill");
	}

	static function testI32LargeMulAndRemOverflow():Void {
		var b = new BytesBuffer();
		emitI32(b, 0x7FFFFFFF);
		emitI32(b, 0x7FFFFFFF);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "0x7FFFFFFF * 0x7FFFFFFF traps");

		b = new BytesBuffer();
		emitI32(b, 65536);
		emitI32(b, 32768);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "65536 * 32768 traps");

		b = new BytesBuffer();
		emitI32(b, -65536);
		emitI32(b, 32768);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), VmExec.INT32_MIN, "-65536 * 32768 == Int32.min");

		b = new BytesBuffer();
		emitI32(b, VmExec.INT32_MIN);
		emitI32(b, -1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_MUL);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int32.min * -1 traps");

		b = new BytesBuffer();
		emitI32(b, VmExec.INT32_MIN);
		emitI32(b, -1);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_REM);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "Int32.min % -1 traps");
	}

	static function testFloatNaNComparisonsAndSpaceship():Void {
		// f64 -0.0 == +0.0
		var b = new BytesBuffer();
		emitF64(b, -0.0);
		emitF64(b, 0.0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_EQ);
		checkTopBool(runLowerAndExec(b.getBytes(), null, null), true, "f64 -0.0 == +0.0");

		// f64 NaN comparisons
		var ops = [
			BbcWriter.BINOP_EQ,
			BbcWriter.BINOP_NE,
			BbcWriter.BINOP_LT,
			BbcWriter.BINOP_LE,
			BbcWriter.BINOP_GT,
			BbcWriter.BINOP_GE
		];
		var expected = [false, true, false, false, false, false];
		var names = ["EQ", "NE", "LT", "LE", "GT", "GE"];
		var i = 0;
		while (i < ops.length) {
			b = new BytesBuffer();
			emitF64(b, Math.NaN);
			emitF64(b, 1.0);
			b.addByte(BbcWriter.OP_BINOP);
			b.addByte(ops[i]);
			checkTopBool(runLowerAndExec(b.getBytes(), null, null), expected[i], "f64 NaN " + names[i] + " 1.0");

			b = new BytesBuffer();
			emitF32(b, Math.NaN);
			emitF32(b, 1.0);
			b.addByte(BbcWriter.OP_BINOP);
			b.addByte(ops[i]);
			checkTopBool(runLowerAndExec(b.getBytes(), null, null), expected[i], "f32 NaN " + names[i] + " 1.0");
			i = i + 1;
		}

		// f64 & f32 NaN <=> traps VM_EXEC_PANIC (never returns 0)
		b = new BytesBuffer();
		emitF64(b, Math.NaN);
		emitF64(b, 1.0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SPACESHIP);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "f64 NaN <=> 1.0 traps");

		b = new BytesBuffer();
		emitF64(b, 1.0);
		emitF64(b, Math.NaN);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SPACESHIP);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "f64 1.0 <=> NaN traps");

		b = new BytesBuffer();
		emitF32(b, Math.NaN);
		emitF32(b, Math.NaN);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SPACESHIP);
		checkResErr(runLowerAndExec(b.getBytes(), null, null), VM_EXEC_PANIC, "f32 NaN <=> NaN traps");

		// Valid f64 spaceship
		b = new BytesBuffer();
		emitF64(b, -0.0);
		emitF64(b, 0.0);
		b.addByte(BbcWriter.OP_BINOP);
		b.addByte(BbcWriter.BINOP_SPACESHIP);
		checkTopI32(runLowerAndExec(b.getBytes(), null, null), 0, "f64 -0.0 <=> +0.0 == 0");
	}

	static function testHeapRefOverflowCleanupAndNullConsts():Void {
		// Lowering with bodyConsts = null must reject pool consts unconditionally
		var sBuf = new BytesBuffer();
		sBuf.addByte(BbcWriter.OP_CONST_STRING);
		writeU32LE(sBuf, 0);
		assertLowerErr(
			VmLower.lowerCode("null_str", 0, 0, 0, 0, sBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null),
			LOWER_BODY_CONST_OOB,
			"const_string rejected when bodyConsts=null"
		);

		var byBuf = new BytesBuffer();
		byBuf.addByte(BbcWriter.OP_CONST_BYTES);
		writeU32LE(byBuf, 0);
		assertLowerErr(
			VmLower.lowerCode("null_bytes", 0, 0, 0, 0, byBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null),
			LOWER_BODY_CONST_OOB,
			"const_bytes rejected when bodyConsts=null"
		);

		var dBuf = new BytesBuffer();
		dBuf.addByte(BbcWriter.OP_CONST_DECIMAL128);
		dBuf.addByte(BbcWriter.DEC128_TAG_POOL_STR);
		writeU32LE(dBuf, 0);
		assertLowerErr(
			VmLower.lowerCode("null_dec", 0, 0, 0, 0, dBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null),
			LOWER_BODY_CONST_OOB,
			"const_decimal128(pool) rejected when bodyConsts=null"
		);

		// pushHeapRef stack overflow must free L2 object so heap.liveObjects == 0
		var consts:Array<BbcBodyConst> = [
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("leak_check") },
			{ kind: BbcWriter.CONST_BYTES, data: Bytes.ofString("bytes_check") },
			{ kind: BbcWriter.CONST_DECIMAL128, data: Bytes.ofString("1.23") }
		];
		var ovfByBuf = new BytesBuffer();
		ovfByBuf.addByte(BbcWriter.OP_CONST_BYTES);
		writeU32LE(ovfByBuf, 1);
		var ovfDBuf = new BytesBuffer();
		ovfDBuf.addByte(BbcWriter.OP_CONST_DECIMAL128);
		ovfDBuf.addByte(BbcWriter.DEC128_TAG_POOL_STR);
		writeU32LE(ovfDBuf, 2);
		var cases = [sBuf.getBytes(), ovfByBuf.getBytes(), ovfDBuf.getBytes()];
		var labels = ["string", "bytes", "decimal128"];
		var i = 0;
		while (i < cases.length) {
			var heap = makeHeap();
			var lRes = VmLower.lowerCode("ovf_" + labels[i], 0, 0, 0, 0, cases[i], VmLower.DEFAULT_MAX_COMPILED_BYTES, consts);
			switch (lRes) {
				case Err(e): check(false, "lower ovf_" + labels[i] + " failed: " + e.message);
				case Ok(fn):
					var zeroDepthSlots = new VmL1Slots(0, 65536);
					var meter = makeMeter(10);
					assertExecErr(
						VmExec.execFunction(fn, zeroDepthSlots, meter, heap),
						VM_EXEC_STACK_OVERFLOW,
						"pushHeapRef overflow " + labels[i]
					);
					checkEqInt(heap.liveObjects, 0, "no L2 leak on overflow for " + labels[i]);
			}
			i = i + 1;
		}
	}

	static function emitOpU32(buf:BytesBuffer, op:Int, val:Int):Void {
		buf.addByte(op);
		writeU32LE(buf, val);
	}

	static function testLocalBindingsAndOwnership():Void {
		var heap = makeHeap();
		var consts:Array<BbcBodyConst> = [
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("hello_wu31") },
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("second_wu31") }
		];

		// 1. Scalar local_let / local_get / local_set
		var scalarBuf = new BytesBuffer();
		scalarBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(scalarBuf, 42);
		emitOpU32(scalarBuf, BbcWriter.OP_LOCAL_LET, 0);
		emitOpU32(scalarBuf, BbcWriter.OP_LOCAL_GET, 0);
		scalarBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(scalarBuf, 100);
		emitOpU32(scalarBuf, BbcWriter.OP_LOCAL_SET, 0);
		emitOpU32(scalarBuf, BbcWriter.OP_LOCAL_GET, 0);
		emitOpU32(scalarBuf, BbcWriter.OP_DROP_LOCAL, 0);

		switch (VmLower.lowerCode("scalar_locals", 1, 0, 2, 0, scalarBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(e): check(false, "scalar_locals lower failed: " + e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				var meter = makeMeter(100);
				switch (VmExec.execFunction(fn, slots, meter, heap)) {
					case Err(e): check(false, "scalar_locals exec failed: " + e.message);
					case Ok(st):
						checkEqInt(st.stackTop, 2, "scalar_locals stackTop");
						switch (slots.getI32(0)) {
							case Ok(v): checkEqInt(v, 42, "scalar local_get initial value");
							case Err(e): check(false, e.message);
						}
						switch (slots.getI32(1)) {
							case Ok(v): checkEqInt(v, 100, "scalar local_get updated value");
							case Err(e): check(false, e.message);
						}
				}
		}

		// 2. Heap string: local_let -> move_local -> drop_local (suppressed) -> local_let -> drop_local (freed)
		var moveBuf = new BytesBuffer();
		emitOpU32(moveBuf, BbcWriter.OP_CONST_STRING, 0);
		emitOpU32(moveBuf, BbcWriter.OP_LOCAL_LET, 0);
		emitOpU32(moveBuf, BbcWriter.OP_MOVE_LOCAL, 0);
		emitOpU32(moveBuf, BbcWriter.OP_DROP_LOCAL, 0);
		emitOpU32(moveBuf, BbcWriter.OP_LOCAL_LET, 1);
		emitOpU32(moveBuf, BbcWriter.OP_DROP_LOCAL, 1);

		switch (VmLower.lowerCode("move_drop", 2, 0, 2, 0, moveBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(e): check(false, "move_drop lower failed: " + e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				var meter = makeMeter(100);
				switch (VmExec.execFunction(fn, slots, meter, heap)) {
					case Err(e): check(false, "move_drop exec failed: " + e.message);
					case Ok(st):
						checkEqInt(st.stackTop, 0, "move_drop stackTop");
						checkEqInt(heap.liveObjects, 0, "move_drop liveObjects == 0");
				}
		}

		// 3. local_get incRef keeps value alive after drop_local
		var getDropBuf = new BytesBuffer();
		emitOpU32(getDropBuf, BbcWriter.OP_CONST_STRING, 0);
		emitOpU32(getDropBuf, BbcWriter.OP_LOCAL_LET, 0);
		emitOpU32(getDropBuf, BbcWriter.OP_LOCAL_GET, 0);
		emitOpU32(getDropBuf, BbcWriter.OP_DROP_LOCAL, 0);

		switch (VmLower.lowerCode("get_drop", 3, 0, 1, 0, getDropBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(e): check(false, "get_drop lower failed: " + e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				var meter = makeMeter(100);
				switch (VmExec.execFunction(fn, slots, meter, heap)) {
					case Err(e): check(false, "get_drop exec failed: " + e.message);
					case Ok(_):
						checkEqInt(heap.liveObjects, 1, "local_get keeps L2 object alive after drop_local");
						switch (slots.getHeapRef(0)) {
							case Err(e): check(false, e.message);
							case Ok(hRef):
								switch (VmExec.readLengthPrefixed(heap, hRef)) {
									case Err(e): check(false, e.message);
									case Ok(b): check(bytesEq(b, Bytes.ofString("hello_wu31")), "live L2 string readable after drop_local");
								}
								switch (heap.decRef(hRef)) {
									case Err(e): check(false, e.message);
									case Ok(_): checkEqInt(heap.liveObjects, 0, "decRef frees remaining ref to 0");
								}
						}
				}
		}

		// 4. local_set overwrites live L2 ref and releases old one immediately
		var overwriteBuf = new BytesBuffer();
		emitOpU32(overwriteBuf, BbcWriter.OP_CONST_STRING, 0);
		emitOpU32(overwriteBuf, BbcWriter.OP_LOCAL_LET, 0);
		emitOpU32(overwriteBuf, BbcWriter.OP_CONST_STRING, 1);
		emitOpU32(overwriteBuf, BbcWriter.OP_LOCAL_SET, 0);
		emitOpU32(overwriteBuf, BbcWriter.OP_LOCAL_GET, 0);
		emitOpU32(overwriteBuf, BbcWriter.OP_DROP_LOCAL, 0);

		switch (VmLower.lowerCode("overwrite", 4, 0, 1, 0, overwriteBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(e): check(false, "overwrite lower failed: " + e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				var meter = makeMeter(100);
				switch (VmExec.execFunction(fn, slots, meter, heap)) {
					case Err(e): check(false, "overwrite exec failed: " + e.message);
					case Ok(_):
						checkEqInt(heap.liveObjects, 1, "local_set freed overwritten object");
						switch (slots.getHeapRef(0)) {
							case Err(e): check(false, e.message);
							case Ok(hRef):
								switch (VmExec.readLengthPrefixed(heap, hRef)) {
									case Err(e): check(false, e.message);
									case Ok(b): check(bytesEq(b, Bytes.ofString("second_wu31")), "overwrite kept second string");
								}
								heap.decRef(hRef);
								checkEqInt(heap.liveObjects, 0, "overwrite cleanup liveObjects == 0");
						}
				}
		}

		// 5. drop_local on immortal ref (0xFFFFFFFF) is a safe no-op
		switch (heap.alloc(VmSlabHeap.OBJ_BYTES, 8, 0, 0)) {
			case Err(e): check(false, "immortal alloc failed: " + e.message);
			case Ok(immRef):
				heap.markImmortal(immRef);
				var locals = new VmL1Slots(1, 65536);
				locals.pushHeapRef(immRef);
				var dropBuf = new BytesBuffer();
				emitOpU32(dropBuf, BbcWriter.OP_DROP_LOCAL, 0);
				switch (VmLower.lowerCode("drop_immortal", 5, 0, 1, 0, dropBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
					case Err(e): check(false, e.message);
					case Ok(fn):
						var slots = new VmL1Slots(16, 65536);
						var meter = makeMeter(10);
						switch (VmExec.execFunctionEx(fn, slots, meter, heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES)) {
							case Err(e): check(false, "drop_immortal exec failed: " + e.message);
							case Ok(_):
								checkEqInt(heap.liveObjects, 1, "immortal object not freed by drop_local");
						}
				}
				heap.free(immRef);
				checkEqInt(heap.liveObjects, 0, "explicit free cleared immortal object");
		}

		// 6. Iterative worklist decRef via drop_local on a deep chain (depth 100)
		var prevRef = VmSlabHeap.NULL_HEAP_REF;
		var depth = 0;
		while (depth < 100) {
			var flags = prevRef != VmSlabHeap.NULL_HEAP_REF ? VmSlabHeap.FLAG_HAS_CHILD_REFS : 0;
			var meta16 = prevRef != VmSlabHeap.NULL_HEAP_REF ? 1 : 0;
			switch (heap.alloc(VmSlabHeap.OBJ_RECORD, 4, flags, meta16)) {
				case Err(e): check(false, "chain alloc failed: " + e.message);
				case Ok(curRef):
					heap.writePayloadI32LE(curRef, 0, prevRef);
					prevRef = curRef;
			}
			depth = depth + 1;
		}
		checkEqInt(heap.liveObjects, 100, "deep chain allocated 100 objects");
		var chainLocals = new VmL1Slots(1, 65536);
		chainLocals.pushHeapRef(prevRef);
		var chainDropBuf = new BytesBuffer();
		emitOpU32(chainDropBuf, BbcWriter.OP_DROP_LOCAL, 0);
		switch (VmLower.lowerCode("drop_chain", 6, 0, 1, 0, chainDropBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				var meter = makeMeter(10);
				switch (VmExec.execFunctionEx(fn, slots, meter, heap, chainLocals, null, null, null, VmMemory.MAX_FRAME_BYTES)) {
					case Err(e): check(false, "drop_chain exec failed: " + e.message);
					case Ok(_):
						checkEqInt(heap.liveObjects, 0, "iterative decRef freed all 100 chained objects");
				}
		}

		// 7. Negative: out-of-bounds local slot rejected by VmLower
		var localOps = [
			BbcWriter.OP_LOCAL_GET,
			BbcWriter.OP_LOCAL_LET,
			BbcWriter.OP_LOCAL_SET,
			BbcWriter.OP_DROP_LOCAL,
			BbcWriter.OP_MOVE_LOCAL
		];
		var oi = 0;
		while (oi < localOps.length) {
			var badBuf = new BytesBuffer();
			emitOpU32(badBuf, localOps[oi], 2);
			assertLowerErr(
				VmLower.lowerCode("oob_slot_" + oi, 7, 0, 2, 0, badBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null),
				LOWER_LOCAL_SLOT_OOB,
				"lower rejects OOB local slot for " + BbcWriter.opcodeName(localOps[oi])
			);
			oi = oi + 1;
		}

		// 8. Negative: frame exceeding maxFrameBytes (256 KiB) rejected by VmLower and VmExec
		var emptyBuf = new BytesBuffer();
		var tooManyLocals = Std.int(VmMemory.MAX_FRAME_BYTES / VmMemory.LOCAL_SLOT_BYTES) + 1;
		assertLowerErr(
			VmLower.lowerCode("big_frame", 8, 0, tooManyLocals, 0, emptyBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null),
			LOWER_FRAME_TOO_LARGE,
			"lower rejects frame exceeding maxFrameBytes"
		);
		switch (VmLower.lowerCode("ok_frame", 9, 0, 16, 0, emptyBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				var meter = makeMeter(10);
				assertExecErr(
					VmExec.execFunctionEx(fn, slots, meter, heap, null, null, null, null, 64),
					VM_EXEC_FRAME_TOO_LARGE,
					"exec traps when localCount exceeds maxFrameBytes"
				);
		}

		// 9. Negative: out-of-bounds local slot trapped at runtime in VmExec
		var craftedFn:FlatFunction = {
			name: "crafted_oob",
			fnIdx: 10,
			paramCount: 0,
			localCount: 1,
			inoutMask: 0,
			ops: [BbcWriter.OP_LOCAL_GET],
			arg0: [5],
			arg1: [0],
			fuelCost: [1],
			pcMap: [0],
			bodyConsts: [],
			decPool: [],
			recordLayouts: [],
			poolStrings: [],
			compiledBytes: 16
		};
		assertExecErr(
			VmExec.execFunction(craftedFn, new VmL1Slots(4, 65536), makeMeter(10), heap),
			VM_EXEC_LOCAL_SLOT_OOB,
			"exec traps OOB local_get slot"
		);

		// 10. Negative: local_get stack overflow rolls back incRef; move_local overflow keeps slot
		switch (heap.alloc(VmSlabHeap.OBJ_STRING, 4, 0, 0)) {
			case Err(e): check(false, e.message);
			case Ok(hRef):
				var locals = new VmL1Slots(1, 65536);
				locals.pushHeapRef(hRef);
				var gBuf = new BytesBuffer();
				emitOpU32(gBuf, BbcWriter.OP_LOCAL_GET, 0);
				switch (VmLower.lowerCode("get_ovf", 11, 0, 1, 0, gBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
					case Err(e): check(false, e.message);
					case Ok(fn):
						assertExecErr(
							VmExec.execFunctionEx(fn, new VmL1Slots(0, 65536), makeMeter(10), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES),
							VM_EXEC_STACK_OVERFLOW,
							"local_get stack overflow"
						);
						switch (heap.getRefCount(hRef)) {
							case Ok(rc): checkEqInt(rc, 1, "local_get overflow rolled back incRef");
							case Err(e): check(false, e.message);
						}
				}
				var mBuf = new BytesBuffer();
				emitOpU32(mBuf, BbcWriter.OP_MOVE_LOCAL, 0);
				switch (VmLower.lowerCode("move_ovf", 12, 0, 1, 0, mBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
					case Err(e): check(false, e.message);
					case Ok(fn):
						assertExecErr(
							VmExec.execFunctionEx(fn, new VmL1Slots(0, 65536), makeMeter(10), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES),
							VM_EXEC_STACK_OVERFLOW,
							"move_local stack overflow"
						);
						switch (locals.getHeapRef(0)) {
							case Ok(kept): checkEqInt(kept, hRef, "move_local overflow kept source local slot");
							case Err(e): check(false, e.message);
						}
				}
				heap.decRef(hRef);
				checkEqInt(heap.liveObjects, 0, "overflow tests left zero live L2 objects");
		}
	}

	static function bytesEq(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) return false;
		var i = 0;
		while (i < a.length) {
			if (a.get(i) != b.get(i)) return false;
			i = i + 1;
		}
		return true;
	}

	static function testSliceViewPositiveAndNegative():Void {
		var heap = makeHeap();
		var dataTbl:Array<Bytes> = [Bytes.ofString("0123456789ABCDEF")];
		var slices = new VmSliceTable();

		// 1. Zero-copy DATA (0x0005) slice_view with ZERO L2 heap allocation
		var dataBuf = new BytesBuffer();
		dataBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(dataBuf, 0);
		dataBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(dataBuf, 4);
		dataBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(dataBuf, 6);
		emitOpU32(dataBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_DATA_TABLE);
		emitOpU32(dataBuf, BbcWriter.OP_LOCAL_LET, 0);
		emitOpU32(dataBuf, BbcWriter.OP_MOVE_LOCAL, 0);
		emitOpU32(dataBuf, BbcWriter.OP_DROP_LOCAL, 0);

		switch (VmLower.lowerCode("data_slice", 20, 0, 1, 0, dataBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, "data_slice lower failed: " + e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				switch (VmExec.execFunctionEx(fn, slots, makeMeter(100), heap, null, null, dataTbl, slices, VmMemory.MAX_FRAME_BYTES)) {
					case Err(e): check(false, "data_slice exec failed: " + e.message);
					case Ok(_):
						checkEqInt(heap.liveObjects, 0, "DATA slice_view allocates zero L2 objects");
						switch (slots.getSliceView(0)) {
							case Err(e): check(false, e.message);
							case Ok(sv):
								checkEqInt(sv.hi, VmLower.SLICE_KIND_DATA_TABLE, "slice view kind is DATA_TABLE");
								switch (VmExec.readSliceBytes(sv.lo, slices, heap, null, dataTbl)) {
									case Err(e): check(false, e.message);
									case Ok(b): check(bytesEq(b, Bytes.ofString("456789")), "DATA slice_view bytes match");
								}
						}
				}
		}

		// 2. Zero-copy ExternalBufHandle slice_view
		var extTable = switch (ExternalBufTable.create(1024)) {
			case Err(e):
				check(false, e.message);
				return;
			case Ok(t): t;
		};
		var extHandle = switch (extTable.register(Bytes.ofString("hello_external_buf"), true)) {
			case Err(e):
				check(false, e.message);
				return;
			case Ok(h): h;
		};
		var extSlots = new VmL1Slots(16, 65536);
		extSlots.pushExternalBuf(extHandle.index, extHandle.gen);
		var extBuf = new BytesBuffer();
		extBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(extBuf, 6);
		extBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(extBuf, 8);
		emitOpU32(extBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_EXTERNAL_BUF);
		switch (VmLower.lowerCode("ext_slice", 21, 0, 0, 0, extBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				switch (VmExec.execFunctionEx(fn, extSlots, makeMeter(100), heap, null, extTable, dataTbl, slices, VmMemory.MAX_FRAME_BYTES)) {
					case Err(e): check(false, "ext_slice exec failed: " + e.message);
					case Ok(_):
						checkEqInt(heap.liveObjects, 0, "ExternalBufHandle slice_view allocates zero L2 objects");
						switch (extSlots.getSliceView(0)) {
							case Err(e): check(false, e.message);
							case Ok(sv):
								switch (VmExec.readSliceBytes(sv.lo, slices, heap, extTable, dataTbl)) {
									case Err(e): check(false, e.message);
									case Ok(b): check(bytesEq(b, Bytes.ofString("external")), "ExternalBufHandle slice_view bytes match");
								}
						}
				}
		}

		// 2b. Negative: TAG_ARENA_HANDLE rejected by slice_view(SLICE_KIND_EXTERNAL_BUF)
		var arenaSlots = new VmL1Slots(16, 65536);
		arenaSlots.pushArenaHandle(extHandle.index, extHandle.gen);
		switch (VmLower.lowerCode("ext_reject_arena", 21, 0, 0, 0, extBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				assertExecErr(
					VmExec.execFunctionEx(fn, arenaSlots, makeMeter(100), heap, null, extTable, dataTbl, slices, VmMemory.MAX_FRAME_BYTES),
					VM_EXEC_TYPE_ERROR,
					"TAG_ARENA_HANDLE rejected by slice_view(external_buf)"
				);
		}

		// 3. Stale ExternalBufHandle rejected
		extTable.unregister(extHandle);
		var staleSlots = new VmL1Slots(16, 65536);
		staleSlots.pushExternalBuf(extHandle.index, extHandle.gen);
		switch (VmLower.lowerCode("ext_stale", 22, 0, 0, 0, extBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				assertExecErr(
					VmExec.execFunctionEx(fn, staleSlots, makeMeter(100), heap, null, extTable, dataTbl, slices, VmMemory.MAX_FRAME_BYTES),
					VM_EXEC_SLICE_INVALID,
					"stale ExternalBufHandle rejected by slice_view"
				);
		}

		// 4. L2 heap bytes slice_view with zero extra L2 allocation
		var consts:Array<BbcBodyConst> = [{ kind: BbcWriter.CONST_BYTES, data: Bytes.ofString("abcdefg") }];
		var hBuf = new BytesBuffer();
		emitOpU32(hBuf, BbcWriter.OP_CONST_BYTES, 0);
		emitOpU32(hBuf, BbcWriter.OP_LOCAL_LET, 0);
		emitOpU32(hBuf, BbcWriter.OP_LOCAL_GET, 0);
		hBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(hBuf, 2);
		hBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(hBuf, 3);
		emitOpU32(hBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_HEAP_BYTES);
		switch (VmLower.lowerCode("heap_slice", 23, 0, 1, 0, hBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				var locals = new VmL1Slots(1, 65536);
				switch (VmExec.execFunctionEx(fn, slots, makeMeter(100), heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES)) {
					case Err(e): check(false, "heap_slice exec failed: " + e.message);
					case Ok(_):
						checkEqInt(heap.liveObjects, 1, "heap slice_view performs zero extra L2 allocation");
						switch (slots.getSliceView(0)) {
							case Err(e): check(false, e.message);
							case Ok(sv):
								switch (VmExec.readSliceBytes(sv.lo, slices, heap, null, null)) {
									case Err(e): check(false, e.message);
									case Ok(b): check(bytesEq(b, Bytes.ofString("cde")), "heap slice_view bytes match");
								}
						}
						switch (locals.getHeapRef(0)) {
							case Ok(hr):
								switch (heap.getRefCount(hr)) {
									case Ok(rc): checkEqInt(rc, 2, "heap slice backing rc is 2 (local + borrowed ref)");
									case Err(e): check(false, e.message);
								}
								heap.decRef(hr);
								heap.decRef(hr);
								checkEqInt(heap.liveObjects, 0, "heap slice backing freed to 0");
							case Err(e): check(false, e.message);
						}
				}
		}

		// 5. Negative: DATA slice_view exceeding backing length traps VM_EXEC_SLICE_OOB
		var oobBuf = new BytesBuffer();
		oobBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(oobBuf, 0);
		oobBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(oobBuf, 10);
		oobBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(oobBuf, 10);
		emitOpU32(oobBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_DATA_TABLE);
		switch (VmLower.lowerCode("oob_slice", 24, 0, 0, 0, oobBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				assertExecErr(
					VmExec.execFunctionEx(fn, new VmL1Slots(16, 65536), makeMeter(100), heap, null, null, dataTbl, slices, VmMemory.MAX_FRAME_BYTES),
					VM_EXEC_SLICE_OOB,
					"DATA slice_view exceeding backing length traps VM_EXEC_SLICE_OOB"
				);
		}

		// 6. Negative: negative start traps VM_EXEC_SLICE_OOB
		var negBuf = new BytesBuffer();
		negBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(negBuf, 0);
		negBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(negBuf, -1);
		negBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(negBuf, 2);
		emitOpU32(negBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_DATA_TABLE);
		switch (VmLower.lowerCode("neg_slice", 25, 0, 0, 0, negBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				assertExecErr(
					VmExec.execFunctionEx(fn, new VmL1Slots(16, 65536), makeMeter(100), heap, null, null, dataTbl, slices, VmMemory.MAX_FRAME_BYTES),
					VM_EXEC_SLICE_OOB,
					"negative start traps VM_EXEC_SLICE_OOB"
				);
		}

		// 7. Negative: out-of-bounds DATA table index traps VM_EXEC_SLICE_INVALID
		var badTblBuf = new BytesBuffer();
		badTblBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(badTblBuf, 9);
		badTblBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(badTblBuf, 0);
		badTblBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(badTblBuf, 1);
		emitOpU32(badTblBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_DATA_TABLE);
		switch (VmLower.lowerCode("bad_tbl", 26, 0, 0, 0, badTblBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				assertExecErr(
					VmExec.execFunctionEx(fn, new VmL1Slots(16, 65536), makeMeter(100), heap, null, null, dataTbl, slices, VmMemory.MAX_FRAME_BYTES),
					VM_EXEC_SLICE_INVALID,
					"OOB dataIdx traps VM_EXEC_SLICE_INVALID"
				);
		}

		// 8. Negative: invalid sliceKind rejected by VmLower
		var badKindBuf = new BytesBuffer();
		emitOpU32(badKindBuf, BbcWriter.OP_SLICE_VIEW, 3);
		assertLowerErr(
			VmLower.lowerCode("bad_kind", 27, 0, 0, 0, badKindBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null),
			LOWER_INVALID_SLICE_KIND,
			"invalid sliceKind > 2 rejected by VmLower"
		);

		// 9. RC retain/release for TAG_SLICE_VIEW backed by SLICE_KIND_HEAP_BYTES (ZERO manual decRef)
		var rcSliceBuf = new BytesBuffer();
		emitOpU32(rcSliceBuf, BbcWriter.OP_CONST_BYTES, 0);
		rcSliceBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(rcSliceBuf, 1);
		rcSliceBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(rcSliceBuf, 4);
		emitOpU32(rcSliceBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_HEAP_BYTES);
		emitOpU32(rcSliceBuf, BbcWriter.OP_LOCAL_LET, 0);
		emitOpU32(rcSliceBuf, BbcWriter.OP_LOCAL_GET, 0);
		emitOpU32(rcSliceBuf, BbcWriter.OP_DROP_LOCAL, 0);
		emitOpU32(rcSliceBuf, BbcWriter.OP_LOCAL_LET, 1);
		emitOpU32(rcSliceBuf, BbcWriter.OP_DROP_LOCAL, 1);
		switch (VmLower.lowerCode("heap_slice_rc", 28, 0, 2, 0, rcSliceBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				var slots = new VmL1Slots(16, 65536);
				switch (VmExec.execFunctionEx(fn, slots, makeMeter(100), heap, null, null, null, slices, VmMemory.MAX_FRAME_BYTES)) {
					case Err(e): check(false, "heap_slice_rc exec failed: " + e.message);
					case Ok(st):
						checkEqInt(st.stackTop, 0, "heap_slice_rc stackTop == 0");
						checkEqInt(heap.liveObjects, 0, "heap_slice_rc leaves liveObjects == 0 with zero manual decRef");
				}
		}

		// 10. Negative: failing slice_view(HEAP_BYTES) OOB range frees baseLo (liveObjects == 0)
		var heapOobBuf = new BytesBuffer();
		emitOpU32(heapOobBuf, BbcWriter.OP_CONST_BYTES, 0);
		heapOobBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(heapOobBuf, 4);
		heapOobBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(heapOobBuf, 10);
		emitOpU32(heapOobBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_HEAP_BYTES);
		switch (VmLower.lowerCode("heap_slice_oob", 29, 0, 0, 0, heapOobBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				assertExecErr(
					VmExec.execFunctionEx(fn, new VmL1Slots(16, 65536), makeMeter(100), heap, null, null, null, slices, VmMemory.MAX_FRAME_BYTES),
					VM_EXEC_SLICE_OOB,
					"heap slice_view OOB traps VM_EXEC_SLICE_OOB"
				);
				checkEqInt(heap.liveObjects, 0, "heap slice_view OOB frees baseLo");
		}

		// 11. Negative: failing slice_view(HEAP_BYTES) negative length frees baseLo (liveObjects == 0)
		var heapNegBuf = new BytesBuffer();
		emitOpU32(heapNegBuf, BbcWriter.OP_CONST_BYTES, 0);
		heapNegBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(heapNegBuf, 0);
		heapNegBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(heapNegBuf, -2);
		emitOpU32(heapNegBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_HEAP_BYTES);
		switch (VmLower.lowerCode("heap_slice_neg", 30, 0, 0, 0, heapNegBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(e): check(false, e.message);
			case Ok(fn):
				assertExecErr(
					VmExec.execFunctionEx(fn, new VmL1Slots(16, 65536), makeMeter(100), heap, null, null, null, slices, VmMemory.MAX_FRAME_BYTES),
					VM_EXEC_SLICE_OOB,
					"heap slice_view negative len traps VM_EXEC_SLICE_OOB"
				);
				checkEqInt(heap.liveObjects, 0, "heap slice_view negative len frees baseLo");
		}

		// 12. Negative: OBJ_RECORD rejected by slice_view(HEAP_BYTES) and freed (liveObjects == 0)
		switch (heap.alloc(VmSlabHeap.OBJ_RECORD, 8, 0, 0)) {
			case Err(e): check(false, "OBJ_RECORD alloc failed: " + e.message);
			case Ok(recRef):
				var recSlots = new VmL1Slots(16, 65536);
				recSlots.pushHeapRef(recRef);
				var recBuf = new BytesBuffer();
				recBuf.addByte(BbcWriter.OP_CONST_I32);
				writeU32LE(recBuf, 0);
				recBuf.addByte(BbcWriter.OP_CONST_I32);
				writeU32LE(recBuf, 2);
				emitOpU32(recBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_HEAP_BYTES);
				switch (VmLower.lowerCode("rec_slice", 31, 0, 0, 0, recBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
					case Err(e): check(false, e.message);
					case Ok(fn):
						assertExecErr(
							VmExec.execFunctionEx(fn, recSlots, makeMeter(100), heap, null, null, null, slices, VmMemory.MAX_FRAME_BYTES),
							VM_EXEC_TYPE_ERROR,
							"OBJ_RECORD rejected by slice_view(heap_bytes)"
						);
						checkEqInt(heap.liveObjects, 0, "OBJ_RECORD freed on slice_view(heap_bytes) type error");
				}
		}
	}

	static function buildBbcWithLocals(modName:String, fnName:String, localCount:Int, code:Bytes, consts:Array<BbcBodyConst>):Bytes {
		var metaBuf = new BytesBuffer();
		BbcWriter.writeU32LE(metaBuf, 0);
		BbcWriter.writeU32LE(metaBuf, 1);
		BbcWriter.writeU32LE(metaBuf, 0);
		metaBuf.addByte(BbcWriter.DK_FN & 0xFF);
		BbcWriter.writeU32LE(metaBuf, 1);
		BbcWriter.writeU16LE(metaBuf, 0);
		metaBuf.addByte(1);
		BbcWriter.writeMetaTrailer(
			metaBuf,
			BbcWriter.computeCompilerSemanticsDigest(BbcWriter.DEFAULT_COMPILER_SEMANTICS_VERSION),
			BbcWriter.computeTypeVmConfigDigest(
				BbcWriter.DEFAULT_TVM_MAX_DEPTH,
				BbcWriter.DEFAULT_TVM_MAX_FUEL,
				BbcWriter.DEFAULT_TVM_MAX_CACHE,
				BbcWriter.DEFAULT_TVM_MAX_KEY_LEN
			),
			[],
			[]
		);
		var metaBytes = metaBuf.getBytes();

		var poolBuf = new BytesBuffer();
		BbcWriter.writeU32LE(poolBuf, 3);
		BbcWriter.writeLengthPrefixedString(poolBuf, modName);
		BbcWriter.writeLengthPrefixedString(poolBuf, fnName);
		BbcWriter.writeLengthPrefixedString(poolBuf, "()");
		BbcWriter.writeU32LE(poolBuf, 1);
		poolBuf.addByte(BbcWriter.SIG_FN & 0xFF);
		BbcWriter.writeU32LE(poolBuf, 1);
		BbcWriter.writeU32LE(poolBuf, 2);
		var poolBytes = poolBuf.getBytes();

		var bodyBuf = new BytesBuffer();
		BbcWriter.writeU32LE(bodyBuf, consts.length);
		var ci = 0;
		while (ci < consts.length) {
			bodyBuf.addByte(consts[ci].kind & 0xFF);
			BbcWriter.writeLengthPrefixedBytes(bodyBuf, consts[ci].data);
			ci = ci + 1;
		}
		BbcWriter.writeU32LE(bodyBuf, 1);
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeU32LE(bodyBuf, localCount);
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeLengthPrefixedBytes(bodyBuf, code);
		var bodyBytes = bodyBuf.getBytes();

		var secIds = [BbcWriter.SEC_META, BbcWriter.SEC_POOL, BbcWriter.SEC_BODY];
		var secPayloads = [metaBytes, poolBytes, bodyBytes];

		var dirEnd = BbcWriter.HEADER_SIZE + BbcWriter.DIR_ENTRY_SIZE * 3;
		var cursor = dirEnd;
		var offsets:Array<Int> = [];
		var i = 0;
		while (i < 3) {
			offsets.push(cursor);
			cursor = BbcWriter.align4(cursor + secPayloads[i].length);
			i = i + 1;
		}

		var out = new BytesBuffer();
		out.addByte(BbcWriter.MAGIC_0);
		out.addByte(BbcWriter.MAGIC_1);
		out.addByte(BbcWriter.MAGIC_2);
		out.addByte(BbcWriter.MAGIC_3);
		BbcWriter.writeU16LE(out, BbcWriter.FORMAT_VERSION);
		BbcWriter.writeU16LE(out, 0);
		BbcWriter.writeU32LE(out, 3);

		i = 0;
		while (i < 3) {
			BbcWriter.writeU16LE(out, secIds[i]);
			BbcWriter.writeU16LE(out, 0);
			BbcWriter.writeU32LE(out, offsets[i]);
			BbcWriter.writeU32LE(out, secPayloads[i].length);
			BbcWriter.writeU32LE(out, 0);
			i = i + 1;
		}

		i = 0;
		while (i < 3) {
			out.add(secPayloads[i]);
			var padded = BbcWriter.align4(secPayloads[i].length) - secPayloads[i].length;
			var p = 0;
			while (p < padded) {
				out.addByte(0);
				p = p + 1;
			}
			i = i + 1;
		}
		return out.getBytes();
	}

	static function testWu31BbcReaderRoundTrip():Void {
		var codeBuf = new BytesBuffer();
		emitOpU32(codeBuf, BbcWriter.OP_CONST_STRING, 0);
		emitOpU32(codeBuf, BbcWriter.OP_LOCAL_LET, 0);
		emitOpU32(codeBuf, BbcWriter.OP_MOVE_LOCAL, 0);
		emitOpU32(codeBuf, BbcWriter.OP_DROP_LOCAL, 0);
		emitOpU32(codeBuf, BbcWriter.OP_LOCAL_LET, 1);
		emitOpU32(codeBuf, BbcWriter.OP_DROP_LOCAL, 1);
		codeBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(codeBuf, 0);
		codeBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(codeBuf, 1);
		codeBuf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(codeBuf, 3);
		emitOpU32(codeBuf, BbcWriter.OP_SLICE_VIEW, VmLower.SLICE_KIND_DATA_TABLE);
		var code = codeBuf.getBytes();

		var bbcBytes = buildBbcWithLocals("wu31_rt", "main", 2, code, [{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("rt_str") }]);
		var decRes = BbcReader.decode(bbcBytes);
		switch (decRes) {
			case Err(e): check(false, "wu31 BbcReader.decode failed: " + e.code + ": " + e.message);
			case Ok(dec):
				switch (VmLower.lowerModule(dec, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
					case Err(e): check(false, "wu31 lowerModule failed: " + e.message);
					case Ok(mod):
						var heap = makeHeap();
						var dataTbl:Array<Bytes> = [Bytes.ofString("XYZ123")];
						var slices = new VmSliceTable();
						switch (VmExec.execModuleEx(mod, 0, heap.cfg, makeMeter(100), heap, null, null, dataTbl, slices, VmMemory.MAX_FRAME_BYTES)) {
							case Err(e): check(false, "wu31 execModule failed: " + e.message);
							case Ok(res):
								checkEqInt(heap.liveObjects, 0, "wu31 round-trip zero L2 leaks");
								switch (res.slots.getSliceView(0)) {
									case Err(e): check(false, e.message);
									case Ok(sv):
										switch (VmExec.readSliceBytes(sv.lo, slices, heap, null, dataTbl)) {
											case Err(e): check(false, e.message);
											case Ok(b): check(bytesEq(b, Bytes.ofString("YZ1")), "wu31 round-trip DATA slice matches");
										}
								}
						}
				}
		}
	}

	static function emitConstI64(buf:BytesBuffer, lo:Int, hi:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_I64);
		writeU32LE(buf, lo);
		writeU32LE(buf, hi);
	}

	static function testI64MulEdgeCases():Void {
		var heap = makeHeap();
		// Helper to execute a single i64 mul (aLo, aHi) * (bLo, bHi)
		var runMul = function(aLo:Int, aHi:Int, bLo:Int, bHi:Int):Result<{ lo:Int, hi:Int }, VmExecError> {
			var b = new BytesBuffer();
			emitConstI64(b, aLo, aHi);
			emitConstI64(b, bLo, bHi);
			b.addByte(BbcWriter.OP_BINOP);
			b.addByte(BbcWriter.BINOP_MUL);
			return switch (runLowerAndExec(b.getBytes(), [], heap, 100)) {
				case Err(e): Err(e);
				case Ok(r): Ok({ lo: r.slots.lo[0], hi: r.slots.hi[0] });
			};
		};

		// (0, x) == 0
		switch (runMul(0, 0, -1, 0x7FFFFFFF)) {
			case Err(e): check(false, "i64 mul (0, Int64.max) unexpected err: " + e.message);
			case Ok(v):
				checkEqInt(v.lo, 0, "i64 mul (0, Int64.max) lo == 0");
				checkEqInt(v.hi, 0, "i64 mul (0, Int64.max) hi == 0");
		}
		// (Int64.min, 1) == Int64.min
		switch (runMul(0, 0x80000000, 1, 0)) {
			case Err(e): check(false, "i64 mul (Int64.min, 1) unexpected err: " + e.message);
			case Ok(v):
				checkEqInt(v.lo, 0, "i64 mul (Int64.min, 1) lo == 0");
				checkEqInt(v.hi, 0x80000000, "i64 mul (Int64.min, 1) hi == INT32_MIN");
		}
		// (Int64.min, -1) => overflow
		switch (runMul(0, 0x80000000, -1, -1)) {
			case Ok(_): check(false, "i64 mul (Int64.min, -1) must overflow");
			case Err(e): check(e.code == VM_EXEC_PANIC, "i64 mul (Int64.min, -1) traps VM_EXEC_PANIC");
		}
		// (-2^32, 2^31) => Ok(Int64.min)
		switch (runMul(0, -1, 0x80000000, 0)) {
			case Err(e): check(false, "i64 mul (-2^32, 2^31) unexpected err: " + e.message);
			case Ok(v):
				checkEqInt(v.lo, 0, "i64 mul (-2^32, 2^31) lo == 0");
				checkEqInt(v.hi, 0x80000000, "i64 mul (-2^32, 2^31) hi == INT32_MIN");
		}
		// (Int64.max, 2) => overflow
		switch (runMul(-1, 0x7FFFFFFF, 2, 0)) {
			case Ok(_): check(false, "i64 mul (Int64.max, 2) must overflow");
			case Err(e): check(e.code == VM_EXEC_PANIC, "i64 mul (Int64.max, 2) traps VM_EXEC_PANIC");
		}
	}

	static function testFnByIdxAndFrameZeroing():Void {
		// 1. Verify fnByIdx is populated by VmLower.lowerModule and used by VmExecCallFrame.findFunction
		var b = new BytesBuffer();
		b.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(b, 42);
		var bbcBytes = buildBbcWithLocals("fn_idx_mod", "main", 1, b.getBytes(), []);
		switch (BbcReader.decode(bbcBytes)) {
			case Err(e): check(false, "fnByIdx decode failed: " + e.message);
			case Ok(dec):
				switch (VmLower.lowerModule(dec, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
					case Err(e): check(false, "fnByIdx lowerModule failed: " + e.message);
					case Ok(mod):
						check(mod.fnByIdx != null && mod.fnByIdx.length >= 1, "fnByIdx populated");
						var f0 = VmExecCallFrame.findFunction(mod, 0);
						check(f0 != null && f0.fnIdx == 0, "findFunction(0) O(1) hit");
						check(VmExecCallFrame.findFunction(mod, 999) == null, "findFunction(999) miss");
				}
		}

		// 2. Verify releaseFrameLocals zeroes tags/lo/hi/f64 and resets top = 0 (no stale TAG_HEAP_REF double-decRef)
		var heap = makeHeap();
		var slices = new VmSliceTable();
		var ref = switch (heap.alloc(VmSlabHeap.OBJ_BYTES, 8, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				check(false, "frameZero heap alloc failed: " + e.message);
				return;
		};
		var localsRes = VmExecCallFrame.allocFrameLocals(2, heap.cfg.config.pageSize);
		switch (localsRes) {
			case Err(e): check(false, "frameZero allocFrameLocals failed: " + e.message);
			case Ok(locals):
				locals.tags[0] = VmMemory.TAG_HEAP_REF;
				locals.lo[0] = ref;
				locals.hi[0] = 7;
				locals.f64[0] = 3.5;
				VmExecCallFrame.releaseFrameLocals(locals, 2, slices, heap);
				checkEqInt(locals.top, 0, "releaseFrameLocals resets top == 0");
				checkEqInt(locals.tags[0], VmMemory.TAG_UNIT, "tags[0] cleared to TAG_UNIT");
				checkEqInt(locals.lo[0], 0, "lo[0] cleared to 0");
				checkEqInt(locals.hi[0], 0, "hi[0] cleared to 0");
				check(locals.f64[0] == 0.0, "f64[0] cleared to 0.0");
				checkEqInt(heap.liveObjects, 0, "frameZero ref released once");

				// Second release must be a strict no-op (zero double-decRef)
				VmExecCallFrame.releaseFrameLocals(locals, 2, slices, heap);
				checkEqInt(heap.liveObjects, 0, "second releaseFrameLocals is no-op");
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;

		testRoundTripBbcAndLiterals();
		testLowerNegativeAndBounds();
		testExecNegativeAndFuel();
		testConstPoolAndDecimal128();
		testUnopPositiveAndNegative();
		testBinopPositiveAndNegative();
		testCastNumericPositiveAndNegative();
		testI64ArithmeticAndShifts();
		testI32LargeMulAndRemOverflow();
		testFloatNaNComparisonsAndSpaceship();
		testHeapRefOverflowCleanupAndNullConsts();
		testLocalBindingsAndOwnership();
		testSliceViewPositiveAndNegative();
		testWu31BbcReaderRoundTrip();
		testI64MulEdgeCases();
		testFnByIdxAndFrameZeroing();

		var total = passed + failed;
		Console.log("VmExecTest: " + Std.string(passed) + "/" + Std.string(total) + " passed, " + Std.string(failed) + " failed");
	}

	@:test("VmExecTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmExecTest failures");
		Test.ok(passed > 0, "VmExecTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

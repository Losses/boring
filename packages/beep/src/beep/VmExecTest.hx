package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.FPHelper;
import std.Console;
import std.Process;
import std.Result;
import beep.BbcReader.BbcDecodedModule;
import beep.VmExec.VmExecError;
import beep.VmExec.VmExecErrorCode;
import beep.VmExec.VmExecStats;
import beep.VmLower.FlatFunction;
import beep.VmLower.VmLowerError;
import beep.VmLower.VmLowerErrorCode;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmSandbox.VmSandboxMeter;

/**
 * Positive and negative tests for VmLower.hx and VmExec.hx covering
 * deterministic .bbc -> flat integer bytecode lowering, maxCompiledBytes
 * enforcement, pcMap jump target resolution, vmFuel metering, and exact
 * execution of all 6 literal opcodes (0x01..0x06) into unboxed L1 slots.
 * Zero throw/try/catch/unwrap/expect, zero EReg, zero default:, zero StringBuf.
 */
class VmExecTest {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function check(cond:Bool, label:String):Void {
		if (cond) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			Console.log("FAIL: " + label);
		}
	}

	static function checkEqInt(actual:Int, expected:Int, label:String):Void {
		if (actual == expected) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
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
		BbcWriter.writeU32LE(poolBuf, 2);
		BbcWriter.writeLengthPrefixedString(poolBuf, modName);
		BbcWriter.writeLengthPrefixedString(poolBuf, fnName);
		BbcWriter.writeU32LE(poolBuf, 0);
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

		var strOp = Bytes.alloc(5);
		strOp.set(0, BbcWriter.OP_CONST_STRING);
		assertLowerErr(VmLower.lowerCode("f", 0, 0, 0, 0, strOp, maxBytes), LOWER_UNSUPPORTED_OPCODE, "opcode 0x08 unsupported");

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

	public static function main():Void {
		passed = 0;
		failed = 0;

		testRoundTripBbcAndLiterals();
		testLowerNegativeAndBounds();
		testExecNegativeAndFuel();

		var total = passed + failed;
		Console.log("VmExecTest: " + Std.string(passed) + "/" + Std.string(total) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

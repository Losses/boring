package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import std.Console;
import std.Process;
import std.Result;
import std.Test;
import beep.BbcReader.BbcDecodedFn;
import beep.BbcReader.BbcDecodedModule;
import beep.BbcWriter;
import beep.VmLower;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmLower.VmLowerError;
import beep.VmLower.VmLowerErrorCode;

/**
 * Negative and positive regression assertions for VmLower hardening (V2-36):
 * - R3-16: reject out-of-bounds fnIdx (e.g. 0x7FFFFFFF, -1) in lowerModule without OOM
 * - R3-17: reject non-zero OP_CALL.aux for non-host calls; preserve hostId in arg2 for CALL_HOST
 * - R3-24: reject self/backward OP_WHILE_LOOP targets with LOWER_INVALID_JUMP_TARGET
 *
 * Zero throw/try/catch/unwrap/expect, zero default:, zero StringBuf, zero EReg.
 */
class VmAssertTest {
	static var passed:Int = 0;
	static var failures:Int = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (!cond) {
			failures++;
			Console.log("FAIL: " + label);
		} else {
			passed++;
		}
	}

	static function pushU32LE(buf:BytesBuffer, v:Int):Void {
		buf.addByte(v & 0xFF);
		buf.addByte((v >>> 8) & 0xFF);
		buf.addByte((v >>> 16) & 0xFF);
		buf.addByte((v >>> 24) & 0xFF);
	}

	static function makeSingleFnModule(fnIdx:Int, code:Bytes):BbcDecodedModule {
		var fn:BbcDecodedFn = {
			name: "f",
			fnIdx: fnIdx,
			paramCount: 0,
			localCount: 0,
			inoutMask: 0,
			code: code
		};
		return {
			formatVersion: 1,
			flags: 0,
			sectionCount: 0,
			sections: [],
			moduleNameIdx: 0,
			moduleName: "vm_assert_test",
			metaDecls: [],
			compilerSemanticsHash: "",
			typeVmConfigDigest: "",
			typeFns: [],
			strippedTypeFnCount: 0,
			executeTypeFns: false,
			exportedDataDigests: [],
			poolStrings: [],
			poolSigs: [],
			bodyConsts: [],
			functions: [fn],
			hasSmap: false,
			smapFile: null,
			smapEntryCount: 0,
			dataTableCount: 0,
			signatureHash: "",
			bodyHash: "",
			contentHash: ""
		};
	}

	static function expectErrCode<T>(res:Result<T, VmLowerError>, expected:VmLowerErrorCode, label:String):Void {
		switch (res) {
			case Ok(_):
				failures++;
				Console.log("NEG FAIL [UNEXPECTED OK]: " + label);
			case Err(e):
				if (e.code != expected) {
					failures++;
					Console.log(
						"NEG FAIL [WRONG CODE]: "
							+ label
							+ " expected="
							+ VmLower.errorCodeName(expected)
							+ " got="
							+ VmLower.errorCodeName(e.code)
							+ " msg="
							+ e.message
					);
				} else {
					passed++;
				}
		}
	}

	static function buildUnitCode():Bytes {
		var b = new BytesBuffer();
		b.addByte(BbcWriter.OP_CONST_UNIT);
		return b.getBytes();
	}

	static function buildCallCode(callKind:Int, argCount:Int, aux:Int):Bytes {
		var b = new BytesBuffer();
		b.addByte(BbcWriter.OP_CALL);
		b.addByte(callKind);
		pushU32LE(b, argCount);
		pushU32LE(b, aux);
		return b.getBytes();
	}

	static function buildWhileCode(prefixUnit:Bool, targetOffset:Int):Bytes {
		var b = new BytesBuffer();
		if (prefixUnit) {
			b.addByte(BbcWriter.OP_CONST_UNIT);
		}
		b.addByte(BbcWriter.OP_WHILE_LOOP);
		pushU32LE(b, targetOffset);
		return b.getBytes();
	}

	static function testFnIdxBounds():Void {
		var unitCode = buildUnitCode();

		var hugeRes:Result<FlatModule, VmLowerError> = VmLower.lowerModule(makeSingleFnModule(0x7FFFFFFF, unitCode));
		expectErrCode(hugeRes, LOWER_INVALID_COUNT, "R3-16 reject huge fnIdx 0x7FFFFFFF without OOM");

		var negRes:Result<FlatModule, VmLowerError> = VmLower.lowerModule(makeSingleFnModule(-1, unitCode));
		expectErrCode(negRes, LOWER_INVALID_COUNT, "R3-16 reject negative fnIdx -1");

		var okRes:Result<FlatModule, VmLowerError> = VmLower.lowerModule(makeSingleFnModule(0, unitCode));
		switch (okRes) {
			case Err(e):
				failures++;
				Console.log("FAIL valid fnIdx 0: " + e.message);
			case Ok(fm):
				assertTrue(fm.functions.length == 1, "R3-16 valid module has 1 function");
				assertTrue(fm.fnByIdx != null && fm.fnByIdx.length == 1 && fm.fnByIdx[0] != null, "R3-16 valid fnByIdx[0] populated");
		}
	}

	static function testCallAux():Void {
		var directBad:Result<FlatFunction, VmLowerError> = VmLower.lowerCode("f", 0, 0, 0, 0, buildCallCode(BbcWriter.CALL_DIRECT, 0, 1));
		expectErrCode(directBad, LOWER_INVALID_COUNT, "R3-17 reject CALL_DIRECT with aux=1");

		var indirectBad:Result<FlatFunction, VmLowerError> = VmLower.lowerCode("f", 0, 0, 0, 0, buildCallCode(BbcWriter.CALL_INDIRECT, 0, 7));
		expectErrCode(indirectBad, LOWER_INVALID_COUNT, "R3-17 reject CALL_INDIRECT with aux=7");

		var directOk:Result<FlatFunction, VmLowerError> = VmLower.lowerCode("f", 0, 0, 0, 0, buildCallCode(BbcWriter.CALL_DIRECT, 0, 0));
		switch (directOk) {
			case Err(e):
				failures++;
				Console.log("FAIL CALL_DIRECT aux=0: " + e.message);
			case Ok(ff):
				assertTrue(ff.arg2 != null && ff.arg2.length == 1 && ff.arg2[0] == 0, "R3-17 CALL_DIRECT aux=0 stored in arg2");
		}

		var hostOk:Result<FlatFunction, VmLowerError> = VmLower.lowerCode("f", 0, 0, 0, 0, buildCallCode(BbcWriter.CALL_HOST, 1, 42));
		switch (hostOk) {
			case Err(e):
				failures++;
				Console.log("FAIL CALL_HOST aux=42: " + e.message);
			case Ok(ff):
				assertTrue(ff.arg2 != null && ff.arg2.length == 1 && ff.arg2[0] == 42, "R3-17 CALL_HOST aux=42 preserved in arg2");
		}
	}

	static function testWhileLoopTarget():Void {
		var selfRes:Result<FlatFunction, VmLowerError> = VmLower.lowerCode("f", 0, 0, 0, 0, buildWhileCode(false, 0));
		expectErrCode(selfRes, LOWER_INVALID_JUMP_TARGET, "R3-24 reject OP_WHILE_LOOP targeting self");

		var backRes:Result<FlatFunction, VmLowerError> = VmLower.lowerCode("f", 0, 0, 0, 0, buildWhileCode(true, 0));
		expectErrCode(backRes, LOWER_INVALID_JUMP_TARGET, "R3-24 reject OP_WHILE_LOOP targeting backward instruction");

		var fwdCode = buildWhileCode(false, 5);
		var fwdRes:Result<FlatFunction, VmLowerError> = VmLower.lowerCode("f", 0, 0, 0, 0, fwdCode);
		switch (fwdRes) {
			case Err(e):
				failures++;
				Console.log("FAIL OP_WHILE_LOOP forward target: " + e.message);
			case Ok(ff):
				assertTrue(ff.ops.length == 1 && ff.arg0[0] == 1, "R3-24 OP_WHILE_LOOP forward target patched to end");
		}
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testFnIdxBounds();
		testCallAux();
		testWhileLoopTarget();
		Console.log("VmAssertTest: passed=" + passed + " failures=" + failures);
	}

	@:test("VmAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "VmAssertTest failures");
		Test.ok(passed > 0, "VmAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

package beep;

import haxe.io.Bytes;
import std.Console;
import std.Process;
import beep.BbcReader;
import beep.BbcWriter.BbcBodyConst;
import beep.BirToBbc;
import bir.BirMeta;
import bir.IrAst;
import bir.IrModule;
import bir.IrTypes;
import beep.VmExec.VmSliceTable;
import beep.VmExecDyn.VmDynVtableTable;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;

class VmExecDynTest {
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
			Console.log("FAIL: " + label + " (expected=" + expected + ", actual=" + actual + ")");
		}
	}

	static function checkEqStr(actual:String, expected:String, label:String):Void {
		if (actual == expected) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL: " + label + " (expected=" + expected + ", actual=" + actual + ")");
		}
	}

	static function defaultCfg():ValidatedVmMemoryConfig {
		return switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(e):
				check(false, "validateConfig: " + e.message);
				var def = VmMemory.defaultConfig();
				{
					config: def,
					pageShift: 16,
					pageMask: 65535,
					effectiveMaxPages: def.maxPages,
					effectiveMaxBytes: def.maxPages * 65536.0,
					isExtended64: false,
					maxCompactPageId: def.maxPages - 1
				};
		};
	}

	static function makeHeap():VmSlabHeap {
		return new VmSlabHeap(new VmPagedMemory(defaultCfg()));
	}

	static function makeMeter(fuel:Int = 10000):VmSandboxMeter {
		var cfg = VmSandboxMeter.defaultConfig(fuel);
		return switch (VmSandboxMeter.create(cfg)) {
			case Ok(m): m;
			case Err(_): new VmSandboxMeter(VmSandboxMeter.defaultConfig(fuel));
		};
	}

	static function makeStrConst(s:String):BbcBodyConst {
		return {
			kind: BbcWriter.CONST_STRING,
			data: Bytes.ofString(s)
		};
	}

	static function emitByte(buf:Array<Int>, b:Int):Void {
		buf.push(b & 0xFF);
	}

	static function emitU32LE(buf:Array<Int>, v:Int):Void {
		buf.push(v & 0xFF);
		buf.push((v >>> 8) & 0xFF);
		buf.push((v >>> 16) & 0xFF);
		buf.push((v >>> 24) & 0xFF);
	}

	static function toBytes(buf:Array<Int>):Bytes {
		var out = Bytes.alloc(buf.length);
		var i = 0;
		while (i < buf.length) {
			out.set(i, buf[i] & 0xFF);
			i = i + 1;
		}
		return out;
	}

	static function lowerFn(
		name:String,
		fnIdx:Int,
		paramCount:Int,
		localCount:Int,
		code:Array<Int>,
		bodyConsts:Null<Array<BbcBodyConst>> = null,
		poolStrings:Null<Array<String>> = null,
		inoutMask:Int = 0
	):Null<FlatFunction> {
		var res = VmLower.lowerCode(
			name,
			fnIdx,
			paramCount,
			localCount,
			inoutMask,
			toBytes(code),
			VmLower.DEFAULT_MAX_COMPILED_BYTES,
			bodyConsts,
			poolStrings
		);
		return switch (res) {
			case Ok(fn): fn;
			case Err(e):
				check(false, "lowerFn " + name + " failed: " + e.message);
				null;
		};
	}

	static function makeMod(fns:Array<FlatFunction>):FlatModule {
		var total = 0;
		var i = 0;
		while (i < fns.length) {
			total = total + fns[i].compiledBytes;
			i = i + 1;
		}
		return {
			moduleName: "dyn_test",
			functions: fns,
			totalCompiledBytes: total,
			maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
		};
	}

	static function testDynPolymorphicScalar():Void {
		// iface 0 method 0 (1 arg): concrete 0 adds arg; concrete 1 multiplies arg * 10 + self.
		var fn0Code:Array<Int> = [];
		emitByte(fn0Code, BbcWriter.OP_LOCAL_GET); emitU32LE(fn0Code, 0);
		emitByte(fn0Code, BbcWriter.OP_LOCAL_GET); emitU32LE(fn0Code, 1);
		emitByte(fn0Code, BbcWriter.OP_BINOP); emitByte(fn0Code, BbcWriter.BINOP_ADD);
		emitByte(fn0Code, BbcWriter.OP_RETURN_EXPR);

		var fn1Code:Array<Int> = [];
		emitByte(fn1Code, BbcWriter.OP_LOCAL_GET); emitU32LE(fn1Code, 0);
		emitByte(fn1Code, BbcWriter.OP_LOCAL_GET); emitU32LE(fn1Code, 1);
		emitByte(fn1Code, BbcWriter.OP_CONST_I32); emitU32LE(fn1Code, 10);
		emitByte(fn1Code, BbcWriter.OP_BINOP); emitByte(fn1Code, BbcWriter.BINOP_MUL);
		emitByte(fn1Code, BbcWriter.OP_BINOP); emitByte(fn1Code, BbcWriter.BINOP_ADD);
		emitByte(fn1Code, BbcWriter.OP_RETURN_EXPR);

		var mainCode:Array<Int> = [];
		// Call concrete 0: arg=7, self=35 -> 42
		emitByte(mainCode, BbcWriter.OP_CONST_I32); emitU32LE(mainCode, 7);
		emitByte(mainCode, BbcWriter.OP_CONST_I32); emitU32LE(mainCode, 35);
		emitByte(mainCode, BbcWriter.OP_CONST_I32); emitU32LE(mainCode, 0);
		emitByte(mainCode, BbcWriter.OP_DYN_BOX); emitU32LE(mainCode, 0);
		emitByte(mainCode, BbcWriter.OP_INTERFACE_CALL); emitU32LE(mainCode, 0); emitU32LE(mainCode, 0);
		// Call concrete 1: arg=4, self=2 -> 42
		emitByte(mainCode, BbcWriter.OP_CONST_I32); emitU32LE(mainCode, 4);
		emitByte(mainCode, BbcWriter.OP_CONST_I32); emitU32LE(mainCode, 2);
		emitByte(mainCode, BbcWriter.OP_CONST_I32); emitU32LE(mainCode, 1);
		emitByte(mainCode, BbcWriter.OP_DYN_BOX); emitU32LE(mainCode, 0);
		emitByte(mainCode, BbcWriter.OP_INTERFACE_CALL); emitU32LE(mainCode, 0); emitU32LE(mainCode, 0);
		emitByte(mainCode, BbcWriter.OP_BINOP); emitByte(mainCode, BbcWriter.BINOP_ADD);
		emitByte(mainCode, BbcWriter.OP_RETURN_EXPR);

		var fn0 = lowerFn("impl0_compute", 0, 2, 2, fn0Code);
		var fn1 = lowerFn("impl1_compute", 1, 2, 2, fn1Code);
		var mainFn = lowerFn("main", 2, 0, 0, mainCode);
		if (fn0 == null || fn1 == null || mainFn == null) {
			check(false, "testDynPolymorphicScalar lowering");
			return;
		}
		var mod = makeMod([fn0, fn1, mainFn]);
		var vtable = new VmDynVtableTable();
		vtable.register(0, 0, 0, 0, 1);
		vtable.register(0, 1, 0, 1, 1);

		var cfg = defaultCfg();
		var heap = makeHeap();
		var res = VmExec.execModuleEx(mod, 2, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, vtable);
		switch (res) {
			case Err(e):
				check(false, "testDynPolymorphicScalar exec: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 1, "dyn scalar stackTop");
				checkEqInt(r.slots.tags[0], VmMemory.TAG_I32, "dyn scalar tag");
				checkEqInt(r.slots.lo[0], 84, "dyn scalar result 42+42=84");
				checkEqInt(heap.liveObjects, 0, "dyn scalar zero RC leaks");
		}
	}

	static function testDynHeapChildRefAndZeroArg():Void {
		// Box an OBJ_STRING inside OBJ_DYN, dispatch 0-arg method returning 99.
		var fnStrCode:Array<Int> = [];
		emitByte(fnStrCode, BbcWriter.OP_LOCAL_GET); emitU32LE(fnStrCode, 0);
		emitByte(fnStrCode, BbcWriter.OP_DROP_LOCAL); emitU32LE(fnStrCode, 0);
		emitByte(fnStrCode, BbcWriter.OP_CONST_I32); emitU32LE(fnStrCode, 99);
		emitByte(fnStrCode, BbcWriter.OP_RETURN_EXPR);

		var consts:Array<BbcBodyConst> = [
			makeStrConst("hello-dyn")
		];
		var mainCode:Array<Int> = [];
		emitByte(mainCode, BbcWriter.OP_CONST_STRING); emitU32LE(mainCode, 0);
		emitByte(mainCode, BbcWriter.OP_CONST_I32); emitU32LE(mainCode, 5);
		emitByte(mainCode, BbcWriter.OP_DYN_BOX); emitU32LE(mainCode, 2);
		emitByte(mainCode, BbcWriter.OP_INTERFACE_CALL); emitU32LE(mainCode, 2); emitU32LE(mainCode, 3);
		emitByte(mainCode, BbcWriter.OP_RETURN_EXPR);

		var fnStr = lowerFn("str_method", 0, 1, 1, fnStrCode);
		var mainFn = lowerFn("main_str", 1, 0, 0, mainCode, consts);
		if (fnStr == null || mainFn == null) {
			check(false, "testDynHeapChildRefAndZeroArg lowering");
			return;
		}
		var mod = makeMod([fnStr, mainFn]);
		var vtable = new VmDynVtableTable();
		vtable.register(2, 5, 3, 0, 0);

		var cfg = defaultCfg();
		var heap = makeHeap();
		var res = VmExec.execModuleEx(mod, 1, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, vtable);
		switch (res) {
			case Err(e):
				check(false, "testDynHeapChildRef exec: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.lo[0], 99, "dyn heap string dispatch result");
				checkEqInt(heap.liveObjects, 0, "dyn heap string zero RC leaks");
		}
	}

	static function testDynNegativeCases():Void {
		var cfg = defaultCfg();

		// 1. Mismatched ifaceTypeIdx
		var mismatchCode:Array<Int> = [];
		emitByte(mismatchCode, BbcWriter.OP_CONST_I32); emitU32LE(mismatchCode, 10);
		emitByte(mismatchCode, BbcWriter.OP_CONST_I32); emitU32LE(mismatchCode, 0);
		emitByte(mismatchCode, BbcWriter.OP_DYN_BOX); emitU32LE(mismatchCode, 1);
		emitByte(mismatchCode, BbcWriter.OP_INTERFACE_CALL); emitU32LE(mismatchCode, 2); emitU32LE(mismatchCode, 0);
		var mismatchFn = lowerFn("mismatch", 0, 0, 0, mismatchCode);
		if (mismatchFn == null) {
			check(false, "mismatch lowering");
		} else {
			var heap = makeHeap();
			var res = VmExec.execModuleEx(makeMod([mismatchFn]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, new VmDynVtableTable());
			switch (res) {
				case Ok(_): check(false, "expected VM_EXEC_DYN_IFACE_MISMATCH");
				case Err(e):
					check(e.code == VM_EXEC_DYN_IFACE_MISMATCH, "dyn iface mismatch code");
					checkEqInt(heap.liveObjects, 0, "dyn iface mismatch zero leaks");
			}
		}

		// 2. Missing vtable method
		var missingCode:Array<Int> = [];
		emitByte(missingCode, BbcWriter.OP_CONST_I32); emitU32LE(missingCode, 10);
		emitByte(missingCode, BbcWriter.OP_CONST_I32); emitU32LE(missingCode, 0);
		emitByte(missingCode, BbcWriter.OP_DYN_BOX); emitU32LE(missingCode, 1);
		emitByte(missingCode, BbcWriter.OP_INTERFACE_CALL); emitU32LE(missingCode, 1); emitU32LE(missingCode, 9);
		var missingFn = lowerFn("missing", 0, 0, 0, missingCode);
		if (missingFn == null) {
			check(false, "missing lowering");
		} else {
			var heap = makeHeap();
			var res = VmExec.execModuleEx(makeMod([missingFn]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, new VmDynVtableTable());
			switch (res) {
				case Ok(_): check(false, "expected VM_EXEC_DYN_METHOD_NOT_FOUND");
				case Err(e):
					check(e.code == VM_EXEC_DYN_METHOD_NOT_FOUND, "dyn method not found code");
					checkEqInt(heap.liveObjects, 0, "dyn method not found zero leaks");
			}
		}

		// 3. No-L3-in-L2 rejection in dyn_box
		var heap3 = makeHeap();
		var slots3 = new VmL1Slots(64, cfg.config.pageSize);
		switch (slots3.pushArenaHandle(1, 1)) {
			case Err(me): check(false, "pushArenaHandle: " + me.message);
			case Ok(_):
		}
		switch (slots3.pushI32(0)) {
			case Err(me): check(false, "pushI32: " + me.message);
			case Ok(_):
		}
		switch (VmExecDyn.execDynBox(0, slots3, new VmSliceTable(), heap3, 0, 0, BbcWriter.OP_DYN_BOX)) {
			case Ok(_): check(false, "expected VM_EXEC_ARENA_IN_L2 for dyn_box");
			case Err(e):
				check(e.code == VM_EXEC_ARENA_IN_L2, "dyn_box L3-in-L2 code");
				checkEqInt(heap3.liveObjects, 0, "dyn_box L3-in-L2 zero leaks");
		}
	}

	static function testPanicBypassesFaultBoundary():Void {
		var cfg = defaultCfg();

		// Direct panic inside fault_boundary with L2 string reason
		var consts:Array<BbcBodyConst> = [
			makeStrConst("boom-fatal")
		];
		var code:Array<Int> = [];
		emitByte(code, BbcWriter.OP_FAULT_BOUNDARY); emitByte(code, BbcWriter.FAULT_ENTER);
		emitByte(code, BbcWriter.OP_CONST_STRING); emitU32LE(code, 0);
		emitByte(code, BbcWriter.OP_PANIC);
		emitByte(code, BbcWriter.OP_FAULT_BOUNDARY); emitByte(code, BbcWriter.FAULT_EXIT);
		emitByte(code, BbcWriter.OP_CONST_I32); emitU32LE(code, 777);
		emitByte(code, BbcWriter.OP_RETURN_EXPR);

		var fn = lowerFn("panic_in_fault", 0, 0, 0, code, consts);
		if (fn == null) {
			check(false, "panic_in_fault lowering");
		} else {
			var heap = makeHeap();
			var res = VmExec.execModuleEx(makeMod([fn]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
			switch (res) {
				case Ok(_): check(false, "panic inside fault_boundary must trap");
				case Err(e):
					check(e.code == VM_EXEC_PANIC, "panic trap code");
					checkEqStr(e.message, "boom-fatal", "panic reason string extracted");
					checkEqInt(heap.liveObjects, 0, "panic zero RC leaks");
			}
		}

		// Cross-frame panic inside callee called from within fault_boundary
		var calleeCode:Array<Int> = [];
		emitByte(calleeCode, BbcWriter.OP_CONST_STRING); emitU32LE(calleeCode, 0);
		emitByte(calleeCode, BbcWriter.OP_PANIC);

		var callerCode:Array<Int> = [];
		emitByte(callerCode, BbcWriter.OP_FAULT_BOUNDARY); emitByte(callerCode, BbcWriter.FAULT_ENTER);
		emitByte(callerCode, BbcWriter.OP_CONST_I32); emitU32LE(callerCode, 0);
		emitByte(callerCode, BbcWriter.OP_CALL); emitByte(callerCode, BbcWriter.CALL_DIRECT); emitU32LE(callerCode, 0); emitU32LE(callerCode, 0);
		emitByte(callerCode, BbcWriter.OP_FAULT_BOUNDARY); emitByte(callerCode, BbcWriter.FAULT_EXIT);
		emitByte(callerCode, BbcWriter.OP_CONST_I32); emitU32LE(callerCode, 888);
		emitByte(callerCode, BbcWriter.OP_RETURN_EXPR);

		var calleeFn = lowerFn("callee_panic", 0, 0, 0, calleeCode, consts);
		var callerFn = lowerFn("caller_fault", 1, 0, 0, callerCode);
		if (calleeFn == null || callerFn == null) {
			check(false, "cross-frame panic lowering");
		} else {
			var heap2 = makeHeap();
			var res2 = VmExec.execModuleEx(makeMod([calleeFn, callerFn]), 1, cfg, makeMeter(), heap2, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
			switch (res2) {
				case Ok(_): check(false, "cross-frame panic must trap");
				case Err(e):
					check(e.code == VM_EXEC_PANIC, "cross-frame panic trap code");
					checkEqInt(heap2.liveObjects, 0, "cross-frame panic zero RC leaks");
			}
		}
	}

	static function testLowerValidationAndAll46Opcodes():Void {
		// Lowering validation negatives
		var tDyn = Bytes.alloc(3);
		tDyn.set(0, BbcWriter.OP_DYN_BOX);
		switch (VmLower.lowerCode("f", 0, 0, 0, 0, tDyn, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check(false, "truncated dyn_box must fail");
			case Err(e): check(e.code == LOWER_TRUNCATED_OPCODE, "truncated dyn_box code");
		}

		var hiDyn = Bytes.alloc(5);
		hiDyn.set(0, BbcWriter.OP_DYN_BOX);
		hiDyn.set(4, 0x80);
		switch (VmLower.lowerCode("f", 0, 0, 0, 0, hiDyn, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check(false, "high-bit dyn_box must fail");
			case Err(e): check(e.code == LOWER_INVALID_COUNT, "high-bit dyn_box code");
		}

		var tIc = Bytes.alloc(5);
		tIc.set(0, BbcWriter.OP_INTERFACE_CALL);
		switch (VmLower.lowerCode("f", 0, 0, 0, 0, tIc, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check(false, "truncated interface_call must fail");
			case Err(e): check(e.code == LOWER_TRUNCATED_OPCODE, "truncated interface_call code");
		}

		var hiIc = Bytes.alloc(9);
		hiIc.set(0, BbcWriter.OP_INTERFACE_CALL);
		hiIc.set(8, 0x80);
		switch (VmLower.lowerCode("f", 0, 0, 0, 0, hiIc, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check(false, "high-bit interface_call methodIdx must fail");
			case Err(e): check(e.code == LOWER_INVALID_COUNT, "high-bit interface_call code");
		}

		// Verify all 46/46 canonical opcodes (0x01..0x2E) are supported by VmLower.
		var supportedCount = 0;
		var strConst:Array<BbcBodyConst> = [
			makeStrConst("s"),
			{ kind: BbcWriter.CONST_BYTES, data: Bytes.ofString("b") },
			{ kind: BbcWriter.CONST_DECIMAL128, data: Bytes.ofString("1.0") }
		];
		var pool:Array<String> = ["f"];
		var op = 0x01;
		while (op <= 0x2E) {
			var b:Array<Int> = [];
			emitByte(b, op);
			if (op == BbcWriter.OP_CONST_BOOL) {
				emitByte(b, 1);
			} else if (op == BbcWriter.OP_CONST_I32 || op == BbcWriter.OP_CONST_F32
				|| op == BbcWriter.OP_BLOCK || op == BbcWriter.OP_SWITCH_SCALAR
				|| op == BbcWriter.OP_LOCAL_GET || op == BbcWriter.OP_LOCAL_LET || op == BbcWriter.OP_LOCAL_SET
				|| op == BbcWriter.OP_OPTION_NONE || op == BbcWriter.OP_OPTION_SOME
				|| op == BbcWriter.OP_RESULT_OK || op == BbcWriter.OP_RESULT_ERR
				|| op == BbcWriter.OP_MATCH_VARIANT || op == BbcWriter.OP_DROP_LOCAL
				|| op == BbcWriter.OP_ENUM_NEW || op == BbcWriter.OP_TUPLE_GET
				|| op == BbcWriter.OP_MAP_NEW || op == BbcWriter.OP_DYN_BOX
				|| op == BbcWriter.OP_SLICE_VIEW || op == BbcWriter.OP_MOVE_LOCAL) {
				emitU32LE(b, 0);
			} else if (op == BbcWriter.OP_CONST_I64 || op == BbcWriter.OP_CONST_F64) {
				emitU32LE(b, 0); emitU32LE(b, 0);
			} else if (op == BbcWriter.OP_CONST_STRING) {
				emitU32LE(b, 0);
			} else if (op == BbcWriter.OP_CONST_BYTES) {
				emitU32LE(b, 1);
			} else if (op == BbcWriter.OP_CONST_DECIMAL128) {
				emitByte(b, BbcWriter.DEC128_TAG_POOL_STR); emitU32LE(b, 2);
			} else if (op == BbcWriter.OP_UNOP || op == BbcWriter.OP_BINOP || op == BbcWriter.OP_CAST_NUMERIC) {
				emitByte(b, 0);
			} else if (op == BbcWriter.OP_ARRAY_NEW) {
				emitByte(b, BbcWriter.COLL_ARRAY); emitU32LE(b, 0);
			} else if (op == BbcWriter.OP_FIELD_GET || op == BbcWriter.OP_FIELD_SET || op == BbcWriter.OP_INTERFACE_CALL) {
				emitU32LE(b, 0); emitU32LE(b, 0);
			} else if (op == BbcWriter.OP_RECORD_NEW || op == BbcWriter.OP_TUPLE_NEW) {
				emitU32LE(b, 0);
			} else if (op == BbcWriter.OP_CALL) {
				emitByte(b, BbcWriter.CALL_DIRECT); emitU32LE(b, 0); emitU32LE(b, 0);
			} else if (op == BbcWriter.OP_IF_EXPR) {
				emitByte(b, BbcWriter.IF_JUMP); emitU32LE(b, 6);
			} else if (op == BbcWriter.OP_WHILE_LOOP) {
				emitU32LE(b, 5);
			} else if (op == BbcWriter.OP_LAMBDA) {
				emitByte(b, BbcWriter.LAMBDA_FN_REF); emitU32LE(b, 0);
			} else if (op == BbcWriter.OP_FAULT_BOUNDARY) {
				emitByte(b, BbcWriter.FAULT_ENTER);
				emitByte(b, BbcWriter.OP_FAULT_BOUNDARY);
				emitByte(b, BbcWriter.FAULT_EXIT);
			} else if (op == BbcWriter.OP_BREAK || op == BbcWriter.OP_CONTINUE) {
				b = [];
				emitByte(b, BbcWriter.OP_WHILE_LOOP); emitU32LE(b, 10);
				emitByte(b, op); emitU32LE(b, 0);
			}
			var res = VmLower.lowerCode("cov", 0, 0, 1, 0, toBytes(b), VmLower.DEFAULT_MAX_COMPILED_BYTES, strConst, pool);
			switch (res) {
				case Ok(_): supportedCount = supportedCount + 1;
				case Err(e): check(false, "canonical opcode 0x" + StringTools.hex(op, 2) + " failed lowering: " + e.message);
			}
			op = op + 1;
		}
		checkEqInt(supportedCount, 46, "all 46/46 canonical opcodes lowered cleanly");
	}

	static function emitMultiArgDynCall(code:Array<Int>, ifaceTypeIdx:Int, callIfaceTypeIdx:Int, methodIdx:Int):Void {
		// arg0: L2 string const 0; arg1: L2 record { field0: i32 7 }
		emitByte(code, BbcWriter.OP_CONST_STRING); emitU32LE(code, 0);
		emitByte(code, BbcWriter.OP_CONST_I32); emitU32LE(code, 7);
		emitByte(code, BbcWriter.OP_RECORD_NEW); emitU32LE(code, 1); emitU32LE(code, 0);
		// receiver: L2 string const 1 boxed as OBJ_DYN
		emitByte(code, BbcWriter.OP_CONST_STRING); emitU32LE(code, 1);
		emitByte(code, BbcWriter.OP_CONST_I32); emitU32LE(code, 3);
		emitByte(code, BbcWriter.OP_DYN_BOX); emitU32LE(code, ifaceTypeIdx);
		emitByte(code, BbcWriter.OP_INTERFACE_CALL); emitU32LE(code, callIfaceTypeIdx); emitU32LE(code, methodIdx);
	}

	static function testDynMultiArgErrorPathsRcZeroLeak():Void {
		var cfg = defaultCfg();
		var consts:Array<BbcBodyConst> = [
			makeStrConst("arg-heap-string"),
			makeStrConst("recv-heap-string")
		];

		// 1. ifaceTypeIdx mismatch with 2 L2 heap args on stack
		var mismatchCode:Array<Int> = [];
		emitMultiArgDynCall(mismatchCode, 1, 2, 0);
		var mismatchFn = lowerFn("ma_mismatch", 0, 0, 0, mismatchCode, consts);
		if (mismatchFn == null) {
			check(false, "ma_mismatch lowering");
		} else {
			var heap = makeHeap();
			var res = VmExec.execModuleEx(makeMod([mismatchFn]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, new VmDynVtableTable());
			switch (res) {
				case Ok(_): check(false, "multi-arg iface mismatch must fail");
				case Err(e):
					check(e.code == VM_EXEC_DYN_IFACE_MISMATCH, "ma iface mismatch code");
					checkEqInt(heap.liveObjects, 0, "ma iface mismatch zero leaks");
			}
		}

		// 2. calleeFn missing (vtable points to fnIdx 99)
		var missingCode:Array<Int> = [];
		emitMultiArgDynCall(missingCode, 1, 1, 0);
		var missingFn = lowerFn("ma_missing_fn", 0, 0, 0, missingCode, consts);
		if (missingFn == null) {
			check(false, "ma_missing_fn lowering");
		} else {
			var vt = new VmDynVtableTable();
			vt.register(1, 3, 0, 99, 2);
			var heap = makeHeap();
			var res = VmExec.execModuleEx(makeMod([missingFn]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, vt);
			switch (res) {
				case Ok(_): check(false, "multi-arg missing calleeFn must fail");
				case Err(e):
					check(e.code == VM_EXEC_FN_NOT_FOUND, "ma missing calleeFn code");
					checkEqInt(heap.liveObjects, 0, "ma missing calleeFn zero leaks");
			}
		}

		// 3. callee localCount insufficient (1 + 2 = 3 > localCount 2)
		var smallCode:Array<Int> = [];
		emitByte(smallCode, BbcWriter.OP_CONST_I32); emitU32LE(smallCode, 0);
		emitByte(smallCode, BbcWriter.OP_RETURN_EXPR);
		var callerSmallCode:Array<Int> = [];
		emitMultiArgDynCall(callerSmallCode, 1, 1, 0);
		var smallCallee = lowerFn("small_callee", 1, 3, 2, smallCode);
		var callerSmall = lowerFn("ma_small_locals", 0, 0, 0, callerSmallCode, consts);
		if (smallCallee == null || callerSmall == null) {
			check(false, "ma_small_locals lowering");
		} else {
			var vt = new VmDynVtableTable();
			vt.register(1, 3, 0, 1, 2);
			var heap = makeHeap();
			var res = VmExec.execModuleEx(makeMod([callerSmall, smallCallee]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, vt);
			switch (res) {
				case Ok(_): check(false, "multi-arg small localCount must fail");
				case Err(e):
					check(e.code == VM_EXEC_TYPE_ERROR, "ma small localCount code");
					checkEqInt(heap.liveObjects, 0, "ma small localCount zero leaks");
			}
		}

		// 4. maxCallDepth exceeded (maxCallDepth = 1)
		var okCalleeCode:Array<Int> = [];
		emitByte(okCalleeCode, BbcWriter.OP_CONST_I32); emitU32LE(okCalleeCode, 1);
		emitByte(okCalleeCode, BbcWriter.OP_RETURN_EXPR);
		var callerDepthCode:Array<Int> = [];
		emitMultiArgDynCall(callerDepthCode, 1, 1, 0);
		var okCallee = lowerFn("ok_callee", 1, 3, 3, okCalleeCode);
		var callerDepth = lowerFn("ma_depth", 0, 0, 0, callerDepthCode, consts);
		if (okCallee == null || callerDepth == null) {
			check(false, "ma_depth lowering");
		} else {
			var vt = new VmDynVtableTable();
			vt.register(1, 3, 0, 1, 2);
			var heap = makeHeap();
			var res = VmExec.execModuleEx(makeMod([callerDepth, okCallee]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1, vt);
			switch (res) {
				case Ok(_): check(false, "multi-arg maxCallDepth must fail");
				case Err(e):
					check(e.code == VM_EXEC_STACK_OVERFLOW, "ma maxCallDepth code");
					checkEqInt(heap.liveObjects, 0, "ma maxCallDepth zero leaks");
			}
		}
	}

	static function testDynInoutAndSliceViewRejected():Void {
		var cfg = defaultCfg();
		var consts:Array<BbcBodyConst> = [
			makeStrConst("arg-inout-str"),
			makeStrConst("recv-inout-str")
		];

		// 1. calleeFn.inoutMask != 0 rejected with VM_EXEC_TYPE_ERROR and zero leaks
		var inoutCalleeCode:Array<Int> = [];
		emitByte(inoutCalleeCode, BbcWriter.OP_CONST_I32); emitU32LE(inoutCalleeCode, 1);
		emitByte(inoutCalleeCode, BbcWriter.OP_RETURN_EXPR);
		var callerInoutCode:Array<Int> = [];
		emitMultiArgDynCall(callerInoutCode, 1, 1, 0);
		var inoutCallee = lowerFn("inout_callee", 1, 3, 3, inoutCalleeCode, null, null, 1);
		var callerInout = lowerFn("caller_inout", 0, 0, 0, callerInoutCode, consts);
		if (inoutCallee == null || callerInout == null) {
			check(false, "inout test lowering");
		} else {
			var vt = new VmDynVtableTable();
			vt.register(1, 3, 0, 1, 2);
			var heap = makeHeap();
			var res = VmExec.execModuleEx(makeMod([callerInout, inoutCallee]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, vt);
			switch (res) {
				case Ok(_): check(false, "interface_call with inoutMask != 0 must fail");
				case Err(e):
					check(e.code == VM_EXEC_TYPE_ERROR, "interface_call inoutMask != 0 code");
					checkEqInt(heap.liveObjects, 0, "interface_call inoutMask != 0 zero leaks");
			}
		}

		// 2. TAG_SLICE_VIEW (heap-backed) passed to execDynBox rejected with VM_EXEC_ARENA_IN_L2 and zero leaks
		var heapSlice = makeHeap();
		var bufRef = switch (heapSlice.alloc(VmSlabHeap.OBJ_BYTES, 8, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				check(false, "alloc OBJ_BYTES: " + e.message);
				VmSlabHeap.NULL_HEAP_REF;
		};
		if (bufRef != VmSlabHeap.NULL_HEAP_REF) {
			var slices = new VmSliceTable();
			var viewId = slices.add({
				kind: VmLower.SLICE_KIND_HEAP_BYTES,
				backingId: bufRef,
				backingGen: 0,
				start: 0,
				len: 8,
				readOnly: true
			});
			var slots = new VmL1Slots(64, cfg.config.pageSize);
			switch (slots.pushSliceView(viewId, 8)) {
				case Err(me): check(false, "pushSliceView: " + me.message);
				case Ok(_):
			}
			switch (slots.pushI32(0)) {
				case Err(me): check(false, "pushI32 slice: " + me.message);
				case Ok(_):
			}
			switch (VmExecDyn.execDynBox(0, slots, slices, heapSlice, 0, 0, BbcWriter.OP_DYN_BOX)) {
				case Ok(_): check(false, "dyn_box must reject TAG_SLICE_VIEW");
				case Err(e):
					check(e.code == VM_EXEC_ARENA_IN_L2, "dyn_box slice view code");
					checkEqInt(heapSlice.liveObjects, 0, "dyn_box slice view zero leaks");
			}
		}
	}

	static function testDynInlineOptionBoxAndDispatch():Void {
		var cfg = defaultCfg();

		// Callee 0: check match_variant of self (returns 0 for None, 1 for Some)
		var fnTagCode:Array<Int> = [];
		emitByte(fnTagCode, BbcWriter.OP_LOCAL_GET); emitU32LE(fnTagCode, 0);
		emitByte(fnTagCode, BbcWriter.OP_MATCH_VARIANT); emitU32LE(fnTagCode, 0);
		emitByte(fnTagCode, BbcWriter.OP_RETURN_EXPR);

		// Callee 1: return inline Option.Some self directly to verify exact tag/hi/lo/f64 fidelity
		var fnUnwrapCode:Array<Int> = [];
		emitByte(fnUnwrapCode, BbcWriter.OP_LOCAL_GET); emitU32LE(fnUnwrapCode, 0);
		emitByte(fnUnwrapCode, BbcWriter.OP_RETURN_EXPR);

		// Main None: box Option.None, dispatch tag method -> 0
		var noneCode:Array<Int> = [];
		emitByte(noneCode, BbcWriter.OP_OPTION_NONE); emitU32LE(noneCode, 0);
		emitByte(noneCode, BbcWriter.OP_CONST_I32); emitU32LE(noneCode, 1);
		emitByte(noneCode, BbcWriter.OP_DYN_BOX); emitU32LE(noneCode, 7);
		emitByte(noneCode, BbcWriter.OP_INTERFACE_CALL); emitU32LE(noneCode, 7); emitU32LE(noneCode, 0);
		emitByte(noneCode, BbcWriter.OP_RETURN_EXPR);

		// Main Some I32: box Option.Some(42), dispatch unwrap -> I32 42
		var someI32Code:Array<Int> = [];
		emitByte(someI32Code, BbcWriter.OP_CONST_I32); emitU32LE(someI32Code, 42);
		emitByte(someI32Code, BbcWriter.OP_OPTION_SOME); emitU32LE(someI32Code, 0);
		emitByte(someI32Code, BbcWriter.OP_CONST_I32); emitU32LE(someI32Code, 1);
		emitByte(someI32Code, BbcWriter.OP_DYN_BOX); emitU32LE(someI32Code, 7);
		emitByte(someI32Code, BbcWriter.OP_INTERFACE_CALL); emitU32LE(someI32Code, 7); emitU32LE(someI32Code, 1);
		emitByte(someI32Code, BbcWriter.OP_RETURN_EXPR);

		// Main Some F32: box Option.Some(3.5f), dispatch unwrap -> F32 3.5
		var someF32Code:Array<Int> = [];
		var f32Bits = haxe.io.FPHelper.floatToI32(3.5);
		emitByte(someF32Code, BbcWriter.OP_CONST_F32); emitU32LE(someF32Code, f32Bits);
		emitByte(someF32Code, BbcWriter.OP_OPTION_SOME); emitU32LE(someF32Code, 0);
		emitByte(someF32Code, BbcWriter.OP_CONST_I32); emitU32LE(someF32Code, 1);
		emitByte(someF32Code, BbcWriter.OP_DYN_BOX); emitU32LE(someF32Code, 7);
		emitByte(someF32Code, BbcWriter.OP_INTERFACE_CALL); emitU32LE(someF32Code, 7); emitU32LE(someF32Code, 1);
		emitByte(someF32Code, BbcWriter.OP_RETURN_EXPR);

		var fnTag = lowerFn("opt_tag", 0, 1, 1, fnTagCode);
		var fnUnwrap = lowerFn("opt_unwrap", 1, 1, 1, fnUnwrapCode);
		var mainNone = lowerFn("main_none", 2, 0, 0, noneCode);
		var mainSomeI32 = lowerFn("main_some_i32", 3, 0, 0, someI32Code);
		var mainSomeF32 = lowerFn("main_some_f32", 4, 0, 0, someF32Code);
		if (fnTag == null || fnUnwrap == null || mainNone == null || mainSomeI32 == null || mainSomeF32 == null) {
			check(false, "inline option dyn lowering");
			return;
		}
		var mod = makeMod([fnTag, fnUnwrap, mainNone, mainSomeI32, mainSomeF32]);
		var vt = new VmDynVtableTable();
		vt.register(7, 1, 0, 0, 0);
		vt.register(7, 1, 1, 1, 0);

		var h1 = makeHeap();
		switch (VmExec.execModuleEx(mod, 2, cfg, makeMeter(), h1, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, vt)) {
			case Err(e): check(false, "dyn Option.None exec: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.tags[0], VmMemory.TAG_I32, "dyn Option.None tag");
				checkEqInt(r.slots.lo[0], 0, "dyn Option.None variant==0");
				checkEqInt(h1.liveObjects, 0, "dyn Option.None zero leaks");
		}

		var h2 = makeHeap();
		switch (VmExec.execModuleEx(mod, 3, cfg, makeMeter(), h2, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, vt)) {
			case Err(e): check(false, "dyn Option.Some(i32) exec: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.tags[0], VmMemory.TAG_OPTION_SOME, "dyn Option.Some(i32) outer tag");
				checkEqInt(r.slots.hi[0], VmMemory.TAG_I32, "dyn Option.Some(i32) inner tag");
				checkEqInt(r.slots.lo[0], 42, "dyn Option.Some(i32) value==42");
				checkEqInt(h2.liveObjects, 0, "dyn Option.Some(i32) zero leaks");
		}

		var h3 = makeHeap();
		switch (VmExec.execModuleEx(mod, 4, cfg, makeMeter(), h3, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, vt)) {
			case Err(e): check(false, "dyn Option.Some(f32) exec: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.tags[0], VmMemory.TAG_OPTION_SOME, "dyn Option.Some(f32) outer tag");
				checkEqInt(r.slots.hi[0], VmMemory.TAG_F32, "dyn Option.Some(f32) inner tag");
				check(haxe.io.FPHelper.i32ToFloat(r.slots.lo[0]) == 3.5, "dyn Option.Some(f32) value==3.5");
				checkEqInt(h3.liveObjects, 0, "dyn Option.Some(f32) zero leaks");
		}
	}

	static function testPanicNonStringSlotsAndNestedFaultBoundary():Void {
		var cfg = defaultCfg();

		// 1. TAG_I32
		var pI32:Array<Int> = [];
		emitByte(pI32, BbcWriter.OP_CONST_I32); emitU32LE(pI32, 123);
		emitByte(pI32, BbcWriter.OP_PANIC);

		// 2. TAG_UNIT
		var pUnit:Array<Int> = [];
		emitByte(pUnit, BbcWriter.OP_CONST_UNIT);
		emitByte(pUnit, BbcWriter.OP_PANIC);

		// 3. OBJ_RECORD
		var pRec:Array<Int> = [];
		emitByte(pRec, BbcWriter.OP_CONST_I32); emitU32LE(pRec, 55);
		emitByte(pRec, BbcWriter.OP_RECORD_NEW); emitU32LE(pRec, 1); emitU32LE(pRec, 0);
		emitByte(pRec, BbcWriter.OP_PANIC);

		// 4. TAG_OPTION_NONE
		var pNone:Array<Int> = [];
		emitByte(pNone, BbcWriter.OP_OPTION_NONE); emitU32LE(pNone, 0);
		emitByte(pNone, BbcWriter.OP_PANIC);

		// 5. TAG_OPTION_SOME
		var pSome:Array<Int> = [];
		emitByte(pSome, BbcWriter.OP_CONST_I32); emitU32LE(pSome, 7);
		emitByte(pSome, BbcWriter.OP_OPTION_SOME); emitU32LE(pSome, 0);
		emitByte(pSome, BbcWriter.OP_PANIC);

		// 6. Nested fault_boundary (2 layers) with OP_PANIC
		var pNested:Array<Int> = [];
		emitByte(pNested, BbcWriter.OP_FAULT_BOUNDARY); emitByte(pNested, BbcWriter.FAULT_ENTER);
		emitByte(pNested, BbcWriter.OP_FAULT_BOUNDARY); emitByte(pNested, BbcWriter.FAULT_ENTER);
		emitByte(pNested, BbcWriter.OP_CONST_STRING); emitU32LE(pNested, 0);
		emitByte(pNested, BbcWriter.OP_PANIC);
		emitByte(pNested, BbcWriter.OP_FAULT_BOUNDARY); emitByte(pNested, BbcWriter.FAULT_EXIT);
		emitByte(pNested, BbcWriter.OP_FAULT_BOUNDARY); emitByte(pNested, BbcWriter.FAULT_EXIT);

		var nestedConsts:Array<BbcBodyConst> = [makeStrConst("nested-panic")];
		var cases:Array<{ name:String, code:Array<Int>, consts:Null<Array<BbcBodyConst>>, expectSub:String }> = [
			{ name: "panic_i32", code: pI32, consts: null, expectSub: "" },
			{ name: "panic_unit", code: pUnit, consts: null, expectSub: "" },
			{ name: "panic_record", code: pRec, consts: null, expectSub: "" },
			{ name: "panic_opt_none", code: pNone, consts: null, expectSub: "" },
			{ name: "panic_opt_some", code: pSome, consts: null, expectSub: "" },
			{ name: "panic_nested_fb", code: pNested, consts: nestedConsts, expectSub: "nested-panic" }
		];

		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var fn = lowerFn(c.name, 0, 0, 0, c.code, c.consts);
			if (fn == null) {
				check(false, c.name + " lowering");
			} else {
				var heap = makeHeap();
				switch (VmExec.execModuleEx(makeMod([fn]), 0, cfg, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES)) {
					case Ok(_): check(false, c.name + " must trap");
					case Err(e):
						check(e.code == VM_EXEC_PANIC, c.name + " code");
						if (c.expectSub.length > 0) {
							checkEqStr(e.message, c.expectSub, c.name + " message");
						}
						checkEqInt(heap.liveObjects, 0, c.name + " zero leaks");
				}
			}
			ci = ci + 1;
		}

		// 7. TAG_ARENA_HANDLE directly via execFunctionEx
		var panicOnly = lowerFn("panic_only", 0, 0, 0, [BbcWriter.OP_PANIC]);
		if (panicOnly != null) {
			var hArena = makeHeap();
			var sArena = new VmL1Slots(64, cfg.config.pageSize);
			switch (sArena.pushArenaHandle(1, 1)) {
				case Err(me): check(false, "pushArenaHandle panic: " + me.message);
				case Ok(_):
					switch (VmExec.execFunctionEx(panicOnly, sArena, makeMeter(), hArena, null, null, null, null, VmMemory.MAX_FRAME_BYTES)) {
						case Ok(_): check(false, "panic_arena must trap");
						case Err(e):
							check(e.code == VM_EXEC_PANIC, "panic_arena code");
							checkEqInt(hArena.liveObjects, 0, "panic_arena zero leaks");
					}
			}

			// 8. TAG_SLICE_VIEW (heap-backed) directly via execFunctionEx
			var hSlice = makeHeap();
			var bufRef = switch (hSlice.alloc(VmSlabHeap.OBJ_BYTES, 4, 0, 0)) {
				case Ok(r): r;
				case Err(e):
					check(false, "alloc slice panic buf: " + e.message);
					VmSlabHeap.NULL_HEAP_REF;
			};
			if (bufRef != VmSlabHeap.NULL_HEAP_REF) {
				var slices = new VmSliceTable();
				var viewId = slices.add({
					kind: VmLower.SLICE_KIND_HEAP_BYTES,
					backingId: bufRef,
					backingGen: 0,
					start: 0,
					len: 4,
					readOnly: true
				});
				var sSlice = new VmL1Slots(64, cfg.config.pageSize);
				switch (sSlice.pushSliceView(viewId, 4)) {
					case Err(me): check(false, "pushSliceView panic: " + me.message);
					case Ok(_):
						switch (VmExec.execFunctionEx(panicOnly, sSlice, makeMeter(), hSlice, null, null, null, slices, VmMemory.MAX_FRAME_BYTES)) {
							case Ok(_): check(false, "panic_slice must trap");
							case Err(e):
								check(e.code == VM_EXEC_PANIC, "panic_slice code");
								checkEqInt(hSlice.liveObjects, 0, "panic_slice zero leaks");
						}
				}
			}
		}
	}

	static function testBirToBbcPanicEndToEnd():Void {
		var sp:IrSpan = { fileIdx: 0, start: 0, end: 0, line: 1, col: 1 };
		var intTy = IrType.TInt(32);
		var strTy = IrType.TString;
		var mkExpr = function(kind:IrExprKind, ty:IrType):IrExpr {
			return { kind: kind, ty: ty, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead };
		};
		var utf8Reason = "崩溃: boom-fatal";
		var panicExpr = mkExpr(
			IrExprKind.EMeta(
				{ name: BirMeta.PANIC, params: [] },
				mkExpr(IrExprKind.EConst(IrConst.ICString(utf8Reason)), strTy)
			),
			intTy
		);
		var mainFn:IrFunc = {
			args: [],
			retTy: intTy,
			body: mkExpr(IrExprKind.EBlock([
				mkExpr(IrExprKind.EMeta({ name: BirMeta.FAULT_BOUNDARY, params: [] }, panicExpr), intTy),
				mkExpr(IrExprKind.EReturn(mkExpr(IrExprKind.EConst(IrConst.ICInt(0)), intTy)), intTy)
			]), intTy),
			span: sp
		};
		var modDecl:IrClassDecl = {
			typeId: 1,
			fullName: "DynPanicE2E",
			pack: [],
			name: "DynPanicE2E",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RRTopLevel,
			capFlags: 0,
			classKind: IrClassKind.CKTopLevel,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [{
				name: "main",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: true,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: intTy,
				kind: IrFieldKind.IFKMethod(mainFn),
				init: null,
				declOrder: 0,
				span: sp
			}],
			declOrder: 0,
			span: sp
		};
		var irMod:IrModule = {
			name: "DynPanicE2E",
			fileIdx: 0,
			filePath: "DynPanicE2E.beep",
			imports: [],
			decls: [IrTypeDecl.IDClass(modDecl)],
			dataTables: [],
			span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [irMod],
			mainModule: "DynPanicE2E",
			mainType: "DynPanicE2E"
		};
		switch (BirToBbc.emit(prog)) {
			case Err(be):
				check(false, "panic e2e emit: " + be.code + ": " + be.message);
			case Ok(emitRes):
				switch (BbcReader.decode(emitRes.bytes)) {
					case Err(re):
						check(false, "panic e2e decode: " + re.code + ": " + re.message);
					case Ok(dec):
						switch (VmLower.lowerModule(dec, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
							case Err(le):
								check(false, "panic e2e lower: " + le.message);
							case Ok(fm):
								var heap = makeHeap();
								var slots = new VmL1Slots(64, defaultCfg().config.pageSize);
								switch (VmExec.execFunctionEx(fm.functions[0], slots, makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES)) {
									case Ok(_):
										check(false, "panic e2e must trap with VM_EXEC_PANIC");
									case Err(ee):
										check(ee.code == VM_EXEC_PANIC, "panic e2e trap code");
										checkEqStr(ee.message, utf8Reason, "panic e2e UTF-8 reason round-trip");
										checkEqInt(heap.liveObjects, 0, "panic e2e zero RC leaks");
								}
						}
				}
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testDynPolymorphicScalar();
		testDynHeapChildRefAndZeroArg();
		testDynNegativeCases();
		testPanicBypassesFaultBoundary();
		testLowerValidationAndAll46Opcodes();
		testDynMultiArgErrorPathsRcZeroLeak();
		testDynInoutAndSliceViewRejected();
		testDynInlineOptionBoxAndDispatch();
		testPanicNonStringSlotsAndNestedFaultBoundary();
		testBirToBbcPanicEndToEnd();
		Console.log("VmExecDynTest: passed=" + passed + " failed=" + failed);
	}

	@:test("VmExecDynTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmExecDynTest failures");
		Test.ok(passed > 0, "VmExecDynTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

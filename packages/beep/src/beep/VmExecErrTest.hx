package beep;

import haxe.io.Bytes;
import std.Console;
import std.Process;
import std.Result;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BbcWriter.BbcBodyConst;
import beep.BirToBbc;
import bir.BirMeta;
import bir.IrAst;
import bir.IrModule;
import bir.IrTypes;
import beep.VmArena;
import beep.VmArena.VmArenaTable;
import beep.VmExec;
import beep.VmExecEnumTupleMap;
import beep.VmExecCallFrame;
import beep.VmExecErr;
import beep.VmLower;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox;
import beep.VmSlabHeap;
import std.Test;

/**
 * Pure Boring tests for WU-36: Beep native Option/Result, match_variant,
 * and fault_boundary opcodes (0x1B-0x20).
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmExecErrTest {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function check(name:String, cond:Bool, detail:String = ""):Void {
		if (cond) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL: " + name + (detail.length > 0 ? " (" + detail + ")" : ""));
		}
	}

	static function emitU8(buf:Array<Int>, v:Int):Void {
		buf.push(v & 0xFF);
	}

	static function emitI32LE(buf:Array<Int>, v:Int):Void {
		buf.push(v & 0xFF);
		buf.push((v >>> 8) & 0xFF);
		buf.push((v >>> 16) & 0xFF);
		buf.push((v >>> 24) & 0xFF);
	}

	static function emitConstI32(buf:Array<Int>, v:Int):Void {
		emitU8(buf, BbcWriter.OP_CONST_I32);
		emitI32LE(buf, v);
	}

	static function emitConstI64(buf:Array<Int>, lo:Int, hi:Int):Void {
		emitU8(buf, BbcWriter.OP_CONST_I64);
		emitI32LE(buf, lo);
		emitI32LE(buf, hi);
	}

	static function emitConstStr(buf:Array<Int>, idx:Int):Void {
		emitU8(buf, BbcWriter.OP_CONST_STRING);
		emitI32LE(buf, idx);
	}

	static function emitLocalGet(buf:Array<Int>, slot:Int):Void {
		emitU8(buf, BbcWriter.OP_LOCAL_GET);
		emitI32LE(buf, slot);
	}

	static function emitLocalLet(buf:Array<Int>, slot:Int):Void {
		emitU8(buf, BbcWriter.OP_LOCAL_LET);
		emitI32LE(buf, slot);
	}

	static function emitMoveLocal(buf:Array<Int>, slot:Int):Void {
		emitU8(buf, BbcWriter.OP_MOVE_LOCAL);
		emitI32LE(buf, slot);
	}

	static function emitDropLocal(buf:Array<Int>, slot:Int):Void {
		emitU8(buf, BbcWriter.OP_DROP_LOCAL);
		emitI32LE(buf, slot);
	}

	static function emitOptionNone(buf:Array<Int>, typeIdx:Int = 0):Void {
		emitU8(buf, BbcWriter.OP_OPTION_NONE);
		emitI32LE(buf, typeIdx);
	}

	static function emitOptionSome(buf:Array<Int>, typeIdx:Int = 0):Void {
		emitU8(buf, BbcWriter.OP_OPTION_SOME);
		emitI32LE(buf, typeIdx);
	}

	static function emitResultOk(buf:Array<Int>, typeIdx:Int = 0):Void {
		emitU8(buf, BbcWriter.OP_RESULT_OK);
		emitI32LE(buf, typeIdx);
	}

	static function emitResultErr(buf:Array<Int>, originSpanIdx:Int):Void {
		emitU8(buf, BbcWriter.OP_RESULT_ERR);
		emitI32LE(buf, originSpanIdx);
	}

	static function emitMatchVariant(buf:Array<Int>, arg:Int):Void {
		emitU8(buf, BbcWriter.OP_MATCH_VARIANT);
		emitI32LE(buf, arg);
	}

	static function emitFaultBoundary(buf:Array<Int>, flag:Int):Void {
		emitU8(buf, BbcWriter.OP_FAULT_BOUNDARY);
		emitU8(buf, flag);
	}

	static function packMatch(expectedTag:Int, expectedArity:Int):Int {
		return ((expectedTag << 8) | (expectedArity & 0xFF)) + 1;
	}

	static function toBytes(arr:Array<Int>):Bytes {
		var b = Bytes.alloc(arr.length);
		var i = 0;
		while (i < arr.length) {
			b.set(i, arr[i] & 0xFF);
			i = i + 1;
		}
		return b;
	}

	static function makeStrConst(s:String):BbcBodyConst {
		return {
			kind: BbcWriter.CONST_STRING,
			data: Bytes.ofString(s)
		};
	}

	static function makeCfg():VmMemory.ValidatedVmMemoryConfig {
		var rawCfg = VmMemory.defaultConfig();
		return switch (VmMemory.validateConfig(rawCfg)) {
			case Ok(c): c;
			case Err(e):
				check("makeCfg.validateConfig", false, e.message);
				{
					config: rawCfg,
					pageShift: 16,
					pageMask: 65535,
					effectiveMaxPages: 16,
					effectiveMaxBytes: 1048576.0,
					isExtended64: false,
					maxCompactPageId: 15
				};
		};
	}

	static function makeMeter(fuel:Int = 10000):VmSandboxMeter {
		var cfg = VmSandboxMeter.defaultConfig(fuel);
		return switch (VmSandboxMeter.create(cfg)) {
			case Ok(m): m;
			case Err(_): new VmSandboxMeter(VmSandboxMeter.defaultConfig(fuel));
		};
	}

	static function makeHeap():VmSlabHeap {
		return new VmSlabHeap(new VmPagedMemory(makeCfg()));
	}

	static function lowerOrNull(name:String, fnIdx:Int, paramCount:Int, localCount:Int, code:Array<Int>, consts:Null<Array<BbcBodyConst>> = null):Null<FlatFunction> {
		return switch (VmLower.lowerCode(name, fnIdx, paramCount, localCount, 0, toBytes(code), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Ok(f): f;
			case Err(e):
				Console.log("LOWER ERR " + name + ": " + VmLower.errorCodeName(e.code) + " " + e.message);
				null;
		};
	}

	static function runSingle(
		code:Array<Int>,
		localCount:Int,
		consts:Null<Array<BbcBodyConst>>,
		heap:VmSlabHeap,
		meter:VmSandboxMeter
	):Result<VmExec.VmExecResult, VmExec.VmExecError> {
		var fn = switch (VmLower.lowerCode("test", 0, 0, localCount, 0, toBytes(code), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Err(le):
				return Err({
					code: VmExec.VmExecErrorCode.VM_EXEC_INVALID_OPCODE,
					message: "lower failed: " + VmLower.errorCodeName(le.code) + ": " + le.message,
					fnIdx: 0,
					pc: 0,
					opcode: le.opcode
				});
			case Ok(f): f;
		};
		var mod:FlatModule = {
			moduleName: "err_test",
			functions: [fn],
			totalCompiledBytes: fn.compiledBytes,
			maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
		};
		return VmExec.execModule(mod, 0, makeCfg(), meter, heap);
	}

	static function testOptionInlineAndHeap():Void {
		// 1. option_none is unboxed inline L1 slot with 0 heap allocations
		var h1 = makeHeap();
		var c1:Array<Int> = [];
		emitOptionNone(c1, 0);
		emitLocalLet(c1, 0);
		emitLocalGet(c1, 0);
		emitMoveLocal(c1, 0);
		emitMatchVariant(c1, 0);
		switch (runSingle(c1, 1, null, h1, makeMeter())) {
			case Err(e): check("option_none.run", false, e.message);
			case Ok(res):
				check("option_none.stackTop", res.slots.top == 2, "top=" + res.slots.top);
				check("option_none.slot0Tag", res.slots.tags[0] == VmMemory.TAG_OPTION_NONE);
				check("option_none.matchTag0", res.slots.tags[1] == VmMemory.TAG_I32 && res.slots.lo[1] == 0);
				check("option_none.zeroHeapAlloc", h1.getStats().liveObjects == 0, "live=" + h1.getStats().liveObjects);
		}

		// 2. option_some(i32) is unboxed inline L1 slot with 0 heap allocations
		var h2 = makeHeap();
		var c2:Array<Int> = [];
		emitConstI32(c2, 77);
		emitOptionSome(c2, 0);
		emitLocalLet(c2, 0);
		emitLocalGet(c2, 0);
		emitMatchVariant(c2, packMatch(VmExecErr.VARIANT_OPTION_SOME, 1));
		emitMoveLocal(c2, 0);
		emitMatchVariant(c2, 0);
		switch (runSingle(c2, 1, null, h2, makeMeter())) {
			case Err(e): check("option_some_inline.run", false, e.message);
			case Ok(res):
				check("option_some_inline.stackTop", res.slots.top == 2);
				check("option_some_inline.extractedVal", res.slots.tags[0] == VmMemory.TAG_I32 && res.slots.lo[0] == 77);
				check("option_some_inline.matchTag1", res.slots.tags[1] == VmMemory.TAG_I32 && res.slots.lo[1] == 1);
				check("option_some_inline.zeroHeapAlloc", h2.getStats().liveObjects == 0, "live=" + h2.getStats().liveObjects);
		}

		// 3. option_some(string) allocates OBJ_VARIANT and frees cleanly (liveObjects == 0)
		var h3 = makeHeap();
		var c3:Array<Int> = [];
		emitConstStr(c3, 0);
		emitOptionSome(c3, 0);
		emitMatchVariant(c3, packMatch(VmExecErr.VARIANT_OPTION_SOME, 1));
		emitLocalLet(c3, 0);
		emitDropLocal(c3, 0);
		switch (runSingle(c3, 1, [makeStrConst("hello")], h3, makeMeter())) {
			case Err(e): check("option_some_heap.run", false, e.message);
			case Ok(res):
				check("option_some_heap.stackTop", res.slots.top == 0);
				check("option_some_heap.liveObjects0", h3.getStats().liveObjects == 0, "live=" + h3.getStats().liveObjects);
		}

		// 4. option_some(i64) non-inline scalar frees cleanly
		var h4 = makeHeap();
		var c4:Array<Int> = [];
		emitConstI64(c4, 123, 0);
		emitOptionSome(c4, 0);
		emitMatchVariant(c4, packMatch(VmExecErr.VARIANT_OPTION_SOME, 1));
		switch (runSingle(c4, 0, null, h4, makeMeter())) {
			case Err(e): check("option_some_i64.run", false, e.message);
			case Ok(res):
				check("option_some_i64.val", res.slots.tags[0] == VmMemory.TAG_I64 && res.slots.lo[0] == 123);
				check("option_some_i64.liveObjects0", h4.getStats().liveObjects == 0, "live=" + h4.getStats().liveObjects);
		}
	}

	static function testResultAndOriginSpan():Void {
		// 1. result_ok(str) round-trip + zero leak
		var h1 = makeHeap();
		var c1:Array<Int> = [];
		emitConstStr(c1, 0);
		emitResultOk(c1, 0);
		emitLocalLet(c1, 0);
		emitLocalGet(c1, 0);
		emitMatchVariant(c1, 0);
		emitMoveLocal(c1, 0);
		emitMatchVariant(c1, packMatch(VmExecErr.VARIANT_RESULT_OK, 1));
		emitLocalLet(c1, 1);
		emitDropLocal(c1, 1);
		switch (runSingle(c1, 2, [makeStrConst("ok-val")], h1, makeMeter())) {
			case Err(e): check("result_ok.run", false, e.message);
			case Ok(res):
				check("result_ok.tag0", res.slots.tags[0] == VmMemory.TAG_I32 && res.slots.lo[0] == 0);
				check("result_ok.liveObjects0", h1.getStats().liveObjects == 0, "live=" + h1.getStats().liveObjects);
		}

		// 2. result_err(i32) preserves static SourceMapOriginSpan index = 42
		var h2 = makeHeap();
		var c2:Array<Int> = [];
		emitConstI32(c2, 99);
		emitResultErr(c2, 42);
		switch (runSingle(c2, 0, null, h2, makeMeter())) {
			case Err(e): check("result_err.run", false, e.message);
			case Ok(res):
				check("result_err.isHeapRef", res.slots.top == 1 && res.slots.tags[0] == VmMemory.TAG_HEAP_REF);
				var objRef = res.slots.lo[0];
				switch (VmExecEnumTupleMap.readEnumTag(objRef, h2)) {
					case Err(e): check("result_err.tag", false, e.message);
					case Ok(t): check("result_err.tagIs1", t == VmExecErr.VARIANT_RESULT_ERR);
				}
				switch (VmExecErr.readOriginSpanIdx(objRef, h2)) {
					case Err(e): check("result_err.originSpan", false, e.message);
					case Ok(spanIdx): check("result_err.originSpan42", spanIdx == 42, "got=" + spanIdx);
				}
				h2.decRef(objRef);
				check("result_err.liveObjects0", h2.getStats().liveObjects == 0, "live=" + h2.getStats().liveObjects);
		}
	}

	static function testNoL3InL2AndHeapRequired():Void {
		var heap = makeHeap();
		var meter = makeMeter();
		var cfg = makeCfg();
		var arena = new VmArenaTable(VmArena.defaultConfig(), heap);
		var arenaId = switch (arena.createArena()) {
			case Ok(id): id;
			case Err(e):
				check("arena.create", false, e.message);
				0;
		};
		var h = switch (arena.allocSlot(arenaId, VmMemory.TAG_I32, 7, 0)) {
			case Ok(handle): handle;
			case Err(e):
				check("arena.alloc", false, e.message);
				{ arenaId: 0, arenaGen: 0, index: 0, gen: 0 };
		};

		// option_some on L3 handle traps with VM_EXEC_ARENA_IN_L2
		var s1 = new VmL1Slots(8, cfg.config.pageSize);
		s1.pushArenaHandle(h.index, h.gen);
		switch (VmExecErr.execOptionSome(s1, 0, new VmExec.VmSliceTable(), heap, meter, 0, 0, BbcWriter.OP_OPTION_SOME)) {
			case Ok(_): check("option_some.noL3InL2", false, "expected error");
			case Err(e): check("option_some.noL3InL2", e.code == VM_EXEC_ARENA_IN_L2, VmExec.errorCodeName(e.code));
		}

		// result_ok on L3 handle traps with VM_EXEC_ARENA_IN_L2
		var s2 = new VmL1Slots(8, cfg.config.pageSize);
		s2.pushArenaHandle(h.index, h.gen);
		switch (VmExecErr.execResultCtor(false, 0, s2, 0, new VmExec.VmSliceTable(), heap, meter, 0, 0, BbcWriter.OP_RESULT_OK)) {
			case Ok(_): check("result_ok.noL3InL2", false, "expected error");
			case Err(e): check("result_ok.noL3InL2", e.code == VM_EXEC_ARENA_IN_L2, VmExec.errorCodeName(e.code));
		}

		// result_err with null heap traps with VM_EXEC_HEAP_REQUIRED
		var s3 = new VmL1Slots(8, cfg.config.pageSize);
		s3.pushI32(1);
		switch (VmExecErr.execResultCtor(true, 7, s3, 0, new VmExec.VmSliceTable(), null, meter, 0, 0, BbcWriter.OP_RESULT_ERR)) {
			case Ok(_): check("result_err.heapRequired", false, "expected error");
			case Err(e): check("result_err.heapRequired", e.code == VM_EXEC_HEAP_REQUIRED, VmExec.errorCodeName(e.code));
		}
		check("noL3.liveObjects0", heap.getStats().liveObjects == 0);
	}

	static function testMatchVariantNegativeAndBind():Void {
		// 1. Mismatched arity traps cleanly
		var c1:Array<Int> = [];
		emitConstI32(c1, 10);
		emitOptionSome(c1, 0);
		emitMatchVariant(c1, packMatch(VmExecErr.VARIANT_OPTION_SOME, 2));
		switch (runSingle(c1, 0, null, makeHeap(), makeMeter())) {
			case Ok(_): check("match.arityMismatch", false, "expected trap");
			case Err(e): check("match.arityMismatch", e.code == VM_EXEC_MATCH_ARITY_MISMATCH, VmExec.errorCodeName(e.code));
		}

		// 2. Mismatched tag traps cleanly
		var c2:Array<Int> = [];
		emitOptionNone(c2, 0);
		emitMatchVariant(c2, packMatch(VmExecErr.VARIANT_OPTION_SOME, 1));
		switch (runSingle(c2, 0, null, makeHeap(), makeMeter())) {
			case Ok(_): check("match.tagMismatch", false, "expected trap");
			case Err(e): check("match.tagMismatch", e.code == VM_EXEC_INVALID_ENUM_TAG, VmExec.errorCodeName(e.code));
		}

		// 3. Non-variant subject traps cleanly
		var c3:Array<Int> = [];
		emitConstI32(c3, 55);
		emitMatchVariant(c3, 0);
		switch (runSingle(c3, 0, null, makeHeap(), makeMeter())) {
			case Ok(_): check("match.typeError", false, "expected trap");
			case Err(e): check("match.typeError", e.code == VM_EXEC_TYPE_ERROR, VmExec.errorCodeName(e.code));
		}

		// 4. execMatchVariantBind binds payload and drops previous ref cleanly
		var heap4 = makeHeap();
		var cfg4 = makeCfg();
		var meter4 = makeMeter();
		var slices = new VmExec.VmSliceTable();
		var locals = new VmL1Slots(4, cfg4.config.pageSize);
		locals.pushUnit();
		locals.pushUnit();
		var prevRef = switch (heap4.alloc(VmSlabHeap.OBJ_STRING, 4, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				check("bind.allocPrev", false, e.message);
				0;
		};
		locals.tags[0] = VmMemory.TAG_HEAP_REF;
		locals.lo[0] = prevRef;
		var stack = new VmL1Slots(8, cfg4.config.pageSize);
		stack.pushI32(321);
		switch (VmExecErr.execResultCtor(false, 0, stack, 0, slices, heap4, meter4, 0, 0, BbcWriter.OP_RESULT_OK)) {
			case Err(e): check("bind.ctor", false, e.message);
			case Ok(_):
		}
		switch (VmExecErr.execMatchVariantBind(VmExecErr.VARIANT_RESULT_OK, [0], locals, stack, 0, slices, heap4, 0, 0, BbcWriter.OP_MATCH_VARIANT)) {
			case Err(e): check("bind.exec", false, e.message);
			case Ok(_):
				check("bind.slot0Val", locals.tags[0] == VmMemory.TAG_I32 && locals.lo[0] == 321);
				check("bind.prevRefReleased", heap4.getStats().liveObjects == 0, "live=" + heap4.getStats().liveObjects);
		}
	}

	static function testFaultBoundary():Void {
		// 1. Lowering rejects unclosed FAULT_ENTER and unmatched FAULT_EXIT
		var bad1:Array<Int> = [];
		emitFaultBoundary(bad1, BbcWriter.FAULT_ENTER);
		emitConstI32(bad1, 1);
		switch (VmLower.lowerCode("bad1", 0, 0, 0, 0, toBytes(bad1), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Ok(_): check("fault.lowerUnclosed", false, "expected error");
			case Err(e): check("fault.lowerUnclosed", e.code == LOWER_INVALID_FAULT_BOUNDARY, VmLower.errorCodeName(e.code));
		}

		var bad2:Array<Int> = [];
		emitFaultBoundary(bad2, BbcWriter.FAULT_EXIT);
		switch (VmLower.lowerCode("bad2", 0, 0, 0, 0, toBytes(bad2), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Ok(_): check("fault.lowerUnmatched", false, "expected error");
			case Err(e): check("fault.lowerUnmatched", e.code == LOWER_INVALID_FAULT_BOUNDARY, VmLower.errorCodeName(e.code));
		}

		var bad3:Array<Int> = [];
		emitFaultBoundary(bad3, 3);
		switch (VmLower.lowerCode("bad3", 0, 0, 0, 0, toBytes(bad3), VmLower.DEFAULT_MAX_COMPILED_BYTES, null)) {
			case Ok(_): check("fault.lowerInvalidFlag", false, "expected error");
			case Err(e): check("fault.lowerInvalidFlag", e.code == LOWER_INVALID_FAULT_BOUNDARY, VmLower.errorCodeName(e.code));
		}

		// 2. Recoverable div-by-zero routed to handler after FAULT_EXIT
		var c1:Array<Int> = [];
		emitFaultBoundary(c1, BbcWriter.FAULT_ENTER);
		emitConstI32(c1, 10);
		emitConstI32(c1, 0);
		emitU8(c1, BbcWriter.OP_BINOP);
		emitU8(c1, BbcWriter.BINOP_DIV);
		emitFaultBoundary(c1, BbcWriter.FAULT_EXIT);
		// Handler starts here: add 100 to fault code (2 -> 102)
		emitConstI32(c1, 100);
		emitU8(c1, BbcWriter.OP_BINOP);
		emitU8(c1, BbcWriter.BINOP_ADD);
		switch (runSingle(c1, 0, null, makeHeap(), makeMeter())) {
			case Err(e): check("fault.divByZeroCaught", false, e.message);
			case Ok(res):
				check("fault.divByZeroHandlerVal", res.slots.top == 1 && res.slots.tags[0] == VmMemory.TAG_I32 && res.slots.lo[0] == 102, "lo=" + res.slots.lo[0]);
		}

		// 3. Cross-frame recoverable fault unwinds callee and frees callee locals (liveObjects == 0)
		var h2 = makeHeap();
		var calleeCode:Array<Int> = [];
		emitConstStr(calleeCode, 0);
		emitLocalLet(calleeCode, 0);
		emitConstI32(calleeCode, 7);
		emitConstI32(calleeCode, 0);
		emitU8(calleeCode, BbcWriter.OP_BINOP);
		emitU8(calleeCode, BbcWriter.BINOP_DIV);
		emitU8(calleeCode, BbcWriter.OP_RETURN_EXPR);

		var callerCode:Array<Int> = [];
		emitFaultBoundary(callerCode, BbcWriter.FAULT_ENTER);
		emitConstI32(callerCode, 1);
		emitU8(callerCode, BbcWriter.OP_CALL);
		emitU8(callerCode, BbcWriter.CALL_DIRECT);
		emitI32LE(callerCode, 0);
		emitI32LE(callerCode, 0);
		emitFaultBoundary(callerCode, BbcWriter.FAULT_EXIT);

		var consts = [makeStrConst("callee-local-str")];
		var fnCaller = lowerOrNull("caller", 0, 0, 0, callerCode, consts);
		var fnCallee = lowerOrNull("callee", 1, 0, 1, calleeCode, consts);
		if (fnCaller != null && fnCallee != null) {
			var mod:FlatModule = {
				moduleName: "fault_cross",
				functions: [fnCaller, fnCallee],
				totalCompiledBytes: fnCaller.compiledBytes + fnCallee.compiledBytes,
				maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
			};
			switch (VmExec.execModule(mod, 0, makeCfg(), makeMeter(), h2)) {
				case Err(e): check("fault.crossFrameCaught", false, e.message);
				case Ok(res):
					check("fault.crossFrameCode", res.slots.top == 1 && res.slots.lo[0] == VmExecErr.FAULT_CODE_DIV_BY_ZERO);
					check("fault.crossFrameLiveObjects0", h2.getStats().liveObjects == 0, "live=" + h2.getStats().liveObjects);
			}
		} else {
			check("fault.crossFrameLower", false);
		}

		// 4. Recoverable fuel exhaustion routes to handler
		var c3:Array<Int> = [];
		emitFaultBoundary(c3, BbcWriter.FAULT_ENTER);
		emitConstI32(c3, 1);
		emitConstI32(c3, 2);
		emitConstI32(c3, 3);
		emitFaultBoundary(c3, BbcWriter.FAULT_EXIT);
		switch (runSingle(c3, 0, null, makeHeap(), makeMeter(3))) {
			case Err(e): check("fault.fuelCaught", false, e.message);
			case Ok(res):
				check("fault.fuelCode", res.slots.top == 1 && res.slots.lo[0] == VmExecErr.FAULT_CODE_FUEL_EXHAUSTED);
		}

		// 5. Panic and structural traps are NEVER recoverable
		check("fault.panicNeverRecoverable", !VmExecErr.isRecoverableFault(VM_EXEC_PANIC));
		check("fault.arenaInL2NeverRecoverable", !VmExecErr.isRecoverableFault(VM_EXEC_ARENA_IN_L2));
		check("fault.typeErrNeverRecoverable", !VmExecErr.isRecoverableFault(VM_EXEC_TYPE_ERROR));
	}

	static function testBirToBbcEndToEnd():Void {
		var sp:IrSpan = { fileIdx: 0, start: 0, end: 0, line: 1, col: 1 };
		var intTy = IrType.TInt(32);
		var mkExpr = function(kind:IrExprKind):IrExpr {
			return { kind: kind, ty: intTy, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead };
		};
		var optNoneCall = mkExpr(
			IrExprKind.ECall(
				mkExpr(IrExprKind.EField(mkExpr(IrExprKind.EConst(IrConst.ICString("Option"))), "None", false)),
				[]
			)
		);
		var mainFn:IrFunc = {
			args: [],
			retTy: intTy,
			body: mkExpr(IrExprKind.EBlock([
				mkExpr(IrExprKind.EMeta({ name: BirMeta.FAULT_BOUNDARY, params: [] }, optNoneCall)),
				mkExpr(IrExprKind.EMeta({ name: BirMeta.MATCH_VARIANT, params: ["Option", "None", "0"] }, mkExpr(IrExprKind.EEnumIndex(optNoneCall)))),
				mkExpr(IrExprKind.EReturn(mkExpr(IrExprKind.EConst(IrConst.ICInt(0)))))
			])),
			span: sp
		};
		var modDecl:IrClassDecl = {
			typeId: 1,
			fullName: "ErrE2E",
			pack: [],
			name: "ErrE2E",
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
		var optEnumDecl:IrEnumDecl = {
			typeId: 2,
			fullName: "Option",
			pack: [],
			name: "Option",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [{
				name: "None",
				index: 0,
				args: [],
				ty: IrType.TEnum("Option", []),
				declOrder: 0,
				span: sp
			}],
			declOrder: 1,
			span: sp
		};
		var irMod:IrModule = {
			name: "ErrE2E",
			fileIdx: 0,
			filePath: "ErrE2E.beep",
			imports: [],
			decls: [IrTypeDecl.IDClass(modDecl), IrTypeDecl.IDEnum(optEnumDecl)],
			dataTables: [],
			span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [irMod],
			mainModule: "ErrE2E",
			mainType: "ErrE2E"
		};
		switch (BirToBbc.emit(prog)) {
			case Err(be):
				check("e2e.emit", false, be.code + ": " + be.message);
			case Ok(emitRes):
				switch (BbcReader.decode(emitRes.bytes)) {
					case Err(re):
						check("e2e.decode", false, re.code + ": " + re.message);
					case Ok(dec):
						switch (VmLower.lowerModule(dec, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
							case Err(le):
								check("e2e.lower", false, VmLower.errorCodeName(le.code) + ": " + le.message);
							case Ok(fm):
								var heap = makeHeap();
								switch (VmExec.execModule(fm, 0, makeCfg(), makeMeter(), heap)) {
									case Err(ee):
										check("e2e.exec", false, VmExec.errorCodeName(ee.code) + ": " + ee.message);
									case Ok(res):
										check(
											"e2e.ok",
											res.slots.top == 3
												&& res.slots.tags[0] == VmMemory.TAG_OPTION_NONE
												&& res.slots.tags[1] == VmMemory.TAG_I32
												&& res.slots.lo[1] == 0
												&& res.slots.tags[2] == VmMemory.TAG_I32
												&& res.slots.lo[2] == 0,
											"top=" + res.slots.top
										);
										check("e2e.liveObjects0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
								}
						}
				}
		}
	}

	static function emitU32LE(buf:Array<Int>, v:Int):Void {
		emitI32LE(buf, v);
	}

	static function emitConstBool(buf:Array<Int>, v:Bool):Void {
		emitU8(buf, BbcWriter.OP_CONST_BOOL);
		emitU8(buf, v ? 1 : 0);
	}

	static function emitConstUnit(buf:Array<Int>):Void {
		emitU8(buf, BbcWriter.OP_CONST_UNIT);
	}

	static function emitConstF32(buf:Array<Int>, bits:Int):Void {
		emitU8(buf, BbcWriter.OP_CONST_F32);
		emitI32LE(buf, bits);
	}

	static function emitBinop(buf:Array<Int>, kind:Int):Void {
		emitU8(buf, BbcWriter.OP_BINOP);
		emitU8(buf, kind);
	}

	static function patchI32LE(buf:Array<Int>, pos:Int, v:Int):Void {
		buf[pos] = v & 0xFF;
		buf[pos + 1] = (v >>> 8) & 0xFF;
		buf[pos + 2] = (v >>> 16) & 0xFF;
		buf[pos + 3] = (v >>> 24) & 0xFF;
	}

	static function testOptionAggregateRoundTrip():Void {
		var heap = makeHeap();

		// 1. record_new / field_get round-trip for None, Some(i32), Some(f32), Some(bool), Some(unit)
		var rc:Array<Int> = [];
		emitOptionNone(rc);
		emitConstI32(rc, 42);
		emitOptionSome(rc);
		emitConstF32(rc, 0x3FC00000); // 1.5f
		emitOptionSome(rc);
		emitConstBool(rc, true);
		emitOptionSome(rc);
		emitConstUnit(rc);
		emitOptionSome(rc);
		emitU8(rc, BbcWriter.OP_RECORD_NEW);
		emitI32LE(rc, 5);
		var fi = 0;
		while (fi < 5) {
			emitI32LE(rc, fi);
			fi = fi + 1;
		}
		emitLocalLet(rc, 0);
		var gf = 0;
		while (gf < 5) {
			emitLocalGet(rc, 0);
			emitU8(rc, BbcWriter.OP_FIELD_GET);
			emitI32LE(rc, gf);
			emitI32LE(rc, 0);
			gf = gf + 1;
		}
		emitDropLocal(rc, 0);
		switch (runSingle(rc, 1, null, heap, makeMeter())) {
			case Err(e): check("opt.rec.ok", false, e.message);
			case Ok(res):
				check("opt.rec.none", res.slots.tags[0] == VmMemory.TAG_OPTION_NONE, "tag=" + res.slots.tags[0]);
				check("opt.rec.i32", res.slots.tags[1] == VmMemory.TAG_OPTION_SOME && res.slots.hi[1] == VmMemory.TAG_I32 && res.slots.lo[1] == 42);
				check("opt.rec.f32", res.slots.tags[2] == VmMemory.TAG_OPTION_SOME && res.slots.hi[2] == VmMemory.TAG_F32 && res.slots.lo[2] == 0x3FC00000);
				check("opt.rec.bool", res.slots.tags[3] == VmMemory.TAG_OPTION_SOME && res.slots.hi[3] == VmMemory.TAG_BOOL && res.slots.lo[3] == 1);
				check("opt.rec.unit", res.slots.tags[4] == VmMemory.TAG_OPTION_SOME && res.slots.hi[4] == VmMemory.TAG_UNIT);
				check("opt.rec.live0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
		}

		// 2. array_new / index_get round-trip
		var ac:Array<Int> = [];
		emitOptionNone(ac);
		emitConstI32(ac, 99);
		emitOptionSome(ac);
		emitU8(ac, BbcWriter.OP_ARRAY_NEW);
		emitU8(ac, 0);
		emitI32LE(ac, 2);
		emitLocalLet(ac, 0);
		emitLocalGet(ac, 0);
		emitConstI32(ac, 0);
		emitU8(ac, BbcWriter.OP_INDEX_GET);
		emitLocalGet(ac, 0);
		emitConstI32(ac, 1);
		emitU8(ac, BbcWriter.OP_INDEX_GET);
		emitDropLocal(ac, 0);
		switch (runSingle(ac, 1, null, heap, makeMeter())) {
			case Err(e): check("opt.arr.ok", false, e.message);
			case Ok(res):
				check("opt.arr.none", res.slots.tags[0] == VmMemory.TAG_OPTION_NONE, "tag=" + res.slots.tags[0]);
				check("opt.arr.some", res.slots.tags[1] == VmMemory.TAG_OPTION_SOME && res.slots.hi[1] == VmMemory.TAG_I32 && res.slots.lo[1] == 99);
				check("opt.arr.live0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
		}

		// 3. tuple_new / tuple_get round-trip
		var tc:Array<Int> = [];
		emitOptionNone(tc);
		emitConstF32(tc, 0x40000000); // 2.0f
		emitOptionSome(tc);
		emitU8(tc, BbcWriter.OP_TUPLE_NEW);
		emitI32LE(tc, 2);
		emitI32LE(tc, 0);
		emitI32LE(tc, 1);
		emitLocalLet(tc, 0);
		emitLocalGet(tc, 0);
		emitU8(tc, BbcWriter.OP_TUPLE_GET);
		emitI32LE(tc, 0);
		emitLocalGet(tc, 0);
		emitU8(tc, BbcWriter.OP_TUPLE_GET);
		emitI32LE(tc, 1);
		emitDropLocal(tc, 0);
		switch (runSingle(tc, 1, null, heap, makeMeter())) {
			case Err(e): check("opt.tup.ok", false, e.message);
			case Ok(res):
				check("opt.tup.none", res.slots.tags[0] == VmMemory.TAG_OPTION_NONE, "tag=" + res.slots.tags[0]);
				check("opt.tup.some", res.slots.tags[1] == VmMemory.TAG_OPTION_SOME && res.slots.hi[1] == VmMemory.TAG_F32 && res.slots.lo[1] == 0x40000000);
				check("opt.tup.live0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
		}

		// 4. enum_new / match_variant extraction round-trip
		var ec:Array<Int> = [];
		emitOptionNone(ec);
		emitConstI32(ec, 55);
		emitOptionSome(ec);
		emitU8(ec, BbcWriter.OP_ENUM_NEW);
		emitI32LE(ec, (2 << 16) | 3); // variantTag=3, argCount=2
		emitMatchVariant(ec, packMatch(3, 2));
		switch (runSingle(ec, 0, null, heap, makeMeter())) {
			case Err(e): check("opt.enum.ok", false, e.message);
			case Ok(res):
				check("opt.enum.none", res.slots.tags[0] == VmMemory.TAG_OPTION_NONE, "tag=" + res.slots.tags[0]);
				check("opt.enum.some", res.slots.tags[1] == VmMemory.TAG_OPTION_SOME && res.slots.hi[1] == VmMemory.TAG_I32 && res.slots.lo[1] == 55);
				check("opt.enum.live0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
		}

		// 5. map_new / mapGet value round-trip (value is inline Option)
		var mc:Array<Int> = [];
		emitConstI32(mc, 1);
		emitOptionNone(mc);
		emitConstI32(mc, 2);
		emitConstI32(mc, 77);
		emitOptionSome(mc);
		emitU8(mc, BbcWriter.OP_MAP_NEW);
		emitI32LE(mc, 2);
		switch (runSingle(mc, 0, null, heap, makeMeter())) {
			case Err(e): check("opt.mapval.ok", false, e.message);
			case Ok(res):
				var mapRef = res.slots.lo[0];
				var k1 = { tag: VmMemory.TAG_I32, lo: 1, hi: 0, f64: 0.0 };
				var k2 = { tag: VmMemory.TAG_I32, lo: 2, hi: 0, f64: 0.0 };
				switch (VmExecEnumTupleMap.mapLookup(mapRef, k1, VmExecEnumTupleMap.defaultSipKey(), heap)) {
					case Ok(v1): check("opt.mapval.none", v1 != null && v1.tag == VmMemory.TAG_OPTION_NONE);
					case Err(e): check("opt.mapval.none", false, e.message);
				}
				switch (VmExecEnumTupleMap.mapLookup(mapRef, k2, VmExecEnumTupleMap.defaultSipKey(), heap)) {
					case Ok(v2): check("opt.mapval.some", v2 != null && v2.tag == VmMemory.TAG_OPTION_SOME && v2.hi == VmMemory.TAG_I32 && v2.lo == 77);
					case Err(e): check("opt.mapval.some", false, e.message);
				}
				heap.decRef(mapRef);
				check("opt.mapval.live0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
		}
	}

	static function testOptionEqAndMapKey():Void {
		var heap = makeHeap();

		// 1. BINOP_EQ / BINOP_NE for inline Option
		var eqc:Array<Int> = [];
		emitOptionNone(eqc);
		emitOptionNone(eqc);
		emitBinop(eqc, BbcWriter.BINOP_EQ); // true

		emitOptionNone(eqc);
		emitConstI32(eqc, 0);
		emitOptionSome(eqc);
		emitBinop(eqc, BbcWriter.BINOP_NE); // true

		emitConstI32(eqc, 7);
		emitOptionSome(eqc);
		emitConstI32(eqc, 7);
		emitOptionSome(eqc);
		emitBinop(eqc, BbcWriter.BINOP_EQ); // true

		emitConstI32(eqc, 7);
		emitOptionSome(eqc);
		emitConstI32(eqc, 8);
		emitOptionSome(eqc);
		emitBinop(eqc, BbcWriter.BINOP_NE); // true

		emitConstF32(eqc, 0x80000000); // -0.0f
		emitOptionSome(eqc);
		emitConstF32(eqc, 0x00000000); // +0.0f
		emitOptionSome(eqc);
		emitBinop(eqc, BbcWriter.BINOP_EQ); // true

		emitConstF32(eqc, 0x7FC00000); // NaN
		emitOptionSome(eqc);
		emitConstF32(eqc, 0x7FC00000); // NaN
		emitOptionSome(eqc);
		emitBinop(eqc, BbcWriter.BINOP_EQ); // false

		switch (runSingle(eqc, 0, null, heap, makeMeter())) {
			case Err(e): check("opt.eq.ok", false, e.message);
			case Ok(res):
				check("opt.eq.noneEqNone", res.slots.tags[0] == VmMemory.TAG_BOOL && res.slots.lo[0] == 1);
				check("opt.eq.noneNeSome0", res.slots.tags[1] == VmMemory.TAG_BOOL && res.slots.lo[1] == 1);
				check("opt.eq.some7Eq7", res.slots.tags[2] == VmMemory.TAG_BOOL && res.slots.lo[2] == 1);
				check("opt.eq.some7Ne8", res.slots.tags[3] == VmMemory.TAG_BOOL && res.slots.lo[3] == 1);
				check("opt.eq.someNegZeroEqPosZero", res.slots.tags[4] == VmMemory.TAG_BOOL && res.slots.lo[4] == 1);
				check("opt.eq.someNanEqNanFalse", res.slots.tags[5] == VmMemory.TAG_BOOL && res.slots.lo[5] == 0);
		}

		// 2. map_new with inline Option keys (deduplicating Some(-0.0f) and Some(+0.0f))
		var mkc:Array<Int> = [];
		emitOptionNone(mkc);
		emitConstI32(mkc, 10);
		emitConstI32(mkc, 7);
		emitOptionSome(mkc);
		emitConstI32(mkc, 20);
		emitConstF32(mkc, 0x80000000); // -0.0f
		emitOptionSome(mkc);
		emitConstI32(mkc, 30);
		emitConstF32(mkc, 0x00000000); // +0.0f (overwrites -0.0f)
		emitOptionSome(mkc);
		emitConstI32(mkc, 31);
		emitU8(mkc, BbcWriter.OP_MAP_NEW);
		emitI32LE(mkc, 4);
		switch (runSingle(mkc, 0, null, heap, makeMeter())) {
			case Err(e): check("opt.mapkey.ok", false, e.message);
			case Ok(res):
				var mapRef = res.slots.lo[0];
				var keyNone = { tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 };
				var keySome7 = { tag: VmMemory.TAG_OPTION_SOME, lo: 7, hi: VmMemory.TAG_I32, f64: 0.0 };
				var keySomePos0 = { tag: VmMemory.TAG_OPTION_SOME, lo: 0, hi: VmMemory.TAG_F32, f64: 0.0 };
				var keySome8 = { tag: VmMemory.TAG_OPTION_SOME, lo: 8, hi: VmMemory.TAG_I32, f64: 0.0 };
				switch (VmExecEnumTupleMap.mapLookup(mapRef, keyNone, VmExecEnumTupleMap.defaultSipKey(), heap)) {
					case Ok(v): check("opt.mapkey.none", v != null && v.lo == 10);
					case Err(e): check("opt.mapkey.none", false, e.message);
				}
				switch (VmExecEnumTupleMap.mapLookup(mapRef, keySome7, VmExecEnumTupleMap.defaultSipKey(), heap)) {
					case Ok(v): check("opt.mapkey.some7", v != null && v.lo == 20);
					case Err(e): check("opt.mapkey.some7", false, e.message);
				}
				switch (VmExecEnumTupleMap.mapLookup(mapRef, keySomePos0, VmExecEnumTupleMap.defaultSipKey(), heap)) {
					case Ok(v): check("opt.mapkey.dedupZero", v != null && v.lo == 31);
					case Err(e): check("opt.mapkey.dedupZero", false, e.message);
				}
				switch (VmExecEnumTupleMap.mapLookup(mapRef, keySome8, VmExecEnumTupleMap.defaultSipKey(), heap)) {
					case Ok(v): check("opt.mapkey.missing", v == null);
					case Err(e): check("opt.mapkey.missing", false, e.message);
				}
				heap.decRef(mapRef);
				check("opt.mapkey.live0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
		}
	}

	static function testFaultBoundaryControlFlowAndTailCall():Void {
		var heap = makeHeap();

		// 1. OP_BREAK exits loop-inner fault_boundary -> subsequent div-by-zero is NOT caught
		var bc:Array<Int> = [];
		var bLoopStart = bc.length;
		emitConstBool(bc, true);
		emitU8(bc, BbcWriter.OP_WHILE_LOOP);
		var bExitPos = bc.length;
		emitI32LE(bc, 0);
		emitFaultBoundary(bc, BbcWriter.FAULT_ENTER);
		emitU8(bc, BbcWriter.OP_BREAK);
		emitI32LE(bc, 0);
		emitFaultBoundary(bc, BbcWriter.FAULT_EXIT);
		emitU8(bc, BbcWriter.OP_IF_EXPR);
		emitU8(bc, BbcWriter.IF_JUMP);
		emitI32LE(bc, bLoopStart);
		var bAfterLoop = bc.length;
		patchI32LE(bc, bExitPos, bAfterLoop);
		emitConstI32(bc, 1);
		emitConstI32(bc, 0);
		emitBinop(bc, BbcWriter.BINOP_DIV);
		switch (runSingle(bc, 0, null, heap, makeMeter())) {
			case Ok(_): check("fault.breakPopsStale", false, "expected uncaught div-by-zero");
			case Err(e): check("fault.breakPopsStale", e.code == VM_EXEC_DIV_BY_ZERO, VmExec.errorCodeName(e.code));
		}
		check("fault.breakLive0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);

		// 2. OP_CONTINUE exits loop-inner fault_boundary -> subsequent div-by-zero after loop exits is NOT caught
		var cc:Array<Int> = [];
		emitConstBool(cc, true);
		emitLocalLet(cc, 0);
		var cLoopStart = cc.length;
		emitLocalGet(cc, 0);
		emitU8(cc, BbcWriter.OP_WHILE_LOOP);
		var cExitPos = cc.length;
		emitI32LE(cc, 0);
		emitConstBool(cc, false);
		emitLocalLet(cc, 0);
		emitFaultBoundary(cc, BbcWriter.FAULT_ENTER);
		emitU8(cc, BbcWriter.OP_CONTINUE);
		emitI32LE(cc, 0);
		emitFaultBoundary(cc, BbcWriter.FAULT_EXIT);
		emitU8(cc, BbcWriter.OP_IF_EXPR);
		emitU8(cc, BbcWriter.IF_JUMP);
		emitI32LE(cc, cLoopStart);
		var cAfterLoop = cc.length;
		patchI32LE(cc, cExitPos, cAfterLoop);
		emitConstI32(cc, 1);
		emitConstI32(cc, 0);
		emitBinop(cc, BbcWriter.BINOP_DIV);
		switch (runSingle(cc, 1, null, heap, makeMeter())) {
			case Ok(_): check("fault.continuePopsStale", false, "expected uncaught div-by-zero");
			case Err(e): check("fault.continuePopsStale", e.code == VM_EXEC_DIV_BY_ZERO, VmExec.errorCodeName(e.code));
		}
		check("fault.continueStaleLive0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);

		// 3. OP_CONTINUE exhausting fuel inside fault_boundary IS caught
		var fc:Array<Int> = [];
		emitFaultBoundary(fc, BbcWriter.FAULT_ENTER);
		var fLoopStart = fc.length;
		emitConstBool(fc, true);
		emitU8(fc, BbcWriter.OP_WHILE_LOOP);
		var fExitPos = fc.length;
		emitI32LE(fc, 0);
		emitU8(fc, BbcWriter.OP_CONTINUE);
		emitI32LE(fc, 0);
		emitU8(fc, BbcWriter.OP_IF_EXPR);
		emitU8(fc, BbcWriter.IF_JUMP);
		emitI32LE(fc, fLoopStart);
		var fAfterLoop = fc.length;
		patchI32LE(fc, fExitPos, fAfterLoop);
		emitFaultBoundary(fc, BbcWriter.FAULT_EXIT);
		switch (runSingle(fc, 0, null, heap, makeMeter(10))) {
			case Err(e): check("fault.continueFuelCaught", false, e.message);
			case Ok(res):
				check("fault.continueFuelCode", res.slots.top == 1 && res.slots.lo[0] == VmExecErr.FAULT_CODE_FUEL_EXHAUSTED);
		}
		check("fault.continueFuelLive0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);

		// 4. CALL_TAIL inside fault_boundary where callee triggers div-by-zero IS caught
		var callerTailErr:Array<Int> = [];
		emitFaultBoundary(callerTailErr, BbcWriter.FAULT_ENTER);
		emitConstI32(callerTailErr, 1);
		emitU8(callerTailErr, BbcWriter.OP_CALL);
		emitU8(callerTailErr, BbcWriter.CALL_TAIL);
		emitI32LE(callerTailErr, 0);
		emitI32LE(callerTailErr, 0);
		emitFaultBoundary(callerTailErr, BbcWriter.FAULT_EXIT);

		var calleeDivZero:Array<Int> = [];
		emitConstI32(calleeDivZero, 9);
		emitConstI32(calleeDivZero, 0);
		emitBinop(calleeDivZero, BbcWriter.BINOP_DIV);
		emitU8(calleeDivZero, BbcWriter.OP_RETURN_EXPR);

		var fCallerTailErr = lowerOrNull("callerTailErr", 0, 0, 0, callerTailErr);
		var fCalleeDivZero = lowerOrNull("calleeDivZero", 1, 0, 0, calleeDivZero);
		if (fCallerTailErr != null && fCalleeDivZero != null) {
			var modTailErr:FlatModule = {
				moduleName: "fault_tail_err",
				functions: [fCallerTailErr, fCalleeDivZero],
				totalCompiledBytes: fCallerTailErr.compiledBytes + fCalleeDivZero.compiledBytes,
				maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
			};
			switch (VmExec.execModule(modTailErr, 0, makeCfg(), makeMeter(), heap)) {
				case Err(e): check("fault.tailDivCaught", false, e.message);
				case Ok(res):
					check("fault.tailDivCode", res.slots.top == 1 && res.slots.lo[0] == VmExecErr.FAULT_CODE_DIV_BY_ZERO);
			}
			check("fault.tailDivLive0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
		} else {
			check("fault.tailDivLower", false);
		}

		// 5. CALL_TAIL inside fault_boundary returning normally executes FAULT_EXIT cleanly
		var callerTailOk:Array<Int> = [];
		emitFaultBoundary(callerTailOk, BbcWriter.FAULT_ENTER);
		emitConstI32(callerTailOk, 1);
		emitU8(callerTailOk, BbcWriter.OP_CALL);
		emitU8(callerTailOk, BbcWriter.CALL_TAIL);
		emitI32LE(callerTailOk, 0);
		emitI32LE(callerTailOk, 0);
		emitFaultBoundary(callerTailOk, BbcWriter.FAULT_EXIT);

		var calleeOk:Array<Int> = [];
		emitConstI32(calleeOk, 123);
		emitU8(calleeOk, BbcWriter.OP_RETURN_EXPR);

		var fCallerTailOk = lowerOrNull("callerTailOk", 0, 0, 0, callerTailOk);
		var fCalleeOk = lowerOrNull("calleeOk", 1, 0, 0, calleeOk);
		if (fCallerTailOk != null && fCalleeOk != null) {
			var modTailOk:FlatModule = {
				moduleName: "fault_tail_ok",
				functions: [fCallerTailOk, fCalleeOk],
				totalCompiledBytes: fCallerTailOk.compiledBytes + fCalleeOk.compiledBytes,
				maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
			};
			switch (VmExec.execModule(modTailOk, 0, makeCfg(), makeMeter(), heap)) {
				case Err(e): check("fault.tailOk", false, e.message);
				case Ok(res):
					check("fault.tailOkVal", res.slots.top == 1 && res.slots.tags[0] == VmMemory.TAG_I32 && res.slots.lo[0] == 123);
			}
			check("fault.tailOkLive0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
		} else {
			check("fault.tailOkLower", false);
		}
	}

	static function testBirToBbcFaultBoundaryCatch():Void {
		var sp:IrSpan = { fileIdx: 0, start: 0, end: 0, line: 1, col: 1 };
		var intTy = IrType.TInt(32);
		var mkExpr = function(kind:IrExprKind):IrExpr {
			return { kind: kind, ty: intTy, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead };
		};
		var divByZero = mkExpr(
			IrExprKind.EBinOp(
				IrBinOp.BODiv,
				mkExpr(IrExprKind.EConst(IrConst.ICInt(10))),
				mkExpr(IrExprKind.EConst(IrConst.ICInt(0)))
			)
		);
		var mainFn:IrFunc = {
			args: [],
			retTy: intTy,
			body: mkExpr(IrExprKind.EMeta({ name: BirMeta.FAULT_BOUNDARY, params: [] }, divByZero)),
			span: sp
		};
		var modDecl:IrClassDecl = {
			typeId: 1,
			fullName: "ErrCatchE2E",
			pack: [],
			name: "ErrCatchE2E",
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
			name: "ErrCatchE2E",
			fileIdx: 0,
			filePath: "ErrCatchE2E.beep",
			imports: [],
			decls: [IrTypeDecl.IDClass(modDecl)],
			dataTables: [],
			span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [irMod],
			mainModule: "ErrCatchE2E",
			mainType: "ErrCatchE2E"
		};
		switch (BirToBbc.emit(prog)) {
			case Err(be):
				check("e2eCatch.emit", false, be.code + ": " + be.message);
			case Ok(emitRes):
				switch (BbcReader.decode(emitRes.bytes)) {
					case Err(re):
						check("e2eCatch.decode", false, re.code + ": " + re.message);
					case Ok(dec):
						switch (VmLower.lowerModule(dec, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
							case Err(le):
								check("e2eCatch.lower", false, VmLower.errorCodeName(le.code) + ": " + le.message);
							case Ok(fm):
								var heap = makeHeap();
								switch (VmExec.execModule(fm, 0, makeCfg(), makeMeter(), heap)) {
									case Err(ee):
										check("e2eCatch.exec", false, VmExec.errorCodeName(ee.code) + ": " + ee.message);
									case Ok(res):
										check(
											"e2eCatch.caught",
											res.slots.top == 1
												&& res.slots.tags[0] == VmMemory.TAG_I32
												&& res.slots.lo[0] == VmExecErr.FAULT_CODE_DIV_BY_ZERO,
											"top=" + res.slots.top + " lo=" + res.slots.lo[0]
										);
										check("e2eCatch.live0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
								}
						}
				}
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testOptionInlineAndHeap();
		testResultAndOriginSpan();
		testNoL3InL2AndHeapRequired();
		testMatchVariantNegativeAndBind();
		testFaultBoundary();
		testBirToBbcEndToEnd();
		testOptionAggregateRoundTrip();
		testOptionEqAndMapKey();
		testFaultBoundaryControlFlowAndTailCall();
		testBirToBbcFaultBoundaryCatch();
		Console.log("VmExecErrTest: passed=" + passed + " failed=" + failed);
	}

	@:test("VmExecErrTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmExecErrTest failures");
		Test.ok(passed > 0, "VmExecErrTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

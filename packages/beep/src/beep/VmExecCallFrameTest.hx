package beep;

import haxe.ds.IntMap;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.FPHelper;
import std.Console;
import std.Process;
import std.Result;
import beep.VmExec.VmSliceTable;
import beep.VmExecCallFrame.VmHostFn;
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;

/**
 * Pure Boring test suite for Control Flow & Call Opcodes Part 1 (0x15-0x1A):
 *   call (direct/indirect/host/tail + inout), block, if_expr, while_loop,
 *   switch_scalar, return_expr.
 */
class VmExecCallFrameTest {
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
			Console.log("FAIL: " + label + " (expected " + expected + ", got " + actual + ")");
		}
	}

	static function makeValidatedCfg():VmMemory.ValidatedVmMemoryConfig {
		var cfg = VmMemory.defaultConfig();
		var validated = switch (VmMemory.validateConfig(cfg)) {
			case Ok(v): v;
			case Err(e):
				Console.log("FATAL: config invalid: " + e.message);
				Process.exit(1);
				null;
		};
		if (validated == null) {
			Console.log("FATAL: config null");
			Process.exit(1);
			return {
				config: cfg,
				pageShift: 16,
				pageMask: 65535,
				effectiveMaxPages: cfg.maxPages,
				effectiveMaxBytes: cfg.maxPages * cfg.pageSize,
				isExtended64: false,
				maxCompactPageId: 65535
			};
		}
		return validated;
	}

	static function makeHeap():VmSlabHeap {
		return new VmSlabHeap(new VmPagedMemory(makeValidatedCfg()));
	}

	static function allocTestString(heap:VmSlabHeap, s:String):Result<Int, VmSlabHeap.SlabError> {
		var raw = Bytes.ofString(s);
		var refRes = heap.alloc(VmSlabHeap.OBJ_STRING, 4 + raw.length);
		var ref = switch (refRes) {
			case Ok(r): r;
			case Err(e): return Err(e);
		};
		var hdr = Bytes.alloc(4);
		hdr.set(0, raw.length & 0xFF);
		hdr.set(1, (raw.length >>> 8) & 0xFF);
		hdr.set(2, (raw.length >>> 16) & 0xFF);
		hdr.set(3, (raw.length >>> 24) & 0xFF);
		switch (heap.writePayloadBytes(ref, 0, hdr, 0, hdr.length)) {
			case Err(e): heap.decRef(ref); return Err(e);
			case Ok(_):
		}
		if (raw.length > 0) {
			switch (heap.writePayloadBytes(ref, 4, raw, 0, raw.length)) {
				case Err(e): heap.decRef(ref); return Err(e);
				case Ok(_):
			}
		}
		return Ok(ref);
	}

	static function makeMeter(fuel:Int = 100000):VmSandboxMeter {
		var cfg = VmSandboxMeter.defaultConfig(fuel);
		return switch (VmSandboxMeter.create(cfg)) {
			case Ok(m): m;
			case Err(_): new VmSandboxMeter(cfg);
		};
	}

	static function pushU32LE(buf:BytesBuffer, v:Int):Void {
		buf.addByte(v & 0xFF);
		buf.addByte((v >>> 8) & 0xFF);
		buf.addByte((v >>> 16) & 0xFF);
		buf.addByte((v >>> 24) & 0xFF);
	}

	static function pushI64LE(buf:BytesBuffer, lo:Int, hi:Int):Void {
		pushU32LE(buf, lo);
		pushU32LE(buf, hi);
	}

	static function emitConstI32(buf:BytesBuffer, v:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_I32);
		pushU32LE(buf, v);
	}

	static function emitConstBool(buf:BytesBuffer, v:Bool):Void {
		buf.addByte(BbcWriter.OP_CONST_BOOL);
		buf.addByte(v ? 1 : 0);
	}

	static function emitConstF64(buf:BytesBuffer, v:Float):Void {
		buf.addByte(BbcWriter.OP_CONST_F64);
		var bits = FPHelper.doubleToI64(v);
		pushI64LE(buf, bits.low, bits.high);
	}

	static function emitLocalGet(buf:BytesBuffer, slot:Int):Void {
		buf.addByte(BbcWriter.OP_LOCAL_GET);
		pushU32LE(buf, slot);
	}

	static function emitLocalSet(buf:BytesBuffer, slot:Int):Void {
		buf.addByte(BbcWriter.OP_LOCAL_SET);
		pushU32LE(buf, slot);
	}

	static function emitBinop(buf:BytesBuffer, kind:Int):Void {
		buf.addByte(BbcWriter.OP_BINOP);
		buf.addByte(kind);
	}

	static function emitCall(buf:BytesBuffer, callKind:Int, argCount:Int, aux:Int = 0):Void {
		buf.addByte(BbcWriter.OP_CALL);
		buf.addByte(callKind);
		pushU32LE(buf, argCount);
		pushU32LE(buf, aux);
	}

	static function emitIfExpr(buf:BytesBuffer, branchKind:Int, targetByteOff:Int):Void {
		buf.addByte(BbcWriter.OP_IF_EXPR);
		buf.addByte(branchKind);
		pushU32LE(buf, targetByteOff);
	}

	static function emitWhileLoop(buf:BytesBuffer, targetByteOff:Int):Void {
		buf.addByte(BbcWriter.OP_WHILE_LOOP);
		pushU32LE(buf, targetByteOff);
	}

	static function emitSwitchScalar(buf:BytesBuffer, targetByteOff:Int):Void {
		buf.addByte(BbcWriter.OP_SWITCH_SCALAR);
		pushU32LE(buf, targetByteOff);
	}

	static function emitBlock(buf:BytesBuffer, stmtCount:Int):Void {
		buf.addByte(BbcWriter.OP_BLOCK);
		pushU32LE(buf, stmtCount);
	}

	static function lowerFnOrFail(name:String, fnIdx:Int, paramCount:Int, localCount:Int, inoutMask:Int, code:Bytes, label:String):Null<FlatFunction> {
		var res = VmLower.lowerCode(name, fnIdx, paramCount, localCount, inoutMask, code, VmLower.DEFAULT_MAX_COMPILED_BYTES);
		return switch (res) {
			case Ok(f): f;
			case Err(e):
				check(false, label + " lower failed: " + e.message);
				null;
		};
	}

	static function wrapModule(name:String, fns:Array<FlatFunction>):FlatModule {
		var total = 0;
		var i = 0;
		while (i < fns.length) {
			total = total + fns[i].compiledBytes;
			i = i + 1;
		}
		return {
			moduleName: name,
			functions: fns,
			totalCompiledBytes: total,
			maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
		};
	}

	static function testBlockAndIfExpr():Void {
		// block; if (cond) then 42 else 99; return
		var b = new BytesBuffer();
		emitBlock(b, 2);           // 0..4
		emitConstBool(b, false);   // 5..6
		emitIfExpr(b, BbcWriter.IF_BRANCH_FALSE, 24); // 7..12 -> jumps to offset 24 (else)
		emitConstI32(b, 42);       // 13..17
		emitIfExpr(b, BbcWriter.IF_JUMP, 29);         // 18..23 -> jumps to offset 29 (return)
		emitConstI32(b, 99);       // 24..28
		b.addByte(BbcWriter.OP_RETURN_EXPR);          // 29

		var fn = lowerFnOrFail("if_false", 0, 0, 0, 0, b.getBytes(), "if_false");
		if (fn == null) return;
		var mod = wrapModule("m_if", [fn]);
		var res = VmExec.execModuleEx(mod, 0, makeValidatedCfg(), makeMeter(), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res) {
			case Err(e): check(false, "if_false exec failed: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 1, "if_false stack top == 1");
				checkEqInt(r.slots.lo[0], 99, "if_false took else branch == 99");
		}

		// Test IF_BRANCH_TRUE taken -> 77
		var b2 = new BytesBuffer();
		emitConstBool(b2, true);   // 0..1
		emitIfExpr(b2, BbcWriter.IF_BRANCH_TRUE, 19); // 2..7 -> jumps to offset 19
		emitConstI32(b2, 11);      // 8..12
		emitIfExpr(b2, BbcWriter.IF_JUMP, 24);        // 13..18
		emitConstI32(b2, 77);      // 19..23
		b2.addByte(BbcWriter.OP_RETURN_EXPR);         // 24

		var fn2 = lowerFnOrFail("if_true", 0, 0, 0, 0, b2.getBytes(), "if_true");
		if (fn2 == null) return;
		var mod2 = wrapModule("m_if2", [fn2]);
		var res2 = VmExec.execModuleEx(mod2, 0, makeValidatedCfg(), makeMeter(), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res2) {
			case Err(e): check(false, "if_true exec failed: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 1, "if_true stack top == 1");
				checkEqInt(r.slots.lo[0], 77, "if_true took then branch == 77");
		}
	}

	static function testWhileLoop():Void {
		// local 0 = i = 1, local 1 = sum = 0
		// while (i <= 5) { sum += i; i += 1; } return sum (15)
		var loopBuf = new BytesBuffer();
		emitConstI32(loopBuf, 1);         // 0 (5B)
		emitLocalSet(loopBuf, 0);         // 5 (5B)
		emitConstI32(loopBuf, 0);         // 10 (5B)
		emitLocalSet(loopBuf, 1);         // 15 (5B)
		var hdrOff = 20;
		emitLocalGet(loopBuf, 0);         // 20 (5B)
		emitConstI32(loopBuf, 5);         // 25 (5B)
		emitBinop(loopBuf, BbcWriter.BINOP_LE); // 30 (2B)
		var exitOff = 32 + 5 + 5 + 5 + 2 + 5 + 5 + 5 + 2 + 5 + 6; // 77
		emitWhileLoop(loopBuf, exitOff);  // 32 (5B) -> 77
		emitLocalGet(loopBuf, 1);         // 37 (5B)
		emitLocalGet(loopBuf, 0);         // 42 (5B)
		emitBinop(loopBuf, BbcWriter.BINOP_ADD); // 47 (2B)
		emitLocalSet(loopBuf, 1);         // 49 (5B)
		emitLocalGet(loopBuf, 0);         // 54 (5B)
		emitConstI32(loopBuf, 1);         // 59 (5B)
		emitBinop(loopBuf, BbcWriter.BINOP_ADD); // 64 (2B)
		emitLocalSet(loopBuf, 0);         // 66 (5B)
		emitIfExpr(loopBuf, BbcWriter.IF_JUMP, hdrOff); // 71 (6B) -> 20 (back-edge: extra fuel!)
		var afterOff = exitOff;
		checkEqInt(afterOff, exitOff, "while exitOff matches");
		emitLocalGet(loopBuf, 1);         // 77 (5B)
		loopBuf.addByte(BbcWriter.OP_RETURN_EXPR);

		var fn = lowerFnOrFail("while_sum", 0, 0, 2, 0, loopBuf.getBytes(), "while_sum");
		if (fn == null) return;
		var mod = wrapModule("m_while", [fn]);
		var meter = makeMeter(1000);
		var res = VmExec.execModuleEx(mod, 0, makeValidatedCfg(), meter, null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res) {
			case Err(e): check(false, "while_sum exec failed: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 1, "while_sum stack top == 1");
				checkEqInt(r.slots.lo[0], 15, "while_sum(1..5) == 15");
				// 5 back-edges each charge +1 extra fuel beyond executedOps
				check(1000 - r.stats.remainingFuel > r.stats.executedOps, "while_loop back-edge charges extra fuel");
		}
	}

	static function testSwitchScalar():Void {
		// Helper to run switch on f64 scrutinee: case +0.0 -> 10, case NaN -> 20, default -> 30
		function runSwitch(scrut:Float, label:String, expected:Int):Void {
			var sb = new BytesBuffer();
			emitConstF64(sb, scrut);              // 0..8   (9B)
			emitConstF64(sb, 0.0);                // 9..17  (9B)
			emitSwitchScalar(sb, 53);             // 18..22 (5B) -> arm0 at 53
			emitConstF64(sb, Math.NaN);           // 23..31 (9B)
			emitSwitchScalar(sb, 64);             // 32..36 (5B) -> arm1 at 64
			emitLocalSet(sb, 0);                  // 37..41 (5B, drop scrutinee)
			emitConstI32(sb, 30);                 // 42..46 (5B, default)
			emitIfExpr(sb, BbcWriter.IF_JUMP, 75);// 47..52 (6B) -> return at 75
			// arm0 at 53
			emitConstI32(sb, 10);                 // 53..57 (5B)
			emitIfExpr(sb, BbcWriter.IF_JUMP, 75);// 58..63 (6B) -> return at 75
			// arm1 at 64
			emitConstI32(sb, 20);                 // 64..68 (5B)
			emitIfExpr(sb, BbcWriter.IF_JUMP, 75);// 69..74 (6B) -> return at 75
			sb.addByte(BbcWriter.OP_RETURN_EXPR); // 75

			var fn = lowerFnOrFail(label, 0, 0, 1, 0, sb.getBytes(), label);
			if (fn == null) return;
			var mod = wrapModule("m_sw_" + label, [fn]);
			var res = VmExec.execModuleEx(mod, 0, makeValidatedCfg(), makeMeter(), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
			switch (res) {
				case Err(e): check(false, label + " exec failed: " + e.message);
				case Ok(r):
					checkEqInt(r.slots.top, 1, label + " stack top == 1");
					checkEqInt(r.slots.lo[0], expected, label + " result");
			}
		}

		var negZero = FPHelper.i64ToDouble(0, 0x80000000);
		runSwitch(negZero, "sw_neg_zero", 10);
		runSwitch(Math.NaN, "sw_nan", 20);
		runSwitch(3.5, "sw_default", 30);
	}

	static function testCallsDirectIndirectHost():Void {
		// fn 0: main() -> calls fn1(10, 20) direct, adds host(99, heapStr) result
		// fn 1: add2(a, b) -> returns a + b
		var b1 = new BytesBuffer();
		emitLocalGet(b1, 0);
		emitLocalGet(b1, 1);
		emitBinop(b1, BbcWriter.BINOP_ADD);
		b1.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1 = lowerFnOrFail("add2", 1, 2, 2, 0, b1.getBytes(), "add2");
		if (fn1 == null) return;

		var heap = makeHeap();
		var strRes = allocTestString(heap, "hello-host");
		var strRef = switch (strRes) {
			case Ok(r): r;
			case Err(e):
				check(false, "allocTestString failed: " + e.message);
				return;
		};
		var locals = new VmL1Slots(2, makeValidatedCfg().config.pageSize);
		switch (locals.pushHeapRef(strRef)) {
			case Err(e): check(false, "pushHeapRef failed: " + e.message); return;
			case Ok(_):
		}

		var b0 = new BytesBuffer();
		emitConstI32(b0, 10);
		emitConstI32(b0, 20);
		emitConstI32(b0, 1);
		emitCall(b0, BbcWriter.CALL_DIRECT, 2); // 30
		emitConstI32(b0, 5);
		emitConstI32(b0, 7);
		emitConstI32(b0, 1);
		emitCall(b0, BbcWriter.CALL_INDIRECT, 2); // 12
		emitBinop(b0, BbcWriter.BINOP_ADD); // 42
		emitLocalGet(b0, 0); // pushes dup of strRef (refcount=2)
		emitConstI32(b0, 99); // hostFnId 99
		emitCall(b0, BbcWriter.CALL_HOST, 1); // pushes 100
		emitBinop(b0, BbcWriter.BINOP_ADD); // 142
		b0.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0 = lowerFnOrFail("main", 0, 0, 1, 0, b0.getBytes(), "main");
		if (fn0 == null) return;

		var hostSawRef = false;
		var hostTable = new VmHostTable();
		hostTable.register(99, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, meter:VmSandboxMeter):Result<VmSavedSlot, VmExec.VmExecError> {
			if (args.length == 1 && args[0].tag == VmMemory.TAG_HEAP_REF) {
				hostSawRef = true;
			}
			return Ok({ tag: VmMemory.TAG_I32, lo: 100, hi: 0, f64: 0.0 });
		});

		var mod = wrapModule("m_calls", [fn0, fn1]);
		var res = VmExec.execModuleEx(mod, 0, makeValidatedCfg(), makeMeter(), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hostTable);
		switch (res) {
			case Err(e): check(false, "calls exec failed: " + e.message);
			case Ok(r):
				check(hostSawRef, "host call received heap ref arg");
				checkEqInt(r.slots.top, 1, "calls stack top == 1");
				checkEqInt(r.slots.lo[0], 142, "direct+indirect+host == 142");
		}
		// Release caller's local 0
		heap.decRef(strRef);
		checkEqInt(heap.liveObjects, 0, "calls liveObjects == 0 after host arg release");
	}

	static function testDeepTailRecursion():Void {
		// fn 0: countdown(n, acc): if (n == 0) return acc; return tail countdown(n - 1, acc + 1)
		var tb = new BytesBuffer();
		emitLocalGet(tb, 0);              // 0..4   (5B)
		emitConstI32(tb, 0);              // 5..9   (5B)
		emitBinop(tb, BbcWriter.BINOP_EQ);// 10..11 (2B)
		emitIfExpr(tb, BbcWriter.IF_BRANCH_FALSE, 24); // 12..17 (6B) -> recurse at 24
		emitLocalGet(tb, 1);              // 18..22 (5B)
		tb.addByte(BbcWriter.OP_RETURN_EXPR); // 23 (1B)
		emitLocalGet(tb, 0);
		emitConstI32(tb, 1);
		emitBinop(tb, BbcWriter.BINOP_SUB);
		emitLocalGet(tb, 1);
		emitConstI32(tb, 1);
		emitBinop(tb, BbcWriter.BINOP_ADD);
		emitConstI32(tb, 0);
		emitCall(tb, BbcWriter.CALL_TAIL, 2);
		var fn0 = lowerFnOrFail("tail_cd", 0, 2, 2, 0, tb.getBytes(), "tail_cd");
		if (fn0 == null) return;

		// fn 1: main() calls tail_cd(1200, 0)
		var mb = new BytesBuffer();
		emitConstI32(mb, 1200);
		emitConstI32(mb, 0);
		emitConstI32(mb, 0);
		emitCall(mb, BbcWriter.CALL_DIRECT, 2);
		mb.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1 = lowerFnOrFail("tail_main", 1, 0, 0, 0, mb.getBytes(), "tail_main");
		if (fn1 == null) return;

		var mod = wrapModule("m_tail", [fn1, fn0]);
		var meter = makeMeter(200000);
		var res = VmExec.execModuleEx(mod, 1, makeValidatedCfg(), meter, null, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 64);
		switch (res) {
			case Err(e): check(false, "deep tail recursion failed: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 1, "deep tail stack top == 1");
				checkEqInt(r.slots.lo[0], 1200, "deep tail recursion(1200) > maxCallDepth(64) succeeded");
		}
	}

	static function testInoutMutationAndTailForwarding():Void {
		var heap = makeHeap();
		var s1 = switch (allocTestString(heap, "orig")) { case Ok(r): r; case Err(_): return; };
		var s2 = switch (allocTestString(heap, "updated")) { case Ok(r): r; case Err(_): return; };

		// fn 1 (inoutMask = 1): replaces param 0 with s2 (passed as param 1 by value)
		var b1 = new BytesBuffer();
		emitLocalGet(b1, 1);
		emitLocalSet(b1, 0);
		b1.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1 = lowerFnOrFail("swap_in", 1, 2, 2, 1, b1.getBytes(), "swap_in");
		if (fn1 == null) return;

		// fn 2 (inoutMask = 1): tail-forwards param 0 (inout slot 0) to fn 1
		var b2 = new BytesBuffer();
		emitConstI32(b2, 0); // caller slot index 0 (which is itself an inout param!)
		emitLocalGet(b2, 1);
		emitConstI32(b2, 1);
		emitCall(b2, BbcWriter.CALL_TAIL, 2);
		var fn2 = lowerFnOrFail("fwd_in", 2, 2, 2, 1, b2.getBytes(), "fwd_in");
		if (fn2 == null) return;

		// fn 0: calls fn2(slot 0, local 1), then returns local 0
		var b0 = new BytesBuffer();
		emitConstI32(b0, 0); // pass slot 0 as inout
		emitLocalGet(b0, 1); // by-value s2
		emitConstI32(b0, 2);
		emitCall(b0, BbcWriter.CALL_DIRECT, 2);
		emitLocalGet(b0, 0);
		b0.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0 = lowerFnOrFail("main_in", 0, 0, 2, 0, b0.getBytes(), "main_in");
		if (fn0 == null) return;

		var locals = new VmL1Slots(2, makeValidatedCfg().config.pageSize);
		switch (locals.pushHeapRef(s1)) { case Ok(_): case Err(_): return; }
		switch (locals.pushHeapRef(s2)) { case Ok(_): case Err(_): return; }

		var mod = wrapModule("m_inout", [fn0, fn1, fn2]);
		var res = VmExec.execModuleEx(mod, 0, makeValidatedCfg(), makeMeter(), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res) {
			case Err(e): check(false, "inout tail forwarding failed: " + e.message);
			case Ok(r):
				checkEqInt(locals.lo[0], s2, "caller local[0] updated via tail-forwarded inout");
				checkEqInt(r.slots.lo[0], s2, "returned slot reflects updated heap ref");
				// Release stack return copy + caller locals[0] and locals[1]
				heap.decRef(r.slots.lo[0]);
				heap.decRef(locals.lo[0]);
				heap.decRef(locals.lo[1]);
				checkEqInt(heap.liveObjects, 0, "inout L2 ref swap leaves liveObjects == 0");
		}
	}

	static function testNegativeTraps():Void {
		// 1. Non-tail infinite recursion -> VM_EXEC_STACK_OVERFLOW
		var rb = new BytesBuffer();
		emitConstI32(rb, 0);
		emitCall(rb, BbcWriter.CALL_DIRECT, 0);
		rb.addByte(BbcWriter.OP_RETURN_EXPR);
		var rfn = lowerFnOrFail("inf_rec", 0, 0, 0, 0, rb.getBytes(), "inf_rec");
		if (rfn != null) {
			var res = VmExec.execModuleEx(wrapModule("m_rec", [rfn]), 0, makeValidatedCfg(), makeMeter(100000), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 32);
			check(switch (res) { case Err(e): e.code == VM_EXEC_STACK_OVERFLOW; case Ok(_): false; }, "non-tail recursion traps VM_EXEC_STACK_OVERFLOW");
		}

		// 2. Infinite while_loop -> VM_EXEC_FUEL_EXHAUSTED
		var wb = new BytesBuffer();
		emitConstBool(wb, true);                  // 0 (2B)
		emitWhileLoop(wb, 13);                    // 2 (5B) -> 13 (exit)
		emitIfExpr(wb, BbcWriter.IF_JUMP, 0);     // 7 (6B) -> 0 (back-edge)
		var wfn = lowerFnOrFail("inf_while", 0, 0, 0, 0, wb.getBytes(), "inf_while");
		if (wfn != null) {
			var res = VmExec.execModuleEx(wrapModule("m_infw", [wfn]), 0, makeValidatedCfg(), makeMeter(50), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
			check(switch (res) { case Err(e): e.code == VM_EXEC_FUEL_EXHAUSTED; case Ok(_): false; }, "infinite while_loop traps VM_EXEC_FUEL_EXHAUSTED");
		}

		// 3. Infinite tail loop -> VM_EXEC_FUEL_EXHAUSTED
		var tb = new BytesBuffer();
		emitConstI32(tb, 0);
		emitCall(tb, BbcWriter.CALL_TAIL, 0);
		var tfn = lowerFnOrFail("inf_tail", 0, 0, 0, 0, tb.getBytes(), "inf_tail");
		if (tfn != null) {
			var res = VmExec.execModuleEx(wrapModule("m_inft", [tfn]), 0, makeValidatedCfg(), makeMeter(50), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
			check(switch (res) { case Err(e): e.code == VM_EXEC_FUEL_EXHAUSTED; case Ok(_): false; }, "infinite tail loop traps VM_EXEC_FUEL_EXHAUSTED");
		}

		// 4. Unmapped host call -> VM_EXEC_HOST_UNMAPPED
		var hb = new BytesBuffer();
		emitConstI32(hb, 404);
		emitCall(hb, BbcWriter.CALL_HOST, 0);
		var hfn = lowerFnOrFail("bad_host", 0, 0, 0, 0, hb.getBytes(), "bad_host");
		if (hfn != null) {
			var res = VmExec.execModuleEx(wrapModule("m_host", [hfn]), 0, makeValidatedCfg(), makeMeter(), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
			check(switch (res) { case Err(e): e.code == VM_EXEC_HOST_UNMAPPED; case Ok(_): false; }, "unmapped host call traps VM_EXEC_HOST_UNMAPPED");
		}

		// 5. Lowering rejects misaligned jump target
		var mb = new BytesBuffer();
		emitConstBool(mb, true); // 0..1
		emitIfExpr(mb, BbcWriter.IF_BRANCH_FALSE, 1); // 1 is inside op 0!
		var mRes = VmLower.lowerCode("misaligned", 0, 0, 0, 0, mb.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES);
		check(switch (mRes) { case Err(e): e.code == LOWER_INVALID_JUMP_TARGET; case Ok(_): false; }, "lower rejects misaligned jump target");

		// 6. Lowering rejects invalid callKind
		var cb = new BytesBuffer();
		cb.addByte(BbcWriter.OP_CALL);
		cb.addByte(9);
		pushU32LE(cb, 0);
		pushU32LE(cb, 0);
		var cRes = VmLower.lowerCode("bad_callkind", 0, 0, 0, 0, cb.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES);
		check(switch (cRes) { case Err(e): e.code == LOWER_INVALID_CALL_KIND; case Ok(_): false; }, "lower rejects invalid callKind");

		// 7. Lowering rejects invalid branchKind
		var brb = new BytesBuffer();
		brb.addByte(BbcWriter.OP_IF_EXPR);
		brb.addByte(7);
		pushU32LE(brb, 0);
		var brRes = VmLower.lowerCode("bad_brkind", 0, 0, 0, 0, brb.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES);
		check(switch (brRes) { case Err(e): e.code == LOWER_INVALID_BRANCH_KIND; case Ok(_): false; }, "lower rejects invalid branchKind");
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

	static function testEndToEndBbcRoundTrip():Void {
		// Encode a valid minimal .bbc module with one function using OP_BLOCK + OP_CONST_I32 + OP_RETURN_EXPR
		var body = new BytesBuffer();
		emitBlock(body, 1);
		emitConstI32(body, 12345);
		body.addByte(BbcWriter.OP_RETURN_EXPR);
		var bbcBytes = buildMinimalBbc("wu34_e2e", "main", body.getBytes());
		var decoded = switch (BbcReader.decode(bbcBytes)) {
			case Ok(d): d;
			case Err(e):
				check(false, "e2e BbcReader.decode failed: " + e.message);
				return;
		};
		var lowered = switch (VmLower.lowerModule(decoded, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(m): m;
			case Err(e):
				check(false, "e2e VmLower.lowerModule failed: " + e.message);
				return;
		};
		var run = VmExec.execModuleEx(lowered, 0, makeValidatedCfg(), makeMeter(), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (run) {
			case Err(e): check(false, "e2e exec failed: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 1, "e2e stack top == 1");
				checkEqInt(r.slots.lo[0], 12345, "e2e return value == 12345");
		}
	}

	static function emitConstString(buf:BytesBuffer, poolIdx:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_STRING);
		pushU32LE(buf, poolIdx);
	}

	static function emitRecordNew(buf:BytesBuffer, fieldCount:Int, fieldIdx0:Int, fieldIdx1:Int):Void {
		buf.addByte(BbcWriter.OP_RECORD_NEW);
		pushU32LE(buf, fieldCount);
		pushU32LE(buf, fieldIdx0);
		pushU32LE(buf, fieldIdx1);
	}

	static function makeConstStr(s:String):{ kind:Int, data:Bytes } {
		return {
			kind: BbcWriter.CONST_STRING,
			data: Bytes.ofString(s)
		};
	}

	static function lowerFnWithConsts(name:String, fnIdx:Int, paramCount:Int, localCount:Int, inoutMask:Int, code:Bytes, bodyConsts:Array<{ kind:Int, data:Bytes }>, recordLayouts:Array<Array<Int>>, label:String):Null<FlatFunction> {
		var res = VmLower.lowerCode(name, fnIdx, paramCount, localCount, inoutMask, code, VmLower.DEFAULT_MAX_COMPILED_BYTES, bodyConsts, null);
		return switch (res) {
			case Ok(f):
				{
					name: f.name,
					fnIdx: f.fnIdx,
					paramCount: f.paramCount,
					localCount: f.localCount,
					inoutMask: f.inoutMask,
					ops: f.ops,
					arg0: f.arg0,
					arg1: f.arg1,
					fuelCost: f.fuelCost,
					pcMap: f.pcMap,
					bodyConsts: f.bodyConsts,
					decPool: f.decPool,
					recordLayouts: recordLayouts,
					poolStrings: f.poolStrings,
					compiledBytes: f.compiledBytes
				};
			case Err(e):
				check(false, label + " lower failed: " + e.message);
				null;
		};
	}

	// [P0] Regression: callee uses its OWN bodyConsts and recordLayouts (not entry fn's)
	static function testCalleeOwnConstsAndRecordLayout():Void {
		var heap = makeHeap();
		// Callee fn 1: loads const_string(0) ("callee-own") and const_i32(77), builds record_new(2, 0), returns
		var b1 = new BytesBuffer();
		emitConstString(b1, 0);
		emitConstI32(b1, 77);
		emitRecordNew(b1, 2, 0, 1);
		b1.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1 = lowerFnWithConsts("callee_const_rec", 1, 0, 0, 0, b1.getBytes(), [makeConstStr("callee-own")], [[0, 1]], "callee_const_rec");
		if (fn1 == null) return;

		// Entry fn 0: has DIFFERENT bodyConsts and recordLayouts, calls fn 1
		var b0 = new BytesBuffer();
		emitConstI32(b0, 1);
		emitCall(b0, BbcWriter.CALL_DIRECT, 0);
		b0.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0 = lowerFnWithConsts("entry_const_rec", 0, 0, 0, 0, b0.getBytes(), [makeConstStr("caller-wrong")], [[0]], "entry_const_rec");
		if (fn0 == null) return;

		var mod = wrapModule("m_callee_consts", [fn0, fn1]);
		var res = VmExec.execModuleEx(mod, 0, makeValidatedCfg(), makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res) {
			case Err(e): check(false, "callee own consts/layout failed: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 1, "callee own consts stack top == 1");
				checkEqInt(r.slots.tags[0], VmMemory.TAG_HEAP_REF, "returned record is heap ref");
				var recRef = r.slots.lo[0];
				var tagRes = heap.getObjTag(recRef);
				switch (tagRes) {
					case Ok(t): checkEqInt(t, VmSlabHeap.OBJ_RECORD, "returned obj is OBJ_RECORD");
					case Err(e): check(false, "getObjTag failed: " + e.message);
				}
				heap.decRef(recRef);
				checkEqInt(heap.liveObjects, 0, "callee own consts/layout liveObjects == 0");
		}
	}

	// [P1] Regression: callee div-by-zero unwinds inout, callee L2 local, and reports callee fnIdx
	static function testCalleeDivByZeroUnwind():Void {
		var heap = makeHeap();
		var sOrig = switch (allocTestString(heap, "caller-inout")) { case Ok(r): r; case Err(_): return; };
		var sCallee = switch (allocTestString(heap, "callee-local")) { case Ok(r): r; case Err(_): return; };

		// fn 1 (inoutMask=1): local 1 = sCallee (by value), then 10 / 0
		var b1 = new BytesBuffer();
		emitConstI32(b1, 10);
		emitConstI32(b1, 0);
		emitBinop(b1, BbcWriter.BINOP_DIV);
		b1.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1 = lowerFnOrFail("callee_div0", 1, 2, 2, 1, b1.getBytes(), "callee_div0");
		if (fn1 == null) return;

		var b0 = new BytesBuffer();
		emitConstI32(b0, 0); // inout slot 0 (sOrig)
		emitLocalGet(b0, 1); // by-value sCallee
		emitConstI32(b0, 1);
		emitCall(b0, BbcWriter.CALL_DIRECT, 2);
		b0.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0 = lowerFnOrFail("entry_div0", 0, 0, 2, 0, b0.getBytes(), "entry_div0");
		if (fn0 == null) return;

		var locals = new VmL1Slots(2, makeValidatedCfg().config.pageSize);
		switch (locals.pushHeapRef(sOrig)) { case Ok(_): case Err(_): return; }
		switch (locals.pushHeapRef(sCallee)) { case Ok(_): case Err(_): return; }

		var res = VmExec.execModuleEx(wrapModule("m_div0", [fn0, fn1]), 0, makeValidatedCfg(), makeMeter(), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res) {
			case Ok(_): check(false, "callee div0 must trap");
			case Err(e):
				check(e.code == VM_EXEC_DIV_BY_ZERO, "callee div0 error code == VM_EXEC_DIV_BY_ZERO");
				checkEqInt(e.fnIdx, 1, "callee div0 err.fnIdx == 1");
		}
		checkEqInt(locals.lo[0], sOrig, "callee div0 restored caller inout slot 0");
		heap.decRef(locals.lo[0]);
		heap.decRef(locals.lo[1]);
		checkEqInt(heap.liveObjects, 0, "callee div0 liveObjects == 0");
	}

	// [P1] Regression: OP_IF_EXPR jumping to exact code.length (pc == count) triggers implicit callee return
	static function testCalleeJumpToEndImplicitReturn():Void {
		var heap = makeHeap();
		var sOrig = switch (allocTestString(heap, "before-jmp")) { case Ok(r): r; case Err(_): return; };
		var sNew = switch (allocTestString(heap, "after-jmp")) { case Ok(r): r; case Err(_): return; };

		// fn 1 (inoutMask=1): local[0] = local[1]; IF_JUMP -> end of bytecode (code.length)
		var b1 = new BytesBuffer();
		emitLocalGet(b1, 1);                        // 0 (5B)
		emitLocalSet(b1, 0);                        // 5 (5B)
		emitIfExpr(b1, BbcWriter.IF_JUMP, 16);      // 10 (6B) -> target 16 == code.length!
		var fn1 = lowerFnOrFail("callee_jmp_end", 1, 2, 2, 1, b1.getBytes(), "callee_jmp_end");
		if (fn1 == null) return;

		var b0 = new BytesBuffer();
		emitConstI32(b0, 0); // inout slot 0
		emitLocalGet(b0, 1); // by-value sNew
		emitConstI32(b0, 1);
		emitCall(b0, BbcWriter.CALL_DIRECT, 2);
		emitLocalGet(b0, 0); // should be sNew
		b0.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0 = lowerFnOrFail("entry_jmp_end", 0, 0, 2, 0, b0.getBytes(), "entry_jmp_end");
		if (fn0 == null) return;

		var locals = new VmL1Slots(2, makeValidatedCfg().config.pageSize);
		switch (locals.pushHeapRef(sOrig)) { case Ok(_): case Err(_): return; }
		switch (locals.pushHeapRef(sNew)) { case Ok(_): case Err(_): return; }

		var res = VmExec.execModuleEx(wrapModule("m_jmp_end", [fn0, fn1]), 0, makeValidatedCfg(), makeMeter(), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res) {
			case Err(e): check(false, "callee jump-to-end failed: " + e.message);
			case Ok(r):
				checkEqInt(locals.lo[0], sNew, "callee jump-to-end wrote back inout");
				checkEqInt(r.slots.lo[0], sNew, "caller resumed and returned updated sNew");
				heap.decRef(r.slots.lo[0]);
				heap.decRef(locals.lo[0]);
				heap.decRef(locals.lo[1]);
				checkEqInt(heap.liveObjects, 0, "callee jump-to-end liveObjects == 0");
		}
	}

	// [P1] Regression: duplicate/aliasing inout slot in same call rejected with zero double-free
	static function testDuplicateInoutAliasingRejected():Void {
		var heap = makeHeap();
		var s0 = switch (allocTestString(heap, "alias-me")) { case Ok(r): r; case Err(_): return; };

		// fn 1 (inoutMask=3): two inout params
		var b1 = new BytesBuffer();
		b1.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1 = lowerFnOrFail("alias_callee", 1, 2, 2, 3, b1.getBytes(), "alias_callee");
		if (fn1 == null) return;

		// fn 0: calls fn 1(inout slot 0, inout slot 0)
		var b0 = new BytesBuffer();
		emitConstI32(b0, 0);
		emitConstI32(b0, 0);
		emitConstI32(b0, 1);
		emitCall(b0, BbcWriter.CALL_DIRECT, 2);
		b0.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0 = lowerFnOrFail("alias_caller", 0, 0, 1, 0, b0.getBytes(), "alias_caller");
		if (fn0 == null) return;

		var locals = new VmL1Slots(1, makeValidatedCfg().config.pageSize);
		switch (locals.pushHeapRef(s0)) { case Ok(_): case Err(_): return; }

		var res = VmExec.execModuleEx(wrapModule("m_alias", [fn0, fn1]), 0, makeValidatedCfg(), makeMeter(), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res) {
			case Ok(_): check(false, "duplicate inout aliasing must trap");
			case Err(e):
				check(e.code == VM_EXEC_TYPE_ERROR, "duplicate inout aliasing traps VM_EXEC_TYPE_ERROR");
		}
		checkEqInt(locals.lo[0], s0, "duplicate inout aliasing restored slot 0");
		heap.decRef(locals.lo[0]);
		checkEqInt(heap.liveObjects, 0, "duplicate inout aliasing liveObjects == 0");
	}

	// [P1] Regression: CALL_TAIL where arg 0 forwards outer inout and arg 1 fails (OOB cSlot)
	static function testTailCallForwardPartialFailNoDoubleFree():Void {
		var heap = makeHeap();
		var s0 = switch (allocTestString(heap, "tail-fwd-fail")) { case Ok(r): r; case Err(_): return; };

		// fn 1 (inoutMask=3)
		var b1 = new BytesBuffer();
		b1.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1 = lowerFnOrFail("tf_target", 1, 2, 2, 3, b1.getBytes(), "tf_target");
		if (fn1 == null) return;

		// fn 2 (inoutMask=1): tail calls fn 1(slot 0 [forwarded], slot 99 [OOB])
		var b2 = new BytesBuffer();
		emitConstI32(b2, 0);
		emitConstI32(b2, 99);
		emitConstI32(b2, 1);
		emitCall(b2, BbcWriter.CALL_TAIL, 2);
		var fn2 = lowerFnOrFail("tf_mid", 2, 1, 1, 1, b2.getBytes(), "tf_mid");
		if (fn2 == null) return;

		// fn 0: calls fn 2(slot 0)
		var b0 = new BytesBuffer();
		emitConstI32(b0, 0);
		emitConstI32(b0, 2);
		emitCall(b0, BbcWriter.CALL_DIRECT, 1);
		b0.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0 = lowerFnOrFail("tf_entry", 0, 0, 1, 0, b0.getBytes(), "tf_entry");
		if (fn0 == null) return;

		var locals = new VmL1Slots(1, makeValidatedCfg().config.pageSize);
		switch (locals.pushHeapRef(s0)) { case Ok(_): case Err(_): return; }

		var res = VmExec.execModuleEx(wrapModule("m_tf_fail", [fn0, fn1, fn2]), 0, makeValidatedCfg(), makeMeter(), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (res) {
			case Ok(_): check(false, "tail forward partial fail must trap");
			case Err(e):
				check(e.code == VM_EXEC_LOCAL_SLOT_OOB, "tail forward partial fail traps VM_EXEC_LOCAL_SLOT_OOB");
		}
		checkEqInt(locals.lo[0], s0, "tail forward partial fail restored outer slot 0");
		heap.decRef(locals.lo[0]);
		checkEqInt(heap.liveObjects, 0, "tail forward partial fail liveObjects == 0");
	}

	// [P1] Regression: frameStackBase prevents popping caller temp AND releases leftover callee L2 ref
	static function testFrameStackBaseIsolationAndLeftoverRelease():Void {
		// Part A: callee tries BINOP with 0 args on its own frame while caller has a temp on stack
		var b1a = new BytesBuffer();
		emitBinop(b1a, BbcWriter.BINOP_ADD);
		b1a.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1a = lowerFnOrFail("underflow_callee", 1, 0, 0, 0, b1a.getBytes(), "underflow_callee");
		if (fn1a == null) return;

		var b0a = new BytesBuffer();
		emitConstI32(b0a, 777); // caller temporary on stack
		emitConstI32(b0a, 1);
		emitCall(b0a, BbcWriter.CALL_DIRECT, 0);
		b0a.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0a = lowerFnOrFail("underflow_caller", 0, 0, 0, 0, b0a.getBytes(), "underflow_caller");
		if (fn0a == null) return;

		var resA = VmExec.execModuleEx(wrapModule("m_sb_a", [fn0a, fn1a]), 0, makeValidatedCfg(), makeMeter(), null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		check(switch (resA) { case Err(e): e.code == VM_EXEC_STACK_UNDERFLOW; case Ok(_): false; }, "callee cannot pop caller temp (VM_EXEC_STACK_UNDERFLOW)");

		// Part B: callee pushes a leftover L2 string, then pushes i32(42) and returns
		var heap = makeHeap();
		var b1b = new BytesBuffer();
		emitConstString(b1b, 0); // leftover L2 string on callee operand stack
		emitConstI32(b1b, 42);   // return value
		b1b.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn1b = lowerFnWithConsts("leftover_callee", 1, 0, 0, 0, b1b.getBytes(), [makeConstStr("leftover-drop-me")], [], "leftover_callee");
		if (fn1b == null) return;

		var b0b = new BytesBuffer();
		emitConstI32(b0b, 1);
		emitCall(b0b, BbcWriter.CALL_DIRECT, 0);
		b0b.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn0b = lowerFnOrFail("leftover_caller", 0, 0, 0, 0, b0b.getBytes(), "leftover_caller");
		if (fn0b == null) return;

		var resB = VmExec.execModuleEx(wrapModule("m_sb_b", [fn0b, fn1b]), 0, makeValidatedCfg(), makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		switch (resB) {
			case Err(e): check(false, "leftover callee return failed: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 1, "caller stack top == 1 after leftover sweep");
				checkEqInt(r.slots.lo[0], 42, "caller received return value 42");
		}
		checkEqInt(heap.liveObjects, 0, "leftover callee L2 string released on return");
	}

	// [P2] Regression: OP_SWITCH_SCALAR with L2 string scrutinee releases scrutVal on trap
	static function testSwitchScalarNonScalarTrapReleasesScrutinee():Void {
		var heap = makeHeap();
		var b = new BytesBuffer();
		emitConstString(b, 0); // 0..4  (5B) L2 string scrutinee
		emitConstI32(b, 1);    // 5..9  (5B) scalar case literal
		emitSwitchScalar(b, 15); // 10..14 (5B) -> OP_RETURN_EXPR at 15
		b.addByte(BbcWriter.OP_RETURN_EXPR);
		var fn = lowerFnWithConsts("sw_str_trap", 0, 0, 0, 0, b.getBytes(), [makeConstStr("non-scalar-scrut")], [], "sw_str_trap");
		if (fn == null) return;
		var res = VmExec.execModuleEx(wrapModule("m_sw_str", [fn]), 0, makeValidatedCfg(), makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		check(switch (res) { case Err(e): e.code == VM_EXEC_TYPE_ERROR; case Ok(_): false; }, "switch_scalar non-scalar traps VM_EXEC_TYPE_ERROR");
		checkEqInt(heap.liveObjects, 0, "switch_scalar scrutVal released on trap");
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testBlockAndIfExpr();
		testWhileLoop();
		testSwitchScalar();
		testCallsDirectIndirectHost();
		testDeepTailRecursion();
		testInoutMutationAndTailForwarding();
		testNegativeTraps();
		testEndToEndBbcRoundTrip();
		testCalleeOwnConstsAndRecordLayout();
		testCalleeDivByZeroUnwind();
		testCalleeJumpToEndImplicitReturn();
		testDuplicateInoutAliasingRejected();
		testTailCallForwardPartialFailNoDoubleFree();
		testFrameStackBaseIsolationAndLeftoverRelease();
		testSwitchScalarNonScalarTrapReleasesScrutinee();
		Console.log("VmExecCallFrameTest: " + passed + "/" + (passed + failed));
	}

	@:test("VmExecCallFrameTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmExecCallFrameTest failures");
		Test.ok(passed > 0, "VmExecCallFrameTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

package beep;

import haxe.io.Bytes;
import std.Console;
import std.Process;
import std.Result;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BbcWriter.BbcBodyConst;
import beep.BirToBbc;
import beep.Lexer;
import beep.Parser;
import beep.Typer;
import beep.TyperLowerSync;
import beep.TyperSymbols;
import beep.TyperSymbols.ModuleInput;
import beep.VmArena;
import beep.VmArena.VmArenaTable;
import beep.VmDefer;
import beep.VmDefer.DeferStack;
import beep.VmExec.VmSliceTable;
import beep.VmExecCallFrame;
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmLower;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;

class VmExecDeferTest {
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

	static function makeMeter(fuel:Int = 100000):VmSandboxMeter {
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

	static function makeArena(heap:VmSlabHeap):{ table:VmArenaTable, arenaId:Int } {
		var cfg = switch (VmArena.validateConfig(VmArena.defaultConfig())) {
			case Ok(c): c;
			case Err(_): VmArena.defaultConfig();
		};
		var table = new VmArenaTable(cfg, heap);
		var aid = switch (table.createArena()) {
			case Ok(id): id;
			case Err(e):
				check(false, "createArena: " + e.message);
				-1;
		};
		return { table: table, arenaId: aid };
	}

	static function makeFlatFn(
		fnIdx:Int,
		name:String,
		paramCount:Int,
		localCount:Int,
		ops:Array<Int>,
		arg0:Array<Int>,
		arg1:Array<Int>,
		bodyConsts:Null<Array<BbcBodyConst>> = null
	):FlatFunction {
		var costs:Array<Int> = [];
		var pcMap:Array<Int> = [];
		var i = 0;
		while (i < ops.length) {
			costs.push(1);
			pcMap.push(i);
			i = i + 1;
		}
		return {
			name: name,
			fnIdx: fnIdx,
			paramCount: paramCount,
			localCount: localCount,
			inoutMask: 0,
			ops: ops,
			arg0: arg0,
			arg1: arg1,
			fuelCost: costs,
			pcMap: pcMap,
			bodyConsts: bodyConsts != null ? bodyConsts : [],
			decPool: [],
			recordLayouts: [],
			poolStrings: [],
			compiledBytes: ops.length * VmLower.BYTES_PER_INSN
		};
	}

	static function makeFlatMod(fns:Array<FlatFunction>):FlatModule {
		var total = 0;
		var i = 0;
		while (i < fns.length) {
			total = total + fns[i].compiledBytes;
			i = i + 1;
		}
		return {
			moduleName: "defer_test",
			functions: fns,
			totalCompiledBytes: total,
			maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
		};
	}

	static function allocStr(heap:VmSlabHeap, s:String):Int {
		var bytes = Bytes.ofString(s);
		return switch (heap.alloc(VmSlabHeap.OBJ_STRING, bytes.length)) {
			case Ok(ref):
				var payload = heap.writePayloadBytes(ref, 0, bytes, 0, bytes.length);
				switch (payload) {
					case Ok(_): ref;
					case Err(e):
						check(false, "writePayloadBytes: " + e.message);
						VmSlabHeap.NULL_HEAP_REF;
				}
			case Err(e):
				check(false, "alloc: " + e.message);
				VmSlabHeap.NULL_HEAP_REF;
		};
	}

	static function testDeferStackLifoAndScopes():Void {
		var ds = new DeferStack(16);
		check(ds.isEmpty(), "ds initially empty");
		checkEqInt(ds.depth(), 0, "ds depth 0");

		var id1 = switch (ds.push(0, 1, [0], 10, -1)) {
			case Ok(v): v;
			case Err(e): check(false, "push 1: " + e.message); -1;
		};
		var id2 = switch (ds.push(0, 1, [1], 11, -1)) {
			case Ok(v): v;
			case Err(e): check(false, "push 2: " + e.message); -1;
		};
		var id3 = switch (ds.push(0, 2, [0, 2], 12, -1)) {
			case Ok(v): v;
			case Err(e): check(false, "push 3: " + e.message); -1;
		};
		var id4 = switch (ds.push(1, 1, [0], 13, -1)) {
			case Ok(v): v;
			case Err(e): check(false, "push 4: " + e.message); -1;
		};
		checkEqInt(ds.depth(), 4, "ds depth 4");
		checkEqInt(ds.countForFrame(0), 3, "frame 0 has 3 defers");
		checkEqInt(ds.countForFrame(1), 1, "frame 1 has 1 defer");
		checkEqInt(ds.countForScope(0, 1), 2, "frame 0 scope 1 has 2 defers");
		checkEqInt(ds.countForScope(0, 2), 1, "frame 0 scope 2 has 1 defer");

		check(ds.isSlotCaptured(0, 0), "slot 0 captured in frame 0");
		check(ds.isSlotCaptured(0, 2), "slot 2 captured in frame 0");
		check(!ds.isSlotCaptured(0, 3), "slot 3 not captured in frame 0");
		check(ds.isSlotCapturedInScope(0, 2, 2), "slot 2 captured in scope >= 2");
		check(!ds.isSlotCapturedInScope(0, 2, 1), "slot 1 not captured in scope >= 2");

		// Pop inner scope 2 in frame 0 -> only id3, leaves scope 1 and frame 1 untouched
		var s2 = ds.popScopeEntries(0, 2);
		checkEqInt(s2.length, 1, "scope 2 popped 1");
		checkEqInt(s2[0].id, id3, "scope 2 popped id3");
		check(!ds.isSlotCaptured(0, 2), "slot 2 unpinned after scope 2 pop");
		check(ds.isSlotCaptured(0, 0), "slot 0 still pinned by id1");

		// Pop scope 1 in frame 0 -> LIFO [id2, id1]
		var s1 = ds.popScopeEntries(0, 1);
		checkEqInt(s1.length, 2, "scope 1 popped 2");
		checkEqInt(s1[0].id, id2, "scope 1 LIFO first is id2");
		checkEqInt(s1[1].id, id1, "scope 1 LIFO second is id1");
		checkEqInt(ds.countForFrame(0), 0, "frame 0 now empty");
		checkEqInt(ds.countForFrame(1), 1, "frame 1 unaffected");

		// Pop frame 1 -> [id4]
		var f1 = ds.popFrameEntries(1);
		checkEqInt(f1.length, 1, "frame 1 popped 1");
		checkEqInt(f1[0].id, id4, "frame 1 popped id4");
		check(ds.isEmpty(), "ds empty after all pops");

		// Validation errors
		switch (ds.push(-1, 0, [])) {
			case Err(e): checkEqStr(VmDefer.errorCodeName(e.code), "DEFER_INVALID_CALL_DEPTH", "negative callDepth rejected");
			case Ok(_): check(false, "negative callDepth should fail");
		}
		switch (ds.push(0, -1, [])) {
			case Err(e): checkEqStr(VmDefer.errorCodeName(e.code), "DEFER_INVALID_SCOPE_DEPTH", "negative scopeDepth rejected");
			case Ok(_): check(false, "negative scopeDepth should fail");
		}
		switch (ds.push(0, 0, [-2])) {
			case Err(e): checkEqStr(VmDefer.errorCodeName(e.code), "DEFER_INVALID_SLOT", "negative slot rejected");
			case Ok(_): check(false, "negative slot should fail");
		}
		var small = new DeferStack(2);
		check(switch (small.push(0, 0, [])) { case Ok(_): true; case Err(_): false; }, "small push 1 ok");
		check(switch (small.push(0, 0, [])) { case Ok(_): true; case Err(_): false; }, "small push 2 ok");
		switch (small.push(0, 0, [])) {
			case Err(e): checkEqStr(VmDefer.errorCodeName(e.code), "DEFER_STACK_OVERFLOW", "overflow rejected");
			case Ok(_): check(false, "overflow should fail");
		}
	}

	static function testPopDownToScopePartialUnwind():Void {
		var ds = new DeferStack();
		var idOuter = switch (ds.push(0, 1, [0])) { case Ok(v): v; case Err(_): -1; };
		var idLoop = switch (ds.push(0, 2, [1])) { case Ok(v): v; case Err(_): -1; };
		var idInner = switch (ds.push(0, 3, [2])) { case Ok(v): v; case Err(_): -1; };

		// break/continue exits scopes >= 2 without touching outer scope 1
		var popped = ds.popDownToScope(0, 2);
		checkEqInt(popped.length, 2, "popDownToScope(2) pops 2");
		checkEqInt(popped[0].id, idInner, "popDownToScope LIFO first idInner");
		checkEqInt(popped[1].id, idLoop, "popDownToScope LIFO second idLoop");
		checkEqInt(ds.depth(), 1, "outer defer remains active");
		check(ds.isSlotCaptured(0, 0), "outer slot 0 remains pinned");
		var rest = ds.popDownToScope(0, 0);
		checkEqInt(rest.length, 1, "remaining 1");
		checkEqInt(rest[0].id, idOuter, "remaining is idOuter");
	}

	static function testReleaseUnpinnedAfterDeferPinCounting():Void {
		var heap = makeHeap();
		var slices = new VmSliceTable();
		var ref = allocStr(heap, "pin-counted-l2");
		checkEqInt(heap.liveObjects, 1, "pin-counted: 1 live L2 object allocated");

		var cfg = defaultCfg();
		var locals = new VmL1Slots(1, cfg.config.pageSize);
		switch (locals.pushHeapRef(ref)) { case Ok(_): case Err(_): check(false, "pushHeapRef"); }

		var ds = new DeferStack();
		switch (ds.push(0, 1, [0])) { case Ok(_): case Err(_): check(false, "push defer 1"); }
		switch (ds.push(0, 2, [0])) { case Ok(_): case Err(_): check(false, "push defer 2"); }

		// Pop inner defer: outer defer still pins slot 0 -> must NOT release.
		var innerPop = ds.popScopeEntries(0, 2);
		checkEqInt(innerPop.length, 1, "pin-counted: inner popped 1");
		var rel1 = VmDefer.releaseUnpinnedAfterDefer(innerPop[0], locals, 1, ds, slices, heap);
		checkEqInt(rel1, 0, "pin-counted: inner pop does not release still-pinned slot");
		checkEqInt(heap.liveObjects, 1, "pin-counted: L2 object still live while outer defer active");

		// Pop outer defer: no remaining defer pins slot 0 -> releases cleanly.
		var outerPop = ds.popScopeEntries(0, 1);
		checkEqInt(outerPop.length, 1, "pin-counted: outer popped 1");
		var rel2 = VmDefer.releaseUnpinnedAfterDefer(outerPop[0], locals, 1, ds, slices, heap);
		checkEqInt(rel2, 1, "pin-counted: outer pop releases unpinned slot");
		checkEqInt(locals.tags[0], VmMemory.TAG_UNIT, "pin-counted: local slot 0 cleared");
		checkEqInt(heap.liveObjects, 0, "pin-counted: liveObjects == 0");
	}

	static function testPerceusDropLocalSuppressedByDefer():Void {
		var heap = makeHeap();
		var slices = new VmSliceTable();
		var ref = allocStr(heap, "pinned-l2");
		checkEqInt(heap.liveObjects, 1, "1 live L2 object allocated");

		var cfg = defaultCfg();
		var locals = new VmL1Slots(2, cfg.config.pageSize);
		switch (locals.pushHeapRef(ref)) { case Ok(_): case Err(_): check(false, "pushHeapRef"); }
		switch (locals.pushUnit()) { case Ok(_): case Err(_): check(false, "pushUnit"); }

		var ds = new DeferStack();
		switch (ds.push(0, 1, [0])) { case Ok(_): case Err(_): check(false, "push defer 1"); }
		switch (ds.push(0, 2, [0])) { case Ok(_): case Err(_): check(false, "push defer 2"); }

		// Function tries to drop_local(0) while two active defers pin slot 0, then reads slot 0 and returns it.
		var fn = makeFlatFn(0, "dropPinned", 0, 2, [
			BbcWriter.OP_DROP_LOCAL,
			BbcWriter.OP_LOCAL_GET,
			BbcWriter.OP_RETURN_EXPR
		], [0, 0, 0], [0, 0, 0]);
		var slots = new VmL1Slots(8, cfg.config.pageSize);
		switch (VmExec.execFunctionEx(fn, slots, makeMeter(), heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, null, 1024, null, ds)) {
			case Ok(_):
				// Because drop_local was suppressed, local_get succeeded and returned a valid HeapRef!
				checkEqInt(slots.top, 1, "returned value pushed");
				checkEqInt(slots.tags[0], VmMemory.TAG_HEAP_REF, "returned value is HeapRef (drop_local was suppressed)");
				// On OP_RETURN_EXPR frame exit, DeferStack was popped and unpinned slot 0 was released.
				checkEqInt(ds.depth(), 0, "deferStack cleared on OP_RETURN_EXPR frame exit");
				checkEqInt(locals.tags[0], VmMemory.TAG_UNIT, "local slot 0 released on frame exit");
				checkEqInt(heap.liveObjects, 1, "return value still owns 1 ref before stack sweep");
				VmExecCallFrame.sweepOperandStack(slots, 0, slices, heap);
				checkEqInt(heap.liveObjects, 0, "liveObjects == 0 after frame exit and return released");
			case Err(e):
				check(false, "exec dropPinned failed: " + e.message);
		}
	}

	static function testPerceusMoveLocalRetainsWhenDeferPinned():Void {
		var heap = makeHeap();
		var slices = new VmSliceTable();
		var ref = allocStr(heap, "move-pinned-l2");
		checkEqInt(heap.liveObjects, 1, "1 live L2 object before move");

		var cfg = defaultCfg();
		var locals = new VmL1Slots(1, cfg.config.pageSize);
		switch (locals.pushHeapRef(ref)) { case Ok(_): case Err(_): check(false, "pushHeapRef"); }

		var ds = new DeferStack();
		switch (ds.push(0, 1, [0])) { case Ok(_): case Err(_): check(false, "push defer"); }

		var fn = makeFlatFn(0, "movePinned", 0, 1, [
			BbcWriter.OP_MOVE_LOCAL,
			BbcWriter.OP_RETURN_EXPR
		], [0, 0], [0, 0]);
		var slots = new VmL1Slots(8, cfg.config.pageSize);
		switch (VmExec.execFunctionEx(fn, slots, makeMeter(), heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, null, 1024, null, ds)) {
			case Ok(_):
				// move_local retained while defer pinned, then OP_RETURN_EXPR popped defer and released local slot 0.
				checkEqInt(slots.top, 1, "move_local pushed return value");
				checkEqInt(slots.tags[0], VmMemory.TAG_HEAP_REF, "return value is HeapRef");
				checkEqInt(ds.depth(), 0, "deferStack cleared on OP_RETURN_EXPR");
				checkEqInt(locals.tags[0], VmMemory.TAG_UNIT, "local slot 0 released on frame exit");
				checkEqInt(heap.liveObjects, 1, "L2 object still live via return value after frame exit");
				VmExecCallFrame.sweepOperandStack(slots, 0, slices, heap);
				checkEqInt(heap.liveObjects, 0, "liveObjects == 0 after return value released");
			case Err(e):
				check(false, "exec movePinned failed: " + e.message);
		}
	}

	static function testPanicUnwindNestedFramesAndArenaIsolation():Void {
		var cfg = defaultCfg();
		// VM Instance A (will panic across 3 nested frames)
		var heapA = makeHeap();
		var arA = makeArena(heapA);
		var refOuter = allocStr(heapA, "outer-owned");
		var refInner = allocStr(heapA, "inner-owned");
		var hA = arA.table.allocSlot(arA.arenaId, VmMemory.TAG_I32, 42, 0);
		check(switch (hA) { case Ok(_): true; case Err(_): false; }, "arena A slot allocated");
		checkEqInt(heapA.liveObjects, 2, "heapA has 2 live objects before panic");
		checkEqInt(arA.table.liveCount(arA.arenaId), 1, "arenaA has 1 live slot before panic");

		// VM Instance B (sibling, must remain completely untouched)
		var heapB = makeHeap();
		var arB = makeArena(heapB);
		var refB = allocStr(heapB, "sibling-safe");
		var hB = arB.table.allocSlot(arB.arenaId, VmMemory.TAG_I32, 99, 0);
		check(switch (hB) { case Ok(_): true; case Err(_): false; }, "arena B slot allocated");

		var dsA = new DeferStack();
		switch (dsA.push(0, 1, [0])) { case Ok(_): case Err(_): check(false, "push dsA 0"); }
		switch (dsA.push(1, 1, [0])) { case Ok(_): case Err(_): check(false, "push dsA 1"); }

		// fn 0 -> calls fn 1 -> enters fault_boundary -> calls fn 2 -> panic("boom")
		// OP_CALL pushes callee fnIdx on stack with arg0 = CALL_DIRECT (0), arg1 = argCount.
		var fn0Fixed = makeFlatFn(0, "root", 0, 1, [
			BbcWriter.OP_LOCAL_GET,
			BbcWriter.OP_CONST_I32,
			BbcWriter.OP_CALL,
			BbcWriter.OP_RETURN_EXPR
		], [0, 1, BbcWriter.CALL_DIRECT, 0], [0, 0, 1, 0]);
		var fn1Fixed = makeFlatFn(1, "mid", 1, 2, [
			BbcWriter.OP_FAULT_BOUNDARY,
			BbcWriter.OP_CONST_STRING,
			BbcWriter.OP_LOCAL_LET,
			BbcWriter.OP_CONST_I32,
			BbcWriter.OP_CALL,
			BbcWriter.OP_FAULT_BOUNDARY,
			BbcWriter.OP_RETURN_EXPR
		], [BbcWriter.FAULT_ENTER, 0, 1, 2, BbcWriter.CALL_DIRECT, BbcWriter.FAULT_EXIT, 0], [5, 0, 0, 0, 0, 0, 0], [makeStrConst("mid-temp")]);
		var fn2Fixed = makeFlatFn(2, "leafPanic", 0, 1, [
			BbcWriter.OP_CONST_STRING,
			BbcWriter.OP_LOCAL_LET,
			BbcWriter.OP_CONST_STRING,
			BbcWriter.OP_PANIC
		], [0, 0, 0, 0], [0, 0, 0, 0], [makeStrConst("boom")]);
		var modA = makeFlatMod([fn0Fixed, fn1Fixed, fn2Fixed]);

		var localsA = new VmL1Slots(1, cfg.config.pageSize);
		switch (localsA.pushHeapRef(refOuter)) { case Ok(_): case Err(_): check(false, "push refOuter"); }
		var slotsA = new VmL1Slots(16, cfg.config.pageSize);
		// Release refInner before running so the test checks refOuter, mid-temp, and boom are all freed.
		heapA.decRef(refInner);

		switch (VmExec.execModuleEx(modA, 0, cfg, makeMeter(), heapA, localsA, null, null, new VmSliceTable(), VmMemory.MAX_FRAME_BYTES, arA.table, arA.arenaId, null, null, null, 1024, null, dsA)) {
			case Err(e):
				checkEqStr(VmExec.errorCodeName(e.code), "VM_EXEC_PANIC", "panic bypasses fault_boundary");
				checkEqStr(e.message, "boom", "panic message preserved");
				checkEqInt(dsA.depth(), 0, "dsA cleared on panic trap");
				checkEqInt(arA.table.liveCount(arA.arenaId), 0, "arenaA dropped in O(1) on panic");
				// Note: localsA is caller-owned (ownsEntryLocals == false), so caller releases its own slot.
				VmExecCallFrame.releaseFrameLocals(localsA, 1, new VmSliceTable(), heapA);
				checkEqInt(heapA.liveObjects, 0, "heapA liveObjects == 0 after panic unwind");
			case Ok(_):
				check(false, "panic should have trapped VM A");
		}

		// Verify sibling VM B is unaffected and runs cleanly
		checkEqInt(heapB.liveObjects, 1, "sibling heapB unaffected");
		checkEqInt(arB.table.liveCount(arB.arenaId), 1, "sibling arenaB unaffected");
		var fnB = makeFlatFn(0, "okFn", 0, 0, [
			BbcWriter.OP_CONST_I32,
			BbcWriter.OP_RETURN_EXPR
		], [77, 0], [0, 0]);
		var modB = makeFlatMod([fnB]);
		switch (VmExec.execModuleEx(modB, 0, cfg, makeMeter(), heapB, null, null, null, new VmSliceTable(), VmMemory.MAX_FRAME_BYTES, arB.table, arB.arenaId)) {
			case Ok(res):
				checkEqInt(res.slots.top, 1, "sibling VM B returned 1 value");
				checkEqInt(res.slots.lo[0], 77, "sibling VM B returned 77");
			case Err(e):
				check(false, "sibling VM B should succeed: " + e.message);
		}
		heapB.decRef(refB);
		checkEqInt(heapB.liveObjects, 0, "heapB clean after test");
	}

	static function testFuelExhaustedTrapUnwind():Void {
		var cfg = defaultCfg();
		var heap = makeHeap();
		var ar = makeArena(heap);
		switch (ar.table.allocSlot(ar.arenaId, VmMemory.TAG_I32, 123, 0)) {
			case Ok(_):
			case Err(e): check(false, "alloc arena slot: " + e.message);
		}
		var ds = new DeferStack();
		switch (ds.push(0, 1, [0])) { case Ok(_): case Err(_): check(false, "push ds"); }

		// Infinite while loop with an L2 string allocated in local 0
		var fn = makeFlatFn(0, "burnFuel", 0, 1, [
			BbcWriter.OP_CONST_STRING, // 0
			BbcWriter.OP_LOCAL_LET,    // 1
			BbcWriter.OP_CONST_BOOL,   // 2
			BbcWriter.OP_WHILE_LOOP,   // 3 (back edge -> 2 while true)
			BbcWriter.OP_RETURN_EXPR   // 4
		], [0, 0, 1, 2, 0], [0, 0, 0, 0, 0], [makeStrConst("fuel-temp")]);
		var mod = makeFlatMod([fn]);
		var meter = makeMeter(25);
		switch (VmExec.execModuleEx(mod, 0, cfg, meter, heap, null, null, null, new VmSliceTable(), VmMemory.MAX_FRAME_BYTES, ar.table, ar.arenaId, null, null, null, 1024, null, ds)) {
			case Err(e):
				checkEqStr(VmExec.errorCodeName(e.code), "VM_EXEC_FUEL_EXHAUSTED", "fuel exhaustion trapped");
				checkEqInt(heap.liveObjects, 0, "liveObjects == 0 after fuel exhaustion");
				checkEqInt(ds.depth(), 0, "DeferStack cleared on fuel exhaustion");
				checkEqInt(ar.table.liveCount(ar.arenaId), 0, "L3 arena dropped on fuel exhaustion");
			case Ok(_):
				check(false, "infinite loop should exhaust fuel");
		}
	}

	static function testUnwindTrapReport():Void {
		var cfg = defaultCfg();
		var heap = makeHeap();
		var ar = makeArena(heap);
		switch (ar.table.allocSlot(ar.arenaId, VmMemory.TAG_I32, 1, 0)) { case Ok(_): case Err(_): }
		switch (ar.table.allocSlot(ar.arenaId, VmMemory.TAG_I32, 2, 0)) { case Ok(_): case Err(_): }
		var ds = new DeferStack();
		switch (ds.push(0, 1, [])) { case Ok(_): case Err(_): }
		switch (ds.push(0, 2, [])) { case Ok(_): case Err(_): }

		var fn = makeFlatFn(0, "repFn", 0, 0, [], [], []);
		var locals = new VmL1Slots(0, cfg.config.pageSize);
		var slots = new VmL1Slots(4, cfg.config.pageSize);
		var err = {
			code: VmExec.VmExecErrorCode.VM_EXEC_PANIC,
			message: "test-report",
			fnIdx: 0,
			pc: 0,
			opcode: BbcWriter.OP_PANIC
		};
		var repKept = VmDefer.unwindTrap(err, fn, locals, [], [], new VmSliceTable(), heap, slots, 0, true, ds, ar.table, ar.arenaId, false);
		check(!repKept.arenaDropped, "trap unwind dropArenaOnTrap=false preserves arena");
		checkEqInt(ar.table.liveCount(ar.arenaId), 2, "trap unwind arena still holds 2 entries when preserved");
		checkEqInt(repKept.clearedDefers, 2, "trap unwind report clearedDefers == 2 when arena preserved");
		switch (ds.push(0, 1, [])) { case Ok(_): case Err(_): }
		switch (ds.push(0, 2, [])) { case Ok(_): case Err(_): }
		var rep = VmDefer.unwindTrap(err, fn, locals, [], [], new VmSliceTable(), heap, slots, 0, true, ds, ar.table, ar.arenaId, true);
		checkEqInt(rep.unwoundFrames, 1, "report unwoundFrames == 1");
		checkEqInt(rep.clearedDefers, 2, "report clearedDefers == 2");
		check(rep.arenaDropped, "report arenaDropped == true");
		checkEqInt(rep.arenaSlotsReclaimed, 2, "report arenaSlotsReclaimed == 2");
		checkEqInt(ar.table.liveCount(ar.arenaId), 0, "arena emptied");
	}

	static function compileBeepToFlat(src:String, modName:String):Null<FlatModule> {
		var tokens = switch (Lexer.tokenize(modName + ".beep", src)) {
			case Ok(t): t;
			case Err(e):
				check(false, modName + " lex err: " + e.message);
				return null;
		};
		var modAst = switch (Parser.parse(tokens, modName + ".beep")) {
			case Ok(m): m;
			case Err(e):
				check(false, modName + " parse err: " + e.message);
				return null;
		};
		var inputs:Array<ModuleInput> = [{
			file: modName + ".beep",
			packageName: modName,
			moduleName: modName,
			ast: modAst
		}];
		var syms = switch (TyperSymbols.build(inputs)) {
			case Ok(s): s;
			case Err(errs):
				check(false, modName + " sym err: " + (errs.length > 0 ? errs[0].message : "err"));
				return null;
		};
		var typed = switch (Typer.typeCheck(syms)) {
			case Ok(t): t;
			case Err(errs):
				check(false, modName + " type err: " + (errs.length > 0 ? ("offset " + errs[0].span.start + ": " + Typer.formatError(errs[0])) : "err"));
				return null;
		};
		var lowered = switch (TyperLowerSync.lowerProgram(syms, typed)) {
			case Ok(p): p;
			case Err(errs):
				check(false, modName + " lowerSync err: " + (errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err"));
				return null;
		};
		var bbcBytes = switch (BirToBbc.emit(lowered)) {
			case Ok(b): b;
			case Err(e):
				check(false, modName + " BirToBbc err: " + e.message);
				return null;
		};
		var decoded = switch (BbcReader.decode(bbcBytes.bytes)) {
			case Ok(d): d;
			case Err(e):
				check(false, modName + " BbcReader err: " + e.message);
				return null;
		};
		return switch (VmLower.lowerModule(decoded, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(fm): fm;
			case Err(e):
				check(false, modName + " VmLower err: " + e.message);
				return null;
		};
	}

	static function testRecoverFaultFrameClearsStaleDefers():Void {
		var cfg = defaultCfg();
		var heap = makeHeap();
		var slices = new VmSliceTable();
		var ds = new DeferStack();
		// Outer frame (depth 0) defer must survive inner recoverable fault.
		switch (ds.push(0, 1, [])) { case Ok(_): case Err(_): check(false, "push depth 0 defer"); }
		// Inner frame (depth 1) defer pinning slot 0 must be cleared by recoverFaultFrame.
		switch (ds.push(1, 1, [0])) { case Ok(_): case Err(_): check(false, "push depth 1 defer"); }

		// fn0: enter fault boundary -> call fn1 (triggers div-by-zero) -> exit boundary -> call fn2 (drops local 0)
		// If fn1's stale defer entry was NOT cleared by recoverFaultFrame, fn2's OP_DROP_LOCAL 0 would be suppressed!
		var fn0 = makeFlatFn(0, "outerRecover", 0, 1, [
			BbcWriter.OP_FAULT_BOUNDARY, // 0 enter -> exitPc 3 (rf.exitPc + 1 == 4)
			BbcWriter.OP_CONST_I32,      // 1 fn1 idx
			BbcWriter.OP_CALL,           // 2 call fn1 (recoverable fault)
			BbcWriter.OP_FAULT_BOUNDARY, // 3 exit
			BbcWriter.OP_LOCAL_LET,      // 4 store fault result value into local 0
			BbcWriter.OP_CONST_I32,      // 5 fn2 idx
			BbcWriter.OP_CALL,           // 6 call fn2
			BbcWriter.OP_RETURN_EXPR     // 7 return fn2 result (42)
		], [
			BbcWriter.FAULT_ENTER, 1, BbcWriter.CALL_DIRECT, BbcWriter.FAULT_EXIT,
			0, 2, BbcWriter.CALL_DIRECT, 0
		], [
			3, 0, 0, 0,
			0, 0, 0, 0
		]);
		// fn1: triggers recoverable integer divide by zero at callDepth 1.
		var fn1 = makeFlatFn(1, "faultingCallee", 0, 1, [
			BbcWriter.OP_CONST_I32, // 0: 10
			BbcWriter.OP_CONST_I32, // 1: 0
			BbcWriter.OP_BINOP,     // 2: 10 / 0 -> recoverable fault
			BbcWriter.OP_RETURN_EXPR
		], [10, 0, BbcWriter.BINOP_DIV, 0], [0, 0, 0, 0]);
		// fn2: allocates L2 string into local 0, executes OP_DROP_LOCAL 0, returns 42.
		// If stale defer entry from depth 1 survived, local 0 would remain pinned.
		var fn2 = makeFlatFn(2, "sameDepthDrop", 0, 1, [
			BbcWriter.OP_CONST_STRING, // 0
			BbcWriter.OP_LOCAL_LET,    // 1 -> local 0 holds HeapRef
			BbcWriter.OP_DROP_LOCAL,   // 2 -> MUST NOT be suppressed by stale depth-1 defer
			BbcWriter.OP_CONST_I32,    // 3 -> return 42
			BbcWriter.OP_RETURN_EXPR   // 4
		], [0, 0, 0, 42, 0], [0, 0, 0, 0, 0], [makeStrConst("ephemeral-after-fault")]);
		var mod = makeFlatMod([fn0, fn1, fn2]);
		switch (VmExec.execModuleEx(mod, 0, cfg, makeMeter(), heap, null, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, null, ds)) {
			case Ok(res):
				checkEqInt(res.slots.lo[0], 42, "recoverFaultFrame: fn2 completed and returned 42");
				checkEqInt(ds.countForFrame(1), 0, "recoverFaultFrame: depth 1 defer entry cleared");
				checkEqInt(ds.depth(), 0, "recoverFaultFrame: outer defer popped on entry return");
				checkEqInt(heap.liveObjects, 0, "recoverFaultFrame: zero leaked L2 objects");
			case Err(e):
				check(false, "recoverFaultFrame test failed: " + e.message);
		}
		// Verify direct callDepth 1 clearing with surviving depth 0 entry before outer returns:
		var ds2 = new DeferStack();
		switch (ds2.push(0, 1, [0])) { case Ok(_): case Err(_): check(false, "push ds2 depth 0"); }
		switch (ds2.push(1, 1, [0])) { case Ok(_): case Err(_): check(false, "push ds2 depth 1"); }
		var fn2Only = makeFlatFn(0, "onlyRecover", 0, 0, [
			BbcWriter.OP_FAULT_BOUNDARY,
			BbcWriter.OP_CONST_I32,
			BbcWriter.OP_CALL,
			BbcWriter.OP_FAULT_BOUNDARY,
			BbcWriter.OP_RETURN_EXPR
		], [BbcWriter.FAULT_ENTER, 1, BbcWriter.CALL_DIRECT, BbcWriter.FAULT_EXIT, 0], [4, 0, 0, 0, 0]);
		var mod2 = makeFlatMod([fn2Only, fn1]);
		switch (VmExec.execModuleEx(mod2, 0, cfg, makeMeter(), heap, null, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, null, 1024, null, ds2)) {
			case Ok(_):
				checkEqInt(ds2.countForFrame(1), 0, "recoverFaultFrame: stale depth 1 cleared");
				checkEqInt(ds2.depth(), 0, "recoverFaultFrame: depth 0 cleared cleanly on exit");
				checkEqInt(heap.liveObjects, 0, "recoverFaultFrame: heap clean");
			case Err(e):
				check(false, "onlyRecover failed: " + e.message);
		}
	}

	static function testEndToEndBeepDeferLifoAndValues():Void {
		// End-to-end compilation & execution through:
		// Lexer -> Parser -> TyperSymbols -> Typer -> TyperLowerSync -> BirToBbc -> BbcReader -> VmLower -> VmExec
		// Every test asserts OBSERVABLE LIFO side-effect ordering and exact return-value preservation.
		// Note: Beep enforces TEInoutAcrossSuspension (defer cannot reference an `inout` parameter),
		// so cross-return and `?`-early-exit observers use a MutArray<Int> handle backed by VmHostTable.
		var src = [
			"pub enum Result<T, E> {",
			"  Ok(T)",
			"  Err(E)",
			"}",
			// 1. Normal block exit: multiple defers must run strictly LIFO (acc == 21).
			"pub fn blockLifo() -> Int {",
			"  var acc: Int = 0",
			"  if true {",
			"    defer acc = acc * 10 + 1",
			"    defer acc = acc * 10 + 2",
			"  }",
			"  return acc",
			"}",
			// 2. Value-returning EIf branch with defers: returns pre-defer value (77) while updating acc LIFO (321).
			"pub fn testIfValuePreserved() -> Int {",
			"  var acc: Int = 0",
			"  var v: Int = if true {",
			"    defer acc = acc * 10 + 1",
			"    defer acc = acc * 10 + 2",
			"    acc = acc * 10 + 3",
			"    77",
			"  } else {",
			"    99",
			"  }",
			"  return v * 1000 + acc",
			"}",
			// 3. Nested blocks with defers: inner LIFO runs before outer LIFO (inner 2 -> 1, outer 4 -> 3 => 2143).
			"pub fn nestedBlockLifo() -> Int {",
			"  var acc: Int = 0",
			"  if true {",
			"    defer acc = acc * 10 + 3",
			"    defer acc = acc * 10 + 4",
			"    if true {",
			"      defer acc = acc * 10 + 1",
			"      defer acc = acc * 10 + 2",
			"    }",
			"  }",
			"  return acc",
			"}",
			// 4. Function `return expr` early exit + host observer: returns pre-defer expr (55), observer sees [3, 2, 1].
			"pub fn testEarlyReturnLifo() -> Int {",
			"  let log: MutArray<Int> = MutArray.new()",
			"  defer log.push(1)",
			"  defer log.push(2)",
			"  log.push(3)",
			"  return 55",
			"}",
			// 5. Loop break & continue: only loop-body defers run on continue/break, strictly LIFO; outer defer runs on outer block exit.
			"pub fn loopBreakContinueLifo() -> Int {",
			"  var acc: Int = 0",
			"  if true {",
			"    defer acc = acc * 10 + 9",
			"    var i: Int = 0",
			"    while i < 3 {",
			"      defer acc = acc * 10 + 1",
			"      defer acc = acc * 10 + 2",
			"      i = i + 1",
			"      if i == 1 {",
			"        continue",
			"      }",
			"      if i == 2 {",
			"        break",
			"      }",
			"    }",
			"  }",
			"  return acc",
			"}",
			// 6. `?` error early return: host observer receives [2, 1] when Err propagates and skips post-`?` code.
			"pub fn tryErrHelper(r: e2e_defer_lifo.Result<Int, Int>) -> e2e_defer_lifo.Result<Int, Int> {",
			"  let log: MutArray<Int> = MutArray.new()",
			"  defer log.push(1)",
			"  defer log.push(2)",
			"  let x = r?",
			"  log.push(9)",
			"  return r",
			"}",
			// 7. L2 String captured by defer across return expr: zero leaks and observer records defer.
			"pub fn l2CaptureReturn() -> String {",
			"  let log: MutArray<Int> = MutArray.new()",
			"  let s: String = \"hello-defer\"",
			"  defer log.push(11)",
			"  return s",
			"}",
			"pub fn testL2CaptureZeroLeak() -> Int {",
			"  let _got = l2CaptureReturn()",
			"  return 11",
			"}"
		].join("\n");

		var fm = compileBeepToFlat(src, "e2e_defer_lifo");
		if (fm == null) {
			return;
		}
		var cfg = defaultCfg();
		var findFn = function(name:String):Int {
			var suffix = "." + name;
			var fi = 0;
			while (fi < fm.functions.length) {
				var fnName = fm.functions[fi].name;
				if (fnName == name || (fnName.length > suffix.length && fnName.substr(fnName.length - suffix.length) == suffix)) {
					return fm.functions[fi].fnIdx;
				}
				fi = fi + 1;
			}
			return -1;
		};

		var makeTraceHost = function(trace:Array<Int>):VmHostTable {
			var ht = new VmHostTable();
			var fi = 0;
			while (fi < fm.functions.length) {
				var ps = fm.functions[fi].poolStrings;
				var pi = 0;
				while (pi < ps.length) {
					if (ps[pi].indexOf("push") >= 0) {
						ht.register(pi, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, meter:VmSandboxMeter):Result<VmSavedSlot, VmExec.VmExecError> {
							// args[0] is recv (MutArray), args[1] is pushed value.
							if (args.length > 1) {
								trace.push(args[1].lo);
							} else if (args.length > 0) {
								trace.push(args[0].lo);
							}
							return Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						});
					}
					pi = pi + 1;
				}
				fi = fi + 1;
			}
			return ht;
		};

		var formatTrace = function(t:Array<Int>):String {
			var parts:Array<String> = [];
			var i = 0;
			while (i < t.length) {
				parts.push(Std.string(t[i]));
				i = i + 1;
			}
			return "[" + parts.join(",") + "]";
		};

		var runExpect = function(name:String, expected:Int, label:String, expectedTrace:Null<String>):Void {
			var idx = findFn(name);
			check(idx >= 0, name + " compiled into FlatModule");
			if (idx < 0) return;
			var heap = makeHeap();
			var ds = new DeferStack();
			var trace:Array<Int> = [];
			var ht = makeTraceHost(trace);
			switch (VmExec.execModuleEx(fm, idx, cfg, makeMeter(), heap, null, null, null, new VmSliceTable(), VmMemory.MAX_FRAME_BYTES, null, 0, null, null, ht, 1024, null, ds)) {
				case Ok(res):
					var retIdx = res.stats.stackTop > 0 ? res.stats.stackTop - 1 : 0;
					checkEqInt(res.slots.lo[retIdx], expected, label);
					if (expectedTrace != null) {
						checkEqStr(formatTrace(trace), expectedTrace, name + " observable LIFO trace");
					}
					checkEqInt(ds.depth(), 0, name + " deferStack empty after exit");
					checkEqInt(heap.liveObjects, 0, name + " zero L2 leaks");
				case Err(e):
					check(false, name + " exec err: " + e.message);
			}
		};

		runExpect("blockLifo", 21, "blockLifo: multi-defer ran strictly LIFO (2 then 1)", null);
		runExpect("testIfValuePreserved", 77321, "testIfValuePreserved: EIf returned pre-defer 77 and ran defers LIFO (3, 2, 1)", null);
		runExpect("nestedBlockLifo", 2143, "nestedBlockLifo: inner LIFO (2,1) then outer LIFO (4,3)", null);
		runExpect("testEarlyReturnLifo", 55, "testEarlyReturnLifo: return expr 55 preserved", "[3,2,1]");
		runExpect("loopBreakContinueLifo", 21219, "loopBreakContinueLifo: continue (2,1), break (2,1), then outer (9)", null);
		runExpect("testL2CaptureZeroLeak", 11, "testL2CaptureZeroLeak: L2 String captured by defer and returned with zero leaks", "[11]");

		// Invoke compiled tryErrHelper with a real Result.Err(7) value via a tiny caller frame.
		var tryIdx = findFn("tryErrHelper");
		check(tryIdx >= 0, "tryErrHelper compiled into FlatModule");
		if (tryIdx >= 0) {
			var callerIdx = fm.functions.length;
			var callerFn = makeFlatFn(callerIdx, "callTryErr", 0, 0, [
				BbcWriter.OP_CONST_I32,    // 0: 7
				BbcWriter.OP_RESULT_ERR,   // 1: Result.Err(7)
				BbcWriter.OP_CONST_I32,    // 2: tryErrHelper fnIdx
				BbcWriter.OP_CALL,         // 3: call tryErrHelper(Err(7))
				BbcWriter.OP_RETURN_EXPR   // 4: return Result
			], [7, 1, tryIdx, BbcWriter.CALL_DIRECT, 0], [0, 0, 0, 1, 0]);
			var fnsWithCaller = fm.functions.copy();
			fnsWithCaller.push(callerFn);
			var fmTry = makeFlatMod(fnsWithCaller);
			var heap = makeHeap();
			var slices = new VmSliceTable();
			var ds = new DeferStack();
			var trace:Array<Int> = [];
			var ht = makeTraceHost(trace);
			switch (VmExec.execModuleEx(fmTry, callerIdx, cfg, makeMeter(), heap, null, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, ht, 1024, null, ds)) {
				case Ok(res):
					checkEqStr(formatTrace(trace), "[2,1]", "tryErrHelper observable LIFO trace on ? early return");
					checkEqInt(ds.depth(), 0, "tryErrHelper deferStack empty after exit");
					VmExecCallFrame.sweepOperandStack(res.slots, 0, slices, heap);
					checkEqInt(heap.getStats().liveObjects, 0, "tryErrHelper zero L2 leaks");
				case Err(e):
					check(false, "tryErrHelper exec err: " + e.message);
			}
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testDeferStackLifoAndScopes();
		testPopDownToScopePartialUnwind();
		testReleaseUnpinnedAfterDeferPinCounting();
		testPerceusDropLocalSuppressedByDefer();
		testPerceusMoveLocalRetainsWhenDeferPinned();
		testPanicUnwindNestedFramesAndArenaIsolation();
		testFuelExhaustedTrapUnwind();
		testUnwindTrapReport();
		testRecoverFaultFrameClearsStaleDefers();
		testEndToEndBeepDeferLifoAndValues();

		Console.log("VmExecDeferTest: " + passed + " passed, " + failed + " failed");
	}

	@:test("VmExecDeferTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmExecDeferTest failures");
		Test.ok(passed > 0, "VmExecDeferTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

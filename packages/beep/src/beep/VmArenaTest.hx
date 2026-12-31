package beep;

import std.Console;
import std.Process;
import std.Result;
import beep.VmMemory;
import beep.VmSlabHeap;
import beep.VmArena;
import std.Test;

/**
 * Positive and negative assertion suite for Track E WU-26:
 * L3 Generational (index, gen) Arena + Hard No-L3-in-L2 Enforcement.
 *
 * Zero throw/try/catch/unwrap/expect, zero default:, zero StringBuf, zero EReg.
 */
class VmArenaTest {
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

	static function expectErr<T>(res:Result<T, ArenaError>, expected:ArenaErrorCode, label:String):Void {
		var _x:Int = switch (res) {
			case Ok(_):
				failures++;
				Console.log("NEG FAIL [UNEXPECTED OK]: " + label);
				0;
			case Err(e):
				assertTrue(e.code == expected, label + " (got " + VmArena.errorCodeName(e.code) + ")");
				0;
		};
	}

	static function makeSlab():Null<VmSlabHeap> {
		var cfg = VmMemory.defaultConfig();
		return switch (VmMemory.validateConfig(cfg)) {
			case Ok(vcfg):
				new VmSlabHeap(new VmPagedMemory(vcfg));
			case Err(e):
				failures++;
				Console.log("FAIL makeSlab: " + VmMemory.errorCodeName(e.code));
				null;
		};
	}

	static function mustCreateTable(cfg:VmArenaConfig, ?slab:VmSlabHeap):Null<VmArenaTable> {
		return switch (VmArenaTable.create(cfg, slab)) {
			case Ok(t):
				passed++;
				t;
			case Err(e):
				failures++;
				Console.log("FAIL createTable: " + VmArena.errorCodeName(e.code) + " " + e.message);
				null;
		};
	}

	static function mustCreateArena(table:VmArenaTable, label:String, maxSlotsOverride:Int = -1):Int {
		return switch (table.createArena(maxSlotsOverride)) {
			case Ok(id):
				passed++;
				id;
			case Err(e):
				failures++;
				Console.log("FAIL createArena " + label + ": " + VmArena.errorCodeName(e.code) + " " + e.message);
				-1;
		};
	}

	static function mustAllocSlot(table:VmArenaTable, arenaId:Int, tag:Int, lo:Int, hi:Int, label:String):VmArenaHandle {
		return switch (table.allocSlot(arenaId, tag, lo, hi)) {
			case Ok(h):
				passed++;
				h;
			case Err(e):
				failures++;
				Console.log("FAIL allocSlot " + label + ": " + VmArena.errorCodeName(e.code) + " " + e.message);
				VmArena.nullHandle();
		};
	}

	static function testBasicLifecycle():Void {
		var table = mustCreateTable(VmArena.defaultConfig());
		if (table == null) return;

		assertTrue(table.liveArenaCount() == 0, "initial liveArenaCount is 0");
		assertTrue(table.totalLiveSlots() == 0, "initial totalLiveSlots is 0");

		var a0 = mustCreateArena(table, "a0");
		assertTrue(a0 == 0, "first arenaId is 0");
		assertTrue(table.liveArenaCount() == 1, "liveArenaCount is 1 after create");
		assertTrue(table.getArenaGen(a0) == 1, "initial arenaGen is 1");

		var h1 = mustAllocSlot(table, a0, VmMemory.TAG_I32, 42, 0, "h1");
		assertTrue(h1.arenaId == a0 && h1.arenaGen == 1 && h1.index == 0 && h1.gen == 1, "h1 starts at (0, gen=1)");
		var pair = VmArena.handleToPair(h1);
		assertTrue(pair.lo == 0 && pair.hi == 1, "handleToPair encodes (index, gen)");
		assertTrue(table.isLiveHandle(h1), "h1 is live");
		assertTrue(table.liveCount(a0) == 1, "liveCount is 1");

		var h2 = mustAllocSlot(table, a0, VmMemory.TAG_I64, 100, 200, "h2");
		assertTrue(h2.index == 1 && h2.gen == 1, "h2 is at index 1 gen 1");
		assertTrue(table.totalLiveSlots() == 2, "totalLiveSlots is 2");

		switch (table.getSlot(h1)) {
			case Ok(v):
				assertTrue(v.tag == VmMemory.TAG_I32 && v.lo == 42 && v.hi == 0, "getSlot h1 matches");
			case Err(e):
				failures++;
				Console.log("FAIL getSlot h1: " + VmArena.errorCodeName(e.code));
		};

		switch (table.setSlot(h1, VmMemory.TAG_I32, 99, 7)) {
			case Ok(ok): assertTrue(ok, "setSlot h1 ok");
			case Err(e):
				failures++;
				Console.log("FAIL setSlot h1: " + VmArena.errorCodeName(e.code));
		};

		switch (table.getSlot(h1)) {
			case Ok(v):
				assertTrue(v.tag == VmMemory.TAG_I32 && v.lo == 99 && v.hi == 7, "getSlot h1 updated");
			case Err(e):
				failures++;
				Console.log("FAIL getSlot h1 updated: " + VmArena.errorCodeName(e.code));
		};

		switch (table.freeSlot(h1)) {
			case Ok(ok): assertTrue(ok, "freeSlot h1 ok");
			case Err(e):
				failures++;
				Console.log("FAIL freeSlot h1: " + VmArena.errorCodeName(e.code));
		};
		assertTrue(!table.isLiveHandle(h1), "h1 is dead after freeSlot");
		assertTrue(table.liveCount(a0) == 1, "liveCount is 1 after freeSlot");

		switch (table.dropArena(a0)) {
			case Ok(freed): assertTrue(freed == 1, "dropArena frees 1 remaining occupied slot");
			case Err(e):
				failures++;
				Console.log("FAIL dropArena a0: " + VmArena.errorCodeName(e.code));
		};
		assertTrue(table.liveArenaCount() == 0, "liveArenaCount is 0 after drop");
		assertTrue(table.totalLiveSlots() == 0, "totalLiveSlots is 0 after drop");
		assertTrue(table.currentMemoryBytes == 0.0, "currentMemoryBytes returns to 0 after drop");
	}

	static function testStaleHandlesAndArenaReuse():Void {
		var table = mustCreateTable(VmArena.defaultConfig());
		if (table == null) return;

		var a0 = mustCreateArena(table, "a0");
		var h1 = mustAllocSlot(table, a0, VmMemory.TAG_I32, 11, 0, "h1");

		switch (table.freeSlot(h1)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL freeSlot h1: " + VmArena.errorCodeName(e.code));
		};

		expectErr(table.getSlot(h1), ARENA_STALE_HANDLE, "getSlot stale after freeSlot");
		expectErr(table.setSlot(h1, VmMemory.TAG_I32, 22, 0), ARENA_STALE_HANDLE, "setSlot stale after freeSlot");
		expectErr(table.freeSlot(h1), ARENA_STALE_HANDLE, "double free after freeSlot increments gen -> stale");

		// Reuse the same slot index -> gen must advance to 2
		var h1Reused = mustAllocSlot(table, a0, VmMemory.TAG_I32, 33, 0, "h1Reused");
		assertTrue(h1Reused.index == h1.index, "reused slot keeps same index");
		assertTrue(h1Reused.gen == 2, "reused slot advances gen to 2");
		assertTrue(table.isLiveHandle(h1Reused), "new handle h1Reused is live");
		assertTrue(!table.isLiveHandle(h1), "old handle h1 remains dead after reuse");
		expectErr(table.getSlot(h1), ARENA_STALE_HANDLE, "old handle rejected after slot reuse");

		// Drop arena and reuse arenaId -> old handle MUST remain rejected via arenaGen
		switch (table.dropArena(a0)) {
			case Ok(freed): assertTrue(freed == 1, "dropArena freed 1 slot");
			case Err(e):
				failures++;
				Console.log("FAIL dropArena a0: " + VmArena.errorCodeName(e.code));
		};
		expectErr(table.getSlot(h1Reused), ARENA_STALE_HANDLE, "handle rejected after dropArena");

		var a0New = mustCreateArena(table, "a0New");
		assertTrue(a0New == a0, "arenaId 0 reused");
		assertTrue(table.getArenaGen(a0New) == 2, "reused arenaId has arenaGen 2");
		var hNewArena = mustAllocSlot(table, a0New, VmMemory.TAG_I32, 77, 0, "hNewArena");
		assertTrue(hNewArena.arenaId == h1Reused.arenaId && hNewArena.index == h1Reused.index, "same arenaId and index in new arena");
		assertTrue(hNewArena.arenaGen == 2, "new handle has arenaGen 2");
		assertTrue(!table.isLiveHandle(h1Reused), "old arena handle rejected even after arenaId reuse");
		expectErr(table.getSlot(h1Reused), ARENA_STALE_HANDLE, "getSlot old arena handle rejected after arenaId reuse");
		expectErr(table.freeSlot(h1Reused), ARENA_STALE_HANDLE, "freeSlot old arena handle rejected after arenaId reuse");
	}

	static function testGenerationWraparoundTombstone():Void {
		var cfg = VmArena.defaultConfig();
		cfg.maxSlotsPerArena = 2;
		var table = mustCreateTable(cfg);
		if (table == null) return;

		var a0 = mustCreateArena(table, "a0");
		var h0 = mustAllocSlot(table, a0, VmMemory.TAG_I32, 1, 0, "h0");
		switch (table.setSlotGenForTest(h0, VmArena.MAX_GEN)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL setSlotGenForTest: " + VmArena.errorCodeName(e.code));
		};
		var h0Max:VmArenaHandle = {
			arenaId: h0.arenaId,
			arenaGen: h0.arenaGen,
			index: h0.index,
			gen: VmArena.MAX_GEN
		};
		assertTrue(table.isLiveHandle(h0Max), "slot at MAX_GEN is live");

		// Freeing slot at MAX_GEN must tombstone/retire it permanently (never wrap to 1)
		switch (table.freeSlot(h0Max)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL freeSlot MAX_GEN: " + VmArena.errorCodeName(e.code));
		};
		assertTrue(!table.isLiveHandle(h0Max), "retired slot is no longer live");

		// Next allocation must get index 1 (NOT recycled index 0)
		var h1 = mustAllocSlot(table, a0, VmMemory.TAG_I32, 2, 0, "h1");
		assertTrue(h1.index == 1 && h1.gen == 1, "retired slot 0 is never reused; next alloc is slot 1");

		// Arena cap reached (index 0 retired + index 1 occupied)
		expectErr(table.allocSlot(a0, VmMemory.TAG_I32, 3, 0), ARENA_LIMIT_MAX_SLOTS, "cannot reuse retired slot 0 past maxSlots");

		// Test arenaGen tombstone on dropArena
		var aCfg = VmArena.defaultConfig();
		aCfg.maxArenas = 1;
		var aTable = mustCreateTable(aCfg);
		if (aTable == null) return;
		var ar = mustCreateArena(aTable, "ar");
		switch (aTable.setArenaGenForTest(ar, VmArena.MAX_GEN)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL setArenaGenForTest: " + VmArena.errorCodeName(e.code));
		};
		switch (aTable.dropArena(ar)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL dropArena MAX_GEN: " + VmArena.errorCodeName(e.code));
		};
		assertTrue(aTable.retiredArenas == 1, "arena at MAX_GEN is permanently retired");
		expectErr(aTable.createArena(), ARENA_LIMIT_MAX_ARENAS, "retired arenaId is never reused");
	}

	static function testL2InL3OwnershipAndNoL3InL2():Void {
		var slab = makeSlab();
		if (slab == null) return;
		var table = mustCreateTable(VmArena.defaultConfig(), slab);
		if (table == null) return;

		var objA = switch (slab.alloc(VmSlabHeap.OBJ_RECORD, 16, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				failures++;
				Console.log("FAIL slab.alloc objA: " + VmSlabHeap.errorCodeName(e.code));
				return;
		};
		var objB = switch (slab.alloc(VmSlabHeap.OBJ_RECORD, 16, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				failures++;
				Console.log("FAIL slab.alloc objB: " + VmSlabHeap.errorCodeName(e.code));
				return;
		};
		assertTrue(slab.liveObjects == 2, "2 live L2 objects initially");

		var a0 = mustCreateArena(table, "a0");
		var hA = mustAllocSlot(table, a0, VmMemory.TAG_HEAP_REF, objA, 0, "hA");
		switch (slab.getRefCount(objA)) {
			case Ok(rc): assertTrue(rc == 2, "allocSlot with L2 HeapRef increments RC to 2");
			case Err(e):
				failures++;
				Console.log("FAIL getRefCount objA: " + VmSlabHeap.errorCodeName(e.code));
		};

		// Self-overwrite preserves RC == 2
		switch (table.setSlot(hA, VmMemory.TAG_HEAP_REF, objA, 0)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL self setSlot hA: " + VmArena.errorCodeName(e.code));
		};
		switch (slab.getRefCount(objA)) {
			case Ok(rc): assertTrue(rc == 2, "self setSlot keeps RC == 2");
			case Err(e):
				failures++;
				Console.log("FAIL getRefCount objA self: " + VmSlabHeap.errorCodeName(e.code));
		};

		// Overwrite with scalar decrements RC back to 1
		switch (table.setSlot(hA, VmMemory.TAG_I32, 123, 0)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL overwrite hA with i32: " + VmArena.errorCodeName(e.code));
		};
		switch (slab.getRefCount(objA)) {
			case Ok(rc): assertTrue(rc == 1, "overwriting L2 slot with scalar decrements RC to 1");
			case Err(e):
				failures++;
				Console.log("FAIL getRefCount objA after overwrite: " + VmSlabHeap.errorCodeName(e.code));
		};

		// Store objB in slot hB, release caller ref, then freeSlot frees objB completely
		var hB = mustAllocSlot(table, a0, VmMemory.TAG_HEAP_REF, objB, 0, "hB");
		switch (slab.decRef(objB)) {
			case Ok(freedCount): assertTrue(freedCount == 0, "caller decRef objB frees 0 objects (L3 still owns ref)");
			case Err(e):
				failures++;
				Console.log("FAIL caller decRef objB: " + VmSlabHeap.errorCodeName(e.code));
		};
		switch (slab.getRefCount(objB)) {
			case Ok(rc): assertTrue(rc == 1, "caller decRef leaves RC 1 owned by L3 arena");
			case Err(e):
				failures++;
				Console.log("FAIL getRefCount objB: " + VmSlabHeap.errorCodeName(e.code));
		};
		switch (table.freeSlot(hB)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL freeSlot hB: " + VmArena.errorCodeName(e.code));
		};
		assertTrue(slab.liveObjects == 1, "freeSlot on L3 slot releases owned L2 objB (liveObjects == 1)");

		// Re-store objA in L3, release caller ref, then dropArena frees objA (zero L2 leaks!)
		var hA2 = mustAllocSlot(table, a0, VmMemory.TAG_HEAP_REF, objA, 0, "hA2");
		switch (slab.decRef(objA)) {
			case Ok(freedCount): assertTrue(freedCount == 0, "caller decRef objA frees 0 objects (L3 still owns ref)");
			case Err(e):
				failures++;
				Console.log("FAIL caller decRef objA: " + VmSlabHeap.errorCodeName(e.code));
		};
		switch (slab.getRefCount(objA)) {
			case Ok(rc): assertTrue(rc == 1, "caller decRef objA leaves RC 1 owned by L3 arena");
			case Err(e):
				failures++;
				Console.log("FAIL getRefCount objA: " + VmSlabHeap.errorCodeName(e.code));
		};
		// Hard No-L3-in-L2 enforcement check using live objC
		var objC = switch (slab.alloc(VmSlabHeap.OBJ_RECORD, 16, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				failures++;
				Console.log("FAIL slab.alloc objC: " + VmSlabHeap.errorCodeName(e.code));
				return;
		};
		expectErr(
			VmArena.assertNotArenaHandleForL2(VmMemory.TAG_ARENA_HANDLE),
			ARENA_IN_L2_FORBIDDEN,
			"assertNotArenaHandleForL2 rejects TAG_ARENA_HANDLE"
		);
		expectErr(
			VmArena.writeL2SlotChecked(slab, objC, 0, VmMemory.TAG_ARENA_HANDLE, hA2.index, hA2.gen),
			ARENA_IN_L2_FORBIDDEN,
			"writeL2SlotChecked rejects writing L3 handle into L2 object"
		);
		switch (VmArena.writeL2SlotChecked(slab, objC, 0, VmMemory.TAG_I32, 777, 0)) {
			case Ok(ok): assertTrue(ok, "writeL2SlotChecked allows L1 scalar in L2 object");
			case Err(e):
				failures++;
				Console.log("FAIL writeL2SlotChecked scalar: " + VmArena.errorCodeName(e.code));
		};
		switch (slab.readPayloadI32LE(objC, 4)) {
			case Ok(v): assertTrue(v == 777, "L2 payload readback matches 777");
			case Err(e):
				failures++;
				Console.log("FAIL readPayloadI32LE objC: " + VmSlabHeap.errorCodeName(e.code));
		};

		// dropArena frees objA; decRef frees objC -> liveObjects == 0
		switch (table.dropArena(a0)) {
			case Ok(freed): assertTrue(freed == 2, "dropArena freed hA and hA2");
			case Err(e):
				failures++;
				Console.log("FAIL dropArena a0: " + VmArena.errorCodeName(e.code));
		};
		assertTrue(slab.liveObjects == 1, "dropArena released L2 objA leaving only objC");

		// Invalid L2 ref in allocSlot fails cleanly without occupying slot
		var a1 = mustCreateArena(table, "a1");
		expectErr(
			table.allocSlot(a1, VmMemory.TAG_HEAP_REF, objA, 0),
			ARENA_L2_REF_ERROR,
			"allocSlot with freed L2 HeapRef fails cleanly"
		);
		assertTrue(table.liveCount(a1) == 0, "failed L2 incRef does not occupy arena slot");

		var _d = slab.decRef(objC);
		assertTrue(slab.liveObjects == 0, "all L2 objects cleanly released (0 leaks)");

		// P2-2 negative test: writeL2SlotChecked on 8-byte payload at offset 0 is atomic on OOB
		var objSmall = switch (slab.alloc(VmSlabHeap.OBJ_RECORD, 8, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				failures++;
				Console.log("FAIL slab.alloc objSmall: " + VmSlabHeap.errorCodeName(e.code));
				return;
		};
		switch (slab.writePayloadI32LE(objSmall, 0, 0x11223344)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL writePayloadI32LE sentinel0: " + VmSlabHeap.errorCodeName(e.code));
		};
		switch (slab.writePayloadI32LE(objSmall, 4, 0x55667788)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL writePayloadI32LE sentinel1: " + VmSlabHeap.errorCodeName(e.code));
		};
		expectErr(
			VmArena.writeL2SlotChecked(slab, objSmall, 0, VmMemory.TAG_I32, 999, 0),
			ARENA_L2_REF_ERROR,
			"writeL2SlotChecked rejects 8-byte payload at offset 0"
		);
		switch (slab.readPayloadI32LE(objSmall, 0)) {
			case Ok(v): assertTrue(v == 0x11223344, "writeL2SlotChecked OOB leaves offset 0..3 unchanged");
			case Err(e):
				failures++;
				Console.log("FAIL readPayloadI32LE sentinel0: " + VmSlabHeap.errorCodeName(e.code));
		};
		switch (slab.readPayloadI32LE(objSmall, 4)) {
			case Ok(v): assertTrue(v == 0x55667788, "writeL2SlotChecked OOB leaves offset 4..7 unchanged");
			case Err(e):
				failures++;
				Console.log("FAIL readPayloadI32LE sentinel1: " + VmSlabHeap.errorCodeName(e.code));
		};
		var _ds = slab.decRef(objSmall);
		assertTrue(slab.liveObjects == 0, "objSmall cleanly released");

		// P2-1 negative test: corrupted/already-zeroed L2 ref in arena causes dropArena
		// to return Err(ARENA_L2_REF_ERROR) while still releasing other valid L2 refs
		var aCorrupt = mustCreateArena(table, "aCorrupt");
		var objBad = switch (slab.alloc(VmSlabHeap.OBJ_RECORD, 16, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				failures++;
				Console.log("FAIL slab.alloc objBad: " + VmSlabHeap.errorCodeName(e.code));
				return;
		};
		var objGood = switch (slab.alloc(VmSlabHeap.OBJ_RECORD, 16, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				failures++;
				Console.log("FAIL slab.alloc objGood: " + VmSlabHeap.errorCodeName(e.code));
				return;
		};
		var _hBad = mustAllocSlot(table, aCorrupt, VmMemory.TAG_HEAP_REF, objBad, 0, "hBad");
		var _hGood = mustAllocSlot(table, aCorrupt, VmMemory.TAG_HEAP_REF, objGood, 0, "hGood");
		// Release caller refs for both so each has RC=1 owned by aCorrupt
		switch (slab.decRef(objBad)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL caller decRef objBad: " + VmSlabHeap.errorCodeName(e.code));
		};
		switch (slab.decRef(objGood)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL caller decRef objGood: " + VmSlabHeap.errorCodeName(e.code));
		};
		// Prematurely free objBad so its ref inside aCorrupt is now corrupted/already-zeroed
		switch (slab.decRef(objBad)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL corrupt decRef objBad: " + VmSlabHeap.errorCodeName(e.code));
		};
		assertTrue(slab.liveObjects == 1, "only objGood remains live before dropArena");
		expectErr(
			table.dropArena(aCorrupt),
			ARENA_L2_REF_ERROR,
			"dropArena returns ARENA_L2_REF_ERROR on corrupted L2 ref"
		);
		assertTrue(slab.liveObjects == 0, "dropArena still releases remaining valid L2 ref objGood");
		assertTrue(table.liveArenaCount() == 0 || table.liveCount(aCorrupt) == 0, "aCorrupt dropped cleanly despite L2 error");
	}

	static function testQuotasAndNegativeValidation():Void {
		// Invalid configs
		expectErr(
			VmArena.validateConfig({ maxArenas: 0, maxSlotsPerArena: 8, slotBytes: 16, maxMemoryBytes: 1024.0 }),
			ARENA_INVALID_CONFIG,
			"maxArenas == 0 rejected"
		);
		expectErr(
			VmArena.validateConfig({ maxArenas: 2, maxSlotsPerArena: 0, slotBytes: 16, maxMemoryBytes: 1024.0 }),
			ARENA_INVALID_CONFIG,
			"maxSlotsPerArena == 0 rejected"
		);
		expectErr(
			VmArena.validateConfig({ maxArenas: 2, maxSlotsPerArena: 8, slotBytes: 0, maxMemoryBytes: 1024.0 }),
			ARENA_INVALID_CONFIG,
			"slotBytes == 0 rejected"
		);
		expectErr(
			VmArena.validateConfig({ maxArenas: 2, maxSlotsPerArena: 8, slotBytes: 32, maxMemoryBytes: 16.0 }),
			ARENA_INVALID_CONFIG,
			"maxMemoryBytes < slotBytes rejected"
		);
		expectErr(
			VmArena.validateConfig({ maxArenas: 2, maxSlotsPerArena: 8, slotBytes: 16, maxMemoryBytes: 1.0 / 0.0 }),
			ARENA_INVALID_CONFIG,
			"maxMemoryBytes == Infinity rejected"
		);

		// maxArenas quota
		var cfg1:VmArenaConfig = { maxArenas: 2, maxSlotsPerArena: 4, slotBytes: 16, maxMemoryBytes: 1024.0 };
		var t1 = mustCreateTable(cfg1);
		if (t1 == null) return;
		var a0 = mustCreateArena(t1, "a0");
		var _a1 = mustCreateArena(t1, "a1");
		expectErr(t1.createArena(), ARENA_LIMIT_MAX_ARENAS, "maxArenas exceeded");

		// maxSlotsPerArena quota
		var _h0 = mustAllocSlot(t1, a0, VmMemory.TAG_I32, 1, 0, "s0");
		var _h1 = mustAllocSlot(t1, a0, VmMemory.TAG_I32, 2, 0, "s1");
		var _h2 = mustAllocSlot(t1, a0, VmMemory.TAG_I32, 3, 0, "s2");
		var _h3 = mustAllocSlot(t1, a0, VmMemory.TAG_I32, 4, 0, "s3");
		expectErr(t1.allocSlot(a0, VmMemory.TAG_I32, 5, 0), ARENA_LIMIT_MAX_SLOTS, "maxSlotsPerArena exceeded");

		// maxMemoryBytes quota
		var cfgMem:VmArenaConfig = { maxArenas: 2, maxSlotsPerArena: 8, slotBytes: 32, maxMemoryBytes: 64.0 };
		var tMem = mustCreateTable(cfgMem);
		if (tMem == null) return;
		var am = mustCreateArena(tMem, "am");
		var _m0 = mustAllocSlot(tMem, am, VmMemory.TAG_I32, 1, 0, "m0");
		var _m1 = mustAllocSlot(tMem, am, VmMemory.TAG_I32, 2, 0, "m1");
		expectErr(tMem.allocSlot(am, VmMemory.TAG_I32, 3, 0), ARENA_LIMIT_MEMORY, "maxMemoryBytes exceeded");

		// Null handle, OOB index, invalid arenaId, double drop
		expectErr(t1.getSlot(VmArena.nullHandle()), ARENA_INVALID_HANDLE, "null handle (gen==0) rejected");
		expectErr(
			t1.getSlot({ arenaId: 0, arenaGen: 1, index: 99, gen: 1 }),
			ARENA_OOB_INDEX,
			"out-of-bounds slot index rejected"
		);
		expectErr(
			t1.getSlot({ arenaId: 99, arenaGen: 1, index: 0, gen: 1 }),
			ARENA_INVALID_ID,
			"out-of-bounds arenaId rejected"
		);
		expectErr(t1.allocSlot(-1, VmMemory.TAG_I32, 0, 0), ARENA_INVALID_ID, "negative arenaId rejected");
		expectErr(t1.dropArena(99), ARENA_INVALID_ID, "dropArena out-of-bounds rejected");
		switch (t1.dropArena(a0)) {
			case Ok(_): passed++;
			case Err(e):
				failures++;
				Console.log("FAIL first dropArena a0: " + VmArena.errorCodeName(e.code));
		};
		expectErr(t1.dropArena(a0), ARENA_STALE_HANDLE, "double dropArena rejected");
	}

	static function testUnifiedL2L3Quota():Void {
		var memCfg = VmMemory.defaultConfig();
		memCfg.pageSize = 16384;
		memCfg.maxPages = 8;
		memCfg.maxIslandPages = 8;
		memCfg.maxMemoryBytesLo = 16384 * 4; // 64 KiB total VM quota
		memCfg.maxMemoryBytesHi = 0;
		var slab = switch (VmMemory.validateConfig(memCfg)) {
			case Ok(vc): new VmSlabHeap(new VmPagedMemory(vc));
			case Err(e):
				assertTrue(false, "unified quota validateConfig: " + e.message);
				return;
		};
		var aCfg = VmArena.defaultConfig();
		aCfg.maxSlotsPerArena = 16;
		aCfg.slotBytes = 16384;
		aCfg.maxMemoryBytes = 16384.0 * 4.0;
		var table = switch (VmArenaTable.create(aCfg, slab)) {
			case Ok(t): t;
			case Err(e):
				assertTrue(false, "unified quota create arena table: " + e.message);
				return;
		};
		var aId = switch (table.createArena()) {
			case Ok(id): id;
			case Err(e):
				assertTrue(false, "unified quota createArena: " + e.message);
				return;
		};
		// Occupy 3 * 16 KiB = 48 KiB (75%) in L3 arena first
		var k = 0;
		while (k < 3) {
			var res = table.allocSlot(aId, VmMemory.TAG_I32, k, 0);
			assertTrue(switch (res) { case Ok(_): true; case Err(_): false; }, "unified quota L3 slot " + k);
			k = k + 1;
		}
		// Now request 2 * 16 KiB (32 KiB) in L2 -> 48 + 32 > 64 KiB must OOM
		var l2Res = slab.alloc(VmSlabHeap.OBJ_LARGE, 20000, 0, 0);
		assertTrue(switch (l2Res) { case Err(e): e.code == SLAB_OOM; case Ok(_): false; }, "R6-10 unified L2+L3 quota rejects L2 allocation after L3 fills 75%");
		// Drop L3 arena -> L2 allocation now succeeds within quota
		table.dropArena(aId);
		var l2Ok = slab.alloc(VmSlabHeap.OBJ_LARGE, 20000, 0, 0);
		assertTrue(switch (l2Ok) { case Ok(_): true; case Err(_): false; }, "R6-10 L2 allocation succeeds after L3 arena dropped");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testBasicLifecycle();
		testStaleHandlesAndArenaReuse();
		testGenerationWraparoundTombstone();
		testL2InL3OwnershipAndNoL3InL2();
		testQuotasAndNegativeValidation();
		testUnifiedL2L3Quota();

		Console.log("VmArenaTest: passed=" + passed + " failures=" + failures);
	}

	@:test("VmArenaTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "VmArenaTest failures");
		Test.ok(passed > 0, "VmArenaTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

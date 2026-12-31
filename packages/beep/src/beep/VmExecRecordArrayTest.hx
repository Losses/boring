package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import std.Console;
import std.Process;
import beep.BbcWriter.BbcBodyConst;
import beep.VmArena.VmArenaHandle;
import beep.VmArena.VmArenaTable;
import beep.VmExec.VmSliceTable;
import beep.VmExecRecordArray.VmClassFieldTable;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;

/**
 * Pure Boring test suite for WU-32 Aggregate Opcodes Part 1 (0x0D-0x12):
 *   field_get, field_set, record_new, array_new, index_get, index_set.
 * Covers positive execution, CoW semantics, L3 mutable class handles,
 * immutable record rejection, stale arena handle trapping, No-L3-in-L2,
 * lowering negatives, end-to-end BbcReader->VmLower->VmExec round-trip,
 * and strict heap.liveObjects == 0 leak checks.
 */
class VmExecRecordArrayTest {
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

	static function bytesEq(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) return false;
		var i = 0;
		while (i < a.length) {
			if (a.get(i) != b.get(i)) return false;
			i = i + 1;
		}
		return true;
	}

	static function makeHeap():VmSlabHeap {
		var cfg = VmMemory.defaultConfig();
		var validated = switch (VmMemory.validateConfig(cfg)) {
			case Ok(v): v;
			case Err(e):
				Console.log("FATAL: config invalid: " + e.message);
				Process.exit(1);
				null;
		};
		var mem = new VmPagedMemory(validated);
		return new VmSlabHeap(mem);
	}

	static function makeMeter(fuel:Int = 10000):VmSandboxMeter {
		var cfg = VmSandboxMeter.defaultConfig(fuel);
		return switch (VmSandboxMeter.create(cfg)) {
			case Ok(m): m;
			case Err(_): new VmSandboxMeter(cfg);
		};
	}

	static function makeArena(heap:VmSlabHeap):{ table:VmArenaTable, arenaId:Int } {
		var acfg = VmArena.defaultConfig();
		var table = switch (VmArenaTable.create(acfg, heap)) {
			case Ok(t): t;
			case Err(e):
				Console.log("FATAL: arena create failed: " + e.message);
				Process.exit(1);
				null;
		};
		var aid = switch (table.createArena()) {
			case Ok(id): id;
			case Err(e):
				Console.log("FATAL: createArena failed: " + e.message);
				Process.exit(1);
				-1;
		};
		return { table: table, arenaId: aid };
	}

	static function writeU32LE(buf:BytesBuffer, v:Int):Void {
		BbcWriter.writeU32LE(buf, v);
	}

	static function emitI32(buf:BytesBuffer, v:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_I32);
		writeU32LE(buf, v);
	}

	static function emitStr(buf:BytesBuffer, idx:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_STRING);
		writeU32LE(buf, idx);
	}

	static function emitLocal(buf:BytesBuffer, op:Int, slot:Int):Void {
		buf.addByte(op);
		writeU32LE(buf, slot);
	}

	static function emitRecordNew(buf:BytesBuffer, fieldIds:Array<Int>):Void {
		buf.addByte(BbcWriter.OP_RECORD_NEW);
		writeU32LE(buf, fieldIds.length);
		var i = 0;
		while (i < fieldIds.length) {
			writeU32LE(buf, fieldIds[i]);
			i = i + 1;
		}
	}

	static function emitFieldGet(buf:BytesBuffer, poolIdx:Int, bodyConstIdx:Int):Void {
		buf.addByte(BbcWriter.OP_FIELD_GET);
		writeU32LE(buf, poolIdx);
		writeU32LE(buf, bodyConstIdx);
	}

	static function emitFieldSet(buf:BytesBuffer, poolIdx:Int, bodyConstIdx:Int):Void {
		buf.addByte(BbcWriter.OP_FIELD_SET);
		writeU32LE(buf, poolIdx);
		writeU32LE(buf, bodyConstIdx);
	}

	static function emitArrayNew(buf:BytesBuffer, collKind:Int, count:Int):Void {
		buf.addByte(BbcWriter.OP_ARRAY_NEW);
		buf.addByte(collKind & 0xFF);
		writeU32LE(buf, count);
	}

	static function testRecordOrderAndNestedLeakFree():Void {
		var pool = ["x", "y", "label"];
		var consts:Array<BbcBodyConst> = [
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("hello") },
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("x") },
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("y") },
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("label") }
		];

		var code = new BytesBuffer();
		emitI32(code, 10);
		emitI32(code, 20);
		emitStr(code, 0);
		emitRecordNew(code, [0, 1, 2]);
		emitLocal(code, BbcWriter.OP_LOCAL_LET, 0);
		emitLocal(code, BbcWriter.OP_LOCAL_GET, 0);
		emitFieldGet(code, 0, 1);
		emitLocal(code, BbcWriter.OP_LOCAL_GET, 0);
		emitFieldGet(code, 1, 2);
		emitLocal(code, BbcWriter.OP_LOCAL_GET, 0);
		emitFieldGet(code, 2, 3);
		emitLocal(code, BbcWriter.OP_LOCAL_LET, 1);
		emitLocal(code, BbcWriter.OP_DROP_LOCAL, 0);
		// String field still alive after record dropped
		emitLocal(code, BbcWriter.OP_MOVE_LOCAL, 1);
		emitLocal(code, BbcWriter.OP_DROP_LOCAL, 1);

		var flat = switch (VmLower.lowerCode("rec_test", 0, 0, 2, 0, code.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts, pool)) {
			case Ok(f): f;
			case Err(e):
				check(false, "record lowerCode failed: " + e.message);
				return;
		};
		var heap = makeHeap();
		var mod = { moduleName: "agg", functions: [flat], totalCompiledBytes: flat.compiledBytes, maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES };
		switch (VmExec.execModule(mod, 0, heap.cfg, makeMeter(), heap)) {
			case Err(e): check(false, "record exec failed: " + e.message);
			case Ok(res):
				checkEqInt(res.slots.top, 3, "record stack top");
				switch (res.slots.getI32(0)) {
					case Ok(v): checkEqInt(v, 10, "record field x == 10");
					case Err(e): check(false, e.message);
				}
				switch (res.slots.getI32(1)) {
					case Ok(v): checkEqInt(v, 20, "record field y == 20");
					case Err(e): check(false, e.message);
				}
				switch (res.slots.getHeapRef(2)) {
					case Ok(sRef):
						switch (VmExec.readLengthPrefixed(heap, sRef)) {
							case Ok(b): check(bytesEq(b, Bytes.ofString("hello")), "record string field == hello");
							case Err(e): check(false, e.message);
						}
						heap.decRef(sRef);
					case Err(e): check(false, e.message);
				}
				checkEqInt(heap.liveObjects, 0, "record test zero L2 leaks");
		}
	}

	static function testImmutableRecordFieldSetRejected():Void {
		var pool = ["x"];
		var consts:Array<BbcBodyConst> = [{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("x") }];
		var code = new BytesBuffer();
		emitI32(code, 7);
		emitRecordNew(code, [0]);
		emitI32(code, 99);
		emitFieldSet(code, 0, 0);

		var flat = switch (VmLower.lowerCode("rec_mut", 0, 0, 0, 0, code.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts, pool)) {
			case Ok(f): f;
			case Err(e):
				check(false, "rec_mut lower failed: " + e.message);
				return;
		};
		var heap = makeHeap();
		var mod = { moduleName: "agg", functions: [flat], totalCompiledBytes: flat.compiledBytes, maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES };
		switch (VmExec.execModule(mod, 0, heap.cfg, makeMeter(), heap)) {
			case Ok(_): check(false, "field_set on immutable record MUST fail");
			case Err(e):
				check(e.code == VM_EXEC_IMMUTABLE_RECORD, "field_set on record returns VM_EXEC_IMMUTABLE_RECORD");
		}
		checkEqInt(heap.liveObjects, 0, "immutable record reject zero L2 leaks");
	}

	static function testMutableClassHandleAndStaleTrap():Void {
		var pool = ["count", "name"];
		var consts:Array<BbcBodyConst> = [
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("old") },
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("new") },
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("count") },
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("name") }
		];
		var heap = makeHeap();
		var ar = makeArena(heap);
		var classTable = new VmClassFieldTable();
		var oldStr = switch (heap.alloc(VmSlabHeap.OBJ_STRING, 4, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				check(false, e.message);
				return;
		};
		var instIdx = classTable.createInstance([
			{ fieldPoolIdx: 0, tag: VmMemory.TAG_I32, lo: 5, hi: 0, f64: 0.0 },
			{ fieldPoolIdx: 1, tag: VmMemory.TAG_HEAP_REF, lo: oldStr, hi: 0, f64: 0.0 }
		]);
		var handle:VmArenaHandle = switch (ar.table.allocSlot(ar.arenaId, VmMemory.TAG_I32, instIdx, 0)) {
			case Ok(h): h;
			case Err(e):
				check(false, e.message);
				return;
		};

		var code = new BytesBuffer();
		emitLocal(code, BbcWriter.OP_LOCAL_GET, 0);
		emitI32(code, 42);
		emitFieldSet(code, 0, 2);
		emitLocal(code, BbcWriter.OP_LOCAL_GET, 0);
		emitFieldGet(code, 0, 2);
		emitLocal(code, BbcWriter.OP_LOCAL_GET, 0);
		emitStr(code, 1);
		emitFieldSet(code, 1, 3);
		emitLocal(code, BbcWriter.OP_LOCAL_GET, 0);
		emitFieldGet(code, 1, 3);

		var flat = switch (VmLower.lowerCode("cls_mut", 0, 0, 1, 0, code.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts, pool)) {
			case Ok(f): f;
			case Err(e):
				check(false, e.message);
				return;
		};
		var locals = new VmL1Slots(1, heap.cfg.config.pageSize);
		locals.pushArenaHandle(handle.index, handle.gen);
		var slots = new VmL1Slots(8, heap.cfg.config.pageSize);
		switch (VmExec.execFunctionEx(flat, slots, makeMeter(), heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES, ar.table, ar.arenaId, classTable)) {
			case Err(e): check(false, "class field_set/get failed: " + e.message);
			case Ok(_):
				switch (slots.getI32(0)) {
					case Ok(v): checkEqInt(v, 42, "class count mutated to 42");
					case Err(e): check(false, e.message);
				}
				switch (slots.getHeapRef(1)) {
					case Ok(sRef):
						switch (VmExec.readLengthPrefixed(heap, sRef)) {
							case Ok(b): check(bytesEq(b, Bytes.ofString("new")), "class name mutated to new");
							case Err(e): check(false, e.message);
						}
						heap.decRef(sRef);
					case Err(e): check(false, e.message);
				}
		}
		// Release remaining field ref on class instance, then free arena slot
		var flds = classTable.getFields(instIdx);
		if (flds != null) {
			heap.decRef(flds[1].lo);
		}
		ar.table.freeSlot(handle);
		checkEqInt(heap.liveObjects, 0, "class mutation zero L2 leaks");

		// Stale arena handle MUST trap VM_STALE_ARENA_HANDLE on both field_get and field_set
		var staleGet = new BytesBuffer();
		emitLocal(staleGet, BbcWriter.OP_LOCAL_GET, 0);
		emitFieldGet(staleGet, 0, 2);
		var staleGetFlat = switch (VmLower.lowerCode("stale_get", 0, 0, 1, 0, staleGet.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts, pool)) {
			case Ok(f): f;
			case Err(e):
				check(false, e.message);
				return;
		};
		var sLocals = new VmL1Slots(1, heap.cfg.config.pageSize);
		sLocals.pushArenaHandle(handle.index, handle.gen);
		var sSlots = new VmL1Slots(4, heap.cfg.config.pageSize);
		switch (VmExec.execFunctionEx(staleGetFlat, sSlots, makeMeter(), heap, sLocals, null, null, null, VmMemory.MAX_FRAME_BYTES, ar.table, ar.arenaId, classTable)) {
			case Ok(_): check(false, "stale field_get must fail");
			case Err(e): check(e.code == VM_STALE_ARENA_HANDLE, "stale field_get returns VM_STALE_ARENA_HANDLE");
		}

		var staleSet = new BytesBuffer();
		emitLocal(staleSet, BbcWriter.OP_LOCAL_GET, 0);
		emitI32(staleSet, 7);
		emitFieldSet(staleSet, 0, 2);
		var staleSetFlat = switch (VmLower.lowerCode("stale_set", 0, 0, 1, 0, staleSet.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts, pool)) {
			case Ok(f): f;
			case Err(e):
				check(false, e.message);
				return;
		};
		var sLocals2 = new VmL1Slots(1, heap.cfg.config.pageSize);
		sLocals2.pushArenaHandle(handle.index, handle.gen);
		var sSlots2 = new VmL1Slots(4, heap.cfg.config.pageSize);
		switch (VmExec.execFunctionEx(staleSetFlat, sSlots2, makeMeter(), heap, sLocals2, null, null, null, VmMemory.MAX_FRAME_BYTES, ar.table, ar.arenaId, classTable)) {
			case Ok(_): check(false, "stale field_set must fail");
			case Err(e): check(e.code == VM_STALE_ARENA_HANDLE, "stale field_set returns VM_STALE_ARENA_HANDLE");
		}
		checkEqInt(heap.liveObjects, 0, "stale handle traps zero L2 leaks");
	}

	static function testArrayCowAndBounds():Void {
		// 1. All 3 collKind values accepted
		var kinds = [BbcWriter.COLL_ARRAY, BbcWriter.COLL_MUT_ARRAY, BbcWriter.COLL_SET];
		var ki = 0;
		while (ki < kinds.length) {
			var kb = new BytesBuffer();
			emitI32(kb, 1);
			emitI32(kb, 2);
			emitArrayNew(kb, kinds[ki], 2);
			var kf = switch (VmLower.lowerCode("arr_k", 0, 0, 0, 0, kb.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null, null)) {
				case Ok(f): f;
				case Err(e):
					check(false, e.message);
					return;
			};
			var kh = makeHeap();
			var km = { moduleName: "agg", functions: [kf], totalCompiledBytes: kf.compiledBytes, maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES };
			switch (VmExec.execModule(km, 0, kh.cfg, makeMeter(), kh)) {
				case Err(e): check(false, "collKind " + kinds[ki] + " failed: " + e.message);
				case Ok(res):
					switch (res.slots.getHeapRef(0)) {
						case Ok(r): kh.decRef(r);
						case Err(e): check(false, e.message);
					}
					checkEqInt(kh.liveObjects, 0, "collKind " + kinds[ki] + " zero leaks");
			}
			ki = ki + 1;
		}

		// 2. Unique refCount == 1 mutates in-place (same HeapRef)
		var heap = makeHeap();
		var inPlace2 = new BytesBuffer();
		emitI32(inPlace2, 11);
		emitI32(inPlace2, 22);
		emitArrayNew(inPlace2, BbcWriter.COLL_MUT_ARRAY, 2);
		emitI32(inPlace2, 1);
		emitI32(inPlace2, 99);
		inPlace2.addByte(BbcWriter.OP_INDEX_SET);
		emitLocal(inPlace2, BbcWriter.OP_LOCAL_LET, 0);
		emitLocal(inPlace2, BbcWriter.OP_LOCAL_GET, 0);
		emitI32(inPlace2, 1);
		inPlace2.addByte(BbcWriter.OP_INDEX_GET);
		emitLocal(inPlace2, BbcWriter.OP_DROP_LOCAL, 0);
		var ipFlat = switch (VmLower.lowerCode("ip", 0, 0, 1, 0, inPlace2.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null, null)) {
			case Ok(f): f;
			case Err(e):
				check(false, e.message);
				return;
		};
		var ipMod = { moduleName: "agg", functions: [ipFlat], totalCompiledBytes: ipFlat.compiledBytes, maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES };
		switch (VmExec.execModule(ipMod, 0, heap.cfg, makeMeter(), heap)) {
			case Err(e): check(false, "in-place index_set failed: " + e.message);
			case Ok(res):
				switch (res.slots.getI32(0)) {
					case Ok(v): checkEqInt(v, 99, "in-place index_set updated element 1 to 99");
					case Err(e): check(false, e.message);
				}
		}
		checkEqInt(heap.liveObjects, 0, "in-place index_set zero leaks");

		// 3. Shared refCount > 1 MUST clone (original != clone, original unchanged)
		var cowCode = new BytesBuffer();
		emitI32(cowCode, 10);
		emitI32(cowCode, 20);
		emitArrayNew(cowCode, BbcWriter.COLL_ARRAY, 2);
		emitLocal(cowCode, BbcWriter.OP_LOCAL_LET, 0);
		emitLocal(cowCode, BbcWriter.OP_LOCAL_GET, 0); // refCount now 2
		emitI32(cowCode, 0);
		emitI32(cowCode, 777);
		cowCode.addByte(BbcWriter.OP_INDEX_SET); // MUST clone!
		emitLocal(cowCode, BbcWriter.OP_LOCAL_LET, 1);
		emitLocal(cowCode, BbcWriter.OP_LOCAL_GET, 0);
		emitLocal(cowCode, BbcWriter.OP_LOCAL_GET, 1);
		emitLocal(cowCode, BbcWriter.OP_LOCAL_GET, 0);
		emitI32(cowCode, 0);
		cowCode.addByte(BbcWriter.OP_INDEX_GET);
		emitLocal(cowCode, BbcWriter.OP_LOCAL_GET, 1);
		emitI32(cowCode, 0);
		cowCode.addByte(BbcWriter.OP_INDEX_GET);
		emitLocal(cowCode, BbcWriter.OP_DROP_LOCAL, 0);
		emitLocal(cowCode, BbcWriter.OP_DROP_LOCAL, 1);

		var cowFlat = switch (VmLower.lowerCode("cow", 0, 0, 2, 0, cowCode.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null, null)) {
			case Ok(f): f;
			case Err(e):
				check(false, e.message);
				return;
		};
		var cowMod = { moduleName: "agg", functions: [cowFlat], totalCompiledBytes: cowFlat.compiledBytes, maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES };
		switch (VmExec.execModule(cowMod, 0, heap.cfg, makeMeter(), heap)) {
			case Err(e): check(false, "CoW clone failed: " + e.message);
			case Ok(res):
				var r0 = switch (res.slots.getHeapRef(0)) { case Ok(r): r; case Err(_): 0; };
				var r1 = switch (res.slots.getHeapRef(1)) { case Ok(r): r; case Err(_): 0; };
				check(r0 != 0 && r1 != 0 && r0 != r1, "CoW clone produced distinct HeapRef");
				switch (res.slots.getI32(2)) {
					case Ok(v): checkEqInt(v, 10, "CoW original still 10");
					case Err(e): check(false, e.message);
				}
				switch (res.slots.getI32(3)) {
					case Ok(v): checkEqInt(v, 777, "CoW clone updated to 777");
					case Err(e): check(false, e.message);
				}
				heap.decRef(r0);
				heap.decRef(r1);
		}
		checkEqInt(heap.liveObjects, 0, "CoW clone zero L2 leaks");

		// 4. FLAG_SHARED with refCount == 1 MUST still clone
		var sharedArr = switch (heap.alloc(VmSlabHeap.OBJ_ARRAY, 4 + 8 + 20, VmSlabHeap.FLAG_HAS_CHILD_REFS | VmSlabHeap.FLAG_CONTAINS_COW | VmSlabHeap.FLAG_SHARED, 1)) {
			case Ok(r): r;
			case Err(e):
				check(false, e.message);
				return;
		};
		heap.writePayloadI32LE(sharedArr, 0, 0);
		heap.writePayloadI32LE(sharedArr, 4, 1);
		heap.writePayloadI32LE(sharedArr, 8, 0);
		heap.writePayloadI32LE(sharedArr, 12, VmMemory.TAG_I32);
		heap.writePayloadI32LE(sharedArr, 16, 5);
		var shSlots = new VmL1Slots(8, heap.cfg.config.pageSize);
		shSlots.pushHeapRef(sharedArr);
		shSlots.pushI32(0);
		shSlots.pushI32(88);
		var shSlices = new VmSliceTable();
		switch (VmExecRecordArray.execIndexSet(shSlots, makeMeter(), heap, shSlices)) {
			case Err(e): check(false, "FLAG_SHARED index_set failed: " + e.message);
			case Ok(_):
				var cloned = switch (shSlots.getHeapRef(0)) { case Ok(r): r; case Err(_): 0; };
				check(cloned != 0 && cloned != sharedArr, "FLAG_SHARED forced CoW clone even at rc=1");
				heap.decRef(cloned);
		}
		checkEqInt(heap.liveObjects, 0, "FLAG_SHARED clone zero leaks");

		// 5. OOB index_get / index_set trap VM_INDEX_OOB
		var oobGet = new BytesBuffer();
		emitI32(oobGet, 1);
		emitArrayNew(oobGet, BbcWriter.COLL_ARRAY, 1);
		emitI32(oobGet, 1);
		oobGet.addByte(BbcWriter.OP_INDEX_GET);
		var ogFlat = switch (VmLower.lowerCode("og", 0, 0, 0, 0, oobGet.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null, null)) {
			case Ok(f): f;
			case Err(e):
				check(false, e.message);
				return;
		};
		var ogMod = { moduleName: "agg", functions: [ogFlat], totalCompiledBytes: ogFlat.compiledBytes, maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES };
		switch (VmExec.execModule(ogMod, 0, heap.cfg, makeMeter(), heap)) {
			case Ok(_): check(false, "oob index_get must fail");
			case Err(e): check(e.code == VM_INDEX_OOB, "oob index_get returns VM_INDEX_OOB");
		}
		checkEqInt(heap.liveObjects, 0, "oob index_get zero leaks");

		var oobSet = new BytesBuffer();
		emitI32(oobSet, 1);
		emitArrayNew(oobSet, BbcWriter.COLL_ARRAY, 1);
		emitI32(oobSet, -1);
		emitI32(oobSet, 9);
		oobSet.addByte(BbcWriter.OP_INDEX_SET);
		var osFlat = switch (VmLower.lowerCode("os", 0, 0, 0, 0, oobSet.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null, null)) {
			case Ok(f): f;
			case Err(e):
				check(false, e.message);
				return;
		};
		var osMod = { moduleName: "agg", functions: [osFlat], totalCompiledBytes: osFlat.compiledBytes, maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES };
		switch (VmExec.execModule(osMod, 0, heap.cfg, makeMeter(), heap)) {
			case Ok(_): check(false, "oob index_set must fail");
			case Err(e): check(e.code == VM_INDEX_OOB, "oob index_set returns VM_INDEX_OOB");
		}
		checkEqInt(heap.liveObjects, 0, "oob index_set zero leaks");
	}

	static function testNoL3InL2AndLowerNegatives():Void {
		var heap = makeHeap();
		var ar = makeArena(heap);
		var h:VmArenaHandle = switch (ar.table.allocSlot(ar.arenaId, VmMemory.TAG_I32, 1, 0)) {
			case Ok(x): x;
			case Err(e):
				check(false, e.message);
				return;
		};
		var slots = new VmL1Slots(8, heap.cfg.config.pageSize);
		slots.pushArenaHandle(h.index, h.gen);
		var slices = new VmSliceTable();
		switch (VmExecRecordArray.execRecordNew(1, [0], slots, makeMeter(), heap, slices)) {
			case Ok(_): check(false, "record_new with L3 handle must fail");
			case Err(e): check(e.kind == "VM_EXEC_ARENA_IN_L2", "record_new rejects L3 handle");
		}
		slots.pushArenaHandle(h.index, h.gen);
		switch (VmExecRecordArray.execArrayNew(BbcWriter.COLL_ARRAY, 1, slots, makeMeter(), heap, slices)) {
			case Ok(_): check(false, "array_new with L3 handle must fail");
			case Err(e): check(e.kind == "VM_EXEC_ARENA_IN_L2", "array_new rejects L3 handle");
		}
		checkEqInt(heap.liveObjects, 0, "No-L3-in-L2 zero leaks");

		// Lowering negatives
		var badColl = new BytesBuffer();
		badColl.addByte(BbcWriter.OP_ARRAY_NEW);
		badColl.addByte(3);
		writeU32LE(badColl, 0);
		switch (VmLower.lowerCode("bad_coll", 0, 0, 0, 0, badColl.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null, null)) {
			case Ok(_): check(false, "invalid collKind must fail lowering");
			case Err(e): check(e.code == LOWER_INVALID_COLL_KIND, "invalid collKind returns LOWER_INVALID_COLL_KIND");
		}
		var badField = new BytesBuffer();
		emitFieldGet(badField, 99, 0);
		switch (VmLower.lowerCode("bad_field", 0, 0, 0, 0, badField.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, [{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("a") }], ["a"])) {
			case Ok(_): check(false, "OOB fieldPoolIdx must fail lowering");
			case Err(e): check(e.code == LOWER_INVALID_FIELD_INDEX, "OOB fieldPoolIdx returns LOWER_INVALID_FIELD_INDEX");
		}
		var truncRec = new BytesBuffer();
		truncRec.addByte(BbcWriter.OP_RECORD_NEW);
		writeU32LE(truncRec, 2);
		writeU32LE(truncRec, 0);
		switch (VmLower.lowerCode("trunc_rec", 0, 0, 0, 0, truncRec.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null, null)) {
			case Ok(_): check(false, "truncated record_new must fail lowering");
			case Err(e): check(e.code == LOWER_TRUNCATED_OPCODE, "truncated record_new returns LOWER_TRUNCATED_OPCODE");
		}
	}

	static function testEndToEndBbcRoundTrip():Void {
		var code = new BytesBuffer();
		emitI32(code, 3);
		emitI32(code, 4);
		emitRecordNew(code, [1, 2]);
		emitFieldGet(code, 2, 0);
		emitI32(code, 10);
		emitArrayNew(code, BbcWriter.COLL_ARRAY, 2);
		emitI32(code, 1);
		emitI32(code, 99);
		code.addByte(BbcWriter.OP_INDEX_SET);
		emitI32(code, 1);
		code.addByte(BbcWriter.OP_INDEX_GET);
		var codeBytes = code.getBytes();

		var poolBuf = new BytesBuffer();
		var strs = ["wu32_mod", "a", "b", "main", "()"];
		writeU32LE(poolBuf, strs.length);
		var si = 0;
		while (si < strs.length) {
			var sb = Bytes.ofString(strs[si]);
			writeU32LE(poolBuf, sb.length);
			poolBuf.add(sb);
			si = si + 1;
		}
		writeU32LE(poolBuf, 1);
		poolBuf.addByte(BbcWriter.SIG_FN & 0xFF);
		writeU32LE(poolBuf, 3);
		writeU32LE(poolBuf, 4);
		var poolBytes = poolBuf.getBytes();

		var metaBuf = new BytesBuffer();
		writeU32LE(metaBuf, 0);
		writeU32LE(metaBuf, 0);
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

		var bodyBuf = new BytesBuffer();
		writeU32LE(bodyBuf, 1);
		bodyBuf.addByte(BbcWriter.CONST_STRING);
		var bStr = Bytes.ofString("b");
		writeU32LE(bodyBuf, bStr.length);
		bodyBuf.add(bStr);
		writeU32LE(bodyBuf, 1);
		writeU32LE(bodyBuf, 0);
		writeU32LE(bodyBuf, 0);
		writeU32LE(bodyBuf, 0);
		writeU32LE(bodyBuf, codeBytes.length);
		bodyBuf.add(codeBytes);
		var bodyBytes = bodyBuf.getBytes();

		var secIds = [BbcWriter.SEC_META, BbcWriter.SEC_POOL, BbcWriter.SEC_BODY];
		var secPayloads = [metaBytes, poolBytes, bodyBytes];
		var headerSize = 12 + secIds.length * 16;
		var curOff = headerSize;
		var offsets:Array<Int> = [];
		var i = 0;
		while (i < secPayloads.length) {
			offsets.push(curOff);
			curOff = curOff + BbcWriter.align4(secPayloads[i].length);
			i = i + 1;
		}
		var out = new BytesBuffer();
		out.addByte(BbcWriter.MAGIC_0);
		out.addByte(BbcWriter.MAGIC_1);
		out.addByte(BbcWriter.MAGIC_2);
		out.addByte(BbcWriter.MAGIC_3);
		BbcWriter.writeU16LE(out, BbcWriter.FORMAT_VERSION);
		BbcWriter.writeU16LE(out, 0);
		writeU32LE(out, 3);
		i = 0;
		while (i < 3) {
			BbcWriter.writeU16LE(out, secIds[i]);
			BbcWriter.writeU16LE(out, 0);
			writeU32LE(out, offsets[i]);
			writeU32LE(out, secPayloads[i].length);
			writeU32LE(out, 0);
			i = i + 1;
		}
		i = 0;
		while (i < 3) {
			out.add(secPayloads[i]);
			var pad = BbcWriter.align4(secPayloads[i].length) - secPayloads[i].length;
			var p = 0;
			while (p < pad) {
				out.addByte(0);
				p = p + 1;
			}
			i = i + 1;
		}

		switch (BbcReader.decode(out.getBytes())) {
			case Err(e): check(false, "wu32 BbcReader.decode failed: " + e.code + ": " + e.message);
			case Ok(dec):
				switch (VmLower.lowerModule(dec, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
					case Err(e): check(false, "wu32 lowerModule failed: " + e.message);
					case Ok(mod):
						var heap = makeHeap();
						switch (VmExec.execModule(mod, 0, heap.cfg, makeMeter(), heap)) {
							case Err(e): check(false, "wu32 execModule failed: " + e.message);
							case Ok(res):
								switch (res.slots.getI32(0)) {
									case Ok(v): checkEqInt(v, 99, "wu32 end-to-end result == 99");
									case Err(e): check(false, e.message);
								}
								checkEqInt(heap.liveObjects, 0, "wu32 end-to-end zero L2 leaks");
						}
				}
		}
	}

	static function testNestedArrayRecordStringDrop():Void {
		var pool = ["msg", "id"];
		var consts:Array<BbcBodyConst> = [
			{ kind: BbcWriter.CONST_STRING, data: Bytes.ofString("nested_payload") }
		];

		var code = new BytesBuffer();
		emitStr(code, 0);
		emitI32(code, 42);
		emitRecordNew(code, [0, 1]);
		emitArrayNew(code, BbcWriter.COLL_ARRAY, 1);
		emitLocal(code, BbcWriter.OP_LOCAL_LET, 0);
		emitLocal(code, BbcWriter.OP_DROP_LOCAL, 0);
		emitI32(code, 77);

		var flat = switch (VmLower.lowerCode("nested_drop_test", 0, 0, 1, 0, code.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts, pool)) {
			case Ok(f): f;
			case Err(e):
				check(false, "nested drop lowerCode failed: " + e.message);
				return;
		};
		var heap = makeHeap();
		var mod = { moduleName: "agg_nested", functions: [flat], totalCompiledBytes: flat.compiledBytes, maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES };
		switch (VmExec.execModule(mod, 0, heap.cfg, makeMeter(), heap)) {
			case Err(e): check(false, "nested drop exec failed: " + e.message);
			case Ok(res):
				checkEqInt(res.slots.top, 1, "nested drop stack top");
				switch (res.slots.getI32(0)) {
					case Ok(v): checkEqInt(v, 77, "nested drop sentinel == 77");
					case Err(e): check(false, e.message);
				}
				checkEqInt(heap.liveObjects, 0, "nested Array->Record->String drop zero L2 leaks");
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;

		testRecordOrderAndNestedLeakFree();
		testImmutableRecordFieldSetRejected();
		testMutableClassHandleAndStaleTrap();
		testArrayCowAndBounds();
		testNoL3InL2AndLowerNegatives();
		testEndToEndBbcRoundTrip();
		testNestedArrayRecordStringDrop();

		var total = passed + failed;
		Console.log("VmExecRecordArrayTest: " + Std.string(passed) + "/" + Std.string(total) + " passed, " + Std.string(failed) + " failed");
	}

	@:test("VmExecRecordArrayTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmExecRecordArrayTest failures");
		Test.ok(passed > 0, "VmExecRecordArrayTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

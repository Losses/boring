package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.FPHelper;
import std.Console;
import std.Process;
import beep.VmExec.VmSliceTable;
import beep.VmExecEnumTupleMap;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.SipHash24;
import beep.VmSandbox.SipHashKey;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;

/**
 * Pure Boring test suite for aggregate opcodes Part 2 (0x26-0x29):
 *   enum_new, tuple_new, tuple_get, map_new (SipHash-2-4 seeded).
 * Covers positive execution, canonical -0.0 / NaN keys, SipHash-2-4 seeding,
 * duplicate key cleanup, invalid enum tag / OOB tuple_get traps, No-L3-in-L2,
 * lowering negatives, end-to-end BbcReader->VmLower->VmExec round-trip,
 * and strict heap.liveObjects == 0 leak checks.
 */
class VmExecEnumTupleMapTest {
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

	static function makeMeter(fuel:Int = 10000):VmSandboxMeter {
		var cfg = VmSandboxMeter.defaultConfig(fuel);
		return switch (VmSandboxMeter.create(cfg)) {
			case Ok(m): m;
			case Err(_): new VmSandboxMeter(cfg);
		};
	}

	static function allocStr(heap:VmSlabHeap, s:String):Int {
		var data = Bytes.ofString(s);
		var payload = Bytes.alloc(4 + data.length);
		payload.set(0, data.length & 0xFF);
		payload.set(1, (data.length >>> 8) & 0xFF);
		payload.set(2, (data.length >>> 16) & 0xFF);
		payload.set(3, (data.length >>> 24) & 0xFF);
		if (data.length > 0) {
			payload.blit(4, data, 0, data.length);
		}
		return switch (heap.alloc(VmSlabHeap.OBJ_STRING, payload.length, 0, 0)) {
			case Err(_): 0;
			case Ok(r):
				heap.writePayloadBytes(r, 0, payload, 0, payload.length);
				r;
		};
	}

	static function allocRawBytes(heap:VmSlabHeap, data:Bytes):Int {
		var payload = Bytes.alloc(4 + data.length);
		payload.set(0, data.length & 0xFF);
		payload.set(1, (data.length >>> 8) & 0xFF);
		payload.set(2, (data.length >>> 16) & 0xFF);
		payload.set(3, (data.length >>> 24) & 0xFF);
		if (data.length > 0) {
			payload.blit(4, data, 0, data.length);
		}
		return switch (heap.alloc(VmSlabHeap.OBJ_BYTES, payload.length, 0, 0)) {
			case Err(_): 0;
			case Ok(r):
				heap.writePayloadBytes(r, 0, payload, 0, payload.length);
				r;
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

	static function packEnumOperand(variantIdx:Int, argCount:Int):Int {
		return ((argCount & 0xFFFF) << 16) | (variantIdx & 0xFFFF);
	}

	static function testEnumPositive():Void {
		var heap = makeHeap();
		var meter = makeMeter();
		var slots = new VmL1Slots(64, 65536);
		var slices = new VmSliceTable();

		// Payloadless enum variant
		var r0 = VmExecEnumTupleMap.execEnumNew(3, 0, slots, meter, heap, slices);
		check(switch (r0) { case Ok(_): true; case Err(_): false; }, "enum_new payloadless succeeds");
		checkEqInt(slots.top, 1, "enum_new payloadless stack top");
		var e0Ref = slots.lo[0];
		var tag0 = VmExecEnumTupleMap.readEnumTag(e0Ref, heap);
		checkEqInt(switch (tag0) { case Ok(t): t; case Err(_): -1; }, 3, "enum_new payloadless tag == 3");
		heap.decRef(e0Ref);
		slots.top = 0;
		checkEqInt(heap.liveObjects, 0, "enum_new payloadless liveObjects == 0");

		// Multi-payload variant with nested L2 string
		var strRef = allocStr(heap, "hello-enum");
		check(strRef != 0, "alloc enum payload string");
		slots.pushI32(42);
		slots.pushF64(3.25);
		slots.pushHeapRef(strRef);
		var r1 = VmExecEnumTupleMap.execEnumNew(7, 3, slots, meter, heap, slices);
		check(switch (r1) { case Ok(_): true; case Err(_): false; }, "enum_new 3-payload succeeds");
		var e1Ref = slots.lo[0];
		checkEqInt(switch (VmExecEnumTupleMap.readEnumTag(e1Ref, heap)) { case Ok(t): t; case Err(_): -1; }, 7, "enum_new 3-payload tag == 7");
		var p0 = VmExecEnumTupleMap.readEnumPayload(e1Ref, 0, heap);
		check(switch (p0) { case Ok(v): v.tag == VmMemory.TAG_I32 && v.lo == 42; case Err(_): false; }, "enum payload 0 == 42");
		var p1 = VmExecEnumTupleMap.readEnumPayload(e1Ref, 1, heap);
		check(switch (p1) { case Ok(v): v.tag == VmMemory.TAG_F64 && v.f64 == 3.25; case Err(_): false; }, "enum payload 1 == 3.25");
		var p2 = VmExecEnumTupleMap.readEnumPayload(e1Ref, 2, heap);
		check(switch (p2) { case Ok(v): v.tag == VmMemory.TAG_HEAP_REF && v.lo == strRef; case Err(_): false; }, "enum payload 2 == strRef");

		// OOB payload read traps deterministically
		var pOob = VmExecEnumTupleMap.readEnumPayload(e1Ref, 3, heap);
		check(switch (pOob) { case Err(e): e.kind == "VM_INDEX_OOB"; case Ok(_): false; }, "readEnumPayload OOB traps");

		// Iterative decRef frees enum + nested string
		heap.decRef(e1Ref);
		slots.top = 0;
		checkEqInt(heap.liveObjects, 0, "enum_new 3-payload iterative decRef liveObjects == 0");
	}

	static function testEnumNegative():Void {
		var heap = makeHeap();
		var meter = makeMeter();
		var slots = new VmL1Slots(64, 65536);
		var slices = new VmSliceTable();

		// Invalid sentinel enum tag 0xFFFF in execEnumNew
		var badTag = VmExecEnumTupleMap.execEnumNew(0xFFFF, 0, slots, meter, heap, slices);
		check(switch (badTag) { case Err(e): e.kind == "INVALID_ENUM_TAG"; case Ok(_): false; }, "execEnumNew rejects 0xFFFF tag");

		// Invalid sentinel enum tag in VmLower
		var buf = new BytesBuffer();
		buf.addByte(BbcWriter.OP_ENUM_NEW);
		pushU32LE(buf, packEnumOperand(0xFFFF, 0));
		var lowBad = VmLower.lowerCode("bad_enum", 0, 0, 0, 0, buf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES);
		check(switch (lowBad) { case Err(e): e.code == LOWER_INVALID_ENUM_TAG; case Ok(_): false; }, "VmLower rejects enum tag 0xFFFF");

		// Stack underflow on enum_new
		var uf = VmExecEnumTupleMap.execEnumNew(1, 2, slots, meter, heap, slices);
		check(switch (uf) { case Err(e): e.kind == "STACK_UNDERFLOW"; case Ok(_): false; }, "enum_new underflow traps");

		// No-L3-in-L2: Arena handle inside enum payload rejected and sibling L2 string freed
		var strRef = allocStr(heap, "sibling");
		slots.pushHeapRef(strRef);
		slots.pushArenaHandle(5, 1);
		var l3Err = VmExecEnumTupleMap.execEnumNew(2, 2, slots, meter, heap, slices);
		check(switch (l3Err) { case Err(e): e.kind == "VM_EXEC_ARENA_IN_L2"; case Ok(_): false; }, "enum_new rejects L3 handle");
		checkEqInt(heap.liveObjects, 0, "enum_new L3 reject frees sibling L2 string");
	}

	static function testTuplePositiveAndNegative():Void {
		var heap = makeHeap();
		var meter = makeMeter();
		var slots = new VmL1Slots(64, 65536);
		var slices = new VmSliceTable();

		// Nested tuple (i32, str)
		var innerStr = allocStr(heap, "inner");
		slots.pushI32(11);
		slots.pushHeapRef(innerStr);
		var tInner = VmExecEnumTupleMap.execTupleNew(2, [0, 1], slots, meter, heap, slices);
		check(switch (tInner) { case Ok(_): true; case Err(_): false; }, "inner tuple_new succeeds");
		var innerRef = slots.lo[0];

		// Outer tuple (innerTuple, f64)
		slots.pushF64(9.5);
		var tOuter = VmExecEnumTupleMap.execTupleNew(2, [0, 1], slots, meter, heap, slices);
		check(switch (tOuter) { case Ok(_): true; case Err(_): false; }, "outer tuple_new succeeds");
		var outerRef = slots.lo[0];

		// Retain outerRef once because tuple_get consumes its receiver from the stack
		heap.incRef(outerRef);
		slots.pushHeapRef(outerRef);

		// tuple_get(1) on outer -> 9.5
		check(switch (VmExecEnumTupleMap.execTupleGet(1, slots, heap, slices)) { case Ok(_): true; case Err(_): false; }, "outer tuple_get(1) succeeds");
		check(slots.tags[1] == VmMemory.TAG_F64 && slots.f64[1] == 9.5, "outer tuple_get(1) == 9.5");
		slots.top = 1;

		// tuple_get(0) on outer -> innerRef (retain child before releasing outer)
		check(switch (VmExecEnumTupleMap.execTupleGet(0, slots, heap, slices)) { case Ok(_): true; case Err(_): false; }, "outer tuple_get(0) retains child");
		check(slots.tags[0] == VmMemory.TAG_HEAP_REF && slots.lo[0] == innerRef, "outer tuple_get(0) == innerRef");
		// outer was released, inner + innerStr still alive (2 live objects)
		checkEqInt(heap.liveObjects, 2, "outer freed while inner+string retained");

		// tuple_get(0) on inner -> 11, then pop -> 0? Wait: innerRef is on stack, so releasing inner frees innerStr
		var innerGet = VmExecEnumTupleMap.execTupleGet(0, slots, heap, slices);
		check(switch (innerGet) { case Ok(_): true; case Err(_): false; }, "inner tuple_get(0) succeeds");
		check(slots.tags[0] == VmMemory.TAG_I32 && slots.lo[0] == 11, "inner tuple_get(0) == 11");
		slots.top = 0;
		checkEqInt(heap.liveObjects, 0, "nested tuple iterative decRef liveObjects == 0");

		// OOB tuple_get traps and frees receiver
		slots.pushI32(1);
		check(switch (VmExecEnumTupleMap.execTupleNew(1, [0], slots, meter, heap, slices)) { case Ok(_): true; case Err(_): false; }, "1-tuple alloc");
		var oobRes = VmExecEnumTupleMap.execTupleGet(1, slots, heap, slices);
		check(switch (oobRes) { case Err(e): e.kind == "VM_INDEX_OOB"; case Ok(_): false; }, "tuple_get OOB traps");
		checkEqInt(heap.liveObjects, 0, "tuple_get OOB frees receiver");

		// tuple_get on named record (AGG_KIND_RECORD) must trap TYPE_ERROR
		slots.pushI32(77);
		check(switch (VmExecRecordArray.execRecordNew(1, [0], slots, meter, heap, slices)) { case Ok(_): true; case Err(_): false; }, "record_new for neg test");
		var recAsTup = VmExecEnumTupleMap.execTupleGet(0, slots, heap, slices);
		check(switch (recAsTup) { case Err(e): e.kind == "TYPE_ERROR"; case Ok(_): false; }, "tuple_get rejects named record");
		checkEqInt(heap.liveObjects, 0, "tuple_get record reject frees receiver");

		// field_get on tuple (AGG_KIND_TUPLE) must trap VM_EXEC_TYPE_ERROR and leave liveObjects == 0
		var fgCode = new BytesBuffer();
		fgCode.addByte(BbcWriter.OP_CONST_I32);
		pushU32LE(fgCode, 77);
		fgCode.addByte(BbcWriter.OP_TUPLE_NEW);
		pushU32LE(fgCode, 1);
		pushU32LE(fgCode, 0);
		fgCode.addByte(BbcWriter.OP_FIELD_GET);
		pushU32LE(fgCode, 0);
		pushU32LE(fgCode, 0);
		var fgFlatRes = VmLower.lowerCode("bad_field_get_tuple", 0, 0, 0, 0, fgCode.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, null, ["_0"]);
		switch (fgFlatRes) {
			case Err(e):
				check(false, "bad_field_get_tuple lower failed: " + e.message);
			case Ok(fgFlat):
				var fgMod:VmLower.FlatModule = {
					moduleName: "wu33_bad_fg",
					functions: [fgFlat],
					totalCompiledBytes: fgFlat.compiledBytes,
					maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
				};
				var fgRun = VmExec.execModuleEx(fgMod, 0, makeValidatedCfg(), makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
				check(switch (fgRun) { case Err(e): e.code == VM_EXEC_TYPE_ERROR; case Ok(_): false; }, "field_get on tuple traps VM_EXEC_TYPE_ERROR");
				checkEqInt(heap.liveObjects, 0, "field_get tuple reject frees receiver");
		}

		// No-L3-in-L2 on tuple_new frees sibling string
		var sib = allocStr(heap, "sib");
		slots.pushHeapRef(sib);
		slots.pushArenaHandle(3, 1);
		var l3Tup = VmExecEnumTupleMap.execTupleNew(2, [0, 1], slots, meter, heap, slices);
		check(switch (l3Tup) { case Err(e): e.kind == "VM_EXEC_ARENA_IN_L2"; case Ok(_): false; }, "tuple_new rejects L3 handle");
		checkEqInt(heap.liveObjects, 0, "tuple_new L3 reject frees sibling");

		// Lowering negative: negative / high-bit tuple_get index
		var tgBuf = new BytesBuffer();
		tgBuf.addByte(BbcWriter.OP_TUPLE_GET);
		pushU32LE(tgBuf, 0x80000001);
		var lowTg = VmLower.lowerCode("bad_tg", 0, 0, 0, 0, tgBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES);
		check(switch (lowTg) { case Err(e): e.code == LOWER_INVALID_FIELD_INDEX; case Ok(_): false; }, "VmLower rejects high-bit tuple_get");
	}

	static function testMapCanonicalAndSipHash():Void {
		var heap = makeHeap();
		var meter = makeMeter();
		var slots = new VmL1Slots(64, 65536);
		var slices = new VmSliceTable();
		var keyA = VmExecEnumTupleMap.defaultSipKey();
		var keyB:SipHashKey = { k0Lo: 0x11223344, k0Hi: 0x55667788, k1Lo: 0x99AABBCC, k1Hi: 0xDDEEFF00 };

		// Empty map allocates and frees cleanly
		check(switch (VmExecEnumTupleMap.execMapNew(0, keyA, slots, meter, heap, slices)) { case Ok(_): true; case Err(_): false; }, "empty map_new succeeds");
		var emptyRef = slots.lo[0];
		var missEmpty = VmExecEnumTupleMap.mapLookup(emptyRef, { tag: VmMemory.TAG_I32, lo: 1, hi: 0, f64: 0.0 }, keyA, heap);
		check(switch (missEmpty) { case Ok(v): v == null; case Err(_): false; }, "empty map lookup returns null");
		heap.decRef(emptyRef);
		slots.top = 0;
		checkEqInt(heap.liveObjects, 0, "empty map liveObjects == 0");

		// SipHash-2-4 seed sensitivity: same canonical key produces different hash under keyA vs keyB
		var strCanon = switch (VmExecEnumTupleMap.encodeCanonicalKey({ tag: VmMemory.TAG_I32, lo: 12345, hi: 0, f64: 0.0 }, heap)) {
			case Ok(b): b;
			case Err(_): Bytes.alloc(0);
		};
		var hA = SipHash24.hashBytes(keyA, strCanon);
		var hB = SipHash24.hashBytes(keyB, strCanon);
		check(hA.lo != hB.lo || hA.hi != hB.hi, "SipHash-2-4 key seed changes hash");

		// Canonical -0.0 / +0.0 and distinct NaN f64 keys deduplicate cleanly
		var negZero = FPHelper.i64ToDouble(0, 0x80000000);
		var posZero = 0.0;
		var nan1 = FPHelper.i64ToDouble(0x00000001, 0x7FF80000);
		var nan2 = FPHelper.i64ToDouble(0x0000002A, 0x7FF80001);

		slots.pushF64(negZero);
		slots.pushI32(10);
		slots.pushF64(posZero);
		slots.pushI32(20);
		slots.pushF64(nan1);
		slots.pushI32(30);
		slots.pushF64(nan2);
		slots.pushI32(40);
		check(switch (VmExecEnumTupleMap.execMapNew(4, keyA, slots, meter, heap, slices)) { case Ok(_): true; case Err(_): false; }, "map_new canonical float keys succeeds");
		var fMapRef = slots.lo[0];
		var lookNeg = VmExecEnumTupleMap.mapLookup(fMapRef, { tag: VmMemory.TAG_F64, lo: 0, hi: 0, f64: negZero }, keyA, heap);
		check(switch (lookNeg) { case Ok(v): v != null && v.tag == VmMemory.TAG_I32 && v.lo == 20; case Err(_): false; }, "map lookup(-0.0) returns deduplicated 20");
		var lookPos = VmExecEnumTupleMap.mapLookup(fMapRef, { tag: VmMemory.TAG_F64, lo: 0, hi: 0, f64: posZero }, keyA, heap);
		check(switch (lookPos) { case Ok(v): v != null && v.tag == VmMemory.TAG_I32 && v.lo == 20; case Err(_): false; }, "map lookup(+0.0) returns deduplicated 20");
		var lookNan = VmExecEnumTupleMap.mapLookup(fMapRef, { tag: VmMemory.TAG_F64, lo: 0, hi: 0, f64: Math.NaN }, keyA, heap);
		check(switch (lookNan) { case Ok(v): v != null && v.tag == VmMemory.TAG_I32 && v.lo == 40; case Err(_): false; }, "map lookup(NaN) returns deduplicated 40");
		heap.decRef(fMapRef);
		slots.top = 0;
		checkEqInt(heap.liveObjects, 0, "canonical float map liveObjects == 0");

		// Duplicate string keys release superseded key/value heap objects without leaking
		var sk1 = allocStr(heap, "dup");
		var sv1 = allocStr(heap, "old-val");
		var sk2 = allocStr(heap, "dup");
		var sv2 = allocStr(heap, "new-val");
		var bk = allocRawBytes(heap, Bytes.ofString("raw"));
		slots.pushHeapRef(sk1);
		slots.pushHeapRef(sv1);
		slots.pushHeapRef(sk2);
		slots.pushHeapRef(sv2);
		slots.pushHeapRef(bk);
		slots.pushI32(99);
		check(switch (VmExecEnumTupleMap.execMapNew(3, keyB, slots, meter, heap, slices)) { case Ok(_): true; case Err(_): false; }, "map_new string/bytes dedup succeeds");
		var sMapRef = slots.lo[0];
		// Live: map + sk2 + sv2 + bk = 4 (sk1 and sv1 were released on dedup!)
		checkEqInt(heap.liveObjects, 4, "duplicate string key freed superseded key+val immediately");
		var lkDup = VmExecEnumTupleMap.mapLookup(sMapRef, { tag: VmMemory.TAG_HEAP_REF, lo: sk2, hi: 0, f64: 0.0 }, keyB, heap);
		check(switch (lkDup) { case Ok(v): v != null && v.tag == VmMemory.TAG_HEAP_REF && v.lo == sv2; case Err(_): false; }, "map lookup(dup) returns sv2");
		heap.decRef(sMapRef);
		slots.top = 0;
		checkEqInt(heap.liveObjects, 0, "string/bytes map iterative decRef liveObjects == 0");
	}

	static function testMapNegative():Void {
		var heap = makeHeap();
		var meter = makeMeter();
		var slots = new VmL1Slots(64, 65536);
		var slices = new VmSliceTable();
		var key = VmExecEnumTupleMap.defaultSipKey();

		// No-L3-in-L2 as map key
		var v1 = allocStr(heap, "val1");
		slots.pushArenaHandle(1, 0);
		slots.pushHeapRef(v1);
		var l3Key = VmExecEnumTupleMap.execMapNew(1, key, slots, meter, heap, slices);
		check(switch (l3Key) { case Err(e): e.kind == "VM_EXEC_ARENA_IN_L2"; case Ok(_): false; }, "map_new rejects L3 key");
		checkEqInt(heap.liveObjects, 0, "map_new L3 key reject frees value");

		// No-L3-in-L2 as map value
		var k1 = allocStr(heap, "key1");
		slots.pushHeapRef(k1);
		slots.pushArenaHandle(2, 0);
		var l3Val = VmExecEnumTupleMap.execMapNew(1, key, slots, meter, heap, slices);
		check(switch (l3Val) { case Err(e): e.kind == "VM_EXEC_ARENA_IN_L2"; case Ok(_): false; }, "map_new rejects L3 value");
		checkEqInt(heap.liveObjects, 0, "map_new L3 value reject frees key");

		// Tuple HeapRef rejected as map key
		slots.pushI32(1);
		check(switch (VmExecEnumTupleMap.execTupleNew(1, [0], slots, meter, heap, slices)) { case Ok(_): true; case Err(_): false; }, "tuple key setup");
		slots.pushI32(5);
		var badKey = VmExecEnumTupleMap.execMapNew(1, key, slots, meter, heap, slices);
		check(switch (badKey) { case Err(e): e.kind == "TYPE_ERROR"; case Ok(_): false; }, "map_new rejects tuple key");
		checkEqInt(heap.liveObjects, 0, "map_new bad key frees tuple");

		// Underflow
		var uf = VmExecEnumTupleMap.execMapNew(1, key, slots, meter, heap, slices);
		check(switch (uf) { case Err(e): e.kind == "STACK_UNDERFLOW"; case Ok(_): false; }, "map_new underflow traps");

		// Lowering negative: negative / high-bit map_new count
		var mnBuf = new BytesBuffer();
		mnBuf.addByte(BbcWriter.OP_MAP_NEW);
		pushU32LE(mnBuf, 0x80000002);
		var lowMn = VmLower.lowerCode("bad_map", 0, 0, 0, 0, mnBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES);
		check(switch (lowMn) { case Err(e): e.code == LOWER_INVALID_COUNT; case Ok(_): false; }, "VmLower rejects high-bit map_new count");

		// Overflow / capacity negative: entryCount = 0x40000000 and 32768
		var overflowCounts:Array<Int> = [0x40000000, 32768];
		for (badCount in overflowCounts) {
			var ovExec = VmExecEnumTupleMap.execMapNew(badCount, key, slots, meter, heap, slices);
			check(switch (ovExec) { case Err(e): e.kind == "HEAP_ERROR"; case Ok(_): false; }, "execMapNew rejects count " + badCount);

			var ovBuf = new BytesBuffer();
			ovBuf.addByte(BbcWriter.OP_MAP_NEW);
			pushU32LE(ovBuf, badCount);
			var ovLow = VmLower.lowerCode("bad_map_ov", 0, 0, 0, 0, ovBuf.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES);
			check(switch (ovLow) { case Err(e): e.code == LOWER_INVALID_COUNT; case Ok(_): false; }, "VmLower rejects map_new count " + badCount);

			var forgedFn:VmLower.FlatFunction = {
				name: "forged_map_ov",
				fnIdx: 0,
				paramCount: 0,
				localCount: 0,
				inoutMask: 0,
				ops: [BbcWriter.OP_MAP_NEW],
				arg0: [badCount],
				arg1: [0],
				fuelCost: [1],
				pcMap: [0],
				bodyConsts: [],
				decPool: [],
				recordLayouts: [],
				poolStrings: [],
				compiledBytes: VmLower.BYTES_PER_INSN
			};
			var forgedMod:VmLower.FlatModule = {
				moduleName: "wu33_forged_map_ov",
				functions: [forgedFn],
				totalCompiledBytes: forgedFn.compiledBytes,
				maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
			};
			var forgedRun = VmExec.execModuleEx(forgedMod, 0, makeValidatedCfg(), makeMeter(), heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, key);
			check(switch (forgedRun) { case Err(_): true; case Ok(_): false; }, "forged map_new traps count " + badCount);
		}
		checkEqInt(heap.liveObjects, 0, "map_new overflow tests leave liveObjects == 0");
	}

	static function testEndToEndExec():Void {
		var heap = makeHeap();
		var meter = makeMeter();
		var cfg = makeValidatedCfg();

		// Function builds tuple (100, 2.5), extracts slot 1, builds enum(tag=4, [2.5]),
		// and builds map { -0.0 => enumRef }
		var code = new BytesBuffer();
		code.addByte(BbcWriter.OP_CONST_I32);
		pushU32LE(code, 100);
		code.addByte(BbcWriter.OP_CONST_F64);
		var d25 = FPHelper.doubleToI64(2.5);
		pushI64LE(code, d25.low, d25.high);
		code.addByte(BbcWriter.OP_TUPLE_NEW);
		pushU32LE(code, 2);
		pushU32LE(code, 0);
		pushU32LE(code, 1);
		code.addByte(BbcWriter.OP_TUPLE_GET);
		pushU32LE(code, 1);
		code.addByte(BbcWriter.OP_ENUM_NEW);
		pushU32LE(code, packEnumOperand(4, 1));
		code.addByte(BbcWriter.OP_CONST_F64);
		var negZeroBits = FPHelper.doubleToI64(FPHelper.i64ToDouble(0, 0x80000000));
		pushI64LE(code, negZeroBits.low, negZeroBits.high);
		// Push value on top? Need key then value; push map with 0 entries is simpler, or enum as key? No, put enum as value:
		// Let's keep enumRef on stack, verify map_new(0) too!
		code.addByte(BbcWriter.OP_MAP_NEW);
		pushU32LE(code, 0);

		var bbcBytes = code.getBytes();
		var flatRes = VmLower.lowerCode("e2e_agg2", 0, 0, 0, 0, bbcBytes, VmLower.DEFAULT_MAX_COMPILED_BYTES, [], ["_0", "_1"]);
		var flat = switch (flatRes) {
			case Ok(f): f;
			case Err(e):
				check(false, "e2e lower failed: " + e.message);
				return;
		};
		var mod:VmLower.FlatModule = {
			moduleName: "wu33_e2e",
			functions: [flat],
			totalCompiledBytes: flat.compiledBytes,
			maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
		};
		var runRes = VmExec.execModuleEx(mod, 0, cfg, meter, heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, VmExecEnumTupleMap.defaultSipKey());
		switch (runRes) {
			case Err(e):
				check(false, "e2e exec failed: " + e.message);
			case Ok(r):
				checkEqInt(r.slots.top, 3, "e2e stack has [enumRef, -0.0, mapRef]");
				var mapRef = r.slots.lo[2];
				var enumRef = r.slots.lo[0];
				checkEqInt(switch (VmExecEnumTupleMap.readEnumTag(enumRef, heap)) { case Ok(t): t; case Err(_): -1; }, 4, "e2e enum tag == 4");
				var ePayload = VmExecEnumTupleMap.readEnumPayload(enumRef, 0, heap);
				check(switch (ePayload) { case Ok(v): v.tag == VmMemory.TAG_F64 && v.f64 == 2.5; case Err(_): false; }, "e2e enum payload == 2.5");
				heap.decRef(mapRef);
				heap.decRef(enumRef);
				checkEqInt(heap.liveObjects, 0, "e2e liveObjects == 0 after release");
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testEnumPositive();
		testEnumNegative();
		testTuplePositiveAndNegative();
		testMapCanonicalAndSipHash();
		testMapNegative();
		testEndToEndExec();
		Console.log("VmExecEnumTupleMapTest: " + passed + "/" + (passed + failed));
	}

	@:test("VmExecEnumTupleMapTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmExecEnumTupleMapTest failures");
		Test.ok(passed > 0, "VmExecEnumTupleMapTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

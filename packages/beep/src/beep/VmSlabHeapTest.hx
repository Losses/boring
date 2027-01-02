package beep;

import haxe.io.Bytes;
import std.Console;
import std.Process;
import std.Result;
import beep.VmMemory;
import beep.VmSlabHeap;
import std.Test;

/**
 * Positive and negative assertion suite for Track E WU-25:
 * L2 Slab Heap Allocator (mimalloc-inspired free/local_free dual lists,
 * 32-bit >>> occupancy bitmap, geometric size classes, LargePage spans,
 * hysteresis shrink, 8-byte header with saturating 0xFFFFFFFF refCount,
 * and iterative worklist decRef).
 *
 * Zero throw/try/catch/unwrap/expect, zero default:, zero StringBuf, zero EReg.
 */
class VmSlabHeapTest {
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

	static function makeHeap(cfg:VmMemoryConfig):Null<VmSlabHeap> {
		return switch (VmMemory.validateConfig(cfg)) {
			case Ok(vcfg):
				var mem = new VmPagedMemory(vcfg);
				new VmSlabHeap(mem);
			case Err(e):
				failures++;
				Console.log("FAIL validateConfig: " + VmMemory.errorCodeName(e.code) + " " + e.message);
				null;
		};
	}

	static function mustAlloc(heap:VmSlabHeap, objTag:Int, payloadBytes:Int, label:String):Int {
		return switch (heap.alloc(objTag, payloadBytes, 0, 0)) {
			case Ok(r):
				passed++;
				r;
			case Err(e):
				failures++;
				Console.log("FAIL alloc " + label + ": " + VmSlabHeap.errorCodeName(e.code) + " " + e.message);
				0;
		};
	}

	static function expectErr<T>(res:Result<T, SlabError>, expected:SlabErrorCode, label:String):Void {
		var _x:Int = switch (res) {
			case Ok(_):
				failures++;
				Console.log("NEG FAIL [UNEXPECTED OK]: " + label);
				0;
			case Err(e):
				assertTrue(e.code == expected, label + " (got " + VmSlabHeap.errorCodeName(e.code) + ")");
				0;
		};
	}

	static function testSizeClassesAndAlignment():Void {
		var cfg = VmMemory.defaultConfig();
		var heap = makeHeap(cfg);
		if (heap == null) return;

		assertTrue(heap.sizeClasses.length == 19, "64KiB heap has 19 geometric size classes");
		assertTrue(heap.sizeClasses[0] == 16, "smallest class is 16 bytes");
		assertTrue(heap.sizeClasses[heap.sizeClasses.length - 1] == 8192, "largest class is 8192 bytes");

		var i = 0;
		var allAligned = true;
		while (i < heap.sizeClasses.length) {
			if ((heap.sizeClasses[i] % 8) != 0) {
				allAligned = false;
			}
			if (i > 0 && heap.sizeClasses[i] <= heap.sizeClasses[i - 1]) {
				allAligned = false;
			}
			i = i + 1;
		}
		assertTrue(allAligned, "all size classes strictly increasing and 8-byte aligned");

		assertTrue(heap.selectSizeClass(8) == 0, "8B -> class 0 (16B)");
		assertTrue(heap.selectSizeClass(16) == 0, "16B -> class 0 (16B)");
		assertTrue(heap.selectSizeClass(17) == 1, "17B -> class 1 (24B)");
		assertTrue(heap.selectSizeClass(24) == 1, "24B -> class 1 (24B)");
		assertTrue(heap.selectSizeClass(25) == 2, "25B -> class 2 (32B)");
		assertTrue(heap.selectSizeClass(8192) == 18, "8192B -> class 18 (8192B)");
		assertTrue(heap.selectSizeClass(8193) == -1, "8193B -> LargePage (-1)");

		// 16 KiB pageSize respects pageSize / 2 cutoff
		var cfg16 = VmMemory.defaultConfig();
		cfg16.pageSize = 16384;
		var h16 = makeHeap(cfg16);
		if (h16 != null) {
			assertTrue(h16.maxSlabSlotSize == 8192, "16KiB page maxSlabSlotSize == 8192");
		}
	}

	static function testDualListAndBitmapSignBit():Void {
		var cfg = VmMemory.defaultConfig();
		var heap = makeHeap(cfg);
		if (heap == null) return;

		// Allocate 100 small objects (payload 8B => total 16B, class 0) spanning > 3 bitmap words
		// including slot 31 (sign bit) and slot 63.
		var refs:Array<Int> = [];
		var i = 0;
		while (i < 100) {
			var r = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 8, "bm alloc " + i);
			assertTrue(r != VmSlabHeap.NULL_HEAP_REF, "alloc never returns NULL_HEAP_REF (0) at " + i);
			refs.push(r);
			i = i + 1;
		}
		assertTrue(heap.liveObjects == 100, "liveObjects == 100 after allocations");

		// Verify slot 31 (sign bit) and slot 63 are distinct and writable
		var wr31 = heap.writePayloadI32LE(refs[30], 0, 0x12345678);
		var wr63 = heap.writePayloadI32LE(refs[62], 0, -987654321);
		assertTrue(switch (wr31) { case Ok(b): b; case Err(_): false; }, "write slot 31 payload");
		assertTrue(switch (wr63) { case Ok(b): b; case Err(_): false; }, "write slot 63 payload");

		var rd31 = switch (heap.readPayloadI32LE(refs[30], 0)) { case Ok(v): v; case Err(_): 0; };
		var rd63 = switch (heap.readPayloadI32LE(refs[62], 0)) { case Ok(v): v; case Err(_): 0; };
		assertTrue(rd31 == 0x12345678, "read back slot 31 payload");
		assertTrue(rd63 == -987654321, "read back slot 63 payload");

		// Free all 100 slots onto localFreeHead
		i = 0;
		while (i < refs.length) {
			var fr = heap.free(refs[i]);
			assertTrue(switch (fr) { case Ok(b): b; case Err(_): false; }, "free slot " + i);
			i = i + 1;
		}
		assertTrue(heap.liveObjects == 0, "liveObjects == 0 after freeing 100 slots");

		// Next alloc must trigger O(1) free / local_free rotation and reuse freed slots
		var rotBefore = heap.totalRotations;
		var reused1 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 8, "reuse1");
		assertTrue(heap.totalRotations > rotBefore, "free/local_free rotation triggered on alloc");
		assertTrue(reused1 != refs[99], "anti-ABA: reused handle has new generation");
		assertTrue(heap.getHandleIndex(reused1) == heap.getHandleIndex(refs[99]), "LIFO reuse reuses handle slot index");
		expectErr(heap.getRefCount(refs[99]), SLAB_DOUBLE_FREE, "anti-ABA: stale HeapRef rejected after reuse");

		// Re-allocate remaining 99 and confirm zero new page growth
		var pagesBefore = heap.liveSlabPages;
		var j = 1;
		while (j < 100) {
			mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 8, "reuse " + j);
			j = j + 1;
		}
		assertTrue(heap.liveSlabPages == pagesBefore, "reusing 100 slots allocates zero extra pages");
		assertTrue(heap.liveObjects == 100, "liveObjects == 100 after full reuse");
	}

	static function testHeaderAndImmortalSaturation():Void {
		var cfg = VmMemory.defaultConfig();
		var heap = makeHeap(cfg);
		if (heap == null) return;

		var r = mustAlloc(heap, VmSlabHeap.OBJ_RECORD, 16, "header obj");
		assertTrue(switch (heap.getObjTag(r)) { case Ok(t): t == VmSlabHeap.OBJ_RECORD; case Err(_): false; }, "header objTag == OBJ_RECORD");
		assertTrue(switch (heap.getRefCount(r)) { case Ok(c): c == 1; case Err(_): false; }, "initial refCount == 1");
		assertTrue(switch (heap.isUnique(r)) { case Ok(u): u; case Err(_): false; }, "isUnique == true when refCount == 1");

		// markShared sets FLAG_SHARED in O(1)
		heap.markShared(r);
		assertTrue(switch (heap.getFlags(r)) { case Ok(f): (f & VmSlabHeap.FLAG_SHARED) != 0; case Err(_): false; }, "markShared sets FLAG_SHARED");

		// incRef -> 2, isUnique -> false
		assertTrue(switch (heap.incRef(r)) { case Ok(c): c == 2; case Err(_): false; }, "incRef 1 -> 2");
		assertTrue(switch (heap.isUnique(r)) { case Ok(u): !u; case Err(_): false; }, "isUnique == false when refCount == 2");

		// decRef 2 -> 1 (not freed)
		assertTrue(switch (heap.decRef(r)) { case Ok(f): f == 0; case Err(_): false; }, "decRef 2 -> 1 frees 0");
		assertTrue(switch (heap.isUnique(r)) { case Ok(u): u; case Err(_): false; }, "isUnique == true after decRef to 1");

		// Saturating immortal semantics: 0xFFFFFFFE (-2) -> incRef -> 0xFFFFFFFF (-1)
		heap.setRefCountForTest(r, VmSlabHeap.RC_MAX_MUTABLE);
		assertTrue(switch (heap.incRef(r)) { case Ok(c): c == VmSlabHeap.RC_IMMORTAL; case Err(_): false; }, "incRef(0xFFFFFFFE) saturates to 0xFFFFFFFF");
		assertTrue(switch (heap.getFlags(r)) { case Ok(f): (f & VmSlabHeap.FLAG_IMMORTAL) != 0; case Err(_): false; }, "FLAG_IMMORTAL set on saturation");
		assertTrue(switch (heap.incRef(r)) { case Ok(c): c == VmSlabHeap.RC_IMMORTAL; case Err(_): false; }, "incRef on immortal is no-op");
		assertTrue(switch (heap.decRef(r)) { case Ok(f): f == 0; case Err(_): false; }, "decRef on immortal frees 0");
		assertTrue(switch (heap.getRefCount(r)) { case Ok(c): c == VmSlabHeap.RC_IMMORTAL; case Err(_): false; }, "decRef on immortal keeps 0xFFFFFFFF");
		assertTrue(heap.liveObjects == 1, "immortal object remains live");

		// markImmortal helper
		var r2 = mustAlloc(heap, VmSlabHeap.OBJ_STRING, 12, "immortal2");
		heap.markImmortal(r2);
		assertTrue(switch (heap.decRef(r2)) { case Ok(f): f == 0; case Err(_): false; }, "markImmortal object survives decRef");
	}

	static function testDeepChainIterativeDecRef():Void {
		var cfg = VmMemory.defaultConfig();
		var heap = makeHeap(cfg);
		if (heap == null) return;

		var chainLen = 5500;
		var tail = switch (heap.allocComposite(VmSlabHeap.OBJ_RECORD, [], 0)) {
			case Ok(r): r;
			case Err(e):
				failures++;
				Console.log("FAIL deep chain tail: " + VmSlabHeap.errorCodeName(e.code));
				return;
		};
		var head = tail;
		var i = 1;
		while (i < chainLen) {
			var node = switch (heap.allocComposite(VmSlabHeap.OBJ_RECORD, [head], 0)) {
				case Ok(r): r;
				case Err(e):
					failures++;
					Console.log("FAIL deep chain node " + i + ": " + VmSlabHeap.errorCodeName(e.code));
					return;
			};
			head = node;
			i = i + 1;
		}
		assertTrue(heap.liveObjects == chainLen, "deep chain liveObjects == " + chainLen);

		// Single iterative decRef must free all 5,500 nodes with zero host recursion
		var freed = switch (heap.decRef(head)) {
			case Ok(c): c;
			case Err(e):
				failures++;
				Console.log("FAIL deep chain decRef: " + VmSlabHeap.errorCodeName(e.code));
				0;
		};
		assertTrue(freed == chainLen, "iterative decRef freed all " + chainLen + " nodes (got " + freed + ")");
		assertTrue(heap.liveObjects == 0, "liveObjects == 0 after deep chain decRef");
	}

	static function testLargePage():Void {
		// P1-1: LargePage as the very first allocation on a brand-new heap (NO anchor object)
		var cfg0 = VmMemory.defaultConfig();
		var heap0 = makeHeap(cfg0);
		if (heap0 == null) return;
		var firstLarge = mustAlloc(heap0, VmSlabHeap.OBJ_LARGE, 100 * 1024, "first-alloc large");
		assertTrue(firstLarge != VmSlabHeap.NULL_HEAP_REF, "first-alloc LargePage never returns NULL_HEAP_REF (0)");
		var firstRaw = switch (heap0.getRawAddr(firstLarge)) { case Ok(r): r; case Err(_): -1; };
		assertTrue(firstRaw == VmSlabHeap.HEADER_SIZE, "first-alloc LargePage on page 0 uses offset 8");
		assertTrue(switch (heap0.writePayloadI32LE(firstLarge, 0, 0x2468ACE0)) { case Ok(b): b; case Err(_): false; }, "first-alloc LargePage write succeeds");
		assertTrue(switch (heap0.readPayloadI32LE(firstLarge, 0)) { case Ok(v): v == 0x2468ACE0; case Err(_): false; }, "first-alloc LargePage read succeeds");
		assertTrue(switch (heap0.decRef(firstLarge)) { case Ok(f): f == 1; case Err(_): false; }, "first-alloc LargePage decRef frees cleanly");
		assertTrue(heap0.liveLargePages == 0, "first-alloc LargePage releases all span pages");

		// Edge case: 65536 - 8 payload => 65536 total + 8B page-0 reservation => 2 pages
		var cfgEdge = VmMemory.defaultConfig();
		var heapEdge = makeHeap(cfgEdge);
		if (heapEdge == null) return;
		var predictedPage0 = heapEdge.allocBytesForPayload(65536 - 8);
		assertTrue(predictedPage0 == 2 * 65536, "allocBytesForPayload includes page-0 reservation (2 pages)");
		var edgeRef = mustAlloc(heapEdge, VmSlabHeap.OBJ_LARGE, 65536 - 8, "page0 reservation bump");
		assertTrue(heapEdge.lastAllocBytes == predictedPage0, "allocBytesForPayload matches lastAllocBytes on page 0");
		assertTrue(edgeRef != VmSlabHeap.NULL_HEAP_REF, "edge LargePage ref != 0");
		assertTrue(heapEdge.liveLargePages == 2, "page-0 +8B reservation allocates extra span page (2 pages)");
		assertTrue(switch (heapEdge.writePayloadI32LE(edgeRef, 65536 - 12, 0x13579BDF)) { case Ok(b): b; case Err(_): false; }, "edge LargePage write tail i32");
		assertTrue(switch (heapEdge.readPayloadI32LE(edgeRef, 65536 - 12)) { case Ok(v): v == 0x13579BDF; case Err(_): false; }, "edge LargePage read tail i32");
		assertTrue(switch (heapEdge.decRef(edgeRef)) { case Ok(f): f == 1; case Err(_): false; }, "edge LargePage decRef frees cleanly");
		assertTrue(heapEdge.liveLargePages == 0, "edge LargePage releases both span pages");

		var cfg = VmMemory.defaultConfig();
		var heap = makeHeap(cfg);
		if (heap == null) return;

		// Ensure slab page 0 exists so LargePage gets page >= 1
		var tiny = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 8, "anchor");

		// Multi-page LargePage: 150 KiB payload => 150 KiB + 8B => 3 pages of 64 KiB
		var largeLen = 150 * 1024;
		var largeRef = mustAlloc(heap, VmSlabHeap.OBJ_LARGE, largeLen, "large 150KiB");
		assertTrue(heap.liveLargePages == 3, "150KiB+8B uses 3 LargePage span pages");
		assertTrue(switch (heap.getFlags(largeRef)) { case Ok(f): (f & VmSlabHeap.FLAG_LARGE) != 0; case Err(_): false; }, "LargePage has FLAG_LARGE");

		// Write/read across page boundary (64 KiB - 8 .. 64 KiB + 8)
		var pat = Bytes.alloc(16);
		var k = 0;
		while (k < 16) {
			pat.set(k, (k * 17 + 5) & 0xFF);
			k = k + 1;
		}
		var crossOff = 65536 - 8;
		assertTrue(switch (heap.writePayloadBytes(largeRef, crossOff, pat, 0, 16)) { case Ok(b): b; case Err(_): false; }, "write across 64KiB page boundary");
		var readBack = switch (heap.readPayloadBytes(largeRef, crossOff, 16)) {
			case Ok(b): b;
			case Err(_): Bytes.alloc(0);
		};
		var matchOk = readBack.length == 16;
		k = 0;
		while (k < 16 && matchOk) {
			if (readBack.get(k) != pat.get(k)) matchOk = false;
			k = k + 1;
		}
		assertTrue(matchOk, "read back matches across 64KiB page boundary");

		// Free LargePage via decRef releases all 3 span pages
		assertTrue(switch (heap.decRef(largeRef)) { case Ok(f): f == 1; case Err(_): false; }, "decRef frees LargePage");
		assertTrue(heap.liveLargePages == 0, "liveLargePages == 0 after LargePage free");
		heap.decRef(tiny);
	}

	static function testHysteresisShrink():Void {
		// (a) & (b): emptyRatio >= shrinkHighWatermark for shrinkIdleTicks consecutive ticks
		// resets when dipping below high watermark, then shrinks down to <= shrinkLowWatermark.
		var cfg = VmMemory.defaultConfig();
		cfg.shrinkHighWatermark = 0.70;
		cfg.shrinkLowWatermark = 0.25;
		cfg.shrinkIdleTicks = 3;
		cfg.minRetainedPages = 1;
		var heap = makeHeap(cfg);
		if (heap == null) return;

		// Allocate across 4 distinct size classes => 4 slab pages
		var r0 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 8, "cls0");
		var r1 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 200, "cls4");
		var r2 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 1000, "cls8");
		var r3 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 4000, "cls14");
		assertTrue(heap.liveSlabPages == 4, "4 distinct size classes occupy 4 slab pages");

		// Free 3 pages -> 3 empty / 4 total = 0.75 (>= 0.70 high watermark)
		heap.decRef(r1);
		heap.decRef(r2);
		heap.decRef(r3);
		assertTrue(heap.countEmptySlabPages() == 3, "3 empty slab pages after decRef");

		// Ticks 1 & 2 accumulate consecutive ticks without releasing
		assertTrue(heap.tickShrink() == 0, "tick 1 releases 0 pages");
		assertTrue(heap.tickShrink() == 0, "tick 2 releases 0 pages");
		assertTrue(heap.consecutiveShrinkTicks == 2, "consecutiveShrinkTicks == 2");

		// Drop below high watermark (re-alloc into cls4 => 2 empty / 4 = 0.50 < 0.70)
		var r1b = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 200, "cls4 refill");
		assertTrue(heap.tickShrink() == 0, "below high watermark releases 0");
		assertTrue(heap.consecutiveShrinkTicks == 0, "dipping below high watermark resets consecutiveShrinkTicks");

		// Free r1b again -> 3/4 = 0.75 >= 0.70; must wait full 3 consecutive ticks again
		heap.decRef(r1b);
		assertTrue(heap.tickShrink() == 0, "post-reset tick 1 releases 0");
		assertTrue(heap.tickShrink() == 0, "post-reset tick 2 releases 0");
		assertTrue(heap.liveSlabPages == 4, "still 4 pages before 3rd consecutive tick");

		// Tick 3: 3/4 = 0.75 -> release 1 -> 2/3 (0.67) -> release 1 -> 1/2 (0.50) -> release 1 -> 0/1 (0.0 <= 0.25)
		var rel3 = heap.tickShrink();
		assertTrue(rel3 == 3, "tick 3 releases 3 pages down to <= low watermark (got " + rel3 + ")");
		assertTrue(heap.liveSlabPages == 1, "1 live page remains after shrink");
		assertTrue(heap.countEmptySlabPages() == 0, "emptyRatio == 0.0 <= 0.25");
		heap.decRef(r0);

		// (c): minRetainedPages floor is never violated
		var cfgFloor = VmMemory.defaultConfig();
		cfgFloor.shrinkHighWatermark = 0.70;
		cfgFloor.shrinkLowWatermark = 0.25;
		cfgFloor.shrinkIdleTicks = 2;
		cfgFloor.minRetainedPages = 2;
		var hf = makeHeap(cfgFloor);
		if (hf == null) return;
		var f0 = mustAlloc(hf, VmSlabHeap.OBJ_BYTES, 8, "fl0");
		var f1 = mustAlloc(hf, VmSlabHeap.OBJ_BYTES, 200, "fl1");
		var f2 = mustAlloc(hf, VmSlabHeap.OBJ_BYTES, 1000, "fl2");
		var f3 = mustAlloc(hf, VmSlabHeap.OBJ_BYTES, 4000, "fl3");
		hf.decRef(f1);
		hf.decRef(f2);
		hf.decRef(f3);
		assertTrue(hf.tickShrink() == 0, "floor tick 1 releases 0");
		var fRel = hf.tickShrink();
		assertTrue(fRel == 2, "floor tick 2 stops at minRetainedPages=2 (got " + fRel + ")");
		assertTrue(hf.liveSlabPages == 2, "minRetainedPages floor of 2 respected");
		assertTrue(hf.tickShrink() == 0, "floor tick 3 releases 0");
		hf.decRef(f0);
	}

	static function testNegativeSafety():Void {
		var cfg = VmMemory.defaultConfig();
		var heap = makeHeap(cfg);
		if (heap == null) return;

		// Null HeapRef (0)
		expectErr(heap.getRefCount(0), SLAB_INVALID_REF, "getRefCount(0) rejected");
		expectErr(heap.free(0), SLAB_INVALID_REF, "free(0) rejected");
		expectErr(heap.decRef(0), SLAB_INVALID_REF, "decRef(0) rejected");

		// Double-free rejection
		var r = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 16, "df target");
		assertTrue(switch (heap.free(r)) { case Ok(b): b; case Err(_): false; }, "first free succeeds");
		expectErr(heap.free(r), SLAB_DOUBLE_FREE, "double free rejected");
		expectErr(heap.getRefCount(r), SLAB_DOUBLE_FREE, "access after free rejected");

		// Forged / invalid handle rejection
		var r2 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 16, "align target");
		expectErr(heap.getRefCount(r2 + 4), SLAB_INVALID_REF, "unaligned offset rejected");

		// Unallocated / freed page access
		var badPageRef = (99 << heap.cfg.pageShift);
		expectErr(heap.getRefCount(badPageRef), SLAB_INVALID_REF, "unallocated page rejected");

		// P1-2: childCount bounds validation in alloc() and iterative decRef()
		expectErr(heap.alloc(VmSlabHeap.OBJ_RECORD, 8, VmSlabHeap.FLAG_HAS_CHILD_REFS, 3), SLAB_OOB_ACCESS, "alloc rejects meta16*4 > payloadBytes");
		var compBad = switch (heap.allocComposite(VmSlabHeap.OBJ_RECORD, [], 0)) {
			case Ok(cr): cr;
			case Err(_): 0;
		};
		assertTrue(compBad != 0, "composite alloc for corrupted meta16 test");
		heap.setMeta16ForTest(compBad, 20);
		expectErr(heap.decRef(compBad), SLAB_OOB_ACCESS, "decRef rejects corrupted childCount > payloadLen");
		heap.setMeta16ForTest(compBad, 0);
		heap.decRef(compBad);

		// P1-3: resolveLiveObject() rejects refCount == 0
		var rZero = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 16, "rc0 target");
		heap.setRefCountForTest(rZero, 0);
		expectErr(heap.readPayloadI32LE(rZero, 0), SLAB_DOUBLE_FREE, "readPayloadI32LE rejects rc==0");
		expectErr(heap.readPayloadBytes(rZero, 0, 4), SLAB_DOUBLE_FREE, "readPayloadBytes rejects rc==0");
		expectErr(heap.incRef(rZero), SLAB_DOUBLE_FREE, "incRef rejects rc==0");
		expectErr(heap.decRef(rZero), SLAB_DOUBLE_FREE, "decRef rejects rc==0");

		// Tight OOM under maxPages = 1
		var tight = VmMemory.defaultConfig();
		tight.initialPages = 1;
		tight.maxPages = 1;
		tight.maxIslandPages = 1;
		tight.minRetainedPages = 1;
		tight.maxMemoryBytesLo = 65536;
		var th = makeHeap(tight);
		if (th != null) {
			var a = mustAlloc(th, VmSlabHeap.OBJ_BYTES, 16, "tight fit");
			// Second size class needs a 2nd page -> OOM
			expectErr(th.alloc(VmSlabHeap.OBJ_BYTES, 500, 0, 0), SLAB_OOM, "2nd page exceeds maxPages=1");
			// Overflow fast-reject: request > maxMemoryBytes
			expectErr(th.alloc(VmSlabHeap.OBJ_LARGE, 100000, 0, 0), SLAB_OOM, "oversized alloc fast-rejected");
			th.decRef(a);
		}
	}

	static function testChildSlotIsolationAndRollback():Void {
		var slabCfg = VmMemory.defaultConfig();
		slabCfg.maxPages = 16;
		slabCfg.maxIslandPages = 16;
		var h = makeHeap(slabCfg);
		if (h == null) {
			return;
		}
		// writeChildSlot rejects TAG_ARENA_HANDLE (No-L3-in-L2)
		var slotObj = switch (h.alloc(VmSlabHeap.OBJ_RECORD, 16, VmSlabHeap.FLAG_HAS_CHILD_REFS, 4)) {
			case Ok(r):
				passed++;
				r;
			case Err(e):
				failures++;
				Console.log("FAIL alloc child slot composite: " + VmSlabHeap.errorCodeName(e.code) + " " + e.message);
				0;
		};
		expectErr(h.writeChildSlot(slotObj, 0, VmMemory.TAG_ARENA_HANDLE, 1, 1), SLAB_INVALID_REF, "writeChildSlot rejects TAG_ARENA_HANDLE in L2 slot");
		expectErr(h.writeChildSlot(slotObj, 4, VmMemory.TAG_HEAP_REF, 0, 0), SLAB_OOB_ACCESS, "writeChildSlot rejects OOB child slot");
		var child = mustAlloc(h, VmSlabHeap.OBJ_BYTES, 8, "shared child");
		assertTrue(switch (h.writeChildSlot(slotObj, 0, VmMemory.TAG_HEAP_REF, child, 0)) { case Ok(v): v; case Err(_): false; }, "writeChildSlot allows TAG_HEAP_REF");
		h.decRef(child);
		h.decRef(slotObj);

		// shared child (rc=2) + malformed dangling ref => zero partial free and rc restored
		var liveChild = mustAlloc(h, VmSlabHeap.OBJ_BYTES, 8, "live child");
		h.incRef(liveChild);
		var badRoot = switch (h.alloc(VmSlabHeap.OBJ_RECORD, 12, VmSlabHeap.FLAG_HAS_CHILD_REFS, 3)) {
			case Ok(r): r;
			case Err(e):
				assertTrue(false, "rollback alloc badRoot: " + e.message);
				return;
		};
		h.writePayloadI32LE(badRoot, 0, liveChild);
		h.writePayloadI32LE(badRoot, 4, liveChild);
		var badRef = switch (VmMemory.encodeHeapRef32(h.cfg, 99, 0)) {
			case Ok(r): r;
			case Err(e):
				assertTrue(false, "rollback encode badRef: " + e.message);
				return;
		};
		h.writePayloadI32LE(badRoot, 8, badRef);
		var beforeLive = h.liveObjects;
		expectErr(h.decRef(badRoot), SLAB_INVALID_REF, "decRef fails on malformed child");
		assertTrue(h.liveObjects == beforeLive, "zero partial free on error");
		assertTrue(switch (h.getRefCount(badRoot)) { case Ok(rc): rc == 1; case Err(_): false; }, "badRoot rc rolled back to 1");
		assertTrue(switch (h.getRefCount(liveChild)) { case Ok(rc): rc == 2; case Err(_): false; }, "shared liveChild rc rolled back to 2");

		// Clean up validly
		h.writePayloadI32LE(badRoot, 8, VmSlabHeap.NULL_HEAP_REF);
		var freed = switch (h.decRef(badRoot)) {
			case Ok(n): n;
			case Err(e):
				assertTrue(false, "rollback clean decRef: " + e.message);
				-1;
		};
		assertTrue(freed == 2, "valid shared-child DAG freed both root and child (got " + freed + ")");
		assertTrue(h.liveObjects == 0, "liveObjects == 0 after cleanup");
	}

	static function testPartialListSwapRemoveAndThroughput():Void {
		var cfg = VmMemory.defaultConfig();
		cfg.pageSize = 16384;
		cfg.maxMemoryBytesLo = 16777216;
		cfg.maxMemoryBytesHi = 0;
		cfg.maxPages = 1024;
		var h = makeHeap(cfg);
		if (h == null) return;

		var payload = 1000;
		var classIdx = h.selectSizeClass(VmSlabHeap.HEADER_SIZE + payload);
		// Allocate 3 full pages of 1024-byte slots (pageSize=16384 => 16 slots/page; page 0 reserves slot 0 => 15 slots).
		var p0Refs:Array<Int> = [];
		var p1Refs:Array<Int> = [];
		var p2Refs:Array<Int> = [];
		var i = 0;
		while (i < 15) {
			p0Refs.push(mustAlloc(h, VmSlabHeap.OBJ_BYTES, payload, "partial p0"));
			i = i + 1;
		}
		assertTrue(h.pageMeta[0].listPos == -1, "full page 0 unlinked (listPos == -1)");
		assertTrue(h.partialPages[classIdx].length == 0, "partialPages empty after filling p0");

		i = 0;
		while (i < 16) {
			p1Refs.push(mustAlloc(h, VmSlabHeap.OBJ_BYTES, payload, "partial p1"));
			i = i + 1;
		}
		i = 0;
		while (i < 16) {
			p2Refs.push(mustAlloc(h, VmSlabHeap.OBJ_BYTES, payload, "partial p2"));
			i = i + 1;
		}
		assertTrue(h.partialPages[classIdx].length == 0, "partialPages empty after filling p0/p1/p2");

		// Free 1 slot from each full page to re-link in order [p0, p1, p2]
		h.free(p0Refs[0]);
		h.free(p1Refs[0]);
		h.free(p2Refs[0]);
		assertTrue(h.partialPages[classIdx].length == 3, "3 pages re-linked");
		assertTrue(h.pageMeta[0].listPos == 0, "p0 listPos == 0");
		assertTrue(h.pageMeta[1].listPos == 1, "p1 listPos == 1");
		assertTrue(h.pageMeta[2].listPos == 2, "p2 listPos == 2");

		// Verify tail unlink and listPos preservation on remaining partial pages.
		var r2 = mustAlloc(h, VmSlabHeap.OBJ_BYTES, payload, "partial refill p2");
		assertTrue(h.pageMeta[2].listPos == -1, "p2 unlinked after refill");
		assertTrue(h.partialPages[classIdx].length == 2, "partialPages len == 2");
		assertTrue(h.pageMeta[0].listPos == 0, "p0 listPos still 0");
		assertTrue(h.pageMeta[1].listPos == 1, "p1 listPos still 1");
		p2Refs[0] = r2;

		// Cleanup all refs
		for (r in p0Refs) {
			if (r != p0Refs[0]) h.free(r);
		}
		for (r in p1Refs) {
			if (r != p1Refs[0]) h.free(r);
		}
		for (r in p2Refs) {
			h.free(r);
		}
		assertTrue(h.liveObjects == 0, "liveObjects == 0 after swap-remove boundary");

		// 10_000 vs 100_000 alloc/free throughput sanity (O(1) partial list, zero linear full-page scan)
		var cfg2 = VmMemory.defaultConfig();
		cfg2.pageSize = 16384;
		cfg2.maxMemoryBytesLo = 16777216;
		cfg2.maxMemoryBytesHi = 0;
		cfg2.maxPages = 1024;
		var h2 = makeHeap(cfg2);
		if (h2 == null) return;
		var keep10k:Array<Int> = [];
		var k = 0;
		while (k < 10000) {
			switch (h2.alloc(VmSlabHeap.OBJ_BYTES, 8, 0, 0)) {
				case Ok(r):
					if ((k & 1) == 0) {
						h2.free(r);
					} else {
						keep10k.push(r);
					}
				case Err(e):
					assertTrue(false, "10k alloc failed: " + e.message);
					return;
			}
			k = k + 1;
		}
		assertTrue(keep10k.length == 5000, "10k alloc kept 5000 live refs");
		var k2 = 0;
		while (k2 < 100000) {
			switch (h2.alloc(VmSlabHeap.OBJ_BYTES, 8, 0, 0)) {
				case Ok(r):
					h2.free(r);
				case Err(e):
					assertTrue(false, "100k alloc failed: " + e.message);
					return;
			}
			k2 = k2 + 1;
		}
		for (r in keep10k) {
			h2.free(r);
		}
		assertTrue(h2.liveObjects == 0, "10k+100k liveObjects == 0 after cleanup");
	}

	static function scanEmptySlabPagesRef(heap:VmSlabHeap):Int {
		var count = 0;
		var i = 0;
		while (i < heap.pageMeta.length) {
			var m = heap.pageMeta[i];
			switch (m.kind) {
				case PK_SLAB:
					if (m.usedCount == 0) {
						count = count + 1;
					}
				case PK_FREE:
				case PK_LARGE_HEAD:
				case PK_LARGE_CONT:
			};
			i = i + 1;
		}
		return count;
	}

	static function testLiveSlotZeroingAndEmptyPageInvariants():Void {
		// 1. Live-page slot reuse MUST zero old payload bytes (prevent data leak)
		var cfg = VmMemory.defaultConfig();
		cfg.shrinkHighWatermark = 0.50;
		cfg.shrinkLowWatermark = 0.10;
		cfg.shrinkIdleTicks = 2;
		cfg.minRetainedPages = 1;
		var heap = makeHeap(cfg);
		if (heap == null) return;

		var payloadLen = 24; // fits 32-byte slot (HEADER_SIZE=8 + 24)
		var r1 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, payloadLen, "zeroing slot1");
		var dirty = Bytes.alloc(payloadLen);
		var d = 0;
		while (d < payloadLen) {
			dirty.set(d, 0xA5);
			d = d + 1;
		}
		assertTrue(switch (heap.writePayloadBytes(r1, 0, dirty, 0, payloadLen)) { case Ok(b): b; case Err(_): false; }, "write dirty payload");
		var r1Raw = switch (heap.getRawAddr(r1)) { case Ok(r): r; case Err(_): -1; };
		assertTrue(switch (heap.free(r1)) { case Ok(b): b; case Err(_): false; }, "free slot1");
		assertTrue(heap.emptySlabPages == 1, "emptySlabPages == 1 after freeing only slot");
		assertTrue(heap.emptySlabPages == scanEmptySlabPagesRef(heap), "emptySlabPages invariant after free");

		var r2 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, payloadLen, "zeroing slot1 reuse");
		var r2Raw = switch (heap.getRawAddr(r2)) { case Ok(r): r; case Err(_): -2; };
		assertTrue(r2 != r1, "anti-ABA: reused handle has new generation");
		assertTrue(r2Raw == r1Raw, "reuses exact same backing slot on same live page");
		expectErr(heap.getRefCount(r1), SLAB_DOUBLE_FREE, "anti-ABA: stale handle rejected after slot reuse");
		assertTrue(heap.emptySlabPages == 0, "emptySlabPages == 0 after reusing empty page");
		assertTrue(heap.emptySlabPages == scanEmptySlabPagesRef(heap), "emptySlabPages invariant after reuse");

		var readBack = switch (heap.readPayloadBytes(r2, 0, payloadLen)) {
			case Ok(bs): bs;
			case Err(e):
				assertTrue(false, "read reused slot failed: " + e.message);
				return;
		};
		var allZero = true;
		var bIdx = 0;
		while (bIdx < payloadLen) {
			if (readBack.get(bIdx) != 0) {
				allZero = false;
			}
			bIdx = bIdx + 1;
		}
		assertTrue(allZero, "reused live-page slot payload is completely zeroed");

		// 2. Incremental emptySlabPages invariants across alloc/free/tickShrink
		var a0 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 8, "invariant cls0");
		var a1 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 200, "invariant cls4");
		var a2 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 1000, "invariant cls8");
		assertTrue(heap.liveSlabPages == 4, "4 slab pages active");
		assertTrue(heap.emptySlabPages == 0 && heap.emptySlabPages == scanEmptySlabPagesRef(heap), "0 empty across 4 active pages");

		// Allocate a second object in cls4 so freeing only a1 keeps that page non-empty
		var a1b = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 200, "invariant cls4b");
		heap.decRef(a1);
		assertTrue(heap.emptySlabPages == 0 && heap.emptySlabPages == scanEmptySlabPagesRef(heap), "partial free keeps emptySlabPages == 0");

		// Now free a1b, a2, r2 -> 3 empty / 4 managed = 0.75 >= 0.50 high watermark
		heap.decRef(a1b);
		heap.decRef(a2);
		heap.decRef(r2);
		assertTrue(heap.emptySlabPages == 3 && heap.emptySlabPages == scanEmptySlabPagesRef(heap), "3 empty slab pages tracked incrementally");
		assertTrue(heap.getStats().emptySlabPages == 3, "getStats matches incremental emptySlabPages");

		// Tick 1: accumulates idleTicks without releasing
		assertTrue(heap.tickShrink() == 0, "tick 1 releases 0");
		assertTrue(heap.emptySlabPages == 3 && heap.emptySlabPages == scanEmptySlabPagesRef(heap), "tick 1 preserves emptySlabPages == 3");

		// Tick 2: single-pass releases all 3 empty pages down to minRetainedPages=1
		var released = heap.tickShrink();
		assertTrue(released == 3, "tick 2 releases 3 empty slab pages (got " + released + ")");
		assertTrue(heap.liveSlabPages == 1, "1 live slab page remains");
		assertTrue(heap.emptySlabPages == 0 && heap.emptySlabPages == scanEmptySlabPagesRef(heap), "post-shrink emptySlabPages == 0");
		assertTrue(heap.getStats().emptySlabPages == 0, "getStats post-shrink emptySlabPages == 0");

		heap.decRef(a0);
		assertTrue(heap.emptySlabPages == 1 && heap.emptySlabPages == scanEmptySlabPagesRef(heap), "final free brings emptySlabPages to 1");
	}

	static function testHandleGenerationTombstone():Void {
		var cfg = VmMemory.defaultConfig();
		var heap = makeHeap(cfg);
		if (heap == null) return;
		var r1 = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 16, "tombstone target");
		var rMax = switch (heap.setHandleGenForTest(r1, VmSlabHeap.MAX_HANDLE_GEN)) {
			case Ok(h): h;
			case Err(e):
				assertTrue(false, "setHandleGenForTest failed: " + e.message);
				return;
		};
		assertTrue(switch (heap.getHandleGen(rMax)) { case Ok(g): g == VmSlabHeap.MAX_HANDLE_GEN; case Err(_): false; }, "handle gen set to MAX_HANDLE_GEN");
		var retiredBefore = heap.retiredHandles;
		assertTrue(switch (heap.free(rMax)) { case Ok(b): b; case Err(_): false; }, "free at MAX_HANDLE_GEN succeeds");
		assertTrue(heap.retiredHandles == retiredBefore + 1, "handle permanently tombstoned at MAX_HANDLE_GEN");
		expectErr(heap.getRefCount(rMax), SLAB_DOUBLE_FREE, "tombstoned handle remains permanently rejected");
		var rNext = mustAlloc(heap, VmSlabHeap.OBJ_BYTES, 16, "after tombstone");
		assertTrue(heap.getHandleIndex(rNext) != heap.getHandleIndex(rMax), "tombstoned handle index is never reused");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testSizeClassesAndAlignment();
		testDualListAndBitmapSignBit();
		testHeaderAndImmortalSaturation();
		testDeepChainIterativeDecRef();
		testLargePage();
		testHysteresisShrink();
		testNegativeSafety();
		testChildSlotIsolationAndRollback();
		testPartialListSwapRemoveAndThroughput();
		testLiveSlotZeroingAndEmptyPageInvariants();
		testHandleGenerationTombstone();

		Console.log("VmSlabHeapTest: passed=" + passed + " failures=" + failures);
	}

	@:test("VmSlabHeapTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "VmSlabHeapTest failures");
		Test.ok(passed > 0, "VmSlabHeapTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

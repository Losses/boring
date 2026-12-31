package beep;

import haxe.io.Bytes;
import haxe.io.FPHelper;
import std.Console;
import std.Process;
import std.Result;
import beep.VmMemory;
import std.Test;

/**
 * Positive and negative assertion suite for BeepVM Track E WU-24:
 * VmMemoryConfig validation, dual-width HeapRef, 64 KiB paged linear memory,
 * and unboxed L1 parallel-array frame/operand slots.
 * Zero throw/try/catch/unwrap/expect, zero default:, zero std.StringBuf, zero EReg.
 */
class VmMemoryTest {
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

	static function expectConfigErr(cfg:VmMemoryConfig, expected:VmMemoryErrorCode, label:String):Void {
		var r = VmMemory.validateConfig(cfg);
		var _x:Int = switch (r) {
			case Ok(_):
				failures++;
				Console.log("NEG FAIL [UNEXPECTED OK]: " + label);
				0;
			case Err(e):
				assertTrue(e.code == expected, label + " (got " + VmMemory.errorCodeName(e.code) + ")");
				0;
		};
	}

	static function mustValidate(cfg:VmMemoryConfig, label:String):Null<ValidatedVmMemoryConfig> {
		return switch (VmMemory.validateConfig(cfg)) {
			case Ok(v):
				passed++;
				v;
			case Err(e):
				failures++;
				Console.log("FAIL validateConfig " + label + ": " + VmMemory.errorCodeName(e.code) + " " + e.message);
				null;
		};
	}

	static function cloneDefault():VmMemoryConfig {
		return VmMemory.defaultConfig();
	}

	static function testConfigValidation():Void {
		// Positive: defaults (64 KiB)
		var def = mustValidate(cloneDefault(), "default 64KiB");
		if (def != null) {
			assertTrue(def.pageShift == 16, "default pageShift == 16");
			assertTrue(def.pageMask == 65535, "default pageMask == 0xFFFF");
			assertTrue(!def.isExtended64, "default isExtended64 == false");
			assertTrue(def.effectiveMaxPages == 1024, "default effectiveMaxPages == 1024");
		}

		// Positive: 16 KiB
		var c16 = cloneDefault();
		c16.pageSize = 16384;
		var v16 = mustValidate(c16, "16KiB");
		if (v16 != null) {
			assertTrue(v16.pageShift == 14, "16KiB pageShift == 14");
			assertTrue(v16.pageMask == 16383, "16KiB pageMask == 0x3FFF");
		}

		// Positive: 1 MiB
		var c1m = cloneDefault();
		c1m.pageSize = 1048576;
		c1m.maxMemoryBytesLo = 16777216;
		c1m.maxPages = 16;
		c1m.maxIslandPages = 8;
		var v1m = mustValidate(c1m, "1MiB");
		if (v1m != null) {
			assertTrue(v1m.pageShift == 20, "1MiB pageShift == 20");
			assertTrue(v1m.pageMask == 1048575, "1MiB pageMask == 0xFFFFF");
		}

		// Positive: extended 64-bit mode (> 4 GiB)
		var cExt = cloneDefault();
		cExt.maxMemoryBytesLo = 1;
		cExt.maxMemoryBytesHi = 1;
		cExt.maxPages = 131072;
		cExt.maxIslandPages = 256;
		var vExt = mustValidate(cExt, "extended 64-bit");
		if (vExt != null) {
			assertTrue(vExt.isExtended64, "extended mode sets isExtended64 == true");
		}

		// Negative: non-power-of-2 pageSize
		var badPow = cloneDefault();
		badPow.pageSize = 49152;
		expectConfigErr(badPow, VM_MEM_INVALID_CONFIG, "non-power-of-2 pageSize=49152");

		// Negative: pageSize below 16 KiB
		var badSmall = cloneDefault();
		badSmall.pageSize = 8192;
		expectConfigErr(badSmall, VM_MEM_INVALID_CONFIG, "pageSize=8192 below min");

		// Negative: pageSize above 1 MiB
		var badBig = cloneDefault();
		badBig.pageSize = 2097152;
		expectConfigErr(badBig, VM_MEM_INVALID_CONFIG, "pageSize=2097152 above max");

		// Negative: shrinkLowWatermark >= shrinkHighWatermark
		var badWm = cloneDefault();
		badWm.shrinkLowWatermark = 0.70;
		badWm.shrinkHighWatermark = 0.70;
		expectConfigErr(badWm, VM_MEM_INVALID_CONFIG, "shrinkLow == shrinkHigh");

		var badWm2 = cloneDefault();
		badWm2.shrinkLowWatermark = 0.80;
		badWm2.shrinkHighWatermark = 0.50;
		expectConfigErr(badWm2, VM_MEM_INVALID_CONFIG, "shrinkLow > shrinkHigh");

		var badWmNanLo = cloneDefault();
		badWmNanLo.shrinkLowWatermark = 0.0 / 0.0;
		expectConfigErr(badWmNanLo, VM_MEM_INVALID_CONFIG, "shrinkLow is NaN");

		var badWmNanHi = cloneDefault();
		badWmNanHi.shrinkHighWatermark = 0.0 / 0.0;
		expectConfigErr(badWmNanHi, VM_MEM_INVALID_CONFIG, "shrinkHigh is NaN");

		// Negative: initialPages > maxPages
		var badPages = cloneDefault();
		badPages.initialPages = 16;
		badPages.maxPages = 8;
		expectConfigErr(badPages, VM_MEM_INVALID_CONFIG, "initialPages > maxPages");

		// Negative: maxIslandPages > maxPages
		var badIsland = cloneDefault();
		badIsland.maxPages = 16;
		badIsland.maxIslandPages = 32;
		expectConfigErr(badIsland, VM_MEM_INVALID_CONFIG, "maxIslandPages > maxPages");

		// Negative: maxMemoryBytes < pageSize * initialPages
		var badBytes = cloneDefault();
		badBytes.initialPages = 4;
		badBytes.pageSize = 65536;
		badBytes.maxMemoryBytesLo = 65536;
		badBytes.maxMemoryBytesHi = 0;
		expectConfigErr(badBytes, VM_MEM_INVALID_CONFIG, "maxMemoryBytes < initialBytes");

		// Negative: maxCallDepth < 16
		var badCall = cloneDefault();
		badCall.maxCallDepth = 8;
		expectConfigErr(badCall, VM_MEM_INVALID_CONFIG, "maxCallDepth < 16");

		// Negative: maxCompiledBytes < 65536
		var badComp = cloneDefault();
		badComp.maxCompiledBytes = 32768;
		expectConfigErr(badComp, VM_MEM_INVALID_CONFIG, "maxCompiledBytes < 65536");

		// Negative: maxStackDepth < 16
		var badStack = cloneDefault();
		badStack.maxStackDepth = 4;
		expectConfigErr(badStack, VM_MEM_INVALID_CONFIG, "maxStackDepth < 16");

		// Negative: shrinkIdleTicks < 1
		var badIdle = cloneDefault();
		badIdle.shrinkIdleTicks = 0;
		expectConfigErr(badIdle, VM_MEM_INVALID_CONFIG, "shrinkIdleTicks < 1");

		// Negative: minRetainedPages > initialPages
		var badRet = cloneDefault();
		badRet.initialPages = 4;
		badRet.minRetainedPages = 5;
		expectConfigErr(badRet, VM_MEM_INVALID_CONFIG, "minRetainedPages > initialPages");
	}

	static function testHeapRefEncoding():Void {
		// 16 KiB (shift 14)
		var c16 = cloneDefault();
		c16.pageSize = 16384;
		var v16 = mustValidate(c16, "heapref 16KiB");
		if (v16 != null) {
			var r16 = VmMemory.encodeHeapRef32(v16, 42, 12345);
			var _x:Int = switch (r16) {
				case Ok(addr):
					assertTrue(VmMemory.decodeHeapRef32Page(v16, addr) == 42, "16KiB decode page == 42");
					assertTrue(VmMemory.decodeHeapRef32Offset(v16, addr) == 12345, "16KiB decode offset == 12345");
					0;
				case Err(e):
					failures++;
					Console.log("FAIL 16KiB encodeHeapRef32: " + e.message);
					0;
			};
		}

		// 64 KiB (shift 16) including high-bit pageId (bit 31 set via unsigned >>> decode)
		var v64 = mustValidate(cloneDefault(), "heapref 64KiB");
		if (v64 != null) {
			var hiPage = 65535;
			var off = 0xBEEF;
			var rHi = VmMemory.encodeHeapRef32(v64, hiPage, off);
			var _x2:Int = switch (rHi) {
				case Ok(addr):
					assertTrue(VmMemory.decodeHeapRef32Page(v64, addr) == hiPage, "64KiB high-bit decode page == 65535 (>>>)");
					assertTrue(VmMemory.decodeHeapRef32Offset(v64, addr) == off, "64KiB high-bit decode offset == 0xBEEF");
					0;
				case Err(e):
					failures++;
					Console.log("FAIL 64KiB high-bit encodeHeapRef32: " + e.message);
					0;
			};

			// Negative: pageId out of range
			var badPage = VmMemory.encodeHeapRef32(v64, 65536, 0);
			var _bp:Int = switch (badPage) {
				case Ok(_): failures++; Console.log("NEG FAIL: pageId 65536 accepted"); 0;
				case Err(e): assertTrue(e.code == VM_MEM_REF_OUT_OF_RANGE, "pageId 65536 rejected"); 0;
			};

			// Negative: offset out of range
			var badOff = VmMemory.encodeHeapRef32(v64, 0, 65536);
			var _bo:Int = switch (badOff) {
				case Ok(_): failures++; Console.log("NEG FAIL: offset 65536 accepted"); 0;
				case Err(e): assertTrue(e.code == VM_MEM_REF_OUT_OF_RANGE, "offset 65536 rejected"); 0;
			};
		}

		// 1 MiB (shift 20)
		var c1m = cloneDefault();
		c1m.pageSize = 1048576;
		c1m.maxPages = 16;
		c1m.maxIslandPages = 8;
		c1m.maxMemoryBytesLo = 16777216;
		var v1m = mustValidate(c1m, "heapref 1MiB");
		if (v1m != null) {
			var r1m = VmMemory.encodeHeapRef32(v1m, 7, 1048575);
			var _x3:Int = switch (r1m) {
				case Ok(addr):
					assertTrue(VmMemory.decodeHeapRef32Page(v1m, addr) == 7, "1MiB decode page == 7");
					assertTrue(VmMemory.decodeHeapRef32Offset(v1m, addr) == 1048575, "1MiB decode offset == 1048575");
					0;
				case Err(e):
					failures++;
					Console.log("FAIL 1MiB encodeHeapRef32: " + e.message);
					0;
			};
		}

		// Extended 64-bit mode: compact 32-bit rejected, HeapRef64 accepted
		var cExt = cloneDefault();
		cExt.maxMemoryBytesLo = 1;
		cExt.maxMemoryBytesHi = 1;
		cExt.maxPages = 131072;
		cExt.maxIslandPages = 256;
		var vExt = mustValidate(cExt, "heapref extended");
		if (vExt != null) {
			var rBad = VmMemory.encodeHeapRef32(vExt, 0, 0);
			var _rb:Int = switch (rBad) {
				case Ok(_): failures++; Console.log("NEG FAIL: compact ref accepted in extended64"); 0;
				case Err(e): assertTrue(e.code == VM_MEM_REF_OUT_OF_RANGE, "compact ref rejected in extended64"); 0;
			};
			var r64 = VmMemory.encodeHeapRef64(vExt, 100000, 32);
			var _r64:Int = switch (r64) {
				case Ok(hr):
					assertTrue(hr.pageId == 100000 && hr.offset == 32, "HeapRef64 preserves pageId=100000 offset=32");
					0;
				case Err(e):
					failures++;
					Console.log("FAIL encodeHeapRef64: " + e.message);
					0;
			};
			var r64Bad = VmMemory.encodeHeapRef64(vExt, -1, 0);
			var _r64b:Int = switch (r64Bad) {
				case Ok(_): failures++; Console.log("NEG FAIL: negative pageId in HeapRef64 accepted"); 0;
				case Err(e): assertTrue(e.code == VM_MEM_REF_OUT_OF_RANGE, "negative pageId in HeapRef64 rejected"); 0;
			};
		}
	}

	static function testPagedLinearMemory():Void {
		// Small quota: 2 pages of 64 KiB (128 KiB total)
		var cfg = cloneDefault();
		cfg.initialPages = 1;
		cfg.minRetainedPages = 1;
		cfg.maxPages = 2;
		cfg.maxIslandPages = 1;
		cfg.maxMemoryBytesLo = 131072;
		cfg.maxMemoryBytesHi = 0;
		var vcfg = mustValidate(cfg, "paged 2-page quota");
		if (vcfg == null) return;

		var mem = new VmPagedMemory(vcfg);
		var p0:Int = switch (mem.allocPage()) {
			case Ok(id): id;
			case Err(e): failures++; Console.log("FAIL alloc p0: " + e.message); -1;
		};
		var p1:Int = switch (mem.allocPage()) {
			case Ok(id): id;
			case Err(e): failures++; Console.log("FAIL alloc p1: " + e.message); -1;
		};
		assertTrue(p0 == 0 && p1 == 1, "allocPage returns 0 and 1");
		assertTrue(mem.livePageCount == 2, "livePageCount == 2");

		// Negative: 3rd page hits vmMemoryLimit
		var p2 = mem.allocPage();
		var _oom:Int = switch (p2) {
			case Ok(_): failures++; Console.log("NEG FAIL: OOM not triggered on 3rd page"); 0;
			case Err(e): assertTrue(e.code == VM_MEM_OUT_OF_MEMORY, "3rd page returns VM_MEM_OUT_OF_MEMORY"); 0;
		};

		// Scalar LE round-trips on p0
		var _w0 = mem.writeU8(p0, 0, 0xAB);
		var rU8 = mem.readU8(p0, 0);
		assertTrue(switch (rU8) { case Ok(v): v == 0xAB; case Err(_): false; }, "u8 LE round-trip == 0xAB");

		var _w1 = mem.writeI32LE(p0, 4, -123456789);
		var rI32 = mem.readI32LE(p0, 4);
		assertTrue(switch (rI32) { case Ok(v): v == -123456789; case Err(_): false; }, "i32 LE round-trip == -123456789");

		// u32 high-bit (0xFFFFFFFF -> 4294967295.0)
		var _w2 = mem.writeI32LE(p0, 8, -1);
		var rU32 = mem.readU32LE(p0, 8);
		assertTrue(switch (rU32) { case Ok(v): v == 4294967295.0; case Err(_): false; }, "u32 LE high-bit == 4294967295.0");

		// i64 MIN (lo=0, hi=0x80000000) and MAX (lo=0xFFFFFFFF, hi=0x7FFFFFFF)
		var minHi:Int = 0x80000000 | 0;
		var _w3 = mem.writeI64LE(p0, 16, 0, minHi);
		var rMin = mem.readI64LE(p0, 16);
		assertTrue(switch (rMin) { case Ok(p): p.lo == 0 && p.hi == minHi; case Err(_): false; }, "i64 MIN LE round-trip");

		var _w4 = mem.writeI64LE(p0, 24, -1, 0x7FFFFFFF);
		var rMax = mem.readI64LE(p0, 24);
		assertTrue(switch (rMax) { case Ok(p): p.lo == -1 && p.hi == 0x7FFFFFFF; case Err(_): false; }, "i64 MAX LE round-trip");

		// u64 high bit
		var _w5 = mem.writeI64LE(p0, 32, 0x12345678, -1);
		var rU64 = mem.readI64LE(p0, 32);
		assertTrue(switch (rU64) { case Ok(p): p.lo == 0x12345678 && p.hi == -1; case Err(_): false; }, "u64 high-bit LE round-trip");

		// f32 precision (1.5 exact, 0.1 rounded to float32)
		var _w6 = mem.writeF32LE(p0, 40, 1.5);
		var rF32 = mem.readF32LE(p0, 40);
		assertTrue(switch (rF32) { case Ok(v): v == 1.5; case Err(_): false; }, "f32 LE round-trip == 1.5");

		var f32Expected = FPHelper.i32ToFloat(FPHelper.floatToI32(0.1));
		var _w6b = mem.writeF32LE(p0, 44, 0.1);
		var rF32b = mem.readF32LE(p0, 44);
		assertTrue(switch (rF32b) { case Ok(v): v == f32Expected; case Err(_): false; }, "f32 LE preserves float32 rounding for 0.1");

		// f32 special values: -0.0, +Infinity, -Infinity, NaN, subnormal
		var f32NegZero:Float = -0.0;
		var _wF32nz = mem.writeF32LE(p0, 72, f32NegZero);
		var rF32nz = mem.readF32LE(p0, 72);
		assertTrue(switch (rF32nz) { case Ok(v): v == 0.0 && (1.0 / v) < 0.0; case Err(_): false; }, "f32 LE preserves -0.0 sign bit");

		var posInf:Float = 1.0 / 0.0;
		var _wF32pi = mem.writeF32LE(p0, 76, posInf);
		var rF32pi = mem.readF32LE(p0, 76);
		assertTrue(switch (rF32pi) { case Ok(v): v == posInf; case Err(_): false; }, "f32 LE preserves +Infinity");

		var negInf:Float = -1.0 / 0.0;
		var _wF32ni = mem.writeF32LE(p0, 80, negInf);
		var rF32ni = mem.readF32LE(p0, 80);
		assertTrue(switch (rF32ni) { case Ok(v): v == negInf; case Err(_): false; }, "f32 LE preserves -Infinity");

		var f32Nan:Float = 0.0 / 0.0;
		var _wF32nan = mem.writeF32LE(p0, 84, f32Nan);
		var rF32nan = mem.readF32LE(p0, 84);
		assertTrue(switch (rF32nan) { case Ok(v): Math.isNaN(v); case Err(_): false; }, "f32 LE preserves NaN");

		var f32Sub:Float = FPHelper.i32ToFloat(1);
		var _wF32sub = mem.writeF32LE(p0, 88, f32Sub);
		var rF32sub = mem.readF32LE(p0, 88);
		assertTrue(switch (rF32sub) { case Ok(v): v == f32Sub; case Err(_): false; }, "f32 LE preserves subnormal 1.401298464324817e-45");

		// f64: pi, -0.0, NaN
		var _w7 = mem.writeF64LE(p0, 48, 3.141592653589793);
		var rF64 = mem.readF64LE(p0, 48);
		assertTrue(switch (rF64) { case Ok(v): v == 3.141592653589793; case Err(_): false; }, "f64 LE round-trip pi");

		var negZero:Float = -0.0;
		var _w8 = mem.writeF64LE(p0, 56, negZero);
		var rNeg0 = mem.readF64LE(p0, 56);
		assertTrue(switch (rNeg0) { case Ok(v): v == 0.0 && (1.0 / v) < 0.0; case Err(_): false; }, "f64 LE preserves -0.0 sign bit");

		var nanVal:Float = 0.0 / 0.0;
		var _w9 = mem.writeF64LE(p0, 64, nanVal);
		var rNan = mem.readF64LE(p0, 64);
		assertTrue(switch (rNan) { case Ok(v): Math.isNaN(v); case Err(_): false; }, "f64 LE preserves NaN");

		// Bytes slice round-trip
		var payload = Bytes.ofString("BEEP-WU24");
		var _wb = mem.writeBytes(p0, 128, payload, 0, payload.length);
		var rBytes = mem.readBytes(p0, 128, payload.length);
		assertTrue(switch (rBytes) { case Ok(b): b.length == payload.length && b.get(0) == 0x42 && b.get(8) == 0x34; case Err(_): false; }, "bytes slice round-trip");

		// Cross-page boundary rejections
		var oobI32 = mem.readI32LE(p0, 65534);
		assertTrue(switch (oobI32) { case Err(e): e.code == VM_MEM_OOB_ACCESS; case Ok(_): false; }, "cross-page i32 read rejected");

		var oobI64 = mem.writeI64LE(p0, 65532, 1, 2);
		assertTrue(switch (oobI64) { case Err(e): e.code == VM_MEM_OOB_ACCESS; case Ok(_): false; }, "cross-page i64 write rejected");

		var oobU8 = mem.readU8(p0, 65536);
		assertTrue(switch (oobU8) { case Err(e): e.code == VM_MEM_OOB_ACCESS; case Ok(_): false; }, "offset==pageSize u8 read rejected");

		var negOff = mem.readU8(p0, -1);
		assertTrue(switch (negOff) { case Err(e): e.code == VM_MEM_OOB_ACCESS; case Ok(_): false; }, "negative offset rejected");

		// freePage reuse zeroes previous content
		var fOk = mem.freePage(p0);
		assertTrue(switch (fOk) { case Ok(b): b; case Err(_): false; }, "freePage(p0) ok");
		assertTrue(mem.livePageCount == 1, "livePageCount == 1 after free");

		// Negative: double-free rejected
		var fDup = mem.freePage(p0);
		assertTrue(switch (fDup) { case Err(e): e.code == VM_MEM_INVALID_PAGE; case Ok(_): false; }, "double-free p0 rejected");

		// Negative: access freed page rejected
		var rFreed = mem.readU8(p0, 0);
		assertTrue(switch (rFreed) { case Err(e): e.code == VM_MEM_INVALID_PAGE; case Ok(_): false; }, "read freed page rejected");

		// Reuse recycled page
		var pRec:Int = switch (mem.allocPage()) {
			case Ok(id): id;
			case Err(_): -1;
		};
		assertTrue(pRec == p0, "allocPage reuses freed page 0");
		var rZero = mem.readU8(pRec, 0);
		assertTrue(switch (rZero) { case Ok(v): v == 0; case Err(_): false; }, "recycled page byte 0 is zeroed");
	}

	static function testL1UnboxedSlots():Void {
		var frameA = new VmL1Slots(16, 65536);
		var frameB = new VmL1Slots(16, 65536);

		// Push every L1 slot kind
		var _0 = frameA.pushUnit();
		var _1 = frameA.pushBool(true);
		var _2 = frameA.pushI32(-42);
		var minHi:Int = 0x80000000 | 0;
		var _3 = frameA.pushI64(0, minHi);
		var _4 = frameA.pushU64(0xCAFEBABE | 0, -1);
		var _5 = frameA.pushF32(2.25);
		var _6 = frameA.pushF64(-0.0);
		var _7 = frameA.pushF64(0.0 / 0.0);
		var _8 = frameA.pushHeapRef(0x00030040);
		var _9 = frameA.pushArenaHandle(17, 99);

		assertTrue(frameA.top == 10, "frameA.top == 10");
		assertTrue(frameB.top == 0, "frameB isolated (top == 0)");

		assertTrue(switch (frameA.getTag(0)) { case Ok(t): t == VmMemory.TAG_UNIT; case Err(_): false; }, "slot 0 is TAG_UNIT");
		assertTrue(switch (frameA.getBool(1)) { case Ok(b): b; case Err(_): false; }, "slot 1 is true");
		assertTrue(switch (frameA.getI32(2)) { case Ok(v): v == -42; case Err(_): false; }, "slot 2 is -42");
		assertTrue(switch (frameA.getI64(3)) { case Ok(p): p.lo == 0 && p.hi == minHi; case Err(_): false; }, "slot 3 is i64 MIN");
		assertTrue(switch (frameA.getU64(4)) { case Ok(p): p.lo == (0xCAFEBABE | 0) && p.hi == -1; case Err(_): false; }, "slot 4 is u64 high-bit");
		assertTrue(switch (frameA.getF32(5)) { case Ok(v): v == 2.25; case Err(_): false; }, "slot 5 is f32 2.25");
		assertTrue(switch (frameA.getF64(6)) { case Ok(v): v == 0.0 && (1.0 / v) < 0.0; case Err(_): false; }, "slot 6 is f64 -0.0");
		assertTrue(switch (frameA.getF64(7)) { case Ok(v): Math.isNaN(v); case Err(_): false; }, "slot 7 is f64 NaN");
		assertTrue(switch (frameA.getHeapRef(8)) { case Ok(r): r == 0x00030040; case Err(_): false; }, "slot 8 is HeapRef");
		assertTrue(switch (frameA.getArenaHandle(9)) { case Ok(p): p.lo == 17 && p.hi == 99; case Err(_): false; }, "slot 9 is ArenaHandle(17, 99)");

		// copySlot & dropSlot
		var _cp = frameA.copySlot(0, 2);
		assertTrue(switch (frameA.getI32(0)) { case Ok(v): v == -42; case Err(_): false; }, "copySlot(0, 2) copies i32 -42");
		var _dr = frameA.dropSlot(0);
		assertTrue(switch (frameA.getTag(0)) { case Ok(t): t == VmMemory.TAG_UNIT; case Err(_): false; }, "dropSlot(0) resets to TAG_UNIT");

		// Negative: type mismatch
		assertTrue(switch (frameA.getI32(1)) { case Err(e): e.code == VM_MEM_TYPE_MISMATCH; case Ok(_): false; }, "getI32 on TAG_BOOL rejected");

		// Negative: invalid slot index
		assertTrue(switch (frameA.getI32(10)) { case Err(e): e.code == VM_MEM_INVALID_SLOT; case Ok(_): false; }, "getI32 out of bounds rejected");

		// Negative: stack underflow
		assertTrue(switch (frameB.pop()) { case Err(e): e.code == VM_MEM_STACK_UNDERFLOW; case Ok(_): false; }, "pop on empty frameB rejected");

		// Negative: stack overflow at maxStackDepth=16
		var i = 0;
		while (i < 16) {
			var _p = frameB.pushI32(i);
			i = i + 1;
		}
		assertTrue(switch (frameB.pushI32(999)) { case Err(e): e.code == VM_MEM_STACK_OVERFLOW; case Ok(_): false; }, "push past maxStackDepth=16 rejected");

		// Verify frameA untouched by frameB overflow
		assertTrue(frameA.top == 10, "frameA still isolated with top == 10");

		// Pop returns tag, shrinks top, and zeroes the popped backing slot
		assertTrue(switch (frameA.pop()) { case Ok(t): t == VmMemory.TAG_ARENA_HANDLE; case Err(_): false; }, "pop returns TAG_ARENA_HANDLE");
		assertTrue(frameA.top == 9, "frameA.top == 9 after pop");
		assertTrue(frameA.tags[9] == VmMemory.TAG_UNIT, "popped slot tags[9] reset to TAG_UNIT");
		assertTrue(frameA.lo[9] == 0, "popped slot lo[9] zeroed");
		assertTrue(frameA.hi[9] == 0, "popped slot hi[9] zeroed");
		assertTrue(frameA.f64[9] == 0.0, "popped slot f64[9] zeroed");
	}

	static function testRm34aFreePageReleasesBytes():Void {
		var cfg = VmMemory.defaultConfig();
		cfg.maxPages = 4;
		cfg.maxIslandPages = 4;
		var vcfg = switch (VmMemory.validateConfig(cfg)) {
			case Ok(v): v;
			case Err(e):
				assertTrue(false, "RM-34a validate cfg: " + e.message);
				return;
		};
		var mem = new VmPagedMemory(vcfg);
		var p = switch (mem.allocPage()) {
			case Ok(id): id;
			case Err(e):
				assertTrue(false, "RM-34a allocPage: " + e.message);
				return;
		};
		assertTrue(mem.pages[p] != null, "RM-34a backing page allocated");
		assertTrue(switch (mem.freePage(p)) { case Ok(v): v; case Err(_): false; }, "RM-34a freePage succeeds");
		assertTrue(mem.pages[p] == null, "RM-34a freePage releases backing Bytes slot to null");
		var p2 = switch (mem.allocPage()) {
			case Ok(id): id;
			case Err(e):
				assertTrue(false, "RM-34a realloc page: " + e.message);
				return;
		};
		assertTrue(p2 == p, "RM-34a recycled page id reused");
		assertTrue(mem.pages[p2] != null, "RM-34a backing Bytes reallocated on reuse");
	}

	static function testRm36AllocPageSkipsFullZeroLoop():Void {
		var cfg = VmMemory.defaultConfig();
		cfg.maxPages = 4;
		cfg.maxIslandPages = 4;
		var vcfg = switch (VmMemory.validateConfig(cfg)) {
			case Ok(v): v;
			case Err(e):
				assertTrue(false, "RM-36 validate cfg: " + e.message);
				return;
		};
		var mem = new VmPagedMemory(vcfg);
		var p = switch (mem.allocPage()) {
			case Ok(id): id;
			case Err(e):
				assertTrue(false, "RM-36 allocPage: " + e.message);
				return;
		};
		assertTrue(switch (mem.freePage(p)) { case Ok(v): v; case Err(_): false; }, "RM-36 freePage succeeds");
		// Simulate a retained non-null backing buffer with sentinel bytes
		var sentinel = Bytes.alloc(vcfg.config.pageSize);
		sentinel.set(0, 0x5A);
		sentinel.set(vcfg.config.pageSize - 1, 0x3C);
		mem.pages[p] = sentinel;
		var pRec = switch (mem.allocPage()) {
			case Ok(id): id;
			case Err(_): -1;
		};
		assertTrue(pRec == p, "RM-36 allocPage reuses freed page id");
		var b0 = mem.readU8(pRec, 0);
		var bEnd = mem.readU8(pRec, vcfg.config.pageSize - 1);
		assertTrue(switch (b0) { case Ok(v): v == 0x5A; case Err(_): false; }, "RM-36 allocPage does not full-zero retained buffer start");
		assertTrue(switch (bEnd) { case Ok(v): v == 0x3C; case Err(_): false; }, "RM-36 allocPage does not full-zero retained buffer end");
	}

	static function testOptionSomeInlineGuard():Void {
		var cfg = VmMemory.defaultConfig();
		var vcfg = mustValidate(cfg, "option_some guard cfg");
		if (vcfg == null) {
			return;
		}
		var slots = new VmL1Slots(vcfg.config.maxStackDepth, vcfg.config.pageSize);

		// Inline tags allowed by TAG_OPTION_SOME (hi word holds payloadTag).
		assertTrue(VmMemory.isInlineOptionPayloadTag(VmMemory.TAG_UNIT), "TAG_UNIT is inline option payload");
		assertTrue(VmMemory.isInlineOptionPayloadTag(VmMemory.TAG_BOOL), "TAG_BOOL is inline option payload");
		assertTrue(VmMemory.isInlineOptionPayloadTag(VmMemory.TAG_I32), "TAG_I32 is inline option payload");
		assertTrue(VmMemory.isInlineOptionPayloadTag(VmMemory.TAG_F32), "TAG_F32 is inline option payload");

		assertTrue(slots.pushOptionSomeFast(VmMemory.TAG_UNIT, 0, 0.0), "pushOptionSomeFast(UNIT) succeeds");
		assertTrue(slots.pushOptionSomeFast(VmMemory.TAG_BOOL, 1, 0.0), "pushOptionSomeFast(BOOL) succeeds");
		assertTrue(slots.pushOptionSomeFast(VmMemory.TAG_I32, 42, 0.0), "pushOptionSomeFast(I32) succeeds");
		var f32Bits = FPHelper.floatToI32(1.5);
		assertTrue(slots.pushOptionSomeFast(VmMemory.TAG_F32, f32Bits, 0.0), "pushOptionSomeFast(F32) succeeds");
		assertTrue(slots.top == 4, "4 inline pushOptionSomeFast calls advance top to 4");
		assertTrue(slots.tags[2] == VmMemory.TAG_OPTION_SOME && slots.hi[2] == VmMemory.TAG_I32 && slots.lo[2] == 42, "I32 Option.Some preserves tag/lo");
		assertTrue(slots.tags[3] == VmMemory.TAG_OPTION_SOME && slots.hi[3] == VmMemory.TAG_F32 && slots.lo[3] == f32Bits, "F32 Option.Some preserves tag/lo");

		var okI32 = switch (slots.pushOptionSome(VmMemory.TAG_I32, 99, 0.0)) {
			case Ok(v): v;
			case Err(_): false;
		};
		assertTrue(okI32, "pushOptionSome(I32) succeeds");
		assertTrue(slots.top == 5, "pushOptionSome(I32) advances top to 5");

		// Non-inline tags must be rejected so hi payload cannot be truncated.
		var rejectedTags = [
			VmMemory.TAG_I64,
			VmMemory.TAG_U64,
			VmMemory.TAG_F64,
			VmMemory.TAG_HEAP_REF,
			VmMemory.TAG_ARENA_HANDLE,
			VmMemory.TAG_SLICE_VIEW,
			VmMemory.TAG_EXTERNAL_BUF,
			VmMemory.TAG_OPTION_NONE,
			VmMemory.TAG_OPTION_SOME
		];
		for (t in rejectedTags) {
			assertTrue(!VmMemory.isInlineOptionPayloadTag(t), "tag " + t + " is not inline option payload");
			assertTrue(!slots.pushOptionSomeFast(t, 7, 1.25), "pushOptionSomeFast rejects tag " + t);
			var errOk = switch (slots.pushOptionSome(t, 7, 1.25)) {
				case Ok(_): false;
				case Err(e): e.code == VM_MEM_TYPE_MISMATCH;
			};
			assertTrue(errOk, "pushOptionSome rejects tag " + t + " with VM_MEM_TYPE_MISMATCH");
		}
		assertTrue(slots.top == 5, "rejected option_some pushes leave top unchanged");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testConfigValidation();
		testHeapRefEncoding();
		testPagedLinearMemory();
		testL1UnboxedSlots();
		testRm34aFreePageReleasesBytes();
		testRm36AllocPageSkipsFullZeroLoop();
		testOptionSomeInlineGuard();

		Console.log("VmMemoryTest SUMMARY: passed=" + passed + " failures=" + failures);
	}

	@:test("VmMemoryTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "VmMemoryTest failures");
		Test.ok(passed > 0, "VmMemoryTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

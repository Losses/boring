package beep;

import haxe.io.Bytes;
import std.Console;
import std.Process;
import std.Result;
import beep.VmExec;
import beep.VmMemory;
import beep.VmSandbox;
import beep.VmSlabHeap;
import std.Test;

/**
 * Positive and negative assertion suite for Track E WU-27:
 * SipHash-2-4 (64 official RFC vectors), VmSipHashMap, VmSandboxMeter,
 * and ExternalBufTable / ExternalBufHandle.
 *
 * Zero throw/try/catch/unwrap/expect, zero default:, zero StringBuf, zero EReg.
 */
class VmSandboxTest {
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

	static function expectErr<T>(res:Result<T, SandboxError>, expected:SandboxErrorCode, label:String):Void {
		var _x:Int = switch (res) {
			case Ok(_):
				failures++;
				Console.log("NEG FAIL [UNEXPECTED OK]: " + label);
				0;
			case Err(e):
				assertTrue(e.code == expected, label + " (got " + ExternalBufTable.errorCodeName(e.code) + ")");
				0;
		};
	}

	static function expectOkInt(res:Result<Int, SandboxError>, expected:Int, label:String):Void {
		var _x:Int = switch (res) {
			case Ok(v):
				assertTrue(v == expected, label + " (got " + Std.string(v) + ", expected " + Std.string(expected) + ")");
				0;
			case Err(e):
				failures++;
				Console.log("POS FAIL [" + ExternalBufTable.errorCodeName(e.code) + "]: " + label);
				0;
		};
	}

	static function makeSeqBytes(len:Int, start:Int = 0):Bytes {
		var b = Bytes.alloc(len);
		var i = 0;
		while (i < len) {
			b.set(i, (start + i) & 0xFF);
			i = i + 1;
		}
		return b;
	}

	static function testSipHashVectors():Void {
		var keyBytes = makeSeqBytes(16, 0);
		var keyOpt:Null<SipHashKey> = switch (SipHash24.keyFromBytes(keyBytes)) {
			case Ok(k): k;
			case Err(e):
				failures++;
				Console.log("FAIL keyFromBytes: " + e.message);
				null;
		};
		if (keyOpt == null) {
			return;
		}
		var key = keyOpt;

		var expectedVectors:Array<String> = [
			"310e0edd47db6f72", "fd67dc93c539f874", "5a4fa9d909806c0d", "2d7efbd796666785",
			"b7877127e09427cf", "8da699cd64557618", "cee3fe586e46c9cb", "37d1018bf50002ab",
			"6224939a79f5f593", "b0e4a90bdf82009e", "f3b9dd94c5bb5d7a", "a7ad6b22462fb3f4",
			"fbe50e86bc8f1e75", "903d84c02756ea14", "eef27a8e90ca23f7", "e545be4961ca29a1",
			"db9bc2577fcc2a3f", "9447be2cf5e99a69", "9cd38d96f0b3c14b", "bd6179a71dc96dbb",
			"98eea21af25cd6be", "c7673b2eb0cbf2d0", "883ea3e395675393", "c8ce5ccd8c030ca8",
			"94af49f6c650adb8", "eab8858ade92e1bc", "f315bb5bb835d817", "adcf6b0763612e2f",
			"a5c91da7acaa4dde", "716595876650a2a6", "28ef495c53a387ad", "42c341d8fa92d832",
			"ce7cf2722f512771", "e37859f94623f3a7", "381205bb1ab0e012", "ae97a10fd434e015",
			"b4a31508beff4d31", "81396229f0907902", "4d0cf49ee5d4dcca", "5c73336a76d8bf9a",
			"d0a704536ba93e0e", "925958fcd6420cad", "a915c29bc8067318", "952b79f3bc0aa6d4",
			"f21df2e41d4535f9", "87577519048f53a9", "10a56cf5dfcd9adb", "eb75095ccd986cd0",
			"51a9cb9ecba312e6", "96afadfc2ce666c7", "72fe52975a4364ee", "5a1645b276d592a1",
			"b274cb8ebf87870a", "6f9bb4203de7b381", "eaecb2a30b22a87f", "9924a43cc1315724",
			"bd838d3aafbf8db7", "0b1a2a3265d51aea", "135079a3231ce660", "932b2846e4d70666",
			"e1915f5cb1eca46c", "f325965ca16d629f", "575ff28e60381be5", "724506eb4c328a95"
		];

		var i = 0;
		while (i < expectedVectors.length) {
			var msg = makeSeqBytes(i, 0);
			var got = SipHash24.toHexLE(SipHash24.hashBytes(key, msg));
			assertTrue(got == expectedVectors[i], "siphash24 vector len=" + Std.string(i) + " (got " + got + ")");
			i = i + 1;
		}

		// Seed independence: different 128-bit key yields different hash
		var key2Bytes = makeSeqBytes(16, 1);
		var _k2:Int = switch (SipHash24.keyFromBytes(key2Bytes)) {
			case Ok(key2):
				var sample = Bytes.ofString("hashdos-check");
				var h1 = SipHash24.toHexLE(SipHash24.hashBytes(key, sample));
				var h2 = SipHash24.toHexLE(SipHash24.hashBytes(key2, sample));
				assertTrue(h1 != h2, "different SipHash keys produce distinct hashes");
				0;
			case Err(_):
				failures++;
				0;
		};

		// Negative key length checks
		expectErr(SipHash24.keyFromBytes(makeSeqBytes(15)), VM_INVALID_CONFIG, "key len 15 rejected");
		expectErr(SipHash24.keyFromBytes(makeSeqBytes(17)), VM_INVALID_CONFIG, "key len 17 rejected");
		expectErr(SipHash24.keyFromBytes(makeSeqBytes(0)), VM_INVALID_CONFIG, "key len 0 rejected");

		// hashBytesRange positive and checked-bounds negative tests
		var rangeData = makeSeqBytes(12, 0);
		var _okRange:Int = switch (SipHash24.hashBytesRange(key, rangeData, 2, 6)) {
			case Ok(h):
				var sub = makeSeqBytes(6, 2);
				assertTrue(SipHash24.toHexLE(h) == SipHash24.toHexLE(SipHash24.hashBytes(key, sub)), "hashBytesRange matches sub-slice hashBytes");
				0;
			case Err(_):
				failures++;
				Console.log("POS FAIL: hashBytesRange valid slice");
				0;
		};
		expectErr(SipHash24.hashBytesRange(key, rangeData, -1, 4), VM_EXT_BUF_OOB, "hashBytesRange negative offset rejected");
		expectErr(SipHash24.hashBytesRange(key, rangeData, 0, -1), VM_EXT_BUF_OOB, "hashBytesRange negative length rejected");
		expectErr(SipHash24.hashBytesRange(key, rangeData, 13, 0), VM_EXT_BUF_OOB, "hashBytesRange offset past end rejected");
		expectErr(SipHash24.hashBytesRange(key, rangeData, 8, 5), VM_EXT_BUF_OOB, "hashBytesRange offset+length past end rejected");
		expectErr(SipHash24.hashBytesRange(key, rangeData, 2147483640, 16), VM_EXT_BUF_OOB, "hashBytesRange overflow-boundary rejected");
	}

	static function testSipHashMap():Void {
		var key:SipHashKey = { k0Lo: 0x03020100, k0Hi: 0x07060504, k1Lo: 0x0b0a0908, k1Hi: 0x0f0e0d0c };
		var map = new VmSipHashMap(key, 8);
		assertTrue(map.size() == 0, "map starts empty");
		assertTrue(!map.hasString("missing"), "missing key not present");

		var i = 0;
		while (i < 40) {
			map.putString("k" + Std.string(i), i * 10);
			i = i + 1;
		}
		assertTrue(map.size() == 40, "map holds 40 entries after growth");
		assertTrue(map.capacity() >= 64, "map grew capacity");

		// Overwrite existing key
		map.putString("k5", 999);
		assertTrue(map.getString("k5") == 999, "overwrite updates value");
		assertTrue(map.size() == 40, "overwrite keeps size");

		// Remove half and verify remaining
		var j = 0;
		while (j < 20) {
			var removed = map.removeString("k" + Std.string(j * 2));
			assertTrue(removed, "remove even key " + Std.string(j * 2));
			j = j + 1;
		}
		assertTrue(map.size() == 20, "size after removing 20 keys");
		assertTrue(!map.removeString("k0"), "removing absent key returns false");

		var m = 0;
		while (m < 20) {
			assertTrue(!map.hasString("k" + Std.string(m * 2)), "even key removed");
			var odd = m * 2 + 1;
			var expected = if (odd == 5) 999 else odd * 10;
			assertTrue(map.getString("k" + Std.string(odd)) == expected, "odd key preserved " + Std.string(odd));
			m = m + 1;
		}

		// Safe clamping for small/negative initialCapacity
		var clampedNeg = new VmSipHashMap(key, -5);
		assertTrue(clampedNeg.capacity() == VmSipHashMap.MIN_CAPACITY, "negative initialCapacity clamped to MIN_CAPACITY");
		var clampedZero = new VmSipHashMap(key, 0);
		assertTrue(clampedZero.capacity() == VmSipHashMap.MIN_CAPACITY, "zero initialCapacity clamped to MIN_CAPACITY");

		// Wrap-around backward-shift deletion stress on compact capacity
		var wrapMap = new VmSipHashMap(key, 8);
		wrapMap.putString("w0", 1);
		wrapMap.putString("w1", 2);
		wrapMap.putString("w2", 3);
		wrapMap.putString("w3", 4);
		wrapMap.putString("w4", 5);
		assertTrue(wrapMap.removeString("w1"), "wrap-around remove w1");
		assertTrue(wrapMap.removeString("w3"), "wrap-around remove w3");
		wrapMap.putString("w5", 6);
		wrapMap.putString("w6", 7);
		assertTrue(wrapMap.removeString("w0"), "wrap-around remove w0");
		assertTrue(wrapMap.getString("w2") == 3 && wrapMap.getString("w4") == 5 && wrapMap.getString("w5") == 6 && wrapMap.getString("w6") == 7, "wrap-around remaining entries intact");
	}

	static function testSandboxMeter():Void {
		// Config validation negatives
		var badFuel = VmSandboxMeter.defaultConfig(-1);
		expectErr(VmSandboxMeter.create(badFuel), VM_INVALID_CONFIG, "negative initialFuel rejected");

		var badHostCost = VmSandboxMeter.defaultConfig(100);
		badHostCost.hostCallFuelCost = -1;
		expectErr(VmSandboxMeter.create(badHostCost), VM_INVALID_CONFIG, "negative hostCallFuelCost rejected");

		var badScale = VmSandboxMeter.defaultConfig(100);
		badScale.defaultLinearUnitScale = 0;
		expectErr(VmSandboxMeter.create(badScale), VM_INVALID_CONFIG, "zero linearUnitScale rejected");

		var badDepth = VmSandboxMeter.defaultConfig(100);
		badDepth.maxNestingDepth = 65;
		expectErr(VmSandboxMeter.create(badDepth), VM_INVALID_CONFIG, "maxNestingDepth 65 rejected");

		var badNodes = VmSandboxMeter.defaultConfig(100);
		badNodes.maxNodeCount = 10001;
		expectErr(VmSandboxMeter.create(badNodes), VM_INVALID_CONFIG, "maxNodeCount 10001 rejected");

		var badAllocZero = VmSandboxMeter.defaultConfig(100);
		badAllocZero.maxAllocBytes = 0;
		expectErr(VmSandboxMeter.create(badAllocZero), VM_INVALID_CONFIG, "zero maxAllocBytes rejected");

		var badAllocNeg = VmSandboxMeter.defaultConfig(100);
		badAllocNeg.maxAllocBytes = -1;
		expectErr(VmSandboxMeter.create(badAllocNeg), VM_INVALID_CONFIG, "negative maxAllocBytes rejected");

		// Fuel metering & loop exhaustion
		var cfg = VmSandboxMeter.defaultConfig(10);
		var meterOpt:Null<VmSandboxMeter> = switch (VmSandboxMeter.create(cfg)) {
			case Ok(m): m;
			case Err(_):
				failures++;
				null;
		};
		if (meterOpt == null) {
			return;
		}
		var meter = meterOpt;
		var step = 0;
		while (step < 10) {
			expectOkInt(meter.chargeBranch(), 9 - step, "branch fuel step " + Std.string(step));
			step = step + 1;
		}
		expectErr(meter.chargeBranch(), VM_FUEL_EXHAUSTED, "exhausted fuel traps on backward branch");
		assertTrue(meter.remainingFuel() == 0, "fuel never goes negative");
		assertTrue(meter.consumedFuel() == 10, "consumedFuel equals initialFuel");

		// Linear builtin proportional charging BEFORE work
		var linCfg = VmSandboxMeter.defaultConfig(100);
		linCfg.defaultLinearUnitScale = 16;
		var linOpt:Null<VmSandboxMeter> = switch (VmSandboxMeter.create(linCfg)) {
			case Ok(m): m;
			case Err(_):
				failures++;
				null;
		};
		if (linOpt == null) {
			return;
		}
		var lin = linOpt;
		expectOkInt(lin.chargeLinearBuiltin(0), 100, "0 work units cost 0");
		expectOkInt(lin.chargeLinearBuiltin(1), 99, "1 work unit costs 1");
		expectOkInt(lin.chargeLinearBuiltin(16), 98, "16 work units cost 1");
		expectOkInt(lin.chargeLinearBuiltin(17), 96, "17 work units cost 2");
		expectOkInt(lin.chargeLinearBuiltin(1000), 33, "1000 work units cost 63");
		expectErr(lin.chargeLinearBuiltin(600), VM_FUEL_EXHAUSTED, "oversized str.concat rejected before alloc");
		assertTrue(lin.remainingFuel() == 33, "failed linear charge leaves fuel unchanged");

		// Native epoch cancellation on host calls
		expectOkInt(lin.chargeHostCall(), 29, "host call succeeds when epoch matches");
		var e1 = lin.advanceEpoch();
		assertTrue(e1 == 1, "nativeEpoch incremented");
		expectErr(lin.chargeHostCall(), VM_NATIVE_EPOCH_CANCELLED, "host call trapped after nativeEpoch advance");
		assertTrue(lin.remainingFuel() == 29, "cancelled host call does not deduct fuel");
		lin.syncEpoch();
		expectOkInt(lin.chargeHostCall(), 25, "host call succeeds after epoch sync");

		// chargeAlloc caps: byte quota, depth 64/65, node count 10000/10001
		var allocCfg = VmSandboxMeter.defaultConfig(1000);
		allocCfg.maxAllocBytes = 1024;
		var allocOpt:Null<VmSandboxMeter> = switch (VmSandboxMeter.create(allocCfg)) {
			case Ok(m): m;
			case Err(_):
				failures++;
				null;
		};
		if (allocOpt == null) {
			return;
		}
		var am = allocOpt;
		expectOkInt(am.chargeAlloc(512, 64, 10000), 512, "exact max depth 64 and node count 10000 allowed");
		expectErr(am.chargeAlloc(8, 65, 1), VM_ALLOC_DEPTH_EXCEEDED, "depth 65 rejected");
		assertTrue(am.allocBytes() == 512, "depth rejection does not mutate allocBytes");
		expectErr(am.chargeAlloc(8, 1, 10001), VM_ALLOC_NODE_LIMIT_EXCEEDED, "node count 10001 rejected");
		assertTrue(am.allocBytes() == 512, "node count rejection does not mutate allocBytes");
		expectErr(am.chargeAlloc(513, 1, 1), VM_ALLOC_LIMIT_EXCEEDED, "byte quota overflow rejected");
		assertTrue(am.allocBytes() == 512, "quota rejection does not mutate allocBytes");
		expectOkInt(am.chargeAlloc(512, 1, 1), 1024, "exact remaining byte quota allowed");
		expectOkInt(am.releaseAlloc(256), 768, "releaseAlloc decrements tracked bytes");
	}

	static function testExternalBufTable():Void {
		var tbl = new ExternalBufTable(100);
		var roData = makeSeqBytes(32, 10);
		var roHandleOpt:Null<ExternalBufHandle> = switch (tbl.register(roData, true)) {
			case Ok(h): h;
			case Err(_):
				failures++;
				null;
		};
		if (roHandleOpt == null) {
			return;
		}
		var ro = roHandleOpt;
		assertTrue(tbl.liveCount() == 1, "one live external buffer");
		assertTrue(tbl.totalExternalBytes() == 32, "tracked external bytes = 32");

		// Zero-copy readSlice & readByte
		var _sl:Int = switch (tbl.readSlice(ro, 4, 8)) {
			case Ok(sl):
				assertTrue(sl.offset == 4 && sl.length == 8 && sl.readOnly, "readSlice descriptor exact");
				0;
			case Err(_):
				failures++;
				0;
		};
		expectOkInt(tbl.readByte(ro, 0), 10, "readByte offset 0");
		expectOkInt(tbl.readByte(ro, 31), 41, "readByte offset 31");

		// Write on read-only rejected
		expectErr(tbl.writeByte(ro, 0, 99), VM_EXT_BUF_READ_ONLY, "write on read-only ExternalBufHandle rejected");
		expectErr(tbl.readByte(ro, 32), VM_EXT_BUF_OOB, "readByte past end rejected");
		expectErr(tbl.readByte(ro, -1), VM_EXT_BUF_OOB, "negative readByte rejected");
		expectErr(tbl.readSlice(ro, 28, 8), VM_EXT_BUF_OOB, "readSlice past end rejected");

		// Quota enforcement
		expectErr(tbl.register(makeSeqBytes(69, 0), true), VM_EXT_BUF_QUOTA_EXCEEDED, "external quota exceeded rejected");
		assertTrue(tbl.totalExternalBytes() == 32, "failed register does not mutate quota");

		// Writable buffer
		var rwData = makeSeqBytes(68, 0);
		var rwHandleOpt:Null<ExternalBufHandle> = switch (tbl.register(rwData, false)) {
			case Ok(h): h;
			case Err(_):
				failures++;
				null;
		};
		if (rwHandleOpt == null) {
			return;
		}
		var rw = rwHandleOpt;
		assertTrue(tbl.totalExternalBytes() == 100, "exact external quota allowed");
		var _wb:Int = switch (tbl.writeByte(rw, 5, 0xAB)) {
			case Ok(ok):
				assertTrue(ok, "writeByte on writable succeeds");
				0;
			case Err(_):
				failures++;
				0;
		};
		expectOkInt(tbl.readByte(rw, 5), 0xAB, "written byte visible zero-copy");

		// Unregister invalidates handle and bumps gen on slot reuse
		var _un:Int = switch (tbl.unregister(ro)) {
			case Ok(ok):
				assertTrue(ok, "unregister succeeds");
				0;
			case Err(_):
				failures++;
				0;
		};
		assertTrue(tbl.liveCount() == 1, "liveCount decremented");
		assertTrue(tbl.totalExternalBytes() == 68, "external bytes released");
		expectErr(tbl.readByte(ro, 0), VM_EXT_BUF_STALE_HANDLE, "stale handle trapped after unregister");

		var reusedOpt:Null<ExternalBufHandle> = switch (tbl.register(makeSeqBytes(16, 50), true)) {
			case Ok(h): h;
			case Err(_):
				failures++;
				null;
		};
		if (reusedOpt == null) {
			return;
		}
		var reused = reusedOpt;
		assertTrue(reused.index == ro.index && reused.gen > ro.gen, "slot reused with incremented gen");
		expectErr(tbl.readByte(ro, 0), VM_EXT_BUF_STALE_HANDLE, "stale handle cannot access reused slot");

		var forged:ExternalBufHandle = { index: 99, gen: 1, byteLength: 4, readOnly: true };
		expectErr(tbl.readByte(forged, 0), VM_EXT_BUF_INVALID_HANDLE, "forged out-of-bounds index rejected");

		// ExternalBufTable.create negative cap rejected; 0 allowed (no separate cap)
		expectErr(ExternalBufTable.create(-1), VM_INVALID_CONFIG, "negative maxExternalBytes rejected");
		var _unlim:Int = switch (ExternalBufTable.create(0)) {
			case Ok(u):
				assertTrue(u.liveCount() == 0, "ExternalBufTable.create(0) succeeds");
				0;
			case Err(_):
				failures++;
				Console.log("POS FAIL: ExternalBufTable.create(0)");
				0;
		};

		// MAX_GEN tombstone retirement prevents ABA generation wraparound
		var genTblOpt:Null<ExternalBufTable> = switch (ExternalBufTable.create(256)) {
			case Ok(t): t;
			case Err(_):
				failures++;
				null;
		};
		if (genTblOpt == null) {
			return;
		}
		var genTbl = genTblOpt;
		var g1Opt:Null<ExternalBufHandle> = switch (genTbl.register(makeSeqBytes(8, 1), true)) {
			case Ok(h): h;
			case Err(_):
				failures++;
				null;
		};
		if (g1Opt == null) {
			return;
		}
		var g1 = g1Opt;
		var _sg:Int = switch (genTbl.setSlotGenForTest(g1.index, ExternalBufTable.MAX_GEN)) {
			case Ok(ok):
				assertTrue(ok, "setSlotGenForTest sets MAX_GEN");
				0;
			case Err(_):
				failures++;
				0;
		};
		var maxGenHandle:ExternalBufHandle = {
			index: g1.index,
			gen: ExternalBufTable.MAX_GEN,
			byteLength: g1.byteLength,
			readOnly: g1.readOnly
		};
		var _unMax:Int = switch (genTbl.unregister(maxGenHandle)) {
			case Ok(ok):
				assertTrue(ok, "unregister at MAX_GEN succeeds");
				0;
			case Err(_):
				failures++;
				0;
		};
		expectErr(genTbl.readByte(maxGenHandle, 0), VM_EXT_BUF_STALE_HANDLE, "retired MAX_GEN handle is stale");
		var g2Opt:Null<ExternalBufHandle> = switch (genTbl.register(makeSeqBytes(8, 2), true)) {
			case Ok(h): h;
			case Err(_):
				failures++;
				null;
		};
		if (g2Opt == null) {
			return;
		}
		var g2 = g2Opt;
		assertTrue(g2.index != g1.index, "MAX_GEN tombstoned slot is permanently retired and not reused");
		assertTrue(g2.gen == 1, "fresh slot after tombstone starts at gen 1");
		expectErr(genTbl.readByte(maxGenHandle, 0), VM_EXT_BUF_STALE_HANDLE, "retired MAX_GEN handle stays stale after new alloc");
	}

	static function testRm31AllocAccounting():Void {
		// 1. releaseAlloc(0) is idempotent; over-release returns an error without zeroing
		var cfg = VmSandboxMeter.defaultConfig();
		cfg.maxAllocBytes = 1024;
		var m = switch (VmSandboxMeter.create(cfg)) {
			case Ok(v): v;
			case Err(_):
				failures++;
				return;
		};
		expectOkInt(m.releaseAlloc(0), 0, "RM-31 releaseAlloc(0) idempotent on zero");
		expectOkInt(m.chargeAlloc(64, 1, 1), 64, "RM-31 chargeAlloc 64 bytes");
		expectOkInt(m.releaseAlloc(0), 64, "RM-31 releaseAlloc(0) idempotent on non-zero");
		expectErr(m.releaseAlloc(65), VM_INVALID_CONFIG, "RM-31 over-release rejected");
		assertTrue(m.allocBytes() == 64, "RM-31 over-release does not zero currentAllocBytes");
		expectOkInt(m.releaseAlloc(64), 0, "RM-31 exact release brings currentAllocBytes to 0");

		// 2. 10,000 alloc+free cycles under small maxAllocBytes (1024)
		var memCfg = VmMemory.defaultConfig();
		memCfg.pageSize = 16384;
		memCfg.initialPages = 1;
		memCfg.maxPages = 2;
		memCfg.maxIslandPages = 2;
		memCfg.minRetainedPages = 0;
		var validMem = switch (VmMemory.validateConfig(memCfg)) {
			case Ok(v): v;
			case Err(_):
				failures++;
				return;
		};
		var mem = new VmPagedMemory(validMem);
		var heap = new VmSlabHeap(mem);
		var releaseErrs = 0;
		heap.onFreeBytes = function(bytes:Int):Void {
			switch (m.releaseAlloc(bytes)) {
				case Ok(_):
				case Err(_):
					releaseErrs = releaseErrs + 1;
			}
		};
		var payload = Bytes.alloc(12);
		var loopOk = true;
		var i = 0;
		while (i < 10000) {
			switch (VmExec.allocLengthPrefixed(heap, m, VmSlabHeap.OBJ_STRING, payload, 0, 0, 0)) {
				case Err(_):
					loopOk = false;
					break;
				case Ok(r):
					switch (heap.free(r)) {
						case Ok(_):
						case Err(_):
							loopOk = false;
							break;
					}
			}
			i = i + 1;
		}
		assertTrue(loopOk, "RM-31 10000 alloc+free loop succeeds under small maxAllocBytes");
		assertTrue(releaseErrs == 0, "RM-31 zero release errors during 10000 alloc+free loop");
		assertTrue(m.allocBytes() == 0, "RM-31 currentAllocBytes is 0 after 10000 alloc+free loop");
		assertTrue(heap.liveObjects == 0, "RM-31 liveObjects is 0 after 10000 alloc+free loop");

		// 3. heap.alloc failure rolls back charged bytes immediately
		var tightCfg = VmSandboxMeter.defaultConfig();
		tightCfg.maxAllocBytes = 1048576;
		var tightMeter = switch (VmSandboxMeter.create(tightCfg)) {
			case Ok(v): v;
			case Err(_):
				failures++;
				return;
		};
		var tinyMemCfg = VmMemory.defaultConfig();
		tinyMemCfg.pageSize = 16384;
		tinyMemCfg.initialPages = 1;
		tinyMemCfg.maxPages = 1;
		tinyMemCfg.maxIslandPages = 1;
		tinyMemCfg.minRetainedPages = 0;
		var tinyValidMem = switch (VmMemory.validateConfig(tinyMemCfg)) {
			case Ok(v): v;
			case Err(_):
				failures++;
				return;
		};
		var tinyMem = new VmPagedMemory(tinyValidMem);
		var tinyHeap = new VmSlabHeap(tinyMem);
		tinyHeap.onFreeBytes = function(bytes:Int):Void {
			tightMeter.releaseAlloc(bytes);
		};
		// Request a large payload that exceeds 1-page maxPages (16384 bytes)
		var bigPayload = Bytes.alloc(20000);
		var gotErr = false;
		switch (VmExec.allocLengthPrefixed(tinyHeap, tightMeter, VmSlabHeap.OBJ_BYTES, bigPayload, 0, 0, 0)) {
			case Ok(_):
			case Err(_):
				gotErr = true;
		}
		assertTrue(gotErr, "RM-31 oversized heap.alloc fails on 1-page heap");
		assertTrue(tightMeter.allocBytes() == 0, "RM-31 heap.alloc failure rolls back currentAllocBytes to 0");
	}

	static function testRm32DepthNodesAndFastMeter():Void {
		var mCfg = VmMemory.defaultConfig();
		mCfg.maxPages = 8;
		mCfg.maxIslandPages = 8;
		var validMem = switch (VmMemory.validateConfig(mCfg)) {
			case Ok(v): v;
			case Err(e):
				assertTrue(false, "RM-32 mem cfg: " + e.message);
				return;
		};
		var mem = new VmPagedMemory(validMem);
		var heap = new VmSlabHeap(mem);
		var leaf = switch (heap.alloc(VmSlabHeap.OBJ_BYTES, 8, 0, 0)) {
			case Ok(r): r;
			case Err(e):
				assertTrue(false, "RM-32 leaf alloc: " + e.message);
				return;
		};
		heap.setGraphMetrics(leaf, 3, 5);
		assertTrue(heap.getNestingDepth(leaf) == 3, "RM-32 nestingDepth sidecar == 3");
		assertTrue(heap.getNodeCount(leaf) == 5, "RM-32 nodeCount sidecar == 5");
		var slot:beep.VmExecCtrl.VmSavedSlot = { tag: VmMemory.TAG_HEAP_REF, lo: leaf, hi: 0, f64: 0.0 };
		var measured = VmExecCtrl.measureSlot(heap, slot);
		assertTrue(measured.depth == 4 && measured.nodes == 6, "RM-32 measureSlot computes 1+max(depth) and 1+sum(nodes)");

		var sCfg = VmSandboxMeter.defaultConfig(100);
		sCfg.maxNestingDepth = 3;
		sCfg.maxNodeCount = 5;
		var meter = switch (VmSandboxMeter.create(sCfg)) {
			case Ok(m): m;
			case Err(e):
				assertTrue(false, "RM-32 meter create: " + e.message);
				return;
		};
		assertTrue(switch (meter.chargeAlloc(16, measured.depth, 1)) {
			case Err(e): e.code == VM_ALLOC_DEPTH_EXCEEDED;
			case Ok(_): false;
		}, "RM-32 chargeAlloc rejects depth > maxNestingDepth");
		assertTrue(switch (meter.chargeAlloc(16, 1, measured.nodes)) {
			case Err(e): e.code == VM_ALLOC_NODE_LIMIT_EXCEEDED;
			case Ok(_): false;
		}, "RM-32 chargeAlloc rejects nodes > maxNodeCount");
		assertTrue(meter.chargeFuelFast(10), "RM-37 chargeFuelFast deducts fuel");
		assertTrue(meter.remainingFuel() == 90, "RM-37 remainingFuel == 90");
		assertTrue(!meter.chargeFuelFast(91), "RM-37 chargeFuelFast rejects overflow without mutating fuel");
		assertTrue(meter.remainingFuel() == 90, "RM-37 remainingFuel unchanged after failed fast charge");
		assertTrue(meter.checkEpochFast(), "RM-32 checkEpochFast true initially");
		meter.advanceEpoch();
		assertTrue(!meter.checkEpochFast(), "RM-32 checkEpochFast false after bumpEpoch");
		heap.decRef(leaf);
		assertTrue(heap.getNestingDepth(leaf) == 1 && heap.getNodeCount(leaf) == 1, "RM-32 metrics cleaned up on free");
	}

	static function testSipHashMapResultAndEpoch():Void {
		var keyBytes = Bytes.alloc(16);
		var ki = 0;
		while (ki < 16) {
			keyBytes.set(ki, ki);
			ki = ki + 1;
		}
		var key = SipHash24.keyFromBytes(keyBytes);
		var k = switch (key) { case Ok(v): v; case Err(_): return; };
		var m = new VmSipHashMap(k, 8);
		var ok1 = switch (m.putString("hello", 1)) { case Ok(b): b; case Err(_): false; };
		assertTrue(ok1, "R6-08 putString returns Ok(true)");
		var ok2 = switch (m.putBytes(Bytes.ofString("world"), 2)) { case Ok(b): b; case Err(_): false; };
		assertTrue(ok2, "R6-08 putBytes returns Ok(true)");
		assertTrue(m.getString("hello") == 1 && m.getString("world") == 2, "R6-08 inserted entries readable");
		var mtr = new VmSandboxMeter(VmSandboxMeter.defaultConfig(100));
		assertTrue(mtr.checkEpochFast(), "R6-15 fresh epoch is not cancelled");
		assertTrue(mtr.advanceEpoch() == 1, "R6-15 advanceEpoch increments to 1");
		assertTrue(!mtr.checkEpochFast(), "R6-15 advanced epoch cancels fast check");
		mtr.syncEpoch();
		assertTrue(mtr.checkEpochFast(), "R6-15 syncEpoch clears cancellation");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testSipHashVectors();
		testSipHashMap();
		testSandboxMeter();
		testRm31AllocAccounting();
		testRm32DepthNodesAndFastMeter();
		testExternalBufTable();
		testSipHashMapResultAndEpoch();

		Console.log("VmSandboxTest: passed=" + Std.string(passed) + " failures=" + Std.string(failures));
	}

	@:test("VmSandboxTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "VmSandboxTest failures");
		Test.ok(passed > 0, "VmSandboxTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

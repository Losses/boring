package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import std.Console;
import std.Result;
import beep.BbcReader.BbcDecodedModule;
import beep.VmLower.FlatModule;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

typedef AllocLoopMetrics = {
	allocCount:Int,
	payloadBytes:Int,
	peakLiveObjects:Int,
	peakLiveSlabPages:Int,
	peakTotalManagedPages:Int,
	endLiveObjects:Int,
	totalRotations:Int
}

typedef I64MulMetrics = {
	iterations:Int,
	resultLo:Int,
	resultHi:Int,
	executedOps:Int,
	tempHeapAllocs:Int,
	pageDelta:Int,
	rotationDelta:Int
}

typedef ExecIntMetrics = {
	param:Int,
	resultValue:Int,
	executedOps:Int,
	remainingFuel:Int
}

/**
 * Reproducible BeepVM performance benchmark suite exercising real .bbc
 * encode/decode (BbcWriter/BbcReader), lowering (VmLower), L2 Slab heap
 * (VmSlabHeap), and flat integer dispatch execution (VmExec).
 *
 * Exposes structured benchmark entry points for external timing runners
 * (JS/Bun, Rust, Kotlin, Swift, Dart) as well as a self-checking main().
 * Zero throw/try/catch/unwrap/expect, zero EReg, zero default:, zero StringBuf.
 */
class VmPerfBench {
	public static inline var DEFAULT_ALLOC_PAYLOAD_BYTES:Int = 256;
	public static inline var DEFAULT_ALLOC_SMALL_COUNT:Int = 256;
	public static inline var DEFAULT_ALLOC_LARGE_COUNT:Int = 4096;
	public static inline var DEFAULT_I64_MUL_ITERS:Int = 20000;
	public static inline var DEFAULT_WHILE_ITERS:Int = 50000;
	public static inline var DEFAULT_FIB_N:Int = 22;
	public static inline var DEFAULT_FUEL_LIMIT:Int = 100000000;
	public static inline var DEFAULT_MAX_CALL_DEPTH:Int = 128;

	static function makeValidatedCfg():Result<ValidatedVmMemoryConfig, String> {
		var cfg = VmMemory.defaultConfig();
		return switch (VmMemory.validateConfig(cfg)) {
			case Ok(v): Ok(v);
			case Err(e): Err("validateConfig failed: " + e.message);
		};
	}

	static function makeMeter(fuel:Int):VmSandboxMeter {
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

	static function emitConstI32(buf:BytesBuffer, v:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_I32);
		pushU32LE(buf, v);
	}

	static function emitConstI64(buf:BytesBuffer, lo:Int, hi:Int):Void {
		buf.addByte(BbcWriter.OP_CONST_I64);
		pushU32LE(buf, lo);
		pushU32LE(buf, hi);
	}

	static function emitConstBool(buf:BytesBuffer, v:Bool):Void {
		buf.addByte(BbcWriter.OP_CONST_BOOL);
		buf.addByte(v ? 1 : 0);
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

	static function emitIfExpr(buf:BytesBuffer, branchKind:Int, targetOff:Int):Void {
		buf.addByte(BbcWriter.OP_IF_EXPR);
		buf.addByte(branchKind);
		pushU32LE(buf, targetOff);
	}

	static function emitWhileLoop(buf:BytesBuffer, targetOff:Int):Void {
		buf.addByte(BbcWriter.OP_WHILE_LOOP);
		pushU32LE(buf, targetOff);
	}

	static function emitCall(buf:BytesBuffer, callKind:Int, argCount:Int, aux:Int = 0):Void {
		buf.addByte(BbcWriter.OP_CALL);
		buf.addByte(callKind);
		pushU32LE(buf, argCount);
		pushU32LE(buf, aux);
	}

	static function buildSingleFnBbc(
		modName:String,
		fnName:String,
		paramCount:Int,
		localCount:Int,
		code:Bytes
	):Bytes {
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
		BbcWriter.writeU32LE(bodyBuf, localCount);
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

	static function decodeAndLower(bbcBytes:Bytes):Result<FlatModule, String> {
		var decoded:BbcDecodedModule = switch (BbcReader.decode(bbcBytes)) {
			case Ok(d): d;
			case Err(e): return Err("BbcReader.decode failed: " + e.message);
		};
		return switch (VmLower.lowerModule(decoded, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(m): Ok(m);
			case Err(e): Err("VmLower.lowerModule failed: " + e.message);
		};
	}

	static function buildWhileSumCode(iterations:Int):Bytes {
		// local 0 = i = 1, local 1 = sum = 0
		// while (i <= iterations) { sum = sum + i; i = i + 1; }
		// return sum
		var b = new BytesBuffer();
		emitConstI32(b, 1);                       // 0  (5B)
		emitLocalSet(b, 0);                       // 5  (5B)
		emitConstI32(b, 0);                       // 10 (5B)
		emitLocalSet(b, 1);                       // 15 (5B)
		var hdrOff = 20;
		emitLocalGet(b, 0);                       // 20 (5B)
		emitConstI32(b, iterations);              // 25 (5B)
		emitBinop(b, BbcWriter.BINOP_LE);         // 30 (2B)
		var exitOff = 32 + 5 + 5 + 5 + 2 + 5 + 5 + 5 + 2 + 5 + 2 + 5; // 78
		emitWhileLoop(b, exitOff);                // 32 (5B) -> 78
		emitLocalGet(b, 1);                       // 37 (5B)
		emitLocalGet(b, 0);                       // 42 (5B)
		emitBinop(b, BbcWriter.BINOP_ADD);        // 47 (2B)
		emitLocalSet(b, 1);                       // 49 (5B)
		emitLocalGet(b, 0);                       // 54 (5B)
		emitConstI32(b, 1);                       // 59 (5B)
		emitBinop(b, BbcWriter.BINOP_ADD);        // 64 (2B)
		emitLocalSet(b, 0);                       // 66 (5B)
		emitConstBool(b, true);                   // 71 (2B)
		emitWhileLoop(b, hdrOff);                 // 73 (5B) -> 20
		emitLocalGet(b, 1);                       // 78 (5B)
		b.addByte(BbcWriter.OP_RETURN_EXPR);      // 83 (1B)
		return b.getBytes();
	}

	static function buildI64MulCode(iterations:Int):Bytes {
		// local 0 = i = 0 (i32)
		// local 1 = acc = 123456789 (i64)
		// local 2 = factor = 1 (i64)
		// while (i < iterations) { acc = acc * factor; i = i + 1; }
		// return acc
		var b = new BytesBuffer();
		emitConstI32(b, 0);                       // 0  (5B)
		emitLocalSet(b, 0);                       // 5  (5B)
		emitConstI64(b, 123456789, 0);            // 10 (9B)
		emitLocalSet(b, 1);                       // 19 (5B)
		emitConstI64(b, 1, 0);                    // 24 (9B)
		emitLocalSet(b, 2);                       // 33 (5B)
		var hdrOff = 38;
		emitLocalGet(b, 0);                       // 38 (5B)
		emitConstI32(b, iterations);              // 43 (5B)
		emitBinop(b, BbcWriter.BINOP_LT);         // 48 (2B)
		var exitOff = 50 + 5 + 5 + 5 + 2 + 5 + 5 + 5 + 2 + 5 + 2 + 5; // 96
		emitWhileLoop(b, exitOff);                // 50 (5B) -> 96
		emitLocalGet(b, 1);                       // 55 (5B)
		emitLocalGet(b, 2);                       // 60 (5B)
		emitBinop(b, BbcWriter.BINOP_MUL);        // 65 (2B)
		emitLocalSet(b, 1);                       // 67 (5B)
		emitLocalGet(b, 0);                       // 72 (5B)
		emitConstI32(b, 1);                       // 77 (5B)
		emitBinop(b, BbcWriter.BINOP_ADD);        // 82 (2B)
		emitLocalSet(b, 0);                       // 84 (5B)
		emitConstBool(b, true);                   // 89 (2B)
		emitWhileLoop(b, hdrOff);                 // 91 (5B) -> 38
		emitLocalGet(b, 1);                       // 96 (5B)
		b.addByte(BbcWriter.OP_RETURN_EXPR);      // 101 (1B)
		return b.getBytes();
	}

	static function buildFibCode():Bytes {
		// fn 0: fib(n: i32) -> i32
		// if (n <= 1) return n;
		// return fib(n - 1) + fib(n - 2);
		var b = new BytesBuffer();
		emitLocalGet(b, 0);                       // 0  (5B)
		emitConstI32(b, 1);                       // 5  (5B)
		emitBinop(b, BbcWriter.BINOP_LE);         // 10 (2B)
		emitIfExpr(b, BbcWriter.IF_BRANCH_FALSE, 24); // 12 (6B) -> if false jump to 24
		emitLocalGet(b, 0);                       // 18 (5B)
		b.addByte(BbcWriter.OP_RETURN_EXPR);      // 23 (1B)
		emitLocalGet(b, 0);                       // 24 (5B)
		emitConstI32(b, 1);                       // 29 (5B)
		emitBinop(b, BbcWriter.BINOP_SUB);        // 34 (2B)
		emitConstI32(b, 0);                       // 36 (5B) fnIdx 0
		emitCall(b, BbcWriter.CALL_DIRECT, 1);    // 41 (10B)
		emitLocalGet(b, 0);                       // 51 (5B)
		emitConstI32(b, 2);                       // 56 (5B)
		emitBinop(b, BbcWriter.BINOP_SUB);        // 61 (2B)
		emitConstI32(b, 0);                       // 63 (5B) fnIdx 0
		emitCall(b, BbcWriter.CALL_DIRECT, 1);    // 68 (10B)
		emitBinop(b, BbcWriter.BINOP_ADD);        // 78 (2B)
		b.addByte(BbcWriter.OP_RETURN_EXPR);      // 80 (1B)
		return b.getBytes();
	}

	public static function prepareWhileModule(iterations:Int):Result<FlatModule, String> {
		var bbc = buildSingleFnBbc("beep_perf", "while_sum", 0, 2, buildWhileSumCode(iterations));
		return decodeAndLower(bbc);
	}

	public static function prepareI64MulModule(iterations:Int):Result<FlatModule, String> {
		var bbc = buildSingleFnBbc("beep_perf", "i64_mul_loop", 0, 3, buildI64MulCode(iterations));
		return decodeAndLower(bbc);
	}

	public static function prepareFibModule():Result<FlatModule, String> {
		var bbc = buildSingleFnBbc("beep_perf", "fib", 1, 1, buildFibCode());
		return decodeAndLower(bbc);
	}

	public static function runAllocLoop(allocCount:Int, payloadBytes:Int):Result<AllocLoopMetrics, String> {
		var cfg = switch (makeValidatedCfg()) {
			case Ok(c): c;
			case Err(e): return Err(e);
		};
		var heap = new VmSlabHeap(new VmPagedMemory(cfg));
		var refs:Array<Int> = [];
		var i = 0;
		while (i < allocCount) {
			switch (heap.alloc(VmSlabHeap.OBJ_BYTES, payloadBytes)) {
				case Ok(r): refs.push(r);
				case Err(e): return Err("alloc failed at " + Std.string(i) + ": " + e.message);
			}
			i = i + 1;
		}
		var peakStats = heap.getStats();
		i = 0;
		while (i < refs.length) {
			switch (heap.free(refs[i])) {
				case Ok(_):
				case Err(e): return Err("free failed at " + Std.string(i) + ": " + e.message);
			}
			i = i + 1;
		}
		var endStats = heap.getStats();
		return Ok({
			allocCount: allocCount,
			payloadBytes: payloadBytes,
			peakLiveObjects: peakStats.liveObjects,
			peakLiveSlabPages: peakStats.liveSlabPages,
			peakTotalManagedPages: peakStats.totalManagedPages,
			endLiveObjects: endStats.liveObjects,
			totalRotations: heap.totalRotations
		});
	}

	public static function runI64MulPrepared(mod:FlatModule, iterations:Int):Result<I64MulMetrics, String> {
		var cfg = switch (makeValidatedCfg()) {
			case Ok(c): c;
			case Err(e): return Err(e);
		};
		var heap = new VmSlabHeap(new VmPagedMemory(cfg));
		var beforeLive = heap.liveObjects;
		var beforePages = heap.totalManagedPages();
		var beforeRot = heap.totalRotations;
		var meter = makeMeter(iterations * 20 + 1000);
		var res = VmExec.execModuleEx(mod, 0, cfg, meter, heap, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		return switch (res) {
			case Err(e): Err("i64Mul exec failed: " + e.message);
			case Ok(r):
				var lo = r.slots.top > 0 ? r.slots.lo[0] : 0;
				var hi = r.slots.top > 0 ? r.slots.hi[0] : 0;
				Ok({
					iterations: iterations,
					resultLo: lo,
					resultHi: hi,
					executedOps: r.stats.executedOps,
					tempHeapAllocs: heap.liveObjects - beforeLive,
					pageDelta: heap.totalManagedPages() - beforePages,
					rotationDelta: heap.totalRotations - beforeRot
				});
		};
	}

	public static function runWhilePrepared(mod:FlatModule, iterations:Int):Result<ExecIntMetrics, String> {
		var cfg = switch (makeValidatedCfg()) {
			case Ok(c): c;
			case Err(e): return Err(e);
		};
		var meter = makeMeter(iterations * 20 + 1000);
		var res = VmExec.execModuleEx(mod, 0, cfg, meter, null, null, null, null, null, VmMemory.MAX_FRAME_BYTES);
		return switch (res) {
			case Err(e): Err("while exec failed: " + e.message);
			case Ok(r):
				var val = r.slots.top > 0 ? r.slots.lo[0] : 0;
				Ok({
					param: iterations,
					resultValue: val,
					executedOps: r.stats.executedOps,
					remainingFuel: r.stats.remainingFuel
				});
		};
	}

	public static function runFibPrepared(mod:FlatModule, n:Int):Result<ExecIntMetrics, String> {
		var cfg = switch (makeValidatedCfg()) {
			case Ok(c): c;
			case Err(e): return Err(e);
		};
		var locals = new VmL1Slots(2, cfg.config.pageSize);
		if (!locals.pushI32Fast(n)) {
			return Err("failed to push fib param");
		}
		var meter = makeMeter(DEFAULT_FUEL_LIMIT);
		var res = VmExec.execModuleEx(
			mod,
			0,
			cfg,
			meter,
			null,
			locals,
			null,
			null,
			null,
			VmMemory.MAX_FRAME_BYTES,
			null,
			0,
			null,
			null,
			null,
			DEFAULT_MAX_CALL_DEPTH
		);
		return switch (res) {
			case Err(e): Err("fib exec failed: " + e.message);
			case Ok(r):
				var val = r.slots.top > 0 ? r.slots.lo[0] : 0;
				Ok({
					param: n,
					resultValue: val,
					executedOps: r.stats.executedOps,
					remainingFuel: r.stats.remainingFuel
				});
		};
	}

	public static function runI64MulLoop(iterations:Int):Result<I64MulMetrics, String> {
		return switch (prepareI64MulModule(iterations)) {
			case Err(e): Err(e);
			case Ok(mod): runI64MulPrepared(mod, iterations);
		};
	}

	public static function runWhileLoop(iterations:Int):Result<ExecIntMetrics, String> {
		return switch (prepareWhileModule(iterations)) {
			case Err(e): Err(e);
			case Ok(mod): runWhilePrepared(mod, iterations);
		};
	}

	public static function runFib(n:Int):Result<ExecIntMetrics, String> {
		return switch (prepareFibModule()) {
			case Err(e): Err(e);
			case Ok(mod): runFibPrepared(mod, n);
		};
	}

	public static function main():Void {
		var okCount = 0;
		var failCount = 0;

		switch (runAllocLoop(DEFAULT_ALLOC_SMALL_COUNT, DEFAULT_ALLOC_PAYLOAD_BYTES)) {
			case Ok(m):
				if (m.endLiveObjects == 0 && m.peakLiveObjects == DEFAULT_ALLOC_SMALL_COUNT) {
					okCount = okCount + 1;
				} else {
					failCount = failCount + 1;
					Console.log("FAIL: allocLoop small leak or count mismatch");
				}
			case Err(e):
				failCount = failCount + 1;
				Console.log("FAIL: allocLoop small: " + e);
		}

		switch (runI64MulLoop(1000)) {
			case Ok(m):
				if (m.tempHeapAllocs == 0 && m.pageDelta == 0) {
					okCount = okCount + 1;
				} else {
					failCount = failCount + 1;
					Console.log("FAIL: i64Mul tempHeapAllocs=" + Std.string(m.tempHeapAllocs));
				}
			case Err(e):
				failCount = failCount + 1;
				Console.log("FAIL: i64Mul: " + e);
		}

		switch (runWhileLoop(1000)) {
			case Ok(m):
				if (m.resultValue == 500500) {
					okCount = okCount + 1;
				} else {
					failCount = failCount + 1;
					Console.log("FAIL: while(1000) got " + Std.string(m.resultValue));
				}
			case Err(e):
				failCount = failCount + 1;
				Console.log("FAIL: while(1000): " + e);
		}

		switch (runFib(10)) {
			case Ok(m):
				if (m.resultValue == 55) {
					okCount = okCount + 1;
				} else {
					failCount = failCount + 1;
					Console.log("FAIL: fib(10) got " + Std.string(m.resultValue));
				}
			case Err(e):
				failCount = failCount + 1;
				Console.log("FAIL: fib(10): " + e);
		}

		Console.log("VmPerfBench self-check: " + Std.string(okCount) + " passed, " + Std.string(failCount) + " failed");
	}
}

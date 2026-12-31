package beep;

import haxe.io.Bytes;
import std.Console;
import std.Process;
import std.Result;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BbcWriter.BbcBodyConst;
import beep.BirToBbc;
import bir.IrAst;
import bir.IrModule;
import bir.IrTypes;
import beep.VmExec;
import beep.VmLower;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox;
import beep.VmSlabHeap;
import std.Test;

/**
 * Pure Boring tests for WU-35: Closure & Loop-Exit Opcodes Part 2
 * (0x21 lambda, 0x23 break, 0x24 continue).
 * Covers positive execution, nested RC cleanup (liveObjects == 0),
 * static fn-ref recursion without self-capture, nested loopDepth break/continue,
 * negative load-time/runtime traps, No-L3-in-L2, and end-to-end BbcReader decode.
 *
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmExecClosureLoopTest {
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

	static function patchI32LE(buf:Array<Int>, pos:Int, v:Int):Void {
		buf[pos] = v & 0xFF;
		buf[pos + 1] = (v >>> 8) & 0xFF;
		buf[pos + 2] = (v >>> 16) & 0xFF;
		buf[pos + 3] = (v >>> 24) & 0xFF;
	}

	static function emitConstI32(buf:Array<Int>, v:Int):Void {
		emitU8(buf, BbcWriter.OP_CONST_I32);
		emitI32LE(buf, v);
	}

	static function emitConstBool(buf:Array<Int>, v:Bool):Void {
		emitU8(buf, BbcWriter.OP_CONST_BOOL);
		emitU8(buf, v ? 1 : 0);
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

	static function emitLocalSet(buf:Array<Int>, slot:Int):Void {
		emitU8(buf, BbcWriter.OP_LOCAL_SET);
		emitI32LE(buf, slot);
	}

	static function emitDropLocal(buf:Array<Int>, slot:Int):Void {
		emitU8(buf, BbcWriter.OP_DROP_LOCAL);
		emitI32LE(buf, slot);
	}

	static function emitBinop(buf:Array<Int>, kind:Int):Void {
		emitU8(buf, BbcWriter.OP_BINOP);
		emitU8(buf, kind);
	}

	static function emitLambda(buf:Array<Int>, kind:Int, val:Int):Void {
		emitU8(buf, BbcWriter.OP_LAMBDA);
		emitU8(buf, kind);
		emitI32LE(buf, val);
	}

	static function emitCall(buf:Array<Int>, kind:Int, argCount:Int, aux:Int = 0):Void {
		emitU8(buf, BbcWriter.OP_CALL);
		emitU8(buf, kind);
		emitI32LE(buf, argCount);
		emitI32LE(buf, aux);
	}

	static function emitIf(buf:Array<Int>, kind:Int, target:Int):Int {
		emitU8(buf, BbcWriter.OP_IF_EXPR);
		emitU8(buf, kind);
		var pos = buf.length;
		emitI32LE(buf, target);
		return pos;
	}

	static function emitWhile(buf:Array<Int>, target:Int):Int {
		emitU8(buf, BbcWriter.OP_WHILE_LOOP);
		var pos = buf.length;
		emitI32LE(buf, target);
		return pos;
	}

	static function emitBreak(buf:Array<Int>, depth:Int):Void {
		emitU8(buf, BbcWriter.OP_BREAK);
		emitI32LE(buf, depth);
	}

	static function emitContinue(buf:Array<Int>, depth:Int):Void {
		emitU8(buf, BbcWriter.OP_CONTINUE);
		emitI32LE(buf, depth);
	}

	static function emitRet(buf:Array<Int>):Void {
		emitU8(buf, BbcWriter.OP_RETURN_EXPR);
	}

	static function toBytes(buf:Array<Int>):Bytes {
		var b = Bytes.alloc(buf.length);
		var i = 0;
		while (i < buf.length) {
			b.set(i, buf[i] & 0xFF);
			i = i + 1;
		}
		return b;
	}

	static function makeCfg():VmMemory.ValidatedVmMemoryConfig {
		var cfg = VmMemory.defaultConfig();
		var validated = switch (VmMemory.validateConfig(cfg)) {
			case Ok(v): v;
			case Err(e):
				Console.log("FATAL config: " + e.message);
				Process.exit(1);
				null;
		};
		if (validated == null) {
			Console.log("FATAL config null");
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

	static function makeMeter(fuel:Int = 100000, maxAlloc:Int = 67108864):VmSandboxMeter {
		var cfg = VmSandboxMeter.defaultConfig(fuel);
		cfg.maxAllocBytes = maxAlloc;
		return switch (VmSandboxMeter.create(cfg)) {
			case Ok(m): m;
			case Err(_): new VmSandboxMeter(VmSandboxMeter.defaultConfig(fuel));
		};
	}

	static function makeHeap():VmSlabHeap {
		return new VmSlabHeap(new VmPagedMemory(makeCfg()));
	}

	static function makeStrConst(s:String):BbcBodyConst {
		return { kind: BbcWriter.CONST_STRING, data: Bytes.ofString(s) };
	}

	static function lowerOrNull(name:String, fnIdx:Int, paramCount:Int, localCount:Int, code:Array<Int>, consts:Null<Array<BbcBodyConst>> = null):Null<FlatFunction> {
		return switch (VmLower.lowerCode(name, fnIdx, paramCount, localCount, 0, toBytes(code), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
			case Ok(f): f;
			case Err(e):
				Console.log("LOWER ERR " + name + ": " + VmLower.errorCodeName(e.code) + " " + e.message);
				null;
		};
	}

	static function makeMod(fns:Array<FlatFunction>):FlatModule {
		var total = 0;
		var i = 0;
		while (i < fns.length) {
			total = total + fns[i].compiledBytes;
			i = i + 1;
		}
		return {
			moduleName: "ctrl2_test",
			functions: fns,
			totalCompiledBytes: total,
			maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
		};
	}

	static function runMod(entry:FlatFunction, mod:FlatModule, heap:Null<VmSlabHeap>, meter:VmSandboxMeter, slots:VmL1Slots, locals:Null<VmL1Slots> = null):Result<VmExec.VmExecStats, VmExec.VmExecError> {
		return VmExec.execFunctionEx(entry, slots, meter, heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, mod, null, 1024);
	}

	// Build minimal valid .bbc container wrapping one function body (for end-to-end BbcReader decode test)
	static function writeU16LEBytes(b:Bytes, off:Int, v:Int):Void {
		b.set(off, v & 0xFF);
		b.set(off + 1, (v >>> 8) & 0xFF);
	}

	static function writeU32LEBytes(b:Bytes, off:Int, v:Int):Void {
		b.set(off, v & 0xFF);
		b.set(off + 1, (v >>> 8) & 0xFF);
		b.set(off + 2, (v >>> 16) & 0xFF);
		b.set(off + 3, (v >>> 24) & 0xFF);
	}

	static function buildSimpleBbc(fnCode:Array<Int>, localCount:Int):Bytes {
		var nameBytes = Bytes.ofString("main");
		var sigBytes = Bytes.ofString("()");
		// POOL: u32 strCount=2, [u32 len, bytes], [u32 len, bytes], u32 sigCount=1, u8 SIG_FN, u32 nameIdx=0, u32 sigIdx=1
		var poolLen = 4 + 4 + nameBytes.length + 4 + sigBytes.length + 4 + 1 + 4 + 4;
		var pool = Bytes.alloc(poolLen);
		var pOff = 0;
		writeU32LEBytes(pool, pOff, 2);
		pOff += 4;
		writeU32LEBytes(pool, pOff, nameBytes.length);
		pOff += 4;
		pool.blit(pOff, nameBytes, 0, nameBytes.length);
		pOff += nameBytes.length;
		writeU32LEBytes(pool, pOff, sigBytes.length);
		pOff += 4;
		pool.blit(pOff, sigBytes, 0, sigBytes.length);
		pOff += sigBytes.length;
		writeU32LEBytes(pool, pOff, 1);
		pOff += 4;
		pool.set(pOff, BbcWriter.SIG_FN & 0xFF);
		pOff += 1;
		writeU32LEBytes(pool, pOff, 0);
		pOff += 4;
		writeU32LEBytes(pool, pOff, 1);

		// META: u32 modNameIdx=0, u32 declCount=0, compilerSemanticsHash(16B), typeVmConfigDigest(16B), u32 typeFnCount=0, u32 dataDigestCount=0
		var meta = Bytes.alloc(8 + BbcWriter.DIGEST_BYTES * 2 + 8);
		writeU32LEBytes(meta, 0, 0);
		writeU32LEBytes(meta, 4, 0);
		writeU32LEBytes(meta, 8 + BbcWriter.DIGEST_BYTES * 2, 0);
		writeU32LEBytes(meta, 8 + BbcWriter.DIGEST_BYTES * 2 + 4, 0);

		// BODY: u32 constCount=0, u32 fnCount=1, fnIdx=0, localCount, inoutMask=0, codeLen, code
		var codeBytes = toBytes(fnCode);
		var bodyLen = 8 + 16 + codeBytes.length;
		var body = Bytes.alloc(bodyLen);
		writeU32LEBytes(body, 0, 0);
		writeU32LEBytes(body, 4, 1);
		writeU32LEBytes(body, 8, 0);
		writeU32LEBytes(body, 12, localCount);
		writeU32LEBytes(body, 16, 0);
		writeU32LEBytes(body, 20, codeBytes.length);
		body.blit(24, codeBytes, 0, codeBytes.length);

		// Header (12) + 3 dir entries (48) + sections, total padded to 4B
		var metaOff = 12 + 48;
		var poolOff = metaOff + meta.length;
		var bodyOff = (poolOff + pool.length + 3) & ~3;
		var total = (bodyOff + body.length + 3) & ~3;
		var out = Bytes.alloc(total);
		out.set(0, BbcWriter.MAGIC_0);
		out.set(1, BbcWriter.MAGIC_1);
		out.set(2, BbcWriter.MAGIC_2);
		out.set(3, BbcWriter.MAGIC_3);
		writeU16LEBytes(out, 4, BbcWriter.FORMAT_VERSION);
		writeU16LEBytes(out, 6, 0);
		writeU32LEBytes(out, 8, 3);

		// Dir 0: META
		writeU16LEBytes(out, 12, BbcWriter.SEC_META);
		writeU16LEBytes(out, 14, 0);
		writeU32LEBytes(out, 16, metaOff);
		writeU32LEBytes(out, 20, meta.length);
		writeU32LEBytes(out, 24, 0);
		// Dir 1: POOL
		writeU16LEBytes(out, 28, BbcWriter.SEC_POOL);
		writeU16LEBytes(out, 30, 0);
		writeU32LEBytes(out, 32, poolOff);
		writeU32LEBytes(out, 36, pool.length);
		writeU32LEBytes(out, 40, 0);
		// Dir 2: BODY
		writeU16LEBytes(out, 44, BbcWriter.SEC_BODY);
		writeU16LEBytes(out, 46, 0);
		writeU32LEBytes(out, 48, bodyOff);
		writeU32LEBytes(out, 52, body.length);
		writeU32LEBytes(out, 56, 0);

		out.blit(metaOff, meta, 0, meta.length);
		out.blit(poolOff, pool, 0, pool.length);
		out.blit(bodyOff, body, 0, body.length);
		return out;
	}

	static function testPositiveFnRef():Void {
		// fn 1(x): x + 10
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 0);
		emitConstI32(fn1, 10);
		emitBinop(fn1, BbcWriter.BINOP_ADD);
		emitRet(fn1);

		// fn 0: push 32; lambda fn_ref 1; call indirect(1)
		var fn0:Array<Int> = [];
		emitConstI32(fn0, 32);
		emitLambda(fn0, BbcWriter.LAMBDA_FN_REF, 1);
		emitCall(fn0, BbcWriter.CALL_INDIRECT, 1);
		emitRet(fn0);

		var f1 = lowerOrNull("add10", 1, 1, 1, fn1);
		var f0 = lowerOrNull("main", 0, 0, 0, fn0);
		check("fn_ref lower ok", f0 != null && f1 != null);
		if (f0 == null || f1 == null) return;
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("fn_ref result 42", slots.top == 1 && slots.tags[0] == VmMemory.TAG_I32 && slots.lo[0] == 42, "got=" + slots.lo[0]);
				check("fn_ref liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			case Err(e):
				check("fn_ref exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveScalarClosure():Void {
		// fn 1(cap0, arg0): cap0 + arg0
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 0);
		emitLocalGet(fn1, 1);
		emitBinop(fn1, BbcWriter.BINOP_ADD);
		emitRet(fn1);

		// fn 0: cap=100, fnIdx=1 -> lambda closure(1); arg=23; call indirect(1)
		var fn0:Array<Int> = [];
		emitConstI32(fn0, 23);
		emitConstI32(fn0, 100);
		emitConstI32(fn0, 1);
		emitLambda(fn0, BbcWriter.LAMBDA_CLOSURE, 1);
		emitCall(fn0, BbcWriter.CALL_INDIRECT, 1);
		emitRet(fn0);

		var f1 = lowerOrNull("adder", 1, 1, 2, fn1);
		var f0 = lowerOrNull("main", 0, 0, 0, fn0);
		if (f0 == null || f1 == null) { check("scalar closure lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("scalar closure result 123", slots.top == 1 && slots.lo[0] == 123, "got=" + slots.lo[0]);
				check("scalar closure liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			case Err(e):
				check("scalar closure exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveHeapCaptureAndRc():Void {
		var consts:Array<BbcBodyConst> = [makeStrConst("hello_beep")];
		// fn 1(capStr): return capStr
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 0);
		emitRet(fn1);

		// fn 0: let s = "hello_beep"; closure = lambda(s, fnIdx=1); drop_local s; call closure; drop result
		var fn0:Array<Int> = [];
		emitConstStr(fn0, 0);
		emitLocalLet(fn0, 0);
		emitLocalGet(fn0, 0);
		emitConstI32(fn0, 1);
		emitLambda(fn0, BbcWriter.LAMBDA_CLOSURE, 1);
		emitLocalLet(fn0, 1);
		emitDropLocal(fn0, 0);
		emitLocalGet(fn0, 1);
		emitCall(fn0, BbcWriter.CALL_INDIRECT, 0);
		emitLocalLet(fn0, 2);
		emitDropLocal(fn0, 1);
		emitLocalGet(fn0, 2);
		emitDropLocal(fn0, 2);
		emitRet(fn0);

		var f1 = lowerOrNull("retCap", 1, 0, 1, fn1, consts);
		var f0 = lowerOrNull("main", 0, 0, 3, fn0, consts);
		if (f0 == null || f1 == null) { check("heap capture lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("heap capture returned heap ref", slots.top == 1 && slots.tags[0] == VmMemory.TAG_HEAP_REF);
				var retRef = slots.lo[0];
				var rc = switch (heap.getRefCount(retRef)) { case Ok(v): v; case Err(_): -1; };
				check("heap capture string still alive", rc > 0, "rc=" + rc);
				heap.decRef(retRef);
				check("heap capture liveObjects 0 after caller drop", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			case Err(e):
				check("heap capture exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveNestedClosures():Void {
		// fn 2(innerCap): return innerCap
		var fn2:Array<Int> = [];
		emitLocalGet(fn2, 0);
		emitRet(fn2);

		// fn 1(outerClosure): call outerClosure(0)
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 0);
		emitCall(fn1, BbcWriter.CALL_INDIRECT, 0);
		emitRet(fn1);

		// fn 0: inner = closure(99, fn2); outer = closure(inner, fn1); call outer(0)
		var fn0:Array<Int> = [];
		emitConstI32(fn0, 99);
		emitConstI32(fn0, 2);
		emitLambda(fn0, BbcWriter.LAMBDA_CLOSURE, 1);
		emitConstI32(fn0, 1);
		emitLambda(fn0, BbcWriter.LAMBDA_CLOSURE, 1);
		emitCall(fn0, BbcWriter.CALL_INDIRECT, 0);
		emitRet(fn0);

		var f2 = lowerOrNull("f2", 2, 0, 1, fn2);
		var f1 = lowerOrNull("f1", 1, 0, 1, fn1);
		var f0 = lowerOrNull("f0", 0, 0, 0, fn0);
		if (f0 == null || f1 == null || f2 == null) { check("nested closure lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1, f2]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("nested closure result 99", slots.top == 1 && slots.lo[0] == 99, "got=" + slots.lo[0]);
				check("nested closure liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			case Err(e):
				check("nested closure exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveZeroCaptureClosureAndTailCall():Void {
		// fn 1(x): x * 2
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 0);
		emitConstI32(fn1, 2);
		emitBinop(fn1, BbcWriter.BINOP_MUL);
		emitRet(fn1);

		// fn 0: arg=21; closure(fnIdx=1, 0 caps); tail-call indirect(1)
		var fn0:Array<Int> = [];
		emitConstI32(fn0, 21);
		emitConstI32(fn0, 1);
		emitLambda(fn0, BbcWriter.LAMBDA_CLOSURE, 0);
		emitCall(fn0, BbcWriter.CALL_TAIL, 1);
		emitRet(fn0);

		var f1 = lowerOrNull("dbl", 1, 1, 1, fn1);
		var f0 = lowerOrNull("main", 0, 0, 0, fn0);
		if (f0 == null || f1 == null) { check("zero cap tail lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("zero cap tail result 42", slots.top == 1 && slots.lo[0] == 42, "got=" + slots.lo[0]);
				check("zero cap tail liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			case Err(e):
				check("zero cap tail exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveRecursiveFnRef():Void {
		// fn 1(n, acc): if n == 0 return acc else tail call fn_ref(1)(n-1, acc+n)
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 0);
		emitConstI32(fn1, 0);
		emitBinop(fn1, BbcWriter.BINOP_EQ);
		var ifPos = emitIf(fn1, BbcWriter.IF_BRANCH_FALSE, 0);
		emitLocalGet(fn1, 1);
		emitRet(fn1);
		var elseOff = fn1.length;
		patchI32LE(fn1, ifPos, elseOff);
		emitLocalGet(fn1, 0);
		emitConstI32(fn1, 1);
		emitBinop(fn1, BbcWriter.BINOP_SUB);
		emitLocalGet(fn1, 1);
		emitLocalGet(fn1, 0);
		emitBinop(fn1, BbcWriter.BINOP_ADD);
		emitLambda(fn1, BbcWriter.LAMBDA_FN_REF, 1);
		emitCall(fn1, BbcWriter.CALL_TAIL, 2);
		emitRet(fn1);

		// fn 0: call fn_ref(1)(10, 0) -> 55
		var fn0:Array<Int> = [];
		emitConstI32(fn0, 10);
		emitConstI32(fn0, 0);
		emitLambda(fn0, BbcWriter.LAMBDA_FN_REF, 1);
		emitCall(fn0, BbcWriter.CALL_INDIRECT, 2);
		emitRet(fn0);

		var f1 = lowerOrNull("sumTail", 1, 2, 2, fn1);
		var f0 = lowerOrNull("main", 0, 0, 0, fn0);
		if (f0 == null || f1 == null) { check("rec fn_ref lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("rec fn_ref sum(10)=55", slots.top == 1 && slots.lo[0] == 55, "got=" + slots.lo[0]);
				check("rec fn_ref liveObjects 0", heap.getStats().liveObjects == 0);
			case Err(e):
				check("rec fn_ref exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveBreakContinue():Void {
		// sum = 0; i = 0; while i < 10 { i = i + 1; if i == 3 continue; if i == 6 break; sum = sum + i; } -> 1+2+4+5 = 12
		var c:Array<Int> = [];
		emitConstI32(c, 0);
		emitLocalLet(c, 0); // i
		emitConstI32(c, 0);
		emitLocalLet(c, 1); // sum

		var condOff = c.length;
		emitLocalGet(c, 0);
		emitConstI32(c, 10);
		emitBinop(c, BbcWriter.BINOP_LT);
		var wPos = emitWhile(c, 0);

		// i = i + 1
		emitLocalGet(c, 0);
		emitConstI32(c, 1);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitLocalSet(c, 0);

		// if i == 3 continue 0
		emitLocalGet(c, 0);
		emitConstI32(c, 3);
		emitBinop(c, BbcWriter.BINOP_EQ);
		var if3Pos = emitIf(c, BbcWriter.IF_BRANCH_FALSE, 0);
		emitContinue(c, 0);
		patchI32LE(c, if3Pos, c.length);

		// if i == 6 break 0
		emitLocalGet(c, 0);
		emitConstI32(c, 6);
		emitBinop(c, BbcWriter.BINOP_EQ);
		var if6Pos = emitIf(c, BbcWriter.IF_BRANCH_FALSE, 0);
		emitBreak(c, 0);
		patchI32LE(c, if6Pos, c.length);

		// sum = sum + i
		emitLocalGet(c, 1);
		emitLocalGet(c, 0);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitLocalSet(c, 1);

		// backward jump to condOff
		emitIf(c, BbcWriter.IF_JUMP, condOff);
		var endOff = c.length;
		patchI32LE(c, wPos, endOff);

		emitLocalGet(c, 1);
		emitRet(c);

		var f = lowerOrNull("breakCont", 0, 0, 2, c);
		if (f == null) { check("break/continue lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f, makeMod([f]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("break/continue sum=12", slots.top == 1 && slots.lo[0] == 12, "got=" + slots.lo[0]);
			case Err(e):
				check("break/continue exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveNestedLoopDepth():Void {
		// Nested while: outer runs i=0..4, inner runs j=0..4
		// When i==2 && j==1 -> break 1 (exits outer loop!)
		// Track count of inner iterations completed (should be: i=0: 4, i=1: 4, i=2: 1 -> 9)
		var c:Array<Int> = [];
		emitConstI32(c, 0);
		emitLocalLet(c, 0); // i
		emitConstI32(c, 0);
		emitLocalLet(c, 1); // j
		emitConstI32(c, 0);
		emitLocalLet(c, 2); // count

		var outerCond = c.length;
		emitLocalGet(c, 0);
		emitConstI32(c, 4);
		emitBinop(c, BbcWriter.BINOP_LT);
		var outerW = emitWhile(c, 0);

		emitConstI32(c, 0);
		emitLocalSet(c, 1); // j = 0

		var innerCond = c.length;
		emitLocalGet(c, 1);
		emitConstI32(c, 4);
		emitBinop(c, BbcWriter.BINOP_LT);
		var innerW = emitWhile(c, 0);

		// if i == 2 && j == 1 -> break 1
		emitLocalGet(c, 0);
		emitConstI32(c, 2);
		emitBinop(c, BbcWriter.BINOP_EQ);
		var ifI = emitIf(c, BbcWriter.IF_BRANCH_FALSE, 0);
		emitLocalGet(c, 1);
		emitConstI32(c, 1);
		emitBinop(c, BbcWriter.BINOP_EQ);
		var ifJ = emitIf(c, BbcWriter.IF_BRANCH_FALSE, 0);
		emitBreak(c, 1);
		patchI32LE(c, ifJ, c.length);
		patchI32LE(c, ifI, c.length);

		// count = count + 1
		emitLocalGet(c, 2);
		emitConstI32(c, 1);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitLocalSet(c, 2);

		// j = j + 1
		emitLocalGet(c, 1);
		emitConstI32(c, 1);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitLocalSet(c, 1);

		emitIf(c, BbcWriter.IF_JUMP, innerCond);
		patchI32LE(c, innerW, c.length);

		// i = i + 1
		emitLocalGet(c, 0);
		emitConstI32(c, 1);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitLocalSet(c, 0);

		emitIf(c, BbcWriter.IF_JUMP, outerCond);
		patchI32LE(c, outerW, c.length);

		emitLocalGet(c, 2);
		emitRet(c);

		var f = lowerOrNull("nestedBreak1", 0, 0, 3, c);
		if (f == null) { check("nested break 1 lower", false); return; }
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f, makeMod([f]), makeHeap(), makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("nested break 1 count=9", slots.top == 1 && slots.lo[0] == 9, "got=" + slots.lo[0]);
			case Err(e):
				check("nested break 1 exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveBreakWithValue():Void {
		// while true { push 77; break 0; } -> returns 77 on stack
		var c:Array<Int> = [];
		var condOff = c.length;
		emitConstBool(c, true);
		var wPos = emitWhile(c, 0);
		emitConstI32(c, 77);
		emitBreak(c, 0);
		emitIf(c, BbcWriter.IF_JUMP, condOff);
		patchI32LE(c, wPos, c.length);
		emitRet(c);

		var f = lowerOrNull("breakVal", 0, 0, 0, c);
		if (f == null) { check("break val lower", false); return; }
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f, makeMod([f]), makeHeap(), makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("break with value 77", slots.top == 1 && slots.lo[0] == 77, "got=" + slots.lo[0]);
			case Err(e):
				check("break val exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveEndToEndBbc():Void {
		// Build valid .bbc with while loop + break 0 + lambda fn_ref 0
		var c:Array<Int> = [];
		var condOff = c.length;
		emitConstBool(c, true);
		var wPos = emitWhile(c, 0);
		emitLambda(c, BbcWriter.LAMBDA_FN_REF, 0);
		emitBreak(c, 0);
		emitIf(c, BbcWriter.IF_JUMP, condOff);
		patchI32LE(c, wPos, c.length);
		emitRet(c);

		var bbcBytes = buildSimpleBbc(c, 0);
		switch (BbcReader.decode(bbcBytes)) {
			case Err(re):
				check("e2e bbc decode ok", false, re.code + ": " + re.message);
			case Ok(dec):
				switch (VmLower.lowerModule(dec, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
					case Err(le):
						check("e2e lower ok", false, VmLower.errorCodeName(le.code) + ": " + le.message);
					case Ok(fm):
						var slots = new VmL1Slots(16, 4096);
						var res = runMod(fm.functions[0], fm, makeHeap(), makeMeter(), slots);
						switch (res) {
							case Ok(_):
								check("e2e lambda fn_ref + break ok", slots.top == 1 && slots.tags[0] == VmMemory.TAG_I32 && slots.lo[0] == 0);
							case Err(ee):
								check("e2e exec ok", false, VmExec.errorCodeName(ee.code) + ": " + ee.message);
						}
				}
		}
	}

	static function testNegativeLowerValidation():Void {
		// Invalid lambdaKind = 2
		var badKind:Array<Int> = [];
		emitLambda(badKind, 2, 0);
		switch (VmLower.lowerCode("badKind", 0, 0, 0, 0, toBytes(badKind), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check("reject lambdaKind 2", false);
			case Err(e): check("reject lambdaKind 2", e.code == LOWER_INVALID_LAMBDA_KIND, VmLower.errorCodeName(e.code));
		}

		// Truncated lambda
		var truncLam:Array<Int> = [BbcWriter.OP_LAMBDA, 0, 1];
		switch (VmLower.lowerCode("truncLam", 0, 0, 0, 0, toBytes(truncLam), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check("reject truncated lambda", false);
			case Err(e): check("reject truncated lambda", e.code == LOWER_TRUNCATED_OPCODE, VmLower.errorCodeName(e.code));
		}

		// Lambda high-bit-31 set
		var hiLam:Array<Int> = [BbcWriter.OP_LAMBDA, 0, 0, 0, 0, 0x80];
		switch (VmLower.lowerCode("hiLam", 0, 0, 0, 0, toBytes(hiLam), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check("reject lambda high bit 31", false);
			case Err(e): check("reject lambda high bit 31", e.code == LOWER_INVALID_COUNT, VmLower.errorCodeName(e.code));
		}

		// Closure captureCount > MAX_CHILD_REFS_U16
		var bigCap:Array<Int> = [];
		emitLambda(bigCap, BbcWriter.LAMBDA_CLOSURE, VmSlabHeap.MAX_CHILD_REFS_U16 + 1);
		switch (VmLower.lowerCode("bigCap", 0, 0, 0, 0, toBytes(bigCap), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check("reject captureCount > u16", false);
			case Err(e): check("reject captureCount > u16", e.code == LOWER_INVALID_COUNT, VmLower.errorCodeName(e.code));
		}

		// break 0 outside loop
		var outBreak:Array<Int> = [];
		emitBreak(outBreak, 0);
		switch (VmLower.lowerCode("outBreak", 0, 0, 0, 0, toBytes(outBreak), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check("reject break outside loop", false);
			case Err(e): check("reject break outside loop", e.code == LOWER_INVALID_LOOP_DEPTH, VmLower.errorCodeName(e.code));
		}

		// continue 0 outside loop
		var outCont:Array<Int> = [];
		emitContinue(outCont, 0);
		switch (VmLower.lowerCode("outCont", 0, 0, 0, 0, toBytes(outCont), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check("reject continue outside loop", false);
			case Err(e): check("reject continue outside loop", e.code == LOWER_INVALID_LOOP_DEPTH, VmLower.errorCodeName(e.code));
		}

		// break 1 inside single loop
		var deepBreak:Array<Int> = [];
		emitConstBool(deepBreak, true);
		var wPos = emitWhile(deepBreak, 0);
		emitBreak(deepBreak, 1);
		patchI32LE(deepBreak, wPos, deepBreak.length);
		switch (VmLower.lowerCode("deepBreak", 0, 0, 0, 0, toBytes(deepBreak), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check("reject break depth=1 in 1 loop", false);
			case Err(e): check("reject break depth=1 in 1 loop", e.code == LOWER_INVALID_LOOP_DEPTH, VmLower.errorCodeName(e.code));
		}

		// truncated break
		var truncBrk:Array<Int> = [BbcWriter.OP_BREAK, 0, 0];
		switch (VmLower.lowerCode("truncBrk", 0, 0, 0, 0, toBytes(truncBrk), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(_): check("reject truncated break", false);
			case Err(e): check("reject truncated break", e.code == LOWER_TRUNCATED_OPCODE, VmLower.errorCodeName(e.code));
		}

		// BbcReader rejects invalid lambdaKind
		var bbcBad = buildSimpleBbc(badKind, 0);
		switch (BbcReader.decode(bbcBad)) {
			case Ok(_): check("BbcReader rejects lambdaKind 2", false);
			case Err(e): check("BbcReader rejects lambdaKind 2", e.code == "INVALID_LAMBDA_KIND", e.code);
		}
	}

	static function emitSwitchScalar(buf:Array<Int>, target:Int):Int {
		emitU8(buf, BbcWriter.OP_SWITCH_SCALAR);
		var pos = buf.length;
		emitI32LE(buf, target);
		return pos;
	}

	static function testPositiveInoutClosure():Void {
		// fn 1(cap0, inout param1): param1 = param1 + cap0; return param1
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 1);
		emitLocalGet(fn1, 0);
		emitBinop(fn1, BbcWriter.BINOP_ADD);
		emitLocalSet(fn1, 1);
		emitLocalGet(fn1, 1);
		emitRet(fn1);

		// fn 0: let x = 10; call closure(cap0=32, fn1)(inout slot 0) -> x becomes 42, ret 42
		var fn0:Array<Int> = [];
		emitConstI32(fn0, 10);
		emitLocalLet(fn0, 0);
		emitConstI32(fn0, 0); // inout caller slot index = 0
		emitConstI32(fn0, 32); // cap0 = 32
		emitConstI32(fn0, 1); // fnIdx = 1
		emitLambda(fn0, BbcWriter.LAMBDA_CLOSURE, 1);
		emitCall(fn0, BbcWriter.CALL_INDIRECT, 1);
		emitLocalLet(fn0, 1); // retVal
		emitLocalGet(fn0, 0); // updated x
		emitLocalGet(fn0, 1); // retVal
		emitBinop(fn0, BbcWriter.BINOP_ADD);
		emitRet(fn0);

		// inoutMask = (1 << 1) = 2 because paramSlot = capCount(1) + argI(0) = 1
		var f1 = switch (VmLower.lowerCode("inoutClos", 1, 1, 2, 2, toBytes(fn1), VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(f): f;
			case Err(e):
				Console.log("LOWER ERR inoutClos: " + VmLower.errorCodeName(e.code) + " " + e.message);
				null;
		};
		var f0 = lowerOrNull("mainInoutClos", 0, 0, 2, fn0);
		if (f0 == null || f1 == null) { check("inout closure lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				// x=42, retVal=42 -> sum=84
				check("inout closure writeback 42+42=84", slots.top == 1 && slots.lo[0] == 84, "got=" + slots.lo[0]);
				check("inout closure liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			case Err(e):
				check("inout closure exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveMixedScalarAndHeapCaptures():Void {
		var consts:Array<BbcBodyConst> = [makeStrConst("mix_alpha"), makeStrConst("mix_beta")];
		// fn 1(cap0:i32, cap1:heapStr, cap2:i32, cap3:heapStr): return cap0 + cap2 (and drop heap refs on exit)
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 0);
		emitLocalGet(fn1, 2);
		emitBinop(fn1, BbcWriter.BINOP_ADD);
		emitRet(fn1);

		// fn 0: push cap0=17, cap1="mix_alpha", cap2=25, cap3="mix_beta", fnIdx=1 -> closure(4)
		// childCount = 2 < captureCount = 4
		var fn0:Array<Int> = [];
		emitConstI32(fn0, 17);
		emitConstStr(fn0, 0);
		emitConstI32(fn0, 25);
		emitConstStr(fn0, 1);
		emitConstI32(fn0, 1);
		emitLambda(fn0, BbcWriter.LAMBDA_CLOSURE, 4);
		emitCall(fn0, BbcWriter.CALL_INDIRECT, 0);
		emitRet(fn0);

		var f1 = lowerOrNull("mixCallee", 1, 0, 4, fn1, consts);
		var f0 = lowerOrNull("mixMain", 0, 0, 0, fn0, consts);
		if (f0 == null || f1 == null) { check("mixed captures lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("mixed captures scalar order 17+25=42", slots.top == 1 && slots.lo[0] == 42, "got=" + slots.lo[0]);
				check("mixed captures liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			case Err(e):
				check("mixed captures exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveHeapClosureTailCall():Void {
		var consts:Array<BbcBodyConst> = [makeStrConst("tail_cap_str")];
		// fn 1(capStr, argBonus): return argBonus + 100 (callee owns capStr copy and frees it on return)
		var fn1:Array<Int> = [];
		emitLocalGet(fn1, 1);
		emitConstI32(fn1, 100);
		emitBinop(fn1, BbcWriter.BINOP_ADD);
		emitRet(fn1);

		// fn 0: arg=7; closure(cap="tail_cap_str", fn1) invoked with CALL_TAIL
		var fn0:Array<Int> = [];
		emitConstI32(fn0, 7);
		emitConstStr(fn0, 0);
		emitConstI32(fn0, 1);
		emitLambda(fn0, BbcWriter.LAMBDA_CLOSURE, 1);
		emitCall(fn0, BbcWriter.CALL_TAIL, 1);
		emitRet(fn0);

		var f1 = lowerOrNull("tailHeapCallee", 1, 1, 2, fn1, consts);
		var f0 = lowerOrNull("tailHeapMain", 0, 0, 0, fn0, consts);
		if (f0 == null || f1 == null) { check("heap closure tail lower", false); return; }
		var heap = makeHeap();
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f0, makeMod([f0, f1]), heap, makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("heap closure tail result 107", slots.top == 1 && slots.lo[0] == 107, "got=" + slots.lo[0]);
				check("heap closure tail liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			case Err(e):
				check("heap closure tail exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveSwitchScalarBreakContinue():Void {
		// Outer while (i < 5): i = i + 1; inner while (j < 3): j = j + 1;
		//   switch (j) { case 1: continue 0; case 2: if (i == 4) break 1; sum += i * 10 + j; case 3: break 0; }
		// Trace:
		//   i=1: j=1->cont, j=2->sum+=12, j=3->brk inner
		//   i=2: j=1->cont, j=2->sum+=22, j=3->brk inner
		//   i=3: j=1->cont, j=2->sum+=32, j=3->brk inner
		//   i=4: j=1->cont, j=2->brk outer (1)
		// Total sum = 12 + 22 + 32 = 66
		var c:Array<Int> = [];
		emitConstI32(c, 0);
		emitLocalLet(c, 0); // i
		emitConstI32(c, 0);
		emitLocalLet(c, 1); // j
		emitConstI32(c, 0);
		emitLocalLet(c, 2); // sum

		var outerCond = c.length;
		emitLocalGet(c, 0);
		emitConstI32(c, 5);
		emitBinop(c, BbcWriter.BINOP_LT);
		var outerW = emitWhile(c, 0);

		emitLocalGet(c, 0);
		emitConstI32(c, 1);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitLocalSet(c, 0);

		emitConstI32(c, 0);
		emitLocalSet(c, 1);

		var innerCond = c.length;
		emitLocalGet(c, 1);
		emitConstI32(c, 3);
		emitBinop(c, BbcWriter.BINOP_LT);
		var innerW = emitWhile(c, 0);

		emitLocalGet(c, 1);
		emitConstI32(c, 1);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitLocalSet(c, 1);

		// switch_scalar on j
		emitLocalGet(c, 1);
		// case 1: continue 0 (pops scrutinee only when matched)
		emitConstI32(c, 1);
		var sw1 = emitSwitchScalar(c, 0);
		// case 2:
		emitConstI32(c, 2);
		var sw2 = emitSwitchScalar(c, 0);
		// case 3:
		emitConstI32(c, 3);
		var sw3 = emitSwitchScalar(c, 0);
		// fallthrough (unreachable here, pop scrutinee via local_set temp 3)
		emitLocalSet(c, 3);
		var jmpEndDefault = emitIf(c, BbcWriter.IF_JUMP, 0);

		// case 1 body (continue 0)
		patchI32LE(c, sw1, c.length);
		emitContinue(c, 0);

		// case 2 body (if i == 4 break 1; sum += i * 10 + j)
		patchI32LE(c, sw2, c.length);
		emitLocalGet(c, 0);
		emitConstI32(c, 4);
		emitBinop(c, BbcWriter.BINOP_EQ);
		var if4 = emitIf(c, BbcWriter.IF_BRANCH_FALSE, 0);
		emitBreak(c, 1);
		patchI32LE(c, if4, c.length);
		emitLocalGet(c, 2);
		emitLocalGet(c, 0);
		emitConstI32(c, 10);
		emitBinop(c, BbcWriter.BINOP_MUL);
		emitLocalGet(c, 1);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitBinop(c, BbcWriter.BINOP_ADD);
		emitLocalSet(c, 2);
		var jmpEndCase2 = emitIf(c, BbcWriter.IF_JUMP, 0);

		// case 3 body (break 0)
		patchI32LE(c, sw3, c.length);
		emitBreak(c, 0);

		var swEnd = c.length;
		patchI32LE(c, jmpEndDefault, swEnd);
		patchI32LE(c, jmpEndCase2, swEnd);

		emitIf(c, BbcWriter.IF_JUMP, innerCond);
		patchI32LE(c, innerW, c.length);

		emitIf(c, BbcWriter.IF_JUMP, outerCond);
		patchI32LE(c, outerW, c.length);

		emitLocalGet(c, 2);
		emitRet(c);

		var f = lowerOrNull("switchBrkCont", 0, 0, 4, c);
		if (f == null) { check("switch_scalar break/continue lower", false); return; }
		var slots = new VmL1Slots(16, 4096);
		var res = runMod(f, makeMod([f]), makeHeap(), makeMeter(), slots);
		switch (res) {
			case Ok(_):
				check("switch_scalar break/continue sum=66", slots.top == 1 && slots.lo[0] == 66, "got=" + slots.lo[0]);
			case Err(e):
				check("switch_scalar break/continue exec ok", false, VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function testPositiveBirToBbcClosureEndToEnd():Void {
		var sp:IrSpan = { fileIdx: 0, start: 0, end: 0, line: 1, col: 1 };
		var intTy = IrType.TInt(32);
		var mkExpr = function(kind:IrExprKind):IrExpr {
			return { kind: kind, ty: intTy, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead };
		};
		var baseVar:IrVar = { id: 1, name: "base", ty: intTy, isMutable: false, isInout: false, isCaptured: true, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp };
		var xVar:IrVar = { id: 2, name: "x", ty: intTy, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp };
		var fnVar:IrVar = { id: 3, name: "adder", ty: intTy, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp };

		var lambdaBody = mkExpr(EBinOp(BOAdd, mkExpr(ELocal(baseVar)), mkExpr(ELocal(xVar))));
		var lambdaFn:IrFunc = { args: [xVar], retTy: intTy, body: lambdaBody, span: sp };

		// main(): let base = 30; let adder = fn(x) => base + x; return adder(12);
		var mainBody = mkExpr(EBlock([
			mkExpr(EVar(baseVar, mkExpr(EConst(ICInt(30))))),
			mkExpr(EVar(fnVar, mkExpr(EFunction(lambdaFn)))),
			mkExpr(EReturn(mkExpr(ECall(mkExpr(ELocal(fnVar)), [mkExpr(EConst(ICInt(12)))]))))
		]));
		var mainFn:IrFunc = { args: [], retTy: intTy, body: mainBody, span: sp };

		var modDecl:IrClassDecl = {
			typeId: 1,
			fullName: "ClosureE2E",
			pack: [],
			name: "ClosureE2E",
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
			name: "ClosureE2E",
			fileIdx: 0,
			filePath: "ClosureE2E.beep",
			imports: [],
			decls: [IrTypeDecl.IDClass(modDecl)],
			dataTables: [],
			span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [irMod],
			mainModule: "ClosureE2E",
			mainType: "ClosureE2E"
		};
		switch (BirToBbc.emit(prog)) {
			case Err(be):
				check("bir2bbc closure emit ok", false, be.code + ": " + be.message);
			case Ok(emitRes):
				switch (BbcReader.decode(emitRes.bytes)) {
					case Err(re):
						check("bir2bbc closure decode ok", false, re.code + ": " + re.message);
					case Ok(dec):
						switch (VmLower.lowerModule(dec, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
							case Err(le):
								check("bir2bbc closure lower ok", false, VmLower.errorCodeName(le.code) + ": " + le.message);
							case Ok(fm):
								var heap = makeHeap();
								var slots = new VmL1Slots(16, 4096);
								switch (runMod(fm.functions[0], fm, heap, makeMeter(), slots)) {
									case Ok(_):
										check("bir2bbc closure result 42", slots.top == 1 && slots.lo[0] == 42, "got=" + slots.lo[0]);
										check("bir2bbc closure liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
									case Err(ee):
										check("bir2bbc closure exec ok", false, VmExec.errorCodeName(ee.code) + ": " + ee.message);
								}
						}
				}
		}
	}

	static function testNegativeRuntimeTraps():Void {
		// CALL_DIRECT with closure heap ref must be rejected and free closure ref
		var cDirectClos:Array<Int> = [];
		emitConstI32(cDirectClos, 5);
		emitConstI32(cDirectClos, 1);
		emitLambda(cDirectClos, BbcWriter.LAMBDA_CLOSURE, 1);
		emitCall(cDirectClos, BbcWriter.CALL_DIRECT, 0);
		emitRet(cDirectClos);
		var fDirectClos = lowerOrNull("directClos", 0, 0, 0, cDirectClos);
		if (fDirectClos != null) {
			var heap = makeHeap();
			var slots = new VmL1Slots(16, 4096);
			switch (runMod(fDirectClos, makeMod([fDirectClos]), heap, makeMeter(), slots)) {
				case Ok(_): check("reject CALL_DIRECT on closure ref", false);
				case Err(e):
					check("reject CALL_DIRECT on closure ref", e.code == VM_EXEC_TYPE_ERROR, VmExec.errorCodeName(e.code));
					check("CALL_DIRECT closure trap liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			}
		}

		// No-L3-in-L2: capturing TAG_ARENA_HANDLE traps and frees already-popped L2 capture
		var consts:Array<BbcBodyConst> = [makeStrConst("owned_before_l3")];
		var cL3:Array<Int> = [];
		emitConstStr(cL3, 0);
		emitLocalGet(cL3, 0); // holds TAG_ARENA_HANDLE
		emitConstI32(cL3, 1);
		emitLambda(cL3, BbcWriter.LAMBDA_CLOSURE, 2);
		emitRet(cL3);
		var fL3 = lowerOrNull("l3Cap", 0, 0, 1, cL3, consts);
		if (fL3 != null) {
			var heap = makeHeap();
			var locals = new VmL1Slots(4, 4096);
			locals.pushArenaHandle(7, 1);
			var slots = new VmL1Slots(16, 4096);
			switch (runMod(fL3, makeMod([fL3]), heap, makeMeter(), slots, locals)) {
				case Ok(_): check("reject L3 handle in closure", false);
				case Err(e):
					check("reject L3 handle in closure", e.code == VM_EXEC_ARENA_IN_L2, VmExec.errorCodeName(e.code));
					check("L3 trap liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			}
		}

		// Heap required for closure
		var cNoHeap:Array<Int> = [];
		emitConstI32(cNoHeap, 1);
		emitLambda(cNoHeap, BbcWriter.LAMBDA_CLOSURE, 0);
		emitRet(cNoHeap);
		var fNoHeap = lowerOrNull("noHeap", 0, 0, 0, cNoHeap);
		if (fNoHeap != null) {
			var slots = new VmL1Slots(16, 4096);
			switch (runMod(fNoHeap, makeMod([fNoHeap]), null, makeMeter(), slots)) {
				case Ok(_): check("reject closure without heap", false);
				case Err(e): check("reject closure without heap", e.code == VM_EXEC_HEAP_REQUIRED, VmExec.errorCodeName(e.code));
			}
		}

		// Stack underflow for closure
		var cUnder:Array<Int> = [];
		emitLambda(cUnder, BbcWriter.LAMBDA_CLOSURE, 1);
		emitRet(cUnder);
		var fUnder = lowerOrNull("under", 0, 0, 0, cUnder);
		if (fUnder != null) {
			var slots = new VmL1Slots(16, 4096);
			switch (runMod(fUnder, makeMod([fUnder]), makeHeap(), makeMeter(), slots)) {
				case Ok(_): check("reject closure stack underflow", false);
				case Err(e): check("reject closure stack underflow", e.code == VM_EXEC_STACK_UNDERFLOW, VmExec.errorCodeName(e.code));
			}
		}

		// Non-closure heap ref passed to OP_CALL traps with VM_EXEC_TYPE_ERROR and frees ref
		var cNonCl:Array<Int> = [];
		emitConstStr(cNonCl, 0);
		emitCall(cNonCl, BbcWriter.CALL_INDIRECT, 0);
		emitRet(cNonCl);
		var fNonCl = lowerOrNull("nonCl", 0, 0, 0, cNonCl, consts);
		if (fNonCl != null) {
			var heap = makeHeap();
			var slots = new VmL1Slots(16, 4096);
			switch (runMod(fNonCl, makeMod([fNonCl]), heap, makeMeter(), slots)) {
				case Ok(_): check("reject non-closure call ref", false);
				case Err(e):
					check("reject non-closure call ref", e.code == VM_EXEC_TYPE_ERROR, VmExec.errorCodeName(e.code));
					check("non-closure trap liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			}
		}

		// Infinite continue loop traps with VM_EXEC_FUEL_EXHAUSTED
		var cInf:Array<Int> = [];
		var condOff = cInf.length;
		emitConstBool(cInf, true);
		var wPos = emitWhile(cInf, 0);
		emitContinue(cInf, 0);
		emitIf(cInf, BbcWriter.IF_JUMP, condOff);
		patchI32LE(cInf, wPos, cInf.length);
		emitRet(cInf);
		var fInf = lowerOrNull("infCont", 0, 0, 0, cInf);
		if (fInf != null) {
			var slots = new VmL1Slots(16, 4096);
			switch (runMod(fInf, makeMod([fInf]), makeHeap(), makeMeter(50), slots)) {
				case Ok(_): check("infinite continue traps on fuel", false);
				case Err(e): check("infinite continue traps on fuel", e.code == VM_EXEC_FUEL_EXHAUSTED, VmExec.errorCodeName(e.code));
			}
		}

		// Alloc quota exceeded traps cleanly with liveObjects == 0
		var cQuota:Array<Int> = [];
		emitConstStr(cQuota, 0);
		emitConstI32(cQuota, 1);
		emitLambda(cQuota, BbcWriter.LAMBDA_CLOSURE, 1);
		emitRet(cQuota);
		var fQuota = lowerOrNull("quota", 0, 0, 0, cQuota, consts);
		if (fQuota != null) {
			var heap = makeHeap();
			var slots = new VmL1Slots(16, 4096);
			// Enough for string alloc (~15B); below closure payload (~36B)
			switch (runMod(fQuota, makeMod([fQuota]), heap, makeMeter(1000, 20), slots)) {
				case Ok(_): check("closure alloc quota traps", false);
				case Err(e):
					check("closure alloc quota traps", e.code == VM_EXEC_MEMORY_ERROR, VmExec.errorCodeName(e.code));
					check("closure quota trap liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			}
		}

		// captureCount + argCount > callee.localCount traps and frees all refs
		var fnSmall:Array<Int> = [];
		emitConstI32(fnSmall, 1);
		emitRet(fnSmall);
		var cTooMany:Array<Int> = [];
		emitConstStr(cTooMany, 0); // arg 0 (heap ref)
		emitConstStr(cTooMany, 0); // cap 0 (heap ref)
		emitConstI32(cTooMany, 1);
		emitLambda(cTooMany, BbcWriter.LAMBDA_CLOSURE, 1);
		emitCall(cTooMany, BbcWriter.CALL_INDIRECT, 1);
		emitRet(cTooMany);
		var fSmall = lowerOrNull("small", 1, 0, 1, fnSmall, consts);
		var fTooMany = lowerOrNull("tooMany", 0, 0, 0, cTooMany, consts);
		if (fSmall != null && fTooMany != null) {
			var heap = makeHeap();
			var slots = new VmL1Slots(16, 4096);
			switch (runMod(fTooMany, makeMod([fTooMany, fSmall]), heap, makeMeter(), slots)) {
				case Ok(_): check("cap+arg > localCount traps", false);
				case Err(e):
					check("cap+arg > localCount traps", e.code == VM_EXEC_TYPE_ERROR, VmExec.errorCodeName(e.code));
					check("cap+arg trap liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			}
		}

		// Owned entry frame (locals == null) holding L2 heap ref in local slot traps cleanly
		var cOwnedEntry:Array<Int> = [];
		emitConstStr(cOwnedEntry, 0);
		emitLocalSet(cOwnedEntry, 0);
		emitConstI32(cOwnedEntry, -2147483648);
		emitConstI32(cOwnedEntry, -1);
		emitBinop(cOwnedEntry, BbcWriter.BINOP_DIV);
		emitRet(cOwnedEntry);
		var fOwnedEntry = lowerOrNull("ownedEntryTrap", 0, 0, 1, cOwnedEntry, consts);
		if (fOwnedEntry != null) {
			var heap = makeHeap();
			var slots = new VmL1Slots(16, 4096);
			switch (runMod(fOwnedEntry, makeMod([fOwnedEntry]), heap, makeMeter(), slots)) {
				case Ok(_): check("owned entry trap returns err", false);
				case Err(e):
					check("owned entry trap returns err", e.code == VM_EXEC_PANIC, VmExec.errorCodeName(e.code));
					check("owned entry trap liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			}
		} else {
			check("owned entry trap lower", false);
		}

		// Top-level CALL_TAIL into closure with L2 heap capture, then nested call traps:
		// callStack[0] is the VM-owned tail-called frame and must be released by unwindAll.
		var cTailEntry:Array<Int> = [];
		emitConstStr(cTailEntry, 0); // cap 0 (L2 heap ref)
		emitConstI32(cTailEntry, 1); // closure fnIdx = 1
		emitLambda(cTailEntry, BbcWriter.LAMBDA_CLOSURE, 1);
		emitCall(cTailEntry, BbcWriter.CALL_TAIL, 0);
		emitRet(cTailEntry);

		var cTailCl:Array<Int> = [];
		emitConstI32(cTailCl, 2); // direct call to fnIdx = 2 (pushes owned frame to callStack[0])
		emitCall(cTailCl, BbcWriter.CALL_DIRECT, 0);
		emitRet(cTailCl);

		var cBoom:Array<Int> = [];
		emitConstI32(cBoom, -2147483648);
		emitConstI32(cBoom, -1);
		emitBinop(cBoom, BbcWriter.BINOP_DIV);
		emitRet(cBoom);

		var fTailEntry = lowerOrNull("tailEntryTrap", 0, 0, 0, cTailEntry, consts);
		var fTailCl = lowerOrNull("tailClTrap", 1, 0, 1, cTailCl, consts);
		var fBoom = lowerOrNull("boomTrap", 2, 0, 0, cBoom, consts);
		if (fTailEntry != null && fTailCl != null && fBoom != null) {
			var heap = makeHeap();
			var slots = new VmL1Slots(16, 4096);
			var callerLocals = new VmL1Slots(4, 4096);
			switch (runMod(fTailEntry, makeMod([fTailEntry, fTailCl, fBoom]), heap, makeMeter(), slots, callerLocals)) {
				case Ok(_): check("tail closure nested trap returns err", false);
				case Err(e):
					check("tail closure nested trap returns err", e.code == VM_EXEC_PANIC, VmExec.errorCodeName(e.code));
					check("tail closure nested trap liveObjects 0", heap.getStats().liveObjects == 0, "live=" + heap.getStats().liveObjects);
			}
		} else {
			check("tail closure nested trap lower", false);
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testPositiveFnRef();
		testPositiveScalarClosure();
		testPositiveHeapCaptureAndRc();
		testPositiveNestedClosures();
		testPositiveZeroCaptureClosureAndTailCall();
		testPositiveRecursiveFnRef();
		testPositiveBreakContinue();
		testPositiveNestedLoopDepth();
		testPositiveBreakWithValue();
		testPositiveInoutClosure();
		testPositiveMixedScalarAndHeapCaptures();
		testPositiveHeapClosureTailCall();
		testPositiveSwitchScalarBreakContinue();
		testPositiveEndToEndBbc();
		testPositiveBirToBbcClosureEndToEnd();
		testNegativeLowerValidation();
		testNegativeRuntimeTraps();
		Console.log("VmExecClosureLoopTest: passed=" + passed + " failed=" + failed);
	}

	@:test("VmExecClosureLoopTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmExecClosureLoopTest failures");
		Test.ok(passed > 0, "VmExecClosureLoopTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

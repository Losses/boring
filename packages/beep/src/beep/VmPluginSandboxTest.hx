package beep;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import std.Console;
import std.Process;
import std.Result;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BirToBbc;
import beep.Lexer;
import beep.Parser;
import beep.Typer;
import beep.TyperLowerSync;
import beep.TyperSymbols;
import beep.TyperSymbols.ModuleInput;
import beep.VmExecCallFrame;
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmMemory;
import beep.VmPlugin;
import beep.VmPlugin.VmPluginConfig;
import beep.VmPlugin.VmPluginErrorCode;
import beep.VmPlugin.VmPluginInstance;
import beep.VmSandbox.SipHash24;
import std.Test;

class VmPluginSandboxTest {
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

	static function copyBytes(src:Bytes):Bytes {
		var dst = Bytes.alloc(src.length);
		var i = 0;
		while (i < src.length) {
			dst.set(i, src.get(i));
			i = i + 1;
		}
		return dst;
	}

	static function readU16LE(b:Bytes, off:Int):Int {
		return (b.get(off) & 0xFF) | ((b.get(off + 1) & 0xFF) << 8);
	}

	static function readU32LE(b:Bytes, off:Int):Int {
		return (b.get(off) & 0xFF)
			| ((b.get(off + 1) & 0xFF) << 8)
			| ((b.get(off + 2) & 0xFF) << 16)
			| ((b.get(off + 3) & 0xFF) << 24);
	}

	static function writeU16LE(b:Bytes, off:Int, v:Int):Void {
		b.set(off, v & 0xFF);
		b.set(off + 1, (v >>> 8) & 0xFF);
	}

	static function findSectionOffset(b:Bytes, secId:Int):Int {
		var secCount = readU16LE(b, 8);
		var i = 0;
		while (i < secCount) {
			var dirOff = 12 + i * 16;
			if (readU16LE(b, dirOff) == secId) {
				return readU32LE(b, dirOff + 4);
			}
			i = i + 1;
		}
		return -1;
	}

	static function compileSourceToBbc(modName:String, src:String):Null<Bytes> {
		var toks = switch (Lexer.tokenize(modName + ".beep", src)) {
			case Ok(t): t;
			case Err(e):
				check(false, modName + " lex err: " + e.message);
				return null;
		};
		var ast = switch (Parser.parse(toks, modName + ".beep")) {
			case Ok(a): a;
			case Err(e):
				check(false, modName + " parse err: " + e.message);
				return null;
		};
		var modInput:ModuleInput = {
			file: modName + ".beep",
			packageName: modName,
			moduleName: modName,
			ast: ast
		};
		var syms = switch (TyperSymbols.build([modInput])) {
			case Ok(s): s;
			case Err(errs):
				check(false, modName + " sym err: " + (errs.length > 0 ? errs[0].message : "err"));
				return null;
		};
		var typed = switch (Typer.typeCheck(syms)) {
			case Ok(t): t;
			case Err(errs):
				check(false, modName + " type err: " + (errs.length > 0 ? Typer.formatError(errs[0]) : "err"));
				return null;
		};
		var lowered = switch (TyperLowerSync.lowerProgram(syms, typed)) {
			case Ok(p): p;
			case Err(errs):
				check(false, modName + " lowerSync err: " + (errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err"));
				return null;
		};
		return switch (BirToBbc.emit(lowered)) {
			case Ok(b): b.bytes;
			case Err(e):
				check(false, modName + " BirToBbc err: " + e.message);
				return null;
		};
	}

	static function makeKey(seedByte:Int):beep.VmSandbox.SipHashKey {
		var k = Bytes.alloc(16);
		var i = 0;
		while (i < 16) {
			k.set(i, (seedByte + i) & 0xFF);
			i = i + 1;
		}
		return switch (SipHash24.keyFromBytes(k)) {
			case Ok(sk): sk;
			case Err(_): VmExecEnumTupleMap.defaultSipKey();
		};
	}

	static function testMultiInstanceIsolation():Void {
		var srcA = "fn main() -> Int { let xs = [10, 20, 30]; return xs[0] + xs[1] + xs[2] }";
		var srcB = "fn main() -> Int { let xs = [1, 2, 3, 4]; return xs[0] + xs[3] + 100 }";
		var bbcA = compileSourceToBbc("plugin_a", srcA);
		var bbcB = compileSourceToBbc("plugin_b", srcB);
		if (bbcA == null || bbcB == null) {
			return;
		}
		writeU16LE(bbcA, 6, readU16LE(bbcA, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);
		writeU16LE(bbcB, 6, readU16LE(bbcB, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);

		var cfgA = VmPlugin.defaultConfig(true, 50000, 8);
		cfgA.sipKey = makeKey(0x11);
		var cfgB = VmPlugin.defaultConfig(true, 20000, 4);
		cfgB.sipKey = makeKey(0x22);

		var instA = switch (VmPlugin.loadFromBbc(bbcA, cfgA, null, 1)) {
			case Ok(i): i;
			case Err(e):
				check(false, "load plugin A failed: " + e.message);
				return;
		};
		var instB = switch (VmPlugin.loadFromBbc(bbcB, cfgB, null, 2)) {
			case Ok(i): i;
			case Err(e):
				check(false, "load plugin B failed: " + e.message);
				return;
		};

		check(instA.untrusted, "plugin A untrusted");
		check(instB.untrusted, "plugin B untrusted");
		check(!instA.executeTypeFns, "plugin A executeTypeFns == false");
		check(!instB.executeTypeFns, "plugin B executeTypeFns == false");
		check(instA.memory != instB.memory, "distinct linear memory");
		check(instA.heap != instB.heap, "distinct L2 slab heap");
		check(instA.arena != instB.arena, "distinct L3 arena table");
		check(instA.meter != instB.meter, "distinct fuel meter");
		check(instA.slices != instB.slices, "distinct slice table");
		check(instA.extTable != instB.extTable, "distinct ext buffer table");
		check(instA.deferStack != instB.deferStack, "distinct defer stack");
		check(instA.hostTable != instB.hostTable, "distinct host table");

		var fuelBBefore = instB.remainingFuel();
		var r1 = switch (instA.invoke(0)) {
			case Ok(r): r;
			case Err(e):
				check(false, "plugin A invoke 1 failed: " + e.detailCode + " " + e.message);
				return;
		};
		checkEqInt(r1.slots.lo[r1.slots.top - 1], 60, "plugin A result 60");
		checkEqInt(r1.liveObjectsAfter, 0, "plugin A zero liveObjects after call 1");
		checkEqInt(instB.remainingFuel(), fuelBBefore, "plugin B fuel untouched by A");

		var r2 = switch (instB.invoke(0)) {
			case Ok(r): r;
			case Err(e):
				check(false, "plugin B invoke failed: " + e.detailCode + " " + e.message);
				return;
		};
		checkEqInt(r2.slots.lo[r2.slots.top - 1], 105, "plugin B result 105");
		checkEqInt(r2.liveObjectsAfter, 0, "plugin B zero liveObjects");

		// Multi-round reuse on Plugin A with zero L2 leak
		var r3 = switch (instA.invoke(0)) {
			case Ok(r): r;
			case Err(e):
				check(false, "plugin A invoke 2 failed: " + e.detailCode + " " + e.message);
				return;
		};
		checkEqInt(r3.slots.lo[r3.slots.top - 1], 60, "plugin A reuse result 60");
		checkEqInt(r3.liveObjectsAfter, 0, "plugin A zero liveObjects after reuse");
		checkEqInt(instA.shutdown(), 0, "plugin A clean shutdown");
		checkEqInt(instB.shutdown(), 0, "plugin B clean shutdown");
	}

	static function testHostCapabilityAllowlist():Void {
		var src = "fn main() -> Int { return 42 }";
		var bbc = compileSourceToBbc("host_cap_mod", src);
		if (bbc == null) {
			return;
		}
		writeU16LE(bbc, 6, readU16LE(bbc, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);

		var allowedCalled = 0;
		var deniedCalled = 0;
		var hostReg = new VmHostTable();
		hostReg.register(10, function(args:Array<VmSavedSlot>, _h, _m) {
			allowedCalled = allowedCalled + 1;
			var v = args.length > 0 ? args[0].lo : 0;
			return Ok({ tag: VmMemory.TAG_I32, lo: v + 7, hi: 0, f64: 0.0 });
		});
		hostReg.register(99, function(_args:Array<VmSavedSlot>, _h, _m) {
			deniedCalled = deniedCalled + 1;
			return Ok({ tag: VmMemory.TAG_I32, lo: 999, hi: 0, f64: 0.0 });
		});

		var cfg = VmPlugin.withAllowHostIds(VmPlugin.defaultConfig(true, 10000, 4), [10]);
		// Execute authorized host call end-to-end via BBC CALL_HOST
		var rawAllowHost = buildSingleFnBbc(
			"allow_host",
			BbcWriter.FLAG_UNTRUSTED_PLUGIN,
			0,
			[
				{ op: BbcWriter.OP_CONST_I32, arg0: 5, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_CONST_I32, arg0: 10, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_CALL, arg0: BbcWriter.CALL_HOST, arg1: 1, arg2: 0 },
				{ op: BbcWriter.OP_RETURN_EXPR, arg0: 0, arg1: 0, arg2: 0 }
			],
			0
		);
		if (rawAllowHost == null) {
			return;
		}
		var instAllow = switch (VmPlugin.loadFromBbc(rawAllowHost, cfg, hostReg, 10)) {
			case Ok(i): i;
			case Err(e):
				check(false, "host cap load failed: " + e.message);
				return;
		};
		check(instAllow.isHostAllowed(10), "host id 10 allowed");
		check(!instAllow.isHostAllowed(99), "host id 99 denied");
		check(!instAllow.isHostAllowed(123), "unregistered host id 123 denied");
		check(instAllow.hostTable.get(10) != null, "allowed handler wired");
		check(instAllow.hostTable.get(99) == null, "denied host handler NOT wired");

		switch (instAllow.invoke(0)) {
			case Ok(r):
				checkEqInt(r.slots.lo[r.slots.top - 1], 12, "allowed CALL_HOST returns 12");
				checkEqInt(r.liveObjectsAfter, 0, "zero L2 after allowed CALL_HOST");
			case Err(e):
				check(false, "allowed CALL_HOST failed: " + e.detailCode + " " + e.message);
		}
		checkEqInt(allowedCalled, 1, "allowed host called once");
		checkEqInt(deniedCalled, 0, "denied host never called");
		instAllow.shutdown();

		// End-to-end bytecode CALL_HOST denial test via raw BBC patching
		var rawCallHost = buildSingleFnBbc(
			"unauth_host",
			BbcWriter.FLAG_UNTRUSTED_PLUGIN,
			0,
			[
				{ op: BbcWriter.OP_CONST_I32, arg0: 99, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_CALL, arg0: BbcWriter.CALL_HOST, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_RETURN_EXPR, arg0: 0, arg1: 0, arg2: 0 }
			],
			0
		);
		if (rawCallHost == null) {
			return;
		}
		var cfg2 = VmPlugin.withAllowHostIds(VmPlugin.defaultConfig(true, 10000, 4), [10]);
		var inst2 = switch (VmPlugin.loadFromBbc(rawCallHost, cfg2, hostReg, 11)) {
			case Ok(i): i;
			case Err(e):
				check(false, "raw unauth_host load failed: " + e.detailCode + " " + e.message);
				return;
		};
		switch (inst2.invoke(0)) {
			case Ok(_):
				check(false, "unauthorized host call must trap");
			case Err(e):
				checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_HOST_UNAUTHORIZED", "unauth host returns PLUGIN_HOST_UNAUTHORIZED");
				checkEqStr(e.detailCode, "VM_EXEC_HOST_UNMAPPED", "detail code is VM_EXEC_HOST_UNMAPPED");
		}
		checkEqInt(deniedCalled, 0, "privileged host function was NOT executed");
		check(inst2.terminated, "offending plugin marked terminated");
		checkEqInt(inst2.liveObjects(), 0, "zero leaked L2 after unauthorized host trap");
		checkEqInt(inst2.arenaLiveSlots(), 0, "zero leaked L3 after unauthorized host trap");
	}

	static function buildSingleFnBbc(
		modName:String,
		headerFlags:Int,
		declCapFlags:Int,
		instrs:Array<{ op:Int, arg0:Int, arg1:Int, arg2:Int }>,
		localCount:Int
	):Null<Bytes> {
		var codeBuf = new haxe.io.BytesBuffer();
		var i = 0;
		while (i < instrs.length) {
			var ins = instrs[i];
			var op = ins.op;
			codeBuf.addByte(op & 0xFF);
			if (op == BbcWriter.OP_CONST_I32) {
				BbcWriter.writeI32LE(codeBuf, ins.arg0);
			} else if (op == BbcWriter.OP_CALL) {
				codeBuf.addByte(ins.arg0 & 0xFF);
				BbcWriter.writeU32LE(codeBuf, ins.arg1);
				BbcWriter.writeU32LE(codeBuf, ins.arg2);
			} else if (op == BbcWriter.OP_PANIC) {
				// 0 operand bytes
			} else if (op == BbcWriter.OP_BINOP) {
				codeBuf.addByte(ins.arg0 & 0xFF);
			} else if (op == BbcWriter.OP_WHILE_LOOP) {
				BbcWriter.writeU32LE(codeBuf, ins.arg0);
			} else if (op == BbcWriter.OP_CONST_BOOL) {
				codeBuf.addByte(ins.arg0 & 0xFF);
			} else if (op == BbcWriter.OP_ARRAY_NEW) {
				codeBuf.addByte(0);
				BbcWriter.writeU32LE(codeBuf, ins.arg0);
			} else if (op == BbcWriter.OP_LOCAL_LET || op == BbcWriter.OP_LOCAL_GET) {
				BbcWriter.writeU32LE(codeBuf, ins.arg0);
			}
			i = i + 1;
		}
		var codeBytes = codeBuf.getBytes();

		// POOL: stringCount=3 (modName, "main", "() -> Int"), sigCount=1 (SIG_FN for fnIdx=0)
		var poolBuf = new haxe.io.BytesBuffer();
		BbcWriter.writeU32LE(poolBuf, 3);
		BbcWriter.writeLengthPrefixedString(poolBuf, modName);
		BbcWriter.writeLengthPrefixedString(poolBuf, "main");
		BbcWriter.writeLengthPrefixedString(poolBuf, "() -> Int");
		BbcWriter.writeU32LE(poolBuf, 1);
		poolBuf.addByte(BbcWriter.SIG_FN);
		BbcWriter.writeU32LE(poolBuf, 1);
		BbcWriter.writeU32LE(poolBuf, 2);
		var poolBytes = poolBuf.getBytes();

		// META: moduleNameIdx=0, declCount=1, declOrder=0, kind=1 (DK_FN), nameIdx=1, capFlags, isPub=1
		var metaBuf = new haxe.io.BytesBuffer();
		BbcWriter.writeU32LE(metaBuf, 0);
		BbcWriter.writeU32LE(metaBuf, 1);
		BbcWriter.writeU32LE(metaBuf, 0);
		metaBuf.addByte(BbcWriter.DK_FN);
		BbcWriter.writeU32LE(metaBuf, 1);
		BbcWriter.writeU16LE(metaBuf, declCapFlags);
		metaBuf.addByte(1);
		var semDigest = Bytes.alloc(BbcWriter.DIGEST_BYTES);
		var cfgDigest = Bytes.alloc(BbcWriter.DIGEST_BYTES);
		BbcWriter.writeMetaTrailer(metaBuf, semDigest, cfgDigest, [], []);
		var metaBytes = metaBuf.getBytes();

		// BODY: constCount=0, fnCount=1, fn entry (fnIdx:u32, localCount:u32, inoutMask:u32, codeBytes)
		var bodyBuf = new haxe.io.BytesBuffer();
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeU32LE(bodyBuf, 1);
		BbcWriter.writeU32LE(bodyBuf, 0); // fnIdx
		BbcWriter.writeU32LE(bodyBuf, localCount); // localCount
		BbcWriter.writeU32LE(bodyBuf, 0); // inoutMask
		BbcWriter.writeLengthPrefixedBytes(bodyBuf, codeBytes);
		var bodyBytes = bodyBuf.getBytes();

		return assembleBbc(headerFlags, metaBytes, poolBytes, bodyBytes);
	}

	static function assembleBbc(headerFlags:Int, metaBytes:Bytes, poolBytes:Bytes, bodyBytes:Bytes):Bytes {
		var dirEnd = 12 + 3 * 16;
		var metaOff = BbcWriter.align4(dirEnd);
		var poolOff = BbcWriter.align4(metaOff + metaBytes.length);
		var bodyOff = BbcWriter.align4(poolOff + poolBytes.length);
		var totalLen = BbcWriter.align4(bodyOff + bodyBytes.length);

		var out = Bytes.alloc(totalLen);
		// magic "BBBC"
		out.set(0, 0x42);
		out.set(1, 0x42);
		out.set(2, 0x42);
		out.set(3, 0x43);
		writeU16LE(out, 4, BbcWriter.FORMAT_VERSION);
		writeU16LE(out, 6, headerFlags);
		writeU16LE(out, 8, 3);
		writeU16LE(out, 10, 0);

		writeDirEntry(out, 12, BbcWriter.SEC_META, 0, metaOff, metaBytes.length);
		writeDirEntry(out, 28, BbcWriter.SEC_POOL, 0, poolOff, poolBytes.length);
		writeDirEntry(out, 44, BbcWriter.SEC_BODY, 0, bodyOff, bodyBytes.length);

		out.blit(metaOff, metaBytes, 0, metaBytes.length);
		out.blit(poolOff, poolBytes, 0, poolBytes.length);
		out.blit(bodyOff, bodyBytes, 0, bodyBytes.length);
		return out;
	}

	static function writeDirEntry(out:Bytes, off:Int, secId:Int, flags:Int, secOff:Int, secLen:Int):Void {
		writeU16LE(out, off, secId);
		writeU16LE(out, off + 2, flags);
		out.set(off + 4, secOff & 0xFF);
		out.set(off + 5, (secOff >>> 8) & 0xFF);
		out.set(off + 6, (secOff >>> 16) & 0xFF);
		out.set(off + 7, (secOff >>> 24) & 0xFF);
		out.set(off + 8, secLen & 0xFF);
		out.set(off + 9, (secLen >>> 8) & 0xFF);
		out.set(off + 10, (secLen >>> 16) & 0xFF);
		out.set(off + 11, (secLen >>> 24) & 0xFF);
		out.set(off + 12, 0);
		out.set(off + 13, 0);
		out.set(off + 14, 0);
		out.set(off + 15, 0);
	}

	static function testFaultIsolationPanicFuelDivZero():Void {
		// Sibling healthy plugin B
		var bbcB = compileSourceToBbc("healthy_sibling", "fn main() -> Int { return 77 }");
		if (bbcB == null) {
			return;
		}
		writeU16LE(bbcB, 6, readU16LE(bbcB, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);
		var sibling = switch (VmPlugin.loadFromBbc(bbcB, VmPlugin.defaultConfig(true, 10000, 4), null, 20)) {
			case Ok(s): s;
			case Err(e):
				check(false, "sibling load failed: " + e.message);
				return;
		};

		// 1. Panic plugin with L2 array allocation
		var panicBbc = buildSingleFnBbc(
			"panic_mod",
			BbcWriter.FLAG_UNTRUSTED_PLUGIN,
			0,
			[
				{ op: BbcWriter.OP_CONST_I32, arg0: 1, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_CONST_I32, arg0: 2, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_ARRAY_NEW, arg0: 2, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_LOCAL_LET, arg0: 0, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_PANIC, arg0: 0, arg1: 0, arg2: 0 }
			],
			1
		);
		if (panicBbc == null) {
			return;
		}
		var panicInst = switch (VmPlugin.loadFromBbc(panicBbc, VmPlugin.defaultConfig(true, 10000, 4), null, 21)) {
			case Ok(i): i;
			case Err(e):
				check(false, "panicInst load failed: " + e.detailCode + " " + e.message);
				return;
		};
		switch (panicInst.arena.allocSlot(panicInst.arenaId, VmMemory.TAG_I32, 99, 0)) {
			case Ok(_):
			case Err(ae): check(false, "panicInst arena alloc failed: " + ae.message);
		}
		checkEqInt(panicInst.arenaLiveSlots(), 1, "panicInst has 1 live arena slot before panic");

		switch (panicInst.invoke(0)) {
			case Ok(_): check(false, "panic plugin must trap");
			case Err(e):
				checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_EXEC_TRAP", "panic returns PLUGIN_EXEC_TRAP");
				checkEqStr(e.detailCode, "VM_EXEC_PANIC", "panic detailCode is VM_EXEC_PANIC");
		}
		check(panicInst.terminated, "panicInst terminated");
		checkEqInt(panicInst.liveObjects(), 0, "panicInst zero L2 liveObjects after unwind");
		checkEqInt(panicInst.arenaLiveSlots(), 0, "panicInst zero L3 arena slots after unwind");
		switch (panicInst.invoke(0)) {
			case Ok(_): check(false, "re-invoking terminated plugin must fail");
			case Err(e): checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_INSTANCE_TERMINATED", "terminated error code");
		}

		// Sibling B remains completely healthy
		switch (sibling.invoke(0)) {
			case Ok(r): checkEqInt(r.slots.lo[r.slots.top - 1], 77, "sibling healthy after A panic");
			case Err(e): check(false, "sibling broken after A panic: " + e.message);
		}

		// 2. Fuel exhaustion plugin (real compiled infinite while loop)
		var fuelBbc = compileSourceToBbc("fuel_mod", "fn main() -> Int { var i = 0; while (true) { i = i + 1 } return i }");
		if (fuelBbc == null) {
			return;
		}
		writeU16LE(fuelBbc, 6, readU16LE(fuelBbc, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);
		var fuelInst = switch (VmPlugin.loadFromBbc(fuelBbc, VmPlugin.defaultConfig(true, 40, 4), null, 22)) {
			case Ok(i): i;
			case Err(e):
				check(false, "fuelInst load failed: " + e.detailCode + " " + e.message);
				return;
		};
		switch (fuelInst.invoke(0)) {
			case Ok(_): check(false, "fuel-loop plugin must trap");
			case Err(e):
				checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_EXEC_TRAP", "fuel trap error code");
				checkEqStr(e.detailCode, "VM_EXEC_FUEL_EXHAUSTED", "fuel detailCode VM_EXEC_FUEL_EXHAUSTED");
		}
		checkEqInt(fuelInst.liveObjects(), 0, "fuelInst zero L2 liveObjects");
		checkEqInt(fuelInst.arenaLiveSlots(), 0, "fuelInst zero L3 slots");

		// 3. Div by zero plugin
		var divBbc = buildSingleFnBbc(
			"div_mod",
			BbcWriter.FLAG_UNTRUSTED_PLUGIN,
			0,
			[
				{ op: BbcWriter.OP_CONST_I32, arg0: 10, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_CONST_I32, arg0: 0, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_BINOP, arg0: BbcWriter.BINOP_DIV, arg1: 0, arg2: 0 },
				{ op: BbcWriter.OP_RETURN_EXPR, arg0: 0, arg1: 0, arg2: 0 }
			],
			0
		);
		if (divBbc == null) {
			return;
		}
		var divInst = switch (VmPlugin.loadFromBbc(divBbc, VmPlugin.defaultConfig(true, 1000, 4), null, 23)) {
			case Ok(i): i;
			case Err(e):
				check(false, "divInst load failed: " + e.detailCode + " " + e.message);
				return;
		};
		switch (divInst.invoke(0)) {
			case Ok(_): check(false, "div-by-zero plugin must trap");
			case Err(e):
				checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_EXEC_TRAP", "div trap error code");
				checkEqStr(e.detailCode, "VM_EXEC_DIV_BY_ZERO", "div detailCode VM_EXEC_DIV_BY_ZERO");
		}

		// Sibling B still healthy after all traps
		switch (sibling.invoke(0)) {
			case Ok(r): checkEqInt(r.slots.lo[r.slots.top - 1], 77, "sibling healthy after fuel+div traps");
			case Err(e): check(false, "sibling broken after traps: " + e.message);
		}
		sibling.shutdown();
	}

	static function testCrossInstanceHandleIsolation():Void {
		var bbc = compileSourceToBbc("handle_iso", "fn main() -> Int { return 1 }");
		if (bbc == null) {
			return;
		}
		var instA = switch (VmPlugin.loadFromBbc(bbc, VmPlugin.defaultConfig(true, 10000, 4), null, 30)) {
			case Ok(i): i;
			case Err(e):
				check(false, "handle iso A load failed: " + e.message);
				return;
		};
		var instB = switch (VmPlugin.loadFromBbc(bbc, VmPlugin.defaultConfig(true, 10000, 4), null, 31)) {
			case Ok(i): i;
			case Err(e):
				check(false, "handle iso B load failed: " + e.message);
				return;
		};

		var handleA = switch (instA.arena.allocSlot(instA.arenaId, VmMemory.TAG_I32, 12345, 0)) {
			case Ok(h): h;
			case Err(e):
				check(false, "alloc A arena slot failed: " + e.message);
				return;
		};
		// B has no allocated slot at handleA -> must fail
		switch (instB.arena.getSlot(handleA)) {
			case Ok(_): check(false, "plugin B must not dereference plugin A arena handle");
			case Err(_): check(true, "plugin B rejected plugin A arena handle");
		}

		// External buffer handle from A must fail in B
		var extBytes = Bytes.ofString("secret-A");
		var extHandleA = switch (instA.extTable.register(extBytes, true)) {
			case Ok(h): h;
			case Err(e):
				check(false, "ext register A failed: " + e.message);
				return;
		};
		switch (instB.extTable.readByte(extHandleA, 0)) {
			case Ok(_): check(false, "plugin B must not read plugin A external buffer handle");
			case Err(_): check(true, "plugin B rejected plugin A external buffer handle");
		}

		// L2 object allocated in A does not appear in B and cannot be accessed via B
		switch (instA.heap.alloc(VmSlabHeap.OBJ_STRING, 16, 0, 0)) {
			case Ok(refA):
				checkEqInt(instA.liveObjects(), 1, "instA has 1 L2 object");
				checkEqInt(instB.liveObjects(), 0, "instB has 0 L2 objects");
				switch (instB.heap.getRefCount(refA)) {
					case Ok(_): check(false, "instB must not read refCount of instA heapRef");
					case Err(_): check(true, "instB rejected instA heapRef getRefCount");
				}
				switch (instB.heap.decRef(refA)) {
					case Ok(_): check(false, "instB must not decRef instA heapRef");
					case Err(_): check(true, "instB rejected instA heapRef decRef");
				}
				checkEqInt(instA.liveObjects(), 1, "instA L2 object still live after instB rejection");
				var _ = instA.heap.decRef(refA);
			case Err(e):
				check(false, "instA heap alloc failed: " + e.message);
		}
		checkEqInt(instA.liveObjects(), 0, "instA cleaned L2 object");

		// Slice handle registered in A does not exist in B
		var sliceIdA = instA.slices.add({
			kind: VmLower.SLICE_KIND_HEAP_BYTES,
			backingId: 1,
			backingGen: 0,
			start: 0,
			len: 8,
			readOnly: true
		});
		check(instA.slices.get(sliceIdA) != null, "instA slice handle present");
		check(instB.slices.get(sliceIdA) == null, "instB cannot see instA slice handle");
		instA.shutdown();
		instB.shutdown();
	}

	static function testTypeFnsStripAndCapPureHostReject():Void {
		var src = "fn main() -> Int { return 5 }";
		var baseBbc = compileSourceToBbc("sec_gates", src);
		if (baseBbc == null) {
			return;
		}

		// 1. CAP_PURE_HOST rejected when header flag 0x0002 is set (even if cfg.untrusted == false)
		var flagPureHost = copyBytes(baseBbc);
		writeU16LE(flagPureHost, 6, readU16LE(flagPureHost, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);
		var metaOff = findSectionOffset(flagPureHost, BbcWriter.SEC_META);
		check(metaOff >= 0, "META section found");
		if (metaOff >= 0) {
			writeU16LE(flagPureHost, metaOff + 17, BbcWriter.CAP_PURE_HOST);
			switch (VmPlugin.loadFromBbc(flagPureHost, VmPlugin.defaultConfig(false, 10000, 4), null, 40)) {
				case Ok(_): check(false, "header flag 0x0002 + CAP_PURE_HOST must be rejected");
				case Err(e):
					checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_UNTRUSTED_PURE_HOST", "header flag rejects CAP_PURE_HOST");
			}

			// 2. CAP_PURE_HOST rejected when cfg.untrusted == true (even if header flag == 0)
			var optPureHost = copyBytes(baseBbc);
			writeU16LE(optPureHost, metaOff + 17, BbcWriter.CAP_PURE_HOST);
			switch (VmPlugin.loadFromBbc(optPureHost, VmPlugin.defaultConfig(true, 10000, 4), null, 41)) {
				case Ok(_): check(false, "cfg.untrusted + CAP_PURE_HOST must be rejected");
				case Err(e):
					checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_UNTRUSTED_PURE_HOST", "cfg.untrusted rejects CAP_PURE_HOST");
			}
		}

		// 3. Build a BBC with a META.typeFns entry; verify untrusted strips it and executeTypeFns == false
		var poolBuf = new haxe.io.BytesBuffer();
		BbcWriter.writeU32LE(poolBuf, 4);
		BbcWriter.writeLengthPrefixedString(poolBuf, "tf_mod");
		BbcWriter.writeLengthPrefixedString(poolBuf, "main");
		BbcWriter.writeLengthPrefixedString(poolBuf, "comptimeHelper");
		BbcWriter.writeLengthPrefixedString(poolBuf, "() -> Int");
		BbcWriter.writeU32LE(poolBuf, 1);
		poolBuf.addByte(BbcWriter.SIG_FN);
		BbcWriter.writeU32LE(poolBuf, 1);
		BbcWriter.writeU32LE(poolBuf, 3);
		var poolBytes = poolBuf.getBytes();

		var metaBuf = new haxe.io.BytesBuffer();
		BbcWriter.writeU32LE(metaBuf, 0);
		BbcWriter.writeU32LE(metaBuf, 1);
		BbcWriter.writeU32LE(metaBuf, 0);
		metaBuf.addByte(BbcWriter.DK_FN);
		BbcWriter.writeU32LE(metaBuf, 1);
		BbcWriter.writeU16LE(metaBuf, 0);
		metaBuf.addByte(1);
		var dummyDigest = Bytes.alloc(BbcWriter.DIGEST_BYTES);
		BbcWriter.writeMetaTrailer(
			metaBuf,
			dummyDigest,
			dummyDigest,
			[{ namePoolIdx: 2, irDigest: dummyDigest, isExported: 1, paramCount: 1 }],
			[]
		);
		var metaBytes = metaBuf.getBytes();

		var codeBuf = new haxe.io.BytesBuffer();
		codeBuf.addByte(BbcWriter.OP_CONST_I32);
		BbcWriter.writeI32LE(codeBuf, 9);
		codeBuf.addByte(BbcWriter.OP_RETURN_EXPR);
		var codeBytes = codeBuf.getBytes();

		var bodyBuf = new haxe.io.BytesBuffer();
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeU32LE(bodyBuf, 1);
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeU32LE(bodyBuf, 0);
		BbcWriter.writeLengthPrefixedBytes(bodyBuf, codeBytes);
		var bodyBytes = bodyBuf.getBytes();

		var tfUntrustedBbc = assembleBbc(BbcWriter.FLAG_UNTRUSTED_PLUGIN, metaBytes, poolBytes, bodyBytes);
		switch (VmPlugin.loadFromBbc(tfUntrustedBbc, VmPlugin.defaultConfig(false, 10000, 4), null, 42)) {
			case Ok(inst):
				check(inst.untrusted, "tfUntrusted marked untrusted via header flag");
				check(!inst.executeTypeFns, "tfUntrusted executeTypeFns == false");
				check(!inst.bbcModule.executeTypeFns, "decoded executeTypeFns == false");
				checkEqInt(inst.bbcModule.typeFns.length, 0, "META.typeFns stripped on untrusted");
				checkEqInt(inst.strippedTypeFnCount, 1, "tfUntrusted strippedTypeFnCount == 1");
				switch (inst.invoke(0)) {
					case Ok(r): checkEqInt(r.slots.lo[r.slots.top - 1], 9, "tfUntrusted runs main() == 9");
					case Err(e): check(false, "tfUntrusted invoke failed: " + e.message);
				}
				inst.shutdown();
			case Err(e):
				check(false, "tfUntrusted load failed: " + e.detailCode + " " + e.message);
		}

		// Even when trusted, runtime executeTypeFns MUST be false
		var tfTrustedBbc = assembleBbc(0, metaBytes, poolBytes, bodyBytes);
		switch (VmPlugin.loadFromBbc(tfTrustedBbc, VmPlugin.defaultConfig(false, 10000, 4), null, 43)) {
			case Ok(inst):
				check(!inst.executeTypeFns, "trusted executeTypeFns == false");
				check(!inst.bbcModule.executeTypeFns, "trusted decoded executeTypeFns == false");
				inst.shutdown();
			case Err(e):
				check(false, "tfTrusted load failed: " + e.detailCode + " " + e.message);
		}
	}

	static function testCorruptBbcAndInvalidEntry():Void {
		// Truncated / garbage bytes
		var garbage = Bytes.ofString("not-a-bbc");
		switch (VmPlugin.loadFromBbc(garbage, VmPlugin.defaultConfig(true, 1000, 4), null, 50)) {
			case Ok(_): check(false, "garbage bytes must be rejected");
			case Err(e): checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_BAD_BBC", "garbage returns PLUGIN_BAD_BBC");
		}

		var bbc = compileSourceToBbc("bad_entry", "fn main() -> Int { return 3 }");
		if (bbc == null) {
			return;
		}
		// Invalid config (negative fuel)
		var badCfg = VmPlugin.defaultConfig(true, -1, 4);
		switch (VmPlugin.loadFromBbc(bbc, badCfg, null, 51)) {
			case Ok(_): check(false, "negative fuel config must be rejected");
			case Err(e): checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_CONFIG_INVALID", "negative fuel returns PLUGIN_CONFIG_INVALID");
		}

		// Invalid entry function index
		var inst = switch (VmPlugin.loadFromBbc(bbc, VmPlugin.defaultConfig(true, 1000, 4), null, 52)) {
			case Ok(i): i;
			case Err(e):
				check(false, "bad_entry load failed: " + e.message);
				return;
		};
		switch (inst.invoke(999)) {
			case Ok(_): check(false, "invalid fnIdx must be rejected");
			case Err(e): checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_FN_NOT_FOUND", "invalid fnIdx returns PLUGIN_FN_NOT_FOUND");
		}
		inst.shutdown();
	}

	static function testFuelExhaustedOperandStackSweep():Void {
		// Entry function allocates an L2 array and leaves its HeapRef directly on the
		// operand stack (no local_let), then executes enough const_i32 instructions to
		// exhaust fuel so VmPlugin.invoke must sweep the operand stack on trap.
		var instrs:Array<{ op:Int, arg0:Int, arg1:Int, arg2:Int }> = [
			{ op: BbcWriter.OP_CONST_I32, arg0: 11, arg1: 0, arg2: 0 },
			{ op: BbcWriter.OP_CONST_I32, arg0: 22, arg1: 0, arg2: 0 },
			{ op: BbcWriter.OP_ARRAY_NEW, arg0: 2, arg1: 0, arg2: 0 }
		];
		var ci = 0;
		while (ci < 20) {
			instrs.push({ op: BbcWriter.OP_CONST_I32, arg0: ci, arg1: 0, arg2: 0 });
			ci = ci + 1;
		}
		instrs.push({ op: BbcWriter.OP_RETURN_EXPR, arg0: 0, arg1: 0, arg2: 0 });

		var bbc = buildSingleFnBbc("fuel_stack_sweep", BbcWriter.FLAG_UNTRUSTED_PLUGIN, 0, instrs, 0);
		if (bbc == null) {
			return;
		}
		var cfg = VmPlugin.defaultConfig(true, 8, 4);
		var inst = switch (VmPlugin.loadFromBbc(bbc, cfg, null, 60)) {
			case Ok(i): i;
			case Err(e):
				check(false, "fuel_stack_sweep load failed: " + e.detailCode + " " + e.message);
				return;
		};
		switch (inst.invoke(0)) {
			case Ok(_):
				check(false, "fuel_stack_sweep must trap with fuel exhaustion");
			case Err(e):
				checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_EXEC_TRAP", "fuel_stack_sweep error code");
				checkEqStr(e.detailCode, "VM_EXEC_FUEL_EXHAUSTED", "fuel_stack_sweep detailCode VM_EXEC_FUEL_EXHAUSTED");
		}
		check(inst.terminated, "fuel_stack_sweep terminated == true");
		checkEqInt(inst.liveObjects(), 0, "fuel_stack_sweep liveObjects == 0 after operand stack sweep");
		checkEqInt(inst.arenaLiveSlots(), 0, "fuel_stack_sweep arenaLiveSlots == 0");
	}

	static function testArgCountMismatchUsesParamCount():Void {
		// localCount > paramCount (x is param 0, y is local 1)
		var bbc = compileSourceToBbc("arg_param_check", "fn main(x:Int) -> Int { let y = x + 10; return y }");
		if (bbc == null) {
			return;
		}
		writeU16LE(bbc, 6, readU16LE(bbc, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);
		var inst = switch (VmPlugin.loadFromBbc(bbc, VmPlugin.defaultConfig(true, 10000, 4), null, 61)) {
			case Ok(i): i;
			case Err(e):
				check(false, "arg_param_check load failed: " + e.message);
				return;
		};
		var target = VmExecCallFrame.findFunction(inst.flatModule, 0);
		check(target != null && target.paramCount == 1 && target.localCount > target.paramCount, "arg_param_check localCount > paramCount");

		// Too few args (0 != 1)
		switch (inst.invoke(0)) {
			case Ok(_): check(false, "0 args must fail PLUGIN_ARG_MISMATCH");
			case Err(e): checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_ARG_MISMATCH", "0 args returns PLUGIN_ARG_MISMATCH");
		}
		// Too many args (2 != 1, even though localCount >= 2)
		var arg1:VmSavedSlot = { tag: VmMemory.TAG_I32, lo: 5, hi: 0, f64: 0.0 };
		var arg2:VmSavedSlot = { tag: VmMemory.TAG_I32, lo: 6, hi: 0, f64: 0.0 };
		switch (inst.invoke(0, [arg1, arg2])) {
			case Ok(_): check(false, "2 args must fail PLUGIN_ARG_MISMATCH");
			case Err(e): checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_ARG_MISMATCH", "2 args returns PLUGIN_ARG_MISMATCH");
		}
		// Exact paramCount (1 == 1) succeeds
		switch (inst.invoke(0, [arg1])) {
			case Ok(r):
				checkEqInt(r.slots.lo[r.slots.top - 1], 15, "1 arg returns 15");
				checkEqInt(r.liveObjectsAfter, 0, "arg_param_check zero liveObjects");
			case Err(e):
				check(false, "exact paramCount invoke failed: " + e.detailCode + " " + e.message);
		}
		inst.shutdown();
	}

	static function testDefaultSipKeyPerInstance():Void {
		var bbc = compileSourceToBbc("sip_key_mod", "fn main() -> Int { return 1 }");
		if (bbc == null) {
			return;
		}
		var cfg1 = VmPlugin.defaultConfig(true, 10000, 4);
		var cfg2 = VmPlugin.defaultConfig(true, 10000, 4);
		var inst1 = switch (VmPlugin.loadFromBbc(bbc, cfg1, null, 70)) {
			case Ok(i): i;
			case Err(e):
				check(false, "sip_key_mod inst1 load failed: " + e.message);
				return;
		};
		var inst2 = switch (VmPlugin.loadFromBbc(bbc, cfg2, null, 71)) {
			case Ok(i): i;
			case Err(e):
				check(false, "sip_key_mod inst2 load failed: " + e.message);
				return;
		};
		var differs = inst1.sipKey.k0Lo != inst2.sipKey.k0Lo
			|| inst1.sipKey.k0Hi != inst2.sipKey.k0Hi
			|| inst1.sipKey.k1Lo != inst2.sipKey.k1Lo
			|| inst1.sipKey.k1Hi != inst2.sipKey.k1Hi;
		check(differs, "defaultConfig generates distinct sipKey per instance");
		inst1.shutdown();
		inst2.shutdown();

		// Explicit cfg.sipKey override remains deterministic
		var fixedKey = makeKey(0x55);
		var detCfg = VmPlugin.defaultConfig(true, 10000, 4);
		detCfg.sipKey = fixedKey;
		var instDet = switch (VmPlugin.loadFromBbc(bbc, detCfg, null, 72)) {
			case Ok(i): i;
			case Err(e):
				check(false, "sip_key_mod det load failed: " + e.message);
				return;
		};
		checkEqInt(instDet.sipKey.k0Lo, fixedKey.k0Lo, "explicit sipKey k0Lo preserved");
		checkEqInt(instDet.sipKey.k0Hi, fixedKey.k0Hi, "explicit sipKey k0Hi preserved");
		checkEqInt(instDet.sipKey.k1Lo, fixedKey.k1Lo, "explicit sipKey k1Lo preserved");
		checkEqInt(instDet.sipKey.k1Hi, fixedKey.k1Hi, "explicit sipKey k1Hi preserved");
		instDet.shutdown();
	}

	static function testOomIsolation():Void {
		var oomSrc = "fn grow(n: Int) -> Int { let a = [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32]; if (n <= 0) { return a[0] } return grow(n - 1) + a[0] } fn main() -> Int { return grow(500) }";
		var sibSrc = "fn main() -> Int { return 77 }";
		var bbcA = compileSourceToBbc("oom_plugin_a", oomSrc);
		var bbcB = compileSourceToBbc("oom_sibling_b", sibSrc);
		if (bbcA == null || bbcB == null) {
			return;
		}
		writeU16LE(bbcA, 6, readU16LE(bbcA, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);
		writeU16LE(bbcB, 6, readU16LE(bbcB, 6) | BbcWriter.FLAG_UNTRUSTED_PLUGIN);

		var cfgA = VmPlugin.defaultConfig(true, 1000000, 1);
		cfgA.memConfig.pageSize = VmMemory.MIN_PAGE_SIZE;
		cfgA.memConfig.initialPages = 1;
		cfgA.memConfig.minRetainedPages = 1;
		cfgA.memConfig.maxIslandPages = 1;
		var cfgB = VmPlugin.defaultConfig(true, 10000, 4);

		var instA = switch (VmPlugin.loadFromBbc(bbcA, cfgA, null, 80)) {
			case Ok(i): i;
			case Err(e):
				check(false, "oom_plugin_a load failed: " + e.detailCode + " " + e.message);
				return;
		};
		var instB = switch (VmPlugin.loadFromBbc(bbcB, cfgB, null, 81)) {
			case Ok(i): i;
			case Err(e):
				check(false, "oom_sibling_b load failed: " + e.detailCode + " " + e.message);
				return;
		};

		var growArg:VmSavedSlot = { tag: VmMemory.TAG_I32, lo: 500, hi: 0, f64: 0.0 };
		switch (instA.invoke(0, [growArg])) {
			case Ok(_):
				check(false, "oom_plugin_a must trap with OOM");
			case Err(e):
				checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_EXEC_TRAP", "oom_plugin_a returns PLUGIN_EXEC_TRAP");
				checkEqStr(e.detailCode, "VM_EXEC_HEAP_ERROR", "oom_plugin_a detailCode VM_EXEC_HEAP_ERROR");
				check(e.message.indexOf("effectiveMaxBytes quota") >= 0 || e.message.indexOf("page allocation exceeds vmMemoryLimit") >= 0, "oom_plugin_a hits maxPages OOM");
		}
		check(instA.terminated, "oom_plugin_a terminated == true");
		checkEqInt(instA.liveObjects(), 0, "oom_plugin_a zero liveObjects after OOM unwind");
		checkEqInt(instA.arenaLiveSlots(), 0, "oom_plugin_a zero arenaLiveSlots after OOM unwind");

		switch (instB.invoke(0)) {
			case Ok(r):
				checkEqInt(r.slots.lo[r.slots.top - 1], 77, "oom_sibling_b unaffected and returns 77");
				checkEqInt(r.liveObjectsAfter, 0, "oom_sibling_b zero liveObjects");
			case Err(e):
				check(false, "oom_sibling_b broken after A OOM: " + e.detailCode + " " + e.message);
		}
		instB.shutdown();
	}

	static function wU16LEBuf(b:BytesBuffer, v:Int):Void {
		b.addByte(v & 0xFF);
		b.addByte((v >>> 8) & 0xFF);
	}

	static function wU32LEBuf(b:BytesBuffer, v:Int):Void {
		b.addByte(v & 0xFF);
		b.addByte((v >>> 8) & 0xFF);
		b.addByte((v >>> 16) & 0xFF);
		b.addByte((v >>> 24) & 0xFF);
	}

	static function wStrBuf(b:BytesBuffer, s:String):Void {
		var raw = Bytes.ofString(s);
		wU32LEBuf(b, raw.length);
		b.add(raw);
	}

	static function buildMinimalBbcForTest(fnCode:Bytes):Bytes {
		var pool = new BytesBuffer();
		var strs:Array<String> = ["test_mod", "main", "() -> Int"];
		wU32LEBuf(pool, strs.length);
		for (s in strs) wStrBuf(pool, s);
		wU32LEBuf(pool, 1);
		pool.addByte(BbcWriter.SIG_FN);
		wU32LEBuf(pool, 1);
		wU32LEBuf(pool, 2);
		var poolBytes = pool.getBytes();

		var meta = new BytesBuffer();
		wU32LEBuf(meta, 0);
		wU32LEBuf(meta, 0);
		var z16 = Bytes.alloc(16);
		meta.add(z16);
		meta.add(z16);
		wU32LEBuf(meta, 0);
		wU32LEBuf(meta, 0);
		var metaBytes = meta.getBytes();

		var body = new BytesBuffer();
		wU32LEBuf(body, 0);
		wU32LEBuf(body, 1);
		wU32LEBuf(body, 0);
		wU32LEBuf(body, 0);
		wU32LEBuf(body, 0);
		wU32LEBuf(body, fnCode.length);
		body.add(fnCode);
		var bodyBytes = body.getBytes();

		var secs = [
			{id: BbcWriter.SEC_META, payload: metaBytes},
			{id: BbcWriter.SEC_POOL, payload: poolBytes},
			{id: BbcWriter.SEC_BODY, payload: bodyBytes}
		];
		var dirEnd = 12 + secs.length * 16;
		var cur = dirEnd;
		var offs:Array<Int> = [];
		for (sec in secs) {
			offs.push(cur);
			var next = cur + sec.payload.length;
			while ((next & 3) != 0) next = next + 1;
			cur = next;
		}
		var out = new BytesBuffer();
		out.addByte(BbcWriter.MAGIC_0);
		out.addByte(BbcWriter.MAGIC_1);
		out.addByte(BbcWriter.MAGIC_2);
		out.addByte(BbcWriter.MAGIC_3);
		wU16LEBuf(out, BbcWriter.FORMAT_VERSION);
		wU16LEBuf(out, 0);
		wU16LEBuf(out, secs.length);
		wU16LEBuf(out, 0);
		for (si in 0...secs.length) {
			wU16LEBuf(out, secs[si].id);
			wU16LEBuf(out, 0);
			wU32LEBuf(out, offs[si]);
			wU32LEBuf(out, secs[si].payload.length);
			wU32LEBuf(out, 0);
		}
		var written = dirEnd;
		for (si in 0...secs.length) {
			out.add(secs[si].payload);
			written = written + secs[si].payload.length;
			var target = (si + 1 < secs.length) ? offs[si + 1] : cur;
			while (written < target) {
				out.addByte(0);
				written = written + 1;
			}
		}
		return out.getBytes();
	}

	static function testMaxCompiledBytesLimits():Void {
		// (a) maxCompiledBytes < 65536 returns PLUGIN_CONFIG_INVALID (before lowerModule)
		var unitCode = Bytes.alloc(1);
		unitCode.set(0, BbcWriter.OP_CONST_UNIT);
		var smallBbc = buildMinimalBbcForTest(unitCode);
		var badCfg = VmPlugin.defaultConfig(true, 1000, 4);
		badCfg.memConfig.maxCompiledBytes = 1024;
		switch (VmPlugin.loadFromBbc(smallBbc, badCfg, null, 90)) {
			case Ok(_):
				check(false, "maxCompiledBytes < 65536 must fail");
			case Err(e):
				checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_CONFIG_INVALID", "maxCompiledBytes < 65536 returns PLUGIN_CONFIG_INVALID");
		}

		// (b) valid small cap 65536 loading > 64 KiB module returns PLUGIN_LOWER_FAILED
		// Each OP_CONST_UNIT lowers to 1 flat instruction (BYTES_PER_INSN >= 16), so 5000 ops > 64 KiB
		var bigCode = new BytesBuffer();
		var i = 0;
		while (i < 5000) {
			bigCode.addByte(BbcWriter.OP_CONST_UNIT);
			i = i + 1;
		}
		var bigBbc = buildMinimalBbcForTest(bigCode.getBytes());
		var smallCapCfg = VmPlugin.defaultConfig(true, 1000, 4);
		smallCapCfg.memConfig.maxCompiledBytes = 65536;
		switch (VmPlugin.loadFromBbc(bigBbc, smallCapCfg, null, 91)) {
			case Ok(_):
				check(false, ">64 KiB module under 65536 cap must fail");
			case Err(e):
				checkEqStr(VmPlugin.errorCodeName(e.code), "PLUGIN_LOWER_FAILED", ">64 KiB module under 65536 cap returns PLUGIN_LOWER_FAILED");
				check(e.message.indexOf("maxCompiledBytes") >= 0, ">64 KiB module under 65536 cap error mentions maxCompiledBytes: " + e.message);
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testMultiInstanceIsolation();
		testHostCapabilityAllowlist();
		testFaultIsolationPanicFuelDivZero();
		testCrossInstanceHandleIsolation();
		testTypeFnsStripAndCapPureHostReject();
		testCorruptBbcAndInvalidEntry();
		testFuelExhaustedOperandStackSweep();
		testArgCountMismatchUsesParamCount();
		testDefaultSipKeyPerInstance();
		testOomIsolation();
		testMaxCompiledBytesLimits();

		Console.log("VmPluginSandboxTest: passed=" + passed + " failed=" + failed);
	}

	@:test("VmPluginSandboxTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "VmPluginSandboxTest failures");
		Test.ok(passed > 0, "VmPluginSandboxTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

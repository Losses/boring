package beep;

import haxe.io.Bytes;
import std.Console;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.BbcWriter;
import beep.Lexer;
import beep.Parser;
import beep.Vm;

/**
 * End-to-end positive and negative assertion suite for Beep bytecode VM (pure Boring).
 * Source -> Lexer -> Parser -> BbcWriter -> .bbc Bytes -> BbcReader.decode -> Vm.runFunction -> Result.
 */
class VmAssertTest {
	static var failures:Int = 0;
	static var passed:Int = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (!cond) {
			failures = failures + 1;
			Console.log("ASSERT FAIL: " + label);
		} else {
			passed = passed + 1;
		}
	}

	static function compile(name:String, src:String):Null<Bytes> {
		var lexRes = Lexer.tokenize(name, src);
		var toks:Null<Array<beep.Lexer.Token>> = null;
		var _l:Int = switch (lexRes) {
			case Ok(t):
				toks = t;
				0;
			case Err(le):
				failures = failures + 1;
				Console.log("FAIL [LEX " + name + "]: " + le.message);
				0;
		};
		if (toks == null) return null;
		var parseRes = Parser.parse(toks, name);
		var mod:Null<ModuleDecl> = null;
		var _p:Int = switch (parseRes) {
			case Ok(m):
				mod = m;
				0;
			case Err(pe):
				failures = failures + 1;
				Console.log("FAIL [PARSE " + name + "]: " + pe.message);
				0;
		};
		if (mod == null) return null;
		var emitted = BbcWriter.emitDefault(mod, false);
		return emitted.bytes;
	}

	static function expectI32(
		bbc:Null<Bytes>,
		fnName:String,
		args:Array<VmValue>,
		expected:Int,
		label:String
	):Void {
		if (bbc == null) {
			failures = failures + 1;
			Console.log("FAIL [NULL BBC] " + label);
			return;
		}
		var res = Vm.runFunction(bbc, fnName, args, null);
		var _r:Int = switch (res) {
			case Ok(val):
				var got:Null<Int> = switch (val) {
					case VI32(n): n;
					case VUnit | VBool(_) | VI64(_, _) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
				};
				assertTrue(got != null && got == expected, label + " (expected VI32(" + expected + "), got " + Vm.valueToString(val) + ")");
				if (got != null && got == expected) {
					Console.log("POS OK " + label + " == " + expected);
				}
				0;
			case Err(err):
				failures = failures + 1;
				Console.log("FAIL [ERR " + Vm.errorCodeName(err.code) + "] " + label + " -> " + err.message);
				0;
		};
	}

	static function expectBool(
		bbc:Null<Bytes>,
		fnName:String,
		args:Array<VmValue>,
		expected:Bool,
		label:String
	):Void {
		if (bbc == null) {
			failures = failures + 1;
			Console.log("FAIL [NULL BBC] " + label);
			return;
		}
		var res = Vm.runFunction(bbc, fnName, args, null);
		var _r:Int = switch (res) {
			case Ok(val):
				var got:Null<Bool> = switch (val) {
					case VBool(b): b;
					case VUnit | VI32(_) | VI64(_, _) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
				};
				assertTrue(got != null && got == expected, label + " (expected VBool(" + expected + "), got " + Vm.valueToString(val) + ")");
				if (got != null && got == expected) {
					Console.log("POS OK " + label + " == " + (expected ? "true" : "false"));
				}
				0;
			case Err(err):
				failures = failures + 1;
				Console.log("FAIL [ERR " + Vm.errorCodeName(err.code) + "] " + label + " -> " + err.message);
				0;
		};
	}

	static function expectErr(
		bbc:Null<Bytes>,
		fnName:String,
		args:Array<VmValue>,
		cfg:Null<VmConfig>,
		expectedCode:VmErrorCode,
		label:String
	):Void {
		if (bbc == null) {
			failures = failures + 1;
			Console.log("FAIL [NULL BBC] " + label);
			return;
		}
		var res = Vm.runFunction(bbc, fnName, args, cfg);
		var _r:Int = switch (res) {
			case Ok(val):
				failures = failures + 1;
				Console.log("NEG FAIL [UNEXPECTED OK] " + label + " -> " + Vm.valueToString(val));
				0;
			case Err(err):
				var okMatch = (err.code == expectedCode);
				assertTrue(okMatch, label + " (expected " + Vm.errorCodeName(expectedCode) + ", got " + Vm.errorCodeName(err.code) + ")");
				if (okMatch) {
					Console.log("NEG OK [" + Vm.errorCodeName(err.code) + "] " + label + " -> " + err.message);
				}
				0;
		};
	}

	public static function main():Void {
		// 1. Positive: add(3, 4) == 7
		var bbcAdd = compile("add.beep", "fn add(a: Int, b: Int) -> Int { a + b }");
		expectI32(bbcAdd, "add", [VI32(3), VI32(4)], 7, "add(3, 4)");

		// 2. Positive: recursive fib(10) == 55
		var bbcFib = compile("fib.beep", "fn fib(n: Int) -> Int { if n <= 1 { n } else { fib(n - 1) + fib(n - 2) } }");
		expectI32(bbcFib, "fib", [VI32(10)], 55, "fib(10)");

		// 3. Positive: while loop sum 1..10 == 55
		var bbcSum = compile("sum10.beep", "fn sum10() -> Int { var s = 0; var i = 1; while i <= 10 { s += i; i += 1; } s }");
		expectI32(bbcSum, "sum10", [], 55, "sum10()");

		// 4. Positive: short-circuit && and ||
		var bbcAnd = compile("sc_and.beep", "fn scAnd() -> Bool { false && (1 / 0 == 0) }");
		expectBool(bbcAnd, "scAnd", [], false, "false && (1 / 0 == 0)");

		var bbcOr = compile("sc_or.beep", "fn scOr() -> Bool { true || (1 / 0 == 0) }");
		expectBool(bbcOr, "scOr", [], true, "true || (1 / 0 == 0)");

		// 5. Positive: records (sumPt() == 42 and p.x != p.y)
		var bbcRec = compile("rec.beep", "record Pt { x: Int, y: Int } fn sumPt() -> Int { let p = Pt { x: 10, y: 32 }; p.x + p.y } fn diffPt() -> Bool { let p = Pt { x: 10, y: 32 }; p.x != p.y }");
		expectI32(bbcRec, "sumPt", [], 42, "sumPt()");
		expectBool(bbcRec, "diffPt", [], true, "diffPt() (p.x != p.y)");

		// 6. Positive: arrays
		var bbcArr = compile("arr.beep", "fn second() -> Int { let a = [10, 20, 30]; a[1] }");
		expectI32(bbcArr, "second", [], 20, "second()");

		// 7. Positive + Negative: L3 Generational Arena
		var vm = new Vm();
		var h = vm.arenaAlloc(VI32(99));
		var g1 = vm.arenaGet(h);
		var _g1:Int = switch (g1) {
			case Ok(v):
				var got99:Bool = switch (v) {
					case VI32(n): n == 99;
					case VUnit | VBool(_) | VI64(_, _) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
				};
				assertTrue(got99, "arenaGet before free returns VI32(99)");
				if (got99) Console.log("POS OK arenaGet before free == 99");
				0;
			case Err(err):
				failures = failures + 1;
				Console.log("FAIL arenaGet before free: " + Vm.errorCodeName(err.code));
				0;
		};
		var fr = vm.arenaFree(h);
		var _fr:Int = switch (fr) {
			case Ok(b):
				assertTrue(b, "arenaFree returns Ok(true)");
				0;
			case Err(err):
				failures = failures + 1;
				Console.log("FAIL arenaFree: " + Vm.errorCodeName(err.code));
				0;
		};
		var g2 = vm.arenaGet(h);
		var _g2:Int = switch (g2) {
			case Ok(v):
				failures = failures + 1;
				Console.log("NEG FAIL arenaGet after free returned Ok: " + Vm.valueToString(v));
				0;
			case Err(err):
				var staleOk = (err.code == VM_STALE_ARENA_HANDLE);
				assertTrue(staleOk, "arenaGet after free returns VM_STALE_ARENA_HANDLE");
				if (staleOk) Console.log("NEG OK [" + Vm.errorCodeName(err.code) + "] arenaGet after free");
				0;
		};

		// 8. Negative: infinite loop with maxFuel = 200 -> VM_FUEL_EXHAUSTED
		var bbcInf = compile("inf.beep", "fn inf() -> Int { while true { 1 } 0 }");
		var fuelCfg:VmConfig = {
			maxFuel: 200,
			maxCallDepth: 1024,
			maxMemoryBytes: 67108864,
			untrustedPlugin: false
		};
		expectErr(bbcInf, "inf", [], fuelCfg, VM_FUEL_EXHAUSTED, "inf() maxFuel=200");

		// 9. Negative: infinite recursion with maxCallDepth = 32 -> VM_STACK_OVERFLOW
		var bbcRecInf = compile("recinf.beep", "fn rec(n: Int) -> Int { rec(n + 1) }");
		var depthCfg:VmConfig = {
			maxFuel: 100000,
			maxCallDepth: 32,
			maxMemoryBytes: 67108864,
			untrustedPlugin: false
		};
		expectErr(bbcRecInf, "rec", [VI32(0)], depthCfg, VM_STACK_OVERFLOW, "rec(0) maxCallDepth=32");

		// 10. Negative: division by zero -> VM_DIV_BY_ZERO
		var bbcDiv0 = compile("div0.beep", "fn div0() -> Int { 10 / 0 }");
		expectErr(bbcDiv0, "div0", [], null, VM_DIV_BY_ZERO, "div0() 10/0");

		// 11. Negative: explicit panic -> VM_PANIC
		var bbcBoom = compile("boom.beep", "fn boom() -> Int { panic(\"boom\"); 0 }");
		expectErr(bbcBoom, "boom", [], null, VM_PANIC, "boom() panic(\"boom\")");

		// 12. Positive: OP_CONST_I64 preserves full 64-bit (lo, hi) with hi != 0
		var bbcI64 = compile("i64hi.beep", "fn i64hi() -> Int64 { 1i64 }");
		if (bbcI64 != null) {
			var patched = Bytes.alloc(bbcI64.length);
			patched.blit(0, bbcI64, 0, bbcI64.length);
			// Locate OP_CONST_I64 in BODY section and patch hi word to 0x12345678, lo to 0x0000002A
			var secCount = patched.get(8) | (patched.get(9) << 8);
			var si = 0;
			while (si < secCount) {
				var ePos = BbcWriter.HEADER_SIZE + si * BbcWriter.DIR_ENTRY_SIZE;
				var secId = patched.get(ePos) | (patched.get(ePos + 1) << 8);
				if (secId == BbcWriter.SEC_BODY) {
					var bOff = patched.get(ePos + 4) | (patched.get(ePos + 5) << 8) | (patched.get(ePos + 6) << 16) | (patched.get(ePos + 7) << 24);
					var bLen = patched.get(ePos + 8) | (patched.get(ePos + 9) << 8) | (patched.get(ePos + 10) << 16) | (patched.get(ePos + 11) << 24);
					// In BODY (0 consts): constCount(4)+fnCount(4)+fnIdx(4)+localCount(4)+inoutMask(4)+codeLen(4) = 24
					var cStart = bOff + 24;
					if (cStart + 9 <= bOff + bLen && patched.get(cStart) == BbcWriter.OP_CONST_I64) {
						patched.set(cStart + 1, 0x2A);
						patched.set(cStart + 2, 0x00);
						patched.set(cStart + 3, 0x00);
						patched.set(cStart + 4, 0x00);
						patched.set(cStart + 5, 0x78);
						patched.set(cStart + 6, 0x56);
						patched.set(cStart + 7, 0x34);
						patched.set(cStart + 8, 0x12);
					}
				}
				si = si + 1;
			}
			var r64 = Vm.runFunction(patched, "i64hi", [], null);
			var _r64:Int = switch (r64) {
				case Ok(val):
					var i64Ok = switch (val) {
						case VI64(lo, hi): lo == 0x2A && hi == 0x12345678;
						case VUnit | VBool(_) | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
					};
					assertTrue(i64Ok, "i64hi() preserves lo=0x2A and hi=0x12345678 (got " + Vm.valueToString(val) + ")");
					if (i64Ok) Console.log("POS OK i64hi() == " + Vm.valueToString(val));
					0;
				case Err(err):
					failures = failures + 1;
					Console.log("FAIL [ERR " + Vm.errorCodeName(err.code) + "] i64hi() -> " + err.message);
					0;
			};
		}

		Console.log("SUMMARY: passed=" + passed + " failures=" + failures);
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

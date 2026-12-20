package beep;

import haxe.io.Bytes;
import std.Console;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.BirWriter;
import beep.Lexer;
import beep.Parser;
import beep.Vm;

/**
 * End-to-end positive and negative assertion suite for Beep bytecode VM (pure Boring).
 * Source -> Lexer -> Parser -> BirWriter -> .bir Bytes -> BirReader.decode -> Vm.runFunction -> Result.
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
		var emitted = BirWriter.emitDefault(mod, false);
		return emitted.bytes;
	}

	static function expectI32(
		bir:Null<Bytes>,
		fnName:String,
		args:Array<VmValue>,
		expected:Int,
		label:String
	):Void {
		if (bir == null) {
			failures = failures + 1;
			Console.log("FAIL [NULL BIR] " + label);
			return;
		}
		var res = Vm.runFunction(bir, fnName, args, null);
		var _r:Int = switch (res) {
			case Ok(val):
				var got:Null<Int> = switch (val) {
					case VI32(n): n;
					case VUnit | VBool(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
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
		bir:Null<Bytes>,
		fnName:String,
		args:Array<VmValue>,
		expected:Bool,
		label:String
	):Void {
		if (bir == null) {
			failures = failures + 1;
			Console.log("FAIL [NULL BIR] " + label);
			return;
		}
		var res = Vm.runFunction(bir, fnName, args, null);
		var _r:Int = switch (res) {
			case Ok(val):
				var got:Null<Bool> = switch (val) {
					case VBool(b): b;
					case VUnit | VI32(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): null;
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
		bir:Null<Bytes>,
		fnName:String,
		args:Array<VmValue>,
		cfg:Null<VmConfig>,
		expectedCode:VmErrorCode,
		label:String
	):Void {
		if (bir == null) {
			failures = failures + 1;
			Console.log("FAIL [NULL BIR] " + label);
			return;
		}
		var res = Vm.runFunction(bir, fnName, args, cfg);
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
		var birAdd = compile("add.beep", "fn add(a: Int, b: Int) -> Int { a + b }");
		expectI32(birAdd, "add", [VI32(3), VI32(4)], 7, "add(3, 4)");

		// 2. Positive: recursive fib(10) == 55
		var birFib = compile("fib.beep", "fn fib(n: Int) -> Int { if n <= 1 { n } else { fib(n - 1) + fib(n - 2) } }");
		expectI32(birFib, "fib", [VI32(10)], 55, "fib(10)");

		// 3. Positive: while loop sum 1..10 == 55
		var birSum = compile("sum10.beep", "fn sum10() -> Int { var s = 0; var i = 1; while i <= 10 { s += i; i += 1; } s }");
		expectI32(birSum, "sum10", [], 55, "sum10()");

		// 4. Positive: short-circuit && and ||
		var birAnd = compile("sc_and.beep", "fn scAnd() -> Bool { false && (1 / 0 == 0) }");
		expectBool(birAnd, "scAnd", [], false, "false && (1 / 0 == 0)");

		var birOr = compile("sc_or.beep", "fn scOr() -> Bool { true || (1 / 0 == 0) }");
		expectBool(birOr, "scOr", [], true, "true || (1 / 0 == 0)");

		// 5. Positive: records (sumPt() == 42 and p.x != p.y)
		var birRec = compile("rec.beep", "record Pt { x: Int, y: Int } fn sumPt() -> Int { let p = Pt { x: 10, y: 32 }; p.x + p.y } fn diffPt() -> Bool { let p = Pt { x: 10, y: 32 }; p.x != p.y }");
		expectI32(birRec, "sumPt", [], 42, "sumPt()");
		expectBool(birRec, "diffPt", [], true, "diffPt() (p.x != p.y)");

		// 6. Positive: arrays
		var birArr = compile("arr.beep", "fn second() -> Int { let a = [10, 20, 30]; a[1] }");
		expectI32(birArr, "second", [], 20, "second()");

		// 7. Positive + Negative: L3 Generational Arena
		var vm = new Vm();
		var h = vm.arenaAlloc(VI32(99));
		var g1 = vm.arenaGet(h);
		var _g1:Int = switch (g1) {
			case Ok(v):
				var got99:Bool = switch (v) {
					case VI32(n): n == 99;
					case VUnit | VBool(_) | VF64(_) | VString(_) | VRecord(_, _) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _): false;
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
		var birInf = compile("inf.beep", "fn inf() -> Int { while true { 1 } 0 }");
		var fuelCfg:VmConfig = {
			maxFuel: 200,
			maxCallDepth: 1024,
			maxMemoryBytes: 67108864,
			untrustedPlugin: false
		};
		expectErr(birInf, "inf", [], fuelCfg, VM_FUEL_EXHAUSTED, "inf() maxFuel=200");

		// 9. Negative: infinite recursion with maxCallDepth = 32 -> VM_STACK_OVERFLOW
		var birRecInf = compile("recinf.beep", "fn rec(n: Int) -> Int { rec(n + 1) }");
		var depthCfg:VmConfig = {
			maxFuel: 100000,
			maxCallDepth: 32,
			maxMemoryBytes: 67108864,
			untrustedPlugin: false
		};
		expectErr(birRecInf, "rec", [VI32(0)], depthCfg, VM_STACK_OVERFLOW, "rec(0) maxCallDepth=32");

		// 10. Negative: division by zero -> VM_DIV_BY_ZERO
		var birDiv0 = compile("div0.beep", "fn div0() -> Int { 10 / 0 }");
		expectErr(birDiv0, "div0", [], null, VM_DIV_BY_ZERO, "div0() 10/0");

		// 11. Negative: explicit panic -> VM_PANIC
		var birBoom = compile("boom.beep", "fn boom() -> Int { panic(\"boom\"); 0 }");
		expectErr(birBoom, "boom", [], null, VM_PANIC, "boom() panic(\"boom\")");

		Console.log("SUMMARY: passed=" + passed + " failures=" + failures);
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

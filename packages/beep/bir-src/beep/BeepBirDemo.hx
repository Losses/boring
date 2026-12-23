package beep;

import beep.BeepBirEmitter;
import beep.Lexer;
import beep.Parser;
import bir.BirCodec;
import bir.BirVerify;
import brbr.host.HostIo;

/**
 * Standalone CLI helper that lowers a non-async Beep demo module
 * (records, enums, pattern matching, control flow, and arithmetic)
 * into verified BIR JSONL for end-to-end multi-target verification.
 */
class BeepBirDemo {
	public static function main():Void {
		var code = run(HostIo.args());
		if (code != 0) {
			HostIo.exit(code);
		}
	}

	public static function demoSource():String {
		return [
			"record Pair {",
			"  pub a: Int,",
			"  pub b: Int",
			"}",
			"enum Shape {",
			"  Dot,",
			"  Circle(Int),",
			"  Rect(Int, Int)",
			"}",
			"fn addPair(p: Pair) -> Int {",
			"  return p.a + p.b",
			"}",
			"fn area(s: Shape) -> Int {",
			"  match s {",
			"    Shape.Dot => 0,",
			"    Shape.Circle(r) => r * r,",
			"    Shape.Rect(w, h) => w * h",
			"  }",
			"}",
			"fn sumTo(n: Int) -> Int {",
			"  var acc = 0",
			"  for i in 0..n {",
			"    acc += i",
			"  }",
			"  return acc",
			"}",
			"pub fn runProgram() -> Int {",
			"  let p = Pair { a: 19, b: 23 }",
			"  let base = addPair(p)",
			"  let shapes = area(Shape.Dot) + area(Shape.Circle(4)) + area(Shape.Rect(3, 5))",
			"  let loopSum = sumTo(5)",
			"  var bonus = 0",
			"  if loopSum >= 10 {",
			"    bonus = 7",
			"  } else {",
			"    bonus = 0",
			"  }",
			"  return base + shapes + loopSum + bonus",
			"}"
		].join("\n");
	}

	public static function run(args:Array<String>):Int {
		var outPath:Null<String> = null;
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			if (a == "--out" && i + 1 < args.length) {
				i = i + 1;
				outPath = args[i];
			} else if (a == "--help" || a == "-h") {
				HostIo.printLine("usage: beep-bir-demo --out <output.bir.jsonl>");
				return 0;
			} else {
				HostIo.printLine("error: unknown argument: " + a);
				return 1;
			}
			i = i + 1;
		}
		if (outPath == null || outPath == "") {
			HostIo.printLine("error: missing required --out <output.bir.jsonl>");
			return 1;
		}

		var src = demoSource();
		var lexRes = Lexer.tokenize("src/app.beep", src);
		var toks = switch (lexRes) {
			case Ok(t): t;
			case Err(e):
				HostIo.printLine("error: lex failed: " + e.message);
				return 1;
		};
		var parseRes = Parser.parse(toks, "src/app.beep");
		var mod = switch (parseRes) {
			case Ok(m): m;
			case Err(e):
				HostIo.printLine("error: parse failed: " + e.message);
				return 1;
		};
		var emitted = BeepBirEmitter.emitModuleNamed(mod, "BeepDemo", "src/app.beep");
		if (emitted.program == null || emitted.errors.length > 0) {
			HostIo.printLine("error: emit failed: " + emitted.errors.join("; "));
			return 1;
		}
		var prog = emitted.program;
		switch (BirVerify.verifyProgram(prog)) {
			case Ok(summary):
				HostIo.printLine(
					"BeepBirDemo: BirVerify ok modules="
					+ Std.string(summary.moduleCount)
					+ " decls="
					+ Std.string(summary.declCount)
				);
			case Err(msg):
				HostIo.printLine("error: BirVerify failed: " + msg);
				return 1;
		}
		var jsonl = BirCodec.encodeProgram(prog);
		switch (HostIo.writeFile(outPath, jsonl)) {
			case Ok(_):
				HostIo.printLine("BeepBirDemo: wrote " + outPath + " (" + Std.string(jsonl.length) + " bytes)");
				return 0;
			case Err(msg):
				HostIo.printLine("error: failed to write BIR JSONL: " + msg);
				return 1;
		}
	}
}

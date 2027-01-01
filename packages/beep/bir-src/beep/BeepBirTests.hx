package beep;

import beep.Ast.ModuleDecl;
import beep.BeepBirEmitter;
import beep.Lexer;
import beep.Parser;
import bir.BirCodec;
import bir.BirVerify;
import bir.IrModule.IrProgram;
import bir.IrTypes.BirResult;
import brbr.host.HostIo;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.Pipeline;
import brbr.targets.dart.DartCompiler;
import brbr.targets.kotlin.KotlinCompiler;
import brbr.targets.rust.RustCompiler;
import brbr.targets.swift.SwiftCompiler;
import brbr.targets.ts.TsCompiler;

/**
 * Behavior-named verification suite for non-async Beep -> BIR -> brbr multi-target lowering.
 * Covers:
 * - BirVerify.verifyProgram with 0 errors
 * - BirCodec.encodeProgram -> decodeProgram round-trip
 * - Structured diagnostics for out-of-scope async/flow/island/graph constructs
 * - 5-target brbr emission (ts, dart, kotlin, swift, rust) with 0 errors and 0 warnings
 */
class BeepBirTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		checkFunctionsAndArithmetic();
		checkRecordsAndMethods();
		checkEnumsAndPatternMatching();
		checkInterfacesImplsAndAliases();
		checkLoopsArraysAndStrings();
		checkCastsClosuresAndExterns();
		checkDeferTryAndMapLowering();
		checkAsyncFlowDiagnosticsRejected();
		checkIslandAndGraphDiagnosticsRejected();
		checkFiveTargetEmissionAndTsDiskOutput();

		HostIo.printLine("BeepBirTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#elseif js
			js.Syntax.code("process.exit(1)");
			#else
			HostIo.printLine("ERROR: BeepBirTests failed: " + Std.string(failed));
			#end
		}
	}

	static function assert(cond:Bool, label:String):Void {
		if (cond) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			HostIo.printLine("FAIL: " + label);
		}
	}

	static function parseBeep(name:String, src:String):Null<ModuleDecl> {
		var lexRes = Lexer.tokenize(name, src);
		var toks:Null<Array<beep.Lexer.Token>> = null;
		switch (lexRes) {
			case Ok(t): toks = t;
			case Err(e):
				assert(false, name + " lex error: " + e.message);
				return null;
		}
		if (toks == null) return null;
		var parseRes = Parser.parse(toks, name);
		switch (parseRes) {
			case Ok(m): return m;
			case Err(e):
				assert(false, name + " parse error: " + e.message);
				return null;
		}
	}

	static function compileAndVerify(name:String, modName:String, src:String):Null<IrProgram> {
		var mod = parseBeep(name, src);
		if (mod == null) return null;
		var emitted = BeepBirEmitter.emitModuleNamed(mod, modName, name);
		if (emitted.program == null || emitted.errors.length > 0) {
			assert(false, name + " emit errors: " + emitted.errors.join("; "));
			return null;
		}
		var prog = emitted.program;
		switch (BirVerify.verifyProgram(prog)) {
			case Ok(summary):
				assert(summary.declCount > 0, name + " BirVerify has decls (" + Std.string(summary.declCount) + ")");
			case Err(msg):
				assert(false, name + " BirVerify error: " + msg);
				return null;
		}
		var encoded = BirCodec.encodeProgram(prog);
		assert(encoded.length > 0, name + " BirCodec.encodeProgram non-empty");
		switch (BirCodec.decodeProgram(encoded)) {
			case Ok(decoded):
				switch (BirVerify.verifyProgram(decoded)) {
					case Ok(ds):
						assert(ds.moduleCount == prog.modules.length, name + " round-trip moduleCount matches");
					case Err(vmsg):
						assert(false, name + " decoded BirVerify error: " + vmsg);
						return null;
				}
			case Err(dmsg):
				assert(false, name + " BirCodec.decodeProgram error: " + dmsg);
				return null;
		}
		return prog;
	}

	static function checkFunctionsAndArithmetic():Void {
		var src = [
			"const BASE: Int = 10",
			"fn add(a: Int, b: Int) -> Int {",
			"  return a + b",
			"}",
			"fn compute(x: Int) -> Int {",
			"  let y = add(x, BASE)",
			"  if y > 20 {",
			"    return y * 2",
			"  } else {",
			"    return y - 1",
			"  }",
			"}"
		].join("\n");
		var prog = compileAndVerify("arith.beep", "demo.Arith", src);
		assert(prog != null, "arith.beep lowered and round-tripped");
	}

	static function checkRecordsAndMethods():Void {
		var src = [
			"record Point {",
			"  x: Int,",
			"  y: Int,",
			"  fn manhattan(self) -> Int {",
			"    return self.x + self.y",
			"  }",
			"}",
			"fn makeSum(a: Int, b: Int) -> Int {",
			"  let p = Point { x: a, y: b }",
			"  return p.manhattan()",
			"}"
		].join("\n");
		var prog = compileAndVerify("record.beep", "demo.Geom", src);
		assert(prog != null, "record.beep lowered and round-tripped");
	}

	static function checkEnumsAndPatternMatching():Void {
		var src = [
			"enum Color {",
			"  Red,",
			"  Green,",
			"  Blue",
			"}",
			"enum Shape {",
			"  Dot,",
			"  Circle(Int),",
			"  Box { w: Int, h: Int }",
			"}",
			"fn area(s: Shape) -> Int {",
			"  match s {",
			"    Shape.Dot => 0,",
			"    Shape.Circle(r) => r * r,",
			"    Shape.Box { w, h } => w * h",
			"  }",
			"}"
		].join("\n");
		var prog = compileAndVerify("enum.beep", "demo.Shapes", src);
		assert(prog != null, "enum.beep lowered and round-tripped");
	}

	static function checkInterfacesImplsAndAliases():Void {
		var src = [
			"type Score = Int",
			"interface Measurable {",
			"  fn size(self) -> Int",
			"}",
			"record Item {",
			"  len: Int",
			"}",
			"impl Measurable for Item {",
			"  fn size(self) -> Int {",
			"    return self.len",
			"  }",
			"}",
			"fn checkSize(n: Int) -> Score {",
			"  let it = Item { len: n }",
			"  return it.size()",
			"}"
		].join("\n");
		var prog = compileAndVerify("iface.beep", "demo.Iface", src);
		assert(prog != null, "iface.beep lowered and round-tripped");
	}

	static function checkLoopsArraysAndStrings():Void {
		var src = [
			"fn sumRange(n: Int) -> Int {",
			"  var total = 0",
			"  for i in 0..n {",
			"    total += i",
			"  }",
			"  var k = 0",
			"  while k < 3 {",
			"    total += k",
			"    k += 1",
			"  }",
			"  let arr = [1, 2, 3]",
			"  return total + arr[0]",
			"}",
			"fn greet(name: String) -> String {",
			"  return \"hello \" + name",
			"}"
		].join("\n");
		var prog = compileAndVerify("loops.beep", "demo.Loops", src);
		assert(prog != null, "loops.beep lowered and round-tripped");
	}

	static function checkCastsClosuresAndExterns():Void {
		var src = [
			"extern fn hostLog(msg: String) -> Unit",
			"fn castNum(x: Int) -> Float {",
			"  return x as Float",
			"}",
			"fn applyTwice(x: Int) -> Int {",
			"  let inc = fn(n: Int) -> Int { return n + 1 }",
			"  return inc(inc(x))",
			"}"
		].join("\n");
		var prog = compileAndVerify("src/misc.beep", "demo.Misc", src);
		assert(prog != null, "misc.beep lowered and round-tripped");
	}

	static function expectRejected(name:String, src:String, expectedCode:String):Void {
		var mod = parseBeep(name, src);
		if (mod == null) return;
		var emitted = BeepBirEmitter.emitModuleNamed(mod, "demo.Reject", name);
		assert(emitted.program == null, name + " returns null program");
		assert(emitted.errors.length > 0, name + " emits non-empty errors");
		var foundCode = false;
		var i = 0;
		while (i < emitted.diagnostics.length) {
			if (emitted.diagnostics[i].code == expectedCode) {
				foundCode = true;
			}
			i = i + 1;
		}
		assert(foundCode, name + " emits diagnostic code " + expectedCode + " (got: " + emitted.errors.join("; ") + ")");
	}

	static function checkAsyncFlowDiagnosticsRejected():Void {
		expectRejected(
			"flow_fn.beep",
			"flow fn work() -> Int { return 1 }",
			"UNSUPPORTED_ASYNC_FLOW"
		);
		expectRejected(
			"await_expr.beep",
			"fn bad(x: Int) -> Int { return await x }",
			"UNSUPPORTED_ASYNC_AWAIT"
		);
		expectRejected(
			"checkpoint_stmt.beep",
			"fn bad() -> Unit { checkpoint \"p1\" }",
			"UNSUPPORTED_ASYNC_CHECKPOINT"
		);
		expectRejected(
			"emit_stmt.beep",
			"fn bad(x: Int) -> Unit { out <- x }",
			"UNSUPPORTED_ASYNC_EMIT"
		);
	}

	static function checkIslandAndGraphDiagnosticsRejected():Void {
		expectRejected(
			"island_decl.beep",
			"island Worker { state { count: Int } }",
			"UNSUPPORTED_ASYNC_ISLAND"
		);
		expectRejected(
			"graph_decl.beep",
			"graph Pipe { a -> b }",
			"UNSUPPORTED_ASYNC_GRAPH"
		);
	}

	static function checkFiveTargetEmissionAndTsDiskOutput():Void {
		var src = [
			"record Pair {",
			"  pub a: Int,",
			"  pub b: Int",
			"}",
			"fn addPair(p: Pair) -> Int {",
			"  return p.a + p.b",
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
			"  return addPair(p) + sumTo(5)",
			"}"
		].join("\n");
		var prog = compileAndVerify("src/app.beep", "BeepDemo", src);
		if (prog == null) return;

		var targets = [
			TsCompiler.backend(),
			DartCompiler.backend(),
			KotlinCompiler.backend(),
			SwiftCompiler.backend(),
			RustCompiler.backend()
		];
		var ti = 0;
		while (ti < targets.length) {
			var backend = targets[ti];
			var outDir = backend.name == "ts" ? "/tmp/brbr-beep-bir" : "/tmp/brbr-beep-" + backend.name;
			var ctx = new CompileContext({targetName: backend.name, outDir: outDir, sourceRoots: ["src"]});
			if (backend.name == "kotlin") {
				ctx.setDefine("runtime-import", "boring.runtime");
			}
			var sink = new EmitSink();
			var res = Pipeline.runToSink(prog, ctx, [], backend, sink);
			var diagMsgs:Array<String> = [];
			var di = 0;
			while (di < ctx.diagnostics.length) {
				diagMsgs.push(ctx.diagnostics[di].message);
				di = di + 1;
			}
			assert(res.ok, "target " + backend.name + " Pipeline.runToSink ok: " + res.failureReason + (diagMsgs.length > 0 ? " [" + diagMsgs.join("; ") + "]" : ""));
			assert(res.errorCount == 0, "target " + backend.name + " errorCount == 0 (got " + Std.string(res.errorCount) + ")");
			assert(res.warningCount == 0, "target " + backend.name + " warningCount == 0 (got " + Std.string(res.warningCount) + ")");
			assert(res.emittedCount > 0, "target " + backend.name + " emittedCount > 0");
			var paths = sink.sortedPaths();
			var nonEmpty = false;
			var pi = 0;
			while (pi < paths.length) {
				var content = sink.get(paths[pi]);
				if (content != null && content.length > 0) {
					nonEmpty = true;
				}
				pi = pi + 1;
			}
			assert(nonEmpty, "target " + backend.name + " emitted non-empty code");

			if (backend.name == "ts") {
				var diskCtx = new CompileContext({targetName: "ts", outDir: "/tmp/brbr-beep-bir", sourceRoots: ["src"]});
				var diskRes = Pipeline.run(prog, diskCtx, [], backend, true);
				assert(diskRes.ok && diskRes.flushedCount > 0, "ts flushed to /tmp/brbr-beep-bir (" + Std.string(diskRes.flushedCount) + " files)");
			}
			ti = ti + 1;
		}
	}

	static function checkDeferTryAndMapLowering():Void {
		var src = [
			"enum Result<T, E> { Ok(v:T), Err(e:E) }",
			"pub fn withDefer(flag:Bool) -> Int {",
			"  var x = 1",
			"  defer x = x + 10",
			"  if flag {",
			"    return x + 1",
			"  }",
			"  return x + 2",
			"}",
			"pub fn withTry(r:Result<Int, Int>) -> Result<Int, Int> {",
			"  let v = r?",
			"  return Result.Ok(v + 1)",
			"}"
		].join("\n");
		var prog = compileAndVerify("src/defer_try.beep", "DeferTry", src);
		assert(prog != null, "defer and try non-async BIR lowering succeeded and verified");

		var sp:beep.Ast.Span = { file: "src/map_lit.beep", start: 0, end: 0, line: 1, col: 1 };
		var mapMod:ModuleDecl = {
			name: ["MapLit"],
			imports: [],
			decls: [
				DFn({
					vis: VPublic,
					attrs: [],
					name: "makeMap",
					typeParams: [],
					params: [],
					retType: TyNamed(["std", "HashMap"], [TyNamed(["String"], [], sp), TyNamed(["Int"], [], sp)], sp),
					whereBounds: null,
					effect: null,
					isFlow: false,
					isExtern: false,
					fromParam: null,
					body: FExpr(EMap([
						{ key: EString("a", false, sp), value: EInt("1", SNone, sp) },
						{ key: EString("b", false, sp), value: EInt("2", SNone, sp) }
					], sp)),
					span: sp
				})
			],
			span: sp
		};
		var mapEmit = BeepBirEmitter.emitModuleNamed(mapMod, "MapLit", "src/map_lit.beep");
		assert(mapEmit.errors.length == 0, "EMap non-async BIR lowering emits zero errors");
		switch (BirVerify.verifyProgram(mapEmit.program)) {
			case Ok(_): assert(true, "EMap non-async BIR lowering passes BirVerify");
			case Err(es):
				assert(false, "EMap non-async BIR lowering failed BirVerify: " + es);
		}

		// Regression: ETry on non-2-arg enum reports INVALID_TRY_OPERAND.
		expectRejected(
			"bad_try_operand.beep",
			"pub fn badTry(x:Int) -> Int { return x? }",
			"INVALID_TRY_OPERAND"
		);

		// Regression: ETry runs active defer on Err early return.
		var tryDeferSrc = [
			"enum Result<T, E> { Ok(v:T), Err(e:E) }",
			"pub fn tryWithDefer(r:Result<Int, Int>) -> Result<Int, Int> {",
			"  var closed = 0",
			"  defer closed = 1",
			"  let v = r?",
			"  return Result.Ok(v + closed)",
			"}"
		].join("\n");
		var tryDeferProg = compileAndVerify("src/try_defer.beep", "TryDefer", tryDeferSrc);
		assert(tryDeferProg != null, "try with active defer verifies");
		if (tryDeferProg != null) {
			var foundErrDefer = false;
			for (m in tryDeferProg.modules) {
				for (td in m.decls) {
					switch (td) {
						case IDClass(cls):
							for (sm in cls.statics) {
								if (sm.name == "tryWithDefer") {
									switch (sm.kind) {
										case IFKMethod(fn):
											if (fn.body != null) {
												foundErrDefer = exprContainsAssignThenReturn(fn.body);
											}
										case _:
									}
								}
							}
						case _:
					}
				}
			}
			assert(foundErrDefer, "ETry Err branch runs active defer before returning");
		}

		// Regression: break and continue flush loop-body defers.
		var loopDeferSrc = [
			"pub fn loopWithDefer(n:Int) -> Int {",
			"  var acc = 0",
			"  for i in 0..n {",
			"    defer acc = acc + 1",
			"    if i == 1 { continue }",
			"    if i == 2 { break }",
			"  }",
			"  return acc",
			"}"
		].join("\n");
		var loopDeferProg = compileAndVerify("src/loop_defer.beep", "LoopDefer", loopDeferSrc);
		assert(loopDeferProg != null, "loop with defer break/continue verifies");

		// Regression: empty untyped EMap reports UNTYPED_EMPTY_MAP.
		var emptyMapMod:ModuleDecl = {
			name: ["EmptyMap"],
			imports: [],
			decls: [
				DFn({
					vis: VPublic,
					attrs: [],
					name: "makeEmpty",
					typeParams: [],
					params: [],
					retType: TyNamed(["std", "HashMap"], [TyNamed(["String"], [], sp), TyNamed(["Int"], [], sp)], sp),
					whereBounds: null,
					effect: null,
					isFlow: false,
					isExtern: false,
					fromParam: null,
					body: FExpr(EMap([], sp)),
					span: sp
				})
			],
			span: sp
		};
		var emptyMapEmit = BeepBirEmitter.emitModuleNamed(emptyMapMod, "EmptyMap", "src/empty_map.beep");
		var hasEmptyMapErr = false;
		for (d in emptyMapEmit.diagnostics) {
			if (d.code == "UNTYPED_EMPTY_MAP") hasEmptyMapErr = true;
		}
		assert(hasEmptyMapErr, "empty EMap reports UNTYPED_EMPTY_MAP");

		// Regression: mismatched EMap entry types report TYPE_MISMATCH.
		var mismatchMapMod:ModuleDecl = {
			name: ["MismatchMap"],
			imports: [],
			decls: [
				DFn({
					vis: VPublic,
					attrs: [],
					name: "makeBad",
					typeParams: [],
					params: [],
					retType: TyNamed(["std", "HashMap"], [TyNamed(["String"], [], sp), TyNamed(["Int"], [], sp)], sp),
					whereBounds: null,
					effect: null,
					isFlow: false,
					isExtern: false,
					fromParam: null,
					body: FExpr(EMap([
						{ key: EString("a", false, sp), value: EInt("1", SNone, sp) },
						{ key: EInt("2", SNone, sp), value: EString("b", false, sp) }
					], sp)),
					span: sp
				})
			],
			span: sp
		};
		var mismatchMapEmit = BeepBirEmitter.emitModuleNamed(mismatchMapMod, "MismatchMap", "src/mismatch_map.beep");
		var mismatchCount = 0;
		for (d in mismatchMapEmit.diagnostics) {
			if (d.code == "TYPE_MISMATCH") mismatchCount = mismatchCount + 1;
		}
		assert(mismatchCount >= 2, "mismatched EMap key and value types report TYPE_MISMATCH");

		// Regression: inner block without defers does not create _blk temp when only outer scope has defer.
		var innerBlkSrc = [
			"pub fn outerDeferInnerBlock() -> Int {",
			"  var c = 0",
			"  defer c = 1",
			"  let x = { let y = 2; y + 3 }",
			"  return x + c",
			"}"
		].join("\n");
		var innerBlkProg = compileAndVerify("src/inner_blk.beep", "InnerBlk", innerBlkSrc);
		assert(innerBlkProg != null, "outer defer with inner value block verifies");

		// Regression: ETry with mismatched okTy uses enclosing function's Result return type.
		var tryMismatchOkSrc = [
			"enum Result<T, E> { Ok(v:T), Err(e:E) }",
			"pub fn tryMismatchOk(r:Result<Int, Int>) -> Result<String, Int> {",
			"  let _ = r?",
			"  return Result.Ok(\"done\")",
			"}"
		].join("\n");
		var tryMismatchOkProg = compileAndVerify("src/try_mismatch_ok.beep", "TryMismatchOk", tryMismatchOkSrc);
		assert(tryMismatchOkProg != null, "ETry with mismatched okTy verifies against enclosing Result<String, Int>");

		// Regression: ETry on a non-Result 2-arg enum reports INVALID_TRY_OPERAND.
		var nonResultEnumSrc = [
			"enum Either<A, B> { Left(a:A), Right(b:B) }",
			"enum Result<T, E> { Ok(v:T), Err(e:E) }",
			"pub fn badTryEither(x:Either<Int, Int>) -> Result<Int, Int> {",
			"  let v = x?",
			"  return Result.Ok(v)",
			"}"
		].join("\n");
		expectRejected("non_result_try.beep", nonResultEnumSrc, "INVALID_TRY_OPERAND");

		// Regression: break with value/label reports UNSUPPORTED_LABELED_BREAK.
		var labeledBreakSrc = [
			"pub fn labeledBreak() -> Int {",
			"  loop {",
			"    break 42",
			"  }",
			"  return 0",
			"}"
		].join("\n");
		expectRejected("labeled_break.beep", labeledBreakSrc, "UNSUPPORTED_LABELED_BREAK");

		// Regression: diverging if branch unifies to the non-diverging branch type.
		var divIfSrc = [
			"pub fn divergingIf(flag:Bool) -> Int {",
			"  let x = if flag { return 1 } else { 42 }",
			"  return x",
			"}"
		].join("\n");
		var divIfProg = compileAndVerify("src/div_if.beep", "DivIf", divIfSrc);
		assert(divIfProg != null, "EIf with diverging then branch verifies");

		// Regression: ETry with incompatible Err type reports TYPE_MISMATCH.
		var tryMismatchErrSrc = [
			"enum Result<T, E> { Ok(v:T), Err(e:E) }",
			"pub fn tryMismatchErr(r:Result<Int, String>) -> Result<Int, Int> {",
			"  let v = r?",
			"  return Result.Ok(v)",
			"}"
		].join("\n");
		expectRejected("try_mismatch_err.beep", tryMismatchErrSrc, "TYPE_MISMATCH");

		// Regression: ETry catches nested generic Err mismatch via recursive irTypesSame.
		var tryNestedErrMismatchSrc = [
			"enum Result<T, E> { Ok(v:T), Err(e:E) }",
			"pub fn tryNestedErrMismatch(r:Result<Int, Result<Int, String>>) -> Result<Int, Result<Int, Int>> {",
			"  let v = r?",
			"  return Result.Ok(v)",
			"}"
		].join("\n");
		expectRejected("try_nested_err_mismatch.beep", tryNestedErrMismatchSrc, "TYPE_MISMATCH");

		// Regression: diverging if branch with defer does not emit duplicate defer after return.
		var divIfDeferSrc = [
			"pub fn cleanup() -> Unit { }",
			"pub fn divergingIfDefer(flag:Bool) -> Int {",
			"  let x = if flag { defer cleanup(); return 1 } else { 42 }",
			"  return x",
			"}"
		].join("\n");
		var divIfDeferProg = compileAndVerify("src/div_if_defer.beep", "DivIfDefer", divIfDeferSrc);
		assert(divIfDeferProg != null, "EIf with defer and return verifies without spurious TYPE_MISMATCH");

		// Regression: Result-like enum with nullary/multi-arg Ok/Err is rejected by ETry.
		var badArityResultSrc = [
			"enum Result<T, E> { Ok, Err(a:T, b:E) }",
			"pub fn badArityTry(r:Result<Int, Int>) -> Result<Int, Int> {",
			"  let _ = r?",
			"  return Result.Ok",
			"}"
		].join("\n");
		expectRejected("bad_arity_result_try.beep", badArityResultSrc, "INVALID_TRY_OPERAND");
	}

	static function exprContainsAssignThenReturn(e:bir.IrAst.IrExpr):Bool {
		return switch (e.kind) {
			case EBlock(exprs):
				var sawRet = false;
				var sawBinOp = false;
				var sawSelfMatch = false;
				for (item in exprs) {
					switch (item.kind) {
						case EBinOp(BOAssign, _, _): sawBinOp = true;
						case EReturn(_): sawRet = true;
						case _:
					}
					if (exprContainsAssignThenReturn(item)) sawSelfMatch = true;
				}
				(sawBinOp && sawRet) || sawSelfMatch;
			case EVar(_, init): init != null && exprContainsAssignThenReturn(init);
			case ESwitch(_, cases, def, _):
				var hit = false;
				for (c in cases) {
					if (exprContainsAssignThenReturn(c.body)) hit = true;
				}
				if (def != null && exprContainsAssignThenReturn(def)) hit = true;
				hit;
			case EIf(_, t, f): exprContainsAssignThenReturn(t) || (f != null && exprContainsAssignThenReturn(f));
			case _: false;
		};
	}
}

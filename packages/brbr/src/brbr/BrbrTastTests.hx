package brbr;

import bir.IrAst.IrSpan;
import bir.IrTypes.FloatRole;
import brbr.host.HostIo;
import brbr.passes.IntLitNormPass;
import brbr.passes.TestLoweringPass;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.ModulePathResolver;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.printer.PrecedenceTable;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;

enum DummyDeclExt {
	DDNone;
}

enum DummyStmtExt {
	DSNone;
}

enum DummyExprExt {
	DENone;
}

enum DummyTyExt {
	DTNone;
}

/**
 * Unit tests for Wave 0B Target AST core modules and F-01..F-15 regressions:
 * - CoreAst
 * - SymbolOwnershipTable
 * - EmitPlan & ModulePathResolver
 * - PrecedenceTable
 * - SourceWriter
 * - TestLoweringPass
 * - IntLitNormPass
 */
class BrbrTastTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}

	public static function main():Void {
		testCoreAst();
		testSymbolOwnershipTable();
		testEmitPlanAndPathResolver();
		testPrecedenceTable();
		testSourceWriter();
		testTestLoweringPass();
		testIntLitNormPass();

		HostIo.printLine("BrbrTastTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "BrbrTastTests failed: " + Std.string(failed);
			#end
		}
	}

	static function assert(cond:Bool, label:String):Void {
		if (cond) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			HostIo.printLine("FAIL: " + label);
		}
	}

	static function assertEqStr(actual:String, expected:String, label:String):Void {
		if (actual == expected) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			HostIo.printLine("FAIL: " + label + " (expected \"" + expected + "\", got \"" + actual + "\")");
		}
	}

	static function assertEqInt(actual:Int, expected:Int, label:String):Void {
		if (actual == expected) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			HostIo.printLine("FAIL: " + label + " (expected " + Std.string(expected) + ", got " + Std.string(actual) + ")");
		}
	}

	static function assertEqBool(actual:Bool, expected:Bool, label:String):Void {
		if (actual == expected) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			HostIo.printLine("FAIL: " + label + " (expected " + Std.string(expected) + ", got " + Std.string(actual) + ")");
		}
	}

	static function testCoreAst():Void {
		var sp:IrSpan = {fileIdx: 3, start: 10, end: 25, line: 4, col: 2};
		var i32Ty:TType<DummyTyExt> = CoreAst.int32Type();
		var f32Ty:TType<DummyTyExt> = CoreAst.floatType(32, FloatRole.FRValue);
		var litExpr:TExpr<DummyStmtExt, DummyExprExt, DummyTyExt> = CoreAst.mkExpr(ELit(TLInt("42", 32, true)), i32Ty, sp);
		assertEqInt(litExpr.span.line, 4, "CoreAst spanned TExpr preserves line");
		assertEqInt(litExpr.span.col, 2, "CoreAst spanned TExpr preserves col");

		var identExpr:TExpr<DummyStmtExt, DummyExprExt, DummyTyExt> = CoreAst.mkExpr(EIdent("x"), i32Ty, sp);
		var blockExpr:TExpr<DummyStmtExt, DummyExprExt, DummyTyExt> = CoreAst.mkExpr(
			EBlockExpr(
				[
					SLocal("x", i32Ty, TMVar, litExpr, sp),
					SAssign(identExpr, TBAdd, litExpr, sp)
				],
				identExpr
			),
			i32Ty,
			sp
		);
		switch (blockExpr.kind) {
			case EBlockExpr(stmts, tail):
				assertEqInt(stmts.length, 2, "CoreAst EBlockExpr has 2 statements");
				assert(tail != null, "CoreAst EBlockExpr has non-null tail");
			case _:
				assert(false, "CoreAst EBlockExpr kind match");
		}

		var p:TParam<DummyTyExt> = {
			name: "a",
			label: null,
			ty: i32Ty,
			isMutable: false,
			isOptional: false,
			isInout: true,
			span: sp
		};
		var lamExprBody:TExpr<DummyStmtExt, DummyExprExt, DummyTyExt> = CoreAst.mkExpr(
			ELambda([p], i32Ty, TLBExpr(identExpr)),
			CoreAst.voidType(),
			sp
		);
		switch (lamExprBody.kind) {
			case ELambda(params, _, body):
				assert(params[0].isInout, "CoreAst TParam preserves isInout");
				switch (body) {
					case TLBExpr(_): assert(true, "CoreAst ELambda TLBExpr");
					case _: assert(false, "CoreAst ELambda expected TLBExpr");
				}
			case _:
				assert(false, "CoreAst ELambda kind match");
		}

		var lamBlockBody:TExpr<DummyStmtExt, DummyExprExt, DummyTyExt> = CoreAst.mkExpr(
			ELambda([p], i32Ty, TLBBlock([SReturn(identExpr, sp)])),
			CoreAst.voidType(),
			sp
		);
		switch (lamBlockBody.kind) {
			case ELambda(_, _, body):
				switch (body) {
					case TLBBlock(bStmts): assertEqInt(bStmts.length, 1, "CoreAst ELambda TLBBlock has 1 stmt");
					case _: assert(false, "CoreAst ELambda expected TLBBlock");
				}
			case _:
				assert(false, "CoreAst ELambda block kind match");
		}

		var tryStmt:TStmt<DummyStmtExt, DummyExprExt, DummyTyExt> = STryCatch(
			[SExpr(litExpr, sp)],
			"err",
			CoreAst.stringType(),
			[SReturn(null, sp)],
			[SExpr(identExpr, sp)],
			sp
		);
		switch (tryStmt) {
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, _):
				assertEqInt(tryBody.length, 1, "CoreAst STryCatch tryBody");
				assertEqStr(errName, "err", "CoreAst STryCatch errName");
				assert(catchType != null, "CoreAst STryCatch catchType");
				assertEqInt(catchBody.length, 1, "CoreAst STryCatch catchBody");
				assert(finallyBody != null && finallyBody.length == 1, "CoreAst STryCatch finallyBody");
			case _:
				assert(false, "CoreAst STryCatch match");
		}

		switch (f32Ty) {
			case TTyFloat(bits, role):
				assertEqInt(bits, 32, "CoreAst TTyFloat bits");
				assert(role == FloatRole.FRValue, "CoreAst TTyFloat role");
			case _:
				assert(false, "CoreAst TTyFloat match");
		}

		var tp:TTypeParam<DummyTyExt> = {
			name: "T",
			bounds: [CoreAst.namedType("std.Eq", "Eq", []), f32Ty]
		};
		assertEqInt(tp.bounds.length, 2, "CoreAst TTypeParam structured bounds count");

		var prog:TProgram<DummyDeclExt, DummyStmtExt, DummyExprExt, DummyTyExt> = {
			target: TTRust,
			files: [],
			entryPoint: "main",
			testEntries: ["Tests.run"],
			packageDeps: [{name: "serde", spec: "1.0", isDevOnly: false}],
			accessGrants: [{moduleName: "app.Core", targetSymbol: "secret", kind: "internal"}],
			externBindings: [{fullName: "ext.Foo", targetSymbol: "nativeFoo", sourceModule: "mod"}]
		};
		assertEqInt(prog.packageDeps.length, 1, "CoreAst TProgram packageDeps");
		assertEqInt(prog.accessGrants.length, 1, "CoreAst TProgram accessGrants");
		assertEqInt(prog.externBindings.length, 1, "CoreAst TProgram externBindings");
	}

	static function testSymbolOwnershipTable():Void {
		var t = new SymbolOwnershipTable();
		// 5-level first-wins priority
		assert(t.registerRuntimeBuiltin("pkg.Shared", "Shared", "Runtime.swift"), "SOT level 1 wins");
		assert(!t.registerStdGuaranteedEntry("pkg.Shared", "Shared", "pkg"), "SOT level 2 loses to level 1");
		assert(!t.registerTestResident("pkg.Shared", "Shared", "pkg"), "SOT level 3 loses to level 1");
		assert(!t.registerUserDecl("pkg.Shared", "Shared", "pkg"), "SOT level 4 loses to level 1");
		assert(!t.registerExtern("pkg.Shared", "Shared", "__extern__", "Shared"), "SOT level 5 loses to level 1");

		assert(t.registerStdGuaranteedEntry("std.UStringFault", "UStringFault", "std.UStringFault"), "SOT level 2 register std.UStringFault");
		assert(t.registerRuntimeBuiltin("UStringFault", "UStringFault", "Runtime.swift"), "SOT level 1 register UStringFault");
		switch (t.shouldEmitExtern("std.UStringFault", "UStringFault", TTSwift)) {
			case EEDSkipOwned(owner):
				switch (owner) {
					case SOStdGuaranteed(m): assertEqStr(m, "std.UStringFault", "SOT F-05 std.UStringFault skipped as SOStdGuaranteed");
					case _: assert(false, "SOT F-05 expected SOStdGuaranteed");
				}
			case _:
				assert(false, "SOT F-05 std.UStringFault must be skipped");
		}
		switch (t.shouldEmitExtern("UStringFault", "UStringFault", TTSwift)) {
			case EEDSkipOwned(owner):
				switch (owner) {
					case SORuntimeBuiltin(f): assertEqStr(f, "Runtime.swift", "SOT F-05/F-06 UStringFault skipped as SORuntimeBuiltin");
					case _: assert(false, "SOT F-05/F-06 expected SORuntimeBuiltin");
				}
			case _:
				assert(false, "SOT F-05/F-06 UStringFault must be skipped");
		}

		// Level 3 test-resident beats Level 4 user
		assert(t.registerTestResident("runtime.TestCore", "TestCore", "runtime.TestCore"), "SOT level 3 register");
		assert(!t.registerUserDecl("runtime.TestCore", "TestCore", "user"), "SOT level 4 loses to level 3");

		// F-04: @:topLevel / @:free resolution
		assert(t.registerTopLevelFunc("math.Helpers.add", "math.Helpers", "add"), "SOT F-04 register top-level func");
		var resolved = t.resolveTopLevelFunc("math.Helpers.add");
		assert(resolved != null && resolved.moduleName == "math.Helpers" && resolved.fnName == "add", "SOT F-04 resolveTopLevelFunc");
		assert(t.isTopLevelFunc("math.Helpers.add"), "SOT F-04 isTopLevelFunc true");
		assert(!t.isTopLevelFunc("math.Helpers.missing"), "SOT F-04 isTopLevelFunc false");

		// Namespace-aware extern collision check
		assert(t.registerUserDecl("other.Error", "Error", "other"), "SOT register other.Error");
		var namespacedTargets:Array<TTarget> = [TTRust, TTTypeScript, TTDart, TTKotlin];
		var ti = 0;
		while (ti < namespacedTargets.length) {
			switch (t.shouldEmitExtern("pkg.Error", "Error", namespacedTargets[ti])) {
				case EEDEmit(sym):
					assertEqStr(sym, "Error", "SOT namespaced target emits pkg.Error");
				case _:
					assert(false, "SOT namespaced target must not suppress pkg.Error");
			}
			ti = ti + 1;
		}
		switch (t.shouldEmitExtern("pkg.Error", "Error", TTSwift)) {
			case EEDEmitQualified(qName, _):
				assertEqStr(qName, "pkg__Error", "SOT Swift flat-namespace emits qualified pkg__Error");
			case _:
				assert(false, "SOT Swift must emit EEDEmitQualified for colliding shortName");
		}
	}

	static function testEmitPlanAndPathResolver():Void {
		// F-07: relativeImport across nested lib/test depths
		var b = new EmitPlanBuilder(TTDart, "/proj/out", "/proj/out/test", true);
		var rLibFoo = b.addModule("lib.Foo", false, "lib/foo.dart");
		var rLibBar = b.addModule("lib.Bar", false, "lib/bar.dart");
		var rSub = b.addModule("lib.sub.Baz", false, "lib/sub/baz.dart");
		var rTestDeep = b.addModule("test.deep.T", true, "test/deep/t.dart");
		var rOtherBar = b.addModule("other.Bar", false, "other/bar.dart");

		assertEqStr(ModulePathResolver.relativeImport(rLibBar, rLibFoo), "./foo.dart", "Path same dir ./foo.dart");
		assertEqStr(ModulePathResolver.relativeImport(rSub, rLibFoo), "../foo.dart", "Path parent dir ../foo.dart");
		assertEqStr(ModulePathResolver.relativeImport(rTestDeep, rLibFoo), "../../lib/foo.dart", "Path deep test to lib ../../lib/foo.dart");
		assertEqStr(ModulePathResolver.relativeImport(rSub, rOtherBar), "../../other/bar.dart", "Path nested to other ../../other/bar.dart");

		// Duplicate module rejection
		var dupThrew = false;
		try {
			b.addModule("lib.Foo", false, "lib/foo2.dart");
		} catch (_:String) {
			dupThrew = true;
		}
		assert(dupThrew, "EmitPlanBuilder rejects duplicate moduleName");

		// Sibling dir ../other/bar
		assertEqStr(ModulePathResolver.relativeFromTo("/proj/lib", "/proj/other/bar.dart"), "../other/bar.dart", "Path sibling dir ../other/bar.dart");

		// Windows drive handling
		var winFrom = ModulePathResolver.canonicalize("C:\\proj\\out", "test\\a.dart");
		var winTo = ModulePathResolver.canonicalize("C:/proj/out", "lib/b.dart");
		assertEqStr(ModulePathResolver.relativeFromTo(ModulePathResolver.dirname(winFrom), winTo), "../lib/b.dart", "Path Windows same drive");
		var crossDriveThrew = false;
		try {
			ModulePathResolver.relativeFromTo("C:/proj/out", "D:/other/b.dart");
		} catch (_:String) {
			crossDriveThrew = true;
		}
		assert(crossDriveThrew, "Path Windows cross-drive throws");

		// F-08: applyTestUnitClosure gated by enableTestPartition
		var deps = [
			{moduleName: "tests.Main", deps: ["support.Helper"]},
			{moduleName: "support.Helper", deps: []}
		];
		var noPart = new EmitPlanBuilder(TTDart, "/proj/out", null, false);
		noPart.addModule("tests.Main", true, "test/main.dart");
		noPart.addModule("support.Helper", false, "lib/helper.dart");
		noPart.applyTestUnitClosure(deps, [], function(m:String):String {
			return "test/support/" + m + ".dart";
		});
		var noPartPlan = noPart.build();
		var noPartHelper = EmitPlanBuilder.routeFor(noPartPlan, "support.Helper");
		assert(noPartHelper != null && !noPartHelper.isTestSupport, "EmitPlan F-08 no-op when enableTestPartition=false");

		var withPart = new EmitPlanBuilder(TTDart, "/proj/out", "/proj/out/test", true);
		withPart.addModule("tests.Main", true, "test/main.dart");
		withPart.addModule("support.Helper", false, "lib/helper.dart");
		withPart.applyTestUnitClosure(deps, [], function(m:String):String {
			return "test/support/" + m + ".dart";
		});
		var withPartPlan = withPart.build();
		var withPartHelper = EmitPlanBuilder.routeFor(withPartPlan, "support.Helper");
		assert(withPartHelper != null && withPartHelper.isTestSupport, "EmitPlan F-08 reclassifies when enableTestPartition=true");
		assert(withPartHelper != null && withPartHelper.outputRelPath == "test/support/support.Helper.dart", "EmitPlan F-08 remaps outputRelPath");
	}

	static function testPrecedenceTable():Void {
		// Rust
		assertEqInt(PrecedenceTable.lookup(TTRust, POCast).prec, 14, "Prec Rust POCast=14");
		assertEqInt(PrecedenceTable.lookup(TTRust, POUnary).prec, 15, "Prec Rust POUnary=15");
		assertEqBool(
			PrecedenceTable.needsParens(
				TTRust,
				PrecedenceTable.lookup(TTRust, POUnary), POUnary,
				PrecedenceTable.lookup(TTRust, POCast), POCast,
				PSOperand, false, false, false, TUNeg, null
			),
			true,
			"Prec Rust -(x as i32)"
		);
		// F-01: Rust closure as callee
		assertEqBool(
			PrecedenceTable.needsParens(
				TTRust,
				PrecedenceTable.lookup(TTRust, POPostfix), POPostfix,
				PrecedenceTable.lookup(TTRust, POClosureOrBlock), POClosureOrBlock,
				PSCallee, true, false, false, null, null
			),
			true,
			"Prec Rust F-01 (|| { ... })()"
		);
		// Rust struct lit in condition
		assertEqBool(
			PrecedenceTable.needsParens(
				TTRust,
				PrecedenceTable.lookup(TTRust, POClosureOrBlock), null,
				PrecedenceTable.lookup(TTRust, POAtomic), POAtomic,
				PSCond, false, true, false, null, null
			),
			true,
			"Prec Rust if (Foo { x: 1 })"
		);
		// Rust non-associative comparison
		assertEqBool(
			PrecedenceTable.needsParens(
				TTRust,
				PrecedenceTable.lookup(TTRust, POCompare), POCompare,
				PrecedenceTable.lookup(TTRust, POCompare), POCompare,
				PSLeft, false, false, false, null, null
			),
			true,
			"Prec Rust a < b non-associative"
		);

		// TypeScript
		assertEqInt(PrecedenceTable.lookup(TTTypeScript, POCast).prec, 8, "Prec TS POCast=8");
		assertEqInt(PrecedenceTable.lookup(TTTypeScript, POAddSub).prec, 13, "Prec TS POAddSub=13");
		assertEqBool(
			PrecedenceTable.needsParens(
				TTTypeScript,
				PrecedenceTable.lookup(TTTypeScript, POAddSub), POAddSub,
				PrecedenceTable.lookup(TTTypeScript, POCast), POCast,
				PSLeft, false, false, false, null, null
			),
			true,
			"Prec TS (a as number) + b"
		);
		// TS5076 both directions
		assertEqBool(
			PrecedenceTable.needsParens(
				TTTypeScript,
				PrecedenceTable.lookup(TTTypeScript, PONullCoalesce), PONullCoalesce,
				PrecedenceTable.lookup(TTTypeScript, POBoolAnd), POBoolAnd,
				PSLeft, false, false, false, null, null
			),
			true,
			"Prec TS TS5076 ?? parent with && child"
		);
		assertEqBool(
			PrecedenceTable.needsParens(
				TTTypeScript,
				PrecedenceTable.lookup(TTTypeScript, POBoolOr), POBoolOr,
				PrecedenceTable.lookup(TTTypeScript, PONullCoalesce), PONullCoalesce,
				PSRight, false, false, false, null, null
			),
			true,
			"Prec TS TS5076 || parent with ?? child"
		);
		// TS lambda body object literal
		assertEqBool(
			PrecedenceTable.needsParens(
				TTTypeScript,
				PrecedenceTable.lookup(TTTypeScript, POClosureOrBlock), null,
				PrecedenceTable.lookup(TTTypeScript, POAtomic), POAtomic,
				PSLambdaBody, false, false, true, null, null
			),
			true,
			"Prec TS () => ({ a: 1 })"
		);

		// Dart
		assertEqInt(PrecedenceTable.lookup(TTDart, POCast).prec, 8, "Prec Dart POCast=8");
		assertEqBool(
			PrecedenceTable.needsParens(
				TTDart,
				PrecedenceTable.lookup(TTDart, POAddSub), POAddSub,
				PrecedenceTable.lookup(TTDart, POCast), POCast,
				PSLeft, false, false, false, null, null
			),
			true,
			"Prec Dart (a as int) + b"
		);
		assertEqBool(
			PrecedenceTable.needsParens(
				TTDart,
				PrecedenceTable.lookup(TTDart, PONullCoalesce), PONullCoalesce,
				PrecedenceTable.lookup(TTDart, PONullCoalesce), PONullCoalesce,
				PSRight, false, false, false, null, null
			),
			true,
			"Prec Dart ?? ALeft: a ?? (b ?? c)"
		);
		assertEqBool(
			PrecedenceTable.needsParens(
				TTDart,
				PrecedenceTable.lookup(TTDart, PONullCoalesce), PONullCoalesce,
				PrecedenceTable.lookup(TTDart, PONullCoalesce), PONullCoalesce,
				PSLeft, false, false, false, null, null
			),
			false,
			"Prec Dart ?? ALeft: (a ?? b) ?? c needs no parens"
		);

		// Kotlin
		assertEqBool(
			PrecedenceTable.needsParens(
				TTKotlin,
				PrecedenceTable.lookup(TTKotlin, POBitOr), POBitOr,
				PrecedenceTable.lookup(TTKotlin, POBitAnd), POBitAnd,
				PSRight, false, false, false, null, null
			),
			true,
			"Prec Kotlin a or (b and c)"
		);
		assertEqBool(
			PrecedenceTable.needsParens(
				TTKotlin,
				PrecedenceTable.lookup(TTKotlin, POAddSub), POAddSub,
				PrecedenceTable.lookup(TTKotlin, PONullCoalesce), PONullCoalesce,
				PSRight, false, false, false, null, null
			),
			true,
			"Prec Kotlin a + (b ?: 0)"
		);
		assert(PrecedenceTable.lookup(TTKotlin, POCompare).prec > PrecedenceTable.lookup(TTKotlin, POEquality).prec, "Prec Kotlin Compare(8) > Equality(7)");
		assert(PrecedenceTable.lookup(TTKotlin, POCast).prec > PrecedenceTable.lookup(TTKotlin, POMulDivMod).prec, "Prec Kotlin Cast(15) > Mul(14)");

		// Swift
		assertEqBool(
			PrecedenceTable.needsParens(
				TTSwift,
				PrecedenceTable.lookup(TTSwift, POShift), POShift,
				PrecedenceTable.lookup(TTSwift, POAddSub), POAddSub,
				PSLeft, false, false, false, null, null
			),
			true,
			"Prec Swift (a + b) << 1"
		);
		assertEqInt(PrecedenceTable.lookup(TTSwift, POBitAnd).prec, 14, "Prec Swift BitAnd=14");
		assertEqInt(PrecedenceTable.lookup(TTSwift, POAddSub).prec, 13, "Prec Swift AddSub=13");
		assertEqInt(PrecedenceTable.lookup(TTSwift, PONullCoalesce).prec, 10, "Prec Swift ??=10");
		assert(PrecedenceTable.lookup(TTSwift, PONullCoalesce).assoc == ARight, "Prec Swift ?? ARight");
		assertEqInt(PrecedenceTable.lookup(TTSwift, POEquality).prec, 7, "Prec Swift Equality=7");
		assertEqInt(PrecedenceTable.lookup(TTSwift, POCast).prec, 11, "Prec Swift Cast=11");
		assertEqInt(PrecedenceTable.lookup(TTSwift, POTypeCheck).prec, 11, "Prec Swift TypeCheck=11");

		// Cross-target unary token-merging hazard
		assertEqBool(
			PrecedenceTable.needsParens(
				TTRust,
				PrecedenceTable.lookup(TTRust, POUnary), POUnary,
				PrecedenceTable.lookup(TTRust, POUnary), POUnary,
				PSOperand, false, false, false, TUNeg, TUNeg
			),
			true,
			"Prec unary -(-x) hazard"
		);
		assertEqBool(
			PrecedenceTable.needsParens(
				TTTypeScript,
				PrecedenceTable.lookup(TTTypeScript, POUnary), POUnary,
				PrecedenceTable.lookup(TTTypeScript, POUnary), POUnary,
				PSOperand, false, false, false, TUPlus, TUPlus
			),
			true,
			"Prec unary +(+x) hazard"
		);
	}

	static function testSourceWriter():Void {
		var w = new SourceWriter("  ");
		w.writeln("fn main() {");
		w.withIndent(function():Void {
			w.writeIndentedLines("let a = 1;\n   \nlet b = 2;\n");
		});
		w.writeln("}");
		assertEqStr(w.finish(), "fn main() {\n  let a = 1;\n\n  let b = 2;\n}\n", "SourceWriter indent and blank-line trimming");

		w.requireHelper("zebra");
		w.requireHelper("alpha");
		w.requireHelper("zebra");
		var helpers = w.sortedHelpers();
		assertEqInt(helpers.length, 2, "SourceWriter sortedHelpers deduplicated");
		assertEqStr(helpers[0], "alpha", "SourceWriter sortedHelpers[0]");
		assertEqStr(helpers[1], "zebra", "SourceWriter sortedHelpers[1]");

		w.requireImport({
			kind: TIKNamed([{name: "B", alias: null}, {name: "A", alias: null}]),
			canonicalPath: "./mod",
			sortKey: "mod",
			isTestOnly: false
		});
		w.requireImport({
			kind: TIKNamed([{name: "C", alias: null}, {name: "A", alias: null}]),
			canonicalPath: "./mod",
			sortKey: "mod",
			isTestOnly: false
		});
		w.requireImport({
			kind: TIKTypeOnly([{name: "T2", alias: null}]),
			canonicalPath: "./types",
			sortKey: "types",
			isTestOnly: false
		});
		w.requireImport({
			kind: TIKTypeOnly([{name: "T1", alias: null}]),
			canonicalPath: "./types",
			sortKey: "types",
			isTestOnly: false
		});
		var imps = w.sortedImports();
		assertEqInt(imps.length, 2, "SourceWriter merges TIKNamed and TIKTypeOnly per canonicalPath");
		switch (imps[0].kind) {
			case TIKNamed(names):
				assertEqInt(names.length, 3, "SourceWriter merged TIKNamed has 3 unique items");
				assertEqStr(names[0].name, "A", "SourceWriter TIKNamed[0]=A");
				assertEqStr(names[1].name, "B", "SourceWriter TIKNamed[1]=B");
				assertEqStr(names[2].name, "C", "SourceWriter TIKNamed[2]=C");
			case _:
				assert(false, "SourceWriter imps[0] expected TIKNamed");
		}
		switch (imps[1].kind) {
			case TIKTypeOnly(names):
				assertEqInt(names.length, 2, "SourceWriter merged TIKTypeOnly has 2 unique items");
				assertEqStr(names[0].name, "T1", "SourceWriter TIKTypeOnly[0]=T1");
				assertEqStr(names[1].name, "T2", "SourceWriter TIKTypeOnly[1]=T2");
			case _:
				assert(false, "SourceWriter imps[1] expected TIKTypeOnly");
		}
	}

	static function testTestLoweringPass():Void {
		// F-09: ok and all TTestAssertKind classifications
		assert(TestLoweringPass.classifyAssertMethod("ok") == TAOk, "TestLowering ok -> TAOk");
		assert(TestLoweringPass.classifyAssertMethod("assert") == TAAssert, "TestLowering assert -> TAAssert");
		assert(TestLoweringPass.classifyAssertMethod("equals") == TAEquals, "TestLowering equals -> TAEquals");
		assert(TestLoweringPass.classifyAssertMethod("equalsBool") == TAEqualsBool, "TestLowering equalsBool -> TAEqualsBool");
		assert(TestLoweringPass.classifyAssertMethod("equalsInt") == TAEqualsInt, "TestLowering equalsInt -> TAEqualsInt");
		assert(TestLoweringPass.classifyAssertMethod("equalsFloat") == TAEqualsFloat, "TestLowering equalsFloat -> TAEqualsFloat");
		assert(TestLoweringPass.classifyAssertMethod("equalsFloatTolerance") == TAEqualsFloatTolerance, "TestLowering equalsFloatTolerance -> TAEqualsFloatTolerance");
		assert(TestLoweringPass.classifyAssertMethod("equalsString") == TAEqualsString, "TestLowering equalsString -> TAEqualsString");
		assert(TestLoweringPass.classifyAssertMethod("notEquals") == TANotEquals, "TestLowering notEquals -> TANotEquals");
		assert(TestLoweringPass.classifyAssertMethod("expectErr") == TAExpectErr, "TestLowering expectErr -> TAExpectErr");
		assert(TestLoweringPass.classifyAssertMethod("fail") == TAFail, "TestLowering fail -> TAFail");
		assert(TestLoweringPass.classifyAssertMethod("run") == TARun, "TestLowering run -> TARun");
		assert(TestLoweringPass.classifyAssertMethod("reportFailure") == TAReportFailure, "TestLowering reportFailure -> TAReportFailure");
		assert(TestLoweringPass.classifyAssertMethod("unknownHelper") == null, "TestLowering unknown -> null");

		// F-10: classifyTestClassMember
		switch (TestLoweringPass.classifyTestClassMember(true, false, true, true)) {
			case TMRTestCase(retRes): assertEqBool(retRes, true, "TestLowering @:test returnsResult=true");
			case _: assert(false, "TestLowering expected TMRTestCase");
		}
		assert(TestLoweringPass.classifyTestClassMember(false, true, true, false) == TMRStaticHelper, "TestLowering static helper");
		assert(TestLoweringPass.classifyTestClassMember(false, false, false, false) == TMRPrivateHelper, "TestLowering private helper");
		switch (TestLoweringPass.classifyTestClassMember(false, false, true, false)) {
			case TMRInvalidPublicMember(reason): assert(reason.length > 0, "TestLowering invalid public non-static member");
			case _: assert(false, "TestLowering expected TMRInvalidPublicMember");
		}
	}

	static function testIntLitNormPass():Void {
		// F-03: signed 32-bit two's-complement wrapping
		assertLitInt(IntLitNormPass.normalizeIntLit("2147483648", 32, true), "-2147483648", 32, true, "IntLitNorm i32 2147483648 -> -2147483648");
		assertLitInt(IntLitNormPass.normalizeIntLit("4294967295", 32, true), "-1", 32, true, "IntLitNorm i32 4294967295 -> -1");
		assertLitInt(IntLitNormPass.normalizeIntLit("2147483647", 32, true), "2147483647", 32, true, "IntLitNorm i32 2147483647 -> 2147483647");

		// Unsigned u32 and i64/u64 preservation
		assertLitInt(IntLitNormPass.normalizeIntLit("4294967295", 32, false), "4294967295", 32, false, "IntLitNorm u32 preserves 4294967295");
		assertLitInt(IntLitNormPass.normalizeIntLit("9223372036854775807", 64, true), "9223372036854775807", 64, true, "IntLitNorm i64 preserves max");
		assertLitInt(IntLitNormPass.normalizeIntLit("18446744073709551615", 64, false), "18446744073709551615", 64, false, "IntLitNorm u64 preserves max");

		// normalizeFloatLit
		assertLitFloat(IntLitNormPass.normalizeFloatLit("-0.0", 64), "-0.0", 64, "FloatLitNorm -0.0");
		assertLitFloat(IntLitNormPass.normalizeFloatLit("NaN", 32), "NaN", 32, "FloatLitNorm NaN");
		assertLitFloat(IntLitNormPass.normalizeFloatLit("Infinity", 64), "Infinity", 64, "FloatLitNorm Infinity");
		assertLitFloat(IntLitNormPass.normalizeFloatLit("-Infinity", 64), "-Infinity", 64, "FloatLitNorm -Infinity");
		assertLitFloat(IntLitNormPass.normalizeFloatLit("1", 64), "1.0", 64, "FloatLitNorm 1 -> 1.0");
	}

	static function assertLitInt(lit:TLit, expectedVal:String, expectedBits:Int, expectedSigned:Bool, label:String):Void {
		switch (lit) {
			case TLInt(v, b, s):
				assert(v == expectedVal && b == expectedBits && s == expectedSigned, label + " (got " + v + ")");
			case _:
				assert(false, label + " (expected TLInt)");
		}
	}

	static function assertLitFloat(lit:TLit, expectedText:String, expectedBits:Int, label:String):Void {
		switch (lit) {
			case TLFloat(t, b):
				assert(t == expectedText && b == expectedBits, label + " (got " + t + ")");
			case _:
				assert(false, label + " (expected TLFloat)");
		}
	}
}

package typer;

import bir.BirCodec;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrTypeDecl;
import bir.IrModule.IrProgram;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import haxe.io.Bytes;
import std.HashMap;
import std.Result;
import typer.Ast.FileAst;
import typer.Ast.TypeDecl;
import typer.BirEmitter.BirEmitOptions;
import typer.BirVerify.BirSummary;
import typer.LowerToBir;
import typer.Source.DiagCode;
import typer.Source.Diagnostic;
import typer.Source.LineIndex;
import typer.Token.Token;
import typer.Token.TokenKind;
import typer.TypedAst.TypedClassDecl;
import typer.TypedAst.TypedEnumDecl;
import typer.TypedAst.TypedExpr;
import typer.TypedAst.TypedExprKind;
import typer.TypedAst.TypedFieldKind;
import typer.TypedAst.TypedModule;
import typer.TypedAst.TypedProgram;
import typer.TypedAst.TypedTypeDecl;
import typer.Types.Ty;
import typer.Types.TyUtil;
import typer.Types.TypeParamInfo;

/**
 * Pure Boring self-contained unit and integration test suite for packages/typer.
 * Covers Preprocessor, Lexer, Parser, Unifier, Typer, PatternChecker, Validator,
 * and BirEmitter/BirVerify (positive round-trip + negative corruption tests).
 */
class TyperTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		passed = 0;
		failed = 0;

		testPreprocessor();
		testLexer();
		testParser();
		testUnifier();
		testUnifierCommonTypeMismatchReturnsError();
		testTyperAndPatternChecker();
		testBuiltinMacrosAndDataClassToString();
		testForIntervalInlineAndMacroSignatures();
		testCoreResultSeedAndEnumCtorExpectedType();
		testArrayForLoweringNullGuardBuiltinsAndGetters();
		testAbstractOpInliningAndReadOnlyArrayLoop();
		testNestedPatternsInterfaceGettersMapInlineCtorVoidAndBlockLambda();
		testStdShadowInt64ExceptionGettersAndAbstractThis();
		testParityAuditFixes();
		testValidator();
		testRecordMemberSingletonAndResultPropagate();
		testModuleLoaderFileDedup();
		testAstValidatorPass1();
		testBirRoundTripAndCorruption();
		testLowerToBirRoundTrip();
		testLowerToBirUnqualifiedEnumCtorsAndTrace();
		testGuardedAndTupleSwitchLowering();
		testAbstractCtorInModuleLowering();
		testDataTablesBuildLowering();
		testUnicodePropertyTablesBuildLowering();
		testHyphenationTablesBuildLowering();
		testParagraphRequestFieldsMacroBuildLowering();
		testStaticFlagAndMathNotShadowedByEnumCtor();
		testUsingExtModuleFieldsAndAbstractInline();
		testSortedMapBuilderQueries();
		testRuntimeSortedTableAndNullEq();
		testEnumDefaultArgsAndValueTypeStaticAccess();
		testOversizedIntLiteralAsFloat();
		testNullableDataClassCopyPreservesOverrides();
		testStringLiteralCodePropertyFoldsToInt();
		testRefConditionNormalizesToNotNull();
		testStdTestExpectErrAndEqualsFloat();
		testDiscardedUnifyDiagnostics();
		testForwardGenericTypedefInstantiation();
		testReadOnlyArrayTernaryAndPropagate();
		testOptionalParamMetadataInBir();
		testOptionalArgSkipExactPositions();
		testNullToNonNullDowncastLowering();
		testEnumEqAndCommonInterfaceArray();
		testMacroMethodsOmittedFromBir();

		printLine("TyperTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			std.Process.exit(1);
		}
	}

	static function printLine(msg:String):Void {
		std.Console.log(msg);
	}

	static function assertTrue(cond:Bool, label:String):Void {
		if (cond) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			printLine("FAIL: " + label);
		}
	}

	static function assertEqInt(actual:Int, expected:Int, label:String):Void {
		if (actual == expected) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			printLine("FAIL: " + label + " (expected=" + Std.string(expected) + " actual=" + Std.string(actual) + ")");
		}
	}

	static function assertEqStr(actual:String, expected:String, label:String):Void {
		if (actual == expected) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			printLine("FAIL: " + label + " (expected='" + expected + "' actual='" + actual + "')");
		}
	}

	static function parseSource(src:String, filePath:String, defines:HashMap<String, String>, diags:Array<Diagnostic>):FileAst {
		var li = new LineIndex(0, filePath, src);
		var pp = Preprocessor.process(src, defines, li, diags);
		var li2 = new LineIndex(0, filePath, pp);
		var toks = Lexer.tokenize(pp, li2, diags);
		return Parser.parseFile(toks, li2, diags);
	}

	static function countRule(diags:Array<Diagnostic>, code:String):Int {
		var n = 0;
		var i = 0;
		while (i < diags.length) {
			switch (diags[i].code) {
				case DCBoringRule(rule):
					if (rule == code) n = n + 1;
				case DCLexUnexpectedChar, DCLexUnterminatedString, DCLexUnterminatedComment,
					DCLexInvalidEscape, DCLexInvalidNumber, DCPreprocMalformed, DCPreprocUnclosed,
					DCParseUnexpectedToken, DCParseExpected, DCParseInvalidPattern, DCParseInvalidMetadata,
					DCModNotFound, DCModDuplicateType, DCModCycle, DCNameUnresolved, DCNameDuplicate, DCNameAmbiguous,
					DCTyMismatch, DCTyOccursCheck, DCTyArityMismatch, DCTyMissingField, DCTyInvalidAccess,
					DCTyNotCallable, DCTyNotIndexable, DCTyInvalidCast, DCTyInvalidOverride, DCTyMissingReturn, DCTyCannotInfer,
					DCPatNonExhaustive, DCPatUnreachable, DCPatInvalidBind, DCEmitFailure:
			}
			i = i + 1;
		}
		return n;
	}

	static function countNewlines(s:String):Int {
		var n = 0;
		var i = 0;
		while (i < s.length) {
			if (s.charCodeAt(i) == 10) {
				n = n + 1;
			}
			i = i + 1;
		}
		return n;
	}

	static function testPreprocessor():Void {
		var defs = new HashMap<String, String>();
		defs.set("foo", "1");
		defs.set("ver", "2");

		// Basic #if / #elseif / #else / #end + line count preservation
		var src1 = "var a = 1;\n#if bar\nvar b = 2;\n#elseif (foo && !baz)\nvar c = 3;\n#else\nvar d = 4;\n#end\nvar e = 5;";
		var diags1:Array<Diagnostic> = [];
		var out1 = Preprocessor.process(src1, defs, new LineIndex(0, "t1.hx", src1), diags1);
		assertEqInt(diags1.length, 0, "pp basic no diags");
		assertTrue(out1.indexOf("var c = 3;") >= 0, "pp elseif branch kept");
		assertTrue(out1.indexOf("var b = 2;") < 0, "pp false if branch stripped");
		assertTrue(out1.indexOf("var d = 4;") < 0, "pp else branch stripped");
		assertEqInt(countNewlines(out1), countNewlines(src1), "pp preserves line count");

		// Nested directives + inline mid-line #if
		var src2 = "#if foo\nvar x = #if bar 10 #else 20 #end;\n#end";
		var diags2:Array<Diagnostic> = [];
		var out2 = Preprocessor.process(src2, defs, new LineIndex(0, "t2.hx", src2), diags2);
		assertEqInt(diags2.length, 0, "pp inline nested no diags");
		assertTrue(out2.indexOf("20") >= 0, "pp inline else kept");
		assertTrue(out2.indexOf("10") < 0, "pp inline false stripped");
		assertEqInt(countNewlines(out2), countNewlines(src2), "pp inline preserves line count");

		// Cross default defines must not enable js unless -D js is explicitly passed
		var crossDefs = new HashMap<String, String>();
		crossDefs.set("haxe_ver", "4.307");
		crossDefs.set("haxe4", "1");
		crossDefs.set("haxe3", "1");
		crossDefs.set("utf16", "1");
		var jsSrc = "#if js\nvar host = \"js\";\n#else\nvar host = \"cross\";\n#end";
		var diagsJsOff:Array<Diagnostic> = [];
		var outJsOff = Preprocessor.process(jsSrc, crossDefs, new LineIndex(0, "t3.hx", jsSrc), diagsJsOff);
		assertEqInt(diagsJsOff.length, 0, "pp js off no diags");
		assertTrue(outJsOff.indexOf("\"cross\"") >= 0, "pp js inactive by default");
		assertTrue(outJsOff.indexOf("\"js\"") < 0, "pp js branch stripped by default");

		crossDefs.set("js", "1");
		var diagsJsOn:Array<Diagnostic> = [];
		var outJsOn = Preprocessor.process(jsSrc, crossDefs, new LineIndex(0, "t4.hx", jsSrc), diagsJsOn);
		assertEqInt(diagsJsOn.length, 0, "pp js on no diags");
		assertTrue(outJsOn.indexOf("\"js\"") >= 0, "pp js active when defined");
		assertTrue(outJsOn.indexOf("\"cross\"") < 0, "pp cross branch stripped when js defined");

		// Hyphenated -D keys normalize to underscores for #if conditions
		var hyphenDefs = new HashMap<String, String>();
		Preprocessor.setDefine(hyphenDefs, "foo-bar", "1");
		var hyphenSrc = "#if foo_bar\nvar h = \"yes\";\n#else\nvar h = \"no\";\n#end";
		var diagsHyphen:Array<Diagnostic> = [];
		var outHyphen = Preprocessor.process(hyphenSrc, hyphenDefs, new LineIndex(0, "t5.hx", hyphenSrc), diagsHyphen);
		assertEqInt(diagsHyphen.length, 0, "pp hyphen define no diags");
		assertTrue(outHyphen.indexOf("\"yes\"") >= 0, "pp foo-bar satisfies #if foo_bar");
		assertTrue(outHyphen.indexOf("\"no\"") < 0, "pp foo-bar strips #else branch");

		var hyphenExprSrc = "#if foo-bar\nvar h = \"raw\";\n#else\nvar h = \"miss\";\n#end";
		var diagsHyphenExpr:Array<Diagnostic> = [];
		var outHyphenExpr = Preprocessor.process(hyphenExprSrc, hyphenDefs, new LineIndex(0, "t6.hx", hyphenExprSrc), diagsHyphenExpr);
		assertEqInt(diagsHyphenExpr.length, 0, "pp hyphen expr no diags");
		assertTrue(outHyphenExpr.indexOf("\"raw\"") >= 0, "pp foo-bar satisfies #if foo-bar");
		assertTrue(outHyphenExpr.indexOf("\"miss\"") < 0, "pp hyphen expr strips #else branch");

		var underDefs = new HashMap<String, String>();
		Preprocessor.setDefine(underDefs, "alpha_beta", "1");
		var underExprSrc = "#if alpha-beta\nvar u = \"norm\";\n#else\nvar u = \"miss\";\n#end";
		var diagsUnder:Array<Diagnostic> = [];
		var outUnder = Preprocessor.process(underExprSrc, underDefs, new LineIndex(0, "t7.hx", underExprSrc), diagsUnder);
		assertEqInt(diagsUnder.length, 0, "pp underscore-to-hyphen no diags");
		assertTrue(outUnder.indexOf("\"norm\"") >= 0, "pp alpha_beta satisfies #if alpha-beta");
		assertTrue(outUnder.indexOf("\"miss\"") < 0, "pp underscore-to-hyphen strips #else branch");
	}

	static function testLexer():Void {
		var src = "var s = \"hi\"; var t = 'a=$a b=${b + 1}'; var h = 0x1F; var f = 3.14; var d = 1.; var r = ~/abc/i; @:dataClass x?.y ?? z;";
		var diags:Array<Diagnostic> = [];
		var li = new LineIndex(0, "lex.hx", src);
		var toks = Lexer.tokenize(src, li, diags);
		assertEqInt(diags.length, 0, "lexer no diags");
		assertTrue(toks.length > 15, "lexer produces token stream");

		var sawInterp = false;
		var sawHex = false;
		var sawFloat = false;
		var sawRegex = false;
		var sawMeta = false;
		var sawNullCoalesce = false;
		var i = 0;
		while (i < toks.length) {
			var k = toks[i].kind;
			switch (k) {
				case TKAt, TKAtColon: sawMeta = true;
				case TKNullCoalesce: sawNullCoalesce = true;
				case TKInterpString(_): sawInterp = true;
				case TKInt(raw, _): if (raw == "0x1F") sawHex = true;
				case TKFloat(_): sawFloat = true;
				case TKRegex(_, _): sawRegex = true;
				case TKIdent(_), TKString(_, _), TKDot, TKComma, TKSemicolon, TKColon,
					TKQuestion, TKQDot, TKArrow, TKFatArrow, TKLBrace, TKRBrace, TKLParen, TKRParen,
					TKLBracket, TKRBracket, TKPlus, TKMinus, TKStar, TKSlash, TKPercent,
					TKAmp, TKPipe, TKCaret, TKTilde, TKBang, TKEq, TKEqEq, TKBangEq, TKLt,
					TKLtEq, TKGt, TKGtEq, TKAnd, TKOr, TKShl, TKShr, TKUShr, TKPlusPlus,
					TKMinusMinus, TKInterval, TKPlusEq, TKMinusEq, TKStarEq, TKSlashEq,
					TKPercentEq, TKAmpEq, TKPipeEq, TKCaretEq, TKShlEq, TKShrEq, TKUShrEq,
					TKNullCoalEq,
					TKPackage, TKImport, TKUsing, TKClass, TKInterface, TKEnum,
					TKAbstract, TKTypedef, TKExtends, TKImplements, TKPublic,
					TKPrivate, TKStatic, TKInline, TKOverride, TKFinal,
					TKFunction, TKVar, TKExtern, TKDynamic, TKMacro, TKOverload,
					TKOperator, TKFrom, TKTo, TKNew, TKThis, TKSuper, TKNull,
					TKTrue, TKFalse, TKIf, TKElse, TKSwitch, TKCase, TKDefault,
					TKFor, TKIn, TKWhile, TKDo, TKBreak, TKContinue, TKReturn,
					TKTry, TKCatch, TKThrow, TKCast, TKUntyped, TKDollar,
					TKEof:
			}
			i = i + 1;
		}
		assertTrue(sawInterp, "lexer saw interpolated string");
		assertTrue(sawHex, "lexer saw hex literal");
		assertTrue(sawFloat, "lexer saw float literal");
		assertTrue(sawRegex, "lexer saw regex literal");
		assertTrue(sawMeta, "lexer saw metadata @");
		assertTrue(sawNullCoalesce, "lexer saw ?? operator");
	}

	static function testParser():Void {
		var src = "package demo;\n"
			+ "@:dataClass class Point<T> {\n"
			+ "\tpublic final x:Int;\n"
			+ "\tpublic function new(x:Int) { this.x = x; }\n"
			+ "\tpublic function run(f:(Int) -> Int):Int {\n"
			+ "\t\ttry {\n"
			+ "\t\t\treturn switch (x) {\n"
			+ "\t\t\t\tcase v if (v > 0): f(v);\n"
			+ "\t\t\t\tcase _: 0;\n"
			+ "\t\t\t};\n"
			+ "\t\t} catch (e:String) {\n"
			+ "\t\t\treturn -1;\n"
			+ "\t\t}\n"
			+ "\t}\n"
			+ "}\n"
			+ "interface IRun { function go():Void; }\n"
			+ "enum Color { Red; Rgb(r:Int, g:Int, b:Int); }\n"
			+ "enum abstract Mode(Int) { var A = 1; var B = 2; }\n"
			+ "typedef Named = { name:String } & { id:Int };\n";
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "demo/All.hx", new HashMap<String, String>(), diags);
		assertEqInt(diags.length, 0, "parser complex file no diags");
		assertEqInt(ast.decls.length, 5, "parser found all 5 decls");
	}

	static function testUnifier():Void {
		var scope = new Scope();
		var u = new Unifier(scope);

		// Union-Find path compression / chaining
		var m1 = scope.allocMono();
		var m2 = scope.allocMono();
		var m3 = scope.allocMono();
		assertTrue(u.unify(m1, m2), "unify m1 m2");
		assertTrue(u.unify(m2, m3), "unify m2 m3");
		assertTrue(u.unify(m3, Ty.TyInt), "unify m3 Int");
		assertEqStr(TyUtil.formatCanonical(TyUtil.followMono(m1)), "Int", "mono chain resolves to Int");

		// Occurs check rejects self-referential mono
		var rec = scope.allocMono();
		var listOfRec = Ty.TyClass("Array", [rec]);
		assertTrue(!u.unify(rec, listOfRec), "occurs check rejects recursive mono");

		// Int <-> Float numeric promotion (symmetric in Unifier)
		assertTrue(u.unify(Ty.TyFloat, Ty.TyInt), "Int widens to Float");
		assertTrue(!u.unify(Ty.TyInt, Ty.TyString), "Int does not unify with String");

		// Null<T>
		assertTrue(u.unify(Ty.TyNull(Ty.TyString), Ty.TyString), "T unifies with Null<T>");
		assertEqStr(TyUtil.formatCanonical(Unifier.unwrapNull(Ty.TyNull(Ty.TyInt))), "Int", "unwrapNull");

		// Generic instantiation
		var tp:TypeParamInfo = {name: "T", ownerId: scope.allocOwnerId(), constraints: []};
		var fnTy = Ty.TyFn([{name: "x", ty: Ty.TyParam(tp), isOptional: false}], Ty.TyParam(tp));
		var instTy = u.instantiate(fnTy, [tp]);
		switch (instTy) {
			case TyFn(args, ret):
				assertTrue(u.unify(args[0].ty, Ty.TyFloat), "instantiated arg unifies with Float");
				assertEqStr(TyUtil.formatCanonical(TyUtil.followMono(ret)), "Float", "instantiated ret follows arg");
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				assertTrue(false, "instantiated fn is TyFn");
		}
	}

	static function testTyperAndPatternChecker():Void {
		var src = "package t;\n"
			+ "@:dataClass class Pair {\n"
			+ "\tpublic final a:Int;\n"
			+ "\tpublic final b:String;\n"
			+ "\tpublic function new(a:Int, b:String) { this.a = a; this.b = b; }\n"
			+ "}\n"
			+ "@:valueType abstract Meters(Float) {\n"
			+ "\tpublic inline function new(v:Float) { this = v; }\n"
			+ "\tpublic inline function doubled():Float { return this * 2.0; }\n"
			+ "}\n"
			+ "enum Tok { Num(n:Int); Eof; }\n"
			+ "class Util {\n"
			+ "\tpublic static function id<T>(x:T):T { return x; }\n"
			+ "\tpublic static function check():Float {\n"
			+ "\t\tvar arr:Array<Int> = [];\n"
			+ "\t\tvar n:Null<String> = null;\n"
			+ "\t\tvar r = id(1.5);\n"
			+ "\t\treturn r;\n"
			+ "\t}\n"
			+ "\tpublic static function eval(t:Tok):Int {\n"
			+ "\t\treturn switch (t) {\n"
			+ "\t\t\tcase Num(n): n;\n"
			+ "\t\t\tcase Eof: 0;\n"
			+ "\t\t};\n"
			+ "\t}\n"
			+ "}\n";
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "t/Sample.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		assertEqInt(prog.modules.length, 1, "typer emits 1 module");

		var sawImpl = false;
		var sawCheckRetFloat = false;
		var tokEnum:Null<TypedEnumDecl> = null;
		var mod = prog.modules[0];
		var ti = 0;
		while (ti < mod.types.length) {
			switch (mod.types[ti]) {
				case TTDClass(c):
					if (c.name == "Util") {
						var fi = 0;
						while (fi < c.statics.length) {
							if (c.statics[fi].name == "check") {
								switch (TyUtil.followMono(c.statics[fi].ty)) {
									case TyFn(_, ret):
										sawCheckRetFloat = TyUtil.formatCanonical(TyUtil.followMono(ret)) == "Float";
									case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
										TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
										TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
										TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
								}
							}
							fi = fi + 1;
						}
					}
					if (c.name == "Meters_Impl_") sawImpl = true;
				case TTDEnum(e):
					if (e.name == "Tok") tokEnum = e;
				case TTDInterface(_), TTDTypedef(_), TTDAbstract(_):
			}
			ti = ti + 1;
		}
		assertTrue(sawCheckRetFloat, "typer generic call check() returns Float");
		assertTrue(tokEnum != null, "typer registered enum Tok");
		if (tokEnum != null) {
			var fullMap = new HashMap<String, Bool>();
			fullMap.set("Num", true);
			fullMap.set("Eof", true);
			var fullDiags:Array<Diagnostic> = [];
			PatternChecker.checkExhaustiveness(tokEnum, fullMap, false, tokEnum.span, fullDiags);
			assertEqInt(fullDiags.length, 0, "PatternChecker exhaustive enum has 0 missing");
			var partialMap = new HashMap<String, Bool>();
			partialMap.set("Num", true);
			var partialDiags:Array<Diagnostic> = [];
			PatternChecker.checkExhaustiveness(tokEnum, partialMap, false, tokEnum.span, partialDiags);
			assertEqInt(partialDiags.length, 1, "PatternChecker missing Eof detected");
		}
		assertTrue(sawImpl || mod.types.length >= 4, "typer registered abstract and classes");
	}

	static function testCoreResultSeedAndEnumCtorExpectedType():Void {
		var src = [
			"package t;",
			"import std.Result;",
			"class ResultParitySample {",
			"  public static function make(x:Int, maybeErr:Null<String>):Result<Int, String> {",
			"    if (x < 0) {",
			"      return Err(maybeErr == null ? \"neg\" : maybeErr);",
			"    }",
			"    return Ok(x);",
			"  }",
			"  public static function pick(r:Result<Int, String>):Int {",
			"    var out = 0;",
			"    switch (r) {",
			"      case Ok(v): out = v;",
			"      case Err(e): out = e.length;",
			"    }",
			"    return out;",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "t/ResultParitySample.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var cls = findClass(prog, "t.ResultParitySample");
		assertTrue(cls != null, "result seed test finds t.ResultParitySample");
		if (cls == null) {
			return;
		}
		var makeBody = findStaticMethodBody(cls, "make");
		assertTrue(makeBody != null, "result seed test finds make body");
		if (makeBody != null) {
			var json = CanonDump.dumpProgram(prog, ["t"]);
			assertTrue(json.indexOf("\"std.Result<Int, Null<String>>\"") == -1, "Err ternary does not widen to Null<String>");
			assertTrue(json.indexOf("\"switchSubjectTypes\":[\"Int\"]") >= 0, "switch on std.Result wraps subject in TEnumIndex (Int)");
		}
	}

	static function testValidator():Void {
		// Clean code -> 0 violations
		var cleanSrc = "package v;\n"
			+ "enum E { A; B; }\n"
			+ "class Good {\n"
			+ "\tpublic static function f(e:E, xs:Array<Int>):Int {\n"
			+ "\t\tvar s = 0;\n"
			+ "\t\tvar i = 0;\n"
			+ "\t\twhile (i < xs.length) { s = s + xs[i]; i = i + 1; }\n"
			+ "\t\treturn switch (e) { case A: s; case B: 0; };\n"
			+ "\t}\n"
			+ "}\n";
		var cDiags:Array<Diagnostic> = [];
		var cAst = parseSource(cleanSrc, "v/Good.hx", new HashMap<String, String>(), cDiags);
		var cProg = Typer.typeProgram([cAst], cDiags);
		var cCount = Validator.validate(cProg, [cAst], cDiags);
		assertEqInt(cCount, 0, "validator clean code 0 violations");

		// Violations: V02, V05, V08, V13, V14, V15
		var badSrc = "package v;\n"
			+ "enum E { A; B; }\n"
			+ "class Bad {\n"
			+ "\tpublic var d:Dynamic;\n"
			+ "\tpublic var m:haxe.ds.StringMap<Int>;\n"
			+ "\tpublic static function f(e:E, xs:Array<Int>):Int {\n"
			+ "\t\tvar ys = xs.find(function(x) return x > 0);\n"
			+ "\t\tvar i = 0;\n"
			+ "\t\twhile (i < 1) { var fn = function() return i; i = i + 1; }\n"
			+ "\t\ttry { return 1; } catch (err:Dynamic) { }\n"
			+ "\t\treturn switch (e) { case A: 1; default: 0; };\n"
			+ "\t}\n"
			+ "}\n";
		var bDiags:Array<Diagnostic> = [];
		var bAst = parseSource(badSrc, "v/Bad.hx", new HashMap<String, String>(), bDiags);
		var bProg = Typer.typeProgram([bAst], bDiags);
		Validator.validate(bProg, [bAst], bDiags);
		assertTrue(countRule(bDiags, "V02") >= 1, "validator catches V02 FunctionalIteration");
		assertTrue(countRule(bDiags, "V05") >= 1, "validator catches V05 DynamicValue");
		assertTrue(countRule(bDiags, "V08") >= 1, "validator catches V08 LoopBodyClosure");
		assertTrue(countRule(bDiags, "V13") >= 1, "validator catches V13 HashMapCollection");
		assertTrue(countRule(bDiags, "V14") >= 1, "validator catches V14 DynamicCatch");
		assertTrue(countRule(bDiags, "V15") >= 1, "validator catches V15 EnumDefaultArm");
	}

	static function testBirRoundTripAndCorruption():Void {
		var src = "package b;\nclass Tiny { public static function one():Int { return 1; } }\n";
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "b/Tiny.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		assertEqInt(prog.modules.length, 1, "bir test typed 1 module");

		var opts:BirEmitOptions = {includeSmap: true, untrustedPlugin: false};
		var emitted = BirEmitter.emitModule(prog.modules[0], opts);
		var good = emitted.bytes;

		// Positive round-trip
		switch (BirVerify.verify(good)) {
			case Ok(summary):
				assertEqInt(summary.formatVersion, BirEmitter.FORMAT_VERSION, "bir round-trip version");
				assertTrue(summary.sectionCount >= 3, "bir round-trip sections");
				assertTrue(summary.hasSmap, "bir round-trip has smap");
			case Err(msg):
				assertTrue(false, "bir round-trip expected Ok, got Err: " + msg);
		}

		// Negative 1: bad magic
		var badMagic = Bytes.alloc(good.length);
		badMagic.blit(0, good, 0, good.length);
		badMagic.set(0, 0x00);
		assertTrue(isErr(BirVerify.verify(badMagic)), "bir rejects bad magic");

		// Negative 2: bad format version
		var badVer = Bytes.alloc(good.length);
		badVer.blit(0, good, 0, good.length);
		badVer.set(4, 99);
		assertTrue(isErr(BirVerify.verify(badVer)), "bir rejects bad version");

		// Negative 3: non-zero header reserved padding
		var badPad = Bytes.alloc(good.length);
		badPad.blit(0, good, 0, good.length);
		badPad.set(10, 1);
		assertTrue(isErr(BirVerify.verify(badPad)), "bir rejects non-zero reserved padding");

		// Negative 4: unaligned section offset (dir entry 0 offset is at byte 16 + 8 = 24)
		var badAlign = Bytes.alloc(good.length);
		badAlign.blit(0, good, 0, good.length);
		badAlign.set(BirEmitter.HEADER_SIZE + 8, badAlign.get(BirEmitter.HEADER_SIZE + 8) + 1);
		assertTrue(isErr(BirVerify.verify(badAlign)), "bir rejects unaligned section");

		// Negative 5: truncated buffer
		var truncated = Bytes.alloc(8);
		truncated.blit(0, good, 0, 8);
		assertTrue(isErr(BirVerify.verify(truncated)), "bir rejects truncated buffer");

		// IEEE 754 binary64 LE encoding tests
		assertBytesEq(BirEmitter.encodeF64LE(0.0), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], "f64 +0.0");
		assertBytesEq(BirEmitter.encodeF64LE(-0.0), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80], "f64 -0.0");
		assertBytesEq(BirEmitter.encodeF64LE(1.0), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F], "f64 1.0");
		assertBytesEq(BirEmitter.encodeF64LE(-3.141592653589793), [0x18, 0x2D, 0x44, 0x54, 0xFB, 0x21, 0x09, 0xC0], "f64 -pi");
		assertBytesEq(BirEmitter.encodeF64LE(Math.NaN), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x7F], "f64 NaN");
		assertBytesEq(BirEmitter.encodeF64LE(Math.POSITIVE_INFINITY), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x7F], "f64 +Inf");
		assertBytesEq(BirEmitter.encodeF64LE(Math.NEGATIVE_INFINITY), [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0xFF], "f64 -Inf");
		assertBytesEq(BirEmitter.encodeF64LE(5e-324), [0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], "f64 min subnormal");
	}

	static function assertBytesEq(actual:Array<Int>, expected:Array<Int>, label:String):Void {
		var ok = actual.length == expected.length;
		if (ok) {
			var i = 0;
			while (i < actual.length) {
				if (actual[i] != expected[i]) {
					ok = false;
					break;
				}
				i = i + 1;
			}
		}
		assertTrue(ok, label);
	}

	static function isErr(res:Result<BirSummary, String>):Bool {
		return switch (res) {
			case Ok(_): false;
			case Err(_): true;
		};
	}

	static function testBuiltinMacrosAndDataClassToString():Void {
		var resultSrc = [
			"package std;",
			"enum Result<T, E> { Ok(value:T); Err(error:E); }",
			"class ResultTools { public static function try_<T, E>(e:Result<T, E>):T { return switch (e) { case Ok(v): v; case Err(_): throw 0; }; } }"
		].join("\n");
		var appSrc = [
			"package m;",
			"import std.Result;",
			"import std.Result.ResultTools;",
			"import std.RecordCopy;",
			"import std.RecordEq;",
			"import std.RecordStr;",
			"@:dataClass",
			"class Point {",
			"    public final x:Int;",
			"    public final y:Int;",
			"    public function new(x:Int, y:Int) { this.x = x; this.y = y; }",
			"}",
			"class MacroSample {",
			"    public static function wrapErr(e:Int):String { return Std.string(e); }",
			"    public static function useTry(r:Result<Int, String>):Result<Int, String> {",
			"        var v = ResultTools.try_(r);",
			"        return Ok(v + 1);",
			"    }",
			"    public static function useTryMap(r:Result<Int, Int>):Result<Int, String> {",
			"        var v = ResultTools.tryMap(r, wrapErr);",
			"        return Ok(v);",
			"    }",
			"    public static function useAnonCopy(r:{var a:Int; var b:String;}):{var a:Int; var b:String;} {",
			"        return RecordCopy.copy(r, a = 2);",
			"    }",
			"    public static function useClassCopy(p:Point):Point {",
			"        return RecordCopy.copy(p, x = 9);",
			"    }",
			"    public static function useEq(a:Point, b:Point):Bool {",
			"        return RecordEq.eq(a, b);",
			"    }",
			"    public static function useStr(p:Point):String {",
			"        return RecordStr.str(p);",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var resAst = parseSource(resultSrc, "std/Result.hx", new HashMap<String, String>(), diags);
		var appAst = parseSource(appSrc, "m/MacroSample.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([resAst, appAst], diags);

		var pointCls = findClass(prog, "m.Point");
		assertTrue(pointCls != null, "macro test finds m.Point");
		if (pointCls != null) {
			var toStrBody = findMethodBody(pointCls, "toString");
			assertTrue(toStrBody != null, "dataClass synthesizes toString");
			if (toStrBody != null) {
				assertTrue(exprHasBinOp(toStrBody), "dataClass toString emits BOAdd concat, not bare class name");
			}
		}

		var sampleCls = findClass(prog, "m.MacroSample");
		assertTrue(sampleCls != null, "macro test finds m.MacroSample");
		if (sampleCls != null) {
			var tryBody = findStaticMethodBody(sampleCls, "useTry");
			assertTrue(tryBody != null && exprHasSwitch(tryBody), "ResultTools.try_ lowers to TSwitch");
			var tryMapBody = findStaticMethodBody(sampleCls, "useTryMap");
			assertTrue(tryMapBody != null && exprHasSwitch(tryMapBody), "ResultTools.tryMap lowers to TSwitch");
			var anonCopyBody = findStaticMethodBody(sampleCls, "useAnonCopy");
			assertTrue(anonCopyBody != null && exprHasObjectDecl(anonCopyBody), "RecordCopy.copy(anon) lowers to TObjectDecl");
			var clsCopyBody = findStaticMethodBody(sampleCls, "useClassCopy");
			assertTrue(clsCopyBody != null && exprHasNew(clsCopyBody), "RecordCopy.copy(dataClass) lowers to TNew");
			var eqBody = findStaticMethodBody(sampleCls, "useEq");
			assertTrue(eqBody != null && exprHasBinOp(eqBody), "RecordEq.eq lowers to BOAnd/BOEq");
			var strBody = findStaticMethodBody(sampleCls, "useStr");
			assertTrue(strBody != null && exprHasBinOp(strBody), "RecordStr.str lowers to BOAdd concat");
		}
	}

	static function exprHasCall(e:TypedExpr):Bool {
		var res = false;
		switch (e.kind) {
			case TCall(_, _):
				res = true;
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length && !res) {
					if (exprHasCall(stmts[i])) res = true;
					i = i + 1;
				}
			case TReturn(inner):
				res = inner != null && exprHasCall(inner);
			case TVar(_, init):
				res = init != null && exprHasCall(init);
			case TIf(c, t, el):
				res = exprHasCall(c) || exprHasCall(t) || (el != null && exprHasCall(el));
			case TWhile(c, b, _):
				res = exprHasCall(c) || exprHasCall(b);
			case TBinOp(_, l, r):
				res = exprHasCall(l) || exprHasCall(r);
			case TUnOp(_, _, o):
				res = exprHasCall(o);
			case TField(o, _, _):
				res = exprHasCall(o);
			case TSwitch(s, cases, def):
				res = exprHasCall(s);
				var ci = 0;
				while (ci < cases.length && !res) {
					if (exprHasCall(cases[ci].body)) res = true;
					ci = ci + 1;
				}
				if (!res && def != null && exprHasCall(def)) res = true;
			case TConst(_), TLocal(_), TArray(_, _), TNew(_, _, _),
				TFunction(_), TTry(_, _), TBreak, TContinue, TThrow(_),
				TCast(_, _), TArrayDecl(_), TObjectDecl(_), TTypeExpr(_),
				TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
				res = false;
		}
		return res;
	}

	static function exprHasIntervalBinOp(e:TypedExpr):Bool {
		var res = false;
		switch (e.kind) {
			case TBinOp(op, l, r):
				switch (op) {
					case BOInterval:
						res = true;
					case BOAdd, BOSub, BOMul, BODiv, BOMod, BOAnd, BOOr, BOEq, BONe,
						BOLt, BOLe, BOGt, BOGe, BOBitAnd, BOBitOr, BOBitXor, BOShl,
						BOShr, BOUShr, BONullCoalesce, BOIn, BOAssign, BOAssignOp(_):
						res = exprHasIntervalBinOp(l) || exprHasIntervalBinOp(r);
				}
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length && !res) {
					if (exprHasIntervalBinOp(stmts[i])) res = true;
					i = i + 1;
				}
			case TWhile(c, b, _):
				res = exprHasIntervalBinOp(c) || exprHasIntervalBinOp(b);
			case TVar(_, init):
				res = init != null && exprHasIntervalBinOp(init);
			case TReturn(inner):
				res = inner != null && exprHasIntervalBinOp(inner);
			case TIf(c, t, el):
				res = exprHasIntervalBinOp(c) || exprHasIntervalBinOp(t) || (el != null && exprHasIntervalBinOp(el));
			case TConst(_), TLocal(_), TArray(_, _), TUnOp(_, _, _),
				TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
				TSwitch(_, _, _), TTry(_, _), TBreak, TContinue, TThrow(_),
				TCast(_, _), TArrayDecl(_), TObjectDecl(_), TTypeExpr(_),
				TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
				res = false;
		}
		return res;
	}

	static function testForIntervalInlineAndMacroSignatures():Void {
		var arithSrc = [
			"package std;",
			"class Arithmetic {",
			"    public static inline function within<T:Float>(v:T, low:T, high:T):Bool {",
			"        return v >= low && v <= high;",
			"    }",
			"    public static inline function coerceAtLeast<T:Float>(v:T, floor:T):T {",
			"        return v < floor ? floor : v;",
			"    }",
			"    public static inline function coerceAtMost<T:Float>(v:T, ceiling:T):T {",
			"        return v > ceiling ? ceiling : v;",
			"    }",
			"    public static inline function coerceIn<T:Float>(value:T, low:T, high:T):T {",
			"        return coerceAtMost(coerceAtLeast(value, low), high);",
			"    }",
			"}"
		].join("\n");
		var rangeSrc = [
			"package std;",
			"abstract IntRange({start:Int, end:Int}) from {start:Int, end:Int} to {start:Int, end:Int} {",
			"    public inline function contains(value:Int):Bool {",
			"        return Arithmetic.within(value, this.start, this.end);",
			"    }",
			"}"
		].join("\n");
		var macroSrc = [
			"package m;",
			"class MacroHost {",
			"    public static macro function wrap(x:Int):String {",
			"        return \"\";",
			"    }",
			"}"
		].join("\n");
		var appSrc = [
			"package m;",
			"import std.Arithmetic;",
			"import std.IntRange;",
			"class InlineLoopSample {",
			"    public static function sum(n:Int):Int {",
			"        var acc = 0;",
			"        for (i in 0...n) {",
			"            acc = acc + i;",
			"        }",
			"        return acc;",
			"    }",
			"    public static function clamp(v:Int, lo:Int, hi:Int):Int {",
			"        return Arithmetic.coerceIn(v, lo, hi);",
			"    }",
			"    public static function inside(s:Int, e:Int, v:Int):Bool {",
			"        var r:IntRange = {start: s, end: e};",
			"        return r.contains(v);",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var prog = Typer.typeProgram([
			parseSource(arithSrc, "std/Arithmetic.hx", new HashMap<String, String>(), diags),
			parseSource(rangeSrc, "std/IntRange.hx", new HashMap<String, String>(), diags),
			parseSource(macroSrc, "m/MacroHost.hx", new HashMap<String, String>(), diags),
			parseSource(appSrc, "m/InlineLoopSample.hx", new HashMap<String, String>(), diags)
		], diags);

		var sampleCls = findClass(prog, "m.InlineLoopSample");
		assertTrue(sampleCls != null, "inline/loop test finds m.InlineLoopSample");
		if (sampleCls != null) {
			var sumBody = findStaticMethodBody(sampleCls, "sum");
			assertTrue(sumBody != null && !exprHasIntervalBinOp(sumBody), "for (i in 0...n) has no BOInterval");
			assertTrue(sumBody != null && exprHasBinOp(sumBody), "for (i in 0...n) emits BOLt/BOAdd binops");
			var clampBody = findStaticMethodBody(sampleCls, "clamp");
			assertTrue(clampBody != null && exprHasBinOp(clampBody) && !exprHasCall(clampBody), "Arithmetic.coerceIn inlines to binops with no TCall");
			var insideBody = findStaticMethodBody(sampleCls, "inside");
			assertTrue(insideBody != null && exprHasBinOp(insideBody) && !exprHasCall(insideBody), "IntRange.contains inlines Arithmetic.within with no TCall");
		}

		var macroCls = findClass(prog, "m.MacroHost");
		assertTrue(macroCls != null, "macro sig test finds m.MacroHost");
		if (macroCls != null) {
			var si = 0;
			var foundWrap = false;
			while (si < macroCls.statics.length) {
				var sf = macroCls.statics[si];
				if (sf.name == "wrap") {
					foundWrap = true;
					assertTrue(TyUtil.formatCanonical(sf.ty) == "(Dynamic) -> Dynamic", "macro function signature formats as Dynamic");
				}
				si = si + 1;
			}
			assertTrue(foundWrap, "macro sig test finds wrap static");
		}
	}

	static function findClass(prog:TypedProgram, fullName:String):Null<TypedClassDecl> {
		var mi = 0;
		while (mi < prog.modules.length) {
			var m = prog.modules[mi];
			var di = 0;
			while (di < m.types.length) {
				switch (m.types[di]) {
					case TTDClass(c):
						if (c.fullName == fullName) return c;
					case TTDInterface(_), TTDEnum(_), TTDTypedef(_), TTDAbstract(_):
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return null;
	}

	static function findMethodBody(cls:TypedClassDecl, name:String):Null<TypedExpr> {
		var i = 0;
		while (i < cls.fields.length) {
			if (cls.fields[i].name == name) {
				switch (cls.fields[i].kind) {
					case TFKMethod(fn): return fn.body;
					case TFKVar(_):
				}
			}
			i = i + 1;
		}
		return null;
	}

	static function findStaticMethodBody(cls:TypedClassDecl, name:String):Null<TypedExpr> {
		var i = 0;
		while (i < cls.statics.length) {
			if (cls.statics[i].name == name) {
				switch (cls.statics[i].kind) {
					case TFKMethod(fn): return fn.body;
					case TFKVar(_):
				}
			}
			i = i + 1;
		}
		return null;
	}

	static function exprHasSwitch(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TSwitch(_, _, _): true;
			case TBlock(stmts): anyExprMatches(stmts, 1);
			case TVar(_, init): init != null && exprHasSwitch(init);
			case TReturn(v): v != null && exprHasSwitch(v);
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_), TIf(_, _, _),
				TWhile(_, _, _), TTry(_, _), TBreak, TContinue, TThrow(_), TCast(_, _),
				TArrayDecl(_), TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _): false;
		};
	}

	static function exprHasObjectDecl(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TObjectDecl(_): true;
			case TBlock(stmts): anyExprMatches(stmts, 2);
			case TReturn(v): v != null && exprHasObjectDecl(v);
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_), TVar(_, _),
				TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TBreak,
				TContinue, TThrow(_), TCast(_, _), TArrayDecl(_), TTypeExpr(_),
				TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _): false;
		};
	}

	static function exprHasNew(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TNew(_, _, _): true;
			case TBlock(stmts): anyExprMatches(stmts, 3);
			case TReturn(v): v != null && exprHasNew(v);
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TCall(_, _), TFunction(_), TVar(_, _), TIf(_, _, _),
				TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TBreak, TContinue,
				TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_), TTypeExpr(_),
				TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _): false;
		};
	}

	static function exprHasBinOp(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TBinOp(_, _, _): true;
			case TBlock(stmts): anyExprMatches(stmts, 4);
			case TReturn(v): v != null && exprHasBinOp(v);
			case TWhile(c, b, _): exprHasBinOp(c) || exprHasBinOp(b);
			case TIf(c, t, el): exprHasBinOp(c) || exprHasBinOp(t) || (el != null && exprHasBinOp(el));
			case TVar(_, init): init != null && exprHasBinOp(init);
			case TConst(_), TLocal(_), TArray(_, _), TUnOp(_, _, _), TField(_, _, _),
				TCall(_, _), TNew(_, _, _), TFunction(_),
				TSwitch(_, _, _), TTry(_, _), TBreak, TContinue,
				TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_), TTypeExpr(_),
				TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _): false;
		};
	}

	static function anyExprMatches(stmts:Array<TypedExpr>, mode:Int):Bool {
		var i = 0;
		while (i < stmts.length) {
			var hit = if (mode == 1) {
				exprHasSwitch(stmts[i]);
			} else if (mode == 2) {
				exprHasObjectDecl(stmts[i]);
			} else if (mode == 3) {
				exprHasNew(stmts[i]);
			} else {
				exprHasBinOp(stmts[i]);
			};
			if (hit) return true;
			i = i + 1;
		}
		return false;
	}

	static function testArrayForLoweringNullGuardBuiltinsAndGetters():Void {
		var src =
			"import std.UString;\n" +
			"import std.Fs;\n" +
			"class Box {\n" +
			"  public var start:Int;\n" +
			"  public var end:Int;\n" +
			"  public function new(s:Int, e:Int) { this.start = s; this.end = e; }\n" +
			"  public var width(get, never):Int;\n" +
			"  public function get_width():Int { return end - start; }\n" +
			"}\n" +
			"class Demo {\n" +
			"  public static function sumArr(xs:Array<Int>):Int {\n" +
			"    var total = 0;\n" +
			"    for (x in xs) { total = total + x; }\n" +
			"    return total;\n" +
			"  }\n" +
			"  public static function narrowCheck(s:Null<String>):Int {\n" +
			"    if (s == null) { return 0; }\n" +
			"    return s.length;\n" +
			"  }\n" +
			"  public static function readProp(b:Box):Int {\n" +
			"    return b.width;\n" +
			"  }\n" +
			"  public static function stdCalls():Bool {\n" +
			"    final r1 = UString.fromCodePoint(65);\n" +
			"    final r2 = Fs.makeDirs(\"out\");\n" +
			"    return switch (r1) { case Ok(_): switch (r2) { case Ok(_): true; case Err(_): false; }; case Err(_): false; };\n" +
			"  }\n" +
			"}\n";
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "Demo.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var cls = findClass(prog, "Demo");
		assertTrue(cls != null, "array-for/null-guard/prop-getter: Demo class found");
		if (cls == null) {
			return;
		}

		// 1. for (x in arr) lowers to TWhile with BOLt binop
		var sumBody = findStaticMethodBody(cls, "sumArr");
		assertTrue(sumBody != null, "array-for: sumArr body present");
		if (sumBody != null) {
			assertTrue(exprHasBinOp(sumBody), "array-for: lowered loop contains BOLt binop");
		}

		// 2. Post-guard null-narrowing narrows s from Null<String> to String
		var narrowBody = findStaticMethodBody(cls, "narrowCheck");
		assertTrue(narrowBody != null, "null-guard: narrowCheck body present");
		if (narrowBody != null) {
			assertTrue(exprHasNonNullLocalNamed(narrowBody, "s", "String"), "null-guard: s narrowed to String after guard");
		}

		// 3. Property getter read b.width lowers to TCall(get_width, [])
		var propBody = findStaticMethodBody(cls, "readProp");
		assertTrue(propBody != null, "prop-getter: readProp body present");
		if (propBody != null) {
			assertTrue(exprHasCallNamed(propBody, "get_width"), "prop-getter: b.width lowered to get_width() call");
		}

		// 4. std.UString & std.Fs resolve to std.Result<...>
		var builtins = typer.Builtins.BuiltinEnv.create();
		var fcp = builtins.lookupField("std.UString", "fromCodePoint", true);
		assertTrue(fcp != null, "builtins: std.UString.fromCodePoint present");
		if (fcp != null) {
			assertEqStr(TyUtil.formatCanonical(fcp.ty), "(Int) -> std.Result<String, std.UStringFault>", "builtins: UString.fromCodePoint signature");
		}
		var mkd = builtins.lookupField("std.Fs", "makeDirs", true);
		assertTrue(mkd != null, "builtins: std.Fs.makeDirs present");
		if (mkd != null) {
			assertEqStr(TyUtil.formatCanonical(mkd.ty), "(String) -> std.Result<Bool, std.FsError>", "builtins: Fs.makeDirs signature");
		}
	}

	static function exprHasNonNullLocalNamed(e:TypedExpr, name:String, expectedTy:String):Bool {
		return switch (e.kind) {
			case TLocal(v):
				v.name == name && TyUtil.formatCanonical(v.ty) == expectedTy;
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasNonNullLocalNamed(stmts[i], name, expectedTy)) return true;
					i = i + 1;
				}
				false;
			case TReturn(v):
				v != null && exprHasNonNullLocalNamed(v, name, expectedTy);
			case TField(target, _, _):
				exprHasNonNullLocalNamed(target, name, expectedTy);
			case TConst(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TCall(_, _), TNew(_, _, _), TFunction(_), TVar(_, _),
				TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
				TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
				TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function exprHasCallNamed(e:TypedExpr, methodName:String):Bool {
		return switch (e.kind) {
			case TCall(callee, _):
				switch (callee.kind) {
					case TField(_, m, _): m == methodName;
					case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
						TUnOp(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
						TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
						TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak,
						TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
						TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
						TEnumParameter(_, _, _, _):
						false;
				}
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasCallNamed(stmts[i], methodName)) return true;
					i = i + 1;
				}
				false;
			case TReturn(v):
				v != null && exprHasCallNamed(v, methodName);
			case TVar(_, init):
				init != null && exprHasCallNamed(init, methodName);
			case TWhile(cond, body, _):
				exprHasCallNamed(cond, methodName) || exprHasCallNamed(body, methodName);
			case TField(target, _, _):
				exprHasCallNamed(target, methodName);
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TNew(_, _, _), TFunction(_),
				TIf(_, _, _), TSwitch(_, _, _),
				TTry(_, _), TBreak, TContinue, TThrow(_), TCast(_, _),
				TArrayDecl(_), TObjectDecl(_), TTypeExpr(_), TMeta(_, _),
				TEnumIndex(_), TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function testParityAuditFixes():Void {
		var src =
			"class AuditFixes {\n" +
			"  public static function closureVoid(n:Int):Int {\n" +
			"    var i = 0;\n" +
			"    var advance = function() {\n" +
			"      i++;\n" +
			"    };\n" +
			"    while (i < n) {\n" +
			"      advance();\n" +
			"    }\n" +
			"    return i;\n" +
			"  }\n" +
			"  public static function mapSetVoid(m:Map<String, Int>):Bool {\n" +
			"    m.set(\"k\", 1);\n" +
			"    return m.exists(\"k\");\n" +
			"  }\n" +
			"  public static function safeSlice(values:Null<Array<Int>>):String {\n" +
			"    final sliced = values?.slice(0, 1);\n" +
			"    return sliced == null ? \"none\" : sliced.join(\",\");\n" +
			"  }\n" +
			"  public static function readOnlyFor(values:std.ReadOnlyArray<Int>):Int {\n" +
			"    var total = 0;\n" +
			"    for (item in values) {\n" +
			"      total += item;\n" +
			"    }\n" +
			"    return total;\n" +
			"  }\n" +
			"}\n";
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "AuditFixes.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var cls = findClass(prog, "AuditFixes");
		assertTrue(cls != null, "parity-audit: AuditFixes class found");
		if (cls == null) {
			return;
		}
		var closureBody = findStaticMethodBody(cls, "closureVoid");
		assertTrue(closureBody != null, "parity-audit: closureVoid body present");
		if (closureBody != null) {
			assertTrue(exprHasLocalWithTypePrefix(closureBody, "advance", "() -> Void"), "parity-audit: unannotated block closure is () -> Void");
			assertTrue(!exprHasFunctionWithBlockReturn(closureBody), "parity-audit: unannotated block closure has no implicit return");
		}
		var mapBody = findStaticMethodBody(cls, "mapSetVoid");
		assertTrue(mapBody != null, "parity-audit: mapSetVoid body present");
		if (mapBody != null) {
			assertTrue(exprHasCallWithType(mapBody, "set", "Void"), "parity-audit: Map.set call types as Void");
			assertTrue(exprHasCallWithType(mapBody, "exists", "Bool"), "parity-audit: Map.exists call types as Bool");
		}
		var sliceBody = findStaticMethodBody(cls, "safeSlice");
		assertTrue(sliceBody != null, "parity-audit: safeSlice body present");
		if (sliceBody != null) {
			assertTrue(exprHasLocalWithTypePrefix(sliceBody, "sliced", "Null<Array<Int>>"), "parity-audit: sliced local stays Null<Array<Int>>");
			assertTrue(exprHasAnyCallWithType(sliceBody, "slice", "Array<Int>"), "parity-audit: safe-nav slice TCall narrows to Array<Int>");
		}
		var roBody = findStaticMethodBody(cls, "readOnlyFor");
		assertTrue(roBody != null, "parity-audit: readOnlyFor body present");
		if (roBody != null) {
			assertTrue(exprHasAnyCallWithType(roBody, "iterator", "Iterator<Int>"), "parity-audit: ReadOnlyArray for-loop emits Iterator<Int> call");
		}
	}

	static function exprHasAnyCallWithType(e:TypedExpr, fnName:String, expectedTy:String):Bool {
		return switch (e.kind) {
			case TCall(callee, _):
				var nameOk = switch (callee.kind) {
					case TField(_, n, _): n == fnName;
					case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
						TCall(_, _), TNew(_, _, _), TFunction(_), TVar(_, _), TBlock(_),
						TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
						TReturn(_), TBreak, TContinue, TThrow(_), TCast(_, _),
						TArrayDecl(_), TObjectDecl(_), TTypeExpr(_), TMeta(_, _),
						TEnumIndex(_), TEnumParameter(_, _, _, _):
						false;
				};
				nameOk && TyUtil.formatCanonical(e.ty) == expectedTy;
			case TVar(_, init):
				init != null && exprHasAnyCallWithType(init, fnName, expectedTy);
			case TWhile(cond, body, _):
				exprHasAnyCallWithType(cond, fnName, expectedTy) || exprHasAnyCallWithType(body, fnName, expectedTy);
			case TReturn(v):
				v != null && exprHasAnyCallWithType(v, fnName, expectedTy);
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasAnyCallWithType(stmts[i], fnName, expectedTy)) return true;
					i = i + 1;
				}
				false;
			case TIf(_, t, el):
				exprHasAnyCallWithType(t, fnName, expectedTy) || (el != null && exprHasAnyCallWithType(el, fnName, expectedTy));
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TNew(_, _, _), TFunction(_), TSwitch(_, _, _),
				TTry(_, _), TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
				TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function testAbstractOpInliningAndReadOnlyArrayLoop():Void {
		var src =
			"abstract Unit(Float) from Float {\n" +
			"  public inline function new(v:Float) this = v;\n" +
			"  public inline function raw():Float return this;\n" +
			"  @:op(A + B) public static inline function plus(a:Unit, b:Unit):Unit return new Unit(a.raw() + b.raw());\n" +
			"  @:op(-A) public static inline function neg(a:Unit):Unit return new Unit(-a.raw());\n" +
			"}\n" +
			"class DemoOps {\n" +
			"  public static function addUnits(a:Unit, b:Unit):Unit {\n" +
			"    return a + b;\n" +
			"  }\n" +
			"  public static function negUnit(a:Unit):Unit {\n" +
			"    return -a;\n" +
			"  }\n" +
			"  public static function sumRo(xs:std.ReadOnlyArray<Int>):Int {\n" +
			"    for (x in xs) {}\n" +
			"    return 0;\n" +
			"  }\n" +
			"  public static function retGuarded(p:Null<Int>):Int {\n" +
			"    if (p == null) return 0;\n" +
			"    return p;\n" +
			"  }\n" +
			"}\n";
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "DemoOps.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var cls = findClass(prog, "DemoOps");
		assertTrue(cls != null, "abstract-op/ro-loop: DemoOps class found");
		if (cls == null) {
			return;
		}
		var addBody = findStaticMethodBody(cls, "addUnits");
		assertTrue(addBody != null, "abstract-op: addUnits body present");
		if (addBody != null) {
			assertTrue(exprHasBinOpOfType(addBody, "Float"), "abstract-op: a + b expands to Float binop");
		}
		var negBody = findStaticMethodBody(cls, "negUnit");
		assertTrue(negBody != null, "abstract-op: negUnit body present");
		if (negBody != null) {
			assertTrue(exprHasUnOpOfType(negBody, "Float"), "abstract-op: -a expands to Float unop");
		}
		var roBody = findStaticMethodBody(cls, "sumRo");
		assertTrue(roBody != null, "ro-loop: sumRo body present");
		if (roBody != null) {
			assertTrue(!exprHasBinOp(roBody), "ro-loop: ReadOnlyArray for-loop does not lower to index binop");
		}
		var rgBody = findStaticMethodBody(cls, "retGuarded");
		assertTrue(rgBody != null, "null-guard: retGuarded body present");
		if (rgBody != null) {
			assertTrue(exprHasNonNullLocalNamed(rgBody, "p", "Null<Int>"), "null-guard: returned var stays Null<Int>");
		}
	}

	static function exprHasBinOpOfType(e:TypedExpr, expectedTy:String):Bool {
		return switch (e.kind) {
			case TBinOp(_, l, r):
				TyUtil.formatCanonical(e.ty) == expectedTy || exprHasBinOpOfType(l, expectedTy) || exprHasBinOpOfType(r, expectedTy);
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasBinOpOfType(stmts[i], expectedTy)) return true;
					i = i + 1;
				}
				false;
			case TReturn(v):
				v != null && exprHasBinOpOfType(v, expectedTy);
			case TVar(_, init):
				init != null && exprHasBinOpOfType(init, expectedTy);
			case TNew(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (exprHasBinOpOfType(args[i], expectedTy)) return true;
					i = i + 1;
				}
				false;
			case TCall(callee, args):
				if (exprHasBinOpOfType(callee, expectedTy)) {
					true;
				} else {
					var i = 0;
					while (i < args.length) {
						if (exprHasBinOpOfType(args[i], expectedTy)) return true;
						i = i + 1;
					}
					false;
				}
			case TCast(inner, _):
				exprHasBinOpOfType(inner, expectedTy);
			case TConst(_), TLocal(_), TArray(_, _), TUnOp(_, _, _),
				TField(_, _, _), TFunction(_),
				TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
				TBreak, TContinue, TThrow(_), TArrayDecl(_),
				TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function exprHasUnOpOfType(e:TypedExpr, expectedTy:String):Bool {
		return switch (e.kind) {
			case TUnOp(_, _, operand):
				TyUtil.formatCanonical(e.ty) == expectedTy || exprHasUnOpOfType(operand, expectedTy);
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasUnOpOfType(stmts[i], expectedTy)) return true;
					i = i + 1;
				}
				false;
			case TReturn(v):
				v != null && exprHasUnOpOfType(v, expectedTy);
			case TVar(_, init):
				init != null && exprHasUnOpOfType(init, expectedTy);
			case TNew(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (exprHasUnOpOfType(args[i], expectedTy)) return true;
					i = i + 1;
				}
				false;
			case TCall(callee, args):
				if (exprHasUnOpOfType(callee, expectedTy)) {
					true;
				} else {
					var i = 0;
					while (i < args.length) {
						if (exprHasUnOpOfType(args[i], expectedTy)) return true;
						i = i + 1;
					}
					false;
				}
			case TCast(inner, _):
				exprHasUnOpOfType(inner, expectedTy);
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TField(_, _, _), TFunction(_),
				TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
				TBreak, TContinue, TThrow(_), TArrayDecl(_),
				TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function testNestedPatternsInterfaceGettersMapInlineCtorVoidAndBlockLambda():Void {
		var src = [
			"enum LeafErr { NegativeInput(value:Int); Empty; }",
			"enum MyResult<T, E> { Ok(v:T); Err(e:E); }",
			"interface Named { public var name(get, never):String; }",
			"abstract Pt(Float) {",
			"  public inline function new(count:Float) { this = count; }",
			"  public inline function doubled():Float { return this * 2.0; }",
			"}",
			"class RegressionSuite {",
			"  public static function describe(r:MyResult<Int, LeafErr>):Int {",
			"    return switch (r) {",
			"      case Ok(v): v;",
			"      case Err(NegativeInput(value)): value;",
			"      case Err(Empty): 0;",
			"    };",
			"  }",
			"  public static function nameOf(n:Named):String {",
			"    return n.name;",
			"  }",
			"  public static function makeMap():Map<String, Int> {",
			"    var m = new Map();",
			"    return m;",
			"  }",
			"  public static function makePt(x:Float):Pt {",
			"    return new Pt(x);",
			"  }",
			"  public static function doublePt(p:Pt):Float {",
			"    return p.doubled();",
			"  }",
			"  public static function noop():Void {}",
			"  public static function callVoidInNull(flag:Bool):Null<Int> {",
			"    if (flag) { noop(); return 1; }",
			"    return null;",
			"  }",
			"  public static function blockArrow():() -> Int {",
			"    return () -> { var a = 1; a + 2; };",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "RegressionSuite.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var cls = findClass(prog, "RegressionSuite");
		assertTrue(cls != null, "regression: RegressionSuite class found");
		if (cls == null) {
			return;
		}
		var descBody = findStaticMethodBody(cls, "describe");
		assertTrue(descBody != null, "nested-enum: describe body present");
		if (descBody != null) {
			assertTrue(exprHasLocalNamedWithType(descBody, "value", "Int"), "nested-enum: value binds as Int");
		}
		var nameBody = findStaticMethodBody(cls, "nameOf");
		assertTrue(nameBody != null, "iface-getter: nameOf body present");
		if (nameBody != null) {
			assertTrue(exprHasCallNamed(nameBody, "get_name"), "iface-getter: lowers n.name to n.get_name()");
		}
		var mapBody = findStaticMethodBody(cls, "makeMap");
		assertTrue(mapBody != null, "new-map: makeMap body present");
		if (mapBody != null) {
			assertTrue(exprHasLocalWithTypePrefix(mapBody, "m", "haxe.ds.Map<"), "new-map: new Map() types as haxe.ds.Map");
		}
		var ptBody = findStaticMethodBody(cls, "makePt");
		assertTrue(ptBody != null, "inline-abs-ctor: makePt body present");
		if (ptBody != null) {
			assertTrue(exprHasLocalNamedWithType(ptBody, "this", "Float"), "inline-abs-ctor: this local is Float");
			assertTrue(exprHasBinOpOfType(ptBody, "Float"), "inline-abs-ctor: this = count emits Float binop");
		}
		var dblBody = findStaticMethodBody(cls, "doublePt");
		assertTrue(dblBody != null, "inline-abs-recv: doublePt body present");
		if (dblBody != null) {
			assertTrue(exprHasLocalNamedWithType(dblBody, "this", "Float"), "inline-abs-recv: abstract receiver named this");
		}
		var voidBody = findStaticMethodBody(cls, "callVoidInNull");
		assertTrue(voidBody != null, "void-call: callVoidInNull body present");
		if (voidBody != null) {
			assertTrue(exprHasCallWithType(voidBody, "noop", "Void"), "void-call: noop() stays Void inside Null<Int>");
		}
		var arrowBody = findStaticMethodBody(cls, "blockArrow");
		assertTrue(arrowBody != null, "block-arrow: blockArrow body present");
		if (arrowBody != null) {
			assertTrue(exprHasFunctionWithBlockReturn(arrowBody), "block-arrow: trailing expr wrapped in TReturn");
		}
	}

	static function exprHasLocalNamedWithType(e:TypedExpr, name:String, expectedTy:String):Bool {
		return switch (e.kind) {
			case TVar(v, init):
				(v.name == name && TyUtil.formatCanonical(v.ty) == expectedTy) || (init != null && exprHasLocalNamedWithType(init, name, expectedTy));
			case TLocal(v):
				v.name == name && TyUtil.formatCanonical(v.ty) == expectedTy;
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasLocalNamedWithType(stmts[i], name, expectedTy)) return true;
					i = i + 1;
				}
				false;
			case TReturn(v):
				v != null && exprHasLocalNamedWithType(v, name, expectedTy);
			case TSwitch(subj, cases, def):
				if (exprHasLocalNamedWithType(subj, name, expectedTy)) {
					true;
				} else {
					var i = 0;
					while (i < cases.length) {
						if (exprHasLocalNamedWithType(cases[i].body, name, expectedTy)) return true;
						i = i + 1;
					}
					def != null && exprHasLocalNamedWithType(def, name, expectedTy);
				}
			case TIf(cond, thenE, elseE):
				exprHasLocalNamedWithType(cond, name, expectedTy)
				|| exprHasLocalNamedWithType(thenE, name, expectedTy)
				|| (elseE != null && exprHasLocalNamedWithType(elseE, name, expectedTy));
			case TConst(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
				TWhile(_, _, _), TTry(_, _), TBreak, TContinue,
				TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
				TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function exprHasLocalWithTypePrefix(e:TypedExpr, name:String, prefix:String):Bool {
		return switch (e.kind) {
			case TVar(v, init):
				(v.name == name && StringTools.startsWith(TyUtil.formatCanonical(v.ty), prefix))
				|| (init != null && exprHasLocalWithTypePrefix(init, name, prefix));
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasLocalWithTypePrefix(stmts[i], name, prefix)) return true;
					i = i + 1;
				}
				false;
			case TReturn(v):
				v != null && exprHasLocalWithTypePrefix(v, name, prefix);
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
				TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
				TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
				TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function exprHasCallWithType(e:TypedExpr, fnName:String, expectedTy:String):Bool {
		return switch (e.kind) {
			case TCall(callee, _):
				var nameOk = switch (callee.kind) {
					case TField(_, n, _): n == fnName;
					case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
						TCall(_, _), TNew(_, _, _), TFunction(_), TVar(_, _), TBlock(_),
						TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
						TReturn(_), TBreak, TContinue, TThrow(_), TCast(_, _),
						TArrayDecl(_), TObjectDecl(_), TTypeExpr(_), TMeta(_, _),
						TEnumIndex(_), TEnumParameter(_, _, _, _):
						false;
				};
				nameOk && TyUtil.formatCanonical(e.ty) == expectedTy;
			case TReturn(v):
				v != null && exprHasCallWithType(v, fnName, expectedTy);
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasCallWithType(stmts[i], fnName, expectedTy)) return true;
					i = i + 1;
				}
				false;
			case TIf(_, t, el):
				exprHasCallWithType(t, fnName, expectedTy) || (el != null && exprHasCallWithType(el, fnName, expectedTy));
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TNew(_, _, _), TFunction(_), TVar(_, _),
				TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TBreak,
				TContinue, TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
				TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function exprHasFunctionWithBlockReturn(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TFunction(fn):
				switch (fn.body.kind) {
					case TBlock(stmts):
						if (stmts.length == 0) {
							false;
						} else {
							switch (stmts[stmts.length - 1].kind) {
								case TReturn(_): true;
								case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
									TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_), TVar(_, _),
									TBlock(_), TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
									TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
									TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
									TEnumParameter(_, _, _, _):
									false;
							}
						}
					case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
						TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_), TVar(_, _),
						TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
						TReturn(_), TBreak, TContinue, TThrow(_), TCast(_, _),
						TArrayDecl(_), TObjectDecl(_), TTypeExpr(_), TMeta(_, _),
						TEnumIndex(_), TEnumParameter(_, _, _, _):
						false;
				}
			case TReturn(v):
				v != null && exprHasFunctionWithBlockReturn(v);
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasFunctionWithBlockReturn(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TCall(_, _), TNew(_, _, _), TVar(_, _),
				TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
				TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
				TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				false;
		};
	}

	static function testStdShadowInt64ExceptionGettersAndAbstractThis():Void {
		var src = [
			"package demo;",
			"import haxe.Int64;",
			"import haxe.Exception;",
			"import haxe.io.FPHelper;",
			"abstract Unit(Int) from Int {",
			"    public inline function new(value:Int) this = value;",
			"}",
			"class MyErr extends Exception {",
			"    public function new(msg:String) super(msg);",
			"}",
			"class Ops {",
			"    public static function hi(x:Int64):Int return Int64.getHigh(x);",
			"    public static function lo(x:Int64):Int return Int64.getLow(x);",
			"    public static function fpHigh(v:Float):Int { var b = FPHelper.doubleToI64(v); return b.high; }",
			"    public static function addI64(a:Int64, b:Int64):Int64 return a + b;",
			"    public static function ltI64(a:Int64, b:Int64):Bool return a < b;",
			"    public static function errMsg(e:MyErr):String return e.message;",
			"    public static function nestedAppend():Array<Array<String>> {",
			"        var grid:Array<Array<String>> = [['a', 'b']];",
			"        grid[0][1] += '!';",
			"        return grid;",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "demo/Ops.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		assertEqInt(0, diags.length, "oracle-fixes: zero typing errors");
		var ops = findClass(prog, "demo.Ops");
		assertTrue(ops != null, "oracle-fixes: demo.Ops found");
		if (ops == null) return;

		var hiBody = findStaticMethodBody(ops, "hi");
		assertTrue(hiBody != null && exprHasCallWithType(hiBody, "getHigh", "Int"), "int64-getHigh: returns Int");
		var loBody = findStaticMethodBody(ops, "lo");
		assertTrue(loBody != null && exprHasCallWithType(loBody, "getLow", "Int"), "int64-getLow: returns Int");
		var fpHighBody = findStaticMethodBody(ops, "fpHigh");
		assertTrue(fpHighBody != null && exprHasCallWithType(fpHighBody, "get_high", "Int"), "fphelper-high: lowers bits.high to get_high():Int");
		var addBody = findStaticMethodBody(ops, "addI64");
		assertTrue(addBody != null && exprHasCallWithType(addBody, "add", "haxe.Int64"), "int64-add: lowers + to Int64.add");
		var ltBody = findStaticMethodBody(ops, "ltI64");
		assertTrue(ltBody != null && exprHasCallWithType(ltBody, "lt", "Bool"), "int64-lt: lowers < to Int64.lt");
		var errBody = findStaticMethodBody(ops, "errMsg");
		assertTrue(errBody != null && exprHasCallWithType(errBody, "get_message", "String"), "exception-getter: lowers e.message to e.get_message()");
		var nestBody = findStaticMethodBody(ops, "nestedAppend");
		assertTrue(nestBody != null && exprHasLocalNamedWithType(nestBody, "base", "Array<String>"), "nested-assignop: emits base:Array<String>");
		var unitImpl = findClass(prog, "demo._Ops.Unit_Impl_");
		assertTrue(unitImpl != null, "abs-ctor-this: Unit_Impl_ found");
		if (unitImpl != null) {
			var newBody = findStaticMethodBody(unitImpl, "_new");
			assertTrue(newBody != null && exprHasLocalNamedWithType(newBody, "this", "Int"), "abs-ctor-this: _new emits this:Int local");
		}
	}

	static function hasRecordMemberMeta(cls:TypedClassDecl):Bool {
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			if (f.name == "toString") {
				var mi = 0;
				while (mi < f.meta.length) {
					if (f.meta[mi].name == "recordMember") {
						return true;
					}
					mi = mi + 1;
				}
			}
			i = i + 1;
		}
		return false;
	}

	static function testRecordMemberSingletonAndResultPropagate():Void {
		var resultSrc = [
			"package std;",
			"enum Result<T, E> { Ok(value:T); Err(error:E); }",
			"class ResultTools {",
			"    public static function propagate<T, E>(e:Result<T, E>):T { return switch (e) { case Ok(v): v; case Err(_): throw 0; }; }",
			"    public static function propagateWith<T, E, F>(e:Result<T, E>, m:E->F):T { return switch (e) { case Ok(v): v; case Err(_): throw 0; }; }",
			"}"
		].join("\n");
		var appSrc = [
			"package w01;",
			"import std.Result;",
			"import std.Result.ResultTools;",
			"class EmptyToken {",
			"    public static final INSTANCE:EmptyToken = (new EmptyToken());",
			"    public function new() {}",
			"}",
			"@:dataClass",
			"class Pair {",
			"    public final a:Int;",
			"    public final b:String;",
			"    public function new(a:Int, b:String) { this.a = a; this.b = b; }",
			"    public function toString(fmt:String):String { return fmt; }",
			"}",
			"class PropSample {",
			"    public static function mapErr(e:Int):String { return Std.string(e); }",
			"    public static function usePropagate(r:Result<Int, String>):Result<Int, String> {",
			"        var v = ResultTools.propagate(r);",
			"        return Ok(v + 1);",
			"    }",
			"    public static function usePropagateWith(r:Result<Int, Int>):Result<Int, String> {",
			"        var v = ResultTools.propagateWith(r, mapErr);",
			"        return Ok(v);",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var resAst = parseSource(resultSrc, "std/Result.hx", new HashMap<String, String>(), diags);
		var appAst = parseSource(appSrc, "w01/App.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([resAst, appAst], diags);

		var singletonCls = findClass(prog, "w01.EmptyToken");
		assertTrue(singletonCls != null, "recordMember: finds w01.EmptyToken");
		if (singletonCls != null) {
			assertTrue(hasRecordMemberMeta(singletonCls), "recordMember: singleton has @:recordMember meta on synthesized toString");
			assertTrue(findMethodBody(singletonCls, "toString") != null, "recordMember: singleton synthesizes toString body");
		}

		var pairCls = findClass(prog, "w01.Pair");
		assertTrue(pairCls != null, "recordMember: finds w01.Pair");
		if (pairCls != null) {
			assertTrue(hasRecordMemberMeta(pairCls), "recordMember: @:dataClass with 1-arg toString still synthesizes 0-arg @:recordMember toString");
		}

		var propCls = findClass(prog, "w01.PropSample");
		assertTrue(propCls != null, "result-propagate: finds w01.PropSample");
		if (propCls != null) {
			var pBody = findStaticMethodBody(propCls, "usePropagate");
			assertTrue(pBody != null && exprHasSwitch(pBody), "ResultTools.propagate lowers to TSwitch");
			var pwBody = findStaticMethodBody(propCls, "usePropagateWith");
			assertTrue(pwBody != null && exprHasSwitch(pwBody), "ResultTools.propagateWith lowers to TSwitch");
		}
	}

	static function testAstValidatorPass1():Void {
		// Clean untyped AST passes Pass 1 with 0 violations
		var cleanSrc = [
			"package vp;",
			"class Clean {",
			"    public static function ok(xs:Array<Int>, r:{a:Int}):Void {",
			"        var ys = xs.map(function(x) return x + 1);",
			"        var c = \"abc\".charCodeAt(0);",
			"        var copyR = RecordCopy.copy(r, a = 2);",
			"        var all = Type.allEnums(Color);",
			"        var nm = Type.enumConstructor(c);",
			"        var mk = Type.createEnum(Color, \"Red\");",
			"        var ch = String.fromCharCode(65);",
			"    }",
			"}"
		].join("\n");
		var cDiags:Array<Diagnostic> = [];
		var cAst = parseSource(cleanSrc, "vp/Clean.hx", new HashMap<String, String>(), cDiags);
		var cCount = Validator.checkUntypedAst([cAst], cDiags);
		assertEqInt(cCount, 0, "ast-validator: clean code has 0 Pass 1 violations");

		// Bad untyped AST triggers V02, V03, V05, V13, V17, V18
		var badSrc = [
			"package vp;",
			"import haxe.ds.Map;",
			"class Bad {",
			"    public static function f(xs:Array<Int>, fn:Int->Int, a:Int):Void {",
			"        xs.sort(function(x, y) return x - y);",
			"        xs.map(fn);",
			"        Reflect.field(xs, \"length\");",
			"        Type.getClass(xs);",
			"        untyped xs;",
			"        var z = cast xs;",
			"        foo(a = 1);",
			"        StringTools.fastCodeAt(\"abc\", 0);",
			"        StringTools.fromCharCode(65);",
			"        String.fromCharCode(300);",
			"        \"héllo\".charCodeAt(0);",
			"        final nonAscii = \"café\";",
			"        nonAscii.substring(0, 1);",
			"    }",
			"}"
		].join("\n");
		var bDiags:Array<Diagnostic> = [];
		var bAst = parseSource(badSrc, "vp/Bad.hx", new HashMap<String, String>(), bDiags);
		Validator.checkUntypedAst([bAst], bDiags);
		assertTrue(countRule(bDiags, "V02") >= 2, "ast-validator: catches V02 sort and non-literal pipeline call");
		assertTrue(countRule(bDiags, "V03") >= 2, "ast-validator: catches V03 Reflect and Type calls");
		assertTrue(countRule(bDiags, "V05") >= 2, "ast-validator: catches V05 untyped and untargeted cast");
		assertTrue(countRule(bDiags, "V13") >= 1, "ast-validator: catches V13 haxe.ds.Map import");
		assertTrue(countRule(bDiags, "V17") >= 1, "ast-validator: catches V17 assign arg in non-copy call");
		assertTrue(countRule(bDiags, "V18") >= 5, "ast-validator: catches V18 StringTools/fromCharCode/non-ascii index");

		// Pass 1 + Pass 2 alignment: inline function literal on closed-list method passes both passes;
		// non-inline callback triggers V02 in both Pass 1 and Pass 2.
		var p2GoodSrc = [
			"package vp2;",
			"class Good {",
			"    public static function mapInline(arr:Array<Int>):Array<Int> {",
			"        return arr.map(x -> x + 1);",
			"    }",
			"}"
		].join("\n");
		var p2GoodDiags:Array<Diagnostic> = [];
		var p2GoodAst = parseSource(p2GoodSrc, "vp2/Good.hx", new HashMap<String, String>(), p2GoodDiags);
		var p2GoodProg = Typer.typeProgram([p2GoodAst], p2GoodDiags);
		Validator.validate(p2GoodProg, [p2GoodAst], p2GoodDiags);
		assertEqInt(0, countRule(p2GoodDiags, "V02"), "validator-p2: arr.map(x -> x + 1) passes both Pass 1 and Pass 2");

		var p2BadSrc = [
			"package vp2;",
			"class Bad {",
			"    public static function mapRef(arr:Array<Int>, fnRef:Int->Int):Array<Int> {",
			"        return arr.map(fnRef);",
			"    }",
			"}"
		].join("\n");
		var p2BadDiags:Array<Diagnostic> = [];
		var p2BadAst = parseSource(p2BadSrc, "vp2/Bad.hx", new HashMap<String, String>(), p2BadDiags);
		var p2BadProg = Typer.typeProgram([p2BadAst], p2BadDiags);
		Validator.validateTyped(p2BadProg, p2BadDiags);
		assertTrue(countRule(p2BadDiags, "V02") >= 1, "validator-p2: arr.map(fnRef) triggers V02 in Pass 2");
	}

	static function testLowerToBirRoundTrip():Void {
		var resultSrc = [
			"package std;",
			"enum Result<T, E> { Ok(value:T); Err(error:E); }",
			"class ResultTools {",
			"    public static function propagate<T, E>(e:Result<T, E>):T { return switch (e) { case Ok(v): v; case Err(_): throw 0; }; }",
			"}"
		].join("\n");
		var src = [
			"package w03b;",
			"import std.Result;",
			"import std.Result.ResultTools;",
			"import std.RecordCopy;",
			"import std.RecordEq;",
			"import std.RecordStr;",
			"interface ILabel { public function label():String; }",
			"typedef Meter = { value:Int };",
			"typedef Pixel = { value:Int };",
			"enum Shape { Dot; Box(w:Int, h:Int); }",
			"@:dataClass class Point implements ILabel {",
			"    public final x:Int;",
			"    public final y:Int;",
			"    public function new(x:Int, y:Int) { this.x = x; this.y = y; }",
			"    public function label():String { return \"pt\"; }",
			"}",
			"@:valueType class Scalar {",
			"    public final v:Float;",
			"    public function new(v:Float) { this.v = v; }",
			"}",
			"@:sharedHandle class Handle {",
			"    public final id:Int;",
			"    public function new(id:Int) { this.id = id; }",
			"}",
			"class Ops {",
			"    public static function id<T>(x:T):T { return x; }",
			"    public static function rangeSum(n:Int):Int {",
			"        var acc = 0;",
			"        for (i in 0...n) {",
			"            acc = acc + i;",
			"        }",
			"        return acc;",
			"    }",
			"    public static function loops(n:Int):Int {",
			"        var i = 0;",
			"        while (i < n) { i = i + 1; }",
			"        do { i = i - 1; } while (i > 0);",
			"        return i;",
			"    }",
			"    public static function area(s:Shape):Int {",
			"        return switch (s) {",
			"            case Dot: 0;",
			"            case Box(w, h): w * h;",
			"        };",
			"    }",
			"    public static function casts(i:Int, p:Point, arr:Array<Int>):Float {",
			"        var f:Float = cast(i, Float);",
			"        var lbl:ILabel = cast(p, ILabel);",
			"        var ro:std.ReadOnlyArray<Int> = cast(arr, std.ReadOnlyArray<Int>);",
			"        var back:Point = cast(lbl, Point);",
			"        return f + back.x + ro.length;",
			"    }",
			"    public static function records(p:Point):String {",
			"        var p2 = RecordCopy.copy(p, x = 7);",
			"        var same = RecordEq.eq(p, p2);",
			"        return same ? RecordStr.str(p2) : RecordStr.str(p);",
			"    }",
			"    public static function prop(r:Result<Int, String>):Result<Int, String> {",
			"        var v = ResultTools.propagate(r);",
			"        return Ok(v + 1);",
			"    }",
			"    public static function nullCheck(m:Null<Meter>, px:Pixel):Int {",
			"        if (m == null) return px.value;",
			"        return m.value + px.value;",
			"    }",
			"}"
		].join("\n");

		var diags:Array<Diagnostic> = [];
		var resAst = parseSource(resultSrc, "std/Result.hx", new HashMap<String, String>(), diags);
		var appAst = parseSource(src, "w03b/App.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([resAst, appAst], diags);

		var ir = LowerToBir.lower(prog);
		switch (bir.BirVerify.verifyProgram(ir)) {
			case Err(errMsg):
				assertTrue(false, "lowerToBir verify ok, got Err: " + errMsg);
			case Ok(summary):
				assertTrue(summary.declCount >= 9, "lowerToBir declCount >= 9");
				assertTrue(summary.uniqueTypeIdCount == summary.declCount, "lowerToBir unique positive typeIds");
		}

		// Redline 1: distinct nominal typedefs Meter and Pixel have different typeIds
		var meterId = findIrTypedefId(ir, "w03b.Meter");
		var pixelId = findIrTypedefId(ir, "w03b.Pixel");
		assertTrue(meterId > 0, "lowerToBir Meter typedef has positive typeId");
		assertTrue(pixelId > 0, "lowerToBir Pixel typedef has positive typeId");
		assertTrue(meterId != pixelId, "lowerToBir Meter and Pixel keep distinct typeIds (no structural merge)");

		// Redline 3: metadata flags preserved (@:dataClass, @:valueType, @:sharedHandle, @:recordMember)
		var ptFlags = findIrClassMetaFlags(ir, "w03b.Point");
		assertTrue(IrTypeUtil.hasFlag(ptFlags, DeclMetaFlags.DATA_CLASS), "lowerToBir preserves @:dataClass flag");
		assertTrue(IrTypeUtil.hasFlag(ptFlags, DeclMetaFlags.RECORD_MEMBER), "lowerToBir preserves @:recordMember flag");
		var scalarFlags = findIrClassMetaFlags(ir, "w03b.Scalar");
		assertTrue(IrTypeUtil.hasFlag(scalarFlags, DeclMetaFlags.VALUE_TYPE), "lowerToBir preserves @:valueType flag");
		var handleFlags = findIrClassMetaFlags(ir, "w03b.Handle");
		assertTrue(IrTypeUtil.hasFlag(handleFlags, DeclMetaFlags.SHARED_HANDLE), "lowerToBir preserves @:sharedHandle flag");

		// Redline 2: structured control flow preserved (ERangeFor, EWhile/isDoWhile, exhaustive ESwitch)
		var rangeSumBody = findIrStaticMethodBody(ir, "w03b.Ops", "rangeSum");
		assertTrue(rangeSumBody != null && irExprHasRangeFor(rangeSumBody), "lowerToBir preserves ERangeFor");
		var loopsBody = findIrStaticMethodBody(ir, "w03b.Ops", "loops");
		assertTrue(loopsBody != null && irExprHasWhile(loopsBody, false), "lowerToBir preserves EWhile (do=false)");
		assertTrue(loopsBody != null && irExprHasWhile(loopsBody, true), "lowerToBir preserves EWhile (do=true)");
		var areaBody = findIrStaticMethodBody(ir, "w03b.Ops", "area");
		assertTrue(areaBody != null && irExprHasExhaustiveSwitch(areaBody), "lowerToBir preserves exhaustive ESwitch");

		// Redline 3: precomputed CastKind preserved on ECast
		var castsBody = findIrStaticMethodBody(ir, "w03b.Ops", "casts");
		assertTrue(castsBody != null && irExprHasCastKind(castsBody, CKNumericConvert), "lowerToBir computes CKNumericConvert");
		assertTrue(castsBody != null && irExprHasCastKind(castsBody, CKTransparent), "lowerToBir computes CKTransparent");
		assertTrue(castsBody != null && irExprHasCastKind(castsBody, CKArrayBoundary), "lowerToBir computes CKArrayBoundary");
		assertTrue(castsBody != null && irExprHasCastKind(castsBody, CKDowncast), "lowerToBir computes CKDowncast");

		// RecordCopy / RecordEq / RecordStr / ResultTools.propagate lowered cleanly
		var recordsBody = findIrStaticMethodBody(ir, "w03b.Ops", "records");
		assertTrue(recordsBody != null, "lowerToBir lowers RecordCopy/RecordEq/RecordStr");
		var propBody = findIrStaticMethodBody(ir, "w03b.Ops", "prop");
		assertTrue(propBody != null && irExprHasSwitch(propBody), "lowerToBir lowers ResultTools.propagate to ESwitch");

		// Byte-identical JSONL round-trip: encode -> decode -> encode
		var encoded1 = BirCodec.encodeProgram(ir);
		switch (BirCodec.decodeProgram(encoded1)) {
			case Err(decErr):
				assertTrue(false, "lowerToBir BirCodec.decodeProgram ok, got Err: " + decErr);
			case Ok(decoded):
				var encoded2 = BirCodec.encodeProgram(decoded);
				assertEqStr(encoded2, encoded1, "lowerToBir BirCodec encode -> decode -> encode byte-identical");
				switch (bir.BirVerify.verifyProgram(decoded)) {
					case Err(vErr):
						assertTrue(false, "lowerToBir decoded verify ok, got Err: " + vErr);
					case Ok(_):
						assertTrue(true, "lowerToBir decoded verify ok");
				}
		}
	}

	static function testLowerToBirUnqualifiedEnumCtorsAndTrace():Void {
		var defsSrc = [
			"package qc;",
			"enum Color { Red; Green; Blue; }",
			"enum Geo { Point; Circle(r:Int); }"
		].join("\n");
		var appSrc = [
			"package qc;",
			"class Demo {",
			"    public static function run():Void {",
			"        var c = Red;",
			"        var g = Circle(5);",
			"        var arr = [Red, Green];",
			"        trace(\"hi\");",
			"    }",
			"}"
		].join("\n");

		var diags:Array<Diagnostic> = [];
		var defsAst = parseSource(defsSrc, "qc/Defs.hx", new HashMap<String, String>(), diags);
		var appAst = parseSource(appSrc, "qc/Demo.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([defsAst, appAst], diags);

		var ir = LowerToBir.lower(prog);
		switch (bir.BirVerify.verifyProgram(ir)) {
			case Err(errMsg):
				assertTrue(false, "lowerToBir enum+trace verify ok, got Err: " + errMsg);
			case Ok(_):
				assertTrue(true, "lowerToBir enum+trace verify ok");
		}

		// Verify 0 synthetic __extern__ declarations for enum ctors or trace.
		var mi = 0;
		var leakedCtors = 0;
		var leakedTrace = 0;
		while (mi < ir.modules.length) {
			var mod = ir.modules[mi];
			if (mod.name == LowerToBir.EXTERN_MODULE_NAME) {
				var di = 0;
				while (di < mod.decls.length) {
					var name = switch (mod.decls[di]) {
						case IDClass(d): d.fullName;
						case IDInterface(d): d.fullName;
						case IDEnum(d): d.fullName;
						case IDAbstract(d): d.fullName;
						case IDTypedef(d): d.fullName;
					};
					if (name == "Red" || name == "Green" || name == "Blue" || name == "Point" || name == "Circle") {
						leakedCtors = leakedCtors + 1;
					}
					if (name == "trace") {
						leakedTrace = leakedTrace + 1;
					}
					di = di + 1;
				}
			}
			mi = mi + 1;
		}
		assertTrue(leakedCtors == 0, "lowerToBir no enum ctors in __extern__");
		assertTrue(leakedTrace == 0, "lowerToBir no trace in __extern__");

		var runBody = findIrStaticMethodBody(ir, "qc.Demo", "run");
		assertTrue(runBody != null && irExprHasStaticField(runBody, "qc.Color", "Red"), "lowerToBir lowers Red to qc.Color.Red");
		assertTrue(runBody != null && irExprHasStaticField(runBody, "qc.Geo", "Circle"), "lowerToBir lowers Circle(5) to qc.Geo.Circle");
		assertTrue(runBody != null && irExprHasStaticField(runBody, "haxe.Log", "trace"), "lowerToBir lowers trace to haxe.Log.trace");

		var encoded1 = BirCodec.encodeProgram(ir);
		switch (BirCodec.decodeProgram(encoded1)) {
			case Err(decErr):
				assertTrue(false, "lowerToBir enum+trace decode ok, got Err: " + decErr);
			case Ok(decoded):
				var encoded2 = BirCodec.encodeProgram(decoded);
				assertEqStr(encoded2, encoded1, "lowerToBir enum+trace BirCodec round-trip byte-identical");
		}
	}

	static function testGuardedAndTupleSwitchLowering():Void {
		var src = [
			"package sw;",
			"enum Pair {",
			"    A;",
			"    B;",
			"    C(x:Int);",
			"    D(y:Int);",
			"}",
			"class Demo {",
			"    public static function guarded(p:Pair):Bool {",
			"        return switch (p) {",
			"            case C(x) if (x > 10): true;",
			"            case _: false;",
			"        };",
			"    }",
			"    public static function tupleMatch(a:Pair, b:Pair):Int {",
			"        return switch ([a, b]) {",
			"            case [A, B]: 1;",
			"            case [C(x), D(y)]: x + y;",
			"            case _: 0;",
			"        };",
			"    }",
			"}"
		].join("\n");

		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "sw/Demo.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var errCount = 0;
		var di = 0;
		while (di < diags.length) {
			if (diags[di].severity == typer.Source.DiagSeverity.DSError) {
				errCount = errCount + 1;
			}
			di = di + 1;
		}
		assertTrue(errCount == 0, "guarded+tuple switch has 0 type errors");

		var ir = LowerToBir.lower(prog);
		switch (bir.BirVerify.verifyProgram(ir)) {
			case Err(errMsg):
				assertTrue(false, "guarded+tuple switch verify ok, got Err: " + errMsg);
			case Ok(_):
				assertTrue(true, "guarded+tuple switch verify ok");
		}

		var guardedBody = findIrStaticMethodBody(ir, "sw.Demo", "guarded");
		assertTrue(guardedBody != null && irExprHasIf(guardedBody), "guarded switch lowers to EIf chain");
		assertTrue(guardedBody != null && !irExprHasSwitch(guardedBody), "guarded switch does not lower to bare ESwitch");
		assertTrue(guardedBody != null && irExprHasEnumParamInCond(guardedBody), "guarded switch checks bound enum param in condition");

		var tupleBody = findIrStaticMethodBody(ir, "sw.Demo", "tupleMatch");
		assertTrue(tupleBody != null && irExprHasIf(tupleBody), "tuple switch lowers to EIf chain");
		assertTrue(tupleBody != null && !irExprHasSwitch(tupleBody), "tuple switch does not lower to ESwitch with null cases");
	}

	static function irExprHasIf(e:IrExpr):Bool {
		return switch (e.kind) {
			case EIf(_, _, _): true;
			case EReturn(v): v != null && irExprHasIf(v);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (irExprHasIf(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case _: false;
		};
	}

	static function irExprHasEnumParamInCond(e:IrExpr):Bool {
		return switch (e.kind) {
			case EIf(cond, thenB, elseB):
				irExprContainsEnumParam(cond) || irExprHasEnumParamInCond(thenB) || (elseB != null && irExprHasEnumParamInCond(elseB));
			case EReturn(v): v != null && irExprHasEnumParamInCond(v);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (irExprHasEnumParamInCond(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case _: false;
		};
	}

	static function irExprContainsEnumParam(e:IrExpr):Bool {
		return switch (e.kind) {
			case EEnumParameter(_, _, _, _): true;
			case EBinOp(_, l, r): irExprContainsEnumParam(l) || irExprContainsEnumParam(r);
			case EUnOp(_, _, inner): irExprContainsEnumParam(inner);
			case EField(target, _, _): irExprContainsEnumParam(target);
			case ECall(callee, args):
				if (irExprContainsEnumParam(callee)) return true;
				var i = 0;
				while (i < args.length) {
					if (irExprContainsEnumParam(args[i])) return true;
					i = i + 1;
				}
				false;
			case _: false;
		};
	}

	static function irExprHasStaticField(e:IrExpr, ownerFullName:String, fieldName:String):Bool {
		return switch (e.kind) {
			case EField(target, name, true):
				var hit = (name == fieldName) && switch (target.kind) {
					case ETypeExpr(n): n == ownerFullName;
					case _: false;
				};
				hit || irExprHasStaticField(target, ownerFullName, fieldName);
			case EField(target, _, false):
				irExprHasStaticField(target, ownerFullName, fieldName);
			case ECall(callee, args):
				irExprHasStaticField(callee, ownerFullName, fieldName) || irAnyHasStaticField(args, ownerFullName, fieldName);
			case EArrayDecl(elems):
				irAnyHasStaticField(elems, ownerFullName, fieldName);
			case EVar(_, init):
				init != null && irExprHasStaticField(init, ownerFullName, fieldName);
			case EBlock(stmts):
				irAnyHasStaticField(stmts, ownerFullName, fieldName);
			case _: false;
		};
	}

	static function irAnyHasStaticField(items:Array<IrExpr>, ownerFullName:String, fieldName:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (irExprHasStaticField(items[i], ownerFullName, fieldName)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function findIrTypedefId(ir:IrProgram, fullName:String):Int {
		var mi = 0;
		while (mi < ir.modules.length) {
			var decls = ir.modules[mi].decls;
			var di = 0;
			while (di < decls.length) {
				switch (decls[di]) {
					case IDTypedef(d) if (d.fullName == fullName): return d.typeId;
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return 0;
	}

	static function findIrClassMetaFlags(ir:IrProgram, fullName:String):Int {
		var mi = 0;
		while (mi < ir.modules.length) {
			var decls = ir.modules[mi].decls;
			var di = 0;
			while (di < decls.length) {
				switch (decls[di]) {
					case IDClass(d) if (d.fullName == fullName): return d.metaFlags;
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return 0;
	}

	static function findIrStaticMethodBody(ir:IrProgram, clsName:String, methodName:String):Null<IrExpr> {
		var mi = 0;
		while (mi < ir.modules.length) {
			var decls = ir.modules[mi].decls;
			var di = 0;
			while (di < decls.length) {
				switch (decls[di]) {
					case IDClass(d) if (d.fullName == clsName):
						var fi = 0;
						while (fi < d.statics.length) {
							if (d.statics[fi].name == methodName) {
								switch (d.statics[fi].kind) {
									case IFKMethod(fn): return fn.body;
									case IFKVar(_, _):
								}
							}
							fi = fi + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return null;
	}

	static function irExprHasRangeFor(e:IrExpr):Bool {
		return switch (e.kind) {
			case ERangeFor(_, _, _, _): true;
			case EBlock(stmts): irAnyStmt(stmts, 1);
			case _: false;
		};
	}

	static function irExprHasWhile(e:IrExpr, isDo:Bool):Bool {
		return switch (e.kind) {
			case EWhile(_, _, d): d == isDo;
			case EBlock(stmts): irAnyStmt(stmts, isDo ? 3 : 2);
			case _: false;
		};
	}

	static function irExprHasExhaustiveSwitch(e:IrExpr):Bool {
		return switch (e.kind) {
			case ESwitch(_, _, _, ex): ex;
			case EReturn(v): v != null && irExprHasExhaustiveSwitch(v);
			case EBlock(stmts): irAnyStmt(stmts, 4);
			case _: false;
		};
	}

	static function irExprHasSwitch(e:IrExpr):Bool {
		return switch (e.kind) {
			case ESwitch(_, _, _, _): true;
			case EVar(_, init): init != null && irExprHasSwitch(init);
			case EReturn(v): v != null && irExprHasSwitch(v);
			case EBlock(stmts): irAnyStmt(stmts, 5);
			case _: false;
		};
	}

	static function irExprHasCastKind(e:IrExpr, target:CastKind):Bool {
		return switch (e.kind) {
			case ECast(inner, _, ck): ck == target || irExprHasCastKind(inner, target);
			case EVar(_, init): init != null && irExprHasCastKind(init, target);
			case EReturn(v): v != null && irExprHasCastKind(v, target);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (irExprHasCastKind(stmts[i], target)) return true;
					i = i + 1;
				}
				false;
			case _: false;
		};
	}

	static function testAbstractCtorInModuleLowering():Void {
		var src = [
			"package demo;",
			"abstract FontFaceId(String) {",
			"    private function new(value:String) {",
			"        this = value;",
			"    }",
			"    public static function of(value:String):FontFaceId {",
			"        return new FontFaceId(value);",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "demo/ReplayableFontBackend.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var errCount = 0;
		var di = 0;
		while (di < diags.length) {
			if (diags[di].severity == typer.Source.DiagSeverity.DSError) errCount = errCount + 1;
			di = di + 1;
		}
		assertTrue(errCount == 0, "abstract ctor in module has 0 type errors");
		var ir = LowerToBir.lower(prog);
		switch (bir.BirVerify.verifyProgram(ir)) {
			case Ok(_): assertTrue(true, "abstract ctor in module passes BirVerify");
			case Err(msg): assertTrue(false, "abstract ctor BirVerify failed: " + msg);
		}
	}

	static function testDataTablesBuildLowering():Void {
		var src = [
			"package boring;",
			"@:build(DataTables.rangesField(\"samples/data/synthetic-word-ranges.txt\", \"RANGES\"))",
			"class SampleRanges {",
			"    public static function first():Int { return RANGES[0]; }",
			"}",
			"@:build(DataTables.codeUnitsField(\"samples/data/synthetic-payload-text.txt\", \"TEXT_UNITS\"))",
			"class SampleText {",
			"    public static function count():Int { return TEXT_UNITS.length; }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "boring/SampleTables.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var errCount = 0;
		var di = 0;
		while (di < diags.length) {
			if (diags[di].severity == typer.Source.DiagSeverity.DSError) errCount = errCount + 1;
			di = di + 1;
		}
		assertTrue(errCount == 0, "DataTables @:build lowering has 0 type errors");
		var ir = LowerToBir.lower(prog);
		assertTrue(ir.modules.length >= 1, "DataTables lowered module present");
		var mod = ir.modules[0];
		assertTrue(mod.dataTables.length == 2, "DataTables populates mod.dataTables with 2 tables");
		assertTrue(mod.dataTables[0].name == "RANGES" && mod.dataTables[0].intValues.length > 0, "RANGES table populated");
		assertTrue(mod.dataTables[1].name == "TEXT_UNITS" && mod.dataTables[1].intValues.length > 0, "TEXT_UNITS table populated");
		switch (bir.BirVerify.verifyProgram(ir)) {
			case Ok(_): assertTrue(true, "DataTables lowered IR passes BirVerify");
			case Err(msg): assertTrue(false, "DataTables BirVerify failed: " + msg);
		}
	}

	static function testUnicodePropertyTablesBuildLowering():Void {
		var files = new HashMap<String, String>();
		files.set("engine-haxe/data/line-break-class-ranges.txt", "# synth\n0041 005A 0002\n0061 007A 0002\n");
		files.set("engine-haxe/data/grapheme-break-ranges.txt", "0041 005A 0001\n");
		files.set("engine-haxe/data/font-script-class-ranges.txt", "0041 007A 0001\n");
		files.set("engine-haxe/data/latin-uppercase-ranges.txt", "0041 005A 0001\n");
		files.set("engine-haxe/data/script-ranges.txt", "0041 007A 4C61746E\n");
		var res = BuildTableLowering.buildUnicodePropertyTables(function(p:String):Null<String> {
			return files.get(p);
		});
		assertTrue(res.error == null, "UnicodePropertyTables synth build succeeds");
		assertTrue(res.offsets.length == 9, "UnicodePropertyTables emits 9 column offsets");
		assertTrue(res.offsets[0].name == "GROUPS" && res.offsets[0].value == 0, "UnicodePropertyTables GROUPS starts at 0");
		assertTrue(res.data.length > 0, "UnicodePropertyTables DATA is non-empty");
		var scriptsOff = res.offsets[8].value;
		assertTrue(res.data[scriptsOff] == 0 && res.data[scriptsOff + 1] == 0x4C61746E, "UnicodePropertyTables SCRIPTS records Latn tag");

		var badFiles = new HashMap<String, String>();
		badFiles.set("engine-haxe/data/line-break-class-ranges.txt", "0041 005A 0002\n0050 0060 0003\n");
		var badRes = BuildTableLowering.buildUnicodePropertyTables(function(p:String):Null<String> {
			return badFiles.get(p);
		});
		assertTrue(badRes.error != null, "UnicodePropertyTables rejects overlapping range");
	}

	static function testHyphenationTablesBuildLowering():Void {
		var tex = [
			"% comment line",
			"\\patterns{",
			"  .ach4 % inline comment",
			"  ab1c",
			"  ab2c",
			"}",
			"\\hyphenation{",
			"  As-so-ciate",
			"  ta-ble",
			"}"
		].join("\n");
		var res = BuildTableLowering.buildHyphenationTables(tex, "synth.tex");
		assertTrue(res.error == null, "HyphenationTables synth build succeeds");
		assertTrue(res.patternUnits.length > 0, "HyphenationTables PATTERN_UNITS non-empty");
		assertTrue(res.exceptionUnits.length > 0, "HyphenationTables EXCEPTION_UNITS non-empty");
		var patStr = decodeUnits(res.patternUnits);
		var excStr = decodeUnits(res.exceptionUnits);
		assertTrue(patStr == ".ach4\nab2c", "HyphenationTables sorts patterns and later token wins");
		assertTrue(excStr == "as-so-ciate\nta-ble", "HyphenationTables lowercases and sorts exceptions");

		var badDigits = BuildTableLowering.buildHyphenationTables("\\patterns{ a12b }", "bad.tex");
		assertTrue(badDigits.error != null, "HyphenationTables rejects adjacent level digits");
		var badAscii = BuildTableLowering.buildHyphenationTables("\\patterns{ caf\u00e9 }", "bad2.tex");
		assertTrue(badAscii.error != null, "HyphenationTables rejects non-ASCII");
	}

	static function decodeUnits(units:Array<Int>):String {
		var buf = new std.StringBuf();
		var i = 0;
		while (i < units.length) {
			buf.addChar(units[i]);
			i = i + 1;
		}
		return buf.toString();
	}

	static function testParagraphRequestFieldsMacroBuildLowering():Void {
		var reqSrc = [
			"package org.tiqian.protocol;",
			"typedef ParagraphRequest = {",
			"    var zebra:String;",
			"    var alpha:Int;",
			"    var middle:Bool;",
			"}"
		].join("\n");
		var fieldsSrc = [
			"package org.tiqian.protocol;",
			"@:build(org.tiqian.protocol.ParagraphRequestFieldsMacro.build())",
			"class ParagraphRequestFields {",
			"    public static function first():String { return NAMES[0]; }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast1 = parseSource(reqSrc, "org/tiqian/protocol/ParagraphRequest.hx", new HashMap<String, String>(), diags);
		var ast2 = parseSource(fieldsSrc, "org/tiqian/protocol/ParagraphRequestFields.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast1, ast2], diags);
		var errCount = 0;
		var di = 0;
		while (di < diags.length) {
			if (diags[di].severity == typer.Source.DiagSeverity.DSError) errCount = errCount + 1;
			di = di + 1;
		}
		assertTrue(errCount == 0, "ParagraphRequestFieldsMacro lowering has 0 type errors");
		var foundNames = false;
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var ti = 0;
			while (ti < mod.types.length) {
				switch (mod.types[ti]) {
					case TTDClass(cls):
						if (cls.name == "ParagraphRequestFields") {
							var si = 0;
							while (si < cls.statics.length) {
								var sf = cls.statics[si];
								if (sf.name == "NAMES" && sf.isFinal && sf.init != null) {
									switch (sf.init.kind) {
										case TArrayDecl(elems):
											if (elems.length == 3) {
												switch (elems[0].kind) {
													case TConst(TCString(s0)):
														if (s0 == "zebra") {
															switch (elems[1].kind) {
																case TConst(TCString(s1)):
																	switch (elems[2].kind) {
																		case TConst(TCString(s2)):
																			foundNames = s1 == "alpha" && s2 == "middle";
																		case _:
																	}
																case _:
															}
														}
													case _:
												}
											}
										case _:
									}
								}
								si = si + 1;
							}
						}
					case _:
				}
				ti = ti + 1;
			}
			mi = mi + 1;
		}
		assertTrue(foundNames, "ParagraphRequestFieldsMacro emits NAMES in declaration order");
		var ir = LowerToBir.lower(prog);
		switch (bir.BirVerify.verifyProgram(ir)) {
			case Ok(_): assertTrue(true, "ParagraphRequestFieldsMacro IR passes BirVerify");
			case Err(msg): assertTrue(false, "ParagraphRequestFieldsMacro BirVerify failed: " + msg);
		}
	}

	static function irExprHasTypeExprField(e:IrExpr, targetName:String, fieldName:String, wantStatic:Bool):Bool {
		return switch (e.kind) {
			case EField(target, fn, isStatic):
				var matchSelf = switch (target.kind) {
					case ETypeExpr(tn): tn == targetName && fn == fieldName && isStatic == wantStatic;
					case _: false;
				};
				matchSelf || irExprHasTypeExprField(target, targetName, fieldName, wantStatic);
			case ECall(callee, args):
				var found = irExprHasTypeExprField(callee, targetName, fieldName, wantStatic);
				var ai = 0;
				while (!found && ai < args.length) {
					found = irExprHasTypeExprField(args[ai], targetName, fieldName, wantStatic);
					ai = ai + 1;
				}
				found;
			case EBlock(stmts):
				var found = false;
				var si = 0;
				while (!found && si < stmts.length) {
					found = irExprHasTypeExprField(stmts[si], targetName, fieldName, wantStatic);
					si = si + 1;
				}
				found;
			case EVar(_, init):
				init != null ? irExprHasTypeExprField(init, targetName, fieldName, wantStatic) : false;
			case EReturn(v):
				v != null ? irExprHasTypeExprField(v, targetName, fieldName, wantStatic) : false;
			case EIf(c, t, el):
				irExprHasTypeExprField(c, targetName, fieldName, wantStatic)
				|| irExprHasTypeExprField(t, targetName, fieldName, wantStatic)
				|| (el != null && irExprHasTypeExprField(el, targetName, fieldName, wantStatic));
			case EBinOp(_, l, r):
				irExprHasTypeExprField(l, targetName, fieldName, wantStatic)
				|| irExprHasTypeExprField(r, targetName, fieldName, wantStatic);
			case ESwitch(subj, cases, def, _):
				var found = irExprHasTypeExprField(subj, targetName, fieldName, wantStatic);
				var ci = 0;
				while (!found && ci < cases.length) {
					found = irExprHasTypeExprField(cases[ci].body, targetName, fieldName, wantStatic);
					ci = ci + 1;
				}
				found || (def != null && irExprHasTypeExprField(def, targetName, fieldName, wantStatic));
			case _:
				false;
		};
	}

	static function testStaticFlagAndMathNotShadowedByEnumCtor():Void {
		var resultSrc = [
			"package std;",
			"enum Result<T, E> { Ok(value:T); Err(error:E); }",
			"class ResultTools {",
			"    public static function propagate<T, E>(e:Result<T, E>):T { return switch (e) { case Ok(v): v; case Err(_): throw 0; }; }",
			"}"
		].join("\n");
		var enumSrc = [
			"package demo.font;",
			"enum BaselineClass {",
			"    Alphabetic;",
			"    Math;",
			"}"
		].join("\n");
		var useSrc = [
			"package demo.calc;",
			"import std.Result;",
			"import std.Result.ResultTools;",
			"class Calc {",
			"    public static function bump(r:Result<Float, String>):Result<Float, String> {",
			"        var v = ResultTools.propagate(r);",
			"        return Ok(Math.max(v, Math.floor(v)));",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast0 = parseSource(resultSrc, "std/Result.hx", new HashMap<String, String>(), diags);
		var ast1 = parseSource(enumSrc, "demo/font/BaselineClass.hx", new HashMap<String, String>(), diags);
		var ast2 = parseSource(useSrc, "demo/calc/Calc.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast0, ast1, ast2], diags);
		var ir = LowerToBir.lower(prog);
		var sawResultErrStatic = false;
		var sawResultErrNonStatic = false;
		var sawMathMaxStatic = false;
		var sawBaselineMath = false;
		var mi = 0;
		while (mi < ir.modules.length) {
			var mod = ir.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						if (cls.fullName == "demo.calc.Calc") {
							var allFields = cls.fields.concat(cls.statics);
							var fi = 0;
							while (fi < allFields.length) {
								switch (allFields[fi].kind) {
									case IFKMethod(fn):
										if (fn.body != null) {
											if (irExprHasTypeExprField(fn.body, "std.Result", "Err", true)) sawResultErrStatic = true;
											if (irExprHasTypeExprField(fn.body, "std.Result", "Err", false)) sawResultErrNonStatic = true;
											if (irExprHasTypeExprField(fn.body, "Math", "max", true)) sawMathMaxStatic = true;
											if (irExprHasTypeExprField(fn.body, "demo.font.BaselineClass", "Math", true)) sawBaselineMath = true;
										}
									case _:
								}
								fi = fi + 1;
							}
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(sawResultErrStatic && !sawResultErrNonStatic, "propagate() lowers std.Result.Err with isStatic=true");
		assertTrue(sawMathMaxStatic && !sawBaselineMath, "Math.max is not shadowed by unrelated enum constructor BaselineClass.Math");
	}

	static function testUsingExtModuleFieldsAndAbstractInline():Void {
		var tierSrc = [
			"package demo.layout;",
			"enum Tier {",
			"    Whitespace;",
			"    Emergency;",
			"}",
			"class TierPriority {",
			"    public static function priority(t:Tier):Int {",
			"        return switch (t) { case Whitespace: 0; case Emergency: 1; };",
			"    }",
			"}"
		].join("\n");
		var unitSrc = [
			"package demo.units;",
			"abstract Em(Float) {",
			"    public function new(v:Float) { this = v; }",
			"    public inline function count():Float { return this; }",
			"    public function toPx(emPx:Float):Float { return this * emPx; }",
			"}"
		].join("\n");
		var callerSrc = [
			"package demo.app;",
			"using demo.layout.Tier.TierPriority;",
			"import demo.layout.Tier;",
			"import demo.units.Em;",
			"function helper(x:Int):Int { return x + 1; }",
			"class Runner {",
			"    public static function run(t:Tier, e:Em):Float {",
			"        var p = t.priority();",
			"        var h = helper(p);",
			"        return e.toPx(h) + e.count();",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast0 = parseSource(tierSrc, "demo/layout/Tier.hx", new HashMap<String, String>(), diags);
		var ast1 = parseSource(unitSrc, "demo/units/Em.hx", new HashMap<String, String>(), diags);
		var ast2 = parseSource(callerSrc, "demo/app/Runner.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast0, ast1, ast2], diags);
		var ir = LowerToBir.lower(prog);
		var sawPriorityStatic = false;
		var sawToPxStatic = false;
		var sawHelperFieldsStatic = false;
		var sawCountCall = false;
		var mi = 0;
		while (mi < ir.modules.length) {
			var mod = ir.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						if (cls.fullName == "demo.app.Runner") {
							var fi = 0;
							while (fi < cls.statics.length) {
								switch (cls.statics[fi].kind) {
									case IFKMethod(fn):
										if (fn.body != null) {
											if (irExprHasTypeExprField(fn.body, "demo.layout._Tier.TierPriority", "priority", true)
												|| irExprHasTypeExprField(fn.body, "demo.layout.TierPriority", "priority", true)) {
												sawPriorityStatic = true;
											}
											if (irExprHasTypeExprField(fn.body, "demo.units._Em.Em_Impl_", "toPx", true)) {
												sawToPxStatic = true;
											}
											if (irExprHasTypeExprField(fn.body, "demo.app._Runner.Runner_Fields_", "helper", true)) {
												sawHelperFieldsStatic = true;
											}
											if (irExprHasTypeExprField(fn.body, "demo.units._Em.Em_Impl_", "count", true)) {
												sawCountCall = true;
											}
										}
									case _:
								}
								fi = fi + 1;
							}
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(sawPriorityStatic, "using static extension on enum lowers to static call");
		assertTrue(sawToPxStatic, "abstract instance method lowers to _Impl_ static call");
		assertTrue(sawHelperFieldsStatic, "module-level helper resolves to _Fields_ static call");
		assertTrue(!sawCountCall, "inline identity abstract method is elided without calling _Impl_.count");
	}

	static function testSortedMapBuilderQueries():Void {
		var src = [
			"package demo;",
			"class BuilderCheck {",
			"    public static function run(b:std.SortedMapBuilder<String, Int>):Int {",
			"        var n = b.size();",
			"        var ok = b.has(\"a\");",
			"        var v = b.get(\"a\");",
			"        if (ok && v != null) {",
			"            return n + v;",
			"        }",
			"        return n;",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "demo/BuilderCheck.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var errCount = 0;
		var i = 0;
		while (i < diags.length) {
			if (diags[i].severity == typer.Source.DiagSeverity.DSError) {
				errCount = errCount + 1;
			}
			i = i + 1;
		}
		assertTrue(errCount == 0, "SortedMapBuilder.get/has/size typecheck cleanly");
		var ir = LowerToBir.lower(prog);
		assertTrue(ir.modules.length >= 1, "SortedMapBuilder query module lowers to BIR");
	}

	static function testRuntimeSortedTableAndNullEq():Void {
		var src = [
			"package demo;",
			"import runtime.SortedTable;",
			"class TableCheck {",
			"    public static function build():runtime.SortedTable.SortedMapTable<String, Array<Int>> {",
			"        final b = SortedTable.mapBuilder(SortedTable.compareStrings);",
			"        b.put(\"k\", [1, 2]);",
			"        return b.build();",
			"    }",
			"    public static function lookup(t:runtime.SortedTable.SortedMapTable<String, Array<Int>>, ?x:Null<Int>):Int {",
			"        final v = t.get(\"k\");",
			"        if (v != null) {",
			"            return v.length + (x == null ? 0 : x);",
			"        }",
			"        return 0;",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "demo/TableCheck.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var errCount = 0;
		var i = 0;
		while (i < diags.length) {
			if (diags[i].severity == typer.Source.DiagSeverity.DSError) {
				errCount = errCount + 1;
			}
			i = i + 1;
		}
		assertTrue(errCount == 0, "runtime.SortedTable mapBuilder/compareStrings/get typecheck cleanly");
		var ir = LowerToBir.lower(prog);
		var jsonl = bir.BirCodec.encodeProgram(ir);
		assertTrue(jsonl.indexOf("\"k\":\"error\"") < 0, "runtime.SortedTable + null equality lowers with zero BIR error types");
	}

	static function testEnumDefaultArgsAndValueTypeStaticAccess():Void {
		var src = [
			"package demo;",
			"enum TagKind { Alpha; Beta; }",
			"@:valueType abstract TagId(String) {",
			"    public var value(get, never):String;",
			"    inline function get_value():String return this;",
			"    public inline function new(s:String) { this = s; }",
			"}",
			"class WaveMCheck {",
			"    public var kind:TagKind;",
			"    public function new(kind:TagKind = TagKind.Alpha) {",
			"        this.kind = kind;",
			"    }",
			"    public static function readTag(id:TagId):String {",
			"        return id.value;",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "demo/WaveMCheck.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var errCount = 0;
		var i = 0;
		while (i < diags.length) {
			if (diags[i].severity == typer.Source.DiagSeverity.DSError) {
				errCount = errCount + 1;
			}
			i = i + 1;
		}
		assertTrue(errCount == 0, "Wave4uc5mTyperFixes typechecks cleanly");
		var ir = LowerToBir.lower(prog);
		var sawEnumDefault = false;
		var sawStaticThisLeak = false;
		var mi = 0;
		while (mi < ir.modules.length) {
			var di = 0;
			while (di < ir.modules[mi].decls.length) {
				switch (ir.modules[mi].decls[di]) {
					case IDClass(cls) if (cls.fullName == "demo.WaveMCheck"):
						if (cls.ctor != null) {
							var mti = 0;
							while (mti < cls.ctor.meta.length) {
								if (cls.ctor.meta[mti].name == ":defaultArgs") {
									var pi = 0;
									while (pi < cls.ctor.meta[mti].params.length) {
										if (cls.ctor.meta[mti].params[pi].indexOf("enum:demo.TagKind.Alpha") >= 0) {
											sawEnumDefault = true;
										}
										pi = pi + 1;
									}
								}
								mti = mti + 1;
							}
						}
						var si = 0;
						while (si < cls.statics.length) {
							if (cls.statics[si].name == "readTag") {
								switch (cls.statics[si].kind) {
									case IFKMethod(fn):
										if (fn.body != null) sawStaticThisLeak = irExprHasThis(fn.body);
									case IFKVar(_, _):
								}
							}
							si = si + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(sawEnumDefault, "ctor enum default arg emits :defaultArgs enum:demo.TagKind.Alpha");
		assertTrue(!sawStaticThisLeak, "inline abstract instance getter binds this to receiver, not static ICThis");
	}

	static function irExprHasThis(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICThis): true;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (irExprHasThis(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case EReturn(v): v != null && irExprHasThis(v);
			case EVar(_, init): init != null && irExprHasThis(init);
			case ECall(c, args):
				if (irExprHasThis(c)) return true;
				var i = 0;
				while (i < args.length) {
					if (irExprHasThis(args[i])) return true;
					i = i + 1;
				}
				false;
			case EField(obj, _, _): irExprHasThis(obj);
			case ECast(inner, _): irExprHasThis(inner);
			case _: false;
		};
	}

	static function irAnyStmt(stmts:Array<IrExpr>, mode:Int):Bool {
		var i = 0;
		while (i < stmts.length) {
			var hit = if (mode == 1) {
				irExprHasRangeFor(stmts[i]);
			} else if (mode == 2) {
				irExprHasWhile(stmts[i], false);
			} else if (mode == 3) {
				irExprHasWhile(stmts[i], true);
			} else if (mode == 4) {
				irExprHasExhaustiveSwitch(stmts[i]);
			} else {
				irExprHasSwitch(stmts[i]);
			};
			if (hit) return true;
			i = i + 1;
		}
		return false;
	}

	static function testOversizedIntLiteralAsFloat():Void {
		var src = [
			"package demo;",
			"class BigFloatLit {",
			"    public static function bigValue():Float {",
			"        return 9007199254740992;",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "demo/BigFloatLit.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var errCount = 0;
		var i = 0;
		while (i < diags.length) {
			if (diags[i].severity == typer.Source.DiagSeverity.DSError) {
				errCount = errCount + 1;
			}
			i = i + 1;
		}
		assertTrue(errCount == 0, "OversizedIntLiteralAsFloat typechecks cleanly");
		var ir = LowerToBir.lower(prog);
		var sawFloatConst = false;
		var sawIntConst = false;
		var mi = 0;
		while (mi < ir.modules.length) {
			var di = 0;
			while (di < ir.modules[mi].decls.length) {
				switch (ir.modules[mi].decls[di]) {
					case IDClass(cls) if (cls.fullName == "demo.BigFloatLit"):
						var si = 0;
						while (si < cls.statics.length) {
							if (cls.statics[si].name == "bigValue") {
								switch (cls.statics[si].kind) {
									case IFKMethod(fn) if (fn.body != null):
										switch (fn.body.kind) {
											case EBlock(stmts):
												var bi = 0;
												while (bi < stmts.length) {
													switch (stmts[bi].kind) {
														case EReturn(rv) if (rv != null):
															switch (rv.kind) {
																case EConst(ICFloat(v)):
																	if (v == "9007199254740992") sawFloatConst = true;
																case EConst(ICInt(_)):
																	sawIntConst = true;
																case _:
															}
														case _:
													}
													bi = bi + 1;
												}
											case _:
										}
									case _:
								}
							}
							si = si + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(sawFloatConst, "oversized integer literal in Float context lowers to ICFloat");
		assertTrue(!sawIntConst, "oversized integer literal in Float context does not truncate to ICInt");
	}

	static function testNullableDataClassCopyPreservesOverrides():Void {
		var src = [
			"package demo;",
			"using std.RecordCopy;",
			"@:dataClass class Pair {",
			"    public final a:Int;",
			"    public final b:Int;",
			"    public function new(a:Int, b:Int) {",
			"        this.a = a;",
			"        this.b = b;",
			"    }",
			"}",
			"class NullableCopyCheck {",
			"    public static function bump(p:Null<Pair>):Null<Pair> {",
			"        return p.copy(b = 8);",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "demo/NullableCopyCheck.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var errCount = 0;
		var i = 0;
		while (i < diags.length) {
			if (diags[i].severity == typer.Source.DiagSeverity.DSError) {
				errCount = errCount + 1;
			}
			i = i + 1;
		}
		assertTrue(errCount == 0, "nullable dataClass copy typechecks cleanly");
		var ir = LowerToBir.lower(prog);
		var sawNullGuard = false;
		var sawNewPairWithOverride = false;
		var mi = 0;
		while (mi < ir.modules.length) {
			var di = 0;
			while (di < ir.modules[mi].decls.length) {
				switch (ir.modules[mi].decls[di]) {
					case IDClass(cls) if (cls.fullName == "demo.NullableCopyCheck"):
						var si = 0;
						while (si < cls.statics.length) {
							var m = cls.statics[si];
							if (m.name == "bump") {
								switch (m.kind) {
									case IFKMethod(fn) if (fn.body != null):
										switch (fn.body.kind) {
											case EBlock(stmts):
												var bi = 0;
												while (bi < stmts.length) {
													switch (stmts[bi].kind) {
														case EReturn(rv) if (rv != null):
															switch (rv.kind) {
																case EBlock(innerStmts):
																	var ii = 0;
																	while (ii < innerStmts.length) {
																		switch (innerStmts[ii].kind) {
																			case EIf(_, thenBranch, _):
																				sawNullGuard = true;
																				switch (thenBranch.kind) {
																					case ENew(_, _, args) if (args.length == 2):
																						switch (args[1].kind) {
																							case EConst(ICInt(v)) if (v == 8):
																								sawNewPairWithOverride = true;
																							case _:
																						}
																					case _:
																				}
																			case _:
																		}
																		ii = ii + 1;
																	}
																case _:
															}
														case _:
													}
													bi = bi + 1;
												}
											case _:
										}
									case _:
								}
							}
							si = si + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(sawNullGuard, "nullable dataClass copy lowers with a null guard");
		assertTrue(sawNewPairWithOverride, "nullable dataClass copy preserves field override in ENew");
	}

	static function testStringLiteralCodePropertyFoldsToInt():Void {
		var src = [
			"package t;",
			"class CharCodeSample {",
			"  public static function isDigit(c:Int):Bool {",
			"    return c >= \"0\".code && c <= \"9\".code;",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "t/CharCodeSample.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var bir = LowerToBir.lower(prog);
		var saw48 = false;
		var saw57 = false;
		var sawErr = false;
		function scanExpr(e:bir.IrExpr):Void {
			switch (e.ty) {
				case TError:
					sawErr = true;
				case _:
			}
			switch (e.kind) {
				case EConst(ICInt(v)):
					if (v == 48) saw48 = true;
					if (v == 57) saw57 = true;
				case EBinOp(_, l, r):
					scanExpr(l);
					scanExpr(r);
				case EBlock(stmts):
					var si = 0;
					while (si < stmts.length) {
						scanExpr(stmts[si]);
						si = si + 1;
					}
				case EReturn(v) if (v != null):
					scanExpr(v);
				case _:
			}
		}
		var mi = 0;
		while (mi < bir.modules.length) {
			var di = 0;
			while (di < bir.modules[mi].decls.length) {
				switch (bir.modules[mi].decls[di]) {
					case IDClass(c) if (c.fullName == "t.CharCodeSample"):
						var fi = 0;
						while (fi < c.statics.length) {
							switch (c.statics[fi].kind) {
								case IFKMethod(fn) if (fn.body != null):
									scanExpr(fn.body);
								case _:
							}
							fi = fi + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(!sawErr, "string literal .code produces no TError");
		assertTrue(saw48 && saw57, "string literal .code folds \"0\"->48 and \"9\"->57");
	}

	static function testRefConditionNormalizesToNotNull():Void {
		var src = [
			"package t;",
			"interface Helper { public function label():String; }",
			"class RefCondSample {",
			"  public static function pick(h:Helper):String {",
			"    return h ? h.label() : \"none\";",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "t/RefCondSample.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var bir = LowerToBir.lower(prog);
		var sawBoolCondNeNull = false;
		function checkExpr(e:bir.IrExpr):Void {
			switch (e.kind) {
				case EBlock(stmts):
					var si = 0;
					while (si < stmts.length) {
						checkExpr(stmts[si]);
						si = si + 1;
					}
				case EReturn(v) if (v != null):
					checkExpr(v);
				case EIf(cond, _, _):
					switch (cond.ty) {
						case TBool:
							switch (cond.kind) {
								case EBinOp(BONotEq, _, rhs):
									switch (rhs.kind) {
										case EConst(ICNull):
											sawBoolCondNeNull = true;
										case _:
									}
								case _:
							}
						case _:
					}
				case _:
			}
		}
		var mi = 0;
		while (mi < bir.modules.length) {
			var di = 0;
			while (di < bir.modules[mi].decls.length) {
				switch (bir.modules[mi].decls[di]) {
					case IDClass(c) if (c.fullName == "t.RefCondSample"):
						var fi = 0;
						while (fi < c.statics.length) {
							switch (c.statics[fi].kind) {
								case IFKMethod(fn) if (fn.body != null):
									checkExpr(fn.body);
								case _:
							}
							fi = fi + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(sawBoolCondNeNull, "reference ternary condition normalizes to != null with Bool type");
	}

	static function testStdTestExpectErrAndEqualsFloat():Void {
		var testApiSrc = [
			"package std;",
			"@:native(\"__test_shim\")",
			"extern class Test {",
			"  static function run(id:String, name:String, body:() -> Void):Void;",
			"  static function ok(condition:Bool, message:String = null):Void;",
			"  static function equals<T>(expected:T, actual:T, message:String = null):Void;",
			"  static function equalsFloat(expected:Float, actual:Float, tolerance:Float, message:String = null):Void;",
			"  static function expectErr<T, E>(res:std.Result<T, E>, message:String = null):Null<E>;",
			"  static function fail(message:String):Void;",
			"}"
		].join("\n");
		var sampleSrc = [
			"package t;",
			"import std.Result;",
			"import std.Test;",
			"class TestApiSample {",
			"  public static function check(res:Result<Int, String>):Null<String> {",
			"    Test.equalsFloat(1.0, 1.0001, 0.001, \"approx\");",
			"    return Test.expectErr(res, \"expected err\");",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var testAst = parseSource(testApiSrc, "std/Test.hx", new HashMap<String, String>(), diags);
		var sampleAst = parseSource(sampleSrc, "t/TestApiSample.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([testAst, sampleAst], diags);
		var bir = LowerToBir.lower(prog);
		var sawEqualsFloat = false;
		var sawExpectErr = false;
		var sawErrType = false;
		function scan(e:bir.IrExpr):Void {
			switch (e.ty) {
				case TError:
					sawErrType = true;
				case _:
			}
			switch (e.kind) {
				case EBlock(stmts):
					var si = 0;
					while (si < stmts.length) {
						scan(stmts[si]);
						si = si + 1;
					}
				case EReturn(v) if (v != null):
					scan(v);
				case ECall(callee, args):
					switch (callee.kind) {
						case EField(_, "equalsFloat", _):
							if (args.length == 4) {
								sawEqualsFloat = true;
							}
						case EField(_, "expectErr", _):
							if (args.length == 2) {
								sawExpectErr = true;
							}
						case _:
					}
					scan(callee);
					var ai = 0;
					while (ai < args.length) {
						scan(args[ai]);
						ai = ai + 1;
					}
				case EField(t, _, _):
					scan(t);
				case _:
			}
		}
		var mi = 0;
		while (mi < bir.modules.length) {
			var di = 0;
			while (di < bir.modules[mi].decls.length) {
				switch (bir.modules[mi].decls[di]) {
					case IDClass(c) if (c.fullName == "t.TestApiSample"):
						var fi = 0;
						while (fi < c.statics.length) {
							switch (c.statics[fi].kind) {
								case IFKMethod(fn) if (fn.body != null):
									scan(fn.body);
								case _:
							}
							fi = fi + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(!sawErrType, "std.Test.equalsFloat and expectErr produce no TError");
		assertTrue(sawEqualsFloat, "std.Test.equalsFloat lowers to 4-arg ECall");
		assertTrue(sawExpectErr, "std.Test.expectErr lowers to 2-arg ECall");

		// Also verify BuiltinEnv fallback without loading std/Test.hx.
		var builtins = typer.Builtins.BuiltinEnv.create();
		var eqf = builtins.lookupField("std.Test", "equalsFloat", true);
		var exe = builtins.lookupField("std.Test", "expectErr", true);
		assertTrue(eqf != null, "builtins: std.Test.equalsFloat present");
		assertTrue(exe != null, "builtins: std.Test.expectErr present");
	}

	static function countTyMismatch(diags:Array<Diagnostic>):Int {
		var count = 0;
		var i = 0;
		while (i < diags.length) {
			switch (diags[i].code) {
				case DiagCode.DCTyMismatch:
					count = count + 1;
				case _:
			}
			i = i + 1;
		}
		return count;
	}

	static function testDiscardedUnifyDiagnostics():Void {
		var resultSrc = [
			"package std;",
			"enum Result<T, E> { Ok(value:T); Err(error:E); }",
			"class ResultTools {",
			"  public static function propagate<T, E>(r:Result<T, E>):T { return null; }",
			"  public static function propagateWith<T, E, E2>(r:Result<T, E>, mapErr:E->E2):T { return null; }",
			"}"
		].join("\n");

		// 1. ResultTools.propagate error type mismatch (Result<Int, Int> in Result<Int, String> fn)
		var propErrSrc = [
			"package t;",
			"import std.Result;",
			"import std.Result.ResultTools;",
			"class PropErrMismatch {",
			"  public static function run(r:Result<Int, Int>):Result<Int, String> {",
			"    var v:Int = ResultTools.propagate(r);",
			"    return Result.Ok(v);",
			"  }",
			"}"
		].join("\n");
		var d1:Array<Diagnostic> = [];
		var rAst1 = parseSource(resultSrc, "std/Result.hx", new HashMap<String, String>(), d1);
		var pAst1 = parseSource(propErrSrc, "t/PropErrMismatch.hx", new HashMap<String, String>(), d1);
		Typer.typeProgram([rAst1, pAst1], d1);
		assertTrue(countTyMismatch(d1) >= 1, "ResultTools.propagate error mismatch reports DCTyMismatch");

		// 2. ResultTools.propagateWith mapper return type mismatch
		var mapErrSrc = [
			"package t;",
			"import std.Result;",
			"import std.Result.ResultTools;",
			"class MapErrMismatch {",
			"  public static function badMap(e:Int):Bool { return e > 0; }",
			"  public static function run(r:Result<Int, Int>):Result<Int, String> {",
			"    var v:Int = ResultTools.propagateWith(r, badMap);",
			"    return Result.Ok(v);",
			"  }",
			"}"
		].join("\n");
		var d2:Array<Diagnostic> = [];
		var rAst2 = parseSource(resultSrc, "std/Result.hx", new HashMap<String, String>(), d2);
		var pAst2 = parseSource(mapErrSrc, "t/MapErrMismatch.hx", new HashMap<String, String>(), d2);
		Typer.typeProgram([rAst2, pAst2], d2);
		assertTrue(countTyMismatch(d2) >= 1, "ResultTools.propagateWith mapper mismatch reports DCTyMismatch");

		// 3. Assignment (BOAssign) operand mismatch
		var assignSrc = [
			"package t;",
			"class AssignMismatch {",
			"  public static function run():Int {",
			"    var x:Int = 1;",
			"    x = \"nope\";",
			"    return x;",
			"  }",
			"}"
		].join("\n");
		var d3:Array<Diagnostic> = [];
		var pAst3 = parseSource(assignSrc, "t/AssignMismatch.hx", new HashMap<String, String>(), d3);
		Typer.typeProgram([pAst3], d3);
		assertTrue(countTyMismatch(d3) == 1, "BOAssign Int = String reports exactly 1 DCTyMismatch");

		// 4. Bare return in non-Void function
		var bareRetSrc = [
			"package t;",
			"class BareRetMismatch {",
			"  public static function run():Int {",
			"    return;",
			"  }",
			"}"
		].join("\n");
		var d4:Array<Diagnostic> = [];
		var pAst4 = parseSource(bareRetSrc, "t/BareRetMismatch.hx", new HashMap<String, String>(), d4);
		Typer.typeProgram([pAst4], d4);
		assertTrue(countTyMismatch(d4) == 1, "bare return in Int fn reports exactly 1 DCTyMismatch");

		// 5. Expected-type mismatch on call result
		var callRetSrc = [
			"package t;",
			"class CallRetMismatch {",
			"  public static function getStr():String { return \"hi\"; }",
			"  public static function run():Int {",
			"    var n:Int = getStr();",
			"    return n;",
			"  }",
			"}"
		].join("\n");
		var d5:Array<Diagnostic> = [];
		var pAst5 = parseSource(callRetSrc, "t/CallRetMismatch.hx", new HashMap<String, String>(), d5);
		Typer.typeProgram([pAst5], d5);
		assertTrue(countTyMismatch(d5) == 1, "call result String -> Int reports exactly 1 DCTyMismatch");

		// 6. Valid matching cases produce zero DCTyMismatch
		var okSrc = [
			"package t;",
			"import std.Result;",
			"import std.Result.ResultTools;",
			"class UnifyOk {",
			"  public static function okMap(e:Int):String { return \"e\"; }",
			"  public static function run(r:Result<Int, Int>):Result<Int, String> {",
			"    var v:Int = ResultTools.propagateWith(r, okMap);",
			"    var x:Int = 1;",
			"    x = v;",
			"    return Result.Ok(x);",
			"  }",
			"}"
		].join("\n");
		var d6:Array<Diagnostic> = [];
		var rAst6 = parseSource(resultSrc, "std/Result.hx", new HashMap<String, String>(), d6);
		var pAst6 = parseSource(okSrc, "t/UnifyOk.hx", new HashMap<String, String>(), d6);
		Typer.typeProgram([rAst6, pAst6], d6);
		assertTrue(countTyMismatch(d6) == 0, "matching Result/assign/call produces zero DCTyMismatch");
	}

	static function testForwardGenericTypedefInstantiation():Void {
		var src = [
			"package t;",
			"class Holder {",
			"  public var boxed:Box<Int>;",
			"  public var nested:Wrapper<String>;",
			"  public function new(b:Box<Int>, w:Wrapper<String>) {",
			"    this.boxed = b;",
			"    this.nested = w;",
			"  }",
			"  public static function readValue(b:Box<Int>):Int {",
			"    return b.value;",
			"  }",
			"  public static function run():Int {",
			"    var b:Box<Int> = { value: 42 };",
			"    var w:Wrapper<String> = { item: { value: \"ok\" } };",
			"    var s:String = w.item.value;",
			"    return readValue(b) + s.length;",
			"  }",
			"}",
			"typedef Wrapper<U> = { item:Box<U> };",
			"typedef Box<T> = { value:T };"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "t/ForwardGenericTypedef.hx", new HashMap<String, String>(), diags);
		Typer.typeProgram([ast], diags);
		var errCount = 0;
		var i = 0;
		while (i < diags.length) {
			if (diags[i].severity == DSError) {
				errCount = errCount + 1;
			}
			i = i + 1;
		}
		assertTrue(errCount == 0, "forward-referenced generic typedef instantiates and unifies with 0 errors");
	}

	static function testReadOnlyArrayTernaryAndPropagate():Void {
		var resultSrc = [
			"package std;",
			"enum Result<T, E> { Ok(value:T); Err(error:E); }",
			"class ResultTools {",
			"  public static function propagate<T, E>(r:Result<T, E>):T { return null; }",
			"}"
		].join("\n");
		var testSrc = [
			"package t;",
			"import std.ReadOnlyArray;",
			"import std.Result;",
			"import std.Result.ResultTools;",
			"class ItemA { public function new() {} }",
			"class ItemB { public function new() {} }",
			"class OptHolder {",
			"  public final a:ReadOnlyArray<Int>;",
			"  public final b:ReadOnlyArray<ItemA>;",
			"  public final c:ReadOnlyArray<ItemB>;",
			"  public function new(?a:Array<Int>, ?b:Array<ItemA>, ?c:Array<ItemB>) {",
			"    this.a = a == null ? [] : a;",
			"    this.b = b == null ? [] : b;",
			"    this.c = c == null ? [] : c;",
			"  }",
			"}",
			"class Sample {",
			"  static function expectEq<T>(expected:T, actual:T):Void {}",
			"  static function makeRoInt():ReadOnlyArray<Int> { return [1, 2]; }",
			"  static function makeBoolRes():Result<Bool, String> { return Ok(true); }",
			"  static function makeItemBRes():Result<ItemB, String> { return Ok(new ItemB()); }",
			"  public static function run(?feats:ReadOnlyArray<String>, ?objs:Map<Int, String>, ?nums:Array<Float>):Result<Bool, String> {",
			"    var arr:Array<String> = [\"a\"];",
			"    var ro:ReadOnlyArray<String> = arr;",
			"    var chosen:ReadOnlyArray<String> = feats == null ? [] : feats;",
			"    var m = objs == null ? new Map() : objs;",
			"    var optNums:Null<ReadOnlyArray<Float>> = nums;",
			"    expectEq(([] : ReadOnlyArray<Int>), makeRoInt());",
			"    if (chosen.length > 0 && optNums != null) {",
			"      ResultTools.propagate(makeBoolRes());",
			"    }",
			"    var h = new OptHolder(null, [ResultTools.propagate(makeItemBRes())]);",
			"    return Ok(ro.length + m.keys().hasNext().toString().length + h.c.length >= 0);",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var resAst = parseSource(resultSrc, "std/Result.hx", new HashMap<String, String>(), diags);
		var sampleAst = parseSource(testSrc, "t/Sample.hx", new HashMap<String, String>(), diags);
		Typer.typeProgram([resAst, sampleAst], diags);
		var errCount = 0;
		var i = 0;
		while (i < diags.length) {
			if (diags[i].severity == DSError) {
				errCount = errCount + 1;
				printLine("  unexpected diag: " + diags[i].message);
			}
			i = i + 1;
		}
		assertTrue(errCount == 0, "ReadOnlyArray/ternary/Map/propagate/optional-arg skipping produce 0 errors");
	}

	static function testOptionalParamMetadataInBir():Void {
		var src = [
			"package t;",
			"enum Kind { A; B; }",
			"class OptMeta {",
			"  public static function f(req:Int, ?opt:String, def:Bool = false, n:Int = 42, f:Float = 1.5, s:String = \"hi\", k:Kind = Kind.B):Int {",
			"    return req + (opt == null ? 0 : opt.length) + (def ? 1 : 0) + n + (f > 0 ? 1 : 0) + s.length + (k == Kind.B ? 1 : 0);",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "t/OptMeta.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var ir = LowerToBir.lower(prog);
		var found = false;
		var mi = 0;
		while (mi < ir.modules.length) {
			var mod = ir.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						if (cls.fullName == "t.OptMeta") {
							var si = 0;
							while (si < cls.statics.length) {
								var sf = cls.statics[si];
								if (sf.name == "f") {
									switch (sf.kind) {
										case IFKMethod(fn):
											found = true;
											assertTrue(fn.args.length == 7, "opt-meta: 7 params");
											assertTrue(fn.args[0].isOptional != true, "opt-meta: req param isOptional != true");
											assertTrue(fn.args[0].defaultExpr == null, "opt-meta: req param defaultExpr == null");
											assertTrue(fn.args[1].isOptional == true, "opt-meta: ?opt param isOptional == true");
											assertTrue(fn.args[1].defaultExpr == null, "opt-meta: ?opt param defaultExpr == null");
											assertTrue(fn.args[2].isOptional == true, "opt-meta: defaulted bool param isOptional == true");
											assertTrue(fn.args[2].defaultExpr != null, "opt-meta: defaulted bool param has defaultExpr");
											assertTrue(fn.args[3].defaultExpr != null, "opt-meta: defaulted int param has defaultExpr");
											assertTrue(fn.args[4].defaultExpr != null, "opt-meta: defaulted float param has defaultExpr");
											assertTrue(fn.args[5].defaultExpr != null, "opt-meta: defaulted string param has defaultExpr");
											assertTrue(fn.args[6].defaultExpr != null, "opt-meta: defaulted enum param has defaultExpr");
											switch (fn.args[2].defaultExpr.kind) {
												case EConst(ICBool(false)):
												case _: assertTrue(false, "opt-meta: bool default is ICBool(false)");
											}
											switch (fn.args[3].defaultExpr.kind) {
												case EConst(ICInt(42)):
												case _: assertTrue(false, "opt-meta: int default is ICInt(42)");
											}
											switch (fn.args[6].defaultExpr.kind) {
												case EField(_, "B", true):
												case _: assertTrue(false, "opt-meta: enum default is EField(_, B, true)");
											}
										case IFKVar(_, _):
									}
								}
								si = si + 1;
							}
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(found, "opt-meta: found t.OptMeta.f in lowered BIR");
		var jsonl = bir.BirCodec.encodeProgram(ir);
		assertTrue(jsonl.indexOf("\"isOptional\":true") >= 0, "opt-meta: encoded BIR JSONL contains isOptional:true");
		assertTrue(jsonl.indexOf("\"defaultExpr\":") >= 0, "opt-meta: encoded BIR JSONL contains defaultExpr");
		switch (bir.BirCodec.decodeProgram(jsonl)) {
			case Err(msg):
				assertTrue(false, "opt-meta: decode round-trip failed: " + msg);
			case Ok(decoded):
				var reenc = bir.BirCodec.encodeProgram(decoded);
				assertEqStr(reenc, jsonl, "opt-meta: BIR JSONL round-trip with defaultExpr is idempotent");
		}
	}

	static function collectTNewArgs(e:TypedExpr, clsSuffix:String, out:Array<Array<TypedExpr>>):Void {
		switch (e.kind) {
			case TNew(clsName, _, args):
				if (clsName == clsSuffix || StringTools.endsWith(clsName, "." + clsSuffix)) {
					out.push(args);
				}
				var i = 0;
				while (i < args.length) {
					collectTNewArgs(args[i], clsSuffix, out);
					i = i + 1;
				}
			case TBlock(stmts):
				for (s in stmts) collectTNewArgs(s, clsSuffix, out);
			case TVar(_, init):
				if (init != null) collectTNewArgs(init, clsSuffix, out);
			case TReturn(val):
				if (val != null) collectTNewArgs(val, clsSuffix, out);
			case TCall(callee, args):
				collectTNewArgs(callee, clsSuffix, out);
				for (a in args) collectTNewArgs(a, clsSuffix, out);
			case TArrayDecl(elems):
				for (el in elems) collectTNewArgs(el, clsSuffix, out);
			case _:
		}
	}

	static function collectTCallArgs(e:TypedExpr, methodName:String, out:Array<Array<TypedExpr>>):Void {
		switch (e.kind) {
			case TCall(callee, args):
				switch (callee.kind) {
					case TField(_, name, _) if (name == methodName):
						out.push(args);
					case _:
				}
				collectTCallArgs(callee, methodName, out);
				for (a in args) collectTCallArgs(a, methodName, out);
			case TBlock(stmts):
				for (s in stmts) collectTCallArgs(s, methodName, out);
			case TVar(_, init):
				if (init != null) collectTCallArgs(init, methodName, out);
			case TReturn(val):
				if (val != null) collectTCallArgs(val, methodName, out);
			case TNew(_, _, args):
				for (a in args) collectTCallArgs(a, methodName, out);
			case TArrayDecl(elems):
				for (el in elems) collectTCallArgs(el, methodName, out);
			case _:
		}
	}

	static function isTCNull(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TConst(TCNull): true;
			case _: false;
		};
	}

	static function testOptionalArgSkipExactPositions():Void {
		var enumSrc = [
			"package other;",
			"enum RubyKind { Pinyin; Zhuyin; }"
		].join("\n");
		var src = [
			"package t;",
			"import other.*;",
			"class RubySpan {",
			"  public function new(base:String, reading:String, ?notes:Array<String>, kind:RubyKind = RubyKind.Pinyin, ?locale:Null<String>) {}",
			"}",
			"class LineBreakSpan {",
			"  public function new() {}",
			"}",
			"class TextContent {",
			"  public function new(text:String, ?rubySpans:Array<RubySpan>, ?breakSpans:Array<LineBreakSpan>) {}",
			"}",
			"class OptSkipTest {",
			"  public static function make(a:String, ?opt1:Array<RubySpan>, ?opt2:Array<LineBreakSpan>, kind:RubyKind = RubyKind.Pinyin):Int {",
			"    return a.length;",
			"  }",
			"  public static function run():Void {",
			"    var tc = new TextContent(\"ab\", null, [new LineBreakSpan()]);",
			"    var tcSkip = new TextContent(\"ab\", [new LineBreakSpan()]);",
			"    var rs = new RubySpan(\"z\", \"zhong\", Pinyin);",
			"    var r1 = make(\"x\", [new LineBreakSpan()]);",
			"    var r2 = make(\"x\", Pinyin);",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var enumAst = parseSource(enumSrc, "other/RubyKind.hx", new HashMap<String, String>(), diags);
		var ast = parseSource(src, "t/OptSkipTest.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([enumAst, ast], diags);
		var errCount = 0;
		for (d in diags) {
			if (d.severity == DSError) {
				errCount = errCount + 1;
				printLine("  opt-skip diag: " + d.message);
			}
		}
		assertTrue(errCount == 0, "opt-skip: 0 errors");

		var runBody:Null<TypedExpr> = null;
		for (mod in prog.modules) {
			for (td in mod.types) {
				switch (td) {
					case TTDClass(cls) if (cls.fullName == "t.OptSkipTest"):
						for (f in cls.statics) {
							if (f.name == "run") {
								switch (f.kind) {
									case TFKMethod(fn): runBody = fn.body;
									case _:
								}
							}
						}
					case _:
				}
			}
		}
		assertTrue(runBody != null, "opt-skip: found OptSkipTest.run body");
		if (runBody == null) return;

		var tcNews:Array<Array<TypedExpr>> = [];
		collectTNewArgs(runBody, "TextContent", tcNews);
		assertTrue(tcNews.length == 2, "opt-skip: found 2 TextContent TNew nodes");
		assertTrue(tcNews[0].length == 3, "opt-skip: TextContent(text, null, [LineBreakSpan]) has 3 args");
		assertTrue(isTCNull(tcNews[0][1]), "opt-skip: TextContent arg[1] is null");
		assertTrue(!isTCNull(tcNews[0][2]), "opt-skip: TextContent arg[2] is non-null array");
		assertTrue(tcNews[1].length == 3, "opt-skip: TextContent(text, [LineBreakSpan]) aligned to 3 args");
		assertTrue(isTCNull(tcNews[1][1]), "opt-skip: TextContent skipped arg[1] inserted null");
		assertTrue(!isTCNull(tcNews[1][2]), "opt-skip: TextContent skipped arg[2] is [LineBreakSpan]");

		var rsNews:Array<Array<TypedExpr>> = [];
		collectTNewArgs(runBody, "RubySpan", rsNews);
		assertTrue(rsNews.length == 1, "opt-skip: found 1 RubySpan TNew node");
		assertTrue(rsNews[0].length == 4, "opt-skip: RubySpan(base, reading, Pinyin) aligned to 4 args");
		assertTrue(isTCNull(rsNews[0][2]), "opt-skip: RubySpan arg[2] inserted null for ?notes:Array<String>");
		assertTrue(!isTCNull(rsNews[0][3]), "opt-skip: RubySpan arg[3] is RubyKind.Pinyin");

		var makeCalls:Array<Array<TypedExpr>> = [];
		collectTCallArgs(runBody, "make", makeCalls);
		assertTrue(makeCalls.length == 2, "opt-skip: found 2 make TCall nodes");
		assertTrue(makeCalls[0].length == 3, "opt-skip: make(x, [LineBreakSpan]) aligned to 3 args");
		assertTrue(isTCNull(makeCalls[0][1]), "opt-skip: make arg[1] inserted null");
		assertTrue(!isTCNull(makeCalls[0][2]), "opt-skip: make arg[2] is [LineBreakSpan]");
		assertTrue(makeCalls[1].length == 4, "opt-skip: make(x, Pinyin) aligned to 4 args");
		assertTrue(isTCNull(makeCalls[1][1]) && isTCNull(makeCalls[1][2]), "opt-skip: make inserted nulls at [1] and [2]");
		assertTrue(!isTCNull(makeCalls[1][3]), "opt-skip: make arg[3] is RubyKind.Pinyin");
	}

	static function countDowncasts(e:bir.IrAst.IrExpr):Int {
		var c = 0;
		switch (e.kind) {
			case ECast(inner, _, CKDowncast):
				c = c + 1 + countDowncasts(inner);
			case ECast(inner, _, _):
				c = c + countDowncasts(inner);
			case EBlock(stmts):
				for (s in stmts) c = c + countDowncasts(s);
			case EVar(_, init):
				if (init != null) c = c + countDowncasts(init);
			case EReturn(val):
				if (val != null) c = c + countDowncasts(val);
			case ECall(callee, args):
				c = c + countDowncasts(callee);
				for (a in args) c = c + countDowncasts(a);
			case ENew(_, _, args):
				for (a in args) c = c + countDowncasts(a);
			case EArrayDecl(elems):
				for (el in elems) c = c + countDowncasts(el);
			case EField(target, _, _):
				c = c + countDowncasts(target);
			case EBinOp(_, l, r):
				c = c + countDowncasts(l) + countDowncasts(r);
			case EIf(cond, th, el):
				c = c + countDowncasts(cond) + countDowncasts(th) + (el != null ? countDowncasts(el) : 0);
			case _:
		}
		return c;
	}

	static function testNullToNonNullDowncastLowering():Void {
		var src = [
			"package t;",
			"class Box {",
			"  public var x:Int;",
			"  public function new(x:Int) { this.x = x; }",
			"}",
			"class Holder {",
			"  public function new(b:Box) {}",
			"}",
			"class OptHolder {",
			"  public function new(?b:Box, flag:Bool = false) {}",
			"}",
			"class NullLowerTest {",
			"  public static function takeBox(b:Box):Int { return b.x; }",
			"  public static function takeOptBox(?b:Box, flag:Bool = false):Int { return b != null ? b.x : (flag ? 1 : 0); }",
			"  public static function retNonNull(m:Null<Box>):Box { return m; }",
			"  public static function varInit(m:Null<Box>):Int { var b:Box = m; return b.x; }",
			"  public static function arrElem(m:Null<Box>):Int { var a:Array<Box> = [m]; return a.length; }",
			"  public static function callArg(m:Null<Box>):Int { return takeBox(m); }",
			"  public static function newArg(m:Null<Box>):Holder { return new Holder(m); }",
			"  public static function optCallArg(m:Null<Box>, f:Null<Bool>):Int { return takeOptBox(m, f); }",
			"  public static function optNewArg(m:Null<Box>, f:Null<Bool>):OptHolder { return new OptHolder(m, f); }",
			"  public static function fieldRecv(m:Null<Box>):Int { return m.x; }",
			"  public static function arrAssign(m:Null<Box>, out:Array<Box>):Void { out[0] = m; }",
			"  public static function nullCmp(m:Null<Box>):Bool { return m == null || m != null; }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var ast = parseSource(src, "t/NullLowerTest.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([ast], diags);
		var ir = LowerToBir.lower(prog);
		var found:HashMap<String, Int> = new HashMap<String, Int>();
		for (mod in ir.modules) {
			for (d in mod.decls) {
				switch (d) {
					case IDClass(cls) if (cls.fullName == "t.NullLowerTest"):
						for (sf in cls.statics) {
							switch (sf.kind) {
								case IFKMethod(fn) if (fn.body != null):
									found.set(sf.name, countDowncasts(fn.body));
								case _:
							}
						}
					case _:
				}
			}
		}
		assertTrue(found.get("retNonNull") == 1, "null-lower: retNonNull emits 1 CKDowncast");
		assertTrue(found.get("varInit") == 1, "null-lower: varInit emits 1 CKDowncast");
		assertTrue(found.get("arrElem") == 1, "null-lower: arrElem emits 1 CKDowncast");
		assertTrue(found.get("callArg") == 1, "null-lower: callArg emits 1 CKDowncast");
		assertTrue(found.get("newArg") == 1, "null-lower: newArg emits 1 CKDowncast");
		assertTrue(found.get("optCallArg") == 0, "null-lower: optCallArg emits 0 CKDowncasts");
		assertTrue(found.get("optNewArg") == 0, "null-lower: optNewArg emits 0 CKDowncasts");
		assertTrue(found.get("fieldRecv") == 1, "null-lower: fieldRecv emits 1 CKDowncast");
		assertTrue(found.get("arrAssign") == 1, "null-lower: arrAssign emits 1 CKDowncast");
		assertTrue(found.get("nullCmp") == 0, "null-lower: nullCmp (== / != null) emits 0 CKDowncasts");
	}

	static function testEnumEqAndCommonInterfaceArray():Void {
		// 1. Unqualified enum constructor resolved via expected type in == / !=
		// 2. Heterogeneous array literal of classes sharing an interface unifies to Array<Iface>
		// 3. Type.createEnum returns the concrete enum type
		var srcReason = [
			"package t.enumcore;",
			"enum Reason {",
			"  AutoWrap;",
			"  HardBreak;",
			"}"
		].join("\n");
		var srcUse = [
			"package t.enumuse;",
			"import t.enumcore.*;",
			"interface Runner {",
			"  public function name():String;",
			"}",
			"class RunnerA implements Runner {",
			"  public function new() {}",
			"  public function name():String { return \"a\"; }",
			"}",
			"class RunnerB implements Runner {",
			"  public function new() {}",
			"  public function name():String { return \"b\"; }",
			"}",
			"class RunnerC implements Runner {",
			"  public function new() {}",
			"  public function name():String { return \"c\"; }",
			"}",
			"class UseTest {",
			"  public static function eqRight(r:Reason):Bool { return r == AutoWrap; }",
			"  public static function neRight(r:Reason):Bool { return r != HardBreak; }",
			"  public static function eqLeft(r:Reason):Bool { return AutoWrap == r; }",
			"  public static function eqNull(r:Null<Reason>):Bool { return r == AutoWrap; }",
			"  public static function runners():Array<Runner> {",
			"    var xs = [new RunnerA(), new RunnerB(), new RunnerC()];",
			"    return xs;",
			"  }",
			"  public static function mixedOrder(first:Runner):Array<Runner> {",
			"    var xs = [new RunnerA(), first];",
			"    return xs;",
			"  }",
			"  public static function makeReason(n:String):Reason {",
			"    return Type.createEnum(Reason, n);",
			"  }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var astReason = parseSource(srcReason, "t/enumcore/Reason.hx", new HashMap<String, String>(), diags);
		var astUse = parseSource(srcUse, "t/enumuse/UseTest.hx", new HashMap<String, String>(), diags);
		var prog = Typer.typeProgram([astReason, astUse], diags);
		var ir = LowerToBir.lower(prog);

		var errCount = 0;
		var di = 0;
		while (di < diags.length) {
			if (diags[di].severity == DSError) {
				errCount = errCount + 1;
			}
			di = di + 1;
		}
		assertEqInt(errCount, 0, "enum-eq-and-iface-array: 0 typer errors");

		var eqRightOk = false;
		var neRightOk = false;
		var eqLeftOk = false;
		var eqNullOk = false;
		var runnersTy = "";
		var mixedTy = "";
		var makeReasonTy = "";
		var fmtTy = function(t:IrType):String {
			return switch (t) {
				case TEnum(n, _): n;
				case TInterface(n, _): n;
				case TClass(n, ps) if (ps.length == 1):
					switch (ps[0]) {
						case TInterface(inn, _): n + "<" + inn + ">";
						case TClass(cn, _): n + "<" + cn + ">";
						case TEnum(en, _): n + "<" + en + ">";
						case _: n + "<?>";
					}
				case TClass(n, _): n;
				case _: "other";
			};
		};
		for (mod in ir.modules) {
			for (d in mod.decls) {
				switch (d) {
					case IDClass(cls) if (cls.fullName == "t.enumuse.UseTest"):
						for (sf in cls.statics) {
							switch (sf.kind) {
								case IFKMethod(fn) if (fn.body != null):
									var bodyExpr = fn.body;
									switch (bodyExpr.kind) {
										case EBlock(stmts) if (stmts.length == 1):
											bodyExpr = stmts[0];
										case _:
									}
									switch (bodyExpr.kind) {
										case EReturn(ret) if (ret != null):
											if (sf.name == "eqRight") {
												switch (ret.kind) {
													case EBinOp(BOEq, _, rhs):
														eqRightOk = fmtTy(rhs.ty) == "t.enumcore.Reason";
													case _:
												}
											} else if (sf.name == "neRight") {
												switch (ret.kind) {
													case EBinOp(BONotEq, _, rhs):
														neRightOk = fmtTy(rhs.ty) == "t.enumcore.Reason";
													case _:
												}
											} else if (sf.name == "eqLeft") {
												switch (ret.kind) {
													case EBinOp(BOEq, lhs, _):
														eqLeftOk = fmtTy(lhs.ty) == "t.enumcore.Reason";
													case _:
												}
											} else if (sf.name == "eqNull") {
												switch (ret.kind) {
													case EBinOp(BOEq, _, rhs):
														eqNullOk = fmtTy(rhs.ty) == "t.enumcore.Reason";
													case _:
												}
											} else if (sf.name == "makeReason") {
												makeReasonTy = fmtTy(ret.ty);
											}
										case EBlock(stmts) if (stmts.length > 0):
											switch (stmts[0].kind) {
												case EVar(v, _):
													if (sf.name == "runners") {
														runnersTy = fmtTy(v.ty);
													} else if (sf.name == "mixedOrder") {
														mixedTy = fmtTy(v.ty);
													}
												case _:
											}
										case _:
									}
								case _:
							}
						}
					case _:
				}
			}
		}
		assertTrue(eqRightOk, "enum-eq: r == AutoWrap resolves RHS to t.enumcore.Reason");
		assertTrue(neRightOk, "enum-eq: r != HardBreak resolves RHS to t.enumcore.Reason");
		assertTrue(eqLeftOk, "enum-eq: AutoWrap == r resolves LHS to t.enumcore.Reason");
		assertTrue(eqNullOk, "enum-eq: Null<Reason> == AutoWrap resolves RHS to t.enumcore.Reason");
		assertEqStr(runnersTy, "Array<t.enumuse.Runner>", "iface-array: [RunnerA, RunnerB, RunnerC] unifies to Array<Runner>");
		assertEqStr(mixedTy, "Array<t.enumuse.Runner>", "iface-array: [RunnerA, Runner] unifies to Array<Runner>");
		assertEqStr(makeReasonTy, "t.enumcore.Reason", "createEnum: Type.createEnum(Reason, n) types as Reason");
	}

	static function testMacroMethodsOmittedFromBir():Void {
		var resultSrc = [
			"package t.macrofilter;",
			"class Tools {",
			"    public static function helper(x:Int):Int { return x + 1; }",
			"    public static macro function propagate(expr:Dynamic):Dynamic {",
			"        var id = nextTempId++;",
			"        return {expr: new EConst(new CIdent('ok_' + id)), pos: expr.pos};",
			"    }",
			"}"
		].join("\n");
		var diags:Array<Diagnostic> = [];
		var prog = Typer.typeProgram([
			parseSource(resultSrc, "t/macrofilter/Tools.hx", new HashMap<String, String>(), diags)
		], diags);
		var ir = LowerToBir.lower(prog);
		var foundTools = false;
		var foundHelper = false;
		var foundPropagate = false;
		var mi = 0;
		while (mi < ir.modules.length) {
			var m = ir.modules[mi];
			var di = 0;
			while (di < m.decls.length) {
				switch (m.decls[di]) {
					case IDClass(c) if (c.fullName == "t.macrofilter.Tools"):
						foundTools = true;
						for (sf in c.statics) {
							if (sf.name == "helper") foundHelper = true;
							if (sf.name == "propagate") foundPropagate = true;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		assertTrue(foundTools, "macro-omit: IR contains t.macrofilter.Tools");
		assertTrue(foundHelper, "macro-omit: IR keeps non-macro static helper");
		assertTrue(!foundPropagate, "macro-omit: IR omits macro static propagate");
	}

	static function testModuleLoaderFileDedup():Void {
		var loader = new ModuleLoader(["samples", "samples/haxe"]);
		var first = loader.registerFile("haxe.crypto.Sha256", "samples/haxe/crypto/Sha256.hx");
		var second = loader.registerFile("crypto.Sha256", "samples/haxe/../haxe/crypto/Sha256.hx");
		assertTrue(loader.moduleCount() == 1, "module-loader: deduplicates identical normalized file across classpaths");
		assertTrue(second.fileIdx == first.fileIdx, "module-loader: returns existing entry when file path matches");
		assertTrue(second.modulePath == "haxe.crypto.Sha256", "module-loader: preserves first registered modulePath");
	}

	static function testUnifierCommonTypeMismatchReturnsError():Void {
		var scope = new Scope();
		var unifier = new Unifier(scope);
		var merged = unifier.commonType(Ty.TyInt, Ty.TyString);
		var isErr = switch (merged) {
			case TyError: true;
			case _: false;
		};
		assertTrue(isErr, "unifier commonType returns TyError on incompatible Int vs String");
	}
}

package typer;

import haxe.io.Bytes;
import std.HashMap;
import std.Result;
import typer.Ast.FileAst;
import typer.Ast.TypeDecl;
import typer.BirEmitter.BirEmitOptions;
import typer.BirVerify.BirSummary;
import typer.Source.DiagCode;
import typer.Source.Diagnostic;
import typer.Source.LineIndex;
import typer.Token.Token;
import typer.Token.TokenKind;
import typer.TypedAst.TypedClassDecl;
import typer.TypedAst.TypedEnumDecl;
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
		testTyperAndPatternChecker();
		testValidator();
		testBirRoundTripAndCorruption();

		printLine("TyperTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw new haxe.Exception("TyperTests failed: " + Std.string(failed));
			#end
		}
	}

	static function printLine(msg:String):Void {
		#if sys
		Sys.println(msg);
		#else
		trace(msg);
		#end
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
			+ "\t\tvar ys = xs.map(function(x) return x + 1);\n"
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
}

package brbr.targets.dart.ast;

import bir.IrTypes.FloatRole;
import brbr.host.HostIo;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;

private class DartTestCounts {
	public var passed:Int;
	public var failed:Int;

	public function new() {
		passed = 0;
		failed = 0;
	}
}

class DartPrinterTests {
	public static function main():Void {
		var c = new DartTestCounts();
		var failures = runAllWithCounts(c);
		if (failures > 0) {
			HostIo.printLine("FAILURES: " + Std.string(failures));
			throw "DartPrinterTests failed: " + Std.string(failures);
		}
		HostIo.printLine("ALL " + Std.string(c.passed) + " DART PRINTER TESTS PASSED");
	}

	public static function runAll():Int {
		var c = new DartTestCounts();
		return runAllWithCounts(c);
	}

	static function runAllWithCounts(c:DartTestCounts):Int {
		testTypes(c);
		testPrecedence(c);
		testStringEscaping(c);
		testExprExt(c);
		testStmtAndStmtExt(c);
		testDeclExtAndModule(c);
		return c.failed;
	}

	static function assertEq(c:DartTestCounts, label:String, actual:String, expected:String):Void {
		if (actual == expected) {
			c.passed = c.passed + 1;
		} else {
			c.failed = c.failed + 1;
			HostIo.printLine("FAIL [" + label + "]\n  expected: " + expected + "\n  actual:   " + actual);
		}
	}

	static function assertContains(c:DartTestCounts, label:String, haystack:String, needle:String):Void {
		if (haystack.indexOf(needle) >= 0) {
			c.passed = c.passed + 1;
		} else {
			c.failed = c.failed + 1;
			HostIo.printLine("FAIL [" + label + "]\n  missing substring: " + needle + "\n  in:\n" + haystack);
		}
	}

	static function ex(kind:TExprKind<DartStmtExt, DartExprExt, DartTyExt>):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(kind, CoreAst.int32Type(), CoreAst.emptySpan());
	}

	static function id(name:String):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return ex(EIdent(name));
	}

	static function intLit(v:String):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return ex(ELit(TLInt(v, 32, true)));
	}

	static function strLit(s:String):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return ex(ELit(TLString(s)));
	}

	static function testTypes(c:DartTestCounts):Void {
		assertEq(c, "void", DartPrinterType.printType(CoreAst.voidType()), "void");
		assertEq(c, "bool", DartPrinterType.printType(CoreAst.boolType()), "bool");
		assertEq(c, "int32", DartPrinterType.printType(CoreAst.int32Type()), "int");
		assertEq(c, "uint64", DartPrinterType.printType(CoreAst.uint64Type()), "int");
		assertEq(c, "float64", DartPrinterType.printType(CoreAst.floatType(64, FloatRole.FRValue)), "double");
		assertEq(c, "string", DartPrinterType.printType(CoreAst.stringType()), "String");
		assertEq(c, "bytes", DartPrinterType.printType(CoreAst.bytesType()), "Uint8List");
		assertEq(c, "never", DartPrinterType.printType(CoreAst.neverType()), "Never");
		assertEq(c, "nullable", DartPrinterType.printType(CoreAst.nullableType(CoreAst.int32Type())), "int?");
		assertEq(c, "nullableVoid", DartPrinterType.printType(CoreAst.nullableType(CoreAst.voidType())), "void");
		assertEq(c, "array", DartPrinterType.printType(CoreAst.arrayType(CoreAst.stringType(), false)), "List<String>");
		assertEq(c, "tuple1", DartPrinterType.printType(TTyTuple([CoreAst.int32Type()])), "(int,)");
		assertEq(c, "tuple2", DartPrinterType.printType(TTyTuple([CoreAst.int32Type(), CoreAst.stringType()])), "(int, String)");
		assertEq(c, "result", DartPrinterType.printType(CoreAst.resultType(CoreAst.int32Type(), CoreAst.stringType())), "BoringResult<int, String>");
		assertEq(c, "fnType", DartPrinterType.printType(TTyFn([
			{name: "a", ty: CoreAst.int32Type(), isOptional: false},
			{name: "b", ty: CoreAst.stringType(), isOptional: true}
		], CoreAst.boolType())), "bool Function(int a, [String b])");
		assertEq(c, "futureOr", DartPrinterType.printType(TTyExt(DTFutureOr(CoreAst.int32Type()))), "FutureOr<int>");
		assertEq(c, "recordMixed", DartPrinterType.printType(TTyExt(DTRecord(
			[CoreAst.int32Type()],
			[{name: "label", ty: CoreAst.stringType()}]
		))), "(int, {String label})");
		assertEq(c, "dtFunction", DartPrinterType.printType(TTyExt(DTFunction(
			[CoreAst.int32Type()],
			[{name: "ok", ty: CoreAst.boolType(), required: true}],
			CoreAst.voidType()
		))), "void Function(int, {required bool ok})");
		assertEq(c, "typeParams", DartPrinterType.printTypeParams([
			{name: "T", bounds: []},
			{name: "U", bounds: [TTyNamed("Comparable", "Comparable", [TTyParam("U")])]}
		]), "<T, U extends Comparable<U>>");
	}

	static function testPrecedence(c:DartTestCounts):Void {
		// as / is / is! at level 8 (ANone), below bitwise (9..11), shifts (12), add (13), mul (14)
		var castX = ex(ECast(id("x"), CoreAst.int32Type(), TCNumeric));
		assertEq(c, "castInAdd", DartPrinterExpr.printExpr(ex(EBinary(TBAdd, castX, intLit("1")))), "(x as int) + 1");
		assertEq(c, "castInMul", DartPrinterExpr.printExpr(ex(EBinary(TBMul, intLit("2"), castX))), "2 * (x as int)");
		assertEq(c, "castInBitAnd", DartPrinterExpr.printExpr(ex(EBinary(TBBitAnd, castX, intLit("255")))), "(x as int) & 255");
		assertEq(c, "castInShift", DartPrinterExpr.printExpr(ex(EBinary(TBShl, castX, intLit("1")))), "(x as int) << 1");
		var isX = ex(EExt(DEIsCheck(id("a"), CoreAst.int32Type(), false)));
		assertEq(c, "chainedIs", DartPrinterExpr.printExpr(ex(EExt(DEIsCheck(isX, CoreAst.boolType(), false)))), "(a is int) is bool");
		assertEq(c, "isNot", DartPrinterExpr.printExpr(ex(EExt(DEIsCheck(id("a"), CoreAst.stringType(), true)))), "a is! String");
		// ?? is ALeft at level 4
		var coalAB = ex(EExt(DEIfNull(id("a"), id("b"))));
		assertEq(c, "coalesceLeft", DartPrinterExpr.printExpr(ex(EExt(DEIfNull(coalAB, id("c"))))), "a ?? b ?? c");
		var coalBC = ex(EExt(DEIfNull(id("b"), id("c"))));
		assertEq(c, "coalesceRight", DartPrinterExpr.printExpr(ex(EExt(DEIfNull(id("a"), coalBC)))), "a ?? (b ?? c)");
		// Unary token-merge guard
		var negX = ex(EUnary(TUNeg, id("x")));
		assertEq(c, "doubleNeg", DartPrinterExpr.printExpr(ex(EUnary(TUNeg, negX))), "-(-x)");
		// Receiver parens for binary expression
		var addAB = ex(EBinary(TBAdd, id("a"), id("b")));
		assertEq(c, "condAccessRecv", DartPrinterExpr.printExpr(ex(EExt(DEConditionalAccess(addAB, "len")))), "(a + b)?.len");
	}

	static function testStringEscaping(c:DartTestCounts):Void {
		assertEq(c, "escapeDollar", DartPrinterExpr.printExpr(strLit("cost is $100 and ${x}")), "\"cost is \\$100 and \\${x}\"");
		assertEq(c, "escapeControl", DartPrinterExpr.printExpr(strLit("a\\b\"c\nd\re\tf")), "\"a\\\\b\\\"c\\nd\\re\\tf\"");
	}

	static function testExprExt(c:DartTestCounts):Void {
		assertEq(c, "nullAssert", DartPrinterExpr.printExpr(ex(EExt(DENullAssert(id("x"))))), "x!");
		assertEq(c, "prefixedRef", DartPrinterExpr.printExpr(ex(EExt(DEPrefixedRef("runtime", "BoringErr")))), "runtime.BoringErr");
		assertEq(c, "constLit", DartPrinterExpr.printExpr(ex(EExt(DEConstLit(ex(EArrayLit([intLit("1"), intLit("2")])))))), "const [1, 2]");
		var cascade = ex(EExt(DECascade(
			ex(ECall(TCTNew("Builder", []), [])),
			[
				ex(ECall(TCTFreeFunc("add", null), [intLit("1")])),
				ex(ECall(TCTFreeFunc("build", null), []))
			]
		)));
		assertEq(c, "cascade", DartPrinterExpr.printExpr(cascade), "Builder() ..add(1) ..build()");
		var sw = ex(EExt(DESwitchExpr(id("v"), [
			{pattern: DPLit(TLInt("1", 32, true)), value: strLit("one")},
			{pattern: DPWildcard, value: strLit("other")}
		])));
		assertContains(c, "switchExpr", DartPrinterExpr.printExpr(sw), "1 => \"one\",");
		assertContains(c, "switchExprWild", DartPrinterExpr.printExpr(sw), "_ => \"other\"");
	}

	static function testStmtAndStmtExt(c:DartTestCounts):Void {
		var w = new SourceWriter();
		DartPrinterStmt.printStmt(w, SExt(DSLateVar("cache", CoreAst.stringType(), null)));
		DartPrinterStmt.printStmt(w, SExt(DSLateVar("total", CoreAst.int32Type(), intLit("0"))));
		DartPrinterStmt.printStmt(w, SExt(DSSwitchPattern(
			id("res"),
			[
				{
					pattern: DPObject("runtime", "BoringErr", [{name: "error", pattern: DPBind("error", true)}]),
					guard: ex(EBinary(TBNotEq, id("error"), ex(ELit(TLNull)))),
					body: [SReturn(id("error"), CoreAst.emptySpan())]
				},
				{
					pattern: DPOr([DPLit(TLInt("0", 32, true)), DPLit(TLInt("1", 32, true))]),
					guard: null,
					body: [SBreak(CoreAst.emptySpan())]
				}
			],
			[SContinue(CoreAst.emptySpan())]
		)));
		var out = w.finish();
		assertContains(c, "lateUninit", out, "late String cache;");
		assertContains(c, "lateInit", out, "late int total = 0;");
		assertContains(c, "switchObjPat", out, "case runtime.BoringErr(error: final error) when error != null:");
		assertContains(c, "switchOrPat", out, "case 0 || 1:");
		assertContains(c, "switchDefault", out, "default:");
	}

	static function testDeclExtAndModule(c:DartTestCounts):Void {
		var span = CoreAst.emptySpan();
		var variantStruct:TStructDecl<DartStmtExt, DartExprExt, DartTyExt> = {
			fullName: "app.Some",
			name: "Some",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: true,
			typeParams: [],
			superType: TTyNamed("app.Opt", "Opt", []),
			interfaces: [],
			ctor: {
				name: "Some",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "value", label: null, ty: CoreAst.int32Type(), isMutable: false, isOptional: false, isInout: false, span: span}],
				retType: CoreAst.voidType(),
				body: null,
				isStatic: false,
				isAsync: false,
				isOverride: false,
				span: span
			},
			fields: [{name: "value", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span}],
			methods: [],
			statics: [],
			staticMethods: [],
			span: span
		};
		var mod:TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> = {
			moduleName: "app.Sample",
			outputPath: "lib/sample.dart",
			isTest: true,
			headerComments: ["Generated"],
			imports: [
				{kind: TIKPrefixed("runtime"), canonicalPath: "runtime.dart", sortKey: "runtime", isTestOnly: false},
				{kind: TIKModule, canonicalPath: "dart:typed_data", sortKey: "dart:typed_data", isTestOnly: false}
			],
			requiredHelpers: [],
			decls: [
				DExt(DDSealedClass("Opt", [], [variantStruct])),
				DExt(DDExtensionDecl("IntExt", CoreAst.int32Type(), [
					{
						name: "doubled",
						visibility: TVPublic,
						typeParams: [],
						params: [],
						retType: CoreAst.int32Type(),
						body: [SReturn(ex(EBinary(TBMul, id("this"), intLit("2"))), span)],
						isStatic: false,
						isAsync: false,
						isOverride: false,
						span: span
					}
				])),
				DExt(DDMixinDecl("Named", [
					{
						name: "label",
						visibility: TVPublic,
						typeParams: [],
						params: [],
						retType: CoreAst.stringType(),
						body: [SReturn(strLit("ok"), span)],
						isStatic: false,
						isAsync: false,
						isOverride: false,
						span: span
					}
				])),
				DTestSuite("SampleTests",
					[{
						name: "helper",
						visibility: TVPrivate,
						typeParams: [],
						params: [],
						retType: CoreAst.int32Type(),
						body: [SReturn(intLit("42"), span)],
						isStatic: false,
						isAsync: false,
						isOverride: false,
						span: span
					}],
					[{
						name: "staticHelper",
						visibility: TVPrivate,
						typeParams: [],
						params: [],
						retType: CoreAst.boolType(),
						body: [SReturn(ex(ELit(TLBool(true))), span)],
						isStatic: true,
						isAsync: false,
						isOverride: false,
						span: span
					}],
					[{
						suiteName: "SampleTests",
						name: "testAdds",
						returnsResult: true,
						body: [SReturn(id("res"), span)],
						span: span
					}],
					span
				)
			]
		};
		var out = DartPrinterDecl.printFile(mod);
		assertContains(c, "header", out, "// Generated");
		assertContains(c, "importDart", out, "import 'dart:typed_data';");
		assertContains(c, "importPrefixed", out, "import 'runtime.dart' as runtime;");
		assertContains(c, "sealedClass", out, "sealed class Opt {");
		assertContains(c, "variantClass", out, "class Some extends Opt {");
		assertContains(c, "extensionDecl", out, "extension IntExt on int {");
		assertContains(c, "mixinDecl", out, "mixin Named {");
		assertContains(c, "testSuiteClass", out, "class SampleTests {");
		assertContains(c, "testStaticHelper", out, "static bool staticHelper() {");
		assertContains(c, "testResultCase", out, "BoringResult<void, String> testAdds() {");

		var pointFile:TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> = {
			moduleName: "point",
			outputPath: "lib/point.dart",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DClass({
					fullName: "Point",
					name: "Point",
					visibility: TVPublic,
					isValueType: false,
					isDataClass: false,
					isFinal: false,
					typeParams: [],
					superType: null,
					interfaces: [],
					ctor: null,
					fields: [
						{name: "x", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span},
						{name: "y", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span}
					],
					methods: [],
					statics: [],
					staticMethods: [],
					span: span
				})
			]
		};
		var pointOut = DartPrinterDecl.printFile(pointFile);
		assertContains(c, "dartAutoCtor", pointOut, "Point(this.x, this.y);");

		var endCall = CoreAst.mkExpr(ECall(TCTFreeFunc("computeEnd", null), []), CoreAst.int32Type(), span);
		var forStmt = SForRange("i", CoreAst.mkExpr(ELit(TLInt("0", 32, false)), CoreAst.int32Type(), span), endCall, false, [], span);
		var sw = new SourceWriter();
		DartPrinterStmt.printStmt(sw, forStmt);
		var forOut = sw.finish();
		assertContains(c, "forRangeHoistEndDecl", forOut, "final __for_end_i = computeEnd();");
		assertContains(c, "forRangeHoistEndCond", forOut, "for (var i = 0; i < __for_end_i; i++)");

		// Defect 1: field named `base` must emit `this.base_` in both default and explicit constructors.
		var baseClassFile:TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> = {
			moduleName: "base_field",
			outputPath: "lib/base_field.dart",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DClass({
					fullName: "BaseHolder",
					name: "BaseHolder",
					visibility: TVPublic,
					isValueType: false,
					isDataClass: false,
					isFinal: false,
					typeParams: [],
					superType: null,
					interfaces: [],
					ctor: null,
					fields: [
						{name: "base", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span}
					],
					methods: [],
					statics: [],
					staticMethods: [],
					span: span
				}),
				DClass({
					fullName: "ExplicitBaseHolder",
					name: "ExplicitBaseHolder",
					visibility: TVPublic,
					isValueType: false,
					isDataClass: false,
					isFinal: false,
					typeParams: [],
					superType: null,
					interfaces: [],
					ctor: {
						name: "new",
						visibility: TVPublic,
						typeParams: [],
						params: [{name: "base", label: null, ty: CoreAst.int32Type(), isOptional: false, defaultExpr: null, isMutable: false, isInout: false, span: span}],
						retType: CoreAst.voidType(),
						body: [
							SAssign(
								CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("this"), CoreAst.voidType(), span), "base"), CoreAst.int32Type(), span),
								null,
								CoreAst.mkExpr(EIdent("base"), CoreAst.int32Type(), span),
								span
							)
						],
						isStatic: false,
						isAsync: false,
						isOverride: false,
						span: span
					},
					fields: [
						{name: "base", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span}
					],
					methods: [],
					statics: [],
					staticMethods: [],
					span: span
				})
			]
		};
		var baseOut = DartPrinterDecl.printFile(baseClassFile);
		assertContains(c, "dartBaseFieldDecl", baseOut, "final int base_;");
		assertContains(c, "dartBaseAutoCtor", baseOut, "BaseHolder(this.base_);");
		assertContains(c, "dartBaseExplicitCtor", baseOut, "ExplicitBaseHolder(this.base_);");

		// Defect 2: record named fields and function type parameter names escape Dart keywords.
		assertEq(
			c,
			"dartRecordKeywordEscape",
			DartPrinterType.printType(TTyExt(DTRecord([], [{name: "base", ty: CoreAst.int32Type()}]))),
			"({int base_})"
		);
		assertEq(
			c,
			"dartFnTypeKeywordEscape",
			DartPrinterType.printType(TTyExt(DTFunction([], [{name: "base", ty: CoreAst.int32Type(), required: true}], CoreAst.voidType()))),
			"void Function({required int base_})"
		);

		// Defect 4: sealed class synthetic named-field getters infer common static type or Object?.
		var sealedFile:TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> = {
			moduleName: "sealed_getters",
			outputPath: "lib/sealed_getters.dart",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DExt(DDSealedClass("Shape", [], [
					{
						fullName: "Circle",
						name: "Circle",
						visibility: TVPublic,
						isValueType: false,
						isDataClass: false,
						isFinal: true,
						typeParams: [],
						superType: TTyNamed("Shape", "Shape", []),
						interfaces: [],
						ctor: null,
						fields: [
							{name: "label", ty: CoreAst.stringType(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span},
							{name: "size", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span}
						],
						methods: [],
						statics: [],
						staticMethods: [],
						span: span
					},
					{
						fullName: "Box",
						name: "Box",
						visibility: TVPublic,
						isValueType: false,
						isDataClass: false,
						isFinal: true,
						typeParams: [],
						superType: TTyNamed("Shape", "Shape", []),
						interfaces: [],
						ctor: null,
						fields: [
							{name: "label", ty: CoreAst.stringType(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span},
							{name: "size", ty: CoreAst.stringType(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span},
							{name: "tag", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: span}
						],
						methods: [],
						statics: [],
						staticMethods: [],
						span: span
					}
				]))
			]
		};
		var sealedOut = DartPrinterDecl.printFile(sealedFile);
		assertContains(c, "sealedGetterUniform", sealedOut, "String get label => switch (this) {");
		assertContains(c, "sealedGetterMixed", sealedOut, "Object? get size => switch (this) {");
		assertContains(c, "sealedGetterPartial", sealedOut, "int? get tag => switch (this) {");

		assertEq(c, "dart-nan-lit", DartPrinterExpr.printLit(TLFloat("NaN", 64)), "double.nan");
		assertEq(c, "dart-inf-lit", DartPrinterExpr.printLit(TLFloat("Infinity", 64)), "double.infinity");
		assertEq(c, "dart-neginf-lit", DartPrinterExpr.printLit(TLFloat("-Infinity", 64)), "double.negativeInfinity");
		assertEq(c, "dart-dpbind-escape", DartPrinterExpr.printPattern(DPBind("finally", true)), "final finally_");
		assertEq(c, "dart-pbind-escape", DartPrinterExpr.printCorePattern(PBind("abstract", false)), "final abstract_");
	}
}

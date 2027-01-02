package brbr.targets.kotlin.ast;

import bir.IrTypes.FloatRole;
import brbr.host.HostIo;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.ast.KotlinExt;
import brbr.targets.kotlin.ast.KotlinPrinterDecl;
import brbr.targets.kotlin.ast.KotlinPrinterExpr;
import brbr.targets.kotlin.ast.KotlinPrinterStmt;
import brbr.targets.kotlin.ast.KotlinPrinterType;

private class KotlinTestCounts {
	public var passed:Int;

	public function new() {
		passed = 0;
	}
}

class KotlinPrinterTests {
	static function assertEq(c:KotlinTestCounts, label:String, actual:String, expected:String):Void {
		if (actual != expected) {
			throw "FAIL [" + label + "]: expected <" + expected + "> but got <" + actual + ">";
		}
		c.passed = c.passed + 1;
	}

	static function assertContains(c:KotlinTestCounts, label:String, haystack:String, needle:String):Void {
		if (haystack.indexOf(needle) < 0) {
			throw "FAIL [" + label + "]: expected output to contain <" + needle + "> in:\n" + haystack;
		}
		c.passed = c.passed + 1;
	}

	static function ex(kind:TExprKind<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, ?ty:TType<KotlinTyExt>):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var resolvedTy = ty != null ? ty : CoreAst.int32Type();
		return CoreAst.mkExpr(kind, resolvedTy, CoreAst.emptySpan());
	}

	static function id(name:String):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return ex(EIdent(name));
	}

	public static function main():Void {
		var count = runAll();
		HostIo.printLine("KotlinPrinterTests: " + Std.string(count) + " assertions passed");
	}

	public static function runAll():Int {
		var c = new KotlinTestCounts();
		testTypes(c);
		testPrecedence(c);
		testStringEscaping(c);
		testExprExt(c);
		testStmtExt(c);
		testDeclExtAndWhere(c);
		testFullModuleAndTestSuite(c);
		return c.passed;
	}

	static function testTypes(c:KotlinTestCounts):Void {
		assertEq(c, "void", KotlinPrinterType.printType(CoreAst.voidType()), "Unit");
		assertEq(c, "unit", KotlinPrinterType.printType(CoreAst.unitType()), "Unit");
		assertEq(c, "bool", KotlinPrinterType.printType(CoreAst.boolType()), "Boolean");
		assertEq(c, "i8", KotlinPrinterType.printType(CoreAst.int8Type()), "Byte");
		assertEq(c, "i16", KotlinPrinterType.printType(CoreAst.int16Type()), "Short");
		assertEq(c, "i32", KotlinPrinterType.printType(CoreAst.int32Type()), "Int");
		assertEq(c, "i64", KotlinPrinterType.printType(CoreAst.int64Type()), "Long");
		assertEq(c, "u8", KotlinPrinterType.printType(CoreAst.uint8Type()), "UByte");
		assertEq(c, "u16", KotlinPrinterType.printType(CoreAst.uint16Type()), "UShort");
		assertEq(c, "u32", KotlinPrinterType.printType(CoreAst.uint32Type()), "UInt");
		assertEq(c, "u64", KotlinPrinterType.printType(CoreAst.uint64Type()), "ULong");
		assertEq(c, "f32", KotlinPrinterType.printType(CoreAst.floatType(32, FRValue)), "Float");
		assertEq(c, "f64", KotlinPrinterType.printType(CoreAst.floatType(64, FRValue)), "Double");
		assertEq(c, "string", KotlinPrinterType.printType(CoreAst.stringType()), "String");
		assertEq(c, "char", KotlinPrinterType.printType(CoreAst.charType()), "Char");
		assertEq(c, "bytes", KotlinPrinterType.printType(CoreAst.bytesType()), "ByteArray");
		assertEq(c, "never", KotlinPrinterType.printType(CoreAst.neverType()), "Nothing");
		assertEq(c, "nullable", KotlinPrinterType.printType(CoreAst.nullableType(CoreAst.stringType())), "String?");
		assertEq(c, "roArray", KotlinPrinterType.printType(CoreAst.arrayType(CoreAst.int32Type(), true)), "List<Int>");
		assertEq(c, "mutArray", KotlinPrinterType.printType(CoreAst.arrayType(CoreAst.int32Type(), false)), "MutableList<Int>");
		assertEq(c, "fnType", KotlinPrinterType.printType(TTyFn([{name: "x", ty: CoreAst.int32Type(), isOptional: false}], CoreAst.boolType())), "(x: Int) -> Boolean");
		assertEq(c, "result", KotlinPrinterType.printType(CoreAst.resultType(CoreAst.int32Type(), CoreAst.stringType())), "BoringResult<Int, String>");
		assertEq(c, "KTNonNull-nullable", KotlinPrinterType.printType(TTyExt(KTNonNull(CoreAst.nullableType(CoreAst.stringType())))), "String");
		assertEq(c, "KTNonNull-param", KotlinPrinterType.printType(TTyExt(KTNonNull(CoreAst.paramType("T")))), "T & Any");
		assertEq(c, "KTStarProjection", KotlinPrinterType.printType(TTyExt(KTStarProjection)), "*");
		assertEq(c, "KTVariance-out", KotlinPrinterType.printType(TTyExt(KTVariance(true, CoreAst.stringType()))), "out String");
		assertEq(c, "KTVariance-in", KotlinPrinterType.printType(TTyExt(KTVariance(false, CoreAst.int32Type()))), "in Int");
	}

	static function testPrecedence(c:KotlinTestCounts):Void {
		// Infix bitwise/shift ALL share level 11 (ALeft): right child MUST parenthesize.
		var orAnd = ex(EBinary(TBBitOr, id("a"), ex(EBinary(TBBitAnd, id("b"), id("c")))));
		assertEq(c, "or-and-right", KotlinPrinterExpr.printExprRoot(orAnd), "a or (b and c)");

		var andOrLeft = ex(EBinary(TBBitAnd, ex(EBinary(TBBitOr, id("a"), id("b"))), id("c")));
		assertEq(c, "or-and-left", KotlinPrinterExpr.printExprRoot(andOrLeft), "a or b and c");

		var orShl = ex(EBinary(TBBitOr, id("a"), ex(EBinary(TBShl, id("b"), ex(ELit(TLInt("2", 32, true)))))));
		assertEq(c, "or-shl-right", KotlinPrinterExpr.printExprRoot(orShl), "a or (b shl 2)");

		// Cast (as / as?) is above * / / / % and + / -.
		var castMul = ex(EBinary(TBMul, ex(ECast(id("x"), CoreAst.int32Type(), TCDowncast)), id("y")));
		assertEq(c, "cast-in-mul", KotlinPrinterExpr.printExprRoot(castMul), "x as Int * y");

		var addCast = ex(ECast(ex(EBinary(TBAdd, id("a"), id("b"))), CoreAst.int64Type(), TCSafeCast));
		assertEq(c, "add-in-safecast", KotlinPrinterExpr.printExprRoot(addCast), "(a + b) as? Long");

		// Elvis (?:) is below infix bitwise and above comparison / is / in.
		var elvisBit = ex(EBinary(TBBitOr, ex(EExt(KEElvis(id("a"), id("b")))), id("c")));
		assertEq(c, "elvis-in-bit", KotlinPrinterExpr.printExprRoot(elvisBit), "(a ?: b) or c");

		var cmpInElvis = ex(EExt(KEElvis(ex(EExt(KEIsCheck(id("a"), CoreAst.stringType(), false))), id("b"))));
		assertEq(c, "is-in-elvis", KotlinPrinterExpr.printExprRoot(cmpInElvis), "(a is String) ?: b");

		var elvisAdd = ex(EExt(KEElvis(id("a"), ex(EBinary(TBAdd, id("b"), id("c"))))));
		assertEq(c, "add-in-elvis", KotlinPrinterExpr.printExprRoot(elvisAdd), "a ?: b + c");
	}

	static function testStringEscaping(c:KotlinTestCounts):Void {
		var s = ex(ELit(TLString("cost is $price and ${total}")), CoreAst.stringType());
		assertEq(c, "dollar-escape", KotlinPrinterExpr.printExprRoot(s), "\"cost is \\$price and \\${total}\"");
		var q = ex(ELit(TLString("a\"b\\c\n")), CoreAst.stringType());
		assertEq(c, "quote-backslash-nl", KotlinPrinterExpr.printExprRoot(q), "\"a\\\"b\\\\c\\n\"");
	}

	static function testExprExt(c:KotlinTestCounts):Void {
		assertEq(c, "KESafeCall", KotlinPrinterExpr.printExprRoot(ex(EExt(KESafeCall(id("u"), "name")))), "u?.name");
		assertEq(c, "KEElvis", KotlinPrinterExpr.printExprRoot(ex(EExt(KEElvis(id("a"), id("b"))))), "a ?: b");
		assertEq(c, "KENotNull", KotlinPrinterExpr.printExprRoot(ex(EExt(KENotNull(id("x"))))), "x!!");
		assertEq(c, "KEIsCheck", KotlinPrinterExpr.printExprRoot(ex(EExt(KEIsCheck(id("x"), CoreAst.stringType(), false)))), "x is String");
		assertEq(c, "KEIsCheck-neg", KotlinPrinterExpr.printExprRoot(ex(EExt(KEIsCheck(id("x"), CoreAst.stringType(), true)))), "x !is String");
		assertEq(c, "KEClassRef", KotlinPrinterExpr.printExprRoot(ex(EExt(KEClassRef("Foo")))), "Foo::class");
		assertEq(c, "KEArrayGet", KotlinPrinterExpr.printExprRoot(ex(EExt(KEArrayGet(id("arr"), id("i"))))), "arr[i]");
		assertEq(c, 
			"KELabeledCall",
			KotlinPrinterExpr.printExprRoot(ex(EExt(KELabeledCall(id("obj"), "make", [{label: "count", value: ex(ELit(TLInt("3", 32, true)))}])))),
			"obj.make(count = 3)"
		);
		var whenExpr = ex(EExt(KEWhenExpr(
			id("v"),
			[
				{cond: KWCExpr(ex(ELit(TLInt("1", 32, true)))), value: ex(ELit(TLString("one")), CoreAst.stringType())},
				{cond: KWCIs(CoreAst.stringType(), false), value: ex(ELit(TLString("str")), CoreAst.stringType())},
				{cond: KWCIn(id("items"), true), value: ex(ELit(TLString("out")), CoreAst.stringType())}
			],
			ex(ELit(TLString("other")), CoreAst.stringType())
		)), CoreAst.stringType());
		var whenOut = KotlinPrinterExpr.printExprRoot(whenExpr);
		assertContains(c, "when-expr", whenOut, "when (v) {");
		assertContains(c, "when-is", whenOut, "is String -> \"str\"");
		assertContains(c, "when-not-in", whenOut, "!in items -> \"out\"");
		assertContains(c, "when-else", whenOut, "else -> \"other\"");
	}

	static function testStmtExt(c:KotlinTestCounts):Void {
		var w = new SourceWriter("    ");
		KotlinPrinterStmt.printStmt(w, SExt(KSSmartCastGuard("x", CoreAst.stringType(), [SReturn(id("x"), CoreAst.emptySpan())])));
		var smartOut = w.finish();
		assertContains(c, "smart-cast-guard", smartOut, "if (x is String) {");
		assertContains(c, "smart-cast-body", smartOut, "return x");

		var w2 = new SourceWriter("    ");
		KotlinPrinterStmt.printStmt(w2, SExt(KSDeclStorage("slot", CoreAst.int32Type(), null, true, false, true)));
		assertContains(c, "decl-storage-null", w2.finish(), "var slot: Int? = null");
	}

	static function testDeclExtAndWhere(c:KotlinTestCounts):Void {
		var multiBoundFn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			name: "combine",
			visibility: TVPublic,
			typeParams: [
				{
					name: "T",
					bounds: [
						CoreAst.namedType("Comparable", "Comparable", [CoreAst.paramType("T")]),
						CoreAst.namedType("Appendable", "Appendable", [])
					]
				}
			],
			params: [{name: "x", label: null, ty: CoreAst.paramType("T"), isMutable: false, isOptional: false, isInout: false, span: CoreAst.emptySpan()}],
			retType: CoreAst.voidType(),
			body: [],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: CoreAst.emptySpan()
		};
		var w = new SourceWriter("    ");
		KotlinPrinterDecl.printDecl(w, DFunc(multiBoundFn));
		var fnOut = w.finish();
		assertContains(c, "where-header", fnOut, "fun <T> combine(x: T): Unit where T : Comparable<T>, T : Appendable");

		var w2 = new SourceWriter("    ");
		var dataStruct:TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			fullName: "pkg.Point",
			name: "Point",
			visibility: TVPublic,
			isValueType: true,
			isDataClass: true,
			isFinal: true,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: null,
			fields: [{name: "x", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: CoreAst.emptySpan()}],
			methods: [],
			statics: [],
			staticMethods: [],
			span: CoreAst.emptySpan()
		};
		KotlinPrinterDecl.printDecl(w2, DExt(KDDataClass(dataStruct)));
		assertContains(c, "KDDataClass", w2.finish(), "data class Point(val x: Int)");

		var w3 = new SourceWriter("    ");
		KotlinPrinterDecl.printDecl(w3, DExt(KDSealedInterface("Msg", [], [])));
		assertContains(c, "KDSealedInterface", w3.finish(), "sealed interface Msg");

		var w4 = new SourceWriter("    ");
		KotlinPrinterDecl.printDecl(w4, DExt(KDSealedClass("Event", [], [])));
		assertContains(c, "KDSealedClass", w4.finish(), "sealed class Event");

		var w5 = new SourceWriter("    ");
		KotlinPrinterDecl.printDecl(w5, DExt(KDCompanionObject([], [])));
		assertContains(c, "KDCompanionObject", w5.finish(), "companion object {");

		var w6 = new SourceWriter("    ");
		KotlinPrinterDecl.printDecl(w6, DExt(KDObjectDecl("Singleton", [], [])));
		assertContains(c, "KDObjectDecl", w6.finish(), "object Singleton {");

		var w7 = new SourceWriter("    ");
		KotlinPrinterDecl.printDecl(w7, DExt(KDAnnotation("Suppress", ["\"UNCHECKED_CAST\""], DExt(KDObjectDecl("Tagged", [], [])))));
		assertContains(c, "KDAnnotation", w7.finish(), "@Suppress(\"UNCHECKED_CAST\")");

		var w8 = new SourceWriter("    ");
		KotlinPrinterDecl.printDecl(w8, DExt(KDInternalAccessGrant("pkg.Secret", DConst({
			name: "SECRET",
			ty: CoreAst.int32Type(),
			visibility: TVPrivate,
			mutability: TMConst,
			isStatic: true,
			init: ex(ELit(TLInt("7", 32, true))),
			span: CoreAst.emptySpan()
		}))));
		assertContains(c, "KDInternalAccessGrant", w8.finish(), "internal const val SECRET: Int = 7");
	}

	static function testFullModuleAndTestSuite(c:KotlinTestCounts):Void {
		var helper:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			name: "checkHelper",
			visibility: TVPrivate,
			typeParams: [],
			params: [],
			retType: CoreAst.voidType(),
			body: [SReturn(null, CoreAst.emptySpan())],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: CoreAst.emptySpan()
		};
		var staticHelper:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			name: "seed",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: CoreAst.int32Type(),
			body: [SReturn(ex(ELit(TLInt("42", 32, true))), CoreAst.emptySpan())],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: CoreAst.emptySpan()
		};
		var mod:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "sample.MathTest",
			outputPath: "sample/MathTest.kt",
			isTest: true,
			headerComments: ["Generated test module"],
			imports: [
				{kind: TIKNamed([{name: "Test", alias: null}]), canonicalPath: "kotlin.test", sortKey: "kotlin.test", isTestOnly: true}
			],
			requiredHelpers: [],
			decls: [
				DExt(KDPackageHeader("sample")),
				DTestSuite("MathTest", [helper], [staticHelper], [
					{
						suiteName: "MathTest",
						name: "addsNumbers",
						returnsResult: true,
						body: [SExpr(ex(EBinary(TBAdd, ex(ELit(TLInt("1", 32, true))), ex(ELit(TLInt("2", 32, true))))), CoreAst.emptySpan())],
						span: CoreAst.emptySpan()
					}
				], CoreAst.emptySpan())
			]
		};
		var out = KotlinPrinterDecl.printFile(mod);
		assertContains(c, "mod-header", out, "// Generated test module");
		assertContains(c, "mod-package", out, "package sample");
		assertContains(c, "mod-import", out, "import kotlin.test.Test");
		assertContains(c, "mod-suite", out, "class MathTest {");
		assertContains(c, "mod-companion", out, "companion object {");
		assertContains(c, "mod-helper", out, "private fun checkHelper(): Unit");
		assertContains(c, "mod-test-attr", out, "@Test");
		assertContains(c, "mod-result-check", out, "if (__res is BoringResult.Err<*>)");

		var autoImpMod:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "sample.AutoTest",
			outputPath: "sample/AutoTest.kt",
			isTest: true,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DTestSuite("AutoTest", [], [], [
					{
						suiteName: "AutoTest",
						name: "smoke",
						returnsResult: false,
						body: [SReturn(null, CoreAst.emptySpan())],
						span: CoreAst.emptySpan()
					}
				], CoreAst.emptySpan())
			]
		};
		var autoImpOut = KotlinPrinterDecl.printFile(autoImpMod);
		assertContains(c, "auto-import-test", autoImpOut, "import boring.test.Test");

		var pointMod:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "sample.Point",
			outputPath: "sample/Point.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DClass({
					fullName: "sample.Point",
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
						{name: "x", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMVar, isStatic: false, init: null, span: CoreAst.emptySpan()},
						{name: "y", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: CoreAst.emptySpan()}
					],
					methods: [],
					statics: [],
					staticMethods: [],
					span: CoreAst.emptySpan()
				})
			]
		};
		var pointOut = KotlinPrinterDecl.printFile(pointMod);
		assertContains(c, "kotlin-auto-ctor", pointOut, "open class Point(var x: Int, val y: Int)");

		var posIntMin = CoreAst.mkExpr(ELit(TLInt("2147483648", 32, true)), CoreAst.int32Type(), CoreAst.emptySpan());
		var negIntMin = CoreAst.mkExpr(ELit(TLInt("-2147483648", 32, true)), CoreAst.int32Type(), CoreAst.emptySpan());
		assertEq(c, "tuneg-pos-int-min", KotlinPrinterExpr.printExprRoot(CoreAst.mkExpr(EUnary(TUNeg, posIntMin), CoreAst.int32Type(), CoreAst.emptySpan())), "Int.MIN_VALUE");
		assertEq(c, "tuneg-neg-int-min-lit", KotlinPrinterExpr.printExprRoot(CoreAst.mkExpr(EUnary(TUNeg, negIntMin), CoreAst.int32Type(), CoreAst.emptySpan())), "-(-2147483648)");
		assertEq(c, "tuneg-neg-int-min-unary", KotlinPrinterExpr.printExprRoot(CoreAst.mkExpr(EUnary(TUNeg, CoreAst.mkExpr(EUnary(TUNeg, posIntMin), CoreAst.int32Type(), CoreAst.emptySpan())), CoreAst.int32Type(), CoreAst.emptySpan())), "-(Int.MIN_VALUE)");

		// SReturn inside a run { ... } block expression must emit an enclosing-function `return`.
		var fnWithRunReturn:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "sample.RunReturn",
			outputPath: "sample/RunReturn.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "pick",
					visibility: TVPublic,
					typeParams: [],
					params: [],
					retType: CoreAst.int32Type(),
					body: [
						SReturn(
							CoreAst.mkExpr(
								EBlockExpr(
									[SReturn(ex(ELit(TLInt("7", 32, true))), CoreAst.emptySpan())],
									null
								),
								CoreAst.int32Type(),
								CoreAst.emptySpan()
							),
							CoreAst.emptySpan()
						)
					],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: CoreAst.emptySpan()
				})
			]
		};
		var runRetOut = KotlinPrinterDecl.printFile(fnWithRunReturn);
		assertContains(c, "kotlin-run-sreturn-plain", runRetOut, "return 7");
		if (runRetOut.indexOf("return@run") >= 0) {
			throw "unexpected return@run in: " + runRetOut;
		}

		// Shadowed switch pattern binding must not be renamed in arm guard or body.
		var sp = CoreAst.emptySpan();
		var i32 = CoreAst.int32Type();
		var shadowSwitchFn:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "sample.ShadowSwitch",
			outputPath: "sample/ShadowSwitch.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "shadowed",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: "v", label: null, ty: i32, isOptional: false, isMutable: false, isInout: false, span: sp}],
					retType: i32,
					body: [
						SLocal("x", i32, TMFinal, ex(ELit(TLInt("1", 32, true))), sp),
						SLocal("x", i32, TMFinal, ex(ELit(TLInt("2", 32, true))), sp),
						SSwitch(
							ex(EIdent("v")),
							[
								{
									pattern: PBind("x", false),
									guard: ex(EBinary(TBGt, ex(EIdent("x")), ex(ELit(TLInt("0", 32, true))))),
									body: [SReturn(ex(EIdent("x")), sp)]
								}
							],
							[SReturn(ex(EIdent("x")), sp)],
							sp
						)
					],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: sp
				})
			]
		};
		var shadowOut = KotlinPrinterDecl.printFile(shadowSwitchFn);
		assertContains(c, "kotlin-switch-shadow-arm-guard", shadowOut, "x > 0");
		assertContains(c, "kotlin-switch-shadow-arm-body", shadowOut, "return x");
		assertContains(c, "kotlin-switch-shadow-default", shadowOut, "return x_1");

		// TBUShr on UInt/ULong emits shr (Kotlin unsigned shift)
		var u32 = TTyScalar(TSUInt32);
		var u64 = TTyScalar(TSUInt64);
		var u16 = TTyScalar(TSUInt16);
		var u8 = TTyScalar(TSUInt8);
		var i16 = TTyScalar(TSInt16);
		var i8 = TTyScalar(TSInt8);
		var wUshr = new SourceWriter();
		KotlinPrinterStmt.printStmt(wUshr, SAssign(CoreAst.mkExpr(EIdent("u"), u32, sp), TBUShr, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32, sp), sp));
		assertContains(c, "kotlin-ushr-uint-uses-shr", wUshr.finish(), "u = u shr (1)");
		var wUshrLong = new SourceWriter();
		KotlinPrinterStmt.printStmt(wUshrLong, SAssign(CoreAst.mkExpr(EIdent("ul"), u64, sp), TBUShr, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32, sp), sp));
		assertContains(c, "kotlin-ushr-ulong-uses-shr", wUshrLong.finish(), "ul = ul shr (1)");

		// TUNeg only folds signed 32-bit 2147483648 to Int.MIN_VALUE
		assertEq(c, "kotlin-neg-i32-min-fold", KotlinPrinterExpr.printExprRoot(CoreAst.mkExpr(EUnary(TUNeg, CoreAst.mkExpr(ELit(TLInt("2147483648", 32, true)), i32, sp)), i32, sp)), "Int.MIN_VALUE");
		assertEq(c, "kotlin-neg-i64-no-i32-fold", KotlinPrinterExpr.printExprRoot(CoreAst.mkExpr(EUnary(TUNeg, CoreAst.mkExpr(ELit(TLInt("2147483648", 64, true)), TTyScalar(TSInt64), sp)), TTyScalar(TSInt64), sp)), "-2147483648L");

		// Sealed enum variance: suppress `out` on invariant/contravariant type params
		var mixedVarEnum:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "MixedVar",
			outputPath: "MixedVar.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DEnum({
					fullName: "MixedVar",
					name: "MixedVar",
					visibility: TVPublic,
					typeParams: [
						{name: "A", bounds: []},
						{name: "B", bounds: []},
						{name: "C", bounds: []}
					],
					isSealed: true,
					isIndirect: false,
					variants: [
						{index: 0, name: "Empty", fields: [], span: sp},
						{index: 1, name: "Hold", fields: [
							{name: "a", ty: TTyParam("A")},
							{name: "b", ty: TTyArray(TTyParam("B"), false)},
							{name: "c", ty: TTyFn([{name: "x", ty: TTyParam("C"), isOptional: false}], TTyScalar(TSVoid))}
						], span: sp}
					],
					span: sp
				})
			]
		};
		var mixedVarOut = KotlinPrinterDecl.printFile(mixedVarEnum);
		assertContains(c, "kotlin-sealed-enum-mixed-variance", mixedVarOut, "sealed class MixedVar<out A, B, C>");

		// Nullable compound assignment zero literals for unsigned & narrow integer types
		var checkZeroLit = function(label:String, ty:TType<KotlinTyExt>, expectedZero:String) {
			var wZ = new SourceWriter();
			KotlinPrinterStmt.printStmt(wZ, SAssign(CoreAst.mkExpr(EIdent("x"), TTyNullable(ty), sp), TBAdd, CoreAst.mkExpr(EIdent("y"), ty, sp), sp));
			assertContains(c, label, wZ.finish(), "(x ?: " + expectedZero + ") + (y)");
		};
		checkZeroLit("kotlin-null-add-uint", u32, "0u");
		checkZeroLit("kotlin-null-add-ulong", u64, "0uL");
		checkZeroLit("kotlin-null-add-ushort", u16, "0u.toUShort()");
		checkZeroLit("kotlin-null-add-ubyte", u8, "0u.toUByte()");
		checkZeroLit("kotlin-null-add-short", i16, "0.toShort()");
		checkZeroLit("kotlin-null-add-byte", i8, "0.toByte()");
	}
}

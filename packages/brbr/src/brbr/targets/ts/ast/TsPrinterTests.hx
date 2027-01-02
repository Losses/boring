package brbr.targets.ts.ast;

import bir.IrTypes.FloatRole;
import brbr.host.HostIo;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsDeclExt;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;
import brbr.targets.ts.passes.TsAstPasses;

private class TsTestCounts {
	public var passed:Int;

	public function new() {
		passed = 0;
	}
}

/**
 * Unit tests for TypeScript two-layer Target AST printers.
 */
class TsPrinterTests {
	public static function main():Void {
		var passed = runAll();
		HostIo.printLine("TsPrinterTests: " + Std.string(passed) + " assertions passed.");
	}

	public static function runAll():Int {
		var c = new TsTestCounts();
		testTypes(c);
		testPrecedence(c);
		testExprExt(c);
		testStmtExt(c);
		testDeclExtAndFile(c);
		testAuditRegressionGuards(c);
		return c.passed;
	}

	static function assertEq(c:TsTestCounts, actual:String, expected:String, label:String):Void {
		if (actual != expected) {
			throw "FAIL [" + label + "]: expected <" + expected + "> but got <" + actual + ">";
		}
		c.passed = c.passed + 1;
	}

	static function assertContains(c:TsTestCounts, haystack:String, needle:String, label:String):Void {
		if (haystack.indexOf(needle) < 0) {
			throw "FAIL [" + label + "]: expected output to contain <" + needle + "> in:\n" + haystack;
		}
		c.passed = c.passed + 1;
	}

	static function mkExpr(kind:TExprKind<TsStmtExt, TsExprExt, TsTyExt>):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return CoreAst.mkExpr(kind, TTyExt(TTUnknown), CoreAst.emptySpan());
	}

	static function ident(name:String):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return mkExpr(EIdent(name));
	}

	static function bin(op:TBinOp, left:TExpr<TsStmtExt, TsExprExt, TsTyExt>, right:TExpr<TsStmtExt, TsExprExt, TsTyExt>):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return mkExpr(EBinary(op, left, right));
	}

	static function nullCoalesce(left:TExpr<TsStmtExt, TsExprExt, TsTyExt>, right:TExpr<TsStmtExt, TsExprExt, TsTyExt>):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return mkExpr(EExt(TENullishCoalesce(left, right)));
	}

	static function asCast(inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>, ty:TType<TsTyExt>):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return mkExpr(ECast(inner, ty, TCForceCast));
	}

	static function testTypes(c:TsTestCounts):Void {
		var strTy:TType<TsTyExt> = CoreAst.stringType();
		var numTy:TType<TsTyExt> = CoreAst.floatType(64, FloatRole.FRValue);
		var bytesTy:TType<TsTyExt> = CoreAst.bytesType();

		assertEq(c, TsPrinterType.printType(numTy), "number", "TTyFloat -> number");
		assertEq(c, TsPrinterType.printType(bytesTy), "Uint8Array", "TSBytes -> Uint8Array");
		assertEq(c, TsPrinterType.printType(CoreAst.int64Type()), "bigint", "TSInt64 -> bigint");
		assertEq(c, TsPrinterType.printType(CoreAst.nullableType(strTy)), "string | null", "TTyNullable");
		assertEq(c, 
			TsPrinterType.printType(TTyArray(TTyExt(TTUnion([strTy, numTy])), true)),
			"readonly (string | number)[]",
			"readonly union array parens"
		);
		assertEq(c, 
			TsPrinterType.printType(TTyArray(TTyFn([{name: "x", ty: numTy, isOptional: false}], strTy), false)),
			"((x: number) => string)[]",
			"fn array parens"
		);
		assertEq(c, 
			TsPrinterType.printType(TTyTuple([strTy, numTy])),
			"[string, number]",
			"TTyTuple"
		);
		assertEq(c, 
			TsPrinterType.printType(TTyResult(strTy, numTy)),
			"BoringResult<string, number>",
			"TTyResult"
		);
		assertEq(c, 
			TsPrinterType.printType(TTyExt(TTUnion([strTy, numTy]))),
			"string | number",
			"TTUnion"
		);
		assertEq(c, 
			TsPrinterType.printType(TTyExt(TTIntersection([strTy, numTy]))),
			"string & number",
			"TTIntersection"
		);
		assertEq(c, 
			TsPrinterType.printType(TTyExt(TTLiteralStr("a\"b\nc"))),
			"\"a\\\"b\\nc\"",
			"TTLiteralStr escaping"
		);
		assertEq(c, 
			TsPrinterType.printType(TTyExt(TTReadonly(CoreAst.namedType("m.Foo", "Foo", [numTy])))),
			"Readonly<Foo<number>>",
			"TTReadonly"
		);
		assertEq(c, 
			TsPrinterType.printType(TTyExt(TTRecordType([
				{name: "id", ty: strTy, isOptional: false, isReadOnly: true},
				{name: "count", ty: numTy, isOptional: true, isReadOnly: false}
			]))),
			"{ readonly id: string; count?: number }",
			"TTRecordType"
		);
		assertEq(c, TsPrinterType.printType(TTyExt(TTUnknown)), "unknown", "TTUnknown");
		assertEq(c, TsPrinterType.printType(TTyExt(TTVoid)), "void", "TTVoid");
		assertEq(c, 
			TsPrinterType.printTypeParams([
				{name: "T", bounds: [TTyExt(TTUnknown)]},
				{name: "U", bounds: []}
			]),
			"<T extends unknown, U>",
			"printTypeParams"
		);
	}

	static function testPrecedence(c:TsTestCounts):Void {
		var a = ident("a");
		var b = ident("b");
		var cExpr = ident("c");
		var numTy:TType<TsTyExt> = CoreAst.floatType(64, FloatRole.FRValue);

		// TS5076: mixing ?? with && or ||
		assertEq(c, 
			TsPrinterExpr.printExpr(bin(TBBoolAnd, nullCoalesce(a, b), cExpr)),
			"(a ?? b) && c",
			"TS5076 (a ?? b) && c"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(bin(TBBoolAnd, a, nullCoalesce(b, cExpr))),
			"a && (b ?? c)",
			"TS5076 a && (b ?? c)"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(bin(TBBoolOr, nullCoalesce(a, b), cExpr)),
			"(a ?? b) || c",
			"TS5076 (a ?? b) || c"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(bin(TBBoolOr, a, nullCoalesce(b, cExpr))),
			"a || (b ?? c)",
			"TS5076 a || (b ?? c)"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(nullCoalesce(bin(TBBoolAnd, a, b), cExpr)),
			"(a && b) ?? c",
			"TS5076 (a && b) ?? c"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(nullCoalesce(a, bin(TBBoolOr, b, cExpr))),
			"a ?? (b || c)",
			"TS5076 a ?? (b || c)"
		);

		// as cast (prec 8) vs + (prec 13) and * (prec 14)
		assertEq(c, 
			TsPrinterExpr.printExpr(bin(TBAdd, a, asCast(b, numTy))),
			"a + (b as number)",
			"as inside add"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(asCast(bin(TBAdd, a, b), numTy)),
			"a + b as number",
			"add inside as"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(bin(TBMul, a, asCast(b, numTy))),
			"a * (b as number)",
			"as inside mul"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(asCast(bin(TBMul, a, b), numTy)),
			"a * b as number",
			"mul inside as"
		);

		// Object literal in expression-statement start and arrow body
		var objExpr = mkExpr(EExt(TEInlineObjectLit([{name: "a", value: mkExpr(ELit(TLInt("1", 32, true))), isShorthand: false}])));
		assertEq(c, 
			TsPrinterExpr.printExprStmtStart(objExpr),
			"({ a: 1 })",
			"object lit at expr stmt start"
		);
		var recExpr = mkExpr(ERecordLit(null, [{name: "k", value: ident("v")}]));
		var arrowExpr = mkExpr(ELambda([], TTyExt(TTUnknown), TLBExpr(recExpr)));
		assertEq(c, 
			TsPrinterExpr.printExpr(arrowExpr),
			"(): unknown => ({ k: v })",
			"record lit in arrow body"
		);
		var arrowInlineObj = mkExpr(ELambda([], TTyExt(TTUnknown), TLBExpr(objExpr)));
		assertEq(c, 
			TsPrinterExpr.printExpr(arrowInlineObj),
			"(): unknown => ({ a: 1 })",
			"inline object lit in arrow body"
		);

		// Unary token merge hazard
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EUnary(TUNeg, mkExpr(EUnary(TUNeg, ident("x")))))),
			"-(-x)",
			"nested unary neg"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EUnary(TUPlus, mkExpr(EUnary(TUPlus, ident("x")))))),
			"+(+x)",
			"nested unary plus"
		);

		// TERelNullEq precedence parenthesization
		assertEq(c,
			TsPrinterExpr.printExpr(mkExpr(EExt(TERelNullEq(bin(TBBitAnd, ident("a"), ident("b")), false)))),
			"(a & b) == null",
			"TERelNullEq wraps bitwise and"
		);
		assertEq(c,
			TsPrinterExpr.printExpr(mkExpr(EUnary(TUNot, mkExpr(EExt(TERelNullEq(ident("a"), false)))))),
			"!(a == null)",
			"unary not wraps TERelNullEq"
		);
		assertEq(c,
			TsPrinterExpr.printExpr(mkExpr(EExt(TERelNullEq(mkExpr(EExt(TENullishCoalesce(ident("a"), ident("b")))), false)))),
			"(a ?? b) == null",
			"TERelNullEq wraps nullish coalescing"
		);
	}

	static function testExprExt(c:TsTestCounts):Void {
		var w = new SourceWriter();
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TENonNullAssert(ident("x"))))),
			"x!",
			"TENonNullAssert"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TETypeof(ident("x"))))),
			"typeof x",
			"TETypeof"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TEInlineObjectLit([
				{name: "a", value: ident("a"), isShorthand: true},
				{name: "b", value: mkExpr(ELit(TLInt("2", 32, true))), isShorthand: false}
			])))),
			"{ a, b: 2 }",
			"TEInlineObjectLit"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TERuntimeHelperCall("boringSha256", [ident("bytes")]))), w),
			"boringSha256(bytes)",
			"TERuntimeHelperCall"
		);
		assertEq(c, w.sortedHelpers().join(","), "boringSha256", "requiredHelpers recorded");
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TEOptionalChain(ident("obj"), "prop")))),
			"obj?.prop",
			"TEOptionalChain"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TEStrictEq(ident("a"), ident("b"), false)))),
			"a === b",
			"TEStrictEq eq"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TEStrictEq(ident("a"), ident("b"), true)))),
			"a !== b",
			"TEStrictEq neq"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TETemplateLit(["hi ", "!"], [ident("name")])))),
			"`hi ${name}!`",
			"TETemplateLit"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(EExt(TEMathFround(mkExpr(ELit(TLFloat("1.5", 32))))))),
			"Math.fround(1.5)",
			"TEMathFround"
		);
		assertEq(c, 
			TsPrinterExpr.printExpr(mkExpr(ELit(TLInt("42", 64, true)))),
			"42n",
			"64-bit int literal"
		);
	}

	static function testStmtExt(c:TsTestCounts):Void {
		var w = new SourceWriter();
		var sp = CoreAst.emptySpan();
		TsPrinterStmt.printStmt(SExt(TSConstDestruct(["x", "y"], ident("pair"))), w);
		TsPrinterStmt.printStmt(
			SExt(TSTaggedUnionSwitch(
				ident("val"),
				"tag",
				[{tag: "Ok", body: [SReturn(ident("val"), sp)]}],
				[SThrow(ident("val"), sp)]
			)),
			w
		);
		TsPrinterStmt.printStmt(SExt(TSForOf("item", ident("items"), [SBreak(sp)])), w);
		TsPrinterStmt.printStmt(SExt(TSStringBufReturnThread(["out", "buf"], ident("writeAll"))), w);
		TsPrinterStmt.printStmt(SExpr(mkExpr(ERecordLit(null, [{name: "p", value: ident("q")}])), sp), w);

		var out = w.finish();
		assertContains(c, out, "const [x, y] = pair;", "TSConstDestruct");
		assertContains(c, out, "switch (val.tag) {", "TSTaggedUnionSwitch header");
		assertContains(c, out, "case \"Ok\": {", "TSTaggedUnionSwitch case");
		assertContains(c, out, "default: {", "TSTaggedUnionSwitch default");
		assertContains(c, out, "const _for_step_item = _for_iter_item.next();", "TSForOf step");
		assertContains(c, out, "if (_for_step_item.done) break;", "TSForOf done");
		assertContains(c, out, "[out, buf] = writeAll;", "TSStringBufReturnThread");
		assertContains(c, out, "({ p: q });", "SExpr wraps object literal");
	}

	static function testDeclExtAndFile(c:TsTestCounts):Void {
		var sp = CoreAst.emptySpan();
		var numTy:TType<TsTyExt> = CoreAst.floatType(64, FloatRole.FRValue);
		var file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> = {
			moduleName: "demo",
			outputPath: "demo.ts",
			isTest: true,
			headerComments: ["Generated"],
			imports: [
				{
					kind: TIKNamed([{name: "BoringResult", alias: null}]),
					canonicalPath: "./runtime",
					sortKey: "runtime",
					isTestOnly: false
				}
			],
			requiredHelpers: [],
			decls: [
				DExt(TDExternBinding("node:child_process", "spawnSync", "nodeSpawnSync")),
				DExt(TDTypeAliasExport("Id", [], CoreAst.stringType())),
				DExt(TDTaggedUnionDecl("Outcome", [{name: "T", bounds: []}], [
					{tag: "Ok", fields: [{name: "value", ty: TTyParam("T")}]},
					{tag: "Err", fields: [{name: "msg", ty: CoreAst.stringType()}]}
				])),
				DExt(TDRuntimeHelperDecl("idHelper", "function idHelper(x: number): number {\n  return x;\n}\n")),
				DExt(TDExportModifier(false, DConst({
					name: "ANSWER",
					ty: numTy,
					visibility: TVPrivate,
					mutability: TMConst,
					isStatic: false,
					init: mkExpr(ELit(TLInt("42", 32, true))),
					span: sp
				}))),
				DTestSuite(
					"MathSuite",
					[],
					[],
					[{
						suiteName: "MathSuite",
						name: "adds two",
						returnsResult: false,
						body: [SReturn(null, sp)],
						span: sp
					}],
					sp
				)
			]
		};

		var out = TsPrinterDecl.printFile(file);
		assertContains(c, out, "// Generated", "file header");
		assertContains(c, out, "import { BoringResult } from \"./runtime\";", "file import");
		assertContains(c, out, "import { spawnSync as nodeSpawnSync } from \"node:child_process\";", "TDExternBinding");
		assertContains(c, out, "export type Id = string;", "TDTypeAliasExport");
		assertContains(c, out, "export type Outcome<T> = { tag: \"Ok\"; value: T } | { tag: \"Err\"; msg: string };", "TDTaggedUnionDecl");
		assertContains(c, out, "function idHelper(x: number): number {", "TDRuntimeHelperDecl");
		assertContains(c, out, "export const ANSWER: number = 42;", "TDExportModifier");
		assertContains(c, out, "export function test_adds_two(): void {", "DTestSuite test case");

		var pointFile:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> = {
			moduleName: "point",
			outputPath: "point.ts",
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
						{name: "x", ty: numTy, visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: sp},
						{name: "y", ty: numTy, visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: sp}
					],
					methods: [],
					statics: [],
					staticMethods: [],
					span: sp
				})
			]
		};
		var pointOut = TsPrinterDecl.printFile(pointFile);
		assertContains(c, pointOut, "constructor(x: number, y: number) {", "TS auto-ctor signature");
		assertContains(c, pointOut, "this.x = x;", "TS auto-ctor init x");

		// R75A: empty SortedTableBuilder.build() folds to .empty() singleton
		var emptySetBuild = mkExpr(ECall(
			TCTMethod(
				mkExpr(ECall(
					TCTNew("SortedSetTableBuilder", [numTy]),
					[mkExpr(EArrayLit([])), mkExpr(EIdent("compareSortedInts"))]
				)),
				"build"
			),
			[]
		));
		assertEq(
			c,
			TsPrinterExpr.printExpr(emptySetBuild),
			"SortedSetTableBuilder.empty<number>(compareSortedInts)",
			"R75A empty SortedSetTableBuilder.build()"
		);
		var emptyMapBuild = mkExpr(ECall(
			TCTMethod(
				mkExpr(ECall(
					TCTNew("SortedMapTableBuilder", [numTy, CoreAst.stringType()]),
					[mkExpr(EArrayLit([])), mkExpr(EArrayLit([])), mkExpr(EIdent("compareSortedInts"))]
				)),
				"build"
			),
			[]
		));
		assertEq(
			c,
			TsPrinterExpr.printExpr(emptyMapBuild),
			"SortedMapTableBuilder.empty<number, string>(compareSortedInts)",
			"R75A empty SortedMapTableBuilder.build()"
		);

		// R75D: SReturn(EBlockExpr(...)) emits block directly without IIFE closure
		var retBlock = SReturn(
			mkExpr(EBlockExpr(
				[SLocal("acc", numTy, TMVar, mkExpr(ELit(TLFloat("0.0", 64))), sp)],
				mkExpr(EIdent("acc"))
			)),
			sp
		);
		var retBlockWriter = new SourceWriter();
		TsPrinterStmt.printStmt(retBlock, retBlockWriter);
		var retBlockOut = retBlockWriter.finish();
		assertContains(c, retBlockOut, "let acc: number = 0.0;", "R75D flattened block stmt");
		assertContains(c, retBlockOut, "return acc;", "R75D flattened block tail return");
		assertEq(c, retBlockOut.indexOf("(() => {") < 0 ? "ok" : "bad", "ok", "R75D no IIFE wrapper");

		// R76B: SLocal and SAssign(EIdent, EBlockExpr) flatten without IIFE
		var localBlock = SLocal(
			"pe",
			numTy,
			TMConst,
			mkExpr(EBlockExpr(
				[SLocal("tmp", numTy, TMVar, mkExpr(ELit(TLFloat("1.0", 64))), sp)],
				mkExpr(EIdent("tmp"))
			)),
			sp
		);
		var localBlockWriter = new SourceWriter();
		TsPrinterStmt.printStmt(localBlock, localBlockWriter);
		var localBlockOut = localBlockWriter.finish();
		assertContains(c, localBlockOut, "let pe: number;", "R76B SLocal decl");
		assertContains(c, localBlockOut, "let tmp: number = 1.0;", "R76B SLocal inner stmt");
		assertContains(c, localBlockOut, "pe = tmp;", "R76B SLocal tail assign");
		assertEq(c, localBlockOut.indexOf("(() => {") < 0 ? "ok" : "bad", "ok", "R76B SLocal no IIFE");

		var assignBlock = SAssign(
			ident("out"),
			null,
			mkExpr(EBlockExpr(
				[SLocal("tmp", numTy, TMVar, mkExpr(ELit(TLFloat("2.0", 64))), sp)],
				mkExpr(EIdent("tmp"))
			)),
			sp
		);
		var assignBlockWriter = new SourceWriter();
		TsPrinterStmt.printStmt(assignBlock, assignBlockWriter);
		var assignBlockOut = assignBlockWriter.finish();
		assertContains(c, assignBlockOut, "let tmp: number = 2.0;", "R76B SAssign inner stmt");
		assertContains(c, assignBlockOut, "out = tmp;", "R76B SAssign tail assign");
		assertEq(c, assignBlockOut.indexOf("(() => {") < 0 ? "ok" : "bad", "ok", "R76B SAssign no IIFE");

		var shadowBlock = SLocal(
			"s",
			CoreAst.stringType(),
			TMConst,
			mkExpr(EBlockExpr(
				[SLocal("s", CoreAst.stringType(), TMConst, mkExpr(ELit(TLString("x"))), sp)],
				mkExpr(EIdent("s"))
			)),
			sp
		);
		var shadowBlockWriter = new SourceWriter();
		TsPrinterStmt.printStmt(shadowBlock, shadowBlockWriter);
		var shadowBlockOut = shadowBlockWriter.finish();
		assertContains(c, shadowBlockOut, "(() => {", "R76B shadowed local keeps IIFE");

		var emptyBlockExpr = mkExpr(EBlockExpr([], mkExpr(ELit(TLFloat("3.0", 64)))));
		var emptyBlockOut = TsPrinterExpr.printExpr(emptyBlockExpr);
		assertEq(c, emptyBlockOut, "3.0", "R77 empty EBlockExpr unwraps tail");

		var nestedBlockExpr = mkExpr(EBlockExpr(
			[SLocal("res", numTy, TMConst, mkExpr(ELit(TLFloat("1.0", 64))), sp)],
			mkExpr(EBlockExpr(
				[SLocal("okVal", numTy, TMConst, mkExpr(EIdent("res")), sp)],
				mkExpr(EIdent("okVal"))
			))
		));
		var nestedBlockOut = TsPrinterExpr.printExpr(nestedBlockExpr);
		assertEq(c, Std.string(nestedBlockOut.split("(() => {").length - 1), "1", "R77 nested EBlockExpr single IIFE");
		assertEq(c, nestedBlockOut.indexOf("return (() => {") < 0 ? "ok" : "bad", "ok", "R77 nested EBlockExpr no return IIFE");
		assertContains(c, nestedBlockOut, "return okVal;", "R77 nested EBlockExpr inner return");

		var nestedReturnStmt = SReturn(nestedBlockExpr, sp);
		var nestedRetWriter = new SourceWriter();
		TsPrinterStmt.printStmt(nestedReturnStmt, nestedRetWriter);
		var nestedRetOut = nestedRetWriter.finish();
		assertEq(c, nestedRetOut.indexOf("(() => {") < 0 ? "ok" : "bad", "ok", "R77 nested SReturn EBlockExpr no IIFE");
		assertContains(c, nestedRetOut, "return okVal;", "R77 nested SReturn inner return");

		// R91A: TDZ-shadowing SLocal in EBlockExpr (e.g. hexByte inlined into hexU32(v))
		var tdzBlockExpr = mkExpr(EBlockExpr(
			[
				SLocal("b", numTy, TMConst, mkExpr(EIdent("v")), sp),
				SLocal("v", numTy, TMConst, mkExpr(EIdent("b")), sp)
			],
			mkExpr(EIdent("v"))
		));
		var tdzOut = TsPrinterExpr.printExpr(tdzBlockExpr);
		assertContains(c, tdzOut, "const b: number = v;\n  {\n    const v: number = b;\n    return v;\n  }", "R91A TDZ local wrapped in nested block");

		var tdzSelfBlockExpr = mkExpr(EBlockExpr(
			[SLocal("v", numTy, TMConst, mkExpr(EIdent("v")), sp)],
			mkExpr(EIdent("v"))
		));
		var tdzSelfOut = TsPrinterExpr.printExpr(tdzSelfBlockExpr);
		assertContains(c, tdzSelfOut, "{\n    const v: number = v;\n    return v;\n  }", "R91A tdzIdx==0 terminates without recursion");

		var tdzNestedTailExpr = mkExpr(EBlockExpr(
			[SLocal("b", numTy, TMConst, mkExpr(EIdent("v")), sp)],
			mkExpr(EBlockExpr(
				[SLocal("v", numTy, TMConst, mkExpr(EIdent("b")), sp)],
				mkExpr(EIdent("v"))
			))
		));
		var tdzNestedTailOut = TsPrinterExpr.printExpr(tdzNestedTailExpr);
		assertContains(c, tdzNestedTailOut, "const b: number = v;\n  {\n    const v: number = b;\n    return v;\n  }", "R91A nested EBlockExpr tail TDZ wrapped");

		assertContains(c, pointOut, "this.y = y;", "TS auto-ctor init y");

		// Beep runtime helper routing (no built-in prototype monkey-patching).
		var i32Ty = TTyScalar(TSInt32);
		var i64Ty = TTyScalar(TSInt64);
		var strTy = CoreAst.stringType();
		var setTy = TTyNamed("Set", "Set", [i32Ty]);
		var mapTy = TTyNamed("Map", "Map", [strTy, i32Ty]);
		var decTy = TTyNamed("Decimal128", "Decimal128", []);

		var typed = (k:TExprKind<TsStmtExt, TsExprExt, TsTyExt>, t:TType<TsTyExt>) -> CoreAst.mkExpr(k, t, sp);

		var u32AtExpr = mkExpr(ECall(TCTMethod(mkExpr(EIdent("buf")), "u32leAt"), [mkExpr(ELit(TLInt("0", 32, true)))]));
		assertEq(c, TsPrinterExpr.printExpr(u32AtExpr), "__beepOps.u32leAt(buf, 0)", "beepOps u32leAt");

		var addI32 = mkExpr(ECall(TCTMethod(typed(EIdent("a"), i32Ty), "checkedAdd"), [typed(EIdent("b"), i32Ty)]));
		assertEq(c, TsPrinterExpr.printExpr(addI32), "__beepOps.checkedAdd(a, b)", "beepOps checkedAdd i32");

		var addI64 = mkExpr(ECall(TCTMethod(typed(EIdent("a"), i64Ty), "checkedAdd"), [typed(EIdent("b"), i64Ty)]));
		assertEq(c, TsPrinterExpr.printExpr(addI64), "__beepOps.checkedAddBig(a, b)", "beepOps checkedAddBig i64");

		var addDec = mkExpr(ECall(TCTMethod(typed(EIdent("d"), decTy), "checkedAdd"), [typed(EIdent("e"), decTy)]));
		assertEq(c, TsPrinterExpr.printExpr(addDec), "d.checkedAdd(e)", "Decimal128.checkedAdd stays method call");

		var lowerExpr = mkExpr(ECall(TCTMethod(typed(EIdent("s"), strTy), "toLowerAscii"), []));
		assertEq(c, TsPrinterExpr.printExpr(lowerExpr), "__beepOps.toLowerAscii(s)", "beepOps toLowerAscii");

		var toF32Expr = mkExpr(ECall(TCTMethod(typed(EIdent("x"), numTy), "toF32"), []));
		assertEq(c, TsPrinterExpr.printExpr(toF32Expr), "__beepOps.toF32(x)", "beepOps toF32");

		var setNewExpr = mkExpr(ECall(TCTStaticMethod("Set", "new"), []));
		assertEq(c, TsPrinterExpr.printExpr(setNewExpr), "new Set()", "Set.new lowered to new Set()");

		var mapNewExpr = mkExpr(ECall(TCTStaticMethod("Map", "new"), []));
		assertEq(c, TsPrinterExpr.printExpr(mapNewExpr), "new Map()", "Map.new lowered to new Map()");

		var setContainsExpr = mkExpr(ECall(TCTMethod(typed(EIdent("st"), setTy), "contains"), [typed(EIdent("v"), i32Ty)]));
		assertEq(c, TsPrinterExpr.printExpr(setContainsExpr), "__beepOps.setContains(st, v)", "beepOps setContains");

		var setInsertExpr = mkExpr(ECall(TCTMethod(typed(EIdent("st"), setTy), "insert"), [typed(EIdent("v"), i32Ty)]));
		assertEq(c, TsPrinterExpr.printExpr(setInsertExpr), "__beepOps.setInsert(st, v)", "beepOps setInsert");

		var setLenExpr = mkExpr(EField(typed(EIdent("st"), setTy), "length"));
		assertEq(c, TsPrinterExpr.printExpr(setLenExpr), "__beepOps.setLength(st)", "beepOps setLength");

		var mapInsertExpr = mkExpr(ECall(TCTMethod(typed(EIdent("mp"), mapTy), "insert"), [typed(EIdent("k"), strTy), typed(EIdent("v"), i32Ty)]));
		assertEq(c, TsPrinterExpr.printExpr(mapInsertExpr), "__beepOps.mapInsert(mp, k, v)", "beepOps mapInsert");
	}

	static function testAuditRegressionGuards(c:TsTestCounts):Void {
		var sp = CoreAst.emptySpan();
		var numTy = TTyScalar(TSInt32);
		var strTy = CoreAst.stringType();
		var boolTy = CoreAst.boolType();
		var mkE = (k:TExprKind<TsStmtExt, TsExprExt, TsTyExt>) -> CoreAst.mkExpr(k, numTy, sp);
		var mkT = (k:TExprKind<TsStmtExt, TsExprExt, TsTyExt>, t:TType<TsTyExt>) -> CoreAst.mkExpr(k, t, sp);

		var errRetObj = mkE(EExt(TEInlineObjectLit([
			{name: "ok", value: mkT(ELit(TLBool(false)), boolTy), isShorthand: false},
			{name: "error", value: mkE(EIdent("errVal")), isShorthand: false}
		])));
		var rpTrigger = mkE(EBlockExpr([
			SLocal("_res", numTy, TMConst, mkE(EIdent("raw")), sp),
			SIf(
				mkT(EField(mkE(EIdent("_res")), "ok"), boolTy),
				[SLocal("okVal", numTy, TMConst, mkE(EField(mkE(EIdent("_res")), "value")), sp)],
				[
					SLocal("errVal", numTy, TMConst, mkE(EField(mkE(EIdent("_res")), "error")), sp),
					SReturn(errRetObj, sp)
				],
				sp
			),
			SReturn(mkE(EIdent("okVal")), sp)
		], null));

		var outerBlock = mkE(EBlockExpr(
			[
				SLocal("x", numTy, TMConst, mkE(ELit(TLFloat("1.0", 64))), sp),
				SLocal("sb", strTy, TMVar, mkT(ELit(TLString("")), strTy), sp),
				SExt(TSConstDestruct(["a", "b"], mkE(EIdent("pair")))),
				SExt(TSStringBufReturnThread(["sb"], mkE(ECall(TCTFreeFunc("emit", null), [mkT(EIdent("sb"), strTy)]))))
			],
			mkE(EExt(TEInlineObjectLit([
				{name: "x", value: mkE(EIdent("x")), isShorthand: true},
				{name: "a", value: mkE(EIdent("a")), isShorthand: true},
				{name: "b", value: mkE(EIdent("b")), isShorthand: true},
				{name: "sb", value: mkT(EIdent("sb"), strTy), isShorthand: true},
				{name: "r", value: rpTrigger, isShorthand: false}
			])))
		));

		var fnDecl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> = DFunc({
			name: "auditRegressionTest",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: numTy,
			body: [SReturn(outerBlock, sp)],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: sp
		});
		var file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> = {
			moduleName: "auditRegression",
			outputPath: "auditRegression.ts",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [fnDecl]
		};
		var optFile = TsAstPasses.runFile(file);
		var printed = TsPrinterDecl.printFile(optFile);

		// 1. TEInlineObjectLit shorthand must expand to `name: renamed` when renamed
		assertContains(c, printed, "x: x__rp_blk_", "Audit TEInlineObjectLit expands shorthand x");
		assertEq(c, printed.indexOf("{ x,") < 0 ? "ok" : "bad", "ok", "Audit no corrupt shorthand x");

		// 2. TSConstDestruct bindings are freshened and referenced in tail
		assertContains(c, printed, "const [a__rp_blk_", "Audit TSConstDestruct fresh a");
		assertContains(c, printed, "b__rp_blk_", "Audit TSConstDestruct fresh b");
		assertContains(c, printed, "a: a__rp_blk_", "Audit tail uses fresh a");
		assertContains(c, printed, "b: b__rp_blk_", "Audit tail uses fresh b");

		// 3. TSStringBufReturnThread LHS target is renamed to match renamed local
		assertContains(c, printed, "sb__rp_blk_", "Audit TSStringBufReturnThread fresh sb");
		assertContains(c, printed, " = emit(sb__rp_blk_", "Audit TSStringBufReturnThread call arg renamed");
		assertEq(c, printed.indexOf("\n  sb = emit(") < 0 ? "ok" : "bad", "ok", "Audit TSStringBufReturnThread LHS not stale sb");

		// 4. Template literal escapes carriage return and type string literal escapes control chars / line separators
		var crTpl = mkT(EExt(TETemplateLit(["a\rb"], [])), strTy);
		assertEq(c, TsPrinterExpr.printExpr(crTpl), "`a\\rb`", "Template literal escapes CR");
		var litUnion = TTyExt(TTUnion([TTyExt(TTLiteralStr("a\x01\u2028\u2029b"))]));
		assertEq(c, TsPrinterType.printType(litUnion), "\"a\\u0001\\u2028\\u2029b\"", "Type literal escapes control chars and U+2028/U+2029");

		// 5. BigInt (Int64/UInt64) default arg literals receive `n` suffix
		TsPrinterDecl.registerMetaDefaults("demo.BigIntDefaults", "withBigIntDefaults", [
			brbr.passes.DefaultArgPass.DefaultArgValue.DAVInt(0),
			brbr.passes.DefaultArgPass.DefaultArgValue.DAVInt(42),
			brbr.passes.DefaultArgPass.DefaultArgValue.DAVInt(5),
			brbr.passes.DefaultArgPass.DefaultArgValue.DAVInt(7)
		]);
		var i64DefFile:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> = {
			moduleName: "bigIntDefaults",
			outputPath: "bigIntDefaults.ts",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DClass({
				name: "BigIntDefaults",
				fullName: "demo.BigIntDefaults",
				visibility: TVPublic,
				typeParams: [],
				superType: null,
				interfaces: [],
				isFinal: false,
				isValueType: false,
				isDataClass: false,
				fields: [],
				statics: [],
				ctor: null,
				methods: [],
				staticMethods: [{
					name: "withBigIntDefaults",
					visibility: TVPublic,
					typeParams: [],
					params: [
						{name: "a", label: null, ty: TTyScalar(TSInt64), isMutable: false, isOptional: true, isInout: false, span: sp},
						{name: "b", label: null, ty: TTyScalar(TSUInt64), isMutable: false, isOptional: true, isInout: false, span: sp},
						{name: "c", label: null, ty: TTyNullable(TTyScalar(TSInt64)), isMutable: false, isOptional: true, isInout: false, span: sp},
						{name: "d", label: null, ty: TTyScalar(TSInt32), isMutable: false, isOptional: true, isInout: false, span: sp}
					],
					retType: CoreAst.voidType(),
					body: [],
					isStatic: true,
					isAsync: false,
					isOverride: false,
					span: sp
				}],
				span: sp
			})]
		};
		var bigIntPrinted = TsPrinterDecl.printFile(i64DefFile);
		TsPrinterDecl.clearMetaDefaults();
		assertContains(c, bigIntPrinted, "a: bigint = 0n", "Int64 default arg gets n suffix");
		assertContains(c, bigIntPrinted, "b: bigint = 42n", "UInt64 default arg gets n suffix");
		assertContains(c, bigIntPrinted, "c: bigint | null = 5n", "Nullable Int64 default arg gets n suffix");
		assertContains(c, bigIntPrinted, "d: number = 7", "Int32 default arg stays plain number");

		var errIdent = CoreAst.mkExpr(EIdent("myErr"), TTyExt(TTUnknown), sp);
		var nestedErrTestFile:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> = {
			moduleName: "NestedErr",
			outputPath: "nested_err.test.ts",
			isTest: true,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DTestSuite("NestedErr", [], [], [{
				suiteName: "NestedErr",
				name: "outerErrInIf",
				returnsResult: true,
				body: [
					SLocal("myErr", TTyNamed("", "CustomErr", []), TMConst, CoreAst.mkExpr(ELit(TLString("boom")), TTyNamed("", "CustomErr", []), sp), sp),
					SIf(
						CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), sp),
						[SReturn(CoreAst.mkExpr(EExt(TEInlineObjectLit([
							{name: "ok", value: CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), sp), isShorthand: false},
							{name: "error", value: errIdent, isShorthand: false}
						])), TTyExt(TTUnknown), sp), sp)],
						null,
						sp
					)
				],
				span: sp
			}], sp)]
		};
		var nestedErrPrinted = TsPrinterDecl.printFile(nestedErrTestFile);
		assertContains(c, nestedErrPrinted, "BoringResult<void, CustomErr>", "scanTestResultReturns tracks outer error local into nested SIf");

		var i32 = CoreAst.int32Type();
		var arrTy = TTyArray(i32, false);
		var arrId = CoreAst.mkExpr(EIdent("arr"), arrTy, sp);
		var iId = CoreAst.mkExpr(EIdent("i"), i32, sp);
		var idxExpr = CoreAst.mkExpr(EIndex(arrId, iId), i32, sp);
		var wImpure = new brbr.printer.SourceWriter();
		TsPrinterStmt.printStmt(SAssign(idxExpr, TBAdd, CoreAst.mkExpr(ECall(TCTFreeFunc("f", null), []), i32, sp), sp), wImpure);
		var impureOut = wImpure.finish();
		assertContains(c, impureOut, "const _cidx_r = arr;", "compound index assign caches recv ident when RHS has side effects");
		assertContains(c, impureOut, "const _cidx_k = i;", "compound index assign caches idx ident when RHS has side effects");

		var wPure = new brbr.printer.SourceWriter();
		TsPrinterStmt.printStmt(SAssign(idxExpr, TBAdd, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32, sp), sp), wPure);
		var pureOut = wPure.finish();
		assertEq(c, Std.string(pureOut.indexOf("_cidx_r") == -1 && pureOut.indexOf("_cidx_k") == -1), "true", "compound index assign skips temps for pure RHS");

		var wMutBound = new brbr.printer.SourceWriter();
		TsPrinterStmt.printStmt(SForRange("i", CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32, sp), CoreAst.mkExpr(EIdent("n"), i32, sp), false, [
			SAssign(CoreAst.mkExpr(EIdent("n"), i32, sp), null, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32, sp), sp)
		], sp), wMutBound);
		assertContains(c, wMutBound.finish(), "for (let i = 0, _i_bound = n; i < _i_bound; i++)", "SForRange hoists bound ident when body mutates it");

		var wCleanBound = new brbr.printer.SourceWriter();
		TsPrinterStmt.printStmt(SForRange("i", CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32, sp), CoreAst.mkExpr(EIdent("n"), i32, sp), false, [
			SAssign(CoreAst.mkExpr(EIdent("sum"), i32, sp), TBAdd, iId, sp)
		], sp), wCleanBound);
		assertContains(c, wCleanBound.finish(), "for (let i = 0; i < n; i++)", "SForRange keeps bare bound ident when body does not mutate it");

		var wEmptyCatch = new brbr.printer.SourceWriter();
		TsPrinterStmt.printStmt(STryCatch(
			[SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("risky", null), []), CoreAst.voidType(), sp), sp)],
			"err",
			null,
			[],
			[SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("cleanup", null), []), CoreAst.voidType(), sp), sp)],
			sp
		), wEmptyCatch);
		var emptyCatchOut = wEmptyCatch.finish();
		assertContains(c, emptyCatchOut, "} catch (err: any) {", "empty catch block with finally is preserved");
		assertContains(c, emptyCatchOut, "} finally {", "finally block after empty catch is preserved");

		var i64 = CoreAst.int64Type();
		var wUShr = new brbr.printer.SourceWriter();
		var ushrExpr = CoreAst.mkExpr(
			EBinary(TBUShr, CoreAst.mkExpr(EIdent("x"), i64, sp), CoreAst.mkExpr(ELit(TLInt("4", 32, true)), i32, sp)),
			i64,
			sp
		);
		wUShr.writeln(TsPrinterExpr.printExpr(ushrExpr, wUShr));
		var ushrOut = wUShr.finish();
		assertEq(c, Std.string(ushrOut.indexOf("4n") == -1), "true", "TBUShr does not coerce shift count literal to BigInt");

		var wShl = new brbr.printer.SourceWriter();
		var shlExpr = CoreAst.mkExpr(
			EBinary(TBShl, CoreAst.mkExpr(EIdent("x"), i64, sp), CoreAst.mkExpr(EIdent("n"), i32, sp)),
			i64,
			sp
		);
		wShl.writeln(TsPrinterExpr.printExpr(shlExpr, wShl));
		var shlOut = wShl.finish();
		assertContains(c, shlOut, "BigInt.asIntN(64, x << (BigInt(n) & 63n))", "TBShl coerces number RHS, masks by 63n, and wraps to Int64");

		var wShr = new brbr.printer.SourceWriter();
		var shrExpr = CoreAst.mkExpr(
			EBinary(TBShr, CoreAst.mkExpr(EIdent("x"), i64, sp), CoreAst.mkExpr(EIdent("m"), i64, sp)),
			i64,
			sp
		);
		wShr.writeln(TsPrinterExpr.printExpr(shrExpr, wShr));
		var shrOut = wShr.finish();
		assertContains(c, shrOut, "BigInt.asIntN(64, x >> (m & 63n))", "TBShr masks bigint RHS by 63n and wraps to Int64");

		var objTy = TTyNamed("Obj", "Obj", []);
		var fieldRecvCall = CoreAst.mkExpr(ECall(TCTFreeFunc("getObj", null), []), objTy, sp);
		var bareField = CoreAst.mkExpr(EField(fieldRecvCall, "x"), TTyNullable(i32), sp);
		var assertedField = CoreAst.mkExpr(EExt(TENonNullAssert(bareField)), i32, sp);
		var wField = new brbr.printer.SourceWriter();
		TsPrinterStmt.printStmt(SAssign(assertedField, TBAdd, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32, sp), sp), wField);
		var fieldOut = wField.finish();
		assertContains(c, fieldOut, "const _cfield_r = getObj();", "compound field assign caches impure recv");
		assertContains(c, fieldOut, "_cfield_r.x = _cfield_r.x! + 1;", "compound field assign reuses cached recv");

		var tsRt = brbr.targets.ts.TsRuntime.TEST_SOURCE;
		assertContains(c, tsRt, "a instanceof Date || b instanceof Date", "Test.deepEquals handles Date");
		assertContains(c, tsRt, "Object.is(a.getTime(), b.getTime())", "Test.deepEquals uses Object.is for Date NaN");
		assertContains(c, tsRt, "a instanceof Map || b instanceof Map", "Test.deepEquals handles Map");
		assertContains(c, tsRt, "a instanceof Set || b instanceof Set", "Test.deepEquals handles Set");
	}
}

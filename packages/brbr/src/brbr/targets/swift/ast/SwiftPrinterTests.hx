package brbr.targets.swift.ast;

import bir.IrTypes.FloatRole;
import brbr.host.HostIo;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;

private class SwiftTestCounts {
	public var passed:Int;
	public var failed:Int;

	public function new() {
		passed = 0;
		failed = 0;
	}
}

class SwiftPrinterTests {
	public static function main():Void {
		var c = new SwiftTestCounts();
		var failCount = runAllWithCounts(c);
		if (failCount > 0) {
			HostIo.printLine("SwiftPrinterTests FAILED: " + Std.string(failCount) + " failure(s), " + Std.string(c.passed) + " passed.");
			throw "SwiftPrinterTests failed: " + Std.string(failCount);
		}
		HostIo.printLine("SwiftPrinterTests OK: " + Std.string(c.passed) + " assertions passed.");
	}

	public static function runAll():Int {
		var c = new SwiftTestCounts();
		return runAllWithCounts(c);
	}

	static function runAllWithCounts(c:SwiftTestCounts):Int {
		testTypes(c);
		testPrecedence(c);
		testExprExt(c);
		testStmtExt(c);
		testDeclExt(c);
		testFullFileAndTestSuite(c);
		return c.failed;
	}

	static function assertEq(c:SwiftTestCounts, label:String, actual:String, expected:String):Void {
		if (actual == expected) {
			c.passed = c.passed + 1;
		} else {
			c.failed = c.failed + 1;
			HostIo.printLine("FAIL [" + label + "]");
			HostIo.printLine("  expected: " + expected);
			HostIo.printLine("  actual:   " + actual);
		}
	}

	static function assertContains(c:SwiftTestCounts, label:String, actual:String, needle:String):Void {
		if (actual.indexOf(needle) >= 0) {
			c.passed = c.passed + 1;
		} else {
			c.failed = c.failed + 1;
			HostIo.printLine("FAIL [" + label + "] missing substring: " + needle);
			HostIo.printLine("  actual: " + actual);
		}
	}

	static function mkIdent(name:String):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EIdent(name), CoreAst.int32Type(), CoreAst.emptySpan());
	}

	static function mkInt(val:String):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(ELit(TLInt(val, 32, true)), CoreAst.int32Type(), CoreAst.emptySpan());
	}

	static function mkBin(
		op:TBinOp,
		left:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		right:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EBinary(op, left, right), CoreAst.int32Type(), CoreAst.emptySpan());
	}

	static function mkCoalesce(
		left:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		right:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SENilCoalesce(left, right)), CoreAst.int32Type(), CoreAst.emptySpan());
	}

	static function testTypes(c:SwiftTestCounts):Void {
		assertEq(c, "TSVoid", SwiftPrinterType.printType(CoreAst.voidType()), "Void");
		assertEq(c, "TSUnit", SwiftPrinterType.printType(CoreAst.unitType()), "Void");
		assertEq(c, "TSBool", SwiftPrinterType.printType(CoreAst.boolType()), "Bool");
		assertEq(c, "TSInt8", SwiftPrinterType.printType(CoreAst.int8Type()), "Int8");
		assertEq(c, "TSInt16", SwiftPrinterType.printType(CoreAst.int16Type()), "Int16");
		assertEq(c, "TSInt32", SwiftPrinterType.printType(CoreAst.int32Type()), "Int32");
		assertEq(c, "TSInt64", SwiftPrinterType.printType(CoreAst.int64Type()), "Int64");
		assertEq(c, "TSUInt8", SwiftPrinterType.printType(CoreAst.uint8Type()), "UInt8");
		assertEq(c, "TSUInt16", SwiftPrinterType.printType(CoreAst.uint16Type()), "UInt16");
		assertEq(c, "TSUInt32", SwiftPrinterType.printType(CoreAst.uint32Type()), "UInt32");
		assertEq(c, "TSUInt64", SwiftPrinterType.printType(CoreAst.uint64Type()), "UInt64");
		assertEq(c, "TSString", SwiftPrinterType.printType(CoreAst.stringType()), "String");
		assertEq(c, "TSChar", SwiftPrinterType.printType(CoreAst.charType()), "UnicodeScalar");
		assertEq(c, "TSBytes", SwiftPrinterType.printType(CoreAst.bytesType()), "[UInt8]");
		assertEq(c, "TSNever", SwiftPrinterType.printType(CoreAst.neverType()), "Never");
		assertEq(c, "Float32", SwiftPrinterType.printType(CoreAst.floatType(32, FloatRole.FRValue)), "Float");
		assertEq(c, "Float64", SwiftPrinterType.printType(CoreAst.floatType(64, FloatRole.FRValue)), "Double");
		assertEq(c, "Nullable", SwiftPrinterType.printType(CoreAst.nullableType(CoreAst.int32Type())), "Int32?");
		assertEq(c, "Array", SwiftPrinterType.printType(CoreAst.arrayType(CoreAst.stringType(), false)), "[String]");
		assertEq(c, "Tuple", SwiftPrinterType.printType(TTyTuple([CoreAst.int32Type(), CoreAst.boolType()])), "(Int32, Bool)");
		assertEq(c, "Result", SwiftPrinterType.printType(CoreAst.resultType(CoreAst.int32Type(), CoreAst.stringType())), "Result<Int32, String>");
		var fnTy:TType<SwiftTyExt> = TTyFn([{name: "x", ty: CoreAst.int32Type(), isOptional: false}], CoreAst.boolType());
		assertEq(c, "FnType", SwiftPrinterType.printType(fnTy), "(Int32) -> Bool");
		assertEq(c, "NullableFn", SwiftPrinterType.printType(CoreAst.nullableType(fnTy)), "((Int32) -> Bool)?");
		assertEq(c, "STImplicitUnwrap", SwiftPrinterType.printType(TTyExt(STImplicitUnwrap(CoreAst.stringType()))), "String!");
		assertEq(c, "STInOut", SwiftPrinterType.printType(TTyExt(STInOut(CoreAst.int32Type()))), "inout Int32");
		assertEq(c, "STEscaping", SwiftPrinterType.printType(TTyExt(STEscaping(fnTy))), "@escaping (Int32) -> Bool");
		assertEq(c, "STExistential", SwiftPrinterType.printType(TTyExt(STExistential("Equatable"))), "any Equatable");
		assertEq(c, "STArraySlice", SwiftPrinterType.printType(TTyExt(STArraySlice(CoreAst.uint8Type()))), "ArraySlice<UInt8>");
		assertEq(c, 
			"printTypeParams",
			SwiftPrinterType.printTypeParams([
				{name: "T", bounds: [TTyNamed("Equatable", "Equatable", []), TTyNamed("Hashable", "Hashable", [])]},
				{name: "U", bounds: []}
			]),
			"<T: Equatable & Hashable, U>"
		);
		assertEq(c, "SALOpen", SwiftPrinterType.printAccessLevel(SALOpen), "open");
		assertEq(c, "SALPublic", SwiftPrinterType.printAccessLevel(SALPublic), "public");
		assertEq(c, "SALInternal", SwiftPrinterType.printAccessLevel(SALInternal), "internal");
		assertEq(c, "SALFilePrivate", SwiftPrinterType.printAccessLevel(SALFilePrivate), "fileprivate");
		assertEq(c, "SALPrivate", SwiftPrinterType.printAccessLevel(SALPrivate), "private");
		assertEq(c, 
			"printWhereClauses",
			SwiftPrinterType.printWhereClauses([
				SWCConforms("T", TTyNamed("Codable", "Codable", [])),
				SWCEqual(TTyParam("T"), CoreAst.stringType())
			]),
			"where T: Codable, T == String"
		);
	}

	static function mkE(
		kind:TExprKind<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		ty:TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(kind, ty, CoreAst.emptySpan());
	}

	static function testPrecedence(c:SwiftTestCounts):Void {
		var a = mkIdent("a");
		var b = mkIdent("b");
		var cExpr = mkIdent("c");
		var i32:TType<SwiftTyExt> = CoreAst.int32Type();
		var boolTy:TType<SwiftTyExt> = CoreAst.boolType();

		// ?? is right-associative (ARight) at level 10.
		assertEq(c, "coalesce-right-assoc", SwiftPrinterExpr.printRootExpr(mkCoalesce(a, mkCoalesce(b, cExpr))), "a ?? b ?? c");
		assertEq(c, "coalesce-left-group", SwiftPrinterExpr.printRootExpr(mkCoalesce(mkCoalesce(a, b), cExpr)), "(a ?? b) ?? c");

		// ?? (10) is ABOVE comparison (7, ANone).
		assertEq(c, "coalesce-in-eq", SwiftPrinterExpr.printRootExpr(mkBin(TBEq, mkCoalesce(a, b), cExpr)), "a ?? b == c");
		assertEq(c, "eq-in-coalesce", SwiftPrinterExpr.printRootExpr(mkCoalesce(a, mkBin(TBEq, b, cExpr))), "a ?? (b == c)");

		// & shares mul level 14 (ALeft).
		assertEq(c, "bitand-left-of-add", SwiftPrinterExpr.printRootExpr(mkBin(TBAdd, mkBin(TBBitAnd, a, b), cExpr)), "a & b + c");
		assertEq(c, "add-left-of-bitand", SwiftPrinterExpr.printRootExpr(mkBin(TBBitAnd, mkBin(TBAdd, a, b), cExpr)), "(a + b) & c");
		assertEq(c, "mul-right-of-bitand", SwiftPrinterExpr.printRootExpr(mkBin(TBBitAnd, a, mkBin(TBMul, b, cExpr))), "a & (b * c)");

		// | and ^ share add level 13 (ALeft).
		assertEq(c, "mul-right-of-bitor", SwiftPrinterExpr.printRootExpr(mkBin(TBBitOr, a, mkBin(TBMul, b, cExpr))), "a | b * c");
		assertEq(c, "add-right-of-bitor", SwiftPrinterExpr.printRootExpr(mkBin(TBBitOr, a, mkBin(TBAdd, b, cExpr))), "a | (b + c)");
		assertEq(c, "add-right-of-bitxor", SwiftPrinterExpr.printRootExpr(mkBin(TBBitXor, a, mkBin(TBAdd, b, cExpr))), "a ^ (b + c)");

		// << and >> at shift level 15 (ALeft).
		assertEq(c, "shift-in-mul", SwiftPrinterExpr.printRootExpr(mkBin(TBMul, mkBin(TBShl, a, mkInt("2")), b)), "a << 2 * b");
		assertEq(c, "mul-in-shift", SwiftPrinterExpr.printRootExpr(mkBin(TBShl, mkBin(TBMul, a, b), mkInt("2"))), "(a * b) << 2");

		// as / is at casting level 11 (ANone).
		var addAs = mkE(ECast(mkBin(TBAdd, a, b), i32, TCNumeric), i32);
		assertEq(c, "add-inside-as", SwiftPrinterExpr.printRootExpr(addAs), "a + b as Int32");
		var eqAs = mkE(ECast(mkBin(TBEq, a, b), i32, TCSafeCast), i32);
		assertEq(c, "eq-inside-as?", SwiftPrinterExpr.printRootExpr(eqAs), "(a == b) as? Int32");
		var coalesceAs = mkE(ECast(mkCoalesce(a, b), i32, TCForceCast), i32);
		assertEq(c, "coalesce-inside-as!", SwiftPrinterExpr.printRootExpr(coalesceAs), "(a ?? b) as! Int32");
		var isInAnd = mkBin(TBBoolAnd, mkE(EExt(SEIsCheck(a, TTyNamed("Foo", "Foo", []))), boolTy), b);
		assertEq(c, "is-in-and", SwiftPrinterExpr.printRootExpr(isInAnd), "a is Foo && b");

		// Closure callee always parenthesized.
		var lam = mkE(
			ELambda([{name: "x", label: null, ty: i32, isMutable: false, isOptional: false, isInout: false, span: CoreAst.emptySpan()}], i32, TLBExpr(mkIdent("x"))),
			i32
		);
		var callLam = mkE(ECall(TCTClosure(lam), [mkInt("1")]), i32);
		assertEq(c, "closure-callee-parens", SwiftPrinterExpr.printRootExpr(callLam), "({ (x: Int32) -> Int32 in x })(1)");

		// Unary token-merge guard.
		var doubleNeg = mkE(EUnary(TUNeg, mkE(EUnary(TUNeg, a), i32)), i32);
		assertEq(c, "double-neg-parens", SwiftPrinterExpr.printRootExpr(doubleNeg), "-(-a)");
	}

	static function testExprExt(c:SwiftTestCounts):Void {
		var a = mkIdent("a");
		var b = mkIdent("b");
		var i32:TType<SwiftTyExt> = CoreAst.int32Type();
		var voidTy:TType<SwiftTyExt> = CoreAst.voidType();
		var strTy:TType<SwiftTyExt> = CoreAst.stringType();
		var labeled = mkE(
			EExt(SELabeledCall(TCTFreeFunc("compute", null), [{label: "x", value: a}, {label: null, value: b}])),
			i32
		);
		assertEq(c, "SELabeledCall", SwiftPrinterExpr.printRootExpr(labeled), "compute(x: a, b)");
		assertEq(c, "SETry-try", SwiftPrinterExpr.printRootExpr(mkE(EExt(SETryExpr(STKTrying, a)), i32)), "try a");
		assertEq(c, "SETry-opt", SwiftPrinterExpr.printRootExpr(mkE(EExt(SETryExpr(STKOptional, a)), i32)), "try? a");
		assertEq(c, "SETry-force", SwiftPrinterExpr.printRootExpr(mkE(EExt(SETryExpr(STKForce, a)), i32)), "try! a");
		assertEq(c, "SEInOut", SwiftPrinterExpr.printRootExpr(mkE(EExt(SEInOut(a)), i32)), "&a");
		assertEq(c, "SEForceUnwrap", SwiftPrinterExpr.printRootExpr(mkE(EExt(SEForceUnwrap(a)), i32)), "a!");
		assertEq(c, "SEOptionalChain", SwiftPrinterExpr.printRootExpr(mkE(EExt(SEOptionalChain(a, "count")), i32)), "a?.count");
		var closure = mkE(
			EExt(SESwiftClosure([], voidTy, true, [SReturn(null, CoreAst.emptySpan())])),
			voidTy
		);
		assertContains(c, "SESwiftClosure", SwiftPrinterExpr.printRootExpr(closure), "() -> Void in");
		var interp = mkE(
			EExt(SEStringInterp(["value=", "!"], [a])),
			strTy
		);
		assertEq(c, "SEStringInterp", SwiftPrinterExpr.printRootExpr(interp), "\"value=\\(a)!\"");
	}

	static function testStmtExt(c:SwiftTestCounts):Void {
		var w = new SourceWriter("  ");
		var sp = CoreAst.emptySpan();
		var opt = mkIdent("opt");
		var i32:TType<SwiftTyExt> = CoreAst.int32Type();
		SwiftPrinterStmt.printStmt(w, SExt(SSGuardLet([{name: "v", value: opt}], [SReturn(null, sp)])));
		SwiftPrinterStmt.printStmt(w, SExt(SSIfLet([{name: "x", value: opt}], [SExpr(mkIdent("x"), sp)], [SReturn(null, sp)])));
		SwiftPrinterStmt.printStmt(w, SExt(SSDoCatchTyped(
			[SExpr(mkE(EExt(SETryExpr(STKTrying, opt)), i32), sp)],
			[
				SCCEnum("AppErr", "io", ["code"], [SReturn(null, sp)]),
				SCCType("e", TTyNamed("MyErr", "MyErr", []), [SReturn(null, sp)]),
				SCCBind("err", [SExpr(mkIdent("err"), sp)]),
				SCCWildcard([SReturn(null, sp)])
			]
		)));
		SwiftPrinterStmt.printStmt(w, SExt(SSDefer([SExpr(mkIdent("cleanup"), sp)])));
		var out = w.finish();
		assertContains(c, "SSGuardLet", out, "guard let v = opt else {");
		assertContains(c, "SSIfLet", out, "if let x = opt {");
		assertContains(c, "SCCEnum", out, "} catch AppErr.io(let code) {");
		assertContains(c, "SCCType", out, "} catch let e as MyErr {");
		assertContains(c, "SCCBind", out, "} catch let err {");
		assertContains(c, "SCCWildcard", out, "} catch {");
		assertContains(c, "SSDefer", out, "defer {");
	}

	static function testDeclExt(c:SwiftTestCounts):Void {
		var sp = CoreAst.emptySpan();
		var fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			name: "run",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: CoreAst.voidType(),
			body: [SReturn(null, sp)],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: sp
		};
		var indirectEnum:TEnumDecl<SwiftTyExt> = {
			fullName: "Expr",
			name: "Expr",
			visibility: TVPublic,
			typeParams: [],
			variants: [
				{name: "lit", index: 0, fields: [{name: "v", ty: CoreAst.int32Type()}], span: sp},
				{name: "neg", index: 1, fields: [{name: "", ty: TTyNamed("Expr", "Expr", [])}], span: sp}
			],
			isSealed: false,
			isIndirect: false,
			span: sp
		};
		var w = new SourceWriter("  ");
		SwiftPrinterDecl.printDecl(w, DExt(SDAccessControl(SALOpen, DFunc(fn))));
		SwiftPrinterDecl.printDecl(w, DExt(SDIndirectEnum(indirectEnum)));
		SwiftPrinterDecl.printDecl(w, DExt(SDExtensionDecl("Array", ["CustomStringConvertible"], [SWCConforms("Element", TTyNamed("Equatable", "Equatable", []))], [fn])));
		SwiftPrinterDecl.printDecl(w, DExt(SDProtocolConformance("Expr", "Equatable", [fn])));
		SwiftPrinterDecl.printDecl(w, DExt(SDThrowingFunc(fn, false, ["AppErr"])));
		SwiftPrinterDecl.printDecl(w, DExt(SDHostEdgeHelper("fs.read", true, true)));
		var out = w.finish();
		assertContains(c, "SDAccessControl", out, "open func run()");
		assertContains(c, "SDIndirectEnum", out, "public indirect enum Expr: CustomStringConvertible {");
		assertContains(c, "SDExtensionDecl", out, "extension Array: CustomStringConvertible where Element: Equatable {");
		assertContains(c, "SDProtocolConformance", out, "extension Expr: Equatable {");
		assertContains(c, "SDThrowingFunc", out, "throws(AppErr)");
		assertContains(c, "SDHostEdgeHelper-sys", out, "import SystemPackage");
		assertContains(c, "SDHostEdgeHelper-fe", out, "import FoundationEssentials");
	}

	static function testFullFileAndTestSuite(c:SwiftTestCounts):Void {
		var sp = CoreAst.emptySpan();
		var helper:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			name: "makeVal",
			visibility: TVPrivate,
			typeParams: [],
			params: [],
			retType: CoreAst.int32Type(),
			body: [SReturn(mkInt("42"), sp)],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: sp
		};
		var tc:TTestCase<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			suiteName: "MathSuite",
			name: "testAdd",
			returnsResult: true,
			body: [SReturn(null, sp)],
			span: sp
		};
		var file:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "MathSuite",
			outputPath: "Tests/MathSuite.swift",
			isTest: true,
			headerComments: ["Generated by brbr"],
			imports: [{kind: TIKModule, canonicalPath: "Foundation", sortKey: "Foundation", isTestOnly: false}],
			requiredHelpers: [],
			decls: [DTestSuite("MathSuite", [helper], [], [tc], sp)]
		};
		var out = SwiftPrinterDecl.printFile(file);
		assertContains(c, "header", out, "// Generated by brbr");
		assertContains(c, "import", out, "import Foundation");
		assertContains(c, "suite-enum", out, "internal enum MathSuite {");
		assertContains(c, "suite-helper", out, "private static func makeVal() -> Int32 {");
		assertContains(c, "suite-case", out, "static func testAdd() throws {");

		var pointFile:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "Point",
			outputPath: "Sources/Point.swift",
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
						{name: "x", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: sp},
						{name: "y", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: sp}
					],
					methods: [],
					statics: [],
					staticMethods: [],
					span: sp
				})
			]
		};
		var pointOut = SwiftPrinterDecl.printFile(pointFile);
		assertContains(c, "swift-auto-init", pointOut, "public init(x: Int32, y: Int32) {");
		assertContains(c, "swift-auto-init-x", pointOut, "self.x = x");
		assertContains(c, "swift-auto-init-y", pointOut, "self.y = y");

		var nullBoolExpr = CoreAst.mkExpr(EIdent("flag"), TTyNullable(CoreAst.boolType()), sp);
		var sw1 = new SourceWriter();
		SwiftPrinterStmt.printStmt(sw1, SDoWhile([], nullBoolExpr, sp));
		var doWhileOut = sw1.finish();
		assertContains(c, "swift-dowhile-nullable-bool", doWhileOut, "} while flag == true");

		var recvCall = CoreAst.mkExpr(ECall(TCTFreeFunc("getArr", null), []), TTyArray(CoreAst.int32Type(), false), sp);
		var idxCall = CoreAst.mkExpr(ECall(TCTFreeFunc("getIdx", null), []), CoreAst.int32Type(), sp);
		var rhsCall = CoreAst.mkExpr(ECall(TCTFreeFunc("getAmt", null), []), CoreAst.int32Type(), sp);
		var sw2 = new SourceWriter();
		SwiftPrinterStmt.printStmt(sw2, SAssign(CoreAst.mkExpr(EIndex(recvCall, idxCall), CoreAst.int32Type(), sp), TBUShr, rhsCall, sp));
		var ushrOut = sw2.finish();
		var rPos = ushrOut.indexOf("getArr()");
		var iPos = ushrOut.indexOf("getIdx()");
		var aPos = ushrOut.indexOf("getAmt()");
		assertEq(c, "swift-ushr-order", (rPos >= 0 && iPos > rPos && aPos > iPos) ? "ok" : "bad", "ok");

		var hexExpr = CoreAst.mkExpr(ECall(TCTStaticMethod("StringTools", "hex"), [
			CoreAst.mkExpr(ELit(TLInt("15", 32, false)), CoreAst.int32Type(), sp),
			CoreAst.mkExpr(ECall(TCTFreeFunc("getWidth", null), []), CoreAst.int32Type(), sp)
		]), CoreAst.stringType(), sp);
		assertContains(c, "swift-hex-hoist-len", SwiftPrinterExpr.printRootExpr(hexExpr), "let __len = Int(getWidth())");

		var strOnlyBody = [SExpr(CoreAst.mkExpr(ELit(TLString("i")), CoreAst.stringType(), sp), sp)];
		var sw3 = new SourceWriter();
		SwiftPrinterStmt.printStmt(sw3, SForRange(
			"i",
			CoreAst.mkExpr(ELit(TLInt("0", 32, false)), CoreAst.int32Type(), sp),
			CoreAst.mkExpr(ELit(TLInt("3", 32, false)), CoreAst.int32Type(), sp),
			false,
			strOnlyBody,
			sp
		));
		var forUnusedOut = sw3.finish();
		assertContains(c, "swift-for-range-unused-string-lit", forUnusedOut, "for _: Int32 in");

		var protoFile:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "Proto",
			outputPath: "Sources/Proto.swift",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DInterface({
					fullName: "Proto",
					name: "Proto",
					visibility: TVPublic,
					typeParams: [],
					superInterfaces: [],
					fields: [],
					methods: [{
						name: "default",
						visibility: TVPublic,
						typeParams: [],
						params: [],
						retType: CoreAst.voidType(),
						body: [],
						isStatic: false,
						isAsync: false,
						isOverride: false,
						span: sp
					}],
					span: sp
				})
			]
		};
		assertContains(c, "swift-proto-escape", SwiftPrinterDecl.printFile(protoFile), "func `default`()");

		var tArr = TTyArray(TTyScalar(TSInt32), false);
		var tMap = TTyNamed("", "Dictionary", [TTyScalar(TSString), TTyScalar(TSInt32)]);
		var sObj = CoreAst.mkExpr(EIdent("s"), TTyNamed("", "State", []), sp);
		var arrField = CoreAst.mkExpr(EField(sObj, "items"), tArr, sp);
		var mapField = CoreAst.mkExpr(EField(sObj, "entries"), tMap, sp);
		var mutateClosure = CoreAst.mkExpr(
			EExt(SESwiftClosure([], CoreAst.voidType(), false, [
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(arrField, "append"), [CoreAst.mkExpr(ELit(TLInt("1", 32, true)), TTyScalar(TSInt32), sp)]), CoreAst.voidType(), sp), sp),
				SAssign(CoreAst.mkExpr(EIndex(mapField, CoreAst.mkExpr(ELit(TLString("k")), TTyScalar(TSString), sp)), TTyNullable(TTyScalar(TSInt32)), sp), null, CoreAst.mkExpr(ELit(TLInt("2", 32, true)), TTyScalar(TSInt32), sp), sp)
			])),
			CoreAst.voidType(),
			sp
		);
		var exFile:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "ExTest",
			outputPath: "Sources/ExTest.swift",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DFunc({
				name: "runEx",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "s", label: null, ty: TTyNamed("", "State", []), isMutable: true, isOptional: false, isInout: true, span: sp}],
				retType: CoreAst.voidType(),
				body: [
					SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("helperArr", null), [CoreAst.mkExpr(EExt(SEInOut(arrField)), tArr, sp), mutateClosure]), CoreAst.voidType(), sp), sp),
					SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("helperMap", null), [CoreAst.mkExpr(EExt(SEInOut(mapField)), tMap, sp), mutateClosure]), CoreAst.voidType(), sp), sp)
				],
				isStatic: false,
				isAsync: false,
				isOverride: false,
				span: sp
			})]
		};
		var exProg:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			target: brbr.tast.TTarget.TTSwift,
			files: [exFile],
			entryPoint: null,
			testEntries: [],
			externBindings: [],
			packageDeps: [],
			accessGrants: []
		};
		var exOut = brbr.targets.swift.passes.SwiftAstPasses.run(exProg);
		var exPrinted = SwiftPrinterDecl.printFile(exOut.files[0]);
		assertContains(c, "swift-inout-arr-writeback", exPrinted, "removeSubrange");
		assertContains(c, "swift-inout-map-keys", exPrinted, "__ex_keys_");
		assertContains(c, "swift-inout-map-remove", exPrinted, "removeValue(forKey:");

		var i8Ty = CoreAst.int8Type();
		var i32Ty = CoreAst.int32Type();
		var idxZero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, sp);
		var bytesRecv = CoreAst.mkExpr(EIdent("b"), CoreAst.bytesType(), sp);
		var i8ArrRecv = CoreAst.mkExpr(EIdent("a"), TTyArray(i8Ty, false), sp);
		assertEq(c, "swift-bytes-index-bitpattern", SwiftPrinterExpr.printRootExpr(CoreAst.mkExpr(EIndex(bytesRecv, idxZero), i8Ty, sp)), "Int8(bitPattern: b[0])");
		assertEq(c, "swift-i8arr-index-plain", SwiftPrinterExpr.printRootExpr(CoreAst.mkExpr(EIndex(i8ArrRecv, idxZero), i8Ty, sp)), "a[0]");

		var optI32 = TTyNullable(i32Ty);
		var optRecvCall = CoreAst.mkExpr(ECall(TCTFreeFunc("getOptArr", null), []), TTyArray(optI32, false), sp);
		var optTarget = CoreAst.mkExpr(EIndex(optRecvCall, idxZero), optI32, sp);
		var optRhs = CoreAst.mkExpr(EIdent("v"), optI32, sp);
		var wOpt = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wOpt, SAssign(optTarget, TBAdd, optRhs, sp));
		var optOut = wOpt.finish();
		assertContains(c, "swift-nullable-rhs-unwrap", optOut, "(v) ?? 0");
		assertContains(c, "swift-nullable-recv-cache", optOut, "var __recv_");

		var ushrRecvCall = CoreAst.mkExpr(ECall(TCTFreeFunc("getIntArr", null), []), TTyArray(i32Ty, false), sp);
		var ushrTarget = CoreAst.mkExpr(EIndex(ushrRecvCall, idxZero), i32Ty, sp);
		var wUShr = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wUShr, SAssign(ushrTarget, TBUShr, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32Ty, sp), sp));
		assertContains(c, "swift-ushr-recv-var", wUShr.finish(), "var __recv_");

		var colorFile:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "Color",
			outputPath: "Sources/Color.swift",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DEnum({
					fullName: "pkg.Color",
					name: "pkg.Color",
					visibility: TVPublic,
					typeParams: [],
					isSealed: false,
					isIndirect: false,
					variants: [
						{index: 0, name: "Red", fields: [], span: sp},
						{index: 1, name: "Green", fields: [], span: sp}
					],
					span: sp
				})
			]
		};
		var colorOut = SwiftPrinterDecl.printFile(colorFile);
		assertContains(c, "swift-qualified-enum-decl", colorOut, "enum Color");
		assertContains(c, "swift-qualified-enum-compare-cast", colorOut, "other as? Color");
		assertEq(c, "swift-qualified-enum-no-prefix-cast", colorOut.indexOf("other as? pkg.Color") < 0 ? "ok" : "bad", "ok");
		assertContains(c, "swift-enum-compare-type-mismatch", colorOut, "String(reflecting: type(of: self))");

		// Non-pure EField receiver writeback for TBUShr and nullable compound assign
		var boxCall = CoreAst.mkExpr(ECall(TCTFreeFunc("getBox", null), []), TTyNamed("Box", "Box", []), sp);
		var boxArr = CoreAst.mkExpr(EField(boxCall, "arr"), TTyArray(i32Ty, false), sp);
		var wBoxUshr = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wBoxUshr, SAssign(CoreAst.mkExpr(EIndex(boxArr, idxZero), i32Ty, sp), TBUShr, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32Ty, sp), sp));
		assertContains(c, "swift-ushr-efield-writeback", wBoxUshr.finish(), ".arr = __recv_");

		var boxOptArr = CoreAst.mkExpr(EField(boxCall, "optArr"), TTyArray(optI32, false), sp);
		var wBoxOpt = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wBoxOpt, SAssign(CoreAst.mkExpr(EIndex(boxOptArr, idxZero), optI32, sp), TBAdd, optRhs, sp));
		assertContains(c, "swift-nullable-efield-writeback", wBoxOpt.finish(), ".optArr = __recv_");

		// Escape reserved keywords in SForIter, SForRange, and STryCatch bindings (skip "_")
		var wForIterKw = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wForIterKw, SForIter("in", CoreAst.mkExpr(EIdent("xs"), TTyArray(i32Ty, true), sp), [], sp));
		assertContains(c, "swift-for-iter-escape-kw", wForIterKw.finish(), "for `in` in xs");

		var wForRangeKw = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wForRangeKw, SForRange("where", CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, sp), CoreAst.mkExpr(ELit(TLInt("3", 32, true)), i32Ty, sp), false, [], sp));
		assertContains(c, "swift-for-range-escape-kw", wForRangeKw.finish(), "for `where`: Int32 in boringRange(");

		var wTryKw = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wTryKw, STryCatch([], "default", null, [], null, sp));
		assertContains(c, "swift-try-catch-escape-kw", wTryKw.finish(), "} catch let `default` {");

		// SForRange preserves non-Int32/Int64 integer types
		var u32Ty = TTyScalar(TSUInt32);
		var wForU32 = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wForU32, SForRange("i", CoreAst.mkExpr(EIdent("lo"), u32Ty, sp), CoreAst.mkExpr(EIdent("hi"), u32Ty, sp), true, [], sp));
		assertContains(c, "swift-for-range-u32-inclusive", wForU32.finish(), "for i: UInt32 in stride(from: lo, through: hi, by: 1)");

		var wForU32Excl = new brbr.printer.SourceWriter();
		SwiftPrinterStmt.printStmt(wForU32Excl, SForRange("i", CoreAst.mkExpr(EIdent("lo"), u32Ty, sp), CoreAst.mkExpr(EIdent("hi"), u32Ty, sp), false, [], sp));
		assertContains(c, "swift-for-range-u32-exclusive", wForU32Excl.finish(), "for i: UInt32 in stride(from: lo, to: hi, by: 1)");

		// StringTools.hex handles non-Int32 integer widths
		var i64Ty = TTyScalar(TSInt64);
		var hexI64 = CoreAst.mkExpr(ECall(TCTStaticMethod("StringTools", "hex"), [
			CoreAst.mkExpr(EIdent("n64"), i64Ty, sp)
		]), CoreAst.stringType(), sp);
		assertContains(c, "swift-hex-i64", SwiftPrinterExpr.printRootExpr(hexI64), "UInt64(bitPattern: n64)");

		var hexU32 = CoreAst.mkExpr(ECall(TCTStaticMethod("StringTools", "hex"), [
			CoreAst.mkExpr(EIdent("u32"), u32Ty, sp)
		]), CoreAst.stringType(), sp);
		assertContains(c, "swift-hex-u32", SwiftPrinterExpr.printRootExpr(hexU32), "String(u32, radix: 16, uppercase: true)");

		// joinFnParams appends `?` for optional non-nullable parameters
		var optFnTy = TTyFn([
			{name: "a", ty: i32Ty, isOptional: true},
			{name: "b", ty: optI32, isOptional: true}
		], CoreAst.stringType());
		assertEq(c, "swift-fn-param-optional", SwiftPrinterType.printType(optFnTy), "(Int32?, Int32?) -> String");
	}
}

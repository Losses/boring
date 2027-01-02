package brbr.targets.rust.ast;

import bir.IrTypes.FloatRole;
import brbr.host.HostIo;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private class RustTestCounts {
	public var passed:Int;

	public function new() {
		passed = 0;
	}
}

class RustPrinterTests {
	public static function main():Void {
		var count = runAll();
		HostIo.printLine("RustPrinterTests: " + Std.string(count) + " assertions passed.");
	}

	public static function runAll():Int {
		var c = new RustTestCounts();
		testTypes(c);
		testAttrs(c);
		testPrecedence(c);
		testLiterals(c);
		testExprExt(c);
		testStmtAndExt(c);
		testDeclAndExt(c);
		testModuleAndTestSuite(c);
		return c.passed;
	}

	static function eq(c:RustTestCounts, actual:String, expected:String, label:String):Void {
		if (actual != expected) {
			throw "FAIL [" + label + "]\n  expected: " + expected + "\n  actual:   " + actual;
		}
		c.passed = c.passed + 1;
	}

	static function has(c:RustTestCounts, haystack:String, needle:String, label:String):Void {
		if (haystack.indexOf(needle) < 0) {
			throw "FAIL [" + label + "]\n  missing: " + needle + "\n  in:\n" + haystack;
		}
		c.passed = c.passed + 1;
	}

	static function e(kind:TExprKind<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return CoreAst.mkExpr(kind, CoreAst.int32Type(), CoreAst.emptySpan());
	}

	static function id(name:String):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return e(EIdent(name));
	}

	static function intLit(v:String, bits:Int = 32, signed:Bool = true):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return e(ELit(TLInt(v, bits, signed)));
	}

	static function testTypes(c:RustTestCounts):Void {
		eq(c, RustPrinterType.printType(CoreAst.voidType()), "()", "void");
		eq(c, RustPrinterType.printType(CoreAst.unitType()), "()", "unit");
		eq(c, RustPrinterType.printType(CoreAst.boolType()), "bool", "bool");
		eq(c, RustPrinterType.printType(CoreAst.int8Type()), "i8", "i8");
		eq(c, RustPrinterType.printType(CoreAst.int16Type()), "i16", "i16");
		eq(c, RustPrinterType.printType(CoreAst.int32Type()), "i32", "i32");
		eq(c, RustPrinterType.printType(CoreAst.int64Type()), "i64", "i64");
		eq(c, RustPrinterType.printType(CoreAst.uint8Type()), "u8", "u8");
		eq(c, RustPrinterType.printType(CoreAst.uint16Type()), "u16", "u16");
		eq(c, RustPrinterType.printType(CoreAst.uint32Type()), "u32", "u32");
		eq(c, RustPrinterType.printType(CoreAst.uint64Type()), "u64", "u64");
		eq(c, RustPrinterType.printType(CoreAst.floatType(32, FloatRole.FRValue)), "f32", "f32");
		eq(c, RustPrinterType.printType(CoreAst.floatType(64, FloatRole.FRValue)), "f64", "f64");
		eq(c, RustPrinterType.printType(CoreAst.stringType()), "String", "string");
		eq(c, RustPrinterType.printType(CoreAst.charType()), "char", "char");
		eq(c, RustPrinterType.printType(CoreAst.bytesType()), "Vec<u8>", "bytes");
		eq(c, RustPrinterType.printType(CoreAst.neverType()), "!", "never");
		eq(c, RustPrinterType.printType(CoreAst.nullableType(CoreAst.int32Type())), "Option<i32>", "nullable");
		eq(c, RustPrinterType.printType(CoreAst.arrayType(CoreAst.int32Type(), false)), "Vec<i32>", "vec");
		eq(c, RustPrinterType.printType(CoreAst.arrayType(CoreAst.int32Type(), true)), "std::sync::Arc<[i32]>", "readonly vec");
		eq(c, RustPrinterType.printType(CoreAst.resultType(CoreAst.stringType(), CoreAst.int32Type())), "Result<String, i32>", "result");
		eq(c, RustPrinterType.printType(TTyTuple([])), "()", "empty tuple");
		eq(c, RustPrinterType.printType(TTyTuple([CoreAst.int32Type()])), "(i32,)", "single tuple");
		eq(c, RustPrinterType.printType(TTyTuple([CoreAst.int32Type(), CoreAst.boolType()])), "(i32, bool)", "pair tuple");
		eq(c, 
			RustPrinterType.printType(TTyFn([{name: "x", ty: CoreAst.int32Type(), isOptional: false}], CoreAst.boolType())),
			"fn(i32) -> bool",
			"fn type"
		);
		eq(c, RustPrinterType.printType(TTyExt(RTRef(false, null, CoreAst.stringType()))), "&str", "ref");
		eq(c, RustPrinterType.printType(TTyExt(RTRef(true, "a", CoreAst.int32Type()))), "&'a mut i32", "ref mut lifetime");
		eq(c, RustPrinterType.printType(TTyExt(RTBox(CoreAst.int64Type()))), "std::boxed::Box<i64>", "box");
		eq(c, RustPrinterType.printType(TTyExt(RTRcRefCell(CoreAst.boolType()))), "std::rc::Rc<std::cell::RefCell<bool>>", "rc refcell");
		eq(c, RustPrinterType.printType(TTyExt(RTArcMutex(CoreAst.int32Type()))), "std::sync::Arc<std::sync::Mutex<i32>>", "arc mutex");
		eq(c, RustPrinterType.printType(TTyExt(RTSlice(false, CoreAst.uint8Type()))), "&[u8]", "slice");
		eq(c, RustPrinterType.printType(TTyExt(RTSlice(true, CoreAst.uint8Type()))), "&mut [u8]", "slice mut");
		eq(c, 
			RustPrinterType.printType(TTyExt(RTNamedWithLifetime("Cow", "'static", [CoreAst.stringType()]))),
			"Cow<'static, String>",
			"named with lifetime"
		);
		eq(c, 
			RustPrinterType.printTypeParams([{name: "T", bounds: [TTyNamed("Clone", "Clone", []), TTyNamed("Debug", "Debug", [])]}]),
			"<T: Clone + Debug>",
			"type params"
		);
	}

	static function testAttrs(c:RustTestCounts):Void {
		eq(c, RustPrinterType.printAttr(RAAllow(["dead_code", "unused"])), "#[allow(dead_code, unused)]", "allow attr");
		eq(c, RustPrinterType.printAttr(RADerive(["Clone", "Debug"])), "#[derive(Clone, Debug)]", "derive attr");
		eq(c, RustPrinterType.printAttr(RACfg("test")), "#[cfg(test)]", "cfg attr");
		eq(c, RustPrinterType.printAttr(RARawPath(["inline"], ["always"])), "#[inline(always)]", "raw path attr args");
		eq(c, RustPrinterType.printAttr(RARawPath(["test"], [])), "#[test]", "raw path attr bare");
	}

	static function testPrecedence(c:RustTestCounts):Void {
		var castExpr = e(ECast(id("x"), CoreAst.int64Type(), TCNumeric));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EUnary(TUNeg, castExpr))), "-(x as i64)", "neg over as");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(ECast(e(EUnary(TUNeg, id("x"))), CoreAst.int64Type(), TCNumeric))), "-x as i64", "as over neg");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EUnary(TUNeg, e(EUnary(TUNeg, id("x")))))), "-(-x)", "neg neg merge");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EUnary(TUPlus, e(EUnary(TUPlus, id("x")))))), "+(+x)", "plus plus merge");

		var fid = function(name:String) return CoreAst.mkExpr(EIdent(name), CoreAst.floatType(64, FloatRole.FRValue), CoreAst.emptySpan());
		var fe = function(kind) return CoreAst.mkExpr(kind, CoreAst.floatType(64, FloatRole.FRValue), CoreAst.emptySpan());
		var faddAB = fe(EBinary(TBAdd, fid("a"), fid("b")));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), fe(EBinary(TBMul, faddAB, fid("c")))), "(a + b) * c", "mul over add");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), fe(EBinary(TBAdd, fe(EBinary(TBMul, fid("a"), fid("b"))), fid("c")))), "a * b + c", "add over mul");
		var addAB = e(EBinary(TBAdd, id("a"), id("b")));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBMul, addAB, id("c")))), "i32::wrapping_mul(i32::wrapping_add(a, b), c)", "wrapping mul over add");

		var cmpAB = e(EBinary(TBLt, id("a"), id("b")));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBLt, cmpAB, id("c")))), "(a < b) < c", "chained cmp");

		var bitOrAB = e(EBinary(TBBitOr, id("a"), id("b")));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBBitAnd, bitOrAB, id("c")))), "(a | b) & c", "bitand over bitor");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBShl, bitOrAB, id("c")))), "(a | b) << c", "shl over bitor");

		var logOrAB = e(EBinary(TBBoolOr, id("a"), id("b")));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBBoolAnd, logOrAB, id("c")))), "(a || b) && c", "and over or");

		var structLit = e(EExt(REStructLit("Foo", [{name: "a", value: intLit("1")}], null)));
		eq(c, RustPrinterExpr.printCondExpr(RustPrintContext.create(), structLit), "(Foo { a: 1 })", "struct lit in PSCond");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), structLit), "Foo { a: 1 }", "struct lit in PSRoot");
		var recLit = e(ERecordLit("Bar", [{name: "x", value: intLit("2")}]));
		eq(c, RustPrinterExpr.printCondExpr(RustPrintContext.create(), recLit), "(Bar { x: 2 })", "record lit in PSCond");

		var lam = e(ELambda(
			[{name: "x", label: null, ty: CoreAst.int32Type(), isMutable: false, isOptional: false, isInout: false, span: CoreAst.emptySpan()}],
			CoreAst.int32Type(),
			TLBExpr(e(EBinary(TBAdd, id("x"), intLit("1"))))
		));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(ECall(TCTClosure(lam), [intLit("2")]))), "(|x: i32| i32::wrapping_add(x, 1))(2)", "closure callee parens");

		var moveLam = e(EExt(REMoveClosure([], null, [SExt(RSExprTail(intLit("9")))])));
		has(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(ECall(TCTClosure(moveLam), []))), "(move || {", "move closure callee parens");

		// Rust generic ambiguity: cast LHS in comparisons must be parenthesized.
		var lenCast = e(ECast(e(ECall(TCTMethod(id("segments"), "len"), [])), CoreAst.int32Type(), TCNumeric));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBLt, lenCast, intLit("2")))), "(segments.len() as i32) < 2", "cast lhs lt parens");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBLtEq, castExpr, intLit("2")))), "(x as i64) <= 2", "cast lhs lte parens");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBGt, castExpr, intLit("0")))), "(x as i64) > 0", "cast lhs gt parens");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EBinary(TBGtEq, castExpr, intLit("0")))), "(x as i64) >= 0", "cast lhs gte parens");
	}

	static function testLiterals(c:RustTestCounts):Void {
		eq(c, RustPrinterExpr.printLit(TLInt("42", 32, true)), "42", "i32 lit");
		eq(c, RustPrinterExpr.printLit(TLInt("42", 64, true)), "42i64", "i64 lit");
		eq(c, RustPrinterExpr.printLit(TLInt("255", 8, false)), "255u8", "u8 lit");
		eq(c, RustPrinterExpr.printLit(TLFloat("3", 32)), "3.0f32", "f32 int text");
		eq(c, RustPrinterExpr.printLit(TLFloat("3.14", 64)), "3.14f64", "f64 dec");
		eq(c, RustPrinterExpr.printLit(TLFloat("NaN", 32)), "f32::NAN", "f32 nan");
		eq(c, RustPrinterExpr.printLit(TLFloat("Infinity", 64)), "f64::INFINITY", "f64 inf");
		eq(c, RustPrinterExpr.printLit(TLFloat("-Infinity", 64)), "f64::NEG_INFINITY", "f64 neg inf");
		eq(c, RustPrinterExpr.printLit(TLBool(true)), "true", "bool true");
		eq(c, RustPrinterExpr.printLit(TLString("a\"b\nc")), "\"a\\\"b\\nc\"", "string escape");
		var grin = String.fromCharCode(0xD83D) + String.fromCharCode(0xDE00);
		eq(c, RustPrinterExpr.escapeRustString(grin), "\"\\u{1f600}\"", "utf16 surrogate pair escape");
		eq(c, RustPrinterExpr.printLit(TLChar(39)), "'\\''", "char quote");
		eq(c, RustPrinterExpr.printLit(TLNull), "None", "null lit");
	}

	static function testExprExt(c:RustTestCounts):Void {
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(RERef(false, id("x"))))), "&x", "re ref");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(RERef(true, id("x"))))), "&mut x", "re ref mut");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REDeref(id("p"))))), "*p", "re deref");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REClone(id("s"))))), "s.clone()", "re clone");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(RETryOp(id("res"))))), "res?", "re try op");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(RERcRefCellNew(intLit("0"))))), "std::rc::Rc::new(std::cell::RefCell::new(0))", "re rc refcell new");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REBorrowCall(id("cell"), false)))), "cell.borrow()", "re borrow");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REBorrowCall(id("cell"), true)))), "cell.borrow_mut()", "re borrow mut");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REVecMacro([intLit("1"), intLit("2")])))), "vec![1, 2]", "re vec macro");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(RESliceLit([id("Self::A"), id("Self::B")])))), "&[Self::A, Self::B]", "re slice lit");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REVecWithCapacity(intLit("16"))))), "Vec::with_capacity(16)", "re vec cap");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REFormatMacro("hi {}", [id("n")])))), "format!(\"hi {}\", n)", "re format macro");
		var nestedFmt = e(EExt(REFormatMacro("{}{}", [
			e(EExt(REFormatMacro("{}{}", [id("a"), id("b")]))),
			e(EExt(REFormatMacro("{}{}", [id("c"), id("d")])))
		])));
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), nestedFmt), "format!(\"{}{}{}{}\", a, b, c, d)", "flattened nested format macro");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EField(id("x"), "type"))), "x.r#type", "keyword field access escaped");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(ERecordLit("Anon", [{name: "type", value: intLit("1")}]))), "Anon { r#type: 1 }", "keyword record lit field escaped");
		eq(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REStructLit("Anon", [{name: "type", value: intLit("1")}, {name: "match", value: intLit("2")}], null)))), "Anon { r#type: 1, r#match: 2 }", "keyword struct lit fields escaped");
		eq(c, RustPrinterExpr.printPattern(RustPrintContext.create(), PRecord([{name: "type", pattern: PBind("k", false)}])), "{ r#type: k }", "keyword record pattern field escaped");
		eq(c, 
			RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REMatchArm(id("v"), [
				{pat: PEnum("Option", "Some", [PBind("x", false)]), guard: null, value: id("x")},
				{pat: PWildcard, guard: null, value: intLit("0")}
			])))),
			"match v { Option::Some(x) => x, _ => 0 }",
			"re match arm"
		);
		eq(c, 
			RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REIfExpr(id("c"), intLit("1"), intLit("2"))))),
			"if c { 1 } else { 2 }",
			"re if expr"
		);
		eq(c, 
			RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REStructLit("Pt", [{name: "x", value: intLit("1")}], id("base"))))),
			"Pt { x: 1, ..base }",
			"re struct lit spread"
		);
		eq(c, 
			RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REPathCall(["std", "mem", "take"], [id("x")])))),
			"std::mem::take(x)",
			"re path call"
		);
		has(c, RustPrinterExpr.printRootExpr(RustPrintContext.create(), e(EExt(REUnsafe([SExpr(id("x"), CoreAst.emptySpan())])))), "unsafe {", "re unsafe");
	}

	static function testStmtAndExt(c:RustTestCounts):Void {
		var w = new SourceWriter("    ");
		RustPrinterStmt.printStmt(RustPrintContext.create(), w, SLocal("x", CoreAst.int32Type(), TMVar, intLit("1"), CoreAst.emptySpan()));
		RustPrinterStmt.printStmt(RustPrintContext.create(), w, SExt(RSLetElse(PEnum("Option", "Some", [PBind("v", false)]), id("opt"), [SReturn(null, CoreAst.emptySpan())])));
		RustPrinterStmt.printStmt(RustPrintContext.create(), w, SExt(RSMatchArmBlock(PWildcard, null, [SBreak(CoreAst.emptySpan())])));
		RustPrinterStmt.printStmt(RustPrintContext.create(), w, SExt(RSMutAssign(id("x"), intLit("2"))));
		RustPrinterStmt.printStmt(RustPrintContext.create(), w, SExt(RSLoop([SContinue(CoreAst.emptySpan())])));
		RustPrinterStmt.printStmt(RustPrintContext.create(), w, SExt(RSExprTail(id("x"))));
		RustPrinterStmt.printStmt(RustPrintContext.create(), w, STryCatch([SExpr(id("f"), CoreAst.emptySpan())], "err", CoreAst.stringType(), [SReturn(null, CoreAst.emptySpan())], null, CoreAst.emptySpan()));
		var out = w.finish();
		has(c, out, "let mut x: i32 = 1;", "local mut");
		has(c, out, "let Option::Some(v) = opt else {", "let else");
		has(c, out, "_ => {", "match arm block");
		has(c, out, "x = 2;", "mut assign");
		has(c, out, "loop {", "loop");
		has(c, out, "match (|| -> Result<_, String> {", "try catch");
		has(c, out, "Err(err) => {", "try catch err");

		// TBUShr binary expressions keep 64-bit widths intact
		var u64Expr = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(TBUShr, CoreAst.mkExpr(EIdent("a"), CoreAst.uint64Type(), CoreAst.emptySpan()), intLit("4")), CoreAst.uint64Type(), CoreAst.emptySpan()));
		var i64Expr = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(TBUShr, CoreAst.mkExpr(EIdent("a"), CoreAst.int64Type(), CoreAst.emptySpan()), intLit("4")), CoreAst.int64Type(), CoreAst.emptySpan()));
		var u32Expr = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(TBUShr, CoreAst.mkExpr(EIdent("a"), CoreAst.uint32Type(), CoreAst.emptySpan()), intLit("4")), CoreAst.uint32Type(), CoreAst.emptySpan()));
		var i32Expr = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(TBUShr, CoreAst.mkExpr(EIdent("a"), CoreAst.int32Type(), CoreAst.emptySpan()), intLit("4")), CoreAst.int32Type(), CoreAst.emptySpan()));
		eq(c, u64Expr, "(((a) as u64) >> ((4) & 63))", "tbushr u64");
		eq(c, i64Expr, "((((a) as u64) >> ((4) & 63)) as i64)", "tbushr i64");
		eq(c, u32Expr, "((a) >> ((4) & 31))", "tbushr u32");
		eq(c, i32Expr, "((((a) as u32) >> ((4) & 31)) as i32)", "tbushr i32");

		// printBinOp rejects TBUShr so signed >> is never emitted
		var threwOnUShr = false;
		try {
			RustPrinterExpr.printBinOp(TBUShr);
		} catch (_:String) {
			threwOnUShr = true;
		}
		eq(c, threwOnUShr ? "threw" : "returned", "threw", "printBinOp rejects TBUShr");

		// SAssign with TBUShr emits logical shift and hoists index for single evaluation
		var wu = new SourceWriter("    ");
		var u64Target = CoreAst.mkExpr(EIdent("v"), CoreAst.uint64Type(), CoreAst.emptySpan());
		var i64Target = CoreAst.mkExpr(EIdent("s"), CoreAst.int64Type(), CoreAst.emptySpan());
		var arrTy = CoreAst.arrayType(CoreAst.int32Type(), false);
		var idxTarget = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("arr"), arrTy, CoreAst.emptySpan()), CoreAst.mkExpr(ECall(TCTFreeFunc("next_idx", null), []), CoreAst.int32Type(), CoreAst.emptySpan())), CoreAst.int32Type(), CoreAst.emptySpan());
		RustPrinterStmt.printStmt(RustPrintContext.create(), wu, SAssign(u64Target, TBUShr, intLit("1"), CoreAst.emptySpan()));
		RustPrinterStmt.printStmt(RustPrintContext.create(), wu, SAssign(i64Target, TBUShr, intLit("2"), CoreAst.emptySpan()));
		RustPrinterStmt.printStmt(RustPrintContext.create(), wu, SAssign(idxTarget, TBUShr, intLit("3"), CoreAst.emptySpan()));
		var uOut = wu.finish();
		has(c, uOut, "v = (((v) as u64) >> ((1) & 63));", "sassign tbushr u64");
		has(c, uOut, "s = ((((s) as u64) >> ((2) & 63)) as i64);", "sassign tbushr i64");
		has(c, uOut, "let __assign_idx = next_idx();", "sassign tbushr index hoisted");
		has(c, uOut, "*__lhs_slot = ((((*__lhs_slot) as u32) >> ((__rhs) & 31)) as i32);", "sassign tbushr index logical shift");

		// stmtMutatesIdent covers RSThrowPanic, RSTryCatchPanic, RSTryCatchMultiPanic, RSRecFn with shadowing
		var mutX = SAssign(id("x"), null, intLit("1"), CoreAst.emptySpan());
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSThrowPanic(CoreAst.mkExpr(EExt(REBlockUnit([mutX])), CoreAst.unitType(), CoreAst.emptySpan()))), "x") ? "t" : "f", "t", "mutates in RSThrowPanic");
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSTryCatchPanic([mutX], "e", null, [])), "x") ? "t" : "f", "t", "mutates in RSTryCatchPanic try");
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSTryCatchPanic([], "e", null, [mutX])), "x") ? "t" : "f", "t", "mutates in RSTryCatchPanic catch");
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSTryCatchPanic([], "x", null, [mutX])), "x") ? "t" : "f", "f", "shadowed in RSTryCatchPanic catch");
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSTryCatchMultiPanic([], [{errName: "e", catchType: null, body: [mutX]}])), "x") ? "t" : "f", "t", "mutates in RSTryCatchMultiPanic catch");
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSTryCatchMultiPanic([], [{errName: "x", catchType: null, body: [mutX]}])), "x") ? "t" : "f", "f", "shadowed in RSTryCatchMultiPanic catch");
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSRecFn("helper", [], null, [mutX])), "x") ? "t" : "f", "t", "mutates in RSRecFn body");
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSRecFn("x", [], null, [mutX])), "x") ? "t" : "f", "f", "shadowed by RSRecFn name");
		eq(c, RustPrinterStmt.stmtMutatesIdent(SExt(RSRecFn("helper", [{name: "x", label: null, ty: CoreAst.int32Type(), isMutable: true, isOptional: false, isInout: false, span: null, defaultExpr: null}], null, [mutX])), "x") ? "t" : "f", "f", "shadowed by RSRecFn param");

		// REStructEnumMatch preserves user First/Second variants verbatim without regex rewriting
		var userEnumMatch = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REStructEnumMatch(id("e"), [
			{enumName: "Pair", variantName: "Second", fields: [{name: "value", bind: "v"}], isWildcard: false, value: CoreAst.mkExpr(EExt(REBlockUnit([
				SLocal("z", CoreAst.int32Type(), TMLet, CoreAst.mkExpr(EExt(REStructEnumMatch(id("other"), [
					{enumName: "Pair", variantName: "First", fields: [{name: "value", bind: "__p"}], isWildcard: false, value: id("__p")},
					{enumName: "", variantName: "", fields: [], isWildcard: true, value: CoreAst.mkExpr(ECall(TCTFreeFunc("unreachable!", null), []), CoreAst.int32Type(), CoreAst.emptySpan())}
				])), CoreAst.int32Type(), CoreAst.emptySpan()), CoreAst.emptySpan()),
				SReturn(id("z"), CoreAst.emptySpan())
			])), CoreAst.int32Type(), CoreAst.emptySpan())}
		])), CoreAst.int32Type(), CoreAst.emptySpan()));
		has(c, userEnumMatch, "Pair::Second { value: v, .. } =>", "enum match keeps Second arm");
		has(c, userEnumMatch, "Pair::First { value: __p, .. } =>", "enum match preserves inner First match");
		eq(c, userEnumMatch.indexOf("Pair::First { value: payload") >= 0 ? "rewritten" : "intact", "intact", "enum match has no payload rewrite");
	}

	static function testDeclAndExt(c:RustTestCounts):Void {
		var w = new SourceWriter("    ");
		var emptyFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "f",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: CoreAst.unitType(),
			body: [],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: CoreAst.emptySpan()
		};
		RustPrinterDecl.printDecl(RustPrintContext.create(), w, DExt(RDAttr(RADerive(["Debug"]), DEnum({
			fullName: "E",
			name: "E",
			visibility: TVPublic,
			typeParams: [],
			variants: [{name: "A", index: 0, fields: [], span: CoreAst.emptySpan()}],
			isSealed: true,
			isIndirect: false,
			span: CoreAst.emptySpan()
		}))));
		RustPrinterDecl.printDecl(RustPrintContext.create(), w, DExt(RDImplBlock("Foo", [], [emptyFn], [])));
		RustPrinterDecl.printDecl(RustPrintContext.create(), w, DExt(RDTraitImpl("Clone", "Foo", [], [emptyFn])));
		RustPrinterDecl.printDecl(RustPrintContext.create(), w, DExt(RDConstDecl("MAX", CoreAst.uint32Type(), intLit("10", 32, false), TVPublic)));
		RustPrinterDecl.printDecl(RustPrintContext.create(), w, DExt(RDStaticLazyLock("G1", CoreAst.int32Type(), intLit("1"), RSMImmutableLazy, null)));
		RustPrinterDecl.printDecl(RustPrintContext.create(), w, DExt(RDStaticLazyLock("G2", CoreAst.int32Type(), intLit("2"), RSMThreadAffine, null)));
		RustPrinterDecl.printDecl(RustPrintContext.create(), w, DExt(RDStaticLazyLock("G3", CoreAst.int32Type(), intLit("3"), RSMThreadSafeShared, 4)));
		RustPrinterDecl.printDecl(RustPrintContext.create(), w, DExt(RDModDecl("helpers", true)));
		var out = w.finish();
		has(c, out, "#[derive(Debug)]", "attr decl");
		has(c, out, "pub enum E {", "enum decl");
		has(c, out, "impl Foo {", "impl block");
		has(c, out, "impl Clone for Foo {", "trait impl");
		has(c, out, "pub const MAX: u32 = 10u32;", "const decl");
		has(c, out, "static G1: std::sync::LazyLock<i32>", "lazy lock immutable");
		has(c, out, "thread_local! {", "lazy lock thread local");
		has(c, out, "pub static G3: std::sync::LazyLock<std::sync::Mutex<i32>>", "lazy lock shared");
		has(c, out, "pub mod helpers;", "mod decl");
	}

	static function testModuleAndTestSuite(c:RustTestCounts):Void {
		var mod:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			moduleName: "sample",
			outputPath: "src/sample.rs",
			isTest: true,
			headerComments: ["Generated module"],
			imports: [
				{kind: TIKNamed([{name: "fmt", alias: null}]), canonicalPath: "std", sortKey: "std", isTestOnly: false}
			],
			requiredHelpers: [],
			decls: [
				DTypeAlias("MyId", TVPublic, [], CoreAst.uint64Type(), CoreAst.emptySpan()),
				DTestSuite("SampleSuite", [], [], [
					{suiteName: "SampleSuite", name: "it_works", returnsResult: false, body: [SExpr(id("ok"), CoreAst.emptySpan())], span: CoreAst.emptySpan()},
					{suiteName: "SampleSuite", name: "it_result", returnsResult: true, body: [SExpr(id("res"), CoreAst.emptySpan())], span: CoreAst.emptySpan()}
				], CoreAst.emptySpan())
			]
		};
		var out = RustPrinterDecl.printFile(RustPrintContext.create(), mod);
		has(c, out, "// Generated module", "header comment");
		has(c, out, "use std::fmt;", "sorted import");
		has(c, out, "pub type MyId = u64;", "type alias");
		has(c, out, "#[cfg(test)]", "cfg test");
		has(c, out, "mod tests {", "mod tests");
		has(c, out, "#[test]", "test attr");
		has(c, out, "fn it_works()", "test case plain");
		has(c, out, "fn it_result()", "test case result");
		has(c, out, "Err(e) => panic!(\"{:?}\", e),", "test case result match");

		// Regression: callee identifier containing regex metacharacters (parentheses) must not throw EReg exception.
		var trickyCallee = CoreAst.mkExpr(EIdent("(*cb)"), TTyExt(RTRcRefCell(TTyFn([{name: null, ty: CoreAst.int32Type(), isOptional: false}], CoreAst.int32Type()))), CoreAst.emptySpan());
		var trickyCall = CoreAst.mkExpr(ECall(TCTClosure(trickyCallee), [CoreAst.mkExpr(EIdent("(*cb)"), CoreAst.int32Type(), CoreAst.emptySpan())]), CoreAst.int32Type(), CoreAst.emptySpan());
		var trickyOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), trickyCall);
		has(c, trickyOut, "__arg_hoist_0", "special-char callee hoists self-referential arg without EReg error");

		// Regression: (a + b) | 0 only rewrites to wrapping_add when both operands are integer types.
		var i32Ty = CoreAst.int32Type();
		var f64Ty = CoreAst.floatType(64, bir.FloatRole.FRValue);
		var zeroInt = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, CoreAst.emptySpan());
		var intWrap = CoreAst.mkExpr(EBinary(TBBitOr, CoreAst.mkExpr(EBinary(TBAdd, CoreAst.mkExpr(EIdent("a"), i32Ty, CoreAst.emptySpan()), CoreAst.mkExpr(EIdent("b"), i32Ty, CoreAst.emptySpan())), i32Ty, CoreAst.emptySpan()), zeroInt), i32Ty, CoreAst.emptySpan());
		var intWrapOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), intWrap);
		has(c, intWrapOut, "wrapping_add", "int (a + b) | 0 emits wrapping_add");
		var fltWrap = CoreAst.mkExpr(EBinary(TBBitOr, CoreAst.mkExpr(EBinary(TBAdd, CoreAst.mkExpr(EIdent("a"), f64Ty, CoreAst.emptySpan()), CoreAst.mkExpr(EIdent("b"), f64Ty, CoreAst.emptySpan())), f64Ty, CoreAst.emptySpan()), zeroInt), i32Ty, CoreAst.emptySpan());
		var fltWrapOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), fltWrap);
		if (fltWrapOut.indexOf("wrapping_add") >= 0) throw "expected float (a + b) | 0 not to emit wrapping_add, got: " + fltWrapOut;

		// Regression: Option<Vec<T>> unwrap match inside .len() and indexing borrows &_g1 without cloning.
		var vecTy = TTyArray(i32Ty, false);
		var optVecTy = TTyNullable(vecTy);
		var g1Ref = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("_g1"), optVecTy, CoreAst.emptySpan()))), optVecTy, CoreAst.emptySpan());
		var unwrapMatchLen = CoreAst.mkExpr(EExt(REMatchArm(g1Ref, [
			{pat: PEnum("Option", "Some", [PBind("v", false)]), guard: null, value: CoreAst.mkExpr(EIdent("v"), vecTy, CoreAst.emptySpan())},
			{pat: PEnum("Option", "None", []), guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), vecTy, CoreAst.emptySpan())}
		])), vecTy, CoreAst.emptySpan());
		var lenCall = CoreAst.mkExpr(ECall(TCTMethod(unwrapMatchLen, "len"), []), i32Ty, CoreAst.emptySpan());
		var lenOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), lenCall);
		has(c, lenOut, "match &_g1", "Option unwrap match in .len() borrows &_g1");
		var idxExpr = CoreAst.mkExpr(EIndex(unwrapMatchLen, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, CoreAst.emptySpan())), i32Ty, CoreAst.emptySpan());
		var idxOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), idxExpr);
		has(c, idxOut, "match &_g1", "Option unwrap match in EIndex borrows &_g1");

		// REFormatMacro tight capacity estimate unwraps .to_string() on literal separators and uses scalar sizes.
		var strTy = TTyScalar(TSString);
		var colonLit = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString(":")), strTy, CoreAst.emptySpan()), "to_string"), []), strTy, CoreAst.emptySpan());
		var i32A = CoreAst.mkExpr(EIdent("a"), i32Ty, CoreAst.emptySpan());
		var i32B = CoreAst.mkExpr(EIdent("b"), i32Ty, CoreAst.emptySpan());
		var i32C = CoreAst.mkExpr(EIdent("c"), i32Ty, CoreAst.emptySpan());
		var i32D = CoreAst.mkExpr(EIdent("d"), i32Ty, CoreAst.emptySpan());
		var fmtExpr = CoreAst.mkExpr(EExt(REFormatMacro("{}{}{}{}{}{}{}", [i32A, colonLit, i32B, colonLit, i32C, colonLit, i32D])), strTy, CoreAst.emptySpan());
		var fmtOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), fmtExpr);
		has(c, fmtOut, "String::with_capacity(27)", "REFormatMacro uses tight scalar + separator capacity estimate");

		// Option unwrap match in EIndex must NOT borrow &_g1 when in lvalue context (prevents E0596).
		var lvCtx = RustPrintContext.create();
		lvCtx.inLValue = true;
		var lvIdxOut = RustPrinterExpr.printRootExpr(lvCtx, idxExpr);
		has(c, lvIdxOut, "match _g1.clone()", "Option unwrap match in lvalue EIndex does not borrow &_g1");

		// Regression: (a + b) | 0 must NOT silently narrow i64/u64/i8 operands to i32.
		var i64Ty = CoreAst.int64Type();
		var u64Ty = CoreAst.uint64Type();
		var i8Ty = TTyScalar(TSInt8);
		var i64Wrap = CoreAst.mkExpr(EBinary(TBBitOr, CoreAst.mkExpr(EBinary(TBAdd, CoreAst.mkExpr(EIdent("a"), i64Ty, CoreAst.emptySpan()), CoreAst.mkExpr(EIdent("b"), i64Ty, CoreAst.emptySpan())), i64Ty, CoreAst.emptySpan()), zeroInt), i64Ty, CoreAst.emptySpan());
		var i64WrapOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), i64Wrap);
		if (i64WrapOut.indexOf("as i32") >= 0 || i64WrapOut.indexOf("i32::") >= 0) throw "expected i64 (a + b) | 0 not to narrow to i32, got: " + i64WrapOut;
		c.passed++;
		var u64Wrap = CoreAst.mkExpr(EBinary(TBBitOr, CoreAst.mkExpr(EBinary(TBAdd, CoreAst.mkExpr(EIdent("a"), u64Ty, CoreAst.emptySpan()), CoreAst.mkExpr(EIdent("b"), u64Ty, CoreAst.emptySpan())), u64Ty, CoreAst.emptySpan()), zeroInt), u64Ty, CoreAst.emptySpan());
		var u64WrapOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), u64Wrap);
		if (u64WrapOut.indexOf("as i32") >= 0 || u64WrapOut.indexOf("i32::") >= 0) throw "expected u64 (a + b) | 0 not to narrow to i32, got: " + u64WrapOut;
		c.passed++;
		var i8Wrap = CoreAst.mkExpr(EBinary(TBBitOr, CoreAst.mkExpr(EBinary(TBAdd, CoreAst.mkExpr(EIdent("a"), i8Ty, CoreAst.emptySpan()), CoreAst.mkExpr(EIdent("b"), i8Ty, CoreAst.emptySpan())), i8Ty, CoreAst.emptySpan()), zeroInt), i8Ty, CoreAst.emptySpan());
		var i8WrapOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), i8Wrap);
		if (i8WrapOut.indexOf("as i32") >= 0 || i8WrapOut.indexOf("i32::") >= 0) throw "expected i8 (a + b) | 0 not to narrow to i32, got: " + i8WrapOut;
		c.passed++;

		// Regression: EIndex Option-unwrap match must NOT borrow &_g1 when index references _g1.
		var conflictIdx = CoreAst.mkExpr(ECall(TCTFreeFunc("helper", null), [CoreAst.mkExpr(EIdent("_g1"), optVecTy, CoreAst.emptySpan())]), i32Ty, CoreAst.emptySpan());
		var conflictIdxExpr = CoreAst.mkExpr(EIndex(unwrapMatchLen, conflictIdx), i32Ty, CoreAst.emptySpan());
		var conflictIdxOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), conflictIdxExpr);
		if (conflictIdxOut.indexOf("match &_g1") >= 0) throw "expected conflicting EIndex not to borrow &_g1, got: " + conflictIdxOut;
		c.passed++;

		// Regression: TCTMethod Option-unwrap match must NOT borrow &_g1 when a middle argument references _g1.
		var midArgCall = CoreAst.mkExpr(ECall(TCTMethod(unwrapMatchLen, "get"), [
			CoreAst.mkExpr(EIdent("a"), i32Ty, CoreAst.emptySpan()),
			CoreAst.mkExpr(EIdent("_g1"), optVecTy, CoreAst.emptySpan()),
			CoreAst.mkExpr(EIdent("b"), i32Ty, CoreAst.emptySpan())
		]), i32Ty, CoreAst.emptySpan());
		var midArgOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), midArgCall);
		if (midArgOut.indexOf("match &_g1") >= 0) throw "expected middle-arg conflicting method call not to borrow &_g1, got: " + midArgOut;
		c.passed++;

		// Regression: RERef(true, ...) must NOT rewrite a call/temporary match arm subject via string replacement.
		var tempCallSubj = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ECall(TCTFreeFunc("make_opt", null), []), optVecTy, CoreAst.emptySpan()), "clone"), []), optVecTy, CoreAst.emptySpan());
		var tempUnwrapMatch = CoreAst.mkExpr(EExt(REMatchArm(tempCallSubj, [
			{pat: PEnum("Option", "Some", [PBind("v", false)]), guard: null, value: CoreAst.mkExpr(EIdent("v"), vecTy, CoreAst.emptySpan())},
			{pat: PEnum("Option", "None", []), guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), vecTy, CoreAst.emptySpan())}
		])), vecTy, CoreAst.emptySpan());
		var tempMutRef = CoreAst.mkExpr(EExt(RERef(true, tempUnwrapMatch)), vecTy, CoreAst.emptySpan());
		var tempMutRefOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), tempMutRef);
		if (tempMutRefOut.indexOf(".as_mut()") >= 0) throw "expected call/temp RERef not to rewrite .clone() to .as_mut(), got: " + tempMutRefOut;
		c.passed++;

		// Genuine place Option-unwrap match under RERef(true, ...) still rewrites to .as_mut().
		var placeMutRef = CoreAst.mkExpr(EExt(RERef(true, unwrapMatchLen)), vecTy, CoreAst.emptySpan());
		var placeMutRefOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), placeMutRef);
		has(c, placeMutRefOut, "_g1.as_mut()", "genuine place Option unwrap match under RERef(true) uses .as_mut()");

	}
}

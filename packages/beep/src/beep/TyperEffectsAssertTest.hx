package beep;

import std.Console;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;
import beep.TyperEffects;
import std.Test;

/**
 * Pure Boring assertion suite for TyperEffects (WU-13):
 *  - ? propagation chaining on Result<T, E> and Option<T>
 *  - main and @test fn returning Result<_, E> requiring Display
 *  - permanent ban on unwrap and expect methods
 *  - permanent ban on checked block syntax
 *  - panicking default arithmetic classification on fixed-width ints and Decimal
 *  - explicit .checked*, .wrapping*, .saturating*, and .abs methods
 *  - panic("msg") diverging with Never (never entering $fault)
 */
class TyperEffectsAssertTest {
	static var passed:Int = 0;
	static var failures:Int = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (!cond) {
			failures++;
			Console.log("ASSERT FAIL: " + label);
		} else {
			passed++;
		}
	}

	static function sp(file:String):Span {
		return {
			file: file,
			start: 0,
			end: 0,
			line: 1,
			col: 1
		};
	}

	static function attr(name:String, file:String):Attr {
		return {
			name: name,
			isColonMeta: false,
			args: [],
			span: sp(file)
		};
	}

	static function tyNamed(path:Array<String>, args:Array<TypeExpr>, file:String):TypeExpr {
		return TyNamed(path, args, sp(file));
	}

	static function param(name:String, ty:TypeExpr, file:String):Param {
		return {
			name: name,
			ty: ty,
			isInout: false,
			isMut: false,
			isSelf: false,
			defaultExpr: null,
			span: sp(file)
		};
	}

	static function arg(value:Expr, file:String):NamedOrPosArg {
		return {
			name: null,
			isInout: false,
			value: value,
			span: sp(file)
		};
	}

	static function makeMod(name:Array<String>, decls:Array<TopDecl>, file:String):ModuleInput {
		var modName = name.join(".");
		var pkg = name.length > 1 ? name[0] : modName;
		return {
			file: file,
			packageName: pkg,
			moduleName: modName,
			ast: {
				name: name,
				imports: [],
				decls: decls,
				span: sp(file)
			}
		};
	}

	static function makeFn(
		name:String,
		params:Array<Param>,
		retType:TypeExpr,
		body:FnBody,
		attrs:Array<Attr>,
		file:String
	):TopDecl {
		return DFn({
			vis: VPublic,
			attrs: attrs,
			effect: null,
			isFlow: false,
			isExtern: false,
			name: name,
			typeParams: [],
			params: params,
			retType: retType,
			fromParam: null,
			whereBounds: [],
			body: body,
			span: sp(file)
		});
	}

	static function makeRecord(name:String, file:String):TopDecl {
		return DRecord({
			vis: VPublic,
			attrs: [],
			name: name,
			typeParams: [],
			fields: [],
			methods: [],
			span: sp(file)
		});
	}

	static function makeDisplayIface(file:String):TopDecl {
		return DInterface({
			vis: VPublic,
			attrs: [],
			isExtern: false,
			name: "Display",
			typeParams: [],
			superBounds: [],
			assocTypes: [],
			methods: [],
			span: sp(file)
		});
	}

	static function makeImpl(ifaceName:String, targetName:String, file:String):TopDecl {
		return DImpl({
			attrs: [],
			typeParams: [],
			iface: tyNamed([ifaceName], [], file),
			target: tyNamed([targetName], [], file),
			whereBounds: [],
			assocBindings: [],
			methods: [],
			span: sp(file)
		});
	}

	static function runCheck(mods:Array<ModuleInput>):Result<TypedProgram, Array<BeepTypeError>> {
		var symRes = TyperSymbols.build(mods);
		return switch (symRes) {
			case Ok(syms): Typer.typeCheck(syms);
			case Err(errs):
				var out:Array<BeepTypeError> = [];
				var i = 0;
				while (i < errs.length) {
					out.push({
						kind: TEUnknownType,
						message: TyperSymbols.formatError(errs[i]),
						span: errs[i].span
					});
					i = i + 1;
				}
				Err(out);
		};
	}

	static function hasError(errs:Array<BeepTypeError>, kind:BeepTypeErrorKind):Bool {
		var i = 0;
		while (i < errs.length) {
			if (errs[i].kind == kind) return true;
			i = i + 1;
		}
		return false;
	}

	static function hasErrorMessagePart(errs:Array<BeepTypeError>, kind:BeepTypeErrorKind, part:String):Bool {
		var i = 0;
		while (i < errs.length) {
			if (errs[i].kind == kind && errs[i].message.indexOf(part) >= 0) return true;
			i = i + 1;
		}
		return false;
	}

	static function methodCall(obj:Expr, name:String, args:Array<NamedOrPosArg>, file:String):Expr {
		return ECall(EField(obj, name, sp(file)), [], args, sp(file));
	}

	static function testArithSemanticsClassification():Void {
		var subst = new HashMap<Int, BeepType>();
		var intTypes:Array<BeepType> = [
			BTInt, BTInt8, BTInt16, BTInt64,
			BTUInt8, BTUInt16, BTUInt32, BTUInt64,
			BTDecimal
		];
		var i = 0;
		while (i < intTypes.length) {
			assertTrue(TyperEffects.classifyBinaryArithSemantics(OpAdd, intTypes[i], subst) == ASPanic, "OpAdd panics on " + Typer.typeToString(intTypes[i], subst));
			assertTrue(TyperEffects.classifyBinaryArithSemantics(OpSub, intTypes[i], subst) == ASPanic, "OpSub panics on " + Typer.typeToString(intTypes[i], subst));
			assertTrue(TyperEffects.classifyBinaryArithSemantics(OpMul, intTypes[i], subst) == ASPanic, "OpMul panics on " + Typer.typeToString(intTypes[i], subst));
			assertTrue(TyperEffects.classifyBinaryArithSemantics(OpDiv, intTypes[i], subst) == ASPanic, "OpDiv panics on " + Typer.typeToString(intTypes[i], subst));
			assertTrue(TyperEffects.classifyBinaryArithSemantics(OpMod, intTypes[i], subst) == ASPanic, "OpMod panics on " + Typer.typeToString(intTypes[i], subst));
			assertTrue(TyperEffects.classifyUnaryArithSemantics(UNeg, intTypes[i], subst) == ASPanic, "UNeg panics on " + Typer.typeToString(intTypes[i], subst));
			i = i + 1;
		}
		assertTrue(TyperEffects.classifyBinaryArithSemantics(OpAdd, BTFloat, subst) == null, "OpAdd on Float not int-panic");
		assertTrue(TyperEffects.classifyBinaryArithSemantics(OpAdd, BTString, subst) == null, "OpAdd on String not int-panic");
	}

	static function testPositivePropagationAndArith():Void {
		var f = "pos.beep";
		var intT = tyNamed(["Int"], [], f);
		var decT = tyNamed(["Decimal"], [], f);
		var arithErrT = tyNamed(["ArithErr"], [], f);
		var resIntT = tyNamed(["Result"], [intT, arithErrT], f);
		var optIntT = tyNamed(["Option"], [intT], f);

		// fn chain(a: Int, b: Int, c: Int) -> Result<Int, ArithErr> { a.checkedAdd(b)?.checkedMul(c) }
		var step1 = ETry(methodCall(EIdent("a", sp(f)), "checkedAdd", [arg(EIdent("b", sp(f)), f)], f), sp(f));
		var step2 = methodCall(step1, "checkedMul", [arg(EIdent("c", sp(f)), f)], f);
		var chainFn = makeFn("chain", [param("a", intT, f), param("b", intT, f), param("c", intT, f)], resIntT, FExpr(step2), [], f);

		// fn chainAll(a: Int, b: Int) -> Result<Int, ArithErr> { a.checkedSub(b)?.checkedDiv(b)?.checkedRem(b)?.checkedNeg()?.checkedAbs() }
		var s1 = ETry(methodCall(EIdent("a", sp(f)), "checkedSub", [arg(EIdent("b", sp(f)), f)], f), sp(f));
		var s2 = ETry(methodCall(s1, "checkedDiv", [arg(EIdent("b", sp(f)), f)], f), sp(f));
		var s3 = ETry(methodCall(s2, "checkedRem", [arg(EIdent("b", sp(f)), f)], f), sp(f));
		var s4 = ETry(methodCall(s3, "checkedNeg", [], f), sp(f));
		var s5 = methodCall(s4, "checkedAbs", [], f);
		var chainAllFn = makeFn("chainAll", [param("a", intT, f), param("b", intT, f)], resIntT, FExpr(s5), [], f);

		// fn wrapSat(a: Int, b: Int) -> Int { a.wrappingAdd(b).saturatingSub(b).abs() }
		var ws1 = methodCall(EIdent("a", sp(f)), "wrappingAdd", [arg(EIdent("b", sp(f)), f)], f);
		var ws2 = methodCall(ws1, "saturatingSub", [arg(EIdent("b", sp(f)), f)], f);
		var ws3 = methodCall(ws2, "abs", [], f);
		var wrapSatFn = makeFn("wrapSat", [param("a", intT, f), param("b", intT, f)], intT, FExpr(ws3), [], f);

		// fn decChecked(a: Decimal, b: Decimal) -> Result<Decimal, ArithErr> { a.checkedAdd(b) }
		var resDecT = tyNamed(["Result"], [decT, arithErrT], f);
		var decFn = makeFn(
			"decChecked",
			[param("a", decT, f), param("b", decT, f)],
			resDecT,
			FExpr(methodCall(EIdent("a", sp(f)), "checkedAdd", [arg(EIdent("b", sp(f)), f)], f)),
			[],
			f
		);

		// fn optChain(x: Option<Int>) -> Option<Int> { let v = x?; ... } -> return x? directly as Int inside block is mismatch,
		// so pass through an Option-returning helper call:
		var optChainFn = makeFn(
			"optChain",
			[param("x", optIntT, f), param("y", optIntT, f)],
			optIntT,
			FBlock([
				SLet(PIdent("a", sp(f)), intT, ETry(EIdent("x", sp(f)), sp(f)), null, sp(f)),
				SLet(PIdent("b", sp(f)), intT, ETry(EIdent("y", sp(f)), sp(f)), null, sp(f)),
				SReturn(EIdent("x", sp(f)), sp(f))
			]),
			[],
			f
		);

		// fn die() -> Int { panic("boom") }
		var panicFn = makeFn(
			"die",
			[],
			intT,
			FExpr(ECall(EIdent("panic", sp(f)), [], [arg(EString("boom", false, sp(f)), f)], sp(f))),
			[],
			f
		);

		// main() -> Result<Unit, MyErr> with Display
		var myErrT = tyNamed(["MyErr"], [], f);
		var resUnitErrT = tyNamed(["Result"], [TyUnit(sp(f)), myErrT], f);
		var mainFn = makeFn(
			"main",
			[param("r", resUnitErrT, f)],
			resUnitErrT,
			FExpr(EIdent("r", sp(f))),
			[],
			f
		);
		var testFn = makeFn(
			"okTest",
			[param("r", resUnitErrT, f)],
			resUnitErrT,
			FExpr(EIdent("r", sp(f))),
			[attr("test", f)],
			f
		);

		var res = runCheck([makeMod(["app"], [
			makeDisplayIface(f),
			makeRecord("MyErr", f),
			makeImpl("Display", "MyErr", f),
			chainFn,
			chainAllFn,
			wrapSatFn,
			decFn,
			optChainFn,
			panicFn,
			mainFn,
			testFn
		], f)]);

		assertTrue(switch (res) {
			case Ok(_): true;
			case Err(errs):
				Console.log("Unexpected error in positive test: " + Typer.formatError(errs[0]));
				false;
		}, "positive propagation, arith methods, panic, and Display entrypoint pass");
	}

	static function testPositiveMainPrimitiveDisplay():Void {
		var f = "main_prim.beep";
		var resT = tyNamed(["Result"], [tyNamed(["Int"], [], f), tyNamed(["String"], [], f)], f);
		var mainFn = makeFn("main", [param("r", resT, f)], resT, FExpr(EIdent("r", sp(f))), [], f);
		var res = runCheck([makeMod(["app"], [mainFn], f)]);
		assertTrue(switch (res) {
			case Ok(_): true;
			case Err(_): false;
		}, "main returning Result<Int, String> satisfies built-in Display");
	}

	static function testNegativeForbiddenUnwrap():Void {
		var f = "neg_unwrap.beep";
		var intT = tyNamed(["Int"], [], f);
		var optT = tyNamed(["Option"], [intT], f);
		var fn = makeFn(
			"bad",
			[param("x", optT, f)],
			intT,
			FExpr(methodCall(EIdent("x", sp(f)), "unwrap", [], f)),
			[],
			f
		);
		var res = runCheck([makeMod(["app"], [fn], f)]);
		assertTrue(switch (res) {
			case Err(errs): hasErrorMessagePart(errs, TEForbiddenUnwrap, "let-else");
			case Ok(_): false;
		}, "forbidden unwrap rejected with TEForbiddenUnwrap pointing to let-else");
	}

	static function testNegativeForbiddenExpect():Void {
		var f = "neg_expect.beep";
		var intT = tyNamed(["Int"], [], f);
		var resT = tyNamed(["Result"], [intT, tyNamed(["String"], [], f)], f);
		var fn = makeFn(
			"bad",
			[param("x", resT, f)],
			intT,
			FExpr(methodCall(EIdent("x", sp(f)), "expect", [arg(EString("msg", false, sp(f)), f)], f)),
			[],
			f
		);
		var res = runCheck([makeMod(["app"], [fn], f)]);
		assertTrue(switch (res) {
			case Err(errs): hasErrorMessagePart(errs, TEForbiddenUnwrap, "match");
			case Ok(_): false;
		}, "forbidden expect rejected with TEForbiddenUnwrap pointing to match");
	}

	static function testNegativeCheckedBlock():Void {
		var f = "neg_checked.beep";
		var intT = tyNamed(["Int"], [], f);
		var blk = EBlock([], EBinary(OpAdd, EIdent("x", sp(f)), EIdent("y", sp(f)), sp(f)), sp(f));
		var call = ECall(EIdent("checked", sp(f)), [], [arg(blk, f)], sp(f));
		var fn = makeFn("bad", [param("x", intT, f), param("y", intT, f)], intT, FExpr(call), [], f);
		var res = runCheck([makeMod(["app"], [fn], f)]);
		assertTrue(switch (res) {
			case Err(errs): hasError(errs, TEForbiddenCheckedBlock);
			case Ok(_): false;
		}, "checked block syntax rejected with TEForbiddenCheckedBlock");
	}

	static function testNegativePropagationContexts():Void {
		var f = "neg_prop.beep";
		var intT = tyNamed(["Int"], [], f);
		var resT = tyNamed(["Result"], [intT, tyNamed(["ArithErr"], [], f)], f);
		var optT = tyNamed(["Option"], [intT], f);

		// ? on Result inside fn -> Int
		var fn1 = makeFn("bad1", [param("r", resT, f)], intT, FExpr(ETry(EIdent("r", sp(f)), sp(f))), [], f);
		var r1 = runCheck([makeMod(["app"], [fn1], f)]);
		assertTrue(switch (r1) {
			case Err(errs): hasError(errs, TEInvalidPropagationContext);
			case Ok(_): false;
		}, "? on Result inside fn returning Int rejected");

		// ? on Option inside fn -> Int
		var fn2 = makeFn("bad2", [param("o", optT, f)], intT, FExpr(ETry(EIdent("o", sp(f)), sp(f))), [], f);
		var r2 = runCheck([makeMod(["app"], [fn2], f)]);
		assertTrue(switch (r2) {
			case Err(errs): hasError(errs, TEInvalidPropagationContext);
			case Ok(_): false;
		}, "? on Option inside fn returning Int rejected");

		// ? on Option inside fn -> Result
		var fn3 = makeFn(
			"bad3",
			[param("o", optT, f), param("r", resT, f)],
			resT,
			FBlock([
				SLet(PIdent("v", sp(f)), intT, ETry(EIdent("o", sp(f)), sp(f)), null, sp(f)),
				SReturn(EIdent("r", sp(f)), sp(f))
			]),
			[],
			f
		);
		var r3 = runCheck([makeMod(["app"], [fn3], f)]);
		assertTrue(switch (r3) {
			case Err(errs): hasError(errs, TEInvalidPropagationContext);
			case Ok(_): false;
		}, "? on Option inside fn returning Result rejected");

		// ? on Int
		var fn4 = makeFn("bad4", [param("x", intT, f)], intT, FExpr(ETry(EIdent("x", sp(f)), sp(f))), [], f);
		var r4 = runCheck([makeMod(["app"], [fn4], f)]);
		assertTrue(switch (r4) {
			case Err(errs): hasError(errs, TEInvalidPropagationOperand);
			case Ok(_): false;
		}, "? on non-Result/Option Int rejected");
	}

	static function testNegativeEntrypointMissingDisplay():Void {
		var f = "neg_display.beep";
		var myErrT = tyNamed(["MyErr"], [], f);
		var resUnitErrT = tyNamed(["Result"], [TyUnit(sp(f)), myErrT], f);

		var mainFn = makeFn("main", [param("r", resUnitErrT, f)], resUnitErrT, FExpr(EIdent("r", sp(f))), [], f);
		var r1 = runCheck([makeMod(["app"], [makeDisplayIface(f), makeRecord("MyErr", f), mainFn], f)]);
		assertTrue(switch (r1) {
			case Err(errs): hasError(errs, TEMissingDisplayForEntrypoint);
			case Ok(_): false;
		}, "main returning Result with non-Display error rejected");

		var testFn = makeFn("badTest", [param("r", resUnitErrT, f)], resUnitErrT, FExpr(EIdent("r", sp(f))), [attr("test", f)], f);
		var r2 = runCheck([makeMod(["app"], [makeDisplayIface(f), makeRecord("MyErr", f), testFn], f)]);
		assertTrue(switch (r2) {
			case Err(errs): hasError(errs, TEMissingDisplayForEntrypoint);
			case Ok(_): false;
		}, "@test fn returning Result with non-Display error rejected");
	}

	static function testNegativeArithMethodErrors():Void {
		var f = "neg_arith.beep";
		var intT = tyNamed(["Int"], [], f);
		var fltT = tyNamed(["Float"], [], f);
		var strT = tyNamed(["String"], [], f);
		var resIntT = tyNamed(["Result"], [intT, tyNamed(["ArithErr"], [], f)], f);

		// Float receiver
		var fn1 = makeFn("bad1", [param("x", fltT, f)], resIntT, FExpr(methodCall(EIdent("x", sp(f)), "checkedAdd", [arg(EIdent("x", sp(f)), f)], f)), [], f);
		var r1 = runCheck([makeMod(["app"], [fn1], f)]);
		assertTrue(switch (r1) {
			case Err(errs): hasError(errs, TEInvalidArithMethod);
			case Ok(_): false;
		}, "checkedAdd on Float rejected with TEInvalidArithMethod");

		// Wrong arity binary
		var fn2 = makeFn("bad2", [param("x", intT, f)], resIntT, FExpr(methodCall(EIdent("x", sp(f)), "checkedAdd", [], f)), [], f);
		var r2 = runCheck([makeMod(["app"], [fn2], f)]);
		assertTrue(switch (r2) {
			case Err(errs): hasError(errs, TEArgArityMismatch);
			case Ok(_): false;
		}, "checkedAdd with 0 args rejected with TEArgArityMismatch");

		// Wrong arity unary
		var fn3 = makeFn("bad3", [param("x", intT, f)], resIntT, FExpr(methodCall(EIdent("x", sp(f)), "checkedNeg", [arg(EIdent("x", sp(f)), f)], f)), [], f);
		var r3 = runCheck([makeMod(["app"], [fn3], f)]);
		assertTrue(switch (r3) {
			case Err(errs): hasError(errs, TEArgArityMismatch);
			case Ok(_): false;
		}, "checkedNeg with 1 arg rejected with TEArgArityMismatch");

		// Argument type mismatch
		var fn4 = makeFn("bad4", [param("x", intT, f), param("s", strT, f)], resIntT, FExpr(methodCall(EIdent("x", sp(f)), "checkedAdd", [arg(EIdent("s", sp(f)), f)], f)), [], f);
		var r4 = runCheck([makeMod(["app"], [fn4], f)]);
		assertTrue(switch (r4) {
			case Err(errs): hasError(errs, TETypeMismatch);
			case Ok(_): false;
		}, "checkedAdd with String arg rejected with TETypeMismatch");
	}

	static function testPositiveMainArithErrDisplay():Void {
		var f = "main_arith_err.beep";
		var resT = tyNamed(["Result"], [tyNamed(["Int"], [], f), tyNamed(["ArithErr"], [], f)], f);
		var mainFn = makeFn("main", [param("r", resT, f)], resT, FExpr(EIdent("r", sp(f))), [], f);
		var testFn = makeFn("t", [param("r", resT, f)], resT, FExpr(EIdent("r", sp(f))), [attr("test", f)], f);
		var res = runCheck([makeMod(["app"], [mainFn, testFn], f)]);
		assertTrue(switch (res) {
			case Ok(_): true;
			case Err(errs):
				Console.log("Unexpected error in ArithErr Display test: " + Typer.formatError(errs[0]));
				false;
		}, "main and @test returning Result<Int, ArithErr> satisfy built-in Display");
	}

	static function testGenericDisplayBoundCheck():Void {
		var f = "gen_display.beep";
		var wrapperDecl = DRecord({
			vis: VPublic,
			attrs: [],
			name: "Wrapper",
			typeParams: [{
				name: "T",
				bounds: [],
				defaultType: null,
				span: sp(f)
			}],
			fields: [],
			methods: [],
			span: sp(f)
		});
		var implWrapperDisplay = DImpl({
			attrs: [],
			typeParams: [{
				name: "T",
				bounds: [tyNamed(["Display"], [], f)],
				defaultType: null,
				span: sp(f)
			}],
			iface: tyNamed(["Display"], [], f),
			target: tyNamed(["Wrapper"], [tyNamed(["T"], [], f)], f),
			whereBounds: [],
			assocBindings: [],
			methods: [],
			span: sp(f)
		});
		var wrapIntT = tyNamed(["Wrapper"], [tyNamed(["Int"], [], f)], f);
		var resIntT = tyNamed(["Result"], [tyNamed(["Int"], [], f), wrapIntT], f);
		var mainOk = makeFn("main", [param("r", resIntT, f)], resIntT, FExpr(EIdent("r", sp(f))), [], f);
		var rOk = runCheck([makeMod(["app"], [makeDisplayIface(f), wrapperDecl, implWrapperDisplay, mainOk], f)]);
		assertTrue(switch (rOk) {
			case Ok(_): true;
			case Err(errs):
				Console.log("Unexpected error in Wrapper<Int> Display test: " + Typer.formatError(errs[0]));
				false;
		}, "impl<T: Display> Display for Wrapper<T> accepts Wrapper<Int>");

		var wrapBadT = tyNamed(["Wrapper"], [tyNamed(["NoDisplay"], [], f)], f);
		var resBadT = tyNamed(["Result"], [tyNamed(["Int"], [], f), wrapBadT], f);
		var mainBad = makeFn("main", [param("r", resBadT, f)], resBadT, FExpr(EIdent("r", sp(f))), [], f);
		var rBad = runCheck([makeMod(["app"], [makeDisplayIface(f), makeRecord("NoDisplay", f), wrapperDecl, implWrapperDisplay, mainBad], f)]);
		assertTrue(switch (rBad) {
			case Err(errs): hasError(errs, TEMissingDisplayForEntrypoint);
			case Ok(_): false;
		}, "impl<T: Display> Display for Wrapper<T> rejects Wrapper<NoDisplay>");
	}

	static function testDecimalAndUnsignedArithMatrix():Void {
		var f = "arith_matrix.beep";
		var decT = tyNamed(["Decimal"], [], f);
		var u32T = tyNamed(["UInt32"], [], f);
		var intT = tyNamed(["Int"], [], f);

		// Un-specced methods must not be registered.
		assertTrue(TyperEffects.lookupArithMethod("wrappingAbs") == null, "wrappingAbs not registered");
		assertTrue(TyperEffects.lookupArithMethod("saturatingDiv") == null, "saturatingDiv not registered");
		assertTrue(TyperEffects.lookupArithMethod("saturatingRem") == null, "saturatingRem not registered");
		assertTrue(TyperEffects.lookupArithMethod("saturatingNeg") == null, "saturatingNeg not registered");
		assertTrue(TyperEffects.lookupArithMethod("saturatingAbs") == null, "saturatingAbs not registered");

		// Decimal.wrappingAdd rejected
		var fn1 = makeFn("bad1", [param("a", decT, f), param("b", decT, f)], decT, FExpr(methodCall(EIdent("a", sp(f)), "wrappingAdd", [arg(EIdent("b", sp(f)), f)], f)), [], f);
		var r1 = runCheck([makeMod(["app"], [fn1], f)]);
		assertTrue(switch (r1) {
			case Err(errs): hasError(errs, TEInvalidArithMethod);
			case Ok(_): false;
		}, "Decimal.wrappingAdd rejected with TEInvalidArithMethod");

		// Decimal.saturatingAdd rejected
		var fn2 = makeFn("bad2", [param("a", decT, f), param("b", decT, f)], decT, FExpr(methodCall(EIdent("a", sp(f)), "saturatingAdd", [arg(EIdent("b", sp(f)), f)], f)), [], f);
		var r2 = runCheck([makeMod(["app"], [fn2], f)]);
		assertTrue(switch (r2) {
			case Err(errs): hasError(errs, TEInvalidArithMethod);
			case Ok(_): false;
		}, "Decimal.saturatingAdd rejected with TEInvalidArithMethod");

		// UInt32.checkedNeg rejected
		var resU32T = tyNamed(["Result"], [u32T, tyNamed(["ArithErr"], [], f)], f);
		var fn3 = makeFn("bad3", [param("u", u32T, f)], resU32T, FExpr(methodCall(EIdent("u", sp(f)), "checkedNeg", [], f)), [], f);
		var r3 = runCheck([makeMod(["app"], [fn3], f)]);
		assertTrue(switch (r3) {
			case Err(errs): hasError(errs, TEInvalidArithMethod);
			case Ok(_): false;
		}, "UInt32.checkedNeg rejected with TEInvalidArithMethod");

		// UInt32.abs rejected
		var fn4 = makeFn("bad4", [param("u", u32T, f)], u32T, FExpr(methodCall(EIdent("u", sp(f)), "abs", [], f)), [], f);
		var r4 = runCheck([makeMod(["app"], [fn4], f)]);
		assertTrue(switch (r4) {
			case Err(errs): hasError(errs, TEInvalidArithMethod);
			case Ok(_): false;
		}, "UInt32.abs rejected with TEInvalidArithMethod");

		// Signed Int.abs still allowed
		var fnOk = makeFn("okAbs", [param("n", intT, f)], intT, FExpr(methodCall(EIdent("n", sp(f)), "abs", [], f)), [], f);
		var rOk = runCheck([makeMod(["app"], [fnOk], f)]);
		assertTrue(switch (rOk) {
			case Ok(_): true;
			case Err(_): false;
		}, "Int.abs remains valid");
	}

	static function testFreeUnwrapAndExpectRejected():Void {
		var f = "free_unwrap.beep";
		var intT = tyNamed(["Int"], [], f);
		var optT = tyNamed(["Option"], [intT], f);

		var fn1 = makeFn(
			"bad1",
			[param("x", optT, f)],
			intT,
			FExpr(ECall(EIdent("unwrap", sp(f)), [], [arg(EIdent("x", sp(f)), f)], sp(f))),
			[],
			f
		);
		var r1 = runCheck([makeMod(["app"], [fn1], f)]);
		assertTrue(switch (r1) {
			case Err(errs): hasError(errs, TEForbiddenUnwrap);
			case Ok(_): false;
		}, "free call unwrap(x) rejected with TEForbiddenUnwrap");

		var fn2 = makeFn(
			"bad2",
			[param("x", optT, f)],
			intT,
			FExpr(ECall(EIdent("expect", sp(f)), [], [arg(EIdent("x", sp(f)), f), arg(EString("m", false, sp(f)), f)], sp(f))),
			[],
			f
		);
		var r2 = runCheck([makeMod(["app"], [fn2], f)]);
		assertTrue(switch (r2) {
			case Err(errs): hasError(errs, TEForbiddenUnwrap);
			case Ok(_): false;
		}, "free call expect(x, m) rejected with TEForbiddenUnwrap");
	}

	static function testDeferredBTVarPropagationRejected():Void {
		var f = "btvar_prop.beep";
		var intT = tyNamed(["Int"], [], f);
		var lam = EClosure(
			[{
				name: "x",
				ty: null,
				isInout: false,
				isMut: false,
				isSelf: false,
				defaultExpr: null,
				span: sp(f)
			}],
			null,
			false,
			FExpr(ETry(EIdent("x", sp(f)), sp(f))),
			sp(f)
		);
		// let f = |x| x?; f(1)
		var fn = makeFn(
			"bad",
			[],
			intT,
			FBlock([
				SLet(PIdent("g", sp(f)), null, lam, null, sp(f)),
				SReturn(ECall(EIdent("g", sp(f)), [], [arg(EInt("1", SNone, sp(f)), f)], sp(f)), sp(f))
			]),
			[],
			f
		);
		var r = runCheck([makeMod(["app"], [fn], f)]);
		assertTrue(switch (r) {
			case Err(errs): hasError(errs, TEInvalidPropagationOperand);
			case Ok(_): false;
		}, "deferred BTVar propagation resolved to Int rejected with TEInvalidPropagationOperand");
	}

	static function testTypedProgramArithSemanticsRecorded():Void {
		var f = "arith_rec.beep";
		var intT = tyNamed(["Int"], [], f);
		var fltT = tyNamed(["Float"], [], f);
		var addE = EBinary(OpAdd, EIdent("a", sp(f)), EIdent("b", sp(f)), sp(f));
		var negE = EUnary(UNeg, addE, sp(f));
		var fnInt = makeFn("fInt", [param("a", intT, f), param("b", intT, f)], intT, FExpr(negE), [], f);
		var fnFlt = makeFn("fFlt", [param("a", fltT, f), param("b", fltT, f)], fltT, FExpr(EBinary(OpAdd, EIdent("a", sp(f)), EIdent("b", sp(f)), sp(f))), [], f);
		var res = runCheck([makeMod(["app"], [fnInt, fnFlt], f)]);
		var ok = switch (res) {
			case Ok(prog):
				var sawAdd = false;
				var sawNeg = false;
				var i = 0;
				while (i < prog.arithSemantics.length) {
					var e = prog.arithSemantics[i];
					if (e.op == "OpAdd" && e.semantics == ASPanic) sawAdd = true;
					if (e.op == "UNeg" && e.semantics == ASPanic) sawNeg = true;
					i = i + 1;
				}
				sawAdd && sawNeg && prog.arithSemantics.length == 2;
			case Err(_):
				false;
		};
		assertTrue(ok, "TypedProgram.arithSemantics records Int OpAdd and UNeg as ASPanic and skips Float");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testArithSemanticsClassification();
		testPositivePropagationAndArith();
		testPositiveMainPrimitiveDisplay();
		testNegativeForbiddenUnwrap();
		testNegativeForbiddenExpect();
		testNegativeCheckedBlock();
		testNegativePropagationContexts();
		testNegativeEntrypointMissingDisplay();
		testNegativeArithMethodErrors();
		testPositiveMainArithErrDisplay();
		testGenericDisplayBoundCheck();
		testDecimalAndUnsignedArithMatrix();
		testFreeUnwrapAndExpectRejected();
		testDeferredBTVarPropagationRejected();
		testTypedProgramArithSemanticsRecorded();
		Console.log("TyperEffectsAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperEffectsAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperEffectsAssertTest failures");
		Test.ok(passed > 0, "TyperEffectsAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

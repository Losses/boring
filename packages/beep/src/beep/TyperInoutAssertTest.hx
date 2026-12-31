package beep;

import std.Console;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;
import beep.TyperInout;
import std.Test;

/**
 * Pure Boring assertion suite for TyperInout (WU-15):
 * Covers all 5 `inout` exclusivity rules, transitive local aliases,
 * closure shadowing, island state copy-out idiom, and `Typer.checkProgram` wiring.
 */
class TyperInoutAssertTest {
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

	static function hasErrorKind(errors:Array<BeepTypeError>, kind:BeepTypeErrorKind):Bool {
		var i = 0;
		while (i < errors.length) {
			if (errors[i].kind == kind) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function param(name:String, ty:Null<TypeExpr>, isInout:Bool, isMut:Bool, isSelf:Bool, file:String):Param {
		return {
			name: name,
			ty: ty,
			isInout: isInout,
			isMut: isMut,
			isSelf: isSelf,
			defaultExpr: null,
			span: sp(file)
		};
	}

	static function tyNamed(name:String, file:String):TypeExpr {
		return TyNamed([name], [], sp(file));
	}

	static function argPos(value:Expr, isInout:Bool, file:String):NamedOrPosArg {
		return {
			name: null,
			isInout: isInout,
			value: value,
			span: sp(file)
		};
	}

	static function id(name:String, file:String):Expr {
		return EIdent(name, sp(file));
	}

	static function fld(obj:Expr, name:String, file:String):Expr {
		return EField(obj, name, sp(file));
	}

	static function idx(obj:Expr, index:Expr, file:String):Expr {
		return EIndex(obj, index, sp(file));
	}

	static function call(calleeName:String, args:Array<NamedOrPosArg>, file:String):Expr {
		return ECall(id(calleeName, file), [], args, sp(file));
	}

	static function sVar(name:String, init:Expr, file:String):Stmt {
		return SVar(name, null, init, sp(file));
	}

	static function sLet(name:String, ty:Null<TypeExpr>, init:Expr, file:String):Stmt {
		return SLet(PIdent(name, sp(file)), ty, init, null, sp(file));
	}

	static function makeFn(name:String, isFlow:Bool, params:Array<Param>, body:Array<Stmt>, file:String):FnDecl {
		return {
			vis: VPublic,
			attrs: [],
			effect: null,
			isFlow: isFlow,
			isExtern: false,
			name: name,
			typeParams: [],
			params: params,
			retType: tyNamed("Unit", file),
			fromParam: null,
			whereBounds: [],
			body: FBlock(body),
			span: sp(file)
		};
	}

	static function checkFn(
		fn:FnDecl,
		hosts:Null<HashMap<String, Bool>>,
		values:Null<HashMap<String, Bool>> = null
	):Array<BeepTypeError> {
		var errs:Array<BeepTypeError> = [];
		TyperInout.checkFnDecl(fn, hosts, errs, values);
		return errs;
	}

	static function testPositiveCases():Void {
		var f = "pos.beep";

		// 1. Disjoint inout locals: f(inout x, inout y)
		var fn1 = makeFn("disjointLocals", false, [], [
			sVar("x", EInt("1", SNone, sp(f)), f),
			sVar("y", EInt("2", SNone, sp(f)), f),
			SExpr(call("f", [argPos(id("x", f), true, f), argPos(id("y", f), true, f)], f), sp(f))
		], f);
		assertTrue(checkFn(fn1, null).length == 0, "disjoint inout locals pass");

		// 2. Disjoint sibling fields: f(inout a.x, inout a.y)
		var fn2 = makeFn("disjointFields", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("f", [argPos(fld(id("a", f), "x", f), true, f), argPos(fld(id("a", f), "y", f), true, f)], f), sp(f))
		], f);
		assertTrue(checkFn(fn2, null).length == 0, "disjoint sibling fields pass");

		// 3. Mutable borrow of one field + read of sibling field
		var fn3 = makeFn("disjointFieldRead", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("f", [argPos(fld(id("a", f), "x", f), true, f), argPos(fld(id("a", f), "y", f), false, f)], f), sp(f))
		], f);
		assertTrue(checkFn(fn3, null).length == 0, "inout a.x with read a.y passes");

		// 4. Disjoint arrays: f(inout arr1[i], inout arr2[j])
		var fn4 = makeFn("disjointArrays", false, [], [
			sVar("arr1", id("a1", f), f),
			sVar("arr2", id("a2", f), f),
			SExpr(call("f", [
				argPos(idx(id("arr1", f), EInt("0", SNone, sp(f)), f), true, f),
				argPos(idx(id("arr2", f), EInt("1", SNone, sp(f)), f), true, f)
			], f), sp(f))
		], f);
		assertTrue(checkFn(fn4, null).length == 0, "disjoint array indices pass");

		// 5. Disjoint fields via alias: var alias = a.x; f(inout a.y, inout alias)
		var fn5 = makeFn("disjointAlias", false, [], [
			sVar("a", id("initA", f), f),
			sVar("alias", fld(id("a", f), "x", f), f),
			SExpr(call("f", [
				argPos(fld(id("a", f), "y", f), true, f),
				argPos(id("alias", f), true, f)
			], f), sp(f))
		], f);
		assertTrue(checkFn(fn5, null).length == 0, "disjoint field via alias passes");

		// 6. Closure that does not capture inout parameter
		var fn6 = makeFn("closureNoCapture", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SExpr(EClosure([param("x", tyNamed("Int", f), false, false, false, f)], null, false, FExpr(EBinary(OpAdd, id("x", f), EInt("1", SNone, sp(f)), sp(f))), sp(f)), sp(f))
		], f);
		assertTrue(checkFn(fn6, null).length == 0, "non-capturing closure with inout param passes");

		// 7. Closure parameter shadowing outer inout name
		var fn7 = makeFn("closureShadow", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SExpr(EClosure([param("p", tyNamed("Int", f), false, false, false, f)], null, false, FExpr(EBinary(OpAdd, id("p", f), EInt("1", SNone, sp(f)), sp(f))), sp(f)), sp(f))
		], f);
		assertTrue(checkFn(fn7, null).length == 0, "closure parameter shadowing inout passes");

		// 8. Island state copy-out idiom (literal spec form): var s = state.stats; step(inout s); state.stats = s
		var fn8 = makeFn("copyOut", false, [], [
			sVar("s", fld(id("state", f), "stats", f), f),
			SExpr(call("step", [argPos(id("s", f), true, f)], f), sp(f)),
			SAssign(fld(id("state", f), "stats", f), AEq, id("s", f), sp(f))
		], f);
		assertTrue(checkFn(fn8, null).length == 0, "island state copy-out literal idiom passes");

		// 9. Disjoint fields on mut self
		var fn9 = makeFn("mutSelfDisjoint", false, [param("self", tyNamed("Point", f), false, true, true, f)], [
			SExpr(call("f", [
				argPos(fld(ESpecial("self", sp(f)), "x", f), true, f),
				argPos(fld(ESpecial("self", sp(f)), "y", f), true, f)
			], f), sp(f))
		], f);
		assertTrue(checkFn(fn9, null).length == 0, "mut self disjoint fields pass");

		// 10. P2-1: value-semantics CoW copy of record literal does not alias
		var ptInit = ERecordInit(["Point"], [
			{ name: "x", value: EFloat("1.0", SNone, sp(f)), span: sp(f) },
			{ name: "y", value: EFloat("2.0", SNone, sp(f)), span: sp(f) }
		], sp(f));
		var fn10 = makeFn("cowRecordCopy", false, [], [
			sVar("a", ptInit, f),
			sVar("b", id("a", f), f),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("b", f), true, f)], f), sp(f))
		], f);
		assertTrue(checkFn(fn10, null).length == 0, "value-semantics CoW record copy passes");

		// 11. P1-2: method call receiver disjoint field passes: a.x.foo(inout a.y)
		var fn11 = makeFn("recvDisjointField", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(ECall(fld(fld(id("a", f), "x", f), "foo", f), [], [
				argPos(fld(id("a", f), "y", f), true, f)
			], sp(f)), sp(f))
		], f);
		assertTrue(checkFn(fn11, null).length == 0, "method receiver a.x.foo(inout a.y) passes");

		// 12. P1-3: unconditional reassignment clears previous alias: var b = a; b = other; f(inout a, inout b)
		var fn12 = makeFn("uncondReassign", false, [], [
			sVar("a", id("initA", f), f),
			sVar("other", id("initOther", f), f),
			sVar("b", id("a", f), f),
			SAssign(id("b", f), AEq, id("other", f), sp(f)),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("b", f), true, f)], f), sp(f))
		], f);
		assertTrue(checkFn(fn12, null).length == 0, "unconditional reassignment clears prior alias");

		// 13. P2-1: typed local record from call: var a: Point = makePt(); var b = a; f(inout a, inout b)
		var valueTypes = new HashMap<String, Bool>();
		valueTypes.set("Point", true);
		valueTypes.set("Color", true);
		valueTypes.set("Shape", true);
		var fn13 = makeFn("typedRecordCopy", false, [], [
			SVar("a", tyNamed("Point", f), call("makePt", [], f), sp(f)),
			sVar("b", id("a", f), f),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("b", f), true, f)], f), sp(f))
		], f);
		assertTrue(checkFn(fn13, null, valueTypes).length == 0, "typed local record copy passes");

		// 14. P2-1: unit enum constructor copy: var a = Color.Red; var b = a; f(inout a, inout b)
		var fn14 = makeFn("enumUnitCopy", false, [], [
			sVar("a", fld(id("Color", f), "Red", f), f),
			sVar("b", id("a", f), f),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("b", f), true, f)], f), sp(f))
		], f);
		assertTrue(checkFn(fn14, null, valueTypes).length == 0, "unit enum constructor copy passes");

		// 15. P2-1: payload enum constructor copy: var a = Shape.Circle(1.0); var b = a; f(inout a, inout b)
		var fn15 = makeFn("enumPayloadCopy", false, [], [
			sVar("a", ECall(fld(id("Shape", f), "Circle", f), [], [
				argPos(EFloat("1.0", SNone, sp(f)), false, f)
			], sp(f)), f),
			sVar("b", id("a", f), f),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("b", f), true, f)], f), sp(f))
		], f);
		assertTrue(checkFn(fn15, null, valueTypes).length == 0, "payload enum constructor copy passes");
	}

	static function testRule1Overlap():Void {
		var f = "r1.beep";

		// Same variable: f(inout x, inout x)
		var fn1 = makeFn("sameVar", false, [], [
			sVar("x", EInt("1", SNone, sp(f)), f),
			SExpr(call("f", [argPos(id("x", f), true, f), argPos(id("x", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn1, null), TEInoutOverlap), "f(inout x, inout x) -> TEInoutOverlap");

		// Child/parent prefix: f(inout a.b, inout a)
		var fn2 = makeFn("childParent", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("f", [argPos(fld(id("a", f), "b", f), true, f), argPos(id("a", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn2, null), TEInoutOverlap), "f(inout a.b, inout a) -> TEInoutOverlap");

		// Parent/child prefix: f(inout a, inout a.b)
		var fn3 = makeFn("parentChild", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(fld(id("a", f), "b", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn3, null), TEInoutOverlap), "f(inout a, inout a.b) -> TEInoutOverlap");

		// inout + read overlap: f(inout a.x, a.x)
		var fn4 = makeFn("inoutAndRead", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("f", [argPos(fld(id("a", f), "x", f), true, f), argPos(fld(id("a", f), "x", f), false, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn4, null), TEInoutOverlap), "f(inout a.x, a.x) -> TEInoutOverlap");

		// 1-hop alias overlap: var alias = a; f(inout a.x, inout alias.x)
		var fn5 = makeFn("alias1", false, [], [
			sVar("a", id("initA", f), f),
			sVar("alias", id("a", f), f),
			SExpr(call("f", [argPos(fld(id("a", f), "x", f), true, f), argPos(fld(id("alias", f), "x", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn5, null), TEInoutOverlap), "1-hop alias overlap -> TEInoutOverlap");

		// 2-hop transitive alias overlap: var b = a; var c = b; f(inout c, inout a)
		var fn6 = makeFn("alias2", false, [], [
			sVar("a", id("initA", f), f),
			sVar("b", id("a", f), f),
			sVar("c", id("b", f), f),
			SExpr(call("f", [argPos(id("c", f), true, f), argPos(id("a", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn6, null), TEInoutOverlap), "2-hop transitive alias overlap -> TEInoutOverlap");

		// Immutable alias read overlapping inout (untyped conservative alias): let alias = x; f(inout x, alias)
		var fn7 = makeFn("letAliasRead", false, [], [
			sVar("x", id("initX", f), f),
			sLet("alias", null, id("x", f), f),
			SExpr(call("f", [argPos(id("x", f), true, f), argPos(id("alias", f), false, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn7, null), TEInoutOverlap), "let alias read overlapping inout -> TEInoutOverlap");

		// P2-1: @host reference handle alias overlap still caught
		var hosts = new HashMap<String, Bool>();
		hosts.set("HostBuf", true);
		var fnHostAlias = makeFn("hostAliasOverlap", false, [
			param("h", tyNamed("HostBuf", f), false, true, false, f)
		], [
			sVar("b", id("h", f), f),
			SExpr(call("f", [argPos(id("h", f), true, f), argPos(id("b", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnHostAlias, hosts), TEInoutOverlap), "@host alias overlap -> TEInoutOverlap");

		// P2-1: inout-derived alias overlap still caught
		var fnInoutAlias = makeFn("inoutAliasOverlap", false, [
			param("p", tyNamed("Int", f), true, false, false, f)
		], [
			sVar("b", id("p", f), f),
			SExpr(call("f", [argPos(id("p", f), true, f), argPos(id("b", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnInoutAlias, null), TEInoutOverlap), "inout-derived alias overlap -> TEInoutOverlap");

		// P1-2: method call receiver overlap tests
		var fnRecv1 = makeFn("recvMutSame", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(ECall(fld(id("a", f), "mutMethod", f), [], [argPos(id("a", f), true, f)], sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnRecv1, null), TEInoutOverlap), "a.mutMethod(inout a) -> TEInoutOverlap");

		var fnRecv2 = makeFn("recvReadChild", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(ECall(fld(id("a", f), "readMethod", f), [], [argPos(fld(id("a", f), "x", f), true, f)], sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnRecv2, null), TEInoutOverlap), "a.readMethod(inout a.x) -> TEInoutOverlap");

		var fnRecv3 = makeFn("recvChildParent", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(ECall(fld(fld(id("a", f), "x", f), "foo", f), [], [argPos(id("a", f), true, f)], sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnRecv3, null), TEInoutOverlap), "a.x.foo(inout a) -> TEInoutOverlap");

		// P1-3: conditional SAssign inside if preserves outer alias across popScope
		var fnBranchAlias = makeFn("branchAssignAlias", false, [], [
			sVar("a", id("initA", f), f),
			sVar("other", id("initOther", f), f),
			sVar("b", id("other", f), f),
			SExpr(EIf(id("cond", f), [SAssign(id("b", f), AEq, id("a", f), sp(f))], null, sp(f)), sp(f)),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("b", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnBranchAlias, null), TEInoutOverlap), "if (cond) { b = a } then f(inout a, inout b) -> TEInoutOverlap");

		// P2-2: nested call cross-argument inout overlap
		var fnNest1 = makeFn("nestRight", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("f", [
				argPos(id("a", f), true, f),
				argPos(call("g", [argPos(id("a", f), true, f)], f), false, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnNest1, null), TEInoutOverlap), "f(inout a, g(inout a)) -> TEInoutOverlap");

		var fnNest2 = makeFn("nestLeft", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("f", [
				argPos(call("g", [argPos(id("a", f), true, f)], f), false, f),
				argPos(id("a", f), true, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnNest2, null), TEInoutOverlap), "f(g(inout a), inout a) -> TEInoutOverlap");

		var fnNest3 = makeFn("nestBoth", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("f", [
				argPos(call("g", [argPos(id("a", f), true, f)], f), false, f),
				argPos(call("h", [argPos(id("a", f), true, f)], f), false, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fnNest3, null), TEInoutOverlap), "f(g(inout a), h(inout a)) -> TEInoutOverlap");
	}

	static function testRule2EscapeCapture():Void {
		var f = "r2.beep";

		// Direct capture of inout param
		var fn1 = makeFn("directCap", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SExpr(EClosure([param("y", tyNamed("Int", f), false, false, false, f)], null, false, FExpr(EBinary(OpAdd, id("p", f), id("y", f), sp(f))), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn1, null), TEInoutEscapeCapture), "closure capturing inout param -> TEInoutEscapeCapture");

		// Nested closure capturing outer inout param
		var innerCl = EClosure([], null, false, FExpr(id("p", f)), sp(f));
		var outerCl = EClosure([], null, false, FExpr(innerCl), sp(f));
		var fn2 = makeFn("nestedCap", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SExpr(outerCl, sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn2, null), TEInoutEscapeCapture), "nested closure capturing inout param -> TEInoutEscapeCapture");

		// Closure capturing alias derived from inout param
		var fn3 = makeFn("aliasCap", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			sLet("q", null, id("p", f), f),
			SExpr(EClosure([], null, false, FExpr(id("q", f)), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn3, null), TEInoutEscapeCapture), "closure capturing inout alias -> TEInoutEscapeCapture");
	}

	static function testRule3AcrossSuspension():Void {
		var f = "r3.beep";

		// flow fn declaring inout param
		var fn1 = makeFn("badFlow", true, [param("p", tyNamed("Int", f), true, false, false, f)], [], f);
		assertTrue(hasErrorKind(checkFn(fn1, null), TEInoutAcrossSuspension), "flow fn with inout param -> TEInoutAcrossSuspension");

		// flow closure declaring inout param
		var fn2 = makeFn("badFlowClosure", false, [], [
			SExpr(EClosure([param("p", tyNamed("Int", f), true, false, false, f)], null, true, FExpr(EUnit(sp(f))), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn2, null), TEInoutAcrossSuspension), "flow closure with inout param -> TEInoutAcrossSuspension");

		// await while inout param alive
		var fn3 = makeFn("awaitInout", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SExpr(EAwait(call("work", [], f), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn3, null), TEInoutAcrossSuspension), "await with active inout -> TEInoutAcrossSuspension");

		// checkpoint while inout param alive
		var fn4 = makeFn("checkpointInout", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SCheckpoint(EString("mid", false, sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn4, null), TEInoutAcrossSuspension), "checkpoint with active inout -> TEInoutAcrossSuspension");

		// defer mentioning inout param
		var fn5 = makeFn("deferInout", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(SExpr(call("log", [argPos(id("p", f), false, f)], f), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn5, null), TEInoutAcrossSuspension), "defer referencing inout -> TEInoutAcrossSuspension");

		// defer mentioning alias derived from inout param
		var fn6 = makeFn("deferAlias", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			sLet("q", null, id("p", f), f),
			SDefer(SExpr(call("log", [argPos(id("q", f), false, f)], f), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn6, null), TEInoutAcrossSuspension), "defer referencing inout alias -> TEInoutAcrossSuspension");

		// P2-3: defer mentioning inout in interpolated string
		var fn7 = makeFn("deferInterp", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(SExpr(call("log", [argPos(EInterpString([SPExpr(id("p", f))], sp(f)), false, f)], f), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn7, null), TEInoutAcrossSuspension), "defer with interpolated inout -> TEInoutAcrossSuspension");

		// P2-3: defer mentioning inout in map literal
		var fn8 = makeFn("deferMap", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(sLet("m", null, EMap([{ key: EString("k", false, sp(f)), value: id("p", f) }], sp(f)), f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn8, null), TEInoutAcrossSuspension), "defer with map literal inout -> TEInoutAcrossSuspension");

		// P2-3: defer mentioning inout in spawn / join / flow block / race
		var fn9 = makeFn("deferSpawn", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(SExpr(ESpawn(id("p", f), sp(f)), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn9, null), TEInoutAcrossSuspension), "defer with spawn inout -> TEInoutAcrossSuspension");

		var fn10 = makeFn("deferJoin", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(SExpr(EJoin(id("p", f), sp(f)), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn10, null), TEInoutAcrossSuspension), "defer with join inout -> TEInoutAcrossSuspension");

		var fn11 = makeFn("deferFlowBlock", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(SExpr(EFlowBlock("fb", null, [SExpr(id("p", f), sp(f))], sp(f)), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn11, null), TEInoutAcrossSuspension), "defer with flow block inout -> TEInoutAcrossSuspension");

		var fn12 = makeFn("deferRace", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(SExpr(ERace([{ pattern: PWildcard(sp(f)), awaitExpr: null, guard: null, body: id("p", f), span: sp(f) }], sp(f)), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn12, null), TEInoutAcrossSuspension), "defer with race inout -> TEInoutAcrossSuspension");

		// P2-3: defer closure capturing inout is rejected; shadowing closure param is allowed
		var fn13 = makeFn("deferClosureCap", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(SExpr(EClosure([param("x", tyNamed("Int", f), false, false, false, f)], null, false, FExpr(id("p", f)), sp(f)), sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn13, null), TEInoutAcrossSuspension), "defer closure capturing inout -> TEInoutAcrossSuspension");

		var fn14 = makeFn("deferClosureShadow", false, [param("p", tyNamed("Int", f), true, false, false, f)], [
			SDefer(SExpr(EClosure([param("p", tyNamed("Int", f), false, false, false, f)], null, false, FExpr(id("p", f)), sp(f)), sp(f)), sp(f))
		], f);
		assertTrue(!hasErrorKind(checkFn(fn14, null), TEInoutAcrossSuspension), "defer closure shadowing inout does not false-positive");
	}

	static function testRule4ArrayIndexConflict():Void {
		var f = "r4.beep";

		// f(inout arr[i], inout arr[j])
		var fn1 = makeFn("dualIndex", false, [], [
			sVar("arr", id("initArr", f), f),
			SExpr(call("swap", [
				argPos(idx(id("arr", f), id("i", f), f), true, f),
				argPos(idx(id("arr", f), id("j", f), f), true, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn1, null), TEInoutArrayIndexConflict), "f(inout arr[i], inout arr[j]) -> TEInoutArrayIndexConflict");

		// f(inout arr[0], inout arr[1])
		var fn2 = makeFn("dualConstIndex", false, [], [
			sVar("arr", id("initArr", f), f),
			SExpr(call("swap", [
				argPos(idx(id("arr", f), EInt("0", SNone, sp(f)), f), true, f),
				argPos(idx(id("arr", f), EInt("1", SNone, sp(f)), f), true, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn2, null), TEInoutArrayIndexConflict), "f(inout arr[0], inout arr[1]) -> TEInoutArrayIndexConflict");

		// f(inout arr[i], arr[j])
		var fn3 = makeFn("indexInoutAndRead", false, [], [
			sVar("arr", id("initArr", f), f),
			SExpr(call("f", [
				argPos(idx(id("arr", f), id("i", f), f), true, f),
				argPos(idx(id("arr", f), id("j", f), f), false, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn3, null), TEInoutArrayIndexConflict), "f(inout arr[i], arr[j]) -> TEInoutArrayIndexConflict");

		// f(inout a.items[i], inout a.items[j])
		var fn4 = makeFn("nestedArrayIndex", false, [], [
			sVar("a", id("initA", f), f),
			SExpr(call("swap", [
				argPos(idx(fld(id("a", f), "items", f), id("i", f), f), true, f),
				argPos(idx(fld(id("a", f), "items", f), id("j", f), f), true, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn4, null), TEInoutArrayIndexConflict), "f(inout a.items[i], inout a.items[j]) -> TEInoutArrayIndexConflict");

		// Alias array index conflict: var alias = arr; f(inout arr[i], inout alias[j])
		var fn5 = makeFn("aliasArrayIndex", false, [], [
			sVar("arr", id("initArr", f), f),
			sVar("alias", id("arr", f), f),
			SExpr(call("swap", [
				argPos(idx(id("arr", f), id("i", f), f), true, f),
				argPos(idx(id("alias", f), id("j", f), f), true, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn5, null), TEInoutArrayIndexConflict), "alias array index conflict -> TEInoutArrayIndexConflict");

		// P1-2: method receiver array index conflict: arr[i].foo(inout arr[j])
		var fn6 = makeFn("recvArrayIndex", false, [], [
			sVar("arr", id("initArr", f), f),
			SExpr(ECall(fld(idx(id("arr", f), id("i", f), f), "foo", f), [], [
				argPos(idx(id("arr", f), id("j", f), f), true, f)
			], sp(f)), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn6, null), TEInoutArrayIndexConflict), "arr[i].foo(inout arr[j]) -> TEInoutArrayIndexConflict");

		// P2-2: nested call array index conflict: f(g(inout arr[i]), h(inout arr[j]))
		var fn7 = makeFn("nestArrayIndex", false, [], [
			sVar("arr", id("initArr", f), f),
			SExpr(call("f", [
				argPos(call("g", [argPos(idx(id("arr", f), id("i", f), f), true, f)], f), false, f),
				argPos(call("h", [argPos(idx(id("arr", f), id("j", f), f), true, f)], f), false, f)
			], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn7, null), TEInoutArrayIndexConflict), "f(g(inout arr[i]), h(inout arr[j])) -> TEInoutArrayIndexConflict");
	}

	static function testRule5ImmutableBinding():Void {
		var f = "r5.beep";
		var hosts = new HashMap<String, Bool>();
		hosts.set("HostBuf", true);

		// let binding passed as inout
		var fn1 = makeFn("letInout", false, [], [
			sLet("r", null, EInt("1", SNone, sp(f)), f),
			SExpr(call("f", [argPos(id("r", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn1, null), TEInoutImmutableBinding), "let binding as inout -> TEInoutImmutableBinding");

		// immutable record field passed as inout
		var fn2 = makeFn("letRecordField", false, [], [
			sLet("r", tyNamed("Point", f), id("initPt", f), f),
			SExpr(call("f", [argPos(fld(id("r", f), "x", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn2, null), TEInoutImmutableBinding), "let record field as inout -> TEInoutImmutableBinding");

		// non-mut @host param passed as inout
		var fn3 = makeFn("hostParamInout", false, [param("h", tyNamed("HostBuf", f), false, false, false, f)], [
			SExpr(call("f", [argPos(id("h", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn3, hosts), TEInoutImmutableBinding), "non-mut @host param as inout -> TEInoutImmutableBinding");

		// let @host local passed as inout
		var fn4 = makeFn("hostLetInout", false, [], [
			sLet("h", tyNamed("HostBuf", f), id("makeBuf", f), f),
			SExpr(call("f", [argPos(id("h", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn4, hosts), TEInoutImmutableBinding), "let @host local as inout -> TEInoutImmutableBinding");

		// island state.* passed directly as inout
		var fn5 = makeFn("stateInout", false, [], [
			SExpr(call("step", [argPos(fld(id("state", f), "stats", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn5, null), TEInoutImmutableBinding), "state.stats as inout -> TEInoutImmutableBinding");

		// immutable let copy of island state.* passed as inout is still rejected
		var fn6 = makeFn("stateLetInout", false, [], [
			sLet("s", null, fld(id("state", f), "stats", f), f),
			SExpr(call("step", [argPos(id("s", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn6, null), TEInoutImmutableBinding), "let s = state.stats; step(inout s) -> TEInoutImmutableBinding");

		// non-place literal passed as inout
		var fn7 = makeFn("literalInout", false, [], [
			SExpr(call("f", [argPos(EInt("42", SNone, sp(f)), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn7, null), TEInoutImmutableBinding), "literal as inout -> TEInoutImmutableBinding");

		// non-place call result passed as inout
		var fn8 = makeFn("callResultInout", false, [], [
			SExpr(call("f", [argPos(call("makeVal", [], f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn8, null), TEInoutImmutableBinding), "call result as inout -> TEInoutImmutableBinding");

		// immutable self field passed as inout
		var fn9 = makeFn("immSelfInout", false, [param("self", tyNamed("Point", f), false, false, true, f)], [
			SExpr(call("f", [argPos(fld(ESpecial("self", sp(f)), "x", f), true, f)], f), sp(f))
		], f);
		assertTrue(hasErrorKind(checkFn(fn9, null), TEInoutImmutableBinding), "immutable self field as inout -> TEInoutImmutableBinding");
	}

	static function testTyperIntegration():Void {
		var f = "integ.beep";
		var swapFn:FnDecl = {
			vis: VPublic,
			attrs: [],
			effect: null,
			isFlow: false,
			isExtern: false,
			name: "bumpPair",
			typeParams: [],
			params: [
				param("a", tyNamed("Int", f), true, false, false, f),
				param("b", tyNamed("Int", f), true, false, false, f)
			],
			retType: tyNamed("Unit", f),
			fromParam: null,
			whereBounds: [],
			body: FBlock([]),
			span: sp(f)
		};
		var badCaller = makeFn("badCaller", false, [], [
			sVar("x", EInt("1", SNone, sp(f)), f),
			SExpr(call("bumpPair", [argPos(id("x", f), true, f), argPos(id("x", f), true, f)], f), sp(f))
		], f);
		var mod:ModuleDecl = {
			name: ["integ"],
			imports: [],
			decls: [DFn(swapFn), DFn(badCaller)],
			span: sp(f)
		};
		var symRes = TyperSymbols.build([{
			packageName: "integ",
			moduleName: "integ",
			file: f,
			ast: mod
		}]);
		switch (symRes) {
			case Err(_):
				assertTrue(false, "TyperSymbols.build succeeded for integration module");
			case Ok(syms):
				var tRes = Typer.typeCheck(syms);
				switch (tRes) {
					case Ok(_):
						assertTrue(false, "Typer.typeCheck rejected overlapping inout call");
					case Err(errs):
						assertTrue(hasErrorKind(errs, TEInoutOverlap), "Typer.typeCheck reports TEInoutOverlap");
				}
		}
	}

	static function testCrossModuleHost():Void {
		var fa = "modA.beep";
		var fb = "modB.beep";

		// 1. Module A declares @host class HostBuf; Module B imports HostBuf and passes non-mut h as inout
		var hostBufDecl:HostClassDecl = {
			vis: VPublic,
			attrs: [{ name: "host", args: [], isColonMeta: false, span: sp(fa) }],
			name: "HostBuf",
			typeParams: [],
			derives: null,
			whereBounds: null,
			fields: [],
			methods: [],
			span: sp(fa)
		};
		var modA:ModuleDecl = {
			name: ["modA"],
			imports: [],
			decls: [DHostClass(hostBufDecl)],
			span: sp(fa)
		};
		var useHostFn = makeFn("useHost", false, [
			param("h", tyNamed("HostBuf", fb), false, false, false, fb)
		], [
			SExpr(call("g", [argPos(id("h", fb), true, fb)], fb), sp(fb))
		], fb);
		var gFn:FnDecl = {
			vis: VPublic,
			attrs: [],
			effect: null,
			isFlow: false,
			isExtern: false,
			name: "g",
			typeParams: [],
			params: [param("x", tyNamed("HostBuf", fb), true, false, false, fb)],
			retType: tyNamed("Unit", fb),
			fromParam: null,
			whereBounds: [],
			body: FBlock([]),
			span: sp(fb)
		};
		var impHost:ImportDecl = {
			vis: VPrivate,
			path: ["modA"],
			symbols: [{ name: "HostBuf", alias: null, span: sp(fb) }],
			alias: null,
			span: sp(fb)
		};
		var modB:ModuleDecl = {
			name: ["modB"],
			imports: [impHost],
			decls: [DFn(gFn), DFn(useHostFn)],
			span: sp(fb)
		};
		switch (TyperSymbols.build([
			{ packageName: "pkg", moduleName: "modA", file: fa, ast: modA },
			{ packageName: "pkg", moduleName: "modB", file: fb, ast: modB }
		])) {
			case Err(_):
				assertTrue(false, "TyperSymbols.build succeeded for cross-module @host test");
			case Ok(syms):
				switch (Typer.typeCheck(syms)) {
					case Ok(_):
						assertTrue(false, "Typer.typeCheck rejected imported non-mut @host param as inout");
					case Err(errs):
						assertTrue(hasErrorKind(errs, TEInoutImmutableBinding), "imported @host class param as inout -> TEInoutImmutableBinding");
				}
		}

		// 2. Module A defines plain record Foo; Module B defines @host class Foo (no cross-module confusion)
		var recFoo:RecordDecl = {
			vis: VPublic,
			attrs: [],
			name: "Foo",
			typeParams: [],
			derives: null,
			whereBounds: null,
			fields: [],
			methods: [],
			span: sp(fa)
		};
		var hostFoo:HostClassDecl = {
			vis: VPublic,
			attrs: [{ name: "host", args: [], isColonMeta: false, span: sp(fb) }],
			name: "Foo",
			typeParams: [],
			derives: null,
			whereBounds: null,
			fields: [],
			methods: [],
			span: sp(fb)
		};
		var m1:ModuleDecl = { name: ["recMod"], imports: [], decls: [DRecord(recFoo)], span: sp(fa) };
		var m2:ModuleDecl = { name: ["hostMod"], imports: [], decls: [DHostClass(hostFoo)], span: sp(fb) };
		switch (TyperSymbols.build([
			{ packageName: "pkg", moduleName: "recMod", file: fa, ast: m1 },
			{ packageName: "pkg", moduleName: "hostMod", file: fb, ast: m2 }
		])) {
			case Err(_):
				assertTrue(false, "TyperSymbols.build succeeded for Foo collision test");
			case Ok(syms):
				var recModTable = syms.modules.get("recMod");
				var hostModTable = syms.modules.get("hostMod");
				if (recModTable != null && hostModTable != null) {
					var recHosts = TyperInout.collectModuleHostTypeNames(syms, recModTable);
					var hostHosts = TyperInout.collectModuleHostTypeNames(syms, hostModTable);
					assertTrue(!recHosts.exists("Foo"), "recMod bare Foo is NOT treated as @host");
					assertTrue(recHosts.exists("hostMod.Foo"), "recMod qualified hostMod.Foo IS treated as @host");
					assertTrue(hostHosts.exists("Foo"), "hostMod bare Foo IS treated as @host");
					assertTrue(!hostHosts.exists("recMod.Foo"), "hostMod qualified recMod.Foo is NOT treated as @host");
				} else {
					assertTrue(false, "module tables present for Foo collision test");
				}
		}
	}

	static function testCrossModuleValueTypes():Void {
		var fa = "valModA.beep";
		var fb = "valModB.beep";

		var otherRecDecl:RecordDecl = {
			vis: VPublic,
			attrs: [],
			name: "OtherRec",
			typeParams: [],
			derives: null,
			whereBounds: null,
			fields: [],
			methods: [],
			span: sp(fa)
		};
		var otherEnumDecl:EnumDecl = {
			vis: VPublic,
			attrs: [],
			name: "OtherEnum",
			isOpen: false,
			typeParams: [],
			variants: [],
			methods: [],
			span: sp(fa)
		};
		var modA:ModuleDecl = {
			name: ["valModA"],
			imports: [],
			decls: [DRecord(otherRecDecl), DEnum(otherEnumDecl)],
			span: sp(fa)
		};
		var impRec:ImportDecl = {
			vis: VPrivate,
			path: ["valModA"],
			symbols: [
				{ name: "OtherRec", alias: null, span: sp(fb) },
				{ name: "OtherEnum", alias: null, span: sp(fb) }
			],
			alias: null,
			span: sp(fb)
		};
		var useRecFn = makeFn("useImportedRec", false, [], [
			SVar("a", tyNamed("OtherRec", fb), call("mk", [], fb), sp(fb)),
			sVar("b", id("a", fb), fb),
			SExpr(call("f", [argPos(id("a", fb), true, fb), argPos(id("b", fb), true, fb)], fb), sp(fb))
		], fb);
		var useEnumFn = makeFn("useImportedEnum", false, [], [
			sVar("a", fld(id("OtherEnum", fb), "UnitCase", fb), fb),
			sVar("b", id("a", fb), fb),
			SExpr(call("f", [argPos(id("a", fb), true, fb), argPos(id("b", fb), true, fb)], fb), sp(fb))
		], fb);
		var useQualFn = makeFn("useQualEnum", false, [], [
			sVar("a", ECall(fld(fld(id("valModA", fb), "OtherEnum", fb), "Payload", fb), [], [
				argPos(EInt("1", SNone, sp(fb)), false, fb)
			], sp(fb)), fb),
			sVar("b", id("a", fb), fb),
			SExpr(call("f", [argPos(id("a", fb), true, fb), argPos(id("b", fb), true, fb)], fb), sp(fb))
		], fb);
		var modB:ModuleDecl = {
			name: ["valModB"],
			imports: [impRec],
			decls: [DFn(useRecFn), DFn(useEnumFn), DFn(useQualFn)],
			span: sp(fb)
		};
		switch (TyperSymbols.build([
			{ packageName: "pkg", moduleName: "valModA", file: fa, ast: modA },
			{ packageName: "pkg", moduleName: "valModB", file: fb, ast: modB }
		])) {
			case Err(_):
				assertTrue(false, "TyperSymbols.build succeeded for cross-module value type test");
			case Ok(syms):
				var modBTable = syms.modules.get("valModB");
				if (modBTable != null) {
					var valTypes = TyperInout.collectModuleValueTypeNames(syms, modBTable);
					var hostTypes = TyperInout.collectModuleHostTypeNames(syms, modBTable);
					assertTrue(valTypes.exists("OtherRec"), "imported OtherRec is in valueTypeNames");
					assertTrue(valTypes.exists("OtherEnum"), "imported OtherEnum is in valueTypeNames");
					assertTrue(valTypes.exists("valModA.OtherRec"), "qualified valModA.OtherRec is in valueTypeNames");
					assertTrue(valTypes.exists("valModA.OtherEnum"), "qualified valModA.OtherEnum is in valueTypeNames");
					assertTrue(checkFn(useRecFn, hostTypes, valTypes).length == 0, "cross-module imported record copy passes");
					assertTrue(checkFn(useEnumFn, hostTypes, valTypes).length == 0, "cross-module imported unit enum copy passes");
					assertTrue(checkFn(useQualFn, hostTypes, valTypes).length == 0, "cross-module qualified payload enum copy passes");
				} else {
					assertTrue(false, "modB table present for cross-module value type test");
				}
		}
	}

	static function testDestructureFieldAliasAndEmit():Void {
		var f = "inout_alias_emit.beep";

		// 1. SEmit with active inout borrow => TEInoutAcrossSuspension
		var emitInoutFn = makeFn("emitInout", false, [param("a", tyNamed("Buf", f), true, true, false, f)], [
			SEmit(id("out", f), id("a", f), sp(f))
		], f);
		var e1 = checkFn(emitInoutFn, null, null);
		assertTrue(hasErrorKind(e1, TEInoutAcrossSuspension), "inout SEmit with active inout borrow emits TEInoutAcrossSuspension");

		// Positive: SEmit without active inout borrow => ok
		var emitOkFn = makeFn("emitOk", false, [param("x", tyNamed("Int", f), false, false, false, f)], [
			SEmit(id("out", f), id("x", f), sp(f))
		], f);
		var e2 = checkFn(emitOkFn, null, null);
		assertTrue(e2.length == 0, "inout SEmit without active inout borrow passes");

		// 2. SLet destructuring propagates inout derivation and aliasOf
		var destructConflictFn = makeFn("destructConflict", false, [], [
			sVar("a", call("mk", [], f), f),
			SLet(
				PTuple([PIdent("alias", sp(f)), PIdent("clean", sp(f))], sp(f)),
				null,
				ETuple([id("a", f), EInt("1", SNone, sp(f))], sp(f)),
				null,
				sp(f)
			),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("alias", f), true, f)], f), sp(f))
		], f);
		var e3 = checkFn(destructConflictFn, null, null);
		assertTrue(hasErrorKind(e3, TEInoutOverlap), "inout destructured alias conflicts with source in inout call");

		// Positive: destructured non-alias sibling does not conflict
		var destructOkFn = makeFn("destructOk", false, [], [
			sVar("a", call("mk", [], f), f),
			SLet(
				PTuple([PWildcard(sp(f)), PIdent("clean", sp(f))], sp(f)),
				null,
				ETuple([id("a", f), EInt("1", SNone, sp(f))], sp(f)),
				null,
				sp(f)
			),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("clean", f), false, f)], f), sp(f))
		], f);
		var e4 = checkFn(destructOkFn, null, null);
		assertTrue(e4.length == 0, "inout destructured non-alias sibling does not conflict");

		// 3. SAssign field alias write: rec.f = a; f(inout a, inout rec)
		var fieldAliasFn = makeFn("fieldAlias", false, [], [
			sVar("a", call("mk", [], f), f),
			sVar("rec", call("mkRec", [], f), f),
			SAssign(fld(id("rec", f), "f", f), AEq, id("a", f), sp(f)),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("rec", f), true, f)], f), sp(f))
		], f);
		var e5 = checkFn(fieldAliasFn, null, null);
		assertTrue(hasErrorKind(e5, TEInoutOverlap), "inout SAssign rec.f = a propagates alias so f(inout a, inout rec) conflicts");

		// 4. SAssign index alias write: arr[0] = a; f(inout a, inout arr)
		var indexAliasFn = makeFn("indexAlias", false, [], [
			sVar("a", call("mk", [], f), f),
			sVar("arr", call("mkArr", [], f), f),
			SAssign(EIndex(id("arr", f), EInt("0", SNone, sp(f)), sp(f)), AEq, id("a", f), sp(f)),
			SExpr(call("f", [argPos(id("a", f), true, f), argPos(id("arr", f), true, f)], f), sp(f))
		], f);
		var e6 = checkFn(indexAliasFn, null, null);
		assertTrue(hasErrorKind(e6, TEInoutOverlap), "inout SAssign arr[0] = a propagates alias so f(inout a, inout arr) conflicts");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testPositiveCases();
		testRule1Overlap();
		testRule2EscapeCapture();
		testRule3AcrossSuspension();
		testRule4ArrayIndexConflict();
		testRule5ImmutableBinding();
		testTyperIntegration();
		testCrossModuleHost();
		testCrossModuleValueTypes();
		testDestructureFieldAliasAndEmit();
		Console.log("TyperInoutAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperInoutAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperInoutAssertTest failures");
		Test.ok(passed > 0, "TyperInoutAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

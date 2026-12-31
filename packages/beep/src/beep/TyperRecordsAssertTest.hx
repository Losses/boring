package beep;

import std.Console;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;
import beep.TyperRecords;
import std.Test;

/**
 * Pure Boring assertion suite for TyperRecords (WU-11):
 *  - Named record declOrder preservation
 *  - Anonymous record alphabetical canonicalization & Rec_<sorted_fields>_<16-hex-hash> naming
 *  - Row operations: user - "password", user - ["a", "b"], record + record
 *  - origin metadata tag preservation on { ..src } and row subtraction/merge
 *  - @host boundary prohibition for anonymous records AND projections of named records
 *  - Enum variant declOrder and exhaustive / non-exhaustive / guarded / or-pattern match checking
 *  - Natural Eq degradation (record containing non-Eq handle is valid to pack/pass, rejects ==)
 *  - Duplicate/missing fields, unknown fields, cross-module field visibility, recursive value record cycle
 */
class TyperRecordsAssertTest {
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

	static function tyNamed(name:String, args:Array<TypeExpr>, file:String):TypeExpr {
		return TyNamed([name], args, sp(file));
	}

	static function param(name:String, ty:Null<TypeExpr>, file:String):Param {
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

	static function fieldDecl(name:String, ty:TypeExpr, vis:Visibility, order:Int, file:String):FieldDecl {
		return {
			vis: vis,
			attrs: [],
			name: name,
			ty: ty,
			defaultExpr: null,
			declOrder: order,
			span: sp(file)
		};
	}

	static function fieldInit(name:String, val:Expr, file:String):FieldInit {
		return {
			name: name,
			value: val,
			span: sp(file)
		};
	}

	static function arg(val:Expr, file:String):NamedOrPosArg {
		return {
			name: null,
			isInout: false,
			value: val,
			span: sp(file)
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

	static function mkFn(
		name:String,
		attrs:Array<Attr>,
		isExtern:Bool,
		params:Array<Param>,
		ret:Null<TypeExpr>,
		body:Null<FnBody>,
		file:String
	):TopDecl {
		return DFn({
			vis: VPublic,
			attrs: attrs,
			effect: null,
			isFlow: false,
			isExtern: isExtern,
			name: name,
			typeParams: [],
			params: params,
			retType: ret,
			fromParam: null,
			whereBounds: [],
			body: body,
			span: sp(file)
		});
	}

	static function mkRecord(
		name:String,
		attrs:Array<Attr>,
		fields:Array<FieldDecl>,
		file:String
	):TopDecl {
		return DRecord({
			vis: VPublic,
			attrs: attrs,
			name: name,
			typeParams: [],
			fields: fields,
			methods: [],
			span: sp(file)
		});
	}

	static function mkEnum(name:String, variants:Array<EnumVariant>, file:String):TopDecl {
		return DEnum({
			vis: VPublic,
			attrs: [],
			isOpen: false,
			name: name,
			typeParams: [],
			variants: variants,
			methods: [],
			span: sp(file)
		});
	}

	static function mkMod(name:Array<String>, imports:Array<ImportDecl>, decls:Array<TopDecl>, file:String):ModuleInput {
		var modName = name.join(".");
		return {
			packageName: name.length > 0 ? name[0] : "",
			moduleName: modName,
			file: file,
			ast: {
				name: name,
				imports: imports,
				decls: decls,
				span: sp(file)
			}
		};
	}

	static function mkImport(path:Array<String>, file:String):ImportDecl {
		return {
			vis: VPrivate,
			path: path,
			symbols: null,
			alias: null,
			span: sp(file)
		};
	}

	static function runCheck(inputs:Array<ModuleInput>):Result<TypedProgram, Array<BeepTypeError>> {
		var symsRes = TyperSymbols.build(inputs);
		return switch (symsRes) {
			case Ok(syms):
				Typer.typeCheck(syms);
			case Err(es):
				var errs:Array<BeepTypeError> = [];
				var i = 0;
				while (i < es.length) {
					errs.push({
						kind: TEUnknownIdentifier,
						message: TyperSymbols.formatError(es[i]),
						span: es[i].span
					});
					i = i + 1;
				}
				Err(errs);
		};
	}

	static function countErrors(errs:Array<BeepTypeError>, kind:BeepTypeErrorKind):Int {
		var n = 0;
		var i = 0;
		while (i < errs.length) {
			if (errs[i].kind == kind) n = n + 1;
			i = i + 1;
		}
		return n;
	}

	static function isHex16(s:String):Bool {
		if (s.length != 16) return false;
		var i = 0;
		while (i < 16) {
			var c = s.charCodeAt(i);
			if (c == null) return false;
			var ok = (c >= 48 && c <= 57) || (c >= 97 && c <= 102);
			if (!ok) return false;
			i = i + 1;
		}
		return true;
	}

	static function testNamedRecordDeclOrder():Void {
		var f = "rec_order.beep";
		var m = mkMod(["app"], [], [
			mkRecord("Point", [], [
				fieldDecl("z", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("a", tyNamed("String", [], f), VPublic, 1, f),
				fieldDecl("m", tyNamed("Bool", [], f), VPublic, 2, f)
			], f),
			mkFn("makePoint", [], false, [], tyNamed("Point", [], f), FExpr(
				ERecordInit(["Point"], [
					fieldInit("m", EBool(true, sp(f)), f),
					fieldInit("z", EInt("1", SNone, sp(f)), f),
					fieldInit("a", EString("hi", false, sp(f)), f)
				], sp(f))
			), f)
		], f);

		switch (runCheck([m])) {
			case Ok(prog):
				var tm = prog.modules.get("app");
				var ts = tm != null ? tm.typeSchemes.get("Point") : null;
				assertTrue(ts != null && ts.fields.length == 3, "Point has 3 fields");
				if (ts != null) {
					assertTrue(ts.fields[0].name == "z" && ts.fields[0].declOrder == 0, "Point field 0 is z (declOrder 0)");
					assertTrue(ts.fields[1].name == "a" && ts.fields[1].declOrder == 1, "Point field 1 is a (declOrder 1)");
					assertTrue(ts.fields[2].name == "m" && ts.fields[2].declOrder == 2, "Point field 2 is m (declOrder 2)");
				}
			case Err(es):
				assertTrue(false, "expected named record declOrder test to pass, got " + Typer.formatError(es[0]));
		}
	}

	static function testAnonymousCanonicalization():Void {
		var subst = new HashMap<Int, BeepType>();
		var f1:Array<BeepRecordField> = [
			{ name: "b", ty: BTInt, declOrder: 0 },
			{ name: "a", ty: BTString, declOrder: 1 }
		];
		var f2:Array<BeepRecordField> = [
			{ name: "a", ty: BTString, declOrder: 0 },
			{ name: "b", ty: BTInt, declOrder: 1 }
		];
		var n1 = TyperRecords.canonicalRecordName(f1, subst);
		var n2 = TyperRecords.canonicalRecordName(f2, subst);
		assertTrue(n1 == n2, "canonical name identical regardless of field order: " + n1);
		assertTrue(n1.indexOf("SynRecord_") == 0, "canonical name starts with SynRecord_: " + n1);
		var hashPart = n1.substr(10);
		assertTrue(isHex16(hashPart), "canonical hash suffix is 16 lowercase hex chars: " + hashPart);
		var fDiff:Array<BeepRecordField> = [
			{ name: "a", ty: BTFloat, declOrder: 0 },
			{ name: "b", ty: BTBool, declOrder: 1 }
		];
		var nDiff = TyperRecords.canonicalRecordName(fDiff, subst);
		assertTrue(nDiff != n1, "different field types produce different SynRecord names");
		var vmVal = beep.TypeVm.TypeVal.TVRecord([
			{ name: "b", ty: beep.TypeVm.TypeVal.TVPrim("Int"), isPrivate: false, declOrder: 0, originModule: "app" },
			{ name: "a", ty: beep.TypeVm.TypeVal.TVPrim("String"), isPrivate: false, declOrder: 1, originModule: "app" }
		]);
		switch (beep.TypeVm.prebakeType(vmVal, "app", null)) {
			case PBSynthesized(vmName):
				assertTrue(vmName == n1, "TyperRecords.canonicalRecordName matches TypeVm.prebakeType: " + vmName + " vs " + n1);
			case _:
				assertTrue(false, "expected PBSynthesized from TypeVm.prebakeType");
		}
		assertTrue(Typer.typesEqual(BTRecord(f1), BTRecord(f2), subst), "{ b: Int, a: String } equals { a: String, b: Int }");

		var c1 = TyperRecords.canonicalizeFields(f1);
		assertTrue(c1[0].name == "a" && c1[0].declOrder == 0, "canonicalized field 0 is a");
		assertTrue(c1[1].name == "b" && c1[1].declOrder == 1, "canonicalized field 1 is b");
		assertTrue(f1[0].name == "b", "original array not mutated");
	}

	static function testRecordRowSubtractionAndMerge():Void {
		var f = "row_ops.beep";
		var m = mkMod(["app"], [], [
			mkRecord("User", [], [
				fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("name", tyNamed("String", [], f), VPublic, 1, f),
				fieldDecl("password", tyNamed("String", [], f), VPublic, 2, f)
			], f),
			mkFn("dropOne", [], false, [param("u", tyNamed("User", [], f), f)], TyRecord([
				fieldDecl("name", tyNamed("String", [], f), VPublic, 0, f),
				fieldDecl("id", tyNamed("Int", [], f), VPublic, 1, f)
			], sp(f)), FExpr(
				EBinary(OpSub, EIdent("u", sp(f)), EString("password", false, sp(f)), sp(f))
			), f),
			mkFn("dropMany", [], false, [param("u", tyNamed("User", [], f), f)], TyRecord([
				fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f)
			], sp(f)), FExpr(
				EBinary(OpSub, EIdent("u", sp(f)), EArray([
					EString("name", false, sp(f)),
					EString("password", false, sp(f))
				], sp(f)), sp(f))
			), f),
			mkFn("mergeRecs", [], false, [], TyRecord([
				fieldDecl("c", tyNamed("Bool", [], f), VPublic, 0, f),
				fieldDecl("a", tyNamed("Int", [], f), VPublic, 1, f),
				fieldDecl("b", tyNamed("String", [], f), VPublic, 2, f)
			], sp(f)), FExpr(
				EBinary(OpAdd,
					ERecordInit(null, [fieldInit("b", EString("x", false, sp(f)), f), fieldInit("a", EInt("1", SNone, sp(f)), f)], sp(f)),
					ERecordInit(null, [fieldInit("c", EBool(true, sp(f)), f)], sp(f)),
					sp(f)
				)
			), f)
		], f);

		switch (runCheck([m])) {
			case Ok(prog):
				assertTrue(true, "record - single key, - array keys, and + merge pass");
				var hasOrigin = false;
				var oIdx = 0;
				while (oIdx < prog.originCanonicalOrder.length) {
					var orig = prog.originByCanonical.get(prog.originCanonicalOrder[oIdx]);
					if (orig != null && orig.sourceName == "User" && orig.isProjection) {
						hasOrigin = true;
					}
					oIdx = oIdx + 1;
				}
				assertTrue(hasOrigin, "origin metadata tag recorded for User projection");
			case Err(es):
				assertTrue(false, "expected row ops test to pass, got " + Typer.formatError(es[0]));
		}
	}

	static function testHostBoundaryRejectsAnonAndProjection():Void {
		var f = "host_boundary.beep";
		var m = mkMod(["app"], [], [
			mkRecord("User", [], [
				fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("name", tyNamed("String", [], f), VPublic, 1, f)
			], f),
			mkFn("sendHost", [attr("host", f)], true, [
				param("payload", TyRecord([fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f)], sp(f)), f)
			], tyNamed("Unit", [], f), null, f),
			mkFn("callWithAnon", [], false, [], tyNamed("Unit", [], f), FExpr(
				ECall(EIdent("sendHost", sp(f)), [], [
					arg(ERecordInit(null, [fieldInit("id", EInt("1", SNone, sp(f)), f)], sp(f)), f)
				], sp(f))
			), f),
			mkFn("callWithSpread", [], false, [param("u", tyNamed("User", [], f), f)], tyNamed("Unit", [], f), FBlock([
				SLet(PIdent("proj", sp(f)), null, ERecordInit(null, [
					fieldInit("..", EIdent("u", sp(f)), f),
					fieldInit("id", EInt("2", SNone, sp(f)), f)
				], sp(f)), null, sp(f)),
				SExpr(ECall(EIdent("sendHost", sp(f)), [], [
					arg(EIdent("proj", sp(f)), f)
				], sp(f)), sp(f))
			]), f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected @host boundary violations to be rejected");
			case Err(es):
				assertTrue(countErrors(es, TEHostAnonymousRecord) == 3, "expected exact 3 TEHostAnonymousRecord errors (decl + anon arg + spread arg), got " + countErrors(es, TEHostAnonymousRecord));
		}
	}

	static function testRowSubPreservesOriginAcrossHost():Void {
		var f = "host_sub.beep";
		var m = mkMod(["app"], [], [
			mkRecord("Account", [], [
				fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("secret", tyNamed("String", [], f), VPublic, 1, f)
			], f),
			mkFn("bridge", [attr("host", f)], true, [
				param("x", TyRecord([fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f)], sp(f)), f)
			], tyNamed("Unit", [], f), null, f),
			mkFn("leak", [], false, [param("acc", tyNamed("Account", [], f), f)], tyNamed("Unit", [], f), FBlock([
				SLet(PIdent("safe", sp(f)), null, EBinary(OpSub, EIdent("acc", sp(f)), EString("secret", false, sp(f)), sp(f)), null, sp(f)),
				SExpr(ECall(EIdent("bridge", sp(f)), [], [arg(EIdent("safe", sp(f)), f)], sp(f)), sp(f))
			]), f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected subtracted projection across @host to be rejected");
			case Err(es):
				assertTrue(countErrors(es, TEHostAnonymousRecord) == 2, "expected 2 TEHostAnonymousRecord errors (decl + row-subtracted origin), got " + countErrors(es, TEHostAnonymousRecord));
				var foundAccount = false;
				for (e in es) {
					if (e.message.indexOf("Account") >= 0) foundAccount = true;
				}
				assertTrue(foundAccount, "error mentions origin record Account");
		}
	}

	static function testEnumDeclOrderAndMatchExhaustiveness():Void {
		var f = "enum_match.beep";
		var colorDecl = mkEnum("Color", [
			{ attrs: [], name: "Red", payload: PVUnit, declOrder: 0, span: sp(f) },
			{ attrs: [], name: "Green", payload: PVUnit, declOrder: 1, span: sp(f) },
			{ attrs: [], name: "Blue", payload: PVUnit, declOrder: 2, span: sp(f) }
		], f);

		// Positive: exhaustive match
		var okMod = mkMod(["app"], [], [
			colorDecl,
			mkFn("code", [], false, [param("c", tyNamed("Color", [], f), f)], tyNamed("Int", [], f), FExpr(
				EMatch(EIdent("c", sp(f)), [
					{ pattern: POr(PVariant(["Red"], [], [], sp(f)), PVariant(["Green"], [], [], sp(f)), sp(f)), guard: null, body: EInt("1", SNone, sp(f)), span: sp(f) },
					{ pattern: PVariant(["Blue"], [], [], sp(f)), guard: null, body: EInt("2", SNone, sp(f)), span: sp(f) }
				], sp(f))
			), f)
		], f);

		switch (runCheck([okMod])) {
			case Ok(prog):
				var tm = prog.modules.get("app");
				var ts = tm != null ? tm.typeSchemes.get("Color") : null;
				assertTrue(ts != null && ts.variants.length == 3, "Color has 3 variants");
				if (ts != null) {
					assertTrue(ts.variants[0].name == "Red" && ts.variants[0].declOrder == 0, "Red declOrder=0");
					assertTrue(ts.variants[2].name == "Blue" && ts.variants[2].declOrder == 2, "Blue declOrder=2");
				}
			case Err(es):
				assertTrue(false, "expected exhaustive enum match to pass, got " + Typer.formatError(es[0]));
		}

		// Negative: non-exhaustive (missing Blue) + guarded arm does not cover
		var badMod = mkMod(["app"], [], [
			colorDecl,
			mkFn("bad", [], false, [param("c", tyNamed("Color", [], f), f)], tyNamed("Int", [], f), FExpr(
				EMatch(EIdent("c", sp(f)), [
					{ pattern: PVariant(["Red"], [], [], sp(f)), guard: null, body: EInt("1", SNone, sp(f)), span: sp(f) },
					{ pattern: PVariant(["Green"], [], [], sp(f)), guard: EBool(true, sp(f)), body: EInt("2", SNone, sp(f)), span: sp(f) },
					{ pattern: PVariant(["Yellow"], [], [], sp(f)), guard: null, body: EInt("3", SNone, sp(f)), span: sp(f) }
				], sp(f))
			), f)
		], f);

		switch (runCheck([badMod])) {
			case Ok(_):
				assertTrue(false, "expected non-exhaustive & unknown-variant match to fail");
			case Err(es):
				assertTrue(countErrors(es, TEUnknownVariant) == 1, "expected 1 TEUnknownVariant");
				assertTrue(countErrors(es, TENonExhaustiveMatch) == 1, "expected 1 TENonExhaustiveMatch");
		}
	}

	static function testNaturalEqDegradation():Void {
		var f = "eq_degrade.beep";
		var handleDecl = mkRecord("NativeHandle", [attr("host", f)], [
			fieldDecl("ptr", tyNamed("Int", [], f), VPrivate, 0, f)
		], f);
		var wrapDecl = mkRecord("Wrapper", [], [
			fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f),
			fieldDecl("handle", tyNamed("NativeHandle", [], f), VPublic, 1, f)
		], f);

		// Positive: Wrapper containing non-Eq @host handle is valid to pack & pass around
		var okMod = mkMod(["app"], [], [
			handleDecl,
			wrapDecl,
			mkFn("idWrap", [], false, [param("w", tyNamed("Wrapper", [], f), f)], tyNamed("Wrapper", [], f), FExpr(
				EIdent("w", sp(f))
			), f)
		], f);
		switch (runCheck([okMod])) {
			case Ok(_):
				assertTrue(true, "record containing non-Eq @host handle is valid to pass around");
			case Err(es):
				assertTrue(false, "should not reject record with non-Eq field wholesale: " + Typer.formatError(es[0]));
		}

		// Negative: applying == to Wrapper degrades cleanly with TERecordNotComparable
		var badMod = mkMod(["app"], [], [
			handleDecl,
			wrapDecl,
			mkFn("eqWrap", [], false, [
				param("a", tyNamed("Wrapper", [], f), f),
				param("b", tyNamed("Wrapper", [], f), f)
			], tyNamed("Bool", [], f), FExpr(
				EBinary(OpEq, EIdent("a", sp(f)), EIdent("b", sp(f)), sp(f))
			), f)
		], f);
		switch (runCheck([badMod])) {
			case Ok(_):
				assertTrue(false, "expected == on record with non-Eq field to be rejected");
			case Err(es):
				assertTrue(countErrors(es, TERecordNotComparable) == 1, "expected 1 TERecordNotComparable error");
		}
	}

	static function testDuplicateMissingAndCycle():Void {
		var f = "rec_errors.beep";
		// 1. Duplicate field on record declaration is caught by TyperSymbols.
		var dupDeclMod = mkMod(["app"], [], [
			mkRecord("Dup", [], [
				fieldDecl("x", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("x", tyNamed("String", [], f), VPublic, 1, f)
			], f)
		], f);
		switch (TyperSymbols.build([dupDeclMod])) {
			case Ok(_):
				assertTrue(false, "expected duplicate field in record decl to be rejected");
			case Err(es):
				assertTrue(es.length == 1 && es[0].kind == SEDuplicateSymbol, "expected 1 SEDuplicateSymbol for duplicate record field");
		}

		// 2. Recursive value record cycle, missing field, and duplicate field in literal are caught by Typer.
		var m = mkMod(["app"], [], [
			mkRecord("Node", [], [
				fieldDecl("next", tyNamed("Node", [], f), VPublic, 0, f)
			], f),
			mkRecord("Pair", [], [
				fieldDecl("a", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("b", tyNamed("Int", [], f), VPublic, 1, f)
			], f),
			mkFn("incomplete", [], false, [], tyNamed("Pair", [], f), FExpr(
				ERecordInit(["Pair"], [
					fieldInit("a", EInt("1", SNone, sp(f)), f),
					fieldInit("a", EInt("2", SNone, sp(f)), f)
				], sp(f))
			), f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected duplicate field, recursive cycle, and missing field errors");
			case Err(es):
				assertTrue(countErrors(es, TEDuplicateField) == 1, "expected 1 TEDuplicateField");
				assertTrue(countErrors(es, TERecursiveRecord) == 1, "expected 1 TERecursiveRecord");
				assertTrue(countErrors(es, TEMissingField) == 1, "expected 1 TEMissingField");
		}
	}

	static function testCrossModuleFieldVisibility():Void {
		var fA = "mod_a.beep";
		var fB = "mod_b.beep";
		var modA = mkMod(["a"], [], [
			mkRecord("Secret", [], [
				fieldDecl("pubId", tyNamed("Int", [], fA), VPublic, 0, fA),
				fieldDecl("privKey", tyNamed("String", [], fA), VPrivate, 1, fA)
			], fA)
		], fA);
		var impA:ImportDecl = {
			vis: VPrivate,
			path: ["a"],
			symbols: [{ name: "Secret", alias: null, span: sp(fB) }],
			alias: null,
			span: sp(fB)
		};
		var modB = mkMod(["b"], [impA], [
			mkFn("readPriv", [], false, [param("s", tyNamed("Secret", [], fB), fB)], tyNamed("String", [], fB), FExpr(
				EField(EIdent("s", sp(fB)), "privKey", sp(fB))
			), fB)
		], fB);

		switch (runCheck([modA, modB])) {
			case Ok(_):
				assertTrue(false, "expected cross-module private field access to be rejected");
			case Err(es):
				assertTrue(countErrors(es, TEPrivateAccess) == 1, "expected 1 TEPrivateAccess on cross-module private field");
		}
	}

	static function testInvalidRowSubtraction():Void {
		var f = "bad_sub.beep";
		var m = mkMod(["app"], [], [
			mkRecord("Item", [], [
				fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f)
			], f),
			mkFn("dropMissing", [], false, [param("it", tyNamed("Item", [], f), f)], TyRecord([], sp(f)), FExpr(
				EBinary(OpSub, EIdent("it", sp(f)), EString("nope", false, sp(f)), sp(f))
			), f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected removing missing field to fail");
			case Err(es):
				assertTrue(countErrors(es, TEInvalidProjection) == 1, "expected 1 TEInvalidProjection for removing unknown field");
		}
	}


	static function testRecordMergeOverrideAndSubEdgeCases():Void {
		var f = "row_edges.beep";
		var m = mkMod(["app"], [], [
			mkRecord("Cfg", [], [
				fieldDecl("a", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("b", tyNamed("Int", [], f), VPublic, 1, f)
			], f),
			mkFn("mergeOverride", [], false, [], TyRecord([
				fieldDecl("a", tyNamed("String", [], f), VPublic, 0, f),
				fieldDecl("b", tyNamed("Int", [], f), VPublic, 1, f)
			], sp(f)), FExpr(
				EBinary(OpAdd,
					ERecordInit(null, [fieldInit("a", EInt("1", SNone, sp(f)), f), fieldInit("b", EInt("2", SNone, sp(f)), f)], sp(f)),
					ERecordInit(null, [fieldInit("a", EString("ok", false, sp(f)), f)], sp(f)),
					sp(f)
				)
			), f),
			mkFn("dupSub", [], false, [param("c", tyNamed("Cfg", [], f), f)], TyRecord([
				fieldDecl("b", tyNamed("Int", [], f), VPublic, 0, f)
			], sp(f)), FExpr(
				EBinary(OpSub, EIdent("c", sp(f)), EArray([
					EString("a", false, sp(f)),
					EString("a", false, sp(f))
				], sp(f)), sp(f))
			), f),
			mkFn("emptySub", [], false, [param("c", tyNamed("Cfg", [], f), f)], TyRecord([
				fieldDecl("a", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("b", tyNamed("Int", [], f), VPublic, 1, f)
			], sp(f)), FExpr(
				EBinary(OpSub, EIdent("c", sp(f)), EArray([], sp(f)), sp(f))
			), f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(true, "record+record override, duplicate sub key, and empty sub pass");
			case Err(es):
				assertTrue(false, "expected row edge cases to pass, got " + Typer.formatError(es[0]));
		}
	}

	static function testCrossModuleRowOpsVisibility():Void {
		var fA = "vis_a.beep";
		var fB = "vis_b.beep";
		var modA = mkMod(["va"], [], [
			mkRecord("Secret", [], [
				fieldDecl("pubId", tyNamed("Int", [], fA), VPublic, 0, fA),
				fieldDecl("privKey", tyNamed("String", [], fA), VPrivate, 1, fA)
			], fA)
		], fA);
		var impA:ImportDecl = {
			vis: VPrivate,
			path: ["va"],
			symbols: [{ name: "Secret", alias: null, span: sp(fB) }],
			alias: null,
			span: sp(fB)
		};
		var modB = mkMod(["vb"], [impA], [
			mkFn("addEmpty", [], false, [param("s", tyNamed("Secret", [], fB), fB)], TyRecord([
				fieldDecl("pubId", tyNamed("Int", [], fB), VPublic, 0, fB)
			], sp(fB)), FExpr(
				EBinary(OpAdd, EIdent("s", sp(fB)), ERecordInit(null, [], sp(fB)), sp(fB))
			), fB),
			mkFn("spreadSecret", [], false, [param("s", tyNamed("Secret", [], fB), fB)], TyRecord([
				fieldDecl("pubId", tyNamed("Int", [], fB), VPublic, 0, fB)
			], sp(fB)), FExpr(
				ERecordInit(null, [fieldInit("..", EIdent("s", sp(fB)), fB)], sp(fB))
			), fB),
			mkFn("subPriv", [], false, [param("s", tyNamed("Secret", [], fB), fB)], TyRecord([
				fieldDecl("pubId", tyNamed("Int", [], fB), VPublic, 0, fB)
			], sp(fB)), FExpr(
				EBinary(OpSub, EIdent("s", sp(fB)), EString("privKey", false, sp(fB)), sp(fB))
			), fB)
		], fB);

		switch (runCheck([modA, modB])) {
			case Ok(_):
				assertTrue(false, "expected cross-module +, spread, and - on private field to fail");
			case Err(es):
				assertTrue(countErrors(es, TEPrivateAccess) == 3, "expected 3 TEPrivateAccess errors, got " + countErrors(es, TEPrivateAccess));
				assertTrue(countErrors(es, TEInvalidProjection) == 0, "must not misreport TEInvalidProjection for private field");
		}
	}

	static function testAliasRecursiveRecordCycle():Void {
		var f = "alias_cycle.beep";
		var m = mkMod(["app"], [], [
			DTypeAlias({
				vis: VPublic,
				attrs: [],
				name: "AliasA",
				typeParams: [],
				target: tyNamed("A", [], f),
				span: sp(f)
			}),
			mkRecord("A", [], [
				fieldDecl("next", tyNamed("AliasA", [], f), VPublic, 0, f)
			], f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected recursive value record cycle via DTypeAlias to fail");
			case Err(es):
				assertTrue(countErrors(es, TERecursiveRecord) >= 1, "expected TERecursiveRecord via DTypeAlias, got " + countErrors(es, TERecursiveRecord));
		}
	}

	static function testHostNestedGenericAndReturn():Void {
		var f = "host_nested.beep";
		var anon = TyRecord([fieldDecl("a", tyNamed("Int", [], f), VPublic, 0, f)], sp(f));
		var m = mkMod(["app"], [], [
			mkFn("badNested", [attr("host", f)], true, [
				param("xs", tyNamed("Array", [anon], f), f)
			], anon, null, f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected @host fn with nested Array<{a:Int}> param and anon return to fail");
			case Err(es):
				assertTrue(countErrors(es, TEHostAnonymousRecord) == 2, "expected 2 TEHostAnonymousRecord (nested param + return), got " + countErrors(es, TEHostAnonymousRecord));
		}
	}

	static function testOriginPropagationIfMatch():Void {
		var f = "origin_cf.beep";
		var m = mkMod(["app"], [], [
			mkRecord("User", [], [
				fieldDecl("id", tyNamed("Int", [], f), VPublic, 0, f),
				fieldDecl("secret", tyNamed("String", [], f), VPublic, 1, f)
			], f),
			mkRecord("OkTag", [], [fieldDecl("x", tyNamed("Int", [], f), VPublic, 0, f)], f),
			mkFn("hostSink", [attr("host", f)], true, [
				param("t", tyNamed("OkTag", [], f), f)
			], tyNamed("Unit", [], f), null, f),
			mkFn("viaIf", [], false, [param("flag", tyNamed("Bool", [], f), f), param("u", tyNamed("User", [], f), f)], tyNamed("Unit", [], f), FBlock([
				SLet(PIdent("p", sp(f)), null,
					EIf(EIdent("flag", sp(f)),
						[SExpr(EBinary(OpSub, EIdent("u", sp(f)), EString("secret", false, sp(f)), sp(f)), sp(f))],
						ERecordInit(null, [fieldInit("id", EInt("0", SNone, sp(f)), f)], sp(f)),
						sp(f)
					), null, sp(f)),
				SExpr(ECall(EIdent("hostSink", sp(f)), [], [arg(EIdent("p", sp(f)), f)], sp(f)), sp(f))
			]), f),
			mkFn("viaMatch", [], false, [param("flag", tyNamed("Bool", [], f), f), param("u", tyNamed("User", [], f), f)], tyNamed("Unit", [], f), FBlock([
				SLet(PIdent("q", sp(f)), null,
					EMatch(EIdent("flag", sp(f)), [
						{ pattern: PLit(EBool(true, sp(f)), sp(f)), guard: null, body: EBinary(OpSub, EIdent("u", sp(f)), EString("secret", false, sp(f)), sp(f)), span: sp(f) },
						{ pattern: PWildcard(sp(f)), guard: null, body: ERecordInit(null, [fieldInit("id", EInt("1", SNone, sp(f)), f)], sp(f)), span: sp(f) }
					], sp(f)), null, sp(f)),
				SExpr(ECall(EIdent("hostSink", sp(f)), [], [arg(EIdent("q", sp(f)), f)], sp(f)), sp(f))
			]), f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected origin propagation across if/match to trigger @host rejection");
			case Err(es):
				assertTrue(countErrors(es, TEHostAnonymousRecord) == 2, "expected 2 TEHostAnonymousRecord across if+match, got " + countErrors(es, TEHostAnonymousRecord));
		}
	}

	static function testVariantPayloadArityAndType():Void {
		var f = "var_payload.beep";
		var m = mkMod(["app"], [], [
			mkEnum("Box", [
				{ attrs: [], name: "Val", payload: PVTuple([tyNamed("Int", [], f)]), declOrder: 0, span: sp(f) },
				{ attrs: [], name: "Empty", payload: PVUnit, declOrder: 1, span: sp(f) }
			], f),
			mkFn("badArity", [], false, [param("b", tyNamed("Box", [], f), f)], tyNamed("Int", [], f), FExpr(
				EMatch(EIdent("b", sp(f)), [
					{ pattern: PVariant(["Val"], [PIdent("x", sp(f)), PIdent("y", sp(f))], [], sp(f)), guard: null, body: EInt("1", SNone, sp(f)), span: sp(f) },
					{ pattern: PVariant(["Empty"], [], [], sp(f)), guard: null, body: EInt("0", SNone, sp(f)), span: sp(f) }
				], sp(f))
			), f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected variant payload arity mismatch to fail");
			case Err(es):
				assertTrue(countErrors(es, TEArgArityMismatch) == 1, "expected 1 TEArgArityMismatch for Val(x, y)");
		}
	}

	static function testTypeParamEqBound():Void {
		var f = "tp_eq.beep";
		var eqIface = DInterface({
			vis: VPublic,
			attrs: [],
			isExtern: false,
			name: "Eq",
			typeParams: [],
			superBounds: [],
			assocTypes: [],
			methods: [],
			span: sp(f)
		});
		var tpBounded:GenericParam = {
			name: "T",
			bounds: [tyNamed("Eq", [], f)],
			defaultType: null,
			span: sp(f)
		};
		var tpUnbounded:GenericParam = {
			name: "U",
			bounds: [],
			defaultType: null,
			span: sp(f)
		};
		var mOk = mkMod(["app"], [], [
			eqIface,
			DFn({
				vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
				name: "eqOk", typeParams: [tpBounded],
				params: [param("a", tyNamed("T", [], f), f), param("b", tyNamed("T", [], f), f)],
				retType: tyNamed("Bool", [], f), fromParam: null, whereBounds: [],
				body: FExpr(EBinary(OpEq, EIdent("a", sp(f)), EIdent("b", sp(f)), sp(f))),
				span: sp(f)
			})
		], f);
		switch (runCheck([mOk])) {
			case Ok(_):
				assertTrue(true, "bounded T: Eq supports ==");
			case Err(es):
				assertTrue(false, "expected T: Eq to allow ==, got " + Typer.formatError(es[0]));
		}

		var mBad = mkMod(["app"], [], [
			eqIface,
			DFn({
				vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
				name: "eqBad", typeParams: [tpUnbounded],
				params: [param("a", tyNamed("U", [], f), f), param("b", tyNamed("U", [], f), f)],
				retType: tyNamed("Bool", [], f), fromParam: null, whereBounds: [],
				body: FExpr(EBinary(OpEq, EIdent("a", sp(f)), EIdent("b", sp(f)), sp(f))),
				span: sp(f)
			})
		], f);
		switch (runCheck([mBad])) {
			case Ok(_):
				assertTrue(false, "expected unbounded U == U to be rejected");
			case Err(es):
				assertTrue(countErrors(es, TERecordNotComparable) == 1, "expected 1 TERecordNotComparable for unbounded U");
		}
	}

	static function testUnreachableMatchArms():Void {
		var f = "unreachable_arm.beep";
		var m = mkMod(["app"], [], [
			mkEnum("Dir", [
				{ attrs: [], name: "Left", payload: PVUnit, declOrder: 0, span: sp(f) },
				{ attrs: [], name: "Right", payload: PVUnit, declOrder: 1, span: sp(f) }
			], f),
			mkFn("dup", [], false, [param("d", tyNamed("Dir", [], f), f)], tyNamed("Int", [], f), FExpr(
				EMatch(EIdent("d", sp(f)), [
					{ pattern: PVariant(["Left"], [], [], sp(f)), guard: null, body: EInt("1", SNone, sp(f)), span: sp(f) },
					{ pattern: PVariant(["Left"], [], [], sp(f)), guard: null, body: EInt("2", SNone, sp(f)), span: sp(f) },
					{ pattern: PWildcard(sp(f)), guard: null, body: EInt("3", SNone, sp(f)), span: sp(f) },
					{ pattern: PVariant(["Right"], [], [], sp(f)), guard: null, body: EInt("4", SNone, sp(f)), span: sp(f) }
				], sp(f))
			), f)
		], f);

		switch (runCheck([m])) {
			case Ok(_):
				assertTrue(false, "expected duplicate and post-wildcard match arms to be rejected");
			case Err(es):
				assertTrue(countErrors(es, TEUnreachableMatchArm) == 2, "expected 2 TEUnreachableMatchArm errors, got " + countErrors(es, TEUnreachableMatchArm));
		}
	}

	static function testNestedVariantExhaustiveness():Void {
		var f = "nested_exhaust.beep";
		var s = sp(f);

		// 1. Some(true) + None MUST report TENonExhaustiveMatch
		var optEnum:TypeDeclScheme = {
			moduleName: "app",
			name: "Option",
			typeParams: [],
			isRecord: false,
			isEnum: true,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [],
			fieldVis: [],
			variants: [
				{ name: "Some", payload: BVPTuple([BTBool]), declOrder: 0, span: s },
				{ name: "None", payload: BVPUnit, declOrder: 1, span: s }
			],
			ifaceMethods: [],
			span: s
		};
		var errs1:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(optEnum, [
			{ pattern: PVariant(["Some"], [PLit(EBool(true, s), s)], [], s), guard: null, body: EInt("1", SNone, s), span: s },
			{ pattern: PVariant(["None"], [], [], s), guard: null, body: EInt("0", SNone, s), span: s }
		], s, errs1);
		assertTrue(countErrors(errs1, TENonExhaustiveMatch) == 1, "exhaustiveness(1): Some(true) + None must report TENonExhaustiveMatch");

		// 2. Some(true) + Some(false) + None MUST pass with 0 errors and 0 unreachable warnings
		var errs2:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(optEnum, [
			{ pattern: PVariant(["Some"], [PLit(EBool(true, s), s)], [], s), guard: null, body: EInt("1", SNone, s), span: s },
			{ pattern: PVariant(["Some"], [PLit(EBool(false, s), s)], [], s), guard: null, body: EInt("2", SNone, s), span: s },
			{ pattern: PVariant(["None"], [], [], s), guard: null, body: EInt("0", SNone, s), span: s }
		], s, errs2);
		assertTrue(errs2.length == 0, "exhaustiveness(2): Some(true) + Some(false) + None must pass with 0 errors, got " + errs2.length);

		// 3. Nested constructors: Ok(Some(true)) + Ok(Some(false)) + Ok(None) + Err(_)
		var resEnum:TypeDeclScheme = {
			moduleName: "app",
			name: "Result",
			typeParams: [],
			isRecord: false,
			isEnum: true,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [],
			fieldVis: [],
			variants: [
				{ name: "Ok", payload: BVPTuple([BTNamed("std", "Option", [BTBool])]), declOrder: 0, span: s },
				{ name: "Err", payload: BVPTuple([BTString]), declOrder: 1, span: s }
			],
			ifaceMethods: [],
			span: s
		};
		var stdMod:TypedModule = {
			moduleName: "std",
			fns: new HashMap<String, TypedFn>(),
			fnOrder: [],
			fnSchemes: new HashMap<String, FnScheme>(),
			typeSchemes: new HashMap<String, TypeDeclScheme>(),
			typeOrder: ["Option"],
			constTypes: new HashMap<String, BeepType>()
		};
		stdMod.typeSchemes.set("Option", {
			moduleName: "std",
			name: "Option",
			typeParams: [{ id: 1, name: "T", bounds: [], defaultType: null, span: s }],
			isRecord: false,
			isEnum: true,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [],
			fieldVis: [],
			variants: [
				{ name: "Some", payload: BVPTuple([BTTypeParam(1, "T")]), declOrder: 0, span: s },
				{ name: "None", payload: BVPUnit, declOrder: 1, span: s }
			],
			ifaceMethods: [],
			span: s
		});
		var testProg:TypedProgram = mkEmptyProgram([stdMod]);

		var errs3ok:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(resEnum, [
			{ pattern: PVariant(["Ok"], [PVariant(["Some"], [PLit(EBool(true, s), s)], [], s)], [], s), guard: null, body: EInt("1", SNone, s), span: s },
			{ pattern: PVariant(["Ok"], [PVariant(["Some"], [PLit(EBool(false, s), s)], [], s)], [], s), guard: null, body: EInt("2", SNone, s), span: s },
			{ pattern: PVariant(["Ok"], [PVariant(["None"], [], [], s)], [], s), guard: null, body: EInt("3", SNone, s), span: s },
			{ pattern: PVariant(["Err"], [PWildcard(s)], [], s), guard: null, body: EInt("0", SNone, s), span: s }
		], s, errs3ok, testProg);
		assertTrue(errs3ok.length == 0, "exhaustiveness(3a): nested Ok(Some(true/false)) + Ok(None) + Err(_) must pass, got " + errs3ok.length);

		var errs3bad:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(resEnum, [
			{ pattern: PVariant(["Ok"], [PVariant(["Some"], [PLit(EBool(true, s), s)], [], s)], [], s), guard: null, body: EInt("1", SNone, s), span: s },
			{ pattern: PVariant(["Ok"], [PVariant(["None"], [], [], s)], [], s), guard: null, body: EInt("3", SNone, s), span: s },
			{ pattern: PVariant(["Err"], [PWildcard(s)], [], s), guard: null, body: EInt("0", SNone, s), span: s }
		], s, errs3bad, testProg);
		assertTrue(countErrors(errs3bad, TENonExhaustiveMatch) == 1, "exhaustiveness(3b): nested missing Ok(Some(false)) must report TENonExhaustiveMatch");

		// 4. Guarded arms do NOT count toward coverage
		var errs4:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(optEnum, [
			{ pattern: PVariant(["Some"], [PWildcard(s)], [], s), guard: EBool(true, s), body: EInt("1", SNone, s), span: s },
			{ pattern: PVariant(["None"], [], [], s), guard: null, body: EInt("0", SNone, s), span: s }
		], s, errs4);
		assertTrue(countErrors(errs4, TENonExhaustiveMatch) == 1, "exhaustiveness(4): guarded Some(_) arm must not count toward coverage");

		// 5. Named sub-patterns
		var pairEnum:TypeDeclScheme = {
			moduleName: "app",
			name: "Flagged",
			typeParams: [],
			isRecord: false,
			isEnum: true,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [],
			fieldVis: [],
			variants: [
				{ name: "Pair", payload: BVPNamed([
					{ name: "a", ty: BTBool, declOrder: 0 },
					{ name: "b", ty: BTInt, declOrder: 1 }
				]), declOrder: 0, span: s }
			],
			ifaceMethods: [],
			span: s
		};
		var errs5ok:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(pairEnum, [
			{ pattern: PVariant(["Pair"], [], [{ name: "a", pat: PLit(EBool(true, s), s), span: s }, { name: "b", pat: PWildcard(s), span: s }], s), guard: null, body: EInt("1", SNone, s), span: s },
			{ pattern: PVariant(["Pair"], [], [{ name: "a", pat: PLit(EBool(false, s), s), span: s }, { name: "b", pat: PWildcard(s), span: s }], s), guard: null, body: EInt("2", SNone, s), span: s }
		], s, errs5ok);
		assertTrue(errs5ok.length == 0, "exhaustiveness(5a): named sub-patterns covering bool field must pass, got " + errs5ok.length);

		var errs5bad:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(pairEnum, [
			{ pattern: PVariant(["Pair"], [], [{ name: "a", pat: PLit(EBool(true, s), s), span: s }, { name: "b", pat: PWildcard(s), span: s }], s), guard: null, body: EInt("1", SNone, s), span: s }
		], s, errs5bad);
		assertTrue(countErrors(errs5bad, TENonExhaustiveMatch) == 1, "exhaustiveness(5b): named sub-patterns missing a:false must report TENonExhaustiveMatch");
	}

	static function mkEmptyProgram(mods:Array<TypedModule>):TypedProgram {
		var modMap = new HashMap<String, TypedModule>();
		var order:Array<String> = [];
		var i = 0;
		while (i < mods.length) {
			modMap.set(mods[i].moduleName, mods[i]);
			order.push(mods[i].moduleName);
			i = i + 1;
		}
		return {
			modules: modMap,
			moduleOrder: order,
			impls: [],
			vtables: new HashMap<String, TyperTraits.VTableLayout>(),
			vtableOrder: [],
			originByCanonical: new HashMap<String, RecordOrigin>(),
			originCanonicalOrder: [],
			arithSemantics: [],
			numericPolicy: {
				mode: "strict",
				allowFmaContraction: false,
				defaultMathTier: MTCoreMath,
				dartInt64Abi: "fixnum",
				floatKeyPolicyId: "canon-v1"
			},
			floatRoles: [],
			mathCalls: [],
			canonicalFloatKeys: [],
			hostInt64Abis: [],
			ownershipReport: null
		};
	}

	static function testRecordSoundnessRegressions():Void {
		var f = "record_soundness_regressions.beep";
		var s = sp(f);
		var subst = new HashMap<Int, BeepType>();

		// 1. typeSupportsEq generic substitution, alias target, visited cleanup, BTVar/unknown rejection
		var mod:TypedModule = {
			moduleName: "app",
			fns: new HashMap<String, TypedFn>(),
			fnOrder: [],
			fnSchemes: new HashMap<String, FnScheme>(),
			typeSchemes: new HashMap<String, TypeDeclScheme>(),
			typeOrder: ["Wrap", "CbAlias", "IntAlias", "A", "B"],
			constTypes: new HashMap<String, BeepType>()
		};
		mod.typeSchemes.set("Wrap", {
			moduleName: "app",
			name: "Wrap",
			typeParams: [{ id: 1, name: "T", bounds: [], defaultType: null, span: s }],
			isRecord: true,
			isEnum: false,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [{ name: "item", ty: BTTypeParam(1, "T"), declOrder: 0 }],
			fieldVis: [VPublic],
			variants: [],
			ifaceMethods: [],
			span: s
		});
		mod.typeSchemes.set("CbAlias", {
			moduleName: "app",
			name: "CbAlias",
			typeParams: [],
			isRecord: false,
			isEnum: false,
			isInterface: false,
			isAlias: true,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: BTFn([], BTUnit, false),
			fields: [],
			fieldVis: [],
			variants: [],
			ifaceMethods: [],
			span: s
		});
		mod.typeSchemes.set("IntAlias", {
			moduleName: "app",
			name: "IntAlias",
			typeParams: [],
			isRecord: false,
			isEnum: false,
			isInterface: false,
			isAlias: true,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: BTInt,
			fields: [],
			fieldVis: [],
			variants: [],
			ifaceMethods: [],
			span: s
		});
		mod.typeSchemes.set("A", {
			moduleName: "app",
			name: "A",
			typeParams: [],
			isRecord: false,
			isEnum: false,
			isInterface: false,
			isAlias: true,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: BTNamed("app", "B", []),
			fields: [],
			fieldVis: [],
			variants: [],
			ifaceMethods: [],
			span: s
		});
		mod.typeSchemes.set("B", {
			moduleName: "app",
			name: "B",
			typeParams: [],
			isRecord: false,
			isEnum: false,
			isInterface: false,
			isAlias: true,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: BTNamed("app", "A", []),
			fields: [],
			fieldVis: [],
			variants: [],
			ifaceMethods: [],
			span: s
		});
		var prog:TypedProgram = mkEmptyProgram([mod]);

		assertTrue(TyperRecords.typeSupportsEq(BTNamed("app", "Wrap", [BTInt]), prog, subst, new HashMap<String, Bool>()), "eq pos: Wrap<Int> supports Eq");
		assertTrue(!TyperRecords.typeSupportsEq(BTNamed("app", "Wrap", [BTFn([], BTUnit, false)]), prog, subst, new HashMap<String, Bool>()), "eq neg: Wrap<fn()->Unit> rejects Eq");
		assertTrue(!TyperRecords.typeSupportsEq(BTNamed("app", "CbAlias", []), prog, subst, new HashMap<String, Bool>()), "eq neg: CbAlias rejects Eq");
		assertTrue(TyperRecords.typeSupportsEq(BTNamed("app", "IntAlias", []), prog, subst, new HashMap<String, Bool>()), "eq pos: IntAlias supports Eq");
		assertTrue(!TyperRecords.typeSupportsEq(BTVar(42), prog, subst, new HashMap<String, Bool>()), "eq neg: unbound BTVar rejects Eq");
		assertTrue(!TyperRecords.typeSupportsEq(BTNamed("app", "Mystery", []), prog, subst, new HashMap<String, Bool>()), "eq neg: unknown 0-arg nominal rejects Eq");

		var sharedVisited = new HashMap<String, Bool>();
		assertTrue(!TyperRecords.typeSupportsEq(BTNamed("app", "Wrap", [BTFn([], BTUnit, false)]), prog, subst, sharedVisited), "eq neg: failing Wrap<fn> returns false");
		assertTrue(!TyperRecords.typeSupportsEq(BTNamed("app", "Wrap", [BTFn([], BTUnit, false)]), prog, subst, sharedVisited), "eq neg: visited cleaned up so second Wrap<fn> still returns false");

		// 2. Standalone alias cycle detection
		var cycErrs:Array<BeepTypeError> = [];
		TyperRecords.checkRecordCycles(prog, cycErrs);
		assertTrue(countErrors(cycErrs, TERecursiveRecord) >= 1, "alias cycle neg: standalone alias cycle A <-> B reports TERecursiveRecord");

		// 3. @host boundary checks BTUnion and BTDyn
		var anonRec = BTRecord([{ name: "x", ty: BTInt, declOrder: 0 }]);
		var unionErrs:Array<BeepTypeError> = [];
		TyperRecords.checkHostBoundaryType(BTUnion([anonRec, BTString]), subst, "hostFn", s, unionErrs);
		assertTrue(countErrors(unionErrs, TEHostAnonymousRecord) == 1, "host boundary neg: anon record inside BTUnion rejected across @host");
		var dynErrs:Array<BeepTypeError> = [];
		TyperRecords.checkHostBoundaryType(BTDyn("app", "Iface", [anonRec]), subst, "hostFn", s, dynErrs);
		assertTrue(countErrors(dynErrs, TEHostAnonymousRecord) == 1, "host boundary neg: anon record inside BTDyn rejected across @host");

		// 4. Nested 3-variant enum (Some/None/Other) only matching two arms is non-exhaustive; bad nested variant name rejected
		var triEnum:TypeDeclScheme = {
			moduleName: "app",
			name: "TriOpt",
			typeParams: [],
			isRecord: false,
			isEnum: true,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [],
			fieldVis: [],
			variants: [
				{ name: "Some", payload: BVPTuple([BTInt]), declOrder: 0, span: s },
				{ name: "None", payload: BVPUnit, declOrder: 1, span: s },
				{ name: "Other", payload: BVPUnit, declOrder: 2, span: s }
			],
			ifaceMethods: [],
			span: s
		};
		var outerEnum:TypeDeclScheme = {
			moduleName: "app",
			name: "Outer",
			typeParams: [],
			isRecord: false,
			isEnum: true,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [],
			fieldVis: [],
			variants: [
				{ name: "Wrap", payload: BVPTuple([BTNamed("app", "TriOpt", [])]), declOrder: 0, span: s }
			],
			ifaceMethods: [],
			span: s
		};
		mod.typeSchemes.set("TriOpt", triEnum);
		mod.typeOrder.push("TriOpt");
		mod.typeSchemes.set("Outer", outerEnum);
		mod.typeOrder.push("Outer");

		var triNonEx:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(outerEnum, [
			{ pattern: PVariant(["Wrap"], [PVariant(["Some"], [PWildcard(s)], [], s)], [], s), guard: null, body: EInt("1", SNone, s), span: s },
			{ pattern: PVariant(["Wrap"], [PVariant(["None"], [], [], s)], [], s), guard: null, body: EInt("2", SNone, s), span: s }
		], s, triNonEx, prog);
		assertTrue(countErrors(triNonEx, TENonExhaustiveMatch) == 1, "nested exhaustiveness neg: nested Some/None/Other matching only Some and None must report TENonExhaustiveMatch");

		var triBadVar:Array<BeepTypeError> = [];
		TyperRecords.checkEnumMatchExhaustiveness(outerEnum, [
			{ pattern: PVariant(["Wrap"], [PVariant(["Bogus"], [], [], s)], [], s), guard: null, body: EInt("1", SNone, s), span: s },
			{ pattern: PVariant(["Wrap"], [PWildcard(s)], [], s), guard: null, body: EInt("2", SNone, s), span: s }
		], s, triBadVar, prog);
		assertTrue(countErrors(triBadVar, TEUnknownVariant) == 1, "nested variant neg: nested unknown variant Bogus must report TEUnknownVariant");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testNamedRecordDeclOrder();
		testAnonymousCanonicalization();
		testRecordRowSubtractionAndMerge();
		testHostBoundaryRejectsAnonAndProjection();
		testRowSubPreservesOriginAcrossHost();
		testEnumDeclOrderAndMatchExhaustiveness();
		testNaturalEqDegradation();
		testDuplicateMissingAndCycle();
		testCrossModuleFieldVisibility();
		testInvalidRowSubtraction();
		testRecordMergeOverrideAndSubEdgeCases();
		testCrossModuleRowOpsVisibility();
		testAliasRecursiveRecordCycle();
		testHostNestedGenericAndReturn();
		testOriginPropagationIfMatch();
		testVariantPayloadArityAndType();
		testTypeParamEqBound();
		testUnreachableMatchArms();
		testNestedVariantExhaustiveness();
		testRecordSoundnessRegressions();
		Console.log("TyperRecordsAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperRecordsAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperRecordsAssertTest failures");
		Test.ok(passed > 0, "TyperRecordsAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

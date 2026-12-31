package beep;

import std.Console;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;
import beep.TyperNumerics;
import std.Test;

/**
 * Pure Boring assertion suite for TyperNumerics (WU-14):
 *  - v1 mixed Float32/Float policy with single .toF32() narrowing writeback
 *  - exact FloatRole tags mirroring bir.IrTypes.FloatRole
 *  - std.math.* / Math.* -> CORE-MATH (<= 0.5 ULP), Math.fast.* -> fdlibm (<= 2 ULP),
 *    Math.native.* -> platform libm (<= 1 ULP)
 *  - FMA contraction ban (fma, Math.fma, Math.fast.fma, std.math.mulAdd)
 *  - conflicting numeric literal suffix rejection
 *  - implicit Float -> Float32 narrowing rejection
 *  - lossy implicit UInt32 -> Int sign-truncation rejection
 *  - canonical Float hash/eq marker (P-23) for Map/Set keys
 *  - Dart @host ABI pinning for Int64/UInt64 -> fixnum.Int64
 */
class TyperNumericsAssertTest {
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

	static function tyNamed(name:String, file:String):TypeExpr {
		return TyNamed([name], [], sp(file));
	}

	static function tyGen(name:String, args:Array<TypeExpr>, file:String):TypeExpr {
		return TyNamed([name], args, sp(file));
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

	static function checkSingleMod(decls:Array<TopDecl>, file:String):Result<TypedProgram, Array<BeepTypeError>> {
		var symRes = TyperSymbols.build([makeMod(["app", "num"], decls, file)]);
		return switch (symRes) {
			case Err(_):
				Err([{ kind: TEUnknownType, message: "symbol table failed", span: sp(file) }]);
			case Ok(syms):
				Typer.typeCheck(syms);
		};
	}

	static function hasErrorKind(errs:Array<BeepTypeError>, kind:BeepTypeErrorKind):Bool {
		var i = 0;
		while (i < errs.length) {
			if (errs[i].kind == kind) return true;
			i = i + 1;
		}
		return false;
	}

	static function hasFloatRole(prog:TypedProgram, role:FloatRole):Bool {
		var i = 0;
		while (i < prog.floatRoles.length) {
			if (prog.floatRoles[i].role == role) return true;
			i = i + 1;
		}
		return false;
	}

	static function findMathCall(prog:TypedProgram, modPath:String, fnName:String):Null<MathCallEntry> {
		var i = 0;
		while (i < prog.mathCalls.length) {
			var mc = prog.mathCalls[i];
			if (mc.modulePath == modPath && mc.fnName == fnName) return mc;
			i = i + 1;
		}
		return null;
	}

	static function testPolicyDefaultsAndRoleNames():Void {
		var pol = TyperNumerics.defaultPolicy();
		assertTrue(pol.mode == "v1 mixed", "defaultPolicy mode is v1 mixed");
		assertTrue(!pol.allowFmaContraction, "defaultPolicy forbids FMA contraction");
		assertTrue(pol.defaultMathTier == MTCoreMath, "defaultPolicy default math tier is CORE-MATH");
		assertTrue(pol.dartInt64Abi == "fixnum.Int64", "defaultPolicy Dart Int64 ABI is fixnum.Int64");
		assertTrue(pol.floatKeyPolicyId == "P-23", "defaultPolicy float key policy is P-23");

		assertTrue(TyperNumerics.floatRoleName(FRNone) == "FRNone", "role FRNone");
		assertTrue(TyperNumerics.floatRoleName(FRValue) == "FRValue", "role FRValue");
		assertTrue(TyperNumerics.floatRoleName(FRAccumulator) == "FRAccumulator", "role FRAccumulator");
		assertTrue(TyperNumerics.floatRoleName(FRBits) == "FRBits", "role FRBits");
		assertTrue(TyperNumerics.floatRoleName(FRWire) == "FRWire", "role FRWire");
		assertTrue(TyperNumerics.floatRoleName(FRNumericHelper) == "FRNumericHelper", "role FRNumericHelper");
		assertTrue(TyperNumerics.floatRoleName(FRIntToFloat) == "FRIntToFloat", "role FRIntToFloat");
	}

	static function testV1MixedAccumulateAndWriteback():Void {
		var f = "mixed.beep";
		var fn = makeFn(
			"mix",
			[param("a", tyNamed("Float32", f), f), param("b", tyNamed("Float32", f), f)],
			tyNamed("Float32", f),
			FBlock([
				SVar("acc", tyNamed("Float", f), ECall(EField(EIdent("a", sp(f)), "toF64", sp(f)), [], [], sp(f)), sp(f)),
				SAssign(
					EIdent("acc", sp(f)),
					AEq,
					EBinary(OpAdd, EIdent("acc", sp(f)), ECall(EField(EIdent("b", sp(f)), "toF64", sp(f)), [], [], sp(f)), sp(f)),
					sp(f)
				),
				SReturn(ECall(EField(EIdent("acc", sp(f)), "toF32", sp(f)), [], [], sp(f)), sp(f))
			]),
			[],
			f
		);
		switch (checkSingleMod([fn], f)) {
			case Ok(prog):
				assertTrue(true, "v1 mixed f32 -> f64 -> .toF32() passes");
				assertTrue(hasFloatRole(prog, FRAccumulator), "v1 mixed records FRAccumulator role");
				assertTrue(hasFloatRole(prog, FRValue), "v1 mixed records FRValue role");
			case Err(errs):
				assertTrue(false, "v1 mixed expected Ok, got " + Typer.formatError(errs[0]));
		}
	}

	static function testIntToFloatAndToBits():Void {
		var f = "conv.beep";
		var fn = makeFn(
			"conv",
			[param("i", tyNamed("Int", f), f), param("x", tyNamed("Float32", f), f), param("y", tyNamed("Float", f), f)],
			tyNamed("UInt64", f),
			FBlock([
				SLet(PIdent("a", sp(f)), tyNamed("Float32", f), ECall(EField(EIdent("i", sp(f)), "toF32", sp(f)), [], [], sp(f)), null, sp(f)),
				SLet(PIdent("b", sp(f)), tyNamed("Float", f), ECall(EField(EIdent("i", sp(f)), "toF64", sp(f)), [], [], sp(f)), null, sp(f)),
				SLet(PIdent("xb", sp(f)), tyNamed("UInt32", f), ECall(EField(EIdent("x", sp(f)), "toBits", sp(f)), [], [], sp(f)), null, sp(f)),
				SReturn(ECall(EField(EIdent("y", sp(f)), "toBits", sp(f)), [], [], sp(f)), sp(f))
			]),
			[],
			f
		);
		switch (checkSingleMod([fn], f)) {
			case Ok(prog):
				assertTrue(true, "toF32/toF64/toBits conversions pass");
				assertTrue(hasFloatRole(prog, FRIntToFloat), "Int->Float records FRIntToFloat");
				assertTrue(hasFloatRole(prog, FRBits), "toBits records FRBits");
			case Err(errs):
				assertTrue(false, "conv expected Ok, got " + Typer.formatError(errs[0]));
		}
	}

	static function testMathTiers():Void {
		var f = "math_tiers.beep";
		var stdSin = ECall(EField(EField(EIdent("std", sp(f)), "math", sp(f)), "sin", sp(f)), [], [arg(EFloat("1.0", SF64, sp(f)), f)], sp(f));
		var fastSin = ECall(EField(EField(EIdent("Math", sp(f)), "fast", sp(f)), "sin", sp(f)), [], [arg(EFloat("1.0", SF64, sp(f)), f)], sp(f));
		var nativeSin = ECall(EField(EField(EIdent("Math", sp(f)), "native", sp(f)), "sin", sp(f)), [], [arg(EFloat("1.0", SF64, sp(f)), f)], sp(f));
		var mathCos = ECall(EField(EIdent("Math", sp(f)), "cos", sp(f)), [], [arg(EFloat("0.5", SF64, sp(f)), f)], sp(f));
		var mathAtan2 = ECall(EField(EIdent("Math", sp(f)), "atan2", sp(f)), [], [arg(EFloat("1.0", SF64, sp(f)), f), arg(EFloat("2.0", SF64, sp(f)), f)], sp(f));
		var fn = makeFn(
			"tiers",
			[],
			tyNamed("Float", f),
			FBlock([
				SLet(PIdent("a", sp(f)), tyNamed("Float", f), stdSin, null, sp(f)),
				SLet(PIdent("b", sp(f)), tyNamed("Float", f), fastSin, null, sp(f)),
				SLet(PIdent("c", sp(f)), tyNamed("Float", f), nativeSin, null, sp(f)),
				SLet(PIdent("d", sp(f)), tyNamed("Float", f), mathCos, null, sp(f)),
				SReturn(mathAtan2, sp(f))
			]),
			[],
			f
		);
		switch (checkSingleMod([fn], f)) {
			case Ok(prog):
				var mcStd = findMathCall(prog, "std.math", "sin");
				var mcFast = findMathCall(prog, "Math.fast", "sin");
				var mcNative = findMathCall(prog, "Math.native", "sin");
				var mcCos = findMathCall(prog, "Math", "cos");
				var mcAtan2 = findMathCall(prog, "Math", "atan2");
				assertTrue(mcStd != null && mcStd.tier == MTCoreMath && mcStd.maxUlpLabel == "<= 0.5 ULP", "std.math.sin resolves to CORE-MATH <= 0.5 ULP");
				assertTrue(mcFast != null && mcFast.tier == MTFastFdlibm && mcFast.maxUlpLabel == "<= 2 ULP", "Math.fast.sin resolves to fdlibm <= 2 ULP");
				assertTrue(mcNative != null && mcNative.tier == MTNativeLibm && mcNative.maxUlpLabel == "<= 1 ULP", "Math.native.sin resolves to libm <= 1 ULP");
				assertTrue(mcCos != null && mcCos.tier == MTCoreMath, "Math.cos defaults to CORE-MATH");
				assertTrue(mcAtan2 != null && mcAtan2.tier == MTCoreMath, "Math.atan2 defaults to CORE-MATH");
			case Err(errs):
				assertTrue(false, "math tiers expected Ok, got " + Typer.formatError(errs[0]));
		}
	}

	static function testForbiddenFma():Void {
		var f = "fma.beep";
		var cases:Array<Expr> = [
			ECall(EIdent("fma", sp(f)), [], [arg(EFloat("1.0", SF64, sp(f)), f), arg(EFloat("2.0", SF64, sp(f)), f), arg(EFloat("3.0", SF64, sp(f)), f)], sp(f)),
			ECall(EField(EIdent("Math", sp(f)), "fma", sp(f)), [], [arg(EFloat("1.0", SF64, sp(f)), f), arg(EFloat("2.0", SF64, sp(f)), f), arg(EFloat("3.0", SF64, sp(f)), f)], sp(f)),
			ECall(EField(EField(EIdent("Math", sp(f)), "fast", sp(f)), "fma", sp(f)), [], [arg(EFloat("1.0", SF64, sp(f)), f), arg(EFloat("2.0", SF64, sp(f)), f), arg(EFloat("3.0", SF64, sp(f)), f)], sp(f)),
			ECall(EField(EField(EIdent("std", sp(f)), "math", sp(f)), "mulAdd", sp(f)), [], [arg(EFloat("1.0", SF64, sp(f)), f), arg(EFloat("2.0", SF64, sp(f)), f), arg(EFloat("3.0", SF64, sp(f)), f)], sp(f))
		];
		var i = 0;
		while (i < cases.length) {
			var fn = makeFn("bad_fma_" + i, [], tyNamed("Float", f), FExpr(cases[i]), [], f);
			switch (checkSingleMod([fn], f)) {
				case Ok(_):
					assertTrue(false, "FMA case " + i + " should be rejected");
				case Err(errs):
					assertTrue(hasErrorKind(errs, TEForbiddenFma), "FMA case " + i + " yields TEForbiddenFma");
			}
			i = i + 1;
		}
	}

	static function testConflictingNumericSuffixes():Void {
		var f = "suffix.beep";
		var cases:Array<{ label:String, ty:String, expr:Expr }> = [
			{ label: "10f32 -> Int64", ty: "Int64", expr: EInt("10", SF32, sp(f)) },
			{ label: "10i64 -> Int", ty: "Int", expr: EInt("10", SI64, sp(f)) },
			{ label: "10u64 -> Int64", ty: "Int64", expr: EInt("10", SU64, sp(f)) },
			{ label: "1.5f64 -> Float32", ty: "Float32", expr: EFloat("1.5", SF64, sp(f)) },
			{ label: "10d -> Float", ty: "Float", expr: EInt("10", SDecimal, sp(f)) }
		];
		var i = 0;
		while (i < cases.length) {
			var c = cases[i];
			var fn = makeFn("bad_suffix_" + i, [], tyNamed(c.ty, f), FExpr(c.expr), [], f);
			switch (checkSingleMod([fn], f)) {
				case Ok(_):
					assertTrue(false, c.label + " should be rejected");
				case Err(errs):
					assertTrue(hasErrorKind(errs, TEConflictingNumericSuffix), c.label + " yields TEConflictingNumericSuffix");
			}
			i = i + 1;
		}
	}

	static function testMatchingNumericSuffixes():Void {
		var f = "suffix_ok.beep";
		var fn = makeFn(
			"ok_suffixes",
			[],
			tyNamed("Unit", f),
			FBlock([
				SLet(PIdent("a", sp(f)), tyNamed("Int64", f), EInt("10", SI64, sp(f)), null, sp(f)),
				SLet(PIdent("b", sp(f)), tyNamed("UInt64", f), EInt("20", SU64, sp(f)), null, sp(f)),
				SLet(PIdent("c", sp(f)), tyNamed("Float32", f), EFloat("1.5", SF32, sp(f)), null, sp(f)),
				SLet(PIdent("d", sp(f)), tyNamed("Float", f), EFloat("2.5", SF64, sp(f)), null, sp(f)),
				SLet(PIdent("e", sp(f)), tyNamed("Decimal", f), EFloat("3.25", SDecimal, sp(f)), null, sp(f))
			]),
			[],
			f
		);
		switch (checkSingleMod([fn], f)) {
			case Ok(_):
				assertTrue(true, "matching numeric suffixes pass");
			case Err(errs):
				assertTrue(false, "matching suffixes expected Ok, got " + Typer.formatError(errs[0]));
		}
	}

	static function testImplicitNarrowingRejections():Void {
		var f = "narrow.beep";
		var fnFloat = makeFn(
			"bad_f64_to_f32",
			[param("x", tyNamed("Float", f), f)],
			tyNamed("Float32", f),
			FExpr(EIdent("x", sp(f))),
			[],
			f
		);
		switch (checkSingleMod([fnFloat], f)) {
			case Ok(_):
				assertTrue(false, "implicit Float -> Float32 should be rejected");
			case Err(errs):
				assertTrue(hasErrorKind(errs, TEImplicitFloatNarrowing), "implicit Float -> Float32 yields TEImplicitFloatNarrowing");
		}

		var fnUInt = makeFn(
			"bad_u32_to_i32",
			[param("u", tyNamed("UInt32", f), f)],
			tyNamed("Int", f),
			FExpr(EIdent("u", sp(f))),
			[],
			f
		);
		switch (checkSingleMod([fnUInt], f)) {
			case Ok(_):
				assertTrue(false, "implicit UInt32 -> Int should be rejected");
			case Err(errs):
				assertTrue(hasErrorKind(errs, TELossyIntNarrowing), "implicit UInt32 -> Int yields TELossyIntNarrowing");
		}
	}

	static function testCanonicalFloatKeysAndHostInt64Abi():Void {
		var f = "keys_abi.beep";
		var fnKeys = makeFn(
			"keys",
			[
				param("m1", tyGen("Map", [tyNamed("Float", f), tyNamed("String", f)], f), f),
				param("s1", tyGen("Set", [tyNamed("Float32", f)], f), f)
			],
			tyNamed("Unit", f),
			FBlock([
				SLet(
					PIdent("m2", sp(f)),
					null,
					EMap([{ key: EFloat("0.0", SF64, sp(f)), value: EInt("1", SNone, sp(f)) }], sp(f)),
					null,
					sp(f)
				)
			]),
			[],
			f
		);
		var fnHost = makeFn(
			"seek64",
			[param("off", tyNamed("Int64", f), f)],
			tyNamed("UInt64", f),
			FExpr(EInt("0", SU64, sp(f))),
			[attr("host", f)],
			f
		);
		switch (checkSingleMod([fnKeys, fnHost], f)) {
			case Ok(prog):
				assertTrue(prog.canonicalFloatKeys.length == 3, "canonical float key markers emitted for Map<Float>, Set<Float32>, and EMap literal");
				if (prog.canonicalFloatKeys.length >= 3) {
					var k0 = prog.canonicalFloatKeys[0];
					assertTrue(k0.normalizeNegZero && k0.canonicalQuietNan && k0.policyId == "P-23", "canonical float key uses P-23 normalization");
				}
				assertTrue(prog.hostInt64Abis.length == 2, "host fn Int64 param + UInt64 return recorded");
				if (prog.hostInt64Abis.length == 2) {
					assertTrue(prog.hostInt64Abis[0].dartAbi == "fixnum.Int64" && prog.hostInt64Abis[1].dartAbi == "fixnum.Int64", "Dart host ABI pinned to fixnum.Int64");
				}
			case Err(errs):
				assertTrue(false, "keys_abi expected Ok, got " + Typer.formatError(errs[0]));
		}
	}

	static function hasHostAbi(prog:TypedProgram, fnName:String, role:String):Bool {
		var i = 0;
		while (i < prog.hostInt64Abis.length) {
			var e = prog.hostInt64Abis[i];
			if (e.fnName == fnName && e.role == role && e.dartAbi == "fixnum.Int64") return true;
			i = i + 1;
		}
		return false;
	}

	static function testNestedHostInt64Abis():Void {
		var f = "nested_abi.beep";
		var recOffsetBox:TopDecl = DRecord({
			vis: VPublic,
			attrs: [],
			name: "OffsetBox",
			typeParams: [],
			fields: [{
				vis: VPublic,
				attrs: [],
				name: "off",
				ty: tyNamed("Int64", f),
				defaultExpr: null,
				declOrder: 0,
				span: sp(f)
			}],
			methods: [],
			span: sp(f)
		});
		var fnArr64 = makeFn(
			"takeArr64",
			[param("xs", tyGen("Array", [tyNamed("Int64", f)], f), f)],
			tyNamed("Unit", f),
			FExpr(EUnit(sp(f))),
			[attr("host", f)],
			f
		);
		var fnExtTuple:TopDecl = DExtern({
			vis: VPublic,
			attrs: [],
			inner: makeFn(
				"extTuple64",
				[param("pair", TyTuple([tyNamed("Int64", f), tyNamed("String", f)], sp(f)), f)],
				tyNamed("Unit", f),
				FExpr(EUnit(sp(f))),
				[],
				f
			),
			span: sp(f)
		});
		var fnRec64 = makeFn(
			"takeBox",
			[param("box", tyNamed("OffsetBox", f), f)],
			tyNamed("Unit", f),
			FExpr(EUnit(sp(f))),
			[attr("host", f)],
			f
		);
		var fnArrInt = makeFn(
			"takeArrInt",
			[param("ys", tyGen("Array", [tyNamed("Int", f)], f), f)],
			tyNamed("Unit", f),
			FExpr(EUnit(sp(f))),
			[attr("host", f)],
			f
		);
		var fnForwardBox = makeFn(
			"forwardBox",
			[param("b", tyNamed("LaterBox", f), f)],
			tyNamed("Unit", f),
			FExpr(EUnit(sp(f))),
			[attr("host", f)],
			f
		);
		var recLaterBox:TopDecl = DRecord({
			vis: VPublic,
			attrs: [],
			name: "LaterBox",
			typeParams: [],
			fields: [{
				vis: VPublic,
				attrs: [],
				name: "id",
				ty: tyNamed("Int64", f),
				defaultExpr: null,
				declOrder: 0,
				span: sp(f)
			}],
			methods: [],
			span: sp(f)
		});
		switch (checkSingleMod([fnForwardBox, recLaterBox, recOffsetBox, fnArr64, fnExtTuple, fnRec64, fnArrInt], f)) {
			case Ok(prog):
				assertTrue(hasHostAbi(prog, "forwardBox", "param:b"), "forward-referenced record LaterBox containing Int64 records fixnum.Int64");
				assertTrue(hasHostAbi(prog, "takeArr64", "param:xs"), "nested Array<Int64> records fixnum.Int64");
				assertTrue(hasHostAbi(prog, "extTuple64", "param:pair"), "DExtern (Int64, String) records fixnum.Int64");
				assertTrue(hasHostAbi(prog, "takeBox", "param:box"), "nominal record containing Int64 records fixnum.Int64");
				assertTrue(!hasHostAbi(prog, "takeArrInt", "param:ys"), "Array<Int> does not falsely record fixnum.Int64");
				assertTrue(prog.hostInt64Abis.length == 4, "exactly 4 nested host Int64 ABI entries recorded");
			case Err(errs):
				assertTrue(false, "nested_abi expected Ok, got " + Typer.formatError(errs[0]));
		}

		// Anonymous records are rejected at @host boundaries by TyperRecords.checkHostBoundaryType;
		// verify recordHostInt64Abis directly traverses BTRecord fields ({ off: UInt64 }).
		var anonOut:Array<HostInt64AbiEntry> = [];
		var anonScheme:FnScheme = {
			moduleName: "app.num",
			name: "anonOff",
			typeParams: [],
			params: [{
				name: "r",
				ty: BTRecord([{ name: "off", ty: BTUInt64, declOrder: 0 }]),
				isInout: false,
				isMut: false,
				span: sp(f)
			}],
			retType: BTUnit,
			isFlow: false,
			isHostBoundary: true,
			span: sp(f)
		};
		TyperNumerics.recordHostInt64Abis(anonScheme, new HashMap<Int, BeepType>(), anonOut, null);
		assertTrue(anonOut.length == 1 && anonOut[0].dartAbi == "fixnum.Int64" && anonOut[0].role == "param:r", "recordHostInt64Abis traverses { off: UInt64 }");
	}

	static function testDeepNestedInt64AndDeferredBTVar():Void {
		var f = "deep_abi.beep";
		var deepTy:TypeExpr = tyNamed("Int64", f);
		var d = 0;
		while (d < 20) {
			deepTy = tyGen("Option", [deepTy], f);
			d = d + 1;
		}
		var fnDeep = makeFn(
			"takeDeep64",
			[param("opt", deepTy, f)],
			tyNamed("Unit", f),
			FExpr(EUnit(sp(f))),
			[attr("host", f)],
			f
		);
		switch (checkSingleMod([fnDeep], f)) {
			case Ok(prog):
				assertTrue(hasHostAbi(prog, "takeDeep64", "param:opt"), "deeply nested Option<...<Int64>...> (depth > 16) pins fixnum.Int64");
			case Err(errs):
				assertTrue(false, "deep_abi expected Ok, got " + Typer.formatError(errs[0]));
		}

		// Verify containsInt64OrUInt64 returns conservative true on depth > 16
		var deepBt:BeepType = BTInt;
		var bd = 0;
		while (bd < 20) {
			deepBt = BTNamed("std", "Option", [deepBt]);
			bd = bd + 1;
		}
		assertTrue(
			TyperNumerics.containsInt64OrUInt64(deepBt, new HashMap<Int, BeepType>(), null, new HashMap<String, Bool>(), 0),
			"containsInt64OrUInt64 returns conservative true when depth > 16"
		);

		// Verify checkConversionMethod defers unresolved BTVar without emitting TEInvalidOperator
		var convErrs:Array<BeepTypeError> = [];
		var convRoles:Array<FloatRoleEntry> = [];
		var convRet = TyperNumerics.checkConversionMethod(
			"toF32",
			BTVar(42),
			0,
			new HashMap<Int, BeepType>(),
			sp(f),
			convErrs,
			convRoles
		);
		assertTrue(convRet == null && convErrs.length == 0, "checkConversionMethod defers BTVar receiver without premature error");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;

		testPolicyDefaultsAndRoleNames();
		testV1MixedAccumulateAndWriteback();
		testIntToFloatAndToBits();
		testMathTiers();
		testForbiddenFma();
		testConflictingNumericSuffixes();
		testMatchingNumericSuffixes();
		testImplicitNarrowingRejections();
		testCanonicalFloatKeysAndHostInt64Abi();
		testNestedHostInt64Abis();
		testDeepNestedInt64AndDeferredBTVar();

		Console.log("TyperNumericsAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperNumericsAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperNumericsAssertTest failures");
		Test.ok(passed > 0, "TyperNumericsAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

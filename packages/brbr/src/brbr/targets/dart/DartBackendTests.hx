package brbr.targets.dart;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.policy.LoweredValue.Lowered;
import brbr.policy.LoweredValue.Presence;

/**
 * Comprehensive unit + E2E emission test suite for `brbr.targets.dart`
 * covering types, declarations, expressions, coercions, 32-bit shifts,
 * null-safety, enums/patterns, string interpolation/escaping, stdlib
 * lowerings, cross-module imports, and `-D float-precision=f32` rejection.
 */
class DartBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		testTypes();
		testCoerce();
		testComparisons();
		testRejectsF32();
		testClassAndLoopsEmission();
		testArithmeticAndShiftsEmission();
		testStringInterpolationAndEscaping();
		testNullSafetyAndEmptyArrays();
		testEnumAndSwitchEmission();
		testStdResultEmission();
		testStdlibLowerings();
		testCrossModuleImports();
		testPackageDependencies();
		testSortedTableRuntimeAndBuilders();
		testBooleanComparisonUsesTernary();
		testMathMinMaxFloatToDouble();
		testStdIsOfTypeAndTypeEnumBuiltins();
		testResultEnumIndexAndInterfaceMemberNames();
		testDartTestBinding();
		testNominalTypedefsEmission();
		testArrayMethodsLowering();
		testForInIteratorAndFloatDotAndEnumKeywords();
		testBirMetaColonlessAllowAndExternImportSkip();
		testPropertyAccessorsAndVirtualStdlibLowering();
		testSortedTableQualifiedStaticCompare();
		testTestFailAndNullableGuardsAndComprehensions();
		testValueTypeCollidingRepFieldAndNestedCtorBlock();

		HostIo.printLine("DartBackendTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "DartBackendTests failed: " + Std.string(failed);
			#end
		}
	}

	static function assert(cond:Bool, label:String):Void {
		if (cond) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			HostIo.printLine("FAIL: " + label);
		}
	}

	static function contains(haystack:String, needle:String):Bool {
		return haystack.indexOf(needle) >= 0;
	}

	static function span(fileIdx:Int, line:Int):IrSpan {
		return {
			fileIdx: fileIdx,
			start: line * 10,
			end: line * 10 + 5,
			line: line,
			col: 1
		};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, line:Int = 1):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: span(0, line),
			floatRole: FRNone,
			useMode: UMRead
		};
	}

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = false):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: span(0, 1)
		};
	}

	static function mkCtx(outDir:String = "out"):CompileContext {
		return new CompileContext({
			targetName: "dart",
			outDir: outDir,
			sourceRoots: []
		});
	}

	static function mkMod(name:String, decls:Array<bir.IrAst.IrTypeDecl>):IrModule {
		return {
			name: name,
			fileIdx: 0,
			filePath: "src/" + name.split(".").join("/") + ".hx",
			imports: [],
			decls: decls,
			dataTables: [],
			span: span(0, 1)
		};
	}

	static function mkProgram(modules:Array<IrModule>):IrProgram {
		return {
			formatVersion: 1,
			modules: modules,
			mainModule: null,
			mainType: null
		};
	}

	static function mkEmptyView(modules:Array<IrModule>):IrView {
		return new IrView(mkProgram(modules));
	}

	static function testTypes():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.Main", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);

		assert(types.of(TVoid) == "void", "TVoid -> void");
		assert(types.of(TBool) == "bool", "TBool -> bool");
		assert(types.of(TInt(32)) == "int", "TInt(32) -> int");
		assert(types.of(TFloat(FRNone)) == "double", "TFloat(64) -> double");
		assert(types.of(TString) == "String", "TString -> String");
		assert(types.of(TNull(TInt(32))) == "int?", "TNull(Int) -> int?");
		assert(types.of(TClass("Array", [TString])) == "List<String>", "Array<String> -> List<String>");
		assert(types.of(TClass("haxe.io.Bytes", [])) == "Uint8List", "Bytes -> Uint8List");
		assert(imports.usesTypedData(), "Bytes sets typed_data import");
		assert(types.of(TClass("haxe.Exception", [])) == "runtime.BoringException", "haxe.Exception -> runtime.BoringException");
		assert(types.of(TEnum("std.Result.Result", [TInt(32), TString])) == "runtime.BoringResult<int, String>", "std.Result -> BoringResult");
		assert(types.emptyArrayLiteral(TInt(32)) == "<int>[]", "emptyArrayLiteral(Int) -> <int>[]");
		assert(types.emptyArrayLiteral(null) == "<Object?>[]", "emptyArrayLiteral(null) -> <Object?>[]");
		assert(DartImports.snakeCase("MyWidget") == "my_widget", "snakeCase MyWidget");
		assert(DartImports.libraryPathOf("pkg.MyWidget") == "pkg/my_widget.dart", "libraryPathOf pkg.MyWidget");
	}

	static function mkLowered(text:String, presence:Presence):Lowered {
		return {
			text: text,
			storage: null,
			presence: presence,
			errorDomain: null,
			unit: null,
			origin: null,
			span: span(0, 1)
		};
	}

	static function testCoerce():Void {
		var ctx = mkCtx();
		var coerce = new DartCoerce(ctx);

		var bare = mkLowered("x", MaybeAbsent);
		var nonBare = mkLowered("a + b", MaybeAbsent);
		var alreadyUnwrapped = mkLowered("x!", MaybeAbsent);

		assert(coerce.coerce(bare, {type: TString, role: Argument("f"), admitsAbsence: false, errorSlot: null}) == "x!", "Argument bare unwrap");
		assert(coerce.coerce(nonBare, {type: TString, role: Argument("f"), admitsAbsence: false, errorSlot: null}) == "(a + b)!", "Argument expr paren unwrap");
		assert(coerce.coerce(bare, {type: TNull(TString), role: Argument("f"), admitsAbsence: true, errorSlot: null}) == "x", "Argument nullable no unwrap");
		assert(coerce.coerce(alreadyUnwrapped, {type: TString, role: Assignment("y"), admitsAbsence: false, errorSlot: null}) == "x!", "Assignment avoids double !");
		assert(coerce.coerce(bare, {type: TString, role: Receiver("len"), admitsAbsence: false, errorSlot: null}) == "x!", "Receiver bare unwrap");
		assert(coerce.coerce(nonBare, {type: TInt(32), role: ArithmeticOperand, admitsAbsence: false, errorSlot: null}) == "(a + b)!", "ArithmeticOperand paren unwrap");
		assert(coerce.events.length > 0, "DartCoerce records events");
		assert(DartCoerce.isBareLocal("foo_1"), "isBareLocal foo_1");
		assert(!DartCoerce.isBareLocal("a.b"), "isBareLocal rejects a.b");
	}

	static function testComparisons():Void {
		var view = mkEmptyView([]);
		var cls:IrClassDecl = {
			typeId: 1,
			fullName: "demo.Pair",
			pack: ["demo"],
			name: "Pair",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRDataClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "a",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TInt(32),
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: span(0, 1)
				}
			],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};
		assert(DartType.canEmitDataClassComparator(cls, view), "canEmitDataClassComparator returns true");
	}

	static function testRejectsF32():Void {
		var ctx = mkCtx();
		ctx.defines.push({key: "float-precision", value: "f32"});
		assert(!DartType.checkFloatPrecision(ctx), "checkFloatPrecision rejects f32");
		assert(ctx.hasErrors(), "f32 records compile error");

		var ctx2 = mkCtx();
		ctx2.defines.push({key: "float-precision", value: "f32"});
		var sink = new EmitSink();
		var view = mkEmptyView([]);
		DartCompiler.emit(view, ctx2, sink);
		assert(ctx2.hasErrors(), "DartCompiler.emit rejects f32");
		assert(sink.count() == 0, "DartCompiler emits no files on f32 error");
	}

	static function testClassAndLoopsEmission():Void {
		var intTy = TInt(32);
		var nVar = mkVar(1, "n", intTy);
		var iVar = mkVar(2, "i", intTy, true);
		var accVar = mkVar(3, "acc", intTy, true);

		var loopBody = mkExpr(
			EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(accVar), intTy), mkExpr(ELocal(iVar), intTy)),
			intTy
		);
		var rangeFor = mkExpr(
			ERangeFor(iVar, mkExpr(EConst(ICInt(0)), intTy), mkExpr(ELocal(nVar), intTy), loopBody),
			TVoid
		);

		var body = mkExpr(
			EBlock([
				mkExpr(EVar(accVar, mkExpr(EConst(ICInt(0)), intTy)), intTy),
				rangeFor,
				mkExpr(EReturn(mkExpr(ELocal(accVar), intTy)), intTy)
			]),
			intTy
		);

		var sumMethod:IrField = {
			name: "sumTo",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "n", ty: intTy, isOptional: false}], intTy),
			kind: IFKMethod({args: [nVar], retTy: intTy, body: body, span: span(0, 1)}),
			init: null,
			declOrder: 0,
			span: span(0, 1)
		};

		var cls:IrClassDecl = {
			typeId: 10,
			fullName: "demo.MathUtil",
			pack: ["demo"],
			name: "MathUtil",
			meta: [],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [sumMethod],
			declOrder: 0,
			span: span(0, 1)
		};

		var mod = mkMod("demo.MathUtil", [IDClass(cls)]);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		var view = new IrView(mkProgram([mod]));
		DartCompiler.emit(view, ctx, sink);

		assert(!ctx.hasErrors(), "ClassAndLoops emits with zero errors");
		var emitted = sink.get("lib/demo/math_util.dart");
		assert(emitted != null, "emits lib/demo/math_util.dart");
		if (emitted != null) {
			var okSig = contains(emitted, "int sumTo(int n)");
			var okFor = contains(emitted, "for (var i = 0; i < n; i++)");
			if (!okSig || !okFor) {
				HostIo.printLine("EMITTED:\n" + emitted);
			}
			assert(okSig, "emits sumTo signature");
			assert(okFor, "emits ERangeFor");
			assert(contains(emitted, ".toSigned(32)"), "emits 32-bit int add wrap");
			assert(contains(emitted, "return acc;"), "emits return acc");
		}
	}

	static function testArithmeticAndShiftsEmission():Void {
		var intTy = TInt(32);
		var fltTy = TFloat(FRNone);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Ops", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var a = mkExpr(ELocal(mkVar(1, "a", intTy)), intTy);
		var b = mkExpr(ELocal(mkVar(2, "b", intTy)), intTy);
		var c = mkExpr(ELocal(mkVar(3, "c", intTy)), intTy);

		var shl = expr.rawExpression(mkExpr(EBinOp(BOShl, a, b), intTy));
		assert(shl == "(a << b).toSigned(32)", "BOShl -> (a << b).toSigned(32), got: " + shl);

		var ushr = expr.rawExpression(mkExpr(EBinOp(BOUShr, a, b), intTy));
		assert(ushr == "(a.toUnsigned(32) >> b).toSigned(32)", "BOUShr -> (a.toUnsigned(32) >> b).toSigned(32), got: " + ushr);

		var shr = expr.rawExpression(mkExpr(EBinOp(BOShr, a, b), intTy));
		assert(shr == "(a >> b)", "BOShr -> (a >> b), got: " + shr);

		var mod = expr.rawExpression(mkExpr(EBinOp(BOMod, a, b), intTy));
		assert(mod == "(a).remainder(b)", "BOMod int -> (a).remainder(b), got: " + mod);

		var div = expr.rawExpression(mkExpr(EBinOp(BODiv, a, b), fltTy));
		assert(div == "a.toDouble() / b.toDouble()", "BODiv int -> toDouble() / toDouble(), got: " + div);

		var mul = expr.rawExpression(mkExpr(EBinOp(BOMul, a, b), intTy));
		assert(mul == "(a * b).toSigned(32)", "BOMul int -> (a * b).toSigned(32), got: " + mul);

		var sub = expr.rawExpression(mkExpr(EBinOp(BOSub, a, c), intTy));
		assert(sub == "(a - c).toSigned(32)", "BOSub int -> (a - c).toSigned(32), got: " + sub);

		var sa = mkExpr(ELocal(mkVar(4, "sa", TString)), TString);
		var sb = mkExpr(ELocal(mkVar(5, "sb", TString)), TString);
		var slt = expr.rawExpression(mkExpr(EBinOp(BOLt, sa, sb), TBool));
		assert(slt == "sa.compareTo(sb) < 0", "String BOLt -> compareTo < 0, got: " + slt);
	}

	static function testStringInterpolationAndEscaping():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.Str", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		assert(DartExpr.escapeDartString("it's $1\n") == "it\\'s \\$1\\n", "escapeDartString handles quote, dollar, newline");
		assert(DartExpr.escapeInterpolation("say \"hi\" $x\t") == "say \\\"hi\\\" \\$x\\t", "escapeInterpolation handles dquote, dollar, tab");

		var nameVar = mkExpr(ELocal(mkVar(1, "name", TString)), TString);
		var hello = mkExpr(EConst(ICString("hello ")), TString);
		var interp = expr.rawExpression(mkExpr(EBinOp(BOAdd, hello, nameVar), TString));
		assert(interp == "\"hello ${name}\"", "string add -> interpolation, got: " + interp);
	}

	static function testNullSafetyAndEmptyArrays():Void {
		var intTy = TInt(32);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Nulls", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var optArr = mkExpr(EArrayDecl([]), TClass("Array", [TString]));
		assert(expr.rawExpression(optArr) == "<String>[]", "empty string array literal typed <String>[]");

		var optInt = mkExpr(ELocal(mkVar(1, "opt", TNull(intTy))), TNull(intTy));
		var call = expr.rawExpression(mkExpr(ECall(mkExpr(ELocal(mkVar(2, "take", TFn([{name: "v", ty: intTy, isOptional: false}], TVoid))), TFn([], TVoid)), [optInt]), TVoid));
		assert(call == "take(opt!)", "nullable arg gets postfix !, got: " + call);
	}

	static function testEnumAndSwitchEmission():Void {
		var colorEnum:IrEnumDecl = {
			typeId: 20,
			fullName: "demo.Color",
			pack: ["demo"],
			name: "Color",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: TEnum("demo.Color", []), declOrder: 0, span: span(0, 1)},
				{name: "Green", index: 1, args: [], ty: TEnum("demo.Color", []), declOrder: 1, span: span(0, 2)},
				{name: "Blue", index: 2, args: [], ty: TEnum("demo.Color", []), declOrder: 2, span: span(0, 3)}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var mod = mkMod("demo.Color", [IDEnum(colorEnum)]);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		var view = new IrView(mkProgram([mod]));
		DartCompiler.emit(view, ctx, sink);

		assert(!ctx.hasErrors(), "Enum emission zero errors");
		var emitted = sink.get("lib/demo/color.dart");
		assert(emitted != null, "emits lib/demo/color.dart");
		if (emitted != null) {
			assert(contains(emitted, "enum Color"), "parameterless enum emits Dart enum");
		}
	}

	static function testStdResultEmission():Void {
		var intTy = TInt(32);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Res", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var okCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Result"), TVoid), "Ok", true), TVoid),
				[mkExpr(EConst(ICInt(42)), intTy)]
			),
			TEnum("std.Result.Result", [intTy, TString])
		);
		var okText = expr.rawExpression(okCall);
		assert(okText == "runtime.BoringOk<int, String>(42)", "Result.Ok lowers to runtime.BoringOk<int, String>(42), got: " + okText);
		assert(imports.usesRuntime(), "Result.Ok marks runtime import used");
	}

	static function testStdlibLowerings():Void {
		var intTy = TInt(32);
		var fltTy = TFloat(FRNone);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Std", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var sqrtCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Math"), TVoid), "sqrt", true), fltTy),
				[mkExpr(EConst(ICFloat("9.0")), fltTy)]
			),
			fltTy
		);
		assert(expr.rawExpression(sqrtCall) == "math.sqrt(9.0)", "Math.sqrt -> math.sqrt");
		assert(imports.usesDartMath(), "Math.sqrt sets dart:math import");

		var envGet = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Env"), TVoid), "get", true), TNull(TString)),
				[mkExpr(EConst(ICString("HOME")), TString)]
			),
			TNull(TString)
		);
		assert(expr.rawExpression(envGet) == "platform_host.envGet('HOME')", "std.Env.get -> platform_host.envGet");
		assert(imports.usesPlatformHost(), "std.Env.get sets platform_host import");

		var bytesAlloc = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("haxe.io.Bytes"), TVoid), "alloc", true), TClass("haxe.io.Bytes", [])),
				[mkExpr(EConst(ICInt(16)), intTy)]
			),
			TClass("haxe.io.Bytes", [])
		);
		assert(expr.rawExpression(bytesAlloc) == "Uint8List(16)", "Bytes.alloc -> Uint8List(16)");
		assert(imports.usesTypedData(), "Bytes.alloc sets typed_data import");
	}

	static function testCrossModuleImports():Void {
		var spec = DartCompiler.importSpecifier("out/lib/a/b/main.dart", "out/lib/c/helper.dart");
		assert(spec == "../../c/helper.dart", "importSpecifier walks up two dirs, got: " + spec);
		var sibling = DartCompiler.importSpecifier("out/lib/main.dart", "out/lib/helper.dart");
		assert(sibling == "helper.dart", "importSpecifier sibling, got: " + sibling);
	}

	static function testPackageDependencies():Void {
		var deps = new PackageDependencies();
		var ctx = mkCtx();
		deps.load(ctx);
		assert(deps.packageOf("nonexistent.Mod") == null, "empty package deps returns null");
		deps.reset();
	}

	static function testDartTestBinding():Void {
		assert(DartTestBinding.isTestPlatformExtern("std.Test"), "std.Test is test platform extern");
		assert(!DartTestBinding.isTestPlatformExtern("demo.App"), "demo.App is not test platform extern");
	}

	static function testNominalTypedefsEmission():Void {
		var intTy = TInt(32);
		var pointTd:IrTypedefDecl = {
			typeId: 30,
			fullName: "demo.Point",
			pack: ["demo"],
			name: "Point",
			meta: [],
			metaFlags: 0,
			typeParams: [],
			target: TAnon(30, [
				{name: "x", ty: intTy, isOptional: false, isFinal: false},
				{name: "y", ty: intTy, isOptional: false, isFinal: false}
			]),
			declOrder: 0,
			span: span(0, 1)
		};

		var mod = mkMod("demo.Point", [IDTypedef(pointTd)]);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		var view = new IrView(mkProgram([mod]));
		DartCompiler.emit(view, ctx, sink);

		assert(!ctx.hasErrors(), "Typedef emission zero errors");
		var emitted = sink.get("lib/demo/point.dart");
		assert(emitted != null, "emits lib/demo/point.dart");
		if (emitted != null) {
			assert(contains(emitted, "class Point"), "nominal typedef emits Dart class Point");
		}
	}

	static function testArrayMethodsLowering():Void {
		var intTy = TInt(32);
		var arrTy = TClass("Array", [intTy]);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Arr", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var aVar = mkVar(1, "a", arrTy);
		var bVar = mkVar(2, "b", arrTy);
		var posVar = mkVar(3, "pos", intTy);
		var lenVar = mkVar(4, "len", intTy);
		var aRef = mkExpr(ELocal(aVar), arrTy);
		var bRef = mkExpr(ELocal(bVar), arrTy);
		var posRef = mkExpr(ELocal(posVar), intTy);
		var lenRef = mkExpr(ELocal(lenVar), intTy);

		var concatCall = mkExpr(
			ECall(mkExpr(EField(aRef, "concat", false), arrTy), [bRef]),
			arrTy
		);
		var concatOut = expr.rawExpression(concatCall);
		assert(concatOut == "[...a, ...b]", "Array.concat lowers to spread literal, got: " + concatOut);

		var spliceCall = mkExpr(
			ECall(mkExpr(EField(aRef, "splice", false), arrTy), [posRef, lenRef]),
			arrTy
		);
		var spliceOut = expr.rawExpression(spliceCall);
		assert(contains(spliceOut, "_a.sublist(_p, _p + _c)"), "Array.splice returns clamped sublist, got: " + spliceOut);
		assert(contains(spliceOut, "_a.removeRange(_p, _p + _c)"), "Array.splice mutates in place, got: " + spliceOut);
		assert(contains(spliceOut, "_p0 < 0"), "Array.splice clamps negative pos, got: " + spliceOut);
		assert(contains(spliceOut, "_l < 0 || _p0 > _sz"), "Array.splice guards negative len / past-end pos, got: " + spliceOut);

		var reverseCall = mkExpr(
			ECall(mkExpr(EField(aRef, "reverse", false), TVoid), []),
			TVoid
		);
		var reverseOut = expr.rawExpression(reverseCall);
		assert(reverseOut == "a.setAll(0, a.reversed.toList())", "Array.reverse mutates in place, got: " + reverseOut);

		var popCall = mkExpr(
			ECall(mkExpr(EField(aRef, "pop", false), TNull(intTy)), []),
			TNull(intTy)
		);
		var popOut = expr.rawExpression(popCall);
		assert(popOut == "(() { final _a = a; return _a.isEmpty ? null : _a.removeLast(); })()", "Array.pop guards empty list, got: " + popOut);

		var shiftCall = mkExpr(
			ECall(mkExpr(EField(aRef, "shift", false), TNull(intTy)), []),
			TNull(intTy)
		);
		var shiftOut = expr.rawExpression(shiftCall);
		assert(shiftOut == "(() { final _a = a; return _a.isEmpty ? null : _a.removeAt(0); })()", "Array.shift guards empty list, got: " + shiftOut);
	}

	static function testSortedTableRuntimeAndBuilders():Void {
		var rt = DartRuntime.SOURCE;
		assert(contains(rt, "class SortedTable {"), "runtime emits SortedTable");
		assert(contains(rt, "class SortedMapTable<K, V> {"), "runtime emits SortedMapTable");
		assert(contains(rt, "class SortedMapTableBuilder<K, V> {"), "runtime emits SortedMapTableBuilder");
		assert(contains(rt, "class SortedSetTable<K> {"), "runtime emits SortedSetTable");
		assert(contains(rt, "class SortedSetTableBuilder<K> {"), "runtime emits SortedSetTableBuilder");
		assert(contains(rt, "V? get_(K key) => get(key);"), "SortedMapTable provides get_ alias");
		assert(contains(rt, "void put(K key) => add(key);"), "SortedSetTableBuilder provides put alias");
		assert(!contains(rt, "_sortedTableCompareInts"), "runtime omits unused comparator helper");

		var ctx = mkCtx();
		var imports = new DartImports("demo.Tbl", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var mapBuilderTy = TClass("std.SortedMapBuilder", [TString, TInt(32)]);
		var mapBuilderCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.SortedMap"), mapBuilderTy), "builder", true), mapBuilderTy), []),
			mapBuilderTy
		);
		var mapOut = expr.rawExpression(mapBuilderCall);
		assert(contains(mapOut, "runtime.SortedTable.mapBuilder<String, int>"), "SortedMap.builder emits typed runtime call, got: " + mapOut);

		var setBuilderTy = TClass("std.SortedSetBuilder", [TInt(32)]);
		var setBuilderCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.SortedSet"), setBuilderTy), "builder", true), setBuilderTy), []),
			setBuilderTy
		);
		var setOut = expr.rawExpression(setBuilderCall);
		assert(contains(setOut, "runtime.SortedTable.setBuilder<int>"), "SortedSet.builder emits typed runtime call, got: " + setOut);
	}

	static function testBooleanComparisonUsesTernary():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.Cmp", ctx);
		var view = mkEmptyView([]);
		var cmp = DartComparisonPlan.comparatorForType(TBool, imports, view, ctx);
		assert(cmp == "(left, right) => (left == right) ? 0 : (left ? 1 : -1)", "TBool comparator avoids compareTo, got: " + cmp);
	}

	static function testMathMinMaxFloatToDouble():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.MathCase", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var fltTy = TFloat(FRNone);
		var a = mkExpr(ELocal(mkVar(1, "a", fltTy)), fltTy);
		var b = mkExpr(ELocal(mkVar(2, "b", TInt(32))), TInt(32));
		var minCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), fltTy), "min", true), fltTy), [a, b]),
			fltTy
		);
		var maxCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), fltTy), "max", true), fltTy), [a, b]),
			fltTy
		);
		assert(expr.rawExpression(minCall) == "math.min(a, b).toDouble()", "Math.min float returns double");
		assert(expr.rawExpression(maxCall) == "math.max(a, b).toDouble()", "Math.max float returns double");
	}

	static function testStdIsOfTypeAndTypeEnumBuiltins():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.TypeCase", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var x = mkExpr(ELocal(mkVar(1, "x", TClass("Object", []))), TClass("Object", []));
		var t = mkExpr(ETypeExpr("String"), TClass("String", []));
		var isCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Std"), TBool), "isOfType", true), TBool), [x, t]),
			TBool
		);
		assert(expr.rawExpression(isCall) == "(x is String)", "Std.isOfType emits Dart is-check");

		var enumVal = mkExpr(ELocal(mkVar(2, "e", TEnum("demo.Color", []))), TEnum("demo.Color", []));
		var ctorCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Type"), TString), "enumConstructor", true), TString), [enumVal]),
			TString
		);
		assert(contains(expr.rawExpression(ctorCall), "runtimeType.toString()") || contains(expr.rawExpression(ctorCall), ".name"), "Type.enumConstructor emits Dart enum name");

		var allCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Type"), TClass("Array", [TEnum("demo.Color", [])])), "allEnums", true), TClass("Array", [TEnum("demo.Color", [])])), [mkExpr(ETypeExpr("demo.Color"), TEnum("demo.Color", []))]),
			TClass("Array", [TEnum("demo.Color", [])])
		);
		assert(endsWith(expr.rawExpression(allCall), ".values"), "Type.allEnums emits .values");
	}

	static function testResultEnumIndexAndInterfaceMemberNames():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.Res", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var resVar = mkExpr(ELocal(mkVar(1, "r", resTy)), resTy);
		var idxOut = expr.rawExpression(mkExpr(EEnumIndex(resVar), TInt(32)));
		assert(idxOut == "(r is runtime.BoringOk ? 0 : 1)", "EEnumIndex on std.Result lowers to is BoringOk, got: " + idxOut);

		var privIfaceField:IrField = {
			name: "resolve",
			ty: TString,
			kind: IFKVar(false, false),
			init: null,
			declOrder: 0,
			isPublic: false,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			meta: [],
			span: span(0, 1)
		};
		assert(DartDecl.dartInterfaceMemberName(privIfaceField) == "resolve", "interface member names stay public in Dart");
	}

	static function testForInIteratorAndFloatDotAndEnumKeywords():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.PassTwo", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		// Trailing dot float literal -> 0.0
		var dotFloat = expr.rawExpression(mkExpr(EConst(ICFloat("0.")), TFloat(FRNone)));
		assert(dotFloat == "0.0", "trailing dot float literal emits 0.0, got: " + dotFloat);

		// ReadOnlyArray<String> with underlying Array<T> prefers instantiated String
		var roStr = TAbstract("std.ReadOnlyArray", [TString], TClass("Array", [TParam({name: "T", ownerId: 99, constraints: []})]));
		var newArr = mkExpr(ENew("Array", [TParam({name: "T", ownerId: 99, constraints: []})], []), roStr);
		var arrOut = expr.rawExpression(newArr);
		assert(arrOut == "<String>[]", "ReadOnlyArray<String> new Array emits <String>[], got: " + arrOut);

		// EWhile(x.iterator(), { var z; use(z); }) emits Dart for-in loop
		var listTy = TClass("Array", [TString]);
		var itemsVar = mkVar(10, "items", listTy);
		var zVar = mkVar(11, "z", TString);
		var sinkVar = mkVar(12, "sink", TFn([{name: "v", ty: TString, isOptional: false}], TVoid));
		var iterCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(itemsVar), listTy), "iterator", false), TFn([], listTy)), []),
			TBool
		);
		var bodyBlock = mkExpr(EBlock([
			mkExpr(EVar(zVar, null), TVoid),
			mkExpr(ECall(mkExpr(ELocal(sinkVar), TFn([{name: "v", ty: TString, isOptional: false}], TVoid)), [mkExpr(ELocal(zVar), TString)]), TVoid)
		]), TVoid);
		var loopText = expr.topLevelStatements(mkExpr(EWhile(iterCall, bodyBlock, false), TVoid));
		assert(contains(loopText, "for (final z in items)"), "EWhile iterator pattern emits Dart for-in loop, got: " + loopText);
		assert(!contains(loopText, "String z;"), "for-in loop removes uninitialized loop var decl");
	}

	static function testBirMetaColonlessAllowAndExternImportSkip():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.MetaCheck", ctx);
		assert(imports.value("__extern__", "helper") == "", "__extern__ module is never imported");

		var allowField:IrField = {
			name: "maxFloat",
			ty: TFloat(FRNone),
			kind: IFKVar(false, false),
			init: null,
			declOrder: 0,
			isPublic: false,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			meta: [{name: "allow", params: []}],
			span: span(0, 1)
		};
		assert(DartDecl.dartMemberName(allowField) == "maxFloat", "colonless BIR allow metadata keeps member accessible across Dart libraries");
	}

	static function testPropertyAccessorsAndVirtualStdlibLowering():Void {
		var getterField:IrField = {
			name: "get_strategyName",
			ty: TString,
			kind: IFKVar(false, false),
			init: null,
			declOrder: 0,
			isPublic: false,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			meta: [],
			span: span(0, 1)
		};
		assert(DartDecl.dartMemberName(getterField) == "get_strategyName", "private get_ accessor keeps public Dart name to match interfaces");

		var setterField:IrField = {
			name: "set_value",
			ty: TVoid,
			kind: IFKVar(false, false),
			init: null,
			declOrder: 1,
			isPublic: false,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			meta: [],
			span: span(0, 1)
		};
		assert(DartDecl.dartMemberName(setterField) == "set_value", "private set_ accessor keeps public Dart name to match interfaces");

		var ctx = mkCtx();
		var imports = new DartImports("demo.VirtStd", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var countCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.UStringRT"), TString), "count", true), TInt(32)), [mkExpr(EConst(ICString("hi")), TString)]),
			TInt(32)
		);
		assert(expr.rawExpression(countCall) == "runtime.uStringCount('hi')", "UStringRT.count lowers to runtime.uStringCount");
		assert(contains(DartRuntime.SOURCE, "int uStringCount(String s)"), "DartRuntime provides uStringCount");
		assert(contains(DartRuntime.SOURCE, "void set_(K key, V value)"), "SortedMapTable provides set_");

		var makeDirsCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Fs"), TString), "makeDirs", true), TVoid), [mkExpr(EConst(ICString("out")), TString)]),
			TVoid
		);
		assert(expr.rawExpression(makeDirsCall) == "platform_host.fsCreateDirectory('out')", "Fs.makeDirs lowers to platform_host.fsCreateDirectory");

		var mapTy = TClass("std.SortedMap", [TString, TInt(32)]);
		var newMap = mkExpr(ENew("std.SortedMap", [TString, TInt(32)], []), mapTy);
		assert(contains(expr.rawExpression(newMap), "runtime.SortedTable.mapBuilder<String, int>"), "new SortedMap lowers to runtime.SortedTable.mapBuilder");
	}

	static function testSortedTableQualifiedStaticCompare():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.SortCmp", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var fq = mkExpr(ETypeExpr("runtime.SortedTable.compareStrings"), TError);
		assert(expr.rawExpression(fq) == "runtime.SortedTable.compareStrings", "runtime.SortedTable.compareStrings stays qualified");

		var bare = mkExpr(ETypeExpr("SortedTable.compareStrings"), TError);
		assert(expr.rawExpression(bare) == "runtime.SortedTable.compareStrings", "SortedTable.compareStrings qualifies with runtime prefix");
	}

	static function testTestFailAndNullableGuardsAndComprehensions():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.Pass6Guards", ctx);
		var view = mkEmptyView([]);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var failCall = mkExpr(
			ECall(mkExpr(ETypeExpr("Test.fail"), TError), [mkExpr(EConst(ICString("boom")), TString)]),
			TVoid
		);
		assert(expr.rawExpression(failCall) == "throw StateError('boom')", "Test.fail lowers to throw StateError");

		var nullBool = mkVar(1, "flag", TNull(TBool));
		var boolAnd = mkExpr(EBinOp(BOBoolAnd, mkExpr(ELocal(nullBool), TNull(TBool)), mkExpr(EConst(ICBool(true)), TBool)), TBool);
		assert(contains(expr.rawExpression(boolAnd), "== true"), "nullable bool in && gets == true guard");

		var nullIdx = mkVar(2, "idx", TNull(TInt(32)));
		var arr = mkVar(3, "items", TClass("Array", [TInt(32)]));
		var idxExpr = mkExpr(EArray(mkExpr(ELocal(arr), arr.ty), mkExpr(ELocal(nullIdx), nullIdx.ty)), TInt(32));
		assert(expr.rawExpression(idxExpr) == "items[(idx)!]", "nullable array index gets ! assertion");

		var iterV = mkVar(4, "i", TInt(32));
		var comp = mkExpr(
			EArrayDecl([
				mkExpr(
					ERangeFor(iterV, mkExpr(EConst(ICInt(0)), TInt(32)), mkExpr(EConst(ICInt(3)), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))),
					TVoid
				)
			]),
			TClass("Array", [TInt(32)])
		);
		var compOut = expr.rawExpression(comp);
		assert(contains(compOut, "<int>[]") && contains(compOut, ".add(0)"), "array comprehension emits typed list builder IIFE, got: " + compOut);

		var tern = mkExpr(
			EIf(mkExpr(EConst(ICBool(true)), TBool), mkExpr(EConst(ICFloat("1.5")), TFloat(FRNone)), mkExpr(EConst(ICInt(0)), TInt(32))),
			TFloat(FRNone)
		);
		assert(contains(expr.rawExpression(tern), "0.0"), "int branch in float ternary widens to double");
	}

	static function testValueTypeCollidingRepFieldAndNestedCtorBlock():Void {
		var absTy = TAbstract("demo.Metric", [], TFloat(FRNone));
		var implCls:IrClassDecl = {
			typeId: 10,
			fullName: "demo._Metric.Metric_Impl_",
			pack: ["demo", "_Metric"],
			name: "Metric_Impl_",
			meta: [],
			metaFlags: 0,
			reprRole: RRValueType,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [
				{
					name: "_new",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: true,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "count", ty: TFloat(FRNone), isOptional: false}], TFloat(FRNone)),
					kind: IFKMethod({
						args: [mkVar(1, "count", TFloat(FRNone))],
						retTy: TFloat(FRNone),
						body: null,
						span: span(0, 1)
					}),
					init: null,
					declOrder: 0,
					span: span(0, 1)
				},
				{
					name: "count",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "this", ty: TFloat(FRNone), isOptional: false}], TFloat(FRNone)),
					kind: IFKMethod({
						args: [mkVar(2, "this", TFloat(FRNone))],
						retTy: TFloat(FRNone),
						body: null,
						span: span(0, 2)
					}),
					init: null,
					declOrder: 1,
					span: span(0, 2)
				}
			],
			declOrder: 1,
			span: span(0, 1)
		};
		var absDecl:IrAbstractDecl = {
			typeId: 11,
			fullName: "demo.Metric",
			pack: ["demo"],
			name: "Metric",
			meta: [],
			metaFlags: DeclMetaFlags.VALUE_TYPE,
			reprRole: RRValueType,
			capFlags: 0,
			typeParams: [],
			underlying: TFloat(FRNone),
			fromTypes: [],
			toTypes: [],
			implFullName: "demo._Metric.Metric_Impl_",
			fields: [],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};
		var ctx = mkCtx();
		var view = mkEmptyView([
			{name: "demo.Metric", fileIdx: 0, filePath: "demo/Metric.hx", imports: [], decls: [IDAbstract(absDecl), IDClass(implCls)], dataTables: [], span: span(0, 1)},
			{name: "demo.Caller", fileIdx: 0, filePath: "demo/Caller.hx", imports: [], decls: [], dataTables: [], span: span(0, 1)}
		]);
		var imports = new DartImports("demo.Caller", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);

		var aVar = mkVar(10, "a", absTy);
		var bVar = mkVar(11, "b", absTy);
		var thisVar = mkVar(12, "this", TFloat(FRNone), true);
		var countVar = mkVar(13, "count", TFloat(FRNone));
		var addInit = mkExpr(EBinOp(BOAdd, mkExpr(ELocal(aVar), TFloat(FRNone)), mkExpr(ELocal(bVar), TFloat(FRNone))), TFloat(FRNone));
		var innerCtor = mkExpr(
			EBlock([
				mkExpr(EVar(thisVar, null), TVoid),
				mkExpr(EVar(countVar, addInit), TVoid),
				mkExpr(EBinOp(BOAssign, mkExpr(ELocal(thisVar), TFloat(FRNone)), mkExpr(ELocal(countVar), TFloat(FRNone))), TFloat(FRNone)),
				mkExpr(ELocal(thisVar), absTy)
			]),
			absTy
		);
		var outerBlock = mkExpr(
			EBlock([
				mkExpr(EVar(aVar, mkExpr(EConst(ICFloat("2.0")), absTy)), TVoid),
				mkExpr(EVar(bVar, mkExpr(EConst(ICFloat("3.0")), absTy)), TVoid),
				innerCtor
			]),
			absTy
		);
		var emitted = expr.rawExpression(outerBlock);
		assert(contains(emitted, ".representation"), "cross-module colliding rep field resolves to .representation, got: " + emitted);
		assert(!contains(emitted, ".value"), "cross-module colliding rep field does not fall back to .value, got: " + emitted);
		assert(contains(emitted, "return metric.Metric(") || contains(emitted, "return Metric("), "nested value-type ctor block is wrapped on return, got: " + emitted);
	}

	static function endsWith(s:String, suffix:String):Bool {
		return s.length >= suffix.length && s.substr(s.length - suffix.length) == suffix;
	}
}

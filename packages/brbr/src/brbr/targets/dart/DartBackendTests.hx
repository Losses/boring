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
import brbr.pipeline.EmitPlan.EmitPlanBuilder;
import brbr.pipeline.EmitSink;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.policy.LoweredValue.Lowered;
import brbr.policy.LoweredValue.Presence;
import brbr.tast.CoreAst.TTarget;

/**
 * Comprehensive unit + E2E emission test suite for `brbr.targets.dart`
 * covering types, declarations, expressions, coercions, 32-bit shifts,
 * null-safety, enums/patterns, string interpolation/escaping, stdlib
 * lowerings, cross-module imports, and `-D float-precision=f32` rejection.
 */
class DartBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}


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
		testSortedMapTableSetUsesLowerBound();
		testSimpleEnumToStringAndLabel();
		testNullableGetVarDeclPreservesNullability();
		testArrayIndexAssignEmitsListSetGrow();
		testClampingSubstringAndListSliceHelpers();
		testInt32LiteralWrapsAndMinIntNegatesCleanly();
		testEmptySwitchCaseEmitsBreakToPreventFallthrough();
		testInstanceGetterPropertyEmitsGetterInsteadOfLateField();
		testModuleScopedDataTableLookupAvoidsCollision();
		testSortedSetTableToStringUsesBracketDelimiters();
		testInt64ArithmeticOpsLowerToDartSignedInt();
		testCoerceStructIfLeavesNullBranchUntouched();
		testCallCoalescesNullableArgToCalleeDefaultValue();
		testCrossPackageImportPrefixCollisionDisambiguates();
		testExpectErrAndEqualsFloatLowering();
		testDartAstPipeline();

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
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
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
		assert(contains(expr.rawExpression(ctorCall), "runtimeType.toString()") || contains(expr.rawExpression(ctorCall), ".label"), "Type.enumConstructor emits Dart enum label");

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

	static function testSortedMapTableSetUsesLowerBound():Void {
		var rt = DartRuntime.SOURCE;
		assert(contains(rt, "final idx = _lowerBound(key);"), "SortedMapTable.set_ uses _lowerBound");
		assert(contains(rt, "int _lowerBound(K key)"), "SortedMapTable defines _lowerBound");
		assert(!contains(rt, "void set_(K key, V value) {\n    final idx = _locate(key);"), "SortedMapTable.set_ does not use _locate returning -1");
	}

	static function testSimpleEnumToStringAndLabel():Void {
		var en:IrEnumDecl = {
			typeId: 91,
			fullName: "demo.BreakKind",
			pack: ["demo"],
			name: "BreakKind",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Required", index: 0, args: [], ty: TEnum("demo.BreakKind", []), declOrder: 0, span: span(0, 1)},
				{name: "Forbidden", index: 1, args: [], ty: TEnum("demo.BreakKind", []), declOrder: 1, span: span(0, 2)}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var mod = mkMod("demo.BreakKind", [IDEnum(en)]);
		var prog = mkProgram([mod]);
		var view = new IrView(prog);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(view, ctx, sink);
		var emitted = sink.get("lib/demo/break_kind.dart");
		assert(emitted != null && contains(emitted, "String toString() => label;"), "simple enum overrides toString() to return label");

		var imports = new DartImports("demo.Use", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var enumTy = TEnum("demo.BreakKind", []);
		var enumVal = mkExpr(ELocal(mkVar(1, "k", enumTy)), enumTy);
		var ctorCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Type"), TString), "enumConstructor", true), TString), [enumVal]),
			TString
		);
		assert(expr.rawExpression(ctorCall) == "k.label", "Type.enumConstructor emits .label on simple enum, got: " + expr.rawExpression(ctorCall));
		var createCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Type"), enumTy), "createEnum", true), enumTy), [
				mkExpr(ETypeExpr("demo.BreakKind"), enumTy),
				mkExpr(EConst(ICString("Required")), TString)
			]),
			enumTy
		);
		assert(contains(expr.rawExpression(createCall), "e.label == "), "Type.createEnum compares e.label, got: " + expr.rawExpression(createCall));
	}

	static function testNullableGetVarDeclPreservesNullability():Void {
		var view = mkEmptyView([]);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Main", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var arrIntTy = TClass("Array", [TInt(32)]);
		var mapTy = TClass("std.SortedMapTable", [TString, arrIntTy]);
		var mapLocal = mkExpr(ELocal(mkVar(1, "exceptions", mapTy)), mapTy);
		var getCall = mkExpr(
			ECall(mkExpr(EField(mapLocal, "get_", false), arrIntTy), [mkExpr(EConst(ICString("abc")), TString)]),
			arrIntTy
		);
		var explicitVar = mkVar(2, "explicit", arrIntTy);
		var body = mkExpr(EBlock([
			mkExpr(EVar(explicitVar, getCall), TVoid),
			mkExpr(EIf(
				mkExpr(EBinOp(BONotEq, mkExpr(ELocal(explicitVar), arrIntTy), mkExpr(EConst(ICNull), TNull(arrIntTy))), TBool),
				mkExpr(EReturn(mkExpr(ELocal(explicitVar), arrIntTy)), TVoid),
				null
			), TVoid)
		]), TVoid);
		var out = expr.rawExpression(body);
		assert(contains(out, "get_('abc');"), "EVarDecl for get_ call omits trailing !, got: " + out);
		assert(!contains(out, "get_('abc')!;"), "EVarDecl for get_ call does not force unwrap null, got: " + out);
	}

	static function testArrayIndexAssignEmitsListSetGrow():Void {
		var view = mkEmptyView([]);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Main", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var arrTy = TClass("Array", [TNull(TString)]);
		var arrVar = mkExpr(ELocal(mkVar(1, "items", arrTy)), arrTy);
		var idxVar = mkExpr(ELocal(mkVar(2, "i", TInt(32))), TInt(32));
		var assignExpr = mkExpr(
			EBinOp(BOAssign, mkExpr(EArray(arrVar, idxVar), TNull(TString)), mkExpr(EConst(ICNull), TNull(TString))),
			TNull(TString)
		);
		var out = expr.rawExpression(assignExpr);
		assert(contains(out, "listSetGrow(items, i, null)"), "Array index assign uses listSetGrow, got: " + out);
	}

	static function testClampingSubstringAndListSliceHelpers():Void {
		var view = mkEmptyView([]);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Main", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var sVar = mkExpr(ELocal(mkVar(1, "s", TString)), TString);
		var subOut = expr.rawExpression(mkExpr(
			ECall(mkExpr(EField(sVar, "substring", false), TString), [mkExpr(EConst(ICInt(2)), TInt(32))]),
			TString
		));
		assert(contains(subOut, "stringSubstring(s, 2)"), "String.substring uses stringSubstring helper, got: " + subOut);
		var arrTy = TClass("Array", [TString]);
		var aVar = mkExpr(ELocal(mkVar(2, "a", arrTy)), arrTy);
		var sliceOut = expr.rawExpression(mkExpr(
			ECall(mkExpr(EField(aVar, "slice", false), arrTy), [mkExpr(EConst(ICInt(0)), TInt(32)), mkExpr(EConst(ICInt(20)), TInt(32))]),
			arrTy
		));
		assert(contains(sliceOut, "listSlice(a, 0, 20)"), "Array.slice uses listSlice helper, got: " + sliceOut);
		assert(contains(DartRuntime.SOURCE, "T listSetGrow<T>("), "DartRuntime defines listSetGrow");
		assert(contains(DartRuntime.SOURCE, "List<T> listSlice<T>("), "DartRuntime defines listSlice");
		assert(contains(DartRuntime.SOURCE, "String stringSubstring("), "DartRuntime defines stringSubstring");
	}

	static function testInt32LiteralWrapsAndMinIntNegatesCleanly():Void {
		var view = mkEmptyView([]);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Main", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		// Test via raw 32-bit int value computed without overflowing 32-bit Haxe literals.
		var maxU32 = (0x7fffffff) * 2 + 1;
		var lit = expr.rawExpression(mkExpr(EConst(ICInt(maxU32)), TInt(32)));
		assert(lit == "-1", "32-bit unsigned max wraps to -1, got: " + lit);
		var negMin = expr.rawExpression(mkExpr(EUnOp(UONeg, false, mkExpr(EConst(ICInt(-2147483647 - 1)), TInt(32))), TInt(32)));
		assert(negMin == "-2147483648", "negating INT32_MIN avoids -- syntax error, got: " + negMin);
	}

	static function testEmptySwitchCaseEmitsBreakToPreventFallthrough():Void {
		var view = mkEmptyView([]);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Main", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var resTy = TAbstract("std.Result", [TBool, TString], TBool);
		var resLocal = mkExpr(ELocal(mkVar(1, "r", resTy)), resTy);
		var sw = mkExpr(
			ESwitch(
				mkExpr(EEnumIndex(resLocal), TInt(32)),
				[
					{
						values: [mkExpr(EConst(ICInt(0)), TInt(32))],
						body: mkExpr(EBlock([]), TVoid),
						span: span(0, 1)
					},
					{
						values: [mkExpr(EConst(ICInt(1)), TInt(32))],
						body: mkExpr(EReturn(mkExpr(EConst(ICBool(false)), TBool)), TVoid),
						span: span(0, 2)
					}
				],
				null,
				true
			),
			TVoid
		);
		var out = expr.rawExpression(sw);
		assert(contains(out, "break;"), "empty Result switch case emits break to avoid Dart 3 fallthrough, got: " + out);
	}

	static function testInstanceGetterPropertyEmitsGetterInsteadOfLateField():Void {
		var cls:IrClassDecl = {
			typeId: 1,
			fullName: "demo.Span",
			pack: ["demo"],
			name: "Span",
			meta: [],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: {
				name: "new",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([{name: "start", ty: TInt(32), isOptional: false}, {name: "end", ty: TInt(32), isOptional: false}], TVoid),
				kind: IFKMethod({
					args: [
						mkVar(1, "start", TInt(32)),
						mkVar(2, "end", TInt(32))
					],
					retTy: TVoid,
					body: mkExpr(EBlock([
						mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(EConst(ICThis), TClass("demo.Span", [])), "start", false), TInt(32)), mkExpr(ELocal(mkVar(1, "start", TInt(32))), TInt(32))), TInt(32)),
						mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(EConst(ICThis), TClass("demo.Span", [])), "end", false), TInt(32)), mkExpr(ELocal(mkVar(2, "end", TInt(32))), TInt(32))), TInt(32))
					]), TVoid),
					span: span(0, 1)
				}),
				init: null,
				declOrder: 0,
				span: span(0, 1)
			},
			fields: [
				{name: "start", meta: [], isPublic: true, isStatic: false, isFinal: true, isInline: false, isOverride: false, isExtern: false, ty: TInt(32), kind: IFKVar(true, false), init: null, declOrder: 1, span: span(0, 2)},
				{name: "end", meta: [], isPublic: true, isStatic: false, isFinal: true, isInline: false, isOverride: false, isExtern: false, ty: TInt(32), kind: IFKVar(true, false), init: null, declOrder: 2, span: span(0, 3)},
				{name: "length", meta: [], isPublic: true, isStatic: false, isFinal: false, isInline: false, isOverride: false, isExtern: false, ty: TInt(32), kind: IFKVar(false, false), init: null, declOrder: 3, span: span(0, 4)},
				{
					name: "get_length",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], TInt(32)),
					kind: IFKMethod({
						args: [],
						retTy: TInt(32),
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
						span: span(0, 5)
					}),
					init: null,
					declOrder: 4,
					span: span(0, 5)
				}
			],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};
		var mod = mkMod("demo.Span", [IDClass(cls)]);
		var prog = mkProgram([mod]);
		var view = new IrView(prog);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(view, ctx, sink);
		var emitted = sink.get("lib/demo/span.dart");
		assert(emitted != null && contains(emitted, "int get length => get_length();"), "computed property emits getter, got: " + (emitted == null ? "null" : emitted));
		assert(emitted != null && !contains(emitted, "late int length;"), "computed property does not emit late uninitialized field");
	}

	static function testModuleScopedDataTableLookupAvoidsCollision():Void {
		var mkDataCls = function(fullName:String, name:String):IrClassDecl {
			return {
				typeId: 1,
				fullName: fullName,
				pack: ["demo"],
				name: name,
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
				statics: [
					{
						name: "RANGES",
						meta: [{name: "dataTable", params: []}],
						isPublic: true,
						isStatic: true,
						isFinal: true,
						isInline: false,
						isOverride: false,
						isExtern: false,
						ty: TClass("Array", [TInt(32)]),
						kind: IFKVar(true, false),
						init: null,
						declOrder: 0,
						span: span(0, 1)
					}
				],
				declOrder: 0,
				span: span(0, 1)
			};
		};
		var modA:IrModule = {
			name: "demo.Alpha",
			fileIdx: 0,
			filePath: "demo/Alpha.hx",
			imports: [],
			decls: [IDClass(mkDataCls("demo.Alpha", "Alpha"))],
			dataTables: [{name: "RANGES", kind: DKInts, intValues: [1, 2, 3], floatValues: [], stringValues: [], byteValues: [], declOrder: 0}],
			span: span(0, 1)
		};
		var modB:IrModule = {
			name: "demo.Beta",
			fileIdx: 1,
			filePath: "demo/Beta.hx",
			imports: [],
			decls: [IDClass(mkDataCls("demo.Beta", "Beta"))],
			dataTables: [{name: "RANGES", kind: DKInts, intValues: [7, 8, 9], floatValues: [], stringValues: [], byteValues: [], declOrder: 0}],
			span: span(1, 1)
		};
		var prog = mkProgram([modA, modB]);
		var view = new IrView(prog);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(view, ctx, sink);
		var betaOut = sink.get("lib/demo/beta.dart");
		assert(betaOut != null && contains(betaOut, "7, 8, 9"), "Beta dataTable resolves own RANGES, not Alpha's, got: " + (betaOut == null ? "null" : betaOut));
	}

	static function testSortedSetTableToStringUsesBracketDelimiters():Void {
		assert(contains(DartRuntime.SOURCE, "class SortedSetTable<K>"), "runtime defines SortedSetTable");
		var idx = DartRuntime.SOURCE.indexOf("class SortedSetTable<K>");
		var tail = DartRuntime.SOURCE.substr(idx);
		assert(contains(tail, "final b = StringBuffer('[');") && contains(tail, "b.write(']');"), "SortedSetTable.toString formats elements with square brackets");
	}

	static function testInt64ArithmeticOpsLowerToDartSignedInt():Void {
		var view = mkEmptyView([]);
		var ctx = mkCtx();
		var imports = new DartImports("demo.I64", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var i64Ty:IrType = TAbstract("haxe.Int64", [], TInt(32));
		var mkStaticCall = function(methodName:String, callArgs:Array<IrExpr>, retTy:IrType):IrExpr {
			var target = mkExpr(ETypeExpr("haxe.Int64"), i64Ty);
			var callee = mkExpr(EField(target, methodName, true), TFn([], retTy));
			return mkExpr(ECall(callee, callArgs), retTy);
		};
		var a = mkExpr(ELocal(mkVar(1, "a", i64Ty)), i64Ty);
		var b = mkExpr(ELocal(mkVar(2, "b", i64Ty)), i64Ty);
		var subOut = expr.rawExpression(mkStaticCall("sub", [a, b], i64Ty));
		assert(contains(subOut, " - ") && contains(subOut, ".toSigned(64)"), "Int64.sub lowers to signed 64-bit subtraction, got: " + subOut);
		var mulOut = expr.rawExpression(mkStaticCall("mul", [a, b], i64Ty));
		assert(contains(mulOut, " * ") && contains(mulOut, ".toSigned(64)"), "Int64.mul lowers to signed 64-bit multiplication, got: " + mulOut);
		var addOut = expr.rawExpression(mkStaticCall("add", [a, b], i64Ty));
		assert(contains(addOut, " + ") && contains(addOut, ".toSigned(64)"), "Int64.add lowers to signed 64-bit addition, got: " + addOut);
		var ofIntOut = expr.rawExpression(mkStaticCall("ofInt", [mkExpr(EConst(ICInt(42)), TInt(32))], i64Ty));
		assert(contains(ofIntOut, "42") && contains(ofIntOut, ".toSigned(64)"), "Int64.ofInt lowers to signed 64-bit int, got: " + ofIntOut);
	}

	static function testCoerceStructIfLeavesNullBranchUntouched():Void {
		var anonFields:Array<bir.IrTypes.IrAnonField> = [
			{name: "size", ty: TNull(TFloat(FRNone)), isOptional: false, isFinal: false},
			{name: "bold", ty: TNull(TBool), isOptional: false, isFinal: false}
		];
		var targetAnon = TAnon(11, anonFields);
		var deltaTy:IrType = TTypedef(727, "demo.StyleDelta", [], targetAnon);
		var rawAnonFields:Array<bir.IrTypes.IrAnonField> = [
			{name: "size", ty: TFloat(FRNone), isOptional: false, isFinal: false},
			{name: "bold", ty: TBool, isOptional: false, isFinal: false}
		];
		var rawAnonTy:IrType = TAnon(10, rawAnonFields);
		var localVar = mkVar(99, "delta", TNull(deltaTy));
		var objExpr = mkExpr(
			EObjectDecl(10, [
				{name: "size", expr: mkExpr(EConst(ICFloat("12.0")), TNull(TFloat(FRNone))), span: span(0, 1)},
				{name: "bold", expr: mkExpr(EConst(ICBool(true)), TNull(TBool)), span: span(0, 1)}
			]),
			rawAnonTy
		);
		var nullExpr = mkExpr(EConst(ICNull), TNull(deltaTy));
		var ifExpr = mkExpr(
			EIf(mkExpr(EConst(ICBool(true)), TBool), objExpr, nullExpr),
			TNull(rawAnonTy)
		);
		var assignExpr = mkExpr(
			EBinOp(BOAssign, mkExpr(ELocal(localVar), TNull(deltaTy)), ifExpr),
			TNull(deltaTy)
		);
		var prog = mkProgram([mkMod("demo.Style", [IDTypedef({typeId: 727, fullName: "demo.StyleDelta", pack: ["demo"], name: "StyleDelta", meta: [], metaFlags: 0, typeParams: [], target: targetAnon, declOrder: 0, span: span(0, 1)})])]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var imports = new DartImports("demo.Style", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var out = expr.rawExpression(assignExpr);
		assert(contains(out, "StyleDelta(") && contains(out, ": null"), "conditional struct assignment uses named typedef and preserves null else branch, got: " + out);
		assert(!contains(out, "_st"), "null branch is not coerced through a temp variable, got: " + out);
	}

	static function testCallCoalescesNullableArgToCalleeDefaultValue():Void {
		var saved = brbr.passes.DefaultArgPass.lastPass;
		var targetFn:bir.IrAst.IrFunc = {
			args: [mkVar(10, "push", TBool)],
			retTy: TInt(32),
			body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
			span: span(0, 1)
		};
		var fnTy:IrType = TFn([{name: "push", ty: TBool, isOptional: true}], TInt(32));
		var targetCls:IrClassDecl = {
			typeId: 1,
			fullName: "demo.Breaker",
			pack: ["demo"],
			name: "Breaker",
			meta: [],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [{
				name: "run",
				meta: [{name: "defaultArgs", params: ["0=bool:false"]}],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: fnTy,
				kind: IFKMethod(targetFn),
				init: null,
				declOrder: 0,
				span: span(0, 1)
			}],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};
		var prog = mkProgram([mkMod("demo.Breaker", [IDClass(targetCls)])]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var pass = new brbr.passes.DefaultArgPass();
		pass.registerMethod("demo.Breaker", "run", [brbr.passes.DefaultArgPass.DefaultArgValue.DAVBool(false)]);
		brbr.passes.DefaultArgPass.lastPass = pass;
		var imports = new DartImports("demo.Breaker", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var recv = mkExpr(ELocal(mkVar(1, "b", TClass("demo.Breaker", []))), TClass("demo.Breaker", []));
		var pushArg = mkExpr(ELocal(mkVar(2, "push", TNull(TBool))), TNull(TBool));
		var callExpr = mkExpr(ECall(mkExpr(EField(recv, "run", false), fnTy), [pushArg]), TInt(32));
		var out = expr.rawExpression(callExpr);
		brbr.passes.DefaultArgPass.lastPass = saved;
		assert(contains(out, "(push ?? false)"), "nullable arg coalesces to callee default false, got: " + out);
	}

	static function testCrossPackageImportPrefixCollisionDisambiguates():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.Main", ctx);
		var pA = imports.type("a.Verify", "Result");
		var pB = imports.type("b.Verify", "Result");
		var pA2 = imports.value("a.Verify", "check");
		var pB2 = imports.value("b.Verify", "check");
		assert(pA == "verify", "first module keeps base snake_case prefix, got: " + pA);
		assert(pB == "verify2", "second colliding module gets numeric suffix, got: " + pB);
		assert(pA != pB, "cross-package colliding modules receive distinct prefixes");
		assert(pA2 == pA && pB2 == pB, "subsequent lookups return the registered prefix");
		assert(!ctx.hasErrors(), "prefix disambiguation emits 0 errors");
		var list = imports.moduleList();
		assert(list.length == 2 && list[0].module == "a.Verify" && list[0].prefix == "verify" && list[1].module == "b.Verify" && list[1].prefix == "verify2", "moduleList preserves disambiguated prefixes");
	}

	static function testExpectErrAndEqualsFloatLowering():Void {
		assert(DartTestBinding.isTestExternModule("std.Test", "expectErr"), "std.Test.expectErr recognized");
		assert(contains(DartRuntime.TEST_SOURCE, "E? expectErr<T, E>(runtime.BoringResult<T, E> res, String message)"), "DartRuntime.TEST_SOURCE defines expectErr");
		var ctx = mkCtx();
		var prog = mkProgram([mkMod("demo.Main", [])]);
		var view = new IrView(prog);
		var imports = new DartImports("demo.Main", ctx);
		var types = new DartType(imports, view, ctx);
		var expr = new DartExpr(imports, types, view, ctx);
		var floatTy = TFloat(FRNone);
		var eqFloatCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Test"), TError), "equalsFloat", true), TError),
				[
					mkExpr(EConst(ICFloat("1.0")), floatTy),
					mkExpr(EConst(ICFloat("1.0")), floatTy),
					mkExpr(EConst(ICFloat("0.01")), floatTy)
				]
			),
			TVoid
		);
		assert(
			expr.rawExpression(eqFloatCall) == "test_host.TestCore.equalsFloatTolerance(1.0, 1.0, 0.01, '')",
			"Test.equalsFloat lowers to equalsFloatTolerance, got: " + expr.rawExpression(eqFloatCall)
		);
		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var expectErrCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Test"), TError), "expectErr", true), TError),
				[
					mkExpr(ELocal(mkVar(1, "r", resTy)), resTy),
					mkExpr(EConst(ICString("boom")), TString)
				]
			),
			TNull(TString)
		);
		assert(
			expr.rawExpression(expectErrCall) == "test_host.expectErr(r, 'boom')",
			"Test.expectErr lowers to test_host.expectErr, got: " + expr.rawExpression(expectErrCall)
		);
	}

	static function testDartAstPipeline():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var shapeTy = TEnum("demo.Shape", []);
		var colorTy = TEnum("demo.Color", []);

		var vBase = mkVar(1, "base", intTy);
		vBase.isMutable = true;
		var vLimit = mkVar(2, "limit", intTy);
		var vRadius = mkVar(3, "r", intTy);
		var vShape = mkVar(4, "s", shapeTy);
		var vColor = mkVar(5, "c", colorTy);
		var vArg = mkVar(6, "arg0", intTy);

		var computeBody = mkExpr(EBlock([
			mkExpr(EVar(vBase, mkExpr(EConst(ICInt(10)), intTy)), TVoid),
			mkExpr(EIf(
				mkExpr(EBinOp(BOGt, mkExpr(ELocal(vLimit), intTy), mkExpr(EConst(ICInt(0)), intTy)), TBool),
				mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vBase), intTy), mkExpr(ELocal(vLimit), intTy)), intTy)), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(vBase), intTy)), TVoid)
			), TVoid)
		]), TVoid);

		var shapeBody = mkExpr(ESwitch(
			mkExpr(ELocal(vShape), shapeTy),
			[
				{
					values: [mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("demo.Shape"), TVoid), "Circle", true), TVoid), [mkExpr(ELocal(vRadius), intTy)]), shapeTy)],
					body: mkExpr(EReturn(mkExpr(ELocal(vRadius), intTy)), TVoid),
					span: sp
				},
				{
					values: [mkExpr(EField(mkExpr(ETypeExpr("demo.Shape"), TVoid), "Point", true), shapeTy)],
					body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy)), TVoid),
					span: sp
				}
			],
			null,
			true
		), TVoid);

		var colorBody = mkExpr(ESwitch(
			mkExpr(ELocal(vColor), colorTy),
			[
				{
					values: [mkExpr(EField(mkExpr(ETypeExpr("demo.Color"), TVoid), "Red", true), colorTy)],
					body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy)), TVoid),
					span: sp
				}
			],
			mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy)), TVoid),
			true
		), TVoid);

		var topLevelCls:IrClassDecl = {
			typeId: 101,
			fullName: "demo.PipelineTop",
			pack: ["demo"],
			name: "PipelineTop",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRTopLevel,
			capFlags: 0,
			classKind: CKTopLevel,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [
				{
					name: "MAX_ITEMS",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, false),
					init: mkExpr(EConst(ICInt(42)), intTy),
					declOrder: 0,
					span: sp
				},
				{
					name: "computeTotal",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{ name: "limit", ty: intTy, isOptional: false }], intTy),
					kind: IFKMethod({ args: [vLimit], retTy: intTy, body: computeBody, span: sp }),
					init: null,
					declOrder: 1,
					span: sp
				},
				{
					name: "shapeRadius",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{ name: "s", ty: shapeTy, isOptional: false }], intTy),
					kind: IFKMethod({ args: [vShape], retTy: intTy, body: shapeBody, span: sp }),
					init: null,
					declOrder: 2,
					span: sp
				},
				{
					name: "colorCode",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{ name: "c", ty: colorTy, isOptional: false }], intTy),
					kind: IFKMethod({ args: [vColor], retTy: intTy, body: colorBody, span: sp }),
					init: null,
					declOrder: 3,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};

		var counterCls:IrClassDecl = {
			typeId: 102,
			fullName: "demo.Counter",
			pack: ["demo"],
			name: "Counter",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "value",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: sp
				}
			],
			statics: [],
			declOrder: 1,
			span: sp
		};

		var unitEnum:IrEnumDecl = {
			typeId: 103,
			fullName: "demo.Color",
			pack: ["demo"],
			name: "Color",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{ name: "Red", index: 0, args: [], ty: colorTy, declOrder: 0, span: sp },
				{ name: "Green", index: 1, args: [], ty: colorTy, declOrder: 1, span: sp }
			],
			declOrder: 2,
			span: sp
		};

		var adtEnum:IrEnumDecl = {
			typeId: 104,
			fullName: "demo.Shape",
			pack: ["demo"],
			name: "Shape",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRSealed,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{ name: "Circle", index: 0, args: [vArg], ty: shapeTy, declOrder: 0, span: sp },
				{ name: "Point", index: 1, args: [], ty: shapeTy, declOrder: 1, span: sp }
			],
			declOrder: 3,
			span: sp
		};

		var mod = mkMod("demo.Pipeline", [
			IDClass(topLevelCls),
			IDClass(counterCls),
			IDEnum(unitEnum),
			IDEnum(adtEnum)
		]);
		var prog = mkProgram([mod]);
		var view = new IrView(prog);
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTDart);
		var planBuilder = new EmitPlanBuilder(TTDart, ".", null, false);
		planBuilder.addModule("demo.Pipeline", false, "demo/pipeline.dart");
		var plan = planBuilder.build();

		var compiler = new DartCompiler();
		var tastProg = compiler.emitProgramViaTast(view, ownership, plan);
		assert(tastProg.target == TTDart, "emitProgramViaTast sets target TTDart");
		assert(tastProg.files.length == 1, "emitProgramViaTast emits 1 file");

		var dartCode = compiler.emitModuleViaTast(mod, view, ownership, plan);
		assert(contains(dartCode, "const int MAX_ITEMS = 42;"), "DartAstPasses promotes scalar DConst to const, got:\n" + dartCode);
		assert(contains(dartCode, "final int base_ = 10;"), "DartAstPasses infers final on never-reassigned local, got:\n" + dartCode);
		assert(contains(dartCode, "class Counter"), "emitModuleViaTast emits Counter class");
		assert(contains(dartCode, "sealed class Shape"), "emitModuleViaTast emits sealed ADT enum Shape");
		assert(contains(dartCode, "case Circle(arg0: final r):"), "emitModuleViaTast emits Dart 3 object pattern for sealed ADT");
		assert(contains(dartCode, "case Point():"), "emitModuleViaTast emits Dart 3 unit variant pattern for sealed ADT");
		assert(contains(dartCode, "enum Color"), "emitModuleViaTast emits unit enum Color");
		assert(contains(dartCode, "case Color.Red:"), "emitModuleViaTast emits Color.Red without parens");
	}

	static function endsWith(s:String, suffix:String):Bool {
		return s.length >= suffix.length && s.substr(s.length - suffix.length) == suffix;
	}
}

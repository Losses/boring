package brbr.targets.kotlin;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.Pipeline;
import brbr.policy.Destination.DestinationRole;
import brbr.policy.LoweredValue.Presence;
import brbr.targets.kotlin.KotlinComparisonPlan.KotlinCmpOp;
import brbr.targets.kotlin.ast.KotlinExt;
import brbr.tast.CoreAst;

/**
 * Comprehensive unit and end-to-end test suite for the pure Boring Kotlin
 * backend (`KotlinType`, `KotlinCoerce`, `KotlinNameEscape`, `KotlinRuntime`,
 * `KotlinComparisonPlan`, `KotlinAccessGrants`, `KotlinImports`, `KotlinDecl`,
 * `KotlinExpr`, and `KotlinCompiler`).
 */
class KotlinBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}


	public static function main():Void {
		#if sys
		var args = Sys.args();
		var i = 0;
		while (i < args.length) {
			if (args[i] == "--dump-kotlin" && i + 1 < args.length) {
				dumpNativeKotlinProgram(args[i + 1]);
				return;
			}
			i = i + 1;
		}
		#end

		testTypeMappings();
		testCoercionPresence();
		testNameEscape();
		testMathRoundHalfUp();
		testClassAndLoopsEmission();
		testDataClassEmission();
		testEnumAndWhenPatternEmission();
		testNullSafetyAndNarrowing();
		testComparisonPlan();
		testAccessGrants();
		testDemandDrivenRuntimeShims();
		testPackageDepsAndHelpers();
		testEnumIndexSwitchEmission();
		testLogTraceLowering();
		testGenericComparableBound();
		testSortedTableRuntimeImportRouting();
		testStdAndTypeStaticLowering();
		testIntToFloatCallArgCoercion();
		testMathMixedFloatIntAndPow();
		testStringToolsIsSpaceInline();
		testArrayInsertAndMapBuilderRef();
		testMultiModuleTiqianFixes();
		testBareEnumCtorQualification();
		testNullableLocalFieldDereference();
		testWidenedNullableReturnCallAssertedNonNull();
		testHeterogeneousListAndIfWidenedToCommonInterface();
		testNullableListElementAssertedNonNull();
		testNullCheckedParamWidenedToNullable();
		testArithmeticPrecedenceParenthesization();
		testStringSplitEmptySeparatorUsesCharMap();
		testDataClassComparatorRejectsNestedUnorderedField();
		testStringConcatKeepsNullableOperandWithoutBangBang();
		testNullableListIndexedAssignAutoGrows();
		testBitwiseCompoundAssignUsesKotlinInfix();
		testSortedSetTableOverridesToString();
		testSortedTableRuntimeSupport();
		testComputedGetterOnlyFieldEmitsPropertyFacade();
		testComparableDataClassSkipsComputedGetterAndImplementsComparable();
		testExpectErrEqualsFloatAndResultGating();
		testParityPerfCodegenFixes();
		testWaveBKotlinFixes();
		testLargeStaticChunking();
		testRawIntArrayObjectLookupAndSingleKeyTables();
		testSmallRawIntArrayAndBuilderCmpCache();
		testArrayComprehensionAndFromCharCode();
		testOptionalDefaultCtorArgsAndHexParseInt();
		testResultSwitchSingleEval();
		testMultiCatchWithStringBranch();
		testMathMaxMinNonLiteralIntCoercion();
		testFloat32CompoundAssignCachesImpureLvalue();
		testArraySliceSingleEvalArgs();
		testBytesMethodsSingleEvalAndOrder();
		testValueClassScopeIsolation();
		testWidenedNullableCtorFieldChecksReturnArgs();
		testCrossModuleInternalTypeAliasDowngrade();
		testNullableArraySliceAndNegIntMinLowering();
		testKotlinEnumParamAuditFixes();
		testKotlinMutableLocalNamesRestored();
		testKotlinSameBlockShadowing();

		HostIo.printLine("KotlinBackendTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "KotlinBackendTests failed: " + Std.string(failed);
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

	static function assertEq(actual:String, expected:String, label:String):Void {
		if (actual == expected) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			HostIo.printLine("FAIL: " + label + " | expected=" + expected + " | actual=" + actual);
		}
	}

	static function contains(haystack:String, needle:String):Bool {
		return haystack.indexOf(needle) >= 0;
	}

	static function span(fileIdx:Int, line:Int):IrSpan {
		return {fileIdx: fileIdx, start: line * 10, end: line * 10 + 5, line: line, col: 1};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, line:Int = 1):IrExpr {
		return {kind: kind, ty: ty, span: span(0, line), floatRole: FRNone, useMode: UMRead};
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

	static function mkCtx(outDir:String = "/tmp/kt-out", ?defines:Array<{key:String, value:String}>):CompileContext {
		var ctx = new CompileContext({
			targetName: "kotlin",
			outDir: outDir,
			sourceRoots: ["src"]
		});
		ctx.defines.push({key: "runtime-import", value: "brbr.rt"});
		ctx.defines.push({key: "runtime-emit", value: "rt"});
		if (defines != null) {
			var i = 0;
			while (i < defines.length) {
				ctx.defines.push({key: defines[i].key, value: defines[i].value});
				i = i + 1;
			}
		}
		return ctx;
	}

	static function mkEmptyProgram(modules:Array<IrModule>):IrProgram {
		return {
			formatVersion: 1,
			modules: modules,
			mainModule: null,
			mainType: null
		};
	}

	static function buildView(modules:Array<IrModule>):IrView {
		var classes:Array<IrClassDecl> = [];
		var enums:Array<IrEnumDecl> = [];
		var mi = 0;
		while (mi < modules.length) {
			var di = 0;
			while (di < modules[mi].decls.length) {
				switch (modules[mi].decls[di]) {
					case IDClass(cls): classes.push(cls);
					case IDInterface(iface): classes.push(iface);
					case IDEnum(en): enums.push(en);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return new IrView({
			formatVersion: 1,
			modules: modules,
			mainModule: null,
			mainType: null
		});
	}

	static function emitToSink(modules:Array<IrModule>, ?defines:Array<{key:String, value:String}>):{sink:EmitSink, ctx:CompileContext} {
		var view = buildView(modules);
		var ctx = mkCtx("out/kt", defines);
		var sink = new EmitSink();
		var backend = KotlinCompiler.backend();
		assertEq(backend.name, "kotlin", "backend name is kotlin");
		backend.emit(view, ctx, sink);
		return {sink: sink, ctx: ctx};
	}

	// ------------------------------------------------------------------
	// 1. Type mappings
	// ------------------------------------------------------------------

	static function testTypeMappings():Void {
		var view = new IrView(mkEmptyProgram([]));
		var lower = new brbr.targets.kotlin.lower.KotlinLowerType(view, null, false);
		var print = function(t:IrType):String {
			return brbr.targets.kotlin.ast.KotlinPrinterType.printType(lower.lowerType(t));
		};

		assertEq(print(TVoid), "Unit", "TVoid -> Unit");
		assertEq(print(TBool), "Boolean", "TBool -> Boolean");
		assertEq(print(TInt(32)), "Int", "TInt -> Int");
		assertEq(print(TFloat(FRValue)), "Double", "TFloat f64 -> Double");
		assertEq(print(TString), "String", "TString -> String");
		assertEq(print(TNull(TString)), "String?", "TNull(String) -> String?");
		assertEq(print(TClass("Array", [TInt(32)])), "MutableList<Int>", "Array<Int> -> MutableList<Int>");
		assertEq(
			print(TAbstract("std.ReadOnlyArray", [TString], TClass("Array", [TString]))),
			"List<String>",
			"ReadOnlyArray<String> -> List<String>"
		);
		assertEq(
			print(TAbstract("haxe.ds.Map", [TString, TInt(32)], TVoid)),
			"MutableMap<String, Int>",
			"Map<String,Int> -> MutableMap<String, Int>"
		);
		assertEq(print(TAbstract("haxe.Int64", [], TInt(64))), "Long", "Int64 -> Long");
		assertEq(print(TClass("haxe.io.Bytes", [])), "ByteArray", "Bytes -> ByteArray");
		assertEq(print(TClass("std.StringBuf", [])), "StringBuilder", "StringBuf -> StringBuilder");

		var lowerF32 = new brbr.targets.kotlin.lower.KotlinLowerType(view, null, true);
		assertEq(brbr.targets.kotlin.ast.KotlinPrinterType.printType(lowerF32.lowerType(TFloat(FRValue))), "Float", "TFloat f32 -> Float");
	}

	// ------------------------------------------------------------------
	// 2. Presence coercion (KotlinCoerce)
	// ------------------------------------------------------------------

	static function testCoercionPresence():Void {
		var coercer = new KotlinCoerce(mkCtx());
		assertEq(
			coercer.coerce({text: "flag", storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, span: null}, {type: null, admitsAbsence: false, role: Condition, errorSlot: null}),
			"flag == true",
			"Condition + MaybeAbsent appends == true"
		);
		assertEq(
			coercer.coerce({text: "n", storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, span: null}, {type: null, admitsAbsence: false, role: ArithmeticOperand, errorSlot: null}),
			"n!!",
			"ArithmeticOperand + MaybeAbsent appends !!"
		);
		assertEq(
			coercer.coerce({text: "a + b", storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, span: null}, {type: null, admitsAbsence: false, role: ArithmeticOperand, errorSlot: null}),
			"(a + b)!!",
			"non-atomic ArithmeticOperand wraps in parens before !!"
		);
		assertEq(
			coercer.coerce({text: "obj", storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, span: null}, {type: null, admitsAbsence: false, role: Receiver("Property"), errorSlot: null}),
			"obj?.",
			"Property Receiver + MaybeAbsent emits ?."
		);
		assertEq(
			coercer.coerce({text: "obj", storage: null, presence: Present, errorDomain: null, unit: null, origin: null, span: null}, {type: null, admitsAbsence: false, role: Receiver("Property"), errorSlot: null}),
			"obj.",
			"Property Receiver + Present emits ."
		);
		assertEq(
			coercer.coerce({text: "s", storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, span: null}, {type: null, admitsAbsence: true, role: Return(""), errorSlot: null}),
			"s",
			"Return admitting absence preserves nullable"
		);
		assert(KotlinCoerce.isAtomicAppendTarget("foo.bar()"), "foo.bar() is atomic");
		assert(!KotlinCoerce.isAtomicAppendTarget("a + b"), "a + b is not atomic");
		assert(coercer.records.length >= 4, "coercer recorded events");
	}

	// ------------------------------------------------------------------
	// 3. Keyword escaping
	// ------------------------------------------------------------------

	static function testNameEscape():Void {
		assertEq(KotlinNameEscape.escape("val"), "`val`", "escape val");
		assertEq(KotlinNameEscape.escape("when"), "`when`", "escape when");
		assertEq(KotlinNameEscape.escape("in"), "`in`", "escape in");
		assertEq(KotlinNameEscape.escape("object"), "`object`", "escape object");
		assertEq(KotlinNameEscape.escape("count"), "count", "do not escape count");
	}

	// ------------------------------------------------------------------
	// 4. Math.round half-up semantics
	// ------------------------------------------------------------------

	static function testMathRoundHalfUp():Void {
		assertEq(
			KotlinRuntime.mathRoundExpr("x", false),
			"kotlin.math.floor(x + 0.5).toInt()",
			"Math.round f64 uses floor(x + 0.5).toInt()"
		);
		assertEq(
			KotlinRuntime.mathRoundExpr("x", true),
			"kotlin.math.floor(x + 0.5f).toInt()",
			"Math.round f32 uses floor(x + 0.5f).toInt()"
		);

		var xVar = mkVar(1, "x", TFloat(FRValue));
		var roundCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Math"), TVoid), "round", true), TVoid),
				[mkExpr(ELocal(xVar), TFloat(FRValue))]
			),
			TInt(32)
		);
		var cls = mkSimpleClass("app.MathUtil", "MathUtil", [], [
			mkMethod("roundHalfUp", true, [xVar], TInt(32), mkExpr(EReturn(roundCall), TVoid))
		]);
		var res = emitToSink([{name: "app.MathUtil", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}]);
		var content = res.sink.get("app/MathUtil.kt");
		assert(content != null, "MathUtil.kt emitted");
		assert(contains(content, "kotlin.math.floor(x + 0.5).toInt()"), "emitted Math.round uses half-up floor");
		assert(!contains(content, "kotlin.math.round("), "does not use kotlin.math.round");
	}

	// ------------------------------------------------------------------
	// 5. Classes, loops, division, lists
	// ------------------------------------------------------------------

	static function testClassAndLoopsEmission():Void {
		var nVar = mkVar(10, "n", TInt(32));
		var accVar = mkVar(11, "acc", TInt(32), true);
		var iVar = mkVar(12, "i", TInt(32), true);
		var body = mkExpr(
			EBlock([
				mkExpr(EVar(accVar, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
				mkExpr(
					ERangeFor(
						iVar,
						mkExpr(EConst(ICInt(0)), TInt(32)),
						mkExpr(ELocal(nVar), TInt(32)),
						mkExpr(
							EBinOp(
								BOAssignOp(BOAdd),
								mkExpr(ELocal(accVar), TInt(32)),
								mkExpr(ELocal(iVar), TInt(32))
							),
							TInt(32)
						)
					),
					TVoid
				),
				mkExpr(EReturn(mkExpr(ELocal(accVar), TInt(32))), TVoid)
			]),
			TVoid
		);
		var cls = mkSimpleClass("app.Counter", "Counter", [], [
			mkMethod("sumTo", true, [nVar], TInt(32), body)
		]);
		var res = emitToSink([{name: "app.Counter", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}]);
		var kt = res.sink.get("app/Counter.kt");
		assert(kt != null, "Counter.kt emitted");
		assert(contains(kt, "package app"), "Counter package directive");
		assert(contains(kt, "object Counter {"), "all-static class emits object");
		assert(contains(kt, "for (i in 0 until n)"), "ERangeFor emits until loop");
		assert(contains(kt, "acc += i"), "BOAssignOp(BOAdd) emits +=");
	}

	// ------------------------------------------------------------------
	// 6. Data class emission & comparator
	// ------------------------------------------------------------------

	static function testDataClassEmission():Void {
		var xArg = mkVar(20, "x", TInt(32));
		var yArg = mkVar(21, "y", TInt(32));
		var cls:IrClassDecl = {
			typeId: 2,
			fullName: "app.Point",
			pack: ["app"],
			name: "Point",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: mkMethod("new", false, [xArg, yArg], TVoid, mkExpr(EBlock([]), TVoid)),
			fields: [
				mkVarField("x", TInt(32), false, true),
				mkVarField("y", TInt(32), false, true)
			],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};
		var res = emitToSink([{name: "app.Point", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}]);
		var kt = res.sink.get("app/Point.kt");
		assert(kt != null, "Point.kt emitted");
		assert(contains(kt, "data class Point(val x: Int, val y: Int)"), "emits Kotlin data class");
		assert(contains(kt, "fun comparePoint(a: Point, b: Point): Int"), "emits comparePoint comparator");
	}

	// ------------------------------------------------------------------
	// 7. Sealed enum & when pattern matching
	// ------------------------------------------------------------------

	static function testEnumAndWhenPatternEmission():Void {
		var shapeEnum:IrEnumDecl = {
			typeId: 3,
			fullName: "app.Shape",
			pack: ["app"],
			name: "Shape",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Point", index: 0, args: [], ty: TEnum("app.Shape", []), declOrder: 0, span: span(0, 1)},
				{name: "Circle", index: 1, args: [mkVar(30, "radius", TFloat(FRValue))], ty: TEnum("app.Shape", []), declOrder: 1, span: span(0, 2)}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var sVar = mkVar(31, "s", TEnum("app.Shape", []));
		var areaSwitch = mkExpr(
			ESwitch(
				mkExpr(ELocal(sVar), TEnum("app.Shape", [])),
				[
					{
						values: [mkExpr(EField(mkExpr(ETypeExpr("app.Shape"), TVoid), "Point", true), TEnum("app.Shape", []))],
						body: mkExpr(EReturn(mkExpr(EConst(ICFloat("0.0")), TFloat(FRValue))), TVoid),
						span: span(0, 5)
					},
					{
						values: [mkExpr(EField(mkExpr(ETypeExpr("app.Shape"), TVoid), "Circle", true), TEnum("app.Shape", []))],
						body: mkExpr(
							EReturn(
								mkExpr(
									EEnumParameter(mkExpr(ELocal(sVar), TEnum("app.Shape", [])), "app.Shape", "Circle", 0),
									TFloat(FRValue)
								)
							),
							TVoid
						),
						span: span(0, 6)
					}
				],
				null,
				true
			),
			TVoid
		);
		var helper = mkSimpleClass("app.ShapeOps", "ShapeOps", [], [
			mkMethod("measure", true, [sVar], TFloat(FRValue), areaSwitch)
		]);

		var res = emitToSink([
			{name: "app.Shape", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDEnum(shapeEnum)], dataTables: [], span: span(0, 1)},
			{name: "app.ShapeOps", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(helper)], dataTables: [], span: span(0, 1)}
		]);
		var enumKt = res.sink.get("app/Shape.kt");
		var opsKt = res.sink.get("app/ShapeOps.kt");
		assert(enumKt != null && contains(enumKt, "sealed interface Shape"), "emits sealed interface Shape");
		assert(opsKt != null && contains(opsKt, "when (s)"), "emits when (s)");
		assert(opsKt != null && contains(opsKt, "Shape.Point ->"), "matches data object Point");
		assert(opsKt != null && contains(opsKt, "is Shape.Circle ->"), "matches data class Circle with is");
	}

	// ------------------------------------------------------------------
	// 8. Null safety & smart-cast narrowing
	// ------------------------------------------------------------------

	static function testNullSafetyAndNarrowing():Void {
		var maybeName = mkVar(40, "name", TNull(TString));
		var body = mkExpr(
			EBlock([
				mkExpr(
					EIf(
						mkExpr(EBinOp(BONotEq, mkExpr(ELocal(maybeName), TNull(TString)), mkExpr(EConst(ICNull), TNull(TString))), TBool),
						mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(maybeName), TNull(TString)), "length", false), TInt(32))), TVoid),
						mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid)
					),
					TVoid
				)
			]),
			TVoid
		);
		var cls = mkSimpleClass("app.NullDemo", "NullDemo", [], [
			mkMethod("safeLen", true, [maybeName], TInt(32), body)
		]);
		var res = emitToSink([{name: "app.NullDemo", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}]);
		var kt = res.sink.get("app/NullDemo.kt");
		assert(kt != null, "NullDemo.kt emitted");
		assert(contains(kt, "if (name != null)"), "null check emitted");
		assert(contains(kt, "return name.length"), "smart-cast narrowed name.length without ?.");
	}

	// ------------------------------------------------------------------
	// 9. Comparison plan
	// ------------------------------------------------------------------

	static function testComparisonPlan():Void {
		var view = new IrView(mkEmptyProgram([]));
		var ctx = mkCtx();
		var state = new KotlinEmissionState();
		var imports = new KotlinImports("app.Cmp", state, ctx);
		var plan = new KotlinComparisonPlan(imports, view.symtab, ctx);

		var intOp = plan.operationForType(TInt(32));
		var strOp = plan.operationForType(TString);
		assert(intOp != null, "Int comparison op available");
		assert(strOp != null, "String comparison op available");
		assert(contains(plan.render(intOp, "a", "b", 0), "compareTo"), "Int compare renders compareTo");
		assert(contains(plan.render(strOp, "a", "b", 0), "compareTo"), "String compare renders compareTo");
	}

	// ------------------------------------------------------------------
	// 10. JVM access grants widening
	// ------------------------------------------------------------------

	static function testAccessGrants():Void {
		var privHelper = mkMethod("make", true, [], TInt(32), mkExpr(EReturn(mkExpr(EConst(ICInt(42)), TInt(32))), TVoid));
		privHelper.isPublic = false;
		var pubHelper = mkMethod("pubMake", true, [], TInt(32), mkExpr(EReturn(mkExpr(EConst(ICInt(1)), TInt(32))), TVoid));
		var cls = mkSimpleClass("app.Defaults", "Defaults", [], [privHelper, pubHelper]);
		var view = buildView([{name: "app.Defaults", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}]);
		var grants = new KotlinAccessGrants();
		grants.collect(view, [
			{modulePath: "app", className: "Defaults", methodName: "make"},
			{modulePath: "app", className: "Defaults", methodName: "pubMake"}
		]);
		assert(grants.isWidened(cls, "make"), "private static referenced by default is widened");
		assert(!grants.isWidened(cls, "pubMake"), "public static does not need widening");
	}

	// ------------------------------------------------------------------
	// 11. Demand-driven runtime shim emission
	// ------------------------------------------------------------------

	static function testDemandDrivenRuntimeShims():Void {
		var logCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Console"), TVoid), "log", true), TVoid),
				[mkExpr(EConst(ICString("hello")), TString)]
			),
			TVoid
		);
		var cls = mkSimpleClass("app.Greeter", "Greeter", [], [
			mkMethod("greet", true, [], TVoid, logCall)
		]);
		var res = emitToSink([{name: "app.Greeter", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}]);
		assert(res.sink.get("rt/Console.kt") != null, "Console.kt emitted on demand");
		assert(res.sink.get("rt/BytesBuffer.kt") == null, "BytesBuffer.kt omitted when unused");
		assert(res.sink.get("rt/Env.kt") == null, "Env.kt omitted when unused");
		assert(res.sink.get("rt/Process.kt") == null, "Process.kt omitted when unused");
	}

	// ------------------------------------------------------------------
	// 12. PackageDependencies, KotlinTestBinding, paths
	// ------------------------------------------------------------------

	static function testPackageDepsAndHelpers():Void {
		var deps = new PackageDependencies();
		deps.loadFromText("ext.MathLib\tcom.example.math\n");
		assert(deps.provides("ext.MathLib"), "provides ext.MathLib");
		assertEq(deps.packageOf("ext.MathLib"), "com.example.math", "packageOf matches");
		assert(!deps.provides("app.Local"), "does not provide app.Local");

		assert(KotlinTestBinding.isTestPlatformExtern("std.Test"), "std.Test is test platform extern");
		assert(KotlinTestBinding.isTestExternModule("std.Test", "equalsInt"), "equalsInt recognized");
		assertEq(KotlinCompiler.modulePath("app.sub.Main"), "app/sub/Main.kt", "modulePath format");
		assertEq(
			KotlinCompiler.computeRelativePath("out/main", "out/test/app/Foo.kt"),
			"../test/app/Foo.kt",
			"computeRelativePath navigates sibling dirs"
		);
	}

	// ------------------------------------------------------------------
	// 13. QC regressions: enum_index switch, Log.trace, Comparable<T>
	// ------------------------------------------------------------------

	static function testEnumIndexSwitchEmission():Void {
		var fwEnum:IrEnumDecl = {
			typeId: 200,
			fullName: "boring.FloatWidth",
			pack: ["boring"],
			name: "FloatWidth",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "F64", index: 0, args: [], ty: TEnum("boring.FloatWidth", []), declOrder: 0, span: span(0, 1)},
				{name: "F32", index: 1, args: [], ty: TEnum("boring.FloatWidth", []), declOrder: 1, span: span(0, 2)},
				{name: "F16", index: 2, args: [], ty: TEnum("boring.FloatWidth", []), declOrder: 2, span: span(0, 3)}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var wVar = mkVar(201, "w", TEnum("boring.FloatWidth", []));
		var subj = mkExpr(EEnumIndex(mkExpr(ELocal(wVar), TEnum("boring.FloatWidth", []))), TInt(32));
		var cases:Array<IrSwitchCase> = [
			{values: [mkExpr(EEnumIndex(mkExpr(EConst(ICInt(0)), TInt(32))), TEnum("boring.FloatWidth", []))], body: mkExpr(EConst(ICInt(64)), TInt(32)), span: span(0, 1)},
			{values: [mkExpr(EEnumIndex(mkExpr(EConst(ICInt(1)), TInt(32))), TEnum("boring.FloatWidth", []))], body: mkExpr(EConst(ICInt(32)), TInt(32)), span: span(0, 2)},
			{values: [mkExpr(EEnumIndex(mkExpr(EConst(ICInt(2)), TInt(32))), TEnum("boring.FloatWidth", []))], body: mkExpr(EConst(ICInt(16)), TInt(32)), span: span(0, 3)}
		];
		var widthFn = mkMethod("widthBits", true, [wVar], TInt(32), mkExpr(EReturn(mkExpr(ESwitch(subj, cases, null, true), TInt(32))), TVoid));
		var cls = mkSimpleClass("boring.QcMain", "QcMain", [], [widthFn]);
		var res = emitToSink([
			{name: "boring.FloatWidth", fileIdx: 0, filePath: "src/boring/FloatWidth.hx", imports: [], decls: [IDEnum(fwEnum)], dataTables: [], span: span(0, 1)},
			{name: "boring.QcMain", fileIdx: 0, filePath: "src/boring/QcMain.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var kt = res.sink.get("boring/QcMain.kt");
		assert(kt != null, "QcMain.kt emitted");
		var code = kt != null ? kt : "";
		assert(contains(code, "when (w) {"), "enum_index switch matches enum value directly");
		assert(contains(code, "FloatWidth.F64 -> 64"), "case 0 lowered to FloatWidth.F64");
		assert(contains(code, "FloatWidth.F32 -> 32"), "case 1 lowered to FloatWidth.F32");
		assert(contains(code, "FloatWidth.F16 -> 16"), "case 2 lowered to FloatWidth.F16");
		assert(!contains(code, ".ordinal"), "no invalid .ordinal in enum switch");
	}

	static function testLogTraceLowering():Void {
		var haxeLogCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("haxe.Log"), TVoid), "trace", true), TVoid),
				[mkExpr(EConst(ICInt(112)), TInt(32))]
			),
			TVoid
		);
		var shortLogCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Log"), TVoid), "trace", true), TVoid),
				[mkExpr(EConst(ICString("ok")), TString)]
			),
			TVoid
		);
		var cls = mkSimpleClass("app.TraceCheck", "TraceCheck", [], [
			mkMethod("run", true, [], TVoid, mkExpr(EBlock([haxeLogCall, shortLogCall]), TVoid))
		]);
		var res = emitToSink([
			{name: "app.TraceCheck", fileIdx: 0, filePath: "src/app/TraceCheck.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var kt = res.sink.get("app/TraceCheck.kt");
		assert(kt != null, "TraceCheck.kt emitted");
		var code = kt != null ? kt : "";
		assert(contains(code, "println(112)"), "haxe.Log.trace lowered to println");
		assert(contains(code, "println(\"ok\")"), "Log.trace lowered to println");
		assert(!contains(code, "import Log"), "no bogus import Log");
		assert(!contains(code, "import haxe.Log"), "no bogus import haxe.Log");
		assert(!contains(code, "Log.trace"), "no raw Log.trace call left");
	}

	static function testGenericComparableBound():Void {
		var tParam = TParam({name: "T", ownerId: 1, constraints: []});
		var xVar = mkVar(210, "x", tParam);
		var loVar = mkVar(211, "lo", tParam);
		var cmpExpr = mkExpr(
			EBinOp(BOGtEq, mkExpr(ELocal(xVar), tParam), mkExpr(ELocal(loVar), tParam)),
			TBool
		);
		var withinFn = mkMethod("within", true, [xVar, loVar], TBool, mkExpr(EReturn(cmpExpr), TVoid));
		var cls = mkSimpleClass("std.ArithCheck", "ArithCheck", [], [withinFn]);
		var res = emitToSink([
			{name: "std.ArithCheck", fileIdx: 0, filePath: "src/std/ArithCheck.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var kt = res.sink.get("std/ArithCheck.kt");
		assert(kt != null, "ArithCheck.kt emitted");
		var code = kt != null ? kt : "";
		assert(contains(code, "fun <T : Comparable<T>> within("), "ordered generic param gets Comparable<T> bound");
	}

	static function testSortedTableRuntimeImportRouting():Void {
		var state = new KotlinEmissionState();
		var ctx = new CompileContext(
			{targetName: "kotlin", outDir: "out", sourceRoots: []},
			[{key: "runtime-import", value: "brbr.rt"}, {key: "runtime-emit", value: "brbr/rt"}]
		);
		var imports = new KotlinImports("app.Demo", state, ctx);
		imports.requireType("SortedMap", "SortedMap");
		imports.requireType("SortedSet", "SortedSet");
		imports.requireType("std.SortedMap", "SortedMapTable");
		imports.requireType("compareStrings", "compareStrings");
		imports.requireType("mapBuilder", "mapBuilder");
		var rendered = imports.render();
		assert(contains(rendered, "import brbr.rt.SortedMap"), "SortedMap routed to runtime package");
		assert(contains(rendered, "import brbr.rt.SortedSet"), "SortedSet routed to runtime package");
		assert(contains(rendered, "import brbr.rt.SortedMapTable"), "SortedMapTable routed to runtime package");
		assert(contains(rendered, "import brbr.rt.compareStrings"), "compareStrings routed to runtime package");
		assert(contains(rendered, "import brbr.rt.mapBuilder"), "mapBuilder routed to runtime package");
		assert(state.isShimUsed("std.SortedMap"), "std.SortedMap shim marked used");
	}

	static function testStdAndTypeStaticLowering():Void {
		var xVar = mkVar(220, "x", TString);
		var isCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Std"), TVoid), "isOfType", true), TVoid), [mkExpr(ELocal(xVar), TString), mkExpr(ETypeExpr("String"), TVoid)]),
			TBool
		);
		var nameCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Type"), TVoid), "enumConstructor", true), TVoid), [mkExpr(ELocal(xVar), TString)]),
			TString
		);
		var f1 = mkMethod("check", true, [xVar], TBool, mkExpr(EReturn(isCall), TVoid));
		var f2 = mkMethod("ctorName", true, [xVar], TString, mkExpr(EReturn(nameCall), TVoid));
		var cls = mkSimpleClass("app.MetaUtil", "MetaUtil", [], [f1, f2]);
		var res = emitToSink([
			{name: "app.MetaUtil", fileIdx: 0, filePath: "src/app/MetaUtil.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var kt = res.sink.get("app/MetaUtil.kt");
		assert(kt != null, "MetaUtil.kt emitted");
		var code = kt != null ? kt : "";
		assert(contains(code, "x is String"), "Std.isOfType lowers to Kotlin is");
		assert(contains(code, "x.name"), "Type.enumConstructor lowers to .name");
	}

	static function testIntToFloatCallArgCoercion():Void {
		var aParam = mkVar(230, "a", TFloat(FRValue));
		var calleeTy = TFn([{name: "a", ty: TFloat(FRValue), isOptional: false}], TFloat(FRValue));
		var callExpr = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("app.MathBox"), TVoid), "scale", true), calleeTy), [mkExpr(EConst(ICInt(16)), TInt(32))]),
			TFloat(FRValue)
		);
		var scaleFn = mkMethod("scale", true, [aParam], TFloat(FRValue), mkExpr(EReturn(mkExpr(ELocal(aParam), TFloat(FRValue))), TVoid));
		var runFn = mkMethod("run", true, [], TFloat(FRValue), mkExpr(EReturn(callExpr), TVoid));
		var cls = mkSimpleClass("app.MathBox", "MathBox", [], [scaleFn, runFn]);
		var res = emitToSink([
			{name: "app.MathBox", fileIdx: 0, filePath: "src/app/MathBox.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var kt = res.sink.get("app/MathBox.kt");
		assert(kt != null, "MathBox.kt emitted");
		var code = kt != null ? kt : "";
		assert(contains(code, "scale(16.0)"), "Int literal arg coerced to Double literal 16.0");
	}

	static function testMathMixedFloatIntAndPow():Void {
		var x = mkVar(240, "x", TFloat(FRValue));
		var maxCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TVoid), "max", true), TVoid), [
				mkExpr(ELocal(x), TFloat(FRValue)),
				mkExpr(EConst(ICInt(0)), TInt(32))
			]),
			TFloat(FRValue)
		);
		var powCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TVoid), "pow", true), TVoid), [
				mkExpr(EConst(ICInt(2)), TInt(32)),
				mkExpr(ELocal(x), TFloat(FRValue))
			]),
			TFloat(FRValue)
		);
		var cls = mkSimpleClass("app.MathMixed", "MathMixed", [], [
			mkMethod("clamp", true, [x], TFloat(FRValue), mkExpr(EReturn(maxCall), TVoid)),
			mkMethod("power", true, [x], TFloat(FRValue), mkExpr(EReturn(powCall), TVoid))
		]);
		var res = emitToSink([
			{name: "app.MathMixed", fileIdx: 0, filePath: "src/app/MathMixed.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/MathMixed.kt");
		assert(code != null, "MathMixed.kt emitted");
		var c = code != null ? code : "";
		assert(contains(c, "kotlin.math.max(x, 0.0)"), "Math.max coerces Int literal alongside Double");
		assert(contains(c, "java.lang.Math.pow(2.0, x)"), "Math.pow lowers to java.lang.Math.pow with Double args");
	}

	static function testStringToolsIsSpaceInline():Void {
		var s = mkVar(241, "s", TString);
		var i = mkVar(242, "i", TInt(32));
		var call = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("StringTools"), TVoid), "isSpace", true), TVoid), [
				mkExpr(ELocal(s), TString),
				mkExpr(ELocal(i), TInt(32))
			]),
			TBool
		);
		var cls = mkSimpleClass("app.SpaceCheck", "SpaceCheck", [], [
			mkMethod("check", true, [s, i], TBool, mkExpr(EReturn(call), TVoid))
		]);
		var res = emitToSink([
			{name: "app.SpaceCheck", fileIdx: 0, filePath: "src/app/SpaceCheck.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/SpaceCheck.kt");
		assert(code != null, "SpaceCheck.kt emitted");
		var c = code != null ? code : "";
		assert(contains(c, "getOrNull(i)"), "StringTools.isSpace lowers inline using getOrNull");
		assert(!contains(c, "import brbr.rt.StringTools"), "StringTools.isSpace emits no runtime StringTools import");
	}

	static function testArrayInsertAndMapBuilderRef():Void {
		var arr = mkVar(243, "arr", TClass("Array", [TInt(32)]));
		var insCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(arr), TClass("Array", [TInt(32)])), "insert", false), TVoid), [
				mkExpr(EConst(ICInt(0)), TInt(32)),
				mkExpr(EConst(ICInt(42)), TInt(32))
			]),
			TVoid
		);
		var mbCall = mkExpr(
			ECall(mkExpr(ETypeExpr("mapBuilder"), TVoid), [mkExpr(ETypeExpr("compareStrings"), TVoid)]),
			TVoid
		);
		var cls = mkSimpleClass("app.ColUtil", "ColUtil", [], [
			mkMethod("ins", true, [arr], TVoid, insCall),
			mkMethod("mk", true, [], TVoid, mbCall)
		]);
		var res = emitToSink([
			{name: "app.ColUtil", fileIdx: 0, filePath: "src/app/ColUtil.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/ColUtil.kt");
		assert(code != null, "ColUtil.kt emitted");
		var c = code != null ? code : "";
		assert(contains(c, "__ins_l.add(__ins_i, 42)"), "Array.insert lowers to clamped MutableList.add(pos, item)");
		assert(contains(c, "mapBuilder(::compareStrings)"), "mapBuilder wraps compareStrings as function ref");
	}

	static function testBareEnumCtorQualification():Void {
		var modeEnum:IrEnumDecl = {
			typeId: 244,
			fullName: "app.WrapMode",
			pack: ["app"],
			name: "WrapMode",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "AutoWrap", index: 0, args: [], ty: TEnum("app.WrapMode", []), declOrder: 0, span: span(0, 1)},
				{name: "Manual", index: 1, args: [], ty: TEnum("app.WrapMode", []), declOrder: 1, span: span(0, 2)}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var m = mkVar(245, "m", TEnum("app.WrapMode", []));
		var eq = mkExpr(
			EBinOp(BOEq, mkExpr(ELocal(m), TEnum("app.WrapMode", [])), mkExpr(ETypeExpr("AutoWrap"), TVoid)),
			TBool
		);
		var cls = mkSimpleClass("app.WrapCheck", "WrapCheck", [], [
			mkMethod("isAuto", true, [m], TBool, mkExpr(EReturn(eq), TVoid))
		]);
		var res = emitToSink([
			{name: "app.WrapMode", fileIdx: 0, filePath: "src/app/WrapMode.hx", imports: [], decls: [IDEnum(modeEnum)], dataTables: [], span: span(0, 1)},
			{name: "app.WrapCheck", fileIdx: 1, filePath: "src/app/WrapCheck.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/WrapCheck.kt");
		assert(code != null, "WrapCheck.kt emitted");
		var c = code != null ? code : "";
		assert(contains(c, "m == WrapMode.AutoWrap"), "bare enum ctor qualified against peer enum type");
	}

	static function testNullableLocalFieldDereference():Void {
		var boxTy = TClass("app.ItemBox", []);
		var itemCls = mkSimpleClass("app.ItemBox", "ItemBox", [mkVarField("label", TString, false, true)], []);
		var b = mkVar(246, "b", boxTy);
		var body = mkExpr(EBlock([
			mkExpr(EVar(b, mkExpr(EConst(ICNull), TNull(boxTy))), TVoid),
			mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(b), boxTy), "label", false), TString)), TVoid)
		]), TVoid);
		var cls = mkSimpleClass("app.UseBox", "UseBox", [], [
			mkMethod("read", true, [], TString, body)
		]);
		var res = emitToSink([
			{name: "app.ItemBox", fileIdx: 0, filePath: "src/app/ItemBox.hx", imports: [], decls: [IDClass(itemCls)], dataTables: [], span: span(0, 1)},
			{name: "app.UseBox", fileIdx: 1, filePath: "src/app/UseBox.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/UseBox.kt");
		assert(code != null, "UseBox.kt emitted");
		var c = code != null ? code : "";
		assert(contains(c, "b!!.label"), "nullable local initialized to null dereferenced with !!");
	}

	static function testWidenedNullableReturnCallAssertedNonNull():Void {
		var itemTy = TClass("app.Item", []);
		var itemCls = mkSimpleClass("app.Item", "Item", [mkVarField("score", TInt(32), false, true)], []);
		var flag = mkVar(301, "flag", TBool);
		var helperBody = mkExpr(EReturn(
			mkExpr(EIf(
				mkExpr(ELocal(flag), TBool),
				mkExpr(ENew("app.Item", [], []), itemTy),
				mkExpr(EConst(ICNull), TNull(itemTy))
			), itemTy)
		), TVoid);
		var helperCls = mkSimpleClass("app.ItemHelper", "ItemHelper", [], [
			mkMethod("single", true, [flag], itemTy, helperBody)
		]);
		var cVar = mkVar(302, "picked", itemTy);
		var callExpr = mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("app.ItemHelper"), TClass("app.ItemHelper", [])), "single", true), TFn([{name: "flag", ty: TBool, isOptional: false}], itemTy)),
			[mkExpr(EConst(ICBool(true)), TBool)]
		), itemTy);
		var callerBody = mkExpr(EBlock([
			mkExpr(EVar(cVar, callExpr), TVoid),
			mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(cVar), itemTy), "score", false), TInt(32))), TVoid)
		]), TVoid);
		var callerCls = mkSimpleClass("app.UseItemHelper", "UseItemHelper", [], [
			mkMethod("run", true, [], TInt(32), callerBody)
		]);
		var res = emitToSink([
			{name: "app.Item", fileIdx: 0, filePath: "src/app/Item.hx", imports: [], decls: [IDClass(itemCls)], dataTables: [], span: span(0, 1)},
			{name: "app.ItemHelper", fileIdx: 1, filePath: "src/app/ItemHelper.hx", imports: [], decls: [IDClass(helperCls)], dataTables: [], span: span(0, 1)},
			{name: "app.UseItemHelper", fileIdx: 2, filePath: "src/app/UseItemHelper.hx", imports: [], decls: [IDClass(callerCls)], dataTables: [], span: span(0, 1)}
		]);
		var helperCode = res.sink.get("app/ItemHelper.kt");
		var callerCode = res.sink.get("app/UseItemHelper.kt");
		assert(helperCode != null && contains(helperCode, "fun single(flag: Boolean): Item?"), "widened helper returns nullable Item?");
		assert(callerCode != null && contains(callerCode, "ItemHelper.single(true)!!"), "non-null binding asserts !! on widened nullable return call");
	}

	static function testHeterogeneousListAndIfWidenedToCommonInterface():Void {
		var ifaceTy = TInterface("app.Breaker", []);
		var ifaceCls = mkSimpleClass("app.Breaker", "Breaker", [], []);
		ifaceCls.metaFlags = DeclMetaFlags.INTERFACE;
		var aTy = TClass("app.FastBreaker", []);
		var aCls = mkSimpleClass("app.FastBreaker", "FastBreaker", [], []);
		aCls.interfaces = [ifaceTy];
		var bTy = TClass("app.SmartBreaker", []);
		var bCls = mkSimpleClass("app.SmartBreaker", "SmartBreaker", [], []);
		bCls.interfaces = [ifaceTy];

		var listVar = mkVar(310, "breakers", TClass("Array", [aTy]));
		var listInit = mkExpr(EArrayDecl([
			mkExpr(ENew("app.FastBreaker", [], []), aTy),
			mkExpr(ENew("app.SmartBreaker", [], []), bTy)
		]), TClass("Array", [aTy]));
		var flag = mkVar(311, "useFast", TBool);
		var pickVar = mkVar(312, "chosen", aTy);
		var pickInit = mkExpr(EIf(
			mkExpr(ELocal(flag), TBool),
			mkExpr(ENew("app.FastBreaker", [], []), aTy),
			mkExpr(ENew("app.SmartBreaker", [], []), bTy)
		), aTy);
		var owner = mkSimpleClass("app.BreakerDemo", "BreakerDemo", [], [
			mkMethod("demo", true, [flag], TInt(32), mkExpr(EBlock([
				mkExpr(EVar(listVar, listInit), TVoid),
				mkExpr(EVar(pickVar, pickInit), TVoid),
				mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid)
			]), TVoid))
		]);
		var res = emitToSink([
			{name: "app.Breaker", fileIdx: 0, filePath: "src/app/Breaker.hx", imports: [], decls: [IDClass(ifaceCls)], dataTables: [], span: span(0, 1)},
			{name: "app.FastBreaker", fileIdx: 1, filePath: "src/app/FastBreaker.hx", imports: [], decls: [IDClass(aCls)], dataTables: [], span: span(0, 1)},
			{name: "app.SmartBreaker", fileIdx: 2, filePath: "src/app/SmartBreaker.hx", imports: [], decls: [IDClass(bCls)], dataTables: [], span: span(0, 1)},
			{name: "app.BreakerDemo", fileIdx: 3, filePath: "src/app/BreakerDemo.hx", imports: [], decls: [IDClass(owner)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/BreakerDemo.kt");
		var c = code != null ? code : "";
		assert(contains(c, "val breakers: MutableList<Breaker>"), "heterogeneous list widened to common interface Breaker");
		assert(contains(c, "val chosen: Breaker ="), "heterogeneous if/else local widened to common interface Breaker");
	}

	static function testNullableListElementAssertedNonNull():Void {
		var elemTy = TClass("app.Atom", []);
		var elemCls = mkSimpleClass("app.Atom", "Atom", [], []);
		var maybeAtom = mkVar(320, "a", TNull(elemTy));
		var listVar = mkVar(321, "items", TClass("Array", [elemTy]));
		var owner = mkSimpleClass("app.AtomDemo", "AtomDemo", [], [
			mkMethod("pack", true, [maybeAtom], TClass("Array", [elemTy]), mkExpr(EBlock([
				mkExpr(EVar(listVar, mkExpr(EArrayDecl([mkExpr(ELocal(maybeAtom), TNull(elemTy))]), TClass("Array", [elemTy]))), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(listVar), TClass("Array", [elemTy]))), TVoid)
			]), TVoid))
		]);
		var res = emitToSink([
			{name: "app.Atom", fileIdx: 0, filePath: "src/app/Atom.hx", imports: [], decls: [IDClass(elemCls)], dataTables: [], span: span(0, 1)},
			{name: "app.AtomDemo", fileIdx: 1, filePath: "src/app/AtomDemo.hx", imports: [], decls: [IDClass(owner)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/AtomDemo.kt");
		assert(code != null && contains(code, "mutableListOf(a!!)"), "nullable element asserted non-null in non-null list literal");
	}

	static function testNullCheckedParamWidenedToNullable():Void {
		var valTy = TClass("app.Wire", []);
		var valCls = mkSimpleClass("app.Wire", "Wire", [], []);
		var width = mkVar(330, "width", valTy);
		var body = mkExpr(EReturn(mkExpr(EIf(
			mkExpr(EBinOp(BONotEq, mkExpr(ELocal(width), valTy), mkExpr(EConst(ICNull), TNull(valTy))), TBool),
			mkExpr(EConst(ICInt(1)), TInt(32)),
			mkExpr(EConst(ICInt(0)), TInt(32))
		), TInt(32))), TVoid);
		var owner = mkSimpleClass("app.WireFactory", "WireFactory", [], [
			mkMethod("make", true, [width], TInt(32), body)
		]);
		var res = emitToSink([
			{name: "app.Wire", fileIdx: 0, filePath: "src/app/Wire.hx", imports: [], decls: [IDClass(valCls)], dataTables: [], span: span(0, 1)},
			{name: "app.WireFactory", fileIdx: 1, filePath: "src/app/WireFactory.hx", imports: [], decls: [IDClass(owner)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/WireFactory.kt");
		assert(code != null && contains(code, "fun make(width: Wire? = null): Int"), "null-checked non-interface parameter widened to nullable");
	}

	static function testArithmeticPrecedenceParenthesization():Void {
		var a = mkVar(340, "a", TInt(32));
		var b = mkVar(341, "b", TInt(32));
		var c = mkVar(342, "c", TInt(32));
		var subMul = mkExpr(EBinOp(BOMul, mkExpr(EBinOp(BOSub, mkExpr(ELocal(a), TInt(32)), mkExpr(ELocal(b), TInt(32))), TInt(32)), mkExpr(ELocal(c), TInt(32))), TInt(32));
		var addDiv = mkExpr(EBinOp(BODiv, mkExpr(EBinOp(BOAdd, mkExpr(ELocal(a), TInt(32)), mkExpr(ELocal(b), TInt(32))), TInt(32)), mkExpr(ELocal(c), TInt(32))), TFloat(FRValue));
		var subAddRhs = mkExpr(EBinOp(BOSub, mkExpr(ELocal(a), TInt(32)), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(b), TInt(32)), mkExpr(ELocal(c), TInt(32))), TInt(32))), TInt(32));
		var divMulRhs = mkExpr(EBinOp(BODiv, mkExpr(ELocal(a), TInt(32)), mkExpr(EBinOp(BOMul, mkExpr(ELocal(b), TInt(32)), mkExpr(ELocal(c), TInt(32))), TInt(32))), TFloat(FRValue));
		var strAddNum = mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICString("x")), TString), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(a), TInt(32)), mkExpr(ELocal(b), TInt(32))), TInt(32))), TString);
		var owner = mkSimpleClass("app.ArithPrec", "ArithPrec", [], [
			mkMethod("subMul", true, [a, b, c], TInt(32), mkExpr(EReturn(subMul), TVoid)),
			mkMethod("addDiv", true, [a, b, c], TFloat(FRValue), mkExpr(EReturn(addDiv), TVoid)),
			mkMethod("subAddRhs", true, [a, b, c], TInt(32), mkExpr(EReturn(subAddRhs), TVoid)),
			mkMethod("divMulRhs", true, [a, b, c], TFloat(FRValue), mkExpr(EReturn(divMulRhs), TVoid)),
			mkMethod("strAddNum", true, [a, b], TString, mkExpr(EReturn(strAddNum), TVoid))
		]);
		var res = emitToSink([
			{name: "app.ArithPrec", fileIdx: 0, filePath: "src/app/ArithPrec.hx", imports: [], decls: [IDClass(owner)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/ArithPrec.kt");
		var t = code != null ? code : "";
		assert(contains(t, "(a - b) * c"), "subtraction inside multiplication keeps parens");
		assert(contains(t, "(a + b).toDouble() / c.toDouble()"), "addition inside division keeps parens before toDouble");
		assert(contains(t, "a - (b + c)"), "right-hand addition inside subtraction keeps parens");
		assert(contains(t, "a.toDouble() / (b * c).toDouble()"), "right-hand multiplication inside division keeps parens");
		assert(contains(t, "\"x\" + (a + b)"), "numeric binop appended to string keeps parens");
	}

	static function testStringSplitEmptySeparatorUsesCharMap():Void {
		var s = mkVar(350, "s", TString);
		var owner = mkSimpleClass("app.SplitOps", "SplitOps", [], [
			mkMethod("chars", true, [s], TClass("Array", [TString]), mkExpr(EReturn(mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(s), TString), "split", false), TVoid), [mkExpr(EConst(ICString("")), TString)]), TClass("Array", [TString]))), TVoid)),
			mkMethod("comma", true, [s], TClass("Array", [TString]), mkExpr(EReturn(mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(s), TString), "split", false), TVoid), [mkExpr(EConst(ICString(",")), TString)]), TClass("Array", [TString]))), TVoid))
		]);
		var res = emitToSink([
			{name: "app.SplitOps", fileIdx: 0, filePath: "src/app/SplitOps.hx", imports: [], decls: [IDClass(owner)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/SplitOps.kt");
		var t = code != null ? code : "";
		assert(contains(t, "s.map { it.toString() }.toMutableList()"), "split empty separator maps characters without edge empties");
		assert(contains(t, "s.split(\",\").toMutableList()"), "split non-empty separator keeps split call");
	}

	static function testDataClassComparatorRejectsNestedUnorderedField():Void {
		var inner = mkSimpleClass("app.MetricEntry", "MetricEntry", [mkVarField("score", TFloat(FRValue), false, true)], []);
		inner.metaFlags = DeclMetaFlags.DATA_CLASS;
		var outer = mkSimpleClass("app.MetricBundle", "MetricBundle", [mkVarField("entries", TClass("Array", [TClass("app.MetricEntry", [])]), false, true)], []);
		outer.metaFlags = DeclMetaFlags.DATA_CLASS;
		var res = emitToSink([
			{name: "app.MetricEntry", fileIdx: 0, filePath: "src/app/MetricEntry.hx", imports: [], decls: [IDClass(inner)], dataTables: [], span: span(0, 1)},
			{name: "app.MetricBundle", fileIdx: 1, filePath: "src/app/MetricBundle.hx", imports: [], decls: [IDClass(outer)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/MetricBundle.kt");
		assert(code != null && !contains(code, "compareMetricEntry("), "outer data class omits comparator referencing unordered nested data class");
	}

	static function testStringConcatKeepsNullableOperandWithoutBangBang():Void {
		var argb = mkVar(360, "argb", TNull(TInt(32)));
		var body = mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICString("argb=")), TString), mkExpr(ELocal(argb), TNull(TInt(32)))), TString)), TVoid);
		var owner = mkSimpleClass("app.PaintFmt", "PaintFmt", [], [
			mkMethod("format", true, [argb], TString, body)
		]);
		var res = emitToSink([
			{name: "app.PaintFmt", fileIdx: 0, filePath: "src/app/PaintFmt.hx", imports: [], decls: [IDClass(owner)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/PaintFmt.kt");
		assert(code != null && !contains(code, "argb!!"), "string concat does not force non-null assertion on nullable operand");
	}

	static function testNullableListIndexedAssignAutoGrows():Void {
		var slots = mkVar(370, "slots", TClass("Array", [TNull(TString)]));
		var idx = mkVar(371, "i", TInt(32));
		var body = mkExpr(EBlock([
			mkExpr(EVar(slots, mkExpr(EArrayDecl([]), TClass("Array", [TNull(TString)]))), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(EArray(mkExpr(ELocal(slots), TClass("Array", [TNull(TString)])), mkExpr(ELocal(idx), TInt(32))), TNull(TString)), mkExpr(EConst(ICNull), TNull(TString))), TNull(TString))
		]), TVoid);
		var owner = mkSimpleClass("app.SlotTable", "SlotTable", [], [
			mkMethod("fill", true, [idx], TVoid, body)
		]);
		var res = emitToSink([
			{name: "app.SlotTable", fileIdx: 0, filePath: "src/app/SlotTable.hx", imports: [], decls: [IDClass(owner)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/SlotTable.kt");
		var growLoop = ~/while \((_arr_\d+)\.size <= (_idx_\d+)\) \1\.add\(null\)/;
		var hasGrowLoop = code != null && growLoop.match(code);
		var hasAssign = false;
		if (hasGrowLoop) {
			var arrName = growLoop.matched(1);
			var idxName = growLoop.matched(2);
			hasAssign = contains(code, arrName + "[" + idxName + "] = _val_");
		}
		assert(hasGrowLoop && hasAssign, "indexed assign into nullable MutableList auto-grows with null");
	}

	static function testBitwiseCompoundAssignUsesKotlinInfix():Void {
		var mask = mkVar(380, "mask", TInt(32));
		var bits = mkVar(381, "bits", TInt(32));
		var body = mkExpr(EBlock([
			mkExpr(EVar(mask, mkExpr(EConst(ICInt(15)), TInt(32))), TVoid),
			mkExpr(EBinOp(BOAssignOp(BOAnd), mkExpr(ELocal(mask), TInt(32)), mkExpr(ELocal(bits), TInt(32))), TInt(32)),
			mkExpr(EBinOp(BOAssignOp(BOOr), mkExpr(ELocal(mask), TInt(32)), mkExpr(ELocal(bits), TInt(32))), TInt(32)),
			mkExpr(EBinOp(BOAssignOp(BOXor), mkExpr(ELocal(mask), TInt(32)), mkExpr(ELocal(bits), TInt(32))), TInt(32)),
			mkExpr(EReturn(mkExpr(ELocal(mask), TInt(32))), TVoid)
		]), TVoid);
		var owner = mkSimpleClass("app.BitOps", "BitOps", [], [
			mkMethod("apply", true, [bits], TInt(32), body)
		]);
		var res = emitToSink([
			{name: "app.BitOps", fileIdx: 0, filePath: "src/app/BitOps.hx", imports: [], decls: [IDClass(owner)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/BitOps.kt");
		assert(
			code != null
			&& contains(code, "mask = mask and (bits)")
			&& contains(code, "mask = mask or (bits)")
			&& contains(code, "mask = mask xor (bits)"),
			"bitwise compound assign lowers to Kotlin infix and/or/xor"
		);
	}

	static function testSortedSetTableOverridesToString():Void {
		assert(
			contains(KotlinRuntime.SORTED_TABLE_SOURCE, "override fun toString(): String = _keys.joinToString(\", \", \"[\", \"]\")"),
			"SortedSetTable overrides toString with bracketed join format"
		);
	}

	static function testSortedTableRuntimeSupport():Void {
		var rt = KotlinRuntime.SORTED_TABLE_SOURCE;
		assert(contains(rt, "fun compareInts(a: Int, b: Int): Int = a.compareTo(b)"), "SortedTable exposes compareInts");
		assert(contains(rt, "fun compareStrings(a: String, b: String): Int = a.compareTo(b)"), "SortedTable exposes compareStrings");
		assert(contains(rt, "fun <K, V> mapBuilder(compare: (K, K) -> Int = ::defaultSortedCompare): SortedMapTableBuilder<K, V>"), "SortedTable.mapBuilder has default comparator");
		assert(contains(rt, "fun <K> setBuilder(compare: (K, K) -> Int = ::defaultSortedCompare): SortedSetTableBuilder<K>"), "SortedTable.setBuilder has default comparator");
		assert(contains(rt, "override fun toString(): String = _keys.indices.joinToString(\", \", \"{\", \"}\")"), "SortedMapTable overrides toString with braced key=value format");

		var cmpIntsCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("runtime.SortedTable"), TVoid), "compareInts", true), TVoid), [
				mkExpr(EConst(ICInt(1)), TInt(32)),
				mkExpr(EConst(ICInt(2)), TInt(32))
			]),
			TInt(32)
		);
		var cls = mkSimpleClass("app.SortedOnly", "SortedOnly", [], [
			mkMethod("cmp", true, [], TInt(32), mkExpr(EReturn(cmpIntsCall), TVoid))
		]);
		var res = emitToSink([
			{name: "app.SortedOnly", fileIdx: 0, filePath: "src/app/SortedOnly.hx", imports: [], decls: [IDClass(cls)], dataTables: [], span: span(0, 1)}
		]);
		assert(res.sink.get("rt/SortedTable.kt") != null, "SortedTable.kt emitted on demand for runtime.SortedTable reference");
		var code = res.sink.get("app/SortedOnly.kt");
		assert(code != null && contains(code, "import brbr.rt.SortedTable"), "SortedOnly.kt imports brbr.rt.SortedTable");
		assert(code != null && contains(code, "SortedTable.compareInts(1, 2)"), "SortedOnly.kt emits SortedTable.compareInts(1, 2)");
	}

	static function testComputedGetterOnlyFieldEmitsPropertyFacade():Void {
		var startVar = mkVar(390, "start", TInt(32));
		var endVar = mkVar(391, "end", TInt(32));
		var spanCls = mkSimpleClass("app.SpanBox", "SpanBox", [
			mkVarField("start", TInt(32), false, true),
			mkVarField("end", TInt(32), false, true),
			mkVarField("length", TInt(32), false, false)
		], [
			mkMethod("get_length", false, [], TInt(32),
				mkExpr(EReturn(mkExpr(EBinOp(BOSub,
					mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.SpanBox", [])), "end", false), TInt(32)),
					mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.SpanBox", [])), "start", false), TInt(32))
				), TInt(32))), TVoid))
		]);
		spanCls.ctor = mkMethod("new", false, [startVar, endVar], TVoid, mkExpr(EBlock([
			mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.SpanBox", [])), "start", false), TInt(32)), mkExpr(ELocal(startVar), TInt(32))), TInt(32)),
			mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.SpanBox", [])), "end", false), TInt(32)), mkExpr(ELocal(endVar), TInt(32))), TInt(32))
		]), TVoid));
		var res = emitToSink([
			{name: "app.SpanBox", fileIdx: 0, filePath: "src/app/SpanBox.hx", imports: [], decls: [IDClass(spanCls)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/SpanBox.kt");
		assert(
			code != null
			&& contains(code, "val length: Int get() = get_length()")
			&& !contains(code, "var length: Int = 0"),
			"computed getter-only field emits val get() facade without dummy backing field"
		);
	}

	static function testComparableDataClassSkipsComputedGetterAndImplementsComparable():Void {
		var startVar = mkVar(400, "start", TInt(32));
		var endVar = mkVar(401, "end", TInt(32));
		var rangeCls = mkSimpleClass("app.OrderedSpan", "OrderedSpan", [
			mkVarField("start", TInt(32), false, true),
			mkVarField("end", TInt(32), false, true),
			mkVarField("isEmpty", TBool, false, false),
			mkMethod("get_isEmpty", false, [], TBool,
				mkExpr(EReturn(mkExpr(EBinOp(BOEq,
					mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.OrderedSpan", [])), "start", false), TInt(32)),
					mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.OrderedSpan", [])), "end", false), TInt(32))
				), TBool)), TVoid))
		], []);
		rangeCls.meta = [{name: "dataClass", params: []}];
		rangeCls.metaFlags = DeclMetaFlags.DATA_CLASS;
		rangeCls.ctor = mkMethod("new", false, [startVar, endVar], TVoid, mkExpr(EBlock([
			mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.OrderedSpan", [])), "start", false), TInt(32)), mkExpr(ELocal(startVar), TInt(32))), TInt(32)),
			mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.OrderedSpan", [])), "end", false), TInt(32)), mkExpr(ELocal(endVar), TInt(32))), TInt(32))
		]), TVoid));
		var res = emitToSink([
			{name: "app.OrderedSpan", fileIdx: 0, filePath: "src/app/OrderedSpan.hx", imports: [], decls: [IDClass(rangeCls)], dataTables: [], span: span(0, 1)}
		]);
		var code = res.sink.get("app/OrderedSpan.kt");
		assert(
			code != null
			&& contains(code, "data class OrderedSpan(val start: Int, val end: Int) : Comparable<OrderedSpan>")
			&& contains(code, "override fun compareTo(other: OrderedSpan): Int = compareOrderedSpan(this, other)")
			&& contains(code, "fun compareOrderedSpan(a: OrderedSpan, b: OrderedSpan): Int")
			&& !contains(code, "a.isEmpty.compareTo"),
			"comparable data class skips computed getter-only fields and implements Comparable"
		);
	}

	// ------------------------------------------------------------------
	// E2E native kotlinc + java verification fixture dumper
	// ------------------------------------------------------------------

	#if sys
	static function dumpNativeKotlinProgram(outDir:String):Void {
		// 1. Sealed enum Shape
		var shapeEnum:IrEnumDecl = {
			typeId: 100,
			fullName: "qc.Shape",
			pack: ["qc"],
			name: "Shape",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Empty", index: 0, args: [], ty: TEnum("qc.Shape", []), declOrder: 0, span: span(0, 1)},
				{name: "Square", index: 1, args: [mkVar(101, "side", TInt(32))], ty: TEnum("qc.Shape", []), declOrder: 1, span: span(0, 2)}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		// 2. Data class Point
		var px = mkVar(110, "x", TInt(32));
		var py = mkVar(111, "y", TInt(32));
		var pointCls:IrClassDecl = {
			typeId: 101,
			fullName: "qc.Point",
			pack: ["qc"],
			name: "Point",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: mkMethod("new", false, [px, py], TVoid, mkExpr(EBlock([]), TVoid)),
			fields: [
				mkVarField("x", TInt(32), false, true),
				mkVarField("y", TInt(32), false, true)
			],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};

		// 3. QcLib class with Math.round half-up, null narrowing, list, and when
		var rArg = mkVar(120, "v", TFloat(FRValue));
		var roundFn = mkMethod(
			"roundHalfUp",
			true,
			[rArg],
			TInt(32),
			mkExpr(
				EReturn(
					mkExpr(
						ECall(
							mkExpr(EField(mkExpr(ETypeExpr("Math"), TVoid), "round", true), TVoid),
							[mkExpr(ELocal(rArg), TFloat(FRValue))]
						),
						TInt(32)
					)
				),
				TVoid
			)
		);

		var nArg = mkVar(121, "label", TNull(TString));
		var nullLenFn = mkMethod(
			"labelLen",
			true,
			[nArg],
			TInt(32),
			mkExpr(
				EIf(
					mkExpr(EBinOp(BONotEq, mkExpr(ELocal(nArg), TNull(TString)), mkExpr(EConst(ICNull), TNull(TString))), TBool),
					mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(nArg), TNull(TString)), "length", false), TInt(32))), TVoid),
					mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid)
				),
				TVoid
			)
		);

		var sArg = mkVar(122, "s", TEnum("qc.Shape", []));
		var areaFn = mkMethod(
			"area",
			true,
			[sArg],
			TInt(32),
			mkExpr(
				ESwitch(
					mkExpr(ELocal(sArg), TEnum("qc.Shape", [])),
					[
						{
							values: [mkExpr(EField(mkExpr(ETypeExpr("qc.Shape"), TVoid), "Empty", true), TEnum("qc.Shape", []))],
							body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
							span: span(0, 10)
						},
						{
							values: [mkExpr(EField(mkExpr(ETypeExpr("qc.Shape"), TVoid), "Square", true), TEnum("qc.Shape", []))],
							body: mkExpr(
								EReturn(
									mkExpr(
										EBinOp(
											BOMul,
											mkExpr(EEnumParameter(mkExpr(ELocal(sArg), TEnum("qc.Shape", [])), "qc.Shape", "Square", 0), TInt(32)),
											mkExpr(EEnumParameter(mkExpr(ELocal(sArg), TEnum("qc.Shape", [])), "qc.Shape", "Square", 0), TInt(32))
										),
										TInt(32)
									)
								),
								TVoid
							),
							span: span(0, 11)
						}
					],
					null,
					true
				),
				TVoid
			)
		);

		var listVar = mkVar(123, "items", TClass("Array", [TInt(32)]), true);
		var sumVar = mkVar(124, "total", TInt(32), true);
		var idxVar = mkVar(125, "i", TInt(32), true);
		var listSumFn = mkMethod(
			"sumList",
			true,
			[],
			TInt(32),
			mkExpr(
				EBlock([
					mkExpr(EVar(listVar, mkExpr(EArrayDecl([mkExpr(EConst(ICInt(10)), TInt(32)), mkExpr(EConst(ICInt(20)), TInt(32))]), TClass("Array", [TInt(32)]))), TVoid),
					mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(listVar), TClass("Array", [TInt(32)])), "push", false), TVoid), [mkExpr(EConst(ICInt(12)), TInt(32))]), TVoid),
					mkExpr(EVar(sumVar, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
					mkExpr(
						ERangeFor(
							idxVar,
							mkExpr(EConst(ICInt(0)), TInt(32)),
							mkExpr(EField(mkExpr(ELocal(listVar), TClass("Array", [TInt(32)])), "length", false), TInt(32)),
							mkExpr(
								EBinOp(
									BOAssignOp(BOAdd),
									mkExpr(ELocal(sumVar), TInt(32)),
									mkExpr(EArray(mkExpr(ELocal(listVar), TClass("Array", [TInt(32)])), mkExpr(ELocal(idxVar), TInt(32))), TInt(32))
								),
								TInt(32)
							)
						),
						TVoid
					),
					mkExpr(EReturn(mkExpr(ELocal(sumVar), TInt(32))), TVoid)
				]),
				TVoid
			)
		);

		var logFn = mkMethod(
			"logOk",
			true,
			[],
			TVoid,
			mkExpr(
				ECall(
					mkExpr(EField(mkExpr(ETypeExpr("std.Console"), TVoid), "log", true), TVoid),
					[mkExpr(EConst(ICString("KOTLIN_QC_OK")), TString)]
				),
				TVoid
			)
		);

		var libCls = mkSimpleClass("qc.QcLib", "QcLib", [], [roundFn, nullLenFn, areaFn, listSumFn, logFn]);

		var modules:Array<IrModule> = [
			{name: "qc.Shape", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDEnum(shapeEnum)], dataTables: [], span: span(0, 1)},
			{name: "qc.Point", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(pointCls)], dataTables: [], span: span(0, 1)},
			{name: "qc.QcLib", fileIdx: 0, filePath: "src/Main.hx", imports: [], decls: [IDClass(libCls)], dataTables: [], span: span(0, 1)}
		];

		var view = buildView(modules);
		var ctx = mkCtx(outDir);
		var sink = new EmitSink();
		KotlinCompiler.emit(view, ctx, sink);

		sys.FileSystem.createDirectory(outDir);
		var files = sink.sortedPaths();
		var fi = 0;
		while (fi < files.length) {
			var rel = files[fi];
			var content = sink.get(rel);
			if (content != null) {
				var full = outDir + "/" + rel;
				var slash = full.lastIndexOf("/");
				if (slash > 0) {
					ensureDir(full.substr(0, slash));
				}
				sys.io.File.saveContent(full, content);
			}
			fi = fi + 1;
		}
		// Write a Kotlin main() driver that asserts every emitted feature.
		var mainKt = [
			"package qc",
			"",
			"fun main() {",
			"    check(QcLib.roundHalfUp(2.5) == 3) { \"roundHalfUp(2.5) failed\" }",
			"    check(QcLib.roundHalfUp(3.5) == 4) { \"roundHalfUp(3.5) failed\" }",
			"    check(QcLib.labelLen(\"hello\") == 5) { \"labelLen(hello) failed\" }",
			"    check(QcLib.labelLen(null) == 0) { \"labelLen(null) failed\" }",
			"    check(QcLib.area(Shape.Empty) == 0) { \"area(Empty) failed\" }",
			"    check(QcLib.area(Shape.Square(6)) == 36) { \"area(Square(6)) failed\" }",
			"    check(QcLib.sumList() == 42) { \"sumList() failed\" }",
			"    val p1 = Point(3, 4)",
			"    val p2 = p1.copy(y = 5)",
			"    check(comparePoint(p1, p2) < 0) { \"comparePoint failed\" }",
			"    QcLib.logOk()",
			"}"
		].join("\n") + "\n";
		ensureDir(outDir + "/qc");
		sys.io.File.saveContent(outDir + "/qc/Main.kt", mainKt);
		HostIo.printLine("Dumped " + Std.string(files.length + 1) + " Kotlin files to " + outDir);
	}

	static function ensureDir(path:String):Void {
		if (!sys.FileSystem.exists(path)) {
			var slash = path.lastIndexOf("/");
			if (slash > 0) {
				ensureDir(path.substr(0, slash));
			}
			sys.FileSystem.createDirectory(path);
		}
	}
	#end

	// ------------------------------------------------------------------
	// Test fixture builders
	// ------------------------------------------------------------------

	static function mkSimpleClass(fullName:String, name:String, fields:Array<IrField>, statics:Array<IrField>):IrClassDecl {
		var dot = fullName.lastIndexOf(".");
		var pack = dot < 0 ? [] : fullName.substr(0, dot).split(".");
		return {
			typeId: 1,
			fullName: fullName,
			pack: pack,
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
			fields: fields,
			statics: statics,
			declOrder: 0,
			span: span(0, 1)
		};
	}

	static function testExpectErrEqualsFloatAndResultGating():Void {
		assert(KotlinTestBinding.isTestExternModule("std.Test", "expectErr"), "std.Test.expectErr recognized");
		var ctx = mkCtx();
		var noResSrc = KotlinRuntime.testSource(ctx, false);
		assert(!contains(noResSrc, "import brbr.rt.BoringResult"), "Test.kt omits BoringResult import when std.Result unused");
		assert(!contains(noResSrc, "fun <T, E> expectErr("), "Test.kt omits expectErr when std.Result unused");
		assert(contains(noResSrc, "fun equalsFloat("), "Test.kt defines equalsFloat");
		var withResSrc = KotlinRuntime.testSource(ctx, true);
		assert(contains(withResSrc, "import brbr.rt.BoringResult"), "Test.kt imports BoringResult when std.Result used");
		assert(contains(withResSrc, "fun <T, E> expectErr("), "Test.kt defines expectErr when std.Result used");

		var eqFloatCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Test"), TError), "equalsFloat", true), TError),
				[
					mkExpr(EConst(ICFloat("1.0")), TFloat(FRValue)),
					mkExpr(EConst(ICFloat("1.0")), TFloat(FRValue)),
					mkExpr(EConst(ICFloat("0.01")), TFloat(FRValue))
				]
			),
			TVoid
		);
		var resTy = TEnum("std.Result.Result", [TInt(32), TString]);
		var rVar = mkVar(1, "r", resTy);
		var expectErrCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Test"), TError), "expectErr", true), TError),
				[
					mkExpr(ELocal(rVar), resTy),
					mkExpr(EConst(ICString("boom")), TString)
				]
			),
			TNull(TString)
		);
		var eqCls = mkSimpleClass("app.EqOnly", "EqOnly", [], [mkMethod("check", true, [], TVoid, eqFloatCall)]);
		var eqOut = emitToSink([{name: "app.EqOnly", filePath: "src/Main.hx", fileIdx: 0, imports: [], decls: [IDClass(eqCls)], dataTables: [], span: span(0, 1)}]);
		assert(!eqOut.ctx.hasErrors(), "EqOnly emits with 0 errors");
		var eqKt = eqOut.sink.get("app/EqOnly.kt");
		assert(eqKt != null && contains(eqKt, "Test.equalsFloat(1.0, 1.0, 0.01)"), "Kotlin Test.equalsFloat lowers cleanly, got: " + (eqKt == null ? "<null>" : eqKt));

		var errCls = mkSimpleClass("app.ErrCheck", "ErrCheck", [], [mkMethod("check", true, [rVar], TNull(TString), mkExpr(EReturn(expectErrCall), TVoid))]);
		var errOut = emitToSink([{name: "app.ErrCheck", filePath: "src/Main.hx", fileIdx: 0, imports: [], decls: [IDClass(errCls)], dataTables: [], span: span(0, 1)}]);
		assert(!errOut.ctx.hasErrors(), "ErrCheck emits with 0 errors");
		var errKt = errOut.sink.get("app/ErrCheck.kt");
		assert(errKt != null && contains(errKt, "Test.expectErr(r, \"boom\")"), "Kotlin Test.expectErr lowers cleanly, got: " + (errKt == null ? "<null>" : errKt));
	}

	static function testMultiModuleTiqianFixes():Void {
		// 1. Cross-package imports emitted for referenced sibling packages
		var helperTy = TClass("pkg.helper.Util", []);
		var helperCls = mkSimpleClass("pkg.helper.Util", "Util", [], [
			mkMethod("get", true, [], TInt(32), mkExpr(EReturn(mkExpr(EConst(ICInt(1)), TInt(32))), TVoid))
		]);
		var userCls = mkSimpleClass("pkg.app.User", "User", [
			mkVarField("u", helperTy, false, true),
			mkMethod("toString", false, [], TString, mkExpr(EReturn(mkExpr(EConst(ICString("user")), TString)), TVoid)),
			mkMethod("hashCode", false, [], TInt(32), mkExpr(EReturn(mkExpr(EConst(ICInt(42)), TInt(32))), TVoid)),
			mkMethod("equals", false, [mkVar(1, "other", TNull(TClass("pkg.app.User", [])))], TBool, mkExpr(EReturn(mkExpr(EConst(ICBool(true)), TBool)), TVoid))
		], []);
		var out = emitToSink([
			{name: "pkg.helper.Util", filePath: "src/pkg/helper/Util.hx", fileIdx: 0, imports: [], decls: [IDClass(helperCls)], dataTables: [], span: span(0, 1)},
			{name: "pkg.app.User", filePath: "src/pkg/app/User.hx", fileIdx: 1, imports: [], decls: [IDClass(userCls)], dataTables: [], span: span(0, 1)}
		]);
		assert(!out.ctx.hasErrors(), "Multi-module Kotlin emits with 0 errors");
		var userKt = out.sink.get("pkg/app/User.kt");
		assert(userKt != null && contains(userKt, "import pkg.helper.Util"), "Kotlin emits cross-package import for pkg.helper.Util, got: " + (userKt == null ? "<null>" : userKt));

		// 2. override emitted on toString, hashCode, equals
		assert(userKt != null && contains(userKt, "override fun toString(): String"), "Kotlin emits override on toString()");
		assert(userKt != null && contains(userKt, "override fun hashCode(): Int"), "Kotlin emits override on hashCode()");
		assert(userKt != null && contains(userKt, "override fun equals("), "Kotlin emits override on equals()");

		// 3. data class default parameter promoted to primary constructor (no val reassignment in init {})
		var countArg = mkVar(2, "count", TNull(TInt(32)));
		var thisCount = mkExpr(EField(mkExpr(EConst(ICThis), TClass("pkg.app.Cfg", [])), "count", false), TInt(32));
		var fallbackAssign = mkExpr(
			EBinOp(BOAssign, thisCount, mkExpr(
				EIf(
					mkExpr(EBinOp(BONotEq, mkExpr(ELocal(countArg), TNull(TInt(32))), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool),
					mkExpr(ELocal(countArg), TInt(32)),
					mkExpr(EConst(ICInt(5)), TInt(32))
				),
				TInt(32)
			)),
			TInt(32)
		);
		var cfgCls = mkSimpleClass("pkg.app.Cfg", "Cfg", [mkVarField("count", TInt(32), false, true)], []);
		cfgCls.meta = [{name: ":dataClass", params: []}];
		cfgCls.metaFlags = DeclMetaFlags.DATA_CLASS;
		cfgCls.ctor = mkMethod("new", false, [countArg], TVoid, mkExpr(EBlock([fallbackAssign]), TVoid));
		var cfgOut = emitToSink([
			{name: "pkg.app.Cfg", filePath: "src/pkg/app/Cfg.hx", fileIdx: 0, imports: [], decls: [IDClass(cfgCls)], dataTables: [], span: span(0, 1)}
		]);
		assert(!cfgOut.ctx.hasErrors(), "Cfg data class emits with 0 errors");
		var cfgKt = cfgOut.sink.get("pkg/app/Cfg.kt");
		assert(cfgKt != null && contains(cfgKt, "data class Cfg("), "Cfg emitted as data class: " + (cfgKt == null ? "<null>" : cfgKt));
		assert(cfgKt != null && contains(cfgKt, "= 5"), "Cfg primary constructor has default = 5: " + (cfgKt == null ? "<null>" : cfgKt));
		assert(cfgKt != null && !contains(cfgKt, "this.count ="), "Cfg does not reassign val count in init: " + (cfgKt == null ? "<null>" : cfgKt));
	}

	static function mkVarField(name:String, ty:IrType, isStatic:Bool, isFinal:Bool):IrField {
		return {
			name: name,
			meta: [],
			isPublic: true,
			isStatic: isStatic,
			isFinal: isFinal,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: ty,
			kind: IFKVar(isFinal, false),
			init: null,
			declOrder: 0,
			span: span(0, 1)
		};
	}

	static function mkMethod(name:String, isStatic:Bool, args:Array<IrVar>, retTy:IrType, body:Null<IrExpr>):IrField {
		return {
			name: name,
			meta: [],
			isPublic: true,
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TVoid,
			kind: IFKMethod({args: args, retTy: retTy, body: body, span: span(0, 1)}),
			init: null,
			declOrder: 0,
			span: span(0, 1)
		};
	}

	static function testParityPerfCodegenFixes():Void {
		var sp = span(0, 1);
		var describeField:IrField = {
			name: "describe",
			meta: [],
			isPublic: false,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TString),
			kind: IFKMethod({args: [], retTy: TString, body: null, span: sp}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var iface:IrClassDecl = {
			typeId: 901,
			fullName: "pkg.p.Describable",
			pack: ["pkg", "p"],
			name: "Describable",
			meta: [],
			metaFlags: 0,
			reprRole: RRInterface,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [describeField],
			statics: [],
			declOrder: 0,
			span: sp
		};
		var implCls = mkSimpleClass("pkg.p.Rect", "Rect", [
			mkMethod("describe", false, [], TString, mkExpr(EBlock([mkExpr(EReturn(mkExpr(EConst(ICString("rect")), TString)), TVoid)]), TString))
		], []);
		implCls.interfaces = [TInterface("pkg.p.Describable", [])];

		var tParam:bir.IrTypes.IrTypeParamInfo = {name: "T", ownerId: 902, constraints: []};
		var boxCls = mkSimpleClass("pkg.p.Box", "Box", [
			mkVarField("value", TParam(tParam), false, false),
			mkMethod("get", false, [], TParam(tParam), mkExpr(EBlock([
				mkExpr(EReturn(mkExpr(EField(mkExpr(EConst(ICThis), TClass("pkg.p.Box", [TParam(tParam)])), "value", false), TParam(tParam))), TVoid)
			]), TParam(tParam)))
		], []);
		boxCls.typeParams = [tParam];

		var mapTy = TClass("haxe.ds.StringMap", [TInt(32)]);
		var mVar = mkVar(10, "m", mapTy);
		var sVar = mkVar(11, "s", TString);
		var xVar = mkVar(12, "x", TInt(32));
		var eVar = mkVar(13, "e", TString);
		var fnExpr = mkExpr(EFunction({
			args: [xVar],
			retTy: TInt(32),
			body: mkExpr(EBlock([mkExpr(EReturn(mkExpr(EBinOp(BOMul, mkExpr(ELocal(xVar), TInt(32)), mkExpr(EConst(ICInt(2)), TInt(32))), TInt(32))), TVoid)]), TInt(32)),
			span: sp
		}), TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32)));
		var fnVar = mkVar(14, "fn", TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32)));
		var swExpr = mkExpr(ESwitch(
			mkExpr(ELocal(xVar), TInt(32)),
			[
				{values: [mkExpr(EConst(ICInt(1)), TInt(32))], body: mkExpr(EConst(ICString("one")), TString), span: sp},
				{values: [mkExpr(EConst(ICNull), TNull(TInt(32)))], body: mkExpr(EConst(ICString("other")), TString), span: sp}
			],
			null,
			false
		), TString);
		var lblVar = mkVar(15, "lbl", TString);
		var tryStmt = mkExpr(ETry(
			mkExpr(EThrow(mkExpr(EConst(ICString("boom")), TString)), TVoid),
			[{local: eVar, body: mkExpr(ELocal(eVar), TString), span: sp}]
		), TVoid);
		var subCall = mkExpr(ECall(
			mkExpr(EField(mkExpr(ELocal(sVar), TString), "substr", false), TFn([
				{name: "pos", ty: TInt(32), isOptional: false},
				{name: "len", ty: TInt(32), isOptional: false}
			], TString)),
			[mkExpr(EConst(ICInt(6)), TInt(32)), mkExpr(EConst(ICInt(6)), TInt(32))]
		), TString);
		var suiteCls = mkSimpleClass("pkg.p.Suite", "Suite", [], [
			mkMethod("run", true, [sVar, xVar], TVoid, mkExpr(EBlock([
				mkExpr(EVar(mVar, mkExpr(ENew("haxe.ds.StringMap", [TInt(32)], []), mapTy)), TVoid),
				mkExpr(EVar(fnVar, fnExpr), TVoid),
				mkExpr(EVar(lblVar, swExpr), TVoid),
				subCall,
				tryStmt
			]), TVoid))
		]);

		var res = emitToSink([
			{
				name: "pkg.p.Suite",
				filePath: "src/pkg/p/Suite.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDInterface(iface), IDClass(implCls), IDClass(boxCls), IDClass(suiteCls)],
				dataTables: [],
				span: sp
			}
		]);
		assert(!res.ctx.hasErrors(), "parity-perf Kotlin fixture emits without errors");
		var kt = res.sink.get("pkg/p/Suite.kt");
		assert(kt != null, "emits pkg/p/Suite.kt");
		if (kt != null) {
			assert(!contains(kt, "private fun describe(): String"), "interface method describe() is never private: " + kt);
			assert(contains(kt, "override fun describe(): String"), "implementing class marks describe() override: " + kt);
			assert(contains(kt, "fun get(): T"), "Box<T>.get() does not shadow class type param T: " + kt);
			assert(!contains(kt, "fun <T> get(): T"), "Box<T>.get() omits redundant <T>: " + kt);
			assert(contains(kt, "HashMap<String, Int>"), "StringMap<Int> maps to HashMap<String, Int>: " + kt);
			assert(!contains(kt, "StringMap<Int>"), "no raw StringMap<Int> emitted: " + kt);
			assert(contains(kt, "else -> \"other\""), "wildcard null switch arm emits else ->: " + kt);
			assert(contains(kt, "brbr.rt.FPHelper.substr(s, 6, 6)"), "substr(6, 6) lowers to configured runtime FPHelper.substr(s, 6, 6): " + kt);
			assert(contains(kt, "throw RuntimeException(\"boom\")"), "throw String wraps in RuntimeException: " + kt);
			assert(contains(kt, "catch (e_ex: Throwable)"), "catch String lowers to catch Throwable: " + kt);
			assert(contains(kt, "x * 2") && !contains(kt, "-> Unit"), "lambda unwraps return instead of emitting Unit: " + kt);
		}
	}

	static function testWaveBKotlinFixes():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var nullIntTy = TNull(intTy);
		var strTy = TString;
		var roArrTy = TAbstract("haxe.ds.ReadOnlyArray", [strTy], TClass("Array", [strTy]));
		var vMaxLines = mkVar(1, "maxLines", nullIntTy);
		var vItems = mkVar(2, "items", roArrTy);
		var vFlag = mkVar(3, "flag", intTy);
		var resTy = TClass("BoringResult", [intTy, strTy]);
		var vRes = mkVar(4, "res", resTy);
		var helperCls = mkSimpleClass("pkg.w.WaveBHelper", "WaveBHelper", [], [
			mkMethod("create", true, [vMaxLines], intTy, mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy)), intTy)),
			mkMethod("countItems", true, [vItems], intTy, mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(vItems), roArrTy), "length", false), intTy)), intTy)),
			mkMethod("classify", true, [vFlag], strTy, mkExpr(EReturn(mkExpr(ESwitch(
				mkExpr(ELocal(vFlag), intTy),
				[{values: [mkExpr(EConst(ICInt(0)), intTy)], body: mkExpr(EConst(ICString("zero")), strTy), span: sp}],
				null,
				false
			), strTy)), strTy)),
			mkMethod("unwrapOk", true, [vRes], intTy, mkExpr(EReturn(mkExpr(EEnumParameter(mkExpr(ELocal(vRes), resTy), "BoringResult", "Ok", 0), intTy)), intTy))
		]);
		var res = emitToSink([
			{
				name: "pkg.w.WaveBHelper",
				filePath: "src/pkg/w/WaveBHelper.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(helperCls)],
				dataTables: [],
				span: sp
			}
		]);
		assert(!res.ctx.hasErrors(), "Wave B Kotlin fixture emits without errors");
		var kt = res.sink.get("pkg/w/WaveBHelper.kt");
		assert(kt != null, "emits pkg/w/WaveBHelper.kt");
		if (kt != null) {
			assert(contains(kt, "maxLines: Int? = null"), "nullable param emits = null default: " + kt);
			assert(contains(kt, "items.size") && !contains(kt, "items.length"), "ReadOnlyArray.length lowers to .size: " + kt);
			assert(contains(kt, "IllegalStateException(\"exhaustive\")"), "expression when without default emits exhaustive throw: " + kt);
			assert(contains(kt, "BoringResult.Ok<*>") && !contains(kt, "component1"), "BoringResult EEnumParameter casts to Ok.value instead of component1: " + kt);
		}
	}

	static function testRawIntArrayObjectLookupAndSingleKeyTables():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var arrTy = TClass("Array", [intTy]);
		var elems:Array<IrExpr> = [];
		var i = 0;
		while (i < 600) {
			elems.push(mkExpr(EConst(ICInt(i)), intTy));
			i = i + 1;
		}
		var rangesField:IrField = {
			name: "RANGES",
			kind: IFKVar(true, false),
			ty: arrTy,
			isStatic: true,
			isPublic: true,
			isExtern: false,
			isOverride: false,
			isInline: false,
			isFinal: true,
			meta: [],
			init: mkExpr(EArrayDecl(elems), arrTy),
			declOrder: 0,
			span: sp
		};
		var idxParam = mkVar(1, "idx", intTy);
		var ownerRef = mkExpr(ETypeExpr("pkg.raw.LookupData"), TClass("pkg.raw.LookupData", []));
		var rangesRef = mkExpr(EField(ownerRef, "RANGES", true), arrTy);
		var lookupMethod = mkMethod("lookup", true, [idxParam], intTy, mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(EBinOp(
				BOAdd,
				mkExpr(EField(rangesRef, "length", false), intTy),
				mkExpr(EArray(rangesRef, mkExpr(ELocal(idxParam), intTy)), intTy)
			), intTy)), TVoid)
		]), TVoid));
		var cls = mkSimpleClass("pkg.raw.LookupData", "LookupData", [], [rangesField, lookupMethod]);
		var res = emitToSink([
			{
				name: "pkg.raw.LookupData",
				filePath: "src/pkg/raw/LookupData.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(cls)],
				dataTables: [],
				span: sp
			}
		]);
		assert(!res.ctx.hasErrors(), "raw IntArray object emits without errors");
		var kt = res.sink.get("pkg/raw/LookupData.kt");
		assert(kt != null, "emits pkg/raw/LookupData.kt");
		if (kt != null) {
			assert(contains(kt, "private val __raw_RANGES: IntArray = __init_raw_RANGES()"), "LookupData emits primitive IntArray backing field");
			assert(contains(kt, "by lazy { __raw_RANGES.toMutableList() }"), "LookupData keeps lazy MutableList API compatibility");
			assert(contains(kt, "_chunk.copyInto(_out, 0)"), "LookupData fills IntArray with copyInto");
			assert(contains(kt, "__raw_RANGES.size"), "LookupData rewrites .size reads to __raw_RANGES");
			assert(contains(kt, "__raw_RANGES[idx]"), "LookupData rewrites index reads to __raw_RANGES");
		}
	}

	static function testSmallRawIntArrayAndBuilderCmpCache():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var arrTy = TClass("Array", [intTy]);
		var elems:Array<IrExpr> = [];
		var i = 0;
		while (i < 6) {
			elems.push(mkExpr(EConst(ICInt(i * 10)), intTy));
			i = i + 1;
		}
		var rangesField:IrField = {
			name: "SMALL_RANGES",
			kind: IFKVar(true, false),
			ty: arrTy,
			isStatic: true,
			isPublic: true,
			isExtern: false,
			isOverride: false,
			isInline: false,
			isFinal: true,
			meta: [],
			init: mkExpr(EArrayDecl(elems), arrTy),
			declOrder: 0,
			span: sp
		};
		var idxParam = mkVar(1, "idx", intTy);
		var ownerRef = mkExpr(ETypeExpr("pkg.raw.SmallData"), TClass("pkg.raw.SmallData", []));
		var rangesRef = mkExpr(EField(ownerRef, "SMALL_RANGES", true), arrTy);
		var lookupMethod = mkMethod("lookup", true, [idxParam], intTy, mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(EArray(rangesRef, mkExpr(ELocal(idxParam), intTy)), intTy)), TVoid)
		]), TVoid));
		var cls = mkSimpleClass("pkg.raw.SmallData", "SmallData", [], [rangesField, lookupMethod]);
		var res = emitToSink([
			{
				name: "pkg.raw.SmallData",
				filePath: "src/pkg/raw/SmallData.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(cls)],
				dataTables: [],
				span: sp
			}
		]);
		assert(!res.ctx.hasErrors(), "SmallData emits without errors");
		var kt = res.sink.get("pkg/raw/SmallData.kt");
		assert(kt != null, "emits pkg/raw/SmallData.kt");
		if (kt != null) {
			assert(contains(kt, "private val __raw_SMALL_RANGES: IntArray = intArrayOf("), "SmallData emits direct intArrayOf backing field");
			assert(contains(kt, "by lazy { __raw_SMALL_RANGES.toMutableList() }"), "SmallData keeps lazy MutableList API compatibility");
			assert(contains(kt, "__raw_SMALL_RANGES[idx]"), "SmallData rewrites index reads to __raw_SMALL_RANGES");
		}
		var st = res.sink.get("runtime/SortedTable.kt");
		if (st != null) {
			assert(contains(st, "private val stdIntCmp: Boolean = isStandardIntCompare(compare)"), "SortedTable builders cache stdIntCmp");
			assert(contains(st, "private fun cmpKey(a: K, b: K): Int"), "SortedTable builders use cached cmpKey");
		}
	}

	static function testLargeStaticChunking():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var arrTy = TClass("Array", [intTy]);
		var elems:Array<IrExpr> = [];
		var i = 0;
		while (i < 1200) {
			elems.push(mkExpr(EConst(ICInt(i)), intTy));
			i = i + 1;
		}
		var sb = new StringBuf();
		var j = 0;
		while (j < 20000) {
			sb.add("a");
			j = j + 1;
		}
		var bigStr = sb.toString();

		var arrField:IrField = {
			name: "BIG_UNITS",
			kind: IFKVar(true, true),
			ty: arrTy,
			isStatic: true,
			isPublic: true,
			isExtern: false,
			isOverride: false,
			isInline: false,
			isFinal: true,
			meta: [],
			init: mkExpr(EArrayDecl(elems), arrTy),
			declOrder: 0,
			span: sp
		};
		var strField:IrField = {
			name: "BIG_TEXT",
			kind: IFKVar(true, true),
			ty: TString,
			isStatic: true,
			isPublic: true,
			isExtern: false,
			isOverride: false,
			isInline: false,
			isFinal: true,
			meta: [],
			init: mkExpr(EConst(ICString(bigStr)), TString),
			declOrder: 1,
			span: sp
		};
		var cls = mkSimpleClass("pkg.big.BigStatic", "BigStatic", [arrField, strField], []);
		var res = emitToSink([
			{
				name: "pkg.big.BigStatic",
				filePath: "src/pkg/big/BigStatic.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(cls)],
				dataTables: [],
				span: sp
			}
		]);
		assert(!res.ctx.hasErrors(), "large static chunking emits without errors");
		var kt = res.sink.get("pkg/big/BigStatic.kt");
		assert(kt != null, "emits pkg/big/BigStatic.kt");
		if (kt != null) {
			assert(contains(kt, "val BIG_UNITS: MutableList<Int> = __init_BIG_UNITS()"), "BIG_UNITS uses __init_BIG_UNITS()");
			assert(contains(kt, "val _out = ArrayList<Int>(1200)"), "BIG_UNITS pre-sizes ArrayList<Int>(1200)");
			assert(contains(kt, "__fill_BIG_UNITS_0(_out)"), "BIG_UNITS emits chunk 0 call");
			assert(contains(kt, "__fill_BIG_UNITS_1(_out)"), "BIG_UNITS emits chunk 1 call");
			assert(contains(kt, "__fill_BIG_UNITS_2(_out)"), "BIG_UNITS emits chunk 2 call");
			assert(contains(kt, "private fun __fill_BIG_UNITS_0(_out: MutableList<Int>)"), "BIG_UNITS defines chunk 0 helper");
			assert(contains(kt, "val BIG_TEXT: String = __init_BIG_TEXT()"), "BIG_TEXT uses __init_BIG_TEXT() instead of const val");
			assert(!contains(kt, "const val BIG_TEXT"), "BIG_TEXT is not emitted as const val");
			assert(contains(kt, "val _sb = StringBuilder(20000)"), "BIG_TEXT pre-sizes StringBuilder(20000)");
			assert(contains(kt, "_sb.append(\""), "BIG_TEXT emits chunked _sb.append calls");
		}
	}

	static function testArrayComprehensionAndFromCharCode():Void {
		var sp = span(0, 1);
		var nVar = mkVar(1, "n", TInt(32));
		var iterVar = mkVar(2, "_", TInt(32));
		var intArrTy = TClass("Array", [TInt(32)]);
		var levelsVar = mkVar(3, "levels", intArrTy);
		var compExpr = mkExpr(
			EArrayDecl([
				mkExpr(
					ERangeFor(
						iterVar,
						mkExpr(EConst(ICInt(0)), TInt(32)),
						mkExpr(ELocal(nVar), TInt(32)),
						mkExpr(EConst(ICInt(0)), TInt(32))
					),
					TVoid
				)
			]),
			intArrTy
		);
		var makeZeros = mkMethod("makeZeros", true, [nVar], intArrTy, mkExpr(EBlock([
			mkExpr(EVar(levelsVar, compExpr), TVoid),
			mkExpr(EReturn(mkExpr(ELocal(levelsVar), intArrTy)), TVoid)
		]), intArrTy));
		var codeVar = mkVar(4, "code", TInt(32));
		var fromCode = mkMethod("fromCode", true, [codeVar], TString, mkExpr(EReturn(mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("String"), TTypeRef(TString)), "fromCharCode", true), TFn([{name: "c", ty: TInt(32), isOptional: false}], TString)),
				[mkExpr(ELocal(codeVar), TInt(32))]
			),
			TString
		)), TString));
		var cls = mkSimpleClass("pkg.comp.CompTest", "CompTest", [], [makeZeros, fromCode]);
		var res = emitToSink([
			{
				name: "pkg.comp.CompTest",
				filePath: "src/pkg/comp/CompTest.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(cls)],
				dataTables: [],
				span: sp
			}
		]);
		assert(!res.ctx.hasErrors(), "array comprehension and fromCharCode emit without errors");
		var kt = res.sink.get("pkg/comp/CompTest.kt");
		assert(kt != null, "emits pkg/comp/CompTest.kt");
		if (kt != null) {
			assert(contains(kt, "run {"), "array comprehension emits run block");
			assert(contains(kt, "until n"), "array comprehension emits range loop");
			assert(contains(kt, ".add(0)"), "array comprehension appends element value");
			assert(!contains(kt, "for (_ in"), "wildcard loop variable is renamed for Kotlin");
			assert(contains(kt, "UString.fromCharCode(code)"), "String.fromCharCode routes through UString.fromCharCode");
			assert(!contains(kt, "code.toChar().toString()"), "String.fromCharCode no longer truncates to 16-bit Char");
		}
		assert(contains(KotlinRuntime.USTRING_SOURCE, "fun fromCharCode("), "UString.kt exposes fromCharCode helper");
		assert(contains(KotlinRuntime.USTRING_SOURCE, "val out = ArrayList<Int>(len)"), "UString.toCodePoints pre-allocates capacity");
		assert(contains(KotlinRuntime.SORTED_TABLE_SOURCE, "private var shared: Boolean = false") && contains(KotlinRuntime.SORTED_TABLE_SOURCE, "return SortedMapTable(keysList, valuesList, compare)"), "SortedMapTableBuilder uses copy-on-write build()");
		assert(contains(KotlinRuntime.SORTED_TABLE_SOURCE, "return SortedSetTable(items, compare)"), "SortedSetTableBuilder uses copy-on-write build()");
		assert(contains(KotlinRuntime.SORTED_TABLE_SOURCE, "EMPTY_MUTABLE_KEYS"), "SortedTable builders lazily allocate backing lists");
		assert(contains(KotlinRuntime.SORTED_TABLE_SOURCE, "private fun cmpKeys("), "SortedTable builders use primitive cmpKeys fast path");
		assert(contains(KotlinRuntime.SORTED_TABLE_SOURCE, "private var singleIntKey: Int = 0") && contains(KotlinRuntime.SORTED_TABLE_SOURCE, "fastKind = 3"), "SortedTable avoids array alloc for single-element Int tables");
		assert(contains(KotlinRuntime.SORTED_TABLE_SOURCE, "override fun equals(other: Any?): Boolean") && contains(KotlinRuntime.SORTED_TABLE_SOURCE, "override fun hashCode(): Int"), "SortedTable shims override equals and hashCode");
	}

	static function testOptionalDefaultCtorArgsAndHexParseInt():Void {
		var sp = span(0, 1);
		// 1. Non-data class with nullable ctor param and non-null field initialized via default
		var optParam = mkVar(10, "mode", TNull(TString));
		var nonDataCls = mkSimpleClass("pkg.opt.Engine", "Engine", [mkVarField("mode", TString, false, true)], []);
		nonDataCls.ctor = mkMethod("new", false, [optParam], TVoid, mkExpr(EBlock([
			mkExpr(EBinOp(
				BOAssign,
				mkExpr(EField(mkExpr(ELocal(mkVar(0, "this", TClass("pkg.opt.Engine", []))), TClass("pkg.opt.Engine", [])), "mode", false), TString),
				mkExpr(EIf(
					mkExpr(EBinOp(BONotEq, mkExpr(ELocal(optParam), TNull(TString)), mkExpr(EConst(ICNull), TNull(TString))), TBool),
					mkExpr(ELocal(optParam), TString),
					mkExpr(EConst(ICString("default")), TString)
				), TString)
			), TVoid)
		]), TVoid));
		// 2. Data class with non-null defaulted field and nullable ctor param
		var dcText = mkVar(20, "text", TString);
		var dcDisplay = mkVar(21, "displayText", TNull(TString));
		var displayField = mkVarField("displayText", TString, false, true);
		displayField.init = mkExpr(ELocal(dcText), TString);
		var dataCls = mkSimpleClass("pkg.opt.Item", "Item", [mkVarField("text", TString, false, true), displayField], []);
		dataCls.meta = [{name: "dataClass", params: []}];
		dataCls.ctor = mkMethod("new", false, [dcText, dcDisplay], TVoid, null);
		var mVar = mkVar(30, "m", TNull(TString));
		var dVar = mkVar(31, "d", TNull(TString));
		var hVar = mkVar(32, "h", TString);
		var mkEngine = mkMethod("mkEngine", true, [mVar], TClass("pkg.opt.Engine", []), mkExpr(EReturn(
			mkExpr(ENew("pkg.opt.Engine", [], [mkExpr(ELocal(mVar), TNull(TString))]), TClass("pkg.opt.Engine", []))
		), TVoid));
		var mkItem = mkMethod("mkItem", true, [dcText, dVar], TClass("pkg.opt.Item", []), mkExpr(EReturn(
			mkExpr(ENew("pkg.opt.Item", [], [mkExpr(ELocal(dcText), TString), mkExpr(ELocal(dVar), TNull(TString))]), TClass("pkg.opt.Item", []))
		), TVoid));
		var parseHex = mkMethod("parseHex", true, [hVar], TNull(TInt(32)), mkExpr(EReturn(
			mkExpr(ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Std"), TTypeRef(TClass("Std", []))), "parseInt", true), TFn([{name: "x", ty: TString, isOptional: false}], TNull(TInt(32)))),
				[mkExpr(ELocal(hVar), TString)]
			), TNull(TInt(32)))
		), TVoid));
		var callerCls = mkSimpleClass("pkg.opt.Caller", "Caller", [], [mkEngine, mkItem, parseHex]);
		var res = emitToSink([
			{
				name: "pkg.opt.Engine",
				filePath: "src/pkg/opt/Engine.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(nonDataCls), IDClass(dataCls), IDClass(callerCls)],
				dataTables: [],
				span: sp
			}
		]);
		assert(!res.ctx.hasErrors(), "optional default ctor args and hex parseInt emit without errors");
		var kt = res.sink.get("pkg/opt/Engine.kt");
		assert(kt != null, "emits pkg/opt/Engine.kt");
		if (kt != null) {
			assert(contains(kt, "return Engine(m)"), "non-data class passes nullable arg without !! or elvis");
			assert(!contains(kt, "Engine(m!!)") && !contains(kt, "Engine(m ?: "), "non-data class does not force-unwrap or elvis-coerce nullable ctor arg");
			assert(!contains(kt, "d ?: \"\"") && !contains(kt, "d!!"), "data class does not coerce runtime nullable arg to empty string or !!");
			assert(contains(kt, "if (__opt_arg_1 == null)"), "data class branches on nullability of defaulted arg");
			assert(contains(kt, "brbr.rt.FPHelper.parseInt("), "Std.parseInt lowers to configured runtime FPHelper.parseInt");
		}
	}

	static function countSubstr(s:String, needle:String):Int {
		var count = 0;
		var pos = 0;
		while (pos <= s.length - needle.length) {
			var found = s.indexOf(needle, pos);
			if (found < 0) break;
			count = count + 1;
			pos = found + needle.length;
		}
		return count;
	}

	static function testResultSwitchSingleEval():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var strTy = TString;
		var resTy = TEnum("std.Result", [intTy, strTy]);
		var clsTy = TClass("pkg.res.SingleEval", []);
		var makeCall = function():IrExpr {
			return mkExpr(
				ECall(
					mkExpr(EField(mkExpr(ETypeExpr("pkg.res.SingleEval"), TTypeRef(clsTy)), "compute", true), TFn([], resTy)),
					[]
				),
				resTy
			);
		};
		var okVal = mkVar(1, "v", intTy);
		var errVal = mkVar(2, "e", strTy);
		// 1. Expression-position switch on std.Result call with EEnumParameter in Ok branch
		var exprSwitch = mkMethod("asExpr", true, [], intTy, mkExpr(EReturn(mkExpr(
			ESwitch(
				mkExpr(EEnumIndex(makeCall()), intTy),
				[
					{
						values: [mkExpr(EConst(ICInt(0)), intTy)],
						body: mkExpr(EBlock([
							mkExpr(EVar(okVal, mkExpr(EEnumParameter(makeCall(), "std.Result", "Ok", 0), intTy)), TVoid),
							mkExpr(ELocal(okVal), intTy)
						]), intTy),
						span: sp
					},
					{
						values: [mkExpr(EConst(ICInt(1)), intTy)],
						body: mkExpr(EBlock([
							mkExpr(EVar(errVal, mkExpr(EEnumParameter(makeCall(), "std.Result", "Err", 0), strTy)), TVoid),
							mkExpr(EConst(ICInt(-1)), intTy)
						]), intTy),
						span: sp
					}
				],
				null,
				true
			),
			intTy
		)), TVoid));
		// 2. Statement-position switch on std.Result call with EEnumParameter in Ok branch
		var outVar = mkVar(3, "out", intTy);
		var stmtSwitch = mkMethod("asStmt", true, [], intTy, mkExpr(EBlock([
			mkExpr(EVar(outVar, mkExpr(EConst(ICInt(0)), intTy)), TVoid),
			mkExpr(ESwitch(
				mkExpr(EEnumIndex(makeCall()), intTy),
				[
					{
						values: [mkExpr(EConst(ICInt(0)), intTy)],
						body: mkExpr(EBlock([
							mkExpr(EVar(okVal, mkExpr(EEnumParameter(makeCall(), "std.Result", "Ok", 0), intTy)), TVoid),
							mkExpr(EBinOp(BOAssign, mkExpr(ELocal(outVar), intTy), mkExpr(ELocal(okVal), intTy)), TVoid)
						]), TVoid),
						span: sp
					},
					{
						values: [mkExpr(EConst(ICInt(1)), intTy)],
						body: mkExpr(EBinOp(BOAssign, mkExpr(ELocal(outVar), intTy), mkExpr(EConst(ICInt(-1)), intTy)), TVoid),
						span: sp
					}
				],
				null,
				true
			), TVoid),
			mkExpr(EReturn(mkExpr(ELocal(outVar), intTy)), TVoid)
		]), TVoid));
		var computeMethod = mkMethod("compute", true, [], resTy, mkExpr(EReturn(mkExpr(EConst(ICNull), resTy)), TVoid));
		var cls = mkSimpleClass("pkg.res.SingleEval", "SingleEval", [], [computeMethod, exprSwitch, stmtSwitch]);
		var res = emitToSink([
			{
				name: "pkg.res.SingleEval",
				filePath: "src/pkg/res/SingleEval.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(cls)],
				dataTables: [],
				span: sp
			}
		]);
		assert(!res.ctx.hasErrors(), "Result switch single-eval fixture emits without errors");
		var kt = res.sink.get("pkg/res/SingleEval.kt");
		assert(kt != null, "emits pkg/res/SingleEval.kt");
		if (kt != null) {
			var callCount = countSubstr(kt, "SingleEval.compute()");
			assert(callCount == 2, "expected exactly 2 SingleEval.compute() call sites (1 per switch), got " + Std.string(callCount) + " in:\n" + kt);
			assert(contains(kt, "val _subj_"), "switch hoists non-local scrutinee into _subj_ temp");
			assert(!contains(kt, "when (SingleEval.compute().ordinal)"), "when scrutinee does not call SingleEval.compute() directly");
		}
		// R91C: fsSource(true) uses BoringResult<Boolean, FsError>
		var fsWithErr = KotlinRuntime.fsSource(true);
		assert(contains(fsWithErr, "fun makeDirs(path: String): BoringResult<Boolean, FsError>"), "fsSource(true) makeDirs returns BoringResult<Boolean, FsError>");
		assert(contains(fsWithErr, "fun writeText(path: String, content: String): BoringResult<Boolean, FsError>"), "fsSource(true) writeText returns BoringResult<Boolean, FsError>");
		var fsNoErr = KotlinRuntime.fsSource(false);
		assert(contains(fsNoErr, "fun makeDirs(path: String): BoringResult<Boolean, FsError>"), "fsSource(false) uses BoringResult<Boolean, FsError>");

		// R96A: forcedNotNull propagates through KELabeledCall into EArrayLit (mutableListOf)
		var gTy = TTyNamed("pkg.Glyph", "Glyph", []);
		var gNullTy = CoreAst.nullableType(gTy);
		var g1Ident = CoreAst.mkExpr(EIdent("g1"), gNullTy, sp);
		var arrLit = CoreAst.mkExpr(EArrayLit([g1Ident]), CoreAst.arrayType(gTy, false), sp);
		var lblCall = CoreAst.mkExpr(EExt(KELabeledCall(null, "GlyphRun", [{label: "glyphs", value: arrLit}])), gTy, sp);
		var okArm:TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			pattern: PLit(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), sp)),
			guard: null,
			body: [SAssign(g1Ident, null, CoreAst.mkExpr(EIdent("v"), gTy, sp), sp)]
		};
		var errArm:TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			pattern: PLit(CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), sp)),
			guard: null,
			body: [SReturn(CoreAst.mkExpr(ELit(TLNull), gNullTy, sp), sp)]
		};
		var ordSubj = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("res"), gTy, sp), "ordinal"), CoreAst.int32Type(), sp);
		var r96File:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "pkg.R96A",
			outputPath: "pkg/R96A.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "f",
					visibility: TVPublic,
					typeParams: [],
					params: [
						{name: "res", label: null, ty: gTy, isMutable: false, isOptional: false, isInout: false, span: sp},
						{name: "v", label: null, ty: gTy, isMutable: false, isOptional: false, isInout: false, span: sp}
					],
					retType: gNullTy,
					body: [
						SExt(KSDeclStorage("g1", gNullTy, CoreAst.mkExpr(ELit(TLNull), gNullTy, sp), true, false, false)),
						SSwitch(ordSubj, [okArm, errArm], null, sp),
						SExpr(lblCall, sp),
						SReturn(CoreAst.mkExpr(ELit(TLNull), gNullTy, sp), sp)
					],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: sp
				})
			]
		};
		var kOut = brbr.targets.kotlin.ast.KotlinPrinterDecl.printFile(brbr.targets.kotlin.passes.KotlinAstPasses.runFile(r96File));
		assert(contains(kOut, "glyphs = mutableListOf(g1!!)"), "KELabeledCall propagates forcedNotNull into EArrayLit: " + kOut);

		// Long.checkedMul overflow guard for (-1L, Long.MIN_VALUE) in BeepBuiltins.kt
		var resBuiltins = emitToSink([
			{
				name: "pkg.CheckedArithSmoke",
				filePath: "src/pkg/CheckedArithSmoke.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(mkSimpleClass("pkg.CheckedArithSmoke", "CheckedArithSmoke", [], []))],
				dataTables: [],
				span: sp
			}
		]);
		resBuiltins.ctx;
		var bbSrc = resBuiltins.sink.get("BeepBuiltins.kt");
		if (bbSrc != null && contains(bbSrc, "fun Long.checkedMul(")) {
			assert(contains(bbSrc, "(this == -1L && other == Long.MIN_VALUE)"), "BeepBuiltins Long.checkedMul checks (-1L, Long.MIN_VALUE): " + bbSrc);
		}
		var arithExtSrc = resBuiltins.sink.get("BeepArithExt.kt");
		if (arithExtSrc != null) {
			assert(contains(arithExtSrc, "(this == -1L && other == Long.MIN_VALUE)"), "BeepArithExt Long.checkedMul checks (-1L, Long.MIN_VALUE)");
			assert(contains(arithExtSrc, "exp in -6143..6144"), "BeepArithExt Decimal128 checked ops verify exponent bounds");
		}

		// Direct KotlinCompiler check with root ArithErr + std.Result to verify BeepArithExt.kt
		var arithErrEnum:IrEnumDecl = {
			typeId: 901,
			fullName: "ArithErr",
			pack: [],
			name: "ArithErr",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [{name: "Overflow", index: 0, args: [], ty: TEnum("ArithErr", []), declOrder: 0, span: sp}],
			declOrder: 0,
			span: sp
		};
		var resWithArith = emitToSink([
			{
				name: "ArithErr",
				filePath: "src/ArithErr.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDEnum(arithErrEnum)],
				dataTables: [],
				span: sp
			},
			{
				name: "std.Result",
				filePath: "src/std/Result.hx",
				fileIdx: 1,
				imports: [],
				decls: [IDClass(mkSimpleClass("std.Result", "Result", [], []))],
				dataTables: [],
				span: sp
			}
		]);
		var aeKt = resWithArith.sink.get("BeepArithExt.kt");
		if (aeKt != null) {
			assert(contains(aeKt, "(this == -1L && other == Long.MIN_VALUE)"), "BeepArithExt checks (-1L, Long.MIN_VALUE) overflow");
			assert(contains(aeKt, "norm.precision() <= 34 && (norm.signum() == 0 || exp in -6143..6144)"), "BeepArithExt Decimal128 checks precision and exponent bounds");
		}

		// EBlockExpr tail must not rewrite shadowed block-local SLocal names
		var paramName = "x";
		var shadowFile:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "pkg.BlockShadow",
			outputPath: "pkg/BlockShadow.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "f",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: paramName, label: null, ty: CoreAst.int32Type(), isMutable: false, isOptional: false, isInout: false, span: sp}],
					retType: CoreAst.int32Type(),
					body: [
						SAssign(CoreAst.mkExpr(EIdent(paramName), CoreAst.int32Type(), sp), null, CoreAst.mkExpr(EBinary(TBAdd, CoreAst.mkExpr(EIdent(paramName), CoreAst.int32Type(), sp), CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), sp)), CoreAst.int32Type(), sp), sp),
						SReturn(CoreAst.mkExpr(EBlockExpr(
							[SLocal(paramName, CoreAst.int32Type(), TMFinal, CoreAst.mkExpr(ELit(TLInt("42", 32, true)), CoreAst.int32Type(), sp), sp)],
							CoreAst.mkExpr(EIdent(paramName), CoreAst.int32Type(), sp)
						), CoreAst.int32Type(), sp), sp)
					],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: sp
				})
			]
		};
		var shadowOut = brbr.targets.kotlin.ast.KotlinPrinterDecl.printFile(brbr.targets.kotlin.passes.KotlinAstPasses.runFile(shadowFile));
		assert(contains(shadowOut, "val x: Int = 42"), "EBlockExpr keeps shadowed local x: " + shadowOut);
		assert(!contains(shadowOut, "val x: Int = 42\n            x_"), "EBlockExpr tail does not rewrite shadowed x to param copy: " + shadowOut);

		// collectArmDefAssignedNonNull must not promote nullable RHS to forcedNotNull
		var nullStrTy = CoreAst.nullableType(CoreAst.stringType());
		var maybeNullCall = CoreAst.mkExpr(ECall(TCTFreeFunc("maybeNull", null), []), nullStrTy, sp);
		var nullableArm:TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			pattern: PLit(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), sp)),
			guard: null,
			body: [SAssign(CoreAst.mkExpr(EIdent("s"), nullStrTy, sp), null, maybeNullCall, sp)]
		};
		var nullableDefFile:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "pkg.NullableArmAssign",
			outputPath: "pkg/NullableArmAssign.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "f",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: "tag", label: null, ty: CoreAst.int32Type(), isMutable: false, isOptional: false, isInout: false, span: sp}],
					retType: nullStrTy,
					body: [
						SExt(KSDeclStorage("s", nullStrTy, CoreAst.mkExpr(ELit(TLNull), nullStrTy, sp), true, false, false)),
						SSwitch(CoreAst.mkExpr(EIdent("tag"), CoreAst.int32Type(), sp), [nullableArm], [SReturn(CoreAst.mkExpr(ELit(TLNull), nullStrTy, sp), sp)], sp),
						SReturn(CoreAst.mkExpr(EIdent("s"), nullStrTy, sp), sp)
					],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: sp
				})
			]
		};
		var nullableDefOut = brbr.targets.kotlin.ast.KotlinPrinterDecl.printFile(brbr.targets.kotlin.passes.KotlinAstPasses.runFile(nullableDefFile));
		assert(!contains(nullableDefOut, "s!!"), "nullable RHS in switch arm must not force s!!: " + nullableDefOut);

		// ELambda parameter shadowing outer narrowed/null-initialized variable must not leak outer state
		var lamShadowFile:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "pkg.LambdaNullShadow",
			outputPath: "pkg/LambdaNullShadow.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "f",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: "p", label: null, ty: nullStrTy, isMutable: false, isOptional: false, isInout: false, span: sp}],
					retType: CoreAst.int32Type(),
					body: [
						SIf(
							CoreAst.mkExpr(EBinary(TBNotEq, CoreAst.mkExpr(EIdent("p"), nullStrTy, sp), CoreAst.mkExpr(ELit(TLNull), nullStrTy, sp)), CoreAst.boolType(), sp),
							[
								SLocal("fn", TTyFn([{name: "p", ty: nullStrTy, isOptional: false}], CoreAst.nullableType(CoreAst.int32Type())), TMFinal,
									CoreAst.mkExpr(ELambda(
										[{name: "p", label: null, ty: nullStrTy, isMutable: false, isOptional: false, isInout: false, span: sp}],
										CoreAst.nullableType(CoreAst.int32Type()),
										TLBExpr(CoreAst.mkExpr(EExt(KESafeCall(CoreAst.mkExpr(EIdent("p"), nullStrTy, sp), "length")), CoreAst.nullableType(CoreAst.int32Type()), sp))
									), TTyFn([{name: "p", ty: nullStrTy, isOptional: false}], CoreAst.nullableType(CoreAst.int32Type())), sp),
									sp
								)
							],
							null,
							sp
						),
						SReturn(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), sp), sp)
					],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: sp
				})
			]
		};
		var lamShadowOut = brbr.targets.kotlin.ast.KotlinPrinterDecl.printFile(brbr.targets.kotlin.passes.KotlinAstPasses.runFile(lamShadowFile));
		assert(contains(lamShadowOut, "p?.length"), "ELambda parameter keeps safe call when shadowing narrowed outer p: " + lamShadowOut);

		// SLocal redeclaration and nullable SAssign must clear narrowed
		var narrowResetFile:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "pkg.NarrowReset",
			outputPath: "pkg/NarrowReset.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "f",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: "v", label: null, ty: nullStrTy, isMutable: false, isOptional: false, isInout: false, span: sp}],
					retType: CoreAst.nullableType(CoreAst.int32Type()),
					body: [
						SLocal("x", nullStrTy, TMVar, CoreAst.mkExpr(ELit(TLString("hi")), CoreAst.stringType(), sp), sp),
						SIf(
							CoreAst.mkExpr(EBinary(TBNotEq, CoreAst.mkExpr(EIdent("x"), nullStrTy, sp), CoreAst.mkExpr(ELit(TLNull), nullStrTy, sp)), CoreAst.boolType(), sp),
							[
								SAssign(CoreAst.mkExpr(EIdent("x"), nullStrTy, sp), null, CoreAst.mkExpr(ELit(TLNull), nullStrTy, sp), sp),
								SReturn(CoreAst.mkExpr(EExt(KESafeCall(CoreAst.mkExpr(EIdent("x"), nullStrTy, sp), "length")), CoreAst.nullableType(CoreAst.int32Type()), sp), sp)
							],
							null,
							sp
						),
						SReturn(CoreAst.mkExpr(ELit(TLNull), CoreAst.nullableType(CoreAst.int32Type()), sp), sp)
					],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: sp
				})
			]
		};
		var narrowResetOut = brbr.targets.kotlin.ast.KotlinPrinterDecl.printFile(brbr.targets.kotlin.passes.KotlinAstPasses.runFile(narrowResetFile));
		assert(contains(narrowResetOut, "x?.length"), "SAssign null clears narrowed so safe call is preserved: " + narrowResetOut);
	}

	static function testMultiCatchWithStringBranch():Void {
		var sp = span(0, 1);
		var strTy = IrType.TString;
		var ioTy = IrType.TClass("java.io.IOException", []);
		var vIo = mkVar(801, "err", ioTy);
		var vMsg = mkVar(802, "msg", strTy);
		var tryExpr:IrExpr = mkExpr(ETry(
			mkExpr(EReturn(mkExpr(EConst(ICString("ok")), strTy)), strTy),
			[
				{
					local: vIo,
					body: mkExpr(EReturn(mkExpr(EConst(ICString("io")), strTy)), strTy),
					span: sp
				},
				{
					local: vMsg,
					body: mkExpr(EReturn(mkExpr(ELocal(vMsg), strTy)), strTy),
					span: sp
				}
			]
		), strTy);
		var cls:IrClassDecl = {
			typeId: 800,
			name: "MultiCatchDemo",
			fullName: "pkg.MultiCatchDemo",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [{
				name: "run",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], strTy),
				kind: IFKMethod({
					args: [],
					retTy: strTy,
					body: mkExpr(EBlock([tryExpr]), strTy),
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			}],
			declOrder: 0,
			span: sp
		};
		var mod:IrModule = {
			name: "pkg.MultiCatchDemo",
			filePath: "src/pkg/MultiCatchDemo.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var emitted = emitToSink([mod]);
		var kt = emitted.sink.get("pkg/MultiCatchDemo.kt");
		assert(kt != null, "emits pkg/MultiCatchDemo.kt");
		if (kt != null) {
			assert(!contains(kt, "is String"), "multi-catch does not emit illegal 'is String' check: " + kt);
			assert(!contains(kt, "as String"), "multi-catch does not emit illegal 'as String' cast: " + kt);
			assert(contains(kt, "err_ex.message ?: err_ex.toString()"), "multi-catch binds String catch via message ?: toString(): " + kt);
		}
	}

	static function testMathMaxMinNonLiteralIntCoercion():Void {
		var sp = span(0, 1);
		var f64Ty = IrType.TFloat(FRValue);
		var f32Ty = IrType.TFloat(FRValue);
		var i32Ty = IrType.TInt(32);
		var vX = mkVar(901, "x", f64Ty);
		var vN = mkVar(902, "n", i32Ty);
		var vXf = mkVar(903, "xf", f32Ty);
		var makeCall = function(method:String, a:IrExpr, b:IrExpr, retTy:IrType):IrExpr {
			return mkExpr(
				ECall(
					mkExpr(EField(mkExpr(ETypeExpr("Math"), TTypeRef(TClass("Math", []))), method, true), TFn([{name: "a", ty: retTy, isOptional: false}, {name: "b", ty: retTy, isOptional: false}], retTy)),
					[a, b]
				),
				retTy
			);
		};
		var cls:IrClassDecl = {
			typeId: 900,
			name: "MathMaxMinDemo",
			fullName: "pkg.MathMaxMinDemo",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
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
					name: "maxRightInt",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "x", ty: f64Ty, isOptional: false}, {name: "n", ty: i32Ty, isOptional: false}], f64Ty),
					kind: IFKMethod({
						args: [vX, vN],
						retTy: f64Ty,
						body: mkExpr(EReturn(makeCall("max", mkExpr(ELocal(vX), f64Ty), mkExpr(ELocal(vN), i32Ty), f64Ty)), f64Ty),
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "minLeftInt",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "n", ty: i32Ty, isOptional: false}, {name: "xf", ty: f32Ty, isOptional: false}], f32Ty),
					kind: IFKMethod({
						args: [vN, vXf],
						retTy: f32Ty,
						body: mkExpr(EReturn(makeCall("min", mkExpr(ELocal(vN), i32Ty), mkExpr(ELocal(vXf), f32Ty), f32Ty)), f32Ty),
						span: sp
					}),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};
		var mod:IrModule = {
			name: "pkg.MathMaxMinDemo",
			filePath: "src/pkg/MathMaxMinDemo.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var emitted = emitToSink([mod]);
		var kt = emitted.sink.get("pkg/MathMaxMinDemo.kt");
		assert(kt != null, "emits pkg/MathMaxMinDemo.kt");
		if (kt != null) {
			assert(contains(kt, "kotlin.math.max(x, n.toDouble())"), "max(Double, Int) coerces variable toDouble(): " + kt);
			assert(contains(kt, "kotlin.math.min(n.toDouble(), xf)"), "min(Int, Double) coerces variable toDouble(): " + kt);
		}
		var emittedF32 = emitToSink([mod], [{key: "float-precision", value: "f32"}]);
		var ktF32 = emittedF32.sink.get("pkg/MathMaxMinDemo.kt");
		assert(ktF32 != null, "emits pkg/MathMaxMinDemo.kt (f32)");
		if (ktF32 != null) {
			assert(contains(ktF32, "kotlin.math.max(x, n.toFloat())"), "max(Float, Int) coerces variable toFloat(): " + ktF32);
			assert(contains(ktF32, "kotlin.math.min(n.toFloat(), xf)"), "min(Int, Float) coerces variable toFloat(): " + ktF32);
		}
	}

	static function testFloat32CompoundAssignCachesImpureLvalue():Void {
		var i32Ty = IrType.TInt(32);
		var f32Ty = IrType.TFloat(FRValue);
		var arrF32Ty = TClass("Array", [f32Ty]);
		var boxTy = TClass("pkg.Box", []);
		var voidTy = TVoid;
		var s:IrSpan = {fileIdx: 0, line: 1, col: 1, start: 0, end: 1};

		var boxCls:IrClassDecl = {
			typeId: 910,
			name: "Box",
			fullName: "pkg.Box",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [mkVarField("x", f32Ty, false, false)],
			statics: [],
			declOrder: 0,
			span: s
		};

		var getArrCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("pkg.F32CompoundDemo"), TClass("pkg.F32CompoundDemo", [])), "getArr", true), TFn([], arrF32Ty)), []), arrF32Ty);
		var nextIdxCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("pkg.F32CompoundDemo"), TClass("pkg.F32CompoundDemo", [])), "nextIdx", true), TFn([], i32Ty)), []), i32Ty);
		var arrElemLhs = mkExpr(EArray(getArrCall, nextIdxCall), f32Ty);
		var bumpArrBody = mkExpr(EBlock([
			mkExpr(EBinOp(BOAssignOp(BOAdd), arrElemLhs, mkExpr(EConst(ICFloat("1.0")), f32Ty)), f32Ty)
		]), voidTy);

		var vScale = mkVar(10, "scale", f32Ty);
		var getObjCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("pkg.F32CompoundDemo"), TClass("pkg.F32CompoundDemo", [])), "getObj", true), TFn([], boxTy)), []), boxTy);
		var objFieldLhs = mkExpr(EField(getObjCall, "x", false), f32Ty);
		var scaleObjBody = mkExpr(EBlock([
			mkExpr(EBinOp(BOAssignOp(BOMul), objFieldLhs, mkExpr(ELocal(vScale), f32Ty)), f32Ty)
		]), voidTy);

		var demoCls:IrClassDecl = {
			typeId: 911,
			name: "F32CompoundDemo",
			fullName: "pkg.F32CompoundDemo",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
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
					name: "getArr",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], arrF32Ty),
					kind: IFKMethod({
						args: [],
						retTy: arrF32Ty,
						body: mkExpr(EReturn(mkExpr(EArrayDecl([mkExpr(EConst(ICFloat("0.0")), f32Ty)]), arrF32Ty)), arrF32Ty),
						span: s
					}),
					init: null,
					declOrder: 0,
					span: s
				},
				{
					name: "nextIdx",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], i32Ty),
					kind: IFKMethod({
						args: [],
						retTy: i32Ty,
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), i32Ty)), i32Ty),
						span: s
					}),
					init: null,
					declOrder: 1,
					span: s
				},
				{
					name: "getObj",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], boxTy),
					kind: IFKMethod({
						args: [],
						retTy: boxTy,
						body: mkExpr(EReturn(mkExpr(ENew("pkg.Box", [], []), boxTy)), boxTy),
						span: s
					}),
					init: null,
					declOrder: 2,
					span: s
				},
				{
					name: "bumpArr",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], voidTy),
					kind: IFKMethod({
						args: [],
						retTy: voidTy,
						body: bumpArrBody,
						span: s
					}),
					init: null,
					declOrder: 3,
					span: s
				},
				{
					name: "scaleObj",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "scale", ty: f32Ty, isOptional: false}], voidTy),
					kind: IFKMethod({
						args: [vScale],
						retTy: voidTy,
						body: scaleObjBody,
						span: s
					}),
					init: null,
					declOrder: 4,
					span: s
				}
			],
			declOrder: 1,
			span: s
		};

		var mod:IrModule = {
			name: "pkg.F32CompoundDemo",
			filePath: "src/pkg/F32CompoundDemo.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(boxCls), IDClass(demoCls)],
			dataTables: [],
			span: s
		};
		var emitted = emitToSink([mod], [{key: "float-precision", value: "f32"}]);
		var kt = emitted.sink.get("pkg/F32CompoundDemo.kt");
		assert(kt != null, "emits pkg/F32CompoundDemo.kt");
		if (kt != null) {
			assert(contains(kt, "val _lv_b_"), "caches impure receiver in val _lv_b_*: " + kt);
			assert(contains(kt, "val _lv_i_"), "caches impure index in val _lv_i_*: " + kt);
			assert(!contains(kt, "getArr()[nextIdx()]"), "does not emit uncached getArr()[nextIdx()]: " + kt);
			assert(!contains(kt, "getObj().x"), "does not emit uncached getObj().x: " + kt);
		}
	}

	static function testArraySliceSingleEvalArgs():Void {
		var s = span(0, 1);
		var i32Ty = IrType.TInt(32);
		var voidTy = TVoid;
		var arrTy = TClass("Array", [i32Ty]);
		var vArr = mkVar(1, "arr", arrTy);
		var demoRef = mkExpr(ETypeExpr("pkg.SliceEvalDemo"), TClass("pkg.SliceEvalDemo", []));
		var nextPosCall = mkExpr(ECall(mkExpr(EField(demoRef, "nextPos", true), TFn([], i32Ty)), []), i32Ty);
		var nextEndCall = mkExpr(ECall(mkExpr(EField(demoRef, "nextEnd", true), TFn([], i32Ty)), []), i32Ty);
		var sliceCall = mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(vArr), arrTy), "slice", false), TFn([{name: "pos", ty: i32Ty, isOptional: false}, {name: "end", ty: i32Ty, isOptional: false}], arrTy)), [nextPosCall, nextEndCall]), arrTy);

		var cls:IrClassDecl = {
			typeId: 912,
			name: "SliceEvalDemo",
			fullName: "pkg.SliceEvalDemo",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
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
					name: "nextPos",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], i32Ty),
					kind: IFKMethod({
						args: [],
						retTy: i32Ty,
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), i32Ty)), i32Ty),
						span: s
					}),
					init: null,
					declOrder: 0,
					span: s
				},
				{
					name: "nextEnd",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], i32Ty),
					kind: IFKMethod({
						args: [],
						retTy: i32Ty,
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(-1)), i32Ty)), i32Ty),
						span: s
					}),
					init: null,
					declOrder: 1,
					span: s
				},
				{
					name: "runSlice",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "arr", ty: arrTy, isOptional: false}], arrTy),
					kind: IFKMethod({
						args: [vArr],
						retTy: arrTy,
						body: mkExpr(EBlock([mkExpr(EReturn(sliceCall), voidTy)]), arrTy),
						span: s
					}),
					init: null,
					declOrder: 2,
					span: s
				}
			],
			declOrder: 0,
			span: s
		};

		var mod:IrModule = {
			name: "pkg.SliceEvalDemo",
			filePath: "src/pkg/SliceEvalDemo.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: s
		};
		var emitted = emitToSink([mod], []);
		var kt = emitted.sink.get("pkg/SliceEvalDemo.kt");
		assert(kt != null, "emits pkg/SliceEvalDemo.kt");
		if (kt != null) {
			assert(contains(kt, "val __sl_p_"), "binds slice pos arg to unique val __sl_p_*: " + kt);
			assert(contains(kt, "val __sl_e_raw_"), "binds slice end arg to unique val __sl_e_raw_*: " + kt);
			assert(kt.split("SliceEvalDemo.nextPos()").length == 2, "evaluates nextPos() exactly once in slice: " + kt);
			assert(kt.split("SliceEvalDemo.nextEnd()").length == 2, "evaluates nextEnd() exactly once in slice: " + kt);
		}
	}

	static function testBytesMethodsSingleEvalAndOrder():Void {
		var s = span(0, 1);
		var i32Ty = IrType.TInt(32);
		var voidTy = TVoid;
		var strTy = TString;
		var bytesTy = TClass("haxe.io.Bytes", []);
		var demoRef = mkExpr(ETypeExpr("pkg.BytesEvalDemo"), TClass("pkg.BytesEvalDemo", []));
		var mkCall = function(name:String, ret:IrType) {
			return mkExpr(ECall(mkExpr(EField(demoRef, name, true), TFn([], ret)), []), ret);
		};
		var fnArg = function(n:String, t:IrType):bir.IrTypes.IrFnArg return {name: n, ty: t, isOptional: false, isInout: false};
		var blitCall = mkExpr(
			ECall(mkExpr(EField(mkCall("getDst", bytesTy), "blit", false), TFn([fnArg("pos", i32Ty), fnArg("src", bytesTy), fnArg("srcpos", i32Ty), fnArg("len", i32Ty)], voidTy)),
				[mkCall("nextDp", i32Ty), mkCall("getSrc", bytesTy), mkCall("nextSp", i32Ty), mkCall("nextLen", i32Ty)]),
			voidTy
		);
		var subCall = mkExpr(
			ECall(mkExpr(EField(mkCall("getSrc", bytesTy), "sub", false), TFn([fnArg("pos", i32Ty), fnArg("len", i32Ty)], bytesTy)),
				[mkCall("nextSp", i32Ty), mkCall("nextLen", i32Ty)]),
			bytesTy
		);
		var fillCall = mkExpr(
			ECall(mkExpr(EField(mkCall("getDst", bytesTy), "fill", false), TFn([fnArg("pos", i32Ty), fnArg("len", i32Ty), fnArg("value", i32Ty)], voidTy)),
				[mkCall("nextDp", i32Ty), mkCall("nextLen", i32Ty), mkCall("nextVal", i32Ty)]),
			voidTy
		);
		var getStrCall = mkExpr(
			ECall(mkExpr(EField(mkCall("getSrc", bytesTy), "getString", false), TFn([fnArg("pos", i32Ty), fnArg("len", i32Ty)], strTy)),
				[mkCall("nextSp", i32Ty), mkCall("nextLen", i32Ty)]),
			strTy
		);
		var helper = function(name:String, ret:IrType, order:Int):IrField {
			var retVal = if (ret == bytesTy) {
				mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("haxe.io.Bytes"), bytesTy), "alloc", true), TFn([fnArg("length", i32Ty)], bytesTy)), [mkExpr(EConst(ICInt(4)), i32Ty)]), bytesTy);
			} else {
				mkExpr(EConst(ICInt(1)), i32Ty);
			};
			return {
				name: name,
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], ret),
				kind: IFKMethod({
					args: [],
					retTy: ret,
					body: mkExpr(EReturn(retVal), ret),
					span: s
				}),
				init: null,
				declOrder: order,
				span: s
			};
		};
		var cls:IrClassDecl = {
			typeId: 913,
			name: "BytesEvalDemo",
			fullName: "pkg.BytesEvalDemo",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [
				helper("getDst", bytesTy, 0),
				helper("getSrc", bytesTy, 1),
				helper("nextDp", i32Ty, 2),
				helper("nextSp", i32Ty, 3),
				helper("nextLen", i32Ty, 4),
				helper("nextVal", i32Ty, 5),
				{
					name: "runAll",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], strTy),
					kind: IFKMethod({
						args: [],
						retTy: strTy,
						body: mkExpr(EBlock([
							blitCall,
							mkExpr(EVar(mkVar(1, "subRes", bytesTy), subCall), voidTy),
							fillCall,
							mkExpr(EReturn(getStrCall), voidTy)
						]), strTy),
						span: s
					}),
					init: null,
					declOrder: 6,
					span: s
				}
			],
			declOrder: 0,
			span: s
		};
		var mod:IrModule = {
			name: "pkg.BytesEvalDemo",
			filePath: "src/pkg/BytesEvalDemo.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: s
		};
		var emitted = emitToSink([mod], []);
		var kt = emitted.sink.get("pkg/BytesEvalDemo.kt");
		assert(kt != null, "emits pkg/BytesEvalDemo.kt");
		if (kt != null) {
			var iDst = kt.indexOf("val __bl_dst_");
			var iDp = kt.indexOf("val __bl_dp_");
			var iSrc = kt.indexOf("val __bl_src_");
			var iSp = kt.indexOf("val __bl_sp_");
			var iLen = kt.indexOf("val __bl_len_");
			assert(iDst >= 0 && iDp > iDst && iSrc > iDp && iSp > iSrc && iLen > iSp, "binds blit operands strictly left-to-right: " + kt);
			assert(contains(kt, "val __bs_p_") && contains(kt, "val __bs_l_"), "binds sub operands to temp vals: " + kt);
			assert(contains(kt, "val __bf_p_") && contains(kt, "val __bf_l_") && contains(kt, "val __bf_v_"), "binds fill operands to temp vals: " + kt);
			assert(contains(kt, "val __bg_p_") && contains(kt, "val __bg_l_"), "binds getString operands to temp vals: " + kt);
			assert(!contains(kt, "nextSp() + nextLen()"), "does not re-evaluate offset+len in copyOfRange/decodeToString: " + kt);
		}
	}

	static function testValueClassScopeIsolation():Void {
		var s = span(0, 1);
		var i32Ty = IrType.TInt(32);
		var boolTy = TBool;
		var voidTy = TVoid;
		var vcA = TAbstract("pkg.Meter", [], i32Ty);
		var vFlag = mkVar(1, "flag", boolTy);
		var vInnerX = mkVar(2, "x", vcA);
		var vOuterX = mkVar(3, "x", i32Ty);

		var absDecl:bir.IrAst.IrAbstractDecl = {
			typeId: 914,
			name: "Meter",
			fullName: "pkg.Meter",
			implFullName: "pkg._Meter.Meter_Impl_",
			pack: ["pkg"],
			metaFlags: DeclMetaFlags.VALUE_TYPE,
			meta: [],
			reprRole: RRValueType,
			capFlags: 0,
			typeParams: [],
			underlying: i32Ty,
			fromTypes: [],
			toTypes: [],
			fields: [],
			statics: [],
			declOrder: 0,
			span: s
		};
		var fnBody = mkExpr(EBlock([
			mkExpr(EVar(vOuterX, mkExpr(EConst(ICInt(2)), i32Ty)), voidTy),
			mkExpr(EIf(
				mkExpr(ELocal(vFlag), boolTy),
				mkExpr(EBlock([
					mkExpr(EVar(vInnerX, mkExpr(EConst(ICInt(1)), vcA)), voidTy)
				]), voidTy),
				null
			), voidTy),
			mkExpr(EReturn(mkExpr(ELocal(vOuterX), i32Ty)), voidTy)
		]), vcA);
		var cls:IrClassDecl = {
			typeId: 915,
			name: "ScopeIsoDemo",
			fullName: "pkg.ScopeIsoDemo",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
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
					name: "pick",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "flag", ty: boolTy, isOptional: false}], vcA),
					kind: IFKMethod({
						args: [vFlag],
						retTy: vcA,
						body: fnBody,
						span: s
					}),
					init: null,
					declOrder: 0,
					span: s
				}
			],
			declOrder: 1,
			span: s
		};
		var mod:IrModule = {
			name: "pkg.ScopeIsoDemo",
			filePath: "src/pkg/ScopeIsoDemo.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDAbstract(absDecl), IDClass(cls)],
			dataTables: [],
			span: s
		};
		var emitted = emitToSink([mod], []);
		var kt = emitted.sink.get("pkg/ScopeIsoDemo.kt");
		assert(kt != null, "emits pkg/ScopeIsoDemo.kt");
		if (kt != null) {
			assert(contains(kt, "return Meter(x)"), "outer scope keeps Int x and wraps return Meter(x) after inner block local x: Meter: " + kt);
		}
	}

	static function testWidenedNullableCtorFieldChecksReturnArgs():Void {
		var s = span(0, 1);
		var i32Ty = IrType.TInt(32);
		var voidTy = TVoid;
		var boxTy = TClass("pkg.RetArgBox", []);
		var optBoxTy = TNull(boxTy);
		var boxCls:IrClassDecl = {
			typeId: 916,
			name: "RetArgBox",
			fullName: "pkg.RetArgBox",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				mkVarField("num", i32Ty, false, false),
				{
					name: "use",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "n", ty: i32Ty, isOptional: false}], i32Ty),
					kind: IFKMethod({
						args: [mkVar(1, "n", i32Ty)],
						retTy: i32Ty,
						body: mkExpr(EReturn(mkExpr(ELocal(mkVar(1, "n", i32Ty)), i32Ty)), voidTy),
						span: s
					}),
					init: null,
					declOrder: 1,
					span: s
				}
			],
			statics: [],
			declOrder: 0,
			span: s
		};
		var vA = mkVar(2, "pA", optBoxTy);
		var vB = mkVar(3, "pB", optBoxTy);
		var thisRef = mkExpr(EConst(ICThis), TClass("pkg.RetArgOwner", []));
		var ctorBody = mkExpr(EBlock([
			mkExpr(EBinOp(BOAssign, mkExpr(EField(thisRef, "a", false), boxTy), mkExpr(ELocal(vA), optBoxTy)), boxTy),
			mkExpr(EBinOp(BOAssign, mkExpr(EField(thisRef, "b", false), boxTy), mkExpr(ELocal(vB), optBoxTy)), boxTy)
		]), voidTy);
		var runBody = mkExpr(EReturn(
			mkExpr(ECall(
				mkExpr(EField(mkExpr(EField(thisRef, "a", false), boxTy), "use", false), TFn([{name: "n", ty: i32Ty, isOptional: false}], i32Ty)),
				[mkExpr(EField(mkExpr(EField(thisRef, "b", false), boxTy), "num", false), i32Ty)]
			), i32Ty)
		), voidTy);
		var ownerCls:IrClassDecl = {
			typeId: 917,
			name: "RetArgOwner",
			fullName: "pkg.RetArgOwner",
			pack: ["pkg"],
			metaFlags: 0,
			meta: [],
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
				ty: TFn([{name: "pA", ty: optBoxTy, isOptional: false}, {name: "pB", ty: optBoxTy, isOptional: false}], voidTy),
				kind: IFKMethod({
					args: [vA, vB],
					retTy: voidTy,
					body: ctorBody,
					span: s
				}),
				init: null,
				declOrder: 0,
				span: s
			},
			fields: [
				mkVarField("a", boxTy, false, false),
				mkVarField("b", boxTy, false, false),
				{
					name: "run",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], i32Ty),
					kind: IFKMethod({
						args: [],
						retTy: i32Ty,
						body: runBody,
						span: s
					}),
					init: null,
					declOrder: 2,
					span: s
				}
			],
			statics: [],
			declOrder: 1,
			span: s
		};
		var mod:IrModule = {
			name: "pkg.RetArgOwner",
			filePath: "src/pkg/RetArgOwner.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(boxCls), IDClass(ownerCls)],
			dataTables: [],
			span: s
		};
		var emitted = emitToSink([mod], []);
		var kt = emitted.sink.get("pkg/RetArgOwner.kt");
		assert(kt != null, "emits pkg/RetArgOwner.kt");
		if (kt != null) {
			assert(contains(kt, "var a: RetArgBox?"), "widens exempt return receiver field a: " + kt);
			assert(!contains(kt, "var b: RetArgBox?"), "does not widen arg-dereferenced field b: " + kt);
		}
	}

	static function testCrossModuleInternalTypeAliasDowngrade():Void {
		var s = CoreAst.emptySpan();
		var rawTy = CoreAst.namedType("driver.RawSourceSet", "RawSourceSet", []);
		var aliasTy = CoreAst.namedType("driver.SourceSet", "SourceSet", []);
		var listAliasTy = CoreAst.namedType("MutableList", "MutableList", [aliasTy]);
		var optAliasTy = CoreAst.nullableType(aliasTy);
		var rawFile:TFile<brbr.targets.kotlin.ast.KotlinExt.KotlinDeclExt, brbr.targets.kotlin.ast.KotlinExt.KotlinStmtExt, brbr.targets.kotlin.ast.KotlinExt.KotlinExprExt, brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt> = {
			moduleName: "driver.Config",
			outputPath: "driver/Config.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DClass({
				fullName: "driver.RawSourceSet",
				name: "RawSourceSet",
				visibility: TVInternal,
				isValueType: false,
				isDataClass: true,
				isFinal: true,
				typeParams: [],
				superType: null,
				interfaces: [],
				ctor: null,
				fields: [],
				methods: [],
				statics: [],
				staticMethods: [],
				span: s
			})]
		};
		var aliasFile:TFile<brbr.targets.kotlin.ast.KotlinExt.KotlinDeclExt, brbr.targets.kotlin.ast.KotlinExt.KotlinStmtExt, brbr.targets.kotlin.ast.KotlinExt.KotlinExprExt, brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt> = {
			moduleName: "driver.SourceSet",
			outputPath: "driver/SourceSet.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DTypeAlias("SourceSet", TVPublic, [], rawTy, s)]
		};
		var projFile:TFile<brbr.targets.kotlin.ast.KotlinExt.KotlinDeclExt, brbr.targets.kotlin.ast.KotlinExt.KotlinStmtExt, brbr.targets.kotlin.ast.KotlinExt.KotlinExprExt, brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt> = {
			moduleName: "driver.Project",
			outputPath: "driver/Project.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DClass({
				fullName: "driver.Project",
				name: "Project",
				visibility: TVPublic,
				isValueType: false,
				isDataClass: false,
				isFinal: false,
				typeParams: [],
				superType: null,
				interfaces: [],
				ctor: {
					name: "new",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: "sourceSets", label: null, ty: listAliasTy, defaultExpr: null, isOptional: false, isMutable: false, isInout: false, span: s}],
					retType: CoreAst.unitType(),
					body: [],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: s
				},
				fields: [{
					name: "sourceSets",
					ty: listAliasTy,
					visibility: TVPublic,
					mutability: TMFinal,
					isStatic: false,
					init: null,
					span: s
				}],
				methods: [{
					name: "findSourceSet",
					visibility: TVPublic,
					typeParams: [],
					params: [],
					retType: optAliasTy,
					body: [],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: s
				}],
				statics: [],
				staticMethods: [{
					name: "formatSourceSet",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: "set", label: null, ty: aliasTy, defaultExpr: null, isOptional: false, isMutable: false, isInout: false, span: s}],
					retType: CoreAst.stringType(),
					body: [],
					isStatic: true,
					isAsync: false,
					isOverride: false,
					span: s
				}],
				span: s
			})]
		};
		brbr.targets.kotlin.lower.KotlinLowerControlAndDecl.downgradeCrossModulePrivateTypeAliases([rawFile, aliasFile, projFile]);
		switch (aliasFile.decls[0]) {
			case DTypeAlias(_, vis, _, _, _):
				assert(vis == TVInternal, "cross-module public typealias referencing internal class downgrades to internal");
			case _:
				assert(false, "expected DTypeAlias");
		}
		switch (projFile.decls[0]) {
			case DClass(proj):
				assert(proj.fields[0].visibility == TVInternal, "public field using downgraded alias becomes internal");
				assert(proj.ctor != null && proj.ctor.visibility == TVInternal, "public ctor using downgraded alias becomes internal");
				assert(proj.methods[0].visibility == TVInternal, "public method using downgraded alias becomes internal");
				assert(proj.staticMethods[0].visibility == TVInternal, "public static method using downgraded alias becomes internal");
			case _:
				assert(false, "expected DClass");
		}
		var printed = brbr.targets.kotlin.ast.KotlinPrinterDecl.printFile(projFile);
		assert(contains(printed, "internal constructor("), "printed Project emits internal constructor: " + printed);
		assert(contains(printed, "internal val sourceSets:"), "printed Project emits internal val sourceSets: " + printed);
		assert(contains(printed, "internal fun copy("), "printed Project emits internal fun copy: " + printed);
	}

	static function testNullableArraySliceAndNegIntMinLowering():Void {
		var s = span(0, 1);
		var i32Ty = IrType.TInt(32);
		var arrTy = TClass("Array", [i32Ty]);
		var nullArrTy = TNull(arrTy);
		var voidTy = TVoid;
		var vArr:IrVar = {id: 1, name: "values", ty: nullArrTy, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: s};
		var vFrom:IrVar = {id: 2, name: "from", ty: i32Ty, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: s};
		var vTo:IrVar = {id: 3, name: "to", ty: i32Ty, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: s};
		var nullableSliceFnTy = TNull(TFn([{name: "pos", ty: i32Ty, isOptional: false}, {name: "end", ty: i32Ty, isOptional: false}], arrTy));
		var sliceCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(vArr), nullArrTy), "slice", false), nullableSliceFnTy), [mkExpr(ELocal(vFrom), i32Ty), mkExpr(ELocal(vTo), i32Ty)]),
			arrTy
		);
		var negMinExpr = mkExpr(EUnOp(UONeg, false, mkExpr(EConst(ICInt(-2147483648)), i32Ty)), i32Ty);
		var cls:IrClassDecl = {
			typeId: 913,
			fullName: "pkg.SliceAndMinDemo",
			pack: ["pkg"],
			name: "SliceAndMinDemo",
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
					name: "sliceNullable",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "values", ty: nullArrTy, isOptional: false}, {name: "from", ty: i32Ty, isOptional: false}, {name: "to", ty: i32Ty, isOptional: false}], arrTy),
					kind: IFKMethod({args: [vArr, vFrom, vTo], retTy: arrTy, body: mkExpr(EReturn(sliceCall), voidTy), span: s}),
					init: null,
					declOrder: 0,
					span: s
				},
				{
					name: "topBit",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], i32Ty),
					kind: IFKMethod({args: [], retTy: i32Ty, body: mkExpr(EReturn(negMinExpr), voidTy), span: s}),
					init: null,
					declOrder: 1,
					span: s
				}
			],
			declOrder: 0,
			span: s
		};
		var mod:IrModule = {
			name: "pkg.SliceAndMinDemo",
			filePath: "src/pkg/SliceAndMinDemo.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: s
		};
		var emitted = emitToSink([mod], []);
		var kt = emitted.sink.get("pkg/SliceAndMinDemo.kt");
		assert(kt != null, "emits pkg/SliceAndMinDemo.kt");
		if (kt != null) {
			assert(!contains(kt, "slice!!.invoke"), "nullable array slice does not emit slice!!.invoke: " + kt);
			assert(contains(kt, ".subList("), "nullable array slice lowers to subList: " + kt);
			assert(!contains(kt, "-(-2147483648)"), "negated Int min literal does not emit -(-2147483648): " + kt);
			assert(contains(kt, "Int.MIN_VALUE"), "negated Int min literal lowers to Int.MIN_VALUE: " + kt);
		}
		var dwWriter = new brbr.printer.SourceWriter();
		var dwCond = CoreAst.mkExpr(EIdent("flag"), CoreAst.nullableType(CoreAst.boolType()), s);
		brbr.targets.kotlin.ast.KotlinPrinterStmt.printStmts(dwWriter, [
			SDoWhile([SBreak(s)], dwCond, s)
		]);
		assert(contains(dwWriter.finish(), "} while ((flag) == true)"), "SDoWhile coerces Boolean? condition with == true");
		var shWriter = new brbr.printer.SourceWriter();
		brbr.targets.kotlin.ast.KotlinPrinterStmt.printStmts(shWriter, [
			SLocal("v", CoreAst.int32Type(), TMFinal, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), s), s),
			SLocal("v", CoreAst.int32Type(), TMFinal, CoreAst.mkExpr(ELit(TLInt("2", 32, true)), CoreAst.int32Type(), s), s),
			SWhile(
				CoreAst.mkExpr(EBinary(TBLt, CoreAst.mkExpr(EIdent("v"), CoreAst.int32Type(), s), CoreAst.mkExpr(ELit(TLInt("5", 32, true)), CoreAst.int32Type(), s)), CoreAst.boolType(), s),
				[SReturn(CoreAst.mkExpr(EIdent("v"), CoreAst.int32Type(), s), s)],
				s
			)
		]);
		var shOut = shWriter.finish();
		assert(contains(shOut, "while (v_1 < 5)"), "shadow rename propagates into SWhile condition: " + shOut);
		assert(contains(shOut, "return v_1"), "shadow rename propagates into SWhile body: " + shOut);
	}

	static function testKotlinEnumParamAuditFixes():Void {
		var s = span(0, 1);
		var intTy = IrType.TInt(32);
		var enumTy = IrType.TEnum("pkg.E", []);
		var subj = mkExpr(ELocal(mkVar(1, "e", enumTy)), enumTy, 1);
		var ep = mkExpr(EEnumParameter(subj, "pkg.E", "A", 0), intTy, 1);
		var zero = mkExpr(EConst(ICInt(0)), intTy, 1);
		var arr = mkExpr(EArrayDecl([zero]), IrType.TClass("Array", [intTy]), 1);

		var samples:Array<{label:String, expr:IrExpr}> = [
			{label: "EArray", expr: mkExpr(EArray(arr, ep), intTy, 1)},
			{label: "ENew", expr: mkExpr(ENew("pkg.Box", [], [ep]), IrType.TClass("pkg.Box", []), 1)},
			{label: "ESwitch", expr: mkExpr(ESwitch(ep, [], zero, true), intTy, 1)},
			{label: "EWhile", expr: mkExpr(EWhile(mkExpr(EConst(ICBool(false)), IrType.TBool, 1), ep, true), IrType.TVoid, 1)},
			{label: "ERangeFor", expr: mkExpr(ERangeFor(mkVar(2, "i", intTy), ep, zero, zero), IrType.TVoid, 1)},
			{label: "ETry", expr: mkExpr(ETry(ep, []), intTy, 1)},
			{label: "EThrow", expr: mkExpr(EThrow(ep), IrType.TVoid, 1)},
			{label: "EObjectDecl", expr: mkExpr(EObjectDecl(0, [{name: "v", expr: ep, span: s}]), IrType.TAnon(0, [{name: "v", ty: intTy, isOptional: false, isFinal: false}]), 1)},
			{label: "EFunction", expr: mkExpr(EFunction({args: [], retTy: intTy, body: ep, span: s}), IrType.TFn([], intTy), 1)}
		];
		for (sample in samples) {
			assert(
				brbr.targets.kotlin.lower.KotlinLowerExpr.exprUsesEnumParamCtors(sample.expr, "pkg.E", ["A"]),
				"exprUsesEnumParamCtors finds EEnumParameter inside " + sample.label
			);
			var rewritten = brbr.targets.kotlin.lower.KotlinLowerExpr.rewriteEnumParamCtorInExpr(
				sample.expr, "pkg.E", ["A"], "B", null
			);
			assert(
				brbr.targets.kotlin.lower.KotlinLowerExpr.exprUsesEnumParamCtors(rewritten, "pkg.E", ["B"]),
				"rewriteEnumParamCtorInExpr rewrites EEnumParameter inside " + sample.label
			);
		}
	}

	static function testKotlinMutableLocalNamesRestored():Void {
		var saved = brbr.targets.kotlin.ast.KotlinPrinterStmt.mutableLocalNames.exists("tmpM") ? brbr.targets.kotlin.ast.KotlinPrinterStmt.mutableLocalNames.get("tmpM") : false;
		brbr.targets.kotlin.ast.KotlinPrinterStmt.mutableLocalNames.remove("tmpM");
		var intTy = CoreAst.int32Type();
		var w = new brbr.printer.SourceWriter();
		brbr.targets.kotlin.ast.KotlinPrinterStmt.printStmts(w, [
			SLocal("tmpM", intTy, TMVar, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), intTy, null), null)
		]);
		assert(!brbr.targets.kotlin.ast.KotlinPrinterStmt.mutableLocalNames.exists("tmpM"), "printStmts restores mutableLocalNames after block exits");
		if (saved) brbr.targets.kotlin.ast.KotlinPrinterStmt.mutableLocalNames.set("tmpM", true);
	}

	static function testKotlinSameBlockShadowing():Void {
		var intTy = CoreAst.int32Type();
		var w = new brbr.printer.SourceWriter();
		brbr.targets.kotlin.ast.KotlinPrinterStmt.printStmts(w, [
			SLocal("sx", intTy, TMVar, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), intTy, null), null),
			SLocal("sx", intTy, TMFinal, CoreAst.mkExpr(ELit(TLInt("2", 32, true)), intTy, null), null),
			SLocal("sx", intTy, TMVar, null, null),
			SLocal("sv", intTy, TMFinal, CoreAst.mkExpr(ELit(TLInt("3", 32, true)), intTy, null), null),
			SLocal("sv", intTy, TMVar, CoreAst.mkExpr(ELit(TLInt("4", 32, true)), intTy, null), null)
		]);
		var out = w.finish();
		assert(contains(out, "var sx: Int = 1"), "outer var sx emitted");
		assert(contains(out, "val sx_1: Int = 2"), "val shadowing var renames to sx_1 instead of mutating outer var: " + out);
		assert(contains(out, "var sx_2: Int"), "uninitialized var shadowing keeps declaration: " + out);
		assert(contains(out, "val sv: Int = 3"), "outer val sv emitted");
		assert(contains(out, "var sv_1: Int = 4"), "var shadowing val renames to sv_1 instead of conflicting: " + out);
	}
}

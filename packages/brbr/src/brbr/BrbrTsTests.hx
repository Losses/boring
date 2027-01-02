package brbr;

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
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataKind;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CapFlags;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.passes.CommonPasses;
import brbr.passes.DefaultArgPass;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.EmitSink;
import brbr.pipeline.Pipeline;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst.TTarget;
import brbr.targets.ts.PackageDependencies;
import brbr.targets.ts.TsCompiler;
import brbr.targets.ts.TsRuntime;
import brbr.targets.ts.TsTestBinding;

/**
 * End-to-end emission tests for `brbr.targets.ts.TsCompiler` covering:
 * - ordinary classes, constructors, instance & static methods
 * - @:dataClass with compare<Name> comparator
 * - parameterless and payload enums + exhaustive switch
 * - std.Result Ok/Err lowering via BoringResult / _BoringErr
 * - ERangeFor, while, and do-while loops
 * - nominal typedefs (preserving distinct names for identical shapes)
 * - @:dataTable DATA tables
 * - float-precision=f32 rejection
 * - PackageDependencies and TsTestBinding
 */
class BrbrTsTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}


	public static function main():Void {
		testClassAndLoopsEmission();
		testDataClassComparatorEmission();
		testEnumAndExhaustiveSwitchEmission();
		testParameterlessEnumComparatorEmission();
		testTraceLoweringEmission();
		testStdResultEmission();
		testNominalTypedefsEmission();
		testDataTableEmission();
		testRejectsF32();
		testPackageDependencies();
		testTsTestBinding();
		testHoistedVarSwitchEarlyReturn();
		testThisLocalEscapingAndStaticReceiver();
		testNonStaticFlagResultAndStdCall();
		testSortedTablesAndResultTagAndUString();
		testTsLocalTypesGettersEnumsAndBoolCompare();
		testTsSuperHoistFieldInitFloatCompareAndNullUnwrap();
		testTsFieldsModuleHelperVisibility();
		testTsReadonlyArraysRangeComprehensionAndSortedMap();
		testTsUStringFaultGroupByMapGetEnumEqAndCreate();
		testTsTypedObjectArraysAndNonNullAssertions();
		testTsEnumDefaultArgsNullBranchReturnAndNullArg();
		testModuleScopedDataTableLookup();
		testNullableLocalNullInit();
		testSupplementaryCodePointEmission();
		testDataClassSortedMapComparator();
		testStdStringEnumLiteral();
		testTestExpectErrEqualsFloatAndNullEnumSwitch();
		testPackageShellAndArtifacts();
		testGenericRecordTypedefMutualRecursion();
		testEnumTypeParamShadowingCtorName();
		testUnboundTypeParamOmittedOnLocalVar();
		testGenericCallLocalRetainsExplicitTypeAnnotation();
		testEnumCtorParamNamedKindDoesNotCollideWithTag();
		testTsAstPipeline();
		testSelfHostStrictCodegenRegressions();
		testTsRuntimeImportsAndUniqueNanTemps();
		testWaveBTsFixes();
		testRewriteOrCaseBodyForTagRegressions();
		testBeepRuntimeHardening();
		testTypedefComparatorSafetyAndRecursion();
		testDottedNativeExternBinding();
		testTsBytesImpureOffsetSingleEval();

		HostIo.printLine("BrbrTsTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "BrbrTsTests failed: " + Std.string(failed);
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

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = true):IrVar {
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

	static function emitProgram(prog:IrProgram, ?defines:Array<brbr.pipeline.CompileContext.DefineEntry>):{res:PipelineResult, sink:EmitSink, ctx:CompileContext} {
		var ctx = new CompileContext(
			{
				targetName: "ts",
				outDir: "out/ts",
				sourceRoots: ["src"]
			},
			defines != null ? defines : [
				{key: "runtime-import", value: "./runtime"},
				{key: "runtime-emit", value: "."}
			]
		);
		var sink = new EmitSink();
		var res = Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), TsCompiler.backend(), sink);
		return {res: res, sink: sink, ctx: ctx};
	}

	static function mkBaseProgram(modName:String, decls:Array<bir.IrAst.IrTypeDecl>, ?tables:Array<IrDataTable>):IrProgram {
		var mod:IrModule = {
			name: modName,
			fileIdx: 0,
			filePath: "src/" + modName.split(".").join("/") + ".hx",
			imports: [],
			decls: decls,
			dataTables: tables != null ? tables : [],
			span: span(0, 1)
		};
		return {
			formatVersion: 1,
			modules: [mod],
			mainModule: modName,
			mainType: null
		};
	}

	static function testClassAndLoopsEmission():Void {
		var vN = mkVar(1, "n", TInt(32), false);
		var vSum = mkVar(2, "sum", TInt(32), true);
		var vI = mkVar(3, "i", TInt(32), true);

		// for (i in 0...n) sum += i;
		var rangeFor = mkExpr(
			ERangeFor(
				vI,
				mkExpr(EConst(ICInt(0)), TInt(32)),
				mkExpr(ELocal(vN), TInt(32)),
				mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(vSum), TInt(32)), mkExpr(ELocal(vI), TInt(32))), TInt(32))
			),
			TVoid
		);
		// while (sum < 10) sum = sum + 1;
		var whileLoop = mkExpr(
			EWhile(
				mkExpr(EBinOp(BOLt, mkExpr(ELocal(vSum), TInt(32)), mkExpr(EConst(ICInt(10)), TInt(32))), TBool),
				mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vSum), TInt(32)), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vSum), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))), TInt(32)),
				false
			),
			TVoid
		);
		// do { sum = sum + 1; } while (sum < 20);
		var doWhileLoop = mkExpr(
			EWhile(
				mkExpr(EBinOp(BOLt, mkExpr(ELocal(vSum), TInt(32)), mkExpr(EConst(ICInt(20)), TInt(32))), TBool),
				mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vSum), TInt(32)), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vSum), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))), TInt(32)),
				true
			),
			TVoid
		);

		var body = mkExpr(
			EBlock([
				mkExpr(EVar(vSum, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
				rangeFor,
				whileLoop,
				doWhileLoop,
				mkExpr(EReturn(mkExpr(ELocal(vSum), TInt(32))), TVoid)
			]),
			TVoid
		);

		var sumMethod:IrField = {
			name: "compute",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "n", ty: TInt(32), isOptional: false}], TInt(32)),
			kind: IFKMethod({args: [vN], retTy: TInt(32), body: body, span: span(0, 5)}),
			init: null,
			declOrder: 0,
			span: span(0, 5)
		};

		var cls:IrClassDecl = {
			typeId: 10,
			fullName: "sample.Loops",
			pack: ["sample"],
			name: "Loops",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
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

		var out = emitProgram(mkBaseProgram("sample.Loops", [IDClass(cls)]));
		assert(out.res.ok, "class+loops pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Loops.ts");
		assert(ts != null, "emits sample/Loops.ts");
		if (ts != null) {
			assert(contains(ts, "export class Loops"), "emits class Loops");
			assert(contains(ts, "public static compute(n: number): number"), "emits static compute method");
			assert(contains(ts, "for (let i = 0; i < n; i++)"), "emits ERangeFor loop");
			assert(contains(ts, "while (sum < 10)"), "emits while loop");
			assert(contains(ts, "do {"), "emits do-while loop");
			assert(contains(ts, "} while (sum < 20);"), "emits do-while condition");
		}
	}

	static function testDataClassComparatorEmission():Void {
		var xField:IrField = {
			name: "x",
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
			span: span(0, 2)
		};
		var labelField:IrField = {
			name: "label",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TString,
			kind: IFKVar(true, false),
			init: null,
			declOrder: 1,
			span: span(0, 3)
		};
		var pX = mkVar(10, "x", TInt(32), false);
		var pLabel = mkVar(11, "label", TString, false);
		var ctorField:IrField = {
			name: "new",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "x", ty: TInt(32), isOptional: false}, {name: "label", ty: TString, isOptional: false}], TVoid),
			kind: IFKMethod({
				args: [pX, pLabel],
				retTy: TVoid,
				body: mkExpr(EBlock([]), TVoid),
				span: span(0, 4)
			}),
			init: null,
			declOrder: 2,
			span: span(0, 4)
		};
		var cls:IrClassDecl = {
			typeId: 20,
			fullName: "sample.Key",
			pack: ["sample"],
			name: "Key",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRDataClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: ctorField,
			fields: [xField, labelField],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};
		var out = emitProgram(mkBaseProgram("sample.Key", [IDClass(cls)]));
		assert(out.res.ok, "dataClass pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Key.ts");
		assert(ts != null, "emits sample/Key.ts");
		if (ts != null) {
			assert(contains(ts, "export class Key"), "emits class Key");
			assert(contains(ts, "public readonly x: number;"), "emits readonly x field");
			assert(contains(ts, "public readonly label: string;"), "emits readonly label field");
			assert(contains(ts, "export function compareKey(a: Key, b: Key): number"), "emits compareKey comparator");
		}
	}

	static function testEnumAndExhaustiveSwitchEmission():Void {
		var rArg = mkVar(30, "r", TInt(32), false);
		var shapeEnum:IrEnumDecl = {
			typeId: 30,
			fullName: "sample.Shape",
			pack: ["sample"],
			name: "Shape",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Dot", index: 0, args: [], ty: TEnum("sample.Shape", []), declOrder: 0, span: span(0, 2)},
				{name: "Circle", index: 1, args: [rArg], ty: TEnum("sample.Shape", []), declOrder: 1, span: span(0, 3)}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var vS = mkVar(31, "s", TEnum("sample.Shape", []), false);
		var cases:Array<IrSwitchCase> = [
			{
				values: [mkExpr(EConst(ICInt(0)), TInt(32))],
				body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
				span: span(0, 7)
			},
			{
				values: [mkExpr(EConst(ICInt(1)), TInt(32))],
				body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
				span: span(0, 8)
			}
		];
		var fn:IrField = {
			name: "tag",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "s", ty: TEnum("sample.Shape", []), isOptional: false}], TInt(32)),
			kind: IFKMethod({
				args: [vS],
				retTy: TInt(32),
				body: mkExpr(ESwitch(mkExpr(EEnumIndex(mkExpr(ELocal(vS), TEnum("sample.Shape", []))), TInt(32)), cases, null, true), TVoid),
				span: span(0, 6)
			}),
			init: null,
			declOrder: 0,
			span: span(0, 6)
		};
		var helperCls:IrClassDecl = {
			typeId: 31,
			fullName: "sample.ShapeOps",
			pack: ["sample"],
			name: "ShapeOps",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 1,
			span: span(0, 5)
		};

		var out = emitProgram(mkBaseProgram("sample.Shape", [IDEnum(shapeEnum), IDClass(helperCls)]));
		assert(out.res.ok, "enum+switch pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Shape.ts");
		assert(ts != null, "emits sample/Shape.ts");
		if (ts != null) {
			assert(contains(ts, '{ tag: "Dot" }'), "emits Dot union variant");
			assert(contains(ts, '{ tag: "Circle";'), "emits Circle union variant");
			assert(contains(ts, 'tag: "Circle"'), "emits tag discriminator");
			assert(contains(ts, "export type Shape ="), "emits Shape union type");
			assert(contains(ts, "switch ("), "emits switch statement");
			assert(contains(ts, 'case "Dot":') && contains(ts, 'case "Circle":'), "emits switch cases");
		}
	}

	static function testParameterlessEnumComparatorEmission():Void {
		var colorEnum:IrEnumDecl = {
			typeId: 35,
			fullName: "sample.Color",
			pack: ["sample"],
			name: "Color",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: TEnum("sample.Color", []), declOrder: 0, span: span(0, 2)},
				{name: "Green", index: 1, args: [], ty: TEnum("sample.Color", []), declOrder: 1, span: span(0, 3)},
				{name: "Blue", index: 2, args: [], ty: TEnum("sample.Color", []), declOrder: 2, span: span(0, 4)}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var out = emitProgram(mkBaseProgram("sample.Color", [IDEnum(colorEnum)]));
		assert(out.res.ok, "parameterless enum pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Color.ts");
		assert(ts != null, "emits sample/Color.ts");
		if (ts != null) {
			assert(contains(ts, "export function compareColor(a: Color, b: Color): number"), "emits compareColor comparator");
			assert(contains(ts, "const tag = (v: Color): number => {"), "compareColor defines tag helper");
			assert(contains(ts, 'case "Red": return 0;'), "compareColor maps Red to 0");
			assert(contains(ts, 'case "Green": return 1;'), "compareColor maps Green to 1");
			assert(contains(ts, 'case "Blue": return 2;'), "compareColor maps Blue to 2");
			assert(contains(ts, "return tag(a) - tag(b);"), "compareColor subtracts tag(a) - tag(b)");
			assert(!contains(ts, 'b.kind === "Red" ? 0 : 0'), "compareColor does not emit buggy 0 - (b.kind === ... ? 0 : 0)");
		}
	}

	static function testTraceLoweringEmission():Void {
		var body = mkExpr(
			EBlock([
				mkExpr(ECall(mkExpr(ETypeExpr("trace"), TVoid), [mkExpr(EConst(ICString("hello")), TString)]), TVoid),
				mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("haxe.Log"), TVoid), "trace", true), TVoid), [mkExpr(EConst(ICString("world")), TString)]), TVoid)
			]),
			TVoid
		);
		var fn:IrField = {
			name: "logAll",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TVoid),
			kind: IFKMethod({args: [], retTy: TVoid, body: body, span: span(0, 2)}),
			init: null,
			declOrder: 0,
			span: span(0, 2)
		};
		var cls:IrClassDecl = {
			typeId: 36,
			fullName: "sample.TraceDemo",
			pack: ["sample"],
			name: "TraceDemo",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 0,
			span: span(0, 1)
		};
		var traceExtern:IrClassDecl = {
			typeId: 37,
			fullName: "trace",
			pack: [],
			name: "trace",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 1,
			span: span(0, 1)
		};
		var logExtern:IrClassDecl = {
			typeId: 38,
			fullName: "haxe.Log",
			pack: ["haxe"],
			name: "Log",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 2,
			span: span(0, 1)
		};
		var out = emitProgram(mkBaseProgram("sample.TraceDemo", [IDClass(cls), IDClass(traceExtern), IDClass(logExtern)]));
		assert(out.res.ok, "trace demo pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/TraceDemo.ts");
		assert(ts != null, "emits sample/TraceDemo.ts");
		if (ts != null) {
			assert(contains(ts, 'console.log("hello");'), "lowers trace(...) to console.log");
			assert(contains(ts, 'console.log("world");'), "lowers haxe.Log.trace(...) to console.log");
			assert(!contains(ts, "import { trace }"), "does not import trace as extern");
			assert(!contains(ts, "import { Log }"), "does not import haxe.Log as extern");
		}
	}

	static function testStdResultEmission():Void {
		var resultTy = TEnum("std.Result.Result", [TInt(32), TString]);
		var vOk = mkVar(40, "ok", TBool, false);
		var okCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Result.Result"), resultTy), "Ok", true), TFn([{name: "v", ty: TInt(32), isOptional: false}], resultTy)),
				[mkExpr(EConst(ICInt(42)), TInt(32))]
			),
			resultTy
		);
		var errCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Result.Result"), resultTy), "Err", true), TFn([{name: "e", ty: TString, isOptional: false}], resultTy)),
				[mkExpr(EConst(ICString("bad")), TString)]
			),
			resultTy
		);
		var body = mkExpr(
			EIf(
				mkExpr(ELocal(vOk), TBool),
				mkExpr(EReturn(okCall), TVoid),
				mkExpr(EReturn(errCall), TVoid)
			),
			TVoid
		);
		var fn:IrField = {
			name: "check",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "ok", ty: TBool, isOptional: false}], resultTy),
			kind: IFKMethod({args: [vOk], retTy: resultTy, body: body, span: span(0, 2)}),
			init: null,
			declOrder: 0,
			span: span(0, 2)
		};
		var cls:IrClassDecl = {
			typeId: 40,
			fullName: "sample.ResDemo",
			pack: ["sample"],
			name: "ResDemo",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 0,
			span: span(0, 1)
		};
		var resEnum:IrEnumDecl = {
			typeId: 41,
			fullName: "std.Result.Result",
			pack: ["std", "Result"],
			name: "Result",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [
				{name: "T", ownerId: 41, constraints: []},
				{name: "E", ownerId: 41, constraints: []}
			],
			ctors: [
				{name: "Ok", index: 0, args: [mkVar(41, "value", TParam({name: "T", ownerId: 41, constraints: []}))], ty: resultTy, declOrder: 0, span: span(0, 1)},
				{name: "Err", index: 1, args: [mkVar(42, "err", TParam({name: "E", ownerId: 41, constraints: []}))], ty: resultTy, declOrder: 1, span: span(0, 1)}
			],
			declOrder: 1,
			span: span(0, 1)
		};
		var out = emitProgram(mkBaseProgram("sample.ResDemo", [IDClass(cls), IDEnum(resEnum)]));
		assert(out.res.ok, "std.Result pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/ResDemo.ts");
		assert(ts != null, "emits sample/ResDemo.ts");
		if (ts != null) {
			assert(contains(ts, "return { ok: true, value: 42 };"), "lowers Ok(42) to BoringResult ok");
			assert(contains(ts, "return { ok: false, error:"), "lowers Err to BoringResult err");
			assert(out.sink.contains("runtime.ts"), "emits runtime.ts when _BoringErr is used");
		}
	}

	static function testNominalTypedefsEmission():Void {
		var fields:Array<IrAnonField> = [
			{name: "x", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "y", ty: TInt(32), isOptional: false, isFinal: false}
		];
		var tdPoint:IrTypedefDecl = {
			typeId: 50,
			fullName: "sample.Coords.Point",
			pack: ["sample"],
			name: "Point",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [],
			target: TAnon(50, fields),
			declOrder: 0,
			span: span(0, 1)
		};
		var tdSize:IrTypedefDecl = {
			typeId: 51,
			fullName: "sample.Coords.Size",
			pack: ["sample"],
			name: "Size",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [],
			target: TAnon(51, fields),
			declOrder: 1,
			span: span(0, 5)
		};
		var out = emitProgram(mkBaseProgram("sample.Coords", [IDTypedef(tdPoint), IDTypedef(tdSize)]));
		assert(out.res.ok, "nominal typedefs pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Coords.ts");
		assert(ts != null, "emits sample/Coords.ts");
		if (ts != null) {
			assert(contains(ts, "export interface Point"), "emits distinct interface Point");
			assert(contains(ts, "export interface Size"), "emits distinct interface Size");
			assert(contains(ts, "export function comparePoint"), "emits comparePoint");
			assert(contains(ts, "export function compareSize"), "emits compareSize");
		}
	}

	static function testDataTableEmission():Void {
		var tblField:IrField = {
			name: "LUT",
			meta: [{name: ":dataTable", params: []}],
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
			span: span(0, 2)
		};
		var getFn:IrField = {
			name: "size",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TInt(32)),
			kind: IFKMethod({
				args: [],
				retTy: TInt(32),
				body: mkExpr(EReturn(mkExpr(EConst(ICInt(4)), TInt(32))), TVoid),
				span: span(0, 3)
			}),
			init: null,
			declOrder: 1,
			span: span(0, 3)
		};
		var cls:IrClassDecl = {
			typeId: 60,
			fullName: "sample.Tables",
			pack: ["sample"],
			name: "Tables",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [tblField, getFn],
			declOrder: 0,
			span: span(0, 1)
		};
		var table:IrDataTable = {
			name: "LUT",
			kind: DKInts,
			intValues: [1, 2, 16, 255],
			stringValues: [],
			floatValues: [],
			byteValues: [],
			declOrder: 0
		};
		var arrayDecl:IrClassDecl = {
			typeId: 2,
			fullName: "Array",
			pack: [],
			name: "Array",
			meta: [{name: ":native", params: ["Array"]}],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [{name: "T", ownerId: 2, constraints: []}],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 1,
			span: span(0, 1)
		};
		var out = emitProgram(mkBaseProgram("sample.Tables", [IDClass(cls), IDClass(arrayDecl)], [table]));
		assert(out.res.ok, "DATA table pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Tables.ts");
		assert(ts != null, "emits sample/Tables.ts");
		if (ts != null) {
			assert(contains(ts, "const LUT = new Int32Array(["), "emits Int32Array DATA table");
			assert(contains(ts, "0x10") && contains(ts, "0xff"), "formats hex entries in DATA table");
		}
	}

	static function testRejectsF32():Void {
		var out = emitProgram(
			mkBaseProgram("sample.Empty", []),
			[{key: "float-precision", value: "f32"}]
		);
		assert(!out.res.ok, "TsCompiler rejects float-precision=f32");
		assert(out.ctx.hasErrors(), "TsCompiler records diagnostic error for f32");
	}

	static function testPackageDependencies():Void {
		var deps = new PackageDependencies();
		deps.loadFromText("core.Math\t@boring/core\n\n  #skip\nutil.Hash\t@boring/util\n");
		assert(deps.count() == 2, "PackageDependencies parses valid TSV entries");
		assert(deps.packageOf("core.Math") == "@boring/core", "PackageDependencies resolves package name");
		assert(deps.specifier("util.Hash") == "@boring/util/util/Hash", "PackageDependencies builds specifier");
		assert(deps.packageOf("missing.Mod") == null, "PackageDependencies returns null for local module");
	}

	static function testTsTestBinding():Void {
		assert(TsTestBinding.isTestPlatformExtern("std.Test"), "TsTestBinding recognizes std.Test");
		assert(!TsTestBinding.isTestPlatformExtern("sample.Foo"), "TsTestBinding rejects non-test module");
		assert(TsTestBinding.isTestExternModule("std.Assert", "equalsInt"), "TsTestBinding recognizes equals*");
		assert(!TsTestBinding.isTestExternModule("std.Assert", "custom"), "TsTestBinding rejects non-assert name");
	}

	static function testHoistedVarSwitchEarlyReturn():Void {
		var resEnum:IrEnumDecl = {
			typeId: 80,
			fullName: "sample.MyResult",
			pack: ["sample"],
			name: "MyResult",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{
					name: "Ok",
					index: 0,
					args: [mkVar(81, "v", TInt(32), false)],
					ty: TEnum("sample.MyResult", []),
					declOrder: 0,
					span: span(0, 2)
				},
				{
					name: "Err",
					index: 1,
					args: [mkVar(82, "m", TString, false)],
					ty: TEnum("sample.MyResult", []),
					declOrder: 1,
					span: span(0, 3)
				}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var resTy = TEnum("sample.MyResult", []);
		var vRes = mkVar(83, "res", resTy, false);
		var vX = mkVar(84, "x", TVoid, false);
		var vM = mkVar(85, "m", TString, false);
		var vV = mkVar(86, "v", TInt(32), false);
		var swExpr = mkExpr(
			ESwitch(
				mkExpr(ELocal(vRes), resTy),
				[
					{
						values: [mkExpr(EEnumIndex(mkExpr(EConst(ICInt(1)), TInt(32))), resTy)],
						body: mkExpr(
							EBlock([
								mkExpr(EVar(vM, mkExpr(EEnumParameter(mkExpr(ELocal(vRes), resTy), "sample.MyResult", "Err", 0), TString)), TVoid),
								mkExpr(EReturn(mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("sample.MyResult"), TTypeRef(resTy)), "Err", true), resTy), [mkExpr(ELocal(vM), TString)]), resTy)), TVoid)
							]),
							TVoid
						),
						span: span(0, 5)
					},
					{
						values: [mkExpr(EEnumIndex(mkExpr(EConst(ICInt(0)), TInt(32))), resTy)],
						body: mkExpr(
							EBlock([
								mkExpr(EVar(vV, mkExpr(EEnumParameter(mkExpr(ELocal(vRes), resTy), "sample.MyResult", "Ok", 0), TInt(32))), TVoid),
								mkExpr(ELocal(vV), TInt(32))
							]),
							TInt(32)
						),
						span: span(0, 6)
					}
				],
				null,
				true
			),
			TVoid
		);
		var fn:IrField = {
			name: "unwrapOrPropagate",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "res", ty: resTy, isOptional: false}], resTy),
			kind: IFKMethod({
				args: [vRes],
				retTy: resTy,
				body: mkExpr(
					EBlock([
						mkExpr(EVar(vX, swExpr), TVoid),
						mkExpr(EReturn(mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("sample.MyResult"), TTypeRef(resTy)), "Ok", true), resTy), [mkExpr(ELocal(vX), TInt(32))]), resTy)), TVoid)
					]),
					TVoid
				),
				span: span(0, 4)
			}),
			init: null,
			declOrder: 0,
			span: span(0, 4)
		};
		var cls:IrClassDecl = {
			typeId: 87,
			fullName: "sample.HoistTest",
			pack: ["sample"],
			name: "HoistTest",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 1,
			span: span(0, 4)
		};
		var out = emitProgram(mkBaseProgram("sample.HoistTest", [IDEnum(resEnum), IDClass(cls)]));
		assert(out.res.ok, "hoisted var switch pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/HoistTest.ts");
		assert(ts != null, "emits sample/HoistTest.ts");
		if (ts != null) {
			assert(contains(ts, "let x!: number;"), "hoists var x with inferred tail type number");
			assert(!contains(ts, "(() =>"), "does not wrap switch with early return in IIFE");
			assert(contains(ts, "case \"Err\":"), "maps EEnumIndex(1) case to Err");
			assert(contains(ts, "case \"Ok\":"), "maps EEnumIndex(0) case to Ok");
			assert(contains(ts, "x = res.v;") || contains(ts, "x = v;"), "assigns Ok arm tail value to hoisted x");
		}
	}

	static function testThisLocalEscapingAndStaticReceiver():Void {
		var vThisLocal = mkVar(1, "this", TFloat(FRNone), true);
		var mkFn:IrField = {
			name: "make",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TFloat(FRNone)),
			kind: IFKMethod({
				args: [],
				retTy: TFloat(FRNone),
				body: mkExpr(
					EBlock([
						mkExpr(EVar(vThisLocal, mkExpr(EConst(ICFloat("2.5")), TFloat(FRNone))), TVoid),
						mkExpr(EReturn(mkExpr(ELocal(vThisLocal), TFloat(FRNone))), TVoid)
					]),
					TVoid
				),
				span: span(0, 1)
			}),
			init: null,
			declOrder: 0,
			span: span(0, 1)
		};
		var vRecv = mkVar(2, "this", TFloat(FRNone), false);
		var scaleArg = mkVar(3, "factor", TFloat(FRNone), false);
		var scaleFn:IrField = {
			name: "scale",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "this", ty: TFloat(FRNone), isOptional: false}, {name: "factor", ty: TFloat(FRNone), isOptional: false}], TFloat(FRNone)),
			kind: IFKMethod({
				args: [vRecv, scaleArg],
				retTy: TFloat(FRNone),
				body: mkExpr(
					EBlock([
						mkExpr(
							EReturn(
								mkExpr(
									EBinOp(
										BOMul,
										mkExpr(EConst(ICThis), TFloat(FRNone)),
										mkExpr(ELocal(scaleArg), TFloat(FRNone))
									),
									TFloat(FRNone)
								)
							),
							TVoid
						)
					]),
					TVoid
				),
				span: span(0, 2)
			}),
			init: null,
			declOrder: 1,
			span: span(0, 2)
		};
		var cls:IrClassDecl = {
			typeId: 88,
			fullName: "sample.ThisEscapeTest",
			pack: ["sample"],
			name: "ThisEscapeTest",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [mkFn, scaleFn],
			declOrder: 0,
			span: span(0, 1)
		};
		var out = emitProgram(mkBaseProgram("sample.ThisEscapeTest", [IDClass(cls)]));
		assert(out.res.ok, "this escape pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/ThisEscapeTest.ts");
		assert(ts != null, "emits sample/ThisEscapeTest.ts");
		if (ts != null) {
			assert(!contains(ts, "let this"), "never emits illegal let this");
			assert(!contains(ts, "const this"), "never emits illegal const this");
			assert(contains(ts, "const _this: number = 2.5;") || contains(ts, "let _this: number = 2.5;"), "escapes local this to _this");
			assert(contains(ts, "return _this * factor;"), "binds static method ICThis to _this");
		}
	}

	static function testNonStaticFlagResultAndStdCall():Void {
		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var resEnum:IrEnumDecl = {
			typeId: 90,
			fullName: "std.Result",
			pack: ["std"],
			name: "Result",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [
				{name: "T", ownerId: 90, constraints: []},
				{name: "E", ownerId: 90, constraints: []}
			],
			ctors: [
				{name: "Ok", index: 0, args: [mkVar(91, "value", TParam({name: "T", ownerId: 90, constraints: []}))], ty: resTy, declOrder: 0, span: span(0, 1)},
				{name: "Err", index: 1, args: [mkVar(92, "err", TParam({name: "E", ownerId: 90, constraints: []}))], ty: resTy, declOrder: 1, span: span(0, 1)}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var errFn:IrField = {
			name: "fail",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], resTy),
			kind: IFKMethod({
				args: [],
				retTy: resTy,
				body: mkExpr(
					EBlock([
						mkExpr(
							EReturn(
								mkExpr(
									ECall(
										mkExpr(EField(mkExpr(ETypeExpr("std.Result"), TTypeRef(resTy)), "Err", false), resTy),
										[mkExpr(EConst(ICString("boom")), TString)]
									),
									resTy
								)
							),
							TVoid
						)
					]),
					TVoid
				),
				span: span(0, 1)
			}),
			init: null,
			declOrder: 0,
			span: span(0, 1)
		};
		var cls:IrClassDecl = {
			typeId: 89,
			fullName: "sample.NonStaticFlagTest",
			pack: ["sample"],
			name: "NonStaticFlagTest",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [errFn],
			declOrder: 1,
			span: span(0, 1)
		};
		var out = emitProgram(mkBaseProgram("sample.NonStaticFlagTest", [IDEnum(resEnum), IDClass(cls)]));
		assert(out.res.ok, "non-static flag pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/NonStaticFlagTest.ts");
		assert(ts != null, "emits sample/NonStaticFlagTest.ts");
		if (ts != null) {
			assert(!contains(ts, "Result.Err"), "lowers Result.Err even when isStatic=false");
			assert(contains(ts, "ok: false, error:"), "emits BoringResult err for returned Result.Err");
		}
	}

	static function testSortedTablesAndResultTagAndUString():Void {
		var mapBuilderTy = TClass("std.SortedMapBuilder", [TInt(32), TString]);
		var setBuilderTy = TClass("std.SortedSetBuilder", [TString]);
		var rtMapTy = TClass("runtime.SortedMapTable", [TInt(32), TString]);
		var resTy = TEnum("std.Result", [TInt(32), TString]);

		var resEnum:IrEnumDecl = {
			typeId: 95,
			fullName: "std.Result",
			pack: ["std"],
			name: "Result",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [
				{name: "T", ownerId: 95, constraints: []},
				{name: "E", ownerId: 95, constraints: []}
			],
			ctors: [
				{name: "Ok", index: 0, args: [mkVar(96, "value", TParam({name: "T", ownerId: 95, constraints: []}))], ty: resTy, declOrder: 0, span: span(0, 1)},
				{name: "Err", index: 1, args: [mkVar(97, "err", TParam({name: "E", ownerId: 95, constraints: []}))], ty: resTy, declOrder: 1, span: span(0, 1)}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var makeMapFn:IrField = {
			name: "makeMap",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], mapBuilderTy),
			kind: IFKMethod({
				args: [],
				retTy: mapBuilderTy,
				body: mkExpr(EBlock([
					mkExpr(EReturn(mkExpr(ECall(
						mkExpr(EField(mkExpr(ETypeExpr("std.SortedMap"), TTypeRef(TClass("std.SortedMap", []))), "builder", true), TFn([], mapBuilderTy)),
						[]
					), mapBuilderTy)), TVoid)
				]), TVoid),
				span: span(0, 1)
			}),
			init: null,
			declOrder: 0,
			span: span(0, 1)
		};

		var makeSetFn:IrField = {
			name: "makeSet",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], setBuilderTy),
			kind: IFKMethod({
				args: [],
				retTy: setBuilderTy,
				body: mkExpr(EBlock([
					mkExpr(EReturn(mkExpr(ECall(
						mkExpr(EField(mkExpr(ETypeExpr("std.SortedSet"), TTypeRef(TClass("std.SortedSet", []))), "builder", true), TFn([], setBuilderTy)),
						[]
					), setBuilderTy)), TVoid)
				]), TVoid),
				span: span(0, 1)
			}),
			init: null,
			declOrder: 1,
			span: span(0, 1)
		};

		var resultTagFn:IrField = {
			name: "resultTag",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "r", isOptional: false, ty: resTy}], TInt(32)),
			kind: IFKMethod({
				args: [mkVar(98, "r", resTy)],
				retTy: TInt(32),
				body: mkExpr(EBlock([
					mkExpr(EReturn(mkExpr(EEnumIndex(mkExpr(ELocal(mkVar(98, "r", resTy)), resTy)), TInt(32))), TVoid)
				]), TVoid),
				span: span(0, 1)
			}),
			init: null,
			declOrder: 2,
			span: span(0, 1)
		};

		var ustringLenFn:IrField = {
			name: "ustringLen",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "s", isOptional: false, ty: TString}], TInt(32)),
			kind: IFKMethod({
				args: [mkVar(99, "s", TString)],
				retTy: TInt(32),
				body: mkExpr(EBlock([
					mkExpr(EReturn(mkExpr(ECall(
						mkExpr(EField(mkExpr(ETypeExpr("std.UString"), TTypeRef(TClass("std.UString", []))), "count", true), TFn([{name: "s", isOptional: false, ty: TString}], TInt(32))),
						[mkExpr(ELocal(mkVar(99, "s", TString)), TString)]
					), TInt(32))), TVoid)
				]), TVoid),
				span: span(0, 1)
			}),
			init: null,
			declOrder: 3,
			span: span(0, 1)
		};

		var fieldTable:IrField = {
			name: "table",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: rtMapTy,
			kind: IFKVar(true, false),
			init: null,
			declOrder: 4,
			span: span(0, 1)
		};

		var cls:IrClassDecl = {
			typeId: 94,
			fullName: "sample.SortedTableTest",
			pack: ["sample"],
			name: "SortedTableTest",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [fieldTable],
			statics: [makeMapFn, makeSetFn, resultTagFn, ustringLenFn],
			declOrder: 1,
			span: span(0, 1)
		};
		var mkExternCls = function(id:Int, fullName:String, pack:Array<String>, name:String, tparams:Array<String>):IrClassDecl {
			var tp = [];
			var ti = 0;
			while (ti < tparams.length) {
				tp.push({name: tparams[ti], ownerId: id, constraints: []});
				ti = ti + 1;
			}
			return {
				typeId: id,
				fullName: fullName,
				pack: pack,
				name: name,
				meta: [],
				metaFlags: DeclMetaFlags.EXTERN,
				reprRole: RRPlainClass,
				capFlags: CapFlags.NONE,
				classKind: CKNormal,
				typeParams: tp,
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: [],
				declOrder: id,
				span: span(0, 1)
			};
		};
		var out = emitProgram(mkBaseProgram("sample.SortedTableTest", [
			IDEnum(resEnum),
			IDClass(mkExternCls(90, "std.SortedMap", ["std"], "SortedMap", ["K", "V"])),
			IDClass(mkExternCls(91, "std.SortedMapBuilder", ["std"], "SortedMapBuilder", ["K", "V"])),
			IDClass(mkExternCls(92, "std.SortedSet", ["std"], "SortedSet", ["K"])),
			IDClass(mkExternCls(93, "std.SortedSetBuilder", ["std"], "SortedSetBuilder", ["K"])),
			IDClass(mkExternCls(89, "runtime.SortedMapTable", ["runtime"], "SortedMapTable", ["K", "V"])),
			IDClass(mkExternCls(88, "std.UString", ["std"], "UString", [])),
			IDClass(cls)
		]));
		assert(out.res.ok, "sorted table pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/SortedTableTest.ts");
		var rt = out.sink.get("runtime.ts");
		assert(ts != null, "emits sample/SortedTableTest.ts");
		assert(rt != null, "emits runtime.ts");
		if (ts != null) {
			assert(contains(ts, "SortedMapTableBuilder<number, string>([], [], compareSortedInts)"), "lowers SortedMap.builder() with int comparator");
			assert(contains(ts, "SortedSetTableBuilder<string>([], compareSortedStrings)"), "lowers SortedSet.builder() with string comparator");
			assert(contains(ts, "SortedMapTable"), "imports SortedMapTable for runtime.SortedMapTable field");
			assert(contains(ts, "r.ok ? 0 : 1"), "emits ok-check for std.Result EEnumIndex");
			assert(contains(ts, "Array.from(s).length"), "lowers UString.count");
		}
		if (rt != null) {
			assert(contains(rt, "export class SortedMapTable<K, V>"), "exports SortedMapTable in runtime.ts");
			assert(contains(rt, "export class SortedMapTableBuilder<K, V>"), "exports SortedMapTableBuilder in runtime.ts");
			assert(contains(rt, "export class SortedSetTable<K>"), "exports SortedSetTable in runtime.ts");
			assert(contains(rt, "export class SortedSetTableBuilder<K>"), "exports SortedSetTableBuilder in runtime.ts");
			assert(!contains(rt, "declare const SortedMapTable"), "no ambient declare const SortedMapTable");
		}
	}

	static function testTsLocalTypesGettersEnumsAndBoolCompare():Void {
		// 1. Parameterless enum for Type.enumConstructor / Type.allEnums
		var kindEnum:IrEnumDecl = {
			typeId: 100,
			fullName: "sample.Kind",
			pack: ["sample"],
			name: "Kind",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Alpha", index: 0, args: [], ty: TEnum("sample.Kind", []), declOrder: 0, span: span(0, 1)},
				{name: "Beta", index: 1, args: [], ty: TEnum("sample.Kind", []), declOrder: 1, span: span(0, 2)}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		// 2. Interface with optional parameter method type alias
		var pName = mkVar(101, "name", TString, false);
		var pLimit = mkVar(102, "limit", TInt(32), false);
		var ifaceMethod:IrField = {
			name: "find",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([
				{name: "name", ty: TString, isOptional: false},
				{name: "limit", ty: TInt(32), isOptional: true}
			], TInt(32)),
			kind: IFKMethod({
				args: [pName, pLimit],
				retTy: TInt(32),
				body: null,
				span: span(0, 4)
			}),
			init: null,
			declOrder: 0,
			span: span(0, 4)
		};
		var ifaceDecl:IrClassDecl = {
			typeId: 101,
			fullName: "sample.Finder",
			pack: ["sample"],
			name: "Finder",
			meta: [],
			metaFlags: DeclMetaFlags.INTERFACE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [ifaceMethod],
			statics: [],
			declOrder: 1,
			span: span(0, 3)
		};

		// 3. Class with getter-only property (get_foo, no set_foo)
		var fooField:IrField = {
			name: "foo",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TInt(32),
			kind: IFKVar(true, false),
			init: null,
			declOrder: 0,
			span: span(0, 6)
		};
		var getFooMethod:IrField = {
			name: "get_foo",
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
				body: mkExpr(EReturn(mkExpr(EConst(ICInt(7)), TInt(32))), TVoid),
				span: span(0, 7)
			}),
			init: null,
			declOrder: 1,
			span: span(0, 7)
		};
		var getterCls:IrClassDecl = {
			typeId: 102,
			fullName: "sample.Box",
			pack: ["sample"],
			name: "Box",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [fooField, getFooMethod],
			statics: [],
			declOrder: 2,
			span: span(0, 5)
		};

		// 4. @:dataClass with TBool field
		var flagField:IrField = {
			name: "active",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TBool,
			kind: IFKVar(true, false),
			init: null,
			declOrder: 0,
			span: span(0, 9)
		};
		var flagArg = mkVar(103, "active", TBool, false);
		var flagCtor:IrField = {
			name: "new",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "active", ty: TBool, isOptional: false}], TVoid),
			kind: IFKMethod({
				args: [flagArg],
				retTy: TVoid,
				body: mkExpr(EBlock([]), TVoid),
				span: span(0, 10)
			}),
			init: null,
			declOrder: 1,
			span: span(0, 10)
		};
		var boolDataCls:IrClassDecl = {
			typeId: 103,
			fullName: "sample.Flag",
			pack: ["sample"],
			name: "Flag",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRDataClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: flagCtor,
			fields: [flagField],
			statics: [],
			declOrder: 3,
			span: span(0, 8)
		};

		// 5. Runner exercising new Array<T>(), let x = null, x.get_foo(), Type.enumConstructor, Type.allEnums
		var vArr = mkVar(104, "items", TClass("Array", [TString]), false);
		var vLater = mkVar(105, "chosen", TString, true);
		var vBox = mkVar(106, "b", TClass("sample.Box", []), false);
		var vKind = mkVar(107, "k", TEnum("sample.Kind", []), false);
		var vCtorName = mkVar(108, "ctorName", TString, false);
		var vAll = mkVar(109, "allKinds", TClass("Array", [TEnum("sample.Kind", [])]), false);
		var demoBody = mkExpr(EBlock([
			mkExpr(EVar(vArr, mkExpr(ENew("Array", [TString], []), TClass("Array", [TString]))), TVoid),
			mkExpr(EVar(vLater, mkExpr(EConst(ICNull), TString)), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vLater), TString), mkExpr(EConst(ICString("ok")), TString)), TString),
			mkExpr(EVar(vCtorName, mkExpr(ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TClass("Type", []))), "enumConstructor", true), TFn([{name: "e", ty: TEnum("sample.Kind", []), isOptional: false}], TString)),
				[mkExpr(ELocal(vKind), TEnum("sample.Kind", []))]
			), TString)), TVoid),
			mkExpr(EVar(vAll, mkExpr(ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TClass("Type", []))), "allEnums", true), TFn([{name: "e", ty: TTypeRef(TEnum("sample.Kind", [])), isOptional: false}], TClass("Array", [TEnum("sample.Kind", [])]))),
				[mkExpr(ETypeExpr("sample.Kind"), TTypeRef(TEnum("sample.Kind", [])))]
			), TClass("Array", [TEnum("sample.Kind", [])]))), TVoid),
			mkExpr(ECall(
				mkExpr(EField(mkExpr(ELocal(vArr), TClass("Array", [TString])), "push", false), TFn([{name: "x", ty: TString, isOptional: false}], TInt(32))),
				[mkExpr(ELocal(vLater), TString)]
			), TInt(32)),
			mkExpr(ECall(
				mkExpr(EField(mkExpr(ELocal(vArr), TClass("Array", [TString])), "push", false), TFn([{name: "x", ty: TString, isOptional: false}], TInt(32))),
				[mkExpr(ELocal(vCtorName), TString)]
			), TInt(32)),
			mkExpr(EIf(
				mkExpr(EBinOp(BOGt, mkExpr(EField(mkExpr(ELocal(vAll), TClass("Array", [TEnum("sample.Kind", [])])), "length", false), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TBool),
				mkExpr(EReturn(mkExpr(ECall(
					mkExpr(EField(mkExpr(ELocal(vBox), TClass("sample.Box", [])), "get_foo", false), TFn([], TInt(32))),
					[]
				), TInt(32))), TVoid),
				null
			), TVoid),
			mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid)
		]), TVoid);
		var demoFn:IrField = {
			name: "run",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([
				{name: "b", ty: TClass("sample.Box", []), isOptional: false},
				{name: "k", ty: TEnum("sample.Kind", []), isOptional: false}
			], TInt(32)),
			kind: IFKMethod({
				args: [vBox, vKind],
				retTy: TInt(32),
				body: demoBody,
				span: span(0, 12)
			}),
			init: null,
			declOrder: 0,
			span: span(0, 12)
		};
		var runnerCls:IrClassDecl = {
			typeId: 104,
			fullName: "sample.Wave4uc5gDemo",
			pack: ["sample"],
			name: "Wave4uc5gDemo",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [demoFn],
			declOrder: 4,
			span: span(0, 11)
		};

		var typeExtern:IrClassDecl = {
			typeId: 105,
			fullName: "Type",
			pack: [],
			name: "Type",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 5,
			span: span(0, 1)
		};
		var arrayExtern:IrClassDecl = {
			typeId: 2,
			fullName: "Array",
			pack: [],
			name: "Array",
			meta: [{name: ":native", params: ["Array"]}],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [{name: "T", ownerId: 2, constraints: []}],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 6,
			span: span(0, 1)
		};

		var out = emitProgram(mkBaseProgram("sample.Wave4uc5g", [
			IDEnum(kindEnum),
			IDClass(ifaceDecl),
			IDClass(getterCls),
			IDClass(boolDataCls),
			IDClass(runnerCls),
			IDClass(typeExtern),
			IDClass(arrayExtern)
		]));
		assert(out.res.ok, "Wave4uc5g pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Wave4uc5g.ts");
		assert(ts != null, "emits sample/Wave4uc5g.ts");
		if (ts != null) {
			assert(contains(ts, "const items: string[] = [];") || contains(ts, "let items: string[] = [];"), "new Array<T>() local emits explicit type annotation");
			assert(contains(ts, "find(name: string, limit: number): number;"), "interface method emits typed signature");
			assert(!contains(ts, "limit?: number = "), "interface method type alias omits = default");
			assert(contains(ts, "return b.foo;"), "getter-only property rewrites b.get_foo() to b.foo");
			assert(!contains(ts, "b.get_foo()"), "does not emit b.get_foo() for getter-only property");
			assert(contains(ts, "k.tag"), "Type.enumConstructor(k) emits k.tag");
			assert(contains(ts, "[Kind.Alpha, Kind.Beta]"), "Type.allEnums(Kind) emits [Kind.Alpha, Kind.Beta]");
			assert(contains(ts, "let chosen: string | null = null;"), "non-nullable let x = null emits null-initialized union");
			assert(contains(ts, "export function compareFlag(a: Flag, b: Flag): number"), "emits compareFlag for @:dataClass with TBool");
			assert(contains(ts, "if (a.active !== b.active) return a.active ? 1 : -1;"), "TBool comparator emits !== ternary");
		}
	}

	static function testTsSuperHoistFieldInitFloatCompareAndNullUnwrap():Void {
		var sp = span(0, 1);
		var baseErrCls:IrClassDecl = {
			typeId: 201,
			fullName: "haxe.Exception",
			pack: ["haxe"],
			name: "Exception",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 0,
			span: sp
		};
		var argVar:IrVar = {
			id: 1,
			name: "msg",
			ty: TString,
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: sp
		};
		var thisEx:IrExpr = {
			kind: EConst(ICThis),
			ty: TClass("sample.MyErr", []),
			span: sp,
			floatRole: FRNone,
			useMode: UMRead
		};
		var exCtorBody:IrExpr = {
			kind: EBlock([
				{
					kind: EBinOp(BOAssign, {kind: EField(thisEx, "detail", false), ty: TString, span: sp, floatRole: FRNone, useMode: UMWrite}, {kind: ELocal(argVar), ty: TString, span: sp, floatRole: FRNone, useMode: UMRead}),
					ty: TString,
					span: sp,
					floatRole: FRNone,
					useMode: UMNone
				},
				{
					kind: ECall({kind: EConst(ICSuper), ty: TFn([], TVoid), span: sp, floatRole: FRNone, useMode: UMRead}, [{kind: ELocal(argVar), ty: TString, span: sp, floatRole: FRNone, useMode: UMRead}]),
					ty: TVoid,
					span: sp,
					floatRole: FRNone,
					useMode: UMNone
				}
			]),
			ty: TVoid,
			span: sp,
			floatRole: FRNone,
			useMode: UMNone
		};
		var exCls:IrClassDecl = {
			typeId: 202,
			fullName: "sample.MyErr",
			pack: ["sample"],
			name: "MyErr",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: TClass("haxe.Exception", []),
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
				ty: TFn([{name: "msg", ty: TString, isOptional: false}], TVoid),
				kind: IFKMethod({args: [argVar], retTy: TVoid, body: exCtorBody, span: sp}),
				init: null,
				declOrder: 1,
				span: sp
			},
			fields: [
				{
					name: "detail",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TString,
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "items",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TClass("Array", [TString]),
					kind: IFKVar(true, false),
					init: {kind: EArrayDecl([]), ty: TClass("Array", [TString]), span: sp, floatRole: FRNone, useMode: UMRead},
					declOrder: 2,
					span: sp
				}
			],
			statics: [],
			declOrder: 1,
			span: sp
		};

		var floatDataCls:IrClassDecl = {
			typeId: 203,
			fullName: "sample.Metric",
			pack: ["sample"],
			name: "Metric",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "score",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFloat(FRNone),
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: sp
				}
			],
			statics: [],
			declOrder: 2,
			span: sp
		};

		var nonKeyInner:IrClassDecl = {
			typeId: 204,
			fullName: "sample.Opaque",
			pack: ["sample"],
			name: "Opaque",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 3,
			span: sp
		};

		var badDataChild:IrClassDecl = {
			typeId: 205,
			fullName: "sample.BadChild",
			pack: ["sample"],
			name: "BadChild",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "inner",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TClass("sample.Opaque", []),
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: sp
				}
			],
			statics: [],
			declOrder: 4,
			span: sp
		};

		var badDataParent:IrClassDecl = {
			typeId: 206,
			fullName: "sample.BadParent",
			pack: ["sample"],
			name: "BadParent",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "child",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TClass("sample.BadChild", []),
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: sp
				}
			],
			statics: [],
			declOrder: 5,
			span: sp
		};

		var codeArg:IrVar = {
			id: 10,
			name: "code",
			ty: TNull(TInt(32)),
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: sp
		};
		var castArg:IrVar = {
			id: 11,
			name: "maybe",
			ty: TNull(TString),
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: sp
		};
		var helperCls:IrClassDecl = {
			typeId: 207,
			fullName: "sample.Helpers",
			pack: ["sample"],
			name: "Helpers",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [
				{
					name: "shift",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "code", ty: TNull(TInt(32)), isOptional: false}], TInt(32)),
					kind: IFKMethod({
						args: [codeArg],
						retTy: TInt(32),
						body: {
							kind: EReturn({
								kind: EBinOp(
									BOShr,
									{kind: ELocal(codeArg), ty: TNull(TInt(32)), span: sp, floatRole: FRNone, useMode: UMRead},
									{kind: EConst(ICInt(4)), ty: TInt(32), span: sp, floatRole: FRNone, useMode: UMRead}
								),
								ty: TInt(32),
								span: sp,
								floatRole: FRNone,
								useMode: UMRead
							}),
							ty: TInt(32),
							span: sp,
							floatRole: FRNone,
							useMode: UMNone
						},
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "unwrapStr",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "maybe", ty: TNull(TString), isOptional: false}], TString),
					kind: IFKMethod({
						args: [castArg],
						retTy: TString,
						body: {
							kind: EReturn({
								kind: ECast({kind: ELocal(castArg), ty: TNull(TString), span: sp, floatRole: FRNone, useMode: UMRead}, TString, CKDowncast),
								ty: TString,
								span: sp,
								floatRole: FRNone,
								useMode: UMRead
							}),
							ty: TString,
							span: sp,
							floatRole: FRNone,
							useMode: UMNone
						},
						span: sp
					}),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 6,
			span: sp
		};

		var arrayExtern:IrClassDecl = {
			typeId: 2,
			fullName: "Array",
			pack: [],
			name: "Array",
			meta: [{name: ":native", params: ["Array"]}],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [{name: "T", ownerId: 2, constraints: []}],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 7,
			span: sp
		};

		var out = emitProgram(mkBaseProgram("sample.Wave4uc5h", [
			IDClass(baseErrCls),
			IDClass(exCls),
			IDClass(floatDataCls),
			IDClass(nonKeyInner),
			IDClass(badDataChild),
			IDClass(badDataParent),
			IDClass(helperCls),
			IDClass(arrayExtern)
		]));
		assert(out.res.ok, "Wave4uc5h pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Wave4uc5h.ts");
		assert(ts != null, "emits sample/Wave4uc5h.ts");
		if (ts != null) {
			var superPos = ts.indexOf("super(msg);");
			var detailPos = ts.indexOf("this.detail = msg;");
			assert(superPos >= 0 && detailPos > superPos, "exception ctor hoists super(...) before this assignment");
			assert(contains(ts, "public readonly items: string[] = [];"), "instance field emits initializer when not assigned in ctor");
			assert(contains(ts, "export function compareMetric(a: Metric, b: Metric): number"), "emits compareMetric for @:dataClass with TFloat");
			assert(contains(ts, "Number.isNaN(a.score)"), "TFloat comparator handles NaN deterministically");
			assert(!contains(ts, "compareBadParent"), "does not emit compareBadParent when nested @:dataClass is non-comparable");
			assert(contains(ts, "code! >> 4"), "bitwise shift unwraps nullable operand");
			assert(contains(ts, "maybe!") && !contains(ts, "as string"), "CKDowncast from T | null to T emits non-null assertion");
		}
	}

	static function testTsFieldsModuleHelperVisibility():Void {
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
		var helperMethod:IrField = {
			name: "helperFn",
			meta: [],
			isPublic: false,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TInt(32)),
			kind: IFKMethod({
				args: [],
				retTy: TInt(32),
				body: mkExpr(EReturn(mkExpr(EConst(ICInt(42)), TInt(32))), TVoid),
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var fieldsCls:IrClassDecl = {
			typeId: 1,
			fullName: "sample.Demo_Fields_",
			pack: ["sample"],
			name: "Demo_Fields_",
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
			statics: [helperMethod],
			declOrder: 0,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.Demo", [IDClass(fieldsCls)]));
		assert(out.res.ok, "Wave4uc5i _Fields_ visibility pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/Demo.ts");
		assert(ts != null, "emits sample/Demo.ts");
		if (ts != null) {
			assert(contains(ts, "public static helperFn(): number"), "_Fields_ synthetic module helper emits public static");
		}
	}

	static function testTsReadonlyArraysRangeComprehensionAndSortedMap():Void {
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
		var roStrArrTy:IrType = TClass("std.ReadOnlyArray", [TString]);
		var arrOfRoTy:IrType = TClass("Array", [roStrArrTy]);
		var roListVar:IrVar = {
			id: 500,
			name: "lists",
			ty: arrOfRoTy,
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: sp
		};
		var compVar:IrVar = {
			id: 501,
			name: "i",
			ty: TInt(32),
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMWrite,
			span: sp
		};
		var compArrVar:IrVar = {
			id: 502,
			name: "levels",
			ty: TClass("Array", [TInt(32)]),
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: sp
		};
		var compExpr:IrExpr = mkExpr(
			EArrayDecl([
				mkExpr(
					ERangeFor(
						compVar,
						mkExpr(EConst(ICInt(0)), TInt(32)),
						mkExpr(EConst(ICInt(3)), TInt(32)),
						mkExpr(EConst(ICInt(0)), TInt(32))
					),
					TVoid
				)
			]),
			TClass("Array", [TInt(32)])
		);
		var failCall:IrExpr = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Test"), TTypeRef(TClass("Test", []))), "fail", true), TFn([{name: "msg", ty: TString, isOptional: false}], TVoid)),
				[mkExpr(EConst(ICString("boom")), TString)]
			),
			TVoid
		);
		var mapBuilderCall:IrExpr = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.SortedMap"), TTypeRef(TClass("std.SortedMap", []))), "builder", true), TFn([], TClass("std.SortedMapBuilder", [TString, TClass("Array", [TInt(32)])]))),
				[]
			),
			TClass("std.SortedMapBuilder", [TString, TClass("Array", [TInt(32)])])
		);
		var mbVar:IrVar = {
			id: 503,
			name: "mb",
			ty: TClass("std.SortedMapBuilder", [TString, TClass("Array", [TInt(32)])]),
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: sp
		};
		var demoMethod:IrField = {
			name: "run",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TVoid),
			kind: IFKMethod({
				args: [],
				retTy: TVoid,
				body: mkExpr(EBlock([
					mkExpr(EVar(roListVar, mkExpr(EArrayDecl([]), arrOfRoTy)), TVoid),
					mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(roListVar), arrOfRoTy), "push", false), TFn([{name: "x", ty: roStrArrTy, isOptional: false}], TInt(32))), [mkExpr(EArrayDecl([]), roStrArrTy)]), TInt(32)),
					mkExpr(EVar(compArrVar, compExpr), TVoid),
					mkExpr(EVar(mbVar, mapBuilderCall), TVoid),
					failCall
				]), TVoid),
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var demoCls:IrClassDecl = {
			typeId: 10,
			fullName: "sample.WaveJ",
			pack: ["sample"],
			name: "WaveJ",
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
			statics: [demoMethod],
			declOrder: 0,
			span: sp
		};
		var mkExt = function(id:Int, fullName:String, pack:Array<String>, name:String, tparams:Array<String>):IrClassDecl {
			var tp = [];
			var ti = 0;
			while (ti < tparams.length) {
				tp.push({name: tparams[ti], ownerId: id, constraints: []});
				ti = ti + 1;
			}
			return {
				typeId: id,
				fullName: fullName,
				pack: pack,
				name: name,
				meta: [],
				metaFlags: DeclMetaFlags.EXTERN,
				reprRole: RRPlainClass,
				capFlags: CapFlags.CAP_EXTERN,
				classKind: CKNormal,
				typeParams: tp,
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: [],
				declOrder: id,
				span: sp
			};
		};
		var testExt = mkExt(15, "Test", [], "Test", []);
		testExt.meta = [{name: ":native", params: ["Test"]}];
		var out = emitProgram(mkBaseProgram("sample.WaveJ", [
			IDClass(mkExt(11, "Array", [], "Array", ["T"])),
			IDClass(mkExt(12, "std.ReadOnlyArray", ["std"], "ReadOnlyArray", ["T"])),
			IDClass(mkExt(13, "std.SortedMapBuilder", ["std"], "SortedMapBuilder", ["K", "V"])),
			IDClass(mkExt(14, "std.SortedMap", ["std"], "SortedMap", ["K", "V"])),
			IDClass(testExt),
			IDClass(demoCls)
		]));
		assert(out.res.ok, "Wave4uc5j pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/WaveJ.ts");
		assert(ts != null, "emits sample/WaveJ.ts");
		if (ts != null) {
			assert(contains(ts, "const lists: (readonly string[])[] = [];"), "Array<ReadOnlyArray<String>> wraps inner readonly type in parens");
			assert(contains(ts, ".push(0);"), "range_for array comprehension emits push loop");
			assert(contains(ts, "new SortedMapTableBuilder<string, number[]>([], [], compareSortedStrings)"), "std.SortedMap.builder() lowers with comparator and type params");
			assert(contains(ts, "Test.fail(\"boom\")"), "Test.fail call emits cleanly");
		}
	}

	static function testTsUStringFaultGroupByMapGetEnumEqAndCreate():Void {
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
		var uFaultTy = TClass("std.UStringFault", []);
		var intTy = TInt(32);
		var fltTy = TFloat(FRNone);
		var strTy = TString;
		var colorTy = TEnum("sample.Color", []);
		var arrIntTy = TClass("Array", [intTy]);
		var mapStrIntTy = TClass("Map", [strTy, intTy]);
		var kvAnonTy = TAnon(99, [
			{name: "key", ty: strTy, isOptional: false, isFinal: false},
			{name: "value", ty: intTy, isOptional: false, isFinal: false}
		]);
		var boxTy = TClass("sample.Box", []);
		var resBoxTy = TEnum("std.Result", [boxTy, TEnum("sample.Err", [])]);

		var colorEnum:IrEnumDecl = {
			typeId: 21,
			fullName: "sample.Color",
			pack: ["sample"],
			name: "Color",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: colorTy, declOrder: 0, span: sp},
				{name: "Blue", index: 1, args: [], ty: colorTy, declOrder: 1, span: sp}
			],
			declOrder: 21,
			span: sp
		};
		var errEnum:IrEnumDecl = {
			typeId: 22,
			fullName: "sample.Err",
			pack: ["sample"],
			name: "Err",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [{name: "Bad", index: 0, args: [], ty: TEnum("sample.Err", []), declOrder: 0, span: sp}],
			declOrder: 22,
			span: sp
		};
		var resEnum:IrEnumDecl = {
			typeId: 23,
			fullName: "std.Result",
			pack: ["std"],
			name: "Result",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [
				{name: "T", ownerId: 23, constraints: []},
				{name: "E", ownerId: 23, constraints: []}
			],
			ctors: [
				{name: "Ok", index: 0, args: [mkVar(400, "value", TParam({name: "T", ownerId: 23, constraints: []}), false)], ty: resBoxTy, declOrder: 0, span: sp},
				{name: "Err", index: 1, args: [mkVar(401, "error", TParam({name: "E", ownerId: 23, constraints: []}), false)], ty: resBoxTy, declOrder: 1, span: sp}
			],
			declOrder: 23,
			span: sp
		};

		var boxXVar = mkVar(402, "x", fltTy);
		var boxYVar = mkVar(403, "y", fltTy);
		var boxZVar = mkVar(404, "z", intTy);
		var boxCtor:IrField = {
			name: "new",
			meta: [],
			isPublic: false,
			isStatic: false,
			isFinal: false,
			isOverride: false,
			isInline: false,
			isExtern: false,
			ty: TFn([
				{name: "x", ty: fltTy, isOptional: false},
				{name: "y", ty: fltTy, isOptional: false},
				{name: "z", ty: intTy, isOptional: false}
			], TVoid),
			kind: IFKMethod({
				args: [boxXVar, boxYVar, boxZVar],
				retTy: TVoid,
				body: mkExpr(EBlock([]), TVoid),
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var cXVar = mkVar(405, "x", fltTy);
		var cYVar = mkVar(406, "y", TNull(fltTy));
		var cZVar = mkVar(407, "z", TNull(intTy));
		var boxCreate:IrField = {
			name: "create",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isOverride: false,
			isInline: false,
			isExtern: false,
			ty: TFn([
				{name: "x", ty: fltTy, isOptional: false},
				{name: "y", ty: TNull(fltTy), isOptional: true},
				{name: "z", ty: TNull(intTy), isOptional: true}
			], resBoxTy),
			kind: IFKMethod({
				args: [cXVar, cYVar, cZVar],
				retTy: resBoxTy,
				body: mkExpr(EBlock([
					mkExpr(EReturn(mkExpr(ECall(
						mkExpr(EField(mkExpr(ETypeExpr("std.Result"), resBoxTy), "Ok", true), TFn([{name: "v", ty: boxTy, isOptional: false}], resBoxTy)),
						[mkExpr(ENew("sample.Box", [], [
							mkExpr(ELocal(cXVar), fltTy),
							mkExpr(EConst(ICFloat("1.0")), fltTy),
							mkExpr(EConst(ICInt(1)), intTy)
						]), boxTy)]
					), resBoxTy)), TVoid)
				]), TVoid),
				span: sp
			}),
			init: null,
			declOrder: 1,
			span: sp
		};
		var boxCls:IrClassDecl = {
			typeId: 24,
			fullName: "sample.Box",
			pack: ["sample"],
			name: "Box",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: boxCtor,
			fields: [],
			statics: [boxCreate],
			declOrder: 24,
			span: sp
		};

		var bdA = mkVar(410, "a", intTy);
		var bdB = mkVar(411, "b", intTy);
		var boxDefCls:IrClassDecl = {
			typeId: 25,
			fullName: "sample.BoxDefault",
			pack: ["sample"],
			name: "BoxDefault",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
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
				isOverride: false,
				isInline: false,
				isExtern: false,
				ty: TFn([
					{name: "a", ty: intTy, isOptional: false},
					{name: "b", ty: intTy, isOptional: false}
				], TVoid),
				kind: IFKMethod({
					args: [bdA, bdB],
					retTy: TVoid,
					body: mkExpr(EBlock([]), TVoid),
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			},
			fields: [],
			statics: [],
			declOrder: 25,
			span: sp
		};

		var flagVar = mkVar(420, "flag", TBool);
		var faultVar = mkVar(421, "fault", TNull(uFaultTy));
		var arrVar = mkVar(422, "arr", arrIntTy);
		var mapVar = mkVar(423, "m", mapStrIntTy);
		var gotVar = mkVar(424, "got", TNull(intTy));
		var itemVar = mkVar(425, "x", intTy);
		var colorVar = mkVar(426, "c", colorTy);
		var isRedVar = mkVar(427, "isRed", TBool);
		var bxVar = mkVar(428, "bx", boxTy);

		var groupLambda = mkExpr(EFunction({
			args: [itemVar],
			retTy: kvAnonTy,
			body: mkExpr(EBlock([
				mkExpr(EReturn(mkExpr(EObjectDecl(99, [
					{name: "key", expr: mkExpr(EConst(ICString("k")), strTy), span: sp},
					{name: "value", expr: mkExpr(ELocal(itemVar), intTy), span: sp}
				]), kvAnonTy)), TVoid)
			]), TVoid),
			span: sp
		}), TFn([{name: "x", ty: intTy, isOptional: false}], kvAnonTy));

		var demoMethod:IrField = {
			name: "run",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isOverride: false,
			isInline: false,
			isExtern: false,
			ty: TFn([
				{name: "flag", ty: TBool, isOptional: false},
				{name: "fault", ty: TNull(uFaultTy), isOptional: false},
				{name: "arr", ty: arrIntTy, isOptional: false},
				{name: "m", ty: mapStrIntTy, isOptional: false}
			], TBool),
			kind: IFKMethod({
				args: [flagVar, faultVar, arrVar, mapVar],
				retTy: TBool,
				body: mkExpr(EBlock([
					mkExpr(EVar(gotVar, mkExpr(ECall(
						mkExpr(EField(mkExpr(ELocal(mapVar), mapStrIntTy), "get", false), TFn([{name: "k", ty: strTy, isOptional: false}], TNull(intTy))),
						[mkExpr(EConst(ICString("a")), strTy)]
					), TNull(intTy))), TVoid),
					mkExpr(EVar(mkVar(429, "grouped", mapStrIntTy), mkExpr(ECall(
						mkExpr(EField(mkExpr(ELocal(arrVar), arrIntTy), "groupBy", false), TFn([{name: "f", ty: TFn([{name: "x", ty: intTy, isOptional: false}], kvAnonTy), isOptional: false}], mapStrIntTy)),
						[groupLambda]
					), mapStrIntTy)), TVoid),
					mkExpr(EVar(colorVar, mkExpr(EIf(
						mkExpr(ELocal(flagVar), TBool),
						mkExpr(EField(mkExpr(ETypeExpr("sample.Color"), colorTy), "Red", true), colorTy),
						mkExpr(EConst(ICNull), TNull(colorTy))
					), colorTy)), TVoid),
					mkExpr(EVar(isRedVar, mkExpr(EBinOp(
						BOEq,
						mkExpr(ELocal(colorVar), colorTy),
						mkExpr(EField(mkExpr(ETypeExpr("sample.Color"), colorTy), "Red", true), colorTy)
					), TBool)), TVoid),
					mkExpr(EVar(bxVar, mkExpr(ENew("sample.Box", [], [mkExpr(EConst(ICFloat("10.0")), fltTy)]), boxTy)), TVoid),
					mkExpr(EReturn(mkExpr(ELocal(isRedVar), TBool)), TVoid)
				]), TVoid),
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var demoCls:IrClassDecl = {
			typeId: 20,
			fullName: "sample.WaveK",
			pack: ["sample"],
			name: "WaveK",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [demoMethod],
			declOrder: 20,
			span: sp
		};
		var mkExt = function(id:Int, fullName:String, pack:Array<String>, name:String, tparams:Array<String>):IrClassDecl {
			var tp = [];
			var ti = 0;
			while (ti < tparams.length) {
				tp.push({name: tparams[ti], ownerId: id, constraints: []});
				ti = ti + 1;
			}
			return {
				typeId: id,
				fullName: fullName,
				pack: pack,
				name: name,
				meta: [],
				metaFlags: DeclMetaFlags.EXTERN,
				reprRole: RRPlainClass,
				capFlags: CapFlags.CAP_EXTERN,
				classKind: CKNormal,
				typeParams: tp,
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: [],
				declOrder: id,
				span: sp
			};
		};
		var mapExt = mkExt(12, "Map", [], "Map", ["K", "V"]);
		mapExt.meta = [{name: ":native", params: ["Map"]}];
		var progK = mkBaseProgram("sample.WaveK", [
			IDClass(mkExt(11, "Array", [], "Array", ["T"])),
			IDClass(mapExt),
			IDEnum(colorEnum),
			IDEnum(errEnum),
			IDEnum(resEnum),
			IDClass(boxCls),
			IDClass(demoCls)
		]);
		progK.modules.push({
			name: "std.UStringFault",
			fileIdx: 1,
			filePath: "src/std/UStringFault.hx",
			imports: [],
			decls: [IDClass(mkExt(13, "std.UStringFault", ["std"], "UStringFault", []))],
			dataTables: [],
			span: sp
		});
		var out = emitProgram(progK);

		assert(out.res.ok, "Wave4uc5k pipeline succeeds: " + out.res.failureReason);
		var faultTs = out.sink.get("std/UStringFault.ts");
		assert(faultTs != null, "emits std/UStringFault.ts when referenced");
		if (faultTs != null) {
			assert(contains(faultTs, "export type UStringFault ="), "UStringFault.ts exports union type");
		}
		var ts = out.sink.get("sample/WaveK.ts");
		assert(ts != null, "emits sample/WaveK.ts");
		if (ts != null) {
			assert(!contains(ts, ".groupBy("), "groupBy with EBlock/EReturn body is expanded");
			assert(contains(ts, "m.get(\"a\") ?? null"), "Map.get emits nullish coalescing");
			assert(contains(ts, "const c: Color | null = flag ? Color.Red : null;") && contains(ts, "c?.tag === \"Red\""), "nullable-widened enum equality compares widened nullable Color tag");
			assert(!contains(ts, "Box.create(10.0)") && contains(ts, "new Box(10.0)"), "short ENew does not redirect to Result-returning static create factory");
		}

		// Verify DefaultArgPass defaults also emit for constructors (no @:defaultArgs meta).
		var dap = new DefaultArgPass();
		dap.registerMethod("sample.BoxDefault", "new", [null, DAVInt(7)]);
		var prevDap = DefaultArgPass.lastPass;
		DefaultArgPass.lastPass = dap;
		var ctx2 = new CompileContext(
			{targetName: "ts", outDir: "out/ts", sourceRoots: ["src"]},
			[{key: "runtime-import", value: "./runtime"}, {key: "runtime-emit", value: "."}]
		);
		var sink2 = new EmitSink();
		var res2 = Pipeline.runToSink(mkBaseProgram("sample.BoxDefault", [IDClass(boxDefCls)]), ctx2, [], TsCompiler.backend(), sink2);
		DefaultArgPass.lastPass = prevDap;
		assert(res2.ok, "BoxDefault emission with DefaultArgPass succeeds");
		var boxDefTs = sink2.get("sample/BoxDefault.ts");
		assert(boxDefTs != null, "emits sample/BoxDefault.ts");
		if (boxDefTs != null) {
			assert(contains(boxDefTs, "b: number = 7"), "constructor emits DefaultArgPass default parameter");
		}
	}

	static function testTsTypedObjectArraysAndNonNullAssertions():Void {
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
		var strTy = TString;
		var intTy = TInt(32);
		var boolTy = TBool;
		var nullBoolTy = TNull(boolTy);
		var nullIntTy = TNull(intTy);
		var nullStrTy = TNull(strTy);
		var pairTy = TAnon(10, [{name: "k", ty: strTy, isOptional: false, isFinal: false}]);
		var pairArrTy = TClass("Array", [pairTy]);
		var strArrTy = TClass("Array", [strTy]);
		var mkFn = function(name:String, args:Array<IrVar>, retTy:IrType, body:IrExpr):IrField {
			var fArgs = [];
			var ai = 0;
			while (ai < args.length) {
				fArgs.push({name: args[ai].name, ty: args[ai].ty, isOptional: false});
				ai = ai + 1;
			}
			return {
				name: name,
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn(fArgs, retTy),
				kind: IFKMethod({
					args: args,
					retTy: retTy,
					body: body,
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			};
		};

		var pairCls:IrClassDecl = {
			typeId: 11,
			fullName: "sample.StrBox",
			pack: ["sample"],
			name: "StrBox",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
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
				ty: TFn([{name: "s", ty: strTy, isOptional: false}], TVoid),
				kind: IFKMethod({
					args: [mkVar(1, "s", strTy)],
					retTy: TVoid,
					body: mkExpr(EBlock([]), TVoid),
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			},
			fields: [],
			statics: [],
			declOrder: 0,
			span: sp
		};

		var mFields:Array<IrField> = [];
		// 1. Array literal with EObjectDecl keeps explicit type annotation.
		var vPairs = mkVar(10, "pairs", pairArrTy);
		mFields.push(mkFn("arrObj", [], pairArrTy, mkExpr(EBlock([
			mkExpr(EVar(vPairs, mkExpr(EArrayDecl([
				mkExpr(EObjectDecl(10, [{name: "k", expr: mkExpr(EConst(ICString("a")), strTy), span: sp}]), pairTy)
			]), pairArrTy)), TVoid),
			mkExpr(EReturn(mkExpr(ELocal(vPairs), pairArrTy)), TVoid)
		]), TVoid)));

		// 2. BOBoolAnd / BOBoolOr coalesce null to false on nullable Bool operand.
		var vFlag = mkVar(11, "flag", nullBoolTy);
		mFields.push(mkFn("boolAnd", [vFlag], boolTy, mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(EBinOp(BOBoolAnd, mkExpr(ELocal(vFlag), nullBoolTy), mkExpr(EConst(ICBool(true)), boolTy)), boolTy)), TVoid)
		]), TVoid)));

		// 3. ENew uses emitArgsForCallee and asserts non-null on nullable ctor arg.
		var vOptStr = mkVar(12, "s", nullStrTy);
		mFields.push(mkFn("newBox", [vOptStr], TClass("sample.StrBox", []), mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(ENew("sample.StrBox", [], [mkExpr(ELocal(vOptStr), nullStrTy)]), TClass("sample.StrBox", []))), TVoid)
		]), TVoid)));

		// 4. emitArgsForCallee asserts non-null on array literal elements passed to Array<String>.
		var vTake = mkVar(13, "take", TFn([{name: "xs", ty: strArrTy, isOptional: false}], intTy));
		var vNullElem = mkVar(14, "e", nullStrTy);
		mFields.push(mkFn("arrArg", [vTake, vNullElem], intTy, mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(ECall(mkExpr(ELocal(vTake), vTake.ty), [
				mkExpr(EArrayDecl([mkExpr(ELocal(vNullElem), nullStrTy)]), strArrTy)
			]), intTy)), TVoid)
		]), TVoid)));

		// 5. EIf return with nullable local branch asserts non-null.
		var vCond = mkVar(15, "cond", boolTy);
		var vNullInt = mkVar(16, "n", nullIntTy);
		mFields.push(mkFn("retIf", [vCond, vNullInt], intTy, mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(EIf(
				mkExpr(ELocal(vCond), boolTy),
				mkExpr(ELocal(vNullInt), nullIntTy),
				mkExpr(EConst(ICInt(1)), intTy)
			), intTy)), TVoid)
		]), TVoid)));

		var waveLCls:IrClassDecl = {
			typeId: 12,
			fullName: "sample.WaveL",
			pack: ["sample"],
			name: "WaveL",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: mFields,
			declOrder: 1,
			span: sp
		};
		var arrExt:IrClassDecl = {
			typeId: 13,
			fullName: "Array",
			pack: [],
			name: "Array",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [{name: "T", ownerId: 13, constraints: []}],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 13,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.WaveL", [IDClass(arrExt), IDClass(pairCls), IDClass(waveLCls)]));
		assert(out.res.ok, "Wave4uc5l pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/WaveL.ts");
		assert(ts != null, "emits sample/WaveL.ts");
		if (ts != null) {
			assert(contains(ts, "const pairs: { k: string }[] = ["), "array of object literals emits explicit type annotation");
			assert(contains(ts, "(flag ?? false) && true") || contains(ts, "flag ?? false && true"), "BOBoolAnd coalesces nullable Bool operand to false");
			assert(contains(ts, "new StrBox(s!)"), "emitNew asserts non-null on nullable ctor argument");
			assert(contains(ts, "take([e!])"), "emitArgsForCallee asserts non-null on nullable array literal element");
			assert(contains(ts, "return (cond ? n : 1)!;"), "emitReturnStmt asserts non-null on EIf with nullable branch");
		}
	}

	static function testTsEnumDefaultArgsNullBranchReturnAndNullArg():Void {
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
		var strTy = TString;
		var boolTy = TBool;
		var enumTy = TEnum("sample.MyKind", []);
		var mkFn = function(name:String, args:Array<IrVar>, retTy:IrType, body:IrExpr):IrField {
			var fArgs = [];
			var ai = 0;
			while (ai < args.length) {
				fArgs.push({name: args[ai].name, ty: args[ai].ty, isOptional: false});
				ai = ai + 1;
			}
			return {
				name: name,
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn(fArgs, retTy),
				kind: IFKMethod({
					args: args,
					retTy: retTy,
					body: body,
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			};
		};

		var kindEnum:IrEnumDecl = {
			typeId: 20,
			fullName: "sample.MyKind",
			pack: ["sample"],
			name: "MyKind",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Alpha", index: 0, args: [], ty: enumTy, declOrder: 0, span: sp},
				{name: "Beta", index: 1, args: [], ty: enumTy, declOrder: 1, span: sp}
			],
			declOrder: 0,
			span: sp
		};

		var waveMTy = TClass("sample.WaveM", []);
		var vCtorKind = mkVar(1, "kind", enumTy);
		var ctorField:IrField = {
			name: "new",
			meta: [{name: ":defaultArgs", params: ["0=enum:sample.MyKind.Alpha"]}],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "kind", ty: enumTy, isOptional: true}], TVoid),
			kind: IFKMethod({
				args: [vCtorKind],
				retTy: TVoid,
				body: mkExpr(EBlock([
					mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(EConst(ICThis), waveMTy), "kind", false), enumTy), mkExpr(ELocal(vCtorKind), enumTy)), enumTy)
				]), TVoid),
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};

		var kindField:IrField = {
			name: "kind",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: enumTy,
			kind: IFKVar(false, false),
			init: null,
			declOrder: 1,
			span: sp
		};

		var mFields:Array<IrField> = [];

		// 2. Method returning (cond ? s : null) with non-null String return type
		var vCond = mkVar(2, "cond", boolTy);
		var vS = mkVar(3, "s", strTy);
		mFields.push(mkFn("pickOrNull", [vCond, vS], strTy, mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(EIf(
				mkExpr(ELocal(vCond), boolTy),
				mkExpr(ELocal(vS), strTy),
				mkExpr(EConst(ICNull), IrType.TNull(strTy))
			), strTy)), TVoid)
		]), TVoid)));

		// 3. Static callee expecting non-null String called with null
		var vTakeX = mkVar(4, "x", strTy);
		mFields.push(mkFn("take", [vTakeX], TVoid, mkExpr(EBlock([]), TVoid)));
		mFields.push(mkFn("callWithNull", [], TVoid, mkExpr(EBlock([
			mkExpr(ECall(
				mkExpr(EField(mkExpr(ETypeExpr("sample.WaveM"), waveMTy), "take", true), TFn([{name: "x", ty: strTy, isOptional: false}], TVoid)),
				[mkExpr(EConst(ICNull), IrType.TNull(strTy))]
			), TVoid)
		]), TVoid)));

		var waveMCls:IrClassDecl = {
			typeId: 21,
			fullName: "sample.WaveM",
			pack: ["sample"],
			name: "WaveM",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: ctorField,
			fields: [kindField],
			statics: mFields,
			declOrder: 1,
			span: sp
		};

		var out = emitProgram(mkBaseProgram("sample.WaveM", [IDEnum(kindEnum), IDClass(waveMCls)]));
		assert(out.res.ok, "Wave4uc5m pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/WaveM.ts");
		assert(ts != null, "emits sample/WaveM.ts");
		if (ts != null) {
			assert(contains(ts, 'kind: MyKind = { tag: "Alpha" as const }'), "DAVEnum default arg emits discriminated union object literal");
			assert(contains(ts, "return (cond ? s : null)!;"), "emitReturnStmt asserts non-null on EIf with null branch");
			assert(contains(ts, "WaveM.take(null!)"), "emitArgsForCallee asserts non-null on literal null for non-null param");
		}
	}

	static function testModuleScopedDataTableLookup():Void {
		var sp = span(0, 1);
		var mkTblField = function():IrField {
			return {
				name: "LUT",
				meta: [{name: ":dataTable", params: []}],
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
				span: sp
			};
		};
		var mkReadFn = function(clsFull:String):IrField {
			return mkStaticMethod("size", [], TInt(32), mkExpr(EBlock([
				mkExpr(EReturn(mkExpr(EField(
					mkExpr(EField(mkExpr(ETypeExpr(clsFull), TTypeRef(TClass(clsFull, []))), "LUT", true), TClass("Array", [TInt(32)])),
					"length", false
				), TInt(32))), TVoid)
			]), TVoid));
		};
		var clsA:IrClassDecl = {
			typeId: 101,
			fullName: "sample.ModA",
			pack: ["sample"],
			name: "ModA",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [mkTblField(), mkReadFn("sample.ModA")],
			declOrder: 0,
			span: sp
		};
		var clsB:IrClassDecl = {
			typeId: 102,
			fullName: "sample.ModB",
			pack: ["sample"],
			name: "ModB",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [mkTblField(), mkReadFn("sample.ModB")],
			declOrder: 0,
			span: sp
		};
		var base = mkBaseProgram("sample.ModA", [mkExternClass(1, "Array", ["T"]), IDClass(clsA)], [
			{name: "LUT", kind: DKInts, intValues: [17, 34], stringValues: [], floatValues: [], byteValues: [], declOrder: 0}
		]);
		var modB:IrModule = {
			name: "sample.ModB",
			filePath: "sample/ModB.hx",
			fileIdx: 1,
			imports: [],
			decls: [IDClass(clsB)],
			dataTables: [{name: "LUT", kind: DKInts, intValues: [51, 68], stringValues: [], floatValues: [], byteValues: [], declOrder: 0}],
			span: sp
		};
		base.modules.push(modB);
		var out = emitProgram(base);
		assert(out.res.ok, "moduleScopedDataTableLookup pipeline succeeds: " + out.res.failureReason);
		var view = new brbr.ir.IrView(base);
		var tblA = view.getModuleDataTable("sample.ModA", "LUT");
		var tblB = view.getModuleDataTable("sample.ModB", "LUT");
		assert(tblA != null && tblA.intValues.length == 2 && tblA.intValues[0] == 17, "getModuleDataTable resolves ModA LUT");
		assert(tblB != null && tblB.intValues.length == 2 && tblB.intValues[0] == 51, "getModuleDataTable resolves ModB LUT");
		var tsA = out.sink.get("sample/ModA.ts");
		assert(tsA != null && contains(tsA, "0x11") && contains(tsA, "0x22") && !contains(tsA, "0x33"), "ModA emits its own LUT (0x11, 0x22)");
	}

	static function mkExternClass(typeId:Int, fullName:String, typeParams:Array<String>):bir.IrAst.IrTypeDecl {
		var parts = fullName.split(".");
		var shortName = parts.pop();
		var tps:Array<bir.IrTypes.IrTypeParamInfo> = [];
		var i = 0;
		while (i < typeParams.length) {
			tps.push({ownerId: typeId, name: typeParams[i], constraints: []});
			i = i + 1;
		}
		return IDClass({
			typeId: typeId,
			fullName: fullName,
			pack: parts,
			name: shortName != null ? shortName : fullName,
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: tps,
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 100 + typeId,
			span: span(0, 1)
		});
	}

	static function mkStaticMethod(name:String, args:Array<IrVar>, retTy:IrType, body:IrExpr):IrField {
		var fArgs = [];
		var ai = 0;
		while (ai < args.length) {
			fArgs.push({name: args[ai].name, ty: args[ai].ty, isOptional: false});
			ai = ai + 1;
		}
		return {
			name: name,
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn(fArgs, retTy),
			kind: IFKMethod({
				args: args,
				retTy: retTy,
				body: body,
				span: span(0, 1)
			}),
			init: null,
			declOrder: 0,
			span: span(0, 1)
		};
	}

	static function testNullableLocalNullInit():Void {
		var sp = span(0, 1);
		var strTy = TString;
		var vChosen = mkVar(10, "chosen", strTy);
		var vCond = mkVar(11, "cond", TBool);
		var fn = mkStaticMethod("pick", [vCond], strTy, mkExpr(EBlock([
			mkExpr(EVar(vChosen, mkExpr(EConst(ICNull), IrType.TNull(strTy))), TVoid),
			mkExpr(EIf(
				mkExpr(ELocal(vCond), TBool),
				mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vChosen), strTy), mkExpr(EConst(ICString("ok")), strTy)), strTy),
				null
			), TVoid),
			mkExpr(EReturn(mkExpr(ELocal(vChosen), strTy)), TVoid)
		]), TVoid));
		var cls:IrClassDecl = {
			typeId: 103,
			fullName: "sample.NullInit",
			pack: ["sample"],
			name: "NullInit",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 0,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.NullInit", [IDClass(cls)]));
		assert(out.res.ok, "nullableLocalNullInit pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/NullInit.ts");
		assert(ts != null, "emits sample/NullInit.ts");
		if (ts != null) {
			assert(contains(ts, "let chosen: string | null = null;"), "non-nullable let initialized to null widens to T | null = null");
			assert(contains(ts, "return chosen!;"), "returning widened nullable local asserts non-null");
		}
	}

	static function testSupplementaryCodePointEmission():Void {
		var sp = span(0, 1);
		var vCode = mkVar(20, "code", TInt(32));
		var vBuf = mkVar(21, "buf", TClass("StringBuf", []));
		var fn = mkStaticMethod("encode", [vCode], TString, mkExpr(EBlock([
			mkExpr(EVar(vBuf, mkExpr(ENew("StringBuf", [], []), TClass("StringBuf", []))), TVoid),
			mkExpr(ECall(
				mkExpr(EField(mkExpr(ELocal(vBuf), TClass("StringBuf", [])), "addChar", false), TFn([{name: "c", ty: TInt(32), isOptional: false}], TVoid)),
				[mkExpr(ELocal(vCode), TInt(32))]
			), TVoid),
			mkExpr(EReturn(mkExpr(EBinOp(
				BOAdd,
				mkExpr(ECall(
					mkExpr(EField(mkExpr(ETypeExpr("String"), TTypeRef(TClass("String", []))), "fromCharCode", true), TFn([{name: "code", ty: TInt(32), isOptional: false}], TString)),
					[mkExpr(ELocal(vCode), TInt(32))]
				), TString),
				mkExpr(ECall(
					mkExpr(EField(mkExpr(ELocal(vBuf), TClass("StringBuf", [])), "toString", false), TFn([], TString)),
					[]
				), TString)
			), TString)), TVoid)
		]), TVoid));
		var cls:IrClassDecl = {
			typeId: 104,
			fullName: "sample.CodePoints",
			pack: ["sample"],
			name: "CodePoints",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 0,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.CodePoints", [mkExternClass(2, "StringBuf", []), mkExternClass(3, "String", []), IDClass(cls)]));
		assert(out.res.ok, "supplementaryCodePointEmission pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/CodePoints.ts");
		assert(ts != null, "emits sample/CodePoints.ts");
		if (ts != null) {
			assert(contains(ts, "String.fromCodePoint(code)"), "String.fromCharCode emits String.fromCodePoint");
			assert(contains(ts, "buf.addChar(code)"), "StringBuf.addChar emits buf.addChar");
			assert(!contains(ts, "String.fromCharCode("), "does not emit String.fromCharCode");
		}
	}

	static function testDataClassSortedMapComparator():Void {
		var sp = span(0, 1);
		var keyCls:IrClassDecl = {
			typeId: 105,
			fullName: "sample.ItemKey",
			pack: ["sample"],
			name: "ItemKey",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [{
				name: "id",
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
				span: sp
			}],
			statics: [],
			declOrder: 0,
			span: sp
		};
		var keyTy = TClass("sample.ItemKey", []);
		var builderTy = TClass("std.SortedMapBuilder", [keyTy, TString]);
		var fn = mkStaticMethod("makeMap", [], builderTy, mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.SortedMap"), TTypeRef(TClass("std.SortedMap", []))), "builder", true), TFn([], builderTy)),
				[]
			), builderTy)), TVoid)
		]), TVoid));
		var ownerCls:IrClassDecl = {
			typeId: 106,
			fullName: "sample.MapOwner",
			pack: ["sample"],
			name: "MapOwner",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 1,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.MapOwner", [mkExternClass(4, "std.SortedMap", ["K", "V"]), mkExternClass(6, "std.SortedMapBuilder", ["K", "V"]), IDClass(keyCls), IDClass(ownerCls)]));
		assert(out.res.ok, "dataClassSortedMapComparator pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/MapOwner.ts");
		assert(ts != null, "emits sample/MapOwner.ts");
		if (ts != null) {
			assert(contains(ts, "export function compareItemKey(a: ItemKey, b: ItemKey): number"), "emits compareItemKey for @:dataClass");
			assert(contains(ts, "SortedMapTableBuilder<ItemKey, string>([], [], compareItemKey)"), "SortedMap.builder() uses compareItemKey comparator");
		}
	}

	static function testStdStringEnumLiteral():Void {
		var sp = span(0, 1);
		var sideEnum:IrEnumDecl = {
			typeId: 107,
			fullName: "sample.Side",
			pack: ["sample"],
			name: "Side",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Leading", index: 0, args: [], ty: TEnum("sample.Side", []), declOrder: 0, span: sp},
				{name: "Trailing", index: 1, args: [], ty: TEnum("sample.Side", []), declOrder: 1, span: sp}
			],
			declOrder: 0,
			span: sp
		};
		var fn = mkStaticMethod("label", [], TString, mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Std"), TTypeRef(TClass("Std", []))), "string", true), TFn([{name: "s", ty: TError, isOptional: false}], TString)),
				[mkExpr(EField(mkExpr(ETypeExpr("sample.Side"), TTypeRef(TEnum("sample.Side", []))), "Leading", true), TError)]
			), TString)), TVoid)
		]), TVoid));
		var cls:IrClassDecl = {
			typeId: 108,
			fullName: "sample.EnumLabel",
			pack: ["sample"],
			name: "EnumLabel",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 1,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.EnumLabel", [mkExternClass(5, "Std", []), IDEnum(sideEnum), IDClass(cls)]));
		assert(out.res.ok, "stdStringEnumLiteral pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/EnumLabel.ts");
		assert(ts != null, "emits sample/EnumLabel.ts");
		if (ts != null) {
			assert(contains(ts, "Side.Leading.tag"), "Std.string on parameterless enum literal emits .tag even when arg.ty is TError");
			assert(!contains(ts, "String(Side.Leading)"), "does not fall back to String(Side.Leading)");
		}
	}

	static function testTestExpectErrEqualsFloatAndNullEnumSwitch():Void {
		assert(TsTestBinding.isTestExternModule("std.Test", "expectErr"), "TsTestBinding recognizes expectErr");
		assert(contains(TsRuntime.TEST_SOURCE, "static equalsFloat("), "TsRuntime.TEST_SOURCE defines equalsFloat");
		assert(contains(TsRuntime.TEST_SOURCE, "static expectErr<T, E>("), "TsRuntime.TEST_SOURCE defines expectErr");

		var sp = span(0, 1);
		var errEnum:IrEnumDecl = {
			typeId: 201,
			fullName: "sample.LeafError",
			pack: ["sample"],
			name: "LeafError",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Bad", index: 0, args: [], ty: TEnum("sample.LeafError", []), declOrder: 0, span: sp},
				{name: "Gone", index: 1, args: [], ty: TEnum("sample.LeafError", []), declOrder: 1, span: sp}
			],
			declOrder: 0,
			span: sp
		};
		var resTy = TEnum("std.Result.Result", [TInt(32), TEnum("sample.LeafError", [])]);
		var nullErrTy = TNull(TEnum("sample.LeafError", []));
		var resVar = mkVar(1, "r", resTy, false);
		var errVar = mkVar(2, "err", nullErrTy, false);
		var expectErrExpr = mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("std.Test"), TError), "expectErr", true), TError),
			[mkExpr(ELocal(resVar), resTy), mkExpr(EConst(ICString("boom")), TString)]
		), nullErrTy);
		var eqFloatExpr = mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("std.Test"), TError), "equalsFloat", true), TError),
			[
				mkExpr(EConst(ICFloat("1.0")), TFloat(FRValue)),
				mkExpr(EConst(ICFloat("1.0")), TFloat(FRValue)),
				mkExpr(EConst(ICFloat("0.01")), TFloat(FRValue))
			]
		), TVoid);
		var sw = mkExpr(ESwitch(
			mkExpr(ELocal(errVar), nullErrTy),
			[
				{
					values: [mkExpr(EField(mkExpr(ETypeExpr("sample.LeafError"), TTypeRef(TEnum("sample.LeafError", []))), "Bad", true), TEnum("sample.LeafError", []))],
					body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
					span: sp
				}
			],
			mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
			true
		), TVoid);
		var fn = mkStaticMethod("check", [resVar], TInt(32), mkExpr(EBlock([
			eqFloatExpr,
			mkExpr(EVar(errVar, expectErrExpr), TVoid),
			sw
		]), TVoid));
		var cls:IrClassDecl = {
			typeId: 202,
			fullName: "sample.TestSwitch",
			pack: ["sample"],
			name: "TestSwitch",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 1,
			span: sp
		};
		var resEnum:IrEnumDecl = {
			typeId: 203,
			fullName: "std.Result.Result",
			pack: ["std", "Result"],
			name: "Result",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [
				{name: "T", ownerId: 203, constraints: []},
				{name: "E", ownerId: 203, constraints: []}
			],
			ctors: [
				{name: "Ok", index: 0, args: [mkVar(203, "value", TParam({name: "T", ownerId: 203, constraints: []}))], ty: resTy, declOrder: 0, span: sp},
				{name: "Err", index: 1, args: [mkVar(204, "err", TParam({name: "E", ownerId: 203, constraints: []}))], ty: resTy, declOrder: 1, span: sp}
			],
			declOrder: 2,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.TestSwitch", [mkExternClass(6, "std.Test", []), IDEnum(errEnum), IDEnum(resEnum), IDClass(cls)]));
		assert(out.res.ok, "expectErr + Null<TEnum> switch pipeline succeeds: " + out.res.failureReason);
		var ts = out.sink.get("sample/TestSwitch.ts");
		assert(ts != null, "emits sample/TestSwitch.ts");
		if (ts != null) {
			assert(contains(ts, "Test.equalsFloat(1.0, 1.0, 0.01)"), "emits Test.equalsFloat call");
			assert(contains(ts, "Test.expectErr(r, \"boom\")"), "emits Test.expectErr call");
			assert(contains(ts, "switch (err?.tag)"), "unwraps Null<TEnum> in enum switch with optional chaining");
			assert(!contains(ts, "switch (err.kind)"), "does not emit unsafe switch (err.kind) on Null<TEnum>");
		}
	}

	static function testPackageShellAndArtifacts():Void {
		var sp = span(0, 1);
		var hasDiag = function(ctx:CompileContext, needle:String):Bool {
			var i = 0;
			while (i < ctx.diagnostics.length) {
				if (contains(ctx.diagnostics[i].message, needle)) {
					return true;
				}
				i = i + 1;
			}
			return false;
		};
		var cls:IrClassDecl = {
			typeId: 210,
			fullName: "boring.Fp32",
			pack: ["boring"],
			name: "Fp32",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [mkStaticMethod("zero", [], TInt(32), mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid))],
			declOrder: 1,
			span: sp
		};
		var prog = mkBaseProgram("boring.Fp32", [IDClass(cls)]);

		// Default package-shell writes package.json.
		var defOut = emitProgram(prog, [{key: "runtime-import", value: "./runtime"}, {key: "runtime-emit", value: "."}]);
		assert(defOut.res.ok, "default package-shell emits cleanly: " + defOut.res.failureReason);
		var defPkg = defOut.sink.get("package.json");
		assert(defPkg != null, "default package-shell writes package.json");
		if (defPkg != null) {
			assert(contains(defPkg, '"name": "generated"'), "default package name is generated");
			assert(contains(defPkg, '"version": "0.1.0"'), "default package version is 0.1.0");
			assert(!contains(defPkg, '"license":'), "default manifest omits license");
			assert(!contains(defPkg, '"dependencies":'), "default manifest omits dependencies");
			assert(contains(defPkg, '"private": true'), "manifest sets private true");
			assert(contains(defPkg, '"type": "module"'), "manifest sets type module");
			assert(contains(defPkg, '"./boring/*": "./boring/*.ts"'), "manifest exports boring wildcard");
			assert(contains(defPkg, '"typescript": "^5.9.0"'), "manifest sets typescript devDependency");
		}

		// package-dependency-<id> defines flow into package.json dependencies (auxiliary keys ignored).
		var depOut = emitProgram(prog, [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."},
			{key: "package-name", value: "consumer-pkg"},
			{key: "package-version", value: "2.0.0"},
			{key: "package-dependency-file", value: "/tmp/deps.tsv"},
			{key: "package-dependency-mode", value: "registry"},
			{key: "package-dependency-base", value: "base-pkg@1.2.3"},
			{key: "package-dependency-dir-base", value: "/tmp/out/base"},
			{key: "package-dependency-path-base", value: "../base/gen"},
			{key: "package-dependency-group-base", value: "org.tiqian"},
			{key: "package-dependency-swift-url-base", value: "https://example.com/base.git"},
			{key: "package-dependency-swift-path-base", value: "../base/swift"},
			{key: "package-dependency-scoped", value: "@tiqian/core@3.4.5"}
		]);
		assert(depOut.res.ok, "package-dependency manifest emits cleanly: " + depOut.res.failureReason);
		var depPkg = depOut.sink.get("package.json");
		assert(depPkg != null, "package-dependency manifest writes package.json");
		if (depPkg != null) {
			assert(contains(depPkg, '"dependencies": {'), "manifest includes dependencies block");
			assert(contains(depPkg, '"@tiqian/core": "3.4.5",'), "scoped package dependency sorted first with trailing comma");
			assert(contains(depPkg, '"base-pkg": "1.2.3"'), "unscoped package dependency emitted");
			assert(!contains(depPkg, "deps.tsv"), "package-dependency-file does not leak into dependencies");
			assert(!contains(depPkg, "org.tiqian"), "package-dependency-group does not leak into dependencies");
			assert(!contains(depPkg, "../base/gen"), "package-dependency-path does not leak into dependencies");
			assert(!contains(depPkg, "/tmp/out/base"), "package-dependency-dir does not leak into dependencies");
			assert(!contains(depPkg, "https://example.com/base.git"), "package-dependency-swift-url does not leak into dependencies");
			assert(!contains(depPkg, "../base/swift"), "package-dependency-swift-path does not leak into dependencies");
		}

		// Identity defines flow into package.json.
		var idOut = emitProgram(prog, [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."},
			{key: "package-name", value: "boring-demo"},
			{key: "package-version", value: "9.9.9"},
			{key: "package-license", value: "Apache-2.0"}
		]);
		assert(idOut.res.ok, "identity package-shell emits cleanly: " + idOut.res.failureReason);
		var idPkg = idOut.sink.get("package.json");
		assert(idPkg != null, "identity package-shell writes package.json");
		if (idPkg != null) {
			assert(contains(idPkg, '"name": "boring-demo"'), "identity name flows into manifest");
			assert(contains(idPkg, '"version": "9.9.9"'), "identity version flows into manifest");
			assert(contains(idPkg, '"license": "Apache-2.0"'), "identity license flows into manifest");
		}

		// package-shell=none writes source only.
		var offOut = emitProgram(prog, [{key: "runtime-import", value: "./runtime"}, {key: "package-shell", value: "none"}]);
		assert(offOut.res.ok, "package-shell=none succeeds: " + offOut.res.failureReason);
		assert(offOut.sink.get("package.json") == null, "package-shell=none omits package.json");
		assert(offOut.sink.get("boring/Fp32.ts") != null, "package-shell=none still emits source");

		// Invalid package-shell value aborts.
		var badShell = emitProgram(prog, [{key: "package-shell", value: "bogus"}]);
		assert(!badShell.res.ok, "invalid package-shell fails");
		assert(hasDiag(badShell.ctx, "package-shell accepts emit or none"), "invalid package-shell error text");

		// By-name runtime-import with emitted shell aborts.
		var byName = emitProgram(prog, [{key: "runtime-import", value: "@boring/runtime"}]);
		assert(!byName.res.ok, "by-name runtime-import with package-shell fails");
		assert(hasDiag(byName.ctx, "package shell requires a relative runtime import"), "by-name runtime-import error text");

		// Invalid package-artifacts value aborts.
		var badArt = emitProgram(prog, [{key: "package-artifacts", value: "bogus"}]);
		assert(!badArt.res.ok, "invalid package-artifacts fails");
		assert(hasDiag(badArt.ctx, "package-artifacts accepts emit or none"), "invalid package-artifacts error text");

		// package-artifacts=emit without package-shell aborts.
		var artNoShell = emitProgram(prog, [{key: "package-shell", value: "none"}, {key: "package-artifacts", value: "emit"}]);
		assert(!artNoShell.res.ok, "package-artifacts=emit without shell fails");
		assert(hasDiag(artNoShell.ctx, "package artifacts require the package shell"), "artifacts without shell error text");

		// package-artifacts=emit without package-tsc aborts.
		var artNoTsc = emitProgram(prog, [{key: "runtime-import", value: "./runtime"}, {key: "package-artifacts", value: "emit"}]);
		assert(!artNoTsc.res.ok, "package-artifacts=emit without package-tsc fails");
		assert(hasDiag(artNoTsc.ctx, "package artifacts on the TypeScript target require the TypeScript compiler"), "missing package-tsc error text");
	}

	static function testGenericRecordTypedefMutualRecursion():Void {
		var sp = span(0, 1);
		var tpS = {name: "S", ownerId: 300, constraints: []};
		var tpE = {name: "E", ownerId: 300, constraints: []};
		var tpT = {name: "T", ownerId: 300, constraints: []};
		var enumParams:Array<IrType> = [TParam(tpS), TParam(tpE), TParam(tpT)];
		var tdS = {name: "S", ownerId: 301, constraints: []};
		var tdE = {name: "E", ownerId: 301, constraints: []};
		var tdT = {name: "T", ownerId: 301, constraints: []};
		var tdParams:Array<IrType> = [TParam(tdS), TParam(tdE), TParam(tdT)];

		var fields:Array<IrAnonField> = [
			{name: "kind", ty: TEnum("sample.Ast.TExprKind", tdParams), isOptional: false, isFinal: false},
			{name: "tag", ty: TInt(32), isOptional: false, isFinal: false}
		];
		var tdExpr:IrTypedefDecl = {
			typeId: 301,
			fullName: "sample.Ast.TExpr",
			pack: ["sample"],
			name: "TExpr",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [tdS, tdE, tdT],
			target: TAnon(301, fields),
			declOrder: 0,
			span: sp
		};
		var enKind:IrEnumDecl = {
			typeId: 300,
			fullName: "sample.Ast.TExprKind",
			pack: ["sample"],
			name: "TExprKind",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [tpS, tpE, tpT],
			ctors: [
				{
					name: "ELit",
					index: 0,
					args: [mkVar(310, "value", TParam(tpT), false)],
					ty: TEnum("sample.Ast.TExprKind", enumParams),
					declOrder: 0,
					span: sp
				},
				{
					name: "EWrap",
					index: 1,
					args: [mkVar(311, "inner", TTypedef(301, "sample.Ast.TExpr", enumParams, TAnon(301, fields)), false)],
					ty: TEnum("sample.Ast.TExprKind", enumParams),
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 1,
			span: sp
		};

		var out = emitProgram(mkBaseProgram("sample.Ast", [IDTypedef(tdExpr), IDEnum(enKind)]));
		assert(out.res.ok, "generic record typedef mutual recursion emits cleanly: " + out.res.failureReason);
		var ts = out.sink.get("sample/Ast.ts");
		assert(ts != null, "emits sample/Ast.ts");
		if (ts != null) {
			assert(contains(ts, "export interface TExpr<S, E, T> {"), "emits generic interface TExpr<S, E, T>");
			assert(contains(ts, "kind: TExprKind<S, E, T>;"), "emits generic enum field kind: TExprKind<S, E, T>");
			assert(contains(ts, "tag: number;"), "emits tag: number field");
			assert(contains(ts, "export type TExprKind<S, E, T> ="), "emits generic enum TExprKind<S, E, T>");
			assert(contains(ts, "TExpr<S, E, T>"), "emits generic typedef reference TExpr<S, E, T> inside enum payload");
			assert(!contains(ts, "export function compareTExpr"), "omits compareTExpr for non-key generic record");
		}
	}

	static function testEnumTypeParamShadowingCtorName():Void {
		var sp = span(0, 1);
		var tpExt = {name: "TTyExt", ownerId: 400, constraints: []};
		var enumParams:Array<IrType> = [TParam(tpExt)];
		var enType:IrEnumDecl = {
			typeId: 400,
			fullName: "sample.Core.TType",
			pack: ["sample"],
			name: "TType",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [tpExt],
			ctors: [
				{
					name: "TTyScalar",
					index: 0,
					args: [],
					ty: TEnum("sample.Core.TType", enumParams),
					declOrder: 0,
					span: sp
				},
				{
					name: "TTyExt",
					index: 1,
					args: [mkVar(410, "ext", TParam(tpExt), false)],
					ty: TEnum("sample.Core.TType", enumParams),
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.Core", [IDEnum(enType)]));
		assert(out.res.ok, "enum with type param shadowing ctor name emits cleanly: " + out.res.failureReason);
		var ts = out.sink.get("sample/Core.ts");
		assert(ts != null, "emits sample/Core.ts");
		if (ts != null) {
			assert(!contains(ts, "TTyExt<TTyExt>"), "does not shadow TTyExt interface with type param TTyExt");
			assert(contains(ts, "TTyExt_"), "renames colliding type param on enum union");
			assert(contains(ts, "ext: TTyExt_"), "renames colliding type param on variant payload field");
			assert(contains(ts, "export type TType<TTyExt_> ="), "renames colliding type param on enum union alias");
			assert(contains(ts, '{ tag: "TTyExt"; ext: TTyExt_ }'), "references unshadowed variant payload in enum union alias");
		}
	}

	static function testUnboundTypeParamOmittedOnLocalVar():Void {
		var sp = span(0, 1);
		var tpStmt = {name: "TStmtExt", ownerId: 500, constraints: []};
		var tpExpr = {name: "TExprExt", ownerId: 501, constraints: []};
		var tpTy = {name: "TTyExt", ownerId: 502, constraints: []};
		var concreteArgs:Array<IrType> = [
			TEnum("sample.DartStmtExt", []),
			TEnum("sample.DartExprExt", []),
			TEnum("sample.DartTyExt", [])
		];
		var rawArgs:Array<IrType> = [TParam(tpStmt), TParam(tpExpr), TParam(tpTy)];
		var tdFunc:IrTypedefDecl = {
			typeId: 503,
			fullName: "sample.Ast.TFunc",
			pack: ["sample"],
			name: "TFunc",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [tpStmt, tpExpr, tpTy],
			target: TAnon(503, [
				{
					name: "body",
					ty: TNull(TEnum("sample.Ast.TStmt", rawArgs)),
					isOptional: false,
					isFinal: false
				}
			]),
			declOrder: 0,
			span: sp
		};
		var mkEmptyEnum = function(id:Int, fullName:String, name:String, order:Int):IrEnumDecl {
			return {
				typeId: id,
				fullName: fullName,
				pack: ["sample"],
				name: name,
				meta: [],
				metaFlags: DeclMetaFlags.NONE,
				reprRole: RREnum,
				capFlags: CapFlags.NONE,
				typeParams: [],
				ctors: [{name: "None", index: 0, args: [], ty: TEnum(fullName, []), declOrder: 0, span: sp}],
				declOrder: order,
				span: sp
			};
		};
		var enTStmt:IrEnumDecl = {
			typeId: 507,
			fullName: "sample.Ast.TStmt",
			pack: ["sample"],
			name: "TStmt",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [tpStmt, tpExpr, tpTy],
			ctors: [{name: "SNoop", index: 0, args: [], ty: TEnum("sample.Ast.TStmt", rawArgs), declOrder: 0, span: sp}],
			declOrder: 5,
			span: sp
		};
		var ctorVar = mkVar(510, "ctor", TTypedef(503, "sample.Ast.TFunc", concreteArgs, tdFunc.target), false);
		var bodyVar = mkVar(511, "body", TNull(TEnum("sample.Ast.TStmt", rawArgs)), false);
		var bodyExpr = mkExpr(
			EBlock([
				mkExpr(
					EVar(bodyVar, mkExpr(EField(mkExpr(ELocal(ctorVar), ctorVar.ty), "body", false), bodyVar.ty)),
					TVoid
				),
				mkExpr(EReturn(mkExpr(ELocal(bodyVar), bodyVar.ty)), TVoid)
			]),
			TVoid
		);
		var fnField:IrField = {
			name: "printBody",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "ctor", ty: ctorVar.ty, isOptional: false}], TNull(TEnum("sample.Ast.TStmt", concreteArgs))),
			kind: IFKMethod({
				args: [ctorVar],
				retTy: TNull(TEnum("sample.Ast.TStmt", concreteArgs)),
				body: bodyExpr,
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var cls:IrClassDecl = {
			typeId: 520,
			fullName: "sample.Printer",
			pack: ["sample"],
			name: "Printer",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fnField],
			declOrder: 1,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.Printer", [
			IDEnum(mkEmptyEnum(504, "sample.DartStmtExt", "DartStmtExt", 2)),
			IDEnum(mkEmptyEnum(505, "sample.DartExprExt", "DartExprExt", 3)),
			IDEnum(mkEmptyEnum(506, "sample.DartTyExt", "DartTyExt", 4)),
			IDEnum(enTStmt),
			IDTypedef(tdFunc),
			IDClass(cls)
		]));
		assert(out.res.ok, "unbound local type param test emits cleanly: " + out.res.failureReason);
		var ts = out.sink.get("sample/Printer.ts");
		assert(ts != null, "emits sample/Printer.ts");
		if (ts != null) {
			assert(!contains(ts, "const body: "), "omits unbound explicit annotation on const body");
			assert(!contains(ts, "let body: "), "omits unbound explicit annotation on let body");
			assert(contains(ts, "const body = ctor.body;") || contains(ts, "let body = ctor.body;"), "infers body type from initializer");
		}
	}

	static function testGenericCallLocalRetainsExplicitTypeAnnotation():Void {
		var sp = span(0, 1);
		var tpS = {name: "S", ownerId: 600, constraints: []};
		var tpE = {name: "E", ownerId: 601, constraints: []};
		var tpT = {name: "T", ownerId: 602, constraints: []};
		var concreteArgs:Array<IrType> = [
			TEnum("sample.DSNone", []),
			TEnum("sample.DENone", []),
			TEnum("sample.DTNone", [])
		];
		var tdExpr:IrTypedefDecl = {
			typeId: 603,
			fullName: "sample.TExpr",
			pack: ["sample"],
			name: "TExpr",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [tpS, tpE, tpT],
			target: TAnon(603, [{name: "tag", ty: TInt(32), isOptional: false, isFinal: false}]),
			declOrder: 0,
			span: sp
		};
		var litTy = TTypedef(603, "sample.TExpr", concreteArgs, tdExpr.target);
		var litVar = mkVar(610, "litExpr", litTy, false);
		var callExpr = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("sample.Caller"), TVoid), "mkExpr", true), TFn([{name: "tag", ty: TInt(32), isOptional: false}], litTy)),
				[mkExpr(EConst(ICInt(42)), TInt(32))]
			),
			litTy
		);
		var bodyExpr = mkExpr(
			EBlock([
				mkExpr(EVar(litVar, callExpr), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(litVar), litTy)), TVoid)
			]),
			TVoid
		);
		var fnField:IrField = {
			name: "build",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], litTy),
			kind: IFKMethod({args: [], retTy: litTy, body: bodyExpr, span: sp}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var cls:IrClassDecl = {
			typeId: 620,
			fullName: "sample.Caller",
			pack: ["sample"],
			name: "Caller",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fnField],
			declOrder: 1,
			span: sp
		};
		var mkEmptyEnum2 = function(id:Int, fullName:String, name:String, order:Int):IrEnumDecl {
			return {
				typeId: id,
				fullName: fullName,
				pack: ["sample"],
				name: name,
				meta: [],
				metaFlags: DeclMetaFlags.NONE,
				reprRole: RREnum,
				capFlags: CapFlags.NONE,
				typeParams: [],
				ctors: [{name: "None", index: 0, args: [], ty: TEnum(fullName, []), declOrder: 0, span: sp}],
				declOrder: order,
				span: sp
			};
		};
		var out = emitProgram(mkBaseProgram("sample.Caller", [
			IDEnum(mkEmptyEnum2(604, "sample.DSNone", "DSNone", 2)),
			IDEnum(mkEmptyEnum2(605, "sample.DENone", "DENone", 3)),
			IDEnum(mkEmptyEnum2(606, "sample.DTNone", "DTNone", 4)),
			IDTypedef(tdExpr),
			IDClass(cls)
		]));
		assert(out.res.ok, "generic call local annotation test emits cleanly: " + out.res.failureReason);
		var ts = out.sink.get("sample/Caller.ts");
		assert(ts != null, "emits sample/Caller.ts");
		if (ts != null) {
			assert(contains(ts, "litExpr: TExpr<DSNone, DENone, DTNone> = Caller.mkExpr(42);"), "retains explicit generic typedef annotation on local var initialized by call");
		}
	}

	static function testEnumCtorParamNamedKindDoesNotCollideWithTag():Void {
		var sp = span(0, 1);
		var enTryKind:IrEnumDecl = {
			typeId: 700,
			fullName: "sample.SwiftTryKind",
			pack: ["sample"],
			name: "SwiftTryKind",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "STKTrying", index: 0, args: [], ty: TEnum("sample.SwiftTryKind", []), declOrder: 0, span: sp},
				{name: "STKOptional", index: 1, args: [], ty: TEnum("sample.SwiftTryKind", []), declOrder: 1, span: sp}
			],
			declOrder: 0,
			span: sp
		};
		var enExprExt:IrEnumDecl = {
			typeId: 701,
			fullName: "sample.SwiftExprExt",
			pack: ["sample"],
			name: "SwiftExprExt",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{
					name: "SETryExpr",
					index: 0,
					args: [
						mkVar(710, "kind", TEnum("sample.SwiftTryKind", []), false),
						mkVar(711, "tag", TInt(32), false)
					],
					ty: TEnum("sample.SwiftExprExt", []),
					declOrder: 0,
					span: sp
				}
			],
			declOrder: 1,
			span: sp
		};
		var kindArg = mkVar(720, "k", TEnum("sample.SwiftTryKind", []), false);
		var extVar = mkVar(721, "e", TEnum("sample.SwiftExprExt", []), false);
		var constructCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("sample.SwiftExprExt"), TVoid), "SETryExpr", true), TFn([
					{name: "kind", ty: TEnum("sample.SwiftTryKind", []), isOptional: false},
					{name: "tag", ty: TInt(32), isOptional: false}
				], TEnum("sample.SwiftExprExt", []))),
				[mkExpr(ELocal(kindArg), kindArg.ty), mkExpr(EConst(ICInt(1)), TInt(32))]
			),
			TEnum("sample.SwiftExprExt", [])
		);
		var extractKind = mkExpr(
			EEnumParameter(mkExpr(ELocal(extVar), extVar.ty), "sample.SwiftExprExt", "SETryExpr", 0),
			TEnum("sample.SwiftTryKind", [])
		);
		var bodyExpr = mkExpr(
			EBlock([
				mkExpr(EVar(extVar, constructCall), TVoid),
				mkExpr(EReturn(extractKind), TVoid)
			]),
			TVoid
		);
		var fnField:IrField = {
			name: "roundtrip",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "k", ty: kindArg.ty, isOptional: false}], kindArg.ty),
			kind: IFKMethod({args: [kindArg], retTy: kindArg.ty, body: bodyExpr, span: sp}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var cls:IrClassDecl = {
			typeId: 730,
			fullName: "sample.KindUser",
			pack: ["sample"],
			name: "KindUser",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fnField],
			declOrder: 2,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("sample.KindUser", [IDEnum(enTryKind), IDEnum(enExprExt), IDClass(cls)]));
		assert(out.res.ok, "enum ctor param named kind emits cleanly: " + out.res.failureReason);
		var ts = out.sink.get("sample/KindUser.ts");
		assert(ts != null, "emits sample/KindUser.ts");
		if (ts != null) {
			assert(contains(ts, 'tag: "SETryExpr"'), "keeps discriminant tag property");
			assert(contains(ts, "kind_: SwiftTryKind"), "escapes colliding payload field to kind_ in union variant");
			assert(!contains(ts, "readonly kind: SwiftTryKind"), "does not declare duplicate kind property");
			assert(contains(ts, '({ tag: "SETryExpr", kind_, tag_ })'), "escapes colliding payload field to kind_ in construction");
			assert(contains(ts, ".kind_"), "escapes colliding payload field to kind_ in extraction");
		}
	}

	static function testTsAstPipeline():Void {
		var sp = span(0, 1);
		var f32Ty = TAbstract("Float32", [], TFloat(FRValue));
		var vKind = mkVar(801, "kind", TString, false);
		var vTag = mkVar(802, "val", TInt(32), false);
		var en:IrEnumDecl = {
			typeId: 800,
			fullName: "sample.PipelineKind",
			pack: ["sample"],
			name: "PipelineKind",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Tagged", index: 0, args: [vKind, vTag], ty: TEnum("sample.PipelineKind", []), declOrder: 0, span: sp},
				{name: "Empty", index: 1, args: [], ty: TEnum("sample.PipelineKind", []), declOrder: 1, span: sp}
			],
			declOrder: 0,
			span: sp
		};

		var vA = mkVar(810, "a", f32Ty, false);
		var vB = mkVar(811, "b", f32Ty, false);
		var vOpt = mkVar(812, "opt", TNull(TBool), false);
		var vFallback = mkVar(813, "fallback", TBool, false);
		var vAlt = mkVar(814, "alt", TBool, false);
		var vImmutable = mkVar(815, "immutableVal", TInt(32), true);
		var vMutable = mkVar(816, "acc", TInt(32), true);
		var vF32Sum:IrExpr = {
			kind: EBinOp(BOAdd, mkExpr(ELocal(vA), f32Ty), mkExpr(ELocal(vB), f32Ty)),
			ty: f32Ty,
			span: sp,
			floatRole: FRValue,
			useMode: UMRead
		};
		var vF32Local = mkVar(817, "sum32", f32Ty, true);
		var nullCheckCoalesce = mkExpr(
			EIf(
				mkExpr(EBinOp(BONotEq, mkExpr(ELocal(vOpt), TNull(TBool)), mkExpr(EConst(ICNull), TNull(TBool))), TBool),
				mkExpr(ELocal(vOpt), TNull(TBool)),
				mkExpr(ELocal(vFallback), TBool)
			),
			TBool
		);
		var ts5076Expr = mkExpr(EBinOp(BOBoolOr, nullCheckCoalesce, mkExpr(ELocal(vAlt), TBool)), TBool);
		var vFlag = mkVar(818, "flag", TBool, true);

		var body = mkExpr(EBlock([
			mkExpr(EVar(vImmutable, mkExpr(EConst(ICInt(7)), TInt(32))), TVoid),
			mkExpr(EVar(vMutable, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vMutable), TInt(32)), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vMutable), TInt(32)), mkExpr(ELocal(vImmutable), TInt(32))), TInt(32))), TInt(32)),
			mkExpr(EVar(vF32Local, vF32Sum), TVoid),
			mkExpr(EVar(vFlag, ts5076Expr), TVoid),
			mkExpr(EIf(
				mkExpr(ELocal(vFlag), TBool),
				mkExpr(EReturn(mkExpr(ELocal(vF32Local), f32Ty)), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(vMutable), TInt(32))), TVoid)
			), TVoid)
		]), TVoid);

		var computeMethod:IrField = {
			name: "compute",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([
				{name: "a", ty: f32Ty, isOptional: false},
				{name: "b", ty: f32Ty, isOptional: false},
				{name: "opt", ty: TNull(TBool), isOptional: false},
				{name: "fallback", ty: TBool, isOptional: false},
				{name: "alt", ty: TBool, isOptional: false}
			], TFloat(FRValue)),
			kind: IFKMethod({
				args: [vA, vB, vOpt, vFallback, vAlt],
				retTy: TFloat(FRValue),
				body: body,
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};

		var cls:IrClassDecl = {
			typeId: 820,
			fullName: "sample.PipelineDemo",
			pack: ["sample"],
			name: "PipelineDemo",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [computeMethod],
			declOrder: 1,
			span: sp
		};

		var prog = mkBaseProgram("sample.PipelineDemo", [IDEnum(en), IDClass(cls)]);
		var mod = prog.modules[0];
		var view = new IrView(prog);
		var ownership = new SymbolOwnershipTable();
		var planBuilder = new EmitPlanBuilder(TTTypeScript, "out/ts", null, false);
		planBuilder.addModule("sample.PipelineDemo", false, "sample/PipelineDemo.ts");
		var plan = planBuilder.build();

		var ts = TsCompiler.emitModuleViaTast(mod, view, ownership, plan);
		assert(contains(ts, "export type PipelineKind"), "tast pipeline emits PipelineKind tagged union");
		assert(contains(ts, "kind_: string"), "tast pipeline escapes colliding kind field to kind_");
		assert(contains(ts, "export class PipelineDemo"), "tast pipeline emits PipelineDemo class");
		assert(contains(ts, "const immutableVal: number = 7;"), "tast pipeline promotes never-reassigned local to const");
		assert(contains(ts, "let acc: number = 0;"), "tast pipeline keeps reassigned local as let");
		assert(contains(ts, "Math.fround(a + b)"), "tast pipeline wraps Float32 addition in Math.fround");
		assert(contains(ts, "(opt ?? fallback) || alt"), "tast pipeline parenthesizes ?? with || for TS5076 safety");

		var sink = new EmitSink();
		TsCompiler.emitProgramViaTast(view, ownership, plan, sink);
		var sinkTs = sink.get("sample/PipelineDemo.ts");
		assert(sinkTs != null && sinkTs == ts, "emitProgramViaTast writes identical module output to sink");
	}

	static function testSelfHostStrictCodegenRegressions():Void {
		var sp = span(0, 1);
		var fnTy = TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32));
		var vFn = mkVar(901, "cb", fnTy);
		var vArg = mkVar(902, "x", TInt(32));
		var vState = mkVar(903, "state", TClass("sample.StrictReg", []));
		var resEnumTy = TEnum("sample.BirResult", [TInt(32), TString]);
		var errCtor:IrEnumCtor = {name: "Err", index: 0, args: [mkVar(904, "error", TString)], ty: resEnumTy, declOrder: 0, span: sp};
		var okCtor:IrEnumCtor = {name: "Ok", index: 1, args: [mkVar(905, "value", TInt(32))], ty: resEnumTy, declOrder: 1, span: sp};
		var birResultDecl:IrEnumDecl = {
			typeId: 901,
			fullName: "sample.BirResult",
			pack: ["sample"],
			name: "BirResult",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [errCtor, okCtor],
			declOrder: 0,
			span: sp
		};
		var vMsg = mkVar(906, "msg", TString);
		var vVal = mkVar(907, "val", TInt(32));
		var vRes = mkVar(908, "res", resEnumTy);
		var body = mkExpr(EBlock([
			mkExpr(EVar(vFn, mkExpr(EConst(ICNull), fnTy)), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vFn), fnTy), mkExpr(ELocal(vFn), fnTy)), TVoid),
			mkExpr(EVar(vArg, mkExpr(ECall(mkExpr(ELocal(vFn), fnTy), [mkExpr(EConst(ICInt(1)), TInt(32))]), TInt(32))), TVoid),
			mkExpr(EBinOp(
				BOAssign,
				mkExpr(EField(mkExpr(ELocal(vState), vState.ty), "count", false), TInt(32)),
				mkExpr(ESwitch(
					mkExpr(ELocal(vRes), resEnumTy),
					[
						{
							values: [mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("sample.BirResult"), resEnumTy), "Err", true), fnTy), [mkExpr(ELocal(vMsg), TString)]), resEnumTy)],
							body: mkExpr(EReturn(mkExpr(EConst(ICNull), resEnumTy)), TVoid),
							span: sp
						},
						{
							values: [mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("sample.BirResult"), resEnumTy), "Ok", true), fnTy), [mkExpr(ELocal(vVal), TInt(32))]), resEnumTy)],
							body: mkExpr(ELocal(vVal), TInt(32)),
							span: sp
						}
					],
					null,
					true
				), TInt(32))
			), TVoid)
		]), TVoid);
		var method:IrField = {
			name: "check",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "state", ty: vState.ty, isOptional: false}, {name: "res", ty: resEnumTy, isOptional: false}], resEnumTy),
			kind: IFKMethod({args: [vState, vRes], retTy: resEnumTy, body: body, span: sp}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var cls:IrClassDecl = {
			typeId: 902,
			fullName: "sample.StrictReg",
			pack: ["sample"],
			name: "StrictReg",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [method],
			declOrder: 1,
			span: sp
		};
		var prog = mkBaseProgram("sample.StrictReg", [IDEnum(birResultDecl), IDClass(cls)]);
		var emitted = emitProgram(prog);
		assert(emitted.res.ok, "StrictReg emits cleanly: " + emitted.res.failureReason);
		var ts = emitted.sink.get("sample/StrictReg.ts");
		assert(ts != null, "StrictReg.ts emitted");
		if (ts != null) {
			assert(contains(ts, "let cb: ((x: number) => number) | null = null;"), "nullable TFn local parenthesizes function type");
			assert(contains(ts, "cb!(1)"), "calling nullable-widened local fn emits non-null assertion");
			assert(!contains(ts, "state.count = (() =>"), "field assign switch with early return hoists out of IIFE");
		}
	}

	static function testTsRuntimeImportsAndUniqueNanTemps():Void {
		var sp = span(0, 1);
		var floatTy = TFloat(FRValue);
		var i64Ty = TInt(64);
		var td:IrTypedefDecl = {
			typeId: 950,
			fullName: "sample.FloatPair",
			pack: ["sample"],
			name: "FloatPair",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [],
			target: TAnon(950, [
				{name: "x", ty: floatTy, isOptional: false, isFinal: false},
				{name: "y", ty: floatTy, isOptional: false, isFinal: false},
				{name: "z", ty: TNull(floatTy), isOptional: true, isFinal: false}
			]),
			declOrder: 0,
			span: sp
		};
		var vVal = mkVar(951, "value", floatTy);
		var vBits = mkVar(952, "bits", i64Ty);
		var fpCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("FPHelper"), TClass("FPHelper", [])), "doubleToI64", true), TFn([{name: "v", ty: floatTy, isOptional: false}], i64Ty)),
				[mkExpr(ELocal(vVal), floatTy)]
			),
			i64Ty
		);
		var lowCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Int64"), TClass("Int64", [])), "get_low", true), TFn([{name: "x", ty: i64Ty, isOptional: false}], TInt(32))),
				[mkExpr(ELocal(vBits), i64Ty)]
			),
			TInt(32)
		);
		var highCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Int64"), TClass("Int64", [])), "get_high", true), TFn([{name: "x", ty: i64Ty, isOptional: false}], TInt(32))),
				[mkExpr(ELocal(vBits), i64Ty)]
			),
			TInt(32)
		);
		var body = mkExpr(EBlock([
			mkExpr(EVar(vBits, fpCall), TVoid),
			mkExpr(EReturn(mkExpr(EBinOp(BOAdd, lowCall, highCall), TInt(32))), TVoid)
		]), TVoid);
		var method:IrField = {
			name: "hashBits",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "value", ty: floatTy, isOptional: false}], TInt(32)),
			kind: IFKMethod({args: [vVal], retTy: TInt(32), body: body, span: sp}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var cls:IrClassDecl = {
			typeId: 951,
			fullName: "sample.RuntimeCheck",
			pack: ["sample"],
			name: "RuntimeCheck",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [method],
			declOrder: 1,
			span: sp
		};
		var externFp:IrClassDecl = {
			typeId: 952,
			fullName: "FPHelper",
			pack: [],
			name: "FPHelper",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 2,
			span: sp
		};
		var externI64:IrClassDecl = {
			typeId: 953,
			fullName: "Int64",
			pack: [],
			name: "Int64",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 3,
			span: sp
		};
		var prog = mkBaseProgram("sample.RuntimeCheck", [IDClass(externFp), IDClass(externI64), IDTypedef(td), IDClass(cls)]);
		var emitted = emitProgram(prog);
		assert(emitted.res.ok, "RuntimeCheck emits cleanly: " + emitted.res.failureReason);
		var ts = emitted.sink.get("sample/RuntimeCheck.ts");
		assert(ts != null, "RuntimeCheck.ts emitted");
		if (ts != null) {
			assert(contains(ts, "const _na0 = Number.isNaN(a.x), _nb0 = Number.isNaN(b.x);"), "first float field uses _na0/_nb0");
			assert(contains(ts, "const _na1 = Number.isNaN(a.y), _nb1 = Number.isNaN(b.y);"), "second float field uses _na1/_nb1");
			assert(contains(ts, "const _na2 = Number.isNaN(a.z), _nb2 = Number.isNaN(b.z);"), "nullable float field uses _na2/_nb2");
			assert(contains(ts, "FPHelper") && contains(ts, "Int64") && contains(ts, "runtime.ts"), "FPHelper and Int64 imported from runtime.ts");
		}
		assert(contains(TsRuntime.SOURCE, "export const FPHelper ="), "TsRuntime exports FPHelper");
		assert(contains(TsRuntime.SOURCE, "export const Int64 ="), "TsRuntime exports Int64");
	}

	static function testWaveBTsFixes():Void {
		var sp = span(0, 1);
		var vThis = mkVar(960, "this", TFloat(FRNone), true);
		var vCount = mkVar(961, "count", TFloat(FRNone), false);
		var iifeBlock = mkExpr(EBlock([
			mkExpr(EVar(vThis, null), TVoid, 1),
			mkExpr(EVar(vCount, mkExpr(EConst(ICFloat("1.5")), TFloat(FRNone), 1)), TVoid, 1),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vThis), TFloat(FRNone), 1), mkExpr(ELocal(vCount), TFloat(FRNone), 1)), TFloat(FRNone), 1),
			mkExpr(ELocal(vThis), TFloat(FRNone), 1)
		]), TFloat(FRNone), 1);
		var unitTy = TAbstract("sample.Unit", [], TFloat(FRNone));
		var zeroField:IrField = {
			name: "Zero",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: unitTy,
			kind: IFKVar(false, false),
			init: iifeBlock,
			declOrder: 0,
			span: sp
		};
		var unitImplCls:IrClassDecl = {
			typeId: 970,
			fullName: "sample.Unit_Impl_",
			pack: ["sample"],
			name: "Unit_Impl_",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [zeroField],
			declOrder: 1,
			span: sp
		};
		var absDecl:bir.IrAst.IrAbstractDecl = {
			typeId: 962,
			fullName: "sample.Unit",
			implFullName: "sample.Unit_Impl_",
			pack: ["sample"],
			name: "Unit",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRAbstract,
			capFlags: CapFlags.NONE,
			typeParams: [],
			underlying: TFloat(FRNone),
			fromTypes: [],
			toTypes: [],
			fields: [],
			statics: [],
			declOrder: 0,
			span: sp
		};
		var pReq = mkVar(963, "a", TInt(32), false);
		var pOpt1 = mkVar(964, "b", TNull(TInt(32)), false);
		var pOpt2 = mkVar(965, "c", TNull(TString), false);
		var vAlias = mkVar(966, "U", TClass("sample.Helper", []), false);
		var vObj = mkVar(967, "x", TClass("sample.Helper", []), false);
		var useStaticField = mkExpr(
			EField(mkExpr(ETypeExpr("sample.Unit"), unitTy, 1), "Zero", true),
			unitTy,
			1
		);
		var isOfTypeFnTy = TFn([
			{name: "value", ty: TClass("sample.Helper", []), isOptional: false},
			{name: "type", ty: TTypeRef(TClass("sample.Helper", [])), isOptional: false}
		], TBool);
		var vZ = mkVar(968, "z", unitTy, false);
		var isOfTypeCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Std"), TTypeRef(TClass("Std", [])), 1), "isOfType", true), isOfTypeFnTy, 1),
				[mkExpr(ELocal(vObj), TClass("sample.Helper", []), 1), mkExpr(ELocal(vAlias), TTypeRef(TClass("sample.Helper", [])), 1)]
			),
			TBool,
			1
		);
		var helperMethod:IrField = {
			name: "check",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([
				{name: pReq.name, ty: pReq.ty, isOptional: false},
				{name: pOpt1.name, ty: pOpt1.ty, isOptional: false},
				{name: pOpt2.name, ty: pOpt2.ty, isOptional: false}
			], TBool),
			kind: IFKMethod({
				args: [pReq, pOpt1, pOpt2],
				retTy: TBool,
				body: mkExpr(EBlock([
					mkExpr(EVar(vAlias, mkExpr(ETypeExpr("sample.Helper"), TClass("sample.Helper", []), 1)), TVoid, 1),
					mkExpr(EVar(vZ, useStaticField), TVoid, 1),
					mkExpr(EVar(vObj, mkExpr(ENew("sample.Helper", [], []), TClass("sample.Helper", []), 1)), TVoid, 1),
					mkExpr(EReturn(mkExpr(EBinOp(BOBoolAnd, isOfTypeCall, mkExpr(EBinOp(BOEq, mkExpr(ELocal(vZ), unitTy, 1), mkExpr(ELocal(vZ), unitTy, 1)), TBool, 1)), TBool, 1)), TVoid, 1)
				]), TVoid, 1),
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};
		var getterField:IrField = {
			name: "isEmpty",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TBool,
			kind: IFKVar(false, false),
			init: null,
			declOrder: 1,
			span: sp
		};
		var getterMethod:IrField = {
			name: "get_isEmpty",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TBool),
			kind: IFKMethod({
				args: [],
				retTy: TBool,
				body: mkExpr(EReturn(mkExpr(EConst(ICBool(true)), TBool, 1)), TVoid, 1),
				span: sp
			}),
			init: null,
			declOrder: 2,
			span: sp
		};
		var cls:IrClassDecl = {
			typeId: 969,
			fullName: "sample.Helper",
			pack: ["sample"],
			name: "Helper",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [getterField, getterMethod],
			statics: [helperMethod],
			declOrder: 2,
			span: sp
		};
		var prog = mkBaseProgram("sample.WaveB", [mkExternClass(5, "Std", []), IDAbstract(absDecl), IDClass(unitImplCls), IDClass(cls)]);
		var emitted = emitProgram(prog);
		assert(emitted.res.ok, "WaveB emits cleanly: " + emitted.res.failureReason);
		var ts = emitted.sink.get("sample/WaveB.ts");
		assert(ts != null, "WaveB.ts emitted");
		if (ts != null) {
			assert(!contains(ts, "let this"), "never emits invalid let this");
			assert(contains(ts, "let _this!: number;"), "escapes local this to _this in EBlock IIFE");
			assert(contains(ts, "b: number | null = null, c: string | null = null"), "defaults trailing nullable params to null");
			assert(contains(ts, "const U = Helper;"), "omits instance type annotation on ETypeExpr alias");
			assert(contains(ts, "Unit_Impl_.Zero"), "rewrites abstract static field access to _Impl_");
			assert(contains(ts, "instanceof U"), "lowers Std.isOfType to instanceof");
			assert(contains(ts, "get isEmpty(): boolean { return this.get_isEmpty(); }"), "emits getter-only property as TS getter");
		}
	}

	static function testRewriteOrCaseBodyForTagRegressions():Void {
		var sp = span(0, 1);
		var shapeTy = TEnum("sample.Shape", []);
		var intTy = TInt(32);
		var vSubj = mkVar(980, "s", shapeTy, false);
		var subjExpr = mkExpr(ELocal(vSubj), shapeTy, 1);
		var vTA = mkVar(981, "tA", intTy, false);
		var vTB = mkVar(982, "tB", intTy, false);
		var vPA = mkVar(983, "pA", intTy, false);
		var vPB = mkVar(984, "pB", intTy, false);

		// 1. Multiple same-type fields via EVar(init) wrapped in EMeta / ECast:
		//    Triple(x:String, a:Int, b:Int) indices 1 & 2 vs Pair(a:Int, b:Int) indices 0 & 1.
		var metaTripleA = mkExpr(
			EMeta({name: ":keep", params: []}, mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Triple", 1), intTy, 1)),
			intTy,
			1
		);
		var castTripleB = mkExpr(
			ECast(mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Triple", 2), intTy, 1), intTy, bir.IrTypes.CastKind.CKTransparent),
			intTy,
			1
		);
		var pairA = mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Pair", 0), intTy, 1);
		var pairB = mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Pair", 1), intTy, 1);

		var block = mkExpr(EBlock([
			mkExpr(EVar(vTA, metaTripleA), TVoid, 1),
			mkExpr(EVar(vTB, castTripleB), TVoid, 1),
			mkExpr(EVar(vPA, pairA), TVoid, 1),
			mkExpr(EVar(vPB, pairB), TVoid, 1)
		]), TVoid, 1);

		var rewritten = brbr.targets.ts.lower.TsLowerControlAndDecl.rewriteOrCaseBodyForTag(block, "Triple");
		switch (rewritten.kind) {
			case EBlock(stmts):
				assert(stmts.length == 4, "EVar(EEnumParameter) statements preserved");
				switch (stmts[2].kind) {
					case EVar(_, init):
						assert(init != null, "pairA init non-null");
						if (init != null) {
							switch (init.kind) {
								case EEnumParameter(_, _, ctor, idx):
									assert(ctor == "Triple" && idx == 1, "Pair(0) maps to Triple(1), got " + ctor + "(" + idx + ")");
								case _:
									assert(false, "pairA init should remain EEnumParameter");
							}
						}
					case _:
						assert(false, "stmts[2] should be EVar");
				}
				switch (stmts[3].kind) {
					case EVar(_, init):
						assert(init != null, "pairB init non-null");
						if (init != null) {
							switch (init.kind) {
								case EEnumParameter(_, _, ctor, idx):
									assert(ctor == "Triple" && idx == 2, "Pair(1) maps to Triple(2), got " + ctor + "(" + idx + ")");
								case _:
									assert(false, "pairB init should remain EEnumParameter");
							}
						}
					case _:
						assert(false, "stmts[3] should be EVar");
				}
			case _:
				assert(false, "rewritten ordinal block should remain EBlock");
		}

		// 2. Nested switch on same enum type with different scrutinee ID must stay isolated.
		var vInner = mkVar(985, "innerS", shapeTy, false);
		var innerSubj = mkExpr(ELocal(vInner), shapeTy, 1);
		var nestedPair = mkExpr(EEnumParameter(innerSubj, "sample.Shape", "Pair", 0), intTy, 1);
		var outerWithNested = mkExpr(EBlock([
			mkExpr(EVar(vTA, mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Triple", 1), intTy, 1)), TVoid, 1),
			mkExpr(ESwitch(innerSubj, [{values: [], body: nestedPair, span: sp}], null, true), intTy, 1)
		]), intTy, 1);
		var rewrittenNested = brbr.targets.ts.lower.TsLowerControlAndDecl.rewriteOrCaseBodyForTag(outerWithNested, "Triple");
		switch (rewrittenNested.kind) {
			case EBlock(stmts):
				switch (stmts[1].kind) {
					case ESwitch(_, cases, _, _):
						switch (cases[0].body.kind) {
							case EEnumParameter(_, _, ctor, idx):
								assert(ctor == "Pair" && idx == 0, "nested switch scrutinee isolated: got " + ctor + "(" + idx + ")");
							case _:
								assert(false, "nested switch body should remain EEnumParameter");
						}
					case _:
						assert(false, "stmts[1] should be ESwitch");
				}
			case _:
				assert(false, "rewritten nested block should remain EBlock");
		}

		// 3. ERangeFor, ETry (body + catch body), and EFunction (fn.body) recurse cleanly.
		var vIter = mkVar(986, "i", intTy, false);
		var vErr = mkVar(987, "e", TClass("haxe.Exception", []), false);
		var deepBlock = mkExpr(EBlock([
			mkExpr(EVar(vTA, mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Triple", 1), intTy, 1)), TVoid, 1),
			mkExpr(ERangeFor(
				vIter,
				mkExpr(EConst(ICInt(0)), intTy, 1),
				mkExpr(EConst(ICInt(3)), intTy, 1),
				mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Pair", 0), intTy, 1)
			), TVoid, 1),
			mkExpr(ETry(
				mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Pair", 0), intTy, 1),
				[{local: vErr, body: mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Pair", 0), intTy, 1), span: sp}]
			), intTy, 1),
			mkExpr(EFunction({
				args: [],
				retTy: intTy,
				body: mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Pair", 0), intTy, 1),
				span: sp
			}), TFn([], intTy), 1)
		]), TVoid, 1);
		var rewrittenDeep = brbr.targets.ts.lower.TsLowerControlAndDecl.rewriteOrCaseBodyForTag(deepBlock, "Triple");
		switch (rewrittenDeep.kind) {
			case EBlock(stmts):
				switch (stmts[1].kind) {
					case ERangeFor(_, _, _, body):
						switch (body.kind) {
							case EEnumParameter(_, _, ctor, idx):
								assert(ctor == "Triple" && idx == 1, "ERangeFor body rewritten to Triple(1)");
							case _:
								assert(false, "ERangeFor body should remain EEnumParameter");
						}
					case _:
						assert(false, "stmts[1] should be ERangeFor");
				}
				switch (stmts[2].kind) {
					case ETry(body, catches):
						switch (body.kind) {
							case EEnumParameter(_, _, ctor, idx):
								assert(ctor == "Triple" && idx == 1, "ETry body rewritten to Triple(1)");
							case _:
								assert(false, "ETry body should remain EEnumParameter");
						}
						switch (catches[0].body.kind) {
							case EEnumParameter(_, _, ctor, idx):
								assert(ctor == "Triple" && idx == 1, "ETry catch body rewritten to Triple(1)");
							case _:
								assert(false, "ETry catch body should remain EEnumParameter");
						}
					case _:
						assert(false, "stmts[2] should be ETry");
				}
				switch (stmts[3].kind) {
					case EFunction(fn):
						assert(fn.body != null, "EFunction body non-null");
						if (fn.body != null) {
							switch (fn.body.kind) {
								case EEnumParameter(_, _, ctor, idx):
									assert(ctor == "Triple" && idx == 1, "EFunction body rewritten to Triple(1)");
								case _:
									assert(false, "EFunction body should remain EEnumParameter");
							}
						}
					case _:
						assert(false, "stmts[3] should be EFunction");
				}
			case _:
				assert(false, "rewritten deep block should remain EBlock");
		}

		// 4. Outer parameterless enum or-pattern with nested switch(resL) must not rewrite inner EEnumParameter.
		var vOuter = mkVar(988, "outerE", shapeTy, false);
		var vResL = mkVar(989, "resL", shapeTy, false);
		var resLSubj = mkExpr(ELocal(vResL), shapeTy, 1);
		var innerErrParam = mkExpr(EEnumParameter(resLSubj, "sample.Shape", "Pair", 0), intTy, 1);
		var outerZeroArg = mkExpr(ESwitch(resLSubj, [{values: [], body: innerErrParam, span: sp}], null, true), intTy, 1);
		var rewrittenZeroArg = brbr.targets.ts.lower.TsLowerControlAndDecl.rewriteOrCaseBodyForTag(outerZeroArg, "Empty", null, null, vOuter.id);
		switch (rewrittenZeroArg.kind) {
			case ESwitch(_, cases, _, _):
				switch (cases[0].body.kind) {
					case EEnumParameter(_, _, ctor, idx):
						assert(ctor == "Pair" && idx == 0, "outer parameterless or-pattern isolates nested resL EEnumParameter: got " + ctor + "(" + idx + ")");
					case _:
						assert(false, "nested resL body should remain EEnumParameter");
				}
			case _:
				assert(false, "outerZeroArg should remain ESwitch");
		}

		// 5. Non-nested EBlock with only return/if-nested EEnumParameter of another ctor is still rewritten to activeTag.
		var nestedOnlyBlock = mkExpr(EBlock([
			mkExpr(EIf(
				mkExpr(EConst(ICBool(true)), TBool, 1),
				mkExpr(EReturn(mkExpr(EEnumParameter(subjExpr, "sample.Shape", "Pair", 0), intTy, 1)), TVoid, 1),
				mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy, 1)), TVoid, 1)
			), TVoid, 1)
		]), TVoid, 1);
		var rewrittenNestedOnly = brbr.targets.ts.lower.TsLowerControlAndDecl.rewriteOrCaseBodyForTag(nestedOnlyBlock, "Triple", null, null, vSubj.id);
		switch (rewrittenNestedOnly.kind) {
			case EBlock(stmts):
				switch (stmts[0].kind) {
					case EIf(_, thenBr, _):
						switch (thenBr.kind) {
							case EReturn(inner):
								assert(inner != null, "EReturn inner non-null");
								if (inner != null) {
									switch (inner.kind) {
										case EEnumParameter(_, _, ctor, idx):
											assert(ctor == "Triple" && idx == 0, "non-nested if/return EEnumParameter rewritten to Triple(0): got " + ctor + "(" + idx + ")");
										case _:
											assert(false, "return inner should remain EEnumParameter");
									}
								}
							case _:
								assert(false, "thenBr should be EReturn");
						}
					case _:
						assert(false, "stmts[0] should be EIf");
				}
			case _:
				assert(false, "rewrittenNestedOnly should remain EBlock");
		}
	}

	static function testBeepRuntimeHardening():Void {
		var i32 = TInt(32);
		var fn:IrField = {
			name: "run",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], i32),
			kind: IFKMethod({args: [], retTy: i32, body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), i32)), TVoid), span: span(0, 2)}),
			init: null,
			declOrder: 0,
			span: span(0, 2)
		};
		var cls:IrClassDecl = {
			typeId: 990,
			fullName: "beep.Demo",
			pack: ["beep"],
			name: "Demo",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [fn],
			declOrder: 0,
			span: span(0, 1)
		};
		var prog = mkBaseProgram("__beep_builtins__", [IDClass(cls)]);
		var out = emitProgram(prog);
		assert(out.res.ok, "beep builtins pipeline succeeds: " + out.res.failureReason);
		var beepTs = out.sink.get("beep_builtins.ts");
		assert(beepTs != null, "emits beep_builtins.ts for __beep_builtins__");
		if (beepTs != null) {
			// No built-in prototype monkey-patching.
			assert(beepTs.indexOf("Uint8Array.prototype") < 0, "no Uint8Array.prototype monkey-patch");
			assert(beepTs.indexOf("String.prototype") < 0, "no String.prototype monkey-patch");
			assert(beepTs.indexOf("Number.prototype") < 0, "no Number.prototype monkey-patch");
			assert(beepTs.indexOf("BigInt.prototype") < 0, "no BigInt.prototype monkey-patch");
			assert(beepTs.indexOf("Set.prototype") < 0, "no Set.prototype monkey-patch");
			assert(beepTs.indexOf("Map.prototype") < 0, "no Map.prototype monkey-patch");
			assert(beepTs.indexOf("(Set as any).new") < 0, "no Set.new monkey-patch");
			assert(beepTs.indexOf("(Map as any).new") < 0, "no Map.new monkey-patch");

			// Unsigned u32le and u32leAt preserve values >= 0x80000000.
			assert(beepTs.indexOf("getUint32(0, true) >>> 0") >= 0, "u32le/u32leAt use unsigned >>> 0");
			assert(beepTs.indexOf("getUint32(0, true) | 0") < 0, "u32le/u32leAt do not truncate with | 0");

			// IntOps.tryFrom and Int64Ops.tryFrom enforce upper bounds.
			assert(beepTs.indexOf("v >= 0 && v <= 2147483647") >= 0, "IntOps.tryFrom checks upper bound 2147483647");
			assert(beepTs.indexOf("v >= 0n && v <= 9223372036854775807n") >= 0, "Int64Ops.tryFrom checks upper bound");

			// IntOps.from and Int64Ops.from do not silently return 0 on invalid inputs.
			assert(beepTs.indexOf("throw new RangeError(\"IntOps.from:") >= 0, "IntOps.from rejects out-of-range/NaN");
			assert(beepTs.indexOf("throw new TypeError(\"IntOps.from:") >= 0, "IntOps.from rejects non-numeric");
			assert(beepTs.indexOf("throw new RangeError(\"Int64Ops.from:") >= 0, "Int64Ops.from rejects out-of-range");
			assert(beepTs.indexOf("throw new TypeError(\"Int64Ops.from:") >= 0, "Int64Ops.from rejects non-numeric");
		}

		// Lvalue caching: TENonNullAssert and TENullishCoalesce unwrap in cacheLvalueOnce,
		// and statement-position Float32 BOAssignOp / UOIncrement / UODecrement hoist temporaries once.
		brbr.targets.ts.lower.TsLowerExpr.setBeepFloatRoleMode(true);
		var f32 = TFloat(FRValue);
		var arrF32 = TClass("Array", [f32]);
		var getArrV = mkVar(9910, "getArr", TFn([], arrF32), false);
		var getIdxV = mkVar(9911, "getIdx", TFn([], i32), false);
		var arrExpr = mkExpr(EArray(
			mkExpr(ECall(mkExpr(ELocal(getArrV), TFn([], arrF32)), []), arrF32),
			mkExpr(ECall(mkExpr(ELocal(getIdxV), TFn([], i32)), []), i32)
		), f32);
		var lvFn = mkStaticMethod(
			"f32LvOps",
			[getArrV, getIdxV],
			TVoid,
			mkExpr(EBlock([
				mkExpr(EBinOp(BOAssignOp(BOAdd), arrExpr, mkExpr(EConst(ICFloat("1.5")), f32)), f32),
				mkExpr(EUnOp(UOIncrement, true, arrExpr), f32),
				mkExpr(EUnOp(UODecrement, false, arrExpr), f32)
			]), TVoid)
		);
		var lvCls:IrClassDecl = {
			typeId: 991,
			fullName: "demo.F32Lv",
			pack: ["demo"],
			name: "F32Lv",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [lvFn],
			declOrder: 0,
			span: span(0, 1)
		};
		var lvOut = emitProgram(mkBaseProgram("demo.F32Lv", [mkExternClass(9901, "Array", ["T"]), IDClass(lvCls)]));
		brbr.targets.ts.lower.TsLowerExpr.setBeepFloatRoleMode(false);
		assert(lvOut.res.ok, "f32 lvalue pipeline succeeds: " + lvOut.res.failureReason);
		var lvTs = lvOut.sink.get("demo/F32Lv.ts");
		assert(lvTs != null, "emits demo/F32Lv.ts");
		if (lvTs != null) {
			var getArrCalls = lvTs.split("getArr()").length - 1;
			var getIdxCalls = lvTs.split("getIdx()").length - 1;
			assert(getArrCalls == 3, "statement Float32 +=, ++, -- evaluate getArr() once each (3 total), got " + getArrCalls + " in:\n" + lvTs);
			assert(getIdxCalls == 3, "statement Float32 +=, ++, -- evaluate getIdx() once each (3 total), got " + getIdxCalls + " in:\n" + lvTs);
		}
		var tsF32 = brbr.tast.CoreAst.floatType(32, FRValue);
		var nnBase = brbr.tast.CoreAst.mkExpr(ECall(TCTFreeFunc("getArr", null), []), TTyExt(brbr.targets.ts.ast.TsExt.TsTyExt.TTUnknown), span(0, 1));
		var nnIdx = brbr.tast.CoreAst.mkExpr(ECall(TCTFreeFunc("getIdx", null), []), TTyScalar(TSInt32), span(0, 1));
		var nnRaw = brbr.tast.CoreAst.mkExpr(
			EExt(brbr.targets.ts.ast.TsExt.TsExprExt.TENonNullAssert(brbr.tast.CoreAst.mkExpr(EIndex(nnBase, nnIdx), TTyNullable(tsF32), span(0, 1)))),
			tsF32,
			span(0, 1)
		);
		var nnPre = [];
		var nnCached = brbr.targets.ts.lower.TsLowerExpr.cacheLvalueOnce(nnRaw, nnPre, span(0, 1));
		assert(nnPre.length == 2, "cacheLvalueOnce hoists base+idx through TENonNullAssert, got " + nnPre.length);
		assert(switch (nnCached.kind) { case EExt(brbr.targets.ts.ast.TsExt.TsExprExt.TENonNullAssert({kind: EIndex({kind: EIdent(_)}, {kind: EIdent(_)})})): true; case _: false; }, "cacheLvalueOnce re-wraps TENonNullAssert around cached EIndex");

		var ncRaw = brbr.tast.CoreAst.mkExpr(
			EExt(brbr.targets.ts.ast.TsExt.TsExprExt.TENullishCoalesce(
				brbr.tast.CoreAst.mkExpr(EIndex(nnBase, nnIdx), TTyNullable(tsF32), span(0, 1)),
				brbr.tast.CoreAst.mkExpr(ELit(TLFloat("0", 32)), tsF32, span(0, 1))
			)),
			tsF32,
			span(0, 1)
		);
		var ncPre = [];
		var ncCached = brbr.targets.ts.lower.TsLowerExpr.cacheLvalueOnce(ncRaw, ncPre, span(0, 1));
		assert(ncPre.length == 2, "cacheLvalueOnce hoists base+idx through TENullishCoalesce, got " + ncPre.length);
		assert(switch (ncCached.kind) { case EExt(brbr.targets.ts.ast.TsExt.TsExprExt.TENullishCoalesce({kind: EIndex({kind: EIdent(_)}, {kind: EIdent(_)})}, _)): true; case _: false; }, "cacheLvalueOnce re-wraps TENullishCoalesce around cached EIndex");

		var i32Ir = bir.IrType.TInt(32);
		var arrIr = bir.IrType.TClass("Array", [i32Ir]);
		var mkCompElem = function():bir.IrExpr {
			var iterV:bir.IrVar = {id: 9001, name: "i", ty: i32Ir, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: span(0, 1)};
			return {
				kind: ERangeFor(
					iterV,
					{kind: EConst(ICInt(0)), ty: i32Ir, floatRole: FRNone, useMode: UMRead, span: span(0, 1)},
					{kind: EConst(ICInt(3)), ty: i32Ir, floatRole: FRNone, useMode: UMRead, span: span(0, 1)},
					{kind: ELocal(iterV), ty: i32Ir, floatRole: FRNone, useMode: UMRead, span: span(0, 1)}
				),
				ty: i32Ir,
				floatRole: FRNone,
				useMode: UMRead,
				span: span(0, 1)
			};
		};
		var compLowerExpr = function(e:bir.IrExpr) {
			return switch (e.kind) {
				case ERangeFor(v, _, _, _):
					brbr.tast.CoreAst.mkExpr(EBlockExpr([SForRange(v.name, brbr.tast.CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), span(0, 1)), brbr.tast.CoreAst.mkExpr(ELit(TLInt("3", 32, true)), TTyScalar(TSInt32), span(0, 1)), false, [SExpr(brbr.tast.CoreAst.mkExpr(EIdent(v.name), TTyScalar(TSInt32), span(0, 1)), span(0, 1))], span(0, 1))], null), TTyScalar(TSInt32), span(0, 1));
				case _:
					brbr.tast.CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), span(0, 1));
			};
		};
		var compLowerType = function(t:bir.IrType) return brbr.tast.CoreAst.arrayType(TTyScalar(TSInt32), false);
		var c1 = brbr.targets.ts.lower.TsLowerExpr.lowerArrayDecl([mkCompElem()], arrIr, span(0, 1), compLowerExpr, compLowerType);
		var c2 = brbr.targets.ts.lower.TsLowerExpr.lowerArrayDecl([mkCompElem()], arrIr, span(0, 1), compLowerExpr, compLowerType);
		var c1Text = brbr.targets.ts.ast.TsPrinterExpr.printExpr(c1);
		var c2Text = brbr.targets.ts.ast.TsPrinterExpr.printExpr(c2);
		assert(c1Text != c2Text && c1Text.indexOf("__comp_") >= 0 && c2Text.indexOf("__comp_") >= 0, "lowerArrayDecl emits distinct __comp_ accumulator names: " + c1Text + " vs " + c2Text);
	}

	static function testTypedefComparatorSafetyAndRecursion():Void {
		var sp = span(0, 1);
		var intTy = bir.IrTypes.IrType.TInt(32);
		var strTy = bir.IrTypes.IrType.TString;
		var fnTy = bir.IrTypes.IrType.TFn([{name: "x", ty: intTy, isOptional: false}], intTy);
		var nonDataCls:bir.IrAst.IrClassDecl = {
			typeId: 9101,
			name: "Handle",
			fullName: "demo.Handle",
			pack: ["demo"],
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
			statics: [],
			declOrder: 0,
			span: sp
		};
		var payloadEnum:bir.IrAst.IrEnumDecl = {
			typeId: 9102,
			name: "Msg",
			fullName: "demo.Msg",
			pack: ["demo"],
			metaFlags: 0,
			meta: [],
			reprRole: RRPlainClass,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Empty", index: 0, declOrder: 0, args: [], ty: TEnum("demo.Msg", []), span: sp},
				{name: "Val", index: 1, declOrder: 1, args: [mkVar(9110, "n", intTy, false)], ty: TEnum("demo.Msg", []), span: sp}
			],
			declOrder: 1,
			span: sp
		};
		var fnRec:bir.IrAst.IrTypedefDecl = {
			typeId: 9103,
			name: "WithFn",
			fullName: "demo.WithFn",
			pack: ["demo"],
			metaFlags: 0,
			meta: [],
			typeParams: [],
			target: TAnon(9103, [{name: "cb", ty: fnTy, isOptional: false, isFinal: false}]),
			declOrder: 2,
			span: sp
		};
		var objRec:bir.IrAst.IrTypedefDecl = {
			typeId: 9104,
			name: "WithObj",
			fullName: "demo.WithObj",
			pack: ["demo"],
			metaFlags: 0,
			meta: [],
			typeParams: [],
			target: TAnon(9104, [{name: "h", ty: TClass("demo.Handle", []), isOptional: false, isFinal: false}]),
			declOrder: 3,
			span: sp
		};
		var resRec:bir.IrAst.IrTypedefDecl = {
			typeId: 9105,
			name: "WithRes",
			fullName: "demo.WithRes",
			pack: ["demo"],
			metaFlags: 0,
			meta: [],
			typeParams: [],
			target: TAnon(9105, [{name: "r", ty: TEnum("std.Result", [intTy, strTy]), isOptional: false, isFinal: false}]),
			declOrder: 4,
			span: sp
		};
		var enumRec:bir.IrAst.IrTypedefDecl = {
			typeId: 9106,
			name: "WithMsg",
			fullName: "demo.WithMsg",
			pack: ["demo"],
			metaFlags: 0,
			meta: [],
			typeParams: [],
			target: TAnon(9106, [{name: "m", ty: TEnum("demo.Msg", []), isOptional: false, isFinal: false}]),
			declOrder: 5,
			span: sp
		};
		var tpT:bir.IrTypes.IrTypeParamInfo = {name: "T", ownerId: 9107, constraints: []};
		var tpE:bir.IrTypes.IrTypeParamInfo = {name: "E", ownerId: 9107, constraints: []};
		var resultEnum:bir.IrAst.IrEnumDecl = {
			typeId: 9107,
			name: "Result",
			fullName: "std.Result",
			pack: ["std"],
			metaFlags: bir.IrTypes.DeclMetaFlags.EXTERN,
			meta: [],
			reprRole: RRPlainClass,
			capFlags: 0,
			typeParams: [tpT, tpE],
			ctors: [
				{name: "Ok", index: 0, declOrder: 0, args: [mkVar(9111, "value", TParam(tpT), false)], ty: TEnum("std.Result", [TParam(tpT), TParam(tpE)]), span: sp},
				{name: "Err", index: 1, declOrder: 1, args: [mkVar(9112, "error", TParam(tpE), false)], ty: TEnum("std.Result", [TParam(tpT), TParam(tpE)]), span: sp}
			],
			declOrder: 6,
			span: sp
		};
		var out = emitProgram(mkBaseProgram("demo.CmpAudit", [
			IDClass(nonDataCls),
			IDEnum(payloadEnum),
			IDEnum(resultEnum),
			IDTypedef(fnRec),
			IDTypedef(objRec),
			IDTypedef(resRec),
			IDTypedef(enumRec)
		]));
		assert(out.res.ok, "typedef comparator audit emits cleanly: " + out.res.failureReason);
		var ts = out.sink.get("demo/CmpAudit.ts");
		assert(ts != null, "emits demo/CmpAudit.ts");
		if (ts != null) {
			assert(!contains(ts, "export function compareWithFn"), "skips compareWithFn for typedef with function field");
			assert(!contains(ts, "export function compareWithObj"), "skips compareWithObj for typedef with non-dataClass object field");
			assert(contains(ts, "export function compareWithRes"), "emits compareWithRes for typedef with Result<Int, String>");
			assert(contains(ts, "if (a.r.ok) {") && contains(ts, "(a.r as any).value") && contains(ts, "(a.r as any).error"), "compareWithRes compares Result payload value and error recursively");
			assert(contains(ts, "export function compareWithMsg"), "emits compareWithMsg for typedef with comparable payload enum");
			assert(contains(ts, "switch (a.m.tag) {") && contains(ts, 'case "Val": {') && contains(ts, "(a.m as any).n"), "compareWithMsg compares enum payload fields when tags match");
		}
	}

	static function testDottedNativeExternBinding():Void {
		var sp = span(0, 1);
		var dottedCls:IrClassDecl = {
			typeId: 9200,
			name: "Subtle",
			fullName: "ext.Subtle",
			pack: ["ext"],
			metaFlags: bir.IrTypes.DeclMetaFlags.EXTERN,
			meta: [{name: ":native", params: ['"crypto.subtle"']}],
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 0,
			span: sp
		};
		var plainCls:IrClassDecl = {
			typeId: 9201,
			name: "GlobalMath",
			fullName: "ext.GlobalMath",
			pack: ["ext"],
			metaFlags: bir.IrTypes.DeclMetaFlags.EXTERN,
			meta: [{name: ":native", params: ['"MyMath"']}],
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 1,
			span: sp
		};
		assert(brbr.targets.ts.ExternBindings.referenceName(dottedCls) == "Subtle", "dotted @:native falls back to cls.name as valid TS identifier");
		assert(brbr.targets.ts.ExternBindings.referenceName(plainCls) == "MyMath", "plain @:native keeps native identifier");
		var extMod:IrModule = {
			name: "ext.WebCrypto",
			filePath: "src/ext/WebCrypto.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(dottedCls), IDClass(plainCls)],
			dataTables: [],
			span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [extMod],
			mainModule: null,
			mainType: null
		};
		var view = new IrView(prog);
		var bindings = new brbr.targets.ts.ExternBindings();
		bindings.note("ext.WebCrypto", "Subtle");
		bindings.note("ext.WebCrypto", "MyMath");
		var ctx = new CompileContext(
			{targetName: "ts", outDir: "out/ts", sourceRoots: ["src"]},
			[]
		);
		var rendered = bindings.render("ext.WebCrypto", view, ctx);
		assert(contains(rendered, "export const Subtle = globalThis.crypto.subtle;"), "dotted @:native emits valid export const binding: " + rendered);
		assert(!contains(rendered, "export const crypto.subtle"), "dotted @:native never emits illegal dotted identifier: " + rendered);
		assert(contains(rendered, "export const MyMath = globalThis.MyMath;"), "plain @:native emits expected binding: " + rendered);
	}

	static function testTsBytesImpureOffsetSingleEval():Void {
		var sp = span(0, 1);
		var intTy = IrType.TInt(32);
		var bytesTy = IrType.TClass("std.Bytes", []);
		var dstVar = mkVar(1, "dst", bytesTy);
		var srcVar = mkVar(2, "src", bytesTy);
		var mkNextOff = function(label:String):IrExpr {
			return mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("app.BytesOff"), IrType.TClass("app.BytesOff", []), 1), label, true), TFn([], intTy), 1), []), intTy, 1);
		};
		var subCall = mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(srcVar), bytesTy, 1), "sub", false), TFn([{name: "pos", ty: intTy, isOptional: false}, {name: "len", ty: intTy, isOptional: false}], bytesTy), 1), [mkNextOff("subOff"), mkExpr(EConst(ICInt(2)), intTy, 1)]), bytesTy, 1);
		var blitCall = mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(dstVar), bytesTy, 1), "blit", false), TFn([{name: "pos", ty: intTy, isOptional: false}, {name: "src", ty: bytesTy, isOptional: false}, {name: "srcpos", ty: intTy, isOptional: false}, {name: "len", ty: intTy, isOptional: false}], IrType.TVoid), 1), [mkExpr(EConst(ICInt(0)), intTy, 1), mkExpr(ELocal(srcVar), bytesTy, 1), mkNextOff("blitOff"), mkExpr(EConst(ICInt(2)), intTy, 1)]), IrType.TVoid, 1);
		var fillCall = mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(dstVar), bytesTy, 1), "fill", false), TFn([{name: "pos", ty: intTy, isOptional: false}, {name: "len", ty: intTy, isOptional: false}, {name: "value", ty: intTy, isOptional: false}], IrType.TVoid), 1), [mkNextOff("fillOff"), mkExpr(EConst(ICInt(2)), intTy, 1), mkExpr(EConst(ICInt(7)), intTy, 1)]), IrType.TVoid, 1);
		var cls:IrClassDecl = {
			typeId: 888,
			name: "BytesOff",
			fullName: "app.BytesOff",
			pack: ["app"],
			classKind: CKNormal,
			meta: [],
			metaFlags: 0,
			capFlags: 0,
			reprRole: RRPlainClass,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [
				{name: "subOff", ty: TFn([], intTy), meta: [], isPublic: true, isStatic: true, isFinal: false, isInline: false, isOverride: false, isExtern: false, kind: IFKMethod({args: [], retTy: intTy, body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy, 1)), intTy, 1), span: sp}), init: null, declOrder: 0, span: sp},
				{name: "blitOff", ty: TFn([], intTy), meta: [], isPublic: true, isStatic: true, isFinal: false, isInline: false, isOverride: false, isExtern: false, kind: IFKMethod({args: [], retTy: intTy, body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy, 1)), intTy, 1), span: sp}), init: null, declOrder: 1, span: sp},
				{name: "fillOff", ty: TFn([], intTy), meta: [], isPublic: true, isStatic: true, isFinal: false, isInline: false, isOverride: false, isExtern: false, kind: IFKMethod({args: [], retTy: intTy, body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy, 1)), intTy, 1), span: sp}), init: null, declOrder: 2, span: sp},
				{name: "run", ty: TFn([{name: "dst", ty: bytesTy, isOptional: false}, {name: "src", ty: bytesTy, isOptional: false}], bytesTy), meta: [], isPublic: true, isStatic: true, isFinal: false, isInline: false, isOverride: false, isExtern: false, kind: IFKMethod({
					args: [dstVar, srcVar],
					retTy: bytesTy,
					body: mkExpr(EBlock([blitCall, fillCall, mkExpr(EReturn(subCall), bytesTy, 1)]), bytesTy, 1),
					span: sp
				}), init: null, declOrder: 3, span: sp}
			],
			declOrder: 1,
			span: sp
		};
		var mod:IrModule = {
			name: "app.BytesOff",
			filePath: "src/app/BytesOff.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]}, []);
		TsCompiler.emit(new IrView({formatVersion: 1, modules: [mod], mainModule: null, mainType: null}), ctx, sink);
		var emitted = sink.get("app/BytesOff.ts");
		assert(emitted != null, "emits app/BytesOff.ts");
		if (emitted != null) {
			for (fn in ["subOff()", "blitOff()", "fillOff()"]) {
				var p1 = emitted.indexOf("BytesOff." + fn);
				// Note: static definition is `static subOff():`, call is `BytesOff.subOff()`
				var p2 = p1 >= 0 ? emitted.indexOf("BytesOff." + fn, p1 + 1) : -1;
				assert(p1 >= 0 && p2 < 0, "TS Bytes evaluates impure offset " + fn + " once: " + emitted);
			}
		}
	}
}

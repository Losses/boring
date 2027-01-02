package brbr;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataKind;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CastKind;
import bir.IrTypes.CapFlags;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.Pipeline;
import brbr.policy.AssignTargetPlan;
import brbr.policy.ComparatorPlan;
import brbr.policy.Destination;
import brbr.policy.FloatPrecision;
import brbr.policy.FloatPrecisionPolicy;
import brbr.policy.FusionPlan;
import brbr.policy.LoweredValue;
import brbr.policy.PlacePlan;
import brbr.policy.PlaceWritePolicy;
import brbr.policy.PolicyQueries;
import brbr.policy.SemanticPolicy;
import brbr.policy.ValueTypePlan;
import brbr.policy.VarFusionPlan;
import brbr.targets.rust.RustStaticRealization;
import brbr.targets.rust.passes.RustMutInferPass;

/**
 * Self-contained test suite for `packages/brbr` covering:
 * - IrView (symbol/module/pos/assignability/structUnifiesWith/dataTable)
 * - CompileContext (diagnostics/defines/targetConfig)
 * - EmitSink (write/get/sortedPaths/replace)
 * - Pipeline (verify -> passes -> backend -> sink, abort on error)
 * - HostIo.parentDir
 * - All 13 migrated policy modules against real bir.IrProgram fixtures
 */
class BrbrTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}


	public static function main():Void {
		testIrView();
		testCompileContext();
		testEmitSinkAndHostIo();
		testPipeline();
		testSemanticPolicy();
		testFloatPrecisionAndPolicy();
		testPlaceWriteAndPlacePlan();
		testAssignTargetPlan();
		testComparatorPlan();
		testPolicyQueriesAndStructUnify();
		testFusionAndVarFusionPlans();
		testValueTypeLoweredDestination();
		testStreamDecoder();
		testWu08RustClassificationAndMutInfer();
		testRustPlaceBorrowThisMutationGuards();
		testTsAdapterEnumDefaultFields();
		testPackageArtifactsTarOctal();
		testBeepVmAutoLinkRemapTypeParams();

		HostIo.printLine("BrbrTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "BrbrTests failed: " + Std.string(failed);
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

	static function span(fileIdx:Int, line:Int, start:Int, end:Int):IrSpan {
		return {
			fileIdx: fileIdx,
			start: start,
			end: end,
			line: line,
			col: 1
		};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, line:Int = 1):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: span(0, line, line * 10, line * 10 + 5),
			floatRole: FRNone,
			useMode: UMRead
		};
	}

	static function mkVar(id:Int, name:String, ty:IrType):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: true,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: span(0, 1, 0, 1)
		};
	}

	static function mkFixtureProgram():IrProgram {
		var pointFields:Array<IrAnonField> = [
			{name: "x", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "y", ty: TFloat(FRValue), isOptional: false, isFinal: false}
		];
		var pointTypedef:IrTypedefDecl = {
			typeId: 10,
			fullName: "sample.Point",
			pack: ["sample"],
			name: "Point",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [],
			target: TAnon(10, pointFields),
			declOrder: 0,
			span: span(0, 5, 40, 80)
		};
		var coordTypedef:IrTypedefDecl = {
			typeId: 11,
			fullName: "sample.Coord",
			pack: ["sample"],
			name: "Coord",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [],
			target: TAnon(11, pointFields),
			declOrder: 1,
			span: span(0, 10, 90, 130)
		};
		var colorEnum:IrEnumDecl = {
			typeId: 20,
			fullName: "sample.Color",
			pack: ["sample"],
			name: "Color",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: TEnum("sample.Color", []), declOrder: 0, span: span(0, 15, 140, 145)},
				{name: "Green", index: 1, args: [], ty: TEnum("sample.Color", []), declOrder: 1, span: span(0, 16, 146, 152)}
			],
			declOrder: 2,
			span: span(0, 14, 135, 160)
		};
		var payloadEnum:IrEnumDecl = {
			typeId: 21,
			fullName: "sample.Shape",
			pack: ["sample"],
			name: "Shape",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Circle", index: 0, args: [mkVar(1, "r", TFloat(FRValue))], ty: TEnum("sample.Shape", []), declOrder: 0, span: span(0, 19, 170, 185)}
			],
			declOrder: 3,
			span: span(0, 18, 165, 190)
		};
		var optField:IrField = {
			name: "label",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TNull(TString),
			kind: IFKVar(true, false),
			init: null,
			declOrder: 0,
			span: span(0, 23, 200, 215)
		};
		var arrField:IrField = {
			name: "tags",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TAbstract("std.ReadOnlyArray", [TString], TClass("Array", [TString])),
			kind: IFKVar(true, false),
			init: null,
			declOrder: 1,
			span: span(0, 24, 216, 235)
		};
		var nullArrField:IrField = {
			name: "scores",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TNull(TAbstract("std.ReadOnlyArray", [TInt(32)], TClass("Array", [TInt(32)]))),
			kind: IFKVar(true, false),
			init: null,
			declOrder: 2,
			span: span(0, 25, 236, 260)
		};
		var toStrField:IrField = {
			name: "toString",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TString),
			kind: IFKMethod({
				args: [],
				retTy: TString,
				body: mkExpr(EReturn(mkExpr(EConst(ICString("item")), TString, 27)), TVoid, 27),
				span: span(0, 26, 261, 290)
			}),
			init: null,
			declOrder: 3,
			span: span(0, 26, 261, 290)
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
			declOrder: 4,
			span: span(0, 1, 0, 1)
		};
		var roArrayDecl:bir.IrAst.IrAbstractDecl = {
			typeId: 3,
			fullName: "std.ReadOnlyArray",
			implFullName: "std.ReadOnlyArray_Impl_",
			pack: ["std"],
			name: "ReadOnlyArray",
			meta: [],
			metaFlags: DeclMetaFlags.ABSTRACT,
			reprRole: RRAbstract,
			capFlags: CapFlags.NONE,
			typeParams: [{name: "T", ownerId: 3, constraints: []}],
			underlying: TClass("Array", [TParam({name: "T", ownerId: 3, constraints: []})]),
			fromTypes: [],
			toTypes: [],
			fields: [],
			statics: [],
			declOrder: 8,
			span: span(0, 1, 0, 1)
		};
		var itemClass:IrClassDecl = {
			typeId: 30,
			fullName: "sample.Item",
			pack: ["sample"],
			name: "Item",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRDataClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [optField, arrField, nullArrField, toStrField],
			statics: [],
			declOrder: 5,
			span: span(0, 22, 195, 295)
		};
		var excBase:IrClassDecl = {
			typeId: 40,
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
			declOrder: 6,
			span: span(0, 1, 0, 1)
		};
		var appExc:IrClassDecl = {
			typeId: 41,
			fullName: "sample.AppError",
			pack: ["sample"],
			name: "AppError",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: TClass("haxe.Exception", []),
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 7,
			span: span(0, 30, 300, 320)
		};
		var mod:IrModule = {
			name: "sample.Types",
			fileIdx: 0,
			filePath: "src/sample/Types.hx",
			imports: ["bir.IrTypes"],
			decls: [
				IDTypedef(pointTypedef),
				IDTypedef(coordTypedef),
				IDEnum(colorEnum),
				IDEnum(payloadEnum),
				IDClass(arrayDecl),
				IDAbstract(roArrayDecl),
				IDClass(itemClass),
				IDClass(excBase),
				IDClass(appExc)
			],
			dataTables: [
				{
					name: "sample_lut",
					kind: DKInts,
					intValues: [1, 2, 3],
					stringValues: [],
					floatValues: [],
					byteValues: [],
					declOrder: 0
				}
			],
			span: span(0, 1, 0, 320)
		};
		return {
			formatVersion: 1,
			modules: [mod],
			mainModule: "sample.Types",
			mainType: "sample.Item"
		};
	}

	static function testIrView():Void {
		var view = new IrView(mkFixtureProgram());
		assert(view.getType("sample.Point") != null, "IrView.getType finds typedef");
		assert(view.getTypeById(20) != null, "IrView.getTypeById finds enum");
		assert(view.getClass("sample.Item") != null, "IrView.getClass finds class");
		assert(view.getEnum("sample.Color") != null, "IrView.getEnum finds enum");
		assert(view.getTypedef("sample.Coord") != null, "IrView.getTypedef finds typedef");
		assert(view.getModule("sample.Types") != null, "IrView.getModule finds module");
		assert(view.getModuleDecls("sample.Types").length == 9, "IrView.getModuleDecls returns 9 decls");
		var dt = view.getDataTable("sample_lut");
		assert(dt != null && dt.intValues.length == 3, "IrView.getDataTable finds DATA table");
		var pos = view.getPosInfos(span(0, 12, 100, 120));
		assert(pos.file == "src/sample/Types.hx" && pos.line == 12 && pos.min == 100, "IrView.getPosInfos resolves span");
		assert(view.isAssignableTo(TInt(32), TFloat(FRValue)), "IrView.isAssignableTo allows Int -> Float");
		assert(!view.isAssignableTo(TFloat(FRValue), TInt(32)), "IrView.isAssignableTo rejects Float -> Int");
		assert(view.isNullable(TNull(TString)), "IrView.isNullable detects Null<String>");
		assert(IrView.hasMeta(view.getClass("sample.Item").meta, ":dataClass"), "IrView.hasMeta detects :dataClass");
	}

	static function testCompileContext():Void {
		var ctx = new CompileContext({targetName: "ts", outDir: "out/ts", sourceRoots: ["src"]});
		assert(!ctx.hasErrors(), "CompileContext starts clean");
		assert(!ctx.defined("float-precision"), "CompileContext define absent initially");
		ctx.setDefine("float-precision", "f32");
		assert(ctx.defined("float-precision"), "CompileContext.defined true after setDefine");
		assert(ctx.definedValue("float-precision") == "f32", "CompileContext.definedValue matches");
		ctx.warning("minor warning");
		assert(!ctx.hasErrors(), "CompileContext warning does not mark error");
		ctx.error("type mismatch");
		assert(ctx.hasErrors(), "CompileContext error marks hasErrors");
		ctx.fatalError("abort now");
		assert(ctx.hasFatal, "CompileContext.fatalError sets hasFatal");
		assert(ctx.countLevel(DLWarning) == 1 && ctx.countLevel(DLError) == 1 && ctx.countLevel(DLFatal) == 1, "CompileContext counts per level");
	}

	static function testEmitSinkAndHostIo():Void {
		var sink = new EmitSink();
		sink.write("b.ts", "export const b = 2;");
		sink.write("a.ts", "export const a = 1;");
		sink.write("b.ts", "export const b = 20;");
		assert(sink.count() == 2, "EmitSink replaces existing path");
		assert(sink.get("b.ts") == "export const b = 20;", "EmitSink returns updated content");
		var paths = sink.sortedPaths();
		assert(paths.length == 2 && paths[0] == "a.ts" && paths[1] == "b.ts", "EmitSink.sortedPaths deterministic");
		assert(HostIo.parentDir("out/ts/sample/Foo.ts") == "out/ts/sample", "HostIo.parentDir extracts directory");
		assert(HostIo.parentDir("Foo.ts") == "", "HostIo.parentDir empty for bare file");
	}

	static function testPipeline():Void {
		var prog = mkFixtureProgram();
		var ctx = new CompileContext({targetName: "ts", outDir: "out/ts", sourceRoots: ["src"]});
		var sink = new EmitSink();
		var order:Array<String> = [];
		var res = Pipeline.runToSink(
			prog,
			ctx,
			[
				{name: "pass1", run: function(v:IrView, c:CompileContext) { order.push("pass1:" + Std.string(v.allDeclsInOrder().length)); }},
				{name: "pass2", run: function(v:IrView, c:CompileContext) { order.push("pass2"); }}
			],
			{
				name: "dummy-ts",
				emit: function(v:IrView, c:CompileContext, s:EmitSink) {
					order.push("emit");
					s.write("index.ts", "// decls=" + Std.string(v.allDeclsInOrder().length));
				}
			},
			sink
		);
		assert(res.ok, "Pipeline.runToSink succeeds on valid program: " + res.failureReason);
		assert(res.emittedCount == 1 && sink.contains("index.ts"), "Pipeline emits expected artifact");
		assert(order.length == 3 && order[0] == "pass1:9" && order[1] == "pass2" && order[2] == "emit", "Pipeline executes sequentially");

		// Verify pipeline aborts on pass error without calling backend.
		var errCtx = new CompileContext({targetName: "ts", outDir: "out/ts", sourceRoots: ["src"]});
		var errSink = new EmitSink();
		var backendCalled = false;
		var errRes = Pipeline.runToSink(
			prog,
			errCtx,
			[
				{name: "fail-pass", run: function(v:IrView, c:CompileContext) { c.error("boom"); }}
			],
			{
				name: "never",
				emit: function(v:IrView, c:CompileContext, s:EmitSink) { backendCalled = true; }
			},
			errSink
		);
		assert(!errRes.ok && !backendCalled && errRes.errorCount == 1, "Pipeline aborts before backend on pass error");
	}

	static function testSemanticPolicy():Void {
		var ids = SemanticPolicy.entryIds();
		assert(ids.length == 30, "SemanticPolicy exposes all 30 rule IDs");
		var plan = SemanticPolicy.decide({
			sourceType: Handle("sample.Node", NonNull, false),
			sourceIdentity: LocalHandle,
			destinationContract: Param,
			useMode: HandleClone,
			moduleContext: {module: "sample.Node", unit: Lib, isCfgTest: false},
			facts: {
				identitySensitive: false,
				isInterface: false,
				isCrossThreadShared: false,
				lifetime: true,
				aliased: true,
				mutable: false,
				nullability: NonNull
			},
			capabilities: null
		});
		assert(plan.failureReason == "" && plan.role == ClassHandle, "SemanticPolicy decides ClassHandle");
		assert(plan.planKey == "plan:ClassHandle", "SemanticPolicy planKey matches role");

		var fnBase = Function([Copy], ImmutableValue, FnMut, [Handle("sample.Ctx", NonNull, false)]);
		var fnSame = Function([Copy], ImmutableValue, FnMut, [Handle("sample.Ctx", NonNull, false)]);
		var fnDiffArg = Function([ImmutableValue], ImmutableValue, FnMut, [Handle("sample.Ctx", NonNull, false)]);
		var fnDiffArgLen = Function([Copy, Copy], ImmutableValue, FnMut, [Handle("sample.Ctx", NonNull, false)]);
		var fnDiffRet = Function([Copy], Copy, FnMut, [Handle("sample.Ctx", NonNull, false)]);
		var fnDiffMut = Function([Copy], ImmutableValue, Fn, [Handle("sample.Ctx", NonNull, false)]);
		var fnDiffCap = Function([Copy], ImmutableValue, FnMut, [Copy]);
		var fnDiffCapLen = Function([Copy], ImmutableValue, FnMut, []);
		assert(SemanticPolicy.reprEquals(fnBase, fnSame), "SemanticPolicy reprEquals matches identical Function reprs");
		assert(!SemanticPolicy.reprEquals(fnBase, fnDiffArg), "SemanticPolicy reprEquals distinguishes Function arg types");
		assert(!SemanticPolicy.reprEquals(fnBase, fnDiffArgLen), "SemanticPolicy reprEquals distinguishes Function arg arity");
		assert(!SemanticPolicy.reprEquals(fnBase, fnDiffRet), "SemanticPolicy reprEquals distinguishes Function return type");
		assert(!SemanticPolicy.reprEquals(fnBase, fnDiffMut), "SemanticPolicy reprEquals distinguishes Function mutability");
		assert(!SemanticPolicy.reprEquals(fnBase, fnDiffCap), "SemanticPolicy reprEquals distinguishes Function capture types");
		assert(!SemanticPolicy.reprEquals(fnBase, fnDiffCapLen), "SemanticPolicy reprEquals distinguishes Function capture arity");
		assert(SemanticPolicy.reprEquals(Function(null, Copy, Fn, null), Function([], Copy, Fn, [])), "SemanticPolicy reprEquals handles null Function arrays defensively");
	}

	static function testFloatPrecisionAndPolicy():Void {
		var ctx = new CompileContext({targetName: "rust", outDir: "out/rust", sourceRoots: ["src"]});
		assert(!FloatPrecision.isF32(ctx), "FloatPrecision defaults to f64");
		ctx.setDefine("float-precision", "f32");
		assert(FloatPrecision.isF32(ctx), "FloatPrecision detects f32");

		var fpRes = FloatPrecisionPolicy.decide({
			target: "rust",
			precisionLane: F32,
			sourceType: "Float",
			operation: Arithmetic,
			context: CtxValue,
			destination: "field",
			accumulatorId: null,
			allowedOps: null,
			nodeId: "n1"
		});
		assert(fpRes.ok && fpRes.plan != null && fpRes.plan.storageType == "f32", "FloatPrecisionPolicy F32 value -> f32");

		var accRes = FloatPrecisionPolicy.decide({
			target: "rust",
			precisionLane: F32,
			sourceType: "Float",
			operation: Arithmetic,
			context: CtxAccumulator,
			destination: "local",
			accumulatorId: "sum0",
			allowedOps: null,
			nodeId: "n2"
		});
		assert(accRes.ok && accRes.plan != null && accRes.plan.storageType == "f64", "FloatPrecisionPolicy F32 accumulator stays f64");

		var tsCfg = CompileContext.forTarget("ts", "out/ts", ["src"]);
		assert(tsCfg.requiresFloatPrecisionCheck == true, "CompileContext.forTarget ts sets requiresFloatPrecisionCheck true");
		var tsCtx = new CompileContext(tsCfg, [{key: "float-precision", value: "f32"}]);
		assert(!FloatPrecision.checkTarget(tsCtx), "FloatPrecision.checkTarget rejects ts with f32");
		assert(tsCtx.diagnostics.length > 0
			&& tsCtx.diagnostics[0].message.indexOf("float-precision=f32 is not available on the TypeScript target") >= 0
			&& tsCtx.diagnostics[0].message.indexOf("number is binary64") >= 0,
			"FloatPrecision.checkTarget emits expected TypeScript f32 diagnostic");
	}

	static function testPlaceWriteAndPlacePlan():Void {
		var ruling = PlaceWritePolicy.writeTargetFor(Handle("sample.Box", NonNull, false), AssignSlot);
		assert(ruling.landing == AliasCheckRequired && ruling.needsAliasCheck, "PlaceWritePolicy AssignSlot on Handle requires alias check");
		var mutNullVal = PlaceWritePolicy.writeTargetFor(Nullable(Copy), MutateReferent);
		assert(mutNullVal.landing == Forbidden, "PlaceWritePolicy MutateReferent on Nullable(Copy) is Forbidden");
		var mutNullCol = PlaceWritePolicy.writeTargetFor(Nullable(Collection(Copy)), MutateReferent);
		assert(mutNullCol.landing == WritableWithWriteback, "PlaceWritePolicy MutateReferent on Nullable(Collection) agrees with SemanticPolicy UnwrapBorrow");
		var assignNullCol = PlaceWritePolicy.writeTargetFor(Nullable(Collection(Copy)), AssignSlot);
		assert(assignNullCol.landing == WritableWithWriteback && !assignNullCol.needsAliasCheck, "PlaceWritePolicy AssignSlot on Nullable(Collection) requires writeback");
		assert(!PlaceWritePolicy.aliasCheckRequiredFor(Nullable(Collection(Copy)), AssignSlot), "PlaceWritePolicy AssignSlot on Nullable(Collection) does not require alias check");
		var assignNullCopy = PlaceWritePolicy.writeTargetFor(Nullable(Copy), AssignSlot);
		assert(assignNullCopy.landing == Writable && !assignNullCopy.needsAliasCheck, "PlaceWritePolicy AssignSlot on Nullable(Copy) remains Writable");
		var sampleReprs:Array<ReprType> = [
			Handle("sample.Box", NonNull, false),
			Function([], Copy, FnMut, []),
			Nullable(Handle("sample.Box", NonNull, false)),
			Nullable(Copy),
			Nullable(Collection(Copy)),
			Copy,
			ImmutableValue,
			Collection(Copy),
			Static(Copy)
		];
		var sampleIntents:Array<AccessIntent> = [ReadValue, AssignSlot, MutateReferent];
		var allAgree = true;
		for (r in sampleReprs) {
			for (intent in sampleIntents) {
				var wt = PlaceWritePolicy.writeTargetFor(r, intent);
				if (wt.needsAliasCheck != PlaceWritePolicy.aliasCheckRequiredFor(r, intent)) {
					allAgree = false;
				}
			}
		}
		assert(allAgree, "PlaceWritePolicy writeTargetFor.needsAliasCheck agrees with aliasCheckRequiredFor across all reprs and intents");
		assert(PlaceWritePolicy.aliasCheckRequiredFor(Handle("sample.Box", NonNull, false), MutateReferent), "PlaceWritePolicy MutateReferent on Handle requires alias check");
		assert(PlaceWritePolicy.aliasCheckRequiredFor(Function([], Copy, FnMut, []), MutateReferent), "PlaceWritePolicy MutateReferent on Function requires alias check");
		assert(PlaceWritePolicy.aliasCheckRequiredFor(Nullable(Handle("sample.Box", NonNull, false)), MutateReferent), "PlaceWritePolicy MutateReferent on Nullable(Handle) requires alias check");
		assert(!PlaceWritePolicy.aliasCheckRequiredFor(Nullable(Copy), MutateReferent), "PlaceWritePolicy MutateReferent on Nullable(Copy) does not require alias check");
		assert(!PlaceWritePolicy.aliasCheckRequiredFor(Nullable(Collection(Copy)), MutateReferent), "PlaceWritePolicy MutateReferent on Nullable(Collection) does not require alias check");
		var vTarget = mkVar(101, "x", TInt(32));
		var vOther = mkVar(102, "y", TInt(32));
		var idFn = function(e:IrExpr):IrExpr return e;
		var blockedByCall = VarFusionPlan.plan([
			mkExpr(EVar(vTarget, null), TVoid),
			mkExpr(ECall(mkExpr(ELocal(vOther), TVoid), []), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vTarget), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))
		], idFn);
		assert(blockedByCall.length == 0, "VarFusionPlan blocks fusion across intervening call");
		var blockedBySelfRef = VarFusionPlan.plan([
			mkExpr(EVar(vTarget, null), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vTarget), TInt(32)), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vTarget), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))), TInt(32))
		], idFn);
		assert(blockedBySelfRef.length == 0, "VarFusionPlan blocks fusion when rhs mentions v");
		var allowedPure = VarFusionPlan.plan([
			mkExpr(EVar(vTarget, null), TVoid),
			mkExpr(EVar(vOther, mkExpr(EConst(ICInt(2)), TInt(32))), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vTarget), TInt(32)), mkExpr(EConst(ICInt(3)), TInt(32))), TInt(32))
		], idFn);
		assert(allowedPure.length == 1, "VarFusionPlan allows fusion across pure unrelated local binding");
		var blockedByInterveningDecl = VarFusionPlan.plan([
			mkExpr(EVar(vTarget, null), TVoid),
			mkExpr(EVar(vOther, mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
			mkExpr(
				EBinOp(
					BOAssign,
					mkExpr(ELocal(vTarget), TInt(32)),
					mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vOther), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))
				),
				TInt(32)
			)
		], idFn);
		assert(blockedByInterveningDecl.length == 0, "VarFusionPlan blocks fusion when rhs references intervening local decl");
		var badChain:PlacePlan = {
			root: "x",
			projections: [
				{kind: DetachedValueWithWriteback, text: ".copy()"},
				{kind: PreserveLocation, text: ".field"}
			],
			intent: AssignSlot,
			isPlace: false,
			writeback: null,
			verified: true
		};
		assert(PlaceWritePolicy.forbiddenProjectionCombo(badChain) != null, "PlaceWritePolicy catches P-28/F1 detached-then-project");
	}

	static function testAssignTargetPlan():Void {
		assert(AssignTargetPlan.lvalueConversionHit("items.clone()") == ".clone()", "AssignTargetPlan catches .clone()");
		assert(AssignTargetPlan.lvalueConversionHit("obj.borrow_mut().field") == null, "AssignTargetPlan allows borrow_mut() reader");
		var ctx = new CompileContext({targetName: "rust", outDir: "out/rust", sourceRoots: ["src"]});
		var localVar = mkVar(7, "x", TInt(32));
		var out = AssignTargetPlan.assignTarget(
			mkExpr(ELocal(localVar), TInt(32)),
			ctx,
			function(a, i) return "",
			function(e) return "",
			function(s, k, e) return "",
			function(v) return v.name,
			function(e, m) return ""
		);
		assert(out == "x" && !ctx.hasErrors(), "AssignTargetPlan accepts plain local");
	}

	static function testComparatorPlan():Void {
		var view = new IrView(mkFixtureProgram());
		var cls = view.getClass("sample.Item");
		var entries = ComparatorPlan.entries(cls, true, true);
		assert(entries.length == 3, "ComparatorPlan skips method fields and keeps 3 vars");
		var sawScalar = false;
		var sawRoArr = false;
		var sawNullArr = false;
		var i = 0;
		while (i < entries.length) {
			switch (entries[i].kind) {
				case NullableScalar(_): sawScalar = true;
				case ReadOnlyArrayField(_): sawRoArr = true;
				case NullableArray(_): sawNullArr = true;
				case PlainField:
			}
			i = i + 1;
		}
		assert(sawScalar && sawRoArr && sawNullArr, "ComparatorPlan classifies nullable scalar, ReadOnlyArray, and nullable ReadOnlyArray");
	}

	static function testPolicyQueriesAndStructUnify():Void {
		var view = new IrView(mkFixtureProgram());
		var excCls = view.getClass("sample.AppError");
		assert(PolicyQueries.exceptionDepth(excCls, view.symtab) == 1, "PolicyQueries.exceptionDepth finds haxe.Exception");
		assert(PolicyQueries.isParameterlessEnum(view.getEnum("sample.Color")), "PolicyQueries detects parameterless enum");
		assert(!PolicyQueries.isParameterlessEnum(view.getEnum("sample.Shape")), "PolicyQueries detects payload enum");
		assert(PolicyQueries.stdStringCategory(TInt(32), view.symtab) == IsInt, "PolicyQueries.stdStringCategory Int");
		assert(PolicyQueries.stdStringCategory(TClass("sample.Item", []), view.symtab) == IsRecordLike, "PolicyQueries.stdStringCategory dataClass");

		var litFields:Array<IrAnonField> = [
			{name: "x", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "y", ty: TInt(32), isOptional: false, isFinal: false}
		];
		var targetFields:Array<IrAnonField> = [
			{name: "x", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "y", ty: TFloat(FRValue), isOptional: false, isFinal: false}
		];
		assert(PolicyQueries.structUnifiesWith(litFields, targetFields, view.symtab), "PolicyQueries.structUnifiesWith delegates to bir.IrQueries and allows Int -> Float");
		var wrongFields:Array<IrAnonField> = [
			{name: "x", ty: TString, isOptional: false, isFinal: false},
			{name: "y", ty: TFloat(FRValue), isOptional: false, isFinal: false}
		];
		assert(!PolicyQueries.structUnifiesWith(wrongFields, targetFields, view.symtab), "PolicyQueries.structUnifiesWith rejects mismatched field type");
	}

	static function testFusionAndVarFusionPlans():Void {
		var arrVar = mkVar(1, "arr", TClass("Array", [TInt(32)]));
		var idxVar = mkVar(2, "i", TInt(32));
		var allocStmt = mkExpr(EVar(arrVar, mkExpr(ENew("Array", [TInt(32)], []), TClass("Array", [TInt(32)]))), TVoid);
		var storeStmt = mkExpr(
			EBinOp(
				BOAssign,
				mkExpr(EArray(mkExpr(ELocal(arrVar), arrVar.ty), mkExpr(ELocal(idxVar), idxVar.ty)), TInt(32)),
				mkExpr(ELocal(idxVar), TInt(32))
			),
			TInt(32)
		);
		var alloc = FusionPlan.allocOf([allocStmt, storeStmt], 0);
		assert(alloc != null && alloc.arr.id == 1, "FusionPlan.allocOf matches new Array<Int>()");
		var plan = FusionPlan.plan(alloc, {
			index: idxVar,
			start: mkExpr(EConst(ICInt(0)), TInt(32)),
			bound: mkExpr(EConst(ICInt(5)), TInt(32)),
			body: [storeStmt]
		});
		assert(plan != null && !plan.pushFill && plan.readsIndex && plan.steps.length == 1, "FusionPlan plans indexed store fill loop");

		var uninitVar = mkVar(3, "tmp", TInt(32));
		var decl = mkExpr(EVar(uninitVar, null), TVoid);
		var assign = mkExpr(EBinOp(BOAssign, mkExpr(ELocal(uninitVar), TInt(32)), mkExpr(EConst(ICInt(42)), TInt(32))), TInt(32));
		var fused = VarFusionPlan.plan([decl, assign], PolicyQueries.stripWrap);
		assert(fused.length == 1 && fused[0].declIdx == 0 && fused[0].assignIdx == 1, "VarFusionPlan pairs decl with first assign");

		var enumTagVar = mkVar(4, "tag", TInt(32));
		var enumDecl = mkExpr(EVar(enumTagVar, null), TVoid);
		var enumAssign = mkExpr(EBinOp(BOAssign, mkExpr(ELocal(enumTagVar), TInt(32)), mkExpr(EEnumIndex(mkExpr(ELocal(enumTagVar), TInt(32))), TInt(32))), TInt(32));
		var blockedByEnumIndex = VarFusionPlan.plan([enumDecl, enumAssign], PolicyQueries.stripWrap);
		assert(blockedByEnumIndex.length == 0, "VarFusionPlan blocks fusion when rhs mentions var in EEnumIndex");
	}

	static function testValueTypeLoweredDestination():Void {
		var lowered:Lowered = {
			text: "x",
			storage: "i32",
			presence: Present,
			errorDomain: null,
			unit: null,
			origin: "test",
			span: span(0, 1, 0, 1)
		};
		var dest:Destination = {
			type: TBool,
			admitsAbsence: false,
			role: Condition,
			errorSlot: null
		};
		assert(lowered.presence == Present && dest.role == Condition, "LoweredValue and Destination construct cleanly");

		var vtPlan = ValueTypePlan.planValueTypeSynthetic(
			mkExpr(EConst(ICInt(1)), TInt(32)),
			mkExpr(EConst(ICInt(1)), TInt(32)),
			{
				markedAbstractOfType: function(t) return null,
				localValues: function(e) return [],
				activeAbstract: function() return null,
				activeField: function(a, n) return null,
				activeFieldName: function() return null,
				isOperatorField: function(a, f) return false,
				binaryOperatorField: function(a, op) return null,
				unaryOperatorField: function(a, op) return null,
				stripValue: PolicyQueries.stripWrap,
				wrapNative: false
			}
		);
		assert(vtPlan.abstractDecl == null && vtPlan.kind == ValueTypeFallback, "ValueTypePlan returns fallback for unmarked type");
	}

	static function testStreamDecoder():Void {
		var prog = mkFixtureProgram();
		var jsonl = bir.BirCodec.encodeProgram(prog);

		var dec = bir.BirCodec.newProgramDecoder();
		var start = 0;
		var len = jsonl.length;
		var feedOk = true;
		while (start <= len && feedOk) {
			var nl = jsonl.indexOf("\n", start);
			var line = nl < 0 ? jsonl.substring(start, len) : jsonl.substring(start, nl);
			start = nl < 0 ? len + 1 : nl + 1;
			switch (dec.feedLine(line)) {
				case Err(msg):
					feedOk = false;
					assert(false, "BirStreamDecoder.feedLine failed: " + msg);
				case Ok(_):
			}
		}
		assert(feedOk, "BirStreamDecoder feeds all lines without error");
		switch (dec.finish()) {
			case Err(msg):
				assert(false, "BirStreamDecoder.finish failed: " + msg);
			case Ok(decoded):
				assert(decoded.modules.length == prog.modules.length, "BirStreamDecoder module count matches");
				assert(decoded.modules[0].decls.length == prog.modules[0].decls.length, "BirStreamDecoder decl count matches");
				assert(decoded.modules[0].dataTables.length == prog.modules[0].dataTables.length, "BirStreamDecoder dataTable count matches");
				assert(decoded.mainModule == prog.mainModule && decoded.mainType == prog.mainType, "BirStreamDecoder header fields match");
		}

		var incomplete = bir.BirCodec.newProgramDecoder();
		switch (incomplete.finish()) {
			case Err(_): assert(true, "BirStreamDecoder rejects missing header/end");
			case Ok(_): assert(false, "BirStreamDecoder should reject empty stream");
		}

		switch (HostIo.forEachLine("__nonexistent_brbr_stream_test__.bir.jsonl", function(_) return Ok(true))) {
			case Err(_): assert(true, "HostIo.forEachLine reports error for missing file");
			case Ok(_): assert(false, "HostIo.forEachLine should fail for missing file");
		}
	}

	static function testWu08RustClassificationAndMutInfer():Void {
		// Positive: pureReadOnly && allFieldsSendable always maps to ImmutableLazy
		assert(RustStaticRealization.classifyHostClass(true, true) == ImmutableLazy, "classifyHostClass(true, true) == ImmutableLazy");

		// Negative: mutable or non-Sendable host classes always map to ThreadAffine
		assert(RustStaticRealization.classifyHostClass(false, true) == ThreadAffine, "classifyHostClass(false, true) == ThreadAffine");
		assert(RustStaticRealization.classifyHostClass(true, false) == ThreadAffine, "classifyHostClass(true, false) == ThreadAffine");
		assert(RustStaticRealization.classifyHostClass(false, false) == ThreadAffine, "classifyHostClass(false, false) == ThreadAffine");

		// Positive: mutating methods return true
		assert(RustMutInferPass.isMutatingMethod("push"), "isMutatingMethod(push) == true");
		assert(RustMutInferPass.isMutatingMethod("pop"), "isMutatingMethod(pop) == true");
		assert(RustMutInferPass.isMutatingMethod("clear"), "isMutatingMethod(clear) == true");
		assert(RustMutInferPass.isMutatingMethod("insert"), "isMutatingMethod(insert) == true");
		assert(RustMutInferPass.isMutatingMethod("remove"), "isMutatingMethod(remove) == true");

		// Negative: read-only root methods return false
		assert(!RustMutInferPass.isMutatingMethod("len"), "isMutatingMethod(len) == false");
		assert(!RustMutInferPass.isMutatingMethod("get"), "isMutatingMethod(get) == false");
		assert(!RustMutInferPass.isMutatingMethod("contains"), "isMutatingMethod(contains) == false");
		assert(!RustMutInferPass.isMutatingMethod("size"), "isMutatingMethod(size) == false");
		assert(!RustMutInferPass.isMutatingMethod("unknown_query"), "isMutatingMethod(unknown_query) == false");
	}

	static function testRustPlaceBorrowThisMutationGuards():Void {
		var view = new IrView(mkFixtureProgram());
		var sp = span(0, 1, 0, 1);
		var itemTy = TClass("sample.Item", []);
		var intTy = TInt(32);
		var host:brbr.targets.rust.RustPlaceBorrow.PlaceBorrowHost = {
			symtab: view.symtab,
			substIds: [],
			optionNarrowingCount: 0,
			sharedClosureArrays: [],
			sharedClosureScalars: [],
			closureBoxedIds: [],
			captureOwnedStringCopies: [],
			f64AccumLocals: [],
			thisBindingName: "self",
			stripWrap: PolicyQueries.stripWrap,
			isNullType: function(t) return switch (t) { case TNull(_): true; case _: false; },
			isOwnedVecType: function(_) return false,
			isTypeCopy: function(_) return false,
			usesHandleIdentity: function(_) return false,
			narrowedSubject: function(_) return null,
			localName: function(v) return v.name,
			targetMentions: function(_, _) return false,
			receiverNeedsRcBorrow: function(_) return false,
			isBorrowedExpression: function(_) return false,
			readOnlyReceiverText: function(_) return "",
			renderExpr: function(_) return "expr"
		};

		var thisExpr = mkExpr(EConst(ICThis), itemTy, 1);
		var argField = mkExpr(EField(thisExpr, "data", false), itemTy, 1);
		var mutThis = mkExpr(EBinOp(BOAssign, mkExpr(EField(thisExpr, "count", false), intTy, 1), mkExpr(EConst(ICInt(1)), intTy, 1)), intTy, 1);

		// Baseline: pure read sibling allows borrowing this.data.
		var pureSib = mkExpr(EConst(ICInt(7)), intTy, 1);
		assert(
			brbr.targets.rust.RustPlaceBorrow.canBorrowStructRefPlaceArg(host, argField, [argField, pureSib], 0, 0, null),
			"canBorrowStructRefPlaceArg allows borrowing this.data with pure sibling"
		);

		// EMeta wrapping a mutation of this must return false.
		var metaMutSib = mkExpr(EMeta({name: ":keep", params: []}, mutThis), intTy, 1);
		assert(
			!brbr.targets.rust.RustPlaceBorrow.canBorrowStructRefPlaceArg(host, argField, [argField, metaMutSib], 0, 0, null),
			"canBorrowStructRefPlaceArg rejects EMeta-wrapped mutation of this"
		);

		// EBlock containing a mutation of this must return false.
		var blockMutSib = mkExpr(EBlock([mkExpr(EConst(ICInt(0)), intTy, 1), mutThis]), intTy, 1);
		assert(
			!brbr.targets.rust.RustPlaceBorrow.canBorrowStructRefPlaceArg(host, argField, [argField, blockMutSib], 0, 0, null),
			"canBorrowStructRefPlaceArg rejects EBlock containing mutation of this"
		);
	}

	static function testTsAdapterEnumDefaultFields():Void {
		var namedEnum:brbr.BeepSessionAdapters.AdapterScalarKind = ASKEnum("Outcome", "sample.Outcome", "sample.Mod", [
			{
				name: "Fail",
				index: 0,
				args: [
					{name: "code", ty: TInt(32), kind: ASKI32},
					{name: "", ty: TString, kind: ASKString}
				]
			}
		]);
		var ifaceDecl:IrClassDecl = {
			typeId: 1,
			fullName: "sample.ISess",
			pack: ["sample"],
			name: "ISess",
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
			declOrder: 1,
			span: span(0, 1, 0, 1)
		};
		var spec:brbr.BeepSessionAdapters.SessionAdapterSpec = {
			decl: ifaceDecl,
			moduleName: "sample.Mod",
			shortName: "ISess",
			fullName: "sample.ISess",
			adapterName: "ISessAdapter",
			factoryName: "instantiateISess",
			methods: [
				{
					name: "getOutcome",
					args: [],
					retTy: TEnum("sample.Outcome", []),
					retKind: namedEnum
				}
			],
			isInterface: true
		};
		var emitted = brbr.BeepSessionAdapters.emitTsAdapterClasses([spec]).join("\n");
		assert(emitted.indexOf("{ tag: \"Fail\", code: 0, v1: \"\" }") >= 0,
			"BeepSessionAdapters tsDefaultOf uses named enum args with vN fallback");
	}

	static function testPackageArtifactsTarOctal():Void {
		@:privateAccess {
			assert(brbr.PackageArtifacts.tarOctal(0, 11) == "00000000000", "tarOctal formats zero");
			assert(brbr.PackageArtifacts.tarOctal(493, 7) == "0000755", "tarOctal formats POSIX mode 0755");
			assert(brbr.PackageArtifacts.tarOctal(134217728, 11) == "01000000000", "tarOctal formats 2^27 without 32-bit decimal overflow");
			assert(brbr.PackageArtifacts.tarOctal(0x7fffffff, 11) == "17777777777", "tarOctal formats INT32_MAX without overflow");
		}
	}

	static function testBeepVmAutoLinkRemapTypeParams():Void {
		@:privateAccess {
			var tp:bir.IrTypes.IrTypeParamInfo = {
				name: "T",
				ownerId: 7,
				constraints: [TAnon(12, [])]
			};
			var remapped = brbr.BeepVmAutoLink.remapType(TParam(tp), 100);
			switch (remapped) {
				case TParam(info):
					assert(info.ownerId == 107, "remapType shifts TParam ownerId");
					switch (info.constraints[0]) {
						case TAnon(tid, _): assert(tid == 112, "remapType remaps TParam constraint typeId");
						case _: assert(false, "remapType preserves TParam constraint kind");
					}
				case _:
					assert(false, "remapType preserves TParam");
			}
			var cls:IrClassDecl = {
				typeId: 7,
				fullName: "lib.Box",
				pack: ["lib"],
				name: "Box",
				meta: [],
				metaFlags: DeclMetaFlags.NONE,
				reprRole: RRPlainClass,
				capFlags: CapFlags.NONE,
				classKind: CKNormal,
				typeParams: [tp],
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: [],
				declOrder: 0,
				span: span(0, 1, 0, 1)
			};
			var remappedCls = brbr.BeepVmAutoLink.remapClassDecl(cls, 100);
			assert(remappedCls.typeParams[0].ownerId == 107, "remapClassDecl shifts declaration typeParams ownerId");
		}
	}
}

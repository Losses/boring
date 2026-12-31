package brbr.targets.ts;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CapFlags;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.ReprRole;
import bir.IrTypes.ResultEscapeKind;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.passes.CommonPasses;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.Pipeline;

/**
 * End-to-end lowering tests for Beep-origin BIR programs targeting TypeScript.
 *
 * Verifies:
 * - VM-only `drop_local` / `move_local` metadata stripping
 * - `Float32` `Math.fround` narrowing with zero FMA contraction
 * - `ReadOnlyInt32View` / `ReadOnlySlice<T>` lowered to `readonly` view types
 *   (JS/TS lacks memory-page read-only hardware enforcement)
 * - Value-based `Result<T, E>` (`BoringResult<T, E>`) with zero `throw` on
 *   recoverable paths, and `panic` throwing an unrecoverable error
 * - `inout` lowered to non-escaping local single-element mutable `[T]` slots
 * - `match_variant` over ADTs and `IrDataTable` (`GraphemeData`) emission
 */
class TsBeepLowerTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		var args = HostIo.args();
		var emitDir:Null<String> = null;
		var i = 0;
		while (i < args.length) {
			if (args[i] == "--emit-dir" && i + 1 < args.length) {
				i = i + 1;
				emitDir = args[i];
			}
			i = i + 1;
		}
		var outDir = emitDir != null ? emitDir : "out/wu44-ts-test";
		var prog = buildBeepProgram();
		var res = emit(prog, outDir);
		assert(res.res.ok, "TS pipeline emit succeeded: " + res.res.failureReason);

		var coreTs = readEmitted(res.sink, "beep/Core.ts");
		assert(coreTs != null, "emitted beep/Core.ts");
		if (coreTs != null) {
			assert(!contains(coreTs, "drop_local"), "strips VM-only drop_local");
			assert(!contains(coreTs, "move_local"), "strips VM-only move_local");
			assert(contains(coreTs, "Math.fround("), "emits Math.fround for Float32");
			assert(!contains(coreTs, "fma("), "zero FMA contraction calls");
			assert(contains(coreTs, "readonly number[]"), "ReadOnlyInt32View lowered to readonly number[]");
			assert(contains(coreTs, "readonly string[]"), "ReadOnlySlice<String> lowered to readonly string[]");
			assert(contains(coreTs, "BoringResult<number, string>"), "Result lowered to BoringResult");
			assert(contains(coreTs, "x: [number]"), "inout param lowered to single-element mutable tuple");
			assert(contains(coreTs, "x[0]"), "inout param read/write dereferences slot 0");
			assert(contains(coreTs, "__inout_"), "inout call site allocates local mutable slot");
			assert(contains(coreTs, "__inout_base_"), "inout EArray/EField binds single-eval base temp");
			assert(contains(coreTs, "__inout_idx_"), "inout EArray binds single-eval index temp");
			assert(contains(coreTs, "__prev_0"), "postfix inc/dec uses unique __prev_0 temp");
			assert(contains(coreTs, "__prev_1"), "second postfix inc/dec uses unique __prev_1 temp");
			assert(contains(coreTs, "GraphemeData"), "emits GraphemeData table");
			assert(countThrow(coreTs) == 1, "only explicit panic emits throw (count=1)");
		}

		if (emitDir != null) {
			switch (res.sink.flushToDisk(emitDir)) {
				case Ok(_):
					assert(true, "flushed emitted TS files to " + emitDir);
				case Err(msg):
					assert(false, "failed to flush emitted TS files: " + msg);
			}
		}

		HostIo.printLine("TsBeepLowerTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "TsBeepLowerTests failed: " + Std.string(failed);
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

	static function countThrow(src:String):Int {
		var count = 0;
		var idx = 0;
		while (idx < src.length) {
			var found = src.indexOf("throw ", idx);
			if (found < 0) break;
			count = count + 1;
			idx = found + 6;
		}
		return count;
	}

	static function readEmitted(sink:EmitSink, rel:String):Null<String> {
		return sink.get(rel);
	}

	static function sp(line:Int = 1):IrSpan {
		return {
			fileIdx: 0,
			start: line * 10,
			end: line * 10 + 5,
			line: line,
			col: 1
		};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, ?role:FloatRole):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: sp(1),
			floatRole: role != null ? role : FRNone,
			useMode: UMRead
		};
	}

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = false, isInout:Bool = false):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: isInout,
			isCaptured: false,
			floatRole: FRNone,
			useMode: isInout ? UMMutBorrow : UMRead,
			span: sp(1),
			ownership: isInout ? OKInout : OKOwned
		};
	}

	static var methodOrder:Int = 0;

	static function mkStaticMethod(name:String, args:Array<IrVar>, retTy:IrType, body:IrExpr):IrField {
		var fnParams = [for (a in args) {name: a.name, ty: a.ty, isOptional: false}];
		var ord = methodOrder;
		methodOrder = methodOrder + 1;
		return {
			name: name,
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn(fnParams, retTy),
			kind: IFKMethod({args: args, retTy: retTy, body: body, span: sp(2)}),
			init: null,
			declOrder: ord,
			span: sp(2)
		};
	}

	static function emit(prog:IrProgram, outDir:String):{res:PipelineResult, sink:EmitSink} {
		var sink = new EmitSink();
		var ctx = new CompileContext(
			{
				targetName: "ts",
				outDir: outDir,
				sourceRoots: ["src"]
			},
			[
				{key: "runtime-import", value: "./runtime"},
				{key: "runtime-emit", value: "."}
			]
		);
		var res = Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), TsCompiler.backend(), sink);
		return {res: res, sink: sink};
	}

	static function buildBeepProgram():IrProgram {
		var f32Ty = TAbstract("std.Float32", [], TFloat(FRValue));
		var roInt32Ty = TAbstract("std.ReadOnlyInt32View", [], TClass("Array", [TInt(32)]));
		var roSliceStrTy = TAbstract("std.ReadOnlySlice", [TString], TClass("Array", [TString]));
		var resIntStrTy = TEnum("std.Result.Result", [TInt(32), TString]);
		var shapeTy = TEnum("beep.Shape", []);

		var shapeEnum:IrEnumDecl = {
			typeId: 200,
			name: "Shape",
			fullName: "beep.Shape",
			pack: ["beep"],
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{
					name: "Circle",
					index: 0,
					args: [mkVar(1, "radius", TInt(32))],
					ty: TFn([{name: "radius", ty: TInt(32), isOptional: false}], shapeTy),
					declOrder: 0,
					span: sp(10)
				},
				{
					name: "Square",
					index: 1,
					args: [mkVar(2, "side", TInt(32))],
					ty: TFn([{name: "side", ty: TInt(32), isOptional: false}], shapeTy),
					declOrder: 1,
					span: sp(11)
				}
			],
			declOrder: 0,
			span: sp(9)
		};

		// 1. drop_local & move_local stripped; value-based Result<Int, String>
		var xVar = mkVar(10, "x", TInt(32));
		var safeDivBody = mkExpr(EBlock([
			mkExpr(EIf(
				mkExpr(EBinOp(BOEq, mkExpr(ELocal(mkVar(11, "b", TInt(32))), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TBool),
				mkExpr(EReturn(
					mkExpr(ECall(
						mkExpr(EField(mkExpr(ETypeExpr("std.Result.Result"), resIntStrTy), "Err", true), TFn([{name: "e", ty: TString, isOptional: false}], resIntStrTy)),
						[mkExpr(EConst(ICString("div_by_zero")), TString)]
					), resIntStrTy)
				), TVoid),
				null
			), TVoid),
			mkExpr(EVar(xVar, mkExpr(EBinOp(BODiv, mkExpr(ELocal(mkVar(12, "a", TInt(32))), TInt(32)), mkExpr(ELocal(mkVar(11, "b", TInt(32))), TInt(32))), TInt(32))), TVoid),
			mkExpr(EMeta({name: "drop_local", params: ["x"]},
				mkExpr(EReturn(
					mkExpr(ECall(
						mkExpr(EField(mkExpr(ETypeExpr("std.Result.Result"), resIntStrTy), "Ok", true), TFn([{name: "v", ty: TInt(32), isOptional: false}], resIntStrTy)),
						[mkExpr(EMeta({name: "move_local", params: ["x"]}, mkExpr(ELocal(xVar), TInt(32))), TInt(32))]
					), resIntStrTy)
				), TVoid)
			), TVoid)
		]), TVoid);

		// 2. Float32 v1 mixed narrowing via Math.fround
		var f32Add = mkStaticMethod(
			"f32Add",
			[mkVar(20, "a", f32Ty), mkVar(21, "b", f32Ty)],
			f32Ty,
			mkExpr(EBlock([
				mkExpr(EReturn(
					mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(20, "a", f32Ty)), f32Ty), mkExpr(ELocal(mkVar(21, "b", f32Ty)), f32Ty)), f32Ty, FRValue)
				), TVoid)
			]), TVoid)
		);

		// 3. ReadOnlyInt32View & ReadOnlySlice<String>
		var sumView = mkStaticMethod(
			"sumView",
			[mkVar(30, "view", roInt32Ty)],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EReturn(
					mkExpr(EBinOp(
						BOAdd,
						mkExpr(EArray(mkExpr(ELocal(mkVar(30, "view", roInt32Ty)), roInt32Ty), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32)),
						mkExpr(EArray(mkExpr(ELocal(mkVar(30, "view", roInt32Ty)), roInt32Ty), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))
					), TInt(32))
				), TVoid)
			]), TVoid)
		);

		var firstSlice = mkStaticMethod(
			"firstSlice",
			[mkVar(31, "slice", roSliceStrTy)],
			TString,
			mkExpr(EBlock([
				mkExpr(EReturn(
					mkExpr(EArray(mkExpr(ELocal(mkVar(31, "slice", roSliceStrTy)), roSliceStrTy), mkExpr(EConst(ICInt(0)), TInt(32))), TString)
				), TVoid)
			]), TVoid)
		);

		// 4. inout param & call-site non-escaping slot
		var inoutParam = mkVar(40, "x", TInt(32), true, true);
		var bumpInout = mkStaticMethod(
			"bumpInout",
			[inoutParam, mkVar(41, "delta", TInt(32))],
			TVoid,
			mkExpr(EBlock([
				mkExpr(EBinOp(BOAssign,
					mkExpr(ELocal(inoutParam), TInt(32)),
					mkExpr(EBinOp(BOAdd, mkExpr(ELocal(inoutParam), TInt(32)), mkExpr(ELocal(mkVar(41, "delta", TInt(32))), TInt(32))), TInt(32))
				), TVoid)
			]), TVoid)
		);

		var nVar = mkVar(42, "n", TInt(32), true, false);
		var useInout = mkStaticMethod(
			"useInout",
			[mkVar(43, "start", TInt(32)), mkVar(44, "delta", TInt(32))],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EVar(nVar, mkExpr(ELocal(mkVar(43, "start", TInt(32))), TInt(32))), TVoid),
				mkExpr(ECall(
					mkExpr(EField(mkExpr(ETypeExpr("beep.Core"), TClass("beep.Core", [])), "bumpInout", true), TFn([{name: "x", ty: TInt(32), isOptional: false}, {name: "delta", ty: TInt(32), isOptional: false}], TVoid)),
					[mkExpr(EMeta({name: "inout", params: []}, mkExpr(ELocal(nVar), TInt(32))), TInt(32)), mkExpr(ELocal(mkVar(44, "delta", TInt(32))), TInt(32))]
				), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(nVar), TInt(32))), TVoid)
			]), TVoid)
		);

		// 5. match_variant over Shape enum
		var rBind = mkVar(51, "r", TInt(32));
		var sBind = mkVar(52, "s", TInt(32));
		var shapeAreaApprox = mkStaticMethod(
			"shapeMetric",
			[mkVar(50, "sh", shapeTy)],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(ESwitch(
					mkExpr(EEnumIndex(mkExpr(ELocal(mkVar(50, "sh", shapeTy)), shapeTy)), TInt(32)),
					[
						{
							values: [mkExpr(EConst(ICInt(0)), TInt(32))],
							body: mkExpr(EBlock([
								mkExpr(EVar(rBind, mkExpr(EEnumParameter(mkExpr(ELocal(mkVar(50, "sh", shapeTy)), shapeTy), "beep.Shape", "Circle", 0), TInt(32))), TVoid),
								mkExpr(EReturn(mkExpr(EBinOp(BOMul, mkExpr(ELocal(rBind), TInt(32)), mkExpr(EConst(ICInt(3)), TInt(32))), TInt(32))), TVoid)
							]), TVoid),
							span: sp(20)
						},
						{
							values: [mkExpr(EConst(ICInt(1)), TInt(32))],
							body: mkExpr(EBlock([
								mkExpr(EVar(sBind, mkExpr(EEnumParameter(mkExpr(ELocal(mkVar(50, "sh", shapeTy)), shapeTy), "beep.Shape", "Square", 0), TInt(32))), TVoid),
								mkExpr(EReturn(mkExpr(EBinOp(BOMul, mkExpr(ELocal(sBind), TInt(32)), mkExpr(ELocal(sBind), TInt(32))), TInt(32))), TVoid)
							]), TVoid),
							span: sp(21)
						}
					],
					mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
					true
				), TVoid)
			]), TVoid)
		);

		// 6. GraphemeData table lookup
		var graphemeLookup = mkStaticMethod(
			"graphemeTableAt",
			[mkVar(60, "idx", TInt(32))],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EReturn(
					mkExpr(EArray(mkExpr(EIdent_workaround_dataTable("GraphemeData"), TClass("Array", [TInt(32)])), mkExpr(ELocal(mkVar(60, "idx", TInt(32))), TInt(32))), TInt(32))
				), TVoid)
			]), TVoid)
		);

		// 7. Explicit unrecoverable panic
		var triggerPanic = mkStaticMethod(
			"triggerPanic",
			[mkVar(70, "msg", TString)],
			TVoid,
			mkExpr(EBlock([
				mkExpr(EThrow(mkExpr(ELocal(mkVar(70, "msg", TString)), TString)), TVoid)
			]), TVoid)
		);

		// 8. Float32 raw TFloat(FRValue): var init, assign, return, prefix/postfix inc/dec
		var f32RawTy = TFloat(FRValue);
		var f32AccVar = mkVar(80, "acc", f32RawTy, true, false);
		var f32BeforeVar = mkVar(81, "before", f32RawTy, false, false);
		var f32MixedNarrow = mkStaticMethod(
			"f32MixedNarrow",
			[mkVar(82, "a", f32RawTy), mkVar(83, "b", TFloat(FRAccumulator))],
			f32RawTy,
			mkExpr(EBlock([
				mkExpr(EVar(f32AccVar, mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(82, "a", f32RawTy)), f32RawTy, FRValue), mkExpr(ELocal(mkVar(83, "b", TFloat(FRAccumulator))), TFloat(FRAccumulator), FRAccumulator)), TFloat(FRAccumulator), FRAccumulator)), TVoid),
				mkExpr(EBinOp(BOAssign, mkExpr(ELocal(f32AccVar), f32RawTy, FRValue), mkExpr(EBinOp(BOMul, mkExpr(ELocal(f32AccVar), f32RawTy, FRValue), mkExpr(EConst(ICFloat("1.5")), TFloat(FRAccumulator), FRAccumulator)), TFloat(FRAccumulator), FRAccumulator)), TVoid),
				mkExpr(EVar(f32BeforeVar, mkExpr(EUnOp(UOIncrement, true, mkExpr(ELocal(f32AccVar), f32RawTy, FRValue)), f32RawTy, FRValue)), TVoid),
				mkExpr(EUnOp(UODecrement, false, mkExpr(ELocal(f32AccVar), f32RawTy, FRValue)), f32RawTy, FRValue),
				mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(f32BeforeVar), f32RawTy, FRValue), mkExpr(ELocal(f32AccVar), f32RawTy, FRValue)), TFloat(FRAccumulator), FRAccumulator)), TVoid)
			]), TVoid)
		);

		// 9. Nested lambda & local shadowing of outer inout parameter
		var outerIo = mkVar(90, "x", TInt(32), true, true);
		var lambdaParamX = mkVar(91, "x", TInt(32), false, false);
		var localShadowX = mkVar(92, "x", TInt(32), false, false);
		var fnLocal = mkVar(93, "f", TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32)), false, false);
		var tmpShadowVar = mkVar(94, "tmp", TInt(32), true, false);
		var inoutShadowTest = mkStaticMethod(
			"inoutShadowTest",
			[outerIo],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EVar(tmpShadowVar, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
				mkExpr(EVar(fnLocal, mkExpr(EFunction({
					args: [lambdaParamX],
					retTy: TInt(32),
					body: mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(lambdaParamX), TInt(32)), mkExpr(EConst(ICInt(100)), TInt(32))), TInt(32))), TVoid)
					]), TVoid),
					span: sp(30)
				}), TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32)))), TVoid),
				mkExpr(EBinOp(BOAssign,
					mkExpr(ELocal(outerIo), TInt(32)),
					mkExpr(ECall(mkExpr(ELocal(fnLocal), TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32))), [mkExpr(ELocal(outerIo), TInt(32))]), TInt(32))
				), TVoid),
				mkExpr(EBlock([
					mkExpr(EVar(localShadowX, mkExpr(EConst(ICInt(10)), TInt(32))), TVoid),
					mkExpr(EBinOp(BOAssign,
						mkExpr(ELocal(tmpShadowVar), TInt(32)),
						mkExpr(EBinOp(BOAdd, mkExpr(ELocal(localShadowX), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))
					), TVoid)
				]), TVoid),
				mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(outerIo), TInt(32)), mkExpr(ELocal(tmpShadowVar), TInt(32))), TInt(32))), TVoid)
			]), TVoid)
		);

		// 10. Side-effecting inout EArray argument evaluated strictly once
		var callsVar = mkVar(100, "calls", TInt(32), true, false);
		var arrVar = mkVar(101, "arr", TClass("Array", [TInt(32)]), true, false);
		var idxFn = mkStaticMethod(
			"bumpIdx",
			[mkVar(102, "c", TInt(32), true, true)],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EBinOp(BOAssign,
					mkExpr(ELocal(mkVar(102, "c", TInt(32), true, true)), TInt(32)),
					mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(102, "c", TInt(32), true, true)), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))
				), TVoid),
				mkExpr(EReturn(mkExpr(EConst(ICInt(1)), TInt(32))), TVoid)
			]), TVoid)
		);
		var inoutSideEffectOnce = mkStaticMethod(
			"inoutSideEffectOnce",
			[],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EVar(callsVar, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
				mkExpr(EVar(arrVar, mkExpr(EArrayDecl([
					mkExpr(EConst(ICInt(10)), TInt(32)),
					mkExpr(EConst(ICInt(20)), TInt(32))
				]), TClass("Array", [TInt(32)]))), TVoid),
				mkExpr(ECall(
					mkExpr(EField(mkExpr(ETypeExpr("beep.Core"), TClass("beep.Core", [])), "bumpInout", true), TFn([{name: "x", ty: TInt(32), isOptional: false}, {name: "delta", ty: TInt(32), isOptional: false}], TVoid)),
					[
						mkExpr(EArray(
							mkExpr(ELocal(arrVar), TClass("Array", [TInt(32)])),
							mkExpr(ECall(
								mkExpr(EField(mkExpr(ETypeExpr("beep.Core"), TClass("beep.Core", [])), "bumpIdx", true), TFn([{name: "c", ty: TInt(32), isOptional: false}], TInt(32))),
								[mkExpr(EMeta({name: "inout", params: []}, mkExpr(ELocal(callsVar), TInt(32))), TInt(32))]
							), TInt(32))
						), TInt(32)),
						mkExpr(EConst(ICInt(5)), TInt(32))
					]
				), TVoid),
				mkExpr(EReturn(mkExpr(EBinOp(BOAdd,
					mkExpr(EBinOp(BOMul, mkExpr(ELocal(callsVar), TInt(32)), mkExpr(EConst(ICInt(100)), TInt(32))), TInt(32)),
					mkExpr(EArray(mkExpr(ELocal(arrVar), TClass("Array", [TInt(32)])), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))
				), TInt(32))), TVoid)
			]), TVoid)
		);

		// 11. ECall form drop_local / move_local stripping
		var mvVar = mkVar(110, "v", TInt(32), false, false);
		var stripVmECalls = mkStaticMethod(
			"stripVmECalls",
			[mkVar(111, "n", TInt(32))],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EVar(mvVar, mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("beep.Core"), TTypeRef(TClass("beep.Core", []))), "move_local", true), TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32))), [mkExpr(ELocal(mkVar(111, "n", TInt(32))), TInt(32))]), TInt(32))), TVoid),
				mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("beep.Core"), TTypeRef(TClass("beep.Core", []))), "drop_local", true), TFn([{name: "x", ty: TInt(32), isOptional: false}], TVoid)), [mkExpr(ELocal(mvVar), TInt(32))]), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(mvVar), TInt(32))), TVoid)
			]), TVoid)
		);

		// 12. Multiple postfix ++ in same block generate unique __prev_0, __prev_1
		var pArr = mkVar(120, "a", TClass("Array", [TInt(32)]), true, false);
		var pFirst = mkVar(121, "p1", TInt(32), false, false);
		var pSecond = mkVar(122, "p2", TInt(32), false, false);
		var multiPostfixInc = mkStaticMethod(
			"multiPostfixInc",
			[],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EVar(pArr, mkExpr(EArrayDecl([
					mkExpr(EConst(ICInt(3)), TInt(32)),
					mkExpr(EConst(ICInt(7)), TInt(32))
				]), TClass("Array", [TInt(32)]))), TVoid),
				mkExpr(EVar(pFirst, mkExpr(EUnOp(UOIncrement, true, mkExpr(EArray(mkExpr(ELocal(pArr), TClass("Array", [TInt(32)])), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32))), TInt(32))), TVoid),
				mkExpr(EVar(pSecond, mkExpr(EUnOp(UOIncrement, true, mkExpr(EArray(mkExpr(ELocal(pArr), TClass("Array", [TInt(32)])), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))), TInt(32))), TVoid),
				mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(pFirst), TInt(32)), mkExpr(ELocal(pSecond), TInt(32))), TInt(32))), TVoid)
			]), TVoid)
		);

		// 13. Inheritance chain inout mask resolution (DerivedBox extends BaseBox)
		var baseBumpParam = mkVar(130, "x", TInt(32), true, true);
		var baseBoxCls:IrClassDecl = {
			typeId: 202,
			name: "BaseBox",
			fullName: "beep.BaseBox",
			pack: ["beep"],
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			fields: [{
				name: "bump",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([{name: "x", ty: TInt(32), isOptional: false}], TVoid),
				kind: IFKMethod({
					args: [baseBumpParam],
					retTy: TVoid,
					body: mkExpr(EBlock([
						mkExpr(EBinOp(BOAssign,
							mkExpr(ELocal(baseBumpParam), TInt(32)),
							mkExpr(EBinOp(BOAdd, mkExpr(ELocal(baseBumpParam), TInt(32)), mkExpr(EConst(ICInt(9)), TInt(32))), TInt(32))
						), TVoid)
					]), TVoid),
					span: sp(40)
				}),
				init: null,
				declOrder: 0,
				span: sp(40)
			}],
			statics: [],
			ctor: {
				name: "new",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], TVoid),
				kind: IFKMethod({args: [], retTy: TVoid, body: mkExpr(EBlock([]), TVoid), span: sp(39)}),
				init: null,
				declOrder: 0,
				span: sp(39)
			},
			declOrder: 2,
			span: sp(39)
		};
		var derivedBoxCls:IrClassDecl = {
			typeId: 203,
			name: "DerivedBox",
			fullName: "beep.DerivedBox",
			pack: ["beep"],
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: TClass("beep.BaseBox", []),
			interfaces: [],
			fields: [],
			statics: [],
			ctor: null,
			declOrder: 3,
			span: sp(45)
		};
		var derivedVar = mkVar(131, "d", TClass("beep.DerivedBox", []), false, false);
		var valVar = mkVar(132, "val", TInt(32), true, false);
		var useInheritedInout = mkStaticMethod(
			"useInheritedInout",
			[],
			TInt(32),
			mkExpr(EBlock([
				mkExpr(EVar(derivedVar, mkExpr(ENew("beep.DerivedBox", [], []), TClass("beep.DerivedBox", []))), TVoid),
				mkExpr(EVar(valVar, mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
				mkExpr(ECall(
					mkExpr(EField(mkExpr(ELocal(derivedVar), TClass("beep.DerivedBox", [])), "bump", false), TFn([{name: "x", ty: TInt(32), isOptional: false}], TVoid)),
					[mkExpr(ELocal(valVar), TInt(32))]
				), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(valVar), TInt(32))), TVoid)
			]), TVoid)
		);

		var coreCls:IrClassDecl = {
			typeId: 201,
			name: "Core",
			fullName: "beep.Core",
			pack: ["beep"],
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			fields: [],
			statics: [
				mkStaticMethod("safeDiv", [mkVar(12, "a", TInt(32)), mkVar(11, "b", TInt(32))], resIntStrTy, safeDivBody),
				f32Add,
				sumView,
				firstSlice,
				bumpInout,
				useInout,
				shapeAreaApprox,
				graphemeLookup,
				triggerPanic,
				f32MixedNarrow,
				inoutShadowTest,
				idxFn,
				inoutSideEffectOnce,
				stripVmECalls,
				multiPostfixInc,
				useInheritedInout
			],
			ctor: null,
			declOrder: 1,
			span: sp(1)
		};

		var graphemeTable:IrDataTable = {
			name: "GraphemeData",
			kind: DKInts,
			intValues: [0, 1, 2, 16, 255, 1024],
			stringValues: [],
			floatValues: [],
			byteValues: [],
			declOrder: 0
		};

		var resEnum:IrEnumDecl = {
			typeId: 199,
			name: "Result",
			fullName: "std.Result.Result",
			pack: ["std", "Result"],
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [
				{name: "T", ownerId: 199, constraints: []},
				{name: "E", ownerId: 199, constraints: []}
			],
			ctors: [
				{
					name: "Ok",
					index: 0,
					args: [mkVar(901, "value", TParam({name: "T", ownerId: 199, constraints: []}))],
					ty: TFn([{name: "value", ty: TParam({name: "T", ownerId: 199, constraints: []}), isOptional: false}], TEnum("std.Result.Result", [TParam({name: "T", ownerId: 199, constraints: []}), TParam({name: "E", ownerId: 199, constraints: []})])),
					declOrder: 0,
					span: sp(1)
				},
				{
					name: "Err",
					index: 1,
					args: [mkVar(902, "error", TParam({name: "E", ownerId: 199, constraints: []}))],
					ty: TFn([{name: "error", ty: TParam({name: "E", ownerId: 199, constraints: []}), isOptional: false}], TEnum("std.Result.Result", [TParam({name: "T", ownerId: 199, constraints: []}), TParam({name: "E", ownerId: 199, constraints: []})])),
					declOrder: 1,
					span: sp(2)
				}
			],
			declOrder: 0,
			span: sp(1)
		};

		var resMod:IrModule = {
			name: "std.Result",
			fileIdx: 0,
			filePath: "packages/std/Result.hx",
			imports: [],
			decls: [IDEnum(resEnum)],
			dataTables: [],
			span: sp(1)
		};

		var mkAbs = function(tid:Int, name:String, fullName:String, underlying:IrType, tparams:Array<bir.IrTypes.IrTypeParamInfo>, order:Int):bir.IrAst.IrAbstractDecl {
			return {
				typeId: tid,
				name: name,
				fullName: fullName,
				pack: ["std"],
				meta: [],
				metaFlags: DeclMetaFlags.NONE,
				reprRole: RRAbstract,
				capFlags: CapFlags.NONE,
				typeParams: tparams,
				underlying: underlying,
				fromTypes: [],
				toTypes: [],
				fields: [],
				statics: [],
				implFullName: null,
				declOrder: order,
				span: sp(1)
			};
		};
		var arrayStub:IrClassDecl = {
			typeId: 195,
			name: "Array",
			fullName: "Array",
			pack: [],
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [{name: "T", ownerId: 195, constraints: []}],
			superClass: null,
			interfaces: [],
			fields: [],
			statics: [],
			ctor: null,
			declOrder: 0,
			span: sp(1)
		};
		var stdMod:IrModule = {
			name: "std.BeepViews",
			fileIdx: 0,
			filePath: "packages/std/BeepViews.hx",
			imports: [],
			decls: [
				IDClass(arrayStub),
				IDAbstract(mkAbs(196, "Float32", "std.Float32", TFloat(FRValue), [], 1)),
				IDAbstract(mkAbs(197, "ReadOnlyInt32View", "std.ReadOnlyInt32View", TClass("Array", [TInt(32)]), [], 2)),
				IDAbstract(mkAbs(198, "ReadOnlySlice", "std.ReadOnlySlice", TClass("Array", [TParam({name: "T", ownerId: 198, constraints: []})]), [{name: "T", ownerId: 198, constraints: []}], 3))
			],
			dataTables: [],
			span: sp(1)
		};

		var mod:IrModule = {
			name: "beep.Core",
			fileIdx: 0,
			filePath: "packages/beep/src/beep/Core.beep",
			imports: [],
			decls: [IDEnum(shapeEnum), IDClass(baseBoxCls), IDClass(derivedBoxCls), IDClass(coreCls)],
			dataTables: [graphemeTable],
			span: sp(1)
		};

		return {
			formatVersion: 1,
			modules: [stdMod, resMod, mod],
			mainModule: "beep.Core",
			mainType: null,
			resultEscape: REValueResult
		};
	}

	static function EIdent_workaround_dataTable(name:String):IrExprKind {
		return EField(mkExpr(ETypeExpr("beep.Core"), TTypeRef(TClass("beep.Core", []))), name, true);
	}
}

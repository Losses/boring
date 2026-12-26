package brbr.targets.kotlin;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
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
 * End-to-end lowering tests for Beep-origin BIR programs targeting Kotlin/JVM.
 *
 * Verifies:
 * - VM-only `drop_local` / `move_local` stripping (`EMeta` and `ECall` forms)
 * - Chunked `IrDataTable` (`DKBytes` 128 KiB and `DKInts` > 512 elements) to
 *   stay under the JVM 64 KiB `<clinit>` bytecode limit
 * - `ReadOnlySlice<T>`, `ReadOnlyInt32View` (`java.nio.IntBuffer`), and
 *   `BytesView` (`java.nio.ByteBuffer`) backed by `asReadOnlyBuffer()`
 * - Value-based `Result<T, E>` (`BoringResult<T, E>`) with zero `throw` on
 *   recoverable paths, and `panic` throwing `RuntimeException`
 * - `Float32` `v1 mixed` narrowing with zero FMA contraction while preserving
 *   64-bit `Double`
 * - `inout` parameters lowered to `Array<T>` slots with single-evaluation
 *   hoisting, pass-through forwarding, and shadowing protection
 * - Implicit tail expression return on non-`Unit` functions
 */
class KotlinBeepLowerTests {
	static var passed:Int = 0;
	static var failed:Int = 0;
	static inline var LARGE_BYTES_LEN:Int = 131072; // 128 KiB (> 64 KiB <clinit> limit)
	static inline var LARGE_INTS_LEN:Int = 600; // > LARGE_ARRAY_CHUNK_SIZE (512)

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
		var outDir = emitDir != null ? emitDir : "out/wu45-kt-test";
		var prog = buildBeepProgram();
		var res = emit(prog, outDir);
		assert(res.res.ok, "Kotlin pipeline emit succeeded: " + res.res.failureReason);
		if (res.sink.count() == 0) {
			HostIo.printLine("Pipeline diags: " + Std.string(res.ctx.diagnostics.length));
			for (d in res.ctx.diagnostics) {
				HostIo.printLine("DIAG: " + Std.string(d));
			}
		}

		var coreKt = readEmitted(res.sink, "beep/Core.kt");
		if (coreKt == null) {
			var allKeys = res.sink.sortedPaths();
			HostIo.printLine("Emitted paths: " + allKeys.join(", "));
			for (k in allKeys) {
				if (StringTools.endsWith(k, "Core.kt")) {
					coreKt = readEmitted(res.sink, k);
					break;
				}
			}
		}
		assert(coreKt != null, "emitted beep/Core.kt");
		if (coreKt != null) {
			assert(!contains(coreKt, "drop_local"), "strips VM-only drop_local");
			assert(!contains(coreKt, "move_local"), "strips VM-only move_local");
			assert(!contains(coreKt, "fma("), "zero FMA contraction calls");
			assert(contains(coreKt, "object LargeBytesData"), "emits LargeBytesData object");
			assert(contains(coreKt, "private val data: ByteArray"), "DKBytes data field is private");
			assert(contains(coreKt, "private fun __chunk_0(): ByteArray"), "chunks DKBytes into __chunk_0");
			assert(contains(coreKt, "private fun __chunk_31(): ByteArray"), "chunks 128 KiB DKBytes into 32 chunks");
			assert(contains(coreKt, "asReadOnlyBuffer()"), "exposes asReadOnlyBuffer() view");
			assert(contains(coreKt, "object LargeIntsData"), "emits LargeIntsData object");
			assert(contains(coreKt, "private fun __fill_raw_data_0("), "chunks DKInts > 512 elems");
			assert(contains(coreKt, "java.util.Collections.unmodifiableList(__raw_data.toMutableList())"), "wraps chunked read-only list in unmodifiableList");
			assert(contains(coreKt, "private val _backing: java.nio.ByteBuffer = __init_backing()"), "DKInts initializes private _backing once");
			assert(contains(coreKt, "return _backing.asReadOnlyBuffer().asIntBuffer()"), "DKInts readOnlyInt32View is zero-copy");
			assert(contains(coreKt, "readOnlyInt32View(): java.nio.IntBuffer"), "exposes readOnlyInt32View()");
			assert(contains(coreKt, "Double.NaN"), "DKFloats normalizes NaN");
			assert(contains(coreKt, "Double.POSITIVE_INFINITY"), "DKFloats normalizes Infinity");
			assert(contains(coreKt, "Double.NEGATIVE_INFINITY"), "DKFloats normalizes -Infinity");
			assert(contains(coreKt, "fun callInheritedInout("), "emits inherited inout caller");
			assert(contains(coreKt, "java.nio.IntBuffer"), "ReadOnlyInt32View lowers to java.nio.IntBuffer");
			assert(contains(coreKt, "java.nio.ByteBuffer"), "BytesView lowers to java.nio.ByteBuffer");
			assert(contains(coreKt, "BoringResult<Int, String>"), "Result lowers to BoringResult");
			assert(contains(coreKt, "x: Array<Int>"), "inout param lowers to Array<Int>");
			assert(contains(coreKt, "x[0]"), "inout param reads/writes slot 0");
			assert(contains(coreKt, "val _io_"), "inout call site allocates local slot");
			assert(contains(coreKt, "_io_arr_"), "inout EArray binds single-eval array temp");
			assert(contains(coreKt, "_io_idx_"), "inout EArray binds single-eval index temp");
			assert(contains(coreKt, ".toFloat()"), "emits .toFloat() for Float32");
			assert(contains(coreKt, ": Double"), "preserves ordinary 64-bit Double");
			assert(countThrow(coreKt) == 1, "only explicit panic emits throw (count=1, got " + Std.string(countThrow(coreKt)) + ")");
		}

		if (emitDir != null) {
			switch (res.sink.flushToDisk(emitDir)) {
				case Ok(_):
					assert(true, "flushed emitted Kotlin files to " + emitDir);
				case Err(msg):
					assert(false, "failed to flush emitted Kotlin files: " + msg);
			}
		}

		HostIo.printLine("KotlinBeepLowerTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "KotlinBeepLowerTests failed: " + Std.string(failed);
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

	static function mkExpr(kind:IrExprKind, ty:IrType, ?role:FloatRole, ?useMode:UseMode):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: sp(1),
			floatRole: role != null ? role : FRNone,
			useMode: useMode != null ? useMode : UMRead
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

	static function emit(prog:IrProgram, outDir:String):{res:PipelineResult, sink:EmitSink, ctx:CompileContext} {
		var sink = new EmitSink();
		var ctx = new CompileContext(
			{
				targetName: "kotlin",
				outDir: outDir,
				sourceRoots: ["src"]
			},
			[
				{key: "runtime-import", value: "boring.rt"},
				{key: "runtime-emit", value: "boring/rt"}
			]
		);
		var res = Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), KotlinCompiler.backend(), sink);
		return {res: res, sink: sink, ctx: ctx};
	}

	static function buildBeepProgram():IrProgram {
		var intTy = IrType.TInt(32);
		var strTy = IrType.TString;
		var f32Ty = IrType.TAbstract("std.Float32", [], IrType.TFloat(FRValue));
		var f64Ty = IrType.TFloat(FRNone);
		var resultIntStr = IrType.TEnum("std.Result", [intTy, strTy]);
		var roIntView = IrType.TClass("std.ReadOnlyInt32View", []);
		var roBytesView = IrType.TClass("std.BytesView", []);
		var roSliceStr = IrType.TClass("std.ReadOnlySlice", [strTy]);
		var arrIntTy = IrType.TClass("Array", [intTy]);

		var methods:Array<IrField> = [];

		// 1. safeDiv(a, b) -> Result<Int, String> (zero throw)
		var aDiv = mkVar(1, "a", intTy);
		var bDiv = mkVar(2, "b", intTy);
		var okCtor = mkExpr(EField(mkExpr(ETypeExpr("std.Result"), TTypeRef(resultIntStr)), "Ok", true), TFn([{name: "v", ty: intTy, isOptional: false}], resultIntStr));
		var errCtor = mkExpr(EField(mkExpr(ETypeExpr("std.Result"), TTypeRef(resultIntStr)), "Err", true), TFn([{name: "e", ty: strTy, isOptional: false}], resultIntStr));
		methods.push(mkStaticMethod("safeDiv", [aDiv, bDiv], resultIntStr, mkExpr(EBlock([
			mkExpr(EMeta({name: "drop_local", params: ["unused"]}, mkExpr(EConst(ICInt(0)), intTy)), TVoid),
			mkExpr(EIf(
				mkExpr(EBinOp(BOEq, mkExpr(ELocal(bDiv), intTy), mkExpr(EConst(ICInt(0)), intTy)), TBool),
				mkExpr(EReturn(mkExpr(ECall(errCtor, [mkExpr(EConst(ICString("div_by_zero")), strTy)]), resultIntStr)), TVoid),
				null
			), TVoid),
			mkExpr(ECall(okCtor, [mkExpr(EBinOp(BODiv, mkExpr(ELocal(aDiv), intTy), mkExpr(ELocal(bDiv), intTy)), intTy)]), resultIntStr)
		]), resultIntStr)));

		// 2. f32Add(a: Float32, b: Float32) -> Float32 (tail return + .toFloat())
		var af = mkVar(10, "a", f32Ty);
		var bf = mkVar(11, "b", f32Ty);
		methods.push(mkStaticMethod("f32Add", [af, bf], f32Ty, mkExpr(EBlock([
			mkExpr(EBinOp(BOAdd, mkExpr(ELocal(af), f32Ty, FRValue), mkExpr(ELocal(bf), f32Ty, FRValue)), f32Ty, FRValue)
		]), f32Ty, FRValue)));

		// 2b. f32FromDouble(d: Double) -> Float32 (explicit narrowing .toFloat())
		var fd = mkVar(14, "d", f64Ty);
		methods.push(mkStaticMethod("f32FromDouble", [fd], f32Ty, mkExpr(EBlock([
			mkExpr(ELocal(fd), f64Ty, FRNone)
		]), f32Ty, FRValue)));

		// 3. f64Add(a: Double, b: Double) -> Double (ordinary 64-bit Double untouched)
		var ad = mkVar(12, "a", f64Ty);
		var bd = mkVar(13, "b", f64Ty);
		methods.push(mkStaticMethod("f64Add", [ad, bd], f64Ty, mkExpr(EBlock([
			mkExpr(EBinOp(BOAdd, mkExpr(ELocal(ad), f64Ty, FRNone), mkExpr(ELocal(bd), f64Ty, FRNone)), f64Ty, FRNone)
		]), f64Ty, FRNone)));

		// 4. addToInout(inout x: Int, delta: Int) -> Int
		var xIo = mkVar(20, "x", intTy, true, true);
		var dIo = mkVar(21, "delta", intTy);
		methods.push(mkStaticMethod("addToInout", [xIo, dIo], intTy, mkExpr(EBlock([
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(xIo), intTy), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(xIo), intTy), mkExpr(ELocal(dIo), intTy)), intTy)), intTy),
			mkExpr(ELocal(xIo), intTy)
		]), intTy)));

		// 5. forwardInout(inout x: Int, delta: Int) -> Int (pass-through)
		var xFwd = mkVar(22, "x", intTy, true, true);
		var dFwd = mkVar(23, "delta", intTy);
		var addInoutRef = mkExpr(EField(mkExpr(ETypeExpr("beep.Core"), TTypeRef(TClass("beep.Core", []))), "addToInout", true), TFn([{name: "x", ty: intTy, isOptional: false}, {name: "delta", ty: intTy, isOptional: false}], intTy));
		methods.push(mkStaticMethod("forwardInout", [xFwd, dFwd], intTy, mkExpr(EBlock([
			mkExpr(ECall(addInoutRef, [mkExpr(ELocal(xFwd), intTy, FRNone, UMMutBorrow), mkExpr(ELocal(dFwd), intTy)]), intTy)
		]), intTy)));

		// 6. useInout(init: Int, delta: Int) -> Int (call site boxing + writeback)
		var uInit = mkVar(24, "init", intTy);
		var uDelta = mkVar(25, "delta", intTy);
		var uLocal = mkVar(26, "cur", intTy, true, false);
		var fwdRef = mkExpr(EField(mkExpr(ETypeExpr("beep.Core"), TTypeRef(TClass("beep.Core", []))), "forwardInout", true), TFn([{name: "x", ty: intTy, isOptional: false}, {name: "delta", ty: intTy, isOptional: false}], intTy));
		methods.push(mkStaticMethod("useInout", [uInit, uDelta], intTy, mkExpr(EBlock([
			mkExpr(EVar(uLocal, mkExpr(ELocal(uInit), intTy)), TVoid),
			mkExpr(ECall(fwdRef, [mkExpr(ELocal(uLocal), intTy, FRNone, UMMutBorrow), mkExpr(ELocal(uDelta), intTy)]), intTy),
			mkExpr(ELocal(uLocal), intTy)
		]), intTy)));

		// 7. inoutSideEffectOnce() -> Int (arr[idx++] evaluated once)
		var arrV = mkVar(27, "arr", arrIntTy, true, false);
		var idxV = mkVar(28, "idx", intTy, true, false);
		var arrElem = mkExpr(EArray(mkExpr(ELocal(arrV), arrIntTy), mkExpr(EUnOp(UOIncrement, true, mkExpr(ELocal(idxV), intTy)), intTy)), intTy, FRNone, UMMutBorrow);
		methods.push(mkStaticMethod("inoutSideEffectOnce", [], intTy, mkExpr(EBlock([
			mkExpr(EVar(arrV, mkExpr(EArrayDecl([mkExpr(EConst(ICInt(10)), intTy), mkExpr(EConst(ICInt(20)), intTy)]), arrIntTy)), TVoid),
			mkExpr(EVar(idxV, mkExpr(EConst(ICInt(0)), intTy)), TVoid),
			mkExpr(ECall(addInoutRef, [arrElem, mkExpr(EConst(ICInt(5)), intTy)]), intTy),
			mkExpr(EBinOp(BOAdd,
				mkExpr(EBinOp(BOMul, mkExpr(ELocal(idxV), intTy), mkExpr(EConst(ICInt(100)), intTy)), intTy),
				mkExpr(EArray(mkExpr(ELocal(arrV), arrIntTy), mkExpr(EConst(ICInt(0)), intTy)), intTy)
			), intTy)
		]), intTy)));

		// 8. stripVmECalls(v: Int) -> Int (strips ECall drop_local / move_local)
		var sV = mkVar(30, "v", intTy);
		methods.push(mkStaticMethod("stripVmECalls", [sV], intTy, mkExpr(EBlock([
			mkExpr(ECall(mkExpr(ELocal(mkVar(90, "drop_local", TVoid)), TVoid), [mkExpr(ELocal(sV), intTy)]), TVoid),
			mkExpr(ECall(mkExpr(ELocal(mkVar(91, "move_local", TVoid)), TVoid), [mkExpr(ELocal(sV), intTy)]), TVoid),
			mkExpr(ELocal(sV), intTy)
		]), intTy)));

		// 9. viewSignatures(iv: ReadOnlyInt32View, bv: BytesView, sl: ReadOnlySlice<String>) -> Int
		var ivP = mkVar(40, "iv", roIntView);
		var bvP = mkVar(41, "bv", roBytesView);
		var slP = mkVar(42, "sl", roSliceStr);
		methods.push(mkStaticMethod("viewSignatures", [ivP, bvP, slP], intTy, mkExpr(EBlock([
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(ivP), roIntView), "get", false), TFn([{name: "i", ty: intTy, isOptional: false}], intTy)), [mkExpr(EConst(ICInt(0)), intTy)]), intTy)
		]), intTy)));

		// 10. triggerPanic(msg: String) -> Void
		var pMsg = mkVar(50, "msg", strTy);
		methods.push(mkStaticMethod("triggerPanic", [pMsg], TVoid, mkExpr(EBlock([
			mkExpr(ECall(mkExpr(ELocal(mkVar(92, "panic", TVoid)), TVoid), [mkExpr(ELocal(pMsg), strTy)]), TVoid)
		]), TVoid)));

		// 11. callInheritedInout(init: Int, delta: Int) -> Int (relies on resolveInoutMask walking superClass)
		var ciInit = mkVar(60, "init", intTy);
		var ciDelta = mkVar(61, "delta", intTy);
		var ciCur = mkVar(62, "cur", intTy, true, false);
		var subTy = IrType.TClass("beep.SubInout", []);
		var ciSub = mkVar(63, "sub", subTy);
		var bumpRef = mkExpr(
			EField(mkExpr(ELocal(ciSub), subTy), "bump", false),
			TFn([{name: "x", ty: intTy, isOptional: false}, {name: "delta", ty: intTy, isOptional: false}], intTy)
		);
		methods.push(mkStaticMethod("callInheritedInout", [ciInit, ciDelta], intTy, mkExpr(EBlock([
			mkExpr(EVar(ciSub, mkExpr(ENew("beep.SubInout", [], []), subTy)), TVoid),
			mkExpr(EVar(ciCur, mkExpr(ELocal(ciInit), intTy)), TVoid),
			mkExpr(ECall(bumpRef, [mkExpr(ELocal(ciCur), intTy), mkExpr(ELocal(ciDelta), intTy)]), intTy),
			mkExpr(ELocal(ciCur), intTy)
		]), intTy)));

		// Build large 128 KiB DKBytes IrDataTable
		var largeBytes:Array<Int> = [];
		var bi = 0;
		while (bi < LARGE_BYTES_LEN) {
			largeBytes.push(((bi * 37) + 13) & 0xFF);
			bi = bi + 1;
		}
		var bytesTable:IrDataTable = {
			name: "LargeBytesData",
			kind: DKBytes,
			intValues: [],
			stringValues: [],
			floatValues: [],
			byteValues: largeBytes,
			declOrder: 0,
			tableId: 1,
			chunkSize: 4096,
			isExported: true
		};

		// Build large DKInts IrDataTable (> 512 elems -> auto chunked)
		var largeInts:Array<Int> = [];
		var ii = 0;
		while (ii < LARGE_INTS_LEN) {
			largeInts.push(ii * 3 + 7);
			ii = ii + 1;
		}
		var intsTable:IrDataTable = {
			name: "LargeIntsData",
			kind: DKInts,
			intValues: largeInts,
			stringValues: [],
			floatValues: [],
			byteValues: [],
			declOrder: 1,
			tableId: 2,
			chunkSize: 512,
			isExported: true
		};

		var floatsTable:IrDataTable = {
			name: "SpecialFloatsData",
			kind: DKFloats,
			intValues: [],
			stringValues: [],
			floatValues: ["NaN", "Infinity", "-Infinity", "1.5"],
			byteValues: [],
			declOrder: 2,
			tableId: 3,
			chunkSize: 512,
			isExported: true
		};

		var bxIo = mkVar(70, "x", intTy, true, true);
		var bdIo = mkVar(71, "delta", intTy);
		var bumpMethod:IrField = {
			name: "bump",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "x", ty: intTy, isOptional: false}, {name: "delta", ty: intTy, isOptional: false}], intTy),
			kind: IFKMethod({
				args: [bxIo, bdIo],
				retTy: intTy,
				body: mkExpr(EBlock([
					mkExpr(EBinOp(BOAssign, mkExpr(ELocal(bxIo), intTy), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(bxIo), intTy), mkExpr(ELocal(bdIo), intTy)), intTy)), intTy),
					mkExpr(ELocal(bxIo), intTy)
				]), intTy),
				span: sp(2)
			}),
			init: null,
			declOrder: 0,
			span: sp(2)
		};
		var emptyCtor = function(ord:Int, callSuper:Bool):IrField {
			var bodyExprs = callSuper
				? [mkExpr(ECall(mkExpr(EConst(ICSuper), TVoid), []), TVoid)]
				: [];
			return {
				name: "new",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], TVoid),
				kind: IFKMethod({
					args: [],
					retTy: TVoid,
					body: mkExpr(EBlock(bodyExprs), TVoid),
					span: sp(1)
				}),
				init: null,
				declOrder: ord,
				span: sp(1)
			};
		};
		var baseInoutCls:IrClassDecl = {
			typeId: 301,
			fullName: "beep.BaseInout",
			name: "BaseInout",
			pack: ["beep"],
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			typeParams: [],
			superClass: null,
			interfaces: [],
			fields: [bumpMethod],
			statics: [],
			ctor: emptyCtor(1, false),
			classKind: CKNormal,
			declOrder: 0,
			span: sp(1)
		};
		var subInoutCls:IrClassDecl = {
			typeId: 302,
			fullName: "beep.SubInout",
			name: "SubInout",
			pack: ["beep"],
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			typeParams: [],
			superClass: TClass("beep.BaseInout", []),
			interfaces: [],
			fields: [],
			statics: [],
			ctor: emptyCtor(0, true),
			classKind: CKNormal,
			declOrder: 1,
			span: sp(1)
		};

		var coreCls:IrClassDecl = {
			typeId: 300,
			fullName: "beep.Core",
			name: "Core",
			pack: ["beep"],
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			typeParams: [],
			superClass: null,
			interfaces: [],
			fields: [],
			statics: methods,
			ctor: null,
			classKind: CKNormal,
			declOrder: 2,
			span: sp(1)
		};

		var resEnum:IrEnumDecl = {
			typeId: 199,
			name: "Result",
			fullName: "std.Result",
			pack: ["std"],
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
					ty: TFn([{name: "value", ty: TParam({name: "T", ownerId: 199, constraints: []}), isOptional: false}], TEnum("std.Result", [TParam({name: "T", ownerId: 199, constraints: []}), TParam({name: "E", ownerId: 199, constraints: []})])),
					declOrder: 0,
					span: sp(1)
				},
				{
					name: "Err",
					index: 1,
					args: [mkVar(902, "error", TParam({name: "E", ownerId: 199, constraints: []}))],
					ty: TFn([{name: "error", ty: TParam({name: "E", ownerId: 199, constraints: []}), isOptional: false}], TEnum("std.Result", [TParam({name: "T", ownerId: 199, constraints: []}), TParam({name: "E", ownerId: 199, constraints: []})])),
					declOrder: 1,
					span: sp(2)
				}
			],
			declOrder: 0,
			span: sp(1)
		};
		var resMod:IrModule = {
			name: "std.Result",
			fileIdx: 2,
			filePath: "packages/std/Result.hx",
			imports: [],
			decls: [IDEnum(resEnum)],
			dataTables: [],
			span: sp(1)
		};
		var mkExternCls = function(tid:Int, name:String, fullName:String, tparams:Array<bir.IrTypes.IrTypeParamInfo>, order:Int):IrClassDecl {
			return {
				typeId: tid,
				name: name,
				fullName: fullName,
				pack: fullName.indexOf(".") >= 0 ? ["std"] : [],
				meta: [],
				metaFlags: DeclMetaFlags.EXTERN,
				reprRole: RRPlainClass,
				capFlags: CapFlags.NONE,
				classKind: CKNormal,
				typeParams: tparams,
				superClass: null,
				interfaces: [],
				fields: [],
				statics: [],
				ctor: null,
				declOrder: order,
				span: sp(1)
			};
		};
		var stdMod:IrModule = {
			name: "std.BeepViews",
			fileIdx: 1,
			filePath: "packages/std/BeepViews.hx",
			imports: [],
			decls: [
				IDClass(mkExternCls(195, "Array", "Array", [{name: "T", ownerId: 195, constraints: []}], 0)),
				IDClass(mkExternCls(196, "ReadOnlyInt32View", "std.ReadOnlyInt32View", [], 1)),
				IDClass(mkExternCls(197, "BytesView", "std.BytesView", [], 2)),
				IDClass(mkExternCls(198, "ReadOnlySlice", "std.ReadOnlySlice", [{name: "T", ownerId: 198, constraints: []}], 3)),
				IDAbstract({
					typeId: 194,
					name: "Float32",
					fullName: "std.Float32",
					pack: ["std"],
					meta: [],
					metaFlags: DeclMetaFlags.NONE,
					reprRole: RRAbstract,
					capFlags: CapFlags.NONE,
					typeParams: [],
					underlying: TFloat(FRValue),
					fromTypes: [],
					toTypes: [],
					fields: [],
					statics: [],
					implFullName: null,
					declOrder: 4,
					span: sp(1)
				})
			],
			dataTables: [],
			span: sp(1)
		};

		var mod:IrModule = {
			name: "beep.Core",
			fileIdx: 0,
			filePath: "src/beep/Core.beep",
			decls: [IDClass(baseInoutCls), IDClass(subInoutCls), IDClass(coreCls)],
			imports: [],
			dataTables: [bytesTable, intsTable, floatsTable],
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
}

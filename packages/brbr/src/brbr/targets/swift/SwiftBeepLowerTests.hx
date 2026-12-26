package brbr.targets.swift;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataKind;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.ReprRole;
import bir.IrTypes.ResultEscapeKind;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.targets.swift.lower.SwiftLowerType;

class SwiftBeepLowerTests {
	static var passed:Int = 0;
	static var failed:Int = 0;
	static var nextTypeId:Int = 100;

	public static function main():Void {
		var emitDir:Null<String> = null;
		var mixedEmitDir:Null<String> = null;
		var args = HostIo.args();
		var ai = 0;
		while (ai < args.length) {
			if (args[ai] == "--emit-dir" && ai + 1 < args.length) {
				emitDir = args[ai + 1];
				ai = ai + 2;
			} else if (args[ai] == "--mixed-emit-dir" && ai + 1 < args.length) {
				mixedEmitDir = args[ai + 1];
				ai = ai + 2;
			} else {
				ai = ai + 1;
			}
		}

		var outDir = emitDir != null ? emitDir : "/tmp/wu47-swift-test";
		var prog = buildPureBeepProgram();
		var view = new IrView(prog);
		var ctx = new CompileContext(
			{
				targetName: "swift",
				outDir: outDir,
				sourceRoots: []
			},
			[]
		);
		var sink = new EmitSink();
		SwiftCompiler.emit(view, ctx, sink);

		var coreSwift = sink.get("beep/Core.swift");
		var nullPathSwift = sink.get("beep/NullPathBeep.swift");
		var rtSwift = sink.get("BeepRuntime.swift");

		check("emitted beep/Core.swift", coreSwift != null && coreSwift.length > 0);
		check("emitted beep/NullPathBeep.swift", nullPathSwift != null && nullPathSwift.length > 0);
		check("emitted BeepRuntime.swift", rtSwift != null && rtSwift.length > 0);
		check("no legacy Runtime.swift emitted for pure Beep program", sink.get("Runtime.swift") == null);
		check("no legacy TastHelpers.swift emitted for pure Beep program", sink.get("TastHelpers.swift") == null);

		if (coreSwift == null) coreSwift = "";
		if (nullPathSwift == null) nullPathSwift = "";
		if (rtSwift == null) rtSwift = "";

		// 1. VM-only drop_local / move_local stripped (statement + expression EMeta + ECall)
		check("core strips drop_local", coreSwift.indexOf("drop_local") < 0);
		check("core strips move_local", coreSwift.indexOf("move_local") < 0);
		check("core keeps stripVmOps body return", coreSwift.indexOf("func stripVmOps(") >= 0);
		check("core keeps stripVmExprOps body", coreSwift.indexOf("func stripVmExprOps(") >= 0);

		// 2. declOrder preserved on struct fields
		var idxFirst = coreSwift.indexOf("var first: Int32");
		var idxSecond = coreSwift.indexOf("var second: Int32");
		var idxThird = coreSwift.indexOf("var third: Int32");
		check("OrderedRec fields follow declOrder", idxFirst >= 0 && idxSecond > idxFirst && idxThird > idxSecond);

		// 3. DATA (0x0005) tables emitted as immutable let arrays in declOrder
		var idxEarly = coreSwift.indexOf("public let earlyBytes: [UInt8]");
		var idxFloats = coreSwift.indexOf("public let specialFloats: [Double]");
		var idxLate = coreSwift.indexOf("public let lateInts: [Int32]");
		var idxLabels = coreSwift.indexOf("public let labels: [String]");
		check("DATA tables are immutable let arrays", idxEarly >= 0 && idxFloats >= 0 && idxLate >= 0 && idxLabels >= 0);
		check("DATA tables ordered by declOrder", idxEarly < idxFloats && idxFloats < idxLate && idxLate < idxLabels);
		check("DATA floats include Double.nan and infinity", coreSwift.indexOf("Double.nan") >= 0 && coreSwift.indexOf("Double.infinity") >= 0 && coreSwift.indexOf("-Double.infinity") >= 0);
		check("DATA tables are never var", coreSwift.indexOf("var earlyBytes") < 0 && coreSwift.indexOf("var lateInts") < 0);

		// 4. Float32 role mode scoped to .beep & filePath==null Beep modules, zero FMA
		check("core FRValue lowers to Float", coreSwift.indexOf("func f32Add(_ a: Float, _ b: Float) -> Float") >= 0);
		check("core FRNone lowers to Double", coreSwift.indexOf("func f64Add(_ a: Double, _ b: Double) -> Double") >= 0);
		check("nullPathBeep FRValue lowers to Float", nullPathSwift.indexOf("func addVal(_ a: Float, _ b: Float) -> Float") >= 0);
		check("activeBeepFloatRoleMode restored after emit", !SwiftLowerType.activeBeepFloatRoleMode);
		check("no FMA addingProduct emitted", coreSwift.indexOf("addingProduct") < 0 && rtSwift.indexOf("addingProduct") < 0);

		// 5. BeepResult<T, E> + .toSwiftResult() + .get() throws(E)
		check("core lowers Result to BeepResult", coreSwift.indexOf("BeepResult<Int32, String>") >= 0);
		check("core uses .ok and .err", coreSwift.indexOf(".ok(") >= 0 && coreSwift.indexOf(".err(") >= 0);
		check("runtime defines BeepResult enum", rtSwift.indexOf("public enum BeepResult<T, E>") >= 0);
		check("runtime defines toSwiftResult()", rtSwift.indexOf("public func toSwiftResult() -> Swift.Result<T, E>") >= 0);
		check("runtime defines typed throws get()", rtSwift.indexOf("public func get() throws(E) -> T") >= 0);
		check("standalone BeepRuntime includes String Error conformance", rtSwift.indexOf("extension String: @retroactive Error {}") >= 0);
		check("standalone BeepRuntime includes Int32 boringAdd", rtSwift.indexOf("public func boringAdd(_ a: Int32, _ b: Int32)") >= 0);

		// 6. inout parameters and & call sites (top-level/static, inherited method, local closure, TFn param)
		check("static inout param emitted", coreSwift.indexOf("func useInout(_ acc: inout Int32, _ delta: Int32)") >= 0);
		check("base class inout method emitted", coreSwift.indexOf("func bump(_ acc: inout Int32, _ delta: Int32)") >= 0);
		check("subclass override inout method emitted", coreSwift.indexOf("public override func bump(_ acc: inout Int32, _ delta: Int32)") >= 0);
		check("direct inout call emits &acc", coreSwift.indexOf("Core.useInout(&acc, delta)") >= 0 || coreSwift.indexOf("useInout(&acc, delta)") >= 0);
		check("inherited inout call emits &acc", coreSwift.indexOf("sub.bump(&acc, 7)") >= 0);
		check("local closure inout call emits &acc", coreSwift.indexOf("fn(&acc, 5)") >= 0);
		check("TFn param with isInout propagates &acc", coreSwift.indexOf("cb(&acc, 3)") >= 0);
		check("TFn param with OKInout propagates &acc", coreSwift.indexOf("cbOk(&acc, 4)") >= 0);

		// 7. Page carrier (64 KiB [UInt8], zero UnsafeRawPointer)
		check("runtime defines final class Page", rtSwift.indexOf("public final class Page") >= 0);
		check("runtime Page has 65536 pageSize", rtSwift.indexOf("public static let pageSize: Int = 65536") >= 0);
		check("runtime Page uses [UInt8] bytes", rtSwift.indexOf("public var bytes: [UInt8]") >= 0);
		check("swift.RawPointer in Beep lowers to Page", coreSwift.indexOf("func touchPage(_ page: Page) -> Int32") >= 0);

		// 8. Negative static safety scan across all pure Beep emitted files
		var emittedPaths = ["beep/Core.swift", "beep/NullPathBeep.swift", "BeepRuntime.swift"];
		for (path in emittedPaths) {
			var content = sink.get(path);
			if (content == null) continue;
			check(path + " has zero Unsafe", content.indexOf("Unsafe") < 0);
			check(path + " has zero try!", content.indexOf("try!") < 0);
			check(path + " has zero as!", content.indexOf("as!") < 0);
			check(path + " has zero drop_local", content.indexOf("drop_local") < 0);
			check(path + " has zero move_local", content.indexOf("move_local") < 0);
			check(path + " has zero addingProduct", content.indexOf("addingProduct") < 0);
		}

		// 9. Mixed .beep + .hx program emits TastHelpers.swift + Runtime.swift + non-standalone BeepRuntime.swift
		var mixedOutDir = mixedEmitDir != null ? mixedEmitDir : outDir + "-mixed";
		var mixedProg = buildMixedProgram();
		var mixedView = new IrView(mixedProg);
		var mixedCtx = new CompileContext(
			{
				targetName: "swift",
				outDir: mixedOutDir,
				sourceRoots: []
			},
			[]
		);
		var mixedSink = new EmitSink();
		SwiftCompiler.emit(mixedView, mixedCtx, mixedSink);

		var mCoreSwift = mixedSink.get("beep/Core.swift");
		var mHxMathSwift = mixedSink.get("other/HxMath.swift");
		var mBeepRt = mixedSink.get("BeepRuntime.swift");
		var mRuntime = mixedSink.get("Runtime.swift");
		var mHelpers = mixedSink.get("TastHelpers.swift");
		check("mixed emitted beep/Core.swift", mCoreSwift != null && mCoreSwift.length > 0);
		check("mixed emitted other/HxMath.swift", mHxMathSwift != null && mHxMathSwift.length > 0);
		check("mixed emitted BeepRuntime.swift", mBeepRt != null && mBeepRt.length > 0);
		check("mixed emitted Runtime.swift", mRuntime != null && mRuntime.length > 0);
		check("mixed emitted TastHelpers.swift", mHelpers != null && mHelpers.length > 0);
		if (mHxMathSwift == null) mHxMathSwift = "";
		if (mBeepRt == null) mBeepRt = "";
		check("mixed hxMath FRValue stays Double (no leakage)", mHxMathSwift.indexOf("func addFloat(_ a: Double, _ b: Double) -> Double") >= 0);
		check("mixed activeBeepFloatRoleMode restored after emit", !SwiftLowerType.activeBeepFloatRoleMode);
		check("mixed BeepRuntime omits duplicate String Error conformance", mBeepRt.indexOf("extension String: @retroactive Error {}") < 0);
		check("mixed BeepRuntime omits duplicate Int32 boringAdd", mBeepRt.indexOf("public func boringAdd(_ a: Int32, _ b: Int32)") < 0);
		check("mixed BeepRuntime omits duplicate Double boringAdd", mBeepRt.indexOf("public func boringAdd(_ a: Double, _ b: Double)") < 0);
		check("mixed BeepRuntime omits duplicate boringUShr", mBeepRt.indexOf("public func boringUShr(") < 0);
		check("mixed BeepRuntime keeps BeepResult and Page", mBeepRt.indexOf("public enum BeepResult<T, E>") >= 0 && mBeepRt.indexOf("public final class Page") >= 0);
		check("mixed BeepRuntime keeps Float boringAdd overload", mBeepRt.indexOf("public func boringAdd(_ a: Float, _ b: Float)") >= 0);

		if (emitDir != null) {
			switch (sink.flushToDisk(emitDir)) {
				case Ok(_):
					check("flushed pure Beep Swift files to " + emitDir, true);
				case Err(msg):
					check("failed to flush pure Beep Swift files: " + msg, false);
			}
		}
		if (mixedEmitDir != null) {
			switch (mixedSink.flushToDisk(mixedEmitDir)) {
				case Ok(_):
					check("flushed mixed Swift files to " + mixedEmitDir, true);
				case Err(msg):
					check("failed to flush mixed Swift files: " + msg, false);
			}
		}

		HostIo.printLine('SwiftBeepLowerTests: $passed passed, $failed failed');
		if (failed > 0) {
			HostIo.exit(1);
		}
	}

	static function check(label:String, ok:Bool):Void {
		if (ok) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			HostIo.printLine("FAIL: " + label);
		}
	}

	static function sp(line:Int = 1):IrSpan {
		return {fileIdx: 0, start: 0, end: 0, line: line, col: 0};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, role:FloatRole = FRNone):IrExpr {
		return {kind: kind, ty: ty, floatRole: role, useMode: UMRead, span: sp()};
	}

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = false, isInout:Bool = false):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			floatRole: FRValue,
			useMode: UMRead,
			isMutable: isMutable,
			isCaptured: false,
			isInout: isInout,
			span: sp()
		};
	}

	static function mkFunc(args:Array<IrVar>, retTy:IrType, body:Null<IrExpr>):IrFunc {
		return {args: args, retTy: retTy, body: body, span: sp()};
	}

	static function mkMethod(name:String, func:IrFunc, isStatic:Bool, isOverride:Bool, declOrder:Int):IrField {
		return {
			name: name,
			kind: IFKMethod(func),
			ty: TFn([for (a in func.args) {name: a.name, ty: a.ty, isOptional: false}], func.retTy),
			isPublic: true,
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isExtern: false,
			isOverride: isOverride,
			init: null,
			meta: [],
			declOrder: declOrder,
			span: sp()
		};
	}

	static function mkVarField(name:String, ty:IrType, declOrder:Int):IrField {
		return {
			name: name,
			kind: IFKVar(false, false),
			ty: ty,
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isExtern: false,
			isOverride: false,
			init: null,
			meta: [],
			declOrder: declOrder,
			span: sp()
		};
	}

	static function mkClass(
		fullName:String,
		name:String,
		pack:Array<String>,
		metaFlags:Int,
		superClass:Null<IrType>,
		fields:Array<IrField>,
		statics:Array<IrField>,
		declOrder:Int
	):IrClassDecl {
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		return {
			typeId: tid,
			fullName: fullName,
			pack: pack,
			name: name,
			meta: [],
			metaFlags: metaFlags,
			reprRole: ReprRole.RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: superClass,
			interfaces: [],
			ctor: null,
			fields: fields,
			statics: statics,
			declOrder: declOrder,
			span: sp()
		};
	}

	static function buildCoreAndNullPathModules():Array<IrModule> {
		var tI32 = TInt(32);
		var tF32 = TFloat(FRValue);
		var tF64 = TFloat(FRNone);
		var tStr = TString;
		var tVoid = TVoid;
		var tResult = TEnum("std.Result", [tI32, tStr]);
		var tPage = TClass("swift.RawPointer", []);
		var tBaseMut = TClass("beep.BaseMut", []);
		var tSubMut = TClass("beep.SubMut", []);

		var orderedRec = mkClass("beep.OrderedRec", "OrderedRec", ["beep"], DeclMetaFlags.VALUE_TYPE, null, [
			mkVarField("third", tI32, 3),
			mkVarField("first", tI32, 1),
			mkVarField("second", tI32, 2)
		], [], 1);

		var bAcc = mkVar(10, "acc", tI32, true, true);
		var bDelta = mkVar(11, "delta", tI32, false, false);
		var baseMut = mkClass("beep.BaseMut", "BaseMut", ["beep"], 0, null, [
			mkMethod("bump", mkFunc([bAcc, bDelta], tVoid,
				mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(bAcc), tI32), mkExpr(ELocal(bDelta), tI32)), tVoid)),
				false, false, 1)
		], [], 2);

		var sAcc = mkVar(12, "acc", tI32, true, true);
		var sDelta = mkVar(13, "delta", tI32, false, false);
		var subMut = mkClass("beep.SubMut", "SubMut", ["beep"], 0, tBaseMut, [
			mkMethod("bump", mkFunc([sAcc, sDelta], tVoid,
				mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(sAcc), tI32), mkExpr(ELocal(sDelta), tI32)), tVoid)),
				false, true, 1)
		], [], 3);

		var x1 = mkVar(1, "x", tI32);
		var stripDropMeta:IrMetaEntry = {name: "drop_local", params: []};
		var stripMoveMeta:IrMetaEntry = {name: "move_local", params: []};
		var stripMoveCall = mkExpr(ECall(mkExpr(ELocal(mkVar(90, "move_local", tVoid)), tVoid), [mkExpr(ELocal(x1), tI32)]), tVoid);
		var stripVmBody = mkExpr(EBlock([
			mkExpr(EMeta(stripDropMeta, mkExpr(ELocal(x1), tI32)), tVoid),
			stripMoveCall,
			mkExpr(EReturn(mkExpr(ELocal(x1), tI32)), tI32)
		]), tI32);

		var xe = mkVar(91, "x", tI32);
		var dropExpr = mkExpr(EMeta(stripDropMeta, mkExpr(ELocal(xe), tI32)), tVoid);
		var moveExpr = mkExpr(EMeta(stripMoveMeta, mkExpr(ELocal(xe), tI32)), tVoid);
		var ignoreSink = mkVar(92, "ignored", tVoid);
		var ignoreSink2 = mkVar(93, "ignored2", tVoid);
		var stripVmExprBody = mkExpr(EBlock([
			mkExpr(EVar(ignoreSink, dropExpr), tVoid),
			mkExpr(EVar(ignoreSink2, moveExpr), tVoid),
			mkExpr(EReturn(mkExpr(ELocal(xe), tI32)), tI32)
		]), tI32);

		var fa = mkVar(2, "a", tF32);
		var fb = mkVar(3, "b", tF32);
		var f32AddBody = mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(fa), tF32, FRValue), mkExpr(ELocal(fb), tF32, FRValue)), tF32, FRValue)), tF32, FRValue);

		var da = mkVar(4, "a", tF64);
		var db = mkVar(5, "b", tF64);
		var f64AddBody = mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(da), tF64, FRNone), mkExpr(ELocal(db), tF64, FRNone)), tF64, FRNone)), tF64, FRNone);

		var sa = mkVar(6, "a", tI32);
		var sb = mkVar(7, "b", tI32);
		var resultTypeExpr = mkExpr(ETypeExpr("std.Result"), TTypeRef(tResult));
		var safeDivBody = mkExpr(EReturn(
			mkExpr(EIf(
				mkExpr(EBinOp(BOEq, mkExpr(ELocal(sb), tI32), mkExpr(EConst(ICInt(0)), tI32)), TBool),
				mkExpr(ECall(mkExpr(EField(resultTypeExpr, "Err", true), tResult), [mkExpr(EConst(ICString("div_by_zero")), tStr)]), tResult),
				mkExpr(ECall(mkExpr(EField(resultTypeExpr, "Ok", true), tResult), [mkExpr(EBinOp(BODiv, mkExpr(ELocal(sa), tI32), mkExpr(ELocal(sb), tI32)), tI32)]), tResult)
			), tResult)
		), tResult);

		var ioAcc = mkVar(20, "acc", tI32, true, true);
		var ioDelta = mkVar(21, "delta", tI32);
		var useInoutBody = mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(ioAcc), tI32), mkExpr(ELocal(ioDelta), tI32)), tVoid);

		var cdDelta = mkVar(22, "delta", tI32);
		var cdAcc = mkVar(23, "acc", tI32, true, false);
		var callDirectInoutBody = mkExpr(EBlock([
			mkExpr(EVar(cdAcc, mkExpr(EConst(ICInt(10)), tI32)), tVoid),
			mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("beep.Core"), TTypeRef(TClass("beep.Core", []))), "useInout", true), tVoid), [
				mkExpr(ELocal(cdAcc), tI32),
				mkExpr(ELocal(cdDelta), tI32)
			]), tVoid),
			mkExpr(EReturn(mkExpr(ELocal(cdAcc), tI32)), tI32)
		]), tI32);

		var ciSub = mkVar(24, "sub", tSubMut);
		var ciInit = mkVar(25, "initVal", tI32);
		var ciAcc = mkVar(26, "acc", tI32, true, false);
		var callInheritedInoutBody = mkExpr(EBlock([
			mkExpr(EVar(ciAcc, mkExpr(ELocal(ciInit), tI32)), tVoid),
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(ciSub), tSubMut), "bump", false), tVoid), [
				mkExpr(ELocal(ciAcc), tI32),
				mkExpr(EConst(ICInt(7)), tI32)
			]), tVoid),
			mkExpr(EReturn(mkExpr(ELocal(ciAcc), tI32)), tI32)
		]), tI32);

		var clInit = mkVar(27, "initVal", tI32);
		var clAcc = mkVar(28, "acc", tI32, true, false);
		var clParamAcc = mkVar(29, "a", tI32, true, true);
		var clParamDelta = mkVar(30, "d", tI32);
		var clFn = mkVar(31, "fn", TFn([{name: "a", ty: tI32, isOptional: false}, {name: "d", ty: tI32, isOptional: false}], tVoid));
		var callLocalInoutBody = mkExpr(EBlock([
			mkExpr(EVar(clAcc, mkExpr(ELocal(clInit), tI32)), tVoid),
			mkExpr(EVar(clFn, mkExpr(EFunction(mkFunc([clParamAcc, clParamDelta], tVoid,
				mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(clParamAcc), tI32), mkExpr(ELocal(clParamDelta), tI32)), tVoid))),
				clFn.ty)), tVoid),
			mkExpr(ECall(mkExpr(ELocal(clFn), clFn.ty), [
				mkExpr(ELocal(clAcc), tI32),
				mkExpr(EConst(ICInt(5)), tI32)
			]), tVoid),
			mkExpr(EReturn(mkExpr(ELocal(clAcc), tI32)), tI32)
		]), tI32);

		// fnTypeInoutMask test: TFn arg carries isInout: true / ownership: OKInout
		var cbArg0IsInout:Dynamic = {name: "a", ty: tI32, isOptional: false};
		Reflect.setField(cbArg0IsInout, "isInout", true);
		var cbFnTy = TFn([cbArg0IsInout, {name: "d", ty: tI32, isOptional: false}], tVoid);
		var cb = mkVar(32, "cb", cbFnTy);
		var cbInit = mkVar(33, "initVal", tI32);
		var cbAcc = mkVar(34, "acc", tI32, true, false);
		var callParamInoutBody = mkExpr(EBlock([
			mkExpr(EVar(cbAcc, mkExpr(ELocal(cbInit), tI32)), tVoid),
			mkExpr(ECall(mkExpr(ELocal(cb), cbFnTy), [
				mkExpr(ELocal(cbAcc), tI32),
				mkExpr(EConst(ICInt(3)), tI32)
			]), tVoid),
			mkExpr(EReturn(mkExpr(ELocal(cbAcc), tI32)), tI32)
		]), tI32);

		var cbOkArg0:Dynamic = {name: "a", ty: tI32, isOptional: false};
		Reflect.setField(cbOkArg0, "ownership", OwnershipKind.OKInout);
		var cbOkFnTy = TFn([cbOkArg0, {name: "d", ty: tI32, isOptional: false}], tVoid);
		var cbOk = mkVar(35, "cbOk", cbOkFnTy);
		var cbOkInit = mkVar(36, "initVal", tI32);
		var cbOkAcc = mkVar(37, "acc", tI32, true, false);
		var callParamOkInoutBody = mkExpr(EBlock([
			mkExpr(EVar(cbOkAcc, mkExpr(ELocal(cbOkInit), tI32)), tVoid),
			mkExpr(ECall(mkExpr(ELocal(cbOk), cbOkFnTy), [
				mkExpr(ELocal(cbOkAcc), tI32),
				mkExpr(EConst(ICInt(4)), tI32)
			]), tVoid),
			mkExpr(EReturn(mkExpr(ELocal(cbOkAcc), tI32)), tI32)
		]), tI32);

		var pg = mkVar(40, "page", tPage);
		var touchPageBody = mkExpr(EReturn(mkExpr(ECast(mkExpr(EField(mkExpr(ELocal(pg), tPage), "count", false), tI32), tI32, CastKind.CKTransparent), tI32)), tI32);

		var coreClass = mkClass("beep.Core", "Core", ["beep"], 0, null, [], [
			mkMethod("stripVmOps", mkFunc([x1], tI32, stripVmBody), true, false, 1),
			mkMethod("stripVmExprOps", mkFunc([xe], tI32, stripVmExprBody), true, false, 2),
			mkMethod("f32Add", mkFunc([fa, fb], tF32, f32AddBody), true, false, 3),
			mkMethod("f64Add", mkFunc([da, db], tF64, f64AddBody), true, false, 4),
			mkMethod("safeDiv", mkFunc([sa, sb], tResult, safeDivBody), true, false, 5),
			mkMethod("useInout", mkFunc([ioAcc, ioDelta], tVoid, useInoutBody), true, false, 6),
			mkMethod("callDirectInout", mkFunc([cdDelta], tI32, callDirectInoutBody), true, false, 7),
			mkMethod("callInheritedInout", mkFunc([ciSub, ciInit], tI32, callInheritedInoutBody), true, false, 8),
			mkMethod("callLocalInout", mkFunc([clInit], tI32, callLocalInoutBody), true, false, 9),
			mkMethod("callParamInout", mkFunc([cb, cbInit], tI32, callParamInoutBody), true, false, 10),
			mkMethod("callParamOkInout", mkFunc([cbOk, cbOkInit], tI32, callParamOkInoutBody), true, false, 11),
			mkMethod("touchPage", mkFunc([pg], tI32, touchPageBody), true, false, 12)
		], 4);

		var dataTables:Array<IrDataTable> = [
			{tableId: 3, name: "lateInts", kind: DKInts, isExported: true, declOrder: 30, byteValues: [], intValues: [10, 20, 30], floatValues: [], stringValues: []},
			{tableId: 1, name: "earlyBytes", kind: DKBytes, isExported: true, declOrder: 10, byteValues: [1, 2, 255, 0], intValues: [], floatValues: [], stringValues: []},
			{tableId: 4, name: "labels", kind: DKStrings, isExported: true, declOrder: 40, byteValues: [], intValues: [], floatValues: [], stringValues: ["alpha", "beta"]},
			{tableId: 2, name: "specialFloats", kind: DKFloats, isExported: true, declOrder: 20, byteValues: [], intValues: [], floatValues: ["NaN", "Infinity", "-Infinity", "1.5"], stringValues: []}
		];

		var coreMod:IrModule = {
			name: "beep.Core",
			fileIdx: 0,
			filePath: "beep/core.beep",
			imports: [],
			decls: [IDClass(orderedRec), IDClass(baseMut), IDClass(subMut), IDClass(coreClass)],
			dataTables: dataTables,
			span: sp()
		};

		var na = mkVar(50, "a", tF32);
		var nb = mkVar(51, "b", tF32);
		var nullPathMod:IrModule = {
			name: "beep.NullPathBeep",
			fileIdx: 1,
			filePath: null,
			imports: [],
			decls: [IDClass(mkClass("beep.NullPathBeep", "NullPathBeep", ["beep"], 0, null, [], [
				mkMethod("addVal", mkFunc([na, nb], tF32,
					mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(na), tF32, FRValue), mkExpr(ELocal(nb), tF32, FRValue)), tF32, FRValue)), tF32, FRValue)),
					true, false, 1)
			], 1))],
			dataTables: [],
			span: sp()
		};

		return [coreMod, nullPathMod];
	}

	static function buildPureBeepProgram():IrProgram {
		return {
			formatVersion: 1,
			mainModule: null,
			mainType: null,
			modules: buildCoreAndNullPathModules(),
			resultEscape: ResultEscapeKind.REValueResult
		};
	}

	static function buildMixedProgram():IrProgram {
		var tF32 = TFloat(FRValue);
		var ha = mkVar(60, "a", tF32);
		var hb = mkVar(61, "b", tF32);
		var hxMod:IrModule = {
			name: "other.HxMath",
			fileIdx: 2,
			filePath: "other/HxMath.hx",
			imports: [],
			decls: [IDClass(mkClass("other.HxMath", "HxMath", ["other"], 0, null, [], [
				mkMethod("addFloat", mkFunc([ha, hb], tF32,
					mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(ha), tF32, FRValue), mkExpr(ELocal(hb), tF32, FRValue)), tF32, FRValue)), tF32, FRValue)),
					true, false, 1)
			], 1))],
			dataTables: [],
			span: sp()
		};
		var mods = buildCoreAndNullPathModules();
		mods.push(hxMod);
		return {
			formatVersion: 1,
			mainModule: null,
			mainType: null,
			modules: mods,
			resultEscape: ResultEscapeKind.REValueResult
		};
	}
}

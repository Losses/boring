package bir;

import bir.BirCodec;
import bir.BirVerify;
import bir.analysis.LivenessMove;
import bir.analysis.LivenessMove.IntIntEntry;
import bir.analysis.LivenessMove.LivenessMovePredicates;
import bir.analysis.OwnershipSummary;
import bir.analysis.OwnershipSummary.OwnershipSummaryHooks;
import bir.analysis.OwnershipSummary.OwnershipSummaryTarget;
import bir.analysis.PlaceBorrow;
import bir.analysis.PlaceBorrow.PlaceBorrowPredicates;
import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrDeferEntryDesc;
import bir.IrAst.IrDeferStackDesc;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFlowFrameDesc;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataKind;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrDataTableUtil;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymtab;
import haxe.crypto.Sha256;
import haxe.io.Bytes;
import bir.IrQueries;
import bir.IrTypes.BirResult;
import bir.IrTypes.CapFlags;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;
import bir.IrTypes.ReprRole;
import bir.IrTypes.ResultEscapeKind;
import bir.IrTypes.UseMode;

/**
 * Comprehensive self-contained test suite for packages/bir.
 * Exits with code 0 when all assertions pass and code 1 on failure.
 */
class BirTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}


	public static function main():Void {
		testRoundTripIdempotency();
		testNominalIdentityPreserved();
		testQueriesAndUnifyReplacements();
		testVerifyValidAndCorrupt();
		testCodecErrors();
		testUnsigned32BitIntRoundTrip();
		testOptionalVarMetadataRoundTrip();
		testWu02BeepMetadataRoundTrip();
		testWu03DataTableChunkingAndDigest();
		testWu04VerifyRulesAndLifecycle();
		testWu05LivenessMove();
		testWu06PlaceBorrow();
		testWu07OwnershipSummary();
		testWu08AnalysisAlignment();
		testP2SweepRegressions();

		log("BirTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			exitWithError();
		}
	}

	static function log(msg:String):Void {
		#if sys
		Sys.println(msg);
		#else
		trace(msg);
		#end
	}

	static function exitWithError():Void {
		#if sys
		Sys.exit(1);
		#else
		throw "BirTests failed";
		#end
	}

	static function assertTrue(cond:Bool, label:String):Void {
		if (cond) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			log("FAIL: " + label);
		}
	}

	static function assertEqStr(actual:String, expected:String, label:String):Void {
		if (actual == expected) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			log("FAIL: " + label + " (expected len=" + Std.string(expected.length) + ", actual len=" + Std.string(actual.length) + ")");
		}
	}

	static function assertEqInt(actual:Int, expected:Int, label:String):Void {
		if (actual == expected) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			log("FAIL: " + label + " (expected=" + Std.string(expected) + ", actual=" + Std.string(actual) + ")");
		}
	}

	static function sp(line:Int):IrSpan {
		return {fileIdx: 0, start: line * 10, end: line * 10 + 8, line: line, col: 1};
	}

	static function ex(kind:IrExprKind, ty:IrType, line:Int, fr:FloatRole, um:UseMode):IrExpr {
		return {kind: kind, ty: ty, span: sp(line), floatRole: fr, useMode: um};
	}

	static function mkVar(id:Int, name:String, ty:IrType, line:Int, fr:FloatRole, um:UseMode):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: true,
			isInout: false,
			isCaptured: false,
			floatRole: fr,
			useMode: um,
			span: sp(line)
		};
	}

	static function buildSampleProgram():IrProgram {
		var tpT:IrTypeParamInfo = {name: "T", ownerId: 100, constraints: []};
		var baseIface:IrClassDecl = {
			typeId: 10,
			fullName: "demo.Display",
			pack: ["demo"],
			name: "Display",
			meta: [{name: ":keep", params: []}],
			metaFlags: DeclMetaFlags.INTERFACE,
			reprRole: RRInterface,
			capFlags: CapFlags.CAP_PURE_HOST,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [{
				name: "render",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], TString),
				kind: IFKMethod({args: [], retTy: TString, body: null, span: sp(5)}),
				init: null,
				declOrder: 0,
				span: sp(5)
			}],
			statics: [],
			declOrder: 0,
			span: sp(1)
		};

		var enumDecl:IrEnumDecl = {
			typeId: 20,
			fullName: "demo.Outcome",
			pack: ["demo"],
			name: "Outcome",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.CAP_SEALED,
			typeParams: [tpT],
			ctors: [
				{
					name: "Ok",
					index: 0,
					args: [mkVar(1, "value", TParam(tpT), 12, FRNone, UMMove)],
					ty: TFn([{name: "value", ty: TParam(tpT), isOptional: false}], TEnum("demo.Outcome", [TParam(tpT)])),
					declOrder: 0,
					span: sp(12)
				},
				{
					name: "Empty",
					index: 1,
					args: [],
					ty: TEnum("demo.Outcome", [TParam(tpT)]),
					declOrder: 1,
					span: sp(13)
				}
			],
			declOrder: 1,
			span: sp(10)
		};

		var pointAFields:Array<IrAnonField> = [
			{name: "x", ty: TFloat(FRValue), isOptional: false, isFinal: true},
			{name: "y", ty: TFloat(FRValue), isOptional: false, isFinal: true}
		];
		var pointBFields:Array<IrAnonField> = [
			{name: "x", ty: TFloat(FRValue), isOptional: false, isFinal: true},
			{name: "y", ty: TFloat(FRValue), isOptional: false, isFinal: true}
		];

		var typedefA:IrTypedefDecl = {
			typeId: 30,
			fullName: "demo.PointA",
			pack: ["demo"],
			name: "PointA",
			meta: [],
			metaFlags: DeclMetaFlags.VALUE_TYPE,
			typeParams: [],
			target: TAnon(31, pointAFields),
			declOrder: 2,
			span: sp(20)
		};

		var typedefB:IrTypedefDecl = {
			typeId: 32,
			fullName: "demo.PointB",
			pack: ["demo"],
			name: "PointB",
			meta: [],
			metaFlags: DeclMetaFlags.VALUE_TYPE,
			typeParams: [],
			target: TAnon(33, pointBFields),
			declOrder: 3,
			span: sp(25)
		};

		var absDecl:IrAbstractDecl = {
			typeId: 40,
			fullName: "demo.Meters",
			implFullName: "demo._Meters.Meters_Impl_",
			pack: ["demo"],
			name: "Meters",
			meta: [],
			metaFlags: DeclMetaFlags.ABSTRACT,
			reprRole: RRAbstract,
			capFlags: CapFlags.NONE,
			typeParams: [],
			underlying: TFloat(FRWire),
			fromTypes: [TFloat(FRValue)],
			toTypes: [TFloat(FRValue)],
			fields: [],
			statics: [],
			declOrder: 4,
			span: sp(30)
		};

		var baseCls:IrClassDecl = {
			typeId: 50,
			fullName: "demo.Base",
			pack: ["demo"],
			name: "Base",
			meta: [{name: ":sharedHandle", params: []}],
			metaFlags: DeclMetaFlags.SHARED_HANDLE,
			reprRole: RRSharedHandle,
			capFlags: CapFlags.CAP_SENDABLE | CapFlags.CAP_ASYNC,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [TInterface("demo.Display", [])],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 5,
			span: sp(35)
		};

		var loopVar = mkVar(2, "i", TInt(32), 45, FRNone, UMRead);
		var accVar = mkVar(3, "acc", TFloat(FRAccumulator), 44, FRAccumulator, UMReadWrite);
		var outVar = mkVar(4, "res", TEnum("demo.Outcome", [TInt(32)]), 52, FRNone, UMBorrow);

		var bodyStmts:Array<IrExpr> = [
			ex(EVar(accVar, ex(EConst(ICFloat("0.0")), TFloat(FRBits), 44, FRBits, UMNone)), TVoid, 44, FRNone, UMWrite),
			ex(EVar(outVar, null), TVoid, 52, FRNone, UMWrite),
			ex(ERangeFor(
				loopVar,
				ex(EConst(ICInt(0)), TInt(32), 45, FRNone, UMNone),
				ex(EConst(ICInt(4)), TInt(32), 45, FRNone, UMNone),
				ex(EBinOp(
					BOAssignOp(BOAdd),
					ex(ELocal(accVar), TFloat(FRAccumulator), 46, FRAccumulator, UMReadWrite),
					ex(ECast(ex(ELocal(loopVar), TInt(32), 46, FRNone, UMRead), TFloat(FRIntToFloat), CKNumericConvert), TFloat(FRIntToFloat), 46, FRIntToFloat, UMNone)
				), TFloat(FRAccumulator), 46, FRAccumulator, UMNone)
			), TVoid, 45, FRNone, UMNone),
			ex(EWhile(
				ex(EBinOp(BOLt, ex(ELocal(accVar), TFloat(FRAccumulator), 48, FRAccumulator, UMRead), ex(EConst(ICFloat("1.0")), TFloat(FRNumericHelper), 48, FRNumericHelper, UMNone)), TBool, 48, FRNone, UMNone),
				ex(EContinue, TVoid, 49, FRNone, UMNone),
				false
			), TVoid, 48, FRNone, UMNone),
			ex(EWhile(
				ex(EConst(ICBool(false)), TBool, 50, FRNone, UMNone),
				ex(EBreak, TVoid, 50, FRNone, UMNone),
				true
			), TVoid, 50, FRNone, UMNone),
			ex(EIf(
				ex(EConst(ICBool(true)), TBool, 51, FRNone, UMNone),
				ex(ECast(ex(ELocal(accVar), TFloat(FRValue), 51, FRValue, UMClone), TFloat(FRValue), CKTransparent), TFloat(FRValue), 51, FRValue, UMNone),
				ex(ECast(ex(ELocal(accVar), TFloat(FRValue), 51, FRValue, UMRead), TNull(TFloat(FRValue)), CKArrayBoundary), TNull(TFloat(FRValue)), 51, FRNone, UMNone)
			), TFloat(FRValue), 51, FRValue, UMNone),
			ex(ESwitch(
				ex(ELocal(outVar), TEnum("demo.Outcome", [TInt(32)]), 52, FRNone, UMBorrow),
				[
					{
						values: [ex(EConst(ICInt(0)), TInt(32), 53, FRNone, UMNone)],
						body: ex(EEnumParameter(ex(ELocal(outVar), TEnum("demo.Outcome", [TInt(32)]), 53, FRNone, UMBorrow), "demo.Outcome", "Ok", 0), TInt(32), 53, FRNone, UMRead),
						span: sp(53)
					},
					{
						values: [ex(EConst(ICInt(1)), TInt(32), 54, FRNone, UMNone)],
						body: ex(EEnumIndex(ex(ELocal(outVar), TEnum("demo.Outcome", [TInt(32)]), 54, FRNone, UMBorrow)), TInt(32), 54, FRNone, UMRead),
						span: sp(54)
					}
				],
				null,
				true
			), TInt(32), 52, FRNone, UMNone),
			ex(EReturn(ex(EConst(ICString("line1\n\"quoted\"\\slash\tend")), TString, 55, FRNone, UMNone)), TVoid, 55, FRNone, UMNone)
		];

		var workerCls:IrClassDecl = {
			typeId: 60,
			fullName: "demo.Worker",
			pack: ["demo"],
			name: "Worker",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS | DeclMetaFlags.FINAL,
			reprRole: RRDataClass,
			capFlags: CapFlags.CAP_WRITES,
			classKind: CKNormal,
			typeParams: [],
			superClass: TClass("demo.Base", []),
			interfaces: [TInterface("demo.Display", [])],
			ctor: null,
			fields: [{
				name: "run",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: true,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], TString),
				kind: IFKMethod({
					args: [],
					retTy: TString,
					body: ex(EBlock(bodyStmts), TString, 43, FRNone, UMNone),
					span: sp(43)
				}),
				init: ex(ECast(ex(EConst(ICNull), TNull(TClass("demo.Base", [])), 42, FRNone, UMNone), TClass("demo.Worker", []), CKDowncast), TClass("demo.Worker", []), 42, FRNone, UMNone),
				declOrder: 0,
				span: sp(43)
			}],
			statics: [],
			declOrder: 6,
			span: sp(40)
		};

		var dtInts:IrDataTable = {
			name: "GraphemeBreaks",
			kind: DKInts,
			intValues: [0, 32, 127, 8205],
			stringValues: [],
			floatValues: [],
			byteValues: [],
			declOrder: 0
		};
		var dtStrings:IrDataTable = {
			name: "LocaleTags",
			kind: DKStrings,
			intValues: [],
			stringValues: ["en-CA", "zh-CN"],
			floatValues: [],
			byteValues: [],
			declOrder: 1
		};
		var dtFloats:IrDataTable = {
			name: "TrigSeeds",
			kind: DKFloats,
			intValues: [],
			stringValues: [],
			floatValues: ["0.0", "3.141592653589793"],
			byteValues: [],
			declOrder: 2
		};
		var dtBytes:IrDataTable = {
			name: "MaskBytes",
			kind: DKBytes,
			intValues: [],
			stringValues: [],
			floatValues: [],
			byteValues: [0, 128, 255],
			declOrder: 3
		};

		var mod:IrModule = {
			name: "demo.Main",
			fileIdx: 0,
			filePath: "src/demo/Main.hx",
			imports: ["bir.IrTypes"],
			decls: [
				IDInterface(baseIface),
				IDEnum(enumDecl),
				IDTypedef(typedefA),
				IDTypedef(typedefB),
				IDAbstract(absDecl),
				IDClass(baseCls),
				IDClass(workerCls)
			],
			dataTables: [dtInts, dtStrings, dtFloats, dtBytes],
			span: sp(1)
		};

		return {
			formatVersion: 1,
			modules: [mod],
			mainModule: "demo.Main",
			mainType: "demo.Worker"
		};
	}

	static function testRoundTripIdempotency():Void {
		var prog = buildSampleProgram();
		var encoded1 = BirCodec.encodeProgram(prog);
		var decodedRes = BirCodec.decodeProgram(encoded1);
		switch (decodedRes) {
			case Err(msg):
				assertTrue(false, "decode failed: " + msg);
			case Ok(decoded):
				var encoded2 = BirCodec.encodeProgram(decoded);
				assertEqStr(encoded2, encoded1, "round-trip encode->decode->re-encode byte-identical");
				assertTrue(encoded1.indexOf("\"rec\":\"header\"") >= 0, "jsonl contains header");
				assertTrue(encoded1.indexOf("\"rec\":\"data\"") >= 0, "jsonl contains data section");
				assertTrue(encoded1.indexOf("\"rec\":\"end\"") >= 0, "jsonl contains end record");
				assertTrue(encoded1.indexOf("range_for") >= 0, "jsonl preserves ERangeFor");
				assertTrue(encoded1.indexOf("numeric_convert") >= 0, "jsonl preserves CastKind");
				assertTrue(encoded1.indexOf("accumulator") >= 0, "jsonl preserves FloatRole");
				assertTrue(encoded1.indexOf("mut_borrow") < 0 && encoded1.indexOf("clone") >= 0, "jsonl preserves UseMode");
				assertEqInt(decoded.modules[0].dataTables.length, 4, "all 4 DATA tables round-tripped");
		}
	}

	static function testNominalIdentityPreserved():Void {
		var prog = buildSampleProgram();
		var symtab = IrSymtab.fromProgram(prog);
		var tdA = symtab.findTypedef("demo.PointA");
		var tdB = symtab.findTypedef("demo.PointB");
		assertTrue(tdA != null && tdB != null, "both PointA and PointB exist");
		if (tdA != null && tdB != null) {
			assertTrue(tdA.typeId != tdB.typeId, "nominal typedef typeIds never merged");
			var tyA = TTypedef(tdA.typeId, tdA.fullName, [], tdA.target);
			var tyB = TTypedef(tdB.typeId, tdB.fullName, [], tdB.target);
			assertTrue(IrTypeUtil.formatCanonical(tyA) != IrTypeUtil.formatCanonical(tyB), "canonical names keep nominal typedef identity distinct");
		}
	}

	static function testQueriesAndUnifyReplacements():Void {
		var prog = buildSampleProgram();
		var symtab = IrSymtab.fromProgram(prog);

		// Basic assignability & Int -> Float promotion & Null<T>
		assertTrue(IrQueries.isAssignableTo(TInt(32), TFloat(FRValue), symtab), "Int -> Float promoted");
		assertTrue(!IrQueries.isAssignableTo(TFloat(FRValue), TInt(32), symtab), "Float -> Int rejected");
		assertTrue(IrQueries.isAssignableTo(TInt(32), TNull(TInt(32)), symtab), "T -> Null<T> accepted");
		assertTrue(!IrQueries.isAssignableTo(TNull(TInt(32)), TInt(32), symtab), "Null<T> -> T rejected");
		assertTrue(IrQueries.isAssignableTo(TClass("demo.Worker", []), TClass("demo.Base", []), symtab), "subclass -> superclass accepted");
		assertTrue(IrQueries.isAssignableTo(TClass("demo.Worker", []), TInterface("demo.Display", []), symtab), "class -> interface accepted");
		assertTrue(!IrQueries.isAssignableTo(TClass("demo.Base", []), TClass("demo.Worker", []), symtab), "superclass -> subclass rejected");

		// Follow & unwrapNull
		assertTrue(IrQueries.isNullable(TNull(TString), symtab), "isNullable true on Null<String>");
		assertTrue(!IrQueries.isNullable(TString, symtab), "isNullable false on String");
		switch (IrQueries.unwrapNull(TNull(TNull(TInt(32))), symtab)) {
			case TInt(_): assertTrue(true, "unwrapNull strips nested Null");
			case _: assertTrue(false, "unwrapNull expected TInt");
		}

		// Replacement 1: PolicyQueries.hx:908 structUnifiesWith
		var targetFields:Array<IrAnonField> = [
			{name: "x", ty: TFloat(FRValue), isOptional: false, isFinal: false},
			{name: "y", ty: TFloat(FRValue), isOptional: false, isFinal: false}
		];
		var matchingLit:Array<IrAnonField> = [
			{name: "y", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "x", ty: TFloat(FRValue), isOptional: false, isFinal: false}
		];
		var missingLit:Array<IrAnonField> = [
			{name: "x", ty: TFloat(FRValue), isOptional: false, isFinal: false}
		];
		var badTypeLit:Array<IrAnonField> = [
			{name: "x", ty: TString, isOptional: false, isFinal: false},
			{name: "y", ty: TFloat(FRValue), isOptional: false, isFinal: false}
		];
		assertTrue(IrQueries.structUnifiesWith(matchingLit, targetFields, symtab), "structUnifiesWith accepts matching field set with Int->Float");
		assertTrue(!IrQueries.structUnifiesWith(missingLit, targetFields, symtab), "structUnifiesWith rejects missing field");
		assertTrue(!IrQueries.structUnifiesWith(badTypeLit, targetFields, symtab), "structUnifiesWith rejects incompatible field type");

		// Replacement 2: SwiftExpr.hx:3042 classifyCast
		assertTrue(IrQueries.classifyCast(TInt(32), TFloat(FRValue), false, symtab) == CKNumericConvert, "classifyCast Int->Float");
		assertTrue(IrQueries.classifyCast(TClass("demo.Worker", []), TClass("demo.Base", []), false, symtab) == CKTransparent, "classifyCast upcast");
		assertTrue(IrQueries.classifyCast(TClass("demo.Base", []), TClass("demo.Worker", []), false, symtab) == CKDowncast, "classifyCast downcast");
		assertTrue(IrQueries.classifyCast(TClass("demo.Base", []), TClass("demo.Base", []), true, symtab) == CKArrayBoundary, "classifyCast array boundary");

		// Replacement 3: SwiftExpr.hx:3932 matchesBridgeSource
		assertTrue(IrQueries.matchesBridgeSource(TNull(TClass("demo.Worker", [])), TInterface("demo.Display", []), symtab), "matchesBridgeSource strips Null and matches interface");
		assertTrue(!IrQueries.matchesBridgeSource(TNull(TString), TInterface("demo.Display", []), symtab), "matchesBridgeSource rejects incompatible type");

		// Replacement 4: SwiftExpr.hx:4107 isTransparentCast
		assertTrue(IrQueries.isTransparentCast(CKTransparent, TClass("demo.Worker", []), TClass("demo.Base", []), symtab), "isTransparentCast true for CKTransparent");
		assertTrue(!IrQueries.isTransparentCast(CKArrayBoundary, TClass("demo.Worker", []), TClass("demo.Base", []), symtab), "isTransparentCast false for CKArrayBoundary");
		assertTrue(!IrQueries.isTransparentCast(CKDowncast, TClass("demo.Base", []), TClass("demo.Worker", []), symtab), "isTransparentCast false for CKDowncast");

		// Symbol & source position lookup
		var workerPos = IrQueries.sourcePosOf(symtab, "demo.Worker");
		assertTrue(workerPos != null && workerPos.line == 40, "sourcePosOf returns exact line");
		assertTrue(IrQueries.lookupSymbol(symtab, "demo.Missing") == null, "lookupSymbol returns null for missing symbol");
	}

	static function testVerifyValidAndCorrupt():Void {
		var valid = buildSampleProgram();
		switch (BirVerify.verifyProgram(valid)) {
			case Err(msg):
				assertTrue(false, "valid program should pass BirVerify: " + msg);
			case Ok(summary):
				assertEqInt(summary.declCount, 7, "verify declCount");
				assertEqInt(summary.dataTableCount, 4, "verify dataTableCount");
				assertEqInt(summary.uniqueTypeIdCount, 7, "verify uniqueTypeIdCount");
		}

		// Corrupt: invalid formatVersion
		var badVer:IrProgram = {formatVersion: 99, modules: valid.modules, mainModule: null, mainType: null};
		assertTrue(isErr(BirVerify.verifyProgram(badVer)), "BirVerify catches invalid formatVersion");

		// Corrupt: missing mainType
		var badMain:IrProgram = {formatVersion: 1, modules: valid.modules, mainModule: "demo.Main", mainType: "demo.NoSuch"};
		assertTrue(isErr(BirVerify.verifyProgram(badMain)), "BirVerify catches missing mainType");

		// Corrupt: duplicate typeId
		var dupMod = buildSampleProgram().modules[0];
		switch (dupMod.decls[6]) {
			case IDClass(w):
				w.typeId = 50; // collides with demo.Base
			case _:
		}
		assertTrue(isErr(BirVerify.verifyModule(dupMod)), "BirVerify catches duplicate typeId");

		// Corrupt: duplicate declOrder
		var dupOrderMod = buildSampleProgram().modules[0];
		switch (dupOrderMod.decls[6]) {
			case IDClass(w):
				w.declOrder = 5; // collides with demo.Base
			case _:
		}
		assertTrue(isErr(BirVerify.verifyModule(dupOrderMod)), "BirVerify catches duplicate declOrder");

		// Corrupt: unresolved superclass reference
		var badRefMod = buildSampleProgram().modules[0];
		switch (badRefMod.decls[6]) {
			case IDClass(w):
				w.superClass = TClass("demo.Ghost", []);
			case _:
		}
		assertTrue(isErr(BirVerify.verifyModule(badRefMod)), "BirVerify catches unresolved superclass");

		// Corrupt: DATA table payload mismatch & byte out of range
		var badDataMod = buildSampleProgram().modules[0];
		badDataMod.dataTables[0].stringValues.push("oops");
		assertTrue(isErr(BirVerify.verifyModule(badDataMod)), "BirVerify catches DATA payload kind mismatch");

		var badByteMod = buildSampleProgram().modules[0];
		badByteMod.dataTables[3].byteValues.push(300);
		assertTrue(isErr(BirVerify.verifyModule(badByteMod)), "BirVerify catches DATA byte out of range");

		// Corrupt: negative declOrder
		var negOrderMod = buildSampleProgram().modules[0];
		switch (negOrderMod.decls[0]) {
			case IDInterface(iface):
				iface.declOrder = -1;
			case _:
		}
		assertTrue(isErr(BirVerify.verifyModule(negOrderMod)), "BirVerify catches negative declOrder");

		// Corrupt: EFunction arg negative id & unresolved arg type
		var badFnArgIdMod = buildSampleProgram().modules[0];
		switch (badFnArgIdMod.decls[6]) {
			case IDClass(w):
				var badFnExpr = ex(EFunction({
					args: [mkVar(-1, "a", TInt(32), 1, FRNone, UMMove)],
					retTy: TVoid,
					body: ex(EBlock([]), TVoid, 1, FRNone, UMNone),
					span: sp(1)
				}), TFn([{name: "a", ty: TInt(32), isOptional: false}], TVoid), 1, FRNone, UMNone);
				w.fields[0].kind = IFKMethod({args: [], retTy: TVoid, body: badFnExpr, span: sp(1)});
			case _:
		}
		assertTrue(isErr(BirVerify.verifyModule(badFnArgIdMod)), "BirVerify catches negative EFunction arg id");

		var badFnArgTyMod = buildSampleProgram().modules[0];
		switch (badFnArgTyMod.decls[6]) {
			case IDClass(w):
				var badFnExpr = ex(EFunction({
					args: [mkVar(1, "a", TClass("demo.MissingArg", []), 1, FRNone, UMMove)],
					retTy: TVoid,
					body: ex(EBlock([]), TVoid, 1, FRNone, UMNone),
					span: sp(1)
				}), TFn([{name: "a", ty: TClass("demo.MissingArg", []), isOptional: false}], TVoid), 1, FRNone, UMNone);
				w.fields[0].kind = IFKMethod({args: [], retTy: TVoid, body: badFnExpr, span: sp(1)});
			case _:
		}
		assertTrue(isErr(BirVerify.verifyModule(badFnArgTyMod)), "BirVerify catches unresolved EFunction arg type");

		// Corrupt: ETry catch local negative id & unresolved catch local type
		var badCatchIdMod = buildSampleProgram().modules[0];
		switch (badCatchIdMod.decls[6]) {
			case IDClass(w):
				var badTryExpr = ex(ETry(
					ex(EBlock([]), TVoid, 1, FRNone, UMNone),
					[{
						local: mkVar(-2, "err", TString, 1, FRNone, UMMove),
						body: ex(EBlock([]), TVoid, 1, FRNone, UMNone),
						span: sp(1)
					}]
				), TVoid, 1, FRNone, UMNone);
				w.fields[0].kind = IFKMethod({args: [], retTy: TVoid, body: badTryExpr, span: sp(1)});
			case _:
		}
		assertTrue(isErr(BirVerify.verifyModule(badCatchIdMod)), "BirVerify catches negative ETry catch local id");

		var badCatchTyMod = buildSampleProgram().modules[0];
		switch (badCatchTyMod.decls[6]) {
			case IDClass(w):
				var badTryExpr = ex(ETry(
					ex(EBlock([]), TVoid, 1, FRNone, UMNone),
					[{
						local: mkVar(2, "err", TClass("demo.MissingErr", []), 1, FRNone, UMMove),
						body: ex(EBlock([]), TVoid, 1, FRNone, UMNone),
						span: sp(1)
					}]
				), TVoid, 1, FRNone, UMNone);
				w.fields[0].kind = IFKMethod({args: [], retTy: TVoid, body: badTryExpr, span: sp(1)});
			case _:
		}
		assertTrue(isErr(BirVerify.verifyModule(badCatchTyMod)), "BirVerify catches unresolved ETry catch local type");
	}

	static function testCodecErrors():Void {
		assertTrue(isErr(BirCodec.decodeProgram("")), "decoder rejects empty input");
		assertTrue(isErr(BirCodec.decodeProgram("{\"rec\":\"header\",\"format\":\"bir-jsonl\",\"version\":1,\"mainModule\":null,\"mainType\":null}\n")), "decoder rejects missing end record");
		assertTrue(isErr(BirCodec.decodeProgram("{not valid json}\n")), "decoder rejects invalid JSON");
		assertTrue(isErr(BirCodec.decodeProgram("{\"rec\":\"header\",\"format\":\"bir-jsonl\",\"version\":1,\"mainModule\":null,\"mainType\":null}\n{\"rec\":\"end\",\"moduleCount\":1,\"declCount\":0,\"dataTableCount\":0}\n")), "decoder rejects mismatched end counts");
	}

	static function testUnsigned32BitIntRoundTrip():Void {
		var prog = buildSampleProgram();
		var baseJsonl = BirCodec.encodeProgram(prog);
		var sentinel = "\"intValues\":[0,32,127,8205]";
		var u32Values = "\"intValues\":[2147483648,2246822535,2654435761,3266489917,4294967295]";
		assertTrue(baseJsonl.indexOf(sentinel) >= 0, "u32 fixture sentinel present");
		var u32Jsonl = StringTools.replace(baseJsonl, sentinel, u32Values);

		switch (BirCodec.decodeProgram(u32Jsonl)) {
			case Err(msg):
				assertTrue(false, "decode u32 values failed: " + msg);
			case Ok(decoded):
				var ints = decoded.modules[0].dataTables[0].intValues;
				assertEqInt(ints.length, 5, "u32 intValues length");
				assertEqInt(ints[0] | 0, 0x80000000, "u32 2147483648 bit pattern");
				assertEqInt(ints[1] | 0, 0x85EBCA87, "u32 2246822535 bit pattern");
				assertEqInt(ints[2] | 0, 0x9E3779B1, "u32 2654435761 bit pattern");
				assertEqInt(ints[3] | 0, 0xC2B2AE3D, "u32 3266489917 bit pattern");
				assertEqInt(ints[4] | 0, 0xFFFFFFFF, "u32 4294967295 bit pattern");

				var reencoded1 = BirCodec.encodeProgram(decoded);
				#if js
				assertEqStr(reencoded1, u32Jsonl, "u32 round-trip byte-identical on js");
				#end
				switch (BirCodec.decodeProgram(reencoded1)) {
					case Err(msg2):
						assertTrue(false, "re-decode u32 failed: " + msg2);
					case Ok(decoded2):
						var reencoded2 = BirCodec.encodeProgram(decoded2);
						assertEqStr(reencoded2, reencoded1, "u32 re-encode idempotent");
				}
		}

		// Also verify ICInt constant encoding/decoding for 2654435761 (0x9E3779B1)
		var constSentinel = "{\"k\":\"int\",\"v\":0}";
		var constU32 = "{\"k\":\"int\",\"v\":2654435761}";
		assertTrue(baseJsonl.indexOf(constSentinel) >= 0, "u32 ICInt sentinel present");
		var constJsonl = StringTools.replace(baseJsonl, constSentinel, constU32);
		switch (BirCodec.decodeProgram(constJsonl)) {
			case Err(msg):
				assertTrue(false, "decode ICInt(2654435761) failed: " + msg);
			case Ok(decoded):
				var reencoded = BirCodec.encodeProgram(decoded);
				#if js
				assertEqStr(reencoded, constJsonl, "u32 ICInt(2654435761) byte-identical on js");
				#end
				assertTrue(reencoded.length > 0, "u32 ICInt(2654435761) re-encoded non-empty");
		}

		#if !js
		// On 32-bit signed Int targets, values strictly above Uint32.MAX and below Int32.MIN must still fail.
		var overflowJsonl = StringTools.replace(baseJsonl, sentinel, "\"intValues\":[4294967296]");
		assertTrue(isErr(BirCodec.decodeProgram(overflowJsonl)), "decoder rejects 4294967296 (> Uint32.MAX)");
		var underflowJsonl = StringTools.replace(baseJsonl, sentinel, "\"intValues\":[-2147483649]");
		assertTrue(isErr(BirCodec.decodeProgram(underflowJsonl)), "decoder rejects -2147483649 (< Int32.MIN)");
		#end
	}

	static function testOptionalVarMetadataRoundTrip():Void {
		var prog = buildSampleProgram();
		var baseJsonl = BirCodec.encodeProgram(prog);
		assertTrue(baseJsonl.indexOf("\"isOptional\"") < 0, "required vars omit isOptional in JSON");

		// Inject isOptional:true on the first variable object via span anchor
		var vMarker = "\"isCaptured\":false,";
		assertTrue(baseJsonl.indexOf(vMarker) >= 0, "var fixture marker present");
		var injected = baseJsonl;
		var pos = injected.indexOf(vMarker);
		if (pos >= 0) {
			var spanKeyPos = injected.indexOf("\"span\":", pos);
			var spanObjEnd = spanKeyPos >= 0 ? injected.indexOf("}", spanKeyPos) : -1;
			if (spanObjEnd > 0) {
				injected = injected.substr(0, spanObjEnd + 1) + ",\"isOptional\":true" + injected.substr(spanObjEnd + 1);
			}
		}
		switch (BirCodec.decodeProgram(injected)) {
			case Err(msg):
				assertTrue(false, "decode isOptional:true failed: " + msg);
			case Ok(decoded):
				var reencoded = BirCodec.encodeProgram(decoded);
				assertTrue(reencoded.indexOf("\"isOptional\":true") >= 0, "isOptional:true preserved on re-encode");
				switch (BirCodec.decodeProgram(reencoded)) {
					case Err(msg2):
						assertTrue(false, "re-decode isOptional:true failed: " + msg2);
					case Ok(decoded2):
						assertEqStr(BirCodec.encodeProgram(decoded2), reencoded, "isOptional round-trip idempotent");
				}
		}
		var badType = StringTools.replace(injected, "\"isOptional\":true", "\"isOptional\":\"yes\"");
		assertTrue(isErr(BirCodec.decodeProgram(badType)), "decoder rejects non-bool isOptional");

		// Inject defaultExpr (ICInt(7)) on the first variable object
		var defExprJson = "{\"kind\":{\"k\":\"const\",\"c\":{\"k\":\"int\",\"v\":7}},\"ty\":{\"k\":\"int\",\"w\":32},\"span\":{\"fileIdx\":0,\"start\":0,\"end\":1,\"line\":1,\"col\":1},\"floatRole\":\"none\",\"useMode\":\"read\"}";
		var withDef = StringTools.replace(injected, "\"isOptional\":true", "\"isOptional\":true,\"defaultExpr\":" + defExprJson);
		assertTrue(baseJsonl.indexOf("\"defaultExpr\"") < 0, "vars without defaultExpr omit it in JSON");
		switch (BirCodec.decodeProgram(withDef)) {
			case Err(msg):
				assertTrue(false, "decode defaultExpr failed: " + msg);
			case Ok(decodedDef):
				var reencodedDef = BirCodec.encodeProgram(decodedDef);
				assertTrue(reencodedDef.indexOf("\"defaultExpr\"") >= 0, "defaultExpr preserved on re-encode");
				switch (BirCodec.decodeProgram(reencodedDef)) {
					case Err(msg2):
						assertTrue(false, "re-decode defaultExpr failed: " + msg2);
					case Ok(decodedDef2):
						assertEqStr(BirCodec.encodeProgram(decodedDef2), reencodedDef, "defaultExpr round-trip idempotent");
				}
		}
		var badDef = StringTools.replace(injected, "\"isOptional\":true", "\"isOptional\":true,\"defaultExpr\":\"bad\"");
		assertTrue(isErr(BirCodec.decodeProgram(badDef)), "decoder rejects non-object defaultExpr");
	}

	static function testWu02BeepMetadataRoundTrip():Void {
		// Verify FloatRole variants and CapFlags.CAP_ASYNC constants remain intact
		var roles:Array<FloatRole> = [FRNone, FRValue, FRAccumulator, FRBits, FRWire, FRNumericHelper, FRIntToFloat];
		var ri = 0;
		while (ri < roles.length) {
			var rs = IrTypeUtil.floatRoleToString(roles[ri]);
			assertTrue(IrTypeUtil.floatRoleFromString(rs) == roles[ri], "FloatRole round-trip: " + rs);
			ri = ri + 1;
		}
		assertEqInt(CapFlags.CAP_ASYNC, 0x0020, "CapFlags.CAP_ASYNC remains 0x0020");

		var namedRecTy = TAnon(901, [
			{name: "x", ty: TInt(32), isOptional: false, isFinal: true, declOrder: 0, originTag: RONamed},
			{name: "y", ty: TInt(32), isOptional: true, isFinal: false, declOrder: 1, originTag: ROProjection}
		]);
		var ownedArg:IrVar = {
			id: 11,
			name: "p",
			ty: namedRecTy,
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMMove,
			span: sp(10),
			ownership: OKOwned,
			nonEscapingMut: false
		};
		var inoutArg:IrVar = {
			id: 12,
			name: "acc",
			ty: TFloat(FRAccumulator),
			isMutable: true,
			isInout: true,
			isCaptured: false,
			floatRole: FRAccumulator,
			useMode: UMMutBorrow,
			span: sp(11),
			ownership: OKInout,
			nonEscapingMut: true
		};
		var ff:IrFlowFrameDesc = {
			stateCount: 2,
			liveVarIdsByState: [[11], [11, 12]],
			suspendSpanLines: [12, 15]
		};
		var ds:IrDeferStackDesc = {
			entries: [
				{id: 1, scopeDepth: 0, capturedVarIds: [11], span: sp(13)},
				{id: 2, scopeDepth: 1, capturedVarIds: [11, 12], span: sp(14)}
			]
		};
		var fnField:IrField = {
			name: "step",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "p", ty: namedRecTy, isOptional: false}, {name: "acc", ty: TFloat(FRAccumulator), isOptional: false}], TInt(32)),
			kind: IFKMethod({
				args: [ownedArg, inoutArg],
				retTy: TInt(32),
				body: {kind: EConst(ICInt(0)), ty: TInt(32), span: sp(16), floatRole: FRNone, useMode: UMRead},
				span: sp(10),
				resultEscape: REValueResult,
				flowFrame: ff,
				deferStack: ds
			}),
			init: null,
			declOrder: 0,
			span: sp(10)
		};
		var cls:IrClassDecl = {
			typeId: 201,
			fullName: "beep.Sample",
			pack: ["beep"],
			name: "Sample",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRDataClass,
			capFlags: CapFlags.CAP_ASYNC,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [fnField],
			statics: [],
			declOrder: 0,
			span: sp(1),
			containsCowContainer: true,
			originTag: RONamed
		};
		var en:IrEnumDecl = {
			typeId: 202,
			fullName: "beep.State",
			pack: ["beep"],
			name: "State",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Ok", index: 0, args: [{
					id: 21, name: "v", ty: TInt(32), isMutable: false, isInout: false, isCaptured: false,
					floatRole: FRNone, useMode: UMRead, span: sp(20), ownership: OKShared
				}], ty: TEnum("beep.State", []), declOrder: 0, span: sp(20)}
			],
			declOrder: 1,
			span: sp(20),
			containsCowContainer: true
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [{name: "beep.Sample", fileIdx: 0, filePath: "beep/Sample.bp", imports: [], decls: [IDClass(cls), IDEnum(en)], dataTables: [], span: sp(1)}],
			mainModule: "beep.Sample",
			mainType: "beep.Sample",
			ownership: OKOwned,
			resultEscape: REValueResult,
			nonEscapingMut: true,
			containsCowContainer: true,
			originTag: RONamed
		};

		assertTrue(!isErr(BirVerify.verifyProgram(prog)), "WU-02 valid program verifies");
		var encoded = BirCodec.encodeProgram(prog);
		assertTrue(encoded.indexOf("\"ownership\":\"owned\"") >= 0, "encoded header ownership");
		assertTrue(encoded.indexOf("\"resultEscape\":\"valueResult\"") >= 0, "encoded resultEscape");
		assertTrue(encoded.indexOf("\"containsCowContainer\":true") >= 0, "encoded containsCowContainer");
		assertTrue(encoded.indexOf("\"flowFrame\"") >= 0, "encoded flowFrame");
		assertTrue(encoded.indexOf("\"deferStack\"") >= 0, "encoded deferStack");

		switch (BirCodec.decodeProgram(encoded)) {
			case Err(msg):
				assertTrue(false, "WU-02 decode failed: " + msg);
			case Ok(dec):
				assertTrue(!isErr(BirVerify.verifyProgram(dec)), "WU-02 decoded program verifies");
				assertTrue(dec.ownership == OKOwned, "decoded header ownership");
				assertTrue(dec.resultEscape == REValueResult, "decoded header resultEscape");
				assertTrue(dec.nonEscapingMut == true, "decoded header nonEscapingMut");
				assertTrue(dec.containsCowContainer == true, "decoded header containsCowContainer");
				assertTrue(dec.originTag == RONamed, "decoded header originTag");
				assertEqStr(BirCodec.encodeProgram(dec), encoded, "WU-02 round-trip idempotent");
		}

		// Negative: conflicting ownership with isInout=true
		var badArg1:IrVar = {
			id: 12, name: "acc", ty: TFloat(FRAccumulator), isMutable: true, isInout: true, isCaptured: false,
			floatRole: FRAccumulator, useMode: UMMutBorrow, span: sp(11), ownership: OKBorrowed
		};
		var badProg1:IrProgram = {
			formatVersion: 1,
			modules: [{name: "beep.Sample", fileIdx: 0, filePath: "beep/Sample.bp", imports: [], decls: [IDClass({
				typeId: 201, fullName: "beep.Sample", pack: ["beep"], name: "Sample", meta: [],
				metaFlags: DeclMetaFlags.NONE, reprRole: RRDataClass, capFlags: 0,
				classKind: CKNormal, typeParams: [], superClass: null, interfaces: [], ctor: null,
				fields: [{
					name: "bad", meta: [], isPublic: true, isStatic: false, isFinal: false,
					isInline: false, isOverride: false, isExtern: false, ty: TVoid,
					kind: IFKMethod({args: [badArg1], retTy: TVoid, body: null, span: sp(1)}),
					init: null, declOrder: 0, span: sp(1)
				}],
				statics: [], declOrder: 0, span: sp(1)
			})], dataTables: [], span: sp(1)}],
			mainModule: null, mainType: null
		};
		assertTrue(isErr(BirVerify.verifyProgram(badProg1)), "verify rejects isInout=true with OKBorrowed");

		// Negative: conflicting ownership=OKInout with isInout=false
		var badArg2:IrVar = {
			id: 12, name: "acc", ty: TFloat(FRAccumulator), isMutable: true, isInout: false, isCaptured: false,
			floatRole: FRAccumulator, useMode: UMMutBorrow, span: sp(11), ownership: OKInout
		};
		var badProg2:IrProgram = {
			formatVersion: 1,
			modules: [{name: "beep.Sample", fileIdx: 0, filePath: "beep/Sample.bp", imports: [], decls: [IDClass({
				typeId: 201, fullName: "beep.Sample", pack: ["beep"], name: "Sample", meta: [],
				metaFlags: DeclMetaFlags.NONE, reprRole: RRDataClass, capFlags: 0,
				classKind: CKNormal, typeParams: [], superClass: null, interfaces: [], ctor: null,
				fields: [{
					name: "bad", meta: [], isPublic: true, isStatic: false, isFinal: false,
					isInline: false, isOverride: false, isExtern: false, ty: TVoid,
					kind: IFKMethod({args: [badArg2], retTy: TVoid, body: null, span: sp(1)}),
					init: null, declOrder: 0, span: sp(1)
				}],
				statics: [], declOrder: 0, span: sp(1)
			})], dataTables: [], span: sp(1)}],
			mainModule: null, mainType: null
		};
		assertTrue(isErr(BirVerify.verifyProgram(badProg2)), "verify rejects OKInout with isInout=false");

		// Negative: missing declOrder on RONamed TAnon field
		var badRecProg:IrProgram = {
			formatVersion: 1,
			modules: [{name: "beep.Sample", fileIdx: 0, filePath: "beep/Sample.bp", imports: [], decls: [IDTypedef({
				typeId: 301, fullName: "beep.BadRec", pack: ["beep"], name: "BadRec", meta: [],
				metaFlags: DeclMetaFlags.NONE, typeParams: [],
				target: TAnon(902, [{name: "f", ty: TInt(32), isOptional: false, isFinal: false, originTag: RONamed}]),
				declOrder: 0, span: sp(1)
			})], dataTables: [], span: sp(1)}],
			mainModule: null, mainType: null
		};
		assertTrue(isErr(BirVerify.verifyProgram(badRecProg)), "verify rejects missing declOrder on RONamed TAnon field");

		// Negative: negative declOrder on ROProjection TAnon field
		var badProjProg:IrProgram = {
			formatVersion: 1,
			modules: [{name: "beep.Sample", fileIdx: 0, filePath: "beep/Sample.bp", imports: [], decls: [IDTypedef({
				typeId: 302, fullName: "beep.BadProj", pack: ["beep"], name: "BadProj", meta: [],
				metaFlags: DeclMetaFlags.NONE, typeParams: [],
				target: TAnon(903, [{name: "f", ty: TInt(32), isOptional: false, isFinal: false, declOrder: -1, originTag: ROProjection}]),
				declOrder: 0, span: sp(1)
			})], dataTables: [], span: sp(1)}],
			mainModule: null, mainType: null
		};
		assertTrue(isErr(BirVerify.verifyProgram(badProjProg)), "verify rejects negative declOrder on ROProjection TAnon field");

		// Negative: unknown ownership string rejected by decoder
		var badOwnEnc = StringTools.replace(encoded, "\"ownership\":\"owned\"", "\"ownership\":\"invalid_mode\"");
		assertTrue(isErr(BirCodec.decodeProgram(badOwnEnc)), "decoder rejects unknown ownership");
	}

	static function testWu03DataTableChunkingAndDigest():Void {
		// Positive 1: Legacy IrDataTable without optional WU-03 fields remains backward-compatible
		var legacyDt:IrDataTable = {
			name: "LegacyTable",
			kind: DKInts,
			intValues: [1, 2, 3, 4],
			stringValues: [],
			floatValues: [],
			byteValues: [],
			declOrder: 0
		};
		var legacyProg:IrProgram = {
			formatVersion: 1,
			modules: [{name: "beep.DataLegacy", fileIdx: 0, filePath: "beep/DataLegacy.bp", imports: [], decls: [], dataTables: [legacyDt], span: sp(1)}],
			mainModule: null,
			mainType: null
		};
		assertTrue(!isErr(BirVerify.verifyProgram(legacyProg)), "WU-03 legacy IrDataTable verifies");
		switch (BirCodec.decodeProgram(BirCodec.encodeProgram(legacyProg))) {
			case Err(msg):
				assertTrue(false, "WU-03 legacy decode failed: " + msg);
			case Ok(dec):
				assertTrue(!isErr(BirVerify.verifyProgram(dec)), "WU-03 decoded legacy IrDataTable verifies");
				assertEqInt(dec.modules[0].dataTables[0].intValues.length, 4, "WU-03 legacy intValues preserved");
				assertTrue(dec.modules[0].dataTables[0].tableId == null, "WU-03 legacy tableId stays null");
		}

		// Positive 2: 128 KiB synthetic table with chunkSize = 16384 yields 8 exact chunks + matching SHA-256 prefix16
		var totalBytes = 131072;
		var chunkSize = 16384;
		var rawValues:Array<Int> = [];
		var rawBytes = Bytes.alloc(totalBytes);
		var bi = 0;
		while (bi < totalBytes) {
			var v = (bi * 31 + 17) & 0xFF;
			rawValues.push(v);
			rawBytes.set(bi, v);
			bi = bi + 1;
		}
		var fullHash = Sha256.make(rawBytes);
		var expectedPrefix = Bytes.alloc(16);
		expectedPrefix.blit(0, fullHash, 0, 16);

		var bigDt:IrDataTable = {
			name: "GraphemeSynth128K",
			kind: DKBytes,
			intValues: [],
			stringValues: [],
			floatValues: [],
			byteValues: rawValues,
			declOrder: 0,
			tableId: 7,
			chunkSize: chunkSize,
			isExported: true,
			sha256Prefix16: expectedPrefix
		};
		var privateDt:IrDataTable = {
			name: "InternalScratch",
			kind: DKInts,
			intValues: [10, 20, 30],
			stringValues: [],
			floatValues: [],
			byteValues: [],
			declOrder: 1,
			tableId: 8,
			isExported: false
		};

		assertEqInt(IrDataTableUtil.chunkCount(bigDt), 8, "WU-03 128 KiB / 16384 = 8 chunks");
		var rebuilt:Array<Int> = [];
		var seenChunks = 0;
		IrDataTableUtil.forEachByteChunk(bigDt, function(idx:Int, chunk:Array<Int>):Void {
			assertEqInt(idx, seenChunks, "WU-03 chunk index monotonic");
			assertEqInt(chunk.length, chunkSize, "WU-03 chunk size exact 16384");
			var ci = 0;
			while (ci < chunk.length) {
				rebuilt.push(chunk[ci]);
				ci = ci + 1;
			}
			seenChunks = seenChunks + 1;
		});
		assertEqInt(seenChunks, 8, "WU-03 iterated 8 chunks");
		assertEqInt(rebuilt.length, totalBytes, "WU-03 rebuilt byte length == 131072");
		var mismatch = false;
		var ri = 0;
		while (ri < totalBytes) {
			if (rebuilt[ri] != rawValues[ri]) {
				mismatch = true;
				break;
			}
			ri = ri + 1;
		}
		assertTrue(!mismatch, "WU-03 chunk concatenation matches input byte-for-byte");
		assertTrue(IrDataTableUtil.bytesEqual(IrDataTableUtil.computeSha256Prefix16(bigDt), expectedPrefix), "WU-03 computeSha256Prefix16 matches Sha256.make");

		var exported = IrDataTableUtil.exportedTableDigests([bigDt, privateDt]);
		assertEqInt(exported.length, 1, "WU-03 exportedTableDigests only includes exported tables");
		assertEqStr(exported[0].name, "GraphemeSynth128K", "WU-03 exported table name matches");
		assertTrue(IrDataTableUtil.bytesEqual(exported[0].sha256Prefix16, expectedPrefix), "WU-03 exported digest matches prefix16");

		var chunkProg:IrProgram = {
			formatVersion: 1,
			modules: [{name: "beep.DataBig", fileIdx: 0, filePath: "beep/DataBig.bp", imports: [], decls: [], dataTables: [bigDt, privateDt], span: sp(1)}],
			mainModule: null,
			mainType: null
		};
		assertTrue(!isErr(BirVerify.verifyProgram(chunkProg)), "WU-03 valid chunked program verifies");

		var encoded = BirCodec.encodeProgram(chunkProg);
		assertTrue(encoded.indexOf("\"tableId\":7") >= 0, "WU-03 encoded tableId");
		assertTrue(encoded.indexOf("\"chunkSize\":16384") >= 0, "WU-03 encoded chunkSize");
		assertTrue(encoded.indexOf("\"isExported\":true") >= 0, "WU-03 encoded isExported");
		assertTrue(encoded.indexOf("\"sha256Prefix16\":\"" + IrDataTableUtil.bytesToHex(expectedPrefix) + "\"") >= 0, "WU-03 encoded sha256Prefix16 hex");
		switch (BirCodec.decodeProgram(encoded)) {
			case Err(msg):
				assertTrue(false, "WU-03 chunked decode failed: " + msg);
			case Ok(dec):
				assertTrue(!isErr(BirVerify.verifyProgram(dec)), "WU-03 decoded chunked program verifies");
				var d0 = dec.modules[0].dataTables[0];
				assertTrue(d0.tableId == 7, "WU-03 decoded tableId == 7");
				assertTrue(d0.chunkSize == 16384, "WU-03 decoded chunkSize == 16384");
				assertTrue(d0.isExported == true, "WU-03 decoded isExported == true");
				assertTrue(d0.sha256Prefix16 != null && IrDataTableUtil.bytesEqual(d0.sha256Prefix16, expectedPrefix), "WU-03 decoded sha256Prefix16 matches");
		}

		// Negative 1: chunkSize == 0 rejected
		var badCs0:IrDataTable = {name: "BadCs0", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2], declOrder: 0, chunkSize: 0};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [badCs0], span: sp(1)})), "WU-03 rejects chunkSize == 0");

		// Negative 2: chunkSize < 0 rejected
		var badCsNeg:IrDataTable = {name: "BadCsNeg", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2], declOrder: 0, chunkSize: -16};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [badCsNeg], span: sp(1)})), "WU-03 rejects chunkSize < 0");

		// Negative 3: truncated sha256Prefix16 rejected
		var shortHash = Bytes.alloc(8);
		shortHash.blit(0, expectedPrefix, 0, 8);
		var badShort:IrDataTable = {name: "BadShort", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2], declOrder: 0, sha256Prefix16: shortHash};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [badShort], span: sp(1)})), "WU-03 rejects truncated sha256Prefix16");

		// Negative 4: mismatched sha256Prefix16 on exported table rejected
		var wrongHash = Bytes.alloc(16);
		wrongHash.blit(0, expectedPrefix, 0, 16);
		wrongHash.set(0, wrongHash.get(0) ^ 0xFF);
		var badDigest:IrDataTable = {name: "BadDigest", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2, 3], declOrder: 0, isExported: true, sha256Prefix16: wrongHash};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [badDigest], span: sp(1)})), "WU-03 rejects mismatched exported sha256Prefix16");

		// Negative 5: duplicate tableId rejected
		var dupA:IrDataTable = {name: "DupA", kind: DKInts, intValues: [1], stringValues: [], floatValues: [], byteValues: [], declOrder: 0, tableId: 42};
		var dupB:IrDataTable = {name: "DupB", kind: DKInts, intValues: [2], stringValues: [], floatValues: [], byteValues: [], declOrder: 1, tableId: 42};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [dupA, dupB], span: sp(1)})), "WU-03 rejects duplicate tableId");

		// Negative 6: negative tableId rejected
		var negTid:IrDataTable = {name: "NegTid", kind: DKInts, intValues: [1], stringValues: [], floatValues: [], byteValues: [], declOrder: 0, tableId: -1};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [negTid], span: sp(1)})), "WU-03 rejects negative tableId");

		// Negative 7: invalid hex in sha256Prefix16 rejected by decoder
		var badHexEnc = StringTools.replace(encoded, IrDataTableUtil.bytesToHex(expectedPrefix), "abc");
		assertTrue(isErr(BirCodec.decodeProgram(badHexEnc)), "WU-03 decoder rejects odd-length sha256Prefix16 hex");

		// Edge 1: Empty byte table
		var emptyDt:IrDataTable = {name: "EmptyBytes", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [], declOrder: 0, chunkSize: 16};
		assertEqInt(IrDataTableUtil.chunkCount(emptyDt), 0, "WU-03 empty table chunkCount == 0");
		assertEqInt(IrDataTableUtil.getByteChunk(emptyDt, 0).length, 0, "WU-03 empty table getByteChunk(0) empty");
		assertEqInt(IrDataTableUtil.payloadBytes(emptyDt).length, 0, "WU-03 empty table payloadBytes length == 0");

		// Edge 2: Less than 1 chunk, non-divisible remainder chunk, and out-of-bounds chunkIndex
		var smallDt:IrDataTable = {name: "SmallBytes", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2, 3], declOrder: 0, chunkSize: 8};
		assertEqInt(IrDataTableUtil.chunkCount(smallDt), 1, "WU-03 sub-chunk table chunkCount == 1");
		assertEqInt(IrDataTableUtil.getByteChunk(smallDt, 0).length, 3, "WU-03 sub-chunk table chunk 0 length == 3");
		assertEqInt(IrDataTableUtil.getByteChunk(smallDt, -1).length, 0, "WU-03 sub-chunk table chunk -1 empty");
		assertEqInt(IrDataTableUtil.getByteChunk(smallDt, 1).length, 0, "WU-03 sub-chunk table chunk >= chunkCount empty");

		var remDt:IrDataTable = {name: "RemBytes", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [10, 20, 30, 40, 50], declOrder: 0, chunkSize: 2};
		assertEqInt(IrDataTableUtil.chunkCount(remDt), 3, "WU-03 5 bytes / 2 = 3 chunks");
		assertEqInt(IrDataTableUtil.getByteChunk(remDt, 2).length, 1, "WU-03 remainder chunk length == 1");
		assertEqInt(IrDataTableUtil.getByteChunk(remDt, 2)[0], 50, "WU-03 remainder chunk byte == 50");
		assertEqInt(IrDataTableUtil.getByteChunk(remDt, -1).length, 0, "WU-03 remainder table chunk -1 empty");
		assertEqInt(IrDataTableUtil.getByteChunk(remDt, 3).length, 0, "WU-03 remainder table chunk >= chunkCount empty");

		// Edge 3: forEachByteChunk on DKInts invokes callback 0 times
		var nonByteCalls = 0;
		IrDataTableUtil.forEachByteChunk(privateDt, function(_idx:Int, _chunk:Array<Int>):Void {
			nonByteCalls = nonByteCalls + 1;
		});
		assertEqInt(nonByteCalls, 0, "WU-03 forEachByteChunk on DKInts calls fn 0 times");

		// Negative 8: mismatched sha256Prefix16 on non-exported tables (isExported: false and null) rejected
		var badDigestFalse:IrDataTable = {name: "BadDigestFalse", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2, 3], declOrder: 0, isExported: false, sha256Prefix16: wrongHash};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [badDigestFalse], span: sp(1)})), "WU-03 rejects mismatched sha256Prefix16 with isExported=false");
		var badDigestNull:IrDataTable = {name: "BadDigestNull", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2, 3], declOrder: 0, sha256Prefix16: wrongHash};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [badDigestNull], span: sp(1)})), "WU-03 rejects mismatched sha256Prefix16 with isExported=null");

		// Negative 9: oversized (> 16 bytes) sha256Prefix16 rejected
		var longHash = Bytes.alloc(17);
		longHash.blit(0, expectedPrefix, 0, 16);
		longHash.set(16, 0xAB);
		var badLong:IrDataTable = {name: "BadLong", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2], declOrder: 0, sha256Prefix16: longHash};
		assertTrue(isErr(BirVerify.verifyModule({name: "m", fileIdx: 0, filePath: "m.bp", imports: [], decls: [], dataTables: [badLong], span: sp(1)})), "WU-03 rejects oversized (> 16 bytes) sha256Prefix16");

		// Positive 3: same tableId across different modules verifies
		var modDtA:IrDataTable = {name: "ModATable", kind: DKInts, intValues: [1], stringValues: [], floatValues: [], byteValues: [], declOrder: 0, tableId: 99};
		var modDtB:IrDataTable = {name: "ModBTable", kind: DKInts, intValues: [2], stringValues: [], floatValues: [], byteValues: [], declOrder: 0, tableId: 99};
		var crossModProg:IrProgram = {
			formatVersion: 1,
			modules: [
				{name: "beep.ModA", fileIdx: 0, filePath: "beep/ModA.bp", imports: [], decls: [], dataTables: [modDtA], span: sp(1)},
				{name: "beep.ModB", fileIdx: 1, filePath: "beep/ModB.bp", imports: [], decls: [], dataTables: [modDtB], span: sp(1)}
			],
			mainModule: null,
			mainType: null
		};
		assertTrue(!isErr(BirVerify.verifyProgram(crossModProg)), "WU-03 allows same tableId across different modules");

		// Positive/Negative: hexToBytes uppercase A-F accepted, invalid chars rejected
		switch (IrDataTableUtil.hexToBytes("0A1B2C3D4E5F")) {
			case Ok(hb):
				assertEqInt(hb.length, 6, "WU-03 hexToBytes uppercase length == 6");
				assertEqInt(hb.get(0), 0x0A, "WU-03 hexToBytes uppercase byte 0 == 0x0A");
				assertEqInt(hb.get(5), 0x5F, "WU-03 hexToBytes uppercase byte 5 == 0x5F");
			case Err(msg):
				assertTrue(false, "WU-03 hexToBytes uppercase failed: " + msg);
		}
		assertTrue(isErr(IrDataTableUtil.hexToBytes("zz")), "WU-03 hexToBytes rejects invalid hex chars 'zz'");
	}

	static function assertErrContains<T>(res:BirResult<T, String>, needle:String, label:String):Void {
		switch (res) {
			case Ok(_):
				failed = readFailed() + 1;
				log("FAIL: " + label + " (expected Err containing '" + needle + "', got Ok)");
			case Err(msg):
				if (msg.indexOf(needle) >= 0) {
					passed = readPassed() + 1;
				} else {
					failed = readFailed() + 1;
					log("FAIL: " + label + " (expected Err containing '" + needle + "', got '" + msg + "')");
				}
		}
	}

	static function makeWu04Enum():IrEnumDecl {
		return {
			typeId: 500,
			fullName: "beep.Shape",
			pack: ["beep"],
			name: "Shape",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.CAP_SEALED,
			typeParams: [],
			ctors: [
				{
					name: "Circle",
					index: 0,
					args: [mkVar(1, "radius", TFloat(FRValue), 10, FRValue, UMRead)],
					ty: TFn([{name: "radius", ty: TFloat(FRValue), isOptional: false}], TEnum("beep.Shape", [])),
					declOrder: 0,
					span: sp(10)
				},
				{
					name: "Empty",
					index: 1,
					args: [],
					ty: TEnum("beep.Shape", []),
					declOrder: 1,
					span: sp(11)
				}
			],
			declOrder: 0,
			span: sp(9)
		};
	}

	static function makeWu04Class(typeId:Int, fullName:String, name:String, role:ReprRole, metaFlags:Int, fields:Array<IrField>, declOrder:Int, span:IrSpan):IrClassDecl {
		return {
			typeId: typeId,
			fullName: fullName,
			pack: ["beep"],
			name: name,
			meta: [],
			metaFlags: metaFlags,
			reprRole: role,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: fields,
			statics: [],
			declOrder: declOrder,
			span: span
		};
	}

	static function makeDataField(name:String, ty:IrType, declOrder:Int, line:Int):IrField {
		return {
			name: name,
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: ty,
			kind: IFKVar(true, false),
			init: null,
			declOrder: declOrder,
			span: sp(line)
		};
	}

	static function makeMethodField(name:String, args:Array<IrVar>, body:IrExpr, declOrder:Int, line:Int, deferStack:Null<IrDeferStackDesc>, flowFrame:Null<IrFlowFrameDesc>):IrField {
		var fnObj:IrFunc = {
			args: args,
			retTy: TInt(32),
			body: body,
			span: sp(line),
			resultEscape: REValueResult
		};
		if (deferStack != null) {
			fnObj.deferStack = deferStack;
		}
		if (flowFrame != null) {
			fnObj.flowFrame = flowFrame;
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
			ty: TFn([], TInt(32)),
			kind: IFKMethod(fnObj),
			init: null,
			declOrder: declOrder,
			span: sp(line)
		};
	}

	static function testWu04VerifyRulesAndLifecycle():Void {
		var shapeEnum = makeWu04Enum();
		// Single-field @:valueType newtype (valid RB01)
		var newtypeCls = makeWu04Class(501, "beep.UserId", "UserId", RRValueType, DeclMetaFlags.VALUE_TYPE, [
			makeDataField("raw", TInt(32), 0, 15)
		], 1, sp(14));
		// Multi-field named record as plain class (valid RB01)
		var recordCls = makeWu04Class(502, "beep.Point", "Point", RRPlainClass, DeclMetaFlags.NONE, [
			makeDataField("x", TFloat(FRValue), 0, 20),
			makeDataField("y", TFloat(FRValue), 1, 21)
		], 2, sp(19));

		// Positive: exhaustive match_variant + unique IrVar.id + DeferStack live capture + FlowFrame handoff + valid branch drops
		var vShape = mkVar(1, "s", TEnum("beep.Shape", []), 30, FRNone, UMBorrow);
		var vDef = mkVar(2, "d", TInt(32), 31, FRNone, UMRead);
		var vTmp = mkVar(3, "tmp", TInt(32), 32, FRNone, UMRead);
		var vFlow = mkVar(4, "f", TInt(32), 33, FRNone, UMRead);
		var vBranch = mkVar(5, "b", TInt(32), 34, FRNone, UMRead);

		var validBody = ex(EBlock([
			ex(EVar(vDef, ex(EConst(ICInt(10)), TInt(32), 31, FRNone, UMNone)), TVoid, 31, FRNone, UMWrite),
			ex(EVar(vTmp, ex(EConst(ICInt(20)), TInt(32), 32, FRNone, UMNone)), TVoid, 32, FRNone, UMWrite),
			ex(EVar(vFlow, ex(EConst(ICInt(30)), TInt(32), 33, FRNone, UMNone)), TVoid, 33, FRNone, UMWrite),
			ex(EVar(vBranch, ex(EConst(ICInt(40)), TInt(32), 34, FRNone, UMNone)), TVoid, 34, FRNone, UMWrite),
			ex(EIf(
				ex(EConst(ICBool(true)), TBool, 35, FRNone, UMNone),
				ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vBranch), TInt(32), 36, FRNone, UMRead)), TVoid, 36, FRNone, UMNone),
				ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vBranch), TInt(32), 37, FRNone, UMRead)), TVoid, 37, FRNone, UMNone)
			), TVoid, 35, FRNone, UMNone),
			// Move then reassign then read (valid)
			ex(EMeta({name: "move_local", params: []}, ex(ELocal(vTmp), TInt(32), 38, FRNone, UMMove)), TVoid, 38, FRNone, UMNone),
			ex(EBinOp(BOAssign, ex(ELocal(vTmp), TInt(32), 39, FRNone, UMWrite), ex(EConst(ICInt(99)), TInt(32), 39, FRNone, UMNone)), TInt(32), 39, FRNone, UMWrite),
			ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vTmp), TInt(32), 40, FRNone, UMRead)), TVoid, 40, FRNone, UMNone),
			// Suspend handoff keeps vFlow live without drop_local
			ex(EMeta({name: "await", params: ["0"]}, ex(EConst(ICInt(0)), TInt(32), 41, FRNone, UMNone)), TInt(32), 41, FRNone, UMNone),
			// Exhaustive match_variant switch with verified arity
			ex(ESwitch(
				ex(ELocal(vShape), TEnum("beep.Shape", []), 42, FRNone, UMBorrow),
				[
					{
						values: [ex(EConst(ICString("Circle")), TString, 43, FRNone, UMNone)],
						body: ex(EMeta({name: "match_variant", params: ["beep.Shape", "Circle", "1"]}, ex(EEnumParameter(ex(ELocal(vShape), TEnum("beep.Shape", []), 43, FRNone, UMBorrow), "beep.Shape", "Circle", 0), TFloat(FRValue), 43, FRValue, UMRead)), TFloat(FRValue), 43, FRValue, UMRead),
						span: sp(43)
					},
					{
						values: [ex(EConst(ICString("Empty")), TString, 44, FRNone, UMNone)],
						body: ex(EMeta({name: "match_variant", params: ["beep.Shape", "Empty", "0"]}, ex(EConst(ICInt(0)), TInt(32), 44, FRNone, UMNone)), TInt(32), 44, FRNone, UMNone),
						span: sp(44)
					}
				],
				null,
				true
			), TInt(32), 42, FRNone, UMNone),
			// Return reads defer-captured vDef without dropping it
			ex(EReturn(ex(ELocal(vDef), TInt(32), 45, FRNone, UMRead)), TVoid, 45, FRNone, UMNone)
		]), TVoid, 30, FRNone, UMNone);

		var validDefer:IrDeferStackDesc = {
			entries: [{id: 0, scopeDepth: 1, capturedVarIds: [2], span: sp(31)}]
		};
		var validFlow:IrFlowFrameDesc = {
			stateCount: 1,
			liveVarIdsByState: [[4]],
			suspendSpanLines: [41]
		};
		var runnerCls = makeWu04Class(503, "beep.Runner", "Runner", RRTopLevel, DeclMetaFlags.NONE, [
			makeMethodField("run", [vShape], validBody, 0, 30, validDefer, validFlow)
		], 3, sp(29));

		var validProg:IrProgram = {
			formatVersion: 1,
			modules: [{
				name: "beep.Wu04Valid",
				fileIdx: 0,
				filePath: "beep/Wu04Valid.beep",
				imports: [],
				decls: [IDEnum(shapeEnum), IDClass(newtypeCls), IDClass(recordCls), IDClass(runnerCls)],
				dataTables: [],
				span: sp(1)
			}],
			mainModule: null,
			mainType: null,
			ownership: OKOwned,
			resultEscape: REValueResult
		};
		assertTrue(!isErr(BirVerify.verifyProgram(validProg)), "WU-04 valid program passes BirVerify");
		assertTrue(!isErr(BirVerify.verifyMatchVariant(shapeEnum, [{ctorName: "Circle", bindCount: 1, span: sp(43)}], true)), "WU-04 verifyMatchVariant with default arm passes");

		// Negative 1: RB01 - multi-field @:valueType class rejected
		var badValueTypeCls = makeWu04Class(510, "beep.BadPair", "BadPair", RRValueType, DeclMetaFlags.VALUE_TYPE, [
			makeDataField("a", TInt(32), 0, 50),
			makeDataField("b", TInt(32), 1, 51)
		], 4, sp(49));
		assertErrContains(BirVerify.verifyModule({
			name: "beep.BadRb01", fileIdx: 0, filePath: "beep/BadRb01.beep", imports: [],
			decls: [IDClass(badValueTypeCls)], dataTables: [], span: sp(1)
		}), "RB01:", "WU-04 RB01 rejects multi-field @:valueType class");

		// Negative 2: RB02 - mismatched arity in match_variant rejected
		assertErrContains(BirVerify.verifyMatchVariant(shapeEnum, [
			{ctorName: "Circle", bindCount: 2, span: sp(52)},
			{ctorName: "Empty", bindCount: 0, span: sp(53)}
		], false), "RB02:", "WU-04 RB02 rejects mismatched match_variant arity");

		var badMvBody = ex(EMeta({name: "match_variant", params: ["beep.Shape", "Circle", "2"]}, ex(EConst(ICInt(0)), TInt(32), 54, FRNone, UMNone)), TInt(32), 54, FRNone, UMNone);
		assertErrContains(BirVerify.verifyProgram({
			formatVersion: 1,
			modules: [{name: "beep.BadRb02", fileIdx: 0, filePath: "beep/BadRb02.beep", imports: [], decls: [
				IDEnum(shapeEnum),
				IDClass(makeWu04Class(511, "beep.R2", "R2", RRTopLevel, DeclMetaFlags.NONE, [makeMethodField("f", [], badMvBody, 0, 54, null, null)], 1, sp(54)))
			], dataTables: [], span: sp(1)}],
			mainModule: null, mainType: null, resultEscape: REValueResult
		}), "RB02:", "WU-04 RB02 rejects EMeta match_variant arity mismatch");

		// Negative 3: RB02 - EEnumParameter out-of-range paramIndex rejected
		var badParamBody = ex(EEnumParameter(ex(ELocal(vShape), TEnum("beep.Shape", []), 55, FRNone, UMBorrow), "beep.Shape", "Circle", 1), TFloat(FRValue), 55, FRValue, UMRead);
		assertErrContains(BirVerify.verifyProgram({
			formatVersion: 1,
			modules: [{name: "beep.BadRb02b", fileIdx: 0, filePath: "beep/BadRb02b.beep", imports: [], decls: [
				IDEnum(shapeEnum),
				IDClass(makeWu04Class(512, "beep.R2b", "R2b", RRTopLevel, DeclMetaFlags.NONE, [makeMethodField("f", [vShape], badParamBody, 0, 55, null, null)], 1, sp(55)))
			], dataTables: [], span: sp(1)}],
			mainModule: null, mainType: null, resultEscape: REValueResult
		}), "RB02:", "WU-04 RB02 rejects EEnumParameter out-of-range paramIndex");

		// Negative 4: RB03 - duplicate IrVar.id within function rejected
		var dupArg = mkVar(1, "other", TInt(32), 60, FRNone, UMRead);
		var dupLocal = mkVar(1, "shadow", TInt(32), 61, FRNone, UMRead);
		var badRb03Body = ex(EVar(dupLocal, ex(EConst(ICInt(0)), TInt(32), 61, FRNone, UMNone)), TVoid, 61, FRNone, UMWrite);
		assertErrContains(BirVerify.verifyModule({
			name: "beep.BadRb03", fileIdx: 0, filePath: "beep/BadRb03.beep", imports: [],
			decls: [IDClass(makeWu04Class(513, "beep.R3", "R3", RRTopLevel, DeclMetaFlags.NONE, [makeMethodField("f", [dupArg], badRb03Body, 0, 60, null, null)], 0, sp(60)))],
			dataTables: [], span: sp(1)
		}), "RB03:", "WU-04 RB03 rejects duplicate IrVar.id");

		// Negative 5: RB04 - missing/invalid SourceMapOriginSpan rejected
		var zeroSpan:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 0, col: 0};
		var badRb04Body:IrExpr = {kind: EConst(ICInt(1)), ty: TInt(32), span: zeroSpan, floatRole: FRNone, useMode: UMNone};
		assertErrContains(BirVerify.verifyProgram({
			formatVersion: 1,
			modules: [{name: "beep.BadRb04", fileIdx: 0, filePath: "beep/BadRb04.beep", imports: [], decls: [
				IDClass(makeWu04Class(514, "beep.R4", "R4", RRTopLevel, DeclMetaFlags.NONE, [makeMethodField("f", [], badRb04Body, 0, 65, null, null)], 0, sp(65)))
			], dataTables: [], span: sp(1)}],
			mainModule: null, mainType: null, resultEscape: REValueResult
		}), "RB04:", "WU-04 RB04 rejects zero SourceMapOriginSpan in Beep-strict program");

		// Negative 6: Double-drop rejected
		var vx = mkVar(10, "x", TInt(32), 70, FRNone, UMRead);
		var doubleDropBody = ex(EBlock([
			ex(EVar(vx, ex(EConst(ICInt(1)), TInt(32), 70, FRNone, UMNone)), TVoid, 70, FRNone, UMWrite),
			ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vx), TInt(32), 71, FRNone, UMRead)), TVoid, 71, FRNone, UMNone),
			ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vx), TInt(32), 72, FRNone, UMRead)), TVoid, 72, FRNone, UMNone)
		]), TVoid, 70, FRNone, UMNone);
		assertErrContains(BirVerify.verifyModule({
			name: "beep.DoubleDrop", fileIdx: 0, filePath: "beep/DoubleDrop.beep", imports: [],
			decls: [IDClass(makeWu04Class(515, "beep.RD", "RD", RRTopLevel, DeclMetaFlags.NONE, [makeMethodField("f", [], doubleDropBody, 0, 70, null, null)], 0, sp(70)))],
			dataTables: [], span: sp(1)
		}), "LIFECYCLE_DOUBLE_DROP:", "WU-04 rejects double drop_local");

		// Negative 7: Use-after-move rejected
		var vm = mkVar(11, "m", TInt(32), 75, FRNone, UMRead);
		var useAfterMoveBody = ex(EBlock([
			ex(EVar(vm, ex(EConst(ICInt(5)), TInt(32), 75, FRNone, UMNone)), TVoid, 75, FRNone, UMWrite),
			ex(ELocal(vm), TInt(32), 76, FRNone, UMMove),
			ex(EReturn(ex(ELocal(vm), TInt(32), 77, FRNone, UMRead)), TVoid, 77, FRNone, UMNone)
		]), TVoid, 75, FRNone, UMNone);
		assertErrContains(BirVerify.verifyModule({
			name: "beep.UseAfterMove", fileIdx: 0, filePath: "beep/UseAfterMove.beep", imports: [],
			decls: [IDClass(makeWu04Class(516, "beep.RM", "RM", RRTopLevel, DeclMetaFlags.NONE, [makeMethodField("f", [], useAfterMoveBody, 0, 75, null, null)], 0, sp(75)))],
			dataTables: [], span: sp(1)
		}), "LIFECYCLE_USE_AFTER_MOVE:", "WU-04 rejects use-after-move");

		// Negative 8: Premature drop_local of DeferStack-captured var rejected
		var vd = mkVar(12, "dc", TInt(32), 80, FRNone, UMRead);
		var badDeferBody = ex(EBlock([
			ex(EVar(vd, ex(EConst(ICInt(7)), TInt(32), 80, FRNone, UMNone)), TVoid, 80, FRNone, UMWrite),
			ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vd), TInt(32), 81, FRNone, UMRead)), TVoid, 81, FRNone, UMNone),
			ex(EReturn(ex(EConst(ICInt(0)), TInt(32), 82, FRNone, UMNone)), TVoid, 82, FRNone, UMNone)
		]), TVoid, 80, FRNone, UMNone);
		assertErrContains(BirVerify.verifyModule({
			name: "beep.BadDefer", fileIdx: 0, filePath: "beep/BadDefer.beep", imports: [],
			decls: [IDClass(makeWu04Class(517, "beep.RDef", "RDef", RRTopLevel, DeclMetaFlags.NONE, [
				makeMethodField("f", [], badDeferBody, 0, 80, {entries: [{id: 0, scopeDepth: 1, capturedVarIds: [12], span: sp(80)}]}, null)
			], 0, sp(80)))],
			dataTables: [], span: sp(1)
		}), "LIFECYCLE_PREMATURE_DROP_DEFER:", "WU-04 rejects premature drop_local of defer-captured var");

		// Negative 9: drop_local on FlowFrame live handed-off slot at suspend point rejected
		var vf = mkVar(13, "fl", TInt(32), 85, FRNone, UMRead);
		var badFlowBody = ex(EBlock([
			ex(EVar(vf, ex(EConst(ICInt(8)), TInt(32), 85, FRNone, UMNone)), TVoid, 85, FRNone, UMWrite),
			ex(EMeta({name: "await", params: ["0"]}, ex(EConst(ICInt(0)), TInt(32), 86, FRNone, UMNone)), TInt(32), 86, FRNone, UMNone),
			ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vf), TInt(32), 87, FRNone, UMNone)), TVoid, 87, FRNone, UMNone)
		]), TVoid, 85, FRNone, UMNone);
		assertErrContains(BirVerify.verifyModule({
			name: "beep.BadFlow", fileIdx: 0, filePath: "beep/BadFlow.beep", imports: [],
			decls: [IDClass(makeWu04Class(518, "beep.RF", "RF", RRTopLevel, DeclMetaFlags.NONE, [
				makeMethodField("f", [], badFlowBody, 0, 85, null, {stateCount: 1, liveVarIdsByState: [[13]], suspendSpanLines: [86]})
			], 0, sp(85)))],
			dataTables: [], span: sp(1)
		}), "LIFECYCLE_DROP_FLOW_FRAME_LIVE:", "WU-04 rejects drop_local on FlowFrame handed-off slot");

		// Regression P1-1: sibling if/else branches reusing same IrVar.id trigger RB03
		var vSibA = mkVar(20, "a", TInt(32), 90, FRNone, UMRead);
		var vSibB = mkVar(20, "b", TInt(32), 91, FRNone, UMRead);
		var badSiblingRb03Body = ex(EIf(
			ex(EConst(ICBool(true)), TBool, 89, FRNone, UMNone),
			ex(EVar(vSibA, ex(EConst(ICInt(1)), TInt(32), 90, FRNone, UMNone)), TVoid, 90, FRNone, UMWrite),
			ex(EVar(vSibB, ex(EConst(ICInt(2)), TInt(32), 91, FRNone, UMNone)), TVoid, 91, FRNone, UMWrite)
		), TVoid, 89, FRNone, UMNone);
		assertErrContains(BirVerify.verifyModule({
			name: "beep.BadSiblingRb03", fileIdx: 0, filePath: "beep/BadSiblingRb03.beep", imports: [],
			decls: [IDClass(makeWu04Class(519, "beep.RSib", "RSib", RRTopLevel, DeclMetaFlags.NONE, [
				makeMethodField("f", [], badSiblingRb03Body, 0, 89, null, null)
			], 0, sp(89)))],
			dataTables: [], span: sp(1)
		}), "RB03:", "WU-04 P1-1 rejects duplicate IrVar.id across sibling if/else branches");

		// Regression P1-2: ETry catch dropping local then outer drop_local triggers LIFECYCLE_DOUBLE_DROP
		var vTry = mkVar(21, "tx", TInt(32), 95, FRNone, UMRead);
		var vErr = mkVar(22, "err", TString, 97, FRNone, UMRead);
		var badTryDropBody = ex(EBlock([
			ex(EVar(vTry, ex(EConst(ICInt(1)), TInt(32), 95, FRNone, UMNone)), TVoid, 95, FRNone, UMWrite),
			ex(ETry(
				ex(EBlock([]), TVoid, 96, FRNone, UMNone),
				[{
					local: vErr,
					body: ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vTry), TInt(32), 97, FRNone, UMRead)), TVoid, 97, FRNone, UMNone),
					span: sp(97)
				}]
			), TVoid, 96, FRNone, UMNone),
			ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vTry), TInt(32), 98, FRNone, UMRead)), TVoid, 98, FRNone, UMNone)
		]), TVoid, 95, FRNone, UMNone);
		assertErrContains(BirVerify.verifyModule({
			name: "beep.BadTryDrop", fileIdx: 0, filePath: "beep/BadTryDrop.beep", imports: [],
			decls: [IDClass(makeWu04Class(520, "beep.RTry", "RTry", RRTopLevel, DeclMetaFlags.NONE, [
				makeMethodField("f", [], badTryDropBody, 0, 95, null, null)
			], 0, sp(95)))],
			dataTables: [], span: sp(1)
		}), "LIFECYCLE_DOUBLE_DROP:", "WU-04 P1-2 rejects outer drop_local after ETry catch drop_local");

		// Regression P1-3: BOAssign left-hand ELocal with invalid span triggers RB04
		var vAssignBad:IrVar = {
			id: 23, name: "badLhs", ty: TInt(32), isMutable: true, isInout: false, isCaptured: false,
			floatRole: FRNone, useMode: UMWrite, span: zeroSpan
		};
		var badAssignBody = ex(EBinOp(
			BOAssign,
			{kind: ELocal(vAssignBad), ty: TInt(32), span: zeroSpan, floatRole: FRNone, useMode: UMWrite},
			ex(EConst(ICInt(42)), TInt(32), 101, FRNone, UMNone)
		), TInt(32), 100, FRNone, UMWrite);
		assertErrContains(BirVerify.verifyProgram({
			formatVersion: 1,
			modules: [{name: "beep.BadAssignRb04", fileIdx: 0, filePath: "beep/BadAssignRb04.beep", imports: [], decls: [
				IDClass(makeWu04Class(521, "beep.RAsn", "RAsn", RRTopLevel, DeclMetaFlags.NONE, [
					makeMethodField("f", [], badAssignBody, 0, 100, null, null)
				], 0, sp(100)))
			], dataTables: [], span: sp(1)}],
			mainModule: null, mainType: null, resultEscape: REValueResult
		}), "RB04:", "WU-04 P1-3 rejects BOAssign LHS with invalid span");

		// Regression P2-1: multi-field IDAbstract with VALUE_TYPE metaFlag triggers RB01
		var badAbsDecl:IrAbstractDecl = {
			typeId: 522,
			fullName: "beep.BadValueAbs",
			implFullName: "beep._BadValueAbs.BadValueAbs_Impl_",
			pack: ["beep"],
			name: "BadValueAbs",
			meta: [{name: ":valueType", params: []}],
			metaFlags: DeclMetaFlags.ABSTRACT | DeclMetaFlags.VALUE_TYPE,
			reprRole: RRAbstract,
			capFlags: CapFlags.NONE,
			typeParams: [],
			underlying: TAnon(523, [
				{name: "x", ty: TInt(32), isOptional: false, isFinal: true},
				{name: "y", ty: TInt(32), isOptional: false, isFinal: true}
			]),
			fromTypes: [],
			toTypes: [],
			fields: [],
			statics: [],
			declOrder: 0,
			span: sp(105)
		};
		assertErrContains(BirVerify.verifyModule({
			name: "beep.BadAbsRb01", fileIdx: 0, filePath: "beep/BadAbsRb01.beep", imports: [],
			decls: [IDAbstract(badAbsDecl)], dataTables: [], span: sp(1)
		}), "RB01:", "WU-04 P2-1 rejects multi-field IDAbstract with VALUE_TYPE metaFlag");

		// Regression P2-2: early-exit branch dropping local does not poison successor return
		var vEarly = mkVar(24, "x", TInt(32), 110, FRNone, UMRead);
		var earlyExitBody = ex(EBlock([
			ex(EVar(vEarly, ex(EConst(ICInt(5)), TInt(32), 110, FRNone, UMNone)), TVoid, 110, FRNone, UMWrite),
			ex(EIf(
				ex(EConst(ICBool(false)), TBool, 111, FRNone, UMNone),
				ex(EBlock([
					ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vEarly), TInt(32), 112, FRNone, UMRead)), TVoid, 112, FRNone, UMNone),
					ex(EReturn(ex(EConst(ICInt(0)), TInt(32), 113, FRNone, UMNone)), TVoid, 113, FRNone, UMNone)
				]), TVoid, 111, FRNone, UMNone),
				null
			), TVoid, 111, FRNone, UMNone),
			ex(EReturn(ex(ELocal(vEarly), TInt(32), 114, FRNone, UMRead)), TVoid, 114, FRNone, UMNone)
		]), TVoid, 110, FRNone, UMNone);
		assertTrue(!isErr(BirVerify.verifyModule({
			name: "beep.EarlyExitOk", fileIdx: 0, filePath: "beep/EarlyExitOk.beep", imports: [],
			decls: [IDClass(makeWu04Class(524, "beep.REarly", "REarly", RRTopLevel, DeclMetaFlags.NONE, [
				makeMethodField("f", [], earlyExitBody, 0, 110, null, null)
			], 0, sp(110)))],
			dataTables: [], span: sp(1)
		})), "WU-04 P2-2 allows early-exit branch drop_local followed by return x");

		// Regression P2-4a: non-exhaustive match_variant triggers RB02
		assertErrContains(BirVerify.verifyMatchVariant(shapeEnum, [
			{ctorName: "Circle", bindCount: 1, span: sp(120)}
		], false), "RB02:", "WU-04 P2-4 rejects non-exhaustive match_variant");

		// Regression P2-4b: invalid FlowFrame stateCount / liveVarIdsByState triggers LIFECYCLE_INVALID_FLOW_FRAME
		var badFlowMetaBody = ex(EConst(ICInt(0)), TInt(32), 125, FRNone, UMNone);
		assertErrContains(BirVerify.verifyModule({
			name: "beep.BadFlowFrame", fileIdx: 0, filePath: "beep/BadFlowFrame.beep", imports: [],
			decls: [IDClass(makeWu04Class(525, "beep.RBadFF", "RBadFF", RRTopLevel, DeclMetaFlags.NONE, [
				makeMethodField("f", [], badFlowMetaBody, 0, 125, null, {stateCount: 2, liveVarIdsByState: [[1]], suspendSpanLines: [125]})
			], 0, sp(125)))],
			dataTables: [], span: sp(1)
		}), "LIFECYCLE_INVALID_FLOW_FRAME:", "WU-04 P2-4 rejects invalid FlowFrame liveVarIdsByState length mismatch");

		// Regression: EBlock early-exit followed by dead code does not poison successor return x
		var vDead = mkVar(25, "x", TInt(32), 130, FRNone, UMRead);
		var deadAfterRetBody = ex(EBlock([
			ex(EVar(vDead, ex(EConst(ICInt(5)), TInt(32), 130, FRNone, UMNone)), TVoid, 130, FRNone, UMWrite),
			ex(EIf(
				ex(EConst(ICBool(false)), TBool, 131, FRNone, UMNone),
				ex(EBlock([
					ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vDead), TInt(32), 132, FRNone, UMRead)), TVoid, 132, FRNone, UMNone),
					ex(EReturn(ex(EConst(ICInt(0)), TInt(32), 133, FRNone, UMNone)), TVoid, 133, FRNone, UMNone),
					ex(EConst(ICInt(999)), TInt(32), 134, FRNone, UMNone)
				]), TVoid, 131, FRNone, UMNone),
				null
			), TVoid, 131, FRNone, UMNone),
			ex(EReturn(ex(ELocal(vDead), TInt(32), 135, FRNone, UMRead)), TVoid, 135, FRNone, UMNone)
		]), TVoid, 130, FRNone, UMNone);
		assertTrue(!isErr(BirVerify.verifyModule({
			name: "beep.DeadAfterRetOk", fileIdx: 0, filePath: "beep/DeadAfterRetOk.beep", imports: [],
			decls: [IDClass(makeWu04Class(526, "beep.RDead", "RDead", RRTopLevel, DeclMetaFlags.NONE, [
				makeMethodField("f", [], deadAfterRetBody, 0, 130, null, null)
			], 0, sp(130)))],
			dataTables: [], span: sp(1)
		})), "WU-04 allows EBlock early-exit followed by dead statement and outer return x");

		// Regression: ESwitch where all cases + defaultBody return does not poison outer return x
		var vSwDef = mkVar(26, "x", TInt(32), 140, FRNone, UMRead);
		var swDefBody = ex(EBlock([
			ex(EVar(vSwDef, ex(EConst(ICInt(7)), TInt(32), 140, FRNone, UMNone)), TVoid, 140, FRNone, UMWrite),
			ex(EIf(
				ex(EConst(ICBool(true)), TBool, 141, FRNone, UMNone),
				ex(ESwitch(
					ex(ELocal(vSwDef), TInt(32), 142, FRNone, UMRead),
					[
						{
							values: [ex(EConst(ICInt(1)), TInt(32), 143, FRNone, UMNone)],
							body: ex(EBlock([
								ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vSwDef), TInt(32), 143, FRNone, UMRead)), TVoid, 143, FRNone, UMNone),
								ex(EReturn(ex(EConst(ICInt(1)), TInt(32), 143, FRNone, UMNone)), TVoid, 143, FRNone, UMNone)
							]), TVoid, 143, FRNone, UMNone),
							span: sp(143)
						}
					],
					ex(EReturn(ex(EConst(ICInt(2)), TInt(32), 144, FRNone, UMNone)), TVoid, 144, FRNone, UMNone),
					false
				), TVoid, 142, FRNone, UMNone),
				null
			), TVoid, 141, FRNone, UMNone),
			ex(EReturn(ex(ELocal(vSwDef), TInt(32), 145, FRNone, UMRead)), TVoid, 145, FRNone, UMNone)
		]), TVoid, 140, FRNone, UMNone);
		assertTrue(!isErr(BirVerify.verifyModule({
			name: "beep.SwitchDefaultTermOk", fileIdx: 0, filePath: "beep/SwitchDefaultTermOk.beep", imports: [],
			decls: [IDClass(makeWu04Class(527, "beep.RSwDef", "RSwDef", RRTopLevel, DeclMetaFlags.NONE, [
				makeMethodField("f", [], swDefBody, 0, 140, null, null)
			], 0, sp(140)))],
			dataTables: [], span: sp(1)
		})), "WU-04 allows ESwitch all-returning with defaultBody in if branch followed by outer return x");

		// Regression: exhaustive enum ESwitch (no defaultBody) where all ctors return does not poison outer return x
		var vSwEnum = mkVar(27, "x", TInt(32), 150, FRNone, UMRead);
		var vSwShape = mkVar(28, "s", TEnum("beep.Shape", []), 150, FRNone, UMBorrow);
		var swEnumBody = ex(EBlock([
			ex(EVar(vSwEnum, ex(EConst(ICInt(9)), TInt(32), 150, FRNone, UMNone)), TVoid, 150, FRNone, UMWrite),
			ex(EIf(
				ex(EConst(ICBool(true)), TBool, 151, FRNone, UMNone),
				ex(ESwitch(
					ex(ELocal(vSwShape), TEnum("beep.Shape", []), 152, FRNone, UMBorrow),
					[
						{
							values: [ex(EConst(ICString("Circle")), TString, 153, FRNone, UMNone)],
							body: ex(EBlock([
								ex(EMeta({name: "drop_local", params: []}, ex(ELocal(vSwEnum), TInt(32), 153, FRNone, UMRead)), TVoid, 153, FRNone, UMNone),
								ex(EReturn(ex(EConst(ICInt(1)), TInt(32), 153, FRNone, UMNone)), TVoid, 153, FRNone, UMNone)
							]), TVoid, 153, FRNone, UMNone),
							span: sp(153)
						},
						{
							values: [ex(EConst(ICString("Empty")), TString, 154, FRNone, UMNone)],
							body: ex(EReturn(ex(EConst(ICInt(0)), TInt(32), 154, FRNone, UMNone)), TVoid, 154, FRNone, UMNone),
							span: sp(154)
						}
					],
					null,
					true
				), TVoid, 152, FRNone, UMNone),
				null
			), TVoid, 151, FRNone, UMNone),
			ex(EReturn(ex(ELocal(vSwEnum), TInt(32), 155, FRNone, UMRead)), TVoid, 155, FRNone, UMNone)
		]), TVoid, 150, FRNone, UMNone);
		assertTrue(!isErr(BirVerify.verifyModule({
			name: "beep.SwitchEnumTermOk", fileIdx: 0, filePath: "beep/SwitchEnumTermOk.beep", imports: [],
			decls: [
				IDEnum(shapeEnum),
				IDClass(makeWu04Class(528, "beep.RSwEnum", "RSwEnum", RRTopLevel, DeclMetaFlags.NONE, [
					makeMethodField("f", [vSwShape], swEnumBody, 0, 150, null, null)
				], 1, sp(150)))
			],
			dataTables: [], span: sp(1)
		})), "WU-04 allows exhaustive enum ESwitch (no defaultBody) all-returning in if branch followed by outer return x");
	}

	static function testWu05LivenessMove():Void {
		var sp = function(line:Int):IrSpan {
			return {fileIdx: 0, start: line * 10, end: line * 10 + 9, line: line, col: 1};
		};
		var ex = function(kind:IrExprKind, ty:IrType, line:Int):IrExpr {
			return {kind: kind, ty: ty, span: sp(line), floatRole: FRNone, useMode: UMRead};
		};
		var mkVar = function(id:Int, name:String, ty:IrType, line:Int):IrVar {
			return {
				id: id,
				name: name,
				ty: ty,
				isMutable: false,
				isInout: false,
				isCaptured: false,
				floatRole: FRNone,
				useMode: UMRead,
				span: sp(line)
			};
		};
		var idStrip = function(e:IrExpr):IrExpr {
			return e;
		};
		var isCopy = function(ty:IrType):Bool {
			return switch (ty) {
				case TInt(_) | TFloat(_) | TBool | TVoid: true;
				case _: false;
			};
		};
		var strTy = TString;
		var arrTy = TClass("Array", [strTy]);
		var emptySymtab = IrSymtab.fromProgram({
			formatVersion: 1,
			modules: [],
			mainModule: null,
			mainType: null
		});

		var makePreds = function():LivenessMovePredicates {
			return {
				symtab: emptySymtab,
				sharedClosureArrays: [],
				sharedClosureScalars: [],
				mutatedIds: [],
				paramVarIds: [],
				ownedNonCopyParamIds: [],
				borrowedLoopVarIds: [],
				borrowedVecAliasIds: [],
				borrowedArrayElemIds: [],
				lastUseMoveIds: [],
				deadOptionLocalIds: [],
				stripWrap: idStrip,
				isNullType: function(ty:IrType):Bool {
					return switch (ty) {
						case TNull(_): true;
						case _: false;
					};
				},
				isTypeCopy: isCopy,
				isOwnedVecType: function(ty:IrType):Bool {
					return switch (ty) {
						case TClass(name, _): name == "Array";
						case _: false;
					};
				},
				usesHandleIdentity: function(_cls:IrClassDecl):Bool {
					return false;
				},
				isBorrowedLocal: function(_v:IrVar):Bool {
					return false;
				},
				isBorrowedOptVecParamLocal: function(_v:IrVar):Bool {
					return false;
				},
				isMapBackingReceiver: function(_arr:IrExpr):Bool {
					return false;
				},
				hasStaticGuardOfNullable: function(_arr:IrExpr):Bool {
					return false;
				},
				getNullInnerType: function(ty:IrType):IrType {
					return switch (ty) {
						case TNull(inner): inner;
						case _: ty;
					};
				}
			};
		};

		// Positive 1: Linear chain move-on-last-use & dropLocalIds
		var vA = mkVar(1, "a", strTy, 1);
		var vB = mkVar(2, "b", strTy, 2);
		var linearStmts:Array<IrExpr> = [
			ex(EVar(vA, ex(EConst(ICString("hi")), strTy, 1)), TVoid, 1),
			ex(EVar(vB, ex(ELocal(vA), strTy, 2)), TVoid, 2),
			ex(EReturn(ex(ELocal(vB), strTy, 3)), TVoid, 3)
		];
		var lastMention = LivenessMove.computeLastMentionIndices(linearStmts, idStrip);
		assertTrue(LivenessMove.lookupInt(lastMention, 1, -1) == 1, "WU-05 linear lastMention for a is stmt 1");
		assertTrue(LivenessMove.lookupInt(lastMention, 2, -1) == 2, "WU-05 linear lastMention for b is stmt 2");

		var act1 = LivenessMove.computeLastUseActions(linearStmts, 1, [vA, vB], [], [], isCopy, idStrip);
		assertTrue(act1.lastUseMoveIds.indexOf(1) >= 0, "WU-05 linear stmt 1 moves a on last use");
		assertTrue(act1.dropLocalIds.indexOf(1) < 0, "WU-05 linear stmt 1 does not double-drop moved a");
		assertTrue(act1.lastUseMoveIds.indexOf(2) < 0, "WU-05 linear stmt 1 keeps b live for stmt 2");

		var act2 = LivenessMove.computeLastUseActions(linearStmts, 2, [vA, vB], [], [], isCopy, idStrip);
		assertTrue(act2.lastUseMoveIds.indexOf(2) >= 0, "WU-05 linear stmt 2 moves b on last use");
		assertTrue(act2.dropLocalIds.indexOf(1) < 0, "WU-05 stmt 2 does not re-drop earlier-dead moved a");

		// Regression P1-4 / P2-7: precomputedLastMention yields identical result
		var act1Pre = LivenessMove.computeLastUseActions(linearStmts, 1, [vA, vB], [], [], isCopy, idStrip, null, lastMention);
		assertTrue(act1Pre.lastUseMoveIds.indexOf(1) >= 0 && act1Pre.dropLocalIds.indexOf(1) < 0 && act1Pre.lastUseMoveIds.length == act1.lastUseMoveIds.length && act1Pre.dropLocalIds.length == act1.dropLocalIds.length, "WU-05 precomputedLastMention matches default computeLastUseActions");

		// Regression P1-1 / P1-2: unused non-copy local drops once at declaration; copy local (Int) never drops
		var vUnusedStr = mkVar(8, "unusedStr", strTy, 4);
		var vCopyInt = mkVar(9, "copyInt", TInt(32), 4);
		var dropFilterStmts:Array<IrExpr> = [
			ex(EVar(vUnusedStr, ex(EConst(ICString("tmp")), strTy, 4)), TVoid, 4),
			ex(EVar(vCopyInt, ex(EConst(ICInt(42)), TInt(32), 5)), TVoid, 5),
			ex(EReturn(ex(ELocal(vCopyInt), TInt(32), 6)), TVoid, 6)
		];
		var dropAct0 = LivenessMove.computeLastUseActions(dropFilterStmts, 0, [vUnusedStr, vCopyInt], [], [], isCopy, idStrip);
		assertTrue(dropAct0.dropLocalIds.indexOf(8) >= 0, "WU-05 unused non-copy local drops at declaration stmt");
		assertTrue(dropAct0.dropLocalIds.indexOf(9) < 0, "WU-05 copy-type local (Int) never appears in dropLocalIds");
		var dropAct2 = LivenessMove.computeLastUseActions(dropFilterStmts, 2, [vUnusedStr, vCopyInt], [], [], isCopy, idStrip);
		assertTrue(dropAct2.dropLocalIds.indexOf(8) < 0, "WU-05 unused non-copy local not re-dropped on later stmt");
		assertTrue(dropAct2.dropLocalIds.indexOf(9) < 0, "WU-05 copy-type local (Int) never appears in dropLocalIds at last use");

		// Positive 2: Adapter-compatible populateLastUseMoveIds on shared predicates
		var preds = makePreds();
		LivenessMove.populateLastUseMoveIds(preds, linearStmts[1], 1, lastMention, [1, 2]);
		assertTrue(preds.lastUseMoveIds.indexOf(1) >= 0, "WU-05 populateLastUseMoveIds marks a as movable");

		// Positive 3: Branching if / switch keeps variable live until branch statement
		var vCond = mkVar(3, "c", TBool, 10);
		var vBranch = mkVar(4, "s", strTy, 10);
		var branchStmts:Array<IrExpr> = [
			ex(EVar(vBranch, ex(EConst(ICString("x")), strTy, 10)), TVoid, 10),
			ex(EIf(
				ex(ELocal(vCond), TBool, 11),
				ex(EReturn(ex(ELocal(vBranch), strTy, 11)), TVoid, 11),
				ex(EReturn(ex(EConst(ICString("y")), strTy, 12)), TVoid, 12)
			), TVoid, 11)
		];
		var branchLast = LivenessMove.computeLastMentionIndices(branchStmts, idStrip);
		assertTrue(LivenessMove.lookupInt(branchLast, 4, -1) == 1, "WU-05 branching if keeps s live through stmt 1");

		var switchStmts:Array<IrExpr> = [
			ex(EVar(vBranch, ex(EConst(ICString("x")), strTy, 13)), TVoid, 13),
			ex(ESwitch(
				ex(ELocal(vCond), TBool, 14),
				[{values: [ex(EConst(ICBool(true)), TBool, 14)], body: ex(ELocal(vBranch), strTy, 14), span: sp(14)}],
				ex(EConst(ICString("z")), strTy, 15),
				false
			), strTy, 14)
		];
		var switchLast = LivenessMove.computeLastMentionIndices(switchStmts, idStrip);
		assertTrue(LivenessMove.lookupInt(switchLast, 4, -1) == 1, "WU-05 switch keeps s live through stmt 1");

		// Positive 4: Loop-carried variable is NOT moved inside EWhile
		var vLoop = mkVar(5, "buf", arrTy, 20);
		var loopStmts:Array<IrExpr> = [
			ex(EVar(vLoop, ex(EArrayDecl([]), arrTy, 20)), TVoid, 20),
			ex(EWhile(
				ex(EConst(ICBool(true)), TBool, 21),
				ex(ECall(ex(EField(ex(ELocal(vLoop), arrTy, 21), "push", false), TVoid, 21), [ex(EConst(ICString("a")), strTy, 21)]), TVoid, 21),
				true
			), TVoid, 21)
		];
		var loopAct = LivenessMove.computeLastUseActions(loopStmts, 1, [vLoop], [], [], isCopy, idStrip);
		assertTrue(loopAct.lastUseMoveIds.indexOf(5) < 0, "WU-05 loop-carried var is excluded from move_local");

		// Positive 5: canBorrowVecAlias & placeRootLocalId on read-only alias
		var vSrc = mkVar(6, "src", arrTy, 30);
		var vAlias = mkVar(7, "alias", arrTy, 31);
		var readAliasRest:Array<IrExpr> = [
			ex(EField(ex(ELocal(vAlias), arrTy, 32), "length", false), TInt(32), 32)
		];
		assertTrue(LivenessMove.placeRootLocalId(preds, ex(ELocal(vSrc), arrTy, 30)) == 6, "WU-05 placeRootLocalId returns root id");
		assertTrue(LivenessMove.isNonRefCellPlaceChain(preds, ex(ELocal(vSrc), arrTy, 30)), "WU-05 isNonRefCellPlaceChain accepts non-null local");
		assertTrue(LivenessMove.canBorrowVecAlias(preds, vAlias, ex(ELocal(vSrc), arrTy, 31), readAliasRest), "WU-05 canBorrowVecAlias accepts read-only vec alias");

		// Negative 1: mutating root in rest rejects canBorrowVecAlias
		var mutRootRest:Array<IrExpr> = [
			ex(ECall(ex(EField(ex(ELocal(vSrc), arrTy, 33), "push", false), TVoid, 33), [ex(EConst(ICString("z")), strTy, 33)]), TVoid, 33),
			ex(EField(ex(ELocal(vAlias), arrTy, 34), "length", false), TInt(32), 34)
		];
		assertTrue(!LivenessMove.canBorrowVecAlias(preds, vAlias, ex(ELocal(vSrc), arrTy, 31), mutRootRest), "WU-05 canBorrowVecAlias rejects when root is mutated in rest");

		// Negative 2: use-after-move flagged by computeLastUseActions and detectUseAfterMove
		var uamAct = LivenessMove.computeLastUseActions(linearStmts, 1, [vA, vB], [], [], isCopy, idStrip, [1]);
		assertTrue(uamAct.useAfterMoveIds.indexOf(1) >= 0, "WU-05 computeLastUseActions flags use-after-move for priorMovedIds");

		var uamStmts:Array<IrExpr> = [
			ex(EMeta({name: "move_local", params: []}, ex(ELocal(vA), strTy, 40)), strTy, 40),
			ex(EReturn(ex(ELocal(vA), strTy, 41)), TVoid, 41)
		];
		var uamViolations = LivenessMove.detectUseAfterMove(uamStmts, [], idStrip);
		assertTrue(uamViolations.indexOf(1) >= 0, "WU-05 detectUseAfterMove flags read after move_local");

		// Regression P1-3 / P2-7: mutually exclusive EIf branches do not false-positive
		var mutexIfStmts:Array<IrExpr> = [
			ex(EIf(
				ex(ELocal(vCond), TBool, 42),
				ex(EMeta({name: "move_local", params: []}, ex(ELocal(vA), strTy, 42)), strTy, 42),
				ex(ELocal(vA), strTy, 43)
			), strTy, 42)
		];
		assertTrue(LivenessMove.detectUseAfterMove(mutexIfStmts, [], idStrip).length == 0, "WU-05 detectUseAfterMove does not false-positive on mutually exclusive EIf branches");

		// Regression P1-3 / P2-7: reassignment clears moved state
		var reassignStmts:Array<IrExpr> = [
			ex(EMeta({name: "move_local", params: []}, ex(ELocal(vA), strTy, 44)), strTy, 44),
			ex(EBinOp(BOAssign, ex(ELocal(vA), strTy, 45), ex(EConst(ICString("reinit")), strTy, 45)), strTy, 45),
			ex(EReturn(ex(ELocal(vA), strTy, 46)), TVoid, 46)
		];
		assertTrue(LivenessMove.detectUseAfterMove(reassignStmts, [], idStrip).length == 0, "WU-05 detectUseAfterMove clears moved after BOAssign");

		// Regression P1-3 / P2-7: loop move_local detects cross-iteration use-after-move
		var loopUamStmts:Array<IrExpr> = [
			ex(EWhile(
				ex(ELocal(vCond), TBool, 47),
				ex(EBlock([
					ex(ELocal(vA), strTy, 48),
					ex(EMeta({name: "move_local", params: []}, ex(ELocal(vA), strTy, 49)), strTy, 49)
				]), strTy, 48),
				false
			), TVoid, 47)
		];
		assertTrue(LivenessMove.detectUseAfterMove(loopUamStmts, [], idStrip).indexOf(1) >= 0, "WU-05 detectUseAfterMove flags cross-iteration use-after-move in EWhile");

		// Negative 3: DeferStack-captured variable excluded from premature drop_local / move_local
		var deferAct = LivenessMove.computeLastUseActions(linearStmts, 1, [vA, vB], [1], [], isCopy, idStrip);
		assertTrue(deferAct.lastUseMoveIds.indexOf(1) < 0, "WU-05 DeferStack-captured var excluded from move_local");
		assertTrue(deferAct.dropLocalIds.indexOf(1) < 0, "WU-05 DeferStack-captured var excluded from premature drop_local");
		assertTrue(deferAct.preservedDeferIds.indexOf(1) >= 0, "WU-05 DeferStack-captured var recorded in preservedDeferIds");

		// Negative 4: FlowFrame-live variable across await/checkpoint excluded from premature drop_local / move_local
		var flowAct = LivenessMove.computeLastUseActions(linearStmts, 1, [vA, vB], [], [1], isCopy, idStrip);
		assertTrue(flowAct.lastUseMoveIds.indexOf(1) < 0, "WU-05 FlowFrame-live var excluded from move_local");
		assertTrue(flowAct.dropLocalIds.indexOf(1) < 0, "WU-05 FlowFrame-live var excluded from premature drop_local");
		assertTrue(flowAct.preservedFlowIds.indexOf(1) >= 0, "WU-05 FlowFrame-live var recorded in preservedFlowIds");
	}

	static function testWu06PlaceBorrow():Void {
		var sp = function(line:Int):IrSpan {
			return {fileIdx: 0, start: line * 10, end: line * 10 + 9, line: line, col: 1};
		};
		var ex = function(kind:IrExprKind, ty:IrType, line:Int):IrExpr {
			return {kind: kind, ty: ty, span: sp(line), floatRole: FRNone, useMode: UMRead};
		};
		var mkVar = function(id:Int, name:String, ty:IrType, line:Int):IrVar {
			return {
				id: id,
				name: name,
				ty: ty,
				isMutable: true,
				isInout: false,
				isCaptured: false,
				floatRole: FRNone,
				useMode: UMRead,
				span: sp(line)
			};
		};
		var idStrip = function(e:IrExpr):IrExpr {
			var cur = e;
			while (true) {
				switch (cur.kind) {
					case EMeta(_, inner):
						cur = inner;
					case _:
						return cur;
				}
			}
		};

		var intTy = TInt(32);
		var strTy = TString;
		var arrTy = TClass("Array", [intTy]);
		var recTy = TClass("Point", []);
		var handleTy = TClass("MyHandle", []);
		var nullStrTy = TNull(strTy);

		var handleCls:IrClassDecl = {
			typeId: 900,
			fullName: "MyHandle",
			pack: [],
			name: "MyHandle",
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
			statics: [],
			declOrder: 0,
			span: sp(1)
		};
		var symtab = IrSymtab.fromProgram({
			formatVersion: 1,
			modules: [{
				name: "wu06",
				fileIdx: 0,
				filePath: "wu06.hx",
				imports: [],
				decls: [IDClass(handleCls)],
				dataTables: [],
				span: sp(1)
			}],
			mainModule: null,
			mainType: null
		});

		var mentionsTarget = function(lhs:IrExpr, localId:Int):Bool {
			return PlaceBorrow.exprMentionsLocal(lhs, localId);
		};
		var preds:PlaceBorrowPredicates = {
			symtab: symtab,
			substIds: [],
			optionNarrowingCount: 0,
			sharedClosureArrays: [],
			sharedClosureScalars: [],
			closureBoxedIds: [],
			captureOwnedStringCopies: [],
			f64AccumLocals: [],
			stripWrap: idStrip,
			isNullType: function(ty:IrType):Bool {
				return switch (ty) {
					case TNull(_): true;
					case _: false;
				};
			},
			isOwnedVecType: function(ty:IrType):Bool {
				return switch (ty) {
					case TClass("Array", _): true;
					case _: false;
				};
			},
			isTypeCopy: function(ty:IrType):Bool {
				return switch (ty) {
					case TInt(_) | TBool: true;
					case _: false;
				};
			},
			usesHandleIdentity: function(cls:IrClassDecl):Bool {
				return cls.fullName == "MyHandle";
			},
			narrowedSubject: function(_:IrExpr):Null<IrExpr> {
				return null;
			},
			localName: function(v:IrVar):String {
				return v.name;
			},
			targetMentions: mentionsTarget
		};

		var vX = mkVar(1, "x", intTy, 1);
		var vY = mkVar(2, "y", intTy, 1);
		var vA = mkVar(3, "a", recTy, 2);
		var vArr = mkVar(4, "arr", arrTy, 3);
		var vI = mkVar(5, "i", intTy, 3);
		var vJ = mkVar(6, "j", intTy, 3);
		var vH = mkVar(7, "h", handleTy, 4);
		var vNull = mkVar(8, "opt", nullStrTy, 4);

		var eX = ex(ELocal(vX), intTy, 10);
		var eY = ex(ELocal(vY), intTy, 10);
		var eA = ex(ELocal(vA), recTy, 10);
		var eAX = ex(EField(eA, "x", false), intTy, 11);
		var eAY = ex(EField(eA, "y", false), intTy, 11);
		var eALeft = ex(EField(eA, "left", false), recTy, 12);
		var eARight = ex(EField(eA, "right", false), recTy, 12);
		var eALeftV = ex(EField(eALeft, "v", false), intTy, 12);
		var eARightV = ex(EField(eARight, "v", false), intTy, 12);
		var eArr = ex(ELocal(vArr), arrTy, 13);
		var eArrI = ex(EArray(eArr, ex(ELocal(vI), intTy, 13)), intTy, 13);
		var eArrJ = ex(EArray(eArr, ex(ELocal(vJ), intTy, 13)), intTy, 13);
		var eAItems = ex(EField(eA, "items", false), arrTy, 14);
		var eAItemsI = ex(EArray(eAItems, ex(ELocal(vI), intTy, 14)), intTy, 14);
		var eAItemsJ = ex(EArray(eAItems, ex(ELocal(vJ), intTy, 14)), intTy, 14);
		var eWrappedAX = ex(EMeta({name: "paren", params: []}, eAX), intTy, 15);
		var eH = ex(ELocal(vH), handleTy, 16);
		var eHFlat = ex(EField(eH, "flat", false), strTy, 16);
		var eALen = ex(EField(eA, "length", false), intTy, 17);
		var eNull = ex(ELocal(vNull), nullStrTy, 17);

		// Positive 1: Disjoint locals (x, y) and disjoint sibling fields (a.x, a.y)
		assertTrue(!PlaceBorrow.exprPlacePathsOverlap(eX, eY, idStrip), "WU-06 disjoint locals x, y do not overlap");
		assertTrue(!PlaceBorrow.exprPlacePathsOverlap(eAX, eAY, idStrip), "WU-06 disjoint sibling fields a.x, a.y do not overlap");
		assertTrue(!PlaceBorrow.exprPlacePathsOverlap(eALeftV, eARightV, idStrip), "WU-06 disjoint nested fields a.left.v, a.right.v do not overlap");
		assertTrue(PlaceBorrow.findOverlappingArgPairs([eAX, eAY, eY], idStrip).length == 0, "WU-06 findOverlappingArgPairs empty for [a.x, a.y, y]");

		// Positive 2: Non-place expression returns null
		assertTrue(PlaceBorrow.extractPlacePath(ex(EConst(ICInt(42)), intTy, 18), idStrip) == null, "WU-06 literal is not a place path");
		assertTrue(PlaceBorrow.extractPlacePath(eALen, idStrip) == null, "WU-06 .length field is not a mutable place path");

		// Positive 3: nonRefCellFieldChain and root local extraction
		var chain = PlaceBorrow.nonRefCellFieldChain(preds, eALeftV);
		assertTrue(chain != null && chain.root.id == 3 && chain.fields.length == 2 && chain.fields[0] == "left" && chain.fields[1] == "v", "WU-06 nonRefCellFieldChain extracts a.left.v");
		assertTrue(PlaceBorrow.nonRefCellChainRootLocal(preds, eALeftV) != null && PlaceBorrow.nonRefCellChainRootLocal(preds, eALeftV).id == 3, "WU-06 nonRefCellChainRootLocal returns a");
		assertTrue(PlaceBorrow.structRefPlaceRootLocal(preds, eAItemsI) != null && PlaceBorrow.structRefPlaceRootLocal(preds, eAItemsI).id == 3, "WU-06 structRefPlaceRootLocal returns a for a.items[i]");

		// Positive 4: canBorrowNonRefCellFieldChainArg & canBorrowImmutableHandleFieldArg without conflict
		assertTrue(PlaceBorrow.canBorrowNonRefCellFieldChainArg(preds, eAX, [eAX, eY], 0, 0, null), "WU-06 canBorrowNonRefCellFieldChainArg accepts a.x with unrelated sibling y");
		assertTrue(PlaceBorrow.canBorrowImmutableHandleFieldArg(preds, eHFlat, [eHFlat, eY], 0, 0, null), "WU-06 canBorrowImmutableHandleFieldArg accepts h.flat with unrelated sibling y");

		// Negative 1: Identical paths (x, x) and (a.x, a.x) including wrapped metadata
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eX, eX, idStrip), "WU-06 identical local x, x overlaps");
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eAX, eWrappedAX, idStrip), "WU-06 wrapped field path a.x overlaps a.x");

		// Negative 2: Parent/child prefix paths (a, a.b) and (arr, arr[i])
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eA, eAX, idStrip), "WU-06 parent/child a vs a.x overlaps");
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eAX, eA, idStrip), "WU-06 child/parent a.x vs a overlaps");
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eArr, eArrI, idStrip), "WU-06 array vs element arr vs arr[i] overlaps");

		// Negative 3: Dual array index borrows (arr[i], arr[j]) and nested (a.items[i], a.items[j])
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eArrI, eArrJ, idStrip), "WU-06 dual array index arr[i], arr[j] overlaps");
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eAItemsI, eAItemsJ, idStrip), "WU-06 nested dual array index a.items[i], a.items[j] overlaps");

		// Negative 4: findOverlappingArgPairs reports exact pair indices
		var pairs = PlaceBorrow.findOverlappingArgPairs([eX, eA, eAX, eArrI, eArrJ], idStrip);
		assertTrue(pairs.length == 2 && pairs[0].i == 1 && pairs[0].j == 2 && pairs[1].i == 3 && pairs[1].j == 4, "WU-06 findOverlappingArgPairs reports (1,2) and (3,4)");

		// Negative 5: Sibling mutation, mutable param position, and handle/null exclusions
		var mutSibling = ex(EBinOp(BOAssign, eAX, ex(EConst(ICInt(1)), intTy, 19)), intTy, 19);
		assertTrue(PlaceBorrow.siblingMayMutateChainRoot(preds, [eAX, mutSibling], 0, 3, 0, null), "WU-06 siblingMayMutateChainRoot flags BOAssign on root");
		assertTrue(!PlaceBorrow.canBorrowNonRefCellFieldChainArg(preds, eAX, [eAX, eA], 0, 0, [1]), "WU-06 canBorrowNonRefCellFieldChainArg rejects mutable sibling param");
		assertTrue(!PlaceBorrow.canBorrowImmutableHandleFieldArg(preds, eHFlat, [eHFlat, eH], 0, 0, [1]), "WU-06 canBorrowImmutableHandleFieldArg rejects mutable sibling handle");
		assertTrue(PlaceBorrow.nonRefCellFieldChain(preds, eHFlat) == null, "WU-06 nonRefCellFieldChain rejects Handle root");
		assertTrue(PlaceBorrow.nonRefCellFieldChain(preds, eNull) == null, "WU-06 nonRefCellFieldChain rejects nullable root");
		assertTrue(PlaceBorrow.nonRefCellFieldChain(preds, eALen) == null, "WU-06 nonRefCellFieldChain rejects .length field");

		// P1 / P2 regression assertions: this-rooted places, non-place/static, nested prefix/EMeta, const indices, mutation/call/closure helpers
		var eThis = ex(EConst(ICThis), recTy, 20);
		var eThisX = ex(EField(eThis, "x", false), intTy, 20);
		var eThisY = ex(EField(eThis, "y", false), intTy, 20);
		assertTrue(PlaceBorrow.extractPlacePath(eThis, idStrip) != null, "WU-06 extractPlacePath supports EConst(ICThis)");
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eThis, eThisX, idStrip), "WU-06 this vs this.x overlaps");
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eThisX, eThisX, idStrip), "WU-06 this.x vs this.x overlaps");
		assertTrue(!PlaceBorrow.exprPlacePathsOverlap(eThisX, eThisY, idStrip), "WU-06 this.x vs this.y does not overlap");
		assertTrue(!PlaceBorrow.exprPlacePathsOverlap(eThis, eA, idStrip), "WU-06 this vs ELocal does not overlap");

		var eCallFoo = ex(ECall(ex(ELocal(mkVar(9, "foo", TFn([], recTy), 21)), TFn([], recTy), 21), []), recTy, 21);
		var eCallFooX = ex(EField(eCallFoo, "x", false), intTy, 21);
		assertTrue(PlaceBorrow.extractPlacePath(eCallFooX, idStrip) == null, "WU-06 non-place foo().x returns null");

		var eStaticField = ex(EField(eA, "x", true), intTy, 22);
		assertTrue(PlaceBorrow.extractPlacePath(eStaticField, idStrip) == null, "WU-06 static field EField(base, name, true) returns null");

		var eAB = ex(EField(eA, "b", false), recTy, 23);
		var eABC = ex(EField(eAB, "c", false), intTy, 23);
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eAB, eABC, idStrip), "WU-06 multi-level prefix a.b vs a.b.c overlaps");

		var eDoubleWrappedAX = ex(EMeta({name: "outer", params: []}, ex(EMeta({name: "inner", params: []}, eAX), intTy, 24)), intTy, 24);
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eAX, eDoubleWrappedAX, idStrip), "WU-06 multi-layer EMeta(EMeta(a.x)) unwraps and overlaps a.x");

		var eArr0 = ex(EArray(eArr, ex(EConst(ICInt(0)), intTy, 25)), intTy, 25);
		var eArr1 = ex(EArray(eArr, ex(EConst(ICInt(1)), intTy, 25)), intTy, 25);
		assertTrue(PlaceBorrow.exprPlacePathsOverlap(eArr0, eArr1, idStrip), "WU-06 distinct const indices arr[0] vs arr[1] conservatively overlap");

		var mutAssignOp = ex(EBinOp(BOAssignOp(BOAdd), eAX, ex(EConst(ICInt(1)), intTy, 26)), intTy, 26);
		var mutInc = ex(EUnOp(UOIncrement, false, eAX), intTy, 26);
		var mutDec = ex(EUnOp(UODecrement, true, eAX), intTy, 26);
		assertTrue(PlaceBorrow.exprMutatesLocal(preds, mutAssignOp, 3), "WU-06 exprMutatesLocal flags BOAssignOp");
		assertTrue(PlaceBorrow.exprMutatesLocal(preds, mutInc, 3), "WU-06 exprMutatesLocal flags UOIncrement");
		assertTrue(PlaceBorrow.exprMutatesLocal(preds, mutDec, 3), "WU-06 exprMutatesLocal flags UODecrement");
		assertTrue(!PlaceBorrow.exprMutatesLocal(preds, mutAssignOp, 2), "WU-06 exprMutatesLocal false for unrelated local");

		var vFn = mkVar(10, "useIt", TFn([{name: "p", ty: recTy, isOptional: false}], TVoid), 27);
		var eCallWithA = ex(ECall(ex(ELocal(vFn), TFn([{name: "p", ty: recTy, isOptional: false}], TVoid), 27), [eA]), TVoid, 27);
		var eCallWithUnrelated = ex(ECall(ex(ELocal(vFn), TFn([{name: "p", ty: recTy, isOptional: false}], TVoid), 27), [eY]), TVoid, 27);
		var eClosureWithA = ex(EFunction({args: [], retTy: TVoid, body: eA, span: sp(27)}), TFn([], TVoid), 27);
		var eCallWithCopyAX = ex(ECall(ex(ELocal(vFn), TFn([{name: "p", ty: intTy, isOptional: false}], TVoid), 27), [eAX]), TVoid, 27);
		var eClosureWithCopyAX = ex(EFunction({args: [], retTy: TVoid, body: eAX, span: sp(27)}), TFn([], TVoid), 27);
		assertTrue(PlaceBorrow.exprHasCallOrClosureMentioningLocal(preds, eCallWithA, 3), "WU-06 exprHasCallOrClosureMentioningLocal flags call arg mentioning local");
		assertTrue(!PlaceBorrow.exprHasCallOrClosureMentioningLocal(preds, eCallWithUnrelated, 3), "WU-06 exprHasCallOrClosureMentioningLocal false for unrelated call arg");
		assertTrue(PlaceBorrow.exprHasCallOrClosureMentioningLocal(preds, eClosureWithA, 3), "WU-06 exprHasCallOrClosureMentioningLocal flags closure mentioning local");
		assertTrue(!PlaceBorrow.exprHasCallOrClosureMentioningLocal(preds, eCallWithCopyAX, 3), "WU-06 exprHasCallOrClosureMentioningLocal allows copy field read call arg of non-ref-cell chain");
		assertTrue(PlaceBorrow.exprHasCallOrClosureMentioningLocal(preds, eClosureWithCopyAX, 3), "WU-06 exprHasCallOrClosureMentioningLocal conservatively flags real EFunction closure mentioning local");
	}

	static function testWu07OwnershipSummary():Void {
		final intTy = TInt(32);
		final strTy = TString;
		final arrIntTy = TClass("Array", [intTy]);
		final mutArrIntTy = TClass("MutArray", [intTy]);
		final purePointTy = TClass("demo.PurePoint", []);
		final purePairTy = TClass("demo.PurePair", []);
		final cowHolderTy = TClass("demo.CowHolder", []);
		final outerHolderTy = TClass("demo.OuterCowHolder", []);
		final selfRecNodeTy = TClass("demo.ImmNode", []);

		function mkLocal(id:Int, name:String, ty:IrType, line:Int):IrVar {
			return mkVar(id, name, ty, line, FRNone, UMNone);
		}

		function ex(kind:IrExprKind, ty:IrType, line:Int):IrExpr {
			return BirTests.ex(kind, ty, line, FRNone, UMNone);
		}

		function mkFieldVar(name:String, ty:IrType, line:Int):IrField {
			return {
				name: name,
				kind: IFKVar(false, false),
				ty: ty,
				isPublic: true,
				isStatic: false,
				isFinal: true,
				isExtern: false,
				isInline: false,
				isOverride: false,
				meta: [],
				init: null,
				declOrder: line,
				span: sp(line)
			};
		}

		function mkMethod(name:String, argName:String, argTy:IrType, retTy:IrType, body:IrExpr, isStatic:Bool, line:Int):IrField {
			final fnTy = TFn([{name: argName, ty: argTy, isOptional: false}], retTy);
			final vArg = mkLocal(line * 10 + 1, argName, argTy, line);
			return {
				name: name,
				kind: IFKMethod({
					args: [vArg],
					retTy: retTy,
					body: body,
					span: sp(line)
				}),
				ty: fnTy,
				isPublic: true,
				isStatic: isStatic,
				isFinal: true,
				isExtern: false,
				isInline: false,
				isOverride: false,
				meta: [],
				init: null,
				declOrder: line,
				span: sp(line)
			};
		}

		function mkCls(fullName:String, name:String, fields:Array<IrField>, statics:Array<IrField>, line:Int):IrClassDecl {
			return {
				typeId: 700 + line,
				fullName: fullName,
				pack: ["demo"],
				name: name,
				meta: [],
				metaFlags: DeclMetaFlags.VALUE_TYPE,
				reprRole: RRValueType,
				capFlags: CapFlags.NONE,
				classKind: CKNormal,
				typeParams: [],
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: fields,
				statics: statics,
				declOrder: line,
				span: sp(line)
			};
		}

		final clsPurePoint = mkCls("demo.PurePoint", "PurePoint", [
			mkFieldVar("x", intTy, 1),
			mkFieldVar("y", TFloat(FRValue), 2)
		], [], 1);

		final clsPurePair = mkCls("demo.PurePair", "PurePair", [
			mkFieldVar("a", purePointTy, 3),
			mkFieldVar("label", strTy, 4)
		], [], 2);

		final clsCowHolder = mkCls("demo.CowHolder", "CowHolder", [
			mkFieldVar("items", mutArrIntTy, 5)
		], [], 3);

		final clsOuterHolder = mkCls("demo.OuterCowHolder", "OuterCowHolder", [
			mkFieldVar("inner", cowHolderTy, 6)
		], [], 4);

		final clsImmNode = mkCls("demo.ImmNode", "ImmNode", [
			mkFieldVar("val", intTy, 7),
			mkFieldVar("next", TNull(selfRecNodeTy), 8)
		], [], 5);

		// Helper class with transitive read-only, transitive mutating, and escaping mutual cycle methods
		final helperTypeExpr = ex(ETypeExpr("demo.Helpers"), TVoid, 10);

		final vRoIn = mkLocal(101, "xs", arrIntTy, 10);
		final bodyRoInner = ex(EField(ex(ELocal(vRoIn), arrIntTy, 10), "length", false), intTy, 10);
		final mRoInner = mkMethod("roInner", "xs", arrIntTy, intTy, bodyRoInner, true, 10);

		final vRoOut = mkLocal(111, "xs", arrIntTy, 11);
		final bodyRoOuter = ex(ECall(ex(EField(helperTypeExpr, "roInner", true), mRoInner.ty, 11), [ex(ELocal(vRoOut), arrIntTy, 11)]), intTy, 11);
		final mRoOuter = mkMethod("roOuter", "xs", arrIntTy, intTy, bodyRoOuter, true, 11);

		final vMutIn = mkLocal(121, "xs", arrIntTy, 12);
		final bodyMutInner = ex(ECall(ex(EField(ex(ELocal(vMutIn), arrIntTy, 12), "push", false), TFn([{name: "v", ty: intTy, isOptional: false}], intTy), 12), [ex(EConst(ICInt(1)), intTy, 12)]), intTy, 12);
		final mMutInner = mkMethod("mutInner", "xs", arrIntTy, intTy, bodyMutInner, true, 12);

		final vMutOut = mkLocal(131, "xs", arrIntTy, 13);
		final bodyMutOuter = ex(ECall(ex(EField(helperTypeExpr, "mutInner", true), mMutInner.ty, 13), [ex(ELocal(vMutOut), arrIntTy, 13)]), intTy, 13);
		final mMutOuter = mkMethod("mutOuter", "xs", arrIntTy, intTy, bodyMutOuter, true, 13);

		// Mutual cycle: cycleA calls cycleB; cycleB calls cycleA and mutates + returns xs (escapes)
		final vCycA = mkLocal(141, "xs", arrIntTy, 14);
		final bodyCycA = ex(ECall(ex(EField(helperTypeExpr, "cycleB", true), TFn([{name: "xs", ty: arrIntTy, isOptional: false}], arrIntTy), 14), [ex(ELocal(vCycA), arrIntTy, 14)]), arrIntTy, 14);
		final mCycA = mkMethod("cycleA", "xs", arrIntTy, arrIntTy, bodyCycA, true, 14);

		final vCycB = mkLocal(151, "xs", arrIntTy, 15);
		final bodyCycB = ex(EBlock([
			ex(ECall(ex(EField(ex(ELocal(vCycB), arrIntTy, 15), "push", false), TFn([{name: "v", ty: intTy, isOptional: false}], intTy), 15), [ex(EConst(ICInt(7)), intTy, 15)]), intTy, 15),
			ex(ECall(ex(EField(helperTypeExpr, "cycleA", true), TFn([{name: "xs", ty: arrIntTy, isOptional: false}], arrIntTy), 15), [ex(ELocal(vCycB), arrIntTy, 15)]), arrIntTy, 15),
			ex(EReturn(ex(ELocal(vCycB), arrIntTy, 15)), arrIntTy, 15)
		]), arrIntTy, 15);
		final mCycB = mkMethod("cycleB", "xs", arrIntTy, arrIntTy, bodyCycB, true, 15);

		final clsHelpers = mkCls("demo.Helpers", "Helpers", [], [
			mRoInner, mRoOuter, mMutInner, mMutOuter, mCycA, mCycB
		], 6);

		// Instance class testing receiver mutation propagation
		final recvThis = ex(EConst(ICThis), TClass("demo.Counter", []), 20);
		final mWriteVal = mkMethod("writeVal", "n", intTy, TVoid, ex(EBinOp(BOAssign, ex(EField(recvThis, "count", false), intTy, 20), ex(ELocal(mkLocal(201, "n", intTy, 20)), intTy, 20)), intTy, 20), false, 20);
		final mBump = mkMethod("bump", "n", intTy, TVoid, ex(ECall(ex(EField(recvThis, "writeVal", false), mWriteVal.ty, 21), [ex(ELocal(mkLocal(211, "n", intTy, 21)), intTy, 21)]), TVoid, 21), false, 21);
		final clsCounter = mkCls("demo.Counter", "Counter", [
			mkFieldVar("count", intTy, 19),
			mWriteVal,
			mBump
		], [], 7);

		final mod:IrModule = {
			name: "demo.Wu07",
			filePath: "Wu07.hx",
			fileIdx: 0,
			imports: [],
			decls: [
				IDClass(clsPurePoint),
				IDClass(clsPurePair),
				IDClass(clsCowHolder),
				IDClass(clsOuterHolder),
				IDClass(clsImmNode),
				IDClass(clsHelpers),
				IDClass(clsCounter)
			],
			dataTables: [],
			span: sp(1)
		};
		final symtab = IrSymtab.fromModule(mod);
		final hooks:OwnershipSummaryHooks = {
			isMutableRefParamType: function(ty:IrType):Bool {
				return switch (ty) {
					case TClass(fn, _): fn == "Array" || fn == "MutArray";
					case _: false;
				};
			},
			isStructRefCandidateType: function(ty:IrType):Bool {
				return switch (ty) {
					case TClass(fn, _): fn == "demo.PurePoint" || fn == "demo.PurePair";
					case _: false;
				};
			},
			isNullArrayParamType: function(ty:IrType):Bool {
				return switch (ty) {
					case TNull(TClass("Array", _)): true;
					case _: false;
				};
			},
			usesHandleIdentity: function(_:IrClassDecl):Bool { return false; },
			isVirtualOrInterfaceMethod: function(_:IrClassDecl, _:IrField, _:Bool):Bool { return false; },
			isMutatingTraitMethod: function(_:String):Bool { return false; },
			isExternField: function(cf:IrField):Bool { return cf.isExtern; },
			interfaceMethodKey: function(modName:String, clsName:String, fieldName:String):String {
				return modName + "." + clsName + "::" + fieldName;
			}
		};

		final summary = new OwnershipSummary(symtab, hooks);

		// Positive 1 & 2: containsCowContainer for pure immutable records vs nested MutArray
		assertTrue(!summary.containsCowContainer(intTy), "WU-07 Int containsCowContainer is false");
		assertTrue(!summary.containsCowContainer(purePointTy), "WU-07 PurePoint containsCowContainer is false");
		assertTrue(!summary.containsCowContainer(purePairTy), "WU-07 PurePair containsCowContainer is false");
		assertTrue(!summary.containsCowContainer(selfRecNodeTy), "WU-07 recursive immutable ImmNode terminates with false");
		assertTrue(summary.containsCowContainer(mutArrIntTy), "WU-07 MutArray<Int> containsCowContainer is true");
		assertTrue(summary.containsCowContainer(cowHolderTy), "WU-07 CowHolder with MutArray field is true");
		assertTrue(summary.containsCowContainer(outerHolderTy), "WU-07 OuterCowHolder transitively containing MutArray is true");

		// Positive 3: transitive read-only vs mutating helper chains
		assertTrue(!summary.argIsMutated(bodyRoOuter, "xs"), "WU-07 transitive read-only chain argIsMutated is false");
		assertTrue(summary.argIsMutated(bodyMutOuter, "xs"), "WU-07 transitive mutating chain argIsMutated is true");

		// Positive 4: direct paramEscapes checks
		assertTrue(!OwnershipSummary.paramEscapes(bodyRoInner, "xs"), "WU-07 paramEscapes false for field length read");
		assertTrue(!OwnershipSummary.paramEscapes(bodyMutInner, "xs"), "WU-07 paramEscapes false for in-place push");
		assertTrue(OwnershipSummary.paramEscapes(bodyCycB, "xs"), "WU-07 paramEscapes true for returned parameter");
		final closureEsc = ex(EFunction({args: [], retTy: arrIntTy, body: ex(ELocal(vRoIn), arrIntTy, 30), span: sp(30)}), TFn([], arrIntTy), 30);
		assertTrue(OwnershipSummary.paramEscapes(closureEsc, "xs"), "WU-07 paramEscapes true for closure capture");

		// Positive 5 & Negative 1: fixed-point summary across read-only, mutating, and escaping mutual cycle
		final targets:Array<OwnershipSummaryTarget> = [
			{cls: clsHelpers, cf: mRoInner, isStatic: true},
			{cls: clsHelpers, cf: mRoOuter, isStatic: true},
			{cls: clsHelpers, cf: mMutInner, isStatic: true},
			{cls: clsHelpers, cf: mMutOuter, isStatic: true},
			{cls: clsHelpers, cf: mCycA, isStatic: true},
			{cls: clsHelpers, cf: mCycB, isStatic: true},
			{cls: clsCounter, cf: mWriteVal, isStatic: false},
			{cls: clsCounter, cf: mBump, isStatic: false}
		];
		final results = summary.summarizeFunctionsFixedPoint(targets, 16);
		assertTrue(results.length == 8, "WU-07 summarizeFunctionsFixedPoint returns 8 summaries");

		final sRoOut = results[1];
		assertTrue(sRoOut.converged && sRoOut.params[0].ownership == OKBorrowed && !sRoOut.params[0].mutated && !sRoOut.params[0].escapes && !sRoOut.params[0].nonEscapingMut, "WU-07 roOuter summary is OKBorrowed");

		final sMutOut = results[3];
		assertTrue(sMutOut.converged && sMutOut.params[0].ownership == OKInout && sMutOut.params[0].mutated && !sMutOut.params[0].escapes && sMutOut.params[0].nonEscapingMut, "WU-07 mutOuter summary is OKInout nonEscapingMut");

		final sCycA = results[4];
		final sCycB = results[5];
		assertTrue(sCycA.converged && sCycA.params[0].mutated && sCycA.params[0].escapes && !sCycA.params[0].nonEscapingMut && sCycA.params[0].ownership == OKOwned, "WU-07 cycleA converges and flags escape/mutation as OKOwned");
		assertTrue(sCycB.converged && sCycB.params[0].mutated && sCycB.params[0].escapes && !sCycB.params[0].nonEscapingMut && sCycB.params[0].ownership == OKOwned, "WU-07 cycleB converges and flags escape/mutation as OKOwned");
		assertTrue(sCycB.ret.containsCowContainer && sCycB.ret.returnsParamIndices.length == 1 && sCycB.ret.returnsParamIndices[0] == 0, "WU-07 cycleB return summary tracks COW container and returned param 0");

		// Negative 2: receiver mutation propagation across helper call
		assertTrue(summary.fieldWritesReceiver(mBump, clsCounter), "WU-07 fieldWritesReceiver propagates across this.writeVal");
		assertTrue(results[7].selfMutated, "WU-07 bump summary flags selfMutated = true");
		assertTrue(summary.isReadOnlyNullArrayParam(clsHelpers, mRoInner, bodyRoInner, "xs", true), "WU-07 isReadOnlyNullArrayParam true for read-only body");
		assertTrue(!summary.isReadOnlyNullArrayParam(clsHelpers, mMutInner, bodyMutInner, "xs", true), "WU-07 isReadOnlyNullArrayParam false for mutated body");
		assertTrue(!summary.isReadOnlyNullArrayParam(clsHelpers, mCycB, bodyCycB, "xs", true), "WU-07 isReadOnlyNullArrayParam false for escaping body");

		// Negative 3: unconverged fixed-point falls back conservatively to OKOwned / escapes = true / nonEscapingMut = false
		final unconv = summary.summarizeFunctionsFixedPoint(targets, 1);
		final sUnconvRo = unconv[1];
		assertTrue(!sUnconvRo.converged && sUnconvRo.params[0].escapes && !sUnconvRo.params[0].nonEscapingMut && sUnconvRo.params[0].ownership == OKOwned, "WU-07 maxIterations=1 unconverged falls back conservatively to OKOwned");
	}

	static function testWu08AnalysisAlignment():Void {
		// Positive: shared read-only method classification matches RustMutInferPass / RustCloneElidePass rule
		assertTrue(LivenessMove.isReadOnlyRootMethod("len"), "WU-08 len is read-only root method");
		assertTrue(LivenessMove.isReadOnlyRootMethod("get"), "WU-08 get is read-only root method");
		assertTrue(LivenessMove.isReadOnlyRootMethod("contains"), "WU-08 contains is read-only root method");
		assertTrue(LivenessMove.isReadOnlyRootMethod("size"), "WU-08 size is read-only root method");

		// Negative: mutating methods are never classified as read-only
		assertTrue(!LivenessMove.isReadOnlyRootMethod("push"), "WU-08 push is not read-only");
		assertTrue(!LivenessMove.isReadOnlyRootMethod("pop"), "WU-08 pop is not read-only");
		assertTrue(!LivenessMove.isReadOnlyRootMethod("clear"), "WU-08 clear is not read-only");
		assertTrue(!LivenessMove.isReadOnlyRootMethod("remove"), "WU-08 remove is not read-only");
		assertTrue(!LivenessMove.isReadOnlyRootMethod("insert"), "WU-08 insert is not read-only");

		// Positive/Negative: PlaceBorrow disjoint sibling fields vs overlapping parent/child
		final intTy = TInt(32);
		final sp = function(line:Int):IrSpan {
			return {fileIdx: 0, start: line * 10, end: line * 10 + 9, line: line, col: 1};
		};
		final ex = function(kind:IrExprKind, ty:IrType, line:Int):IrExpr {
			return {kind: kind, ty: ty, span: sp(line), floatRole: FRNone, useMode: UMRead};
		};
		final mkVar = function(id:Int, name:String, ty:IrType, line:Int):IrVar {
			return {
				id: id,
				name: name,
				ty: ty,
				isMutable: true,
				isInout: false,
				isCaptured: false,
				floatRole: FRNone,
				useMode: UMRead,
				span: sp(line)
			};
		};
		final idStrip = function(e:IrExpr):IrExpr { return e; };
		final vA = mkVar(801, "a", TClass("demo.Pair", []), 1);
		final vB = mkVar(802, "b", TClass("demo.Pair", []), 1);
		final pathAx = PlaceBorrow.extractPlacePath(ex(EField(ex(ELocal(vA), vA.ty, 2), "x", false), intTy, 2), idStrip);
		final pathAy = PlaceBorrow.extractPlacePath(ex(EField(ex(ELocal(vA), vA.ty, 3), "y", false), intTy, 3), idStrip);
		final pathA = PlaceBorrow.extractPlacePath(ex(ELocal(vA), vA.ty, 4), idStrip);
		final pathB = PlaceBorrow.extractPlacePath(ex(ELocal(vB), vB.ty, 5), idStrip);
		assertTrue(pathAx != null && pathAy != null && !PlaceBorrow.placePathsOverlap(pathAx, pathAy), "WU-08 disjoint sibling fields a.x and a.y do not overlap");
		assertTrue(pathA != null && pathB != null && !PlaceBorrow.placePathsOverlap(pathA, pathB), "WU-08 disjoint locals a and b do not overlap");
		assertTrue(pathA != null && pathAx != null && PlaceBorrow.placePathsOverlap(pathA, pathAx), "WU-08 parent a and child a.x overlap");

		final vArr = mkVar(803, "arr", TClass("Array", [intTy]), 6);
		final vI = mkVar(804, "i", intTy, 6);
		final vJ = mkVar(805, "j", intTy, 6);
		final pathArrI = PlaceBorrow.extractPlacePath(ex(EArray(ex(ELocal(vArr), vArr.ty, 7), ex(ELocal(vI), intTy, 7)), intTy, 7), idStrip);
		final pathArrJ = PlaceBorrow.extractPlacePath(ex(EArray(ex(ELocal(vArr), vArr.ty, 8), ex(ELocal(vJ), intTy, 8)), intTy, 8), idStrip);
		assertTrue(pathArrI != null && pathArrJ != null && PlaceBorrow.placePathsOverlap(pathArrI, pathArrJ), "WU-08 dual array index borrows arr[i] and arr[j] conservatively overlap");
	}

	static function testP2SweepRegressions():Void {
		final intTy = TInt(32);
		final strTy = TString;
		final voidTy = TVoid;
		final ex = function(kind:IrExprKind, ty:IrType, line:Int):IrExpr {
			return {
				kind: kind,
				ty: ty,
				floatRole: FRNone,
				useMode: UMRead,
				span: sp(line)
			};
		};
		final mkLocal = function(id:Int, name:String, ty:IrType, line:Int):IrVar {
			return {
				id: id,
				name: name,
				ty: ty,
				isMutable: false,
				isInout: false,
				isCaptured: false,
				floatRole: FRNone,
				useMode: UMRead,
				span: sp(line)
			};
		};
		final mkMethod = function(name:String, ty:IrType, fn:IrFunc, isStatic:Bool, declOrder:Int, line:Int):IrField {
			return {
				name: name,
				kind: IFKMethod(fn),
				ty: ty,
				isStatic: isStatic,
				isPublic: true,
				isOverride: false,
				isFinal: false,
				isInline: false,
				isExtern: false,
				declOrder: declOrder,
				init: null,
				meta: [],
				span: sp(line)
			};
		};
		final mkCls = function(typeId:Int, fullName:String, fields:Array<IrField>, statics:Array<IrField>, declOrder:Int):IrClassDecl {
			var parts = fullName.split(".");
			var clsName = parts[parts.length - 1];
			var pack = parts.slice(0, parts.length - 1);
			return {
				typeId: typeId,
				fullName: fullName,
				pack: pack,
				name: clsName,
				typeParams: [],
				classKind: CKNormal,
				superClass: null,
				interfaces: [],
				fields: fields,
				statics: statics,
				ctor: null,
				meta: [],
				metaFlags: 0,
				reprRole: RRPlainClass,
				capFlags: 0,
				declOrder: declOrder,
				span: sp(1)
			};
		};
		final mkMod = function(name:String, decls:Array<IrTypeDecl>):IrModule {
			return {
				name: name,
				fileIdx: 0,
				filePath: name + ".bp",
				imports: [],
				decls: decls,
				dataTables: [],
				span: sp(1)
			};
		};
		final mkFunc = function(body:IrExpr, deferStack:Null<IrDeferStackDesc>, flowFrame:Null<IrFlowFrameDesc>):IrFunc {
			var fnObj:IrFunc = {
				args: [],
				retTy: voidTy,
				body: body,
				span: sp(1)
			};
			if (deferStack != null) {
				fnObj.deferStack = deferStack;
			}
			if (flowFrame != null) {
				fnObj.flowFrame = flowFrame;
			}
			return fnObj;
		};
		final mkModWithFunc = function(fn:IrFunc):IrModule {
			return mkMod("p2.TestCls", [IDClass(mkCls(1, "p2.TestCls", [], [mkMethod("run", TFn([], voidTy), fn, true, 0, 1)], 0))]);
		};

		// 1. BirVerify flowFrame checks
		var emptyBody = ex(EBlock([]), voidTy, 1);
		assertTrue(isErr(BirVerify.verifyModule(mkModWithFunc(mkFunc(emptyBody, null, {
			stateCount: -1,
			liveVarIdsByState: [],
			suspendSpanLines: []
		})))), "P2 BirVerify rejects negative flowFrame.stateCount");
		assertTrue(isErr(BirVerify.verifyModule(mkModWithFunc(mkFunc(emptyBody, null, {
			stateCount: 2,
			liveVarIdsByState: [[]],
			suspendSpanLines: []
		})))), "P2 BirVerify rejects flowFrame liveVarIdsByState length mismatch");
		assertTrue(isErr(BirVerify.verifyModule(mkModWithFunc(mkFunc(emptyBody, null, {
			stateCount: 1,
			liveVarIdsByState: [[-3]],
			suspendSpanLines: []
		})))), "P2 BirVerify rejects negative var id in flowFrame");

		// 2. BirVerify deferStack checks
		assertTrue(isErr(BirVerify.verifyModule(mkModWithFunc(mkFunc(emptyBody, {
			entries: [{id: -1, scopeDepth: 0, capturedVarIds: [], span: sp(2)}]
		}, null)))), "P2 BirVerify rejects negative defer entry id");
		assertTrue(isErr(BirVerify.verifyModule(mkModWithFunc(mkFunc(emptyBody, {
			entries: [{id: 0, scopeDepth: -1, capturedVarIds: [], span: sp(2)}]
		}, null)))), "P2 BirVerify rejects negative defer scopeDepth");
		assertTrue(isErr(BirVerify.verifyModule(mkModWithFunc(mkFunc(emptyBody, {
			entries: [{id: 0, scopeDepth: 0, capturedVarIds: [-5], span: sp(2)}]
		}, null)))), "P2 BirVerify rejects negative defer capturedVarId");

		// 3. BirVerify enum ctor declOrder < 0
		var badEnumMod = mkMod("p2.BadEnum", [IDEnum({
			typeId: 2,
			fullName: "p2.BadEnum",
			pack: ["p2"],
			name: "BadEnum",
			typeParams: [],
			reprRole: RREnum,
			meta: [],
			metaFlags: 0,
			capFlags: 0,
			ctors: [{
				name: "A",
				index: 0,
				args: [],
				ty: TEnum("p2.BadEnum", []),
				declOrder: -1,
				span: sp(2)
			}],
			declOrder: 0,
			span: sp(1)
		})]);
		assertTrue(isErr(BirVerify.verifyModule(badEnumMod)), "P2 BirVerify rejects negative enum ctor declOrder");

		// 4. IrDataTableUtil chunk getters overflow-safe upper bound
		var dtBytes:IrDataTable = {name: "b", kind: DKBytes, byteValues: [1, 2, 3], intValues: [], stringValues: [], floatValues: [], chunkSize: 2, declOrder: 0};
		var dtInts:IrDataTable = {name: "i", kind: DKInts, byteValues: [], intValues: [10, 20, 30], stringValues: [], floatValues: [], chunkSize: 2, declOrder: 1};
		var dtStrs:IrDataTable = {name: "s", kind: DKStrings, byteValues: [], intValues: [], stringValues: ["a", "b"], floatValues: [], chunkSize: 2, declOrder: 2};
		var dtFlts:IrDataTable = {name: "f", kind: DKFloats, byteValues: [], intValues: [], stringValues: [], floatValues: ["1.0", "2.0"], chunkSize: 2, declOrder: 3};
		assertTrue(IrDataTableUtil.getByteChunk(dtBytes, 0x7fffffff).length == 0, "P2 getByteChunk overflow-safe upper bound");
		assertTrue(IrDataTableUtil.getIntChunk(dtInts, 0x7fffffff).length == 0, "P2 getIntChunk overflow-safe upper bound");
		assertTrue(IrDataTableUtil.getStringChunk(dtStrs, 0x7fffffff).length == 0, "P2 getStringChunk overflow-safe upper bound");
		assertTrue(IrDataTableUtil.getFloatChunk(dtFlts, 0x7fffffff).length == 0, "P2 getFloatChunk overflow-safe upper bound");
		assertTrue(IrDataTableUtil.getByteChunk(dtBytes, 1).length == 1 && IrDataTableUtil.getByteChunk(dtBytes, 1)[0] == 3, "P2 getByteChunk valid tail chunk");

		// 5. BirVerify ESwitch case value wrapped in EMeta/ECast
		var eEnumMod = mkMod("p2.WrapEnum", [
			IDEnum({
				typeId: 10,
				fullName: "p2.Two",
				pack: ["p2"],
				name: "Two",
				typeParams: [],
				reprRole: RREnum,
				meta: [],
				metaFlags: 0,
				capFlags: 0,
				ctors: [
					{name: "One", index: 0, args: [], ty: TEnum("p2.Two", []), declOrder: 0, span: sp(2)},
					{name: "Two", index: 1, args: [], ty: TEnum("p2.Two", []), declOrder: 1, span: sp(3)}
				],
				declOrder: 0,
				span: sp(1)
			}),
			IDClass(mkCls(11, "p2.WrapEnum", [], [
				mkMethod(
					"f",
					TFn([{name: "x", ty: TEnum("p2.Two", []), isOptional: false}], intTy),
					{
						args: [mkLocal(100, "x", TEnum("p2.Two", []), 4)],
						retTy: intTy,
						body: ex(ESwitch(
							ex(EEnumIndex(ex(ELocal(mkLocal(100, "x", TEnum("p2.Two", []), 4)), TEnum("p2.Two", []), 4)), intTy, 4),
							[
								{
									values: [ex(EMeta({name: "tag", params: []}, ex(EConst(ICInt(0)), intTy, 5)), intTy, 5)],
									body: ex(EReturn(ex(EConst(ICInt(1)), intTy, 5)), voidTy, 5),
									span: sp(5)
								},
								{
									values: [ex(ECast(ex(EConst(ICString("Two")), strTy, 6), intTy, CKTransparent), intTy, 6)],
									body: ex(EReturn(ex(EConst(ICInt(2)), intTy, 6)), voidTy, 6),
									span: sp(6)
								}
							],
							null,
							true
						), intTy, 4),
						span: sp(4)
					},
					true,
					0,
					4
				)
			], 1))
		]);
		assertTrue(!isErr(BirVerify.verifyModule(eEnumMod)), "P2 BirVerify accepts exhaustive ESwitch with EMeta/ECast case values");

		// 6. LivenessMove.alwaysTerminates: mid-block EReturn
		var vM = mkLocal(900, "m", strTy, 1);
		var vCond = mkLocal(901, "cond", TBool, 1);
		var moveExpr = ex(EMeta({name: "move_local", params: []}, ex(ELocal(vM), strTy, 2)), strTy, 2);
		var thenMidRet = ex(EBlock([
			moveExpr,
			ex(EReturn(null), voidTy, 3),
			ex(EConst(ICInt(0)), intTy, 3)
		]), voidTy, 2);
		var afterIf = [
			ex(EIf(ex(ELocal(vCond), TBool, 2), thenMidRet, null), voidTy, 2),
			ex(ELocal(vM), strTy, 4)
		];
		var livenessViolations = LivenessMove.detectUseAfterMove(afterIf, [], function(e:IrExpr):IrExpr { return e; });
		assertTrue(livenessViolations.length == 0, "P2 LivenessMove recognizes mid-block EReturn as terminating");

		// 7. OwnershipSummary: read-only arg escape, indirect return, receiver selfMutated
		var arrIntTy = TClass("Array", [intTy]);
		var boxTy = TClass("p2.Box", []);
		var vXs = mkLocal(910, "xs", arrIntTy, 1);
		var vOther = mkLocal(911, "other", boxTy, 1);
		var vB = mkLocal(912, "b", boxTy, 6);
		var clsBox = mkCls(
			20,
			"p2.Box",
			[
				mkMethod("mutateSelf", TFn([], voidTy), {
					args: [],
					retTy: voidTy,
					body: ex(EBinOp(BOAssign, ex(EField(ex(EConst(ICThis), boxTy, 2), "v", false), intTy, 2), ex(EConst(ICInt(1)), intTy, 2)), intTy, 2),
					span: sp(2)
				}, false, 0, 2)
			],
			[
				mkMethod("escapeViaReadOnlyArg", TFn([{name: "other", ty: boxTy, isOptional: false}, {name: "xs", ty: arrIntTy, isOptional: false}], intTy), {
					args: [vOther, vXs],
					retTy: intTy,
					body: ex(EReturn(ex(ECall(ex(EField(ex(ELocal(vOther), boxTy, 3), "get", false), TFn([{name: "k", ty: arrIntTy, isOptional: false}], intTy), 3), [ex(ELocal(vXs), arrIntTy, 3)]), intTy, 3)), voidTy, 3),
					span: sp(3)
				}, true, 0, 3),
				mkMethod("passThrough", TFn([{name: "xs", ty: arrIntTy, isOptional: false}], arrIntTy), {
					args: [vXs],
					retTy: arrIntTy,
					body: ex(EReturn(ex(ELocal(vXs), arrIntTy, 4)), voidTy, 4),
					span: sp(4)
				}, true, 1, 4),
				mkMethod("callPassThrough", TFn([{name: "xs", ty: arrIntTy, isOptional: false}], arrIntTy), {
					args: [vXs],
					retTy: arrIntTy,
					body: ex(EReturn(ex(ECall(ex(EField(ex(ETypeExpr("p2.Box"), boxTy, 5), "passThrough", true), TFn([{name: "xs", ty: arrIntTy, isOptional: false}], arrIntTy), 5), [ex(ELocal(vXs), arrIntTy, 5)]), arrIntTy, 5)), voidTy, 5),
					span: sp(5)
				}, true, 2, 5),
				mkMethod("callMutReceiver", TFn([{name: "b", ty: boxTy, isOptional: false}], voidTy), {
					args: [vB],
					retTy: voidTy,
					body: ex(ECall(ex(EField(ex(ELocal(vB), boxTy, 6), "mutateSelf", false), TFn([], voidTy), 6), []), voidTy, 6),
					span: sp(6)
				}, true, 3, 6)
			],
			0
		);
		var owMod = mkMod("p2.Box", [IDClass(clsBox)]);
		var owSymtab = IrSymtab.fromModule(owMod);
		var owHooks:OwnershipSummaryHooks = {
			isMutableRefParamType: function(ty:IrType):Bool {
				return switch (ty) {
					case TClass(fn, _): fn == "Array";
					case _: false;
				};
			},
			isStructRefCandidateType: function(_:IrType):Bool { return false; },
			isNullArrayParamType: function(_:IrType):Bool { return false; },
			usesHandleIdentity: function(_:IrClassDecl):Bool { return false; },
			isVirtualOrInterfaceMethod: function(_:IrClassDecl, _:IrField, _:Bool):Bool { return false; },
			isMutatingTraitMethod: function(_:String):Bool { return false; },
			isExternField: function(cf:IrField):Bool { return cf.isExtern; },
			interfaceMethodKey: function(modName:String, clsName:String, fieldName:String):String {
				return modName + "." + clsName + "::" + fieldName;
			}
		};
		var ow = new OwnershipSummary(owSymtab, owHooks);
		var targets:Array<OwnershipSummaryTarget> = [
			{cls: clsBox, cf: clsBox.fields[0], isStatic: false},
			{cls: clsBox, cf: clsBox.statics[0], isStatic: true},
			{cls: clsBox, cf: clsBox.statics[1], isStatic: true},
			{cls: clsBox, cf: clsBox.statics[2], isStatic: true},
			{cls: clsBox, cf: clsBox.statics[3], isStatic: true}
		];
		var summaries = ow.summarizeFunctionsFixedPoint(targets, 16);
		assertTrue(summaries[0].selfMutated, "P2 OwnershipSummary mutateSelf sets selfMutated");
		assertTrue(summaries[1].params[1].escapes, "P2 OwnershipSummary other.get(xs) marks argument xs as escaping");
		assertTrue(summaries[2].ret.returnsParamIndices.indexOf(0) >= 0, "P2 OwnershipSummary passThrough returns param 0");
		assertTrue(summaries[3].ret.returnsParamIndices.indexOf(0) >= 0, "P2 OwnershipSummary callPassThrough propagates indirect return param 0");
		assertTrue(summaries[4].params[0].mutated, "P2 OwnershipSummary callMutReceiver propagates receiver selfMutated to param 0");
	}

	static function isErr<T, E>(res:BirResult<T, E>):Bool {
		return switch (res) {
			case Ok(_): false;
			case Err(_): true;
		};
	}
}

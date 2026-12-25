package bir;

import bir.BirCodec;
import bir.BirVerify;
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

	static function isErr<T, E>(res:BirResult<T, E>):Bool {
		return switch (res) {
			case Ok(_): false;
			case Err(_): true;
		};
	}
}

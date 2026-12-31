package beep;

import haxe.io.Bytes;
import haxe.io.FPHelper;
import std.Console;
import std.Process;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BbcWriter.BbcBodyConst;
import beep.BirToBbc;
import beep.TypeVm;
import beep.TypeVm.TypeVal;
import beep.TypeVm.TypeVmConfig;
import beep.TypeVm.TypeVmErrorCode;
import beep.TypeVmBridge;
import beep.TypeVmBridge.ComptimeEvalCache;
import beep.TypeVmBridge.ComptimeLiteral;
import beep.VmExecEnumTupleMap;
import beep.VmExecCallFrame;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmExecClosureLoop;
import beep.VmExecDyn;
import beep.VmExecErr;
import beep.VmLower.FlatFunction;
import beep.VmLower.FlatModule;
import beep.VmMemory;
import beep.VmMemory.VmPagedMemory;
import beep.VmSlabHeap;
import bir.IrAst;
import bir.IrModule;
import bir.IrTypes;
import std.Test;

/**
 * Positive, negative, security, and end-to-end tests for WU-38
 * TypeVmBridge (evalComptimeFnToLiteral pure sandbox bridge).
 * Keeps TypeVmAssertTest.hx completely free of runtime VM imports.
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg.
 */
class TypeVmBridgeTest {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function check(cond:Bool, label:String):Void {
		if (cond) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL: " + label);
		}
	}

	static function checkEqInt(actual:Int, expected:Int, label:String):Void {
		if (actual == expected) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL: " + label + " (expected=" + expected + ", actual=" + actual + ")");
		}
	}

	static function checkEqStr(actual:String, expected:String, label:String):Void {
		if (actual == expected) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL: " + label + " (expected=" + expected + ", actual=" + actual + ")");
		}
	}

	static function mkFn(
		fnIdx:Int,
		name:String,
		paramCount:Int,
		localCount:Int,
		ops:Array<Int>,
		arg0:Array<Int>,
		arg1:Array<Int>,
		bodyConsts:Null<Array<BbcBodyConst>> = null,
		recordLayouts:Null<Array<Array<Int>>> = null,
		poolStrings:Null<Array<String>> = null
	):FlatFunction {
		var fuel:Array<Int> = [];
		var pcMap:Array<Int> = [];
		var i = 0;
		while (i < ops.length) {
			fuel.push(1);
			pcMap.push(i);
			i = i + 1;
		}
		return {
			name: name,
			fnIdx: fnIdx,
			paramCount: paramCount,
			localCount: localCount,
			inoutMask: 0,
			ops: ops,
			arg0: arg0,
			arg1: arg1,
			fuelCost: fuel,
			pcMap: pcMap,
			bodyConsts: bodyConsts != null ? bodyConsts : [],
			decPool: [],
			recordLayouts: recordLayouts != null ? recordLayouts : [],
			poolStrings: poolStrings != null ? poolStrings : [],
			compiledBytes: ops.length * 16
		};
	}

	static function mkMod(name:String, fns:Array<FlatFunction>):FlatModule {
		var total = 0;
		var i = 0;
		while (i < fns.length) {
			total = total + fns[i].compiledBytes;
			i = i + 1;
		}
		return {
			moduleName: name,
			functions: fns,
			totalCompiledBytes: total,
			maxCompiledBytes: 16777216
		};
	}

	static function mkStrConst(s:String):BbcBodyConst {
		return {
			kind: BbcWriter.CONST_STRING,
			data: Bytes.ofString(s)
		};
	}

	static function zeroSpan():IrSpan {
		return { fileIdx: 0, start: 0, end: 0, line: 1, col: 1 };
	}

	static function makeIntExpr(v:Int):IrExpr {
		return {
			kind: EConst(ICInt(v)),
			ty: bir.IrTypes.IrType.TInt(32),
			span: zeroSpan(),
			floatRole: FRNone,
			useMode: UMRead
		};
	}

	static function makeMinimalBirProg(retExpr:IrExpr, capFlags:Int):IrProgram {
		var fn:IrFunc = {
			args: [],
			retTy: bir.IrTypes.IrType.TInt(32),
			body: retExpr,
			span: zeroSpan()
		};
		var field:IrField = {
			name: "run",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: bir.IrTypes.IrType.TFn([], bir.IrTypes.IrType.TInt(32)),
			kind: IFKMethod(fn),
			init: null,
			declOrder: 0,
			span: zeroSpan()
		};
		var cls:IrClassDecl = {
			typeId: 1,
			fullName: "test.Mod",
			pack: ["test"],
			name: "Mod",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRTopLevel,
			capFlags: capFlags,
			classKind: CKTopLevel,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [field],
			declOrder: 0,
			span: zeroSpan()
		};
		var mod:IrModule = {
			name: "test",
			fileIdx: 0,
			filePath: "test.beep",
			imports: [],
			decls: [bir.IrAst.IrTypeDecl.IDClass(cls)],
			dataTables: [],
			span: zeroSpan()
		};
		return {
			formatVersion: 1,
			modules: [mod],
			mainModule: "test",
			mainType: "test.Mod"
		};
	}

	static function testPositiveLiterals():Void {
		// 1. Arithmetic: (17 + 25) * 2 = 84
		var fnArith = mkFn(0, "arith", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_BINOP, BbcWriter.OP_CONST_I32, BbcWriter.OP_BINOP, BbcWriter.OP_RETURN_EXPR],
			[17, 25, BbcWriter.BINOP_ADD, 2, BbcWriter.BINOP_MUL, 0],
			[0, 0, 0, 0, 0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnArith]), 0)) {
			case Err(e): check(false, "arith Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "arith liveObjects == 0");
				check(r.executedOps > 0, "arith executedOps > 0");
				switch (r.literal) {
					case CLInt(n): checkEqInt(n, 84, "arith literal == 84");
					case CLUnit | CLBool(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "arith expected CLInt");
				}
				switch (TypeVmBridge.literalToTypeVal(r.literal)) {
					case Ok(TVLitInt(n)): checkEqInt(n, 84, "arith TypeVal == TVLitInt(84)");
					case Ok(_) | Err(_): check(false, "arith TypeVal expected TVLitInt(84)");
				}
		}

		// 2. Bool and Unit
		var fnBool = mkFn(0, "boolFn", 0, 0, [BbcWriter.OP_CONST_BOOL, BbcWriter.OP_RETURN_EXPR], [1, 0], [0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnBool]), 0)) {
			case Err(e): check(false, "bool Ok: " + e.message);
			case Ok(r):
				switch (r.literal) {
					case CLBool(b): check(b, "bool literal == true");
					case CLUnit | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "bool expected CLBool");
				}
		}

		var fnUnit = mkFn(0, "unitFn", 0, 0, [BbcWriter.OP_CONST_UNIT, BbcWriter.OP_RETURN_EXPR], [0, 0], [0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnUnit]), 0)) {
			case Err(e): check(false, "unit Ok: " + e.message);
			case Ok(r):
				switch (r.literal) {
					case CLUnit: check(true, "unit literal == CLUnit");
					case CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "unit expected CLUnit");
				}
		}

		// 3. String literal with L2 cleanup
		var fnStr = mkFn(0, "strFn", 0, 0,
			[BbcWriter.OP_CONST_STRING, BbcWriter.OP_RETURN_EXPR],
			[0, 0], [0, 0], [mkStrConst("beep-comptime")]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnStr]), 0)) {
			case Err(e): check(false, "str Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "str liveObjects == 0");
				switch (r.literal) {
					case CLString(s): checkEqStr(s, "beep-comptime", "str literal matches");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "str expected CLString");
				}
		}
	}

	static function testPositiveCompositesAndRecursion():Void {
		// 4. Recursion within maxRecursionDepth = 64: sum(10) = 55
		// sum(n): if (n <= 0) return 0 else return n + sum(n - 1)
		var fnSum = mkFn(1, "sum", 1, 1,
			[
				BbcWriter.OP_LOCAL_GET,
				BbcWriter.OP_CONST_I32,
				BbcWriter.OP_BINOP,
				BbcWriter.OP_IF_EXPR,
				BbcWriter.OP_CONST_I32,
				BbcWriter.OP_RETURN_EXPR,
				BbcWriter.OP_LOCAL_GET,
				BbcWriter.OP_LOCAL_GET,
				BbcWriter.OP_CONST_I32,
				BbcWriter.OP_BINOP,
				BbcWriter.OP_CONST_I32,
				BbcWriter.OP_CALL,
				BbcWriter.OP_BINOP,
				BbcWriter.OP_RETURN_EXPR
			],
			[0, 0, BbcWriter.BINOP_LE, BbcWriter.IF_BRANCH_FALSE, 0, 0, 0, 0, 1, BbcWriter.BINOP_SUB, 1, BbcWriter.CALL_DIRECT, BbcWriter.BINOP_ADD, 0],
			[0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]);
		var fnMain = mkFn(0, "main", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_CALL, BbcWriter.OP_RETURN_EXPR],
			[10, 1, BbcWriter.CALL_DIRECT, 0],
			[0, 0, 1, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("rec", [fnMain, fnSum]), 0)) {
			case Err(e): check(false, "rec sum(10) Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "rec liveObjects == 0");
				switch (r.literal) {
					case CLInt(n): checkEqInt(n, 55, "rec sum(10) == 55");
					case CLUnit | CLBool(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "rec expected CLInt(55)");
				}
		}

		// 5. Record literal { x: 10, y: 20 } -> CLRecord & TVRecord
		var fnRec = mkFn(0, "recFn", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_RECORD_NEW, BbcWriter.OP_RETURN_EXPR],
			[10, 20, 2, 0],
			[0, 0, 0, 0],
			[],
			[[0, 1]],
			["x", "y"]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnRec]), 0)) {
			case Err(e): check(false, "record Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "record liveObjects == 0");
				switch (r.literal) {
					case CLRecord(fields):
						checkEqInt(fields.length, 2, "record field count == 2");
						checkEqStr(fields[0].name, "x", "record field 0 name");
						checkEqStr(fields[1].name, "y", "record field 1 name");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "record expected CLRecord");
				}
				switch (TypeVmBridge.literalToTypeVal(r.literal)) {
					case Ok(TVRecord(tf)): checkEqInt(tf.length, 2, "record TypeVal len == 2");
					case Ok(_) | Err(_): check(false, "record TypeVal expected TVRecord");
				}
		}

		// 6. Array literal [1, 2, 3]
		var fnArr = mkFn(0, "arrFn", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_ARRAY_NEW, BbcWriter.OP_RETURN_EXPR],
			[1, 2, 3, 0, 0],
			[0, 0, 0, 3, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnArr]), 0)) {
			case Err(e): check(false, "array Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "array liveObjects == 0");
				switch (r.literal) {
					case CLArray(elems): checkEqInt(elems.length, 3, "array len == 3");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "array expected CLArray");
				}
		}

		// 7. Tuple literal (7, true)
		var fnTup = mkFn(0, "tupFn", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_BOOL, BbcWriter.OP_TUPLE_NEW, BbcWriter.OP_RETURN_EXPR],
			[7, 1, 2, 0],
			[0, 0, 0, 0],
			[],
			[[0, 1]]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnTup]), 0)) {
			case Err(e): check(false, "tuple Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "tuple liveObjects == 0");
				switch (r.literal) {
					case CLTuple(elems): checkEqInt(elems.length, 2, "tuple len == 2");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLVariant(_, _):
						check(false, "tuple expected CLTuple");
				}
		}

		// 8. Option None & Some(42)
		var fnNone = mkFn(0, "noneFn", 0, 0, [BbcWriter.OP_OPTION_NONE, BbcWriter.OP_RETURN_EXPR], [0, 0], [0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnNone]), 0)) {
			case Err(e): check(false, "optNone Ok: " + e.message);
			case Ok(r):
				switch (r.literal) {
					case CLOptionNone: check(true, "optNone == CLOptionNone");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "optNone expected CLOptionNone");
				}
		}

		var fnSome = mkFn(0, "someFn", 0, 0, [BbcWriter.OP_CONST_I32, BbcWriter.OP_OPTION_SOME, BbcWriter.OP_RETURN_EXPR], [42, 0, 0], [0, 0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnSome]), 0)) {
			case Err(e): check(false, "optSome Ok: " + e.message);
			case Ok(r):
				switch (r.literal) {
					case CLOptionSome(CLInt(n)): checkEqInt(n, 42, "optSome == 42");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "optSome expected CLOptionSome(CLInt(42))");
				}
		}

		// 9. Enum/Variant & Result.Ok
		var fnEnum = mkFn(0, "enumFn", 0, 0, [BbcWriter.OP_CONST_I32, BbcWriter.OP_ENUM_NEW, BbcWriter.OP_RETURN_EXPR], [99, 3, 0], [0, 1, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnEnum]), 0)) {
			case Err(e): check(false, "enum Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "enum liveObjects == 0");
				switch (r.literal) {
					case CLVariant(tag, args):
						checkEqInt(tag, 3, "enum tag == 3");
						checkEqInt(args.length, 1, "enum arg len == 1");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_):
						check(false, "enum expected CLVariant");
				}
		}

		var fnResOk = mkFn(0, "resOkFn", 0, 0, [BbcWriter.OP_CONST_I32, BbcWriter.OP_RESULT_OK, BbcWriter.OP_RETURN_EXPR], [123, 0, 0], [0, 0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnResOk]), 0)) {
			case Err(e): check(false, "resOk Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "resOk liveObjects == 0");
				switch (r.literal) {
					case CLVariant(tag, args):
						checkEqInt(tag, VmExecErr.VARIANT_RESULT_OK, "resOk tag == 0");
						checkEqInt(args.length, 1, "resOk arg len == 1");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_):
						check(false, "resOk expected CLVariant");
				}
		}
	}

	static function testCacheAndEndToEndBbc():Void {
		// 10. Bounded cache hit/miss and limits
		var cfg:TypeVmConfig = {
			maxRecursionDepth: 64,
			maxFuel: 100000,
			maxCacheEntries: 1,
			maxKeyLength: 8
		};
		var cache = new ComptimeEvalCache(cfg);
		var fn = mkFn(0, "c", 0, 0, [BbcWriter.OP_CONST_I32, BbcWriter.OP_RETURN_EXPR], [7, 0], [0, 0]);
		var mod = mkMod("cm", [fn]);

		switch (TypeVmBridge.evalComptimeFnCached(cache, "k1", mod, 0, cfg)) {
			case Err(e): check(false, "cache miss Ok: " + e.message);
			case Ok(r1):
				check(r1.executedOps > 0, "cache miss executes ops");
				checkEqInt(cache.misses, 1, "cache misses == 1");
		}
		switch (TypeVmBridge.evalComptimeFnCached(cache, "k1", mod, 0, cfg)) {
			case Err(e): check(false, "cache hit Ok: " + e.message);
			case Ok(r2):
				checkEqInt(r2.executedOps, 0, "cache hit executedOps == 0");
				checkEqInt(cache.hits, 1, "cache hits == 1");
		}
		switch (TypeVmBridge.evalComptimeFnCached(cache, "this-key-is-too-long", mod, 0, cfg)) {
			case Ok(_): check(false, "cache key too long should fail");
			case Err(e): check(e.code == TYPE_VM_KEY_TOO_LONG, "cache key too long error code");
		}
		switch (TypeVmBridge.evalComptimeFnCached(cache, "k2", mod, 0, cfg)) {
			case Ok(_): check(false, "cache exceeded should fail");
			case Err(e): check(e.code == TYPE_VM_CACHE_EXCEEDED, "cache exceeded error code");
		}

		// 11. End-to-end BirToBbc -> BbcReader -> VmLower -> VmExec via bridge
		var pureProg = makeMinimalBirProg(makeIntExpr(42), 0);
		var runTypeFn = [{ name: "test.Mod.run", isExported: true, paramCount: 0, irCanonical: "test.Mod.run()->Int" }];
		switch (BirToBbc.emit(pureProg, { typeFns: runTypeFn })) {
			case Err(e): check(false, "BirToBbc pure emit: " + e.message);
			case Ok(res):
				switch (TypeVmBridge.evalBbcComptimeFnToLiteral(res.bytes, 0)) {
					case Err(e2): check(false, "evalBbcComptimeFnToLiteral pure: " + e2.message);
					case Ok(er):
						checkEqInt(er.liveObjectsAfterCleanup, 0, "bbc e2e liveObjects == 0");
						switch (er.literal) {
							case CLInt(n): checkEqInt(n, 42, "bbc e2e literal == 42");
							case CLUnit | CLBool(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
								check(false, "bbc e2e expected CLInt(42)");
						}
				}
		}

		// 11b. Negative: fnIdx not listed in META.typeFns is rejected
		switch (BirToBbc.emit(pureProg)) {
			case Err(e): check(false, "BirToBbc unlisted emit: " + e.message);
			case Ok(res):
				switch (TypeVmBridge.evalBbcComptimeFnToLiteral(res.bytes, 0)) {
					case Ok(_): check(false, "unlisted fnIdx must be rejected");
					case Err(e2): check(e2.code == TYPE_VM_FORBIDDEN_CAP, "unlisted fnIdx returns TYPE_VM_FORBIDDEN_CAP");
				}
		}

		// 12. Runtime .bbc refuses to execute META.typeFns (trusted & untrusted)
		var tf = [{ name: "PickFields", isExported: true, paramCount: 2, irCanonical: "PickFields(T,K)->R" }];
		switch (BirToBbc.emit(pureProg, { typeFns: tf })) {
			case Err(e): check(false, "BirToBbc typeFns emit: " + e.message);
			case Ok(res):
				switch (TypeVmBridge.checkRuntimeRefusesTypeFns(res.bytes, false)) {
					case Ok(ok): check(ok, "runtime trusted refuses META.typeFns");
					case Err(e2): check(false, "runtime trusted check failed: " + e2.message);
				}
		}
		switch (BirToBbc.emit(pureProg, { typeFns: tf, untrustedPlugin: true })) {
			case Err(e): check(false, "BirToBbc untrusted typeFns emit: " + e.message);
			case Ok(res):
				switch (TypeVmBridge.checkRuntimeRefusesTypeFns(res.bytes, true)) {
					case Ok(ok): check(ok, "runtime untrusted strips and refuses META.typeFns");
					case Err(e2): check(false, "runtime untrusted check failed: " + e2.message);
				}
		}
	}

	static function testNegativesAndIsolation():Void {
		// 13. Fuel exhaustion
		var fuelCfg:TypeVmConfig = {
			maxRecursionDepth: 64,
			maxFuel: 3,
			maxCacheEntries: 16,
			maxKeyLength: 64
		};
		var fnFuel = mkFn(0, "fuelFn", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_BINOP, BbcWriter.OP_CONST_I32, BbcWriter.OP_BINOP, BbcWriter.OP_RETURN_EXPR],
			[1, 2, BbcWriter.BINOP_ADD, 3, BbcWriter.BINOP_ADD, 0],
			[0, 0, 0, 0, 0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("m", [fnFuel]), 0, fuelCfg)) {
			case Ok(_): check(false, "fuel exhaustion should fail");
			case Err(e): check(e.code == TYPE_VM_FUEL_EXCEEDED, "fuel exhaustion returns TYPE_VM_FUEL_EXCEEDED");
		}

		// 14. Recursion depth > 64 traps cleanly
		var fnRec = mkFn(1, "deep", 1, 1,
			[
				BbcWriter.OP_LOCAL_GET,
				BbcWriter.OP_CONST_I32,
				BbcWriter.OP_BINOP,
				BbcWriter.OP_IF_EXPR,
				BbcWriter.OP_CONST_I32,
				BbcWriter.OP_RETURN_EXPR,
				BbcWriter.OP_LOCAL_GET,
				BbcWriter.OP_CONST_I32,
				BbcWriter.OP_BINOP,
				BbcWriter.OP_CONST_I32,
				BbcWriter.OP_CALL,
				BbcWriter.OP_RETURN_EXPR
			],
			[0, 0, BbcWriter.BINOP_LE, BbcWriter.IF_BRANCH_FALSE, 0, 0, 0, 1, BbcWriter.BINOP_SUB, 1, BbcWriter.CALL_DIRECT, 0],
			[0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 1, 0]);
		var fnRecMain = mkFn(0, "main", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_CALL, BbcWriter.OP_RETURN_EXPR],
			[70, 1, BbcWriter.CALL_DIRECT, 0],
			[0, 0, 1, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("deep", [fnRecMain, fnRec]), 0)) {
			case Ok(_): check(false, "depth > 64 should fail");
			case Err(e): check(e.code == TYPE_VM_DEPTH_EXCEEDED, "depth > 64 returns TYPE_VM_DEPTH_EXCEEDED");
		}

		// 15. Forbidden host call rejected
		var fnHost = mkFn(0, "hostFn", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CALL, BbcWriter.OP_RETURN_EXPR],
			[0, BbcWriter.CALL_HOST, 0],
			[0, 0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("h", [fnHost]), 0)) {
			case Ok(_): check(false, "host call should fail");
			case Err(e): check(e.code == TYPE_VM_FORBIDDEN_CAP, "host call returns TYPE_VM_FORBIDDEN_CAP");
		}

		// 16. Panic converted to COMPILE_ERROR with zero leaks
		var fnPanic = mkFn(0, "panicFn", 0, 0,
			[BbcWriter.OP_CONST_STRING, BbcWriter.OP_PANIC],
			[0, 0], [0, 0], [mkStrConst("boom")]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("p", [fnPanic]), 0)) {
			case Ok(_): check(false, "panic should fail");
			case Err(e): check(e.code == COMPILE_ERROR, "panic returns COMPILE_ERROR");
		}

		// 17. Isolation: valid call succeeds immediately after panic
		var fnOk = mkFn(0, "okFn", 0, 0, [BbcWriter.OP_CONST_I32, BbcWriter.OP_RETURN_EXPR], [9, 0], [0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("ok", [fnOk]), 0)) {
			case Err(e): check(false, "isolated call after panic: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "isolated call liveObjects == 0");
				switch (r.literal) {
					case CLInt(n): checkEqInt(n, 9, "isolated call returns 9");
					case CLUnit | CLBool(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "isolated call expected CLInt(9)");
				}
		}

		// 18. Non-literalizable closure return rejected
		var fnClos = mkFn(0, "closFn", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_LAMBDA, BbcWriter.OP_RETURN_EXPR],
			[1, BbcWriter.LAMBDA_CLOSURE, 0],
			[0, 0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("cl", [fnClos]), 0)) {
			case Ok(_): check(false, "closure return should fail");
			case Err(e): check(e.code == TYPE_VM_FORBIDDEN_CAP, "closure return returns TYPE_VM_FORBIDDEN_CAP");
		}

		// 19. Non-literalizable dyn_box return rejected
		var fnDyn = mkFn(0, "dynFn", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_CONST_I32, BbcWriter.OP_DYN_BOX, BbcWriter.OP_RETURN_EXPR],
			[5, 2, 1, 0],
			[0, 0, 0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("dy", [fnDyn]), 0)) {
			case Ok(_): check(false, "dyn_box return should fail");
			case Err(e): check(e.code == TYPE_VM_FORBIDDEN_CAP, "dyn_box return returns TYPE_VM_FORBIDDEN_CAP");
		}

		// 20. Non-literalizable map return rejected
		var fnMap = mkFn(0, "mapFn", 0, 0,
			[BbcWriter.OP_MAP_NEW, BbcWriter.OP_RETURN_EXPR],
			[0, 0], [0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("mp", [fnMap]), 0)) {
			case Ok(_): check(false, "map return should fail");
			case Err(e): check(e.code == TYPE_VM_FORBIDDEN_CAP, "map return returns TYPE_VM_FORBIDDEN_CAP");
		}

		// 21. .bbc carrying CAP_PURE_HOST / CAP_EXTERN / CAP_WRITES rejected
		var caps = [BbcWriter.CAP_PURE_HOST, BbcWriter.CAP_EXTERN, BbcWriter.CAP_WRITES];
		var capNames = ["CAP_PURE_HOST", "CAP_EXTERN", "CAP_WRITES"];
		var ci = 0;
		while (ci < caps.length) {
			var capProg = makeMinimalBirProg(makeIntExpr(1), caps[ci]);
			switch (BirToBbc.emit(capProg)) {
				case Err(e): check(false, "BirToBbc cap emit " + capNames[ci] + ": " + e.message);
				case Ok(res):
					switch (TypeVmBridge.evalBbcComptimeFnToLiteral(res.bytes, 0)) {
						case Ok(_): check(false, capNames[ci] + " should be rejected");
						case Err(e2): check(e2.code == TYPE_VM_FORBIDDEN_CAP, capNames[ci] + " returns TYPE_VM_FORBIDDEN_CAP");
					}
			}
			ci = ci + 1;
		}

		// 22. Invalid config & unknown function index
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("ok", [fnOk]), 0, {
			maxRecursionDepth: 64,
			maxFuel: 0,
			maxCacheEntries: 16,
			maxKeyLength: 64
		})) {
			case Ok(_): check(false, "maxFuel=0 should fail");
			case Err(e): check(e.code == TYPE_VM_FUEL_EXCEEDED, "maxFuel=0 returns TYPE_VM_FUEL_EXCEEDED");
		}
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("ok", [fnOk]), 99)) {
			case Ok(_): check(false, "unknown fnIdx should fail");
			case Err(e): check(e.code == TYPE_VM_UNKNOWN_SYMBOL, "unknown fnIdx returns TYPE_VM_UNKNOWN_SYMBOL");
		}
	}

	static function testScalarPrecisionAndUtf8():Void {
		// 23. CLInt64 precision round-trip
		var expI64Lo = 0x12345678;
		var expI64Hi = 0x7FEDCBA9;
		var fnI64 = mkFn(0, "i64Fn", 0, 0,
			[BbcWriter.OP_CONST_I64, BbcWriter.OP_RETURN_EXPR],
			[expI64Lo, 0], [expI64Hi, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("s", [fnI64]), 0)) {
			case Err(e): check(false, "i64 Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "i64 liveObjects == 0");
				switch (r.literal) {
					case CLInt64(lo, hi):
						checkEqInt(lo, expI64Lo, "i64 lo matches");
						checkEqInt(hi, expI64Hi, "i64 hi matches");
					case CLUnit | CLBool(_) | CLInt(_) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "i64 expected CLInt64");
				}
		}

		// 24. CLUInt64 decode precision (direct decodeSlotToLiteral since VmExec has no OP_CONST_U64)
		var memCfgRes = VmMemory.validateConfig(VmMemory.defaultConfig());
		switch (memCfgRes) {
			case Err(me): check(false, "u64 memCfg: " + me.message);
			case Ok(memCfg):
				var mem = new VmPagedMemory(memCfg);
				var heap = new VmSlabHeap(mem);
				var u64Slot:VmSavedSlot = {
					tag: VmMemory.TAG_U64,
					lo: -1,
					hi: 0x0FFFFFFF,
					f64: 0.0
				};
				var budget = [4096];
				switch (TypeVmBridge.decodeSlotToLiteral(u64Slot, heap, null, 0, 64, budget)) {
					case Err(e): check(false, "u64 decode Ok: " + e.message);
					case Ok(lit):
						switch (lit) {
							case CLUInt64(lo, hi):
								checkEqInt(lo, -1, "u64 lo matches");
								checkEqInt(hi, 0x0FFFFFFF, "u64 hi matches");
							case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
								check(false, "u64 expected CLUInt64");
						}
				}
		}

		// 25. CLFloat32 bit-exact round-trip
		var f32Expected = 3.5;
		var f32Bits = FPHelper.floatToI32(f32Expected);
		var fnF32 = mkFn(0, "f32Fn", 0, 0,
			[BbcWriter.OP_CONST_F32, BbcWriter.OP_RETURN_EXPR],
			[f32Bits, 0], [0, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("s", [fnF32]), 0)) {
			case Err(e): check(false, "f32 Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "f32 liveObjects == 0");
				switch (r.literal) {
					case CLFloat32(bits):
						checkEqInt(bits, f32Bits, "f32 bits exact match");
						check(FPHelper.i32ToFloat(bits) == f32Expected, "f32 value round-trip");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "f32 expected CLFloat32");
				}
		}

		// 26. CLFloat64 precision round-trip
		var f64Expected = 3.141592653589793;
		var f64I64 = FPHelper.doubleToI64(f64Expected);
		var fnF64 = mkFn(0, "f64Fn", 0, 0,
			[BbcWriter.OP_CONST_F64, BbcWriter.OP_RETURN_EXPR],
			[f64I64.low, 0], [f64I64.high, 0]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("s", [fnF64]), 0)) {
			case Err(e): check(false, "f64 Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "f64 liveObjects == 0");
				switch (r.literal) {
					case CLFloat64(v):
						var got = FPHelper.doubleToI64(v);
						checkEqInt(got.low, f64I64.low, "f64 low bits match");
						checkEqInt(got.high, f64I64.high, "f64 high bits match");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "f64 expected CLFloat64");
				}
		}

		// 27. CLBytes binary round-trip including zero and high bytes
		var rawBytes = Bytes.alloc(5);
		rawBytes.set(0, 0x00);
		rawBytes.set(1, 0x7F);
		rawBytes.set(2, 0x80);
		rawBytes.set(3, 0xFE);
		rawBytes.set(4, 0xFF);
		var bytesConst:BbcBodyConst = {
			kind: BbcWriter.CONST_BYTES,
			data: rawBytes
		};
		var fnBytes = mkFn(0, "bytesFn", 0, 0,
			[BbcWriter.OP_CONST_BYTES, BbcWriter.OP_RETURN_EXPR],
			[0, 0], [0, 0], [bytesConst]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("s", [fnBytes]), 0)) {
			case Err(e): check(false, "bytes Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "bytes liveObjects == 0");
				switch (r.literal) {
					case CLBytes(b):
						checkEqInt(b.length, 5, "bytes length == 5");
						checkEqInt(b.get(0), 0x00, "bytes[0] == 0x00");
						checkEqInt(b.get(1), 0x7F, "bytes[1] == 0x7F");
						checkEqInt(b.get(2), 0x80, "bytes[2] == 0x80");
						checkEqInt(b.get(3), 0xFE, "bytes[3] == 0xFE");
						checkEqInt(b.get(4), 0xFF, "bytes[4] == 0xFF");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "bytes expected CLBytes");
				}
		}

		// 28. Multi-byte UTF-8 CLString round-trip (CJK + Emoji)
		var utf8Str = "你好世界-🦀";
		var utf8Bytes = Bytes.ofString(utf8Str);
		var fnUtf8 = mkFn(0, "utf8Fn", 0, 0,
			[BbcWriter.OP_CONST_STRING, BbcWriter.OP_RETURN_EXPR],
			[0, 0], [0, 0], [mkStrConst(utf8Str)]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("s", [fnUtf8]), 0)) {
			case Err(e): check(false, "utf8 Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "utf8 liveObjects == 0");
				switch (r.literal) {
					case CLString(s):
						var gotBytes = Bytes.ofString(s);
						checkEqStr(s, utf8Str, "utf8 string matches");
						checkEqInt(gotBytes.length, utf8Bytes.length, "utf8 byte length matches");
						var bi = 0;
						var allMatch = true;
						while (bi < utf8Bytes.length) {
							if (gotBytes.get(bi) != utf8Bytes.get(bi)) {
								allMatch = false;
							}
							bi = bi + 1;
						}
						check(allMatch, "utf8 raw bytes exact match");
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
						check(false, "utf8 expected CLString");
				}
		}
	}

	static function testBoxedOptionAndDecodeLimits():Void {
		// 29. Heap-boxed Option.Some("hello")
		var fnOptStr = mkFn(0, "optStrFn", 0, 0,
			[BbcWriter.OP_CONST_STRING, BbcWriter.OP_OPTION_SOME, BbcWriter.OP_RETURN_EXPR],
			[0, 0, 0], [0, 0, 0], [mkStrConst("hello")]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("o", [fnOptStr]), 0)) {
			case Err(e): check(false, "boxed Option.Some(str) Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "boxed Option.Some(str) liveObjects == 0");
				switch (r.literal) {
					case CLVariant(tag, args):
						checkEqInt(tag, VmExecErr.VARIANT_OPTION_SOME, "boxed Option.Some(str) tag == 1");
						checkEqInt(args.length, 1, "boxed Option.Some(str) arg count == 1");
						switch (args[0]) {
							case CLString(s): checkEqStr(s, "hello", "boxed Option.Some(str) payload == hello");
							case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
								check(false, "boxed Option.Some(str) payload expected CLString");
						}
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_):
						check(false, "boxed Option.Some(str) expected CLVariant");
				}
		}

		// 30. Heap-boxed Option.Some({ a: 11 })
		var fnOptRec = mkFn(0, "optRecFn", 0, 0,
			[BbcWriter.OP_CONST_I32, BbcWriter.OP_RECORD_NEW, BbcWriter.OP_OPTION_SOME, BbcWriter.OP_RETURN_EXPR],
			[11, 1, 0, 0], [0, 0, 0, 0], [], [[0]], ["a"]);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("o", [fnOptRec]), 0)) {
			case Err(e): check(false, "boxed Option.Some(record) Ok: " + e.message);
			case Ok(r):
				checkEqInt(r.liveObjectsAfterCleanup, 0, "boxed Option.Some(record) liveObjects == 0");
				switch (r.literal) {
					case CLVariant(tag, args):
						checkEqInt(tag, VmExecErr.VARIANT_OPTION_SOME, "boxed Option.Some(record) tag == 1");
						checkEqInt(args.length, 1, "boxed Option.Some(record) arg count == 1");
						switch (args[0]) {
							case CLRecord(fields):
								checkEqInt(fields.length, 1, "boxed Option.Some(record) field count == 1");
								checkEqStr(fields[0].name, "a", "boxed Option.Some(record) field name == a");
							case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLTuple(_) | CLVariant(_, _):
								check(false, "boxed Option.Some(record) payload expected CLRecord");
						}
					case CLUnit | CLBool(_) | CLInt(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_):
						check(false, "boxed Option.Some(record) expected CLVariant");
				}
		}

		// 31. decodeSlotToLiteral nesting depth > maxRecursionDepth (with zero leaks)
		var depthMemCfgRes = VmMemory.validateConfig(VmMemory.defaultConfig());
		switch (depthMemCfgRes) {
			case Err(me): check(false, "depth memCfg: " + me.message);
			case Ok(depthMemCfg):
				var depthMem = new VmPagedMemory(depthMemCfg);
				var depthHeap = new VmSlabHeap(depthMem);
				var innerRef = switch (depthHeap.alloc(VmSlabHeap.OBJ_ARRAY, 32, 0, 1)) {
					case Err(he): check(false, "inner alloc: " + he.message); -1;
					case Ok(r): r;
				};
				var midRef = switch (depthHeap.alloc(VmSlabHeap.OBJ_ARRAY, 32, 0, 1)) {
					case Err(he): check(false, "mid alloc: " + he.message); -1;
					case Ok(r): r;
				};
				var outerRef = switch (depthHeap.alloc(VmSlabHeap.OBJ_ARRAY, 32, 0, 1)) {
					case Err(he): check(false, "outer alloc: " + he.message); -1;
					case Ok(r): r;
				};
				if (innerRef != -1 && midRef != -1 && outerRef != -1) {
					// Array layout: count*4 (hash/idx) + META_BYTES (4+4=8) + count*20 (VmSavedSlot)
					depthHeap.writePayloadI32LE(innerRef, 12, VmMemory.TAG_I32);
					depthHeap.writePayloadI32LE(innerRef, 16, 1);
					depthHeap.writePayloadI32LE(midRef, 12, VmMemory.TAG_HEAP_REF);
					depthHeap.writePayloadI32LE(midRef, 16, innerRef);
					depthHeap.writePayloadI32LE(outerRef, 12, VmMemory.TAG_HEAP_REF);
					depthHeap.writePayloadI32LE(outerRef, 16, midRef);
					var outerSlot:VmSavedSlot = {
						tag: VmMemory.TAG_HEAP_REF,
						lo: outerRef,
						hi: 0,
						f64: 0.0
					};
					var depthBudget = [4096];
					switch (TypeVmBridge.decodeSlotToLiteral(outerSlot, depthHeap, null, 0, 2, depthBudget)) {
						case Ok(_): check(false, "nesting depth > maxRecursionDepth should fail");
						case Err(e):
							check(e.code == TYPE_VM_DEPTH_EXCEEDED, "nesting depth > maxRecursionDepth returns TYPE_VM_DEPTH_EXCEEDED");
					}
					depthHeap.free(outerRef);
					depthHeap.free(midRef);
					depthHeap.free(innerRef);
					checkEqInt(depthHeap.getStats().liveObjects, 0, "nesting depth test liveObjects == 0");
				}
		}

		// 32. decodeSlotToLiteral node count > MAX_LITERAL_NODES (4096) via DAG of shared arrays
		// 13 levels of [x, x] => 2^13 = 8192 leaf visits (> 4096) with nesting depth 13 <= 64
		var dagOps:Array<Int> = [BbcWriter.OP_CONST_I32, BbcWriter.OP_LOCAL_SET];
		var dagA0:Array<Int> = [1, 0];
		var dagA1:Array<Int> = [0, 0];
		var lv = 0;
		while (lv < 13) {
			dagOps.push(BbcWriter.OP_LOCAL_GET); dagA0.push(0); dagA1.push(0);
			dagOps.push(BbcWriter.OP_LOCAL_GET); dagA0.push(0); dagA1.push(0);
			dagOps.push(BbcWriter.OP_ARRAY_NEW); dagA0.push(0); dagA1.push(2);
			dagOps.push(BbcWriter.OP_LOCAL_SET); dagA0.push(0); dagA1.push(0);
			lv = lv + 1;
		}
		dagOps.push(BbcWriter.OP_LOCAL_GET); dagA0.push(0); dagA1.push(0);
		dagOps.push(BbcWriter.OP_RETURN_EXPR); dagA0.push(0); dagA1.push(0);
		var fnDag = mkFn(0, "dagFn", 0, 1, dagOps, dagA0, dagA1);
		switch (TypeVmBridge.evalComptimeFnToLiteral(mkMod("d", [fnDag]), 0)) {
			case Ok(_): check(false, "node count > MAX_LITERAL_NODES should fail");
			case Err(e):
				check(e.code == TYPE_VM_INVALID_OP, "node count > MAX_LITERAL_NODES returns TYPE_VM_INVALID_OP");
				check(e.message.indexOf("4096") != -1, "node count error mentions 4096 limit");
				check(e.message.indexOf("leaked") == -1, "node count error reports zero leaks");
		}
	}

	static function testConfigCacheErrorsAndCapWhitelist():Void {
		// 33. validateConfig rejects maxRecursionDepth <= 0, maxCacheEntries <= 0, maxKeyLength <= 0
		switch (TypeVmBridge.validateConfig({ maxRecursionDepth: 0, maxFuel: 100, maxCacheEntries: 16, maxKeyLength: 64 })) {
			case Ok(_): check(false, "maxRecursionDepth=0 should fail");
			case Err(e): check(e.code == TYPE_VM_DEPTH_EXCEEDED, "maxRecursionDepth=0 returns TYPE_VM_DEPTH_EXCEEDED");
		}
		switch (TypeVmBridge.validateConfig({ maxRecursionDepth: -1, maxFuel: 100, maxCacheEntries: 16, maxKeyLength: 64 })) {
			case Ok(_): check(false, "maxRecursionDepth=-1 should fail");
			case Err(e): check(e.code == TYPE_VM_DEPTH_EXCEEDED, "maxRecursionDepth=-1 returns TYPE_VM_DEPTH_EXCEEDED");
		}
		switch (TypeVmBridge.validateConfig({ maxRecursionDepth: 64, maxFuel: 100, maxCacheEntries: 0, maxKeyLength: 64 })) {
			case Ok(_): check(false, "maxCacheEntries=0 should fail");
			case Err(e): check(e.code == TYPE_VM_CACHE_EXCEEDED, "maxCacheEntries=0 returns TYPE_VM_CACHE_EXCEEDED");
		}
		switch (TypeVmBridge.validateConfig({ maxRecursionDepth: 64, maxFuel: 100, maxCacheEntries: -5, maxKeyLength: 64 })) {
			case Ok(_): check(false, "maxCacheEntries=-5 should fail");
			case Err(e): check(e.code == TYPE_VM_CACHE_EXCEEDED, "maxCacheEntries=-5 returns TYPE_VM_CACHE_EXCEEDED");
		}
		switch (TypeVmBridge.validateConfig({ maxRecursionDepth: 64, maxFuel: 100, maxCacheEntries: 16, maxKeyLength: 0 })) {
			case Ok(_): check(false, "maxKeyLength=0 should fail");
			case Err(e): check(e.code == TYPE_VM_KEY_TOO_LONG, "maxKeyLength=0 returns TYPE_VM_KEY_TOO_LONG");
		}
		switch (TypeVmBridge.validateConfig({ maxRecursionDepth: 64, maxFuel: 100, maxCacheEntries: 16, maxKeyLength: -3 })) {
			case Ok(_): check(false, "maxKeyLength=-3 should fail");
			case Err(e): check(e.code == TYPE_VM_KEY_TOO_LONG, "maxKeyLength=-3 returns TYPE_VM_KEY_TOO_LONG");
		}

		// 34. evalComptimeFnCached must NOT write or pollute cache on Err
		var errCfg:TypeVmConfig = {
			maxRecursionDepth: 64,
			maxFuel: 100000,
			maxCacheEntries: 4,
			maxKeyLength: 64
		};
		var errCache = new ComptimeEvalCache(errCfg);
		var fnErr = mkFn(0, "errFn", 0, 0,
			[BbcWriter.OP_CONST_STRING, BbcWriter.OP_PANIC],
			[0, 0], [0, 0], [mkStrConst("fail")]);
		var errMod = mkMod("em", [fnErr]);
		switch (TypeVmBridge.evalComptimeFnCached(errCache, "bad", errMod, 0, errCfg)) {
			case Ok(_): check(false, "cached panic call 1 should fail");
			case Err(e): check(e.code == COMPILE_ERROR, "cached panic call 1 returns COMPILE_ERROR");
		}
		checkEqInt(errCache.count, 0, "cache count stays 0 after Err");
		checkEqInt(errCache.misses, 1, "cache misses == 1 after Err");
		checkEqInt(errCache.hits, 0, "cache hits == 0 after Err");
		switch (TypeVmBridge.evalComptimeFnCached(errCache, "bad", errMod, 0, errCfg)) {
			case Ok(_): check(false, "cached panic call 2 should fail");
			case Err(e): check(e.code == COMPILE_ERROR, "cached panic call 2 returns COMPILE_ERROR");
		}
		checkEqInt(errCache.count, 0, "cache count still 0 after repeated Err");
		checkEqInt(errCache.misses, 2, "cache misses == 2 (re-evaluated on same key)");
		checkEqInt(errCache.hits, 0, "cache hits still 0 after repeated Err");

		// 35. Pure capability whitelist: CAP_SENDABLE | CAP_SEALED allowed; unknown/reserved bits rejected
		var pureMarked = BbcWriter.CAP_SENDABLE | BbcWriter.CAP_SEALED;
		var runTypeFnMarked = [{ name: "test.Mod.run", isExported: true, paramCount: 0, irCanonical: "test.Mod.run()->Int" }];
		switch (BirToBbc.emit(makeMinimalBirProg(makeIntExpr(5), pureMarked), { typeFns: runTypeFnMarked })) {
			case Err(e): check(false, "BirToBbc pure marked emit: " + e.message);
			case Ok(res):
				switch (TypeVmBridge.evalBbcComptimeFnToLiteral(res.bytes, 0)) {
					case Err(e2): check(false, "CAP_SENDABLE|CAP_SEALED should be allowed: " + e2.message);
					case Ok(er):
						checkEqInt(er.liveObjectsAfterCleanup, 0, "pure marked liveObjects == 0");
						switch (er.literal) {
							case CLInt(n): checkEqInt(n, 5, "pure marked literal == 5");
							case CLUnit | CLBool(_) | CLInt64(_, _) | CLUInt64(_, _) | CLFloat32(_) | CLFloat64(_) | CLString(_) | CLBytes(_) | CLOptionNone | CLOptionSome(_) | CLArray(_) | CLRecord(_) | CLTuple(_) | CLVariant(_, _):
								check(false, "pure marked expected CLInt(5)");
						}
				}
		}
		var unknownCaps = [0x0020, BbcWriter.CAP_SENDABLE | 0x0020];
		var unknownCapNames = ["0x0020", "CAP_SENDABLE|0x0020"];
		var ui = 0;
		while (ui < unknownCaps.length) {
			switch (BirToBbc.emit(makeMinimalBirProg(makeIntExpr(1), unknownCaps[ui]))) {
				case Err(e): check(false, "BirToBbc unknown cap emit " + unknownCapNames[ui] + ": " + e.message);
				case Ok(res):
					switch (TypeVmBridge.evalBbcComptimeFnToLiteral(res.bytes, 0)) {
						case Ok(_): check(false, unknownCapNames[ui] + " should be rejected");
						case Err(e2): check(e2.code == TYPE_VM_FORBIDDEN_CAP, unknownCapNames[ui] + " returns TYPE_VM_FORBIDDEN_CAP");
					}
			}
			ui = ui + 1;
		}
		// BirToBbc.sanitizeCapFlags masks to 0x003F, so verify high reserved bit 0x8000 directly via validatePureComptimeCapabilities
		switch (BirToBbc.emit(makeMinimalBirProg(makeIntExpr(1), 0))) {
			case Err(e): check(false, "BirToBbc emit for 0x8000 test: " + e.message);
			case Ok(res):
				switch (BbcReader.decodeWithOptions(res.bytes, BbcReader.defaultLoadOptions())) {
					case Err(de): check(false, "BbcReader decode for 0x8000 test: " + de.message);
					case Ok(dm):
						dm.metaDecls[0].capFlags = 0x8000;
						switch (TypeVmBridge.validatePureComptimeCapabilities(dm)) {
							case Ok(_): check(false, "0x8000 should be rejected");
							case Err(e2): check(e2.code == TYPE_VM_FORBIDDEN_CAP, "0x8000 returns TYPE_VM_FORBIDDEN_CAP");
						}
				}
		}

		// 36. Invalid aggKind inside OBJ_RECORD rejected
		var memCfgRes = VmMemory.validateConfig(VmMemory.defaultConfig());
		switch (memCfgRes) {
			case Err(me): check(false, "aggKind memCfg: " + me.message);
			case Ok(memCfg):
				var mem = new VmPagedMemory(memCfg);
				var heap = new VmSlabHeap(mem);
				switch (heap.alloc(VmSlabHeap.OBJ_RECORD, 8, 0)) {
					case Err(he): check(false, "aggKind alloc: " + he.message);
					case Ok(recRef):
						heap.writePayloadI32LE(recRef, 0, 0);
						heap.writePayloadI32LE(recRef, 4, 99);
						var recSlot:VmSavedSlot = {
							tag: VmMemory.TAG_HEAP_REF,
							lo: recRef,
							hi: 0,
							f64: 0.0
						};
						var b2 = [4096];
						switch (TypeVmBridge.decodeSlotToLiteral(recSlot, heap, null, 0, 64, b2)) {
							case Ok(_): check(false, "invalid aggKind 99 should fail");
							case Err(e): check(e.code == TYPE_VM_INVALID_OP, "invalid aggKind 99 returns TYPE_VM_INVALID_OP");
						}
						heap.free(recRef);
						checkEqInt(heap.getStats().liveObjects, 0, "aggKind test liveObjects == 0");
				}
		}
	}

	static function testTrapErrorPreservationAndLiteralToTypeVal():Void {
		// 37. Trap error preservation when leakOnErr != 0
		var panicErr = TypeVmBridge.formatTrapError({ code: VM_EXEC_PANIC, message: "boom", fnIdx: 0, pc: 1, opcode: BbcWriter.OP_PANIC }, 2);
		check(panicErr.code == COMPILE_ERROR, "trap leak preserves COMPILE_ERROR code");
		check(panicErr.message.indexOf("VM_EXEC_PANIC") != -1, "trap leak preserves original error code name");
		check(panicErr.message.indexOf("boom") != -1, "trap leak preserves original panic message");
		check(panicErr.message.indexOf("leaked 2 L2 objects") != -1, "trap leak appends leak count");

		var fuelErr = TypeVmBridge.formatTrapError({ code: VM_EXEC_FUEL_EXHAUSTED, message: "out of fuel", fnIdx: 0, pc: 2, opcode: BbcWriter.OP_BINOP }, 1);
		check(fuelErr.code == TYPE_VM_FUEL_EXCEEDED, "trap leak preserves TYPE_VM_FUEL_EXCEEDED code");
		check(fuelErr.message.indexOf("out of fuel") != -1, "trap leak preserves fuel message");
		check(fuelErr.message.indexOf("leaked 1 L2 objects") != -1, "trap leak appends 1 leak count");

		var cleanErr = TypeVmBridge.formatTrapError({ code: VM_EXEC_HOST_UNMAPPED, message: "denied", fnIdx: 0, pc: 1, opcode: BbcWriter.OP_CALL }, 0);
		check(cleanErr.code == TYPE_VM_FORBIDDEN_CAP, "clean trap preserves TYPE_VM_FORBIDDEN_CAP code");
		check(cleanErr.message.indexOf("denied") != -1, "clean trap preserves message");
		check(cleanErr.message.indexOf("leaked") == -1, "clean trap omits leak suffix");

		// 38. literalToTypeVal covers numeric and composite comptime literals
		switch (TypeVmBridge.literalToTypeVal(CLInt64(1, 0))) {
			case Ok(TVPrim(n)): checkEqStr(n, "Int64", "CLInt64 -> TVPrim(Int64)");
			case Ok(_) | Err(_): check(false, "CLInt64 expected TVPrim(Int64)");
		}
		switch (TypeVmBridge.literalToTypeVal(CLUInt64(1, 0))) {
			case Ok(TVPrim(n)): checkEqStr(n, "UInt64", "CLUInt64 -> TVPrim(UInt64)");
			case Ok(_) | Err(_): check(false, "CLUInt64 expected TVPrim(UInt64)");
		}
		switch (TypeVmBridge.literalToTypeVal(CLFloat32(0))) {
			case Ok(TVPrim(n)): checkEqStr(n, "Float32", "CLFloat32 -> TVPrim(Float32)");
			case Ok(_) | Err(_): check(false, "CLFloat32 expected TVPrim(Float32)");
		}
		switch (TypeVmBridge.literalToTypeVal(CLFloat64(1.5))) {
			case Ok(TVPrim(n)): checkEqStr(n, "Float64", "CLFloat64 -> TVPrim(Float64)");
			case Ok(_) | Err(_): check(false, "CLFloat64 expected TVPrim(Float64)");
		}
		switch (TypeVmBridge.literalToTypeVal(CLBytes(Bytes.alloc(2)))) {
			case Ok(TVPrim(n)): checkEqStr(n, "Bytes", "CLBytes -> TVPrim(Bytes)");
			case Ok(_) | Err(_): check(false, "CLBytes expected TVPrim(Bytes)");
		}
		switch (TypeVmBridge.literalToTypeVal(CLOptionNone)) {
			case Ok(TVNamed(n)): checkEqStr(n, "Option<Never>", "CLOptionNone -> Option<Never>");
			case Ok(_) | Err(_): check(false, "CLOptionNone expected TVNamed");
		}
		switch (TypeVmBridge.literalToTypeVal(CLOptionSome(CLInt(7)))) {
			case Ok(TVNamed(n)): checkEqStr(n, "Option<7>", "CLOptionSome(7) -> Option<7>");
			case Ok(_) | Err(_): check(false, "CLOptionSome expected TVNamed");
		}
		switch (TypeVmBridge.literalToTypeVal(CLArray([]))) {
			case Ok(TVNamed(n)): checkEqStr(n, "Array<Never>", "empty CLArray -> Array<Never>");
			case Ok(_) | Err(_): check(false, "empty CLArray expected TVNamed");
		}
		switch (TypeVmBridge.literalToTypeVal(CLArray([CLInt(1), CLInt(1)]))) {
			case Ok(TVNamed(n)): checkEqStr(n, "Array<1>", "homogeneous CLArray -> Array<1>");
			case Ok(_) | Err(_): check(false, "homogeneous CLArray expected TVNamed");
		}
		switch (TypeVmBridge.literalToTypeVal(CLArray([CLInt(1), CLBool(true)]))) {
			case Ok(TVNamed(n)): checkEqStr(n, "Array<1 | true>", "heterogeneous CLArray -> Array<1 | true>");
			case Ok(_) | Err(_): check(false, "heterogeneous CLArray expected TVNamed");
		}
		switch (TypeVmBridge.literalToTypeVal(CLTuple([CLInt(9), CLString("ok")]))) {
			case Ok(TVTuple(items)):
				checkEqInt(items.length, 2, "CLTuple -> TVTuple len 2");
				switch (items[0]) {
					case TVLitInt(n): checkEqInt(n, 9, "CLTuple elem 0");
					case _: check(false, "CLTuple elem 0 expected TVLitInt");
				}
				switch (items[1]) {
					case TVLitStr(s): checkEqStr(s, "ok", "CLTuple elem 1");
					case _: check(false, "CLTuple elem 1 expected TVLitStr");
				}
			case Ok(_) | Err(_): check(false, "CLTuple expected TVTuple");
		}
		switch (TypeVmBridge.literalToTypeVal(CLVariant(3, [CLInt(5)]))) {
			case Ok(TVNamed(n)): checkEqStr(n, "Variant#3(5)", "CLVariant(3, [5]) -> Variant#3(5)");
			case Ok(_) | Err(_): check(false, "CLVariant expected TVNamed");
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testPositiveLiterals();
		testPositiveCompositesAndRecursion();
		testCacheAndEndToEndBbc();
		testNegativesAndIsolation();
		testScalarPrecisionAndUtf8();
		testBoxedOptionAndDecodeLimits();
		testConfigCacheErrorsAndCapWhitelist();
		testTrapErrorPreservationAndLiteralToTypeVal();
		Console.log("TypeVmBridgeTest: " + passed + "/" + (passed + failed) + " passed (" + failed + " failed)");
	}

	@:test("TypeVmBridgeTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "TypeVmBridgeTest failures");
		Test.ok(passed > 0, "TypeVmBridgeTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

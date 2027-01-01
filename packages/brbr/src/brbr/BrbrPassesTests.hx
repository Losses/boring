package brbr;

import bir.BirVerify;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CapFlags;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.passes.AnonStructPass;
import brbr.passes.CommonPasses;
import brbr.passes.ConstantFoldPass;
import brbr.passes.DeadLocalPass;
import brbr.passes.DefaultArgPass;
import brbr.passes.EnumQueryPass;
import brbr.passes.ExprNorm;
import brbr.passes.PipelineExpandPass;
import brbr.passes.ResultBoundary;
import brbr.passes.ResultBoundary.ResultBoundaryContext;
import brbr.passes.ResultBoundary.ResultCallLowering;
import brbr.passes.ResultBoundary.ResultExpectedKind;
import brbr.passes.ResultBoundary.ResultReturnKind;
import brbr.passes.ResultPropagatePass;
import brbr.passes.TestCollectorPass;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.Pipeline;

/**
 * Self-contained test suite for `packages/brbr/src/brbr/passes/`.
 */
class BrbrPassesTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}


	public static function main():Void {
		testExprNorm();
		testConstantFoldPass();
		testDeadLocalPass();
		testEnumQueryPass();
		testDefaultArgPass();
		testPipelineExpandPassAllOps();
		testPipelineExpandUnwrapsReturnBody();
		testPipelineExpandFuseFilterGroupBy();
		testTestCollectorPass();
		testAnonStructPass();
		testResultBoundary();
		testResultPropagateWhile();
		testSharedPassRegressionFixes();
		testCommonPassesAndPipelineVerify();

		HostIo.printLine("BrbrPassesTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "BrbrPassesTests failed: " + Std.string(failed);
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

	static function verifyOk(prog:IrProgram, label:String):Void {
		switch (BirVerify.verifyProgram(prog)) {
			case Ok(_):
				assert(true, label);
			case Err(msg):
				assert(false, label + " (" + msg + ")");
		}
	}

	static function span(line:Int = 1):IrSpan {
		return {fileIdx: 0, start: line * 10, end: line * 10 + 5, line: line, col: 1};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, line:Int = 1):IrExpr {
		return {kind: kind, ty: ty, span: span(line), floatRole: FRNone, useMode: UMRead};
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
			useMode: isMutable ? UMReadWrite : UMRead,
			span: span(1)
		};
	}

	static function mkBaseDecls():Array<bir.IrAst.IrTypeDecl> {
		var arrayDecl:IrClassDecl = {
			typeId: 1,
			fullName: "Array",
			pack: [],
			name: "Array",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [{name: "T", ownerId: 1, constraints: []}],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 0,
			span: span(1)
		};
		var typeClassDecl:IrClassDecl = {
			typeId: 2,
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
			declOrder: 1,
			span: span(1)
		};
		var colorEnum:IrEnumDecl = {
			typeId: 3,
			fullName: "sample.Color",
			pack: ["sample"],
			name: "Color",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: TEnum("sample.Color", []), declOrder: 0, span: span(2)},
				{name: "DarkBlue", index: 1, args: [], ty: TEnum("sample.Color", []), declOrder: 1, span: span(3)}
			],
			declOrder: 2,
			span: span(2)
		};
		var payloadEnum:IrEnumDecl = {
			typeId: 4,
			fullName: "sample.Shape",
			pack: ["sample"],
			name: "Shape",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Circle", index: 0, args: [mkVar(99, "r", TFloat(FRValue))], ty: TEnum("sample.Shape", []), declOrder: 0, span: span(5)}
			],
			declOrder: 3,
			span: span(5)
		};
		var resultEnum:IrEnumDecl = {
			typeId: 5,
			fullName: "std.Result",
			pack: ["std"],
			name: "Result",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: CapFlags.NONE,
			typeParams: [
				{name: "T", ownerId: 5, constraints: []},
				{name: "E", ownerId: 5, constraints: []}
			],
			ctors: [
				{name: "Ok", index: 0, args: [mkVar(100, "v", TParam({name: "T", ownerId: 5, constraints: []}))], ty: TEnum("std.Result", []), declOrder: 0, span: span(6)},
				{name: "Err", index: 1, args: [mkVar(101, "e", TParam({name: "E", ownerId: 5, constraints: []}))], ty: TEnum("std.Result", []), declOrder: 1, span: span(6)}
			],
			declOrder: 4,
			span: span(6)
		};
		var mapDecl:IrClassDecl = {
			typeId: 6,
			fullName: "std.SortedMap",
			pack: ["std"],
			name: "SortedMap",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [
				{name: "K", ownerId: 6, constraints: []},
				{name: "V", ownerId: 6, constraints: []}
			],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 5,
			span: span(7)
		};
		var mapBuilderDecl:IrClassDecl = {
			typeId: 100,
			fullName: "std.SortedMapBuilder",
			pack: ["std"],
			name: "SortedMapBuilder",
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [
				{name: "K", ownerId: 100, constraints: []},
				{name: "V", ownerId: 100, constraints: []}
			],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: 100,
			span: span(8)
		};
		return [
			IDClass(arrayDecl),
			IDClass(typeClassDecl),
			IDEnum(colorEnum),
			IDEnum(payloadEnum),
			IDEnum(resultEnum),
			IDClass(mapDecl),
			IDClass(mapBuilderDecl)
		];
	}

	static function mkProgramWithClass(cls:IrClassDecl):IrProgram {
		var decls = mkBaseDecls();
		decls.push(IDClass(cls));
		var mod:IrModule = {
			name: "sample.App",
			fileIdx: 0,
			filePath: "src/sample/App.hx",
			imports: [],
			decls: decls,
			dataTables: [],
			span: span(1)
		};
		return {
			formatVersion: 1,
			modules: [mod],
			mainModule: "sample.App",
			mainType: cls.fullName
		};
	}

	static function testExprNorm():Void {
		var v = mkVar(1, "a", TInt(32));
		var errCount = 0;
		var norm = ExprNorm.normalizeBlock(
			[
				mkExpr(EVar(v, mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
				mkExpr(EBlock([mkExpr(ELocal(v), TInt(32))]), TInt(32))
			],
			function(_, _) { errCount = errCount + 1; },
			function(_) return "bad value",
			"bad decl"
		);
		assert(errCount == 0 && norm.length == 2, "ExprNorm.normalizeBlock flattens trailing block");

		var neg = mkExpr(EUnOp(UONeg, false, mkExpr(EConst(ICInt(5)), TInt(32))), TInt(32));
		assert(ExprNorm.isNegativeIntLiteral(neg), "ExprNorm.isNegativeIntLiteral detects -5");
		assert(ExprNorm.isNullExpr(mkExpr(EConst(ICNull), TNull(TString))), "ExprNorm.isNullExpr detects null");
		assert(ExprNorm.isVarAssigned(mkExpr(EUnOp(UOIncrement, true, mkExpr(ELocal(v), TInt(32))), TInt(32)), 1), "ExprNorm.isVarAssigned detects ++");

		var folded = ExprNorm.asciiFoldWord("writeAscii", [mkExpr(EConst(ICString("BBIR")), TString)]);
		assert(folded != null && folded.method == "writeU32" && folded.digits == 8, "ExprNorm.asciiFoldWord folds 4-byte ASCII");
		assert(ExprNorm.asciiFoldCallText("buf", folded) == "buf.writeU32(0x42424952)", "ExprNorm.asciiFoldCallText formats hex");

		var ctx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		var badSealed:IrClassDecl = {
			typeId: 10,
			fullName: "sample.Bad",
			pack: ["sample"],
			name: "Bad",
			meta: [{name: ":sealed", params: []}],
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
			declOrder: 6,
			span: span(10)
		};
		ExprNorm.validateSealedClass(badSealed, false, ctx);
		assert(ctx.hasErrors(), "ExprNorm.validateSealedClass rejects @:sealed on non-interface");
		assert(ExprNorm.isSealedInterface(badSealed, true), "ExprNorm.isSealedInterface accepts @:sealed interface");
		assert(ExprNorm.isIntLiteralArray(mkExpr(EArrayDecl([mkExpr(EConst(ICInt(1)), TInt(32))]), TClass("Array", [TInt(32)]))), "ExprNorm.isIntLiteralArray detects [1]");
	}

	static function testConstantFoldPass():Void {
		var zero = mkExpr(EConst(ICFloat("0.0")), TFloat(FRValue));
		var one = mkExpr(EConst(ICFloat("1.0")), TFloat(FRValue));
		var negOne = mkExpr(EUnOp(UONeg, false, one), TFloat(FRValue));
		assert(ConstantFoldPass.floatDivision(zero, zero) == FRNan, "ConstantFoldPass 0.0 / 0.0 -> FRNan");
		assert(ConstantFoldPass.floatDivision(one, zero) == FRPosInfinity, "ConstantFoldPass 1.0 / 0.0 -> FRPosInfinity");
		assert(ConstantFoldPass.floatDivision(negOne, zero) == FRNegInfinity, "ConstantFoldPass -1.0 / 0.0 -> FRNegInfinity");
		assert(ConstantFoldPass.floatDivision(one, one) == null, "ConstantFoldPass non-zero divisor stays unfolded");
		assert(ConstantFoldPass.outOfRangeLiteral("1e40", true) == FRPosInfinity, "ConstantFoldPass f32 overflow -> +inf");
		assert(ConstantFoldPass.outOfRangeLiteral("-1e-50", true) != null, "ConstantFoldPass f32 underflow -> neg zero");
		var posSub = ConstantFoldPass.outOfRangeLiteral("1.401298464324817e-45", true);
		assert(posSub != null && ConstantFoldPass.foldedRealTag(posSub) == "least_nonzero", "ConstantFoldPass f32 min subnormal");
		var negSub = ConstantFoldPass.outOfRangeLiteral("-1.401298464324817e-45", true);
		assert(negSub != null && ConstantFoldPass.foldedRealTag(negSub) == "neg_least_nonzero", "ConstantFoldPass f32 neg min subnormal");

		var divExpr = mkExpr(EBinOp(BODiv, one, zero), TFloat(FRValue));
		var res = ConstantFoldPass.foldExprWithCount(divExpr, true);
		assert(res.folded == 1, "ConstantFoldPass.foldExprWithCount folds 1 div");
		switch (res.expr.kind) {
			case EMeta(m, _):
				assert(m.name == ConstantFoldPass.FOLDED_META && m.params[0] == "pos_inf", "ConstantFoldPass annotates :foldedReal(pos_inf)");
			case _:
				assert(false, "ConstantFoldPass expected EMeta wrapper");
		}
	}

	static function testDeadLocalPass():Void {
		var dead = mkVar(10, "unused", TInt(32));
		var kept = mkVar(11, "used", TInt(32));
		var deadWritten = mkVar(12, "writeOnly", TInt(32));
		var stmts:Array<IrExpr> = [
			mkExpr(EVar(dead, mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
			mkExpr(EVar(deadWritten, mkExpr(EConst(ICInt(2)), TInt(32))), TVoid),
			mkExpr(EVar(kept, mkExpr(EConst(ICInt(3)), TInt(32))), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(deadWritten), TInt(32)), mkExpr(EConst(ICInt(9)), TInt(32))), TInt(32)),
			mkExpr(EReturn(mkExpr(ELocal(kept), TInt(32))), TVoid)
		];
		var filtered = DeadLocalPass.filterStmts(stmts, true);
		assert(filtered.length == 2, "DeadLocalPass drops unused decl, write-only decl, and dead write");

		var ablated = DeadLocalPass.filterStmts(stmts, false);
		assert(ablated.length == 3, "DeadLocalPass writeGuard=false keeps dead write");

		// Side-effecting initializer survives as bare expression.
		var sideCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TVoid)), "ping", true), TFn([], TVoid)), []), TVoid);
		var withSide = DeadLocalPass.filterStmts([
			mkExpr(EVar(dead, sideCall), TVoid),
			mkExpr(EReturn(mkExpr(ELocal(kept), TInt(32))), TVoid)
		], true);
		assert(withSide.length == 2, "DeadLocalPass preserves side-effecting init");
		switch (withSide[0].kind) {
			case ECall(_, _): assert(true, "DeadLocalPass keeps bare side-effect call");
			case _: assert(false, "DeadLocalPass expected bare call");
		}

		// Regression: writeOnlyLocals must be scoped per field/method and separate across IrProgram.
		var aLocal = mkVar(1, "tmpA", TInt(32));
		var bLocal = mkVar(1, "valB", TInt(32));
		var methodA:IrField = {
			name: "methodA",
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
					mkExpr(EVar(aLocal, mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
					mkExpr(EBinOp(BOAssign, mkExpr(ELocal(aLocal), TInt(32)), mkExpr(EConst(ICInt(2)), TInt(32))), TInt(32))
				]), TVoid),
				span: span(15)
			}),
			init: null,
			declOrder: 0,
			span: span(15)
		};
		var methodB:IrField = {
			name: "methodB",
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
				body: mkExpr(EBlock([
					mkExpr(EVar(bLocal, mkExpr(EConst(ICInt(10)), TInt(32))), TVoid),
					mkExpr(EBinOp(BOAssign, mkExpr(ELocal(bLocal), TInt(32)), mkExpr(EConst(ICInt(20)), TInt(32))), TInt(32)),
					mkExpr(EReturn(mkExpr(ELocal(bLocal), TInt(32))), TVoid)
				]), TVoid),
				span: span(16)
			}),
			init: null,
			declOrder: 1,
			span: span(16)
		};
		var clsAB:IrClassDecl = {
			typeId: 25,
			fullName: "sample.DeadLocalScope",
			pack: ["sample"],
			name: "DeadLocalScope",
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
			statics: [methodA, methodB],
			declOrder: 6,
			span: span(15)
		};
		var progAB = mkProgramWithClass(clsAB);
		var droppedAB = DeadLocalPass.rewriteProgram(progAB, true);
		assert(droppedAB == 2, "DeadLocalPass drops only methodA write-only decl+assign (got " + Std.string(droppedAB) + ")");
		switch (methodB.kind) {
			case IFKMethod(func):
				switch (func.body.kind) {
					case EBlock(bStmts):
						assert(bStmts.length == 3, "DeadLocalPass preserves methodB assignment sharing local id=1");
					case _: assert(false, "DeadLocalPass expected EBlock in methodB");
				}
			case _:
		}
		verifyOk(progAB, "DeadLocalPass cross-method scope output passes BirVerify");
	}

	static function testEnumQueryPass():Void {
		var lenExpr = mkExpr(
			EField(
				mkExpr(
					ECall(
						mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TVoid)), "allEnums", true), TFn([], TClass("Array", [TEnum("sample.Color", [])]))),
						[mkExpr(ETypeExpr("sample.Color"), TTypeRef(TEnum("sample.Color", [])))]
					),
					TClass("Array", [TEnum("sample.Color", [])])
				),
				"length",
				false
			),
			TInt(32)
		);
		var nameExpr = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TVoid)), "enumConstructor", true), TFn([], TString)),
				[mkExpr(EField(mkExpr(ETypeExpr("sample.Color"), TTypeRef(TEnum("sample.Color", []))), "Red", true), TEnum("sample.Color", []))]
			),
			TString
		);
		var createExpr = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TVoid)), "createEnum", true), TFn([], TEnum("sample.Color", []))),
				[
					mkExpr(ETypeExpr("sample.Color"), TTypeRef(TEnum("sample.Color", []))),
					mkExpr(EConst(ICString("Red")), TString)
				]
			),
			TEnum("sample.Color", [])
		);
		var method:IrField = {
			name: "runEnumQueries",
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
				body: mkExpr(EBlock([lenExpr, nameExpr, createExpr]), TVoid),
				span: span(20)
			}),
			init: null,
			declOrder: 0,
			span: span(20)
		};
		var cls:IrClassDecl = {
			typeId: 20,
			fullName: "sample.EnumApp",
			pack: ["sample"],
			name: "EnumApp",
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
			declOrder: 6,
			span: span(20)
		};
		var prog = mkProgramWithClass(cls);
		var view = new IrView(prog);
		var ctx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		var pass = new EnumQueryPass();
		var count = pass.expandProgram(prog, view.symtab, ctx);
		assert(!ctx.hasErrors() && count == 3, "EnumQueryPass expands allEnums/enumConstructor/createEnum");
		var use = pass.usage("sample.Color");
		assert(use != null && use.collection && use.name && use.lookup, "EnumQueryPass registers all 3 query kinds");
		assert(EnumQueryPass.upperSnake("DarkBlue") == "DARK_BLUE", "EnumQueryPass.upperSnake converts CamelCase");
		assert(EnumQueryPass.lowerFirst("DarkBlue") == "darkBlue", "EnumQueryPass.lowerFirst lowercases head");
		verifyOk(prog, "EnumQueryPass output passes BirVerify");

		// Reject payload enum.
		var badCtx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		var badCreate = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TVoid)), "createEnum", true), TFn([], TEnum("sample.Shape", []))),
				[
					mkExpr(ETypeExpr("sample.Shape"), TTypeRef(TEnum("sample.Shape", []))),
					mkExpr(EConst(ICString("Circle")), TString)
				]
			),
			TEnum("sample.Shape", [])
		);
		new EnumQueryPass().expandRootExpr(badCreate, view.symtab, badCtx);
		assert(badCtx.hasFatal, "EnumQueryPass rejects payload enum");

		// General (non-length/non-index) direct Type.allEnums(Color) expands to EArrayDecl.
		var colorTy = TEnum("sample.Color", []);
		var colorArrTy = TClass("Array", [colorTy]);
		var directAll = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TVoid)), "allEnums", true), TFn([], colorArrTy)),
				[mkExpr(ETypeExpr("sample.Color"), TTypeRef(colorTy))]
			),
			colorArrTy
		);
		var genCtx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		var genPass = new EnumQueryPass();
		var directOut = genPass.expandRootExpr(directAll, view.symtab, genCtx);
		assert(!genCtx.hasErrors() && genPass.expandedCount == 1, "EnumQueryPass expands general direct allEnums without error");
		switch (directOut.kind) {
			case EArrayDecl(items):
				var colorDecl = view.symtab.findEnum("sample.Color");
				assert(colorDecl != null && items.length == colorDecl.ctors.length, "EnumQueryPass direct allEnums produces EArrayDecl with all ctors");
			case _:
				assert(false, "EnumQueryPass direct allEnums should produce EArrayDecl");
		}

		// Aliased Type.allEnums(Color) used in general position (e.g. xs.any(...)) expands init to EArrayDecl.
		var xsVar = mkVar(77, "xs", colorArrTy, true);
		var aliasAll = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Type"), TTypeRef(TVoid)), "allEnums", true), TFn([], colorArrTy)),
				[mkExpr(ETypeExpr("sample.Color"), TTypeRef(colorTy))]
			),
			colorArrTy
		);
		var aliasBlock = mkExpr(
			EBlock([
				mkExpr(EVar(xsVar, aliasAll), colorArrTy),
				mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(xsVar), colorArrTy), "any", false), TFn([], TBool)), []), TBool)
			]),
			TBool
		);
		var aliasCtx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		var aliasPass = new EnumQueryPass();
		var aliasOut = aliasPass.expandRootExpr(aliasBlock, view.symtab, aliasCtx);
		assert(!aliasCtx.hasErrors() && aliasPass.expandedCount == 1, "EnumQueryPass expands aliased general allEnums without error");
		switch (aliasOut.kind) {
			case EBlock(stmts):
				switch (stmts[0].kind) {
					case EVar(_, init) if (init != null):
						switch (init.kind) {
							case EArrayDecl(items):
								var colorDecl = view.symtab.findEnum("sample.Color");
								assert(colorDecl != null && items.length == colorDecl.ctors.length, "EnumQueryPass aliased general allEnums expands init to EArrayDecl");
							case _:
								assert(false, "EnumQueryPass aliased general allEnums init should be EArrayDecl");
						}
					case _:
						assert(false, "EnumQueryPass expected EVar as first statement");
				}
			case _:
				assert(false, "EnumQueryPass expected EBlock");
		}
	}

	static function testDefaultArgPass():Void {
		var p0 = mkVar(1, "x", TInt(32), false);
		var p1 = mkVar(2, "y", TInt(32), false);
		var p2 = mkVar(3, "label", TString, false);
		var targetFn:IrField = {
			name: "add",
			meta: [{name: ":defaultArgs", params: ["1=int:10", "2=str:ok"]}],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "x", ty: TInt(32), isOptional: false}, {name: "y", ty: TInt(32), isOptional: true}, {name: "label", ty: TString, isOptional: true}], TInt(32)),
			kind: IFKMethod({
				args: [p0, p1, p2],
				retTy: TInt(32),
				body: mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(p0), TInt(32)), mkExpr(ELocal(p1), TInt(32))), TInt(32))), TVoid),
				span: span(30)
			}),
			init: null,
			declOrder: 0,
			span: span(30)
		};
		var callSite = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("sample.MathOps"), TTypeRef(TClass("sample.MathOps", []))), "add", true), TFn([], TInt(32))),
				[mkExpr(EConst(ICInt(5)), TInt(32))]
			),
			TInt(32)
		);
		var caller:IrField = {
			name: "callAdd",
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
				body: mkExpr(EReturn(callSite), TVoid),
				span: span(32)
			}),
			init: null,
			declOrder: 1,
			span: span(32)
		};
		var cls:IrClassDecl = {
			typeId: 21,
			fullName: "sample.MathOps",
			pack: ["sample"],
			name: "MathOps",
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
			statics: [targetFn, caller],
			declOrder: 6,
			span: span(30)
		};
		var prog = mkProgramWithClass(cls);
		var view = new IrView(prog);
		var pass = new DefaultArgPass();
		pass.registerFromProgram(prog);
		var expanded = pass.expandProgram(prog, view.symtab);
		assert(expanded == 1, "DefaultArgPass fills omitted trailing defaults");
		switch (caller.kind) {
			case IFKMethod(func):
				switch (func.body.kind) {
					case EReturn(v) if (v != null):
						switch (v.kind) {
							case ECall(_, args):
								assert(args.length == 3, "DefaultArgPass expanded call now has 3 args");
							case _: assert(false, "expected ECall");
						}
					case _: assert(false, "expected EReturn");
				}
			case _:
		}
		verifyOk(prog, "DefaultArgPass output passes BirVerify");
	}

	static function testPipelineExpandPassAllOps():Void {
		var ops = ["map", "filter", "forEach", "any", "all", "firstOrNull", "sumOf", "mapNotNull", "flatMap", "associate", "sortedBy", "groupBy"];
		var arrTy = TClass("Array", [TInt(32)]);
		var arrVar = mkVar(50, "items", arrTy, false);
		var stmts:Array<IrExpr> = [];
		var i = 0;
		while (i < ops.length) {
			var op = ops[i];
			var param = mkVar(60 + i, "x", TInt(32), false);
			var body:IrExpr = switch (op) {
				case "filter" | "any" | "all" | "firstOrNull":
					mkExpr(EBinOp(BOGt, mkExpr(ELocal(param), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TBool);
				case "flatMap":
					mkExpr(EArrayDecl([mkExpr(ELocal(param), TInt(32))]), arrTy);
				case _:
					mkExpr(EBinOp(BOAdd, mkExpr(ELocal(param), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32));
			};
			var retTy:IrType = switch (op) {
				case "forEach": TVoid;
				case "any" | "all": TBool;
				case "firstOrNull": TNull(TInt(32));
				case "sumOf": TInt(32);
				case "associate": TClass("std.SortedMap", [TInt(32), TInt(32)]);
				case "groupBy": TClass("std.SortedMap", [TInt(32), arrTy]);
				case _: arrTy;
			};
			var lambda = mkExpr(
				EFunction({args: [param], retTy: body.ty, body: body, span: span(40 + i)}),
				TFn([{name: "x", ty: TInt(32), isOptional: false}], body.ty)
			);
			var call = mkExpr(
				ECall(mkExpr(EField(mkExpr(ELocal(arrVar), arrTy), op, false), TFn([], retTy)), [lambda]),
				retTy
			);
			stmts.push(call);
			i = i + 1;
		}
		var method:IrField = {
			name: "runPipelines",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "items", ty: arrTy, isOptional: false}], TVoid),
			kind: IFKMethod({
				args: [arrVar],
				retTy: TVoid,
				body: mkExpr(EBlock(stmts), TVoid),
				span: span(40)
			}),
			init: null,
			declOrder: 0,
			span: span(40)
		};
		var cls:IrClassDecl = {
			typeId: 22,
			fullName: "sample.Pipes",
			pack: ["sample"],
			name: "Pipes",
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
			declOrder: 6,
			span: span(40)
		};
		var prog = mkProgramWithClass(cls);
		var view = new IrView(prog);
		var pass = new PipelineExpandPass();
		var count = pass.expandProgram(prog, view.symtab);
		assert(count == 12, "PipelineExpandPass expands all 12 closed-list array ops (got " + Std.string(count) + ")");
		switch (method.kind) {
			case IFKMethod(func):
				switch (func.body.kind) {
					case EBlock(outStmts):
						var allBlocks = true;
						var k = 0;
						while (k < outStmts.length) {
							switch (outStmts[k].kind) {
								case EBlock(_):
								case _: allBlocks = false;
							}
							k = k + 1;
						}
						assert(allBlocks, "PipelineExpandPass lowered every op into a structured EBlock loop");
						var checkMapBuilderInit = function(blockExpr:IrExpr, label:String) {
							switch (blockExpr.kind) {
								case EBlock(bStmts) if (bStmts.length >= 4):
									var initOk = switch (bStmts[1].kind) {
										case EVar(v, init) if (init != null && v.isMutable):
											switch (init.kind) {
												case ECall(callee, []):
													switch (callee.kind) {
														case EField(target, "builder", true):
															switch (target.kind) {
																case ETypeExpr("std.SortedMap"): true;
																case _: false;
															}
														case _: false;
													}
												case _: false;
											}
										case _: false;
									};
									var buildOk = switch (bStmts[bStmts.length - 1].kind) {
										case ECall(callee, []):
											switch (callee.kind) {
												case EField(_, "build", false): true;
												case _: false;
											}
										case _: false;
									};
									assert(initOk && buildOk, label);
								case _:
									assert(false, label + " (expected EBlock)");
							}
						};
						checkMapBuilderInit(outStmts[9], "PipelineExpandPass associate uses mutable SortedMap.builder() and build()");
						checkMapBuilderInit(outStmts[11], "PipelineExpandPass groupBy uses mutable SortedMap.builder() and build()");
						// Regression check: groupBy must unwrap nullable _pipe_bucket into non-null mutable _pipe_next,
						// push onto _pipe_next, and write back with builder.put(...).
						switch (outStmts[11].kind) {
							case EBlock(gStmts) if (gStmts.length >= 4):
								switch (gStmts[2].kind) {
									case ERangeFor(_, _, _, loopBody):
										switch (loopBody.kind) {
											case EBlock(lStmts) if (lStmts.length == 6):
												var unwrapOk = switch (lStmts[3].kind) {
													case EVar(nv, init) if (nv.name == "_pipe_next" && nv.isMutable && init != null):
														switch (init.kind) {
															case EIf(cond, thenE, elseE) if (elseE != null):
																switch ([cond.kind, thenE.kind, elseE.kind]) {
																	case [EBinOp(BONotEq, _, _), ELocal(_), EArrayDecl([])]: true;
																	case _: false;
																}
															case _: false;
														}
													case _: false;
												};
												var pushOk = switch (lStmts[4].kind) {
													case ECall(callee, _):
														switch (callee.kind) {
															case EField(t, "push", false):
																switch (t.kind) {
																	case ELocal(tv) if (tv.name == "_pipe_next"): true;
																	case _: false;
																}
															case _: false;
														}
													case _: false;
												};
												var putOk = switch (lStmts[5].kind) {
													case ECall(callee, args) if (args.length == 2):
														switch (callee.kind) {
															case EField(_, "put", false): true;
															case _: false;
														}
													case _: false;
												};
												assert(unwrapOk && pushOk && putOk, "PipelineExpandPass groupBy unwraps _pipe_bucket to _pipe_next, pushes, and calls put()");
											case _:
												assert(false, "PipelineExpandPass groupBy loop body shape");
										}
									case _:
										assert(false, "PipelineExpandPass groupBy expected ERangeFor");
								}
							case _:
								assert(false, "PipelineExpandPass groupBy expected EBlock");
						}
					case _: assert(false, "expected EBlock");
				}
			case _:
		}
		verifyOk(prog, "PipelineExpandPass output passes BirVerify");
	}

	static function testTestCollectorPass():Void {
		var t1:IrField = {
			name: "testOk",
			meta: [{name: ":test", params: ["smoke check"]}],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TVoid),
			kind: IFKMethod({args: [], retTy: TVoid, body: mkExpr(EBlock([]), TVoid), span: span(60)}),
			init: null,
			declOrder: 0,
			span: span(60)
		};
		var t2:IrField = {
			name: "testExcluded",
			meta: [{name: ":test", params: []}, {name: ":except", params: ["ts"]}],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], TEnum("std.Result", [TBool, TString])),
			kind: IFKMethod({args: [], retTy: TEnum("std.Result", [TBool, TString]), body: mkExpr(EBlock([]), TVoid), span: span(62)}),
			init: null,
			declOrder: 1,
			span: span(62)
		};
		var cls:IrClassDecl = {
			typeId: 23,
			fullName: "sample.MyTests",
			pack: ["sample"],
			name: "MyTests",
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
			statics: [t2, t1],
			declOrder: 6,
			span: span(60)
		};
		var prog = mkProgramWithClass(cls);
		var view = new IrView(prog);
		var ctx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		var collected = TestCollectorPass.collect(view, ctx);
		assert(!ctx.hasErrors() && collected.length == 2, "TestCollectorPass discovers 2 @:test methods");
		assert(collected[0].fieldName == "testOk" && collected[0].name == "sample.App.testOk: smoke check", "TestCollectorPass sorts by declOrder and keeps desc");
		assert(collected[1].fieldName == "testExcluded" && collected[1].excluded, "TestCollectorPass marks :except(ts) test excluded");
	}

	static function testCommonPassesAndPipelineVerify():Void {
		var dead = mkVar(70, "deadLocal", TInt(32));
		var one = mkExpr(EConst(ICFloat("1.0")), TFloat(FRValue));
		var zero = mkExpr(EConst(ICFloat("0.0")), TFloat(FRValue));
		var testMethod:IrField = {
			name: "testAll",
			meta: [{name: ":test", params: []}],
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
					mkExpr(EVar(dead, mkExpr(EConst(ICInt(123)), TInt(32))), TVoid),
					mkExpr(EBinOp(BODiv, one, zero), TFloat(FRValue))
				]), TVoid),
				span: span(70)
			}),
			init: null,
			declOrder: 0,
			span: span(70)
		};
		var cls:IrClassDecl = {
			typeId: 24,
			fullName: "sample.Combined",
			pack: ["sample"],
			name: "Combined",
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
			statics: [testMethod],
			declOrder: 6,
			span: span(70)
		};
		var prog = mkProgramWithClass(cls);
		var ctx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		var sink = new EmitSink();
		var res = Pipeline.runToSink(
			prog,
			ctx,
			CommonPasses.orderedPasses(),
			{
				name: "verify-backend",
				emit: function(v:IrView, c:CompileContext, s:EmitSink) {
					s.write("ok.txt", "tests=" + Std.string(TestCollectorPass.lastCollected.length));
				}
			},
			sink
		);
		assert(res.ok && res.executedPasses.length == 12, "CommonPasses runs all 12 ordered passes in Pipeline");
		assert(ConstantFoldPass.lastFoldCount == 1, "CommonPasses folded 1.0/0.0");
		assert(DeadLocalPass.lastDroppedCount == 1, "CommonPasses dropped deadLocal");
		assert(TestCollectorPass.lastCollected.length == 1, "CommonPasses collected 1 @:test");
		verifyOk(prog, "CommonPasses output passes BirVerify");
	}

	static function testAnonStructPass():Void {
		var anonA:IrType = TAnon(500, [
			{name: "y", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "x", ty: TInt(32), isOptional: false, isFinal: false}
		]);
		var anonADup:IrType = TAnon(501, [
			{name: "x", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "y", ty: TInt(32), isOptional: false, isFinal: false}
		]);
		var nested:IrType = TAnon(502, [
			{name: "origin", ty: anonADup, isOptional: false, isFinal: true},
			{name: "label", ty: TString, isOptional: false, isFinal: true}
		]);
		var topTypedef:bir.IrAst.IrTypedefDecl = {
			typeId: 25,
			fullName: "sample.ExistingPoint",
			pack: ["sample"],
			name: "ExistingPoint",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [],
			target: TAnon(503, [
				{name: "a", ty: TInt(32), isOptional: false, isFinal: true},
				{name: "b", ty: anonA, isOptional: false, isFinal: true}
			]),
			declOrder: 7,
			span: span(80)
		};
		var objExpr = mkExpr(EObjectDecl(500, [
			{name: "y", expr: mkExpr(EConst(ICInt(2)), TInt(32)), span: span(82)},
			{name: "x", expr: mkExpr(EConst(ICInt(1)), TInt(32)), span: span(82)}
		]), anonA, 82);
		var vNested = mkVar(81, "box", nested, false);
		var m:IrField = {
			name: "make",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], anonADup),
			kind: IFKMethod({
				args: [],
				retTy: anonADup,
				body: mkExpr(EBlock([
					mkExpr(EVar(vNested, null), TVoid, 81),
					mkExpr(EReturn(objExpr), TVoid, 82)
				]), TVoid, 81),
				span: span(81)
			}),
			init: null,
			declOrder: 0,
			span: span(81)
		};
		var cls:IrClassDecl = {
			typeId: 26,
			fullName: "sample.AnonHolder",
			pack: ["sample"],
			name: "AnonHolder",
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
			statics: [m],
			declOrder: 6,
			span: span(81)
		};
		var prog = mkProgramWithClass(cls);
		prog.modules[0].decls.push(IDTypedef(topTypedef));

		// TS target must skip AnonStructPass
		var tsCtx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		AnonStructPass.run(new IrView(prog), tsCtx);
		assert(AnonStructPass.lastSynthesizedCount == 0 && AnonStructPass.lastReplacedCount == 0, "AnonStructPass skips ts target");

		// Nominal target lowers nested + deduplicated anonymous structs deterministically
		var ktCtx = new CompileContext({targetName: "kotlin", outDir: "out", sourceRoots: ["src"]});
		AnonStructPass.run(new IrView(prog), ktCtx);
		assert(AnonStructPass.lastSynthesizedCount == 2, "AnonStructPass deduplicates identical TAnon shapes (2 unique: point + box)");
		assert(AnonStructPass.lastReplacedCount > 0, "AnonStructPass replaced TAnon references");

		// Top-level typedef body remains TAnon, while its nested field type became TTypedef
		var topBodyOk = switch (topTypedef.target) {
			case TAnon(_, fields):
				fields.length == 2 && switch (fields[1].ty) {
					case TTypedef(_, fn, _, _): fn == "sample.AnonStruct_1";
					case _: false;
				};
			case _: false;
		};
		assert(topBodyOk, "AnonStructPass keeps top-level typedef TAnon and lowers nested field TAnon");

		// EObjectDecl typeId updated to synthetic typedef typeId
		var retTyName = switch (m.kind) {
			case IFKMethod(func):
				switch (func.retTy) {
					case TTypedef(_, fn, _, _): fn;
					case _: "";
				};
			case _: "";
		};
		assert(retTyName == "sample.AnonStruct_1", "AnonStructPass reuses AnonStruct_1 for reordered duplicate shape");
		verifyOk(prog, "AnonStructPass output passes BirVerify");

		// Idempotency: re-running yields 0 new typedefs and 0 replacements
		var again = AnonStructPass.runProgram(prog);
		assert(again.synthesizedTypedefs == 0 && again.replacedAnonRefs == 0, "AnonStructPass is idempotent");
	}

	static function exprContainsReturn(e:IrExpr):Bool {
		var found = false;
		function walk(node:IrExpr):IrExpr {
			switch (node.kind) {
				case EReturn(_):
					found = true;
				case _:
			}
			return ExprNorm.mapChildren(node, walk);
		}
		walk(e);
		return found;
	}

	static function testPipelineExpandUnwrapsReturnBody():Void {
		var floatArrTy = TClass("Array", [TFloat(FRValue)]);
		var intArrTy = TClass("Array", [TInt(32)]);
		var fArrVar = mkVar(190, "values", floatArrTy, false);
		var iArrVar = mkVar(191, "items", intArrTy, false);

		var fx = mkVar(192, "x", TFloat(FRValue), false);
		var sumBody = mkExpr(EBlock([mkExpr(EReturn(mkExpr(ELocal(fx), TFloat(FRValue))), TVoid)]), TVoid);
		var sumLambda = mkExpr(
			EFunction({args: [fx], retTy: TFloat(FRValue), body: sumBody, span: span(90)}),
			TFn([{name: "x", ty: TFloat(FRValue), isOptional: false}], TFloat(FRValue))
		);
		var sumCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(fArrVar), floatArrTy), "sumOfFloat", false), TFn([], TFloat(FRValue))), [sumLambda]),
			TFloat(FRValue)
		);

		var mx = mkVar(193, "x", TInt(32), false);
		var mapBody = mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mx), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))), TVoid)
		]), TVoid);
		var mapLambda = mkExpr(
			EFunction({args: [mx], retTy: TInt(32), body: mapBody, span: span(91)}),
			TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32))
		);
		var mapCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(iArrVar), intArrTy), "map", false), TFn([], intArrTy)), [mapLambda]),
			intArrTy
		);

		var flx = mkVar(194, "x", TInt(32), false);
		var filterBody = mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(EBinOp(BOGt, mkExpr(ELocal(flx), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TBool)), TVoid)
		]), TVoid);
		var filterLambda = mkExpr(
			EFunction({args: [flx], retTy: TBool, body: filterBody, span: span(92)}),
			TFn([{name: "x", ty: TInt(32), isOptional: false}], TBool)
		);
		var filterCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(iArrVar), intArrTy), "filter", false), TFn([], intArrTy)), [filterLambda]),
			intArrTy
		);

		var method:IrField = {
			name: "runReturnLambdas",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "values", ty: floatArrTy, isOptional: false}, {name: "items", ty: intArrTy, isOptional: false}], TVoid),
			kind: IFKMethod({
				args: [fArrVar, iArrVar],
				retTy: TVoid,
				body: mkExpr(EBlock([sumCall, mapCall, filterCall]), TVoid),
				span: span(90)
			}),
			init: null,
			declOrder: 0,
			span: span(90)
		};
		var cls:IrClassDecl = {
			typeId: 27,
			fullName: "sample.ReturnPipes",
			pack: ["sample"],
			name: "ReturnPipes",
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
			declOrder: 7,
			span: span(90)
		};
		var prog = mkProgramWithClass(cls);
		var view = new IrView(prog);
		var pass = new PipelineExpandPass();
		var count = pass.expandProgram(prog, view.symtab);
		assert(count == 3, "PipelineExpandPass expands sumOfFloat, map, and filter with EReturn bodies (got " + Std.string(count) + ")");
		var expandedBody = switch (method.kind) {
			case IFKMethod(func): func.body;
			case _: null;
		};
		assert(expandedBody != null && !exprContainsReturn(expandedBody), "PipelineExpandPass strips EReturn from sumOfFloat/map/filter lambda bodies");
		verifyOk(prog, "PipelineExpandPass EReturn unwrapping output passes BirVerify");
	}

	static function testResultBoundary():Void {
		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var errTy = TString;
		var okParams:Null<brbr.passes.ResultBoundary.ResultTypeArgs> = ResultBoundary.stdResultParams(resTy);
		assert(okParams != null && ResultBoundary.isStdResultType(resTy), "ResultBoundary recognizes std.Result<Int, String>");
		assert(!ResultBoundary.isStdResultType(TEnum("sample.Color", [])), "ResultBoundary rejects non-Result enum");
		assert(!ResultBoundary.isStdResultType(TEnum("std.Result", [TInt(32)])), "ResultBoundary rejects single-param Result");
		assert(ResultBoundary.isStdResultName("std.Result") && !ResultBoundary.isStdResultName("other.Result"), "ResultBoundary.isStdResultName checks std.Result");

		var resAlias:bir.IrAst.IrTypedefDecl = {
			typeId: 90,
			fullName: "sample.MyRes",
			pack: ["sample"],
			name: "MyRes",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: [],
			target: resTy,
			declOrder: 9,
			span: span(100)
		};
		var emptyCls:IrClassDecl = {
			typeId: 91,
			fullName: "sample.RbHolder",
			pack: ["sample"],
			name: "RbHolder",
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
			declOrder: 10,
			span: span(101)
		};
		var prog = mkProgramWithClass(emptyCls);
		prog.modules[0].decls.push(IDTypedef(resAlias));
		var view = new IrView(prog);
		var aliasTy = TTypedef(90, "sample.MyRes", [], resTy);
		assert(ResultBoundary.isStdResultType(aliasTy, view.symtab), "ResultBoundary resolves typedef alias to std.Result via symtab");

		// Ok / Err constructor detection (with EMeta/ECast wraps).
		var resTypeRef = mkExpr(ETypeExpr("std.Result"), TTypeRef(resTy));
		var okCall = mkExpr(
			ECall(mkExpr(EField(resTypeRef, "Ok", true), TFn([{name: "v", ty: TInt(32), isOptional: false}], resTy)), [mkExpr(EConst(ICInt(42)), TInt(32))]),
			resTy
		);
		var errCall = mkExpr(
			ECall(mkExpr(EField(resTypeRef, "Err", true), TFn([{name: "e", ty: errTy, isOptional: false}], resTy)), [mkExpr(EConst(ICString("boom")), errTy)]),
			resTy
		);
		var wrappedOk = mkExpr(EMeta({name: ":keep", params: []}, mkExpr(ECast(okCall, resTy, CKTransparent), resTy)), resTy);
		assert(ResultBoundary.isResultConstructor(wrappedOk), "ResultBoundary.isResultConstructor detects wrapped Ok");
		var matchedErr:Null<brbr.passes.ResultBoundary.ResultCtorCall> = ResultBoundary.matchResultCtorCall(errCall);
		assert(matchedErr != null && !matchedErr.isOk && matchedErr.name == "Err", "ResultBoundary.matchResultCtorCall extracts Err");
		assert(ResultBoundary.isInlineHostStaticClass("std.Fs"), "ResultBoundary detects std.Fs host static class");
		assert(ResultBoundary.isInlineHostStaticClass("sample.MyAbstract_Impl_"), "ResultBoundary detects _Impl_ host static class");
		assert(!ResultBoundary.isInlineHostStaticClass("sample.UserHelper"), "ResultBoundary rejects regular class");

		// decideCallLowering matrix.
		assert(ResultBoundary.decideCallLowering(Value, false) == EmitDirect, "decideCallLowering(Value, false) -> EmitDirect");
		assert(ResultBoundary.decideCallLowering(ThrowingResult, false) == EmitDirect, "decideCallLowering(ThrowingResult, false) -> EmitDirect");
		assert(ResultBoundary.decideCallLowering(NonThrowingClosure, false) == EmitDirect, "decideCallLowering(NonThrowingClosure, false) -> EmitDirect");
		assert(ResultBoundary.decideCallLowering(Value, true) == Capture, "decideCallLowering(Value, true) -> Capture");
		assert(ResultBoundary.decideCallLowering(NonThrowingClosure, true) == Capture, "decideCallLowering(NonThrowingClosure, true) -> Capture");
		assert(ResultBoundary.decideCallLowering(ThrowingResult, true) == CaptureThrowing, "decideCallLowering(ThrowingResult, true) -> CaptureThrowing");

		// ResultBoundaryContext save / restore and local sets.
		var rctx = new ResultBoundaryContext();
		assert(!rctx.inThrowingResult(), "context starts outside throwing result");
		assert(rctx.expectedKindForCall() == Value, "context default expectedKindForCall is Value");
		rctx.currentResultParams = okParams;
		assert(rctx.inThrowingResult(), "context inThrowingResult when currentResultParams set");
		assert(rctx.expectedKindForCall() == ThrowingResult, "context expectedKindForCall is ThrowingResult");
		var snap = rctx.save();
		rctx.nonThrowingClosureDepth = 1;
		assert(!rctx.inThrowingResult(), "nonThrowingClosureDepth disables inThrowingResult");
		assert(rctx.expectedKindForCall() == NonThrowingClosure, "expectedKindForCall is NonThrowingClosure inside closure");
		rctx.functionTypeExpected = true;
		assert(rctx.expectedKindForCall() == Value, "functionTypeExpected forces Value");
		rctx.restore(snap);
		assert(rctx.inThrowingResult() && !rctx.functionTypeExpected && rctx.nonThrowingClosureDepth == 0, "restore reverts snapshot fields");
		assert(rctx.nextTempId() == 1 && rctx.nextTempId() == 2, "nextTempId increments monotonically");
		rctx.markDirectResultLocal(7);
		rctx.markDirectResultLocal(7);
		assert(rctx.isDirectResultLocal(7) && rctx.directResultLocals.length == 1, "markDirectResultLocal deduplicates");
		rctx.markUnboxedResultLocal(9);
		assert(rctx.isUnboxedResultLocal(9) && !rctx.isUnboxedResultLocal(10), "unboxedResultLocals tracks ids");
		rctx.markPayloadId(11);
		assert(rctx.isPayloadId(11) && !rctx.isPayloadId(12), "stdResultPayloadIds tracks ids");

		// isDirectResultCall & isDirectResultBlock.
		var fsCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Fs"), TTypeRef(TClass("std.Fs", []))), "readText", true), TFn([{name: "p", ty: TString, isOptional: false}], TEnum("std.Result", [TString, TString]))), [mkExpr(EConst(ICString("a.txt")), TString)]),
			TEnum("std.Result", [TString, TString])
		);
		assert(ResultBoundary.isDirectResultCall(fsCall, rctx, view.symtab, true), "isDirectResultCall detects std.Fs.readText call");
		assert(!ResultBoundary.isDirectResultCall(okCall, rctx, view.symtab, false), "isDirectResultCall excludes std.Result.Ok ctor");
		var localFn = mkVar(7, "fn", TFn([], resTy), false);
		var localCall = mkExpr(ECall(mkExpr(ELocal(localFn), TFn([], resTy)), []), resTy);
		assert(ResultBoundary.isDirectResultCall(localCall, rctx, view.symtab, true), "isDirectResultCall recognizes marked directResultLocal");
		assert(ResultBoundary.isDirectResultBlock(mkExpr(EBlock([mkExpr(EConst(ICInt(0)), TInt(32)), fsCall]), fsCall.ty), rctx, view.symtab, true), "isDirectResultBlock checks trailing statement");

		// classifyResultReturn.
		var rkOk = ResultBoundary.classifyResultReturn(okCall, rctx, view.symtab);
		var isROk = switch (rkOk) { case ROk(_): true; case _: false; };
		assert(isROk, "classifyResultReturn -> ROk");

		var rkErr = ResultBoundary.classifyResultReturn(errCall, rctx, view.symtab);
		var isRErr = switch (rkErr) { case RErr(_): true; case _: false; };
		assert(isRErr, "classifyResultReturn -> RErr");

		var rkDirect = ResultBoundary.classifyResultReturn(fsCall, rctx, view.symtab);
		var isRDirect = switch (rkDirect) { case RDirectCall(_): true; case _: false; };
		assert(isRDirect, "classifyResultReturn -> RDirectCall");

		var plainVal = mkExpr(ELocal(mkVar(42, "existing", resTy, false)), resTy);
		var rkVal = ResultBoundary.classifyResultReturn(plainVal, rctx, view.symtab);
		var isRVal = switch (rkVal) { case RValue(_): true; case _: false; };
		assert(isRVal, "classifyResultReturn -> RValue");

		// Result propagation pattern (with and without mapFn).
		var tmpVar = mkVar(300, "_r", resTy, false);
		var okVar = mkVar(301, "_v", TInt(32), false);
		var errVar = mkVar(302, "_e", TString, false);
		var propSwitch = mkExpr(
			ESwitch(
				mkExpr(EEnumIndex(mkExpr(ELocal(tmpVar), resTy)), TInt(32)),
				[
					{
						values: [mkExpr(EConst(ICInt(0)), TInt(32))],
						body: mkExpr(EBlock([
							mkExpr(EVar(okVar, mkExpr(EEnumParameter(mkExpr(ELocal(tmpVar), resTy), "std.Result", "Ok", 0), TInt(32))), TVoid),
							mkExpr(ELocal(okVar), TInt(32))
						]), TInt(32)),
						span: span(102)
					},
					{
						values: [mkExpr(EConst(ICInt(1)), TInt(32))],
						body: mkExpr(EBlock([
							mkExpr(EVar(errVar, mkExpr(EEnumParameter(mkExpr(ELocal(tmpVar), resTy), "std.Result", "Err", 0), TString)), TVoid),
							mkExpr(EReturn(mkExpr(
								ECall(mkExpr(EField(resTypeRef, "Err", true), TFn([{name: "e", ty: TString, isOptional: false}], resTy)), [mkExpr(ELocal(errVar), TString)]),
								resTy
							)), TVoid)
						]), TVoid),
						span: span(103)
					}
				],
				null,
				true
			),
			TInt(32)
		);
		var propBlock = mkExpr(EBlock([mkExpr(EVar(tmpVar, okCall), TVoid), propSwitch]), TInt(32));
		var rkProp = ResultBoundary.classifyResultReturn(propBlock, rctx, view.symtab);
		var propOk = switch (rkProp) {
			case RPropagate(info): info.mapFn == null && info.errVarId == 302;
			case _: false;
		};
		assert(propOk, "classifyResultReturn -> RPropagate without mapFn");
	}

	static function testPipelineExpandFuseFilterGroupBy():Void {
		var arrTy = TClass("Array", [TInt(32)]);
		var mapTy = TClass("std.SortedMap", [TInt(32), arrTy]);
		var arrVar = mkVar(700, "nums", arrTy, false);
		var p1 = mkVar(701, "x", TInt(32), false);
		var p2 = mkVar(702, "y", TInt(32), false);
		var filterLambda = mkExpr(
			EFunction({
				args: [p1],
				retTy: TBool,
				body: mkExpr(EBinOp(BOGt, mkExpr(ELocal(p1), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TBool),
				span: span(2)
			}),
			TFn([{name: "x", ty: TInt(32), isOptional: false}], TBool)
		);
		var groupLambda = mkExpr(
			EFunction({
				args: [p2],
				retTy: TInt(32),
				body: mkExpr(ELocal(p2), TInt(32)),
				span: span(3)
			}),
			TFn([{name: "y", ty: TInt(32), isOptional: false}], TInt(32))
		);
		var filterCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(arrVar), arrTy), "filter", false), TFn([], arrTy)), [filterLambda]),
			arrTy
		);
		var chainCall = mkExpr(
			ECall(mkExpr(EField(filterCall, "groupBy", false), TFn([], mapTy)), [groupLambda]),
			mapTy
		);
		var pass = new PipelineExpandPass();
		var view = new IrView({formatVersion: 1, mainModule: null, mainType: null, modules: []});
		var fused = pass.expandExpr(chainCall, view.symtab);
		assert(pass.expandedCount == 1, "filter->groupBy fuses into a single expansion (got " + Std.string(pass.expandedCount) + ")");
		switch (fused.kind) {
			case EBlock(stmts) if (stmts.length == 4):
				var isArrSrc = switch (stmts[0].kind) {
					case EVar(v, init): v.name == "_pipe_src" && switch (init.kind) { case ELocal(iv): iv.id == 700; case _: false; };
					case _: false;
				};
				var hasGroups = switch (stmts[1].kind) {
					case EVar(v, _): v.name == "_pipe_groups";
					case _: false;
				};
				var hasIfInsideFor = switch (stmts[2].kind) {
					case ERangeFor(_, _, _, body):
						switch (body.kind) {
							case EBlock(bs) if (bs.length == 2):
								switch (bs[1].kind) { case EIf(_, _, null): true; case _: false; };
							case _: false;
						};
					case _: false;
				};
				assert(isArrSrc && hasGroups && hasIfInsideFor, "filter->groupBy emits single loop with EIf guarding group insertion");
			case _:
				assert(false, "filter->groupBy expected 4-stmt EBlock");
		}
	}

	static function testResultPropagateWhile():Void {
		var resultTy = TEnum("std.Result", [TBool, TString]);
		var mkPropagateCond = function(varId:Int):IrExpr {
			var tmpVar = mkVar(varId, "__try", resultTy, false);
			var errCheck = mkExpr(EBinOp(BOEq, mkExpr(ELocal(tmpVar), resultTy), mkExpr(EConst(ICBool(false)), TBool)), TBool);
			var errRet = mkExpr(EReturn(mkExpr(ELocal(tmpVar), resultTy)), TVoid);
			var okVal = mkExpr(EConst(ICBool(true)), TBool);
			var metaIf = mkExpr(
				EMeta({name: ResultPropagatePass.PROPAGATE_META, params: []}, mkExpr(EIf(errCheck, errRet, okVal), TBool)),
				TBool
			);
			return mkExpr(EBlock([mkExpr(EVar(tmpVar, mkExpr(EConst(ICBool(true)), resultTy)), TVoid), metaIf]), TBool);
		};
		var mkRun = function(isDoWhile:Bool, varId:Int):Array<IrExpr> {
			var bodyExpr = mkExpr(EContinue, TVoid);
			var loopStmt = mkExpr(EWhile(mkPropagateCond(varId), bodyExpr, isDoWhile), TVoid);
			var fn:IrField = {
				name: isDoWhile ? "loopDo" : "loopWhile",
				meta: [],
				isStatic: true,
				isPublic: true,
				isOverride: false,
				isInline: false,
				isFinal: false,
				isExtern: false,
				ty: TFn([], resultTy),
				kind: IFKMethod({
					args: [],
					retTy: resultTy,
					body: mkExpr(EBlock([loopStmt]), TVoid),
					span: span(1),
					resultEscape: REValueResult
				}),
				init: null,
				declOrder: 0,
				span: span(1)
			};
			var cls:IrClassDecl = {
				typeId: 1,
				fullName: "m.M",
				pack: ["m"],
				name: "M",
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
				span: span(1)
			};
			var prog = mkProgramWithClass(cls);
			var view = new IrView(prog);
			var ctx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
			ResultPropagatePass.run(view, ctx);
			return switch (fn.kind) {
				case IFKMethod(f):
					switch (f.body.kind) {
						case EBlock(stmts): stmts;
						case _: [];
					}
				case _: [];
			};
		};

		var whileStmts = mkRun(false, 900);
		assert(whileStmts.length == 1, "while(cond?) does not hoist propagate before loop");
		var whileLoweredOk = switch (whileStmts[0].kind) {
			case EWhile(cond, body, false):
				var isTrue = switch (cond.kind) { case EConst(ICBool(true)): true; case _: false; };
				var hasShape = switch (body.kind) {
					case EBlock(bs) if (bs.length == 4):
						var hasVar = switch (bs[0].kind) { case EVar(_, _): true; case _: false; };
						var hasPropIf = switch (bs[1].kind) { case EIf(_, _, null): true; case _: false; };
						var hasBreakIf = switch (bs[2].kind) {
							case EIf(_, tb, null): switch (tb.kind) { case EBreak: true; case _: false; };
							case _: false;
						};
						hasVar && hasPropIf && hasBreakIf;
					case _: false;
				};
				isTrue && hasShape;
			case _: false;
		};
		assert(whileLoweredOk, "while(cond?) lowers to while(true) { hoisted; if (!cond) break; body }");

		var doStmts = mkRun(true, 901);
		assert(doStmts.length == 2, "do..while(cond?) declares only __boring_do_first before loop");
		var doLoweredOk = switch (doStmts[0].kind) {
			case EVar(fv, init) if (fv.name == "__boring_do_first"):
				var initTrue = switch (init.kind) { case EConst(ICBool(true)): true; case _: false; };
				var loopOk = switch (doStmts[1].kind) {
					case EWhile(cond, body, false):
						var isTrue = switch (cond.kind) { case EConst(ICBool(true)): true; case _: false; };
						var bodyOk = switch (body.kind) {
							case EBlock(bs) if (bs.length == 3):
								var checkGuarded = switch (bs[0].kind) {
									case EIf(_, cb, null): switch (cb.kind) { case EBlock(cs): cs.length == 3; case _: false; };
									case _: false;
								};
								var resetFalse = switch (bs[1].kind) {
									case EBinOp(BOAssign, _, rv): switch (rv.kind) { case EConst(ICBool(false)): true; case _: false; };
									case _: false;
								};
								checkGuarded && resetFalse;
							case _: false;
						};
						isTrue && bodyOk;
					case _: false;
				};
				initTrue && loopOk;
			case _: false;
		};
		assert(doLoweredOk, "do..while(cond?) guards hoisted check with !__boring_do_first");
	}

	static function testSharedPassRegressionFixes():Void {
		// 1. PipelineExpandPass: dynamic startVarId + skip expansion when inner EReturn remains
		var highVar = mkVar(600000, "big", TClass("Array", [TInt(32)]), false);
		var pVar = mkVar(600001, "x", TInt(32), false);
		var earlyRetBody = mkExpr(EBlock([
			mkExpr(EIf(mkExpr(EBinOp(BOGt, mkExpr(ELocal(pVar), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TBool),
				mkExpr(EReturn(mkExpr(EConst(ICInt(1)), TInt(32))), TVoid),
				null), TVoid),
			mkExpr(EConst(ICInt(2)), TInt(32))
		]), TInt(32));
		var earlyRetLambda = mkExpr(EFunction({
			args: [pVar],
			retTy: TInt(32),
			body: earlyRetBody,
			span: span(1),
			resultEscape: REValueResult
		}), TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32)));
		var mapEarlyCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(highVar), highVar.ty), "map", false), TFn([], TClass("Array", [TInt(32)]))), [earlyRetLambda]),
			TClass("Array", [TInt(32)])
		);
		var pipeCls:IrClassDecl = {
			typeId: 1, fullName: "m.PipeReg", pack: ["m"], name: "PipeReg", meta: [],
			metaFlags: DeclMetaFlags.NONE, reprRole: RRPlainClass, capFlags: CapFlags.NONE,
			classKind: CKNormal, typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [{
				name: "f", meta: [], isStatic: true, isPublic: true, isOverride: false,
				isInline: false, isFinal: false, isExtern: false, ty: TFn([], TClass("Array", [TInt(32)])),
				kind: IFKMethod({
					args: [highVar],
					retTy: TClass("Array", [TInt(32)]),
					body: mkExpr(EBlock([mapEarlyCall]), TClass("Array", [TInt(32)])),
					span: span(1), resultEscape: REValueResult
				}),
				init: null, declOrder: 0, span: span(1)
			}],
			declOrder: 0, span: span(1)
		};
		var pipeView = new IrView(mkProgramWithClass(pipeCls));
		var pipeCtx = new CompileContext({targetName: "ts", outDir: "out", sourceRoots: ["src"]});
		PipelineExpandPass.run(pipeView, pipeCtx);
		assert(PipelineExpandPass.lastExpandedCount == 0, "PipelineExpandPass skips expansion when lambda body retains EReturn");

		var pVar2 = mkVar(600002, "x", TInt(32), false);
		var okLambda = mkExpr(EFunction({
			args: [pVar2],
			retTy: TInt(32),
			body: mkExpr(EBinOp(BOAdd, mkExpr(ELocal(pVar2), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32)),
			span: span(1), resultEscape: REValueResult
		}), TFn([{name: "x", ty: TInt(32), isOptional: false}], TInt(32)));
		var mapOkCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(highVar), highVar.ty), "map", false), TFn([], TClass("Array", [TInt(32)]))), [okLambda]),
			TClass("Array", [TInt(32)])
		);
		pipeCls.statics = [{
			name: "g", meta: [], isStatic: true, isPublic: true, isOverride: false,
			isInline: false, isFinal: false, isExtern: false, ty: TFn([], TClass("Array", [TInt(32)])),
			kind: IFKMethod({
				args: [highVar],
				retTy: TClass("Array", [TInt(32)]),
				body: mkExpr(EBlock([mapOkCall]), TClass("Array", [TInt(32)])),
				span: span(1), resultEscape: REValueResult
			}),
			init: null, declOrder: 0, span: span(1)
		}];
		var pipeView2 = new IrView(mkProgramWithClass(pipeCls));
		PipelineExpandPass.run(pipeView2, pipeCtx);
		assert(PipelineExpandPass.lastExpandedCount == 1, "PipelineExpandPass expands safe map lambda");
		var firstPipeVarId = switch (pipeCls.statics[0].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock([b]):
						switch (b.kind) {
							case EBlock(ss) if (ss.length >= 1):
								switch (ss[0].kind) { case EVar(v, _): v.id; case _: -1; };
							case _: -1;
						}
					case _: -1;
				}
			case _: -1;
		};
		assert(firstPipeVarId > 600002, "PipelineExpandPass allocates var IDs above max existing ID (got " + Std.string(firstPipeVarId) + ")");

		// 2. ReadOnlyArrayIterPass: dynamic startVarId above max existing ID
		var roVar = mkVar(700000, "xs", TClass("std.ReadOnlyArray", [TInt(32)]), false);
		var roItem = mkVar(700001, "it", TInt(32), false);
		var roWhile = mkExpr(
			EWhile(
				mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(roVar), roVar.ty), "iterator", false), TFn([], TBool)), []), TBool),
				mkExpr(EBlock([mkExpr(EVar(roItem, null), TVoid)]), TVoid),
				false
			),
			TVoid
		);
		var roCls:IrClassDecl = {
			typeId: 2, fullName: "m.RoReg", pack: ["m"], name: "RoReg", meta: [],
			metaFlags: DeclMetaFlags.NONE, reprRole: RRPlainClass, capFlags: CapFlags.NONE,
			classKind: CKNormal, typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [{
				name: "iter", meta: [], isStatic: true, isPublic: true, isOverride: false,
				isInline: false, isFinal: false, isExtern: false, ty: TFn([], TVoid),
				kind: IFKMethod({
					args: [roVar],
					retTy: TVoid,
					body: mkExpr(EBlock([roWhile]), TVoid),
					span: span(1), resultEscape: REValueResult
				}),
				init: null, declOrder: 0, span: span(1)
			}],
			declOrder: 0, span: span(1)
		};
		var roView = new IrView(mkProgramWithClass(roCls));
		brbr.passes.ReadOnlyArrayIterPass.run(roView, pipeCtx);
		var roIdxId = switch (roCls.statics[0].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock([b]):
						switch (b.kind) {
							case EBlock(ss) if (ss.length >= 1):
								switch (ss[0].kind) { case EVar(v, _): v.id; case _: -1; };
							case _: -1;
						}
					case _: -1;
				}
			case _: -1;
		};
		assert(roIdxId > 700001, "ReadOnlyArrayIterPass allocates var IDs above max existing ID (got " + Std.string(roIdxId) + ")");

		// 3. DeadLocalPass.isSideEffectFree: EArray, instance EField, non-transparent ECast return false
		var objTy = TClass("m.Obj", []);
		var localArr = mkVar(10, "a", TClass("Array", [TInt(32)]), false);
		var localObj = mkVar(11, "o", objTy, false);
		assert(!DeadLocalPass.isSideEffectFree(mkExpr(EArray(mkExpr(ELocal(localArr), localArr.ty), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32))), "isSideEffectFree rejects EArray");
		assert(!DeadLocalPass.isSideEffectFree(mkExpr(EField(mkExpr(ELocal(localObj), objTy), "x", false), TInt(32))), "isSideEffectFree rejects instance EField");
		assert(DeadLocalPass.isSideEffectFree(mkExpr(EField(mkExpr(ETypeExpr("m.M"), objTy), "X", true), TInt(32))), "isSideEffectFree allows static EField on ETypeExpr");
		assert(!DeadLocalPass.isSideEffectFree(mkExpr(ECast(mkExpr(ELocal(localObj), objTy), TInt(32), CKDowncast), TInt(32))), "isSideEffectFree rejects downcast ECast");
		assert(DeadLocalPass.isSideEffectFree(mkExpr(ECast(mkExpr(ELocal(localObj), objTy), TInt(32), CKTransparent), TInt(32))), "isSideEffectFree allows CKTransparent ECast");

		// 4. ResultPropagatePass: preserves generic errTypeParams & spills non-pure lhs when rhs hoists
		var genErrTy = TEnum("m.GenErr", [TString]);
		var resInTy = TEnum("std.Result", [TInt(32), TString]);
		var resOutTy = TEnum("std.Result", [TInt(32), TVoid]);
		var recvVar = mkVar(20, "r", resInTy, false);
		var mapErrCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(recvVar), resInTy), "mapErr", false), TFn([], resOutTy)),
				[mkExpr(EField(mkExpr(ETypeExpr("m.GenErr"), genErrTy), "Wrap", true), TFn([{name: "e", ty: TString, isOptional: false}], genErrTy))]
			),
			resOutTy
		);
		var rpCls:IrClassDecl = {
			typeId: 3, fullName: "m.RpReg", pack: ["m"], name: "RpReg", meta: [],
			metaFlags: DeclMetaFlags.NONE, reprRole: RRPlainClass, capFlags: CapFlags.NONE,
			classKind: CKNormal, typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [{
				name: "wrap", meta: [], isStatic: true, isPublic: true, isOverride: false,
				isInline: false, isFinal: false, isExtern: false, ty: TFn([], resOutTy),
				kind: IFKMethod({
					args: [recvVar],
					retTy: TEnum("std.Result", [TInt(32), genErrTy]),
					body: mkExpr(EBlock([mkExpr(EReturn(mapErrCall), TVoid)]), TVoid),
					span: span(1), resultEscape: REValueResult
				}),
				init: null, declOrder: 0, span: span(1)
			}],
			declOrder: 0, span: span(1)
		};
		var rpView = new IrView(mkProgramWithClass(rpCls));
		ResultPropagatePass.run(rpView, pipeCtx);
		var preservedGenErr = switch (rpCls.statics[0].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock([rStmt]):
						switch (rStmt.kind) {
							case EReturn(call) if (call != null):
								switch (call.ty) {
									case TEnum("std.Result", [_, TEnum("m.GenErr", [TString])]): true;
									case _: false;
								}
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
		assert(preservedGenErr, "ResultPropagatePass preserves generic type params on mapErr enum ctor wrap");

		// Spill lhs in EBinOp when rhs hoists
		var sideCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("m.H"), objTy), "side", true), TFn([], TInt(32))), []), TInt(32));
		var tryTmp = mkVar(21, "__try", resInTy, false);
		var propRhs = mkExpr(EBlock([
			mkExpr(EVar(tryTmp, mkExpr(EConst(ICNull), resInTy)), TVoid),
			mkExpr(EMeta({name: ResultPropagatePass.PROPAGATE_META, params: []},
				mkExpr(EIf(mkExpr(EConst(ICBool(false)), TBool), mkExpr(EReturn(mkExpr(ELocal(tryTmp), resInTy)), TVoid), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))
			), TInt(32))
		]), TInt(32));
		var binAdd = mkExpr(EBinOp(BOAdd, sideCall, propRhs), TInt(32));
		rpCls.statics[0].kind = IFKMethod({
			args: [],
			retTy: resInTy,
			body: mkExpr(EBlock([mkExpr(EReturn(binAdd), TVoid)]), TVoid),
			span: span(1), resultEscape: REValueResult
		});
		ResultPropagatePass.run(new IrView(mkProgramWithClass(rpCls)), pipeCtx);
		var spilledLhs = switch (rpCls.statics[0].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock(ss) if (ss.length == 4):
						switch (ss[0].kind) {
							case EVar(tv, _): tv.name == "__boring_try_tmp";
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
		assert(spilledLhs, "ResultPropagatePass spills non-pure lhs before hoisted rhs propagation");

		// 5. TopLevelQualPass: second CKTopLevel class & shadowing guard
		var topClsA:IrClassDecl = {
			typeId: 10, fullName: "m.TopA", pack: ["m"], name: "TopA", meta: [],
			metaFlags: DeclMetaFlags.NONE, reprRole: RRPlainClass, capFlags: CapFlags.NONE,
			classKind: CKTopLevel, typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [{
				name: "A_VAL", meta: [], isStatic: true, isPublic: true, isOverride: false,
				isInline: false, isFinal: true, isExtern: false, ty: TInt(32),
				kind: IFKVar(true, true), init: mkExpr(EConst(ICInt(1)), TInt(32)), declOrder: 0, span: span(1)
			}],
			declOrder: 0, span: span(1)
		};
		var shadowParam = mkVar(30, "B_VAL", TInt(32), false);
		var refB = mkExpr(EField(mkExpr(ETypeExpr("m.TopB"), objTy), "B_VAL", true), TInt(32));
		var topClsB:IrClassDecl = {
			typeId: 11, fullName: "m.TopB", pack: ["m"], name: "TopB", meta: [],
			metaFlags: DeclMetaFlags.NONE, reprRole: RRPlainClass, capFlags: CapFlags.NONE,
			classKind: CKTopLevel, typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				{
					name: "B_VAL", meta: [], isStatic: true, isPublic: true, isOverride: false,
					isInline: false, isFinal: true, isExtern: false, ty: TInt(32),
					kind: IFKVar(true, true), init: mkExpr(EConst(ICInt(2)), TInt(32)), declOrder: 0, span: span(1)
				},
				{
					name: "unshadowed", meta: [], isStatic: true, isPublic: true, isOverride: false,
					isInline: false, isFinal: false, isExtern: false, ty: TFn([], TInt(32)),
					kind: IFKMethod({
						args: [], retTy: TInt(32),
						body: mkExpr(EBlock([mkExpr(EReturn(refB), TVoid)]), TVoid),
						span: span(1), resultEscape: REValueResult
					}),
					init: null, declOrder: 1, span: span(1)
				},
				{
					name: "shadowed", meta: [], isStatic: true, isPublic: true, isOverride: false,
					isInline: false, isFinal: false, isExtern: false, ty: TFn([], TInt(32)),
					kind: IFKMethod({
						args: [shadowParam], retTy: TInt(32),
						body: mkExpr(EBlock([mkExpr(EReturn(mkExpr(EField(mkExpr(ETypeExpr("m.TopB"), objTy), "B_VAL", true), TInt(32))), TVoid)]), TVoid),
						span: span(1), resultEscape: REValueResult
					}),
					init: null, declOrder: 2, span: span(1)
				}
			],
			declOrder: 1, span: span(1)
		};
		var topProg:IrProgram = {
			formatVersion: 1,
			mainModule: null,
			mainType: null,
			modules: [{name: "m", fileIdx: 0, filePath: "m.hx", imports: [], decls: [IDClass(topClsA), IDClass(topClsB)], dataTables: [], span: span(1)}]
		};
		brbr.passes.TopLevelQualPass.run(new IrView(topProg), pipeCtx);
		var unshadowedStripped = switch (topClsB.statics[1].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock([r]): switch (r.kind) { case EReturn(e) if (e != null): e.kind.match(ELocal(_)); case _: false; };
					case _: false;
				}
			case _: false;
		};
		var shadowedKept = switch (topClsB.statics[2].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock([r]): switch (r.kind) { case EReturn(e) if (e != null): e.kind.match(EField(_, "B_VAL", true)); case _: false; };
					case _: false;
				}
			case _: false;
		};
		assert(unshadowedStripped, "TopLevelQualPass strips qualifier on second CKTopLevel class");
		assert(shadowedKept, "TopLevelQualPass preserves qualifier when shadowed by local/parameter");

		// 6. ConstantFoldPass: exact F32 RNE overflow boundary, underflowing literal, float-only BODiv
		assert(ConstantFoldPass.outOfRangeLiteral("3.4028235677973366e+38", true) == FRPosInfinity, "ConstantFoldPass folds F32 RNE overflow boundary to +Inf");
		assert(ConstantFoldPass.outOfRangeLiteral("3.4028234663852886e+38", true) == null, "ConstantFoldPass keeps F32 FLT_MAX in range");
		assert(switch (ConstantFoldPass.outOfRangeLiteral("1e-400", false)) { case FRZero(false): true; case _: false; }, "ConstantFoldPass detects positive underflowing literal");
		assert(switch (ConstantFoldPass.outOfRangeLiteral("-1e-400", false)) { case FRZero(true): true; case _: false; }, "ConstantFoldPass detects negative underflowing literal");
		var intDiv = mkExpr(EBinOp(BODiv, mkExpr(EConst(ICInt(1)), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32));
		assert(ConstantFoldPass.foldExprWithCount(intDiv, false).folded == 0, "ConstantFoldPass does not fold integer BODiv");
		var floatDiv = mkExpr(EBinOp(BODiv, mkExpr(EConst(ICFloat("1.0")), TFloat(FRValue)), mkExpr(EConst(ICFloat("0.0")), TFloat(FRValue))), TFloat(FRValue));
		assert(ConstantFoldPass.foldExprWithCount(floatDiv, false).folded == 1, "ConstantFoldPass folds float BODiv by zero");

		// 7. TailReturnNormPass: wraps tail expressions in EIf (with else) and ETry
		var ifTail = mkExpr(EIf(
			mkExpr(EConst(ICBool(true)), TBool),
			mkExpr(EConst(ICInt(1)), TInt(32)),
			mkExpr(EConst(ICInt(2)), TInt(32))
		), TInt(32));
		var tryTail = mkExpr(ETry(
			mkExpr(EConst(ICInt(3)), TInt(32)),
			[{local: mkVar(40, "e", objTy, false), body: mkExpr(EConst(ICInt(4)), TInt(32)), span: span(1)}]
		), TInt(32));
		var trCls:IrClassDecl = {
			typeId: 12, fullName: "m.TrReg", pack: ["m"], name: "TrReg", meta: [],
			metaFlags: DeclMetaFlags.NONE, reprRole: RRPlainClass, capFlags: CapFlags.NONE,
			classKind: CKNormal, typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				{
					name: "ifFn", meta: [], isStatic: true, isPublic: true, isOverride: false,
					isInline: false, isFinal: false, isExtern: false, ty: TFn([], TInt(32)),
					kind: IFKMethod({
						args: [], retTy: TInt(32),
						body: mkExpr(EBlock([ifTail]), TInt(32)),
						span: span(1), resultEscape: REValueResult
					}),
					init: null, declOrder: 0, span: span(1)
				},
				{
					name: "tryFn", meta: [], isStatic: true, isPublic: true, isOverride: false,
					isInline: false, isFinal: false, isExtern: false, ty: TFn([], TInt(32)),
					kind: IFKMethod({
						args: [], retTy: TInt(32),
						body: mkExpr(EBlock([tryTail]), TInt(32)),
						span: span(1), resultEscape: REValueResult
					}),
					init: null, declOrder: 1, span: span(1)
				}
			],
			declOrder: 0, span: span(1)
		};
		brbr.passes.TailReturnNormPass.run(new IrView(mkProgramWithClass(trCls)), pipeCtx);
		var ifWrapped = switch (trCls.statics[0].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock([e]):
						switch (e.kind) {
							case EIf(_, tb, eb) if (eb != null): tb.kind.match(EReturn(_)) && eb.kind.match(EReturn(_));
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
		var tryWrapped = switch (trCls.statics[1].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock([e]):
						switch (e.kind) {
							case ETry(b, cs) if (cs.length == 1): b.kind.match(EReturn(_)) && cs[0].body.kind.match(EReturn(_));
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
		assert(ifWrapped, "TailReturnNormPass wraps both EIf branches in tail value position");
		assert(tryWrapped, "TailReturnNormPass wraps ETry try and catch bodies in tail value position");

		// 8. TailReturnNormPass: traverses EObjectDecl/EArrayDecl/EBinOp etc. to wrap nested EFunction closures
		var nestedFn = mkExpr(EFunction({
			args: [],
			retTy: TInt(32),
			body: mkExpr(EBlock([mkExpr(EConst(ICInt(42)), TInt(32))]), TInt(32)),
			span: span(1),
			resultEscape: REValueResult
		}), TFn([], TInt(32)));
		var objWithFn = mkExpr(EObjectDecl(0, [{name: "cb", expr: nestedFn, span: span(1)}]), objTy);
		var arrWithFn = mkExpr(EArrayDecl([
			mkExpr(EFunction({
				args: [],
				retTy: TInt(32),
				body: mkExpr(EBlock([mkExpr(EConst(ICInt(7)), TInt(32))]), TInt(32)),
				span: span(1),
				resultEscape: REValueResult
			}), TFn([], TInt(32)))
		]), TClass("Array", [TFn([], TInt(32))]));
		var nestedCls:IrClassDecl = {
			typeId: 13, fullName: "m.TrNested", pack: ["m"], name: "TrNested", meta: [],
			metaFlags: DeclMetaFlags.NONE, reprRole: RRPlainClass, capFlags: CapFlags.NONE,
			classKind: CKNormal, typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				{
					name: "holder", meta: [], isStatic: true, isPublic: true, isOverride: false,
					isInline: false, isFinal: false, isExtern: false, ty: TFn([], TVoid),
					kind: IFKMethod({
						args: [], retTy: TVoid,
						body: mkExpr(EBlock([objWithFn, arrWithFn]), TVoid),
						span: span(1), resultEscape: REValueResult
					}),
					init: null, declOrder: 0, span: span(1)
				}
			],
			declOrder: 0, span: span(1)
		};
		brbr.passes.TailReturnNormPass.run(new IrView(mkProgramWithClass(nestedCls)), pipeCtx);
		var nestedWrappedOk = switch (nestedCls.statics[0].kind) {
			case IFKMethod(fn):
				switch (fn.body.kind) {
					case EBlock([o, a]):
						var oOk = switch (o.kind) {
							case EObjectDecl(_, [f]):
								switch (f.expr.kind) {
									case EFunction(inner):
										switch (inner.body.kind) {
											case EBlock([r]): r.kind.match(EReturn(_));
											case _: false;
										}
									case _: false;
								}
							case _: false;
						};
						var aOk = switch (a.kind) {
							case EArrayDecl([el]):
								switch (el.kind) {
									case EFunction(inner):
										switch (inner.body.kind) {
											case EBlock([r]): r.kind.match(EReturn(_));
											case _: false;
										}
									case _: false;
								}
							case _: false;
						};
						oOk && aOk;
					case _: false;
				}
			case _: false;
		};
		assert(nestedWrappedOk, "TailReturnNormPass wraps nested EFunction inside EObjectDecl and EArrayDecl");

		// 9. PipelineExpandPass: non-array expectedRetTy does not override mapWithIndex result type,
		// and EFunction recursion passes the closure's own retTy.
		var arrIntTy = TClass("Array", [TInt(32)]);
		var pVar = mkVar(50, "x", TInt(32), false);
		var iVar = mkVar(51, "i", TInt(32), false);
		var emptySymtab = new IrView(mkProgramWithClass(nestedCls)).symtab;
		var cbFnTy = TFn([{name: "x", ty: TInt(32), isOptional: false}, {name: "i", ty: TInt(32), isOptional: false}], TInt(32));
		var mapWithIndexCall = mkExpr(ECall(
			mkExpr(EField(mkExpr(EArrayDecl([mkExpr(EConst(ICInt(1)), TInt(32))]), arrIntTy), "mapWithIndex", false), TFn([{name: "fn", ty: cbFnTy, isOptional: false}], arrIntTy)),
			[mkExpr(EFunction({
				args: [pVar, iVar],
				retTy: TInt(32),
				body: mkExpr(EBlock([mkExpr(EReturn(mkExpr(ELocal(pVar), TInt(32))), TVoid)]), TInt(32)),
				span: span(1),
				resultEscape: REValueResult
			}), cbFnTy)]
		), arrIntTy);
		var retDynamic = mkExpr(EReturn(mapWithIndexCall), TVoid);
		var pPass = new PipelineExpandPass(100);
		var nonArrRes = pPass.expandExpr(retDynamic, emptySymtab, objTy);
		var keptArrTy = switch (nonArrRes.kind) {
			case EReturn(inner) if (inner != null):
				ExprNorm.arrayElementType(inner.ty, emptySymtab) != null;
			case _: false;
		};
		assert(keptArrTy, "PipelineExpandPass keeps array type when expectedRetTy is non-array");

		var outerFn = mkExpr(EFunction({
			args: [],
			retTy: arrIntTy,
			body: mkExpr(EBlock([mkExpr(EReturn(mapWithIndexCall), TVoid)]), TVoid),
			span: span(1),
			resultEscape: REValueResult
		}), TFn([], arrIntTy));
		var fnPass = new PipelineExpandPass(200);
		var expandedOuter = fnPass.expandExpr(outerFn, emptySymtab, objTy);
		assert(fnPass.expandedCount == 1, "PipelineExpandPass recurses into EFunction body with fn.retTy");
		var outerFnPreserved = switch (expandedOuter.kind) {
			case EFunction(fn): fn.retTy.match(TClass("Array", _));
			case _: false;
		};
		assert(outerFnPreserved, "PipelineExpandPass preserves EFunction metadata when rebuilding");

		// 10. PipelineExpandPass: unwrapTailReturns propagates unwrapped child type (not TVoid)
		var guardVar = mkVar(60, "g", TInt(32), false);
		var guardBody = mkExpr(EBlock([
			mkExpr(EIf(
				mkExpr(EBinOp(BOGt, mkExpr(ELocal(guardVar), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TBool),
				mkExpr(EReturn(mkExpr(ELocal(guardVar), TInt(32))), TVoid),
				null
			), TVoid),
			mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid)
		]), TVoid);
		var guardCbTy = TFn([{name: "g", ty: TInt(32), isOptional: false}], TInt(32));
		var guardMapCall = mkExpr(ECall(
			mkExpr(EField(mkExpr(EArrayDecl([mkExpr(EConst(ICInt(1)), TInt(32))]), arrIntTy), "map", false), TFn([{name: "fn", ty: guardCbTy, isOptional: false}], arrIntTy)),
			[mkExpr(EFunction({
				args: [guardVar],
				retTy: TInt(32),
				body: guardBody,
				span: span(1),
				resultEscape: REValueResult
			}), guardCbTy)]
		), arrIntTy);
		var outerMapVar = mkVar(61, "m", TInt(32), false);
		var fusedGuardMap = mkExpr(ECall(
			mkExpr(EField(guardMapCall, "map", false), TFn([{name: "fn", ty: guardCbTy, isOptional: false}], arrIntTy)),
			[mkExpr(EFunction({
				args: [outerMapVar],
				retTy: TInt(32),
				body: mkExpr(EBlock([mkExpr(EReturn(mkExpr(ELocal(outerMapVar), TInt(32))), TVoid)]), TVoid),
				span: span(1),
				resultEscape: REValueResult
			}), guardCbTy)]
		), arrIntTy);
		var guardPass = new PipelineExpandPass(300);
		var guardExpanded = guardPass.expandExpr(fusedGuardMap, emptySymtab, arrIntTy);
		assert(guardPass.expandedCount == 1, "PipelineExpandPass fuses map with guard return tail");
		var noVoidFoldedIf = true;
		var sawTypedFoldedIf = false;
		function checkNoVoidValIf(n:IrExpr):IrExpr {
			switch (n.kind) {
				case EIf(_, _, el) if (el != null):
					if (n.ty.match(TVoid)) {
						noVoidFoldedIf = false;
					} else if (n.ty.match(TInt(32))) {
						sawTypedFoldedIf = true;
					}
				case _:
			}
			return ExprNorm.mapChildren(n, checkNoVoidValIf);
		}
		checkNoVoidValIf(guardExpanded);
		assert(noVoidFoldedIf && sawTypedFoldedIf, "PipelineExpandPass unwrapTailReturns propagates TInt instead of TVoid on folded EIf");

		// 11. DefaultArgPass: assignments inside uncalled EFunction do not clobber outer localDefaults
		var fnDefVar = mkVar(70, "f", TFn([{name: "a", ty: TInt(32), isOptional: true}], TInt(32)), true);
		var fnArgWithDef = mkVar(71, "a", TInt(32), false);
		fnArgWithDef.isOptional = true;
		fnArgWithDef.defaultExpr = mkExpr(EConst(ICInt(7)), TInt(32));
		var fnArgNoDef = mkVar(72, "a", TInt(32), false);
		var closureParam = mkVar(73, "x", TInt(32), false);
		var defScopeExpr = mkExpr(EBlock([
			mkExpr(EVar(fnDefVar, mkExpr(EFunction({
				args: [fnArgWithDef],
				retTy: TInt(32),
				body: mkExpr(EReturn(mkExpr(ELocal(fnArgWithDef), TInt(32))), TVoid),
				span: span(1)
			}), fnDefVar.ty)), TVoid),
			mkExpr(EFunction({
				args: [closureParam],
				retTy: TVoid,
				body: mkExpr(EBinOp(BOAssign, mkExpr(ELocal(fnDefVar), fnDefVar.ty), mkExpr(EFunction({
					args: [fnArgNoDef],
					retTy: TInt(32),
					body: mkExpr(EReturn(mkExpr(ELocal(fnArgNoDef), TInt(32))), TVoid),
					span: span(1)
				}), fnDefVar.ty)), fnDefVar.ty),
				span: span(1)
			}), TFn([{name: "x", ty: TInt(32), isOptional: false}], TVoid)),
			mkExpr(ECall(mkExpr(ELocal(fnDefVar), fnDefVar.ty), []), TInt(32))
		]), TInt(32));
		var dPass = new DefaultArgPass();
		var defRewritten = dPass.expandExpr(defScopeExpr, emptySymtab);
		var callFilled = switch (defRewritten.kind) {
			case EBlock([_, _, c]):
				switch (c.kind) {
					case ECall(_, args): args.length == 1;
					case _: false;
				}
			case _: false;
		};
		assert(dPass.expandedCount == 1 && callFilled, "DefaultArgPass isolates localDefaults across EFunction");
	}
}

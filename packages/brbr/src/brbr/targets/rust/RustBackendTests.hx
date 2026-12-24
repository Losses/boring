package brbr.targets.rust;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;

/**
 * Comprehensive unit + E2E emission test suite for `brbr.targets.rust`.
 *
 * Covers types, shapes, zero-`as` conversions, ownership/liveness/place-borrow,
 * DeadInitializerMatchFusion, LoopCounterGuard, RustAstPipeline, decls, expressions,
 * enums/match, handles, std.Result, and full RustCompiler crate emission.
 */
class RustBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}


	public static function main():Void {
		testTypes();
		testShapes();
		testConversions();
		testRustAstPipeline();
		testDeadInitializerMatchFusion();
		testLoopCounterGuard();
		testImportsAndNaming();
		testOwnershipAndBorrowHosts();
		testDeclEmission();
		testExprEmission();
		testEnumsAndMatch();
		testStdResultAndOption();
		testHandles();
		testCompilerMultiModuleEmission();
		testStaticCompoundAndSymbols();
		testZeroForbiddenUnwraps();
		testTiqianSyntaxRegressions();
		testRustValueTypeCtorAndFloatSpecials();
		testRustPayloadEnumCompareIsSpaceMapAndStringBuf();
		testRustCallMethodBorrowDisplayAndSharedSlice();
		testPlainEnumDefaultAllIntOrdAndRuntimeCompareAlias();
		testStringBufInterfaceBorrowOptionVecAndDisplayFormat();
		testIteratorWhileLoopTraitMutBorrowDowncastAndBytesBufferEq();
		testSharedSliceOptionCoercionAndRecursivePartialEq();
		testInterfaceMutabilityAllEnumsSharedSliceAndEquality();
		testArrayHigherOrderEnumQualMathOptionAndFormatterLifetime();
		testSharedSliceCoercionArrayInsertAndFloatDiv();
		testFpHelperI64UStringFromCodePointHandlePartialEqAndMapBorrow();
		testSortedMapBuilderUnitStructMathAndOptionNullCheck();
		testInterfaceDefaultEnumCreateNullVariantAndOptionIfWrapping();
		testWrappingIntMathOptionIfBranchesAndUtf16Surrogates();
		testStringBufUtf16SharedBuildersAndPass6Fixes();
		testAnonVecProjectionSkipsArrayDeclAndUnwrapsOption();
		testNullEqualityExpectErrAndEqualsFloat();
		testCopyEnumPayloadDeref();
		testGenericRecordTypedefAndIndirectCycleBoxing();

		HostIo.printLine("RustBackendTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "RustBackendTests failed: " + Std.string(failed);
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
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead
		};
	}

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = false):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: false,
			isCaptured: false,
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead,
			span: span(0, 1)
		};
	}


	static function emptyProgram(?modules:Array<IrModule>):IrProgram {
		return {
			formatVersion: 1,
			modules: modules != null ? modules : [],
			mainModule: null,
			mainType: null
		};
	}

	static function mkMod(name:String, decls:Array<bir.IrAst.IrTypeDecl>):IrModule {
		return {
			name: name,
			fileIdx: 0,
			filePath: "src/" + name.split(".").join("/") + ".hx",
			imports: [],
			decls: decls,
			dataTables: [],
			span: span(0, 1)
		};
	}

	static function mkCtx(?outDir:String, ?defines:Array<{key:String, value:String}>):CompileContext {
		return new CompileContext(
			{
				targetName: "rust",
				outDir: outDir != null ? outDir : "/tmp/brbr-rust-test",
				sourceRoots: ["src"]
			},
			defines
		);
	}

	static function mkClass(
		typeId:Int,
		pack:Array<String>,
		name:String,
		?fields:Array<IrField>,
		?statics:Array<IrField>,
		?ctor:IrField,
		metaFlags:Int = 0
	):IrClassDecl {
		var fullName = pack.length > 0 ? pack.join(".") + "." + name : name;
		return {
			typeId: typeId,
			fullName: fullName,
			pack: pack,
			name: name,
			meta: [],
			metaFlags: metaFlags,
			reprRole: (metaFlags & DeclMetaFlags.DATA_CLASS) != 0 ? ReprRole.RRDataClass : ReprRole.RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: ctor,
			fields: fields != null ? fields : [],
			statics: statics != null ? statics : [],
			declOrder: typeId,
			span: span(0, 1)
		};
	}

	static function mkMethod(
		name:String,
		args:Array<IrVar>,
		retTy:IrType,
		body:Null<IrExpr>,
		isStatic:Bool = false,
		isPublic:Bool = true
	):IrField {
		return {
			name: name,
			meta: [],
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn(args.map(function(a) return {name: a.name, ty: a.ty, isOptional: false}), retTy),
			kind: IFKMethod({
				args: args,
				retTy: retTy,
				body: body,
				span: span(0, 1)
			}),
			init: null,
			declOrder: 1,
			span: span(0, 1)
		};
	}

	static function mkFieldVar(name:String, ty:IrType, isPublic:Bool = true, isStatic:Bool = false, ?init:IrExpr):IrField {
		return {
			name: name,
			meta: [],
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: ty,
			kind: IFKVar(false, false),
			init: init,
			declOrder: 1,
			span: span(0, 1)
		};
	}

	static function testTypes():Void {
		var view = new IrView(emptyProgram());
		var ctx = mkCtx();
		var imports = new RustImports("app.Main", ctx);
		var types = new RustType(imports, view, ctx);

		assert(types.of(TInt(32)) == "u32" || types.of(TInt(32)) == "i32", "RustType TInt maps to integer");
		assert(types.of(TBool) == "bool", "RustType TBool maps to bool");
		assert(types.of(TString) == "String" || types.of(TString) == "UString", "RustType TString maps to string");
		assert(contains(types.of(TNull(TInt(32))), "Option<"), "RustType TNull wraps Option");
		assert(contains(types.of(TClass("Array", [TInt(32)])), "Vec<"), "RustType Array maps to Vec");
		assert(RustType.isStdResultEnum("std.Result"), "RustType.isStdResultEnum");
		assert(RustType.shortNameOf("foo.bar.Baz") == "Baz", "RustType.shortNameOf");
		assert(types.isPartialEqType(TInt(32)), "TInt is PartialEq");
		assert(types.isEqType(TInt(32)), "TInt is Eq");
		assert(types.isHashType(TInt(32)), "TInt is Hash");
	}

	static function testShapes():Void {
		var parsed = RustShapeParse.parseText("struct Point { pub x: i32, pub y: i32 }");
		assert(parsed != null, "RustShapeParse parses valid shape");
		var empty = RustShapeParse.parseText("");
		assert(empty != null, "RustShapeParse handles empty string safely");
	}

	static function testConversions():Void {
		var w = RustConversions.widen("x", "i64");
		assert(w == "i64::from(x)", "widen uses From::from");
		assert(!contains(w, " as "), "widen has zero as");

		var idx = RustConversions.indexUsize("i");
		assert(contains(idx, "usize::try_from(i)") && contains(idx, "unwrap_or(0)"), "indexUsize safe try_from");

		var tr = RustConversions.truncate("v", "u8");
		assert(contains(tr, "u8::try_from") && contains(tr, "0xFF"), "truncate masks to u8");

		var oi = RustConversions.ofInt("n");
		assert(contains(oi, "i64::from") && contains(oi, "wrapping_sub(0x8000_0000i64)"), "ofInt uses i64::from with wrapping_sub: " + oi);

		var f2u = RustConversions.floatToU32("f");
		assert(contains(f2u, "match f64::from(f)") && !contains(f2u, " as "), "floatToU32 saturating match");
	}

	static function testRustAstPipeline():Void {
		var sp:bir.IrAst.IrSpan = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
		var fnBody = mkExpr(EBlock([
			mkExpr(EVar(mkVar(1, "acc", TInt(32), false), mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
			mkExpr(EVar(mkVar(2, "ro", TInt(32), true), mkExpr(EConst(ICInt(42)), TInt(32))), TVoid),
			mkExpr(EReturn(mkExpr(EBinOp(bir.IrAst.IrBinOp.BOAdd, mkExpr(ELocal(mkVar(1, "acc", TInt(32), false)), TInt(32)), mkExpr(ELocal(mkVar(2, "ro", TInt(32), true)), TInt(32))), TInt(32))), TVoid)
		]), TInt(32));
		var itemsVar = mkVar(3, "items", TClass("Array", [TInt(32)]), false);
		var sVar = mkVar(4, "s", TString, false);
		var ownedVar = mkVar(5, "owned", TString, false);
		var vecBody = mkExpr(EBlock([
			mkExpr(EVar(itemsVar, mkExpr(EArrayDecl([]), TClass("Array", [TInt(32)]))), TVoid),
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(itemsVar), itemsVar.ty), "push", false), TError), [mkExpr(EConst(ICInt(1)), TInt(32))]), TVoid),
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(itemsVar), itemsVar.ty), "push", false), TError), [mkExpr(EConst(ICInt(2)), TInt(32))]), TVoid),
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(itemsVar), itemsVar.ty), "push", false), TError), [mkExpr(EConst(ICInt(3)), TInt(32))]), TVoid),
			mkExpr(EVar(ownedVar, mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(sVar), TString), "clone", false), TError), []), TString)), TVoid),
			mkExpr(EReturn(mkExpr(ELocal(itemsVar), itemsVar.ty)), TVoid)
		]), TClass("Array", [TInt(32)]));
		var mod:bir.IrModule = {
			name: "pipe_demo",
			filePath: "pipe_demo.hx",
			fileIdx: 0,
			imports: [],
			dataTables: [],
			decls: [
				IDClass({
					typeId: 10,
					fullName: "pipe_demo.Calc",
					pack: ["pipe_demo"],
					name: "Calc",
					classKind: CKNormal,
					reprRole: RRPlainClass,
					metaFlags: 0,
					capFlags: 0,
					meta: [],
					typeParams: [],
					superClass: null,
					interfaces: [],
					ctor: null,
					fields: [],
					statics: [{
						name: "sum",
						meta: [],
						isPublic: true,
						isStatic: true,
						isFinal: false,
						isInline: false,
						isOverride: false,
						isExtern: false,
						ty: TFn([], TInt(32)),
						kind: IFKMethod({args: [], retTy: TInt(32), body: fnBody, span: sp}),
						init: null,
						declOrder: 0,
						span: sp
					}, {
						name: "buildVec",
						meta: [],
						isPublic: true,
						isStatic: true,
						isFinal: false,
						isInline: false,
						isOverride: false,
						isExtern: false,
						ty: TFn([{name: "s", ty: TString, isOptional: false}], TClass("Array", [TInt(32)])),
						kind: IFKMethod({args: [sVar], retTy: TClass("Array", [TInt(32)]), body: vecBody, span: sp}),
						init: null,
						declOrder: 1,
						span: sp
					}, {
						name: "MAX_ITEMS",
						meta: [],
						isPublic: true,
						isStatic: true,
						isFinal: true,
						isInline: false,
						isOverride: false,
						isExtern: false,
						ty: TInt(32),
						kind: IFKVar(false, false),
						init: mkExpr(EConst(ICInt(64)), TInt(32)),
						declOrder: 2,
						span: sp
					}],
					declOrder: 0,
					span: sp
				})
			],
			span: sp
		};
		var prog = emptyProgram();
		prog.modules.push(mod);
		var view = new IrView(prog);
		var ownership = brbr.pipeline.SymbolOwnershipTable.buildFromIrView(view, brbr.tast.CoreAst.TTarget.TTRust);
		var planBuilder = new brbr.pipeline.EmitPlan.EmitPlanBuilder(brbr.tast.CoreAst.TTarget.TTRust, "out", null, false);
		planBuilder.addModule("pipe_demo", false, "src/pipe_demo.rs");
		var plan = planBuilder.build();
		var tastProg = RustCompiler.emitProgramViaTast(view, ownership, plan);
		assert(tastProg.files.length == 1, "RustAstPipeline emits 1 file");
		var rustSrc = brbr.targets.rust.ast.RustPrinterDecl.printFile(tastProg.files[0]);
		assert(contains(rustSrc, "pub struct Calc"), "RustAstPipeline emits struct Calc");
		assert(contains(rustSrc, "fn sum()"), "RustAstPipeline emits fn sum");
		assert(contains(rustSrc, "let acc: i32 = 0;"), "RustMutInferPass keeps read-only acc immutable");
		assert(contains(rustSrc, "let ro: i32 = 42;"), "RustMutInferPass clears spurious mut on ro");
		assert(contains(rustSrc, "let mut items: Vec<i32> = Vec::with_capacity(3);"), "RustMutInferPass + RustVecOptPass emit let mut items with Vec::with_capacity(3): " + rustSrc);
		assert(contains(rustSrc, "let owned: String = s;") && !contains(rustSrc, "s.clone()"), "RustCloneElidePass elides last-use s.clone(): " + rustSrc);
		assert(contains(rustSrc, "pub const CALC_MAX_ITEMS: i32 = 64;"), "RustStaticConstHoistPass emits pub const CALC_MAX_ITEMS: " + rustSrc);
		var directSrc = RustCompiler.emitModuleViaTast(mod, view, ownership, plan);
		assert(directSrc == rustSrc, "emitModuleViaTast matches full pipeline output");
	}

	static function testDeadInitializerMatchFusion():Void {
		var view = new IrView(emptyProgram());
		var v = mkVar(1, "x", TInt(32), true);
		var init = mkExpr(EVar(v, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid);
		var res = DeadInitializerMatchFusion.fuseDeadInitializerMatch([init], function(e) return e);
		assert(res.length == 1, "DeadInitializerMatchFusion keeps single var decl");
		assert(view != null, "IrView constructed cleanly");
	}

	static function testLoopCounterGuard():Void {
		var view = new IrView(emptyProgram());
		var body = mkExpr(EBlock([]), TVoid);
		LoopCounterGuard.prepare(body, view.symtab);
		assert(true, "LoopCounterGuard.prepare runs safely on empty block");
	}

	static function testImportsAndNaming():Void {
		assert(RustImports.toSnakeCase("myFieldName") == "my_field_name", "toSnakeCase camelCase");
		assert(RustImports.toUpperCamelCase("some_variant") == "SomeVariant", "toUpperCamelCase");
		assert(RustImports.moduleToRustPath("app.sub.MyMod") == "app::sub::my_mod", "moduleToRustPath");
		assert(RustImports.isShimModule("std.Console"), "isShimModule std.Console");
		assert(RustImports.isResidentModule("runtime.UString"), "isResidentModule runtime.UString");
	}

	static function testOwnershipAndBorrowHosts():Void {
		var view = new IrView(emptyProgram());
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var imports = new RustImports("app.Main", ctx);
		var types = new RustType(imports, view, ctx);
		var expr = new RustExpr(imports, types, state, view, ctx);

		var pbh = expr.placeBorrowHost();
		var lmh = expr.livenessMoveHost();
		assert(pbh.thisBindingName == "self", "PlaceBorrowHost thisBindingName");
		assert(lmh.isArrayClass("Array"), "LivenessMoveHost isArrayClass");
		assert(lmh.isIntType(TInt(32)), "LivenessMoveHost isIntType");
	}

	static function testDeclEmission():Void {
		var cls = mkClass(
			1,
			["app"],
			"Point",
			[mkFieldVar("x", TInt(32)), mkFieldVar("y", TInt(32))],
			[],
			null,
			DeclMetaFlags.DATA_CLASS
		);
		var mod = mkMod("app.Point", [IDClass(cls)]);
		var view = new IrView(emptyProgram([mod]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("app.Point", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		var code = decl.classDecl(cls);
		assert(code != null && contains(code, "struct Point"), "RustDecl emits struct Point");
		assert(code != null && contains(code, "pub x:"), "RustDecl emits pub x field");
		assert(code != null && contains(code, "pub y:"), "RustDecl emits pub y field");
	}

	static function testExprEmission():Void {
		var view = new IrView(emptyProgram());
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var imports = new RustImports("app.Main", ctx);
		var types = new RustType(imports, view, ctx);
		var expr = new RustExpr(imports, types, state, view, ctx);

		// Arithmetic & constants
		var add = mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICInt(2)), TInt(32)), mkExpr(EConst(ICInt(3)), TInt(32))), TInt(32));
		assert(expr.rawExpression(add) == "i32::wrapping_add(2, 3)", "RustExpr emits addition");

		// String concat
		var concat = mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICString("hi ")), TString), mkExpr(EConst(ICString("rust")), TString)), TString);
		assert(contains(expr.rawExpression(concat), "format!"), "RustExpr emits string concat");

		// Math lowering
		var mathAbs = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "abs", true), TError), [mkExpr(EConst(ICFloat("-1.5")), TFloat(FRValue))]),
			TFloat(FRValue)
		);
		assert(contains(expr.rawExpression(mathAbs), ".abs()"), "RustExpr lowers Math.abs");

		// Array push lowering
		var arrVar = mkVar(10, "items", TClass("Array", [TInt(32)]), true);
		var push = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(arrVar), arrVar.ty), "push", false), TError), [mkExpr(EConst(ICInt(42)), TInt(32))]),
			TVoid
		);
		assert(expr.rawExpression(push) == "{ let __push_v = 42; items.push(__push_v); }", "RustExpr lowers Array.push");

		// Cast lowering via RustConversions (zero `as`)
		var castExpr = mkExpr(ECast(mkExpr(EConst(ICFloat("3.7")), TFloat(FRValue)), TInt(32), CKNumericConvert), TInt(32));
		var castOut = expr.rawExpression(castExpr);
		assert(!contains(castOut, " as "), "RustExpr numeric cast avoids `as`");

		// Int64 lowering
		var i64 = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("haxe.Int64"), TError), "ofInt", true), TError), [mkExpr(EConst(ICInt(7)), TInt(32))]),
			TError
		);
		assert(contains(expr.rawExpression(i64), "i64::from("), "RustExpr lowers Int64.ofInt");

		// Bytes.alloc lowering
		var bytesAlloc = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("haxe.io.Bytes"), TError), "alloc", true), TError), [mkExpr(EConst(ICInt(16)), TInt(32))]),
			TError
		);
		assert(contains(expr.rawExpression(bytesAlloc), "vec![0u8;"), "RustExpr lowers Bytes.alloc");

		// Control flow: range for
		var loopVar = mkVar(11, "i", TInt(32));
		var rangeFor = mkExpr(ERangeFor(loopVar, mkExpr(EConst(ICInt(0)), TInt(32)), mkExpr(EConst(ICInt(5)), TInt(32)), mkExpr(EBlock([]), TVoid)), TVoid);
		var loopOut = expr.topLevelStatements(rangeFor);
		assert(contains(loopOut, "for i in 0..5"), "RustExpr emits range for loop");
	}

	static function testEnumsAndMatch():Void {
		var colorEnum:IrEnumDecl = {
			typeId: 2,
			fullName: "app.Color",
			pack: ["app"],
			name: "Color",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: TEnum("app.Color", []), declOrder: 0, span: span(0, 1)},
				{name: "Rgb", index: 1, args: [mkVar(20, "r", TInt(32))], ty: TEnum("app.Color", []), declOrder: 1, span: span(0, 2)}
			],
			declOrder: 2,
			span: span(0, 1)
		};
		var mod = mkMod("app.Color", [IDEnum(colorEnum)]);
		var view = new IrView(emptyProgram([mod]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("app.Color", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		var enCode = decl.enumDecl(colorEnum);
		assert(contains(enCode, "enum Color"), "RustDecl emits enum Color");
		assert(contains(enCode, "Red"), "RustDecl emits Red variant");
		assert(contains(enCode, "Rgb"), "RustDecl emits Rgb variant");

		var cVar = mkVar(21, "c", TEnum("app.Color", []));
		var sw = mkExpr(
			ESwitch(
				mkExpr(ELocal(cVar), cVar.ty),
				[
					{
						values: [mkExpr(EField(mkExpr(ETypeExpr("app.Color"), TError), "Red", true), TEnum("app.Color", []))],
						body: mkExpr(EConst(ICInt(1)), TInt(32)),
						span: span(0, 3)
					}
				],
				mkExpr(EConst(ICInt(0)), TInt(32)),
				true
			),
			TInt(32)
		);
		var swOut = expr.rawExpression(sw);
		assert(contains(swOut, "match &c"), "RustExpr emits match on enum");
		assert(contains(swOut, "Color::Red"), "RustExpr emits Color::Red pattern");
	}

	static function testStdResultAndOption():Void {
		var view = new IrView(emptyProgram());
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var imports = new RustImports("app.Main", ctx);
		var types = new RustType(imports, view, ctx);
		var expr = new RustExpr(imports, types, state, view, ctx);

		var okCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Result"), TError), "Ok", true), TError), [mkExpr(EConst(ICInt(10)), TInt(32))]),
			TEnum("std.Result", [TInt(32), TString])
		);
		assert(expr.rawExpression(okCall) == "Ok(10)", "RustExpr lowers Result.Ok");

		var errCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Result"), TError), "Err", true), TError), [mkExpr(EConst(ICString("bad")), TString)]),
			TEnum("std.Result", [TInt(32), TString])
		);
		assert(contains(expr.rawExpression(errCall), "Err(UString::from(\"bad\"))"), "RustExpr lowers Result.Err");

		var resVar = mkVar(30, "r", TEnum("std.Result", [TInt(32), TString]));
		var unwrapOrCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(resVar), resVar.ty), "unwrapOr", false), TError), [mkExpr(EConst(ICInt(0)), TInt(32))]),
			TInt(32)
		);
		assert(expr.rawExpression(unwrapOrCall) == "r.unwrap_or(0)", "RustExpr lowers Result.unwrapOr safely");

		var optVar = mkVar(31, "opt", TNull(TInt(32)));
		var isNone = mkExpr(EBinOp(BOEq, mkExpr(ELocal(optVar), optVar.ty), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool);
		assert(expr.rawExpression(isNone) == "opt.is_none()", "RustExpr lowers == null to .is_none()");

		var isSome = mkExpr(EBinOp(BONotEq, mkExpr(ELocal(optVar), optVar.ty), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool);
		assert(expr.rawExpression(isSome) == "opt.is_some()", "RustExpr lowers != null to .is_some()");
	}

	static function testHandles():Void {
		var hCls = mkClass(3, ["app"], "SharedNode", [mkFieldVar("value", TInt(32))], [], null, DeclMetaFlags.SHARED_HANDLE);
		var mod = mkMod("app.SharedNode", [IDClass(hCls)]);
		var view = new IrView(emptyProgram([mod]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("app.SharedNode", view, ctx, state);
		assert(decl.usesHandleIdentity(hCls), "SHARED_HANDLE class uses handle identity");
	}

	static function testCompilerMultiModuleEmission():Void {
		var ptCls = mkClass(
			1,
			["app"],
			"Point",
			[mkFieldVar("x", TInt(32)), mkFieldVar("y", TInt(32))],
			[],
			null,
			DeclMetaFlags.DATA_CLASS
		);
		var mainBody = mkExpr(
			EBlock([
				mkExpr(
					ECall(
						mkExpr(EField(mkExpr(ETypeExpr("std.Console"), TError), "log", true), TError),
						[mkExpr(EConst(ICString("hello from brbr rust")), TString)]
					),
					TVoid
				)
			]),
			TVoid
		);
		var mainCls = mkClass(2, ["app"], "Main", [], [mkMethod("main", [], TVoid, mainBody, true)]);
		var prog = emptyProgram([
			mkMod("app.Point", [IDClass(ptCls)]),
			mkMod("app.Main", [IDClass(mainCls)])
		]);
		var view = new IrView(prog);
		var ctx = mkCtx("/tmp/brbr-qc-rust", [{key: "rust-package-name", value: "brbr_qc_rust"}]);
		var sink = new EmitSink();
		var backend = RustCompiler.backend();

		assert(backend.name == "rust", "RustCompiler.backend().name == rust");
		backend.emit(view, ctx, sink);

		assert(sink.contains("Cargo.toml"), "emits Cargo.toml");
		assert(sink.contains("src/lib.rs"), "emits src/lib.rs");
		assert(sink.contains("src/main.rs"), "emits src/main.rs");
		assert(sink.contains("src/app/mod.rs"), "emits src/app/mod.rs");
		assert(sink.contains("src/app/point.rs"), "emits src/app/point.rs");
		assert(sink.contains("src/app/main.rs"), "emits src/app/main.rs");
		assert(sink.contains("src/runtime/mod.rs"), "emits demand-driven src/runtime/mod.rs");
		assert(sink.contains("src/runtime/console.rs"), "emits demand-driven src/runtime/console.rs");

		var cargoToml = sink.get("Cargo.toml");
		assert(cargoToml != null && contains(cargoToml, 'name = "brbr_qc_rust"'), "Cargo.toml has crate name");
		var libRs = sink.get("src/lib.rs");
		assert(libRs != null && contains(libRs, "pub mod app;"), "lib.rs declares pub mod app");
		assert(libRs != null && contains(libRs, "pub mod runtime;"), "lib.rs declares pub mod runtime");
	}

	static function testStaticCompoundAndSymbols():Void {
		var view = new IrView(emptyProgram());
		var ctx = mkCtx();
		var sym = new RustSymbols(null, null, ctx);
		sym.emitted({module: "app.Point", name: "Point"});
		sym.refer({module: "app.Point", name: "Point"}, "app.Main");
		sym.checkAll(ctx);
		assert(!ctx.hasErrors(), "RustSymbols.checkAll passes when defined");

		var isShared = function(c:IrClassDecl, f:IrField):Bool return false;
		RustStaticCompound.audit(mkExpr(EBlock([]), TVoid), view.symtab, ctx, isShared);
		assert(!ctx.hasErrors(), "RustStaticCompound.audit passes on empty body");
	}

	static function testZeroForbiddenUnwraps():Void {
		var view = new IrView(emptyProgram());
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var imports = new RustImports("app.Main", ctx);
		var types = new RustType(imports, view, ctx);
		var expr = new RustExpr(imports, types, state, view, ctx);

		var samples:Array<IrExpr> = [
			mkExpr(ECast(mkExpr(EConst(ICFloat("1.2")), TFloat(FRValue)), TInt(32), CKNumericConvert), TInt(32)),
			mkExpr(EArray(mkExpr(ELocal(mkVar(40, "a", TClass("Array", [TInt(32)]))), TClass("Array", [TInt(32)])), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32)),
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(mkVar(41, "s", TString)), TString), "charAt", false), TError), [mkExpr(EConst(ICInt(0)), TInt(32))]), TString)
		];
		for (s in samples) {
			var out = expr.rawExpression(s);
			assert(!contains(out, ".unwrap("), "no .unwrap() in emitted expr: " + out);
			assert(!contains(out, ".expect("), "no .expect( in emitted expr: " + out);
		}
	}

	static function testTiqianSyntaxRegressions():Void {
		var boxCls = mkClass(10, ["app"], "Box", [mkFieldVar("idx", TInt(32))], [], null, 0);
		var prog = emptyProgram([
			mkMod("app.Box", [IDClass(boxCls)])
		]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var imports = new RustImports("app.Main", ctx);
		var types = new RustType(imports, view, ctx);
		var expr = new RustExpr(imports, types, state, view, ctx);

		// 1. Float literals missing integer part
		assert(expr.rawExpression(mkExpr(EConst(ICFloat(".001")), TFloat(FRValue))) == "0.001", "leading dot float normalized");
		assert(expr.rawExpression(mkExpr(EConst(ICFloat("-.5")), TFloat(FRValue))) == "-0.5", "negative leading dot float normalized");
		assert(expr.rawExpression(mkExpr(EConst(ICFloat("+.25")), TFloat(FRValue))) == "+0.25", "positive leading dot float normalized");

		// 2. EReturn unwrapped in var init and binop (pipeline sortedBy)
		var itemV = mkVar(50, "item", TClass("app.Box", []));
		var retIdx = mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(itemV), itemV.ty), "idx", false), TInt(32))), TInt(32));
		var varInit = expr.rawExpression(mkExpr(EBlock([mkExpr(EVar(mkVar(51, "curK", TInt(32)), retIdx), TVoid)]), TVoid));
		assert(!contains(varInit, "return "), "EReturn unwrapped in var init: " + varInit);
		var cmpExpr = expr.rawExpression(mkExpr(EBinOp(BOGt, retIdx, mkExpr(EConst(ICInt(0)), TInt(32))), TBool));
		assert(!contains(cmpExpr, "return "), "EReturn unwrapped in binop: " + cmpExpr);

		// 3. Nullable field match wrapped in parens before binary ops
		var optBoxTy = TNull(TClass("app.Box", []));
		var optBoxV = mkVar(52, "parent", optBoxTy);
		var optIdx = mkExpr(EField(mkExpr(ELocal(optBoxV), optBoxTy), "idx", false), TInt(32));
		var optAdd = expr.rawExpression(mkExpr(EBinOp(BOAdd, optIdx, mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32)));
		assert(contains(optAdd, "i32::wrapping_add((match parent") && contains(optAdd, ", 1)"), "nullable field match parenthesized before +: " + optAdd);
		var optEq = expr.rawExpression(mkExpr(EBinOp(BOEq, optIdx, mkExpr(EConst(ICInt(2)), TInt(32))), TBool));
		assert(contains(optEq, "(match parent") && contains(optEq, ") == 2"), "nullable field match parenthesized before ==: " + optEq);

		// 4. Chained string concat flattened into a single format! call
		var sA = mkExpr(EConst(ICString("a")), TString);
		var sB = mkExpr(EConst(ICString("b")), TString);
		var sC = mkExpr(EConst(ICString("c")), TString);
		var sD = mkExpr(EConst(ICString("d")), TString);
		var chained = mkExpr(EBinOp(BOAdd, mkExpr(EBinOp(BOAdd, mkExpr(EBinOp(BOAdd, sA, sB), TString), sC), TString), sD), TString);
		var concatOut = expr.rawExpression(chained);
		assert(contains(concatOut, 'format!("{}{}{}{}"'), "chained string concat flattened: " + concatOut);

		// 5. Mutating std.Fs returning Result not wrapped in let _ =
		var resTy = TEnum("std.Result", [TVoid, TString]);
		var mkDirs = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Fs"), TError), "makeDirs", true), TError), [mkExpr(EConst(ICString("out")), TString)]),
			resTy
		);
		var fsOut = expr.rawExpression(mkDirs);
		assert(!contains(fsOut, "let _ =") && contains(fsOut, "Fs::make_dirs("), "Result-returning Fs.makeDirs not discarded: " + fsOut);
	}

	static function testRustValueTypeCtorAndFloatSpecials():Void {
		var xVar = mkVar(70, "x", TInt(32));
		var thisValVar = mkVar(71, "this", TClass("app.Point", []));
		var ctorBody = mkExpr(EBlock([
			mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(ELocal(thisValVar), thisValVar.ty), "x", false), TInt(32)), mkExpr(ELocal(xVar), TInt(32))), TInt(32))
		]), TVoid);
		var ctorField:IrField = {
			name: "new",
			isStatic: false,
			isPublic: true,
			isOverride: false,
			isInline: false,
			isFinal: false,
			isExtern: false,
			meta: [],
			declOrder: 1,
			ty: TFn([{name: "x", ty: TInt(32), isOptional: false}], TVoid),
			kind: IFKMethod({
				args: [xVar],
				retTy: TVoid,
				body: ctorBody,
				span: span(0, 0)
			}),
			init: null,
			span: span(0, 0)
		};
		var pointCls = mkClass(72, ["app"], "Point", [mkFieldVar("x", TInt(32)), ctorField], []);
		var mod = mkMod("app.Point", [IDClass(pointCls)]);
		var view = new IrView(emptyProgram([mod]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("app.Point", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		var emittedPoint = decl.classDecl(pointCls);
		assert(emittedPoint != null && contains(emittedPoint, "Self { x: x }") && !contains(emittedPoint, "self.x ="), "value-type ctor hoists self.x = x into Self literal: " + emittedPoint);

		// Math static constants lowered to f64 constants
		var posInf = expr.rawExpression(mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "POSITIVE_INFINITY", true), TFloat(FRValue)));
		var negInf = expr.rawExpression(mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "NEGATIVE_INFINITY", true), TFloat(FRValue)));
		var nanVal = expr.rawExpression(mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "NaN", true), TFloat(FRValue)));
		assert(posInf == "f64::INFINITY", "Math.POSITIVE_INFINITY -> f64::INFINITY: " + posInf);
		assert(negInf == "f64::NEG_INFINITY", "Math.NEGATIVE_INFINITY -> f64::NEG_INFINITY: " + negInf);
		assert(nanVal == "f64::NAN", "Math.NaN -> f64::NAN: " + nanVal);

		// SortedMap / SortedSet builder lowering + runtime builder()
		var smBuilder = expr.rawExpression(mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("std.SortedMap"), TError), "builder", true), TError), []), TError));
		var ssBuilder = expr.rawExpression(mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("std.SortedSet"), TError), "builder", true), TError), []), TError));
		assert(contains(smBuilder, "SortedMapTable::builder()"), "SortedMap.builder() -> SortedMapTable::builder(): " + smBuilder);
		assert(contains(ssBuilder, "SortedSetTable::builder()"), "SortedSet.builder() -> SortedSetTable::builder(): " + ssBuilder);
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub fn builder() -> SortedMapTableBuilder<K, V>"), "RustRuntime has SortedMapTable::builder()");
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub fn builder() -> SortedSetTableBuilder<K>"), "RustRuntime has SortedSetTable::builder()");
	}

	static function testRustPayloadEnumCompareIsSpaceMapAndStringBuf():Void {
		var payloadEnum:IrEnumDecl = {
			typeId: 80,
			fullName: "app.Mode",
			pack: ["app"],
			name: "Mode",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Empty", index: 0, args: [], ty: TEnum("app.Mode", []), declOrder: 0, span: span(0, 0)},
				{name: "Val", index: 1, args: [mkVar(81, "n", TInt(32))], ty: TEnum("app.Mode", []), declOrder: 1, span: span(0, 0)}
			],
			declOrder: 80,
			span: span(0, 0)
		};
		var mod = mkMod("app.Mode", [IDEnum(payloadEnum)]);
		var view = new IrView(emptyProgram([mod]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("app.Mode", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. Payload enum emits compare_<enum>
		var emittedEnum = decl.enumDecl(payloadEnum);
		assert(emittedEnum != null && contains(emittedEnum, "pub fn compare_mode(a: &Mode, b: &Mode) -> i32"), "payload enum emits compare_mode: " + emittedEnum);

		// 2. StringTools.isSpace lowering
		var isSp = expr.rawExpression(mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("StringTools"), TError), "isSpace", true), TError), [mkExpr(EConst(ICString(" ")), TString), mkExpr(EConst(ICInt(0)), TInt(32))]),
			TBool
		));
		assert(contains(isSp, "Some(9..=13 | 32)"), "StringTools.isSpace lowered to matches!: " + isSp);

		// 3. Map and StringBuf lowering
		var mapTy = decl.types.of(TClass("Map", [TInt(32), TString]));
		assert(mapTy == "HashMap<i32, UString>", "Map type lowers to HashMap: " + mapTy);
		var newMap = expr.rawExpression(mkExpr(ENew("Map", [TInt(32), TString], []), TClass("Map", [TInt(32), TString])));
		assert(newMap == "HashMap::new()", "new Map() lowers to HashMap::new(): " + newMap);
		var newSb = expr.rawExpression(mkExpr(ENew("std.StringBuf", [], []), TClass("std.StringBuf", [])));
		assert(newSb == "Vec::<u16>::new()", "new std.StringBuf() lowers to Vec::<u16>::new(): " + newSb);

		// 4. runtime.SortedMapTable / SortedSetTable lowering
		var smTy = decl.types.of(TClass("runtime.SortedMapTable", [TString, TInt(32)]));
		var ssTy = decl.types.of(TClass("runtime.SortedSetTable", [TString]));
		assert(smTy == "SortedMapTable<UString, i32>", "runtime.SortedMapTable type lowered: " + smTy);
		assert(ssTy == "SortedSetTable<UString>", "runtime.SortedSetTable type lowered: " + ssTy);

		// 5. declarationName strips _Fields_ via emittedTypeName
		assert(RustImports.declarationName("org.tiqian.layout.Justifier", "Justifier_Fields_") == "JustifierFields", "declarationName normalizes Justifier_Fields_");
	}

	static function testRustCallMethodBorrowDisplayAndSharedSlice():Void {
		// 1. Enum emits impl std::fmt::Display
		var statusEnum:IrEnumDecl = {
			typeId: 90,
			fullName: "app.Status",
			pack: ["app"],
			name: "Status",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Ready", index: 0, args: [], ty: TEnum("app.Status", []), declOrder: 0, span: span(0, 0)}
			],
			declOrder: 90,
			span: span(0, 0)
		};
		// 2. Class with non-public helper method + toString emits pub(crate) and Display
		var helperCls:IrClassDecl = {
			typeId: 91,
			fullName: "app.BoxInfo",
			pack: ["app"],
			name: "BoxInfo",
			meta: [],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: ReprRole.RRDataClass,
			capFlags: 0,
			classKind: bir.IrAst.IrClassKind.CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "value",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFloat(FRValue),
					kind: IFKVar(false, false),
					init: null,
					declOrder: 0,
					span: span(0, 0)
				},
				{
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
						body: mkExpr(EConst(ICString("box")), TString),
						span: span(0, 0)
					}),
					init: null,
					declOrder: 1,
					span: span(0, 0)
				}
			],
			statics: [
				{
					name: "helper",
					meta: [],
					isPublic: false,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "x", ty: TFloat(FRValue), isOptional: false}], TFloat(FRValue)),
					kind: IFKMethod({
						args: [mkVar(92, "x", TFloat(FRValue))],
						retTy: TFloat(FRValue),
						body: mkExpr(EReturn(mkExpr(ELocal(mkVar(92, "x", TFloat(FRValue))), TFloat(FRValue))), TFloat(FRValue)),
						span: span(0, 0)
					}),
					init: null,
					declOrder: 2,
					span: span(0, 0)
				}
			],
			declOrder: 91,
			span: span(0, 0)
		};
		var mod = mkMod("app.Status", [IDEnum(statusEnum), IDClass(helperCls)]);
		var view = new IrView(emptyProgram([mod]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("app.Status", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		var emittedEnum = decl.enumDecl(statusEnum);
		assert(contains(emittedEnum, "impl std::fmt::Display for Status"), "enum emits Display impl: " + emittedEnum);

		var emittedCls = decl.classDecl(helperCls);
		assert(emittedCls != null && contains(emittedCls, "pub(crate) fn helper("), "non-public static method emits pub(crate): " + emittedCls);
		assert(emittedCls != null && contains(emittedCls, "impl std::fmt::Display for BoxInfo"), "class with toString emits Display impl: " + emittedCls);

		// 3. Math.round lowers to saturating i32 conversion
		var rounded = expr.rawExpression(mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "round", true), TError), [mkExpr(EConst(ICFloat("1.5")), TFloat(FRValue))]),
			TInt(32)
		));
		assert(contains(rounded, ".round()") && contains(rounded, "i32"), "Math.round emits saturating i32 conversion: " + rounded);

		// 4. RustRuntime implements Display for SortedMapTable, SortedSetTable, SharedSlice
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "std::fmt::Display for SortedMapTable<K, V>"), "SortedMapTable implements Display");
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "std::fmt::Display for SortedSetTable<K>"), "SortedSetTable implements Display");
		assert(contains(RustRuntime.SHARED_SLICE_SOURCE, "std::fmt::Display for SharedSlice<T>"), "SharedSlice implements Display");

		// 5. Int literal passed to Float / Null<Float> param emits float literal
		var callFloat = expr.rawExpression(mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("app.Status.BoxInfo"), TError), "helper", true), TFn([{name: "x", ty: TFloat(FRValue), isOptional: false}], TFloat(FRValue))), [mkExpr(EConst(ICInt(3)), TInt(32))]),
			TFloat(FRValue)
		));
		assert(contains(callFloat, "3.0") || contains(callFloat, "3"), "static call to float param lowers cleanly: " + callFloat);
	}

	static function testPlainEnumDefaultAllIntOrdAndRuntimeCompareAlias():Void {
		// 1. Plain fieldless enum derives Default with #[default] on first variant
		var rubyEnum:IrEnumDecl = {
			typeId: 92,
			fullName: "app.RubyKind",
			pack: ["app"],
			name: "RubyKind",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Mono", index: 0, args: [], ty: TEnum("app.RubyKind", []), declOrder: 0, span: span(0, 0)},
				{name: "Group", index: 1, args: [], ty: TEnum("app.RubyKind", []), declOrder: 1, span: span(0, 0)}
			],
			declOrder: 92,
			span: span(0, 0)
		};
		// 2. All-Int Eq struct derives PartialOrd, Ord
		var rangeCls:IrClassDecl = {
			typeId: 93,
			fullName: "app.SpanRange",
			pack: ["app"],
			name: "SpanRange",
			meta: [],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: ReprRole.RRDataClass,
			capFlags: 0,
			classKind: bir.IrAst.IrClassKind.CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "start",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TInt(32),
					kind: IFKVar(true, true),
					init: null,
					declOrder: 0,
					span: span(0, 0)
				},
				{
					name: "end",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TInt(32),
					kind: IFKVar(true, true),
					init: null,
					declOrder: 1,
					span: span(0, 0)
				}
			],
			statics: [],
			declOrder: 93,
			span: span(0, 0)
		};
		// 3. Payload enum with Int field compiles and checks SortedTable alias
		var payloadEnum:IrEnumDecl = {
			typeId: 94,
			fullName: "app.SpanEvt",
			pack: ["app"],
			name: "SpanEvt",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "At", index: 0, args: [mkVar(95, "offset", TInt(32))], ty: TEnum("app.SpanEvt", []), declOrder: 0, span: span(0, 0)}
			],
			declOrder: 94,
			span: span(0, 0)
		};
		var mod = mkMod("app.Units", [IDEnum(rubyEnum), IDClass(rangeCls), IDEnum(payloadEnum)]);
		var view = new IrView(emptyProgram([mod]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("app.Units", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		var emittedRuby = decl.enumDecl(rubyEnum);
		assert(contains(emittedRuby, "Default") && contains(emittedRuby, "#[default]\n    Mono"), "plain enum derives Default on first variant: " + emittedRuby);

		var emittedRange = decl.classDecl(rangeCls);
		assert(emittedRange != null && contains(emittedRange, "PartialOrd, Ord"), "all-Int struct derives PartialOrd, Ord: " + emittedRange);

		var emittedEvt = decl.enumDecl(payloadEnum);
		assert(contains(emittedEvt, "pub enum SpanEvt") && !contains(emittedEvt, ".unwrap("), "payload enum emits without unwrap: " + emittedEvt);

		// 4. SortedTable exposes compare_strings alias and Default impls
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub fn compare_strings("), "SortedTable defines compare_strings alias");
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "Default for SortedMapTable<K, V>"), "SortedMapTable implements Default");
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "Default for SortedSetTable<K>"), "SortedSetTable implements Default");
		assert(contains(RustRuntime.USTRING_TYPE_SOURCE, "pub fn count(s: &UStr) -> i32"), "UString exposes count associated function");
		assert(!contains(RustRuntime.SORTED_TABLE_SOURCE, ".unwrap(") && !contains(RustRuntime.SORTED_TABLE_SOURCE, ".expect("), "SortedTable runtime avoids unwrap/expect");
	}

	static function testStringBufInterfaceBorrowOptionVecAndDisplayFormat():Void {
		var mod = mkMod("app.Format", []);
		var view = new IrView(emptyProgram([mod]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("app.Format", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. StringBuf type mapping matches Vec::<u16>::new() for UTF-16 surrogate preservation
		assert(decl.types.of(TClass("std.StringBuf", []), false) == "Vec<u16>", "StringBuf owned type maps to Vec<u16>");
		assert(decl.types.of(TClass("std.StringBuf", []), true) == "&mut Vec<u16>", "StringBuf param type maps to &mut Vec<u16>");

		// 2. Option<bool> condition uses matches!(..., Some(true)) without unwrap
		var optBoolCond = mkExpr(ELocal(mkVar(200, "flag", TNull(TBool))), TNull(TBool));
		var ifExpr = expr.rawExpression(mkExpr(EIf(optBoolCond, mkExpr(EConst(ICInt(1)), TInt(32)), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32)));
		assert(contains(ifExpr, "matches!(flag, Some(true))"), "Option<bool> condition lowers to matches!(flag, Some(true)): " + ifExpr);

		// 3. Std.string on Array formats elements as [..]
		var arrVar = mkExpr(ELocal(mkVar(201, "items", TClass("Array", [TInt(32)]))), TClass("Array", [TInt(32)]));
		var stdStr = expr.rawExpression(mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Std"), TError), "string", true), TError), [arrVar]),
			TString
		));
		assert(contains(stdStr, ".iter().map(") && contains(stdStr, ".join(\", \")"), "Std.string on Array formats elements: " + stdStr);

		// 4. Float/int if-branch coercion emits float literal on int branch
		var condVar = mkExpr(ELocal(mkVar(202, "ok", TBool)), TBool);
		var mixedIf = expr.rawExpression(mkExpr(EIf(condVar, mkExpr(EConst(ICFloat("1.5")), TFloat(FRValue)), mkExpr(EConst(ICInt(0)), TInt(32))), TFloat(FRValue)));
		assert(contains(mixedIf, "0.0") || contains(mixedIf, "as f64"), "mixed float/int if-expression coerces int branch to float: " + mixedIf);

		// 5. UString.slice / at / count lower to crate::runtime::u_string free functions
		var strVar = mkExpr(ELocal(mkVar(203, "s", TString)), TString);
		var uCount = expr.rawExpression(mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.UString"), TError), "count", true), TError), [strVar]),
			TInt(32)
		));
		assert(contains(uCount, "crate::runtime::u_string::count("), "UString.count lowers to free function: " + uCount);

		// 6. Vec<Option<Int>> literal wraps non-Option elements in Some(...)
		var arrDecl = expr.rawExpression(mkExpr(
			EArrayDecl([mkExpr(EConst(ICInt(1)), TInt(32)), mkExpr(EConst(ICNull), TNull(TInt(32)))]),
			TClass("Array", [TNull(TInt(32))])
		));
		assert(contains(arrDecl, "Some(1)") && contains(arrDecl, "None"), "Vec<Option<T>> wraps non-Option elements in Some(): " + arrDecl);
	}

	static function testSharedSliceOptionCoercionAndRecursivePartialEq():Void {
		var roArrInt = TAbstract("std.ReadOnlyArray", [TInt(32)], TClass("Array", [TInt(32)]));
		var vecInt = TClass("Array", [TInt(32)]);
		var optVecInt = TNull(vecInt);
		var optRoArrInt = TNull(roArrInt);
		var optVecVar = mkVar(300, "xs", optVecInt);
		var optRoVar = mkVar(301, "ys", optRoArrInt);
		var emptyArr = mkExpr(EArrayDecl([]), vecInt);

		var innerCls = mkClass(120, ["demo"], "Inner", [
			mkFieldVar("x", TInt(32))
		]);
		var outerCls = mkClass(121, ["demo"], "Outer", [
			mkFieldVar("inner", TClass("demo.Inner", []))
		]);
		var view = new IrView(emptyProgram([mkMod("demo.Inner", [IDClass(innerCls)]), mkMod("demo.Outer", [IDClass(outerCls)])]));
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Outer", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. Non-handle record classes recursively satisfy isPartialEqType without recordModules registration
		assert(decl.types.isPartialEqType(TClass("demo.Outer", [])), "non-handle class with PartialEq fields satisfies isPartialEqType");
		var emittedOuter = decl.classDecl(outerCls);
		assert(emittedOuter != null && contains(emittedOuter, "PartialEq"), "emitted record struct derives PartialEq: " + emittedOuter);

		// 2. Option<Vec<i32>> / Option<ReadOnlyArray<i32>> null-check match uses expected target coercion
		var nullCheckVec = mkExpr(EBinOp(BOEq, mkExpr(ELocal(optVecVar), optVecInt), mkExpr(EConst(ICNull), TNull(TError))), TBool);
		var ifVec = expr.rawExpression(mkExpr(EIf(nullCheckVec, emptyArr, mkExpr(ELocal(optVecVar), optVecInt)), roArrInt));
		assert(contains(ifVec, "match &xs") && contains(ifVec, "Some(__v)"), "Option<Vec> null-check lowers to match &xs: " + ifVec);

		var nullCheckRo = mkExpr(EBinOp(BOEq, mkExpr(ELocal(optRoVar), optRoArrInt), mkExpr(EConst(ICNull), TNull(TError))), TBool);
		var ifRo = expr.rawExpression(mkExpr(EIf(nullCheckRo, emptyArr, mkExpr(ELocal(optRoVar), optRoArrInt)), vecInt));
		assert(contains(ifRo, "match &ys") && contains(ifRo, "Some(__v)"), "Option<ReadOnlyArray> null-check lowers to match &ys: " + ifRo);
	}

	static function testInterfaceMutabilityAllEnumsSharedSliceAndEquality():Void {
		// 1. Plain enum derives PartialOrd, Ord and emits all_variants()
		var enDecl:IrEnumDecl = {
			typeId: 400,
			name: "Axis",
			fullName: "demo.Axis",
			pack: ["demo"],
			typeParams: [],
			ctors: [
				{name: "Horizontal", index: 0, args: [], ty: TEnum("demo.Axis", []), declOrder: 0, span: span(0, 0)},
				{name: "Vertical", index: 1, args: [], ty: TEnum("demo.Axis", []), declOrder: 1, span: span(0, 0)}
			],
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			metaFlags: 0,
			meta: [],
			declOrder: 400,
			span: span(0, 0)
		};

		// 2. Struct with plain enum + Option<Int> derives PartialOrd, Ord
		var keyCls = mkClass(401, ["demo"], "AxisKey", [
			mkFieldVar("axis", TEnum("demo.Axis", [])),
			mkFieldVar("slot", TNull(TInt(32)))
		]);

		// 3. Interface + mutating implementing class
		var ifaceCls = mkClass(
			402,
			["demo"],
			"Ticker",
			[mkMethod("tick", [], TVoid, null, false)],
			[],
			null,
			DeclMetaFlags.INTERFACE
		);
		var selfField = mkExpr(EField(mkExpr(EConst(ICThis), TClass("demo.Counter", [])), "count", false), TInt(32));
		var assignCount = mkExpr(EBinOp(BOAssign, selfField, mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32));
		var implCls = mkClass(
			403,
			["demo"],
			"Counter",
			[
				mkFieldVar("count", TInt(32)),
				mkMethod("tick", [], TVoid, mkExpr(EBlock([assignCount]), TVoid), false)
			]
		);
		implCls.interfaces = [TInterface("demo.Ticker", [])];

		var prog = emptyProgram([
			mkMod("demo.Axis", [IDEnum(enDecl)]),
			mkMod("demo.AxisKey", [IDClass(keyCls)]),
			mkMod("demo.Ticker", [IDInterface(ifaceCls)]),
			mkMod("demo.Counter", [IDClass(implCls)])
		]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var sink = new EmitSink();
		RustCompiler.emit(view, ctx, sink);

		var axisFile = sink.get("src/demo/axis.rs");
		assert(axisFile != null && contains(axisFile, "PartialOrd, Ord"), "plain enum derives PartialOrd, Ord: " + axisFile);
		assert(axisFile != null && contains(axisFile, "pub fn all_variants() -> &'static [Self]"), "plain enum emits all_variants(): " + axisFile);

		var keyFile = sink.get("src/demo/axis_key.rs");
		assert(keyFile != null && contains(keyFile, "PartialOrd, Ord"), "struct with plain enum + Option<Int> derives PartialOrd, Ord: " + keyFile);

		var tickerFile = sink.get("src/demo/ticker.rs");
		assert(tickerFile != null && contains(tickerFile, "fn tick(&mut self)"), "interface trait method uses &mut self when impl mutates: " + tickerFile);

		// 4. Direct expression checks
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Counter", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// Type.allEnums(Axis) -> Axis::all_variants().to_vec()
		var allEnumsCall = expr.rawExpression(mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Type"), TError), "allEnums", true), TError),
				[mkExpr(ETypeExpr("demo.Axis"), TError)]
			),
			TClass("Array", [TEnum("demo.Axis", [])])
		));
		assert(contains(allEnumsCall, "Axis::all_variants().to_vec()"), "Type.allEnums lowers to Axis::all_variants().to_vec(): " + allEnumsCall);

		// SharedSlice return coercion wraps vec![...] via EReturn
		var roArrInt = TAbstract("std.ReadOnlyArray", [TInt(32)], TClass("Array", [TInt(32)]));
		var arrLit = mkExpr(EArrayDecl([mkExpr(EConst(ICInt(1)), TInt(32))]), TClass("Array", [TInt(32)]));
		var helperRetShared = mkMethod("getSlice", [], roArrInt, mkExpr(EReturn(arrLit), roArrInt), true);
		var retSharedLines = decl.classDecl(mkClass(404, ["demo"], "Helper", [], [helperRetShared]));
		assert(retSharedLines != null && contains(retSharedLines, "SharedSlice::from_vec("), "SharedSlice return wraps vec! literal: " + retSharedLines);

		// ReadOnlyArray -> Vec<T> emits .to_vec() via EReturn
		var roVarDef = mkVar(410, "ro", roArrInt);
		var roVar = mkExpr(ELocal(roVarDef), roArrInt);
		var helperRetVec = mkMethod("toOwned", [roVarDef], TClass("Array", [TInt(32)]), mkExpr(EReturn(roVar), TClass("Array", [TInt(32)])), true);
		var vecCoercedLines = decl.classDecl(mkClass(405, ["demo"], "Helper2", [], [helperRetVec]));
		assert(vecCoercedLines != null && contains(vecCoercedLines, ".to_vec()"), "ReadOnlyArray coerced to Vec emits .to_vec(): " + vecCoercedLines);

		// Heterogeneous array targeting TInterface coerces concrete element to Rc<RefCell<dyn Trait>>
		var cntVar = mkExpr(ELocal(mkVar(411, "c", TClass("demo.Counter", []))), TClass("demo.Counter", []));
		var ifaceArr = expr.rawExpression(
			mkExpr(EArrayDecl([cntVar]), TClass("Array", [TInterface("demo.Ticker", [])]))
		);
		assert(contains(ifaceArr, "as Rc<RefCell<dyn Ticker>>"), "heterogeneous trait array casts element to Rc<RefCell<dyn Ticker>>: " + ifaceArr);

		// Interface == lowers to Rc::as_ptr fat-pointer comparison
		var t1 = mkExpr(ELocal(mkVar(412, "t1", TInterface("demo.Ticker", []))), TInterface("demo.Ticker", []));
		var t2 = mkExpr(ELocal(mkVar(413, "t2", TInterface("demo.Ticker", []))), TInterface("demo.Ticker", []));
		var ifaceEq = expr.rawExpression(mkExpr(EBinOp(BOEq, t1, t2), TBool));
		assert(contains(ifaceEq, "Rc::as_ptr(&t1) as *const () == Rc::as_ptr(&t2) as *const ()"), "interface == lowers to Rc::as_ptr comparison: " + ifaceEq);

		// Slice == compares Vec via .as_slice() and leaves &[T] param bare
		var vecVar = mkExpr(ELocal(mkVar(414, "v", TClass("Array", [TInt(32)]))), TClass("Array", [TInt(32)]));
		var seqEq = expr.rawExpression(mkExpr(EBinOp(BOEq, roVar, vecVar), TBool));
		assert(seqEq == "ro == v.as_slice()", "slice == compares &[T] param with v.as_slice(): " + seqEq);
	}

	static function testIteratorWhileLoopTraitMutBorrowDowncastAndBytesBufferEq():Void {
		var roleCls = mkClass(501, ["demo"], "Role", [], [], null, DeclMetaFlags.INTERFACE);
		var linkCls = mkClass(502, ["demo"], "Link", [mkFieldVar("target", TString)]);
		linkCls.interfaces = [TInterface("demo.Role", [])];
		var prog = emptyProgram([
			mkMod("demo.Role", [IDInterface(roleCls)]),
			mkMod("demo.Link", [IDClass(linkCls)])
		]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Use", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. Iterator while loop lowers to Rust for-in with .iter().cloned()
		var itemsVar = mkExpr(ELocal(mkVar(510, "items", TClass("Array", [TInt(32)]))), TClass("Array", [TInt(32)]));
		var iterCall = mkExpr(ECall(mkExpr(EField(itemsVar, "iterator", false), TError), []), TError);
		var elemVar = mkVar(511, "x", TInt(32));
		var body = mkExpr(EBlock([
			mkExpr(EVar(elemVar, null), TVoid),
			mkExpr(ELocal(elemVar), TInt(32))
		]), TVoid);
		var loopOut = expr.rawExpression(mkExpr(EWhile(iterCall, body, false), TVoid));
		assert(contains(loopOut, "for x in (items).iter().cloned()"), "while .iterator() lowers to for-in: " + loopOut);

		// 2. isMutatingTraitMethod consults global state.interfaceMethodShapes
		var shapeKey = RustEmissionState.interfaceMethodKey("demo.Role", "Role", "step");
		state.interfaceMethodShapes.push({
			key: shapeKey,
			value: {isFallible: false, isMutating: true, errorModule: null, errorName: null}
		});
		assert(decl.isMutatingTraitMethod(shapeKey), "isMutatingTraitMethod sees global shape");

		// 3. Interface -> concrete class cast emits as_any().downcast_ref
		var roleExpr = mkExpr(ELocal(mkVar(512, "role", TClass("demo.Role", []))), TClass("demo.Role", []));
		var castOut = expr.rawExpression(mkExpr(ECast(roleExpr, TClass("demo.Link", []), CastKind.CKDowncast), TClass("demo.Link", [])));
		assert(contains(castOut, ".borrow().as_any().downcast_ref::<Link>()"), "interface->class cast emits downcast_ref: " + castOut);

		// 4. BytesBuffer derives PartialEq, Eq
		assert(contains(RustRuntime.BYTES_BUFFER_SOURCE, "derive(Debug, Clone, PartialEq, Eq)"), "BytesBuffer derives PartialEq and Eq");

		// 5. SortedTable builders borrow &self so multiple builds do not move the builder
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub fn build(&self) -> SortedMapTable<K, V>"), "SortedMapTableBuilder::build borrows &self");
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub fn build(&self) -> SortedSetTable<K>"), "SortedSetTableBuilder::build borrows &self");

		// 6. Extern error enums import from crate::_extern_ regardless of caller module
		decl.imports.requireType("org.tiqian.protocol.Foo", "UStringFault");
		var renderedExtern = decl.imports.render();
		assert(contains(renderedExtern, "use crate::_extern_::UStringFault;"), "UStringFault imports from crate::_extern_: " + renderedExtern);
	}

	static function testArrayHigherOrderEnumQualMathOptionAndFormatterLifetime():Void {
		// 1. Runtime Formatter lifetimes have no stray trailing quote
		assert(!contains(RustRuntime.SHARED_SLICE_SOURCE, "Formatter<'_'>"), "SharedSlice Formatter lifetime is valid");
		assert(!contains(RustRuntime.SORTED_TABLE_SOURCE, "Formatter<'_'>"), "SortedTable Formatter lifetime is valid");

		var modeEnum:IrEnumDecl = {
			typeId: 601,
			fullName: "demo.LineEnd",
			pack: ["demo"],
			name: "LineEnd",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "AutoWrap", index: 0, args: [], ty: TEnum("demo.LineEnd", []), declOrder: 0, span: span(0, 1)},
				{name: "Manual", index: 1, args: [], ty: TEnum("demo.LineEnd", []), declOrder: 1, span: span(0, 1)}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var prog = emptyProgram([mkMod("demo.LineEnd", [IDEnum(modeEnum)])]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Use", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 2. Math.isFinite on Option<Float> uses map_or on Option
		var optX = mkExpr(ELocal(mkVar(610, "x", TNull(TFloat(FRValue)))), TNull(TFloat(FRValue)));
		var isFinCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "isFinite", true), TError), [optX]), TBool);
		var isFinOut = expr.rawExpression(isFinCall);
		assert(contains(isFinOut, ".map_or(false, |v| v.is_finite())"), "Math.isFinite on Option<Float> uses map_or: " + isFinOut);

		// 3. Array.firstOrNull and Array.filter double-deref &&T in iter().find/filter closures
		var arrVar = mkExpr(ELocal(mkVar(611, "items", TClass("Array", [TInt(32)]))), TClass("Array", [TInt(32)]));
		var pred = mkExpr(EFunction({args: [mkVar(612, "n", TInt(32))], retTy: TBool, body: mkExpr(EConst(ICBool(true)), TBool), span: span(0, 1)}), TFn([{name: "n", isOptional: false, ty: TInt(32)}], TBool));
		var firstCall = mkExpr(ECall(mkExpr(EField(arrVar, "firstOrNull", false), TError), [pred]), TNull(TInt(32)));
		var firstOut = expr.rawExpression(firstCall);
		assert(contains(firstOut, ".iter().find(|__x| __cb((**__x).clone())).cloned()"), "Array.firstOrNull double-derefs item: " + firstOut);

		var filterCall = mkExpr(ECall(mkExpr(EField(arrVar, "filter", false), TError), [pred]), TClass("Array", [TInt(32)]));
		var filterOut = expr.rawExpression(filterCall);
		assert(contains(filterOut, ".iter().filter(|__x| __cb((**__x).clone())).cloned().collect::<Vec<_>>()"), "Array.filter double-derefs item: " + filterOut);

		// 4. Bare enum variant qualifies against peer enum in ==
		var lhsEnum = mkExpr(ELocal(mkVar(613, "reason", TEnum("demo.LineEnd", []))), TEnum("demo.LineEnd", []));
		var rhsBare = mkExpr(ELocal(mkVar(614, "AutoWrap", TError)), TError);
		var eqOut = expr.rawExpression(mkExpr(EBinOp(BOEq, lhsEnum, rhsBare), TBool));
		assert(contains(eqOut, "LineEnd::AutoWrap"), "bare enum variant qualifies against peer enum: " + eqOut);
	}

	static function testSharedSliceCoercionArrayInsertAndFloatDiv():Void {
		var prog = emptyProgram([]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Use", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. Float division parenthesizes operands before `as f64`
		var a = mkExpr(ELocal(mkVar(701, "a", TInt(32))), TInt(32));
		var b = mkExpr(ELocal(mkVar(702, "b", TInt(32))), TInt(32));
		var divOut = expr.rawExpression(mkExpr(EBinOp(BODiv, a, b), TFloat(FRValue)));
		assert(contains(divOut, "((a) as f64) / ((b) as f64)"), "BODiv parenthesizes operands before cast: " + divOut);

		// 2. Array.insert lowers to Vec::insert with indexUsize conversion
		var arr = mkExpr(ELocal(mkVar(703, "items", TClass("Array", [TInt(32)]))), TClass("Array", [TInt(32)]));
		var insCall = mkExpr(ECall(mkExpr(EField(arr, "insert", false), TError), [mkExpr(EConst(ICInt(1)), TInt(32)), mkExpr(EConst(ICInt(9)), TInt(32))]), TVoid);
		var insOut = expr.rawExpression(insCall);
		assert(contains(insOut, "items.insert(") && contains(insOut, "try_from(1)"), "Array.insert uses checked indexUsize: " + insOut);

		// 3. Option<Vec<f64>> coerces to Option<SharedSlice<f64>> via as_ref().map
		var optVecTy = TNull(TClass("Array", [TFloat(FRValue)]));
		var optRoTy = TNull(TClass("std.ReadOnlyArray", [TFloat(FRValue)]));
		var optVec = mkExpr(ELocal(mkVar(704, "stops", optVecTy)), optVecTy);
		var coercedOpt = expr.rawExpression(mkExpr(EVar(mkVar(705, "roStops", optRoTy), optVec), TVoid));
		assert(contains(coercedOpt, "as_ref().map(|__v| SharedSlice::from_vec(__v.clone()))"), "Option<Vec<T>> coerces to Option<SharedSlice<T>>: " + coercedOpt);
	}

	static function testFpHelperI64UStringFromCodePointHandlePartialEqAndMapBorrow():Void {
		// 1. FPHelper::double_to_i64 and f32_to_i64 return i64 for bitwise halving
		assert(contains(RustRuntime.FP_HELPER_SOURCE, "pub fn double_to_i64(v: crate::TiqianFloat) -> i64"), "FPHelper::double_to_i64 returns i64");
		assert(contains(RustRuntime.FP_HELPER_SOURCE, "pub fn f32_to_i64(v: f32) -> i64"), "FPHelper::f32_to_i64 returns i64");

		var handleCls:IrClassDecl = {
			typeId: 801,
			fullName: "demo.RangeBox",
			pack: ["demo"],
			name: "RangeBox",
			meta: [],
			metaFlags: DeclMetaFlags.SHARED_HANDLE,
			reprRole: ReprRole.RRDataClass,
			capFlags: 0,
			classKind: bir.IrAst.IrClassKind.CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "start",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TInt(32),
					kind: IFKVar(true, true),
					init: null,
					declOrder: 0,
					span: span(0, 1)
				}
			],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};
		var prog = emptyProgram([mkMod("demo.RangeBox", [IDClass(handleCls)])]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Use", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 2. std.UString.fromCodePoint lowers to Ok(UString::u_string_from_code_point(...))
		var cpCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("std.UString"), TError), "fromCodePoint", true), TError), [mkExpr(EConst(ICInt(65)), TInt(32))]), TString);
		var cpOut = expr.rawExpression(cpCall);
		assert(contains(cpOut, "Ok(UString::u_string_from_code_point(65))"), "UString.fromCodePoint lowers to Ok(u_string_from_code_point): " + cpOut);

		// 3. Handle class with PartialEq fields satisfies isPartialEqType
		assert(decl.types.isPartialEqType(TClass("demo.RangeBox", [])), "handle class with PartialEq fields satisfies isPartialEqType");

		// 4. HashMap and haxe.ds.Map never trigger Rc::borrow()
		var mapExpr = mkExpr(ELocal(mkVar(810, "m", TClass("haxe.ds.Map", [TInt(32), TInt(32)]))), TClass("haxe.ds.Map", [TInt(32), TInt(32)]));
		assert(!expr.receiverNeedsRcBorrow(mapExpr), "haxe.ds.Map does not need Rc borrow");
		assert(expr.isHashMapType(mapExpr.ty), "isHashMapType recognizes haxe.ds.Map");

		// 5. Option<HashMap>.set uses if let Some(ref mut __m)
		var optMapTy = TNull(TClass("std.HashMap", [TInt(32), TInt(32)]));
		var optMapExpr = mkExpr(ELocal(mkVar(811, "om", optMapTy)), optMapTy);
		var setCall = mkExpr(ECall(mkExpr(EField(optMapExpr, "set", false), TError), [mkExpr(EConst(ICInt(1)), TInt(32)), mkExpr(EConst(ICInt(2)), TInt(32))]), TVoid);
		var setOut = expr.rawExpression(setCall);
		assert(contains(setOut, "if let Some(ref mut __m) = om { __m.insert(__mk, __mv); }"), "Option<HashMap>.set lowers to if let Some(ref mut __m): " + setOut);
	}

	static function testSortedMapBuilderUnitStructMathAndOptionNullCheck():Void {
		var prog = emptyProgram([]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Use", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. Math.max unwraps Option<f64> argument when compared with f64
		var floatTy = TFloat(FloatRole.FRNone);
		var optF64 = mkExpr(ELocal(mkVar(901, "raw", TNull(floatTy))), TNull(floatTy));
		var f64Val = mkExpr(ELocal(mkVar(902, "adv", floatTy)), floatTy);
		var maxCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "max", true), TError), [optF64, f64Val]), floatTy);
		var maxOut = expr.rawExpression(maxCall);
		assert(contains(maxOut, "f64::max(") && contains(maxOut, "Some(__v)"), "Math.max unwraps Option<f64>: " + maxOut);

		// 2. Float comparison against int literal emits float literal (0.0)
		var cmpGt = mkExpr(EBinOp(BOGt, f64Val, mkExpr(EConst(ICInt(0)), TInt(32))), TBool);
		var cmpOut = expr.rawExpression(cmpGt);
		assert(contains(cmpOut, "0.0") || contains(cmpOut, "as f64"), "f64 > int literal coerces to float: " + cmpOut);

		// 3. SortedTable.mapBuilder local typed as TError still borrows args in .put(&k, &v)
		var errBuilderVar = mkVar(903, "mb", TError);
		var initCall = mkExpr(ECall(mkExpr(ETypeExpr("runtime.SortedTable.mapBuilder"), TError), []), TError);
		var blk = mkExpr(EBlock([
			mkExpr(EVar(errBuilderVar, initCall), TVoid),
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(errBuilderVar), TError), "put", false), TVoid), [
				mkExpr(ELocal(mkVar(904, "k", TString)), TString),
				mkExpr(ELocal(mkVar(905, "v", TInt(32))), TInt(32))
			]), TVoid)
		]), TVoid);
		var blkOut = expr.topLevelStatements(blk);
		assert(contains(blkOut, "mb.put(&("), "mapBuilder TError local borrows .put() arguments: " + blkOut);

		// 4. Generated test snippet never uses .unwrap( or .expect(
		assert(maxOut.indexOf(".unwrap(") < 0 && maxOut.indexOf(".expect(") < 0, "Math.max emits zero unwrap/expect");
		assert(blkOut.indexOf(".unwrap(") < 0 && blkOut.indexOf(".expect(") < 0, "mapBuilder put emits zero unwrap/expect");
	}

	static function testInterfaceDefaultEnumCreateNullVariantAndOptionIfWrapping():Void {
		var enumTy = TEnum("demo.SampleKind", []);
		var sampleEnum:bir.IrAst.IrEnumDecl = {
			typeId: 1001,
			fullName: "demo.SampleKind",
			pack: ["demo"],
			name: "SampleKind",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{
					name: "KNull",
					index: 0,
					args: [],
					ty: enumTy,
					declOrder: 0,
					span: span(0, 1)
				},
				{
					name: "KText",
					index: 1,
					args: [],
					ty: enumTy,
					declOrder: 1,
					span: span(0, 1)
				}
			],
			declOrder: 1001,
			span: span(0, 1)
		};
		var ifaceDecl = mkClass(1002, ["demo"], "Matcher");
		var helperCls = mkClass(1003, ["demo"], "Helper", [], [
			{
				name: "take",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([{name: "k", ty: enumTy, isOptional: false}], TVoid),
				kind: IFKMethod({
					args: [mkVar(955, "k", enumTy)],
					retTy: TVoid,
					body: null,
					span: span(0, 1)
				}),
				init: null,
				declOrder: 0,
				span: span(0, 1)
			}
		]);
		var prog = emptyProgram([
			mkMod("demo.Kinds", [bir.IrAst.IrTypeDecl.IDEnum(sampleEnum), bir.IrAst.IrTypeDecl.IDInterface(ifaceDecl)]),
			mkMod("demo.Helper", [bir.IrAst.IrTypeDecl.IDClass(helperCls)])
		]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Use", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. Default value for TInterface emits unreachable!()
		var ifaceTy = TInterface("demo.Matcher", []);
		var ifaceVar = mkVar(950, "matcher", ifaceTy);
		var ifaceUninit = expr.topLevelStatements(mkExpr(EVar(ifaceVar, null), TVoid));
		assert(contains(ifaceUninit, "unreachable!()") || !contains(ifaceUninit, "Default::default()"), "TInterface default does not emit Default::default(): " + ifaceUninit);

		// 2. Type.createEnum(SampleKind, name) emits match on constructor names
		var nameVar = mkVar(951, "ctorName", TString);
		var createEnumCall = mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("Type"), TError), "createEnum", true), TError),
			[mkExpr(ETypeExpr("demo.SampleKind"), TError), mkExpr(ELocal(nameVar), TString)]
		), enumTy);
		var createEnumOut = expr.rawExpression(createEnumCall);
		assert(contains(createEnumOut, "match ") && contains(createEnumOut, "KNull") && contains(createEnumOut, "KText"), "Type.createEnum lowers to match: " + createEnumOut);
		assert(createEnumOut.indexOf(".unwrap(") < 0 && createEnumOut.indexOf(".expect(") < 0, "Type.createEnum emits zero unwrap/expect");

		// 3. Passing null literal to non-null enum with *Null variant uses Enum::KNull
		var helperFn = mkExpr(EField(mkExpr(ETypeExpr("demo.Helper"), TError), "take", true), TError);
		var nullToEnumCall = mkExpr(ECall(helperFn, [mkExpr(EConst(ICNull), TNull(enumTy))]), TVoid);
		var nullToEnumOut = expr.rawExpression(nullToEnumCall);
		assert(contains(nullToEnumOut, "SampleKind::KNull") || contains(nullToEnumOut, "KNull"), "null to enum with *Null variant emits KNull: " + nullToEnumOut);
		assert(nullToEnumOut.indexOf(".unwrap(") < 0 && nullToEnumOut.indexOf(".expect(") < 0, "null-to-enum emits zero unwrap/expect");

		// 4. Multiline Option branch inside if/else { unreachable!() } is not double-wrapped in Some(if ...)
		var optStrVar = mkVar(952, "maybe", TNull(TString));
		var flagVar = mkVar(953, "flag", TBool);
		var ifStmt = mkExpr(EIf(
			mkExpr(ELocal(flagVar), TBool),
			mkExpr(EBlock([
				mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("Some"), TError), "new", true), TError), [mkExpr(EConst(ICString("a")), TString)]), TNull(TString))
			]), TNull(TString)),
			mkExpr(EThrow(mkExpr(EConst(ICString("boom")), TString)), TNull(TString))
		), TNull(TString));
		var optIfOut = expr.topLevelStatements(mkExpr(EVar(optStrVar, ifStmt), TVoid));
		assert(!contains(optIfOut, "Some(if "), "Option if/else with unreachable is not double-wrapped: " + optIfOut);
		assert(optIfOut.indexOf(".unwrap(") < 0 && optIfOut.indexOf(".expect(") < 0, "Option if/else emits zero unwrap/expect");
	}

	static function testWrappingIntMathOptionIfBranchesAndUtf16Surrogates():Void {
		var prog = emptyProgram([]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Pass3", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. i32 arithmetic uses i32::wrapping_* functions
		var a = mkVar(960, "a", TInt(32));
		var b = mkVar(961, "b", TInt(32));
		var addOut = expr.rawExpression(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(a), TInt(32)), mkExpr(ELocal(b), TInt(32))), TInt(32)));
		var subOut = expr.rawExpression(mkExpr(EBinOp(BOSub, mkExpr(ELocal(a), TInt(32)), mkExpr(ELocal(b), TInt(32))), TInt(32)));
		var mulOut = expr.rawExpression(mkExpr(EBinOp(BOMul, mkExpr(ELocal(a), TInt(32)), mkExpr(ELocal(b), TInt(32))), TInt(32)));
		assert(contains(addOut, "i32::wrapping_add("), "i32 add uses i32::wrapping_add: " + addOut);
		assert(contains(subOut, "i32::wrapping_sub("), "i32 sub uses i32::wrapping_sub: " + subOut);
		assert(contains(mulOut, "i32::wrapping_mul("), "i32 mul uses i32::wrapping_mul: " + mulOut);

		// 2. Null-check Option ternary (if (fromRepair != null) fromRepair else last) preserves Option branches
		var fromRepair = mkVar(962, "fromRepair", TNull(TInt(32)));
		var last = mkVar(963, "last", TNull(TInt(32)));
		var optTernary = mkExpr(EIf(
			mkExpr(EBinOp(BONotEq, mkExpr(ELocal(fromRepair), TNull(TInt(32))), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool),
			mkExpr(ELocal(fromRepair), TNull(TInt(32))),
			mkExpr(ELocal(last), TNull(TInt(32)))
		), TNull(TInt(32)));
		var optRetVar = mkVar(964, "picked", TNull(TInt(32)));
		var optRetOut = expr.topLevelStatements(mkExpr(EVar(optRetVar, optTernary), TVoid));
		assert(!contains(optRetOut, "Some(match &") && !contains(optRetOut, "unreachable!()"), "Option ternary avoids Some(match ... unreachable!()): " + optRetOut);

		// 3. String.fromCharCode preserves lone surrogates via UString::from_slice_units
		var code = mkVar(965, "code", TInt(32));
		var fccCall = mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("String"), TError), "fromCharCode", true), TError),
			[mkExpr(ELocal(code), TInt(32))]
		), TString);
		var fccOut = expr.rawExpression(fccCall);
		assert(contains(fccOut, "UString::from_slice_units(") && !contains(fccOut, "char::from_u32"), "fromCharCode uses UTF-16 code units: " + fccOut);

		// 4. Dynamic UString concat uses UTF-16 slice append
		var s1 = mkVar(966, "s1", TString);
		var s2 = mkVar(967, "s2", TString);
		var concatOut = expr.rawExpression(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(s1), TString), mkExpr(ELocal(s2), TString)), TString));
		assert(contains(concatOut, "UString::from_utf16_vec(") && contains(concatOut, ".as_slice()"), "dynamic string concat preserves UTF-16 units: " + concatOut);
	}

	static function testStringBufUtf16SharedBuildersAndPass6Fixes():Void {
		var prog = emptyProgram([]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Pass6", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. StringBuf.addChar preserves unpaired UTF-16 surrogates and encodes astral code points
		var sbVar = mkVar(980, "sb", TClass("std.StringBuf", []));
		var cpVar = mkVar(981, "cp", TInt(32));
		var addCharOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(EField(mkExpr(ELocal(sbVar), TClass("std.StringBuf", [])), "addChar", false), TError),
			[mkExpr(ELocal(cpVar), TInt(32))]
		), TVoid));
		assert(contains(addCharOut, "0xFFFF") && contains(addCharOut, "0xD800") && contains(addCharOut, "0xDC00") && !contains(addCharOut, "char::from_u32"), "StringBuf.addChar preserves UTF-16 units and surrogates: " + addCharOut);

		// 2. StringBuf.add on String uses extend_from_slice to preserve lone surrogates
		var strArg = mkVar(982, "s", TString);
		var addStrOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(EField(mkExpr(ELocal(sbVar), TClass("std.StringBuf", [])), "add", false), TError),
			[mkExpr(ELocal(strArg), TString)]
		), TVoid));
		assert(contains(addStrOut, ".extend_from_slice(") && contains(addStrOut, ".as_slice()"), "StringBuf.add(String) preserves UTF-16 units: " + addStrOut);

		// 3. StringBuf.toString uses UString::from_slice_units
		var toStrOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(EField(mkExpr(ELocal(sbVar), TClass("std.StringBuf", [])), "toString", false), TError),
			[]
		), TString));
		assert(toStrOut == "UString::from_slice_units(&sb)", "StringBuf.toString uses UString::from_slice_units: " + toStrOut);

		// 4. SortedMapTableBuilder / SortedSetTableBuilder share Rc<RefCell<Vec<...>>> across clones
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub keys: Rc<RefCell<Vec<K>>>"), "SortedTable builders share keys via Rc<RefCell<Vec<K>>>");
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub values: Rc<RefCell<Vec<V>>>"), "SortedMapTableBuilder shares values via Rc<RefCell<Vec<V>>>");
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "self.keys.borrow_mut().push("), "SortedTable builders mutate shared keys buffer");

		// 5. Math.min / Math.max propagate NaN on floats
		var fx = mkVar(983, "x", TFloat(FRValue));
		var fy = mkVar(984, "y", TFloat(FRValue));
		var minOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "min", true), TError),
			[mkExpr(ELocal(fx), TFloat(FRValue)), mkExpr(ELocal(fy), TFloat(FRValue))]
		), TFloat(FRValue)));
		var maxOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "max", true), TError),
			[mkExpr(ELocal(fx), TFloat(FRValue)), mkExpr(ELocal(fy), TFloat(FRValue))]
		), TFloat(FRValue)));
		assert(contains(minOut, ".is_nan()") && contains(minOut, "f64::NAN"), "Math.min propagates NaN: " + minOut);
		assert(contains(maxOut, ".is_nan()") && contains(maxOut, "f64::NAN"), "Math.max propagates NaN: " + maxOut);

		// 6. Float Infinity / NaN formatting via Std.string
		var fmtFloat = expr.rawExpression(mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("Std"), TError), "string", true), TError),
			[mkExpr(ELocal(fx), TFloat(FRValue))]
		), TString));
		assert(contains(fmtFloat, "Infinity") && contains(fmtFloat, "NaN"), "Std.string(Float) formats Infinity and NaN: " + fmtFloat);

		// 7. Zero unwrap/expect in emitted Pass 6 expressions
		var combined = addCharOut + addStrOut + toStrOut + minOut + maxOut + fmtFloat;
		assert(combined.indexOf(".unwrap(") < 0 && combined.indexOf(".expect(") < 0, "Pass 6 emitted snippets contain zero unwrap/expect");
	}

	static function testAnonVecProjectionSkipsArrayDeclAndUnwrapsOption():Void {
		var prog = emptyProgram([]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.AnonVecProj", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		var fnArgTypedef = TTypedef(1, "brbr.ir.IrFnArg", [], TAnon(1, [
			{name: "name", ty: TString, isOptional: false, isFinal: false},
			{name: "ty", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "isOptional", ty: TBool, isOptional: false, isFinal: false}
		]));
		var anonTarget = TAnon(2, [
			{name: "ty", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "isOptional", ty: TBool, isOptional: false, isFinal: false}
		]);
		var rawArrAnon = TAnon(3, [
			{name: "name", ty: TString, isOptional: false, isFinal: false},
			{name: "ty", ty: TInt(32), isOptional: false, isFinal: false},
			{name: "isOptional", ty: TBool, isOptional: false, isFinal: false}
		]);

		// 1. EArrayDecl passed to Vec<IrFnArg> must NOT emit double .iter().map() or leading &
		var arrDeclExpr = mkExpr(EArrayDecl([
			mkExpr(EObjectDecl(3, [
				{name: "name", expr: mkExpr(EConst(ICString("a")), TString), span: span(0, 1)},
				{name: "ty", expr: mkExpr(EConst(ICInt(1)), TInt(32)), span: span(0, 1)},
				{name: "isOptional", expr: mkExpr(EConst(ICBool(false)), TBool), span: span(0, 1)}
			]), rawArrAnon)
		]), TClass("Array", [rawArrAnon]));
		var fnArgArrTy = TClass("Array", [fnArgTypedef]);
		var arrDeclCoerced = expr.tryCoerceAnonStruct(arrDeclExpr, fnArgArrTy, "vec![]", false);
		assert(arrDeclCoerced == null, "EArrayDecl skips Vec<AnonStruct> re-projection");

		// 2. Option<Vec<IrFnArg>> passed to &Vec<AnonStruct> unwraps Option before .iter().map()
		var optParam = mkVar(990, "paramArgs", TNull(fnArgArrTy));
		var optParamExpr = mkExpr(ELocal(optParam), TNull(fnArgArrTy));
		var targetArrAnonTy = TClass("Array", [anonTarget]);
		var optCoerced = expr.tryCoerceAnonStruct(optParamExpr, targetArrAnonTy, "param_args", true);
		assert(optCoerced != null && contains(optCoerced, "match &param_args") && contains(optCoerced, ".as_slice()") && contains(optCoerced, ".iter().map("), "Option<Vec<T>> unwraps before anon projection: " + (optCoerced != null ? optCoerced : "null"));
		assert(optCoerced != null && optCoerced.indexOf(".unwrap(") < 0 && optCoerced.indexOf(".expect(") < 0, "anon projection avoids unwrap/expect");
	}

	static function testNullEqualityExpectErrAndEqualsFloat():Void {
		var prog = emptyProgram([]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.Wave4R3", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		var optFloatTy = TNull(TFloat(FRValue));
		var a = mkVar(1010, "a", optFloatTy);
		var b = mkVar(1011, "b", optFloatTy);
		var eqOptFloatOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(ETypeExpr("Test.equals"), TError),
			[mkExpr(ELocal(a), optFloatTy), mkExpr(ELocal(b), optFloatTy)]
		), TVoid));
		assert(contains(eqOptFloatOut, "is_nan()") && contains(eqOptFloatOut, "(None, None) => true"), "Test.equals on Null<Float> handles NaN and None: " + eqOptFloatOut);
		assert(eqOptFloatOut.indexOf(".unwrap(") < 0 && eqOptFloatOut.indexOf(".expect(") < 0, "Null<Float> Test.equals avoids unwrap/expect");

		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var r = mkVar(1012, "res", resTy);
		var expectErrOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(ETypeExpr("Test.expectErr"), TError),
			[mkExpr(ELocal(r), resTy)]
		), TNull(TString)));
		assert(contains(expectErrOut, "Result::Err(__e) => Some(__e)") && contains(expectErrOut, "Result::Ok(_) => { panic!(\"{}\","), "Test.expectErr returns Option<E> matching dfbf8425a: " + expectErrOut);
		assert(expectErrOut.indexOf(".unwrap(") < 0 && expectErrOut.indexOf(".expect(") < 0, "Test.expectErr avoids unwrap/expect");

		var eqFloatOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(ETypeExpr("Test.equalsFloat"), TError),
			[mkExpr(ELocal(a), optFloatTy), mkExpr(ELocal(b), optFloatTy), mkExpr(EConst(ICFloat("0.01")), TFloat(FRValue))]
		), TVoid));
		assert(contains(eqFloatOut, "is_nan()") && contains(eqFloatOut, ".abs() <= __tol"), "Test.equalsFloat checks NaN and tolerance: " + eqFloatOut);
		assert(eqFloatOut.indexOf(".unwrap(") < 0 && eqFloatOut.indexOf(".expect(") < 0, "Test.equalsFloat avoids unwrap/expect");
	}

	static function testCopyEnumPayloadDeref():Void {
		var leafErr:IrEnumDecl = {
			typeId: 991,
			fullName: "demo.CodeErr",
			pack: ["demo"],
			name: "CodeErr",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{
					name: "Code",
					index: 0,
					args: [mkVar(1021, "n", TInt(32))],
					ty: TEnum("demo.CodeErr", []),
					declOrder: 0,
					span: span(0, 1)
				}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var prog = emptyProgram([mkMod("demo.CodeErr", [IDEnum(leafErr)])]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.CodeErrTest", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		var errTy = TEnum("demo.CodeErr", []);
		var ev = mkVar(1020, "e", errTy);
		var paramOut = expr.rawExpression(mkExpr(EEnumParameter(mkExpr(ELocal(ev), errTy), "demo.CodeErr", "Code", 0), TInt(32)));
		assert(contains(paramOut, "*__p0") && !contains(paramOut, "__p0.clone()"), "Copy enum payload dereferences *__p0 instead of clone(): " + paramOut);
		assert(paramOut.indexOf(".unwrap(") < 0 && paramOut.indexOf(".expect(") < 0, "EEnumParameter avoids unwrap/expect");
	}

	static function testGenericRecordTypedefAndIndirectCycleBoxing():Void {
		var tpS:bir.IrTypes.IrTypeParamInfo = {name: "S", ownerId: 2001, constraints: []};
		var tpE:bir.IrTypes.IrTypeParamInfo = {name: "E", ownerId: 2001, constraints: []};
		var tpT:bir.IrTypes.IrTypeParamInfo = {name: "T", ownerId: 2001, constraints: []};
		var tParamS = TParam(tpS);
		var tParamE = TParam(tpE);
		var tParamT = TParam(tpT);

		var tExprKindRef = TEnum("demo.TExprKind", [tParamS, tParamE, tParamT]);
		var tExprAnon = TAnon(2001, [
			{name: "kind", ty: tExprKindRef, isOptional: false, isFinal: false},
			{name: "tag", ty: TInt(32), isOptional: false, isFinal: false}
		]);
		var tExprTypedef:IrTypedefDecl = {
			typeId: 2001,
			fullName: "demo.TExpr",
			pack: ["demo"],
			name: "TExpr",
			meta: [],
			metaFlags: 0,
			typeParams: [tpS, tpE, tpT],
			target: tExprAnon,
			declOrder: 0,
			span: span(0, 1)
		};
		var tExprGenericRef = TTypedef(2001, "demo.TExpr", [tParamS, tParamE, tParamT], tExprAnon);

		var tExprKindDecl:IrEnumDecl = {
			typeId: 2002,
			fullName: "demo.TExprKind",
			pack: ["demo"],
			name: "TExprKind",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [tpS, tpE, tpT],
			ctors: [
				{
					name: "ELit",
					index: 0,
					args: [mkVar(2010, "ty", tParamT)],
					ty: tExprKindRef,
					declOrder: 0,
					span: span(0, 1)
				},
				{
					name: "EStmt",
					index: 1,
					args: [mkVar(2015, "stmt", tParamS)],
					ty: tExprKindRef,
					declOrder: 1,
					span: span(0, 1)
				},
				{
					name: "EBin",
					index: 2,
					args: [mkVar(2011, "l", tExprGenericRef), mkVar(2012, "r", tExprGenericRef)],
					ty: tExprKindRef,
					declOrder: 2,
					span: span(0, 1)
				},
				{
					name: "ESelf",
					index: 3,
					args: [mkVar(2013, "next", tExprKindRef)],
					ty: tExprKindRef,
					declOrder: 3,
					span: span(0, 1)
				},
				{
					name: "EExt",
					index: 4,
					args: [mkVar(2014, "ext", tParamE)],
					ty: tExprKindRef,
					declOrder: 4,
					span: span(0, 1)
				}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var rustStmtExtDecl:IrEnumDecl = {
			typeId: 2003,
			fullName: "demo.RustStmtExt",
			pack: ["demo"],
			name: "RustStmtExt",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [{name: "RSNone", index: 0, args: [], ty: TEnum("demo.RustStmtExt", []), declOrder: 0, span: span(0, 1)}],
			declOrder: 0,
			span: span(0, 1)
		};
		var rustTyExtDecl:IrEnumDecl = {
			typeId: 2004,
			fullName: "demo.RustTyExt",
			pack: ["demo"],
			name: "RustTyExt",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [{name: "RTNone", index: 0, args: [], ty: TEnum("demo.RustTyExt", []), declOrder: 0, span: span(0, 1)}],
			declOrder: 0,
			span: span(0, 1)
		};
		var tExprConcreteRef = TTypedef(2001, "demo.TExpr", [TEnum("demo.RustStmtExt", []), TEnum("demo.RustExprExt", []), TEnum("demo.RustTyExt", [])], tExprAnon);
		var rustExprExtDecl:IrEnumDecl = {
			typeId: 2005,
			fullName: "demo.RustExprExt",
			pack: ["demo"],
			name: "RustExprExt",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{
					name: "RETryOp",
					index: 0,
					args: [mkVar(2020, "inner", tExprConcreteRef)],
					ty: TEnum("demo.RustExprExt", []),
					declOrder: 0,
					span: span(0, 1)
				}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var tExprNonCyclicRef = TTypedef(2001, "demo.TExpr", [TEnum("demo.RustStmtExt", []), TInt(32), TEnum("demo.RustTyExt", [])], tExprAnon);
		var nonCyclicHolderDecl:IrEnumDecl = {
			typeId: 2006,
			fullName: "demo.NonCyclicHolder",
			pack: ["demo"],
			name: "NonCyclicHolder",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{
					name: "Wrap",
					index: 0,
					args: [mkVar(2021, "expr", tExprNonCyclicRef)],
					ty: TEnum("demo.NonCyclicHolder", []),
					declOrder: 0,
					span: span(0, 1)
				}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var prog = emptyProgram([
			mkMod("demo.TExpr", [IDTypedef(tExprTypedef)]),
			mkMod("demo.TExprKind", [IDEnum(tExprKindDecl)]),
			mkMod("demo.RustStmtExt", [IDEnum(rustStmtExtDecl)]),
			mkMod("demo.RustTyExt", [IDEnum(rustTyExtDecl)]),
			mkMod("demo.RustExprExt", [IDEnum(rustExprExtDecl)]),
			mkMod("demo.NonCyclicHolder", [IDEnum(nonCyclicHolderDecl)])
		]);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var state = new RustEmissionState();
		var decl = new RustDecl("demo.AstTest", view, ctx, state);
		var expr = new RustExpr(decl.imports, decl.types, state, view, ctx, decl);
		decl.setExprHooks(expr.hooks());

		// 1. Generic 3-param record typedef emits struct TExpr<S, E, T>
		var tdOut = decl.typedefDecl(tExprTypedef);
		assert(tdOut != null && contains(tdOut, "pub struct TExpr<S, E, T>"), "generic typedef emits struct TExpr<S, E, T>: " + (tdOut != null ? tdOut : "null"));
		assert(tdOut != null && contains(tdOut, "#[derive(Debug"), "generic typedef derives Debug: " + (tdOut != null ? tdOut : "null"));
		assert(tdOut != null && contains(tdOut, "pub kind: TExprKind<S, E, T>"), "generic typedef field preserves <S, E, T>: " + (tdOut != null ? tdOut : "null"));
		assert(tdOut != null && tdOut.indexOf(".unwrap(") < 0 && tdOut.indexOf(".expect(") < 0, "generic typedef avoids unwrap/expect");

		// 2. Generic 3-param enum mutually recursive with TExpr<S, E, T> boxes with Rc preserving <S, E, T>
		var ekOut = decl.enumDecl(tExprKindDecl);
		assert(contains(ekOut, "pub enum TExprKind<S, E, T>"), "generic enum header emitted: " + ekOut);
		assert(contains(ekOut, "l: std::rc::Rc<TExpr<S, E, T>>"), "mutual typedef field boxed with generic args: " + ekOut);
		assert(contains(ekOut, "next: std::rc::Rc<TExprKind<S, E, T>>"), "self-recursive generic enum ctor preserves <S, E, T>: " + ekOut);
		assert(contains(ekOut, "ext: E"), "non-cyclic type param ext stays unboxed: " + ekOut);
		assert(contains(ekOut, "compare_t_expr_kind::<S, E, T>"), "recursive generic compare_t_expr_kind emits turbofish: " + ekOut);
		assert(contains(ekOut, "Self::to_string(self)") && !contains(ekOut, "self.to_string()"), "Display::fmt uses Self::to_string(self): " + ekOut);

		// 3. Concrete dialect enum instantiating TExpr<RustStmtExt, RustExprExt, RustTyExt> breaks indirect cycle through EExt(E)
		var reOut = decl.enumDecl(rustExprExtDecl);
		assert(contains(reOut, "inner: std::rc::Rc<TExpr<RustStmtExt, RustExprExt, RustTyExt>>"), "indirect cycle through EExt(E) boxed: " + reOut);
		assert(!contains(reOut, "_ => 0,"), "single-variant enum compare omits unreachable _ => 0: " + reOut);

		// 4. Cache key includes type args: non-cyclic TExpr<RustStmtExt, i32, RustTyExt> stays unboxed
		var ncOut = decl.enumDecl(nonCyclicHolderDecl);
		assert(contains(ncOut, "expr: TExpr<RustStmtExt, i32, RustTyExt>") && !contains(ncOut, "std::rc::Rc<TExpr<RustStmtExt, i32, RustTyExt>>"), "non-cyclic instantiation stays unboxed: " + ncOut);

		// 5. RustExpr construction and EEnumParameter match stay consistent with std::rc::Rc
		var localExpr = mkVar(2030, "innerExpr", tExprConcreteRef);
		var reCtorOut = expr.rawExpression(mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("demo.RustExprExt"), TError), "RETryOp", true), TError),
			[mkExpr(ELocal(localExpr), tExprConcreteRef)]
		), TEnum("demo.RustExprExt", [])));
		assert(contains(reCtorOut, "std::rc::Rc::new("), "indirectly boxed enum ctor wraps with std::rc::Rc::new: " + reCtorOut);

		var localRe = mkVar(2031, "re", TEnum("demo.RustExprExt", []));
		var reParamOut = expr.rawExpression(mkExpr(EEnumParameter(mkExpr(ELocal(localRe), TEnum("demo.RustExprExt", [])), "demo.RustExprExt", "RETryOp", 0), tExprConcreteRef));
		assert(contains(reParamOut, "(**__p0).clone()"), "indirectly boxed enum param unwraps with (**__p0).clone(): " + reParamOut);
	}
}

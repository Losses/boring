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
 * DeadInitializerMatchFusion, LoopCounterGuard, ParenFold, decls, expressions,
 * enums/match, handles, std.Result, and full RustCompiler crate emission.
 */
class RustBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		testTypes();
		testShapes();
		testConversions();
		testParenFold();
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
			passed = passed + 1;
		} else {
			failed = failed + 1;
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

	static final INT32:IrType = TInt(32);
	static final F64:IrType = TFloat(FRValue);
	static final ANY:IrType = TError;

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
		body:IrExpr,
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

		assert(types.of(INT32) == "u32" || types.of(INT32) == "i32", "RustType TInt maps to integer");
		assert(types.of(TBool) == "bool", "RustType TBool maps to bool");
		assert(types.of(TString) == "String" || types.of(TString) == "UString", "RustType TString maps to string");
		assert(contains(types.of(TNull(INT32)), "Option<"), "RustType TNull wraps Option");
		assert(contains(types.of(TClass("Array", [INT32])), "Vec<"), "RustType Array maps to Vec");
		assert(RustType.isStdResultEnum("std.Result"), "RustType.isStdResultEnum");
		assert(RustType.shortNameOf("foo.bar.Baz") == "Baz", "RustType.shortNameOf");
		assert(types.isPartialEqType(INT32), "TInt is PartialEq");
		assert(types.isEqType(INT32), "TInt is Eq");
		assert(types.isHashType(INT32), "TInt is Hash");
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
		assert(contains(oi, "i64::from") && !contains(oi, " as "), "ofInt zero as");

		var f2u = RustConversions.floatToU32("f");
		assert(contains(f2u, "match f64::from(f)") && !contains(f2u, " as "), "floatToU32 saturating match");
	}

	static function testParenFold():Void {
		assert(ParenFold.strip("((x))") == "(x)", "ParenFold peels doubled parens");
		assert(ParenFold.strip("a + b") == "a + b", "ParenFold leaves bare expr unchanged");
	}

	static function testDeadInitializerMatchFusion():Void {
		var view = new IrView(emptyProgram());
		var v = mkVar(1, "x", INT32, true);
		var init = mkExpr(EVar(v, mkExpr(EConst(ICInt(0)), INT32)), TVoid);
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
		assert(lmh.isIntType(INT32), "LivenessMoveHost isIntType");
	}

	static function testDeclEmission():Void {
		var cls = mkClass(
			1,
			["app"],
			"Point",
			[mkFieldVar("x", INT32), mkFieldVar("y", INT32)],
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
		var add = mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICInt(2)), INT32), mkExpr(EConst(ICInt(3)), INT32)), INT32);
		assert(expr.rawExpression(add) == "2 + 3", "RustExpr emits addition");

		// String concat
		var concat = mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICString("hi ")), TString), mkExpr(EConst(ICString("rust")), TString)), TString);
		assert(contains(expr.rawExpression(concat), "format!"), "RustExpr emits string concat");

		// Math lowering
		var mathAbs = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), ANY), "abs", true), ANY), [mkExpr(EConst(ICFloat("-1.5")), F64)]),
			F64
		);
		assert(contains(expr.rawExpression(mathAbs), ".abs()"), "RustExpr lowers Math.abs");

		// Array push lowering
		var arrVar = mkVar(10, "items", TClass("Array", [INT32]), true);
		var push = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(arrVar), arrVar.ty), "push", false), ANY), [mkExpr(EConst(ICInt(42)), INT32)]),
			TVoid
		);
		assert(expr.rawExpression(push) == "{ let __push_v = 42; items.push(__push_v); }", "RustExpr lowers Array.push");

		// Cast lowering via RustConversions (zero `as`)
		var castExpr = mkExpr(ECast(mkExpr(EConst(ICFloat("3.7")), F64), INT32, CKNumericConvert), INT32);
		var castOut = expr.rawExpression(castExpr);
		assert(!contains(castOut, " as "), "RustExpr numeric cast avoids `as`");

		// Int64 lowering
		var i64 = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("haxe.Int64"), ANY), "ofInt", true), ANY), [mkExpr(EConst(ICInt(7)), INT32)]),
			ANY
		);
		assert(contains(expr.rawExpression(i64), "i64::from("), "RustExpr lowers Int64.ofInt");

		// Bytes.alloc lowering
		var bytesAlloc = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("haxe.io.Bytes"), ANY), "alloc", true), ANY), [mkExpr(EConst(ICInt(16)), INT32)]),
			ANY
		);
		assert(contains(expr.rawExpression(bytesAlloc), "vec![0u8;"), "RustExpr lowers Bytes.alloc");

		// Control flow: range for
		var loopVar = mkVar(11, "i", INT32);
		var rangeFor = mkExpr(ERangeFor(loopVar, mkExpr(EConst(ICInt(0)), INT32), mkExpr(EConst(ICInt(5)), INT32), mkExpr(EBlock([]), TVoid)), TVoid);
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
				{name: "Rgb", index: 1, args: [mkVar(20, "r", INT32)], ty: TEnum("app.Color", []), declOrder: 1, span: span(0, 2)}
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
						values: [mkExpr(EField(mkExpr(ETypeExpr("app.Color"), ANY), "Red", true), TEnum("app.Color", []))],
						body: mkExpr(EConst(ICInt(1)), INT32),
						span: span(0, 3)
					}
				],
				mkExpr(EConst(ICInt(0)), INT32),
				true
			),
			INT32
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
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Result"), ANY), "Ok", true), ANY), [mkExpr(EConst(ICInt(10)), INT32)]),
			TEnum("std.Result", [INT32, TString])
		);
		assert(expr.rawExpression(okCall) == "Ok(10)", "RustExpr lowers Result.Ok");

		var errCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Result"), ANY), "Err", true), ANY), [mkExpr(EConst(ICString("bad")), TString)]),
			TEnum("std.Result", [INT32, TString])
		);
		assert(contains(expr.rawExpression(errCall), "Err(UString::from(\"bad\"))"), "RustExpr lowers Result.Err");

		var resVar = mkVar(30, "r", TEnum("std.Result", [INT32, TString]));
		var unwrapOrCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(resVar), resVar.ty), "unwrapOr", false), ANY), [mkExpr(EConst(ICInt(0)), INT32)]),
			INT32
		);
		assert(expr.rawExpression(unwrapOrCall) == "r.unwrap_or(0)", "RustExpr lowers Result.unwrapOr safely");

		var optVar = mkVar(31, "opt", TNull(INT32));
		var isNone = mkExpr(EBinOp(BOEq, mkExpr(ELocal(optVar), optVar.ty), mkExpr(EConst(ICNull), TNull(INT32))), TBool);
		assert(expr.rawExpression(isNone) == "opt.is_none()", "RustExpr lowers == null to .is_none()");

		var isSome = mkExpr(EBinOp(BONotEq, mkExpr(ELocal(optVar), optVar.ty), mkExpr(EConst(ICNull), TNull(INT32))), TBool);
		assert(expr.rawExpression(isSome) == "opt.is_some()", "RustExpr lowers != null to .is_some()");
	}

	static function testHandles():Void {
		var hCls = mkClass(3, ["app"], "SharedNode", [mkFieldVar("value", INT32)], [], null, DeclMetaFlags.SHARED_HANDLE);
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
			[mkFieldVar("x", INT32), mkFieldVar("y", INT32)],
			[],
			null,
			DeclMetaFlags.DATA_CLASS
		);
		var mainBody = mkExpr(
			EBlock([
				mkExpr(
					ECall(
						mkExpr(EField(mkExpr(ETypeExpr("std.Console"), ANY), "log", true), ANY),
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
			mkExpr(ECast(mkExpr(EConst(ICFloat("1.2")), F64), INT32, CKNumericConvert), INT32),
			mkExpr(EArray(mkExpr(ELocal(mkVar(40, "a", TClass("Array", [INT32]))), TClass("Array", [INT32])), mkExpr(EConst(ICInt(0)), INT32)), INT32),
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(mkVar(41, "s", TString)), TString), "charAt", false), ANY), [mkExpr(EConst(ICInt(0)), INT32)]), TString)
		];
		for (s in samples) {
			var out = expr.rawExpression(s);
			assert(!contains(out, ".unwrap("), "no .unwrap() in emitted expr: " + out);
			assert(!contains(out, ".expect("), "no .expect( in emitted expr: " + out);
		}
	}

	static function testTiqianSyntaxRegressions():Void {
		var boxCls = mkClass(10, ["app"], "Box", [mkFieldVar("idx", INT32)], [], null, 0);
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
		assert(expr.rawExpression(mkExpr(EConst(ICFloat(".001")), F64)) == "0.001", "leading dot float normalized");
		assert(expr.rawExpression(mkExpr(EConst(ICFloat("-.5")), F64)) == "-0.5", "negative leading dot float normalized");
		assert(expr.rawExpression(mkExpr(EConst(ICFloat("+.25")), F64)) == "+0.25", "positive leading dot float normalized");

		// 2. EReturn unwrapped in var init and binop (pipeline sortedBy)
		var itemV = mkVar(50, "item", TClass("app.Box", []));
		var retIdx = mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(itemV), itemV.ty), "idx", false), INT32)), INT32);
		var varInit = expr.rawExpression(mkExpr(EBlock([mkExpr(EVar(mkVar(51, "curK", INT32), retIdx), TVoid)]), TVoid));
		assert(!contains(varInit, "return "), "EReturn unwrapped in var init: " + varInit);
		var cmpExpr = expr.rawExpression(mkExpr(EBinOp(BOGt, retIdx, mkExpr(EConst(ICInt(0)), INT32)), TBool));
		assert(!contains(cmpExpr, "return "), "EReturn unwrapped in binop: " + cmpExpr);

		// 3. Nullable field match wrapped in parens before binary ops
		var optBoxTy = TNull(TClass("app.Box", []));
		var optBoxV = mkVar(52, "parent", optBoxTy);
		var optIdx = mkExpr(EField(mkExpr(ELocal(optBoxV), optBoxTy), "idx", false), INT32);
		var optAdd = expr.rawExpression(mkExpr(EBinOp(BOAdd, optIdx, mkExpr(EConst(ICInt(1)), INT32)), INT32));
		assert(contains(optAdd, "(match parent") && contains(optAdd, ") + 1"), "nullable field match parenthesized before +: " + optAdd);
		var optEq = expr.rawExpression(mkExpr(EBinOp(BOEq, optIdx, mkExpr(EConst(ICInt(2)), INT32)), TBool));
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
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Fs"), ANY), "makeDirs", true), ANY), [mkExpr(EConst(ICString("out")), TString)]),
			resTy
		);
		var fsOut = expr.rawExpression(mkDirs);
		assert(!contains(fsOut, "let _ =") && contains(fsOut, "Fs::make_dirs("), "Result-returning Fs.makeDirs not discarded: " + fsOut);
	}

	static function testRustValueTypeCtorAndFloatSpecials():Void {
		var xVar = mkVar(70, "x", INT32);
		var thisValVar = mkVar(71, "this", TClass("app.Point", []));
		var ctorBody = mkExpr(EBlock([
			mkExpr(EBinOp(BOAssign, mkExpr(EField(mkExpr(ELocal(thisValVar), thisValVar.ty), "x", false), INT32), mkExpr(ELocal(xVar), INT32)), INT32)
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
			ty: TFn([{name: "x", ty: INT32, isOptional: false}], TVoid),
			kind: IFKMethod({
				args: [xVar],
				retTy: TVoid,
				body: ctorBody,
				span: span(0, 0)
			}),
			init: null,
			span: span(0, 0)
		};
		var pointCls = mkClass(72, ["app"], "Point", [mkFieldVar("x", INT32), ctorField], []);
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
		var posInf = expr.rawExpression(mkExpr(EField(mkExpr(ETypeExpr("Math"), ANY), "POSITIVE_INFINITY", true), F64));
		var negInf = expr.rawExpression(mkExpr(EField(mkExpr(ETypeExpr("Math"), ANY), "NEGATIVE_INFINITY", true), F64));
		var nanVal = expr.rawExpression(mkExpr(EField(mkExpr(ETypeExpr("Math"), ANY), "NaN", true), F64));
		assert(posInf == "f64::INFINITY", "Math.POSITIVE_INFINITY -> f64::INFINITY: " + posInf);
		assert(negInf == "f64::NEG_INFINITY", "Math.NEGATIVE_INFINITY -> f64::NEG_INFINITY: " + negInf);
		assert(nanVal == "f64::NAN", "Math.NaN -> f64::NAN: " + nanVal);

		// SortedMap / SortedSet builder lowering + runtime builder()
		var smBuilder = expr.rawExpression(mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("std.SortedMap"), ANY), "builder", true), ANY), []), ANY));
		var ssBuilder = expr.rawExpression(mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("std.SortedSet"), ANY), "builder", true), ANY), []), ANY));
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
				{name: "Val", index: 1, args: [mkVar(81, "n", INT32)], ty: TEnum("app.Mode", []), declOrder: 1, span: span(0, 0)}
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
			ECall(mkExpr(EField(mkExpr(ETypeExpr("StringTools"), ANY), "isSpace", true), ANY), [mkExpr(EConst(ICString(" ")), TString), mkExpr(EConst(ICInt(0)), INT32)]),
			TBool
		));
		assert(contains(isSp, "Some(9..=13 | 32)"), "StringTools.isSpace lowered to matches!: " + isSp);

		// 3. Map and StringBuf lowering
		var mapTy = decl.types.of(TClass("Map", [INT32, TString]));
		assert(mapTy == "HashMap<i32, UString>", "Map type lowers to HashMap: " + mapTy);
		var newMap = expr.rawExpression(mkExpr(ENew("Map", [INT32, TString], []), TClass("Map", [INT32, TString])));
		assert(newMap == "HashMap::new()", "new Map() lowers to HashMap::new(): " + newMap);
		var newSb = expr.rawExpression(mkExpr(ENew("std.StringBuf", [], []), TClass("std.StringBuf", [])));
		assert(newSb == "String::new()", "new std.StringBuf() lowers to String::new(): " + newSb);

		// 4. runtime.SortedMapTable / SortedSetTable lowering
		var smTy = decl.types.of(TClass("runtime.SortedMapTable", [TString, INT32]));
		var ssTy = decl.types.of(TClass("runtime.SortedSetTable", [TString]));
		assert(smTy == "SortedMapTable<UString, i32>", "runtime.SortedMapTable type lowered: " + smTy);
		assert(ssTy == "SortedSetTable<UString>", "runtime.SortedSetTable type lowered: " + ssTy);

		// 5. declarationName strips _Fields_ via emittedTypeName
		assert(RustImports.declarationName("org.tiqian.layout.Justifier", "Justifier_Fields_") == "JustifierFields", "declarationName normalizes Justifier_Fields_");
	}
}

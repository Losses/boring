package brbr.targets.rust;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.EmitSink;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;
import brbr.targets.rust.ast.RustPrinterDecl;
import brbr.targets.rust.ast.RustPrinterExpr;
import brbr.targets.rust.ast.RustPrinterStmt;
import brbr.targets.rust.ast.RustPrinterType;
import brbr.targets.rust.lower.RustAstPipeline;
import brbr.targets.rust.lower.RustLowerControl;
import brbr.targets.rust.lower.RustLowerType;

/**
 * Comprehensive unit + E2E emission test suite for `brbr.targets.rust`.
 *
 * Exercises `RustCompiler`, `RustAstPipeline`, `RustLower*`, AST transform
 * passes, `RustPrinter*`, `RustImports`, `RustConversions`, `RustShapeParse`,
 * `RustRuntime`, `RustSymbols`, `RustStaticCompound`,
 * `DeadInitializerMatchFusion`, and `LoopCounterGuard`.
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
		testOwnershipAndHandles();
		testDeclEmission();
		testExprEmission();
		testEnumsAndMatch();
		testStdResultAndOption();
		testCompilerMultiModuleEmission();
		testStaticCompoundAndSymbols();
		testZeroForbiddenUnwraps();
		testMultiCatchTryDispatch();
		testPlainEnumOrdAndAllVariants();
		testInterfaceMutabilityInference();
		testGenericRecordTypedefAndCycleBoxing();
		testRuntimeShimsAndSource();
		testControlFlowLowering();
		testBinaryMainEntryAndCargoToml();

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
			start: 0,
			end: 0,
			line: line,
			col: 1
		};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, line:Int = 1):IrExpr {
		return {
			kind: kind,
			ty: ty,
			floatRole: FRValue,
			useMode: UMRead,
			span: span(0, line)
		};
	}

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = false):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			floatRole: FRValue,
			useMode: UMRead,
			isMutable: isMutable,
			isCaptured: false,
			isInout: false,
			span: span(0, 1)
		};
	}

	static function emptyProgram(?modules:Array<IrModule>):IrProgram {
		return {
			formatVersion: 1,
			mainModule: null,
			mainType: null,
			modules: modules == null ? [] : modules
		};
	}

	static function mkMod(name:String, decls:Array<IrTypeDecl>, ?imports:Array<String>):IrModule {
		return {
			name: name,
			filePath: StringTools.replace(name, ".", "/") + ".hx",
			fileIdx: 0,
			imports: imports == null ? [] : imports,
			dataTables: [],
			decls: decls,
			span: span(0, 1)
		};
	}

	static function mkCtx(?outDir:String, ?defines:Array<{key:String, value:String}>):CompileContext {
		return new CompileContext(
			{
				targetName: "rust",
				outDir: outDir == null ? "/tmp/brbr-rust-test" : outDir,
				sourceRoots: []
			},
			defines == null ? [] : defines
		);
	}

	static function mkClass(
		id:Int,
		pack:Array<String>,
		name:String,
		fields:Array<IrField>,
		?statics:Array<IrField>,
		?ctor:IrField,
		metaFlags:Int = 0
	):IrClassDecl {
		var full = pack.length > 0 ? pack.join(".") + "." + name : name;
		return {
			typeId: id,
			fullName: full,
			pack: pack,
			name: name,
			meta: [],
			metaFlags: metaFlags,
			classKind: CKNormal,
			reprRole: RRPlainClass,
			capFlags: 0,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: ctor,
			fields: fields,
			statics: statics == null ? [] : statics,
			declOrder: id,
			span: span(0, 1)
		};
	}

	static function mkMethod(
		name:String,
		args:Array<IrVar>,
		retTy:IrType,
		?body:IrExpr,
		isStatic:Bool = false,
		isPublic:Bool = true
	):IrField {
		var fnArgs:Array<bir.IrTypes.IrFnArg> = [];
		for (a in args) {
			fnArgs.push({name: a.name, ty: a.ty, isOptional: false});
		}
		return {
			name: name,
			meta: [],
			ty: TFn(fnArgs, retTy),
			kind: IFKMethod({
				args: args,
				retTy: retTy,
				body: body,
				span: span(0, 1)
			}),
			init: null,
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			declOrder: 0,
			span: span(0, 1)
		};
	}

	static function mkFieldVar(name:String, ty:IrType, isPublic:Bool = true, isStatic:Bool = false, ?init:IrExpr):IrField {
		return {
			name: name,
			meta: [],
			ty: ty,
			kind: IFKVar(false, false),
			init: init,
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			declOrder: 0,
			span: span(0, 1)
		};
	}

	static function lowerTypeStr(ty:IrType, ?view:IrView):String {
		var v = view == null ? new IrView(emptyProgram()) : view;
		var ownership = SymbolOwnershipTable.buildFromIrView(v, TTRust);
		var lt = new RustLowerType(v, ownership);
		return RustPrinterType.printType(lt.lowerType(ty, false));
	}

	static function emitModSrc(mod:IrModule, ?extraMods:Array<IrModule>):String {
		var mods:Array<IrModule> = [mod];
		if (extraMods != null) {
			for (em in extraMods) {
				mods.push(em);
			}
		}
		var view = new IrView(emptyProgram(mods));
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTRust);
		var planBuilder = new EmitPlanBuilder(TTRust, "src", null, false);
		for (m in mods) {
			planBuilder.addModule(m.name, false, "src/" + m.name + ".rs");
		}
		var plan = planBuilder.build();
		return RustCompiler.emitModuleViaTast(mod, view, ownership, plan);
	}

	static function emitExprSrc(expr:IrExpr, ?extraMods:Array<IrModule>):String {
		var mods:Array<IrModule> = extraMods == null ? [] : extraMods.copy();
		var cls = mkClass(999, ["test"], "ExprHost", [], [
			mkMethod("run", [], expr.ty, mkExpr(EBlock([mkExpr(EReturn(expr), TVoid)]), TVoid), true)
		]);
		mods.push(mkMod("test.ExprHost", [IDClass(cls)]));
		var view = new IrView(emptyProgram(mods));
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTRust);
		var ctx = RustAstPipeline.buildDeclCtx(view, ownership);
		return RustPrinterExpr.printRootExpr(ctx.lowerExpr(expr));
	}

	static function emitStmtSrc(stmt:IrExpr, ?extraMods:Array<IrModule>):String {
		var mods:Array<IrModule> = extraMods == null ? [] : extraMods.copy();
		var cls = mkClass(998, ["test"], "StmtHost", [], [
			mkMethod("run", [], TVoid, mkExpr(EBlock([stmt]), TVoid), true)
		]);
		mods.push(mkMod("test.StmtHost", [IDClass(cls)]));
		var view = new IrView(emptyProgram(mods));
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTRust);
		var ctx = RustAstPipeline.buildDeclCtx(view, ownership);
		var stmts = ctx.lowerStmts(stmt);
		return RustPrinterStmt.printBlockToString(stmts);
	}

	static function emitCrate(modules:Array<IrModule>, ?defines:Array<{key:String, value:String}>):EmitSink {
		var view = new IrView(emptyProgram(modules));
		var ctx = mkCtx("/tmp/brbr-qc-rust", defines);
		var sink = new EmitSink();
		RustCompiler.emit(view, ctx, sink);
		return sink;
	}

	static function testTypes():Void {
		assert(lowerTypeStr(TInt(32)) == "i32", "RustLowerType TInt(32) maps to i32");
		assert(lowerTypeStr(TInt(64)) == "i64", "RustLowerType TInt(64) maps to i64");
		assert(lowerTypeStr(TBool) == "bool", "RustLowerType TBool maps to bool");
		assert(lowerTypeStr(TString) == "String", "RustLowerType TString maps to String");
		assert(contains(lowerTypeStr(TNull(TInt(32))), "Option<i32>"), "RustLowerType TNull wraps Option<i32>");
		assert(contains(lowerTypeStr(TClass("Array", [TInt(32)])), "Vec<i32>"), "RustLowerType Array maps to Vec<i32>");
		assert(contains(lowerTypeStr(TFloat(FRValue)), "f64") || contains(lowerTypeStr(TFloat(FRValue)), "f32"), "RustLowerType TFloat maps to float");
		assert(RustLowerType.isStdResultEnum("std.Result"), "RustLowerType.isStdResultEnum");
		assert(!RustLowerType.isStdResultEnum("app.Other"), "RustLowerType.isStdResultEnum rejects non-Result");
		assert(RustLowerType.shortNameOf("foo.bar.Baz") == "Baz", "RustLowerType.shortNameOf");
		assert(RustLowerType.isCopyType(CoreAst.int32Type()), "i32 is Copy");
		assert(RustLowerType.isCopyType(CoreAst.boolType()), "bool is Copy");
		assert(!RustLowerType.isCopyType(CoreAst.stringType()), "String is not Copy");
		assert(lowerTypeStr(TClass("haxe.io.Bytes", [])) == "Vec<u8>", "Bytes lowers to Vec<u8>");
		assert(lowerTypeStr(TVoid) == "()", "TVoid lowers to unit");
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
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
		var fnBody = mkExpr(EBlock([
			mkExpr(EVar(mkVar(1, "acc", TInt(32), false), mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
			mkExpr(EVar(mkVar(2, "ro", TInt(32), true), mkExpr(EConst(ICInt(42)), TInt(32))), TVoid),
			mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(1, "acc", TInt(32), false)), TInt(32)), mkExpr(ELocal(mkVar(2, "ro", TInt(32), true)), TInt(32))), TInt(32))), TVoid)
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
		var mod:IrModule = {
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
		var view = new IrView(emptyProgram([mod]));
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTRust);
		var planBuilder = new EmitPlanBuilder(TTRust, "out", null, false);
		planBuilder.addModule("pipe_demo", false, "src/pipe_demo.rs");
		var plan = planBuilder.build();
		var tastProg = RustCompiler.emitProgramViaTast(view, ownership, plan);
		assert(tastProg.files.length == 1, "RustAstPipeline emits 1 file");
		var rustSrc = RustPrinterDecl.printFile(tastProg.files[0]);
		assert(contains(rustSrc, "pub struct Calc"), "RustAstPipeline emits struct Calc");
		assert(contains(rustSrc, "fn sum()"), "RustAstPipeline emits fn sum");
		assert(contains(rustSrc, "let acc: i32 = 0;"), "RustMutInferPass keeps read-only acc immutable");
		assert(contains(rustSrc, "let ro: i32 = 42;"), "RustMutInferPass clears spurious mut on ro");
		assert(contains(rustSrc, "let mut items: Vec<i32> = Vec::with_capacity(3);"), "RustMutInferPass + RustVecOptPass emit Vec::with_capacity(3): " + rustSrc);
		assert(contains(rustSrc, "pub fn build_vec(s: &String)") && contains(rustSrc, "let owned: String = s.clone();"), "RustBorrowRewritePass borrows pub static s: &String and keeps required clone: " + rustSrc);
		assert(contains(rustSrc, "pub const CALC_MAX_ITEMS: i32 = 64;"), "RustConstPromotePass emits pub const CALC_MAX_ITEMS: " + rustSrc);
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
		assert(RustImports.declarationName("org.tiqian.layout.Justifier", "Justifier_Fields_") == "JustifierFields", "declarationName normalizes Justifier_Fields_");
	}

	static function testOwnershipAndHandles():Void {
		var hCls = mkClass(3, ["app"], "SharedNode", [mkFieldVar("value", TInt(32))], [], null, DeclMetaFlags.SHARED_HANDLE);
		var mod = mkMod("app.SharedNode", [IDClass(hCls)]);
		var view = new IrView(emptyProgram([mod]));
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTRust);
		var lt = new RustLowerType(view, ownership);
		lt.registerPlainClassHandle("app.SharedNode");
		assert(lt.isPlainClassHandle("app.SharedNode"), "registerPlainClassHandle marks handle class");
		var code = emitModSrc(mod);
		assert(contains(code, "struct SharedNode"), "handle class emits struct SharedNode");
		assert(contains(code, "pub value: i32"), "handle class emits value field");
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
		var code = emitModSrc(mod);
		assert(contains(code, "pub struct Point"), "RustAstPipeline emits pub struct Point");
		assert(contains(code, "pub x: i32"), "RustAstPipeline emits pub x: i32");
		assert(contains(code, "pub y: i32"), "RustAstPipeline emits pub y: i32");
		assert(contains(code, "PartialEq"), "DATA_CLASS derives PartialEq");
		assert(contains(code, "Clone, Debug"), "DATA_CLASS derives Clone, Debug");
	}

	static function testExprEmission():Void {
		// Arithmetic & constants
		var add = mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICInt(2)), TInt(32)), mkExpr(EConst(ICInt(3)), TInt(32))), TInt(32));
		var addOut = emitExprSrc(add);
		assert(contains(addOut, "2") && contains(addOut, "3") && contains(addOut, "+"), "emits integer addition: " + addOut);

		// String concat
		var concat = mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICString("hi ")), TString), mkExpr(EConst(ICString("rust")), TString)), TString);
		var concatOut = emitExprSrc(concat);
		assert(contains(concatOut, "format!"), "emits string concat with format!: " + concatOut);

		// Math lowering
		var mathAbs = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TError), "abs", true), TError), [mkExpr(EConst(ICFloat("-1.5")), TFloat(FRValue))]),
			TFloat(FRValue)
		);
		var absOut = emitExprSrc(mathAbs);
		assert(contains(absOut, ".abs()"), "lowers Math.abs: " + absOut);

		// Array push lowering
		var arrVar = mkVar(10, "items", TClass("Array", [TInt(32)]), true);
		var push = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(arrVar), arrVar.ty), "push", false), TError), [mkExpr(EConst(ICInt(42)), TInt(32))]),
			TVoid
		);
		var pushOut = emitExprSrc(push);
		assert(contains(pushOut, "items.push(42)"), "lowers Array.push: " + pushOut);

		// Int64 lowering
		var i64 = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("haxe.Int64"), TError), "ofInt", true), TError), [mkExpr(EConst(ICInt(7)), TInt(32))]),
			TError
		);
		var i64Out = emitExprSrc(i64);
		assert(contains(i64Out, "7") && !contains(i64Out, ".unwrap("), "lowers Int64.ofInt without unwrap: " + i64Out);

		// Bytes.alloc lowering
		var bytesAlloc = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("haxe.io.Bytes"), TError), "alloc", true), TError), [mkExpr(EConst(ICInt(16)), TInt(32))]),
			TError
		);
		var baOut = emitExprSrc(bytesAlloc);
		assert(!contains(baOut, ".unwrap(") && contains(baOut, "16"), "lowers Bytes.alloc safely: " + baOut);

		// Range for
		var loopVar = mkVar(11, "i", TInt(32));
		var rangeFor = mkExpr(ERangeFor(loopVar, mkExpr(EConst(ICInt(0)), TInt(32)), mkExpr(EConst(ICInt(5)), TInt(32)), mkExpr(EBlock([]), TVoid)), TVoid);
		var loopOut = emitStmtSrc(rangeFor);
		assert(contains(loopOut, "for i in 0..5"), "emits range for loop: " + loopOut);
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
		var enCode = emitModSrc(mod);
		assert(contains(enCode, "pub enum Color"), "emits pub enum Color: " + enCode);
		assert(contains(enCode, "Red"), "emits Red variant: " + enCode);
		assert(contains(enCode, "Rgb"), "emits Rgb variant: " + enCode);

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
		var swOut = emitExprSrc(sw, [mod]);
		assert(contains(swOut, "match "), "emits match on enum: " + swOut);
		assert(contains(swOut, "Color::Red"), "emits Color::Red pattern: " + swOut);
	}

	static function testStdResultAndOption():Void {
		var okCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Result"), TError), "Ok", true), TError), [mkExpr(EConst(ICInt(10)), TInt(32))]),
			TEnum("std.Result", [TInt(32), TString])
		);
		var okOut = emitExprSrc(okCall);
		assert(contains(okOut, "Ok(10)"), "lowers Result.Ok: " + okOut);

		var resVar = mkVar(30, "r", TEnum("std.Result", [TInt(32), TString]));
		var unwrapOrCall = mkExpr(
			ECall(mkExpr(EField(mkExpr(ELocal(resVar), resVar.ty), "unwrapOr", false), TError), [mkExpr(EConst(ICInt(0)), TInt(32))]),
			TInt(32)
		);
		var uoOut = emitExprSrc(unwrapOrCall);
		assert(contains(uoOut, "r.unwrap_or(0)") || contains(uoOut, "unwrap_or"), "lowers Result.unwrapOr safely: " + uoOut);

		var optVar = mkVar(31, "opt", TNull(TInt(32)));
		var isNone = mkExpr(EBinOp(BOEq, mkExpr(ELocal(optVar), optVar.ty), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool);
		var noneOut = emitExprSrc(isNone);
		assert(contains(noneOut, "opt == None") || contains(noneOut, "opt.is_none()"), "lowers == null to None/is_none: " + noneOut);

		var isSome = mkExpr(EBinOp(BONotEq, mkExpr(ELocal(optVar), optVar.ty), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool);
		var someOut = emitExprSrc(isSome);
		assert(contains(someOut, "opt != None") || contains(someOut, "opt.is_some()"), "lowers != null to None/is_some: " + someOut);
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
		var sink = emitCrate(
			[
				mkMod("app.Point", [IDClass(ptCls)]),
				mkMod("app.Main", [IDClass(mainCls)], ["app.Point"])
			],
			[{key: "rust-package-name", value: "brbr_qc_rust"}]
		);

		assert(RustCompiler.backend().name == "rust", "RustCompiler.backend().name == rust");
		assert(sink.contains("Cargo.toml"), "emits Cargo.toml");
		assert(sink.contains("src/lib.rs"), "emits src/lib.rs");
		assert(sink.contains("src/main.rs"), "emits src/main.rs");
		assert(sink.contains("src/app/mod.rs"), "emits src/app/mod.rs");
		assert(sink.contains("src/app/point.rs"), "emits src/app/point.rs");
		assert(sink.contains("src/app/main.rs"), "emits src/app/main.rs");

		var cargoToml = sink.get("Cargo.toml");
		assert(cargoToml != null && contains(cargoToml, 'name = "brbr_qc_rust"'), "Cargo.toml has crate name");
		assert(cargoToml != null && contains(cargoToml, "[[bin]]"), "Cargo.toml has [[bin]] when main exists");
		var libRs = sink.get("src/lib.rs");
		assert(libRs != null && contains(libRs, "pub mod app;"), "lib.rs declares pub mod app");
		var mainApp = sink.get("src/app/main.rs");
		assert(mainApp != null && contains(mainApp, "use crate::app::point::*;"), "sibling module import emitted: " + mainApp);
		assert(sink.contains("src/runtime/mod.rs"), "emits demand-driven src/runtime/mod.rs");
		assert(sink.contains("src/runtime/console.rs"), "emits demand-driven src/runtime/console.rs");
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
		var samples:Array<IrExpr> = [
			mkExpr(ECast(mkExpr(EConst(ICFloat("1.2")), TFloat(FRValue)), TInt(32), CKNumericConvert), TInt(32)),
			mkExpr(EArray(mkExpr(ELocal(mkVar(40, "a", TClass("Array", [TInt(32)]))), TClass("Array", [TInt(32)])), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32)),
			mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(mkVar(41, "s", TString)), TString), "charAt", false), TError), [mkExpr(EConst(ICInt(0)), TInt(32))]), TString)
		];
		for (s in samples) {
			var out = emitExprSrc(s);
			assert(!contains(out, ".unwrap("), "no .unwrap() in emitted expr: " + out);
			assert(!contains(out, ".expect("), "no .expect( in emitted expr: " + out);
		}
	}

	static function testMultiCatchTryDispatch():Void {
		var e1 = mkVar(70, "errStr", TString);
		var e2 = mkVar(71, "errInt", TInt(32));
		var tryExpr = mkExpr(ETry(
			mkExpr(EBlock([mkExpr(EThrow(mkExpr(EConst(ICString("boom")), TString)), TVoid)]), TVoid),
			[
				{local: e1, body: mkExpr(EBlock([]), TVoid), span: span(0, 2)},
				{local: e2, body: mkExpr(EBlock([]), TVoid), span: span(0, 3)}
			]
		), TVoid);
		var out = emitStmtSrc(tryExpr);
		assert(contains(out, "std::panic::catch_unwind"), "multi-catch uses catch_unwind: " + out);
		assert(contains(out, "downcast_ref::<String>()"), "multi-catch dispatches String clause: " + out);
		assert(contains(out, "} else if let Some(err_int) = __panic_payload.downcast_ref::<i32>()"), "multi-catch dispatches i32 clause: " + out);
		assert(contains(out, "std::panic::resume_unwind(__panic_payload)"), "multi-catch resumes unmatched panic: " + out);

		var singleCatch = mkExpr(ETry(
			mkExpr(EBlock([]), TVoid),
			[{local: e1, body: mkExpr(EBlock([]), TVoid), span: span(0, 4)}]
		), TVoid);
		var sOut = emitStmtSrc(singleCatch);
		assert(contains(sOut, "std::panic::catch_unwind"), "single-catch uses catch_unwind: " + sOut);
		assert(contains(sOut, "downcast_ref::<String>()"), "single-catch downcasts String: " + sOut);
	}

	static function testPlainEnumOrdAndAllVariants():Void {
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
		var keyCls = mkClass(401, ["demo"], "AxisKey", [
			mkFieldVar("axis", TEnum("demo.Axis", [])),
			mkFieldVar("slot", TNull(TInt(32)))
		]);
		var sink = emitCrate([
			mkMod("demo.Axis", [IDEnum(enDecl)]),
			mkMod("demo.AxisKey", [IDClass(keyCls)])
		]);
		var axisFile = sink.get("src/demo/axis.rs");
		assert(axisFile != null && contains(axisFile, "PartialOrd, Ord"), "plain enum derives PartialOrd, Ord");
		assert(axisFile != null && contains(axisFile, "pub fn all_variants() -> &'static [Self]"), "plain enum emits all_variants()");
		assert(axisFile != null && contains(axisFile, "&[Axis::Horizontal, Axis::Vertical]"), "all_variants() uses static slice literal");
		assert(axisFile != null && !contains(axisFile, "&vec!["), "all_variants() does not return dangling &vec![]");
		var keyFile = sink.get("src/demo/axis_key.rs");
		assert(keyFile != null && contains(keyFile, "PartialOrd, Ord"), "struct with plain enum + Option<Int> derives PartialOrd, Ord");
		assert(keyFile != null && contains(keyFile, "use crate::demo::axis::*;"), "AxisKey imports sibling demo::axis");
	}

	static function testInterfaceMutabilityInference():Void {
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

		var sink = emitCrate([
			mkMod("demo.Ticker", [IDInterface(ifaceCls)]),
			mkMod("demo.Counter", [IDClass(implCls)])
		]);
		var tickerFile = sink.get("src/demo/ticker.rs");
		assert(tickerFile != null && contains(tickerFile, "fn tick(&mut self)"), "interface trait method uses &mut self when impl mutates: " + tickerFile);
		var counterFile = sink.get("src/demo/counter.rs");
		assert(counterFile != null && contains(counterFile, "impl Ticker for Counter"), "Counter implements Ticker trait");
	}

	static function testGenericRecordTypedefAndCycleBoxing():Void {
		var tpS:IrTypeParamInfo = {name: "S", ownerId: 2001, constraints: []};
		var tpT:IrTypeParamInfo = {name: "T", ownerId: 2001, constraints: []};
		var tParamS = TParam(tpS);
		var tParamT = TParam(tpT);

		var nodeRef = TEnum("demo.Node", [tParamS, tParamT]);
		var nodeDecl:IrEnumDecl = {
			typeId: 2002,
			fullName: "demo.Node",
			pack: ["demo"],
			name: "Node",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [tpS, tpT],
			ctors: [
				{name: "Leaf", index: 0, args: [mkVar(2010, "val", tParamT)], ty: nodeRef, declOrder: 0, span: span(0, 1)},
				{name: "Branch", index: 1, args: [mkVar(2011, "next", nodeRef), mkVar(2012, "tag", tParamS)], ty: nodeRef, declOrder: 1, span: span(0, 1)}
			],
			declOrder: 0,
			span: span(0, 1)
		};
		var mod = mkMod("demo.Node", [IDEnum(nodeDecl)]);
		var out = emitModSrc(mod);
		assert(contains(out, "pub enum Node<S, T>"), "generic enum emits Node<S, T>: " + out);
		assert(contains(out, "Box<Node<S, T>>"), "self-recursive generic enum boxes next: " + out);
		assert(!contains(out, ".unwrap(") && !contains(out, ".expect("), "generic enum avoids unwrap/expect");
	}

	static function testRuntimeShimsAndSource():Void {
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub fn builder() -> SortedMapTableBuilder<K, V>"), "RustRuntime has SortedMapTable::builder()");
		assert(contains(RustRuntime.SORTED_TABLE_SOURCE, "pub fn builder() -> SortedSetTableBuilder<K>"), "RustRuntime has SortedSetTable::builder()");
		assert(contains(RustRuntime.USTRING_TYPE_SOURCE, "UString"), "RustRuntime defines UString");
		assert(contains(RustRuntime.CONSOLE_SOURCE, "Console"), "RustRuntime defines Console shim");
		assert(contains(RustRuntime.TEST_SOURCE, "Test"), "RustRuntime defines Test shim");
	}

	static function testControlFlowLowering():Void {
		var xVar = mkVar(80, "x", TInt(32), true);
		var whileExpr = mkExpr(EWhile(
			mkExpr(EBinOp(BOLt, mkExpr(ELocal(xVar), TInt(32)), mkExpr(EConst(ICInt(10)), TInt(32))), TBool),
			mkExpr(EBlock([
				mkExpr(EBinOp(BOAssign, mkExpr(ELocal(xVar), TInt(32)), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(xVar), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))), TInt(32))
			]), TVoid),
			false
		), TVoid);
		var wOut = emitStmtSrc(whileExpr);
		assert(contains(wOut, "while x < 10"), "emits while loop condition: " + wOut);

		var ifExpr = mkExpr(EIf(
			mkExpr(EConst(ICBool(true)), TBool),
			mkExpr(EConst(ICInt(1)), TInt(32)),
			mkExpr(EConst(ICInt(2)), TInt(32))
		), TInt(32));
		var ifOut = emitExprSrc(ifExpr);
		assert(contains(ifOut, "if true") && contains(ifOut, "else"), "emits if-else expression: " + ifOut);

		var testCls = mkClass(900, ["demo"], "SampleTest", [], [
			mkMethod("testOne", [], TVoid, mkExpr(EBlock([]), TVoid), true)
		]);
		testCls.meta = [{name: ":test", params: []}];
		var tOut = emitModSrc(mkMod("demo.SampleTest", [IDClass(testCls)]));
		assert(contains(tOut, "#[cfg(test)]"), "emits #[cfg(test)] module: " + tOut);
	}

	static function testBinaryMainEntryAndCargoToml():Void {
		var mainCls = mkClass(950, ["demo"], "Runner", [], [
			mkMethod("main", [], TVoid, mkExpr(EBlock([]), TVoid), true)
		]);
		var sink = emitCrate(
			[mkMod("demo.Runner", [IDClass(mainCls)])],
			[{key: "rust-package-name", value: "demo_app"}]
		);
		assert(sink.contains("src/main.rs"), "emits src/main.rs for Runner.main");
		var mainRs = sink.get("src/main.rs");
		assert(mainRs != null && contains(mainRs, "demo_app::demo::runner::Runner::main();"), "main.rs calls Runner::main()");
		var cargo = sink.get("Cargo.toml");
		assert(cargo != null && contains(cargo, 'name = "demo_app"'), "Cargo.toml has demo_app package name");
		assert(cargo != null && contains(cargo, "[[bin]]"), "Cargo.toml declares [[bin]]");
		assert(!sink.contains("__extern__.rs"), "does not emit __extern__.rs");

		var pkgSink = emitCrate(
			[mkMod("demo.Lib", [IDClass(mkClass(951, ["demo"], "Lib", [], []))])],
			[{key: "package-name", value: "custom_pkg"}, {key: "package-license", value: "Apache-2.0"}]
		);
		var pkgCargo = pkgSink.get("Cargo.toml");
		assert(pkgCargo != null && contains(pkgCargo, 'name = "custom_pkg"'), "Cargo.toml honors -D package-name");
		assert(pkgCargo != null && contains(pkgCargo, 'license = "Apache-2.0"'), "Cargo.toml honors -D package-license");
	}
}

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
import brbr.targets.rust.ast.RustPrintContext;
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
		testArrayIndexAssignAutoGrows();
		testStaticArrayBorrowNoClone();
		testPerfCloneElision();
		testClosureBorrowPass();
		testStringBareCloneSkipsLocalBorrow();
		testMutParamByValCallsSkipMutRef();
		testBorrowedStrParamsScopedInBlocks();
		testMutRefParamMoveClosureSafety();
		testMathFloatWidenExtSymmetry();
		testTryCatchPanicNonLocalControlFlow();
		testCloneReusedStringArgsInInitComplete();
		testRustAuditDefectRegressions();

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
		return RustPrinterExpr.printRootExpr(RustPrintContext.create(), ctx.lowerExpr(expr));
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
		return RustPrinterStmt.printBlockToString(RustPrintContext.create(), stmts);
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
		var rustSrc = RustPrinterDecl.printFile(RustPrintContext.create(), tastProg.files[0]);
		assert(contains(rustSrc, "pub struct Calc"), "RustAstPipeline emits struct Calc");
		assert(contains(rustSrc, "fn sum()"), "RustAstPipeline emits fn sum");
		assert(contains(rustSrc, "let acc: i32 = 0;"), "RustMutInferPass keeps read-only acc immutable");
		assert(contains(rustSrc, "let ro: i32 = 42;"), "RustMutInferPass clears spurious mut on ro");
		assert(contains(rustSrc, "let mut items: Vec<i32> = Vec::with_capacity(3);"), "RustMutInferPass + RustVecOptPass emit Vec::with_capacity(3): " + rustSrc);
		assert(contains(rustSrc, "pub fn build_vec(s: &str)") && contains(rustSrc, "let owned: String = s.to_string();"), "RustBorrowRewritePass borrows pub static s: &str and converts clone to to_string: " + rustSrc);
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
		assert(contains(code, "Clone") && contains(code, "Debug") && contains(code, "Copy"), "DATA_CLASS derives Clone, Copy, Debug");
	}

	static function testExprEmission():Void {
		// Arithmetic & constants
		var add = mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICInt(2)), TInt(32)), mkExpr(EConst(ICInt(3)), TInt(32))), TInt(32));
		var addOut = emitExprSrc(add);
		assert(contains(addOut, "2") && contains(addOut, "3") && (contains(addOut, "+") || contains(addOut, "wrapping_add")), "emits integer addition: " + addOut);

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
			[
				{key: "package-name", value: "custom_pkg"},
				{key: "package-version", value: "0.0.0-staging.e9c60d6"},
				{key: "package-license", value: "Apache-2.0"}
			]
		);
		var pkgCargo = pkgSink.get("Cargo.toml");
		assert(pkgCargo != null && contains(pkgCargo, 'name = "custom_pkg"'), "Cargo.toml honors -D package-name");
		assert(pkgCargo != null && contains(pkgCargo, 'version = "0.0.0-staging.e9c60d6"'), "Cargo.toml honors -D package-version");
		assert(pkgCargo != null && contains(pkgCargo, 'license = "Apache-2.0"'), "Cargo.toml honors -D package-license");
	}

	static function testArrayIndexAssignAutoGrows():Void {
		var nullArrTy = TClass("Array", [TNull(TString)]);
		var nullArrVar = mkVar(960, "slots", nullArrTy, true);
		var idxVar = mkVar(961, "i", TInt(32));
		var nullBody = mkExpr(EBlock([
			mkExpr(EVar(nullArrVar, mkExpr(EArrayDecl([]), nullArrTy)), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(EArray(mkExpr(ELocal(nullArrVar), nullArrTy), mkExpr(ELocal(idxVar), TInt(32))), TNull(TString)), mkExpr(EConst(ICNull), TNull(TString))), TNull(TString))
		]), TVoid);
		var intArrTy = TClass("Array", [TInt(32)]);
		var intArrVar = mkVar(962, "nums", intArrTy, true);
		var intBody = mkExpr(EBlock([
			mkExpr(EVar(intArrVar, mkExpr(EArrayDecl([]), intArrTy)), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(EArray(mkExpr(ELocal(intArrVar), intArrTy), mkExpr(ELocal(idxVar), TInt(32))), TInt(32)), mkExpr(EConst(ICInt(42)), TInt(32))), TInt(32))
		]), TVoid);
		var objTy = TClass("demo.Item", []);
		var objArrTy = TClass("Array", [objTy]);
		var objArrVar = mkVar(963, "items", objArrTy, true);
		var itemVar = mkVar(964, "item", objTy);
		var objBody = mkExpr(EBlock([
			mkExpr(EVar(objArrVar, mkExpr(EArrayDecl([]), objArrTy)), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(EArray(mkExpr(ELocal(objArrVar), objArrTy), mkExpr(ELocal(idxVar), TInt(32))), objTy), mkExpr(ELocal(itemVar), objTy)), objTy)
		]), TVoid);
		var cls = mkClass(965, ["demo"], "GrowDemo", [], [
			mkMethod("fillNull", [idxVar], TVoid, nullBody, true),
			mkMethod("fillInt", [idxVar], TVoid, intBody, true),
			mkMethod("fillObj", [idxVar, itemVar], TVoid, objBody, true)
		]);
		var src = emitModSrc(mkMod("demo.GrowDemo", [IDClass(cls)]));
		assert(contains(src, "while slots.len() < __assign_idx { slots.push(None); }"), "nullable Vec index assign auto-grows with None: " + src);
		assert(contains(src, "slots.push(__assign_val);"), "nullable Vec index assign pushes value: " + src);
		assert(contains(src, "nums.resize_with(__assign_idx, Default::default);"), "default Vec index assign auto-grows with Default::default: " + src);
		assert(contains(src, "if __assign_idx == items.len() {"), "non-Default Vec index assign appends at len without requiring Default: " + src);
	}

	static function testStaticArrayBorrowNoClone():Void {
		var intArrTy = TClass("Array", [TInt(32)]);
		var idxVar = mkVar(970, "idx", TInt(32));
		var staticInit = mkExpr(EArrayDecl([
			mkExpr(EConst(ICInt(10)), TInt(32)),
			mkExpr(EConst(ICInt(20)), TInt(32)),
			mkExpr(EConst(ICInt(30)), TInt(32))
		]), intArrTy);
		var staticField = mkFieldVar("UNITS", intArrTy, true, true, staticInit);
		staticField.isFinal = true;
		var staticRef = mkExpr(EField(mkExpr(ETypeExpr("demo.StaticArrDemo"), TError), "UNITS", true), intArrTy);
		var lenBody = mkExpr(EReturn(mkExpr(EField(staticRef, "length", false), TInt(32))), TVoid);
		var idxBody = mkExpr(EReturn(mkExpr(EArray(staticRef, mkExpr(ELocal(idxVar), TInt(32))), TInt(32))), TVoid);
		var cls = mkClass(971, ["demo"], "StaticArrDemo", [], [
			mkMethod("getLen", [], TInt(32), lenBody, true),
			mkMethod("getAt", [idxVar], TInt(32), idxBody, true)
		]);
		cls.statics.unshift(staticField);
		var mod = mkMod("demo.StaticArrDemo", [IDClass(cls)]);
		var view = new IrView(emptyProgram([mod]));
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTRust);
		var planBuilder = new EmitPlanBuilder(TTRust, "out", null, false);
		planBuilder.addModule("demo.StaticArrDemo", false, "src/demo/static_arr_demo.rs");
		var plan = planBuilder.build();
		var tastProg = RustCompiler.emitProgramViaTast(view, ownership, plan);
		var src = RustPrinterDecl.printFile(RustPrintContext.create(), tastProg.files[0]);
		assert(!contains(src, ".clone().len()"), "static Array length read emits no .clone().len(): " + src);
		assert(!contains(src, ".clone()["), "static Array index read emits no .clone()[: " + src);
		assert(contains(src, "STATIC_ARR_DEMO_UNITS.len()"), "static Array length read borrows static directly: " + src);
		assert(contains(src, "STATIC_ARR_DEMO_UNITS[idx as usize]"), "static Array index read borrows static directly: " + src);
	}

	static function testClosureBorrowPass():Void {
		// 1. REBorrowClosure prints without `move ` prefix
		var i32Ty = TTyScalar(TSInt32);
		var boolTy = TTyScalar(TSBool);
		var vecTy = TTyArray(i32Ty, false);
		var borrowClosure = CoreAst.mkExpr(
			EExt(REBorrowClosure(
				[{name: "x", label: null, ty: i32Ty, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
				boolTy,
				[SReturn(CoreAst.mkExpr(EBinary(TBEq, CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("xs"), vecTy, null), CoreAst.mkExpr(EIdent("x"), i32Ty, null)), i32Ty, null), CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32Ty, null)), boolTy, null), null)]
			)),
			TTyNamed("", "dyn FnMut(i32) -> bool", []),
			null
		);
		var bcOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), borrowClosure);
		assert(!contains(bcOut, "move |") && contains(bcOut, "|x: i32| -> bool"), "REBorrowClosure omits move keyword: " + bcOut);

		// 2. Non-escaping local closure + &mut dyn FnMut param + inline predicate rewritten without Rc<RefCell>
		var fnTy = TTyNamed("", "dyn FnMut(i32) -> bool", []);
		var rcFnTy = TTyExt(RTRcRefCell(fnTy));
		var predInit = CoreAst.mkExpr(
			EExt(RERcRefCellNew(CoreAst.mkExpr(
				EExt(REMoveClosure(
					[{name: "i", label: null, ty: i32Ty, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
					boolTy,
					[SReturn(CoreAst.mkExpr(EBinary(TBGt, CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("xs"), vecTy, null), CoreAst.mkExpr(EIdent("i"), i32Ty, null)), i32Ty, null), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, null)), boolTy, null), null)]
				)),
				fnTy,
				null
			))),
			rcFnTy,
			null
		);
		var helperInit = CoreAst.mkExpr(
			EExt(RERcRefCellNew(CoreAst.mkExpr(
				EExt(REMoveClosure(
					[{name: "p", label: null, ty: rcFnTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
					boolTy,
					[SReturn(CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent("p"), rcFnTy, null)), [CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, null)]), boolTy, null), null)]
				)),
				TTyNamed("", "dyn FnMut(i32) -> bool", []),
				null
			))),
			TTyExt(RTRcRefCell(TTyNamed("", "dyn FnMut(i32) -> bool", []))),
			null
		);
		var callHelper = CoreAst.mkExpr(
			ECall(TCTClosure(CoreAst.mkExpr(EIdent("helper"), rcFnTy, null)), [
				CoreAst.mkExpr(EExt(RERcRefCellNew(CoreAst.mkExpr(
					EExt(REMoveClosure(
						[{name: "j", label: null, ty: i32Ty, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
						boolTy,
						[SReturn(CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent("pred"), rcFnTy, null)), [CoreAst.mkExpr(EIdent("j"), i32Ty, null)]), boolTy, null), null)]
					)),
					fnTy,
					null
				))), rcFnTy, null)
			]),
			boolTy,
			null
		);
		var prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "cb_demo",
				outputPath: "cb_demo.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc({
					name: "check",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: "xs", label: null, ty: vecTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
					retType: boolTy,
					body: [
						SLocal("pred", rcFnTy, TMLet, predInit, null),
						SLocal("helper", rcFnTy, TMLet, helperInit, null),
						SReturn(callHelper, null)
					],
					isStatic: true,
					isAsync: false,
					isOverride: false,
					span: null
				})]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var cbState = new brbr.targets.rust.passes.RustPassState();
		var afterClosures = brbr.targets.rust.passes.RustClosureBorrowPass.run(prog, cbState);
		assert(cbState.lastClosureBorrowRewrittenCount >= 2, "RustClosureBorrowPass rewrites pred and helper (including nested call to pred): " + cbState.lastClosureBorrowRewrittenCount);
		var afterBorrow = brbr.targets.rust.passes.RustBorrowRewritePass.run(afterClosures);
		var fnBody = "";
		var paramIsRef = false;
		switch (afterBorrow.files[0].decls[0]) {
			case DFunc(fd):
				paramIsRef = switch (fd.params[0].ty) {
					case TTyExt(RTRef(false, _, _)): true;
					case _: false;
				};
				fnBody = RustPrinterStmt.printBlockToString(RustPrintContext.create(), fd.body);
			case _:
		}
		assert(paramIsRef, "Read-only Vec param borrowed across REBorrowClosure");
		assert(!contains(fnBody, "Rc::new(RefCell::new("), "No Rc::new(RefCell::new( left in rewritten closures: " + fnBody);
		assert(contains(fnBody, "p: &mut dyn FnMut(i32) -> bool"), "Closure fn param rewritten to &mut dyn FnMut: " + fnBody);
	}

	static function testPerfCloneElision():Void {
		// 1. EField on REStaticMutexGet projects inside .with(...) / .lock(...) without cloning whole static
		var smTy = TTyNamed("demo", "TableHolder", []);
		var fieldTy = TTyNamed("demo", "BigTable", []);
		var tlCtx = RustPrintContext.create();
		tlCtx.threadLocalStatics.set("DEMO_HOLDER", true);
		var fieldExpr = CoreAst.mkExpr(
			EField(CoreAst.mkExpr(EExt(REStaticMutexGet("DEMO_HOLDER")), smTy, null), "table"),
			fieldTy,
			null
		);
		var fieldOut = RustPrinterExpr.printRootExpr(tlCtx, fieldExpr);
		assert(fieldOut == "DEMO_HOLDER.with(|__s| __s.borrow().table.clone())", "static field read projects inside .with closure: " + fieldOut);

		// 2. REPathCall boring_rt string ref arg unwraps REClone on direct place
		var sIdent = CoreAst.mkExpr(EIdent("lower"), TTyScalar(TSString), null);
		var strCall = CoreAst.mkExpr(
			EExt(REPathCall(
				["crate", "boring_rt", "str_char_code_at"],
				[CoreAst.mkExpr(EExt(REClone(sIdent)), TTyScalar(TSString), null), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null)]
			)),
			TTyScalar(TSInt32),
			null
		);
		var strCallOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), strCall);
		assert(contains(strCallOut, "&(lower)") && !contains(strCallOut, "lower.clone()"), "str_char_code_at unwraps REClone on place arg: " + strCallOut);

		// 3. REStructEnumMatch skips .clone() on owned rvalue call subject
		var callSubj = CoreAst.mkExpr(ECall(TCTFreeFunc("compute", "demo"), []), TTyNullable(TTyScalar(TSString)), null);
		var matchExpr = CoreAst.mkExpr(
			EExt(REStructEnumMatch(callSubj, [
				{enumName: "Option", variantName: "Some", fields: [{name: "0", bind: "v"}], isWildcard: false, value: CoreAst.mkExpr(EIdent("v"), TTyScalar(TSString), null)},
				{enumName: "Option", variantName: "None", fields: [], isWildcard: false, value: CoreAst.mkExpr(ELit(TLString("")), TTyScalar(TSString), null)}
			])),
			TTyScalar(TSString),
			null
		);
		var matchOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), matchExpr);
		assert(contains(matchOut, "match demo::compute() {") && !contains(matchOut, "compute().clone()"), "REStructEnumMatch skips .clone() on owned rvalue call: " + matchOut);

		// 4. RustCloneElidePass treats Option is_some / is_none as borrow-only
		var optIdent = CoreAst.mkExpr(EIdent("opt"), TTyNullable(TTyScalar(TSString)), null);
		var isSomeCall = CoreAst.mkExpr(
			ECall(TCTMethod(CoreAst.mkExpr(EExt(REClone(optIdent)), TTyNullable(TTyScalar(TSString)), null), "is_some"), []),
			TTyScalar(TSBool),
			null
		);
		var elidedStmts = brbr.targets.rust.passes.RustCloneElidePass.runStmts([
			SExpr(isSomeCall, null)
		]);
		var elidedOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), elidedStmts);
		assert(contains(elidedOut, "opt.is_some()") && !contains(elidedOut, ".clone()"), "is_some elides receiver REClone: " + elidedOut);

		// 5. RERef borrows direct place field/index expressions without cloning them
		var prepTy = TTyNamed("demo", "Prep", []);
		var vecTy = TTyArray(TTyScalar(TSString), false);
		var prepIdent = CoreAst.mkExpr(EIdent("prep"), prepTy, null);
		var fieldPlace = CoreAst.mkExpr(EField(prepIdent, "clusters"), vecTy, null);
		var refFieldOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(false, fieldPlace)), TTyExt(RTRef(false, null, vecTy)), null));
		assert(refFieldOut == "&prep.clusters", "RERef borrows field place without .clone(): " + refFieldOut);

		var refMutFieldOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(true, fieldPlace)), TTyExt(RTRef(true, null, vecTy)), null));
		assert(refMutFieldOut == "&mut prep.clusters", "RERef mut borrows field place without .clone(): " + refMutFieldOut);

		var idxPlace = CoreAst.mkExpr(EIndex(fieldPlace, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null)), TTyScalar(TSString), null);
		var refIdxOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(false, idxPlace)), TTyExt(RTRef(false, null, TTyScalar(TSString))), null));
		assert(refIdxOut == "&prep.clusters[0]", "RERef borrows index place without .clone(): " + refIdxOut);

		// 6. REClone on direct place field emits single .clone(), never .clone().clone()
		var cloneFieldOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REClone(fieldPlace)), vecTy, null));
		assert(cloneFieldOut == "prep.clusters.clone()", "REClone on field emits single .clone(): " + cloneFieldOut);

		var doubleCloneOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REClone(fieldPlace)), vecTy, null))), vecTy, null));
		assert(doubleCloneOut == "prep.clusters.clone()", "Nested REClone on field emits single .clone(): " + doubleCloneOut);

		// 7. RERef on LazyLock static emits &*NAME to deref to &T without cloning
		var llCtx = RustPrintContext.create();
		llCtx.lazyLockStatics.set("DEMO_DASH", true);
		var llRefOut = RustPrinterExpr.printRootExpr(llCtx, CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("DEMO_DASH"), TTyScalar(TSString), null))), TTyScalar(TSString), null))), TTyExt(RTRef(false, null, TTyScalar(TSString))), null));
		assert(llRefOut == "&*DEMO_DASH", "RERef on LazyLock static emits &*NAME: " + llRefOut);

		// 8. array_splice pre-evaluates pos/len when referencing the spliced Vec (avoids E0502)
		var slotsPlace = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), prepTy, null), "slots"), vecTy, null);
		var spliceCall = CoreAst.mkExpr(
			EExt(REPathCall(
				["crate", "boring_rt", "array_splice"],
				[
					CoreAst.mkExpr(EExt(RERef(true, slotsPlace)), TTyExt(RTRef(true, null, vecTy)), null),
					CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null),
					CoreAst.mkExpr(EField(slotsPlace, "length"), TTyScalar(TSInt32), null)
				]
			)),
			vecTy,
			null
		);
		var spliceOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), spliceCall);
		assert(contains(spliceOut, "let __splice_len =") && contains(spliceOut, "array_splice(&mut self.slots, __splice_pos, __splice_len)"), "array_splice pre-evaluates overlapping len arg: " + spliceOut);

		// 9. RustAstPipeline.optimizeProgram runs borrow rewrite to fixed point (4-hop chain)
		var mkChainFn = function(name:String, callee:Null<String>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
			var body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = callee == null
				? [SReturn(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null), null)]
				: [SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc(callee, "chain"), [CoreAst.mkExpr(EIdent("xs"), vecTy, null)]), TTyScalar(TSInt32), null), null)];
			return DFunc({
				name: name,
				visibility: TVInternal,
				typeParams: [],
				params: [{name: "xs", label: null, ty: vecTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
				retType: TTyScalar(TSInt32),
				body: body,
				isStatic: true,
				isAsync: false,
				isOverride: false,
				span: null
			});
		};
		var chainProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "chain",
				outputPath: "chain.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					mkChainFn("f1", null),
					mkChainFn("f2", "f1"),
					mkChainFn("f3", "f2"),
					mkChainFn("f4", "f3")
				]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var optChain = RustAstPipeline.optimizeProgram(chainProg);
		for (d in optChain.files[0].decls) {
			switch (d) {
				case DFunc(fn):
					var isRef = switch (fn.params[0].ty) {
						case TTyExt(RTRef(false, _, _)): true;
						case _: false;
					};
					assert(isRef, "4-hop borrow chain rewrites " + fn.name + " param to &Vec<String>");
				case _:
			}
		}

		// 10. RSMutAssign uses printLValueExpr so self.last_use[i] = now never clones self.last_use
		var lastUseField = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), TTyNamed("C", "C", []), null), "last_use"), TTyArray(TTyScalar(TSInt32), false), null);
		var mutAssignStmt = SExt(RSMutAssign(
			CoreAst.mkExpr(EIndex(lastUseField, CoreAst.mkExpr(EIdent("idx"), TTyNamed("usize", "usize", []), null)), TTyScalar(TSInt32), null),
			CoreAst.mkExpr(EIdent("now"), TTyScalar(TSInt32), null)
		));
		var w = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmt(RustPrintContext.create(), w, mutAssignStmt);
		var mutAssignOut = w.finish();
		assert(contains(mutAssignOut, "self.last_use[idx] = now;") && !contains(mutAssignOut, ".clone()"), "RSMutAssign prints lvalue without cloning Vec field: " + mutAssignOut);

		// 11. EIndex / EField unwrap REClone on direct place receiver
		var clonedVecField = CoreAst.mkExpr(EExt(REClone(lastUseField)), TTyArray(TTyScalar(TSInt32), false), null);
		var idxExpr = CoreAst.mkExpr(EIndex(clonedVecField, CoreAst.mkExpr(EIdent("idx"), TTyNamed("usize", "usize", []), null)), TTyScalar(TSInt32), null);
		var idxOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), idxExpr);
		assert(idxOut == "self.last_use[idx]", "EIndex unwraps REClone on place receiver: " + idxOut);

		var clonedObj = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("input"), TTyNamed("In", "In", []), null))), TTyNamed("In", "In", []), null);
		var fldExpr = CoreAst.mkExpr(EField(clonedObj, "score"), TTyScalar(TSInt32), null);
		var fldOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), fldExpr);
		assert(fldOut == "input.score", "EField unwraps REClone on place receiver: " + fldOut);

		// 12. EIndex on REStaticMutexGet borrows element without cloning whole static table
		var pCtx = RustPrintContext.create();
		pCtx.threadLocalStatics.set("MY_TL_TBL", true);
		var smIdx = CoreAst.mkExpr(
			EIndex(
				CoreAst.mkExpr(EExt(REStaticMutexGet("MY_TL_TBL")), TTyArray(TTyScalar(TSInt32), false), null),
				CoreAst.mkExpr(EIdent("b"), TTyNamed("usize", "usize", []), null)
			),
			TTyScalar(TSInt32),
			null
		);
		var smIdxOut = RustPrinterExpr.printRootExpr(pCtx, smIdx);
		assert(smIdxOut == "MY_TL_TBL.with(|__s| __s.borrow()[b])", "EIndex on thread-local static borrows without cloning table: " + smIdxOut);

		// 13. RustBorrowRewritePass accounts for leading self param when rewriting method call args
		var vecTy = TTyArray(TTyScalar(TSInt32), false);
		var intTy = TTyScalar(TSInt32);
		var selfTy = TTyNamed("Boxed", "Boxed", []);
		var methodFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "sum_with",
			visibility: TVInternal,
			typeParams: [],
			params: [
				{name: "self", label: null, ty: selfTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null},
				{name: "items", label: null, ty: vecTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null},
				{name: "scale", label: null, ty: intTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}
			],
			retType: intTy,
			body: [
				SReturn(CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("items"), vecTy, null), CoreAst.mkExpr(EIdent("scale"), intTy, null)), intTy, null), null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var callMethod = CoreAst.mkExpr(
			ECall(TCTMethod(CoreAst.mkExpr(EIdent("obj"), selfTy, null), "sum_with"), [
				CoreAst.mkExpr(EIdent("xs"), vecTy, null),
				CoreAst.mkExpr(EIdent("k"), intTy, null)
			]),
			intTy,
			null
		);
		var callerFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "caller",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "obj", label: null, ty: selfTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null},
				{name: "xs", label: null, ty: vecTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null},
				{name: "k", label: null, ty: intTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}
			],
			retType: intTy,
			body: [SReturn(callMethod, null)],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var testProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "m",
				outputPath: "m.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					DExt(RDImplBlock("Boxed", [], [methodFn], [])),
					DFunc(callerFn)
				]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var rewrittenProg = brbr.targets.rust.passes.RustBorrowRewritePass.run(testProg);
		var printedMethodCall = "";
		switch (rewrittenProg.files[0].decls[1]) {
			case DFunc(f):
				switch (f.body[0]) {
					case SReturn(e, _): printedMethodCall = RustPrinterExpr.printRootExpr(RustPrintContext.create(), e);
					case _:
				}
			case _:
		}
		assert(contains(printedMethodCall, "sum_with(&xs, k)") && !contains(printedMethodCall, "&k"), "RustBorrowRewritePass skips leading self param offset at call site: " + printedMethodCall);

		// 14. REMatchArm shadowing a borrowed param preserves & on inner call args
		var optStrTy = TTyNullable(TTyScalar(TSString));
		var strTy = TTyScalar(TSString);
		var __ctx1 = RustPrintContext.create();
		__ctx1.borrowedImmutParams.set("val", true);
		var matchShadow = CoreAst.mkExpr(
			EExt(REMatchArm(
				CoreAst.mkExpr(EIdent("val"), TTyExt(RTRef(false, null, optStrTy)), null),
				[
					{
						pat: PEnum("Option", "Some", [PBind("val", false)]),
						guard: null,
						value: CoreAst.mkExpr(
							EExt(REPathCall(["render"], [
								CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("val"), strTy, null))), TTyExt(RTRef(false, null, strTy)), null)
							])),
							strTy,
							null
						)
					},
					{
						pat: PWildcard,
						guard: null,
						value: CoreAst.mkExpr(ELit(TLString("")), strTy, null)
					}
				]
			)),
			strTy,
			null
		);
		var matchShadowOut = RustPrinterExpr.printRootExpr(__ctx1, matchShadow);
		__ctx1.borrowedImmutParams.remove("val");
		assert(contains(matchShadowOut, "match val { Option::Some(val) => render(val)") && !contains(matchShadowOut, ".clone()"), "REMatchArm borrows Option param directly without clone: " + matchShadowOut);

		// 15. RustBorrowRewritePass disqualifies params compared with == / !=
		var eqFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "is_foo",
			visibility: TVPrivate,
			typeParams: [],
			params: [{name: "status", label: null, ty: optStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: TTyScalar(TSBool),
			body: [
				SReturn(CoreAst.mkExpr(EBinary(TBEq, CoreAst.mkExpr(EIdent("status"), optStrTy, null), CoreAst.mkExpr(ELit(TLNull), optStrTy, null)), TTyScalar(TSBool), null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var eqProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "m", outputPath: "m.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(eqFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var eqOut = brbr.targets.rust.passes.RustBorrowRewritePass.run(eqProg);
		var eqIsRef = switch (eqOut.files[0].decls[0]) {
			case DFunc(f): switch (f.params[0].ty) { case TTyExt(RTRef(_, _, _)): true; case _: false; };
			case _: false;
		};
		assert(!eqIsRef, "RustBorrowRewritePass disqualifies param used in == comparison");

		// 16. RustBorrowRewritePass disqualifies params passed as receiver of consuming .map()
		var mapFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "map_items",
			visibility: TVPrivate,
			typeParams: [],
			params: [{name: "objs", label: null, ty: TTyNullable(vecTy), isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: TTyNullable(vecTy),
			body: [
				SReturn(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("objs"), TTyNullable(vecTy), null), "map"), []), TTyNullable(vecTy), null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var mapProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "m", outputPath: "m.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(mapFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var mapOut = brbr.targets.rust.passes.RustBorrowRewritePass.run(mapProg);
		var mapIsRef = switch (mapOut.files[0].decls[0]) {
			case DFunc(f): switch (f.params[0].ty) { case TTyExt(RTRef(_, _, _)): true; case _: false; };
			case _: false;
		};
		assert(!mapIsRef, "RustBorrowRewritePass disqualifies param used as .map() receiver");

		// 17. RustAutoClonePass omits .clone() on shadowed RSLetElse scrutinee
		var letElseFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "unwrap_shadow",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "entry", label: null, ty: optStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: strTy,
			body: [
				SExt(RSLetElse(
					PEnum("Option", "Some", [PBind("entry", false)]),
					CoreAst.mkExpr(EIdent("entry"), optStrTy, null),
					[SReturn(CoreAst.mkExpr(ELit(TLString("")), strTy, null), null)]
				)),
				SReturn(CoreAst.mkExpr(EIdent("entry"), strTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var leProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "m", outputPath: "m.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(letElseFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var leOut = brbr.targets.rust.passes.RustAutoClonePass.run(leProg);
		var leInitIsCloned = switch (leOut.files[0].decls[0]) {
			case DFunc(f): switch (f.body[0]) {
				case SExt(RSLetElse(_, {kind: EExt(REClone(_))}, _)): true;
				case _: false;
			};
			case _: false;
		};
		assert(!leInitIsCloned, "RustAutoClonePass skips .clone() on shadowed RSLetElse scrutinee");

		// 18. RustBorrowRewritePass.rewriteLocalBorrows rewrites read-only cloned Vec local & element local to &
		var lbVecTy = TTyArray(strTy, false);
		var lbFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "sum_lens",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "items", label: null, ty: lbVecTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: TTyScalar(TSInt32),
			body: [
				SLocal("_g1", lbVecTy, TMLet, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("items"), lbVecTy, null))), lbVecTy, null), null),
				SLocal("item", strTy, TMLet, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("_g1"), lbVecTy, null), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null)), strTy, null))), strTy, null), null),
				SReturn(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("item"), strTy, null), "len"), []), TTyScalar(TSInt32), null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var lbProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "m", outputPath: "m.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(lbFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var lbOut = brbr.targets.rust.passes.RustBorrowRewritePass.rewriteLocalBorrows(lbProg);
		var lbLocalIsRef = switch (lbOut.files[0].decls[0]) {
			case DFunc(f): switch (f.body[0]) {
				case SLocal("_g1", TTyExt(RTRef(false, _, _)), TMLet, {kind: EExt(RERef(false, _))}, _): true;
				case _: false;
			};
			case _: false;
		};
		var lbItemIsRef = switch (lbOut.files[0].decls[0]) {
			case DFunc(f): switch (f.body[1]) {
				case SLocal("item", TTyExt(RTRef(false, _, _)), TMLet, {kind: EExt(RERef(false, _))}, _): true;
				case _: false;
			};
			case _: false;
		};
		assert(lbLocalIsRef, "rewriteLocalBorrows rewrites immutable cloned Vec local to &");
		assert(lbItemIsRef, "rewriteLocalBorrows rewrites immutable cloned index element local to &");

		// 19. RustBorrowRewritePass.rewriteLocalBorrows keeps owned clone when local is returned
		var lbRetFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "get_first",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "items", label: null, ty: lbVecTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: strTy,
			body: [
				SLocal("item", strTy, TMLet, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("items"), lbVecTy, null), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null)), strTy, null))), strTy, null), null),
				SReturn(CoreAst.mkExpr(EIdent("item"), strTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var lbRetProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "m", outputPath: "m.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(lbRetFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var lbRetOut = brbr.targets.rust.passes.RustBorrowRewritePass.rewriteLocalBorrows(lbRetProg);
		var lbRetIsRef = switch (lbRetOut.files[0].decls[0]) {
			case DFunc(f): switch (f.body[0]) {
				case SLocal("item", TTyExt(RTRef(_, _, _)), _, _, _): true;
				case _: false;
			};
			case _: false;
		};
		assert(!lbRetIsRef, "rewriteLocalBorrows preserves owned clone when local is moved by return");

		// 20. RustPrinterExpr strips redundant .clone() on read-only method receiver and == operand
		var roRecv = CoreAst.mkExpr(
			ECall(TCTMethod(
				CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("st"), TTyNamed("demo", "State", []), null), "name"), strTy, null))), strTy, null),
				"len"
			), []),
			TTyScalar(TSInt32),
			null
		);
		var roRecvOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), roRecv);
		assert(roRecvOut == "st.name.len()", "printRootExpr strips redundant .clone() on read-only method receiver: " + roRecvOut);

		var eqClone = CoreAst.mkExpr(
			EBinary(TBEq,
				CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("d"), TTyNamed("demo", "Deco", []), null), "kind"), TTyNamed("demo", "DecoKind", []), null))), TTyNamed("demo", "DecoKind", []), null),
				CoreAst.mkExpr(EIdent("target"), TTyNamed("demo", "DecoKind", []), null)
			),
			TTyScalar(TSBool),
			null
		);
		var eqCloneOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), eqClone);
		assert(eqCloneOut == "d.kind == target", "printRootExpr strips redundant .clone() on == direct place operand: " + eqCloneOut);

		// 21. RustBorrowRewritePass does not insert REClone on Copy Option<f64> match subject
		var f64Ty:TType<RustTyExt> = TTyScalar(TSInt32);
		var optF64Ty:TType<RustTyExt> = TTyNullable(f64Ty);
		var copyOptMatchExpr = CoreAst.mkExpr(
			EExt(REMatchArm(
				CoreAst.mkExpr(EIdent("opt_num"), optF64Ty, null),
				[
					{pat: PEnum("Option", "Some", [PBind("opt_num", false)]), guard: null, value: CoreAst.mkExpr(EIdent("opt_num"), f64Ty, null)},
					{pat: PWildcard, guard: null, value: CoreAst.mkExpr(EIdent("fallback"), f64Ty, null)}
				]
			)),
			f64Ty,
			null
		);
		var copyOptFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "unwrap_num",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "opt_num", label: null, ty: optF64Ty, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: f64Ty,
			body: [SReturn(copyOptMatchExpr, null)],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var copyOptProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "demo.CopyOptMatch", outputPath: "demo/copy_opt_match.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(copyOptFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var copyOptAfter = brbr.targets.rust.passes.RustBorrowRewritePass.run(copyOptProg);
		var copyOptSubjOut = switch (copyOptAfter.files[0].decls[0]) {
			case DFunc(fn): switch (fn.body[0]) {
				case SReturn(e, _): RustPrinterExpr.printRootExpr(RustPrintContext.create(), e);
				case _: "";
			};
			case _: "";
		};
		assert(!contains(copyOptSubjOut, ".clone()"), "RustBorrowRewritePass skips .clone() on Copy Option match subject: " + copyOptSubjOut);

		// 22. RustAutoClonePass borrows Option<Struct> match subject when arms only read Copy fields
		var metricTy:TType<RustTyExt> = TTyNamed("demo", "FontMetric", []);
		var optMetricTy:TType<RustTyExt> = TTyNullable(metricTy);
		var readFieldMatchExpr = CoreAst.mkExpr(
			EExt(REMatchArm(
				CoreAst.mkExpr(EIdent("metric"), optMetricTy, null),
				[
					{
						pat: PEnum("Option", "Some", [PBind("m", false)]),
						guard: null,
						value: CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("m"), metricTy, null), "ascent"), f64Ty, null)
					},
					{
						pat: PWildcard,
						guard: null,
						value: CoreAst.mkExpr(EIdent("fallback"), f64Ty, null)
					}
				]
			)),
			f64Ty,
			null
		);
		var borrowMatchFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "read_metric",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "metric", label: null, ty: optMetricTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null},
				{name: "fallback", label: null, ty: f64Ty, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}
			],
			retType: f64Ty,
			body: [
				SLocal("a", f64Ty, TMLet, readFieldMatchExpr, null),
				SLocal("b", optMetricTy, TMLet, CoreAst.mkExpr(EIdent("metric"), optMetricTy, null), null),
				SReturn(CoreAst.mkExpr(EIdent("a"), f64Ty, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var borrowMatchProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "demo.BorrowMatch", outputPath: "demo/borrow_match.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(borrowMatchFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var borrowMatchAfter = brbr.targets.rust.passes.RustAutoClonePass.run(borrowMatchProg);
		var borrowMatchOut = switch (borrowMatchAfter.files[0].decls[0]) {
			case DFunc(fn): switch (fn.body[0]) {
				case SLocal(_, _, _, init, _): RustPrinterExpr.printRootExpr(RustPrintContext.create(), init);
				case _: "";
			};
			case _: "";
		};
		assert(contains(borrowMatchOut, "match &metric") && !contains(borrowMatchOut, "metric.clone()"), "RustAutoClonePass borrows Option<Struct> match subject when only Copy fields read: " + borrowMatchOut);

		// Round 8: rewriteOptionRefParams converts read-only &Option<T> to Option<&T>,
		// rewrites &Some((*a).clone()) -> Some(a), &Some(x.clone()) -> Some(&x), &None -> None,
		// and strips (*p).clone() in match scrutinees.
		var vecClusterTy:TType<RustTyExt> = TTyArray(TTyNamed("app.Cluster", "Cluster", []), false);
		var refOptVecTy:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyNullable(vecClusterTy)));
		var optRefVecTy:TType<RustTyExt> = TTyNullable(TTyExt(RTRef(false, null, vecClusterTy)));
		var helperFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "opt_helper",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "items", label: null, ty: refOptVecTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: CoreAst.int32Type(),
			body: [
				SReturn(CoreAst.mkExpr(EExt(REMatchArm(
					CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent("items"), refOptVecTy, null))), TTyNullable(vecClusterTy), null))), TTyNullable(vecClusterTy), null),
					[
						{
							pat: PEnum("Option", "Some", [PBind("items", null)]),
							guard: null,
							value: CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("items"), vecClusterTy, null), "len"), []), CoreAst.int32Type(), null)
						},
						{
							pat: PWildcard,
							guard: null,
							value: CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), null)
						}
					]
				)), CoreAst.int32Type(), null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var refVecTy:TType<RustTyExt> = TTyExt(RTRef(false, null, vecClusterTy));
		var callWithRefClone = CoreAst.mkExpr(ECall(TCTFreeFunc("opt_helper", null), [
			CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [
				CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent("a"), refVecTy, null))), vecClusterTy, null))), vecClusterTy, null)
			]), TTyNullable(vecClusterTy), null))), refOptVecTy, null)
		]), CoreAst.int32Type(), null);
		var callWithNone = CoreAst.mkExpr(ECall(TCTFreeFunc("opt_helper", null), [
			CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("None"), TTyNullable(vecClusterTy), null))), refOptVecTy, null)
		]), CoreAst.int32Type(), null);
		var callerFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "opt_caller",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "a", label: null, ty: refVecTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: CoreAst.int32Type(),
			body: [
				SLocal("x", CoreAst.int32Type(), TMLet, callWithRefClone, null),
				SLocal("y", CoreAst.int32Type(), TMLet, callWithNone, null),
				SReturn(CoreAst.mkExpr(EIdent("x"), CoreAst.int32Type(), null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var optRefProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "demo.OptRef", outputPath: "demo/opt_ref.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(helperFn), DFunc(callerFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var optRefAfter = brbr.targets.rust.passes.RustBorrowRewritePass.rewriteOptionRefParams(optRefProg);
		var optRefDeclOut = switch (optRefAfter.files[0].decls[0]) {
			case DFunc(fn): RustPrinterType.printType(fn.params[0].ty);
			case _: "";
		};
		var optRefMatchOut = switch (optRefAfter.files[0].decls[0]) {
			case DFunc(fn): switch (fn.body[0]) {
				case SReturn(e, _): RustPrinterExpr.printRootExpr(RustPrintContext.create(), e);
				case _: "";
			};
			case _: "";
		};
		var optRefCall1Out = switch (optRefAfter.files[0].decls[1]) {
			case DFunc(fn): switch (fn.body[0]) {
				case SLocal(_, _, _, init, _): RustPrinterExpr.printRootExpr(RustPrintContext.create(), init);
				case _: "";
			};
			case _: "";
		};
		var optRefCall2Out = switch (optRefAfter.files[0].decls[1]) {
			case DFunc(fn): switch (fn.body[1]) {
				case SLocal(_, _, _, init, _): RustPrinterExpr.printRootExpr(RustPrintContext.create(), init);
				case _: "";
			};
			case _: "";
		};
		assert(optRefDeclOut == "Option<&Vec<Cluster>>", "rewriteOptionRefParams rewrites param type to Option<&Vec<Cluster>>, got: " + optRefDeclOut);
		assert(contains(optRefMatchOut, "match items") && !contains(optRefMatchOut, ".clone()"), "rewriteOptionRefParams strips (*items).clone() in match scrutinee: " + optRefMatchOut);
		assert(optRefCall1Out == "opt_helper(Some(a))", "rewriteOptionRefParams rewrites &Some((*a).clone()) to Some(a), got: " + optRefCall1Out);
		assert(optRefCall2Out == "opt_helper(None)", "rewriteOptionRefParams rewrites &None to None, got: " + optRefCall2Out);

		// Round 9: rewriteOptionRefParams forwards &opt_param (RERef(false, EIdent))
		// to another Option<&T> callee without disqualifying the forwarder.
		var fwdCall:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
			kind: ECall(TCTFreeFunc("opt_helper", null), [
				{ kind: EExt(RERef(false, { kind: EIdent("items"), ty: refOptVecTy, span: null })), ty: refOptVecTy, span: null }
			]),
			ty: CoreAst.int32Type(),
			span: null
		};
		var fwdFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "opt_forwarder",
			visibility: TVPublic,
			typeParams: [],
			params: [{ name: "items", label: null, ty: refOptVecTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }],
			retType: CoreAst.int32Type(),
			body: [SReturn(fwdCall, null)],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var fwdProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "demo.OptRef", outputPath: "demo/opt_ref.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(helperFn), DFunc(fwdFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var fwdAfter = brbr.targets.rust.passes.RustBorrowRewritePass.rewriteOptionRefParams(fwdProg);
		var fwdDeclOut = switch (fwdAfter.files[0].decls[1]) {
			case DFunc(fn): RustPrinterType.printType(fn.params[0].ty);
			case _: "";
		};
		var fwdCallOut = switch (fwdAfter.files[0].decls[1]) {
			case DFunc(fn): switch (fn.body[0]) {
				case SReturn(e, _): RustPrinterExpr.printRootExpr(RustPrintContext.create(), e);
				case _: "";
			};
			case _: "";
		};
		assert(fwdDeclOut == "Option<&Vec<Cluster>>", "rewriteOptionRefParams forwards &opt_param to Option<&T>, got: " + fwdDeclOut);
		assert(fwdCallOut == "opt_helper(items)", "rewriteOptionRefParams unwraps &opt_param at forwarded call site, got: " + fwdCallOut);

		// Round 10: RustAutoClonePass removes shadowed pattern bindings from liveness
		// so `match cached { Some(cached) => cached, _ => fallback }` does NOT clone
		// the inner binding even when outer `cached` is read afterward.
		var bigTy:TType<RustTyExt> = TTyNamed("BigStruct", "BigStruct", []);
		var optBigTy:TType<RustTyExt> = TTyNullable(bigTy);
		var shadowMatch:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
			kind: EExt(REMatchArm(
				{ kind: EIdent("cached"), ty: optBigTy, span: null },
				[
					{
						pat: PEnum("Option", "Some", [PBind("cached", false)]),
						guard: null,
						value: { kind: EIdent("cached"), ty: bigTy, span: null }
					},
					{
						pat: PWildcard,
						guard: null,
						value: { kind: EIdent("fallback"), ty: bigTy, span: null }
					}
				]
			)),
			ty: bigTy,
			span: null
		};
		var afterRead:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
			kind: ECall(TCTMethod({ kind: EIdent("cached"), ty: optBigTy, span: null }, "is_none"), []),
			ty: CoreAst.boolType(),
			span: null
		};
		var shadowFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "shadow_pat",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{ name: "cached", label: null, ty: optBigTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null },
				{ name: "fallback", label: null, ty: bigTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: bigTy,
			body: [
				SLocal("res", bigTy, TMLet, shadowMatch, null),
				SIf(afterRead, [], null, null),
				SReturn({ kind: EIdent("res"), ty: bigTy, span: null }, null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var shadowProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "demo.ShadowPat", outputPath: "demo/shadow_pat.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(shadowFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var shadowAfter = brbr.targets.rust.passes.RustAutoClonePass.run(shadowProg);
		var shadowMatchOut = switch (shadowAfter.files[0].decls[0]) {
			case DFunc(fn): switch (fn.body[0]) {
				case SLocal(_, _, _, init, _): RustPrinterExpr.printRootExpr(RustPrintContext.create(), init);
				case _: "";
			};
			case _: "";
		};
		assert(contains(shadowMatchOut, "Option::Some(cached) => cached") && !contains(shadowMatchOut, "=> cached.clone()"), "RustAutoClonePass does not clone shadowed pattern binding: " + shadowMatchOut);

		// Round 10: rewriteLocalBorrows allows `let m: T = src[i].clone(); out = Some(m.clone());`
		// by rewriting `m` to `&T` and `m.clone()` to `(*m).clone()`.
		var arrBigTy:TType<RustTyExt> = TTyArray(bigTy, false);
		var lbCloneFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "lb_clone_in_loop",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{ name: "items", label: null, ty: TTyExt(RTRef(false, null, arrBigTy)), isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: optBigTy,
			body: [
				SLocal("out", optBigTy, TMVar, { kind: EIdent("None"), ty: optBigTy, span: null }, null),
				SForRange("i", { kind: ELit(TLInt("0", 32, true)), ty: CoreAst.int32Type(), span: null }, { kind: ELit(TLInt("1", 32, true)), ty: CoreAst.int32Type(), span: null }, false, [
					SLocal("m", bigTy, TMLet, {
						kind: EExt(REClone({
							kind: EIndex({ kind: EIdent("items"), ty: TTyExt(RTRef(false, null, arrBigTy)), span: null }, { kind: EIdent("i"), ty: CoreAst.int32Type(), span: null }),
							ty: bigTy,
							span: null
						})),
						ty: bigTy,
						span: null
					}, null),
					SAssign({ kind: EIdent("out"), ty: optBigTy, span: null }, null, {
						kind: ECall(TCTFreeFunc("Some", null), [{
							kind: EExt(REClone({ kind: EIdent("m"), ty: bigTy, span: null })),
							ty: bigTy,
							span: null
						}]),
						ty: optBigTy,
						span: null
					}, null)
				], null),
				SReturn({ kind: EIdent("out"), ty: optBigTy, span: null }, null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var lbCloneProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{moduleName: "demo.LbClone", outputPath: "demo/lb_clone.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(lbCloneFn)]}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var lbCloneAfter = brbr.targets.rust.passes.RustBorrowRewritePass.rewriteLocalBorrows(lbCloneProg);
		var lbCloneInitOut = "";
		var lbCloneAssignOut = "";
		switch (lbCloneAfter.files[0].decls[0]) {
			case DFunc(fn):
				switch (fn.body[1]) {
					case SForRange(_, _, _, _, body, _):
						switch (body[0]) {
							case SLocal(_, ty, _, init, _):
								lbCloneInitOut = RustPrinterType.printType(ty) + " = " + RustPrinterExpr.printRootExpr(RustPrintContext.create(), init);
							case _:
						}
						switch (body[1]) {
							case SAssign(_, _, v, _):
								lbCloneAssignOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), v);
							case _:
						}
					case _:
				}
			case _:
		}
		assert(contains(lbCloneInitOut, "&BigStruct = &items["), "rewriteLocalBorrows borrows local even with bare clone: " + lbCloneInitOut);
		assert(contains(lbCloneAssignOut, "(*m).clone()"), "rewriteLocalBorrows wraps borrowed clone in deref: " + lbCloneAssignOut);

		// Round 11: internal ctor (new) read-only param rewrite + TCTNew call site borrowing.
		var r11CtorFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "new",
			visibility: TVInternal,
			typeParams: [],
			params: [
				{ name: "prep", label: null, ty: bigTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: TTyNamed("demo.Helper", "Helper", []),
			body: [
				SReturn({
					kind: EField({ kind: EIdent("prep"), ty: bigTy, span: null }, "count"),
					ty: CoreAst.int32Type(),
					span: null
				}, null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r11HelperCls:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.Helper", name: "Helper", visibility: TVPublic,
			isValueType: false, isDataClass: false, isFinal: true, typeParams: [],
			superType: null, interfaces: [], ctor: r11CtorFn,
			fields: [], methods: [], statics: [], staticMethods: [], span: null
		};
		var r11CallerFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "use_helper",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{ name: "p", label: null, ty: bigTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: TTyNamed("demo.Helper", "Helper", []),
			body: [
				SReturn({
					kind: ECall(TCTNew("Helper", []), [{ kind: EExt(REClone({ kind: EIdent("p"), ty: bigTy, span: null })), ty: bigTy, span: null }]),
					ty: TTyNamed("demo.Helper", "Helper", []),
					span: null
				}, null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		// Public concrete non-trait unique instance method should borrow read-only params.
		var r11PubMethod:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "justify_unique",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{ name: "self", label: null, ty: TTyExt(RTRef(false, null, TTyNamed("demo.Worker", "Worker", []))), isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null },
				{ name: "items", label: null, ty: arrBigTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: CoreAst.int32Type(),
			body: [
				SReturn({ kind: EField({ kind: EIdent("items"), ty: arrBigTy, span: null }, "len"), ty: CoreAst.int32Type(), span: null }, null)
			],
			isStatic: false, isAsync: false, isOverride: false, span: null
		};
		var r11WorkerCls:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.Worker", name: "Worker", visibility: TVPublic,
			isValueType: false, isDataClass: false, isFinal: true, typeParams: [],
			superType: null, interfaces: [], ctor: null,
			fields: [], methods: [r11PubMethod], statics: [], staticMethods: [], span: null
		};
		// Trait method name must NOT be rewritten on public concrete methods.
		var r11TraitDecl:TInterfaceDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.SomeTrait", name: "SomeTrait", visibility: TVPublic,
			typeParams: [], superInterfaces: [], fields: [],
			methods: [{
				name: "trait_op", visibility: TVPublic, typeParams: [],
				params: [{ name: "self", label: null, ty: TTyExt(RTRef(false, null, TTyNamed("Self", "Self", []))), isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null },
					{ name: "x", label: null, ty: bigTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }],
				retType: CoreAst.int32Type(), body: null, isStatic: false, isAsync: false, isOverride: false, span: null
			}],
			span: null
		};
		var r11TraitMethod:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "trait_op", visibility: TVPublic, typeParams: [],
			params: [
				{ name: "self", label: null, ty: TTyExt(RTRef(false, null, TTyNamed("demo.Other", "Other", []))), isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null },
				{ name: "x", label: null, ty: bigTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: CoreAst.int32Type(),
			body: [SReturn({ kind: EField({ kind: EIdent("x"), ty: bigTy, span: null }, "count"), ty: CoreAst.int32Type(), span: null }, null)],
			isStatic: false, isAsync: false, isOverride: false, span: null
		};
		var r11OtherCls:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.Other", name: "Other", visibility: TVPublic,
			isValueType: false, isDataClass: false, isFinal: true, typeParams: [],
			superType: null, interfaces: [], ctor: null,
			fields: [], methods: [r11TraitMethod], statics: [], staticMethods: [], span: null
		};
		var r11Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.R11", outputPath: "demo/r11.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [DClass(r11HelperCls), DFunc(r11CallerFn), DClass(r11WorkerCls), DInterface(r11TraitDecl), DClass(r11OtherCls)]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r11After = brbr.targets.rust.passes.RustBorrowRewritePass.run(r11Prog);
		var r11CtorTy = "";
		var r11CallOut = "";
		var r11PubTy = "";
		var r11TraitTy = "";
		for (d in r11After.files[0].decls) {
			switch (d) {
				case DClass(c) if (c.name == "Helper"):
					r11CtorTy = RustPrinterType.printType(c.ctor.params[0].ty);
				case DFunc(fn) if (fn.name == "use_helper"):
					switch (fn.body[0]) {
						case SReturn(e, _): r11CallOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), e);
						case _:
					}
				case DClass(c) if (c.name == "Worker"):
					r11PubTy = RustPrinterType.printType(c.methods[0].params[1].ty);
				case DClass(c) if (c.name == "Other"):
					r11TraitTy = RustPrinterType.printType(c.methods[0].params[1].ty);
				case _:
			}
		}
		assert(r11CtorTy == "&BigStruct", "internal ctor read-only param rewritten to &T: " + r11CtorTy);
		assert(contains(r11CallOut, "&p") && !contains(r11CallOut, "clone"), "TCTNew call site borrows &p without clone: " + r11CallOut);
		assert(contains(r11PubTy, "&Vec<BigStruct>"), "public concrete unique non-trait method borrows param: " + r11PubTy);
		assert(r11TraitTy == "BigStruct", "method matching trait method name is NOT rewritten: " + r11TraitTy);
		// Conditional branch passing param by value to a call argument must disqualify borrowing.
		var optStrTy = TTyNamed("Option", "Option", [CoreAst.stringType()]);
		var r11CondFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "cond_move_arg", visibility: TVPublic, typeParams: [],
			params: [
				{ name: "flag", label: null, ty: CoreAst.boolType(), isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null },
				{ name: "reason", label: null, ty: optStrTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: CoreAst.int32Type(),
			body: [
				SReturn({
					kind: ECall(TCTFreeFunc("sink", null), [{
						kind: EExt(REIfExpr(
							{ kind: EIdent("flag"), ty: CoreAst.boolType(), span: null },
							{ kind: EIdent("reason"), ty: optStrTy, span: null },
							{ kind: EIdent("None"), ty: optStrTy, span: null }
						)),
						ty: optStrTy, span: null
					}]),
					ty: CoreAst.int32Type(), span: null
				}, null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r11CondProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{ moduleName: "demo.R11Cond", outputPath: "demo/r11_cond.rs", isTest: false, headerComments: [], imports: [], requiredHelpers: [], decls: [DFunc(r11CondFn)] }],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r11CondAfter = brbr.targets.rust.passes.RustBorrowRewritePass.run(r11CondProg);
		var r11CondTy = switch (r11CondAfter.files[0].decls[0]) {
			case DFunc(fn): RustPrinterType.printType(fn.params[1].ty);
			case _: "";
		};
		assert(r11CondTy == "Option<String>", "param moved via if/else branch into call arg is NOT rewritten: " + r11CondTy);

		// Round 12: RustSharedCellPass wraps unique single-mutable-field ref-semantic cell classes in Rc<RefCell<T>>
		// including Self struct literals inside impl blocks, borrow_mut writes, and borrow().clone() reads.
		var r12CellTy = TTyNamed("CellSlot", "CellSlot", [TTyParam("T")]);
		var r12OptT = TTyNamed("Option", "Option", [TTyParam("T")]);
		var r12CellDecl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = DClass({
			fullName: "demo.CellSlot", name: "CellSlot", visibility: TVPublic,
			isValueType: false, isDataClass: false, isFinal: false,
			typeParams: [{ name: "T", bounds: [] }], superType: null, interfaces: [], ctor: null,
			fields: [{
				name: "value", ty: r12OptT, visibility: TVPublic,
				mutability: TMVar, isStatic: false, init: null, span: null
			}],
			methods: [], statics: [], staticMethods: [], span: null
		});
		var r12ImplNew:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "new", visibility: TVPublic, typeParams: [], params: [],
			retType: TTyNamed("Self", "Self", []),
			body: [SReturn({
				kind: EExt(REStructLit("Self", [{ name: "value", value: { kind: EIdent("None"), ty: r12OptT, span: null } }], null)),
				ty: TTyNamed("Self", "Self", []), span: null
			}, null)],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r12ImplDecl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = DExt(RDImplBlock("CellSlot", [{ name: "T", bounds: [] }], [r12ImplNew], []));
		var r12UseFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "use_slot", visibility: TVPublic, typeParams: [],
			params: [{ name: "slot", label: null, ty: r12CellTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }],
			retType: r12OptT,
			body: [
				SAssign(
					{ kind: EField({ kind: EIdent("slot"), ty: r12CellTy, span: null }, "value"), ty: r12OptT, span: null },
					null,
					{ kind: EIdent("None"), ty: r12OptT, span: null },
					null
				),
				SReturn({ kind: EField({ kind: EIdent("slot"), ty: r12CellTy, span: null }, "value"), ty: r12OptT, span: null }, null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r12DataDecl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = DClass({
			fullName: "demo.PlainValue", name: "PlainValue", visibility: TVPublic,
			isValueType: true, isDataClass: false, isFinal: false,
			typeParams: [], superType: null, interfaces: [], ctor: null,
			fields: [{
				name: "x", ty: CoreAst.int32Type(), visibility: TVPublic,
				mutability: TMVar, isStatic: false, init: null, span: null
			}],
			methods: [], statics: [], staticMethods: [], span: null
		});
		var r12Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.R12Cell", outputPath: "demo/r12_cell.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [r12CellDecl, r12ImplDecl, DFunc(r12UseFn), r12DataDecl]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r12After = brbr.targets.rust.passes.RustSharedCellPass.run(r12Prog);
		var r12Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r12After.files[0]);
		assert(contains(r12Printed, "std::rc::Rc<std::cell::RefCell<Option<T>>>"), "single-field mutable ref class wrapped in Rc<RefCell<T>>: " + r12Printed);
		assert(contains(r12Printed, "Self { value: std::rc::Rc::new(std::cell::RefCell::new(None)) }"), "Self struct literal wraps field in Rc::new(RefCell::new(...)): " + r12Printed);
		assert(contains(r12Printed, "*slot.value.borrow_mut() = None"), "field write uses *slot.value.borrow_mut(): " + r12Printed);
		assert(contains(r12Printed, "slot.value.borrow().clone()"), "field read uses slot.value.borrow().clone(): " + r12Printed);
		assert(contains(r12Printed, "pub x: i32"), "value-type single-field class is NOT wrapped: " + r12Printed);

		// Round 13: Std::is_of_type on Option<T> avoids cloning; Option is_none() check hoisted before match.
		var r13BigTy = TTyNamed("demo.Big", "Big", []);
		var r13OptBigTy = TTyNullable(r13BigTy);
		var r13IsOfTypeFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "check_opt",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{ name: "cached", label: null, ty: r13OptBigTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: r13BigTy,
			body: [
				SIf(
					CoreAst.mkExpr(
						ECall(TCTStaticMethod("Std", "is_of_type"), [
							CoreAst.mkExpr(EIdent("cached"), r13OptBigTy, null),
							CoreAst.mkExpr(EIdent("Big"), null, null)
						]),
						CoreAst.boolType(),
						null
					),
					[SReturn(CoreAst.mkExpr(EExt(REMatchArm(
						CoreAst.mkExpr(EIdent("cached"), r13OptBigTy, null),
						[
							{ pat: PEnum("Option", "Some", [PBind("v", false)]), guard: null, value: CoreAst.mkExpr(EIdent("v"), r13BigTy, null) },
							{ pat: PWildcard, guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["Big", "default"], [])), r13BigTy, null) }
						]
					)), r13BigTy, null), null)],
					[SReturn(CoreAst.mkExpr(EExt(REPathCall(["Big", "default"], [])), r13BigTy, null), null)],
					null
				)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r13HoistFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "hoist_opt_check",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: r13BigTy,
			body: [
				SLocal("cached", r13OptBigTy, TMLet, CoreAst.mkExpr(EExt(REPathCall(["Memo", "load"], [])), r13OptBigTy, null), null),
				SLocal("val", r13BigTy, TMLet, CoreAst.mkExpr(EExt(REMatchArm(
					CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("cached"), r13OptBigTy, null))), r13OptBigTy, null),
					[
						{ pat: PEnum("Option", "Some", [PBind("v", false)]), guard: null, value: CoreAst.mkExpr(EIdent("v"), r13BigTy, null) },
						{ pat: PWildcard, guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["Big", "default"], [])), r13BigTy, null) }
					]
				)), r13BigTy, null), null),
				SIf(
					CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("cached"), r13OptBigTy, null), "is_none"), []), CoreAst.boolType(), null),
					[SExpr(CoreAst.mkExpr(EExt(REPathCall(["Memo", "store"], [CoreAst.mkExpr(EIdent("val"), r13BigTy, null)])), CoreAst.voidType(), null), null)],
					null,
					null
				),
				SReturn(CoreAst.mkExpr(EIdent("val"), r13BigTy, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r13Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.R13Opt", outputPath: "demo/r13_opt.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [DFunc(r13IsOfTypeFn), DFunc(r13HoistFn)]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r13After = brbr.targets.rust.passes.RustAutoClonePass.run(
			brbr.targets.rust.passes.RustCloneElidePass.run(
				brbr.targets.rust.passes.RustBorrowRewritePass.run(r13Prog)
			)
		);
		var r13Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r13After.files[0]);
		assert(contains(r13Printed, "(cached).is_some()"), "Std::is_of_type(Option) prints without clone: " + r13Printed);
		assert(!contains(r13Printed, "(cached.clone()).is_some()"), "Std::is_of_type(Option) must not clone: " + r13Printed);
		assert(contains(r13Printed, "let __cached_is_none: bool = cached.is_none();"), "hoists is_none() check before match: " + r13Printed);
		assert(contains(r13Printed, "match cached {"), "moves cached in match after hoisting is_none(): " + r13Printed);
		assert(!contains(r13Printed, "match cached.clone()"), "must not clone cached in match after hoisting is_none(): " + r13Printed);

		// Round 15: crate-internal static helper taking Rc<RefCell<dyn FnMut(i32) -> i32>>
		// rewrites to &mut dyn FnMut(i32) -> i32 and unwraps inline read-only closures.
		var r15DynFnTy = TTyExt(RTRcRefCell(TTyNamed("", "dyn FnMut(i32) -> i32", [])));
		var r15I32Ty = CoreAst.int32Type();
		var r15HelperFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "apply_at",
			visibility: TVPrivate,
			typeParams: [],
			params: [
				{ name: "f", label: null, ty: r15DynFnTy, isMutable: true, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: r15I32Ty,
			body: [
				SReturn(CoreAst.mkExpr(EBlockExpr([
					SLocal("__fn_guard", null, TMVar, CoreAst.mkExpr(EExt(REBorrowCall(CoreAst.mkExpr(EIdent("f"), r15DynFnTy, null), true)), null, null), null)
				], CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent("__fn_guard"), null, null)), [CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r15I32Ty, null)]), r15I32Ty, null)), r15I32Ty, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r15CallerFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "caller",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: r15I32Ty,
			body: [
				SReturn(CoreAst.mkExpr(ECall(TCTStaticMethod("Helper", "apply_at"), [
					CoreAst.mkExpr(EExt(RERcRefCellNew(CoreAst.mkExpr(EExt(REMoveClosure(
						[{ name: "i", label: null, ty: r15I32Ty, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }],
						r15I32Ty,
						[SReturn(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), null, null), "val"), r15I32Ty, null), null)]
					)), null, null))), r15DynFnTy, null)
				]), r15I32Ty, null), null)
			],
			isStatic: false, isAsync: false, isOverride: false, span: null
		};
		var r15Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.Helper", outputPath: "demo/helper.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [DClass({
					fullName: "demo.Helper", name: "Helper", visibility: TVPublic,
					isValueType: false, isDataClass: false, isFinal: false,
					typeParams: [], superType: null, interfaces: [], ctor: null,
					fields: [], methods: [r15CallerFn], statics: [], staticMethods: [r15HelperFn], span: null
				})]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r15After = brbr.targets.rust.passes.RustAutoClonePass.run(
			brbr.targets.rust.passes.RustClosureBorrowPass.run(r15Prog)
		);
		var r15Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r15After.files[0]);
		assert(contains(r15Printed, "&mut dyn FnMut(i32) -> i32"), "static helper rewrites Rc<RefCell<dyn FnMut>> to &mut dyn FnMut: " + r15Printed);
		assert(contains(r15Printed, "&mut (|i: i32| -> i32"), "call site rewrites move closure to &mut borrow closure: " + r15Printed);
		assert(!contains(r15Printed, "__self_cap"), "borrow closure must not clone self: " + r15Printed);
		assert(!contains(r15Printed, "borrow_mut"), "rewritten helper calls closure directly without borrow_mut: " + r15Printed);

		// Round 16a: RustAutoClonePass moves unique loop-local non-Copy locals at their
		// last use inside a loop iteration while still cloning outer locals.
		var r16VecTy = TTyArray(r15I32Ty, false);
		var r16LoopFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "loop_move",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{ name: "outer", label: null, ty: r16VecTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: TTyScalar(TSVoid),
			body: [
				SLocal("dst", TTyArray(r16VecTy, false), TMVar, CoreAst.mkExpr(EExt(REVecMacro([])), TTyArray(r16VecTy, false), null), null),
				SForRange("i", CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r15I32Ty, null), CoreAst.mkExpr(ELit(TLInt("2", 32, true)), r15I32Ty, null), false, [
					SLocal("item", r16VecTy, TMVar, CoreAst.mkExpr(EExt(REVecMacro([])), r16VecTy, null), null),
					SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("dst"), TTyArray(r16VecTy, false), null), "push"), [
						CoreAst.mkExpr(EIdent("item"), r16VecTy, null)
					]), TTyScalar(TSVoid), null), null),
					SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("dst"), TTyArray(r16VecTy, false), null), "push"), [
						CoreAst.mkExpr(EIdent("outer"), r16VecTy, null)
					]), TTyScalar(TSVoid), null), null)
				], null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r16LoopProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.LoopMove", outputPath: "demo/loop_move.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [DFunc(r16LoopFn)]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r16LoopAfter = brbr.targets.rust.passes.RustAutoClonePass.run(r16LoopProg);
		var r16LoopPrinted = RustPrinterDecl.printFile(RustPrintContext.create(), r16LoopAfter.files[0]);
		assert(contains(r16LoopPrinted, "dst.push(item);"), "loop-local item moves on last use: " + r16LoopPrinted);
		assert(!contains(r16LoopPrinted, "dst.push(item.clone());"), "loop-local item must not clone on last use: " + r16LoopPrinted);
		assert(contains(r16LoopPrinted, "dst.push(outer.clone());"), "outer local must still clone inside loop: " + r16LoopPrinted);

		// Round 16b: SReturn moves owned local struct field out of Some(entry.data) without clone,
		// while preserving .clone() when entry is a borrowed &Entry parameter.
		var r16EntryTy = TTyNamed("demo.Entry", "Entry", []);
		var r16RefEntryTy = TTyExt(RTRef(false, null, r16EntryTy));
		var r16OptVecTy = TTyNullable(r16VecTy);
		var r16RetOwnedFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "ret_owned_field",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: r16OptVecTy,
			body: [
				SLocal("entry", r16EntryTy, TMLet, CoreAst.mkExpr(ECall(TCTStaticMethod("Entry", "new"), []), r16EntryTy, null), null),
				SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("entry"), r16EntryTy, null), "data"), r16VecTy, null)
				]), r16OptVecTy, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r16RetRefFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "ret_ref_field",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{ name: "entry", label: null, ty: r16RefEntryTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null }
			],
			retType: r16OptVecTy,
			body: [
				SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("entry"), r16RefEntryTy, null), "data"), r16VecTy, null)
				]), r16OptVecTy, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r16RetFile:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			moduleName: "demo.RetField", outputPath: "demo/ret_field.rs", isTest: false,
			headerComments: [], imports: [], requiredHelpers: [],
			decls: [DFunc(r16RetOwnedFn), DFunc(r16RetRefFn)]
		};
		var r16RetPrinted = RustPrinterDecl.printFile(RustPrintContext.create(), r16RetFile);
		assert(contains(r16RetPrinted, "return Some(entry.data);"), "SReturn moves owned local struct field without clone: " + r16RetPrinted);
		assert(contains(r16RetPrinted, "return Some(entry.data.clone());"), "SReturn clones field on borrowed &Entry param: " + r16RetPrinted);

		// Round 17: RustSharedCellPass rewrites read-only 4-statement memo-slot
		// cache hits to borrow through RefCell guard without deep-cloning.
		var r17ItemTy = TTyNamed("demo.Item", "Item", []);
		var r17OptItemTy = TTyNullable(r17ItemTy);
		var r17CellExpr = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("slot"), null, null), "value"), null, null);
		var r17Fn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "read_memo",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: r15I32Ty,
			body: [
				SLocal("cached", r17OptItemTy, TMLet, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REBorrowCall(r17CellExpr, false)), r17OptItemTy, null))), r17OptItemTy, null), null),
				SLocal("is_none", TTyScalar(TSBool), TMLet, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("cached"), r17OptItemTy, null), "is_none"), []), TTyScalar(TSBool), null), null),
				SLocal("memo", r17ItemTy, TMLet, CoreAst.mkExpr(EExt(REMatchArm(
					CoreAst.mkExpr(EIdent("cached"), r17OptItemTy, null),
					[
						{ pat: PEnum("Option", "Some", [PBind("b", false)]), guard: null, value: CoreAst.mkExpr(EIdent("b"), r17ItemTy, null) },
						{ pat: PWildcard, guard: null, value: CoreAst.mkExpr(ECall(TCTStaticMethod("Item", "build"), []), r17ItemTy, null) }
					]
				)), r17ItemTy, null), null),
				SIf(
					CoreAst.mkExpr(EIdent("is_none"), TTyScalar(TSBool), null),
					[
						SAssign(
							CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EExt(REBorrowCall(r17CellExpr, true)), null, null))), null, null),
							null,
							CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [
								CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("memo"), r17ItemTy, null))), r17ItemTy, null)
							]), r17OptItemTy, null),
							null
						)
					],
					null,
					null
				),
				SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("score", null), [
					CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("memo"), r17ItemTy, null))), TTyExt(RTRef(false, null, r17ItemTy)), null),
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("memo"), r17ItemTy, null), "count"), r15I32Ty, null)
				]), r15I32Ty, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r17Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.Memo", outputPath: "demo/memo.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [DFunc(r17Fn)]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r17After = brbr.targets.rust.passes.RustSharedCellPass.run(r17Prog);
		var r17Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r17After.files[0]);
		assert(contains(r17Printed, "let __memo_cell = slot.value.clone();"), "memo-slot clones Rc cell handle: " + r17Printed);
		assert(contains(r17Printed, "let mut __memo_guard = __memo_cell.borrow();"), "memo-slot creates RefCell borrow guard: " + r17Printed);
		assert(contains(r17Printed, "drop(__memo_guard);"), "memo-slot drops borrow guard before borrow_mut: " + r17Printed);
		assert(contains(r17Printed, "let memo: &Item = match &*__memo_guard"), "memo-slot binds shared ref from guard: " + r17Printed);
		assert(contains(r17Printed, "score(memo, memo.count)"), "memo-slot unwraps &memo to memo: " + r17Printed);
		assert(!contains(r17Printed, ".borrow().clone()"), "memo-slot must not clone cached value: " + r17Printed);

		// Round 18: predicate memo-slot borrow avoids deep-cloning Option<T> on cache hit.
		var r18SlotExpr = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("holder"), r17ItemTy, null), "slot"), r17ItemTy, null);
		var r18PredCached = CoreAst.mkExpr(EIdent("cached_p"), r17OptItemTy, null);
		var r18PredFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "read_pred_memo",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: r15I32Ty,
			body: [
				SLocal("cached_p", r17OptItemTy, TMLet,
					CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REBorrowCall(r18SlotExpr, false)), r17OptItemTy, null))), r17OptItemTy, null), null),
				SLocal("pred_val", r17ItemTy, TMVar, null, null),
				SIf(
					CoreAst.mkExpr(EExt(REMatchArm(
						CoreAst.mkExpr(EExt(REClone(r18PredCached)), r17OptItemTy, null),
						[
							{
								pat: PEnum("Option", "Some", [PBind("cached_p", false)]),
								guard: null,
								value: CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("cached_p"), r17ItemTy, null), "ok"), TTyScalar(TSBool), null)
							},
							{
								pat: PWildcard,
								guard: null,
								value: CoreAst.mkExpr(ELit(TLBool(false)), TTyScalar(TSBool), null)
							}
						]
					)), TTyScalar(TSBool), null),
					[
						SAssign(CoreAst.mkExpr(EIdent("pred_val"), r17ItemTy, null), null,
							CoreAst.mkExpr(EExt(REMatchArm(
								r18PredCached,
								[
									{pat: PEnum("Option", "Some", [PBind("v", false)]), guard: null, value: CoreAst.mkExpr(EIdent("v"), r17ItemTy, null)},
									{pat: PWildcard, guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), null, null)}
								]
							)), r17ItemTy, null), null)
					],
					[
						SAssign(CoreAst.mkExpr(EIdent("pred_val"), r17ItemTy, null), null,
							CoreAst.mkExpr(EExt(REPathCall(["Item", "build"], [])), r17ItemTy, null), null),
						SAssign(
							CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EExt(REBorrowCall(r18SlotExpr, true)), null, null))), null, null),
							null,
							CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("pred_val"), r17ItemTy, null))), r17ItemTy, null)]), r17OptItemTy, null),
							null
						)
					],
					null
				),
				SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("score", null), [
					CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("pred_val"), r17ItemTy, null))), null, null),
					CoreAst.mkExpr(EIdent("holder"), r17ItemTy, null)
				]), r15I32Ty, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r18Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.PredMemo", outputPath: "demo/pred_memo.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [DFunc(r18PredFn)]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r18After = brbr.targets.rust.passes.RustSharedCellPass.run(r18Prog);
		var r18Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r18After.files[0]);
		assert(contains(r18Printed, "let __pred_val_cell = holder.slot.clone();"), "pred memo-slot clones Rc cell handle: " + r18Printed);
		assert(contains(r18Printed, "let mut __pred_val_guard = __pred_val_cell.borrow();"), "pred memo-slot creates borrow guard: " + r18Printed);
		assert(contains(r18Printed, "let pred_val: &Item = match &*__pred_val_guard"), "pred memo-slot binds shared ref: " + r18Printed);
		assert(!contains(r18Printed, ".borrow().clone()"), "pred memo-slot must not clone cached value: " + r18Printed);

		// Round 19: unrelated &mut borrow must not block memo-slot RefCell borrow.
		var r19Fn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "read_memo_with_other_mut",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: r15I32Ty,
			body: r17Fn.body.concat([
				SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("touch", null), [
					CoreAst.mkExpr(EExt(RERef(true, CoreAst.mkExpr(EIdent("other"), r15I32Ty, null))), null, null)
				]), TTyScalar(TSVoid), null), null)
			]),
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		// Move final return to end
		r19Fn.body = [
			r17Fn.body[0], r17Fn.body[1], r17Fn.body[2], r17Fn.body[3],
			SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("touch", null), [
				CoreAst.mkExpr(EExt(RERef(true, CoreAst.mkExpr(EIdent("other"), r15I32Ty, null))), null, null)
			]), TTyScalar(TSVoid), null), null),
			r17Fn.body[4]
		];
		var r19Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.MemoMut", outputPath: "demo/memo_mut.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [DFunc(r19Fn)]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r19After = brbr.targets.rust.passes.RustSharedCellPass.run(r19Prog);
		var r19Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r19After.files[0]);
		assert(contains(r19Printed, "let __memo_cell = slot.value.clone();"), "unrelated &mut must not block memo-slot borrow: " + r19Printed);
		assert(!contains(r19Printed, ".borrow().clone()"), "unrelated &mut must not leave borrow().clone(): " + r19Printed);

		// Round 20: map.get(&k).cloned() + let Some(e) = e else { return None; } borrows entry.
		var r20MapExpr = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), r17ItemTy, null), "map"), r17ItemTy, null);
		var r20GetExpr = CoreAst.mkExpr(ECall(TCTMethod(r20MapExpr, "get"), [
			CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("key"), r17ItemTy, null))), null, null)
		]), r17OptItemTy, null);
		var r20ClonedExpr = CoreAst.mkExpr(ECall(TCTMethod(r20GetExpr, "cloned"), []), r17OptItemTy, null);
		var r20Fn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "get_entry",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: r17OptItemTy,
			body: [
				SLocal("entry", r17OptItemTy, TMLet, r20ClonedExpr, null),
				SExt(RSLetElse(
					PEnum("Option", "Some", [PBind("entry", false)]),
					CoreAst.mkExpr(EIdent("entry"), r17OptItemTy, null),
					[SReturn(CoreAst.mkExpr(EIdent("None"), r17OptItemTy, null), null)]
				)),
				SLocal("s", r15I32Ty, TMLet, CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("entry"), r17ItemTy, null), "slot"), r15I32Ty, null), null),
				SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("entry"), r17ItemTy, null), "val"), r17ItemTy, null)
				]), r17OptItemTy, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r20Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.MapGet", outputPath: "demo/map_get.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [DFunc(r20Fn)]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r20After = brbr.targets.rust.passes.RustSharedCellPass.run(r20Prog);
		var r20Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r20After.files[0]);
		assert(contains(r20Printed, "let Option::Some(entry) = self.map.get(&key) else"), "map.get borrow rewrites let-else: " + r20Printed);
		assert(!contains(r20Printed, ".cloned()"), "map.get borrow removes .cloned(): " + r20Printed);
		assert(contains(r20Printed, "return Some(entry.val.clone());"), "map.get borrow clones only returned field: " + r20Printed);

		// Round 24: immutable heavy struct gets wrapped in Rc<SData> + Deref; mutable struct stays flat.
		var r24ImmTy:TType<RustTyExt> = TTyNamed("demo.ImmRec", "ImmRec", []);
		var r24MutTy:TType<RustTyExt> = TTyNamed("demo.MutRec", "MutRec", []);
		var r24StrTy:TType<RustTyExt> = TTyScalar(TSString);
		var r24ImmStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.ImmRec",
			name: "ImmRec",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: false,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: {
				name: "new",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "label", label: null, ty: r24StrTy, isMutable: false, isOptional: false, isInout: false, span: null}],
				retType: r24ImmTy,
				body: [SReturn(CoreAst.mkExpr(EExt(REStructLit("Self", [
					{name: "label", value: CoreAst.mkExpr(EIdent("label"), r24StrTy, null)}
				], null)), r24ImmTy, null), null)],
				isStatic: true, isAsync: false, isOverride: false, span: null
			},
			fields: [{name: "label", ty: r24StrTy, visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: null}],
			methods: [],
			statics: [],
			staticMethods: [],
			span: null
		};
		var r24MutStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.MutRec",
			name: "MutRec",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: false,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: {
				name: "new",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "label", label: null, ty: r24StrTy, isMutable: false, isOptional: false, isInout: false, span: null}],
				retType: r24MutTy,
				body: [SReturn(CoreAst.mkExpr(EExt(REStructLit("Self", [
					{name: "label", value: CoreAst.mkExpr(EIdent("label"), r24StrTy, null)}
				], null)), r24MutTy, null), null)],
				isStatic: true, isAsync: false, isOverride: false, span: null
			},
			fields: [{name: "label", ty: r24StrTy, visibility: TVPublic, mutability: TMVar, isStatic: false, init: null, span: null}],
			methods: [],
			statics: [],
			staticMethods: [],
			span: null
		};
		var r24ReaderFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "read_and_mutate",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "a", label: null, ty: r24ImmTy, isMutable: false, isOptional: false, isInout: false, span: null},
				{name: "b", label: null, ty: r24MutTy, isMutable: true, isOptional: false, isInout: false, span: null}
			],
			retType: r24StrTy,
			body: [
				SAssign(
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("b"), r24MutTy, null), "label"), r24StrTy, null),
					null,
					CoreAst.mkExpr(ELit(TLString("x")), r24StrTy, null),
					null
				),
				SReturn(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("a"), r24ImmTy, null), "label"), r24StrTy, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r24Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.RcWrap", outputPath: "demo/rc_wrap.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [
					DExt(RDAttr(RADerive(["Clone", "Debug", "PartialEq"]), DClass(r24ImmStruct))),
					DExt(RDAttr(RADerive(["Clone", "Debug", "PartialEq"]), DClass(r24MutStruct))),
					DFunc(r24ReaderFn)
				]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r24After = brbr.targets.rust.passes.RustImmutableRcPass.run(r24Prog);
		var r24Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r24After.files[0]);
		assert(contains(r24Printed, "pub struct ImmRec(std::rc::Rc<ImmRecData>);"), "immutable heavy struct wrapped in Rc<SData>: " + r24Printed);
		assert(contains(r24Printed, "impl std::ops::Deref for ImmRec"), "immutable heavy struct implements Deref: " + r24Printed);
		assert(contains(r24Printed, "Self(std::rc::Rc::new(ImmRecData {"), "immutable ctor constructs Rc<SData>: " + r24Printed);
		assert(contains(r24Printed, "return a.label.clone();"), "non-Copy field move through Deref clones: " + r24Printed);
		assert(!contains(r24Printed, "pub struct MutRec(std::rc::Rc<MutRecData>);"), "mutable struct must not be wrapped in Rc: " + r24Printed);
		assert(contains(r24Printed, "pub struct MutRec {"), "mutable struct stays flat: " + r24Printed);

		// Round 27: static-reachable Send+Sync immutable struct uses Arc<SData>;
		// static-reachable non-Send+Sync struct stays flat; external REStructLit uses S::__from_data.
		var r27StaticTy:TType<RustTyExt> = TTyNamed("demo.StaticImmRec", "StaticImmRec", []);
		var r27StaticRcTy:TType<RustTyExt> = TTyNamed("demo.StaticRcRec", "StaticRcRec", []);
		var r27CellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(r24StrTy));
		var r27StaticStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.StaticImmRec",
			name: "StaticImmRec",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: false,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: {
				name: "new",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "label", label: null, ty: r24StrTy, isMutable: false, isOptional: false, isInout: false, span: null}],
				retType: r27StaticTy,
				body: [SReturn(CoreAst.mkExpr(EExt(REStructLit("Self", [
					{name: "label", value: CoreAst.mkExpr(EIdent("label"), r24StrTy, null)}
				], null)), r27StaticTy, null), null)],
				isStatic: true, isAsync: false, isOverride: false, span: null
			},
			fields: [{name: "label", ty: r24StrTy, visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: null}],
			methods: [],
			statics: [],
			staticMethods: [],
			span: null
		};
		var r27StaticRcStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.StaticRcRec",
			name: "StaticRcRec",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: false,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: {
				name: "new",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "cell", label: null, ty: r27CellTy, isMutable: false, isOptional: false, isInout: false, span: null}],
				retType: r27StaticRcTy,
				body: [SReturn(CoreAst.mkExpr(EExt(REStructLit("Self", [
					{name: "cell", value: CoreAst.mkExpr(EIdent("cell"), r27CellTy, null)}
				], null)), r27StaticRcTy, null), null)],
				isStatic: true, isAsync: false, isOverride: false, span: null
			},
			fields: [{name: "cell", ty: r27CellTy, visibility: TVPublic, mutability: TMFinal, isStatic: false, init: null, span: null}],
			methods: [],
			statics: [],
			staticMethods: [],
			span: null
		};
		var r27ExtHelperFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "copy_static_imm",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "label", label: null, ty: r24StrTy, isMutable: false, isOptional: false, isInout: false, span: null}],
			retType: r27StaticTy,
			body: [
				SReturn(CoreAst.mkExpr(EExt(REStructLit("StaticImmRec", [
					{name: "label", value: CoreAst.mkExpr(EIdent("label"), r24StrTy, null)}
				], null)), r27StaticTy, null), null)
			],
			isStatic: true, isAsync: false, isOverride: false, span: null
		};
		var r27Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.ArcWrap", outputPath: "demo/arc_wrap.rs", isTest: false,
				headerComments: [], imports: [], requiredHelpers: [],
				decls: [
					DExt(RDAttr(RADerive(["Clone", "Debug", "PartialEq"]), DClass(r27StaticStruct))),
					DExt(RDAttr(RADerive(["Clone", "Debug"]), DClass(r27StaticRcStruct))),
					DExt(RDStaticLazyLock("STATIC_IMM_DEFAULT", r27StaticTy, CoreAst.mkExpr(EIdent("todo"), r27StaticTy, null), RSMImmutableLazy, null)),
					DExt(RDStaticLazyLock("STATIC_RC_DEFAULT", r27StaticRcTy, CoreAst.mkExpr(EIdent("todo"), r27StaticRcTy, null), RSMImmutableLazy, null)),
					DFunc(r27ExtHelperFn)
				]
			}],
			entryPoint: null, testEntries: [], packageDeps: [], accessGrants: [], externBindings: []
		};
		var r27After = brbr.targets.rust.passes.RustImmutableRcPass.run(r27Prog);
		var r27Printed = RustPrinterDecl.printFile(RustPrintContext.create(), r27After.files[0]);
		assert(contains(r27Printed, "pub struct StaticImmRec(std::sync::Arc<StaticImmRecData>);"), "static-reachable Send+Sync struct wrapped in Arc<SData>: " + r27Printed);
		assert(contains(r27Printed, "Self(std::sync::Arc::new(StaticImmRecData {"), "Arc struct ctor constructs Arc<SData>: " + r27Printed);
		assert(contains(r27Printed, "pub fn __from_data(data: StaticImmRecData) -> Self"), "wrapped struct emits __from_data: " + r27Printed);
		assert(contains(r27Printed, "StaticImmRec::__from_data(StaticImmRecData {"), "external REStructLit rewrites to __from_data: " + r27Printed);
		assert(!contains(r27Printed, "pub struct StaticRcRec(std::rc::Rc<"), "static-reachable non-Send+Sync struct must not use Rc: " + r27Printed);
		assert(!contains(r27Printed, "pub struct StaticRcRec(std::sync::Arc<"), "static-reachable non-Send+Sync struct must not use Arc: " + r27Printed);
		assert(contains(r27Printed, "pub struct StaticRcRec {"), "static-reachable non-Send+Sync struct stays flat: " + r27Printed);

		// R37: zero-alloc string literal equality, zero-alloc SortedCompare::Fn, rust_str compare, empty builder().build() folding
		var r37StrTy = TTyScalar(TSString);
		var r37BoolTy = TTyScalar(TSBool);
		var r37VoidTy = TTyScalar(TSUnit);
		var r37EqExpr = CoreAst.mkExpr(EBinary(TBEq,
			CoreAst.mkExpr(EIdent("edge"), r37StrTy, null),
			CoreAst.mkExpr(ELit(TLString("End")), r37StrTy, null)
		), r37BoolTy, null);
		var r37EqPrinted = RustPrinterExpr.printExpr(RustPrintContext.create(), r37EqExpr);
		assert(contains(r37EqPrinted, "== \"End\""), "string literal equality must avoid .to_string().as_str(): " + r37EqPrinted);
		assert(!contains(r37EqPrinted, "to_string()"), "string literal equality must not allocate via to_string(): " + r37EqPrinted);

		var r37CmpArg = CoreAst.mkExpr(EIdent("SortedTable::sorted_table_compare_strings"), r37VoidTy, null);
		var r37MapBuilderCall = CoreAst.mkExpr(ECall(TCTStaticMethod("SortedTable", "map_builder"), [r37CmpArg]), r37VoidTy, null);
		var r37MapBuilderPrinted = RustPrinterExpr.printExpr(RustPrintContext.create(), r37MapBuilderCall);
		assert(contains(r37MapBuilderPrinted, "sorted_table_compare_rust_str(__a, __b)"), "string table builder must use zero-alloc sorted_table_compare_rust_str: " + r37MapBuilderPrinted);
		assert(!contains(r37MapBuilderPrinted, "UString::from("), "string table builder must not allocate UString per compare: " + r37MapBuilderPrinted);

		var r37RuntimeSrc = RustRuntime.SORTED_TABLE_SOURCE;
		assert(contains(r37RuntimeSrc, "pub enum SortedCompare<K>"), "SortedTable runtime must define SortedCompare<K>");
		assert(contains(r37RuntimeSrc, "SortedCompare::Fn(sorted_table_ord_compare::<K>)"), "ord builders/defaults must avoid Rc<RefCell<dyn FnMut>>");
		assert(contains(r37RuntimeSrc, "pub fn sorted_table_compare_rust_str"), "SortedTable must provide sorted_table_compare_rust_str");
		assert(contains(r37RuntimeSrc, "if total == 0 {"), "SortedTable builders must fast-path empty tables");
		assert(contains(r37RuntimeSrc, "let strictly_sorted ="), "SortedTable builders must fast-path strictly sorted tables");

		// R38: inclusive SForRange & while counter capacity promotion, Option match borrow, array_concat(vec![...], rest)
		var r38StrTy = CoreAst.stringType();
		var r38I32Ty = CoreAst.int32Type();
		var r38VecTy = TTyArray(r38I32Ty, false);
		var r38OptTy = TTyNullable(r38StrTy);
		var r38EmptyVec = CoreAst.mkExpr(EExt(REVecMacro([])), r38VecTy, null);
		var r38One = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), r38I32Ty, null);
		var r38Zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null);
		var r38End = CoreAst.mkExpr(EIdent("end"), r38I32Ty, null);
		var r38Push = SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("v"), r38VecTy, null), "push"), [CoreAst.mkExpr(EIdent("i"), r38I32Ty, null)]), r37VoidTy, null), null);
		var r38IncFor = SForRange("i", r38Zero, r38End, true, [r38Push], null);
		var r38VecForOut = brbr.targets.rust.passes.RustVecOptPass.runStmts([SLocal("v", r38VecTy, TMVar, r38EmptyVec, null), r38IncFor]);
		var r38VecForStr = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r38VecForOut);
		assert(contains(r38VecForStr, "Vec::with_capacity(") && (contains(r38VecForStr, "saturating_add(1)") || contains(r38VecForStr, "+ 1") || contains(r38VecForStr, "wrapping_add(end, 1)")), "inclusive SForRange promotes with_capacity(end + 1): " + r38VecForStr);

		var r38WhileCond = CoreAst.mkExpr(EBinary(TBLtEq, CoreAst.mkExpr(EIdent("i"), r38I32Ty, null), r38End), r37BoolTy, null);
		var r38WhileInc = SAssign(CoreAst.mkExpr(EIdent("i"), r38I32Ty, null), TBAdd, r38One, null);
		var r38WhileOut = brbr.targets.rust.passes.RustVecOptPass.runStmts([
			SLocal("v", r38VecTy, TMVar, r38EmptyVec, null),
			SLocal("i", r38I32Ty, TMVar, r38Zero, null),
			SWhile(r38WhileCond, [r38Push, r38WhileInc], null)
		]);
		var r38WhileStr = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r38WhileOut);
		assert(contains(r38WhileStr, "Vec::with_capacity(") && (contains(r38WhileStr, "saturating_add(1)") || contains(r38WhileStr, "+ 1") || contains(r38WhileStr, "wrapping_add(end, 1)")), "while i <= end promotes with_capacity(end + 1): " + r38WhileStr);

		var r38UnwrapMatch = CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("opt"), r38OptTy, null))), r38OptTy, null),
			[
				{pat: PEnum("Option", "Some", [PBind("val", false)]), guard: null, value: CoreAst.mkExpr(EIdent("val"), r38StrTy, null)},
				{pat: PEnum("Option", "None", []), guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), r38StrTy, null)}
			]
		)), r38StrTy, null);
		var r38RefUnwrap = RustPrinterExpr.printExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(false, r38UnwrapMatch)), TTyExt(RTRef(false, null, r38StrTy)), null));
		assert(contains(r38RefUnwrap, "match &opt") && !contains(r38RefUnwrap, ".clone()"), "RERef over Option unwrap match borrows without clone: " + r38RefUnwrap);

		var r38BorrowMatch = CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("opt"), r38OptTy, null))), r38OptTy, null),
			[
				{pat: PEnum("Option", "Some", [PBind("r", false)]), guard: null, value: CoreAst.mkExpr(ECall(TCTStaticMethod("Helper", "score"), [CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("r"), r38StrTy, null))), TTyExt(RTRef(false, null, r38StrTy)), null)]), r38I32Ty, null)},
				{pat: PWildcard, guard: null, value: r38Zero}
			]
		)), r38I32Ty, null);
		var r38BorrowMatchStr = RustPrinterExpr.printExpr(RustPrintContext.create(), r38BorrowMatch);
		assert(contains(r38BorrowMatchStr, "match &opt") && contains(r38BorrowMatchStr, "Helper::score(r)") && !contains(r38BorrowMatchStr, ".clone()"), "REMatchArm borrows Option when Some binding only used by ref: " + r38BorrowMatchStr);

		var r38ConcatExpr = CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "array_concat"], [
			CoreAst.mkExpr(EExt(REVecMacro([CoreAst.mkExpr(EIdent("first"), r38I32Ty, null)])), r38VecTy, null),
			CoreAst.mkExpr(EIdent("future"), r38VecTy, null)
		])), r38VecTy, null);
		var r38ConcatStr = RustPrinterExpr.printExpr(RustPrintContext.create(), r38ConcatExpr);
		assert(contains(r38ConcatStr, "Vec::with_capacity(1 + __ac_rest.len())") && contains(r38ConcatStr, "__ac_out.extend(__ac_rest)"), "array_concat(vec![first], rest) avoids temp Vec alloc: " + r38ConcatStr);

		// R39: empty enumName Option unwrap borrow in RERef and EField
		var r39F64Ty = CoreAst.floatType(64, bir.FloatRole.FRValue);
		var r39UnwrapEmptyEnum = CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("opt"), r38OptTy, null))), r38OptTy, null),
			[
				{pat: PEnum("", "Some", [PBind("v", false)]), guard: null, value: CoreAst.mkExpr(EIdent("v"), r38StrTy, null)},
				{pat: PEnum("", "None", []), guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), r38StrTy, null)}
			]
		)), r38StrTy, null);
		var r39RefEmptyEnum = RustPrinterExpr.printExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(false, r39UnwrapEmptyEnum)), TTyExt(RTRef(false, null, r38StrTy)), null));
		assert(contains(r39RefEmptyEnum, "match &opt") && !contains(r39RefEmptyEnum, ".clone()"), "RERef over empty-enumName Option unwrap match borrows without clone: " + r39RefEmptyEnum);

		var r39FieldUnwrap = CoreAst.mkExpr(EField(r39UnwrapEmptyEnum, "leading_natural"), r39F64Ty, null);
		var r39FieldUnwrapStr = RustPrinterExpr.printExpr(RustPrintContext.create(), r39FieldUnwrap);
		assert(contains(r39FieldUnwrapStr, "(match &opt") && contains(r39FieldUnwrapStr, ").leading_natural") && !contains(r39FieldUnwrapStr, ".clone()"), "EField over Option unwrap match borrows without clone: " + r39FieldUnwrapStr);

		var r39BorrowEmptyMatch = CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("opt"), r38OptTy, null))), r38OptTy, null),
			[
				{pat: PEnum("", "Some", [PBind("r", false)]), guard: null, value: CoreAst.mkExpr(ECall(TCTStaticMethod("Helper", "score"), [CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("r"), r38StrTy, null))), TTyExt(RTRef(false, null, r38StrTy)), null)]), r38I32Ty, null)},
				{pat: PWildcard, guard: null, value: r38Zero}
			]
		)), r38I32Ty, null);
		var r39BorrowEmptyMatchStr = RustPrinterExpr.printExpr(RustPrintContext.create(), r39BorrowEmptyMatch);
		assert(contains(r39BorrowEmptyMatchStr, "match &opt") && contains(r39BorrowEmptyMatchStr, "Helper::score(r)") && !contains(r39BorrowEmptyMatchStr, ".clone()"), "REMatchArm borrows empty-enumName Option when Some binding only used by ref: " + r39BorrowEmptyMatchStr);

		// R40: REClone over non-lvalue field access does not double-clone (.clone().clone())
		var r40CallExpr = CoreAst.mkExpr(ECall(TCTStaticMethod("Helper", "make"), []), TTyNamed("demo", "Boxed", []), null);
		var r40FieldExpr = CoreAst.mkExpr(EField(r40CallExpr, "lines"), r38VecTy, null);
		var r40DoubleCloneStr = RustPrinterExpr.printExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REClone(r40FieldExpr)), r38VecTy, null));
		assert(contains(r40DoubleCloneStr, "Helper::make().lines.clone()") && !contains(r40DoubleCloneStr, ".clone().clone()"), "REClone over non-lvalue EField does not emit .clone().clone(): " + r40DoubleCloneStr);

		// R40: SReturn inside a loop moves outer owned non-ref local without cloning
		var r40LoopRet = SWhile(
			CoreAst.mkExpr(ELit(TLBool(true)), r37BoolTy, null),
			[SIf(
				CoreAst.mkExpr(EBinary(TBGt, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("lines"), r38VecTy, null), "len"), []), r38I32Ty, null), r38One), r37BoolTy, null),
				[SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("Ok", null), [CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("lines"), r38VecTy, null))), r38VecTy, null)]), TTyNamed("", "Result", [r38VecTy, r38StrTy]), null), null)],
				null,
				null
			)],
			null
		);
		var r40LoopOut = brbr.targets.rust.passes.RustCloneElidePass.runStmts([
			SLocal("lines", r38VecTy, TMVar, r38EmptyVec, null),
			r40LoopRet
		]);
		var r40LoopStr = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r40LoopOut);
		assert(contains(r40LoopStr, "return Ok(lines)") && !contains(r40LoopStr, "lines.clone()"), "SReturn inside SWhile moves outer owned local: " + r40LoopStr);

		var r40AutoFile = brbr.targets.rust.passes.RustAutoClonePass.runFile({
			moduleName: "r40_test",
			outputPath: "r40_test.rs",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DFunc({
				name: "f",
				visibility: TVPublic,
				typeParams: [],
				params: [],
				retType: TTyNamed("", "Result", [r38VecTy, r38StrTy]),
				body: r40LoopOut,
				isStatic: false,
				isAsync: false,
				isOverride: false,
				span: null
			})]
		});
		var r40AutoBody = switch (r40AutoFile.decls[0]) {
			case DFunc(fn): fn.body;
			case _: [];
		};
		var r40AutoLoopStr = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r40AutoBody);
		assert(contains(r40AutoLoopStr, "return Ok(lines)") && !contains(r40AutoLoopStr, "lines.clone()"), "RustAutoClonePass does not re-clone local in SReturn inside SWhile: " + r40AutoLoopStr);

		var r43StrVecTy = TTyArray(r38StrTy, false);
		var r43EdgesRef = CoreAst.mkExpr(EIdent("edges"), r43StrVecTy, null);
		var r43EdgeRef = CoreAst.mkExpr(EIdent("edge"), r38StrTy, null);
		var r43EndLit = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("End")), r38StrTy, null), "to_string"), []), r38StrTy, null);
		var r43StartLit = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("Start")), r38StrTy, null), "to_string"), []), r38StrTy, null);
		var r43VecOut = brbr.targets.rust.passes.RustVecOptPass.runStmts([
			SLocal("edges", r43StrVecTy, TMVar, CoreAst.mkExpr(EExt(REVecMacro([])), r43StrVecTy, null), null),
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(r43EdgesRef, "push"), [r43EndLit]), r37VoidTy, null), null),
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(r43EdgesRef, "push"), [r43StartLit]), r37VoidTy, null), null),
			SLocal("edge", r38StrTy, TMConst, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIndex(r43EdgesRef, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null)), r38StrTy, null))), r38StrTy, null), null),
			SLocal("is_end", r37BoolTy, TMConst, CoreAst.mkExpr(EBinary(TBEq, r43EdgeRef, r43EndLit), r37BoolTy, null), null)
		]);
		var r43VecStr = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r43VecOut);
		assert(contains(r43VecStr, "Vec<&'static str>"), "RustVecOptPass lowers literal-only Vec<String> to Vec<&'static str>: " + r43VecStr);
		assert(contains(r43VecStr, "edges.push(\"End\")") && contains(r43VecStr, "edge == \"End\""), "RustVecOptPass strips to_string on push and compare: " + r43VecStr);
		assert(!contains(r43VecStr, ".clone()") && !contains(r43VecStr, ".as_str()"), "RustVecOptPass avoids clone and as_str on &'static str: " + r43VecStr);

		var r44BufRef = CoreAst.mkExpr(EIdent("buf"), r38StrTy, null);
		var r44LitToStr = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("U+")), r38StrTy, null), "to_string"), []), r38StrTy, null);
		var r44PushLit = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECall(TCTMethod(r44BufRef, "push_str"), [r44LitToStr]), r37VoidTy, null));
		assert(r44PushLit == "buf.push_str(\"U+\")", "push_str strips literal to_string: " + r44PushLit);

		var r44SrcRef = CoreAst.mkExpr(EIdent("src"), r38StrTy, null);
		var r44RedundRef = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(ECall(TCTMethod(r44SrcRef, "to_string"), []), r38StrTy, null))), TTyExt(RTRef(false, null, r38StrTy)), null));
		assert(r44RedundRef == "&src", "RERef strips redundant to_string on String: " + r44RedundRef);

		var r44SubCall = CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_substring"], [r44SrcRef, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null), CoreAst.mkExpr(ELit(TLInt("1", 32, true)), r38I32Ty, null)])), r38StrTy, null);
		var r44Fmt = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REFormatMacro("{}{}", [r44LitToStr, r44SubCall])), r38StrTy, null));
		assert(contains(r44Fmt, "\"U+\"") && !contains(r44Fmt, ".to_string()") && contains(r44Fmt, "str_substring_view"), "format! strips literal to_string and uses str_substring_view: " + r44Fmt);

		var r44EnumStr = RustPrinterDecl.printFile(RustPrintContext.create(), {
			moduleName: "r44_enum",
			outputPath: "r44_enum.rs",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DEnum({
				name: "R44Role",
				fullName: "R44Role",
				visibility: TVPublic,
				typeParams: [],
				variants: [{name: "A", fields: [], index: 0, span: null}, {name: "B", fields: [], index: 1, span: null}],
				isSealed: false,
				isIndirect: false,
				span: null
			})]
		});
		assert(contains(r44EnumStr, "pub fn __enum_constructor_str(&self) -> &'static str") && contains(r44EnumStr, "f.write_str(self.__enum_constructor_str())"), "Enum Display::fmt uses zero-alloc __enum_constructor_str: " + r44EnumStr);

		var r45PushSub = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECall(TCTMethod(r44BufRef, "push_str"), [r44SubCall]), r37VoidTy, null));
		assert(contains(r45PushSub, "str_substring_view") && !contains(r45PushSub, "str_substring("), "push_str lowers str_substring to str_substring_view: " + r45PushSub);

		var r45PolicyRef = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), r38StrTy, null), "policy"), r38StrTy, null);
		var r45FmtClone = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REFormatMacro("{}", [CoreAst.mkExpr(EExt(REClone(r45PolicyRef)), r38StrTy, null)])), r38StrTy, null));
		assert(r45FmtClone == "format!(\"{}\", self.policy)", "format! strips redundant clone on non-borrowed arg: " + r45FmtClone);

		var r45ResIdent = CoreAst.mkExpr(EIdent("_boring_res_0"), r38StrTy, null);
		var r45ResMatch = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REMatchArm(CoreAst.mkExpr(EExt(REClone(r45ResIdent)), r38StrTy, null), [
			{pat: PWildcard, guard: null, value: CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null)}
		])), r38I32Ty, null));
		assert(r45ResMatch == "match _boring_res_0 { _ => 0 }", "REMatchArm moves single-use _boring_res_ without clone: " + r45ResMatch);

		var r46CharAtCall = CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_char_at"], [r44SrcRef, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null)])), r38StrTy, null);
		var r46PushChar = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECall(TCTMethod(r44BufRef, "push_str"), [r46CharAtCall]), r37VoidTy, null));
		assert(contains(r46PushChar, "str_char_at_view") && !contains(r46PushChar, "str_char_at("), "push_str lowers str_char_at to str_char_at_view: " + r46PushChar);

		var r46EqChar = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(TBEq, r46CharAtCall, CoreAst.mkExpr(ELit(TLString(" ")), r38StrTy, null)), r37BoolTy, null));
		assert(contains(r46EqChar, "str_char_at_view") && !contains(r46EqChar, "str_char_at("), "string == lowers str_char_at to str_char_at_view: " + r46EqChar);

		var r46SubFind = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECall(TCTMethod(r44SubCall, "find"), [CoreAst.mkExpr(ELit(TLString(" ")), r38StrTy, null)]), r38I32Ty, null));
		assert(contains(r46SubFind, "str_substring_view") && !contains(r46SubFind, "str_substring("), "read-only method receiver lowers str_substring to str_substring_view: " + r46SubFind);

		var r46FmtField = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REFormatMacro("{}", [r45PolicyRef])), r38StrTy, null));
		assert(r46FmtField == "format!(\"{}\", self.policy)", "format! borrows EField directly without clone: " + r46FmtField);

		var r46OptRef = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("ch"), TTyNullable(r38StrTy), null))), TTyNullable(r38StrTy), null);
		var r46OptMatch = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REStructEnumMatch(r46OptRef, [
			{isWildcard: false, enumName: "Option", variantName: "Some", fields: [{name: "0", bind: "ch"}], value: CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("ch"), r38StrTy, null))), r38StrTy, null)},
			{isWildcard: true, enumName: "", variantName: "", fields: [], value: CoreAst.mkExpr(ELit(TLBool(false)), r37BoolTy, null)}
		])), r37BoolTy, null));
		assert(contains(r46OptMatch, "match &ch { Option::Some(ch) =>") && !contains(r46OptMatch, ".clone()"), "REStructEnumMatch borrows Option subject without clone: " + r46OptMatch);

		var r47Ctx = RustPrintContext.create();
		r47Ctx.borrowedImmutParams = ["ch" => true];
		var r47OptMatch = RustPrinterExpr.printRootExpr(r47Ctx, CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EIdent("ch"), TTyNullable(r38StrTy), null),
			[
				{pat: PEnum("Option", "Some", [PBind("ch", false)]), guard: null, value: CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("ch"), r38StrTy, null))), r38StrTy, null)},
				{pat: PWildcard, guard: null, value: CoreAst.mkExpr(ELit(TLBool(false)), r37BoolTy, null)}
			]
		)), r37BoolTy, null));
		assert(contains(r47OptMatch, "match ch { Option::Some(ch) =>") && !contains(r47OptMatch, ".clone()"), "REMatchArm borrows Option from borrowedImmutParams without clone: " + r47OptMatch);

		var r47FieldMatch = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("ink"), TTyNullable(TTyNamed("Ink", "Ink", [])), null))), TTyNullable(TTyNamed("Ink", "Ink", [])), null),
			[
				{pat: PEnum("Option", "Some", [PBind("ink", false)]), guard: null, value: CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("ink"), TTyNamed("Ink", "Ink", []), null), "advance"), r38I32Ty, null)},
				{pat: PWildcard, guard: null, value: CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null)}
			]
		)), r38I32Ty, null));
		assert(contains(r47FieldMatch, "match &ink { Option::Some(ink) => ink.advance") && !contains(r47FieldMatch, ".clone()"), "REMatchArm borrows Option when accessing Copy scalar field: " + r47FieldMatch);

		var r47W = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmt(RustPrintContext.create(), r47W, SAssign(r44BufRef, TBAdd, r46CharAtCall, null));
		var r47AddStr = StringTools.trim(r47W.finish());
		assert(contains(r47AddStr, "buf.push_str(crate::boring_rt::str_char_at_view(") && !contains(r47AddStr, "str_char_at("), "String += str_char_at lowers to push_str view: " + r47AddStr);

		var r48ArcExpr = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECast(
			CoreAst.mkExpr(EExt(REVecMacro([CoreAst.mkExpr(ELit(TLInt("1", 32, true)), r38I32Ty, null)])), TTyArray(r38I32Ty, false), null),
			TTyArray(r38I32Ty, true),
			null
		), TTyArray(r38I32Ty, true), null));
		assert(r48ArcExpr == "std::sync::Arc::from([1])", "ECast to Arc<[T]> emits Arc::from([...]) without vec!: " + r48ArcExpr);

		var r48ArcEmpty = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECast(
			CoreAst.mkExpr(EExt(REVecMacro([])), TTyArray(r38I32Ty, false), null),
			TTyArray(r38I32Ty, true),
			null
		), TTyArray(r38I32Ty, true), null));
		assert(r48ArcEmpty == "std::sync::Arc::from([])", "ECast empty vec to Arc<[T]> emits Arc::from([]): " + r48ArcEmpty);

		var r48ArcPath = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REPathCall(
			["std", "sync", "Arc", "from"],
			[CoreAst.mkExpr(EExt(REVecMacro([CoreAst.mkExpr(ELit(TLInt("1", 32, true)), r38I32Ty, null)])), TTyArray(r38I32Ty, false), null)]
		)), TTyArray(r38I32Ty, true), null));
		assert(r48ArcPath == "std::sync::Arc::from([1])", "REPathCall Arc::from(vec![...]) emits Arc::from([...]): " + r48ArcPath);

		// Round 49: &String -> &str, zero-alloc literal/view/enum_constructor_str, and &str clone -> to_string().
		var r49RefStrTy = TTyExt(RTRef(false, null, TTyScalar(TSString)));
		assert(RustPrinterType.printType(r49RefStrTy) == "&str", "RTRef(false, TSString) prints as &str");

		var r49RefLit = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(ELit(TLString("abc")), TTyScalar(TSString), null))), r49RefStrTy, null));
		assert(r49RefLit == "\"abc\"", "RERef on string literal emits literal directly: " + r49RefLit);

		var r49SubCall = CoreAst.mkExpr(EExt(REPathCall(
			["crate", "boring_rt", "str_substring"],
			[
				CoreAst.mkExpr(EIdent("src"), TTyScalar(TSString), null),
				CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null),
				CoreAst.mkExpr(ELit(TLInt("2", 32, true)), r38I32Ty, null)
			]
		)), TTyScalar(TSString), null);
		var r49RefSub = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(false, r49SubCall)), r49RefStrTy, null));
		assert(contains(r49RefSub, "str_substring_view(") && !contains(r49RefSub, "str_substring("), "RERef on str_substring emits str_substring_view: " + r49RefSub);

		var r49EnumCtor = CoreAst.mkExpr(ECall(TCTStaticMethod("Type", "enum_constructor"), [CoreAst.mkExpr(EIdent("ev"), TTyNamed("Ev", "Ev", []), null)]), TTyScalar(TSString), null);
		var r49RefCtor = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(RERef(false, r49EnumCtor)), r49RefStrTy, null));
		assert(r49RefCtor == "(ev).__enum_constructor_str()", "RERef on enum_constructor emits __enum_constructor_str: " + r49RefCtor);

		var r49FmtCtor = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REFormatMacro("{}", [r49EnumCtor])), TTyScalar(TSString), null));
		assert(contains(r49FmtCtor, ".__enum_constructor_str()"), "REFormatMacro on enum_constructor emits __enum_constructor_str: " + r49FmtCtor);

		var r49W = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmt(RustPrintContext.create(), r49W, SAssign(r44BufRef, TBAdd, r49EnumCtor, null));
		var r49AddCtor = StringTools.trim(r49W.finish());
		assert(r49AddCtor == "buf.push_str(ev.__enum_constructor_str());", "String += enum_constructor emits push_str(__enum_constructor_str): " + r49AddCtor);

		var r49Ctx = RustPrintContext.create();
		r49Ctx.borrowedStrParams = ["s" => true];
		var r49CloneStr = RustPrinterExpr.printRootExpr(r49Ctx, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("s"), r49RefStrTy, null))), TTyScalar(TSString), null));
		var r49CloneDerefStr = RustPrinterExpr.printRootExpr(r49Ctx, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent("s"), r49RefStrTy, null))), TTyScalar(TSString), null))), TTyScalar(TSString), null));
		assert(r49CloneStr == "s.to_string()", "REClone on borrowed &str emits to_string(): " + r49CloneStr);
		assert(r49CloneDerefStr == "s.to_string()", "REClone on deref of borrowed &str emits to_string(): " + r49CloneDerefStr);

		// Round 50: REStructLit hoist-before-move & zero-alloc SortedMap/SortedSet &str lookups.
		var r50RangeTy = TTyNamed("TextRange", "TextRange", []);
		var r50Struct = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REStructLit(
			"ShapingInputData",
			[
				{name: "text", value: CoreAst.mkExpr(EIdent("text"), TTyScalar(TSString), null)},
				{name: "range", value: CoreAst.mkExpr(EIdent("range"), r50RangeTy, null)},
				{name: "display_text", value: CoreAst.mkExpr(EExt(REPathCall(
					["crate", "boring_rt", "str_substring"],
					[
						CoreAst.mkExpr(EIdent("text"), TTyScalar(TSString), null),
						CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("range"), r50RangeTy, null), "start"), r38I32Ty, null),
						CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("range"), r50RangeTy, null), "end"), r38I32Ty, null)
					]
				)), TTyScalar(TSString), null)}
			],
			null
		)), TTyNamed("ShapingInputData", "ShapingInputData", []), null));
		assert(contains(r50Struct, "let __sf_2 =") && contains(r50Struct, "text: text,") && contains(r50Struct, "range: range,") && !contains(r50Struct, ".clone()"), "REStructLit hoists borrowing field to avoid cloning moved idents: " + r50Struct);

		var r50MapTy = TTyNamed("SortedMap", "SortedMapTable", [TTyScalar(TSString), r38I32Ty]);
		var r50MapGet = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECall(
			TCTMethod(CoreAst.mkExpr(EIdent("m"), r50MapTy, null), "get"),
			[CoreAst.mkExpr(ELit(TLString("key")), TTyScalar(TSString), null)]
		), TTyNullable(r38I32Ty), null));
		assert(r50MapGet == "m.get_str(\"key\")", "SortedMapTable::get on string lit emits get_str: " + r50MapGet);

		var r50SetTy = TTyNamed("SortedSet", "SortedSetTable", [TTyScalar(TSString)]);
		var r50SetHas = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECall(
			TCTMethod(CoreAst.mkExpr(EIdent("st"), r50SetTy, null), "has"),
			[CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(ELit(TLString("k")), TTyScalar(TSString), null))), r49RefStrTy, null)]
		), r37BoolTy, null));
		assert(r50SetHas == "st.has_str(\"k\")", "SortedSetTable::has on &str emits has_str: " + r50SetHas);

		// Round 51: REStructLit hoists borrowing field even when earlier field was wrapped in REClone,
		// and ignores shadowed Option::Some(id) => id arms; REMatchArm borrows Option with null isMut bind.
		var r51Struct = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REStructLit(
			"ShapingInputData",
			[
				{name: "text", value: CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("text"), TTyScalar(TSString), null))), TTyScalar(TSString), null)},
				{name: "range", value: CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("range"), r50RangeTy, null))), r50RangeTy, null)},
				{name: "display_text", value: CoreAst.mkExpr(EExt(REMatchArm(
					CoreAst.mkExpr(EIdent("display_text"), TTyNullable(TTyScalar(TSString)), null),
					[
						{pat: PEnum("Option", "Some", [PBind("display_text", false)]), guard: null, value: CoreAst.mkExpr(EIdent("display_text"), TTyScalar(TSString), null)},
						{pat: PWildcard, guard: null, value: CoreAst.mkExpr(EExt(REPathCall(
							["crate", "boring_rt", "str_substring"],
							[
								CoreAst.mkExpr(EIdent("text"), TTyScalar(TSString), null),
								CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("range"), r50RangeTy, null), "start"), r38I32Ty, null),
								CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("range"), r50RangeTy, null), "end"), r38I32Ty, null)
							]
						)), TTyScalar(TSString), null)}
					]
				)), TTyScalar(TSString), null)}
			],
			null
		)), TTyNamed("ShapingInputData", "ShapingInputData", []), null));
		assert(contains(r51Struct, "let __sf_2 =") && contains(r51Struct, "text: text,") && contains(r51Struct, "range: range,") && !contains(r51Struct, ".clone()"), "R51 REStructLit strips REClone when hoisting later field: " + r51Struct);

		var r51OptMatch = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("opt_ch"), TTyNullable(TTyScalar(TSString)), null))), TTyNullable(TTyScalar(TSString)), null),
			[
				{pat: PEnum("Option", "Some", [PBind("ch", null)]), guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["ClreqPunctuationPolicies", "is_ascii_point_mark"], [CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("ch"), TTyScalar(TSString), null))), TTyScalar(TSString), null))), r49RefStrTy, null)])), r37BoolTy, null)},
				{pat: PWildcard, guard: null, value: CoreAst.mkExpr(ELit(TLBool(false)), r37BoolTy, null)}
			]
		)), r37BoolTy, null));
		assert(contains(r51OptMatch, "match &opt_ch {") && !contains(r51OptMatch, ".clone()"), "R51 REMatchArm borrows Option with null isMut bind and ref-of-clone: " + r51OptMatch);

		// Round 52: asStrCmpOperand skips .as_str() on borrowed &str (RTRef(_, _, TSString)).
		var r52StrCmp = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(
			TBEq,
			CoreAst.mkExpr(EIdent("src"), r49RefStrTy, null),
			CoreAst.mkExpr(ELit(TLString("abc")), TTyScalar(TSString), null)
		), r37BoolTy, null));
		assert(r52StrCmp == "src == \"abc\"", "R52 borrowed &str equality skips .as_str(): " + r52StrCmp);

		// Round 53: borrowed &str == literal skips .to_string()/.as_str() and TCTClosure strips __argN clone.
		var r53RefStrNamedTy = TTyExt(RTRef(false, null, TTyNamed("str", "str", [])));
		var r53EdgeCmp = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(
			TBEq,
			CoreAst.mkExpr(EIdent("edge"), r53RefStrNamedTy, null),
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("End")), TTyScalar(TSString), null), "to_string"), []), TTyScalar(TSString), null)
		), r37BoolTy, null));
		assert(r53EdgeCmp == "edge == \"End\"", "R53 &str local equality skips .to_string(): " + r53EdgeCmp);

		var r53ClosureCall = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECall(
			TCTClosure(CoreAst.mkExpr(EIdent("__fn_guard"), r15DynFnTy, null)),
			[CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("__arg0"), TTyScalar(TSString), null))), TTyScalar(TSString), null)]
		), r38I32Ty, null));
		assert(r53ClosureCall == "__fn_guard(__arg0)", "R53 TCTClosure strips .clone() on __arg0: " + r53ClosureCall);

		// Round 54: fold encode_utf16().count() zero checks to O(1) is_empty().
		var r54Utf16Count = CoreAst.mkExpr(ECast(
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("s"), TTyScalar(TSString), null), "encode_utf16"), []), r38I32Ty, null), "count"), []), r38I32Ty, null),
			r38I32Ty,
			null
		), r38I32Ty, null);
		var r54GtZero = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(TBGt, r54Utf16Count, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null)), r37BoolTy, null));
		assert(r54GtZero == "!s.is_empty()", "R54 encode_utf16().count() > 0 folds to !s.is_empty(): " + r54GtZero);
		var r54EqZero = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EBinary(TBEq, r54Utf16Count, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null)), r37BoolTy, null));
		assert(r54EqZero == "s.is_empty()", "R54 encode_utf16().count() == 0 folds to s.is_empty(): " + r54EqZero);

		// Round 55: SWhile hoists Utf16View when loop uses str_char_code_at, and __utf16_len_ otherwise.
		var r55SourceUtf16 = CoreAst.mkExpr(ECast(
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("source"), TTyScalar(TSString), null), "encode_utf16"), []), r38I32Ty, null), "count"), []), r38I32Ty, null),
			r38I32Ty,
			null
		), r38I32Ty, null);
		var r55Cond = CoreAst.mkExpr(EBinary(TBLt, CoreAst.mkExpr(EIdent("i"), r38I32Ty, null), r55SourceUtf16), r37BoolTy, null);
		var r55CcCall = CoreAst.mkExpr(EExt(REPathCall(
			["crate", "boring_rt", "str_char_code_at"],
			[
				CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("source"), TTyScalar(TSString), null))), r49RefStrTy, null),
				CoreAst.mkExpr(EIdent("i"), r38I32Ty, null)
			]
		)), r38I32Ty, null);
		var r55W1 = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmt(RustPrintContext.create(), r55W1, SWhile(r55Cond, [SLocal("c", r38I32Ty, TMLet, r55CcCall, null)], null));
		var r55Out1 = r55W1.finish();
		assert(contains(r55Out1, "let __utf16_source = crate::boring_rt::Utf16View::new(&(source));") && contains(r55Out1, "while i < __utf16_source.len()") && contains(r55Out1, "__utf16_source.char_code_at(i)"), "R55 SWhile hoists Utf16View: " + r55Out1);

		var r55W2 = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmt(RustPrintContext.create(), r55W2, SWhile(r55Cond, [SExpr(CoreAst.mkExpr(EIdent("i"), r38I32Ty, null), null)], null));
		var r55Out2 = r55W2.finish();
		assert(contains(r55Out2, "let __utf16_len_source: i32 = source.encode_utf16().count() as i32;") && contains(r55Out2, "while i < __utf16_len_source"), "R55 SWhile hoists __utf16_len_: " + r55Out2);

		// Round 56: SForRange hoists Utf16View even without encode_utf16 in range end,
		// and read-only local String field clone aliases to &str.
		var r56W1 = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmt(RustPrintContext.create(), r56W1, SForRange("i", CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null), CoreAst.mkExpr(EIdent("n"), r38I32Ty, null), false, [SLocal("c", r38I32Ty, TMLet, r55CcCall, null)], null));
		var r56Out1 = r56W1.finish();
		assert(contains(r56Out1, "let __utf16_source = crate::boring_rt::Utf16View::new(&(source));") && contains(r56Out1, "__utf16_source.char_code_at(i)"), "R56 SForRange hoists Utf16View from body char_code_at: " + r56Out1);

		var r56W2 = new brbr.printer.SourceWriter("    ");
		var r56SelfText = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), TTyNamed("Planner", "Planner", []), null), "text"), TTyScalar(TSString), null);
		var r56SubCall = CoreAst.mkExpr(EExt(REPathCall(
			["crate", "boring_rt", "str_substring"],
			[
				CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("text"), TTyScalar(TSString), null))), r49RefStrTy, null),
				CoreAst.mkExpr(ELit(TLInt("0", 32, true)), r38I32Ty, null),
				CoreAst.mkExpr(ELit(TLInt("1", 32, true)), r38I32Ty, null)
			]
		)), TTyScalar(TSString), null);
		RustPrinterStmt.printStmts(RustPrintContext.create(), r56W2, [
			SLocal("text", TTyScalar(TSString), TMLet, CoreAst.mkExpr(EExt(REClone(r56SelfText)), TTyScalar(TSString), null), null),
			SLocal("w", TTyScalar(TSString), TMLet, r56SubCall, null)
		]);
		var r56Out2 = r56W2.finish();
		assert(contains(r56Out2, "let text: &str = self.text.as_str();"), "R56 read-only local String field clone aliases to &str: " + r56Out2);

		// Round 57: local &str field alias works across REIfExpr and REFormatMacro.
		var r57W = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmts(RustPrintContext.create(), r57W, [
			SLocal("text", TTyScalar(TSString), TMLet, CoreAst.mkExpr(EExt(REClone(r56SelfText)), TTyScalar(TSString), null), null),
			SLocal("w", TTyScalar(TSString), TMLet, CoreAst.mkExpr(EExt(REIfExpr(CoreAst.mkExpr(ELit(TLBool(true)), r37BoolTy, null), r56SubCall, CoreAst.mkExpr(ELit(TLString("")), TTyScalar(TSString), null))), TTyScalar(TSString), null), null),
			SLocal("msg", TTyScalar(TSString), TMLet, CoreAst.mkExpr(EExt(REFormatMacro("{}", [CoreAst.mkExpr(ELit(TLInt("1", 32, true)), r38I32Ty, null)])), TTyScalar(TSString), null), null)
		]);
		var r57Out = r57W.finish();
		assert(contains(r57Out, "let text: &str = self.text.as_str();"), "R57 local &str alias crosses REIfExpr and REFormatMacro: " + r57Out);

		// Round 58: literal .to_string().as_str() folds to bare literal, and immutable
		// borrowed rootBase allows local &str field alias across method calls on rootBase.
		var r58LitAsStr = CoreAst.mkExpr(ECall(TCTMethod(
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("-")), TTyScalar(TSString), null), "to_string"), []), TTyScalar(TSString), null),
			"as_str"
		), []), r49RefStrTy, null);
		var r58AsStrOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), r58LitAsStr);
		assert(r58AsStrOut == "\"-\"", "R58 literal to_string().as_str() folds to bare literal: " + r58AsStrOut);

		var r58Ctx = RustPrintContext.create();
		var r58Immut = new Map<String, Bool>();
		r58Immut.set("self", true);
		r58Ctx.borrowedImmutParams = r58Immut;
		var r58W = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmts(RustPrintContext.create(), r58W, [
			SLocal("text", TTyScalar(TSString), TMLet, CoreAst.mkExpr(EExt(REClone(r56SelfText)), TTyScalar(TSString), null), null),
			SLocal("w", TTyScalar(TSString), TMLet, r56SubCall, null),
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("self"), TTyNamed("Planner", "Planner", []), null), "helper_cuts"), []), TTyScalar(TSVoid), null), null)
		]);
				var r58Out = r58W.finish();
		assert(contains(r58Out, "let text: &str = self.text.as_str();"), "R58 immutable &self allows local &str alias across self method calls: " + r58Out);

		// Round 59: EQualifiedIdent (enum variant) inside local &str alias check
		var r59W = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmts(RustPrintContext.create(), r59W, [
			SLocal("text", TTyScalar(TSString), TMLet, CoreAst.mkExpr(EExt(REClone(r56SelfText)), TTyScalar(TSString), null), null),
			SLocal("is_w", TTyScalar(TSBool), TMLet, CoreAst.mkExpr(EBinary(TBEq,
				CoreAst.mkExpr(EIdent("role"), TTyNamed("FontRole", "FontRole", []), null),
				CoreAst.mkExpr(EQualifiedIdent("FontRole", "WesternText"), TTyNamed("FontRole", "FontRole", []), null)
			), TTyScalar(TSBool), null), null),
			SLocal("w", TTyScalar(TSString), TMLet, r56SubCall, null)
		]);
		var r59AliasOut = r59W.finish();
		assert(contains(r59AliasOut, "let text: &str = self.text.as_str();"), "R59 EQualifiedIdent does not block local &str alias: " + r59AliasOut);

		// Round 59: borrowed &Option<String> match arm calling static fn with &*ch / REBorrowCall(ch, false)
		var r59Ctx = RustPrintContext.create();
		var r59Immut = new Map<String, Bool>();
		r59Immut.set("ch", true);
		r59Ctx.borrowedImmutParams = r59Immut;
		var r59OptMatch = CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("ch"), TTyNullable(TTyScalar(TSString)), null))), TTyNullable(TTyScalar(TSString)), null),
			[
				{
					pat: PEnum("Option", "Some", [PBind("ch", false)]),
					guard: null,
					value: CoreAst.mkExpr(ECall(TCTStaticMethod("Policies", "is_mark"), [
						CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent("ch"), TTyScalar(TSString), null))), TTyScalar(TSString), null))), r49RefStrTy, null)
					]), TTyScalar(TSBool), null)
				},
				{
					pat: PWildcard,
					guard: null,
					value: CoreAst.mkExpr(ELit(TLBool(false)), TTyScalar(TSBool), null)
				}
			]
		)), TTyScalar(TSBool), null);
		var r59OptOut = RustPrinterExpr.printRootExpr(r59Ctx, r59OptMatch);
				assert(contains(r59OptOut, "match ch {") && !contains(r59OptOut, ".clone()"), "R59 borrowed Option<String> match avoids clone: " + r59OptOut);

		// Round 60: borrowed &Option<String> match arm calling static fn with &ch.clone() (TCTMethod "clone")
		var r60Ctx = RustPrintContext.create();
		var r60Immut = new Map<String, Bool>();
		r60Immut.set("ch", true);
		r60Ctx.borrowedImmutParams = r60Immut;
		var r60OptMatch = CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("ch"), TTyNullable(TTyScalar(TSString)), null))), TTyNullable(TTyScalar(TSString)), null),
			[
				{
					pat: PEnum("Option", "Some", [PBind("ch", false)]),
					guard: null,
					value: CoreAst.mkExpr(ECall(TCTStaticMethod("Policies", "is_mark"), [
						CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("ch"), TTyScalar(TSString), null), "clone"), []), TTyScalar(TSString), null))), r49RefStrTy, null)
					]), TTyScalar(TSBool), null)
				},
				{
					pat: PWildcard,
					guard: null,
					value: CoreAst.mkExpr(ELit(TLBool(false)), TTyScalar(TSBool), null)
				}
			]
		)), TTyScalar(TSBool), null);
		var r60OptOut = RustPrinterExpr.printRootExpr(r60Ctx, r60OptMatch);
				assert(contains(r60OptOut, "match ch {") && !contains(r60OptOut, "(*ch).clone()"), "R60 borrowed Option<String> match with TCTMethod clone avoids Option clone: " + r60OptOut);

		// Round 61A: borrowed &Option<String> match arm calling static fn with &ch.to_string()
		var r61Ctx = RustPrintContext.create();
		var r61Immut = new Map<String, Bool>();
		r61Immut.set("ch", true);
		r61Ctx.borrowedImmutParams = r61Immut;
		var r61OptMatch = CoreAst.mkExpr(EExt(REMatchArm(
			CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("ch"), TTyNullable(TTyScalar(TSString)), null))), TTyNullable(TTyScalar(TSString)), null),
			[
				{
					pat: PEnum("Option", "Some", [PBind("ch", false)]),
					guard: null,
					value: CoreAst.mkExpr(ECall(TCTStaticMethod("Policies", "is_mark"), [
						CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("ch"), TTyScalar(TSString), null), "to_string"), []), TTyScalar(TSString), null))), r49RefStrTy, null)
					]), TTyScalar(TSBool), null)
				},
				{
					pat: PWildcard,
					guard: null,
					value: CoreAst.mkExpr(ELit(TLBool(false)), TTyScalar(TSBool), null)
				}
			]
		)), TTyScalar(TSBool), null);
		var r61OptOut = RustPrinterExpr.printRootExpr(r61Ctx, r61OptMatch);
				assert(contains(r61OptOut, "match ch {") && !contains(r61OptOut, "(*ch).clone()"), "R61A borrowed Option<String> match with TCTMethod to_string avoids Option clone: " + r61OptOut);

		// Round 61B: single-push temporary Vec<i32> lowered to stack array [i32; 1]
		var r61VecTy = TTyNamed("", "Vec", [TTyScalar(TSInt32)]);
		var r61SwStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
			SLocal("_sw", r61VecTy, TMVar, null, null),
			SAssign(CoreAst.mkExpr(EIdent("_sw"), r61VecTy, null), null, CoreAst.mkExpr(EExt(REVecMacro([])), r61VecTy, null), null),
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("_sw"), r61VecTy, null), "push"), [CoreAst.mkExpr(ELit(TLInt("42", 32, true)), TTyScalar(TSInt32), null)]), TTyScalar(TSUnit), null), null),
			SReturn(CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("_sw"), r61VecTy, null), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null)), TTyScalar(TSInt32), null), null)
		];
		var r61SwOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r61SwStmts);
		assert(contains(r61SwOut, "let _sw: [i32; 1] = [42];") && !contains(r61SwOut, "vec![]"), "R61B single-push temp Vec lowers to stack array: " + r61SwOut);

		// Round 61C: local &str field alias is NLL-safe when &mut self happens after last use of alias
		var r61StrTy = TTyScalar(TSString);
		var r61AliasStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
			SLocal("text", r61StrTy, TMLet, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), TTyNamed("", "Sess", []), null), "text"), r61StrTy, null))), r61StrTy, null), null),
			SLocal("n", TTyScalar(TSInt32), TMLet, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("text"), r61StrTy, null), "len"), []), TTyScalar(TSInt32), null), null),
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EExt(REBorrowCall(CoreAst.mkExpr(EIdent("self"), TTyNamed("", "Sess", []), null), true)), TTyNamed("", "Sess", []), null), "mutate"), []), TTyScalar(TSUnit), null), null),
			SReturn(CoreAst.mkExpr(EIdent("n"), TTyScalar(TSInt32), null), null)
		];
		var r61AliasOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r61AliasStmts);
		assert(contains(r61AliasOut, "let text: &str = self.text.as_str();") && !contains(r61AliasOut, "self.text.clone()"), "R61C local &str alias succeeds when &mut self is after last use: " + r61AliasOut);

		// Round 62: read-only local String field clone is inlined when &mut self happens between reads
		var r62StrTy = TTyScalar(TSString);
		var r62SessTy = TTyNamed("", "Sess", []);
		var r62Stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
			SLocal("text", r62StrTy, TMLet, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), r62SessTy, null), "text"), r62StrTy, null))), r62StrTy, null), null),
			SLocal("n1", TTyScalar(TSInt32), TMLet, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("text"), r62StrTy, null), "len"), []), TTyScalar(TSInt32), null), null),
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EExt(REBorrowCall(CoreAst.mkExpr(EIdent("self"), r62SessTy, null), true)), r62SessTy, null), "mutate"), []), TTyScalar(TSUnit), null), null),
			SLocal("n2", TTyScalar(TSInt32), TMLet, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("text"), r62StrTy, null), "len"), []), TTyScalar(TSInt32), null), null),
			SReturn(CoreAst.mkExpr(EBinary(TBAdd, CoreAst.mkExpr(EIdent("n1"), TTyScalar(TSInt32), null), CoreAst.mkExpr(EIdent("n2"), TTyScalar(TSInt32), null)), TTyScalar(TSInt32), null), null)
		];
		var r62Out = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r62Stmts);
		assert(!contains(r62Out, "let text") && !contains(r62Out, ".clone()") && contains(r62Out, "self.text.len()"), "R62 read-only String field clone inlined across &mut self: " + r62Out);

		// Round 63: branch-only mutable field clone is lazily initialized with Option::get_or_insert_with
		var r63SessTy = TTyNamed("", "Sess", []);
		var r63Stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
			SLocal("sess", r63SessTy, TMVar, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), r63SessTy, null), "session"), r63SessTy, null))), r63SessTy, null), null),
			SIf(
				CoreAst.mkExpr(ELit(TLBool(true)), TTyScalar(TSBool), null),
				[SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("sess"), r63SessTy, null), "run"), []), TTyScalar(TSUnit), null), null)],
				null,
				null
			),
			SReturn(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null), null)
		];
		var r63Out = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r63Stmts);
		assert(contains(r63Out, "let mut __lazy_sess: Option<Sess> = None;") && contains(r63Out, "__lazy_sess.get_or_insert_with(|| self.session.clone())"), "R63 branch-only mutable field clone uses lazy Option init: " + r63Out);

		// Round 64A: bare EField(self, "text") owned String local also triggers read-only &str alias/inlining
		var r64StrTy = TTyScalar(TSString);
		var r64SessTy = TTyNamed("", "Sess", []);
		var r64Stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
			SLocal("text", r64StrTy, TMLet, CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), r64SessTy, null), "text"), r64StrTy, null), null),
			SLocal("n", TTyScalar(TSInt32), TMLet, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("text"), r64StrTy, null), "len"), []), TTyScalar(TSInt32), null), null),
			SReturn(CoreAst.mkExpr(EIdent("n"), TTyScalar(TSInt32), null), null)
		];
		var r64Out = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r64Stmts);
		assert(contains(r64Out, "let text: &str = self.text.as_str();") && !contains(r64Out, "self.text.clone()"), "R64A bare EField owned String local aliases to &str: " + r64Out);

		// Round 64B: lazy field clone init skips unrelated ELambda inside branch condition
		var r64bStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
			SLocal("sess", r64SessTy, TMVar, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), r64SessTy, null), "session"), r64SessTy, null))), r64SessTy, null), null),
			SIf(
				CoreAst.mkExpr(ELambda([{name: "x", label: null, ty: TTyScalar(TSInt32), isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}], TTyScalar(TSBool), TLBExpr(CoreAst.mkExpr(ELit(TLBool(true)), TTyScalar(TSBool), null))), TTyScalar(TSBool), null),
				[SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("sess"), r64SessTy, null), "run"), []), TTyScalar(TSUnit), null), null)],
				null,
				null
			),
			SReturn(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), null), null)
		];
		var r64bOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r64bStmts);
		assert(contains(r64bOut, "let mut __lazy_sess: Option<Sess> = None;"), "R64B lazy field clone handles ELambda in branch condition: " + r64bOut);

		// Round 66A: push_str unwraps REClone on direct field place
		var r66Buf = CoreAst.mkExpr(EIdent("buf"), r64StrTy, null);
		var r66Field = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("c"), r64SessTy, null), "display_text"), r64StrTy, null);
		var r66Push = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(ECall(TCTMethod(r66Buf, "push_str"), [CoreAst.mkExpr(EExt(REClone(r66Field)), r64StrTy, null)]), TTyScalar(TSUnit), null));
		assert(r66Push == "buf.push_str(&(c.display_text))", "R66A push_str unwraps REClone on field: " + r66Push);

		// Round 66B: format! strips literal .to_string() inside REIfExpr branches
		var r66Cond = CoreAst.mkExpr(EIdent("t"), TTyScalar(TSBool), null);
		var r66LitA = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("a")), r64StrTy, null), "to_string"), []), r64StrTy, null);
		var r66LitB = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("b")), r64StrTy, null), "to_string"), []), r64StrTy, null);
		var r66Fmt = RustPrinterExpr.printRootExpr(RustPrintContext.create(), CoreAst.mkExpr(EExt(REFormatMacro("{}", [CoreAst.mkExpr(EExt(REIfExpr(r66Cond, r66LitA, r66LitB)), r64StrTy, null)])), r64StrTy, null));
		assert(r66Fmt == "format!(\"{}\", if t { \"a\" } else { \"b\" })", "R66B format! strips literal to_string inside REIfExpr: " + r66Fmt);

		// Round 66C: dead mutable local initializer dropped when immediately overwritten by exhaustive Result match
		var r66ResTy = TTyNamed("", "ShapingResult", []);
		var r66DeadInit = CoreAst.mkExpr(ECall(TCTStaticMethod("ShapingResult", "empty"), []), r66ResTy, null);
		var r66Subj = CoreAst.mkExpr(EIdent("_subj"), TTyNamed("", "Result", [r66ResTy, TTyScalar(TSInt32)]), null);
		var r66OkAssign:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SAssign(CoreAst.mkExpr(EIdent("shaped"), r66ResTy, null), null, CoreAst.mkExpr(EIdent("s"), r66ResTy, null), null);
		var r66ErrAssign:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SAssign(CoreAst.mkExpr(EIdent("shaped"), r66ResTy, null), null, CoreAst.mkExpr(EIdent("d"), r66ResTy, null), null);
		var r66Match:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SExpr(CoreAst.mkExpr(EExt(REBlockUnit([
			SLocal("_subj", TTyNamed("", "Result", [r66ResTy, TTyScalar(TSInt32)]), TMLet, r66Subj, null),
			SExpr(CoreAst.mkExpr(EExt(REMatchArm(CoreAst.mkExpr(EIdent("_subj"), r66ResTy, null), [
				{pat: PEnum("Result", "Ok", [PBind("s", false)]), guard: null, value: CoreAst.mkExpr(EExt(REBlockUnit([r66OkAssign])), TTyScalar(TSUnit), null)},
				{pat: PEnum("Result", "Err", [PWildcard]), guard: null, value: CoreAst.mkExpr(EExt(REBlockUnit([r66ErrAssign])), TTyScalar(TSUnit), null)}
			])), TTyScalar(TSUnit), null), null)
		])), TTyScalar(TSUnit), null), null);
		var r66cStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
			SLocal("shaped", r66ResTy, TMVar, r66DeadInit, null),
			r66Match,
			SReturn(CoreAst.mkExpr(EIdent("shaped"), r66ResTy, null), null)
		];
		var r66cOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r66cStmts);
		assert(contains(r66cOut, "let mut shaped: ShapingResult;") && !contains(r66cOut, "ShapingResult::empty()"), "R66C dead mutable init dropped before exhaustive Result match: " + r66cOut);

		// R67A: Dead mutable init dropped before SSwitch Result match with RSMutAssign
		var r67OkMut:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SExt(RSMutAssign(CoreAst.mkExpr(EIdent("shaped"), r66ResTy, null), CoreAst.mkExpr(EIdent("s"), r66ResTy, null)));
		var r67ErrMut:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SExt(RSMutAssign(CoreAst.mkExpr(EIdent("shaped"), r66ResTy, null), CoreAst.mkExpr(EIdent("d"), r66ResTy, null)));
		var r67Switch:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SBlock([
			SLocal("_subj", TTyNamed("", "Result", [r66ResTy, TTyScalar(TSInt32)]), TMLet, r66Subj, null),
			SSwitch(CoreAst.mkExpr(EIdent("_subj"), r66ResTy, null), [
				{pattern: PEnum("", "Ok", [PBind("s", false)]), guard: null, body: [r67OkMut]},
				{pattern: PEnum("", "Err", [PWildcard]), guard: null, body: [r67ErrMut]}
			], null, null)
		], null);
		var r67aOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("shaped", r66ResTy, TMVar, r66DeadInit, null),
			r67Switch,
			SReturn(CoreAst.mkExpr(EIdent("shaped"), r66ResTy, null), null)
		]);
		assert(contains(r67aOut, "let mut shaped: ShapingResult;") && !contains(r67aOut, "ShapingResult::empty()"), "R67A dead mutable init dropped before SSwitch Result match with RSMutAssign: " + r67aOut);

		// R67B: Type.enum_constructor unwraps REClone on direct field place
		var r67RoleTy = TTyNamed("", "FontRole", []);
		var r67RoleField = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("d"), r66ResTy, null), "role"), r67RoleTy, null);
		var r67RoleClone = CoreAst.mkExpr(EExt(REClone(r67RoleField)), r67RoleTy, null);
		var r67EcCall = CoreAst.mkExpr(ECall(TCTStaticMethod("Type", "enum_constructor"), [r67RoleClone]), TTyScalar(TSString), null);
		var r67bOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), r67EcCall);
		assert(r67bOut == "(d.role).__enum_constructor()", "R67B Type.enum_constructor unwraps REClone on direct field: " + r67bOut);

		// R67C: Dead owned String local .to_string() becomes move
		var r67StrTy = TTyScalar(TSString);
		var r67BufIdent = CoreAst.mkExpr(EIdent("text_buf"), r67StrTy, null);
		var r67ToStr = CoreAst.mkExpr(ECall(TCTMethod(r67BufIdent, "to_string"), []), r67StrTy, null);
		var r67cOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("text_buf", r67StrTy, TMVar, CoreAst.mkExpr(ECall(TCTStaticMethod("String", "new"), []), r67StrTy, null), null),
			SLocal("buf_str", r67StrTy, TMLet, r67ToStr, null),
			SReturn(CoreAst.mkExpr(EIdent("buf_str"), r67StrTy, null), null)
		]);
		assert(contains(r67cOut, "let buf_str: String = text_buf;") && !contains(r67cOut, "text_buf.to_string()"), "R67C dead owned String local moves instead of to_string: " + r67cOut);

		// R68A: Dead mutable init dropped before REStructEnumMatch Result match
		var r68Sem:TExpr<RustStmtExt, RustExprExt, RustTyExt> = CoreAst.mkExpr(EExt(REStructEnumMatch(CoreAst.mkExpr(EIdent("_subj"), r66ResTy, null), [
			{enumName: "Result", variantName: "Ok", fields: [{name: "0", bind: "s"}], isWildcard: false, value: CoreAst.mkExpr(EExt(REBlockUnit([r66OkAssign])), TTyScalar(TSUnit), null)},
			{enumName: "Result", variantName: "Err", fields: [], isWildcard: true, value: CoreAst.mkExpr(EExt(REBlockUnit([r66ErrAssign])), TTyScalar(TSUnit), null)}
		])), TTyScalar(TSUnit), null);
		var r68aOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("shaped", r66ResTy, TMVar, r66DeadInit, null),
			SBlock([
				SLocal("_subj", TTyNamed("", "Result", [r66ResTy, TTyScalar(TSInt32)]), TMLet, r66Subj, null),
				SExpr(r68Sem, null)
			], null),
			SReturn(CoreAst.mkExpr(EIdent("shaped"), r66ResTy, null), null)
		]);
		assert(contains(r68aOut, "let mut shaped: ShapingResult;") && !contains(r68aOut, "ShapingResult::empty()"), "R68A dead mutable init dropped before REStructEnumMatch Result match: " + r68aOut);

		// R68B: Type.enum_constructor strips .clone() on direct EField place
		var r68EcDirect = CoreAst.mkExpr(ECall(TCTStaticMethod("Type", "enum_constructor"), [r67RoleField]), TTyScalar(TSString), null);
		var r68bOut = RustPrinterExpr.printRootExpr(RustPrintContext.create(), r68EcDirect);
		assert(r68bOut == "(d.role).__enum_constructor()", "R68B Type.enum_constructor strips .clone() on direct EField: " + r68bOut);

		// R71: RustImmutableRcPass wraps immutable struct when REBorrowCall(..., true) targets an Rc<RefCell<...>> field
		var r71CellTy = TTyExt(RTRcRefCell(TTyScalar(TSInt32)));
		var r71StructTy = TTyNamed("", "AnnBox", []);
		var r71Sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "AnnBox",
			fullName: "AnnBox",
			visibility: TVPublic,
			typeParams: [],
			isValueType: false,
			isDataClass: false,
			isFinal: false,
			superType: null,
			interfaces: [],
			fields: [
				{name: "text", ty: TTyScalar(TSString), visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null},
				{name: "cb", ty: r71CellTy, visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null}
			],
			ctor: {name: "new", visibility: TVPublic, typeParams: [], params: [], retType: r71StructTy, body: [], isStatic: true, isAsync: false, isOverride: false, span: null},
			methods: [],
			staticMethods: [],
			statics: [],
			span: null
		};
		var r71UseFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "use_ann",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "ann", label: null, ty: r71StructTy, isMutable: false, isOptional: false, isInout: false, span: null}],
			retType: TTyScalar(TSUnit),
			body: [SExpr(CoreAst.mkExpr(EExt(REBorrowCall(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("ann"), r71StructTy, null), "cb"), r71CellTy, null), true)), r71CellTy, null), null)],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var r71Prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "ann_mod",
				outputPath: "ann_mod.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					DExt(RDAttr(RADerive(["Clone"]), DClass(r71Sdecl))),
					DFunc(r71UseFn)
				]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var r71State = new brbr.targets.rust.passes.RustPassState();
		brbr.targets.rust.passes.RustImmutableRcPass.run(r71Prog, r71State);
		assert(r71State.lastImmutableRcWrappedNames.indexOf("AnnBox") >= 0, "R71 RustImmutableRcPass wraps AnnBox despite Rc<RefCell> borrow_mut: " + r71State.lastImmutableRcWrappedNames.join(","));

		// R72A: String push_str unwraps REClone on EField/EIndex/EIdent
		var r72ClusterField = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("cluster"), TTyNamed("", "Cluster", []), null), "display_text"), TTyScalar(TSString), null);
		var r72aOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SAssign(CoreAst.mkExpr(EIdent("text_buf"), TTyScalar(TSString), null), TBAdd, CoreAst.mkExpr(EExt(REClone(r72ClusterField)), TTyScalar(TSString), null), null)
		]);
		assert(contains(r72aOut, "text_buf += &(cluster.display_text);") && !contains(r72aOut, ".clone()"), "R72A String += unwraps REClone on EField: " + r72aOut);

		// R72B: Dead owned String local (&text_buf).to_string() becomes move
		var r72StrTy = TTyScalar(TSString);
		var r72EmptyStr = CoreAst.mkExpr(ECall(TCTStaticMethod("String", "new"), []), r72StrTy, null);
		var r72RefToStr = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("text_buf"), r72StrTy, null))), r72StrTy, null), "to_string"), []), r72StrTy, null);
		var r72bOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("text_buf", r72StrTy, TMVar, r72EmptyStr, null),
			SLocal("buf_str", r72StrTy, TMLet, r72RefToStr, null),
			SReturn(CoreAst.mkExpr(EIdent("buf_str"), r72StrTy, null), null)
		]);
		assert(contains(r72bOut, "let buf_str: String = text_buf;") && !contains(r72bOut, ".to_string()"), "R72B dead owned String local moves instead of to_string: " + r72bOut);

		// R72C: RustVecOptPass promotes nested flatten loop to Vec::with_capacity
		var r72ItemTy = TTyNamed("", "Item", []);
		var r72RowTy = TTyNamed("", "Row", []);
		var r72VecTy = TTyArray(r72ItemTy, false);
		var r72OuterVecTy = TTyArray(r72RowTy, false);
		var r72Zero = CoreAst.mkExpr(ELit(TLInt("0", 64, false)), CoreAst.uint64Type(), null);
		var r72OuterLen = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("outer"), r72OuterVecTy, null), "len"), []), CoreAst.uint64Type(), null);
		var r72RowInit = CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("outer"), r72OuterVecTy, null), CoreAst.mkExpr(EIdent("i"), CoreAst.int32Type(), null)), r72RowTy, null))), r72RowTy, null);
		var r72InnerLen = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("r"), r72RowTy, null), "items"), r72VecTy, null), "len"), []), CoreAst.uint64Type(), null);
		var r72Push = SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("out"), r72VecTy, null), "push"), [CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("r"), r72RowTy, null), "items"), r72VecTy, null), CoreAst.mkExpr(EIdent("c"), CoreAst.int32Type(), null)), r72ItemTy, null)]), TTyScalar(TSUnit), null), null);
		var r72Stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
			SLocal("out", r72VecTy, TMVar, CoreAst.mkExpr(EArrayLit([]), r72VecTy, null), null),
			SForRange("i", r72Zero, r72OuterLen, false, [
				SLocal("r", r72RowTy, TMLet, r72RowInit, null),
				SForRange("c", r72Zero, r72InnerLen, false, [r72Push], null)
			], null)
		];
		var r72OptStmts = brbr.targets.rust.passes.RustVecOptPass.runStmts(r72Stmts);
		var r72cOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), r72OptStmts);
		assert(contains(r72cOut, "with_capacity") && contains(r72cOut, "__brbr_cap_out"), "R72C nested flatten loop promoted to Vec::with_capacity: " + r72cOut);

		// R73A: if let Some(x) = x avoids .clone() when x is dead after the if and unused in else
		var r73GlyphTy = TTyNamed("", "Glyph", []);
		var r73OptGlyphTy = TTyNullable(r73GlyphTy);
		var r73IsSome = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("shaped"), r73OptGlyphTy, null), "is_some"), []), TTyScalar(TSBool), null);
		var r73aOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("shaped", r73OptGlyphTy, TMLet, CoreAst.mkExpr(EIdent("src"), r73OptGlyphTy, null), null),
			SIf(r73IsSome, [SExpr(CoreAst.mkExpr(EIdent("shaped"), r73GlyphTy, null), null)], [SExpr(CoreAst.mkExpr(ELit(TLBool(false)), TTyScalar(TSBool), null), null)], null)
		]);
		assert(contains(r73aOut, "if let Some(shaped) = shaped {") && !contains(r73aOut, "shaped.clone()"), "R73A dead Option local moves in if let Some: " + r73aOut);

		// R73B: SortedMapTable::get -> Vec<T> read-only fallback uses get_ref + stack Vec::new()
		var r73VecGlyphTy = TTyArray(r73GlyphTy, false);
		var r73OptVecTy = TTyNullable(r73VecGlyphTy);
		var r73MapTy = TTyNamed("runtime.SortedMapTable", "SortedMapTable", [CoreAst.int32Type(), r73VecGlyphTy]);
		var r73GetCall = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("glyph_map"), r73MapTy, null), "get"), [CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("k"), CoreAst.int32Type(), null))), CoreAst.int32Type(), null)]), r73OptVecTy, null);
		var r73Match = CoreAst.mkExpr(EExt(REMatchArm(CoreAst.mkExpr(EIdent("entry"), r73OptVecTy, null), [
			{pat: PEnum("Option", "Some", [PBind("entry", false)]), guard: null, value: CoreAst.mkExpr(EIdent("entry"), r73VecGlyphTy, null)},
			{pat: PWildcard, guard: null, value: CoreAst.mkExpr(EArrayLit([]), r73VecGlyphTy, null)}
		])), r73VecGlyphTy, null);
		var r73UseCall = SExpr(CoreAst.mkExpr(ECall(TCTStaticMethod("Stage", "use_glyphs"), [CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("glyphs"), r73VecGlyphTy, null))), r73VecGlyphTy, null)]), TTyScalar(TSUnit), null), null);
		var r73bOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("entry", r73OptVecTy, TMLet, r73GetCall, null),
			SLocal("glyphs", r73VecGlyphTy, TMLet, r73Match, null),
			r73UseCall
		]);
		assert(contains(r73bOut, ".get_ref(&k)") && contains(r73bOut, "let __brbr_empty_glyphs: Vec<Glyph> = Vec::new();"), "R73B SortedMapTable get_ref + zero-alloc empty Vec fallback: " + r73bOut);

		// R74A: SortedMapTableBuilder::reserve emitted before unconditional 0..len put loop
		var r74BuilderTy = TTyNamed("runtime.SortedMapTableBuilder", "SortedMapTableBuilder", [CoreAst.int32Type(), CoreAst.int32Type()]);
		var r74KeysTy = TTyArray(CoreAst.int32Type(), false);
		var r74Zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), null);
		var r74Len = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("keys"), r74KeysTy, null), "len"), []), CoreAst.int32Type(), null);
		var r74Put = SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("b"), r74BuilderTy, null), "put"), [r74Zero, r74Zero]), TTyScalar(TSUnit), null), null);
		var r74aOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("b", r74BuilderTy, TMVar, CoreAst.mkExpr(ECall(TCTStaticMethod("SortedMapTable", "builder"), []), r74BuilderTy, null), null),
			SForRange("i", r74Zero, r74Len, false, [r74Put], null)
		]);
		assert(contains(r74aOut, "b.reserve((") && contains(r74aOut, ") as usize);"), "R74A SortedMapTableBuilder reserve before 0..len put loop: " + r74aOut);

		// R74B: single-element mutable Vec seed followed by push uses Vec::with_capacity(4)
		var r74bOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("out", r74KeysTy, TMVar, CoreAst.mkExpr(EArrayLit([r74Zero]), r74KeysTy, null), null),
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("out"), r74KeysTy, null), "push"), [r74Zero]), TTyScalar(TSUnit), null), null)
		]);
		assert(contains(r74bOut, "Vec::with_capacity(4);") && contains(r74bOut, "out.push(0);"), "R74B seed Vec preallocates capacity 4: " + r74bOut);

		// R82A: SortedMapTableBuilder::reserve emitted when put is in both if/else branches
		var r82Cond = CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), null);
		var r82aOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("b", r74BuilderTy, TMVar, CoreAst.mkExpr(ECall(TCTStaticMethod("SortedMapTable", "builder"), []), r74BuilderTy, null), null),
			SForRange("i", r74Zero, r74Len, false, [SIf(r82Cond, [r74Put], [r74Put], null)], null)
		]);
		assert(contains(r82aOut, "b.reserve((") && contains(r82aOut, ") as usize);"), "R82A SortedMapTableBuilder reserve for if/else put loop: " + r82aOut);

		// R82B: filtered Vec::push loop reserves lazily on first match
		var r82Push = SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("out"), r74KeysTy, null), "push"), [r74Zero]), TTyScalar(TSUnit), null), null);
		var r82bOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("out", r74KeysTy, TMVar, CoreAst.mkExpr(EArrayLit([]), r74KeysTy, null), null),
			SForRange("i", r74Zero, r74Len, false, [SIf(r82Cond, [r82Push], null, null)], null)
		]);
		assert(contains(r82bOut, "let __brbr_len_i: i32 =") && contains(r82bOut, "if out.capacity() == 0 {") && contains(r82bOut, "out.reserve((__brbr_len_i - i) as usize);"), "R82B lazy reserve for filtered Vec push loop: " + r82bOut);

		// R84A: empty mutable Vec reserves before 0..len loop even with intervening local
		var r84Count = CoreAst.mkExpr(ELit(TLInt("4", 32, false)), CoreAst.int32Type(), null);
		var r84aOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("out", r74KeysTy, TMVar, CoreAst.mkExpr(EArrayLit([]), r74KeysTy, null), null),
			SLocal("count", CoreAst.int32Type(), TMLet, r84Count, null),
			SForRange("i", r74Zero, CoreAst.mkExpr(EIdent("count"), CoreAst.int32Type(), null), false, [r82Push], null)
		]);
		assert(contains(r84aOut, "out.reserve((count) as usize);"), "R84A Vec reserve before 0..count push loop: " + r84aOut);

		// R84B: empty mutable Vec reserves slice.len() inside SBlock([let _g1 = &src, for item in _g1 { out.push(...) }])
		var r84SliceRef = CoreAst.mkExpr(EIdent("src"), r74KeysTy, null);
		var r84bOut = RustPrinterStmt.printBlockToString(RustPrintContext.create(), [
			SLocal("out", r74KeysTy, TMVar, CoreAst.mkExpr(EArrayLit([]), r74KeysTy, null), null),
			SBlock([
				SLocal("_g1", r74KeysTy, TMLet, r84SliceRef, null),
				SForIter("item", CoreAst.mkExpr(EIdent("_g1"), r74KeysTy, null), [r82Push], null)
			], null)
		]);
		assert(contains(r84bOut, "out.reserve(_g1.len());"), "R84B Vec reserve before SForIter block push loop: " + r84bOut);

		// RowRecord trait impl emitted for Beep struct/record with exact field-name match and no Debug-string splitting;
		// enum key emits Display; EnumRecord::get_row / fmt_cell / compare_cell use trait bounds (RowRecord / Display / PartialOrd).
		var rowRecordEnumDecl:TEnumDecl<RustTyExt> = {
			fullName: "demo.ColKey",
			name: "ColKey",
			visibility: TVPublic,
			typeParams: [],
			variants: [
				{name: "Id", index: 0, fields: [], span: null},
				{name: "Label", index: 1, fields: [], span: null},
				{name: "Note", index: 2, fields: [], span: null}
			],
			isSealed: true,
			isIndirect: false,
			span: null
		};
		var rowRecordStructDecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.RowItem",
			name: "RowItem",
			visibility: TVPublic,
			isValueType: true,
			isDataClass: true,
			isFinal: true,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: null,
			fields: [
				{name: "id", ty: CoreAst.int32Type(), visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null},
				{name: "label", ty: CoreAst.stringType(), visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null},
				{name: "note", ty: TTyNullable(CoreAst.stringType()), visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null}
			],
			methods: [],
			statics: [],
			staticMethods: [],
			span: null
		};
		var rowRecordFile:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			moduleName: "demo.RowDemo",
			outputPath: "src/demo/row_demo.rs",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DEnum(rowRecordEnumDecl), DExt(RDAttr(RADerive(["Clone", "Debug", "PartialEq"]), DClass(rowRecordStructDecl)))]
		};
		var rowRecordCtx = RustPrintContext.create();
		rowRecordCtx.emitBeepEnumImpl = true;
		RustPrinterDecl.computePartialEqTypes(rowRecordCtx, [rowRecordFile]);
		var rowRecordPrinted = RustPrinterDecl.printFile(rowRecordCtx, rowRecordFile);
		assert(contains(rowRecordPrinted, "impl std::fmt::Display for ColKey"), "RowRecord enum key emits Display: " + rowRecordPrinted);
		assert(contains(rowRecordPrinted, "impl crate::beep_builtins::RowRecord for RowItem"), "RowRecord struct emits RowRecord impl: " + rowRecordPrinted);
		assert(contains(rowRecordPrinted, "\"id\" => format!(\"{}\", self.id),"), "RowRecord exact int field match: " + rowRecordPrinted);
		assert(contains(rowRecordPrinted, "\"label\" => format!(\"{}\", self.label),"), "RowRecord exact string field match: " + rowRecordPrinted);
		assert(contains(rowRecordPrinted, "\"note\" => match &self.note { Option::Some(__v) => format!(\"{}\", __v), Option::None => String::new() },"), "RowRecord nullable Display field match: " + rowRecordPrinted);
		assert(!contains(rowRecordPrinted, "split(',')"), "RowRecord never splits Debug string: " + rowRecordPrinted);

		var rowRecordIrMod = mkMod("demo.BeepRowMod", [
			IDClass(mkClass(940, ["demo"], "RowItem", [
				mkFieldVar("label", TString),
				mkFieldVar("count", TInt(32))
			], []))
		]);
		rowRecordIrMod.filePath = "demo/BeepRowMod.beep";
		var rowRecordSink = emitCrate([rowRecordIrMod]);
		var rowRecordBuiltins = rowRecordSink.get("src/beep_builtins.rs");
		assert(rowRecordBuiltins != null && contains(rowRecordBuiltins, "pub trait RowRecord"), "RowRecord crate emits RowRecord trait in beep_builtins.rs");
		assert(rowRecordBuiltins != null && contains(rowRecordBuiltins, "pub fn get_row<R: RowRecord, E: std::fmt::Display>"), "RowRecord get_row uses RowRecord + Display bounds");
		assert(rowRecordBuiltins != null && contains(rowRecordBuiltins, "pub fn fmt_cell<X: std::fmt::Display>"), "RowRecord fmt_cell uses Display bound");
		assert(rowRecordBuiltins != null && contains(rowRecordBuiltins, "pub fn compare_cell<X: PartialOrd>"), "RowRecord compare_cell uses PartialOrd bound");

		// IndexKeyCollision (negative test): non-keyable index expressions arr[f()] and arr[g()] MUST NOT collide on "?"
		var idxCollisionArrTy = TTyArray(CoreAst.int32Type(), false);
		var idxCollisionCallF = CoreAst.mkExpr(ECall(TCTFreeFunc("f", null), []), CoreAst.int32Type(), null);
		var idxCollisionCallG = CoreAst.mkExpr(ECall(TCTFreeFunc("g", null), []), CoreAst.int32Type(), null);
		var idxCollisionIdxF = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("arr"), idxCollisionArrTy, null), idxCollisionCallF), CoreAst.int32Type(), null);
		var idxCollisionIdxG = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("arr"), idxCollisionArrTy, null), idxCollisionCallG), CoreAst.int32Type(), null);
		var idxCollisionMutCall = SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("tmp"), CoreAst.int32Type(), null), "push"), [CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), null)]), TTyScalar(TSUnit), null), null);
		var idxCollisionUnrelatedAssign = SAssign(idxCollisionIdxG, null, CoreAst.mkExpr(EIdent("tmp"), CoreAst.int32Type(), null), null);
		var idxCollisionFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "no_key_collision",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "arr", label: null, ty: idxCollisionArrTy, isMutable: true, isOptional: false, isInout: false, span: null}],
			retType: TTyScalar(TSUnit),
			body: [
				SLocal("tmp", CoreAst.int32Type(), TMVar, idxCollisionIdxF, null),
				idxCollisionMutCall,
				idxCollisionUnrelatedAssign
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var idxCollisionProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.KeyCollision",
				outputPath: "src/demo/key_collision.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(idxCollisionFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var idxCollisionOutProg = brbr.targets.rust.passes.RustMutInferPass.run(idxCollisionProg);
		var idxCollisionOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), idxCollisionOutProg.files[0]);
		assert(contains(idxCollisionOutSrc, "let __assign_idx = g();") && contains(idxCollisionOutSrc, "arr[__assign_idx] = __assign_val;"), "IndexKeyCollision preserves unrelated arr[g()] assignment: " + idxCollisionOutSrc);

		// SharedCaptureNested: RustSharedCapturePass recurses into nested expressions (EBinary, REVecMacro, REIfExpr)
		var nestedCaptureCountIdent = CoreAst.mkExpr(EIdent("count"), CoreAst.int32Type(), null);
		var nestedCaptureOne = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), null);
		var nestedCaptureInc = CoreAst.mkExpr(EBinary(TBAdd, nestedCaptureCountIdent, nestedCaptureOne), CoreAst.int32Type(), null);
		var nestedCaptureVec = CoreAst.mkExpr(EExt(REVecMacro([nestedCaptureInc])), TTyArray(CoreAst.int32Type(), false), null);
		var nestedCaptureCond = CoreAst.mkExpr(EExt(REIfExpr(CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), null), nestedCaptureCountIdent, nestedCaptureOne)), CoreAst.int32Type(), null);
		var nestedCaptureClosure = CoreAst.mkExpr(
			EExt(REMoveClosure([], TTyScalar(TSUnit), [
				SAssign(nestedCaptureCountIdent, null, nestedCaptureCond, null),
				SExpr(nestedCaptureVec, null)
			])),
			TTyExt(RTRcRefCell(TTyNamed("", "dyn FnMut()", []))),
			null
		);
		var nestedCaptureFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "nested_capture",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: CoreAst.int32Type(),
			body: [
				SLocal("count", CoreAst.int32Type(), TMVar, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), null), null),
				SLocal("cb", TTyExt(RTRcRefCell(TTyNamed("", "dyn FnMut()", []))), TMVar, nestedCaptureClosure, null),
				SReturn(nestedCaptureCountIdent, null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var nestedCaptureProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.NestedCapture",
				outputPath: "src/demo/nested_capture.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(nestedCaptureFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var nestedCaptureState = new brbr.targets.rust.passes.RustPassState();
		var nestedCaptureOutProg = brbr.targets.rust.passes.RustSharedCapturePass.run(nestedCaptureProg, nestedCaptureState);
		var nestedCaptureOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), nestedCaptureOutProg.files[0]);
		assert(nestedCaptureState.lastSharedCapturePromotedCount >= 1, "SharedCaptureNested promotes captured count local to Rc<RefCell<i32>>");
		assert(contains(nestedCaptureOutSrc, "vec![*count.borrow() + 1]") || contains(nestedCaptureOutSrc, "vec![i32::wrapping_add(*count.borrow(), 1)]"), "SharedCaptureNested rewrites count inside nested REVecMacro/EBinary: " + nestedCaptureOutSrc);
		assert(contains(nestedCaptureOutSrc, "if true { *count.borrow() } else { 1 }"), "SharedCaptureNested rewrites count inside nested REIfExpr: " + nestedCaptureOutSrc);

		// RustStaticStrPass strips redundant .clone() method calls on promoted &'static str fields
		var staticCloneStrTy = CoreAst.stringType();
		var staticCloneItemTy = TTyNamed("", "StaticCloneItem", []);
		var staticCloneStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.StaticCloneItem",
			name: "StaticCloneItem",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: true,
			isFinal: true,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: {
				name: "new",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "tag", label: null, ty: staticCloneStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
				retType: staticCloneItemTy,
				body: [
					SReturn(CoreAst.mkExpr(EExt(REStructLit("StaticCloneItem", [{name: "tag", value: CoreAst.mkExpr(EIdent("tag"), staticCloneStrTy, null)}], null)), staticCloneItemTy, null), null)
				],
				isStatic: true,
				isAsync: false,
				isOverride: false,
				span: null
			},
			fields: [{name: "tag", ty: staticCloneStrTy, visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null}],
			methods: [],
			statics: [],
			staticMethods: [],
			span: null
		};
		var staticCloneItemIdent = CoreAst.mkExpr(EIdent("item"), staticCloneItemTy, null);
		var staticCloneTagRead = CoreAst.mkExpr(EField(staticCloneItemIdent, "tag"), staticCloneStrTy, null);
		var staticCloneTagCall = CoreAst.mkExpr(ECall(TCTMethod(staticCloneTagRead, "clone"), []), staticCloneStrTy, null);
		var staticCloneFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "copy_item",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: staticCloneItemTy,
			body: [
				SLocal("item", staticCloneItemTy, TMLet, CoreAst.mkExpr(ECall(TCTStaticMethod("StaticCloneItem", "new"), [CoreAst.mkExpr(ELit(TLString("alpha")), staticCloneStrTy, null)]), staticCloneItemTy, null), null),
				SReturn(CoreAst.mkExpr(ECall(TCTStaticMethod("StaticCloneItem", "new"), [staticCloneTagCall]), staticCloneItemTy, null), null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var staticCloneProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.StaticClone",
				outputPath: "src/demo/static_clone.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DClass(staticCloneStruct), DFunc(staticCloneFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var staticCloneOutProg = brbr.targets.rust.passes.RustStaticStrPass.run(staticCloneProg);
		var staticCloneOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), staticCloneOutProg.files[0]);
		assert(contains(staticCloneOutSrc, "pub tag: &'static str"), "StaticClone promotes tag field to &'static str: " + staticCloneOutSrc);
		assert(!contains(staticCloneOutSrc, "item.tag.clone()"), "StaticClone strips redundant .clone() on &'static str field: " + staticCloneOutSrc);

		// Regression 1: RustStrViewPass uses qualified owner::name keys and never falls back to bare names
		var rvStrTy = CoreAst.stringType();
		var rvStrRefTy:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyNamed("", "str", [])));
		var rvOptStrTy:TType<RustTyExt> = TTyNullable(rvStrTy);
		var rvRefOptStrTy:TType<RustTyExt> = TTyExt(RTRef(false, null, rvOptStrTy));
		var rvBoolTy:TType<RustTyExt> = CoreAst.boolType();
		var rvUnitTy:TType<RustTyExt> = CoreAst.unitType();
		var rvIntTy:TType<RustTyExt> = CoreAst.int32Type();
		var rvAlphaStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.Alpha",
			name: "Alpha",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: true,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: null,
			fields: [],
			methods: [],
			statics: [],
			staticMethods: [{
				name: "consume",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "opt", label: null, ty: rvRefOptStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
				retType: rvBoolTy,
				body: [SReturn(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("opt"), rvRefOptStrTy, null), "is_some"), []), rvBoolTy, null), null)],
				isStatic: true,
				isAsync: false,
				isOverride: false,
				span: null
			}],
			span: null
		};
		var rvBetaStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.Beta",
			name: "Beta",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: true,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: null,
			fields: [],
			methods: [],
			statics: [],
			staticMethods: [{
				name: "consume",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "opt", label: null, ty: rvRefOptStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
				retType: rvOptStrTy,
				body: [SReturn(CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("opt"), rvRefOptStrTy, null))), rvOptStrTy, null), null)],
				isStatic: true,
				isAsync: false,
				isOverride: false,
				span: null
			}],
			span: null
		};
		var rvCallerFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "rv_qual_caller",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "x", label: null, ty: rvOptStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: rvOptStrTy,
			body: [
				SExpr(CoreAst.mkExpr(ECall(TCTStaticMethod("Alpha", "consume"), [CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("x"), rvOptStrTy, null))), rvRefOptStrTy, null)]), rvBoolTy, null), null),
				SReturn(CoreAst.mkExpr(ECall(TCTStaticMethod("Beta", "consume"), [CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("x"), rvOptStrTy, null))), rvRefOptStrTy, null)]), rvOptStrTy, null), null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var rvQualProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.RvQual",
				outputPath: "src/demo/rv_qual.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DClass(rvAlphaStruct), DClass(rvBetaStruct), DFunc(rvCallerFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var rvQualOutProg = brbr.targets.rust.passes.RustStrViewPass.run(rvQualProg);
		var rvQualOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), rvQualOutProg.files[0]);
		assert(contains(rvQualOutSrc, "Alpha::consume(x.as_deref())"), "RvQual rewrites promoted Alpha::consume: " + rvQualOutSrc);
		assert(contains(rvQualOutSrc, "Beta::consume(&x)"), "RvQual does NOT fall back to bare name for Beta::consume: " + rvQualOutSrc);

		// Regression 2: RustStrViewPass checks remaining uses of original param after RSLetElse
		var rvLetElseFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "use_after_let_else",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "opt", label: null, ty: rvRefOptStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: rvOptStrTy,
			body: [
				SExt(RSLetElse(
					PEnum("Option", "Some", [PBind("s", false)]),
					CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent("opt"), rvRefOptStrTy, null))), rvOptStrTy, null))), rvOptStrTy, null),
					[SReturn(CoreAst.mkExpr(EIdent("None"), rvOptStrTy, null), null)]
				)),
				SReturn(CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("opt"), rvRefOptStrTy, null))), rvOptStrTy, null), null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var rvLetElseProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.RvLetElse",
				outputPath: "src/demo/rv_let_else.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(rvLetElseFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var rvLetElseOutProg = brbr.targets.rust.passes.RustStrViewPass.run(rvLetElseProg);
		var rvLetElseOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), rvLetElseOutProg.files[0]);
		assert(!contains(rvLetElseOutSrc, "Option<&str>"), "RvLetElse keeps &Option<String> when original opt is used unsafely after let-else: " + rvLetElseOutSrc);

		// Regression 3: RustStrViewPass wraps promoted optStrReturnFuncs by default in owned expression positions
		var rvRetFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "first_ch",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "s", label: null, ty: rvStrRefTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: rvOptStrTy,
			body: [
				SReturn(CoreAst.mkExpr(EExt(REPathCall(["Option", "Some"], [
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_char_at"], [
						CoreAst.mkExpr(EIdent("s"), rvStrRefTy, null),
						CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null)
					])), rvStrTy, null)
				])), rvOptStrTy, null), null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var rvUseRetFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "use_first_ch",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "s", label: null, ty: rvStrRefTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: rvUnitTy,
			body: [
				SExpr(CoreAst.mkExpr(EExt(REStructLit("Holder", [{name: "v", value: CoreAst.mkExpr(ECall(TCTFreeFunc("first_ch", ""), [CoreAst.mkExpr(EIdent("s"), rvStrRefTy, null)]), rvOptStrTy, null)}], null)), TTyNamed("", "Holder", []), null), null),
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("xs"), TTyNamed("", "Vec", [rvOptStrTy]), null), "push"), [
					CoreAst.mkExpr(ECall(TCTFreeFunc("first_ch", ""), [CoreAst.mkExpr(EIdent("s"), rvStrRefTy, null)]), rvOptStrTy, null)
				]), rvUnitTy, null), null),
				SExpr(CoreAst.mkExpr(ETupleLit([
					CoreAst.mkExpr(ECall(TCTFreeFunc("first_ch", ""), [CoreAst.mkExpr(EIdent("s"), rvStrRefTy, null)]), rvOptStrTy, null),
					CoreAst.mkExpr(ELit(TLInt("1", 32, true)), rvIntTy, null)
				]), rvUnitTy, null), null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var rvWrapProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.RvWrap",
				outputPath: "src/demo/rv_wrap.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(rvRetFn), DFunc(rvUseRetFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var rvWrapOutProg = brbr.targets.rust.passes.RustStrViewPass.run(rvWrapProg);
		var rvWrapOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), rvWrapOutProg.files[0]);
		var mapCount = rvWrapOutSrc.split(".map(").length - 1;
		assert(mapCount >= 3, "RvWrap wraps first_ch in struct literal, vec.push, and tuple literal (got " + mapCount + "): " + rvWrapOutSrc);

		// Regression 4: RustStaticStrPass cancels method param promotion when any TCTMethod call has unresolved receiver type
		var ssTagBoxTy = TTyNamed("", "TagBox", []);
		var ssTagBoxStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.TagBox",
			name: "TagBox",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: true,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: null,
			fields: [],
			methods: [{
				name: "set_tag",
				visibility: TVPublic,
				typeParams: [],
				params: [
					{name: "self", label: null, ty: TTyExt(RTRef(false, null, ssTagBoxTy)), isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null},
					{name: "tag", label: null, ty: staticCloneStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}
				],
				retType: rvUnitTy,
				body: [
					SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("tag"), staticCloneStrTy, null), "len"), []), rvIntTy, null), null)
				],
				isStatic: false,
				isAsync: false,
				isOverride: false,
				span: null
			}],
			statics: [],
			staticMethods: [],
			span: null
		};
		var ssCallFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "call_tag_box",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: rvUnitTy,
			body: [
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("tb"), ssTagBoxTy, null), "set_tag"), [CoreAst.mkExpr(ELit(TLString("alpha")), staticCloneStrTy, null)]), rvUnitTy, null), null),
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("unknown"), null, null), "set_tag"), [CoreAst.mkExpr(ELit(TLString("beta")), staticCloneStrTy, null)]), rvUnitTy, null), null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var ssUnresProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.SsUnres",
				outputPath: "src/demo/ss_unres.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DClass(ssTagBoxStruct), DFunc(ssCallFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var ssUnresOutProg = brbr.targets.rust.passes.RustStaticStrPass.run(ssUnresProg);
		var ssUnresOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), ssUnresOutProg.files[0]);
		assert(!contains(ssUnresOutSrc, "tag: &'static str"), "SsUnres cancels set_tag param promotion on unresolved receiver: " + ssUnresOutSrc);

		// Regression 5: RustClosureBorrowPass keeps .clone() when innerRoot is mutated during Some borrow
		var cbOptStrTy:TType<RustTyExt> = TTyNullable(CoreAst.stringType());
		var cbStateTy = TTyNamed("", "State", []);
		var cbStateIdent = CoreAst.mkExpr(EIdent("st"), cbStateTy, null);
		var cbStateOptField = CoreAst.mkExpr(EField(cbStateIdent, "opt"), cbOptStrTy, null);
		var cbSwitchFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "cb_switch_mut",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "st", label: null, ty: cbStateTy, isMutable: true, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: rvUnitTy,
			body: [
				SLocal("x", cbOptStrTy, TMLet, CoreAst.mkExpr(EExt(REClone(cbStateOptField)), cbOptStrTy, null), null),
				SSwitch(CoreAst.mkExpr(EIdent("x"), cbOptStrTy, null), [
					{
						pattern: PEnum("Option", "Some", [PBind("v", false)]),
						guard: null,
						body: [
							SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("st"), cbStateTy, null), "reset"), []), rvUnitTy, null), null),
							SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("v"), CoreAst.stringType(), null), "len"), []), rvIntTy, null), null)
						]
					}
				], null, null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var cbLetElseFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "cb_let_else_mut",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "st", label: null, ty: cbStateTy, isMutable: true, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: rvUnitTy,
			body: [
				SLocal("x", cbOptStrTy, TMLet, CoreAst.mkExpr(EExt(REClone(cbStateOptField)), cbOptStrTy, null), null),
				SExt(RSLetElse(
					PEnum("Option", "Some", [PBind("v", false)]),
					CoreAst.mkExpr(EIdent("x"), cbOptStrTy, null),
					[SReturn(null, null)]
				)),
				SExt(RSMutAssign(CoreAst.mkExpr(EIdent("st"), cbStateTy, null), CoreAst.mkExpr(EIdent("other"), cbStateTy, null))),
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("v"), CoreAst.stringType(), null), "len"), []), rvIntTy, null), null)
			],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var cbMutProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.CbMut",
				outputPath: "src/demo/cb_mut.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(cbSwitchFn), DFunc(cbLetElseFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var cbMutOutProg = brbr.targets.rust.passes.RustClosureBorrowPass.run(cbMutProg);
		var cbMutOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), cbMutOutProg.files[0]);
		assert(!contains(cbMutOutSrc, "match &st.opt"), "CbMut keeps .clone() in SSwitch when st is mutated: " + cbMutOutSrc);
		assert(!contains(cbMutOutSrc, "let Some(v) = &st.opt"), "CbMut keeps .clone() in RSLetElse when st is reassigned: " + cbMutOutSrc);

		// Regression 6: RustStrViewPass wraps &opt_str_fn(&s) passed to an unpromoted &Option<String> param
		var osStrRefTy:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyNamed("", "str", [])));
		var osOptStringTy:TType<RustTyExt> = TTyNullable(TTyNamed("", "String", []));
		var osRefOptStringTy:TType<RustTyExt> = TTyExt(RTRef(false, null, osOptStringTy));
		var osProducerFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "first_char",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "text", label: null, ty: osStrRefTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: osOptStringTy,
			body: [
				SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_char_at"], [
						CoreAst.mkExpr(EIdent("text"), osStrRefTy, null),
						CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null)
					])), TTyNamed("", "String", []), null)
				]), osOptStringTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var osUnpromotedConsumerFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "keep_opt_ref",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "ch", label: null, ty: osRefOptStringTy, isMutable: true, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: rvIntTy,
			body: [
				SReturn(CoreAst.mkExpr(ELit(TLInt("1", 32, true)), rvIntTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var osCallerFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "call_keep_opt_ref",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "s", label: null, ty: osStrRefTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: rvIntTy,
			body: [
				SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("keep_opt_ref", null), [
					CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(ECall(TCTFreeFunc("first_char", null), [
						CoreAst.mkExpr(EIdent("s"), osStrRefTy, null)
					]), osOptStringTy, null))), osRefOptStringTy, null)
				]), rvIntTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var osBorrowProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.OsBorrow",
				outputPath: "src/demo/os_borrow.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(osProducerFn), DFunc(osUnpromotedConsumerFn), DFunc(osCallerFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var osBorrowOutProg = brbr.targets.rust.passes.RustStrViewPass.run(osBorrowProg);
		var osBorrowOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), osBorrowOutProg.files[0]);
		assert(contains(osBorrowOutSrc, "-> Option<&str>"), "OsBorrow promotes first_char return to Option<&str>: " + osBorrowOutSrc);
		assert(contains(osBorrowOutSrc, "&first_char(s).map("), "OsBorrow wraps &first_char(s) passed to unpromoted &Option<String> param: " + osBorrowOutSrc);

		// Regression: RustVecOptPass skips nested flatten capacity promotion for impure outerSrc
		var impureRowTy:TType<RustTyExt> = TTyNamed("", "Row", []);
		var impureRowsTy:TType<RustTyExt> = TTyArray(impureRowTy, false);
		var impureOuterCall = CoreAst.mkExpr(ECall(TCTFreeFunc("get_rows", null), []), impureRowsTy, null);
		var impureVecDecl:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal("out", CoreAst.arrayType(CoreAst.int32Type(), false), TMVar, CoreAst.mkExpr(EExt(REVecMacro([])), CoreAst.arrayType(CoreAst.int32Type(), false), null), null);
		var impureLoop:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SForRange("i", CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null), CoreAst.mkExpr(ELit(TLInt("2", 32, true)), rvIntTy, null), false, [
			SLocal("row", impureRowTy, TMLet, CoreAst.mkExpr(EIndex(impureOuterCall, CoreAst.mkExpr(EIdent("i"), rvIntTy, null)), impureRowTy, null), null),
			SForRange("j", CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null), CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("row"), impureRowTy, null), "items"), CoreAst.arrayType(CoreAst.int32Type(), false), null), "len"), []), CoreAst.uint64Type(), null), false, [
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("out"), CoreAst.arrayType(CoreAst.int32Type(), false), null), "push"), [
					CoreAst.mkExpr(ELit(TLInt("1", 32, true)), rvIntTy, null)
				]), CoreAst.unitType(), null), null)
			], null)
		], null);
		var impureVecFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "flatten_impure",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: CoreAst.arrayType(CoreAst.int32Type(), false),
			body: [impureVecDecl, impureLoop, SReturn(CoreAst.mkExpr(EIdent("out"), CoreAst.arrayType(CoreAst.int32Type(), false), null), null)],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var impureVecProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.ImpureFlatten",
				outputPath: "src/demo/impure_flatten.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(impureVecFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var impureVecOutProg = brbr.targets.rust.passes.RustVecOptPass.run(impureVecProg);
		var impureVecOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), impureVecOutProg.files[0]);
		assert(!contains(impureVecOutSrc, "__brbr_cap_out"), "ImpureFlatten does not duplicate get_rows() in capacity prepass: " + impureVecOutSrc);

		// Regression: RustStrViewPass detects mutation inside REVecMacro
		var strMutTy = CoreAst.stringType();
		var strMutFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "str_mut_in_vec_macro",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: strMutTy,
			body: [
				SLocal("buf", strMutTy, TMVar, CoreAst.mkExpr(ELit(TLString("a")), strMutTy, null), null),
				SLocal("view", strMutTy, TMLet, CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_substring"], [
					CoreAst.mkExpr(EIdent("buf"), strMutTy, null),
					CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null),
					CoreAst.mkExpr(ELit(TLInt("1", 32, true)), rvIntTy, null)
				])), strMutTy, null), null),
				SExpr(CoreAst.mkExpr(EExt(REVecMacro([
					CoreAst.mkExpr(EExt(REBlockUnit([
						SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("buf"), strMutTy, null), "push_str"), [
							CoreAst.mkExpr(ELit(TLString("b")), strMutTy, null)
						]), CoreAst.unitType(), null), null)
					])), CoreAst.unitType(), null)
				])), CoreAst.unitType(), null), null),
				SReturn(CoreAst.mkExpr(EIdent("view"), strMutTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var strMutProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.StrMutVec",
				outputPath: "src/demo/str_mut_vec.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(strMutFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var strMutOutProg = brbr.targets.rust.passes.RustStrViewPass.run(strMutProg);
		var strMutOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), strMutOutProg.files[0]);
		assert(!contains(strMutOutSrc, "str_substring_view"), "StrMutVec keeps owned str_substring when buf mutates inside REVecMacro: " + strMutOutSrc);

		// Regression 1: RustStaticStrPass keeps Vec<String> when v[0].clone() flows into an owned String sink
		var idxVecTy:TType<RustTyExt> = TTyArray(strMutTy, false);
		var idxOwnedFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "idx_owned_sink",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: strMutTy,
			body: [
				SLocal("v", idxVecTy, TMVar, CoreAst.mkExpr(EExt(REVecMacro([])), idxVecTy, null), null),
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("v"), idxVecTy, null), "push"), [
					CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("hi")), strMutTy, null), "to_string"), []), strMutTy, null)
				]), CoreAst.unitType(), null), null),
				SLocal("x", strMutTy, TMLet, CoreAst.mkExpr(EExt(REClone(
					CoreAst.mkExpr(EIndex(
						CoreAst.mkExpr(EIdent("v"), idxVecTy, null),
						CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null)
					), strMutTy, null)
				)), strMutTy, null), null),
				SReturn(CoreAst.mkExpr(EIdent("x"), strMutTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		// Regression 2: RustStaticStrPass disqualifies Vec<String> when .iter() is called
		var iterFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "iter_disqualifies_vec",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: rvIntTy,
			body: [
				SLocal("v", idxVecTy, TMVar, CoreAst.mkExpr(EExt(REVecMacro([])), idxVecTy, null), null),
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("v"), idxVecTy, null), "push"), [
					CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("a")), strMutTy, null), "to_string"), []), strMutTy, null)
				]), CoreAst.unitType(), null), null),
				SLocal("it", null, TMLet, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("v"), idxVecTy, null), "iter"), []), null, null), null),
				SReturn(CoreAst.mkExpr(ECast(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("it"), null, null), "count"), []), TTyNamed("", "usize", []), null), rvIntTy, TCNumeric), rvIntTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var ssRegProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.StaticStrReg",
				outputPath: "src/demo/static_str_reg.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(idxOwnedFn), DFunc(iterFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var ssRegOutProg = brbr.targets.rust.passes.RustStaticStrPass.run(ssRegProg);
		var ssRegOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), ssRegOutProg.files[0]);
		assert(!contains(ssRegOutSrc, "Vec<&'static str>"), "StaticStrReg does not downgrade v to Vec<&'static str> on EIndex clone or .iter(): " + ssRegOutSrc);

		// Regression 3 & 4: RustVecOptPass skips self-shadowing clone+push and self-aliased array_concat append
		var i32VecTy:TType<RustTyExt> = TTyArray(rvIntTy, false);
		var selfShadowFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "self_shadow_clone_push",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "a", label: null, ty: i32VecTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null}],
			retType: i32VecTy,
			body: [
				SLocal("a", i32VecTy, TMVar, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("a"), i32VecTy, null))), i32VecTy, null), null),
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("a"), i32VecTy, null), "push"), [
					CoreAst.mkExpr(ELit(TLInt("1", 32, true)), rvIntTy, null)
				]), CoreAst.unitType(), null), null),
				SReturn(CoreAst.mkExpr(EIdent("a"), i32VecTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var selfConcatAssignFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "self_concat_assign",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "a", label: null, ty: i32VecTy, isMutable: true, isOptional: false, isInout: false, defaultExpr: null, span: null}],
			retType: i32VecTy,
			body: [
				SAssign(
					CoreAst.mkExpr(EIdent("a"), i32VecTy, null),
					null,
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "array_concat"], [
						CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("a"), i32VecTy, null))), null, null),
						CoreAst.mkExpr(EIdent("a"), i32VecTy, null)
					])), i32VecTy, null),
					null
				),
				SReturn(CoreAst.mkExpr(EIdent("a"), i32VecTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var selfConcatMutFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "self_concat_mut_assign",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "a", label: null, ty: i32VecTy, isMutable: true, isOptional: false, isInout: false, defaultExpr: null, span: null}],
			retType: i32VecTy,
			body: [
				SExt(RSMutAssign(
					CoreAst.mkExpr(EIdent("a"), i32VecTy, null),
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "array_concat"], [
						CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("a"), i32VecTy, null))), null, null),
						CoreAst.mkExpr(EIdent("a"), i32VecTy, null)
					])), i32VecTy, null)
				)),
				SReturn(CoreAst.mkExpr(EIdent("a"), i32VecTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var vecAliasProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.VecSelfAlias",
				outputPath: "src/demo/vec_self_alias.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(selfShadowFn), DFunc(selfConcatAssignFn), DFunc(selfConcatMutFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var vecAliasOutProg = brbr.targets.rust.passes.RustVecOptPass.run(vecAliasProg);
		var vecAliasOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), vecAliasOutProg.files[0]);
		assert(!contains(vecAliasOutSrc, "extend_from_slice"), "VecSelfAlias skips clone+push fusion when self-shadowing: " + vecAliasOutSrc);
		assert(!contains(vecAliasOutSrc, ".append(&mut __rhs)"), "VecSelfAlias skips array_concat append fusion when rhs mentions target: " + vecAliasOutSrc);

		// Regression 5: RustSumFoldPass preserves element type annotation when downgrading read-only Vec<f32> to slice
		var f32Ty:TType<RustTyExt> = CoreAst.floatType(32, FloatRole.FRValue);
		var f32VecTy:TType<RustTyExt> = TTyArray(f32Ty, false);
		var sliceTyFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "readonly_f32_slice",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: f32Ty,
			body: [
				SLocal("k", f32VecTy, TMLet, CoreAst.mkExpr(EExt(REVecMacro([
					CoreAst.mkExpr(ELit(TLFloat("1.5", 32)), f32Ty, null),
					CoreAst.mkExpr(ELit(TLFloat("2.5", 32)), f32Ty, null)
				])), f32VecTy, null), null),
				SReturn(CoreAst.mkExpr(EIndex(
					CoreAst.mkExpr(EIdent("k"), f32VecTy, null),
					CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null)
				), f32Ty, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var sumSliceProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.SumSlice",
				outputPath: "src/demo/sum_slice.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(sliceTyFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var sumSliceOutProg = brbr.targets.rust.passes.RustSumFoldPass.run(sumSliceProg);
		var sumSliceOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), sumSliceOutProg.files[0]);
		assert(contains(sumSliceOutSrc, "let k: &[f32] = &["), "SumSlice preserves &[f32] annotation on downgraded read-only Vec<f32>: " + sumSliceOutSrc);

		// Regression 6: RustStaticStrPass must not count Self { ... } inside a struct's own ctor as an external ctor call
		var strTy:TType<RustTyExt> = CoreAst.stringType();
		var selfCtorItemDecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.UncalledItem",
			name: "UncalledItem",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: true,
			isFinal: true,
			typeParams: [],
			superType: null,
			interfaces: [],
			fields: [
				{name: "value", ty: rvIntTy, visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null},
				{name: "tag", ty: strTy, visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null}
			],
			ctor: {
				name: "new",
				visibility: TVPublic,
				typeParams: [],
				params: [
					{name: "value", label: null, ty: rvIntTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null},
					{name: "tag", label: null, ty: strTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null}
				],
				retType: TTyNamed("Self", "Self", []),
				body: [
					SReturn(CoreAst.mkExpr(EExt(REStructLit("Self", [
						{name: "value", value: CoreAst.mkExpr(EIdent("value"), rvIntTy, null)},
						{name: "tag", value: CoreAst.mkExpr(EIdent("tag"), strTy, null)}
					], null)), TTyNamed("Self", "Self", []), null), null)
				],
				isStatic: true,
				isAsync: false,
				isOverride: false,
				span: null
			},
			methods: [],
			statics: [],
			staticMethods: [],
			span: null
		};
		var selfCtorProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.SelfCtorStaticStr",
				outputPath: "src/demo/self_ctor_static_str.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DClass(selfCtorItemDecl)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var selfCtorOutProg = brbr.targets.rust.passes.RustStaticStrPass.run(selfCtorProg);
		var selfCtorOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), selfCtorOutProg.files[0]);
		assert(!contains(selfCtorOutSrc, "&'static str"), "StaticStr skips promotion when only Self { ... } inside own ctor exists: " + selfCtorOutSrc);
		assert(contains(selfCtorOutSrc, "pub tag: String"), "StaticStr keeps String field when struct has no external ctor calls: " + selfCtorOutSrc);

		// Regression 7: RustRcStrPass keeps public ctor ABI compatible with String via impl Into<std::rc::Rc<str>>
		var rcCellDecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.RcCell",
			name: "RcCell",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: true,
			isFinal: true,
			typeParams: [],
			superType: null,
			interfaces: [],
			fields: [
				{name: "value", ty: rvIntTy, visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null},
				{name: "label", ty: strTy, visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: null}
			],
			ctor: {
				name: "new",
				visibility: TVPublic,
				typeParams: [],
				params: [
					{name: "value", label: null, ty: rvIntTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null},
					{name: "label", label: null, ty: strTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null}
				],
				retType: TTyNamed("Self", "Self", []),
				body: [
					SReturn(CoreAst.mkExpr(EExt(REPathCall(["Self"], [
						CoreAst.mkExpr(EExt(REPathCall(["std::rc::Rc::new"], [
							CoreAst.mkExpr(EExt(REStructLit("RcCellData", [
								{name: "value", value: CoreAst.mkExpr(EIdent("value"), rvIntTy, null)},
								{name: "label", value: CoreAst.mkExpr(EIdent("label"), strTy, null)}
							], null)), TTyNamed("RcCellData", "RcCellData", []), null)
						])), TTyNamed("RcCellData", "RcCellData", []), null)
					])), TTyNamed("Self", "Self", []), null), null)
				],
				isStatic: true,
				isAsync: false,
				isOverride: false,
				span: null
			},
			methods: [],
			statics: [],
			staticMethods: [],
			span: null
		};
		var rcStrProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.RcStrCtorAbi",
				outputPath: "src/demo/rc_str_ctor_abi.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DExt(RDImmutableRcStruct(rcCellDecl, ["Clone", "Debug"], false))]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var rcStrOutProg = brbr.targets.rust.passes.RustRcStrPass.run(rcStrProg);
		var rcStrOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), rcStrOutProg.files[0]);
		assert(contains(rcStrOutSrc, "pub label: std::rc::Rc<str>"), "RcStr promotes field to std::rc::Rc<str>: " + rcStrOutSrc);
		assert(contains(rcStrOutSrc, "label: impl Into<std::rc::Rc<str>>"), "RcStr ctor accepts impl Into<std::rc::Rc<str>>: " + rcStrOutSrc);
		assert(contains(rcStrOutSrc, "let label: std::rc::Rc<str> = label.into();"), "RcStr ctor converts param via .into(): " + rcStrOutSrc);

		// Regression 8: Borrowed wrapping compound assign parenthesizes *cell.borrow() before .clone()
		var voidTy = CoreAst.voidType();
		var boolTy = CoreAst.boolType();
		var wrapBorrowFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "bump",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: voidTy,
			body: [
				SAssign(
					CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EExt(REBorrowCall(CoreAst.mkExpr(EIdent("count"), rvIntTy, null), true)), rvIntTy, null))), rvIntTy, null),
					TBAdd,
					CoreAst.mkExpr(ELit(TLInt("1", 32, true)), rvIntTy, null),
					null
				)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var wrapBorrowSrc = RustPrinterDecl.printFile(RustPrintContext.create(), {
			moduleName: "demo.WrapBorrow",
			outputPath: "src/demo/wrap_borrow.rs",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DFunc(wrapBorrowFn)]
		});
		assert(contains(wrapBorrowSrc, "let __cur = (*count.borrow()).clone();"), "wrapping compound assign parenthesizes borrow deref before clone: " + wrapBorrowSrc);

		// Regression 9: Value-returning closure inside void fn keeps its own return type
		var voidWithClosureFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "run_closure",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: voidTy,
			body: [
				SLocal("cb", null, TMLet, CoreAst.mkExpr(EExt(REMoveClosure(
					[{name: "x", label: null, ty: rvIntTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null}],
					strTy,
					[SReturn(CoreAst.mkExpr(ELit(TLString("ok")), strTy, null), null)]
				)), null, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var closureRetSrc = RustPrinterDecl.printFile(RustPrintContext.create(), {
			moduleName: "demo.ClosureRet",
			outputPath: "src/demo/closure_ret.rs",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DFunc(voidWithClosureFn)]
		});
		assert(contains(closureRetSrc, "return \"ok\";"), "REMoveClosure inside void fn preserves closure return type: " + closureRetSrc);
		assert(!contains(closureRetSrc, "return;"), "REMoveClosure inside void fn does not emit void return: " + closureRetSrc);

		// Regression 10: StaticStrPass strips .to_string() in promoted Vec<&'static str> and updates EIndex type
		var vecStrLocalTy = TTyArray(strTy, false);
		var vecStrFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "check_vec",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "actual", label: null, ty: strTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null}],
			retType: boolTy,
			body: [
				SLocal("names", vecStrLocalTy, TMLet, CoreAst.mkExpr(EExt(REVecMacro([
					CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("a")), strTy, null), "to_string"), []), strTy, null),
					CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("b")), strTy, null), "to_string"), []), strTy, null)
				])), vecStrLocalTy, null), null),
				SReturn(CoreAst.mkExpr(EBinary(
					TBEq,
					CoreAst.mkExpr(EIdent("actual"), strTy, null),
					CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("names"), vecStrLocalTy, null), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null)), strTy, null)
				), boolTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var vecStrProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.VecStr",
				outputPath: "src/demo/vec_str.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(vecStrFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var vecStrOutProg = brbr.targets.rust.passes.RustStaticStrPass.run(vecStrProg);
		var vecStrOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), vecStrOutProg.files[0]);
		assert(contains(vecStrOutSrc, "vec![\"a\", \"b\"]"), "StaticStr strips .to_string() from promoted Vec<&'static str>: " + vecStrOutSrc);
		assert(!contains(vecStrOutSrc, "names[0 as usize]).as_str()"), "StaticStr updates EIndex type so comparison skips .as_str(): " + vecStrOutSrc);

		// Regression 11: StaticStrPass disqualifies Option<String> param compared against non-static Option<String>
		var optStrTy = TTyNullable(strTy);
		var optCmpFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "matches_opt",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "values", label: null, ty: TTyArray(optStrTy, false), isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null},
				{name: "expected", label: null, ty: optStrTy, isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null}
			],
			retType: boolTy,
			body: [
				SReturn(CoreAst.mkExpr(EBinary(
					TBEq,
					CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("values"), TTyArray(optStrTy, false), null), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), rvIntTy, null)), optStrTy, null),
					CoreAst.mkExpr(EIdent("expected"), optStrTy, null)
				), boolTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var optCmpProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.OptCmp",
				outputPath: "src/demo/opt_cmp.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					DFunc(optCmpFn),
					DFunc({
						name: "caller",
						visibility: TVPublic,
						typeParams: [],
						params: [],
						retType: boolTy,
						body: [SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("matches_opt", null), [
							CoreAst.mkExpr(EExt(REVecMacro([])), TTyArray(optStrTy, false), null),
							CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [CoreAst.mkExpr(ELit(TLString("a")), strTy, null)]), optStrTy, null)
						]), boolTy, null), null)],
						isStatic: true,
						isAsync: false,
						isOverride: false,
						span: null
					})
				]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var optCmpOutProg = brbr.targets.rust.passes.RustStaticStrPass.run(optCmpProg);
		var optCmpOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), optCmpOutProg.files[0]);
		assert(contains(optCmpOutSrc, "expected: Option<String>"), "StaticStr disqualifies Option<String> param compared against Option<String>: " + optCmpOutSrc);

		// Regression 12: RustRcStrPass uses .as_ref() when comparing &rc_field == other
		var rcCmpFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "has_label",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "cell", label: null, ty: TTyNamed("RcCell", "RcCell", []), isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null},
				{name: "key", label: null, ty: TTyExt(RTRef(false, "", TTyNamed("str", "str", []))), isMutable: false, isOptional: false, isInout: false, defaultExpr: null, span: null}
			],
			retType: boolTy,
			body: [
				SReturn(CoreAst.mkExpr(EBinary(
					TBEq,
					CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("cell"), TTyNamed("RcCell", "RcCell", []), null), "label"), strTy, null))), null, null),
					CoreAst.mkExpr(EIdent("key"), TTyExt(RTRef(false, "", TTyNamed("str", "str", []))), null)
				), boolTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var rcCmpProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.RcStrCmp",
				outputPath: "src/demo/rc_str_cmp.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DExt(RDImmutableRcStruct(rcCellDecl, ["Clone", "Debug"], false)), DFunc(rcCmpFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var rcCmpOutProg = brbr.targets.rust.passes.RustRcStrPass.run(rcCmpProg);
		var rcCmpOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), rcCmpOutProg.files[0]);
		assert(contains(rcCmpOutSrc, "cell.label.as_ref() == key"), "RcStrPass compares &rc_field via .as_ref(): " + rcCmpOutSrc);

		// Regression 13: haxe.ds.StringMap lowers to BoringOrderedMap (insertion order, no alphabetical sort)
		var omLowerTy = TTyNamed("crate.boring_rt.BoringOrderedMap", "crate::boring_rt::BoringOrderedMap", [strTy, strTy]);
		var omTyStr = RustPrinterType.printType(omLowerTy);
		assert(contains(omTyStr, "BoringOrderedMap<String, String>"), "BoringOrderedMap type prints cleanly: " + omTyStr);
		assert(!contains(omTyStr, "std::collections::HashMap"), "BoringOrderedMap avoids unordered HashMap: " + omTyStr);

		var omFmtStr = RustPrinterExpr.printRootExpr(
			RustPrintContext.create(),
			CoreAst.mkExpr(EExt(REFormatMacro("{}", [CoreAst.mkExpr(EIdent("m"), omLowerTy, null)])), strTy, null)
		);
		assert(contains(omFmtStr, "fmt_ordered_map"), "format! on BoringOrderedMap uses fmt_ordered_map: " + omFmtStr);

		var omExistsStr = RustPrinterExpr.printRootExpr(
			RustPrintContext.create(),
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("m"), omLowerTy, null), "exists"), [CoreAst.mkExpr(ELit(TLString("k")), strTy, null)]), boolTy, null)
		);
		assert(contains(omExistsStr, "contains_key"), "BoringOrderedMap.exists lowers to contains_key: " + omExistsStr);

		var omSetStr = RustPrinterExpr.printRootExpr(
			RustPrintContext.create(),
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("m"), omLowerTy, null), "set"), [CoreAst.mkExpr(ELit(TLString("k")), strTy, null), CoreAst.mkExpr(ELit(TLString("v")), strTy, null)]), voidTy, null)
		);
		assert(contains(omSetStr, ".insert("), "BoringOrderedMap.set lowers to insert: " + omSetStr);

		var omNewStr = RustPrinterExpr.printRootExpr(
			RustPrintContext.create(),
			CoreAst.mkExpr(ECall(TCTNew("Map", []), []), omLowerTy, null)
		);
		assert(contains(omNewStr, "BoringOrderedMap::new()"), "Map constructor lowers to BoringOrderedMap::new(): " + omNewStr);

		// Regression 14: RustCloneElidePass keeps .clone() on pattern binding of borrowed scrutinee
		var optStrTy = TTyNullable(strTy);
		var refOptStrTy = TTyExt(RTRef(false, null, optStrTy));
		var borrowedMatchFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "borrowed_match_clone",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "opt", label: null, ty: refOptStrTy, isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: strTy,
			body: [
				SReturn(CoreAst.mkExpr(EExt(REMatchArm(
					CoreAst.mkExpr(EIdent("opt"), refOptStrTy, null),
					[
						{
							pat: PEnum("", "Some", [PBind("v", false)]),
							guard: null,
							value: CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("v"), strTy, null), "clone"), []), strTy, null)
						},
						{
							pat: PEnum("", "None", []),
							guard: null,
							value: CoreAst.mkExpr(ELit(TLString("")), strTy, null)
						}
					]
				)), strTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var bmProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.BorrowedMatch",
				outputPath: "src/demo/borrowed_match.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(borrowedMatchFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var bmOutProg = brbr.targets.rust.passes.RustCloneElidePass.run(bmProg);
		var bmOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), bmOutProg.files[0]);
		assert(contains(bmOutSrc, "v.clone()"), "CloneElide keeps .clone() on borrowed match binding: " + bmOutSrc);

		// Regression 15: RustLowerLitAndOp postfix ++ on Null<Int> binds Option<i32> and matches __prev
		var irNullInt = TNull(TInt(32));
		var irIdentN = mkExpr(ELocal(mkVar(999, "n", irNullInt, true)), irNullInt, 1);
		var nullIncExpr = brbr.targets.rust.lower.RustLowerLitAndOp.lowerUnOp(
			UOIncrement,
			true,
			irIdentN,
			irNullInt,
			null,
			function(_) return CoreAst.mkExpr(EIdent("n"), TTyNullable(intTy), null),
			function(_) return TTyNullable(intTy)
		);
		var nullIncSrc = RustPrinterExpr.printRootExpr(RustPrintContext.create(), nullIncExpr);
		assert(contains(nullIncSrc, "let __prev: Option<i32> = n;"), "Null<Int> postfix ++ binds Option<i32>: " + nullIncSrc);
		assert(contains(nullIncSrc, "match __prev"), "Null<Int> postfix ++ matches __prev: " + nullIncSrc);

		// Regression 16: RustRcStrPass coerces &rc_field when passed to a &String callee
		var takeRefStringFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "take_ref_string",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "s", label: null, ty: TTyExt(RTRef(false, null, strTy)), isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: boolTy,
			body: [SReturn(CoreAst.mkExpr(ELit(TLBool(true)), boolTy, null), null)],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var callRefStringFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "call_ref_string",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "cell", label: null, ty: TTyNamed("demo.RcCell", "RcCell", []), isMutable: false, isOptional: false, isInout: false, span: null, defaultExpr: null}],
			retType: boolTy,
			body: [
				SReturn(CoreAst.mkExpr(ECall(
					TCTFreeFunc("take_ref_string", null),
					[CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("cell"), TTyNamed("demo.RcCell", "RcCell", []), null), "label"), strTy, null))), TTyExt(RTRef(false, null, strTy)), null)]
				), boolTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var rcRefProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.RcStrRef",
				outputPath: "src/demo/rc_str_ref.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					DExt(RDImmutableRcStruct(rcCellDecl, ["Clone", "Debug"], false)),
					DFunc(takeRefStringFn),
					DFunc(callRefStringFn),
					DExt(RDConstDecl("FLAG", boolTy, CoreAst.mkExpr(ELit(TLBool(true)), boolTy, null), TVPublic))
				]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var rcRefOutProg = brbr.targets.rust.passes.RustRcStrPass.run(rcRefProg);
		var rcRefOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), rcRefOutProg.files[0]);
		assert(contains(rcRefOutSrc, "&cell.label.to_string()"), "RcStrPass coerces &rc_field for &String callee: " + rcRefOutSrc);

		// Regression 17: RustInlineRefCellPass disqualifies fields escaping through SThrow
		var cellFieldTy = TTyExt(RTRcRefCell(intTy));
		var escStruct:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: "demo.EscBox",
			name: "EscBox",
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: false,
			typeParams: [],
			superType: null,
			interfaces: [],
			ctor: {
				name: "new",
				visibility: TVPublic,
				typeParams: [],
				params: [],
				retType: TTyNamed("demo.EscBox", "EscBox", []),
				body: [
					SReturn(CoreAst.mkExpr(EExt(REStructLit("EscBoxData", [
						{name: "count", value: CoreAst.mkExpr(EExt(RERcRefCellNew(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), intTy, null))), cellFieldTy, null)}
					], null)), TTyNamed("demo.EscBoxData", "EscBoxData", []), null), null)
				],
				isStatic: true,
				isAsync: false,
				isOverride: false,
				span: null
			},
			fields: [{name: "count", ty: cellFieldTy, visibility: TVPrivate, mutability: TMLet, isStatic: false, init: null, span: null}],
			methods: [{
				name: "boom",
				visibility: TVPublic,
				typeParams: [],
				params: [],
				retType: voidTy,
				body: [
					SThrow(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), TTyNamed("demo.EscBox", "EscBox", []), null), "count"), cellFieldTy, null), null)
				],
				isStatic: false,
				isAsync: false,
				isOverride: false,
				span: null
			}],
			statics: [],
			staticMethods: [],
			span: null
		};
		var escProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.EscBox",
				outputPath: "src/demo/esc_box.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DClass(escStruct)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var escOutProg = brbr.targets.rust.passes.RustInlineRefCellPass.run(escProg);
		var escOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), escOutProg.files[0]);
		assert(contains(escOutSrc, "Rc<RefCell<i32>>") || contains(escOutSrc, "std::rc::Rc<std::cell::RefCell<i32>>"), "InlineRefCellPass disqualifies SThrow-escaping field: " + escOutSrc);

		// Verify RustVecOptPass does not rewrite borrowed rhs in array_concat self-assign
		var vecI32Ty:TType<RustTyExt> = TTyArray(intTy, false);
		var borrowVecTy:TType<RustTyExt> = TTyExt(RTRef(false, null, vecI32Ty));
		var aIdent = CoreAst.mkExpr(EIdent("a"), vecI32Ty, null);
		var bBorrow = CoreAst.mkExpr(EIdent("b"), borrowVecTy, null);
		var concatCall = CoreAst.mkExpr(ECall(TCTFreeFunc("array_concat", null), [aIdent, bBorrow]), vecI32Ty, null);
		var vecFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "concat_borrowed",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "a", label: null, ty: vecI32Ty, isOptional: false, isMutable: true, isInout: false, defaultExpr: null, span: null},
				{name: "b", label: null, ty: borrowVecTy, isOptional: false, isMutable: false, isInout: false, defaultExpr: null, span: null}
			],
			retType: vecI32Ty,
			body: [
				SAssign(aIdent, null, concatCall, null),
				SReturn(aIdent, null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var vecProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.VecConcat",
				outputPath: "src/demo/vec_concat.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(vecFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var vecOutProg = brbr.targets.rust.passes.RustVecOptPass.run(vecProg);
		var vecOutSrc = RustPrinterDecl.printFile(RustPrintContext.create(), vecOutProg.files[0]);
		assert(!contains(vecOutSrc, ".append(&mut"), "RustVecOptPass must not rewrite borrowed rhs to append: " + vecOutSrc);

		// Verify Std.is_of_type on owned non-Rc struct uses TypeId and avoids .borrow().__as_any()
		var ownedStructTy:TType<RustTyExt> = TTyNamed("demo.OwnedItem", "OwnedItem", []);
		var isOfTypeCall = CoreAst.mkExpr(ECall(TCTStaticMethod("Std", "is_of_type"), [
			CoreAst.mkExpr(EIdent("item"), ownedStructTy, null),
			CoreAst.mkExpr(EIdent("OwnedItem"), ownedStructTy, null)
		]), CoreAst.boolType(), null);
		var isOfTypeSrc = RustPrinterExpr.printExpr(RustPrintContext.create(), isOfTypeCall);
		assert(contains(isOfTypeSrc, "std::any::Any::type_id"), "Std.is_of_type on owned struct uses Any::type_id: " + isOfTypeSrc);
		assert(!contains(isOfTypeSrc, ".borrow().__as_any()"), "Std.is_of_type on owned struct must not emit .borrow().__as_any(): " + isOfTypeSrc);
	}

	static function testStringBareCloneSkipsLocalBorrow():Void {
		var strTy:TType<RustTyExt> = CoreAst.stringType();
		var holderTy:TType<RustTyExt> = TTyNamed("demo.Holder", "Holder", []);
		var holderText = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("holder"), holderTy, null), "text"), strTy, null);
		var toStr = CoreAst.mkExpr(ECall(TCTMethod(holderText, "to_string"), []), strTy, null);
		var textIdent = CoreAst.mkExpr(EIdent("text"), strTy, null);
		var cloneText = CoreAst.mkExpr(EExt(REClone(textIdent)), strTy, null);
		var fnDecl:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "check_str_borrow",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "holder", label: null, ty: holderTy, isOptional: false, isMutable: false, isInout: false, defaultExpr: null, span: null}],
			retType: strTy,
			body: [
				SLocal("text", strTy, TMConst, toStr, null),
				SLocal("s", strTy, TMConst, cloneText, null),
				SReturn(CoreAst.mkExpr(EIdent("s"), strTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.StrBorrow",
				outputPath: "src/demo/str_borrow.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(fnDecl)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var outProg = brbr.targets.rust.passes.RustBorrowRewritePass.rewriteLocalBorrows(prog, null);
		var outSrc = RustPrinterDecl.printFile(RustPrintContext.create(), outProg.files[0]);
		assert(!contains(outSrc, "let text: &str"), "RustBorrowRewritePass skips String -> &str borrow when bare clone exists: " + outSrc);
	}

	static function testMutParamByValCallsSkipMutRef():Void {
		var vecTy:TType<RustTyExt> = TTyArray(CoreAst.int32Type(), false);
		var selfTy:TType<RustTyExt> = TTyNamed("demo.Box", "Box", []);
		var pIdent = CoreAst.mkExpr(EIdent("items"), vecTy, null);
		var methodCall = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("b"), selfTy, null), "consume"), [pIdent]), CoreAst.voidType(), null);
		var pathCall = CoreAst.mkExpr(EExt(REPathCall(["demo", "wrap"], [pIdent])), CoreAst.voidType(), null);
		var pushCall = CoreAst.mkExpr(ECall(TCTMethod(pIdent, "push"), [CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), null)]), CoreAst.voidType(), null);
		var fnMethod:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "pass_to_method",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "b", label: null, ty: selfTy, isOptional: false, isMutable: false, isInout: false, defaultExpr: null, span: null},
				{name: "items", label: null, ty: vecTy, isOptional: false, isMutable: true, isInout: false, defaultExpr: null, span: null}
			],
			retType: CoreAst.voidType(),
			body: [SExpr(pushCall, null), SExpr(methodCall, null)],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var fnPath:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "pass_to_path",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "items", label: null, ty: vecTy, isOptional: false, isMutable: true, isInout: false, defaultExpr: null, span: null}
			],
			retType: CoreAst.voidType(),
			body: [SExpr(pushCall, null), SExpr(pathCall, null)],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.MutParamSafety",
				outputPath: "src/demo/mut_param_safety.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(fnMethod), DFunc(fnPath)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var outProg = brbr.targets.rust.passes.RustBorrowRewritePass.run(prog);
		var outSrc = RustPrinterDecl.printFile(RustPrintContext.create(), outProg.files[0]);
		assert(!contains(outSrc, "items: &mut Vec<i32>"), "isMutParamSafeForMutRef rejects bare param passed to method/REPathCall: " + outSrc);
	}

	static function testBorrowedStrParamsScopedInBlocks():Void {
		var strTy:TType<RustTyExt> = CoreAst.stringType();
		var refStrTy:TType<RustTyExt> = TTyExt(RTRef(false, null, strTy));
		var ctx = RustPrintContext.create();
		ctx.borrowedStrParams.set("outer_ref", true);
		var w = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmts(ctx, w, [
			SLocal("inner_ref", refStrTy, TMLet, CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("src"), strTy, null))), refStrTy, null), null),
			SLocal("outer_ref", strTy, TMLet, CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(ELit(TLString("x")), strTy, null), "to_string"), []), strTy, null), null)
		], false);
		assert(!ctx.borrowedStrParams.exists("inner_ref"), "borrowedStrParams must not leak inner block local");
		assert(ctx.borrowedStrParams.exists("outer_ref"), "borrowedStrParams must restore shadowed outer param");

		// Verify str_utf16_len on a borrowed &str local does not emit .to_string()
		var lenCtx = RustPrintContext.create();
		lenCtx.borrowedStrParams.set("id", true);
		var lenExpr = CoreAst.mkExpr(
			EExt(REPathCall(["crate", "boring_rt", "str_utf16_len"], [CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent("id"), refStrTy, null))), strTy, null))), strTy, null)])),
			CoreAst.int32Type(),
			null
		);
		var lenSrc = RustPrinterExpr.printExpr(lenCtx, lenExpr);
		assert(!contains(lenSrc, ".to_string()"), "str_utf16_len must not emit .to_string() on borrowed &str: " + lenSrc);
	}

	static function testMutRefParamMoveClosureSafety():Void {
		var vecTy:TType<RustTyExt> = TTyNamed("", "Vec", [CoreAst.int32Type()]);
		var refMutVecTy:TType<RustTyExt> = TTyExt(RTRef(true, null, vecTy));
		var itemsIdent = CoreAst.mkExpr(EIdent("items"), vecTy, null);
		var pushCall = CoreAst.mkExpr(
			ECall(TCTMethod(itemsIdent, "push"), [CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), null)]),
			CoreAst.voidType(),
			null
		);
		var moveCl = CoreAst.mkExpr(
			EExt(REMoveClosure([], null, [SExpr(pushCall, null)])),
			CoreAst.voidType(),
			null
		);
		var fnBorrow:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "move_cap",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "items", label: null, ty: vecTy, isOptional: false, isMutable: true, isInout: false, defaultExpr: null, span: null}],
			retType: CoreAst.voidType(),
			body: [SExpr(pushCall, null), SLocal("f", null, TMLet, moveCl, null)],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.MoveCapSafety",
				outputPath: "src/demo/move_cap_safety.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(fnBorrow)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var borrowOut = brbr.targets.rust.passes.RustBorrowRewritePass.run(prog);
		var borrowSrc = RustPrinterDecl.printFile(RustPrintContext.create(), borrowOut.files[0]);
		assert(!contains(borrowSrc, "items: &mut Vec<i32>"), "isMutParamSafeForMutRef rejects param captured by REMoveClosure: " + borrowSrc);

		// Also verify RustAutoClonePass does not emit `let mut items = items.clone();` for an already-&mut param in a loop
		var fnAlreadyMut:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "already_mut_cap",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "items", label: null, ty: refMutVecTy, isOptional: false, isMutable: true, isInout: false, defaultExpr: null, span: null}],
			retType: CoreAst.voidType(),
			body: [SWhile(CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), null), [SLocal("f", null, TMLet, moveCl, null)], null)],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var mutProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.AlreadyMutCap",
				outputPath: "src/demo/already_mut_cap.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(fnAlreadyMut)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var cloneOut = brbr.targets.rust.passes.RustAutoClonePass.run(mutProg);
		var cloneSrc = RustPrinterDecl.printFile(RustPrintContext.create(), cloneOut.files[0]);
		assert(!contains(cloneSrc, "let mut items = items.clone();"), "RustAutoClonePass must not clone &mut param in REMoveClosure preStmts: " + cloneSrc);
	}

	static function testMathFloatWidenExtSymmetry():Void {
		var i32Ty:TType<RustTyExt> = CoreAst.int32Type();
		var f64Ty:TType<RustTyExt> = CoreAst.floatType(64, FRValue);
		var floorCall = CoreAst.mkExpr(
			ECall(TCTMethod(CoreAst.mkExpr(ELit(TLFloat("1.5", 64)), f64Ty, null), "floor"), []),
			f64Ty,
			null
		);
		var init = CoreAst.mkExpr(ECast(floorCall, i32Ty, TCNumeric), i32Ty, null);
		var xIdent = CoreAst.mkExpr(EIdent("x"), i32Ty, null);
		var xFloat = CoreAst.mkExpr(ECast(xIdent, f64Ty, TCNumeric), f64Ty, null);
		var fn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "widen_ext",
			visibility: TVPublic,
			typeParams: [],
			params: [],
			retType: i32Ty,
			body: [
				SLocal("x", i32Ty, TMLet, init, null),
				SLocal("f", f64Ty, TMLet, xFloat, null),
				SLocal("v", null, TMLet, CoreAst.mkExpr(EExt(REVecMacro([xIdent])), null, null), null),
				SExt(RSExprTail(xIdent))
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.MathWidenExt",
				outputPath: "src/demo/math_widen_ext.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(fn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var outProg = brbr.targets.rust.passes.RustMathFloatWidenPass.run(prog);
		var outSrc = RustPrinterDecl.printFile(RustPrintContext.create(), outProg.files[0]);
		assert(contains(outSrc, "let x: f64 ="), "MathFloatWiden widens x to f64: " + outSrc);
		assert(contains(outSrc, "vec![x as i32]"), "MathFloatWiden casts widened x back to i32 inside REVecMacro: " + outSrc);
		assert(contains(outSrc, "x as i32"), "MathFloatWiden casts widened x back to i32 inside RSExprTail: " + outSrc);
	}

	static function testTryCatchPanicNonLocalControlFlow():Void {
		var i32Ty:TType<RustTyExt> = CoreAst.int32Type();
		var ctx = RustPrintContext.create();
		ctx.currentFnRetTy = i32Ty;
		var innerSingle = SExt(RSTryCatchPanic(
			[SReturn(CoreAst.mkExpr(ELit(TLInt("7", 32, true)), i32Ty, null), null)],
			"e",
			null,
			[]
		));
		var w1 = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmts(ctx, w1, [SExt(RSTryCatchPanic([innerSingle], "outer_e", null, []))], false);
		var src1 = w1.finish();
		assert(contains(src1, "return __TryCf::Return(7);"), "nested RSTryCatchPanic rewrites inner return to __TryCf::Return: " + src1);
		assert(contains(src1, "Ok(__inner_cf) => return __inner_cf,"), "nested RSTryCatchPanic propagates __inner_cf: " + src1);

		var innerMulti = SExt(RSTryCatchMultiPanic(
			[SReturn(CoreAst.mkExpr(ELit(TLInt("9", 32, true)), i32Ty, null), null)],
			[{errName: "e", catchType: null, body: [SReturn(CoreAst.mkExpr(ELit(TLInt("10", 32, true)), i32Ty, null), null)]}]
		));
		var w2 = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmts(ctx, w2, [SExt(RSTryCatchPanic([innerMulti], "outer_e", null, []))], false);
		var src2 = w2.finish();
		assert(contains(src2, "return __TryCf::Return(9);"), "nested RSTryCatchMultiPanic rewrites try return to __TryCf::Return: " + src2);
		assert(contains(src2, "return __TryCf::Return(10);"), "nested RSTryCatchMultiPanic rewrites catch return to __TryCf::Return: " + src2);
	}

	static function testCloneReusedStringArgsInInitComplete():Void {
		var strTy:TType<RustTyExt> = CoreAst.stringType();
		var sIdent = CoreAst.mkExpr(EIdent("s"), strTy, null);
		var ctx = RustPrintContext.create();
		var w1 = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmts(ctx, w1, [
			SLocal("r", CoreAst.int32Type(), TMLet, CoreAst.mkExpr(ECall(TCTFreeFunc("consume", null), [sIdent]), CoreAst.int32Type(), null), null),
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(sIdent, "len"), []), CoreAst.int32Type(), null), null)
		], false);
		var src1 = w1.finish();
		assert(contains(src1, "consume(s.clone())"), "cloneReusedStringArgsInInit detects TCTMethod receiver reuse: " + src1);

		var w2 = new brbr.printer.SourceWriter("    ");
		RustPrinterStmt.printStmts(ctx, w2, [
			SLocal("r", CoreAst.int32Type(), TMLet, CoreAst.mkExpr(ECall(TCTFreeFunc("consume", null), [sIdent]), CoreAst.int32Type(), null), null),
			SLocal("msg", strTy, TMLet, CoreAst.mkExpr(EExt(REFormatMacro("{}", [sIdent])), strTy, null), null)
		], false);
		var src2 = w2.finish();
		assert(contains(src2, "consume(s.clone())"), "cloneReusedStringArgsInInit detects EExt(REFormatMacro) reuse: " + src2);
	}

	static function testRustAuditDefectRegressions():Void {
		var strTy:TType<RustTyExt> = CoreAst.stringType();
		var i32Ty:TType<RustTyExt> = CoreAst.int32Type();
		// RustCloneElidePass: catch binding must not inherit outer ownedScope.
		var catchFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "catch_shadow",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "e", label: null, ty: strTy, isOptional: false, isMutable: false, isInout: false, span: null}],
			retType: strTy,
			body: [
				STryCatch(
					[SExpr(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, null), null)],
					"e",
					null,
					[SReturn(CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("e"), strTy, null))), strTy, null), null)],
					null,
					null
				),
				SReturn(CoreAst.mkExpr(EIdent("e"), strTy, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var catchProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.CatchShadow",
				outputPath: "src/demo/catch_shadow.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(catchFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var elided = brbr.targets.rust.passes.RustCloneElidePass.run(catchProg);
		var elidedOut = RustPrinterDecl.printFile(RustPrintContext.create(), elided.files[0]);
		assert(contains(elidedOut, "e.clone()"), "RustCloneElidePass preserves clone on catch binding shadowing owned param: " + elidedOut);

		// RustAutoClonePass: SAssign rhs must see target reads before rewriting value.
		var assignFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "assign_order",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "x", label: null, ty: strTy, isOptional: false, isMutable: false, isInout: false, span: null}],
			retType: CoreAst.unitType(),
			body: [
				SAssign(
					CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("arr"), TTyArray(strTy, false), null), CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("x"), strTy, null), "len"), []), i32Ty, null)), strTy, null),
					null,
					CoreAst.mkExpr(EIdent("x"), strTy, null),
					null
				)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var assignProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.AssignOrder",
				outputPath: "src/demo/assign_order.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(assignFn)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var autoCloned = brbr.targets.rust.passes.RustAutoClonePass.run(assignProg);
		var autoOut = RustPrinterDecl.printFile(RustPrintContext.create(), autoCloned.files[0]);
		assert(contains(autoOut, "x.clone()"), "RustAutoClonePass clones SAssign rhs when target reads it: " + autoOut);

		// RustBorrowRewritePass rewrites &Option<Vec<T>> parameter to Option<&Vec<T>> even when an unrelated
		// value is borrowed (&other) or cloned (other.clone()) in the same function.
		var optVecParamTy = TTyNullable(TTyArray(i32Ty, false));
		var refOptVecParamTy:TType<RustTyExt> = TTyExt(RTRef(false, null, optVecParamTy));
		var optRefFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "sum_with_unrelated_ref",
			visibility: TVPublic,
			typeParams: [],
			params: [
				{name: "xs", label: null, ty: refOptVecParamTy, isOptional: false, isMutable: false, isInout: false, span: null},
				{name: "other", label: null, ty: strTy, isOptional: false, isMutable: false, isInout: false, span: null}
			],
			retType: i32Ty,
			body: [
				SReturn(CoreAst.mkExpr(EExt(REMatchArm(
					CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent("xs"), refOptVecParamTy, null))), optVecParamTy, null))), optVecParamTy, null),
					[
						{
							pat: PEnum("Option", "Some", [PBind("inner", null)]),
							guard: null,
							value: CoreAst.mkExpr(EBlockExpr([
								SLocal("_o", strTy, TMLet, CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent("other"), strTy, null))), strTy, null), null),
								SLocal("_r", strTy, TMLet, CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent("other"), strTy, null))), strTy, null), null)
							], CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("inner"), TTyArray(i32Ty, false), null), "len"), []), i32Ty, null)), i32Ty, null)
						},
						{
							pat: PWildcard,
							guard: null,
							value: CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, null)
						}
					]
				)), i32Ty, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var refVecI32Ty:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyArray(i32Ty, false)));
		var optRefCaller:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
			name: "call_sum_with_unrelated_ref",
			visibility: TVPublic,
			typeParams: [],
			params: [{name: "a", label: null, ty: refVecI32Ty, isOptional: false, isMutable: false, isInout: false, span: null}],
			retType: i32Ty,
			body: [
				SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("sum_with_unrelated_ref", null), [
					CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [
						CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent("a"), refVecI32Ty, null))), TTyArray(i32Ty, false), null))), TTyArray(i32Ty, false), null)
					]), optVecParamTy, null))), refOptVecParamTy, null),
					CoreAst.mkExpr(ELit(TLString("x")), strTy, null)
				]), i32Ty, null), null)
			],
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: null
		};
		var optRefProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: TTRust,
			files: [{
				moduleName: "demo.OptRef",
				outputPath: "src/demo/opt_ref.rs",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [DFunc(optRefFn), DFunc(optRefCaller)]
			}],
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
		var optRefRewritten = brbr.targets.rust.passes.RustBorrowRewritePass.rewriteOptionRefParams(optRefProg);
		var optRefOut = RustPrinterDecl.printFile(RustPrintContext.create(), optRefRewritten.files[0]);
		assert(contains(optRefOut, "xs: Option<&Vec<i32>>"), "RustBorrowRewritePass rewrites Option<Vec<T>> with unrelated ref/clone: " + optRefOut);
	}
}

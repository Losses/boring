package brbr.tests;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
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
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.EmitSink;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinCompiler;
import brbr.targets.kotlin.ast.KotlinExt.KotlinDeclExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinExprExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinStmtExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt;
import brbr.targets.kotlin.ast.KotlinPrinterDecl;
import brbr.targets.kotlin.lower.KotlinAstPipeline;
import brbr.targets.kotlin.passes.KotlinAstPasses;

/**
 * End-to-end tests for the Kotlin Target AST pipeline (`KotlinAstPipeline`),
 * `KotlinCompiler.emitModuleViaTast` / `emitProgramViaTast`, `KotlinAstPasses`,
 * and `KotlinPrinterDecl.printFile`.
 */
class KotlinBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		runAll();
		HostIo.printLine("KotlinBackendTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "KotlinBackendTests failed: " + Std.string(failed);
			#end
		}
	}

	public static function runAll():Void {
		passed = 0;
		failed = 0;
		testKotlinAstPipeline();
		testNotNullCollapsePass();
		testEmitProgramAndCompilerWiring();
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
			floatRole: FRNone,
			useMode: UMRead
		};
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
			useMode: UMRead,
			span: span(0, 1)
		};
	}

	static function mkBaseProgram(modName:String, decls:Array<bir.IrAst.IrTypeDecl>):IrProgram {
		var mod:IrModule = {
			name: modName,
			fileIdx: 0,
			filePath: "src/" + modName.split(".").join("/") + ".hx",
			imports: [],
			decls: decls,
			dataTables: [],
			span: span(0, 1)
		};
		return {
			formatVersion: 1,
			modules: [mod],
			mainModule: modName,
			mainType: null
		};
	}

	public static function buildDemoProgram():IrProgram {
		var sp = span(0, 1);

		var topConst:IrField = {
			name: "ANSWER",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TInt(32),
			kind: IFKVar(true, false),
			init: mkExpr(EConst(ICInt(42)), TInt(32)),
			declOrder: 0,
			span: sp
		};

		var vA = mkVar(10, "a", TInt(32), false);
		var vB = mkVar(11, "b", TInt(32), false);
		var vOpt = mkVar(12, "opt", TNull(TInt(32)), false);
		var vImmutable = mkVar(13, "base", TInt(32), true);
		var vAcc = mkVar(14, "acc", TInt(32), true);

		var doubleNotNull = mkExpr(
			ECast(
				mkExpr(
					ECast(
						mkExpr(ELocal(vOpt), TNull(TInt(32))),
						TInt(32),
						CKDowncast
					),
					TInt(32)
				),
				TInt(32),
				CKDowncast
			),
			TInt(32)
		);

		var body = mkExpr(EBlock([
			mkExpr(EVar(vImmutable, mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vA), TInt(32)), mkExpr(ELocal(vB), TInt(32))), TInt(32))), TVoid),
			mkExpr(EVar(vAcc, mkExpr(ELocal(vImmutable), TInt(32))), TVoid),
			mkExpr(
				EBinOp(
					BOAssign,
					mkExpr(ELocal(vAcc), TInt(32)),
					mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vAcc), TInt(32)), doubleNotNull), TInt(32))
				),
				TInt(32)
			),
			mkExpr(EReturn(mkExpr(ELocal(vAcc), TInt(32))), TVoid)
		]), TVoid);

		var addMethod:IrField = {
			name: "addWithOpt",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([
				{name: "a", ty: TInt(32), isOptional: false},
				{name: "b", ty: TInt(32), isOptional: false},
				{name: "opt", ty: TNull(TInt(32)), isOptional: false}
			], TInt(32)),
			kind: IFKMethod({
				args: [vA, vB, vOpt],
				retTy: TInt(32),
				body: body,
				span: sp
			}),
			init: null,
			declOrder: 1,
			span: sp
		};

		var topCls:IrClassDecl = {
			typeId: 100,
			fullName: "sample.PipelineDemoKt",
			pack: ["sample"],
			name: "PipelineDemoKt",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKTopLevel,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [topConst, addMethod],
			declOrder: 0,
			span: sp
		};

		var modeEnum:IrEnumDecl = {
			typeId: 101,
			fullName: "sample.RunMode",
			pack: ["sample"],
			name: "RunMode",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			typeParams: [],
			ctors: [
				{name: "Fast", index: 0, args: [], ty: TEnum("sample.RunMode", []), declOrder: 0, span: sp},
				{name: "Safe", index: 1, args: [], ty: TEnum("sample.RunMode", []), declOrder: 1, span: sp}
			],
			declOrder: 1,
			span: sp
		};

		var vX = mkVar(20, "x", TInt(32), false);
		var vY = mkVar(21, "y", TInt(32), false);
		var sumMethod:IrField = {
			name: "sum",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([
				{name: "x", ty: TInt(32), isOptional: false},
				{name: "y", ty: TInt(32), isOptional: false}
			], TInt(32)),
			kind: IFKMethod({
				args: [vX, vY],
				retTy: TInt(32),
				body: mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vX), TInt(32)), mkExpr(ELocal(vY), TInt(32))), TInt(32))), TVoid),
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};

		var demoCls:IrClassDecl = {
			typeId: 102,
			fullName: "sample.PipelineDemo",
			pack: ["sample"],
			name: "PipelineDemo",
			meta: [],
			metaFlags: DeclMetaFlags.FINAL,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [sumMethod],
			declOrder: 2,
			span: sp
		};

		return mkBaseProgram("sample.PipelineDemo", [IDClass(topCls), IDEnum(modeEnum), IDClass(demoCls)]);
	}

	public static function testKotlinAstPipeline():Void {
		var prog = buildDemoProgram();
		var mod = prog.modules[0];
		var view = new IrView(prog);

		var kt = KotlinAstPipeline.emitModule(mod, view);
		assert(contains(kt, "package sample"), "pipeline emits package header");
		assert(contains(kt, "const val ANSWER: Int = 42"), "const val promotion promotes top-level scalar field");
		assert(contains(kt, "val base: Int = a + b"), "val inference promotes never-reassigned local to val");
		assert(contains(kt, "var acc: Int = base"), "val inference keeps reassigned local as var");
		assert(contains(kt, "enum class RunMode"), "pipeline emits unit-only enum class");
		assert(contains(kt, "class PipelineDemo"), "pipeline emits PipelineDemo class");
		assert(contains(kt, "fun sum(x: Int, y: Int): Int"), "pipeline emits companion method sum");
	}

	public static function testNotNullCollapsePass():Void {
		var sp = span(0, 1);
		var intTy:TType<KotlinTyExt> = CoreAst.int32Type();
		var optIntTy:TType<KotlinTyExt> = CoreAst.nullableType(intTy);
		var ident:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = CoreAst.mkExpr(EIdent("opt"), optIntTy, sp);
		var once:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = CoreAst.mkExpr(EExt(KENotNull(ident)), intTy, sp);
		var twice = CoreAst.mkExpr(EExt(KENotNull(once)), intTy, sp);

		var fn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			name: "unwrapOpt",
			visibility: TVPublic,
			typeParams: [],
			params: [{
				name: "opt",
				label: null,
				ty: optIntTy,
				isMutable: false,
				isOptional: false,
				isInout: false,
				span: sp
			}],
			retType: intTy,
			body: [SReturn(twice, sp)],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: sp
		};

		var file:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: "sample.Collapse",
			outputPath: "sample/Collapse.kt",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [DFunc(fn)]
		};

		var optimized = KotlinAstPasses.runFile(file);
		var rendered = KotlinPrinterDecl.printFile(optimized);
		assert(contains(rendered, "return opt!!"), "collapse pass preserves single !!");
		assert(!contains(rendered, "!!!!"), "collapse pass removes redundant nested KENotNull");
	}

	public static function testEmitProgramAndCompilerWiring():Void {
		var prog = buildDemoProgram();
		var mod = prog.modules[0];
		var view = new IrView(prog);

		var emitted = KotlinAstPipeline.emitProgram(prog, view);
		assert(emitted.length == 1, "emitProgram returns one emitted file");
		assert(emitted[0].path == "sample/PipelineDemo.kt", "emitProgram computes module output path");

		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTKotlin);
		var builder = new EmitPlanBuilder(TTKotlin, "out/kotlin", null, false);
		builder.addModule(mod.name, false, "sample/PipelineDemo.kt");
		var plan = builder.build();

		var viaCompiler = KotlinCompiler.emitModuleViaTast(mod, view, ownership, plan);
		assert(viaCompiler == emitted[0].content, "KotlinCompiler.emitModuleViaTast matches KotlinAstPipeline.emitProgram");

		var sink = new EmitSink();
		KotlinCompiler.emitProgramViaTast(view, ownership, plan, sink);
		var sinkContent = sink.get("sample/PipelineDemo.kt");
		assert(sinkContent != null && sinkContent == viaCompiler, "KotlinCompiler.emitProgramViaTast writes identical output to sink");
	}
}

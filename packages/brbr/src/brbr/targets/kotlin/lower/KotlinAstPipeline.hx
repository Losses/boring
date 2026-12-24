package brbr.targets.kotlin.lower;

import bir.IrAst.IrExpr;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.EmitSink.EmittedFile;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.ast.KotlinExt.KotlinDeclExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinExprExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinStmtExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt;
import brbr.targets.kotlin.ast.KotlinPrinterDecl;
import brbr.targets.kotlin.lower.KotlinLowerControlAndDecl.KotlinLowerCtx;
import brbr.targets.kotlin.lower.KotlinLowerExpr.KotlinLowerExprCallbacks;
import brbr.targets.kotlin.passes.KotlinAstPasses;

/**
 * End-to-end Kotlin Target AST pipeline connecting `SymbolOwnershipTable`,
 * `EmitPlan`, `KotlinLowerType`, `KotlinLowerExpr`, `KotlinLowerControlAndDecl`,
 * `KotlinAstPasses`, and `KotlinPrinterDecl.printFile`.
 */
class KotlinAstPipeline {
	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TProgram<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var files:Array<TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var modules = view.program.modules;
		var i = 0;
		while (i < modules.length) {
			files.push(lowerModule(modules[i], view, ownership, plan));
			i = i + 1;
		}
		return {
			target: TTKotlin,
			files: files,
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
	}

	public static function lowerModule(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var ctx = buildCtx(view, ownership);
		return KotlinLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
	}

	public static function optimizeProgram(
		prog:TProgram<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TProgram<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return KotlinAstPasses.run(prog);
	}

	public static function optimizeFile(
		file:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return KotlinAstPasses.runFile(file);
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):String {
		var lowered = lowerModule(mod, view, ownership, plan);
		var optimized = optimizeFile(lowered);
		return KotlinPrinterDecl.printFile(optimized);
	}

	public static function emitModule(
		mod:IrModule,
		view:IrView,
		?ownership:SymbolOwnershipTable
	):String {
		var effectiveOwnership = ownership != null
			? ownership
			: SymbolOwnershipTable.buildFromIrView(view, TTKotlin);
		var builder = new EmitPlanBuilder(TTKotlin, ".", null, false);
		builder.addModule(mod.name, false, modulePath(mod.name));
		var plan = builder.build();
		return emitModuleToString(mod, view, effectiveOwnership, plan);
	}

	public static function emitProgram(
		prog:IrProgram,
		?view:IrView
	):Array<EmittedFile> {
		var effectiveView = view != null ? view : new IrView(prog);
		var ownership = SymbolOwnershipTable.buildFromIrView(effectiveView, TTKotlin);
		var builder = new EmitPlanBuilder(TTKotlin, ".", null, false);
		var i = 0;
		while (i < prog.modules.length) {
			var mod = prog.modules[i];
			builder.addModule(mod.name, false, modulePath(mod.name));
			i = i + 1;
		}
		var plan = builder.build();
		var lowered = lowerProgram(effectiveView, ownership, plan);
		var optimized = optimizeProgram(lowered);
		var out:Array<EmittedFile> = [];
		var j = 0;
		while (j < optimized.files.length) {
			var file = optimized.files[j];
			out.push({
				path: file.outputPath,
				content: KotlinPrinterDecl.printFile(file)
			});
			j = j + 1;
		}
		return out;
	}

	public static function buildCtx(
		view:IrView,
		ownership:SymbolOwnershipTable
	):KotlinLowerCtx {
		var typeLowerer = new KotlinLowerType(view, ownership);
		var lowerTypeNullFn:Null<IrType>->TType<KotlinTyExt> = function(t:Null<IrType>):TType<KotlinTyExt> {
			return typeLowerer.lowerType(t);
		};
		var lowerTypeFn:IrType->TType<KotlinTyExt> = function(t:IrType):TType<KotlinTyExt> {
			return typeLowerer.lowerType(t);
		};
		var isSealedFn:String->Bool = function(fullName:String):Bool {
			var decl = view.getEnum(fullName);
			if (decl == null) {
				return false;
			}
			var idx = 0;
			while (idx < decl.ctors.length) {
				if (decl.ctors[idx].args.length > 0) {
					return true;
				}
				idx = idx + 1;
			}
			return false;
		};
		var lowerExprFn:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = null;
		var ctxRef:Null<KotlinLowerCtx> = null;
		var lowerStmtFn:IrExpr->TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = function(e:IrExpr):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
			var activeCtx = ctxRef;
			if (activeCtx == null) {
				return SExpr(lowerExprFn(e), e.span);
			}
			return KotlinLowerControlAndDecl.lowerStmt(e, activeCtx);
		};
		var callbacks:KotlinLowerExprCallbacks = {
			lowerExpr: function(e:IrExpr):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
				return lowerExprFn(e);
			},
			lowerType: lowerTypeNullFn,
			ownership: ownership,
			lowerStmt: lowerStmtFn,
			view: view
		};
		lowerExprFn = function(e:IrExpr):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
			return KotlinLowerExpr.lowerExpr(e, callbacks);
		};
		ctxRef = {
			lowerType: lowerTypeFn,
			lowerExpr: lowerExprFn,
			ownership: ownership,
			isSealedEnum: isSealedFn,
			view: view
		};
		return ctxRef;
	}

	public static function modulePath(moduleName:String):String {
		return moduleName.split(".").join("/") + ".kt";
	}
}

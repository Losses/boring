package brbr.targets.ts.lower;

import bir.IrAst.IrExpr;
import bir.IrModule;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsDeclExt;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;
import brbr.targets.ts.ast.TsPrinterDecl;
import brbr.targets.ts.lower.TsLowerControlAndDecl.TsLowerCtx;
import brbr.targets.ts.passes.TsAstPasses;

/**
 * End-to-end TypeScript Target AST pipeline connecting `TsLowerType`,
 * `TsLowerExpr`, and `TsLowerControlAndDecl` through `TsAstPasses` and
 * `TsPrinterDecl.printFile`.
 */
class TsAstPipeline {
	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var files:Array<TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		var modules = view.program.modules;
		var i = 0;
		while (i < modules.length) {
			if (modules[i].name != "__extern__") {
				files.push(lowerModule(modules[i], view, ownership, plan));
			}
			i = i + 1;
		}
		return {
			target: TTTypeScript,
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
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var ctx = buildCtx(view, ownership);
		return TsLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
	}

	public static function optimizeProgram(
		prog:TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>
	):TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		return TsAstPasses.run(prog);
	}

	public static function optimizeFile(
		file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		return TsAstPasses.runFile(file);
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):String {
		var lowered = lowerModule(mod, view, ownership, plan);
		var optimized = optimizeFile(lowered);
		return TsPrinterDecl.printFile(optimized);
	}

	public static function buildCtx(
		view:IrView,
		ownership:SymbolOwnershipTable
	):TsLowerCtx {
		var typeLowerer = new TsLowerType(view, ownership);
		var lowerTypeFn:IrType->TType<TsTyExt> = function(t:IrType):TType<TsTyExt> {
			return typeLowerer.lowerType(t);
		};
		var ctx:TsLowerCtx = null;
		var lowerBlockStmtsFn:IrExpr->Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = function(e:IrExpr):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
			return TsLowerControlAndDecl.lowerBlockStmts(e, ctx);
		};
		var lowerExprFn:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt> = null;
		lowerExprFn = function(e:IrExpr):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
			return TsLowerExpr.lower(e, lowerExprFn, lowerTypeFn, ownership, lowerBlockStmtsFn, view);
		};
		ctx = {
			lowerType: lowerTypeFn,
			lowerExpr: lowerExprFn,
			lowerBlockStmts: lowerBlockStmtsFn,
			ownership: ownership,
			view: view
		};
		return ctx;
	}
}

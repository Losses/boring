package brbr.passes;

import bir.IrModule.IrProgram;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.Pipeline.PipelinePass;

/**
 * Summary statistics from running the ordered common IR pass sequence.
 */
typedef CommonPassStats = {
	enumQueriesExpanded:Int,
	defaultArgsExpanded:Int,
	pipelinesExpanded:Int,
	constantsFolded:Int,
	deadLocalsDropped:Int,
	testsCollected:Int
}

/**
 * Entry point registering and running the ordered common IR passes
 * for `brbr.pipeline.Pipeline`.
 *
 * Ordering:
 *   1. `enum-query`      (`EnumQueryPass.run`)
 *   2. `default-arg`     (`DefaultArgPass.run`)
 *   3. `pipeline-expand` (`PipelineExpandPass.run`)
 *   4. `constant-fold`   (`ConstantFoldPass.run`)
 *   5. `dead-local`      (`DeadLocalPass.run`)
 *   6. `test-collector`  (`TestCollectorPass.run`)
 */
class CommonPasses {
	public static function orderedPasses():Array<PipelinePass> {
		return [
			{
				name: "enum-query",
				run: function(view:IrView, ctx:CompileContext):Void {
					ExprNorm.validateDeclRules(view, ctx);
					EnumQueryPass.run(view, ctx);
				}
			},
			{name: "default-arg", run: DefaultArgPass.run},
			{name: "pipeline-expand", run: PipelineExpandPass.run},
			{name: "result-propagate", run: ResultPropagatePass.run},
			{name: "readonly-array-iter", run: ReadOnlyArrayIterPass.run},
			{name: "constant-fold", run: ConstantFoldPass.run},
			{name: "dead-local", run: DeadLocalPass.run},
			{name: "enum-switch-norm", run: EnumSwitchNormPass.run},
			{name: "tail-return-norm", run: TailReturnNormPass.run},
			{name: "top-level-qual", run: TopLevelQualPass.run},
			{name: "test-collector", run: TestCollectorPass.run}
		];
	}

	/**
	 * Authoritative consumer table for the shared-module trace guard.
	 * Derived directly from `orderedPasses()` so expectations stay in one place.
	 */
	public static function consumerRows():Array<{module:String, targets:Array<String>}> {
		var allTargets = ["dart", "kotlin", "rust", "swift", "ts"];
		var rows:Array<{module:String, targets:Array<String>}> = [];
		var passes = orderedPasses();
		var i = 0;
		while (i < passes.length) {
			rows.push({module: passes[i].name, targets: allTargets.copy()});
			i = i + 1;
		}
		rows.push({module: "anon-struct", targets: ["dart", "kotlin", "rust", "swift"]});
		return rows;
	}

	public static function runAll(program:IrProgram, ctx:CompileContext):CommonPassStats {
		var view = new IrView(program);
		var passes = orderedPasses();
		var i = 0;
		while (i < passes.length) {
			passes[i].run(view, ctx);
			if (ctx.hasFatal || ctx.hasErrors()) {
				break;
			}
			i = i + 1;
		}
		return {
			enumQueriesExpanded: EnumQueryPass.lastPass != null ? EnumQueryPass.lastPass.expandedCount : 0,
			defaultArgsExpanded: DefaultArgPass.lastPass != null ? DefaultArgPass.lastPass.expandedCount : 0,
			pipelinesExpanded: PipelineExpandPass.lastExpandedCount,
			constantsFolded: ConstantFoldPass.lastFoldCount,
			deadLocalsDropped: DeadLocalPass.lastDroppedCount,
			testsCollected: TestCollectorPass.lastCollected.length
		};
	}
}

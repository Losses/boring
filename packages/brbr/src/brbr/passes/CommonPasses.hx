package brbr.passes;

import bir.IrModule.IrProgram;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.Pipeline.PipelinePass;

/**
 * Summary statistics from running the ordered common IR pass sequence.
 */
typedef CommonPassStats = {
	anonStructSynthesized:Int,
	anonStructReplaced:Int,
	enumQueriesExpanded:Int,
	defaultArgsExpanded:Int,
	pipelinesExpanded:Int,
	resultsPropagated:Int,
	readOnlyArrayItersNormalized:Int,
	constantsFolded:Int,
	deadLocalsDropped:Int,
	enumSwitchesNormalized:Int,
	tailReturnsNormalized:Int,
	topLevelQualified:Int,
	testsCollected:Int
}

/**
 * Entry point registering and running the ordered common IR passes
 * for `brbr.pipeline.Pipeline`.
 *
 * Ordering:
 *   1. `anon-struct`         (`AnonStructPass.run`)
 *   2. `enum-query`          (`EnumQueryPass.run`)
 *   3. `default-arg`         (`DefaultArgPass.run`)
 *   4. `pipeline-expand`     (`PipelineExpandPass.run`)
 *   5. `result-propagate`    (`ResultPropagatePass.run`)
 *   6. `readonly-array-iter` (`ReadOnlyArrayIterPass.run`)
 *   7. `constant-fold`       (`ConstantFoldPass.run`)
 *   8. `dead-local`          (`DeadLocalPass.run`)
 *   9. `enum-switch-norm`    (`EnumSwitchNormPass.run`)
 *  10. `tail-return-norm`    (`TailReturnNormPass.run`)
 *  11. `top-level-qual`      (`TopLevelQualPass.run`)
 *  12. `test-collector`      (`TestCollectorPass.run`)
 */
class CommonPasses {
	public static function orderedPasses():Array<PipelinePass> {
		return [
			{name: "anon-struct", run: AnonStructPass.run},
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
			anonStructSynthesized: AnonStructPass.lastSynthesizedCount,
			anonStructReplaced: AnonStructPass.lastReplacedCount,
			enumQueriesExpanded: EnumQueryPass.lastPass != null ? EnumQueryPass.lastPass.expandedCount : 0,
			defaultArgsExpanded: DefaultArgPass.lastPass != null ? DefaultArgPass.lastPass.expandedCount : 0,
			pipelinesExpanded: PipelineExpandPass.lastExpandedCount,
			resultsPropagated: ResultPropagatePass.lastRewrittenCount,
			readOnlyArrayItersNormalized: ReadOnlyArrayIterPass.lastExpandedCount,
			constantsFolded: ConstantFoldPass.lastFoldCount,
			deadLocalsDropped: DeadLocalPass.lastDroppedCount,
			enumSwitchesNormalized: EnumSwitchNormPass.lastNormalizedCount,
			tailReturnsNormalized: TailReturnNormPass.lastWrappedCount,
			topLevelQualified: TopLevelQualPass.lastStrippedCount,
			testsCollected: TestCollectorPass.lastCollected.length
		};
	}
}

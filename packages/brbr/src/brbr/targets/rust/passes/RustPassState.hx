package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

/**
 * Per-invocation state container for Rust AST lowering and optimization passes.
 * Replaces shared `static var` fields so concurrent and repeated compilations
 * remain isolated.
 */
class RustPassState {
	public var threadLocalStatics:Map<String, Bool> = new Map();
	public var threadLocalDirectRcStatics:Map<String, Bool> = new Map();
	public var lazyLockStatics:Map<String, Bool> = new Map();
	public var mutSelfMethods:Map<String, Bool> = new Map();

	public var lastBorrowRewrittenCount:Int = 0;
	public var lastLocalBorrowCount:Int = 0;
	public var lastTraitVecBorrowCount:Int = 0;
	public var lastClosureBorrowRewrittenCount:Int = 0;
	public var lastSharedCellWrappedCount:Int = 0;
	public var lastSharedCapturePromotedCount:Int = 0;
	public var lastSharedLocalPromotedCount:Int = 0;
	public var lastImmutableRcWrappedCount:Int = 0;
	public var lastImmutableRcWrappedNames:Array<String> = [];

	public var canonicalStructTypedefs:Map<String, String> = new Map();
	public var activeBeepFloatRoleMode:Bool = false;

	public function new() {}

	public function reset():Void {
		threadLocalStatics = new Map();
		threadLocalDirectRcStatics = new Map();
		lazyLockStatics = new Map();
		mutSelfMethods = new Map();
		lastBorrowRewrittenCount = 0;
		lastLocalBorrowCount = 0;
		lastTraitVecBorrowCount = 0;
		lastClosureBorrowRewrittenCount = 0;
		lastSharedCellWrappedCount = 0;
		lastSharedCapturePromotedCount = 0;
		lastSharedLocalPromotedCount = 0;
		lastImmutableRcWrappedCount = 0;
		lastImmutableRcWrappedNames = [];
		canonicalStructTypedefs = new Map();
		activeBeepFloatRoleMode = false;
	}
}

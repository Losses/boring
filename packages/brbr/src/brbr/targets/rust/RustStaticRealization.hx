package brbr.targets.rust;

import bir.IrAst.IrSpan;
import brbr.pipeline.CompileContext;

/**
 * The three static/global realizations of the Rust target.
 *
 * A static or global MUST declare exactly one mode, and the emitted Rust
 * item must match that declaration. modeOf classifies a Haxe static from
 * the facts the emitter already computes; verifyItem checks the rendered
 * item text against the declared mode, so an inconsistency fails
 * generation and never reaches the crate.
 *
 * Pure Boring migration of `rustcompiler/RustStaticRealization.hx`
 * using `CompileContext` and optional `IrSpan`.
 */
class RustStaticRealization {
	/**
	 * The policy rule this file implements. The same text is normative in
	 * docs/specs/target-semantic-policy.md (P-1a).
	 */
	public static final POLICY_RULE:String = "Static/global realization MUST declare ImmutableLazy, ThreadAffine, or ThreadSafeShared.
ImmutableLazy uses LazyLock<T> only when T satisfies required Rust auto-traits.
ThreadAffine is !Send and !Sync and cannot be placed in a process-global Sync static; access requires designated owner thread.
ThreadSafeShared uses LazyLock<Arc<Mutex<T>>> or equivalent safe primitive and must not contain Rc/RefCell.
An unconditional unsafe Send/Sync implementation for a wrapper containing Rc/RefCell is forbidden.
Target configuration and test harness must select the same mode; parallel tests are unsupported for ThreadAffine until an owner-thread harness exists.";

	public static function name(mode:StaticRealizationMode):String {
		return switch (mode) {
			case ImmutableLazy: "ImmutableLazy";
			case ThreadAffine: "ThreadAffine";
			case ThreadSafeShared: "ThreadSafeShared";
		};
	}

	/**
	 * The mode of one static from the facts the emitter derived from the
	 * declaration:
	 *
	 * - handleBacked: the rendered Rust type names an Rc<RefCell<..>> slot.
	 * - nonSend: the rendered Rust type names an Rc<dyn ..> or Box<dyn ..>.
	 * - lazyBacked: the initializer cannot be a const expression (LazyLock).
	 * - directArray: a final array of Int literals, emitted as a plain array static.
	 */
	public static function modeOf(handleBacked:Bool, nonSend:Bool, lazyBacked:Bool, directArray:Bool):StaticRealizationMode {
		if (handleBacked || nonSend) {
			return ThreadAffine;
		}
		if (lazyBacked || directArray) {
			return ImmutableLazy;
		}
		return ThreadSafeShared;
	}

	/**
	 * Classifies a `@host` class binding for static realization:
	 * - pure read-only with Sendable fields maps to `ImmutableLazy` (Send + Sync).
	 * - mutable or non-Sendable host classes map to `ThreadAffine` (`Rc<RefCell<T>>`, !Send + !Sync).
	 */
	public static function classifyHostClass(pureReadOnly:Bool, allFieldsSendable:Bool, lazyBacked:Bool = true, directArray:Bool = false):StaticRealizationMode {
		if (!pureReadOnly || !allFieldsSendable) {
			return ThreadAffine;
		}
		return ImmutableLazy;
	}

	/**
	 * Checks the test harness configuration (`-D rust-test-threads`).
	 * Accepts only `serial` (default) and `parallel`.
	 * Rejects `parallel` when a ThreadAffine static is present.
	 */
	public static function checkHarness(mode:StaticRealizationMode, label:String, ctx:CompileContext, ?span:IrSpan):Void {
		var setting = ctx.definedValue("rust-test-threads");
		if (setting != null && setting != "serial" && setting != "parallel") {
			ctx.error("-D rust-test-threads names the test harness and must be serial or parallel, got \"" + setting + "\".", span);
			return;
		}
		if (mode != ThreadAffine || setting == null || setting == "serial") {
			return;
		}
		ctx.error(
			"static "
			+ label
			+ " is ThreadAffine; -D rust-test-threads=parallel is unsupported because the owner-thread slot of a ThreadAffine static belongs to one thread. Run the serial harness (-D rust-test-threads=serial, the default).",
			span
		);
	}

	/**
	 * Verifies that the rendered Rust item matches the declared realization mode:
	 * - ImmutableLazy carries no interior mutability and no lock.
	 * - ThreadAffine is a thread_local slot over Rc/RefCell and never LazyLock or Mutex.
	 * - ThreadSafeShared carries a Mutex and never Rc or RefCell.
	 */
	public static function verifyItem(mode:StaticRealizationMode, item:String, label:String, ctx:CompileContext, ?span:IrSpan, transitiveHandle:Bool = false):Bool {
		var hasRc = item.indexOf("Rc<") >= 0;
		var hasRefCell = item.indexOf("RefCell<") >= 0;
		var hasMutex = item.indexOf("Mutex<") >= 0;
		var hasLazyLock = item.indexOf("LazyLock<") >= 0;
		var hasThreadLocal = item.indexOf("thread_local!") >= 0;
		switch (mode) {
			case ImmutableLazy:
				if (hasMutex || hasRefCell || hasThreadLocal) {
					ctx.error("static " + label + " declares ImmutableLazy but its Rust item carries interior mutability or a lock: " + item, span);
					return false;
				}
			case ThreadAffine:
				if (!hasThreadLocal || (!transitiveHandle && !(hasRc || hasRefCell))) {
					ctx.error("static " + label + " declares ThreadAffine but its Rust item is not a thread_local slot over Rc/RefCell: " + item, span);
					return false;
				}
				if (hasMutex || hasLazyLock) {
					ctx.error("static " + label + " declares ThreadAffine but its Rust item places the value in a process-global slot: " + item, span);
					return false;
				}
			case ThreadSafeShared:
				if (!hasMutex) {
					ctx.error("static " + label + " declares ThreadSafeShared but its Rust item carries no Mutex: " + item, span);
					return false;
				}
				if (hasRc || hasRefCell) {
					ctx.error("static " + label + " declares ThreadSafeShared but its Rust item contains Rc/RefCell: " + item, span);
					return false;
				}
		}
		return true;
	}
}

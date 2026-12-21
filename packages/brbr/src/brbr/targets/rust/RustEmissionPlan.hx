package brbr.targets.rust;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrField;
import bir.IrAst.IrSpan;
import bir.IrModule.IrSymtab;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;

/**
 * Pre-computed emission plan for the Rust target.
 *
 * Pure Boring migration of `rustcompiler/RustEmissionPlan.hx`
 * using typed `Array<String>` sets, `bir.IrAst`, `bir.IrModule.IrSymtab`,
 * and `CompileContext`.
 */
class RustEmissionPlan {
	/**
	 * Synthetic-impl modules that are referenced from emitted bodies.
	 */
	public final referencedImplModules:Array<String>;

	/**
	 * Private static functions that have a reference recorded by
	 * scanStaticReferences. Key: "module.fieldName".
	 */
	public final fieldEmit:Array<String>;

	public function new() {
		this.referencedImplModules = [];
		this.fieldEmit = [];
	}

	public function addReferencedImplModule(module:String):Void {
		if (referencedImplModules.indexOf(module) < 0) {
			referencedImplModules.push(module);
		}
	}

	public function addFieldEmit(key:String):Void {
		if (fieldEmit.indexOf(key) < 0) {
			fieldEmit.push(key);
		}
	}

	public function isImplModuleReferenced(module:String):Bool {
		return referencedImplModules.indexOf(module) >= 0;
	}

	/**
	 * Returns true when a static field emits.
	 * Instance members, public statics, @:test statics, and exception-subclass
	 * statics always emit. Private statics emit only when fieldEmit records a
	 * reference found by scanStaticReferences.
	 */
	public function shouldEmitStaticField(
		cls:IrClassDecl,
		field:IrField,
		isStatic:Bool,
		symtab:IrSymtab
	):Bool {
		if (!isStatic) {
			return true;
		}
		if (field.isPublic || IrView.hasMeta(field.meta, ":test")) {
			return true;
		}
		if (PolicyQueries.exceptionDepth(cls, symtab) > 0) {
			return true;
		}
		return fieldEmit.indexOf(cls.fullName + "." + field.name) >= 0;
	}

	/**
	 * Asserts that every render-time write to state.referencedImpls was
	 * already predicted by the body-walk that populated referencedImplModules.
	 */
	public function assertReferencedImplsSuperset(
		renderTime:Array<String>,
		ctx:CompileContext,
		?span:IrSpan
	):Void {
		for (module in renderTime) {
			if (referencedImplModules.indexOf(module) < 0) {
				ctx.error(
					"synthetic impl module '"
					+ module
					+ "' was referenced at render time but not predicted"
					+ " by the emission plan; the pre-scan root-set walk"
					+ " missed a reference",
					span
				);
			}
		}
	}
}

package brbr.targets.kotlin;

import bir.IrAst.IrClassDecl;
import brbr.ir.IrView;

/**
 * Static member target referenced by a parameter default expression.
 */
typedef DefaultStaticTarget = {
	modulePath:String,
	className:String,
	methodName:String
}

/**
 * Static members a parameter default inlines at call sites. A coalescing
 * default such as `?? PrivateHelper.make()` is materialized in the
 * caller's class, including call sites in other modules, so the private
 * static must widen to Kotlin `internal` (module) visibility. Keyed by
 * the member's full path: `module + "." + class + "." + member`.
 *
 * Instance-based pure Boring migration of KotlinAccessGrants:
 * zero mutable static globals, typed Array storage, pure BIR inputs.
 */
class KotlinAccessGrants {
	final widened:Array<String>;

	public function new() {
		this.widened = [];
	}

	public function reset():Void {
		while (widened.length > 0) {
			widened.pop();
		}
	}

	public function widen(key:String):Void {
		if (widened.indexOf(key) < 0) {
			widened.push(key);
		}
	}

	public function isWidenedKey(key:String):Bool {
		return widened.indexOf(key) >= 0;
	}

	public function isWidened(cls:IrClassDecl, fieldName:String):Bool {
		var mod = moduleOf(cls);
		if (widened.indexOf(cls.fullName + "." + fieldName) >= 0) {
			return true;
		}
		return widened.indexOf(mod + "." + cls.name + "." + fieldName) >= 0;
	}

	/**
	 * Pre-emission scan: widens every private static target referenced by a
	 * parameter default before the first declaration renders, so widening
	 * never depends on class emission order.
	 */
	public function collect(view:IrView, targets:Array<DefaultStaticTarget>):Void {
		var i = 0;
		while (i < targets.length) {
			var t = targets[i];
			if (isPrivateStatic(view, t.modulePath, t.className, t.methodName)) {
				widen(t.modulePath + "." + t.className + "." + t.methodName);
			}
			i = i + 1;
		}
	}

	static function isPrivateStatic(view:IrView, modulePath:String, className:String, methodName:String):Bool {
		var fullName = modulePath == "" ? className : modulePath + "." + className;
		var cls = view.getClass(fullName);
		if (cls == null) {
			return false;
		}
		var i = 0;
		while (i < cls.statics.length) {
			var f = cls.statics[i];
			if (f.name == methodName) {
				return !f.isPublic && !IrView.hasMeta(f.meta, ":allow");
			}
			i = i + 1;
		}
		return false;
	}

	static function moduleOf(cls:IrClassDecl):String {
		var dot = cls.fullName.lastIndexOf(".");
		return dot < 0 ? cls.fullName : cls.fullName.substr(0, dot);
	}
}

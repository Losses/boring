package brbr.targets.swift;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrField;
import bir.IrAst.IrTypeDecl;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;

/**
 * Registry of class level @:access(Target) grants seen during emission.
 * A grant lets the annotated class read the target's private members;
 * the target class widens granted private members to Swift public (or
 * fileprivate when the signature mentions a module-private type) so
 * cross-class and cross-module reads compile.
 *
 * Pure Boring migration of `legacy Swift compiler/AccessGrants.hx`:
 * instance-based registry backed by a plain Array (no mutable static state,
 * no generic map APIs, no macro APIs).
 */
class AccessGrants {
	final granted:Array<String>;

	public function new() {
		this.granted = [];
	}

	public function reset():Void {
		while (granted.length > 0) {
			granted.pop();
		}
	}

	public function allow(target:String):Void {
		if (granted.indexOf(target) < 0) {
			granted.push(target);
		}
	}

	public function has(target:String):Bool {
		return granted.indexOf(target) >= 0;
	}

	/** Widened so a granted member may name it in its signature. */
	public static function mentionsPrivateType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		var found = false;
		function note(u:IrType):Void {
			if (found) {
				return;
			}
			switch (IrQueries.follow(u, symtab)) {
				case TNull(inner):
					note(inner);
				case TClass(fullName, params) | TInterface(fullName, params):
					var cls = symtab.findClass(fullName);
					if (cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.PRIVATE)) {
						found = true;
						return;
					}
					var i = 0;
					while (i < params.length) {
						note(params[i]);
						i = i + 1;
					}
				case TEnum(_, params):
					var i = 0;
					while (i < params.length) {
						note(params[i]);
						i = i + 1;
					}
				case TAbstract(_, params, _):
					var i = 0;
					while (i < params.length) {
						note(params[i]);
						i = i + 1;
					}
				case TFn(args, ret):
					var i = 0;
					while (i < args.length) {
						note(args[i].ty);
						i = i + 1;
					}
					note(ret);
				case TAnon(_, fields):
					var i = 0;
					while (i < fields.length) {
						note(fields[i].ty);
						i = i + 1;
					}
				case _:
			}
		}
		note(t);
		return found;
	}

	/**
	 * Pre-emission scan over all modules in `view.program`: records every
	 * class `@:access(Target)` grant before the first declaration
	 * renders, so grant order never depends on class emission order.
	 */
	public function collect(view:IrView):Void {
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				var decl:IrTypeDecl = mod.decls[di];
				switch (decl) {
					case IDClass(cls) | IDInterface(cls):
						collectFromClass(cls, view);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	function collectFromClass(cls:IrClassDecl, view:IrView):Void {
		var i = 0;
		while (i < cls.meta.length) {
			var entry = cls.meta[i];
			if (entry.name == ":access" && entry.params.length > 0) {
				var raw = StringTools.trim(entry.params[0]);
				if (raw.length > 0) {
					var target = resolveGrantTarget(raw, view);
					if (target != null) {
						allow(target);
					}
				}
			}
			i = i + 1;
		}
	}

	public function allowDefaultStaticTarget(modulePath:String, className:String, methodName:String, view:IrView):Void {
		var fullName = modulePath == "" ? className : modulePath + "." + className;
		var cls = view.getClass(fullName);
		if (cls == null) {
			cls = view.getClass(className);
		}
		if (cls == null) {
			return;
		}
		if (isPrivateStatic(cls, methodName)) {
			allow(cls.fullName);
		}
	}

	static function isPrivateStatic(cls:IrClassDecl, methodName:String):Bool {
		var i = 0;
		while (i < cls.statics.length) {
			var f:IrField = cls.statics[i];
			if (f.name == methodName) {
				return !f.isPublic && !IrView.hasMeta(f.meta, ":allow");
			}
			i = i + 1;
		}
		return false;
	}

	static function resolveGrantTarget(path:String, view:IrView):Null<String> {
		var cls = view.getClass(path);
		if (cls != null) {
			return cls.fullName;
		}
		var entry = view.getType(path);
		if (entry != null) {
			var resolved = view.getClass(entry.fullName);
			if (resolved != null) {
				return resolved.fullName;
			}
		}
		return null;
	}
}

package brbr.targets.swift;

import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrTypedefDecl;
import bir.IrQueries;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.FloatPrecision;

typedef SwiftTestTypeEntry = {
	tag:String,
	type:IrType
}

/**
 * Registry of the composite types Test.equals reaches
 * (docs/specs/features/19-test-entry.md). Scalar arguments route to
 * TestCore directly; every other argument type registers here, and the
 * output stage generates the canonical formatter and the assertion
 * function for it.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftTestTypes.hx`:
 * instance-based registry backed by typed Arrays (no mutable static globals,
 * no generic map APIs, no macro APIs).
 */
class SwiftTestTypes {
	/** Tag to the IR type it names, in first-encounter order. */
	public final registered:Array<SwiftTestTypeEntry>;
	final known:Array<String>;

	public function new() {
		this.registered = [];
		this.known = [];
	}

	public function reset():Void {
		while (registered.length > 0) registered.pop();
		while (known.length > 0) known.pop();
	}

	/**
	 * The generated-name tag of a test value type. Tags spell out the
	 * Swift shape (Int32, OptInt32, Int32Array) so the generated function
	 * names read without decoding.
	 */
	public function tagOf(t:IrType, view:IrView, ctx:CompileContext):String {
		return switch (t) {
			case TInt(_): "Int32";
			case TFloat(_): FloatPrecision.isF32(ctx) ? "Float" : "Double";
			case TBool: "Bool";
			case TString: "String";
			case TNull(inner): "Opt" + tagOf(inner, view, ctx);
			case TAbstract(fullName, params, _):
				switch (fullName) {
					case "Int", "StdTypes.Int": "Int32";
					case "Float", "StdTypes.Float": FloatPrecision.isF32(ctx) ? "Float" : "Double";
					case "Bool", "StdTypes.Bool": "Bool";
					case "Null", "StdTypes.Null" if (params.length == 1): "Opt" + tagOf(params[0], view, ctx);
					case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1): tagOf(params[0], view, ctx) + "Array";
					case _: fail(t, ctx);
				}
			case TClass(fullName, params):
				switch (fullName) {
					case "String": "String";
					case "haxe.io.Bytes", "Bytes": "Bytes";
					case "Array" if (params.length == 1): tagOf(params[0], view, ctx) + "Array";
					case _: fail(t, ctx);
				}
			case TTypedef(_, fullName, _, _):
				shortNameOf(fullName);
			case TAnon(_, fields):
				var def = findStructTypedefByFields(fields, view);
				if (def == null) {
					ctx.error("test assertion record literal must match a named structure typedef");
					return "";
				}
				def.name;
			case TEnum(fullName, _):
				shortNameOf(fullName);
			case _:
				fail(t, ctx);
		};
	}

	/**
	 * Whether a Test.equals argument routes to a TestCore scalar
	 * assertion without registration.
	 */
	public static function isScalarRoute(t:IrType):Bool {
		return switch (t) {
			case TInt(_) | TFloat(_) | TBool | TString: true;
			case TAbstract(fullName, _, _):
				fullName == "Int" || fullName == "StdTypes.Int"
				|| fullName == "Float" || fullName == "StdTypes.Float"
				|| fullName == "Bool" || fullName == "StdTypes.Bool";
			case TClass(fullName, _):
				fullName == "String";
			case _:
				false;
		};
	}

	/**
	 * Registers a type and every type nested inside it, marking before
	 * recursing so a recursive structure terminates.
	 */
	public function register(t:IrType, view:IrView, ctx:CompileContext):String {
		registerInto(t, view, ctx);
		return tagOf(t, view, ctx);
	}

	function registerInto(t:IrType, view:IrView, ctx:CompileContext):Void {
		var tag = tagOf(t, view, ctx);
		if (tag == "" || known.indexOf(tag) >= 0) {
			return;
		}
		known.push(tag);
		registered.push({tag: tag, type: t});
		switch (t) {
			case TNull(inner):
				registerInto(inner, view, ctx);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				registerInto(params[0], view, ctx);
			case TAbstract(fullName, params, _) if ((fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1):
				registerInto(params[0], view, ctx);
			case TClass(fullName, params) if (fullName == "Array" && params.length == 1):
				registerInto(params[0], view, ctx);
			case TTypedef(_, fullName, _, _):
				var def = view.getTypedef(fullName);
				if (def != null) {
					registerStructFields(def, view, ctx);
				}
			case TAnon(_, fields):
				var def = findStructTypedefByFields(fields, view);
				if (def != null) {
					registerStructFields(def, view, ctx);
				}
			case TEnum(fullName, _):
				var en = view.getEnum(fullName);
				if (en != null) {
					var ci = 0;
					while (ci < en.ctors.length) {
						var ctor:IrEnumCtor = en.ctors[ci];
						var ai = 0;
						while (ai < ctor.args.length) {
							registerInto(ctor.args[ai].ty, view, ctx);
							ai = ai + 1;
						}
						ci = ci + 1;
					}
				}
			case _:
		}
	}

	function registerStructFields(def:IrTypedefDecl, view:IrView, ctx:CompileContext):Void {
		switch (IrQueries.follow(def.target, view.symtab)) {
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					registerInto(fields[i].ty, view, ctx);
					i = i + 1;
				}
			case _:
		}
	}

	public static function findStructTypedefByFields(fields:Array<IrAnonField>, view:IrView):Null<IrTypedefDecl> {
		var sig = anonSignature(fields);
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDTypedef(def):
						switch (IrQueries.follow(def.target, view.symtab)) {
							case TAnon(_, defFields):
								if (anonSignature(defFields) == sig) {
									return def;
								}
							case _:
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return null;
	}

	public static function anonSignature(fields:Array<IrAnonField>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			parts.push(fields[i].name + ":" + IrTypeUtil.formatCanonical(fields[i].ty));
			i = i + 1;
		}
		sortStrings(parts);
		return parts.join(";");
	}

	static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}

	static function fail(t:IrType, ctx:CompileContext):String {
		ctx.error("test assertion type has no Swift lowering in the subset: " + IrTypeUtil.formatCanonical(t));
		return "";
	}

	static function sortStrings(items:Array<String>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b] > cur) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}
}

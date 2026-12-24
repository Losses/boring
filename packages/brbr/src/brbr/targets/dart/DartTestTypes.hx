package brbr.targets.dart;

import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrQueries;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.targets.dart.lower.DartLowerType;

typedef DartTestTypeEntry = {
	tag:String,
	ty:IrType
}

typedef DartTestStructLookupFn = Array<IrAnonField>->Null<{module:String, name:String}>;

/**
 * Instance-based registry of the composite types Test.equals reaches
 * (docs/specs/features/19-testing.md). Scalar arguments route to TestCore
 * directly; every other argument type registers here, and DartTestHelper
 * generates the canonical formatter, deep equality, and assertion function
 * for it.
 */
class DartTestTypes {
	/** Tag to the IR type it names, in first-encounter order. */
	public final registered:Array<DartTestTypeEntry>;

	final knownTags:Array<String>;
	final view:IrView;
	final ctx:CompileContext;
	var structLookup:Null<DartTestStructLookupFn>;

	public function new(view:IrView, ctx:CompileContext, ?structLookup:DartTestStructLookupFn) {
		this.view = view;
		this.ctx = ctx;
		this.structLookup = structLookup;
		this.registered = [];
		this.knownTags = [];
	}

	public function setStructLookup(fn:DartTestStructLookupFn):Void {
		this.structLookup = fn;
	}

	public function reset():Void {
		while (registered.length > 0) {
			registered.pop();
		}
		while (knownTags.length > 0) {
			knownTags.pop();
		}
	}

	/**
	 * The generated-name tag of a test value type. Typedefs and the
	 * special abstracts keep their identity without unwrapping named
	 * records to anonymous shapes.
	 */
	public function tagOf(t:IrType):String {
		return switch (t) {
			case TInt(_):
				"Int";
			case TFloat(_):
				"Double";
			case TBool:
				"Bool";
			case TString:
				"String";
			case TNull(inner):
				"Opt" + tagOf(inner);
			case TAbstract(fullName, params, _):
				switch (fullName) {
					case "Int", "StdTypes.Int": "Int";
					case "Float", "StdTypes.Float": "Double";
					case "Bool", "StdTypes.Bool": "Bool";
					case "Null", "StdTypes.Null" if (params.length == 1): "Opt" + tagOf(params[0]);
					case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1): tagOf(params[0]) + "Array";
					case _: fail(t);
				}
			case TClass(fullName, params):
				switch (fullName) {
					case "String": "String";
					case "haxe.io.Bytes": "Bytes";
					case "Array" if (params.length == 1): tagOf(params[0]) + "Array";
					case _: fail(t);
				}
			case TTypedef(_, fullName, _, _):
				if (fullName == "haxe.io.Bytes") {
					"Bytes";
				} else {
					DartLowerType.shortNameOf(fullName);
				}
			case TAnon(_, fields):
				if (structLookup != null) {
					var resolved = structLookup(fields);
					if (resolved != null) {
						return resolved.name;
					}
				}
				ctx.error("test assertion record literal must match a named structure typedef");
				"";
			case TEnum(fullName, _):
				DartLowerType.shortNameOf(fullName);
			case TTypeRef(target):
				tagOf(target);
			case _:
				fail(t);
		};
	}

	/**
	 * Whether a Test.equals argument routes to a TestCore scalar
	 * assertion without registration.
	 */
	public function isScalarRoute(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TInt(_), TFloat(_), TBool, TString:
				true;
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
	public function register(t:IrType):String {
		registerInto(t);
		return tagOf(t);
	}

	function registerInto(t:IrType):Void {
		var tag = tagOf(t);
		if (tag == "" || knownTags.indexOf(tag) >= 0) {
			return;
		}
		knownTags.push(tag);
		registered.push({tag: tag, ty: t});
		switch (t) {
			case TNull(inner):
				registerInto(inner);
			case TAbstract(fullName, params, _) if (params.length == 1):
				if (fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") {
					registerInto(params[0]);
				}
			case TClass(fullName, params) if (fullName == "Array" && params.length == 1):
				registerInto(params[0]);
			case TTypedef(_, fullName, _, _):
				var def = view.getTypedef(fullName);
				if (def != null) {
					registerStructFields(def);
				}
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					registerInto(fields[i].ty);
					i = i + 1;
				}
			case TEnum(fullName, _):
				var en = view.getEnum(fullName);
				if (en != null) {
					registerEnumCtors(en);
				}
			case TTypeRef(target):
				registerInto(target);
			case _:
		}
	}

	function registerStructFields(def:IrTypedefDecl):Void {
		switch (def.target) {
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					registerInto(fields[i].ty);
					i = i + 1;
				}
			case TTypedef(_, innerFull, _, _):
				var inner = view.getTypedef(innerFull);
				if (inner != null) {
					registerStructFields(inner);
				}
			case _:
		}
	}

	function registerEnumCtors(en:IrEnumDecl):Void {
		var i = 0;
		while (i < en.ctors.length) {
			var ctor = en.ctors[i];
			var j = 0;
			while (j < ctor.args.length) {
				registerInto(ctor.args[j].ty);
				j = j + 1;
			}
			i = i + 1;
		}
	}

	function fail(t:IrType):String {
		ctx.error("test assertion type has no Dart lowering in the subset: " + IrTypeUtil.formatCanonical(t));
		return "";
	}
}

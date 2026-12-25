package typer;

import std.StringBuf;

/**
 * Semantic representation role derived from Boring metadata and declaration shape.
 */
enum ReprRole {
	RRPlainClass;
	RRDataClass;
	RRValueType;
	RRInterface;
	RREnum;
	RRAbstract;
	RRSharedHandle;
	RRSealed;
	RRExtension;
	RRTopLevel;
}

/**
 * Floating-point semantic role carried into TypedAst and .bir META/BODY.
 */
enum FloatRole {
	FRNone;
	FRValue;
	FRAccumulator;
	FRBits;
	FRWire;
	FRNumericHelper;
	FRIntToFloat;
}

/**
 * Typed capability flags bitmask matching .bir META specification.
 */
class CapFlags {
	public static final NONE:Int = 0x0000;
	public static final CAP_EXTERN:Int = 0x0001;
	public static final CAP_PURE_HOST:Int = 0x0002;
	public static final CAP_WRITES:Int = 0x0004;
	public static final CAP_SENDABLE:Int = 0x0008;
	public static final CAP_SEALED:Int = 0x0010;
}

/**
 * Union-Find monomorphic type variable for O(alpha(N)) unification
 * with path compression.
 */
class MonoVar {
	public static var probeDepth:Int = 0;
	static var trail:Array<{mv:MonoVar, isParent:Bool, prevParent:Null<MonoVar>, prevBinding:Null<Ty>}> = [];

	public static function beginProbe():Int {
		probeDepth = probeDepth + 1;
		return trail.length;
	}

	public static function rollbackProbe(mark:Int):Void {
		while (trail.length > mark) {
			var e = trail.pop();
			if (e != null) {
				if (e.isParent) {
					e.mv.parent = e.prevParent;
				} else {
					e.mv.binding = e.prevBinding;
				}
			}
		}
		if (probeDepth > 0) {
			probeDepth = probeDepth - 1;
		}
	}

	public static function commitProbe(mark:Int):Void {
		if (probeDepth > 0) {
			probeDepth = probeDepth - 1;
		}
		if (probeDepth == 0) {
			trail.resize(0);
		}
	}

	public final id:Int;
	public var parent:Null<MonoVar>;
	public var binding:Null<Ty>;

	public function new(id:Int) {
		this.id = id;
		this.parent = null;
		this.binding = null;
	}

	/**
	 * Finds the canonical root MonoVar using path compression.
	 */
	public function find():MonoVar {
		var root = this;
		while (root.parent != null) {
			root = root.parent;
		}
		if (probeDepth == 0) {
			var curr = this;
			while (curr.parent != null && curr.parent != root) {
				var next = curr.parent;
				curr.parent = root;
				curr = next;
			}
		}
		return root;
	}

	/**
	 * Binds this monovar's root to a concrete or compound type.
	 */
	public function bind(ty:Ty):Void {
		var root = find();
		if (probeDepth > 0) {
			trail.push({mv: root, isParent: false, prevParent: null, prevBinding: root.binding});
		}
		root.binding = ty;
	}

	/**
	 * Unions two unbound monovars so both resolve to the same root.
	 */
	public function unionWith(other:MonoVar):Void {
		var r1 = find();
		var r2 = other.find();
		if (r1.id != r2.id) {
			if (probeDepth > 0) {
				trail.push({mv: r2, isParent: true, prevParent: r2.parent, prevBinding: null});
			}
			r2.parent = r1;
		}
	}
}

typedef TypeParamInfo = {
	name:String,
	ownerId:Int,
	constraints:Array<Ty>
}

typedef AnonField = {
	name:String,
	ty:Ty,
	isOptional:Bool,
	isFinal:Bool
}

typedef FnArg = {
	name:String,
	ty:Ty,
	isOptional:Bool
}

/**
 * Semantic type system for boring-typer.
 */
enum Ty {
	TyVoid;
	TyBool;
	TyInt;
	TyFloat;
	TyString;
	TyNull(inner:Ty);
	TyClass(fullName:String, params:Array<Ty>);
	TyInterface(fullName:String, params:Array<Ty>);
	TyEnum(fullName:String, params:Array<Ty>);
	TyAbstract(fullName:String, params:Array<Ty>, underlying:Ty);
	TyTypedef(fullName:String, params:Array<Ty>, target:Ty);
	TyAnon(fields:Array<AnonField>);
	TyFn(args:Array<FnArg>, ret:Ty);
	TyParam(info:TypeParamInfo);
	TyMono(mv:MonoVar);
	TyDynamic(inner:Null<Ty>);
	TyTypeRef(target:Ty);
	TyError;
}

class TyUtil {
	/**
	 * Follows bound MonoVar chains and returns the resolved type.
	 */
	static function resolveMonoStep(mv:MonoVar, outDone:Array<Bool>):Ty {
		var root = mv.find();
		if (root.binding != null) {
			return root.binding;
		}
		outDone[0] = true;
		return TyMono(root);
	}

	public static function followMono(ty:Ty):Ty {
		var curr = ty;
		var done = [false];
		while (!done[0]) {
			var next = curr;
			switch (curr) {
				case TyMono(mv):
					next = resolveMonoStep(mv, done);
				case TyVoid, TyBool, TyInt, TyFloat, TyString,
					TyNull(_), TyClass(_, _), TyInterface(_, _),
					TyEnum(_, _), TyAbstract(_, _, _), TyTypedef(_, _, _),
					TyAnon(_), TyFn(_, _), TyParam(_), TyDynamic(_),
					TyTypeRef(_), TyError:
					done[0] = true;
			}
			curr = next;
		}
		return curr;
	}

	/**
	 * Follows MonoVar bindings and typedef aliases.
	 */
	public static function follow(ty:Ty):Ty {
		var curr = followMono(ty);
		var done = false;
		while (!done) {
			var next = curr;
			switch (curr) {
				case TyTypedef(_, _, target):
					next = followMono(target);
				case TyVoid, TyBool, TyInt, TyFloat, TyString,
					TyNull(_), TyClass(_, _), TyInterface(_, _),
					TyEnum(_, _), TyAbstract(_, _, _), TyAnon(_),
					TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
					TyTypeRef(_), TyError:
					done = true;
			}
			curr = next;
		}
		return curr;
	}

	/**
	 * Follows MonoVar bindings, typedef aliases, and abstracts to their underlying type.
	 */
	public static function followWithAbstracts(ty:Ty):Ty {
		var curr = follow(ty);
		var done = false;
		while (!done) {
			var next = curr;
			switch (curr) {
				case TyAbstract(_, _, underlying):
					next = follow(underlying);
				case TyVoid, TyBool, TyInt, TyFloat, TyString,
					TyNull(_), TyClass(_, _), TyInterface(_, _),
					TyEnum(_, _), TyTypedef(_, _, _), TyAnon(_),
					TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
					TyTypeRef(_), TyError:
					done = true;
			}
			curr = next;
		}
		return curr;
	}

	/**
	 * Formats a type canonically matching oracle/SCHEMA.md rules for CanonDump parity.
	 */
	public static function formatCanonical(ty:Ty):String {
		var seen:Array<Array<AnonField>> = [];
		return formatCanonicalAt(ty, seen, 0);
	}

	static function formatCanonicalAt(ty:Ty, seen:Array<Array<AnonField>>, depth:Int):String {
		if (depth > 16) {
			return "...";
		}
		var resolved = followMono(ty);
		var res = "<error>";
		switch (resolved) {
			case TyVoid:
				res = "Void";
			case TyBool:
				res = "Bool";
			case TyInt:
				res = "Int";
			case TyFloat:
				res = "Float";
			case TyString:
				res = "String";
			case TyNull(inner):
				res = formatNull(inner, seen, depth + 1);
			case TyClass(fullName, params):
				res = formatNamed(fullName, params, seen, depth + 1);
			case TyInterface(fullName, params):
				res = formatNamed(fullName, params, seen, depth + 1);
			case TyEnum(fullName, params):
				res = formatNamed(fullName, params, seen, depth + 1);
			case TyAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					res = formatNull(params[0], seen, depth + 1);
				} else {
					res = formatNamed(fullName, params, seen, depth + 1);
				}
			case TyTypedef(fullName, params, _):
				if (fullName == "StdTypes.Null" && params.length == 1) {
					res = formatNull(params[0], seen, depth + 1);
				} else {
					res = formatNamed(fullName, params, seen, depth + 1);
				}
			case TyAnon(fields):
				if (containsAnon(seen, fields)) {
					res = "{...}";
				} else if (fields.length == 0) {
					res = "{}";
				} else {
					res = formatAnonCanonical(fields, seen, depth);
				}
			case TyFn(args, ret):
				res = formatFnCanonical(args, ret, seen, depth);
			case TyParam(info):
				res = info.name;
			case TyMono(_):
				res = "Unknown";
			case TyDynamic(inner):
				if (inner == null) {
					res = "Dynamic";
				} else {
					res = "Dynamic<" + formatCanonicalAt(inner, seen, depth + 1) + ">";
				}
			case TyTypeRef(target):
				res = "Class<" + formatCanonicalAt(target, seen, depth + 1) + ">";
			case TyError:
				res = "<error>";
		}
		return res;
	}

	static function formatNull(inner:Ty, seen:Array<Array<AnonField>>, depth:Int):String {
		var formatted = formatCanonicalAt(inner, seen, depth);
		if (formatted.length >= 6 && formatted.substr(0, 5) == "Null<" && formatted.substr(formatted.length - 1, 1) == ">") {
			return formatted;
		}
		return "Null<" + formatted + ">";
	}

	static function formatNamed(fullName:String, params:Array<Ty>, seen:Array<Array<AnonField>>, depth:Int):String {
		if (params.length == 0) {
			return fullName;
		}
		var buf = new StringBuf();
		buf.add(fullName);
		buf.add("<");
		var i = 0;
		while (i < params.length) {
			if (i > 0) {
				buf.add(", ");
			}
			buf.add(formatCanonicalAt(params[i], seen, depth));
			i = i + 1;
		}
		buf.add(">");
		return buf.toString();
	}

	static function containsAnon(seen:Array<Array<AnonField>>, target:Array<AnonField>):Bool {
		var i = 0;
		while (i < seen.length) {
			if (seen[i] == target) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function sortAnonFields(fields:Array<AnonField>):Array<AnonField> {
		var out:Array<AnonField> = [];
		var i = 0;
		while (i < fields.length) {
			out.push(fields[i]);
			i = i + 1;
		}
		var a = 1;
		while (a < out.length) {
			var cur = out[a];
			var b = a - 1;
			while (b >= 0 && out[b].name > cur.name) {
				out[b + 1] = out[b];
				b = b - 1;
			}
			out[b + 1] = cur;
			a = a + 1;
		}
		return out;
	}

	/**
	 * Performs an occurs check to prevent infinite recursive mono bindings.
	 */
	public static function occursIn(mv:MonoVar, ty:Ty):Bool {
		var targetId = mv.find().id;
		return occursHelper(targetId, followMono(ty));
	}

	static function occursHelper(targetId:Int, ty:Ty):Bool {
		var res = false;
		switch (ty) {
			case TyMono(other):
				res = other.find().id == targetId;
			case TyNull(inner):
				res = occursHelper(targetId, followMono(inner));
			case TyClass(_, params):
				res = occursInArray(targetId, params);
			case TyInterface(_, params):
				res = occursInArray(targetId, params);
			case TyEnum(_, params):
				res = occursInArray(targetId, params);
			case TyAbstract(_, params, underlying):
				res = occursInArray(targetId, params) || occursHelper(targetId, followMono(underlying));
			case TyTypedef(_, params, target):
				res = occursInArray(targetId, params) || occursHelper(targetId, followMono(target));
			case TyAnon(fields):
				res = occursInAnonFields(targetId, fields);
			case TyFn(args, ret):
				res = occursInFnArgs(targetId, args) || occursHelper(targetId, followMono(ret));
			case TyDynamic(inner):
				if (inner == null) {
					res = false;
				} else {
					res = occursHelper(targetId, followMono(inner));
				}
			case TyTypeRef(target):
				res = occursHelper(targetId, followMono(target));
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyParam(_), TyError:
				res = false;
		}
		return res;
	}

	static function formatAnonCanonical(fields:Array<AnonField>, seen:Array<Array<AnonField>>, depth:Int):String {
		seen.push(fields);
		var sorted = sortAnonFields(fields);
		var buf = new StringBuf();
		buf.add("{ ");
		var i = 0;
		while (i < sorted.length) {
			if (i > 0) {
				buf.add(", ");
			}
			var f = sorted[i];
			if (f.isFinal) {
				buf.add("final ");
			}
			buf.add(f.name);
			buf.add(": ");
			buf.add(formatCanonicalAt(f.ty, seen, depth + 1));
			i = i + 1;
		}
		buf.add(" }");
		seen.pop();
		return buf.toString();
	}

	static function formatFnCanonical(args:Array<FnArg>, ret:Ty, seen:Array<Array<AnonField>>, depth:Int):String {
		var buf = new StringBuf();
		buf.add("(");
		var i = 0;
		while (i < args.length) {
			if (i > 0) {
				buf.add(", ");
			}
			var arg = args[i];
			if (arg.isOptional) {
				buf.add("?");
			}
			buf.add(formatCanonicalAt(arg.ty, seen, depth + 1));
			i = i + 1;
		}
		buf.add(") -> ");
		buf.add(formatCanonicalAt(ret, seen, depth + 1));
		return buf.toString();
	}

	static function occursInAnonFields(targetId:Int, fields:Array<AnonField>):Bool {
		var i = 0;
		while (i < fields.length) {
			if (occursHelper(targetId, followMono(fields[i].ty))) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function occursInFnArgs(targetId:Int, args:Array<FnArg>):Bool {
		var i = 0;
		while (i < args.length) {
			if (occursHelper(targetId, followMono(args[i].ty))) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function occursInArray(targetId:Int, items:Array<Ty>):Bool {
		var i = 0;
		while (i < items.length) {
			if (occursHelper(targetId, followMono(items[i]))) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
}

package typer;

import std.HashMap;
import typer.Types.AnonField;
import typer.Types.FnArg;
import typer.Types.Ty;
import typer.Types.TyUtil;
import typer.Types.TypeParamInfo;

/**
 * Callback-free type hierarchy lookup interface used by Unifier
 * to resolve class inheritance, interface implementation, and abstract coercions.
 */
interface TypeHierarchy {
	function getSuperClass(fullName:String):Null<Ty>;
	function getInterfaces(fullName:String):Array<Ty>;
	function getAbstractFrom(fullName:String):Array<Ty>;
	function getAbstractTo(fullName:String):Array<Ty>;
}

/**
 * Fast Union-Find unification, generic substitution/instantiation,
 * commonType joining, and Haxe/Boring subtyping checks.
 */
class Unifier {
	public final scope:Scope;
	public var hierarchy:Null<TypeHierarchy>;

	public function new(scope:Scope) {
		this.scope = scope;
		this.hierarchy = null;
	}

	/**
	 * Attempts to unify `a` and `b` in place via Union-Find MonoVar bindings.
	 * Returns true if compatible, false on mismatch or occurs check failure.
	 */
	public function unify(a:Ty, b:Ty):Bool {
		var t1 = TyUtil.followMono(a);
		var t2 = TyUtil.followMono(b);

		// Fast identity / error / dynamic short-circuits
		var t1Res = tryShortCircuitUnify(t1, t2);
		if (t1Res != null) {
			return t1Res;
		}
		var t2Res = tryShortCircuitUnify(t2, t1);
		if (t2Res != null) {
			return t2Res;
		}

		// Fast nominal match for identical typedef instantiations (matches Haxe semantics
		// and avoids false mismatches on forward-referenced/recursive generic typedefs).
		var sameTypedefRes:Null<Bool> = null;
		switch (t1) {
			case TyTypedef(n1, p1, _):
				switch (t2) {
					case TyTypedef(n2, p2, _):
						if (n1 == n2 && p1.length == p2.length) {
							sameTypedefRes = unifyParams(p1, p2);
						}
					case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
						TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
						TyAbstract(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
						TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
		}
		if (sameTypedefRes != null) {
			return sameTypedefRes;
		}

		// Follow typedefs for structural comparison
		var f1 = TyUtil.follow(t1);
		var f2 = TyUtil.follow(t2);

		if (isAnyType(f1) || isAnyType(f2)) {
			return true;
		}

		return switch (f1) {
			case TyVoid:
				switch (f2) {
					case TyVoid: true;
					case TyBool, TyInt, TyFloat, TyString, TyNull(_), TyClass(_, _),
						TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
						TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
						TyMono(_), TyDynamic(_), TyTypeRef(_), TyError: false;
				}
			case TyBool:
				switch (f2) {
					case TyBool: true;
					case TyNull(inner): unify(f1, inner);
					case TyAbstract(n, _, _): checkAbstractFrom(n, f1) || checkAbstractTo(n, f1);
					case TyVoid, TyInt, TyFloat, TyString, TyClass(_, _),
						TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
						TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
						TyDynamic(_), TyTypeRef(_), TyError: false;
				}
			case TyInt:
				switch (f2) {
					case TyInt, TyFloat: true;
					case TyNull(inner): unify(f1, inner);
					case TyAbstract(n, _, u): n == "UInt" || n == "Single" || n == "Float" || n == "Int" || unify(f1, u);
					case TyVoid, TyBool, TyString, TyClass(_, _),
						TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
						TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
						TyDynamic(_), TyTypeRef(_), TyError: false;
				}
			case TyFloat:
				switch (f2) {
					case TyFloat, TyInt: true;
					case TyNull(inner): unify(f1, inner);
					case TyAbstract(n, _, u): n == "Single" || n == "Float" || n == "Int" || unify(f1, u);
					case TyVoid, TyBool, TyString, TyClass(_, _),
						TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
						TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
						TyDynamic(_), TyTypeRef(_), TyError: false;
				}
			case TyString:
				switch (f2) {
					case TyString: true;
					case TyNull(inner): unify(f1, inner);
					case TyAbstract(n, _, _): checkAbstractFrom(n, f1);
					case TyVoid, TyBool, TyInt, TyFloat, TyClass(_, _),
						TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
						TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
						TyDynamic(_), TyTypeRef(_), TyError: false;
				}
			case TyNull(inner1):
				switch (f2) {
					case TyNull(inner2): unify(inner1, inner2);
					case TyVoid: false;
					case TyBool, TyInt, TyFloat, TyString, TyClass(_, _),
						TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
						TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
						TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
						unify(inner1, f2);
				}
			case TyClass(n1, p1):
				switch (f2) {
					case TyClass(n2, p2):
						if (n1 == n2) {
							unifyParams(p1, p2);
						} else if (isMapName(n1) && isMapName(n2)) {
							unifyParams(p1, p2);
						} else if ((n1 == "Array" && isReadOnlyArrayName(n2)) || (isReadOnlyArrayName(n1) && n2 == "Array") || (isReadOnlyArrayName(n1) && isReadOnlyArrayName(n2))) {
							unifyParams(p1, p2);
						} else {
							isClassSubtype(n1, n2) || isClassSubtype(n2, n1);
						}
					case TyInterface(in2, _):
						implementsInterface(n1, in2);
					case TyNull(inner):
						unify(f1, inner);
					case TyAbstract(an, _, u):
						checkAbstractFrom(an, f1) || checkAbstractTo(an, f1) || unify(f1, u);
					case TyVoid, TyBool, TyInt, TyFloat, TyString,
						TyEnum(_, _), TyTypedef(_, _, _), TyAnon(_),
						TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
						TyTypeRef(_), TyError:
						false;
				}
			case TyInterface(n1, p1):
				switch (f2) {
					case TyInterface(n2, p2):
						if (n1 == n2) {
							unifyParams(p1, p2);
						} else {
							implementsInterface(n1, n2) || implementsInterface(n2, n1);
						}
					case TyClass(cn2, _):
						implementsInterface(cn2, n1);
					case TyNull(inner):
						unify(f1, inner);
					case TyVoid, TyBool, TyInt, TyFloat, TyString,
						TyEnum(_, _), TyAbstract(_, _, _), TyTypedef(_, _, _),
						TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
						TyDynamic(_), TyTypeRef(_), TyError:
						false;
				}
			case TyEnum(n1, p1):
				switch (f2) {
					case TyEnum(n2, p2):
						n1 == n2 && unifyParams(p1, p2);
					case TyNull(inner):
						unify(f1, inner);
					case TyAbstract(an, _, _):
						an == "EnumValue" || checkAbstractFrom(an, f1);
					case TyVoid, TyBool, TyInt, TyFloat, TyString,
						TyClass(_, _), TyInterface(_, _), TyTypedef(_, _, _),
						TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
						TyDynamic(_), TyTypeRef(_), TyError:
						false;
				}
			case TyAbstract(n1, p1, u1):
				switch (f2) {
					case TyAbstract(n2, p2, u2):
						if (n1 == n2) {
							unifyParams(p1, p2);
						} else if (checkAbstractTo(n1, f2) || checkAbstractFrom(n2, f1)) {
							true;
						} else {
							unify(u1, u2);
						}
					case TyNull(inner):
						unify(f1, inner);
					case TyTypeRef(inner2):
						if (n1 == "Enum" && p1.length == 1) {
							switch (TyUtil.follow(inner2)) {
								case TyEnum(enName, _):
									unify(p1[0], Ty.TyEnum(enName, []));
								case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
									TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
									TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
									TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
									false;
							}
						} else if (n1 == "Class" && p1.length == 1) {
							switch (TyUtil.follow(inner2)) {
								case TyClass(clsName, _):
									unify(p1[0], Ty.TyClass(clsName, []));
								case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
									TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
									TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
									TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
									false;
							}
						} else if (checkAbstractTo(n1, f2) || checkAbstractFrom(n1, f2)) {
							true;
						} else {
							unify(u1, f2);
						}
					case TyVoid, TyBool, TyInt, TyFloat, TyString,
						TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
						TyTypedef(_, _, _), TyAnon(_), TyFn(_, _),
						TyParam(_), TyMono(_), TyDynamic(_), TyError:
						if (checkAbstractTo(n1, f2) || checkAbstractFrom(n1, f2)) {
							true;
						} else {
							unify(u1, f2);
						}
				}
			case TyAnon(fields1):
				switch (f2) {
					case TyAnon(fields2):
						unifyAnon(fields1, fields2);
					case TyNull(inner):
						unify(f1, inner);
					case TyVoid, TyBool, TyInt, TyFloat, TyString,
						TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
						TyAbstract(_, _, _), TyTypedef(_, _, _), TyFn(_, _),
						TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
						false;
				}
			case TyFn(args1, ret1):
				switch (f2) {
					case TyFn(args2, ret2):
						unifyFn(args1, ret1, args2, ret2);
					case TyNull(inner):
						unify(f1, inner);
					case TyVoid, TyBool, TyInt, TyFloat, TyString,
						TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
						TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
						TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
						false;
				}
			case TyParam(info1):
				switch (f2) {
					case TyParam(info2):
						info1.ownerId == info2.ownerId || info1.name == info2.name;
					case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
						TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
						TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
						TyFn(_, _), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
						true;
				}
			case TyTypeRef(inner1):
				switch (f2) {
					case TyTypeRef(inner2): unify(inner1, inner2);
					case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
						TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
						TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
						TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_), TyError:
						false;
				}
			case TyTypedef(_, _, _), TyMono(_), TyDynamic(_), TyError:
				true;
		};
	}

	function tryShortCircuitUnify(a:Ty, b:Ty):Null<Bool> {
		var res:Null<Bool> = null;
		switch (a) {
			case TyError:
				res = true;
			case TyDynamic(_):
				res = true;
			case TyMono(mv):
				res = bindMono(mv, b);
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyNull(_), TyClass(_, _), TyInterface(_, _),
				TyEnum(_, _), TyAbstract(_, _, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyTypeRef(_):
				res = null;
		}
		return res;
	}

	function bindMonoToTy(root:typer.Types.MonoVar, target:Ty):Bool {
		if (TyUtil.occursIn(root, target)) {
			return false;
		}
		root.bind(target);
		return true;
	}

	function bindMonoToOther(root:typer.Types.MonoVar, other:typer.Types.MonoVar):Bool {
		var otherRoot = other.find();
		if (root.id == otherRoot.id) {
			return true;
		}
		root.unionWith(otherRoot);
		return true;
	}

	function bindMono(mv:typer.Types.MonoVar, target:Ty):Bool {
		var root = mv.find();
		var res = false;
		switch (target) {
			case TyMono(other):
				res = bindMonoToOther(root, other);
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyNull(_), TyClass(_, _), TyInterface(_, _),
				TyEnum(_, _), TyAbstract(_, _, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyDynamic(_),
				TyTypeRef(_), TyError:
				res = bindMonoToTy(root, target);
		}
		return res;
	}

	function unifyParams(p1:Array<Ty>, p2:Array<Ty>):Bool {
		if (p1.length != p2.length) {
			return false;
		}
		var i = 0;
		while (i < p1.length) {
			if (!unify(p1[i], p2[i])) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function unifyFn(args1:Array<FnArg>, ret1:Ty, args2:Array<FnArg>, ret2:Ty):Bool {
		if (args1.length != args2.length) {
			return false;
		}
		var i = 0;
		while (i < args1.length) {
			if (!unify(args2[i].ty, args1[i].ty)) {
				return false;
			}
			i = i + 1;
		}
		return unify(ret1, ret2);
	}

	function unifyAnon(fields1:Array<AnonField>, fields2:Array<AnonField>):Bool {
		var map1 = new HashMap<String, AnonField>();
		var i = 0;
		while (i < fields1.length) {
			map1.set(fields1[i].name, fields1[i]);
			i = i + 1;
		}
		var j = 0;
		while (j < fields2.length) {
			var f2 = fields2[j];
			var f1 = map1.get(f2.name);
			if (f1 == null) {
				if (!f2.isOptional) {
					return false;
				}
			} else {
				if (!unify(f1.ty, f2.ty)) {
					return false;
				}
			}
			j = j + 1;
		}
		return true;
	}

	/**
	 * Computes the least upper bound (common type) of two branch/element types.
	 */
	function tryCommonShortCircuit(a:Ty, b:Ty):Null<Ty> {
		var res:Null<Ty> = null;
		switch (a) {
			case TyMono(mv):
				bindMono(mv, b);
				res = TyUtil.followMono(b);
			case TyError:
				res = b;
			case TyDynamic(_):
				res = a;
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyNull(_), TyClass(_, _), TyInterface(_, _),
				TyEnum(_, _), TyAbstract(_, _, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyTypeRef(_):
				res = null;
		}
		return res;
	}

	public function commonType(a:Ty, b:Ty):Ty {
		var t1 = TyUtil.followMono(a);
		var t2 = TyUtil.followMono(b);

		var c1Short = tryCommonShortCircuit(t1, t2);
		if (c1Short != null) {
			return c1Short;
		}
		var c2Short = tryCommonShortCircuit(t2, t1);
		if (c2Short != null) {
			return c2Short;
		}

		// Handle null literals / Null<T>
		if (isNullType(t1)) {
			var inner1 = unwrapNull(t1);
			var innerRes = if (isNullType(t2)) {
				commonType(inner1, unwrapNull(t2));
			} else {
				commonType(inner1, t2);
			};
			return switch (TyUtil.followMono(innerRes)) {
				case TyError: Ty.TyError;
				case _: wrapNull(innerRes);
			};
		}
		if (isNullType(t2)) {
			var innerRes = commonType(t1, unwrapNull(t2));
			return switch (TyUtil.followMono(innerRes)) {
				case TyError: Ty.TyError;
				case _: wrapNull(innerRes);
			};
		}

		// Numeric promotion Int + Float -> Float
		if (isIntTy(t1) && isFloatTy(t2)) {
			return Ty.TyFloat;
		}
		if (isFloatTy(t1) && isIntTy(t2)) {
			return Ty.TyFloat;
		}

		if (TyUtil.formatCanonical(t1) == TyUtil.formatCanonical(t2)) {
			return t1;
		}

		// Void mixed with anything else -> Void
		if (isVoidTy(t1) || isVoidTy(t2)) {
			return Ty.TyVoid;
		}

		// Class supertype and common interface walking
		var c1 = extractClassName(t1);
		var c2 = extractClassName(t2);
		var i1 = extractInterfaceName(t1);
		var i2 = extractInterfaceName(t2);
		if (c1 != null && c2 != null) {
			if (isClassSubtype(c1, c2)) {
				return t2;
			}
			if (isClassSubtype(c2, c1)) {
				return t1;
			}
			if (c1 == "Array" && isReadOnlyArrayName(c2)) {
				if (unify(t1, t2)) {
					return TyUtil.followMono(t2);
				}
			}
			if (isReadOnlyArrayName(c1) && c2 == "Array") {
				if (unify(t1, t2)) {
					return TyUtil.followMono(t1);
				}
			}
			var commonSup = findCommonSuperClass(c1, c2);
			if (commonSup != null) {
				return commonSup;
			}
			var commonIface = findCommonInterface(c1, c2);
			if (commonIface != null) {
				return commonIface;
			}
		} else if (i1 != null && c2 != null && implementsInterface(c2, i1)) {
			return t1;
		} else if (c1 != null && i2 != null && implementsInterface(c1, i2)) {
			return t2;
		} else if (i1 != null && i2 != null) {
			if (implementsInterface(i1, i2)) {
				return t2;
			}
			if (implementsInterface(i2, i1)) {
				return t1;
			}
			var sharedIface = findCommonInterface(i1, i2);
			if (sharedIface != null) {
				return sharedIface;
			}
		}

		// Fallback: try unifying directly
		if (unify(t1, t2)) {
			return TyUtil.followMono(t1);
		}
		return Ty.TyError;
	}

	function findCommonSuperClass(c1:String, c2:String):Null<Ty> {
		var h = this.hierarchy;
		if (h == null) {
			return null;
		}
		var visited = new HashMap<String, Bool>();
		var cur:Null<String> = c1;
		while (cur != null && !visited.exists(cur)) {
			visited.set(cur, true);
			var sup = h.getSuperClass(cur);
			if (sup == null) {
				break;
			}
			var supName = extractClassName(sup);
			if (supName != null && isClassSubtype(c2, supName)) {
				return sup;
			}
			cur = supName;
		}
		return null;
	}

	function collectImplementedInterfaces(typeName:String):Array<Ty> {
		var out:Array<Ty> = [];
		var h = this.hierarchy;
		if (h == null) {
			return out;
		}
		var seen = new HashMap<String, Bool>();
		seen.set(typeName, true);
		var queue:Array<String> = [typeName];
		var qi = 0;
		while (qi < queue.length) {
			var cur = queue[qi];
			qi = qi + 1;
			var ifaces = h.getInterfaces(cur);
			var i = 0;
			while (i < ifaces.length) {
				var it = ifaces[i];
				var iname = extractInterfaceName(it);
				if (iname != null && !seen.exists(iname)) {
					seen.set(iname, true);
					out.push(it);
					queue.push(iname);
				}
				i = i + 1;
			}
			var sup = h.getSuperClass(cur);
			if (sup != null) {
				var supName = extractClassName(sup);
				if (supName != null && !seen.exists(supName)) {
					seen.set(supName, true);
					queue.push(supName);
				}
			}
		}
		return out;
	}

	function findCommonInterface(n1:String, n2:String):Null<Ty> {
		var ifaces1 = collectImplementedInterfaces(n1);
		var i = 0;
		while (i < ifaces1.length) {
			var it = ifaces1[i];
			var iname = extractInterfaceName(it);
			if (iname != null && implementsInterface(n2, iname)) {
				return it;
			}
			i = i + 1;
		}
		return null;
	}

	/**
	 * Checks whether `sub` is a subtype of `sup` (non-mutating where possible).
	 */
	public function isSubtype(sub:Ty, sup:Ty):Bool {
		var s = TyUtil.follow(sub);
		var p = TyUtil.follow(sup);
		if (isAnyType(p) || isDynamicTy(p) || isDynamicTy(s)) {
			return true;
		}
		if (isIntTy(s) && isFloatTy(p)) {
			return true;
		}
		if (isNullType(p)) {
			var pInner = unwrapNull(p);
			if (isNullType(s)) {
				return isSubtype(unwrapNull(s), pInner);
			}
			return isSubtype(s, pInner);
		}
		var sCls = extractClassName(s);
		var pCls = extractClassName(p);
		if (sCls != null && pCls != null) {
			if (sCls == pCls || isClassSubtype(sCls, pCls)
				|| (sCls == "Array" && isReadOnlyArrayName(pCls))
				|| (isMapName(sCls) && isMapName(pCls))) {
				return true;
			}
		}
		var pIface = extractInterfaceName(p);
		if (sCls != null && pIface != null) {
			if (implementsInterface(sCls, pIface)) {
				return true;
			}
		}
		var absToOk = false;
		switch (s) {
			case TyAbstract(an, _, _):
				absToOk = checkAbstractTo(an, p);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				absToOk = false;
		}
		if (absToOk) {
			return true;
		}
		var absFromOk = false;
		switch (p) {
			case TyAbstract(an, _, _):
				absFromOk = checkAbstractFrom(an, s);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				absFromOk = false;
		}
		if (absFromOk) {
			return true;
		}
		return TyUtil.formatCanonical(s) == TyUtil.formatCanonical(p);
	}

	public function isClassSubtype(subName:String, supName:String):Bool {
		if (subName == supName) {
			return true;
		}
		var h = this.hierarchy;
		if (h == null) {
			return false;
		}
		var visited = new HashMap<String, Bool>();
		var cur:Null<String> = subName;
		while (cur != null && !visited.exists(cur)) {
			visited.set(cur, true);
			var sup = h.getSuperClass(cur);
			if (sup == null) {
				break;
			}
			var nextName = extractClassName(sup);
			if (nextName == supName) {
				return true;
			}
			cur = nextName;
		}
		return false;
	}

	public function implementsInterface(clsName:String, ifaceName:String):Bool {
		if (clsName == ifaceName) {
			return true;
		}
		var h = this.hierarchy;
		if (h == null) {
			return false;
		}
		var visited = new HashMap<String, Bool>();
		visited.set(clsName, true);
		var queue:Array<String> = [clsName];
		var qi = 0;
		while (qi < queue.length) {
			var cur = queue[qi];
			qi = qi + 1;
			var ifaces = h.getInterfaces(cur);
			var i = 0;
			while (i < ifaces.length) {
				var iname = extractInterfaceName(ifaces[i]);
				if (iname == ifaceName) {
					return true;
				}
				if (iname != null && !visited.exists(iname)) {
					visited.set(iname, true);
					queue.push(iname);
				}
				i = i + 1;
			}
			var sup = h.getSuperClass(cur);
			var supName = sup != null ? extractClassName(sup) : null;
			if (supName != null && !visited.exists(supName)) {
				visited.set(supName, true);
				queue.push(supName);
			}
		}
		return false;
	}

	function checkAbstractFrom(absName:String, srcTy:Ty):Bool {
		var h = this.hierarchy;
		if (h == null) {
			return false;
		}
		var froms = h.getAbstractFrom(absName);
		var srcCanon = TyUtil.formatCanonical(srcTy);
		var i = 0;
		while (i < froms.length) {
			if (TyUtil.formatCanonical(froms[i]) == srcCanon) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function checkAbstractTo(absName:String, dstTy:Ty):Bool {
		var h = this.hierarchy;
		if (h == null) {
			return false;
		}
		var tos = h.getAbstractTo(absName);
		var dstCanon = TyUtil.formatCanonical(dstTy);
		var i = 0;
		while (i < tos.length) {
			if (TyUtil.formatCanonical(tos[i]) == dstCanon) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function subAnon(fields:Array<AnonField>, map:HashMap<Int, Ty>):Ty {
		var out:Array<AnonField> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			out.push({name: f.name, ty: substitute(f.ty, map), isOptional: f.isOptional, isFinal: f.isFinal});
			i = i + 1;
		}
		return Ty.TyAnon(out);
	}

	static function subFn(args:Array<FnArg>, ret:Ty, map:HashMap<Int, Ty>):Ty {
		var outArgs:Array<FnArg> = [];
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			outArgs.push({name: a.name, ty: substitute(a.ty, map), isOptional: a.isOptional});
			i = i + 1;
		}
		return Ty.TyFn(outArgs, substitute(ret, map));
	}

	static function subAnonByName(fields:Array<AnonField>, map:HashMap<String, Ty>):Ty {
		var out:Array<AnonField> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			out.push({name: f.name, ty: substituteByName(f.ty, map), isOptional: f.isOptional, isFinal: f.isFinal});
			i = i + 1;
		}
		return Ty.TyAnon(out);
	}

	static function subFnByName(args:Array<FnArg>, ret:Ty, map:HashMap<String, Ty>):Ty {
		var outArgs:Array<FnArg> = [];
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			outArgs.push({name: a.name, ty: substituteByName(a.ty, map), isOptional: a.isOptional});
			i = i + 1;
		}
		return Ty.TyFn(outArgs, substituteByName(ret, map));
	}

	/**
	 * Substitutes type parameters by ownerId.
	 */
	public static function substitute(ty:Ty, map:HashMap<Int, Ty>):Ty {
		var r = TyUtil.followMono(ty);
		var res = r;
		switch (r) {
			case TyParam(info):
				var hit = map.get(info.ownerId);
				res = hit != null ? hit : r;
			case TyNull(inner):
				res = Ty.TyNull(substitute(inner, map));
			case TyClass(n, ps):
				res = Ty.TyClass(n, subArr(ps, map));
			case TyInterface(n, ps):
				res = Ty.TyInterface(n, subArr(ps, map));
			case TyEnum(n, ps):
				res = Ty.TyEnum(n, subArr(ps, map));
			case TyAbstract(n, ps, u):
				res = Ty.TyAbstract(n, subArr(ps, map), substitute(u, map));
			case TyTypedef(n, ps, t):
				res = Ty.TyTypedef(n, subArr(ps, map), substitute(t, map));
			case TyAnon(fields):
				res = subAnon(fields, map);
			case TyFn(args, ret):
				res = subFn(args, ret, map);
			case TyDynamic(inner):
				res = inner == null ? r : Ty.TyDynamic(substitute(inner, map));
			case TyTypeRef(inner):
				res = Ty.TyTypeRef(substitute(inner, map));
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyMono(_), TyError:
				res = r;
		}
		return res;
	}

	/**
	 * Substitutes type parameters by bare parameter name (used for class/method instantiation).
	 */
	public static function substituteByName(ty:Ty, map:HashMap<String, Ty>):Ty {
		var r = TyUtil.followMono(ty);
		var res = r;
		switch (r) {
			case TyParam(info):
				var hit = map.get(info.name);
				res = hit != null ? hit : r;
			case TyNull(inner):
				res = Ty.TyNull(substituteByName(inner, map));
			case TyClass(n, ps):
				res = Ty.TyClass(n, subArrByName(ps, map));
			case TyInterface(n, ps):
				res = Ty.TyInterface(n, subArrByName(ps, map));
			case TyEnum(n, ps):
				res = Ty.TyEnum(n, subArrByName(ps, map));
			case TyAbstract(n, ps, u):
				res = Ty.TyAbstract(n, subArrByName(ps, map), substituteByName(u, map));
			case TyTypedef(n, ps, t):
				res = Ty.TyTypedef(n, subArrByName(ps, map), substituteByName(t, map));
			case TyAnon(fields):
				res = subAnonByName(fields, map);
			case TyFn(args, ret):
				res = subFnByName(args, ret, map);
			case TyDynamic(inner):
				res = inner == null ? r : Ty.TyDynamic(substituteByName(inner, map));
			case TyTypeRef(inner):
				res = Ty.TyTypeRef(substituteByName(inner, map));
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyMono(_), TyError:
				res = r;
		}
		return res;
	}

	/**
	 * Instantiates type parameter names with fresh MonoVars.
	 */
	public function instantiateNames(ty:Ty, paramNames:Array<String>):Ty {
		if (paramNames.length == 0) {
			return ty;
		}
		var map = new HashMap<String, Ty>();
		var i = 0;
		while (i < paramNames.length) {
			map.set(paramNames[i], this.scope.allocMono());
			i = i + 1;
		}
		return substituteByName(ty, map);
	}

	/**
	 * Instantiates TypeParamInfo list with fresh MonoVars.
	 */
	public function instantiate(ty:Ty, params:Array<TypeParamInfo>):Ty {
		if (params.length == 0) {
			return ty;
		}
		var map = new HashMap<Int, Ty>();
		var i = 0;
		while (i < params.length) {
			map.set(params[i].ownerId, this.scope.allocMono());
			i = i + 1;
		}
		return substitute(ty, map);
	}

	static function subArr(arr:Array<Ty>, map:HashMap<Int, Ty>):Array<Ty> {
		var out:Array<Ty> = [];
		var i = 0;
		while (i < arr.length) {
			out.push(substitute(arr[i], map));
			i = i + 1;
		}
		return out;
	}

	static function subArrByName(arr:Array<Ty>, map:HashMap<String, Ty>):Array<Ty> {
		var out:Array<Ty> = [];
		var i = 0;
		while (i < arr.length) {
			out.push(substituteByName(arr[i], map));
			i = i + 1;
		}
		return out;
	}

	public static function isNullType(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.followMono(ty)) {
			case TyNull(_):
				res = true;
			case TyAbstract(n, _, _):
				res = n == "Null" || n == "StdTypes.Null";
			case TyTypedef(n, _, _):
				res = n == "StdTypes.Null";
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyClass(_, _),
				TyInterface(_, _), TyEnum(_, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	public static function unwrapNull(ty:Ty):Ty {
		var res = ty;
		switch (TyUtil.followMono(ty)) {
			case TyNull(inner):
				res = inner;
			case TyAbstract(n, ps, _):
				res = if ((n == "Null" || n == "StdTypes.Null") && ps.length == 1) ps[0] else ty;
			case TyTypedef(n, ps, _):
				res = if (n == "StdTypes.Null" && ps.length == 1) ps[0] else ty;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyClass(_, _),
				TyInterface(_, _), TyEnum(_, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = ty;
		}
		return res;
	}

	public static function wrapNull(ty:Ty):Ty {
		if (isNullType(ty)) {
			return ty;
		}
		return Ty.TyNull(ty);
	}

	static function isAnyType(ty:Ty):Bool {
		var res = false;
		switch (ty) {
			case TyAbstract(n, _, _):
				res = n == "Any";
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function isDynamicTy(ty:Ty):Bool {
		var res = false;
		switch (ty) {
			case TyDynamic(_):
				res = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function isIntTy(ty:Ty):Bool {
		var res = false;
		switch (ty) {
			case TyInt:
				res = true;
			case TyVoid, TyBool, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function isFloatTy(ty:Ty):Bool {
		var res = false;
		switch (ty) {
			case TyFloat:
				res = true;
			case TyVoid, TyBool, TyInt, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function isVoidTy(ty:Ty):Bool {
		var res = false;
		switch (ty) {
			case TyVoid:
				res = true;
			case TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	public static function extractClassName(ty:Ty):Null<String> {
		var res:Null<String> = null;
		switch (TyUtil.followMono(ty)) {
			case TyClass(n, _):
				res = n;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	static function isReadOnlyArrayName(name:String):Bool {
		return name == "std.ReadOnlyArray" || name == "haxe.ds.ReadOnlyArray" || name == "ReadOnlyArray";
	}

	static function isMapName(name:String):Bool {
		return name == "Map" || name == "haxe.ds.Map";
	}

	public static function extractInterfaceName(ty:Ty):Null<String> {
		var res:Null<String> = null;
		switch (TyUtil.followMono(ty)) {
			case TyInterface(n, _):
				res = n;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyEnum(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}
}

package bir;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrModule.IrSymbolEntry;
import bir.IrModule.IrSymtab;
import bir.IrTypes.CastKind;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;

/**
 * Pure stateless query functions over read-only .bir types and symbol tables.
 * Replaces macro-time Context.follow and all 4 Context.unify sites without
 * invoking any typer or compiler state.
 */
class IrQueries {
	static inline var MAX_FOLLOW_DEPTH:Int = 32;

	/**
	 * Follows named typedef aliases (both inline targets and symtab lookups)
	 * without erasing nominal identity from the original IrType reference.
	 */
	public static function follow(ty:IrType, symtab:IrSymtab):IrType {
		var cur = ty;
		var depth = 0;
		while (depth < MAX_FOLLOW_DEPTH) {
			switch (cur) {
				case TTypedef(_, fullName, params, target):
					var entry = symtab.findTypedef(fullName);
					if (entry != null && entry.typeParams.length > 0 && params.length == entry.typeParams.length) {
						cur = substituteParams(entry.target, entry.typeParams, params);
					} else {
						cur = target;
					}
				case TVoid, TBool, TInt(_), TFloat(_), TString, TNull(_),
					TClass(_, _), TInterface(_, _), TEnum(_, _),
					TAbstract(_, _, _), TAnon(_, _), TFn(_, _),
					TParam(_), TTypeRef(_), TError:
					return cur;
			}
			depth = depth + 1;
		}
		return cur;
	}

	/**
	 * Follows typedef aliases and abstracts down to the underlying representation.
	 */
	public static function followWithAbstracts(ty:IrType, symtab:IrSymtab):IrType {
		var cur = ty;
		var depth = 0;
		while (depth < MAX_FOLLOW_DEPTH) {
			var next = follow(cur, symtab);
			switch (next) {
				case TAbstract(_, _, underlying):
					cur = underlying;
				case _:
					return next;
			}
			depth = depth + 1;
		}
		return cur;
	}

	/**
	 * Strips one or more outer Null<T> wrappers (including typedef aliases to Null<T>).
	 */
	public static function unwrapNull(ty:IrType, symtab:IrSymtab):IrType {
		var cur = follow(ty, symtab);
		var depth = 0;
		while (depth < MAX_FOLLOW_DEPTH) {
			switch (cur) {
				case TNull(inner):
					cur = follow(inner, symtab);
				case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
					cur = follow(params[0], symtab);
				case _:
					return cur;
			}
			depth = depth + 1;
		}
		return cur;
	}

	/**
	 * Returns true if the type is directly nullable (Null<T> after alias follow).
	 */
	public static function isNullable(ty:IrType, symtab:IrSymtab):Bool {
		return switch (follow(ty, symtab)) {
			case TNull(_): true;
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1): true;
			case _: false;
		};
	}

	/**
	 * Substitutes generic type parameters with concrete type arguments.
	 */
	public static function substituteParams(ty:IrType, paramDefs:Array<IrTypeParamInfo>, args:Array<IrType>):IrType {
		if (paramDefs.length == 0 || paramDefs.length != args.length) {
			return ty;
		}
		return switch (ty) {
			case TVoid, TBool, TInt(_), TFloat(_), TString, TError:
				ty;
			case TParam(info):
				var i = 0;
				while (i < paramDefs.length) {
					if (paramDefs[i].ownerId == info.ownerId && paramDefs[i].name == info.name) {
						return args[i];
					}
					i = i + 1;
				}
				ty;
			case TNull(inner):
				TNull(substituteParams(inner, paramDefs, args));
			case TClass(fullName, params):
				TClass(fullName, substituteArray(params, paramDefs, args));
			case TInterface(fullName, params):
				TInterface(fullName, substituteArray(params, paramDefs, args));
			case TEnum(fullName, params):
				TEnum(fullName, substituteArray(params, paramDefs, args));
			case TAbstract(fullName, params, underlying):
				TAbstract(fullName, substituteArray(params, paramDefs, args), substituteParams(underlying, paramDefs, args));
			case TTypedef(typeId, fullName, params, target):
				TTypedef(typeId, fullName, substituteArray(params, paramDefs, args), substituteParams(target, paramDefs, args));
			case TAnon(typeId, fields):
				var nextFields:Array<IrAnonField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					nextFields.push({
						name: f.name,
						ty: substituteParams(f.ty, paramDefs, args),
						isOptional: f.isOptional,
						isFinal: f.isFinal
					});
					i = i + 1;
				}
				TAnon(typeId, nextFields);
			case TFn(fnArgs, ret):
				var nextArgs:Array<IrFnArg> = [];
				var i = 0;
				while (i < fnArgs.length) {
					var a = fnArgs[i];
					nextArgs.push({
						name: a.name,
						ty: substituteParams(a.ty, paramDefs, args),
						isOptional: a.isOptional
					});
					i = i + 1;
				}
				TFn(nextArgs, substituteParams(ret, paramDefs, args));
			case TTypeRef(target):
				TTypeRef(substituteParams(target, paramDefs, args));
		};
	}

	static function substituteArray(items:Array<IrType>, paramDefs:Array<IrTypeParamInfo>, args:Array<IrType>):Array<IrType> {
		var out:Array<IrType> = [];
		var i = 0;
		while (i < items.length) {
			out.push(substituteParams(items[i], paramDefs, args));
			i = i + 1;
		}
		return out;
	}

	/**
	 * Stateless assignability check replacing Context.unify across backends.
	 * Handles:
	 * - Named typedef alias unwrapping
	 * - Null<T> wrapping (T -> Null<T> and Null<A> -> Null<B>)
	 * - Int -> Float promotion (including width variations)
	 * - Generic parameter substitution & class/interface inheritance/implements
	 * - Structural anonymous field-set matching
	 * - Function variance (contravariant args, covariant return)
	 */
	public static function isAssignableTo(from:IrType, to:IrType, symtab:IrSymtab):Bool {
		return isAssignableAt(from, to, symtab, 0);
	}

	static function isAssignableAt(from:IrType, to:IrType, symtab:IrSymtab, depth:Int):Bool {
		if (depth > MAX_FOLLOW_DEPTH) {
			return false;
		}
		var lhs = follow(from, symtab);
		var rhs = follow(to, symtab);

		// Null<T> handling: T is assignable to Null<T>; Null<A> is assignable to Null<B> if A -> B.
		switch (rhs) {
			case TNull(rInner):
				switch (lhs) {
					case TNull(lInner):
						return isAssignableAt(lInner, rInner, symtab, depth + 1);
					case _:
						return isAssignableAt(lhs, rInner, symtab, depth + 1);
				}
			case _:
		}

		// A nullable source cannot be assigned to a non-null destination.
		switch (lhs) {
			case TNull(_):
				return false;
			case _:
		}

		return switch ([lhs, rhs]) {
			case [TVoid, TVoid]: true;
			case [TBool, TBool]: true;
			case [TString, TString]: true;
			case [TInt(_), TInt(_)]: true;
			// Int -> Float promotion allowed (Float -> Int is NOT implicitly allowed).
			case [TInt(_), TFloat(_)]: true;
			case [TFloat(_), TFloat(_)]: true;
			case [TParam(a), TParam(b)]:
				a.ownerId == b.ownerId && a.name == b.name;
			case [TTypeRef(a), TTypeRef(b)]:
				isAssignableAt(a, b, symtab, depth + 1);
			case [TClass(lName, lParams), TClass(rName, rParams)]:
				if (lName == rName) {
					paramsMatch(lParams, rParams, symtab, depth + 1);
				} else {
					classExtends(lName, lParams, rName, rParams, symtab, depth + 1);
				}
			case [TClass(lName, lParams), TInterface(rName, rParams)]:
				classImplements(lName, lParams, rName, rParams, symtab, depth + 1);
			case [TInterface(lName, lParams), TInterface(rName, rParams)]:
				if (lName == rName) {
					paramsMatch(lParams, rParams, symtab, depth + 1);
				} else {
					interfaceExtends(lName, lParams, rName, rParams, symtab, depth + 1);
				}
			case [TEnum(lName, lParams), TEnum(rName, rParams)]:
				lName == rName && paramsMatch(lParams, rParams, symtab, depth + 1);
			case [TAbstract(lName, lParams, _), TAbstract(rName, rParams, _)]:
				lName == rName && paramsMatch(lParams, rParams, symtab, depth + 1);
			case [TAnon(_, lFields), TAnon(_, rFields)]:
				structFieldsMatch(lFields, rFields, symtab, depth + 1);
			case [TFn(lArgs, lRet), TFn(rArgs, rRet)]:
				fnAssignable(lArgs, lRet, rArgs, rRet, symtab, depth + 1);
			case _:
				false;
		};
	}

	/**
	 * PolicyQueries.hx:908 replacement: checks that the field-name sets of an
	 * anonymous literal and a candidate typedef are strictly equal and that
	 * every literal field type is assignable to the declared field type.
	 */
	public static function structUnifiesWith(litFields:Array<IrAnonField>, targetFields:Array<IrAnonField>, symtab:IrSymtab):Bool {
		return structFieldsMatch(litFields, targetFields, symtab, 0);
	}

	static function structFieldsMatch(litFields:Array<IrAnonField>, targetFields:Array<IrAnonField>, symtab:IrSymtab, depth:Int):Bool {
		if (litFields.length != targetFields.length) {
			return false;
		}
		var i = 0;
		while (i < targetFields.length) {
			var tf = targetFields[i];
			var lf = findAnonField(litFields, tf.name);
			if (lf == null) {
				return false;
			}
			if (!isAssignableAt(lf.ty, tf.ty, symtab, depth + 1)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function findAnonField(fields:Array<IrAnonField>, name:String):Null<IrAnonField> {
		var i = 0;
		while (i < fields.length) {
			if (fields[i].name == name) {
				return fields[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function paramsMatch(lParams:Array<IrType>, rParams:Array<IrType>, symtab:IrSymtab, depth:Int):Bool {
		if (lParams.length != rParams.length) {
			return false;
		}
		var i = 0;
		while (i < lParams.length) {
			if (!isAssignableAt(lParams[i], rParams[i], symtab, depth + 1)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function fnAssignable(lArgs:Array<IrFnArg>, lRet:IrType, rArgs:Array<IrFnArg>, rRet:IrType, symtab:IrSymtab, depth:Int):Bool {
		if (lArgs.length != rArgs.length) {
			return false;
		}
		var i = 0;
		while (i < lArgs.length) {
			// Contravariant argument check: caller supplies rArg to callee expecting lArg.
			if (!isAssignableAt(rArgs[i].ty, lArgs[i].ty, symtab, depth + 1)) {
				return false;
			}
			i = i + 1;
		}
		return isAssignableAt(lRet, rRet, symtab, depth + 1);
	}

	static function classExtends(subName:String, subParams:Array<IrType>, targetName:String, targetParams:Array<IrType>, symtab:IrSymtab, depth:Int):Bool {
		var cls = symtab.findClass(subName);
		if (cls == null || cls.superClass == null) {
			return false;
		}
		var superTy = cls.superClass;
		if (cls.typeParams.length > 0 && subParams.length == cls.typeParams.length) {
			superTy = substituteParams(superTy, cls.typeParams, subParams);
		}
		return isAssignableAt(superTy, TClass(targetName, targetParams), symtab, depth + 1);
	}

	static function classImplements(subName:String, subParams:Array<IrType>, ifaceName:String, ifaceParams:Array<IrType>, symtab:IrSymtab, depth:Int):Bool {
		var cls = symtab.findClass(subName);
		if (cls == null) {
			return false;
		}
		var i = 0;
		while (i < cls.interfaces.length) {
			var ifaceTy = cls.interfaces[i];
			if (cls.typeParams.length > 0 && subParams.length == cls.typeParams.length) {
				ifaceTy = substituteParams(ifaceTy, cls.typeParams, subParams);
			}
			if (isAssignableAt(ifaceTy, TInterface(ifaceName, ifaceParams), symtab, depth + 1)) {
				return true;
			}
			i = i + 1;
		}
		if (cls.superClass != null) {
			var superTy = cls.superClass;
			if (cls.typeParams.length > 0 && subParams.length == cls.typeParams.length) {
				superTy = substituteParams(superTy, cls.typeParams, subParams);
			}
			return isAssignableAt(superTy, TInterface(ifaceName, ifaceParams), symtab, depth + 1);
		}
		return false;
	}

	static function interfaceExtends(subName:String, subParams:Array<IrType>, targetName:String, targetParams:Array<IrType>, symtab:IrSymtab, depth:Int):Bool {
		var iface = symtab.findClass(subName);
		if (iface == null) {
			return false;
		}
		var i = 0;
		while (i < iface.interfaces.length) {
			var parentTy = iface.interfaces[i];
			if (iface.typeParams.length > 0 && subParams.length == iface.typeParams.length) {
				parentTy = substituteParams(parentTy, iface.typeParams, subParams);
			}
			if (isAssignableAt(parentTy, TInterface(targetName, targetParams), symtab, depth + 1)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	/**
	 * SwiftExpr.hx:3042 replacement: precomputes CastKind for a cast node.
	 */
	public static function classifyCast(innerTy:IrType, targetTy:IrType, isArrayBoundary:Bool, symtab:IrSymtab):CastKind {
		if (isArrayBoundary) {
			return CKArrayBoundary;
		}
		var innerResolved = follow(innerTy, symtab);
		var targetResolved = follow(targetTy, symtab);
		switch ([innerResolved, targetResolved]) {
			case [TInt(_), TFloat(_)]:
				return CKNumericConvert;
			case _:
		}
		if (isAssignableTo(innerTy, targetTy, symtab)) {
			return CKTransparent;
		}
		return CKDowncast;
	}

	/**
	 * SwiftExpr.hx:3932 replacement: checks whether a non-null argument type
	 * matches a Swift interop bridge source type.
	 */
	public static function matchesBridgeSource(argTy:IrType, bridgeSourceTy:IrType, symtab:IrSymtab):Bool {
		return isAssignableTo(unwrapNull(argTy, symtab), bridgeSourceTy, symtab);
	}

	/**
	 * SwiftExpr.hx:4107 replacement: returns true only when a cast is a
	 * transparent passthrough that can launder an optional value.
	 */
	public static function isTransparentCast(castKind:CastKind, innerTy:IrType, targetTy:IrType, symtab:IrSymtab):Bool {
		if (castKind != CKTransparent) {
			return false;
		}
		return isAssignableTo(innerTy, targetTy, symtab);
	}

	/**
	 * Looks up a symbol declaration by its fully qualified name.
	 */
	public static function lookupSymbol(symtab:IrSymtab, fullName:String):Null<IrSymbolEntry> {
		return symtab.findByName(fullName);
	}

	/**
	 * Looks up the source span of a declared symbol by its fully qualified name.
	 */
	public static function sourcePosOf(symtab:IrSymtab, fullName:String):Null<IrSpan> {
		var entry = symtab.findByName(fullName);
		return entry != null ? entry.span : null;
	}

	/**
	 * Resolves an IrType (following typedef aliases) to its IrEnumDecl if it is an enum.
	 */
	public static function resolveEnumDecl(ty:IrType, symtab:IrSymtab):Null<IrEnumDecl> {
		var resolved = follow(ty, symtab);
		return switch (resolved) {
			case TEnum(fullName, _): symtab.findEnum(fullName);
			case _: null;
		};
	}

	/**
	 * Finds an enum constructor by name.
	 */
	public static function findEnumCtor(en:IrEnumDecl, name:String):Null<IrEnumCtor> {
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].name == name) {
				return en.ctors[i];
			}
			i = i + 1;
		}
		return null;
	}

	/**
	 * Finds an enum constructor by its numeric discriminant index.
	 */
	public static function findEnumCtorByIndex(en:IrEnumDecl, index:Int):Null<IrEnumCtor> {
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].index == index) {
				return en.ctors[i];
			}
			i = i + 1;
		}
		return null;
	}

	/**
	 * Checks whether an IrSpan is a valid SourceMapOriginSpan compatible with EmitOriginMap v3.
	 */
	public static function isValidOriginSpan(span:Null<IrSpan>, requirePositiveLineCol:Bool):Bool {
		if (span == null) {
			return false;
		}
		if (span.fileIdx < 0 || span.start < 0 || span.end < span.start) {
			return false;
		}
		if (requirePositiveLineCol) {
			return span.line >= 1 && span.col >= 1;
		}
		return span.line >= 0 && span.col >= 0;
	}

	/**
	 * Counts non-static value fields (IFKVar) on a class declaration (used by RB01).
	 */
	public static function countInstanceVarFields(d:IrClassDecl):Int {
		var count = 0;
		var i = 0;
		while (i < d.fields.length) {
			var f = d.fields[i];
			if (!f.isStatic) {
				switch (f.kind) {
					case IFKVar(_, _): count = count + 1;
					case IFKMethod(_):
				}
			}
			i = i + 1;
		}
		return count;
	}
}

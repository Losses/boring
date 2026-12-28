package typer;

import std.HashMap;
import typer.Ast.Expr;
import typer.Ast.Pattern;
import typer.Ast.PatternField;
import typer.Source.DiagCode;
import typer.Source.Diagnostic;
import typer.Source.Diagnostics;
import typer.Source.Span;
import typer.TypedAst.TypedConst;
import typer.TypedAst.TypedEnumCtor;
import typer.TypedAst.TypedEnumDecl;
import typer.TypedAst.TypedExpr;
import typer.TypedAst.TypedExprKind;
import typer.Types.FloatRole;
import typer.Types.Ty;
import typer.Types.TyUtil;

/**
 * Pattern type checking, binding extraction, TEnumIndex/TEnumParameter lowering,
 * and enum exhaustiveness checking (V15 / DCPatNonExhaustive).
 */
class PatternChecker {
	static function checkPatternVar(
		name:String,
		span:Span,
		resolvedSubj:Ty,
		subjectExpr:TypedExpr,
		enumDecl:Null<TypedEnumDecl>,
		scope:Scope,
		coveredCtors:HashMap<String, Bool>,
		hasWildcard:Array<Bool>,
		outBindings:Array<TypedExpr>
	):TypedExpr {
		if (enumDecl != null) {
			var ctor = findEnumCtor(enumDecl, name);
			if (ctor != null) {
				coveredCtors.set(ctor.name, true);
				return {
					kind: TypedExprKind.TEnumIndex({
						kind: TypedExprKind.TConst(TypedConst.TCInt(ctor.index)),
						ty: Ty.TyInt,
						span: span,
						floatRole: FloatRole.FRNone
					}),
					ty: resolvedSubj,
					span: span,
					floatRole: FloatRole.FRNone
				};
			}
		}
		hasWildcard[0] = true;
		var lv = scope.allocVar(name, resolvedSubj, false, FloatRole.FRNone, span);
		scope.defineLocal(lv);
		outBindings.push({
			kind: TypedExprKind.TVar(lv, subjectExpr),
			ty: resolvedSubj,
			span: span,
			floatRole: FloatRole.FRNone
		});
		return {kind: TypedExprKind.TLocal(lv), ty: resolvedSubj, span: span, floatRole: FloatRole.FRNone};
	}

	public static function literalExprKind(litExpr:Expr):TypedExprKind {
		var kind = TypedExprKind.TConst(TypedConst.TCNull);
		switch (litExpr.kind) {
			case EInt(v, isHex):
				var parsed = Std.parseInt(v);
				kind = TypedExprKind.TConst(TypedConst.TCInt(parsed != null ? parsed : 0));
			case EFloat(v):
				kind = TypedExprKind.TConst(TypedConst.TCFloat(v));
			case EString(v):
				kind = TypedExprKind.TConst(TypedConst.TCString(v));
			case EBool(v):
				kind = TypedExprKind.TConst(TypedConst.TCBool(v));
			case ENull:
				kind = TypedExprKind.TConst(TypedConst.TCNull);
			case EInterpString(_), ERegex(_, _), EIdent(_), EThis, ESuper,
				EField(_, _, _), EIndex(_, _), EArray(_), EMap(_),
				EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _),
				EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
				ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
				EWhile(_, _, _), EBreak, EContinue, EReturn(_),
				ETry(_, _), EThrow(_), ELocalVar(_, _, _, _),
				EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
				EUntyped(_), EMeta(_, _):
				kind = TypedExprKind.TConst(TypedConst.TCNull);
		}
		return kind;
	}

	public static function lookupEnumByTy(ty:Ty, enumsByName:HashMap<String, TypedEnumDecl>):Null<TypedEnumDecl> {
		var inner = Unifier.unwrapNull(TyUtil.follow(ty));
		var res:Null<TypedEnumDecl> = null;
		switch (inner) {
			case TyEnum(enName, _):
				res = enumsByName.get(enName);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	static function checkPatternCtor(
		path:Array<String>,
		args:Array<Pattern>,
		span:Span,
		resolvedSubj:Ty,
		subjectExpr:TypedExpr,
		enumDecl:Null<TypedEnumDecl>,
		enumsByName:HashMap<String, TypedEnumDecl>,
		scope:Scope,
		unifier:Unifier,
		coveredCtors:HashMap<String, Bool>,
		diags:Array<Diagnostic>,
		enumSubst:HashMap<String, Ty>,
		outBindings:Array<TypedExpr>
	):TypedExpr {
		var ctorName = path.length > 0 ? path[path.length - 1] : "";
		if (enumDecl != null) {
			var ctor = findEnumCtor(enumDecl, ctorName);
			if (ctor != null) {
				coveredCtors.set(ctor.name, true);
				var ai = 0;
				while (ai < args.length) {
					var argTy = if (ai < ctor.args.length) {
						Unifier.substituteByName(ctor.args[ai].ty, enumSubst);
					} else {
						scope.allocMono();
					};
					var paramExtract:TypedExpr = {
						kind: TypedExprKind.TEnumParameter(subjectExpr, enumDecl.fullName, ctor.name, ai),
						ty: argTy,
						span: span,
						floatRole: FloatRole.FRNone
					};
					var nestedEnum = lookupEnumByTy(argTy, enumsByName);
					var nestedSubst = nestedEnum != null ? buildEnumSubst(nestedEnum, argTy) : new HashMap<String, Ty>();
					checkPattern(args[ai], argTy, paramExtract, nestedEnum, enumsByName, scope, unifier, new HashMap<String, Bool>(), diags, [false], nestedSubst, outBindings);
					ai = ai + 1;
				}
				return {
					kind: TypedExprKind.TEnumIndex({
						kind: TypedExprKind.TConst(TypedConst.TCInt(ctor.index)),
						ty: Ty.TyInt,
						span: span,
						floatRole: FloatRole.FRNone
					}),
					ty: resolvedSubj,
					span: span,
					floatRole: FloatRole.FRNone
				};
			}
		}
		if (enumDecl == null && args.length == 0 && path.length >= 2) {
			var fieldName = path[path.length - 1];
			var ownerPath = path.slice(0, path.length - 1).join(".");
			var fullName = ownerPath;
			if (scope.currentImports != null) {
				var resolved = scope.currentImports.directTypes.get(ownerPath);
				if (resolved == null) {
					resolved = scope.currentImports.localTypes.get(ownerPath);
				}
				if (resolved != null) {
					fullName = resolved;
				} else if (path.length == 2 && scope.currentImports.pack.length > 0) {
					fullName = scope.currentImports.pack.join(".") + "." + ownerPath;
				}
			}
			return {
				kind: TypedExprKind.TField(
					{
						kind: TypedExprKind.TTypeExpr(fullName),
						ty: Ty.TyTypeRef(Ty.TyClass(fullName, [])),
						span: span,
						floatRole: FloatRole.FRNone
					},
					fieldName,
					true
				),
				ty: resolvedSubj,
				span: span,
				floatRole: FloatRole.FRNone
			};
		}
		var bi = 0;
		while (bi < args.length) {
			var freshTy = scope.allocMono();
			checkPattern(args[bi], freshTy, subjectExpr, null, enumsByName, scope, unifier, new HashMap<String, Bool>(), diags, [false], new HashMap<String, Ty>(), outBindings);
			bi = bi + 1;
		}
		return {kind: TypedExprKind.TConst(TypedConst.TCNull), ty: resolvedSubj, span: span, floatRole: FloatRole.FRNone};
	}

	public static function lookupAnonFieldTy(resolvedSubj:Ty, name:String, fallback:Ty):Ty {
		var res = fallback;
		switch (resolvedSubj) {
			case TyAnon(anonFields):
				res = findAnonField(anonFields, name, fallback);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				
		}
		return res;
	}

	static function findAnonField(anonFields:Array<typer.Types.AnonField>, name:String, fallback:Ty):Ty {
		var k = 0;
		while (k < anonFields.length) {
			if (anonFields[k].name == name) {
				return anonFields[k].ty;
			}
			k = k + 1;
		}
		return fallback;
	}

	static function checkPatternObject(
		fields:Array<PatternField>,
		span:Span,
		resolvedSubj:Ty,
		subjectExpr:TypedExpr,
		enumsByName:HashMap<String, TypedEnumDecl>,
		scope:Scope,
		unifier:Unifier,
		diags:Array<Diagnostic>,
		outBindings:Array<TypedExpr>
	):TypedExpr {
		var fi = 0;
		while (fi < fields.length) {
			var f = fields[fi];
			var fieldTy = lookupAnonFieldTy(resolvedSubj, f.name, scope.allocMono());
			var fieldExtract:TypedExpr = {
				kind: TypedExprKind.TField(subjectExpr, f.name, false),
				ty: fieldTy,
				span: f.span,
				floatRole: FloatRole.FRNone
			};
			var nestedEnum = lookupEnumByTy(fieldTy, enumsByName);
			var nestedSubst = nestedEnum != null ? buildEnumSubst(nestedEnum, fieldTy) : new HashMap<String, Ty>();
			checkPattern(f.pattern, fieldTy, fieldExtract, nestedEnum, enumsByName, scope, unifier, new HashMap<String, Bool>(), diags, [false], nestedSubst, outBindings);
			fi = fi + 1;
		}
		return {kind: TypedExprKind.TConst(TypedConst.TCNull), ty: resolvedSubj, span: span, floatRole: FloatRole.FRNone};
	}

	public static function extractArrayElemTy(resolvedSubj:Ty, fallback:Ty):Ty {
		var res = fallback;
		switch (resolvedSubj) {
			case TyClass(n, ps):
				if ((n == "Array" || n == "haxe.ds.ReadOnlyArray") && ps.length == 1) {
					res = ps[0];
				} else {
					res = fallback;
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				
		}
		return res;
	}

	static function checkPatternArray(
		elements:Array<Pattern>,
		span:Span,
		resolvedSubj:Ty,
		subjectExpr:TypedExpr,
		enumsByName:HashMap<String, TypedEnumDecl>,
		scope:Scope,
		unifier:Unifier,
		diags:Array<Diagnostic>,
		outBindings:Array<TypedExpr>
	):TypedExpr {
		var elemTy = extractArrayElemTy(resolvedSubj, scope.allocMono());
		var ei = 0;
		while (ei < elements.length) {
			var elemExtract:TypedExpr = {
				kind: TypedExprKind.TArray(subjectExpr, {
					kind: TypedExprKind.TConst(TypedConst.TCInt(ei)),
					ty: Ty.TyInt,
					span: span,
					floatRole: FloatRole.FRNone
				}),
				ty: elemTy,
				span: span,
				floatRole: FloatRole.FRNone
			};
			var nestedEnum = lookupEnumByTy(elemTy, enumsByName);
			var nestedSubst = nestedEnum != null ? buildEnumSubst(nestedEnum, elemTy) : new HashMap<String, Ty>();
			checkPattern(elements[ei], elemTy, elemExtract, nestedEnum, enumsByName, scope, unifier, new HashMap<String, Bool>(), diags, [false], nestedSubst, outBindings);
			ei = ei + 1;
		}
		return {kind: TypedExprKind.TConst(TypedConst.TCNull), ty: resolvedSubj, span: span, floatRole: FloatRole.FRNone};
	}

	/**
	 * Checks a single switch pattern against `subjectTy`, registers any bound variables
	 * in `scope`, records covered enum constructor names in `coveredCtors`, and returns
	 * the lowered TypedExpr pattern value (using TEnumIndex / TEnumParameter where relevant).
	 */
	public static function checkPattern(
		pattern:Pattern,
		subjectTy:Ty,
		subjectExpr:TypedExpr,
		enumDecl:Null<TypedEnumDecl>,
		enumsByName:HashMap<String, TypedEnumDecl>,
		scope:Scope,
		unifier:Unifier,
		coveredCtors:HashMap<String, Bool>,
		diags:Array<Diagnostic>,
		hasWildcard:Array<Bool>,
		enumSubst:HashMap<String, Ty>,
		outBindings:Array<TypedExpr>
	):TypedExpr {
		var resolvedSubj = TyUtil.follow(subjectTy);
		var result:TypedExpr = {
			kind: TypedExprKind.TConst(TypedConst.TCNull),
			ty: resolvedSubj,
			span: subjectExpr.span,
			floatRole: FloatRole.FRNone
		};
		switch (pattern) {
			case PWildcard(span):
				hasWildcard[0] = true;
				result = {kind: TypedExprKind.TConst(TypedConst.TCNull), ty: resolvedSubj, span: span, floatRole: FloatRole.FRNone};

			case PVar(name, span):
				result = checkPatternVar(name, span, resolvedSubj, subjectExpr, enumDecl, scope, coveredCtors, hasWildcard, outBindings);

			case PLiteral(litExpr):
				result = {kind: literalExprKind(litExpr), ty: resolvedSubj, span: litExpr.span, floatRole: FloatRole.FRNone};

			case POr(left, right, span):
				var lExpr = checkPattern(left, subjectTy, subjectExpr, enumDecl, enumsByName, scope, unifier, coveredCtors, diags, hasWildcard, enumSubst, outBindings);
				checkPattern(right, subjectTy, subjectExpr, enumDecl, enumsByName, scope, unifier, coveredCtors, diags, hasWildcard, enumSubst, outBindings);
				result = lExpr;

			case PCapture(name, inner, span):
				var innerExpr = checkPattern(inner, subjectTy, subjectExpr, enumDecl, enumsByName, scope, unifier, coveredCtors, diags, hasWildcard, enumSubst, outBindings);
				var lv = scope.allocVar(name, resolvedSubj, false, FloatRole.FRNone, span);
				scope.defineLocal(lv);
				outBindings.push({
					kind: TypedExprKind.TVar(lv, subjectExpr),
					ty: resolvedSubj,
					span: span,
					floatRole: FloatRole.FRNone
				});
				result = innerExpr;

			case PCtor(path, args, span):
				result = checkPatternCtor(path, args, span, resolvedSubj, subjectExpr, enumDecl, enumsByName, scope, unifier, coveredCtors, diags, enumSubst, outBindings);

			case PObject(fields, span):
				result = checkPatternObject(fields, span, resolvedSubj, subjectExpr, enumsByName, scope, unifier, diags, outBindings);

			case PArray(elements, span):
				result = checkPatternArray(elements, span, resolvedSubj, subjectExpr, enumsByName, scope, unifier, diags, outBindings);
		}
		return result;
	}

	/**
	 * Verifies enum switch exhaustiveness and emits DCPatNonExhaustive if missing cases.
	 */
	public static function checkExhaustiveness(
		enumDecl:TypedEnumDecl,
		coveredCtors:HashMap<String, Bool>,
		hasDefault:Bool,
		switchSpan:Span,
		diags:Array<Diagnostic>
	):Void {
		if (hasDefault) {
			return;
		}
		var missing:Array<String> = [];
		var i = 0;
		while (i < enumDecl.ctors.length) {
			var ctor = enumDecl.ctors[i];
			if (!coveredCtors.exists(ctor.name)) {
				missing.push(ctor.name);
			}
			i = i + 1;
		}
		if (missing.length > 0) {
			diags.push(Diagnostics.warning(
				DiagCode.DCPatNonExhaustive,
				"non-exhaustive switch on enum " + enumDecl.fullName + ", missing: " + missing.join(", "),
				switchSpan
			));
		}
	}

	public static function findEnumCtor(enumDecl:TypedEnumDecl, name:String):Null<TypedEnumCtor> {
		var i = 0;
		while (i < enumDecl.ctors.length) {
			if (enumDecl.ctors[i].name == name) {
				return enumDecl.ctors[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function fillEnumSubst(enumDecl:TypedEnumDecl, params:Array<Ty>, map:HashMap<String, Ty>):Void {
		var i = 0;
		while (i < enumDecl.typeParams.length && i < params.length) {
			map.set(enumDecl.typeParams[i].name, params[i]);
			i = i + 1;
		}
	}

	public static function buildEnumSubst(enumDecl:TypedEnumDecl, subjectTy:Ty):HashMap<String, Ty> {
		var map = new HashMap<String, Ty>();
		switch (Unifier.unwrapNull(TyUtil.follow(subjectTy))) {
			case TyEnum(_, params):
				fillEnumSubst(enumDecl, params, map);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				
		}
		return map;
	}
}

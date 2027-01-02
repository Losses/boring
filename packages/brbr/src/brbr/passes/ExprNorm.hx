package brbr.passes;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrAst.IrSpan;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;

/**
 * Folded ASCII word descriptor for `writeAscii("ABCD")` -> `writeU32(0x...)`.
 */
typedef AsciiFoldWord = {
	word:Int,
	method:String,
	digits:Int
}

/**
 * Combined expression normalization, predicates, sealed-variant rules,
 * static-field rules, and structured `bir.IrExpr` traversal helpers.
 *
 * Migrated from:
 * - `packages/compiler/ExpressionBlockNorm.hx`
 * - `packages/compiler/ExpressionPredicates.hx`
 * - `packages/compiler/SealedVariantHelper.hx`
 * - `packages/compiler/StaticFieldHelper.hx`
 */
class ExprNorm {
	public static inline final SEALED_INVALID_TARGET:String = "@:sealed applies to interfaces only";
	public static inline final DATA_CLASS_NON_FIELD_PARAM:String = "@:dataClass requires every constructor parameter to be a class field";
	public static inline final VALUE_TYPE_INVALID_MARKER:String = "value type markers accept single-field abstracts over a primitive representation only";
	public static inline final STD_STRING_UNSUPPORTED:String = "Std.string accepts scalars, enum values, records, and arrays of them only";
	public static inline final STD_STRING_NULLABLE:String = "Std.string does not accept Null<T> operands; compare against null first";
	public static inline final STRINGTOOLS_HEX_NEGATIVE:String = "StringTools.hex accepts non-negative arguments only";
	public static inline final STATIC_INVALID_INITIALIZER:String = "static field initializers accept null, literal, and empty array forms only";
	public static inline final STATIC_INVALID_FINAL_INITIALIZER:String = "static field initializers accept null, literal, array, and construction forms only";
	public static inline final STATIC_INVALID_ARGUMENT:String = "constructed static field arguments accept literal, enum, array, construction, static field, and static function forms only";
	public static inline final STATIC_FN_CAPTURE:String = "static function fields accept capture-free initializers only";

	// --- ExpressionBlockNorm ---

	/**
	 * Validates and normalizes an expression-position statement list.
	 * Flattens trailing nested blocks, ensures leading statements are `EVar`,
	 * and rejects statement-only forms in the final value slot.
	 */
	public static function normalizeBlock(
		stmts:Array<IrExpr>,
		fail:(Null<IrExpr>, String)->Void,
		valueMessage:(Null<IrExpr>)->String,
		declarationMessage:String
	):Array<IrExpr> {
		var normalized = stmts.copy();
		var wrapped = true;
		while (wrapped && normalized.length > 0) {
			wrapped = switch (normalized[normalized.length - 1].kind) {
				case EBlock(inner):
					var next:Array<IrExpr> = [];
					var i = 0;
					while (i < normalized.length - 1) {
						next.push(normalized[i]);
						i = i + 1;
					}
					var j = 0;
					while (j < inner.length) {
						next.push(inner[j]);
						j = j + 1;
					}
					normalized = next;
					true;
				case _:
					false;
			};
		}
		if (normalized.length == 0) {
			fail(null, valueMessage(null));
			return normalized;
		}
		var k = 0;
		while (k < normalized.length - 1) {
			switch (normalized[k].kind) {
				case EVar(_, _):
				case _:
					fail(normalized[k], declarationMessage);
					return normalized;
			}
			k = k + 1;
		}
		var last = normalized[normalized.length - 1];
		switch (last.kind) {
			case EReturn(_) | EThrow(_) | EVar(_, _) | EIf(_, _, _) | EWhile(_, _, _)
				| ERangeFor(_, _, _, _) | ESwitch(_, _, _, _) | ETry(_, _) | EBlock(_)
				| EBreak | EContinue | EBinOp(BOAssign, _, _) | EBinOp(BOAssignOp(_), _, _):
				fail(last, valueMessage(last));
			case _:
		}
		return normalized;
	}

	// --- ExpressionPredicates ---

	public static function stripWrap(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case ECast(inner, _, _):
					cur = inner;
				case EMeta(_, inner):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	public static function stripCast(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case ECast(inner, _, _):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	public static function stripMeta(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	public static function isNegativeIntLiteral(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EConst(ICInt(value)): value < 0;
			case EUnOp(UONeg, _, inner):
				switch (stripWrap(inner).kind) {
					case EConst(ICInt(value)): value > 0;
					case _: false;
				}
			case _: false;
		};
	}

	public static function isNullExpr(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EConst(ICNull): true;
			case _: false;
		};
	}

	public static function isVarAssigned(e:IrExpr, varId:Int):Bool {
		var found = false;
		function walk(x:IrExpr):Void {
			if (found) {
				return;
			}
			switch (x.kind) {
				case EBinOp(BOAssign, t, _) | EBinOp(BOAssignOp(_), t, _):
					switch (stripWrap(t).kind) {
						case ELocal(v) if (v.id == varId):
							found = true;
							return;
						case _:
					}
				case EUnOp(UOIncrement, _, t) | EUnOp(UODecrement, _, t):
					switch (stripWrap(t).kind) {
						case ELocal(v) if (v.id == varId):
							found = true;
							return;
						case _:
					}
				case _:
			}
			iterChildren(x, walk);
		}
		walk(e);
		return found;
	}

	public static function asciiFoldCallText(subjText:String, folded:AsciiFoldWord):String {
		return subjText + "." + folded.method + "(0x" + StringTools.hex(folded.word, folded.digits) + ")";
	}

	public static function asciiFoldWord(name:String, args:Array<IrExpr>):Null<AsciiFoldWord> {
		if (name != "writeAscii" || args.length != 1) {
			return null;
		}
		var s = switch (stripWrap(args[0]).kind) {
			case EConst(ICString(v)): v;
			case _: return null;
		};
		if (s.length != 4 && s.length != 2) {
			return null;
		}
		var word = 0;
		var i = 0;
		while (i < s.length) {
			var code = s.charCodeAt(i);
			if (code == null || code > 255) {
				return null;
			}
			word = word * 256 + code;
			i = i + 1;
		}
		return {
			word: word,
			method: s.length == 4 ? "writeU32" : "writeU16",
			digits: s.length == 4 ? 8 : 4
		};
	}

	// --- SealedVariantHelper ---

	public static function validateSealedClass(cls:IrClassDecl, isInterface:Bool, ctx:CompileContext):Void {
		if (IrView.hasMeta(cls.meta, ":sealed") && !isInterface) {
			ctx.error(SEALED_INVALID_TARGET, cls.span);
		}
	}

	public static function validateSealedEnum(en:IrEnumDecl, ctx:CompileContext):Void {
		if (IrView.hasMeta(en.meta, ":sealed")) {
			ctx.error(SEALED_INVALID_TARGET, en.span);
		}
	}

	public static function validateSealedTypedef(def:IrTypedefDecl, ctx:CompileContext):Void {
		if (IrView.hasMeta(def.meta, ":sealed")) {
			ctx.error(SEALED_INVALID_TARGET, def.span);
		}
	}

	public static function isSealedInterface(cls:IrClassDecl, isInterface:Bool):Bool {
		return isInterface && IrView.hasMeta(cls.meta, ":sealed");
	}

	// --- Shared declaration & call validations ---

	public static function validateDataClassCtor(cls:IrClassDecl, ctx:CompileContext):Void {
		var isDataClass = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS) || IrView.hasMeta(cls.meta, ":dataClass");
		if (!isDataClass || cls.ctor == null) {
			return;
		}
		switch (cls.ctor.kind) {
			case IFKMethod(ctorFunc):
				var ai = 0;
				while (ai < ctorFunc.args.length) {
					var argName = ctorFunc.args[ai].name;
					var foundField = false;
					var fi = 0;
					while (fi < cls.fields.length) {
						var f = cls.fields[fi];
						if (f.name == argName) {
							switch (f.kind) {
								case IFKVar(_, _):
									foundField = true;
								case IFKMethod(_):
							}
							if (foundField) {
								break;
							}
						}
						fi = fi + 1;
					}
					if (!foundField) {
						ctx.error(DATA_CLASS_NON_FIELD_PARAM, cls.span);
					}
					ai = ai + 1;
				}
			case IFKVar(_, _):
		}
	}

	public static function validateValueTypeClass(cls:IrClassDecl, ctx:CompileContext):Void {
		switch (cls.classKind) {
			case CKAbstractImpl(_):
				return;
			case _:
		}
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(cls.meta, ":valueType")) {
			ctx.error(VALUE_TYPE_INVALID_MARKER, cls.span);
		}
	}

	public static function validateValueTypeAbstract(abs:IrAbstractDecl, symtab:IrSymtab, ctx:CompileContext):Void {
		var marked = IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(abs.meta, ":valueType");
		if (!marked) {
			return;
		}
		if (abs.typeParams.length > 0 || !isPrimitiveValueType(abs.underlying, symtab)) {
			ctx.error(VALUE_TYPE_INVALID_MARKER, abs.span);
		}
	}

	public static function isPrimitiveValueType(ty:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TInt(_) | TFloat(_) | TBool | TString:
				true;
			case TClass(fullName, _):
				fullName == "String";
			case TAbstract(fullName, _, _):
				fullName == "Int" || fullName == "Float" || fullName == "Bool"
					|| fullName == "StdTypes.Int" || fullName == "StdTypes.Float" || fullName == "StdTypes.Bool";
			case _:
				false;
		};
	}

	public static function validateStdStringType(ty:IrType, symtab:IrSymtab, ctx:CompileContext, span:IrSpan, inCollection:Bool):Void {
		var followed = IrQueries.follow(ty, symtab);
		switch (followed) {
			case TError: return;
			case _:
		}
		var cat = PolicyQueries.stdStringCategory(followed, symtab);
		switch (cat) {
			case IsNull:
				ctx.error(inCollection ? STD_STRING_UNSUPPORTED : STD_STRING_NULLABLE, span);
			case IsString | IsInt | IsFloat | IsBool | IsParameterlessEnum(_) | IsPayloadEnum(_) | IsRecordLike | IsInstanceToString:
			case IsArray(elem):
				validateStdStringType(elem, symtab, ctx, span, true);
			case IsReadOnlyArray(underlying):
				switch (followed) {
					case TAbstract(_, params, _) if (params.length == 1):
						validateStdStringType(params[0], symtab, ctx, span, true);
					case _:
						switch (IrQueries.follow(underlying, symtab)) {
							case TClass(_, params) if (params.length == 1):
								validateStdStringType(params[0], symtab, ctx, span, true);
							case _:
						}
				}
			case IsSortedSet(_) | IsSortedMap(_, _) | IsHashMap(_, _) | IsTypeParameter:
			case IsUnsupported:
				ctx.error(STD_STRING_UNSUPPORTED, span);
		}
	}

	public static function validateDeclRules(view:IrView, ctx:CompileContext):Void {
		var modules = view.program.modules;
		var mi = 0;
		while (mi < modules.length) {
			var mod = modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						var isIface = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE);
						validateSealedClass(cls, isIface, ctx);
						validateValueTypeClass(cls, ctx);
						validateStdStringInClass(cls, view.symtab, ctx);
						validateStringToolsHexInClass(cls, ctx);
						validateStaticFnFieldCapture(cls, view.symtab, ctx);
						validateDataClassCtor(cls, ctx);
						validateStaticInitializers(cls, view.symtab, ctx);
						validateSortedKeyEnums(cls, view.symtab, ctx);
					case IDInterface(iface):
						validateSealedClass(iface, true, ctx);
					case IDEnum(en):
						validateSealedEnum(en, ctx);
					case IDTypedef(def):
						validateSealedTypedef(def, ctx);
					case IDAbstract(abs):
						validateValueTypeAbstract(abs, view.symtab, ctx);
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	static function exprGuardKey(e:IrExpr):Null<String> {
		return switch (stripWrap(e).kind) {
			case ELocal(v):
				"local:" + v.id;
			case EConst(ICThis):
				"this";
			case EField(target, name, isStatic):
				if (isStatic) {
					switch (stripWrap(target).kind) {
						case ETypeExpr(tn): "static:" + tn + "." + name;
						case _: null;
					}
				} else {
					var base = exprGuardKey(target);
					base != null ? base + "." + name : null;
				}
			case _:
				null;
		};
	}

	static function collectNullGuardKeys(cond:IrExpr, expectNonNull:Bool, out:Array<String>):Void {
		switch (stripWrap(cond).kind) {
			case EBinOp(op, lhs, rhs):
				var targetOp = expectNonNull ? BONotEq : BOEq;
				if (op == targetOp) {
					if (isNullExpr(rhs)) {
						var k = exprGuardKey(lhs);
						if (k != null && out.indexOf(k) == -1) {
							out.push(k);
						}
					} else if (isNullExpr(lhs)) {
						var k = exprGuardKey(rhs);
						if (k != null && out.indexOf(k) == -1) {
							out.push(k);
						}
					}
				} else if (expectNonNull && op == BOBoolAnd) {
					collectNullGuardKeys(lhs, true, out);
					collectNullGuardKeys(rhs, true, out);
				} else if (!expectNonNull && op == BOBoolOr) {
					collectNullGuardKeys(lhs, false, out);
					collectNullGuardKeys(rhs, false, out);
				}
			case EUnOp(UONot, _, inner):
				collectNullGuardKeys(inner, !expectNonNull, out);
			case _:
		}
	}

	static function exprAlwaysExits(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue:
				true;
			case EBlock(stmts):
				stmts.length > 0 && exprAlwaysExits(stmts[stmts.length - 1]);
			case EIf(_, thenBranch, elseBranch):
				elseBranch != null && exprAlwaysExits(thenBranch) && exprAlwaysExits(elseBranch);
			case _:
				false;
		};
	}



	public static inline final SORTED_KEY_PAYLOAD_ENUM:String = "enums with payloads are not keys";

	static function validateStaticInitializers(cls:IrClassDecl, symtab:IrSymtab, ctx:CompileContext):Void {
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			switch (sf.kind) {
				case IFKVar(_, _):
					if (sf.init != null) {
						validatedStaticInitializer(sf, cls, symtab, ctx);
					}
				case _:
			}
			si = si + 1;
		}
	}

	static function checkSortedKeyType(ty:Null<IrType>, symtab:IrSymtab, ctx:CompileContext, span:IrSpan):Void {
		if (ty == null) {
			return;
		}
		var followed = IrQueries.follow(ty, symtab);
		switch (followed) {
			case TClass(fullName, params) if (params.length >= 1 && (fullName == "std.SortedSet" || fullName == "std.SortedSetBuilder" || fullName == "std.SortedMap" || fullName == "std.SortedMapBuilder")):
				var keyTy = IrQueries.follow(params[0], symtab);
				switch (keyTy) {
					case TEnum(enumName, _):
						var en = symtab.findEnum(enumName);
						if (en != null && !PolicyQueries.isParameterlessEnum(en)) {
							ctx.error(SORTED_KEY_PAYLOAD_ENUM + ": " + enumName, span);
						}
					case _:
				}
			case TAbstract(fullName, params, _) if (params.length >= 1 && (fullName == "std.SortedSet" || fullName == "std.SortedSetBuilder" || fullName == "std.SortedMap" || fullName == "std.SortedMapBuilder")):
				var keyTy = IrQueries.follow(params[0], symtab);
				switch (keyTy) {
					case TEnum(enumName, _):
						var en = symtab.findEnum(enumName);
						if (en != null && !PolicyQueries.isParameterlessEnum(en)) {
							ctx.error(SORTED_KEY_PAYLOAD_ENUM + ": " + enumName, span);
						}
					case _:
				}
			case _:
		}
	}

	static function validateSortedKeyEnums(cls:IrClassDecl, symtab:IrSymtab, ctx:CompileContext):Void {
		function walk(e:IrExpr):Void {
			switch (e.kind) {
				case EVar(v, init):
					checkSortedKeyType(v.ty, symtab, ctx, e.span);
					if (init != null) walk(init);
					return;
				case _:
			}
			iterChildren(e, walk);
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			checkSortedKeyType(f.ty, symtab, ctx, f.span);
			if (f.init != null) walk(f.init);
			switch (f.kind) {
				case IFKMethod(fn):
					for (a in fn.args) checkSortedKeyType(a.ty, symtab, ctx, f.span);
					checkSortedKeyType(fn.retTy, symtab, ctx, f.span);
					if (fn.body != null) walk(fn.body);
				case _:
			}
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			checkSortedKeyType(sf.ty, symtab, ctx, sf.span);
			if (sf.init != null) walk(sf.init);
			switch (sf.kind) {
				case IFKMethod(fn):
					for (a in fn.args) checkSortedKeyType(a.ty, symtab, ctx, sf.span);
					checkSortedKeyType(fn.retTy, symtab, ctx, sf.span);
					if (fn.body != null) walk(fn.body);
				case _:
			}
			si = si + 1;
		}
	}

	static function validateStaticFnFieldCapture(cls:IrClassDecl, symtab:IrSymtab, ctx:CompileContext):Void {
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			switch (sf.kind) {
				case IFKVar(_, _):
					if (sf.init != null && sf.ty != null) {
						switch (IrQueries.follow(sf.ty, symtab)) {
							case TFn(_, _):
								if (staticFnInitCaptures(sf.init, symtab)) {
									ctx.error(STATIC_FN_CAPTURE + ": " + cls.fullName + "." + sf.name, sf.span);
								}
							case _:
						}
					}
				case _:
			}
			si = si + 1;
		}
	}

	static function staticFnInitCaptures(init:IrExpr, symtab:IrSymtab):Bool {
		var node = stripWrap(init);
		return switch (node.kind) {
			case EFunction(fn):
				if (fn.body == null) {
					return false;
				}
				var boundIds:Array<Int> = [];
				for (a in fn.args) {
					boundIds.push(a.id);
				}
				exprCapturesState(fn.body, boundIds, symtab);
			case _:
				false;
		};
	}

	static function exprCapturesState(e:Null<IrExpr>, boundIds:Array<Int>, symtab:IrSymtab):Bool {
		if (e == null) {
			return false;
		}
		var node = stripWrap(e);
		switch (node.kind) {
			case ELocal(v):
				return boundIds.indexOf(v.id) < 0;
			case EField(target, fieldName, true):
				var tNode = stripWrap(target);
				var clsName = switch (tNode.kind) {
					case ETypeExpr(n): n;
					case _: null;
				};
				if (clsName != null) {
					var sCls = symtab.findClass(clsName);
					if (sCls != null) {
						var sf = PolicyQueries.findStaticField(sCls, fieldName);
						if (sf != null && !sf.isFinal) {
							switch (sf.kind) {
								case IFKVar(_, isConst) if (!isConst):
									return true;
								case _:
							}
						}
					}
				}
				return false;
			case EVar(v, init):
				var bad = init != null && exprCapturesState(init, boundIds, symtab);
				boundIds.push(v.id);
				return bad;
			case EFunction(inner):
				var innerBound = boundIds.copy();
				for (a in inner.args) {
					innerBound.push(a.id);
				}
				return inner.body != null && exprCapturesState(inner.body, innerBound, symtab);
			case EBinOp(_, l, r):
				return exprCapturesState(l, boundIds, symtab) || exprCapturesState(r, boundIds, symtab);
			case EUnOp(_, _, op):
				return exprCapturesState(op, boundIds, symtab);
			case EField(t, _, false):
				return exprCapturesState(t, boundIds, symtab);
			case EArray(t, idx):
				return exprCapturesState(t, boundIds, symtab) || exprCapturesState(idx, boundIds, symtab);
			case ECall(callee, args):
				if (exprCapturesState(callee, boundIds, symtab)) return true;
				for (a in args) {
					if (exprCapturesState(a, boundIds, symtab)) return true;
				}
				return false;
			case ENew(_, _, args):
				for (a in args) {
					if (exprCapturesState(a, boundIds, symtab)) return true;
				}
				return false;
			case EBlock(stmts):
				var blockBound = boundIds.copy();
				for (s in stmts) {
					if (exprCapturesState(s, blockBound, symtab)) return true;
				}
				return false;
			case EIf(c, t, el):
				return exprCapturesState(c, boundIds, symtab) || exprCapturesState(t, boundIds, symtab) || (el != null && exprCapturesState(el, boundIds, symtab));
			case EWhile(c, b, _):
				return exprCapturesState(c, boundIds, symtab) || exprCapturesState(b, boundIds, symtab);
			case ERangeFor(iv, s, en, b):
				var bad = exprCapturesState(s, boundIds, symtab) || exprCapturesState(en, boundIds, symtab);
				var loopBound = boundIds.copy();
				loopBound.push(iv.id);
				return bad || exprCapturesState(b, loopBound, symtab);
			case ESwitch(subj, cases, def, _):
				if (exprCapturesState(subj, boundIds, symtab)) return true;
				for (cs in cases) {
					for (val in cs.values) {
						if (exprCapturesState(val, boundIds, symtab)) return true;
					}
					if (exprCapturesState(cs.body, boundIds, symtab)) return true;
				}
				return def != null && exprCapturesState(def, boundIds, symtab);
			case EReturn(val) | EThrow(val):
				return val != null && exprCapturesState(val, boundIds, symtab);
			case EArrayDecl(vals):
				for (v in vals) {
					if (exprCapturesState(v, boundIds, symtab)) return true;
				}
				return false;
			case EObjectDecl(_, fields):
				for (fl in fields) {
					if (exprCapturesState(fl.expr, boundIds, symtab)) return true;
				}
				return false;
			case ECast(inner, _, _) | EMeta(_, inner) | EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				return exprCapturesState(inner, boundIds, symtab);
			case ETry(body, catches):
				if (exprCapturesState(body, boundIds, symtab)) return true;
				for (ct in catches) {
					var cBound = boundIds.copy();
					cBound.push(ct.local.id);
					if (exprCapturesState(ct.body, cBound, symtab)) return true;
				}
				return false;
			case _:
				return false;
		}
		return false;
	}

	static function validateStringToolsHexInClass(cls:IrClassDecl, ctx:CompileContext):Void {
		function constIntOf(e:IrExpr):Null<Int> {
			return switch (stripWrap(e).kind) {
				case EConst(ICInt(v)): v;
				case EUnOp(UONeg, _, inner):
					switch (stripWrap(inner).kind) {
						case EConst(ICInt(v)): -v;
						case _: null;
					}
				case _: null;
			};
		}
		function walk(e:IrExpr):Void {
			switch (e.kind) {
				case ECall(callee, args) if (args.length >= 1 && args.length <= 2):
					switch (stripWrap(callee).kind) {
						case EField(target, "hex", true):
							switch (stripWrap(target).kind) {
								case ETypeExpr("StringTools"):
									var n = constIntOf(args[0]);
									if (n != null && n < 0) {
										ctx.error(STRINGTOOLS_HEX_NEGATIVE, args[0].span);
									}
									if (args.length == 2) {
										var digits = constIntOf(args[1]);
										if (digits != null && digits < 0) {
											ctx.error(STRINGTOOLS_HEX_NEGATIVE, args[1].span);
										}
									}
								case _:
							}
						case _:
					}
				case _:
			}
			iterChildren(e, walk);
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (f.init != null) {
				walk(f.init);
			}
			switch (f.kind) {
				case IFKMethod(fn) if (fn.body != null): walk(fn.body);
				case _:
			}
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (sf.init != null) {
				walk(sf.init);
			}
			switch (sf.kind) {
				case IFKMethod(fn) if (fn.body != null): walk(fn.body);
				case _:
			}
			si = si + 1;
		}
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(fn) if (fn.body != null): walk(fn.body);
				case _:
			}
		}
	}

	static function validateStdStringInClass(cls:IrClassDecl, symtab:IrSymtab, ctx:CompileContext):Void {
		function invalidateGuardKey(key:String, curGuarded:Array<String>):Void {
			var prefix = key + ".";
			var gi = curGuarded.length - 1;
			while (gi >= 0) {
				var existing = curGuarded[gi];
				if (existing == key || StringTools.startsWith(existing, prefix)) {
					curGuarded.splice(gi, 1);
				}
				gi = gi - 1;
			}
		}
		function invalidateAssignedGuards(node:IrExpr, curGuarded:Array<String>):Void {
			switch (node.kind) {
				case EBinOp(BOAssign, lhs, rhs):
					var lk = exprGuardKey(lhs);
					if (lk != null) {
						invalidateGuardKey(lk, curGuarded);
					}
					invalidateAssignedGuards(rhs, curGuarded);
				case EIf(cond, thenBranch, elseBranch):
					invalidateAssignedGuards(cond, curGuarded);
					invalidateAssignedGuards(thenBranch, curGuarded);
					if (elseBranch != null) invalidateAssignedGuards(elseBranch, curGuarded);
				case EWhile(cond, body, _):
					invalidateAssignedGuards(cond, curGuarded);
					invalidateAssignedGuards(body, curGuarded);
				case ERangeFor(_, start, end, body):
					invalidateAssignedGuards(start, curGuarded);
					invalidateAssignedGuards(end, curGuarded);
					invalidateAssignedGuards(body, curGuarded);
				case ESwitch(subj, cases, def, _):
					invalidateAssignedGuards(subj, curGuarded);
					for (cs in cases) {
						for (val in cs.values) invalidateAssignedGuards(val, curGuarded);
						invalidateAssignedGuards(cs.body, curGuarded);
					}
					if (def != null) invalidateAssignedGuards(def, curGuarded);
				case ETry(body, catches):
					invalidateAssignedGuards(body, curGuarded);
					for (ct in catches) invalidateAssignedGuards(ct.body, curGuarded);
				case EBlock(stmts):
					for (s in stmts) invalidateAssignedGuards(s, curGuarded);
				case EFunction(_):
				case _:
					iterChildren(node, function(child) {
						invalidateAssignedGuards(child, curGuarded);
					});
			}
		}
		function walkWith(e:IrExpr, guarded:Array<String>):Void {
			switch (e.kind) {
				case EBlock(stmts):
					var curGuarded = guarded.copy();
					var bi = 0;
					while (bi < stmts.length) {
						var st = stmts[bi];
						walkWith(st, curGuarded);
						invalidateAssignedGuards(st, curGuarded);
						switch (st.kind) {
							case EIf(cond, thenBranch, null) if (exprAlwaysExits(thenBranch)):
								collectNullGuardKeys(cond, false, curGuarded);
							case EIf(cond, thenBranch, elseBranch) if (elseBranch != null && exprAlwaysExits(thenBranch)):
								collectNullGuardKeys(cond, false, curGuarded);
							case EIf(cond, thenBranch, elseBranch) if (elseBranch != null && exprAlwaysExits(elseBranch)):
								collectNullGuardKeys(cond, true, curGuarded);
							case _:
						}
						bi = bi + 1;
					}
					return;
				case EIf(cond, thenBranch, elseBranch):
					walkWith(cond, guarded);
					var thenGuarded = guarded.copy();
					collectNullGuardKeys(cond, true, thenGuarded);
					walkWith(thenBranch, thenGuarded);
					if (elseBranch != null) {
						var elseGuarded = guarded.copy();
						collectNullGuardKeys(cond, false, elseGuarded);
						walkWith(elseBranch, elseGuarded);
					}
					return;
				case ECall(callee, args) if (args.length == 1):
					switch (stripWrap(callee).kind) {
						case EField(target, "string", true):
							switch (stripWrap(target).kind) {
								case ETypeExpr("Std"):
									if (PolicyQueries.stdStringCategory(args[0].ty, symtab) == IsNull) {
										var key = exprGuardKey(args[0]);
										if (key == null || guarded.indexOf(key) == -1) {
											ctx.error(STD_STRING_NULLABLE, args[0].span);
										}
									} else {
										if (cls.fullName != "runtime.SortedMapTable"
											&& cls.fullName != "runtime.SortedSetTable"
											&& !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
											validateStdStringType(args[0].ty, symtab, ctx, args[0].span, false);
										}
									}
								case _:
							}
						case _:
					}
				case _:
			}
			iterChildren(e, function(child) {
				walkWith(child, guarded);
			});
		}
		function walk(e:IrExpr):Void {
			walkWith(e, []);
		}
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(func) if (func.body != null): walk(func.body);
				case _:
			}
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (f.init != null) {
				walk(f.init);
			}
			switch (f.kind) {
				case IFKMethod(func) if (func.body != null): walk(func.body);
				case _:
			}
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (sf.init != null) {
				walk(sf.init);
			}
			switch (sf.kind) {
				case IFKMethod(func) if (func.body != null): walk(func.body);
				case _:
			}
			si = si + 1;
		}
	}

	// --- StaticFieldHelper ---

	public static function validatedStaticInitializer(
		field:IrField,
		declaringClass:Null<IrClassDecl>,
		symtab:IrSymtab,
		ctx:CompileContext
	):Null<IrExpr> {
		var init = field.init;
		if (init == null || isSanctionedStaticInit(init) || isSelfConstruction(field, declaringClass, symtab, init)) {
			return init;
		}
		var inlinedLiteral = extractInlinedLiteralInit(init);
		if (inlinedLiteral != null) {
			return inlinedLiteral;
		}
		if (field.isFinal && isNonEmptyArrayLiteral(init)) {
			if (arrayElementsAdmitted(init)) {
				return init;
			}
			ctx.error(STATIC_INVALID_ARGUMENT, field.span);
			return null;
		}
		if (field.isFinal && isConstruction(init)) {
			if (isPrivateSelfConstruction(declaringClass, symtab, init)) {
				ctx.error(STATIC_INVALID_INITIALIZER, field.span);
				return null;
			}
			if (!constructionArgumentsAdmitted(init)) {
				ctx.error(STATIC_INVALID_ARGUMENT, field.span);
				return null;
			}
			return init;
		}
		if (field.isFinal && declaringClass != null && declaringClass.classKind == CKTopLevel && isTopLevelFinalInit(init)) {
			return init;
		}
		ctx.error(field.isFinal ? STATIC_INVALID_FINAL_INITIALIZER : STATIC_INVALID_INITIALIZER, field.span);
		return null;
	}

	static function isTopLevelFinalInit(init:IrExpr):Bool {
		return switch (stripWrap(init).kind) {
			case ECall(callee, args):
				switch (stripWrap(callee).kind) {
					case EField(_, _, true): allArgsAdmitted(args);
					case _: false;
				}
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					if (!argumentAdmitted(fields[fi].expr)) {
						return false;
					}
					fi = fi + 1;
				}
				true;
			case _:
				false;
		};
	}

	public static function isSelfConstruction(
		field:IrField,
		declaringClass:Null<IrClassDecl>,
		symtab:IrSymtab,
		?init:IrExpr
	):Bool {
		if (declaringClass == null || !field.isFinal || hasInstanceFields(declaringClass)) {
			return false;
		}
		var actual = init != null ? init : field.init;
		if (actual == null) {
			return false;
		}
		return switch (stripWrap(actual).kind) {
			case ENew(constructedName, _, args) if (args.length == 0):
				var declaredName = switch (IrQueries.follow(field.ty, symtab)) {
					case TClass(fullName, _): fullName;
					case _: null;
				};
				declaredName != null && declaredName == declaringClass.fullName && constructedName == declaringClass.fullName;
			case _:
				false;
		};
	}

	public static function hasInstanceFields(cls:Null<IrClassDecl>):Bool {
		if (cls == null) {
			return false;
		}
		var i = 0;
		while (i < cls.fields.length) {
			switch (cls.fields[i].kind) {
				case IFKVar(_, _):
					return true;
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return false;
	}

	public static function hasSelfConstructionStatic(cls:Null<IrClassDecl>, symtab:IrSymtab):Bool {
		if (cls == null) {
			return false;
		}
		var i = 0;
		while (i < cls.statics.length) {
			if (isSelfConstruction(cls.statics[i], cls, symtab)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	public static function isConstruction(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripWrap(e).kind) {
			case ENew(_, _, _): true;
			case _: false;
		};
	}

	static function isPrivateSelfConstruction(declaringClass:Null<IrClassDecl>, symtab:IrSymtab, init:IrExpr):Bool {
		if (declaringClass == null) {
			return false;
		}
		return switch (stripWrap(init).kind) {
			case ENew(clsName, _, _):
				if (clsName != declaringClass.fullName) {
					false;
				} else {
					var cls = symtab.findClass(clsName);
					cls != null && cls.ctor != null && !cls.ctor.isPublic;
				}
			case _: false;
		};
	}

	static function constructionArgumentsAdmitted(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripWrap(e).kind) {
			case ENew(_, _, args): allArgsAdmitted(args);
			case _: false;
		};
	}

	static function allArgsAdmitted(args:Array<IrExpr>):Bool {
		var i = 0;
		while (i < args.length) {
			if (!argumentAdmitted(args[i])) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function argumentAdmitted(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripWrap(e).kind) {
			case EConst(ICNull) | EConst(ICBool(_)) | EConst(ICInt(_)) | EConst(ICFloat(_)) | EConst(ICString(_)):
				true;
			case EArrayDecl(elements):
				allArgsAdmitted(elements);
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					if (!argumentAdmitted(fields[fi].expr)) {
						return false;
					}
					fi = fi + 1;
				}
				true;
			case ENew(_, _, _):
				constructionArgumentsAdmitted(e);
			case EField(_, _, true):
				true;
			case EField(subject, _, false):
				argumentAdmitted(subject);
			case ECall(callee, args):
				switch (stripWrap(callee).kind) {
					case EField(_, _, true): allArgsAdmitted(args);
					case EField(subject, _, false): argumentAdmitted(subject) && allArgsAdmitted(args);
					case _: false;
				}
			case _:
				false;
		};
	}

	public static function isNonEmptyArrayLiteral(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripWrap(e).kind) {
			case EArrayDecl(elements): elements.length > 0;
			case _: false;
		};
	}

	static function arrayElementsAdmitted(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EArrayDecl(elements): allArgsAdmitted(elements);
			case _: false;
		};
	}

	public static function isIntLiteralArray(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripWrap(e).kind) {
			case EArrayDecl(elements) if (elements.length > 0):
				var i = 0;
				while (i < elements.length) {
					switch (stripWrap(elements[i]).kind) {
						case EConst(ICInt(_)):
						case _: return false;
					}
					i = i + 1;
				}
				true;
			case _: false;
		};
	}

	static function isStringLiteralConcat(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EConst(ICString(_)):
				true;
			case EBinOp(BOAdd, lhs, rhs):
				isStringLiteralConcat(lhs) && isStringLiteralConcat(rhs);
			case _:
				false;
		};
	}

	static function isConstantNumericInit(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EConst(ICInt(_)) | EConst(ICFloat(_)):
				true;
			case EUnOp(UONeg, false, inner):
				isConstantNumericInit(inner);
			case EBinOp(BOAdd | BOSub, lhs, rhs):
				isConstantNumericInit(lhs) && isConstantNumericInit(rhs);
			case _:
				false;
		};
	}

	public static function isSanctionedStaticInit(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EConst(ICNull) | EConst(ICBool(_)) | EConst(ICInt(_)) | EConst(ICFloat(_)) | EConst(ICString(_)):
				true;
			case EUnOp(UONeg, false, inner):
				isConstantNumericInit(inner);
			case EBinOp(BOAdd, lhs, rhs):
				(isStringLiteralConcat(lhs) && isStringLiteralConcat(rhs))
					|| (isConstantNumericInit(lhs) && isConstantNumericInit(rhs));
			case EBinOp(BOSub, lhs, rhs):
				isConstantNumericInit(lhs) && isConstantNumericInit(rhs);
			case EArrayDecl(elements):
				elements.length == 0;
			case EFunction(_):
				true;
			case _:
				false;
		};
	}

	/**
	 * Recognizes a pure inlined value-type abstract constructor block that
	 * assigns a sanctioned literal to `this` and yields `this`, returning the
	 * underlying literal expression.
	 */
	public static function extractInlinedLiteralInit(e:IrExpr):Null<IrExpr> {
		return switch (stripWrap(e).kind) {
			case EBlock(stmts) if (stmts.length == 4):
				switch ([stmts[0].kind, stmts[1].kind, stmts[2].kind, stmts[3].kind]) {
					case [
						EVar(thisVar, null),
						EVar(argVar, argInit),
						EBinOp(BOAssign, assignLhs, assignRhs),
						ELocal(retVar)
					] if (argInit != null && isSanctionedStaticInit(argInit) && retVar.id == thisVar.id):
						switch ([stripWrap(assignLhs).kind, stripWrap(assignRhs).kind]) {
							case [ELocal(lhsVar), ELocal(rhsVar)] if (lhsVar.id == thisVar.id && rhsVar.id == argVar.id):
								argInit;
							case _:
								null;
						}
					case _:
						null;
				}
			case EBlock(stmts) if (stmts.length == 3):
				switch ([stmts[0].kind, stmts[1].kind, stmts[2].kind]) {
					case [
						EVar(thisVar, null),
						EBinOp(BOAssign, assignLhs, assignRhs),
						ELocal(retVar)
					] if (isSanctionedStaticInit(assignRhs) && retVar.id == thisVar.id):
						switch (stripWrap(assignLhs).kind) {
							case ELocal(lhsVar) if (lhsVar.id == thisVar.id):
								assignRhs;
							case _:
								null;
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	public static function isNullInitializer(e:Null<IrExpr>):Bool {
		return e != null && isNullExpr(e);
	}

	public static function isConstStaticValue(field:IrField):Bool {
		if (!field.isFinal || !isScalarOrString(field.ty) || field.init == null) {
			return false;
		}
		return switch (stripWrap(field.init).kind) {
			case EConst(ICBool(_)) | EConst(ICInt(_)) | EConst(ICFloat(_)) | EConst(ICString(_)): true;
			case _: false;
		};
	}

	public static function isArrayType(ty:Null<IrType>, symtab:IrSymtab):Bool {
		if (ty == null) {
			return false;
		}
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, params): fullName == "Array" && params.length == 1;
			case _: false;
		};
	}

	public static function isReadOnlyArrayType(ty:Null<IrType>, symtab:IrSymtab):Bool {
		if (ty == null) {
			return false;
		}
		return switch (IrQueries.follow(ty, symtab)) {
			case TNull(inner): isReadOnlyArrayType(inner, symtab);
			case TClass(fullName, params):
				(fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1;
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isReadOnlyArrayType(params[0], symtab);
				} else {
					fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
				}
			case _: false;
		};
	}

	public static function arrayElementType(ty:Null<IrType>, symtab:IrSymtab):Null<IrType> {
		if (ty == null) {
			return null;
		}
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, params) if (fullName == "Array" && params.length == 1):
				params[0];
			case TAbstract(fullName, params, underlying) if (fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray"):
				if (params.length == 1) {
					params[0];
				} else {
					arrayElementType(underlying, symtab);
				}
			case _:
				null;
		};
	}

	public static function isContainerSourceType(ty:Null<IrType>, symtab:IrSymtab):Bool {
		if (ty == null) {
			return false;
		}
		return switch (IrQueries.follow(ty, symtab)) {
			case TNull(inner): isContainerSourceType(inner, symtab);
			case TClass(fullName, _):
				fullName == "Array" || fullName == "std.SortedMap" || fullName == "std.SortedSet";
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isContainerSourceType(params[0], symtab);
				} else {
					fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
				}
			case _: false;
		};
	}

	public static function isNullableType(ty:Null<IrType>, symtab:IrSymtab):Bool {
		if (ty == null) {
			return false;
		}
		return IrQueries.isNullable(ty, symtab);
	}

	public static function isStringType(ty:Null<IrType>, symtab:IrSymtab):Bool {
		if (ty == null) {
			return false;
		}
		return switch (IrQueries.follow(ty, symtab)) {
			case TString: true;
			case TClass(fullName, _): fullName == "String";
			case _: false;
		};
	}

	public static function isScalarOrString(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TInt(_) | TFloat(_) | TBool | TString: true;
			case TClass(fullName, _): fullName == "String";
			case _: false;
		};
	}

	// --- Shared structured IrExpr traversal & cloning helpers ---

	public static function cloneExpr(e:IrExpr, kind:IrExprKind):IrExpr {
		return {
			kind: kind,
			ty: e.ty,
			span: e.span,
			floatRole: e.floatRole,
			useMode: e.useMode
		};
	}

	public static function iterChildren(e:IrExpr, fn:IrExpr->Void):Void {
		switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
			case EArray(target, index):
				fn(target);
				fn(index);
			case EBinOp(_, lhs, rhs):
				fn(lhs);
				fn(rhs);
			case EUnOp(_, _, operand):
				fn(operand);
			case EField(target, _, _):
				fn(target);
			case ECall(callee, args):
				fn(callee);
				iterArray(args, fn);
			case ENew(_, _, args):
				iterArray(args, fn);
			case EFunction(func):
				var i = 0;
				while (i < func.args.length) {
					if (func.args[i].defaultExpr != null) {
						fn(func.args[i].defaultExpr);
					}
					i = i + 1;
				}
				if (func.body != null) {
					fn(func.body);
				}
			case EVar(_, init):
				if (init != null) {
					fn(init);
				}
			case EBlock(stmts):
				iterArray(stmts, fn);
			case EIf(cond, thenBranch, elseBranch):
				fn(cond);
				fn(thenBranch);
				if (elseBranch != null) {
					fn(elseBranch);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				fn(startExpr);
				fn(endExpr);
				fn(body);
			case EWhile(cond, body, _):
				fn(cond);
				fn(body);
			case ESwitch(subject, cases, defaultBody, _):
				fn(subject);
				var i = 0;
				while (i < cases.length) {
					iterArray(cases[i].values, fn);
					fn(cases[i].body);
					i = i + 1;
				}
				if (defaultBody != null) {
					fn(defaultBody);
				}
			case ETry(body, catches):
				fn(body);
				var i = 0;
				while (i < catches.length) {
					fn(catches[i].body);
					i = i + 1;
				}
			case EReturn(value):
				if (value != null) {
					fn(value);
				}
			case EThrow(value):
				fn(value);
			case ECast(inner, _, _):
				fn(inner);
			case EArrayDecl(elements):
				iterArray(elements, fn);
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					fn(fields[i].expr);
					i = i + 1;
				}
			case EMeta(_, inner):
				fn(inner);
			case EEnumIndex(inner):
				fn(inner);
			case EEnumParameter(inner, _, _, _):
				fn(inner);
		}
	}

	static function iterArray(items:Array<IrExpr>, fn:IrExpr->Void):Void {
		var i = 0;
		while (i < items.length) {
			fn(items[i]);
			i = i + 1;
		}
	}

	/**
	 * Returns direct child expressions of `e` in source order without closures.
	 */
	public static function childrenOf(e:IrExpr):Array<IrExpr> {
		var out:Array<IrExpr> = [];
		switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
			case EArray(target, index):
				out.push(target);
				out.push(index);
			case EBinOp(_, lhs, rhs):
				out.push(lhs);
				out.push(rhs);
			case EUnOp(_, _, operand):
				out.push(operand);
			case EField(target, _, _):
				out.push(target);
			case ECall(callee, args):
				out.push(callee);
				pushArray(out, args);
			case ENew(_, _, args):
				pushArray(out, args);
			case EFunction(func):
				var i = 0;
				while (i < func.args.length) {
					if (func.args[i].defaultExpr != null) {
						out.push(func.args[i].defaultExpr);
					}
					i = i + 1;
				}
				if (func.body != null) {
					out.push(func.body);
				}
			case EVar(_, init):
				if (init != null) {
					out.push(init);
				}
			case EBlock(stmts):
				pushArray(out, stmts);
			case EIf(cond, thenBranch, elseBranch):
				out.push(cond);
				out.push(thenBranch);
				if (elseBranch != null) {
					out.push(elseBranch);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				out.push(startExpr);
				out.push(endExpr);
				out.push(body);
			case EWhile(cond, body, _):
				out.push(cond);
				out.push(body);
			case ESwitch(subject, cases, defaultBody, _):
				out.push(subject);
				var i = 0;
				while (i < cases.length) {
					pushArray(out, cases[i].values);
					out.push(cases[i].body);
					i = i + 1;
				}
				if (defaultBody != null) {
					out.push(defaultBody);
				}
			case ETry(body, catches):
				out.push(body);
				var i = 0;
				while (i < catches.length) {
					out.push(catches[i].body);
					i = i + 1;
				}
			case EReturn(value):
				if (value != null) {
					out.push(value);
				}
			case EThrow(value):
				out.push(value);
			case ECast(inner, _, _):
				out.push(inner);
			case EArrayDecl(elements):
				pushArray(out, elements);
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					out.push(fields[i].expr);
					i = i + 1;
				}
			case EMeta(_, inner):
				out.push(inner);
			case EEnumIndex(inner):
				out.push(inner);
			case EEnumParameter(inner, _, _, _):
				out.push(inner);
		}
		return out;
	}

	static function pushArray(out:Array<IrExpr>, items:Array<IrExpr>):Void {
		var i = 0;
		while (i < items.length) {
			out.push(items[i]);
			i = i + 1;
		}
	}

	public static function mapChildren(e:IrExpr, fn:IrExpr->IrExpr):IrExpr {
		var nextKind:IrExprKind = switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
				e.kind;
			case EArray(target, index):
				EArray(fn(target), fn(index));
			case EBinOp(op, lhs, rhs):
				EBinOp(op, fn(lhs), fn(rhs));
			case EUnOp(op, isPostfix, operand):
				EUnOp(op, isPostfix, fn(operand));
			case EField(target, name, isStatic):
				EField(fn(target), name, isStatic);
			case ECall(callee, args):
				ECall(fn(callee), mapArray(args, fn));
			case ENew(clsName, typeParams, args):
				ENew(clsName, typeParams, mapArray(args, fn));
			case EFunction(func):
				var nextArgs:Array<IrVar> = [];
				var i = 0;
				while (i < func.args.length) {
					var a = func.args[i];
					nextArgs.push(a.defaultExpr != null ? cloneVarWithDefault(a, fn(a.defaultExpr)) : a);
					i = i + 1;
				}
				EFunction({
					args: nextArgs,
					retTy: func.retTy,
					body: func.body != null ? fn(func.body) : null,
					resultEscape: func.resultEscape,
					flowFrame: func.flowFrame,
					deferStack: func.deferStack,
					span: func.span
				});
			case EVar(v, init):
				EVar(v, init != null ? fn(init) : null);
			case EBlock(stmts):
				EBlock(mapArray(stmts, fn));
			case EIf(cond, thenBranch, elseBranch):
				EIf(fn(cond), fn(thenBranch), elseBranch != null ? fn(elseBranch) : null);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				ERangeFor(iterVar, fn(startExpr), fn(endExpr), fn(body));
			case EWhile(cond, body, isDoWhile):
				EWhile(fn(cond), fn(body), isDoWhile);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				var nextCases:Array<IrSwitchCase> = [];
				var i = 0;
				while (i < cases.length) {
					var c = cases[i];
					nextCases.push({
						values: mapArray(c.values, fn),
						body: fn(c.body),
						span: c.span
					});
					i = i + 1;
				}
				ESwitch(fn(subject), nextCases, defaultBody != null ? fn(defaultBody) : null, isExhaustive);
			case ETry(body, catches):
				var nextCatches:Array<IrCatch> = [];
				var i = 0;
				while (i < catches.length) {
					var c = catches[i];
					nextCatches.push({
						local: c.local,
						body: fn(c.body),
						span: c.span
					});
					i = i + 1;
				}
				ETry(fn(body), nextCatches);
			case EReturn(value):
				EReturn(value != null ? fn(value) : null);
			case EThrow(value):
				EThrow(fn(value));
			case ECast(inner, targetTy, castKind):
				ECast(fn(inner), targetTy, castKind);
			case EArrayDecl(elements):
				EArrayDecl(mapArray(elements, fn));
			case EObjectDecl(typeId, fields):
				var nextFields:Array<IrObjectField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					nextFields.push({
						name: f.name,
						expr: fn(f.expr),
						span: f.span
					});
					i = i + 1;
				}
				EObjectDecl(typeId, nextFields);
			case EMeta(meta, inner):
				EMeta(meta, fn(inner));
			case EEnumIndex(inner):
				EEnumIndex(fn(inner));
			case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
				EEnumParameter(fn(inner), enumFullName, ctorName, paramIndex);
		};
		return cloneExpr(e, nextKind);
	}

	static function mapArray(items:Array<IrExpr>, fn:IrExpr->IrExpr):Array<IrExpr> {
		var out:Array<IrExpr> = [];
		var i = 0;
		while (i < items.length) {
			out.push(fn(items[i]));
			i = i + 1;
		}
		return out;
	}

	public static function cloneVarWithDefault(v:IrVar, defaultExpr:IrExpr):IrVar {
		return {
			id: v.id,
			name: v.name,
			ty: v.ty,
			isMutable: v.isMutable,
			isInout: v.isInout,
			isCaptured: v.isCaptured,
			floatRole: v.floatRole,
			useMode: v.useMode,
			span: v.span,
			isOptional: v.isOptional,
			defaultExpr: defaultExpr,
			ownership: v.ownership,
			nonEscapingMut: v.nonEscapingMut
		};
	}
}

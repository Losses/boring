package brbr.targets.ts.lower;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrUnOp;
import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.passes.IntLitNormPass;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;

/**
 * Lowers structured BIR expressions (`bir.IrExpr`) into TypeScript two-layer
 * Target AST expressions (`TExpr<TsStmtExt, TsExprExt, TsTyExt>`).
 *
 * Strictly zero string rendering; decoupled via `lowerExpr`, `lowerType`, and
 * `ownership:SymbolOwnershipTable` callbacks.
 */
class TsLowerExpr {
	static var activeEscapeThis:Bool = false;

	public static function setEscapeThis(escape:Bool):Void {
		activeEscapeThis = escape;
	}

	public static function getEscapeThis():Bool {
		return activeEscapeThis;
	}

	static var activeWidenedLocals:Array<String> = [];

	static var activeInoutLocals:Array<String> = [];

	static var activeInoutIds:Array<Int> = [];

	static var shadowedInoutNames:Array<String> = [];

	static var inoutSlotCounter:Int = 0;

	static var prevTmpCounter:Int = 0;

	static var activeBeepFloatRoleMode:Bool = false;

	public static function setBeepFloatRoleMode(enabled:Bool):Bool {
		var prev = activeBeepFloatRoleMode;
		activeBeepFloatRoleMode = enabled;
		return prev;
	}

	public static function getInoutLocals():Array<String> {
		return activeInoutLocals;
	}

	public static function setInoutLocals(names:Array<String>):Void {
		activeInoutLocals = names;
	}

	public static function getInoutIds():Array<Int> {
		return activeInoutIds;
	}

	public static function setInoutIds(ids:Array<Int>):Void {
		activeInoutIds = ids;
	}

	public static function getShadowedInoutNames():Array<String> {
		return shadowedInoutNames;
	}

	public static function setShadowedInoutNames(names:Array<String>):Void {
		shadowedInoutNames = names;
	}

	public static function shadowInoutName(name:String):Void {
		var i = 0;
		while (i < shadowedInoutNames.length) {
			if (shadowedInoutNames[i] == name) return;
			i = i + 1;
		}
		shadowedInoutNames.push(name);
	}

	public static function isShadowedInoutName(name:String):Bool {
		var i = 0;
		while (i < shadowedInoutNames.length) {
			if (shadowedInoutNames[i] == name) return true;
			i = i + 1;
		}
		return false;
	}

	public static function resetInoutSlotCounter():Void {
		inoutSlotCounter = 0;
		prevTmpCounter = 0;
	}

	public static function isInoutLocal(name:String):Bool {
		var i = 0;
		while (i < activeInoutLocals.length) {
			if (activeInoutLocals[i] == name) return true;
			i = i + 1;
		}
		return false;
	}

	public static function isInoutVar(v:bir.IrAst.IrVar):Bool {
		if (v.isInout) return true;
		var i = 0;
		while (i < activeInoutIds.length) {
			if (activeInoutIds[i] == v.id) return true;
			i = i + 1;
		}
		if (isShadowedInoutName(v.name)) return false;
		return activeInoutIds.length == 0 && isInoutLocal(v.name);
	}

	public static function setWidenedLocals(names:Array<String>):Void {
		activeWidenedLocals = names;
	}

	public static function getWidenedLocals():Array<String> {
		return activeWidenedLocals;
	}

	public static function markWidenedLocal(name:String):Void {
		var i = 0;
		while (i < activeWidenedLocals.length) {
			if (activeWidenedLocals[i] == name) return;
			i = i + 1;
		}
		activeWidenedLocals.push(name);
	}

	public static function blockDeclaresThisLocal(stmts:Array<IrExpr>):Bool {
		var i = 0;
		while (i < stmts.length) {
			var cur = stmts[i];
			while (true) {
				switch (cur.kind) {
					case EMeta(_, inner): cur = inner;
					case _: break;
				}
			}
			switch (cur.kind) {
				case EVar(v, _) if (v.name == "this"):
					return true;
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	public static function isWidenedLocal(name:String):Bool {
		var i = 0;
		while (i < activeWidenedLocals.length) {
			if (activeWidenedLocals[i] == name) return true;
			i = i + 1;
		}
		return false;
	}

	/**
	 * Dispatches a BIR expression node to its corresponding TypeScript AST
	 * lowering helper.
	 */
	public static function lower(
		expr:IrExpr,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>,
		ownership:SymbolOwnershipTable,
		?lowerBlockStmts:IrExpr->Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		?view:IrView
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (expr.kind) {
			case EConst(c):
				lowerConst(c, expr.ty, expr.floatRole, expr.span, lowerType);
			case ELocal(v):
				var localName = (v.name == "this" && activeEscapeThis) ? "_this" : v.name;
				var ident = CoreAst.mkExpr(EIdent(localName), lowerType(expr.ty), expr.span);
				if (isInoutVar(v)) {
					var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), expr.span);
					CoreAst.mkExpr(EIndex(ident, zero), lowerType(expr.ty), expr.span);
				} else {
					ident;
				}
			case ETypeExpr(fullName):
				CoreAst.mkExpr(EIdent(resolveTypeName(fullName, ownership)), lowerType(expr.ty), expr.span);
			case EUnOp(op, isPostfix, operand):
				lowerUnOp(op, isPostfix, operand, expr.ty, expr.floatRole, expr.span, lowerExpr, lowerType);
			case EBinOp(op, lhs, rhs):
				lowerBinOp(op, lhs, rhs, expr.ty, expr.floatRole, expr.span, lowerExpr, lowerType, view);
			case ECast(inner, targetTy, castKind):
				lowerCast(inner, targetTy, castKind, expr.span, lowerExpr, lowerType);
			case ECall(callee, args):
				var isOptSome = args.length == 1 && switch (callee.kind) {
					case EField(t, "Some", true):
						switch (t.kind) {
							case ETypeExpr("Option" | "std.Option"): true;
							case _: false;
						};
					case _: false;
				};
				if (isOptSome) {
					lowerExpr(args[0]);
				} else {
					lowerCall(callee, args, expr.ty, expr.span, lowerExpr, lowerType, ownership, view);
				}
			case ENew(classFullName, typeParams, args):
				lowerNew(classFullName, typeParams, args, expr.ty, expr.span, lowerExpr, lowerType, ownership, view);
			case EField(target, fieldName, isStatic):
				if (isStatic && fieldName == "None") {
					switch (target.kind) {
						case ETypeExpr("Option" | "std.Option"):
							return CoreAst.mkExpr(EIdent("null"), lowerType(expr.ty), expr.span);
						case _:
					}
				}
				if (isStatic && view != null) {
					switch (target.kind) {
						case ETypeExpr(modName) if (view.getModuleDataTable(modName, fieldName) != null):
							return CoreAst.mkExpr(EIdent(fieldName), lowerType(expr.ty), expr.span);
						case _:
					}
				}
				lowerField(target, fieldName, isStatic, expr.ty, expr.span, lowerExpr, lowerType, ownership, view);
			case EArray(target, index):
				lowerArray(target, index, expr.ty, expr.span, lowerExpr, lowerType);
			case EArrayDecl(elements):
				lowerArrayDecl(elements, expr.ty, expr.span, lowerExpr, lowerType);
			case EObjectDecl(_, fields):
				lowerObjectDecl(fields, expr.ty, expr.span, lowerExpr, lowerType);
			case EIf(cond, thenBranch, elseBranch):
				lowerIfExpr(cond, thenBranch, elseBranch, expr.ty, expr.span, lowerExpr, lowerType);
			case EMeta(_, inner):
				lowerExpr(inner);
			case EEnumIndex(target):
				var lowered = lowerExpr(target);
				var isOptTarget = switch (target.ty) {
					case TEnum("Option" | "std.Option", _): true;
					case _: false;
				};
				if (isResultType(target.ty)) {
					var okField = CoreAst.mkExpr(EField(lowered, "ok"), CoreAst.boolType(), expr.span);
					var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), expr.span);
					var one = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), TTyScalar(TSInt32), expr.span);
					CoreAst.mkExpr(ECond(okField, zero, one), lowerType(expr.ty), expr.span);
				} else if (isOptTarget) {
					var isNull = CoreAst.mkExpr(EExt(TERelNullEq(lowered, false)), CoreAst.boolType(), expr.span);
					var someLit = CoreAst.mkExpr(ELit(TLString("Some")), CoreAst.stringType(), expr.span);
					var noneLit = CoreAst.mkExpr(ELit(TLString("None")), CoreAst.stringType(), expr.span);
					CoreAst.mkExpr(ECond(isNull, noneLit, someLit), CoreAst.stringType(), expr.span);
				} else {
					var isNullish = isNullableIrType(target.ty) || switch (lowered.kind) {
						case EExt(TENullishCoalesce(_, {kind: ELit(TLNull)})): true;
						case _: false;
					};
					isNullish
						? CoreAst.mkExpr(EExt(TEOptionalChain(lowered, "tag")), lowerType(expr.ty), expr.span)
						: CoreAst.mkExpr(EField(lowered, "tag"), lowerType(expr.ty), expr.span);
				}
			case EEnumParameter(target, enumFullName, ctorName, paramIndex):
				var lowered = lowerExpr(target);
				if (enumFullName == "std.Result.Result" || enumFullName == "std.Result" || enumFullName == "Result") {
					var isErr = ctorName == "Err" || (ctorName == "" && paramIndex == 1);
					var resField = isErr ? "error" : "value";
					var paramTy = switch (target.ty) {
						case TEnum(_, rArgs) if (rArgs.length >= 2): lowerType(rArgs[isErr ? 1 : 0]);
						case TAbstract(_, rArgs, _) if (rArgs.length >= 2): lowerType(rArgs[isErr ? 1 : 0]);
						case _: lowerType(expr.ty);
					};
					var narrowTy = TTyExt(TTRecordType([{name: resField, ty: paramTy, isOptional: false, isReadOnly: true}]));
					var castExpr = CoreAst.mkExpr(ECast(lowered, narrowTy, TCDowncast), narrowTy, expr.span);
					CoreAst.mkExpr(EField(castExpr, resField), paramTy, expr.span);
				} else if (enumFullName == "Option" || enumFullName == "std.Option") {
					CoreAst.mkExpr(EExt(TENonNullAssert(lowered)), lowerType(expr.ty), expr.span);
				} else {
					var fieldName = resolveEnumFieldName(view, enumFullName, ctorName, paramIndex);
					if (ctorName != "" && fieldName != null) {
						var narrowTy = TTyExt(TTRecordType([{name: fieldName, ty: lowerType(expr.ty), isOptional: false, isReadOnly: false}]));
						var castExpr = CoreAst.mkExpr(ECast(lowered, narrowTy, TCDowncast), narrowTy, expr.span);
						CoreAst.mkExpr(EField(castExpr, fieldName), lowerType(expr.ty), expr.span);
					} else {
						CoreAst.mkExpr(EField(lowered, fieldName != null ? fieldName : "_" + Std.string(paramIndex)), lowerType(expr.ty), expr.span);
					}
				}
			case EFunction(func):
				var params:Array<TParam<TsTyExt>> = [];
				var paramNames:Array<String> = [];
				var nextInoutNames:Array<String> = [];
				var nextInoutIds:Array<Int> = [];
				var i = 0;
				while (i < func.args.length) {
					var a = func.args[i];
					paramNames.push(a.name);
					var aTy = lowerType(a.ty);
					params.push({
						name: a.name,
						label: null,
						ty: a.isInout ? TTyTuple([aTy]) : aTy,
						isMutable: a.isMutable,
						isOptional: a.isOptional == true,
						isInout: a.isInout,
						span: a.span
					});
					i = i + 1;
				}
				var prevInoutNames = activeInoutLocals;
				var prevInoutIds = activeInoutIds;
				var prevShadowed = shadowedInoutNames;
				var ki = 0;
				while (ki < prevInoutNames.length) {
					var nm = prevInoutNames[ki];
					if (paramNames.indexOf(nm) < 0) {
						nextInoutNames.push(nm);
					}
					ki = ki + 1;
				}
				var kid = 0;
				while (kid < prevInoutIds.length) {
					nextInoutIds.push(prevInoutIds[kid]);
					kid = kid + 1;
				}
				var nextShadowed = prevShadowed.copy();
				var si = 0;
				while (si < func.args.length) {
					var fa = func.args[si];
					if (fa.isInout) {
						nextInoutNames.push(fa.name);
						nextInoutIds.push(fa.id);
						nextShadowed.remove(fa.name);
					} else if (nextShadowed.indexOf(fa.name) < 0) {
						nextShadowed.push(fa.name);
					}
					si = si + 1;
				}
				activeInoutLocals = nextInoutNames;
				activeInoutIds = nextInoutIds;
				shadowedInoutNames = nextShadowed;
				var prevRetIrType = TsLowerControlAndDecl.getActiveRetIrType();
				TsLowerControlAndDecl.setActiveRetIrType(func.retTy);
				var retTy = lowerType(func.retTy);
				var defaultInitStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				var di = 0;
				while (di < func.args.length) {
					var da = func.args[di];
					if (da.isOptional == true && da.defaultExpr != null) {
						var daTy = lowerType(da.ty);
						var daIdent = CoreAst.mkExpr(EIdent(da.name), daTy, da.span);
						var undefIdent = CoreAst.mkExpr(EIdent("undefined"), daTy, da.span);
						var eqCond = CoreAst.mkExpr(EBinary(TBEq, daIdent, undefIdent), CoreAst.boolType(), da.span);
						var assignDefault = SAssign(daIdent, null, lowerExpr(da.defaultExpr), da.span);
						defaultInitStmts.push(SIf(eqCond, [assignDefault], null, da.span));
					}
					di = di + 1;
				}
				var body:TLambdaBody<TsStmtExt, TsExprExt, TsTyExt> = if (func.body == null) {
					TLBBlock(defaultInitStmts);
				} else if (lowerBlockStmts != null) {
					TLBBlock(defaultInitStmts.concat(lowerBlockStmts(func.body)));
				} else if (defaultInitStmts.length > 0) {
					defaultInitStmts.push(SReturn(lowerExpr(func.body), func.body.span));
					TLBBlock(defaultInitStmts);
				} else {
					TLBExpr(lowerExpr(func.body));
				};
				TsLowerControlAndDecl.setActiveRetIrType(prevRetIrType);
				activeInoutLocals = prevInoutNames;
				activeInoutIds = prevInoutIds;
				shadowedInoutNames = prevShadowed;
				CoreAst.mkExpr(ELambda(params, retTy, body), lowerType(expr.ty), expr.span);
			case EBlock(stmts):
				if (stmts.length == 0) {
					CoreAst.mkExpr(EIdent("undefined"), lowerType(expr.ty), expr.span);
				} else if (stmts.length == 1) {
					lowerExpr(stmts[0]);
				} else {
					var escapeThis = blockDeclaresThisLocal(stmts);
					var prevEscapeThis = activeEscapeThis;
					if (escapeThis) {
						activeEscapeThis = true;
					}
					var bodyStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var i = 0;
					while (i < stmts.length - 1) {
						var isSelfShadow = switch (stmts[i].kind) {
							case EVar(v, init) if (init != null):
								switch (init.kind) {
									case ELocal(iv): iv.name == v.name;
									case _: false;
								}
							case _: false;
						};
						if (!isSelfShadow) {
							if (lowerBlockStmts != null) {
								var sub = lowerBlockStmts(stmts[i]);
								for (ss in sub) bodyStmts.push(ss);
							} else {
								bodyStmts.push(SExpr(lowerExpr(stmts[i]), stmts[i].span));
							}
						}
						i = i + 1;
					}
					var tail = lowerExpr(stmts[stmts.length - 1]);
					if (escapeThis) {
						activeEscapeThis = prevEscapeThis;
					}
					CoreAst.mkExpr(EBlockExpr(bodyStmts, tail), lowerType(expr.ty), expr.span);
				}
			case EVar(v, init):
				var initExpr = init != null ? lowerExpr(init) : null;
				var varName = (v.name == "this") ? "_this" : v.name;
				CoreAst.mkExpr(
					EBlockExpr(
						[SLocal(varName, lowerType(v.ty), TMVar, initExpr, expr.span)],
						null
					),
					lowerType(expr.ty),
					expr.span
				);
			case ESwitch(subj, cases, defaultBody, _):
				lowerSwitchExpr(subj, cases, defaultBody, expr.ty, expr.span, lowerExpr, lowerType, lowerBlockStmts, view);
			case ERangeFor(_, _, _, _) | EWhile(_, _, _) | ETry(_, _) | EReturn(_) | EBreak | EContinue | EThrow(_):
				if (lowerBlockStmts != null) {
					CoreAst.mkExpr(EBlockExpr(lowerBlockStmts(expr), null), lowerType(expr.ty), expr.span);
				} else {
					CoreAst.mkExpr(EIdent("undefined"), lowerType(expr.ty), expr.span);
				}
		};
	}

	static function resolveEnumFieldName(
		view:Null<IrView>,
		enumFullName:String,
		ctorName:String,
		paramIndex:Int
	):Null<String> {
		if (view == null) {
			return null;
		}
		var en = view.getEnum(enumFullName);
		if (en == null) {
			return null;
		}
		var ci = 0;
		while (ci < en.ctors.length) {
			var ctor = en.ctors[ci];
			if (ctor.name == ctorName && paramIndex >= 0 && paramIndex < ctor.args.length) {
				var name = ctor.args[paramIndex].name;
				if (name == "kind") return "kind_";
				if (name == "tag") return "tag_";
				return name;
			}
			ci = ci + 1;
		}
		return null;
	}

	static function resolveEnumCtorNameByIndex(
		view:Null<IrView>,
		enumTy:IrType,
		idx:Int
	):Null<String> {
		if (view == null) {
			return null;
		}
		var enumName:Null<String> = switch (enumTy) {
			case TEnum(fn, _): fn;
			case TNull(inner):
				switch (inner) {
					case TEnum(fn, _): fn;
					case _: null;
				}
			case _: null;
		};
		if (enumName == null) {
			return null;
		}
		var en = view.getEnum(enumName);
		if (en != null && idx >= 0 && idx < en.ctors.length) {
			return en.ctors[idx].name;
		}
		return null;
	}

	static function unwrapResultEnumIndexTarget(expr:IrExpr):Null<IrExpr> {
		return switch (expr.kind) {
			case EEnumIndex(inner) if (isResultType(inner.ty)): inner;
			case EMeta(_, inner): unwrapResultEnumIndexTarget(inner);
			case _: null;
		};
	}

	static function resolveEnumIndexComparison(
		enumIdxExpr:IrExpr,
		intExpr:IrExpr,
		view:Null<IrView>
	):Null<String> {
		if (view == null) {
			return null;
		}
		var targetTy:Null<IrType> = switch (enumIdxExpr.kind) {
			case EEnumIndex(inner): inner.ty;
			case EMeta(_, inner):
				switch (inner.kind) {
					case EEnumIndex(ei): ei.ty;
					case _: null;
				}
			case _: null;
		};
		if (targetTy == null) {
			return null;
		}
		targetTy = switch (enumIdxExpr.kind) {
			case EEnumIndex(inner):
				switch (inner.kind) {
					case EEnumParameter(resTarget, enumFullName, ctorName, paramIndex) if (enumFullName == "std.Result.Result" || enumFullName == "std.Result" || enumFullName == "Result"):
						var isErr = ctorName == "Err" || (ctorName == "" && paramIndex == 1);
						switch (resTarget.ty) {
							case TEnum(_, rArgs) if (rArgs.length >= 2): rArgs[isErr ? 1 : 0];
							case TAbstract(_, rArgs, _) if (rArgs.length >= 2): rArgs[isErr ? 1 : 0];
							case _: targetTy;
						}
					case _: targetTy;
				}
			case _: targetTy;
		};
		var idxVal:Null<Int> = switch (intExpr.kind) {
			case EConst(ICInt(i)): i;
			case EMeta(_, inner):
				switch (inner.kind) {
					case EConst(ICInt(i)): i;
					case _: null;
				}
			case _: null;
		};
		if (idxVal == null) {
			return null;
		}
		return resolveEnumCtorNameByIndex(view, targetTy, idxVal);
	}

	static function lowerSwitchExpr(
		subject:IrExpr,
		cases:Array<bir.IrAst.IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>,
		lowerBlockStmts:Null<IrExpr->Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>>,
		view:Null<IrView>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var outTy = lowerType(ty);
		var isVoidOut = switch (outTy) {
			case TTyScalar(TSVoid): true;
			case TTyExt(TTRecordType(fs)) if (fs.length == 0): true;
			case _: false;
		};
		var isEnumIndexSubj = switch (subject.kind) {
			case EEnumIndex(_): true;
			case _: false;
		};
		var enumTargetTy:Null<IrType> = switch (subject.kind) {
			case EEnumIndex(inner): inner.ty;
			case _: null;
		};
		var loweredSubj = lowerExpr(subject);

		var makeRetBody = function(body:IrExpr):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
			var cur = body;
			while (true) {
				switch (cur.kind) {
					case EMeta(_, inner): cur = inner;
					case _: break;
				}
			}
			var pushRet = function(stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>, e:TExpr<TsStmtExt, TsExprExt, TsTyExt>, sp:IrSpan):Void {
				if (isVoidOut) {
					switch (e.kind) {
						case ERecordLit(_, fs) if (fs.length == 0):
							stmts.push(SReturn(null, sp));
						case EExt(TEInlineObjectLit(fs)) if (fs.length == 0):
							stmts.push(SReturn(null, sp));
						case _:
							stmts.push(SReturn(e, sp));
					}
				} else {
					stmts.push(SReturn(e, sp));
				}
			};
			var stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
			switch (cur.kind) {
				case EBlock(items) if (items.length > 0):
					var i = 0;
					while (i < items.length - 1) {
						if (lowerBlockStmts != null) {
							for (ss in lowerBlockStmts(items[i])) stmts.push(ss);
						} else {
							stmts.push(SExpr(lowerExpr(items[i]), items[i].span));
						}
						i = i + 1;
					}
					var last = items[items.length - 1];
					while (true) {
						switch (last.kind) {
							case EMeta(_, inner): last = inner;
							case _: break;
						}
					}
					var lastLowered = lowerExpr(last);
					switch (lastLowered.kind) {
						case EBlockExpr(innerStmts, tail):
							for (ins in innerStmts) stmts.push(ins);
							if (tail != null) {
								pushRet(stmts, tail, last.span);
							}
						case _:
							pushRet(stmts, lastLowered, last.span);
					}
				case _:
					pushRet(stmts, lowerExpr(cur), cur.span);
			}
			return stmts;
		};

		var arms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var defaultStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = defaultBody != null ? makeRetBody(defaultBody) : null;
		var checkedEnumTy = enumTargetTy != null ? enumTargetTy : subject.ty;
		var isLoweredResult = switch (lowerType(checkedEnumTy)) {
			case TTyResult(_, _): true;
			case _: isResultType(checkedEnumTy);
		};
		if (isLoweredResult) {
			var okBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var errBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var rci = 0;
			while (rci < cases.length) {
				var rc = cases[rci];
				var rbs = makeRetBody(rc.body);
				if (rc.values.length == 0) {
					defaultStmts = rbs;
				} else {
					var rvi = 0;
					while (rvi < rc.values.length) {
						var rv = rc.values[rvi];
						var riv = switch (rv.kind) {
							case EEnumIndex(ev): ev;
							case _: rv;
						};
						var isOk:Null<Bool> = switch (riv.kind) {
							case EConst(ICInt(0)): true;
							case EConst(ICInt(1)): false;
							case _:
								switch (riv.kind) {
									case EConst(ICString("Ok")): true;
									case EConst(ICString("Err")): false;
									case _: null;
								}
						};
						if (isOk == true) {
							okBody = rbs;
						} else if (isOk == false) {
							errBody = rbs;
						} else {
							defaultStmts = rbs;
						}
						rvi = rvi + 1;
					}
				}
				rci = rci + 1;
			}
			var resSubj = switch (subject.kind) {
				case EEnumIndex(inner): lowerExpr(inner);
				case _: loweredSubj;
			};
			var okCheck = CoreAst.mkExpr(EField(resSubj, "ok"), CoreAst.boolType(), span);
			var resStmt:TStmt<TsStmtExt, TsExprExt, TsTyExt> = if (okBody != null && errBody != null) {
				SIf(okCheck, okBody, errBody, span);
			} else if (okBody != null) {
				SIf(okCheck, okBody, defaultStmts, span);
			} else if (errBody != null) {
				var notOk = CoreAst.mkExpr(EUnary(TUNot, okCheck), CoreAst.boolType(), span);
				SIf(notOk, errBody, defaultStmts, span);
			} else if (defaultStmts != null) {
				SBlock(defaultStmts, span);
			} else {
				SBlock([], span);
			};
			return CoreAst.mkExpr(EBlockExpr([resStmt], null), outTy, span);
		}
		var isOptionSwitch = isOptionType(checkedEnumTy);
		if (!isOptionSwitch && cases.length > 0 && cases.length <= 2) {
			var sawSomeOrNone = false;
			var allSomeOrNone = true;
			for (oc in cases) {
				if (oc.values.length == 0) continue;
				for (ov in oc.values) {
					switch (ov.kind) {
						case EConst(ICString("Some")) | EConst(ICString("None")): sawSomeOrNone = true;
						case _: allSomeOrNone = false;
					}
				}
			}
			isOptionSwitch = sawSomeOrNone && allSomeOrNone;
		}
		if (isOptionSwitch) {
			var someBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var noneBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			for (oc in cases) {
				var obs = makeRetBody(oc.body);
				if (oc.values.length == 0) {
					defaultStmts = obs;
				} else {
					for (ov in oc.values) {
						var oiv = switch (ov.kind) {
							case EEnumIndex(ev): ev;
							case _: ov;
						};
						switch (oiv.kind) {
							case EConst(ICString("Some")) | EConst(ICInt(0)): someBody = obs;
							case EConst(ICString("None")) | EConst(ICInt(1)): noneBody = obs;
							case _: defaultStmts = obs;
						}
					}
				}
			}
			var optSubj = switch (subject.kind) {
				case EEnumIndex(inner): lowerExpr(inner);
				case _: loweredSubj;
			};
			var someCheck = CoreAst.mkExpr(EBinary(TBNotEq, optSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), span)), CoreAst.boolType(), span);
			var optStmt:TStmt<TsStmtExt, TsExprExt, TsTyExt> = if (someBody != null && noneBody != null) {
				SIf(someCheck, someBody, noneBody, span);
			} else if (someBody != null) {
				SIf(someCheck, someBody, defaultStmts, span);
			} else if (noneBody != null) {
				var isNoneCheck = CoreAst.mkExpr(EBinary(TBEq, optSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), span)), CoreAst.boolType(), span);
				SIf(isNoneCheck, noneBody, defaultStmts, span);
			} else if (defaultStmts != null) {
				SBlock(defaultStmts, span);
			} else {
				SBlock([], span);
			};
			return CoreAst.mkExpr(EBlockExpr([optStmt], null), outTy, span);
		}
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var bodyStmts = makeRetBody(c.body);
			if (c.values.length == 0) {
				defaultStmts = bodyStmts;
			} else {
				var vi = 0;
				while (vi < c.values.length) {
					var v = c.values[vi];
					var isNullWildcard = switch (v.kind) {
						case EConst(ICNull): true;
						case ELocal(_): isEnumIndexSubj;
						case _: false;
					};
					if (isNullWildcard) {
						defaultStmts = bodyStmts;
					} else {
						var armTag:Null<String> = null;
						var patExpr:TExpr<TsStmtExt, TsExprExt, TsTyExt> = if (isEnumIndexSubj && enumTargetTy != null) {
							var innerVal = switch (v.kind) {
								case EEnumIndex(ev): ev;
								case _: v;
							};
							switch (innerVal.kind) {
								case EConst(ICInt(idx)):
									var ctorName = resolveEnumCtorNameByIndex(view, enumTargetTy, idx);
									if (ctorName != null) {
										armTag = ctorName;
										CoreAst.mkExpr(ELit(TLString(ctorName)), CoreAst.stringType(), v.span);
									} else {
										lowerExpr(innerVal);
									}
								case _:
									lowerExpr(v);
							}
						} else {
							lowerExpr(v);
						};
						var armBody = (armTag != null && c.values.length > 1)
							? makeRetBody(TsLowerControlAndDecl.rewriteOrCaseBodyForTag(c.body, armTag, null, null, TsLowerControlAndDecl.extractSwitchSubjectId(subject)))
							: bodyStmts;
						arms.push({pattern: PLit(patExpr), guard: null, body: armBody});
					}
					vi = vi + 1;
				}
			}
			ci = ci + 1;
		}
		var isTaggedEnumSubj = !isEnumIndexSubj && switch (checkedEnumTy) {
			case TEnum(_, _): true;
			case TNull(TEnum(_, _)): true;
			case _: false;
		};
		var swSubj = if (isTaggedEnumSubj) {
			var isNullish = isNullableIrType(checkedEnumTy) || switch (loweredSubj.kind) {
				case EExt(TENullishCoalesce(_, {kind: ELit(TLNull)})): true;
				case _: false;
			};
			isNullish
				? CoreAst.mkExpr(EExt(TEOptionalChain(loweredSubj, "tag")), CoreAst.stringType(), span)
				: CoreAst.mkExpr(EField(loweredSubj, "tag"), CoreAst.stringType(), span);
		} else {
			loweredSubj;
		};
		var sw = SSwitch(swSubj, arms, defaultStmts, span);
		return CoreAst.mkExpr(EBlockExpr([sw], null), outTy, span);
	}

	/**
	 * Lowers BIR constant literals via `IntLitNormPass` so 64-bit integers
	 * emit `TLInt(..., 64, ...)` (printed with `n` suffix) and floats preserve
	 * canonical IEEE 754 formatting.
	 */
	public static function lowerConst(
		c:IrConst,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var tsTy = lowerType(ty);
		return switch (c) {
			case ICInt(value):
				var spec = intSpecForType(ty);
				var lit = IntLitNormPass.normalizeIntLit(Std.string(value), spec.bits, spec.isSigned);
				CoreAst.mkExpr(ELit(lit), tsTy, span);
			case ICFloat(raw):
				var bits = floatBitsForType(ty, floatRole);
				var lit = IntLitNormPass.normalizeFloatLit(raw, bits);
				var litExpr = CoreAst.mkExpr(ELit(lit), tsTy, span);
				bits == 32 ? wrapFround(litExpr, tsTy, span) : litExpr;
			case ICString(value):
				CoreAst.mkExpr(ELit(TLString(value)), tsTy, span);
			case ICBool(value):
				CoreAst.mkExpr(ELit(TLBool(value)), tsTy, span);
			case ICNull:
				CoreAst.mkExpr(ELit(TLNull), tsTy, span);
			case ICThis:
				CoreAst.mkExpr(EIdent(activeEscapeThis ? "_this" : "this"), tsTy, span);
			case ICSuper:
				CoreAst.mkExpr(EIdent("super"), tsTy, span);
		};
	}

	/**
	 * Lowers unary operations, wrapping Float32 negation in `Math.fround(...)`.
	 */
	public static function lowerUnOp(
		op:IrUnOp,
		isPostfix:Bool,
		operand:IrExpr,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var tsTy = lowerType(ty);
		var lowered = lowerExpr(operand);
		return switch (op) {
			case UONeg:
				switch (operand.kind) {
					case EConst(ICInt(value)):
						var raw = Std.string(value);
						var negRaw = (raw.length > 0 && raw.charCodeAt(0) == 45) ? raw.substr(1) : "-" + raw;
						var spec = intSpecForType(ty);
						var lit = IntLitNormPass.normalizeIntLit(negRaw, spec.bits, spec.isSigned);
						var litExpr = CoreAst.mkExpr(ELit(lit), tsTy, span);
						isFloat32(ty, floatRole) ? wrapFround(litExpr, tsTy, span) : litExpr;
					case _ if (!isFloat32(ty, floatRole) && switch (lowered.kind) { case ELit(TLInt("-2147483648", 32, true)): true; case _: false; }):
						CoreAst.mkExpr(lowered.kind, tsTy, span);
					case _:
						var negExpr = CoreAst.mkExpr(EUnary(TUNeg, lowered), tsTy, span);
						isFloat32(ty, floatRole) ? wrapFround(negExpr, tsTy, span) : negExpr;
				}
			case UONot:
				CoreAst.mkExpr(EUnary(TUNot, lowered), tsTy, span);
			case UONegBits:
				CoreAst.mkExpr(EUnary(TUBitNot, lowered), tsTy, span);
			case UOIncrement | UODecrement:
				var f32 = isFloat32(ty, floatRole) || isFloat32(operand.ty, operand.floatRole);
				var isSimpleLvalue = switch (lowered.kind) {
					case EIdent(_): true;
					case _: false;
				};
				if (isSimpleLvalue && !f32) {
					CoreAst.mkExpr(EExt(TEIncDec(lowered, op == UOIncrement, isPostfix)), tsTy, span);
				} else {
					var binOp:TBinOp = op == UOIncrement ? TBAdd : TBSub;
					var one = f32
						? CoreAst.mkExpr(ELit(TLFloat("1", 32)), tsTy, span)
						: CoreAst.mkExpr(ELit(IntLitNormPass.normalizeIntLit("1", intSpecForType(ty).bits, intSpecForType(ty).isSigned)), tsTy, span);
					var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var cachedLvalue = cacheLvalueOnce(lowered, cachePre, span);
					var assignStmt = if (f32) {
						var nextVal = wrapFround(CoreAst.mkExpr(EBinary(binOp, cachedLvalue, one), tsTy, span), tsTy, span);
						SAssign(cachedLvalue, null, nextVal, span);
					} else {
						SAssign(cachedLvalue, binOp, one, span);
					};
					if (isPostfix) {
						var prevName = "__prev_" + Std.string(prevTmpCounter);
						prevTmpCounter = prevTmpCounter + 1;
						var prevIdent = CoreAst.mkExpr(EIdent(prevName), tsTy, span);
						cachePre.push(SLocal(prevName, tsTy, TMConst, cachedLvalue, span));
						cachePre.push(assignStmt);
						CoreAst.mkExpr(EBlockExpr(cachePre, prevIdent), tsTy, span);
					} else {
						cachePre.push(assignStmt);
						CoreAst.mkExpr(EBlockExpr(cachePre, cachedLvalue), tsTy, span);
					}
				}
			case UOSpread:
				lowered;
		};
	}

	/**
	 * Lowers binary operations:
	 * - `==` / `!=` with `ICNull` -> `TERelNullEq` (`== null` / `!= null`); otherwise `TEStrictEq` (`===` / `!==`).
	 * - Float32 arithmetic (`+`, `-`, `*`, `/`, `%`) -> wrapped in `TEMathFround`.
	 * - Assignment ops (`=`, `+=`, ...) -> `EBlockExpr([SAssign(...)], lhs)`.
	 */
	public static function lowerBinOp(
		op:IrBinOp,
		lhs:IrExpr,
		rhs:IrExpr,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>,
		?view:IrView
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var tsTy = lowerType(ty);
		if (op == BOEq || op == BONotEq) {
			var resolvedRhs = resolveEnumIndexComparison(lhs, rhs, view);
			if (resolvedRhs != null) {
				var resInnerL = unwrapResultEnumIndexTarget(lhs);
				if (resInnerL != null) {
					var okFieldL = CoreAst.mkExpr(EField(lowerExpr(resInnerL), "ok"), CoreAst.boolType(), lhs.span);
					var wantOkL = resolvedRhs == "Ok";
					var bLitL = CoreAst.mkExpr(ELit(TLBool(wantOkL)), CoreAst.boolType(), rhs.span);
					return CoreAst.mkExpr(EExt(TEStrictEq(okFieldL, bLitL, op == BONotEq)), tsTy, span);
				}
				var lExprEq = lowerExpr(lhs);
				var rLit = CoreAst.mkExpr(ELit(TLString(resolvedRhs)), CoreAst.stringType(), rhs.span);
				return CoreAst.mkExpr(EExt(TEStrictEq(lExprEq, rLit, op == BONotEq)), tsTy, span);
			}
			var resolvedLhs = resolveEnumIndexComparison(rhs, lhs, view);
			if (resolvedLhs != null) {
				var resInnerR = unwrapResultEnumIndexTarget(rhs);
				if (resInnerR != null) {
					var okFieldR = CoreAst.mkExpr(EField(lowerExpr(resInnerR), "ok"), CoreAst.boolType(), rhs.span);
					var wantOkR = resolvedLhs == "Ok";
					var bLitR = CoreAst.mkExpr(ELit(TLBool(wantOkR)), CoreAst.boolType(), lhs.span);
					return CoreAst.mkExpr(EExt(TEStrictEq(bLitR, okFieldR, op == BONotEq)), tsTy, span);
				}
				var rExprEq = lowerExpr(rhs);
				var lLit = CoreAst.mkExpr(ELit(TLString(resolvedLhs)), CoreAst.stringType(), lhs.span);
				return CoreAst.mkExpr(EExt(TEStrictEq(lLit, rExprEq, op == BONotEq)), tsTy, span);
			}
			var ctorRhs = resolveEnumCtorTagComparison(lhs, rhs, view);
			if (ctorRhs != null) {
				var lExprEq = lowerExpr(lhs);
				var lTag = CoreAst.mkExpr(EExt(TEOptionalChain(lExprEq, "tag")), CoreAst.stringType(), lhs.span);
				var rLit = CoreAst.mkExpr(ELit(TLString(ctorRhs)), CoreAst.stringType(), rhs.span);
				return CoreAst.mkExpr(EExt(TEStrictEq(lTag, rLit, op == BONotEq)), tsTy, span);
			}
			var ctorLhs = resolveEnumCtorTagComparison(rhs, lhs, view);
			if (ctorLhs != null) {
				var rExprEq = lowerExpr(rhs);
				var rTag = CoreAst.mkExpr(EExt(TEOptionalChain(rExprEq, "tag")), CoreAst.stringType(), rhs.span);
				var lLit = CoreAst.mkExpr(ELit(TLString(ctorLhs)), CoreAst.stringType(), lhs.span);
				return CoreAst.mkExpr(EExt(TEStrictEq(lLit, rTag, op == BONotEq)), tsTy, span);
			}
		}
		var lExpr = lowerExpr(lhs);
		var rExpr = lowerExpr(rhs);
		if (op == BOEq || op == BONotEq) {
			var uL = tryLowerUStringAtAsInt(lhs, lowerExpr, span);
			if (uL != null) lExpr = uL else lExpr = rewriteUStringAtAsInt(lExpr, span);
			var uR = tryLowerUStringAtAsInt(rhs, lowerExpr, span);
			if (uR != null) rExpr = uR else rExpr = rewriteUStringAtAsInt(rExpr, span);
		}
		var decMethod:Null<String> = null;
		if (isDecimal128IrType(lhs.ty) && (isDecimal128IrType(rhs.ty) || isDecimal128IrType(ty))) {
			decMethod = switch (op) {
				case BOAdd: "add";
				case BOSub: "sub";
				case BOMul: "mul";
				case BODiv: "div";
				case _: null;
			};
		}
		if (decMethod != null) {
			return CoreAst.mkExpr(ECall(TCTMethod(lExpr, decMethod), [rExpr]), tsTy, span);
		}
		return switch (op) {
			case BOEq:
				switch (rhs.kind) {
					case EConst(ICNull):
						CoreAst.mkExpr(EExt(TERelNullEq(lExpr, false)), tsTy, span);
					case _:
						switch (lhs.kind) {
							case EConst(ICNull):
								CoreAst.mkExpr(EExt(TERelNullEq(rExpr, false)), tsTy, span);
							case _:
								if (isBytesType(lhs.ty) && isBytesType(rhs.ty)) {
									CoreAst.mkExpr(ECall(TCTStaticMethod("Bytes", "equal"), [lExpr, rExpr]), tsTy, span);
								} else if (isValueWrapperType(lhs.ty) && isValueWrapperType(rhs.ty)) {
									var lVal = CoreAst.mkExpr(EField(lExpr, "value"), TTyScalar(TSInt32), lhs.span);
									var rVal = CoreAst.mkExpr(EField(rExpr, "value"), TTyScalar(TSInt32), rhs.span);
									CoreAst.mkExpr(EExt(TEStrictEq(lVal, rVal, false)), tsTy, span);
								} else {
									CoreAst.mkExpr(EExt(TEStrictEq(lExpr, rExpr, false)), tsTy, span);
								}
						}
				}
			case BONotEq:
				switch (rhs.kind) {
					case EConst(ICNull):
						CoreAst.mkExpr(EExt(TERelNullEq(lExpr, true)), tsTy, span);
					case _:
						switch (lhs.kind) {
							case EConst(ICNull):
								CoreAst.mkExpr(EExt(TERelNullEq(rExpr, true)), tsTy, span);
							case _:
								if (isBytesType(lhs.ty) && isBytesType(rhs.ty)) {
									var eqCall = CoreAst.mkExpr(ECall(TCTStaticMethod("Bytes", "equal"), [lExpr, rExpr]), tsTy, span);
									CoreAst.mkExpr(EUnary(TUNot, eqCall), tsTy, span);
								} else if (isValueWrapperType(lhs.ty) && isValueWrapperType(rhs.ty)) {
									var lVal = CoreAst.mkExpr(EField(lExpr, "value"), TTyScalar(TSInt32), lhs.span);
									var rVal = CoreAst.mkExpr(EField(rExpr, "value"), TTyScalar(TSInt32), rhs.span);
									CoreAst.mkExpr(EExt(TEStrictEq(lVal, rVal, true)), tsTy, span);
								} else {
									CoreAst.mkExpr(EExt(TEStrictEq(lExpr, rExpr, true)), tsTy, span);
								}
						}
				}
			case BOAdd | BOSub | BOMul | BODiv | BOMod:
				var mapped = mapBinOp(op);
				var binExpr = CoreAst.mkExpr(EBinary(mapped != null ? mapped : TBAdd, lExpr, rExpr), tsTy, span);
				if (isFloat32(ty, floatRole) && !isStringType(ty) && !isStringType(lhs.ty) && !isStringType(rhs.ty)) {
					wrapFround(binExpr, tsTy, span);
				} else {
					binExpr;
				}
			case BOAssign:
				var assignRhs = isFloat32(lhs.ty, floatRole) ? maybeWrapFround(rExpr, tsTy, span) : rExpr;
				var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				var cachedLhs = cacheLvalueOnce(lExpr, cachePre, span);
				cachePre.push(SAssign(cachedLhs, null, assignRhs, span));
				CoreAst.mkExpr(EBlockExpr(cachePre, cachedLhs), tsTy, span);
			case BOAssignOp(innerOp):
				var mappedInner = mapBinOp(innerOp);
				var f32Assign = isFloat32(lhs.ty, floatRole) || isFloat32(ty, floatRole);
				var isBigInt64Assign = switch (lExpr.ty) {
					case TTyScalar(TSInt64 | TSUInt64): true;
					case _: switch (tsTy) {
						case TTyScalar(TSInt64 | TSUInt64): true;
						case _: false;
					}
				};
				if (innerOp == BOUShr && isBigInt64Assign) {
					var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var cachedLhs = cacheLvalueOnce(lExpr, cachePre, span);
					var rhsVal = CoreAst.mkExpr(ECall(TCTStaticMethod("Int64", "ushr"), [cachedLhs, rExpr]), tsTy, span);
					cachePre.push(SAssign(cachedLhs, null, rhsVal, span));
					CoreAst.mkExpr(EBlockExpr(cachePre, cachedLhs), tsTy, span);
				} else if (f32Assign && isFloatArithOp(innerOp)) {
					var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var cachedLhs = cacheLvalueOnce(lExpr, cachePre, span);
					var rhsVal = maybeWrapFround(CoreAst.mkExpr(EBinary(mappedInner != null ? mappedInner : TBAdd, cachedLhs, rExpr), tsTy, span), tsTy, span);
					cachePre.push(SAssign(cachedLhs, null, rhsVal, span));
					CoreAst.mkExpr(EBlockExpr(cachePre, cachedLhs), tsTy, span);
				} else {
					var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var cachedLhs = cacheLvalueOnce(lExpr, cachePre, span);
					cachePre.push(SAssign(cachedLhs, mappedInner, rExpr, span));
					CoreAst.mkExpr(EBlockExpr(cachePre, cachedLhs), tsTy, span);
				}
			case BOInterval:
				CoreAst.mkExpr(
					EExt(TEInlineObjectLit([
						{name: "start", value: lExpr, isShorthand: false},
						{name: "end", value: rExpr, isShorthand: false}
					])),
					tsTy,
					span
				);
			case BOArrow:
				CoreAst.mkExpr(ETupleLit([lExpr, rExpr]), tsTy, span);
			case BOLt | BOLtEq | BOGt | BOGtEq:
				var mapped = mapBinOp(op);
				var nl = isNullableIrType(lhs.ty) ? CoreAst.mkExpr(EExt(TENonNullAssert(lExpr)), lowerType(unwrapNullIrType(lhs.ty)), lhs.span) : lExpr;
				var nr = isNullableIrType(rhs.ty) ? CoreAst.mkExpr(EExt(TENonNullAssert(rExpr)), lowerType(unwrapNullIrType(rhs.ty)), rhs.span) : rExpr;
				CoreAst.mkExpr(EBinary(mapped != null ? mapped : TBAdd, nl, nr), tsTy, span);
			case BOAnd | BOOr | BOXor | BOShl | BOShr | BOUShr:
				var mapped = mapBinOp(op);
				var nl = isNullableIrType(lhs.ty) ? CoreAst.mkExpr(EExt(TENonNullAssert(lExpr)), lowerType(unwrapNullIrType(lhs.ty)), lhs.span) : lExpr;
				var nr = isNullableIrType(rhs.ty) ? CoreAst.mkExpr(EExt(TENonNullAssert(rExpr)), lowerType(unwrapNullIrType(rhs.ty)), rhs.span) : rExpr;
				var isBigInt64 = switch (nl.ty) {
					case TTyScalar(TSInt64 | TSUInt64): true;
					case _: switch (tsTy) {
						case TTyScalar(TSInt64 | TSUInt64): true;
						case _: false;
					}
				};
				if (isBigInt64 && (op == BOShl || op == BOShr || op == BOUShr)) {
					var helperName = switch (op) {
						case BOShl: "shl";
						case BOShr: "shr";
						case _: "ushr";
					};
					CoreAst.mkExpr(ECall(TCTStaticMethod("Int64", helperName), [nl, nr]), tsTy, span);
				} else {
					CoreAst.mkExpr(EBinary(mapped != null ? mapped : TBAdd, nl, nr), tsTy, span);
				}
			case BOBoolAnd | BOBoolOr:
				var mapped = mapBinOp(op);
				var nl = isNullableIrType(lhs.ty)
					? CoreAst.mkExpr(
						EExt(TENullishCoalesce(lExpr, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), lhs.span))),
						CoreAst.boolType(),
						lhs.span
					)
					: lExpr;
				var nr = isNullableIrType(rhs.ty)
					? CoreAst.mkExpr(
						EExt(TENullishCoalesce(rExpr, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), rhs.span))),
						CoreAst.boolType(),
						rhs.span
					)
					: rExpr;
				CoreAst.mkExpr(EBinary(mapped != null ? mapped : TBBoolAnd, nl, nr), tsTy, span);
		};
	}

	static function isNullableOrWidened(e:IrExpr):Bool {
		if (isNullableIrType(e.ty)) return true;
		return switch (e.kind) {
			case ELocal(v): isWidenedLocal(v.name);
			case _: false;
		};
	}

	static function isNullableIrType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(_): true;
			case TAbstract(fn, _, _) if (fn == "Null" || fn == "StdTypes.Null"): true;
			case TTypedef(_, _, _, target): isNullableIrType(target);
			case _: false;
		};
	}

	static function irExprMatchesParam(arg:IrExpr, paramTy:IrType):Bool {
		switch (arg.kind) {
			case EField(recv, _, true):
				switch (recv.ty) {
					case TTypeRef(inner):
						return irTypeMatchesParam(inner, paramTy);
					case _:
				}
			case EArrayDecl(elems) if (elems.length > 0):
				var p = unwrapNullIrType(paramTy);
				return switch (p) {
					case TClass("Array" | "std.Array", [elemTy]):
						irExprMatchesParam(elems[0], elemTy);
					case _:
						false;
				};
			case _:
		}
		return irTypeMatchesParam(arg.ty, paramTy);
	}

	static function irTypeMatchesParam(argTy:IrType, paramTy:IrType):Bool {
		var a = unwrapNullIrType(argTy);
		var p = unwrapNullIrType(paramTy);
		return switch (a) {
			case TInt(_):
				switch (p) {
					case TInt(_) | TFloat(_): true;
					case _: false;
				}
			case TFloat(_):
				switch (p) {
					case TFloat(_): true;
					case _: false;
				}
			case TBool:
				switch (p) {
					case TBool: true;
					case _: false;
				}
			case TString:
				switch (p) {
					case TString | TClass("String" | "std.String", _): true;
					case _: false;
				}
			case TClass(afn, aparams):
				switch (p) {
					case TClass(pfn, pparams):
						if (afn != pfn) return false;
						if (aparams.length == 0 || pparams.length == 0) return true;
						if (aparams.length != pparams.length) return false;
						var i = 0;
						while (i < aparams.length) {
							if (!irTypeMatchesParam(aparams[i], pparams[i])) return false;
							i = i + 1;
						}
						true;
					case TInt(_) | TFloat(_) | TBool | TString | TEnum(_, _) | TAbstract(_, _, _): false;
					case _: true;
				}
			case TEnum(afn, _):
				switch (p) {
					case TEnum(pfn, _): afn == pfn;
					case TInt(_) | TFloat(_) | TBool | TString | TClass(_, _) | TAbstract(_, _, _): false;
					case _: true;
				}
			case TAbstract(afn, aparams, _):
				switch (p) {
					case TAbstract(pfn, pparams, _):
						if (afn != pfn) return false;
						if (aparams.length == 0 || pparams.length == 0) return true;
						if (aparams.length != pparams.length) return false;
						var i = 0;
						while (i < aparams.length) {
							if (!irTypeMatchesParam(aparams[i], pparams[i])) return false;
							i = i + 1;
						}
						true;
					case TInt(_) | TFloat(_) | TBool | TString | TClass(_, _) | TEnum(_, _): false;
					case _: true;
				}
			case _: true;
		};
	}

	static function unwrapNullIrType(ty:IrType):IrType {
		return switch (ty) {
			case TNull(inner): inner;
			case TAbstract(fn, params, _) if ((fn == "Null" || fn == "StdTypes.Null") && params.length == 1): params[0];
			case TTypedef(_, _, _, target): unwrapNullIrType(target);
			case _: ty;
		};
	}

	/**
	 * Produces a TypeScript nullish coalescing expression (`left ?? right`).
	 * `TsPrinterExpr` uses `PrecedenceTable` so mixed `||`/`&&` with `??` are
	 * parenthesized cleanly to avoid TS5076.
	 */
	public static function lowerNullCoalesce(
		left:IrExpr,
		right:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var lExpr = lowerExpr(left);
		var rExpr = lowerExpr(right);
		return CoreAst.mkExpr(EExt(TENullishCoalesce(lExpr, rExpr)), lowerType(ty), span);
	}

	/**
	 * Lowers `ECast` into `TCNumeric`, `TCDowncast`, or `TCSafeCast`
	 * (unwrapping transparent casts directly).
	 */
	public static function lowerCast(
		expr:IrExpr,
		targetTy:IrType,
		castKind:CastKind,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var tsTarget = lowerType(targetTy);
		var lowered = lowerExpr(expr);
		return switch (castKind) {
			case CKTransparent:
				lowered;
			case CKNumericConvert:
				CoreAst.mkExpr(ECast(lowered, tsTarget, TCNumeric), tsTarget, span);
			case CKDowncast:
				if (isNullableIrType(expr.ty) && !isNullableIrType(targetTy)) {
					CoreAst.mkExpr(EExt(TENonNullAssert(lowered)), tsTarget, span);
				} else {
					CoreAst.mkExpr(ECast(lowered, tsTarget, TCDowncast), tsTarget, span);
				}
			case CKArrayBoundary:
				CoreAst.mkExpr(ECast(lowered, tsTarget, TCSafeCast), tsTarget, span);
		};
	}

	public static function isVmOnlyIntrinsicCall(callee:IrExpr):Null<String> {
		var cur = callee;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: break;
			}
		}
		return switch (cur.kind) {
			case ELocal(v) if (v.name == "drop_local" || v.name == "move_local"): v.name;
			case ETypeExpr(fn):
				var sn = SymbolOwnershipTable.shortNameOf(fn);
				(sn == "drop_local" || sn == "move_local") ? sn : null;
			case EField(_, fieldName, _) if (fieldName == "drop_local" || fieldName == "move_local"): fieldName;
			case _: null;
		};
	}

	/**
	 * Lowers call expressions using `SymbolOwnershipTable` to classify
	 * `TCTFreeFunc`, `TCTMethod`, `TCTStaticMethod`, `TCTClosure`, and `TCTNew`,
	 * plus stdlib mappings for `Array`, `String`, `Math`, `Std`, `Result`,
	 * `Bytes`, `StringBuf`, `HashMap`, and `HostIo`.
	 */
	public static function lowerCall(
		callee:IrExpr,
		args:Array<IrExpr>,
		retTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>,
		ownership:SymbolOwnershipTable,
		?view:IrView
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var outTy = lowerType(retTy);
		var vmIntrinsic = isVmOnlyIntrinsicCall(callee);
		if (vmIntrinsic != null) {
			if (vmIntrinsic == "move_local" && args.length > 0) {
				return lowerExpr(args[0]);
			}
			return CoreAst.mkExpr(EIdent("undefined"), outTy, span);
		}
		var loweredArgs = lowerExprList(args, lowerExpr);
		// Target-ABI thin bindings required by TS native Option<T> = T | null | undefined representation
		// and Result<T, E> = { ok: true; value: T } | { ok: false; error: E } discriminated-union layout.
		switch (callee.kind) {
			case EField(recvIr, "codePointAt", false) if (loweredArgs.length == 1):
				var recvTs = lowerExpr(recvIr);
				var tmpName = "_cp_raw_" + Std.string(prevTmpCounter);
				prevTmpCounter = prevTmpCounter + 1;
				var tmpRef = CoreAst.mkExpr(EIdent(tmpName), TTyExt(TTUnknown), span);
				var callDom = CoreAst.mkExpr(ECall(TCTMethod(recvTs, "codePointAt"), [loweredArgs[0]]), TTyExt(TTUnknown), span);
				var isUndef = CoreAst.mkExpr(EExt(TERelNullEq(tmpRef, false)), CoreAst.boolType(), span);
				var undefExpr = CoreAst.mkExpr(EIdent("undefined"), outTy, span);
				var cpWrap = CoreAst.mkExpr(ECall(TCTStaticMethod("CodePoint", "tryFrom"), [tmpRef]), outTy, span);
				return CoreAst.mkExpr(EBlockExpr([SLocal(tmpName, null, TMConst, callDom, span)], CoreAst.mkExpr(ECond(isUndef, undefExpr, cpWrap), outTy, span)), outTy, span);
			case EField(recvIr, "okOr", false) if (loweredArgs.length == 1):
				var recvTs = lowerExpr(recvIr);
				var tmpName = "_opt_ok_" + Std.string(prevTmpCounter);
				prevTmpCounter = prevTmpCounter + 1;
				var tmpRef = CoreAst.mkExpr(EIdent(tmpName), recvTs.ty, span);
				var okObj = CoreAst.mkExpr(EExt(TEInlineObjectLit([
					{name: "ok", value: CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), span), isShorthand: false},
					{name: "value", value: CoreAst.mkExpr(EExt(TENonNullAssert(tmpRef)), recvTs.ty, span), isShorthand: false}
				])), outTy, span);
				var errObj = CoreAst.mkExpr(EExt(TEInlineObjectLit([
					{name: "ok", value: CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), span), isShorthand: false},
					{name: "error", value: loweredArgs[0], isShorthand: false}
				])), outTy, span);
				var cond = CoreAst.mkExpr(EExt(TERelNullEq(tmpRef, true)), CoreAst.boolType(), span);
				return CoreAst.mkExpr(EBlockExpr([SLocal(tmpName, null, TMConst, recvTs, span)], CoreAst.mkExpr(ECond(cond, okObj, errObj), outTy, span)), outTy, span);
			case EField(recvIr, "mapErr", false) if (loweredArgs.length == 1):
				var recvTs = lowerExpr(recvIr);
				var tmpName = "_res_me_" + Std.string(prevTmpCounter);
				prevTmpCounter = prevTmpCounter + 1;
				var tmpRef = CoreAst.mkExpr(EIdent(tmpName), recvTs.ty, span);
				var okField = CoreAst.mkExpr(EField(tmpRef, "ok"), CoreAst.boolType(), span);
				var errField = CoreAst.mkExpr(EField(tmpRef, "error"), TTyExt(TTUnknown), span);
				var mappedErr = CoreAst.mkExpr(ECall(TCTClosure(loweredArgs[0]), [errField]), TTyExt(TTUnknown), span);
				var errObj = CoreAst.mkExpr(EExt(TEInlineObjectLit([
					{name: "ok", value: CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), span), isShorthand: false},
					{name: "error", value: mappedErr, isShorthand: false}
				])), outTy, span);
				return CoreAst.mkExpr(EBlockExpr([SLocal(tmpName, null, TMConst, recvTs, span)], CoreAst.mkExpr(ECond(okField, tmpRef, errObj), outTy, span)), outTy, span);
			case _:
		}
		switch (callee.ty) {
			case TFn(fnParams, _):
				var ai = 0;
				while (ai < loweredArgs.length && ai < fnParams.length) {
					var p = fnParams[ai];
					if (p.isOptional && !isNullableIrType(p.ty)) {
						var isNullLit = switch (args[ai].kind) {
							case EConst(ICNull): true;
							case _: false;
						};
						if (isNullLit) {
							loweredArgs[ai] = CoreAst.mkExpr(EIdent("undefined"), lowerType(p.ty), args[ai].span);
						} else if (isNullableIrType(args[ai].ty)) {
							var undefExpr = CoreAst.mkExpr(EIdent("undefined"), lowerType(p.ty), args[ai].span);
							loweredArgs[ai] = CoreAst.mkExpr(EExt(TENullishCoalesce(loweredArgs[ai], undefExpr)), lowerType(p.ty), args[ai].span);
						}
					} else if (!p.isOptional && !isNullableIrType(p.ty)) {
						var isNullLit = switch (args[ai].kind) {
							case EConst(ICNull): true;
							case _: false;
						};
						if (isNullLit || isNullableOrWidened(args[ai])) {
							loweredArgs[ai] = CoreAst.mkExpr(EExt(TENonNullAssert(loweredArgs[ai])), lowerType(p.ty), args[ai].span);
						} else {
							switch (p.ty) {
								case TClass("Array" | "std.Array", [elemTy]) if (!isNullableIrType(elemTy)):
									switch (args[ai].kind) {
										case EArrayDecl(irElems):
											switch (loweredArgs[ai].kind) {
												case EArrayLit(tsElems) if (tsElems.length == irElems.length):
													var newElems:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
													var changed = false;
													var ei = 0;
													while (ei < irElems.length) {
														if (isNullableIrType(irElems[ei].ty)) {
															newElems.push(CoreAst.mkExpr(EExt(TENonNullAssert(tsElems[ei])), lowerType(elemTy), irElems[ei].span));
															changed = true;
														} else {
															newElems.push(tsElems[ei]);
														}
														ei = ei + 1;
													}
													if (changed) {
														loweredArgs[ai] = CoreAst.mkExpr(EArrayLit(newElems), loweredArgs[ai].ty, args[ai].span);
													}
												case _:
											}
										case _:
									}
								case _:
							}
						}
					}
					ai = ai + 1;
				}
			case _:
		}

		switch (callee.kind) {
			case EField(target, fieldName, isStatic):
				var ownerFullName = staticOwnerOf(target);
				if (ownerFullName != null) {
					var stdStatic = lowerStaticStdCall(ownerFullName, fieldName, args, loweredArgs, outTy, span, view);
					if (stdStatic != null) {
						return stdStatic;
					}
					if (isStatic) {
						if (ownerFullName == "typer.ExprKind" && fieldName == "ECast" && loweredArgs.length == 3) {
							return CoreAst.mkExpr(ECall(TCTStaticMethod("IrExprKind", "ECast"), loweredArgs), outTy, span);
						}
						var callTarget = resolveStaticCallTarget(ownerFullName, fieldName, ownership);
						var inoutMask = resolveStaticInoutMask(view, ownerFullName, fieldName, args);
						var hostSig = resolveHostStaticSig(view, ownerFullName, fieldName);
						if (hostSig != null) {
							var hai = 0;
							while (hai < loweredArgs.length && hai < hostSig.paramTypes.length) {
								if (isFloat32(hostSig.paramTypes[hai], FRNone)) {
									loweredArgs[hai] = maybeWrapFround(loweredArgs[hai], loweredArgs[hai].ty, args[hai].span);
								}
								hai = hai + 1;
							}
						}
						var callRes = makeInoutCallExpr(callTarget, args, loweredArgs, inoutMask, outTy, span, lowerExpr, lowerType);
						if (hostSig != null && (isFloat32(hostSig.retTy, FRNone) || isFloat32(retTy, FRNone))) {
							return maybeWrapFround(callRes, outTy, span);
						}
						return callRes;
					}
				}
				var recvExpr = lowerExpr(target);
				if (isNullableOrWidened(target)) {
					recvExpr = switch (recvExpr.kind) {
						case EExt(TENonNullAssert(_)): recvExpr;
						case _: CoreAst.mkExpr(EExt(TENonNullAssert(recvExpr)), lowerType(unwrapNullIrType(target.ty)), target.span);
					};
				}
				// Rewrite getter-only property calls: b.get_foo() -> b.foo
				if (args.length == 0 && StringTools.startsWith(fieldName, "get_") && fieldName.length > 4 && view != null) {
					var propName = fieldName.substr(4);
					if (isGetterOnlyProperty(view, target.ty, propName, fieldName)) {
						return CoreAst.mkExpr(EField(recvExpr, propName), outTy, span);
					}
				}
				// Rewrite haxe.Exception / Error get_message() -> .message
				if (args.length == 0 && fieldName == "get_message") {
					var isErr = switch (lowerType(target.ty)) {
						case TTyNamed(_, "Error", _): true;
						case _: switch (target.ty) {
							case TClass(fullName, _):
								fullName == "haxe.Exception" || fullName == "Exception" || StringTools.endsWith(fullName, "Exception");
							case _: false;
						};
					};
					if (isErr) {
						return CoreAst.mkExpr(EField(recvExpr, "message"), outTy, span);
					}
				}
				var stdInst = lowerInstanceStdCall(target.ty, recvExpr, fieldName, loweredArgs, outTy, span);
				if (stdInst != null) {
					return stdInst;
				}
				var hostInstSig = resolveHostMethodSig(view, target.ty, fieldName);
				if (hostInstSig != null) {
					var hmi = 0;
					while (hmi < loweredArgs.length && hmi < hostInstSig.paramTypes.length) {
						if (isFloat32(hostInstSig.paramTypes[hmi], FRNone)) {
							loweredArgs[hmi] = maybeWrapFround(loweredArgs[hmi], loweredArgs[hmi].ty, args[hmi].span);
						}
						hmi = hmi + 1;
					}
				}
				var instRes = makeInoutCallExpr(TCTMethod(recvExpr, fieldName), args, loweredArgs, resolveMethodInoutMask(view, target.ty, fieldName, args), outTy, span, lowerExpr, lowerType);
				if (hostInstSig != null && (isFloat32(hostInstSig.retTy, FRNone) || isFloat32(retTy, FRNone))) {
					return maybeWrapFround(instRes, outTy, span);
				}
				return instRes;
			case ELocal(v):
				var calleeName = (v.name == "this" && activeEscapeThis) ? "_this" : v.name;
				var calleeIdent = CoreAst.mkExpr(EIdent(calleeName), lowerType(v.ty), callee.span);
				if (isWidenedLocal(v.name) || isNullableIrType(callee.ty)) {
					calleeIdent = CoreAst.mkExpr(EExt(TENonNullAssert(calleeIdent)), calleeIdent.ty, callee.span);
				}
				return makeInoutCallExpr(TCTClosure(calleeIdent), args, loweredArgs, resolveArgMetaInoutMask(args), outTy, span, lowerExpr, lowerType);
			case ETypeExpr(fullName):
				var stdDirect = lowerDirectStdFunc(fullName, loweredArgs, outTy, span);
				if (stdDirect != null) {
					return stdDirect;
				}
				var topLevel = ownership.resolveTopLevelFunc(fullName);
				if (topLevel != null) {
					return makeInoutCallExpr(TCTFreeFunc(topLevel.fnName, null), args, loweredArgs, resolveArgMetaInoutMask(args), outTy, span, lowerExpr, lowerType);
				}
				var lastDot = fullName.lastIndexOf(".");
				if (lastDot > 0) {
					var ownerPart = fullName.substr(0, lastDot);
					var memberPart = fullName.substr(lastDot + 1);
					var stdStatic = lowerStaticStdCall(ownerPart, memberPart, args, loweredArgs, outTy, span, view);
					if (stdStatic != null) {
						return stdStatic;
					}
					if (memberPart.length > 0 && memberPart.charAt(0) == memberPart.charAt(0).toLowerCase()) {
						return makeInoutCallExpr(TCTFreeFunc(memberPart, null), args, loweredArgs, resolveArgMetaInoutMask(args), outTy, span, lowerExpr, lowerType);
					}
				}
				var resolved = resolveTypeName(fullName, ownership);
				return CoreAst.mkExpr(ECall(TCTNew(resolved, []), loweredArgs), outTy, span);
			case _:
				var calleeExpr = lowerExpr(callee);
				switch (callee.kind) {
					case ELocal(lv) if (isWidenedLocal(lv.name) || isNullableIrType(callee.ty)):
						calleeExpr = CoreAst.mkExpr(EExt(TENonNullAssert(calleeExpr)), calleeExpr.ty, callee.span);
					case _:
				}
				return CoreAst.mkExpr(ECall(TCTClosure(calleeExpr), loweredArgs), outTy, span);
		}
	}

	static function isGetterOnlyProperty(
		view:IrView,
		recvTy:IrType,
		propName:String,
		getterName:String
	):Bool {
		var classFullName:Null<String> = switch (recvTy) {
			case TNull(inner):
				switch (inner) {
					case TClass(fn, _): fn;
					case _: null;
				}
			case TClass(fn, _): fn;
			case _: null;
		};
		if (classFullName == null) {
			return false;
		}
		var cls = view.getClass(classFullName);
		if (cls == null) {
			return false;
		}
		var hasPropField = false;
		var hasSetterMethod = false;
		var setterName = "set_" + propName;
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			if (f.name == propName) {
				switch (f.kind) {
					case IFKVar(_, _): hasPropField = true;
					case IFKMethod(_):
				}
			} else if (f.name == setterName) {
				switch (f.kind) {
					case IFKMethod(_): hasSetterMethod = true;
					case IFKVar(_, _):
				}
			}
			i = i + 1;
		}
		return hasPropField && !hasSetterMethod;
	}

	/**
	 * Lowers `ENew` expressions, mapping stdlib collection/buffer constructors
	 * to their TypeScript runtime equivalents.
	 */
	public static function lowerNew(
		classFullName:String,
		typeParams:Array<IrType>,
		args:Array<IrExpr>,
		retTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>,
		ownership:SymbolOwnershipTable,
		?view:IrView
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var outTy = lowerType(retTy);
		var loweredArgs = lowerExprList(args, lowerExpr);
		var loweredParams:Array<TType<TsTyExt>> = [];
		var i = 0;
		while (i < typeParams.length) {
			loweredParams.push(lowerType(typeParams[i]));
			i = i + 1;
		}
		if (view != null) {
			var clsDecl = view.getClass(classFullName);
			if (clsDecl != null && clsDecl.ctor != null) {
				var ctorArgs:Null<Array<bir.IrAst.IrVar>> = switch (clsDecl.ctor.kind) {
					case IFKMethod(fn): fn.args;
					case _: null;
				};
				var ctorArity = ctorArgs != null ? ctorArgs.length : -1;
				if (ctorArity >= 0 && args.length < ctorArity) {
					var hasCreate = false;
					var si = 0;
					while (si < clsDecl.statics.length) {
						var sf = clsDecl.statics[si];
						if (sf.name == "create") {
							var returnsResult = switch (sf.ty) {
								case TFn(_, ret):
									switch (ret) {
										case TAbstract(rfn, _, _) | TEnum(rfn, _):
											rfn == "Result" || rfn == "std.Result" || rfn == "std.Result.Result" || rfn == "BoringResult";
										case _: false;
									}
								case _: false;
							};
							if (!returnsResult) {
								hasCreate = true;
							}
							break;
						}
						si = si + 1;
					}
					if (hasCreate) {
						var recvName = resolveTypeName(classFullName, ownership);
						return CoreAst.mkExpr(ECall(TCTStaticMethod(recvName, "create"), loweredArgs), outTy, span);
					}
				}
				if (ctorArgs != null && args.length < ctorArgs.length) {
					var alignedArgs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var ai = 0;
					var pi = 0;
					var skippedAny = false;
					while (ai < args.length && pi < ctorArgs.length) {
						var isNullLit = switch (args[ai].kind) {
							case EConst(ICNull): true;
							case _: false;
						};
						if (isNullLit || irExprMatchesParam(args[ai], ctorArgs[pi].ty)) {
							alignedArgs.push(loweredArgs[ai]);
							ai = ai + 1;
							pi = pi + 1;
						} else if (isNullableIrType(ctorArgs[pi].ty)) {
							var foundPj = -1;
							var pj = pi + 1;
							while (pj < ctorArgs.length && ctorArgs.length - pj >= args.length - ai) {
								if (irExprMatchesParam(args[ai], ctorArgs[pj].ty)) {
									foundPj = pj;
									break;
								}
								if (!isNullableIrType(ctorArgs[pj].ty)) {
									break;
								}
								pj = pj + 1;
							}
							if (foundPj >= 0) {
								var fill = pi;
								while (fill < foundPj) {
									alignedArgs.push(CoreAst.mkExpr(ELit(TLNull), lowerType(ctorArgs[fill].ty), span));
									fill = fill + 1;
								}
								alignedArgs.push(loweredArgs[ai]);
								ai = ai + 1;
								pi = foundPj + 1;
								skippedAny = true;
							} else {
								alignedArgs.push(loweredArgs[ai]);
								ai = ai + 1;
								pi = pi + 1;
							}
						} else {
							alignedArgs.push(loweredArgs[ai]);
							ai = ai + 1;
							pi = pi + 1;
						}
					}
					if (skippedAny && ai == args.length) {
						loweredArgs = alignedArgs;
					}
				}
				if (ctorArgs != null) {
					var ai = 0;
					while (ai < loweredArgs.length && ai < ctorArgs.length) {
						var pTy = ctorArgs[ai].ty;
						var isArgNullLit = switch (loweredArgs[ai].kind) {
							case ELit(TLNull): true;
							case _: false;
						};
						if (!isArgNullLit && ai < args.length && loweredArgs.length == args.length && !isNullableIrType(pTy) && isNullableIrType(args[ai].ty)) {
							loweredArgs[ai] = CoreAst.mkExpr(EExt(TENonNullAssert(loweredArgs[ai])), lowerType(pTy), args[ai].span);
						}
						ai = ai + 1;
					}
				}
			}
		}
		if (classFullName == "Array" || classFullName == "std.Array") {
			if (loweredArgs.length == 0) {
				return CoreAst.mkExpr(EArrayLit([]), outTy, span);
			}
		}
		if (classFullName == "haxe.ds.StringMap" || classFullName == "StringMap") {
			var kvParams:Array<TType<TsTyExt>> = loweredParams.length == 1
				? [CoreAst.stringType(), loweredParams[0]]
				: loweredParams;
			return CoreAst.mkExpr(ECall(TCTNew("Map", kvParams), loweredArgs), outTy, span);
		}
		if (classFullName == "haxe.ds.IntMap" || classFullName == "IntMap") {
			var kvParams:Array<TType<TsTyExt>> = loweredParams.length == 1
				? [CoreAst.int32Type(), loweredParams[0]]
				: loweredParams;
			return CoreAst.mkExpr(ECall(TCTNew("Map", kvParams), loweredArgs), outTy, span);
		}
		if (classFullName == "haxe.ds.HashMap"
			|| classFullName == "HashMap"
			|| classFullName == "std.HashMap") {
			return CoreAst.mkExpr(ECall(TCTNew("Map", loweredParams), loweredArgs), outTy, span);
		}
		if (classFullName == "StringBuf" || classFullName == "std.StringBuf") {
			return CoreAst.mkExpr(ECall(TCTNew("StringBuf", []), loweredArgs), outTy, span);
		}
		if (classFullName == "haxe.io.BytesBuffer" || classFullName == "BytesBuffer" || classFullName == "std.BytesBuffer") {
			return CoreAst.mkExpr(ECall(TCTNew("BytesBuffer", []), loweredArgs), outTy, span);
		}
		var resolvedName = resolveTypeName(classFullName, ownership);
		return CoreAst.mkExpr(ECall(TCTNew(resolvedName, loweredParams), loweredArgs), outTy, span);
	}

	/**
	 * Lowers field accesses (static qualified identifiers, Math constants,
	 * `Map.size`, and regular member access).
	 */
	public static function lowerField(
		target:IrExpr,
		fieldName:String,
		isStatic:Bool,
		fieldTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>,
		ownership:SymbolOwnershipTable,
		?view:Null<IrView>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var outTy = lowerType(fieldTy);
		if (isStatic) {
			var ownerFullName = staticOwnerOf(target);
			if (ownerFullName != null) {
				if (ownerFullName == "Math" || ownerFullName == "std.Math") {
					var mathConst = lowerMathConst(fieldName, outTy, span);
					if (mathConst != null) {
						return mathConst;
					}
				}
				var resolvedOwner = resolveTypeName(ownerFullName, ownership);
				if (view != null && !StringTools.endsWith(resolvedOwner, "_Impl_") && view.getAbstract(ownerFullName) != null) {
					resolvedOwner = resolvedOwner + "_Impl_";
				}
				return CoreAst.mkExpr(EQualifiedIdent(resolvedOwner, fieldName), outTy, span);
			}
		}
		var recvExpr = lowerExpr(target);
		if (isNullableOrWidened(target)) {
			recvExpr = switch (recvExpr.kind) {
				case EExt(TENonNullAssert(_)): recvExpr;
				case _: CoreAst.mkExpr(EExt(TENonNullAssert(recvExpr)), lowerType(unwrapNullIrType(target.ty)), target.span);
			};
		}
		if (isHashMapType(target.ty) && fieldName == "length") {
			return CoreAst.mkExpr(EField(recvExpr, "size"), outTy, span);
		}
		return CoreAst.mkExpr(EField(recvExpr, fieldName), outTy, span);
	}

	/**
	 * Lowers array/index access (`target[index]`).
	 */
	public static function lowerArray(
		target:IrExpr,
		index:IrExpr,
		elemTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var outTy = lowerType(elemTy);
		var idxExpr = CoreAst.mkExpr(EIndex(lowerExpr(target), lowerExpr(index)), outTy, span);
		if (isNullableIrType(elemTy)) {
			return CoreAst.mkExpr(EExt(TENullishCoalesce(idxExpr, CoreAst.mkExpr(ELit(TLNull), outTy, span))), outTy, span);
		}
		return CoreAst.mkExpr(EExt(TENonNullAssert(idxExpr)), outTy, span);
	}

	/**
	 * Lowers array literal declarations (`[a, b, c]`).
	 */
	static function stmtContainsLoop(s:TStmt<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (s) {
			case SForIter(_, _, _, _) | SForRange(_, _, _, _, _, _) | SWhile(_, _, _): true;
			case SIf(_, thenBody, elseBody, _):
				var found = false;
				for (t in thenBody) {
					if (stmtContainsLoop(t)) {
						found = true;
						break;
					}
				}
				if (!found && elseBody != null) {
					for (e in elseBody) {
						if (stmtContainsLoop(e)) {
							found = true;
							break;
						}
					}
				}
				found;
			case SBlock(body, _):
				var found = false;
				for (b in body) {
					if (stmtContainsLoop(b)) {
						found = true;
						break;
					}
				}
				found;
			case _: false;
		};
	}

	static function collectTailExprToArray(
		s:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		accIdent:String,
		elemTy:TType<TsTyExt>
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var accTy = CoreAst.arrayType(elemTy, false);
		return switch (s) {
			case SSwitch(subj, arms, defaultArm, sp):
				var newArms = [];
				for (arm in arms) {
					var newBody = [];
					for (i in 0...arm.body.length) {
						newBody.push(i == arm.body.length - 1 ? collectTailExprToArray(arm.body[i], accIdent, elemTy) : arm.body[i]);
					}
					newArms.push({pattern: arm.pattern, guard: arm.guard, body: newBody});
				}
				var newDef:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
				if (defaultArm != null) {
					var db = [];
					for (i in 0...defaultArm.length) {
						db.push(i == defaultArm.length - 1 ? collectTailExprToArray(defaultArm[i], accIdent, elemTy) : defaultArm[i]);
					}
					newDef = db;
				}
				SSwitch(subj, newArms, newDef, sp);
			case SExpr(e, sp):
				switch (e.kind) {
					case EBlockExpr(bstmts, btail):
						if (btail != null) {
							var newB = bstmts.copy();
							newB.push(SExpr(CoreAst.mkExpr(
								ECall(TCTMethod(CoreAst.mkExpr(EIdent(accIdent), accTy, sp), "push"), [btail]),
								CoreAst.voidType(),
								btail.span
							), btail.span));
							SBlock(newB, sp);
						} else if (bstmts.length > 0) {
							var newB = [];
							for (i in 0...bstmts.length) {
								newB.push(i == bstmts.length - 1 ? collectTailExprToArray(bstmts[i], accIdent, elemTy) : bstmts[i]);
							}
							SBlock(newB, sp);
						} else {
							s;
						}
					case _:
						var pushCall = CoreAst.mkExpr(
							ECall(TCTMethod(CoreAst.mkExpr(EIdent(accIdent), accTy, sp), "push"), [e]),
							CoreAst.voidType(),
							sp
						);
						SExpr(pushCall, sp);
				}
			case SIf(cond, thenBody, elseBody, sp):
				var nt = [];
				for (i in 0...thenBody.length) {
					nt.push(i == thenBody.length - 1 ? collectTailExprToArray(thenBody[i], accIdent, elemTy) : thenBody[i]);
				}
				var ne:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
				if (elseBody != null) {
					var arr = [];
					for (i in 0...elseBody.length) {
						arr.push(i == elseBody.length - 1 ? collectTailExprToArray(elseBody[i], accIdent, elemTy) : elseBody[i]);
					}
					ne = arr;
				}
				SIf(cond, nt, ne, sp);
			case SForIter(name, iter, body, sp):
				var nb = [];
				for (i in 0...body.length) {
					nb.push(i == body.length - 1 ? collectTailExprToArray(body[i], accIdent, elemTy) : body[i]);
				}
				SForIter(name, iter, nb, sp);
			case SForRange(name, start, end, inc, body, sp):
				var nb = [];
				for (i in 0...body.length) {
					nb.push(i == body.length - 1 ? collectTailExprToArray(body[i], accIdent, elemTy) : body[i]);
				}
				SForRange(name, start, end, inc, nb, sp);
			case SWhile(cond, body, sp):
				var nb = [];
				for (i in 0...body.length) {
					nb.push(i == body.length - 1 ? collectTailExprToArray(body[i], accIdent, elemTy) : body[i]);
				}
				SWhile(cond, nb, sp);
			case SBlock(body, sp):
				var nb = [];
				for (i in 0...body.length) {
					nb.push(i == body.length - 1 ? collectTailExprToArray(body[i], accIdent, elemTy) : body[i]);
				}
				SBlock(nb, sp);
			case _: s;
		};
	}

	public static function lowerArrayDecl(
		elements:Array<IrExpr>,
		arrTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var tTy = lowerType(arrTy);
		var out = lowerExprList(elements, lowerExpr);
		if (out.length == 1) {
			var flatStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var cur:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = out[0];
			var collected:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
			var ok = true;
			while (cur != null) {
				switch (cur.kind) {
					case EBlockExpr(stmts, tail):
						for (st in stmts) collected.push(st);
						cur = tail;
					case _:
						ok = false;
						break;
				}
			}
			if (ok && collected.length > 0) {
				flatStmts = collected;
			}
			if (flatStmts != null) {
				var hasLoop = false;
				for (st in flatStmts) {
					if (stmtContainsLoop(st)) {
						hasLoop = true;
						break;
					}
				}
				if (hasLoop) {
					var elemTy = switch (tTy) {
						case TTyArray(et, _): et;
						case _: out[0].ty;
					};
					var accName = "__comp_" + Std.string(prevTmpCounter);
					prevTmpCounter = prevTmpCounter + 1;
					var accTy = CoreAst.arrayType(elemTy, false);
					var newStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [
						SLocal(accName, accTy, TMConst, CoreAst.mkExpr(EArrayLit([]), accTy, span), span)
					];
					for (st in flatStmts) {
						newStmts.push(stmtContainsLoop(st) ? collectTailExprToArray(st, accName, elemTy) : st);
					}
					return CoreAst.mkExpr(EBlockExpr(newStmts, CoreAst.mkExpr(EIdent(accName), accTy, span)), tTy, span);
				}
			}
		}
		return CoreAst.mkExpr(EArrayLit(out), tTy, span);
	}

	/**
	 * Lowers anonymous object literal declarations (`{ k: v, ... }`).
	 */
	public static function lowerObjectDecl(
		fields:Array<IrObjectField>,
		objTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredFields:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>}> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			loweredFields.push({
				name: f.name,
				value: lowerExpr(f.expr)
			});
			i = i + 1;
		}
		return CoreAst.mkExpr(ERecordLit(null, loweredFields), lowerType(objTy), span);
	}

	/**
	 * Lowers `EIf` expressions and ternaries, collapsing canonical null-check
	 * patterns (`x != null ? x : fb` / `x == null ? fb : x`) into
	 * `TENullishCoalesce`.
	 */
	public static function lowerIfExpr(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var outTy = lowerType(ty);
		if (elseBranch != null) {
			var coalesced = tryExtractNullCoalesce(cond, thenBranch, elseBranch);
			if (coalesced != null) {
				return lowerNullCoalesce(coalesced.left, coalesced.right, ty, span, lowerExpr, lowerType);
			}
			var tsThen = lowerExpr(thenBranch);
			var tsElse = lowerExpr(elseBranch);
			if (isGuaranteedNonNullInCond(cond, thenBranch, true)) {
				tsThen = narrowNullableIndexRead(tsThen);
			}
			if (isGuaranteedNonNullInCond(cond, elseBranch, false)) {
				tsElse = narrowNullableIndexRead(tsElse);
			}
			return CoreAst.mkExpr(
				ECond(lowerExpr(cond), tsThen, tsElse),
				outTy,
				span
			);
		}
		var undef = CoreAst.mkExpr(EIdent("(undefined as never)"), outTy, span);
		return CoreAst.mkExpr(ECond(lowerExpr(cond), lowerExpr(thenBranch), undef), outTy, span);
	}

	/**
	 * Resolves a static call target via `SymbolOwnershipTable`.
	 */
	static var activeTypeAliases:Array<{fullName:String, alias:String}> = [];

	public static function setActiveTypeAliases(aliases:Array<{fullName:String, alias:String}>):Void {
		activeTypeAliases = aliases;
	}

	public static function lookupActiveAlias(fullName:String):Null<String> {
		var i = 0;
		while (i < activeTypeAliases.length) {
			if (activeTypeAliases[i].fullName == fullName) {
				return activeTypeAliases[i].alias;
			}
			i = i + 1;
		}
		return null;
	}

	public static function resolveStaticCallTarget(
		ownerFullName:String,
		memberName:String,
		ownership:SymbolOwnershipTable
	):TCallTarget<TsStmtExt, TsExprExt, TsTyExt> {
		var fullCallName = ownerFullName + "." + memberName;
		var topLevel = ownership.resolveTopLevelFunc(fullCallName);
		if (topLevel != null) {
			return TCTFreeFunc(topLevel.fnName, null);
		}
		var aliased = lookupActiveAlias(ownerFullName);
		if (aliased != null) {
			return TCTStaticMethod(aliased, memberName);
		}
		var owner = ownership.ownerOf(ownerFullName);
		if (owner != null) {
			return switch (owner) {
				case SOExtern(_, targetSymbol):
					TCTStaticMethod(targetSymbol, memberName);
				case SORuntimeBuiltin(_),
					SOStdGuaranteed(_),
					SOTestResident(_),
					SOUserModule(_),
					SOTopLevelFunc(_, _):
					TCTStaticMethod(SymbolOwnershipTable.shortNameOf(ownerFullName), memberName);
			};
		}
		return TCTStaticMethod(SymbolOwnershipTable.shortNameOf(ownerFullName), memberName);
	}

	static function lowerDirectStdFunc(
		fullName:String,
		args:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		outTy:TType<TsTyExt>,
		span:IrSpan
	):Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> {
		var shortName = SymbolOwnershipTable.shortNameOf(fullName);
		return switch (shortName) {
			case "log" | "println" | "print" | "trace":
				CoreAst.mkExpr(ECall(TCTStaticMethod("console", "log"), args), outTy, span);
			case "eprintln":
				CoreAst.mkExpr(ECall(TCTStaticMethod("console", "error"), args), outTy, span);
			case "args":
				if (fullName == "std.Process.args" || fullName == "Process.args" || fullName == "Sys.args" || fullName == "args") {
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringArgs", null), []), outTy, span);
				} else {
					null;
				}
			case "exit":
				if (fullName == "std.Process.exit" || fullName == "Process.exit" || fullName == "Sys.exit" || fullName == "exit") {
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringExit", null), args), outTy, span);
				} else {
					null;
				}
			case "normalize":
				if (fullName == "std.Path.normalize" || fullName == "Path.normalize" || fullName == "haxe.io.Path.normalize" || fullName == "normalize") {
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringPathNormalize", null), args), outTy, span);
				} else {
					null;
				}
			case "dirname":
				if (fullName == "std.Path.dirname" || fullName == "Path.dirname" || fullName == "haxe.io.Path.directory" || fullName == "dirname") {
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringPathDirname", null), args), outTy, span);
				} else {
					null;
				}
			case "join":
				if (fullName == "std.Path.join" || fullName == "Path.join" || fullName == "haxe.io.Path.join" || fullName == "join") {
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringPathJoin", null), args), outTy, span);
				} else {
					null;
				}
			case "Ok":
				if (args.length == 1) {
					CoreAst.mkExpr(
						EExt(TEInlineObjectLit([
							{name: "ok", value: CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), span), isShorthand: false},
							{name: "value", value: args[0], isShorthand: false}
						])),
						outTy,
						span
					);
				} else {
					null;
				}
			case "Err":
				if (args.length == 1) {
					CoreAst.mkExpr(
						EExt(TEInlineObjectLit([
							{name: "ok", value: CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), span), isShorthand: false},
							{name: "error", value: args[0], isShorthand: false}
						])),
						outTy,
						span
					);
				} else {
					null;
				}
			case _:
				null;
		};
	}

	static function lowerStaticStdCall(
		ownerFullName:String,
		fieldName:String,
		rawArgs:Array<IrExpr>,
		args:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		outTy:TType<TsTyExt>,
		span:IrSpan,
		?view:IrView
	):Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> {
		if (ownerFullName == "Math" || ownerFullName == "std.Math") {
			if (fieldName == "isNaN" || fieldName == "isFinite") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("Number", fieldName), args), outTy, span);
			}
			if (fieldName == "ffloor") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("Math", "floor"), args), outTy, span);
			}
			if (fieldName == "fceil") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("Math", "ceil"), args), outTy, span);
			}
			if (fieldName == "fround") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("Math", "round"), args), outTy, span);
			}
			return CoreAst.mkExpr(ECall(TCTStaticMethod("Math", fieldName), args), outTy, span);
		}
		if (ownerFullName == "Std" || ownerFullName == "std.Std") {
			return switch (fieldName) {
				case "string":
					if (rawArgs.length == 1 && isParameterlessEnumLiteral(rawArgs[0], view)) {
						CoreAst.mkExpr(EField(args[0], "tag"), outTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTFreeFunc("boringToString", null), args), outTy, span);
					}
				case "int":
					var fastIntDiv = false;
					if (args.length == 1) {
						switch (args[0].kind) {
							case EBinary(TBDiv, lhs, rhs):
								var lhsIsInt32 = switch (lhs.ty) {
									case TTyScalar(TSInt32): true;
									case _: false;
								};
								var rhsIsSafeDiv = switch (rhs.kind) {
									case ELit(TLInt(v, _, _)):
										var parsed = Std.parseInt(v);
										parsed != null && (parsed >= 2 || parsed <= -2);
									case _: false;
								};
								if (lhsIsInt32 && rhsIsSafeDiv) {
									fastIntDiv = true;
								}
							case _:
						}
					}
					if (fastIntDiv) {
						CoreAst.mkExpr(EBinary(TBBitOr, args[0], CoreAst.mkExpr(ELit(TLInt("0", 32, true)), outTy, span)), outTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTStaticMethod("Math", "trunc"), args), outTy, span);
					}
				case "parseFloat":
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringParseFloat", null), args), outTy, span);
				case "isOfType":
					if (args.length == 2) {
						CoreAst.mkExpr(EExt(TEInstanceOf(args[0], args[1])), outTy, span);
					} else {
						null;
					}
				case "parseInt":
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringParseInt", null), args), outTy, span);
				case _:
					null;
			};
		}
		if (ownerFullName == "String" || ownerFullName == "std.String") {
			if (fieldName == "fromCharCode" || fieldName == "fromCodePoint") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("String", "fromCodePoint"), args), outTy, span);
			}
		}
		if (ownerFullName == "StringTools" || ownerFullName == "std.StringTools") {
			if (fieldName == "hex" && (args.length == 1 || args.length == 2)) {
				var unsignedArg = CoreAst.mkExpr(
					EBinary(TBUShr, args[0], CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span)),
					CoreAst.uint32Type(),
					span
				);
				var toStr = CoreAst.mkExpr(
					ECall(TCTMethod(unsignedArg, "toString"), [CoreAst.mkExpr(ELit(TLInt("16", 32, true)), CoreAst.int32Type(), span)]),
					outTy,
					span
				);
				var upper = CoreAst.mkExpr(ECall(TCTMethod(toStr, "toUpperCase"), []), outTy, span);
				if (args.length == 1) {
					return upper;
				}
				var isZeroDigits = switch (args[1].kind) {
					case ELit(TLInt("0", _, _)): true;
					case _: false;
				};
				if (isZeroDigits) {
					return upper;
				}
				return CoreAst.mkExpr(
					ECall(TCTMethod(upper, "padStart"), [args[1], CoreAst.mkExpr(ELit(TLString("0")), outTy, span)]),
					outTy,
					span
				);
			}
		}
		if (ownerFullName == "std.UString" || ownerFullName == "UString" || ownerFullName == "std.UStringRT" || ownerFullName == "UStringRT") {
			if (fieldName == "count" && args.length == 1) {
				var arrFrom = CoreAst.mkExpr(ECall(TCTStaticMethod("Array", "from"), args), TTyArray(CoreAst.stringType(), false), span);
				return CoreAst.mkExpr(EField(arrFrom, "length"), outTy, span);
			}
			if (fieldName == "at" && args.length == 2) {
				var isIntRet = switch (outTy) {
					case TTyScalar(TSInt32) | TTyScalar(TSInt64): true;
					case _: false;
				};
				if (isIntRet) {
					var cpCall = CoreAst.mkExpr(ECall(TCTStaticMethod("UString", "at"), args), TTyNullable(CoreAst.int32Type()), span);
					return CoreAst.mkExpr(EExt(TENullishCoalesce(cpCall, CoreAst.mkExpr(ELit(TLInt("-1", 32, true)), CoreAst.int32Type(), span))), outTy, span);
				}
			}
			if ((ownerFullName == "std.UStringRT" || ownerFullName == "UStringRT") && fieldName == "fromCodePoint" && args.length == 1) {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("String", "fromCodePoint"), args), outTy, span);
			}
			if (ownerFullName == "std.UStringRT" || ownerFullName == "UStringRT") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("UString", fieldName), args), outTy, span);
			}
		}
		if (ownerFullName == "std.SortedMap" || ownerFullName == "SortedMap") {
			if (fieldName == "builder") {
				var typeArgs:Array<TType<TsTyExt>> = switch (outTy) {
					case TTyNamed(_, _, ta): ta;
					case _: [];
				};
				var cmpName = sortedComparatorForKeyType(typeArgs.length > 0 ? typeArgs[0] : null, view);
				var cmpIdent = CoreAst.mkExpr(EIdent(cmpName), TTyExt(TTUnknown), span);
				var emptyKeys = CoreAst.mkExpr(EArrayLit([]), TTyArray(TTyExt(TTUnknown), false), span);
				var emptyVals = CoreAst.mkExpr(EArrayLit([]), TTyArray(TTyExt(TTUnknown), false), span);
				return CoreAst.mkExpr(ECall(TCTNew("SortedMapTableBuilder", typeArgs), [emptyKeys, emptyVals, cmpIdent]), outTy, span);
			}
		}
		if (ownerFullName == "std.SortedSet" || ownerFullName == "SortedSet") {
			if (fieldName == "builder") {
				var typeArgs:Array<TType<TsTyExt>> = switch (outTy) {
					case TTyNamed(_, _, ta): ta;
					case _: [];
				};
				var cmpName = sortedComparatorForKeyType(typeArgs.length > 0 ? typeArgs[0] : null, view);
				var cmpIdent = CoreAst.mkExpr(EIdent(cmpName), TTyExt(TTUnknown), span);
				var emptyKeys = CoreAst.mkExpr(EArrayLit([]), TTyArray(TTyExt(TTUnknown), false), span);
				return CoreAst.mkExpr(ECall(TCTNew("SortedSetTableBuilder", typeArgs), [emptyKeys, cmpIdent]), outTy, span);
			}
		}
		if (ownerFullName == "Type" || ownerFullName == "std.Type") {
			if (fieldName == "enumConstructor" && args.length == 1) {
				var target = args[0];
				var isNullArg = (switch (target.ty) {
					case TTyNullable(_): true;
					case _: false;
				}) || (switch (target.kind) {
					case ECall(TCTFreeFunc("boringCreateEnum", _), _): true;
					case _: false;
				}) || (rawArgs.length == 1 && switch (rawArgs[0].ty) {
					case TNull(_): true;
					case TAbstract(afn, _, _) if (afn == "Null" || afn == "StdTypes.Null"): true;
					case _: false;
				});
				if (isNullArg) {
					target = CoreAst.mkExpr(EExt(TENonNullAssert(target)), target.ty, span);
				}
				return CoreAst.mkExpr(EField(target, "tag"), outTy, span);
			}
			if (fieldName == "createEnum" && args.length == 2) {
				return CoreAst.mkExpr(
					ECall(TCTFreeFunc("boringCreateEnum", null), [args[0], args[1]]),
					outTy,
					span
				);
			}
			if (fieldName == "allEnums" && rawArgs.length == 1 && view != null) {
				var enumFullName:Null<String> = switch (rawArgs[0].kind) {
					case ETypeExpr(fn): fn;
					case _: null;
				};
				if (enumFullName != null) {
					var en = view.getEnum(enumFullName);
					if (en != null) {
						var elems:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						var ci = 0;
						while (ci < en.ctors.length) {
							var ctor = en.ctors[ci];
							if (ctor.args.length == 0) {
								elems.push(CoreAst.mkExpr(EQualifiedIdent(en.name, ctor.name), TTyNamed(en.fullName, en.name, []), span));
							}
							ci = ci + 1;
						}
						return CoreAst.mkExpr(EArrayLit(elems), outTy, span);
					}
				}
			}
		}
		if (ownerFullName == "Result" || ownerFullName == "std.Result" || ownerFullName == "std.Result.Result" || ownerFullName == "bir.IrTypes.BirResult") {
			if (fieldName == "Ok" && args.length == 1) {
				return CoreAst.mkExpr(
					EExt(TEInlineObjectLit([
						{name: "ok", value: CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), span), isShorthand: false},
						{name: "value", value: args[0], isShorthand: false}
					])),
					outTy,
					span
				);
			}
			if (fieldName == "Err" && args.length == 1) {
				return CoreAst.mkExpr(
					EExt(TEInlineObjectLit([
						{name: "ok", value: CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), span), isShorthand: false},
						{name: "error", value: args[0], isShorthand: false}
					])),
					outTy,
					span
				);
			}
		}
		if (ownerFullName == "HostIo" || ownerFullName == "std.HostIo" || ownerFullName == "Console" || ownerFullName == "std.Console" || ownerFullName == "Sys" || ownerFullName == "haxe.Log" || ownerFullName == "Log") {
			return switch (fieldName) {
				case "log" | "println" | "print" | "trace":
					CoreAst.mkExpr(ECall(TCTStaticMethod("console", "log"), args), outTy, span);
				case "eprintln" | "error":
					CoreAst.mkExpr(ECall(TCTStaticMethod("console", "error"), args), outTy, span);
				case _:
					null;
			};
		}
		if (ownerFullName == "Process" || ownerFullName == "std.Process" || ownerFullName == "Sys") {
			return switch (fieldName) {
				case "args":
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringArgs", null), []), outTy, span);
				case "exit":
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringExit", null), args), outTy, span);
				case _:
					null;
			};
		}
		if (ownerFullName == "haxe.io.Bytes" || ownerFullName == "Bytes" || ownerFullName == "std.Bytes") {
			return switch (fieldName) {
				case "alloc" | "ofString" | "ofData":
					CoreAst.mkExpr(ECall(TCTStaticMethod("Bytes", fieldName), args), outTy, span);
				case _:
					null;
			};
		}
		return null;
	}

	static function lowerInstanceStdCall(
		recvTy:IrType,
		recvExpr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		fieldName:String,
		args:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		outTy:TType<TsTyExt>,
		span:IrSpan
	):Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> {
		if (isArrayType(recvTy)) {
			return switch (fieldName) {
				case "copy":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "slice"), []), outTy, span);
				case "contains":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "includes"), args), outTy, span);
				case "insert":
					if (args.length == 2) {
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), span);
						CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "splice"), [args[0], zero, args[1]]), outTy, span);
					} else {
						null;
					}
				case "remove":
					CoreAst.mkExpr(EExt(TERuntimeHelperCall("__boring_array_remove", [recvExpr].concat(args))), outTy, span);
				case "resize":
					if (args.length == 1) {
						var lenField = CoreAst.mkExpr(EField(recvExpr, "length"), TTyScalar(TSInt32), span);
						CoreAst.mkExpr(EBlockExpr([SAssign(lenField, null, args[0], span)], null), outTy, span);
					} else {
						null;
					}
				case "pop" | "shift":
					var popCall = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, fieldName), args), outTy, span);
					CoreAst.mkExpr(EExt(TENullishCoalesce(popCall, CoreAst.mkExpr(ELit(TLNull), outTy, span))), outTy, span);
				case _:
					null;
			};
		}
		if (isStringType(recvTy)) {
			return switch (fieldName) {
				case "substr":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "substr"), args), outTy, span);
				case "charCodeAt":
					if (args.length == 1) {
						CoreAst.mkExpr(ECall(TCTFreeFunc("boringCharCodeAt", null), [recvExpr, args[0]]), outTy, span);
					} else {
						null;
					}
				case "toLowerCase" | "toUpperCase" | "indexOf" | "lastIndexOf" | "split" | "charAt" | "startsWith" | "endsWith" | "trim" | "replace":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, fieldName), args), outTy, span);
				case _:
					null;
			};
		}
		if (isHashMapType(recvTy)) {
			var wrapKey = function(rawArgs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>):Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> {
				if (rawArgs.length == 0 || !hashMapNeedsDictKey(recvTy)) {
					return rawArgs;
				}
				var out = rawArgs.copy();
				out[0] = CoreAst.mkExpr(ECall(TCTFreeFunc("dictKey", null), [rawArgs[0]]), rawArgs[0].ty, span);
				return out;
			};
			return switch (fieldName) {
				case "exists":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "has"), wrapKey(args)), outTy, span);
				case "remove":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "delete"), wrapKey(args)), outTy, span);
				case "get":
					var getCall = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "get"), wrapKey(args)), outTy, span);
					CoreAst.mkExpr(EExt(TENullishCoalesce(getCall, CoreAst.mkExpr(ELit(TLNull), outTy, span))), outTy, span);
				case "set":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "set"), wrapKey(args)), outTy, span);
				case "clear" | "keys" | "values":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, fieldName), args), outTy, span);
				case _:
					null;
			};
		}
		if (isResultType(recvTy)) {
			return switch (fieldName) {
				case "isOk":
					CoreAst.mkExpr(EField(recvExpr, "ok"), outTy, span);
				case "isErr":
					CoreAst.mkExpr(EUnary(TUNot, CoreAst.mkExpr(EField(recvExpr, "ok"), CoreAst.boolType(), span)), outTy, span);
				case _:
					null;
			};
		}
		if (isStringBufType(recvTy)) {
			return switch (fieldName) {
				case "addChar":
					if (args.length == 1) {
						CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "addChar"), args), outTy, span);
					} else {
						null;
					}
				case "add":
					if (args.length == 1) {
						switch (args[0].kind) {
							case ECall(TCTStaticMethod("String", fnName), cpArgs)
								if ((fnName == "fromCodePoint" || fnName == "fromCharCode") && cpArgs.length == 1):
								CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "addChar"), cpArgs), outTy, span);
							case _:
								CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "add"), args), outTy, span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "add"), args), outTy, span);
					}
				case "addSub" | "toString":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, fieldName), args), outTy, span);
				case _:
					null;
			};
		}
		if (isBytesType(recvTy)) {
			return switch (fieldName) {
				case "get":
					if (args.length == 1) {
						var idx = CoreAst.mkExpr(EIndex(recvExpr, args[0]), outTy, span);
						CoreAst.mkExpr(EExt(TENullishCoalesce(idx, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), outTy, span))), outTy, span);
					} else {
						null;
					}
				case "set":
					if (args.length == 2) {
						var target = CoreAst.mkExpr(EIndex(recvExpr, args[0]), CoreAst.int32Type(), span);
						CoreAst.mkExpr(EBlockExpr([SAssign(target, null, args[1], span)], null), outTy, span);
					} else {
						null;
					}
				case "sub":
					if (args.length == 2) {
						var isPure = switch (args[0].kind) { case ELit(_) | EIdent(_): true; case _: false; };
						if (isPure) {
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, args[0], args[1]), CoreAst.int32Type(), span);
							CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "slice"), [args[0], endExpr]), outTy, span);
						} else {
							var offName = "_bytes_off_" + Std.string(prevTmpCounter);
							prevTmpCounter = prevTmpCounter + 1;
							var offRef = CoreAst.mkExpr(EIdent(offName), CoreAst.int32Type(), span);
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, offRef, args[1]), CoreAst.int32Type(), span);
							var callExpr = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "slice"), [offRef, endExpr]), outTy, span);
							CoreAst.mkExpr(EBlockExpr([SLocal(offName, CoreAst.int32Type(), TMConst, args[0], span)], callExpr), outTy, span);
						}
					} else {
						null;
					}
				case "blit":
					if (args.length == 4) {
						var isPure = switch (args[2].kind) { case ELit(_) | EIdent(_): true; case _: false; };
						if (isPure) {
							var srcEnd = CoreAst.mkExpr(EBinary(TBAdd, args[2], args[3]), CoreAst.int32Type(), span);
							var srcSlice = CoreAst.mkExpr(ECall(TCTMethod(args[1], "subarray"), [args[2], srcEnd]), outTy, span);
							CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "set"), [srcSlice, args[0]]), outTy, span);
						} else {
							var offName = "_bytes_off_" + Std.string(prevTmpCounter);
							prevTmpCounter = prevTmpCounter + 1;
							var offRef = CoreAst.mkExpr(EIdent(offName), CoreAst.int32Type(), span);
							var srcEnd = CoreAst.mkExpr(EBinary(TBAdd, offRef, args[3]), CoreAst.int32Type(), span);
							var srcSlice = CoreAst.mkExpr(ECall(TCTMethod(args[1], "subarray"), [offRef, srcEnd]), outTy, span);
							var callExpr = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "set"), [srcSlice, args[0]]), outTy, span);
							CoreAst.mkExpr(EBlockExpr([SLocal(offName, CoreAst.int32Type(), TMConst, args[2], span)], callExpr), outTy, span);
						}
					} else {
						null;
					}
				case "fill":
					if (args.length == 3) {
						var isPure = switch (args[0].kind) { case ELit(_) | EIdent(_): true; case _: false; };
						if (isPure) {
							var fillEnd = CoreAst.mkExpr(EBinary(TBAdd, args[0], args[1]), CoreAst.int32Type(), span);
							CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "fill"), [args[2], args[0], fillEnd]), outTy, span);
						} else {
							var offName = "_bytes_off_" + Std.string(prevTmpCounter);
							prevTmpCounter = prevTmpCounter + 1;
							var offRef = CoreAst.mkExpr(EIdent(offName), CoreAst.int32Type(), span);
							var fillEnd = CoreAst.mkExpr(EBinary(TBAdd, offRef, args[1]), CoreAst.int32Type(), span);
							var callExpr = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "fill"), [args[2], offRef, fillEnd]), outTy, span);
							CoreAst.mkExpr(EBlockExpr([SLocal(offName, CoreAst.int32Type(), TMConst, args[0], span)], callExpr), outTy, span);
						}
					} else {
						null;
					}
				case "getString":
					if (args.length == 2) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("Bytes", "getString"), [recvExpr, args[0], args[1]]), outTy, span);
					} else {
						null;
					}
				case "getFloat" | "getDouble":
					if (args.length == 1) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("Bytes", fieldName), [recvExpr, args[0]]), outTy, span);
					} else {
						null;
					}
				case "setFloat" | "setDouble":
					if (args.length == 2) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("Bytes", fieldName), [recvExpr, args[0], args[1]]), outTy, span);
					} else {
						null;
					}
				case "compare" | "toString":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, fieldName), args), outTy, span);
				case _:
					null;
			};
		}
		return null;
	}

	static function lowerMathConst(
		fieldName:String,
		outTy:TType<TsTyExt>,
		span:IrSpan
	):Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> {
		return switch (fieldName) {
			case "PI":
				CoreAst.mkExpr(EQualifiedIdent("Math", "PI"), outTy, span);
			case "NEGATIVE_INFINITY":
				CoreAst.mkExpr(ELit(TLFloat("-Infinity", 64)), outTy, span);
			case "POSITIVE_INFINITY":
				CoreAst.mkExpr(ELit(TLFloat("Infinity", 64)), outTy, span);
			case "NaN":
				CoreAst.mkExpr(ELit(TLFloat("NaN", 64)), outTy, span);
			case _:
				null;
		};
	}

	static function hashMapNeedsDictKey(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): hashMapNeedsDictKey(inner);
			case TTypedef(_, _, _, target): hashMapNeedsDictKey(target);
			case TClass(fullName, params) | TAbstract(fullName, params, _)
				if (fullName == "haxe.ds.HashMap" || fullName == "HashMap" || fullName == "std.HashMap" || fullName == "Map" || fullName == "std.Map"):
				if (params.length < 1) {
					false;
				} else {
					var kt = params[0];
					var unwrap = true;
					while (unwrap) {
						switch (kt) {
							case TNull(i): kt = i;
							case TTypedef(_, _, _, t): kt = t;
							case _: unwrap = false;
						}
					}
					switch (kt) {
						case TInt(_) | TFloat(_) | TBool | TString | TClass("String", _) | TClass("std.String", _): false;
						case _: true;
					}
				}
			case _: false;
		};
	}

	static function tryLowerUStringAtAsInt(
		e:IrExpr,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		span:IrSpan
	):Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> {
		return switch (e.kind) {
			case ECall({kind: EField({kind: ETypeExpr(owner)}, "at", _)}, args)
				if ((owner == "UString" || owner == "std.UString" || owner == "UStringRT" || owner == "std.UStringRT") && args.length == 2):
				var cpCall = CoreAst.mkExpr(
					ECall(TCTStaticMethod("UString", "at"), [lowerExpr(args[0]), lowerExpr(args[1])]),
					TTyNullable(CoreAst.int32Type()),
					span
				);
				CoreAst.mkExpr(EExt(TENullishCoalesce(cpCall, CoreAst.mkExpr(ELit(TLInt("-1", 32, true)), CoreAst.int32Type(), span))), CoreAst.int32Type(), span);
			case _: null;
		};
	}

	static function rewriteUStringAtAsInt(
		e:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		span:IrSpan
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (e.kind) {
			case ECall(TCTStaticMethod("UString", "at"), args) if (args.length == 2):
				var cpCall = CoreAst.mkExpr(
					ECall(TCTStaticMethod("UString", "at"), [args[0], args[1]]),
					TTyNullable(CoreAst.int32Type()),
					span
				);
				CoreAst.mkExpr(EExt(TENullishCoalesce(cpCall, CoreAst.mkExpr(ELit(TLInt("-1", 32, true)), CoreAst.int32Type(), span))), CoreAst.int32Type(), span);
			case EBlockExpr(stmts, tail) if (tail != null):
				var newTail = rewriteUStringAtAsInt(tail, span);
				if (newTail != tail) {
					CoreAst.mkExpr(EBlockExpr(stmts, newTail), CoreAst.int32Type(), e.span);
				} else {
					e;
				}
			case EBlockExpr(stmts, null) if (stmts.length > 0):
				var lastIdx = stmts.length - 1;
				switch (stmts[lastIdx]) {
					case SReturn(val, sp) if (val != null):
						var newVal = rewriteUStringAtAsInt(val, span);
						if (newVal != val) {
							var copy = stmts.copy();
							copy[lastIdx] = SReturn(newVal, sp);
							CoreAst.mkExpr(EBlockExpr(copy, null), CoreAst.int32Type(), e.span);
						} else {
							e;
						}
					case _: e;
				}
			case _: e;
		};
	}

	static function resolveEnumCtorTagComparison(
		enumSide:IrExpr,
		ctorSide:IrExpr,
		view:Null<IrView>
	):Null<String> {
		if (view == null) {
			return null;
		}
		var ty = enumSide.ty;
		var unwrap = true;
		while (unwrap) {
			switch (ty) {
				case TNull(inner): ty = inner;
				case TTypedef(_, _, _, target): ty = target;
				case _: unwrap = false;
			}
		}
		var enumFullName:Null<String> = switch (ty) {
			case TEnum(fn, _): fn;
			case _: null;
		};
		if (enumFullName == null) {
			return null;
		}
		var dotIdx = enumFullName.lastIndexOf(".");
		var enumShortName = dotIdx >= 0 ? enumFullName.substr(dotIdx + 1) : enumFullName;
		var ctorName:Null<String> = switch (ctorSide.kind) {
			case ETypeExpr(n):
				n.indexOf(".") >= 0 ? null : n;
			case EField(owner, fName, _):
				switch (owner.kind) {
					case ETypeExpr(on) if (on == enumFullName || on == enumShortName): fName;
					case _: null;
				}
			case _: null;
		};
		if (ctorName == null || ctorName.indexOf(".") >= 0) {
			return null;
		}
		var enumDecl = view.getEnum(enumFullName);
		if (enumDecl == null) {
			return null;
		}
		var i = 0;
		while (i < enumDecl.ctors.length) {
			if (enumDecl.ctors[i].name == ctorName) {
				return ctorName;
			}
			i = i + 1;
		}
		return null;
	}

	static function mapBinOp(op:IrBinOp):Null<TBinOp> {
		return switch (op) {
			case BOAdd: TBAdd;
			case BOSub: TBSub;
			case BOMul: TBMul;
			case BODiv: TBDiv;
			case BOMod: TBMod;
			case BOEq: TBEq;
			case BONotEq: TBNotEq;
			case BOLt: TBLt;
			case BOLtEq: TBLtEq;
			case BOGt: TBGt;
			case BOGtEq: TBGtEq;
			case BOAnd: TBBitAnd;
			case BOOr: TBBitOr;
			case BOXor: TBBitXor;
			case BOBoolAnd: TBBoolAnd;
			case BOBoolOr: TBBoolOr;
			case BOShl: TBShl;
			case BOShr: TBShr;
			case BOUShr: TBUShr;
			case BOAssign | BOAssignOp(_) | BOInterval | BOArrow: null;
		};
	}

	static function isFloatArithOp(op:IrBinOp):Bool {
		return switch (op) {
			case BOAdd | BOSub | BOMul | BODiv | BOMod: true;
			case _: false;
		};
	}

	public static function wrapFround(
		inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		ty:TType<TsTyExt>,
		span:IrSpan
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return CoreAst.mkExpr(EExt(TEMathFround(inner)), ty, span);
	}

	public static function maybeWrapFround(
		inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		ty:TType<TsTyExt>,
		span:IrSpan
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (inner.kind) {
			case EExt(TEMathFround(_)): inner;
			case _: wrapFround(inner, ty, span);
		};
	}

	static function tryExtractNullCoalesce(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:IrExpr
	):Null<{left:IrExpr, right:IrExpr}> {
		return switch (cond.kind) {
			case EBinOp(op, lhs, rhs):
				var checked:Null<IrExpr> = null;
				if (isNullConst(rhs)) {
					checked = lhs;
				} else if (isNullConst(lhs)) {
					checked = rhs;
				}
				if (checked == null) {
					return null;
				}
				if (op == BONotEq && sameLocalExpr(checked, thenBranch)) {
					return {left: thenBranch, right: elseBranch};
				}
				if (op == BOEq && sameLocalExpr(checked, elseBranch)) {
					return {left: elseBranch, right: thenBranch};
				}
				null;
			case _:
				null;
		};
	}

	static function isNullConst(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EConst(ICNull): true;
			case _: false;
		};
	}

	static function sameLocalExpr(a:IrExpr, b:IrExpr):Bool {
		return switch (a.kind) {
			case ELocal(va):
				switch (b.kind) {
					case ELocal(vb): va.id == vb.id;
					case _: false;
				}
			case _:
				false;
		};
	}

	static function sameIndexExpr(a:IrExpr, b:IrExpr):Bool {
		return switch ([a.kind, b.kind]) {
			case [EArray(ta, ia), EArray(tb, ib)]:
				sameLocalExpr(ta, tb) && samePureIndexKey(ia, ib);
			case _:
				false;
		};
	}

	static function samePureIndexKey(a:IrExpr, b:IrExpr):Bool {
		return switch ([a.kind, b.kind]) {
			case [ELocal(va), ELocal(vb)]: va.id == vb.id;
			case [EConst(ICInt(va)), EConst(ICInt(vb))]: va == vb;
			case _: false;
		};
	}

	static function isGuaranteedNonNullInCond(cond:IrExpr, target:IrExpr, positive:Bool):Bool {
		return switch (cond.kind) {
			case EBinOp(op, lhs, rhs):
				if (positive && op == BOBoolAnd) {
					isGuaranteedNonNullInCond(lhs, target, true) || isGuaranteedNonNullInCond(rhs, target, true);
				} else if (!positive && op == BOBoolOr) {
					isGuaranteedNonNullInCond(lhs, target, false) || isGuaranteedNonNullInCond(rhs, target, false);
				} else {
					var checked:Null<IrExpr> = null;
					if (isNullConst(rhs)) {
						checked = lhs;
					} else if (isNullConst(lhs)) {
						checked = rhs;
					}
					if (checked == null) {
						false;
					} else if (positive && op == BONotEq) {
						sameIndexExpr(checked, target);
					} else if (!positive && op == BOEq) {
						sameIndexExpr(checked, target);
					} else {
						false;
					}
				}
			case EUnOp(UONot, _, inner):
				isGuaranteedNonNullInCond(inner, target, !positive);
			case _:
				false;
		};
	}

	static function narrowNullableIndexRead(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (expr.kind) {
			case EExt(TENullishCoalesce(inner, {kind: ELit(TLNull)})):
				switch (inner.kind) {
					case EIndex(_, _):
						CoreAst.mkExpr(EExt(TENonNullAssert(inner)), expr.ty, expr.span);
					case _:
						expr;
				}
			case _:
				expr;
		};
	}

	static function staticOwnerOf(expr:IrExpr):Null<String> {
		return switch (expr.kind) {
			case ETypeExpr(fullName): fullName;
			case _: null;
		};
	}

	static function resolveTypeName(fullName:String, ownership:SymbolOwnershipTable):String {
		var aliased = lookupActiveAlias(fullName);
		if (aliased != null) {
			return aliased;
		}
		var owner = ownership.ownerOf(fullName);
		if (owner != null) {
			switch (owner) {
				case SOExtern(_, targetSymbol):
					return targetSymbol;
				case SORuntimeBuiltin(_),
					SOStdGuaranteed(_),
					SOTestResident(_),
					SOUserModule(_),
					SOTopLevelFunc(_, _):
			}
		}
		return SymbolOwnershipTable.shortNameOf(fullName);
	}

	static function lowerExprList(
		exprs:Array<IrExpr>,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>
	):Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var i = 0;
		while (i < exprs.length) {
			out.push(lowerExpr(exprs[i]));
			i = i + 1;
		}
		return out;
	}

	static function intSpecForType(ty:IrType):{bits:Int, isSigned:Bool} {
		return switch (ty) {
			case TInt(width):
				{bits: width == 0 ? 32 : width, isSigned: true};
			case TNull(inner):
				intSpecForType(inner);
			case TTypedef(_, _, _, target):
				intSpecForType(target);
			case TAbstract(fullName, _, _):
				switch (fullName) {
					case "haxe.Int64" | "Int64" | "std.Int64": {bits: 64, isSigned: true};
					case "UInt64" | "std.UInt64": {bits: 64, isSigned: false};
					case "UInt" | "UInt32" | "std.UInt32": {bits: 32, isSigned: false};
					case "Int16" | "std.Int16": {bits: 16, isSigned: true};
					case "UInt16" | "std.UInt16": {bits: 16, isSigned: false};
					case "Int8" | "std.Int8": {bits: 8, isSigned: true};
					case "UInt8" | "std.UInt8": {bits: 8, isSigned: false};
					case _: {bits: 32, isSigned: true};
				}
			case _:
				{bits: 32, isSigned: true};
		};
	}

	static function floatBitsForType(ty:IrType, floatRole:FloatRole):Int {
		if (isFloat32(ty, floatRole)) {
			return 32;
		}
		return 64;
	}

	public static function isFloat32(ty:IrType, floatRole:FloatRole):Bool {
		return switch (ty) {
			case TFloat(role):
				if (!activeBeepFloatRoleMode) {
					false;
				} else if (role == FRAccumulator) {
					false;
				} else if (role == FRValue) {
					true;
				} else {
					floatRole == FRValue;
				}
			case TNull(inner):
				isFloat32(inner, floatRole);
			case TTypedef(_, _, _, target):
				isFloat32(target, floatRole);
			case TAbstract(fullName, _, underlying):
				if (fullName == "Float32" || fullName == "std.Float32" || fullName == "Single") {
					true;
				} else {
					isFloat32(underlying, floatRole);
				}
			case _:
				false;
		};
	}

	static function isStringType(ty:IrType):Bool {
		return switch (ty) {
			case TString: true;
			case TNull(inner): isStringType(inner);
			case TTypedef(_, _, _, target): isStringType(target);
			case TClass(fullName, _): fullName == "String" || fullName == "std.String";
			case _: false;
		};
	}

	static function isArrayType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): isArrayType(inner);
			case TTypedef(_, _, _, target): isArrayType(target);
			case TClass(fullName, _) | TAbstract(fullName, _, _):
				fullName == "Array"
					|| fullName == "std.Array"
					|| fullName == "ReadOnlyArray"
					|| fullName == "std.ReadOnlyArray"
					|| fullName == "ReadOnlySlice"
					|| fullName == "std.ReadOnlySlice"
					|| fullName == "ReadOnlyInt32View"
					|| fullName == "std.ReadOnlyInt32View";
			case _: false;
		};
	}

	static function isHashMapType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): isHashMapType(inner);
			case TTypedef(_, _, _, target): isHashMapType(target);
			case TClass(fullName, _) | TAbstract(fullName, _, _):
				fullName == "Map"
					|| fullName == "haxe.ds.Map"
					|| fullName == "haxe.ds.StringMap"
					|| fullName == "haxe.ds.IntMap"
					|| fullName == "haxe.ds.HashMap"
					|| fullName == "HashMap"
					|| fullName == "std.HashMap";
			case _: false;
		};
	}

	static function isOptionType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): isOptionType(inner);
			case TTypedef(_, _, _, target): isOptionType(target);
			case TEnum(fullName, _): fullName == "Option" || fullName == "std.Option";
			case _: false;
		};
	}

	static function isResultType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): isResultType(inner);
			case TTypedef(_, _, _, target): isResultType(target);
			case TEnum(fullName, _):
				fullName == "std.Result.Result" || fullName == "std.Result" || fullName == "Result";
			case TAbstract(fullName, _, _):
				fullName == "std.Result.Result" || fullName == "std.Result" || fullName == "Result" || fullName == "BoringResult";
			case _: false;
		};
	}

	static function isStringBufType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): isStringBufType(inner);
			case TTypedef(_, _, _, target): isStringBufType(target);
			case TClass(fullName, _): fullName == "StringBuf" || fullName == "std.StringBuf";
			case _: false;
		};
	}

	static function isBytesType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): isBytesType(inner);
			case TTypedef(_, _, _, target): isBytesType(target);
			case TClass(fullName, _): fullName == "haxe.io.Bytes" || fullName == "Bytes" || fullName == "std.Bytes";
			case _: false;
		};
	}

	static function isValueWrapperType(ty:IrType):Bool {
		return switch (ty) {
			case TTypedef(_, _, _, target): isValueWrapperType(target);
			case TClass(fullName, _):
				fullName == "CodePoint" || fullName == "std.CodePoint" || fullName == "std.unicode.CodePoint"
				|| fullName == "Utf16Offset" || fullName == "std.Utf16Offset" || fullName == "std.unicode.Utf16Offset"
				|| fullName == "ByteOffset" || fullName == "std.ByteOffset" || fullName == "std.unicode.ByteOffset";
			case TAbstract(fullName, _):
				fullName == "CodePoint" || fullName == "std.CodePoint" || fullName == "std.unicode.CodePoint"
				|| fullName == "Utf16Offset" || fullName == "std.Utf16Offset" || fullName == "std.unicode.Utf16Offset"
				|| fullName == "ByteOffset" || fullName == "std.ByteOffset" || fullName == "std.unicode.ByteOffset";
			case _: false;
		};
	}

	static function sortedComparatorForKeyType(keyTy:Null<TType<TsTyExt>>, view:Null<IrView>):String {
		if (keyTy == null) {
			return "compareSortedKeys";
		}
		return switch (keyTy) {
			case TTyScalar(TSString):
				"compareSortedStrings";
			case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSUInt8 | TSUInt16 | TSUInt32 | TSChar):
				"compareSortedInts";
			case TTyNamed(fullName, localName, _):
				if (view != null) {
					var cls = view.getClass(fullName);
					if (cls != null && bir.IrTypes.IrTypeUtil.hasFlag(cls.metaFlags, bir.IrTypes.DeclMetaFlags.DATA_CLASS)) {
						return "compare" + localName;
					}
					var en = view.getEnum(fullName);
					if (en != null) {
						return "compare" + localName;
					}
					var td = view.getTypedef(fullName);
					if (td != null) {
						switch (td.target) {
							case TAnon(_, fields) if (fields.length > 0):
								return "compare" + localName;
							case _:
						}
					}
				}
				"compareSortedKeys";
			case _:
				"compareSortedKeys";
		};
	}

	static function isParameterlessEnumLiteral(arg:IrExpr, view:Null<IrView>):Bool {
		var cur = arg;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: break;
			}
		}
		switch (cur.kind) {
			case EField(target, fieldName, _):
				var owner = staticOwnerOf(target);
				if (owner != null && view != null) {
					var en = view.getEnum(owner);
					if (en != null) {
						var i = 0;
						while (i < en.ctors.length) {
							var ctor = en.ctors[i];
							if (ctor.name == fieldName && ctor.args.length == 0) {
								return true;
							}
							i = i + 1;
						}
					}
				}
				return false;
			case _:
				return false;
		}
	}

	static function resolveArgMetaInoutMask(args:Array<IrExpr>):Array<Bool> {
		var mask:Array<Bool> = [];
		var i = 0;
		while (i < args.length) {
			var isIo = switch (args[i].kind) {
				case EMeta(m, _): m.name == "inout" || m.name == "beep.inout";
				case _: false;
			};
			mask.push(isIo);
			i = i + 1;
		}
		return mask;
	}

	static function hasHostMeta(meta:Array<bir.IrAst.IrMetaEntry>):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == "host" || meta[i].name == ":host") {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function resolveHostStaticSig(
		view:Null<IrView>,
		ownerFullName:String,
		fieldName:String
	):Null<{paramTypes:Array<IrType>, retTy:IrType}> {
		if (view == null) {
			return null;
		}
		var cls = view.getClass(ownerFullName);
		if (cls != null) {
			var clsIsHost = hasHostMeta(cls.meta);
			var i = 0;
			while (i < cls.statics.length) {
				var sf = cls.statics[i];
				if (sf.name == fieldName && (clsIsHost || hasHostMeta(sf.meta))) {
					return switch (sf.kind) {
						case IFKMethod(fn):
							{paramTypes: [for (a in fn.args) a.ty], retTy: fn.retTy};
						case _: null;
					};
				}
				i = i + 1;
			}
		}
		var abs = view.getAbstract(ownerFullName);
		if (abs != null && abs.implFullName != null) {
			return resolveHostStaticSig(view, abs.implFullName, fieldName);
		}
		return null;
	}

	static function resolveHostMethodSig(
		view:Null<IrView>,
		recvTy:IrType,
		fieldName:String
	):Null<{paramTypes:Array<IrType>, retTy:IrType}> {
		if (view == null) {
			return null;
		}
		var curTy = recvTy;
		while (true) {
			switch (curTy) {
				case TNull(inner) | TTypedef(_, _, _, inner) | TTypeRef(inner): curTy = inner;
				case _: break;
			}
		}
		var clsName:Null<String> = switch (curTy) {
			case TClass(fn, _) | TInterface(fn, _): fn;
			case _: null;
		};
		if (clsName != null) {
			var cls = view.getClass(clsName);
			if (cls != null) {
				var clsIsHost = hasHostMeta(cls.meta);
				var i = 0;
				while (i < cls.fields.length) {
					var cf = cls.fields[i];
					if (cf.name == fieldName && (clsIsHost || hasHostMeta(cf.meta))) {
						return switch (cf.kind) {
							case IFKMethod(fn):
								{paramTypes: [for (a in fn.args) a.ty], retTy: fn.retTy};
							case _: null;
						};
					}
					i = i + 1;
				}
				if (cls.superClass != null) {
					return resolveHostMethodSig(view, cls.superClass, fieldName);
				}
			}
		}
		return null;
	}

	static function applyMethodInoutMask(fn:bir.IrAst.IrFunc, mask:Array<Bool>):Void {
		var ai = 0;
		while (ai < fn.args.length && ai < mask.length) {
			if (fn.args[ai].isInout) {
				mask[ai] = true;
			}
			ai = ai + 1;
		}
	}

	static function resolveStaticInoutMask(
		view:Null<IrView>,
		ownerFullName:String,
		fieldName:String,
		args:Array<IrExpr>
	):Array<Bool> {
		var mask = resolveArgMetaInoutMask(args);
		if (view == null) {
			return mask;
		}
		var cls = view.getClass(ownerFullName);
		if (cls != null) {
			var i = 0;
			while (i < cls.statics.length) {
				var sf = cls.statics[i];
				if (sf.name == fieldName) {
					switch (sf.kind) {
						case IFKMethod(fn): applyMethodInoutMask(fn, mask);
						case _:
					}
					return mask;
				}
				i = i + 1;
			}
		}
		var abs = view.getAbstract(ownerFullName);
		if (abs != null) {
			var si = 0;
			while (si < abs.statics.length) {
				var asf = abs.statics[si];
				if (asf.name == fieldName) {
					switch (asf.kind) {
						case IFKMethod(fn): applyMethodInoutMask(fn, mask);
						case _:
					}
					return mask;
				}
				si = si + 1;
			}
			if (abs.implFullName != null) {
				return resolveStaticInoutMask(view, abs.implFullName, fieldName, args);
			}
		}
		// Top-level function lookup across module classes when ownerFullName is a module name.
		var mod = view.getModule(ownerFullName);
		if (mod != null) {
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(mcls):
						var mi = 0;
						while (mi < mcls.statics.length) {
							var msf = mcls.statics[mi];
							if (msf.name == fieldName) {
								switch (msf.kind) {
									case IFKMethod(fn): applyMethodInoutMask(fn, mask);
									case _:
								}
								return mask;
							}
							mi = mi + 1;
						}
					case _:
				}
				di = di + 1;
			}
		}
		return mask;
	}

	static function resolveMethodInoutMask(
		view:Null<IrView>,
		recvTy:IrType,
		fieldName:String,
		args:Array<IrExpr>
	):Array<Bool> {
		var mask = resolveArgMetaInoutMask(args);
		if (view == null) {
			return mask;
		}
		var visited:Array<String> = [];
		resolveMethodInoutMaskRec(view, recvTy, fieldName, mask, visited);
		return mask;
	}

	static function resolveMethodInoutMaskRec(
		view:IrView,
		recvTy:IrType,
		fieldName:String,
		mask:Array<Bool>,
		visited:Array<String>
	):Bool {
		var curTy = recvTy;
		while (true) {
			switch (curTy) {
				case TNull(inner) | TTypedef(_, _, _, inner) | TTypeRef(inner): curTy = inner;
				case _: break;
			}
		}
		switch (curTy) {
			case TClass(fn, _) | TInterface(fn, _):
				if (visited.indexOf(fn) >= 0) {
					return false;
				}
				visited.push(fn);
				var cls = view.getClass(fn);
				if (cls != null) {
					var i = 0;
					while (i < cls.fields.length) {
						var cf = cls.fields[i];
						if (cf.name == fieldName) {
							switch (cf.kind) {
								case IFKMethod(mfn): applyMethodInoutMask(mfn, mask);
								case _:
							}
							return true;
						}
						i = i + 1;
					}
					if (cls.superClass != null && resolveMethodInoutMaskRec(view, cls.superClass, fieldName, mask, visited)) {
						return true;
					}
					var ii = 0;
					while (ii < cls.interfaces.length) {
						if (resolveMethodInoutMaskRec(view, cls.interfaces[ii], fieldName, mask, visited)) {
							return true;
						}
						ii = ii + 1;
					}
				}
				return false;
			case TAbstract(fn, _, underlying):
				if (visited.indexOf(fn) >= 0) {
					return false;
				}
				visited.push(fn);
				var abs = view.getAbstract(fn);
				if (abs != null) {
					var ai = 0;
					while (ai < abs.fields.length) {
						var af = abs.fields[ai];
						if (af.name == fieldName) {
							switch (af.kind) {
								case IFKMethod(mfn): applyMethodInoutMask(mfn, mask);
								case _:
							}
							return true;
						}
						ai = ai + 1;
					}
					if (abs.implFullName != null) {
						var implCls = view.getClass(abs.implFullName);
						if (implCls != null) {
							var si = 0;
							while (si < implCls.statics.length) {
								var sf = implCls.statics[si];
								if (sf.name == fieldName) {
									switch (sf.kind) {
										case IFKMethod(mfn):
											var off = mfn.args.length > 0 ? 1 : 0;
											var k = 0;
											while (k + off < mfn.args.length && k < mask.length) {
												if (mfn.args[k + off].isInout) {
													mask[k] = true;
												}
												k = k + 1;
											}
										case _:
									}
									return true;
								}
								si = si + 1;
							}
						}
					}
				}
				return resolveMethodInoutMaskRec(view, underlying, fieldName, mask, visited);
			case _:
				return false;
		}
	}

	static function makeInoutCallExpr(
		target:TCallTarget<TsStmtExt, TsExprExt, TsTyExt>,
		args:Array<IrExpr>,
		loweredArgs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		inoutMask:Array<Bool>,
		outTy:TType<TsTyExt>,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		lowerType:IrType->TType<TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var anyInout = false;
		var i = 0;
		while (i < inoutMask.length) {
			if (inoutMask[i]) {
				anyInout = true;
				break;
			}
			i = i + 1;
		}
		if (!anyInout) {
			return CoreAst.mkExpr(ECall(target, loweredArgs), outTy, span);
		}
		var preStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var postStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var callArgs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSInt32), span);
		i = 0;
		while (i < loweredArgs.length) {
			var isIo = i < inoutMask.length && inoutMask[i];
			if (!isIo) {
				callArgs.push(loweredArgs[i]);
			} else {
				var rawArg = args[i];
				while (true) {
					switch (rawArg.kind) {
						case EMeta(_, inner): rawArg = inner;
						case _: break;
					}
				}
				var forwardedName:Null<String> = switch (rawArg.kind) {
					case ELocal(v) if (isInoutVar(v)):
						(v.name == "this" && activeEscapeThis) ? "_this" : v.name;
					case _:
						null;
				};
				if (forwardedName != null) {
					var slotTy = TTyTuple([lowerType(rawArg.ty)]);
					callArgs.push(CoreAst.mkExpr(EIdent(forwardedName), slotTy, rawArg.span));
				} else {
					var slotName = "__inout_" + Std.string(inoutSlotCounter);
					var slotId = inoutSlotCounter;
					inoutSlotCounter = inoutSlotCounter + 1;
					var elemTy = lowerType(rawArg.ty);
					var slotTy = TTyTuple([elemTy]);
					var f32 = isFloat32(rawArg.ty, rawArg.floatRole);
					var initElem:TExpr<TsStmtExt, TsExprExt, TsTyExt>;
					var writebackTarget:TExpr<TsStmtExt, TsExprExt, TsTyExt>;
					switch (rawArg.kind) {
						case EArray(arrTarget, arrIdx):
							var baseName = "__inout_base_" + Std.string(slotId);
							var idxName = "__inout_idx_" + Std.string(slotId);
							var baseTy = lowerType(arrTarget.ty);
							var idxTy = lowerType(arrIdx.ty);
							preStmts.push(SLocal(baseName, baseTy, TMConst, lowerExpr(arrTarget), arrTarget.span));
							preStmts.push(SLocal(idxName, idxTy, TMConst, lowerExpr(arrIdx), arrIdx.span));
							var baseIdent = CoreAst.mkExpr(EIdent(baseName), baseTy, arrTarget.span);
							var idxIdent = CoreAst.mkExpr(EIdent(idxName), idxTy, arrIdx.span);
							var access = CoreAst.mkExpr(EIndex(baseIdent, idxIdent), elemTy, rawArg.span);
							initElem = access;
							writebackTarget = access;
						case EField(fldTarget, fldName, isStatic) if (!isStatic):
							var baseName = "__inout_base_" + Std.string(slotId);
							var baseTy = lowerType(fldTarget.ty);
							preStmts.push(SLocal(baseName, baseTy, TMConst, lowerExpr(fldTarget), fldTarget.span));
							var baseIdent = CoreAst.mkExpr(EIdent(baseName), baseTy, fldTarget.span);
							var access = CoreAst.mkExpr(EField(baseIdent, fldName), elemTy, rawArg.span);
							initElem = access;
							writebackTarget = access;
						case _:
							initElem = loweredArgs[i];
							writebackTarget = lowerExpr(rawArg);
					}
					if (f32) {
						initElem = maybeWrapFround(initElem, elemTy, rawArg.span);
					}
					var slotInit = CoreAst.mkExpr(ETupleLit([initElem]), slotTy, rawArg.span);
					preStmts.push(SLocal(slotName, slotTy, TMConst, slotInit, rawArg.span));
					var slotIdent = CoreAst.mkExpr(EIdent(slotName), slotTy, rawArg.span);
					callArgs.push(slotIdent);
					var slotRead = CoreAst.mkExpr(EIndex(slotIdent, zero), elemTy, rawArg.span);
					if (f32) {
						slotRead = maybeWrapFround(slotRead, elemTy, rawArg.span);
					}
					postStmts.push(SAssign(writebackTarget, null, slotRead, rawArg.span));
				}
			}
			i = i + 1;
		}
		var callExpr = CoreAst.mkExpr(ECall(target, callArgs), outTy, span);
		if (preStmts.length == 0 && postStmts.length == 0) {
			return callExpr;
		}
		var isVoid = switch (outTy) {
			case TTyScalar(TSVoid): true;
			case _: false;
		};
		if (isVoid) {
			var errName = "__inout_err_" + Std.string(inoutSlotCounter);
			inoutSlotCounter = inoutSlotCounter + 1;
			var errIdent = CoreAst.mkExpr(EIdent(errName), TTyExt(TTUnknown), span);
			preStmts.push(STryCatch([SExpr(callExpr, span)], errName, null, [SThrow(errIdent, span)], postStmts, span));
			return CoreAst.mkExpr(EBlockExpr(preStmts, null), outTy, span);
		}
		var resName = "__inout_res_" + Std.string(inoutSlotCounter);
		var errName = "__inout_err_" + Std.string(inoutSlotCounter);
		inoutSlotCounter = inoutSlotCounter + 1;
		var resIdent = CoreAst.mkExpr(EIdent(resName), outTy, span);
		var errIdent = CoreAst.mkExpr(EIdent(errName), TTyExt(TTUnknown), span);
		preStmts.push(SLocal(resName, outTy, TMVar, null, span));
		preStmts.push(STryCatch([SAssign(resIdent, null, callExpr, span)], errName, null, [SThrow(errIdent, span)], postStmts, span));
		return CoreAst.mkExpr(EBlockExpr(preStmts, resIdent), outTy, span);
	}

	public static function cacheLvalueOnce(
		lv:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		pre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		span:IrSpan
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (lv.kind) {
			case EExt(TENonNullAssert(inner)):
				var cachedInner = cacheLvalueOnce(inner, pre, span);
				CoreAst.mkExpr(EExt(TENonNullAssert(cachedInner)), lv.ty, span);
			case EExt(TENullishCoalesce(left, right)):
				var cachedLeft = cacheLvalueOnce(left, pre, span);
				CoreAst.mkExpr(EExt(TENullishCoalesce(cachedLeft, right)), lv.ty, span);
			case EIndex(base, idx):
				var effBase = base;
				var effIdx = idx;
				switch (base.kind) {
					case EIdent(_) | ELit(_):
					case _:
						var bn = "__lv_b_" + Std.string(prevTmpCounter);
						prevTmpCounter = prevTmpCounter + 1;
						pre.push(SLocal(bn, base.ty, TMConst, base, span));
						effBase = CoreAst.mkExpr(EIdent(bn), base.ty, span);
				}
				switch (idx.kind) {
					case EIdent(_) | ELit(_):
					case _:
						var ixn = "__lv_i_" + Std.string(prevTmpCounter);
						prevTmpCounter = prevTmpCounter + 1;
						pre.push(SLocal(ixn, idx.ty, TMConst, idx, span));
						effIdx = CoreAst.mkExpr(EIdent(ixn), idx.ty, span);
				}
				CoreAst.mkExpr(EIndex(effBase, effIdx), lv.ty, span);
			case EField(base, fName):
				var effBase = base;
				switch (base.kind) {
					case EIdent(_) | ELit(_):
					case _:
						var bn = "__lv_b_" + Std.string(prevTmpCounter);
						prevTmpCounter = prevTmpCounter + 1;
						pre.push(SLocal(bn, base.ty, TMConst, base, span));
						effBase = CoreAst.mkExpr(EIdent(bn), base.ty, span);
				}
				CoreAst.mkExpr(EField(effBase, fName), lv.ty, span);
			case _:
				lv;
		};
	}

	static function isDecimal128IrType(ty:IrType):Bool {
		return switch (ty) {
			case TClass(fullName, _): fullName == "std.Decimal128" || fullName == "Decimal128" || fullName == "Decimal";
			case _: false;
		};
	}
}

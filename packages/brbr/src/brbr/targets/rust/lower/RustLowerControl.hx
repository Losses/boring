package brbr.targets.rust.lower;

import bir.IrAst.IrCatch;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrVar;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

typedef RustLowerExprFn = IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>;
typedef RustLowerTypeFn = IrType->TType<RustTyExt>;
typedef RustLowerPatternFn = IrExpr->TPattern<RustStmtExt, RustExprExt, RustTyExt>;

typedef RustControlCallbacks = {
	lowerExpr:RustLowerExprFn,
	lowerType:RustLowerTypeFn,
	lowerPattern:RustLowerPatternFn,
	resolveEnumCtorFieldName:Null<String->String->Int->String>,
	?resolveEnumCtorByIndex:Null<String->Int->{name:String, hasFields:Bool}>,
	?onLocalThis:Null<Int->Void>,
	?onVarDecl:Null<IrVar->Null<IrExpr>->Void>
}

/**
 * Lowers structured BIR control-flow expressions and statements into Rust
 * Target AST statement and expression nodes. Uses injected callbacks to avoid
 * circular dependencies with other Rust lowering modules.
 */
class RustLowerControl {
	public static function lowerStmt(
		expr:IrExpr,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (expr.kind) {
			case EBlock(stmts):
				SBlock(lowerBlock(stmts, cb), expr.span);
			case EVar(v, init):
				lowerVar(v, init, expr.span, cb);
			case EIf(cond, thenBranch, elseBranch):
				lowerIfStmt(cond, thenBranch, elseBranch, expr.span, cb);
			case EWhile(cond, body, isDoWhile):
				lowerWhile(cond, body, isDoWhile, expr.span, cb);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				lowerRangeFor(iterVar, startExpr, endExpr, body, expr.span, cb);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				lowerSwitchStmt(subject, cases, defaultBody, isExhaustive, expr.span, cb);
			case ETry(body, catches):
				lowerTry(body, catches, expr.span, cb);
			case EThrow(value):
				SExt(RSThrowPanic(cb.lowerExpr(value)));
			case EReturn(value):
				SReturn(value != null ? cb.lowerExpr(value) : null, expr.span);
			case EBreak:
				SBreak(expr.span);
			case EContinue:
				SContinue(expr.span);
			case EBinOp(BOAssign, lhs, rhs):
				var cowAssign = switch (lhs.kind) {
					case EField(target, fieldName, false):
						var isSendable = target.ty != null && switch (target.ty) {
							case TAbstract(fn, _, _):
								fn == "std.Sendable" || fn == "Sendable" || fn == "std.CowValue" || fn == "CowValue";
							case TClass(fn, _):
								fn == "std.Sendable" || fn == "Sendable" || fn == "std.CowValue" || fn == "CowValue";
							case _: false;
						};
						if (isSendable) {
							var loweredTarget = cb.lowerExpr(target);
							var mutRefTarget = CoreAst.mkExpr(EExt(RERef(true, loweredTarget)), TTyExt(RTRef(true, null, loweredTarget.ty)), target.span);
							var makeMutCall = CoreAst.mkExpr(
								EExt(REPathCall(["std", "sync", "Arc", "make_mut"], [mutRefTarget])),
								loweredTarget.ty,
								target.span
							);
							var fieldLhs = CoreAst.mkExpr(EField(makeMutCall, RustImports.toSnakeCase(fieldName)), cb.lowerType(lhs.ty), lhs.span);
							SAssign(fieldLhs, null, cb.lowerExpr(rhs), expr.span);
						} else {
							null;
						}
					case _: null;
				};
				if (cowAssign != null) {
					cowAssign;
				} else {
					var lExpr = cb.lowerExpr(lhs);
					var rExpr = cb.lowerExpr(rhs);
					switch (lExpr.kind) {
						case EExt(REStaticMutexGet(staticKey)):
							SExpr(CoreAst.mkExpr(EExt(REStaticMutexSet(staticKey, rExpr)), CoreAst.unitType(), expr.span), expr.span);
						case _:
							SAssign(lExpr, null, rExpr, expr.span);
					}
				}
			case EBinOp(BOAssignOp(innerOp), lhs, rhs):
				var lExpr = cb.lowerExpr(lhs);
				var rExpr = cb.lowerExpr(rhs);
				switch (lExpr.kind) {
					case EExt(REStaticMutexGet(staticKey)):
						var combined = CoreAst.mkExpr(EBinary(RustLowerLitAndOp.mapBinOp(innerOp), lExpr, rExpr), lExpr.ty, expr.span);
						SExpr(CoreAst.mkExpr(EExt(REStaticMutexSet(staticKey, combined)), CoreAst.unitType(), expr.span), expr.span);
					case _:
						SAssign(lExpr, RustLowerLitAndOp.mapBinOp(innerOp), rExpr, expr.span);
				}
			case EMeta(_, inner):
				lowerStmt(inner, cb);
			case _:
				SExpr(cb.lowerExpr(expr), expr.span);
		};
	}

	public static function lowerBlockStmts(
		expr:IrExpr,
		cb:RustControlCallbacks
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (expr.kind) {
			case EBlock(stmts):
				lowerBlock(stmts, cb);
			case EMeta(_, inner):
				lowerBlockStmts(inner, cb);
			case _:
				[lowerStmt(expr, cb)];
		};
	}

	public static function isVmDropExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(meta, _):
				meta != null && (meta.name == "drop_local" || meta.name == ":drop_local");
			case ECall(callee, _):
				switch (callee.kind) {
					case ELocal(v):
						v.name == "drop_local" || v.name == "__drop_local";
					case EField(_, fieldName, _):
						fieldName == "drop_local" || fieldName == "__drop_local";
					case _: false;
				};
			case _: false;
		};
	}

	public static function tryUnwrapVmMoveExpr(e:IrExpr):Null<IrExpr> {
		return switch (e.kind) {
			case EMeta(meta, inner) if (meta != null && (meta.name == "move_local" || meta.name == ":move_local")):
				inner;
			case ECall(callee, args) if (args.length == 1):
				switch (callee.kind) {
					case ELocal(v) if (v.name == "move_local" || v.name == "__move_local"): args[0];
					case EField(_, fieldName, _) if (fieldName == "move_local" || fieldName == "__move_local"): args[0];
					case _: null;
				};
			case _: null;
		};
	}

	public static function isVmDropOrMoveExpr(e:IrExpr):Bool {
		return isVmDropExpr(e) || tryUnwrapVmMoveExpr(e) != null;
	}

	public static function lowerBlock(
		stmts:Array<IrExpr>,
		cb:RustControlCallbacks
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
		for (stmt in stmts) {
			if (isVmDropExpr(stmt)) {
				continue;
			}
			var movedInner = tryUnwrapVmMoveExpr(stmt);
			if (movedInner != null) {
				var isVoid = switch (stmt.ty) {
					case TVoid: true;
					case _: false;
				};
				if (isVoid) {
					continue;
				}
				out.push(lowerStmt(movedInner, cb));
				continue;
			}
			out.push(lowerStmt(stmt, cb));
		}
		return out;
	}

	public static function lowerVar(
		v:IrVar,
		init:Null<IrExpr>,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		if (cb.onVarDecl != null) {
			cb.onVarDecl(v, init);
		}
		var loweredTy:Null<TType<RustTyExt>> = cb.lowerType(v.ty);
		var loweredInit:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = init != null ? cb.lowerExpr(init) : null;
		if (init != null && loweredInit != null) {
			var targetIsIface = switch (v.ty) {
				case TInterface(_, _): true;
				case _: false;
			};
			var initIsIface = switch (init.ty) {
				case TInterface(_, _): true;
				case _: false;
			};
			if (targetIsIface && !initIsIface) {
				loweredInit = CoreAst.mkExpr(EExt(RERcRefCellNew(loweredInit)), loweredTy, span);
			} else {
				var needsCloneFromIndex = switch (init.kind) {
					case EArray(_, _):
						switch (v.ty) {
							case TString | TClass("Array", _): true;
							case _: false;
						}
					case ELocal(_):
						v.name == "_g1" && switch (v.ty) {
							case TClass("Array", _): true;
							case _: false;
						}
					case _: false;
				};
				if (needsCloneFromIndex) {
					loweredInit = CoreAst.mkExpr(EExt(REClone(loweredInit)), loweredTy, span);
				}
			}
		}
		// Default conservatively to immutable unless explicitly mutable in BIR;
		// RustMutInferPass refines mutability across assignments and borrows.
		var mutability:TMutability = v.isMutable ? TMVar : TMLet;
		if (loweredInit != null) {
			switch ([loweredTy, loweredInit.kind]) {
				case [TTyNamed(_, sName, []), EIdent(rName)] if (sName == rName):
					loweredInit = CoreAst.mkExpr(EExt(REStructLit(sName, [], null)), loweredTy, span);
				case _:
			}
		}
		if (v.name == "this" && cb.onLocalThis != null) {
			cb.onLocalThis(v.id);
		}
		var localName = v.name == "this" ? "this_val" : RustImports.toSnakeCase(v.name);
		return SLocal(localName, loweredTy, mutability, loweredInit, span);
	}

	public static function lowerIfStmt(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var loweredCond = cb.lowerExpr(cond);
		var thenStmts = lowerBlockStmts(thenBranch, cb);
		var elseStmts:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = elseBranch != null
			? lowerBlockStmts(elseBranch, cb)
			: null;
		return SIf(loweredCond, thenStmts, elseStmts, span);
	}

	public static function lowerIfExpr(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		resultTy:IrType,
		span:IrSpan,
		cb:RustControlCallbacks
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nullCheck = tryExtractNullCheckLocal(cond, cb);
		if (nullCheck != null && elseBranch != null) {
			var someBranch = nullCheck.isNotNull ? thenBranch : elseBranch;
			var noneBranch = nullCheck.isNotNull ? elseBranch : thenBranch;
			if (!irExprMutatesLocal(someBranch, nullCheck.varId) && !irExprMutatesLocal(noneBranch, nullCheck.varId)) {
				var optExpr = cb.lowerExpr(nullCheck.target);
				var bindName = RustImports.toSnakeCase(nullCheck.name);
				var someVal = branchToExpr(someBranch, cb);
				var noneVal = branchToExpr(noneBranch, cb);
				var arms = [
					{pat: PEnum("Option", "Some", [PBind(bindName, false)]), guard: null, value: someVal},
					{pat: PWildcard, guard: null, value: noneVal}
				];
				return CoreAst.mkExpr(EExt(REMatchArm(optExpr, arms)), cb.lowerType(resultTy), span);
			}
		}
		var loweredCond = cb.lowerExpr(cond);
		var loweredThen = branchToExpr(thenBranch, cb);
		var loweredElse:TExpr<RustStmtExt, RustExprExt, RustTyExt> = elseBranch != null
			? branchToExpr(elseBranch, cb)
			: CoreAst.mkExpr(ETupleLit([]), CoreAst.unitType(), span);
		var ty = cb.lowerType(resultTy);
		return CoreAst.mkExpr(EExt(REIfExpr(loweredCond, loweredThen, loweredElse)), ty, span);
	}

	static function isOptionIrType(ty:Null<IrType>, cb:RustControlCallbacks):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TNull(_): true;
			case TEnum(fn, _) if (fn == "Option" || fn == "std.Option"): true;
			case TAbstract(fn, _, _) if (fn == "Null" || fn == "StdTypes.Null"): true;
			case _:
				var lowered = cb.lowerType(ty);
				switch (lowered) {
					case TTyNullable(_): true;
					case _: false;
				}
		};
	}

	static function irExprMutatesLocal(expr:Null<IrExpr>, varId:Int):Bool {
		if (expr == null) return false;
		return switch (expr.kind) {
			case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
				var hits = switch (lhs.kind) {
					case ELocal(v): v.id == varId;
					case _: false;
				};
				hits || irExprMutatesLocal(lhs, varId) || irExprMutatesLocal(rhs, varId);
			case EUnOp(UOIncrement | UODecrement, _, operand):
				var hits = switch (operand.kind) {
					case ELocal(v): v.id == varId;
					case _: false;
				};
				hits || irExprMutatesLocal(operand, varId);
			case EBinOp(_, lhs, rhs):
				irExprMutatesLocal(lhs, varId) || irExprMutatesLocal(rhs, varId);
			case EUnOp(_, _, operand):
				irExprMutatesLocal(operand, varId);
			case EBlock(stmts):
				var hit = false;
				for (s in stmts) {
					if (irExprMutatesLocal(s, varId)) { hit = true; break; }
				}
				hit;
			case EIf(cond, thenB, elseB):
				irExprMutatesLocal(cond, varId) || irExprMutatesLocal(thenB, varId) || (elseB != null && irExprMutatesLocal(elseB, varId));
			case EWhile(cond, body, _):
				irExprMutatesLocal(cond, varId) || irExprMutatesLocal(body, varId);
			case ERangeFor(_, s, e, b):
				irExprMutatesLocal(s, varId) || irExprMutatesLocal(e, varId) || irExprMutatesLocal(b, varId);
			case ESwitch(subj, cases, def, _):
				if (irExprMutatesLocal(subj, varId)) return true;
				for (c in cases) {
					if (irExprMutatesLocal(c.body, varId)) return true;
				}
				def != null && irExprMutatesLocal(def, varId);
			case ETry(body, catches):
				if (irExprMutatesLocal(body, varId)) return true;
				for (c in catches) {
					if (irExprMutatesLocal(c.body, varId)) return true;
				}
				false;
			case ECall(callee, args):
				if (irExprMutatesLocal(callee, varId)) return true;
				for (a in args) {
					if (irExprMutatesLocal(a, varId)) return true;
				}
				false;
			case EVar(_, init):
				init != null && irExprMutatesLocal(init, varId);
			case EReturn(val) | EThrow(val):
				val != null && irExprMutatesLocal(val, varId);
			case ECast(inner, _, _) | EMeta(_, inner) | EField(inner, _, _):
				irExprMutatesLocal(inner, varId);
			case EArray(target, index):
				irExprMutatesLocal(target, varId) || irExprMutatesLocal(index, varId);
			case EFunction(func):
				func != null && func.body != null && irExprMutatesLocal(func.body, varId);
			case _:
				false;
		};
	}

	static function tryExtractNullCheckLocal(cond:IrExpr, cb:RustControlCallbacks):Null<{target:IrExpr, name:String, varId:Int, isNotNull:Bool}> {
		return switch (cond.kind) {
			case EBinOp(BONotEq, lhs, rhs):
				if (RustLowerLitAndOp.isNullConst(rhs)) {
					switch (lhs.kind) {
						case ELocal(v) if (isOptionIrType(v.ty, cb) && !v.isMutable): {target: lhs, name: v.name, varId: v.id, isNotNull: true};
						case _: null;
					}
				} else if (RustLowerLitAndOp.isNullConst(lhs)) {
					switch (rhs.kind) {
						case ELocal(v) if (isOptionIrType(v.ty, cb) && !v.isMutable): {target: rhs, name: v.name, varId: v.id, isNotNull: true};
						case _: null;
					}
				} else {
					null;
				}
			case EBinOp(BOEq, lhs, rhs):
				if (RustLowerLitAndOp.isNullConst(rhs)) {
					switch (lhs.kind) {
						case ELocal(v) if (isOptionIrType(v.ty, cb) && !v.isMutable): {target: lhs, name: v.name, varId: v.id, isNotNull: false};
						case _: null;
					}
				} else if (RustLowerLitAndOp.isNullConst(lhs)) {
					switch (rhs.kind) {
						case ELocal(v) if (isOptionIrType(v.ty, cb) && !v.isMutable): {target: rhs, name: v.name, varId: v.id, isNotNull: false};
						case _: null;
					}
				} else {
					null;
				}
			case _: null;
		};
	}

	public static function lowerWhile(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var bodyStmts = lowerBlockStmts(body, cb);
		if (isDoWhile) {
			return SDoWhile(bodyStmts, cb.lowerExpr(cond), span);
		}
		switch (cond.kind) {
			case EConst(ICBool(true)):
				return SExt(RSLoop(bodyStmts));
			case ECall(callee, args) if (args.length == 0):
				switch (callee.kind) {
					case EField(target, "keys", false):
						if (bodyStmts.length >= 1) {
							switch (bodyStmts[0]) {
								case SLocal(itemName, _, _, null, _):
									var rest = bodyStmts.slice(1);
									var iterExpr = cb.lowerExpr(target);
									switch (iterExpr.kind) {
										case EExt(REClone(clonedInner)): iterExpr = clonedInner;
										case _:
									}
									var keysCall = CoreAst.mkExpr(
										ECall(TCTMethod(CoreAst.mkExpr(ECall(TCTMethod(iterExpr, "keys"), []), iterExpr.ty, span), "cloned"), []),
										iterExpr.ty,
										span
									);
									var innerMapTy:Null<TType<RustTyExt>> = iterExpr.ty;
									while (innerMapTy != null) {
										switch (innerMapTy) {
											case TTyExt(RTRef(_, _, inner)): innerMapTy = inner;
											case _: break;
										}
									}
									var sortKeyTy:Null<TType<RustTyExt>> = switch (innerMapTy) {
										case TTyNamed(_, rn, [k, _]) if ((rn == "HashMap" || rn == "std::collections::HashMap" || StringTools.endsWith(rn, "::HashMap")) && switch (k) {
											case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSString | TSBool) | TTyNamed(_, "String", _): true;
											case _: false;
										}): k;
										case TTyNamed(_, "IntMap", _): CoreAst.int32Type();
										case TTyNamed(_, "StringMap", _): CoreAst.stringType();
										case _: null;
									};
									if (sortKeyTy != null) {
										var ksVecTy:TType<RustTyExt> = TTyArray(sortKeyTy, null);
										var ksName = "__sorted_keys";
										var ksIdent = CoreAst.mkExpr(EIdent(ksName), ksVecTy, span);
										var sortedIter = CoreAst.mkExpr(
											EBlockExpr([
												SLocal(ksName, ksVecTy, TMVar, CoreAst.mkExpr(ECall(TCTMethod(keysCall, "collect"), []), ksVecTy, span), span),
												SExpr(CoreAst.mkExpr(ECall(TCTMethod(ksIdent, "sort"), []), CoreAst.unitType(), span), span)
											], ksIdent),
											ksVecTy,
											span
										);
										return SForIter(itemName, sortedIter, rest, span);
									}
									return SForIter(itemName, keysCall, rest, span);
								case _:
							}
						}
					case EField(target, "iterator", false):
						if (bodyStmts.length >= 1) {
							switch (bodyStmts[0]) {
								case SLocal(itemName, _, _, null, _):
									var rest = bodyStmts.slice(1);
									var iterExpr = cb.lowerExpr(target);
									var iterCall = CoreAst.mkExpr(
										ECall(TCTMethod(CoreAst.mkExpr(ECall(TCTMethod(iterExpr, "iter"), []), iterExpr.ty, span), "cloned"), []),
										iterExpr.ty,
										span
									);
									return SForIter(itemName, iterCall, rest, span);
								case _:
							}
						}
					case _:
				}
			case _:
		}
		return SWhile(cb.lowerExpr(cond), bodyStmts, span);
	}

	public static function lowerRangeFor(
		iterVar:IrVar,
		startExpr:IrExpr,
		endExpr:IrExpr,
		body:IrExpr,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var start = cb.lowerExpr(startExpr);
		var end = cb.lowerExpr(endExpr);
		var bodyStmts = lowerBlockStmts(body, cb);
		return SForRange(RustImports.toSnakeCase(iterVar.name), start, end, false, bodyStmts, span);
	}

	public static function lowerIterFor(
		itemName:String,
		iterExpr:IrExpr,
		body:IrExpr,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var iter = cb.lowerExpr(iterExpr);
		var bodyStmts = lowerBlockStmts(body, cb);
		return SForIter(RustImports.toSnakeCase(itemName), iter, bodyStmts, span);
	}

	public static function lowerSwitchStmt(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		_isExhaustive:Bool,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var enumMatch = tryLowerEnumIndexSwitchExpr(subject, cases, defaultBody, null, span, cb);
		if (enumMatch != null) {
			return SExpr(enumMatch, span);
		}
		var loweredSubj = cb.lowerExpr(subject);
		var arms = new Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>>();
		for (c in cases) {
			var pat = lowerCasePattern(c.values, cb);
			var bodyStmts = lowerBlockStmts(c.body, cb);
			arms.push({
				pattern: pat,
				guard: null,
				body: bodyStmts
			});
		}
		var defaultArm:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = defaultBody != null
			? lowerBlockStmts(defaultBody, cb)
			: null;
		return SSwitch(loweredSubj, arms, defaultArm, span);
	}

	public static function lowerSwitchExpr(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		resultTy:IrType,
		span:IrSpan,
		cb:RustControlCallbacks
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var enumMatch = tryLowerEnumIndexSwitchExpr(subject, cases, defaultBody, resultTy, span, cb);
		if (enumMatch != null) {
			return enumMatch;
		}
		var loweredSubj = cb.lowerExpr(subject);
		var arms = new Array<{
			pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
			guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
			value:TExpr<RustStmtExt, RustExprExt, RustTyExt>
		}>();
		for (c in cases) {
			arms.push({
				pat: lowerCasePattern(c.values, cb),
				guard: null,
				value: branchToExpr(c.body, cb)
			});
		}
		if (defaultBody != null) {
			arms.push({
				pat: PWildcard,
				guard: null,
				value: branchToExpr(defaultBody, cb)
			});
		}
		return CoreAst.mkExpr(EExt(REMatchArm(loweredSubj, arms)), cb.lowerType(resultTy), span);
	}

	static function tryLowerEnumIndexSwitchExpr(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		resultTy:Null<IrType>,
		span:IrSpan,
		cb:RustControlCallbacks
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var enumSubject = switch (subject.kind) {
			case EEnumIndex(inner): inner;
			case _: return null;
		};
		var loweredSubj = cb.lowerExpr(enumSubject);
		var arms = new Array<RustStructEnumArm>();
		for (c in cases) {
			var bodyStmts = switch (c.body.kind) {
				case EBlock(s): s;
				case _: [c.body];
			};
			var enumName = "";
			var ctorName = "";
			var fields = new Array<{name:String, bind:String}>();
			var derefStmts = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
			var remaining = new Array<IrExpr>();
			var i = 0;
			while (i < bodyStmts.length) {
				var st = bodyStmts[i];
				var matchedParam = false;
				switch (st.kind) {
					case EVar(v, init):
						if (init != null) {
							switch (init.kind) {
								case EEnumParameter(_, eFull, cName, pIdx):
									if (enumName.length == 0) {
										enumName = RustLowerType.shortNameOf(eFull);
										ctorName = cName;
									}
									var fName = cb.resolveEnumCtorFieldName != null
										? cb.resolveEnumCtorFieldName(eFull, cName, pIdx)
										: ("p" + Std.string(pIdx));
									var bindName = RustImports.toSnakeCase(v.name);
									fields.push({
										name: RustImports.toSnakeCase(fName),
										bind: bindName
									});
									var loweredSubjTy = cb.lowerType(enumSubject.ty);
									var subjectIsRef = switch (loweredSubjTy) {
										case TTyExt(RTRef(_, _, _)): true;
										case _: false;
									};
									if (subjectIsRef && isCopyPrimitiveType(v.ty)) {
										var primTy = cb.lowerType(v.ty);
										derefStmts.push(SLocal(
											bindName,
											null,
											TMLet,
											CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent(bindName), primTy, st.span))), primTy, st.span),
											st.span
										));
									}
									matchedParam = true;
								case _:
							}
						}
					case _:
				}
				if (!matchedParam) {
					remaining.push(st);
				}
				i++;
			}
			var ctorIndicesForCase = extractEnumIndexValues(c.values);
			if (ctorName.length > 0 && ctorIndicesForCase != null && ctorIndicesForCase.length > 1) {
				return null;
			}
			// If no EEnumParameter was present, resolve variant name(s) by constructor index.
			var mkValExpr = function():TExpr<RustStmtExt, RustExprExt, RustTyExt> {
				if (resultTy == null) {
					if (remaining.length == 0 && derefStmts.length == 0) {
						return CoreAst.mkExpr(ETupleLit([]), CoreAst.unitType(), c.body.span);
					}
					var stmtList = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
					for (ds in derefStmts) {
						stmtList.push(ds);
					}
					for (st in remaining) {
						stmtList.push(lowerStmt(st, cb));
					}
					return CoreAst.mkExpr(EBlockExpr(stmtList, null), CoreAst.unitType(), c.body.span);
				}
				return if (remaining.length == 0) {
					CoreAst.mkExpr(ETupleLit([]), CoreAst.unitType(), c.body.span);
				} else if (remaining.length == 1 && derefStmts.length == 0) {
					branchToExpr(remaining[0], cb);
				} else {
					var prefix = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
					for (ds in derefStmts) {
						prefix.push(ds);
					}
					for (j in 0...(remaining.length - 1)) {
						prefix.push(lowerStmt(remaining[j], cb));
					}
					var tail = branchToExpr(remaining[remaining.length - 1], cb);
					CoreAst.mkExpr(EBlockExpr(prefix, tail), resultTy != null ? cb.lowerType(resultTy) : CoreAst.unitType(), c.body.span);
				};
			};
			if (ctorName.length == 0) {
				var enumFullFromSubj = switch (enumSubject.ty) {
					case TEnum(fn, _): fn;
					case _: "";
				};
				var ctorIndices = extractEnumIndexValues(c.values);
				if (enumFullFromSubj.length == 0 || ctorIndices == null || cb.resolveEnumCtorByIndex == null) {
					return null;
				}
				var shortEnum = RustLowerType.shortNameOf(enumFullFromSubj);
				for (ctorIdx in ctorIndices) {
					var info = cb.resolveEnumCtorByIndex(enumFullFromSubj, ctorIdx);
					if (info == null) {
						return null;
					}
					var armFields:Array<{name:String, bind:String}> = [];
					if (info.hasFields) {
						armFields.push({name: "..", bind: ".."});
					}
					arms.push({
						enumName: shortEnum,
						variantName: info.name,
						fields: armFields,
						isWildcard: false,
						value: mkValExpr()
					});
				}
				continue;
			}
			arms.push({
				enumName: enumName,
				variantName: ctorName,
				fields: fields,
				isWildcard: false,
				value: mkValExpr()
			});
		}
		if (arms.length == 0) {
			return null;
		}
		if (defaultBody != null) {
			var defVal = if (resultTy == null) {
				CoreAst.mkExpr(EBlockExpr(lowerBlockStmts(defaultBody, cb), null), CoreAst.unitType(), defaultBody.span);
			} else {
				branchToExpr(defaultBody, cb);
			};
			arms.push({
				enumName: "",
				variantName: "",
				fields: [],
				isWildcard: true,
				value: defVal
			});
		}
		var outTy = resultTy != null ? cb.lowerType(resultTy) : CoreAst.unitType();
		if (defaultBody == null) {
			var hasOk = false;
			var hasErr = false;
			var hasSome = false;
			var hasNone = false;
			for (arm in arms) {
				if (arm.enumName == "Result" && arm.variantName == "Ok") hasOk = true;
				else if (arm.enumName == "Result" && arm.variantName == "Err") hasErr = true;
				else if (arm.enumName == "Option" && arm.variantName == "Some") hasSome = true;
				else if (arm.enumName == "Option" && arm.variantName == "None") hasNone = true;
			}
			var isExhaustiveStd = (hasOk && hasErr) || (hasSome && hasNone);
			var needsDefaultArm = !isExhaustiveStd && (switch (outTy) {
				case TTyFloat(_, _) | TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
				case _: false;
			});
			if (needsDefaultArm) {
				arms.push({
					enumName: "",
					variantName: "",
					fields: [],
					isWildcard: true,
					value: CoreAst.mkExpr(ECall(TCTFreeFunc("unreachable!", null), []), outTy, span)
				});
			}
		}
		return CoreAst.mkExpr(EExt(REStructEnumMatch(loweredSubj, arms)), outTy, span);
	}

	public static function lowerTry(
		body:IrExpr,
		catches:Array<IrCatch>,
		span:IrSpan,
		cb:RustControlCallbacks
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var tryBody = lowerBlockStmts(body, cb);
		if (catches.length == 0) {
			return SBlock(tryBody, span);
		}
		var first = catches[0];
		if (catches.length == 1) {
			var catchTy = cb.lowerType(first.local.ty);
			var catchBody = lowerBlockStmts(first.body, cb);
			return SExt(RSTryCatchPanic(tryBody, RustImports.toSnakeCase(first.local.name), catchTy, catchBody));
		}
		// Multiple catch clauses: dispatch each clause in order by panic payload type.
		var multiCatches = new Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}>();
		for (c in catches) {
			var cBody = lowerBlockStmts(c.body, cb);
			var cTy = cb.lowerType(c.local.ty);
			multiCatches.push({
				errName: RustImports.toSnakeCase(c.local.name),
				catchType: cTy,
				body: cBody
			});
		}
		return SExt(RSTryCatchMultiPanic(tryBody, multiCatches));
	}

	public static function lowerFunction(
		func:IrFunc,
		resultTy:IrType,
		span:IrSpan,
		cb:RustControlCallbacks,
		?isMove:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var params = new Array<TParam<RustTyExt>>();
		for (arg in func.args) {
			params.push({
				name: RustImports.toSnakeCase(arg.name),
				label: null,
				ty: cb.lowerType(arg.ty),
				isMutable: arg.isMutable,
				isOptional: false,
				isInout: arg.isInout,
				span: arg.span
			});
		}
		var retTy = cb.lowerType(func.retTy);
		var bodyStmts = func.body != null ? lowerBlockStmts(func.body, cb) : [];
		var fnTy = cb.lowerType(resultTy);
		if (isMove == true) {
			return CoreAst.mkExpr(EExt(REMoveClosure(params, retTy, bodyStmts)), fnTy, span);
		}
		return CoreAst.mkExpr(ELambda(params, retTy, TLBBlock(bodyStmts)), fnTy, span);
	}

	public static function lowerDefaultPattern(
		expr:IrExpr,
		cb:RustControlCallbacks
	):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (expr.kind) {
			case EConst(ICInt(v)):
				PLit(CoreAst.mkExpr(ELit(TLInt(Std.string(v), 32, true)), CoreAst.int32Type(), expr.span));
			case EConst(ICFloat(v)):
				PLit(CoreAst.mkExpr(ELit(TLFloat(v, 64)), CoreAst.floatType(64, FloatRole.FRValue), expr.span));
			case EConst(ICString(v)):
				PLit(CoreAst.mkExpr(ELit(TLString(v)), CoreAst.stringType(), expr.span));
			case EConst(ICBool(v)):
				PLit(CoreAst.mkExpr(ELit(TLBool(v)), CoreAst.boolType(), expr.span));
			case EConst(ICNull):
				PWildcard;
			case ELocal(v):
				v.name == "_" ? PWildcard : PBind(RustImports.toSnakeCase(v.name), v.isMutable);
			case EField(target, fieldName, _):
				var enumName = extractEnumName(target);
				PEnum(enumName, fieldName, []);
			case ECall(callee, args):
				switch (callee.kind) {
					case EField(target, ctorName, _):
						var enumName = extractEnumName(target);
						var patArgs = new Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>>();
						for (arg in args) {
							patArgs.push(lowerDefaultPattern(arg, cb));
						}
						PEnum(enumName, ctorName, patArgs);
					case _:
						PWildcard;
				}
			case EMeta(_, inner):
				lowerDefaultPattern(inner, cb);
			case EEnumIndex(inner):
				lowerDefaultPattern(inner, cb);
			case _:
				PLit(cb.lowerExpr(expr));
		};
	}

	static function extractEnumIndexValues(values:Array<IrExpr>):Null<Array<Int>> {
		if (values.length == 0) {
			return null;
		}
		var out = new Array<Int>();
		for (v in values) {
			var idx = extractSingleEnumIndexValue(v);
			if (idx == null) {
				return null;
			}
			out.push(idx);
		}
		return out;
	}

	static function extractSingleEnumIndexValue(v:IrExpr):Null<Int> {
		return switch (v.kind) {
			case EConst(ICInt(n)): n;
			case EEnumIndex(inner):
				switch (inner.kind) {
					case EConst(ICInt(n)): n;
					case _: null;
				}
			case EMeta(_, inner):
				extractSingleEnumIndexValue(inner);
			case _: null;
		};
	}

	static function lowerCasePattern(
		values:Array<IrExpr>,
		cb:RustControlCallbacks
	):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
		if (values.length == 0) {
			return PWildcard;
		}
		if (values.length == 1) {
			return cb.lowerPattern(values[0]);
		}
		var pats = new Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>>();
		for (v in values) {
			pats.push(cb.lowerPattern(v));
		}
		return POr(pats);
	}

	static function isControlFlowTail(e:IrExpr):Bool {
		return switch (e.kind) {
			case EReturn(_) | EBreak | EContinue | EThrow(_): true;
			case EMeta(_, inner): isControlFlowTail(inner);
			case _: false;
		};
	}

	static function branchToExpr(
		branch:IrExpr,
		cb:RustControlCallbacks
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (branch.kind) {
			case EBlock(stmts):
				if (stmts.length == 0) {
					CoreAst.mkExpr(ETupleLit([]), CoreAst.unitType(), branch.span);
				} else if (stmts.length == 1) {
					if (isControlFlowTail(stmts[0])) {
						CoreAst.mkExpr(EBlockExpr([lowerStmt(stmts[0], cb)], null), TTyScalar(TSNever), branch.span);
					} else {
						cb.lowerExpr(stmts[0]);
					}
				} else {
					var prefix = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
					for (i in 0...(stmts.length - 1)) {
						prefix.push(lowerStmt(stmts[i], cb));
					}
					var last = stmts[stmts.length - 1];
					if (isControlFlowTail(last)) {
						prefix.push(lowerStmt(last, cb));
						CoreAst.mkExpr(EBlockExpr(prefix, null), TTyScalar(TSNever), branch.span);
					} else {
						var tail = cb.lowerExpr(last);
						CoreAst.mkExpr(EBlockExpr(prefix, tail), cb.lowerType(branch.ty), branch.span);
					}
				}
			case EMeta(_, inner):
				branchToExpr(inner, cb);
			case _:
				if (isControlFlowTail(branch)) {
					CoreAst.mkExpr(EBlockExpr([lowerStmt(branch, cb)], null), TTyScalar(TSNever), branch.span);
				} else {
					cb.lowerExpr(branch);
				}
		};
	}

	static function isCopyPrimitiveType(ty:IrType):Bool {
		return switch (ty) {
			case TInt(_) | TFloat(_) | TBool: true;
			case _: false;
		};
	}

	static function extractEnumName(target:IrExpr):String {
		return switch (target.kind) {
			case ETypeExpr(fullName): fullName;
			case ELocal(v): v.name;
			case _: "";
		};
	}
}

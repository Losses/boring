package brbr.targets.swift.lower;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrUnOp;
import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import brbr.passes.IntLitNormPass;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.targets.swift.SwiftNameEscape;
import brbr.targets.swift.ast.SwiftExt.SwiftExprExt;
import brbr.targets.swift.ast.SwiftExt.SwiftStmtExt;
import brbr.targets.swift.ast.SwiftExt.SwiftTryKind;
import brbr.targets.swift.ast.SwiftExt.SwiftTyExt;
import brbr.tast.CoreAst;

typedef SwiftLowerExprCallbacks = {
	lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
	lowerType:Null<IrType>->TType<SwiftTyExt>,
	ownership:SymbolOwnershipTable
}

/**
 * Pure BIR -> Swift Core AST expression lowering with zero string rendering.
 *
 * Uses `IntLitNormPass` for exact integer/float literal normalization,
 * `SymbolOwnershipTable` for call/constructor resolution, Swift dialect nodes
 * from `SwiftExt`, and stdlib mappings for Array, String, Math, Std, Result,
 * Bytes, StringBuf, HashMap, and HostIo.
 */
class SwiftLowerExpr {
	static var tmpSeq:Int = 0;

	public static function freshTmp(prefix:String):String {
		var id = tmpSeq;
		tmpSeq = tmpSeq + 1;
		return prefix + "_" + Std.string(id);
	}

	static function isSimpleLValueRecv(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_) | EQualifiedIdent(_, _): true;
			case EField(inner, _): isSimpleLValueRecv(inner);
			case _: false;
		};
	}

	static function isLikelyValueType(ty:Null<TType<SwiftTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, _) | TTyTuple(_) | TTyScalar(_) | TTyFloat(_, _) | TTyResult(_, _):
				true;
			case TTyNullable(inner):
				isLikelyValueType(inner);
			case TTyExt(STArraySlice(_)):
				true;
			case TTyExt(STImplicitUnwrap(inner)) | TTyExt(STInOut(inner)):
				isLikelyValueType(inner);
			case _:
				false;
		};
	}

	static function cacheLValue(
		lowered:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		span:IrSpan
	):{setup:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, target:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>} {
		return switch (lowered.kind) {
			case EIndex(recv, idx):
				var setup:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
				var targetRecv = recv;
				if (!isSimpleLValueRecv(recv)) {
					switch (recv.kind) {
						case EField(_, _) | EIndex(_, _):
							var recvLv = cacheLValue(recv, recv.span);
							for (s in recvLv.setup) setup.push(s);
							targetRecv = recvLv.target;
						case _:
							var objName = freshTmp("__lv_obj");
							targetRecv = CoreAst.mkExpr(EIdent(objName), recv.ty, recv.span);
							setup.push(SLocal(objName, recv.ty, TMVar, recv, recv.span));
					}
				}
				var idxName = freshTmp("__lv_idx");
				var idxIdent = CoreAst.mkExpr(EIdent(idxName), idx.ty, idx.span);
				setup.push(SLocal(idxName, idx.ty, TMLet, idx, idx.span));
				{
					setup: setup,
					target: CoreAst.mkExpr(EIndex(targetRecv, idxIdent), lowered.ty, span)
				};
			case EField(recv, fieldName):
				switch (recv.kind) {
					case EIdent(_) | EQualifiedIdent(_, _):
						{setup: [], target: lowered};
					case _:
						var objName = freshTmp("__lv_obj");
						var objIdent = CoreAst.mkExpr(EIdent(objName), recv.ty, recv.span);
						var objMut = isLikelyValueType(recv.ty) ? TMVar : TMLet;
						{
							setup: [SLocal(objName, recv.ty, objMut, recv, recv.span)],
							target: CoreAst.mkExpr(EField(objIdent, fieldName), lowered.ty, span)
						};
				}
			case _:
				{setup: [], target: lowered};
		};
	}

	public static function isVmOnlyMetaName(name:String):Bool {
		return name == "drop_local" || name == ":drop_local" || name == "move_local" || name == ":move_local";
	}

	public static function isVmMoveMetaName(name:String):Bool {
		return name == "move_local" || name == ":move_local";
	}

	public static function isVmOnlyOpName(name:String):Bool {
		return name == "drop_local" || name == "move_local" || name == "__drop_local" || name == "__move_local";
	}

	public static function isVmMoveOpName(name:String):Bool {
		return name == "move_local" || name == "__move_local";
	}

	public static function isVmOnlyOpExpr(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EMeta(meta, _):
				meta != null && isVmOnlyMetaName(meta.name);
			case ECall(callee, _):
				switch (callee.kind) {
					case ELocal(v):
						isVmOnlyOpName(v.name);
					case EField(_, fieldName, _):
						isVmOnlyOpName(fieldName);
					case ETypeExpr(fullName):
						var dot = fullName.lastIndexOf(".");
						var shortName = dot < 0 ? fullName : fullName.substr(dot + 1);
						isVmOnlyOpName(shortName);
					case _:
						false;
				}
			case _:
				false;
		};
	}

	/**
	 * Dispatches a BIR expression node to its corresponding Swift Core AST
	 * lowering helper.
	 */
	public static function lower(
		expr:IrExpr,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>,
		ownership:SymbolOwnershipTable,
		?calleeInoutMask:IrExpr->Int
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (expr.kind) {
			case EConst(c):
				lowerConst(c, expr.ty, expr.floatRole, expr.span, lowerType);
			case ELocal(v):
				lowerIdent(v.name, expr.ty, expr.span, lowerType);
			case ETypeExpr(fullName):
				CoreAst.mkExpr(EIdent(resolveTypeName(fullName, ownership)), lowerType(expr.ty), expr.span);
			case EUnOp(op, isPostfix, operand):
				lowerUnOp(op, isPostfix, operand, expr.ty, expr.floatRole, expr.span, lowerExpr, lowerType);
			case EBinOp(op, lhs, rhs):
				lowerBinOp(op, lhs, rhs, expr.ty, expr.floatRole, expr.span, lowerExpr, lowerType);
			case ECast(inner, targetTy, castKind):
				lowerCast(inner, targetTy, castKind, expr.span, lowerExpr, lowerType);
			case ECall(callee, args):
				if (isVmOnlyOpExpr(expr)) {
					var isMove = switch (callee.kind) {
						case ELocal(v): isVmMoveOpName(v.name);
						case EField(_, fieldName, _): isVmMoveOpName(fieldName);
						case ETypeExpr(fullName):
							var dot = fullName.lastIndexOf(".");
							var shortName = dot < 0 ? fullName : fullName.substr(dot + 1);
							isVmMoveOpName(shortName);
						case _: false;
					};
					if (isMove && args.length > 0) {
						lowerExpr(args[0]);
					} else {
						CoreAst.mkExpr(ETupleLit([]), CoreAst.voidType(), expr.span);
					}
				} else {
					lowerCall(callee, args, expr.ty, expr.span, lowerExpr, lowerType, ownership, calleeInoutMask);
				}
			case ENew(classFullName, typeParams, args):
				lowerNew(classFullName, typeParams, args, expr.ty, expr.span, lowerExpr, lowerType, ownership);
			case EField(target, fieldName, isStatic):
				lowerField(target, fieldName, isStatic, expr.ty, expr.span, lowerExpr, lowerType, ownership);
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
				CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnumIndex", null), [lowered]), lowerType(expr.ty), expr.span);
			case EEnumParameter(target, enumFullName, ctorName, paramIndex):
				var lowered = lowerExpr(target);
				var shortEnum = enumFullName;
				var dotIdx = shortEnum.lastIndexOf(".");
				if (dotIdx >= 0) shortEnum = shortEnum.substr(dotIdx + 1);
				var fnName = "boringEnumParam_" + shortEnum + "_" + ctorName + "_" + Std.string(paramIndex);
				CoreAst.mkExpr(
					ECall(TCTFreeFunc(fnName, null), [lowered]),
					lowerType(expr.ty),
					expr.span
				);
			case EFunction(func):
				var ctrlCtx:SwiftLowerControlAndDecl.SwiftLowerCtx = {
					lowerType: function(t:IrType):TType<SwiftTyExt> {
						return lowerType(t);
					},
					lowerExpr: lowerExpr,
					ownership: ownership
				};
				SwiftLowerControlAndDecl.lowerFunctionExpr(func, expr.ty, expr.span, ctrlCtx);
			case EBlock(stmts):
				if (stmts.length == 0) {
					CoreAst.mkExpr(ETupleLit([]), lowerType(expr.ty), expr.span);
				} else if (stmts.length == 1) {
					lowerExpr(stmts[0]);
				} else {
					var ctrlCtx:SwiftLowerControlAndDecl.SwiftLowerCtx = {
						lowerType: function(t:IrType):TType<SwiftTyExt> {
							return lowerType(t);
						},
						lowerExpr: lowerExpr,
						ownership: ownership
					};
					var bodyStmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
					var i = 0;
					while (i < stmts.length - 1) {
						bodyStmts.push(SwiftLowerControlAndDecl.lowerStmt(stmts[i], ctrlCtx));
						i = i + 1;
					}
					var tail = lowerExpr(stmts[stmts.length - 1]);
					CoreAst.mkExpr(EBlockExpr(bodyStmts, tail), lowerType(expr.ty), expr.span);
				}
			case EVar(v, init):
				var initExpr = init != null ? lowerExpr(init) : null;
				CoreAst.mkExpr(
					EBlockExpr(
						[
							SLocal(
								SwiftNameEscape.escape(v.name),
								lowerType(v.ty),
								v.isMutable ? TMVar : TMLet,
								initExpr,
								expr.span
							)
						],
						null
					),
					lowerType(expr.ty),
					expr.span
				);
			case ERangeFor(_, _, _, _) | EWhile(_, _, _) | ESwitch(_, _, _, _) | ETry(_, _) | EReturn(_) | EBreak | EContinue | EThrow(_):
				var ctrlCtx:SwiftLowerControlAndDecl.SwiftLowerCtx = {
					lowerType: function(t:IrType):TType<SwiftTyExt> {
						return lowerType(t);
					},
					lowerExpr: lowerExpr,
					ownership: ownership
				};
				var stmt = SwiftLowerControlAndDecl.lowerStmt(expr, ctrlCtx);
				CoreAst.mkExpr(EBlockExpr([stmt], null), lowerType(expr.ty), expr.span);
		};
	}

	/**
	 * Lowers BIR constant literals via `IntLitNormPass`.
	 */
	public static function lowerConst(
		c:IrConst,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var sTy = lowerType(ty);
		return switch (c) {
			case ICInt(value):
				lowerIntConst(value, ty, span, lowerType);
			case ICFloat(raw):
				lowerFloatConst(raw, ty, floatRole, span, lowerType);
			case ICString(value):
				CoreAst.mkExpr(ELit(TLString(value)), sTy, span);
			case ICBool(value):
				CoreAst.mkExpr(ELit(TLBool(value)), sTy, span);
			case ICNull:
				CoreAst.mkExpr(ELit(TLNull), sTy, span);
			case ICThis:
				CoreAst.mkExpr(EIdent("self"), sTy, span);
			case ICSuper:
				CoreAst.mkExpr(EIdent("super"), sTy, span);
		};
	}

	/**
	 * Lowers an integer constant normalized via `IntLitNormPass`.
	 */
	public static function lowerIntConst(
		value:Int,
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var spec = intSpecForType(ty);
		var lit = IntLitNormPass.normalizeIntLit(Std.string(value), spec.bits, spec.isSigned);
		return CoreAst.mkExpr(ELit(lit), lowerType(ty), span);
	}

	/**
	 * Lowers a floating-point constant normalized via `IntLitNormPass`.
	 */
	public static function lowerFloatConst(
		raw:String,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var sTy = lowerType(ty);
		var bits = floatBitsForType(ty, floatRole);
		var lit = IntLitNormPass.normalizeFloatLit(raw, bits);
		return switch (lit) {
			case TLFloat(canonicalText, _):
				var typeName = bits == 32 ? "Float" : "Double";
				if (canonicalText == "NaN") {
					CoreAst.mkExpr(EQualifiedIdent(typeName, "nan"), sTy, span);
				} else if (canonicalText == "Infinity") {
					CoreAst.mkExpr(EQualifiedIdent(typeName, "infinity"), sTy, span);
				} else if (canonicalText == "-Infinity") {
					CoreAst.mkExpr(
						EUnary(TUNeg, CoreAst.mkExpr(EQualifiedIdent(typeName, "infinity"), sTy, span)),
						sTy,
						span
					);
				} else {
					CoreAst.mkExpr(ELit(lit), sTy, span);
				}
			case _:
				CoreAst.mkExpr(ELit(lit), sTy, span);
		};
	}

	/**
	 * Lowers a local or parameter identifier with Swift keyword escaping.
	 */
	public static function lowerIdent(
		name:String,
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EIdent(SwiftNameEscape.escape(name)), lowerType(ty), span);
	}

	/**
	 * Lowers unary operations. Swift has no `++`/`--` operators, so increment
	 * and decrement lower to block expressions with `SAssign`.
	 */
	public static function lowerUnOp(
		op:IrUnOp,
		isPostfix:Bool,
		operand:IrExpr,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var sTy = lowerType(ty);
		var lowered = lowerExpr(operand);
		return switch (op) {
			case UONeg:
				var negSpec = intSpecForType(ty);
				if (isInt32Type(ty) && isIntType(operand.ty)) {
					CoreAst.mkExpr(
						ECall(TCTFreeFunc("boringSub", null), [CoreAst.mkExpr(ELit(TLInt("0", 32, true)), sTy, span), lowered]),
						sTy,
						span
					);
				} else if (negSpec.bits == 64 && negSpec.isSigned && isIntType(operand.ty)) {
					CoreAst.mkExpr(
						ECall(TCTFreeFunc("boringSub", null), [CoreAst.mkExpr(ELit(TLInt("0", 64, true)), sTy, span), lowered]),
						sTy,
						span
					);
				} else {
					CoreAst.mkExpr(EUnary(TUNeg, lowered), sTy, span);
				}
			case UONot:
				CoreAst.mkExpr(EUnary(TUNot, lowered), sTy, span);
			case UONegBits:
				CoreAst.mkExpr(EUnary(TUBitNot, lowered), sTy, span);
			case UOIncrement | UODecrement:
				var binOp:TBinOp = op == UOIncrement ? TBAdd : TBSub;
				var one = if (isFloatType(ty) || switch (sTy) { case TTyFloat(_, _) | TTyNullable(TTyFloat(_, _)): true; case _: false; }) {
					var fBits = floatBitsForType(ty, floatRole);
					CoreAst.mkExpr(ELit(TLFloat("1.0", fBits)), sTy, span);
				} else {
					var spec = intSpecForType(ty);
					CoreAst.mkExpr(ELit(IntLitNormPass.normalizeIntLit("1", spec.bits, spec.isSigned)), sTy, span);
				};
				var lv = cacheLValue(lowered, span);
				var isNonPureIndex = switch (lowered.kind) {
					case EIndex(recv, _):
						switch (recv.kind) {
							case EIdent(_): false;
							case _: true;
						}
					case _: false;
				};
				if (isNonPureIndex) {
					var targetName = freshTmp("__lv_target");
					var targetParam:TParam<SwiftTyExt> = {
						name: targetName,
						label: null,
						ty: sTy,
						isMutable: true,
						isOptional: false,
						isInout: true,
						span: span
					};
					var targetIdent = CoreAst.mkExpr(EIdent(targetName), sTy, span);
					var bodyStmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
					if (isPostfix) {
						var prevName = freshTmp("__prev");
						var prevIdent = CoreAst.mkExpr(EIdent(prevName), sTy, span);
						bodyStmts.push(SLocal(prevName, sTy, TMLet, targetIdent, span));
						bodyStmts.push(SAssign(targetIdent, binOp, one, span));
						bodyStmts.push(SReturn(prevIdent, span));
					} else {
						bodyStmts.push(SAssign(targetIdent, binOp, one, span));
						bodyStmts.push(SReturn(targetIdent, span));
					}
					var closure = lowerSwiftClosure(
						[targetParam],
						sTy,
						false,
						bodyStmts,
						sTy,
						span
					);
					var callExpr = CoreAst.mkExpr(
						ECall(TCTClosure(closure), [CoreAst.mkExpr(EExt(SEInOut(lv.target)), sTy, span)]),
						sTy,
						span
					);
					lv.setup.length > 0 ? CoreAst.mkExpr(EBlockExpr(lv.setup, callExpr), sTy, span) : callExpr;
				} else if (isPostfix) {
					var prevName = freshTmp("__prev");
					var prevIdent = CoreAst.mkExpr(EIdent(prevName), sTy, span);
					var stmts = lv.setup.copy();
					stmts.push(SLocal(prevName, sTy, TMLet, lv.target, span));
					stmts.push(SAssign(lv.target, binOp, one, span));
					CoreAst.mkExpr(EBlockExpr(stmts, prevIdent), sTy, span);
				} else {
					var stmts = lv.setup.copy();
					stmts.push(SAssign(lv.target, binOp, one, span));
					CoreAst.mkExpr(EBlockExpr(stmts, lv.target), sTy, span);
				}
			case UOSpread:
				lowered;
		};
	}

	/**
	 * Lowers binary operations including Swift string coercion on `+`,
	 * assignment blocks, and range expressions.
	 */
	public static function lowerBinOp(
		op:IrBinOp,
		lhs:IrExpr,
		rhs:IrExpr,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var sTy = lowerType(ty);
		var lExpr = lowerExpr(lhs);
		var rExpr = lowerExpr(rhs);
		var coerceMixedFloat = (
			op == BOAdd
			|| op == BOSub
			|| op == BOMul
			|| op == BODiv
			|| op == BOMod
			|| op == BOEq
			|| op == BONotEq
			|| op == BOLt
			|| op == BOLtEq
			|| op == BOGt
			|| op == BOGtEq
		)
			&& !isStringType(ty)
			&& !isStringType(lhs.ty)
			&& !isStringType(rhs.ty)
			&& !isNullableType(lhs.ty)
			&& !isNullableType(rhs.ty);
		if (coerceMixedFloat) {
			if (isFloatType(lhs.ty) && isIntType(rhs.ty)) {
				var targetTy = lowerType(lhs.ty);
				var fName = switch (targetTy) { case TTyFloat(32, _): "Float"; case _: "Double"; };
				rExpr = CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [rExpr]), targetTy, span);
			} else if (isIntType(lhs.ty) && isFloatType(rhs.ty)) {
				var targetTy = lowerType(rhs.ty);
				var fName = switch (targetTy) { case TTyFloat(32, _): "Float"; case _: "Double"; };
				lExpr = CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [lExpr]), targetTy, span);
			} else if (isFloatType(lhs.ty) && isFloatType(rhs.ty)) {
				var lTy = lowerType(lhs.ty);
				var rTy = lowerType(rhs.ty);
				var lBits = switch (lTy) { case TTyFloat(b, _): b; case _: 64; };
				var rBits = switch (rTy) { case TTyFloat(b, _): b; case _: 64; };
				if (lBits == 32 && rBits == 64) {
					lExpr = CoreAst.mkExpr(ECall(TCTFreeFunc("Double", null), [lExpr]), rTy, span);
				} else if (lBits == 64 && rBits == 32) {
					rExpr = CoreAst.mkExpr(ECall(TCTFreeFunc("Double", null), [rExpr]), lTy, span);
				}
			}
		}
		return switch (op) {
			case BOAdd:
				if (isStringType(ty) || isStringType(lhs.ty) || isStringType(rhs.ty)) {
					var lStr = isStringType(lhs.ty) ? ensureNonNullString(lExpr, lhs.ty, span) : toStringExpr(lExpr, span);
					var rStr = isStringType(rhs.ty) ? ensureNonNullString(rExpr, rhs.ty, span) : toStringExpr(rExpr, span);
					CoreAst.mkExpr(EBinary(TBAdd, lStr, rStr), CoreAst.stringType(), span);
				} else if (isInt32Type(ty) && isIntType(lhs.ty) && isIntType(rhs.ty)) {
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringAdd", null), [lExpr, rExpr]), sTy, span);
				} else {
					CoreAst.mkExpr(EBinary(TBAdd, lExpr, rExpr), sTy, span);
				}
			case BOSub if (isInt32Type(ty) && isIntType(lhs.ty) && isIntType(rhs.ty)):
				CoreAst.mkExpr(ECall(TCTFreeFunc("boringSub", null), [lExpr, rExpr]), sTy, span);
			case BOMul if (isInt32Type(ty) && isIntType(lhs.ty) && isIntType(rhs.ty)):
				CoreAst.mkExpr(ECall(TCTFreeFunc("boringMul", null), [lExpr, rExpr]), sTy, span);
			case BOAssign:
				var lv = cacheLValue(lExpr, span);
				var stmts = lv.setup.copy();
				var valName = freshTmp("__assign_val");
				var valIdent = CoreAst.mkExpr(EIdent(valName), rExpr.ty, span);
				stmts.push(SLocal(valName, rExpr.ty, TMLet, rExpr, span));
				stmts.push(SAssign(lv.target, null, valIdent, span));
				CoreAst.mkExpr(EBlockExpr(stmts, valIdent), sTy, span);
			case BOAssignOp(innerOp):
				if (!isNullableType(lhs.ty) && !isNullableType(rhs.ty) && isFloatType(lhs.ty)) {
					var targetTy = lowerType(lhs.ty);
					var targetBits = switch (targetTy) { case TTyFloat(b, _): b; case _: 64; };
					var fName = targetBits == 32 ? "Float" : "Double";
					if (isIntType(rhs.ty)) {
						rExpr = CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [rExpr]), targetTy, span);
					} else if (isFloatType(rhs.ty)) {
						var rTy = lowerType(rhs.ty);
						var rBits = switch (rTy) { case TTyFloat(b, _): b; case _: 64; };
						if (rBits != targetBits) {
							rExpr = CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [rExpr]), targetTy, span);
						}
					}
				}
				var lv = cacheLValue(lExpr, span);
				var stmts = lv.setup.copy();
				var wrapFn = if (isInt32Type(ty) && isIntType(lhs.ty) && isIntType(rhs.ty)) {
					switch (innerOp) {
						case BOAdd: "boringAdd";
						case BOSub: "boringSub";
						case BOMul: "boringMul";
						case _: null;
					}
				} else {
					null;
				};
				var mapped = mapBinOp(innerOp);
				var isNonPureIndex = switch (lExpr.kind) {
					case EIndex(recv, _):
						switch (recv.kind) {
							case EIdent(_): false;
							case _: true;
						}
					case _: false;
				};
				if (isNonPureIndex) {
					var targetName = freshTmp("__lv_target");
					var targetParam:TParam<SwiftTyExt> = {
						name: targetName,
						label: null,
						ty: sTy,
						isMutable: true,
						isOptional: false,
						isInout: true,
						span: span
					};
					var targetIdent = CoreAst.mkExpr(EIdent(targetName), sTy, span);
					var updateStmt = if (wrapFn != null) {
						var wrapped = CoreAst.mkExpr(ECall(TCTFreeFunc(wrapFn, null), [targetIdent, rExpr]), sTy, span);
						SAssign(targetIdent, null, wrapped, span);
					} else {
						SAssign(targetIdent, mapped, rExpr, span);
					};
					var closure = lowerSwiftClosure(
						[targetParam],
						sTy,
						false,
						[updateStmt, SReturn(targetIdent, span)],
						sTy,
						span
					);
					var callExpr = CoreAst.mkExpr(
						ECall(TCTClosure(closure), [CoreAst.mkExpr(EExt(SEInOut(lv.target)), sTy, span)]),
						sTy,
						span
					);
					stmts.length > 0 ? CoreAst.mkExpr(EBlockExpr(stmts, callExpr), sTy, span) : callExpr;
				} else if (wrapFn != null) {
					var valName = freshTmp("__assign_val");
					var valIdent = CoreAst.mkExpr(EIdent(valName), sTy, span);
					var computed = CoreAst.mkExpr(ECall(TCTFreeFunc(wrapFn, null), [lv.target, rExpr]), sTy, span);
					stmts.push(SLocal(valName, sTy, TMLet, computed, span));
					stmts.push(SAssign(lv.target, null, valIdent, span));
					CoreAst.mkExpr(EBlockExpr(stmts, valIdent), sTy, span);
				} else {
					stmts.push(SAssign(lv.target, mapped, rExpr, span));
					CoreAst.mkExpr(EBlockExpr(stmts, lv.target), sTy, span);
				}
			case BOInterval:
				lowerRange(lExpr, rExpr, false, sTy, span);
			case BOArrow:
				CoreAst.mkExpr(ETupleLit([lExpr, rExpr]), sTy, span);
			case BOMod if (isFloatType(ty) || isFloatType(lhs.ty) || isFloatType(rhs.ty)):
				lowerLabeledCall(
					TCTMethod(lExpr, "truncatingRemainder"),
					[{label: "dividingBy", value: rExpr}],
					sTy,
					span
				);
			case BOSub | BOMul | BODiv | BOMod | BOEq | BONotEq | BOLt | BOLtEq | BOGt | BOGtEq | BOAnd | BOOr | BOXor | BOBoolAnd | BOBoolOr | BOShl | BOShr | BOUShr:
				var mapped = mapBinOp(op);
				CoreAst.mkExpr(EBinary(mapped != null ? mapped : TBAdd, lExpr, rExpr), sTy, span);
		};
	}

	/**
	 * Produces a Swift nil-coalescing expression (`left ?? right`).
	 */
	public static function lowerNilCoalesce(
		left:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		right:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SENilCoalesce(left, right)), ty, span);
	}

	/**
	 * Produces a Swift optional-chaining member access (`recv?.member`).
	 */
	public static function lowerOptionalChain(
		recv:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		member:String,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SEOptionalChain(recv, SwiftNameEscape.escape(member))), ty, span);
	}

	/**
	 * Produces a Swift force-unwrap expression (`inner!`).
	 */
	public static function lowerForceUnwrap(
		inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SEForceUnwrap(inner)), ty, span);
	}

	/**
	 * Produces a Swift `try` / `try?` / `try!` expression.
	 */
	public static function lowerTry(
		kind:SwiftTryKind,
		inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SETryExpr(kind, inner)), ty, span);
	}

	/**
	 * Produces a Swift type-check expression (`inner is Target`).
	 */
	public static function lowerIsCheck(
		inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		target:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SEIsCheck(inner, target)), CoreAst.boolType(), span);
	}

	/**
	 * Produces a Swift `as` / `as?` / `as!` cast expression.
	 */
	public static function lowerAsCast(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		targetTy:TType<SwiftTyExt>,
		castKind:TCastKind,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(ECast(expr, targetTy, castKind), targetTy, span);
	}

	/**
	 * Produces a Swift leading-dot member expression (`.member`).
	 */
	public static function lowerLeadingDot(
		member:String,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EQualifiedIdent("", SwiftNameEscape.escape(member)), ty, span);
	}

	/**
	 * Produces a Swift range sequence using `stride(from:to:by:)` or
	 * `stride(from:through:by:)`.
	 */
	public static function lowerRange(
		start:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		end:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		inclusive:Bool,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var step = CoreAst.mkExpr(
			ELit(IntLitNormPass.normalizeIntLit("1", 32, true)),
			CoreAst.int32Type(),
			span
		);
		return lowerLabeledCall(
			TCTFreeFunc("stride", null),
			[
				{label: "from", value: start},
				{label: inclusive ? "through" : "to", value: end},
				{label: "by", value: step}
			],
			ty,
			span
		);
	}

	/**
	 * Produces a Swift closure expression (`SESwiftClosure`).
	 */
	public static function lowerSwiftClosure(
		params:Array<TParam<SwiftTyExt>>,
		retType:Null<TType<SwiftTyExt>>,
		isEscaping:Bool,
		body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SESwiftClosure(params, retType, isEscaping, body)), ty, span);
	}

	/**
	 * Produces a Swift `inout` call argument (`&inner`).
	 */
	public static function lowerInOutArg(
		inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SEInOut(inner)), ty, span);
	}

	/**
	 * Produces a Swift labeled call expression (`callee(label: value, ...)`).
	 */
	public static function lowerLabeledCall(
		callee:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		args:Array<{label:Null<String>, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>,
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SELabeledCall(callee, args)), ty, span);
	}

	/**
	 * Produces a Swift string interpolation expression (`"\(expr)..."`).
	 */
	public static function lowerStringInterp(
		parts:Array<String>,
		exprs:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SEStringInterp(parts, exprs)), CoreAst.stringType(), span);
	}

	/**
	 * Lowers `ECast` into Swift numeric conversion initializers, string
	 * conversion, force-unwrap, or `as`/`as?`/`as!`.
	 */
	public static function lowerCast(
		expr:IrExpr,
		targetTy:IrType,
		castKind:CastKind,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var sTarget = lowerType(targetTy);
		var lowered = lowerExpr(expr);
		if (isStringType(targetTy) && !isStringType(expr.ty)) {
			return toStringExpr(lowered, span);
		}
		if (isIntType(targetTy) && isFloatType(expr.ty)) {
			return CoreAst.mkExpr(ECall(TCTFreeFunc(swiftIntTypeName(targetTy), null), [lowered]), sTarget, span);
		}
		if (isFloatType(targetTy) && isIntType(expr.ty)) {
			var fName = switch (sTarget) { case TTyFloat(32, _): "Float"; case _: "Double"; };
			return CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [lowered]), sTarget, span);
		}
		if (!isNullableType(targetTy) && isNullableType(expr.ty)) {
			return lowerForceUnwrap(lowered, sTarget, span);
		}
		if (sameIrType(expr.ty, targetTy)) {
			return lowered;
		}
		switch (lowered.kind) {
			case EExt(SEForceUnwrap(_)):
				return lowered;
			case _:
		}
		return switch (castKind) {
			case CKTransparent:
				lowered;
			case CKNumericConvert:
				lowerAsCast(lowered, sTarget, TCNumeric, span);
			case CKDowncast:
				lowerAsCast(lowered, sTarget, TCDowncast, span);
			case CKArrayBoundary:
				lowerAsCast(lowered, sTarget, TCSafeCast, span);
		};
	}

	/**
	 * Lowers `EIf` expressions and ternaries, collapsing canonical null checks
	 * (`x != null ? x : fb` / `x == null ? fb : x`) into `SENilCoalesce`.
	 */
	public static function lowerIfExpr(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var outTy = lowerType(ty);
		if (elseBranch != null) {
			var coalesced = tryExtractNullCoalesce(cond, thenBranch, elseBranch);
			if (coalesced != null) {
				return lowerNilCoalesce(lowerExpr(coalesced.left), lowerExpr(coalesced.right), outTy, span);
			}
			return CoreAst.mkExpr(
				ECond(lowerExpr(cond), lowerExpr(thenBranch), lowerExpr(elseBranch)),
				outTy,
				span
			);
		}
		return CoreAst.mkExpr(
			ECond(lowerExpr(cond), lowerExpr(thenBranch), CoreAst.mkExpr(ETupleLit([]), outTy, span)),
			outTy,
			span
		);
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
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>,
		ownership:SymbolOwnershipTable,
		?calleeInoutMask:IrExpr->Int
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var outTy = lowerType(retTy);
		switch (callee.kind) {
			case ETypeExpr("Err") if (args.length == 1):
				var errCtor = SwiftLowerType.activeBeepFloatRoleMode ? "err" : "failure";
				return CoreAst.mkExpr(
					ECall(TCTClosure(lowerLeadingDot(errCtor, outTy, span)), [lowerExpr(args[0])]),
					outTy,
					span
				);
			case ELocal(v) if (v.name == "Err" && args.length == 1):
				var errCtor = SwiftLowerType.activeBeepFloatRoleMode ? "err" : "failure";
				return CoreAst.mkExpr(
					ECall(TCTClosure(lowerLeadingDot(errCtor, outTy, span)), [lowerExpr(args[0])]),
					outTy,
					span
				);
			case _:
		}
		var inoutMask = calleeInoutMask != null ? calleeInoutMask(callee) : 0;
		var loweredArgs = lowerCallArgs(args, lowerExpr, inoutMask);
		if (callee.ty != null) {
			var calleeSwiftTy = lowerType(callee.ty);
			switch (calleeSwiftTy) {
				case TTyFn(paramTys, _):
					var ai = 0;
					while (ai < loweredArgs.length && ai < paramTys.length) {
						var pTy = paramTys[ai].ty;
						var aTy = loweredArgs[ai].ty;
						var targetFloat:Null<TType<SwiftTyExt>> = switch (pTy) {
							case TTyFloat(b, _): pTy;
							case TTyNullable(inner): switch (inner) { case TTyFloat(_, _): inner; case _: null; };
							case _: null;
						};
						var argIsInt = switch (aTy) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: false;
						};
						if (targetFloat != null && argIsInt) {
							var fName = switch (targetFloat) { case TTyFloat(32, _): "Float"; case _: "Double"; };
							loweredArgs[ai] = CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [loweredArgs[ai]]), targetFloat, loweredArgs[ai].span);
						}
						ai++;
					}
				case _:
			}
		}

		switch (callee.kind) {
			case EField(target, fieldName, isStatic):
				if (isStatic) {
					var ownerFullName = staticOwnerOf(target);
					if (ownerFullName != null) {
						var stdStatic = lowerStaticStdCall(ownerFullName, fieldName, loweredArgs, outTy, span);
						if (stdStatic != null) {
							return stdStatic;
						}
						var callTarget = resolveStaticCallTarget(ownerFullName, fieldName, ownership);
						return CoreAst.mkExpr(ECall(callTarget, loweredArgs), outTy, span);
					}
				}
				var recvExpr = lowerExpr(target);
				var stdInst = lowerInstanceStdCall(target.ty, recvExpr, fieldName, loweredArgs, outTy, span);
				if (stdInst != null) {
					return stdInst;
				}
				var escapedMethod = SwiftNameEscape.escape(fieldName);
				if (isNullableType(target.ty)) {
					var optRecv = lowerOptionalChain(recvExpr, escapedMethod, outTy, span);
					return CoreAst.mkExpr(ECall(TCTClosure(optRecv), loweredArgs), outTy, span);
				}
				var isValueContainerMethod = isArrayType(target.ty) || isStringType(target.ty);
				var isNullableFnField = !isValueContainerMethod && switch (callee.ty) {
					case TNull(TFn(_, _)): true;
					case _: false;
				};
				if (isNullableFnField) {
					var fieldExpr = CoreAst.mkExpr(EField(recvExpr, escapedMethod), lowerType(callee.ty), callee.span);
					return CoreAst.mkExpr(ECall(TCTClosure(fieldExpr), loweredArgs), outTy, span);
				}
				return CoreAst.mkExpr(ECall(TCTMethod(recvExpr, escapedMethod), loweredArgs), outTy, span);
			case EConst(ICSuper):
				return CoreAst.mkExpr(
					ECall(TCTMethod(CoreAst.mkExpr(EIdent("super"), lowerType(callee.ty), callee.span), "init"), loweredArgs),
					outTy,
					span
				);
			case ELocal(v):
				var calleeIdent = lowerIdent(v.name, v.ty, callee.span, lowerType);
				return CoreAst.mkExpr(ECall(TCTClosure(calleeIdent), loweredArgs), outTy, span);
			case ETypeExpr(fullName):
				var resolved = resolveTypeName(fullName, ownership);
				return CoreAst.mkExpr(ECall(TCTNew(resolved, []), loweredArgs), outTy, span);
			case _:
				var calleeExpr = lowerExpr(callee);
				return CoreAst.mkExpr(ECall(TCTClosure(calleeExpr), loweredArgs), outTy, span);
		}
	}

	/**
	 * Lowers `ENew` expressions, mapping stdlib collection/buffer constructors
	 * to their Swift equivalents.
	 */
	public static function lowerNew(
		classFullName:String,
		typeParams:Array<IrType>,
		args:Array<IrExpr>,
		retTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var outTy = lowerType(retTy);
		var loweredArgs = lowerCallArgs(args, lowerExpr);
		var loweredParams:Array<TType<SwiftTyExt>> = [];
		var i = 0;
		while (i < typeParams.length) {
			loweredParams.push(lowerType(typeParams[i]));
			i = i + 1;
		}
		if (classFullName == "Array" || classFullName == "std.Array") {
			if (loweredArgs.length == 0) {
				return CoreAst.mkExpr(EArrayLit([]), outTy, span);
			}
			return CoreAst.mkExpr(ECall(TCTNew("Array", loweredParams), loweredArgs), outTy, span);
		}
		if (classFullName == "haxe.ds.StringMap"
			|| classFullName == "haxe.ds.IntMap"
			|| classFullName == "haxe.ds.HashMap"
			|| classFullName == "haxe.ds.Map"
			|| classFullName == "HashMap"
			|| classFullName == "std.HashMap"
			|| classFullName == "Map"
			|| classFullName == "std.Map") {
			if (loweredArgs.length == 0) {
				return CoreAst.mkExpr(ERecordLit(null, []), outTy, span);
			}
			return CoreAst.mkExpr(ECall(TCTNew("Dictionary", loweredParams), loweredArgs), outTy, span);
		}
		if (classFullName == "StringBuf" || classFullName == "std.StringBuf") {
			return CoreAst.mkExpr(ECall(TCTNew("BoringStringBuf", []), loweredArgs), outTy, span);
		}
		if (classFullName == "haxe.io.BytesBuffer" || classFullName == "BytesBuffer" || classFullName == "std.BytesBuffer") {
			return CoreAst.mkExpr(ECall(TCTNew("BytesBuffer", []), loweredArgs), outTy, span);
		}
		var resolvedName = resolveTypeName(classFullName, ownership);
		return CoreAst.mkExpr(ECall(TCTNew(resolvedName, loweredParams), loweredArgs), outTy, span);
	}

	/**
	 * Lowers field accesses (static qualified identifiers, Math constants,
	 * `Array`/`String`/`HashMap` `.length` -> `.count`, optional chaining,
	 * and regular member access).
	 */
	public static function lowerField(
		target:IrExpr,
		fieldName:String,
		isStatic:Bool,
		fieldTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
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
				if (resolvedOwner == "Option" && fieldName == "None") {
					switch (fieldTy) {
						case TEnum("Option", [innerTy]) if (innerTy != TVoid):
							var innerStr = brbr.targets.swift.ast.SwiftPrinterType.printType(lowerType(innerTy));
							resolvedOwner = "Option<" + innerStr + ">";
						case _:
					}
				}
				return CoreAst.mkExpr(
					EQualifiedIdent(resolvedOwner, SwiftNameEscape.escape(fieldName)),
					outTy,
					span
				);
			}
		}
		var recvExpr = lowerExpr(target);
		if (fieldName == "length" && (isArrayType(target.ty) || isStringType(target.ty) || isStringBufType(target.ty) || isHashMapType(target.ty) || isBytesType(target.ty))) {
			if ((isStringType(target.ty) || isStringBufType(target.ty)) && !isNullableType(target.ty)) {
				return CoreAst.mkExpr(ECall(TCTFreeFunc("boringStrLen", null), [recvExpr]), outTy, span);
			}
			var lenProp = (isStringType(target.ty) || isStringBufType(target.ty)) ? "utf16.count" : "count";
			if (isNullableType(target.ty)) {
				var optTy = switch (outTy) {
					case TTyNullable(_): outTy;
					case _: TTyNullable(outTy);
				};
				var paramTy = lowerType(switch (target.ty) {
					case TNull(inner): inner;
					case _: target.ty;
				});
				var paramIdent = CoreAst.mkExpr(EIdent("$0"), paramTy, span);
				var innerLen = CoreAst.mkExpr(EField(paramIdent, lenProp), CoreAst.int32Type(), span);
				var castLen = CoreAst.mkExpr(ECall(TCTFreeFunc("Int32", null), [innerLen]), CoreAst.int32Type(), span);
				var mapClosure = lowerSwiftClosure(
					[],
					null,
					false,
					[SExpr(castLen, span)],
					CoreAst.int32Type(),
					span
				);
				return CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "map"), [mapClosure]), optTy, span);
			}
			var countExpr = CoreAst.mkExpr(EField(recvExpr, lenProp), outTy, span);
			return CoreAst.mkExpr(ECall(TCTFreeFunc("Int32", null), [countExpr]), outTy, span);
		}
		var escaped = SwiftNameEscape.escape(fieldName);
		if (isNullableType(target.ty)) {
			return lowerOptionalChain(recvExpr, escaped, outTy, span);
		}
		return CoreAst.mkExpr(EField(recvExpr, escaped), outTy, span);
	}

	/**
	 * Lowers array/index access (`target[index]`).
	 */
	public static function lowerArray(
		target:IrExpr,
		index:IrExpr,
		elemTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var idxExpr = lowerExpr(index);
		if (isIntType(index.ty) && !isHashMapType(target.ty)) {
			idxExpr = CoreAst.mkExpr(ECall(TCTFreeFunc("Int", null), [idxExpr]), CoreAst.int32Type(), span);
		}
		return CoreAst.mkExpr(EIndex(lowerExpr(target), idxExpr), lowerType(elemTy), span);
	}

	/**
	 * Lowers array literal declarations (`[a, b, c]`).
	 */
	public static function lowerArrayDecl(
		elements:Array<IrExpr>,
		arrTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EArrayLit(lowerExprList(elements, lowerExpr)), lowerType(arrTy), span);
	}

	/**
	 * Lowers object literal declarations into Swift named struct initializers
	 * or dictionaries.
	 */
	public static function lowerObjectDecl(
		fields:Array<IrObjectField>,
		objTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		lowerType:Null<IrType>->TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var sTy = lowerType(objTy);
		var loweredFields:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			loweredFields.push({
				name: SwiftNameEscape.escape(f.name),
				value: lowerExpr(f.expr)
			});
			i = i + 1;
		}
		var typeName = switch (sTy) {
			case TTyNamed(_, localName, _): localName;
			case _: null;
		};
		return CoreAst.mkExpr(ERecordLit(typeName, loweredFields), sTy, span);
	}

	/**
	 * Resolves a static call target via `SymbolOwnershipTable`.
	 */
	public static function resolveStaticCallTarget(
		ownerFullName:String,
		memberName:String,
		ownership:SymbolOwnershipTable
	):TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var escapedMember = SwiftNameEscape.escape(memberName);
		if (ownerFullName == "std.UStringRT" || ownerFullName == "UStringRT") {
			return TCTStaticMethod("UString", escapedMember);
		}
		var fullCallName = ownerFullName + "." + memberName;
		var topLevel = ownership.resolveTopLevelFunc(fullCallName);
		if (topLevel != null) {
			return TCTFreeFunc(SwiftNameEscape.escape(topLevel.fnName), null);
		}
		var owner = ownership.ownerOf(ownerFullName);
		if (owner != null) {
			return switch (owner) {
				case SOExtern(_, targetSymbol):
					TCTStaticMethod(targetSymbol, escapedMember);
				case SORuntimeBuiltin(_),
					SOStdGuaranteed(_),
					SOTestResident(_),
					SOUserModule(_),
					SOTopLevelFunc(_, _):
					TCTStaticMethod(SymbolOwnershipTable.shortNameOf(ownerFullName), escapedMember);
			};
		}
		return TCTStaticMethod(SymbolOwnershipTable.shortNameOf(ownerFullName), escapedMember);
	}

	/**
	 * Resolves a type name via `SymbolOwnershipTable`.
	 */
	public static function resolveTypeName(fullName:String, ownership:SymbolOwnershipTable):String {
		if (fullName == "std.UStringRT" || fullName == "UStringRT") {
			return "UString";
		}
		if (fullName == "Console.log" || fullName == "std.Console.log") {
			return "Console.log";
		}
		if (fullName == "Console.println" || fullName == "std.Console.println") {
			return "Console.println";
		}
		if (fullName == "Console.error" || fullName == "std.Console.error") {
			return "Console.error";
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

	static function lowerStaticStdCall(
		ownerFullName:String,
		fieldName:String,
		args:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		outTy:TType<SwiftTyExt>,
		span:IrSpan
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (ownerFullName == "Math" || ownerFullName == "std.Math") {
			return switch (fieldName) {
				case "isNaN" if (args.length == 1):
					CoreAst.mkExpr(EField(args[0], "isNaN"), outTy, span);
				case "isFinite" if (args.length == 1):
					CoreAst.mkExpr(EField(args[0], "isFinite"), outTy, span);
				case "min" if (args.length == 2):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringMathMin", null), args), outTy, span);
				case "max" if (args.length == 2):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringMathMax", null), args), outTy, span);
				case "abs" | "min" | "max" | "floor" | "ceil" | "round" | "sqrt" | "sin" | "cos" | "tan" | "asin" | "acos" | "atan" | "atan2" | "exp" | "log" | "pow" | "fround":
					CoreAst.mkExpr(ECall(TCTFreeFunc(fieldName, null), args), outTy, span);
				case "random":
					CoreAst.mkExpr(ECall(TCTStaticMethod("Double", "random"), args), outTy, span);
				case _:
					null;
			};
		}
		if (ownerFullName == "Std" || ownerFullName == "std.Std") {
			return switch (fieldName) {
				case "string" if (args.length == 1):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringToString", null), args), CoreAst.stringType(), span);
				case "int" if (args.length == 1):
					switch (args[0].kind) {
						case EBinary(TBDiv, dL, dR):
							var iL = unwrapIntFromFloatCast(dL);
							var iR = unwrapIntFromFloatCast(dR);
							if (iL != null && iR != null && isSameIntScalarTy(iL.ty, iR.ty)) {
								var intDiv = CoreAst.mkExpr(EBinary(TBDiv, iL, iR), iL.ty, span);
								var isInt64 = switch (iL.ty) {
									case TTyScalar(TSInt64): true;
									case _: false;
								};
								var outIsInt32 = switch (outTy) {
									case TTyScalar(TSInt32): true;
									case _: false;
								};
								if (isInt64 && outIsInt32) {
									return CoreAst.mkExpr(ECall(TCTFreeFunc("Int32", null), [intDiv]), outTy, span);
								}
								return intDiv;
							}
						case _:
					}
					CoreAst.mkExpr(ECall(TCTFreeFunc("Int32", null), args), outTy, span);
				case "parseFloat" if (args.length == 1):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringParseFloat", null), args), outTy, span);
				case "parseInt" if (args.length == 1):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringParseInt", null), args), outTy, span);
				case _:
					null;
			};
		}
		if (ownerFullName == "String" || ownerFullName == "std.String") {
			if (fieldName == "fromCharCode" && args.length == 1) {
				return CoreAst.mkExpr(ECall(TCTFreeFunc("boringFromCharCode", null), args), outTy, span);
			}
		}
		if (ownerFullName == "Result" || ownerFullName == "std.Result" || ownerFullName == "std.Result.Result" || ownerFullName == "bir.IrTypes.BirResult") {
			if (fieldName == "Ok" && args.length == 1) {
				var okCtor = SwiftLowerType.activeBeepFloatRoleMode ? "ok" : "success";
				return CoreAst.mkExpr(ECall(TCTClosure(lowerLeadingDot(okCtor, outTy, span)), args), outTy, span);
			}
			if (fieldName == "Err" && args.length == 1) {
				var errCtor = SwiftLowerType.activeBeepFloatRoleMode ? "err" : "failure";
				return CoreAst.mkExpr(ECall(TCTClosure(lowerLeadingDot(errCtor, outTy, span)), args), outTy, span);
			}
		}
		if (ownerFullName == "HostIo" || ownerFullName == "std.HostIo" || ownerFullName == "Sys" || ownerFullName == "haxe.Log" || ownerFullName == "Log") {
			return switch (fieldName) {
				case "println" | "print" | "trace":
					CoreAst.mkExpr(ECall(TCTFreeFunc("print", null), args), outTy, span);
				case "eprintln":
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringEprintln", null), args), outTy, span);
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
		if (ownerFullName == "Lambda" || ownerFullName == "std.Lambda") {
			return switch (fieldName) {
				case "has" if (args.length == 2):
					CoreAst.mkExpr(ECall(TCTMethod(args[0], "contains"), [args[1]]), outTy, span);
				case "iter" if (args.length == 2):
					CoreAst.mkExpr(ECall(TCTMethod(args[0], "forEach"), [args[1]]), outTy, span);
				case _:
					null;
			};
		}
		if (ownerFullName == "Env" || ownerFullName == "std.Env") {
			return switch (fieldName) {
				case "get" if (args.length == 1):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnvGet", null), args), outTy, span);
				case "set" if (args.length == 2):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnvSet", null), args), outTy, span);
				case "remove" if (args.length == 1):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnvRemove", null), args), outTy, span);
				case _:
					null;
			};
		}
		if (ownerFullName == "Type" || ownerFullName == "std.Type") {
			return switch (fieldName) {
				case "enumConstructor" if (args.length == 1):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnumConstructor", null), [args[0]]), CoreAst.stringType(), span);
				case "allEnums" if (args.length == 1):
					CoreAst.mkExpr(EField(args[0], "allCases"), outTy, span);
				case "createEnum" if (args.length >= 2):
					lowerLabeledCall(
						TCTClosure(args[0]),
						[{label: "rawValue", value: args[1]}],
						outTy,
						span
					);
				case _:
					null;
			};
		}
		return null;
	}

	static function lowerInstanceStdCall(
		recvTy:IrType,
		recvExpr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		fieldName:String,
		args:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		outTy:TType<SwiftTyExt>,
		span:IrSpan
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (isArrayType(recvTy)) {
			return switch (fieldName) {
				case "push":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "append"), args), outTy, span);
				case "pop":
					var popTy = switch (outTy) {
						case TTyNullable(_): outTy;
						case _: CoreAst.nullableType(outTy);
					};
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "popLast"), []), popTy, span);
				case "copy":
					CoreAst.mkExpr(ECall(TCTFreeFunc("Array", null), [recvExpr]), outTy, span);
				case "contains":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "contains"), args), outTy, span);
				case "insert" if (args.length == 2):
					lowerLabeledCall(
						TCTMethod(recvExpr, "insert"),
						[
							{label: null, value: args[1]},
							{label: "at", value: CoreAst.mkExpr(ECall(TCTFreeFunc("Int", null), [args[0]]), CoreAst.int32Type(), span)}
						],
						outTy,
						span
					);
				case "remove":
					var inoutArr = lowerInOutArg(recvExpr, recvExpr.ty, span);
					CoreAst.mkExpr(
						ECall(TCTFreeFunc("boringArrayRemove", null), [inoutArr].concat(args)),
						outTy,
						span
					);
				case "join" if (args.length == 1):
					CoreAst.mkExpr(
						ECall(TCTFreeFunc("boringArrayJoin", null), [recvExpr, args[0]]),
						outTy,
						span
					);
				case "reverse":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "reverse"), []), outTy, span);
				case _:
					null;
			};
		}
		if (isStringType(recvTy)) {
			return switch (fieldName) {
				case "toLowerCase":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "lowercased"), []), outTy, span);
				case "toUpperCase":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "uppercased"), []), outTy, span);
				case "startsWith":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "hasPrefix"), args), outTy, span);
				case "endsWith":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "hasSuffix"), args), outTy, span);
				case "split" if (args.length == 1):
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringSplit", null), [recvExpr, args[0]]), outTy, span);
				case "trim":
					lowerLabeledCall(
						TCTMethod(recvExpr, "trimmingCharacters"),
						[{label: "in", value: lowerLeadingDot("whitespacesAndNewlines", outTy, span)}],
						outTy,
						span
					);
				case "replace" if (args.length == 2):
					lowerLabeledCall(
						TCTMethod(recvExpr, "replacingOccurrences"),
						[
							{label: "of", value: args[0]},
							{label: "with", value: args[1]}
						],
						outTy,
						span
					);
				case "substr" | "substring" | "indexOf" | "lastIndexOf" | "charAt" | "charCodeAt":
					var helperName = "boring" + fieldName.charAt(0).toUpperCase() + fieldName.substr(1);
					CoreAst.mkExpr(ECall(TCTFreeFunc(helperName, null), [recvExpr].concat(args)), outTy, span);
				case _:
					null;
			};
		}
		if (isHashMapType(recvTy)) {
			return switch (fieldName) {
				case "get" if (args.length == 1):
					CoreAst.mkExpr(EIndex(recvExpr, args[0]), outTy, span);
				case "set" if (args.length == 2):
					CoreAst.mkExpr(
						EBlockExpr(
							[SAssign(CoreAst.mkExpr(EIndex(recvExpr, args[0]), args[1].ty, span), null, args[1], span)],
							null
						),
						outTy,
						span
					);
				case "exists" if (args.length == 1):
					CoreAst.mkExpr(
						EBinary(
							TBNotEq,
							CoreAst.mkExpr(EIndex(recvExpr, args[0]), TTyNullable(outTy), span),
							CoreAst.mkExpr(ELit(TLNull), TTyNullable(outTy), span)
						),
						CoreAst.boolType(),
						span
					);
				case "remove" if (args.length == 1):
					CoreAst.mkExpr(
						EBinary(
							TBNotEq,
							lowerLabeledCall(
								TCTMethod(recvExpr, "removeValue"),
								[{label: "forKey", value: args[0]}],
								outTy,
								span
							),
							CoreAst.mkExpr(ELit(TLNull), outTy, span)
						),
						CoreAst.boolType(),
						span
					);
				case "clear":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "removeAll"), []), outTy, span);
				case "keys":
					var isComparableKey = false;
					var keyTy:Null<TType<SwiftTyExt>> = switch (recvExpr.ty) {
						case TTyNamed(_, "Dictionary" | "Map" | "HashMap", [kt, _]) | TTyNullable(TTyNamed(_, "Dictionary" | "Map" | "HashMap", [kt, _])): kt;
						case _: null;
					};
					if (keyTy != null) {
						isComparableKey = switch (keyTy) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSString | TSChar | TSBool): true;
							case TTyFloat(_): true;
							case _: false;
						};
					}
					if (isComparableKey) {
						CoreAst.mkExpr(
							ECall(TCTMethod(CoreAst.mkExpr(EField(recvExpr, "keys"), outTy, span), "sorted"), []),
							outTy,
							span
						);
					} else {
						CoreAst.mkExpr(
							ECall(TCTFreeFunc("Array", null), [CoreAst.mkExpr(EField(recvExpr, "keys"), outTy, span)]),
							outTy,
							span
						);
					}
				case "values":
					CoreAst.mkExpr(
						ECall(TCTFreeFunc("Array", null), [CoreAst.mkExpr(EField(recvExpr, "values"), outTy, span)]),
						outTy,
						span
					);
				case _:
					null;
			};
		}
		if (isResultType(recvTy)) {
			if (SwiftLowerType.activeBeepFloatRoleMode) {
				return switch (fieldName) {
					case "isOk" | "isErr" | "okValue" | "errValue" | "toSwiftResult":
						CoreAst.mkExpr(ECall(TCTMethod(recvExpr, fieldName), args), outTy, span);
					case "get":
						lowerTry(STKTrying, CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "get"), args), outTy, span), outTy, span);
					case _:
						null;
				};
			}
			return switch (fieldName) {
				case "isOk":
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringResultIsOk", null), [recvExpr]), CoreAst.boolType(), span);
				case "isErr":
					CoreAst.mkExpr(ECall(TCTFreeFunc("boringResultIsErr", null), [recvExpr]), CoreAst.boolType(), span);
				case _:
					null;
			};
		}
		if (isStringBufType(recvTy)) {
			return switch (fieldName) {
				case "add":
					var addArgs = args;
					if (args.length == 1) {
						var isStr = switch (args[0].ty) {
							case TTyScalar(TSString): true;
							case _: false;
						};
						if (!isStr) {
							var useStdString = switch (args[0].ty) {
								case TTyNullable(_) | TTyFloat(_, _): true;
								case _: false;
							};
							addArgs = [
								useStdString
									? CoreAst.mkExpr(ECall(TCTFreeFunc("boringToString", null), [args[0]]), TTyScalar(TSString), args[0].span)
									: CoreAst.mkExpr(
										EExt(SELabeledCall(TCTFreeFunc("String", null), [{label: "describing", value: args[0]}])),
										TTyScalar(TSString),
										args[0].span
									)
							];
						}
					}
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "append"), addArgs), outTy, span);
				case "addChar" if (args.length == 1):
					CoreAst.mkExpr(
						ECall(TCTFreeFunc("boringStringBufAddChar", null), [CoreAst.mkExpr(EExt(SEInOut(recvExpr)), recvExpr.ty, recvExpr.span)].concat(args)),
						outTy,
						span
					);
				case "addSub":
					CoreAst.mkExpr(
						ECall(TCTFreeFunc("boringStringBufAddSub", null), [CoreAst.mkExpr(EExt(SEInOut(recvExpr)), recvExpr.ty, recvExpr.span)].concat(args)),
						outTy,
						span
					);
				case "toString":
					CoreAst.mkExpr(EField(recvExpr, "description"), outTy, span);
				case _:
					null;
			};
		}
		if (isBytesType(recvTy)) {
			return switch (fieldName) {
				case "get" | "set" | "sub" | "blit" | "compare" | "toString":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, fieldName), args), outTy, span);
				case _:
					null;
			};
		}
		return null;
	}

	static function lowerMathConst(
		fieldName:String,
		outTy:TType<SwiftTyExt>,
		span:IrSpan
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var floatTyName = switch (outTy) {
			case TTyFloat(32, _): "Float";
			case _: "Double";
		};
		return switch (fieldName) {
			case "PI":
				CoreAst.mkExpr(EQualifiedIdent(floatTyName, "pi"), outTy, span);
			case "NEGATIVE_INFINITY":
				CoreAst.mkExpr(
					EUnary(TUNeg, CoreAst.mkExpr(EQualifiedIdent(floatTyName, "infinity"), outTy, span)),
					outTy,
					span
				);
			case "POSITIVE_INFINITY":
				CoreAst.mkExpr(EQualifiedIdent(floatTyName, "infinity"), outTy, span);
			case "NaN":
				CoreAst.mkExpr(EQualifiedIdent(floatTyName, "nan"), outTy, span);
			case _:
				null;
		};
	}

	static function toStringExpr(
		inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var useStdString = switch (inner.ty) {
			case TTyNullable(_) | TTyFloat(_, _): true;
			case _: false;
		};
		if (useStdString) {
			return CoreAst.mkExpr(
				ECall(TCTFreeFunc("boringToString", null), [inner]),
				CoreAst.stringType(),
				span
			);
		}
		return lowerLabeledCall(
			TCTFreeFunc("String", null),
			[{label: "describing", value: inner}],
			CoreAst.stringType(),
			span
		);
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

	static function staticOwnerOf(expr:IrExpr):Null<String> {
		return switch (expr.kind) {
			case ETypeExpr(fullName): fullName;
			case _: null;
		};
	}

	static function lowerExprList(
		exprs:Array<IrExpr>,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		var i = 0;
		while (i < exprs.length) {
			out.push(lowerExpr(exprs[i]));
			i = i + 1;
		}
		return out;
	}

	static function lowerCallArgs(
		args:Array<IrExpr>,
		lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		inoutMask:Int = 0
	):Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			var lowered = lowerExpr(a);
			var alreadyInout = switch (lowered.kind) {
				case EExt(SEInOut(_)): true;
				case _: false;
			};
			var isMaskInout = (i < 31) && ((inoutMask & (1 << i)) != 0);
			var isInoutArg = isMaskInout || switch (a.kind) {
				case ELocal(v): v.isInout;
				case _: false;
			};
			out.push((isInoutArg && !alreadyInout) ? lowerInOutArg(lowered, lowered.ty, a.span) : lowered);
			i = i + 1;
		}
		return out;
	}

	static function swiftIntTypeName(ty:IrType):String {
		var spec = intSpecForType(ty);
		var prefix = spec.isSigned ? "Int" : "UInt";
		return switch (spec.bits) {
			case 8: prefix + "8";
			case 16: prefix + "16";
			case 64: prefix + "64";
			case _: prefix + "32";
		};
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
		return isFloat32(ty, floatRole) ? 32 : 64;
	}

	static function isFloat32(ty:IrType, floatRole:FloatRole):Bool {
		if (floatRole == FRBits || floatRole == FRWire || (SwiftLowerType.activeBeepFloatRoleMode && floatRole == FRValue)) {
			return true;
		}
		return switch (ty) {
			case TFloat(role):
				role == FRBits || role == FRWire || (SwiftLowerType.activeBeepFloatRoleMode && role == FRValue);
			case TNull(inner):
				isFloat32(inner, FRNone);
			case TTypedef(_, _, _, target):
				isFloat32(target, FRNone);
			case TAbstract(fullName, _, _):
				fullName == "Float32" || fullName == "std.Float32" || fullName == "Single";
			case _:
				false;
		};
	}

	static function isIntScalarTy(ty:Null<TType<SwiftTyExt>>):Bool {
		return switch (ty) {
			case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
			case _: false;
		};
	}

	static function isSameIntScalarTy(a:TType<SwiftTyExt>, b:TType<SwiftTyExt>):Bool {
		return switch ([a, b]) {
			case [TTyScalar(TSInt32), TTyScalar(TSInt32)]: true;
			case [TTyScalar(TSInt64), TTyScalar(TSInt64)]: true;
			case [TTyScalar(TSInt16), TTyScalar(TSInt16)]: true;
			case [TTyScalar(TSInt8), TTyScalar(TSInt8)]: true;
			case _: false;
		};
	}

	static function unwrapIntFromFloatCast(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		return switch (e.kind) {
			case ECall(TCTFreeFunc(fn, _), args) if ((fn == "Float" || fn == "Double") && args.length == 1):
				isIntScalarTy(args[0].ty) ? args[0] : null;
			case _:
				isIntScalarTy(e.ty) ? e : null;
		};
	}

	static function isIntType(ty:IrType):Bool {
		return switch (ty) {
			case TInt(_): true;
			case TNull(inner): isIntType(inner);
			case TTypedef(_, _, _, target): isIntType(target);
			case TAbstract(fullName, _, _):
				fullName == "Int"
					|| fullName == "StdTypes.Int"
					|| fullName == "UInt"
					|| fullName == "StdTypes.UInt"
					|| fullName == "Int8"
					|| fullName == "Int16"
					|| fullName == "Int32"
					|| fullName == "Int64"
					|| fullName == "UInt8"
					|| fullName == "UInt16"
					|| fullName == "UInt32"
					|| fullName == "UInt64";
			case _: false;
		};
	}

	static function isFloatType(ty:IrType):Bool {
		return switch (ty) {
			case TFloat(_): true;
			case TNull(inner): isFloatType(inner);
			case TTypedef(_, _, _, target): isFloatType(target);
			case TAbstract(fullName, _, _):
				fullName == "Float" || fullName == "StdTypes.Float" || fullName == "Float32" || fullName == "Single";
			case _: false;
		};
	}

	static function hasOptionalChainResult(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.kind) {
			case EExt(SEOptionalChain(_, _)): true;
			case ECall(TCTClosure(callee), _): hasOptionalChainResult(callee);
			case ECond(_, thenE, elseE): hasOptionalChainResult(thenE) || hasOptionalChainResult(elseE);
			case _: false;
		};
	}

	static function ensureNonNullString(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		irTy:IrType,
		span:IrSpan
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (isNullableType(irTy) || hasOptionalChainResult(expr)) {
			return lowerNilCoalesce(expr, CoreAst.mkExpr(ELit(TLString("null")), CoreAst.stringType(), span), CoreAst.stringType(), span);
		}
		return expr;
	}

	static function isNullableType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(_): true;
			case TTypedef(_, _, _, target): isNullableType(target);
			case _: false;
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
			case TClass(fullName, _):
				fullName == "Array" || fullName == "std.Array" || fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray" || fullName == "haxe.ds.ReadOnlyArray";
			case TAbstract(fullName, _, underlying):
				fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray" || fullName == "haxe.ds.ReadOnlyArray" || isArrayType(underlying);
			case _: false;
		};
	}

	static function isInt32Type(ty:IrType):Bool {
		return switch (ty) {
			case TInt(width): width == 0 || width == 32;
			case TNull(inner): isInt32Type(inner);
			case TTypedef(_, _, _, target): isInt32Type(target);
			case TAbstract(fullName, _, _): fullName == "Int" || fullName == "StdTypes.Int" || fullName == "Int32" || fullName == "std.Int32";
			case _: false;
		};
	}

	static function isHashMapType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): isHashMapType(inner);
			case TTypedef(_, _, _, target): isHashMapType(target);
			case TClass(fullName, _) | TAbstract(fullName, _, _):
				fullName == "haxe.ds.Map"
					|| fullName == "Map"
					|| fullName == "std.Map"
					|| fullName == "haxe.ds.StringMap"
					|| fullName == "StringMap"
					|| fullName == "std.StringMap"
					|| fullName == "haxe.ds.IntMap"
					|| fullName == "IntMap"
					|| fullName == "std.IntMap"
					|| fullName == "haxe.ds.ObjectMap"
					|| fullName == "haxe.ds.EnumValueMap"
					|| fullName == "haxe.ds.HashMap"
					|| fullName == "HashMap"
					|| fullName == "std.HashMap";
			case _: false;
		};
	}

	static function isResultType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner): isResultType(inner);
			case TTypedef(_, _, _, target): isResultType(target);
			case TEnum(fullName, _):
				fullName == "Result" || fullName == "std.Result" || fullName == "std.Result.Result" || fullName == "bir.IrTypes.BirResult";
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

	static function unwrapTypeRef(ty:Null<IrType>):Null<IrType> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TTypeRef(target): unwrapTypeRef(target);
			case _: ty;
		};
	}

	static function sameIrType(a:Null<IrType>, b:Null<IrType>):Bool {
		var ua = unwrapTypeRef(a);
		var ub = unwrapTypeRef(b);
		if (ua == null || ub == null) {
			return ua == ub;
		}
		return switch [ua, ub] {
			case [TInt(wa), TInt(wb)]: wa == wb;
			case [TFloat(wa), TFloat(wb)]: wa == wb;
			case [TBool, TBool]: true;
			case [TString, TString]: true;
			case [TVoid, TVoid]: true;
			case [TNull(ia), TNull(ib)]: sameIrType(ia, ib);
			case [TClass(na, pa), TClass(nb, pb)] if (na == nb && pa.length == pb.length):
				var i = 0;
				while (i < pa.length) {
					if (!sameIrType(pa[i], pb[i])) return false;
					i = i + 1;
				}
				true;
			case [TAbstract(na, pa, _), TAbstract(nb, pb, _)] if (na == nb && pa.length == pb.length):
				var i = 0;
				while (i < pa.length) {
					if (!sameIrType(pa[i], pb[i])) return false;
					i = i + 1;
				}
				true;
			case [TEnum(na, pa), TEnum(nb, pb)] if (na == nb && pa.length == pb.length):
				var i = 0;
				while (i < pa.length) {
					if (!sameIrType(pa[i], pb[i])) return false;
					i = i + 1;
				}
				true;
			case _: false;
		};
	}
}

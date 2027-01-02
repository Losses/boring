package brbr.targets.dart.lower;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrFunc;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrUnOp;
import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.passes.IntLitNormPass;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.pipeline.SymbolOwnershipTable.SymbolOwner;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;
import brbr.targets.dart.ast.DartPrinterType;

typedef DartLowerExprCallbacks = {
	lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
	lowerType:Null<IrType>->TType<DartTyExt>,
	ownership:SymbolOwnershipTable,
	?isSealedEnum:String->Bool,
	?view:IrView
}

/**
 * Pure BIR -> Dart Core AST expression lowering with zero string rendering.
 *
 * Uses `IntLitNormPass` for exact integer/float literal normalization,
 * `SymbolOwnershipTable` for call/constructor resolution, Dart 3 dialect nodes
 * from `DartExt`, and stdlib mappings for List/Array, String, Math, Std,
 * Result, Bytes, StringBuf, HashMap, and HostIo.
 */
class DartLowerExpr {
	static var tmpSeq:Int = 0;

	public static function freshTmp(prefix:String):String {
		var id = tmpSeq;
		tmpSeq = tmpSeq + 1;
		return prefix + "_" + Std.string(id);
	}

	public static function cacheLValue(
		lowered:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		span:IrSpan
	):{setup:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>, target:TExpr<DartStmtExt, DartExprExt, DartTyExt>} {
		return switch (lowered.kind) {
			case EIndex(recv, idx):
				var arrName = freshTmp("__lv_arr");
				var idxName = freshTmp("__lv_idx");
				var arrIdent = CoreAst.mkExpr(EIdent(arrName), recv.ty, recv.span);
				var idxIdent = CoreAst.mkExpr(EIdent(idxName), idx.ty, idx.span);
				{
					setup: [
						SLocal(arrName, recv.ty, TMFinal, recv, recv.span),
						SLocal(idxName, idx.ty, TMFinal, idx, idx.span)
					],
					target: CoreAst.mkExpr(EIndex(arrIdent, idxIdent), lowered.ty, span)
				};
			case EField(recv, fieldName):
				switch (recv.kind) {
					case EIdent(_):
						{setup: [], target: lowered};
					case _:
						var objName = freshTmp("__lv_obj");
						var objIdent = CoreAst.mkExpr(EIdent(objName), recv.ty, recv.span);
						{
							setup: [SLocal(objName, recv.ty, TMFinal, recv, recv.span)],
							target: CoreAst.mkExpr(EField(objIdent, fieldName), lowered.ty, span)
						};
				}
			case _:
				{setup: [], target: lowered};
		};
	}

	public static function isVmOnlyMeta(name:String):Bool {
		return name == "drop_local" || name == ":drop_local" || name == "move_local" || name == ":move_local";
	}

	public static function isVmMoveMeta(name:String):Bool {
		return name == "move_local" || name == ":move_local";
	}

	public static function isVmOnlyCallName(name:String):Bool {
		return name == "drop_local" || name == "move_local" || name == "__drop_local" || name == "__move_local";
	}

	public static function isVmMoveCallName(name:String):Bool {
		return name == "move_local" || name == "__move_local";
	}

	public static function isBeepF32Type(ty:Null<IrType>):Bool {
		if (!DartLowerType.activeBeepFloatRoleMode || ty == null) {
			return false;
		}
		return switch (ty) {
			case TFloat(FRValue): true;
			case _: false;
		};
	}

	public static function wrapNarrowF32(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(
			ECall(TCTStaticMethod("runtime", "narrowF32"), [expr]),
			expr.ty,
			span
		);
	}

	public static function lowerConst(
		c:IrConst,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		return switch (c) {
			case ICInt(value):
				lowerIntConst(value, ty, span, lowerType);
			case ICFloat(raw):
				lowerFloatConst(raw, ty, floatRole, span, lowerType);
			case ICString(value):
				CoreAst.mkExpr(ELit(TLString(value)), dTy, span);
			case ICBool(value):
				CoreAst.mkExpr(ELit(TLBool(value)), dTy, span);
			case ICNull:
				CoreAst.mkExpr(ELit(TLNull), dTy, span);
			case ICThis:
				lowerThis(ty, span, lowerType);
			case ICSuper:
				CoreAst.mkExpr(EIdent("super"), dTy, span);
		};
	}

	public static function lowerIntConst(
		value:Int,
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		var spec = intSpecForType(ty);
		var lit = IntLitNormPass.normalizeIntLit(Std.string(value), spec.bits, spec.isSigned);
		return CoreAst.mkExpr(ELit(lit), dTy, span);
	}

	public static function lowerFloatConst(
		raw:String,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		var bits = floatBitsForType(ty, floatRole);
		var lit = IntLitNormPass.normalizeFloatLit(raw, bits);
		return CoreAst.mkExpr(ELit(lit), dTy, span);
	}

	public static function lowerIdent(
		name:String,
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		if (name == "compareStrings") {
			return CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("SortedTable"), CoreAst.namedType("SortedTable", "SortedTable", []), span), "compareStrings"), dTy, span);
		}
		return CoreAst.mkExpr(EIdent(escapeDartIdent(name)), dTy, span);
	}

	public static function lowerThis(
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		return CoreAst.mkExpr(EIdent("this"), dTy, span);
	}

	public static function lowerUnOp(
		op:IrUnOp,
		isPostfix:Bool,
		operand:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		var lowered = lowerExpr(operand);
		return switch (op) {
			case UONeg:
				switch (lowered.kind) {
					case ELit(TLInt("-2147483648", _, true)):
						lowered;
					case _:
						CoreAst.mkExpr(EUnary(TUNeg, lowered), dTy, span);
				}
			case UONot:
				CoreAst.mkExpr(EUnary(TUNot, lowered), dTy, span);
			case UONegBits:
				CoreAst.mkExpr(EUnary(TUBitNot, lowered), dTy, span);
			case UOIncrement | UODecrement:
				var binOp:TBinOp = op == UOIncrement ? TBAdd : TBSub;
				var one = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), dTy, span);
				var lv = cacheLValue(lowered, span);
				if (isPostfix) {
					var tmpName = freshTmp("__prev");
					var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), dTy, span);
					var stmts = lv.setup.copy();
					stmts.push(SLocal(tmpName, dTy, TMFinal, lv.target, span));
					stmts.push(SAssign(lv.target, binOp, one, span));
					CoreAst.mkExpr(EBlockExpr(stmts, tmpIdent), dTy, span);
				} else {
					var stmts = lv.setup.copy();
					stmts.push(SAssign(lv.target, binOp, one, span));
					CoreAst.mkExpr(EBlockExpr(stmts, lv.target), dTy, span);
				}
			case UOSpread:
				lowered;
		};
	}

	public static function needsAssignOpDesugar(
		innerOp:IrBinOp,
		lhsTy:Null<IrType>,
		rhsTy:Null<IrType>,
		resultTy:Null<IrType>
	):Bool {
		return switch (innerOp) {
			case BODiv:
				(isIntIrType(resultTy) && isIntIrType(lhsTy) && isIntIrType(rhsTy)) || isBeepF32Type(resultTy);
			case BOMod:
				(isIntIrType(lhsTy) && isIntIrType(rhsTy)) || isBeepF32Type(resultTy);
			case BOShl | BOShr:
				isInt32Signed(resultTy)
					|| isUInt32Type(resultTy)
					|| isInt64Type(resultTy)
					|| isInt32Signed(lhsTy)
					|| isUInt32Type(lhsTy)
					|| isInt64Type(lhsTy)
					|| isNullableIrType(lhsTy)
					|| isNullableIrType(rhsTy);
			case BOUShr:
				true;
			case BOAdd:
				isStringIrType(resultTy)
					|| isStringIrType(lhsTy)
					|| isStringIrType(rhsTy)
					|| isBeepF32Type(resultTy)
					|| isNullableIrType(lhsTy)
					|| isNullableIrType(rhsTy);
			case BOSub | BOMul:
				isBeepF32Type(resultTy) || isNullableIrType(lhsTy) || isNullableIrType(rhsTy);
			case BOAnd | BOOr | BOXor:
				isUInt32Type(resultTy)
					|| isUInt32Type(lhsTy)
					|| isUInt32Type(rhsTy)
					|| isNullableIrType(lhsTy)
					|| isNullableIrType(rhsTy);
			case _:
				false;
		};
	}

	public static function lowerBinOpLowered(
		op:IrBinOp,
		lExpr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		rExpr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lhsTy:Null<IrType>,
		rhsTy:Null<IrType>,
		ty:Null<IrType>,
		span:IrSpan,
		dTy:TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (op) {
			case BOAdd:
				if (isStringIrType(ty) || isStringIrType(lhsTy) || isStringIrType(rhsTy)) {
					var lStr = if (isStringIrType(lhsTy)) {
						if (isNullableIrType(lhsTy)) {
							CoreAst.mkExpr(EExt(DEIfNull(lExpr, CoreAst.mkExpr(ELit(TLString("null")), CoreAst.stringType(), span))), CoreAst.stringType(), span);
						} else {
							lExpr;
						}
					} else {
						toStringCall(lExpr, span);
					};
					var rStr = if (isStringIrType(rhsTy)) {
						if (isNullableIrType(rhsTy)) {
							CoreAst.mkExpr(EExt(DEIfNull(rExpr, CoreAst.mkExpr(ELit(TLString("null")), CoreAst.stringType(), span))), CoreAst.stringType(), span);
						} else {
							rExpr;
						}
					} else {
						toStringCall(rExpr, span);
					};
					CoreAst.mkExpr(EBinary(TBAdd, lStr, rStr), CoreAst.stringType(), span);
				} else {
					if (isNullableIrType(lhsTy)) {
						lExpr = wrapNullAssertIfNeeded(lExpr, lExpr.span);
					}
					if (isNullableIrType(rhsTy)) {
						rExpr = wrapNullAssertIfNeeded(rExpr, rExpr.span);
					}
					var addExpr = CoreAst.mkExpr(EBinary(TBAdd, lExpr, rExpr), dTy, span);
					var isInt32Result = switch (dTy) {
						case TTyScalar(TSInt32): true;
						case _: false;
					};
					var isLeU32 = isInt32Result && switch [lExpr.kind, rExpr.kind] {
						case [EBinary(TBBitOr, _, _), EBinary(TBMul, _, mulR)]:
							switch (mulR.kind) {
								case ELit(TLInt("16777216", _, _)): true;
								case _: false;
							}
						case _: false;
					};
					isLeU32
						? CoreAst.mkExpr(
							ECall(TCTMethod(addExpr, "toSigned"), [CoreAst.mkExpr(ELit(TLInt("32", 32, true)), CoreAst.int32Type(), span)]),
							dTy,
							span
						)
						: (isBeepF32Type(ty) ? wrapNarrowF32(addExpr, span) : addExpr);
				}
			case BODiv:
				if (isNullableIrType(lhsTy)) {
					lExpr = wrapNullAssertIfNeeded(lExpr, lExpr.span);
				}
				if (isNullableIrType(rhsTy)) {
					rExpr = wrapNullAssertIfNeeded(rExpr, rExpr.span);
				}
				if (isIntIrType(ty) && isIntIrType(lhsTy) && isIntIrType(rhsTy)) {
					CoreAst.mkExpr(EExt(DEIntDiv(lExpr, rExpr)), dTy, span);
				} else {
					var divExpr = CoreAst.mkExpr(EBinary(TBDiv, lExpr, rExpr), dTy, span);
					isBeepF32Type(ty) ? wrapNarrowF32(divExpr, span) : divExpr;
				}
			case BOMod:
				if (isNullableIrType(lhsTy)) {
					lExpr = wrapNullAssertIfNeeded(lExpr, lExpr.span);
				}
				if (isNullableIrType(rhsTy)) {
					rExpr = wrapNullAssertIfNeeded(rExpr, rExpr.span);
				}
				if (isIntIrType(lhsTy) && isIntIrType(rhsTy)) {
					CoreAst.mkExpr(ECall(TCTMethod(lExpr, "remainder"), [rExpr]), dTy, span);
				} else {
					var modExpr = CoreAst.mkExpr(EBinary(TBMod, lExpr, rExpr), dTy, span);
					isBeepF32Type(ty) ? wrapNarrowF32(modExpr, span) : modExpr;
				}
			case BOLt | BOLtEq | BOGt | BOGtEq:
				if (isNullableIrType(lhsTy)) {
					lExpr = wrapNullAssertIfNeeded(lExpr, lExpr.span);
				}
				if (isNullableIrType(rhsTy)) {
					rExpr = wrapNullAssertIfNeeded(rExpr, rExpr.span);
				}
				if (isStringIrType(lhsTy) && isStringIrType(rhsTy)) {
					var cmp = CoreAst.mkExpr(ECall(TCTMethod(lExpr, "compareTo"), [rExpr]), CoreAst.int32Type(), span);
					var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
					CoreAst.mkExpr(EBinary(mapBinOp(op), cmp, zero), CoreAst.boolType(), span);
				} else {
					CoreAst.mkExpr(EBinary(mapBinOp(op), lExpr, rExpr), dTy, span);
				}
			case BOAssign:
				rExpr = specializeEmptyArrayFromPeer(rExpr, lExpr.ty);
				var lv = cacheLValue(lExpr, span);
				var stmts = lv.setup.copy();
				stmts.push(SAssign(lv.target, null, rExpr, span));
				CoreAst.mkExpr(EBlockExpr(stmts, lv.target), dTy, span);
			case BOAssignOp(innerOp):
				var lv = cacheLValue(lExpr, span);
				var stmts = lv.setup.copy();
				var opTy = lhsTy != null ? lhsTy : ty;
				if (needsAssignOpDesugar(innerOp, lhsTy, rhsTy, opTy)) {
					var computed = lowerBinOpLowered(innerOp, lv.target, rExpr, lhsTy, rhsTy, opTy, span, lv.target.ty);
					stmts.push(SAssign(lv.target, null, computed, span));
				} else {
					stmts.push(SAssign(lv.target, mapBinOp(innerOp), rExpr, span));
				}
				CoreAst.mkExpr(EBlockExpr(stmts, lv.target), dTy, span);
			case BOInterval:
				CoreAst.mkExpr(ERecordLit("BoringRange", [
					{name: "start", value: lExpr},
					{name: "end", value: rExpr}
				]), dTy, span);
			case BOArrow:
				CoreAst.mkExpr(ETupleLit([lExpr, rExpr]), dTy, span);
			case BOBoolAnd | BOBoolOr:
				if (isNullableIrType(lhsTy)) {
					lExpr = CoreAst.mkExpr(
						EBinary(TBEq, lExpr, CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), lExpr.span)),
						CoreAst.boolType(),
						lExpr.span
					);
				}
				if (isNullableIrType(rhsTy)) {
					rExpr = CoreAst.mkExpr(
						EBinary(TBEq, rExpr, CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), rExpr.span)),
						CoreAst.boolType(),
						rExpr.span
					);
				}
				CoreAst.mkExpr(EBinary(mapBinOp(op), lExpr, rExpr), dTy, span);
			case BOShl:
				var lBit = isNullableIrType(lhsTy) ? wrapNullAssertIfNeeded(lExpr, lExpr.span) : lExpr;
				var rBit = maskShiftCount(isNullableIrType(rhsTy) ? wrapNullAssertIfNeeded(rExpr, rExpr.span) : rExpr, ty, lhsTy, rExpr.span);
				var raw = CoreAst.mkExpr(EBinary(TBShl, lBit, rBit), dTy, span);
				if (isInt32Signed(ty)) {
					wrapToSigned32(raw, span);
				} else if (isUInt32Type(ty)) {
					var mask = CoreAst.mkExpr(ELit(TLInt("4294967295", 64, true)), CoreAst.uint32Type(), span);
					CoreAst.mkExpr(EBinary(TBBitAnd, raw, mask), dTy, span);
				} else {
					raw;
				}
			case BOShr:
				var lBit = isNullableIrType(lhsTy) ? wrapNullAssertIfNeeded(lExpr, lExpr.span) : lExpr;
				var rBit = maskShiftCount(isNullableIrType(rhsTy) ? wrapNullAssertIfNeeded(rExpr, rExpr.span) : rExpr, ty, lhsTy, rExpr.span);
				var lhsShr = isInt32Signed(ty) ? wrapToSigned32(lBit, lExpr.span) : lBit;
				CoreAst.mkExpr(EBinary(TBShr, lhsShr, rBit), dTy, span);
			case BOUShr:
				var lBit = isNullableIrType(lhsTy) ? wrapNullAssertIfNeeded(lExpr, lExpr.span) : lExpr;
				var rBit = maskShiftCount(isNullableIrType(rhsTy) ? wrapNullAssertIfNeeded(rExpr, rExpr.span) : rExpr, ty, lhsTy, rExpr.span);
				if (isInt32Signed(ty)) {
					var mask = CoreAst.mkExpr(ELit(TLInt("4294967295", 64, true)), CoreAst.int32Type(), lExpr.span);
					var masked = CoreAst.mkExpr(EBinary(TBBitAnd, lBit, mask), dTy, lExpr.span);
					var raw = CoreAst.mkExpr(EBinary(TBUShr, masked, rBit), dTy, span);
					wrapToSigned32(raw, span);
				} else if (isUInt32Type(ty) || isUInt32Type(lhsTy)) {
					var mask = CoreAst.mkExpr(ELit(TLInt("4294967295", 64, true)), CoreAst.uint32Type(), lExpr.span);
					var masked = CoreAst.mkExpr(EBinary(TBBitAnd, lBit, mask), dTy, lExpr.span);
					CoreAst.mkExpr(EBinary(TBUShr, masked, rBit), dTy, span);
				} else {
					CoreAst.mkExpr(EBinary(TBUShr, lBit, rBit), dTy, span);
				}
			case BOSub | BOMul:
				var lArith = isNullableIrType(lhsTy) ? wrapNullAssertIfNeeded(lExpr, lExpr.span) : lExpr;
				var rArith = isNullableIrType(rhsTy) ? wrapNullAssertIfNeeded(rExpr, rExpr.span) : rExpr;
				var arithExpr = CoreAst.mkExpr(EBinary(mapBinOp(op), lArith, rArith), dTy, span);
				isBeepF32Type(ty) ? wrapNarrowF32(arithExpr, span) : arithExpr;
			case BOAnd | BOOr | BOXor:
				var lBit = isNullableIrType(lhsTy) ? wrapNullAssertIfNeeded(lExpr, lExpr.span) : lExpr;
				var rBit = isNullableIrType(rhsTy) ? wrapNullAssertIfNeeded(rExpr, rExpr.span) : rExpr;
				var bitExpr = CoreAst.mkExpr(EBinary(mapBinOp(op), lBit, rBit), dTy, span);
				if (isUInt32Type(ty) || isUInt32Type(lhsTy) || isUInt32Type(rhsTy)) {
					var mask = CoreAst.mkExpr(ELit(TLInt("4294967295", 64, true)), CoreAst.uint32Type(), span);
					CoreAst.mkExpr(EBinary(TBBitAnd, bitExpr, mask), dTy, span);
				} else {
					bitExpr;
				}
			case BOEq | BONotEq:
				CoreAst.mkExpr(EBinary(mapBinOp(op), lExpr, rExpr), dTy, span);
		};
	}

	public static function lowerBinOp(
		op:IrBinOp,
		lhs:IrExpr,
		rhs:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		var lExpr = lowerExpr(lhs);
		var rExpr = lowerExpr(rhs);
		if (op == BOEq || op == BONotEq) {
			var lhsIsNull = switch (lhs.kind) { case EConst(ICNull): true; case _: false; };
			var rhsIsNull = switch (rhs.kind) { case EConst(ICNull): true; case _: false; };
			var isNullCmp = lhsIsNull || rhsIsNull;
			if (!isNullCmp && isBytesIrType(lhs.ty) && isBytesIrType(rhs.ty)) {
				var eqCall = CoreAst.mkExpr(ECall(TCTFreeFunc("beepBytesEqual", null), [lExpr, rExpr]), dTy, span);
				return op == BONotEq ? CoreAst.mkExpr(EUnary(TUNot, eqCall), dTy, span) : eqCall;
			}
		}
		return lowerBinOpLowered(op, lExpr, rExpr, lhs.ty, rhs.ty, ty, span, dTy);
	}

	static function isInt32Signed(ty:Null<IrType>):Bool {
		if (!isIntIrType(ty)) {
			return false;
		}
		var spec = intSpecForType(ty);
		return spec.bits == 32 && spec.isSigned;
	}

	static function isUInt32Type(ty:Null<IrType>):Bool {
		if (!isIntIrType(ty)) {
			return false;
		}
		var spec = intSpecForType(ty);
		return spec.bits == 32 && !spec.isSigned;
	}

	static function wrapToSigned32(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(
			ECall(TCTMethod(expr, "toSigned"), [CoreAst.mkExpr(ELit(TLInt("32", 32, true)), CoreAst.int32Type(), span)]),
			expr.ty,
			span
		);
	}

	static function isInt64Type(ty:Null<IrType>):Bool {
		if (!isIntIrType(ty)) {
			return false;
		}
		return intSpecForType(ty).bits == 64;
	}

	static function maskShiftCount(
		rExpr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		resultTy:IrType,
		lhsTy:IrType,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var maskVal = if (isInt32Signed(resultTy) || isUInt32Type(resultTy) || isInt32Signed(lhsTy) || isUInt32Type(lhsTy)) {
			31;
		} else if (isInt64Type(resultTy) || isInt64Type(lhsTy)) {
			63;
		} else {
			return rExpr;
		};
		switch (rExpr.kind) {
			case ELit(TLInt(raw, _, _)):
				var parsed = Std.parseInt(raw);
				if (parsed != null && parsed >= 0 && parsed <= maskVal) {
					return rExpr;
				}
			case _:
		}
		var maskLit = CoreAst.mkExpr(ELit(TLInt(Std.string(maskVal), 32, true)), CoreAst.int32Type(), span);
		return CoreAst.mkExpr(EBinary(TBBitAnd, rExpr, maskLit), rExpr.ty, span);
	}

	public static function lowerCast(
		expr:IrExpr,
		targetTy:IrType,
		castKind:CastKind,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTarget = lowerType(targetTy);
		var lowered = lowerExpr(expr);
		if (isStringIrType(targetTy) && !isStringIrType(expr.ty)) {
			return toStringCall(lowered, span);
		}
		if (isIntIrType(targetTy) && isFloatIrType(expr.ty)) {
			return CoreAst.mkExpr(ECall(TCTMethod(lowered, "toInt"), []), dTarget, span);
		}
		if (isFloatIrType(targetTy) && isIntIrType(expr.ty)) {
			return CoreAst.mkExpr(ECall(TCTMethod(lowered, "toDouble"), []), dTarget, span);
		}
		if (!isNullableIrType(targetTy) && isNullableIrType(expr.ty)) {
			return lowerNullAssert(lowered, dTarget, span);
		}
		if (sameIrType(expr.ty, targetTy)) {
			return lowered;
		}
		switch (lowered.kind) {
			case EExt(DENullAssert(_)):
				return lowered;
			case _:
		}
		return switch (castKind) {
			case CKTransparent:
				lowered;
			case CKNumericConvert:
				CoreAst.mkExpr(ECast(lowered, dTarget, TCNumeric), dTarget, span);
			case CKDowncast:
				CoreAst.mkExpr(ECast(lowered, dTarget, TCDowncast), dTarget, span);
			case CKArrayBoundary:
				CoreAst.mkExpr(ECast(lowered, dTarget, TCSafeCast), dTarget, span);
		};
	}

	static function specializeArrayTypeFromPeer(
		targetTy:TType<DartTyExt>,
		peerTy:TType<DartTyExt>
	):TType<DartTyExt> {
		return switch [targetTy, peerTy] {
			case [TTyArray(TTyParam(_), readOnly), TTyArray(peerElem, _)]:
				switch (peerElem) {
					case TTyParam(_): targetTy;
					case _: CoreAst.arrayType(peerElem, readOnly);
				}
			case _:
				targetTy;
		};
	}

	public static function specializeEmptyArrayFromPeer(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		peerTy:TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case EArrayLit(elements) if (elements.length == 0):
				var newTy = specializeArrayTypeFromPeer(expr.ty, peerTy);
				if (newTy != expr.ty) CoreAst.mkExpr(EArrayLit([]), newTy, expr.span) else expr;
			case ECond(c, t, e):
				var nt = specializeEmptyArrayFromPeer(t, peerTy);
				var ne = specializeEmptyArrayFromPeer(e, peerTy);
				var nty = specializeArrayTypeFromPeer(expr.ty, peerTy);
				if (nt != t || ne != e || nty != expr.ty) {
					CoreAst.mkExpr(ECond(c, nt, ne), nty, expr.span);
				} else {
					expr;
				}
			case _:
				expr;
		};
	}

	public static function lowerTernary(
		cond:IrExpr,
		thenExpr:IrExpr,
		elseExpr:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		var cExpr = lowerExpr(cond);
		var tExpr = lowerExpr(thenExpr);
		var eExpr = lowerExpr(elseExpr);
		tExpr = specializeEmptyArrayFromPeer(tExpr, eExpr.ty);
		eExpr = specializeEmptyArrayFromPeer(eExpr, tExpr.ty);
		dTy = specializeArrayTypeFromPeer(dTy, tExpr.ty);
		dTy = specializeArrayTypeFromPeer(dTy, eExpr.ty);
		// Dart does not type-promote field reads after `recv.field != null` / `== null` in a ternary.
		switch (cExpr.kind) {
			case EBinary(op, lhs, rhs) if (op == TBNotEq || op == TBEq):
				var guard:Null<{recv:String, field:String}> = switch [lhs.kind, rhs.kind] {
					case [EField(r, f), ELit(TLNull)]:
						switch (r.kind) {
							case EIdent(rn): {recv: rn, field: f};
							case _: null;
						}
					case [ELit(TLNull), EField(r, f)]:
						switch (r.kind) {
							case EIdent(rn): {recv: rn, field: f};
							case _: null;
						}
					case _: null;
				};
				if (guard != null) {
					if (op == TBNotEq) {
						tExpr = assertNonNullField(tExpr, guard.recv, guard.field);
					} else {
						eExpr = assertNonNullField(eExpr, guard.recv, guard.field);
					}
				}
			case _:
		}
		var cIsNullableBool = switch (cExpr.ty) {
			case TTyNullable(TTyScalar(TSBool)): true;
			case _: false;
		};
		if (cIsNullableBool) {
			cExpr = CoreAst.mkExpr(
				EBinary(TBEq, cExpr, CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), cond.span)),
				CoreAst.boolType(),
				cond.span
			);
		}
		var dIsFloat = switch (dTy) {
			case TTyFloat(_, _): true;
			case _: false;
		};
		var tIsFloat = switch (tExpr.ty) {
			case TTyFloat(_, _): true;
			case _: false;
		};
		var eIsFloat = switch (eExpr.ty) {
			case TTyFloat(_, _): true;
			case _: false;
		};
		var tIsInt = switch (tExpr.ty) {
			case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
			case _: false;
		};
		var eIsInt = switch (eExpr.ty) {
			case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
			case _: false;
		};
		if ((dIsFloat || eIsFloat) && tIsInt) {
			tExpr = CoreAst.mkExpr(
				ECall(TCTMethod(tExpr, "toDouble"), []),
				CoreAst.floatType(64, FRValue),
				thenExpr.span
			);
		}
		if ((dIsFloat || tIsFloat) && eIsInt) {
			eExpr = CoreAst.mkExpr(
				ECall(TCTMethod(eExpr, "toDouble"), []),
				CoreAst.floatType(64, FRValue),
				elseExpr.span
			);
		}
		if (dIsFloat || eIsFloat) {
			tExpr = coerceBlockReturnsToDouble(tExpr);
		}
		if (dIsFloat || tIsFloat) {
			eExpr = coerceBlockReturnsToDouble(eExpr);
		}
		return CoreAst.mkExpr(ECond(cExpr, tExpr, eExpr), dTy, span);
	}

	static function coerceBlockReturnsToDouble(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case EBlockExpr(stmts, tail):
				var newStmts = coerceStmtReturnsToDouble(stmts);
				var newTail = tail;
				if (tail != null) {
					var isInt = switch (tail.ty) {
						case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
						case _: false;
					};
					if (isInt) {
						newTail = CoreAst.mkExpr(
							ECall(TCTMethod(tail, "toDouble"), []),
							CoreAst.floatType(64, FRValue),
							tail.span
						);
					}
				}
				CoreAst.mkExpr(EBlockExpr(newStmts, newTail), expr.ty, expr.span);
			case _: expr;
		};
	}

	static function coerceStmtReturnsToDouble(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (st in stmts) {
			out.push(switch (st) {
				case SReturn(val, sp) if (val != null):
					var isInt = switch (val.ty) {
						case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
						case _: false;
					};
					if (isInt) {
						SReturn(
							CoreAst.mkExpr(
								ECall(TCTMethod(val, "toDouble"), []),
								CoreAst.floatType(64, FRValue),
								val.span
							),
							sp
						);
					} else {
						st;
					}
				case SSwitch(subj, arms, def, sp):
					var newArms = new Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>>();
					for (a in arms) {
						newArms.push({pattern: a.pattern, guard: a.guard, body: coerceStmtReturnsToDouble(a.body)});
					}
					SSwitch(subj, newArms, def != null ? coerceStmtReturnsToDouble(def) : null, sp);
				case SIf(c, tb, eb, sp):
					SIf(c, coerceStmtReturnsToDouble(tb), eb != null ? coerceStmtReturnsToDouble(eb) : null, sp);
				case _: st;
			});
		}
		return out;
	}

	static function assertNonNullField(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		recvName:String,
		fieldName:String
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var nonNullTy = switch (expr.ty) {
			case TTyNullable(inner): inner;
			case _: expr.ty;
		};
		return switch (expr.kind) {
			case EField(r, f) if (f == fieldName):
				var matches = switch (r.kind) {
					case EIdent(rn): rn == recvName;
					case _: false;
				};
				matches
					? CoreAst.mkExpr(EExt(DENullAssert(expr)), nonNullTy, expr.span)
					: CoreAst.mkExpr(EField(assertNonNullField(r, recvName, fieldName), f), expr.ty, expr.span);
			case EField(r, f):
				CoreAst.mkExpr(EField(assertNonNullField(r, recvName, fieldName), f), expr.ty, expr.span);
			case ECall(target, args):
				var newTarget = switch (target) {
					case TCTMethod(mRecv, mName):
						TCTMethod(assertNonNullField(mRecv, recvName, fieldName), mName);
					case TCTClosure(callee):
						TCTClosure(assertNonNullField(callee, recvName, fieldName));
					case _: target;
				};
				var newArgs = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (a in args) {
					newArgs.push(assertNonNullField(a, recvName, fieldName));
				}
				CoreAst.mkExpr(ECall(newTarget, newArgs), expr.ty, expr.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(
					EBinary(op, assertNonNullField(l, recvName, fieldName), assertNonNullField(r, recvName, fieldName)),
					expr.ty,
					expr.span
				);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, assertNonNullField(inner, recvName, fieldName)), expr.ty, expr.span);
			case ECond(c, t, e):
				CoreAst.mkExpr(
					ECond(
						assertNonNullField(c, recvName, fieldName),
						assertNonNullField(t, recvName, fieldName),
						assertNonNullField(e, recvName, fieldName)
					),
					expr.ty,
					expr.span
				);
			case EIndex(arr, idx):
				CoreAst.mkExpr(
					EIndex(assertNonNullField(arr, recvName, fieldName), assertNonNullField(idx, recvName, fieldName)),
					expr.ty,
					expr.span
				);
			case EBlockExpr(stmts, tail):
				var newStmts = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
				for (st in stmts) {
					newStmts.push(switch (st) {
						case SLocal(n, ty, m, init, sp):
							var newInit = init != null ? assertNonNullField(init, recvName, fieldName) : null;
							var newTy = ty;
							if (newInit != null && ty != null) {
								switch (newInit.kind) {
									case EExt(DENullAssert(_)):
										switch (ty) {
											case TTyNullable(inner): newTy = inner;
											case _:
										}
									case _:
								}
							}
							SLocal(n, newTy, m, newInit, sp);
						case SAssign(lhs, op, rhs, sp):
							SAssign(lhs, op, assertNonNullField(rhs, recvName, fieldName), sp);
						case SReturn(val, sp):
							SReturn(val != null ? assertNonNullField(val, recvName, fieldName) : null, sp);
						case SExpr(e, sp):
							SExpr(assertNonNullField(e, recvName, fieldName), sp);
						case _: st;
					});
				}
				var newTail = tail != null ? assertNonNullField(tail, recvName, fieldName) : null;
				CoreAst.mkExpr(EBlockExpr(newStmts, newTail), expr.ty, expr.span);
			case _: expr;
		};
	}

	public static function lowerIfNull(
		left:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		right:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		ty:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(EExt(DEIfNull(left, right)), ty, span);
	}

	public static function lowerIsCheck(
		inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		target:TType<DartTyExt>,
		negated:Bool,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(EExt(DEIsCheck(inner, target, negated)), CoreAst.boolType(), span);
	}

	public static function lowerNullAssert(
		inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		ty:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(EExt(DENullAssert(inner)), ty, span);
	}

	public static function lowerConditionalAccess(
		recv:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		member:String,
		ty:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(EExt(DEConditionalAccess(recv, member)), ty, span);
	}

	public static function lowerCascade(
		recv:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		ops:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		ty:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(EExt(DECascade(recv, ops)), ty, span);
	}

	public static function lowerPrefixedRef(
		prefix:String,
		name:String,
		ty:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(EExt(DEPrefixedRef(prefix, name)), ty, span);
	}

	public static function lowerConstLit(
		inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return CoreAst.mkExpr(EExt(DEConstLit(inner)), inner.ty, span);
	}

	static function wrapNullAssertIfNeeded(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case EExt(DENullAssert(inner)):
				switch (inner.kind) {
					case EExt(DEConditionalAccess(recv, member)):
						var nnRecv = wrapNullAssertIfNeeded(recv, recv.span);
						var fieldAccess = CoreAst.mkExpr(EField(nnRecv, member), expr.ty, inner.span);
						lowerNullAssert(fieldAccess, expr.ty, span);
					case _:
						expr;
				}
			case EExt(DEConditionalAccess(recv, member)):
				var nnRecv = wrapNullAssertIfNeeded(recv, recv.span);
				var nonNullTy = switch (expr.ty) {
					case TTyNullable(inner): inner;
					case _: expr.ty;
				};
				var fieldAccess = CoreAst.mkExpr(EField(nnRecv, member), nonNullTy, span);
				lowerNullAssert(fieldAccess, nonNullTy, span);
			case ELit(TLNull):
				expr;
			case _:
				var nonNullTy = switch (expr.ty) {
					case TTyNullable(inner): inner;
					case _: expr.ty;
				};
				lowerNullAssert(expr, nonNullTy, span);
		};
	}

	public static function lowerArray(
		target:IrExpr,
		index:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var recv = lowerExpr(target);
		if (isNullableIrType(target.ty)) {
			recv = wrapNullAssertIfNeeded(recv, target.span);
		}
		var idx = lowerExpr(index);
		if (isNullableIrType(index.ty)) {
			idx = wrapNullAssertIfNeeded(idx, index.span);
		}
		return CoreAst.mkExpr(EIndex(recv, idx), lowerType(ty), span);
	}

	static function stmtContainsLoop(s:TStmt<DartStmtExt, DartExprExt, DartTyExt>):Bool {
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

	static function collectTailExprToList(
		s:TStmt<DartStmtExt, DartExprExt, DartTyExt>,
		accIdent:String,
		elemTy:TType<DartTyExt>
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		var accTy = CoreAst.arrayType(elemTy, false);
		return switch (s) {
			case SSwitch(subj, arms, defaultArm, sp):
				var newArms = [];
				for (arm in arms) {
					var newBody = [];
					for (i in 0...arm.body.length) {
						newBody.push(i == arm.body.length - 1 ? collectTailExprToList(arm.body[i], accIdent, elemTy) : arm.body[i]);
					}
					newArms.push({pattern: arm.pattern, guard: arm.guard, body: newBody});
				}
				var newDef:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>> = null;
				if (defaultArm != null) {
					var db = [];
					for (i in 0...defaultArm.length) {
						db.push(i == defaultArm.length - 1 ? collectTailExprToList(defaultArm[i], accIdent, elemTy) : defaultArm[i]);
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
								ECall(TCTMethod(CoreAst.mkExpr(EIdent(accIdent), accTy, sp), "add"), [btail]),
								CoreAst.voidType(),
								btail.span
							), btail.span));
							SBlock(newB, sp);
						} else if (bstmts.length > 0) {
							var newB = [];
							for (i in 0...bstmts.length) {
								newB.push(i == bstmts.length - 1 ? collectTailExprToList(bstmts[i], accIdent, elemTy) : bstmts[i]);
							}
							SBlock(newB, sp);
						} else {
							s;
						}
					case _:
						var addCall = CoreAst.mkExpr(
							ECall(TCTMethod(CoreAst.mkExpr(EIdent(accIdent), accTy, sp), "add"), [e]),
							CoreAst.voidType(),
							sp
						);
						SExpr(addCall, sp);
				}
			case SIf(cond, thenBody, elseBody, sp):
				var nt = [];
				for (i in 0...thenBody.length) {
					nt.push(i == thenBody.length - 1 ? collectTailExprToList(thenBody[i], accIdent, elemTy) : thenBody[i]);
				}
				var ne:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>> = null;
				if (elseBody != null) {
					var arr = [];
					for (i in 0...elseBody.length) {
						arr.push(i == elseBody.length - 1 ? collectTailExprToList(elseBody[i], accIdent, elemTy) : elseBody[i]);
					}
					ne = arr;
				}
				SIf(cond, nt, ne, sp);
			case SForIter(name, iter, body, sp):
				var nb = [];
				for (i in 0...body.length) {
					nb.push(i == body.length - 1 ? collectTailExprToList(body[i], accIdent, elemTy) : body[i]);
				}
				SForIter(name, iter, nb, sp);
			case SForRange(name, start, end, inc, body, sp):
				var nb = [];
				for (i in 0...body.length) {
					nb.push(i == body.length - 1 ? collectTailExprToList(body[i], accIdent, elemTy) : body[i]);
				}
				SForRange(name, start, end, inc, nb, sp);
			case SWhile(cond, body, sp):
				var nb = [];
				for (i in 0...body.length) {
					nb.push(i == body.length - 1 ? collectTailExprToList(body[i], accIdent, elemTy) : body[i]);
				}
				SWhile(cond, nb, sp);
			case SBlock(body, sp):
				var nb = [];
				for (i in 0...body.length) {
					nb.push(i == body.length - 1 ? collectTailExprToList(body[i], accIdent, elemTy) : body[i]);
				}
				SBlock(nb, sp);
			case _: s;
		};
	}

	public static function lowerArrayDecl(
		elements:Array<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		var out:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>> = [];
		var elemIsFloat = switch (dTy) {
			case TTyArray(TTyFloat(_, _), _): true;
			case _: false;
		};
		var i = 0;
		while (i < elements.length) {
			var el = lowerExpr(elements[i]);
			if (elemIsFloat && isIntIrType(elements[i].ty)) {
				el = switch (el.kind) {
					case ELit(TLInt(raw, _, _)):
						CoreAst.mkExpr(ELit(TLFloat(raw + ".0", 64)), CoreAst.floatType(64, FRValue), elements[i].span);
					case _:
						CoreAst.mkExpr(ECall(TCTMethod(el, "toDouble"), []), CoreAst.floatType(64, FRValue), elements[i].span);
				};
			}
			out.push(el);
			i = i + 1;
		}
		if (out.length == 1) {
			switch (out[0].kind) {
				case EBlockExpr(stmts, null) if (stmts.length > 0):
					var hasLoop = false;
					for (st in stmts) {
						if (stmtContainsLoop(st)) {
							hasLoop = true;
							break;
						}
					}
					if (hasLoop) {
						var elemTy = switch (dTy) {
							case TTyArray(et, _): et;
							case _: out[0].ty;
						};
						var accName = freshTmp("__comp");
						var accTy = CoreAst.arrayType(elemTy, false);
						var newStmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> = [
							SLocal(accName, accTy, TMFinal, CoreAst.mkExpr(EArrayLit([]), accTy, span), span)
						];
						for (st in stmts) {
							newStmts.push(stmtContainsLoop(st) ? collectTailExprToList(st, accName, elemTy) : st);
						}
						return CoreAst.mkExpr(EBlockExpr(newStmts, CoreAst.mkExpr(EIdent(accName), accTy, span)), dTy, span);
					}
				case _:
			}
		}
		return CoreAst.mkExpr(EArrayLit(out), dTy, span);
	}

	public static function lowerObjectDecl(
		fields:Array<IrObjectField>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>,
		?view:IrView
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		var targetFields = lookupObjectTargetFields(ty, view);
		var out:Array<{name:String, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var fv = lowerExpr(f.expr);
			if (targetFields != null) {
				for (tf in targetFields) {
					if (tf.name == f.name) {
						var expTy = lowerType(tf.ty);
						fv = rewriteAnonStructArgExpr(fv, expTy, tf.ty, lowerType, view);
						break;
					}
				}
			}
			out.push({name: escapeDartIdent(f.name), value: fv});
			i = i + 1;
		}
		var typeName = switch (dTy) {
			case TTyNamed(_, localName, _): localName;
			case _: null;
		};
		return CoreAst.mkExpr(ERecordLit(typeName, out), dTy, span);
	}

	public static function lowerField(
		target:IrExpr,
		fieldName:String,
		isStatic:Bool,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>,
		ownership:SymbolOwnershipTable,
		?view:IrView
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		if (isStatic) {
			var ownerName = switch (target.kind) {
				case ETypeExpr(fullName): fullName;
				case _: "";
			};
			if (ownerName == "Math" || ownerName == "std.Math") {
				return lowerMathField(fieldName, dTy, span);
			}
			var resolvedOwner = resolveTypeSymbol(ownerName, ownership);
			if (view != null && ownerName != "") {
				var enumDecl = view.getEnum(ownerName);
				if (enumDecl != null) {
					var isSealed = false;
					for (ec in enumDecl.ctors) {
						if (ec.args.length > 0) {
							isSealed = true;
							break;
						}
					}
					if (isSealed) {
						for (ec in enumDecl.ctors) {
							if (ec.name == fieldName && ec.args.length == 0) {
								var ctorTyArgs:Array<TType<DartTyExt>> = [];
								switch (ty) {
									case TEnum(_, innerArgs) if (innerArgs.length > 0 && enumDecl.typeParams.length == innerArgs.length):
										var allConcrete = true;
										for (ia in innerArgs) {
											switch (ia) {
												case TVoid:
													allConcrete = false;
												case _:
											}
										}
										if (allConcrete) {
											for (ia in innerArgs) ctorTyArgs.push(lowerType(ia));
										}
									case _:
								}
								var escapedField = escapeDartIdent(fieldName);
								var collPrefix = DartImports.qualifyTypeMemberIfColliding(ownerName, escapedField, view);
								if (collPrefix != null) {
									return CoreAst.mkExpr(ECall(TCTNew(collPrefix + "." + escapedField, ctorTyArgs), []), dTy, span);
								}
								return CoreAst.mkExpr(ECall(TCTNew(escapedField, ctorTyArgs), []), dTy, span);
							}
						}
					}
				}
				if (view.getAbstract(ownerName) != null) {
					resolvedOwner = resolvedOwner + "_Impl_";
				}
			}
			var ownerPrefix = DartImports.qualifyTypeMemberIfColliding(ownerName, resolvedOwner, view);
			if (ownerPrefix != null) {
				return CoreAst.mkExpr(EExt(DEPrefixedRef(ownerPrefix + "." + resolvedOwner, escapeDartIdent(fieldName))), dTy, span);
			}
			return CoreAst.mkExpr(EExt(DEPrefixedRef(resolvedOwner, escapeDartIdent(fieldName))), dTy, span);
		}
		var recv = lowerExpr(target);
		if (isNullableIrType(target.ty)) {
			if (isNullableIrType(ty)) {
				return lowerConditionalAccess(recv, escapeDartIdent(fieldName), dTy, span);
			}
			recv = wrapNullAssertIfNeeded(recv, target.span);
		}
		return CoreAst.mkExpr(EField(recv, escapeDartIdent(fieldName)), dTy, span);
	}

	public static function lowerNew(
		classFullName:String,
		typeParams:Array<IrType>,
		args:Array<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>,
		ownership:SymbolOwnershipTable,
		?view:IrView
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var dTy = lowerType(ty);
		var dArgs = lowerArgList(args, lowerExpr);
		if (view != null) {
			var cls = view.getClass(classFullName);
			if (cls != null && cls.ctor != null) {
				switch (cls.ctor.kind) {
					case IFKMethod(ctorFunc):
						var ai = 0;
						while (ai < dArgs.length && ai < ctorFunc.args.length) {
							var paramTy = ctorFunc.args[ai].ty;
							if (isFloatIrType(paramTy) && ai < args.length && isIntIrType(args[ai].ty)) {
								dArgs[ai] = switch (dArgs[ai].kind) {
									case ELit(TLInt(raw, _, _)):
										CoreAst.mkExpr(ELit(TLFloat(raw + ".0", 64)), CoreAst.floatType(64, FRValue), args[ai].span);
									case _:
										CoreAst.mkExpr(ECall(TCTMethod(dArgs[ai], "toDouble"), []), CoreAst.floatType(64, FRValue), args[ai].span);
								};
							} else if (!isNullableIrType(paramTy) && ai < args.length && isNullableIrType(args[ai].ty)) {
								var defExpr = ctorFunc.args[ai].defaultExpr;
								if (defExpr != null) {
									dArgs[ai] = CoreAst.mkExpr(EExt(DEIfNull(dArgs[ai], lowerExpr(defExpr))), lowerType(paramTy), args[ai].span);
								} else {
									dArgs[ai] = wrapNullAssertIfNeeded(dArgs[ai], args[ai].span);
								}
							}
							ai = ai + 1;
						}
					case _:
				}
			}
		}
		var dTypeArgs:Array<TType<DartTyExt>> = [];
		var ti = 0;
		while (ti < typeParams.length) {
			dTypeArgs.push(lowerType(typeParams[ti]));
			ti = ti + 1;
		}
		var mappedName = mapConstructorName(classFullName, ownership);
		if (classFullName == "Array" || classFullName == "List") {
			if (dArgs.length == 0) {
				return CoreAst.mkExpr(EArrayLit([]), dTy, span);
			}
		}
		if (classFullName == "StringBuf" || classFullName == "std.StringBuf") {
			return CoreAst.mkExpr(ECall(TCTNew("StringBuffer", []), dArgs), dTy, span);
		}
		if (classFullName == "haxe.ds.StringMap" || classFullName == "StringMap") {
			var mapTypeArgs = dTypeArgs.length == 1 ? [CoreAst.stringType(), dTypeArgs[0]] : dTypeArgs;
			return CoreAst.mkExpr(ECall(TCTNew("Map", mapTypeArgs), dArgs), dTy, span);
		}
		if (classFullName == "haxe.ds.IntMap" || classFullName == "IntMap") {
			var mapTypeArgs = dTypeArgs.length == 1 ? [CoreAst.int32Type(), dTypeArgs[0]] : dTypeArgs;
			return CoreAst.mkExpr(ECall(TCTNew("Map", mapTypeArgs), dArgs), dTy, span);
		}
		if (classFullName == "haxe.ds.HashMap" || classFullName == "std.HashMap" || classFullName == "HashMap") {
			return CoreAst.mkExpr(ECall(TCTNew("Map", dTypeArgs), dArgs), dTy, span);
		}
		return CoreAst.mkExpr(ECall(TCTNew(mappedName, dTypeArgs), dArgs), dTy, span);
	}

	public static function lowerCall(
		callee:IrExpr,
		args:Array<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		lowerType:Null<IrType>->TType<DartTyExt>,
		ownership:SymbolOwnershipTable,
		?isSealedEnum:String->Bool,
		?view:IrView
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var isVmMove = switch (callee.kind) {
			case ELocal(v): isVmMoveCallName(v.name);
			case ETypeExpr(fullName): isVmMoveCallName(DartLowerType.shortNameOf(fullName));
			case EField(_, fieldName, _): isVmMoveCallName(fieldName);
			case _: false;
		};
		var isVmDropMove = switch (callee.kind) {
			case ELocal(v): isVmOnlyCallName(v.name);
			case ETypeExpr(fullName): isVmOnlyCallName(DartLowerType.shortNameOf(fullName));
			case EField(_, fieldName, _): isVmOnlyCallName(fieldName);
			case _: false;
		};
		if (isVmDropMove) {
			if (isVmMove && args.length > 0) {
				return lowerExpr(args[0]);
			}
			return CoreAst.mkExpr(EBlockExpr([], null), CoreAst.voidType(), span);
		}
		var dTy = lowerType(ty);
		var dArgs = lowerArgList(args, lowerExpr);
		switch (callee.kind) {
			case ETypeExpr("haxe.io.Path.withoutDirectory" | "Path.withoutDirectory") if (dArgs.length == 1):
				var normArg = CoreAst.mkExpr(ECall(TCTMethod(dArgs[0], "replaceAll"), [
					CoreAst.mkExpr(ELit(TLString("\\")), CoreAst.stringType(), span),
					CoreAst.mkExpr(ELit(TLString("/")), CoreAst.stringType(), span)
				]), CoreAst.stringType(), span);
				var parts = CoreAst.mkExpr(ECall(TCTMethod(normArg, "split"), [
					CoreAst.mkExpr(ELit(TLString("/")), CoreAst.stringType(), span)
				]), CoreAst.arrayType(CoreAst.stringType(), true), span);
				return CoreAst.mkExpr(EField(parts, "last"), CoreAst.stringType(), span);
			case _:
		}
		var isTestEquals = switch (callee.kind) {
			case EField(target, "equals", true):
				switch (target.kind) {
					case ETypeExpr("Test" | "std.Test"): true;
					case _: false;
				}
			case _: false;
		};
		var calleeFunc:Null<IrFunc> = null;
		if (view != null) {
			switch (callee.kind) {
				case EField(target, fieldName, isStatic):
					var ownerName:Null<String> = null;
					if (isStatic) {
						switch (target.kind) {
							case ETypeExpr(fullName): ownerName = fullName;
							case _:
						}
					} else {
						var recvTy = target.ty;
						switch (recvTy) {
							case TNull(inner): recvTy = inner;
							case _:
						}
						switch (recvTy) {
							case TClass(fullName, _): ownerName = fullName;
							case _:
						}
					}
					if (ownerName != null) {
						var cls = view.getClass(ownerName);
						if (cls != null) {
							var list = isStatic ? cls.statics : cls.fields;
							for (f in list) {
								if (f.name == fieldName) {
									switch (f.kind) {
										case IFKMethod(fn): calleeFunc = fn;
										case _:
									}
									break;
								}
							}
						}
					}
				case _:
			}
		}
		switch (callee.ty) {
			case TFn(fnArgs, _):
				var ai = 0;
				while (ai < dArgs.length && ai < fnArgs.length) {
					var paramTy = fnArgs[ai].ty;
					if (isFloatIrType(paramTy) && ai < args.length && isIntIrType(args[ai].ty)) {
						dArgs[ai] = switch (dArgs[ai].kind) {
							case ELit(TLInt(raw, _, _)):
								CoreAst.mkExpr(ELit(TLFloat(raw + ".0", 64)), CoreAst.floatType(64, FRValue), args[ai].span);
							case _:
								CoreAst.mkExpr(ECall(TCTMethod(dArgs[ai], "toDouble"), []), CoreAst.floatType(64, FRValue), args[ai].span);
						};
					} else if (!isTestEquals && !isNullableIrType(paramTy) && ai < args.length && isNullableIrType(args[ai].ty)) {
						var defExpr = (calleeFunc != null && ai < calleeFunc.args.length) ? calleeFunc.args[ai].defaultExpr : null;
						if (defExpr != null) {
							dArgs[ai] = CoreAst.mkExpr(EExt(DEIfNull(dArgs[ai], lowerExpr(defExpr))), lowerType(paramTy), args[ai].span);
						} else {
							dArgs[ai] = wrapNullAssertIfNeeded(dArgs[ai], args[ai].span);
						}
					}
					dArgs[ai] = rewriteAnonStructArgExpr(dArgs[ai], lowerType(paramTy), paramTy, lowerType, view);
					ai = ai + 1;
				}
			case _:
		}
		return switch (callee.kind) {
			case EField(target, fieldName, isStatic):
				if (isStatic) {
					var typeName = switch (target.kind) {
						case ETypeExpr(fullName): fullName;
						case _: "";
					};
					lowerStaticCall(typeName, fieldName, dArgs, args, dTy, span, lowerType, ownership, isSealedEnum, view);
				} else {
					var recv = lowerExpr(target);
					var isBuiltinRecv = isArrayIrType(target.ty) || isStringIrType(target.ty) || isStringBufIrType(target.ty) || isHashMapIrType(target.ty);
					var isNullableFnField = !isBuiltinRecv && switch (callee.ty) {
						case TNull(TFn(_, _)): true;
						case _: false;
					};
					if (isNullableFnField) {
						var fieldExpr = CoreAst.mkExpr(EField(recv, fieldName), lowerType(callee.ty), callee.span);
						CoreAst.mkExpr(ECall(TCTClosure(fieldExpr), dArgs), dTy, span);
					} else {
						lowerInstanceCall(target.ty, recv, fieldName, dArgs, dTy, span);
					}
				}
			case ETypeExpr(fullName):
				if (fullName == "std.Process.args" || fullName == "Process.args") {
					CoreAst.mkExpr(ECall(TCTStaticMethod("platform_host", "processArgs"), dArgs), dTy, span);
				} else if (fullName == "std.Env.get" || fullName == "Env.get") {
					CoreAst.mkExpr(ECall(TCTStaticMethod("platform_host", "envGet"), dArgs), dTy, span);
				} else if (fullName == "std.Env.set" || fullName == "Env.set") {
					CoreAst.mkExpr(ECall(TCTStaticMethod("platform_host", "envSet"), dArgs), dTy, span);
				} else if (fullName == "std.Env.remove" || fullName == "Env.remove") {
					CoreAst.mkExpr(ECall(TCTStaticMethod("platform_host", "envRemove"), dArgs), dTy, span);
				} else if (StringTools.startsWith(fullName, "runtime.SortedTable.")) {
					var fn = fullName.substr("runtime.SortedTable.".length);
					CoreAst.mkExpr(ECall(TCTStaticMethod("SortedTable", fn), dArgs), dTy, span);
				} else if (StringTools.startsWith(fullName, "SortedTable.")) {
					var fn = fullName.substr("SortedTable.".length);
					CoreAst.mkExpr(ECall(TCTStaticMethod("SortedTable", fn), dArgs), dTy, span);
				} else if (fullName == "Err" || fullName == "err") {
					CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "BoringErr"), dArgs), dTy, span);
				} else if (fullName == "Ok" || fullName == "ok") {
					CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "BoringOk"), dArgs), dTy, span);
				} else {
					switch (callee.ty) {
						case TFn(fnArgs, _):
							var pTys:Array<IrType> = [for (fa in fnArgs) fa.ty];
							dArgs = rewriteCallArgAnonStructs(dArgs, pTys, lowerType, view);
						case _:
					}
					var resolved = resolveCallSymbol(fullName, ownership);
					CoreAst.mkExpr(ECall(TCTFreeFunc(resolved.name, resolved.module), dArgs), dTy, span);
				}
			case _:
				var loweredCallee = lowerExpr(callee);
				CoreAst.mkExpr(ECall(TCTClosure(loweredCallee), dArgs), dTy, span);
		};
	}

	/**
	 * Unified entry point for lowering any supported BIR expression node.
	 */
	public static function lowerExpr(
		expr:IrExpr,
		callbacks:DartLowerExprCallbacks
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var lExpr = callbacks.lowerExpr;
		var lType = callbacks.lowerType;
		var ownership = callbacks.ownership;
		return switch (expr.kind) {
			case EConst(c):
				lowerConst(c, expr.ty, expr.floatRole, expr.span, lType);
			case ELocal(v):
				lowerIdent(v.name, expr.ty, expr.span, lType);
			case ETypeExpr(fullName):
				if (StringTools.startsWith(fullName, "runtime.SortedTable.")) {
					var fn = fullName.substr("runtime.SortedTable.".length);
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("SortedTable"), CoreAst.namedType("SortedTable", "SortedTable", []), expr.span), fn), lType(expr.ty), expr.span);
				} else if (StringTools.startsWith(fullName, "SortedTable.")) {
					var fn = fullName.substr("SortedTable.".length);
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("SortedTable"), CoreAst.namedType("SortedTable", "SortedTable", []), expr.span), fn), lType(expr.ty), expr.span);
				} else {
					var resolved = resolveTypeSymbol(fullName, ownership);
					CoreAst.mkExpr(EIdent(resolved), lType(expr.ty), expr.span);
				}
			case EUnOp(op, isPostfix, operand):
				lowerUnOp(op, isPostfix, operand, expr.ty, expr.span, lExpr, lType);
			case EBinOp(op, lhs, rhs):
				lowerBinOp(op, lhs, rhs, expr.ty, expr.span, lExpr, lType);
			case ECast(inner, targetTy, castKind):
				lowerCast(inner, targetTy, castKind, expr.span, lExpr, lType);
			case ECall(callee, args):
				lowerCall(callee, args, expr.ty, expr.span, lExpr, lType, ownership, callbacks.isSealedEnum, callbacks.view);
			case ENew(classFullName, typeParams, args):
				lowerNew(classFullName, typeParams, args, expr.ty, expr.span, lExpr, lType, ownership, callbacks.view);
			case EField(target, fieldName, isStatic):
				lowerField(target, fieldName, isStatic, expr.ty, expr.span, lExpr, lType, ownership, callbacks.view);
			case EArray(target, index):
				lowerArray(target, index, expr.ty, expr.span, lExpr, lType);
			case EArrayDecl(elements):
				lowerArrayDecl(elements, expr.ty, expr.span, lExpr, lType);
			case EObjectDecl(_, fields):
				lowerObjectDecl(fields, expr.ty, expr.span, lExpr, lType, callbacks.view);
			case EIf(cond, thenBranch, elseBranch):
				if (elseBranch != null) {
					lowerTernary(cond, thenBranch, elseBranch, expr.ty, expr.span, lExpr, lType);
				} else {
					CoreAst.mkExpr(EBlockExpr([
						SIf(lExpr(cond), [SExpr(lExpr(thenBranch), thenBranch.span)], null, expr.span)
					], CoreAst.mkExpr(ELit(TLNull), lType(expr.ty), expr.span)), lType(expr.ty), expr.span);
				}
			case EMeta(meta, inner):
				if (isVmMoveMeta(meta.name)) {
					lExpr(inner);
				} else if (isVmOnlyMeta(meta.name)) {
					CoreAst.mkExpr(EBlockExpr([], null), CoreAst.voidType(), expr.span);
				} else {
					lExpr(inner);
				}
			case EEnumIndex(inner):
				var cur = inner;
				var constIdx:Null<Int> = null;
				while (cur != null) {
					switch (cur.kind) {
						case EMeta(_, next) | EEnumIndex(next):
							cur = next;
						case EConst(ICInt(v)):
							constIdx = v;
							cur = null;
						case _:
							cur = null;
					}
				}
				if (constIdx != null) {
					CoreAst.mkExpr(ELit(TLInt(Std.string(constIdx), 32, true)), CoreAst.int32Type(), expr.span);
				} else {
					var idxField = "index";
					if (callbacks.view != null && inner.ty != null) {
						var enumFull = switch (inner.ty) {
							case TEnum(fullName, _): fullName;
							case _: null;
						};
						if (enumFull != null) {
							var en = callbacks.view.getEnum(enumFull);
							if (en != null) {
								for (ct in en.ctors) {
									for (arg in ct.args) {
										if (arg.name == "index") {
											idxField = "boringIndex";
											break;
										}
									}
									if (idxField == "boringIndex") {
										break;
									}
								}
							}
						}
					}
					var loweredInner = lExpr(inner);
					switch (loweredInner.ty) {
						case TTyNullable(_):
							CoreAst.mkExpr(EExt(DEConditionalAccess(loweredInner, idxField)), CoreAst.nullableType(CoreAst.int32Type()), expr.span);
						case _:
							CoreAst.mkExpr(EField(loweredInner, idxField), CoreAst.int32Type(), expr.span);
					}
				}
			case EEnumParameter(inner, enumName, ctorName, paramIndex):
				var isRes = enumName == "Result" || enumName == "std.Result" || enumName == "BoringResult" || enumName == "bir.IrTypes.BirResult";
				var argName = (isRes && paramIndex == 0 && ctorName == "Err") ? "err0" : ("arg" + Std.string(paramIndex));
				var needsNonNullAssert = false;
				var needsFieldTypeCast = false;
				if (!isRes && callbacks.view != null && enumName != null && ctorName != null) {
					var en = callbacks.view.getEnum(enumName);
					if (en != null) {
						var rawFieldName:Null<String> = null;
						var targetFieldTy:Null<TType<DartTyExt>> = null;
						for (ct in en.ctors) {
							if (ct.name == ctorName && paramIndex >= 0 && paramIndex < ct.args.length) {
								var rawArgName = ct.args[paramIndex].name;
								targetFieldTy = lType(ct.args[paramIndex].ty);
								if (rawArgName != null && rawArgName.length > 0 && rawArgName.charAt(0) != "_") {
									rawFieldName = rawArgName;
									argName = escapeDartIdent(rawArgName);
								}
								break;
							}
						}
						if (en.ctors.length > 1) {
							var presentCount = 0;
							var distinctTypeKey:Null<String> = null;
							if (rawFieldName != null) {
								for (ct in en.ctors) {
									for (a in ct.args) {
										if (a.name == rawFieldName) {
											presentCount = presentCount + 1;
											var tk = Std.string(lType(a.ty));
											if (distinctTypeKey == null) {
												distinctTypeKey = tk;
											} else if (distinctTypeKey != tk) {
												needsFieldTypeCast = true;
											}
											break;
										}
									}
								}
							} else {
								for (ct in en.ctors) {
									if (paramIndex >= 0 && paramIndex < ct.args.length) {
										presentCount = presentCount + 1;
										var tk = Std.string(lType(ct.args[paramIndex].ty));
										if (distinctTypeKey == null) {
											distinctTypeKey = tk;
										} else if (distinctTypeKey != tk) {
											needsFieldTypeCast = true;
										}
									}
								}
							}
							if (presentCount < en.ctors.length && !isNullableIrType(expr.ty)) {
								needsNonNullAssert = true;
							}
						}
					}
				}
				var exprTy = lType(expr.ty);
				var fieldAccess = CoreAst.mkExpr(EField(lExpr(inner), argName), exprTy, expr.span);
				var unwrapped = needsNonNullAssert
					? CoreAst.mkExpr(EExt(DENullAssert(fieldAccess)), exprTy, expr.span)
					: fieldAccess;
				needsFieldTypeCast
					? CoreAst.mkExpr(ECast(unwrapped, exprTy, TCForceCast), exprTy, expr.span)
					: unwrapped;
			case _:
				throw 'DartLowerExpr: unhandled IrExpr variant: ' + Std.string(expr.kind);
		};
	}

	static function lowerStaticCall(
		typeName:String,
		methodName:String,
		dArgs:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		rawArgs:Array<IrExpr>,
		dTy:TType<DartTyExt>,
		span:IrSpan,
		lowerType:Null<IrType>->TType<DartTyExt>,
		ownership:SymbolOwnershipTable,
		?isSealedEnum:String->Bool,
		?view:IrView
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		if ((typeName == "haxe.io.Path" || typeName == "Path") && methodName == "withoutDirectory" && dArgs.length == 1) {
			var normArg = CoreAst.mkExpr(ECall(TCTMethod(dArgs[0], "replaceAll"), [
				CoreAst.mkExpr(ELit(TLString("\\")), CoreAst.stringType(), span),
				CoreAst.mkExpr(ELit(TLString("/")), CoreAst.stringType(), span)
			]), CoreAst.stringType(), span);
			var parts = CoreAst.mkExpr(ECall(TCTMethod(normArg, "split"), [
				CoreAst.mkExpr(ELit(TLString("/")), CoreAst.stringType(), span)
			]), CoreAst.arrayType(CoreAst.stringType(), true), span);
			return CoreAst.mkExpr(EField(parts, "last"), CoreAst.stringType(), span);
		}
		if ((typeName == "haxe.Log" || typeName == "Log") && methodName == "trace") {
			var printArgs = dArgs.length > 0 ? [dArgs[0]] : dArgs;
			return CoreAst.mkExpr(ECall(TCTFreeFunc("print", null), printArgs), CoreAst.voidType(), span);
		}
		if (view != null && typeName != "" && dArgs.length >= 1 && brbr.targets.dart.passes.DartExtensionPass.isPromotedExtension(view, typeName, methodName)) {
			return CoreAst.mkExpr(ECall(TCTMethod(dArgs[0], methodName), dArgs.slice(1)), dTy, span);
		}
		if ((typeName == "Type" || typeName == "std.Type") && methodName == "enumConstructor" && dArgs.length > 0) {
			return CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringEnumConstructor"), [dArgs[0]]), CoreAst.stringType(), span);
		}
		if ((typeName == "Type" || typeName == "std.Type") && methodName == "allEnums" && dArgs.length > 0) {
			return CoreAst.mkExpr(EField(dArgs[0], "values"), dTy, span);
		}
		if ((typeName == "Type" || typeName == "std.Type") && methodName == "createEnum" && dArgs.length >= 2) {
			var valuesExpr = CoreAst.mkExpr(EField(dArgs[0], "values"), CoreAst.arrayType(dTy, true), span);
			return CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringEnumByName"), [valuesExpr, dArgs[1]]), dTy, span);
		}
		if ((typeName == "Int32Array" || typeName == "std.typed.Int32Array" || typeName == "Float32Array" || typeName == "std.typed.Float32Array") && methodName == "of") {
			var elemTy = (typeName == "Float32Array" || typeName == "std.typed.Float32Array") ? CoreAst.floatType(64, FRAccumulator) : CoreAst.int32Type();
			return CoreAst.mkExpr(EArrayLit(dArgs), CoreAst.arrayType(elemTy, true), span);
		}
		if (typeName == "Result" || typeName == "std.Result") {
			return switch (methodName) {
				case "Ok" | "ok":
					CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "BoringOk"), dArgs), dTy, span);
				case "Err" | "err":
					CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "BoringErr"), dArgs), dTy, span);
				case _:
					CoreAst.mkExpr(ECall(TCTStaticMethod("runtime.BoringResult", methodName), dArgs), dTy, span);
			};
		}
		if (isSealedEnum != null && isSealedEnum(typeName)) {
			if (view != null) {
				var enumDecl = view.getEnum(typeName);
				if (enumDecl != null) {
					for (ct in enumDecl.ctors) {
						if (ct.name == methodName) {
							var pTys:Array<IrType> = [];
							for (ca in ct.args) {
								pTys.push(ca.ty);
							}
							dArgs = rewriteCallArgAnonStructs(dArgs, pTys, lowerType, view);
							break;
						}
					}
				}
			}
			var escapedMethod = escapeDartIdent(methodName);
			var collPrefix = DartImports.qualifyTypeMemberIfColliding(typeName, escapedMethod, view);
			if (collPrefix != null) {
				return CoreAst.mkExpr(ECall(TCTStaticMethod(collPrefix, escapedMethod), dArgs), dTy, span);
			}
			return CoreAst.mkExpr(ECall(TCTNew(escapedMethod, []), dArgs), dTy, span);
		}
		if (typeName == "Math" || typeName == "std.Math") {
			return lowerMathCall(methodName, dArgs, dTy, span);
		}
		if (typeName == "Std" || typeName == "std.Std") {
			return lowerStdCall(methodName, dArgs, rawArgs, dTy, span, lowerType);
		}
		if (typeName == "String") {
			if (methodName == "fromCharCode") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("String", "fromCharCode"), dArgs), CoreAst.stringType(), span);
			}
		}
		if (typeName == "Test" || typeName == "std.Test") {
			if (methodName == "fail") {
				var errObj = CoreAst.mkExpr(ECall(TCTNew("StateError", []), dArgs), dTy, span);
				return CoreAst.mkExpr(EBlockExpr([SThrow(errObj, span)], null), CoreAst.voidType(), span);
			}
		}
		if (typeName == "haxe.io.Bytes" || typeName == "Bytes" || typeName == "std.Bytes") {
			return switch (methodName) {
				case "alloc":
					CoreAst.mkExpr(ECall(TCTNew("Uint8List", []), dArgs), CoreAst.bytesType(), span);
				case "ofString":
					CoreAst.mkExpr(ECall(TCTStaticMethod("_convert.utf8", "encode"), dArgs), CoreAst.bytesType(), span);
				case _:
					CoreAst.mkExpr(ECall(TCTStaticMethod("BytesBuffer", methodName), dArgs), dTy, span);
			};
		}
		if (typeName == "HostIo" || typeName == "std.HostIo" || typeName == "Console" || typeName == "std.Console") {
			return lowerHostIoCall(methodName, dArgs, dTy, span);
		}
		if (typeName == "Process" || typeName == "std.Process") {
			if (methodName == "args") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("platform_host", "processArgs"), dArgs), dTy, span);
			}
		}
		if (typeName == "Env" || typeName == "std.Env") {
			switch (methodName) {
				case "get":
					return CoreAst.mkExpr(ECall(TCTStaticMethod("platform_host", "envGet"), dArgs), dTy, span);
				case "set":
					return CoreAst.mkExpr(ECall(TCTStaticMethod("platform_host", "envSet"), dArgs), dTy, span);
				case "remove":
					return CoreAst.mkExpr(ECall(TCTStaticMethod("platform_host", "envRemove"), dArgs), dTy, span);
				case _:
			}
		}
		if (typeName == "UStringRT" || typeName == "std.UStringRT") {
			var rtFn = switch (methodName) {
				case "count": "uStringCount";
				case "at": "uStringAt";
				case "slice": "uStringSlice";
				case "toCodePoints": "uStringToCodePoints";
				case "fromCodePoint": "uStringFromCodePointUnchecked";
				case "fromCodePoints": "uStringFromCodePoints";
				case _: null;
			};
			if (rtFn != null) {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", rtFn), dArgs), dTy, span);
			}
		}
		if (methodName == "toString") {
			methodName = "toString_";
		}
		var fullName = typeName != "" ? typeName + "." + methodName : methodName;
		var topLevel = ownership.resolveTopLevelFunc(fullName);
		var isClassStatic = false;
		if (view != null && typeName != "") {
			var ownerCls = view.getClass(typeName);
			if (ownerCls != null && ownerCls.classKind != CKTopLevel) {
				isClassStatic = true;
			}
		}
		if (topLevel != null && !isClassStatic) {
			if (view != null && typeName != "") {
				var tlOwner = view.getClass(typeName);
				if (tlOwner != null) {
					for (sf in tlOwner.statics) {
						if (sf.name == methodName) {
							switch (sf.kind) {
								case IFKMethod(f):
									var pTys:Array<IrType> = [for (fa in f.args) fa.ty];
									dArgs = rewriteCallArgAnonStructs(dArgs, pTys, lowerType, view);
								case _:
							}
							break;
						}
					}
				}
			}
			return CoreAst.mkExpr(ECall(TCTFreeFunc(topLevel.fnName, null), dArgs), dTy, span);
		}
		var resolvedOwner = resolveTypeSymbol(typeName, ownership);
		if (view != null && typeName != "" && resolvedOwner != "Int64" && view.getAbstract(typeName) != null) {
			resolvedOwner = resolvedOwner + "_Impl_";
		}
		if (resolvedOwner == "") {
			if (methodName == "mapBuilder") {
				return CoreAst.mkExpr(ECall(TCTStaticMethod("SortedTable", "mapBuilder"), dArgs), dTy, span);
			}
			return CoreAst.mkExpr(ECall(TCTFreeFunc(escapeDartIdent(methodName), null), dArgs), dTy, span);
		}
		var ownerPrefix = DartImports.qualifyTypeMemberIfColliding(typeName, resolvedOwner, view);
		if (ownerPrefix != null) {
			resolvedOwner = ownerPrefix + "." + resolvedOwner;
		}
		if (methodName == "builder" && (resolvedOwner == "SortedMap" || resolvedOwner == "SortedSet")) {
			switch (dTy) {
				case TTyNamed(_, _, typeArgs) if (typeArgs.length > 0):
					var taParts:Array<String> = [];
					for (ta in typeArgs) {
						taParts.push(DartPrinterType.printType(ta));
					}
					return CoreAst.mkExpr(ECall(TCTStaticMethod(resolvedOwner, "builder<" + taParts.join(", ") + ">"), dArgs), dTy, span);
				case _:
			}
		}
		var isBuiltinNewOwner = resolvedOwner == "Set" || resolvedOwner == "Map" || resolvedOwner == "MutMap" || resolvedOwner == "Array" || resolvedOwner == "MutArray" || resolvedOwner == "SortedMap" || resolvedOwner == "SortedSet";
		var escapedMethod = (methodName == "new" && !isBuiltinNewOwner) ? "new_" : escapeDartIdent(methodName);
		if (view != null && typeName != "" && isClassStatic) {
			var ownerCls = view.getClass(typeName);
			if (ownerCls != null) {
				for (sf in ownerCls.statics) {
					if (sf.name == methodName) {
						switch (sf.kind) {
							case IFKMethod(f):
								var pTys:Array<IrType> = [];
								for (fa in f.args) {
									pTys.push(fa.ty);
								}
								dArgs = rewriteCallArgAnonStructs(dArgs, pTys, lowerType, view);
							case _:
						}
						break;
					}
				}
				var inferredTArgs = inferGenericStaticFnCallTypeArgs(ownerCls, methodName, dArgs, dTy, lowerType);
				if (inferredTArgs.length > 0) {
					return CoreAst.mkExpr(
						ECall(TCTStaticMethod(resolvedOwner, escapedMethod + "<" + inferredTArgs.join(", ") + ">"), dArgs),
						dTy,
						span
					);
				}
			}
		}
		return CoreAst.mkExpr(ECall(TCTStaticMethod(resolvedOwner, escapedMethod), dArgs), dTy, span);
	}

	static function lookupObjectTargetFields(
		ty:Null<IrType>,
		view:Null<IrView>
	):Null<Array<{name:String, ty:IrType}>> {
		var curTy:Null<IrType> = ty;
		var guard = 0;
		while (curTy != null && guard < 8) {
			guard = guard + 1;
			switch (curTy) {
				case TNull(inner) | TTypeRef(inner):
					curTy = inner;
				case TTypedef(_, _, _, target):
					curTy = target;
				case TAnon(_, afs):
					return [for (af in afs) {name: af.name, ty: af.ty}];
				case TClass(fn, _) if (view != null):
					var cls = view.getClass(fn);
					if (cls != null) {
						return [for (cf in cls.fields) {name: cf.name, ty: cf.ty}];
					}
					curTy = null;
				case _:
					curTy = null;
			}
		}
		return null;
	}

	static function lookupArrayElemIrType(ty:Null<IrType>):Null<IrType> {
		var curTy:Null<IrType> = ty;
		var guard = 0;
		while (curTy != null && guard < 8) {
			guard = guard + 1;
			switch (curTy) {
				case TNull(inner) | TTypeRef(inner):
					curTy = inner;
				case TTypedef(_, _, _, target):
					curTy = target;
				case TClass("Array", params) if (params.length == 1):
					return params[0];
				case TClass("List", params) if (params.length == 1):
					return params[0];
				case _:
					curTy = null;
			}
		}
		return null;
	}

	static function rewriteAnonStructArgExpr(
		arg:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		expTy:TType<DartTyExt>,
		?expIrTy:IrType,
		?lowerType:Null<IrType>->TType<DartTyExt>,
		?view:Null<IrView>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var isNullable = switch (expTy) {
			case TTyNullable(_): true;
			case _: false;
		};
		var innerTy = switch (expTy) {
			case TTyNullable(t): t;
			case _: expTy;
		};
		var outTy = isNullable ? expTy : innerTy;
		return switch [innerTy, arg.kind] {
			case [TTyNamed(_, expName, _), ERecordLit(rn, rfields)] if ((expName == "EnumRecord" || StringTools.endsWith(expName, ".EnumRecord")) && (rn == null || StringTools.startsWith(rn, "AnonStruct_"))):
				var pairTy:TType<DartTyExt> = TTyArray(TTyNullable(TTyNamed("", "Object", [])), false);
				var entries = [for (f in rfields) CoreAst.mkExpr(
					EArrayLit([
						CoreAst.mkExpr(ELit(TLString(f.name)), TTyScalar(TSString), arg.span),
						f.value
					]),
					pairTy,
					arg.span
				)];
				CoreAst.mkExpr(
					ECall(TCTStaticMethod("EnumRecord", "fromEntries"), [
						CoreAst.mkExpr(EArrayLit(entries), TTyArray(pairTy, false), arg.span)
					]),
					outTy,
					arg.span
				);
			case [TTyNamed(_, expName, _), ERecordLit(rn, rfields)] if (rn != null):
				var targetName = (!StringTools.startsWith(expName, "AnonStruct_") && StringTools.startsWith(rn, "AnonStruct_"))
					? expName
					: rn;
				var changed = targetName != rn;
				var newFields = rfields;
				if (expIrTy != null && lowerType != null && view != null) {
					var targetFields = lookupObjectTargetFields(expIrTy, view);
					if (targetFields != null) {
						var updated:Array<{name:String, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}> = [];
						for (rf in rfields) {
							var rv = rf.value;
							for (tf in targetFields) {
								if (escapeDartIdent(tf.name) == rf.name) {
									var fExpTy = lowerType(tf.ty);
									var nextRv = rewriteAnonStructArgExpr(rv, fExpTy, tf.ty, lowerType, view);
									if (nextRv != rv) {
										changed = true;
										rv = nextRv;
									}
									break;
								}
							}
							updated.push({name: rf.name, value: rv});
						}
						if (changed) {
							newFields = updated;
						}
					}
				}
				changed ? CoreAst.mkExpr(ERecordLit(targetName, newFields), outTy, arg.span) : arg;
			case [TTyArray(elemTy, ro), EArrayLit(elems)]:
				var elemIrTy = lookupArrayElemIrType(expIrTy);
				var newElems:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>> = [];
				var changed = false;
				for (el in elems) {
					var nel = rewriteAnonStructArgExpr(el, elemTy, elemIrTy, lowerType, view);
					if (nel != el) {
						changed = true;
					}
					newElems.push(nel);
				}
				changed ? CoreAst.mkExpr(EArrayLit(newElems), TTyArray(elemTy, ro), arg.span) : arg;
			case _:
				arg;
		};
	}

	static function rewriteCallArgAnonStructs(
		dArgs:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		paramTypes:Array<IrType>,
		lowerType:Null<IrType>->TType<DartTyExt>,
		?view:Null<IrView>
	):Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>> {
		var n = dArgs.length < paramTypes.length ? dArgs.length : paramTypes.length;
		if (n == 0) {
			return dArgs;
		}
		var out = dArgs.copy();
		var i = 0;
		while (i < n) {
			var pTy = lowerType(paramTypes[i]);
			if (pTy != null) {
				out[i] = rewriteAnonStructArgExpr(out[i], pTy, paramTypes[i], lowerType, view);
			}
			i = i + 1;
		}
		return out;
	}

	static function inferGenericStaticFnCallTypeArgs(
		ownerCls:bir.IrAst.IrClassDecl,
		methodName:String,
		dArgs:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		dTy:TType<DartTyExt>,
		lowerType:IrType->TType<DartTyExt>
	):Array<String> {
		var func:Null<bir.IrAst.IrFunc> = null;
		for (sf in ownerCls.statics) {
			if (sf.name == methodName) {
				switch (sf.kind) {
					case IFKMethod(f):
						func = f;
					case _:
				}
				break;
			}
		}
		if (func == null) {
			return [];
		}
		var tpNames:Array<String> = [];
		function collectTps(ty:Null<IrType>):Void {
			if (ty == null) return;
			switch (ty) {
				case TParam(info):
					if (tpNames.indexOf(info.name) < 0) tpNames.push(info.name);
				case TNull(inner) | TTypeRef(inner):
					collectTps(inner);
				case TClass(_, params) | TInterface(_, params) | TEnum(_, params):
					for (p in params) collectTps(p);
				case TFn(params, ret):
					for (p in params) collectTps(p.ty);
					collectTps(ret);
				case TAbstract(_, params, underlying):
					for (p in params) collectTps(p);
					collectTps(underlying);
				case TTypedef(_, _, params, target):
					for (p in params) collectTps(p);
					collectTps(target);
				case TAnon(_, fields):
					for (f in fields) collectTps(f.ty);
				case _:
			}
		}
		var hasFnArgWithTp = false;
		for (a in func.args) {
			switch (a.ty) {
				case TFn(_, _):
					var before = tpNames.length;
					collectTps(a.ty);
					if (tpNames.length > before || tpNames.length > 0) {
						hasFnArgWithTp = true;
					}
				case _:
					collectTps(a.ty);
			}
		}
		collectTps(func.retTy);
		if (tpNames.length == 0 || !hasFnArgWithTp) {
			return [];
		}
		var bindings = new Map<String, TType<DartTyExt>>();
		function isConcreteType(t:TType<DartTyExt>):Bool {
			return switch (t) {
				case TTyParam(_): false;
				case TTyNamed(_, n, _) if (n == "Object" || n == "dynamic" || n == "Dynamic"): false;
				case TTyNullable(inner):
					switch (inner) {
						case TTyNamed(_, n, _) if (n == "Object"): false;
						case _: true;
					}
				case _: true;
			};
		}
		function unify(pat:TType<DartTyExt>, act:TType<DartTyExt>):Void {
			switch ([pat, act]) {
				case [TTyParam(name), _]:
					if (tpNames.indexOf(name) >= 0 && !bindings.exists(name) && isConcreteType(act)) {
						bindings.set(name, act);
					}
				case [TTyNullable(p), TTyNullable(a)]:
					unify(p, a);
				case [TTyArray(pe, _), TTyArray(ae, _)]:
					unify(pe, ae);
				case [TTyNamed(pn, _, pas), TTyNamed(an, _, aas)] if (pn == an && pas.length == aas.length):
					for (i in 0...pas.length) unify(pas[i], aas[i]);
				case [TTyFn(pps, pr), TTyFn(aps, ar)] if (pps.length == aps.length):
					for (i in 0...pps.length) unify(pps[i].ty, aps[i].ty);
					unify(pr, ar);
				case [TTyResult(po, pe), TTyResult(ao, ae)]:
					unify(po, ao);
					unify(pe, ae);
				case [TTyTuple(ps), TTyTuple(as)] if (ps.length == as.length):
					for (i in 0...ps.length) unify(ps[i], as[i]);
				case _:
			}
		}
		var argc = func.args.length < dArgs.length ? func.args.length : dArgs.length;
		for (i in 0...argc) {
			unify(lowerType(func.args[i].ty), dArgs[i].ty);
		}
		unify(lowerType(func.retTy), dTy);
		var out:Array<String> = [];
		for (tp in tpNames) {
			var b = bindings.get(tp);
			if (b == null) return [];
			out.push(DartPrinterType.printType(b));
		}
		return out;
	}

	static function lowerInstanceCall(
		recvTy:IrType,
		recv:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		methodName:String,
		dArgs:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		dTy:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		if (isNullableIrType(recvTy)) {
			recv = wrapNullAssertIfNeeded(recv, recv.span);
		}
		if (isArrayIrType(recvTy)) {
			return switch (methodName) {
				case "push":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "add"), dArgs), dTy, span);
				case "unshift":
					if (dArgs.length > 0) {
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
						CoreAst.mkExpr(ECall(TCTMethod(recv, "insert"), [zero, dArgs[0]]), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "unshift"), dArgs), dTy, span);
					}
				case "pop":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "removeLast"), dArgs), dTy, span);
				case "shift":
					CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "listShift"), [recv]), dTy, span);
				case "slice":
					if (dArgs.length >= 2) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "listSlice"), [recv, dArgs[0], dArgs[1]]), dTy, span);
					} else if (dArgs.length == 1) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "listSlice"), [recv, dArgs[0]]), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTStaticMethod("List", "of"), [recv]), dTy, span);
					}
				case "copy":
					CoreAst.mkExpr(ECall(TCTStaticMethod("List", "of"), [recv]), dTy, span);
				case "filter":
					var whereCall = CoreAst.mkExpr(ECall(TCTMethod(recv, "where"), dArgs), dTy, span);
					CoreAst.mkExpr(ECall(TCTMethod(whereCall, "toList"), []), dTy, span);
				case "map":
					var mapCall = CoreAst.mkExpr(ECall(TCTMethod(recv, "map"), dArgs), dTy, span);
					CoreAst.mkExpr(ECall(TCTMethod(mapCall, "toList"), []), dTy, span);
				case "reverse":
					CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "listReverse"), [recv]), dTy, span);
				case "concat":
					if (dArgs.length > 0) {
						CoreAst.mkExpr(EBinary(TBAdd, recv, dArgs[0]), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "concat"), dArgs), dTy, span);
					}
				case "splice":
					if (dArgs.length >= 2) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringSplice"), [recv, dArgs[0], dArgs[1]]), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "splice"), dArgs), dTy, span);
					}
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, escapeDartIdent(methodName)), dArgs), dTy, span);
			};
		}
		if (isStringIrType(recvTy)) {
			return switch (methodName) {
				case "charCodeAt":
					if (dArgs.length > 0) {
						switch (dTy) {
							case TTyNullable(_):
								CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringCharCodeAt"), [recv, dArgs[0]]), dTy, span);
							case _:
								CoreAst.mkExpr(ECall(TCTMethod(recv, "codeUnitAt"), [dArgs[0]]), CoreAst.int32Type(), span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "codeUnitAt"), dArgs), CoreAst.int32Type(), span);
					}
				case "charAt":
					if (dArgs.length > 0) {
						var sName = freshTmp("_str");
						var iName = freshTmp("_idx");
						var sRef = CoreAst.mkExpr(EIdent(sName), CoreAst.stringType(), span);
						var iRef = CoreAst.mkExpr(EIdent(iName), CoreAst.int32Type(), span);
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
						var sLen = CoreAst.mkExpr(EField(sRef, "length"), CoreAst.int32Type(), span);
						var ltZero = CoreAst.mkExpr(EBinary(TBLt, iRef, zero), CoreAst.boolType(), span);
						var geLen = CoreAst.mkExpr(EBinary(TBGtEq, iRef, sLen), CoreAst.boolType(), span);
						var oob = CoreAst.mkExpr(EBinary(TBBoolOr, ltZero, geLen), CoreAst.boolType(), span);
						var emptyStr = CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), span);
						var charAccess = CoreAst.mkExpr(EIndex(sRef, iRef), CoreAst.stringType(), span);
						var condExpr = CoreAst.mkExpr(ECond(oob, emptyStr, charAccess), dTy, span);
						CoreAst.mkExpr(EBlockExpr([
							SLocal(sName, CoreAst.stringType(), TMFinal, recv, span),
							SLocal(iName, CoreAst.int32Type(), TMFinal, dArgs[0], span)
						], condExpr), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "charAt"), dArgs), dTy, span);
					}
				case "substring":
					if (dArgs.length >= 2) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "stringSubstring"), [recv, dArgs[0], dArgs[1]]), dTy, span);
					} else if (dArgs.length == 1) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "stringSubstring"), [recv, dArgs[0]]), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "substring"), dArgs), dTy, span);
					}
				case "substr":
					if (dArgs.length >= 2) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "stringSubstr"), [recv, dArgs[0], dArgs[1]]), dTy, span);
					} else if (dArgs.length == 1) {
						CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "stringSubstr"), [recv, dArgs[0]]), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "substring"), dArgs), dTy, span);
					}
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, escapeDartIdent(methodName)), dArgs), dTy, span);
			};
		}
		if (methodName == "hashCode" && dArgs.length == 0) {
			return CoreAst.mkExpr(ECall(TCTMethod(recv, "hashCode_"), dArgs), dTy, span);
		}
		if ((methodName == "add" || methodName == "push") && dArgs.length == 1) {
			var elemTyName:Null<String> = switch (recv.ty) {
				case TTyArray(TTyNamed(_, n, _), _): n;
				case TTyNullable(TTyArray(TTyNamed(_, n, _), _)): n;
				case _: null;
			};
			if (elemTyName != null && !StringTools.startsWith(elemTyName, "AnonStruct_")) {
				switch (dArgs[0].kind) {
					case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
						dArgs[0] = CoreAst.mkExpr(ERecordLit(elemTyName, rfields), dArgs[0].ty, dArgs[0].span);
					case _:
				}
			}
		}
		if (isStringBufIrType(recvTy)) {
			return switch (methodName) {
				case "add":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "write"), dArgs), dTy, span);
				case "addSub":
					var subExpr = if (dArgs.length >= 3) {
						var isPure = switch (dArgs[1].kind) { case ELit(_) | EIdent(_): true; case _: false; };
						if (isPure) {
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, dArgs[1], dArgs[2]), dArgs[1].ty, span);
							CoreAst.mkExpr(ECall(TCTMethod(dArgs[0], "substring"), [dArgs[1], endExpr]), dArgs[0].ty, span);
						} else {
							var offName = freshTmp("_off");
							var offRef = CoreAst.mkExpr(EIdent(offName), dArgs[1].ty, span);
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, offRef, dArgs[2]), dArgs[1].ty, span);
							var subCall = CoreAst.mkExpr(ECall(TCTMethod(dArgs[0], "substring"), [offRef, endExpr]), dArgs[0].ty, span);
							CoreAst.mkExpr(EBlockExpr([SLocal(offName, dArgs[1].ty, TMFinal, dArgs[1], span)], subCall), dArgs[0].ty, span);
						}
					} else if (dArgs.length == 2) {
						CoreAst.mkExpr(ECall(TCTMethod(dArgs[0], "substring"), [dArgs[1]]), dArgs[0].ty, span);
					} else if (dArgs.length == 1) {
						dArgs[0];
					} else {
						CoreAst.mkExpr(ELit(TLString("")), TTyScalar(TSString), span);
					};
					CoreAst.mkExpr(ECall(TCTMethod(recv, "write"), [subExpr]), dTy, span);
				case "addChar":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "writeCharCode"), dArgs), dTy, span);
				case "get_length":
					CoreAst.mkExpr(EField(recv, "length"), dTy, span);
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, escapeDartIdent(methodName)), dArgs), dTy, span);
			};
		}
		var isMapRecv = isHashMapIrType(recvTy) || switch (recv.ty) {
			case TTyNamed(_, "Map", _): true;
			case TTyNullable(TTyNamed(_, "Map", _)): true;
			case _: false;
		};
		if (isMapRecv) {
			return switch (methodName) {
				case "get":
					if (dArgs.length > 0) {
						var idxExpr = CoreAst.mkExpr(EIndex(recv, dArgs[0]), dTy, span);
						var optValTy:Null<TType<DartTyExt>> = switch (dTy) {
							case TTyNamed(_, "Option", [vt]): vt;
							case TTyNullable(TTyNamed(_, "Option", [vt])): vt;
							case _: null;
						};
						if (optValTy != null) {
							var tmpName = freshTmp("_mv");
							var tmpRef = CoreAst.mkExpr(EIdent(tmpName), TTyNullable(optValTy), span);
							var nonNull = CoreAst.mkExpr(EBinary(TBNotEq, tmpRef, CoreAst.mkExpr(ELit(TLNull), TTyNullable(optValTy), span)), CoreAst.boolType(), span);
							var someCall = CoreAst.mkExpr(ECall(TCTNew("Some", [optValTy]), [tmpRef]), dTy, span);
							var noneCall = CoreAst.mkExpr(ECall(TCTNew("None", [optValTy]), []), dTy, span);
							CoreAst.mkExpr(EBlockExpr([
								SLocal(tmpName, TTyNullable(optValTy), TMFinal, idxExpr, span),
								SIf(nonNull, [SReturn(someCall, span)], null, span)
							], noneCall), dTy, span);
						} else {
							idxExpr;
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "get"), dArgs), dTy, span);
					}
				case "set":
					if (dArgs.length >= 2) {
						var slot = CoreAst.mkExpr(EIndex(recv, dArgs[0]), dTy, span);
						CoreAst.mkExpr(EBlockExpr([SAssign(slot, null, dArgs[1], span)], null), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "set"), dArgs), dTy, span);
					}
				case "exists":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "containsKey"), dArgs), CoreAst.boolType(), span);
				case "remove":
					if (dArgs.length > 0) {
						var mName = freshTmp("_map");
						var kName = freshTmp("_key");
						var mRef = CoreAst.mkExpr(EIdent(mName), recv.ty, span);
						var kRef = CoreAst.mkExpr(EIdent(kName), dArgs[0].ty, span);
						var hasKey = CoreAst.mkExpr(ECall(TCTMethod(mRef, "containsKey"), [kRef]), CoreAst.boolType(), span);
						var remCall = CoreAst.mkExpr(ECall(TCTMethod(mRef, "remove"), [kRef]), dArgs[0].ty, span);
						var foundName = freshTmp("_existed");
						var foundRef = CoreAst.mkExpr(EIdent(foundName), CoreAst.boolType(), span);
						CoreAst.mkExpr(EBlockExpr([
							SLocal(mName, recv.ty, TMFinal, recv, span),
							SLocal(kName, dArgs[0].ty, TMFinal, dArgs[0], span),
							SLocal(foundName, CoreAst.boolType(), TMFinal, hasKey, span),
							SIf(foundRef, [SExpr(remCall, span)], null, span)
						], foundRef), CoreAst.boolType(), span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "remove"), dArgs), CoreAst.boolType(), span);
					}
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, escapeDartIdent(methodName)), dArgs), dTy, span);
			};
		}
		if (isBytesIrType(recvTy)) {
			return switch (methodName) {
				case "get":
					if (dArgs.length > 0) {
						CoreAst.mkExpr(EIndex(recv, dArgs[0]), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "get"), dArgs), dTy, span);
					}
				case "set":
					if (dArgs.length >= 2) {
						var slot = CoreAst.mkExpr(EIndex(recv, dArgs[0]), CoreAst.int32Type(), span);
						CoreAst.mkExpr(EBlockExpr([SAssign(slot, null, dArgs[1], span)], null), dTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "set_"), dArgs), dTy, span);
					}
				case "getString":
					if (dArgs.length >= 2) {
						var isPure = switch (dArgs[0].kind) { case ELit(_) | EIdent(_): true; case _: false; };
						if (isPure) {
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, dArgs[0], dArgs[1]), CoreAst.int32Type(), span);
							var slice = CoreAst.mkExpr(ECall(TCTMethod(recv, "sublist"), [dArgs[0], endExpr]), CoreAst.bytesType(), span);
							CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringUtf8Decode"), [slice]), CoreAst.stringType(), span);
						} else {
							var offName = freshTmp("_off");
							var offRef = CoreAst.mkExpr(EIdent(offName), CoreAst.int32Type(), span);
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, offRef, dArgs[1]), CoreAst.int32Type(), span);
							var slice = CoreAst.mkExpr(ECall(TCTMethod(recv, "sublist"), [offRef, endExpr]), CoreAst.bytesType(), span);
							var dec = CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringUtf8Decode"), [slice]), CoreAst.stringType(), span);
							CoreAst.mkExpr(EBlockExpr([SLocal(offName, CoreAst.int32Type(), TMFinal, dArgs[0], span)], dec), CoreAst.stringType(), span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "getString"), dArgs), dTy, span);
					}
				case "sub":
					if (dArgs.length >= 2) {
						var isPure = switch (dArgs[0].kind) { case ELit(_) | EIdent(_): true; case _: false; };
						if (isPure) {
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, dArgs[0], dArgs[1]), CoreAst.int32Type(), span);
							CoreAst.mkExpr(ECall(TCTMethod(recv, "sublist"), [dArgs[0], endExpr]), dTy, span);
						} else {
							var offName = freshTmp("_off");
							var offRef = CoreAst.mkExpr(EIdent(offName), CoreAst.int32Type(), span);
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, offRef, dArgs[1]), CoreAst.int32Type(), span);
							var subCall = CoreAst.mkExpr(ECall(TCTMethod(recv, "sublist"), [offRef, endExpr]), dTy, span);
							CoreAst.mkExpr(EBlockExpr([SLocal(offName, CoreAst.int32Type(), TMFinal, dArgs[0], span)], subCall), dTy, span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "sublist"), dArgs), dTy, span);
					}
				case "blit":
					if (dArgs.length >= 4) {
						var isPure = switch (dArgs[0].kind) { case ELit(_) | EIdent(_): true; case _: false; };
						if (isPure) {
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, dArgs[0], dArgs[3]), CoreAst.int32Type(), span);
							CoreAst.mkExpr(ECall(TCTMethod(recv, "setRange"), [dArgs[0], endExpr, dArgs[1], dArgs[2]]), dTy, span);
						} else {
							var offName = freshTmp("_off");
							var offRef = CoreAst.mkExpr(EIdent(offName), CoreAst.int32Type(), span);
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, offRef, dArgs[3]), CoreAst.int32Type(), span);
							var blitCall = CoreAst.mkExpr(ECall(TCTMethod(recv, "setRange"), [offRef, endExpr, dArgs[1], dArgs[2]]), dTy, span);
							CoreAst.mkExpr(EBlockExpr([SLocal(offName, CoreAst.int32Type(), TMFinal, dArgs[0], span)], blitCall), dTy, span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "setRange"), dArgs), dTy, span);
					}
				case "fill":
					if (dArgs.length >= 3) {
						var isPure = switch (dArgs[0].kind) { case ELit(_) | EIdent(_): true; case _: false; };
						if (isPure) {
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, dArgs[0], dArgs[1]), CoreAst.int32Type(), span);
							CoreAst.mkExpr(ECall(TCTMethod(recv, "fillRange"), [dArgs[0], endExpr, dArgs[2]]), dTy, span);
						} else {
							var offName = freshTmp("_off");
							var offRef = CoreAst.mkExpr(EIdent(offName), CoreAst.int32Type(), span);
							var endExpr = CoreAst.mkExpr(EBinary(TBAdd, offRef, dArgs[1]), CoreAst.int32Type(), span);
							var fillCall = CoreAst.mkExpr(ECall(TCTMethod(recv, "fillRange"), [offRef, endExpr, dArgs[2]]), dTy, span);
							CoreAst.mkExpr(EBlockExpr([SLocal(offName, CoreAst.int32Type(), TMFinal, dArgs[0], span)], fillCall), dTy, span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "fillRange"), dArgs), dTy, span);
					}
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, escapeDartIdent(methodName)), dArgs), dTy, span);
			};
		}
		return CoreAst.mkExpr(ECall(TCTMethod(recv, escapeDartIdent(methodName)), dArgs), dTy, span);
	}

	static function lowerMathField(
		fieldName:String,
		dTy:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var mapped = switch (fieldName) {
			case "PI": "pi";
			case "POSITIVE_INFINITY": "infinity";
			case "NEGATIVE_INFINITY": "negativeInfinity";
			case "NaN": "nan";
			case _: fieldName;
		};
		return if (mapped == "pi") {
			lowerPrefixedRef("math", mapped, dTy, span);
		} else {
			lowerPrefixedRef("double", mapped, dTy, span);
		};
	}

	static function lowerMathCall(
		methodName:String,
		dArgs:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		dTy:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (methodName) {
			case "abs" | "floor" | "ceil" | "round":
				if (dArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTMethod(dArgs[0], methodName), []), dTy, span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("math", methodName), dArgs), dTy, span);
				}
			case "isNaN":
				if (dArgs.length > 0) {
					CoreAst.mkExpr(EField(dArgs[0], "isNaN"), CoreAst.boolType(), span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("math", methodName), dArgs), CoreAst.boolType(), span);
				}
			case "isFinite":
				if (dArgs.length > 0) {
					CoreAst.mkExpr(EField(dArgs[0], "isFinite"), CoreAst.boolType(), span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("math", methodName), dArgs), CoreAst.boolType(), span);
				}
			case "random":
				var rng = CoreAst.mkExpr(ECall(TCTNew("math.Random", []), []), dTy, span);
				CoreAst.mkExpr(ECall(TCTMethod(rng, "nextDouble"), []), CoreAst.floatType(64, FRValue), span);
			case "pow":
				var powCall = CoreAst.mkExpr(ECall(TCTStaticMethod("math", "pow"), dArgs), dTy, span);
				CoreAst.mkExpr(ECall(TCTMethod(powCall, "toDouble"), []), CoreAst.floatType(64, FRValue), span);
			case _:
				CoreAst.mkExpr(ECall(TCTStaticMethod("math", methodName), dArgs), dTy, span);
		};
	}

	static function lowerStdCall(
		methodName:String,
		dArgs:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		rawArgs:Array<IrExpr>,
		dTy:TType<DartTyExt>,
		span:IrSpan,
		lowerType:Null<IrType>->TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (methodName) {
			case "string":
				if (dArgs.length > 0) {
					toStringCall(dArgs[0], span);
				} else {
					CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), span);
				}
			case "int":
				if (dArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTMethod(dArgs[0], "toInt"), []), dTy, span);
				} else {
					CoreAst.mkExpr(ELit(TLInt("0", 32, true)), dTy, span);
				}
			case "parseInt":
				CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringParseInt"), dArgs), dTy, span);
			case "parseFloat":
				CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringParseFloat"), dArgs), dTy, span);
			case "isOfType":
				if (dArgs.length >= 2) {
					var targetTy = rawArgs.length >= 2 ? lowerType(rawArgs[1].ty) : dTy;
					var dynTy:TType<DartTyExt> = TTyNamed("", "dynamic", []);
					var dynArg = CoreAst.mkExpr(ECast(dArgs[0], dynTy, TCDowncast), dynTy, span);
					lowerIsCheck(dynArg, targetTy, false, span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("Std", methodName), dArgs), CoreAst.boolType(), span);
				}
			case "downcast":
				if (dArgs.length >= 1) {
					CoreAst.mkExpr(ECast(dArgs[0], dTy, TCDowncast), dTy, span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("Std", methodName), dArgs), dTy, span);
				}
			case _:
				CoreAst.mkExpr(ECall(TCTStaticMethod("Std", methodName), dArgs), dTy, span);
		};
	}

	static function lowerHostIoCall(
		methodName:String,
		dArgs:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		dTy:TType<DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (methodName) {
			case "log" | "print" | "println":
				CoreAst.mkExpr(ECall(TCTFreeFunc("print", null), dArgs), CoreAst.voidType(), span);
			case "readLine":
				CoreAst.mkExpr(ECall(TCTStaticMethod("io.stdin", "readLineSync"), dArgs), dTy, span);
			case "writeBytes":
				CoreAst.mkExpr(ECall(TCTStaticMethod("io.stdout", "add"), dArgs), CoreAst.voidType(), span);
			case _:
				CoreAst.mkExpr(ECall(TCTStaticMethod("HostIo", methodName), dArgs), dTy, span);
		};
	}

	static function resolveTypeSymbol(fullName:String, ownership:SymbolOwnershipTable):String {
		if (fullName == null || fullName == "") {
			return "";
		}
		var entry = ownership.lookup(fullName);
		if (entry != null) {
			return switch (entry.owner) {
				case SOExtern(_, targetSymbol): targetSymbol;
				case SORuntimeBuiltin(_) | SOStdGuaranteed(_) | SOTestResident(_) | SOUserModule(_) | SOTopLevelFunc(_, _):
					entry.shortName;
			};
		}
		return SymbolOwnershipTable.shortNameOf(fullName);
	}

	static function resolveCallSymbol(
		fullName:String,
		ownership:SymbolOwnershipTable
	):{name:String, module:Null<String>} {
		var topLevel = ownership.resolveTopLevelFunc(fullName);
		if (topLevel != null) {
			return {name: escapeDartIdent(topLevel.fnName), module: null};
		}
		var entry = ownership.lookup(fullName);
		if (entry != null) {
			return switch (entry.owner) {
				case SOExtern(_, targetSymbol):
					{name: escapeDartIdent(targetSymbol), module: null};
				case SOUserModule(_) | SORuntimeBuiltin(_) | SOStdGuaranteed(_) | SOTestResident(_):
					{name: escapeDartIdent(entry.shortName), module: null};
				case SOTopLevelFunc(_, fnName):
					{name: escapeDartIdent(fnName), module: null};
			};
		}
		return {name: escapeDartIdent(SymbolOwnershipTable.shortNameOf(fullName)), module: null};
	}

	static function mapConstructorName(classFullName:String, ownership:SymbolOwnershipTable):String {
		return switch (classFullName) {
			case "Array" | "List": "List";
			case "StringBuf" | "std.StringBuf": "StringBuffer";
			case "haxe.ds.HashMap" | "HashMap" | "haxe.ds.StringMap" | "StringMap" | "haxe.ds.IntMap" | "IntMap": "Map";
			case "haxe.io.Bytes" | "Bytes" | "std.Bytes": "Uint8List";
			case _: resolveTypeSymbol(classFullName, ownership);
		};
	}

	static function toStringCall(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		span:IrSpan
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.ty) {
			case TTyFloat(_, _) | TTyNullable(TTyFloat(_, _)):
				CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "formatFloat"), [expr]), CoreAst.stringType(), span);
			case _:
				CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "boringStdString"), [expr]), CoreAst.stringType(), span);
		};
	}

	static function lowerArgList(
		args:Array<IrExpr>,
		lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>
	):Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>> {
		var out:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			out.push(lowerExpr(args[i]));
			i = i + 1;
		}
		return out;
	}

	public static function escapeDartIdent(name:String):String {
		if (name == null || name == "") {
			return "_";
		}
		return switch (name) {
			case "abstract" | "as" | "assert" | "async" | "await" | "base" | "bool" | "const" | "covariant" | "deferred"
				| "extension" | "external" | "factory" | "final" | "finally" | "hide" | "is" | "late" | "library"
				| "mixin" | "on" | "operator" | "part" | "required" | "rethrow" | "sealed" | "set" | "show"
				| "sync" | "this" | "typedef" | "when" | "with" | "yield":
				name + "_";
			case _:
				name;
		};
	}

	public static function mapBinOp(op:IrBinOp):Null<TBinOp> {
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

	public static function mapUnOp(op:IrUnOp):Null<TUnOp> {
		return switch (op) {
			case UONeg: TUNeg;
			case UONot: TUNot;
			case UONegBits: TUBitNot;
			case UOIncrement | UODecrement | UOSpread: null;
		};
	}

	public static function intSpecForType(ty:Null<IrType>):{bits:Int, isSigned:Bool} {
		if (ty == null) {
			return {bits: 32, isSigned: true};
		}
		return switch (ty) {
			case TInt(width):
				{bits: width > 0 ? width : 32, isSigned: true};
			case TNull(inner):
				intSpecForType(inner);
			case TTypeRef(target):
				intSpecForType(target);
			case TAbstract(fullName, _, underlying):
				switch (fullName) {
					case "haxe.Int64" | "Int64": {bits: 64, isSigned: true};
					case "UInt64" | "std.UInt64": {bits: 64, isSigned: false};
					case "UInt" | "StdTypes.UInt" | "UInt32": {bits: 32, isSigned: false};
					case "UInt16": {bits: 16, isSigned: false};
					case "UInt8" | "Byte": {bits: 8, isSigned: false};
					case "Int16": {bits: 16, isSigned: true};
					case "Int8": {bits: 8, isSigned: true};
					case _: intSpecForType(underlying);
				}
			case _:
				{bits: 32, isSigned: true};
		};
	}

	public static function floatBitsForType(ty:Null<IrType>, role:FloatRole):Int {
		if (ty != null) {
			switch (ty) {
				case TAbstract(fullName, _, _):
					if (fullName == "Single" || fullName == "Float32" || fullName == "std.Float32") {
						return 32;
					}
				case _:
			}
		}
		return switch (role) {
			case FRBits | FRWire: 32;
			case _: 64;
		};
	}

	static function isStringIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TString: true;
			case TClass("String", _): true;
			case TNull(inner): isStringIrType(inner);
			case TTypeRef(target): isStringIrType(target);
			case _: false;
		};
	}

	static function isIntIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TInt(_): true;
			case TAbstract(fullName, _, underlying):
				switch (fullName) {
					case "Int" | "haxe.Int64" | "Int64" | "UInt" | "StdTypes.UInt" | "UInt64" | "UInt32" | "UInt16" | "UInt8" | "Int16" | "Int8" | "Byte":
						true;
					case _:
						isIntIrType(underlying);
				}
			case TNull(inner): isIntIrType(inner);
			case TTypeRef(target): isIntIrType(target);
			case _: false;
		};
	}

	static function isFloatIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TFloat(_): true;
			case TAbstract("Single" | "Float32" | "std.Float32" | "Float" | "Float64", _, _): true;
			case TNull(inner): isFloatIrType(inner);
			case TTypeRef(target): isFloatIrType(target);
			case _: false;
		};
	}

	static function isNullableIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TNull(_): true;
			case TTypeRef(target): isNullableIrType(target);
			case _: false;
		};
	}

	static function isArrayIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass("Array", _) | TClass("std.Array", _) | TClass("List", _)
				| TClass("ReadOnlyArray", _) | TClass("std.ReadOnlyArray", _) | TClass("haxe.ds.ReadOnlyArray", _):
				true;
			case TAbstract("ReadOnlyArray" | "std.ReadOnlyArray" | "haxe.ds.ReadOnlyArray", _, _):
				true;
			case TAbstract(_, _, underlying):
				isArrayIrType(underlying);
			case TNull(inner): isArrayIrType(inner);
			case TTypeRef(target): isArrayIrType(target);
			case _: false;
		};
	}

	static function isStringBufIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass("StringBuf", _) | TClass("std.StringBuf", _): true;
			case TNull(inner): isStringBufIrType(inner);
			case TTypeRef(target): isStringBufIrType(target);
			case _: false;
		};
	}

	static function isHashMapIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass("haxe.ds.HashMap", _)
				| TClass("std.HashMap", _)
				| TClass("HashMap", _)
				| TClass("haxe.ds.StringMap", _)
				| TClass("std.StringMap", _)
				| TClass("StringMap", _)
				| TClass("haxe.ds.IntMap", _)
				| TClass("std.IntMap", _)
				| TClass("IntMap", _)
				| TClass("haxe.ds.ObjectMap", _)
				| TClass("std.ObjectMap", _)
				| TClass("ObjectMap", _)
				| TClass("haxe.ds.IMap", _)
				| TClass("std.IMap", _)
				| TClass("IMap", _)
				| TClass("std.Map", _)
				| TClass("Map", _)
				| TAbstract("haxe.ds.Map", _)
				| TAbstract("std.Map", _)
				| TAbstract("Map", _)
				| TAbstract("haxe.ds.StringMap", _)
				| TAbstract("haxe.ds.IntMap", _):
				true;
			case TNull(inner): isHashMapIrType(inner);
			case TTypeRef(target): isHashMapIrType(target);
			case _: false;
		};
	}

	static function isBytesIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass("haxe.io.Bytes", _) | TClass("Bytes", _) | TClass("std.Bytes", _):
				true;
			case TNull(inner): isBytesIrType(inner);
			case TTypeRef(target): isBytesIrType(target);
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

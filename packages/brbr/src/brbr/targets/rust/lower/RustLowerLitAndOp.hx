package brbr.targets.rust.lower;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrSpan;
import bir.IrAst.IrUnOp;
import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import brbr.passes.IntLitNormPass;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

class RustLowerLitAndOp {
	public static function lowerConst(
		c:IrConst,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:Null<IrType>->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rTy = lowerType(ty);
		return switch (c) {
			case ICInt(value):
				lowerIntConst(value, ty, span, lowerType);
			case ICFloat(raw):
				lowerFloatConst(raw, ty, floatRole, span, lowerType);
			case ICString(value):
				var expr = CoreAst.mkExpr(ELit(TLString(value)), rTy, span);
				maybeWrapSome(expr, ty, rTy, span);
			case ICBool(value):
				var expr = CoreAst.mkExpr(ELit(TLBool(value)), rTy, span);
				maybeWrapSome(expr, ty, rTy, span);
			case ICNull:
				if (isNullableIrType(ty)) {
					CoreAst.mkExpr(EIdent("None"), rTy, span);
				} else {
					CoreAst.mkExpr(ELit(TLNull), rTy, span);
				}
			case ICThis:
				CoreAst.mkExpr(EIdent("self"), rTy, span);
			case ICSuper:
				CoreAst.mkExpr(EIdent("super"), rTy, span);
		};
	}

	public static function lowerIntConst(
		value:Int,
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rTy = lowerType(ty);
		var spec = intSpecForType(ty);
		var lit = IntLitNormPass.normalizeIntLit(Std.string(value), spec.bits, spec.isSigned);
		var expr = CoreAst.mkExpr(ELit(lit), rTy, span);
		return maybeWrapSome(expr, ty, rTy, span);
	}

	public static function lowerFloatConst(
		raw:String,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:Null<IrType>->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rTy = lowerType(ty);
		var bits = switch (rTy) {
			case TTyFloat(b, _): b;
			case TTyNullable(TTyFloat(b, _)): b;
			case _: floatBitsForType(ty, floatRole);
		};
		var lit = IntLitNormPass.normalizeFloatLit(raw, bits);
		var expr = CoreAst.mkExpr(ELit(lit), rTy, span);
		return maybeWrapSome(expr, ty, rTy, span);
	}

	public static function lowerUnOp(
		op:IrUnOp,
		isPostfix:Bool,
		operand:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:Null<IrType>->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rTy = lowerType(ty);
		var lowered = lowerExpr(operand);
		return switch (op) {
			case UONeg:
				switch (lowered.kind) {
					case ELit(TLInt("-2147483648", 32, true)):
						lowered;
					case _:
						CoreAst.mkExpr(EUnary(TUNeg, lowered), rTy, span);
				}
			case UONot:
				CoreAst.mkExpr(EUnary(TUNot, lowered), rTy, span);
			case UONegBits:
				CoreAst.mkExpr(EUnary(TUBitNot, lowered), rTy, span);
			case UOIncrement | UODecrement:
				var binOp:TBinOp = op == UOIncrement ? TBAdd : TBSub;
				var innerOptTy:Null<TType<RustTyExt>> = lowered.ty == null ? null : switch (lowered.ty) {
					case TTyNullable(t): t;
					case _: null;
				};
				var scalarOneFor = function(targetTy:Null<TType<RustTyExt>>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
					var lit = switch (targetTy) {
						case TTyScalar(TSInt8): TLInt("1", 8, true);
						case TTyScalar(TSInt16): TLInt("1", 16, true);
						case TTyScalar(TSInt32): TLInt("1", 32, true);
						case TTyScalar(TSInt64): TLInt("1", 64, true);
						case TTyScalar(TSUInt8): TLInt("1", 8, false);
						case TTyScalar(TSUInt16): TLInt("1", 16, false);
						case TTyScalar(TSUInt32): TLInt("1", 32, false);
						case TTyScalar(TSUInt64): TLInt("1", 64, false);
						case TTyFloat(32, _): TLFloat("1.0", 32);
						case TTyFloat(64, _): TLFloat("1.0", 64);
						case _: TLInt("1", 32, true);
					};
					return CoreAst.mkExpr(ELit(lit), targetTy != null ? targetTy : rTy, span);
				};
				var isNullableNum = innerOptTy != null && switch (innerOptTy) {
					case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64) | TTyFloat(_, _): true;
					case _: false;
				};
				var numTy = isNullableNum ? innerOptTy : (lowered.ty != null ? lowered.ty : rTy);
				var one = scalarOneFor(numTy);
				var isSimpleLValue = switch (lowered.kind) {
					case EIdent(_) | EExt(REDeref(_)): true;
					case _: false;
				};
				if (!isSimpleLValue) {
					var refName = "__inc_target";
					var refTy:TType<RustTyExt> = TTyExt(RTRef(true, null, lowered.ty != null ? lowered.ty : rTy));
					var refStmt = SLocal(refName, refTy, TMLet, CoreAst.mkExpr(EExt(RERef(true, lowered)), refTy, span), span);
					var derefTarget = CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent(refName), refTy, span))), lowered.ty != null ? lowered.ty : rTy, span);
					if (isPostfix) {
						var tmpName = "__prev";
						var tmpTy = isNullableNum ? lowered.ty : numTy;
						var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), tmpTy, span);
						var assignStmt = if (isNullableNum) {
							var curSome = CoreAst.mkExpr(EExt(REMatchArm(tmpIdent, [
								{pat: PEnum("", "Some", [PBind("__v", false)]), guard: null, value: CoreAst.mkExpr(EBinary(binOp, CoreAst.mkExpr(EIdent("__v"), numTy, span), one), numTy, span)},
								{pat: PEnum("", "None", []), guard: null, value: CoreAst.mkExpr(ECall(TCTFreeFunc("unreachable!", null), []), numTy, span)}
							])), numTy, span);
							SAssign(derefTarget, null, CoreAst.mkExpr(EExt(REPathCall(["Some"], [curSome])), lowered.ty, span), span);
						} else {
							SAssign(derefTarget, binOp, one, span);
						};
						CoreAst.mkExpr(EBlockExpr([
							refStmt,
							SLocal(tmpName, tmpTy, TMLet, derefTarget, span),
							assignStmt
						], tmpIdent), tmpTy, span);
					} else if (isNullableNum) {
						var curSome = CoreAst.mkExpr(EExt(REMatchArm(derefTarget, [
							{pat: PEnum("", "Some", [PBind("__v", false)]), guard: null, value: CoreAst.mkExpr(EBinary(binOp, CoreAst.mkExpr(EIdent("__v"), numTy, span), one), numTy, span)},
							{pat: PEnum("", "None", []), guard: null, value: CoreAst.mkExpr(ECall(TCTFreeFunc("unreachable!", null), []), numTy, span)}
						])), numTy, span);
						CoreAst.mkExpr(EBlockExpr([
							refStmt,
							SAssign(derefTarget, null, CoreAst.mkExpr(EExt(REPathCall(["Some"], [curSome])), lowered.ty, span), span)
						], derefTarget), lowered.ty, span);
					} else {
						CoreAst.mkExpr(EBlockExpr([
							refStmt,
							SAssign(derefTarget, binOp, one, span)
						], derefTarget), numTy, span);
					}
				} else if (isPostfix) {
					var tmpName = "__prev";
					var tmpTy = isNullableNum ? lowered.ty : rTy;
					var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), tmpTy, span);
					var assignStmt = if (isNullableNum) {
						var curSome = CoreAst.mkExpr(EExt(REMatchArm(tmpIdent, [
							{pat: PEnum("", "Some", [PBind("__v", false)]), guard: null, value: CoreAst.mkExpr(EBinary(binOp, CoreAst.mkExpr(EIdent("__v"), numTy, span), one), numTy, span)},
							{pat: PEnum("", "None", []), guard: null, value: CoreAst.mkExpr(ECall(TCTFreeFunc("unreachable!", null), []), numTy, span)}
						])), numTy, span);
						SAssign(lowered, null, CoreAst.mkExpr(EExt(REPathCall(["Some"], [curSome])), lowered.ty, span), span);
					} else {
						SAssign(lowered, binOp, one, span);
					};
					CoreAst.mkExpr(EBlockExpr([
						SLocal(tmpName, tmpTy, TMLet, lowered, span),
						assignStmt
					], tmpIdent), tmpTy, span);
				} else if (isNullableNum) {
					var curSome = CoreAst.mkExpr(EExt(REMatchArm(lowered, [
						{pat: PEnum("", "Some", [PBind("__v", false)]), guard: null, value: CoreAst.mkExpr(EBinary(binOp, CoreAst.mkExpr(EIdent("__v"), numTy, span), one), numTy, span)},
						{pat: PEnum("", "None", []), guard: null, value: CoreAst.mkExpr(ECall(TCTFreeFunc("unreachable!", null), []), numTy, span)}
					])), numTy, span);
					CoreAst.mkExpr(EBlockExpr([
						SAssign(lowered, null, CoreAst.mkExpr(EExt(REPathCall(["Some"], [curSome])), lowered.ty, span), span)
					], lowered), rTy, span);
				} else {
					CoreAst.mkExpr(EBlockExpr([
						SAssign(lowered, binOp, one, span)
					], lowered), rTy, span);
				}
			case UOSpread:
				lowered;
		};
	}

	public static function lowerBinOp(
		op:IrBinOp,
		lhs:IrExpr,
		rhs:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:Null<IrType>->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rTy = lowerType(ty);
		var lExpr = lowerExpr(lhs);
		var rExpr = lowerExpr(rhs);
		return switch (op) {
			case BOAdd:
				if (isStringIrType(ty) || isStringIrType(lhs.ty) || isStringIrType(rhs.ty)) {
					CoreAst.mkExpr(EExt(REFormatMacro("{}{}", [lExpr, rExpr])), rTy, span);
				} else {
					CoreAst.mkExpr(EBinary(TBAdd, lExpr, rExpr), rTy, span);
				}
			case BOAssign:
				CoreAst.mkExpr(EExt(REBlockUnit([SAssign(lExpr, null, rExpr, span)])), rTy, span);
			case BOAssignOp(innerOp):
				var mapped = mapBinOp(innerOp);
				CoreAst.mkExpr(EExt(REBlockUnit([SAssign(lExpr, mapped, rExpr, span)])), rTy, span);
			case BOEq:
				if (isNullConst(rhs) && isNullableIrType(lhs.ty)) {
					CoreAst.mkExpr(ECall(TCTMethod(lExpr, "is_none"), []), rTy, span);
				} else if (isNullConst(lhs) && isNullableIrType(rhs.ty)) {
					CoreAst.mkExpr(ECall(TCTMethod(rExpr, "is_none"), []), rTy, span);
				} else {
					CoreAst.mkExpr(EBinary(TBEq, lExpr, rExpr), rTy, span);
				}
			case BONotEq:
				if (isNullConst(rhs) && isNullableIrType(lhs.ty)) {
					CoreAst.mkExpr(ECall(TCTMethod(lExpr, "is_some"), []), rTy, span);
				} else if (isNullConst(lhs) && isNullableIrType(rhs.ty)) {
					CoreAst.mkExpr(ECall(TCTMethod(rExpr, "is_some"), []), rTy, span);
				} else {
					CoreAst.mkExpr(EBinary(TBNotEq, lExpr, rExpr), rTy, span);
				}
			case BOInterval:
				CoreAst.mkExpr(EExt(REStructLit("std::ops::Range", [
					{name: "start", value: lExpr},
					{name: "end", value: rExpr}
				], null)), rTy, span);
			case BOArrow:
				CoreAst.mkExpr(ETupleLit([lExpr, rExpr]), rTy, span);
			case BOSub | BOMul | BODiv | BOMod | BOLt | BOLtEq | BOGt | BOGtEq | BOAnd | BOOr | BOXor | BOBoolAnd | BOBoolOr | BOShl | BOShr | BOUShr:
				var mapped = mapBinOp(op);
				var finalOp:TBinOp = mapped != null ? mapped : TBAdd;
				CoreAst.mkExpr(EBinary(finalOp, lExpr, rExpr), rTy, span);
		};
	}

	public static function lowerCast(
		expr:IrExpr,
		targetTy:IrType,
		castKind:CastKind,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:Null<IrType>->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rTarget = lowerType(targetTy);
		var lowered = lowerExpr(expr);
		if (isStringIrType(targetTy) && !isStringIrType(expr.ty)) {
			return CoreAst.mkExpr(ECall(TCTMethod(lowered, "to_string"), []), rTarget, span);
		}
		if (isNullableIrType(targetTy) && !isNullableIrType(expr.ty)) {
			return switch (expr.kind) {
				case EConst(ICNull):
					CoreAst.mkExpr(EIdent("None"), rTarget, span);
				case _:
					CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [lowered]), rTarget, span);
			};
		}
		if (!isNullableIrType(targetTy) && isNullableIrType(expr.ty)) {
			var isAlreadyNonNull = switch (lowered.kind) {
				case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _))
					| EExt(REPathCall(["crate", "runtime", "u_string", "UString", "at"], _))
					| ECall(TCTStaticMethod("UString", "at"), _): true;
				case _: false;
			};
			if (isAlreadyNonNull) {
				return lowered;
			}
			var innerIr = unwrapNullableIrType(expr.ty);
			var valIdent:TExpr<RustStmtExt, RustExprExt, RustTyExt> = CoreAst.mkExpr(EIdent("v"), rTarget, span);
			var someVal:TExpr<RustStmtExt, RustExprExt, RustTyExt> = (innerIr != null && !sameIrType(innerIr, targetTy))
				? CoreAst.mkExpr(ECast(valIdent, rTarget, TCNumeric), rTarget, span)
				: valIdent;
			var unreachableExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt> = CoreAst.mkExpr(ECall(TCTFreeFunc("unreachable!", null), []), rTarget, span);
			var isCopyInner = innerIr != null && switch (innerIr) {
				case TInt(_) | TFloat(_) | TBool: true;
				case _: false;
			};
			var subj = if (isCopyInner) {
				lowered;
			} else {
				switch (lowered.kind) {
					case EExt(REClone(_)): lowered;
					case _: CoreAst.mkExpr(EExt(REClone(lowered)), lowered.ty, span);
				}
			};
			return CoreAst.mkExpr(
				EExt(REMatchArm(subj, [
					{pat: PEnum("", "Some", [PBind("v", false)]), guard: null, value: someVal},
					{pat: PEnum("", "None", []), guard: null, value: unreachableExpr}
				])),
				rTarget,
				span
			);
		}
		if (sameIrType(expr.ty, targetTy)) {
			return lowered;
		}
		return switch (castKind) {
			case CKTransparent:
				lowered;
			case CKNumericConvert:
				CoreAst.mkExpr(ECast(lowered, rTarget, TCNumeric), rTarget, span);
			case CKDowncast:
				CoreAst.mkExpr(ECast(lowered, rTarget, TCDowncast), rTarget, span);
			case CKArrayBoundary:
				switch (rTarget) {
					case TTyArray(_, true):
						CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [lowered])), rTarget, span);
					case _:
						CoreAst.mkExpr(ECast(lowered, rTarget, TCSafeCast), rTarget, span);
				}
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
					if (fullName == "Float" || fullName == "StdTypes.Float" || fullName == "Float64") {
						return 64;
					}
				case TNull(inner):
					return floatBitsForType(inner, role);
				case TTypeRef(target):
					return floatBitsForType(target, role);
				case _:
			}
		}
		return switch (role) {
			case FRBits: 32;
			case FRNone | FRValue | FRAccumulator | FRWire | FRNumericHelper | FRIntToFloat: 64;
		};
	}

	static function maybeWrapSome(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		irTy:IrType,
		rTy:TType<RustTyExt>,
		span:IrSpan
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		if (isNullableIrType(irTy)) {
			return CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [expr]), rTy, span);
		}
		return expr;
	}

	public static function isNullConst(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICNull): true;
			case EMeta(_, inner): isNullConst(inner);
			case _: false;
		};
	}

	static function isNullableIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TNull(_): true;
			case TAbstract(fullName, params, _):
				(fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1;
			case TTypeRef(target): isNullableIrType(target);
			case _: false;
		};
	}

	static function isStringIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TString: true;
			case TClass(fullName, _): fullName == "String" || fullName == "StdTypes.String";
			case TTypeRef(target): isStringIrType(target);
			case _: false;
		};
	}

	static function unwrapNullableIrType(ty:Null<IrType>):Null<IrType> {
		var u = unwrapTypeRef(ty);
		if (u == null) {
			return null;
		}
		return switch (u) {
			case TNull(inner): inner;
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				params[0];
			case _: null;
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

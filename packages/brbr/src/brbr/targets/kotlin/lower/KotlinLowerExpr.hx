package brbr.targets.kotlin.lower;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrUnOp;
import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import brbr.passes.IntLitNormPass;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinNameEscape;
import brbr.targets.kotlin.ast.KotlinExt;

typedef KotlinLowerExprCallbacks = {
	lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
	lowerType:Null<IrType>->TType<KotlinTyExt>,
	ownership:SymbolOwnershipTable
}

/**
 * Pure BIR -> Kotlin Core AST expression lowering with zero string rendering.
 *
 * Reuses `IntLitNormPass` for exact integer/float literal normalization,
 * `SymbolOwnershipTable` for call/constructor resolution, Kotlin dialect nodes
 * from `KotlinExt`, and stdlib mappings for Array/MutableList, String, Math,
 * Std, Result, Bytes, StringBuf, HashMap, and HostIo.
 */
class KotlinLowerExpr {
	public static function lowerConst(
		c:IrConst,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		return switch (c) {
			case ICInt(value):
				lowerIntConst(value, ty, span, lowerType);
			case ICFloat(raw):
				lowerFloatConst(raw, ty, floatRole, span, lowerType);
			case ICString(value):
				CoreAst.mkExpr(ELit(TLString(value)), kTy, span);
			case ICBool(value):
				CoreAst.mkExpr(ELit(TLBool(value)), kTy, span);
			case ICNull:
				CoreAst.mkExpr(ELit(TLNull), kTy, span);
			case ICThis:
				lowerThis(ty, span, lowerType);
			case ICSuper:
				CoreAst.mkExpr(EIdent("super"), kTy, span);
		};
	}

	public static function lowerIntConst(
		value:Int,
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var spec = intSpecForType(ty);
		var lit = IntLitNormPass.normalizeIntLit(Std.string(value), spec.bits, spec.isSigned);
		return CoreAst.mkExpr(ELit(lit), kTy, span);
	}

	public static function lowerFloatConst(
		raw:String,
		ty:IrType,
		floatRole:FloatRole,
		span:IrSpan,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var bits = floatBitsForType(ty, floatRole);
		var lit = IntLitNormPass.normalizeFloatLit(raw, bits);
		return CoreAst.mkExpr(ELit(lit), kTy, span);
	}

	public static function lowerIdent(
		name:String,
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		return CoreAst.mkExpr(EIdent(KotlinNameEscape.escape(name)), kTy, span);
	}

	public static function lowerThis(
		ty:IrType,
		span:IrSpan,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		return CoreAst.mkExpr(EIdent("this"), kTy, span);
	}

	public static function lowerUnOp(
		op:IrUnOp,
		isPostfix:Bool,
		operand:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var lowered = lowerExpr(operand);
		return switch (op) {
			case UONeg:
				CoreAst.mkExpr(EUnary(TUNeg, lowered), kTy, span);
			case UONot:
				CoreAst.mkExpr(EUnary(TUNot, lowered), kTy, span);
			case UONegBits:
				CoreAst.mkExpr(EUnary(TUBitNot, lowered), kTy, span);
			case UOIncrement | UODecrement:
				var binOp:TBinOp = op == UOIncrement ? TBAdd : TBSub;
				var spec = intSpecForType(ty);
				var one = CoreAst.mkExpr(
					ELit(IntLitNormPass.normalizeIntLit("1", spec.bits, spec.isSigned)),
					kTy,
					span
				);
				if (isPostfix) {
					var tmpName = "__prev";
					var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), kTy, span);
					CoreAst.mkExpr(EBlockExpr([
						SLocal(tmpName, kTy, TMFinal, lowered, span),
						SAssign(lowered, binOp, one, span)
					], tmpIdent), kTy, span);
				} else {
					CoreAst.mkExpr(EBlockExpr([
						SAssign(lowered, binOp, one, span)
					], lowered), kTy, span);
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
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var lExpr = lowerExpr(lhs);
		var rExpr = lowerExpr(rhs);
		return switch (op) {
			case BOAdd:
				if (isStringIrType(ty) || isStringIrType(lhs.ty) || isStringIrType(rhs.ty)) {
					var lStr = isStringIrType(lhs.ty) ? lExpr : toStringCall(lExpr, span);
					var rStr = isStringIrType(rhs.ty) ? rExpr : toStringCall(rExpr, span);
					CoreAst.mkExpr(EBinary(TBAdd, lStr, rStr), CoreAst.stringType(), span);
				} else {
					CoreAst.mkExpr(EBinary(TBAdd, lExpr, rExpr), kTy, span);
				}
			case BOAssign:
				CoreAst.mkExpr(EBlockExpr([SAssign(lExpr, null, rExpr, span)], lExpr), kTy, span);
			case BOAssignOp(innerOp):
				var mapped = mapBinOp(innerOp);
				CoreAst.mkExpr(EBlockExpr([SAssign(lExpr, mapped, rExpr, span)], lExpr), kTy, span);
			case BOInterval:
				CoreAst.mkExpr(ECall(TCTMethod(lExpr, "rangeTo"), [rExpr]), kTy, span);
			case BOArrow:
				CoreAst.mkExpr(ECall(TCTMethod(lExpr, "to"), [rExpr]), kTy, span);
			case BOSub | BOMul | BODiv | BOMod | BOEq | BONotEq | BOLt | BOLtEq | BOGt | BOGtEq | BOAnd | BOOr | BOXor | BOBoolAnd | BOBoolOr | BOShl | BOShr | BOUShr:
				var mapped = mapBinOp(op);
				var finalOp:TBinOp = mapped != null ? mapped : TBAdd;
				CoreAst.mkExpr(EBinary(finalOp, lExpr, rExpr), kTy, span);
		};
	}

	public static function lowerCast(
		expr:IrExpr,
		targetTy:IrType,
		castKind:CastKind,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTarget = lowerType(targetTy);
		var lowered = lowerExpr(expr);
		if (isStringIrType(targetTy) && !isStringIrType(expr.ty)) {
			return toStringCall(lowered, span);
		}
		if (isIntIrType(targetTy) && isFloatIrType(expr.ty)) {
			var spec = intSpecForType(targetTy);
			var fn = spec.bits == 64 ? "toLong" : "toInt";
			return CoreAst.mkExpr(ECall(TCTMethod(lowered, fn), []), kTarget, span);
		}
		if (isFloatIrType(targetTy) && isIntIrType(expr.ty)) {
			var bits = floatBitsForType(targetTy, FRNone);
			var fn = bits == 32 ? "toFloat" : "toDouble";
			return CoreAst.mkExpr(ECall(TCTMethod(lowered, fn), []), kTarget, span);
		}
		if (!isNullableIrType(targetTy) && isNullableIrType(expr.ty)) {
			return lowerNotNull(lowered, kTarget, span);
		}
		if (sameIrType(expr.ty, targetTy)) {
			return lowered;
		}
		switch (lowered.kind) {
			case EExt(KENotNull(_)):
				return lowered;
			case _:
		}
		return switch (castKind) {
			case CKTransparent:
				lowered;
			case CKNumericConvert:
				CoreAst.mkExpr(ECast(lowered, kTarget, TCNumeric), kTarget, span);
			case CKDowncast:
				CoreAst.mkExpr(ECast(lowered, kTarget, TCDowncast), kTarget, span);
			case CKArrayBoundary:
				CoreAst.mkExpr(ECast(lowered, kTarget, TCSafeCast), kTarget, span);
		};
	}

	public static function lowerCond(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		if (elseBranch != null) {
			var coalesced = tryExtractElvis(cond, thenBranch, elseBranch);
			if (coalesced != null) {
				return lowerElvis(lowerExpr(coalesced.left), lowerExpr(coalesced.right), kTy, span);
			}
			return CoreAst.mkExpr(
				ECond(lowerExpr(cond), lowerExpr(thenBranch), lowerExpr(elseBranch)),
				kTy,
				span
			);
		}
		return CoreAst.mkExpr(
			EBlockExpr([
				SIf(lowerExpr(cond), [SExpr(lowerExpr(thenBranch), thenBranch.span)], null, span)
			], CoreAst.mkExpr(ELit(TLNull), kTy, span)),
			kTy,
			span
		);
	}

	public static function lowerElvis(
		left:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		right:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		ty:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EExt(KEElvis(left, right)), ty, span);
	}

	public static function lowerSafeCall(
		recv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		member:String,
		ty:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EExt(KESafeCall(recv, member)), ty, span);
	}

	public static function lowerNotNull(
		inner:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		ty:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EExt(KENotNull(inner)), ty, span);
	}

	public static function lowerIsCheck(
		inner:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		target:TType<KotlinTyExt>,
		negated:Bool,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EExt(KEIsCheck(inner, target, negated)), CoreAst.boolType(), span);
	}

	public static function lowerWhenExpr(
		subject:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		branches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>,
		elseExpr:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		ty:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EExt(KEWhenExpr(subject, branches, elseExpr)), ty, span);
	}

	public static function lowerLabeledCall(
		recv:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		name:String,
		args:Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>,
		ty:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EExt(KELabeledCall(recv, name, args)), ty, span);
	}

	public static function lowerClassRef(
		typeName:String,
		ty:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EExt(KEClassRef(typeName)), ty, span);
	}

	public static function lowerArrayGet(
		recv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		index:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		ty:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EExt(KEArrayGet(recv, index)), ty, span);
	}

	public static function lowerArray(
		target:IrExpr,
		index:IrExpr,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return lowerArrayGet(lowerExpr(target), lowerExpr(index), lowerType(ty), span);
	}

	public static function lowerArrayDecl(
		elements:Array<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(EArrayLit(lowerArgList(elements, lowerExpr)), lowerType(ty), span);
	}

	public static function lowerObjectDecl(
		fields:Array<IrObjectField>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var out:Array<{name:String, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			out.push({name: KotlinNameEscape.escape(f.name), value: lowerExpr(f.expr)});
			i = i + 1;
		}
		var typeName = switch (kTy) {
			case TTyNamed(_, localName, _): localName;
			case _: "mapOf";
		};
		return CoreAst.mkExpr(ERecordLit(typeName, out), kTy, span);
	}

	public static function lowerField(
		target:IrExpr,
		fieldName:String,
		isStatic:Bool,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		if (isStatic) {
			var ownerName = switch (target.kind) {
				case ETypeExpr(fullName): fullName;
				case _: "";
			};
			if (ownerName == "Math" || ownerName == "std.Math") {
				return lowerMathField(fieldName, kTy, span);
			}
			var resolvedOwner = resolveTypeSymbol(ownerName, ownership);
			return CoreAst.mkExpr(EQualifiedIdent(resolvedOwner, KotlinNameEscape.escape(fieldName)), kTy, span);
		}
		var recv = lowerExpr(target);
		var member = KotlinNameEscape.escape(fieldName);
		if ((isArrayIrType(target.ty) || isHashMapIrType(target.ty) || isBytesIrType(target.ty)) && fieldName == "length") {
			member = "size";
		}
		if (isNullableIrType(target.ty)) {
			return lowerSafeCall(recv, member, kTy, span);
		}
		return CoreAst.mkExpr(EField(recv, member), kTy, span);
	}

	public static function lowerNew(
		classFullName:String,
		typeParams:Array<IrType>,
		args:Array<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var kArgs = lowerArgList(args, lowerExpr);
		var kTypeArgs:Array<TType<KotlinTyExt>> = [];
		var ti = 0;
		while (ti < typeParams.length) {
			kTypeArgs.push(lowerType(typeParams[ti]));
			ti = ti + 1;
		}
		if (classFullName == "Array" || classFullName == "List" || classFullName == "MutableList") {
			if (kArgs.length == 0) {
				return CoreAst.mkExpr(EArrayLit([]), kTy, span);
			}
		}
		if (classFullName == "StringBuf" || classFullName == "std.StringBuf") {
			return CoreAst.mkExpr(ECall(TCTNew("StringBuilder", []), kArgs), kTy, span);
		}
		if (classFullName == "haxe.ds.HashMap"
			|| classFullName == "HashMap"
			|| classFullName == "std.HashMap"
			|| classFullName == "haxe.ds.StringMap"
			|| classFullName == "haxe.ds.IntMap"
			|| classFullName == "StringMap") {
			return CoreAst.mkExpr(ECall(TCTNew("HashMap", kTypeArgs), kArgs), kTy, span);
		}
		if (classFullName == "haxe.io.BytesBuffer" || classFullName == "BytesBuffer" || classFullName == "std.BytesBuffer") {
			return CoreAst.mkExpr(ECall(TCTNew("BytesBuffer", []), kArgs), kTy, span);
		}
		var mappedName = resolveTypeSymbol(classFullName, ownership);
		return CoreAst.mkExpr(ECall(TCTNew(mappedName, kTypeArgs), kArgs), kTy, span);
	}

	public static function lowerCall(
		callee:IrExpr,
		args:Array<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var kArgs = lowerArgList(args, lowerExpr);
		return switch (callee.kind) {
			case EField(target, fieldName, isStatic):
				if (isStatic) {
					var typeName = switch (target.kind) {
						case ETypeExpr(fullName): fullName;
						case _: "";
					};
					lowerStaticCall(typeName, fieldName, kArgs, args, kTy, span, lowerType, ownership);
				} else {
					var recv = lowerExpr(target);
					lowerInstanceCall(target.ty, recv, fieldName, kArgs, kTy, span);
				}
			case ETypeExpr(fullName):
				var resolved = resolveCallSymbol(fullName, ownership);
				CoreAst.mkExpr(ECall(TCTFreeFunc(resolved.name, resolved.module), kArgs), kTy, span);
			case _:
				var loweredCallee = lowerExpr(callee);
				CoreAst.mkExpr(ECall(TCTClosure(loweredCallee), kArgs), kTy, span);
		};
	}

	/**
	 * Unified entry point for lowering any BIR expression node into Kotlin Target AST.
	 */
	public static function lowerExpr(
		expr:IrExpr,
		callbacks:KotlinLowerExprCallbacks
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var lExpr = callbacks.lowerExpr;
		var lType = callbacks.lowerType;
		var ownership = callbacks.ownership;
		return switch (expr.kind) {
			case EConst(c):
				lowerConst(c, expr.ty, expr.floatRole, expr.span, lType);
			case ELocal(v):
				lowerIdent(v.name, expr.ty, expr.span, lType);
			case ETypeExpr(fullName):
				var resolved = resolveTypeSymbol(fullName, ownership);
				CoreAst.mkExpr(EIdent(resolved), lType(expr.ty), expr.span);
			case EUnOp(op, isPostfix, operand):
				lowerUnOp(op, isPostfix, operand, expr.ty, expr.span, lExpr, lType);
			case EBinOp(op, lhs, rhs):
				lowerBinOp(op, lhs, rhs, expr.ty, expr.span, lExpr, lType);
			case ECast(inner, targetTy, castKind):
				lowerCast(inner, targetTy, castKind, expr.span, lExpr, lType);
			case ECall(callee, args):
				lowerCall(callee, args, expr.ty, expr.span, lExpr, lType, ownership);
			case ENew(classFullName, typeParams, args):
				lowerNew(classFullName, typeParams, args, expr.ty, expr.span, lExpr, lType, ownership);
			case EField(target, fieldName, isStatic):
				lowerField(target, fieldName, isStatic, expr.ty, expr.span, lExpr, lType, ownership);
			case EArray(target, index):
				lowerArray(target, index, expr.ty, expr.span, lExpr, lType);
			case EArrayDecl(elements):
				lowerArrayDecl(elements, expr.ty, expr.span, lExpr, lType);
			case EObjectDecl(_, fields):
				lowerObjectDecl(fields, expr.ty, expr.span, lExpr, lType);
			case EIf(cond, thenBranch, elseBranch):
				lowerCond(cond, thenBranch, elseBranch, expr.ty, expr.span, lExpr, lType);
			case ESwitch(subject, cases, defaultBody, _):
				lowerSwitchExpr(subject, cases, defaultBody, expr.ty, expr.span, lExpr, lType);
			case EMeta(_, inner):
				lExpr(inner);
			case EEnumIndex(inner):
				CoreAst.mkExpr(EField(lExpr(inner), "ordinal"), CoreAst.int32Type(), expr.span);
			case EEnumParameter(inner, _, _, paramIndex):
				CoreAst.mkExpr(EField(lExpr(inner), "component" + Std.string(paramIndex + 1)), lType(expr.ty), expr.span);
			case EFunction(func):
				var params:Array<TParam<KotlinTyExt>> = [];
				var i = 0;
				while (i < func.args.length) {
					var a = func.args[i];
					params.push({
						name: KotlinNameEscape.escape(a.name),
						label: null,
						ty: lType(a.ty),
						isMutable: a.isMutable,
						isOptional: false,
						isInout: a.isInout,
						span: a.span
					});
					i = i + 1;
				}
				var retTy = lType(func.retTy);
				var body:TLambdaBody<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = func.body != null
					? TLBExpr(lExpr(func.body))
					: TLBBlock([]);
				CoreAst.mkExpr(ELambda(params, retTy, body), lType(expr.ty), expr.span);
			case EBlock(stmts):
				if (stmts.length == 0) {
					CoreAst.mkExpr(EIdent("Unit"), CoreAst.unitType(), expr.span);
				} else if (stmts.length == 1) {
					lExpr(stmts[0]);
				} else {
					var bodyStmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
					var i = 0;
					while (i < stmts.length - 1) {
						bodyStmts.push(SExpr(lExpr(stmts[i]), stmts[i].span));
						i = i + 1;
					}
					var tail = lExpr(stmts[stmts.length - 1]);
					CoreAst.mkExpr(EBlockExpr(bodyStmts, tail), lType(expr.ty), expr.span);
				}
			case EVar(v, init):
				var initExpr = init != null ? lExpr(init) : null;
				CoreAst.mkExpr(
					EBlockExpr(
						[SLocal(KotlinNameEscape.escape(v.name), lType(v.ty), v.isMutable ? TMVar : TMLet, initExpr, expr.span)],
						null
					),
					lType(expr.ty),
					expr.span
				);
			case ERangeFor(_, _, _, _) | EWhile(_, _, _) | ETry(_, _) | EReturn(_) | EBreak | EContinue | EThrow(_):
				CoreAst.mkExpr(EIdent("Unit"), lType(expr.ty), expr.span);
		};
	}

	static function lowerSwitchExpr(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var subj = lowerExpr(subject);
		var branches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
		var i = 0;
		while (i < cases.length) {
			var c = cases[i];
			var valExpr = lowerExpr(c.body);
			var vi = 0;
			while (vi < c.values.length) {
				branches.push({
					cond: KWCExpr(lowerExpr(c.values[vi])),
					value: valExpr
				});
				vi = vi + 1;
			}
			i = i + 1;
		}
		var elseExpr = defaultBody != null ? lowerExpr(defaultBody) : null;
		return lowerWhenExpr(subj, branches, elseExpr, kTy, span);
	}

	static function lowerStaticCall(
		typeName:String,
		methodName:String,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		rawArgs:Array<IrExpr>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (typeName == "Math" || typeName == "std.Math") {
			return lowerMathCall(methodName, kArgs, kTy, span);
		}
		if (typeName == "Std" || typeName == "std.Std") {
			return lowerStdCall(methodName, kArgs, rawArgs, kTy, span, lowerType);
		}
		if (typeName == "String" || typeName == "std.String") {
			if (methodName == "fromCharCode" && kArgs.length > 0) {
				var ch = CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toChar"), []), CoreAst.charType(), span);
				return CoreAst.mkExpr(ECall(TCTMethod(ch, "toString"), []), CoreAst.stringType(), span);
			}
		}
		if (typeName == "Result" || typeName == "std.Result" || typeName == "bir.IrTypes.BirResult") {
			return switch (methodName) {
				case "Ok" | "ok":
					CoreAst.mkExpr(ECall(TCTStaticMethod("Result", "success"), kArgs), kTy, span);
				case "Err" | "err":
					CoreAst.mkExpr(ECall(TCTStaticMethod("Result", "failure"), kArgs), kTy, span);
				case _:
					CoreAst.mkExpr(ECall(TCTStaticMethod("Result", KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (typeName == "haxe.io.Bytes" || typeName == "Bytes" || typeName == "std.Bytes") {
			return switch (methodName) {
				case "alloc":
					CoreAst.mkExpr(ECall(TCTNew("ByteArray", []), kArgs), CoreAst.bytesType(), span);
				case "ofString":
					if (kArgs.length > 0) {
						CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "encodeToByteArray"), []), CoreAst.bytesType(), span);
					} else {
						CoreAst.mkExpr(ECall(TCTStaticMethod("Bytes", "ofString"), kArgs), CoreAst.bytesType(), span);
					}
				case _:
					CoreAst.mkExpr(ECall(TCTStaticMethod("BytesBuffer", KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (typeName == "HostIo" || typeName == "std.HostIo" || typeName == "Sys") {
			return lowerHostIoCall(methodName, kArgs, kTy, span);
		}
		var fullName = typeName != "" ? typeName + "." + methodName : methodName;
		var topLevel = ownership.resolveTopLevelFunc(fullName);
		if (topLevel != null) {
			return CoreAst.mkExpr(ECall(TCTFreeFunc(KotlinNameEscape.escape(topLevel.fnName), null), kArgs), kTy, span);
		}
		var resolvedOwner = resolveTypeSymbol(typeName, ownership);
		if (resolvedOwner == "") {
			return CoreAst.mkExpr(ECall(TCTFreeFunc(KotlinNameEscape.escape(methodName), null), kArgs), kTy, span);
		}
		return CoreAst.mkExpr(ECall(TCTStaticMethod(resolvedOwner, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
	}

	static function lowerInstanceCall(
		recvTy:IrType,
		recv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		methodName:String,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (isArrayIrType(recvTy)) {
			return switch (methodName) {
				case "push":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "add"), kArgs), kTy, span);
				case "pop":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "removeLast"), kArgs), kTy, span);
				case "slice":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "subList"), kArgs), kTy, span);
				case "copy":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "toMutableList"), []), kTy, span);
				case "reverse":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "reversed"), []), kTy, span);
				case "insert":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "add"), kArgs), kTy, span);
				case "contains" | "remove" | "filter" | "map":
					CoreAst.mkExpr(ECall(TCTMethod(recv, methodName), kArgs), kTy, span);
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (isStringIrType(recvTy)) {
			return switch (methodName) {
				case "charCodeAt":
					if (kArgs.length > 0) {
						var ch = lowerArrayGet(recv, kArgs[0], CoreAst.charType(), span);
						CoreAst.mkExpr(EField(ch, "code"), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "charCodeAt"), kArgs), kTy, span);
					}
				case "substr":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "substring"), kArgs), kTy, span);
				case "toLowerCase":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "lowercase"), kArgs), kTy, span);
				case "toUpperCase":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "uppercase"), kArgs), kTy, span);
				case "charAt":
					if (kArgs.length > 0) {
						var ch = lowerArrayGet(recv, kArgs[0], CoreAst.charType(), span);
						CoreAst.mkExpr(ECall(TCTMethod(ch, "toString"), []), CoreAst.stringType(), span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "charAt"), kArgs), CoreAst.stringType(), span);
					}
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (isStringBufIrType(recvTy)) {
			return switch (methodName) {
				case "add" | "addSub":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "append"), kArgs), kTy, span);
				case "addChar":
					if (kArgs.length > 0) {
						var ch = CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toChar"), []), CoreAst.charType(), span);
						CoreAst.mkExpr(ECall(TCTMethod(recv, "append"), [ch]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "append"), kArgs), kTy, span);
					}
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (isHashMapIrType(recvTy)) {
			return switch (methodName) {
				case "get":
					if (kArgs.length > 0) {
						lowerArrayGet(recv, kArgs[0], kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "get"), kArgs), kTy, span);
					}
				case "set":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "put"), kArgs), kTy, span);
				case "exists":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "containsKey"), kArgs), CoreAst.boolType(), span);
				case "remove" | "clear" | "keys" | "values":
					CoreAst.mkExpr(ECall(TCTMethod(recv, methodName), kArgs), kTy, span);
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (isResultIrType(recvTy)) {
			return switch (methodName) {
				case "isOk":
					CoreAst.mkExpr(EField(recv, "isSuccess"), CoreAst.boolType(), span);
				case "isErr":
					CoreAst.mkExpr(EField(recv, "isFailure"), CoreAst.boolType(), span);
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (isBytesIrType(recvTy)) {
			return switch (methodName) {
				case "get":
					if (kArgs.length > 0) {
						lowerArrayGet(recv, kArgs[0], kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "get"), kArgs), kTy, span);
					}
				case "sub":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "copyOfRange"), kArgs), kTy, span);
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		return CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
	}

	static function lowerMathField(
		fieldName:String,
		kTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (fieldName) {
			case "PI":
				CoreAst.mkExpr(EQualifiedIdent("kotlin.math", "PI"), kTy, span);
			case "POSITIVE_INFINITY":
				CoreAst.mkExpr(EQualifiedIdent("Double", "POSITIVE_INFINITY"), kTy, span);
			case "NEGATIVE_INFINITY":
				CoreAst.mkExpr(EQualifiedIdent("Double", "NEGATIVE_INFINITY"), kTy, span);
			case "NaN":
				CoreAst.mkExpr(EQualifiedIdent("Double", "NaN"), kTy, span);
			case _:
				CoreAst.mkExpr(EQualifiedIdent("kotlin.math", KotlinNameEscape.escape(fieldName)), kTy, span);
		};
	}

	static function lowerMathCall(
		methodName:String,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (methodName) {
			case "isNaN":
				if (kArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "isNaN"), []), CoreAst.boolType(), span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("Double", "isNaN"), kArgs), CoreAst.boolType(), span);
				}
			case "isFinite":
				if (kArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "isFinite"), []), CoreAst.boolType(), span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("Double", "isFinite"), kArgs), CoreAst.boolType(), span);
				}
			case "random":
				CoreAst.mkExpr(ECall(TCTStaticMethod("Math", "random"), []), CoreAst.floatType(64, FRValue), span);
			case _:
				CoreAst.mkExpr(ECall(TCTStaticMethod("kotlin.math", KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
		};
	}

	static function lowerStdCall(
		methodName:String,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		rawArgs:Array<IrExpr>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (methodName) {
			case "string":
				if (kArgs.length > 0) {
					toStringCall(kArgs[0], span);
				} else {
					CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), span);
				}
			case "int":
				if (kArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toInt"), []), kTy, span);
				} else {
					CoreAst.mkExpr(ELit(TLInt("0", 32, true)), kTy, span);
				}
			case "parseInt":
				if (kArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toIntOrNull"), []), kTy, span);
				} else {
					CoreAst.mkExpr(ELit(TLNull), kTy, span);
				}
			case "parseFloat":
				if (kArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toDoubleOrNull"), []), kTy, span);
				} else {
					CoreAst.mkExpr(ELit(TLNull), kTy, span);
				}
			case "isOfType":
				if (kArgs.length >= 2) {
					var targetTy = rawArgs.length >= 2 ? lowerType(rawArgs[1].ty) : kTy;
					lowerIsCheck(kArgs[0], targetTy, false, span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("Std", methodName), kArgs), CoreAst.boolType(), span);
				}
			case "downcast":
				if (kArgs.length >= 1) {
					CoreAst.mkExpr(ECast(kArgs[0], kTy, TCDowncast), kTy, span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("Std", methodName), kArgs), kTy, span);
				}
			case _:
				CoreAst.mkExpr(ECall(TCTStaticMethod("Std", KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
		};
	}

	static function lowerHostIoCall(
		methodName:String,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (methodName) {
			case "print":
				CoreAst.mkExpr(ECall(TCTFreeFunc("print", null), kArgs), CoreAst.unitType(), span);
			case "println" | "trace":
				CoreAst.mkExpr(ECall(TCTFreeFunc("println", null), kArgs), CoreAst.unitType(), span);
			case "eprintln":
				CoreAst.mkExpr(ECall(TCTStaticMethod("System.err", "println"), kArgs), CoreAst.unitType(), span);
			case "readLine":
				CoreAst.mkExpr(ECall(TCTFreeFunc("readlnOrNull", null), kArgs), kTy, span);
			case "writeBytes":
				CoreAst.mkExpr(ECall(TCTStaticMethod("System.out", "write"), kArgs), CoreAst.unitType(), span);
			case _:
				CoreAst.mkExpr(ECall(TCTStaticMethod("HostIo", KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
		};
	}

	public static function resolveTypeSymbol(fullName:String, ownership:SymbolOwnershipTable):String {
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

	public static function resolveCallSymbol(
		fullName:String,
		ownership:SymbolOwnershipTable
	):{name:String, module:Null<String>} {
		var topLevel = ownership.resolveTopLevelFunc(fullName);
		if (topLevel != null) {
			return {name: KotlinNameEscape.escape(topLevel.fnName), module: null};
		}
		var entry = ownership.lookup(fullName);
		if (entry != null) {
			return switch (entry.owner) {
				case SOExtern(_, targetSymbol):
					{name: KotlinNameEscape.escape(targetSymbol), module: null};
				case SOUserModule(_) | SORuntimeBuiltin(_) | SOStdGuaranteed(_) | SOTestResident(_):
					{name: KotlinNameEscape.escape(entry.shortName), module: null};
				case SOTopLevelFunc(_, fnName):
					{name: KotlinNameEscape.escape(fnName), module: null};
			};
		}
		return {name: KotlinNameEscape.escape(SymbolOwnershipTable.shortNameOf(fullName)), module: null};
	}

	static function tryExtractElvis(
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

	static function toStringCall(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return CoreAst.mkExpr(ECall(TCTMethod(expr, "toString"), []), CoreAst.stringType(), span);
	}

	static function lowerArgList(
		args:Array<IrExpr>,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			out.push(lowerExpr(args[i]));
			i = i + 1;
		}
		return out;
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
			case TTypedef(_, _, _, target):
				intSpecForType(target);
			case TAbstract(fullName, _, underlying):
				switch (fullName) {
					case "haxe.Int64" | "Int64" | "std.Int64": {bits: 64, isSigned: true};
					case "UInt64" | "std.UInt64": {bits: 64, isSigned: false};
					case "UInt" | "StdTypes.UInt" | "UInt32" | "std.UInt32": {bits: 32, isSigned: false};
					case "UInt16" | "std.UInt16": {bits: 16, isSigned: false};
					case "UInt8" | "std.UInt8" | "Byte": {bits: 8, isSigned: false};
					case "Int16" | "std.Int16": {bits: 16, isSigned: true};
					case "Int8" | "std.Int8": {bits: 8, isSigned: true};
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
				case TNull(inner):
					return floatBitsForType(inner, role);
				case TTypedef(_, _, _, target):
					return floatBitsForType(target, role);
				case TTypeRef(target):
					return floatBitsForType(target, role);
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
			case TClass("String", _) | TClass("std.String", _): true;
			case TNull(inner): isStringIrType(inner);
			case TTypeRef(target): isStringIrType(target);
			case TTypedef(_, _, _, target): isStringIrType(target);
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
					case "Int" | "haxe.Int64" | "Int64" | "std.Int64" | "UInt" | "StdTypes.UInt" | "UInt64" | "std.UInt64"
						| "UInt32" | "std.UInt32" | "UInt16" | "std.UInt16" | "UInt8" | "std.UInt8"
						| "Int16" | "std.Int16" | "Int8" | "std.Int8" | "Byte":
						true;
					case _:
						isIntIrType(underlying);
				}
			case TNull(inner): isIntIrType(inner);
			case TTypeRef(target): isIntIrType(target);
			case TTypedef(_, _, _, target): isIntIrType(target);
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
			case TTypedef(_, _, _, target): isFloatIrType(target);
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
			case TTypedef(_, _, _, target): isNullableIrType(target);
			case _: false;
		};
	}

	static function isArrayIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass("Array", _) | TClass("std.Array", _) | TClass("List", _) | TClass("MutableList", _) | TClass("ReadOnlyArray", _):
				true;
			case TNull(inner): isArrayIrType(inner);
			case TTypeRef(target): isArrayIrType(target);
			case TTypedef(_, _, _, target): isArrayIrType(target);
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
			case TTypedef(_, _, _, target): isStringBufIrType(target);
			case _: false;
		};
	}

	static function isHashMapIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass("haxe.ds.HashMap", _) | TClass("HashMap", _) | TClass("std.HashMap", _)
				| TClass("haxe.ds.StringMap", _) | TClass("haxe.ds.IntMap", _) | TClass("StringMap", _):
				true;
			case TAbstract("haxe.ds.HashMap" | "HashMap" | "std.HashMap" | "haxe.ds.StringMap" | "haxe.ds.IntMap" | "StringMap", _, _):
				true;
			case TNull(inner): isHashMapIrType(inner);
			case TTypeRef(target): isHashMapIrType(target);
			case TTypedef(_, _, _, target): isHashMapIrType(target);
			case _: false;
		};
	}

	static function isResultIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TEnum("Result", _) | TEnum("std.Result", _) | TEnum("bir.IrTypes.BirResult", _): true;
			case TNull(inner): isResultIrType(inner);
			case TTypeRef(target): isResultIrType(target);
			case TTypedef(_, _, _, target): isResultIrType(target);
			case _: false;
		};
	}

	static function isBytesIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass("haxe.io.Bytes", _) | TClass("Bytes", _) | TClass("std.Bytes", _): true;
			case TNull(inner): isBytesIrType(inner);
			case TTypeRef(target): isBytesIrType(target);
			case TTypedef(_, _, _, target): isBytesIrType(target);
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

package brbr.targets.kotlin.lower;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.passes.IntLitNormPass;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinNameEscape;
import brbr.targets.kotlin.ast.KotlinExt;
import brbr.targets.kotlin.ast.KotlinPrinterType;

typedef KotlinLowerExprCallbacks = {
	lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
	lowerType:Null<IrType>->TType<KotlinTyExt>,
	ownership:SymbolOwnershipTable,
	?lowerStmt:IrExpr->TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
	?view:IrView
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
	static var beepFloatRoleMode:Bool = false;
	static var inoutLocals:Array<String> = [];
	static var inoutIds:Array<Int> = [];
	static var shadowedInoutNames:Array<String> = [];
	static var inoutCallSeq:Int = 0;
	static var tmpSeq:Int = 0;

	public static function freshTmp(prefix:String):String {
		var id = tmpSeq;
		tmpSeq = tmpSeq + 1;
		return prefix + "_" + Std.string(id);
	}

	static function isSimplePureExpr(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (e.kind) {
			case ELit(_) | EIdent(_): true;
			case _: false;
		};
	}

	static function cacheLValue(
		lowered:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		span:IrSpan
	):{setup:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, target:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>} {
		return switch (lowered.kind) {
			case EExt(KEArrayGet(arr, idx)):
				var arrName = freshTmp("__lv_arr");
				var idxName = freshTmp("__lv_idx");
				var arrIdent = CoreAst.mkExpr(EIdent(arrName), arr.ty, arr.span);
				var idxIdent = CoreAst.mkExpr(EIdent(idxName), idx.ty, idx.span);
				{
					setup: [
						SLocal(arrName, arr.ty, TMFinal, arr, arr.span),
						SLocal(idxName, idx.ty, TMFinal, idx, idx.span)
					],
					target: CoreAst.mkExpr(EExt(KEArrayGet(arrIdent, idxIdent)), lowered.ty, span)
				};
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

	public static function setBeepFloatRoleMode(enabled:Bool):Bool {
		var prev = beepFloatRoleMode;
		beepFloatRoleMode = enabled;
		return prev;
	}

	public static function getBeepFloatRoleMode():Bool {
		return beepFloatRoleMode;
	}

	public static function getInoutLocals():Array<String> {
		return inoutLocals;
	}

	public static function setInoutLocals(names:Array<String>):Void {
		inoutLocals = names;
	}

	public static function getInoutIds():Array<Int> {
		return inoutIds;
	}

	public static function setInoutIds(ids:Array<Int>):Void {
		inoutIds = ids;
	}

	public static function getShadowedInoutNames():Array<String> {
		return shadowedInoutNames;
	}

	public static function setShadowedInoutNames(names:Array<String>):Void {
		shadowedInoutNames = names;
	}

	public static function isInoutLocal(name:String):Bool {
		return inoutLocals.indexOf(name) >= 0 && shadowedInoutNames.indexOf(name) < 0;
	}

	public static function isInoutVar(v:IrVar):Bool {
		if (v.isInout || inoutIds.indexOf(v.id) >= 0) {
			return true;
		}
		return isInoutLocal(v.name);
	}

	public static function shadowInoutName(name:String):Void {
		if (shadowedInoutNames.indexOf(name) < 0) {
			shadowedInoutNames.push(name);
		}
	}

	public static function isVmOnlyIntrinsicCall(callee:IrExpr):Null<String> {
		var c = callee;
		while (true) {
			switch (c.kind) {
				case EMeta(_, inner): c = inner;
				case _: break;
			}
		}
		return switch (c.kind) {
			case ELocal(v) if (v.name == "drop_local" || v.name == "move_local"): v.name;
			case ETypeExpr(name) if (name == "drop_local" || name == "move_local"): name;
			case EField(_, fieldName, _) if (fieldName == "drop_local" || fieldName == "move_local"): fieldName;
			case _: null;
		};
	}

	public static function isPanicCall(callee:IrExpr):Bool {
		var c = callee;
		while (true) {
			switch (c.kind) {
				case EMeta(_, inner): c = inner;
				case _: break;
			}
		}
		return switch (c.kind) {
			case ELocal(v): v.name == "panic" || v.name == "std.panic";
			case ETypeExpr(name): name == "panic" || name == "std.panic";
			case EField(target, fieldName, true):
				fieldName == "panic" && switch (target.kind) {
					case ETypeExpr(tn): tn == "Std" || tn == "std" || tn == "Panic" || tn == "std.Panic";
					case _: false;
				};
			case _: false;
		};
	}

	public static function isFloat32(ty:Null<IrType>, ?role:FloatRole):Bool {
		if (ty == null) {
			return false;
		}
		return switch (unwrapTypeRef(ty)) {
			case TAbstract("Float32" | "std.Float32", _, _): true;
			case TFloat(FRValue):
				beepFloatRoleMode || activeFloatBits == 32;
			case TFloat(FRNone):
				(beepFloatRoleMode && role == FRValue) || activeFloatBits == 32;
			case TNull(inner): isFloat32(inner, role);
			case _: false;
		};
	}

	public static function maybeWrapToFloat(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var alreadyF32 = switch (expr.kind) {
			case ELit(TLNull): true;
			case ELit(TLFloat(_, 32)): true;
			case ECall(TCTMethod(_, "toFloat"), args) if (args.length == 0): true;
			case _:
				switch (expr.ty) {
					case TTyFloat(32, _): true;
					case TTyNullable(TTyFloat(32, _)): true;
					case _: false;
				};
		};
		if (alreadyF32) {
			return expr;
		}
		return CoreAst.mkExpr(ECall(TCTMethod(expr, "toFloat"), []), targetTy, span);
	}

	public static function inoutSlotType(elemTy:TType<KotlinTyExt>):TType<KotlinTyExt> {
		return TTyNamed("kotlin.Array", "Array", [elemTy]);
	}

	public static function inoutSlotRead(
		varName:String,
		elemTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var slotIdent = CoreAst.mkExpr(EIdent(KotlinNameEscape.escape(varName)), inoutSlotType(elemTy), span);
		var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
		return CoreAst.mkExpr(EExt(KEArrayGet(slotIdent, zero)), elemTy, span);
	}

	static function unwrapIrMeta(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: return cur;
			}
		}
	}

	static function isInoutPassThrough(arg:IrExpr):Bool {
		return switch (unwrapIrMeta(arg).kind) {
			case ELocal(v): isInoutVar(v);
			case _: false;
		};
	}

	static function typeFullNameForInout(ty:IrType):Null<String> {
		return switch (unwrapTypeRef(ty)) {
			case TClass(n, _): n;
			case TInterface(n, _): n;
			case TAbstract(n, _, _): n;
			case _: null;
		};
	}

	static function findMethodInHierarchy(
		view:IrView,
		typeName:String,
		fieldName:String,
		isStatic:Bool,
		visited:Array<String>
	):Null<bir.IrAst.IrFunc> {
		var vi = 0;
		while (vi < visited.length) {
			if (visited[vi] == typeName) {
				return null;
			}
			vi = vi + 1;
		}
		visited.push(typeName);

		var cls = view.getClass(typeName);
		if (cls != null) {
			var members = isStatic ? cls.statics : cls.fields;
			var mi = 0;
			while (mi < members.length) {
				var m = members[mi];
				if (m.name == fieldName) {
					switch (m.kind) {
						case IFKMethod(fn): return fn;
						case _: return null;
					}
				}
				mi = mi + 1;
			}
			if (!isStatic && cls.superClass != null) {
				var superName = typeFullNameForInout(cls.superClass);
				if (superName != null) {
					var found = findMethodInHierarchy(view, superName, fieldName, false, visited);
					if (found != null) {
						return found;
					}
				}
			}
			if (!isStatic) {
				var ii = 0;
				while (ii < cls.interfaces.length) {
					var ifaceName = typeFullNameForInout(cls.interfaces[ii]);
					if (ifaceName != null) {
						var found = findMethodInHierarchy(view, ifaceName, fieldName, false, visited);
						if (found != null) {
							return found;
						}
					}
					ii = ii + 1;
				}
			}
		}

		var abs = view.getAbstract(typeName);
		if (abs != null) {
			var absMembers = isStatic ? abs.statics : abs.fields;
			var ai = 0;
			while (ai < absMembers.length) {
				var am = absMembers[ai];
				if (am.name == fieldName) {
					switch (am.kind) {
						case IFKMethod(fn): return fn;
						case _: return null;
					}
				}
				ai = ai + 1;
			}
			if (abs.implFullName != null && abs.implFullName.length > 0) {
				var implFound = findMethodInHierarchy(view, abs.implFullName, fieldName, isStatic, visited);
				if (implFound != null) {
					return implFound;
				}
			}
		}

		var mod = view.getModule(typeName);
		if (mod != null) {
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(mcls):
						var mMembers = isStatic ? mcls.statics : mcls.fields;
						var mm = 0;
						while (mm < mMembers.length) {
							var mf = mMembers[mm];
							if (mf.name == fieldName) {
								switch (mf.kind) {
									case IFKMethod(fn): return fn;
									case _:
								}
							}
							mm = mm + 1;
						}
					case _:
				}
				di = di + 1;
			}
		}
		return null;
	}

	static function resolveInoutMask(callee:IrExpr, args:Array<IrExpr>, view:Null<IrView>):Array<Bool> {
		var mask = new Array<Bool>();
		var i = 0;
		while (i < args.length) {
			mask.push(args[i].useMode == UMMutBorrow);
			i = i + 1;
		}
		if (view != null) {
			var unwrapped = unwrapIrMeta(callee);
			switch (unwrapped.kind) {
				case EField(target, fieldName, isStatic):
					var typeName:Null<String> = typeFullNameForInout(target.ty);
					if (typeName == null) {
						switch (unwrapIrMeta(target).kind) {
							case ETypeExpr(tn): typeName = tn;
							case _:
						}
					}
					if (typeName != null) {
						var fn = findMethodInHierarchy(view, typeName, fieldName, isStatic, []);
						if (fn != null) {
							var ai = 0;
							while (ai < fn.args.length && ai < mask.length) {
								if (fn.args[ai].isInout) {
									mask[ai] = true;
								}
								ai = ai + 1;
							}
						}
					}
				case _:
			}
		}
		return mask;
	}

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
		var bits = switch (kTy) {
			case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
			case _: floatBitsForType(ty, floatRole);
		};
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
				switch (lowered.kind) {
					case ELit(TLInt("-2147483648", 32, true)) | ELit(TLInt("2147483648", 32, true)):
						CoreAst.mkExpr(EIdent("Int.MIN_VALUE"), kTy, span);
					case _:
						CoreAst.mkExpr(EUnary(TUNeg, lowered), kTy, span);
				}
			case UONot:
				CoreAst.mkExpr(EUnary(TUNot, lowered), kTy, span);
			case UONegBits:
				CoreAst.mkExpr(EUnary(TUBitNot, lowered), kTy, span);
			case UOIncrement | UODecrement:
				var binOp:TBinOp = op == UOIncrement ? TBAdd : TBSub;
				var one = if (isFloatIrType(ty) || isFloatScalarTy(kTy)) {
					var fBits = switch (kTy) {
						case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
						case _: isFloat32(ty) ? 32 : 64;
					};
					CoreAst.mkExpr(ELit(TLFloat("1.0", fBits)), kTy, span);
				} else {
					var spec = intSpecForType(ty);
					CoreAst.mkExpr(
						ELit(IntLitNormPass.normalizeIntLit("1", spec.bits, spec.isSigned)),
						kTy,
						span
					);
				};
				var lv = cacheLValue(lowered, span);
				if (isPostfix) {
					var tmpName = freshTmp("__prev");
					var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), kTy, span);
					var stmts = lv.setup.copy();
					stmts.push(SLocal(tmpName, kTy, TMFinal, lv.target, span));
					stmts.push(SAssign(lv.target, binOp, one, span));
					CoreAst.mkExpr(EBlockExpr(stmts, tmpIdent), kTy, span);
				} else {
					var stmts = lv.setup.copy();
					stmts.push(SAssign(lv.target, binOp, one, span));
					CoreAst.mkExpr(EBlockExpr(stmts, lv.target), kTy, span);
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
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		?view:IrView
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
					var aL = (isNullableTType(lExpr.ty) && !isNullLitExpr(lExpr)) ? coerceNullableNumeric(lExpr, lhs.span) : lExpr;
					var aR = (isNullableTType(rExpr.ty) && !isNullLitExpr(rExpr)) ? coerceNullableNumeric(rExpr, rhs.span) : rExpr;
					CoreAst.mkExpr(EBinary(TBAdd, aL, aR), kTy, span);
				}
			case BODiv:
				var dL = lExpr;
				var dR = rExpr;
				if (isFloatIrType(ty)) {
					var divBits = switch (kTy) {
						case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
						case _: 64;
					};
					var divCast = divBits == 32 ? "toFloat" : "toDouble";
					var divTy = CoreAst.floatType(divBits, FRValue);
					if (isIntIrType(lhs.ty)) {
						dL = CoreAst.mkExpr(ECall(TCTMethod(lExpr, divCast), []), divTy, lhs.span);
					}
					if (isIntIrType(rhs.ty)) {
						dR = CoreAst.mkExpr(ECall(TCTMethod(rExpr, divCast), []), divTy, rhs.span);
					}
				}
				CoreAst.mkExpr(EBinary(TBDiv, dL, dR), kTy, span);
			case BOEq | BONotEq:
				if (!isNullLitExpr(lExpr) && !isNullLitExpr(rExpr) && isBytesIrType(lhs.ty) && isBytesIrType(rhs.ty)) {
					var eqCall = CoreAst.mkExpr(ECall(TCTMethod(lExpr, "contentEquals"), [rExpr]), kTy, span);
					return op == BONotEq ? CoreAst.mkExpr(EUnary(TUNot, eqCall), kTy, span) : eqCall;
				}
				var qL = qualifyBareEnumCtor(lhs, rhs.ty, lExpr, view);
				var qR = qualifyBareEnumCtor(rhs, lhs.ty, rExpr, view);
				qL = switch (qL.kind) {
					case EField({kind: EExt(KENotNull(inner))}, fieldName):
						var sTy = isNullableTType(qL.ty) ? qL.ty : CoreAst.nullableType(qL.ty);
						CoreAst.mkExpr(EExt(KESafeCall(inner, fieldName)), sTy, qL.span);
					case _: qL;
				};
				qR = switch (qR.kind) {
					case EField({kind: EExt(KENotNull(inner))}, fieldName):
						var sTy = isNullableTType(qR.ty) ? qR.ty : CoreAst.nullableType(qR.ty);
						CoreAst.mkExpr(EExt(KESafeCall(inner, fieldName)), sTy, qR.span);
					case _: qR;
				};
				if (isFloatIrType(lhs.ty) && isIntIrType(rhs.ty)) {
					qR = coerceIntExprToFloat(qR, floatBitsForType(lhs.ty, FRNone), rhs.span);
				} else if (isIntIrType(lhs.ty) && isFloatIrType(rhs.ty)) {
					qL = coerceIntExprToFloat(qL, floatBitsForType(rhs.ty, FRNone), lhs.span);
				} else if (isFloatScalarTy(qL.ty) && isIntScalarTy(qR.ty)) {
					qR = coerceIntExprToFloat(qR, activeFloatBits, rhs.span);
				} else if (isIntScalarTy(qL.ty) && isFloatScalarTy(qR.ty)) {
					qL = coerceIntExprToFloat(qL, activeFloatBits, lhs.span);
				}
				var mapped = mapBinOp(op);
				var finalOp:TBinOp = mapped != null ? mapped : TBEq;
				CoreAst.mkExpr(EBinary(finalOp, qL, qR), kTy, span);
			case BOAssign:
				var assignRhs = rExpr;
				if ((isFloatIrType(lhs.ty) || isFloatScalarTy(lExpr.ty)) && (isIntIrType(rhs.ty) || isIntScalarTy(rExpr.ty))) {
					var bits = isFloatIrType(lhs.ty) ? floatBitsForType(lhs.ty, FRNone) : activeFloatBits;
					assignRhs = coerceIntExprToFloat(rExpr, bits, rhs.span);
				}
				var lv = cacheLValue(lExpr, span);
				var stmts = lv.setup.copy();
				stmts.push(SAssign(lv.target, null, assignRhs, span));
				CoreAst.mkExpr(EBlockExpr(stmts, lv.target), kTy, span);
			case BOAssignOp(innerOp):
				var mapped = mapBinOp(innerOp);
				var lv = cacheLValue(lExpr, span);
				var stmts = lv.setup.copy();
				stmts.push(SAssign(lv.target, mapped, rExpr, span));
				CoreAst.mkExpr(EBlockExpr(stmts, lv.target), kTy, span);
			case BOInterval:
				CoreAst.mkExpr(ECall(TCTMethod(lExpr, "rangeTo"), [rExpr]), kTy, span);
			case BOArrow:
				CoreAst.mkExpr(ECall(TCTMethod(lExpr, "to"), [rExpr]), kTy, span);
			case BOSub | BOMul | BOMod | BOLt | BOLtEq | BOGt | BOGtEq | BOAnd | BOOr | BOXor | BOBoolAnd | BOBoolOr | BOShl | BOShr | BOUShr:
				var opL = lExpr;
				var opR = rExpr;
				if (op == BOSub || op == BOMul || op == BOMod || op == BOLt || op == BOLtEq || op == BOGt || op == BOGtEq || op == BOAnd || op == BOOr || op == BOXor || op == BOShl || op == BOShr || op == BOUShr) {
					if (isNullableTType(opL.ty) && !isNullLitExpr(opL)) {
						opL = coerceNullableNumeric(opL, lhs.span);
					}
					if (isNullableTType(opR.ty) && !isNullLitExpr(opR)) {
						opR = coerceNullableNumeric(opR, rhs.span);
					}
				}
				var mapped = mapBinOp(op);
				var finalOp:TBinOp = mapped != null ? mapped : TBAdd;
				CoreAst.mkExpr(EBinary(finalOp, opL, opR), kTy, span);
		};
	}

	static function isNullLitExpr(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull): true;
			case _: false;
		};
	}

	static function isNullableTType(ty:TType<KotlinTyExt>):Bool {
		return switch (ty) {
			case TTyNullable(_): true;
			case _: false;
		};
	}

	public static function isConcreteNonNullIrType(ty:IrType):Bool {
		return switch (unwrapTypeRef(ty)) {
			case TNull(_) | TParam(_) | TError: false;
			case _: true;
		};
	}

	public static function coerceNullableArgToNonNull(
		arg:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var innerTy = switch (arg.ty) {
			case TTyNullable(inner): inner;
			case _: targetTy;
		};
		return switch (innerTy) {
			case TTyArray(_, _):
				CoreAst.mkExpr(EExt(KEElvis(arg, CoreAst.mkExpr(EArrayLit([]), innerTy, span))), targetTy, span);
			case TTyFloat(32, _):
				CoreAst.mkExpr(EExt(KEElvis(arg, CoreAst.mkExpr(ELit(TLFloat("0.0", 32)), CoreAst.floatType(32, FRValue), span))), targetTy, span);
			case TTyFloat(_, _):
				CoreAst.mkExpr(EExt(KEElvis(arg, CoreAst.mkExpr(ELit(TLFloat("0.0", 64)), CoreAst.floatType(64, FRValue), span))), targetTy, span);
			case TTyScalar(TSInt64):
				CoreAst.mkExpr(EExt(KEElvis(arg, CoreAst.mkExpr(ELit(TLInt("0", 64, true)), CoreAst.int64Type(), span))), targetTy, span);
			case TTyScalar(TSInt32) | TTyScalar(TSInt16) | TTyScalar(TSInt8):
				CoreAst.mkExpr(EExt(KEElvis(arg, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span))), targetTy, span);
			case TTyScalar(TSBool):
				CoreAst.mkExpr(EExt(KEElvis(arg, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), span))), targetTy, span);
			case TTyScalar(TSString):
				CoreAst.mkExpr(EExt(KEElvis(arg, CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), span))), targetTy, span);
			case _:
				lowerNotNull(arg, targetTy, span);
		};
	}

	static function coerceNullableNumeric(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.ty) {
			case TTyNullable(TTyScalar(TSInt32) | TTyScalar(TSInt16) | TTyScalar(TSInt8)):
				CoreAst.mkExpr(EExt(KEElvis(expr, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span))), CoreAst.int32Type(), span);
			case TTyNullable(TTyScalar(TSInt64)):
				CoreAst.mkExpr(EExt(KEElvis(expr, CoreAst.mkExpr(ELit(TLInt("0", 64, true)), CoreAst.int64Type(), span))), CoreAst.int64Type(), span);
			case TTyNullable(TTyFloat(32, _)):
				CoreAst.mkExpr(EExt(KEElvis(expr, CoreAst.mkExpr(ELit(TLFloat("0.0", 32)), CoreAst.floatType(32, FRValue), span))), CoreAst.floatType(32, FRValue), span);
			case TTyNullable(TTyFloat(_, _)):
				CoreAst.mkExpr(EExt(KEElvis(expr, CoreAst.mkExpr(ELit(TLFloat("0.0", 64)), CoreAst.floatType(64, FRValue), span))), CoreAst.floatType(64, FRValue), span);
			case _: expr;
		};
	}

	static function isFloatScalarTy(ty:TType<KotlinTyExt>):Bool {
		return switch (ty) {
			case TTyFloat(_, _): true;
			case _: false;
		};
	}

	static function isIntScalarTy(ty:TType<KotlinTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(TSInt32) | TTyScalar(TSInt64) | TTyScalar(TSInt16) | TTyScalar(TSInt8): true;
			case _: false;
		};
	}

	static function isSameIntScalarTy(a:TType<KotlinTyExt>, b:TType<KotlinTyExt>):Bool {
		return switch ([a, b]) {
			case [TTyScalar(TSInt32), TTyScalar(TSInt32)]: true;
			case [TTyScalar(TSInt64), TTyScalar(TSInt64)]: true;
			case [TTyScalar(TSInt16), TTyScalar(TSInt16)]: true;
			case [TTyScalar(TSInt8), TTyScalar(TSInt8)]: true;
			case _: false;
		};
	}

	static function unwrapIntFromFloatCast(
		e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		return switch (e.kind) {
			case ECall(TCTMethod(inner, fn), args) if ((fn == "toFloat" || fn == "toDouble") && args.length == 0):
				isIntScalarTy(inner.ty) ? inner : null;
			case _:
				isIntScalarTy(e.ty) ? e : null;
		};
	}

	static function coerceIntExprToFloat(
		rExpr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		bits:Int,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (rExpr.kind) {
			case ELit(TLInt(raw, _, _)):
				CoreAst.mkExpr(ELit(TLFloat(raw + ".0", bits)), CoreAst.floatType(bits, FRValue), span);
			case _:
				var fn = bits == 32 ? "toFloat" : "toDouble";
				CoreAst.mkExpr(ECall(TCTMethod(rExpr, fn), []), CoreAst.floatType(bits, FRValue), span);
		};
	}

	static function qualifyBareEnumCtor(
		expr:IrExpr,
		peerTy:IrType,
		lowered:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		view:Null<IrView>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (view == null) {
			return lowered;
		}
		var ctorName = switch (expr.kind) {
			case ETypeExpr(name) if (name.indexOf(".") < 0): name;
			case _: null;
		};
		if (ctorName == null) {
			return lowered;
		}
		var enumFull = extractEnumFullNameFromIr(peerTy);
		if (enumFull == null) {
			return lowered;
		}
		var en = view.getEnum(enumFull);
		if (en == null) {
			return lowered;
		}
		var ci = 0;
		while (ci < en.ctors.length) {
			if (en.ctors[ci].name == ctorName) {
				return CoreAst.mkExpr(
					EQualifiedIdent(KotlinNameEscape.escape(en.name), KotlinNameEscape.escape(ctorName)),
					lowered.ty,
					lowered.span
				);
			}
			ci = ci + 1;
		}
		return lowered;
	}

	public static function extractEnumFullNameFromIr(ty:Null<IrType>):Null<String> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TEnum(fullName, _): fullName;
			case TNull(inner): extractEnumFullNameFromIr(inner);
			case TTypedef(_, _, _, target): extractEnumFullNameFromIr(target);
			case TTypeRef(target): extractEnumFullNameFromIr(target);
			case _: null;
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

	public static function isIntTType(ty:TType<KotlinTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
			case _: false;
		};
	}

	public static function coerceExprToFloat(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		bits:Int,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var targetTy = CoreAst.floatType(bits, FRValue);
		return switch (expr.kind) {
			case ELit(TLInt(raw, _, _)):
				CoreAst.mkExpr(ELit(TLFloat(raw + ".0", bits)), targetTy, span);
			case EBlockExpr(stmts, tail) if (tail != null):
				CoreAst.mkExpr(EBlockExpr(stmts, coerceExprToFloat(tail, bits, tail.span)), targetTy, span);
			case ECond(c, t, e):
				CoreAst.mkExpr(ECond(c, coerceExprToFloat(t, bits, t.span), coerceExprToFloat(e, bits, e.span)), targetTy, span);
			case _ if (isIntTType(expr.ty)):
				var fn = bits == 32 ? "toFloat" : "toDouble";
				CoreAst.mkExpr(ECall(TCTMethod(expr, fn), []), targetTy, span);
			case _:
				expr;
		};
	}

	static function shouldCoerceBranchToFloat(
		branchIr:IrExpr,
		branchKotlin:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):Bool {
		if (isIntIrType(branchIr.ty)) {
			return true;
		}
		return switch (branchKotlin.kind) {
			case EBlockExpr(_, tail) if (tail != null && isIntTType(tail.ty)): true;
			case ELit(TLInt(_, _, _)): true;
			case _ if (isIntTType(branchKotlin.ty)): true;
			case _: false;
		};
	}

	static function forceNonNullIfTail(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetTy:TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.kind) {
			case ECond(c, t, e):
				var nt = forceNonNullIfTail(t, targetTy);
				var ne = forceNonNullIfTail(e, targetTy);
				(nt != t || ne != e) ? CoreAst.mkExpr(ECond(c, nt, ne), targetTy, expr.span) : expr;
			case EBlockExpr([SIf(c, [SExpr(thenE, ts)], null, sSpan)], tail):
				var isNullTail = switch (tail.kind) {
					case ELit(TLNull): true;
					case _: false;
				};
				if (isNullTail) {
					var throwExpr = CoreAst.mkExpr(
						EBlockExpr([
							SThrow(
								CoreAst.mkExpr(
									ECall(TCTFreeFunc("IllegalStateException", null), [CoreAst.mkExpr(ELit(TLString("exhaustive")), CoreAst.stringType(), sSpan)]),
									CoreAst.stringType(),
									sSpan
								),
								sSpan
							)
						], null),
						targetTy,
						sSpan
					);
					CoreAst.mkExpr(ECond(c, thenE, throwExpr), targetTy, sSpan);
				} else {
					expr;
				}
			case EBlockExpr(stmts, tail):
				var nTail = tail != null ? forceNonNullIfTail(tail, targetTy) : null;
				(nTail != tail) ? CoreAst.mkExpr(EBlockExpr(stmts, nTail), targetTy, expr.span) : expr;
			case _:
				expr;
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
			var tExpr = lowerExpr(thenBranch);
			var eExpr = lowerExpr(elseBranch);
			var targetIsFloat = isFloatIrType(ty)
				|| (isFloatIrType(thenBranch.ty) && shouldCoerceBranchToFloat(elseBranch, eExpr))
				|| (isFloatIrType(elseBranch.ty) && shouldCoerceBranchToFloat(thenBranch, tExpr));
			if (targetIsFloat) {
				var bits = isFloatIrType(ty) ? floatBitsForType(ty, FRNone)
					: (isFloatIrType(thenBranch.ty) ? floatBitsForType(thenBranch.ty, FRNone)
						: floatBitsForType(elseBranch.ty, FRNone));
				if (shouldCoerceBranchToFloat(thenBranch, tExpr)) {
					tExpr = coerceExprToFloat(tExpr, bits, thenBranch.span);
				}
				if (shouldCoerceBranchToFloat(elseBranch, eExpr)) {
					eExpr = coerceExprToFloat(eExpr, bits, elseBranch.span);
				}
			}
			var isNonNull = switch (ty) {
				case TVoid | TNull(_): false;
				case _: true;
			};
			if (isNonNull) {
				tExpr = forceNonNullIfTail(tExpr, kTy);
				eExpr = forceNonNullIfTail(eExpr, kTy);
			}
			return CoreAst.mkExpr(
				ECond(lowerExpr(cond), tExpr, eExpr),
				kTy,
				span
			);
		}
		var needsThrowFallback = switch (ty) {
			case TVoid | TNull(_): false;
			case _: true;
		};
		if (needsThrowFallback) {
			var throwExpr = CoreAst.mkExpr(
				EBlockExpr([
					SThrow(
						CoreAst.mkExpr(
							ECall(TCTFreeFunc("IllegalStateException", null), [CoreAst.mkExpr(ELit(TLString("exhaustive")), CoreAst.stringType(), span)]),
							CoreAst.stringType(),
							span
						),
						span
					)
				], null),
				kTy,
				span
			);
			return CoreAst.mkExpr(ECond(lowerExpr(cond), lowerExpr(thenBranch), throwExpr), kTy, span);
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
		var loweredTarget = lowerExpr(target);
		var targetTyStr = KotlinPrinterType.printType(loweredTarget.ty);
		if (isNullableIrType(target.ty) || StringTools.endsWith(targetTyStr, "?")) {
			loweredTarget = lowerNotNull(loweredTarget, loweredTarget.ty, target.span);
		}
		var loweredIndex = lowerExpr(index);
		var idxTyStr = KotlinPrinterType.printType(loweredIndex.ty);
		if (idxTyStr == "Int?" || idxTyStr == "Long?") {
			var fallback = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), index.span);
			loweredIndex = CoreAst.mkExpr(EExt(KEElvis(loweredIndex, fallback)), CoreAst.int32Type(), index.span);
		}
		var elem = lowerArrayGet(loweredTarget, loweredIndex, lowerType(ty), span);
		if (isBytesIrType(target.ty) || targetTyStr == "ByteArray" || targetTyStr == "ByteArray?") {
			var asInt = CoreAst.mkExpr(ECall(TCTMethod(elem, "toInt"), []), CoreAst.int32Type(), span);
			var mask = CoreAst.mkExpr(ELit(TLInt("0xFF", 32, true)), CoreAst.int32Type(), span);
			return CoreAst.mkExpr(EBinary(TBBitAnd, asInt, mask), CoreAst.int32Type(), span);
		}
		return elem;
	}

	public static function resolveAnonFieldsForIrType(ty:Null<IrType>, ?view:IrView):Null<Array<IrAnonField>> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TAnon(_, fields):
				fields;
			case TTypedef(_, fullName, _, target):
				var fromTarget = resolveAnonFieldsForIrType(target, view);
				if (fromTarget != null) {
					fromTarget;
				} else if (view != null) {
					var td = view.getTypedef(fullName);
					if (td != null) resolveAnonFieldsForIrType(td.target, view) else null;
				} else null;
			case TTypeRef(target):
				resolveAnonFieldsForIrType(target, view);
			case _:
				null;
		};
	}

	public static function coerceRecordLitToTargetType(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetIrTy:Null<IrType>,
		targetTy:Null<TType<KotlinTyExt>>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		?view:IrView,
		?srcIrTy:Null<IrType>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (targetIrTy == null || targetTy == null) return expr;
		var unwrappedTargetTy = switch (targetTy) {
			case TTyNullable(inner): inner;
			case _: targetTy;
		};
		var unwrappedTargetIrTy = switch (targetIrTy) {
			case TNull(inner): inner;
			case _: targetIrTy;
		};
		var targetName:Null<String> = switch (unwrappedTargetTy) {
			case TTyNamed(_, localName, _): localName;
			case _: null;
		};
		switch (expr.kind) {
			case EArrayLit(elems):
				var elemIrTy:Null<IrType> = switch (unwrapTypeRef(unwrappedTargetIrTy)) {
					case TClass(cn, targs) if ((cn == "Array" || cn == "std.ReadOnlyArray") && targs.length == 1): targs[0];
					case _: null;
				};
				if (elemIrTy != null) {
					var elemTy = lowerType(elemIrTy);
					var changed = false;
					var nextElems:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
					for (el in elems) {
						var ne = coerceRecordLitToTargetType(el, elemIrTy, elemTy, lowerType, view);
						if (ne != el) changed = true;
						nextElems.push(ne);
					}
					if (changed) {
						return CoreAst.mkExpr(EArrayLit(nextElems), targetTy, expr.span);
					}
				}
				return expr;
			case _:
		}
		if (targetName == null) return expr;
		var targetFields = resolveAnonFieldsForIrType(unwrappedTargetIrTy, view);
		return switch (expr.kind) {
			case ERecordLit(rn, rfields) if (rn == targetName || (rn != null && StringTools.startsWith(rn, "AnonStruct_"))):
				var nextFields = rfields;
				var changed = rn != targetName;
				if (targetFields != null) {
					nextFields = [];
					for (rf in rfields) {
						var matchedTy:Null<IrType> = null;
						for (tf in targetFields) {
							if (KotlinNameEscape.escape(tf.name) == rf.name) {
								matchedTy = tf.ty;
								break;
							}
						}
						var val = rf.value;
						if (matchedTy != null) {
							var coercedNested = coerceRecordLitToTargetType(val, matchedTy, lowerType(matchedTy), lowerType, view);
							if (coercedNested != val) {
								val = coercedNested;
								changed = true;
							}
							if (!isNullLitExpr(val) && isConcreteNonNullIrType(matchedTy) && isNullableTType(val.ty)) {
								val = coerceNullableArgToNonNull(val, lowerType(matchedTy), val.span);
								changed = true;
							}
						}
						nextFields.push({name: rf.name, value: val});
					}
				}
				changed ? CoreAst.mkExpr(ERecordLit(targetName, nextFields), targetTy, expr.span) : expr;
			case EBlockExpr(stmts, tail) if (tail != null):
				var nextTail = coerceRecordLitToTargetType(tail, targetIrTy, targetTy, lowerType, view);
				nextTail != tail ? CoreAst.mkExpr(EBlockExpr(stmts, nextTail), targetTy, expr.span) : expr;
			case ECond(cond, thenE, elseE):
				var nextThen = coerceRecordLitToTargetType(thenE, targetIrTy, targetTy, lowerType, view);
				var nextElse = coerceRecordLitToTargetType(elseE, targetIrTy, targetTy, lowerType, view);
				(nextThen != thenE || nextElse != elseE) ? CoreAst.mkExpr(ECond(cond, nextThen, nextElse), targetTy, expr.span) : expr;
			case EExt(KEWhenExpr(subj, branches, elseExpr)):
				var changed = false;
				var nextBranches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
				for (b in branches) {
					var nv = coerceRecordLitToTargetType(b.value, targetIrTy, targetTy, lowerType, view);
					if (nv != b.value) changed = true;
					nextBranches.push({cond: b.cond, value: nv});
				}
				var nextElse = elseExpr != null ? coerceRecordLitToTargetType(elseExpr, targetIrTy, targetTy, lowerType, view) : null;
				if (nextElse != elseExpr) changed = true;
				changed ? CoreAst.mkExpr(EExt(KEWhenExpr(subj, nextBranches, nextElse)), targetTy, expr.span) : expr;
			case EIdent(_) if (srcIrTy != null && targetFields != null):
				var srcLocal:Null<String> = switch (expr.ty) {
					case TTyNamed(_, ln, _): ln;
					case _: null;
				};
				if (srcLocal != null && StringTools.startsWith(srcLocal, "AnonStruct_") && srcLocal != targetName) {
					var srcFields = resolveAnonFieldsForIrType(srcIrTy, view);
					if (srcFields != null && srcFields.length > 0) {
						var allMatch = true;
						for (sf in srcFields) {
							var found = false;
							for (tf in targetFields) {
								if (tf.name == sf.name) {
									found = true;
									break;
								}
							}
							if (!found) {
								allMatch = false;
								break;
							}
						}
						if (allMatch) {
							for (tf in targetFields) {
								if (!tf.isOptional) {
									var found = false;
									for (sf in srcFields) {
										if (sf.name == tf.name) {
											found = true;
											break;
										}
									}
									if (!found) {
										allMatch = false;
										break;
									}
								}
							}
						}
						if (allMatch) {
							var copiedFields:Array<{name:String, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
							for (sf in srcFields) {
								var esc = KotlinNameEscape.escape(sf.name);
								copiedFields.push({name: esc, value: CoreAst.mkExpr(EField(expr, esc), lowerType(sf.ty), expr.span)});
							}
							CoreAst.mkExpr(ERecordLit(targetName, copiedFields), targetTy, expr.span);
						} else expr;
					} else expr;
				} else expr;
			case _:
				expr;
		};
	}

	static var nextArrayCompId:Int = 0;

	static function isArrayCompElem(el:IrExpr):Bool {
		return switch (el.kind) {
			case ERangeFor(_, _, _, _) | EWhile(_, _, _): true;
			case EBlock(stmts) if (stmts.length > 0): isArrayCompElem(stmts[stmts.length - 1]);
			case _: false;
		};
	}

	static function coerceArrayElem(
		el:IrExpr,
		elemIrTy:Null<IrType>,
		targetElemTy:Null<TType<KotlinTyExt>>,
		targetElemName:Null<String>,
		targetStructFields:Null<Array<IrAnonField>>,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var lowered = lowerExpr(el);
		if (targetElemName != null && targetElemTy != null) {
			switch (lowered.kind) {
				case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
					var nextFields = rfields;
					if (targetStructFields != null) {
						nextFields = [];
						for (rf in rfields) {
							var matchedTy:Null<IrType> = null;
							for (tf in targetStructFields) {
								if (KotlinNameEscape.escape(tf.name) == rf.name) {
									matchedTy = tf.ty;
									break;
								}
							}
							var val = rf.value;
							if (matchedTy != null && isFloatIrType(matchedTy) && isIntTType(val.ty)) {
								var bits = floatBitsForType(matchedTy, FRNone);
								val = coerceExprToFloat(val, bits, val.span);
							}
							nextFields.push({name: rf.name, value: val});
						}
					}
					lowered = CoreAst.mkExpr(ERecordLit(targetElemName, nextFields), targetElemTy, lowered.span);
				case _:
			}
		}
		if (elemIrTy != null && !isNullableIrType(elemIrTy) && isNullableIrType(el.ty)) {
			lowered = lowerNotNull(lowered, lowerType(elemIrTy), el.span);
		}
		if (targetElemTy != null && isFloatScalarTy(targetElemTy) && isIntScalarTy(lowered.ty)) {
			var bits = switch (targetElemTy) {
				case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
				case _: activeFloatBits;
			};
			lowered = coerceIntExprToFloat(lowered, bits, lowered.span);
		}
		return lowered;
	}

	static function lowerArrayCompStmt(
		el:IrExpr,
		arrIdent:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		elemIrTy:Null<IrType>,
		targetElemTy:Null<TType<KotlinTyExt>>,
		targetElemName:Null<String>,
		targetStructFields:Null<Array<IrAnonField>>,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		lowerStmt:Null<IrExpr->TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (el.kind) {
			case ERangeFor(iterVar, startExpr, endExpr, body):
				var vName = iterVar.name == "_" ? ("__boring_i_" + (nextArrayCompId++)) : KotlinNameEscape.escape(iterVar.name);
				var bodyStmt = lowerArrayCompStmt(body, arrIdent, elemIrTy, targetElemTy, targetElemName, targetStructFields, lowerExpr, lowerType, lowerStmt);
				var bodyStmts = switch (bodyStmt) {
					case SBlock(ss, _): ss;
					case _: [bodyStmt];
				};
				SForRange(vName, lowerExpr(startExpr), lowerExpr(endExpr), false, bodyStmts, el.span);
			case EWhile(cond, body, isDoWhile):
				var bodyStmt = lowerArrayCompStmt(body, arrIdent, elemIrTy, targetElemTy, targetElemName, targetStructFields, lowerExpr, lowerType, lowerStmt);
				var bodyStmts = switch (bodyStmt) {
					case SBlock(ss, _): ss;
					case _: [bodyStmt];
				};
				if (isDoWhile) SDoWhile(bodyStmts, lowerExpr(cond), el.span) else SWhile(lowerExpr(cond), bodyStmts, el.span);
			case EBlock(stmts):
				var out:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				var si = 0;
				while (si < stmts.length) {
					var s = stmts[si];
					if (si == stmts.length - 1) {
						var tailStmt = lowerArrayCompStmt(s, arrIdent, elemIrTy, targetElemTy, targetElemName, targetStructFields, lowerExpr, lowerType, lowerStmt);
						switch (tailStmt) {
							case SBlock(ss, _):
								for (x in ss) out.push(x);
							case _:
								out.push(tailStmt);
						}
					} else if (lowerStmt != null) {
						out.push(lowerStmt(s));
					} else {
						switch (s.kind) {
							case EVar(v, init):
								var initExpr = init != null ? lowerExpr(init) : null;
								if (initExpr != null && isFloatIrType(v.ty) && (isIntIrType(init.ty) || isIntTType(initExpr.ty))) {
									initExpr = coerceExprToFloat(initExpr, floatBitsForType(v.ty, FRNone), init.span);
								}
								out.push(SLocal(KotlinNameEscape.escape(v.name), lowerType(v.ty), v.isMutable ? TMVar : TMLet, initExpr, s.span));
							case _:
								out.push(SExpr(lowerExpr(s), s.span));
						}
					}
					si = si + 1;
				}
				SBlock(out, el.span);
			case EIf(cond, thenBranch, elseBranch):
				var thenStmt = lowerArrayCompStmt(thenBranch, arrIdent, elemIrTy, targetElemTy, targetElemName, targetStructFields, lowerExpr, lowerType, lowerStmt);
				var thenStmts = switch (thenStmt) {
					case SBlock(ss, _): ss;
					case _: [thenStmt];
				};
				var elseStmts:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>> = null;
				if (elseBranch != null) {
					var es = lowerArrayCompStmt(elseBranch, arrIdent, elemIrTy, targetElemTy, targetElemName, targetStructFields, lowerExpr, lowerType, lowerStmt);
					elseStmts = switch (es) {
						case SBlock(ss, _): ss;
						case _: [es];
					};
				}
				SIf(lowerExpr(cond), thenStmts, elseStmts, el.span);
			case _:
				var lowered = coerceArrayElem(el, elemIrTy, targetElemTy, targetElemName, targetStructFields, lowerExpr, lowerType);
				if (elemIrTy != null && KotlinPrinterType.printType(lowered.ty) == "Unit") {
					SBlock([], el.span);
				} else {
					var addCall = CoreAst.mkExpr(ECall(TCTMethod(arrIdent, "add"), [lowered]), CoreAst.boolType(), el.span);
					SExpr(addCall, el.span);
				}
		};
	}

	public static function lowerArrayDecl(
		elements:Array<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		?view:IrView,
		?lowerStmt:IrExpr->TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var elemIrTy:Null<IrType> = switch (unwrapTypeRef(ty)) {
			case TClass("Array", params) if (params.length == 1): params[0];
			case TClass("List", params) if (params.length == 1): params[0];
			case TClass("MutableList", params) if (params.length == 1): params[0];
			case TAbstract("std.ReadOnlyArray", params, _) if (params.length == 1): params[0];
			case _: null;
		};
		var targetElemTy = elemIrTy != null ? lowerType(elemIrTy) : null;
		var targetElemName:Null<String> = targetElemTy != null ? switch (targetElemTy) {
			case TTyNamed(_, localName, _) if (!StringTools.startsWith(localName, "AnonStruct_")): localName;
			case _: null;
		} : null;
		var targetStructFields = targetElemName != null ? resolveAnonFieldsForIrType(elemIrTy, view) : null;
		var hasComp = false;
		for (el in elements) {
			if (isArrayCompElem(el)) {
				hasComp = true;
				break;
			}
		}
		if (hasComp) {
			var arrName = "__boring_arr_" + (nextArrayCompId++);
			var mutListTy = targetElemTy != null ? CoreAst.arrayType(targetElemTy, false) : kTy;
			var arrIdent = CoreAst.mkExpr(EIdent(arrName), mutListTy, span);
			var stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [
				SLocal(arrName, mutListTy, TMLet, CoreAst.mkExpr(EArrayLit([]), mutListTy, span), span)
			];
			for (el in elements) {
				var st = lowerArrayCompStmt(el, arrIdent, elemIrTy, targetElemTy, targetElemName, targetStructFields, lowerExpr, lowerType, lowerStmt);
				switch (st) {
					case SBlock(ss, _):
						for (x in ss) stmts.push(x);
					case _:
						stmts.push(st);
				}
			}
			return CoreAst.mkExpr(EBlockExpr(stmts, arrIdent), kTy, span);
		}
		var kElems:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var i = 0;
		while (i < elements.length) {
			var el = elements[i];
			var lowered = coerceArrayElem(el, elemIrTy, targetElemTy, targetElemName, targetStructFields, lowerExpr, lowerType);
			if (elemIrTy != null && KotlinPrinterType.printType(lowered.ty) == "Unit") {
				i = i + 1;
				continue;
			}
			kElems.push(lowered);
			i = i + 1;
		}
		return CoreAst.mkExpr(EArrayLit(kElems), kTy, span);
	}

	public static function lowerObjectDecl(
		fields:Array<IrObjectField>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		?view:IrView
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		var targetFields = resolveAnonFieldsForIrType(ty, view);
		var out:Array<{name:String, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var val = lowerExpr(f.expr);
			if (targetFields != null) {
				var matchedTy:Null<IrType> = null;
				for (tf in targetFields) {
					if (tf.name == f.name) {
						matchedTy = tf.ty;
						break;
					}
				}
				if (matchedTy != null) {
					val = coerceRecordLitToTargetType(val, matchedTy, lowerType(matchedTy), lowerType, view);
					if (isFloatIrType(matchedTy) && (isIntIrType(f.expr.ty) || isIntTType(val.ty))) {
						var bits = floatBitsForType(matchedTy, FRNone);
						val = coerceExprToFloat(val, bits, f.expr.span);
					} else if (!isNullLitExpr(val) && isConcreteNonNullIrType(matchedTy) && isNullableTType(val.ty)) {
						val = coerceNullableArgToNonNull(val, lowerType(matchedTy), f.expr.span);
					}
				}
			}
			out.push({name: KotlinNameEscape.escape(f.name), value: val});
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
		ownership:SymbolOwnershipTable,
		?view:IrView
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
			if (view != null && ownerName != "") {
				var ownerCls = view.getClass(ownerName);
				if (ownerCls != null) {
					for (sf in ownerCls.statics) {
						if (sf.name == fieldName && IrView.hasMeta(sf.meta, ":topLevel")) {
							return CoreAst.mkExpr(EIdent(KotlinNameEscape.escape(fieldName)), kTy, span);
						}
					}
				}
			}
			var resolvedOwner = resolveTypeSymbol(ownerName, ownership);
			if (view != null && ownerName != "" && view.getAbstract(ownerName) != null) {
				resolvedOwner = resolvedOwner + "_Impl_";
			}
			var isFnVal = switch (unwrapTypeRef(ty)) {
				case TFn(_, _): true;
				case _: false;
			};
			if (isFnVal && resolvedOwner.length > 0) {
				return CoreAst.mkExpr(EIdent(resolvedOwner + "::" + KotlinNameEscape.escape(fieldName)), kTy, span);
			}
			return CoreAst.mkExpr(EQualifiedIdent(resolvedOwner, KotlinNameEscape.escape(fieldName)), kTy, span);
		}
		var recv = lowerExpr(target);
		var member = KotlinNameEscape.escape(fieldName);
		if ((isArrayIrType(target.ty) || isHashMapIrType(target.ty) || isBytesIrType(target.ty)) && fieldName == "length") {
			member = "size";
		}
		var isRecvNullable = isNullableIrType(target.ty) || isNullableTType(recv.ty) || (view != null && switch (target.kind) {
			case ECall(callee, _): KotlinLowerControlAndDecl.callTargetsWidenedNullableMethod(callee, view);
			case _: false;
		});
		if (isRecvNullable) {
			var nnRecv = lowerNotNull(recv, recv.ty, span);
			return CoreAst.mkExpr(EField(nnRecv, member), kTy, span);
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
		ownership:SymbolOwnershipTable,
		?view:IrView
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
		if (classFullName == "haxe.Exception" || classFullName == "Exception") {
			return CoreAst.mkExpr(ECall(TCTNew("RuntimeException", []), kArgs), kTy, span);
		}
		if (classFullName == "StringBuf" || classFullName == "std.StringBuf") {
			return CoreAst.mkExpr(ECall(TCTNew("StringBuilder", []), kArgs), kTy, span);
		}
		if (classFullName == "haxe.ds.HashMap"
			|| classFullName == "HashMap"
			|| classFullName == "std.HashMap"
			|| classFullName == "haxe.ds.Map"
			|| classFullName == "Map"
			|| classFullName == "std.Map"
			|| classFullName == "haxe.ds.StringMap"
			|| classFullName == "haxe.ds.IntMap"
			|| classFullName == "StringMap"
			|| classFullName == "IntMap") {
			var mapTypeArgs = kTypeArgs;
			if ((classFullName == "haxe.ds.StringMap" || classFullName == "StringMap") && mapTypeArgs.length == 1) {
				mapTypeArgs = [CoreAst.stringType(), mapTypeArgs[0]];
			} else if ((classFullName == "haxe.ds.IntMap" || classFullName == "IntMap") && mapTypeArgs.length == 1) {
				mapTypeArgs = [CoreAst.int32Type(), mapTypeArgs[0]];
			}
			return CoreAst.mkExpr(ECall(TCTNew("HashMap", mapTypeArgs), kArgs), kTy, span);
		}
		if (kArgs.length == 0
			&& (classFullName == "std.SortedMap"
				|| classFullName == "SortedMap"
				|| classFullName == "runtime.SortedMapTable"
				|| classFullName == "SortedMapTable")) {
			return CoreAst.mkExpr(ECall(TCTNew("SortedMapTable", []), [
				CoreAst.mkExpr(ECall(TCTFreeFunc("mutableListOf", null), []), kTy, span),
				CoreAst.mkExpr(ECall(TCTFreeFunc("mutableListOf", null), []), kTy, span)
			]), kTy, span);
		}
		if (classFullName == "haxe.io.BytesBuffer" || classFullName == "BytesBuffer" || classFullName == "std.BytesBuffer") {
			return CoreAst.mkExpr(ECall(TCTNew("BytesBuffer", []), kArgs), kTy, span);
		}
		var mappedName = resolveTypeSymbol(classFullName, ownership);
		if (view != null) {
			var cls = view.getClass(classFullName);
			if (cls != null) {
				var ctorParams:Array<{name:String, ty:IrType, fieldTy:IrType}> = [];
				var paramHasDefault:Array<Bool> = [];
				var isDataClass = IrView.hasMeta(cls.meta, "dataClass") || IrView.hasMeta(cls.meta, ":dataClass");
				if (cls.ctor != null) {
					switch (cls.ctor.kind) {
						case IFKMethod(ctorFunc):
							var pi = 0;
							while (pi < ctorFunc.args.length) {
								var pa = ctorFunc.args[pi];
								var matchedFieldTy:IrType = pa.ty;
								var hasDef = false;
								var fi = 0;
								while (fi < cls.fields.length) {
									if (cls.fields[fi].name == pa.name) {
										matchedFieldTy = cls.fields[fi].ty;
										if (cls.fields[fi].init != null) {
											hasDef = true;
										}
										break;
									}
									fi = fi + 1;
								}
								if (isDataClass && !isNullableIrType(matchedFieldTy) && isNullableIrType(pa.ty)) {
									hasDef = true;
								}
								ctorParams.push({name: pa.name, ty: pa.ty, fieldTy: matchedFieldTy});
								paramHasDefault.push(hasDef);
								pi = pi + 1;
							}
						case IFKVar(_, _):
					}
				}
				if (ctorParams.length == 0) {
					var fi = 0;
					while (fi < cls.fields.length) {
						var fl = cls.fields[fi];
						if (!fl.isStatic && !fl.isExtern) {
							switch (fl.kind) {
								case IFKVar(_, _):
									ctorParams.push({name: fl.name, ty: fl.ty, fieldTy: fl.ty});
									paramHasDefault.push(fl.init != null);
								case IFKMethod(_):
							}
						}
						fi = fi + 1;
					}
				}
				var skippedAnyNull = false;
				var runtimeNullableDefaults:Array<Int> = [];
				var ai = 0;
				while (ai < kArgs.length && ai < ctorParams.length) {
					var paramTy = ctorParams[ai].fieldTy;
					var ctorArgTy = ctorParams[ai].ty;
					var acceptsNullAtKotlinCtor = !isDataClass && isNullableIrType(ctorArgTy);
					if (isFloatIrType(paramTy) && ai < args.length && isIntIrType(args[ai].ty)) {
						var bits = floatBitsForType(paramTy, FRNone);
						kArgs[ai] = switch (kArgs[ai].kind) {
							case ELit(TLInt(raw, _, _)):
								CoreAst.mkExpr(ELit(TLFloat(raw + ".0", bits)), CoreAst.floatType(bits, FRValue), args[ai].span);
							case _:
								var fn = bits == 32 ? "toFloat" : "toDouble";
								CoreAst.mkExpr(ECall(TCTMethod(kArgs[ai], fn), []), CoreAst.floatType(bits, FRValue), args[ai].span);
						};
					}
					if (!acceptsNullAtKotlinCtor) {
						var isNullLit = switch (kArgs[ai].kind) {
							case ELit(TLNull): true;
							case _: false;
						};
						if (isNullLit && !isNullableIrType(paramTy) && paramHasDefault[ai]) {
							skippedAnyNull = true;
						} else if (!isNullLit && isConcreteNonNullIrType(paramTy) && isNullableTType(kArgs[ai].ty)) {
							if (paramHasDefault[ai]) {
								runtimeNullableDefaults.push(ai);
							} else {
								kArgs[ai] = coerceNullableArgToNonNull(kArgs[ai], lowerType(paramTy), args[ai].span);
							}
						}
					}
					ai = ai + 1;
				}
				if (runtimeNullableDefaults.length > 0 && runtimeNullableDefaults.length <= 4) {
					var stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
					var boundArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
					var isOptDefault = new Map<Int, Bool>();
					for (idx in runtimeNullableDefaults) {
						isOptDefault.set(idx, true);
					}
					var bi = 0;
					while (bi < kArgs.length && bi < ctorParams.length) {
						var rawArg = kArgs[bi];
						var isNullLit = switch (rawArg.kind) {
							case ELit(TLNull): true;
							case _: false;
						};
						var isSimple = switch (rawArg.kind) {
							case EIdent(_) | ELit(_): true;
							case _: false;
						};
						if (isNullLit && !isNullableIrType(ctorParams[bi].fieldTy) && paramHasDefault[bi] && !(!isDataClass && isNullableIrType(ctorParams[bi].ty))) {
							boundArgs.push(rawArg);
						} else if (isOptDefault.exists(bi) || !isSimple) {
							var tmpName = "__opt_arg_" + bi;
							stmts.push(SLocal(tmpName, rawArg.ty, TMFinal, rawArg, rawArg.span));
							boundArgs.push(CoreAst.mkExpr(EIdent(tmpName), rawArg.ty, rawArg.span));
						} else {
							boundArgs.push(rawArg);
						}
						bi = bi + 1;
					}
					var buildCall = function(omitted:Map<Int, Bool>):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
						var labeled:Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
						var li = 0;
						while (li < boundArgs.length && li < ctorParams.length) {
							var isNullLit = switch (boundArgs[li].kind) {
								case ELit(TLNull): true;
								case _: false;
							};
							var acceptsNull = !isDataClass && isNullableIrType(ctorParams[li].ty);
							if ((!acceptsNull && isNullLit && !isNullableIrType(ctorParams[li].fieldTy) && paramHasDefault[li]) || omitted.exists(li)) {
								li = li + 1;
								continue;
							}
							var v = boundArgs[li];
							if (isOptDefault.exists(li)) {
								v = CoreAst.mkExpr(v.kind, lowerType(ctorParams[li].fieldTy), v.span);
							}
							labeled.push({
								label: KotlinNameEscape.escape(ctorParams[li].name),
								value: v
							});
							li = li + 1;
						}
						return lowerLabeledCall(null, mappedName, labeled, kTy, span);
					};
					var buildTree:Int->Map<Int, Bool>->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = null;
					buildTree = function(depth:Int, omitted:Map<Int, Bool>):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
						if (depth >= runtimeNullableDefaults.length) {
							return buildCall(omitted);
						}
						var idx = runtimeNullableDefaults[depth];
						var omittedWith = new Map<Int, Bool>();
						for (k in omitted.keys()) {
							omittedWith.set(k, true);
						}
						omittedWith.set(idx, true);
						var cond = CoreAst.mkExpr(EBinary(TBEq, boundArgs[idx], CoreAst.mkExpr(ELit(TLNull), boundArgs[idx].ty, boundArgs[idx].span)), CoreAst.boolType(), boundArgs[idx].span);
						return CoreAst.mkExpr(ECond(cond, buildTree(depth + 1, omittedWith), buildTree(depth + 1, omitted)), kTy, span);
					};
					var treeExpr = buildTree(0, new Map<Int, Bool>());
					return CoreAst.mkExpr(EBlockExpr(stmts, treeExpr), kTy, span);
				} else if (runtimeNullableDefaults.length > 4) {
					for (idx in runtimeNullableDefaults) {
						kArgs[idx] = coerceNullableArgToNonNull(kArgs[idx], lowerType(ctorParams[idx].fieldTy), args[idx].span);
					}
				}
				if (skippedAnyNull) {
					var labeled:Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
					var li = 0;
					while (li < kArgs.length && li < ctorParams.length) {
						var isNullLit = switch (kArgs[li].kind) {
							case ELit(TLNull): true;
							case _: false;
						};
						var acceptsNull = !isDataClass && isNullableIrType(ctorParams[li].ty);
						if (!acceptsNull && isNullLit && !isNullableIrType(ctorParams[li].fieldTy) && paramHasDefault[li]) {
							li = li + 1;
							continue;
						}
						labeled.push({
							label: KotlinNameEscape.escape(ctorParams[li].name),
							value: kArgs[li]
						});
						li = li + 1;
					}
					return lowerLabeledCall(null, mappedName, labeled, kTy, span);
				}
			}
		}
		return CoreAst.mkExpr(ECall(TCTNew(mappedName, kTypeArgs), kArgs), kTy, span);
	}

	public static function lowerCall(
		callee:IrExpr,
		args:Array<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		ownership:SymbolOwnershipTable,
		?view:IrView
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		if (isVmOnlyIntrinsicCall(callee) != null) {
			return CoreAst.mkExpr(EIdent("Unit"), CoreAst.unitType(), span);
		}
		if (isPanicCall(callee)) {
			var msgExpr = args.length > 0
				? lowerExpr(args[0])
				: CoreAst.mkExpr(ELit(TLString("panic")), CoreAst.stringType(), span);
			var exExpr = CoreAst.mkExpr(
				ECall(TCTNew("RuntimeException", []), [msgExpr]),
				CoreAst.namedType("haxe.Exception", "RuntimeException", []),
				span
			);
			return CoreAst.mkExpr(EBlockExpr([SThrow(exExpr, span)], CoreAst.mkExpr(EIdent("Unit"), CoreAst.unitType(), span)), kTy, span);
		}
		switch (callee.kind) {
			case ETypeExpr("Err") if (args.length == 1):
				return CoreAst.mkExpr(
					ECall(TCTFreeFunc("BoringResult.Err", null), [lowerExpr(args[0])]),
					kTy,
					span
				);
			case ELocal(v) if (v.name == "Err" && args.length == 1):
				return CoreAst.mkExpr(
					ECall(TCTFreeFunc("BoringResult.Err", null), [lowerExpr(args[0])]),
					kTy,
					span
				);
			case _:
		}
		var inoutMask = resolveInoutMask(callee, args, view);
		var hasInoutArg = false;
		var ci = 0;
		while (ci < args.length && ci < inoutMask.length) {
			if (inoutMask[ci]) {
				hasInoutArg = true;
			}
			ci = ci + 1;
		}
		if (hasInoutArg) {
			var callId = inoutCallSeq;
			inoutCallSeq = inoutCallSeq + 1;
			var preamble:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
			var writebacks:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
			var boxedArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
			var ai = 0;
			while (ai < args.length) {
				var a = args[ai];
				var isInoutParam = ai < inoutMask.length && inoutMask[ai];
				if (isInoutParam) {
					var unwrapped = unwrapIrMeta(a);
					if (isInoutPassThrough(unwrapped)) {
						switch (unwrapped.kind) {
							case ELocal(v):
								var elemTy = lowerType(v.ty);
								boxedArgs.push(CoreAst.mkExpr(EIdent(KotlinNameEscape.escape(v.name)), inoutSlotType(elemTy), a.span));
							case _:
								boxedArgs.push(lowerExpr(a));
						}
					} else {
						var slotName = "_io_" + Std.string(callId) + "_" + Std.string(ai);
						var elemTy = lowerType(a.ty);
						var slotTy = inoutSlotType(elemTy);
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), a.span);
						var initExpr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>;
						var wbLhs:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = null;
						switch (unwrapped.kind) {
							case EArray(arrExpr, idxExpr):
								var arrTmp = "_io_arr_" + Std.string(callId) + "_" + Std.string(ai);
								var idxTmp = "_io_idx_" + Std.string(callId) + "_" + Std.string(ai);
								var arrTy = lowerType(arrExpr.ty);
								var idxTy = lowerType(idxExpr.ty);
								var arrIdent = CoreAst.mkExpr(EIdent(arrTmp), arrTy, arrExpr.span);
								var idxIdent = CoreAst.mkExpr(EIdent(idxTmp), idxTy, idxExpr.span);
								preamble.push(SLocal(arrTmp, arrTy, TMFinal, lowerExpr(arrExpr), arrExpr.span));
								preamble.push(SLocal(idxTmp, idxTy, TMFinal, lowerExpr(idxExpr), idxExpr.span));
								initExpr = CoreAst.mkExpr(EExt(KEArrayGet(arrIdent, idxIdent)), elemTy, a.span);
								wbLhs = CoreAst.mkExpr(EExt(KEArrayGet(arrIdent, idxIdent)), elemTy, a.span);
							case EField(objExpr, fieldName, false):
								var objTmp = "_io_obj_" + Std.string(callId) + "_" + Std.string(ai);
								var objTy = lowerType(objExpr.ty);
								var objIdent = CoreAst.mkExpr(EIdent(objTmp), objTy, objExpr.span);
								var escField = KotlinNameEscape.escape(fieldName);
								preamble.push(SLocal(objTmp, objTy, TMFinal, lowerExpr(objExpr), objExpr.span));
								initExpr = CoreAst.mkExpr(EField(objIdent, escField), elemTy, a.span);
								wbLhs = CoreAst.mkExpr(EField(objIdent, escField), elemTy, a.span);
							case ELocal(lv):
								initExpr = lowerExpr(unwrapped);
								wbLhs = CoreAst.mkExpr(EIdent(KotlinNameEscape.escape(lv.name)), elemTy, a.span);
							case _:
								initExpr = lowerExpr(unwrapped);
						}
						var boxExpr = CoreAst.mkExpr(ECall(TCTFreeFunc("arrayOf", null), [initExpr]), slotTy, a.span);
						preamble.push(SLocal(slotName, slotTy, TMFinal, boxExpr, a.span));
						var slotIdent = CoreAst.mkExpr(EIdent(slotName), slotTy, a.span);
						boxedArgs.push(slotIdent);
						if (wbLhs != null) {
							var slotRead = CoreAst.mkExpr(EExt(KEArrayGet(slotIdent, zero)), elemTy, a.span);
							writebacks.push(SAssign(wbLhs, null, slotRead, a.span));
						}
					}
				} else {
					boxedArgs.push(lowerExpr(a));
				}
				ai = ai + 1;
			}
			var rawCall = dispatchLowerCall(callee, boxedArgs, args, kTy, span, lowerExpr, lowerType, ownership, view);
			if (preamble.length == 0 && writebacks.length == 0) {
				return rawCall;
			}
			var isUnitRet = switch (kTy) {
				case TTyScalar(TSVoid) | TTyScalar(TSUnit): true;
				case _: false;
			};
			if (isUnitRet) {
				preamble.push(SExpr(rawCall, span));
				for (wb in writebacks) {
					preamble.push(wb);
				}
				return CoreAst.mkExpr(EBlockExpr(preamble, CoreAst.mkExpr(EIdent("Unit"), CoreAst.unitType(), span)), kTy, span);
			}
			var resTmp = "_io_res_" + Std.string(callId);
			preamble.push(SLocal(resTmp, kTy, TMFinal, rawCall, span));
			for (wb in writebacks) {
				preamble.push(wb);
			}
			return CoreAst.mkExpr(EBlockExpr(preamble, CoreAst.mkExpr(EIdent(resTmp), kTy, span)), kTy, span);
		}
		var kArgs = lowerArgList(args, lowerExpr);
		var fnArgsMeta:Null<Array<bir.IrTypes.IrFnArg>> = switch (unwrapTypeRef(callee.ty)) {
			case TFn(fnArgs, _): fnArgs;
			case _: null;
		};
		// Coerce Int arguments to Double/Float when callee signature expects floating point.
		if (fnArgsMeta == null && view != null) {
			switch (callee.kind) {
				case EField({kind: ETypeExpr(enFull)}, ctorName, true):
					var en = view.getEnum(enFull);
					if (en != null) {
						for (ct in en.ctors) {
							if (ct.name == ctorName) {
								fnArgsMeta = [for (a in ct.args) {name: a.name, ty: a.ty, isOptional: a.isOptional}];
								break;
							}
						}
					}
				case _:
			}
		}
		if (fnArgsMeta != null) {
			var ai = 0;
			while (ai < kArgs.length && ai < fnArgsMeta.length) {
				var paramTy = fnArgsMeta[ai].ty;
				if (isFloatIrType(paramTy) && ai < args.length && isIntIrType(args[ai].ty)) {
					var bits = floatBitsForType(paramTy, FRNone);
					kArgs[ai] = switch (kArgs[ai].kind) {
						case ELit(TLInt(raw, _, _)):
							CoreAst.mkExpr(ELit(TLFloat(raw + ".0", bits)), CoreAst.floatType(bits, FRValue), args[ai].span);
						case _:
							var fn = bits == 32 ? "toFloat" : "toDouble";
							CoreAst.mkExpr(ECall(TCTMethod(kArgs[ai], fn), []), CoreAst.floatType(bits, FRValue), args[ai].span);
					};
				} else if (ai < args.length && !isNullLitExpr(kArgs[ai]) && isConcreteNonNullIrType(paramTy) && isNullableTType(kArgs[ai].ty)) {
					kArgs[ai] = coerceNullableArgToNonNull(kArgs[ai], lowerType(paramTy), args[ai].span);
				}
				if (ai < args.length && !isNullLitExpr(kArgs[ai])) {
					kArgs[ai] = coerceRecordLitToTargetType(kArgs[ai], paramTy, lowerType(paramTy), lowerType, view, args[ai].ty);
				}
				ai = ai + 1;
			}
		}
		return dispatchLowerCall(callee, kArgs, args, kTy, span, lowerExpr, lowerType, ownership, view);
	}

	static function dispatchLowerCall(
		callee:IrExpr,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		args:Array<IrExpr>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		ownership:SymbolOwnershipTable,
		?view:IrView
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (callee.kind) {
			case EField(target, fieldName, isStatic):
				if (isStatic) {
					var typeName = switch (target.kind) {
						case ETypeExpr(fullName): fullName;
						case _: "";
					};
					lowerStaticCall(typeName, fieldName, kArgs, args, kTy, span, lowerType, ownership, view);
				} else {
					var recv = lowerExpr(target);
					if (isNullableIrType(target.ty)) {
						recv = lowerNotNull(recv, recv.ty, target.span);
					}
					var isIntrinsicRecv = isArrayIrType(target.ty)
						|| isStringIrType(target.ty)
						|| isStringBufIrType(target.ty)
						|| isHashMapIrType(target.ty)
						|| isBytesIrType(target.ty);
					var isNullableFnField = !isIntrinsicRecv && switch (callee.ty) {
						case TNull(TFn(_, _)): true;
						case _: false;
					};
					if (isNullableFnField) {
						var fieldExpr = CoreAst.mkExpr(EField(recv, KotlinNameEscape.escape(fieldName)), lowerType(callee.ty), callee.span);
						CoreAst.mkExpr(ECall(TCTClosure(fieldExpr), kArgs), kTy, span);
					} else {
						lowerInstanceCall(target.ty, recv, fieldName, kArgs, args, kTy, span, lowerType, view);
					}
				}
			case ETypeExpr(fullName):
				if ((fullName == "haxe.io.Path.withoutDirectory" || fullName == "Path.withoutDirectory") && kArgs.length == 1) {
					var normArg = CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "replace"), [
						CoreAst.mkExpr(ELit(TLChar(92)), CoreAst.charType(), span),
						CoreAst.mkExpr(ELit(TLChar(47)), CoreAst.charType(), span)
					]), CoreAst.stringType(), span);
					return CoreAst.mkExpr(ECall(TCTMethod(normArg, "substringAfterLast"), [
						CoreAst.mkExpr(ELit(TLChar(47)), CoreAst.charType(), span)
					]), CoreAst.stringType(), span);
				}
				var resolved = resolveCallSymbol(fullName, ownership);
				if (resolved.name == "mapBuilder" || resolved.name == "setBuilder") {
					var bi = 0;
					while (bi < args.length && bi < kArgs.length) {
						switch (args[bi].kind) {
							case ETypeExpr(fnName):
								var fnRes = resolveCallSymbol(fnName, ownership);
								kArgs[bi] = CoreAst.mkExpr(EIdent("::" + fnRes.name), kArgs[bi].ty, args[bi].span);
							case _:
						}
						bi = bi + 1;
					}
				}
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
		var view = callbacks.view;
		return switch (expr.kind) {
			case EConst(c):
				lowerConst(c, expr.ty, expr.floatRole, expr.span, lType);
			case ELocal(v):
				if (isInoutVar(v)) {
					inoutSlotRead(v.name, lType(expr.ty), expr.span);
				} else {
					lowerIdent(v.name, expr.ty, expr.span, lType);
				}
			case ETypeExpr(fullName):
				var resolved = resolveTypeSymbol(fullName, ownership);
				CoreAst.mkExpr(EIdent(resolved), lType(expr.ty), expr.span);
			case EUnOp(op, isPostfix, operand):
				lowerUnOp(op, isPostfix, operand, expr.ty, expr.span, lExpr, lType);
			case EBinOp(op, lhs, rhs):
				var resBin = lowerBinOp(op, lhs, rhs, expr.ty, expr.span, lExpr, lType, view);
				if (op == BOEq || op == BONotEq) {
					var lShort = switch (lhs.ty) { case TInt(16): true; case _: false; };
					var lByte = switch (lhs.ty) { case TInt(8): true; case _: false; };
					var rIntLit = switch (rhs.kind) { case EConst(ICInt(_)): true; case _: false; };
					if ((lShort || lByte) && rIntLit) {
						var convName = lShort ? "toShort" : "toByte";
						switch (resBin.kind) {
							case EBinary(kOp, kL, kR):
								var rConv = CoreAst.mkExpr(ECall(TCTMethod(kR, convName), []), lType(lhs.ty), rhs.span);
								resBin = CoreAst.mkExpr(EBinary(kOp, kL, rConv), lType(expr.ty), expr.span);
							case _:
						}
					}
				}
				resBin;
			case ECast(inner, targetTy, castKind):
				lowerCast(inner, targetTy, castKind, expr.span, lExpr, lType);
			case ECall(callee, args):
				lowerCall(callee, args, expr.ty, expr.span, lExpr, lType, ownership, view);
			case ENew(classFullName, typeParams, args):
				lowerNew(classFullName, typeParams, args, expr.ty, expr.span, lExpr, lType, ownership, view);
			case EField(target, fieldName, isStatic):
				lowerField(target, fieldName, isStatic, expr.ty, expr.span, lExpr, lType, ownership, view);
			case EArray(target, index):
				lowerArray(target, index, expr.ty, expr.span, lExpr, lType);
			case EArrayDecl(elements):
				lowerArrayDecl(elements, expr.ty, expr.span, lExpr, lType, view, callbacks.lowerStmt);
			case EObjectDecl(_, fields):
				lowerObjectDecl(fields, expr.ty, expr.span, lExpr, lType, view);
			case EIf(cond, thenBranch, elseBranch):
				lowerCond(cond, thenBranch, elseBranch, expr.ty, expr.span, lExpr, lType);
			case ESwitch(subject, cases, defaultBody, _):
				lowerSwitchExpr(subject, cases, defaultBody, expr.ty, expr.span, lExpr, lType, view);
			case EMeta(meta, inner):
				if (meta.name == "drop_local") {
					CoreAst.mkExpr(EIdent("Unit"), CoreAst.unitType(), expr.span);
				} else if (meta.name == "move_local") {
					switch (inner.ty) {
						case TVoid:
							CoreAst.mkExpr(EIdent("Unit"), CoreAst.unitType(), expr.span);
						case _:
							lExpr(inner);
					}
				} else {
					lExpr(inner);
				}
			case EEnumIndex(inner):
				var constIdx = extractEnumIndexInt(inner);
				if (constIdx != null) {
					CoreAst.mkExpr(ELit(TLInt(Std.string(constIdx), 32, true)), CoreAst.int32Type(), expr.span);
				} else {
					CoreAst.mkExpr(EField(lExpr(inner), "ordinal"), CoreAst.int32Type(), expr.span);
				}
			case EEnumParameter(inner, enumName, ctorName, paramIndex):
				if (enumName == "BoringResult" || enumName == "std.Result" || enumName == "Result" || enumName == "bir.IrTypes.BirResult") {
					var isErr = ctorName == "Err" || ctorName == "err" || (ctorName == "" && paramIndex == 1);
					var variantName = isErr ? "BoringResult.Err" : "BoringResult.Ok";
					var fieldName = isErr ? "error" : "value";
					var resTy = lType(expr.ty);
					var castVariant = CoreAst.mkExpr(
						ECast(lExpr(inner), CoreAst.namedType(variantName, variantName, [CoreAst.namedType("Any", "*", [])]), TCDowncast),
						CoreAst.namedType(variantName, variantName, [CoreAst.namedType("Any", "*", [])]),
						expr.span
					);
					var fieldExpr = CoreAst.mkExpr(EField(castVariant, fieldName), CoreAst.namedType("Any?", "Any?", []), expr.span);
					CoreAst.mkExpr(ECast(fieldExpr, resTy, TCDowncast), resTy, expr.span);
				} else if (enumName == "Option" || enumName == "std.Option") {
					var resTy = lType(expr.ty);
					var variantTy = CoreAst.namedType("Option.Some", "Option.Some", [resTy]);
					var castVariant = CoreAst.mkExpr(ECast(lExpr(inner), variantTy, TCDowncast), variantTy, expr.span);
					CoreAst.mkExpr(ECall(TCTMethod(castVariant, "component1"), []), resTy, expr.span);
				} else {
					var recvExpr = lExpr(inner);
					var enDef = view != null ? view.getEnum(enumName) : null;
					var dot = enumName.lastIndexOf(".");
					var enumLocal = enDef != null ? KotlinNameEscape.escape(enDef.name) : (dot >= 0 ? KotlinNameEscape.escape(enumName.substr(dot + 1)) : KotlinNameEscape.escape(enumName));
					var ctorEsc = KotlinNameEscape.escape(ctorName);
					if (enumLocal.length > 0 && ctorEsc.length > 0) {
						var variantFull = enumName + "." + ctorName;
						var variantLocal = enumLocal + "." + ctorEsc;
						var starArgs:Array<TType<KotlinTyExt>> = [];
						if (enDef != null && enDef.typeParams.length > 0) {
							var sti = 0;
							while (sti < enDef.typeParams.length) {
								starArgs.push(CoreAst.namedType("Any", "*", []));
								sti = sti + 1;
							}
						}
						var variantTy = CoreAst.namedType(variantFull, variantLocal, starArgs);
						recvExpr = CoreAst.mkExpr(ECast(recvExpr, variantTy, TCDowncast), variantTy, expr.span);
					}
					var compTy = lType(expr.ty);
					var compExpr = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "component" + Std.string(paramIndex + 1)), []), compTy, expr.span);
					if (enDef != null && enDef.typeParams.length > 0) {
						CoreAst.mkExpr(ECast(compExpr, compTy, TCDowncast), compTy, expr.span);
					} else {
						compExpr;
					}
				}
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
				var body:TLambdaBody<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = if (func.body == null) {
					TLBBlock([]);
				} else {
					switch (func.body.kind) {
						case EReturn(inner) if (inner != null):
							TLBExpr(coerceRecordLitToTargetType(lExpr(inner), func.retTy, retTy, lType, view));
						case EBlock(stmts) if (stmts.length == 1):
							switch (stmts[0].kind) {
								case EReturn(inner) if (inner != null):
									TLBExpr(coerceRecordLitToTargetType(lExpr(inner), func.retTy, retTy, lType, view));
								case _:
									var isUnitRet = switch (retTy) {
										case TTyScalar(TSUnit): true;
										case _: false;
									};
									var loweredOne = coerceRecordLitToTargetType(lExpr(stmts[0]), func.retTy, retTy, lType, view);
									switch (loweredOne.kind) {
										case EBlockExpr(innerStmts, _) if (isUnitRet):
											TLBBlock(innerStmts);
										case _:
											TLBExpr(loweredOne);
									}
							}
						case EBlock(stmts) if (stmts.length > 1):
							var bodyStmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
							var si = 0;
							while (si < stmts.length - 1) {
								if (callbacks.lowerStmt != null) {
									bodyStmts.push(callbacks.lowerStmt(stmts[si]));
								} else {
									bodyStmts.push(SExpr(lExpr(stmts[si]), stmts[si].span));
								}
								si = si + 1;
							}
							var lastStmt = stmts[stmts.length - 1];
							switch (lastStmt.kind) {
								case EReturn(inner) if (inner != null):
									bodyStmts.push(SExpr(coerceRecordLitToTargetType(lExpr(inner), func.retTy, retTy, lType, view), lastStmt.span));
								case _:
									var loweredLast = if (callbacks.lowerStmt != null) {
										callbacks.lowerStmt(lastStmt);
									} else {
										SExpr(lExpr(lastStmt), lastStmt.span);
									};
									loweredLast = switch (loweredLast) {
										case SExpr(e, sp): SExpr(coerceRecordLitToTargetType(e, func.retTy, retTy, lType, view), sp);
										case _: loweredLast;
									};
									bodyStmts.push(loweredLast);
							}
							TLBBlock(bodyStmts);
						case _:
							var isUnitRet = switch (retTy) {
								case TTyScalar(TSUnit): true;
								case _: false;
							};
							var loweredBody = lExpr(func.body);
							switch (loweredBody.kind) {
								case EBlockExpr(innerStmts, _) if (isUnitRet):
									TLBBlock(innerStmts);
								case _:
									TLBExpr(loweredBody);
							}
					}
				};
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
						if (callbacks.lowerStmt != null) {
							bodyStmts.push(callbacks.lowerStmt(stmts[i]));
						} else {
							bodyStmts.push(SExpr(lExpr(stmts[i]), stmts[i].span));
						}
						i = i + 1;
					}
					var lastIr = stmts[stmts.length - 1];
					switch (lastIr.kind) {
						case EReturn(retVal):
							bodyStmts.push(SReturn(retVal != null ? lExpr(retVal) : null, lastIr.span));
							CoreAst.mkExpr(EBlockExpr(bodyStmts, null), lType(expr.ty), expr.span);
						case EThrow(errVal):
							bodyStmts.push(SThrow(lExpr(errVal), lastIr.span));
							CoreAst.mkExpr(EBlockExpr(bodyStmts, null), lType(expr.ty), expr.span);
						case _:
							var tail = lExpr(lastIr);
							CoreAst.mkExpr(EBlockExpr(bodyStmts, tail), lType(expr.ty), expr.span);
					}
				}
			case EVar(v, init):
				var initExpr = init != null ? lExpr(init) : null;
				if (initExpr != null && isFloatIrType(v.ty) && (isIntIrType(init.ty) || isIntTType(initExpr.ty))) {
					initExpr = coerceExprToFloat(initExpr, floatBitsForType(v.ty, FRNone), init.span);
				}
				CoreAst.mkExpr(
					EBlockExpr(
						[SLocal(KotlinNameEscape.escape(v.name), lType(v.ty), v.isMutable ? TMVar : TMLet, initExpr, expr.span)],
						null
					),
					lType(expr.ty),
					expr.span
				);
			case EReturn(retVal):
				CoreAst.mkExpr(EBlockExpr([SReturn(retVal != null ? lExpr(retVal) : null, expr.span)], null), lType(expr.ty), expr.span);
			case EThrow(errVal):
				CoreAst.mkExpr(EBlockExpr([SThrow(lExpr(errVal), expr.span)], null), lType(expr.ty), expr.span);
			case ETry(_, _):
				if (callbacks.lowerStmt != null) {
					CoreAst.mkExpr(EBlockExpr([callbacks.lowerStmt(expr)], null), lType(expr.ty), expr.span);
				} else {
					CoreAst.mkExpr(EIdent("Unit"), lType(expr.ty), expr.span);
				}
			case ERangeFor(_, _, _, _) | EWhile(_, _, _) | EBreak | EContinue:
				if (callbacks.lowerStmt != null) {
					CoreAst.mkExpr(
						EBlockExpr([callbacks.lowerStmt(expr)], CoreAst.mkExpr(EIdent("Unit"), CoreAst.unitType(), expr.span)),
						lType(expr.ty),
						expr.span
					);
				} else {
					CoreAst.mkExpr(EIdent("Unit"), lType(expr.ty), expr.span);
				}
		};
	}

	static var nextSwitchTempId:Int = 0;

	public static function unwrapEnumIndexInner(subject:IrExpr):Null<IrExpr> {
		return switch (subject.kind) {
			case EEnumIndex(inner): inner;
			case EMeta(_, mInner): unwrapEnumIndexInner(mInner);
			case _: null;
		};
	}

	public static function isSimpleEnumScrutinee(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case ELocal(_): true;
			case EMeta(_, inner): isSimpleEnumScrutinee(inner);
			case _: false;
		};
	}

	public static function freshSwitchTempVar(template:IrExpr):IrVar {
		var idx = nextSwitchTempId;
		nextSwitchTempId = nextSwitchTempId + 1;
		return {
			id: -1000000 - idx,
			name: "_subj_" + Std.string(idx),
			ty: template.ty,
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: template.floatRole,
			useMode: template.useMode,
			span: template.span
		};
	}

	static function sameIrBinOp(a:IrBinOp, b:IrBinOp):Bool {
		return switch ([a, b]) {
			case [BOAdd, BOAdd]: true;
			case [BOSub, BOSub]: true;
			case [BOMul, BOMul]: true;
			case [BODiv, BODiv]: true;
			case [BOMod, BOMod]: true;
			case [BOAssign, BOAssign]: true;
			case [BOEq, BOEq]: true;
			case [BONotEq, BONotEq]: true;
			case [BOLt, BOLt]: true;
			case [BOLtEq, BOLtEq]: true;
			case [BOGt, BOGt]: true;
			case [BOGtEq, BOGtEq]: true;
			case [BOAnd, BOAnd]: true;
			case [BOOr, BOOr]: true;
			case [BOXor, BOXor]: true;
			case [BOBoolAnd, BOBoolAnd]: true;
			case [BOBoolOr, BOBoolOr]: true;
			case [BOShl, BOShl]: true;
			case [BOShr, BOShr]: true;
			case [BOUShr, BOUShr]: true;
			case [BOAssignOp(ia), BOAssignOp(ib)]: sameIrBinOp(ia, ib);
			case [BOInterval, BOInterval]: true;
			case [BOArrow, BOArrow]: true;
			case _: false;
		};
	}

	public static function sameIrExpr(a:IrExpr, b:IrExpr):Bool {
		return switch ([a.kind, b.kind]) {
			case [EMeta(_, ia), _]: sameIrExpr(ia, b);
			case [_, EMeta(_, ib)]: sameIrExpr(a, ib);
			case [ELocal(va), ELocal(vb)]: va.id == vb.id && va.name == vb.name;
			case [EConst(ca), EConst(cb)]:
				switch ([ca, cb]) {
					case [ICInt(x), ICInt(y)]: x == y;
					case [ICFloat(x), ICFloat(y)]: x == y;
					case [ICString(x), ICString(y)]: x == y;
					case [ICBool(x), ICBool(y)]: x == y;
					case [ICNull, ICNull]: true;
					case [ICThis, ICThis]: true;
					case [ICSuper, ICSuper]: true;
					case _: false;
				};
			case [ETypeExpr(na), ETypeExpr(nb)]: na == nb;
			case [EField(ta, fa, sa), EField(tb, fb, sb)]: fa == fb && sa == sb && sameIrExpr(ta, tb);
			case [EArray(ta, ia), EArray(tb, ib)]: sameIrExpr(ta, tb) && sameIrExpr(ia, ib);
			case [EUnOp(opa, pa, xa), EUnOp(opb, pb, xb)]: opa == opb && pa == pb && sameIrExpr(xa, xb);
			case [EBinOp(opa, la, ra), EBinOp(opb, lb, rb)]:
				sameIrBinOp(opa, opb) && sameIrExpr(la, lb) && sameIrExpr(ra, rb);
			case [ECall(ca, argsA), ECall(cb, argsB)]:
				if (argsA.length != argsB.length || !sameIrExpr(ca, cb)) {
					false;
				} else {
					var i = 0;
					var ok = true;
					while (i < argsA.length && ok) {
						if (!sameIrExpr(argsA[i], argsB[i])) ok = false;
						i = i + 1;
					}
					ok;
				};
			case [ENew(ca, _, argsA), ENew(cb, _, argsB)]:
				if (ca != cb || argsA.length != argsB.length) {
					false;
				} else {
					var i = 0;
					var ok = true;
					while (i < argsA.length && ok) {
						if (!sameIrExpr(argsA[i], argsB[i])) ok = false;
						i = i + 1;
					}
					ok;
				};
			case [ECast(ea, _, ka), ECast(eb, _, kb)]: ka == kb && sameIrExpr(ea, eb);
			case [EArrayDecl(ea), EArrayDecl(eb)]:
				if (ea.length != eb.length) {
					false;
				} else {
					var i = 0;
					var ok = true;
					while (i < ea.length && ok) {
						if (!sameIrExpr(ea[i], eb[i])) ok = false;
						i = i + 1;
					}
					ok;
				};
			case [EEnumIndex(ea), EEnumIndex(eb)]: sameIrExpr(ea, eb);
			case [EEnumParameter(ea, enA, ctA, idxA), EEnumParameter(eb, enB, ctB, idxB)]:
				enA == enB && ctA == ctB && idxA == idxB && sameIrExpr(ea, eb);
			case _: false;
		};
	}

	public static function rewriteEnumParamCtorInExpr(
		expr:IrExpr,
		enumFull:String,
		fromCtors:Array<String>,
		toCtor:String,
		?enDef:Null<bir.IrAst.IrEnumDecl>
	):IrExpr {
		var mk = function(k:IrExprKind):IrExpr {
			return {kind: k, ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode};
		};
		var mapArr = function(arr:Array<IrExpr>):Array<IrExpr> {
			var res:Array<IrExpr> = [];
			var i = 0;
			while (i < arr.length) {
				res.push(rewriteEnumParamCtorInExpr(arr[i], enumFull, fromCtors, toCtor, enDef));
				i = i + 1;
			}
			return res;
		};
		return switch (expr.kind) {
			case EEnumParameter(inner, enName, ctorName, idx):
				var newInner = rewriteEnumParamCtorInExpr(inner, enumFull, fromCtors, toCtor, enDef);
				if (enName == enumFull && fromCtors.indexOf(ctorName) >= 0) {
					var nextIdx = idx;
					if (enDef != null) {
						var dstCtor:Null<bir.IrAst.IrEnumCtor> = null;
						var srcCtor:Null<bir.IrAst.IrEnumCtor> = null;
						for (ct in enDef.ctors) {
							if (ct.name == toCtor) dstCtor = ct;
							if (ct.name == ctorName) srcCtor = ct;
						}
						if (dstCtor != null) {
							var idxTypeOk = idx >= 0 && idx < dstCtor.args.length && sameIrType(dstCtor.args[idx].ty, expr.ty);
							if (!idxTypeOk) {
								var wantName = (srcCtor != null && idx >= 0 && idx < srcCtor.args.length) ? srcCtor.args[idx].name : "";
								var mappedNameType = -1;
								var mappedType = -1;
								var mappedName = -1;
								var di = 0;
								while (di < dstCtor.args.length) {
									var arg = dstCtor.args[di];
									var tyOk = sameIrType(arg.ty, expr.ty);
									var nameOk = wantName.length > 0 && arg.name == wantName;
									if (nameOk && tyOk && mappedNameType < 0) {
										mappedNameType = di;
									}
									if (tyOk && mappedType < 0) {
										mappedType = di;
									}
									if (nameOk && mappedName < 0) {
										mappedName = di;
									}
									di = di + 1;
								}
								if (mappedNameType >= 0) {
									nextIdx = mappedNameType;
								} else if (mappedType >= 0) {
									nextIdx = mappedType;
								} else if (mappedName >= 0) {
									nextIdx = mappedName;
								} else if (idx >= dstCtor.args.length) {
									nextIdx = dstCtor.args.length > 0 ? dstCtor.args.length - 1 : 0;
								}
							}
						}
					}
					mk(EEnumParameter(newInner, enName, toCtor, nextIdx));
				} else {
					mk(EEnumParameter(newInner, enName, ctorName, idx));
				}
			case EBlock(stmts): mk(EBlock(mapArr(stmts)));
			case EVar(v, init): mk(EVar(v, init != null ? rewriteEnumParamCtorInExpr(init, enumFull, fromCtors, toCtor, enDef) : null));
			case EReturn(v): mk(EReturn(v != null ? rewriteEnumParamCtorInExpr(v, enumFull, fromCtors, toCtor, enDef) : null));
			case EBinOp(op, l, r): mk(EBinOp(op, rewriteEnumParamCtorInExpr(l, enumFull, fromCtors, toCtor, enDef), rewriteEnumParamCtorInExpr(r, enumFull, fromCtors, toCtor, enDef)));
			case EUnOp(op, p, e): mk(EUnOp(op, p, rewriteEnumParamCtorInExpr(e, enumFull, fromCtors, toCtor, enDef)));
			case ECall(c, args): mk(ECall(rewriteEnumParamCtorInExpr(c, enumFull, fromCtors, toCtor, enDef), mapArr(args)));
			case EField(t, f, isStatic): mk(EField(rewriteEnumParamCtorInExpr(t, enumFull, fromCtors, toCtor, enDef), f, isStatic));
			case EIf(c, t, e): mk(EIf(rewriteEnumParamCtorInExpr(c, enumFull, fromCtors, toCtor, enDef), rewriteEnumParamCtorInExpr(t, enumFull, fromCtors, toCtor, enDef), e != null ? rewriteEnumParamCtorInExpr(e, enumFull, fromCtors, toCtor, enDef) : null));
			case ECast(e, ty, s): mk(ECast(rewriteEnumParamCtorInExpr(e, enumFull, fromCtors, toCtor, enDef), ty, s));
			case EArrayDecl(el): mk(EArrayDecl(mapArr(el)));
			case EArray(t, idx):
				mk(EArray(
					rewriteEnumParamCtorInExpr(t, enumFull, fromCtors, toCtor, enDef),
					rewriteEnumParamCtorInExpr(idx, enumFull, fromCtors, toCtor, enDef)
				));
			case ENew(clsName, typeParams, args):
				mk(ENew(clsName, typeParams, mapArr(args)));
			case ESwitch(subj, cases, defBody, isExh):
				var nextCases:Array<IrSwitchCase> = [];
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					nextCases.push({
						values: mapArr(c.values),
						body: rewriteEnumParamCtorInExpr(c.body, enumFull, fromCtors, toCtor, enDef),
						span: c.span
					});
					ci = ci + 1;
				}
				mk(ESwitch(
					rewriteEnumParamCtorInExpr(subj, enumFull, fromCtors, toCtor, enDef),
					nextCases,
					defBody != null ? rewriteEnumParamCtorInExpr(defBody, enumFull, fromCtors, toCtor, enDef) : null,
					isExh
				));
			case EWhile(cond, body, isDoWhile):
				mk(EWhile(
					rewriteEnumParamCtorInExpr(cond, enumFull, fromCtors, toCtor, enDef),
					rewriteEnumParamCtorInExpr(body, enumFull, fromCtors, toCtor, enDef),
					isDoWhile
				));
			case ERangeFor(iterVar, st, en, body):
				mk(ERangeFor(
					iterVar,
					rewriteEnumParamCtorInExpr(st, enumFull, fromCtors, toCtor, enDef),
					rewriteEnumParamCtorInExpr(en, enumFull, fromCtors, toCtor, enDef),
					rewriteEnumParamCtorInExpr(body, enumFull, fromCtors, toCtor, enDef)
				));
			case ETry(body, catches):
				var nextCatches:Array<IrCatch> = [];
				var ci = 0;
				while (ci < catches.length) {
					var c = catches[ci];
					nextCatches.push({
						local: c.local,
						body: rewriteEnumParamCtorInExpr(c.body, enumFull, fromCtors, toCtor, enDef),
						span: c.span
					});
					ci = ci + 1;
				}
				mk(ETry(rewriteEnumParamCtorInExpr(body, enumFull, fromCtors, toCtor, enDef), nextCatches));
			case EThrow(v):
				mk(EThrow(rewriteEnumParamCtorInExpr(v, enumFull, fromCtors, toCtor, enDef)));
			case EObjectDecl(typeId, fields):
				var nextFields:Array<IrObjectField> = [];
				var fi = 0;
				while (fi < fields.length) {
					var f = fields[fi];
					nextFields.push({
						name: f.name,
						expr: rewriteEnumParamCtorInExpr(f.expr, enumFull, fromCtors, toCtor, enDef),
						span: f.span
					});
					fi = fi + 1;
				}
				mk(EObjectDecl(typeId, nextFields));
			case EMeta(meta, inner):
				mk(EMeta(meta, rewriteEnumParamCtorInExpr(inner, enumFull, fromCtors, toCtor, enDef)));
			case EFunction(fn):
				var nextArgs:Array<IrVar> = [];
				var ai = 0;
				while (ai < fn.args.length) {
					var a = fn.args[ai];
					nextArgs.push(a.defaultExpr != null ? {
						id: a.id,
						name: a.name,
						ty: a.ty,
						isMutable: a.isMutable,
						isInout: a.isInout,
						isCaptured: a.isCaptured,
						floatRole: a.floatRole,
						useMode: a.useMode,
						span: a.span,
						isOptional: a.isOptional,
						defaultExpr: rewriteEnumParamCtorInExpr(a.defaultExpr, enumFull, fromCtors, toCtor, enDef),
						ownership: a.ownership,
						nonEscapingMut: a.nonEscapingMut
					} : a);
					ai = ai + 1;
				}
				mk(EFunction({
					args: nextArgs,
					retTy: fn.retTy,
					body: fn.body != null ? rewriteEnumParamCtorInExpr(fn.body, enumFull, fromCtors, toCtor, enDef) : null,
					resultEscape: fn.resultEscape,
					flowFrame: fn.flowFrame,
					deferStack: fn.deferStack,
					span: fn.span
				}));
			case _: expr;
		};
	}

	public static function rewriteEnumParamInCases(
		cases:Array<IrSwitchCase>,
		targetInner:IrExpr,
		replacement:IrExpr
	):Array<IrSwitchCase> {
		var out:Array<IrSwitchCase> = [];
		var i = 0;
		while (i < cases.length) {
			var c = cases[i];
			out.push({
				values: c.values,
				body: rewriteEnumParamExpr(c.body, targetInner, replacement),
				span: c.span
			});
			i = i + 1;
		}
		return out;
	}

	public static function rewriteEnumParamExpr(
		expr:IrExpr,
		targetInner:IrExpr,
		replacement:IrExpr
	):IrExpr {
		var mk = function(k:IrExprKind):IrExpr {
			return {kind: k, ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode};
		};
		var mapArr = function(arr:Array<IrExpr>):Array<IrExpr> {
			var res:Array<IrExpr> = [];
			var i = 0;
			while (i < arr.length) {
				res.push(rewriteEnumParamExpr(arr[i], targetInner, replacement));
				i = i + 1;
			}
			return res;
		};
		return switch (expr.kind) {
			case EEnumParameter(inner, enFull, ctorName, idx):
				if (sameIrExpr(inner, targetInner)) {
					mk(EEnumParameter(replacement, enFull, ctorName, idx));
				} else {
					var rw = rewriteEnumParamExpr(inner, targetInner, replacement);
					if (rw != inner) mk(EEnumParameter(rw, enFull, ctorName, idx)) else expr;
				};
			case EEnumIndex(inner):
				var rw = rewriteEnumParamExpr(inner, targetInner, replacement);
				if (rw != inner) mk(EEnumIndex(rw)) else expr;
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
				expr;
			case EArray(t, i):
				mk(EArray(rewriteEnumParamExpr(t, targetInner, replacement), rewriteEnumParamExpr(i, targetInner, replacement)));
			case EBinOp(op, l, r):
				mk(EBinOp(op, rewriteEnumParamExpr(l, targetInner, replacement), rewriteEnumParamExpr(r, targetInner, replacement)));
			case EUnOp(op, p, o):
				mk(EUnOp(op, p, rewriteEnumParamExpr(o, targetInner, replacement)));
			case EField(t, f, s):
				mk(EField(rewriteEnumParamExpr(t, targetInner, replacement), f, s));
			case ECall(callee, args):
				mk(ECall(rewriteEnumParamExpr(callee, targetInner, replacement), mapArr(args)));
			case ENew(c, tps, args):
				mk(ENew(c, tps, mapArr(args)));
			case EFunction(func):
				expr;
			case EVar(v, init):
				mk(EVar(v, init != null ? rewriteEnumParamExpr(init, targetInner, replacement) : null));
			case EBlock(stmts):
				mk(EBlock(mapArr(stmts)));
			case EIf(cond, tb, eb):
				mk(EIf(
					rewriteEnumParamExpr(cond, targetInner, replacement),
					rewriteEnumParamExpr(tb, targetInner, replacement),
					eb != null ? rewriteEnumParamExpr(eb, targetInner, replacement) : null
				));
			case ERangeFor(iv, s, e, b):
				mk(ERangeFor(
					iv,
					rewriteEnumParamExpr(s, targetInner, replacement),
					rewriteEnumParamExpr(e, targetInner, replacement),
					rewriteEnumParamExpr(b, targetInner, replacement)
				));
			case EWhile(cond, b, isDo):
				mk(EWhile(
					rewriteEnumParamExpr(cond, targetInner, replacement),
					rewriteEnumParamExpr(b, targetInner, replacement),
					isDo
				));
			case ESwitch(subj, swCases, def, exh):
				mk(ESwitch(
					rewriteEnumParamExpr(subj, targetInner, replacement),
					rewriteEnumParamInCases(swCases, targetInner, replacement),
					def != null ? rewriteEnumParamExpr(def, targetInner, replacement) : null,
					exh
				));
			case ETry(b, catches):
				var rwCatches:Array<IrCatch> = [];
				var ci = 0;
				while (ci < catches.length) {
					var c = catches[ci];
					rwCatches.push({local: c.local, body: rewriteEnumParamExpr(c.body, targetInner, replacement), span: c.span});
					ci = ci + 1;
				}
				mk(ETry(rewriteEnumParamExpr(b, targetInner, replacement), rwCatches));
			case EReturn(v):
				mk(EReturn(v != null ? rewriteEnumParamExpr(v, targetInner, replacement) : null));
			case EThrow(v):
				mk(EThrow(rewriteEnumParamExpr(v, targetInner, replacement)));
			case ECast(e, tTy, ck):
				mk(ECast(rewriteEnumParamExpr(e, targetInner, replacement), tTy, ck));
			case EArrayDecl(elems):
				mk(EArrayDecl(mapArr(elems)));
			case EObjectDecl(tid, fields):
				var rwFields:Array<IrObjectField> = [];
				var fi = 0;
				while (fi < fields.length) {
					var f = fields[fi];
					rwFields.push({name: f.name, expr: rewriteEnumParamExpr(f.expr, targetInner, replacement), span: f.span});
					fi = fi + 1;
				}
				mk(EObjectDecl(tid, rwFields));
			case EMeta(m, inner):
				mk(EMeta(m, rewriteEnumParamExpr(inner, targetInner, replacement)));
		};
	}

	static function coerceResultOkAnonStruct(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetTy:TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var okTy:Null<TType<KotlinTyExt>> = switch (targetTy) {
			case TTyResult(ok, _): ok;
			case _: null;
		};
		var okName:Null<String> = okTy != null ? switch (okTy) {
			case TTyNamed(_, ln, _) if (StringTools.startsWith(ln, "AnonStruct_")): ln;
			case _: null;
		} : null;
		if (okName == null || okTy == null) return expr;
		return switch (expr.kind) {
			case EBlockExpr(stmts, tail) if (tail != null):
				var nextTail = coerceResultOkAnonStruct(tail, targetTy);
				nextTail == tail ? expr : CoreAst.mkExpr(EBlockExpr(stmts, nextTail), expr.ty, expr.span);
			case ECall(TCTStaticMethod("BoringResult", "Ok"), args) if (args.length == 1):
				switch (args[0].kind) {
					case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_") && rn != okName):
						var nextArg = CoreAst.mkExpr(ERecordLit(okName, rfields), okTy, args[0].span);
						CoreAst.mkExpr(ECall(TCTStaticMethod("BoringResult", "Ok"), [nextArg]), targetTy, expr.span);
					case _: expr;
				}
			case ECall(TCTFreeFunc("BoringResult.Ok", _), args) if (args.length == 1):
				switch (args[0].kind) {
					case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_") && rn != okName):
						var nextArg = CoreAst.mkExpr(ERecordLit(okName, rfields), okTy, args[0].span);
						CoreAst.mkExpr(ECall(TCTFreeFunc("BoringResult.Ok", null), [nextArg]), targetTy, expr.span);
					case _: expr;
				}
			case _: expr;
		};
	}

	static function lowerSwitchExpr(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		ty:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		?view:IrView
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var kTy = lowerType(ty);
		// Detect enum_index switch: when (w.ordinal) { 0 -> ... } -> when (w) { FloatWidth.F64 -> ... }
		var enumInner:Null<IrExpr> = unwrapEnumIndexInner(subject);
		if (enumInner != null && !isSimpleEnumScrutinee(enumInner)) {
			var tmpVar = freshSwitchTempVar(enumInner);
			var tmpLocal:IrExpr = {
				kind: ELocal(tmpVar),
				ty: enumInner.ty,
				span: enumInner.span,
				floatRole: enumInner.floatRole,
				useMode: enumInner.useMode
			};
			var rwCases = rewriteEnumParamInCases(cases, enumInner, tmpLocal);
			var rwDefault = defaultBody != null ? rewriteEnumParamExpr(defaultBody, enumInner, tmpLocal) : null;
			var newSubject:IrExpr = {
				kind: EEnumIndex(tmpLocal),
				ty: subject.ty,
				span: subject.span,
				floatRole: subject.floatRole,
				useMode: subject.useMode
			};
			var tmpDecl:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = SLocal(
				tmpVar.name,
				null,
				TMFinal,
				lowerExpr(enumInner),
				enumInner.span
			);
			var innerWhen = lowerSwitchExpr(newSubject, rwCases, rwDefault, ty, span, lowerExpr, lowerType, view);
			return CoreAst.mkExpr(EBlockExpr([tmpDecl], innerWhen), kTy, span);
		}
		if (enumInner != null && view != null) {
			var enumFull = extractEnumFullNameFromIr(enumInner.ty);
			var en = enumFull != null ? view.getEnum(enumFull) : null;
			if (en != null) {
				var enumLocal = (en.fullName == "BoringResult" || en.fullName == "std.Result" || en.fullName == "std.Result.Result" || en.fullName == "Result" || en.fullName == "bir.IrTypes.BirResult")
					? "BoringResult"
					: KotlinNameEscape.escape(en.name);
				var isSealed = false;
				var sci = 0;
				while (sci < en.ctors.length) {
					if (en.ctors[sci].args.length > 0) {
						isSealed = true;
					}
					sci = sci + 1;
				}
				if (isSealed && defaultBody == null && cases.length >= 16) {
					var isIdentityOrdinal = true;
					var ii = 0;
					while (ii < cases.length && isIdentityOrdinal) {
						var ic = cases[ii];
						if (ic.values.length != 1) {
							isIdentityOrdinal = false;
						} else {
							var cIdx:Null<Int> = extractEnumIndexInt(ic.values[0]);
							var bIdx:Null<Int> = switch (ic.body.kind) {
								case EConst(ICInt(v)): v;
								case _: null;
							};
							if (cIdx == null || bIdx == null || cIdx != bIdx || findEnumCtorByIndex(en, cIdx) == null) {
								isIdentityOrdinal = false;
							}
						}
						ii = ii + 1;
					}
					if (isIdentityOrdinal) {
						return CoreAst.mkExpr(EField(lowerExpr(enumInner), "ordinal"), kTy, span);
					}
				}
				var eBranches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
				var allMapped = true;
				var ci = 0;
				while (ci < cases.length && allMapped) {
					var c = cases[ci];
					var caseCtorNames:Array<String> = [];
					if (c.values.length > 1) {
						var cvi = 0;
						while (cvi < c.values.length) {
							var cIdx:Null<Int> = extractEnumIndexInt(c.values[cvi]);
							var cCtor = cIdx != null ? findEnumCtorByIndex(en, cIdx) : null;
							if (cCtor != null) caseCtorNames.push(cCtor.name);
							cvi = cvi + 1;
						}
					}
					var vi = 0;
					while (vi < c.values.length && allMapped) {
						var idx:Null<Int> = extractEnumIndexInt(c.values[vi]);
						var matchedCtor = idx != null ? findEnumCtorByIndex(en, idx) : null;
						if (matchedCtor == null) {
							allMapped = false;
						} else {
							var armBody = c.body;
							if (c.values.length > 1 && matchedCtor.args.length > 0) {
								armBody = rewriteEnumParamCtorInExpr(armBody, en.fullName, caseCtorNames, matchedCtor.name, en);
							}
							var valExpr = coerceResultOkAnonStruct(lowerExpr(armBody), kTy);
							var ctorEsc = KotlinNameEscape.escape(matchedCtor.name);
							var cond:KotlinWhenCond = if (isSealed && matchedCtor.args.length > 0) {
								KWCIs(CoreAst.namedType(en.fullName + "." + matchedCtor.name, enumLocal + "." + ctorEsc, []), false);
							} else {
								KWCExpr(CoreAst.mkExpr(EQualifiedIdent(enumLocal, ctorEsc), lowerType(enumInner.ty), c.values[vi].span));
							};
							eBranches.push({cond: cond, value: valExpr});
						}
						vi = vi + 1;
					}
					ci = ci + 1;
				}
				if (allMapped) {
					var elseE = defaultBody != null ? lowerExpr(defaultBody) : null;
					return lowerWhenExpr(lowerExpr(enumInner), eBranches, elseE, kTy, span);
				}
			}
			// Handle BoringResult / std.Result / Result ordinal switches where view.getEnum is null.
			var isResultSubj = enumFull == "BoringResult" || enumFull == "std.Result" || enumFull == "Result" || enumFull == "bir.IrTypes.BirResult";
			if (isResultSubj) {
				var rBranches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
				var rAllMapped = true;
				var rci = 0;
				while (rci < cases.length && rAllMapped) {
					var rc = cases[rci];
					var rVal = lowerExpr(rc.body);
					var rvi = 0;
					while (rvi < rc.values.length && rAllMapped) {
						var rIdx:Null<Int> = extractEnumIndexInt(rc.values[rvi]);
						if (rIdx == 0) {
							rBranches.push({cond: KWCExpr(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), rc.values[rvi].span)), value: rVal});
						} else if (rIdx == 1) {
							rBranches.push({cond: KWCExpr(CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), rc.values[rvi].span)), value: rVal});
						} else {
							rAllMapped = false;
						}
						rvi = rvi + 1;
					}
					rci = rci + 1;
				}
				if (rAllMapped) {
					var rElse:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = defaultBody != null
						? lowerExpr(defaultBody)
						: CoreAst.mkExpr(
							EBlockExpr([SThrow(CoreAst.mkExpr(ECall(TCTNew("IllegalStateException", []), [CoreAst.mkExpr(ELit(TLString("exhaustive")), CoreAst.stringType(), span)]), kTy, span), span)], null),
							kTy,
							span
						);
					var rTagExpr = CoreAst.mkExpr(
						EField(lowerExpr(enumInner), "ordinal"),
						CoreAst.int32Type(),
						span
					);
					return lowerWhenExpr(rTagExpr, rBranches, rElse, kTy, span);
				}
			}
		}
		var subj = lowerExpr(subject);
		var fbEnumFull = enumInner != null ? extractEnumFullNameFromIr(enumInner.ty) : null;
		var fbEn = (fbEnumFull != null && view != null) ? view.getEnum(fbEnumFull) : null;
		var branches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
		var elseExpr:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = defaultBody != null ? lowerExpr(defaultBody) : null;
		var i = 0;
		while (i < cases.length) {
			var c = cases[i];
			var fbCaseCtorNames:Array<String> = [];
			if (fbEn != null && c.values.length > 1) {
				var cvi = 0;
				while (cvi < c.values.length) {
					var cIdx = extractEnumIndexInt(c.values[cvi]);
					var cCtor = cIdx != null ? findEnumCtorByIndex(fbEn, cIdx) : null;
					if (cCtor != null) {
						fbCaseCtorNames.push(cCtor.name);
					}
					cvi = cvi + 1;
				}
			}
			var needsSplitRewrite = fbEn != null && fbCaseCtorNames.length > 1 && exprUsesEnumParamCtors(c.body, fbEn.fullName, fbCaseCtorNames);
			var sharedValExpr = needsSplitRewrite ? null : lowerExpr(c.body);
			var vi = 0;
			while (vi < c.values.length) {
				var valExpr = if (needsSplitRewrite) {
					var sIdx = extractEnumIndexInt(c.values[vi]);
					var sCtor = sIdx != null ? findEnumCtorByIndex(fbEn, sIdx) : null;
					var armBody = (sCtor != null && sCtor.args.length > 0)
						? rewriteEnumParamCtorInExpr(c.body, fbEn.fullName, fbCaseCtorNames, sCtor.name, fbEn)
						: c.body;
					lowerExpr(armBody);
				} else {
					sharedValExpr;
				};
				var isWildcardNull = switch (c.values[vi].kind) {
					case EConst(ICNull): !isNullableIrType(subject.ty);
					case _: false;
				};
				if (isWildcardNull && elseExpr == null) {
					elseExpr = valExpr;
				} else {
					branches.push({
						cond: KWCExpr(lowerExpr(c.values[vi])),
						value: valExpr
					});
				}
				vi = vi + 1;
			}
			i = i + 1;
		}
		if (elseExpr == null) {
			elseExpr = CoreAst.mkExpr(
				EBlockExpr([SThrow(CoreAst.mkExpr(ECall(TCTNew("IllegalStateException", []), [CoreAst.mkExpr(ELit(TLString("exhaustive")), CoreAst.stringType(), span)]), kTy, span), span)], null),
				kTy,
				span
			);
		}
		return lowerWhenExpr(subj, branches, elseExpr, kTy, span);
	}

	public static function extractEnumIndexInt(expr:IrExpr):Null<Int> {
		return switch (expr.kind) {
			case EEnumIndex(inner): extractEnumIndexInt(inner);
			case EConst(ICInt(v)): v;
			case EMeta(_, inner): extractEnumIndexInt(inner);
			case _: null;
		};
	}

	public static function findEnumCtorByIndex(en:bir.IrAst.IrEnumDecl, idx:Int):Null<bir.IrAst.IrEnumCtor> {
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].index == idx) {
				return en.ctors[i];
			}
			i = i + 1;
		}
		return null;
	}

	/**
	 * Checks whether `expr` contains an `EEnumParameter` extracting a payload
	 * from `enumFull` for any constructor listed in `ctors`.
	 */
	public static function exprUsesEnumParamCtors(
		expr:IrExpr,
		enumFull:String,
		ctors:Array<String>
	):Bool {
		return switch (expr.kind) {
			case EEnumParameter(inner, enName, ctorName, _):
				(enName == enumFull && ctors.indexOf(ctorName) >= 0) || exprUsesEnumParamCtors(inner, enumFull, ctors);
			case EBlock(stmts) | EArrayDecl(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprUsesEnumParamCtors(stmts[i], enumFull, ctors)) return true;
					i = i + 1;
				}
				false;
			case EVar(_, init):
				init != null && exprUsesEnumParamCtors(init, enumFull, ctors);
			case EReturn(v):
				v != null && exprUsesEnumParamCtors(v, enumFull, ctors);
			case EBinOp(_, l, r):
				exprUsesEnumParamCtors(l, enumFull, ctors) || exprUsesEnumParamCtors(r, enumFull, ctors);
			case EUnOp(_, _, e) | EField(e, _, _) | ECast(e, _, _) | EMeta(_, e):
				exprUsesEnumParamCtors(e, enumFull, ctors);
			case ECall(c, args):
				if (exprUsesEnumParamCtors(c, enumFull, ctors)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprUsesEnumParamCtors(args[i], enumFull, ctors)) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, e):
				exprUsesEnumParamCtors(c, enumFull, ctors)
					|| exprUsesEnumParamCtors(t, enumFull, ctors)
					|| (e != null && exprUsesEnumParamCtors(e, enumFull, ctors));
			case EArray(t, idx):
				exprUsesEnumParamCtors(t, enumFull, ctors) || exprUsesEnumParamCtors(idx, enumFull, ctors);
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (exprUsesEnumParamCtors(args[i], enumFull, ctors)) return true;
					i = i + 1;
				}
				false;
			case ESwitch(subj, cases, defBody, _):
				if (exprUsesEnumParamCtors(subj, enumFull, ctors)) return true;
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					var vi = 0;
					while (vi < c.values.length) {
						if (exprUsesEnumParamCtors(c.values[vi], enumFull, ctors)) return true;
						vi = vi + 1;
					}
					if (exprUsesEnumParamCtors(c.body, enumFull, ctors)) return true;
					ci = ci + 1;
				}
				defBody != null && exprUsesEnumParamCtors(defBody, enumFull, ctors);
			case EWhile(cond, body, _):
				exprUsesEnumParamCtors(cond, enumFull, ctors) || exprUsesEnumParamCtors(body, enumFull, ctors);
			case ERangeFor(_, st, en, body):
				exprUsesEnumParamCtors(st, enumFull, ctors)
					|| exprUsesEnumParamCtors(en, enumFull, ctors)
					|| exprUsesEnumParamCtors(body, enumFull, ctors);
			case ETry(body, catches):
				if (exprUsesEnumParamCtors(body, enumFull, ctors)) return true;
				var ci = 0;
				while (ci < catches.length) {
					if (exprUsesEnumParamCtors(catches[ci].body, enumFull, ctors)) return true;
					ci = ci + 1;
				}
				false;
			case EThrow(v):
				exprUsesEnumParamCtors(v, enumFull, ctors);
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					if (exprUsesEnumParamCtors(fields[fi].expr, enumFull, ctors)) return true;
					fi = fi + 1;
				}
				false;
			case EFunction(fn):
				var ai = 0;
				while (ai < fn.args.length) {
					if (fn.args[ai].defaultExpr != null && exprUsesEnumParamCtors(fn.args[ai].defaultExpr, enumFull, ctors)) return true;
					ai = ai + 1;
				}
				fn.body != null && exprUsesEnumParamCtors(fn.body, enumFull, ctors);
			case _:
				false;
		};
	}

	static function lowerStaticCall(
		typeName:String,
		methodName:String,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		rawArgs:Array<IrExpr>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan,
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		ownership:SymbolOwnershipTable,
		?view:IrView
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (typeName == "Math" || typeName == "std.Math") {
			return lowerMathCall(methodName, kArgs, rawArgs, kTy, span);
		}
		if (typeName == "StringTools" || typeName == "std.StringTools") {
			if (methodName == "isSpace" && kArgs.length >= 2) {
				var getOrNull = CoreAst.mkExpr(
					ECall(TCTMethod(kArgs[0], "getOrNull"), [kArgs[1]]),
					CoreAst.nullableType(CoreAst.charType()),
					span
				);
				var safeCode = lowerSafeCall(getOrNull, "code", CoreAst.nullableType(CoreAst.int32Type()), span);
				var cLocal = CoreAst.mkExpr(EIdent("_c"), CoreAst.nullableType(CoreAst.int32Type()), span);
				var wsCodes = [9, 10, 11, 12, 13, 32];
				var branches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
				var wi = 0;
				while (wi < wsCodes.length) {
					branches.push({
						cond: KWCExpr(CoreAst.mkExpr(ELit(TLInt(Std.string(wsCodes[wi]), 32, true)), CoreAst.int32Type(), span)),
						value: CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), span)
					});
					wi = wi + 1;
				}
				var whenExpr = lowerWhenExpr(cLocal, branches, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), span), CoreAst.boolType(), span);
				return CoreAst.mkExpr(
					EBlockExpr([SLocal("_c", CoreAst.nullableType(CoreAst.int32Type()), TMFinal, safeCode, span)], whenExpr),
					CoreAst.boolType(),
					span
				);
			}
			if (methodName == "startsWith" && kArgs.length >= 2) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "startsWith"), [kArgs[1]]), CoreAst.boolType(), span);
			}
			if (methodName == "endsWith" && kArgs.length >= 2) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "endsWith"), [kArgs[1]]), CoreAst.boolType(), span);
			}
			if (methodName == "trim" && kArgs.length >= 1) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "trim"), []), CoreAst.stringType(), span);
			}
			if (methodName == "ltrim" && kArgs.length >= 1) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "trimStart"), []), CoreAst.stringType(), span);
			}
			if (methodName == "rtrim" && kArgs.length >= 1) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "trimEnd"), []), CoreAst.stringType(), span);
			}
			if (methodName == "replace" && kArgs.length >= 3) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "replace"), [kArgs[1], kArgs[2]]), CoreAst.stringType(), span);
			}
			if ((methodName == "lpad" || methodName == "rpad") && kArgs.length >= 3) {
				var padFn = methodName == "lpad" ? "padStart" : "padEnd";
				var ch0 = lowerArrayGet(kArgs[1], CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span), CoreAst.charType(), span);
				var padded = CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], padFn), [kArgs[2], ch0]), CoreAst.stringType(), span);
				var isEmpty = CoreAst.mkExpr(ECall(TCTMethod(kArgs[1], "isEmpty"), []), CoreAst.boolType(), span);
				return CoreAst.mkExpr(ECond(isEmpty, kArgs[0], padded), CoreAst.stringType(), span);
			}
			if (methodName == "hex" && kArgs.length >= 1) {
				var uVal = CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toUInt"), []), kTy, span);
				var radix16 = CoreAst.mkExpr(ELit(TLInt("16", 32, true)), CoreAst.int32Type(), span);
				var hexStr = CoreAst.mkExpr(ECall(TCTMethod(uVal, "toString"), [radix16]), CoreAst.stringType(), span);
				var upper = CoreAst.mkExpr(ECall(TCTMethod(hexStr, "uppercase"), []), CoreAst.stringType(), span);
				if (kArgs.length >= 2) {
					var zeroChar = CoreAst.mkExpr(ELit(TLChar(48)), CoreAst.charType(), span);
					return CoreAst.mkExpr(ECall(TCTMethod(upper, "padStart"), [kArgs[1], zeroChar]), CoreAst.stringType(), span);
				}
				return upper;
			}
			if (methodName == "fastCodeAt" && kArgs.length >= 2) {
				return CoreAst.mkExpr(ECall(TCTFreeFunc(rtHelper("FPHelper.fastCodeAt"), null), [kArgs[0], kArgs[1]]), CoreAst.int32Type(), span);
			}
		}
		if (typeName == "haxe.Log" || typeName == "Log") {
			if (methodName == "trace") {
				var traceArgs = kArgs.length > 0 ? [kArgs[0]] : kArgs;
				return CoreAst.mkExpr(ECall(TCTFreeFunc("println", null), traceArgs), CoreAst.unitType(), span);
			}
		}
		if (typeName == "Int64" || typeName == "haxe.Int64" || typeName == "std.Int64"
			|| typeName == "Int64_Impl_" || typeName == "haxe.Int64_Impl_" || typeName == "std.Int64_Impl_") {
			if (methodName == "ofInt" && kArgs.length >= 1) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toLong"), []), CoreAst.int64Type(), span);
			}
			if (methodName == "add" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBAdd, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "sub" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBSub, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "mul" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBMul, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "shl" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBShl, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "shr" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBShr, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "ushr" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBUShr, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "eq" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBEq, kArgs[0], kArgs[1]), CoreAst.boolType(), span);
			}
			if (methodName == "neq" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBNotEq, kArgs[0], kArgs[1]), CoreAst.boolType(), span);
			}
			if (methodName == "lt" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBLt, kArgs[0], kArgs[1]), CoreAst.boolType(), span);
			}
			if (methodName == "lte" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBLtEq, kArgs[0], kArgs[1]), CoreAst.boolType(), span);
			}
			if (methodName == "gt" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBGt, kArgs[0], kArgs[1]), CoreAst.boolType(), span);
			}
			if (methodName == "gte" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBGtEq, kArgs[0], kArgs[1]), CoreAst.boolType(), span);
			}
			if (methodName == "make" && kArgs.length >= 2) {
				var hiLong = CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toLong"), []), CoreAst.int64Type(), span);
				var hiShifted = CoreAst.mkExpr(EBinary(TBShl, hiLong, CoreAst.mkExpr(ELit(TLInt("32", 32, true)), CoreAst.int32Type(), span)), CoreAst.int64Type(), span);
				var loLong = CoreAst.mkExpr(ECall(TCTMethod(kArgs[1], "toLong"), []), CoreAst.int64Type(), span);
				var loMasked = CoreAst.mkExpr(EBinary(TBBitAnd, loLong, CoreAst.mkExpr(ELit(TLInt("0xFFFFFFFF", 64, true)), CoreAst.int64Type(), span)), CoreAst.int64Type(), span);
				return CoreAst.mkExpr(EBinary(TBBitOr, hiShifted, loMasked), CoreAst.int64Type(), span);
			}
			if (methodName == "and" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBBitAnd, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "or" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBBitOr, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "xor" && kArgs.length >= 2) {
				return CoreAst.mkExpr(EBinary(TBBitXor, kArgs[0], kArgs[1]), CoreAst.int64Type(), span);
			}
			if (methodName == "complement" && kArgs.length >= 1) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "inv"), []), CoreAst.int64Type(), span);
			}
			if ((methodName == "get_low" || methodName == "getLow") && kArgs.length >= 1) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toInt"), []), CoreAst.int32Type(), span);
			}
			if ((methodName == "get_high" || methodName == "getHigh") && kArgs.length >= 1) {
				var shifted = CoreAst.mkExpr(
					EBinary(TBUShr, kArgs[0], CoreAst.mkExpr(ELit(TLInt("32", 32, true)), CoreAst.int32Type(), span)),
					CoreAst.int64Type(),
					span
				);
				return CoreAst.mkExpr(ECall(TCTMethod(shifted, "toInt"), []), CoreAst.int32Type(), span);
			}
		}
		if (typeName == "Std" || typeName == "std.Std") {
			return lowerStdCall(methodName, kArgs, rawArgs, kTy, span, lowerType, ownership);
		}
		if (typeName == "Type" || typeName == "std.Type") {
			if (methodName == "enumConstructor" && kArgs.length > 0) {
				var target = kArgs[0];
				var nonNullTy = switch (target.ty) {
					case TTyNullable(inner): inner;
					case _: target.ty;
				};
				if (isNullableTType(target.ty)) {
					target = lowerNotNull(target, nonNullTy, span);
				}
				return CoreAst.mkExpr(EField(target, "name"), CoreAst.stringType(), span);
			}
			if (methodName == "allEnums" && kArgs.length == 1) {
				var entries = CoreAst.mkExpr(EField(kArgs[0], "entries"), kTy, span);
				return CoreAst.mkExpr(ECall(TCTMethod(entries, "toMutableList"), []), kTy, span);
			}
			if (methodName == "createEnum" && kArgs.length >= 2) {
				var elemTy = switch (kTy) {
					case TTyNullable(inner): inner;
					case _: kTy;
				};
				var retTy = isNullableTType(kTy) ? kTy : CoreAst.nullableType(kTy);
				var entriesExpr = CoreAst.mkExpr(EField(kArgs[0], "entries"), elemTy, span);
				var rawMatch = CoreAst.mkExpr(EBinary(TBEq, CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("it"), elemTy, span), "name"), CoreAst.stringType(), span), kArgs[1]), CoreAst.boolType(), span);
				var pred = CoreAst.mkExpr(ELambda([{name: "it", label: null, ty: elemTy, isOptional: false, isMutable: false, isInout: false, span: span}], CoreAst.boolType(), TLBExpr(rawMatch)), CoreAst.boolType(), span);
				return CoreAst.mkExpr(ECall(TCTMethod(entriesExpr, "firstOrNull"), [pred]), retTy, span);
			}
		}
		if (typeName == "Lambda" || typeName == "std.Lambda") {
			if (methodName == "has" && kArgs.length == 2) {
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "contains"), [kArgs[1]]), kTy, span);
			}
			if (methodName == "iter" && kArgs.length == 2) {
				var fnArg = switch (kArgs[1].kind) {
					case ELambda(lParams, lRet, TLBExpr({kind: EBlockExpr(bStmts, {kind: EIdent(_)})})):
						CoreAst.mkExpr(ELambda(lParams, lRet, TLBBlock(bStmts)), kArgs[1].ty, kArgs[1].span);
					case ELambda(lParams, lRet, TLBBlock(lStmts)) if (lStmts.length >= 2):
						switch (lStmts[lStmts.length - 1]) {
							case SExpr({kind: EIdent(_)}, _):
								var trimmed = lStmts.slice(0, lStmts.length - 1);
								CoreAst.mkExpr(ELambda(lParams, lRet, TLBBlock(trimmed)), kArgs[1].ty, kArgs[1].span);
							case _:
								kArgs[1];
						}
					case _:
						kArgs[1];
				};
				return CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "forEach"), [fnArg]), kTy, span);
			}
		}
		if ((typeName == "haxe.io.Path" || typeName == "Path") && methodName == "withoutDirectory" && kArgs.length == 1) {
			var normArg = CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "replace"), [
				CoreAst.mkExpr(ELit(TLChar(92)), CoreAst.charType(), span),
				CoreAst.mkExpr(ELit(TLChar(47)), CoreAst.charType(), span)
			]), CoreAst.stringType(), span);
			return CoreAst.mkExpr(ECall(TCTMethod(normArg, "substringAfterLast"), [
				CoreAst.mkExpr(ELit(TLChar(47)), CoreAst.charType(), span)
			]), CoreAst.stringType(), span);
		}
		if ((typeName == "haxe.io.FPHelper" || typeName == "FPHelper") && methodName == "doubleToI64" && kArgs.length == 1) {
			var arg = kArgs[0];
			var isF32 = switch (arg.ty) {
				case TTyFloat(32, _) | TTyNullable(TTyFloat(32, _)): true;
				case _: false;
			};
			var dblArg = isF32 ? CoreAst.mkExpr(ECall(TCTMethod(arg, "toDouble"), []), CoreAst.floatType(64, FRValue), span) : arg;
			return CoreAst.mkExpr(ECall(TCTMethod(dblArg, "toRawBits"), []), CoreAst.int64Type(), span);
		}
		if ((typeName == "haxe.io.FPHelper" || typeName == "FPHelper") && methodName == "i64ToDouble" && kArgs.length == 2) {
			var isF32Ret = switch (kTy) {
				case TTyFloat(32, _) | TTyNullable(TTyFloat(32, _)): true;
				case _: false;
			};
			var call = CoreAst.mkExpr(ECall(TCTStaticMethod("FPHelper", "i64ToDouble"), kArgs), CoreAst.floatType(64, FRValue), span);
			return isF32Ret ? CoreAst.mkExpr(ECall(TCTMethod(call, "toFloat"), []), CoreAst.floatType(32, FRValue), span) : call;
		}
		if (typeName == "String" || typeName == "std.String") {
			if (methodName == "fromCharCode" && kArgs.length > 0) {
				var codeExpr = kArgs[0];
				var needsToInt = switch (codeExpr.ty) {
					case TTyScalar(TSInt32) | TTyScalar(TSInt16) | TTyScalar(TSInt8): false;
					case TTyFloat(_, _): true;
					case _:
						switch (codeExpr.kind) {
							case ELit(TLInt(_, _, _)): false;
							case EIdent(_): false;
							case _: true;
						}
				};
				var intExpr = needsToInt ? CoreAst.mkExpr(ECall(TCTMethod(codeExpr, "toInt"), []), CoreAst.int32Type(), span) : codeExpr;
				return CoreAst.mkExpr(ECall(TCTStaticMethod("UString", "fromCharCode"), [intExpr]), CoreAst.stringType(), span);
			}
		}
		if (typeName == "Result" || typeName == "std.Result" || typeName == "bir.IrTypes.BirResult") {
			return switch (methodName) {
				case "Ok" | "ok":
					CoreAst.mkExpr(ECall(TCTStaticMethod("BoringResult", "Ok"), kArgs), kTy, span);
				case "Err" | "err":
					CoreAst.mkExpr(ECall(TCTStaticMethod("BoringResult", "Err"), kArgs), kTy, span);
				case _:
					CoreAst.mkExpr(ECall(TCTStaticMethod("BoringResult", KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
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
				case "concat":
					if (kArgs.length >= 2) {
						CoreAst.mkExpr(EBinary(TBAdd, kArgs[0], kArgs[1]), CoreAst.bytesType(), span);
					} else {
						CoreAst.mkExpr(ECall(TCTStaticMethod("BytesBuffer", "concat"), kArgs), kTy, span);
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
		var isRealTopLevel = typeName == "" || (view != null && {
			var ownerCls = view.getClass(typeName);
			ownerCls != null && ownerCls.classKind == CKTopLevel;
		});
		if (topLevel != null && isRealTopLevel) {
			return CoreAst.mkExpr(ECall(TCTFreeFunc(KotlinNameEscape.escape(topLevel.fnName), null), kArgs), kTy, span);
		}
		var resolvedOwner = resolveTypeSymbol(typeName, ownership);
		if (resolvedOwner == "") {
			return CoreAst.mkExpr(ECall(TCTFreeFunc(KotlinNameEscape.escape(methodName), null), kArgs), kTy, span);
		}
		if (resolvedOwner == "UStringRT" || resolvedOwner == "UStringCodec") {
			if (resolvedOwner == "UStringRT" && methodName == "fromCodePoint") {
				methodName = "fromCharCode";
			}
			resolvedOwner = "UString";
		}
		if (view != null && typeName != "" && view.getAbstract(typeName) != null && !StringTools.endsWith(resolvedOwner, "_Impl_")) {
			resolvedOwner = resolvedOwner + "_Impl_";
		}
		if (methodName == "builder" && (resolvedOwner == "SortedMap" || resolvedOwner == "SortedSet")) {
			switch (kTy) {
				case TTyNamed(_, _, typeArgs) if (typeArgs.length > 0):
					var taParts:Array<String> = [];
					for (ta in typeArgs) {
						taParts.push(KotlinPrinterType.printType(ta));
					}
					return CoreAst.mkExpr(ECall(TCTStaticMethod(resolvedOwner, "builder<" + taParts.join(", ") + ">"), kArgs), kTy, span);
				case _:
			}
		}
		var callRetTy = kTy;
		if (view != null && typeName != "" && !isNullableTType(kTy)) {
			var cls = view.getClass(typeName);
			if (cls != null) {
				var fi = 0;
				while (fi < cls.fields.length) {
					var fld = cls.fields[fi];
					if (fld.name == methodName) {
						switch (fld.kind) {
							case IFKMethod(fn) if (fn.body != null && !isNullableIrType(fn.retTy) && KotlinLowerControlAndDecl.exprReturnsNull(fn.body)):
								callRetTy = CoreAst.nullableType(kTy);
							case _:
						}
						break;
					}
					fi = fi + 1;
				}
			}
		}
		if (resolvedOwner == "EnumRecord" && methodName == "get") {
			var isAnyOrUnion = switch (kTy) {
				case TTyNamed("Union", _) | TTyNullable(TTyNamed("Union", _)) | TTyNamed("Any", _) | TTyNullable(TTyNamed("Any", _)): true;
				case _: false;
			};
			if (isAnyOrUnion) {
				return CoreAst.mkExpr(ECall(TCTStaticMethod(resolvedOwner, "get<Any?>"), kArgs), callRetTy, span);
			}
		}
		return CoreAst.mkExpr(ECall(TCTStaticMethod(resolvedOwner, KotlinNameEscape.escape(methodName)), kArgs), callRetTy, span);
	}

	static function lowerInstanceCall(
		recvTy:IrType,
		recv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		methodName:String,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		rawArgs:Array<IrExpr>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan,
		?lowerType:Null<IrType>->TType<KotlinTyExt>,
		?view:IrView
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (isArrayIrType(recvTy)) {
			return switch (methodName) {
				case "push":
					var pushArgs = kArgs;
					if (kArgs.length == 1) {
						var elemIrTy:Null<IrType> = switch (unwrapTypeRef(recvTy)) {
							case TClass("Array", params) if (params.length == 1): params[0];
							case TClass("List", params) if (params.length == 1): params[0];
							case TClass("MutableList", params) if (params.length == 1): params[0];
							case _: null;
						};
						switch (recv.ty) {
							case TTyArray(elemTy, _):
								if (lowerType != null && elemIrTy != null) {
									pushArgs = [coerceRecordLitToTargetType(kArgs[0], elemIrTy, elemTy, lowerType, view)];
								} else {
									switch (elemTy) {
										case TTyNamed(_, elemName, _) if (!StringTools.startsWith(elemName, "AnonStruct_")):
											switch (kArgs[0].kind) {
												case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
													pushArgs = [CoreAst.mkExpr(ERecordLit(elemName, rfields), elemTy, kArgs[0].span)];
												case _:
											}
										case _:
									}
								}
							case _:
						}
					}
					CoreAst.mkExpr(ECall(TCTMethod(recv, "add"), pushArgs), kTy, span);
				case "pop":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "removeLast"), kArgs), kTy, span);
				case "shift":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "removeFirstOrNull"), kArgs), kTy, span);
				case "slice":
					if (kArgs.length >= 1) {
						var intTy = CoreAst.int32Type();
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), intTy, span);
						var lName = freshTmp("__sl_l");
						var nName = freshTmp("__sl_n");
						var pRawName = freshTmp("__sl_p");
						var sName = freshTmp("__sl_s");
						var lIdent = CoreAst.mkExpr(EIdent(lName), recv.ty, span);
						var nIdent = CoreAst.mkExpr(EIdent(nName), intTy, span);
						var pRawIdent = CoreAst.mkExpr(EIdent(pRawName), intTy, span);
						var sIdent = CoreAst.mkExpr(EIdent(sName), intTy, span);
						var posAdj = CoreAst.mkExpr(
							ECond(
								CoreAst.mkExpr(EBinary(TBLt, pRawIdent, zero), CoreAst.boolType(), span),
								CoreAst.mkExpr(EBinary(TBAdd, nIdent, pRawIdent), intTy, span),
								pRawIdent
							),
							intTy,
							span
						);
						var posClamped = CoreAst.mkExpr(ECall(TCTMethod(posAdj, "coerceIn"), [zero, nIdent]), intTy, span);
						var stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [
							SLocal(lName, recv.ty, TMFinal, recv, span),
							SLocal(nName, intTy, TMFinal, CoreAst.mkExpr(EField(lIdent, "size"), intTy, span), span),
							SLocal(pRawName, intTy, TMFinal, kArgs[0], span),
							SLocal(sName, intTy, TMFinal, posClamped, span)
						];
						var endExpr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = nIdent;
						if (kArgs.length >= 2) {
							var eRawName = freshTmp("__sl_e_raw");
							var eName = freshTmp("__sl_e");
							var eRawIdent = CoreAst.mkExpr(EIdent(eRawName), intTy, span);
							var endAdj = CoreAst.mkExpr(
								ECond(
									CoreAst.mkExpr(EBinary(TBLt, eRawIdent, zero), CoreAst.boolType(), span),
									CoreAst.mkExpr(EBinary(TBAdd, nIdent, eRawIdent), intTy, span),
									eRawIdent
								),
								intTy,
								span
							);
							var endClamped = CoreAst.mkExpr(ECall(TCTMethod(endAdj, "coerceIn"), [sIdent, nIdent]), intTy, span);
							stmts.push(SLocal(eRawName, intTy, TMFinal, kArgs[1], span));
							stmts.push(SLocal(eName, intTy, TMFinal, endClamped, span));
							endExpr = CoreAst.mkExpr(EIdent(eName), intTy, span);
						}
						var subCall = CoreAst.mkExpr(ECall(TCTMethod(lIdent, "subList"), [sIdent, endExpr]), kTy, span);
						var subCopy = CoreAst.mkExpr(ECall(TCTMethod(subCall, "toMutableList"), []), kTy, span);
						CoreAst.mkExpr(EBlockExpr(stmts, subCopy), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "toMutableList"), []), kTy, span);
					}
				case "copy":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "toMutableList"), []), kTy, span);
				case "concat":
					var added = CoreAst.mkExpr(ECall(TCTMethod(recv, "plus"), kArgs), kTy, span);
					CoreAst.mkExpr(ECall(TCTMethod(added, "toMutableList"), []), kTy, span);
				case "splice":
					if (kArgs.length >= 2) {
						var lVar = CoreAst.mkExpr(EIdent("__sp_l"), recv.ty, span);
						var sizeExpr = CoreAst.mkExpr(EField(lVar, "size"), CoreAst.int32Type(), span);
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
						var rawP = CoreAst.mkExpr(EIdent("__sp_p"), CoreAst.int32Type(), span);
						var rawN = CoreAst.mkExpr(EIdent("__sp_n"), CoreAst.int32Type(), span);
						var sVar = CoreAst.mkExpr(EIdent("__sp_s"), CoreAst.int32Type(), span);
						var eVar = CoreAst.mkExpr(EIdent("__sp_e"), CoreAst.int32Type(), span);
						var rVar = CoreAst.mkExpr(EIdent("__sp_r"), kTy, span);
						var pPlusLen = CoreAst.mkExpr(EBinary(TBAdd, rawP, sizeExpr), CoreAst.int32Type(), span);
						var negClamped = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBLt, pPlusLen, zero), CoreAst.boolType(), span), zero, pPlusLen), CoreAst.int32Type(), span);
						var posClamped = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBGt, rawP, sizeExpr), CoreAst.boolType(), span), sizeExpr, rawP), CoreAst.int32Type(), span);
						var sInit = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBLt, rawP, zero), CoreAst.boolType(), span), negClamped, posClamped), CoreAst.int32Type(), span);
						var sPlusN = CoreAst.mkExpr(EBinary(TBAdd, sVar, rawN), CoreAst.int32Type(), span);
						var eClamped = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBGt, sPlusN, sizeExpr), CoreAst.boolType(), span), sizeExpr, sPlusN), CoreAst.int32Type(), span);
						var eInit = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBLtEq, rawN, zero), CoreAst.boolType(), span), sVar, eClamped), CoreAst.int32Type(), span);
						var sub1 = CoreAst.mkExpr(ECall(TCTMethod(lVar, "subList"), [sVar, eVar]), kTy, span);
						var subCopy = CoreAst.mkExpr(ECall(TCTMethod(sub1, "toMutableList"), []), kTy, span);
						var sub2 = CoreAst.mkExpr(ECall(TCTMethod(lVar, "subList"), [sVar, eVar]), kTy, span);
						var clearCall = CoreAst.mkExpr(ECall(TCTMethod(sub2, "clear"), []), CoreAst.unitType(), span);
						CoreAst.mkExpr(EBlockExpr([
							SLocal("__sp_l", recv.ty, TMFinal, recv, span),
							SLocal("__sp_p", CoreAst.int32Type(), TMFinal, kArgs[0], span),
							SLocal("__sp_n", CoreAst.int32Type(), TMFinal, kArgs[1], span),
							SLocal("__sp_s", CoreAst.int32Type(), TMFinal, sInit, span),
							SLocal("__sp_e", CoreAst.int32Type(), TMFinal, eInit, span),
							SLocal("__sp_r", kTy, TMFinal, subCopy, span),
							SExpr(clearCall, span)
						], rVar), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "splice"), kArgs), kTy, span);
					}
				case "reverse":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "reverse"), []), kTy, span);
				case "insert":
					if (kArgs.length >= 2) {
						var lVar = CoreAst.mkExpr(EIdent("__ins_l"), recv.ty, span);
						var sizeExpr = CoreAst.mkExpr(EField(lVar, "size"), CoreAst.int32Type(), span);
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
						var rawP = CoreAst.mkExpr(EIdent("__ins_p"), CoreAst.int32Type(), span);
						var idxVar = CoreAst.mkExpr(EIdent("__ins_i"), CoreAst.int32Type(), span);
						var pPlusLen = CoreAst.mkExpr(EBinary(TBAdd, rawP, sizeExpr), CoreAst.int32Type(), span);
						var negClamped = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBLt, pPlusLen, zero), CoreAst.boolType(), span), zero, pPlusLen), CoreAst.int32Type(), span);
						var posClamped = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBGt, rawP, sizeExpr), CoreAst.boolType(), span), sizeExpr, rawP), CoreAst.int32Type(), span);
						var iInit = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBLt, rawP, zero), CoreAst.boolType(), span), negClamped, posClamped), CoreAst.int32Type(), span);
						CoreAst.mkExpr(EBlockExpr([
							SLocal("__ins_l", recv.ty, TMFinal, recv, span),
							SLocal("__ins_p", CoreAst.int32Type(), TMFinal, kArgs[0], span),
							SLocal("__ins_i", CoreAst.int32Type(), TMFinal, iInit, span)
						], CoreAst.mkExpr(ECall(TCTMethod(lVar, "add"), [idxVar, kArgs[1]]), kTy, span)), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "add"), kArgs), kTy, span);
					}
				case "unshift":
					if (kArgs.length == 1) {
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
						CoreAst.mkExpr(ECall(TCTMethod(recv, "add"), [zero, kArgs[0]]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "add"), kArgs), kTy, span);
					}
				case "join":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "joinToString"), kArgs), kTy, span);
				case "indexOf":
					if (kArgs.length == 2) {
						var listVar = CoreAst.mkExpr(EIdent("__idx_list"), recv.ty, span);
						var rawVar = CoreAst.mkExpr(EIdent("__idx_raw"), CoreAst.int32Type(), span);
						var fromVar = CoreAst.mkExpr(EIdent("__idx_from"), CoreAst.int32Type(), span);
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
						var negOne = CoreAst.mkExpr(ELit(TLInt("-1", 32, true)), CoreAst.int32Type(), span);
						var sizeExpr = CoreAst.mkExpr(EField(listVar, "size"), CoreAst.int32Type(), span);
						var rawPlusLen = CoreAst.mkExpr(EBinary(TBAdd, rawVar, sizeExpr), CoreAst.int32Type(), span);
						var fromInit = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBLt, rawVar, zero), CoreAst.boolType(), span), rawPlusLen, rawVar), CoreAst.int32Type(), span);
						var relVar = CoreAst.mkExpr(EIdent("__idx_rel"), CoreAst.int32Type(), span);
						var sub = CoreAst.mkExpr(ECall(TCTMethod(listVar, "subList"), [fromVar, sizeExpr]), recv.ty, span);
						var foundBlock = CoreAst.mkExpr(EBlockExpr([
							SLocal("__idx_rel", CoreAst.int32Type(), TMFinal, CoreAst.mkExpr(ECall(TCTMethod(sub, "indexOf"), [kArgs[0]]), CoreAst.int32Type(), span), span)
						], CoreAst.mkExpr(ECond(
							CoreAst.mkExpr(EBinary(TBLt, relVar, zero), CoreAst.boolType(), span),
							negOne,
							CoreAst.mkExpr(EBinary(TBAdd, fromVar, relVar), CoreAst.int32Type(), span)
						), CoreAst.int32Type(), span)), CoreAst.int32Type(), span);
						var condGe = CoreAst.mkExpr(EBinary(TBGtEq, fromVar, sizeExpr), CoreAst.boolType(), span);
						var branchPos = CoreAst.mkExpr(ECond(condGe, negOne, foundBlock), CoreAst.int32Type(), span);
						var condLe = CoreAst.mkExpr(EBinary(TBLtEq, fromVar, zero), CoreAst.boolType(), span);
						var bodyExpr = CoreAst.mkExpr(ECond(condLe, CoreAst.mkExpr(ECall(TCTMethod(listVar, "indexOf"), [kArgs[0]]), CoreAst.int32Type(), span), branchPos), CoreAst.int32Type(), span);
						CoreAst.mkExpr(EBlockExpr([
							SLocal("__idx_list", recv.ty, TMFinal, recv, span),
							SLocal("__idx_raw", CoreAst.int32Type(), TMFinal, kArgs[1], span),
							SLocal("__idx_from", CoreAst.int32Type(), TMFinal, fromInit, span)
						], bodyExpr), CoreAst.int32Type(), span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "indexOf"), kArgs), kTy, span);
					}
				case "lastIndexOf":
					if (kArgs.length == 2) {
						var listVar = CoreAst.mkExpr(EIdent("__idx_list"), recv.ty, span);
						var rawVar = CoreAst.mkExpr(EIdent("__idx_raw"), CoreAst.int32Type(), span);
						var fromVar = CoreAst.mkExpr(EIdent("__idx_from"), CoreAst.int32Type(), span);
						var zero = CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
						var one = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), span);
						var negOne = CoreAst.mkExpr(ELit(TLInt("-1", 32, true)), CoreAst.int32Type(), span);
						var sizeExpr = CoreAst.mkExpr(EField(listVar, "size"), CoreAst.int32Type(), span);
						var rawPlusLen = CoreAst.mkExpr(EBinary(TBAdd, rawVar, sizeExpr), CoreAst.int32Type(), span);
						var fromInit = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBLt, rawVar, zero), CoreAst.boolType(), span), rawPlusLen, rawVar), CoreAst.int32Type(), span);
						var endCand = CoreAst.mkExpr(EBinary(TBAdd, fromVar, one), CoreAst.int32Type(), span);
						var endExpr = CoreAst.mkExpr(ECond(CoreAst.mkExpr(EBinary(TBLt, endCand, sizeExpr), CoreAst.boolType(), span), endCand, sizeExpr), CoreAst.int32Type(), span);
						var sub = CoreAst.mkExpr(ECall(TCTMethod(listVar, "subList"), [zero, endExpr]), recv.ty, span);
						var bodyExpr = CoreAst.mkExpr(ECond(
							CoreAst.mkExpr(EBinary(TBLt, fromVar, zero), CoreAst.boolType(), span),
							negOne,
							CoreAst.mkExpr(ECall(TCTMethod(sub, "lastIndexOf"), [kArgs[0]]), CoreAst.int32Type(), span)
						), CoreAst.int32Type(), span);
						CoreAst.mkExpr(EBlockExpr([
							SLocal("__idx_list", recv.ty, TMFinal, recv, span),
							SLocal("__idx_raw", CoreAst.int32Type(), TMFinal, kArgs[1], span),
							SLocal("__idx_from", CoreAst.int32Type(), TMFinal, fromInit, span)
						], bodyExpr), CoreAst.int32Type(), span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "lastIndexOf"), kArgs), kTy, span);
					}
				case "contains" | "remove" | "filter":
					CoreAst.mkExpr(ECall(TCTMethod(recv, methodName), kArgs), kTy, span);
				case "map":
					var mapArgs = kArgs;
					if (mapArgs.length == 1) {
						switch (mapArgs[0].kind) {
							case EIdent(fnName):
								var pName = "__x";
								var elemTy = switch (recv.ty) {
									case TTyArray(et, _): et;
									case _: kTy;
								};
								var callExpr = CoreAst.mkExpr(
									ECall(TCTFreeFunc(fnName, null), [CoreAst.mkExpr(EIdent(pName), elemTy, span)]),
									kTy,
									span
								);
								mapArgs = [CoreAst.mkExpr(
									ELambda([{name: pName, label: pName, ty: elemTy, isOptional: false, isMutable: false, isInout: false, span: span}], kTy, TLBExpr(callExpr)),
									kTy,
									span
								)];
							case _:
						}
					}
					var mappedExpr = CoreAst.mkExpr(ECall(TCTMethod(recv, "map"), mapArgs), kTy, span);
					CoreAst.mkExpr(ECall(TCTMethod(mappedExpr, "toMutableList"), []), kTy, span);
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (isStringIrType(recvTy)) {
			return switch (methodName) {
				case "split":
					var isEmptySep = rawArgs.length == 1 && switch (rawArgs[0].kind) {
						case EConst(ICString("")): true;
						case _: false;
					};
					if (isEmptySep) {
						var itStr = CoreAst.mkExpr(
							ECall(TCTMethod(CoreAst.mkExpr(EIdent("it"), CoreAst.charType(), span), "toString"), []),
							CoreAst.stringType(),
							span
						);
						var lam = CoreAst.mkExpr(ELambda([], CoreAst.stringType(), TLBExpr(itStr)), CoreAst.stringType(), span);
						var mapped = CoreAst.mkExpr(ECall(TCTMethod(recv, "map"), [lam]), kTy, span);
						CoreAst.mkExpr(ECall(TCTMethod(mapped, "toMutableList"), []), kTy, span);
					} else {
						var sp = CoreAst.mkExpr(ECall(TCTMethod(recv, "split"), kArgs), kTy, span);
						CoreAst.mkExpr(ECall(TCTMethod(sp, "toMutableList"), []), kTy, span);
					}
				case "charCodeAt":
					if (kArgs.length > 0) {
						CoreAst.mkExpr(ECall(TCTFreeFunc(rtHelper("FPHelper.charCodeAt"), null), [recv, kArgs[0]]), CoreAst.nullableType(CoreAst.int32Type()), span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "charCodeAt"), kArgs), kTy, span);
					}
				case "substr":
					if (kArgs.length >= 2) {
						CoreAst.mkExpr(ECall(TCTFreeFunc(rtHelper("FPHelper.substr"), null), [recv, kArgs[0], kArgs[1]]), kTy, span);
					} else if (kArgs.length == 1) {
						CoreAst.mkExpr(ECall(TCTFreeFunc(rtHelper("FPHelper.substr"), null), [recv, kArgs[0]]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "substring"), kArgs), kTy, span);
					}
				case "substring":
					if (kArgs.length >= 2) {
						CoreAst.mkExpr(ECall(TCTFreeFunc(rtHelper("FPHelper.substring"), null), [recv, kArgs[0], kArgs[1]]), kTy, span);
					} else if (kArgs.length == 1) {
						CoreAst.mkExpr(ECall(TCTFreeFunc(rtHelper("FPHelper.substring"), null), [recv, kArgs[0]]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "substring"), kArgs), kTy, span);
					}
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
				case "get_length":
					CoreAst.mkExpr(EField(recv, "length"), CoreAst.int32Type(), span);
				case "add":
					CoreAst.mkExpr(ECall(TCTMethod(recv, "append"), kArgs), kTy, span);
				case "addSub":
					if (kArgs.length >= 3) {
						var s = kArgs[0];
						var pos = kArgs[1];
						var len = kArgs[2];
						var endExpr = CoreAst.mkExpr(EBinary(TBAdd, pos, len), CoreAst.int32Type(), span);
						CoreAst.mkExpr(ECall(TCTMethod(recv, "append"), [s, pos, endExpr]), kTy, span);
					} else if (kArgs.length == 2) {
						var s = kArgs[0];
						var pos = kArgs[1];
						var endExpr = CoreAst.mkExpr(EField(s, "length"), CoreAst.int32Type(), span);
						CoreAst.mkExpr(ECall(TCTMethod(recv, "append"), [s, pos, endExpr]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "append"), kArgs), kTy, span);
					}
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
				case "remove":
					var removed = CoreAst.mkExpr(ECall(TCTMethod(recv, "remove"), kArgs), CoreAst.nullableType(kTy), span);
					CoreAst.mkExpr(EBinary(TBNotEq, removed, CoreAst.mkExpr(ELit(TLNull), CoreAst.nullableType(kTy), span)), CoreAst.boolType(), span);
				case "clear":
					CoreAst.mkExpr(ECall(TCTMethod(recv, methodName), kArgs), kTy, span);
				case "keys" | "values":
					if (kArgs.length == 0) {
						CoreAst.mkExpr(EField(recv, methodName), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, methodName), kArgs), kTy, span);
					}
				case "toString":
					CoreAst.mkExpr(ELit(TLString("{}")), CoreAst.stringType(), span);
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
						var b = lowerArrayGet(recv, kArgs[0], kTy, span);
						var asInt = CoreAst.mkExpr(ECall(TCTMethod(b, "toInt"), []), CoreAst.int32Type(), span);
						var mask = CoreAst.mkExpr(ELit(TLInt("0xFF", 32, true)), CoreAst.int32Type(), span);
						CoreAst.mkExpr(EBinary(TBBitAnd, asInt, mask), CoreAst.int32Type(), span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "get"), kArgs), kTy, span);
					}
				case "set":
					if (kArgs.length >= 2) {
						var byteVal = CoreAst.mkExpr(ECall(TCTMethod(kArgs[1], "toByte"), []), kArgs[1].ty, span);
						CoreAst.mkExpr(ECall(TCTMethod(recv, "set"), [kArgs[0], byteVal]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "set"), kArgs), kTy, span);
					}
				case "blit":
					if (kArgs.length >= 4) {
						var intTy = CoreAst.int32Type();
						if (isSimplePureExpr(recv) && isSimplePureExpr(kArgs[0]) && isSimplePureExpr(kArgs[1]) && isSimplePureExpr(kArgs[2]) && isSimplePureExpr(kArgs[3])) {
							var endIdx = CoreAst.mkExpr(EBinary(TBAdd, kArgs[2], kArgs[3]), intTy, span);
							CoreAst.mkExpr(ECall(TCTMethod(kArgs[1], "copyInto"), [recv, kArgs[0], kArgs[2], endIdx]), kTy, span);
						} else {
							var dstName = freshTmp("__bl_dst");
							var dstPosName = freshTmp("__bl_dp");
							var srcName = freshTmp("__bl_src");
							var srcPosName = freshTmp("__bl_sp");
							var lenName = freshTmp("__bl_len");
							var dstIdent = CoreAst.mkExpr(EIdent(dstName), recv.ty, span);
							var dstPosIdent = CoreAst.mkExpr(EIdent(dstPosName), kArgs[0].ty, span);
							var srcIdent = CoreAst.mkExpr(EIdent(srcName), kArgs[1].ty, span);
							var srcPosIdent = CoreAst.mkExpr(EIdent(srcPosName), kArgs[2].ty, span);
							var lenIdent = CoreAst.mkExpr(EIdent(lenName), kArgs[3].ty, span);
							var endIdx = CoreAst.mkExpr(EBinary(TBAdd, srcPosIdent, lenIdent), intTy, span);
							var call = CoreAst.mkExpr(ECall(TCTMethod(srcIdent, "copyInto"), [dstIdent, dstPosIdent, srcPosIdent, endIdx]), kTy, span);
							CoreAst.mkExpr(EBlockExpr([
								SLocal(dstName, recv.ty, TMFinal, recv, span),
								SLocal(dstPosName, kArgs[0].ty, TMFinal, kArgs[0], span),
								SLocal(srcName, kArgs[1].ty, TMFinal, kArgs[1], span),
								SLocal(srcPosName, kArgs[2].ty, TMFinal, kArgs[2], span),
								SLocal(lenName, kArgs[3].ty, TMFinal, kArgs[3], span)
							], call), kTy, span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "blit"), kArgs), kTy, span);
					}
				case "sub":
					if (kArgs.length >= 2) {
						var intTy = CoreAst.int32Type();
						if (isSimplePureExpr(recv) && isSimplePureExpr(kArgs[0]) && isSimplePureExpr(kArgs[1])) {
							var endIdx = CoreAst.mkExpr(EBinary(TBAdd, kArgs[0], kArgs[1]), intTy, span);
							CoreAst.mkExpr(ECall(TCTMethod(recv, "copyOfRange"), [kArgs[0], endIdx]), kTy, span);
						} else {
							var bName = freshTmp("__bs_b");
							var posName = freshTmp("__bs_p");
							var lenName = freshTmp("__bs_l");
							var bIdent = CoreAst.mkExpr(EIdent(bName), recv.ty, span);
							var posIdent = CoreAst.mkExpr(EIdent(posName), kArgs[0].ty, span);
							var lenIdent = CoreAst.mkExpr(EIdent(lenName), kArgs[1].ty, span);
							var endIdx = CoreAst.mkExpr(EBinary(TBAdd, posIdent, lenIdent), intTy, span);
							var call = CoreAst.mkExpr(ECall(TCTMethod(bIdent, "copyOfRange"), [posIdent, endIdx]), kTy, span);
							CoreAst.mkExpr(EBlockExpr([
								SLocal(bName, recv.ty, TMFinal, recv, span),
								SLocal(posName, kArgs[0].ty, TMFinal, kArgs[0], span),
								SLocal(lenName, kArgs[1].ty, TMFinal, kArgs[1], span)
							], call), kTy, span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "copyOfRange"), kArgs), kTy, span);
					}
				case "fill":
					if (kArgs.length >= 3) {
						var intTy = CoreAst.int32Type();
						if (isSimplePureExpr(recv) && isSimplePureExpr(kArgs[0]) && isSimplePureExpr(kArgs[1]) && isSimplePureExpr(kArgs[2])) {
							var byteVal = CoreAst.mkExpr(ECall(TCTMethod(kArgs[2], "toByte"), []), kArgs[2].ty, span);
							var endIdx = CoreAst.mkExpr(EBinary(TBAdd, kArgs[0], kArgs[1]), intTy, span);
							CoreAst.mkExpr(ECall(TCTMethod(recv, "fill"), [byteVal, kArgs[0], endIdx]), kTy, span);
						} else {
							var bName = freshTmp("__bf_b");
							var posName = freshTmp("__bf_p");
							var lenName = freshTmp("__bf_l");
							var valName = freshTmp("__bf_v");
							var bIdent = CoreAst.mkExpr(EIdent(bName), recv.ty, span);
							var posIdent = CoreAst.mkExpr(EIdent(posName), kArgs[0].ty, span);
							var lenIdent = CoreAst.mkExpr(EIdent(lenName), kArgs[1].ty, span);
							var valIdent = CoreAst.mkExpr(EIdent(valName), kArgs[2].ty, span);
							var byteVal = CoreAst.mkExpr(ECall(TCTMethod(valIdent, "toByte"), []), kArgs[2].ty, span);
							var endIdx = CoreAst.mkExpr(EBinary(TBAdd, posIdent, lenIdent), intTy, span);
							var call = CoreAst.mkExpr(ECall(TCTMethod(bIdent, "fill"), [byteVal, posIdent, endIdx]), kTy, span);
							CoreAst.mkExpr(EBlockExpr([
								SLocal(bName, recv.ty, TMFinal, recv, span),
								SLocal(posName, kArgs[0].ty, TMFinal, kArgs[0], span),
								SLocal(lenName, kArgs[1].ty, TMFinal, kArgs[1], span),
								SLocal(valName, kArgs[2].ty, TMFinal, kArgs[2], span)
							], call), kTy, span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "fill"), kArgs), kTy, span);
					}
				case "getString":
					if (kArgs.length >= 2) {
						var intTy = CoreAst.int32Type();
						if (isSimplePureExpr(recv) && isSimplePureExpr(kArgs[0]) && isSimplePureExpr(kArgs[1])) {
							var endIdx = CoreAst.mkExpr(EBinary(TBAdd, kArgs[0], kArgs[1]), intTy, span);
							CoreAst.mkExpr(ECall(TCTMethod(recv, "decodeToString"), [kArgs[0], endIdx]), kTy, span);
						} else {
							var bName = freshTmp("__bg_b");
							var posName = freshTmp("__bg_p");
							var lenName = freshTmp("__bg_l");
							var bIdent = CoreAst.mkExpr(EIdent(bName), recv.ty, span);
							var posIdent = CoreAst.mkExpr(EIdent(posName), kArgs[0].ty, span);
							var lenIdent = CoreAst.mkExpr(EIdent(lenName), kArgs[1].ty, span);
							var endIdx = CoreAst.mkExpr(EBinary(TBAdd, posIdent, lenIdent), intTy, span);
							var call = CoreAst.mkExpr(ECall(TCTMethod(bIdent, "decodeToString"), [posIdent, endIdx]), kTy, span);
							CoreAst.mkExpr(EBlockExpr([
								SLocal(bName, recv.ty, TMFinal, recv, span),
								SLocal(posName, kArgs[0].ty, TMFinal, kArgs[0], span),
								SLocal(lenName, kArgs[1].ty, TMFinal, kArgs[1], span)
							], call), kTy, span);
						}
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "decodeToString"), kArgs), kTy, span);
					}
				case "setFloat":
					if (kArgs.length >= 2) {
						var wrapped = CoreAst.mkExpr(ECall(TCTFreeFunc("java.nio.ByteBuffer.wrap", null), [recv]), kTy, span);
						var le = CoreAst.mkExpr(ECall(TCTMethod(wrapped, "order"), [CoreAst.mkExpr(EIdent("java.nio.ByteOrder.LITTLE_ENDIAN"), kTy, span)]), kTy, span);
						var fv = CoreAst.mkExpr(ECall(TCTMethod(kArgs[1], "toFloat"), []), CoreAst.floatType(32, FRValue), span);
						CoreAst.mkExpr(ECall(TCTMethod(le, "putFloat"), [kArgs[0], fv]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "setFloat"), kArgs), kTy, span);
					}
				case "setDouble":
					if (kArgs.length >= 2) {
						var wrapped = CoreAst.mkExpr(ECall(TCTFreeFunc("java.nio.ByteBuffer.wrap", null), [recv]), kTy, span);
						var le = CoreAst.mkExpr(ECall(TCTMethod(wrapped, "order"), [CoreAst.mkExpr(EIdent("java.nio.ByteOrder.LITTLE_ENDIAN"), kTy, span)]), kTy, span);
						var dv = CoreAst.mkExpr(ECall(TCTMethod(kArgs[1], "toDouble"), []), CoreAst.floatType(64, FRValue), span);
						CoreAst.mkExpr(ECall(TCTMethod(le, "putDouble"), [kArgs[0], dv]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "setDouble"), kArgs), kTy, span);
					}
				case "getFloat":
					if (kArgs.length >= 1) {
						var wrapped = CoreAst.mkExpr(ECall(TCTFreeFunc("java.nio.ByteBuffer.wrap", null), [recv]), kTy, span);
						var le = CoreAst.mkExpr(ECall(TCTMethod(wrapped, "order"), [CoreAst.mkExpr(EIdent("java.nio.ByteOrder.LITTLE_ENDIAN"), kTy, span)]), kTy, span);
						var gf = CoreAst.mkExpr(ECall(TCTMethod(le, "getFloat"), [kArgs[0]]), CoreAst.floatType(32, FRValue), span);
						CoreAst.mkExpr(ECall(TCTMethod(gf, "toDouble"), []), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "getFloat"), kArgs), kTy, span);
					}
				case "getDouble":
					if (kArgs.length >= 1) {
						var wrapped = CoreAst.mkExpr(ECall(TCTFreeFunc("java.nio.ByteBuffer.wrap", null), [recv]), kTy, span);
						var le = CoreAst.mkExpr(ECall(TCTMethod(wrapped, "order"), [CoreAst.mkExpr(EIdent("java.nio.ByteOrder.LITTLE_ENDIAN"), kTy, span)]), kTy, span);
						CoreAst.mkExpr(ECall(TCTMethod(le, "getDouble"), [kArgs[0]]), kTy, span);
					} else {
						CoreAst.mkExpr(ECall(TCTMethod(recv, "getDouble"), kArgs), kTy, span);
					}
				case _:
					CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
			};
		}
		if (methodName == "toLowerCase" && kArgs.length == 0) {
			return CoreAst.mkExpr(ECall(TCTMethod(recv, "lowercase"), []), kTy, span);
		}
		if (methodName == "toUpperCase" && kArgs.length == 0) {
			return CoreAst.mkExpr(ECall(TCTMethod(recv, "uppercase"), []), kTy, span);
		}
		if (methodName == "get_message" && kArgs.length == 0) {
			var msgExpr = CoreAst.mkExpr(EField(recv, "message"), CoreAst.nullableType(CoreAst.stringType()), span);
			return CoreAst.mkExpr(EExt(KEElvis(msgExpr, CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), span))), CoreAst.stringType(), span);
		}
		return CoreAst.mkExpr(ECall(TCTMethod(recv, KotlinNameEscape.escape(methodName)), kArgs), kTy, span);
	}

	static function lowerMathField(
		fieldName:String,
		kTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var floatCls = switch (kTy) {
			case TTyFloat(32, _) | TTyNullable(TTyFloat(32, _)): "Float";
			case _: "Double";
		};
		return switch (fieldName) {
			case "PI":
				CoreAst.mkExpr(EQualifiedIdent("kotlin.math", "PI"), kTy, span);
			case "POSITIVE_INFINITY":
				CoreAst.mkExpr(EQualifiedIdent(floatCls, "POSITIVE_INFINITY"), kTy, span);
			case "NEGATIVE_INFINITY":
				CoreAst.mkExpr(EQualifiedIdent(floatCls, "NEGATIVE_INFINITY"), kTy, span);
			case "NaN":
				CoreAst.mkExpr(EQualifiedIdent(floatCls, "NaN"), kTy, span);
			case _:
				CoreAst.mkExpr(EQualifiedIdent("kotlin.math", KotlinNameEscape.escape(fieldName)), kTy, span);
		};
	}

	static function lowerMathCall(
		methodName:String,
		kArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		rawArgs:Array<IrExpr>,
		kTy:TType<KotlinTyExt>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var retBits = switch (kTy) {
			case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
			case _: 64;
		};
		return switch (methodName) {
			case "floor" | "ceil":
				if (kArgs.length > 0) {
					var argBits = switch (kArgs[0].ty) {
						case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
						case _: 64;
					};
					var rTy = CoreAst.floatType(argBits, FRValue);
					var fArg = switch (kArgs[0].ty) {
						case TTyFloat(_, _): kArgs[0];
						case _: CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toDouble"), []), CoreAst.floatType(64, FRValue), span);
					};
					var callExpr = CoreAst.mkExpr(ECall(TCTStaticMethod("kotlin.math", methodName), [fArg]), rTy, span);
					switch (kTy) {
						case TTyScalar(TSInt64):
							CoreAst.mkExpr(ECall(TCTMethod(callExpr, "toLong"), []), kTy, span);
						case TTyScalar(TSInt16):
							var asInt = CoreAst.mkExpr(ECall(TCTMethod(callExpr, "toInt"), []), CoreAst.int32Type(), span);
							CoreAst.mkExpr(ECall(TCTMethod(asInt, "toShort"), []), kTy, span);
						case TTyScalar(TSInt8):
							var asInt = CoreAst.mkExpr(ECall(TCTMethod(callExpr, "toInt"), []), CoreAst.int32Type(), span);
							CoreAst.mkExpr(ECall(TCTMethod(asInt, "toByte"), []), kTy, span);
						case TTyScalar(TSInt32):
							CoreAst.mkExpr(ECall(TCTMethod(callExpr, "toInt"), []), kTy, span);
						case _:
							callExpr;
					}
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("kotlin.math", methodName), kArgs), kTy, span);
				}
			case "round":
				if (kArgs.length > 0) {
					var argBits = switch (kArgs[0].ty) {
						case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
						case _: 64;
					};
					var rTy = CoreAst.floatType(argBits, FRValue);
					var half = CoreAst.mkExpr(ELit(TLFloat("0.5", argBits)), rTy, span);
					var sum = CoreAst.mkExpr(EBinary(TBAdd, kArgs[0], half), rTy, span);
					var floored = CoreAst.mkExpr(ECall(TCTStaticMethod("kotlin.math", "floor"), [sum]), rTy, span);
					CoreAst.mkExpr(ECall(TCTMethod(floored, "toInt"), []), CoreAst.int32Type(), span);
				} else {
					CoreAst.mkExpr(ECall(TCTStaticMethod("kotlin.math", "round"), kArgs), kTy, span);
				}
			case "pow":
				var dArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				var i = 0;
				while (i < kArgs.length) {
					var arg = kArgs[i];
					var isF = i < rawArgs.length && isFloatIrType(rawArgs[i].ty);
					var argBits = switch (arg.ty) {
						case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
						case _: 64;
					};
					var dArg = switch (arg.kind) {
						case ELit(TLInt(raw, _, _)):
							CoreAst.mkExpr(ELit(TLFloat(raw + ".0", 64)), CoreAst.floatType(64, FRValue), span);
						case _:
							if (isF && argBits == 64) arg else CoreAst.mkExpr(ECall(TCTMethod(arg, "toDouble"), []), CoreAst.floatType(64, FRValue), span);
					};
					dArgs.push(dArg);
					i = i + 1;
				}
				var powCall = CoreAst.mkExpr(ECall(TCTStaticMethod("java.lang.Math", "pow"), dArgs), CoreAst.floatType(64, FRValue), span);
				if (retBits == 32) {
					CoreAst.mkExpr(ECall(TCTMethod(powCall, "toFloat"), []), CoreAst.floatType(32, FRValue), span);
				} else {
					powCall;
				}
			case "max" | "min":
				var mArgs = kArgs;
				if (kArgs.length == 2 && rawArgs.length == 2) {
					var isFloat0 = isFloatIrType(rawArgs[0].ty);
					var isFloat1 = isFloatIrType(rawArgs[1].ty);
					if (isFloat0 && !isFloat1) {
						var coerced1 = switch (kArgs[1].kind) {
							case ELit(TLInt(raw, _, _)):
								CoreAst.mkExpr(ELit(TLFloat(raw + ".0", retBits)), CoreAst.floatType(retBits, FRValue), span);
							case _:
								switch (kArgs[1].ty) {
									case TTyFloat(w, _) if (w == retBits): kArgs[1];
									case _: CoreAst.mkExpr(ECall(TCTMethod(kArgs[1], retBits == 32 ? "toFloat" : "toDouble"), []), CoreAst.floatType(retBits, FRValue), span);
								};
						};
						mArgs = [kArgs[0], coerced1];
					} else if (!isFloat0 && isFloat1) {
						var coerced0 = switch (kArgs[0].kind) {
							case ELit(TLInt(raw, _, _)):
								CoreAst.mkExpr(ELit(TLFloat(raw + ".0", retBits)), CoreAst.floatType(retBits, FRValue), span);
							case _:
								switch (kArgs[0].ty) {
									case TTyFloat(w, _) if (w == retBits): kArgs[0];
									case _: CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], retBits == 32 ? "toFloat" : "toDouble"), []), CoreAst.floatType(retBits, FRValue), span);
								};
						};
						mArgs = [coerced0, kArgs[1]];
					}
				}
				CoreAst.mkExpr(ECall(TCTStaticMethod("kotlin.math", methodName), mArgs), kTy, span);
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
				var rnd = CoreAst.mkExpr(ECall(TCTStaticMethod("Math", "random"), []), CoreAst.floatType(64, FRValue), span);
				if (retBits == 32) {
					CoreAst.mkExpr(ECall(TCTMethod(rnd, "toFloat"), []), CoreAst.floatType(32, FRValue), span);
				} else {
					rnd;
				}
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
		lowerType:Null<IrType>->TType<KotlinTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (methodName) {
			case "string":
				if (kArgs.length > 0) {
					var strArg = switch (kArgs[0].kind) {
						case ECall(TCTMethod(recv, "toInt"), []):
							switch (recv.kind) {
								case ECall(TCTStaticMethod("kotlin.math", "floor"), [_]):
									CoreAst.mkExpr(ECall(TCTMethod(recv, "toLong"), []), CoreAst.int64Type(), kArgs[0].span);
								case _:
									kArgs[0];
							}
						case _:
							kArgs[0];
					};
					toStringCall(strArg, span);
				} else {
					CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), span);
				}
			case "int":
				if (kArgs.length > 0) {
					switch (kArgs[0].kind) {
						case EBinary(TBDiv, dL, dR):
							var iL = unwrapIntFromFloatCast(dL);
							var iR = unwrapIntFromFloatCast(dR);
							if (iL != null && iR != null && isSameIntScalarTy(iL.ty, iR.ty)) {
								var intDiv = CoreAst.mkExpr(EBinary(TBDiv, iL, iR), iL.ty, span);
								var isInt64 = switch (iL.ty) {
									case TTyScalar(TSInt64): true;
									case _: false;
								};
								var kIsInt32 = switch (kTy) {
									case TTyScalar(TSInt32): true;
									case _: false;
								};
								if (isInt64 && kIsInt32) {
									return CoreAst.mkExpr(ECall(TCTMethod(intDiv, "toInt"), []), kTy, span);
								}
								return intDiv;
							}
						case _:
					}
					CoreAst.mkExpr(ECall(TCTMethod(kArgs[0], "toInt"), []), kTy, span);
				} else {
					CoreAst.mkExpr(ELit(TLInt("0", 32, true)), kTy, span);
				}
			case "parseInt":
				if (kArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTFreeFunc(rtHelper("FPHelper.parseInt"), null), [kArgs[0]]), kTy, span);
				} else {
					CoreAst.mkExpr(ELit(TLNull), kTy, span);
				}
			case "parseFloat":
				var bits = switch (kTy) {
					case TTyFloat(w, _) | TTyNullable(TTyFloat(w, _)): w;
					case _: activeFloatBits;
				};
				var fTy = CoreAst.floatType(bits, FRValue);
				var fnName = bits == 32 ? rtHelper("FPHelper.parseFloat32") : rtHelper("FPHelper.parseFloat");
				if (kArgs.length > 0) {
					CoreAst.mkExpr(ECall(TCTFreeFunc(fnName, null), [kArgs[0]]), fTy, span);
				} else {
					var nanCls = bits == 32 ? "Float" : "Double";
					CoreAst.mkExpr(EQualifiedIdent(nanCls, "NaN"), fTy, span);
				}
			case "isOfType":
				if (kArgs.length >= 2) {
					var targetTy = kTy;
					if (rawArgs.length >= 2) {
						switch (rawArgs[1].kind) {
							case ETypeExpr(name):
								var sym = resolveTypeSymbol(name, ownership);
								var resolved = sym != "" ? sym : name;
								targetTy = CoreAst.namedType(resolved, resolved, []);
							case _:
								targetTy = lowerType(rawArgs[1].ty);
						}
					}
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
		if (KotlinLowerType.activePrivateTypeRenames != null) {
			var renamed = KotlinLowerType.activePrivateTypeRenames.get(fullName);
			if (renamed != null) {
				return renamed;
			}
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
		switch (expr.ty) {
			case TTyFloat(_, _):
				return CoreAst.mkExpr(ECall(TCTFreeFunc(rtHelper("FPHelper.formatFloat"), null), [expr]), CoreAst.stringType(), span);
			case TTyNamed(_, "HashMap" | "MutableMap" | "Map", _):
				return CoreAst.mkExpr(ELit(TLString("{}")), CoreAst.stringType(), span);
			case _:
				return CoreAst.mkExpr(ECall(TCTMethod(expr, "toString"), []), CoreAst.stringType(), span);
		}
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

	public static var activeFloatBits:Int = 64;
	public static var activeRuntimePackage:String = "boring.runtime";

	public static function rtHelper(name:String):String {
		var pkg = (activeRuntimePackage != null && activeRuntimePackage != "") ? activeRuntimePackage : "boring.runtime";
		return pkg + "." + name;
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
			case _: activeFloatBits;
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

	public static function isFloatIrType(ty:Null<IrType>):Bool {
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
			case TClass("Array", _) | TClass("std.Array", _) | TClass("List", _) | TClass("MutableList", _)
				| TClass("ReadOnlyArray", _) | TClass("std.ReadOnlyArray", _) | TClass("haxe.ds.ReadOnlyArray", _):
				true;
			case TAbstract("ReadOnlyArray", _, _) | TAbstract("std.ReadOnlyArray", _, _) | TAbstract("haxe.ds.ReadOnlyArray", _, _):
				true;
			case TAbstract(_, _, underlying):
				isArrayIrType(underlying);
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
				| TClass("haxe.ds.StringMap", _) | TClass("haxe.ds.IntMap", _) | TClass("StringMap", _)
				| TClass("Map", _) | TClass("haxe.ds.Map", _) | TClass("IMap", _) | TClass("haxe.Constraints.IMap", _):
				true;
			case TAbstract("haxe.ds.HashMap" | "HashMap" | "std.HashMap" | "haxe.ds.StringMap" | "haxe.ds.IntMap" | "StringMap" | "Map" | "haxe.ds.Map", _, _):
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
			case [TTypedef(fa, _, pa, _), TTypedef(fb, _, pb, _)] if (fa == fb && pa.length == pb.length):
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

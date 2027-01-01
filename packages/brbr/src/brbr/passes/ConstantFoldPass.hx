package brbr.passes;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrUnOp;
import bir.IrModule.IrProgram;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.FloatPrecision;

/**
 * The result of a folded real-valued constant.
 */
enum FoldedReal {
	FRNan;
	FRPosInfinity;
	FRNegInfinity;
	FRZero(negative:Bool);
	FRLeastNonzero(negative:Bool);
}

/**
 * Deliberately narrow compile-time evaluation of fully literal arithmetic
 * over `bir.IrExpr`.
 *
 * Migrated from `packages/compiler/ConstantFold.hx`:
 * - A float division whose operands are both numeric literals and whose
 *   divisor is zero folds to the IEEE quotient (`NaN` for zero numerator,
 *   signed infinity otherwise).
 * - A float literal whose magnitude lies outside the target precision's
 *   representable range folds to signed zero (underflow, including the exact
 *   IEEE-754 half-step tie-to-even boundary), signed infinity (overflow), or
 *   `FRLeastNonzero` for values rounding to the minimum subnormal.
 */
class ConstantFoldPass {
	public static inline final FOLDED_META:String = ":foldedReal";

	public static var lastFoldCount:Int = 0;

	public static function run(view:IrView, ctx:CompileContext):Void {
		var res = foldProgramReturning(view.program, FloatPrecision.isF32(ctx));
		view.program = res.program;
		lastFoldCount = res.count;
	}

	/** Fold a literal/literal float division with a literal zero divisor. */
	public static function floatDivision(l:IrExpr, r:IrExpr):Null<FoldedReal> {
		var left = numericLiteral(l);
		var right = numericLiteral(r);
		if (left == null || right == null) {
			return null;
		}
		if (right.value != 0) {
			return null;
		}
		return left.value == 0 ? FRNan : ((left.negative != right.negative) ? FRNegInfinity : FRPosInfinity);
	}

	/**
	 * Fold a float literal that the target precision cannot represent to
	 * the value its runtime conversion yields. In-range literals return null.
	 */
	public static function outOfRangeLiteral(source:String, isF32:Bool):Null<FoldedReal> {
		var value = Std.parseFloat(source);
		if (Math.isNaN(value)) {
			return null;
		}
		var negative = value < 0 || negativeSpelling(source);
		var magnitude = Math.abs(value);
		if (magnitude == 0) {
			if (isNonZeroFloatSpelling(source)) {
				return FRZero(negative);
			}
			return null;
		}
		if (isF32) {
			// Exact IEEE-754 binary32 RNE overflow boundary: (2 - 2^-24) * 2^127.
			var f32OverflowBoundary = 3.4028235677973366e+38;
			var f32MinSubnormal = 1.401298464324817e-45;
			if (magnitude >= f32OverflowBoundary) {
				return negative ? FRNegInfinity : FRPosInfinity;
			}
			var f32HalfMinSubnormal = 0.5 * f32MinSubnormal;
			if (magnitude <= f32HalfMinSubnormal) {
				return FRZero(negative);
			}
			if (magnitude <= f32MinSubnormal) {
				return FRLeastNonzero(negative);
			}
			return null;
		}
		var f64Max = 1.7976931348623157e+308;
		var f64MinSubnormal = 4.9e-324;
		if (magnitude > f64Max) {
			return negative ? FRNegInfinity : FRPosInfinity;
		}
		var f64HalfMinSubnormal = 0.5 * f64MinSubnormal;
		if (magnitude <= f64HalfMinSubnormal) {
			return FRZero(negative);
		}
		if (magnitude <= f64MinSubnormal) {
			return FRLeastNonzero(negative);
		}
		return null;
	}

	static function isNonZeroFloatSpelling(source:String):Bool {
		var s = StringTools.trim(source);
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c == "e".code || c == "E".code || c == "p".code || c == "P".code) {
				break;
			}
			if ((c >= "1".code && c <= "9".code) || (c >= "a".code && c <= "f".code) || (c >= "A".code && c <= "F".code)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isFloatType(ty:bir.IrTypes.IrType):Bool {
		return switch (ty) {
			case TFloat(_): true;
			case _: false;
		};
	}

	public static function foldedRealTag(folded:FoldedReal):String {
		return switch (folded) {
			case FRNan: "nan";
			case FRPosInfinity: "pos_inf";
			case FRNegInfinity: "neg_inf";
			case FRZero(negative): negative ? "neg_zero" : "pos_zero";
			case FRLeastNonzero(negative): negative ? "neg_least_nonzero" : "least_nonzero";
		};
	}

	public static function foldProgram(program:IrProgram, isF32:Bool):Int {
		return foldProgramReturning(program, isF32).count;
	}

	public static function foldProgramReturning(program:IrProgram, isF32:Bool):{program:IrProgram, count:Int} {
		var count = 0;
		var mi = 0;
		while (mi < program.modules.length) {
			var di = 0;
			while (di < program.modules[mi].decls.length) {
				var updated = switch (program.modules[mi].decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							var cr = foldField(d.ctor, isF32);
							d.ctor = cr.field;
							count = count + cr.count;
						}
						var fr = foldFields(d.fields, isF32);
						d.fields = fr.fields;
						count = count + fr.count;
						var sr = foldFields(d.statics, isF32);
						d.statics = sr.fields;
						count = count + sr.count;
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							var cr = foldField(d.ctor, isF32);
							d.ctor = cr.field;
							count = count + cr.count;
						}
						var fr = foldFields(d.fields, isF32);
						d.fields = fr.fields;
						count = count + fr.count;
						var sr = foldFields(d.statics, isF32);
						d.statics = sr.fields;
						count = count + sr.count;
						IDInterface(d);
					case IDAbstract(d):
						var fr = foldFields(d.fields, isF32);
						d.fields = fr.fields;
						count = count + fr.count;
						var sr = foldFields(d.statics, isF32);
						d.statics = sr.fields;
						count = count + sr.count;
						IDAbstract(d);
					case other:
						other;
				};
				program.modules[mi].decls[di] = updated;
				di = di + 1;
			}
			mi = mi + 1;
		}
		return {program: program, count: count};
	}

	static function foldFields(fields:Array<IrField>, isF32:Bool):{fields:Array<IrField>, count:Int} {
		var count = 0;
		var i = 0;
		while (i < fields.length) {
			var r = foldField(fields[i], isF32);
			fields[i] = r.field;
			count = count + r.count;
			i = i + 1;
		}
		return {fields: fields, count: count};
	}

	static function foldField(field:IrField, isF32:Bool):{field:IrField, count:Int} {
		var count = 0;
		if (field.init != null) {
			var res = foldExprWithCount(field.init, isF32);
			field.init = res.expr;
			count = count + res.folded;
		}
		switch (field.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				if (func.body != null) {
					var res = foldExprWithCount(func.body, isF32);
					func.body = res.expr;
					field.kind = IFKMethod(func);
					count = count + res.folded;
				}
		}
		return {field: field, count: count};
	}

	public static function foldExpr(e:IrExpr, isF32:Bool):IrExpr {
		return foldExprWithCount(e, isF32).expr;
	}

	public static function foldExprWithCount(e:IrExpr, isF32:Bool):{expr:IrExpr, folded:Int} {
		var count = 0;
		function rewrite(node:IrExpr):IrExpr {
			switch (node.kind) {
				case EMeta(meta, _) if (meta.name == FOLDED_META):
					return node;
				case EBinOp(BODiv, lhs, rhs) if (isFloatType(node.ty)):
					var folded = floatDivision(lhs, rhs);
					if (folded != null) {
						count = count + 1;
						return ExprNorm.cloneExpr(node, EMeta({name: FOLDED_META, params: [foldedRealTag(folded)]}, node));
					}
				case EConst(ICFloat(src)):
					var foldedLit = outOfRangeLiteral(src, isF32);
					if (foldedLit != null) {
						count = count + 1;
						return ExprNorm.cloneExpr(node, EMeta({name: FOLDED_META, params: [foldedRealTag(foldedLit)]}, node));
					}
				case _:
			}
			return ExprNorm.mapChildren(node, rewrite);
		}
		var out = rewrite(e);
		return {expr: out, folded: count};
	}

	static function numericLiteral(e:IrExpr):Null<{value:Float, negative:Bool}> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EConst(ICFloat(f)):
				var v = Std.parseFloat(f);
				if (Math.isNaN(v)) {
					null;
				} else {
					{value: v, negative: v < 0 || (v == 0 && negativeSpelling(f))};
				}
			case EConst(ICInt(i)):
				{value: (i : Float), negative: i < 0};
			case EUnOp(UONeg, _, inner):
				var n = numericLiteral(inner);
				if (n == null) {
					null;
				} else {
					{value: -n.value, negative: n.value == 0 ? !n.negative : -n.value < 0};
				}
			case _:
				null;
		};
	}

	static function negativeSpelling(source:String):Bool {
		var s = StringTools.trim(source);
		return s.length > 0 && s.charAt(0) == "-";
	}
}

package brbr.printer;

import brbr.tast.CoreAst;

enum Assoc {
	ALeft;
	ARight;
	ANone;
}

enum PrintSide {
	PSRoot;
	PSLeft;
	PSRight;
	PSOperand;
	PSCallee;
	PSReceiver;
	PSArg;
	PSCond;
	PSLambdaBody;
}

typedef PrecEntry = {
	prec:Int,
	assoc:Assoc
}

enum PrecOp {
	POClosureOrBlock;
	POAssign;
	POTernary;
	PONullCoalesce;
	POBoolOr;
	POBoolAnd;
	POEquality;
	POCompare;
	POTypeCheck;
	POBitOr;
	POBitXor;
	POBitAnd;
	POShift;
	PORange;
	POAddSub;
	POMulDivMod;
	POCast;
	POUnary;
	POPostfix;
	POAtomic;
}

/**
 * Shared five-target operator precedence table and parenthesization rules
 * for the Target AST pretty printer.
 */
class PrecedenceTable {
	public static function lookup(target:TTarget, op:PrecOp):PrecEntry {
		return switch (target) {
			case TTRust: lookupRust(op);
			case TTTypeScript: lookupTypeScript(op);
			case TTDart: lookupDart(op);
			case TTKotlin: lookupKotlin(op);
			case TTSwift: lookupSwift(op);
		};
	}

	public static function binOpPrec(target:TTarget, op:TBinOp):PrecEntry {
		return lookup(target, binOpToPrecOp(op));
	}

	public static function binOpToPrecOp(op:TBinOp):PrecOp {
		return switch (op) {
			case TBAdd | TBSub: POAddSub;
			case TBMul | TBDiv | TBMod: POMulDivMod;
			case TBEq | TBNotEq: POEquality;
			case TBLt | TBLtEq | TBGt | TBGtEq: POCompare;
			case TBBoolAnd: POBoolAnd;
			case TBBoolOr: POBoolOr;
			case TBBitAnd: POBitAnd;
			case TBBitOr: POBitOr;
			case TBBitXor: POBitXor;
			case TBShl | TBShr | TBUShr: POShift;
		};
	}

	public static function needsParens(
		target:TTarget,
		parent:PrecEntry,
		parentOp:Null<PrecOp>,
		child:PrecEntry,
		childOp:PrecOp,
		side:PrintSide,
		childIsClosureOrBlock:Bool,
		childIsStructLit:Bool,
		childIsObjectLit:Bool,
		parentUnOp:Null<TUnOp>,
		childUnOp:Null<TUnOp>
	):Bool {
		switch (side) {
			case PSRoot | PSArg:
				return false;
			case PSCond:
				if (target == TTRust && childIsStructLit) {
					return true;
				}
				return false;
			case PSLambdaBody:
				if (target == TTTypeScript && childIsObjectLit) {
					return true;
				}
				return false;
			case PSCallee:
				if (childIsClosureOrBlock || childOp == POClosureOrBlock) {
					return true;
				}
			case PSReceiver:
				if (childIsClosureOrBlock || childOp == POClosureOrBlock || childOp == POCast || childOp == POUnary || childOp == POTernary || isBinaryPrecOp(childOp)) {
					return true;
				}
			case PSLeft | PSRight | PSOperand:
		}

		// TypeScript TS5076: nullish coalescing mixed directly with && or ||.
		if (target == TTTypeScript && parentOp != null) {
			if (isNullCoalesceLogicalConflict(parentOp, childOp)) {
				return true;
			}
		}

		// Lexical rule: prevent adjacent unary operators from merging into -- or ++.
		if (parentOp == POUnary && childOp == POUnary && hasUnaryTokenMergeHazard(parentUnOp, childUnOp)) {
			return true;
		}

		if (child.prec < parent.prec) {
			return true;
		}
		if (child.prec == parent.prec) {
			if (parent.assoc == ANone || child.assoc == ANone) {
				return true;
			}
			if (side == PSLeft && parent.assoc == ARight) {
				return true;
			}
			if (side == PSRight && parent.assoc == ALeft) {
				return true;
			}
		}
		return false;
	}

	static function isBinaryPrecOp(op:PrecOp):Bool {
		return switch (op) {
			case POAssign | PONullCoalesce | POBoolOr | POBoolAnd | POEquality | POCompare | POTypeCheck | POBitOr | POBitXor | POBitAnd | POShift | PORange | POAddSub | POMulDivMod:
				true;
			case POClosureOrBlock | POTernary | POCast | POUnary | POPostfix | POAtomic:
				false;
		};
	}

	static function isNullCoalesceLogicalConflict(parentOp:PrecOp, childOp:PrecOp):Bool {
		var parentIsLogical = (parentOp == POBoolAnd || parentOp == POBoolOr);
		var childIsLogical = (childOp == POBoolAnd || childOp == POBoolOr);
		if (parentOp == PONullCoalesce && childIsLogical) {
			return true;
		}
		if (childOp == PONullCoalesce && parentIsLogical) {
			return true;
		}
		return false;
	}

	static function hasUnaryTokenMergeHazard(parentUnOp:Null<TUnOp>, childUnOp:Null<TUnOp>):Bool {
		if (parentUnOp == null || childUnOp == null) {
			return false;
		}
		return switch (parentUnOp) {
			case TUNeg:
				switch (childUnOp) {
					case TUNeg: true;
					case TUNot | TUBitNot | TUPlus: false;
				};
			case TUPlus:
				switch (childUnOp) {
					case TUPlus: true;
					case TUNeg | TUNot | TUBitNot: false;
				};
			case TUNot | TUBitNot:
				false;
		};
	}

	static function lookupRust(op:PrecOp):PrecEntry {
		return switch (op) {
			case POClosureOrBlock: {prec: 1, assoc: ANone};
			case POAssign: {prec: 2, assoc: ARight};
			case POTernary: {prec: 3, assoc: ARight};
			case PONullCoalesce: {prec: 4, assoc: ANone};
			case POBoolOr: {prec: 5, assoc: ALeft};
			case POBoolAnd: {prec: 6, assoc: ALeft};
			case POEquality: {prec: 7, assoc: ANone};
			case POCompare: {prec: 7, assoc: ANone};
			case POTypeCheck: {prec: 8, assoc: ANone};
			case POBitOr: {prec: 8, assoc: ALeft};
			case POBitXor: {prec: 9, assoc: ALeft};
			case POBitAnd: {prec: 10, assoc: ALeft};
			case POShift: {prec: 11, assoc: ALeft};
			case PORange: {prec: 11, assoc: ANone};
			case POAddSub: {prec: 12, assoc: ALeft};
			case POMulDivMod: {prec: 13, assoc: ALeft};
			case POCast: {prec: 14, assoc: ALeft};
			case POUnary: {prec: 15, assoc: ARight};
			case POPostfix: {prec: 16, assoc: ALeft};
			case POAtomic: {prec: 100, assoc: ANone};
		};
	}

	static function lookupTypeScript(op:PrecOp):PrecEntry {
		return switch (op) {
			case POClosureOrBlock: {prec: 1, assoc: ANone};
			case POAssign: {prec: 2, assoc: ARight};
			case POTernary: {prec: 3, assoc: ARight};
			case PONullCoalesce: {prec: 4, assoc: ARight};
			case POBoolOr: {prec: 5, assoc: ALeft};
			case POBoolAnd: {prec: 6, assoc: ALeft};
			case POBitOr: {prec: 7, assoc: ALeft};
			case POBitXor: {prec: 8, assoc: ALeft};
			case POBitAnd: {prec: 9, assoc: ALeft};
			case POEquality: {prec: 10, assoc: ALeft};
			case POCompare: {prec: 11, assoc: ALeft};
			case POTypeCheck: {prec: 11, assoc: ANone};
			case POCast: {prec: 11, assoc: ALeft};
			case POShift: {prec: 12, assoc: ALeft};
			case PORange: {prec: 12, assoc: ANone};
			case POAddSub: {prec: 13, assoc: ALeft};
			case POMulDivMod: {prec: 14, assoc: ALeft};
			case POUnary: {prec: 16, assoc: ARight};
			case POPostfix: {prec: 17, assoc: ALeft};
			case POAtomic: {prec: 100, assoc: ANone};
		};
	}

	static function lookupDart(op:PrecOp):PrecEntry {
		return switch (op) {
			case POClosureOrBlock: {prec: 1, assoc: ANone};
			case POAssign: {prec: 2, assoc: ARight};
			case POTernary: {prec: 3, assoc: ARight};
			case PONullCoalesce: {prec: 4, assoc: ALeft};
			case POBoolOr: {prec: 5, assoc: ALeft};
			case POBoolAnd: {prec: 6, assoc: ALeft};
			case POEquality: {prec: 7, assoc: ANone};
			case POCompare: {prec: 8, assoc: ANone};
			case POTypeCheck: {prec: 8, assoc: ANone};
			case POCast: {prec: 8, assoc: ANone};
			case POBitOr: {prec: 9, assoc: ALeft};
			case POBitXor: {prec: 10, assoc: ALeft};
			case POBitAnd: {prec: 11, assoc: ALeft};
			case POShift: {prec: 12, assoc: ALeft};
			case PORange: {prec: 12, assoc: ANone};
			case POAddSub: {prec: 13, assoc: ALeft};
			case POMulDivMod: {prec: 14, assoc: ALeft};
			case POUnary: {prec: 16, assoc: ARight};
			case POPostfix: {prec: 17, assoc: ALeft};
			case POAtomic: {prec: 100, assoc: ANone};
		};
	}

	static function lookupKotlin(op:PrecOp):PrecEntry {
		return switch (op) {
			case POClosureOrBlock: {prec: 1, assoc: ANone};
			case POAssign: {prec: 2, assoc: ARight};
			case POTernary: {prec: 3, assoc: ANone};
			case POBoolOr: {prec: 5, assoc: ALeft};
			case POBoolAnd: {prec: 6, assoc: ALeft};
			case POEquality: {prec: 7, assoc: ALeft};
			case POCompare: {prec: 8, assoc: ALeft};
			case POTypeCheck: {prec: 9, assoc: ANone};
			case PONullCoalesce: {prec: 10, assoc: ALeft};
			case POBitOr: {prec: 11, assoc: ALeft};
			case POBitXor: {prec: 11, assoc: ALeft};
			case POBitAnd: {prec: 11, assoc: ALeft};
			case POShift: {prec: 11, assoc: ALeft};
			case PORange: {prec: 12, assoc: ANone};
			case POAddSub: {prec: 13, assoc: ALeft};
			case POMulDivMod: {prec: 14, assoc: ALeft};
			case POCast: {prec: 15, assoc: ALeft};
			case POUnary: {prec: 16, assoc: ARight};
			case POPostfix: {prec: 17, assoc: ALeft};
			case POAtomic: {prec: 100, assoc: ANone};
		};
	}

	static function lookupSwift(op:PrecOp):PrecEntry {
		return switch (op) {
			case POClosureOrBlock: {prec: 1, assoc: ANone};
			case POAssign: {prec: 2, assoc: ARight};
			case POTernary: {prec: 3, assoc: ARight};
			case POBoolOr: {prec: 5, assoc: ALeft};
			case POBoolAnd: {prec: 6, assoc: ALeft};
			case POEquality: {prec: 7, assoc: ANone};
			case POCompare: {prec: 7, assoc: ANone};
			case PONullCoalesce: {prec: 10, assoc: ARight};
			case POTypeCheck: {prec: 11, assoc: ANone};
			case POCast: {prec: 11, assoc: ANone};
			case PORange: {prec: 12, assoc: ANone};
			case POAddSub: {prec: 13, assoc: ALeft};
			case POBitOr: {prec: 13, assoc: ALeft};
			case POBitXor: {prec: 13, assoc: ALeft};
			case POMulDivMod: {prec: 14, assoc: ALeft};
			case POBitAnd: {prec: 14, assoc: ALeft};
			case POShift: {prec: 15, assoc: ANone};
			case POUnary: {prec: 16, assoc: ARight};
			case POPostfix: {prec: 17, assoc: ALeft};
			case POAtomic: {prec: 100, assoc: ANone};
		};
	}
}

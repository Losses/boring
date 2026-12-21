package brbr.policy;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrUnOp;
import bir.IrTypes.IrType;

/**
 * Key/value pair replacing `Map<Int, IrExpr>` for synthetic value-type locals.
 */
typedef LocalExprBinding = {
	varId:Int,
	expr:IrExpr
}

/** Shared decision callbacks for synthetic value-type lowering over `bir`. */
typedef ValueTypeQueries = {
	var markedAbstractOfType:Null<IrType>->Null<IrAbstractDecl>;
	var localValues:IrExpr->Array<LocalExprBinding>;
	var activeAbstract:Void->Null<IrAbstractDecl>;
	var activeField:IrAbstractDecl->Null<String>->Null<IrField>;
	var activeFieldName:Void->Null<String>;
	var isOperatorField:IrAbstractDecl->IrField->Bool;
	var binaryOperatorField:IrAbstractDecl->IrBinOp->Null<IrField>;
	var unaryOperatorField:IrAbstractDecl->IrUnOp->Null<IrField>;
	var stripValue:IrExpr->IrExpr;
	var wrapNative:Bool;
}

enum ValueTypePlanKind {
	ValueTypeFallback;
	ValueTypeBinary(op:IrBinOp, left:IrExpr, right:IrExpr);
	ValueTypeUnary(op:IrUnOp, subject:IrExpr);
}

/**
 * Resolves the target-independent part of a synthetic value-type operation.
 * Zero `haxe.macro.*`, zero `haxe.ds.Map`.
 */
class ValueTypePlan {
	public var abstractDecl:Null<IrAbstractDecl>;
	public var locals:Array<LocalExprBinding>;
	public var kind:ValueTypePlanKind;
	public var field:Null<IrField>;
	public var nativeOperator:Bool;
	public var wrapperRequired:Bool;

	public static function planValueTypeSynthetic(
		wrapper:IrExpr,
		value:IrExpr,
		queries:ValueTypeQueries
	):ValueTypePlan {
		var result = new ValueTypePlan();
		result.locals = queries.localValues(wrapper);
		result.kind = ValueTypeFallback;
		result.field = null;
		result.nativeOperator = false;
		result.wrapperRequired = false;
		var abs = queries.markedAbstractOfType(wrapper.ty);
		if (abs == null) {
			result.abstractDecl = null;
			return result;
		}
		result.abstractDecl = abs;
		var activeAbs = queries.activeAbstract();
		var activeName = queries.activeFieldName();
		var activeField = activeAbs != null && activeName != null ? queries.activeField(activeAbs, activeName) : null;
		result.nativeOperator = activeAbs != null && activeField != null
			&& activeAbs.fullName == abs.fullName
			&& queries.isOperatorField(abs, activeField);
		switch (queries.stripValue(value).kind) {
			case EBinOp(op, left, right):
				result.kind = ValueTypeBinary(op, left, right);
				result.field = queries.binaryOperatorField(abs, op);
				result.wrapperRequired = queries.wrapNative && result.nativeOperator
					&& result.field != null && activeName != null && result.field.name == activeName;
			case EUnOp(op, _, subject):
				result.kind = ValueTypeUnary(op, subject);
				result.field = queries.unaryOperatorField(abs, op);
				result.wrapperRequired = queries.wrapNative && result.nativeOperator
					&& result.field != null && activeName != null && result.field.name == activeName;
			case _:
		}
		return result;
	}

	function new() {}
}

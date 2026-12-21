package brbr.policy;

import bir.IrTypes.IrType;

/**
 * The role a lowered value plays at a consumption site. Each role
 * determines how coerce converts the lowered value to valid target text.
 */
enum DestinationRole {
	/** An if/while condition or the subject of boolean negation. */
	Condition;
	/** Operand of an arithmetic operator. */
	ArithmeticOperand;
	/** Bound of a for-loop range. */
	RangeBound;
	/** Receiver of a member access (field read, method call). */
	Receiver(memberKind:String);
	/** Argument passed to a function parameter. */
	Argument(param:String);
	/** Right-hand side of an assignment. */
	Assignment(target:String);
	/** Return value that must satisfy the declared return type. */
	Return(spec:String);
	/** Argument to string concatenation (may propagate null). */
	StringConcatArgument;
	/** Value whose result is discarded. */
	Discard;
}

/**
 * A destination: what the consuming site needs from a lowered value.
 */
typedef Destination = {
	var type:Null<IrType>;
	var admitsAbsence:Bool;
	var role:DestinationRole;
	var errorSlot:Null<String>;
}

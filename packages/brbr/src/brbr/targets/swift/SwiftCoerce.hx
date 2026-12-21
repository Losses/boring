package brbr.targets.swift;

import bir.IrAst.IrSpan;
import brbr.pipeline.CompileContext;
import brbr.policy.Destination;
import brbr.policy.Destination.DestinationRole;
import brbr.policy.LoweredValue.Lowered;
import brbr.policy.LoweredValue.Presence;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayBoundaryPlan;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayOptionality;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayPresenceFact;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayStorageOp;

/** Presence-axis forms for array boundaries (seven-row policy). */
enum SwiftArrayPresenceForm {
	Bare;
	Map;
	Unwrap;
	ForceUnwrap;
	Null;
	Reject;
}

/** GP-ABLATE: Presence ablates the presence axis; Role(role) ablates one destination role. */
enum SwiftCoerceAblate {
	None;
	AxisPresence;
	Role(role:DestinationRole);
}

/**
 * Swift-side single conversion entry (I2/I3) with two-axis array boundary
 * composition. Pure Boring migration of
 * `legacy Swift compiler/SwiftCoerce.hx` — zero
 * runtime enum reflection, zero macro APIs.
 */
class SwiftCoerce {
	/**
	 * Nil-merge emission keeping the single-site coercion guarantee.
	 */
	public static function coalesce(inner:String, fallback:String, ?span:IrSpan):String {
		return "(" + inner + " ?? " + fallback + ")";
	}

	/** Coerces a lowered value to match the destination's presence requirements. */
	public static function coerce(value:Lowered, dest:Destination, ?ctx:CompileContext):String {
		var out = value.text;
		switch (ablate(ctx)) {
			case Role(r) if (roleTag(r) == roleTag(dest.role)):
				return out;
			case _:
		}
		switch (dest.role) {
			case Argument(_):
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence):
						out = out + "!";
					case _:
				}
			case Assignment(_):
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence && !StringTools.endsWith(out, "!")):
						out = out + "!";
					case _:
				}
			case Receiver(_) | ArithmeticOperand | StringConcatArgument:
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence && !StringTools.endsWith(out, "!")):
						out = isBareLocal(out) ? (out + "!") : ("(" + out + ")!");
					case _:
				}
			case _:
		}
		return out;
	}

	/**
	 * A lowered text that is a bare Swift identifier (optionally backticked)
	 * accepts a postfix `!` directly; any other expression needs parens.
	 */
	static function isBareLocal(text:String):Bool {
		return ~/^[A-Za-z_][A-Za-z0-9_]*$/.match(text) || ~/^`[A-Za-z_][A-Za-z0-9_]*`$/.match(text);
	}

	/** Presence form from flow-aware facts. */
	public static function arrayPresenceForm(
		optionality:SwiftArrayOptionality,
		presenceFact:SwiftArrayPresenceFact,
		admitsAbsence:Bool
	):SwiftArrayPresenceForm {
		return switch (optionality) {
			case RequiredOperand if (presenceFact == GuardProvenPresent): ForceUnwrap;
			case RequiredOperand: Bare;
			case OptionalOperand if (admitsAbsence): Map;
			case OptionalOperand: Unwrap;
		};
	}

	/** Two-axis composition over the storage operation. */
	public static function renderBoundary(
		form:SwiftArrayPresenceForm,
		op:SwiftArrayStorageOp,
		operand:String,
		elementText:Null<String>
	):String {
		return switch (op) {
			case KeepPrepared:
				switch (form) {
					case Unwrap: "(" + operand + "!)";
					case ForceUnwrap: operand + "!";
					case Bare | Map | Null | Reject: operand;
				}
			case ToReadOnlyView:
				switch (form) {
					case Bare: "ReadOnlyArray(" + operand + ")";
					case Map: "(" + operand + ").map { ReadOnlyArray($0) }";
					case Unwrap: "ReadOnlyArray(" + operand + "!)";
					case ForceUnwrap: "ReadOnlyArray(" + operand + "!)";
					case Null | Reject: operand;
				}
			case ToMutableArray:
				switch (form) {
					case Bare: operand + ".toMutableArray()";
					case Map: "(" + operand + ").map { $0.toMutableArray() }";
					case Unwrap: "(" + operand + "!).toMutableArray()";
					case ForceUnwrap: operand + "!.toMutableArray()";
					case Null | Reject: operand;
				}
			case ContextualReadOnlyEmpty:
				"ReadOnlyArray<" + (elementText != null ? elementText : "Any") + ">()";
		};
	}

	/**
	 * Compose the presence axis over the storage plan for one array boundary.
	 */
	public static function coerceArrayBoundary(
		operand:String,
		dest:Destination,
		optionality:SwiftArrayOptionality,
		plan:SwiftArrayBoundaryPlan,
		elementText:Null<String>,
		?ctx:CompileContext
	):{text:String, optionality:SwiftArrayOptionality} {
		switch (ablate(ctx)) {
			case AxisPresence:
				return {text: operand, optionality: optionality};
			case Role(r) if (roleTag(r) == roleTag(dest.role)):
				return {text: operand, optionality: optionality};
			case _:
		}
		var form = arrayPresenceForm(optionality, plan.presenceFact, dest.admitsAbsence);
		return {
			text: renderBoundary(form, plan.operation, operand, elementText),
			optionality: resultOptionality(form)
		};
	}

	static function resultOptionality(form:SwiftArrayPresenceForm):SwiftArrayOptionality {
		return switch (form) {
			case Map | Null: OptionalOperand;
			case Bare | Unwrap | ForceUnwrap | Reject: RequiredOperand;
		};
	}

	public static function ablate(?ctx:CompileContext):SwiftCoerceAblate {
		if (ctx == null) {
			return None;
		}
		var raw = ctx.definedValue("swift_coerce_ablate");
		if (raw == "Presence") {
			return AxisPresence;
		}
		var role = parseAblateRole(raw);
		if (role != null) {
			return Role(role);
		}
		return None;
	}

	static function parseAblateRole(raw:Null<String>):Null<DestinationRole> {
		return switch (raw) {
			case "Argument": Argument("");
			case "Assignment": Assignment("");
			case "Receiver": Receiver("");
			case "ArithmeticOperand": ArithmeticOperand;
			case "StringConcatArgument": StringConcatArgument;
			case "Condition": Condition;
			case "RangeBound": RangeBound;
			case "Discard": Discard;
			case _: null;
		};
	}

	static function roleTag(role:DestinationRole):String {
		return switch (role) {
			case Condition: "Condition";
			case ArithmeticOperand: "ArithmeticOperand";
			case RangeBound: "RangeBound";
			case Receiver(_): "Receiver";
			case Argument(_): "Argument";
			case Assignment(_): "Assignment";
			case Return(_): "Return";
			case StringConcatArgument: "StringConcatArgument";
			case Discard: "Discard";
		};
	}
}

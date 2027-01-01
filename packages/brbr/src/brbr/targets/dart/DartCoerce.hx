package brbr.targets.dart;

import bir.IrAst.IrSpan;
import brbr.pipeline.CompileContext;
import brbr.policy.Destination;
import brbr.policy.Destination.DestinationRole;
import brbr.policy.LoweredValue.Lowered;
import brbr.policy.LoweredValue.Presence;

/**
 * Optional diagnostic record emitted by DartCoerce when a coercion or
 * ablation event occurs.
 */
typedef DartCoerceEvent = {
	span:Null<IrSpan>,
	role:String,
	presence:String,
	admitsAbsence:Bool,
	emitted:Null<String>
}

/**
 * GP-ABLATE: Role(role) ablates one destination role.
 */
enum DartCoerceAblate {
	None;
	Role(role:DestinationRole);
}

/**
 * Dart-side single conversion entry.
 *
 * Dart's null assertion is the postfix "!", so the per-role conversion
 * parenthesizes a non-bare value before appending "!" for Argument,
 * Assignment, Receiver, ArithmeticOperand and StringConcatArgument,
 * guarding against double-unwrapping via endsWith("!").
 */
class DartCoerce {
	public final events:Array<DartCoerceEvent>;
	final ctx:Null<CompileContext>;

	public function new(?ctx:CompileContext) {
		this.ctx = ctx;
		this.events = [];
	}

	public function resetEvents():Void {
		while (events.length > 0) {
			events.pop();
		}
	}

	/** Converts a lowered value to satisfy `dest`, recording coercion events. */
	public function coerce(value:Lowered, dest:Destination):String {
		var out = value.text;
		var role = roleName(dest.role);
		var presence = presenceName(value.presence);

		switch (ablate(ctx)) {
			case Role(r) if (roleName(r) == role):
				if (presence == "MaybeAbsent" && !dest.admitsAbsence) {
					recordCoerce(value.span, role, presence, dest.admitsAbsence, null);
				}
				return out;
			case _:
		}

		switch (dest.role) {
			case Argument(_):
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence):
						out = isBareLocal(out) ? (out + "!") : ("(" + out + ")!");
						recordCoerce(value.span, role, presence, dest.admitsAbsence, "!");
					case _:
				}
			case Assignment(_):
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence && !StringTools.endsWith(out, "!")):
						out = isBareLocal(out) ? (out + "!") : ("(" + out + ")!");
						recordCoerce(value.span, role, presence, dest.admitsAbsence, "!");
					case _:
				}
			case Receiver(_) | ArithmeticOperand | StringConcatArgument:
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence && !StringTools.endsWith(out, "!")):
						out = isBareLocal(out) ? (out + "!") : ("(" + out + ")!");
						recordCoerce(value.span, role, presence, dest.admitsAbsence, "!");
					case _:
				}
			case _:
		}
		return out;
	}

	/**
	 * A lowered text that is a bare Dart identifier accepts a postfix "!"
	 * directly; any other expression needs parens so the postfix applies to
	 * the whole value.
	 */
	public static function isBareLocal(text:String):Bool {
		return ~/^[A-Za-z_][A-Za-z0-9_]*$/.match(text);
	}

	public static function ablate(?ctx:CompileContext):DartCoerceAblate {
		if (ctx == null) {
			return None;
		}
		var raw = ctx.definedValue("dart_coerce_ablate");
		var role = parseAblateRole(raw);
		if (role != null) {
			return Role(role);
		}
		return None;
	}

	/** GP-ABLATE role name to a DestinationRole; null when unrecognised. */
	public static function parseAblateRole(raw:Null<String>):Null<DestinationRole> {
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

	public static function roleName(role:DestinationRole):String {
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

	public static function presenceName(presence:Presence):String {
		return switch (presence) {
			case Present: "Present";
			case MaybeAbsent: "MaybeAbsent";
			case NullLiteral: "NullLiteral";
			case Unreachable: "Unreachable";
		};
	}

	function recordCoerce(span:Null<IrSpan>, role:String, presence:String, admitsAbsence:Bool, emitted:Null<String>):Void {
		events.push({
			span: span,
			role: role,
			presence: presence,
			admitsAbsence: admitsAbsence,
			emitted: emitted
		});
	}
}

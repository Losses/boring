package brbr.targets.kotlin;

import bir.IrAst.IrSpan;
import brbr.pipeline.CompileContext;
import brbr.policy.Destination;
import brbr.policy.Destination.DestinationRole;
import brbr.policy.LoweredValue.Lowered;
import brbr.policy.LoweredValue.Presence;

/**
 * Recorded coercion diagnostic entry for ablation/verification checks.
 */
typedef CoerceRecord = {
	span:Null<IrSpan>,
	role:String,
	presence:String,
	admitsAbsence:Bool,
	emitted:String
}

/**
 * The single conversion entry point for Kotlin lowering.
 * Takes a lowered value and the destination it must satisfy, produces
 * the correct target text (presence axis: `== true`, `!!`, `?.`, `.`).
 *
 * Pure Boring migration of KotlinCoerce: explicit enum switching,
 * pure BIR inputs, zero mutable static globals.
 */
class KotlinCoerce {
	public final records:Array<CoerceRecord>;
	final ablated:Null<DestinationRole>;

	public function new(?ctx:CompileContext) {
		this.records = [];
		this.ablated = ctx != null ? parseAblateRole(ctx.definedValue("kotlin_coerce_ablate")) : null;
	}

	/**
	 * Convert a lowered value for its destination.
	 *
	 * Condition + MaybeAbsent appends ` == true` (Haxe null-falsy
	 * semantics: null matches false in a Haxe condition).
	 */
	public function coerce(value:Lowered, dest:Destination):String {
		var out = value.text;
		var role = roleTag(dest.role);
		var presence = presenceTag(value.presence);
		if (ablated != null && roleTag(ablated) == role) {
			return out;
		}
		switch (dest.role) {
			case Condition:
				switch (value.presence) {
					case MaybeAbsent:
						out = out + " == true";
						record(value.span, role, presence, dest.admitsAbsence, "== true");
					case _:
				}
			case ArithmeticOperand:
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence):
						out = isAtomicAppendTarget(out) ? out + "!!" : "(" + out + ")!!";
						record(value.span, role, presence, dest.admitsAbsence, "!!");
					case _:
				}
			case RangeBound:
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence):
						out = isAtomicAppendTarget(out) ? out + "!!" : "(" + out + ")!!";
						record(value.span, role, presence, dest.admitsAbsence, "!!");
					case _:
				}
			case Argument(_):
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence):
						out = isAtomicAppendTarget(out) ? out + "!!" : "(" + out + ")!!";
						record(value.span, role, presence, dest.admitsAbsence, "!!");
					case _:
				}
			case Receiver(memberKind):
				if (memberKind == "Method") {
					switch (value.presence) {
						case MaybeAbsent if (!dest.admitsAbsence):
							out = isAtomicAppendTarget(out) ? out + "!!" : "(" + out + ")!!";
							record(value.span, role, presence, dest.admitsAbsence, "!!");
						case _:
					}
				} else {
					switch (value.presence) {
						case MaybeAbsent:
							out = (isAtomicAppendTarget(out) ? out : "(" + out + ")") + "?.";
							record(value.span, role, presence, dest.admitsAbsence, "?.");
						case Present:
							out = (isAtomicAppendTarget(out) ? out : "(" + out + ")") + ".";
							record(value.span, role, presence, dest.admitsAbsence, ".");
						case _:
					}
				}
			case Assignment(_):
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence):
						out = isAtomicAppendTarget(out) ? out + "!!" : "(" + out + ")!!";
						record(value.span, role, presence, dest.admitsAbsence, "!!");
					case _:
				}
			case StringConcatArgument:
				// Kotlin string concatenation accepts nullable operands and renders "null", matching Haxe.
				// Emitting `!!` here crashes at runtime whenever a nullable field or value is interpolated.
				if (dest.admitsAbsence) {
					// Keep operand nullable without forcing a non-null assertion.
				}
			case Return(_):
				switch (value.presence) {
					case MaybeAbsent if (!dest.admitsAbsence):
						out = isAtomicAppendTarget(out) ? out + "!!" : "(" + out + ")!!";
						record(value.span, role, presence, dest.admitsAbsence, "!!");
					case _:
				}
			case Discard:
		}
		return out;
	}

	/**
	 * True when `text` is a postfix-atomic Kotlin expression so an appended
	 * `!!` binds to the whole expression without extra parentheses.
	 */
	public static function isAtomicAppendTarget(text:String):Bool {
		var depth = 0;
		var i = 0;
		var n = text.length;
		while (i < n) {
			var c = text.charAt(i);
			switch (c) {
				case "(" | "[":
					depth = depth + 1;
				case ")" | "]":
					depth = depth - 1;
					if (depth < 0) {
						return false;
					}
				case "{" | "}":
					if (depth == 0) {
						return false;
					}
				case ".":
					if (depth == 0 && i + 1 < n && text.charAt(i + 1) == ".") {
						return false;
					}
				case " " | "+" | "-" | "*" | "/" | "%" | "<" | ">" | "=" | "!" | "&" | "|" | "," | ":" | ";":
					if (depth == 0) {
						return false;
					}
				case "?":
					if (depth == 0 && !(i + 1 < n && text.charAt(i + 1) == ".")) {
						return false;
					}
				case _:
			}
			i = i + 1;
		}
		return depth == 0;
	}

	function record(span:Null<IrSpan>, role:String, presence:String, admitsAbsence:Bool, emitted:String):Void {
		records.push({
			span: span,
			role: role,
			presence: presence,
			admitsAbsence: admitsAbsence,
			emitted: emitted
		});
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

	static function presenceTag(presence:Presence):String {
		return switch (presence) {
			case Present: "Present";
			case MaybeAbsent: "MaybeAbsent";
			case NullLiteral: "NullLiteral";
			case Unreachable: "Unreachable";
		};
	}

	static function parseAblateRole(raw:Null<String>):Null<DestinationRole> {
		if (raw == null) {
			return null;
		}
		return switch (raw) {
			case "Condition": Condition;
			case "ArithmeticOperand": ArithmeticOperand;
			case "RangeBound": RangeBound;
			case "StringConcatArgument": StringConcatArgument;
			case "Argument": Argument("");
			case "Receiver": Receiver("");
			case "Discard": Discard;
			case "Assignment": Assignment("");
			case "Return": Return("");
			case _: null;
		};
	}
}

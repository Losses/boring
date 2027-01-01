package brbr.policy;

import brbr.pipeline.CompileContext;

/**
 * Target precision of the Haxe Float type, shared by every brbr target
 * (feature spec 23). The switch selects the generated representation of
 * every Float in one compilation; the wire format is unaffected.
 *
 * - `float-precision=f64` (or the absent define): `f64`, `Double`, `number`.
 * - `float-precision=f32`: `f32` on Rust and `Float` on Kotlin; TypeScript
 *   and Dart reject the compilation at startup.
 */
class FloatPrecision {
	/** True when the compilation uses binary32. Reports an error on any value outside f64/f32. */
	public static function isF32(ctx:CompileContext):Bool {
		var value = ctx.definedValue("float-precision");
		if (value == null || value == "f64") {
			return false;
		}
		if (value == "f32") {
			return true;
		}
		ctx.error("float-precision accepts f64 or f32");
		return false;
	}

	/** Validates that the active target supports the selected float-precision mode. */
	public static function checkTarget(ctx:CompileContext):Bool {
		if (!ctx.needsFloatPrecisionCheck()) {
			return true;
		}
		if (isF32(ctx)) {
			final label = switch (ctx.target.targetName) {
				case "dart": "Dart";
				case "ts": "TypeScript";
				case other: other;
			};
			ctx.error(label + " target does not support -D float-precision=f32; use f64 (double)");
			return false;
		}
		return true;
	}
}

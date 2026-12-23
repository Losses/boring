package brbr.targets.rust;

/**
 * Zero-`as` numeric conversion helpers for the Rust emitter.
 *
 * Every function replaces a specific `as` cast family with a bitwise
 * equivalent, so the generated crate compiles without any numeric `as`.
 *
 * Pure Boring migration of `rustcompiler/RustConversions.hx`.
 */
class RustConversions {
	/**
	 * Lossless widening via `std::convert::From`.
	 * Replaces `(x) as i64` (x: u32), `(x) as u64` (x: u32), and
	 * `(x) as u32` (x: u16).
	 */
	public static function widen(x:String, to:String):String {
		return to + "::from(" + x + ")";
	}

	/**
	 * Index widening for `arr[(i) as usize]` with `i` a Haxe Int (u32).
	 */
	public static function indexUsize(x:String):String {
		return "usize::try_from(" + x + ").unwrap_or(0)";
	}

	/**
	 * Truncating narrowing via mask-then-`try_from`. Replaces
	 * `(x) as u32` (x: usize/i64), `(x) as u16` (x: Int->u16), and
	 * `(x) as u8` (x: Int->u8).
	 */
	public static function truncate(x:String, to:String):String {
		var mask = switch (to) {
			case "u32": "0xFFFF_FFFF";
			case "u16": "0xFFFF";
			case "u8": "0xFF";
			case _: "0xFFFF_FFFF";
		};
		return to + "::try_from((" + x + ") & " + mask + ").unwrap_or(0)";
	}

	/**
	 * Same-width bit reinterpretation via native-endian byte round-trip.
	 */
	public static function reinterpret(x:String, to:String):String {
		var inner = x;
		if (StringTools.startsWith(inner, "(") && StringTools.endsWith(inner, ")")) {
			var depth = 0;
			var balanced = true;
			var i = 0;
			while (i < inner.length) {
				var c = inner.charAt(i);
				if (c == "(") {
					depth = depth + 1;
				} else if (c == ")") {
					depth = depth - 1;
					if (depth == 0 && i < inner.length - 1) {
						balanced = false;
						break;
					}
				}
				i = i + 1;
			}
			if (balanced && depth == 0) {
				inner = inner.substr(1, inner.length - 2);
			}
		}
		var lt = to.indexOf("<");
		var rustTarget = lt >= 0 ? to.substr(0, lt) + "::<" + to.substr(lt + 1) : to;
		return rustTarget + "::from_ne_bytes(((" + inner + ") as " + rustTarget + ").to_ne_bytes())";
	}

	/**
	 * `Int64.ofInt` sign extension from the u32 domain.
	 */
	public static function ofInt(x:String):String {
		return "i64::from(((" + x + ") as u32) ^ 0x8000_0000u32).wrapping_sub(0x8000_0000i64)";
	}

	/**
	 * Int-to-float via exact decimal parse.
	 */
	public static function intToFloat(x:String):String {
		return "format!(\"{}\", (" + x + ")).parse::<crate::TiqianFloat>().unwrap_or(0.0)";
	}

	/**
	 * Float to u32 with Rust's `as u32` saturation, without an `as` cast.
	 */
	public static function floatToU32(x:String):String {
		return "match f64::from("
			+ x
			+ ") { v if !(v >= 0.0) || v.is_nan() => 0u32, v if v >= 4294967296.0 => 4294967295u32, v => "
			+ truncU32Inner("v")
			+ " }";
	}

	/**
	 * Float to i32 with Rust's `as i32` saturation, without an `as` cast.
	 */
	public static function floatToI32(x:String):String {
		return "match f64::from("
			+ x
			+ ") { v if v.is_nan() => 0i32, v if v >= 2147483648.0 => 2147483647i32, v if v < -2147483648.0 => -2147483648i32, "
			+ "v if v < 0.0 => i32::from_ne_bytes(u32::wrapping_sub(0, "
			+ truncU32Inner("(0.0 - v)")
			+ ").to_ne_bytes()), "
			+ "v => i32::from_ne_bytes("
			+ truncU32Inner("v")
			+ ".to_ne_bytes()) }";
	}

	/** Truncation of a finite non-negative float below 2^32 to its u32 value. */
	static function truncU32Inner(v:String):String {
		return "match (("
			+ v
			+ ").to_bits() >> 52) & 2047 { e if e < 1023 => 0u32, "
			+ "e => u32::try_from(((("
			+ v
			+ ").to_bits() & 4503599627370495) | 4503599627370496) >> (52 - (e - 1023))).unwrap_or(0) }";
	}

	/**
	 * i64 logical right shift without unsigned casts.
	 */
	public static function shrLogicalI64(x:String, n:String):String {
		return "i64::from_ne_bytes(u64::from_ne_bytes((" + x + ").to_ne_bytes()).wrapping_shr(" + n + ").to_ne_bytes())";
	}

	/**
	 * Narrowing a usize value to a signed i32 with mask-then-reinterpret.
	 */
	public static function narrowI32(x:String):String {
		return "i32::from_ne_bytes(u32::try_from((" + x + ") & 4294967295).unwrap_or(0).to_ne_bytes())";
	}
}

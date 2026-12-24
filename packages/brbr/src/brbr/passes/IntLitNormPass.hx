package brbr.passes;

import brbr.tast.CoreAst.TLit;

/**
 * Arbitrary-string-safe integer and IEEE 754 floating-point literal
 * normalization for the BIR -> Core AST boundary.
 *
 * Avoids 32-bit host Int overflow and string-length heuristics when wrapping
 * signed i32 literals in [2147483648, 4294967295] via two's complement.
 */
class IntLitNormPass {
	static final I32_HALF:String = "2147483648";
	static final TWO_POW_32:String = "4294967296";

	public static function normalizeIntLit(rawDecimal:String, bits:Int, isSigned:Bool):TLit {
		var s = trimAscii(rawDecimal);
		var negative = false;
		if (s.length > 0) {
			var first = s.charCodeAt(0);
			if (first == 45) {
				negative = true;
				s = s.substr(1);
			} else if (first == 43) {
				s = s.substr(1);
			}
		}
		var digits = stripLeadingZeros(s);
		if (digits == "0") {
			return TLInt("0", bits, isSigned);
		}
		if (bits == 32 && isSigned) {
			var rem = modAbs(digits, TWO_POW_32);
			if (rem == "0") {
				return TLInt("0", bits, isSigned);
			}
			if (negative) {
				rem = subAbs(TWO_POW_32, rem);
			}
			if (cmpAbs(rem, I32_HALF) >= 0) {
				var mag = subAbs(TWO_POW_32, rem);
				return TLInt("-" + mag, bits, isSigned);
			}
			return TLInt(rem, bits, isSigned);
		}
		var canonical = negative ? "-" + digits : digits;
		return TLInt(canonical, bits, isSigned);
	}

	public static function normalizeFloatLit(rawText:String, bits:Int):TLit {
		var s = trimAscii(rawText);
		var lower = s.toLowerCase();
		if (lower == "nan" || lower == "-nan" || lower == "+nan") {
			return TLFloat("NaN", bits);
		}
		if (lower == "infinity" || lower == "+infinity" || lower == "inf" || lower == "+inf" || lower == "positive_infinity") {
			return TLFloat("Infinity", bits);
		}
		if (lower == "-infinity" || lower == "-inf" || lower == "negative_infinity") {
			return TLFloat("-Infinity", bits);
		}
		var negative = false;
		if (s.length > 0) {
			var first = s.charCodeAt(0);
			if (first == 45) {
				negative = true;
				s = s.substr(1);
			} else if (first == 43) {
				s = s.substr(1);
			}
		}
		var hasDot = s.indexOf(".") >= 0;
		var hasExp = s.indexOf("e") >= 0 || s.indexOf("E") >= 0;
		if (!hasDot && !hasExp) {
			s = s + ".0";
		} else {
			if (s.length > 0 && s.charCodeAt(0) == 46) {
				s = "0" + s;
			}
			if (s.length > 0 && s.charCodeAt(s.length - 1) == 46) {
				s = s + "0";
			}
		}
		if (isZeroFloatText(s)) {
			return TLFloat(negative ? "-0.0" : "0.0", bits);
		}
		return TLFloat(negative ? "-" + s : s, bits);
	}

	static function trimAscii(s:String):String {
		var start = 0;
		var end = s.length;
		while (start < end && isAsciiSpace(s.charCodeAt(start))) {
			start = start + 1;
		}
		while (end > start && isAsciiSpace(s.charCodeAt(end - 1))) {
			end = end - 1;
		}
		return s.substring(start, end);
	}

	static function isAsciiSpace(code:Null<Int>):Bool {
		if (code == null) {
			return false;
		}
		return code == 32 || code == 9 || code == 10 || code == 13;
	}

	static function stripLeadingZeros(s:String):String {
		var i = 0;
		while (i < s.length && s.charCodeAt(i) == 48) {
			i = i + 1;
		}
		if (i >= s.length) {
			return "0";
		}
		return s.substr(i);
	}

	static function isZeroFloatText(s:String):Bool {
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c == 101 || c == 69) {
				break;
			}
			if (c != 48 && c != 46) {
				return false;
			}
			i = i + 1;
		}
		return i > 0;
	}

	static function cmpAbs(a:String, b:String):Int {
		if (a.length < b.length) {
			return -1;
		}
		if (a.length > b.length) {
			return 1;
		}
		var i = 0;
		while (i < a.length) {
			var ca = a.charCodeAt(i);
			var cb = b.charCodeAt(i);
			if (ca != null && cb != null) {
				if (ca < cb) {
					return -1;
				}
				if (ca > cb) {
					return 1;
				}
			}
			i = i + 1;
		}
		return 0;
	}

	static function subAbs(a:String, b:String):String {
		var out:Array<Int> = [];
		var ia = a.length - 1;
		var ib = b.length - 1;
		var borrow = 0;
		while (ia >= 0) {
			var ca = a.charCodeAt(ia);
			var da = ca == null ? 0 : ca - 48;
			var db = 0;
			if (ib >= 0) {
				var cb = b.charCodeAt(ib);
				db = cb == null ? 0 : cb - 48;
				ib = ib - 1;
			}
			var diff = da - db - borrow;
			if (diff < 0) {
				diff = diff + 10;
				borrow = 1;
			} else {
				borrow = 0;
			}
			out.push(diff);
			ia = ia - 1;
		}
		var buf = new StringBuf();
		var i = out.length - 1;
		while (i >= 0) {
			buf.addChar(48 + out[i]);
			i = i - 1;
		}
		return stripLeadingZeros(buf.toString());
	}

	static function modAbs(digits:String, modulus:String):String {
		if (cmpAbs(digits, modulus) < 0) {
			return digits;
		}
		var rem = "0";
		var i = 0;
		while (i < digits.length) {
			var ch = digits.substr(i, 1);
			rem = rem == "0" ? ch : rem + ch;
			rem = stripLeadingZeros(rem);
			while (cmpAbs(rem, modulus) >= 0) {
				rem = subAbs(rem, modulus);
			}
			i = i + 1;
		}
		return rem;
	}
}

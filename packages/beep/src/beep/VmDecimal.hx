package beep;

import haxe.io.Bytes;
import std.Result;

typedef VmDecimalVal = {
	neg:Bool,
	digits:String,
	scale:Int
}

/**
 * Pure-integer Decimal128 arithmetic helper for BeepVM.
 * IEEE 754-2008 Decimal128 limits: 34 significant decimal digits.
 * Uses pure ASCII digit string arithmetic (zero Float/Math approximations).
 * Zero throw/try/catch/unwrap/expect, zero default:, zero StringBuf, zero EReg.
 */
class VmDecimal {
	public static inline var MAX_DIGITS:Int = 34;
	public static inline var MAX_EXP:Int = 6144;
	public static inline var MIN_EXP:Int = -6143;

	static function isDigit(c:Int):Bool {
		return c >= 48 && c <= 57;
	}

	static function stripLeadingZeros(s:String):String {
		var i = 0;
		while (i < s.length - 1 && s.charCodeAt(i) == 48) {
			i = i + 1;
		}
		if (i == 0) return s;
		return s.substring(i, s.length);
	}

	static function repeatChar(ch:String, count:Int):String {
		var out = "";
		var i = 0;
		while (i < count) {
			out = out + ch;
			i = i + 1;
		}
		return out;
	}

	static function normalizeZero(neg:Bool, digits:String, scale:Int):VmDecimalVal {
		var d = stripLeadingZeros(digits);
		if (d.length == 0 || d == "0") {
			return { neg: false, digits: "0", scale: 0 };
		}
		return { neg: neg, digits: d, scale: scale };
	}

	/**
	 * Strips trailing fractional zeros for canonical comparison / key encoding.
	 */
	public static function canonicalize(v:VmDecimalVal):VmDecimalVal {
		var d = stripLeadingZeros(v.digits);
		if (d.length == 0 || d == "0") {
			return { neg: false, digits: "0", scale: 0 };
		}
		var s = v.scale;
		var end = d.length;
		while (s > 0 && end > 1 && d.charCodeAt(end - 1) == 48) {
			end = end - 1;
			s = s - 1;
		}
		if (end < d.length) {
			d = d.substring(0, end);
		}
		// Fold trailing zeros into negative scale for exact value equality (10 == 1e1)
		while (end > 1 && d.charCodeAt(end - 1) == 48) {
			end = end - 1;
			s = s - 1;
		}
		if (end < d.length) {
			d = d.substring(0, end);
		}
		return { neg: v.neg, digits: d, scale: s };
	}

	static function checkPrecision(v:VmDecimalVal):Result<VmDecimalVal, String> {
		var c = canonicalize(v);
		if (c.digits == "0") return Ok(c);
		if (c.digits.length > MAX_DIGITS) {
			return Err("Decimal128 overflow: exceeds 34 significant digits (" + c.digits.length + ")");
		}
		var biasedExp = -c.scale;
		if (biasedExp > MAX_EXP || biasedExp < MIN_EXP) {
			return Err("Decimal128 exponent out of range: " + biasedExp);
		}
		return Ok(v.digits == "0" ? c : normalizeZero(v.neg, v.digits, v.scale));
	}

	static function cmpMag(a:String, b:String):Int {
		var x = stripLeadingZeros(a);
		var y = stripLeadingZeros(b);
		if (x.length < y.length) return -1;
		if (x.length > y.length) return 1;
		var i = 0;
		while (i < x.length) {
			var ca = x.charCodeAt(i);
			var cb = y.charCodeAt(i);
			if (ca < cb) return -1;
			if (ca > cb) return 1;
			i = i + 1;
		}
		return 0;
	}

	static function addMag(a:String, b:String):String {
		var i = a.length - 1;
		var j = b.length - 1;
		var carry = 0;
		var rev = "";
		while (i >= 0 || j >= 0 || carry > 0) {
			var da = i >= 0 ? (a.charCodeAt(i) - 48) : 0;
			var db = j >= 0 ? (b.charCodeAt(j) - 48) : 0;
			var sum = da + db + carry;
			if (sum >= 10) {
				carry = 1;
				sum = sum - 10;
			} else {
				carry = 0;
			}
			rev = String.fromCharCode(48 + sum) + rev;
			i = i - 1;
			j = j - 1;
		}
		return stripLeadingZeros(rev);
	}

	// Requires a >= b as unsigned decimal strings.
	static function subMag(a:String, b:String):String {
		var i = a.length - 1;
		var j = b.length - 1;
		var borrow = 0;
		var out = "";
		while (i >= 0) {
			var da = a.charCodeAt(i) - 48 - borrow;
			var db = j >= 0 ? (b.charCodeAt(j) - 48) : 0;
			if (da < db) {
				da = da + 10;
				borrow = 1;
			} else {
				borrow = 0;
			}
			out = String.fromCharCode(48 + (da - db)) + out;
			i = i - 1;
			j = j - 1;
		}
		return stripLeadingZeros(out);
	}

	static function mulMag(a:String, b:String):String {
		var x = stripLeadingZeros(a);
		var y = stripLeadingZeros(b);
		if (x == "0" || y == "0") return "0";
		var n = x.length;
		var m = y.length;
		var acc:Array<Int> = [];
		var k = 0;
		while (k < n + m) {
			acc.push(0);
			k = k + 1;
		}
		var i = n - 1;
		while (i >= 0) {
			var da = x.charCodeAt(i) - 48;
			var j = m - 1;
			while (j >= 0) {
				var db = y.charCodeAt(j) - 48;
				var p = da * db + acc[i + j + 1];
				acc[i + j + 1] = p % 10;
				acc[i + j] = acc[i + j] + Std.int(p / 10);
				j = j - 1;
			}
			i = i - 1;
		}
		var out = "";
		var idx = 0;
		while (idx < acc.length && acc[idx] == 0) {
			idx = idx + 1;
		}
		if (idx >= acc.length) return "0";
		while (idx < acc.length) {
			out = out + String.fromCharCode(48 + acc[idx]);
			idx = idx + 1;
		}
		return out;
	}

	static function mulDigit(a:String, d:Int):String {
		if (d == 0 || a == "0") return "0";
		var carry = 0;
		var out = "";
		var i = a.length - 1;
		while (i >= 0 || carry > 0) {
			var da = i >= 0 ? (a.charCodeAt(i) - 48) : 0;
			var prod = da * d + carry;
			out = String.fromCharCode(48 + (prod % 10)) + out;
			carry = Std.int(prod / 10);
			i = i - 1;
		}
		return stripLeadingZeros(out);
	}

	// Returns { q, r } for unsigned decimal strings with b != "0".
	static function divRemMag(a:String, b:String):{ q:String, r:String } {
		var num = stripLeadingZeros(a);
		var den = stripLeadingZeros(b);
		if (cmpMag(num, den) < 0) {
			return { q: "0", r: num };
		}
		var rem = "0";
		var quot = "";
		var i = 0;
		while (i < num.length) {
			var ch = num.substring(i, i + 1);
			rem = stripLeadingZeros(rem == "0" ? ch : rem + ch);
			var digit = 0;
			while (digit < 9) {
				var cand = mulDigit(den, digit + 1);
				if (cmpMag(cand, rem) <= 0) {
					digit = digit + 1;
				} else {
					break;
				}
			}
			if (digit > 0) {
				rem = subMag(rem, mulDigit(den, digit));
			}
			quot = quot + String.fromCharCode(48 + digit);
			i = i + 1;
		}
		return { q: stripLeadingZeros(quot), r: stripLeadingZeros(rem) };
	}

	public static function parse(raw:String):Result<VmDecimalVal, String> {
		var s = raw;
		// Trim whitespace
		var lo = 0;
		var hi = s.length;
		while (lo < hi && (s.charCodeAt(lo) == 32 || s.charCodeAt(lo) == 9)) lo = lo + 1;
		while (hi > lo && (s.charCodeAt(hi - 1) == 32 || s.charCodeAt(hi - 1) == 9)) hi = hi - 1;
		s = s.substring(lo, hi);
		if (s.length == 0) return Err("empty decimal string");

		// Strip optional trailing 'd'/'D' suffix
		var last = s.charCodeAt(s.length - 1);
		if (last == 100 || last == 68) {
			s = s.substring(0, s.length - 1);
		}
		if (s.length == 0) return Err("empty decimal literal");

		var neg = false;
		var pos = 0;
		if (s.charCodeAt(0) == 45) {
			neg = true;
			pos = 1;
		} else if (s.charCodeAt(0) == 43) {
			pos = 1;
		}

		// Split exponent
		var expIdx = -1;
		var i = pos;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c == 101 || c == 69) {
				expIdx = i;
				break;
			}
			i = i + 1;
		}
		var mantStr = expIdx >= 0 ? s.substring(pos, expIdx) : s.substring(pos, s.length);
		var expVal = 0;
		if (expIdx >= 0) {
			var es = s.substring(expIdx + 1, s.length);
			if (es.length == 0) return Err("missing decimal exponent");
			var eneg = false;
			var ep = 0;
			if (es.charCodeAt(0) == 45) { eneg = true; ep = 1; }
			else if (es.charCodeAt(0) == 43) { ep = 1; }
			if (ep >= es.length) return Err("invalid decimal exponent");
			while (ep < es.length) {
				var ec = es.charCodeAt(ep);
				if (!isDigit(ec)) return Err("invalid char in decimal exponent");
				expVal = expVal * 10 + (ec - 48);
				ep = ep + 1;
			}
			if (eneg) expVal = -expVal;
		}

		var digits = "";
		var seenDot = false;
		var fracDigits = 0;
		var mi = 0;
		while (mi < mantStr.length) {
			var mc = mantStr.charCodeAt(mi);
			if (mc == 46) {
				if (seenDot) return Err("multiple decimal points");
				seenDot = true;
			} else if (mc == 95) {
				// allow underscore separators
			} else if (isDigit(mc)) {
				digits = digits + String.fromCharCode(mc);
				if (seenDot) fracDigits = fracDigits + 1;
			} else {
				return Err("invalid decimal character");
			}
			mi = mi + 1;
		}
		if (digits.length == 0) return Err("decimal has no digits");
		var scale = fracDigits - expVal;
		return Ok(normalizeZero(neg, digits, scale));
	}

	public static function parseBytes(b:Bytes):Result<VmDecimalVal, String> {
		var s = "";
		var i = 0;
		while (i < b.length) {
			s = s + String.fromCharCode(b.get(i));
			i = i + 1;
		}
		return parse(s);
	}

	public static function toString(v:VmDecimalVal):String {
		var n = normalizeZero(v.neg, v.digits, v.scale);
		if (n.digits == "0") return "0";
		var sign = n.neg ? "-" : "";
		if (n.scale == 0) return sign + n.digits;
		if (n.scale < 0) return sign + n.digits + repeatChar("0", -n.scale);
		var d = n.digits;
		if (n.scale >= d.length) {
			return sign + "0." + repeatChar("0", n.scale - d.length) + d;
		}
		var split = d.length - n.scale;
		return sign + d.substring(0, split) + "." + d.substring(split, d.length);
	}

	public static function toBytes(v:VmDecimalVal):Bytes {
		return Bytes.ofString(toString(v));
	}

	public static function canonicalKeyString(v:VmDecimalVal):String {
		return toString(canonicalize(v));
	}

	public static function neg(v:VmDecimalVal):VmDecimalVal {
		var n = normalizeZero(v.neg, v.digits, v.scale);
		if (n.digits == "0") return n;
		return { neg: !n.neg, digits: n.digits, scale: n.scale };
	}

	public static function cmp(a:VmDecimalVal, b:VmDecimalVal):Int {
		var na = canonicalize(a);
		var nb = canonicalize(b);
		if (na.digits == "0" && nb.digits == "0") return 0;
		if (na.neg && !nb.neg) return -1;
		if (!na.neg && nb.neg) return 1;
		var targetScale = na.scale > nb.scale ? na.scale : nb.scale;
		var da = na.digits + repeatChar("0", targetScale - na.scale);
		var db = nb.digits + repeatChar("0", targetScale - nb.scale);
		var mc = cmpMag(da, db);
		return na.neg ? -mc : mc;
	}

	public static function add(a:VmDecimalVal, b:VmDecimalVal):Result<VmDecimalVal, String> {
		var targetScale = a.scale > b.scale ? a.scale : b.scale;
		var da = a.digits == "0" ? "0" : a.digits + repeatChar("0", targetScale - a.scale);
		var db = b.digits == "0" ? "0" : b.digits + repeatChar("0", targetScale - b.scale);
		var res:VmDecimalVal = if (a.neg == b.neg) {
			normalizeZero(a.neg, addMag(da, db), targetScale);
		} else {
			var c = cmpMag(da, db);
			if (c == 0) {
				{ neg: false, digits: "0", scale: 0 };
			} else if (c > 0) {
				normalizeZero(a.neg, subMag(da, db), targetScale);
			} else {
				normalizeZero(b.neg, subMag(db, da), targetScale);
			}
		};
		return checkPrecision(res);
	}

	public static function sub(a:VmDecimalVal, b:VmDecimalVal):Result<VmDecimalVal, String> {
		return add(a, neg(b));
	}

	public static function mul(a:VmDecimalVal, b:VmDecimalVal):Result<VmDecimalVal, String> {
		var d = mulMag(a.digits, b.digits);
		var s = a.scale + b.scale;
		var res = normalizeZero(a.neg != b.neg, d, s);
		return checkPrecision(res);
	}

	public static function div(a:VmDecimalVal, b:VmDecimalVal, targetScale:Int = -1):Result<VmDecimalVal, String> {
		var nb = canonicalize(b);
		if (nb.digits == "0") return Err("Decimal128 division by zero");
		var na = canonicalize(a);
		if (na.digits == "0") return Ok({ neg: false, digits: "0", scale: 0 });
		var extra = targetScale >= 0 ? (targetScale - na.scale + nb.scale) : (MAX_DIGITS + 2);
		var outScale = targetScale >= 0 ? targetScale : (na.scale - nb.scale + extra);
		var num = na.digits;
		var den = nb.digits;
		if (extra > 0) {
			num = num + repeatChar("0", extra);
		} else if (extra < 0) {
			den = den + repeatChar("0", -extra);
		}
		var qr = divRemMag(num, den);
		var q = qr.q;
		// HalfUp rounding if remainder >= den/2
		if (qr.r != "0") {
			var twiceR = mulDigit(qr.r, 2);
			if (cmpMag(twiceR, den) >= 0) {
				q = addMag(q, "1");
			}
		}
		var res = canonicalize(normalizeZero(na.neg != nb.neg, q, outScale));
		if (targetScale < 0 && res.digits.length > MAX_DIGITS) {
			var drop = res.digits.length - MAX_DIGITS;
			var head = res.digits.substring(0, MAX_DIGITS);
			var roundDigit = res.digits.charCodeAt(MAX_DIGITS) - 48;
			if (roundDigit >= 5) {
				head = addMag(head, "1");
			}
			res = canonicalize(normalizeZero(res.neg, head, res.scale - drop));
		}
		if (targetScale >= 0) {
			res = setScale(res, targetScale);
		}
		return checkPrecision(res);
	}

	public static function divExact(a:VmDecimalVal, b:VmDecimalVal):Result<VmDecimalVal, String> {
		var nb = canonicalize(b);
		if (nb.digits == "0") return Err("Decimal128 division by zero");
		var na = canonicalize(a);
		if (na.digits == "0") return Ok({ neg: false, digits: "0", scale: 0 });
		var extra = 0;
		while (extra <= MAX_DIGITS) {
			var num = extra > 0 ? na.digits + repeatChar("0", extra) : na.digits;
			var qr = divRemMag(num, nb.digits);
			if (qr.r == "0") {
				return checkPrecision(normalizeZero(na.neg != nb.neg, qr.q, na.scale - nb.scale + extra));
			}
			extra = extra + 1;
		}
		return Err("Decimal128 uneven exact division");
	}

	public static function rem(a:VmDecimalVal, b:VmDecimalVal):Result<VmDecimalVal, String> {
		var nb = canonicalize(b);
		if (nb.digits == "0") return Err("Decimal128 remainder by zero");
		var na = canonicalize(a);
		if (na.digits == "0") return Ok({ neg: false, digits: "0", scale: 0 });
		var targetScale = na.scale > nb.scale ? na.scale : nb.scale;
		var da = na.digits + repeatChar("0", targetScale - na.scale);
		var db = nb.digits + repeatChar("0", targetScale - nb.scale);
		var qr = divRemMag(da, db);
		return checkPrecision(normalizeZero(na.neg, qr.r, targetScale));
	}

	public static function setScale(v:VmDecimalVal, targetScale:Int):VmDecimalVal {
		var n = normalizeZero(v.neg, v.digits, v.scale);
		if (n.digits == "0") {
			return { neg: false, digits: "0", scale: 0 };
		}
		if (n.scale == targetScale) return n;
		if (n.scale < targetScale) {
			return { neg: n.neg, digits: n.digits + repeatChar("0", targetScale - n.scale), scale: targetScale };
		}
		var drop = n.scale - targetScale;
		if (drop > n.digits.length) {
			return { neg: false, digits: "0", scale: 0 };
		}
		var keepLen = n.digits.length - drop;
		var head = keepLen > 0 ? n.digits.substring(0, keepLen) : "0";
		var roundDigit = n.digits.charCodeAt(keepLen) - 48;
		if (roundDigit >= 5) {
			head = addMag(head, "1");
		}
		return normalizeZero(n.neg, head, targetScale);
	}
}

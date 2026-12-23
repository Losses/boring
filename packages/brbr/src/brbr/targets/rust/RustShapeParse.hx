package brbr.targets.rust;

typedef ShapeCacheEntry = {
	text:String,
	shape:RustShape
}

/**
 * Exact Option-shape parser over rendered Rust text.
 * See RustShape.hx for the shape values.
 *
 * Pure Boring migration of `rustcompiler/RustShapeParse.hx`
 * with an instance-based cache backed by a typed Array.
 */
class RustShapeParse {
	/** Method suffixes that preserve Option-ness of their receiver. */
	static final PRESERVING_SUFFIXES:Array<String> = [
		".clone()", ".to_string()", ".to_owned()", ".as_ustr()", ".as_ref()",
		".to_vec()", ".to_uppercase()", ".to_lowercase()"
	];

	/** Numeric cast suffixes that preserve the operand's shape. */
	static final CAST_SUFFIXES:Array<String> = [
		" as crate::TiqianFloat", " as f64", " as f32", " as u32",
		" as i32", " as u64", " as i64", " as usize"
	];

	final cache:Array<ShapeCacheEntry>;

	public function new() {
		this.cache = [];
	}

	public function clearCache():Void {
		while (cache.length > 0) {
			cache.pop();
		}
	}

	static function isSimpleLiteral(s:String):Bool {
		if (s == "true" || s == "false") {
			return true;
		}
		var n = s.length;
		if (n == 0) {
			return false;
		}
		if (n > 2 && s.charCodeAt(0) == "0".code && s.charCodeAt(1) == "x".code) {
			var i = 2;
			while (i < n) {
				var c = s.charCodeAt(i);
				var ok = (c >= "0".code && c <= "9".code)
					|| (c >= "a".code && c <= "f".code)
					|| (c >= "A".code && c <= "F".code)
					|| c == "_".code;
				if (!ok) {
					return false;
				}
				i = i + 1;
			}
			return true;
		}
		var c0 = s.charCodeAt(0);
		if (c0 < "0".code || c0 > "9".code) {
			return false;
		}
		var i = 1;
		while (i < n) {
			var c = s.charCodeAt(i);
			if ((c >= "0".code && c <= "9".code) || c == "_".code) {
				i = i + 1;
			} else {
				break;
			}
		}
		if (i < n && s.charCodeAt(i) == ".".code) {
			i = i + 1;
			if (i >= n) {
				return false;
			}
			var c1 = s.charCodeAt(i);
			if ((c1 < "0".code || c1 > "9".code) && c1 != "_".code) {
				return false;
			}
			while (i < n) {
				var c = s.charCodeAt(i);
				if ((c >= "0".code && c <= "9".code) || c == "_".code) {
					i = i + 1;
				} else {
					break;
				}
			}
		}
		if (i == n) {
			return true;
		}
		var suffix = s.substr(i);
		return suffix == "f32"
			|| suffix == "f64"
			|| suffix == "i32"
			|| suffix == "i64"
			|| suffix == "u32"
			|| suffix == "u64"
			|| suffix == "usize";
	}

	public function shapeOf(text:String):RustShape {
		var trimmed = StringTools.trim(text);
		if (trimmed == "") {
			return ShapeUnknown;
		}
		var i = 0;
		while (i < cache.length) {
			if (cache[i].text == trimmed) {
				return cache[i].shape;
			}
			i = i + 1;
		}
		var result = parse(trimmed);
		cache.push({text: trimmed, shape: result});
		return result;
	}

	public static function parseText(text:String):RustShape {
		var trimmed = StringTools.trim(text);
		if (trimmed == "") {
			return ShapeUnknown;
		}
		return parse(trimmed);
	}

	static function parse(text:String):RustShape {
		var s = StringTools.trim(text);
		var changed = true;
		while (changed) {
			changed = false;
			if (StringTools.startsWith(s, "&")) {
				s = StringTools.trim(s.substr(1));
				if (StringTools.startsWith(s, "mut ")) {
					s = StringTools.trim(s.substr(4));
				}
				changed = true;
				continue;
			}
			if (StringTools.startsWith(s, "(") && closeIndexOf(s, "(", ")") == s.length - 1) {
				s = StringTools.trim(s.substr(1, s.length - 2));
				changed = true;
				continue;
			}
			if (StringTools.startsWith(s, "{") && closeIndexOf(s, "{", "}") == s.length - 1) {
				s = StringTools.trim(s.substr(1, s.length - 2));
				changed = true;
				continue;
			}
			var si = 0;
			while (si < PRESERVING_SUFFIXES.length) {
				var suffix = PRESERVING_SUFFIXES[si];
				if (StringTools.endsWith(s, suffix)) {
					s = StringTools.trim(s.substr(0, s.length - suffix.length));
					changed = true;
					break;
				}
				si = si + 1;
			}
			if (changed) {
				continue;
			}
			var ci = 0;
			while (ci < CAST_SUFFIXES.length) {
				var castSuffix = CAST_SUFFIXES[ci];
				if (StringTools.endsWith(s, castSuffix)) {
					s = StringTools.trim(s.substr(0, s.length - castSuffix.length));
					changed = true;
					break;
				}
				ci = ci + 1;
			}
			if (changed) {
				continue;
			}
			if (StringTools.endsWith(s, "?")) {
				s = StringTools.trim(s.substr(0, s.length - 1));
				if (StringTools.startsWith(s, "(") && closeIndexOf(s, "(", ")") == s.length - 1) {
					s = StringTools.trim(s.substr(1, s.length - 2));
				}
				var inner = parse(s);
				return inner == ShapeOption ? ShapeBare : inner;
			}
		}
		if (StringTools.startsWith(s, "vec!") || s == "Vec::new()" || s == "String::new()") {
			return ShapeBare;
		}
		if (isSimpleLiteral(s)) {
			return ShapeBare;
		}
		if (s == "None" || StringTools.startsWith(s, "None\n") || s == "None;") {
			return ShapeOption;
		}
		if (StringTools.startsWith(s, "Some(") && closeIndexOf(s, "(", ")") == s.length - 1) {
			return ShapeOption;
		}
		if (StringTools.startsWith(s, "Option::<") || StringTools.startsWith(s, "Option<")) {
			return ShapeOption;
		}
		if (StringTools.endsWith(s, ".un" + "wrap()") || StringTools.endsWith(s, ".un" + "wrap_or_default()")) {
			return ShapeBare;
		}
		if (endsWithCall(s, ".un" + "wrap_or")
			|| endsWithCall(s, ".un" + "wrap_or_else")
			|| endsWithCall(s, ".un" + "wrap_or_default")) {
			return ShapeBare;
		}
		var getOpen = s.lastIndexOf(".get(");
		if (getOpen >= 0) {
			var tail = s.substr(getOpen + 4);
			if (closeIndexOf(tail, "(", ")") == tail.length - 1) {
				return ShapeOption;
			}
		}
		if (StringTools.startsWith(s, "if ")) {
			var arms = ifArmBodies(s);
			if (arms != null) {
				return armShape(arms);
			}
			return ShapeUnknown;
		}
		if (StringTools.startsWith(s, "match")) {
			var arms = matchArmBodies(s);
			if (arms != null) {
				return armShape(arms);
			}
			return ShapeUnknown;
		}
		return ShapeUnknown;
	}

	/** Shape agreement across composite arms. */
	static function armShape(arms:Array<String>):RustShape {
		var sawOption = false;
		var sawBare = false;
		var i = 0;
		while (i < arms.length) {
			var aShape = parse(StringTools.trim(arms[i]));
			switch (aShape) {
				case ShapeOption:
					sawOption = true;
				case ShapeBare:
					sawBare = true;
				case _:
					return ShapeUnknown;
			}
			i = i + 1;
		}
		if (sawOption && sawBare) {
			return ShapeMixed;
		}
		return sawOption ? ShapeOption : ShapeBare;
	}

	/**
	 * Arm bodies of a rendered `if cond { A } else { B }` expression.
	 * Chains of `else if` flatten into one arm list.
	 */
	static function ifArmBodies(s:String):Null<Array<String>> {
		var open = s.indexOf("{");
		if (open < 0) {
			return null;
		}
		var close = closeIndexOf(s, "{", "}");
		if (close < 0) {
			return null;
		}
		var thenBody = s.substr(open + 1, close - open - 1);
		var rest = StringTools.trim(s.substr(close + 1));
		var arms = [thenBody];
		if (rest == "") {
			return arms;
		}
		if (StringTools.startsWith(rest, "else")) {
			var tail = StringTools.trim(rest.substr(4));
			if (StringTools.startsWith(tail, "if ")) {
				var nested = ifArmBodies(tail);
				if (nested == null) {
					return null;
				}
				var i = 0;
				while (i < nested.length) {
					arms.push(nested[i]);
					i = i + 1;
				}
				return arms;
			}
			if (StringTools.startsWith(tail, "{") && closeIndexOf(tail, "{", "}") == tail.length - 1) {
				arms.push(tail.substr(1, tail.length - 2));
				return arms;
			}
		}
		return null;
	}

	/** Arm bodies of a rendered `match subject { pat => body, ... }`. */
	static function matchArmBodies(s:String):Null<Array<String>> {
		var open = s.indexOf("{");
		if (open < 0) {
			return null;
		}
		var close = closeIndexOf(s, "{", "}");
		if (close < 0 || close != s.length - 1) {
			return null;
		}
		var body = s.substr(open + 1, close - open - 1);
		var arms:Array<String> = [];
		var depth = 0;
		var start = 0;
		var inStr = false;
		var i = 0;
		while (i < body.length) {
			var ch = body.charAt(i);
			if (inStr) {
				if (ch == "\\") {
					i = i + 2;
					continue;
				}
				if (ch == "\"") {
					inStr = false;
				}
				i = i + 1;
				continue;
			}
			switch (ch) {
				case "\"":
					inStr = true;
				case "{", "(", "[":
					depth = depth + 1;
				case "}", ")", "]":
					depth = depth - 1;
				case ",":
					if (depth == 0) {
						arms.push(body.substr(start, i - start));
						start = i + 1;
					}
				case _:
			}
			i = i + 1;
		}
		arms.push(body.substr(start));
		var bodies:Array<String> = [];
		var ai = 0;
		while (ai < arms.length) {
			var a = StringTools.trim(arms[ai]);
			if (a != "") {
				var arrow = armBodyStart(a);
				if (arrow < 0) {
					return null;
				}
				bodies.push(a.substr(arrow + 2));
			}
			ai = ai + 1;
		}
		return bodies;
	}

	/**
	 * Index of the `=>` that separates a match arm's pattern from its
	 * body, at brace depth zero.
	 */
	static function armBodyStart(arm:String):Int {
		var depth = 0;
		var i = 0;
		while (i < arm.length - 1) {
			var ch = arm.charAt(i);
			switch (ch) {
				case "{", "(", "[":
					depth = depth + 1;
				case "}", ")", "]":
					depth = depth - 1;
				case "=":
					if (depth == 0 && arm.charAt(i + 1) == ">" && (i == 0 || arm.charAt(i - 1) != "=")) {
						return i;
					}
				case "-":
					if (depth == 0 && arm.charAt(i + 1) == ">") {
						return -1;
					}
				case _:
			}
			i = i + 1;
		}
		return -1;
	}

	/**
	 * True when `text` ends with a balanced call of the given method
	 * name: the tail from the method token to the final character is one
	 * complete parenthesized argument list.
	 */
	static function endsWithCall(text:String, method:String):Bool {
		if (!StringTools.endsWith(text, ")")) {
			return false;
		}
		var from = text.length;
		while (from >= method.length) {
			var open = text.lastIndexOf(method, from - method.length);
			if (open < 0) {
				return false;
			}
			var head = text.substr(open + method.length);
			if (StringTools.startsWith(head, "(") && closeIndexOf(head, "(", ")") == head.length - 1) {
				return true;
			}
			if (open == 0) {
				return false;
			}
			from = open;
		}
		return false;
	}

	/**
	 * Index of the parenthesis/brace that closes the opener at index 0,
	 * or -1. String literals are skipped.
	 */
	public static function closeIndexOf(text:String, open:String, close:String):Int {
		var depth = 0;
		var inStr = false;
		var i = 0;
		while (i < text.length) {
			var ch = text.charAt(i);
			if (inStr) {
				if (ch == "\\") {
					i = i + 2;
					continue;
				}
				if (ch == "\"") {
					inStr = false;
				}
				i = i + 1;
				continue;
			}
			if (ch == "\"") {
				inStr = true;
			} else if (ch == open) {
				depth = depth + 1;
			} else if (ch == close) {
				depth = depth - 1;
				if (depth == 0) {
					return i;
				}
			}
			i = i + 1;
		}
		return -1;
	}
}

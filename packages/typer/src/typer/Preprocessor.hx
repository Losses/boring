package typer;

import std.HashMap;
import std.StringBuf;
import typer.Source.DiagCode;
import typer.Source.Diagnostic;
import typer.Source.Diagnostics;
import typer.Source.LineIndex;

typedef PreprocFrame = {
	parentActive:Bool,
	branchActive:Bool,
	branchTaken:Bool,
	hasElse:Bool,
	startOffset:Int
}

enum CondVal {
	CVBool(v:Bool);
	CVNum(v:Float);
	CVStr(v:String);
	CVNull;
}

class Preprocessor {
	final defines:HashMap<String, String>;
	final lineIndex:LineIndex;
	final diagnostics:Array<Diagnostic>;

	var condSrc:String;
	var condPos:Int;
	var condLen:Int;
	var condBaseOffset:Int;

	public function new(defines:HashMap<String, String>, lineIndex:LineIndex, diagnostics:Array<Diagnostic>) {
		this.defines = defines;
		this.lineIndex = lineIndex;
		this.diagnostics = diagnostics;
		this.condSrc = "";
		this.condPos = 0;
		this.condLen = 0;
		this.condBaseOffset = 0;
	}

	public static function process(
		source:String,
		defines:HashMap<String, String>,
		lineIndex:LineIndex,
		diagnostics:Array<Diagnostic>
	):String {
		var pp = new Preprocessor(defines, lineIndex, diagnostics);
		return pp.run(source);
	}

	/** Replaces hyphens with underscores in a define key. */
	public static function normalizeDefineKey(key:String):String {
		return StringTools.replace(key, "-", "_");
	}

	/** Stores a define entry under both its raw and normalized keys. */
	public static function setDefine(defines:HashMap<String, String>, rawKey:String, value:String):Void {
		defines.set(rawKey, value);
		var normKey = normalizeDefineKey(rawKey);
		if (normKey != rawKey) {
			defines.set(normKey, value);
		}
	}

	public function run(source:String):String {
		var len = source.length;
		var out = new StringBuf();
		var stack:Array<PreprocFrame> = [];
		var active = true;

		var inBlockComment = false;
		var inLineComment = false;
		var inDoubleStr = false;
		var inSingleStr = false;

		var i = 0;
		while (i < len) {
			var c = codeAt(source, i);

			// Handle newlines (preserve verbatim, end line comments)
			if (c == 10 || c == 13) {
				inLineComment = false;
				out.addChar(c);
				i = i + 1;
				continue;
			}

			// Inside comments or strings: do not interpret '#' directives
			if (inLineComment) {
				if (active) out.addChar(c) else out.addChar(32);
				i = i + 1;
				continue;
			}
			if (inBlockComment) {
				if (c == 42 && i + 1 < len && codeAt(source, i + 1) == 47) {
					inBlockComment = false;
					if (active) {
						out.addChar(42);
						out.addChar(47);
					} else {
						out.addChar(32);
						out.addChar(32);
					}
					i = i + 2;
				} else {
					if (active) out.addChar(c) else out.addChar(32);
					i = i + 1;
				}
				continue;
			}
			if (inDoubleStr) {
				if (c == 92 && i + 1 < len) {
					var next = codeAt(source, i + 1);
					if (active) {
						out.addChar(c);
						out.addChar(next);
					} else {
						out.addChar(32);
						if (next == 10 || next == 13) out.addChar(next) else out.addChar(32);
					}
					i = i + 2;
				} else if (c == 34) {
					inDoubleStr = false;
					if (active) out.addChar(c) else out.addChar(32);
					i = i + 1;
				} else {
					if (active) out.addChar(c) else out.addChar(32);
					i = i + 1;
				}
				continue;
			}
			if (inSingleStr) {
				if (c == 92 && i + 1 < len) {
					var next = codeAt(source, i + 1);
					if (active) {
						out.addChar(c);
						out.addChar(next);
					} else {
						out.addChar(32);
						if (next == 10 || next == 13) out.addChar(next) else out.addChar(32);
					}
					i = i + 2;
				} else if (c == 39) {
					inSingleStr = false;
					if (active) out.addChar(c) else out.addChar(32);
					i = i + 1;
				} else {
					if (active) out.addChar(c) else out.addChar(32);
					i = i + 1;
				}
				continue;
			}

			// Outside comments and strings: check for '#' directive (supports both line-start and inline!)
			if (c == 35) {
				var kwStart = i + 1;
				var kwEnd = kwStart;
				while (kwEnd < len && isIdentChar(codeAt(source, kwEnd))) {
					kwEnd = kwEnd + 1;
				}
				var kw = source.substring(kwStart, kwEnd);
				if (kw == "if" || kw == "elseif") {
					var condEnd = scanCondEnd(source, kwEnd, len);
					var condExpr = source.substring(kwEnd, condEnd);
					if (kw == "if") {
						var condRes = false;
						if (active) {
							condRes = evalCond(condExpr, kwEnd);
						}
						stack.push({
							parentActive: active,
							branchActive: active && condRes,
							branchTaken: condRes,
							hasElse: false,
							startOffset: i
						});
						active = active && condRes;
					} else {
						if (stack.length == 0) {
							diagnostics.push(Diagnostics.error(
								DiagCode.DCPreprocMalformed,
								"unexpected #elseif without matching #if",
								lineIndex.span(i, kwEnd)
							));
						} else {
							var top = stack[stack.length - 1];
							if (top.hasElse) {
								diagnostics.push(Diagnostics.error(
									DiagCode.DCPreprocMalformed,
									"unexpected #elseif after #else",
									lineIndex.span(i, kwEnd)
								));
							} else if (top.parentActive && !top.branchTaken) {
								var condRes = evalCond(condExpr, kwEnd);
								top.branchActive = condRes;
								top.branchTaken = condRes;
								active = condRes;
							} else {
								top.branchActive = false;
								active = false;
							}
						}
					}
					appendSpaces(out, condEnd - i);
					i = condEnd;
					continue;
				} else if (kw == "else") {
					if (stack.length == 0) {
						diagnostics.push(Diagnostics.error(
							DiagCode.DCPreprocMalformed,
							"unexpected #else without matching #if",
							lineIndex.span(i, kwEnd)
						));
					} else {
						var top = stack[stack.length - 1];
						if (top.hasElse) {
							diagnostics.push(Diagnostics.error(
								DiagCode.DCPreprocMalformed,
								"duplicate #else in #if block",
								lineIndex.span(i, kwEnd)
							));
						} else {
							top.hasElse = true;
							var take = top.parentActive && !top.branchTaken;
							top.branchActive = take;
							top.branchTaken = true;
							active = take;
						}
					}
					appendSpaces(out, kwEnd - i);
					i = kwEnd;
					continue;
				} else if (kw == "end") {
					if (stack.length == 0) {
						diagnostics.push(Diagnostics.error(
							DiagCode.DCPreprocMalformed,
							"unexpected #end without matching #if",
							lineIndex.span(i, kwEnd)
						));
					} else {
						var popped = stack.pop();
						if (popped != null) {
							active = popped.parentActive;
						}
					}
					appendSpaces(out, kwEnd - i);
					i = kwEnd;
					continue;
				} else if (kw == "error" || kw == "line") {
					var lineEnd = kwEnd;
					while (lineEnd < len) {
						var ch = codeAt(source, lineEnd);
						if (ch == 10 || ch == 13) break;
						lineEnd = lineEnd + 1;
					}
					appendSpaces(out, lineEnd - i);
					i = lineEnd;
					continue;
				}
			}

			// Comment / string openers
			if (c == 47 && i + 1 < len) {
				var next = codeAt(source, i + 1);
				if (next == 47) {
					inLineComment = true;
					if (active) {
						out.addChar(47);
						out.addChar(47);
					} else {
						out.addChar(32);
						out.addChar(32);
					}
					i = i + 2;
					continue;
				} else if (next == 42) {
					inBlockComment = true;
					if (active) {
						out.addChar(47);
						out.addChar(42);
					} else {
						out.addChar(32);
						out.addChar(32);
					}
					i = i + 2;
					continue;
				}
			} else if (c == 34) {
				inDoubleStr = true;
			} else if (c == 39) {
				inSingleStr = true;
			}

			if (active) out.addChar(c) else out.addChar(32);
			i = i + 1;
		}

		while (stack.length > 0) {
			var unclosed = stack.pop();
			if (unclosed != null) {
				diagnostics.push(Diagnostics.error(
					DiagCode.DCPreprocUnclosed,
					"unclosed #if directive",
					lineIndex.span(unclosed.startOffset, unclosed.startOffset + 3)
				));
			}
		}

		return out.toString();
	}

	function scanCondEnd(source:String, start:Int, len:Int):Int {
		var p = start;
		while (p < len) {
			var c = codeAt(source, p);
			if (c == 32 || c == 9) {
				p = p + 1;
			} else {
				break;
			}
		}
		if (p >= len) return p;
		var c0 = codeAt(source, p);
		if (c0 == 10 || c0 == 13) return p;
		return skipCondExpr(source, p, len);
	}

	function skipCondExpr(source:String, pos:Int, len:Int):Int {
		var p = pos;
		while (p < len) {
			while (p < len && (codeAt(source, p) == 32 || codeAt(source, p) == 9)) p = p + 1;
			if (p >= len) break;
			var c = codeAt(source, p);
			if (c == 10 || c == 13) break;
			if (c == 33) {
				p = p + 1;
				continue;
			}
			if (c == 40) {
				var depth = 1;
				p = p + 1;
				while (p < len && depth > 0) {
					var ch = codeAt(source, p);
					if (ch == 40) depth = depth + 1
					else if (ch == 41) depth = depth - 1
					else if (ch == 34 || ch == 39) {
						var q = ch;
						p = p + 1;
						while (p < len) {
							var sc = codeAt(source, p);
							if (sc == 92 && p + 1 < len) p = p + 2
							else if (sc == q) {
								p = p + 1;
								break;
							} else p = p + 1;
						}
						continue;
					}
					p = p + 1;
				}
			} else if (c == 34 || c == 39) {
				var q = c;
				p = p + 1;
				while (p < len) {
					var sc = codeAt(source, p);
					if (sc == 92 && p + 1 < len) p = p + 2
					else if (sc == q) {
						p = p + 1;
						break;
					} else p = p + 1;
				}
			} else if (isDigit(c)) {
				while (p < len && (isDigit(codeAt(source, p)) || codeAt(source, p) == 46)) p = p + 1;
			} else if (isIdentStart(c)) {
				while (p < len && isDefineIdentChar(codeAt(source, p))) p = p + 1;
			} else {
				break;
			}

			var after = p;
			while (after < len && (codeAt(source, after) == 32 || codeAt(source, after) == 9)) after = after + 1;
			if (after >= len) break;
			var op1 = codeAt(source, after);
			var op2 = if (after + 1 < len) codeAt(source, after + 1) else -1;
			if ((op1 == 38 && op2 == 38) || (op1 == 124 && op2 == 124) || (op1 == 61 && op2 == 61) || (op1 == 33 && op2 == 61)) {
				p = after + 2;
				continue;
			}
			if (op1 == 60 || op1 == 62) {
				p = if (op2 == 61) after + 2 else after + 1;
				continue;
			}
			break;
		}
		return p;
	}

	function evalCond(expr:String, baseOffset:Int):Bool {
		this.condSrc = expr;
		this.condPos = 0;
		this.condLen = expr.length;
		this.condBaseOffset = baseOffset;
		skipCondWs();
		if (condPos >= condLen) {
			diagnostics.push(Diagnostics.error(
				DiagCode.DCPreprocMalformed,
				"empty #if condition",
				lineIndex.span(baseOffset, baseOffset + 1)
			));
			return false;
		}
		var v = parseOr();
		return isTruthy(v);
	}

	function skipCondWs():Void {
		while (condPos < condLen) {
			var c = codeAt(condSrc, condPos);
			if (c == 32 || c == 9 || c == 13 || c == 10) {
				condPos = condPos + 1;
			} else if (c == 47 && condPos + 1 < condLen && codeAt(condSrc, condPos + 1) == 47) {
				condPos = condLen;
			} else {
				break;
			}
		}
	}

	function parseOr():CondVal {
		var left = parseAnd();
		while (true) {
			skipCondWs();
			if (condPos + 1 < condLen && codeAt(condSrc, condPos) == 124 && codeAt(condSrc, condPos + 1) == 124) {
				condPos = condPos + 2;
				var right = parseAnd();
				left = CVBool(isTruthy(left) || isTruthy(right));
			} else {
				break;
			}
		}
		return left;
	}

	function parseAnd():CondVal {
		var left = parseEq();
		while (true) {
			skipCondWs();
			if (condPos + 1 < condLen && codeAt(condSrc, condPos) == 38 && codeAt(condSrc, condPos + 1) == 38) {
				condPos = condPos + 2;
				var right = parseEq();
				left = CVBool(isTruthy(left) && isTruthy(right));
			} else {
				break;
			}
		}
		return left;
	}

	function parseEq():CondVal {
		var left = parseCmp();
		while (true) {
			skipCondWs();
			if (condPos + 1 < condLen && codeAt(condSrc, condPos) == 61 && codeAt(condSrc, condPos + 1) == 61) {
				condPos = condPos + 2;
				var right = parseCmp();
				left = CVBool(valuesEqual(left, right));
			} else if (condPos + 1 < condLen && codeAt(condSrc, condPos) == 33 && codeAt(condSrc, condPos + 1) == 61) {
				condPos = condPos + 2;
				var right = parseCmp();
				left = CVBool(!valuesEqual(left, right));
			} else {
				break;
			}
		}
		return left;
	}

	function parseCmp():CondVal {
		var left = parseUnary();
		while (true) {
			skipCondWs();
			if (condPos >= condLen) break;
			var c = codeAt(condSrc, condPos);
			if (c == 60) {
				if (condPos + 1 < condLen && codeAt(condSrc, condPos + 1) == 61) {
					condPos = condPos + 2;
					var right = parseUnary();
					left = CVBool(compareValues(left, right) <= 0);
				} else {
					condPos = condPos + 1;
					var right = parseUnary();
					left = CVBool(compareValues(left, right) < 0);
				}
			} else if (c == 62) {
				if (condPos + 1 < condLen && codeAt(condSrc, condPos + 1) == 61) {
					condPos = condPos + 2;
					var right = parseUnary();
					left = CVBool(compareValues(left, right) >= 0);
				} else {
					condPos = condPos + 1;
					var right = parseUnary();
					left = CVBool(compareValues(left, right) > 0);
				}
			} else {
				break;
			}
		}
		return left;
	}

	function parseUnary():CondVal {
		skipCondWs();
		if (condPos < condLen) {
			var c = codeAt(condSrc, condPos);
			if (c == 33) {
				condPos = condPos + 1;
				var inner = parseUnary();
				return CVBool(!isTruthy(inner));
			} else if (c == 45) {
				condPos = condPos + 1;
				var inner = parseUnary();
				var n = toNumber(inner);
				if (n != null) return CVNum(-n);
				return CVNull;
			}
		}
		return parsePrimary();
	}

	function parsePrimary():CondVal {
		skipCondWs();
		if (condPos >= condLen) return CVBool(false);
		var c = codeAt(condSrc, condPos);
		if (c == 40) {
			condPos = condPos + 1;
			var inner = parseOr();
			skipCondWs();
			if (condPos < condLen && codeAt(condSrc, condPos) == 41) {
				condPos = condPos + 1;
			}
			return inner;
		}
		if (c == 34 || c == 39) {
			var quote = c;
			condPos = condPos + 1;
			var sb = new StringBuf();
			while (condPos < condLen) {
				var ch = codeAt(condSrc, condPos);
				if (ch == 92 && condPos + 1 < condLen) {
					condPos = condPos + 1;
					sb.addChar(codeAt(condSrc, condPos));
					condPos = condPos + 1;
				} else if (ch == quote) {
					condPos = condPos + 1;
					break;
				} else {
					sb.addChar(ch);
					condPos = condPos + 1;
				}
			}
			return CVStr(sb.toString());
		}
		if (isDigit(c)) {
			var start = condPos;
			while (condPos < condLen && (isDigit(codeAt(condSrc, condPos)) || codeAt(condSrc, condPos) == 46)) {
				condPos = condPos + 1;
			}
			var raw = condSrc.substring(start, condPos);
			return CVNum(Std.parseFloat(raw));
		}
		if (isIdentStart(c)) {
			var start = condPos;
			while (condPos < condLen && isDefineIdentChar(codeAt(condSrc, condPos))) {
				condPos = condPos + 1;
			}
			var name = condSrc.substring(start, condPos);
			if (name == "true") return CVBool(true);
			if (name == "false") return CVBool(false);
			if (name == "null") return CVNull;
			var val = lookupDefine(name);
			if (val != null) {
				return CVStr(val);
			}
			return CVNull;
		}
		condPos = condPos + 1;
		return CVBool(false);
	}

	function lookupDefine(name:String):Null<String> {
		if (defines.exists(name)) {
			return defines.get(name);
		}
		var norm = normalizeDefineKey(name);
		if (norm != name && defines.exists(norm)) {
			return defines.get(norm);
		}
		return null;
	}

	function isTruthy(v:CondVal):Bool {
		return switch (v) {
			case CVBool(b): b;
			case CVNum(n): n != 0.0;
			case CVStr(s): s != "" && s != "0" && s != "false";
			case CVNull: false;
		};
	}

	function toNumber(v:CondVal):Null<Float> {
		return switch (v) {
			case CVNum(n): n;
			case CVStr(s):
				var parsed = Std.parseFloat(s);
				if (Math.isNaN(parsed)) null else parsed;
			case CVBool(b): if (b) 1.0 else 0.0;
			case CVNull: null;
		};
	}

	function toStr(v:CondVal):Null<String> {
		return switch (v) {
			case CVStr(s): s;
			case CVNum(n): Std.string(n);
			case CVBool(b): if (b) "true" else "false";
			case CVNull: null;
		};
	}

	function valuesEqual(a:CondVal, b:CondVal):Bool {
		var na = toNumber(a);
		var nb = toNumber(b);
		if (na != null && nb != null) return na == nb;
		var sa = toStr(a);
		var sb = toStr(b);
		if (sa == null && sb == null) return true;
		if (sa == null || sb == null) return false;
		return sa == sb;
	}

	function compareValues(a:CondVal, b:CondVal):Int {
		var na = toNumber(a);
		var nb = toNumber(b);
		if (na != null && nb != null) {
			if (na < nb) return -1;
			if (na > nb) return 1;
			return 0;
		}
		var sa = toStr(a);
		var sb = toStr(b);
		if (sa == null && sb == null) return 0;
		if (sa == null) return -1;
		if (sb == null) return 1;
		if (sa < sb) return -1;
		if (sa > sb) return 1;
		return 0;
	}

	static function appendSpaces(buf:StringBuf, count:Int):Void {
		var k = 0;
		while (k < count) {
			buf.addChar(32);
			k = k + 1;
		}
	}

	static function codeAt(s:String, idx:Int):Int {
		var c = s.charCodeAt(idx);
		if (c == null) return -1;
		return c;
	}

	static function isDigit(c:Int):Bool {
		return c >= 48 && c <= 57;
	}

	static function isIdentStart(c:Int):Bool {
		return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;
	}

	static function isIdentChar(c:Int):Bool {
		return isIdentStart(c) || isDigit(c);
	}

	static function isDefineIdentChar(c:Int):Bool {
		return isIdentStart(c) || isDigit(c) || c == 46 || c == 45;
	}
}

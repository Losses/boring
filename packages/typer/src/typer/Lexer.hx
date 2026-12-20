package typer;

import std.StringBuf;
import typer.Source.DiagCode;
import typer.Source.Diagnostic;
import typer.Source.Diagnostics;
import typer.Source.LineIndex;
import typer.Token.InterpPart;
import typer.Token.Token;
import typer.Token.TokenKind;
import typer.Token.TokenUtil;

class Lexer {
	final source:String;
	final len:Int;
	final lineIndex:LineIndex;
	final diagnostics:Array<Diagnostic>;
	var pos:Int;

	public function new(source:String, lineIndex:LineIndex, diagnostics:Array<Diagnostic>) {
		this.source = source;
		this.len = source.length;
		this.lineIndex = lineIndex;
		this.diagnostics = diagnostics;
		this.pos = 0;
	}

	public static function tokenize(
		source:String,
		lineIndex:LineIndex,
		diagnostics:Array<Diagnostic>
	):Array<Token> {
		var lexer = new Lexer(source, lineIndex, diagnostics);
		return lexer.lexAll();
	}

	public function lexAll():Array<Token> {
		var tokens:Array<Token> = [];
		while (true) {
			var tok = nextToken();
			tokens.push(tok);
			if (tok.kind == TKEof) {
				break;
			}
		}
		return tokens;
	}

	function nextToken():Token {
		skipWhitespaceAndComments();
		if (pos >= len) {
			return makeTok(TKEof, len, len);
		}
		var start = pos;
		var c = codeAt(pos);

		// Identifiers & keywords
		if (isIdentStart(c)) {
			return readIdent(start);
		}

		// Numbers
		if (isDigit(c)) {
			return readNumber(start);
		}

		// Leading dot float (.5) vs ... vs .
		if (c == 46) {
			if (pos + 1 < len && isDigit(codeAt(pos + 1))) {
				return readNumber(start);
			}
			if (pos + 2 < len && codeAt(pos + 1) == 46 && codeAt(pos + 2) == 46) {
				pos = pos + 3;
				return makeTok(TKInterval, start, pos);
			}
			pos = pos + 1;
			return makeTok(TKDot, start, pos);
		}

		// Double-quoted string
		if (c == 34) {
			return readDoubleString(start);
		}

		// Single-quoted string (possibly interpolated)
		if (c == 39) {
			return readSingleString(start);
		}

		// Regex literal ~/pattern/flags or ~
		if (c == 126) {
			if (pos + 1 < len && codeAt(pos + 1) == 47) {
				return readRegex(start);
			}
			pos = pos + 1;
			return makeTok(TKTilde, start, pos);
		}

		// Metadata @: or @
		if (c == 64) {
			if (pos + 1 < len && codeAt(pos + 1) == 58) {
				pos = pos + 2;
				return makeTok(TKAtColon, start, pos);
			}
			pos = pos + 1;
			return makeTok(TKAt, start, pos);
		}

		// Operators & punctuation
		pos = pos + 1;
		switch (c) {
			case 40: return makeTok(TKLParen, start, pos);
			case 41: return makeTok(TKRParen, start, pos);
			case 91: return makeTok(TKLBracket, start, pos);
			case 93: return makeTok(TKRBracket, start, pos);
			case 123: return makeTok(TKLBrace, start, pos);
			case 125: return makeTok(TKRBrace, start, pos);
			case 44: return makeTok(TKComma, start, pos);
			case 58: return makeTok(TKColon, start, pos);
			case 59: return makeTok(TKSemicolon, start, pos);
			case 36: return makeTok(TKDollar, start, pos);
			case 43: // +
				if (peekCode() == 43) {
					pos = pos + 1;
					return makeTok(TKPlusPlus, start, pos);
				}
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKPlusEq, start, pos);
				}
				return makeTok(TKPlus, start, pos);
			case 45: // -
				if (peekCode() == 45) {
					pos = pos + 1;
					return makeTok(TKMinusMinus, start, pos);
				}
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKMinusEq, start, pos);
				}
				if (peekCode() == 62) {
					pos = pos + 1;
					return makeTok(TKArrow, start, pos);
				}
				return makeTok(TKMinus, start, pos);
			case 42: // *
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKStarEq, start, pos);
				}
				return makeTok(TKStar, start, pos);
			case 47: // /
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKSlashEq, start, pos);
				}
				return makeTok(TKSlash, start, pos);
			case 37: // %
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKPercentEq, start, pos);
				}
				return makeTok(TKPercent, start, pos);
			case 38: // &
				if (peekCode() == 38) {
					pos = pos + 1;
					return makeTok(TKAnd, start, pos);
				}
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKAmpEq, start, pos);
				}
				return makeTok(TKAmp, start, pos);
			case 124: // |
				if (peekCode() == 124) {
					pos = pos + 1;
					return makeTok(TKOr, start, pos);
				}
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKPipeEq, start, pos);
				}
				return makeTok(TKPipe, start, pos);
			case 94: // ^
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKCaretEq, start, pos);
				}
				return makeTok(TKCaret, start, pos);
			case 33: // !
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKBangEq, start, pos);
				}
				return makeTok(TKBang, start, pos);
			case 61: // =
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKEqEq, start, pos);
				}
				if (peekCode() == 62) {
					pos = pos + 1;
					return makeTok(TKFatArrow, start, pos);
				}
				return makeTok(TKEq, start, pos);
			case 60: // <
				if (peekCode() == 60) {
					pos = pos + 1;
					if (peekCode() == 61) {
						pos = pos + 1;
						return makeTok(TKShlEq, start, pos);
					}
					return makeTok(TKShl, start, pos);
				}
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKLtEq, start, pos);
				}
				return makeTok(TKLt, start, pos);
			case 62: // >
				if (peekCode() == 62) {
					pos = pos + 1;
					if (peekCode() == 62) {
						pos = pos + 1;
						if (peekCode() == 61) {
							pos = pos + 1;
							return makeTok(TKUShrEq, start, pos);
						}
						return makeTok(TKUShr, start, pos);
					}
					if (peekCode() == 61) {
						pos = pos + 1;
						return makeTok(TKShrEq, start, pos);
					}
					return makeTok(TKShr, start, pos);
				}
				if (peekCode() == 61) {
					pos = pos + 1;
					return makeTok(TKGtEq, start, pos);
				}
				return makeTok(TKGt, start, pos);
			case 63: // ?
				if (peekCode() == 63) {
					pos = pos + 1;
					if (peekCode() == 61) {
						pos = pos + 1;
						return makeTok(TKNullCoalEq, start, pos);
					}
					return makeTok(TKNullCoalesce, start, pos);
				}
				if (peekCode() == 46) {
					pos = pos + 1;
					return makeTok(TKQDot, start, pos);
				}
				return makeTok(TKQuestion, start, pos);
			case _:
		}
		diagnostics.push(Diagnostics.error(
			DiagCode.DCLexUnexpectedChar,
			"unexpected character '" + source.substring(start, pos) + "'",
			lineIndex.span(start, pos)
		));
		return nextToken();
	}

	function skipWhitespaceAndComments():Void {
		while (pos < len) {
			var c = codeAt(pos);
			if (c == 32 || c == 9 || c == 10 || c == 13) {
				pos = pos + 1;
			} else if (c == 47 && pos + 1 < len) {
				var next = codeAt(pos + 1);
				if (next == 47) {
					// Line comment
					pos = pos + 2;
					while (pos < len) {
						var ch = codeAt(pos);
						if (ch == 10 || ch == 13) {
							break;
						}
						pos = pos + 1;
					}
				} else if (next == 42) {
					// Block comment
					var commentStart = pos;
					pos = pos + 2;
					var closed = false;
					while (pos < len) {
						if (codeAt(pos) == 42 && pos + 1 < len && codeAt(pos + 1) == 47) {
							pos = pos + 2;
							closed = true;
							break;
						}
						pos = pos + 1;
					}
					if (!closed) {
						diagnostics.push(Diagnostics.error(
							DiagCode.DCLexUnterminatedComment,
							"unterminated block comment",
							lineIndex.span(commentStart, pos)
						));
					}
				} else {
					break;
				}
			} else {
				break;
			}
		}
	}

	function readIdent(start:Int):Token {
		while (pos < len && isIdentChar(codeAt(pos))) {
			pos = pos + 1;
		}
		var text = source.substring(start, pos);
		var kw = lookupKw(text);
		if (kw != null) {
			return makeTok(kw, start, pos);
		}
		return makeTok(TKIdent(text), start, pos);
	}

	static function lookupKw(ident:String):Null<TokenKind> {
		if (ident == "package") return TKPackage;
		if (ident == "import") return TKImport;
		if (ident == "using") return TKUsing;
		if (ident == "class") return TKClass;
		if (ident == "interface") return TKInterface;
		if (ident == "enum") return TKEnum;
		if (ident == "abstract") return TKAbstract;
		if (ident == "typedef") return TKTypedef;
		if (ident == "extends") return TKExtends;
		if (ident == "implements") return TKImplements;
		if (ident == "public") return TKPublic;
		if (ident == "private") return TKPrivate;
		if (ident == "static") return TKStatic;
		if (ident == "inline") return TKInline;
		if (ident == "override") return TKOverride;
		if (ident == "final") return TKFinal;
		if (ident == "var") return TKVar;
		if (ident == "function") return TKFunction;
		if (ident == "extern") return TKExtern;
		if (ident == "dynamic") return TKDynamic;
		if (ident == "macro") return TKMacro;
		if (ident == "from") return TKFrom;
		if (ident == "to") return TKTo;
		if (ident == "overload") return TKOverload;
		if (ident == "if") return TKIf;
		if (ident == "else") return TKElse;
		if (ident == "switch") return TKSwitch;
		if (ident == "case") return TKCase;
		if (ident == "default") return TKDefault;
		if (ident == "for") return TKFor;
		if (ident == "in") return TKIn;
		if (ident == "while") return TKWhile;
		if (ident == "do") return TKDo;
		if (ident == "break") return TKBreak;
		if (ident == "continue") return TKContinue;
		if (ident == "return") return TKReturn;
		if (ident == "try") return TKTry;
		if (ident == "catch") return TKCatch;
		if (ident == "throw") return TKThrow;
		if (ident == "new") return TKNew;
		if (ident == "cast") return TKCast;
		if (ident == "untyped") return TKUntyped;
		if (ident == "this") return TKThis;
		if (ident == "super") return TKSuper;
		if (ident == "true") return TKTrue;
		if (ident == "false") return TKFalse;
		if (ident == "null") return TKNull;
		if (ident == "operator") return TKOperator;
		return null;
	}

	function readNumber(start:Int):Token {
		var isFloat = false;
		var isHex = false;

		if (codeAt(pos) == 48 && pos + 1 < len) {
			var next = codeAt(pos + 1);
			if (next == 120 || next == 88) {
				// Hex literal 0x...
				isHex = true;
				pos = pos + 2;
				while (pos < len && (isHexDigit(codeAt(pos)) || codeAt(pos) == 95)) {
					pos = pos + 1;
				}
				return makeTok(TKInt(source.substring(start, pos), true), start, pos);
			}
		}

		while (pos < len && (isDigit(codeAt(pos)) || codeAt(pos) == 95)) {
			pos = pos + 1;
		}

		// Fractional part: watch out for '..' interval operator and method calls like 10.toString()
		if (pos < len && codeAt(pos) == 46) {
			var next = if (pos + 1 < len) codeAt(pos + 1) else -1;
			if (isDigit(next)) {
				isFloat = true;
				pos = pos + 1;
				while (pos < len && (isDigit(codeAt(pos)) || codeAt(pos) == 95)) {
					pos = pos + 1;
				}
			} else if (next != 46 && !isIdentStart(next)) {
				isFloat = true;
				pos = pos + 1;
			}
		}

		// Scientific notation exponent
		if (pos < len) {
			var ec = codeAt(pos);
			if (ec == 101 || ec == 69) {
				var look = pos + 1;
				if (look < len && (codeAt(look) == 43 || codeAt(look) == 45)) {
					look = look + 1;
				}
				if (look < len && isDigit(codeAt(look))) {
					isFloat = true;
					pos = look;
					while (pos < len && (isDigit(codeAt(pos)) || codeAt(pos) == 95)) {
						pos = pos + 1;
					}
				}
			}
		}

		var raw = source.substring(start, pos);
		if (isFloat) {
			return makeTok(TKFloat(raw), start, pos);
		}
		return makeTok(TKInt(raw, isHex), start, pos);
	}

	function readDoubleString(start:Int):Token {
		pos = pos + 1; // skip '"'
		var buf = new StringBuf();
		var closed = false;
		while (pos < len) {
			var c = codeAt(pos);
			if (c == 34) {
				pos = pos + 1;
				closed = true;
				break;
			}
			if (c == 92) {
				readEscape(buf);
			} else {
				buf.addChar(c);
				pos = pos + 1;
			}
		}
		if (!closed) {
			diagnostics.push(Diagnostics.error(
				DiagCode.DCLexUnterminatedString,
				"unterminated string literal",
				lineIndex.span(start, pos)
			));
		}
		return makeTok(TKString(buf.toString(), false), start, pos);
	}

	function readSingleString(start:Int):Token {
		pos = pos + 1; // skip '\''
		var buf = new StringBuf();
		var parts:Array<InterpPart> = [];
		var hasInterp = false;
		var segStart = pos;
		var closed = false;

		while (pos < len) {
			var c = codeAt(pos);
			if (c == 39) {
				pos = pos + 1;
				closed = true;
				break;
			}
			if (c == 92) {
				readEscape(buf);
			} else if (c == 36) {
				// '$'
				if (pos + 1 < len && codeAt(pos + 1) == 36) {
					// '$$' -> literal '$'
					buf.addChar(36);
					pos = pos + 2;
				} else if (pos + 1 < len && codeAt(pos + 1) == 123) {
					// '${expr}'
					hasInterp = true;
					if (buf.length > 0) {
						var seg = buf.toString();
						parts.push(IPText(seg, lineIndex.span(segStart, pos)));
						buf = new StringBuf();
					}
					var exprStart = pos;
					pos = pos + 2; // skip '${'
					var innerTokens = lexInterpExprTokens();
					parts.push(IPExpr(innerTokens, lineIndex.span(exprStart, pos)));
					segStart = pos;
				} else if (pos + 1 < len && isIdentStart(codeAt(pos + 1))) {
					// '$ident'
					hasInterp = true;
					if (buf.length > 0) {
						var seg = buf.toString();
						parts.push(IPText(seg, lineIndex.span(segStart, pos)));
						buf = new StringBuf();
					}
					var idStart = pos;
					pos = pos + 1; // skip '$'
					var nameStart = pos;
					while (pos < len && isIdentChar(codeAt(pos))) {
						pos = pos + 1;
					}
					var name = source.substring(nameStart, pos);
					parts.push(IPIdent(name, lineIndex.span(idStart, pos)));
					segStart = pos;
				} else {
					buf.addChar(36);
					pos = pos + 1;
				}
			} else {
				buf.addChar(c);
				pos = pos + 1;
			}
		}

		if (!closed) {
			diagnostics.push(Diagnostics.error(
				DiagCode.DCLexUnterminatedString,
				"unterminated string literal",
				lineIndex.span(start, pos)
			));
		}

		if (hasInterp) {
			if (buf.length > 0) {
				parts.push(IPText(buf.toString(), lineIndex.span(segStart, pos)));
			}
			return makeTok(TKInterpString(parts), start, pos);
		}
		return makeTok(TKString(buf.toString(), true), start, pos);
	}

	function lexInterpExprTokens():Array<Token> {
		var inner:Array<Token> = [];
		var braceDepth = 1;
		while (pos < len) {
			skipWhitespaceAndComments();
			if (pos >= len) {
				break;
			}
			var c = codeAt(pos);
			if (c == 125) {
				// '}'
				braceDepth = braceDepth - 1;
				if (braceDepth == 0) {
					pos = pos + 1;
					break;
				}
				inner.push(nextToken());
			} else if (c == 123) {
				braceDepth = braceDepth + 1;
				inner.push(nextToken());
			} else {
				var tok = nextToken();
				if (tok.kind == TKEof) {
					break;
				}
				inner.push(tok);
			}
		}
		inner.push(makeTok(TKEof, pos, pos));
		return inner;
	}

	function readEscape(buf:StringBuf):Void {
		pos = pos + 1; // skip '\'
		if (pos >= len) {
			return;
		}
		var c = codeAt(pos);
		pos = pos + 1;
		switch (c) {
			case 110: buf.addChar(10); // \n
			case 114: buf.addChar(13); // \r
			case 116: buf.addChar(9);  // \t
			case 92: buf.addChar(92);  // \\
			case 34: buf.addChar(34);  // \"
			case 39: buf.addChar(39);  // \'
			case 48: buf.addChar(0);   // \0
			case 120: // \xHH
				var code = readHexEscape(2);
				buf.addChar(code);
			case 117: // \uHHHH or \u{...}
				readUnicodeEscape(buf);
			case _:
				// Keep literal char (e.g. \$, \/)
				buf.addChar(c);
		}
	}

	function readUnicodeEscape(buf:StringBuf):Void {
		if (pos < len && codeAt(pos) == 123) {
			pos = pos + 1;
			var val = 0;
			while (pos < len && codeAt(pos) != 125) {
				var d = hexVal(codeAt(pos));
				if (d >= 0) {
					val = (val << 4) | d;
				}
				pos = pos + 1;
			}
			if (pos < len && codeAt(pos) == 125) {
				pos = pos + 1;
			}
			buf.addChar(val);
		} else {
			var code = readHexEscape(4);
			buf.addChar(code);
		}
	}

	function readHexEscape(digits:Int):Int {
		var val = 0;
		var i = 0;
		while (i < digits && pos < len) {
			var d = hexVal(codeAt(pos));
			if (d < 0) {
				break;
			}
			val = (val << 4) | d;
			pos = pos + 1;
			i = i + 1;
		}
		return val;
	}

	function readRegex(start:Int):Token {
		pos = pos + 2; // skip '~/'
		var patBuf = new StringBuf();
		var closed = false;
		while (pos < len) {
			var c = codeAt(pos);
			if (c == 92 && pos + 1 < len) {
				patBuf.addChar(92);
				patBuf.addChar(codeAt(pos + 1));
				pos = pos + 2;
			} else if (c == 47) {
				pos = pos + 1;
				closed = true;
				break;
			} else {
				patBuf.addChar(c);
				pos = pos + 1;
			}
		}
		if (!closed) {
			diagnostics.push(Diagnostics.error(
				DiagCode.DCLexUnterminatedString,
				"unterminated regex literal",
				lineIndex.span(start, pos)
			));
		}
		var flagsBuf = new StringBuf();
		while (pos < len && isAsciiAlpha(codeAt(pos))) {
			flagsBuf.addChar(codeAt(pos));
			pos = pos + 1;
		}
		var pat = patBuf.toString();
		var flags = flagsBuf.toString();
		return makeTok(TKRegex(pat, flags), start, pos);
	}

	function makeTok(kind:TokenKind, start:Int, end:Int):Token {
		return {
			kind: kind,
			span: lineIndex.span(start, end)
		};
	}

	function codeAt(idx:Int):Int {
		var c = source.charCodeAt(idx);
		if (c == null) {
			return -1;
		}
		return c;
	}

	function peekCode():Int {
		if (pos >= len) {
			return -1;
		}
		return codeAt(pos);
	}

	static function isDigit(c:Int):Bool {
		return c >= 48 && c <= 57;
	}

	static function isHexDigit(c:Int):Bool {
		return (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
	}

	static function hexVal(c:Int):Int {
		if (c >= 48 && c <= 57) return c - 48;
		if (c >= 65 && c <= 70) return c - 55;
		if (c >= 97 && c <= 102) return c - 87;
		return -1;
	}

	static function isAsciiAlpha(c:Int):Bool {
		return (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
	}

	static function isIdentStart(c:Int):Bool {
		return isAsciiAlpha(c) || c == 95;
	}

	static function isIdentChar(c:Int):Bool {
		return isIdentStart(c) || isDigit(c);
	}
}

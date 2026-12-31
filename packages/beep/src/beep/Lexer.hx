package beep;

import std.Result;
import beep.Ast.LexError;
import beep.Ast.NumSuffix;
import beep.Ast.Span;

enum TokenKind {
	// Literals
	TInt(raw:String, suffix:NumSuffix);
	TFloat(raw:String, suffix:NumSuffix);
	TString(value:String);
	TRawString(value:String);
	TChar(value:String);
	TStringStart(part:String);
	TStringMid(part:String);
	TStringEnd(part:String);
	TInterpStart;
	TInterpEnd;

	// Identifiers & specials
	TIdent(name:String);
	TSpecial(name:String);

	// Keywords
	KModule;
	KImport;
	KPub;
	KPrivate;
	KFn;
	KRecord;
	KEnum;
	KInterface;
	KImpl;
	KFor;
	KType;
	KConst;
	KIsland;
	KGraph;
	KExtern;
	KClass;
	KHost;
	KFrom;
	KBudget;
	KDomain;
	KSlot;
	KAdapter;
	KPlugin;
	KLoad;
	KProject;
	KContract;
	KInto;
	KPolicy;
	KDelay;
	KDiscard;
	KWhere;
	KState;
	KIn;
	KOut;
	KPure;
	KReads;
	KWrites;
	KFlow;
	KAsync;
	KAwait;
	KCheckpoint;
	KDefer;
	KInout;
	KMut;
	KDyn;
	KLet;
	KVar;
	KElse;
	KIf;
	KMatch;
	KWhile;
	KLoop;
	KBreak;
	KContinue;
	KReturn;
	KRace;
	KIs;
	KAs;
	KTrue;
	KFalse;
	KSelf;
	KSelfType;
	KPanic;

	// Delimiters
	TLParen;
	TRParen;
	TLBrace;
	TRBrace;
	TLBracket;
	TRBracket;
	TComma;
	TSemicolon;
	TColon;
	TColonColon;
	TTurbofish;
	TDot;
	TDotDot;
	TDotDotEq;
	TQuestion;
	TQuestionQuestion;
	TAt;
	TAtColon;

	// Arrows & pipe
	TArrow;
	TFatArrow;
	TLeftArrow;
	TBidiArrow;
	TPipeOp;

	// Operators
	TPlus;
	TMinus;
	TStar;
	TSlash;
	TPercent;
	TPlusEq;
	TMinusEq;
	TStarEq;
	TSlashEq;
	TPercentEq;
	TEq;
	TEqEq;
	TNotEq;
	TLt;
	TLtEq;
	TGt;
	TGtEq;
	TSpaceship;
	TAndAnd;
	TOrOr;
	TBang;
	TAmp;
	TPipe;
	TCaret;
	TTilde;
	TShl;
	TShr;
	TUShr;

	TEof;
}

typedef Token = {
	kind:TokenKind,
	lexeme:String,
	span:Span,
	lineBreakBefore:Bool
}

/**
 * Deterministic lexer for Beep.
 * Zero exceptions: returns Result<Array<Token>, LexError>.
 */
class Lexer {
	var file:String;
	var src:String;
	var len:Int;
	static inline var MAX_INTERP_DEPTH:Int = 64;

	var pos:Int;
	var bytePos:Int;
	var line:Int;
	var col:Int;
	var sawNewline:Bool;
	var tokens:Array<Token>;
	// Parallel stacks for active %(...) string interpolations.
	var interpParenDepth:Array<Int>;
	var interpEscapedDelim:Array<Bool>;

	function new(file:String, src:String) {
		this.file = file;
		this.src = src;
		this.len = src.length;
		this.pos = 0;
		this.bytePos = 0;
		this.line = 1;
		this.col = 1;
		this.sawNewline = false;
		this.tokens = [];
		this.interpParenDepth = [];
		this.interpEscapedDelim = [];
	}

	public static function tokenize(file:String, src:String):Result<Array<Token>, LexError> {
		var lexer = new Lexer(file, src);
		return lexer.run();
	}

	function errOf<T>(r:Result<T, LexError>):Null<LexError> {
		return switch (r) {
			case Ok(_): null;
			case Err(e): e;
		};
	}

	function isAtEnd():Bool {
		return pos >= len;
	}

	function peek():Int {
		if (pos >= len) return -1;
		var ch = src.charCodeAt(pos);
		return ch == null ? -1 : ch;
	}

	function peekAt(offset:Int):Int {
		var idx = pos + offset;
		if (idx < 0 || idx >= len) return -1;
		var ch = src.charCodeAt(idx);
		return ch == null ? -1 : ch;
	}

	static inline function utf8ByteWidth(code:Int):Int {
		if (code < 0) return 0;
		if (code <= 0x7F) return 1;
		if (code <= 0x7FF) return 2;
		if (code <= 0xFFFF) return 3;
		return 4;
	}

	function advance():Int {
		var ch = src.charCodeAt(pos);
		var c = ch == null ? -1 : ch;
		if (c == 13) {
			pos++;
			bytePos++;
			if (pos < len) {
				var nextCh = src.charCodeAt(pos);
				if (nextCh != null && nextCh == 10) {
					pos++;
					bytePos++;
				}
			}
			line++;
			col = 1;
			return 10;
		}
		if (c == 10) {
			pos++;
			bytePos++;
			line++;
			col = 1;
			return 10;
		}
		if (c >= 0xD800 && c <= 0xDBFF && pos + 1 < len) {
			var lowCh = src.charCodeAt(pos + 1);
			if (lowCh != null && lowCh >= 0xDC00 && lowCh <= 0xDFFF) {
				pos += 2;
				bytePos += 4;
				col++;
				return ((c - 0xD800) << 10) + (lowCh - 0xDC00) + 0x10000;
			}
		}
		pos++;
		bytePos += utf8ByteWidth(c);
		col++;
		return c;
	}

	function makeSpan(byteStart:Int, byteEnd:Int, sLine:Int, sCol:Int):Span {
		return {
			file: file,
			start: byteStart,
			end: byteEnd,
			line: sLine,
			col: sCol
		};
	}

	function emit(kind:TokenKind, srcStart:Int, srcEnd:Int, byteStart:Int, byteEnd:Int, sLine:Int, sCol:Int):Void {
		tokens.push({
			kind: kind,
			lexeme: src.substring(srcStart, srcEnd),
			span: makeSpan(byteStart, byteEnd, sLine, sCol),
			lineBreakBefore: sawNewline
		});
		sawNewline = false;
	}

	function err(message:String, byteStart:Int, byteEnd:Int, sLine:Int, sCol:Int):Result<Array<Token>, LexError> {
		return Err({
			message: message,
			span: makeSpan(byteStart, byteEnd, sLine, sCol)
		});
	}

	static inline function isAlpha(c:Int):Bool {
		return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;
	}

	static inline function isDigit(c:Int):Bool {
		return c >= 48 && c <= 57;
	}

	static inline function isHexDigit(c:Int):Bool {
		return isDigit(c) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
	}

	static inline function isAlphaNum(c:Int):Bool {
		return isAlpha(c) || isDigit(c);
	}

	function skipTrivia():Result<Bool, LexError> {
		while (!isAtEnd()) {
			var c = peek();
			if (c == 32 || c == 9) {
				advance();
			} else if (c == 10 || c == 13) {
				advance();
				sawNewline = true;
			} else if (c == 47 && peekAt(1) == 47) {
				// Line comment //
				advance();
				advance();
				while (!isAtEnd() && peek() != 10 && peek() != 13) {
					advance();
				}
			} else if (c == 47 && peekAt(1) == 42) {
				// Nested block comment /* ... */
				var sByte = bytePos;
				var sLine = line;
				var sCol = col;
				advance();
				advance();
				var depth = 1;
				while (!isAtEnd() && depth > 0) {
					var ch = peek();
					if (ch == 47 && peekAt(1) == 42) {
						advance();
						advance();
						depth++;
					} else if (ch == 42 && peekAt(1) == 47) {
						advance();
						advance();
						depth--;
					} else {
						if (ch == 10 || ch == 13) sawNewline = true;
						advance();
					}
				}
				if (depth > 0) {
					return Err({
						message: "Unterminated block comment",
						span: makeSpan(sByte, bytePos, sLine, sCol)
					});
				}
			} else {
				break;
			}
		}
		return Ok(true);
	}

	function run():Result<Array<Token>, LexError> {
		while (true) {
			var _lerr0:Null<LexError> = errOf(skipTrivia());
			if (_lerr0 != null) return Err(_lerr0);
			if (isAtEnd()) break;

			var start = pos;
			var sByte = bytePos;
			var sLine = line;
			var sCol = col;
			var c = peek();

			// Handle raw string r"..."
			if (c == 114 && peekAt(1) == 34) {
				advance(); // 'r'
				var _lerr1:Null<LexError> = errOf(scanRawString(start, sByte, sLine, sCol));
				if (_lerr1 != null) return Err(_lerr1);
				continue;
			}

			// Handle string literal "..." (with optional %(...) interpolation)
			if (c == 34) {
				var _lerr2:Null<LexError> = errOf(scanString(start, sByte, sLine, sCol, true, false));
				if (_lerr2 != null) return Err(_lerr2);
				continue;
			}

			// Handle escaped quote \" inside %(...) interpolation (used by trywrites such as join(\",\"))
			if (interpParenDepth.length > 0 && c == 92 && peekAt(1) == 34) {
				advance(); // '\'
				var _lerr3:Null<LexError> = errOf(scanString(start, sByte, sLine, sCol, true, true));
				if (_lerr3 != null) return Err(_lerr3);
				continue;
			}

			// Handle char literal 'x'
			if (c == 39) {
				var _lerr4:Null<LexError> = errOf(scanChar(start, sByte, sLine, sCol));
				if (_lerr4 != null) return Err(_lerr4);
				continue;
			}

			// Handle $special ($fault, $cancel, $rejected, $dead, $poison)
			if (c == 36 && isAlpha(peekAt(1))) {
				advance();
				while (!isAtEnd() && isAlphaNum(peek())) advance();
				emit(TSpecial(src.substring(start, pos)), start, pos, sByte, bytePos, sLine, sCol);
				continue;
			}

			// Numbers
			if (isDigit(c)) {
				var _lerr5:Null<LexError> = errOf(scanNumber(start, sByte, sLine, sCol));
				if (_lerr5 != null) return Err(_lerr5);
				continue;
			}

			// Identifiers & keywords
			if (isAlpha(c)) {
				while (!isAtEnd() && isAlphaNum(peek())) advance();
				var word = src.substring(start, pos);
				emit(keywordOrIdent(word), start, pos, sByte, bytePos, sLine, sCol);
				continue;
			}

			// Handle closing paren of an active string interpolation %(...)
			if (c == 41 && interpParenDepth.length > 0) {
				var depth = interpParenDepth[interpParenDepth.length - 1];
				if (depth == 0) {
					advance();
					emit(TInterpEnd, start, pos, sByte, bytePos, sLine, sCol);
					interpParenDepth.pop();
					var resumeEscaped = interpEscapedDelim.length > 0 ? interpEscapedDelim.pop() : false;
					var _lerr6:Null<LexError> = errOf(scanString(pos, bytePos, line, col, false, resumeEscaped == true));
					if (_lerr6 != null) return Err(_lerr6);
					continue;
				} else {
					interpParenDepth[interpParenDepth.length - 1] = depth - 1;
				}
			} else if (c == 40 && interpParenDepth.length > 0) {
				interpParenDepth[interpParenDepth.length - 1] = interpParenDepth[interpParenDepth.length - 1] + 1;
			}

			// Punctuation & operators
			var _lerr7:Null<LexError> = errOf(scanOperator(start, sByte, sLine, sCol));
			if (_lerr7 != null) return Err(_lerr7);
		}

		if (interpParenDepth.length > 0) {
			return err("Unterminated string interpolation", bytePos, bytePos, line, col);
		}
		emit(TEof, pos, pos, bytePos, bytePos, line, col);
		return Ok(tokens);
	}

	function scanRawString(start:Int, sByte:Int, sLine:Int, sCol:Int):Result<Bool, LexError> {
		advance(); // opening "
		var contentStart = pos;
		while (!isAtEnd() && peek() != 34) {
			advance();
		}
		if (isAtEnd()) {
			return Err({
				message: "Unterminated raw string literal",
				span: makeSpan(sByte, bytePos, sLine, sCol)
			});
		}
		var value = src.substring(contentStart, pos);
		advance(); // closing "
		emit(TRawString(value), start, pos, sByte, bytePos, sLine, sCol);
		return Ok(true);
	}

	static inline function hexVal(c:Int):Int {
		if (c >= 48 && c <= 57) return c - 48;
		if (c >= 65 && c <= 70) return c - 55;
		if (c >= 97 && c <= 102) return c - 87;
		return -1;
	}

	function scanEscape(errByteStart:Int, errLine:Int, errCol:Int, allowPercent:Bool):Result<String, LexError> {
		if (isAtEnd()) {
			return Err({
				message: "Unterminated escape sequence",
				span: makeSpan(errByteStart, bytePos, errLine, errCol)
			});
		}
		var esc = advance();
		if (esc == 110) return Ok("\n");
		if (esc == 114) return Ok("\r");
		if (esc == 116) return Ok("\t");
		if (esc == 34) return Ok("\"");
		if (esc == 39) return Ok("'");
		if (esc == 92) return Ok("\\");
		if (esc == 48) return Ok(String.fromCharCode(0));
		if (allowPercent && esc == 37) return Ok("%");
		if (esc == 120) {
			// \xNN: exactly 2 hex digits
			if (isAtEnd() || !isHexDigit(peek())) {
				return Err({
					message: "Invalid \\x escape sequence; expected 2 hex digits",
					span: makeSpan(errByteStart, bytePos, errLine, errCol)
				});
			}
			var h1 = hexVal(advance());
			if (isAtEnd() || !isHexDigit(peek())) {
				return Err({
					message: "Invalid \\x escape sequence; expected 2 hex digits",
					span: makeSpan(errByteStart, bytePos, errLine, errCol)
				});
			}
			var h2 = hexVal(advance());
			return Ok(String.fromCharCode((h1 << 4) | h2));
		}
		if (esc == 117) {
			if (peek() == 123) {
				// \u{H...}: 1..6 hex digits, valid Unicode scalar value
				advance(); // '{'
				var val = 0;
				var count = 0;
				while (!isAtEnd() && peek() != 125) {
					var d = peek();
					if (!isHexDigit(d)) {
						return Err({
							message: "Invalid hex digit in \\u{...} escape sequence",
							span: makeSpan(errByteStart, bytePos, errLine, errCol)
						});
					}
					advance();
					count++;
					if (count > 6) {
						return Err({
							message: "Too many hex digits in \\u{...} escape sequence",
							span: makeSpan(errByteStart, bytePos, errLine, errCol)
						});
					}
					val = (val << 4) | hexVal(d);
				}
				if (isAtEnd() || peek() != 125) {
					return Err({
						message: "Unterminated \\u{...} escape sequence",
						span: makeSpan(errByteStart, bytePos, errLine, errCol)
					});
				}
				advance(); // '}'
				if (count == 0) {
					return Err({
						message: "Empty \\u{} escape sequence",
						span: makeSpan(errByteStart, bytePos, errLine, errCol)
					});
				}
				if (val > 0x10FFFF || (val >= 0xD800 && val <= 0xDFFF)) {
					return Err({
						message: "Invalid Unicode scalar value in \\u{...} escape sequence",
						span: makeSpan(errByteStart, bytePos, errLine, errCol)
					});
				}
				return Ok(String.fromCharCode(val));
			} else {
				// \uHHHH: 4 hex digits
				var val4 = 0;
				var i = 0;
				while (i < 4) {
					if (isAtEnd() || !isHexDigit(peek())) {
						return Err({
							message: "Invalid \\u escape sequence; expected 4 hex digits or \\u{...}",
							span: makeSpan(errByteStart, bytePos, errLine, errCol)
						});
					}
					val4 = (val4 << 4) | hexVal(advance());
					i++;
				}
				if (val4 >= 0xD800 && val4 <= 0xDFFF) {
					return Err({
						message: "Invalid surrogate code point in \\u escape sequence",
						span: makeSpan(errByteStart, bytePos, errLine, errCol)
					});
				}
				return Ok(String.fromCharCode(val4));
			}
		}
		return Err({
			message: "Invalid escape sequence '\\" + String.fromCharCode(esc) + "'",
			span: makeSpan(errByteStart, bytePos, errLine, errCol)
		});
	}

	function scanString(start:Int, sByte:Int, sLine:Int, sCol:Int, isOpening:Bool, escapedQuoteDelim:Bool):Result<Bool, LexError> {
		if (isOpening) {
			advance(); // opening "
		}
		var buf = "";
		while (!isAtEnd()) {
			var c = peek();
			// End quote
			if (!escapedQuoteDelim && c == 34) {
				advance();
				var text = buf;
				if (isOpening) {
					emit(TString(text), start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TStringEnd(text), start, pos, sByte, bytePos, sLine, sCol);
				}
				return Ok(true);
			}
			// Escaped end quote \" for nested escaped string inside %(...)
			if (escapedQuoteDelim && c == 92 && peekAt(1) == 34) {
				advance();
				advance();
				var text = buf;
				if (isOpening) {
					emit(TString(text), start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TStringEnd(text), start, pos, sByte, bytePos, sLine, sCol);
				}
				return Ok(true);
			}
			// String interpolation %(expr)
			if (c == 37 && peekAt(1) == 40) {
				if (interpParenDepth.length >= MAX_INTERP_DEPTH) {
					return Err({
						message: "Maximum string interpolation nesting depth exceeded",
						span: makeSpan(sByte, bytePos, sLine, sCol)
					});
				}
				var text = buf;
				if (isOpening) {
					emit(TStringStart(text), start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TStringMid(text), start, pos, sByte, bytePos, sLine, sCol);
				}
				var iStart = pos;
				var iByte = bytePos;
				var iLine = line;
				var iCol = col;
				advance(); // '%'
				advance(); // '('
				emit(TInterpStart, iStart, pos, iByte, bytePos, iLine, iCol);
				interpParenDepth.push(0);
				interpEscapedDelim.push(escapedQuoteDelim);
				return Ok(true);
			}
			// Escape sequence
			if (c == 92) {
				var eByte = bytePos;
				var eLine = line;
				var eCol = col;
				advance();
				switch (scanEscape(eByte, eLine, eCol, true)) {
					case Ok(s): buf = buf + s;
					case Err(e): return Err(e);
				}
			} else {
				buf = buf + String.fromCharCode(advance());
			}
		}
		return Err({
			message: "Unterminated string literal",
			span: makeSpan(sByte, bytePos, sLine, sCol)
		});
	}

	function scanChar(start:Int, sByte:Int, sLine:Int, sCol:Int):Result<Bool, LexError> {
		advance(); // opening '
		if (isAtEnd()) {
			return Err({
				message: "Unterminated char literal",
				span: makeSpan(sByte, bytePos, sLine, sCol)
			});
		}
		var buf = "";
		var eByte = bytePos;
		var eLine = line;
		var eCol = col;
		var c = advance();
		if (c == 92) {
			switch (scanEscape(eByte, eLine, eCol, false)) {
				case Ok(s): buf = buf + s;
				case Err(e): return Err(e);
			}
		} else {
			buf = buf + String.fromCharCode(c);
		}
		if (isAtEnd() || peek() != 39) {
			return Err({
				message: "Expected closing single quote in char literal",
				span: makeSpan(sByte, bytePos, sLine, sCol)
			});
		}
		advance(); // closing '
		var chStr = buf;
		emit(TChar(chStr), start, pos, sByte, bytePos, sLine, sCol);
		return Ok(true);
	}

	static function suffixName(suf:NumSuffix):String {
		return switch (suf) {
			case SNone: "";
			case SDecimal: "d";
			case SMs: "ms";
			case SSec: "s";
			case STick: "tick";
			case STicks: "ticks";
			case SI64: "i64";
			case SU64: "u64";
			case SF32: "f32";
			case SF64: "f64";
		};
	}

	function scanBaseDigits(baseName:String, sByte:Int, sLine:Int, sCol:Int, isValidDigit:Int->Bool):Result<Bool, LexError> {
		if (peek() == 95) {
			return Err({
				message: "Leading underscore in " + baseName + " literal",
				span: makeSpan(sByte, bytePos, sLine, sCol)
			});
		}
		var digits = 0;
		var prevUnderscore = false;
		while (!isAtEnd()) {
			var d = peek();
			if (d == 95) {
				if (prevUnderscore) {
					return Err({
						message: "Consecutive underscores in " + baseName + " literal",
						span: makeSpan(sByte, bytePos, sLine, sCol)
					});
				}
				prevUnderscore = true;
				advance();
			} else if (isValidDigit(d)) {
				digits++;
				prevUnderscore = false;
				advance();
			} else {
				break;
			}
		}
		if (digits == 0) {
			return Err({
				message: "Expected " + baseName + " digits",
				span: makeSpan(sByte, bytePos, sLine, sCol)
			});
		}
		if (prevUnderscore) {
			return Err({
				message: "Trailing underscore in " + baseName + " literal",
				span: makeSpan(sByte, bytePos, sLine, sCol)
			});
		}
		if (isDigit(peek())) {
			return Err({
				message: "Invalid " + baseName + " digit '" + String.fromCharCode(peek()) + "'",
				span: makeSpan(sByte, bytePos, sLine, sCol)
			});
		}
		return Ok(true);
	}

	function scanDecimalDigits(label:String, sByte:Int, sLine:Int, sCol:Int):Result<Bool, LexError> {
		var prevUnderscore = false;
		while (!isAtEnd()) {
			var d = peek();
			if (d == 95) {
				if (prevUnderscore) {
					return Err({
						message: "Consecutive underscores in " + label,
						span: makeSpan(sByte, bytePos, sLine, sCol)
					});
				}
				prevUnderscore = true;
				advance();
			} else if (isDigit(d)) {
				prevUnderscore = false;
				advance();
			} else {
				break;
			}
		}
		if (prevUnderscore) {
			return Err({
				message: "Trailing underscore in " + label,
				span: makeSpan(sByte, bytePos, sLine, sCol)
			});
		}
		return Ok(true);
	}

	function validateNumSuffix(suf:NumSuffix, isFloat:Bool, isNonDecimalBase:Bool, sByte:Int, sLine:Int, sCol:Int):Result<NumSuffix, LexError> {
		if (suf == SNone) return Ok(SNone);
		if (isNonDecimalBase) {
			if (suf != SI64 && suf != SU64) {
				return Err({
					message: "Suffix '" + suffixName(suf) + "' is not valid for non-decimal integer literal",
					span: makeSpan(sByte, bytePos, sLine, sCol)
				});
			}
		} else if (isFloat) {
			if (suf != SF32 && suf != SF64 && suf != SDecimal) {
				return Err({
					message: "Suffix '" + suffixName(suf) + "' is not valid for float literal",
					span: makeSpan(sByte, bytePos, sLine, sCol)
				});
			}
		}
		return Ok(suf);
	}

	function scanNumber(start:Int, sByte:Int, sLine:Int, sCol:Int):Result<Bool, LexError> {
		var isFloat = false;
		// Check base prefix 0x / 0b / 0o
		if (peek() == 48 && (peekAt(1) == 120 || peekAt(1) == 88)) {
			advance();
			advance();
			var _herr = errOf(scanBaseDigits("hex", sByte, sLine, sCol, isHexDigit));
			if (_herr != null) return Err(_herr);
			var rawHex = src.substring(start, pos);
			var suffixHex:NumSuffix = SNone;
			switch (scanNumSuffix(sByte, sLine, sCol)) {
				case Ok(s): suffixHex = s;
				case Err(e): return Err(e);
			}
			switch (validateNumSuffix(suffixHex, false, true, sByte, sLine, sCol)) {
				case Ok(s): suffixHex = s;
				case Err(e): return Err(e);
			}
			emit(TInt(rawHex, suffixHex), start, pos, sByte, bytePos, sLine, sCol);
			return Ok(true);
		}
		if (peek() == 48 && (peekAt(1) == 98 || peekAt(1) == 66)) {
			advance();
			advance();
			var _berr = errOf(scanBaseDigits("binary", sByte, sLine, sCol, function(d:Int):Bool { return d == 48 || d == 49; }));
			if (_berr != null) return Err(_berr);
			var rawBin = src.substring(start, pos);
			var suffixBin:NumSuffix = SNone;
			switch (scanNumSuffix(sByte, sLine, sCol)) {
				case Ok(s): suffixBin = s;
				case Err(e): return Err(e);
			}
			switch (validateNumSuffix(suffixBin, false, true, sByte, sLine, sCol)) {
				case Ok(s): suffixBin = s;
				case Err(e): return Err(e);
			}
			emit(TInt(rawBin, suffixBin), start, pos, sByte, bytePos, sLine, sCol);
			return Ok(true);
		}
		if (peek() == 48 && (peekAt(1) == 111 || peekAt(1) == 79)) {
			advance();
			advance();
			var _oerr = errOf(scanBaseDigits("octal", sByte, sLine, sCol, function(d:Int):Bool { return d >= 48 && d <= 55; }));
			if (_oerr != null) return Err(_oerr);
			var rawOct = src.substring(start, pos);
			var suffixOct:NumSuffix = SNone;
			switch (scanNumSuffix(sByte, sLine, sCol)) {
				case Ok(s): suffixOct = s;
				case Err(e): return Err(e);
			}
			switch (validateNumSuffix(suffixOct, false, true, sByte, sLine, sCol)) {
				case Ok(s): suffixOct = s;
				case Err(e): return Err(e);
			}
			emit(TInt(rawOct, suffixOct), start, pos, sByte, bytePos, sLine, sCol);
			return Ok(true);
		}

		// Decimal integer part
		var _derr = errOf(scanDecimalDigits("numeric literal", sByte, sLine, sCol));
		if (_derr != null) return Err(_derr);

		// Fractional part (only if followed by a digit, so `0..10` and `1.toF64()` work)
		if (peek() == 46) {
			if (isDigit(peekAt(1))) {
				isFloat = true;
				advance(); // '.'
				var _ferr = errOf(scanDecimalDigits("float literal", sByte, sLine, sCol));
				if (_ferr != null) return Err(_ferr);
			} else if (isAlpha(peekAt(1))) {
				// Check for forbidden dot-unit literals like 100.ms / 100.ticks
				var look = pos + 1;
				while (look < len && isAlphaNum(src.charCodeAt(look))) look++;
				var afterDot = src.substring(pos + 1, look);
				if (afterDot == "ms" || afterDot == "s" || afterDot == "tick" || afterDot == "ticks") {
					return Err({
						message: "Dot-unit literal '" + src.substring(start, look) + "' is forbidden; use attached suffix",
						span: makeSpan(sByte, bytePos + (look - pos), sLine, sCol)
					});
				}
			}
		}

		// Exponent part
		if (peek() == 101 || peek() == 69) {
			var next1 = peekAt(1);
			var next2 = peekAt(2);
			if (isDigit(next1) || ((next1 == 43 || next1 == 45) && isDigit(next2))) {
				isFloat = true;
				advance(); // 'e' / 'E'
				if (peek() == 43 || peek() == 45) advance();
				var _eerr = errOf(scanDecimalDigits("exponent literal", sByte, sLine, sCol));
				if (_eerr != null) return Err(_eerr);
			}
		}

		var rawDec = src.substring(start, pos);
		var suffixDec:NumSuffix = SNone;
		switch (scanNumSuffix(sByte, sLine, sCol)) {
			case Ok(s): suffixDec = s;
			case Err(e): return Err(e);
		}
		switch (validateNumSuffix(suffixDec, isFloat, false, sByte, sLine, sCol)) {
			case Ok(s): suffixDec = s;
			case Err(e): return Err(e);
		}
		if (isFloat) {
			emit(TFloat(rawDec, suffixDec), start, pos, sByte, bytePos, sLine, sCol);
		} else {
			emit(TInt(rawDec, suffixDec), start, pos, sByte, bytePos, sLine, sCol);
		}
		return Ok(true);
	}

	function scanNumSuffix(numByteStart:Int, numLine:Int, numCol:Int):Result<NumSuffix, LexError> {
		if (!isAlpha(peek())) return Ok(SNone);
		var sStart = pos;
		var look = pos;
		while (look < len && isAlphaNum(src.charCodeAt(look))) look++;
		var suf = src.substring(sStart, look);
		var out:NumSuffix = SNone;
		if (suf == "d") out = SDecimal;
		else if (suf == "ms") out = SMs;
		else if (suf == "s") out = SSec;
		else if (suf == "tick") out = STick;
		else if (suf == "ticks") out = STicks;
		else if (suf == "i64") out = SI64;
		else if (suf == "u64") out = SU64;
		else if (suf == "f32") out = SF32;
		else if (suf == "f64") out = SF64;
		pos = look;
		var delta = look - sStart;
		bytePos += delta;
		col += delta;
		if (out == SNone) {
			return Err({
				message: "Unknown numeric suffix '" + suf + "'",
				span: makeSpan(numByteStart, bytePos, numLine, numCol)
			});
		}
		return Ok(out);
	}

	function scanOperator(start:Int, sByte:Int, sLine:Int, sCol:Int):Result<Bool, LexError> {
		var c = advance();
		var n1 = peek();
		var n2 = peekAt(1);

		if (c == 40) {
			emit(TLParen, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 41) {
			emit(TRParen, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 123) {
			emit(TLBrace, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 125) {
			emit(TRBrace, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 91) {
			emit(TLBracket, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 93) {
			emit(TRBracket, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 44) {
			emit(TComma, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 59) {
			emit(TSemicolon, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 126) {
			emit(TTilde, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 94) {
			emit(TCaret, start, pos, sByte, bytePos, sLine, sCol);
		} else if (c == 64) {
 // @ or @:
				if (n1 == 58) {
					advance();
					emit(TAtColon, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TAt, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 58) {
 // :, ::, ::<
				if (n1 == 58 && n2 == 60) {
					advance();
					advance();
					emit(TTurbofish, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 58) {
					advance();
					emit(TColonColon, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TColon, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 46) {
 // ., .., ..=
				if (n1 == 46 && n2 == 61) {
					advance();
					advance();
					emit(TDotDotEq, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 46) {
					advance();
					emit(TDotDot, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TDot, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 63) {
 // ?, ??
				if (n1 == 63) {
					advance();
					emit(TQuestionQuestion, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TQuestion, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 43) {
 // +, +=
				if (n1 == 61) {
					advance();
					emit(TPlusEq, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TPlus, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 45) {
 // -, -=, ->
				if (n1 == 62) {
					advance();
					emit(TArrow, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 61) {
					advance();
					emit(TMinusEq, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TMinus, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 42) {
 // *, *=
				if (n1 == 61) {
					advance();
					emit(TStarEq, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TStar, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 47) {
 // /, /=
				if (n1 == 61) {
					advance();
					emit(TSlashEq, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TSlash, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 37) {
 // %, %=
				if (n1 == 61) {
					advance();
					emit(TPercentEq, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TPercent, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 61) {
 // =, ==, =>
				if (n1 == 61) {
					advance();
					emit(TEqEq, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 62) {
					advance();
					emit(TFatArrow, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TEq, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 33) {
 // !, !=
				if (n1 == 61) {
					advance();
					emit(TNotEq, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TBang, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 60) {
 // <, <=, <<, <-, <->, <=>
				if (n1 == 45 && n2 == 62) {
					advance();
					advance();
					emit(TBidiArrow, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 61 && n2 == 62) {
					advance();
					advance();
					emit(TSpaceship, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 45) {
					advance();
					emit(TLeftArrow, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 61) {
					advance();
					emit(TLtEq, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 60) {
					advance();
					emit(TShl, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TLt, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 62) {
 // >, >=, >>, >>>
				if (n1 == 62 && n2 == 62) {
					advance();
					advance();
					emit(TUShr, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 62) {
					advance();
					emit(TShr, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 61) {
					advance();
					emit(TGtEq, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TGt, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 38) {
 // &, &&
				if (n1 == 38) {
					advance();
					emit(TAndAnd, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TAmp, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else if (c == 124) {
 // |, ||, |>
				if (n1 == 124) {
					advance();
					emit(TOrOr, start, pos, sByte, bytePos, sLine, sCol);
				} else if (n1 == 62) {
					advance();
					emit(TPipeOp, start, pos, sByte, bytePos, sLine, sCol);
				} else {
					emit(TPipe, start, pos, sByte, bytePos, sLine, sCol);
				}
		} else {
				return Err({
					message: "Unexpected character '" + String.fromCharCode(c) + "'",
					span: makeSpan(sByte, bytePos, sLine, sCol)
				});
		}
		return Ok(true);
	}

	static function keywordOrIdent(word:String):TokenKind {
		if (word == "module") return KModule;
		else if (word == "import") return KImport;
		else if (word == "pub") return KPub;
		else if (word == "private") return KPrivate;
		else if (word == "fn") return KFn;
		else if (word == "record") return KRecord;
		else if (word == "enum") return KEnum;
		else if (word == "interface") return KInterface;
		else if (word == "impl") return KImpl;
		else if (word == "for") return KFor;
		else if (word == "type") return KType;
		else if (word == "const") return KConst;
		else if (word == "island") return KIsland;
		else if (word == "graph") return KGraph;
		else if (word == "extern") return KExtern;
		else if (word == "class") return KClass;
		else if (word == "host") return KHost;
		else if (word == "from") return KFrom;
		else if (word == "budget") return KBudget;
		else if (word == "domain") return KDomain;
		else if (word == "slot") return KSlot;
		else if (word == "adapter") return KAdapter;
		else if (word == "plugin") return KPlugin;
		else if (word == "load") return KLoad;
		else if (word == "project") return KProject;
		else if (word == "contract") return KContract;
		else if (word == "into") return KInto;
		else if (word == "policy") return KPolicy;
		else if (word == "delay") return KDelay;
		else if (word == "discard") return KDiscard;
		else if (word == "where") return KWhere;
		else if (word == "state") return KState;
		else if (word == "in") return KIn;
		else if (word == "out") return KOut;
		else if (word == "pure") return KPure;
		else if (word == "reads") return KReads;
		else if (word == "writes") return KWrites;
		else if (word == "flow") return KFlow;
		else if (word == "async") return KAsync;
		else if (word == "await") return KAwait;
		else if (word == "checkpoint") return KCheckpoint;
		else if (word == "defer") return KDefer;
		else if (word == "inout") return KInout;
		else if (word == "mut") return KMut;
		else if (word == "dyn") return KDyn;
		else if (word == "let") return KLet;
		else if (word == "var") return KVar;
		else if (word == "else") return KElse;
		else if (word == "if") return KIf;
		else if (word == "match") return KMatch;
		else if (word == "while") return KWhile;
		else if (word == "loop") return KLoop;
		else if (word == "break") return KBreak;
		else if (word == "continue") return KContinue;
		else if (word == "return") return KReturn;
		else if (word == "race") return KRace;
		else if (word == "is") return KIs;
		else if (word == "as") return KAs;
		else if (word == "true") return KTrue;
		else if (word == "false") return KFalse;
		else if (word == "self") return KSelf;
		else if (word == "Self") return KSelfType;
		else if (word == "panic") return KPanic;
		return TIdent(word);
	}
}

package typer;

/**
 * Compact source span (0-based byte/char offsets, 1-based line and column).
 */
typedef Span = {
	fileIdx:Int,
	start:Int,
	end:Int,
	line:Int,
	col:Int
}

/**
 * 1-based line and column resolved from a 0-based byte/char offset.
 */
typedef LineCol = {
	line:Int,
	col:Int
}

/**
 * Precomputed line-start offset index with O(log N) binary search
 * for offset -> (line, col) resolution.
 */
class LineIndex {
	public final fileIdx:Int;
	public final filePath:String;
	public final sourceLength:Int;
	final lineStarts:Array<Int>;

	public function new(fileIdx:Int, filePath:String, source:String) {
		this.fileIdx = fileIdx;
		this.filePath = filePath;
		this.sourceLength = source.length;
		this.lineStarts = [0];
		var i = 0;
		var len = source.length;
		while (i < len) {
			var code = source.charCodeAt(i);
			if (code == 10) {
				// '\n'
				this.lineStarts.push(i + 1);
			} else if (code == 13) {
				// '\r' or '\r\n'
				if (i + 1 < len && source.charCodeAt(i + 1) == 10) {
					i = i + 1;
				}
				this.lineStarts.push(i + 1);
			}
			i = i + 1;
		}
	}

	public function lineCount():Int {
		return this.lineStarts.length;
	}

	/**
	 * Resolves a 0-based offset to a 1-based (line, col) using binary search.
	 */
	public function lineColAt(offset:Int):LineCol {
		var clamped = offset;
		if (clamped < 0) {
			clamped = 0;
		}
		if (clamped > this.sourceLength) {
			clamped = this.sourceLength;
		}
		var lo = 0;
		var hi = this.lineStarts.length - 1;
		while (lo < hi) {
			var mid = (lo + hi + 1) >> 1;
			if (this.lineStarts[mid] <= clamped) {
				lo = mid;
			} else {
				hi = mid - 1;
			}
		}
		return {
			line: lo + 1,
			col: (clamped - this.lineStarts[lo]) + 1
		};
	}

	/**
	 * Builds a Span from 0-based [start, end) offsets.
	 */
	public function span(start:Int, end:Int):Span {
		var lc = lineColAt(start);
		return {
			fileIdx: this.fileIdx,
			start: start,
			end: end,
			line: lc.line,
			col: lc.col
		};
	}

	/**
	 * Returns a sentinel empty span pointing at file start.
	 */
	public static function emptySpan(fileIdx:Int):Span {
		return {
			fileIdx: fileIdx,
			start: 0,
			end: 0,
			line: 1,
			col: 1
		};
	}
}

enum DiagSeverity {
	DSError;
	DSWarning;
	DSNote;
}

enum DiagCode {
	// Lexer & preprocessor
	DCLexUnexpectedChar;
	DCLexUnterminatedString;
	DCLexUnterminatedComment;
	DCLexInvalidEscape;
	DCLexInvalidNumber;
	DCPreprocMalformed;
	DCPreprocUnclosed;
	// Parser
	DCParseUnexpectedToken;
	DCParseExpected;
	DCParseInvalidPattern;
	DCParseInvalidMetadata;
	// Module loader & symbols
	DCModNotFound;
	DCModDuplicateType;
	DCModCycle;
	DCNameUnresolved;
	DCNameDuplicate;
	DCNameAmbiguous;
	// Type checker & unifier
	DCTyMismatch;
	DCTyOccursCheck;
	DCTyArityMismatch;
	DCTyMissingField;
	DCTyInvalidAccess;
	DCTyNotCallable;
	DCTyNotIndexable;
	DCTyInvalidCast;
	DCTyInvalidOverride;
	DCTyMissingReturn;
	DCTyCannotInfer;
	// Pattern matching
	DCPatNonExhaustive;
	DCPatUnreachable;
	DCPatInvalidBind;
	// Boring V01-V20 rules
	DCBoringRule(ruleId:String);
	// Emitters
	DCEmitFailure;
}

typedef DiagLabel = {
	span:Span,
	message:String
}

typedef Diagnostic = {
	severity:DiagSeverity,
	code:DiagCode,
	message:String,
	span:Span,
	labels:Array<DiagLabel>
}

class Diagnostics {
	public static function severityName(sev:DiagSeverity):String {
		return switch (sev) {
			case DSError: "error";
			case DSWarning: "warning";
			case DSNote: "note";
		};
	}

	public static function codeName(code:DiagCode):String {
		return switch (code) {
			case DCLexUnexpectedChar: "E0001";
			case DCLexUnterminatedString: "E0002";
			case DCLexUnterminatedComment: "E0003";
			case DCLexInvalidEscape: "E0004";
			case DCLexInvalidNumber: "E0005";
			case DCPreprocMalformed: "E0010";
			case DCPreprocUnclosed: "E0011";
			case DCParseUnexpectedToken: "E0100";
			case DCParseExpected: "E0101";
			case DCParseInvalidPattern: "E0102";
			case DCParseInvalidMetadata: "E0103";
			case DCModNotFound: "E0200";
			case DCModDuplicateType: "E0201";
			case DCModCycle: "E0202";
			case DCNameUnresolved: "E0300";
			case DCNameDuplicate: "E0301";
			case DCNameAmbiguous: "E0302";
			case DCTyMismatch: "E0400";
			case DCTyOccursCheck: "E0401";
			case DCTyArityMismatch: "E0402";
			case DCTyMissingField: "E0403";
			case DCTyInvalidAccess: "E0404";
			case DCTyNotCallable: "E0405";
			case DCTyNotIndexable: "E0406";
			case DCTyInvalidCast: "E0407";
			case DCTyInvalidOverride: "E0408";
			case DCTyMissingReturn: "E0409";
			case DCTyCannotInfer: "E0410";
			case DCPatNonExhaustive: "E0500";
			case DCPatUnreachable: "E0501";
			case DCPatInvalidBind: "E0502";
			case DCBoringRule(ruleId): ruleId;
			case DCEmitFailure: "E0900";
		};
	}

	public static function error(code:DiagCode, message:String, span:Span):Diagnostic {
		return {
			severity: DSError,
			code: code,
			message: message,
			span: span,
			labels: []
		};
	}

	public static function warning(code:DiagCode, message:String, span:Span):Diagnostic {
		return {
			severity: DSWarning,
			code: code,
			message: message,
			span: span,
			labels: []
		};
	}

	public static function format(diag:Diagnostic, filePath:String):String {
		return filePath + ":" + diag.span.line + ":" + diag.span.col
			+ ": " + severityName(diag.severity)
			+ " [" + codeName(diag.code) + "]: "
			+ diag.message;
	}
}

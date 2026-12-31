package beep;

import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Lexer;
import beep.Lexer.Token;
import beep.Lexer.TokenKind;
import beep.Ast.NumSuffix;
import std.Test;
import beep.BeepTestPaths;

/**
 * Self-contained Lexer test runner for Beep (pure Boring).
 * Zero exceptions: uses explicit Result switches.
 */
class LexerTest {
	static var passed = 0;
	static var failed = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (cond) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL [" + label + "]");
		}
	}

	static function tokenKindTag(k:TokenKind):String {
		return switch (k) {
			case TInt(_, _): "TInt";
			case TFloat(_, _): "TFloat";
			case TString(_): "TString";
			case TRawString(_): "TRawString";
			case TChar(_): "TChar";
			case TStringStart(_): "TStringStart";
			case TStringMid(_): "TStringMid";
			case TStringEnd(_): "TStringEnd";
			case TInterpStart: "TInterpStart";
			case TInterpEnd: "TInterpEnd";
			case TIdent(_): "TIdent";
			case TSpecial(_): "TSpecial";
			case KLet: "KLet";
			case KFn: "KFn";
			case KPub: "KPub";
			case TEq: "TEq";
			case TEof: "TEof";
			case TLParen: "TLParen";
			case TRParen: "TRParen";
			case TDot: "TDot";
			case TComma: "TComma";
			case TColon: "TColon";
			case TArrow: "TArrow";
			case TPlus: "TPlus";
			case TTurbofish: "TTurbofish";
			case TLt: "TLt";
			case TGt: "TGt";
			case TBidiArrow: "TBidiArrow";
			case TPipeOp: "TPipeOp";
			case TQuestionQuestion: "TQuestionQuestion";
			case TSpaceship: "TSpaceship";
			case TUShr: "TUShr";
			case TShl: "TShl";
			case TDotDotEq: "TDotDotEq";
			case TDotDot: "TDotDot";
			case KModule | KImport | KPrivate | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLBrace | TRBrace | TLBracket | TRBracket | TSemicolon | TColonColon | TQuestion | TAt | TAtColon | TFatArrow | TLeftArrow | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEqEq | TNotEq | TLtEq | TGtEq | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShr:
				"Other";
		};
	}

	static function suffixTag(s:NumSuffix):String {
		return switch (s) {
			case SNone: "SNone";
			case SDecimal: "SDecimal";
			case SMs: "SMs";
			case SSec: "SSec";
			case STick: "STick";
			case STicks: "STicks";
			case SI64: "SI64";
			case SU64: "SU64";
			case SF32: "SF32";
			case SF64: "SF64";
		};
	}

	static function assertOk(label:String, src:String, minTokens:Int):Void {
		switch (Lexer.tokenize(label, src)) {
			case Ok(toks):
				if (toks.length >= minTokens) {
					passed++;
				} else {
					failed++;
					Console.log("FAIL [" + label + "]: expected >= " + minTokens + " tokens, got " + toks.length);
				}
			case Err(e):
				failed++;
				Console.log("FAIL [" + label + "]: unexpected lex error at " + e.span.line + ":" + e.span.col + " - " + e.message);
		}
	}

	static function assertErr(label:String, src:String):Void {
		switch (Lexer.tokenize(label, src)) {
			case Ok(_):
				failed++;
				Console.log("FAIL [" + label + "]: expected lex error, but succeeded");
			case Err(_):
				passed++;
		}
	}

	static function assertSingleStringValue(label:String, src:String, expected:String):Void {
		switch (Lexer.tokenize(label, src)) {
			case Ok(toks):
				if (toks.length < 1) {
					failed++;
					Console.log("FAIL [" + label + "]: no tokens");
					return;
				}
				switch (toks[0].kind) {
					case TString(v):
						if (v == expected) {
							passed++;
						} else {
							failed++;
							Console.log("FAIL [" + label + "]: expected string '" + expected + "', got '" + v + "'");
						}
					case TInt(_, _) | TFloat(_, _) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof:
						failed++;
						Console.log("FAIL [" + label + "]: expected TString, got " + tokenKindTag(toks[0].kind));
				}
			case Err(e):
				failed++;
				Console.log("FAIL [" + label + "]: unexpected lex error - " + e.message);
		}
	}

	static function assertNumToken(label:String, src:String, isFloat:Bool, expectedRaw:String, expectedSuffix:String):Void {
		switch (Lexer.tokenize(label, src)) {
			case Ok(toks):
				if (toks.length < 1) {
					failed++;
					Console.log("FAIL [" + label + "]: no tokens");
					return;
				}
				switch (toks[0].kind) {
					case TInt(raw, suf):
						if (!isFloat && raw == expectedRaw && suffixTag(suf) == expectedSuffix) {
							passed++;
						} else {
							failed++;
							Console.log("FAIL [" + label + "]: got TInt(" + raw + ", " + suffixTag(suf) + ")");
						}
					case TFloat(raw, suf):
						if (isFloat && raw == expectedRaw && suffixTag(suf) == expectedSuffix) {
							passed++;
						} else {
							failed++;
							Console.log("FAIL [" + label + "]: got TFloat(" + raw + ", " + suffixTag(suf) + ")");
						}
					case TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof:
						failed++;
						Console.log("FAIL [" + label + "]: expected numeric token, got " + tokenKindTag(toks[0].kind));
				}
			case Err(e):
				failed++;
				Console.log("FAIL [" + label + "]: unexpected lex error - " + e.message);
		}
	}

	static function assertTokenSpan(label:String, src:String, idx:Int, expectedTag:String, expectedLine:Int, expectedCol:Int, expectedStart:Int, expectedEnd:Int):Void {
		switch (Lexer.tokenize(label, src)) {
			case Ok(toks):
				if (idx < 0 || idx >= toks.length) {
					failed++;
					Console.log("FAIL [" + label + "]: token index out of range " + idx + " (len=" + toks.length + ")");
					return;
				}
				var tok = toks[idx];
				var tag = tokenKindTag(tok.kind);
				var sp = tok.span;
				var ok = tag == expectedTag && sp.line == expectedLine && sp.col == expectedCol && sp.start == expectedStart && sp.end == expectedEnd;
				if (ok) {
					passed++;
				} else {
					failed++;
					Console.log("FAIL [" + label + "]: got " + tag + " at " + sp.line + ":" + sp.col + " [" + sp.start + ".." + sp.end + "], expected " + expectedTag + " at " + expectedLine + ":" + expectedCol + " [" + expectedStart + ".." + expectedEnd + "]");
				}
			case Err(e):
				failed++;
				Console.log("FAIL [" + label + "]: unexpected lex error - " + e.message);
		}
	}

	static function sortStrings(arr:Array<String>):Void {
		var i = 1;
		while (i < arr.length) {
			var key = arr[i];
			var j = i - 1;
			while (j >= 0 && arr[j] > key) {
				arr[j + 1] = arr[j];
				j = j - 1;
			}
			arr[j + 1] = key;
			i = i + 1;
		}
	}

	static function endsWith(s:String, suffix:String):Bool {
		var sLen = s.length;
		var sufLen = suffix.length;
		if (sLen < sufLen) {
			return false;
		}
		return s.substring(sLen - sufLen, sLen) == suffix;
	}

	static function runUnitTests():Void {
		// Exact token & value checks
		assertOk("basic_fn", "pub fn add(a: Int, b: Int) -> Int = a + b", 14);
		assertNumToken("num_dec", "100d", false, "100", "SDecimal");
		assertNumToken("num_ms", "50ms", false, "50", "SMs");
		assertNumToken("num_sec", "5s", false, "5", "SSec");
		assertNumToken("num_tick", "1tick", false, "1", "STick");
		assertNumToken("num_ticks", "10ticks", false, "10", "STicks");
		assertNumToken("num_i64", "42i64", false, "42", "SI64");
		assertNumToken("num_u64", "42u64", false, "42", "SU64");
		assertNumToken("num_f32", "1.5f32", true, "1.5", "SF32");
		assertNumToken("num_f64", "2.0f64", true, "2.0", "SF64");
		assertNumToken("num_hex", "0xEDB88320", false, "0xEDB88320", "SNone");
		assertNumToken("num_bin", "0b1010_0101", false, "0b1010_0101", "SNone");
		assertNumToken("num_under", "1_000_000", false, "1_000_000", "SNone");

		// UTF-8 byte offsets and CRLF line/col tracking
		// `"你好"` is 1 + 3 + 3 + 1 = 8 UTF-8 bytes; trailing `x` starts at byte 9, col 6.
		assertTokenSpan("utf8_span_str", '"你好" x', 0, "TString", 1, 1, 0, 8);
		assertTokenSpan("utf8_span_ident", '"你好" x', 1, "TIdent", 1, 6, 9, 10);
		// CRLF does not increment col for \r; line 2 starts at byte 11 (`let a = 1` = 9 + `\r\n` = 2)
		assertTokenSpan("crlf_col_line2", "let a = 1\r\nlet b = 2", 4, "KLet", 2, 1, 11, 14);
		assertTokenSpan("crlf_col_ident2", "let a = 1\r\nlet b = 2", 5, "TIdent", 2, 5, 15, 16);

		// Raw strings, chars, nested interpolation, escaped quote in interpolation
		assertOk("raw_string", 'let r = r"raw \\n text"', 5);
		assertOk("char_literal", "let c = ';'", 5);
		switch (Lexer.tokenize("interp_nested_exact", '"{\\n%(indent(lines.join("\\n")))\\n}"')) {
			case Ok(toks):
				var sawStart = false;
				var sawInterpStart = false;
				var sawInterpEnd = false;
				var sawEnd = false;
				var ti = 0;
				while (ti < toks.length) {
					var tag = tokenKindTag(toks[ti].kind);
					if (tag == "TStringStart") sawStart = true;
					if (tag == "TInterpStart") sawInterpStart = true;
					if (tag == "TInterpEnd") sawInterpEnd = true;
					if (tag == "TStringEnd") sawEnd = true;
					ti++;
				}
				assertTrue(sawStart && sawInterpStart && sawInterpEnd && sawEnd, "interp_nested_exact delimiters");
			case Err(e):
				failed++;
				Console.log("FAIL [interp_nested_exact]: " + e.message);
		}
		assertOk("interp_escaped_quote", 'let s = "[%(rows.join(\\",\\"))]"', 10);

		// Valid escapes
		assertSingleStringValue("esc_hex_valid", '"\\x41"', "A");
		assertSingleStringValue("esc_u_brace_valid", '"\\u{42}"', "B");
		assertSingleStringValue("esc_u4_valid", '"\\u0043"', "C");

		// Delimiters, operators, comments
		assertOk("turbofish", "let v = MutArray::<Int>.new()", 9);
		assertOk("graph_ops", "A.out <-> B.in policy bounded(8)\nA.$fault -> Sup.$cancel", 12);
		assertOk("attrs", "@open @codec(kebab) @:valueType @on(ping)", 8);
		assertOk("nested_comment", "/* outer /* inner */ still outer */ let x = 1", 5);
		assertOk("operators", "a |> b ?? c <=> d >>> e << f ..= g .. h", 15);

		// Negative tests: escapes
		assertErr("invalid_escape_q", '"\\q"');
		assertErr("truncated_hex_escape", '"\\x1"');
		assertErr("surrogate_u_brace", '"\\u{D800}"');
		assertErr("surrogate_u4", '"\\uD800"');
		assertErr("unterminated_u_brace", '"\\u{41"');
		assertErr("empty_u_brace", '"\\u{}"');

		// Negative tests: numeric literals & suffixes
		assertErr("trailing_underscore_100", "let x = 100_");
		assertErr("trailing_underscore_1", "let x = 1_");
		assertErr("double_underscore", "let x = 1__0");
		assertErr("invalid_hex_digit", "let x = 0x1G");
		assertErr("invalid_bin_digit", "let x = 0b102");
		assertErr("contradictory_hex_ms", "let x = 0x10ms");
		assertErr("contradictory_float_i64", "let x = 1.5i64");
		assertErr("unknown_suffix_foo", "let x = 123foo");
		assertErr("dot_unit", "let x = 100.ms");

		// Negative tests: unterminated constructs
		assertErr("unterminated_string", 'let x = "abc');
		assertErr("unterminated_block_comment", "/* never closed");
	}

	static function testDirectory(dir:String):Void {
		if (!Fs.exists(dir) || !Fs.isDirectory(dir)) {
			Console.log("Directory not found: " + dir);
			failed++;
			return;
		}
		var entries:Array<String> = [];
		switch (Fs.readDir(dir)) {
			case Ok(list): entries = list;
			case Err(_):
				Console.log("Failed to read directory: " + dir);
				failed++;
				return;
		}
		sortStrings(entries);
		var totalTokens = 0;
		var fileCount = 0;
		var i = 0;
		while (i < entries.length) {
			var entry = entries[i];
			i = i + 1;
			if (!endsWith(entry, ".beep")) continue;
			fileCount++;
			var path = dir + "/" + entry;
			var content = "";
			var readOk = false;
			switch (Fs.readText(path)) {
				case Ok(text):
					content = text;
					readOk = true;
				case Err(_):
					failed++;
					Console.log("FAIL [READ " + entry + "]");
			}
			if (!readOk) continue;
			switch (Lexer.tokenize(entry, content)) {
				case Ok(toks):
					totalTokens += toks.length;
					passed++;
				case Err(e):
					failed++;
					Console.log("FAIL [" + entry + ":" + e.span.line + ":" + e.span.col + "]: " + e.message);
			}
		}
		Console.log("Scanned " + fileCount + " .beep files, total tokens = " + totalTokens);
	}

	static function runSuite(dirs:Array<String>):Void {
		passed = 0;
		failed = 0;
		runUnitTests();
		var i = 0;
		while (i < dirs.length) {
			testDirectory(dirs[i]);
			i = i + 1;
		}
		Console.log("LexerTest: " + passed + " passed, " + failed + " failed");
	}

	@:test("LexerTest")
	public static function testSuite():Void {
		runSuite([BeepTestPaths.resolveRepoPath("packages/beep/trywrites")]);
		Test.equals(0, failed, "LexerTest failures");
		Test.ok(passed > 0, "LexerTest ran checks");
	}

	public static function main():Void {
		runSuite(Process.args());
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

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
 * Self-contained Lexer test runner for Beep 1.0 (pure Boring).
 * Zero exceptions: uses explicit Result switches.
 */
class LexerTest {
	static var passed = 0;
	static var failed = 0;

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
		assertOk("basic_fn", "pub fn add(a: Int, b: Int) -> Int = a + b", 14);
		assertOk("numeric_suffixes", "let a = 100d\nlet b = 50ms\nlet c = 5s\nlet d = 1tick\nlet e = 10ticks\nlet f = 42i64\nlet g = 42u64\nlet h = 1.5f32\nlet i = 2.0f64\nlet x = 0xEDB88320\nlet y = 0b1010_0101\nlet z = 1_000_000", 40);
		assertOk("raw_string", 'let r = r"raw \\n text"', 5);
		assertOk("char_literal", "let c = ';'", 5);
		assertOk("interp_nested", 'let s = "{\\n%(indent(lines.join("\\n")))\\n}"', 12);
		assertOk("interp_escaped_quote", 'let s = "[%(rows.join(\\",\\"))]"', 10);
		assertOk("turbofish", "let v = MutArray::<Int>.new()", 9);
		assertOk("graph_ops", "A.out <-> B.in policy bounded(8)\nA.$fault -> Sup.$cancel", 12);
		assertOk("attrs", "@open @codec(kebab) @:valueType @on(ping)", 8);
		assertOk("nested_comment", "/* outer /* inner */ still outer */ let x = 1", 5);
		assertOk("operators", "a |> b ?? c <=> d >>> e << f ..= g .. h", 15);
		assertErr("trailing_underscore", "let x = 100_");
		assertErr("dot_unit", "let x = 100.ms");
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

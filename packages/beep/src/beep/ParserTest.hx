package beep;

import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast;
import beep.Lexer;
import beep.Parser;
import std.Test;
import beep.BeepTestPaths;

/**
 * Self-contained Parser test runner for Beep 1.0 (pure Boring).
 * Parses all .beep files in Process.args()[0], prints AST counts per file,
 * and exits non-zero if any file fails to lex or parse.
 */
typedef TopDeclCounts = {
	decls:Int,
	fns:Int,
	records:Int,
	enums:Int,
	islands:Int,
	graphs:Int
}

class ParserTest {
	static var passed = 0;
	static var failed = 0;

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

	static function countTopDecls(mod:ModuleDecl):TopDeclCounts {
		var fns = 0;
		var records = 0;
		var enums = 0;
		var islands = 0;
		var graphs = 0;
		var i = 0;
		while (i < mod.decls.length) {
			var d = mod.decls[i];
			switch (d) {
				case DFn(_): fns++;
				case DRecord(_): records++;
				case DEnum(_): enums++;
				case DIsland(_): islands++;
				case DGraph(_): graphs++;
				case DExtern(ex):
					switch (ex.inner) {
						case DFn(_): fns++;
						case DRecord(_): records++;
						case DEnum(_): enums++;
						case DIsland(_): islands++;
						case DGraph(_): graphs++;
						case DInterface(_):
						case DImpl(_):
						case DTypeAlias(_):
						case DConst(_):
						case DExtern(_):
						case DHostClass(_):
						case DHost(_):
						case DFrom(_):
						case DBudget(_):
						case DDomain(_):
						case DSlot(_):
						case DAdapter(_):
						case DPlugin(_):
						case DLoad(_):
						case DProject(_):
						case DLet(_):
					}
				case DInterface(_):
				case DImpl(_):
				case DTypeAlias(_):
				case DConst(_):
				case DHostClass(_):
				case DHost(_):
				case DFrom(_):
				case DBudget(_):
				case DDomain(_):
				case DSlot(_):
				case DAdapter(_):
				case DPlugin(_):
				case DLoad(_):
				case DProject(_):
				case DLet(_):
			}
			i = i + 1;
		}
		return {
			decls: mod.decls.length,
			fns: fns,
			records: records,
			enums: enums,
			islands: islands,
			graphs: graphs
		};
	}

	static function parseFile(dir:String, entry:String):Void {
		var path = dir + "/" + entry;
		var content = "";
		switch (Fs.readText(path)) {
			case Ok(text): content = text;
			case Err(_):
				failed++;
				Console.log("FAIL [READ " + entry + "]");
				return;
		}
		switch (Lexer.tokenize(entry, content)) {
			case Err(le):
				failed++;
				Console.log("FAIL [LEX " + entry + ":" + le.span.line + ":" + le.span.col + "]: " + le.message);
			case Ok(toks):
				switch (Parser.parse(toks, entry)) {
					case Err(pe):
						failed++;
						Console.log("FAIL [PARSE " + entry + ":" + pe.span.line + ":" + pe.span.col + "]: " + pe.message);
					case Ok(mod):
						passed++;
						var c = countTopDecls(mod);
						Console.log(
							"OK " + entry
							+ " | decls=" + c.decls
							+ " fns=" + c.fns
							+ " records=" + c.records
							+ " enums=" + c.enums
							+ " islands=" + c.islands
							+ " graphs=" + c.graphs
						);
				}
		}
	}

	static function runSuite(dir:String):Void {
		passed = 0;
		failed = 0;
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
		var i = 0;
		while (i < entries.length) {
			var entry = entries[i];
			if (endsWith(entry, ".beep")) {
				parseFile(dir, entry);
			}
			i = i + 1;
		}
		Console.log("ParserTest: " + passed + " passed, " + failed + " failed");
	}

	@:test("ParserTest")
	public static function testSuite():Void {
		runSuite(BeepTestPaths.resolveRepoPath("packages/beep/trywrites"));
		Test.equals(0, failed, "ParserTest failures");
		Test.ok(passed > 0, "ParserTest ran checks");
	}

	public static function main():Void {
		var args = Process.args();
		if (args.length == 0) {
			Console.log("Usage: ParserTest <dir-of-.beep-files>");
			Process.exit(1);
			return;
		}
		var dir = args[0];
		if (!Fs.exists(dir) || !Fs.isDirectory(dir)) {
			Console.log("Directory not found: " + dir);
			Process.exit(1);
			return;
		}
		var entries:Array<String> = [];
		switch (Fs.readDir(dir)) {
			case Ok(list): entries = list;
			case Err(_):
				Console.log("Failed to read directory: " + dir);
				Process.exit(1);
				return;
		}
		sortStrings(entries);
		var i = 0;
		while (i < entries.length) {
			var entry = entries[i];
			if (endsWith(entry, ".beep")) {
				parseFile(dir, entry);
			}
			i = i + 1;
		}
		Console.log("ParserTest: " + passed + " passed, " + failed + " failed");
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

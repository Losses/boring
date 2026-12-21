package beep;

import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.BbcReader;
import beep.BbcWriter;
import beep.Lexer;
import beep.Parser;

/**
 * CLI driver for Beep 1.0 verification (pure Boring):
 * Lexer.tokenize -> Parser.parse -> BbcWriter.emit (with & without SMAP) -> BbcReader.read round-trip.
 */
class Main {
	public static function main():Void {
		var args = Process.args();
		if (args.length == 0) {
			Console.log("Usage: beep <file-or-dir> [...]");
			Process.exit(2);
			return;
		}

		var files:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			collectBeepFiles(args[i], files);
			i = i + 1;
		}
		sortStrings(files);

		if (files.length == 0) {
			Console.log("FAIL: no .beep files found");
			Process.exit(1);
			return;
		}

		var passed = 0;
		var failed = 0;
		i = 0;
		while (i < files.length) {
			var path = files[i];
			if (processFile(path)) {
				passed = passed + 1;
			} else {
				failed = failed + 1;
			}
			i = i + 1;
		}

		Console.log("SUMMARY: " + passed + " passed, " + failed + " failed, " + files.length + " total");
		if (failed > 0) {
			Process.exit(1);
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

	static function collectBeepFiles(target:String, out:Array<String>):Void {
		if (!Fs.exists(target)) {
			Console.log("FAIL " + target + ": path does not exist");
			return;
		}
		if (Fs.isDirectory(target)) {
			var entries:Array<String> = [];
			switch (Fs.readDir(target)) {
				case Ok(list): entries = list;
				case Err(_):
					Console.log("FAIL " + target + ": failed to read directory");
					return;
			}
			var i = 0;
			while (i < entries.length) {
				var sep = endsWith(target, "/") ? "" : "/";
				collectBeepFiles(target + sep + entries[i], out);
				i = i + 1;
			}
		} else if (endsWith(target, ".beep")) {
			out.push(target);
		}
	}

	static function processFile(path:String):Bool {
		var src = "";
		switch (Fs.readText(path)) {
			case Ok(text): src = text;
			case Err(_):
				Console.log("FAIL " + path + ": failed to read file");
				return false;
		}
		var lexRes = Lexer.tokenize(path, src);
		var tokens:Null<Array<beep.Lexer.Token>> = null;
		var lexErr:Null<beep.Ast.LexError> = null;
		switch (lexRes) {
			case Ok(t): tokens = t;
			case Err(e): lexErr = e;
		}
		if (lexErr != null) {
			Console.log("FAIL " + path + ": lex error at " + lexErr.span.line + ":" + lexErr.span.col + ": " + lexErr.message);
			return false;
		}
		if (tokens == null) return false;

		var parseRes = Parser.parse(tokens, path);
		var mod:Null<ModuleDecl> = null;
		var parseErr:Null<beep.Ast.ParseError> = null;
		switch (parseRes) {
			case Ok(m): mod = m;
			case Err(e): parseErr = e;
		}
		if (parseErr != null) {
			Console.log("FAIL " + path + ": parse error at " + parseErr.span.line + ":" + parseErr.span.col + ": " + parseErr.message);
			return false;
		}
		if (mod == null) return false;

		// Emit with SMAP and stripped without SMAP
		var withSmap = BbcWriter.emitDefault(mod, true);
		var stripped = BbcWriter.emitDefault(mod, false);

		// Verify SMAP stripping invariant
		if (withSmap.signatureHash != stripped.signatureHash) {
			Console.log("FAIL " + path + ": signatureHash changed when SMAP stripped");
			return false;
		}
		if (withSmap.bodyHash != stripped.bodyHash) {
			Console.log("FAIL " + path + ": bodyHash changed when SMAP stripped");
			return false;
		}

		// Round-trip validation with BbcReader
		var readWithRes = BbcReader.read(withSmap.bytes);
		var modWith:Null<beep.BbcReader.BbcModule> = null;
		var readWithErr:Null<beep.BbcReader.BbcError> = null;
		switch (readWithRes) {
			case Ok(m): modWith = m;
			case Err(e): readWithErr = e;
		}
		if (readWithErr != null) {
			Console.log("FAIL " + path + ": BbcReader(withSmap) error [" + readWithErr.code + "] at " + readWithErr.offset + ": " + readWithErr.message);
			return false;
		}
		if (modWith == null) return false;

		var readStrippedRes = BbcReader.read(stripped.bytes);
		var modStripped:Null<beep.BbcReader.BbcModule> = null;
		var readStrippedErr:Null<beep.BbcReader.BbcError> = null;
		switch (readStrippedRes) {
			case Ok(m): modStripped = m;
			case Err(e): readStrippedErr = e;
		}
		if (readStrippedErr != null) {
			Console.log("FAIL " + path + ": BbcReader(stripped) error [" + readStrippedErr.code + "] at " + readStrippedErr.offset + ": " + readStrippedErr.message);
			return false;
		}
		if (modStripped == null) return false;

		if (modWith.signatureHash != modStripped.signatureHash || modWith.bodyHash != modStripped.bodyHash) {
			Console.log("FAIL " + path + ": round-trip hash mismatch between SMAP and stripped");
			return false;
		}

		var sig8 = modWith.signatureHash.substr(0, 8);
		var body8 = modWith.bodyHash.substr(0, 8);
		Console.log("PASS " + path + ": decls=" + modWith.decls.length + " fns=" + modWith.functions.length + " bytes=" + withSmap.bytes.length + " sig=" + sig8 + " body=" + body8);
		return true;
	}
}

package typer;

import std.Console;
import std.Fs;
import std.HashMap;
import std.Process;
import typer.Lexer;
import typer.Parser;
import typer.Preprocessor;
import typer.Source.DiagSeverity;
import typer.Source.Diagnostic;
import typer.Source.Diagnostics;
import typer.Source.LineIndex;

class ParseCheckMain {
	public static function main():Void {
		var args = Process.args();
		var roots:Array<String> = if (args.length > 0) {
			args;
		} else {
			[
				"/home/losses/Development/tq-workspace/boring/samples",
				"/home/losses/Development/tq-workspace/tiqian/engine-haxe/src",
				"/home/losses/Development/tq-workspace/tiqian/platforms/web/shared/src",
				"/home/losses/Development/tq-workspace/boring/packages/typer/src"
			];
		};

		var files:Array<String> = [];
		var r = 0;
		while (r < roots.length) {
			var root = roots[r];
			if (Fs.exists(root)) {
				collectHxFiles(root, files);
			}
			r = r + 1;
		}

		var defines = new HashMap<String, String>();
		defines.set("js", "1");
		defines.set("haxe_ver", "4.307");
		defines.set("haxe4", "1");
		defines.set("haxe3", "1");
		defines.set("utf16", "1");

		var totalFiles = files.length;
		var okFiles = 0;
		var errFiles = 0;
		var totalDecls = 0;
		var totalErrors = 0;
		var maxShow = 200;
		var shown = 0;

		var i = 0;
		while (i < totalFiles) {
			var path = files[i];
			var src = "";
			switch (Fs.readText(path)) {
				case Ok(text): src = text;
				case Err(err):
					Console.log("READ_ERROR: " + path + ": " + Std.string(err));
					errFiles = errFiles + 1;
					i = i + 1;
					continue;
			}
			var lineIndex = new LineIndex(i, path, src);
			var diags:Array<Diagnostic> = [];
			var pre = Preprocessor.process(src, defines, lineIndex, diags);
			var tokens = Lexer.tokenize(pre, lineIndex, diags);
			var ast = Parser.parseFile(tokens, lineIndex, diags);
			totalDecls = totalDecls + ast.decls.length;

			var fileErrs = 0;
			var d = 0;
			while (d < diags.length) {
				var diag = diags[d];
				switch (diag.severity) {
					case DSError:
						fileErrs = fileErrs + 1;
						totalErrors = totalErrors + 1;
						if (shown < maxShow) {
							Console.log(Diagnostics.format(diag, path));
							shown = shown + 1;
						}
					case DSWarning:
					case DSNote:
				}
				d = d + 1;
			}
			if (fileErrs == 0) {
				okFiles = okFiles + 1;
			} else {
				errFiles = errFiles + 1;
			}
			i = i + 1;
		}

		Console.log(
			"PARSE_CHECK: files=" + totalFiles
			+ " ok=" + okFiles
			+ " failed=" + errFiles
			+ " errors=" + totalErrors
			+ " decls=" + totalDecls
		);
		if (totalErrors > 0) {
			Process.exit(1);
		}
	}

	static function collectHxFiles(dir:String, out:Array<String>):Void {
		var entries:Array<String> = [];
		switch (Fs.readDir(dir)) {
			case Ok(list): entries = list;
			case Err(_): return;
		}
		var i = 0;
		while (i < entries.length) {
			var name = entries[i];
			var full = dir + "/" + name;
			if (Fs.isDirectory(full)) {
				collectHxFiles(full, out);
			} else if (endsWith(name, ".hx")) {
				out.push(full);
			}
			i = i + 1;
		}
	}

	static function endsWith(s:String, suffix:String):Bool {
		var slen = s.length;
		var suflen = suffix.length;
		if (slen < suflen) {
			return false;
		}
		return s.substring(slen - suflen, slen) == suffix;
	}
}

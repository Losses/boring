package typer;

import bir.BirCodec;
import std.Console;
import std.Fs;
import std.HashMap;
import std.Path;
import std.Process;
import std.Result;
import typer.Ast.FileAst;
import typer.BirEmitter;
import typer.BirVerify;
import typer.CanonDump;
import typer.Lexer;
import typer.LowerToBir;
import typer.ModuleLoader;
import typer.Parser;
import typer.Preprocessor;
import typer.Source.DiagSeverity;
import typer.Source.Diagnostic;
import typer.Source.Diagnostics;
import typer.Source.LineIndex;
import typer.Typer;
import typer.Validator;

/**
 * Full CLI entry point for boring-typer.
 * Supports discovery across --cp / --include-dir, package/exclude filters,
 * preprocessor defines (-D), 3-pass typing, V01-V20 validation (--check-v-rules),
 * canonical oracle JSONL dumping (--dump-jsonl), and BBIR v1 emission/verification
 * (--emit-bir / --verify-bir).
 */
class Main {
	public static function main():Void {
		var args = Process.args();
		if (args.length == 0) {
			Console.log("usage: boring-typer --cp <dir> [--include-dir <dir>] [--packages <p1,p2>] [--dump-packages <p1,p2>] [--exclude <substr>] [-D k[=v]] [--dump-jsonl <out>] [--emit-bir <dir>] [--verify-bir] [--check-v-rules] [--stats]");
			return;
		}

		var classPaths:Array<String> = [];
		var includeDirs:Array<String> = [];
		var packagePrefixes:Array<String> = [];
		var dumpPackages:Array<String> = [];
		var excludes:Array<String> = [];
		var defines = new HashMap<String, String>();
		defines.set("haxe_ver", "4.307");
		defines.set("haxe4", "1");
		defines.set("haxe3", "1");
		defines.set("utf16", "1");

		var dumpJsonlPath:Null<String> = null;
		var emitBirDir:Null<String> = null;
		var emitBirJsonlPath:Null<String> = null;
		var verifyBir = false;
		var checkVRules = false;
		var showStats = false;

		var i = 0;
		while (i < args.length) {
			var a = args[i];
			if (a == "--cp" && i + 1 < args.length) {
				i = i + 1;
				classPaths.push(args[i]);
			} else if (a == "--include-dir" && i + 1 < args.length) {
				i = i + 1;
				includeDirs.push(args[i]);
			} else if (a == "--packages" && i + 1 < args.length) {
				i = i + 1;
				var parts = args[i].split(",");
				var p = 0;
				while (p < parts.length) {
					var trimmed = StringTools.trim(parts[p]);
					if (trimmed.length > 0) {
						packagePrefixes.push(trimmed);
					}
					p = p + 1;
				}
			} else if (a == "--dump-packages" && i + 1 < args.length) {
				i = i + 1;
				var dumpParts = args[i].split(",");
				var dp = 0;
				while (dp < dumpParts.length) {
					var dumpTrimmed = StringTools.trim(dumpParts[dp]);
					if (dumpTrimmed.length > 0) {
						dumpPackages.push(dumpTrimmed);
					}
					dp = dp + 1;
				}
			} else if (a == "--exclude" && i + 1 < args.length) {
				i = i + 1;
				excludes.push(args[i]);
			} else if (a == "-D" && i + 1 < args.length) {
				i = i + 1;
				var kv = args[i];
				var eqIdx = kv.indexOf("=");
				if (eqIdx >= 0) {
					defines.set(kv.substr(0, eqIdx), kv.substr(eqIdx + 1));
				} else {
					defines.set(kv, "1");
				}
			} else if (a == "--dump-jsonl" && i + 1 < args.length) {
				i = i + 1;
				dumpJsonlPath = args[i];
			} else if (a == "--emit-bir" && i + 1 < args.length) {
				i = i + 1;
				emitBirDir = args[i];
			} else if (a == "--emit-bir-jsonl" && i + 1 < args.length) {
				i = i + 1;
				emitBirJsonlPath = args[i];
			} else if (a == "--verify-bir") {
				verifyBir = true;
			} else if (a == "--check-v-rules") {
				checkVRules = true;
			} else if (a == "--stats") {
				showStats = true;
			}
			i = i + 1;
		}

		// Collect classpaths
		var allRoots:Array<String> = [];
		var ri = 0;
		while (ri < classPaths.length) {
			allRoots.push(classPaths[ri]);
			ri = ri + 1;
		}
		var ii = 0;
		while (ii < includeDirs.length) {
			allRoots.push(includeDirs[ii]);
			ii = ii + 1;
		}

		var loader = new ModuleLoader(allRoots);
		loader.discoverAll(packagePrefixes);
		var entries = loader.listModules();

		var asts:Array<FileAst> = [];
		var filePathsByIdx = new HashMap<Int, String>();
		var diags:Array<Diagnostic> = [];
		var skipped = 0;

		var ei = 0;
		while (ei < entries.length) {
			var entry = entries[ei];
			if (isExcluded(entry.modulePath, entry.filePath, excludes)) {
				skipped = skipped + 1;
				ei = ei + 1;
				continue;
			}
			var srcRes = loader.readSourceByFile(entry.filePath);
			switch (srcRes) {
				case Ok(src):
					var lineIndex = new LineIndex(entry.fileIdx, entry.filePath, src);
					filePathsByIdx.set(entry.fileIdx, entry.filePath);
					var pre = Preprocessor.process(src, defines, lineIndex, diags);
					var tokens = Lexer.tokenize(pre, lineIndex, diags);
					var ast = Parser.parseFile(tokens, lineIndex, diags);
					asts.push(ast);
				case Err(msg):
					Console.log("error: " + msg);
			}
			ei = ei + 1;
		}

		var vRuleCount = 0;
		if (checkVRules) {
			vRuleCount = vRuleCount + Validator.checkUntypedAst(asts, diags);
		}

		var program = Typer.typeProgram(asts, diags);

		if (checkVRules) {
			vRuleCount = vRuleCount + Validator.validateTyped(program, diags);
		}

		var effectiveDumpPackages = dumpPackages.length > 0 ? dumpPackages : packagePrefixes;

		if (dumpJsonlPath != null) {
			var dir = Path.dirname(dumpJsonlPath);
			if (dir.length > 0 && !Fs.exists(dir)) {
				Fs.makeDirs(dir);
			}
			var jsonl = CanonDump.dumpProgram(program, effectiveDumpPackages);
			Fs.writeText(dumpJsonlPath, jsonl);
			Console.log("DUMP_JSONL: wrote " + dumpJsonlPath);
		}

		var birJsonlFailed = false;
		if (emitBirJsonlPath != null) {
			var ir = LowerToBir.lower(program);
			switch (bir.BirVerify.verifyProgram(ir)) {
				case Err(errMsg):
					birJsonlFailed = true;
					Console.log("BIR_JSONL_VERIFY_FAIL: " + errMsg);
				case Ok(summary):
					var birDir = Path.dirname(emitBirJsonlPath);
					if (birDir.length > 0 && !Fs.exists(birDir)) {
						Fs.makeDirs(birDir);
					}
					var birJsonl = BirCodec.encodeProgram(ir);
					Fs.writeText(emitBirJsonlPath, birJsonl);
					Console.log(
						"BIR_JSONL: wrote " + emitBirJsonlPath
						+ " modules=" + summary.moduleCount
						+ " decls=" + summary.declCount
						+ " fields=" + summary.fieldCount
						+ " typeIds=" + summary.uniqueTypeIdCount
					);
			}
		}

		var birEmitted = 0;
		var birVerified = 0;
		var birFailed = 0;
		if (emitBirDir != null) {
			if (!Fs.exists(emitBirDir)) {
				Fs.makeDirs(emitBirDir);
			}
			var mi = 0;
			while (mi < program.modules.length) {
				var mod = program.modules[mi];
				if (!matchesPackagePrefix(mod.name, effectiveDumpPackages)) {
					mi = mi + 1;
					continue;
				}
				var res = BirEmitter.emitModule(mod, {includeSmap: true, untrustedPlugin: false});
				var outPath = Path.join(emitBirDir, StringTools.replace(mod.name, ".", "_") + ".bir");
				Fs.writeText(outPath, bytesToHex(res.bytes));
				birEmitted = birEmitted + 1;
				if (verifyBir) {
					var vRes = BirVerify.verify(res.bytes);
					switch (vRes) {
						case Ok(_):
							birVerified = birVerified + 1;
						case Err(errMsg):
							birFailed = birFailed + 1;
							Console.log("BIR_VERIFY_FAIL: " + mod.name + ": " + errMsg);
					}
				}
				mi = mi + 1;
			}
			Console.log("BIR: emitted=" + birEmitted + " verified=" + birVerified + " failed=" + birFailed);
		}

		if (showStats) {
			var errCount = 0;
			var warnCount = 0;
			var totalTypes = 0;
			var di = 0;
			while (di < diags.length) {
				switch (diags[di].severity) {
					case DSError: errCount = errCount + 1;
					case DSWarning: warnCount = warnCount + 1;
					case DSNote:
				}
				di = di + 1;
			}
			var mi2 = 0;
			while (mi2 < program.modules.length) {
				totalTypes = totalTypes + program.modules[mi2].types.length;
				mi2 = mi2 + 1;
			}
			Console.log(
				"STATS: modules=" + program.modules.length
				+ " skipped=" + skipped
				+ " types=" + totalTypes
				+ " errors=" + errCount
				+ " warnings=" + warnCount
				+ " vRules=" + vRuleCount
			);
		}

		if (birFailed > 0 || birJsonlFailed) {
			Process.exit(1);
		}
	}

	static function isExcluded(modPath:String, filePath:String, excludes:Array<String>):Bool {
		var i = 0;
		while (i < excludes.length) {
			var ex = excludes[i];
			if (ex.length > 0 && (modPath.indexOf(ex) >= 0 || filePath.indexOf(ex) >= 0)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function matchesPackagePrefix(modName:String, prefixes:Array<String>):Bool {
		if (prefixes.length == 0) {
			return true;
		}
		var i = 0;
		while (i < prefixes.length) {
			var p = prefixes[i];
			if (p.length > 0 && (modName == p || StringTools.startsWith(modName, p + "."))) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function bytesToHex(bytes:haxe.io.Bytes):String {
		var hex = "0123456789abcdef";
		var buf = new std.StringBuf();
		var i = 0;
		var len = bytes.length;
		while (i < len) {
			var b = bytes.get(i) & 0xFF;
			var hi = hex.charCodeAt((b >>> 4) & 0xF);
			var lo = hex.charCodeAt(b & 0xF);
			if (hi != null) buf.addChar(hi);
			if (lo != null) buf.addChar(lo);
			i = i + 1;
		}
		return buf.toString();
	}
}

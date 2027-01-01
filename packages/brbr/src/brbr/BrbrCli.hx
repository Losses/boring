package brbr;

import bir.BirCodec;
import bir.BirVerify;
import brbr.host.HostIo;
import brbr.passes.CommonPasses;
import brbr.pipeline.CompileContext;
import brbr.pipeline.CompileContext.DefineEntry;
import brbr.pipeline.Pipeline;
import brbr.pipeline.Pipeline.TargetBackend;
import brbr.policy.FloatPrecision;
import brbr.targets.dart.DartCompiler;
import brbr.targets.kotlin.KotlinCompiler;
import brbr.targets.rust.RustCompiler;
import brbr.targets.swift.SwiftCompiler;
import brbr.targets.ts.TsCompiler;

/**
 * Standalone Stage-0 / self-hostable CLI for the brbr compiler.
 *
 * Usage:
 *   brbr --bir <input.bir.jsonl> [--link-bir <lib.bir.jsonl>] --target <ts|dart|kotlin|swift|rust> --out-dir <dir> [-D key=val] [--source-root <dir>]
 */
class BrbrCli {
	public static function main():Void {
		var code = run(HostIo.args());
		if (code != 0) {
			#if sys
			Sys.exit(code);
			#elseif js
			js.Syntax.code("if (typeof process !== 'undefined' && typeof process.exit === 'function') process.exit({0})", code);
			#else
			HostIo.printLine("error: brbr exited with code " + Std.string(code));
			#end
		}
	}

	public static function run(args:Array<String>):Int {
		if (args.length == 0) {
			HostIo.printLine("usage: brbr --bir <input.bir.jsonl> [--link-bir <lib.bir.jsonl>] --target <ts|dart|kotlin|swift|rust> --out-dir <dir> [-D key[=val]] [--source-root <dir>]");
			return 1;
		}

		var birPath:Null<String> = null;
		var linkBirPaths:Array<String> = [];
		var targetName:String = "ts";
		var outDir:Null<String> = null;
		var sourceRoots:Array<String> = [];
		var defines:Array<DefineEntry> = [];
		var emitConsumersPath:Null<String> = null;

		var i = 0;
		while (i < args.length) {
			var a = args[i];
			if (a == "--bir" && i + 1 < args.length) {
				i = i + 1;
				birPath = args[i];
			} else if ((a == "--link-bir" || a == "--beep-vm-bir") && i + 1 < args.length) {
				i = i + 1;
				linkBirPaths.push(args[i]);
			} else if (a == "--target" && i + 1 < args.length) {
				i = i + 1;
				targetName = args[i];
			} else if (a == "--out-dir" && i + 1 < args.length) {
				i = i + 1;
				outDir = args[i];
			} else if (a == "--emit-consumers" && i + 1 < args.length) {
				i = i + 1;
				emitConsumersPath = args[i];
			} else if (a == "--source-root" && i + 1 < args.length) {
				i = i + 1;
				sourceRoots.push(args[i]);
			} else if (a == "-D" && i + 1 < args.length) {
				i = i + 1;
				var kv = args[i];
				var eq = kv.indexOf("=");
				if (eq >= 0) {
					defines.push({key: kv.substr(0, eq), value: kv.substr(eq + 1)});
				} else {
					defines.push({key: kv, value: "1"});
				}
			} else if (a == "--help" || a == "-h") {
				HostIo.printLine("usage: brbr --bir <input.bir.jsonl> [--link-bir <lib.bir.jsonl>] --target <ts|dart|kotlin|swift|rust> --out-dir <dir> [-D key[=val]] [--source-root <dir>]");
				return 0;
			} else {
				HostIo.printLine("unknown argument: " + a);
				return 1;
			}
			i = i + 1;
		}

		if (emitConsumersPath != null && emitConsumersPath != "") {
			var rows = CommonPasses.consumerRows();
			var json = haxe.Json.stringify({modules: rows}, null, "  ") + "\n";
			var parent = HostIo.parentDir(emitConsumersPath);
			if (parent != "" && !HostIo.exists(parent)) {
				switch (HostIo.createDirRecursive(parent)) {
					case Err(msg):
						HostIo.printLine("error: " + msg);
						return 1;
					case Ok(_):
				}
			}
			switch (HostIo.writeFile(emitConsumersPath, json)) {
				case Err(msg):
					HostIo.printLine("error: " + msg);
					return 1;
				case Ok(_):
					HostIo.printLine("brbr: wrote consumers " + emitConsumersPath + " modules=" + Std.string(rows.length));
					return 0;
			}
		}

		if (birPath == null || birPath == "") {
			HostIo.printLine("error: missing required --bir <input.bir.jsonl>");
			return 1;
		}
		if (outDir == null || outDir == "") {
			HostIo.printLine("error: missing required --out-dir <dir>");
			return 1;
		}
		var backend:Null<TargetBackend> = switch (targetName) {
			case "ts": TsCompiler.backend();
			case "dart": DartCompiler.backend();
			case "kotlin": KotlinCompiler.backend();
			case "swift": SwiftCompiler.backend();
			case "rust": RustCompiler.backend();
			case _: null;
		};
		if (backend == null) {
			HostIo.printLine("error: unsupported target '" + targetName + "' (supported: ts, dart, kotlin, swift, rust)");
			return 1;
		}

		var decoder = BirCodec.newProgramDecoder();
		switch (HostIo.forEachLine(birPath, function(line:String) {
			return decoder.feedLine(line);
		})) {
			case Err(msg):
				HostIo.printLine("error: " + msg);
				return 1;
			case Ok(_):
		}

		var program = switch (decoder.finish()) {
			case Err(msg):
				HostIo.printLine("error: failed to decode BIR JSONL: " + msg);
				return 1;
			case Ok(p):
				p;
		};

		switch (BirVerify.verifyProgram(program)) {
			case Err(msg):
				HostIo.printLine("error: BIR verification failed: " + msg);
				return 1;
			case Ok(_):
		}

		var li = 0;
		while (li < linkBirPaths.length) {
			switch (BeepVmAutoLink.maybeLink(program, linkBirPaths[li])) {
				case Err(msg):
					HostIo.printLine("error: " + msg);
					return 1;
				case Ok(linked):
					program = linked.program;
			}
			li = li + 1;
		}
		if (linkBirPaths.length > 0 || hasBeepVmModule(program)) {
			BeepSessionAdapters.rewriteCalls(program);
		}

		var ctx = new CompileContext(
			CompileContext.forTarget(targetName, outDir, sourceRoots),
			defines
		);

		if (!FloatPrecision.checkTarget(ctx)) {
			var di0 = 0;
			while (di0 < ctx.diagnostics.length) {
				var d0 = ctx.diagnostics[di0];
				var prefix0 = switch (d0.level) {
					case DLWarning: "warning: ";
					case DLError: "error: ";
					case DLFatal: "fatal: ";
				};
				HostIo.printLine(prefix0 + d0.message);
				di0 = di0 + 1;
			}
			return 1;
		}

		var result = Pipeline.run(
			program,
			ctx,
			CommonPasses.orderedPasses(),
			backend,
			true
		);

		var di = 0;
		while (di < ctx.diagnostics.length) {
			var d = ctx.diagnostics[di];
			var prefix = switch (d.level) {
				case DLWarning: "warning: ";
				case DLError: "error: ";
				case DLFatal: "fatal: ";
			};
			HostIo.printLine(prefix + d.message);
			di = di + 1;
		}

		if (!result.ok) {
			HostIo.printLine("error: " + result.failureReason);
			return 1;
		}

		var tracePath = ctx.definedValue("shared-module-trace");
		if (tracePath != null && tracePath != "" && tracePath != "1") {
			var traceTarget = ctx.definedValue("shared-module-trace-target");
			if (traceTarget == null || traceTarget == "") {
				traceTarget = targetName;
			}
			var caller = traceTarget + "compiler.Pipeline";
			var lines:Array<String> = [];
			var pi = 0;
			while (pi < result.executedPasses.length) {
				lines.push(result.executedPasses[pi] + "\t" + caller);
				pi = pi + 1;
			}
			var traceParent = HostIo.parentDir(tracePath);
			if (traceParent != "" && !HostIo.exists(traceParent)) {
				switch (HostIo.createDirRecursive(traceParent)) {
					case Err(msg):
						HostIo.printLine("error: failed to create trace directory: " + msg);
						return 1;
					case Ok(_):
				}
			}
			switch (HostIo.writeFile(tracePath, lines.join("\n") + "\n")) {
				case Err(msg):
					HostIo.printLine("error: failed to write trace: " + msg);
					return 1;
				case Ok(_):
			}
		}

		HostIo.printLine(
			"brbr: ok target=" + targetName
			+ " emitted=" + Std.string(result.emittedCount)
			+ " flushed=" + Std.string(result.flushedCount)
			+ " warnings=" + Std.string(result.warningCount)
		);
		return 0;
	}

	static function hasBeepVmModule(program:bir.IrModule.IrProgram):Bool {
		if (program == null || program.modules == null) {
			return false;
		}
		for (mod in program.modules) {
			if (mod != null && (mod.name == "beep.BeepVm" || StringTools.endsWith(mod.name, ".BeepVm") || mod.name == "BeepVm")) {
				return true;
			}
		}
		return false;
	}
}

package driver;

import driver.Host.HostResult;

/** GP-ABLATE: two-arm compile-time ablation probe (WBS 0.3).

    Runs through the `brbr` pipeline (`boring-typer` + `brbr`).
    Arm A (normal) runs `boring-typer` and `brbr` for the selected bundle
    (plus optional `--compile` shell command) and must succeed (rc=0).
    Arm B (ablated) runs the same with `-D <target>_coerce_ablate=<Role>`
    passed to `brbr` and must fail (rc!=0). The two rc values must differ,
    and when `--expect` names a fragment the ablated arm's output must
    contain it. **/
class GpAblate {
    public static function run(p:Project, args:Array<String>):Int {
        final project = p;
        // The empty string is the "absent" sentinel: keeping the local
        // non-null avoids the nullable-local lowering the transpiled
        // targets render inconsistently.
        var bundleId:String = "";
        var define:Null<String> = null;
        var compile:String = "";
        var expect:String = "";

        var i = 0;
        while (i < args.length) {
            final a = args[i];
            if (StringTools.startsWith(a, "--define=")) { define = a.substr("--define=".length); i++; }
            else if (a == "--define") { if (i + 1 >= args.length) fail("--define needs a value"); define = args[i + 1]; i += 2; }
            else if (StringTools.startsWith(a, "--bundle=")) { bundleId = a.substr("--bundle=".length); i++; }
            else if (a == "--bundle") { if (i + 1 >= args.length) fail("--bundle needs a value"); bundleId = args[i + 1]; i += 2; }
            else if (StringTools.startsWith(a, "--compile=")) { compile = a.substr("--compile=".length); i++; }
            else if (a == "--compile") { if (i + 1 >= args.length) fail("--compile needs a value"); compile = args[i + 1]; i += 2; }
            else if (StringTools.startsWith(a, "--expect=")) { expect = a.substr("--expect=".length); i++; }
            else if (a == "--expect") { if (i + 1 >= args.length) fail("--expect needs a value"); expect = args[i + 1]; i += 2; }
            else {
                if (bundleId != "") fail("too many positional args; gp-ablate takes <bundle-id> [--define <switch>] [--compile <shell>] [--expect <fragment>]");
                bundleId = a;
                i++;
            }
        }

        if (bundleId == "") fail("gp-ablate needs a bundle id (positional or --bundle <id>)");
        if (define == null) fail("gp-ablate needs --define <target>_coerce_ablate=<Role>");

        final bundle = findBundle(project, bundleId);
        if (bundle == null) fail('unknown bundle "$bundleId"; gp-ablate runs against a bundle in boring.json via the brbr pipeline');
        if (!Plan.isBrbrTarget(bundle.target)) fail('bundle "${bundle.id}" uses target "${bundle.target}", which is not a brbr target');

        final typerTool = Main.resolveBrbrInvocation("BORING_TYPER_BIN", "boring-typer", true);
        final brbrTool = Main.resolveBrbrInvocation("BORING_BRBR_BIN", "brbr", false);

        final ablateRoot = Host.resolve(project.root, "out/.gp-cache/ablate/" + bundle.id);
        final armADir = Host.join(ablateRoot, "normal");
        final armBDir = Host.join(ablateRoot, "ablated");
        final armAGen = Host.join(armADir, "gen");
        final armBGen = Host.join(armBDir, "gen");
        Host.makeDirs(armAGen);
        Host.makeDirs(armBGen);

        final armABir = Host.join(armADir, bundle.id + ".bir.jsonl");
        final armBBir = Host.join(armBDir, bundle.id + ".bir.jsonl");

        final armATyperArgs = typerTool.prefixArgs.concat(Plan.brbrTyperArgs(project, bundle, armABir, null, armAGen));
        final armABrbrArgs = brbrTool.prefixArgs.concat(Plan.brbrEmitArgs(project, bundle, armABir, armAGen, false, null, []));
        final armBTyperArgs = typerTool.prefixArgs.concat(Plan.brbrTyperArgs(project, bundle, armBBir, null, armBGen));
        final armBBrbrArgs = brbrTool.prefixArgs.concat(Plan.brbrEmitArgs(project, bundle, armBBir, armBGen, false, null, [define]));

        final armA = buildBrbrArm(typerTool.command, armATyperArgs, brbrTool.command, armABrbrArgs, compile);
        final armB = buildBrbrArm(typerTool.command, armBTyperArgs, brbrTool.command, armBBrbrArgs, compile);

        // Null<String> must compare against null before the concat: Dart
        // string concat demands a non-null String and Std.string rejects
        // a Null operand outright.
        Host.outputLine("GP-ABLATE  bundle=" + bundle.id + "  target=" + bundle.target + "  define=" + (define == null ? "null" : define));
        Host.outputLine("           compile=[" + compile + "]");
        Host.outputLine("  arm A (normal):  " + armA);
        Host.outputLine("  arm B (ablated): " + armB);

        final ra = runShell(project, armA);
        final rb = runShell(project, armB);

        final fragmentOk = expect == "" || rb.output.indexOf(expect) >= 0;
        final pass = ra.code == 0 && rb.code != 0 && fragmentOk;

        writeStatus(project, bundle.id, define, armA, armB, ra, rb, expect, pass);

        Host.outputLine("  arm A rc=" + ra.code + "  arm B rc=" + rb.code);
        if (pass) {
            Host.outputLine("GP-ABLATE: pass (rc differ; ablated arm fails"
                + (expect != "" ? " with expected fragment" : "") + ")");
        } else {
            Host.outputLine("GP-ABLATE: fail");
            if (ra.code != 0) Host.outputLine("  arm A unexpectedly failed rc=" + ra.code);
            if (rb.code == 0) Host.outputLine("  arm B unexpectedly succeeded (rc=0)");
            if (rb.code != 0 && expect != "" && !fragmentOk) {
                Host.outputLine("  ablated output missing expected fragment: \"" + expect + "\"");
            }
        }
        return pass ? 0 : 1;
    }

    static function fail(message:String):Void {
        Host.outputLine("gp-ablate: " + message);
        Host.exit(1);
    }

    public static function findBundle(project:Project, bundleId:String):Null<BundleSpec> {
        for (bundle in project.bundles) {
            if (bundle.id == bundleId) return bundle;
        }
        return null;
    }

    public static function shellQuote(value:String):String {
        return "'" + StringTools.replace(value, "'", "'\\''") + "'";
    }

    static function formatCommand(command:String, args:Array<String>):String {
        final parts:Array<String> = [shellQuote(command)];
        for (arg in args) parts.push(shellQuote(arg));
        return parts.join(" ");
    }

    public static function buildBrbrArm(typerCommand:String, typerArgs:Array<String>,
        brbrCommand:String, brbrArgs:Array<String>, compile:String):String {
        final pipeline = formatCommand(typerCommand, typerArgs) + " && " + formatCommand(brbrCommand, brbrArgs);
        if (compile == "") return pipeline;
        return pipeline + " && " + compile;
    }

    static function runShell(project:Project, command:String):HostResult {
        return Host.run("bash", ["-c", command], project.root, []);
    }

    static function writeStatus(project:Project, bundleId:String, define:Null<String>, armA:String, armB:String,
            ra:HostResult, rb:HostResult, expect:String, pass:Bool):Void {
        final cacheRoot = Host.resolve(project.root, "out/.gp-cache");
        Host.makeDirs(cacheRoot);
        final statusPath = Host.join(cacheRoot, "ablate-status.tsv");
        var buf = new StringBuf();
        buf.add("stage\tstatus\ttarget\texit\tdetail\n");
        buf.add("gp-ablate:normal\t" + (ra.code == 0 ? "ok" : "fail") + "\t" + bundleId + "\t" + ra.code + "\tdefine=(none)\n");
        buf.add("gp-ablate:ablated\t" + (rb.code != 0 ? "ok" : "fail") + "\t" + bundleId + "\t" + rb.code + "\tdefine=" + define + "\n");
        Host.writeText(statusPath, buf.toString());

        final summaryPath = Host.join(cacheRoot, "ablate-summary.txt");
        var sum = new StringBuf();
        sum.add("GP-ABLATE  bundle=" + bundleId + "  define=" + define + "\n");
        sum.add("expect=[" + expect + "]\n");
        sum.add("verdict=" + (pass ? "PASS" : "FAIL") + "\n\n");
        sum.add("--- arm A (normal) rc=" + ra.code + " ---\n" + ra.output + "\n");
        sum.add("--- arm B (ablated) rc=" + rb.code + " ---\n" + rb.output + "\n");
        Host.writeText(summaryPath, sum.toString());
    }
}
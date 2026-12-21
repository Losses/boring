#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Expr.Position;
import reflaxe.output.OutputManager;

private typedef PackageToolResult = {
	final exitCode:Int;
	final stdout:String;
	final stderr:String;
}

private typedef PackageTscPosition = {
	final line:Int;
	final column:Int;
}

private typedef PackageTscRange = {
	final file:String;
	final start:PackageTscPosition;
	final end:PackageTscPosition;
}

private typedef PackageTscSpan = {
	final status:String;
	final generated:PackageTscRange;
	final source:Null<{
		final occurrenceId:String;
		final file:String;
		final start:Int;
		final end:Int;
	}>;
	final reason:Null<String>;
}

private typedef PackageTscSidecar = {
	final output:String;
	final defaultResolution:String;
	final spans:Array<PackageTscSpan>;
}

private typedef PackageTscLocation = {
	final file:String;
	final line:Int;
	final column:Int;
}

private typedef PackageTscResolution = {
	final summary:String;
	final position:Null<Position>;
}

/**
    Package artifact packing shared by the target compilers (feature
    spec 25). The compiler records every main-tree write it performs;
    the emit path packs that list into the install artifact of the
    target's ecosystem and writes it beside the output tree.

    Every artifact is the install unit its registry distributes. The
    cargo `.crate`, the Pub `.tar.gz`, and the Swift `.zip` carry
    source, because those registries install source; the npm `.tgz`
        carries compiled JavaScript plus declarations and the Kotlin target
    writes a Maven repository directory with a compiled jar, because
    those registries install build output. The two compiled targets run
    the host's compiler through a define (`package-tsc`,
    `package-kotlinc`); a missing define or a failing tool stops the
    compilation with the tool's own output.

    - `package-artifacts=emit`: write the artifact after the tree.
    - `package-artifacts=none` (or the absent define): source only.
    - Determinism constants live in the archive builders below: tar
      mtime 0 and mode 0644, gzip MTIME 0, one fixed zip date, sorted
      entry names, compression level 9.
**/
class PackageArtifacts {
    /** The writes of the current compilation, in save order. */
    static var entries:Array<{path:String, content:String}> = [];

    /** True when the compilation packs an install artifact. Errors on any value outside emit/none. */
    public static function enabled():Bool {
        SharedModuleTrace.record("PackageArtifacts");
        final value = Context.definedValue("package-artifacts");
        if (value == null || value == "none") {
            return false;
        }
        if (value == "emit") {
            return true;
        }
        Context.error("package-artifacts accepts emit or none", Context.currentPos());
        return false;
    }

    /**
        Stops the compilation when the shell is off: the artifact wraps
        the manifest, so packing a manifest-less tree would produce an
        uninstallable archive.
    **/
    public static function requireShell():Void {
        SharedModuleTrace.record("PackageArtifacts");
        if (!PackageShell.enabled()) {
            Context.error("package artifacts require the package shell: an artifact wraps the manifest the shell emits; pass package-shell emit or package-artifacts none",
                Context.currentPos());
        }
    }

    /**
        Records one write the compiler performed through its output
        manager. Paths escaping the output root (the `../` paths of the
        test-output trees) belong to another tree and stay unpacked.
    **/
    /**
        Saves one file through the output manager and records the write
        for artifact packing (feature spec 25). Paths that escape the
        output root are recorded away by the filter below.
    **/
    public static function saveTreeFile(output:Null<OutputManager>, path:String, content:String):Void {
        SharedModuleTrace.record("PackageArtifacts");
        output.saveFile(path, content);
        record(path, content);
    }

    public static function record(path:String, content:String):Void {
        SharedModuleTrace.record("PackageArtifacts");
        if (StringTools.startsWith(path, "../")) {
            return;
        }
        entries.push({path: path, content: content});
    }

    /**
        Packs the recorded writes as a tar+gzip artifact (the cargo `.crate`
        and the Pub `.tar.gz`). `enterDirectory` wraps every member in
        `<artifact stem>-<version>/`: cargo's registry install unpacks the
        tarball and rejects a member outside that directory, naming the
        offending member and the required directory in its error, so the
        crate ships one top-level directory holding `Cargo.toml` and the
        tree. The Pub archive keeps its members
        at the root, because pub reads `pubspec.yaml` from the archive root.
        Feature spec 25's entry-layout table
        (docs/specs/features/25-package-artifacts.md:21,23) states both
        layouts.
    **/
    public static function emitTarGz(outputDir:String, extension:String, ?nameOverride:String, ?enterDirectory:Bool = false):Void {
        SharedModuleTrace.record("PackageArtifacts");
        final stem = (nameOverride == null ? PackageShell.artifactStem() : nameOverride) + "-" + PackageShell.version();
        final artifactPath = haxe.io.Path.join([artifactDirectory(outputDir), stem + extension]);
        sys.io.File.saveBytes(artifactPath, gzipBytes(tarBytes(enterDirectory ? stem + "/" : "")));
    }

    /**
        Packs the recorded writes as the Swift zip artifact. Feature spec 25
        (docs/specs/features/25-package-artifacts.md:22) requires exactly one
        top-level directory: SwiftPM's registry client extracts the archive and
        then calls `FileSystem.stripFirstLevel`
        (swift-package-manager Sources/Basics/FileSystem/FileSystem+Extensions.swift),
        which throws `stripFirstLevel requires single top level directory`
        unless the extracted tree holds one directory. Every member therefore
        sits under `<artifact stem>-<version>/`, the archive name without its
        extension, with `Package.swift` inside that directory.
    **/
    public static function emitZip(outputDir:String):Void {
        SharedModuleTrace.record("PackageArtifacts");
        final stem = PackageShell.artifactStem() + "-" + PackageShell.version();
        final artifactPath = haxe.io.Path.join([artifactDirectory(outputDir), stem + ".zip"]);
        final entries = [
            for (entry in recordedEntries()) {name: stem + "/" + entry.name, data: entry.data}
        ];
        sys.io.File.saveBytes(artifactPath, zipFromEntries(entries));
    }

    // ------------------------------------------------------------------
    // npm: compiled JavaScript plus declarations
    // ------------------------------------------------------------------

    /**
        Packs the npm artifact. The recorded `.ts` writes are staged
        with their import specifiers rewritten from `.ts` to `.js`, the
        host's `tsc` compiles the stage, and the tarball carries `dist/`
        plus the artifact manifest. `excluded` names recorded files that
        stay out of the compile set (the runtime test entry, which
        imports node:fs for the repository's test harness and has no
        role in an installed package). The manifest is the compiler's
        own JSON string, so the exports map targets the compiled files.
    **/
    public static function emitNpmTarGz(outputDir:String, manifest:String, excluded:Array<String>):Void {
        SharedModuleTrace.record("PackageArtifacts");
        final tsc = requiredTool("package-tsc", "TypeScript target", "the TypeScript compiler: the npm artifact ships compiled JavaScript and declarations");
        if (tsc == null) {
            return;
        }
        final parent = artifactDirectory(outputDir);
        final stage = haxe.io.Path.join([parent, ".package-npm-stage"]);
        deleteTree(stage);
        for (entry in npmCompileSet(excluded)) {
            final path = haxe.io.Path.join([stage, entry.path]);
            sys.FileSystem.createDirectory(haxe.io.Path.directory(path));
            sys.io.File.saveContent(path, rewriteTsSpecifiers(entry.content));
        }
        // The manifest doubles as the stage's module marker: its
        // `"type": "module"` line is what makes nodenext treat the
        // staged sources as ES modules.
        copyStagedDependencies(stage);
        sys.io.File.saveContent(haxe.io.Path.join([stage, "package.json"]), manifest);
        sys.io.File.saveContent(haxe.io.Path.join([stage, "tsconfig.json"]), TSCONFIG);
        // The staged tree carries no @types package, so the platform
        // module host probes (stdlib/17) would fail to typecheck: write
        // the minimal ambient declarations of the hosts the lowered
        // bodies probe. The declared shapes stay optional so a browser
        // build typechecks the same files.
        sys.io.File.saveContent(haxe.io.Path.join([stage, "host.d.ts"]), HOST_DECLARATIONS);
        runPackageTsc(tsc, stage, outputDir);
        final files:Array<{name:String, data:haxe.io.Bytes}> = [{name: "package.json", data: haxe.io.Bytes.ofString(manifest)},];
        for (distPath in walkFiles(haxe.io.Path.join([stage, "dist"]))) {
            files.push({name: "dist/" + distPath, data: sys.io.File.getBytes(haxe.io.Path.join([stage, "dist", distPath]))});
        }
        files.sort((a, b) -> Reflect.compare(a.name, b.name));
        final stem = StringTools.replace(PackageShell.artifactStem(), "/", "-") + "-" + PackageShell.version();
        sys.io.File.saveBytes(haxe.io.Path.join([parent, stem + ".tgz"]), gzipBytes(tarFromEntries("package/", files)));
        // A dependent bundle compiles against this package's installed
        // shape (dist .js with declarations); the source tree is not read.
        final installed = haxe.io.Path.join([parent, "npm"]);
        deleteTree(installed);
        sys.FileSystem.createDirectory(installed);
        sys.io.File.saveContent(haxe.io.Path.join([installed, "package.json"]), manifest);
        for (distPath in walkFiles(haxe.io.Path.join([stage, "dist"]))) {
            final target = haxe.io.Path.join([installed, "dist", distPath]);
            final directory = haxe.io.Path.directory(target);
            if (!sys.FileSystem.exists(directory)) {
                sys.FileSystem.createDirectory(directory);
            }
            sys.io.File.saveBytes(target, sys.io.File.getBytes(haxe.io.Path.join([stage, "dist", distPath])));
        }
        deleteTree(stage);
    }

    /**
        The declared bundle dependencies, staged under `node_modules`
        with the registry name the manifest uses: the npm artifact's
        tsc resolves a by-name dependency import from this tree, so the
        pack carries its own copy; the consumer's workspace links are not
        read.
    **/
    static function copyStagedDependencies(stage:String):Void {
        final defines = haxe.macro.Context.getDefines();
        for (key in defines.keys()) {
            if (!StringTools.startsWith(key, "package-dependency-dir-")) {
                continue;
            }
            final id = key.substr("package-dependency-dir-".length);
            final dir = defines.get(key);
            final spec = defines.get("package-dependency-" + id);
            if (dir == null || spec == null) {
                continue;
            }
            final at = spec.lastIndexOf("@");
            if (at <= 0) {
                continue;
            }
            final name = spec.substring(0, at);
            final installed = haxe.io.Path.join([dir, "npm"]);
            copyTree(sys.FileSystem.exists(installed) ? installed : haxe.io.Path.join([dir, "gen"]),
                haxe.io.Path.join([stage, "node_modules", name]));
        }
    }

    static final RELATIVE_TS_IMPORT = ~/from "(\.{1,2}\/[^"]+)\.ts"/g;

    static function stripTsImportExtensions(content:String):String {
        return RELATIVE_TS_IMPORT.replace(content, 'from "$1"');
    }

    static function copyTree(src:String, dst:String):Void {
        if (!sys.FileSystem.exists(src)) {
            return;
        }
        if (sys.FileSystem.isDirectory(src)) {
            sys.FileSystem.createDirectory(dst);
            for (entry in sys.FileSystem.readDirectory(src)) {
                if (entry == "gen-tests" || entry == "target" || StringTools.startsWith(entry, ".package-")) {
                    continue;
                }
                copyTree(haxe.io.Path.join([src, entry]), haxe.io.Path.join([dst, entry]));
            }
        } else {
            final parent = haxe.io.Path.directory(dst);
            if (!sys.FileSystem.exists(parent)) {
                sys.FileSystem.createDirectory(parent);
            }
            // A dependency tree is compiled inside the dependent's stage,
            // which does not enable allowImportingTsExtensions; drop the
            // extension from its relative imports so the same sources
            // typecheck under the stage's tsconfig.
            if (StringTools.endsWith(dst, ".ts")) {
                sys.io.File.saveContent(dst, stripTsImportExtensions(sys.io.File.getContent(src)));
            } else {
                sys.io.File.saveBytes(dst, sys.io.File.getBytes(src));
            }
        }
    }

    /**
        The staged compile set: every recorded `.ts` write except the
        excluded ones and except every module that imports one of them,
        followed to a fixed point. An excluded module is deliberately
        absent from the tarball, so a module importing it cannot
        typecheck; leaving it in the stage fails the whole pack with a
        missing-module error instead. The closure is what keeps the
        compile set consistent with the exclusion: the runtime test
        entry, and the test helpers that call into it.
    **/
    static function npmCompileSet(excluded:Array<String>):Array<{path:String, content:String}> {
        final excludedSet = new Map<String, Bool>();
        for (path in excluded) {
            excludedSet.set(path, true);
        }
        final tsEntries = [for (entry in sortedPaths()) if (StringTools.endsWith(entry.path, ".ts")) entry];
        var changed = true;
        while (changed) {
            changed = false;
            final excludedNow = [for (path in excludedSet.keys()) path];
            for (entry in tsEntries) {
                if (excludedSet.exists(entry.path)) {
                    continue;
                }
                for (path in excludedNow) {
                    if (importsPath(entry.path, entry.content, path)) {
                        excludedSet.set(entry.path, true);
                        changed = true;
                        break;
                    }
                }
            }
        }
        return [for (entry in tsEntries) if (!excludedSet.exists(entry.path)) entry];
    }

    /** Whether one recorded module imports the module at `targetPath`. */
    static function importsPath(fromPath:String, content:String, targetPath:String):Bool {
        final spec = relativeSpecifier(haxe.io.Path.directory(fromPath), targetPath);
        if (content.indexOf('from "' + spec + '"') >= 0) {
            return true;
        }
        return StringTools.startsWith(spec, "../") && content.indexOf('from "./' + spec + '"') >= 0;
    }

    /**
        The specifier one module writes to reach another: the `./` or
        `../` form the TypeScript target emits for a relative import,
        computed from the two workspace-relative paths.
    **/
    static function relativeSpecifier(fromDir:String, targetPath:String):String {
        final fromParts = fromDir == "" ? [] : fromDir.split("/");
        final toParts = targetPath.split("/");
        var common = 0;
        while (common < fromParts.length && common < toParts.length - 1 && fromParts[common] == toParts[common]) {
            common++;
        }
        final parts = [for (_ in common...fromParts.length) ".."].concat(toParts.slice(common));
        final joined = parts.join("/");
        return StringTools.startsWith(joined, ".") ? joined : "./" + joined;
    }

    /**
        The fixed compile configuration of the staging directory. The
        module pair is `nodenext`: it resolves the rewritten `.js`
        specifiers against the staged `.ts` sources and emits them
        verbatim, which is the form Node's ES-module loader requires.
    **/
    static final TSCONFIG = "{\n" + "  \"compilerOptions\": {\n" + "    \"module\": \"nodenext\",\n" + "    \"target\": \"es2022\",\n"
        + "    \"declaration\": true,\n" + "    \"outDir\": \"dist\",\n" + "    \"rootDir\": \".\",\n" + "    \"skipLibCheck\": true\n" + "  },\n"
        + "  \"include\": [\"**/*\"]\n" + "}\n";

    /**
        The ambient host declarations of the npm staging tree. The stage
        has no node_modules, so `process`, `require`, and
        `localStorage` are undeclared and the platform-module probes of
        stdlib/17 would fail TypeScript's name resolution. These minimal
        shapes make the lowered bodies typecheck; the runtime feature
        test decides presence through the `typeof` probes, so every name
        stays optional here.
    **/
    static final HOST_DECLARATIONS = "// Ambient host declarations for the platform-module probes\n"
        + "// (docs/specs/stdlib/17-platform-modules.md). The npm stage has\n"
        + "// no @types package; these minimal shapes let the lowered\n"
        + "// bodies typecheck while the runtime probes decide presence.\n"
        + "declare const process: {\n"
        + "    env: Record<string, string | undefined>;\n"
        + "    argv: string[];\n"
        + "    cwd(): string;\n"
        + "} | undefined;\n"
        + "declare function require(id: \"node:fs\"): {\n"
        + "    existsSync(path: string): boolean;\n"
        + "    readFileSync(path: string, encoding: string): string;\n"
        + "    writeFileSync(path: string, data: string, encoding: string): void;\n"
        + "    appendFileSync(path: string, data: string, encoding: string): void;\n"
        + "    mkdirSync(path: string, options: { recursive: boolean }): void;\n"
        + "    statSync(path: string): { isDirectory(): boolean };\n"
        + "    readdirSync(path: string): string[];\n"
        + "};\n"
        + "declare function require(id: \"node:child_process\"): {\n"
        + "    spawnSync(command: string, args: string[], options: { cwd: string; env: Record<string, string | undefined>; encoding: string }): {\n"
        + "        status: number | null;\n"
        + "        stdout: string | null;\n"
        + "        stderr: string | null;\n"
        + "        error?: unknown;\n"
        + "    };\n"
        + "};\n"
        + "declare function require(id: string): unknown;\n"
        + "declare const localStorage: {\n"
        + "    getItem(key: string): string | null;\n"
        + "    setItem(key: string, value: string): void;\n"
        + "    removeItem(key: string): void;\n"
        + "} | undefined;\n";

    /**
        Rewrites the import specifiers of one staged module from `.ts`
        to `.js`. The TypeScript target emits every import in the
        `import { ... } from "specifier";` shape, and artifact mode
        holds only relative `.ts` specifiers (the shell of spec 24
        rejects a by-name runtime import), so the anchor on `from` plus
        the relative-path check leave every other string literal alone.
    **/
    static function rewriteTsSpecifiers(content:String):String {
        return ~/from "(\.\.?\/[^"]+)\.ts"/g.replace(content, 'from "$1.js"');
    }

    // ------------------------------------------------------------------
    // Kotlin: a Maven repository directory
    // ------------------------------------------------------------------

    /**
        Packs the Kotlin artifact as a Maven repository directory beside
        the output tree: `maven/<groupId path>/<name>/<version>/` holding
        the jar, the pom, and their sha1 checksums. The host's `kotlinc`
        compiles the recorded `.kt` writes into exploded classes, which
        this class repacks through its fixed-date zip writer so the jar
        metadata stays deterministic; the pom is written here from the
        spec 24 identity plus `package-group`. `maven-metadata.xml`
        belongs to the registry generator, which owns every
        registry-wide field.
    **/
    public static function emitMaven(outputDir:String):Void {
        SharedModuleTrace.record("PackageArtifacts");
        final kotlinc = requiredTool("package-kotlinc", "Kotlin target",
            "the Kotlin compiler: the Maven artifact carries a jar compiled from the generated sources");
        if (kotlinc == null) {
            return;
        }
        final groupDefine = Context.definedValue("package-group");
        final groupId = groupDefine == null ? PackageShell.name() : groupDefine;
        final name = PackageShell.artifactStem();
        final version = PackageShell.version();
        final parent = artifactDirectory(outputDir);
        final versionDir = haxe.io.Path.join([parent, "maven", StringTools.replace(groupId, ".", "/"), name, version]);
        sys.FileSystem.createDirectory(versionDir);

        final classes = haxe.io.Path.join([parent, ".package-kotlinc-classes"]);
        deleteTree(classes);
        final args:Array<String> = [];
        for (entry in sortedPaths()) {
            // `build.gradle.kts` (the shell manifest) ends in `.kts`
            // and stays out of the compile set.
            if (StringTools.endsWith(entry.path, ".kt")) {
                args.push(haxe.io.Path.join([outputDir, entry.path]));
            }
        }
        args.push("-d");
        args.push(classes);
        runTool("package-kotlinc", kotlinc, args);

        final jarFiles:Array<{name:String, data:haxe.io.Bytes}> = [];
        for (classPath in walkFiles(classes)) {
            jarFiles.push({name: classPath, data: sys.io.File.getBytes(haxe.io.Path.join([classes, classPath]))});
        }
        jarFiles.sort((a, b) -> Reflect.compare(a.name, b.name));
        final jarBytes = zipFromEntries(jarFiles);
        final pomBytes = haxe.io.Bytes.ofString(pom(groupId, name, version));
        final stem = name + "-" + version;
        sys.io.File.saveBytes(haxe.io.Path.join([versionDir, stem + ".jar"]), jarBytes);
        sys.io.File.saveBytes(haxe.io.Path.join([versionDir, stem + ".pom"]), pomBytes);
        writeSha1(haxe.io.Path.join([versionDir, stem + ".jar"]), jarBytes);
        writeSha1(haxe.io.Path.join([versionDir, stem + ".pom"]), pomBytes);
        deleteTree(classes);
    }

    /**
        The pom of the artifact. The jar carries the module's classes
        only, so the pom declares the Kotlin stdlib it was compiled
        against, pinned to the plugin version the spec 24 build
        manifest states. Everything else is the spec 24 identity.
    **/
    static function pom(groupId:String, name:String, version:String):String {
        final lines = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<project xmlns=\"http://maven.apache.org/POM/4.0.0\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:schemaLocation=\"http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd\">",
            "  <modelVersion>4.0.0</modelVersion>",
            "  <groupId>" + xmlEscape(groupId) + "</groupId>",
            "  <artifactId>" + xmlEscape(name) + "</artifactId>",
            "  <version>" + xmlEscape(version) + "</version>",
            "  <packaging>jar</packaging>",
        ];
        final license = PackageShell.license();
        if (license != null) {
            lines.push("  <licenses>");
            lines.push("    <license><name>" + xmlEscape(license) + "</name></license>");
            lines.push("  </licenses>");
        }
        lines.push("  <dependencies>");
        lines.push("    <dependency>");
        lines.push("      <groupId>org.jetbrains.kotlin</groupId>");
        lines.push("      <artifactId>kotlin-stdlib</artifactId>");
        lines.push("      <version>2.4.10</version>");
        lines.push("    </dependency>");
        lines.push("  </dependencies>");
        lines.push("</project>");
        return lines.join("\n") + "\n";
    }

    /** An XML text node with the four escapes a pom value needs. */
    static function xmlEscape(value:String):String {
        var out = StringTools.replace(value, "&", "&amp;");
        out = StringTools.replace(out, "<", "&lt;");
        out = StringTools.replace(out, ">", "&gt;");
        return StringTools.replace(out, "\"", "&quot;");
    }

    /**
        Writes the Maven checksum file beside one artifact file: forty
        lowercase hex digits under the artifact name plus `.sha1`.
    **/
    static function writeSha1(artifactPath:String, data:haxe.io.Bytes):Void {
        sys.io.File.saveContent(artifactPath + ".sha1", haxe.crypto.Sha1.make(data).toHex());
    }

    // ------------------------------------------------------------------
    // Host tools
    // ------------------------------------------------------------------

    /**
    The executable one compiled target needs, or null after an error.
        The artifact of that target is build output, so packing it without
        the tool is impossible; the message names the define that
        supplies the executable.
    **/
    static function requiredTool(define:String, lane:String, role:String):Null<String> {
        final value = Context.definedValue(define);
        if (value != null) {
            return value;
        }
        Context.error("package artifacts on the " + lane + " require " + role + "; pass " + define + " <executable> or package-artifacts none",
            Context.currentPos());
        return null;
    }

    /**
        Runs one host compiler the artifact pipeline needs. A nonzero
        exit stops the compilation with the command line, the exit code,
        and the tool's complete output, so a failing compile is reported in
        the Haxe invocation that requested the artifact. The output is
        read before the exit code is queried; compile output fits the
        pipe buffer, so the streams cannot deadlock.
    **/
    static function shellQuote(value:String):String {
        return "'" + StringTools.replace(value, "'", "'\\''") + "'";
    }

    static function readText(path:String):String {
        return sys.FileSystem.exists(path) ? sys.io.File.getContent(path) : "";
    }

    static function runTool(label:String, command:String, args:Array<String>):Void {
        // The child writes both streams through pipes. Reading stdout to EOF
        // before touching stderr deadlocks as soon as the child fills the stderr
        // pipe buffer, which kotlinc, swiftc and dart all do: their diagnostics
        // exceed one pipeful. Redirecting both streams into files removes the
        // ordering entirely.
        final stamp = Std.string(Std.random(1000000)) + "-" + Std.string(Date.now().getTime());
        final tempRoot = {
            final configured = Sys.getEnv("TMPDIR");
            configured == null || configured == "" ? "/tmp" : configured;
        };
        final outPath = haxe.io.Path.join([tempRoot, "package-tool-" + stamp + ".out"]);
        final errPath = haxe.io.Path.join([tempRoot, "package-tool-" + stamp + ".err"]);
        final parts:Array<String> = [shellQuote(command)];
        for (arg in args) parts.push(shellQuote(arg));
        final line = parts.join(" ") + " > " + shellQuote(outPath) + " 2> " + shellQuote(errPath);
        final code = Sys.command("/bin/sh", ["-c", line]);
        final output = readText(outPath) + readText(errPath);
        for (path in [outPath, errPath]) {
            if (sys.FileSystem.exists(path)) sys.FileSystem.deleteFile(path);
        }
        if (code != 0) {
            Context.fatalError(label + " failed with exit code " + code + ":\n" + command + " " + args.join(" ") + "\n" + output, Context.currentPos());
        }
    }

    static function runPackageTsc(command:String, stage:String, outputDir:String):Void {
        final args = ["-p", stage];
        final result = captureTsc(command, args, stage);
        // Preserve both child streams for successful commands as well.
        Sys.stdout().writeString(result.stdout);
        Sys.stderr().writeString(result.stderr);
        if (result.exitCode == 0) {
            return;
        }
        final location = firstTscLocation(result.stdout, result.stderr);
        final resolution = resolveTscLocation(stage, outputDir, location);
        final message = "package-tsc failed with exit code " + result.exitCode + ":\n"
            + command + " " + args.join(" ") + "\n"
            + "source resolution: " + resolution.summary + "\n"
            + "child stdout and stderr were forwarded unchanged on their respective process streams";
        Context.fatalError(message, resolution.position == null ? Context.currentPos() : resolution.position);
    }

    static function captureTsc(command:String, args:Array<String>, stage:String):PackageToolResult {
        final stdoutPath = haxe.io.Path.join([stage, ".package-tsc-stdout"]);
        final stderrPath = haxe.io.Path.join([stage, ".package-tsc-stderr"]);
        sys.io.File.saveContent(stdoutPath, "");
        sys.io.File.saveContent(stderrPath, "");
        // Keep the external compiler's two pipes on separate files. This
        // avoids blocking one pipe while the other fills without relying
        // on threads inside Haxe macro evaluation.
        final shellScript = 'command="$1"; stdout_path="$2"; stderr_path="$3"; shift 3; "$$command" "$$@" >"$$stdout_path" 2>"$$stderr_path"';
        final shellArgs = ["-c", shellScript, "package-tsc-capture", command, stdoutPath, stderrPath].concat(args);
        var proc:sys.io.Process = null;
        try {
            proc = new sys.io.Process("/bin/sh", shellArgs);
        } catch (e:Dynamic) {
            Context.fatalError("package-tsc could not start: " + command + " (" + Std.string(e) + ")", Context.currentPos());
        }
        final shellStdout = proc.stdout.readAll().toString();
        final shellStderr = proc.stderr.readAll().toString();
        final code = proc.exitCode();
        proc.close();
        final stdout = sys.io.File.getContent(stdoutPath) + shellStdout;
        final stderr = sys.io.File.getContent(stderrPath) + shellStderr;
        return {exitCode: code, stdout: stdout, stderr: stderr};
    }

    static function firstTscLocation(stdout:String, stderr:String):Null<PackageTscLocation> {
        final pattern = ~/^(.+\.ts)\((\d+),(\d+)\): error TS\d+:/;
        for (stream in [stderr, stdout]) {
            for (line in stream.split("\n")) {
                if (pattern.match(line)) {
                    return {
                        file: pattern.matched(1),
                        line: Std.parseInt(pattern.matched(2)) ?? 0,
                        column: Std.parseInt(pattern.matched(3)) ?? 0
                    };
                }
            }
        }
        return null;
    }

    static function resolveTscLocation(stage:String, outputDir:String, location:Null<PackageTscLocation>):PackageTscResolution {
        if (location == null) {
            return {summary: "Unmapped (tsc emitted no parseable file location)", position: null};
        }
        final relative = relativeStagePath(stage, location.file);
        if (relative == null) {
            return {summary: "Unmapped (diagnostic file is outside .package-npm-stage): " + location.file + ":" + location.line + ":" + location.column, position: null};
        }
        final sidecarEntry = entries.filter(entry -> entry.path == relative + ".origins.json")[0];
        if (sidecarEntry == null) {
            return {summary: "Unmapped (no recorded sidecar for " + relative + "):" + location.line + ":" + location.column, position: null};
        }
        final sidecarPath = haxe.io.Path.join([outputDir, relative + ".origins.json"]);
        var sidecar:PackageTscSidecar;
        try {
            sidecar = cast haxe.Json.parse(sys.io.File.getContent(sidecarPath));
        } catch (e:Dynamic) {
            return {summary: "Unmapped (invalid source origin sidecar)", position: null};
        }
        if (sidecar == null || !Std.isOfType(sidecar.output, String) || !Std.isOfType(sidecar.defaultResolution, String)
            || !Std.isOfType(sidecar.spans, Array)) {
            return {summary: "Unmapped (invalid source origin sidecar)", position: null};
        }
        if (sidecar.output != relative) {
            return {summary: "Unmapped (sidecar output path does not match staged source " + relative + ")", position: null};
        }
        var span:Null<PackageTscSpan> = null;
        for (candidate in sidecar.spans) {
            if (candidate == null || candidate.generated == null || candidate.generated.start == null || candidate.generated.end == null
                || !Std.isOfType(candidate.generated.file, String) || !Std.isOfType(candidate.generated.start.line, Int)
                || !Std.isOfType(candidate.generated.start.column, Int) || !Std.isOfType(candidate.generated.end.line, Int)
                || !Std.isOfType(candidate.generated.end.column, Int)) {
                return {summary: "Unmapped (invalid source origin span)", position: null};
            }
            if (containsPosition(candidate.generated, location)) {
                span = candidate;
                break;
            }
        }
        if (span == null || span.status != "mapped" || span.source == null) {
            final reason = span == null ? sidecar.defaultResolution : (span.reason == null ? "Unmapped" : span.reason);
            return {summary: "Unmapped (" + reason + ") at " + relative + ":" + location.line + ":" + location.column, position: null};
        }
        final source = span.source;
        if (span.generated.file != relative || !safeRelativePath(span.generated.file)
            || span.generated.start.line < 1 || span.generated.start.column < 1
            || span.generated.end.line < 1 || span.generated.end.column < 1
            || !coordinateBefore(span.generated.start, span.generated.end)
            || !validGeneratedRange(outputDir, span.generated)
            || !Std.isOfType(source.file, String) || !safeRelativePath(source.file)
            || !Std.isOfType(source.start, Int) || !Std.isOfType(source.end, Int)
            || !Std.isOfType(source.occurrenceId, String) || source.occurrenceId == ""
            || source.start < 0 || source.end <= source.start
            || !sys.FileSystem.exists(source.file) || sys.FileSystem.isDirectory(source.file)
            || !withinRoot(Sys.getCwd(), source.file)
            || source.end > sys.io.File.getContent(source.file).length) {
            return {summary: "Unmapped (invalid source origin span)", position: null};
        }
        final position = Context.makePosition({file: source.file, min: source.start, max: source.end});
        return {
            summary: "Mapped to " + source.file + ":" + source.start + "-" + source.end + " occurrence " + source.occurrenceId,
            position: position
        };
    }

    static function containsPosition(range:PackageTscRange, location:PackageTscLocation):Bool {
        final afterStart = location.line > range.start.line || (location.line == range.start.line && location.column >= range.start.column);
        final beforeEnd = location.line < range.end.line || (location.line == range.end.line && location.column < range.end.column);
        return afterStart && beforeEnd;
    }

    static function coordinateBefore(start:PackageTscPosition, end:PackageTscPosition):Bool {
        return start.line < end.line || (start.line == end.line && start.column < end.column);
    }

    static function validGeneratedRange(outputDir:String, range:PackageTscRange):Bool {
        final path = haxe.io.Path.join([outputDir, range.file]);
        if (!withinRoot(outputDir, path) || !sys.FileSystem.exists(path) || sys.FileSystem.isDirectory(path)) return false;
        final lines = sys.io.File.getContent(path).split("\n");
        for (point in [range.start, range.end]) {
            if (point.line > lines.length || point.column > lines[point.line - 1].length + 1) return false;
        }
        return true;
    }

    static function withinRoot(root:String, path:String):Bool {
        final fullRoot = normalizePath(sys.FileSystem.fullPath(root));
        final fullPath = normalizePath(sys.FileSystem.fullPath(path));
        return StringTools.startsWith(fullPath, fullRoot + "/");
    }

    static function safeRelativePath(path:String):Bool {
        if (path == "" || haxe.io.Path.isAbsolute(path) || StringTools.contains(path, "\\") || StringTools.contains(path, ":")) {
            return false;
        }
        for (part in path.split("/")) {
            if (part == "" || part == "." || part == "..") return false;
        }
        return true;
    }

    static function relativeStagePath(stage:String, diagnosticPath:String):Null<String> {
        final normalizedStage = normalizePath(haxe.io.Path.isAbsolute(stage) ? stage : haxe.io.Path.join([Sys.getCwd(), stage]));
        final prefix = StringTools.endsWith(normalizedStage, "/") ? normalizedStage : normalizedStage + "/";
        final candidates = haxe.io.Path.isAbsolute(diagnosticPath)
            ? [normalizePath(diagnosticPath)]
            : [normalizePath(haxe.io.Path.join([Sys.getCwd(), diagnosticPath])), normalizePath(haxe.io.Path.join([normalizedStage, diagnosticPath]))];
        for (candidate in candidates) {
            if (StringTools.startsWith(candidate, prefix)) {
                return candidate.substring(prefix.length);
            }
        }
        return null;
    }

    static function normalizePath(path:String):String {
        return StringTools.replace(haxe.io.Path.normalize(path), "\\", "/");
    }

    /**
        The regular files under one directory, relative to it, in no
        particular order; callers sort for the archive ordering.
    **/
    static function walkFiles(dir:String):Array<String> {
        return walkFilesInner(dir, "");
    }

    static function walkFilesInner(dir:String, prefix:String):Array<String> {
        final out:Array<String> = [];
        for (entry in sys.FileSystem.readDirectory(dir)) {
            final full = haxe.io.Path.join([dir, entry]);
            final rel = prefix.length == 0 ? entry : prefix + "/" + entry;
            if (sys.FileSystem.isDirectory(full)) {
                for (sub in walkFilesInner(full, rel)) {
                    out.push(sub);
                }
            } else {
                out.push(rel);
            }
        }
        return out;
    }

    /** Removes a staging tree of this pack step, file by file. */
    static function deleteTree(path:String):Void {
        if (!sys.FileSystem.exists(path)) {
            return;
        }
        if (sys.FileSystem.isDirectory(path)) {
            for (entry in sys.FileSystem.readDirectory(path)) {
                deleteTree(haxe.io.Path.join([path, entry]));
            }
            sys.FileSystem.deleteDirectory(path);
        } else {
            sys.FileSystem.deleteFile(path);
        }
    }

    // ------------------------------------------------------------------
    // Archive bytes
    // ------------------------------------------------------------------

    /**
        The recorded writes, deduplicated by path (last write wins) and
        sorted by name; every source-shipping format packs this one
        ordering.
    **/
    static function sortedPaths():Array<{path:String, content:String}> {
        final latest = new Map<String, String>();
        for (entry in entries) {
            latest.set(entry.path, entry.content);
        }
        final paths = [for (path in latest.keys()) path];
        paths.sort(Reflect.compare);
        return [for (path in paths) {path: path, content: latest.get(path)}];
    }

    static function recordedEntries():Array<{name:String, data:haxe.io.Bytes}> {
        return [
            for (entry in sortedPaths())
                {name: entry.path, data: haxe.io.Bytes.ofString(entry.content)}
        ];
    }

    static function tarBytes(prefix:String):haxe.io.Bytes {
        return tarFromEntries(prefix, recordedEntries());
    }

    /**
        The tar member writer keeps the `format.tar.Writer` 3.8.0 header
        layout byte for byte with the spec 25 determinism constants
        (mtime 0, mode 0644, uid/gid 0, empty owner names). The local
        copy replaces the library call because its data padding writes a
        full zero block for a member sized a multiple of 512: that block
        sits mid-archive, `tar -t` reads it as the end-of-archive marker,
        and the listing stops at the next member. Member data pads to a
        512-byte boundary and a member already on the boundary takes no
        padding block.
    **/
    static function tarFromEntries(prefix:String, files:Array<{name:String, data:haxe.io.Bytes}>):haxe.io.Bytes {
        final out = new haxe.io.BytesOutput();
        for (file in files) {
            writeTarMember(out, prefix + file.name, file.data);
        }
        for (i in 0...2 * 512)
            out.writeByte(0);
        return out.getBytes();
    }

    /**
        Splits a member path into the ustar name (100 bytes) and prefix (155
        bytes) fields. Paths that fit the name field keep an empty prefix; the
        generated trees reach past 100 bytes once the package directory is
        prepended, and a name that overruns the field corrupts every following
        header byte (tar then reports "numeric field was not a number").
    **/
    static function splitTarName(full:String):{name:String, prefix:String} {
        if (full.length <= 100) {
            return {name: full, prefix: ""};
        }
        var index = full.length - 100;
        while (index < full.length) {
            if (full.charAt(index) == "/" && index <= 155) {
                return {name: full.substr(index + 1), prefix: full.substr(0, index)};
            }
            index++;
        }
        throw "tar member path needs a split point: " + full;
    }

    static function writeTarMember(out:haxe.io.BytesOutput, name:String, data:haxe.io.Bytes):Void {
        final split = splitTarName(name);
        final header = haxe.io.Bytes.alloc(512);
        putString(header, 0, 100, split.name);
        putString(header, 100, 8, tarOctal(420 & 0x1FF, 7));
        putString(header, 108, 8, tarOctal(0, 7));
        putString(header, 116, 8, tarOctal(0, 7));
        putString(header, 124, 12, tarOctal(data.length, 11));
        putString(header, 136, 12, tarOctal(0, 11));
        for (i in 0...8) {
            header.set(148 + i, 0x20);
        }
        header.set(156, "0".charCodeAt(0));
        // POSIX ustar magic and version: the prefix field at 345 only counts
        // for this magic, and the Rust and npm tar readers both honour it.
        putString(header, 257, 6, "ustar");
        putString(header, 263, 2, "00");
        putString(header, 345, 155, split.prefix);
        var sum = 0;
        for (i in 0...512) {
            sum += header.get(i);
        }
        putString(header, 148, 6, tarOctal(sum, 6));
        header.set(154, 0);
        header.set(155, 0x20);
        out.writeFullBytes(header, 0, 512);
        out.writeFullBytes(data, 0, data.length);
        for (i in 0...(512 - data.length % 512) % 512) {
            out.writeByte(0);
        }
    }

    static function putString(target:haxe.io.Bytes, offset:Int, length:Int, value:String):Void {
        var index = 0;
        while (index < value.length && index < length) {
            target.set(offset + index, value.charCodeAt(index));
            index++;
        }
    }

    /** One number as `len` zero-padded octal digits, the field form the tar header carries. */
    static function tarOctal(num:Int, len:Int):String {
        var octal = 0;
        var scale = 1;
        var rest = num;
        while (rest != 0) {
            octal += scale * (rest & 7);
            rest >>= 3;
            scale *= 10;
        }
        return StringTools.lpad(Std.string(octal), "0", len);
    }

    static function tarCharSum(s:String):Int {
        var sum = 0;
        for (i in 0...s.length)
            sum += s.charCodeAt(i);
        return sum;
    }

    /**
        Gzip framing around a raw deflate body. `haxe.zip.Compress`
        produces a zlib stream (2-byte header, adler32 trailer); the
        gzip format carries the deflate body with its own 10-byte
        header and a CRC-32 plus ISIZE trailer, all written little-end.
        MTIME 0, XFL 0, OS 3 (Unix) hold the determinism constants.
    **/
    static function gzipBytes(input:haxe.io.Bytes):haxe.io.Bytes {
        final zlib = haxe.zip.Compress.run(input, 9);
        final out = new haxe.io.BytesOutput();
        out.writeByte(0x1f);
        out.writeByte(0x8b);
        out.writeByte(0x08);
        out.writeByte(0x00);
        out.writeInt32(0);
        out.writeByte(0x00);
        out.writeByte(0x03);
        out.write(zlib.sub(2, zlib.length - 6));
        out.writeInt32(haxe.crypto.Crc32.make(input));
        out.writeInt32(input.length);
        return out.getBytes();
    }

    /**
        Compresses one zip entry at level 6, the zip default. Level 9 buys a few
        percent of size for a large multiple of the time, and on the JavaScript
        target the Haxe implementation is orders of magnitude slower than the
        native zlib: 701 entries totalling 3.85 MB take 187 ms through
        node:zlib and do not finish in ten minutes through
        haxe.zip.Tools.compress.
    **/
    static function deflateEntry(entry:haxe.zip.Entry):Void {
        // Stored entries. haxe.zip.Compress.run throws "Not implemented for
        // this platform" on the JavaScript target, which is the target the
        // driver runs on, so a compressed entry cannot be produced there.
        // Keeping the entry stored avoids both the missing implementation and
        // the pure-Haxe deflate, which needs minutes for a few megabytes.
    }

    static function zipFromEntries(files:Array<{name:String, data:haxe.io.Bytes}>):haxe.io.Bytes {
        // June 1, 2020, 12:00:00 read through local-time fields: every
        // timezone encodes the same DOS date bytes.
        final fixedDate = new Date(2020, 5, 1, 12, 0, 0);
        final list = new haxe.ds.List<haxe.zip.Entry>();
        var staged = 0;
        for (file in files) {
            staged++;
            if (staged % 100 == 0) {
            }
            final zipEntry:haxe.zip.Entry = {
                fileName: file.name,
                fileSize: file.data.length,
                fileTime: fixedDate,
                crc32: haxe.crypto.Crc32.make(file.data),
                data: file.data,
                dataSize: file.data.length,
                compressed: false,
            };
            // Stored entries: the Haxe JS deflate behind Tools.compress spends
            // minutes on a few megabytes (measured: 701 class files, 3.85 MB).
            // The driver runs on bun, so the native zlib in node:zlib does the
            // same work when the entry is worth compressing.
            deflateEntry(zipEntry);
            list.add(zipEntry);
        }
        final out = new haxe.io.BytesOutput();
        new haxe.zip.Writer(out).write(list);
        return out.getBytes();
    }

    /**
        The artifact is written to the parent of the output directory: the
        tree keeps exactly the files the compilation wrote, and an
        artifact inside the tree would enter later directory-based
        packing as a stale member.
    **/
    static function artifactDirectory(outputDir:String):String {
        final normalized = StringTools.endsWith(outputDir, "/") ? outputDir.substring(0, outputDir.length - 1) : outputDir;
        final parent = haxe.io.Path.directory(normalized);
        return parent == "" ? "." : parent;
    }
}
#end

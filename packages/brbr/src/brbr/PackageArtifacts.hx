package brbr;

import bir.IrTypes.BirResult;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.EmitSink.EmittedFile;
import brbr.pipeline.ModulePathResolver;

private typedef PackageToolResult = {
	final exitCode:Int;
	final stdout:String;
	final stderr:String;
}

private typedef PackageByteFile = {
	final name:String;
	final data:haxe.io.Bytes;
}

private typedef PackageTarNameSplit = {
	final name:haxe.io.Bytes;
	final prefix:haxe.io.Bytes;
}

private typedef PackageDepDir = {
	final id:String;
	final dir:String;
}

/**
 * Package artifact packing shared by the five target compilers (feature spec 25).
 *
 * Supports both `#if sys` (Haxe `--interp`) and `#if js` (Node/Bun via
 * `node:fs`, `node:child_process`, `node:zlib`).
 *
 * Determinism constants:
 *   - tar: mtime 0, mode 0644, uid/gid 0, ustar header, sorted entry names
 *   - gzip: MTIME 0, XFL 0, OS 3 (Unix), deflate level 9
 *   - zip: fixed local date 2020-06-01 12:00:00, stored entries, sorted names
 */
class PackageArtifacts {
	/** Returns true when `package-artifacts=emit`. Errors on values outside emit/none. */
	public static function enabled(ctx:CompileContext):Bool {
		final value = ctx.definedValue("package-artifacts");
		if (value == null || value == "" || value == "none") {
			return false;
		}
		if (value == "emit") {
			return true;
		}
		ctx.fatalError("package-artifacts accepts emit or none", CompileContext.emptySpan());
		return false;
	}

	/** Returns true when pack compile checks are enabled (default on; disabled by `package-compile-check=none`). */
	public static function compileCheckEnabled(ctx:CompileContext):Bool {
		final value = ctx.definedValue("package-compile-check");
		if (value == null || value == "" || value == "emit" || value == "true") {
			return true;
		}
		if (value == "none" || value == "false") {
			return false;
		}
		ctx.fatalError("package-compile-check accepts emit or none", CompileContext.emptySpan());
		return false;
	}

	/** Stops compilation when the package shell is disabled. */
	public static function requireShell(ctx:CompileContext, shellEnabled:Bool):Bool {
		if (!shellEnabled) {
			ctx.fatalError(
				"package artifacts require the package shell: an artifact wraps the manifest the shell emits; pass package-shell emit or package-artifacts none",
				CompileContext.emptySpan()
			);
			return false;
		}
		return true;
	}

	public static function packageName(ctx:CompileContext):String {
		final value = ctx.definedValue("package-name");
		return value != null && value != "" ? value : "generated";
	}

	public static function artifactStem(ctx:CompileContext):String {
		final value = ctx.definedValue("package-artifact-stem");
		if (value != null && value != "") {
			return value;
		}
		final legacyValue = ctx.definedValue("artifact-stem");
		if (legacyValue != null && legacyValue != "") {
			return legacyValue;
		}
		return packageName(ctx);
	}

	public static function version(ctx:CompileContext):String {
		final value = ctx.definedValue("package-version");
		return value != null && value != "" ? value : "0.1.0";
	}

	public static function license(ctx:CompileContext):Null<String> {
		final value = ctx.definedValue("package-license");
		return value != null && value != "" ? value : null;
	}

	/**
	 * Packs recorded writes as a tar+gzip artifact (cargo `.crate` and Pub `.tar.gz`).
	 * When `enterDirectory` is true, every member sits under `<stem>-<version>/`.
	 */
	public static function emitTarGz(
		ctx:CompileContext,
		files:Array<EmittedFile>,
		extension:String,
		?nameOverride:String,
		enterDirectory:Bool = false
	):Void {
		final base = (nameOverride != null && nameOverride != "") ? nameOverride : artifactStem(ctx);
		final stem = base + "-" + version(ctx);
		final parent = artifactDirectory(ctx.target.outDir);
		ensureDir(parent);
		final artifactPath = haxe.io.Path.join([parent, stem + extension]);
		final entries = recordedByteEntries(files);
		switch (tarFromEntries(enterDirectory ? stem + "/" : "", entries)) {
			case Err(msg):
				ctx.fatalError(msg, CompileContext.emptySpan());
			case Ok(tar):
				switch (gzipBytes(tar)) {
					case Err(msg):
						ctx.fatalError(msg, CompileContext.emptySpan());
					case Ok(gz):
						saveBytes(artifactPath, gz);
				}
		}
	}

	/**
	 * Packs recorded writes as the Swift zip artifact under a single top-level
	 * directory `<stem>-<version>/`.
	 */
	public static function emitZip(ctx:CompileContext, files:Array<EmittedFile>):Void {
		final stem = artifactStem(ctx) + "-" + version(ctx);
		final parent = artifactDirectory(ctx.target.outDir);
		ensureDir(parent);
		final artifactPath = haxe.io.Path.join([parent, stem + ".zip"]);
		final entries:Array<PackageByteFile> = [];
		for (entry in recordedByteEntries(files)) {
			entries.push({name: stem + "/" + entry.name, data: entry.data});
		}
		saveBytes(artifactPath, zipFromEntries(entries));
	}

	/**
	 * Packs the npm `.tgz` artifact: stages `.ts` sources (excluding `excluded`
	 * and transitive importers), rewrites relative `.ts` specifiers to `.js`,
	 * compiles with `package-tsc`, archives `package.json` + `dist/**` under
	 * `package/`, and refreshes `<parent>/npm/`.
	 */
	public static function emitNpmTarGz(
		ctx:CompileContext,
		files:Array<EmittedFile>,
		manifest:String,
		excluded:Array<String>
	):Void {
		final checkEnabled = compileCheckEnabled(ctx);
		if (ctx.hasErrors()) {
			return;
		}
		final tsc = checkEnabled ? requiredTool(
			ctx,
			"package-tsc",
			"TypeScript target",
			"the TypeScript compiler: the npm artifact ships compiled JavaScript and declarations"
		) : null;
		if (checkEnabled && tsc == null) {
			return;
		}
		final parent = artifactDirectory(ctx.target.outDir);
		ensureDir(parent);
		if (!checkEnabled) {
			final packed:Array<PackageByteFile> = [
				{name: "package.json", data: haxe.io.Bytes.ofString(manifest)}
			];
			for (entry in npmCompileSet(files, excluded)) {
				packed.push({name: entry.path, data: haxe.io.Bytes.ofString(rewriteTsSpecifiers(entry.content))});
			}
			sortByteFiles(packed);
			final stem = StringTools.replace(artifactStem(ctx), "/", "-") + "-" + version(ctx);
			final tgzPath = haxe.io.Path.join([parent, stem + ".tgz"]);
			switch (tarFromEntries("package/", packed)) {
				case Err(msg):
					ctx.fatalError(msg, CompileContext.emptySpan());
					return;
				case Ok(tar):
					switch (gzipBytes(tar)) {
						case Err(msg):
							ctx.fatalError(msg, CompileContext.emptySpan());
							return;
						case Ok(gz):
							saveBytes(tgzPath, gz);
					}
			}
			return;
		}
		final stage = haxe.io.Path.join([parent, ".package-npm-stage"]);
		deleteTree(stage);
		ensureDir(stage);

		for (entry in npmCompileSet(files, excluded)) {
			final full = haxe.io.Path.join([stage, entry.path]);
			ensureDir(haxe.io.Path.directory(full));
			saveText(full, rewriteTsSpecifiers(entry.content));
		}
		copyStagedDependencies(ctx, stage);
		saveText(haxe.io.Path.join([stage, "package.json"]), manifest);
		saveText(haxe.io.Path.join([stage, "tsconfig.json"]), TSCONFIG);
		saveText(haxe.io.Path.join([stage, "host.d.ts"]), HOST_DECLARATIONS);

		if (!runPackageTsc(ctx, tsc, stage)) {
			deleteTree(stage);
			return;
		}

		final packed:Array<PackageByteFile> = [
			{name: "package.json", data: haxe.io.Bytes.ofString(manifest)}
		];
		final distRoot = haxe.io.Path.join([stage, "dist"]);
		final distPaths = walkFiles(distRoot);
		sortStrings(distPaths);
		for (distPath in distPaths) {
			packed.push({name: "dist/" + distPath, data: readBytes(haxe.io.Path.join([distRoot, distPath]))});
		}
		sortByteFiles(packed);

		final stem = StringTools.replace(artifactStem(ctx), "/", "-") + "-" + version(ctx);
		final tgzPath = haxe.io.Path.join([parent, stem + ".tgz"]);
		switch (tarFromEntries("package/", packed)) {
			case Err(msg):
				deleteTree(stage);
				ctx.fatalError(msg, CompileContext.emptySpan());
				return;
			case Ok(tar):
				switch (gzipBytes(tar)) {
					case Err(msg):
						deleteTree(stage);
						ctx.fatalError(msg, CompileContext.emptySpan());
						return;
					case Ok(gz):
						saveBytes(tgzPath, gz);
				}
		}

		final installed = haxe.io.Path.join([parent, "npm"]);
		deleteTree(installed);
		ensureDir(installed);
		saveText(haxe.io.Path.join([installed, "package.json"]), manifest);
		for (distPath in distPaths) {
			final target = haxe.io.Path.join([installed, "dist", distPath]);
			ensureDir(haxe.io.Path.directory(target));
			saveBytes(target, readBytes(haxe.io.Path.join([distRoot, distPath])));
		}
		deleteTree(stage);
	}

	/**
	 * Packs the Kotlin artifact as a Maven repository directory beside the output
	 * tree: `maven/<groupId path>/<name>/<version>/` containing jar, pom, and sha1.
	 */
	public static function emitMaven(ctx:CompileContext, files:Array<EmittedFile>):Void {
		final checkEnabled = compileCheckEnabled(ctx);
		if (ctx.hasErrors()) {
			return;
		}
		final groupDefine = ctx.definedValue("package-group");
		final groupId = (groupDefine != null && groupDefine != "") ? groupDefine : packageName(ctx);
		final name = artifactStem(ctx);
		final ver = version(ctx);
		final parent = artifactDirectory(ctx.target.outDir);
		final versionDir = haxe.io.Path.join([parent, "maven", StringTools.replace(groupId, ".", "/"), name, ver]);
		final stem = name + "-" + ver;
		final pomPath = haxe.io.Path.join([versionDir, stem + ".pom"]);
		if (!checkEnabled) {
			final pomBytes = haxe.io.Bytes.ofString(renderPom(ctx, groupId, name, ver));
			if (ctx.hasErrors()) {
				return;
			}
			ensureDir(versionDir);
			saveBytes(pomPath, pomBytes);
			saveText(pomPath + ".sha1", haxe.crypto.Sha1.make(pomBytes).toHex());
			return;
		}
		final kotlinc = requiredTool(
			ctx,
			"package-kotlinc",
			"Kotlin target",
			"the Kotlin compiler: the Maven artifact carries a jar compiled from the generated sources"
		);
		if (kotlinc == null) {
			return;
		}

		final srcStage = haxe.io.Path.join([parent, ".package-kotlinc-src"]);
		final classes = haxe.io.Path.join([parent, ".package-kotlinc-classes"]);
		deleteTree(srcStage);
		deleteTree(classes);
		ensureDir(srcStage);

		final args:Array<String> = [];
		for (entry in sortedTreeFiles(files)) {
			if (StringTools.endsWith(entry.path, ".kt")) {
				final stagedPath = haxe.io.Path.join([srcStage, entry.path]);
				ensureDir(haxe.io.Path.directory(stagedPath));
				saveText(stagedPath, entry.content);
				args.push(stagedPath);
			}
		}
		args.push("-d");
		args.push(classes);

		if (!runTool(ctx, "package-kotlinc", kotlinc, args)) {
			deleteTree(classes);
			deleteTree(srcStage);
			return;
		}

		final pomBytes = haxe.io.Bytes.ofString(renderPom(ctx, groupId, name, ver));
		if (ctx.hasErrors()) {
			deleteTree(classes);
			deleteTree(srcStage);
			return;
		}
		ensureDir(versionDir);

		final jarFiles:Array<PackageByteFile> = [];
		final classPaths = walkFiles(classes);
		sortStrings(classPaths);
		for (classPath in classPaths) {
			jarFiles.push({name: classPath, data: readBytes(haxe.io.Path.join([classes, classPath]))});
		}
		sortByteFiles(jarFiles);
		final jarBytes = zipFromEntries(jarFiles);
		final jarPath = haxe.io.Path.join([versionDir, stem + ".jar"]);
		saveBytes(jarPath, jarBytes);
		saveBytes(pomPath, pomBytes);
		saveText(jarPath + ".sha1", haxe.crypto.Sha1.make(jarBytes).toHex());
		saveText(pomPath + ".sha1", haxe.crypto.Sha1.make(pomBytes).toHex());
		deleteTree(classes);
		deleteTree(srcStage);
	}

	/**
	 * Builds the npm artifact `package.json` from the generated `package.json`
	 * by retargeting `./<path>.ts` exports to `{ types: "./dist/<path>.d.ts", default: "./dist/<path>.js" }`.
	 */
	public static function retargetNpmManifest(sourceManifest:String):String {
		var parsed:haxe.DynamicAccess<Any>;
		try {
			parsed = haxe.Json.parse(sourceManifest);
		} catch (_:Any) {
			return sourceManifest;
		}
		if (parsed == null || !parsed.exists("exports")) {
			return sourceManifest;
		}
		final rawExports:Any = parsed.get("exports");
		if (rawExports == null || Std.isOfType(rawExports, String) || Std.isOfType(rawExports, Array)) {
			return sourceManifest;
		}
		final exportsObj:haxe.DynamicAccess<Any> = rawExports;
		for (key in exportsObj.keys()) {
			final entry:Any = exportsObj.get(key);
			if (Std.isOfType(entry, String)) {
				final target:String = entry;
				if (StringTools.startsWith(target, "./") && StringTools.endsWith(target, ".ts")) {
					final rel = target.substr(2, target.length - 5);
					final rewritten:haxe.DynamicAccess<String> = {};
					rewritten.set("types", "./dist/" + rel + ".d.ts");
					rewritten.set("default", "./dist/" + rel + ".js");
					exportsObj.set(key, rewritten);
				}
			}
		}
		final trailingNewline = StringTools.endsWith(sourceManifest, "\n") ? "\n" : "";
		return haxe.Json.stringify(parsed, null, "  ") + trailingNewline;
	}

	static function renderPom(ctx:CompileContext, groupId:String, name:String, ver:String):String {
		final lines = [
			'<?xml version="1.0" encoding="UTF-8"?>',
			'<project xmlns="http://maven.apache.org/POM/4.0.0" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">',
			"  <modelVersion>4.0.0</modelVersion>",
			"  <groupId>" + xmlEscape(groupId) + "</groupId>",
			"  <artifactId>" + xmlEscape(name) + "</artifactId>",
			"  <version>" + xmlEscape(ver) + "</version>",
			"  <packaging>jar</packaging>"
		];
		final lic = license(ctx);
		if (lic != null) {
			lines.push("  <licenses>");
			lines.push("    <license><name>" + xmlEscape(lic) + "</name></license>");
			lines.push("  </licenses>");
		}
		final kotlinVer = resolveKotlinStdlibVersion(ctx);
		lines.push("  <dependencies>");
		lines.push("    <dependency>");
		lines.push("      <groupId>org.jetbrains.kotlin</groupId>");
		lines.push("      <artifactId>kotlin-stdlib</artifactId>");
		lines.push("      <version>" + xmlEscape(kotlinVer) + "</version>");
		lines.push("    </dependency>");
		lines.push("  </dependencies>");
		lines.push("</project>");
		return lines.join("\n") + "\n";
	}

	static final KOTLIN_VERSION_PATTERN = ~/([0-9]+\.[0-9]+\.[0-9]+)/;
	static var tempFileCounter:Int = 0;

	static function resolveKotlinStdlibVersion(ctx:CompileContext):String {
		final fromDefine = ctx.definedValue("kotlin-stdlib-version");
		if (fromDefine != null && fromDefine != "") {
			return fromDefine;
		}
		final fromKotlinDefine = ctx.definedValue("kotlin-version");
		if (fromKotlinDefine != null && fromKotlinDefine != "") {
			return fromKotlinDefine;
		}
		final fromEnv = readEnv("KOTLIN_STDLIB_VERSION");
		if (fromEnv != null && fromEnv != "") {
			return fromEnv;
		}
		final fromKotlinEnv = readEnv("KOTLIN_VERSION");
		if (fromKotlinEnv != null && fromKotlinEnv != "") {
			return fromKotlinEnv;
		}
		final kotlincDef = ctx.definedValue("package-kotlinc");
		final kotlincBin = (kotlincDef != null && kotlincDef != "") ? kotlincDef : "kotlinc";
		final probe = execCapture(kotlincBin, ["-version"]);
		final combined = probe.stdout + "\n" + probe.stderr;
		if (probe.exitCode == 0 && KOTLIN_VERSION_PATTERN.match(combined)) {
			return KOTLIN_VERSION_PATTERN.matched(1);
		}
		ctx.fatalError(
			"cannot resolve Kotlin stdlib version for Maven POM; pass -D kotlin-stdlib-version=<ver>, set KOTLIN_STDLIB_VERSION, or ensure '" + kotlincBin + " -version' succeeds",
			CompileContext.emptySpan()
		);
		return "";
	}

	static function readEnv(name:String):Null<String> {
		#if sys
		return Sys.getEnv(name);
		#elseif js
		return js.Syntax.code("typeof process !== 'undefined' && process.env ? (process.env[{0}] || null) : null", name);
		#else
		return null;
		#end
	}

	static function xmlEscape(value:String):String {
		var out = StringTools.replace(value, "&", "&amp;");
		out = StringTools.replace(out, "<", "&lt;");
		out = StringTools.replace(out, ">", "&gt;");
		return StringTools.replace(out, '"', "&quot;");
	}

	static function requiredTool(ctx:CompileContext, define:String, targetLabel:String, role:String):Null<String> {
		final value = ctx.definedValue(define);
		if (value != null && value != "") {
			return value;
		}
		ctx.fatalError(
			"package artifacts on the " + targetLabel + " require " + role + "; pass " + define + " <executable> or package-artifacts none",
			CompileContext.emptySpan()
		);
		return null;
	}

	static function copyStagedDependencies(ctx:CompileContext, stage:String):Void {
		final depDirs:Array<PackageDepDir> = [];
		final prefix = "package-dependency-dir-";
		for (d in ctx.defines) {
			if (StringTools.startsWith(d.key, prefix)) {
				depDirs.push({id: d.key.substr(prefix.length), dir: d.value});
			}
		}
		for (entry in depDirs) {
			final spec = ctx.definedValue("package-dependency-" + entry.id);
			if (spec == null || spec == "") {
				continue;
			}
			final at = spec.lastIndexOf("@");
			if (at <= 0) {
				continue;
			}
			final depName = spec.substring(0, at);
			if (!isSafeDepName(depName)) {
				ctx.fatalError(
					"invalid package dependency name '" + depName + "'; must not be absolute or contain path traversal segments",
					CompileContext.emptySpan()
				);
				continue;
			}
			final installed = haxe.io.Path.join([entry.dir, "npm"]);
			final src = pathExists(installed) ? installed : haxe.io.Path.join([entry.dir, "gen"]);
			copyTree(src, haxe.io.Path.join([stage, "node_modules", depName]));
		}
	}

	static final RELATIVE_TS_IMPORT = ~/from "(\.{1,2}\/[^"]+)\.ts"/g;

	static function stripTsImportExtensions(content:String):String {
		return RELATIVE_TS_IMPORT.replace(content, 'from "$1"');
	}

	static function rewriteTsSpecifiers(content:String):String {
		return ~/from "(\.\.?\/[^"]+)\.ts"/g.replace(content, 'from "$1.js"');
	}

	static function copyTree(src:String, dst:String):Void {
		if (!pathExists(src)) {
			return;
		}
		if (isDirectory(src)) {
			ensureDir(dst);
			for (entry in readDirectory(src)) {
				if (entry == "gen-tests" || entry == "target" || StringTools.startsWith(entry, ".package-")) {
					continue;
				}
				copyTree(haxe.io.Path.join([src, entry]), haxe.io.Path.join([dst, entry]));
			}
		} else {
			ensureDir(haxe.io.Path.directory(dst));
			if (StringTools.endsWith(dst, ".ts")) {
				saveText(dst, stripTsImportExtensions(readTextFile(src)));
			} else {
				saveBytes(dst, readBytes(src));
			}
		}
	}

	static function npmCompileSet(files:Array<EmittedFile>, excluded:Array<String>):Array<EmittedFile> {
		final excludedPaths:Array<String> = [];
		for (p in excluded) {
			if (excludedPaths.indexOf(p) < 0) {
				excludedPaths.push(p);
			}
		}
		final tsEntries:Array<EmittedFile> = [];
		for (entry in sortedTreeFiles(files)) {
			if (StringTools.endsWith(entry.path, ".ts")) {
				tsEntries.push(entry);
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			final snapshot = excludedPaths.copy();
			for (entry in tsEntries) {
				if (excludedPaths.indexOf(entry.path) >= 0) {
					continue;
				}
				for (ex in snapshot) {
					if (importsPath(entry.path, entry.content, ex)) {
						excludedPaths.push(entry.path);
						changed = true;
						break;
					}
				}
			}
		}
		final out:Array<EmittedFile> = [];
		for (entry in tsEntries) {
			if (excludedPaths.indexOf(entry.path) < 0) {
				out.push(entry);
			}
		}
		return out;
	}

	static final PACKAGE_TEST_IMPORT = ~/from "[^"]+\/test"/;

	static function importsPath(fromPath:String, content:String, targetPath:String):Bool {
		if (targetPath == "test.ts" || StringTools.endsWith(targetPath, "/test.ts")) {
			if (PACKAGE_TEST_IMPORT.match(content)) {
				return true;
			}
		}
		final spec = relativeSpecifier(haxe.io.Path.directory(fromPath), targetPath);
		if (content.indexOf('from "' + spec + '"') >= 0) {
			return true;
		}
		return StringTools.startsWith(spec, "../") && content.indexOf('from "./' + spec + '"') >= 0;
	}

	static function relativeSpecifier(fromDir:String, targetPath:String):String {
		final fromParts = fromDir == "" ? [] : fromDir.split("/");
		final toParts = targetPath.split("/");
		var common = 0;
		while (common < fromParts.length && common < toParts.length - 1 && fromParts[common] == toParts[common]) {
			common++;
		}
		final parts:Array<String> = [];
		var i = common;
		while (i < fromParts.length) {
			parts.push("..");
			i++;
		}
		var j = common;
		while (j < toParts.length) {
			parts.push(toParts[j]);
			j++;
		}
		final joined = parts.join("/");
		return StringTools.startsWith(joined, ".") ? joined : "./" + joined;
	}

	static final TSCONFIG = "{\n"
		+ '  "compilerOptions": {\n'
		+ '    "module": "nodenext",\n'
		+ '    "target": "es2022",\n'
		+ '    "declaration": true,\n'
		+ '    "outDir": "dist",\n'
		+ '    "rootDir": ".",\n'
		+ '    "skipLibCheck": true\n'
		+ "  },\n"
		+ '  "include": ["**/*"]\n'
		+ "}\n";

	static final HOST_DECLARATIONS = "// Ambient host declarations for the platform-module probes\n"
		+ "// (docs/specs/stdlib/17-platform-modules.md). The npm stage has\n"
		+ "// no @types package; these minimal shapes let the lowered\n"
		+ "// bodies typecheck while the runtime probes decide presence.\n"
		+ "declare const process: {\n"
		+ "    env: Record<string, string | undefined>;\n"
		+ "    argv: string[];\n"
		+ "    cwd(): string;\n"
		+ "} | undefined;\n"
		+ 'declare function require(id: "node:fs"): {\n'
		+ "    existsSync(path: string): boolean;\n"
		+ "    readFileSync(path: string, encoding: string): string;\n"
		+ "    writeFileSync(path: string, data: string, encoding: string): void;\n"
		+ "    appendFileSync(path: string, data: string, encoding: string): void;\n"
		+ "    mkdirSync(path: string, options: { recursive: boolean }): void;\n"
		+ "    statSync(path: string): { isDirectory(): boolean };\n"
		+ "    readdirSync(path: string): string[];\n"
		+ "};\n"
		+ 'declare function require(id: "node:child_process"): {\n'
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

	static function shellQuote(value:String):String {
		return "'" + StringTools.replace(value, "'", "'\\''") + "'";
	}

	static function runTool(ctx:CompileContext, label:String, command:String, args:Array<String>):Bool {
		final result = execCapture(command, args);
		if (result.exitCode != 0) {
			final output = result.stdout + result.stderr;
			ctx.fatalError(
				label + " failed with exit code " + Std.string(result.exitCode) + ":\n"
				+ command + " " + args.join(" ") + "\n" + output,
				CompileContext.emptySpan()
			);
			return false;
		}
		return true;
	}

	static function runPackageTsc(ctx:CompileContext, command:String, stage:String):Bool {
		final args = ["-p", stage];
		final result = execCapture(command, args);
		if (result.stdout.length > 0) {
			writeStdout(result.stdout);
		}
		if (result.stderr.length > 0) {
			writeStderr(result.stderr);
		}
		if (result.exitCode != 0) {
			ctx.fatalError(
				"package-tsc failed with exit code " + Std.string(result.exitCode) + ":\n"
				+ command + " " + args.join(" ") + "\n"
				+ result.stdout + result.stderr,
				CompileContext.emptySpan()
			);
			return false;
		}
		return true;
	}

	// ------------------------------------------------------------------
	// Cross-platform sys / js host helpers
	// ------------------------------------------------------------------

	static function execCapture(command:String, args:Array<String>):PackageToolResult {
		#if sys
		final configured = Sys.getEnv("TMPDIR");
		final tempRoot = (configured == null || configured == "") ? "/tmp" : configured;
		final nowMs = Std.string(Date.now().getTime());
		tempFileCounter = tempFileCounter + 1;
		var stamp = nowMs + "-" + Std.string(tempFileCounter);
		var outPath = haxe.io.Path.join([tempRoot, "package-tool-" + stamp + ".out"]);
		var errPath = haxe.io.Path.join([tempRoot, "package-tool-" + stamp + ".err"]);
		while (pathExists(outPath) || pathExists(errPath)) {
			tempFileCounter = tempFileCounter + 1;
			stamp = nowMs + "-" + Std.string(tempFileCounter);
			outPath = haxe.io.Path.join([tempRoot, "package-tool-" + stamp + ".out"]);
			errPath = haxe.io.Path.join([tempRoot, "package-tool-" + stamp + ".err"]);
		}
		final parts:Array<String> = [shellQuote(command)];
		for (arg in args) {
			parts.push(shellQuote(arg));
		}
		final line = parts.join(" ") + " > " + shellQuote(outPath) + " 2> " + shellQuote(errPath);
		var code = 1;
		var stdout = "";
		var stderr = "";
		try {
			code = Sys.command("/bin/sh", ["-c", line]);
			stdout = pathExists(outPath) ? readTextFile(outPath) : "";
			stderr = pathExists(errPath) ? readTextFile(errPath) : "";
		} catch (ex:Any) {
			if (pathExists(outPath)) {
				sys.FileSystem.deleteFile(outPath);
			}
			if (pathExists(errPath)) {
				sys.FileSystem.deleteFile(errPath);
			}
			return {exitCode: 1, stdout: stdout, stderr: Std.string(ex)};
		}
		if (pathExists(outPath)) {
			sys.FileSystem.deleteFile(outPath);
		}
		if (pathExists(errPath)) {
			sys.FileSystem.deleteFile(errPath);
		}
		return {exitCode: code, stdout: stdout, stderr: stderr};
		#elseif js
		final res:{status:Int, stdout:String, stderr:String} = js.Syntax.code("(function(cmd, argv) {
			const cp = require('node:child_process');
			const r = cp.spawnSync(cmd, argv, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
			const errMsg = r.error ? (String(r.error) + '\\n') : '';
			return {
				status: typeof r.status === 'number' ? r.status : 1,
				stdout: typeof r.stdout === 'string' ? r.stdout : '',
				stderr: (typeof r.stderr === 'string' ? r.stderr : '') + errMsg
			};
		})({0}, {1})", command, args);
		return {exitCode: res.status, stdout: res.stdout, stderr: res.stderr};
		#else
		return {exitCode: 1, stdout: "", stderr: "execCapture unavailable on this platform"};
		#end
	}

	static function writeStdout(text:String):Void {
		#if sys
		Sys.stdout().writeString(text);
		#elseif js
		js.Syntax.code("process.stdout.write({0})", text);
		#end
	}

	static function writeStderr(text:String):Void {
		#if sys
		Sys.stderr().writeString(text);
		#elseif js
		js.Syntax.code("process.stderr.write({0})", text);
		#end
	}

	static function pathExists(path:String):Bool {
		#if sys
		return sys.FileSystem.exists(path);
		#elseif js
		return js.Syntax.code("require('node:fs').existsSync({0})", path);
		#else
		return false;
		#end
	}

	static function isDirectory(path:String):Bool {
		#if sys
		return sys.FileSystem.exists(path) && sys.FileSystem.isDirectory(path);
		#elseif js
		return js.Syntax.code("(function(p) { try { return require('node:fs').statSync(p).isDirectory(); } catch (_) { return false; } })({0})", path);
		#else
		return false;
		#end
	}

	static function readDirectory(path:String):Array<String> {
		#if sys
		return sys.FileSystem.readDirectory(path);
		#elseif js
		return js.Syntax.code("require('node:fs').readdirSync({0})", path);
		#else
		return [];
		#end
	}

	static function ensureDir(path:String):Void {
		if (path == "" || path == ".") {
			return;
		}
		#if sys
		if (!sys.FileSystem.exists(path)) {
			sys.FileSystem.createDirectory(path);
		}
		#elseif js
		js.Syntax.code("require('node:fs').mkdirSync({0}, { recursive: true })", path);
		#end
	}

	static function readTextFile(path:String):String {
		#if sys
		return sys.io.File.getContent(path);
		#elseif js
		return js.Syntax.code("require('node:fs').readFileSync({0}, 'utf8')", path);
		#else
		return "";
		#end
	}

	static function saveText(path:String, content:String):Void {
		ensureDir(haxe.io.Path.directory(path));
		#if sys
		sys.io.File.saveContent(path, content);
		#elseif js
		js.Syntax.code("require('node:fs').writeFileSync({0}, {1}, 'utf8')", path, content);
		#end
	}

	static function readBytes(path:String):haxe.io.Bytes {
		#if sys
		return sys.io.File.getBytes(path);
		#elseif js
		final raw:js.lib.Uint8Array = js.Syntax.code("new Uint8Array(require('node:fs').readFileSync({0}))", path);
		return haxe.io.Bytes.ofData(raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength));
		#else
		return haxe.io.Bytes.alloc(0);
		#end
	}

	static function saveBytes(path:String, data:haxe.io.Bytes):Void {
		ensureDir(haxe.io.Path.directory(path));
		#if sys
		sys.io.File.saveBytes(path, data);
		#elseif js
		final buf = data.getData();
		js.Syntax.code("require('node:fs').writeFileSync({0}, Buffer.from({1}, 0, {2}))", path, buf, data.length);
		#end
	}

	static function walkFiles(dir:String):Array<String> {
		if (!pathExists(dir)) {
			return [];
		}
		return walkFilesInner(dir, "");
	}

	static function walkFilesInner(dir:String, prefix:String):Array<String> {
		final out:Array<String> = [];
		for (entry in readDirectory(dir)) {
			final full = haxe.io.Path.join([dir, entry]);
			final rel = prefix.length == 0 ? entry : prefix + "/" + entry;
			if (isDirectory(full)) {
				for (sub in walkFilesInner(full, rel)) {
					out.push(sub);
				}
			} else {
				out.push(rel);
			}
		}
		return out;
	}

	static function deleteTree(path:String):Void {
		if (!pathExists(path)) {
			return;
		}
		#if sys
		if (sys.FileSystem.isDirectory(path)) {
			for (entry in sys.FileSystem.readDirectory(path)) {
				deleteTree(haxe.io.Path.join([path, entry]));
			}
			sys.FileSystem.deleteDirectory(path);
		} else {
			sys.FileSystem.deleteFile(path);
		}
		#elseif js
		js.Syntax.code("require('node:fs').rmSync({0}, { recursive: true, force: true })", path);
		#end
	}

	// ------------------------------------------------------------------
	// Deterministic sorting and archive writers
	// ------------------------------------------------------------------

	static function sortStrings(arr:Array<String>):Void {
		var i = 1;
		while (i < arr.length) {
			final cur = arr[i];
			var j = i - 1;
			while (j >= 0 && arr[j] > cur) {
				arr[j + 1] = arr[j];
				j--;
			}
			arr[j + 1] = cur;
			i++;
		}
	}

	static function sortByteFiles(arr:Array<PackageByteFile>):Void {
		var i = 1;
		while (i < arr.length) {
			final cur = arr[i];
			var j = i - 1;
			while (j >= 0 && arr[j].name > cur.name) {
				arr[j + 1] = arr[j];
				j--;
			}
			arr[j + 1] = cur;
			i++;
		}
	}

	static function isAbsolutePath(path:String):Bool {
		if (path == null || path.length == 0) {
			return false;
		}
		if (StringTools.startsWith(path, "/")) {
			return true;
		}
		if (path.length >= 2 && path.charAt(1) == ":") {
			var c = path.charCodeAt(0);
			if ((c >= 65 && c <= 90) || (c >= 97 && c <= 122)) {
				return true;
			}
		}
		return false;
	}

	static function isSafeDepName(depName:String):Bool {
		if (depName == null || depName.length == 0) {
			return false;
		}
		if (depName.indexOf("\\") >= 0) {
			return false;
		}
		if (isAbsolutePath(depName)) {
			return false;
		}
		var norm = ModulePathResolver.normalizePath(depName);
		if (norm == "." || norm == ".." || StringTools.startsWith(norm, "../") || norm.indexOf("/../") >= 0 || StringTools.endsWith(norm, "/..")) {
			return false;
		}
		if (isAbsolutePath(norm)) {
			return false;
		}
		return true;
	}

	static function sortedTreeFiles(files:Array<EmittedFile>):Array<EmittedFile> {
		final out:Array<EmittedFile> = [];
		for (f in files) {
			if (f.path == null || f.path.length == 0 || f.path.indexOf("\\") >= 0 || isAbsolutePath(f.path)) {
				continue;
			}
			final norm = ModulePathResolver.normalizePath(f.path);
			if (norm == "." || norm == ".." || StringTools.startsWith(norm, "../") || norm.indexOf("/../") >= 0 || StringTools.endsWith(norm, "/..") || isAbsolutePath(norm)) {
				continue;
			}
			out.push(f);
		}
		var i = 1;
		while (i < out.length) {
			final cur = out[i];
			var j = i - 1;
			while (j >= 0 && out[j].path > cur.path) {
				out[j + 1] = out[j];
				j--;
			}
			out[j + 1] = cur;
			i++;
		}
		return out;
	}

	static function recordedByteEntries(files:Array<EmittedFile>):Array<PackageByteFile> {
		final out:Array<PackageByteFile> = [];
		for (entry in sortedTreeFiles(files)) {
			out.push({name: entry.path, data: haxe.io.Bytes.ofString(entry.content)});
		}
		return out;
	}

	static function tarFromEntries(prefix:String, files:Array<PackageByteFile>):BirResult<haxe.io.Bytes, String> {
		final out = new haxe.io.BytesOutput();
		for (file in files) {
			switch (writeTarMember(out, prefix + file.name, file.data)) {
				case Err(msg):
					return Err(msg);
				case Ok(_):
			}
		}
		var i = 0;
		while (i < 2 * 512) {
			out.writeByte(0);
			i++;
		}
		return Ok(out.getBytes());
	}

	static function splitTarName(full:String):BirResult<PackageTarNameSplit, String> {
		final fullBytes = haxe.io.Bytes.ofString(full);
		if (fullBytes.length <= 100) {
			return Ok({name: fullBytes, prefix: haxe.io.Bytes.alloc(0)});
		}
		var index = fullBytes.length - 100;
		if (index < 0) {
			index = 0;
		}
		while (index < fullBytes.length) {
			if (fullBytes.get(index) == 0x2F && index <= 155) {
				final nameLen = fullBytes.length - index - 1;
				if (nameLen <= 100) {
					return Ok({
						name: fullBytes.sub(index + 1, nameLen),
						prefix: fullBytes.sub(0, index)
					});
				}
			}
			index++;
		}
		return Err("tar member path needs a split point within UTF-8 ustar limits: " + full);
	}

	static function writeTarMember(out:haxe.io.BytesOutput, name:String, data:haxe.io.Bytes):BirResult<Bool, String> {
		final split = switch (splitTarName(name)) {
			case Err(msg):
				return Err(msg);
			case Ok(value):
				value;
		};
		final header = haxe.io.Bytes.alloc(512);
		putBytes(header, 0, 100, split.name);
		putString(header, 100, 8, tarOctal(420 & 0x1FF, 7));
		putString(header, 108, 8, tarOctal(0, 7));
		putString(header, 116, 8, tarOctal(0, 7));
		putString(header, 124, 12, tarOctal(data.length, 11));
		putString(header, 136, 12, tarOctal(0, 11));
		var i = 0;
		while (i < 8) {
			header.set(148 + i, 0x20);
			i++;
		}
		header.set(156, "0".charCodeAt(0));
		putString(header, 257, 6, "ustar");
		putString(header, 263, 2, "00");
		putBytes(header, 345, 155, split.prefix);
		var sum = 0;
		i = 0;
		while (i < 512) {
			sum += header.get(i);
			i++;
		}
		putString(header, 148, 6, tarOctal(sum, 6));
		header.set(154, 0);
		header.set(155, 0x20);
		out.writeFullBytes(header, 0, 512);
		out.writeFullBytes(data, 0, data.length);
		final pad = (512 - data.length % 512) % 512;
		i = 0;
		while (i < pad) {
			out.writeByte(0);
			i++;
		}
		return Ok(true);
	}

	static function putBytes(target:haxe.io.Bytes, offset:Int, length:Int, value:haxe.io.Bytes):Void {
		final count = value.length < length ? value.length : length;
		var index = 0;
		while (index < count) {
			target.set(offset + index, value.get(index));
			index++;
		}
	}

	static function putString(target:haxe.io.Bytes, offset:Int, length:Int, value:String):Void {
		putBytes(target, offset, length, haxe.io.Bytes.ofString(value));
	}

	static function tarOctal(num:Int, len:Int):String {
		if (num == 0) {
			return StringTools.lpad("0", "0", len);
		}
		var out = "";
		var rest = num;
		while (rest != 0) {
			out = Std.string(rest & 7) + out;
			rest = rest >>> 3;
		}
		return StringTools.lpad(out, "0", len);
	}

	static function gzipBytes(input:haxe.io.Bytes):BirResult<haxe.io.Bytes, String> {
		#if sys
		final zlib = haxe.zip.Compress.run(input, 9);
		if (zlib.length < 6) {
			return Err("compressed stream shorter than zlib framing (" + Std.string(zlib.length) + " bytes)");
		}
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
		return Ok(out.getBytes());
		#elseif js
		final raw:js.lib.Uint8Array = js.Syntax.code("(function(data, len) {
			const zlib = require('node:zlib');
			const gz = zlib.gzipSync(Buffer.from(data, 0, len), { level: 9 });
			gz[4] = 0; gz[5] = 0; gz[6] = 0; gz[7] = 0;
			gz[8] = 0;
			gz[9] = 3;
			return new Uint8Array(gz.buffer, gz.byteOffset, gz.byteLength);
		})({0}, {1})", input.getData(), input.length);
		return Ok(haxe.io.Bytes.ofData(raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength)));
		#else
		return Err("gzipBytes unavailable on this platform");
		#end
	}

	static function zipFromEntries(files:Array<PackageByteFile>):haxe.io.Bytes {
		final fixedDate = new Date(2020, 5, 1, 12, 0, 0);
		final list = new haxe.ds.List<haxe.zip.Entry>();
		for (file in files) {
			final zipEntry:haxe.zip.Entry = {
				fileName: file.name,
				fileSize: file.data.length,
				fileTime: fixedDate,
				crc32: haxe.crypto.Crc32.make(file.data),
				data: file.data,
				dataSize: file.data.length,
				compressed: false
			};
			list.add(zipEntry);
		}
		final out = new haxe.io.BytesOutput();
		new haxe.zip.Writer(out).write(list);
		return out.getBytes();
	}

	static function artifactDirectory(outputDir:String):String {
		var normalized = StringTools.replace(outputDir, "\\", "/");
		while (normalized.length > 1 && StringTools.endsWith(normalized, "/")) {
			if (normalized.length == 3 && normalized.charAt(1) == ":") {
				break;
			}
			normalized = normalized.substring(0, normalized.length - 1);
		}
		if (normalized == "/" || (normalized.length == 3 && normalized.charAt(1) == ":" && normalized.charAt(2) == "/")) {
			return normalized;
		}
		final idx = normalized.lastIndexOf("/");
		if (idx < 0) {
			return ".";
		}
		if (idx == 0) {
			return "/";
		}
		if (idx == 2 && normalized.charAt(1) == ":") {
			return normalized.substring(0, 3);
		}
		return normalized.substring(0, idx);
	}
}

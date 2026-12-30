package driver;

#if js
import driver.ChildEvidence.ChildEnvironment;
import driver.ChildEvidence.ChildEvidenceError;
import js.Syntax;
#end
import driver.Host.HostResult;

/** Host entry for the driver package. Configuration and command arguments are
    computed by Config and Plan; this class executes target toolchains. */
class Main {
    /** Registry metadata parameters of one pack run; null when the pack writes no tree. */
    static var packRegistry:Null<RegistryMetadata.PackRegistryConfig> = null;

    // ------------------------------------------------------------------
    // Host operations
    // ------------------------------------------------------------------

    static function exists(path:String):Bool {
        return Host.exists(path);
    }

    static function readText(path:String):String {
        return Host.readText(path);
    }

    static function makeDirs(path:String):Void {
        Host.makeDirs(path);
    }

    /** Removes the file or symbolic link at the path and fails the run when the removal fails; a missing path is not a failure. */
    static function deleteFile(path:String):Void {
        try {
            Host.deleteFile(path);
        } catch (e:std.FsException) {
            if (!Host.isNotFound(e.error)) fail('cannot delete $path: ${e.message}');
        }
    }

    /** Removes a directory tree, or the symbolic link or file at the path, and fails the run when the removal fails; a missing path is not a failure. */
    static function deleteTree(path:String):Void {
        var linkOrFile = false;
        try {
            Host.deleteTree(path);
        } catch (e:std.FsException) {
            if (Host.isNotDirectory(e.error)) {
                linkOrFile = true;
            } else if (!Host.isNotFound(e.error)) {
                fail('cannot delete $path: ${e.message}');
            }
        }
        if (linkOrFile) deleteFile(path);
    }

    static function joinPath(a:String, b:String):String {
        return Host.join(a, b);
    }

    static function resolveAgainst(base:String, rel:String):String {
        return Host.resolve(base, rel);
    }

    static function print(s:String):Void {
        Host.outputLine(s);
    }

    static function printErr(s:String):Void {
        Host.printError(s);
    }

    static function exit(code:Int):Void {
        Host.exit(code);
    }

    static function fail(message:String):Void {
        printErr("Error: " + message);
        exit(1);
    }

    /** The regular files under one directory, relative to it, sorted. */
    static function walkFiles(dir:String, suffix:String):Array<String> {
        final out:Array<String> = [];
        walkFilesInner(dir, "", suffix, out);
        var i = 1;
        while (i < out.length) {
            final value = out[i];
            var j = i;
            while (j > 0 && out[j - 1] > value) {
                out[j] = out[j - 1];
                j--;
            }
            out[j] = value;
            i++;
        }
        return out;
    }

    static function walkFilesInner(dir:String, prefix:String, suffix:String, out:Array<String>):Void {
        final listDir = prefix.length == 0 ? dir : joinPath(dir, prefix);
        if (!exists(listDir)) {
            return;
        }
        final entries = Host.readDir(listDir);
        for (entry in entries) {
            final full = prefix.length == 0 ? entry : prefix + "/" + entry;
            final absolute = joinPath(dir, full);
            final isDir = Host.isDirectory(absolute);
            if (isDir) {
                walkFilesInner(dir, full, suffix, out);
            } else if (StringTools.endsWith(full, suffix)) {
                out.push(full);
            }
        }
    }

    /**
        One command through the host shell API. Output is captured and
        returned with the exit code; the caller decides what to show.
    **/
    static function runCommand(cmd:String, args:Array<String>, cwd:String, envExtra:Array<EnvVar>):HostResult {
        return Host.run(cmd, args, cwd, envExtra);
    }

    // ------------------------------------------------------------------
    // The project file
    // ------------------------------------------------------------------

    static function loadProject(projectPath:String):Project {
        if (!exists(projectPath)) {
            fail('project file not found: $projectPath (pass --project <file>)');
        }
        final root = Host.dirname(Host.resolve(Host.cwd(), projectPath));
        var projectText:String = "";
        try {
            projectText = Main.readText(projectPath);
        } catch (e:std.FsException) {
            throw new DriverException(InvalidConfig(
                'project file read error: ${e.message}'));
        }
        var parsed:Null<Project> = null;
        try {
            parsed = Config.parse(projectText, projectPath, root);
        } catch (error:DriverException) {
            fail(Diagnostic.describe(error.fault));
        }
        if (parsed == null) throw new DriverException(InvalidConfig('project file could not be read: $projectPath'));
        return parsed;
    }

    // ------------------------------------------------------------------
    // Derivation
    // ------------------------------------------------------------------

    /**
        The derived paths resolve against the project root (the
        driver's working directory is unused): a driver compiled in one checkout
        runs a project file that names another (the generation step
        already runs there, through the step command's working
        directory), so every consumer of these paths agrees on where
        the trees live.
    **/
    static function genDir(project:Project, bundle:BundleSpec):String {
        return resolveAgainst(project.root, joinPath(joinPath(project.outRoot, bundle.id), "gen"));
    }

    static function genTestsDir(project:Project, bundle:BundleSpec):String {
        return resolveAgainst(project.root, joinPath(joinPath(project.outRoot, bundle.id), "gen-tests"));
    }

    static function buildDir(project:Project, bundle:BundleSpec):String {
        return resolveAgainst(project.root, joinPath(joinPath(project.outRoot, bundle.id), "build"));
    }

    static function resultsPath(project:Project, bundle:BundleSpec):String {
        return resolveAgainst(project.root, joinPath(project.resultsDir, bundle.id + ".jsonl"));
    }

    /**
        The publication arguments with the {maven} and {version} placeholders
        replaced by the bundle's Maven directory and package version.
    **/
    static function publicationArguments(args:Array<String>, mavenDir:String, version:String):Array<String> {
        return [for (arg in args) publicationValue(arg, mavenDir, version)];
    }

    static function publicationValue(value:String, mavenDir:String, version:String):String {
        final withMaven = StringTools.replace(value, "{maven}", mavenDir);
        return StringTools.replace(withMaven, "{version}", version);
    }

    static function dependencyDefines(project:Project, bundle:BundleSpec, pack:Bool):Array<String> {
        final defs:Array<String> = [];
        if (bundle.dependsOn.length == 0) return defs;
        // A packed artifact is installed from the registry, so a path
        // dependency becomes a versioned one at pack time. Local
        // generation keeps the bundle's mode.
        final dependencyMode = pack && bundle.dependencyMode == "path" ? "registry" : bundle.dependencyMode;
        if (dependencyMode != "registry") {
            defs.push("package-dependency-mode=" + dependencyMode);
        }
        // Each dependency's registry-side name and version, so the
        // compiler writes them into the manifest it generates.
        for (depId in bundle.dependsOn) {
            final depIndex = dependencyIndex(project, depId);
            if (depIndex < 0) continue;
            final dep = project.bundles[depIndex];
            if (dep.packageName == "" || dep.packageVersion == "") {
                continue;
            }
            // A packed artifact is installed from the registry, where the
            // crate is published under its package name; local generation
            // links the generated crate name.
            final declared = pack ? dep.packageName : packageNameOf(dep);
            final ecosystem = declared != "" ? declared : Config.ecosystemName(bundle.target, dep.packageName,
                dep.packageNpmName, dep.packageCargoName, dep.packagePubName, dep.packageMavenName);
            defs.push('package-dependency-' + depId + '=' + ecosystem + '@' + dep.packageVersion);
            defs.push('package-dependency-dir-' + depId + '='
                + resolveAgainst(project.root, joinPath(project.outRoot, dep.id)));
            for (entry in bundle.dependencyPaths) {
                if (entry.id == depId) {
                    defs.push('package-dependency-path-' + depId + '=' + entry.path);
                }
            }
            if (dep.packageMavenGroup != "") {
                defs.push('package-dependency-group-' + depId + '=' + dep.packageMavenGroup);
            }
            if (dep.packageSwiftUrl != "") {
                defs.push('package-dependency-swift-url-' + depId + '=' + dep.packageSwiftUrl);
            }
            if (dep.packageSwiftPath != "") {
                defs.push('package-dependency-swift-path-' + depId + '=' + dep.packageSwiftPath);
            }
        }
        return defs;
    }

    static function genArgs(project:Project, bundle:BundleSpec, pack:Bool, noCompileCheck:Bool = false):Array<String> {
        final packageTsc = pack && !noCompileCheck && bundle.target == "ts" ? resolvePackTool("BORING_PACKAGE_TSC", "tsc", bundle) : null;
        final packageKotlinc = pack && !noCompileCheck && bundle.target == "kotlin" && bundle.mavenPublication == null && !bundle.kmpPublication
            ? resolvePackTool("BORING_PACKAGE_KOTLINC", "kotlinc", bundle) : null;
        final args = Plan.genArgs(project, bundle, pack, genDir(project, bundle), genTestsDir(project, bundle), packageTsc, packageKotlinc,
            discoverSourceTypes(project, bundle.sourceSet), noCompileCheck);
        args.push("-D");
        args.push("package-modules-file=" + moduleManifestPath(project, bundle));
        if (bundle.dependsOn.length > 0) {
            args.push("-D");
            args.push("package-dependency-file=" + writeDependencyFile(project, bundle));
            for (def in dependencyDefines(project, bundle, pack)) {
                args.push("-D");
                args.push(def);
            }
        }
        return args;
    }

    static function packageNameOf(bundle:BundleSpec):String {
        var index = 0;
        while (index < bundle.haxeArgs.length) {
            final arg = bundle.haxeArgs[index];
            if (arg == "-D" && index + 1 < bundle.haxeArgs.length) {
                final value = bundle.haxeArgs[index + 1];
                if (StringTools.startsWith(value, "package-name=")) {
                    return value.substr("package-name=".length);
                }
                index += 2;
                continue;
            }
            if (StringTools.startsWith(arg, "-Dpackage-name=")) {
                return arg.substr("-Dpackage-name=".length);
            }
            index++;
        }
        return "";
    }

    /** Ascending order by string comparison. The comparator form of
        Array.sort is not in the translated subset, so the permutation is
        spelled as an insertion sort. **/
    static function sortStrings(values:Array<String>):Void {
        var i = 1;
        while (i < values.length) {
            final value = values[i];
            var j = i - 1;
            while (j >= 0 && compareStrings(values[j], value) > 0) {
                values[j + 1] = values[j];
                j -= 1;
            }
            values[j + 1] = value;
            i += 1;
        }
    }

    /** Ascending code-unit order. Reflect.compare is not in the translated
        subset, so the comparison walks the code units directly. **/
    static function compareStrings(a:String, b:String):Int {
        var i = 0;
        while (i < a.length && i < b.length) {
            final ca = a.charCodeAt(i);
            final cb = b.charCodeAt(i);
            if (ca != cb) return ca < cb ? -1 : 1;
            i += 1;
        }
        if (a.length == b.length) return 0;
        return a.length < b.length ? -1 : 1;
    }

    static function moduleManifestPath(project:Project, bundle:BundleSpec):String {
        return resolveAgainst(project.root, joinPath(joinPath(project.outRoot, bundle.id), "modules.txt"));
    }

    static function dependencyFilePath(project:Project, bundle:BundleSpec):String {
        return resolveAgainst(project.root, joinPath(joinPath(project.outRoot, bundle.id), "dependencies.tsv"));
    }

    /** The index of the named bundle, or -1 when absent. Config validation
        rejects unknown names before generation starts, so no fault is raised
        here; a module that both parses arguments and raises a fault gains a
        synthetic fault variant, which would make every matching switch over
        the shared fault enum non-total in the translated code. **/
    static function dependencyIndex(project:Project, id:String):Int {
        for (i in 0...project.bundles.length) {
            if (project.bundles[i].id == id) return i;
        }
        return -1;
    }

    /** Writes <module> TAB <package name> for every module the dependencies provide. **/
    static function writeDependencyFile(project:Project, bundle:BundleSpec):String {
        final path = dependencyFilePath(project, bundle);
        final lines:Array<String> = [];
        for (depId in bundle.dependsOn) {
            final depIndex = dependencyIndex(project, depId);
            if (depIndex < 0) continue;
            final dep = project.bundles[depIndex];
            final manifest = moduleManifestPath(project, dep);
            if (!exists(manifest)) {
                fail('bundle "${bundle.id}": dependsOn "${depId}" has no module manifest; run gen for "${depId}" first');
            }
            for (line in Host.readText(manifest).split("\n")) {
                final module = StringTools.trim(line);
                if (module == "") continue;
                lines.push(module + "\t" + dep.packageName);
            }
        }
        sortStrings(lines);
        Host.writeText(path, lines.length == 0 ? "" : lines.join("\n") + "\n");
        return path;
    }

    /** Records the modules a generated tree provides for dependants. **/
    static function writeModuleManifest(project:Project, bundle:BundleSpec, root:String):Void {
        final modules:Array<String> = [];
        collectModules(root, "", modules);
        sortStrings(modules);
        Host.writeText(moduleManifestPath(project, bundle), modules.length == 0 ? "" : modules.join("\n") + "\n");
    }

    static function collectModules(root:String, dir:String, out:Array<String>):Void {
        final base = dir == "" ? root : joinPath(root, dir);
        for (entry in Host.readDir(base)) {
            final relative = dir == "" ? entry : dir + "/" + entry;
            if (Host.isDirectory(joinPath(root, relative))) {
                collectModules(root, relative, out);
                continue;
            }
            final dot = relative.lastIndexOf(".");
            if (dot < 0) continue;
            final extension = relative.substr(dot + 1);
            if (["ts", "rs", "kt", "swift", "dart", "hx"].indexOf(extension) < 0) continue;
            var module = relative.substr(0, dot).split("/").join(".");
            if (extension == "rs") {
                if (StringTools.startsWith(module, "src.")) module = module.substr(4);
                if (module == "lib" || module == "main" || module == "mod" || StringTools.endsWith(module, ".mod")) continue;
                if (module == "runtime" || StringTools.startsWith(module, "runtime.")) continue;
                final lastDot = module.lastIndexOf(".");
                if (lastDot >= 0) {
                    module = module.substr(0, lastDot + 1) + snakeToPascal(module.substr(lastDot + 1));
                } else {
                    module = snakeToPascal(module);
                }
            } else if (extension == "dart") {
                if (StringTools.startsWith(module, "lib.")) module = module.substr(4);
                if (module == "runtime" || StringTools.startsWith(module, "runtime.")) continue;
                final lastDot = module.lastIndexOf(".");
                if (lastDot >= 0) {
                    module = module.substr(0, lastDot + 1) + snakeToPascal(module.substr(lastDot + 1));
                } else {
                    module = snakeToPascal(module);
                }
            }
            // The runtime module is emitted by every bundle; a dependant
            // imports its own runtime; the dependency's runtime is not imported.
            if (module == "runtime" || module == "runtime.test") continue;
            out.push(module);
        }
    }

    static function snakeToPascal(name:String):String {
        final parts = name.split("_");
        final out = new StringBuf();
        for (part in parts) {
            if (part.length == 0) continue;
            out.add(part.charAt(0).toUpperCase());
            if (part.length > 1) out.add(part.substr(1));
        }
        return out.toString();
    }

    static function discoverSourceTypes(project:Project, setName:String):Array<String> {
        final selected = Plan.sourceSet(project, setName);
        if (selected == null) return [];
        final found:Array<String> = [];
        for (rule in selected.discover) {
            for (pack in rule.packages) {
                final directory = resolveAgainst(project.root, joinPath(rule.root, pack.split(".").join("/")));
                if (!exists(directory) || !Host.isDirectory(directory)) {
                    fail('source set "$setName": discover directory does not exist: $directory');
                    return [];
                }
                final entries:Array<String> = [];
                for (entry in Host.readDir(directory)) {
                    if (!Host.isDirectory(joinPath(directory, entry))) entries.push(entry);
                }
                final matches = Plan.discoverTypes(pack, rule.suffix, entries);
                if (matches.length == 0) {
                    fail('source set "$setName": no modules ending in "${rule.suffix}" under $directory');
                    return [];
                }
                for (typePath in matches) found.push(typePath);
            }
        }
        return Plan.sortedUnique(Config.applyExcludeTypes(found, selected.excludeTypes));
    }

    static function actionRoots(project:Project, setName:String, outputPath:String):Void {
        final selected = Plan.sourceSet(project, setName);
        if (selected == null) {
            fail('unknown source set "$setName"');
            return;
        }
        final output = resolveAgainst(project.root, outputPath);
        makeDirs(Host.dirname(output));
        final contents = Plan.rootsContents(selected, discoverSourceTypes(project, setName));
        var suffix = 0;
        var temporary = output + ".tmp-" + suffix;
        while (exists(temporary)) {
            suffix++;
            temporary = output + ".tmp-" + suffix;
        }
        Host.writeText(temporary, contents);
        Host.rename(temporary, output);
        print('[roots] $setName -> $output');
    }

    /**
        The host compiler one compiled target packs through, from the
        environment or from `PATH` (spec 59).
    **/
    static function resolvePackTool(envVar:String, name:String, bundle:BundleSpec):String {
        final configured = Host.env(envVar);
        final fromEnv:String = configured == null ? "" : configured;
        if (fromEnv.length > 0) {
            return fromEnv;
        }
        final pathValue = Host.env("PATH");
        for (dir in (pathValue == null ? "" : pathValue).split(":")) {
            if (dir.length == 0) {
                continue;
            }
            final candidate = joinPath(dir, name);
            if (exists(candidate)) {
                return candidate;
            }
        }
        fail('bundle "${bundle.id}": pack on the ${bundle.target} target needs $name; set $envVar or put $name on PATH');
        return "";
    }

    // ------------------------------------------------------------------
    // Actions
    // ------------------------------------------------------------------

    static function step(project:Project, bundle:BundleSpec, action:String, stepName:String, cmd:String, args:Array<String>, env:Array<EnvVar>, cwd:Null<String>):Null<BundleStepFailure> {
        final workDir = cwd == null ? project.root : cwd;
        print('  $ ' + cmd + " " + args.join(" "));
        #if js
        if (ChildEvidence.enabled()) {
            // The captured spawn requests buffer output and retains the raw
            // streams; the text below is a decoded copy for the console
            // tail, which stays identical to the uncaptured presentation.
            try {
                final execution = ChildEvidence.execute({bundle: bundle.id, action: action, step: stepName}, cmd, args, workDir, declaredOverrides(env));
                if (!execution.succeeded()) {
                    reportStepFailure(bundle.id, action, stepName, cmd, args, execution.combinedText(), execution.reportedCode());
                    return new BundleStepFailure(bundle.id, action, stepName, cmd, args, execution.combinedText(), execution.reportedCode());
                }
            } catch (problem:ChildEvidenceError) {
                reportEvidenceFailure(problem);
            }
            return null;
        }
        #end
        final result = runCommand(cmd, args, workDir, env);
        if (result.code != 0) {
            reportStepFailure(bundle.id, action, stepName, cmd, args, result.output, result.code);
            return new BundleStepFailure(bundle.id, action, stepName, cmd, args, result.output, result.code);
        }
        return null;
    }

    #if js
    /**
        The declared environment override form of the project step, translated
        at this boundary into the typed form the capture module takes. The
        module never sees the untyped bag.
    **/
    static function declaredOverrides(env:Array<EnvVar>):ChildEnvironment {
        var environment = ChildEnvironment.inherited();
        for (entry in env) {
            environment = environment.withOverride(entry.key, entry.value);
        }
        return environment;
    }
    #end

    #if js
    /** The failure the driver reports when evidence capture itself fails. */
    static function reportEvidenceFailure(problem:ChildEvidenceError):Void {
        printErr("Error: child evidence: " + problem.message);
        if (problem.detail.length > 0) {
            printErr("  detail: " + problem.detail);
        }
        exit(1);
    }
    #end

    /** The failure tail the driver has always shown for a failed step. */
    static function reportStepFailure(bundleId:String, action:String, stepName:String, cmd:String, args:Array<String>, output:String, code:Int):Void {
        printErr('Error: bundle "$bundleId", action "$action", step "$stepName" failed with exit code $code.');
        printErr('  command: $cmd ${args.join(" ")}');
        printErr("  --- output (tail) ---");
        final lines = output.split("\n");
        final tail = lines.length > 40 ? lines.slice(lines.length - 40) : lines;
        for (line in tail) {
            printErr("  " + line);
        }
    }

    static function selectBundles(project:Project, ids:Array<String>):Array<BundleSpec> {
        final out:Array<BundleSpec> = [];
        for (id in ids) {
            var found = false;
            for (bundle in project.bundles) {
                if (bundle.id == id) {
                    out.push(bundle);
                    found = true;
                    break;
                }
            }
            if (!found) {
                final known:Array<String> = [];
                for (bundle in project.bundles) known.push(bundle.id);
                fail('unknown bundle id "$id"; this project declares ${known.join(", ")}');
            }
        }
        return orderByDependency(out);
    }

    /** The selection in dependency order. A bundle is emitted only after
        every dependency it declares and that this selection includes has been
        emitted, so a caller may name the bundles in any order. Dependencies
        outside the selection are assumed to be generated already. **/
    static function orderByDependency(selected:Array<BundleSpec>):Array<BundleSpec> {
        final ordered:Array<BundleSpec> = [];
        final placed:Array<String> = [];
        var remaining = selected.length;
        while (remaining > 0) {
            var pickedIndex = -1;
            for (i in 0...selected.length) {
                final bundle = selected[i];
                if (placed.indexOf(bundle.id) >= 0) continue;
                var ready = true;
                for (dep in bundle.dependsOn) {
                    if (placed.indexOf(dep) < 0 && containsBundle(selected, dep)) ready = false;
                }
                if (ready) {
                    pickedIndex = i;
                    break;
                }
            }
            if (pickedIndex < 0) {
                // Config validation rejects cycles, so this only guards the
                // walk itself: keep the requested order for what is left.
                for (bundle in selected) {
                    if (placed.indexOf(bundle.id) < 0) {
                        ordered.push(bundle);
                        placed.push(bundle.id);
                    }
                }
                return ordered;
            }
            ordered.push(selected[pickedIndex]);
            placed.push(selected[pickedIndex].id);
            remaining -= 1;
        }
        return ordered;
    }

    static function containsBundle(list:Array<BundleSpec>, id:String):Bool {
        for (item in list) if (item.id == id) return true;
        return false;
    }


    /**
        The Gradle project that produces the Kotlin Multiplatform publication of
        a kmpPublication bundle. The flake installs it beside the driver and the
        wrapper exports its path; the path is read-only, so the step redirects
        every Gradle output under the bundle's outRoot directory.
    **/
    static function isPublicationProject(path:String):Bool {
        return path.length > 0 && exists(path) && Host.isDirectory(path);
    }

    static function publicationProject():String {
        // The driver package installs the project and its wrapper exports this
        // path, so a published driver always finds its own copy. A driver run
        // outside its wrapper falls back to the flake source tree a caller
        // exports, then to the haxelib checkout a tiqian devShell stages beside
        // its project file.
        final configured = Host.env("BORING_PUBLICATION_PROJECT");
        if (configured != null) {
            final value:String = configured;
            if (isPublicationProject(value)) return value;
        }
        final source = Host.env("BORING_SOURCE");
        if (source != null) {
            final fromSource = joinPath(joinPath(source, "tools"), "kotlin-publication");
            if (isPublicationProject(fromSource)) return fromSource;
        }
        final fromHaxelib = joinPath(joinPath(joinPath(Host.cwd(), ".haxelib"), "boring"), joinPath(joinPath("git", "tools"), "kotlin-publication"));
        if (isPublicationProject(fromHaxelib)) return fromHaxelib;
        fail("bundle driver: kmpPublication found no publication project; tried BORING_PUBLICATION_PROJECT, $BORING_SOURCE/tools/kotlin-publication and <cwd>/.haxelib/boring/git/tools/kotlin-publication");
        return "";
    }

    /**
        How many times one kmpPublication step runs before its failure is final.
        A release runner starts with an empty Gradle home, so the first
        invocation resolves the Kotlin plugin and the Android Gradle plugin from
        the network. Gradle reports a repository it could not reach with the
        same "was not found in any of the following sources" text it uses for a
        missing artifact, and that aborted a release whose staging run of the
        identical project had passed on another runner minutes earlier.
    **/
    static final PUBLICATION_ATTEMPTS = 3;

    /** Pause between two publication attempts, long enough for a transient
        repository failure to clear before the same metadata is requested again. */
    static final PUBLICATION_RETRY_DELAY_MS = 5000;

    /** The Gradle output that names a repository resolution failure. Gradle
        prints these strings for an unreachable, a forbidden and a missing
        artifact alike, which is the only distinction the driver can make. */
    static final REPOSITORY_FAILURE_MARKERS = [
        "was not found in any of the following sources",
        "Could not resolve plugin artifact",
        "Could not resolve all dependencies",
        "Could not resolve all files",
        "Could not resolve all artifacts",
        "Could not GET ",
        "Could not HEAD "
    ];

    static function isRepositoryResolutionFailure(output:String):Bool {
        for (marker in REPOSITORY_FAILURE_MARKERS) {
            if (output.indexOf(marker) >= 0) return true;
        }
        return false;
    }

    /** A synchronous pause between attempts. The publication step runs on the
        JavaScript driver, where Atomics.wait is the only blocking sleep. */
    static function sleepMs(ms:Int):Void {
        #if js
        Syntax.code("Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, {0})", ms);
        #end
    }

    /**
        One publication attempt that returns the command result and leaves
        failure reporting to publishKotlinBundle, which retries a repository
        failure before it becomes the step's final outcome. Mirrors step()'s
        child evidence path.
    **/
    static function runPublicationAttempt(bundle:BundleSpec, cmd:String, args:Array<String>, cwd:String):HostResult {
        #if js
        if (ChildEvidence.enabled()) {
            try {
                final execution = ChildEvidence.execute({bundle: bundle.id, action: "pack", step: "kmpPublication"}, cmd, args, cwd, ChildEnvironment.inherited());
                return {code: execution.reportedCode(), output: execution.combinedText()};
            } catch (problem:ChildEvidenceError) {
                reportEvidenceFailure(problem);
                return {code: 0, output: ""};
            }
        }
        #end
        return runCommand(cmd, args, cwd, []);
    }

    /**
        The built-in Kotlin Multiplatform publication of one pack run: the same
        <outRoot>/<id>/maven directory the bundled command used, filled by the
        publication project that ships with the driver (bundle driver spec 59).

        Every attempt starts from a fresh copy of the installed project and an
        empty bundle Maven directory, so a retried attempt cannot publish from
        the previous attempt's half-written tree. A resolution failure keeps
        the step's standard report only after the last attempt.
    **/
    static function publishKotlinBundle(project:Project, bundle:BundleSpec):Null<BundleStepFailure> {
        final bundleRoot = joinPath(resolveAgainst(project.root, project.outRoot), bundle.id);
        final mavenDir = joinPath(bundleRoot, "maven");
        final projectDir = publicationProject();
        final sourceWrapper = joinPath(projectDir, "gradlew");
        if (!exists(sourceWrapper)) {
            fail('bundle "${bundle.id}": the publication project has no gradlew: $sourceWrapper');
        }
        // Gradle 9 refuses to configure a project whose root directory cannot
        // be written (it writes build/reports/problems there), so the installed
        // project is copied per run. The installed tree stays the source of
        // record and is never written; every output lives under outRoot.
        final workDir = joinPath(bundleRoot, "gradle");
        final runDir = joinPath(workDir, "project");
        final wrapper = joinPath(runDir, "gradlew");
        final buildDir = joinPath(workDir, "build");
        final cacheDir = joinPath(workDir, "project-cache");
        final args:Array<String> = [
            "-p", runDir,
            "publishToMavenLocal",
            "-PmavenDir=" + mavenDir,
            "-PpublicationVersion=" + bundle.packageVersion,
            "-PkotlinGenDir=" + genDir(project, bundle),
            "-PkotlinGenTestsDir=" + genTestsDir(project, bundle),
            "-PbuildRoot=" + buildDir,
            "--project-cache-dir=" + cacheDir,
            "--no-daemon"
        ];
        var attempt = 1;
        while (true) {
            deleteTree(mavenDir);
            makeDirs(mavenDir);
            deleteTree(runDir);
            Host.copyTree(projectDir, runDir);
            makeDirs(buildDir);
            makeDirs(cacheDir);
            print("  $ " + wrapper + " " + args.join(" "));
            final result = runPublicationAttempt(bundle, wrapper, args, workDir);
            if (result.code == 0) {
                if (attempt > 1) print('[pack] ${bundle.id}: kmpPublication passed on attempt $attempt of $PUBLICATION_ATTEMPTS');
                return null;
            }
            if (attempt < PUBLICATION_ATTEMPTS && isRepositoryResolutionFailure(result.output)) {
                printErr('Warning: bundle "${bundle.id}": kmpPublication attempt $attempt of $PUBLICATION_ATTEMPTS could not resolve the build plugins or dependencies from its repositories; retrying in ${Std.int(PUBLICATION_RETRY_DELAY_MS / 1000)}s.');
                sleepMs(PUBLICATION_RETRY_DELAY_MS);
                attempt++;
                continue;
            }
            reportStepFailure(bundle.id, "pack", "kmpPublication", wrapper, args, result.output, result.code);
            return new BundleStepFailure(bundle.id, "pack", "kmpPublication", wrapper, args, result.output, result.code);
        }
        return null;
    }

    static function findOnPath(name:String):Null<String> {
        final pathValue = Host.env("PATH");
        #if js
        final sep:String = Syntax.code("require('node:path').delimiter");
        final isWin:Bool = Syntax.code("process.platform === 'win32'");
        #else
        final isWin = Host.platform() == "windows";
        final sep = isWin ? ";" : ":";
        #end
        final suffixes:Array<String> = isWin && name.indexOf(".") < 0
            ? ["", ".exe", ".cmd", ".bat"]
            : [""];
        for (dir in (pathValue == null ? "" : pathValue).split(sep)) {
            if (dir.length == 0) {
                continue;
            }
            for (ext in suffixes) {
                final candidate = joinPath(dir, name + ext);
                if (exists(candidate) && !Host.isDirectory(candidate)) {
                    return candidate;
                }
            }
        }
        return null;
    }

    static function isBoringRepoRoot(dir:String):Bool {
        return dir.length > 0
            && exists(joinPath(dir, "packages/typer/src"))
            && exists(joinPath(dir, "packages/brbr/src"));
    }

    static function findRepoRoot():Null<String> {
        final source = Host.env("BORING_SOURCE");
        if (source != null && isBoringRepoRoot(source)) {
            return source;
        }
        final cwd = Host.cwd();
        if (isBoringRepoRoot(cwd)) {
            return cwd;
        }
        #if js
        final scriptArg:Null<String> = Syntax.code("process.argv[1] || null");
        if (scriptArg != null && scriptArg.length > 0) {
            final fromScript = resolveAgainst(Host.dirname(scriptArg), "../..");
            if (isBoringRepoRoot(fromScript)) {
                return fromScript;
            }
        }
        #end
        return null;
    }

    public static function resolveBrbrInvocation(envVar:String, fallback:String, isTyper:Bool):{command:String, prefixArgs:Array<String>} {
        final configured = Host.env(envVar);
        if (configured != null && configured.length > 0) {
            if (configured.indexOf("/") >= 0 && !exists(configured)) {
                fail('$envVar points to a missing path: $configured');
            }
            return {command: configured, prefixArgs: []};
        }
        final onPath = findOnPath(fallback);
        if (onPath != null) {
            return {command: onPath, prefixArgs: []};
        }
        final repoRoot = findRepoRoot();
        if (repoRoot != null) {
            if (isTyper) {
                final runCli = joinPath(repoRoot, "out/typer/run_cli.ts");
                final typerJs = joinPath(repoRoot, "out/typer/typer-cli.js");
                if (exists(runCli) && exists(typerJs)) {
                    final bunBin = findOnPath("bun");
                    if (bunBin != null) {
                        return {command: bunBin, prefixArgs: [runCli]};
                    }
                    final nodeBin = findOnPath("node");
                    if (nodeBin != null) {
                        return {command: nodeBin, prefixArgs: [runCli]};
                    }
                }
            } else {
                final brbrJs = joinPath(repoRoot, "out/brbr/brbr.js");
                if (exists(brbrJs)) {
                    final bunBin = findOnPath("bun");
                    if (bunBin != null) {
                        return {command: bunBin, prefixArgs: [brbrJs]};
                    }
                    final nodeBin = findOnPath("node");
                    if (nodeBin != null) {
                        return {command: nodeBin, prefixArgs: [brbrJs]};
                    }
                }
                final haxeBin = findOnPath("haxe");
                final brbrSrc = joinPath(repoRoot, "packages/brbr/src");
                final birSrc = joinPath(repoRoot, "packages/bir/src");
                if (haxeBin != null && exists(brbrSrc) && exists(birSrc)) {
                    return {command: haxeBin, prefixArgs: ["-cp", brbrSrc, "-cp", birSrc, "--run", "brbr.BrbrCli"]};
                }
            }
        }
        return {command: fallback, prefixArgs: []};
    }

    static function packTempDir(prefix:String, bundleId:String):String {
        final configured = Host.env("TMPDIR");
        final tempRoot = (configured == null || configured == "") ? "/tmp" : configured;
        var suffix = 0;
        var candidate = joinPath(tempRoot, prefix + "-" + bundleId + "-" + suffix);
        while (exists(candidate)) {
            suffix++;
            candidate = joinPath(tempRoot, prefix + "-" + bundleId + "-" + suffix);
        }
        return candidate;
    }

    static function runPackCompileCheck(project:Project, bundle:BundleSpec, generated:String):Void {
        final buildEnv:Array<EnvVar> = bundle.build.env;
        final buildArgs:Array<String> = bundle.build.args;
        switch (bundle.target) {
            case "ts" | "kotlin":
                // TypeScript compiles inside emitNpmTarGz (package-tsc); Kotlin
                // compiles inside emitMaven (package-kotlinc) or kmp/maven publication.
            case "swift":
                final swiftBin = resolvePackTool("BORING_PACKAGE_SWIFT", "swift", bundle);
                final scratchDir = packTempDir("boring-swift-build", bundle.id);
                final swiftArgs = ["build", "--package-path", generated, "--disable-automatic-resolution", "--scratch-path", scratchDir].concat(buildArgs);
                final swiftFailure = step(project, bundle, "pack", "package-swift-build", swiftBin, swiftArgs, buildEnv, generated);
                deleteTree(scratchDir);
                if (swiftFailure != null) exit(1);
            case "dart":
                ensureDartPackageConfig(bundle, generated);
                final dartBin = resolvePackTool("BORING_PACKAGE_DART", "dart", bundle);
                final dartArgs = ["analyze", "--no-fatal-warnings", generated];
                final dartFailure = step(project, bundle, "pack", "package-dart-analyze", dartBin, dartArgs, buildEnv, generated);
                if (dartFailure != null) exit(1);
            case "rust":
                final cargoBin = resolvePackTool("BORING_PACKAGE_CARGO", "cargo", bundle);
                final targetDir = packTempDir("boring-cargo-target", bundle.id);
                final manifest = joinPath(generated, "Cargo.toml");
                final cargoArgs = ["build", "--release", "--manifest-path", manifest, "--target-dir", targetDir];
                for (depId in bundle.dependsOn) {
                    var dep:Null<BundleSpec> = null;
                    for (candidate in project.bundles) {
                        if (candidate.id == depId) {
                            dep = candidate;
                            break;
                        }
                    }
                    if (dep == null) continue;
                    final depGen = genDir(project, dep);
                    if (exists(joinPath(depGen, "Cargo.toml")) && dep.packageName != "") {
                        final escaped = StringTools.replace(depGen, "\\", "\\\\");
                        cargoArgs.push("--config");
                        cargoArgs.push('patch.crates-io.' + dep.packageName + '.path="' + escaped + '"');
                    }
                }
                for (arg in buildArgs) cargoArgs.push(arg);
                final effectiveCargoArgs = bundle.precision == "f32" ? Plan.ensureRustF32Features(cargoArgs) : cargoArgs;
                final cargoFailure = step(project, bundle, "pack", "package-cargo-build", cargoBin, effectiveCargoArgs, buildEnv, generated);
                deleteTree(targetDir);
                if (cargoFailure != null) exit(1);
            default:
                fail('bundle "${bundle.id}": no pack compile check implemented for target "${bundle.target}"; pass --no-compile-check to skip');
        }
    }

    static function actionGen(project:Project, bundles:Array<BundleSpec>, pack:Bool, noCompileCheck:Bool = false):Void {
        final rawBackend = Host.env("BORING_BACKEND");
        final backend:String = rawBackend == null ? "" : rawBackend;
        if (backend == "legacy") {
            fail('BORING_BACKEND="legacy" is no longer supported; packages/compiler has been retired (default backend is now "brbr")');
        }
        if (backend != "" && backend != "brbr") {
            fail('unknown BORING_BACKEND "$backend"; expected "brbr" (legacy packages/compiler has been retired)');
        }
        for (bundle in bundles) {
            if (pack && bundle.packageName == "") {
                fail('bundle "${bundle.id}": the pack action requires a package (name and version) on every named bundle');
            }
        }
        for (bundle in bundles) {
            final generated = genDir(project, bundle);
            final genTests = genTestsDir(project, bundle);
            makeDirs(generated);
            deleteTree(genTests);
            makeDirs(genTests);
            print('[${pack ? "pack" : "gen"}] ${bundle.id} -> $generated, $genTests');
            if (Plan.isBrbrTarget(bundle.target)) {
                final depFilePath:Null<String> = bundle.dependsOn.length > 0 ? writeDependencyFile(project, bundle) : null;
                final birPath = joinPath(resolveAgainst(project.root, joinPath(project.outRoot, bundle.id)), bundle.id + ".bir.jsonl");
                deleteFile(birPath);
                final typerTool = resolveBrbrInvocation("BORING_TYPER_BIN", "boring-typer", true);
                final brbrTool = resolveBrbrInvocation("BORING_BRBR_BIN", "brbr", false);
                final typerFailure = step(project, bundle, pack ? "pack" : "gen", "typer", typerTool.command,
                    typerTool.prefixArgs.concat(Plan.brbrTyperArgs(project, bundle, birPath, discoverSourceTypes(project, bundle.sourceSet), generated)), [], null);
                if (typerFailure != null) exit(1);
                final extraDefs = dependencyDefines(project, bundle, pack);
                extraDefs.push("package-modules-file=" + moduleManifestPath(project, bundle));
                final packageTsc = pack && !noCompileCheck && bundle.target == "ts" ? resolvePackTool("BORING_PACKAGE_TSC", "tsc", bundle) : null;
                final packageKotlinc = pack && !noCompileCheck && bundle.target == "kotlin" && bundle.mavenPublication == null && !bundle.kmpPublication
                    ? resolvePackTool("BORING_PACKAGE_KOTLINC", "kotlinc", bundle) : null;
                final brbrFailure = step(project, bundle, pack ? "pack" : "gen", "brbr", brbrTool.command,
                    brbrTool.prefixArgs.concat(Plan.brbrEmitArgs(project, bundle, birPath, generated, pack, depFilePath, extraDefs, packageTsc,
                        bundle.hasTests ? genTests : null, packageKotlinc, noCompileCheck)), [], null);
                if (brbrFailure != null) exit(1);
            } else {
                final genFailure = step(project, bundle, pack ? "pack" : "gen", "generate", "haxe", genArgs(project, bundle, pack, noCompileCheck), [], null);
                if (genFailure != null) exit(1);
            }
            // The TypeScript and Rust compilers write the authoritative module
            // names (they know declaration case); other targets keep the scan.
            // On brbr targets, fall back to scanning when no manifest was emitted.
            if ((bundle.target != "ts" && bundle.target != "rust" && bundle.target != "dart")
                || (Plan.isBrbrTarget(bundle.target) && !exists(moduleManifestPath(project, bundle)))) {
                writeModuleManifest(project, bundle, generated);
            }
            final afterGen = bundle.afterGen;
            if (afterGen != null) {
                final afterFailure = step(project, bundle, pack ? "pack" : "gen", "afterGen", afterGen.command,
                    afterGen.args, afterGen.env, null);
                if (afterFailure != null) exit(1);
            }
            final publication = bundle.mavenPublication;
            if (pack && !noCompileCheck && publication == null && bundle.kmpPublication) {
                final kmpFailure = publishKotlinBundle(project, bundle);
                if (kmpFailure != null) exit(1);
            }
            if (pack && !noCompileCheck && publication != null) {
                final mavenDir = joinPath(joinPath(resolveAgainst(project.root, project.outRoot), bundle.id), "maven");
                deleteTree(mavenDir);
                makeDirs(mavenDir);
                final publicationEnv:Array<EnvVar> = [];
                for (variable in publication.env) {
                    publicationEnv.push(new EnvVar(variable.key, publicationValue(variable.value, mavenDir, bundle.packageVersion)));
                }
                final publicationFailure = step(project, bundle, "pack", "mavenPublication", publication.command,
                    publicationArguments(publication.args, mavenDir, bundle.packageVersion), publicationEnv, null);
                if (publicationFailure != null) exit(1);
            }
            if (pack && !noCompileCheck) {
                runPackCompileCheck(project, bundle, generated);
            }
        }
        if (pack && packRegistry != null) {
            RegistryMetadata.emitAll(project, bundles, packRegistry);
        }
    }

    static function actionTest(project:Project, bundles:Array<BundleSpec>):Array<BundleStepFailure> {
        final failures:Array<BundleStepFailure> = [];
        makeDirs(resolveAgainst(project.root, project.resultsDir));
        for (bundle in bundles) {
            if (!bundle.hasTests) {
                fail('bundle "${bundle.id}": this target configuration has test=false and cannot run the test action');
            }
            print('[test] ${bundle.id}');
            final generated = genDir(project, bundle);
            final genTests = genTestsDir(project, bundle);
            final build = buildDir(project, bundle);
            final results = resultsPath(project, bundle);
            deleteFile(results);
            makeDirs(build);
            final suffix = bundle.target == "kotlin" ? ".kt" : ".swift";
            final genFiles:Array<String> = [];
            final testFiles:Array<String> = [];
            if (bundle.target == "kotlin" || bundle.target == "swift") {
                for (file in walkFiles(generated, suffix)) genFiles.push(joinPath(generated, file));
                for (file in walkFiles(genTests, suffix)) testFiles.push(joinPath(genTests, file));
            }
            if (bundle.target == "dart") {
                ensureDartPackageConfig(bundle, generated);
            }
            final swiftModule = bundle.target == "swift" ? swiftTestImport(project, bundle) : null;
            final systemPackage = bundle.target == "swift" ? swiftSystemPackageDir(bundle, genFiles, testFiles) : null;
            final host = Host.platform();
            final variable = Plan.swiftLibraryPathVariable(host);
            final previousPath = Host.env(variable);
            final existingPath = previousPath == null ? "" : previousPath;
            // The development shell exports the loader that matches the glibc
            // it links and the library directories the pinned loader can no
            // longer take from the host. Both reach the Swift test recipe.
            final swiftLoader = bundle.target == "swift" ? Host.env("BORING_SWIFT_DYNAMIC_LINKER") : null;
            final swiftHostLibraries = bundle.target == "swift" ? Host.env("BORING_SWIFT_LIBDISPATCH") : null;
            try {
                final haxeMain = bundle.target == "haxe" ? haxeTestMain(project, bundle) : "TestMain";
                final steps = Plan.testSteps(project, bundle, generated, genTests, build, results,
                    genFiles, testFiles, haxeMain, swiftModule, systemPackage, host, existingPath,
                    swiftLoader, swiftHostLibraries);
                for (planned in steps) {
                    final stepFailure = step(project, bundle, "test", planned.name, planned.command, planned.args, planned.env, planned.cwd);
                    if (stepFailure != null) {
                        failures.push(stepFailure);
                        break;
                    }
                }
            } catch (error:DriverException) {
                fail(Diagnostic.describe(error.fault));
            }
        }
        return failures;
    }

    /**
        Writes `.dart_tool/package_config.json` for a generated Dart package
        that depends on `fixnum` when no package configuration exists yet.
        Looks up `fixnum` offline from `FIXNUM_DIR`, the pub cache, or the
        Nix store.
    **/
    static function ensureDartPackageConfig(bundle:BundleSpec, generated:String):Void {
        final pubspecPath = joinPath(generated, "pubspec.yaml");
        final configPath = joinPath(joinPath(generated, ".dart_tool"), "package_config.json");
        if (!exists(pubspecPath) || exists(configPath)) {
            return;
        }
        final pubspec = readText(pubspecPath);
        if (pubspec.indexOf("fixnum") < 0) {
            return;
        }
        final fixnumDir = resolveFixnumDir();
        if (fixnumDir == null) {
            return;
        }
        var pkgName = bundle.packagePubName != "" ? bundle.packagePubName : (bundle.packageName != "" ? bundle.packageName : bundle.id);
        for (rawLine in pubspec.split("\n")) {
            final line = StringTools.trim(rawLine);
            if (StringTools.startsWith(line, "name:")) {
                final parsed = StringTools.trim(line.substr(5));
                if (parsed.length > 0) {
                    pkgName = parsed;
                }
                break;
            }
        }
        final dartToolDir = joinPath(generated, ".dart_tool");
        makeDirs(dartToolDir);
        final json = '{\n'
            + '  "configVersion": 2,\n'
            + '  "packages": [\n'
            + '    {\n'
            + '      "name": "fixnum",\n'
            + '      "rootUri": "file://' + fixnumDir + '",\n'
            + '      "packageUri": "lib/",\n'
            + '      "languageVersion": "3.1"\n'
            + '    },\n'
            + '    {\n'
            + '      "name": "' + pkgName + '",\n'
            + '      "rootUri": "../",\n'
            + '      "packageUri": "lib/",\n'
            + '      "languageVersion": "3.3"\n'
            + '    }\n'
            + '  ],\n'
            + '  "generated": "2026-01-01T00:00:00.000000Z",\n'
            + '  "generator": "boring-driver",\n'
            + '  "generatorVersion": "1.0.0"\n'
            + '}\n';
        Host.writeText(configPath, json);
    }

    static function latestDirMatching(parent:String, prefix:String, marker:String):Null<String> {
        if (!exists(parent) || !Host.isDirectory(parent)) {
            return null;
        }
        final matches:Array<String> = [];
        for (entry in Host.readDir(parent)) {
            if (prefix == "" || StringTools.startsWith(entry, prefix)) {
                final candidate = joinPath(parent, entry);
                if (Host.isDirectory(candidate) && exists(joinPath(candidate, marker))) {
                    matches.push(candidate);
                }
            }
        }
        if (matches.length == 0) {
            return null;
        }
        sortStrings(matches);
        return matches[matches.length - 1];
    }

    static function resolveFixnumDir():Null<String> {
        final configured = Host.env("FIXNUM_DIR");
        if (configured != null && configured.length > 0 && exists(joinPath(configured, "lib/fixnum.dart"))) {
            return configured;
        }
        final pubCacheRoots:Array<String> = [];
        final pubCacheEnv = Host.env("PUB_CACHE");
        if (pubCacheEnv != null && pubCacheEnv.length > 0) {
            pubCacheRoots.push(pubCacheEnv);
        }
        final homeEnv = Host.env("HOME");
        if (homeEnv != null && homeEnv.length > 0) {
            pubCacheRoots.push(joinPath(homeEnv, ".pub-cache"));
        }
        for (cacheRoot in pubCacheRoots) {
            final found = latestDirMatching(joinPath(joinPath(cacheRoot, "hosted"), "pub.dev"), "fixnum-", "lib/fixnum.dart");
            if (found != null) {
                return found;
            }
        }
        final nixStore = "/nix/store";
        if (exists(nixStore) && Host.isDirectory(nixStore)) {
            final matches:Array<String> = [];
            for (entry in Host.readDir(nixStore)) {
                if (entry.indexOf("-pub-fixnum-") >= 0) {
                    final candidate = joinPath(nixStore, entry);
                    if (Host.isDirectory(candidate) && exists(joinPath(candidate, "lib/fixnum.dart"))) {
                        matches.push(candidate);
                    }
                }
            }
            if (matches.length > 0) {
                sortStrings(matches);
                return matches[matches.length - 1];
            }
        }
        return null;
    }

    /**
        The directory holding a prebuilt SystemPackage swiftmodule, when
        the bundle's generated tree imports it. swiftc carries no package
        graph: the SwiftPM-only module a std.Fs host edge imports is not
        derivable from the compilation, so the environment names a built
        module directory (BORING_SWIFT_SYSTEM_PACKAGE). Without it the
        run stops with the variable named and without a bare compiler
        error. (SwiftModuleDependencies)
    **/
    static function swiftSystemPackageDir(bundle:BundleSpec, genFiles:Array<String>, testFiles:Array<String>):Null<String> {
        var imports = false;
        for (file in genFiles.concat(testFiles)) {
            if (readText(file).indexOf("import SystemPackage") >= 0) {
                imports = true;
                break;
            }
        }
        if (!imports) {
            return null;
        }
        final configured = Host.env("BORING_SWIFT_SYSTEM_PACKAGE");
        final fromEnv:String = configured == null ? "" : configured;
        if (fromEnv.length == 0) {
            fail('bundle "${bundle.id}": the generated tree imports SystemPackage, which the swift toolchain does not ship; build the module (e.g. from the apple/swift-system sources pinned by Package.resolved) and point BORING_SWIFT_SYSTEM_PACKAGE at the directory holding SystemPackage.swiftmodule and its shared library');
        }
        if (!exists(joinPath(fromEnv, "SystemPackage.swiftmodule"))) {
            fail('bundle "${bundle.id}": BORING_SWIFT_SYSTEM_PACKAGE names $fromEnv, which holds no SystemPackage.swiftmodule');
        }
        return fromEnv;
    }

    /**
        The value of one `-D <name>=<value>` pair of an argument list,
        when the list carries it.
    **/
    static function defineValue(args:Array<String>, name:String):Null<String> {
        var i = 0;
        while (i + 1 < args.length) {
            if (args[i] == "-D" && StringTools.startsWith(args[i + 1], name + "=")) {
                return args[i + 1].substr(name.length + 1);
            }
            i++;
        }
        return null;
    }

    /**
        The value of one `-D <name>=<value>` pair on the bundle's
        roots file include chain, when the chain carries it. The roots
        file is what the generation command feeds haxe, so a define it
        pulls in is as effective as one in `haxeArgs`; a project whose
        target entries already state `swift-test-import` needs no
        copy in the project file. Include lines resolve against the
        project root, where the generation command runs, with the
        including file's own directory as fallback; a later define
        wins, matching haxe's own last-value rule.
    **/
    static function rootsFileDefine(project:Project, bundle:BundleSpec, name:String):Null<String> {
        final rootsFile = bundle.rootsFile != "" ? bundle.rootsFile : project.rootsFile;
        if (rootsFile == "") {
            return null;
        }
        return hxmlDefineValue(resolveAgainst(project.root, rootsFile), name, [], project.root);
    }

    static function hxmlDefineValue(path:String, name:String, seen:Array<String>, base:String):Null<String> {
        if (seen.indexOf(path) >= 0 || !exists(path)) {
            return null;
        }
        seen.push(path);
        var found:Null<String> = null;
        for (rawLine in readText(path).split("\n")) {
            final line = hxmlStripComment(rawLine);
            final tokens = splitWhitespace(line);
            if (tokens.length == 0) {
                continue;
            }
            if (tokens[0] == "-D" || tokens[0] == "--define") {
                // One hxml line carries the pair haxe sees: -D plus one
                // name=value token; the JSON haxeArgs form splits them.
                if (StringTools.startsWith(tokens[1], name + "=")) {
                    found = tokens[1].substr(name.length + 1);
                } else if (tokens[1] == name && tokens.length >= 3) {
                    found = tokens.slice(2).join(" ");
                }
                continue;
            }
            if (tokens.length == 1 && !StringTools.startsWith(tokens[0], "-")) {
                // haxe resolves an include against its working
                // directory, which is the project root here; the
                // including file's own directory is the fallback for
                // entries written the other way.
                var included = hxmlDefineValue(resolveAgainst(base, tokens[0]), name, seen, base);
                if (included == null) {
                    included = hxmlDefineValue(resolveAgainst(directoryOf(path), tokens[0]), name, seen, base);
                }
                if (included != null) {
                    found = included + "";
                }
            }
        }
        return found;
    }

    static function hxmlStripComment(line:String):String {
        final cut = line.indexOf("#");
        return StringTools.trim(cut < 0 ? line : line.substr(0, cut));
    }

    static function splitWhitespace(line:String):Array<String> {
        final tokens:Array<String> = [];
        var start = -1;
        var i = 0;
        while (i < line.length) {
            final c = line.charAt(i);
            final space = c == " " || c == "\t" || c == "\r" || c == "\n";
            if (space && start >= 0) {
                tokens.push(line.substr(start, i - start));
                start = -1;
            } else if (!space && start < 0) {
                start = i;
            }
            i++;
        }
        if (start >= 0) tokens.push(line.substr(start));
        return tokens;
    }

    static function directoryOf(path:String):String {
        final cut = path.lastIndexOf("/");
        return cut < 0 ? "." : path.substr(0, cut);
    }

    /**
        The library module name of the swift recipe, read from the
        `swift-test-import` define of the bundle's effective
        arguments, or of the roots file include chain that the same
        command compiles through.
    **/
    static function swiftTestImport(project:Project, bundle:BundleSpec):String {
        if (bundle.swiftTestImport != null && bundle.swiftTestImport != "") {
            return bundle.swiftTestImport;
        }
        final fromBundle = defineValue(bundle.haxeArgs, "swift-test-import");
        if (fromBundle != null) {
            return fromBundle;
        }
        final fromProject = defineValue(project.haxeArgs, "swift-test-import");
        if (fromProject != null) {
            return fromProject;
        }
        final fromRoots = rootsFileDefine(project, bundle, "swift-test-import");
        if (fromRoots != null) {
            return fromRoots;
        }
        fail('bundle "${bundle.id}": the swift recipe needs the library module name; set swiftTestImport or put -D swift-test-import=<module> in the bundle haxeArgs, or in the roots file chain that the bundle compiles through');
        return "";
    }

    /**
        The main class of the haxe recipe's test build, read from the
        `haxe-test-main` define of the bundle's effective arguments.
        The binary64 reference entry is TestMain; the f32 oracle runner
        (features/44) is generated as TestMainF32 into the bundle's
        derived gen-tests directory, so the f32 bundle states the
        entry.
    **/
    static function haxeTestMain(project:Project, bundle:BundleSpec):String {
        var main:Null<String> = null;
        try {
            main = defineValue(genArgs(project, bundle, false), "haxe-test-main");
        } catch (e:std.FsException) {
            throw new DriverException(InvalidConfig(
                'bundle "${bundle.id}": cannot read haxe-test-main define: ${e.message}'));
        }
        return main == null ? "TestMain" : main;
    }

    static function actionCompare(project:Project):Void {
        final ids:Array<String> = [];
        for (bundle in Plan.comparable(project.bundles)) ids.push(bundle.id);
        print('[compare] baseline ${project.baseline} over ${ids.copy().join(",")}');
        Compare.run(resolveAgainst(project.root, project.resultsDir), ids, project.baseline, project);
    }

    /** Return the first non-empty line, or null when there is none. */
    static function firstErrorLine(output:String):Null<String> {
        final lines = output.split("\n");
        for (line in lines) {
            if (line.length > 0) return line;
        }
        return null;
    }

    /**
        Prints an aggregate failure report after continuing past per-bundle
        test failures, so every failing bundle appears in one report.
    **/
    static function reportAggregate(failures:Array<BundleStepFailure>):Void {
        printErr("");
        printErr("--- aggregate report: " + failures.length + " bundle(s) failed ---");
        for (failure in failures) {
            printErr('  ${failure.bundleId}: exit code ${failure.code} (step "${failure.stepName}")');
            final firstError = firstErrorLine(failure.output);
            if (firstError != null) {
                printErr('    first error: ${firstError}');
            }
        }
        printErr("");
    }

    static function envToObject(env:Array<EnvVar>):Dynamic {
        final obj:haxe.DynamicAccess<String> = {};
        for (entry in env) {
            obj.set(entry.key, entry.value);
        }
        return obj;
    }

    static function definesToObject(bundleDefines:Map<String, driver.BundleSpec.DefineValue>):Dynamic {
        final obj:haxe.DynamicAccess<Dynamic> = {};
        final keys:Array<String> = [];
        for (key in bundleDefines.keys()) keys.push(key);
        for (key in Plan.sortedUnique(keys)) {
            final value = bundleDefines.get(key);
            if (value == null) continue;
            switch (value) {
                case Flag:
                    obj.set(key, true);
                case Value(v):
                    obj.set(key, v);
            }
        }
        return obj;
    }

    static function actionInspect(project:Project, asJson:Bool):Void {
        final sourceSetsObj:haxe.DynamicAccess<Dynamic> = {};
        for (set in project.sourceSets) {
            final discovered = discoverSourceTypes(project, set.name);
            final resolvedTypes = Plan.sortedUnique(Config.applyExcludeTypes(set.types.concat(discovered), set.excludeTypes));
            sourceSetsObj.set(set.name, {
                packages: set.packages,
                types: set.types,
                excludeTypes: set.excludeTypes == null ? [] : set.excludeTypes,
                resolvedTypes: resolvedTypes
            });
        }
        final bundlesOut:Array<Dynamic> = [];
        for (bundle in project.bundles) {
            final selected = Plan.sourceSet(project, bundle.sourceSet);
            final resolvedRoots:Array<String> = selected != null
                ? Plan.sourceArgs(selected, discoverSourceTypes(project, bundle.sourceSet))
                : [];
            final pkg:Dynamic = bundle.packageName == "" ? null : {
                name: bundle.packageName,
                version: bundle.packageVersion,
                license: bundle.packageLicense,
                npmName: bundle.packageNpmName,
                cargoName: bundle.packageCargoName,
                pubName: bundle.packagePubName,
                mavenName: bundle.packageMavenName,
                swiftUrl: bundle.packageSwiftUrl,
                swiftPath: bundle.packageSwiftPath,
                mavenGroup: bundle.packageMavenGroup,
                artifactStem: bundle.packageArtifactStem,
                shell: bundle.packageShell
            };
            final rt:Dynamic = bundle.runtime == null ? null : {
                importPath: bundle.runtime.importPath,
                emit: bundle.runtime.emit
            };
            bundlesOut.push({
                id: bundle.id,
                target: bundle.target,
                precision: bundle.precision,
                sourceSet: bundle.sourceSet,
                sourceRoots: bundle.sourceRoots,
                defines: definesToObject(bundle.defines),
                runtime: rt,
                "package": pkg,
                swiftTestImport: bundle.swiftTestImport,
                emitOrigins: bundle.emitOrigins,
                haxeArgs: bundle.haxeArgs,
                rootsFile: bundle.rootsFile,
                dependsOn: bundle.dependsOn,
                dependencyMode: bundle.dependencyMode,
                test: bundle.hasTests,
                compare: bundle.hasComparison,
                build: {
                    args: bundle.build.args,
                    cargoArgs: bundle.build.cargoArgs,
                    env: envToObject(bundle.build.env)
                },
                run: {
                    args: bundle.run.args,
                    cargoArgs: bundle.run.cargoArgs,
                    env: envToObject(bundle.run.env)
                },
                resolvedRoots: resolvedRoots
            });
        }
        final payload:Dynamic = {
            name: haxe.io.Path.withoutDirectory(project.root),
            sourceRoots: project.sourceRoots,
            rootsPolicy: {
                onlyIn: project.rootsPolicy.onlyIn,
                dormant: project.rootsPolicy.dormant
            },
            sourceSets: sourceSetsObj,
            bundles: bundlesOut
        };
        if (asJson) {
            print(haxe.Json.stringify(payload, null, "  "));
        } else {
            print('project: ${payload.name}');
            print('sourceSets: ${project.sourceSets.length}');
            print('bundles: ${project.bundles.length}');
            for (bundle in project.bundles) {
                print('  - ${bundle.id} (${bundle.target}${bundle.precision != "" ? ", " + bundle.precision : ""})');
            }
        }
    }

    static function actionVerify(project:Project, withPack:Bool):Void {
        actionGen(project, project.bundles, false);
        final failures = actionTest(project, Plan.testable(project.bundles));
        if (failures.length > 0) {
            reportAggregate(failures);
            exit(1);
        }
        actionCompare(project);
        if (withPack) {
            actionGen(project, Plan.packable(project.bundles), true);
        }
    }

    // ------------------------------------------------------------------
    // Entry
    // ------------------------------------------------------------------

    public static function main():Void {
        final rawArgs = Host.args();
        var projectPath = "boring.json";
        var withPack = false;
        var noCompileCheck = false;
        var asJson = false;
        var outputPath = "";
        var baseRev = "HEAD";
        var baseRevSet = false;
        var registryOut = "";
        var registryOwner = "";
        var registryRepo = "";
        var registryAssetBase = "";
        final rest:Array<String> = [];
        var i = 0;
        while (i < rawArgs.length) {
            final arg = rawArgs[i];
            if (arg == "--project") {
                if (i + 1 >= rawArgs.length) {
                    fail("--project needs a file path");
                }
                projectPath = rawArgs[i + 1];
                i += 2;
                continue;
            }
            if (StringTools.startsWith(arg, "--project=")) {
                projectPath = arg.substr("--project=".length);
                i++;
                continue;
            }
            if (arg == "--with-pack") {
                withPack = true;
                i++;
                continue;
            }
            if (arg == "--no-compile-check") {
                noCompileCheck = true;
                i++;
                continue;
            }
            if (arg == "--json") {
                asJson = true;
                i++;
                continue;
            }
            if (arg == "--output") {
                if (i + 1 >= rawArgs.length) fail("--output needs a file path");
                outputPath = rawArgs[i + 1];
                i += 2;
                continue;
            }
            if (StringTools.startsWith(arg, "--output=")) {
                outputPath = arg.substr("--output=".length);
                i++;
                continue;
            }
            if (arg == "--base") {
                if (i + 1 >= rawArgs.length) fail("--base needs a revision");
                baseRev = rawArgs[i + 1];
                baseRevSet = true;
                i += 2;
                continue;
            }
            if (StringTools.startsWith(arg, "--base=")) {
                baseRev = arg.substr("--base=".length);
                baseRevSet = true;
                i++;
                continue;
            }
            if (arg == "--registry-out") {
                if (i + 1 >= rawArgs.length) fail("--registry-out needs a directory");
                registryOut = rawArgs[i + 1];
                i += 2;
                continue;
            }
            if (StringTools.startsWith(arg, "--registry-out=")) {
                registryOut = arg.substr("--registry-out=".length);
                i++;
                continue;
            }
            if (arg == "--owner") {
                if (i + 1 >= rawArgs.length) fail("--owner needs a name");
                registryOwner = rawArgs[i + 1];
                i += 2;
                continue;
            }
            if (StringTools.startsWith(arg, "--owner=")) {
                registryOwner = arg.substr("--owner=".length);
                i++;
                continue;
            }
            if (arg == "--repo") {
                if (i + 1 >= rawArgs.length) fail("--repo needs a name");
                registryRepo = rawArgs[i + 1];
                i += 2;
                continue;
            }
            if (StringTools.startsWith(arg, "--repo=")) {
                registryRepo = arg.substr("--repo=".length);
                i++;
                continue;
            }
            if (arg == "--asset-base") {
                if (i + 1 >= rawArgs.length) fail("--asset-base needs a URL");
                registryAssetBase = rawArgs[i + 1];
                i += 2;
                continue;
            }
            if (StringTools.startsWith(arg, "--asset-base=")) {
                registryAssetBase = arg.substr("--asset-base=".length);
                i++;
                continue;
            }
            rest.push(arg);
            i++;
        }
        if (rest.length == 0) {
            printErr("Usage: boring <gen|test|pack|compare|verify|roots|inspect|gp-diff|gp-ablate> [<id>...] [--project <file>] [--with-pack] [--no-compile-check] [--json] [--output <file>] [--base <rev>] [--registry-out <dir> --owner <name> --repo <name> --asset-base <url>]");
            exit(2);
            return;
        }
        final action:String = rest[0];
        final ids:Array<String> = [];
        var idIndex = 1;
        while (idIndex < rest.length) {
            ids.push(rest[idIndex]);
            idIndex++;
        }
        var registrySet = 0;
        for (value in [registryOut, registryOwner, registryRepo, registryAssetBase]) {
            if (value != "") registrySet++;
        }
        if (registrySet != 0 && registrySet != 4) {
            fail("registry metadata needs --registry-out, --owner, --repo and --asset-base together");
        }
        if (registrySet == 4) {
            packRegistry = {out: registryOut, owner: registryOwner, repo: registryRepo, assetBase: registryAssetBase};
        }
        final project = loadProject(projectPath);
        #if js
        // Evidence capture reads the project identity once and allocates one
        // fresh run directory for the whole invocation; without the setting
        // it holds nothing and the driver behaves as before.
        if (action != "roots" && action != "inspect") {
            try {
                ChildEvidence.begin(project.path);
            } catch (problem:ChildEvidenceError) {
                reportEvidenceFailure(problem);
            }
        }
        #end
        if (action == "inspect") {
            if (ids.length > 0) fail("inspect does not accept positional arguments or unknown flags: " + ids.join(" "));
            if (outputPath != "") fail("--output is not accepted by inspect");
            if (withPack) fail("--with-pack is not accepted by inspect");
            if (noCompileCheck) fail("--no-compile-check is not accepted by inspect");
            if (baseRevSet) fail("--base is not accepted by inspect");
            if (packRegistry != null) fail("registry metadata flags are not accepted by inspect");
            actionInspect(project, asJson);
            return;
        }
        if (action == "roots") {
            if (ids.length != 1) fail("roots needs exactly one source set name");
            if (outputPath == "") fail("roots needs --output <file>");
            actionRoots(project, ids[0], outputPath);
            print("bundle driver: ok");
            return;
        }
        if (outputPath != "") fail("--output is only accepted by roots");
        final known:Array<String> = [];
        for (bundle in project.bundles) known.push(bundle.id);
        if (action == "gen") {
            if (ids.length == 0) fail('gen names no bundle; this project declares ${known.join(", ")}');
            actionGen(project, selectBundles(project, ids), false);
        } else if (action == "test") {
            if (ids.length == 0) fail('test names no bundle; this project declares ${known.join(", ")}');
            final testFailures = actionTest(project, selectBundles(project, ids));
            if (testFailures.length > 0) {
                reportAggregate(testFailures);
                exit(1);
            }
        } else if (action == "pack") {
            if (ids.length == 0) fail('pack names no bundle; this project declares ${known.join(", ")}');
            actionGen(project, selectBundles(project, ids), true, noCompileCheck);
        } else if (action == "compare") {
            actionCompare(project);
        } else if (action == "verify") {
            actionVerify(project, withPack);
        } else if (action == "gp-diff") {
            final gpDiffCode = GpDiff.run(project, ids, baseRev);
            if (gpDiffCode != 0) exit(gpDiffCode);
        } else if (action == "gp-ablate") {
            final gpAblateCode = GpAblate.run(project, ids);
            if (gpAblateCode != 0) exit(gpAblateCode);
        } else {
            fail('unknown action "$action"; the actions are gen, test, pack, compare, verify, roots, inspect, gp-diff, gp-ablate');
        }
        print("bundle driver: ok");
    }
}
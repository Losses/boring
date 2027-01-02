package driver;


/** Computes generation arguments and action participants from validated data. */
class Plan {
    public static function sortedUnique(values:Array<String>):Array<String> {
        final sorted:Array<String> = [];
        for (value in values) {
            var duplicate = false;
            for (prior in sorted) if (prior == value) duplicate = true;
            if (!duplicate) sorted.push(value);
        }
        var index = 1;
        while (index < sorted.length) {
            final value = sorted[index];
            var slot = index;
            while (slot > 0 && sorted[slot - 1] > value) {
                sorted[slot] = sorted[slot - 1];
                slot--;
            }
            sorted[slot] = value;
            index++;
        }
        return sorted;
    }

    static function moduleName(value:String):Bool {
        if (value == "") return false;
        for (index in 0...value.length) {
            final code = value.charCodeAt(index);
            final letter = (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code == 95;
            final digit = code >= 48 && code <= 57;
            if (!letter && (!digit || index == 0)) return false;
        }
        return true;
    }

    /** Maps one direct directory listing to module roots in stable order. */
    public static function discoverTypes(pack:String, suffix:String, entries:Array<String>):Array<String> {
        final types:Array<String> = [];
        for (entry in entries) {
            if (entry.length <= 3 || entry.substr(entry.length - 3) != ".hx") continue;
            final module = entry.substr(0, entry.length - 3);
            if (!moduleName(module) || module.length < suffix.length
                || module.substr(module.length - suffix.length) != suffix) continue;
            types.push(pack + "." + module);
        }
        return sortedUnique(types);
    }

    public static function sourceSet(project:Project, name:String):Null<SourceSet> {
        for (set in project.sourceSets) if (set.name == name) return set;
        return null;
    }

    public static function sourceArgs(set:SourceSet, discovered:Array<String>):Array<String> {
        final args:Array<String> = [];
        for (pack in set.packages) {
            args.push("--macro");
            args.push("haxe.macro.Compiler.include('" + pack + "', false, null, null, true)");
        }
        for (typePath in sortedUnique(Config.applyExcludeTypes(set.types.concat(discovered), set.excludeTypes))) args.push(typePath);
        return args;
    }

    public static function rootsContents(set:SourceSet, discovered:Array<String>):String {
        final args = sourceArgs(set, discovered);
        var contents = "";
        var index = 0;
        while (index < args.length) {
            if (args[index] == "--macro") {
                contents += "--macro " + args[index + 1] + "\n";
                index += 2;
            } else {
                contents += args[index] + "\n";
                index++;
            }
        }
        return contents;
    }

    static function addStep(steps:Array<ExecutionStep>, name:String, command:String, args:Array<String>, cwd:String, env:Array<EnvVar>):Void {
        final step:ExecutionStep = {name: name, command: command, args: args.copy(), cwd: cwd, env: env.copy()};
        steps.push(step);
    }

    public static function testSteps(project:Project, bundle:BundleSpec, generatedDir:String, genTests:String, build:String,
        results:String, genFiles:Array<String>, testFiles:Array<String>, haxeMain:String,
        swiftModule:Null<String>, systemPackage:Null<String>, host:String, existingLibraryPath:String,
        swiftLoader:Null<String>, swiftHostLibraries:Null<String>):Array<ExecutionStep> {
        if (!bundle.hasTests) throw new DriverException(InvalidConfig('bundle "${bundle.id}": this target configuration has test=false and cannot run the test action'));
        final steps:Array<ExecutionStep> = [];
        final runEnv = bundle.run.env.copy();
        final resultVariable:EnvVar = new EnvVar("BORING_TEST_RESULTS", results);
        runEnv.push(resultVariable);
        if (bundle.target == "ts") {
            addStep(steps, "run", "bun", ["test", genTests].concat(bundle.run.args), project.root, runEnv);
        } else if (bundle.target == "dart") {
            addStep(steps, "run", "dart", ["--packages=" + generatedDir + "/.dart_tool/package_config.json", genTests + "/main.dart"].concat(bundle.run.args), generatedDir, runEnv);
        } else if (bundle.target == "haxe") {
            final args = ["-cp", genTests];
            for (root in project.sourceRoots) {
                args.push("-cp");
                args.push(root);
            }
            final buildArgs = args.concat(bundle.build.args).concat(["-main", haxeMain, "-js", generatedDir + "/test-main.js"]);
            addStep(steps, "build", "haxe", buildArgs, project.root, bundle.build.env);
            addStep(steps, "run", "bun", [generatedDir + "/test-main.js"].concat(bundle.run.args), project.root, runEnv);
        } else if (bundle.target == "kotlin") {
            if (genFiles.length == 0) throw new DriverException(InvalidConfig('bundle "${bundle.id}": no .kt sources under $generatedDir; run gen first'));
            if (testFiles.length == 0) throw new DriverException(InvalidConfig('bundle "${bundle.id}": no .kt sources under $genTests; run gen first'));
            final libraryJar = build + "/library.jar";
            final testsJar = build + "/tests.jar";
            addStep(steps, "build library jar", "kotlinc", ["-J-Xmx4g"].concat(genFiles).concat(bundle.build.args).concat(["-include-runtime", "-d", libraryJar]), project.root, bundle.build.env);
            addStep(steps, "build tests jar", "kotlinc", ["-J-Xmx4g", "-cp", libraryJar, "-Xfriend-paths=" + libraryJar].concat(testFiles).concat(bundle.build.args).concat(["-d", testsJar]), project.root, bundle.build.env);
            addStep(steps, "run", "java", ["-cp", libraryJar + ":" + testsJar + ":" + generatedDir + "/resources"].concat(bundle.run.args).concat(["TestMainKt"]), project.root, runEnv);
        } else if (bundle.target == "rust") {
            var buildCargoArgs = bundle.build.args.copy();
            if (bundle.precision == "f32") {
                buildCargoArgs = ensureRustF32Features(buildCargoArgs);
            }
            addStep(steps, "build", "cargo", ["test", "--release", "--no-run"].concat(buildCargoArgs), generatedDir, bundle.build.env);
            // Haxe semantics are single-threaded, and a ThreadAffine static
            // holds the Rc handle in an owner-thread slot (policy P-1a), so
            // the test harness runs the generated tests on one thread and the
            // owner-thread slot is the harness thread. (StaticRealization)
            // cargoArgs come before the harness -- separator, so options for cargo
            // options (for example --features f32) reach cargo itself while
            // run.args stay after the separator as harness arguments.
            var runCargoArgs:Array<String> = [];
            final configuredCargoArgs:Null<Array<String>> = bundle.run.cargoArgs;
            if (configuredCargoArgs != null) runCargoArgs = configuredCargoArgs.copy();
            if (bundle.precision == "f32") {
                runCargoArgs = ensureRustF32Features(runCargoArgs);
            }
            addStep(steps, "run", "cargo", ["test", "--release"].concat(runCargoArgs).concat(["--", "--test-threads=1"]).concat(bundle.run.args), generatedDir, runEnv);
        } else if (bundle.target == "swift") {
            if (swiftModule == null) throw new DriverException(InvalidConfig('bundle "${bundle.id}": missing swift-test-import'));
            final module = swiftModule + "";
            final swiftGenFiles = filterSwiftSources(genFiles);
            final swiftTestFiles = filterSwiftSources(testFiles);
            if (swiftGenFiles.length == 0) throw new DriverException(InvalidConfig('bundle "${bundle.id}": no .swift sources under $generatedDir; run gen first'));
            if (swiftTestFiles.length == 0) throw new DriverException(InvalidConfig('bundle "${bundle.id}": no .swift sources under $genTests; run gen first'));
            final packagePath = systemPackage == null ? "" : systemPackage + "";
            final importArgs = systemPackage == null ? [] : ["-I", packagePath];
            final linkArgs = systemPackage == null ? [] : ["-L", packagePath, "-lSystemPackage"];
            // Swift is compiled ahead of time with no runtime JIT, so the library uses
            // -O -j8 by default (a bundle that wants a debug build passes -Onone in
            // build.args; swiftc keeps the last optimization flag). The test executable
            // uses -Onone -j8 to avoid single-threaded -wmo hangs on large test suites.
            addStep(steps, "build library", "swiftc", ["-emit-library", "-emit-module", "-O", "-j8"].concat(importArgs).concat(swiftGenFiles)
                .concat(bundle.build.args).concat(["-module-name", module, "-o", build + "/" + swiftLibraryName(module, host)]), project.root, bundle.build.env);
            final interpreterArgs = swiftInterpreterArgs(host, swiftLoader);
            addStep(steps, "build test executable", "swiftc", ["-Onone", "-j8"].concat(importArgs).concat(swiftTestFiles).concat(bundle.build.args)
                .concat(["-I", build, "-L", build, "-l" + module]).concat(linkArgs).concat(interpreterArgs)
                .concat(["-o", build + "/test-runner"]), project.root, bundle.build.env);
            addStep(steps, "stage resources", "sh", ["-c", "if [ -d " + generatedDir + "/Resources ]; then mkdir -p " + build + "/Contents/Resources && cp -r " + generatedDir + "/Resources/. " + build + "/Contents/Resources/; fi"], project.root, bundle.build.env);
            final runPaths = systemPackage == null ? build : build + ":" + packagePath;
            final hostPaths:Array<String> = [];
            if (host != "darwin" && swiftHostLibraries != null && swiftHostLibraries != "") hostPaths.push(swiftHostLibraries + "");
            if (existingLibraryPath != "") hostPaths.push(existingLibraryPath);
            final libraryVariable:EnvVar = new EnvVar(swiftLibraryPathVariable(host), hostPaths.length == 0 ? runPaths : runPaths + ":" + hostPaths.join(":"));
            runEnv.push(libraryVariable);
            addStep(steps, "run", build + "/test-runner", bundle.run.args, project.root, runEnv);
        } else {
            throw new DriverException(InvalidConfig('bundle "${bundle.id}": target "${bundle.target}" has no recipe'));
        }
        return steps;
    }

    public static function swiftLibraryName(module:String, host:String):String {
        return "lib" + module + (host == "darwin" ? ".dylib" : ".so");
    }

    /** Excludes SwiftPM manifest files (`Package.swift`) from direct `swiftc` inputs. */
    public static function filterSwiftSources(files:Array<String>):Array<String> {
        final out:Array<String> = [];
        for (file in files) {
            if (haxe.io.Path.withoutDirectory(file) == "Package.swift") continue;
            out.push(file);
        }
        return out;
    }

    public static function swiftLibraryPathVariable(host:String):String {
        return host == "darwin" ? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH";
    }

    /**
        The link arguments that pin the ELF interpreter of the test
        executable. The swiftc wrapper records the generic /lib64 path while
        the executable RUNPATH resolves libc to the devShell glibc, so a host
        whose system loader is older than that glibc aborts the process
        before main. The development shell exports the loader that matches
        the glibc it links, and every other Swift test binary in this
        repository pins it the same way. Darwin and a host without the pin
        keep the toolchain default.
    **/
    public static function swiftInterpreterArgs(host:String, loader:Null<String>):Array<String> {
        if (host == "darwin" || loader == null) return [];
        final path = loader + "";
        if (path.length == 0) return [];
        return ["-Xlinker", "-dynamic-linker", "-Xlinker", path];
    }

    /**
        The runtime defines the driver holds at their documented
        defaults, before the project's arguments so `haxeArgs` overrides
        them. The test-runner define follows the recipe's run command;
        `runtime-import` and `runtime-emit` have no default (the
        consumer's identity is not derivable) and arrive through the
        roots file or `haxeArgs`.
    **/
    public static function targetDefaultDefines(target:String):Array<String> {
        if (target == "ts") return ["ts-test-runner=bun"];
        if (target == "dart") return ["dart-test-runner=native"];
        if (target == "swift") return ["swift-test-runner=native"];
        return [];
    }

    /**
        The haxe arguments of one generation. Order: the classpaths, the
        target defaults, the roots file, the project's arguments, the
        bundle's arguments, then the derived defines; haxe keeps the
        last value of a repeated define, so the derived output
        directories win over anything the roots file states, and the
        roots file wins over the driver's defaults.
    **/
    public static function genArgs(project:Project, bundle:BundleSpec, pack:Bool, genDir:String, genTestsDir:String, packageTsc:Null<String>, packageKotlinc:Null<String>, discoveredTypes:Array<String>, noCompileCheck:Bool = false):Array<String> {
        final args:Array<String> = [];
        for (root in project.sourceRoots) {
            args.push("-cp");
            args.push(root);
        }
        for (define in targetDefaultDefines(bundle.target)) {
            args.push("-D");
            args.push(define);
        }
        if (bundle.defines != null) {
            final defineKeys:Array<String> = [];
            for (key in bundle.defines.keys()) defineKeys.push(key);
            for (key in sortedUnique(defineKeys)) {
                final value = bundle.defines.get(key);
                if (value == null) continue;
                args.push("-D");
                switch (value) {
                    case Flag:
                        args.push(key);
                    case Value(v):
                        args.push(key + "=" + v);
                }
            }
        }
        final rootsFile = bundle.rootsFile != "" ? bundle.rootsFile : project.rootsFile;
        if (rootsFile != "") {
            args.push(rootsFile);
        }
        for (arg in project.haxeArgs) {
            args.push(arg);
        }
        for (arg in bundle.haxeArgs) {
            args.push(arg);
        }
        final selected = sourceSet(project, bundle.sourceSet);
        if (selected != null) {
            for (arg in sourceArgs(selected, discoveredTypes)) args.push(arg);
        }
        if (bundle.target != "haxe") {
            args.push("-D");
            args.push(bundle.target + "-output=" + genDir);
            args.push("-D");
            args.push(bundle.target + "-test-output=" + genTestsDir);
        }
        if (bundle.precision == "f32") {
            args.push("-D");
            args.push("float-precision=f32");
        }
        if (pack) {
            args.push("-D");
            args.push("package-name=" + bundle.packageName);
            args.push("-D");
            args.push("package-version=" + bundle.packageVersion);
            if (bundle.packageLicense != "") {
                args.push("-D");
                args.push("package-license=" + bundle.packageLicense);
            }
            if (bundle.packageShell != null && bundle.packageShell != "") {
                args.push("-D");
                args.push("package-shell=" + bundle.packageShell);
            } else {
                final existingDefines:Array<String> = [];
                forwardHaxeDefines(project.haxeArgs, existingDefines);
                forwardHaxeDefines(bundle.haxeArgs, existingDefines);
                forwardBundleDefines(bundle.defines, existingDefines);
                if (!hasDefineKey(existingDefines, "package-shell")) {
                    args.push("-D");
                    args.push("package-shell=emit");
                }
            }
            if (bundle.mavenPublication != null || bundle.kmpPublication) {
                // The bundle's publication command writes the Maven repository
                // directory during the pack action, so the compiler writes no
                // artifact of its own (bundle driver spec 59).
                args.push("-D");
                args.push("package-artifacts=none");
            } else {
                args.push("-D");
                args.push("package-artifacts=emit");
                if (noCompileCheck) {
                    args.push("-D");
                    args.push("package-compile-check=none");
                } else if (bundle.target == "ts") {
                    args.push("-D");
                    args.push("package-tsc=" + packageTsc);
                } else if (bundle.target == "kotlin") {
                    args.push("-D");
                    args.push("package-kotlinc=" + packageKotlinc);
                }
            }
        }
        return args;
    }

    public static function isBrbrTarget(target:String):Bool {
        return target == "ts" || target == "kotlin" || target == "rust" || target == "swift" || target == "dart";
    }

    static function pushUniqueCp(args:Array<String>, seen:Array<String>, cpPath:String):Void {
        if (cpPath == "") return;
        for (existing in seen) {
            if (existing == cpPath) return;
        }
        seen.push(cpPath);
        args.push("--cp");
        args.push(cpPath);
    }

    static function forwardHaxeClassPaths(haxeArgs:Array<String>, args:Array<String>, seen:Array<String>):Void {
        var idx = 0;
        while (idx < haxeArgs.length) {
            final harg = haxeArgs[idx];
            if (harg == "-cp" && idx + 1 < haxeArgs.length) {
                pushUniqueCp(args, seen, haxeArgs[idx + 1]);
                idx += 2;
                continue;
            }
            if (StringTools.startsWith(harg, "-cp") && harg.length > 3) {
                pushUniqueCp(args, seen, harg.substr(3));
            }
            idx += 1;
        }
    }

    static function haxeFlagTakesValue(flag:String):Bool {
        return flag == "-cp" || flag == "-p" || flag == "-lib" || flag == "-L"
            || flag == "-D" || flag == "--macro" || flag == "-main" || flag == "-m"
            || flag == "-js" || flag == "-dce" || flag == "-cmd" || flag == "--cwd"
            || flag == "-C" || flag == "-resource" || flag == "-r" || flag == "--define";
    }

    static function extractExplicitRootTypes(haxeArgs:Array<String>):Array<String> {
        final types:Array<String> = [];
        var idx = 0;
        while (idx < haxeArgs.length) {
            final harg = haxeArgs[idx];
            if (haxeFlagTakesValue(harg)) {
                idx += 2;
                continue;
            }
            if (StringTools.startsWith(harg, "-")) {
                idx += 1;
                continue;
            }
            types.push(harg);
            idx += 1;
        }
        return sortedUnique(types);
    }

    static function defineKey(raw:String):String {
        final eq = raw.indexOf("=");
        return eq >= 0 ? raw.substr(0, eq) : raw;
    }

    static function hasDefineKey(defines:Array<String>, key:String):Bool {
        for (existing in defines) {
            if (defineKey(existing) == key) return true;
        }
        return false;
    }

    static function defineValue(defines:Array<String>, key:String):Null<String> {
        var idx = defines.length - 1;
        while (idx >= 0) {
            final entry = defines[idx];
            if (defineKey(entry) == key) {
                final eq = entry.indexOf("=");
                return eq >= 0 ? entry.substr(eq + 1) : "1";
            }
            idx -= 1;
        }
        return null;
    }

    static function setDefine(defines:Array<String>, raw:String):Void {
        final key = defineKey(raw);
        for (idx in 0...defines.length) {
            if (defineKey(defines[idx]) == key) {
                defines[idx] = raw;
                return;
            }
        }
        defines.push(raw);
    }

    static function forwardHaxeDefines(haxeArgs:Array<String>, defines:Array<String>):Void {
        var idx = 0;
        while (idx < haxeArgs.length) {
            final harg = haxeArgs[idx];
            if ((harg == "-D" || harg == "--define") && idx + 1 < haxeArgs.length) {
                setDefine(defines, haxeArgs[idx + 1]);
                idx += 2;
                continue;
            }
            if (StringTools.startsWith(harg, "-D") && harg.length > 2) {
                setDefine(defines, harg.substr(2));
            }
            idx += 1;
        }
    }

    public static function ensureRustF32Features(args:Array<String>):Array<String> {
        var idx = 0;
        var sepIdx = -1;
        while (idx < args.length) {
            final arg = args[idx];
            if (arg == "--") {
                sepIdx = idx;
                break;
            }
            var featList:Null<String> = null;
            if (arg == "--features" && idx + 1 < args.length) {
                featList = args[idx + 1];
                idx += 2;
            } else if (StringTools.startsWith(arg, "--features=")) {
                featList = arg.substr("--features=".length);
                idx += 1;
            } else {
                idx += 1;
            }
            if (featList != null) {
                for (feat in featList.split(",")) {
                    if (StringTools.trim(feat) == "f32") return args.copy();
                }
            }
        }
        if (sepIdx >= 0) {
            return args.slice(0, sepIdx).concat(["--features", "f32"]).concat(args.slice(sepIdx));
        }
        return args.concat(["--features", "f32"]);
    }

    static function pushUniqueSourceRoot(args:Array<String>, seen:Array<String>, rootPath:String):Void {
        if (rootPath == "") return;
        for (existing in seen) {
            if (existing == rootPath) return;
        }
        seen.push(rootPath);
        args.push("--source-root");
        args.push(rootPath);
    }

    static function forwardBundleDefines(bundleDefines:Map<String, driver.BundleSpec.DefineValue>, defines:Array<String>):Void {
        if (bundleDefines == null) return;
        final keys:Array<String> = [];
        for (key in bundleDefines.keys()) keys.push(key);
        for (key in sortedUnique(keys)) {
            final value = bundleDefines.get(key);
            if (value == null) continue;
            switch (value) {
                case Flag:
                    setDefine(defines, key);
                case Value(v):
                    setDefine(defines, key + "=" + v);
            }
        }
    }

    static function testOutputDefineKey(target:String):Null<String> {
        if (target == "kotlin") return "kotlin-test-output";
        if (target == "swift") return "swift-test-output";
        if (target == "dart") return "dart-test-output";
        if (target == "ts") return "ts-test-output";
        return null;
    }

    /** Arguments for the typer stage of the default brbr pipeline. */
    public static function brbrTyperArgs(project:Project, bundle:BundleSpec, birJsonlPath:String, ?discoveredTypes:Array<String>, ?genDir:String):Array<String> {
        final args:Array<String> = [];
        final seenCps:Array<String> = [];
        for (root in project.sourceRoots) {
            pushUniqueCp(args, seenCps, root);
        }
        for (root in bundle.sourceRoots) {
            pushUniqueCp(args, seenCps, root);
        }
        forwardHaxeClassPaths(project.haxeArgs, args, seenCps);
        forwardHaxeClassPaths(bundle.haxeArgs, args, seenCps);
        final selected = sourceSet(project, bundle.sourceSet);
        if (selected != null && selected.packages.length > 0) {
            args.push("--packages");
            args.push(selected.packages.join(","));
        }
        var explicitTypes:Array<String> = [];
        final hasDiscovered = discoveredTypes != null && discoveredTypes.length > 0;
        if (selected != null && (selected.types.length > 0 || hasDiscovered)) {
            for (t in selected.types) explicitTypes.push(t);
            if (discoveredTypes != null) {
                for (t in discoveredTypes) explicitTypes.push(t);
            }
            explicitTypes = Config.applyExcludeTypes(explicitTypes, selected.excludeTypes);
        } else {
            for (t in extractExplicitRootTypes(bundle.haxeArgs)) explicitTypes.push(t);
        }
        if (explicitTypes.length > 0) {
            args.push("--types");
            args.push(sortedUnique(explicitTypes).join(","));
        }
        final defines:Array<String> = [];
        for (define in targetDefaultDefines(bundle.target)) {
            setDefine(defines, define);
        }
        forwardHaxeDefines(project.haxeArgs, defines);
        forwardHaxeDefines(bundle.haxeArgs, defines);
        forwardBundleDefines(bundle.defines, defines);
        final outputKey = bundle.target + "-output";
        if (bundle.target != "haxe" && genDir != null && genDir != "" && !hasDefineKey(defines, outputKey)) {
            setDefine(defines, outputKey + "=" + genDir);
        }
        if (bundle.precision == "f32") {
            setDefine(defines, "float-precision=f32");
        }
        for (define in defines) {
            args.push("-D");
            args.push(define);
        }
        args.push("--emit-bir-jsonl");
        args.push(birJsonlPath);
        return args;
    }

    /** Arguments for the brbr emission stage of the default brbr pipeline. */
    public static function brbrEmitArgs(project:Project, bundle:BundleSpec, birJsonlPath:String, genDir:String,
        pack:Bool = false, depFilePath:Null<String> = null, ?extraDefines:Array<String>, packageTsc:Null<String> = null,
        genTestsDir:Null<String> = null, packageKotlinc:Null<String> = null, noCompileCheck:Bool = false):Array<String> {
        final args:Array<String> = [
            "--bir", birJsonlPath,
            "--target", bundle.target,
            "--out-dir", genDir
        ];
        final seenSourceRoots:Array<String> = [];
        for (root in project.sourceRoots) {
            pushUniqueSourceRoot(args, seenSourceRoots, root);
        }
        for (root in bundle.sourceRoots) {
            pushUniqueSourceRoot(args, seenSourceRoots, root);
        }
        final defines:Array<String> = [];
        for (define in targetDefaultDefines(bundle.target)) {
            setDefine(defines, define);
        }
        forwardHaxeDefines(project.haxeArgs, defines);
        forwardHaxeDefines(bundle.haxeArgs, defines);
        forwardBundleDefines(bundle.defines, defines);
        if (bundle.runtime != null) {
            if (bundle.runtime.importPath != null && bundle.runtime.importPath != "" && !hasDefineKey(defines, "runtime-import")) {
                setDefine(defines, "runtime-import=" + bundle.runtime.importPath);
            }
            if (bundle.runtime.emit != null && bundle.runtime.emit != "" && !hasDefineKey(defines, "runtime-emit")) {
                setDefine(defines, "runtime-emit=" + bundle.runtime.emit);
            }
        }
        if (bundle.packageMavenGroup != "" && !hasDefineKey(defines, "package-group")) {
            setDefine(defines, "package-group=" + bundle.packageMavenGroup);
        }
        if (bundle.packageArtifactStem != null && bundle.packageArtifactStem != ""
            && !hasDefineKey(defines, "package-artifact-stem") && !hasDefineKey(defines, "artifact-stem")) {
            setDefine(defines, "package-artifact-stem=" + bundle.packageArtifactStem);
        }
        if (bundle.packageShell != null && bundle.packageShell != "" && !hasDefineKey(defines, "package-shell")) {
            setDefine(defines, "package-shell=" + bundle.packageShell);
        }
        if (bundle.swiftTestImport != null && bundle.swiftTestImport != "" && !hasDefineKey(defines, "swift-test-import")) {
            setDefine(defines, "swift-test-import=" + bundle.swiftTestImport);
        }
        if (bundle.emitOrigins == true) {
            if (bundle.target == "kotlin" && !hasDefineKey(defines, "kotlin_emit_origins")) {
                setDefine(defines, "kotlin_emit_origins");
            } else if (bundle.target == "swift" && !hasDefineKey(defines, "swift_emit_origins")) {
                setDefine(defines, "swift_emit_origins");
            }
        }
        final outputKey = bundle.target + "-output";
        if (bundle.target != "haxe" && genDir != "" && !hasDefineKey(defines, outputKey)) {
            setDefine(defines, outputKey + "=" + genDir);
        }
        final testOutputKey = testOutputDefineKey(bundle.target);
        if (bundle.hasTests && testOutputKey != null && genTestsDir != null && genTestsDir != ""
            && !hasDefineKey(defines, testOutputKey)) {
            setDefine(defines, testOutputKey + "=" + genTestsDir);
        }
        if (bundle.target == "rust" && !hasDefineKey(defines, "rust-package-name")) {
            var rustPkgName = bundle.packageName;
            if (rustPkgName == "") {
                final explicitPkgName = defineValue(defines, "package-name");
                if (explicitPkgName != null && explicitPkgName != "") {
                    rustPkgName = explicitPkgName;
                }
            }
            if (rustPkgName != "") {
                setDefine(defines, "rust-package-name=" + rustPkgName);
            }
        }
        if (bundle.precision == "f32") {
            setDefine(defines, "float-precision=f32");
        }
        if (pack) {
            setDefine(defines, "package-name=" + bundle.packageName);
            setDefine(defines, "package-version=" + bundle.packageVersion);
            if (bundle.packageLicense != "") {
                setDefine(defines, "package-license=" + bundle.packageLicense);
            }
            if ((bundle.packageShell == null || bundle.packageShell == "") && !hasDefineKey(defines, "package-shell")) {
                setDefine(defines, "package-shell=emit");
            }
            if (bundle.mavenPublication != null || bundle.kmpPublication) {
                // The bundle's publication command writes the Maven repository
                // directory during the pack action, so the compiler writes no
                // artifact of its own (bundle driver spec 59).
                setDefine(defines, "package-artifacts=none");
            } else {
                setDefine(defines, "package-artifacts=emit");
                if (noCompileCheck) {
                    setDefine(defines, "package-compile-check=none");
                } else if (bundle.target == "ts" && packageTsc != null && packageTsc != "") {
                    setDefine(defines, "package-tsc=" + packageTsc);
                } else if (bundle.target == "kotlin" && packageKotlinc != null && packageKotlinc != "") {
                    setDefine(defines, "package-kotlinc=" + packageKotlinc);
                }
            }
        }
        if (depFilePath != null && depFilePath != "") {
            setDefine(defines, "package-dependency-file=" + depFilePath);
        }
        if (extraDefines != null) {
            for (define in extraDefines) {
                setDefine(defines, define);
            }
        }
        for (define in defines) {
            args.push("-D");
            args.push(define);
        }
        return args;
    }

    public static function testable(bundles:Array<BundleSpec>):Array<BundleSpec> {
        return [for (bundle in bundles) if (bundle.hasTests) bundle];
    }

    public static function comparable(bundles:Array<BundleSpec>):Array<BundleSpec> {
        return [for (bundle in bundles) if (bundle.hasComparison) bundle];
    }

    public static function packable(bundles:Array<BundleSpec>):Array<BundleSpec> {
        return [for (bundle in bundles) if (bundle.packageName != "") bundle];
    }
}

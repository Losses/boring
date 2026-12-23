package rustcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import AssetModules;
import CompilationUnits;
import PolicyQueries;
import TestApplicability;
import reflaxe.BaseCompiler.BaseCompilerFileOutputType;
import reflaxe.PluginCompiler;
import reflaxe.ReflectCompiler;
import reflaxe.data.ClassFuncData;
import reflaxe.data.ClassVarData;
import reflaxe.data.EnumOptionData;
import StaticReferenceScan;
import TestClassFlush;
import EmitSink;

/**
    reflaxe plugin producing the Rust target of the translatable subset.

    Output layout is one file per Haxe module inside the package's
    directory, plus a `mod.rs` per package, plus a root `lib.rs` and
    runtime shims when referenced, all written through the framework's
    output manager so `-D rust-output=<dir>` controls placement.
**/
class Compiler extends PluginCompiler<Compiler> {
    /** Module path to declaration parts, in arrival order. */
    final parts:Map<String, Array<String>> = [];

    /**
        Snake-case names of the resident runtime files emitResidentModule
        actually wrote in this run, in emission order. The runtime/mod.rs
        module list is derived from this record, never recomputed from
        shim usage: a `pub mod` line for a resident whose file emission
        skipped (module not typed, no compiled parts) would hand rustc an
        E0583 dangling module declaration.
    **/
    final emittedResidentMods:Array<String> = [];

    /** Module path to emission context. */
    /** Module path to emission context. */
    final contexts:Map<String, RustDecl> = [];

    final state:RustEmissionState;

    var current:Null<RustDecl> = null;
    var emissionPlan:Null<RustEmissionPlan> = null;

    /**
        Test-group crates this compilation wrote under tests/. Each group
        holds a bounded slice of the test classes, so no single crate
        monomorphizes the whole suite. packageManifest() declares them as
        workspace members and default members.
    **/
    final groupCrates:Array<{path:String, packageName:String, defaultMember:Bool}> = [];

    function saveTreeFile(path:String, content:String):Void {
        final folded = wrapGeneratedSource(content);
        PackageArtifacts.saveTreeFile(output, path, folded.wrapped);
        writeOriginSidecar(path, content, folded.wrapped, folded.foldMap);
    }

    function wrapGeneratedSource(content:String):{wrapped:String, foldMap:Array<Int>} {
        final wrapped:Array<String> = [];
        final foldMap:Array<Int> = [];
        var origLineIndex = 0;
        for (line in content.split("\n")) {
            var rest = line;
            while (rest.length > 280) {
                // Break only at a top-level comma. The old cutter also
                // took any space before the limit, which could fall inside
                // a slice, a cast, or a call like `.contains(`; the fold
                // ParenFold.strip applies afterwards then reads the split
                // group as a doubled-paren pair and peels it. A comma
                // inside any bracket group is not top level, so `((..))`,
                // `a..=b`, and method-call arguments survive the wrap.
                // Without a fitting top-level comma the line stays long:
                // wrapping serves the width limit, never the other way
                // around. (ParenFold)
                var quote = false;
                var escaped = false;
                var cut = -1;
                var depth = 0;
                var i = 0;
                while (i < rest.length && i <= 280) {
                    final c = rest.charAt(i);
                    if (quote) {
                        if (escaped) escaped = false;
                        else if (c == "\\") escaped = true;
                        else if (c == '"') quote = false;
                    } else if (c == '"') {
                        quote = true;
                    } else if (c == "(" || c == "[") {
                        depth++;
                    } else if (c == ")" || c == "]") {
                        if (depth > 0) depth--;
                    } else if (c == ',' && depth == 0) {
                        cut = i;
                    }
                    i++;
                }
                if (cut < 1)
                    break;
                wrapped.push(rest.substr(0, cut + 1));
                foldMap.push(origLineIndex);
                rest = StringTools.ltrim(rest.substr(cut + 1));
            }
            wrapped.push(rest);
            foldMap.push(origLineIndex);
            origLineIndex++;
        }
        return {wrapped: ParenFold.strip(wrapped.join("\n")), foldMap: foldMap};
    }


    public static function use() {
        if (Context.defined("rust_emit_origins"))
            EmitSink.activate();
        final compiler = new Compiler();
        haxe.macro.Context.onAfterTyping(ValueTypeSupport.validateModules);
        haxe.macro.Context.onAfterTyping(compiler.preScan);
        // runtime.StringTools backs the StringTools statics that have no
        // inline lowering (lpad, rpad, ltrim, rtrim, replace, ...). The
        // target rewrites those static calls into the runtime module, which
        // Haxe never types from a business reference, so force it here like
        // the Kotlin target forces runtime.TestCore. A build without a
        // runtime-import define has no way to reference the runtime package.
        //
        // Force the WHOLE resident set. An example entry reaches only the modules
        // it happens to touch, and a consumer build whose entry list omits the
        // `runtime.*` roots still references these through the std extern
        // interface, and `keep` cannot substitute because it only protects an
        // already-typed module from DCE. Forcing only two of the six left
        // `runtime.Graphemes` / `runtime.SortedTable` / `runtime.TestCore`
        // absent, so such a consumer emitted references to files that were
        // never typed (tests/haxe/resident-consumer-closure, variant a).
        if (RuntimeConfig.importName() != null) {
            for (resident in RuntimeResidents.MODULES)
                if (Context.getType(resident) == null)
                    throw 'rust resident module not typed: ' + resident;
            for (resident in RuntimeResidents.TEST_MODULES)
                if (Context.getType(resident) == null)
                    throw 'rust resident module not typed: ' + resident;
        }
        ReflectCompiler.AddCompiler(compiler, {
            fileOutputType: BaseCompilerFileOutputType.Manual,
            fileOutputExtension: ".rs",
            outputDirDefineName: "rust-output",
            unwrapTypedefs: false,
            normalizeEIE: false,
            preventRepeatVars: false,
            ignoreExterns: true,
        });
    }

    public function new() {
        super();
        state = new RustEmissionState();
        RustSymbols.resetReferences();
    }

    // ------------------------------------------------------------------
    // Declarations
    // ------------------------------------------------------------------

    public function compileClassImpl(classType:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Null<String> {
        AssetModules.registerClass(classType);
        // Resident runtime modules live under src/, outside the
        // intercepted source roots, and still compile: each target lists
        // them in its hxml so typing reaches them (RuntimeResidents).
        final isResident = RuntimeResidents.isResident(classType.module);
        final valueType = ValueTypeSupport.infoOfClass(classType);
        if (valueType != null) {
            if (!ValueTypeSupport.isValidAbstract(valueType.abstractType)) {
                return null;
            }
            StaticFunctionMarkers.validateAll(funcFields);
            final decl = contextFor(classType.module);
            final result = decl.valueTypeDecl(classType, valueType, varFields, funcFields);
            parts.get(classType.module).push(result);
            RustSymbols.emitted({module: classType.module, name: valueType.name});
            return result;
        }
        if (classType.module == "std.Result" && classType.name == "ResultTools") {
            return null;
        }
        if (classType.isExtern || (!isResident && !inSourceScope(classType.pos))) {
            return null;
        }
        SealedVariantHelper.validateClass(classType);
        if (isSyntheticImpl(classType.name)) {
            // A synthetic abstract-implementation class emits only when a
            // generated reference names its statics (`Name_Impl_::field`):
            // a sub-type abstract whose non-inline static another module
            // calls needs the `_Impl_` to resolve (features/49). The
            // referenced-module set comes from the emission plan.
            // Unreferenced synthetic impls (including fully-inline
            // integrated abstracts) stay dropped.
            if (!emissionPlan.isImplModuleReferenced(classType.module)) {
                return null;
            }
        } else if (!classType.isInterface && isInlineOnly(classType, varFields, funcFields)) {
            return null;
        }
        StaticFunctionMarkers.validateAll(funcFields);
        // A private static no emitted code reaches stays out of the module:
        // @:keep on whole classes would otherwise emit it as dead text.
        funcFields = [for (f in funcFields) if (includeStaticFunc(classType, f)) f];

        var hasTestMethods = false;
        for (f in funcFields) {
            if (f.field.meta.has(":test")) {
                hasTestMethods = true;
                break;
            }
        }

        if (hasTestMethods) {
            final sortedFuncs = funcFields.copy();
            sortedFuncs.sort((a, b) -> Reflect.compare(Context.getPosInfos(a.field.pos).min, Context.getPosInfos(b.field.pos).min));

            // Test classes carry test functions and nothing else (feature
            // spec 27); shared logic belongs in an ordinary class, whose
            // member lowering every target already renders.
            for (v in varFields) {
                Context.error("test class "
                    + classType.name
                    + " carries a non-test member "
                    + v.field.name
                    + "; shared logic belongs in an ordinary class",
                    v.field.pos);
            }
            for (f in sortedFuncs) {
                if (TestClassFlush.isEntry(f)) {
                    // The conventional per-class flush entry (feature spec
                    // 27) emits nothing here: this runner registers one call
                    // per @:test function and holds no class instance.
                    TestClassFlush.validate(f, classType.name);
                    continue;
                }
                if (!f.field.meta.has(":test")) {
                    Context.error("test class " + classType.name + " carries a non-test member " + f.field.name + "; shared logic belongs in an ordinary class",
                        f.field.pos);
                }
                TestApplicability.validate(f.field);
                final id = classType.module + "." + f.field.name;
                if (!f.field.isPublic) {
                    Context.error("Test function " + id + " must be public", f.field.pos);
                }
                if (!f.isStatic) {
                    Context.error("Test function " + id + " must be static", f.field.pos);
                }
                if (f.args.length != 0) {
                    Context.error("Test function " + id + " must take no arguments and return Void", f.field.pos);
                }
                final isVoid = switch (Context.follow(f.ret)) {
                    case TAbstract(a, _): a.get().name == "Void";
                    case TEnum(e, params): e.get().module == "std.Result" && e.get().name == "Result" && params.length == 2;
                    case _: false;
                };
                if (!isVoid) {
                    Context.error("Test function " + id + " must take no arguments and return Void or std.Result<T, E>", f.field.pos);
                }
            }
            state.testModules.set(classType.module, true);
        }

        final decl = contextFor(classType.module);
        final result = decl.classDecl(classType, varFields, funcFields);
        if (result != null && result.length > 0) {
            parts.get(classType.module).push(result);
            RustSymbols.emitted({module: classType.module, name: classType.name});
        }
        return result;
    }

    /**
        Every member passes except an unreferenced private static function:
        public members, tests, and instance members emit regardless, and a
        private static referenced anywhere in the compiled program emits as
        well. The emission plan answers this at both scan and emission time.
    **/
    function includeStaticFunc(cls:ClassType, f:ClassFuncData):Bool {
        // @:keep arrives here injected wholesale by haxe.macro.Compiler.keep
        // on every field of the kept class; retaining the class itself already
        // carried the public members, and an unreferenced private static
        // would emit as dead text. The emission plan answers from the
        // static-reference scan, pre-computed at preScan.
        return emissionPlan.shouldEmitStaticField(cls, f.field, f.isStatic);
    }

    public function compileEnumImpl(enumType:EnumType, options:Array<EnumOptionData>):Null<String> {
        if (RustType.isStdResultEnum(enumType)) {
            return null;
        }
        if (!inSourceScope(enumType.pos)) {
            return null;
        }
        SealedVariantHelper.validateEnum(enumType);
        if (state.payloadEnumOwners.exists(RustEmissionState.identityKey(enumType.module, enumType.name))) {
            return null;
        }
        final decl = contextFor(enumType.module);
        final result = decl.enumDecl(enumType, options);
        if (result != null && result.length > 0) {
            parts.get(enumType.module).push(result);
            RustSymbols.emitted({module: enumType.module, name: enumType.name});
        }
        return result;
    }

    public override function compileTypedef(def:DefType):Null<String> {
        if (!inSourceScope(def.pos)) {
            return null;
        }
        SealedVariantHelper.validateTypedef(def);
        final decl = contextFor(def.module);
        final result = decl.typedefDecl(def);
        if (result != null && result.length > 0) {
            parts.get(def.module).push(result);
            RustSymbols.emitted({module: def.module, name: def.name});
        }
        return result;
    }

    public function compileExpressionImpl(e:TypedExpr, topLevel:Bool):Null<String> {
        final decl = current != null ? current : new RustDecl("eval", state);
        return topLevel ? decl.topLevelStatements(e) : decl.rawExpression(e);
    }

    // ------------------------------------------------------------------
    // Output
    // ------------------------------------------------------------------

    public override function generateFilesManually() {
        // The rust emitter renders every Float as the crate alias, so it no
        // longer branches on the precision mode; this call stays as the generation-time
        // validation of the float-precision define (f64/f32) and as the
        // registered shared-mechanism consumption (SemanticPassRegistry).
        FloatPrecision.isF32();
        // Requirement 6: every render-time write to state.referencedImpls
        // (RustExpr.hx static call sites) must already be in the emission
        // plan's referenced-impl set; a miss means the pre-scan root-set
        // walk missed a reference, so scanFallibility skipped a module's
        // error registration. Halt before emitting anything.
        emissionPlan.assertReferencedImplsSuperset(state.referencedImpls);
        final modules = [];
        for (module in parts.keys())
            modules.push(module);
        modules.sort(Reflect.compare);
        CompilationUnits.dumpIfRequested(modules);

        final mainPackages:Map<String, Array<String>> = [];
        final mainChildren:Map<String, Array<String>> = [];
        // Every test class becomes its own crate under a semantic path
        // (tests/<source directory>/<test class>/), carrying its support
        // closure. The library crate stays free of test code, and no crate
        // monomorphizes the whole suite.
        final renderedTestModules:Map<String, String> = [];
        final testClassNames:Array<String> = [];
        final mainCrate = PackageShell.name().split("-").join("_");
        RustSymbols.mainEmittedTestModules = [];

        for (module in modules) {
            if (PackageDependencies.crateOf(module) != null) {
                // Provided by a dependency crate; the dependant imports it
                // no copy is written.
                continue;
            }
            // A payload enum and its exception can share one Haxe module; that
            // self-map must not suppress the module that owns both declarations.
            final emittedElsewhere = state.payloadEnumEmittedIn(module);
            if (emittedElsewhere != null && emittedElsewhere != module) {
                continue;
            }
            if (RuntimeResidents.isResident(module)) {
                // The mod.rs line follows the file: a resident counts as a
                // runtime module only when its file was actually written.
                if (emitResidentModule(module, contexts.get(module)))
                    emittedResidentMods.push(RustImports.toSnakeCase(moduleLeafName(module)));
                continue;
            }
            final decl = contexts.get(module);
            var body = ParenFold.strip(parts.get(module).join("\n\n"));
            final synthetic = syntheticErrorDecls(module);
            if (synthetic.length > 0)
                body = synthetic + (body.length > 0 ? "\n\n" + body : "");
            final imports = decl.renderImportsFiltered(body);
            final isTestUnit = isRustTestUnit(module);
            final isTestClass = state.testModules.exists(module);
            var content = imports + (imports.length > 0 ? "\n" : "") + body + "\n";
            // A module whose declarations all lower to a primitive or a
            // built-in (ReadOnlyArray -> Vec<T>) produces no Rust items, yet
            // it was still registered and would emit an empty .rs file plus a
            // pub-use glob that rustc flags as an unused import. Skip the
            // empty module so its file and its glob re-export never appear.
            // (EmptyModuleSkip)
            if (StringTools.trim(content).length == 0)
                continue;
            if (isTestUnit) {
                renderedTestModules.set(module, markTestSourceCratePaths(content));
                if (isTestClass)
                    testClassNames.push(module);
            } else {
                saveTreeFile(modulePath(module), content);
                addPackage(module, mainPackages, mainChildren);
            }
        }

        final modulesFile = haxe.macro.Context.definedValue("package-modules-file");
        if (modulesFile != null && modulesFile != "") {
            // Haxe module names for dependant bundles: file paths are
            // snake_case and cannot be turned back into declaration names.
            final names = [];
            for (module in modules) {
                if (isRustTestUnit(module)) continue;
                if (RuntimeResidents.isResident(module)) continue;
                if (PackageDependencies.crateOf(module) != null) continue;
                names.push(module);
            }
            names.sort(Reflect.compare);
            sys.io.File.saveContent(modulesFile, names.length == 0 ? "" : names.join("\n") + "\n");
        }

        // The Haxe tests package owns the generated test helper; every
        // per-test crate includes it.
        var hasHaxeTestsPackage = false;
        for (m in modules) {
            if (m == "tests" || StringTools.startsWith(m, "tests.")) {
                hasHaxeTestsPackage = true;
                break;
            }
        }
        final emitTestHelper = hasHaxeTestsPackage || state.usesTestHelper;
        final testHelperContent = emitTestHelper ? generateTestHelperContent() : null;

        // Test-unit reference graph for the per-test support closure.
        final testUnitRefs:Map<String, Array<String>> = [];
        for (entry in RustSymbols.recordedModuleReferences()) {
            if (!isRustTestUnit(entry.fromModule) || !isRustTestUnit(entry.targetModule))
                continue;
            if (!testUnitRefs.exists(entry.fromModule))
                testUnitRefs.set(entry.fromModule, []);
            testUnitRefs.get(entry.fromModule).push(entry.targetModule);
        }

        final assets = AssetModules.pendingAssets();
        testClassNames.sort(Reflect.compare);
        final usedCratePaths:Map<String, Bool> = [];
        for (testClass in testClassNames) {
            final sourceDir = sourceDirOf(testClass);
            final leaf = moduleLeafName(testClass);
            final baseDir = "tests/" + (sourceDir == "" ? "" : sourceDir + "/") + leaf;
            var testPath = baseDir + "/";
            var supportPath = baseDir + "_support/";
            var suffix = 2;
            while (usedCratePaths.exists(testPath) || usedCratePaths.exists(supportPath)) {
                testPath = baseDir + "_" + suffix + "/";
                supportPath = baseDir + "_support_" + suffix + "/";
                suffix++;
            }
            usedCratePaths.set(testPath, true);
            usedCratePaths.set(supportPath, true);
            final baseName = PackageShell.name() + "-tests-" + (sourceDir == "" ? "" : sourceDir.split("/").join("-") + "-") + leaf.split("_").join("-");
            final testPackageName = baseName;
            final supportPackageName = baseName + "-support";
            final testDepDepth = testPath.split("/").filter(s -> s != "").length;
            var testDepPath = "..";
            for (i in 1...testDepDepth)
                testDepPath += "/..";
            final supportDepDepth = supportPath.split("/").filter(s -> s != "").length;
            var supportDepPath = "..";
            for (i in 1...supportDepDepth)
                supportDepPath += "/..";
            final suffixName = testPath.split("/").filter(s -> s != "").pop();
            final supportRelPath = "../" + supportPath.split("/").filter(s -> s != "").pop();

            // The support crate is a normal library of the test class's
            // support closure. It is a workspace member but not a default
            // member, so cargo build never compiles it; the test crate pulls
            // it in as a dev-dependency for the test build only.
            final closure = testModuleClosure(testClass, testUnitRefs, emitTestHelper);
            final sp:Map<String, Array<String>> = [];
            final sc:Map<String, Array<String>> = [];
            final emittedSupport:Map<String, Bool> = [];
            for (m in closure) {
                if (emittedSupport.exists(m))
                    continue;
                final c = renderedTestModules.get(m);
                if (c == null)
                    continue;
                saveTreeFile(supportPath + modulePath(m), resolveSentinels(c, mainCrate, "crate"));
                addPackage(m, sp, sc);
                emittedSupport.set(m, true);
                for (asset in assets) {
                    if (asset.module != m)
                        continue;
                    final dir = haxe.io.Path.directory(modulePath(m));
                    PackageArtifacts.saveTreeFile(output, supportPath + dir + "/" + asset.file, asset.content);
                }
            }
            if (emitTestHelper) {
                final helper = resolveSentinels(markTestSourceCratePaths(testHelperContent), mainCrate, "crate");
                saveTreeFile(supportPath + "tests/test_helper.rs", helper);
                if (!sp.exists("tests"))
                    sp.set("tests", []);
                if (sp.get("tests").indexOf("test_helper") < 0)
                    sp.get("tests").push("test_helper");
                registerPackagePath("tests", sc);
            }
            generatePackageTree(sp, sc, supportPath);
            generateSupportLib(sp, sc, supportPath);
            saveTreeFile(supportPath + "Cargo.toml", supportManifest(supportPackageName, supportDepPath));
            groupCrates.push({path: supportPath, packageName: supportPackageName, defaultMember: false});

            // The test crate holds only the test class. Its test-unit
            // references name the support crate; main-unit references name
            // the library crate.
            final tp:Map<String, Array<String>> = [];
            final tc:Map<String, Array<String>> = [];
            final c = renderedTestModules.get(testClass);
            final supportCrate = supportPackageName.split("-").join("_");
            saveTreeFile(testPath + modulePath(testClass), resolveSentinels(c, mainCrate, supportCrate, supportCrate));
            addPackage(testClass, tp, tc);
            for (asset in assets) {
                if (asset.module != testClass)
                    continue;
                final dir = haxe.io.Path.directory(modulePath(testClass));
                PackageArtifacts.saveTreeFile(output, testPath + dir + "/" + asset.file, asset.content);
            }
            generateTestGroupTree(tp, tc, testPath);
            generateTestGroupLib(tp, tc, testPath);
            saveTreeFile(testPath + "Cargo.toml", testCrateManifest(testPackageName, testDepPath, supportPackageName, supportRelPath));
            groupCrates.push({path: testPath, packageName: testPackageName, defaultMember: true});
        }

        generatePackageTree(mainPackages, mainChildren, "");

        // Emit runtime shims
        emitShim("haxe.io.FPHelper", "fp_helper.rs", RustRuntime.FP_HELPER_SOURCE);
        emitShim("haxe.io.BytesBuffer", "bytes_buffer.rs", RustRuntime.BYTES_BUFFER_SOURCE);
        emitShim("haxe.Exception", "exception.rs", RustRuntime.EXCEPTION_SOURCE);
        emitShim("std.Console", "console.rs", RustRuntime.CONSOLE_SOURCE);
        emitShim("std.Env", "env.rs", RustRuntime.ENV_SOURCE);
        emitShim("std.Fs", "fs.rs", RustRuntime.FS_SOURCE);
        emitShim("std.Process", "process.rs", RustRuntime.PROCESS_SOURCE);
        emitShim("std.Functional", "functional.rs", RustRuntime.functionalSource());
        emitShim("std.IntText", "int_text.rs", RustRuntime.INT_TEXT_SOURCE);
        emitShim("std.ReadOnlyArray", "shared_slice.rs", RustRuntime.SHARED_SLICE_SOURCE);
        emitShim(RustTestBinding.externModule(), RustTestBinding.shimPath(), RustRuntime.TEST_SOURCE);

        final emitDir = RuntimeConfig.emitDir();
        if (emitDir != null && hasAnyShim()) {
            final runtimeMods = [];
            if (state.shimsUsed.exists("haxe.io.FPHelper"))
                runtimeMods.push("fp_helper");
            if (state.shimsUsed.exists("haxe.io.BytesBuffer"))
                runtimeMods.push("bytes_buffer");
            if (state.shimsUsed.exists("haxe.Exception"))
                runtimeMods.push("exception");
            if (state.shimsUsed.exists("std.Console"))
                runtimeMods.push("console");
            if (state.shimsUsed.exists("std.Env"))
                runtimeMods.push("env");
            if (state.shimsUsed.exists("std.Fs"))
                runtimeMods.push("fs");
            if (state.shimsUsed.exists("std.Process"))
                runtimeMods.push("process");
            if (state.shimsUsed.exists("std.Functional"))
                runtimeMods.push("functional");
            if (state.shimsUsed.exists("std.IntText"))
                runtimeMods.push("int_text");
            if (state.shimsUsed.exists("std.ReadOnlyArray"))
                runtimeMods.push("shared_slice");
            // The test shim file (RustTestBinding.shimPath, written above by
            // emitShim) is declared on shim usage like the other shims. The
            // compiled resident files (test_core, u_string, string_tools,
            // graphemes, grapheme_walk, sorted_table) are declared from
            // emittedResidentMods below: emitResidentModule recorded each
            // one only when its file was actually written, so a module line
            // can never name a file rustc will not find.
            final testUsed = RuntimeResidents.externsOf("runtime.TestCore").filter(m -> state.shimsUsed.exists(m));
            if (testUsed.length > 0)
                runtimeMods.push("test");
            for (m in emittedResidentMods)
                runtimeMods.push(m);
            runtimeMods.sort(Reflect.compare);
            final rtLines = [];
            for (m in runtimeMods)
                rtLines.push("pub mod " + m + ";");
            // No glob re-exports: generated code references every runtime
            // declaration by its qualified path, and re-exporting two
            // modules that share a function name (ustring and graphemes
            // both define count, at, slice) is an ambiguous re-export.
            saveTreeFile(RuntimeConfig.emitPath(emitDir, "mod.rs"), rtLines.join("\n") + "\n");
        }

        // Generate root lib.rs
        final libLines = [];
        libLines.push('#[cfg(feature = "f32")]');
        libLines.push("pub type TiqianFloat = f32;");
        libLines.push('#[cfg(not(feature = "f32"))]');
        libLines.push("pub type TiqianFloat = f64;");
        libLines.push('#[cfg(feature = "f32")]');
        libLines.push("pub type TiqianBits = u32;");
        libLines.push('#[cfg(not(feature = "f32"))]');
        libLines.push("pub type TiqianBits = u64;");
        libLines.push('#[cfg(feature = "f32")]');
        libLines.push("pub const TIQIAN_NAN_BITS: u32 = 0x7fc00000;");
        libLines.push('#[cfg(not(feature = "f32"))]');
        libLines.push("pub const TIQIAN_NAN_BITS: u64 = 0x7ff8000000000000;");
        libLines.push("pub const TIQIAN_ZERO_BITS: TiqianBits = 0;");
        libLines.push("");
        final rootPackages:Array<String> = mainChildren.get("") == null ? [] : mainChildren.get("").copy();
        rootPackages.sort(Reflect.compare);
        // Modules at the root (a module with no Haxe package) are module leaves
        // emitted beside the crate root. They are declared here directly, not
        // as package children, so a root module can never be dropped from the
        // crate entry. (RustRootModuleRegistration)
        final rootModules:Array<String> = mainPackages.get("") == null ? [] : mainPackages.get("").copy();
        rootModules.sort(Reflect.compare);
        // A module at the root and a root package can share one snake-case
        // module name (a class `Consumer` and a package `consumer.*`). Both
        // would map to `pub mod consumer;`, which rustc rejects with E0428/E0761.
        // Reject that collision here with a named diagnostic, so no duplicate
        // module declaration is emitted. (RustRootModuleRegistration)
        for (m in rootModules) {
            if (rootPackages.indexOf(m) >= 0)
                Context.error("root module '" + m + "' collides with a root package of the same name; rename one to avoid a duplicate `pub mod " + m + ";`", Context.currentPos());
            if (emitDir != null && hasAnyShim() && m == emitDir)
                Context.error("root module '" + m + "' collides with the runtime shim module; rename the root module", Context.currentPos());
        }
        for (p in rootPackages)
            libLines.push("pub mod " + p + ";");
        for (m in rootModules)
            libLines.push("pub mod " + m + ";");
        if (emitDir != null && hasAnyShim()) {
            libLines.push("pub mod " + emitDir + ";");
        }
        libLines.push("");
        for (p in rootPackages)
            libLines.push("pub use " + p + "::*;");
        for (m in rootModules)
            libLines.push("pub use " + m + "::*;");
        saveTreeFile("lib.rs", libLines.join("\n") + "\n");

        RustSymbols.checkAll();

        final referJson = EmitSink.writeReferEvents();
        if (referJson != null) {
            output.saveFile("refer.emit-origin.json", referJson);
            PackageArtifacts.record("refer.emit-origin.json", referJson);
        }

        if (PackageShell.enabled()) {
            saveTreeFile("Cargo.toml", packageManifest());
        }
        if (PackageArtifacts.enabled()) {
            PackageArtifacts.requireShell();
            // The crate carries one top-level <artifact stem>-<version>/
            // directory: cargo's registry install rejects a member outside
            // it (feature spec 25).
            PackageArtifacts.emitTarGz(Context.definedValue("rust-output"), ".crate", null, true);
        }
    }

    /**
        Marks the crate::-rooted paths of a test-unit source. RustSymbols
        already rendered cross-crate targets with MAIN_PREFIX/TEST_PREFIX;
        the remaining crate:: paths are the emitter's hardcoded runtime and
        alias references, all of which name the library crate. String
        literals are copied verbatim.
    **/
    function markTestSourceCratePaths(content:String):String {
        final needle = "crate::";
        final out = new StringBuf();
        var i = 0;
        while (i < content.length) {
            final c = content.charAt(i);
            if (c == '"') {
                out.add(c);
                i++;
                while (i < content.length) {
                    final d = content.charAt(i);
                    out.add(d);
                    i++;
                    if (d == "\\") {
                        if (i < content.length) {
                            out.add(content.charAt(i));
                            i++;
                        }
                    } else if (d == '"') {
                        break;
                    }
                }
            } else if (c == "c" && i + needle.length <= content.length && content.substr(i, needle.length) == needle) {
                out.add(RustSymbols.MAIN_PREFIX);
                i += needle.length;
            } else {
                out.add(c);
                i++;
            }
        }
        return out.toString();
    }

    /** Substitutes the crate names for the cross-crate path markers. */
    function resolveSentinels(content:String, mainCrate:String, testCrate:String, ?supportCrate:String):String {
        var out = StringTools.replace(content, RustSymbols.MAIN_PREFIX, mainCrate + "::");
        out = StringTools.replace(out, RustSymbols.TEST_PREFIX, testCrate + "::");
        if (supportCrate != null)
            out = StringTools.replace(out, RustSymbols.SUPPORT_PREFIX, supportCrate + "::");
        return out;
    }

    /** Adds a module to a package map and records its package chain. */
    function addPackage(module:String, packages:Map<String, Array<String>>, children:Map<String, Array<String>>):Void {
        final pack = packageOf(module);
        if (!packages.exists(pack))
            packages.set(pack, []);
        packages.get(pack).push(moduleLeafName(module));
        registerPackagePath(pack, children);
    }

    /** Writes one mod.rs layer per package under prefix. */
    function generatePackageTree(packages:Map<String, Array<String>>, children:Map<String, Array<String>>, prefix:String, ?testModules:Map<String, Bool>):Void {
        final allPackages:Map<String, Bool> = [];
        for (pack in packages.keys())
            allPackages.set(pack, true);
        for (pack in children.keys())
            allPackages.set(pack, true);
        for (pack in allPackages.keys()) {
            if (pack == "")
                continue;
            final modNames:Array<String> = packages.get(pack) == null ? [] : packages.get(pack).copy();
            final childNames:Array<String> = children.get(pack) == null ? [] : children.get(pack).copy();
            modNames.sort(Reflect.compare);
            childNames.sort(Reflect.compare);
            final lines = ["#![allow(ambiguous_glob_reexports)]", ""];
            for (child in childNames)
                lines.push("pub mod " + child + ";");
            for (m in modNames) {
                if (testModules != null && testModules.exists(pack + "." + m))
                    lines.push("#[cfg(test)]");
                lines.push("pub mod " + m + ";");
            }
            lines.push("");
            for (child in childNames)
                lines.push("pub use " + child + "::*;");
            for (m in modNames) {
                if (testModules != null && testModules.exists(pack + "." + m))
                    lines.push("#[cfg(test)]");
                lines.push("pub use " + m + "::*;");
            }
            final modPath = prefix + pack.split(".").map(RustImports.toSnakeCase).join("/") + "/mod.rs";
            saveTreeFile(modPath, lines.join("\n") + "\n");
        }
    }

    /** Writes one test-group crate root; every module is cfg(test). */
    function generateTestGroupLib(packages:Map<String, Array<String>>, children:Map<String, Array<String>>, path:String):Void {
        final lines = ["#![allow(ambiguous_glob_reexports)]", ""];
        final rootPackages:Array<String> = children.get("") == null ? [] : children.get("").copy();
        rootPackages.sort(Reflect.compare);
        final rootModules:Array<String> = packages.get("") == null ? [] : packages.get("").copy();
        rootModules.sort(Reflect.compare);
        for (p in rootPackages) {
            lines.push("#[cfg(test)]");
            lines.push("pub mod " + p + ";");
        }
        for (m in rootModules) {
            lines.push("#[cfg(test)]");
            lines.push("pub mod " + m + ";");
        }
        lines.push("");
        for (p in rootPackages) {
            lines.push("#[cfg(test)]");
            lines.push("pub use " + p + "::*;");
        }
        for (m in rootModules) {
            lines.push("#[cfg(test)]");
            lines.push("pub use " + m + "::*;");
        }
        saveTreeFile(path + "/lib.rs", lines.join("\n") + "\n");
    }

    /** Writes one mod.rs layer per package for a test-group crate. */
    function generateTestGroupTree(packages:Map<String, Array<String>>, children:Map<String, Array<String>>, prefix:String):Void {
        final allPackages:Map<String, Bool> = [];
        for (pack in packages.keys())
            allPackages.set(pack, true);
        for (pack in children.keys())
            allPackages.set(pack, true);
        for (pack in allPackages.keys()) {
            if (pack == "")
                continue;
            final modNames:Array<String> = packages.get(pack) == null ? [] : packages.get(pack).copy();
            final childNames:Array<String> = children.get(pack) == null ? [] : children.get(pack).copy();
            modNames.sort(Reflect.compare);
            childNames.sort(Reflect.compare);
            final lines = ["#![allow(ambiguous_glob_reexports)]", ""];
            for (child in childNames) {
                lines.push("#[cfg(test)]");
                lines.push("pub mod " + child + ";");
            }
            for (m in modNames) {
                lines.push("#[cfg(test)]");
                lines.push("pub mod " + m + ";");
            }
            lines.push("");
            for (child in childNames) {
                lines.push("#[cfg(test)]");
                lines.push("pub use " + child + "::*;");
            }
            for (m in modNames) {
                lines.push("#[cfg(test)]");
                lines.push("pub use " + m + "::*;");
            }
            final modPath = prefix + pack.split(".").map(RustImports.toSnakeCase).join("/") + "/mod.rs";
            saveTreeFile(modPath, lines.join("\n") + "\n");
        }
    }

    /** The test class crate: depends on the library, dev-depends on support. */
    function testCrateManifest(packageName:String, depPath:String, supportPackageName:String, supportPath:String):String {
        final lines = [
            "# Generated by the reflaxe Rust target. Do not edit.",
            "[package]",
            'name = "${packageName}"',
            'version = "${PackageShell.version()}"',
            'edition = "2024"',
            "autotests = false",
            "",
            "[lib]",
            'path = "lib.rs"',
            "",
            "[dependencies]",
            '${PackageShell.name()} = { path = "${depPath}" }',
            "",
            "[dev-dependencies]",
            '${supportPackageName} = { path = "${supportPath}" }',
        ];
        return lines.join("\n") + "\n";
    }

    /** The support crate: a normal library the test crate links for tests. */
    function supportManifest(packageName:String, depPath:String):String {
        final lines = [
            "# Generated by the reflaxe Rust target. Do not edit.",
            "[package]",
            'name = "${packageName}"',
            'version = "${PackageShell.version()}"',
            'edition = "2024"',
            "autotests = false",
            "",
            "[lib]",
            'path = "lib.rs"',
            "",
            "[dependencies]",
            '${PackageShell.name()} = { path = "${depPath}" }',
        ];
        return lines.join("\n") + "\n";
    }

    /** Writes a normal (non-cfg(test)) support crate root. */
    function generateSupportLib(packages:Map<String, Array<String>>, children:Map<String, Array<String>>, path:String):Void {
        final lines = ["#![allow(ambiguous_glob_reexports)]", ""];
        final rootPackages:Array<String> = children.get("") == null ? [] : children.get("").copy();
        rootPackages.sort(Reflect.compare);
        final rootModules:Array<String> = packages.get("") == null ? [] : packages.get("").copy();
        rootModules.sort(Reflect.compare);
        for (p in rootPackages)
            lines.push("pub mod " + p + ";");
        for (m in rootModules)
            lines.push("pub mod " + m + ";");
        lines.push("");
        for (p in rootPackages)
            lines.push("pub use " + p + "::*;");
        for (m in rootModules)
            lines.push("pub use " + m + "::*;");
        saveTreeFile(path + "lib.rs", lines.join("\n") + "\n");
    }

    /**
        Rust test-unit classification. On top of CompilationUnits, a
        `*TestSupport` module is test support by construction: a single-pass
        test-support closure can leave it behind when its referencer is
        itself reclassified later, and the support crate split must move it
        with the test it serves.
    **/
    function isRustTestUnit(module:String):Bool {
        return CompilationUnits.isTestModule(module) || StringTools.endsWith(moduleLeafName(module), "_test_support");
    }

    /**
        Semantic source directory of a module: the package path below the
        project root (org.tiqian.layout -> layout, org.tiqian.core -> core,
        tests.trace -> tests/trace). The per-test crate lives under it.
    **/
    function sourceDirOf(module:String):String {
        final pack = packageOf(module);
        if (pack == "")
            return "";
        final projectPrefix = "org.tiqian.";
        if (StringTools.startsWith(pack, projectPrefix))
            return pack.substr(projectPrefix.length).split(".").join("/");
        return pack.split(".").join("/");
    }

    /**
        The test-unit modules a test class needs, transitively. The class
        itself is the integration-test crate root and is excluded.
    **/
    function testModuleClosure(testClass:String, refs:Map<String, Array<String>>, includeHelper:Bool):Array<String> {
        final seen:Map<String, Bool> = [];
        final order:Array<String> = [];
        final queue:Array<String> = [testClass];
        while (queue.length > 0) {
            final cur = queue.shift();
            final nexts = refs.get(cur);
            if (nexts == null)
                continue;
            for (next in nexts) {
                if (next == testClass || seen.exists(next))
                    continue;
                seen.set(next, true);
                order.push(next);
                queue.push(next);
            }
        }
        if (includeHelper && testClass != "tests.test_helper" && !seen.exists("tests.test_helper")) {
            seen.set("tests.test_helper", true);
            order.push("tests.test_helper");
        }
        order.sort(Reflect.compare);
        return order;
    }


    /**
        The crate manifest of the generated tree (feature spec 24). The
        crate is the output directory itself: the library entry is the
        compiler's own lib.rs, the dependency set is empty because the
        translatable subset references no external crate, and one
        `package-test` define appends the integration-test block
        repositories with tests outside the crate need.

        Test classes are cargo integration tests: each one is written as
        its own tests/<name>.rs crate, so a suite never monomorphizes as a
        single crate. Autodiscovery stays off because the tests/ directory
        also holds the generated library support modules and test_helper,
        which are not test binaries; every real test target is declared
        explicitly below.
    **/
    function packageManifest():String {
        final license = PackageShell.license();
        final lines = [
            "# Generated by the reflaxe Rust target. Do not edit.",
            "[package]",
            'name = "${PackageShell.name()}"',
            'version = "${PackageShell.version()}"',
        ];
        if (license != null) {
            lines.push('license = "$license"');
        }
        lines.push('edition = "2024"');
        lines.push('autotests = false');
        // Quality control rides with the package: every consumer build
        // rejects numeric `as` casts at compile time, so conversions must
        // go through the typed helpers (try_from, masks, reinterpret).
        lines.push('');
        lines.push('[lints.clippy]');
        lines.push('as-conversions = "deny"');
        lines.push("");
        final dependencies = PackageShell.dependencies();
        if (dependencies.length > 0) {
            lines.push("");
            lines.push("[dependencies]");
            for (dependency in dependencies) {
                final crate = StringTools.replace(dependency.name, "-", "_");
                final packageClause = crate == dependency.name ? "" : 'package = "${dependency.name}", ';
                if (PackageShell.dependencyMode() == "path") {
                    lines.push('$crate = { ${packageClause}path = "${dependency.path}" }');
                } else {
                    lines.push('$crate = { ${packageClause}version = "${dependency.version}" }');
                }
            }
        }
        lines.push("[lib]");
        lines.push('path = "lib.rs"');
        lines.push("");
        lines.push("[features]");
        lines.push("default = []");
        lines.push("f32 = []");
        for (test in PackageShell.rustTests()) {
            lines.push("");
            lines.push("[[test]]");
            lines.push('name = "${test.name}"');
            lines.push('path = "${test.path}"');
        }
        // Every independent generated crate (the f32/f64 engine twins and
        // the protocol crate) sits under the consumer workspace root without
        // being a member, so it declares itself a workspace root. Without the
        // marker cargo walks up past the manifest and rejects the build as a
        // package that believes it is in a workspace when it is not.
        // (GeneratedCrateWorkspaceRoot)
        lines.push("");
        lines.push("[workspace]");
        if (groupCrates.length > 0) {
            lines.push("members = [");
            for (crate in groupCrates)
                lines.push('    "' + crate.path + '",');
            lines.push("]");
            lines.push("default-members = [");
            lines.push('    ".",');
            for (crate in groupCrates)
                if (crate.defaultMember)
                    lines.push('    "' + crate.path + '",');
            lines.push("]");
        }
        return lines.join("\n") + "\n";
    }

    function generateTestHelperContent():String {
        // The float helpers name the crate alias in both feature settings, so
        // the aggregate helpers (equals_vec_float, ...) resolve against a
        // defined symbol on both target configurations (feature spec 23,
        // ruling 10) and the generated tree stays precision-independent.
        final lines = [
            "// Generated test helper for type-guided assertions (Ruling C);
			// the canonical failure text and scalar formatting live in the
			// resident runtime.TestCore.",
            "#![allow(unused_imports, dead_code)]",
            "",
            "use crate::runtime::test_core;",
            "use crate::runtime::u_string::{UStr, UString};",
            "",
            "pub fn equals_ustring(a: &UString, b: &UString) -> bool { a == b }",
            "pub fn format_ustring(v: &UString) -> String { test_core::TestCore::test_core_format_string(v).to_utf8_lossy() }",
            "pub fn equals_bytes(a: &[u8], b: &[u8]) -> bool { a == b }",
            "pub fn format_bytes(v: &[u8]) -> String { test_core::TestCore::test_core_format_bytes(v).to_utf8_lossy() }",
            "pub fn assert_equals_bytes(expected: &[u8], actual: &[u8], message: &UStr) {",
            "    if !equals_bytes(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_bytes(expected).as_str()).as_ustr(), &UString::from(format_bytes(actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_bool(a: &bool, b: &bool) -> bool { *a == *b }",
            "pub fn format_bool(v: &bool) -> String { if *v { \"true\".to_string() } else { \"false\".to_string() } }",
            "pub fn assert_equals_bool(expected: &bool, actual: &bool, message: &UStr) {",
            "    if !equals_bool(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_bool(expected).as_str()).as_ustr(), &UString::from(format_bool(actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_i32(a: &i32, b: &i32) -> bool { *a == *b }",
            "pub fn format_i32(v: &i32) -> String { v.to_string() }",
            "pub fn assert_equals_i32(expected: &i32, actual: &i32, message: &UStr) {",
            "    if !equals_i32(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_i32(expected).as_str()).as_ustr(), &UString::from(format_i32(actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_float(a: &crate::TiqianFloat, b: &crate::TiqianFloat) -> bool { *a == *b }",
            "pub fn format_float(v: &crate::TiqianFloat) -> String { crate::runtime::fp_helper::FPHelper::format_float(*v).to_utf8_lossy() }",
            "pub fn assert_equals_float(expected: &crate::TiqianFloat, actual: &crate::TiqianFloat, message: &UStr) {",
            "    if !equals_float(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_float(expected).as_str()).as_ustr(), &UString::from(format_float(actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_u32(a: &u32, b: &u32) -> bool { *a == *b }",
            "pub fn format_u32(v: &u32) -> String { v.to_string() }",
            "pub fn assert_equals_u32(expected: &u32, actual: &u32, message: &UStr) {",
            "    if !equals_u32(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_u32(expected).as_str()).as_ustr(), &UString::from(format_u32(actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_u16(a: &u16, b: &u16) -> bool { *a == *b }",
            "pub fn format_u16(v: &u16) -> String { v.to_string() }",
            "pub fn assert_equals_u16(expected: &u16, actual: &u16, message: &UStr) {",
            "    if !equals_u16(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_u16(expected).as_str()).as_ustr(), &UString::from(format_u16(actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_usize(a: &usize, b: &usize) -> bool { *a == *b }",
            "pub fn format_usize<T: std::fmt::Display>(v: &T) -> String { v.to_string() }",
            "pub fn assert_equals_usize(expected: &usize, actual: &usize, message: &UStr) {",
            "    if !equals_usize(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format!(\"{}\", expected).as_str()).as_ustr(), &UString::from(format!(\"{}\", actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_string(a: &String, b: &String) -> bool { a == b }",
            "pub fn format_string(v: &String) -> String { test_core::TestCore::test_core_format_string(UString::from(v.as_str()).as_ustr()).to_utf8_lossy() }",
            "pub fn assert_equals_string(expected: &String, actual: &String, message: &UStr) {",
            "    if !equals_string(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_string(expected).as_str()).as_ustr(), &UString::from(format_string(actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_opt_string(a: &Option<UString>, b: &Option<UString>) -> bool { a == b }",
            "pub fn format_opt_string(v: &Option<UString>) -> String { match v { Some(s) => test_core::TestCore::test_core_format_string(s).to_utf8_lossy(), None => \"null\".to_string() } }",
            "pub fn assert_equals_opt_string(expected: &Option<UString>, actual: &Option<UString>, message: &UStr) {",
            "    if !equals_opt_string(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_opt_string(expected).as_str()).as_ustr(), &UString::from(format_opt_string(actual).as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn assert_equals_opt<T: PartialEq + ToString>(expected: &Option<T>, actual: &Option<T>, message: &UStr) {",
            "    if expected != actual {",
            "        let expected_text = match expected { Some(x) => x.to_string(), None => \"null\".to_string() };",
            "        let actual_text = match actual { Some(x) => x.to_string(), None => \"null\".to_string() };",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(expected_text.as_str()).as_ustr(), &UString::from(actual_text.as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn assert_equals_opt_float(expected: &Option<crate::TiqianFloat>, actual: &Option<crate::TiqianFloat>, message: &UStr) {",
            "    let eq = match (expected, actual) { (Some(a), Some(b)) => equals_float(a, b), (None, None) => true, _ => false };",
            "    if !eq {",
            "        let expected_text = match expected { Some(x) => format_float(x), None => \"null\".to_string() };",
            "        let actual_text = match actual { Some(x) => format_float(x), None => \"null\".to_string() };",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(expected_text.as_str()).as_ustr(), &UString::from(actual_text.as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn assert_equals_opt_bool(expected: &Option<bool>, actual: &Option<bool>, message: &UStr) {",
            "    if expected != actual {",
            "        let expected_text = match expected { Some(x) => format_bool(x), None => \"null\".to_string() };",
            "        let actual_text = match actual { Some(x) => format_bool(x), None => \"null\".to_string() };",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(expected_text.as_str()).as_ustr(), &UString::from(actual_text.as_str()).as_ustr());",
            "    }",
            "}",
            "",
            "pub fn equals_opt_u32(a: &Option<u32>, b: &Option<u32>) -> bool { a == b }",
            "pub fn format_opt_u32(v: &Option<u32>) -> String { match v { Some(x) => x.to_string(), None => \"null\".to_string() } }",
            "pub fn assert_equals_opt_u32(expected: &Option<u32>, actual: &Option<u32>, message: &UStr) {",
            "    if !equals_opt_u32(expected, actual) {",
            "        test_core::TestCore::test_core_report_failure(message, &UString::from(format_opt_u32(expected).as_str()).as_ustr(), &UString::from(format_opt_u32(actual).as_str()).as_ustr());",
            "    }",
            "}"
        ];

        final dummyImports = new RustImports("tests", state);
        final types = new RustType(dummyImports, state);

        final sortedKeys = [for (k in state.testReachableTypes.keys()) k];
        sortedKeys.sort(Reflect.compare);
        final emittedVecHelpers:Map<String, Bool> = [];

        for (k in sortedKeys) {
            final t = state.testReachableTypes.get(k);
            switch (t) {
                case TInst(c, params) if (c.get().name == "Array"):
                    final elemType = params[0];
                    final elemTypeStr = rustType(elemType);
                    final safeSnake = typeSafeSnake(elemType, types);
                    if (emittedVecHelpers.exists(safeSnake)) continue;
                    emittedVecHelpers.set(safeSnake, true);
                    lines.push("");
                    lines.push('pub fn equals_vec_$safeSnake(a: &[$elemTypeStr], b: &[$elemTypeStr]) -> bool {');
                    lines.push('    if a.len() != b.len() { return false; }');
                    lines.push('    for i in 0..a.len() { if !equals_$safeSnake(&a[i], &b[i]) { return false; } }');
                    lines.push('    true');
                    lines.push('}');
                    lines.push('pub fn format_vec_$safeSnake(v: &[$elemTypeStr]) -> String {');
                    lines.push('    let mut parts: Vec<String> = Vec::new();');
                    lines.push('    for item in v { parts.push(format_$safeSnake(item)); }');
                    lines.push('    format!("[{}]", parts.join(", "))');
                    lines.push('}');
                    lines.push('pub fn assert_equals_vec_$safeSnake(expected: &[$elemTypeStr], actual: &[$elemTypeStr], message: &UStr) {');
                    lines.push('    if !equals_vec_$safeSnake(expected, actual) {');
                    lines.push('        test_core::TestCore::test_core_report_failure(message, &UString::from(format_vec_$safeSnake(expected).as_str()).as_ustr(), &UString::from(format_vec_$safeSnake(actual).as_str()).as_ustr());');
                    lines.push('    }');
                    lines.push('}');
                    lines.push('pub fn assert_equals_opt_vec_$safeSnake(expected: &Option<Vec<$elemTypeStr>>, actual: &Option<Vec<$elemTypeStr>>, message: &UStr) {');
                    lines.push('    let eq = match (expected, actual) { (Some(a), Some(b)) => equals_vec_$safeSnake(a, b), (None, None) => true, _ => false };');
                    lines.push('    if !eq {');
                    lines.push('        let expected_text = match expected { Some(x) => format_vec_$safeSnake(x), None => "null".to_string() };');
                    lines.push('        let actual_text = match actual { Some(x) => format_vec_$safeSnake(x), None => "null".to_string() };');
                    lines.push('        test_core::TestCore::test_core_report_failure(message, &UString::from(expected_text.as_str()).as_ustr(), &UString::from(actual_text.as_str()).as_ustr());');
                    lines.push('    }');
                    lines.push('}');
                case TAbstract(a, params) if (a.get().name == "ReadOnlyArray"
                    || (a.get().pack.join(".") == "std" && a.get().name == "ReadOnlyArray")):
                    final elemType = params[0];
                    final elemTypeStr = rustType(elemType);
                    final safeSnake = typeSafeSnake(elemType, types);
                    if (emittedVecHelpers.exists(safeSnake)) continue;
                    emittedVecHelpers.set(safeSnake, true);
                    lines.push("");
                    lines.push('pub fn equals_vec_$safeSnake(a: &[$elemTypeStr], b: &[$elemTypeStr]) -> bool {');
                    lines.push('    if a.len() != b.len() { return false; }');
                    lines.push('    for i in 0..a.len() { if !equals_$safeSnake(&a[i], &b[i]) { return false; } }');
                    lines.push('    true');
                    lines.push('}');
                    lines.push('pub fn format_vec_$safeSnake(v: &[$elemTypeStr]) -> String {');
                    lines.push('    let mut parts: Vec<String> = Vec::new();');
                    lines.push('    for item in v { parts.push(format_$safeSnake(item)); }');
                    lines.push('    format!("[{}]", parts.join(", "))');
                    lines.push('}');
                    lines.push('pub fn assert_equals_vec_$safeSnake(expected: &[$elemTypeStr], actual: &[$elemTypeStr], message: &UStr) {');
                    lines.push('    if !equals_vec_$safeSnake(expected, actual) {');
                    lines.push('        test_core::TestCore::test_core_report_failure(message, &UString::from(format_vec_$safeSnake(expected).as_str()).as_ustr(), &UString::from(format_vec_$safeSnake(actual).as_str()).as_ustr());');
                    lines.push('    }');
                    lines.push('}');
                    lines.push('pub fn assert_equals_opt_vec_$safeSnake(expected: &Option<Vec<$elemTypeStr>>, actual: &Option<Vec<$elemTypeStr>>, message: &UStr) {');
                    lines.push('    let eq = match (expected, actual) { (Some(a), Some(b)) => equals_vec_$safeSnake(a, b), (None, None) => true, _ => false };');
                    lines.push('    if !eq {');
                    lines.push('        let expected_text = match expected { Some(x) => format_vec_$safeSnake(x), None => "null".to_string() };');
                    lines.push('        let actual_text = match actual { Some(x) => format_vec_$safeSnake(x), None => "null".to_string() };');
                    lines.push('        test_core::TestCore::test_core_report_failure(message, &UString::from(expected_text.as_str()).as_ustr(), &UString::from(actual_text.as_str()).as_ustr());');
                    lines.push('    }');
                    lines.push('}');
                case TType(def, _):
                    final d = def.get();
                    switch (d.type) {
                        case TAnonymous(anonRef):
                            final structPath = RustSymbols.refer({module: d.module, name: d.name}, "tests");
                            final safeSnake = RustImports.toSnakeCase(d.name);
                            final fields = anonRef.get().fields.copy();
                            fields.sort((x, y) -> Reflect.compare(Context.getPosInfos(x.pos).min, Context.getPosInfos(y.pos).min));
                            final eqChecks = [
                                for (f in fields)
                                    'equals_'
                                    + typeSafeSnake(f.type, types)
                                    + '(&a.'
                                    + RustImports.toSnakeCase(f.name)
                                    + ', &b.'
                                    + RustImports.toSnakeCase(f.name)
                                    + ')'].join(" && ");
                            final fmtParts = [
                                for (f in fields)
                                    '"'
                                    + f.name
                                    + ': ".to_string() + &format_'
                                    + typeSafeSnake(f.type, types)
                                    + '(&v.'
                                    + RustImports.toSnakeCase(f.name)
                                    + ')'].join(', ');
                            lines.push("");
                            lines.push('pub fn equals_$safeSnake(a: &$structPath, b: &$structPath) -> bool {');
                            lines.push('    ' + (eqChecks.length > 0 ? eqChecks : "true"));
                            lines.push('}');
                            lines.push('pub fn format_$safeSnake(v: &$structPath) -> String {');
                            lines.push('    format!("{{{}}}", [' + fmtParts + '].join(", "))');
                            lines.push('}');
                            lines.push('pub fn assert_equals_$safeSnake(expected: &$structPath, actual: &$structPath, message: &UStr) {');
                            lines.push('    if !equals_$safeSnake(expected, actual) {');
                            lines.push('        test_core::TestCore::test_core_report_failure(message, &UString::from(format_$safeSnake(expected).as_str()).as_ustr(), &UString::from(format_$safeSnake(actual).as_str()).as_ustr());');
                            lines.push('    }');
                            lines.push('}');
                            lines.push('pub fn assert_equals_opt_$safeSnake(expected: &Option<$structPath>, actual: &Option<$structPath>, message: &UStr) {');
                            lines.push('    let eq = match (expected, actual) { (Some(a), Some(b)) => equals_$safeSnake(a, b), (None, None) => true, _ => false };');
                            lines.push('    if !eq {');
                            lines.push('        let expected_text = match expected { Some(x) => format_$safeSnake(x), None => "null".to_string() };');
                            lines.push('        let actual_text = match actual { Some(x) => format_$safeSnake(x), None => "null".to_string() };');
                            lines.push('        test_core::TestCore::test_core_report_failure(message, &UString::from(expected_text.as_str()).as_ustr(), &UString::from(actual_text.as_str()).as_ustr());');
                            lines.push('    }');
                            lines.push('}');
                        case _:
                    }
                case TEnum(e, _):
                    final en = e.get();
                    final enumPath = RustSymbols.refer({module: en.module, name: en.name}, "tests");
                    final safeSnake = RustImports.toSnakeCase(en.name);
                    lines.push("");
                    lines.push('pub fn equals_$safeSnake(a: &$enumPath, b: &$enumPath) -> bool { a == b }');
                    final arms = [];
                    for (opt in en.constructs) {
                        switch (Context.follow(opt.type)) {
                            case TFun(args, _):
                                final patArgs = [for (arg in args) RustImports.toSnakeCase(arg.name)].join(", ");
                                final fmtArgs = [
                                    for (arg in args) {final argType = (arg.name == "offset" || arg.name == "length" || arg.name == "remaining") ? "usize" : typeSafeSnake(arg.t,
                                        types);
                                        'format_'
                                        + argType
                                        + '('
                                        + RustImports.toSnakeCase(arg.name)
                                        + ')';
                                    }
                                ].join(' + ", " + ');
                                arms.push('        $enumPath::${opt.name} { $patArgs } => format!("${opt.name}({})", $fmtArgs),');
                            case _:
                                arms.push('        $enumPath::${opt.name} => "${opt.name}".to_string(),');
                        }
                    }
                    lines.push('pub fn format_$safeSnake(v: &$enumPath) -> String {');
                    lines.push('    match v {');
                    for (a in arms)
                        lines.push(a);
                    lines.push('    }');
                    lines.push('}');
                    lines.push('pub fn assert_equals_$safeSnake(expected: &$enumPath, actual: &$enumPath, message: &UStr) {');
                    lines.push('    if !equals_$safeSnake(expected, actual) {');
                    lines.push('        test_core::TestCore::test_core_report_failure(message, &UString::from(format_$safeSnake(expected).as_str()).as_ustr(), &UString::from(format_$safeSnake(actual).as_str()).as_ustr());');
                    lines.push('    }');
                    lines.push('}');
                    lines.push('pub fn assert_equals_opt_$safeSnake(expected: &Option<$enumPath>, actual: &Option<$enumPath>, message: &UStr) {');
                    lines.push('    let eq = match (expected, actual) { (Some(a), Some(b)) => equals_$safeSnake(a, b), (None, None) => true, _ => false };');
                    lines.push('    if !eq {');
                    lines.push('        let expected_text = match expected { Some(x) => format_$safeSnake(x), None => "null".to_string() };');
                    lines.push('        let actual_text = match actual { Some(x) => format_$safeSnake(x), None => "null".to_string() };');
                    lines.push('        test_core::TestCore::test_core_report_failure(message, &UString::from(expected_text.as_str()).as_ustr(), &UString::from(actual_text.as_str()).as_ustr());');
                    lines.push('    }');
                    lines.push('}');
                case _:
            }
        }
        return lines.join("\n") + "\n";
    }

    function rustType(t:Type):String {
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                switch (abs.pack.concat([abs.name]).join(".")) {
                    case "Int": "u32";
                    case "Float": "crate::TiqianFloat";
                    case "Bool": "bool";
                    case "String": "UString";
                    case "std.ReadOnlyArray": "Vec<" + rustType(params[0]) + ">";
                    case _: abs.name;
                }
            case TInst(c, params):
                final cls = c.get();
                if (cls.name == "String") "UString"; else if (cls.name == "Array") "Vec<" + rustType(params[0]) + ">"; else if (cls.name == "Bytes"
                    || (cls.pack.join(".") == "haxe.io" && cls.name == "Bytes")) "Vec<u8>"; else RustSymbols.refer({module: cls.module, name: cls.name}, "tests");
            case TType(def, params):
                final d = def.get();
                RustSymbols.refer({module: d.module, name: d.name}, "tests");
            case TEnum(e, params):
                final en = e.get();
                RustSymbols.refer({module: en.module, name: en.name}, "tests");
            case _: "()";
        };
    }

    function typeSafeSnake(t:Type, ?types:RustType):String {
        if (types != null) {
            final s = types.of(t);
            if (s == "u32" || s == "u16" || s == "usize" || s == "i32" || s == "i64" || s == "f32" || s == "f64" || s == "bool") {
                return s;
            }
            if (s == "String")
                return "ustring";
            if (s == "Vec<u8>")
                return "bytes";
        }
        return switch (t) {
            case TAbstract(a, _):
                switch (a.get().name) {
                    case "Int": "i32";
                    case "Float": "float";
                    case "Bool": "bool";
                    case "String": "ustring";
                    case _: RustImports.toSnakeCase(a.get().name);
                }
            case TInst(c, _):
                switch (c.get().name) {
                    case "String": "ustring";
                    case "Bytes": "bytes";
                    case _: RustImports.toSnakeCase(c.get().name);
                }
            case TType(def, _): RustImports.toSnakeCase(def.get().name);
            case TEnum(e, _): RustImports.toSnakeCase(e.get().name);
            case _: "unknown";
        };
    }

    function hasAnyShim():Bool {
        for (_ in state.shimsUsed.keys())
            return true;
        return false;
    }

    function emitShim(module:String, fileName:String, source:String):Void {
        if (!state.shimsUsed.exists(module)) {
            return;
        }
        final dir = RuntimeConfig.emitDir();
        if (dir == null) {
            return;
        }
        final path = RuntimeConfig.emitPath(dir, fileName);
        saveTreeFile(path, StringTools.trim(source) + "\n");
    }

    /**
        Writes one resident runtime module into the runtime-emit
        directory. The
        module compiled through the normal typed pipeline like a business
        module; its output is written beside the runtime shims in the
        runtime tree. The resident module is separate from the business tree. The extern that fronts the resident set gates the
        emission the way shim usage gates the shims, so an unreferenced
        runtime stays out of the output. Returns true only when the .rs
        file was written; the caller records exactly those modules for
        the runtime/mod.rs list, so declaration and emission cannot
        disagree.
    **/
    function emitResidentModule(module:String, decl:Null<RustDecl>):Bool {
        var externUsed = false;
        for (externModule in RuntimeResidents.externsOf(module)) {
            if (state.shimsUsed.exists(externModule)) {
                externUsed = true;
                break;
            }
        }
        if (!externUsed) {
            return false;
        }
        final dir = RuntimeConfig.emitDir();
        if (decl == null || dir == null) {
            return false;
        }
        final moduleParts = parts.get(module);
        if (moduleParts == null || moduleParts.length == 0) {
            return false;
        }
        final body = moduleParts.join("\n\n");
        final imports = decl.renderImportsFiltered(body);
        final fileName = RustImports.toSnakeCase(moduleLeafName(module)) + ".rs";
        // runtime.UString carries the business ABI adapters beside the
        // compiled class: business callers reach the u32 free functions,
        // resident callers reach the class itself, and one file holds the
        // whole UString runtime. runtime.Graphemes carries the single
        // boundaries adapter under the same pattern.
        // For runtime.UString, the compiled unit struct is replaced by the
        // UString/UStr newtype and the resident methods fold into the rewritten
        // ABI adapters (USTRING_TYPE_SOURCE + USTRING_ABI_SOURCE_NEW). The
        // compiled body stays empty: its byte-based walk primitives target
        // &str and cannot operate on &UStr directly.
        final abiSource = module == "runtime.UString"
            ? "\n" + StringTools.trim(RustRuntime.USTRING_TYPE_SOURCE) + "\n"
                + StringTools.trim(RustRuntime.USTRING_ABI_SOURCE_NEW) + "\n"
            : module == "runtime.SortedTable"
            ? StringTools.trim(RustRuntime.SORTED_TABLE_SOURCE) + "\n"
            : module == "runtime.Graphemes"
            ? "\n" + StringTools.trim(RustRuntime.GRAPHEMES_ABI_SOURCE) + "\n"
            : "";
        final importsUsed = module == "runtime.SortedTable" ? "" : imports;
        final bodyUsed = (module == "runtime.UString" || module == "runtime.SortedTable") ? "" : body;
        final content = importsUsed + (importsUsed.length > 0 ? "\n" : "") + bodyUsed + abiSource + "\n";
        saveTreeFile(RuntimeConfig.emitPath(dir, fileName), content);
        return true;
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    /**
        Renders the complete synthetic fault declaration set for a module.
        This is deliberately a pure output pass: expression lowering may
        discover references in any arrival order, so no class callback may
        consume the module's declaration list before typing has finished.
    **/
    function syntheticErrorDecls(module:String):String {
        final synthetic = state.syntheticErrorEnums.get(module);
        if (synthetic == null || synthetic.length == 0)
            return "";
        final unionLines = [
            for (u in synthetic) {
                RustSymbols.emitted({module: module, name: u.name});
                final lines = ["#[derive(Debug, Clone, PartialEq)]", "pub enum " + u.name + " {"];
                final variants = state.syntheticErrorVariants.get(u.name);
                var seenFsError = false;
                for (item in u.members) {
                    final emitted = state.payloadEnumModules.exists(RustEmissionState.identityKey(item.module, item.name)) ? state.payloadEnumModules.get(RustEmissionState.identityKey(item.module, item.name)) : item.module;
                    final variant = variants != null && variants.exists(item.module + "::" + item.name)
                        ? variants.get(item.module + "::" + item.name) : item.name + "Fault";
                    lines.push("    " + variant + "(" + RustSymbols.typePath(emitted, item.name, module) + "),");
                }
                lines.push("}");
                // The union derives only Debug; a message read or a
                // message-only conversion needs the message text, and every
                // member fault carries it through its own Display
                // (t-muix2u8h-xtvt).
                lines.push("impl std::fmt::Display for " + u.name + " {");
                lines.push("    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
                lines.push("        match self {");
                for (item in u.members) {
                    final emitted = state.payloadEnumModules.exists(RustEmissionState.identityKey(item.module, item.name)) ? state.payloadEnumModules.get(RustEmissionState.identityKey(item.module, item.name)) : item.module;
                    final variant = variants != null && variants.exists(item.module + "::" + item.name)
                        ? variants.get(item.module + "::" + item.name) : item.name + "Fault";
                    lines.push("            " + u.name + "::" + variant + "(value) => write!(formatter, \"{}\", value),");
                }
                lines.push("        }");
                lines.push("    }");
                lines.push("}");
                var seenFsError = false;
                for (item in u.members) {
                    final emitted = state.payloadEnumModules.exists(RustEmissionState.identityKey(item.module, item.name)) ? state.payloadEnumModules.get(RustEmissionState.identityKey(item.module, item.name)) : item.module;
                    final variant = variants != null && variants.exists(item.module + "::" + item.name)
                        ? variants.get(item.module + "::" + item.name) : item.name + "Fault";
                    final memberPath = RustSymbols.refer({module: item.module, name: item.name}, module);
                    if (!(item.name == "FsError")) {
                        lines.push("");
                        lines.push("impl From<" + memberPath + "> for " + u.name + " {");
                        lines.push("    fn from(value: " + memberPath + ") -> Self {");
                        lines.push("        " + u.name + "::" + variant + "(value)");
                        lines.push("    }");
                        lines.push("}");
                    }
                    // The std.Fs host failure reaches this union both through
                    // the Haxe-facing payload (a caught rethrow) and directly
                    // from a runtime std.Fs call, whose error is
                    // runtime::fs::FsError. The direct `?` conversion needs a
                    // From the payload never provides, so compose the two
                    // (docs/specs/stdlib/17-platform-modules.md).
                    if (!seenFsError && (emitted == state.payloadEnumModules.get(RustEmissionState.identityKey("std.FsError", "FsError")) || item.module == "std.FsError") && item.name == "FsError") {
                        seenFsError = true;
                        final runtimePackage = RuntimeConfig.requireImportName("std.Fs");
                        lines.push("");
                        lines.push("impl From<" + runtimePackage + "::fs::FsError> for " + u.name + " {");
                        lines.push("    fn from(value: " + runtimePackage + "::fs::FsError) -> Self {");
                        lines.push("        " + u.name + "::" + variant + "(" + memberPath + "::from(value))");
                        lines.push("    }");
                        lines.push("}");
                    }
                }
                lines.join("\n");
            }
        ];
        return unionLines.join("\n\n");
    }

    function preScan(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        RustSymbols.state = state;
        ErrorDomainRegistry.state = state;
        RustOwnershipSummary.reset();
        RustDecl.resetCaches();
        CompilationUnits.registerFromModuleTypes(mtypes, false);
        // Asset carriers are test-unit modules like any other: they move
        // into the per-test support crate that needs them, so the library
        // crate stays free of test data.
        RustSymbols.mainEmittedTestModules = [];
        // An interface whose implementors all derive Clone gets a clone_box
        // hook so a Box<dyn Trait> field keeps its owner's derive. Collect
        // the implementor set first, then mark the interfaces whose whole
        // set is Clone-capable.
        final sealedImplementors:Map<String, Array<ClassType>> = [];
        final sealedCloneable:Map<String, Bool> = [];
        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.isExtern || !inSourceScope(cls.pos) || cls.interfaces.length == 0)
                    continue;
                if (cls.isInterface)
                    continue;
                for (ifaceRef in cls.interfaces) {
                    final iface = ifaceRef.t.get();
                    final key = iface.module + "::" + iface.name;
                    if (!sealedImplementors.exists(key))
                        sealedImplementors.set(key, []);
                    sealedImplementors.get(key).push(cls);
                }
            case _:
        }
        for (key in sealedImplementors.keys()) {
            var allClone = true;
            for (impl in sealedImplementors.get(key)) {
                if (!RustDecl.isCloneableClass(impl, state.sealedCloneInterfaces, key)) {
                    allClone = false;
                    break;
                }
            }
            if (allClone) {
                state.sealedCloneInterfaces.set(key, true);
                RustDecl.resetCaches();
            }
        }
        // A recursive interface (an implementor holding a Box<dyn SameTrait>)
        // only becomes Clone-capable once its own clone_box is decided, so
        // re-scan until no new interface joins the set.
        var changed = true;
        while (changed) {
            changed = false;
            for (key in sealedImplementors.keys()) {
                if (state.sealedCloneInterfaces.exists(key))
                    continue;
                var allClone = true;
                for (impl in sealedImplementors.get(key)) {
                    if (!RustDecl.isCloneableClass(impl, state.sealedCloneInterfaces, key)) {
                        allClone = false;
                        break;
                    }
                }
                if (allClone) {
                    state.sealedCloneInterfaces.set(key, true);
                    RustDecl.resetCaches();
                    changed = true;
                }
            }
        }
        for (mt in mtypes) {
            switch (mt) {
                case TClassDecl(c):
                    final cls = c.get();
                    if (cls.isExtern
                        || (isSyntheticImpl(cls.name) && ValueTypeSupport.markedAbstractOfClass(cls) == null)
                        || !inSourceScope(cls.pos)) {
                        continue;
                    }
                    if (RustDecl.isExceptionSubclass(cls)) {
                        final ctor = cls.constructor != null ? cls.constructor.get() : null;
                        if (ctor != null) {
                            switch (ctor.type) {
                                case TFun(args, _):
                                    var hasPayload = false;
                                    for (a in args) switch (a.t) {
                                        case TEnum(e, _):
                                            hasPayload = true;
                                            final payload = e.get();
                                            // Identity keys: two payload enums (or
                                            // two exception classes) can live
                                            // in one module, and a module key
                                            // makes the later scan overwrite
                                            // the earlier one (PIT-281).
                                            final payloadKey = RustEmissionState.identityKey(payload.module, payload.name);
                                            final classKey = RustEmissionState.identityKey(cls.module, cls.name);
                                            state.payloadEnumModules.set(payloadKey, cls.module);
                                            state.payloadEnumOwners.set(payloadKey, cls.name);
                                            state.payloadEnumNames.set(payloadKey, payload.name);
                                            state.exceptionPayloads.set(classKey, payload.module);
                                            state.exceptionPayloadNames.set(classKey, payload.name);
                                            // The identity-keyed entries above cannot be read by
                                            // a reader holding only the caught class; record
                                            // the same pair under the class's own identity so
                                            // the catch sites can resolve class-first (PIT-297).
                                            state.exceptionPayloadEnums.set(cls.module + "::" + cls.name, {module: payload.module, name: payload.name});
                                            RustSymbols.emitted({module: payload.module, name: payload.name});
                                            // The payload enum is co-emitted inside the declaring
                                            // exception class's module; register that location too
                                            // so references naming the emitted module (synthetic
                                            // fault-union members store the co-located module)
                                            // resolve against the same symbol.
                                            RustSymbols.emitted({module: cls.module, name: payload.name});
                                        case _:
                                    }
                                    if (!hasPayload && RustDecl.isMessageOnlyException(cls))
                                        state.messageOnlyExceptions.set(cls.module, cls.name);
                                case _:
                            }
                        }
                    }
                case TEnumDecl(e):
                    final en = e.get();
                    if (!inSourceScope(en.pos)) {
                        continue;
                    }
                    for (o in en.constructs) {
                        switch (Context.follow(o.type)) {
                            case TFun(args, _):
                                if (args.length == 1 && args[0].name == "remaining") {
                                    state.errorModule = en.module;
                                    state.errorName = en.name;
                                }
                            case _:
                                if (o.name == "CountOverflow") {
                                    state.overflowVariant = o.name;
                                    state.countOverflowEnums.set(en.module, true);
                                }
                        }
                    }
                case TTypeDecl(def):
                    final d = def.get();
                    if (!inSourceScope(d.pos)) {
                        continue;
                    }
                    switch (d.type) {
                        case TAnonymous(anon):
                            final sig = RustDecl.structureSignature(anon);
                            // Structurally identical typedefs all lower to the
                            // same synthesized struct; the first registration
                            // names it and every reference to either typedef
                            // resolves to that name.
                            if (state.structTypedefs.get(sig) == null) {
                                state.structTypedefs.set(sig, {module: d.module, name: d.name});
                            }
                        case _:
                    }
                case _:
            }
        }
        // The static-reference set must exist before the fallibility scan:
        // the emission plan derives its field-emission map from it, and the
        // fallibility registration reads the plan.
        scanExtensionMethodClaims(mtypes);
        scanStaticReferences(mtypes);
        emissionPlan = computeEmissionPlan(mtypes);
        scanFallibility(mtypes);
        scanInterfaceMethodShapes(mtypes);
        scanFieldProjections(mtypes);
        scanEscapingHandleMethods(mtypes);
        scanMutatedHandleClasses(mtypes);
    }
    /**
        Field-projection scan (FieldProjection): a static function whose
        plain-class handle parameter is passed `this` (TConst(TThis)) at a
        call site and whose body only reads fields of that handle, or forwards
        the whole handle to another projectable static (cascading at most five
        levels), projects the handle into its field handles. Storing,
        capturing, returning, or otherwise escaping the whole handle, or
        cascading past the bound, leaves the function ineligible.
    **/
    function scanFieldProjections(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        // Index in-scope static functions whose first plain-class-handle
        // parameter is a projection candidate, keyed by funcKey.
        final staticsByKey:Map<String, {cls:ClassType, field:ClassField, engineName:String}> = [];
        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.isExtern || !inSourceScope(cls.pos))
                    continue;
                for (f in cls.statics.get()) {
                    if (f.expr() == null)
                        continue;
                    final params = switch (Context.follow(f.type)) { case TFun(pa, _): pa; case _: []; };
                    for (p in params) {
                        if (RustDecl.isPlainClassHandleOrNull(p.t)) {
                            staticsByKey.set(RustEmissionState.funcKey(cls.module, f.name, true), {cls: cls, field: f, engineName: p.name});
                    if (f.name == "prepareWidthIndependentAnnotation" || f.name == "buildParagraphLayoutPrep" || f.name == "finishParagraphLayout" || f.name == "planParagraphLines" || f.name == "shapeParagraph")
                            break;
                        }
                    }
                }
            case _:
        }
        // Project one static function: the field set its handle parameter is
        // read through, following whole-handle forwards to other projectable
        // statics. Returns null when the whole handle escapes. Records the
        // function and every forwarded callee it reaches.
        function projectStatic(cls:ClassType, field:ClassField, engineName:String, depth:Int):Null<Array<{name:String, snake:String}>> {
            if (depth > 5)
                return null;
            final body = field.expr();
            if (body == null)
                return null;
            final key = RustEmissionState.funcKey(cls.module, field.name, true);
            final fields:Array<{name:String, snake:String}> = [];
            final seen:Map<String, Bool> = [];
            var escaped = false;
            function addName(n:String):Void {
                if (!seen.exists(n)) {
                    seen.set(n, true);
                    fields.push({name: n, snake: RustImports.toSnakeCase(n)});
                }
            }
            function walk(e:TypedExpr):Void {
                if (escaped)
                    return;
                switch (stripDecorations(e).expr) {
                    case TField(subj, FInstance(_, _, cf)):
                        switch (stripDecorations(subj).expr) {
                            case TLocal(v) if (v.name == engineName):
                                // A field read is projectable; a method called on the
                                // whole handle (e.g. engine.layoutWithRejectedTechnicalTiers)
                                // needs the full handle and therefore escapes.
                                if (cf.get().kind.match(FVar(_, _)))
                                    addName(cf.get().name);
                                else {
                                    escaped = true;
                                }
                            case _:
                                haxe.macro.TypedExprTools.iter(e, walk);
                        }
                    case TCall(fn, args):
                        switch (stripDecorations(fn).expr) {
                            case TField(_, FStatic(cc, cf)):
                                final calleeKey = RustEmissionState.funcKey(cc.get().module, cf.get().name, true);
                                final info = staticsByKey.get(calleeKey);
                                for (i in 0...args.length) {
                                    switch (stripDecorations(args[i]).expr) {
                                        case TLocal(v) if (v.name == engineName):
                                            if (info == null) {
                                                escaped = true;
                                            } else {
                                                final sub = projectStatic(info.cls, info.field, info.engineName, depth + 1);
                                                if (sub == null) {
                                                    escaped = true;
                                                }
                                                else
                                                    for (f2 in sub) addName(f2.name);
                                            }
                                        case _:
                                            walk(args[i]);
                                    }
                                }
                                haxe.macro.TypedExprTools.iter(fn, walk);
                            case _:
                                haxe.macro.TypedExprTools.iter(e, walk);
                        }
                    case TLocal(v):
                        if (v.name == engineName) {
                            escaped = true;
                        }
                    case _:
                        haxe.macro.TypedExprTools.iter(e, walk);
                }
            }
            walk(body);
            if (escaped)
                return null;
            state.fieldProjections.set(key, {engineName: engineName, fields: fields});
            return fields;
        }
        // Trigger: a call site that passes `this` into a candidate's handle
        // parameter projects the callee.
        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.isExtern || !inSourceScope(cls.pos))
                    continue;
                final bodies:Array<TypedExpr> = [];
                for (f in cls.fields.get()) {
                    final e = f.expr();
                    if (e != null)
                        bodies.push(e);
                }
                final ctor = cls.constructor;
                if (ctor != null && ctor.get().expr() != null)
                    bodies.push(ctor.get().expr());
                for (body in bodies) {
                    function find(e:TypedExpr):Void {
                        switch (stripDecorations(e).expr) {
                            case TCall(fn, args):
                                switch (stripDecorations(fn).expr) {
                                    case TField(_, FStatic(cc, cf)):
                                        final calleeKey = RustEmissionState.funcKey(cc.get().module, cf.get().name, true);
                                        final info = staticsByKey.get(calleeKey);
                                        if (info != null && !state.fieldProjections.exists(calleeKey)) {
                                            final params = switch (Context.follow(cf.get().type)) { case TFun(pa, _): pa; case _: []; };
                                            for (i in 0...args.length) {
                                                final isThis = switch (stripDecorations(args[i]).expr) { case TConst(TThis): true; case _: false; };
                                                if (isThis && i < params.length && RustDecl.isPlainClassHandleOrNull(params[i].t))
                                                    projectStatic(info.cls, info.field, info.engineName, 0);
                                            }
                                        }
                                    case _:
                                }
                                haxe.macro.TypedExprTools.iter(e, find);
                            case _:
                                haxe.macro.TypedExprTools.iter(e, find);
                        }
                    }
                    find(body);
                }
            case _:
        }
    }

    /**
        Escaping-handle-method scan (NonTraitMethodFullBody): a method whose
        body needs the whole handle escapes the bare-struct inner helper. It
        either forwards "this" to a handle-taking static callee, or calls
        (on "this") another escaping method, transitively. Escaping methods
        lower full-body concrete on the handle; an escaping interface method
        gets a fail-closed trait impl because &mut Self cannot recover the Rc.
    **/
    function scanEscapingHandleMethods(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        // P-4a: an identity-sensitive method reads "this" as a handle value.
        // The body returns it, passes it, stores it, or compares it. Any of
        // those needs the canonical handle, so the bare-struct receiver
        // cannot serve the method.
        function isThisExpr(e:TypedExpr):Bool {
            return switch (stripDecorations(e).expr) {
                case TConst(TThis): true;
                case _: false;
            };
        }
        // An interface slot holds Rc<RefCell<dyn I>> in both the shared and
        // the plain declaration, so a forward into it is a handle forward.
        function isInterfaceSlotType(t:Null<Type>):Bool {
            if (t == null)
                return false;
            return switch (Context.follow(t)) {
                case TAbstract(a, [inner]) if (a.get().name == "Null"): isInterfaceSlotType(inner);
                case TInst(c, _): c.get().isInterface;
                case _: false;
            };
        }
        function paramTakesHandle(t:Null<Type>):Bool {
            return RustDecl.isPlainClassHandleOrNull(t)
                || RustDecl.isSharedImplementorHandleType(t)
                || isInterfaceSlotType(t);
        }
        function forwardedThisEscapes(args:Array<TypedExpr>, params:Array<{name:String, t:Type, opt:Bool}>):Bool {
            for (i in 0...args.length)
                if (isThisExpr(args[i]) && i < params.length && paramTakesHandle(params[i].t))
                    return true;
            return false;
        }
        function methodEscapes(body:TypedExpr):Bool {
            var escapes = false;
            function walk(e:TypedExpr):Void {
                if (escapes)
                    return;
                switch (stripDecorations(e).expr) {
                    case TCall(fn, args):
                        switch (stripDecorations(fn).expr) {
                            case TField(_, FStatic(_, cf)):
                                final params = switch (Context.follow(cf.get().type)) { case TFun(pa, _): pa; case _: []; };
                                if (forwardedThisEscapes(args, params))
                                    escapes = true;
                                haxe.macro.TypedExprTools.iter(fn, walk);
                                for (a in args)
                                    walk(a);
                            case TField(subj, FInstance(c2, _, cf2)):
                                if (isThisExpr(subj)) {
                                    final calleeKey = RustEmissionState.funcKey(c2.get().module, cf2.get().name, false);
                                    if (state.escapingHandleMethods.exists(calleeKey))
                                        escapes = true;
                                }
                                final params = switch (Context.follow(cf2.get().type)) { case TFun(pa, _): pa; case _: []; };
                                if (forwardedThisEscapes(args, params))
                                    escapes = true;
                                haxe.macro.TypedExprTools.iter(e, walk);
                            case _:
                                haxe.macro.TypedExprTools.iter(e, walk);
                        }
                    case TReturn(ret):
                        // returns "this": the caller receives the object
                        // identity, and the fields stay shared. (P-4a)
                        if (ret != null && isThisExpr(ret))
                            escapes = true;
                        haxe.macro.TypedExprTools.iter(e, walk);
                    case TBinop(op, left, right):
                        switch (op) {
                            // stores "this" in a field, local, or element
                            // slot: the slot keeps the identity. (P-4a)
                            case OpAssign | OpAssignOp(_):
                                if (isThisExpr(right))
                                    escapes = true;
                            // compares "this": identity comparison reads the
                            // handle. (P-4a)
                            case OpEq | OpNotEq:
                                if (isThisExpr(left) || isThisExpr(right))
                                    escapes = true;
                            case _:
                        }
                        haxe.macro.TypedExprTools.iter(e, walk);
                    case _:
                        haxe.macro.TypedExprTools.iter(e, walk);
                }
            }
            walk(body);
            return escapes;
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (mt in mtypes) switch (mt) {
                case TClassDecl(c):
                    final cls = c.get();
                    // Value classes keep their value representation; the
                    // escaping scan only decides the handle ABI for classes
                    // that may carry one. (P-4a)
                    if (cls.isInterface || cls.isExtern || !inSourceScope(cls.pos) || !RustDecl.isHandleAbiEligible(cls))
                        continue;
                    for (f in cls.fields.get()) {
                        final body = f.expr();
                        if (body == null)
                            continue;
                        final fk = RustEmissionState.funcKey(cls.module, f.name, false);
                        if (state.escapingHandleMethods.exists(fk))
                            continue;
                        if (methodEscapes(body)) {
                            state.escapingHandleMethods.set(fk, true);
                            RustEmissionState.escapingHandleClassKeys.set(cls.module + "::" + cls.name, true);
                            changed = true;
                        }
                    }
                case _:
            }
        }
    }

    /**
        Whole-program conservative handle-immutability analysis.
        A Handle class is marked mutated if any expression outside its own
        non-closure constructor body (on `this`) may mutate its fields, call
        a non-read-only method on a field rooted at it, escape it to
        Dynamic/Any/extern, or share an inheritance/interface edge with a
        mutated or extern class.
        Any Handle class not marked here never receives borrow_mut() after
        construction.
    **/
    function scanMutatedHandleClasses(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        final classesByKey:Map<String, ClassType> = [];
        final subclasses:Map<String, Array<ClassType>> = [];
        final interfaceImpls:Map<String, Array<ClassType>> = [];
        final externInterfaces:Map<String, Bool> = [];

        function classOfType(t:Null<Type>):Null<ClassType> {
            if (t == null)
                return null;
            return switch (Context.follow(t)) {
                case TAbstract(a, [inner]) if (a.get().name == "Null"):
                    classOfType(inner);
                case TInst(c, _):
                    c.get();
                case _:
                    null;
            };
        }

        function isDynamicOrAny(t:Null<Type>):Bool {
            if (t == null)
                return false;
            return switch (Context.follow(t)) {
                case TAbstract(a, [inner]) if (a.get().name == "Null"):
                    isDynamicOrAny(inner);
                case TAbstract(a, _):
                    a.get().name == "Any";
                case TDynamic(_):
                    true;
                case _:
                    false;
            };
        }

        function isReadOnlyReceiverMethod(recvType:Null<Type>, methodName:String):Bool {
            if (recvType == null)
                return false;
            final cls = classOfType(recvType);
            if (cls == null) {
                return switch (Context.follow(recvType)) {
                    case TAbstract(a, [inner]) if (a.get().name == "Null"):
                        isReadOnlyReceiverMethod(inner, methodName);
                    case TAbstract(a, _):
                        final ab = a.get();
                        final abName = ab.name;
                        final abPack = ab.pack.join(".");
                        if (abName == "UString") {
                            switch (methodName) {
                                case "charAt" | "charCodeAt" | "indexOf" | "lastIndexOf"
                                    | "substr" | "substring" | "split" | "toLowerCase"
                                    | "toUpperCase" | "toString" | "length":
                                    true;
                                case _:
                                    false;
                            }
                        } else if (abName == "Map" && abPack == "haxe.ds") {
                            switch (methodName) {
                                case "exists" | "get" | "keys" | "iterator"
                                    | "keyValueIterator" | "copy" | "toString":
                                    true;
                                case _:
                                    false;
                            }
                        } else {
                            false;
                        }
                    case _:
                        false;
                };
            }
            final clsName = cls.name;
            final clsPack = cls.pack.join(".");
            if (clsName == "String" || clsName == "UString") {
                return switch (methodName) {
                    case "charAt" | "charCodeAt" | "indexOf" | "lastIndexOf"
                        | "substr" | "substring" | "split" | "toLowerCase"
                        | "toUpperCase" | "toString" | "length":
                        true;
                    case _:
                        false;
                };
            }
            if (clsName == "Array") {
                return switch (methodName) {
                    case "length" | "concat" | "copy" | "slice" | "join"
                        | "indexOf" | "lastIndexOf" | "contains"
                        | "iterator" | "keyValueIterator" | "toString":
                        true;
                    case _:
                        false;
                };
            }
            if (RustType.isContentEqSortedTable(cls)) {
                return switch (methodName) {
                    case "has" | "get" | "size" | "keyAt" | "valueAt" | "at"
                        | "contentEquals" | "toString" | "keys" | "values"
                        | "entries" | "iterator":
                        true;
                    case _:
                        false;
                };
            }
            if (clsPack == "haxe.ds" && (clsName == "IntMap" || clsName == "StringMap"
                || clsName == "ObjectMap" || clsName == "EnumValueMap" || clsName == "IMap")) {
                return switch (methodName) {
                    case "exists" | "get" | "keys" | "iterator"
                        | "keyValueIterator" | "copy" | "toString":
                        true;
                    case _:
                        false;
                };
            }
            return false;
        }

        final readOnlyMethodCache:Map<String, Bool> = [];
        final readOnlyMethodVisiting:Map<String, Bool> = [];

        function isRootedAtThis(e:TypedExpr):Bool {
            var cur = stripDecorations(e);
            while (true) {
                switch (cur.expr) {
                    case TConst(TThis):
                        return true;
                    case TField(subj, _) | TArray(subj, _):
                        cur = stripDecorations(subj);
                    case _:
                        return false;
                }
            }
        }

        function isReadOnlyNonHandleMethod(cls:Null<ClassType>, cf:Null<ClassField>):Bool {
            if (cls == null || cf == null || cls.isExtern || cls.isInterface)
                return false;
            final clsKey = RustEmissionState.handleClassKey(cls);
            if (subclasses.exists(clsKey))
                return false;
            final key = clsKey + "::" + cf.name;
            if (readOnlyMethodCache.exists(key))
                return readOnlyMethodCache.get(key);
            if (readOnlyMethodVisiting.exists(key))
                return false;
            final body = cf.expr();
            if (body == null)
                return false;
            readOnlyMethodVisiting.set(key, true);
            var safe = true;
            function check(e:TypedExpr, inClosure:Bool):Void {
                if (!safe || e == null)
                    return;
                switch (e.expr) {
                    case TConst(TThis) if (inClosure):
                        safe = false;
                    case TFunction(tf):
                        check(tf.expr, true);
                    case TBinop(OpAssign | OpAssignOp(_), left, right):
                        if (isRootedAtThis(left)) {
                            safe = false;
                            return;
                        }
                        check(left, inClosure);
                        check(right, inClosure);
                    case TUnop(OpIncrement | OpDecrement, _, target):
                        if (isRootedAtThis(target)) {
                            safe = false;
                            return;
                        }
                        check(target, inClosure);
                    case TCall(callFn, callArgs):
                        final callFnStripped = stripDecorations(callFn);
                        var isExt = false;
                        var params:Array<{name:String, t:Type, opt:Bool}> = [];
                        switch (callFnStripped.expr) {
                            case TField(r, FInstance(rc, _, rcf)):
                                final rCls = rc.get();
                                isExt = rCls.isExtern;
                                params = switch (Context.follow(rcf.get().type)) {
                                    case TFun(pa, _): pa;
                                    case _: [];
                                };
                                if (isRootedAtThis(r)
                                    && !isReadOnlyReceiverMethod(r.t, rcf.get().name)
                                    && !isReadOnlyNonHandleMethod(rCls, rcf.get())) {
                                    safe = false;
                                    return;
                                }
                            case TField(_, FStatic(sc, scf)):
                                isExt = sc.get().isExtern;
                                params = switch (Context.follow(scf.get().type)) {
                                    case TFun(pa, _): pa;
                                    case _: [];
                                };
                            case _:
                                params = switch (Context.follow(callFn.t)) {
                                    case TFun(pa, _): pa;
                                    case _: [];
                                };
                        }
                        for (i in 0...callArgs.length) {
                            final a = callArgs[i];
                            if (isRootedAtThis(a) && (isExt || (i < params.length && isDynamicOrAny(params[i].t)))) {
                                safe = false;
                                return;
                            }
                            check(a, inClosure);
                        }
                        switch (callFnStripped.expr) {
                            case TField(recv, _):
                                check(recv, inClosure);
                            case _:
                                check(callFn, inClosure);
                        }
                    case TField(recv, FInstance(rc, _, rcf)):
                        final field = rcf.get();
                        switch (field.kind) {
                            case FMethod(_):
                                if (isRootedAtThis(recv)
                                    && !isReadOnlyReceiverMethod(recv.t, field.name)
                                    && !isReadOnlyNonHandleMethod(rc.get(), field)) {
                                    safe = false;
                                    return;
                                }
                            case _:
                        }
                        check(recv, inClosure);
                    case TField(recv, FClosure(rcOpt, rcf)):
                        final field = rcf.get();
                        final rCls = rcOpt != null ? rcOpt.c.get() : classOfType(recv.t);
                        if (isRootedAtThis(recv)
                            && !isReadOnlyReceiverMethod(recv.t, field.name)
                            && !isReadOnlyNonHandleMethod(rCls, field)) {
                            safe = false;
                            return;
                        }
                        check(recv, inClosure);
                    case _:
                        haxe.macro.TypedExprTools.iter(e, sub -> check(sub, inClosure));
                }
            }
            final rootBody = switch (body.expr) {
                case TFunction(tf): tf.expr;
                case _: body;
            };
            check(rootBody, false);
            readOnlyMethodVisiting.remove(key);
            readOnlyMethodCache.set(key, safe);
            return safe;
        }

        function markMutated(cls:Null<ClassType>):Void {
            if (cls == null)
                return;
            final queue:Array<ClassType> = [cls];
            while (queue.length > 0) {
                final cur = queue.pop();
                if (cur == null)
                    continue;
                final key = RustEmissionState.handleClassKey(cur);
                if (state.mutatedHandleClasses.exists(key))
                    continue;
                state.mutatedHandleClasses.set(key, true);
                if (cur.superClass != null)
                    queue.push(cur.superClass.t.get());
                final subs = subclasses.get(key);
                if (subs != null) {
                    for (s in subs)
                        queue.push(s);
                }
            }
        }

        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                final key = RustEmissionState.handleClassKey(cls);
                classesByKey.set(key, cls);
                if (cls.superClass != null) {
                    final supKey = RustEmissionState.handleClassKey(cls.superClass.t.get());
                    var arr = subclasses.get(supKey);
                    if (arr == null) {
                        arr = [];
                        subclasses.set(supKey, arr);
                    }
                    arr.push(cls);
                }
                for (ifaceRef in cls.interfaces) {
                    final iface = ifaceRef.t.get();
                    final ifaceKey = RustEmissionState.handleClassKey(iface);
                    var arr = interfaceImpls.get(ifaceKey);
                    if (arr == null) {
                        arr = [];
                        interfaceImpls.set(ifaceKey, arr);
                    }
                    arr.push(cls);
                    if (iface.isExtern)
                        externInterfaces.set(ifaceKey, true);
                }
            case _:
        }

        for (key in classesByKey.keys()) {
            final cls = classesByKey.get(key);
            if (cls.isExtern)
                markMutated(cls);
        }
        for (ifaceKey in externInterfaces.keys()) {
            final impls = interfaceImpls.get(ifaceKey);
            if (impls != null) {
                for (impl in impls)
                    markMutated(impl);
            }
        }

        function markHandleEscape(e:TypedExpr):Void {
            if (e == null)
                return;
            final cls = classOfType(e.t);
            if (cls != null && RustDecl.usesHandleIdentity(cls))
                markMutated(cls);
        }

        function isThisRoot(e:TypedExpr):Bool {
            return switch (stripDecorations(e).expr) {
                case TConst(TThis): true;
                case _: false;
            };
        }

        function isSelfCtorTarget(e:TypedExpr, currentCls:Null<ClassType>, inCtor:Bool, closureDepth:Int):Bool {
            if (!inCtor || closureDepth > 0 || currentCls == null)
                return false;
            var cur = stripDecorations(e);
            while (true) {
                switch (cur.expr) {
                    case TArray(arr, _):
                        cur = stripDecorations(arr);
                    case TField(subj, _):
                        if (isThisRoot(subj))
                            return true;
                        final subjCls = classOfType(subj.t);
                        if (subjCls != null && RustDecl.usesHandleIdentity(subjCls))
                            return false;
                        cur = stripDecorations(subj);
                    case _:
                        return false;
                }
            }
        }

        function markTargetMutated(e:TypedExpr, currentCls:Null<ClassType>, inCtor:Bool, closureDepth:Int):Void {
            if (e == null)
                return;
            if (isSelfCtorTarget(e, currentCls, inCtor, closureDepth))
                return;
            var cur = stripDecorations(e);
            while (true) {
                switch (cur.expr) {
                    case TArray(arr, _):
                        cur = stripDecorations(arr);
                    case TField(subj, _):
                        final subjCls = classOfType(subj.t);
                        if (subjCls != null && RustDecl.usesHandleIdentity(subjCls)) {
                            markMutated(subjCls);
                        }
                        if (subjCls != null && subjCls.isInterface) {
                            final ifaceKey = RustEmissionState.handleClassKey(subjCls);
                            final impls = interfaceImpls.get(ifaceKey);
                            if (impls != null) {
                                for (impl in impls)
                                    markMutated(impl);
                            }
                            return;
                        }
                        cur = stripDecorations(subj);
                    case _:
                        return;
                }
            }
        }

        function walkExpr(e:TypedExpr, currentCls:Null<ClassType>, inCtor:Bool, closureDepth:Int):Void {
            if (e == null)
                return;
            switch (e.expr) {
                case TBinop(OpAssign | OpAssignOp(_), left, right):
                    markTargetMutated(left, currentCls, inCtor, closureDepth);
                    if (isDynamicOrAny(left.t))
                        markHandleEscape(right);
                    walkExpr(left, currentCls, inCtor, closureDepth);
                    walkExpr(right, currentCls, inCtor, closureDepth);
                case TUnop(OpIncrement | OpDecrement, _, target):
                    markTargetMutated(target, currentCls, inCtor, closureDepth);
                    walkExpr(target, currentCls, inCtor, closureDepth);
                case TVar(v, init):
                    if (init != null && isDynamicOrAny(v.t))
                        markHandleEscape(init);
                    if (init != null)
                        walkExpr(init, currentCls, inCtor, closureDepth);
                case TCast(inner, t):
                    if (t != null && isDynamicOrAny(e.t))
                        markHandleEscape(inner);
                    walkExpr(inner, currentCls, inCtor, closureDepth);
                case TFunction(tf):
                    walkExpr(tf.expr, currentCls, inCtor, closureDepth + 1);
                case TCall(fn, args):
                    final fnStripped = stripDecorations(fn);
                    var calleeParams:Array<{name:String, t:Type, opt:Bool}> = [];
                    var calleeIsExtern = false;
                    switch (fnStripped.expr) {
                        case TField(recv, FInstance(c, _, cf)):
                            final targetCls = c.get();
                            calleeIsExtern = targetCls.isExtern;
                            calleeParams = switch (Context.follow(cf.get().type)) {
                                case TFun(pa, _): pa;
                                case _: [];
                            };
                            final mName = cf.get().name;
                            final recvStripped = stripDecorations(recv);
                            final recvIsFieldRoot = switch (recvStripped.expr) {
                                case TField(_, _) | TArray(_, _): true;
                                case _: false;
                            };
                            if (recvIsFieldRoot && !isReadOnlyReceiverMethod(recv.t, mName)) {
                                final recvCls = classOfType(recv.t);
                                if (!isReadOnlyNonHandleMethod(targetCls, cf.get())) {
                                    if (recvCls != null && RustDecl.usesHandleIdentity(recvCls)) {
                                        markMutated(recvCls);
                                    }
                                    markTargetMutated(recv, currentCls, inCtor, closureDepth);
                                }
                            }
                            if (targetCls.isInterface && !isReadOnlyReceiverMethod(recv.t, mName)) {
                                final ifaceKey = RustEmissionState.handleClassKey(targetCls);
                                final impls = interfaceImpls.get(ifaceKey);
                                if (impls != null) {
                                    for (impl in impls)
                                        markMutated(impl);
                                }
                            }
                        case TField(_, FStatic(c, cf)):
                            calleeIsExtern = c.get().isExtern;
                            calleeParams = switch (Context.follow(cf.get().type)) {
                                case TFun(pa, _): pa;
                                case _: [];
                            };
                        case _:
                            calleeParams = switch (Context.follow(fn.t)) {
                                case TFun(pa, _): pa;
                                case _: [];
                            };
                    }
                    for (i in 0...args.length) {
                        final a = args[i];
                        if (calleeIsExtern) {
                            markHandleEscape(a);
                        } else if (i < calleeParams.length && isDynamicOrAny(calleeParams[i].t)) {
                            markHandleEscape(a);
                        }
                        walkExpr(a, currentCls, inCtor, closureDepth);
                    }
                    switch (fnStripped.expr) {
                        case TField(recv, _):
                            walkExpr(recv, currentCls, inCtor, closureDepth);
                        case _:
                            walkExpr(fn, currentCls, inCtor, closureDepth);
                    }
                case TField(recv, FInstance(c, _, cf)):
                    final field = cf.get();
                    switch (field.kind) {
                        case FMethod(_):
                            final targetCls = c.get();
                            final mName = field.name;
                            if (!isReadOnlyReceiverMethod(recv.t, mName)) {
                                final recvCls = classOfType(recv.t);
                                if (!isReadOnlyNonHandleMethod(targetCls, field)) {
                                    if (recvCls != null && RustDecl.usesHandleIdentity(recvCls)) {
                                        markMutated(recvCls);
                                    }
                                    markTargetMutated(recv, currentCls, inCtor, closureDepth);
                                }
                                if (targetCls.isInterface) {
                                    final ifaceKey = RustEmissionState.handleClassKey(targetCls);
                                    final impls = interfaceImpls.get(ifaceKey);
                                    if (impls != null) {
                                        for (impl in impls)
                                            markMutated(impl);
                                    }
                                }
                            }
                        case _:
                    }
                    walkExpr(recv, currentCls, inCtor, closureDepth);
                case TField(recv, FClosure(cOpt, cf)):
                    final field = cf.get();
                    final targetCls = cOpt != null ? cOpt.c.get() : classOfType(recv.t);
                    final mName = field.name;
                    if (!isReadOnlyReceiverMethod(recv.t, mName)) {
                        final recvCls = classOfType(recv.t);
                        if (targetCls == null || !isReadOnlyNonHandleMethod(targetCls, field)) {
                            if (recvCls != null && RustDecl.usesHandleIdentity(recvCls)) {
                                markMutated(recvCls);
                            }
                            markTargetMutated(recv, currentCls, inCtor, closureDepth);
                        }
                        if (targetCls != null && targetCls.isInterface) {
                            final ifaceKey = RustEmissionState.handleClassKey(targetCls);
                            final impls = interfaceImpls.get(ifaceKey);
                            if (impls != null) {
                                for (impl in impls)
                                    markMutated(impl);
                            }
                        }
                    }
                    walkExpr(recv, currentCls, inCtor, closureDepth);
                case TNew(c, _, args):
                    final newCls = c.get();
                    final ctorIsExtern = newCls.isExtern;
                    final ctorParams = newCls.constructor != null ? switch (Context.follow(newCls.constructor.get().type)) {
                        case TFun(pa, _): pa;
                        case _: [];
                    } : [];
                    for (i in 0...args.length) {
                        final a = args[i];
                        if (ctorIsExtern || (i < ctorParams.length && isDynamicOrAny(ctorParams[i].t)))
                            markHandleEscape(a);
                        walkExpr(a, currentCls, inCtor, closureDepth);
                    }
                case _:
                    haxe.macro.TypedExprTools.iter(e, sub -> walkExpr(sub, currentCls, inCtor, closureDepth));
            }
        }

        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.isExtern || !inSourceScope(cls.pos))
                    continue;
                final ctor = cls.constructor != null ? cls.constructor.get() : null;
                if (ctor != null && ctor.expr() != null) {
                    switch (ctor.expr().expr) {
                        case TFunction(tf):
                            walkExpr(tf.expr, cls, true, 0);
                        case _:
                            walkExpr(ctor.expr(), cls, true, 0);
                    }
                }
                for (f in cls.fields.get()) {
                    final body = f.expr();
                    if (body != null)
                        walkExpr(body, cls, false, 0);
                }
                for (f in cls.statics.get()) {
                    final body = f.expr();
                    if (body != null)
                        walkExpr(body, cls, false, 0);
                }
            case _:
        }

        // Propagate interface mutability: if any implementor of an interface is
        // mutated, conservatively mark all sibling implementors mutated too.
        var changed = true;
        while (changed) {
            changed = false;
            for (ifaceKey in interfaceImpls.keys()) {
                final impls = interfaceImpls.get(ifaceKey);
                if (impls == null || impls.length == 0)
                    continue;
                var anyMut = false;
                for (impl in impls) {
                    if (state.mutatedHandleClasses.exists(RustEmissionState.handleClassKey(impl))) {
                        anyMut = true;
                        break;
                    }
                }
                if (anyMut) {
                    for (impl in impls) {
                        final k = RustEmissionState.handleClassKey(impl);
                        if (!state.mutatedHandleClasses.exists(k)) {
                            markMutated(impl);
                            changed = true;
                        }
                    }
                }
            }
        }
    }

    /**
        Copies concrete implementation shapes onto interface methods. Interface
        fields have no bodies, so this must run after the fallibility scan.
    **/
    function scanInterfaceMethodShapes(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        // The receiver mutability of an interface method is the union over
        // its implementing classes: the trait and every impl must agree on
        // one receiver form, and any impl that writes through the receiver
        // forces the mutable form. A later implementor that does not write
        // keeps an already-mutating entry, so this walk never clears it.
        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.isInterface) continue;
                for (ifaceRef in cls.interfaces) {
                    final iface = ifaceRef.t.get();
                    for (ifField in iface.fields.get()) {
                        var impl:haxe.macro.Type.ClassField = null;
                        for (field in cls.fields.get()) if (field.name == ifField.name) impl = field;
                        if (impl == null) continue;
                        final key = RustEmissionState.funcKey(cls.module, impl.name, false);
                        final interfaceKey = RustEmissionState.funcKey(iface.module, ifField.name, false);
                        final implementationError = state.funcErrorTypes.get(key);
                        final implementationErrorPair = implementationError != null ? implementationError : state.funcErrorEnums.get(key);
                        final declaredError = state.funcErrorTypes.get(interfaceKey);
                        final declaredErrorPair = declaredError != null ? declaredError : state.funcErrorEnums.get(interfaceKey);
                        final errorPair = declaredErrorPair != null ? declaredErrorPair : implementationErrorPair;
                        final shapeKey = RustEmissionState.interfaceMethodKey(iface.module, iface.name, ifField.name);
                        final previous = state.interfaceMethodShapes.get(shapeKey);
                        state.interfaceMethodShapes.set(shapeKey, {
                            isFallible: errorPair != null || state.funcErrorEnums.exists(key) || (previous != null && previous.isFallible),
                            isMutating: RustDecl.isSharedInterface(iface) || RustDecl.fieldWritesReceiver(impl) || (previous != null && previous.isMutating),
                            errorModule: errorPair != null ? errorPair.module : (previous != null ? previous.errorModule : null),
                            errorName: errorPair != null ? errorPair.name : (previous != null ? previous.errorName : null)
                        });
                    }
                    for (ifField in iface.statics.get()) {
                        var impl:haxe.macro.Type.ClassField = null;
                        for (field in cls.statics.get()) if (field.name == ifField.name) impl = field;
                        if (impl == null) continue;
                        final interfaceKey = RustEmissionState.funcKey(iface.module, ifField.name, true);
                        final error = state.funcErrorTypes.get(interfaceKey);
                        state.interfaceMethodShapes.set(RustEmissionState.interfaceMethodKey(iface.module, iface.name, ifField.name), {
                            isFallible: state.funcErrorEnums.exists(interfaceKey) || error != null,
                            isMutating: false,
                            errorModule: error != null ? error.module : state.errorModule,
                            errorName: error != null ? error.name : state.errorName
                        });
                    }
                }
            case _:
        }
        // The trait-mutation registry must be complete before any class
        // renders: a class body's mutability verdicts consult it, and an
        // incrementally filled registry would make those verdicts depend
        // on module order. (InterfaceKeyedTraitMutation)
        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (!cls.isInterface)
                    continue;
                for (f in cls.fields.get()) {
                    final shape = state.interfaceMethodShapes.get(RustEmissionState.interfaceMethodKey(cls.module, cls.name, f.name));
                    if (shape != null && shape.isMutating)
                        RustDecl.mutatingTraitMethods.set(RustEmissionState.interfaceMethodKey(cls.module, cls.name, f.name), true);
                }
            case _:
        }
        RustOwnershipSummary.invalidateParamCaches();
        RustOwnershipSummary.scanTornOffFunctions(mtypes);
        // Reconcile interface union member lists after implementations'
        // error sets have been fully resolved by scanFallibility. An
        // implementation whose resolved union carries members the interface
        // union does not passes them through so the trait signature covers
        // every implementation's reachable error set. Skip the interface
        // union itself, which wrapped implementations contribute back as a
        // member.
        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.isInterface) continue;
                for (ifaceRef in cls.interfaces) {
                    final iface = ifaceRef.t.get();
                    for (ifField in iface.fields.get()) {
                        var impl:haxe.macro.Type.ClassField = null;
                        for (field in cls.fields.get()) if (field.name == ifField.name) impl = field;
                        if (impl == null) continue;
                        final declaredError = state.funcErrorTypes.get(RustEmissionState.funcKey(iface.module, ifField.name, false));
                        if (declaredError == null || !state.isSyntheticErrorType(declaredError.name)) continue;
                        final implementationError = state.funcErrorTypes.get(RustEmissionState.funcKey(cls.module, impl.name, false));
                        if (implementationError == null || !state.isSyntheticErrorType(implementationError.name)) continue;
                        if (implementationError.name == declaredError.name) continue;
                        final implementationMembers = state.syntheticErrorMembers(implementationError.name);
                        if (implementationMembers == null) continue;
                        final declaredMembers = state.syntheticErrorMembers(declaredError.name);
                        if (declaredMembers == null) continue;
                        for (item in implementationMembers) {
                            if (item.name == declaredError.name) continue;
                            var seen = false;
                            for (m in declaredMembers)
                                if (m.module == item.module && m.name == item.name)
                                    seen = true;
                            if (!seen)
                                declaredMembers.push(item);
                        }
                    }
                }
            case _:
        }
        // Refresh variant tables after the reconciliation above.
        for (module in state.syntheticErrorEnums.keys()) {
            final kcname = module.substr(module.lastIndexOf(".") + 1);
            for (decl in state.syntheticErrorEnums.get(module)) {
                final variants:Map<String, String> = [];
                for (item in decl.members) {
                    final variant = StringTools.startsWith(item.name, kcname)
                        && StringTools.endsWith(item.name, "Fault") ? item.name.substr(kcname.length) : item.name + "Fault";
                    variants.set(item.module + "::" + item.name, variant);
                }
                state.syntheticErrorVariants.set(decl.name, variants);
            }
        }
    }

    /**
        Records which extension class claims each method name for a receiver
        type. An inherent impl carries at most one method of a given name, so
        two `:extension` classes targeting one receiver with the same method
        currently emit duplicate definitions (E0592); the claim set lets the
        declaration and every call site agree to lower both as namespaced
        free functions instead. (ExtensionNameCollision)
    **/
    function scanExtensionMethodClaims(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.isExtern || cls.isInterface || !inSourceScope(cls.pos))
                    continue;
                for (f in cls.statics.get()) {
                    if (!StaticFunctionMarkers.isExtension(f))
                        continue;
                    final params = switch (Context.follow(f.type)) {
                        case TFun(args, _): args;
                        case _: [];
                    };
                    if (params.length == 0 || StaticFunctionMarkers.isTypeParameter(params[0].t))
                        continue;
                    final claimKey = RustDecl.receiverClaimKey(params[0].t);
                    if (claimKey == null)
                        continue;
                    final key = claimKey + "::" + RustImports.toSnakeCase(f.name);
                    var owners = state.extensionMethodClaims.get(key);
                    if (owners == null) {
                        owners = [];
                        state.extensionMethodClaims.set(key, owners);
                    }
                    final owner = cls.module + "." + cls.name;
                    if (owners.indexOf(owner) < 0)
                        owners.push(owner);
                }
            case _:
        }
    }

    /**
        Collects the private static functions reachable from emitted code
        and records them in state.referencedStatics. References from any
        field body of an in-scope class seed the set; a reached candidate's
        own body then contributes its references, iterated to a fixpoint so
        a chain of private statics reachable only from dead code dies with
        it. Public members, tests, and @:keep fields are never candidates;
        their emission does not depend on references.
        StaticReferenceScan.scan stays a producer, computing the reference set
        that
        RustEmissionPlan.fieldEmit derives from (computeEmissionPlan phase 2)
        and makes no emission decision itself. The plan is the only
        emission-judgment consumer, so having the scan read the plan would
        be circular.
    **/
    function scanStaticReferences(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        final referenced = StaticReferenceScan.scan(mtypes, cls -> !cls.isExtern
            && (RuntimeResidents.isResident(cls.module) || inSourceScope(cls.pos)),
            cls -> RustDecl.isExceptionSubclass(cls));
        for (key in referenced.keys())
            state.referencedStatics.set(key, true);
    }

    /**
        Builds the emission plan every emission decision reads, pre-computed
        once at preScan so compileClassImpl, scanFallibility, and
        includeStaticFunc all read one consistent answer, so no site
        re-derives the same question from different data.

        1. referencedImplModules: synthetic-impl modules whose statics are
           referenced from emitted bodies, replacing the state.referencedImpls
           read in compileClassImpl (whole-class drop) and scanFallibility
           (skip registration). Populated by walking every in-scope class
           body, so
           the plan already knows every module expression rendering
           (RustExpr.hx static call sites) will mark at render time.

        2. fieldEmit: private static functions reached by the static scan,
           replacing includeStaticFunc and the same-field gate in
           scanFallibility. Instance members, public statics, @:test statics,
           and exception-subclass statics always emit, handled inside
           RustEmissionPlan.shouldEmitStaticField.
    **/
    function computeEmissionPlan(mtypes:Array<haxe.macro.Type.ModuleType>):RustEmissionPlan {
        final plan = new RustEmissionPlan();
        // Phase 1: body-walk for referenced synthetic impls.
        function collect(e:TypedExpr):Void {
            switch (e.expr) {
                case TField(_, FStatic(c, _)):
                    final ccls = c.get();
                    if (ccls.module != "" && isSyntheticImpl(ccls.name))
                        plan.referencedImplModules.set(ccls.module, true);
                case _:
            }
            haxe.macro.TypedExprTools.iter(e, collect);
        }
        for (mt in mtypes) {
            switch (mt) {
                case TClassDecl(c):
                    final cls = c.get();
                    // Emission scope: walk only the bodies the emitter renders.
                    if (cls.isExtern || !(RuntimeResidents.isResident(cls.module) || inSourceScope(cls.pos)))
                        continue;
                    for (f in cls.statics.get()) {
                        final e = f.expr();
                        if (e == null)
                            continue;
                        // Field-emission gate: a static var always emits, as do
                        // public / @:test / exception-subclass statics; any
                        // other private static emits only when the reference
                        // scan (state.referencedStatics) reached it.
                        final emit = switch (f.kind) {
                            case FMethod(_):
                                f.isPublic || f.meta.has(":test")
                                    || RustDecl.isExceptionSubclass(cls)
                                    || state.referencedStatics.exists(cls.module + "." + f.name);
                            case _:
                                true;
                        };
                        if (emit)
                            collect(e);
                    }
                    for (f in cls.fields.get()) {
                        final e = f.expr();
                        if (e != null)
                            collect(e);
                    }
                    final ctor = cls.constructor != null ? cls.constructor.get() : null;
                    if (ctor != null) {
                        final e = ctor.expr();
                        if (e != null)
                            collect(e);
                    }
                case _:
            }
        }
        // Phase 2: field-emission map from the static-reference scan.
        for (key in state.referencedStatics.keys())
            plan.fieldEmit.set(key, true);
        return plan;
    }

    /**
        Computes the fallibility of every function in source scope. Direct
        throws and runtime-shim calls make a function fallible, and the
        property then spreads to callers through call edges until nothing
        changes. Each fallible function carries the error enum it can
        produce, so Result-returning callers lower with the right error
        type.
    **/
    function scanFallibility(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        function isPassByRefType(t:Type):Bool {
            return switch (Context.follow(t)) {
                case TAbstract(a, _) if (a.get().name == "ReadOnlyArray"): true;
                case TInst(c, _) if (c.get().name == "Array" || c.get().name == "Bytes" || c.get().name == "String"): true;
                case _: false;
            };
        }
        function recordModule(t:Type):Null<String> {
            return switch (Context.follow(t)) {
                case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1): recordModule(params[0]);
                case TInst(c, _) if (!c.get().isInterface): c.get().module + "::" + c.get().name;
                case TType(d, _): recordModule(d.get().type);
                case _: null;
            };
        }
        function markRecordCloneArgs(fn:TypedExpr, args:Array<TypedExpr>):Void {
            final paramTypes:Array<Type> = switch (Context.follow(fn.t)) {
                case TFun(params, _): [for (p in params) p.t];
                case _: [];
            };
            for (i in 0...args.length) {
                if (i >= paramTypes.length || isPassByRefType(paramTypes[i]))
                    continue;
                final isLocal = switch (stripDecorations(args[i]).expr) {
                    case TLocal(_): true;
                    case _: false;
                };
                if (isLocal) {
                    final module = recordModule(args[i].t);
                    if (module != null)
                        state.recordCloneTypes.set(module, true);
                }
            }
        }
        // A call with omitted arguments inlines the callee's registered
        // coalescing defaults at the call site, so any fallible call inside
        // such a default is a real error source of the caller even though it
        // never appears in the typed Haxe argument list. Record those inner
        // calls as propagation edges so the caller's Result error type covers
        // them the same way an explicit call would.
        function recordDefaultCallEdges(modulePath:String, fieldName:String, ?className:String, providedCount:Int,
                callExprs:Array<TypedExpr>,
                entry:{key:String, edges:Array<{callee:String, absorbed:Array<String>}>}, absorbed:Array<String>):Void {
            function visitDefault(value:DefaultArgExpander.CoalescingDefaultValue):Void {
                switch (value) {
                    case CStaticCall(calleeModule, _, methodName, args):
                        entry.edges.push({
                            callee: RustEmissionState.funcKey(calleeModule, methodName, true),
                            absorbed: absorbed.slice(0, absorbed.length)
                        });
                        for (arg in args)
                            visitDefault(arg);
                    case CConstructorCall(calleeModule, _, args):
                        entry.edges.push({
                            callee: RustEmissionState.funcKey(calleeModule, "new", false),
                            absorbed: absorbed.slice(0, absorbed.length)
                        });
                        for (arg in args)
                            visitDefault(arg);
                    case CMethodCall(receiver, _, args):
                        visitDefault(receiver);
                        for (arg in args)
                            visitDefault(arg);
                    case CFieldAccess(receiver, _):
                        visitDefault(receiver);
                    case CConditional(condition, ifTrue, ifFalse):
                        visitDefault(condition);
                        visitDefault(ifTrue);
                        visitDefault(ifFalse);
                    case CBinaryOp(_, left, right):
                        visitDefault(left);
                        visitDefault(right);
                    case _:
                }
            }
            // Omitted arguments: fewer expressions than the parameter list.
            final omitted = DefaultArgExpander.omittedCallDefaults(modulePath, fieldName, providedCount, className);
            if (omitted != null) {
                for (item in omitted)
                    visitDefault(item.value);
            }
            // Null-provided arguments: explicit null that the Rust emission
            // replaces with the parameter's coalescing default. Process those
            // defaults the same way so fallible calls inside them become edges.
            if (callExprs != null && callExprs.length > 0) {
                final allDefaults = DefaultArgExpander.omittedCallDefaults(modulePath, fieldName, 0, className);
                if (allDefaults != null) {
                    for (i in 0...callExprs.length) {
                        if (i >= allDefaults.length) break;
                        if (stripDecorations(callExprs[i]).expr.match(TConst(TNull))) {
                            visitDefault(allDefaults[i].value);
                        }
                    }
                }
            }
        }
        final fallible = new Map<String, Bool>();
        final enumOf = new Map<String, {module:String, name:String}>();
        final conflicts = new Map<String, Bool>();
        final members:Map<String, Array<{module:String, name:String}>> = [];
        // An edge records the error enums its call site sits inside a try
        // region for: a fully handled domain does not infect the enclosing
        // function (features/06 catch-site lowering).
        final entries:Array<{key:String, edges:Array<{callee:String, absorbed:Array<String>}>}> = [];
        // Rethrow growth registrations met during the walk are deferred until
        // the funcErrorTypes fixpoint below has settled: the registration
        // must resolve the containing function's Result error enum (the same
        // identity the emitter's throwVariant lookup uses), and that map only
        // exists after propagation (t-munebyud-bxbr). The absorbed snapshot
        // holds the enclosing region domains at walk time: a throw absorbed
        // into a region looks its variant up under that region's catch domain
        // (the payload enum itself), because RustExpr regionStatementLines
        // retargets errorTypeName to the caught domain for the whole region
        // body; an unabsorbed throw looks it up under the function's Result
        // error enum.
        final pendingThrowVariants:Array<{key:String, thrown:TypedExpr, ownerClass:ClassType, absorbed:Array<String>}> = [];
        final interfaceGather:Map<String, Array<{module:String, name:String}>> = [];
        function mergeEnum(key:String, pair:{module:String, name:String}):Bool {
            final existing = enumOf.get(key);
            if (existing == null) {
                enumOf.set(key, pair);
                members.set(key, [pair]);
                return true;
            }
            if (existing.module != pair.module || existing.name != pair.name) {
                conflicts.set(key, true);
            }
            final current = members.get(key);
            if (current == null) {
                members.set(key, [existing, pair]);
            } else {
                var seen = false;
                for (item in current)
                    if (item.module == pair.module && item.name == pair.name)
                        seen = true;
                if (!seen)
                    current.push(pair);
            }
            return false;
        }
        function declareUnion(key:String, set:Array<{module:String, name:String}>):{module:String, name:String} {
            final sep = key.indexOf("::");
            final module = key.substr(0, sep);
            final tail = key.substr(sep + 2);
            final dot = tail.indexOf(".");
            final fieldName = tail.substr(dot + 1);
            final className = module.substr(module.lastIndexOf(".") + 1);
            final unionName = className + RustImports.toUpperCamelCase(fieldName) + "Fault";
            if (state.isSyntheticErrorType(unionName))
                return {module: module, name: unionName};
            final variants:Map<String, String> = [];
            for (item in set) {
                final variant = StringTools.startsWith(item.name, className)
                    && StringTools.endsWith(item.name, "Fault") ? item.name.substr(className.length) : item.name + "Fault";
                variants.set(item.module + "::" + item.name, variant);
            }
            var decls = state.syntheticErrorEnums.get(module);
            if (decls == null) {
                decls = [];
                state.syntheticErrorEnums.set(module, decls);
            }
            decls.push({name: unionName, members: set});
            state.syntheticErrorVariants.set(unionName, variants);
            return {module: module, name: unionName};
        }
        // A u32 length write lowers through u32::try_from(...)?, so its
        // overflow belongs to the same error enum the runtime shims use.
        function markFallibleThroughLength(key:String):Void {
            fallible.set(key, true);
            if (state.errorModule != null && state.errorName != null) {
                mergeEnum(key, {module: state.errorModule, name: state.errorName});
            }
        }
        for (mt in mtypes) {
            switch (mt) {
                case TClassDecl(c):
                    final cls = c.get();
                    if (cls.isExtern || !inSourceScope(cls.pos)) {
                        continue;
                    }
                    // Emission gating for the registration below reads the
                    // emission plan's referenced-impl set (compileClassImpl
                    // drops an unreferenced synthetic impl the same way) and
                    // keeps the emitter's inline-only filter: an unreferenced
                    // synthetic impl and an inline-only class drop whole
                    // classes, so nothing inside them renders and nothing
                    // inside them may register growth output. A marked
                    // value-type abstract's impl is exempt: `valueTypeDecl`
                    // renders its `_new` as the public constructor regardless
                    // of the referenced-impl set, and construction sites call
                    // the `_new` static directly. Skipping it would leave a
                    // throwing constructor's fault unregistered, so its
                    // construction sites would be misclassified infallible.
                    if (isSyntheticImpl(cls.name) && ValueTypeSupport.markedAbstractOfClass(cls) == null
                        && !emissionPlan.isImplModuleReferenced(cls.module)) {
                        continue;
                    }
                    if (!cls.isInterface && scanClassInlineOnly(cls)) {
                        continue;
                    }
                    function scanField(field:haxe.macro.Type.ClassField, isStatic:Bool) {
                        // Whole-field emission gate: the emission plan answers
                        // the same question includeStaticFunc asks at emission
                        // time. Instance members, public members and tests
                        // always emit; a private static of an exception
                        // subclass always emits; any other private static
                        // emits only when referenced.
                        final fieldEmitted = emissionPlan.shouldEmitStaticField(cls, field, isStatic);
                        switch (field.type) {
                            case TFun(_, _):
                                final body = field.expr();
                                if (body == null)
                                    return;
                                final key = RustEmissionState.funcKey(cls.module, field.name, isStatic);
                                final entry = {key: key, edges: new Array<{callee:String, absorbed:Array<String>}>()};
                                function walk(e:TypedExpr, absorbed:Array<String>) {
                                    function descend() {
                                        haxe.macro.TypedExprTools.iter(e, function(child) walk(child, absorbed));
                                    }
                                    switch (e.expr) {
                                        case TThrow(t):
                                            final pair = thrownPayloadEnum(stripDecorations(t));
                                            if (pair != null && absorbed.indexOf(pair.module) >= 0) {
                                                // The region's clauses catch this domain.
                                            } else {
                                                fallible.set(key, true);
                                                if (pair != null) {
                                                    mergeEnum(key, pair);
                                                }
                                            }
                                            // A rethrow of a caught exception value
                                            // still renders the exception class
                                            // wrapped in a growth variant of the
                                            // payload enum, absorbed or not: the
                                            // reference needs the variant emitted
                                            // either way. (ThrowFaultVariantGrowth)
                                            // The growth variant is emitted
                                            // output, so the registration only
                                            // runs for functions the emitter
                                            // keeps: registering from pruned
                                            // bodies (an unreferenced private
                                            // static) grew declared enums no
                                            // live match covered (regression
                                            // fix, PIT ThrowFaultVariantGrowth).
                                            if (fieldEmitted) {
                                                pendingThrowVariants.push({key: key, thrown: stripDecorations(t), ownerClass: cls, absorbed: absorbed.slice(0, absorbed.length)});
                                            }
                                            descend();
                                        case TIf(condition, ifTrue, ifFalse):
                                            switch (condition.expr) {
                                                case TBinop(OpEq | OpNotEq, left, right):
                                                    final leftClean = stripDecorations(left);
                                                    final rightClean = stripDecorations(right);
                                                    final candidate = switch (leftClean.expr) {
                                                        case TLocal(v) if (rightClean.expr.match(TConst(TNull))): v;
                                                        case _: switch (rightClean.expr) {
                                                                case TLocal(v) if (leftClean.expr.match(TConst(TNull))): v;
                                                                case _: null;
                                                            }
                                                    };
                                                    if (candidate != null) {
                                                        final selected = switch (ifTrue.expr) {
                                                            case TLocal(v) if (v.id == candidate.id): true;
                                                            case _: ifFalse != null ? switch (ifFalse.expr) {
                                                                    case TLocal(v) if (v.id == candidate.id): true;
                                                                    case _: false;
                                                                } : false;
                                                        };
                                                        if (selected) {
                                                            final module = recordModule(candidate.t);
                                                            if (module != null)
                                                                state.recordCloneTypes.set(module, true);
                                                        }
                                                    }
                                                case _:
                                            }
                                            descend();
                                        case TCall(fn, callArgs):
                                            markRecordCloneArgs(fn, callArgs);
                                            switch (fn.expr) {
                                                case TField(_, FInstance(cc, _, cf)):
                                                    final calleeName = cf.get().name;
                                                    if (isStringBufFaultOp(cc.get().module, calleeName)) {
                                                        // stdlib/08: the buffer checks end the owner
                                                        // through Err, in std.UStringFault.
                                                        final payload = state.exceptionPayloads.get(RustEmissionState.identityKey("std.UStringException", "UStringException"));
                                                        final faultModule = payload != null ? payload : "std.UStringFault";
                                                        if (absorbed.indexOf(faultModule) < 0) {
                                                            fallible.set(key, true);
                                                            mergeEnum(key, {module: faultModule, name: faultModule.split(".").pop()});
                                                        }
                                                    }
                                                    if (RustEmissionState.runtimeShimIsFallible(calleeName)) {
                                                        if (!(state.errorModule != null && absorbed.indexOf(state.errorModule) >= 0)) {
                                                            fallible.set(key, true);
                                                            if (state.errorModule != null && state.errorName != null) {
                                                                mergeEnum(key, {module: state.errorModule, name: state.errorName});
                                                            }
                                                        }
                                                    } else {
                                                        if (isLengthConversion(calleeName, callArgs)
                                                            && !(state.errorModule != null && absorbed.indexOf(state.errorModule) >= 0)) {
                                                            markFallibleThroughLength(key);
                                                        }
                                                        entry.edges.push({
                                                            callee: RustEmissionState.funcKey(cc.get().module, calleeName, false),
                                                            absorbed: absorbed.slice(0, absorbed.length)
                                                        });
                                                        recordDefaultCallEdges(cc.get().module, calleeName, cc.get().name, callArgs.length, callArgs, entry, absorbed);
                                                    }
                                                case TField(_, FStatic(cc, cf)):
                                                    final calleeName = cf.get().name;
                                                    final fsReturnsStdResult = switch (Context.follow(cf.get().type)) {
                                                        case TFun(_, ret): RustType.isStdResultType(ret);
                                                        case _: false;
                                                    };
                                                    if ((RustEmissionState.stdFsFallibleMember(cc.get().module, calleeName) && !fsReturnsStdResult)
                                                        || RustEmissionState.nodeFsExternFallibleMember(cc.get(), calleeName)) {
                                                        // A std.Fs host operation fails with the
                                                        // canonical std.FsError domain; a call the
                                                        // enclosing catch already absorbs stays out
                                                        // (docs/specs/stdlib/17-platform-modules.md).
                                                        if (absorbed.indexOf("std.FsError") < 0) {
                                                            // The payload enum is co-emitted in the
                                                            // declaring exception's module, so the error
                                                            // slot must name that module or the generated
                                                            // path resolves to a file that does not exist.
                                                            // A node:fs extern whose std.FsError payload has no
                                                            // registration in this scope has no Rust face; it is
                                                            // host-only, so it neither makes the enclosing function
                                                            // fallible nor aborts the scan. The native std.Fs edge
                                                            // still requires the declared domain and keeps its
                                                            // diagnostic.
                                                            final emitted = state.payloadEnumModules.get(RustEmissionState.identityKey("std.FsError", "FsError"));
                                                            final hostOnlyNodeFs = emitted == null
                                                                && RustEmissionState.nodeFsExternFallibleMember(cc.get(), calleeName);
                                                            if (!hostOnlyNodeFs) {
                                                                fallible.set(key, true);
                                                                if (emitted == null) {
                                                                    Context.error("std.FsError domain is not emitted in this compilation scope", field.pos);
                                                                } else {
                                                                    mergeEnum(key, {module: emitted, name: "FsError"});
                                                                }
                                                            }
                                                        }
                                                    } else if (RustEmissionState.runtimeShimIsFallible(calleeName)) {
                                                        if (!(state.errorModule != null && absorbed.indexOf(state.errorModule) >= 0)) {
                                                            fallible.set(key, true);
                                                            if (state.errorModule != null && state.errorName != null) {
                                                                mergeEnum(key, {module: state.errorModule, name: state.errorName});
                                                            }
                                                        }
                                                    } else {
                                                        if (isLengthConversion(calleeName, callArgs)
                                                            && !(state.errorModule != null && absorbed.indexOf(state.errorModule) >= 0)) {
                                                            markFallibleThroughLength(key);
                                                        }
                                                        entry.edges.push({
                                                            callee: RustEmissionState.funcKey(cc.get().module, calleeName, true),
                                                            absorbed: absorbed.slice(0, absorbed.length)
                                                        });
                                                        recordDefaultCallEdges(cc.get().module, calleeName, cc.get().name, callArgs.length, callArgs, entry, absorbed);
                                                    }
                                                case _:
                                            }
                                            descend();
                                        case TTry(regionBody, regionCatches):
                                            // The caught domain vanishes inside the
                                            // region body; the handler expressions
                                            // keep every edge they carry.
                                            final caughtModules = [for (c in regionCatches) caughtPayloadEnumModuleOf(c.v)];
                                            final absorbedBody = absorbed.concat([for (m in caughtModules) if (m != null) m]);
                                            walk(regionBody, absorbedBody);
                                            for (c in regionCatches) {
                                                walk(c.expr, absorbed);
                                            }
                                        case TNew(c, _, callArgs):
                                            // A construction is a call edge into the
                                            // class constructor: a throwing
                                            // constructor infects its construction
                                            // sites (feature spec 27). Omitted
                                            // constructor defaults are inlined at the
                                            // construction site, so their inner
                                            // calls propagate here too.
                                            entry.edges.push({
                                                callee: RustEmissionState.funcKey(c.get().module, "new", false),
                                                absorbed: absorbed.slice(0, absorbed.length)
                                            });
                                            recordDefaultCallEdges(c.get().module, "new", c.get().name, callArgs.length, callArgs, entry, absorbed);
                                            descend();
                                        case _:
                                            descend();
                                    }
                                }
                                walk(body, []);
                                entries.push(entry);
                            case _:
                        }
                    }
                    for (field in cls.statics.get())
                        scanField(field, true);
                    for (field in cls.fields.get())
                        scanField(field, false);
                    // The constructor sits outside `fields` on
                    // `cls.constructor`; its body joins the fallibility
                    // fixed point so a throwing constructor renders
                    // Result<Self, E> and its construction sites
                    // propagate (feature spec 27).
                    final ctor = cls.constructor;
                    if (ctor != null) {
                        scanField(ctor.get(), false);
                    }
                case _:
            }
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (entry in entries) {
                for (edge in entry.edges) {
                    final edgeEnum = enumOf.get(edge.callee);
                    if (edgeEnum == null)
                        continue;
                    if (edge.absorbed.indexOf(edgeEnum.module) >= 0)
                        continue;
                    if (mergeEnum(entry.key, edgeEnum))
                        changed = true;
                    if (!fallible.exists(entry.key)) {
                        fallible.set(entry.key, true);
                        changed = true;
                    }
                }
            }
        }
        // An interface method has no body to scan, so its trait signature
        // must cover every implementation. Collect the implementing bodies'
        // error sets after propagation; a method whose implementations
        // disagree forms one union so the trait, every impl, and every call
        // site share a single Result error type.
        for (mt in mtypes) switch (mt) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.isInterface || cls.isExtern || !inSourceScope(cls.pos))
                    continue;
                for (ifaceRef in cls.interfaces) {
                    final iface = ifaceRef.t.get();
                    for (ifField in iface.fields.get()) {
                        var impl:haxe.macro.Type.ClassField = null;
                        for (field in cls.fields.get()) if (field.name == ifField.name) impl = field;
                        if (impl == null) continue;
                        final implKey = RustEmissionState.funcKey(cls.module, impl.name, false);
                        final set = members.get(implKey);
                        final pairs = set != null ? set : (enumOf.get(implKey) != null ? [enumOf.get(implKey)] : []);
                        if (pairs.length == 0) continue;
                        final ifaceKey = RustEmissionState.funcKey(iface.module, ifField.name, false);
                        var gather = interfaceGather.get(ifaceKey);
                        if (gather == null) {
                            gather = [];
                            interfaceGather.set(ifaceKey, gather);
                        }
                        for (pair in pairs) {
                            var seen = false;
                            for (item in gather)
                                if (item.module == pair.module && item.name == pair.name)
                                    seen = true;
                            if (!seen)
                                gather.push(pair);
                        }
                    }
                }
            case _:
        }
        for (ifaceKey in interfaceGather.keys()) {
            final gather = interfaceGather.get(ifaceKey);
            if (gather.length < 2)
                continue;
            final unionPair = declareUnion(ifaceKey, gather);
            enumOf.set(ifaceKey, unionPair);
            members.set(ifaceKey, [unionPair]);
            fallible.set(ifaceKey, true);
            conflicts.remove(ifaceKey);
        }
        // Callers of a newly unioned interface method absorb the union in a
        // second propagation pass, before any caller union is declared, so
        // the interface union becomes a member of each caller's own union.
        changed = true;
        while (changed) {
            changed = false;
            for (entry in entries) {
                for (edge in entry.edges) {
                    final edgeEnum = enumOf.get(edge.callee);
                    if (edgeEnum == null)
                        continue;
                    if (edge.absorbed.indexOf(edgeEnum.module) >= 0)
                        continue;
                    // A callee union that already covers every error the
                    // caller carries becomes the caller's Result directly;
                    // nesting it as a member would need a leaf conversion
                    // the catch lowering cannot build.
                    if (state.isSyntheticErrorType(edgeEnum.name)) {
                        final nested = state.syntheticErrorMembers(edgeEnum.name);
                        final current = members.get(entry.key);
                        var covered = current != null && nested != null && current.length > 0;
                        if (covered) {
                            for (item in current)
                                if (nested.indexOf(item) < 0)
                                    covered = false;
                        }
                        if (covered) {
                            members.set(entry.key, [edgeEnum]);
                            enumOf.set(entry.key, edgeEnum);
                            fallible.set(entry.key, true);
                            conflicts.remove(entry.key);
                            continue;
                        }
                    }
                    if (mergeEnum(entry.key, edgeEnum))
                        changed = true;
                    if (!fallible.exists(entry.key)) {
                        fallible.set(entry.key, true);
                        changed = true;
                    }
                }
            }
        }
        for (key in fallible.keys()) {
            final pair = enumOf.get(key);
            if (pair != null) {
                state.funcErrorEnums.set(key, pair);
                state.funcErrorTypes.set(key, pair);
            }
            final set = members.get(key);
            if (set != null)
                state.funcErrorUnionMembers.set(key, set);
        }
        for (entry in entries) {
            if (!fallible.exists(entry.key))
                state.funcErrorKnown.set(entry.key, true);
            for (edge in entry.edges)
                if (!fallible.exists(edge.callee))
                    state.funcErrorKnown.set(edge.callee, true);
        }
        for (key in conflicts.keys()) {
            final sep = key.indexOf("::");
            final module = key.substr(0, sep);
            final tail = key.substr(sep + 2);
            final dot = tail.indexOf(".");
            final fieldName = tail.substr(dot + 1);
            final className = module.substr(module.lastIndexOf(".") + 1);
            final unionName = className + RustImports.toUpperCamelCase(fieldName) + "Fault";
            final set = members.get(key);
            if (set != null && !state.isSyntheticErrorType(unionName)) {
                final variants:Map<String, String> = [];
                for (item in set) {
                    final variant = StringTools.startsWith(item.name, className)
                        && StringTools.endsWith(item.name, "Fault") ? item.name.substr(className.length) : item.name + "Fault";
                    variants.set(item.module + "::" + item.name, variant);
                }
                var decls = state.syntheticErrorEnums.get(module);
                if (decls == null) {
                    decls = [];
                    state.syntheticErrorEnums.set(module, decls);
                }
                decls.push({name: unionName, members: set});
                state.syntheticErrorVariants.set(unionName, variants);
                state.funcErrorTypes.set(key, {module: module, name: unionName});
                state.funcErrorEnums.set(key, {module: module, name: unionName});
            }
        }

        // Re-run propagation once synthetic types exist so callers of a union
        // can form the next union level (union nesting is intentional). The
        // loop repeats because adopting a callee union exposes that union to
        // the callers of the adopting function in turn.
        changed = true;
        while (changed) {
            changed = false;
            for (entry in entries) {
                for (edge in entry.edges) {
                    final syntheticCallee = state.funcErrorTypes.get(edge.callee);
                    if (syntheticCallee == null
                        || !state.isSyntheticErrorType(syntheticCallee.name)
                        || edge.absorbed.indexOf(syntheticCallee.module) >= 0)
                        continue;
                    final nested = state.syntheticErrorMembers(syntheticCallee.name);
                    final current = members.get(entry.key);
                    var covered = current != null && nested != null && current.length > 0;
                    if (covered) {
                        for (item in current)
                            if (nested.indexOf(item) < 0)
                                covered = false;
                    }
                    if (covered) {
                        final resolved = state.funcErrorTypes.get(entry.key);
                        if (resolved == null || resolved.module != syntheticCallee.module || resolved.name != syntheticCallee.name) {
                            members.set(entry.key, [syntheticCallee]);
                            enumOf.set(entry.key, syntheticCallee);
                            state.funcErrorTypes.set(entry.key, syntheticCallee);
                            state.funcErrorEnums.set(entry.key, syntheticCallee);
                            conflicts.remove(entry.key);
                            changed = true;
                        }
                        fallible.set(entry.key, true);
                    } else if (mergeEnum(entry.key, syntheticCallee)) {
                        fallible.set(entry.key, true);
                        changed = true;
                    }
                }
            }
        }
        for (key in fallible.keys()) {
            final pair = enumOf.get(key);
            final current = state.funcErrorTypes.get(key);
            if (pair != null && (current == null || !state.isSyntheticErrorType(current.name)))
                state.funcErrorTypes.set(key, pair);

            // A caller that becomes fallible only through a synthetic-union
            // callee (the re-run propagation loop) has its error type resolved
            // but not its enum registry entry; the call-site unwrap decision
            // reads the enum registry, so keep the two in step.
            final resolved = state.funcErrorTypes.get(key);
            if (resolved != null && !state.funcErrorEnums.exists(key)) {
                state.funcErrorEnums.set(key, resolved);
            }
        }

        // Growth registration sweep: every declared-enum caller whose merged
        // member set extends beyond the declared variants gains wrapping
        // variants (emitted by enumDecl) so `?` conversions name real
        // constructors replacing missing From impls.
        for (key in members.keys()) {
            final pair = state.funcErrorTypes.get(key);
            if (pair == null || state.isSyntheticErrorType(pair.name))
                continue;
            final set = members.get(key);
            if (set == null)
                continue;
            for (item in set) {
                if (item.module == pair.module && item.name == pair.name)
                    continue;
                // A test-module fault stays inside the cfg(test) tree: growing
                // a business union with a crate::tests payload makes every
                // non-test build fail to resolve the variant. (TestFaultGrowth)
                if (StringTools.startsWith(RustImports.moduleToRustPath(item.module), "tests::")
                    || CompilationUnits.isTestModule(item.module))
                    continue;
                state.registerFaultConversion(RustEmissionState.identityKey(pair.module, pair.name), RustSymbols.refer({module: item.module, name: item.name}, "fault"), item.name);
            }
        }

        // A declared-enum caller whose callee resolves to a synthetic union
        // meets the whole union at its question-mark site. Register a wrapping
        // growth variant for the union itself so the call site maps the union
        // into the caller's enum with a real constructor and does not fall
        // back to a From impl whose unrelated-fault arm cannot represent the
        // payload (the panic behind rejects_shaper_clusters...).
        for (entry in entries) {
            final pair = state.funcErrorTypes.get(entry.key);
            if (pair == null || state.isSyntheticErrorType(pair.name))
                continue;
            for (edge in entry.edges) {
                final edgeEnum = state.funcErrorTypes.get(edge.callee);
                if (edgeEnum == null || !state.isSyntheticErrorType(edgeEnum.name))
                    continue;
                if (edgeEnum.module == pair.module && edgeEnum.name == pair.name)
                    continue;
                // A test-module fault stays inside the cfg(test) tree:
                // growing a business union with a crate::tests payload makes
                // every non-test build fail to resolve the variant. (TestFaultGrowth)
                if (StringTools.startsWith(RustImports.moduleToRustPath(edgeEnum.module), "tests::")
                    || CompilationUnits.isTestModule(edgeEnum.module))
                    continue;
                state.registerFaultConversion(RustEmissionState.identityKey(pair.module, pair.name), RustSymbols.refer({module: edgeEnum.module, name: edgeEnum.name}, "fault"), edgeEnum.name);
            }
        }

        for (key in conflicts.keys()) {
            state.funcEnumConflicts.set(key, true);
            final sep = key.indexOf("::");
            final module = key.substr(0, sep);
            final tail = key.substr(sep + 2);
            final dot = tail.indexOf(".");
            final fieldName = tail.substr(dot + 1);
            final className = module.substr(module.lastIndexOf(".") + 1);
            final unionName = className + RustImports.toUpperCamelCase(fieldName) + "Fault";
            final set = members.get(key);
            if (set != null && !state.isSyntheticErrorType(unionName)) {
                final declLines = ["#[derive(Debug, Clone, PartialEq)]", "pub enum " + unionName + " {"];
                final variants:Map<String, String> = [];
                for (item in set) {
                    final variant = StringTools.startsWith(item.name, className)
                        && StringTools.endsWith(item.name, "Fault") ? item.name.substr(className.length) : item.name + "Fault";
                    variants.set(item.module + "::" + item.name, variant);
                    final emitted = state.payloadEnumModules.exists(RustEmissionState.identityKey(item.module, item.name)) ? state.payloadEnumModules.get(RustEmissionState.identityKey(item.module, item.name)) : item.module;
                    declLines.push("    " + variant + "(" + RustSymbols.typePath(emitted, item.name, module) + "),");
                }
                declLines.push("}");
                var decls = state.syntheticErrorEnums.get(module);
                if (decls == null) {
                    decls = [];
                    state.syntheticErrorEnums.set(module, decls);
                }
                decls.push({name: unionName, members: set});
                state.syntheticErrorVariants.set(unionName, variants);
                state.funcErrorTypes.set(key, {module: module, name: unionName});
                state.funcErrorEnums.set(key, {module: module, name: unionName});
            }
        }

        // Fourth propagation: unions created in the conflict pass above were
        // invisible to the earlier re-run, so existing synthetic unions that
        // edge to them still carry the callee's pre-union leaves. Adopt those
        // unions and leaf errors into their already-synthetic callers,
        // guarding against cycles with transitive reachability.
        function unionReaches(from:String, target:String, visited:Array<String>):Bool {
            if (visited.indexOf(from) >= 0) return false;
            visited.push(from);
            final nested = state.syntheticErrorMembers(from);
            if (nested == null) return false;
            for (item in nested) {
                if (item.name == target) return true;
                if (state.isSyntheticErrorType(item.name) && unionReaches(item.name, target, visited))
                    return true;
            }
            return false;
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (entry in entries) {
                final callerType = state.funcErrorTypes.get(entry.key);
                if (callerType == null) continue;
                if (!state.isSyntheticErrorType(callerType.name)) {
                    // A non-synthetic caller whose callee became a union in this pass:
                    // when the callee union already covers every error the caller
                    // carries, adopt the union directly and do not leave the
                    // caller on its pre-union leaf. Nesting the union as a member
                    // would need a leaf conversion the catch lowering cannot build.
                    for (edge in entry.edges) {
                        final calleeType = state.funcErrorTypes.get(edge.callee);
                        if (calleeType == null
                            || !state.isSyntheticErrorType(calleeType.name)
                            || edge.absorbed.indexOf(calleeType.module) >= 0)
                            continue;
                        if (calleeType.name == callerType.name) continue;
                        final nested = state.syntheticErrorMembers(calleeType.name);
                        final current = members.get(entry.key);
                        var covered = current != null && nested != null && current.length > 0;
                        if (covered) {
                            for (item in current) {
                                var seen = false;
                                for (m in nested)
                                    if (m.module == item.module && m.name == item.name) {
                                        seen = true;
                                        break;
                                    }
                                if (!seen) {
                                    covered = false;
                                    break;
                                }
                            }
                        }
                        if (covered) {
                            members.set(entry.key, [calleeType]);
                            enumOf.set(entry.key, calleeType);
                            state.funcErrorTypes.set(entry.key, calleeType);
                            state.funcErrorEnums.set(entry.key, calleeType);
                            conflicts.remove(entry.key);
                            fallible.set(entry.key, true);
                            changed = true;
                            continue;
                        }
                        if (mergeEnum(entry.key, calleeType))
                            changed = true;
                        fallible.set(entry.key, true);
                    }
                    continue;
                }
                for (edge in entry.edges) {
                    final calleeType = state.funcErrorTypes.get(edge.callee);
                    if (calleeType == null
                        || edge.absorbed.indexOf(calleeType.module) >= 0)
                        continue;
                    if (calleeType.name == callerType.name) continue;
                    if (state.isSyntheticErrorType(calleeType.name)
                        && unionReaches(calleeType.name, callerType.name, [])) continue;
                    if (mergeEnum(entry.key, calleeType))
                        changed = true;
                    fallible.set(entry.key, true);
                }
            }
        }
        // Reconcile synthetic union member lists after the fourth
        // propagation: edges resolved above may have grown a union past the
        // member set it was declared with, and a union shared across several
        // callers (same resolved name, different owning classes) must carry
        // every caller's contribution. Push newly-seen members into the
        // union's permanent member list, skipping the union itself.
        for (entry in entries) {
            final resolved = state.funcErrorTypes.get(entry.key);
            if (resolved == null || !state.isSyntheticErrorType(resolved.name)) continue;
            final set = members.get(entry.key);
            if (set == null) continue;
            final nested = state.syntheticErrorMembers(resolved.name);
            if (nested == null) continue;
            for (item in set) {
                if (item.name == resolved.name) continue;
                var seen = false;
                for (m in nested)
                    if (m.module == item.module && m.name == item.name)
                        seen = true;
                if (!seen)
                    nested.push(item);
            }
        }
        // Refresh variant tables for every synthetic union whose member set
        // grew above, naming variants by the union's owning class so the
        // prefix-stripping convention stays consistent with declareUnion.
        for (module in state.syntheticErrorEnums.keys()) {
            final kcname = module.substr(module.lastIndexOf(".") + 1);
            for (decl in state.syntheticErrorEnums.get(module)) {
                final variants:Map<String, String> = [];
                for (item in decl.members) {
                    final variant = StringTools.startsWith(item.name, kcname)
                        && StringTools.endsWith(item.name, "Fault") ? item.name.substr(kcname.length) : item.name + "Fault";
                    variants.set(item.module + "::" + item.name, variant);
                }
                state.syntheticErrorVariants.set(decl.name, variants);
            }
        }
        // Union growth registration, re-run after the fourth propagation:
        // that pass writes the callee unions into funcErrorTypes, so an edge
        // read before it still sees the callee's declared error and the
        // wrapping variant for the union itself is never registered.
        for (entry in entries) {
            final pair = state.funcErrorTypes.get(entry.key);
            if (pair == null || state.isSyntheticErrorType(pair.name))
                continue;
            for (edge in entry.edges) {
                final edgeEnum = state.funcErrorTypes.get(edge.callee);
                if (edgeEnum == null || !state.isSyntheticErrorType(edgeEnum.name))
                    continue;
                if (edgeEnum.module == pair.module && edgeEnum.name == pair.name)
                    continue;
                if (StringTools.startsWith(RustImports.moduleToRustPath(edgeEnum.module), "tests::")
                    || CompilationUnits.isTestModule(edgeEnum.module))
                    continue;
                state.registerFaultConversion(RustEmissionState.identityKey(pair.module, pair.name), RustSymbols.refer({module: edgeEnum.module, name: edgeEnum.name}, "fault"), edgeEnum.name);
            }
        }

        // Deferred ThrowFaultVariantGrowth registrations (collected during the
        // walk above) now resolve their target identity: the containing
        // function's Result error enum, settled by the fixpoint loops above
        // and read through the same predicate the emitter's throwVariant
        // lookup uses, so registration and lookup can no longer disagree
        // about which enum carries the variant (t-munebyud-bxbr, TCN-109).
        for (item in pendingThrowVariants)
            registerThrownExceptionVariant(item.thrown, item.ownerClass, state.funcErrorTypes.get(item.key), item.absorbed);

        scanFallibleBlockParams(mtypes);
    }

    /**
        Detects fallible-block parameters: a `() -> Void` slot of a fallible
        function that receives a function literal whose body contains a
        discarded fallible call. Such parameters render as
        `Arc<dyn Fn() -> Result<(), E>>` and their call sites propagate with
        `?`. The scan runs after the funcErrorEnums fixpoint so callee
        fallibility is settled. A fixpoint propagates a fallible block passed
        through a wrapper: when a marked parameter is forwarded to another
        fallible function's function-typed slot, the leaf callee's slot is
        marked too.
    **/
    function scanFallibleBlockParams(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        final funcs:Array<{key:String, body:TypedExpr, paramIds:Array<Int>, localInits:Map<Int, TypedExpr>}> = [];
        for (mt in mtypes) {
            switch (mt) {
                case TClassDecl(c):
                    final cls = c.get();
                    if (cls.isExtern || !inSourceScope(cls.pos))
                        continue;
                    function collectField(field:haxe.macro.Type.ClassField, isStatic:Bool):Void {
                        final isMethod = switch (field.kind) { case FMethod(_): true; case _: false; };
                        if (!isMethod)
                            return;
                        final body = field.expr();
                        if (body == null)
                            return;
                        final key = RustEmissionState.funcKey(cls.module, field.name, isStatic);
                        // The parameter ids let a wrapper that forwards one of
                        // its own function-typed parameters into a fallible slot
                        // be recognised as taking a fallible block itself.
                        final ids = switch (body.expr) {
                            case TFunction(fn): [for (a in fn.args) a.v.id];
                            case _: [];
                        };
                        // Locals bound to a function literal are themselves
                        // fallible blocks when that literal discards a fallible
                        // call, so their initializers are kept for the check.
                        // The body is a TFunction wrapping the block; iterating
                        // the TFunction only visits the block node, never the
                        // TVar statements inside it, so the walk descends into
                        // the block's statements directly.
                        final inits:Map<Int, TypedExpr> = [];
                        function collectLocalInits(e:TypedExpr):Void {
                            switch (stripDecorations(e).expr) {
                                case TFunction(fn):
                                    collectLocalInits(fn.expr);
                                case TBlock(es):
                                    for (x in es)
                                        collectLocalInits(x);
                                case TVar(v, init) if (init != null):
                                    inits.set(v.id, init);
                                case _:
                                    haxe.macro.TypedExprTools.iter(e, collectLocalInits);
                            }
                        }
                        collectLocalInits(body);
                        funcs.push({key: key, body: body, paramIds: ids, localInits: inits});
                    }
                    for (field in cls.statics.get())
                        collectField(field, true);
                    for (field in cls.fields.get())
                        collectField(field, false);
                case _:
            }
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (f in funcs) {
                final before = state.fallibleBlockParams.get(f.key);
                final beforeLen = before == null ? 0 : before.length;
                walkFallibleBlockCallSites(f);
                final after = state.fallibleBlockParams.get(f.key);
                final afterLen = after == null ? 0 : after.length;
                if (afterLen != beforeLen)
                    changed = true;
            }
        }
        // A wrapper's region is the region of the slot it forwards into, so
        // the pass repeats until no new region is learned.
        var grew = true;
        while (grew) {
            grew = false;
            final before = Lambda.count(state.fallibleBlockRegions);
            for (f in funcs)
                recordFallibleBlockRegions(f);
            grew = Lambda.count(state.fallibleBlockRegions) != before;
        }
    }

    /**
        Records, for every marked fallible-block parameter, the error type of
        the try region that encloses the parameter's call in the callee body.
        The marker says *that* a slot is a fallible block; this says which
        error type the block must produce, which is the caught type of that
        region and not the callee's own error enum.
    **/
    function recordFallibleBlockRegions(f:{key:String, body:TypedExpr, paramIds:Array<Int>, localInits:Map<Int, TypedExpr>}):Void {
        final idx = state.fallibleBlockParams.get(f.key);
        if (idx == null)
            return;
        final fargs = switch (stripDecorations(f.body).expr) {
            case TFunction(fn): fn.args;
            case _: return;
        };
        for (i in idx) {
            if (i < 0 || i >= fargs.length)
                continue;
            final region = blockRegionErrorName(f.body, fargs[i].v.id);
            if (region != null)
                state.fallibleBlockRegions.set(f.key + "#" + i, region);
        }
    }

    /**
        Walks `body` for a call to the local `paramId` and returns the error
        type of the innermost try region around it, or null when the call sits
        outside every region.
    **/
    function blockRegionErrorName(body:TypedExpr, paramId:Int):Null<String> {
        var found:Null<String> = null;
        function walk(e:TypedExpr, region:Null<String>, forwarded:Null<String>):Void {
            if (found != null || e == null)
                return;
            switch (stripDecorations(e).expr) {
                case TCall(fn, args):
                    switch (stripDecorations(fn).expr) {
                        case TLocal(v) if (v.id == paramId):
                            // No region here means the parameter is forwarded to
                            // another slot; the block takes on that slot's region.
                            found = region != null ? region : (forwarded != null ? state.fallibleBlockRegions.get(forwarded) : null);
                        case _:
                    }
                    final callee = calleeFuncKey(fn);
                    walk(fn, region, null);
                    for (i in 0...args.length) {
                        final slot = callee != null && state.funcErrorEnums.exists(callee) ? callee + "#" + i : null;
                        // A parameter passed as an argument is the forwarding
                        // shape: the wrapper hands its block straight to another
                        // fallible slot, so the region is that slot's region.
                        switch (stripDecorations(args[i]).expr) {
                            case TLocal(v) if (v.id == paramId):
                                found = region != null ? region : (slot != null ? state.fallibleBlockRegions.get(slot) : null);
                            case _:
                        }
                        walk(args[i], region, slot);
                    }
                case TFunction(fn):
                    for (a in fn.args)
                        if (a.value != null)
                            walk(a.value, region, null);
                    walk(fn.expr, region, null);
                case TBlock(es):
                    for (x in es)
                        walk(x, region, null);
                case TIf(c, a, b):
                    walk(c, region, null);
                    walk(a, region, null);
                    if (b != null)
                        walk(b, region, null);
                case TWhile(c, b, _):
                    walk(c, region, null);
                    walk(b, region, null);
                case TFor(_, it, b):
                    walk(it, region, null);
                    walk(b, region, null);
                case TTry(b, catches):
                    final inner = catches.length > 0 ? regionErrorNameOf(catches[0]) : null;
                    walk(b, inner != null ? inner : region, null);
                    for (c in catches)
                        walk(c.expr, inner, null);
                case TReturn(x):
                    if (x != null)
                        walk(x, region, null);
                case TThrow(x):
                    walk(x, region, null);
                case TSwitch(s, cases, def):
                    walk(s, region, null);
                    for (c in cases) {
                        for (v in c.values)
                            walk(v, region, null);
                        walk(c.expr, region, null);
                    }
                    if (def != null)
                        walk(def, region, null);
                case TVar(_, x):
                    if (x != null)
                        walk(x, region, null);
                case TBinop(_, l, r):
                    walk(l, region, null);
                    walk(r, region, null);
                case TParenthesis(x):
                    walk(x, region, null);
                case TMeta(_, x):
                    walk(x, region, null);
                case _:
            }
        }
        walk(body, null, null);
        return found;
    }

    /** The type a catch clause catches; mirrors RustExpr.caughtPayloadEnum. **/
    function regionErrorNameOf(c:{v:TVar, expr:TypedExpr}):Null<String> {
        switch (Context.follow(c.v.t)) {
            case TInst(cls, _):
                final caught = cls.get();
                // The caught class's own payload first: the module-keyed
                // fallbacks below cannot tell two exception classes of one
                // module apart, and naming the other class's payload enum
                // mistypes the catch region (`?` then fails to convert).
                final payload = state.exceptionPayloadEnums.get(caught.module + "::" + caught.name);
                if (payload != null)
                    return payload.name;
                // Same shape one step further out: the message-only registry
                // is keyed by module and keeps the last registered class, so
                // reading the name back out named that class for every catch
                // in the module. Ask the caught class itself.
                if (state.messageOnlyExceptions.exists(caught.module)
                    && RustDecl.isMessageOnlyException(caught))
                    return caught.name;
                final classKey = RustEmissionState.identityKey(cls.get().module, cls.get().name);
                final enumModule = state.exceptionPayloads.get(classKey);
                if (enumModule == null)
                    return null;
                final enumName = state.exceptionPayloadNames.get(classKey);
                return state.payloadEnumNames.exists(RustEmissionState.identityKey(enumModule, enumName)) ? state.payloadEnumNames.get(RustEmissionState.identityKey(enumModule, enumName)) : enumModule.substr(enumModule.lastIndexOf(".") + 1);
            case _:
                return null;
        }
    }

    /**
        Walks one function body for calls to fallible functions whose
        function-typed argument is a fallible block (a function literal with a
        discarded fallible call, or a parameter already marked fallible).
    **/
    function walkFallibleBlockCallSites(f:{key:String, body:TypedExpr, paramIds:Array<Int>, localInits:Map<Int, TypedExpr>}):Void {
        function walk(e:TypedExpr):Void {
            switch (stripDecorations(e).expr) {
                case TCall(fn, args):
                    final callee = calleeFuncKey(fn);
                    if (callee != null && state.funcErrorEnums.exists(callee)) {
                        final paramTypes = calleeParamTypes(fn);
                        for (i in 0...args.length) {
                            if (i >= paramTypes.length)
                                continue;
                            if (!isFunType(paramTypes[i]))
                                continue;
                            final isBlk = argIsFallibleBlock(args[i], f);
                            if (isBlk) {
                                // A local bound to such a literal is passed on by
                                // name later; record it so its own declaration is
                                // rendered with the slot's Result too.
                                switch (stripDecorations(args[i]).expr) {
                                    case TLocal(v) if (f.paramIds.indexOf(v.id) < 0):
                                        state.fallibleBlockLocalSlots.set(v.id, callee + "#" + i);
                                    case _:
                                }
                                final list = state.fallibleBlockParams.get(callee);
                                if (list == null) {
                                    state.fallibleBlockParams.set(callee, [i]);
                                } else if (list.indexOf(i) < 0) {
                                    list.push(i);
                                }
                            }
                        }
                    }
                    haxe.macro.TypedExprTools.iter(e, walk);
                case _:
                    haxe.macro.TypedExprTools.iter(e, walk);
            }
        }
        walk(f.body);
    }

    /**
        The funcKey of a class-static or instance-method callee, or null when
        the callee is not a class method.
    **/
    function calleeFuncKey(fn:TypedExpr):Null<String> {
        return switch (stripDecorations(fn).expr) {
            case TField(_, FStatic(c, cf)): RustEmissionState.funcKey(c.get().module, cf.get().name, true);
            case TField(_, FInstance(c, _, cf)): RustEmissionState.funcKey(c.get().module, cf.get().name, false);
            case _: null;
        };
    }

    /** The parameter types of a class-method callee, or empty. */
    function calleeParamTypes(fn:TypedExpr):Array<Type> {
        return switch (stripDecorations(fn).expr) {
            case TField(_, FStatic(c, cf)) | TField(_, FInstance(c, _, cf)):
                switch (Context.follow(cf.get().type)) {
                    case TFun(args, _): [for (a in args) a.t];
                    case _: [];
                }
            case _: [];
        };
    }

    /**
        True when an argument is a fallible block: a function literal whose
        body contains a discarded fallible call, or a parameter of the
        enclosing function already marked fallible.
    **/
    function argIsFallibleBlock(arg:TypedExpr, f:{key:String, body:TypedExpr, paramIds:Array<Int>, localInits:Map<Int, TypedExpr>}):Bool {
        switch (stripDecorations(arg).expr) {
            case TFunction(fn):
                return literalBodyHasFallibleCall(fn.expr);
            case TLocal(v):
                // A parameter already marked fallible for this function is
                // forwarded verbatim; the slot it reaches is a fallible block.
                final marked = state.fallibleBlockParams.get(f.key);
                final at = f.paramIds.indexOf(v.id);
                if (marked != null && at >= 0 && marked.indexOf(at) >= 0)
                    return true;
                // A local bound to a literal that discards a fallible call is
                // the same block, passed on by name.
                final bound = f.localInits.get(v.id);
                if (bound == null)
                    return false;
                return switch (stripDecorations(bound).expr) {
                    case TFunction(fn): literalBodyHasFallibleCall(fn.expr);
                    case _: false;
                };
            case _:
                return false;
        }
    }

    function literalBodyHasFallibleCall(body:TypedExpr):Bool {
        var found = false;
        function walk(e:TypedExpr):Void {
            if (found)
                return;
            switch (stripDecorations(e).expr) {
                case TCall(fn, _):
                    final callee = calleeFuncKey(fn);
                    if (callee != null && state.funcErrorEnums.exists(callee)) {
                        found = true;
                        return;
                    }
                    haxe.macro.TypedExprTools.iter(e, walk);
                case TNew(c, _, _):
                    // `() -> new Foo(..)` discards a fallible constructor: the
                    // typed form is TNew, which the TCall arm never sees.
                    final ctor = RustEmissionState.funcKey(c.get().module, "new", false);
                    if (state.funcErrorEnums.exists(ctor)) {
                        found = true;
                        return;
                    }
                    haxe.macro.TypedExprTools.iter(e, walk);
                case _:
                    haxe.macro.TypedExprTools.iter(e, walk);
            }
        }
        walk(body);
        return found;
    }

    function isFunType(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TFun(_, _): true;
            case _: false;
        };
    }

    /**
        stdlib/08: add, addChar, and toString on std.StringBuf carry the
        unpaired-surrogate check, so a call makes its owner fallible in
        std.UStringFault like a std.UString construction check.
    **/
    function isStringBufFaultOp(module:String, calleeName:String):Bool {
        if (module != "std.StringBuf" && module != "StringBuf") {
            return false;
        }
        return calleeName == "add" || calleeName == "addChar" || calleeName == "toString";
    }

    function stripDecorations(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): stripDecorations(inner);
            case _: e;
        }
    }

    /**
        Recognizes writeU32(x.length): the Rust lowering narrows the count
        through u32::try_from(x)?, so the call makes its owner fallible
        regardless of the Haxe signature.
    **/
    function isLengthConversion(calleeName:String, args:Array<TypedExpr>):Bool {
        if (calleeName != "writeU32" || args.length != 1) {
            return false;
        }
        return switch (stripDecorations(args[0]).expr) {
            case TField(_, fa):
                switch (fa) {
                    case FInstance(_, _, cf) | FStatic(_, cf) | FAnon(cf) | FClosure(_, cf): cf.get().name == "length";
                    case FEnum(_, ef): ef.name == "length";
                    case FDynamic(n): n == "length";
                }
            case _: false;
        }
    }

    /**
        Returns the payload enum module a catch clause handles: the caught
        variable's class maps through exceptionPayloads (keyed by class
        identity), and a class without a payload enum has no absorbable
        domain.
    **/
    function caughtPayloadEnumModuleOf(v:haxe.macro.Type.TVar):Null<String> {
        return switch (v.t) {
            case TInst(c, _):
                // The class's own recorded payload first: the identity-keyed
                // fallback cannot be read without the class's identity, and
                // the former module-keyed fallback could not distinguish two
                // exception classes sharing one Haxe module.
                final caught = c.get();
                final recorded = state.exceptionPayloadEnums.get(caught.module + "::" + caught.name);
                if (recorded != null)
                    return recorded.module;
                return state.exceptionPayloads.exists(RustEmissionState.identityKey(caught.module, caught.name)) ? state.exceptionPayloads.get(RustEmissionState.identityKey(caught.module, caught.name)) : null;
            case _: null;
        }
    }

    function thrownPayloadEnum(thrown:TypedExpr):Null<{module:String, name:String}> {
        return switch (thrown.expr) {
            case TNew(c, _, args) if (args.length > 0):
                // The registry is keyed by module, so it answers whether a
                // module hosts a message-only exception. This site needs
                // whether the thrown class is one. Ask the class itself, the
                // same way RustDecl.collectThrownPayloadEnums does, so the
                // signature scan and the emitter agree on the thrown type.
                if (state.messageOnlyExceptions.exists(c.get().module)
                    && RustDecl.isMessageOnlyException(c.get()))
                    {module: c.get().module, name: c.get().name}
                else if (state.exceptionPayloads.exists(RustEmissionState.identityKey(c.get().module, c.get().name))) switch (stripDecorations(args[0]).expr) {
                    case TField(_, FEnum(en, _)): {module: en.get().module, name: en.get().name};
                    case TCall(fn, _): switch (stripDecorations(fn).expr) {
                        case TField(_, FEnum(en, _)): {module: en.get().module, name: en.get().name};
                        case _: null;
                    }
                    case _:
                        final argType = switch (haxe.macro.Context.follow(args[0].t)) {
                            case TAbstract(a, [inner]) if (a.get().name == "Null"): haxe.macro.Context.follow(inner);
                            case other: other;
                        };
                        switch (argType) {
                            case TEnum(en, _): {module: en.get().module, name: en.get().name};
                            case _: null;
                        }
                } else null;
            case _: null;
        }
    }

    /**
        A rethrow of a caught exception value (`throw new Ex(e.fault)` whose
        constructor argument is not a payload-enum constructor) renders as
        `Ex::new(...)` wrapped in a growth variant. Register that wrapping
        variant (and the exception-class reference the payload names) so the
        emitted enum carries the constructor the throw references. A
        constructor-shaped argument lowers to the payload directly and needs
        no variant; a function inside a cfg(test) module stays inside the
        cfg(test) tree, so its rethrow must not grow the production enum. The
        test check reads the module the *throw* sits in (the throw's own
        class) and the module of the exception class stays out of it.
        (ThrowFaultVariantGrowth)

        `fnError` is the containing function's Result error enum as settled
        by the funcErrorTypes fixpoint; the growth target is
        RustEmissionState.throwGrowthKey(fnError, cls.name): the same
        identity the emitter's throwVariant lookup queries. Before this
        predicate the target was the class's payload enum, an identity the
        lookup never consults when the two differ, so the registered variant
        was silently never found and the emitter fell back to an undeclared
        constructor (t-munebyud-bxbr, TCN-109).

        Guards, in order, against the registered regressions:
        1. only functions the emitter keeps reach this point (the field and
           class gates at the scan call site);
        2. the payload enum is taken from the thrown class's own constructor,
           so two exception classes sharing one module keep separate growth
           entries;
        3. the derived enum must match the payload name recorded for its
           identity, so a class without a matching payload pair never
           registers;
        4. a declared variant of the same name is never shadowed by a growth
           variant, which would collide at E0428: checked against the enum
           the variant will actually be attached to.
    **/
    function registerThrownExceptionVariant(thrown:TypedExpr, ownerClass:ClassType, fnError:Null<{module:String, name:String}>, absorbed:Array<String>):Void {
        switch (thrown.expr) {
            case TNew(c, _, args) if (args.length == 1):
                final cls = c.get();
                if (!RustDecl.isExceptionSubclass(cls))
                    return;
                final payloadEnum = classPayloadEnum(cls);
                if (payloadEnum == null)
                    return;
                // The payload enum this class actually carries must be the
                // one recorded for this class; otherwise no payload pair was
                // recorded for it and the growth variant would attach to an
                // unrelated enum. Reading the class-keyed map keeps the gate
                // satisfiable when two exception classes share one module,
                // and it stays consistent with the identity-keyed tables,
                // which are written from the same pair at the set site.
                final recorded = state.exceptionPayloadEnums.get(cls.module + "::" + cls.name);
                if (recorded == null || recorded.module != payloadEnum.module || recorded.name != payloadEnum.name)
                    return;
                final enumName = recorded.name;
                if (state.isSyntheticErrorType(enumName))
                    return;
                // A throw inside a cfg(test) module references the variant
                // only from cfg(test) code; growing the production enum for
                // it leaked the variant into non-test output. The check
                // reads the @:test members of the throw's own class (the
                // same criterion the emitter applies when it marks
                // state.testModules), because preScan runs onAfterTyping,
                // before classDecl has populated that map.
                if (classHasTestMethods(ownerClass))
                    return;
                // A payload-constructor argument lowers to the payload
                // directly; only a rethrow of a value needs the variant.
                final isPayloadCtor = switch (stripDecorations(args[0]).expr) {
                    case TField(_, FEnum(_, _)): true;
                    case TCall(fn, _): switch (stripDecorations(fn).expr) {
                        case TField(_, FEnum(_, _)): true;
                        case _: false;
                    }
                    case _: false;
                };
                if (isPayloadCtor)
                    return;
                // The class reference is needed whether or not a growth
                // variant is: the raw lowering is `Ex::new(...)` and the
                // emitted struct must exist either way.
                state.exceptionClassRefs.set(cls.module + "::" + cls.name, true);
                final variant = cls.name + "Fault";
                // The growth target follows the lookup's own identity. A
                // throw absorbed into a region catching this class's payload
                // domain looks its variant up under that region's catch
                // domain: the payload enum itself (RustExpr retargets
                // errorTypeName to the caught domain for the region body), so
                // the target is the payload enum name. An unabsorbed throw
                // looks it up under the containing function's Result error
                // enum, resolved through RustEmissionState.throwGrowthKey:
                // the same predicate shape the emitter applies. When the
                // predicate returns null the emitter never consults the
                // growth table for this throw, so no variant is registered;
                // the pre-predicate behaviour registered on the payload enum
                // regardless, a registration no lookup could ever reach when
                // the function's Result error enum differed
                // (t-munebyud-bxbr).
                final growthKey = absorbed.indexOf(payloadEnum.module) >= 0
                    ? RustEmissionState.identityKey(payloadEnum.module, enumName)
                    : RustEmissionState.throwGrowthKey(fnError, cls.name);
                // A declared variant with the growth name already exists on
                // the target enum: registering would define the same
                // constructor twice (E0428). Compared by the name the
                // declaration actually emits (toUpperCamelCase), matching
                // the constructor rendering.
                final targetName = growthKey != null && fnError != null && growthKey != RustEmissionState.identityKey(payloadEnum.module, enumName) ? fnError.name : enumName;
                final targetModule = growthKey != null && fnError != null && growthKey != RustEmissionState.identityKey(payloadEnum.module, enumName) ? fnError.module : payloadEnum.module;
                if (enumDeclaresVariant(targetModule, targetName, variant))
                    return;
                if (growthKey == null)
                    return;
                state.registerFaultConversion(growthKey, RustSymbols.refer({module: cls.module, name: cls.name}, "fault"), variant);
            case _:
        }
    }

    /**
        Whether the class carries @:test members: the emitter's criterion for
        marking a module a cfg(test) module (Compiler.classDecl), evaluated
        here directly because preScan precedes that marking.
    **/
    function classHasTestMethods(cls:ClassType):Bool {
        for (f in cls.statics.get())
            if (f.meta.has(":test"))
                return true;
        for (f in cls.fields.get())
            if (f.meta.has(":test"))
                return true;
        return false;
    }

    /**
        The payload enum carried by the exception class's own constructor,
        or null when the constructor takes no enum argument. Read straight
        from the class, so it never crosses exception classes that share
        one module.
    **/
    function classPayloadEnum(cls:ClassType):Null<{module:String, name:String}> {
        final ctor = cls.constructor != null ? cls.constructor.get() : null;
        if (ctor == null)
            return null;
        var found:Null<{module:String, name:String}> = null;
        switch (Context.follow(ctor.type)) {
            case TFun(args, _):
                for (a in args) {
                    switch (Context.follow(a.t)) {
                        case TEnum(e, _):
                            found = {module: e.get().module, name: e.get().name};
                        case _:
                    }
                }
            case _:
        }
        return found;
    }

    /**
        Whether the enum declared in `enumModule` already emits this variant.
        Constructors render through RustImports.toUpperCamelCase
        (RustDecl.hx enum emission), so the comparison uses that emitted
        name: a construct declared as
        `c_exception_fault` emits `CExceptionFault` and must suppress a
        growth variant of the same emitted name, which the former raw-name
        comparison missed and then collided at E0428 (t-munebyud-bxbr).
        The single definition of the collision check: the emission side
        (RustExpr.throwVariant) calls this same predicate for its throw
        fallback, so registration suppression and throw lowering answer
        the question identically (TCN-162).
    **/
    public static function enumDeclaresVariant(enumModule:String, enumName:String, variantName:String):Bool {
        for (mt in Context.getModule(enumModule)) {
            switch (mt) {
                case TEnum(en, _):
                    if (en.get().name != enumName)
                        continue;
                    for (name in en.get().constructs.keys())
                        if (RustImports.toUpperCamelCase(name) == variantName)
                            return true;
                case _:
            }
        }
        return false;
    }

    /**
        Scan-side mirror of the emitter's inline-only class filter
        (PolicyQueries.isInlineOnly over the collected field lists): a class
        whose every function is an inline method (or that has no functions)
        drops whole, so nothing inside it renders. Constructor fields count
        as ordinary functions here, erring toward registering (an unused
        registration is harmless; a missing one breaks live rethrows).
    **/
    function scanClassInlineOnly(cls:ClassType):Bool {
        var funcs = 0;
        var allInline = true;
        for (f in cls.statics.get()) {
            switch (f.kind) {
                case FMethod(MethInline) | FMethod(MethMacro):
                    funcs++;
                case FVar(_, _):
                case _:
                    funcs++;
                    allInline = false;
            }
        }
        for (f in cls.fields.get()) {
            switch (f.kind) {
                case FMethod(MethInline) | FMethod(MethMacro):
                    funcs++;
                case FVar(_, _):
                case _:
                    funcs++;
                    allInline = false;
            }
        }
        if (cls.constructor != null) {
            funcs++;
            allInline = false;
        }
        return funcs == 0 || allInline;
    }

    function contextFor(module:String):RustDecl {
        current = contexts.exists(module) ? contexts.get(module) : null;
        if (current == null) {
            current = new RustDecl(module, state);
            contexts.set(module, current);
            parts.set(module, []);
        }
        return current;
    }

    function inSourceScope(pos:haxe.macro.Expr.Position):Bool {
        return PolicyQueries.inSourceScope(pos);
    }

    function isSyntheticImpl(name:String):Bool {
        return PolicyQueries.isSyntheticImpl(name);
    }

    function isInlineOnly(classType:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Bool {
        return PolicyQueries.isInlineOnly(classType, varFields, funcFields);
    }

    function registerPackagePath(pack:String, children:Map<String, Array<String>>):Void {
        final parts = pack == "" ? [] : pack.split(".");
        var parent = "";
        for (part in parts) {
            final existing = children.get(parent);
            if (existing == null) {
                children.set(parent, [part]);
            } else if (existing.indexOf(part) < 0) {
                existing.push(part);
            }
            parent = parent == "" ? part : parent + "." + part;
        }
    }

    function packageOf(module:String):String {
        final parts = module.split(".");
        return parts.length > 1 ? parts.slice(0, -1).join(".") : "";
    }

    function moduleLeafName(module:String):String {
        final parts = module.split(".");
        return RustImports.toSnakeCase(parts[parts.length - 1]);
    }

    function modulePath(module:String):String {
        final parts = module.split(".").map(RustImports.toSnakeCase);
        return parts.join("/") + ".rs";
    }

    /** Writes the emit-origin sidecar for a saved module when the define is active.
        originalContent is the pre-wrap text, wrappedContent after wrapGeneratedSource,
        and foldMap maps each wrapped line back to its original line index.
        Non-fold targets pass originalContent == wrappedContent and identity foldMap. */
    function writeOriginSidecar(savePath:String, originalContent:String, wrappedContent:String, foldMap:Array<Int>):Void {
        if (!Context.defined("rust_emit_origins"))
            return;
        // The Rust target renders module paths in snake_case (int_division_ops.rs),
        // but the Haxe source file is CamelCase (IntDivisionOps.hx). finalizeFileWithFold
        // derives the expected source suffix from the output path, so construct a
        // CamelCase source-matching path from the snake_case savePath.
        final lastSlash = savePath.lastIndexOf("/");
        final dirPath = lastSlash >= 0 ? savePath.substr(0, lastSlash + 1) : "";
        final fileName = lastSlash >= 0 ? savePath.substr(lastSlash + 1) : savePath;
        final dotPos = fileName.lastIndexOf(".");
        final baseName = dotPos >= 0 ? fileName.substr(0, dotPos) : fileName;
        final ext = dotPos >= 0 ? fileName.substr(dotPos) : "";
        final sourceMatchPath = dirPath + RustImports.toUpperCamelCase(baseName) + ext;
        final map = EmitSink.finalizeFileWithFold(sourceMatchPath, originalContent, wrappedContent, foldMap);
        if (map == null)
            return;
        final json = map.write();
        output.saveFile(savePath + ".emit-origin.json", json);
        PackageArtifacts.record(savePath + ".emit-origin.json", json);
    }
}
#end

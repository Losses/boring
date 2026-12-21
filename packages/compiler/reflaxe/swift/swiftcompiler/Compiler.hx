package swiftcompiler;

#if (macro || reflaxe_runtime)
import AssetModules;
import haxe.macro.Context;
import haxe.macro.Type;
import CompilationUnits;
import PolicyQueries;
import TestApplicability;
import TestClassFlush;
import reflaxe.BaseCompiler.BaseCompilerFileOutputType;
import reflaxe.PluginCompiler;
import reflaxe.ReflectCompiler;
import reflaxe.data.ClassFuncData;
import reflaxe.data.ClassVarData;
import reflaxe.data.EnumOptionData;
import EmitSink;

/**
    reflaxe plugin producing the Swift target of the translatable subset
    (docs/specs/features/07-numeric-tower.md).

    Output layout is one Swift file per Haxe module at the module's own
    path, all inside one Swift module, plus `Runtime.swift` (the
    hand-written prelude with the resident modules appended after it)
    when runtime symbols are referenced, `Test.swift` for the test host,
    and the generated test tree under `-D swift-test-output`. Everything
    flows through the framework's output manager so `-D
    swift-output=<dir>` controls placement.
**/
class Compiler extends PluginCompiler<Compiler> {
    /** Module name to declaration parts, in arrival order. */
    final parts:Map<String, Array<String>> = [];

    /** Module name to emission context. */
    final contexts:Map<String, SwiftDecl> = [];

    /** Modules that contain @:test functions and emit to the test tree. */
    final testModules:Map<String, Bool> = [];

    /** One entry per @:test function, in emission order. */
    final testEntries:Array<{
        id:String,
        runnerName:String,
        call:String,
        notApplicable:Bool
    }> = [];

    var current:Null<SwiftDecl> = null;

    /**
        Synthetic abstract-implementation classes whose statics a generated
        reference names (`Name_Impl_.field`). A sub-type abstract's non-inline
        statics lower to its `_Impl_`, so `compileClassImpl` must emit the
        referenced `_Impl_` even though ordinary synthetic impls never reach
        the output (features/49).
    **/
    public static final referencedImplModules:Map<String, Bool> = [];

    public static function use() {
        if (Context.defined("swift_emit_origins"))
            EmitSink.activate();
        final compiler = new Compiler();
        haxe.macro.Context.onAfterTyping(ValueTypeSupport.validateModules);
        // The throw set settles before the first declaration renders:
        // Swift signatures carry `throws`, so emission needs every
        // function's fallibility up front.
        haxe.macro.Context.onAfterTyping(compiler.preScan);
        // The stdlib/08 string-buffer fault checks synthesize references to
        // std.UStringException even when the consumer source scope omits
        // samples/. Force the support module through typing so its
        // declarations are available to the emitter; `keep` cannot help
        // because it only protects an already-typed module from DCE.
        Context.getType("std.UStringException");
        // The std.Fs host helpers raise std.FsException carrying an
        // std.FsError variant (stdlib/17) even when the consumer source
        // scope omits samples/. Force both through typing so their
        // declarations are available to the emitter.
        Context.getType("std.FsException");
        Context.getType("std.FsError");
        // runtime.StringTools backs the StringTools statics that have no
        // inline lowering (lpad, rpad, ltrim, rtrim, replace, ...). The
        // target rewrites those static calls into the runtime module, which
        // Haxe never types from a business reference, so force it here like
        // the Kotlin target forces runtime.TestCore. A build without a
        // runtime-import define has no way to reference the runtime package.
        //
        // Force the WHOLE resident set: a consumer build whose entry list omits the
        // `runtime.*` roots still reaches these through the std extern
        // interface, and `keep` cannot substitute because it only protects an
        // already-typed module from DCE. Forcing only StringTools left
        // `runtime.UString` / `runtime.Graphemes` / `runtime.SortedTable`
        // absent, so such a consumer emitted references to files that were
        // never typed (tests/haxe/resident-consumer-closure, variant a).
        if (RuntimeConfig.importName() != null) {
            for (resident in RuntimeResidents.MODULES)
                if (Context.getType(resident) == null)
                    throw 'swift resident module not typed: ' + resident;
            for (resident in RuntimeResidents.TEST_MODULES)
                if (Context.getType(resident) == null)
                    throw 'swift resident module not typed: ' + resident;
        }
        ReflectCompiler.AddCompiler(compiler, {
            fileOutputType: BaseCompilerFileOutputType.Manual,
            fileOutputExtension: ".swift",
            outputDirDefineName: "swift-output",
            unwrapTypedefs: false,
            normalizeEIE: false,
            preventRepeatVars: false,
            ignoreExterns: true,
        });
    }

    public function new() {
        super();
    }

    function preScan(mtypes:Array<ModuleType>):Void {
        SwiftInterop.validate(mtypes);
        SwiftFallibility.collect(mtypes);
        CompilationUnits.registerFromModuleTypes(mtypes, false);
        SwiftInoutParams.collect(mtypes);
        AccessGrants.collect(mtypes);
        // Index every in-scope record typedef by shape so anonymous
        // object literals resolve their nominal struct (the typer keeps
        // a literal's own type anonymous even after unification).
        for (mt in mtypes) {
            switch (mt) {
                case TTypeDecl(def):
                    final d = def.get();
                    if (!inSourceScope(d.pos)) {
                        continue;
                    }
                    switch (d.type) {
                        case TAnonymous(_): SwiftDecl.registerStructTypedef(def);
                        case _:
                    }
                case _:
            }
        }
    }

    // ------------------------------------------------------------------
    // Declarations
    // ------------------------------------------------------------------

    public function compileClassImpl(classType:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Null<String> {
        AssetModules.registerClass(classType);
        // C interop support types are pure declarations for Haxe's typer: the
        // Swift representation is the native array/pointer spelling, and the
        // call sites carry their own lowering.
        if (SwiftInterop.isSupportClass(classType)) {
            return null;
        }
        if (classType.module == "std.Result" && classType.name == "ResultTools") {
            return null;
        }
        // Resident runtime modules sit under src/runtime, outside the
        // sample source roots, but compile through this same pipeline.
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
            return result;
        }
        if (classType.isExtern
            || (!isResident && !SwiftImports.isGuaranteedStdModule(classType.module) && !inSourceScope(classType.pos))) {
            return null;
        }
        SealedVariantHelper.validateClass(classType);
        if (isSyntheticImpl(classType.name)) {
            // A synthetic abstract-implementation class emits only when a
            // generated reference names its statics (`Name_Impl_.field`): a
            // sub-type abstract whose non-inline static another module calls
            // needs the `_Impl_` to resolve (features/49). Unreferenced
            // synthetic impls (including fully-inline integrated abstracts)
            // stay dropped.
            if (!Compiler.referencedImplModules.exists(classType.module)) {
                return null;
            }
        } else if (!classType.isInterface && isInlineOnly(classType, varFields, funcFields)) {
            return null;
        }
        StaticFunctionMarkers.validateAll(funcFields);

        var hasTestFuncs = false;
        for (f in funcFields) {
            if (f.field.meta.has(":test")) {
                hasTestFuncs = true;
                break;
            }
        }

        if (hasTestFuncs) {
            final testOutput = Context.definedValue("swift-test-output");
            if (testOutput == null) {
                Context.error("swift-test-output define is required to emit tests", classType.pos);
            }
            final testRunner = Context.definedValue("swift-test-runner");
            if (testRunner != "native") {
                Context.error("swift-test-runner define must be native for the Swift target", classType.pos);
            }

            // Validate test functions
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

            testModules.set(classType.module, true);
            final decl = contextFor(classType.module);
            // Test classes lower here; classDecl never runs for them, so their
            // declaration-scoped platform imports are collected here.
            decl.collectInteropImports(classType);
            final body:Array<String> = [];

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

                TestApplicability.validate(f.field);
                final notApplicable = TestApplicability.isExcluded(f.field, "swift");
                if (!notApplicable) {
                    if (body.length > 0) {
                        body.push("");
                    }
                    for (l in decl.testFuncDecl(classType, f)) {
                        body.push(l);
                    }
                }
                // An excluded test emits no body; the runner writes its
                // not-applicable record directly (feature spec 19).
                testEntries.push({
                    id: id,
                    runnerName: runnerNameOf(id, f),
                    call: classType.name + "." + f.field.name,
                    notApplicable: notApplicable
                });
            }
            // The test namespace mirrors the statics-only business
            // lowering: a case-less enum carrying the throwing functions.
            final lines = ["enum " + classType.name + " {"].concat(body).concat(["}"]);
            final result = lines.join("\n");
            parts.get(classType.module).push(result);
            return result;
        }

        final decl = contextFor(classType.module);
        final result = decl.classDecl(classType, varFields, funcFields);
        if (result != null && result.length > 0) {
            parts.get(classType.module).push(result);
        }
        return result;
    }

    public function compileEnumImpl(enumType:EnumType, options:Array<EnumOptionData>):Null<String> {
        if (SwiftType.isStdResultEnum(enumType)) {
            return null;
        }
        final isResident = RuntimeResidents.isResident(enumType.module);
        if (!isResident && !SwiftImports.isGuaranteedStdModule(enumType.module) && !inSourceScope(enumType.pos)) {
            return null;
        }
        SealedVariantHelper.validateEnum(enumType);
        final decl = contextFor(enumType.module);
        final result = decl.enumDecl(enumType, options);
        if (result != null && result.length > 0) {
            parts.get(enumType.module).push(result);
        }
        return result;
    }

    public override function compileTypedef(def:DefType):Null<String> {
        final isResident = RuntimeResidents.isResident(def.module);
        if (isResident) {
            // Resident typedefs are the sorted-table comparator aliases;
            // their references expand inline at every use
            // (SwiftType.ofSubstituted), so no declaration renders.
            return null;
        }
        if (!SwiftImports.isGuaranteedStdModule(def.module) && !inSourceScope(def.pos)) {
            return null;
        }
        SealedVariantHelper.validateTypedef(def);
        switch (def.type) {
            case TAnonymous(_):
            case _:
                return null;
        }
        final decl = contextFor(def.module);
        final result = decl.typedefDecl(def);
        if (result != null && result.length > 0) {
            parts.get(def.module).push(result);
        }
        return result;
    }

    /**
        Entry point for expressions the framework itself needs lowered
        (field initializers and the like). Everything flows through the
        same typed-AST translator as class bodies.
    **/
    public function compileExpressionImpl(e:TypedExpr, topLevel:Bool):Null<String> {
        final decl = current != null ? current : new SwiftDecl("eval");
        return topLevel ? decl.topLevelStatements(e) : decl.rawExpression(e);
    }

    // ------------------------------------------------------------------
    // Output
    // ------------------------------------------------------------------

    public override function generateFilesManually() {
        // Flush externalized asset files into the SPM resources layout
        // (Bundle.main resource root), so the Bundle read resolves the bare name.
        for (asset in AssetModules.pendingAssets()) {
            PackageArtifacts.saveTreeFile(output, "Resources/" + asset.file, asset.content);
        }
        final modules = [];
        for (module in parts.keys())
            modules.push(module);
        modules.sort(Reflect.compare);
        CompilationUnits.dumpIfRequested(modules);

        final swiftOutput = Context.definedValue("swift-output");
        final testOutput = Context.definedValue("swift-test-output");

        for (module in modules) {
            if (PackageDependencies.provides(module)) {
                // Provided by a dependency module; the dependant imports it
                // no copy is written.
                continue;
            }
            if (RuntimeResidents.isResident(module)) {
                // Resident modules append into Runtime.swift below,
                // not into the business tree.
                continue;
            }
            final body = parts.get(module).join("\n\n");
            final content = fileContent(module, body);
            if (CompilationUnits.isTestModule(module)) {
                final testFileRel = OutputPaths.relativeFromTo(swiftOutput, testOutput) + "/" + modulePath(module);
                PackageArtifacts.saveTreeFile(output, testFileRel, content);
                writeOriginSidecar(testFileRel, content);
            } else {
                PackageArtifacts.saveTreeFile(output, modulePath(module), content);
                writeOriginSidecar(modulePath(module), content);
            }
        }

        final emitDir = RuntimeConfig.emitDir();
        if (emitDir != null && anyRuntimeUsed()) {
            // Resident modules compile through the normal pipeline and
            // append after the runtime source, so Runtime.swift stays one
            // self-contained file.
            final residentParts:Array<String> = [];
            for (resident in RuntimeResidents.MODULES) {
                final moduleParts = parts.get(resident);
                if (moduleParts != null && moduleParts.length > 0) {
                    residentParts.push(moduleParts.join("\n\n"));
                }
            }
            // The UStringRT resident supplies the UString members itself;
            // a compilation that never includes it receives the prelude instead.
            final ustringResident = parts.get("runtime.UString");
            final ustringPrelude = ustringResident == null
                || ustringResident.length == 0 ? "\n" + StringTools.trim(SwiftRuntime.USTRING_PRELUDE) + "\n" : "";
            PackageArtifacts.saveTreeFile(output, RuntimeConfig.emitPath(emitDir, "Runtime.swift"),
                StringTools.trim(SwiftRuntime.SOURCE)
                + "\n\n"
                + StringTools.trim(SwiftRuntime.ARRAY_SOURCE)
                + ustringPrelude
                + "\n"
                + residentParts.join("\n\n")
                + "\n");
            if (anyRuntimeTestUsed()) {
                // The test host holds the failure type, the runner state,
                // and the stdout edge; TestCore compiles through the
                // normal pipeline and appends here.
                final testResidentParts:Array<String> = [];
                for (resident in RuntimeResidents.TEST_MODULES) {
                    final moduleParts = parts.get(resident);
                    if (moduleParts != null && moduleParts.length > 0) {
                        testResidentParts.push(moduleParts.join("\n\n"));
                    }
                }
                PackageArtifacts.saveTreeFile(output, RuntimeConfig.emitPath(emitDir, "Test.swift"),
                    StringTools.trim(SwiftRuntime.TEST_HOST_SOURCE)
                    + "\n"
                    + testResidentParts.join("\n\n")
                    + "\n");
            }
        }

        if (testEntries.length > 0) {
            final testRoot = OutputPaths.relativeFromTo(swiftOutput, testOutput);
            PackageArtifacts.saveTreeFile(output, testRoot + "/TestMain.swift", testImportPrefix() + SwiftTestHelper.testMainSource(testEntries));
            if (SwiftTestTypes.registered.length > 0) {
                PackageArtifacts.saveTreeFile(output, testRoot + "/TestHelper.swift", testImportPrefix() + SwiftTestHelper.testHelperSource());
            }
        }

        if (PackageShell.enabled()) {
            PackageArtifacts.saveTreeFile(output, "Package.swift", packageManifest());
        }
        if (PackageArtifacts.enabled()) {
            PackageArtifacts.requireShell();
            PackageArtifacts.emitZip(swiftOutput);
        }
    }

    /** The import header of the generated test-tree entry files. */
    function testImportPrefix():String {
        final testImport = Context.definedValue("swift-test-import");
        return testImport == null ? "" : "import " + testImport + "\n\n";
    }

    /**
        The package manifest of the generated tree (feature spec 24). One
        target covers the output directory; the sources list names the
        emitted top-level entries (resident modules live inside
        Runtime.swift, test modules in the test tree, so both are absent)
        and tracks the tree by construction.
    **/
    function packageManifest():String {
        final entries:Map<String, Bool> = [];
        for (module in parts.keys()) {
            if (RuntimeResidents.isResident(module) || CompilationUnits.isTestModule(module)) {
                continue;
            }
            entries.set(module.split(".")[0], true);
        }
        final emitDir = RuntimeConfig.emitDir();
        if (emitDir != null && anyRuntimeUsed()) {
            entries.set(RuntimeConfig.emitPath(emitDir, "Runtime.swift").split("/")[0], true);
        }
        final names = [for (name in entries.keys()) name];
        names.sort(Reflect.compare);
        final dependencies = PackageShell.dependencies();
        final lines = [
            "// swift-tools-version:5.9",
            "// Generated by the reflaxe Swift target. Do not edit.",
            "import PackageDescription",
            "",
            "let package = Package(",
            '    name: "${PackageShell.name()}",'
        ];
        if (dependencies.length > 0) {
            lines.push("    dependencies: [");
            for (dependency in dependencies) {
                if (PackageShell.dependencyMode() == "path") {
                    final path = dependency.swiftPath == "" ? dependency.path : dependency.swiftPath;
                    lines.push('        .package(path: "${path}"),');
                } else {
                    if (dependency.swiftUrl == "") {
                        Context.error("swift dependency " + dependency.name + " needs swiftUrl in its package block", Context.currentPos());
                    }
                    lines.push('        .package(url: "${dependency.swiftUrl}", from: "${dependency.version}"),');
                }
            }
            lines.push("    ],");
        }
        lines.push("    targets: [");
        lines.push("        .target(");
        lines.push('            name: "${PackageShell.name()}",');
        if (dependencies.length > 0) {
            lines.push("            dependencies: [");
            for (dependency in dependencies) {
                final targetName = StringTools.replace(dependency.name, "-", "_");
                final identity = swiftPackageIdentity(dependency);
                lines.push('                .product(name: "${targetName}", package: "${identity}"),');
            }
            lines.push("            ],");
        }
        lines.push('            path: ".",');
        lines.push("            sources: [");
        for (name in names) {
            lines.push('                "${name}",');
        }
        lines.push("            ],");
        lines.push('            resources: [.process("Resources")]');
        lines.push("        )");
        lines.push("    ]");
        lines.push(")");
        return lines.join("\n") + "\n";
    }

    static function swiftPackageIdentity(dependency:PackageShell.PackageDependency):String {
        final source = PackageShell.dependencyMode() == "path"
            ? (dependency.swiftPath == "" ? dependency.path : dependency.swiftPath)
            : dependency.swiftUrl;
        final trimmed = StringTools.endsWith(source, ".git") ? source.substr(0, source.length - 4) : source;
        final segments = trimmed.split("/");
        return segments[segments.length - 1];
    }
    /**
        One generated file: the import header, the generated-file note,
        the stdlib/17 host-edge helpers the module references, and the
        module body. The host modules import behind canImport guards so
        the file compiles on every Swift platform; SystemPackage enters
        only when a std.Fs helper of the module needs it (spec stdlib/17,
        build-chain migration rule 3).
    **/
    function fileContent(module:String, body:String):String {
        final decl:SwiftDecl = cast contexts.get(module);
        final header:Array<String> = [];
        // The SwiftPM test tree is its own executable target beside the
        // generated-code target (stdlib/17 build-chain migration); every
        // test file imports that module under the name a compile-time
        // define states.
        final testImport = Context.definedValue("swift-test-import");
        if (CompilationUnits.isTestModule(module) && testImport != null) {
            header.push("import " + testImport);
        }
        for (dependency in PackageDependencies.modules()) {
            header.push("import " + dependency);
        }
        // Declaration-scoped framework imports (C interop). The target emits
        // one Swift module, so an ordinary cross-module reference needs no
        // header line; a platform framework does, and only the file whose
        // declarations asked for it carries the line.
        for (name in decl.importedModuleNames()) {
            header.push("import " + name);
        }
        if (decl.usesFoundation()) {
            header.push("import Foundation");
        }
        final hostKeys = decl.hostEdgeKeys();
        var needsFoundationEssentials = false;
        var needsSystemPackage = false;
        for (key in hostKeys) {
            if (SwiftHostEdges.needsFoundationEssentials(key)) {
                needsFoundationEssentials = true;
            }
            if (SwiftHostEdges.needsSystemPackage(key)) {
                needsSystemPackage = true;
            }
        }
        if (needsFoundationEssentials) {
            // FoundationEssentials supplies FileManager but not the
            // NSError bridging (NSError / NSPOSIXErrorDomain) that the
            // failure classifier reads, so Foundation is imported
            // alongside it wherever it is importable. Apple SDKs do not
            // expose FoundationEssentials as a top-level module and use
            // Foundation alone.
            header.push("#if canImport(FoundationEssentials)");
            header.push("import FoundationEssentials");
            header.push("#endif");
            header.push("#if canImport(Foundation)");
            header.push("import Foundation");
            header.push("#endif");
        }
        if (hostKeys.length > 0) {
            header.push("#if canImport(Glibc)");
            header.push("import Glibc");
            header.push("#endif");
            header.push("#if canImport(Darwin)");
            header.push("import Darwin");
            header.push("#endif");
            header.push("#if canImport(CRT)");
            header.push("import CRT");
            header.push("#endif");
            header.push("#if canImport(WinSDK)");
            header.push("import WinSDK");
            header.push("#endif");
        }
        if (needsSystemPackage) {
            header.push("import SystemPackage");
        }
        final helpers:Array<String> = [];
        for (key in SwiftHostEdges.KEYS) {
            if (decl.hostEdgeKeys().indexOf(key) >= 0) {
                helpers.push(SwiftHostEdges.source(key));
            }
        }
        final content:Array<String> = [];
        if (header.length > 0) {
            content.push(header.join("\n"));
        }
        content.push(GENERATED_HEADER);
        for (h in helpers) {
            content.push(StringTools.trim(h));
        }
        content.push(body);
        return content.join("\n\n") + "\n";
    }

    static final GENERATED_HEADER = "// Generated by the reflaxe Swift target. Do not edit.";

    function anyRuntimeTestUsed():Bool {
        for (decl in contexts.iterator()) {
            if (decl.usesRuntimeTest()) {
                return true;
            }
        }
        return false;
    }

    function anyRuntimeUsed():Bool {
        for (decl in contexts.iterator()) {
            if (decl.usesRuntime()) {
                return true;
            }
        }
        return false;
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    function contextFor(module:String):SwiftDecl {
        current = contexts.exists(module) ? contexts.get(module) : null;
        if (current == null) {
            current = new SwiftDecl(module);
            contexts.set(module, current);
            parts.set(module, []);
        }
        return current;
    }

    /**
        The compilation scope is the intercepted source roots: a
        declaration lowers when its position file lies under one of them,
        whatever its package. The output path mirrors the module path:
        `pack.Module` is written to `pack/Module.swift`.
    **/
    function inSourceScope(pos:haxe.macro.Expr.Position):Bool {
        return PolicyQueries.inSourceScope(pos);
    }

    /** Haxe names synthesized abstract implementation classes `<Name>_Impl_`; they erase with the abstract. */
    function isSyntheticImpl(name:String):Bool {
        return PolicyQueries.isSyntheticImpl(name);
    }

    function isInlineOnly(classType:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Bool {
        return PolicyQueries.isInlineOnly(classType, varFields, funcFields);
    }

    /** The display name of a test: its id, plus the @:test description when one was given. */
    static function runnerNameOf(id:String, f:ClassFuncData):String {
        var desc:Null<String> = null;
        for (entry in f.field.meta.extract(":test")) {
            if (entry.params != null && entry.params.length > 0) {
                switch (entry.params[0].expr) {
                    case EConst(CString(s)):
                        desc = s;
                    case _:
                }
            }
        }
        return desc != null ? id + ": " + desc : id;
    }

    function modulePath(module:String):String {
        return module.split(".").join("/") + ".swift";
    }

    /** Writes the emit-origin sidecar for a saved module when the define is active. */
    function writeOriginSidecar(savePath:String, content:String):Void {
        if (!Context.defined("swift_emit_origins"))
            return;
        final map = EmitSink.finalizeFile(savePath, content);
        if (map == null)
            return;
        final json = map.write();
        output.saveFile(savePath + ".emit-origin.json", json);
        PackageArtifacts.record(savePath + ".emit-origin.json", json);
    }
}
#end

package dartcompiler;

#if (macro || reflaxe_runtime)
import AssetModules;
import haxe.macro.Context;
import haxe.macro.Type;
import CompilationUnits;
import PolicyQueries;
import TestApplicability;
import reflaxe.BaseCompiler.BaseCompilerFileOutputType;
import reflaxe.PluginCompiler;
import reflaxe.ReflectCompiler;
import reflaxe.data.ClassFuncData;
import reflaxe.data.ClassVarData;
import reflaxe.data.EnumOptionData;
import StaticFunctionMarkers;
import StaticReferenceScan;
import TestClassFlush;
import EmitSink;

/**
    reflaxe plugin producing the Dart target of the translatable subset
    (docs/specs/stdlib/06-std-modules.md).

    Output layout is one Dart library per Haxe module at
    `lib/pack/module_name.dart`, plus `runtime.dart` beside it under
    `lib/` (the hand-written prelude with the resident modules appended
    after it) when runtime symbols are referenced, and the generated
    test tree under `-D dart-test-output`: `test_host.dart` (the host entry with TestCore
    appended), `test_helper.dart` (the registered composite assertions),
    `tests/*.dart` (one library per test module), and `main.dart` (the
    runner). Every library imports what it references under the
    referenced module's file-stem prefix, so top-level names of two
    modules never collide in one file. Everything flows through the
    framework's output manager so `-D dart-output=<dir>` controls
    placement.
**/
class Compiler extends PluginCompiler<Compiler> {
    /** Module name to declaration parts, in arrival order. */
    final parts:Map<String, Array<String>> = [];

    /** Module name to emission context. */
    final contexts:Map<String, DartDecl> = [];

    /** Modules that contain @:test functions and emit to the test tree. */
    final testModules:Map<String, Bool> = [];

    /** Private static functions reached from Dart-emitted class bodies. */
    final referencedStatics:Map<String, Bool> = [];

    /** One entry per @:test function, in emission order. */
    final testEntries:Array<{
        id:String,
        runnerName:String,
        module:String,
        fn:String,
        notApplicable:Bool
    }> = [];

    var current:Null<DartDecl> = null;

    /**
        Synthetic abstract-implementation classes whose statics a generated
        reference names (`Name_Impl_.field` or the top-level lowering of its
        module). A sub-type abstract's non-inline static lowers to its
        `_Impl_`, so `compileClassImpl` must emit the referenced `_Impl_`
        even though ordinary synthetic impls never reach the output
        (features/49).
    **/
    public static final referencedImplModules:Map<String, Bool> = [];

    /** Classes whose flattened public statics would share a library name. */
    public static final collidingStaticsClasses:Map<String, Bool> = [];

    /**
        Marked extension functions that must stay in their declaring class:
        a later declaration over the same receiver renders the same Dart
        member name, and a Dart extension cannot overload a member. Keyed
        `module.Class.field`.
    **/
    public static final extensionFallbacks:Map<String, Bool> = [];

    /**
        Modules whose resident or std source files must be compiled even
        though they sit outside the intercepted source roots.  A consumer
        build may reference these modules through business code without
        listing them in its hxml module list; the generated Dart imports
        still expect the files to exist.
    **/
    public static final forceCompileModules:Map<String, Bool> = [];

    public static function use() {
        if (Context.defined("dart_emit_origins"))
            EmitSink.activate();
        // Dart has one storage width for reals (double) with no binary32
        // alias in the language, so the f32 configuration has no faithful Dart
        // lowering; reject at plugin registration, before any type
        // rendering (feature spec 23).
        if (FloatPrecision.isF32()) {
            Context.error("float-precision=f32 is not available on the Dart target: double is the one real storage width; compile without the define for f64 semantics",
                Context.currentPos());
        }
        final compiler = new Compiler();
        haxe.macro.Context.onAfterTyping(ValueTypeSupport.validateModules);
        haxe.macro.Context.onAfterTyping(compiler.preScan);
        // runtime.StringTools backs the StringTools statics that have no
        // inline lowering (lpad, rpad, ltrim, rtrim, replace, ...). The
        // target rewrites those static calls into the runtime module, which
        // Haxe never types from a business reference, so force it here like
        // the Kotlin target forces runtime.TestCore. A build without a
        // runtime-import define has no way to reference the runtime package.
        // runtime.TestCore is the test resident the emitted test host entry
        // calls (TestCore.resultLine and the assertion helpers); a consumer
        // whose entry list omits it (no std.Test reference) still gets a
        // test host that names it, so force its typing exactly like the
        // Kotlin target does.
        if (RuntimeConfig.importName() != null) {
            Context.getType("std.UStringException");
            Context.getType("std.UStringFault");
            Context.getType("runtime.StringTools");
            Context.getType("runtime.UString");
            Context.getType("runtime.TestCore");
            // Force the WHOLE resident set, including the modules no example
            // entry happened to reach: a consumer build whose entry list omits
            // the `runtime.*` roots still reaches these through the std extern
            // interface. Forcing only the three above left
            // `runtime.GraphemeWalk` / `runtime.Graphemes` /
            // `runtime.SortedTable` absent, so such a consumer emitted
            // references to files that were never typed
            // (tests/haxe/resident-consumer-closure, variant a).
            for (resident in RuntimeResidents.MODULES)
                if (Context.getType(resident) == null)
                    throw 'dart resident module not typed: ' + resident;
            for (resident in RuntimeResidents.TEST_MODULES)
                if (Context.getType(resident) == null)
                    throw 'dart resident module not typed: ' + resident;
        }
        // The std.Fs lowering synthesizes std.FsException throws carrying an
        // std.FsError variant (stdlib/17) in the emitter, so neither module
        // is reachable from a business reference. Force them through typing
        // like the runtime residents above; a build without the samples on
        // its classpath resolves null and skips the force.
        Context.getType("std.FsException");
        Context.getType("std.FsError");
        ReflectCompiler.AddCompiler(compiler, {
            fileOutputType: BaseCompilerFileOutputType.Manual,
            fileOutputExtension: ".dart",
            outputDirDefineName: "dart-output",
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
        CompilationUnits.registerFromModuleTypes(mtypes, false);
        // Index every in-scope record typedef by shape so anonymous
        // object literals resolve their nominal class (the typer keeps
        // a literal's own type anonymous even after unification).
        for (mt in mtypes) {
            switch (mt) {
                case TTypeDecl(def):
                    final d = def.get();
                    if (!inSourceScope(d.pos)) {
                        continue;
                    }
                    switch (d.type) {
                        case TAnonymous(_): DartDecl.registerStructTypedef(def);
                        case _:
                    }
                case _:
            }
        }
        // When runtime-import is configured, mark every typed module that
        // lives outside the intercepted source roots for force-compilation.
        // The consumer's generated code may import these modules' Dart files
        // even though the consumer never lists them in its hxml module list.
        //
        // The whitelist keeps the scan from pulling in Haxe
        // standard-library modules whose AST the Dart target cannot
        // lower (e.g. anonymous object literals in haxe.Exception).
        if (RuntimeConfig.importName() != null) {
            for (mt in mtypes) {
                switch (mt) {
                    case TClassDecl(c):
                        final cls = c.get();
                        if (cls.isExtern || inSourceScope(cls.pos)) {
                            continue;
                        }
                        // Only force-compile std.* and runtime.* modules that
                        // the Dart import table may reference.  Skip haxe.*
                        // and other stdlib modules that contain AST patterns
                        // the Dart target cannot lower.
                        final mod = cls.module;
                        if (StringTools.startsWith(mod, "std.") || RuntimeResidents.isResident(mod)) {
                            forceCompileModules.set(mod, true);
                        }
                    case TEnumDecl(e):
                        final enm = e.get();
                        if (inSourceScope(enm.pos)) {
                            continue;
                        }
                        final mod = enm.module;
                        if (StringTools.startsWith(mod, "std.") || RuntimeResidents.isResident(mod)) {
                            forceCompileModules.set(mod, true);
                        }
                    case TTypeDecl(d):
                        final def = d.get();
                        if (inSourceScope(def.pos)) {
                            continue;
                        }
                        final mod = def.module;
                        if (StringTools.startsWith(mod, "std.") || RuntimeResidents.isResident(mod)) {
                            forceCompileModules.set(mod, true);
                        }
                    case _:
                }
            }
            forceCompileModules.set("runtime.StringTools", true);
        }
        referencedStatics.clear();
        collidingStaticsClasses.clear();
        final staticNames = new Map<String, Array<{cls:ClassType, names:Map<String, Bool>}>>();
        for (mt in mtypes) {
            switch (mt) {
                case TClassDecl(c):
                    final cls = c.get();
                    if (cls.isExtern
                        || RuntimeResidents.isResident(cls.module)
                        || !inSourceScope(cls.pos)
                        || cls.isInterface
                        || cls.superClass != null
                        || cls.interfaces.length > 0
                        || cls.constructor != null
                        || cls.fields.get().length > 0) {
                        continue;
                    }
                    final names:Map<String, Bool> = [];
                    for (f in cls.statics.get()) {
                        names.set(f.isPublic ? f.name : "_" + f.name, true);
                    }
                    if (!staticNames.exists(cls.module))
                        staticNames.set(cls.module, []);
                    staticNames.get(cls.module).push({cls: cls, names: names});
                case _:
            }
        }
        for (module in staticNames.keys()) {
            final entries = staticNames.get(module);
            for (i in 0...entries.length)
                for (j in i + 1...entries.length) {
                    for (name in entries[i].names.keys())
                        if (entries[j].names.exists(name)) {
                            collidingStaticsClasses.set(module + "." + entries[i].cls.name, true);
                            collidingStaticsClasses.set(module + "." + entries[j].cls.name, true);
                        }
                }
        }
        extensionFallbacks.clear();
        // A Dart extension cannot overload a member, so two marked extension
        // functions over the same receiver that render one member name cannot
        // share the library's extension declaration. The first declaration
        // (source position order) keeps the extension spelling; the rest stay
        // in their declaring class, which the collision set keeps emitted.
        final extensionClaims = new Map<String, Array<{cls:ClassType, field:ClassField, min:Int}>>();
        for (mt in mtypes) {
            switch (mt) {
                case TClassDecl(c):
                    final cls = c.get();
                    if (cls.isExtern || RuntimeResidents.isResident(cls.module) || !inSourceScope(cls.pos)) {
                        continue;
                    }
                    for (f in cls.statics.get()) {
                        if (!StaticFunctionMarkers.isExtension(f)) {
                            continue;
                        }
                        final receiver = switch (f.type) {
                            case TFun(args, _): args.length > 0 ? haxe.macro.TypeTools.toString(args[0].t) : null;
                            case _: null;
                        };
                        if (receiver == null) {
                            continue;
                        }
                        final key = cls.module + "\u0000" + receiver + "\u0000" + DartDecl.dartMemberName(f);
                        if (!extensionClaims.exists(key)) {
                            extensionClaims.set(key, []);
                        }
                        extensionClaims.get(key).push({cls: cls, field: f, min: Context.getPosInfos(f.pos).min});
                    }
                case _:
            }
        }
        for (key in extensionClaims.keys()) {
            final claims = extensionClaims.get(key);
            if (claims.length < 2) {
                continue;
            }
            claims.sort((a, b) -> a.min - b.min);
            var claimIndex = 1;
            while (claimIndex < claims.length) {
                final claim = claims[claimIndex];
                extensionFallbacks.set(claim.cls.module + "." + claim.cls.name + "." + claim.field.name, true);
                collidingStaticsClasses.set(claim.cls.module + "." + claim.cls.name, true);
                claimIndex++;
            }
        }
        final referenced = StaticReferenceScan.scan(mtypes, cls -> !cls.isExtern
            && (RuntimeResidents.isResident(cls.module) || inSourceScope(cls.pos)));
        for (key in referenced.keys())
            referencedStatics.set(key, true);
    }

    // ------------------------------------------------------------------
    // Declarations
    // ------------------------------------------------------------------

    public function compileClassImpl(classType:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Null<String> {
        if (classType.module == "std.Result" && classType.name == "ResultTools") {
            return null;
        }
        AssetModules.registerClass(classType);
        // Resident runtime modules sit under src/runtime, outside the
        // sample source roots, but compile through this same pipeline.
        final isResident = RuntimeResidents.isResident(classType.module);
        final inScope = inSourceScope(classType.pos);
        final isForce = forceCompileModules.exists(classType.module);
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
        if (classType.isExtern || (!isResident && !isForce && !inScope)) {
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
        funcFields = [for (f in funcFields) if (includeStaticFunc(classType, f)) f];

        var hasTestFuncs = false;
        for (f in funcFields) {
            if (f.field.meta.has(":test")) {
                hasTestFuncs = true;
                break;
            }
        }

        if (hasTestFuncs) {
            final testOutput = Context.definedValue("dart-test-output");
            if (testOutput == null) {
                Context.error("dart-test-output define is required to emit tests", classType.pos);
            }
            final testRunner = Context.definedValue("dart-test-runner");
            if (testRunner != "native") {
                Context.error("dart-test-runner define must be native for the Dart target", classType.pos);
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
                final notApplicable = TestApplicability.isExcluded(f.field, "dart");
                if (!notApplicable) {
                    if (body.length > 0) {
                        body.push("");
                    }
                    for (l in decl.testFuncDecl(classType, f)) {
                        body.push(l);
                    }
                }
                // The test module lowers to top-level functions of its own
                // library; the runner reaches them through the import
                // prefix of the module's file stem. An excluded test emits
                // no body; the runner writes its not-applicable record
                // directly (feature spec 19).
                testEntries.push({
                    id: id,
                    runnerName: runnerNameOf(id, f),
                    module: classType.module,
                    fn: f.field.name,
                    notApplicable: notApplicable
                });
            }
            final result = body.join("\n");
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

    /** Whether a marked extension function stays in its declaring class. */
    public static function isExtensionFallback(cls:ClassType, fieldName:String):Bool {
        return extensionFallbacks.exists(cls.module + "." + cls.name + "." + fieldName);
    }

    public static function keepStaticsClass(cls:ClassType):Bool {
        return collidingStaticsClasses.exists(cls.module + "." + cls.name);
    }

    function includeStaticFunc(cls:ClassType, f:ClassFuncData):Bool {
        return !f.isStatic
            || f.field.isPublic
            || f.field.meta.has(":test")
            || referencedStatics.exists(cls.module + "." + f.field.name);
    }

    public function compileEnumImpl(enumType:EnumType, options:Array<EnumOptionData>):Null<String> {
        if (enumType.module == "std.Result" && enumType.name == "Result") {
            return null;
        }
        final isResident = RuntimeResidents.isResident(enumType.module);
        if (!isResident && !forceCompileModules.exists(enumType.module) && !inSourceScope(enumType.pos)) {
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
            // (DartType.ofSubstituted), so no declaration renders.
            return null;
        }
        if (!forceCompileModules.exists(def.module) && !inSourceScope(def.pos)) {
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
        final decl = current != null ? current : new DartDecl("eval");
        return topLevel ? decl.topLevelStatements(e) : decl.rawExpression(e);
    }

    // ------------------------------------------------------------------
    // Output
    // ------------------------------------------------------------------

    public override function generateFilesManually() {
        // Flush externalized asset files into the package-relative assets
        // layout, so the generated read resolves them relative to the package
        // root, and record them in the assets manifest.
        for (asset in AssetModules.pendingAssets()) {
            PackageArtifacts.saveTreeFile(output, "assets/" + asset.file, asset.content);
        }
        if (AssetModules.pendingAssets().length > 0) {
            PackageArtifacts.saveTreeFile(output, "assets-manifest.json", assetsManifest());
        }
        final modules = [];
        for (module in parts.keys())
            modules.push(module);
        modules.sort(Reflect.compare);

        final dartOutput = Context.definedValue("dart-output");
        final testOutput = Context.definedValue("dart-test-output");
        if (testOutput == null) {
            Context.error("The dartcompiler.Compiler compiler is enabled; however, the test output directory (-D dart-test-output) is not defined.",
                Context.currentPos());
        }
        final testRel = relativeFromTo(dartOutput, testOutput);
        final emitDir = RuntimeConfig.emitDir();

        for (module in modules) {
            if (PackageDependencies.packageOf(module) != null) {
                // Provided by a dependency package; the dependant imports it
                // through package:<pubName>/...; no copy is written.
                continue;
            }
            if (RuntimeResidents.isResident(module)) {
                // Resident modules append into the combined runtime library
                // (runtime.dart for std residents, test_host.dart for the
                // test resident) further below. They must not also emit as
                // standalone libraries: they share library-private helpers
                // (_codePointAt in the std library, and TestFailure /
                // _currentTestId in the test host) and bare resident type
                // references (UString, GraphemeWalk, Graphemes) that
                // resolve only within that merged library. No generated
                // import ever names a resident file. Every resident call
                // lowers through the runtime-qualified runtime prefix, so
                // a standalone file would be an orphaned, unresolved
                // duplicate. Only the merged append is emitted, even when
                // force-compiled.
                continue;
            }
            final isTest = CompilationUnits.isTestModule(module);
            // The saved path is dart-output-root relative; the import
            // math runs on the define-based locations so the walk over
            // to the test tree counts its parent steps correctly.
            final savedPath = isTest ? testRel + "/" + DartImports.libraryPathOf(module) : "lib/" + DartImports.libraryPathOf(module);
            final filePath = isTest ? testOutput + "/" + DartImports.libraryPathOf(module) : dartOutput + "/lib/" + DartImports.libraryPathOf(module);
            final ctx = contexts.get(module);
            // Extension declarations are grouped across every class of this
            // module (spec 10); the placeholders left at the first
            // contributing class's position render here, before the import
            // block is written from the same context.
            final body = ctx.renderExtensionBlocks(parts.get(module).join("\n\n"));
            final seqEq = ctx.needsSeqEquals() ? "\n\n" + DartDecl.seqEqualsSource() : "";
            final content = GENERATED_HEADER + "\n" + importBlockOf(ctx, filePath, dartOutput, testOutput, body) + "\n" + body + seqEq + "\n";
            PackageArtifacts.saveTreeFile(output, savedPath, content);
            writeOriginSidecar(savedPath, content);
        }

        // Write stub files for modules that are referenced by imports but
        // produce no output (e.g. extern-only std modules like SortedMap).
        final referencedModules = new Map<String, Bool>();
        for (ctx in contexts.iterator()) {
            for (entry in ctx.imports.moduleList()) {
                if (!referencedModules.exists(entry.module)) {
                    referencedModules.set(entry.module, true);
                }
            }
        }
        for (refMod in referencedModules.keys()) {
            if (RuntimeResidents.isResident(refMod)) {
                continue;
            }
            if (parts.exists(refMod)) {
                continue;
            }
            final savedPath = "lib/" + DartImports.libraryPathOf(refMod);
            final content = GENERATED_HEADER + "\n";
            PackageArtifacts.saveTreeFile(output, savedPath, content);
            writeOriginSidecar(savedPath, content);
        }

        // Write the self-contained runtime library when any business code
        // uses the runtime, or when force-compiled residents produced parts
        // that need to live inside runtime.dart.
        final modulesFile = Context.definedValue("package-modules-file");
        if (modulesFile != null && modulesFile != "") {
            // Haxe module names for dependant bundles: Dart file paths are
            // snake_case and cannot be turned back into declaration names.
            final names = [];
            for (module in modules) {
                if (CompilationUnits.isTestModule(module)) continue;
                if (RuntimeResidents.isResident(module)) continue;
                if (PackageDependencies.packageOf(module) != null) continue;
                names.push(module);
            }
            names.sort(Reflect.compare);
            sys.io.File.saveContent(modulesFile, names.length == 0 ? "" : names.join("\n") + "\n");
        }
        final needRuntime = emitDir != null && (anyRuntimeUsed() || anyResidentCompiled());
        if (needRuntime) {
            // Resident modules compile through the normal pipeline and
            // append after the runtime source, so runtime.dart stays one
            // self-contained library.
            final residentParts:Array<String> = [];
            for (resident in RuntimeResidents.MODULES) {
                final moduleParts = parts.get(resident);
                if (moduleParts != null && moduleParts.length > 0) {
                    final residentDecl = contexts.get(resident);
                    final joined = moduleParts.join("\n\n");
                    residentParts.push(residentDecl == null ? joined : residentDecl.renderExtensionBlocks(joined));
                }
            }
            final runtimeSeqEq = anyNeedsSeqEquals(RuntimeResidents.MODULES) ? "\n\n" + DartDecl.seqEqualsSource() : "";
            final runtimeSource = GENERATED_HEADER + "\nimport 'dart:typed_data';\n" + StringTools.trim(DartRuntime.SOURCE) + "\n"
                + residentParts.join("\n\n") + runtimeSeqEq + "\n";
            PackageArtifacts.saveTreeFile(output, runtimeEmitPath("runtime.dart"), runtimeSource);
            // The test host holds the failure type, the runner state, and
            // the stdout edge; TestCore compiles through the normal
            // pipeline and appends here. It is emitted whenever the test
            // runner is: main.dart imports and calls test_host.run for
            // every entry, even when no generated module references
            // TestCore directly (a consumer's traced assertions lower to
            // plain top-level fails).
            if (testEntries.length > 0 || anyRuntimeTestUsed()) {
                // The runtime import is prepended by hand because its
                // relative path depends on the two output defines.
                final testResidentParts:Array<String> = [];
                for (resident in RuntimeResidents.TEST_MODULES) {
                    final moduleParts = parts.get(resident);
                    if (moduleParts != null && moduleParts.length > 0) {
                        final residentDecl = contexts.get(resident);
                        final joined = moduleParts.join("\n\n");
                        testResidentParts.push(residentDecl == null ? joined : residentDecl.renderExtensionBlocks(joined));
                    }
                }
                final hostImports = "import 'dart:io';\nimport 'dart:typed_data';\nimport '"
                    + importSpecifier(testOutput + "/test_host.dart", dartOutput + "/" + runtimeEmitPath("runtime.dart"))
                    + "' as runtime;";
                final hostSeqEq = anyNeedsSeqEquals(RuntimeResidents.TEST_MODULES) ? "\n\n" + DartDecl.seqEqualsSource() : "";
                final hostSource = GENERATED_HEADER + "\n" + hostImports + "\n" + StringTools.trim(DartRuntime.TEST_SOURCE) + "\n"
                    + testResidentParts.join("\n\n") + hostSeqEq + "\n";
                PackageArtifacts.saveTreeFile(output, testRel + "/test_host.dart", hostSource);
            }
        }

        if (anyPlatformHostUsed()) {
            // The synthesized platform host of stdlib/17 (std.Env writes
            // and std.Process.args on the read-only Dart VM host): one
            // small library beside the runtime, emitted only when a
            // lowered call references it.
            PackageArtifacts.saveTreeFile(output, platformHostPath(), DartRuntime.PLATFORM_HOST_SOURCE);
        }

        if (testEntries.length > 0) {
            final withArgs = DartExpr.processArgsReferenced;
            final mainSource = DartTestHelper.testMainSource(testEntries, dartOutput, testOutput, withArgs);
            PackageArtifacts.saveTreeFile(output, testRel + "/main.dart", mainSource);
            if (DartTestTypes.registered.length > 0) {
                final helperImports = new DartImports("test_helper");
                final helperTypes = new DartType(helperImports);
                final helperBody = DartTestHelper.testHelperSource(helperImports, helperTypes);
                final importLines:Array<String> = [];
                for (entry in helperImports.moduleList()) {
                    importLines.push("import '"
                        + importSpecifier(testOutput + "/test_helper.dart", dartOutput + "/lib/" + DartImports.libraryPathOf(entry.module))
                        + "' as "
                        + entry.prefix
                        + ";");
                }
                final helperSource = GENERATED_HEADER + "\n" + importLines.join("\n") + (importLines.length > 0 ? "\n" : "") + helperBody;
                PackageArtifacts.saveTreeFile(output, testRel + "/test_helper.dart", helperSource);
            }
        }

        if (PackageShell.enabled()) {
            PackageArtifacts.saveTreeFile(output, "pubspec.yaml", packageManifest());
        }
        if (PackageArtifacts.enabled()) {
            PackageArtifacts.requireShell();
            PackageArtifacts.emitTarGz(dartOutput, ".tar.gz", pubPackageName());
        }
    }

    /**
        The package manifest of the generated tree (feature spec 24). The
        tree already sits under lib/, the layout the Dart toolchain
        requires, and every import inside it is a relative sibling path,
        so the manifest names the package and the SDK floor and declares
        no dependencies.
    **/
        /**
        The pub package name. Dart identifiers allow lowercase letters, digits
        and underscores only, so the product name is normalised for this
        ecosystem while every other target keeps the hyphenated form.
    **/
    public static function pubPackageName():String {
        return PackageShell.name().split("-").join("_");
    }

    function packageManifest():String {
        final license = PackageShell.license();
        final lines = [
            "# Generated by the reflaxe Dart target. Do not edit.",
            'name: ${pubPackageName()}',
            'version: ${PackageShell.version()}',
        ];
        if (license != null) {
            lines.push('license: $license');
        }
        lines.push("environment:");
        lines.push("  sdk: ^3.0.0");
        final dependencies = PackageShell.dependencies();
        if (dependencies.length > 0) {
            lines.push("dependencies:");
            for (dependency in dependencies) {
                if (PackageShell.dependencyMode() == "path") {
                    lines.push("  " + dependency.name + ":");
                    lines.push("    path: " + dependency.path);
                } else {
                    lines.push("  " + dependency.name + ": ^" + dependency.version);
                }
            }
        }
        return lines.join("\n") + "\n";
    }

    /**
        The package-relative asset manifest (Emit-Assets-Runtime). The
        generated Dart reads resolve assets relative to the package root,
        so the manifest records each emitted asset path for consumers that
        need the complete list. pubspec.yaml stays untouched.
    **/
    function assetsManifest():String {
        final names = [for (asset in AssetModules.pendingAssets()) "assets/" + asset.file];
        names.sort(Reflect.compare);
        return "{\n  \"assets\": [\n" + [for (name in names) "    \"" + name + "\""].join(",\n") + "\n  ]\n}\n";
    }

    /**
        The import block of one generated library: dart:math when a
        square root lowered onto it, every referenced module's library
        under its file-stem prefix, the runtime library, and for test
        modules the host and helper entries of the test tree. `filePath`
        is the file's define-based location; every specifier walks from
        it so relative steps across the two output trees stay correct.
    **/
    function importBlockOf(ctx:DartDecl, filePath:String, dartOutput:String, testOutput:String, body:String):String {
        final lines:Array<String> = [];
        if (ctx.imports.usesTypedData()) {
            lines.push("import 'dart:typed_data';");
        }
        if (ctx.imports.usesDartMath()) {
            lines.push("import 'dart:math' as math;");
        }
        if (ctx.imports.usesDartIo()) {
            lines.push("import 'dart:io';");
        }
        if (ctx.imports.usesDartIoAlias()) {
            lines.push("import 'dart:io' as dart_io;");
        }
        if (ctx.imports.usesConvert()) {
            lines.push("import 'dart:convert';");
        }
        for (entry in ctx.imports.moduleList()) {
            // A module with test functions is emitted into the test output
            // tree, so the import walks to that tree. The emission loop
            // routes by the same testModules map. A helper class sharing a
            // module with a test class follows the module routing.
            final provided = PackageDependencies.packageOf(entry.module);
            if (provided != null) {
                lines.push("import 'package:" + provided + "/" + DartImports.libraryPathOf(entry.module) + "' as " + entry.prefix + ";");
                continue;
            }
            final entryPath = CompilationUnits.isTestModule(entry.module)
                ? testOutput + "/" + DartImports.libraryPathOf(entry.module)
                : dartOutput + "/lib/" + DartImports.libraryPathOf(entry.module);
            lines.push("import '"
                + importSpecifier(filePath, entryPath)
                + "' as "
                + entry.prefix
                + ";");
        }
        for (module in ctx.imports.extensionModuleList()) {
            final provided = PackageDependencies.packageOf(module);
            if (provided != null) {
                lines.push("import 'package:" + provided + "/" + DartImports.libraryPathOf(module) + "';");
                continue;
            }
            final extPath = CompilationUnits.isTestModule(module)
                ? testOutput + "/" + DartImports.libraryPathOf(module)
                : dartOutput + "/lib/" + DartImports.libraryPathOf(module);
            lines.push("import '" + importSpecifier(filePath, extPath) + "';");
        }
        if (ctx.imports.usesPlatformHost()) {
            // The synthesized platform host of stdlib/17 sits beside the
            // runtime; every referencing file imports
            // it under the fixed prefix the lowered calls spell.
            lines.push("import '" + importSpecifier(filePath, dartOutput + "/" + platformHostPath()) + "' as platform_host;");
        }
        if (ctx.imports.usesRuntime()) {
            final emitDir = RuntimeConfig.emitDir();
            if (emitDir == null) {
                // Bring-your-own mode: the import specifier is the
                // configured runtime identity, verbatim.
                lines.push("import '" + RuntimeConfig.requireImportName("runtime") + "' as runtime;");
            } else {
                lines.push("import '" + importSpecifier(filePath, dartOutput + "/" + runtimeEmitPath("runtime.dart")) + "' as runtime;");
            }
        }
        // The host entry is imported only by a module whose emitted body
        // actually calls it: a test module that lowers everything onto the
        // composite assertion helper would otherwise carry a dead import the
        // analyzer reports. (TestHostImportOnUse)
        if (ctx.imports.usesRuntimeTest() && body != null && body.indexOf("test_host.") >= 0) {
            lines.push("import '" + importSpecifier(filePath, testOutput + "/test_host.dart") + "' as test_host;");
        }
        if (ctx.imports.usesTestHelper()) {
            lines.push("import '" + importSpecifier(filePath, testOutput + "/test_helper.dart") + "' as test_helper;");
        }
        return lines.join("\n");
    }

    /** The synthesized host module follows the emitted runtime directory. */
    public static function platformHostPath():String {
        return runtimeEmitPath("platform_host.dart");
    }

    /**
        The output-root-relative location of one emitted Dart runtime file.
        Every generated library lives under `lib/`, the package source root
        the Dart toolchain requires, and a library under `lib/` may not
        import a relative URI that climbs above `lib/` (the analyzer reports
        URI_DOES_NOT_EXIST and the VM stops with "No such file or
        directory"). `runtime-emit=.` therefore means "beside the generated
        sources", which for the Dart target is `lib/`; the output-tree root
        sits higher. Keeping the runtime one directory up left every generated
        import one `..` too deep. A named directory stays relative to the output
        root, so an explicit `runtime-emit=lib` names the same place.
    **/
    public static function runtimeEmitPath(fileName:String):String {
        final emitDir = RuntimeConfig.emitDir();
        return (emitDir == null || emitDir == ".") ? "lib/" + fileName : emitDir + "/" + fileName;
    }

    static final GENERATED_HEADER = "// Generated by the reflaxe Dart target. Do not edit.";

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

    /** Whether any resident module produced compiled parts (force-compiled or otherwise). */
    function anyResidentCompiled():Bool {
        for (resident in RuntimeResidents.MODULES) {
            final moduleParts = parts.get(resident);
            if (moduleParts != null && moduleParts.length > 0) {
                return true;
            }
        }
        return false;
    }

    /** Whether any of the given resident modules lowered a list-field record needing _seqEquals. */
    function anyNeedsSeqEquals(modules:Array<String>):Bool {
        for (m in modules) {
            final decl = contexts.get(m);
            if (decl != null && decl.needsSeqEquals()) {
                return true;
            }
        }
        return false;
    }

    /** Whether any generated module references the synthesized platform host. */
    function anyPlatformHostUsed():Bool {
        for (decl in contexts.iterator()) {
            if (decl.imports.usesPlatformHost()) {
                return true;
            }
        }
        return false;
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    function contextFor(module:String):DartDecl {
        current = contexts.exists(module) ? contexts.get(module) : null;
        if (current == null) {
            current = new DartDecl(module);
            contexts.set(module, current);
            parts.set(module, []);
        }
        return current;
    }

    /**
        The compilation scope is the intercepted source roots: a
        declaration lowers when its position file lies under one of them,
        whatever its package. The output path mirrors the module path:
        `pack.Module` is written to `lib/pack/module.dart`.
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

    /**
        The relative import specifier from one generated file to another,
        both expressed relative to the dart-output root.
    **/
    public static function importSpecifier(fromFile:String, toFile:String):String {
        final fromParts = fromFile.split("/");
        fromParts.pop();
        final toParts = toFile.split("/");
        final fileName = toParts.pop();
        var shared = 0;
        while (shared < fromParts.length && shared < toParts.length && fromParts[shared] == toParts[shared]) {
            shared += 1;
        }
        final out:Array<String> = [];
        for (_ in shared...fromParts.length) {
            out.push("..");
        }
        for (i in shared...toParts.length) {
            out.push(toParts[i]);
        }
        out.push(fileName);
        return out.join("/");
    }

    /** The path from one directory to another location, both output-root relative. */
    static function relativeFromTo(fromDir:String, toPath:String):String {
        final fromParts = fromDir == "." ? [] : fromDir.split("/");
        final toParts = toPath == "." ? [] : toPath.split("/");
        var shared = 0;
        while (shared < fromParts.length && shared < toParts.length && fromParts[shared] == toParts[shared]) {
            shared += 1;
        }
        final out:Array<String> = [];
        for (_ in shared...fromParts.length) {
            out.push("..");
        }
        for (i in shared...toParts.length) {
            out.push(toParts[i]);
        }
        return out.join("/");
    }

    /** Writes the emit-origin sidecar for a saved module when the define is active. */
    function writeOriginSidecar(savePath:String, content:String):Void {
        if (!Context.defined("dart_emit_origins"))
            return;
        // The Dart target renders module paths in snake_case (int_division_ops.dart)
        // under a package root (lib/ for business, testRel for tests), but the
        // Haxe source file is CamelCase under samples/ (IntDivisionOps.hx).
        // finalizeFile derives the expected source suffix from the output path,
        // so drop the leading package root and reverse snake_case on the file-leaf
        // base name so source-file events match the actual Haxe source path.
        var matchRel = savePath;
        while (StringTools.startsWith(matchRel, "../"))
            matchRel = matchRel.substr(3);
        final firstSlash = matchRel.indexOf("/");
        if (firstSlash >= 0)
            matchRel = matchRel.substr(firstSlash + 1);
        final lastSlash = matchRel.lastIndexOf("/");
        final dirPath = lastSlash >= 0 ? matchRel.substr(0, lastSlash + 1) : "";
        final fileName = lastSlash >= 0 ? matchRel.substr(lastSlash + 1) : matchRel;
        final dotPos = fileName.lastIndexOf(".");
        final baseName = dotPos >= 0 ? fileName.substr(0, dotPos) : fileName;
        final ext = dotPos >= 0 ? fileName.substr(dotPos) : "";
        final camelParts = [for (p in baseName.split("_")) if (p.length > 0) p.charAt(0).toUpperCase() + p.substr(1)];
        final camelBase = camelParts.join("");
        final sourceMatchPath = dirPath + camelBase + ext;
        final map = EmitSink.finalizeFile(sourceMatchPath, content);
        if (map == null)
            return;
        final json = map.write();
        output.saveFile(savePath + ".emit-origin.json", json);
        PackageArtifacts.record(savePath + ".emit-origin.json", json);
    }
}
#end

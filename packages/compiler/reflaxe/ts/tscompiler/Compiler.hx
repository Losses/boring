package tscompiler;

#if (macro || reflaxe_runtime)
import AssetModules;
import haxe.macro.Context;
import haxe.macro.Type;
import haxe.macro.TypedExprTools;
import CompilationUnits;
import PolicyQueries;
import TestApplicability;
import TestClassFlush;
import SourceOriginFragment;
import SourceOriginFragment.SourceOriginSpan;

import reflaxe.BaseCompiler.BaseCompilerFileOutputType;
import reflaxe.PluginCompiler;
import reflaxe.ReflectCompiler;
import reflaxe.data.ClassFuncData;
import reflaxe.data.ClassVarData;
import reflaxe.data.EnumOptionData;

private typedef SourceOriginSidecarPosition = {
	final line:Int;
	final column:Int;
}

private typedef SourceOriginSidecarGenerated = {
	final file:String;
	final start:SourceOriginSidecarPosition;
	final end:SourceOriginSidecarPosition;
}

private typedef SourceOriginSidecarSource = {
	final occurrenceId:String;
	final file:String;
	final start:Int;
	final end:Int;
}

private typedef SourceOriginSidecarEntry = {
	final status:String;
	final generated:SourceOriginSidecarGenerated;
	final source:Null<SourceOriginSidecarSource>;
	final reason:Null<String>;
}

/**
    reflaxe plugin producing the TypeScript target of the translatable
    subset (docs/specs/features/14-type-system-mapping.md).

    Output layout is one file per Haxe module at the module's own path,
    plus a `runtime.ts` under the runtime-emit directory when runtime
    symbols are referenced, all written through the framework's output
    manager so `-D ts-output=<dir>` controls placement. Runtime files
    and runtime imports follow RuntimeConfig.
**/
class Compiler extends PluginCompiler<Compiler> {
    /** Module-base name to declaration parts, in arrival order. */
    final parts:Map<String, Array<SourceOriginFragment>> = [];

    /** Module-base name to emission context (imports per file). */
    final contexts:Map<String, TsDecl> = [];

    /** Modules that contain @:test methods and emit to the test tree. */
    final testModules:Map<String, Bool> = [];

    var current:Null<TsDecl> = null;

    /**
        Synthetic abstract-implementation classes whose statics a generated
        reference names (`Name_Impl_.field`). A sub-type abstract's non-inline
        statics lower to its `_Impl_`, so `compileClassImpl` must emit the
        referenced `_Impl_` even though ordinary synthetic impls never reach
        the output (features/49).
    **/
    public static final referencedImplModules:Map<String, Bool> = [];

    /**
        Private members (fields or methods) that another class in the same
        module reads or calls. Haxe allows a private class or a sibling in
        the same module to access another class's private members; the
        TypeScript target emits such members as public so the cross-class
        reference resolves. Keyed by `ownerModule + ":" + ownerName + ":" +
        memberName`.
    **/
    public static final crossClassPrivateAccess:Map<String, Bool> = [];

    public static function noteCrossClassPrivateAccess(ownerModule:String, ownerName:String, memberName:String):Void {
        crossClassPrivateAccess.set(ownerModule + ":" + ownerName + ":" + memberName, true);
    }

    public static function hasCrossClassPrivateAccess(ownerModule:String, ownerName:String, memberName:String):Bool {
        return crossClassPrivateAccess.exists(ownerModule + ":" + ownerName + ":" + memberName);
    }

    /**
        Pre-scan every typed class body and record accesses to a private
        member of another class in the same module. Haxe permits same-module
        private access (a private class or sibling reading another class's
        private members); the TypeScript target must emit such members as
        public. This runs after typing and before emission so the owner's
        declaration already knows every cross-class reader.
    **/
    static function scanCrossClassPrivateAccess(moduleTypes:Array<ModuleType>):Void {
        for (mt in moduleTypes) {
            switch (mt) {
                case TClassDecl(clsRef):
                    final cls = clsRef.get();
                    for (field in cls.fields.get()) {
                        final expr = switch (field.kind) {
                            case FMethod(_): field.expr();
                            case FVar(_, _): field.expr();
                            default: null;
                        };
                        if (expr != null)
                            scanExprForPrivateAccess(expr, cls);
                        // Coalescing defaults (e.g. a constructor default
                        // `x == null ? LineCandidate.emptyHanging() : x`)
                        // reference private members outside the typed body.
                        switch (field.kind) {
                            case FMethod(_):
                                final args = switch (Context.follow(field.type)) {
                                    case TFun(p, _): p;
                                    default: [];
                                };
                                for (i in 0...args.length) {
                                    final d = DefaultArgExpander.defaultAt(cls, field.name, i);
                                    if (d != null)
                                        scanDefaultArgForPrivateAccess(d, cls);
                                }
                            default:
                        }
                    }
                    // The `new` constructor is not in `cls.fields`; scan its
                    // defaults separately (they materialize at every call site).
                    if (cls.constructor != null) {
                        final ctorParams = switch (Context.follow(cls.constructor.get().type)) {
                            case TFun(p, _): p;
                            default: [];
                        };
                        for (i in 0...ctorParams.length) {
                            final d = DefaultArgExpander.defaultAt(cls, "new", i);
                            if (d != null)
                                scanDefaultArgForPrivateAccess(d, cls);
                        }
                    }
                case _:
            }
        }
    }

    static function scanDefaultArgForPrivateAccess(d:DefaultArgExpander.DefaultArgValue, accessingClass:ClassType):Void {
        switch (d) {
            case VCoalescing(value): scanCoalescingForPrivateAccess(value, accessingClass);
            default:
        }
    }

    static function scanCoalescingForPrivateAccess(v:DefaultArgExpander.CoalescingDefaultValue, accessingClass:ClassType):Void {
        switch (v) {
            case CStaticCall(modulePath, className, methodName, args):
                noteCoalescingStatic(modulePath, className, methodName, accessingClass);
                for (a in args)
                    scanCoalescingForPrivateAccess(a, accessingClass);
            case CMethodCall(receiver, methodName, args):
                scanCoalescingForPrivateAccess(receiver, accessingClass);
                for (a in args)
                    scanCoalescingForPrivateAccess(a, accessingClass);
            case CFieldAccess(receiver, _):
                scanCoalescingForPrivateAccess(receiver, accessingClass);
            case CConditional(c, t, f):
                scanCoalescingForPrivateAccess(c, accessingClass);
                scanCoalescingForPrivateAccess(t, accessingClass);
                scanCoalescingForPrivateAccess(f, accessingClass);
            case CBinaryOp(_, l, r):
                scanCoalescingForPrivateAccess(l, accessingClass);
                scanCoalescingForPrivateAccess(r, accessingClass);
            case CConstructorCall(modulePath, className, args):
                for (a in args)
                    scanCoalescingForPrivateAccess(a, accessingClass);
            default:
        }
    }

    static function noteCoalescingStatic(modulePath:String, className:String, memberName:String, accessingClass:ClassType):Void {
        try {
            for (mt in Context.getModule(modulePath)) {
                switch (mt) {
                    case TInst(ref, _) if (ref.get().name == className):
                        final owner = ref.get();
                        for (f in owner.fields.get()) {
                            if (f.name == memberName && !f.isPublic && !f.meta.has(":allow"))
                                noteCrossClassPrivateAccess(owner.module, owner.name, memberName);
                        }
                        for (f in owner.statics.get()) {
                            if (f.name == memberName && !f.isPublic && !f.meta.has(":allow"))
                                noteCrossClassPrivateAccess(owner.module, owner.name, memberName);
                        }
                    default:
                }
            }
        } catch (_:Dynamic) {}
    }

    static function scanExprForPrivateAccess(e:TypedExpr, accessingClass:ClassType):Void {
        if (e == null)
            return;
        switch (e.expr) {
            case TField(subj, fa):
                switch (fa) {
                    case FStatic(c, cf):
                        final owner = c.get();
                        final f = cf.get();
                        if (!f.isPublic && !f.meta.has(":allow") && owner.module == accessingClass.module && owner.name != accessingClass.name)
                            noteCrossClassPrivateAccess(owner.module, owner.name, f.name);
                    case FInstance(ownerRef, _, cf):
                        final owner = ownerRef.get();
                        final f = cf.get();
                        if (!f.isPublic && !f.meta.has(":allow") && owner.module == accessingClass.module && owner.name != accessingClass.name)
                            noteCrossClassPrivateAccess(owner.module, owner.name, f.name);
                    default:
                }
            case TNew(c, _, args):
                final cls = c.get();
                if (cls.constructor != null) {
                    final params = switch (Context.follow(cls.constructor.get().type)) {
                        case TFun(p, _): p;
                        default: [];
                    };
                    if (args.length < params.length) {
                        final omitted = DefaultArgExpander.omittedCallDefaults(cls.module, "new", args.length, cls.name);
                        if (omitted != null) {
                            for (o in omitted)
                                scanCoalescingForPrivateAccess(o.value, accessingClass);
                        }
                    }
                }
            default:
        }
        TypedExprTools.iter(e, child -> scanExprForPrivateAccess(child, accessingClass));
    }

    public static function use() {
        // number is binary64 with no binary32 alias in the language, so
        // the f32 configuration has no faithful TypeScript lowering; reject at
        // plugin registration, before any type rendering (feature
        // spec 23).
        if (FloatPrecision.isF32()) {
            Context.error("float-precision=f32 is not available on the TypeScript target: number is binary64; compile without the define for f64 semantics",
                Context.currentPos());
        }
        Context.onAfterTyping(ValueTypeSupport.validateModules);
        Context.onAfterTyping(scanCrossClassPrivateAccess);
        Context.onAfterTyping(TsStringBufParams.collect);
        Context.onAfterTyping(scanCompilationUnits);
        // Two classes in one Haxe module can each declare a marked static with
        // the same name; the module file has one namespace, so the emitted name
        // must be resolved before lowering (features/10, P-21).
        Context.onAfterTyping(TsMarkedNames.scan);
        // The stdlib/08 string-buffer fault checks synthesize references to
        // std.UStringException even when the consumer source scope omits
        // samples/. Force the support module through typing so its
        // declarations are available to the emitter; `keep` cannot help
        // because it only protects an already-typed module from DCE.
        Context.getType("std.UStringException");
        // The std.Fs lowering synthesizes std.FsException throws carrying an
        // std.FsError variant (stdlib/17) even when the consumer source
        // scope omits samples/. Force both through typing like the
        // string-buffer fault module above.
        Context.getType("std.FsException");
        Context.getType("std.FsError");
        // runtime.StringTools backs the StringTools statics that have no
        // inline lowering (lpad, rpad, ltrim, rtrim, replace, ...). The
        // target rewrites those static calls into the runtime module, which
        // Haxe never types from a business reference, so force it here like
        // the Kotlin target forces runtime.TestCore. A build without a
        // runtime-import define has no way to reference the runtime package.
        if (RuntimeConfig.importName() != null) {
            // Force every resident module through typing so its declarations
            // are emitted into runtime.ts / runtime/test.ts regardless of whether the
            // consumer's own sources happen to exercise the corresponding
            // extern. Without this, a consumer that only uses a subset of
            // std.UString / std.Graphemes / std.SortedMap never types the
            // resident backing module, so runtime.ts omits UString,
            // Graphemes, SortedMapTable, etc., and the emitted imports from
            // @<consumer>/runtime fail with TS2307/TS2305. The business
            // externs never type the residents (they lower through the
            // runtime-name table), so the only reliable trigger is here.
            for (module in RuntimeResidents.MODULES) {
                Context.getType(module);
            }
            for (module in RuntimeResidents.TEST_MODULES) {
                Context.getType(module);
            }
        }
        ReflectCompiler.AddCompiler(new Compiler(), {
            fileOutputType: BaseCompilerFileOutputType.Manual,
            fileOutputExtension: ".ts",
            outputDirDefineName: "ts-output",
            unwrapTypedefs: false,
            normalizeEIE: false,
            preventRepeatVars: false,
            ignoreExterns: true,
        });
    }

    /** Classify compilation units (test-support closure) before lowering. */
    static function scanCompilationUnits(mtypes:Array<ModuleType>):Void {
        CompilationUnits.registerFromModuleTypes(mtypes, false);
    }

    public function new() {
        super();
    }

    // ------------------------------------------------------------------
    // Declarations
    // ------------------------------------------------------------------

    public function compileClassImpl(classType:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Null<String> {
        AssetModules.registerClass(classType);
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
            parts.get(classType.module).push(SourceOriginFragment.plain(result));
            return result;
        }
        if (classType.module == "std.Result" && classType.name == "ResultTools") {
            return null;
        }
        if (classType.isExtern || (!isResident && !TsImports.isGuaranteedStdModule(classType.module) && !inSourceScope(classType.pos))) {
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

        var hasTestMethods = false;
        for (f in funcFields) {
            if (f.field.meta.has(":test")) {
                hasTestMethods = true;
                break;
            }
        }

        if (hasTestMethods) {
            final testOutput = Context.definedValue("ts-test-output");
            if (testOutput == null) {
                Context.error("ts-test-output define is required to emit tests", classType.pos);
            }
            final testRunner = Context.definedValue("ts-test-runner");
            if (testRunner == null || (testRunner != "node" && testRunner != "deno" && testRunner != "bun")) {
                Context.error("ts-test-runner define is required to emit tests (node | deno | bun)", classType.pos);
            }

            // Validate test methods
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

            final decl = contextFor(classType.module);
            testModules.set(classType.module, true);

            for (f in sortedFuncs) {
                if (TestClassFlush.isEntry(f)) {
                    // The conventional per-class flush entry (feature spec
                    // 27) emits nothing here: this runner registers one call
                    // per @:test function and holds no class instance.
                    TestClassFlush.validate(f, classType.name);
                    continue;
                }
                if (!f.field.meta.has(":test")) {
                    // Test classes carry test functions and nothing else
                    // (feature spec 27); shared logic belongs in an
                    // ordinary class, whose member lowering every target
                    // already renders.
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

                final testResult = decl.testFuncDecl(classType, f, testRunner);
                parts.get(classType.module).push(SourceOriginFragment.plain(testResult));
            }
            return SourceOriginFragment.join(parts.get(classType.module), "\n\n").text;
        }

        final decl = contextFor(classType.module);
        final result = decl.classDecl(classType, varFields, funcFields);
        parts.get(classType.module).push(result);
        return result.text;
    }

    public function compileEnumImpl(enumType:EnumType, options:Array<EnumOptionData>):Null<String> {
        if (enumType.module == "std.Result" && enumType.name == "Result") {
            return null;
        }
        if (!TsImports.isGuaranteedStdModule(enumType.module) && !inSourceScope(enumType.pos)) {
            return null;
        }
        SealedVariantHelper.validateEnum(enumType);
        final decl = contextFor(enumType.module);
        final result = decl.enumDecl(enumType, options);
        parts.get(enumType.module).push(SourceOriginFragment.plain(result));
        return result;
    }

    public override function compileTypedef(def:DefType):Null<String> {
        if (RuntimeResidents.isResident(def.module)) {
            // Resident typedefs sit under src/runtime, outside the
            // source scope, and lower to type aliases in the runtime
            // file (TsDecl.functionTypeDecl).
            final decl = contextFor(def.module);
            final result = decl.functionTypeDecl(def);
            parts.get(def.module).push(SourceOriginFragment.plain(result));
            return result;
        }
        if (!TsImports.isGuaranteedStdModule(def.module) && !inSourceScope(def.pos)) {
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
        parts.get(def.module).push(SourceOriginFragment.plain(result));
        return result;
    }

    /**
        Entry point for expressions the framework itself needs lowered
        (field initializers and the like). Everything flows through the
        same typed-AST translator as class bodies.
    **/
    public function compileExpressionImpl(e:TypedExpr, topLevel:Bool):Null<String> {
        final decl = current != null ? current : new TsDecl("eval");
        return topLevel ? decl.topLevelStatements(e) : decl.rawExpression(e);
    }

    // ------------------------------------------------------------------
    // Output
    // ------------------------------------------------------------------

    public override function generateFilesManually() {
        // Flush externalized asset files beside their generated module files,
        // following the module's own tree: a test-unit module (golden-data
        // classes reclassified by the test-support closure) writes its assets
        // into the test tree, where fsAsset resolves them relative to the
        // module's import.meta.url.
        final tsOutput = Context.definedValue("ts-output");
        final testOutput = Context.definedValue("ts-test-output");
        for (asset in AssetModules.pendingAssets()) {
            final dir = haxe.io.Path.directory(modulePath(asset.module));
            if (CompilationUnits.isTestModule(asset.module)) {
                final testFileRel = testOutput + "/" + dir + "/" + asset.file;
                final savePath = TsImports.computeRelativePath(tsOutput, testFileRel);
                PackageArtifacts.saveTreeFile(output, savePath, asset.content);
            } else {
                PackageArtifacts.saveTreeFile(output, dir + "/" + asset.file, asset.content);
            }
        }
        final modules = [];
        for (module in parts.keys())
            modules.push(module);
        modules.sort(Reflect.compare);

        final testRunner = Context.definedValue("ts-test-runner");

        for (module in modules) {
            if (PackageDependencies.packageOf(module) != null) {
                // Provided by a bundle this compilation depends on; the
                // dependant imports the package; no copy is written.
                continue;
            }
            if (RuntimeResidents.isResident(module)) {
                // Resident modules append into runtime.ts below,
                // not into the business tree.
                continue;
            }
            final decl = contexts.get(module);
            if (CompilationUnits.isTestModule(module)) {
                final imports = decl.renderTestImports(testOutput, tsOutput, testRunner);
                final helpers = decl.renderFsHelpers();
                final body = SourceOriginFragment.join(parts.get(module), "\n\n").suffixed(SourceOriginFragment.unmapped(ExternBindings.appendix(module), "generated-extern-binding"));
                final content = assembleModule('// Generated by the reflaxe TypeScript target. Do not edit.\n\n', imports, helpers, body);

                final suffix = testRunner == "deno" ? "_test.ts" : ".test.ts";
                final testFileRel = testOutput + "/" + module.split(".").join("/") + suffix;
                final savePath = TsImports.computeRelativePath(tsOutput, testFileRel);
                saveModule(savePath, content);
            } else {
                final imports = decl.renderImports();
                final helpers = decl.renderFsHelpers();
                final body = SourceOriginFragment.join(parts.get(module), "\n\n").suffixed(SourceOriginFragment.unmapped(ExternBindings.appendix(module), "generated-extern-binding"));
                final content = assembleModule('// Generated by the reflaxe TypeScript target. Do not edit.\n\n', imports, helpers, body);
                saveModule(modulePath(module), content);
            }
        }
        for (module in ExternBindings.modules()) {
            // Modules whose declarations are all externs never enter
            // `parts`; their referenced names still import the module
            // path, so one binding file per such module completes the
            // tree. A referenced module with neither parts nor extern
            // bindings would leave a dangling import; that is an error.
            if (parts.exists(module)) {
                continue;
            }
            final bindings = ExternBindings.render(module);
            if (bindings.length == 0) {
                Context.error("module " + module + " is value-referenced but emits no declarations and holds no extern classes", Context.currentPos());
            }
            saveModule(modulePath(module), assembleModule('// Generated by the reflaxe TypeScript target. Do not edit.\n\n', bindings, "", SourceOriginFragment.plain("\n")));
        }
        final modulesFile = Context.definedValue("package-modules-file");
        if (modulesFile != null && modulesFile != "") {
            // Haxe module names for dependant bundles: file paths lose the
            // declaration case, so the compiler writes the manifest.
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
        final emitDir = RuntimeConfig.emitDir();
        if (emitDir != null && anyRuntimeUsed()) {
            // Resident modules compile through the normal pipeline and
            // append after the runtime source so runtime.ts stays one
            // self-contained file. The
            // table arrives as the compiled data-table field of
            // runtime.Graphemes. The generated runtime uses that field.
            final residentParts:Array<String> = [];
            for (resident in RuntimeResidents.MODULES) {
                final moduleParts = parts.get(resident);
                if (moduleParts != null && moduleParts.length > 0) {
                    residentParts.push(SourceOriginFragment.join(moduleParts, "\n\n").text);
                }
            }
            PackageArtifacts.saveTreeFile(output, RuntimeConfig.emitPath(emitDir, "runtime.ts"),
                StringTools.trim(TsRuntime.SOURCE)
                + "\n"
                + residentParts.join("\n\n")
                + "\n");
            if (anyRuntimeTestUsed()) {
                // The test entry holds the host-file-system writer; the
                // general entry stays free of node imports so a browser
                // can load it. Test residents
                // compile through the normal pipeline and append here,
                // the same self-contained shape as the general entry.
                final testResidentParts:Array<String> = [];
                for (resident in RuntimeResidents.TEST_MODULES) {
                    final moduleParts = parts.get(resident);
                    if (moduleParts != null && moduleParts.length > 0) {
                        testResidentParts.push(SourceOriginFragment.join(moduleParts, "\n\n").text);
                    }
                }
                PackageArtifacts.saveTreeFile(output, RuntimeConfig.emitPath(emitDir, "runtime/test.ts"),
                    StringTools.trim(TsRuntime.TEST_SOURCE)
                    + "\n"
                    + testResidentParts.join("\n\n")
                    + "\n");
            }
        }

        if (PackageShell.enabled()) {
            emitPackageShell();
        }
        if (PackageArtifacts.enabled()) {
            PackageArtifacts.requireShell();
            emitNpmArtifact(tsOutput);
        }
    }

    /**
        Writes package.json beside the generated tree (feature spec 24).
        The tree is TypeScript source, so the manifest carries the module
        type and a typescript devDependency for consumers that typecheck.
        The exports map exposes the emitted top-level entries through
        directory wildcards plus the runtime entry; test trees stay
        unexposed. The validity condition is a relative runtime import:
        a by-name import names a package coordinate no manifest can
        declare.
    **/
    function emitPackageShell():Void {
        final runtimeImport = RuntimeConfig.importName();
        if (anyRuntimeUsed() && runtimeImport != null && !TsImports.isRelativeSpecifier(runtimeImport)) {
            Context.error("package shell requires a relative runtime import: a by-name runtime import names a package the manifest cannot declare; pass runtime-import a relative specifier or package-shell none",
                Context.currentPos());
        }
        final license = PackageShell.license();
        final lines = [
            "{",
            '  "name": ${jsonString(PackageShell.name())},',
            '  "version": ${jsonString(PackageShell.version())},',
        ];
        if (license != null) {
            lines.push('  "license": ${jsonString(license)},');
        }
        lines.push('  "private": true,');
        lines.push('  "type": "module",');
        final exportLines = packageShellExports();
        if (exportLines.length > 0) {
            lines.push('  "exports": {');
            for (index in 0...exportLines.length) {
                final comma = index < exportLines.length - 1 ? "," : "";
                lines.push('    ${jsonString(exportLines[index].key)}: ${jsonString(exportLines[index].target)}${comma}');
            }
            lines.push("  },");
        }
        final dependencies = PackageShell.dependencies();
        if (dependencies.length > 0) {
            lines.push('  "dependencies": {');
            for (index in 0...dependencies.length) {
                final comma = index < dependencies.length - 1 ? "," : "";
                lines.push('    ${jsonString(dependencies[index].name)}: ${jsonString(PackageShell.dependencySpec(dependencies[index]))}${comma}');
            }
            lines.push("  },");
        }
        lines.push('  "devDependencies": {');
        lines.push('    "typescript": "^5.9.0"');
        lines.push('  }');
        lines.push("}");
        PackageArtifacts.saveTreeFile(output, "package.json", lines.join("\n") + "\n");
    }

    /**
        The exports entries of the manifest: one directory wildcard per
        emitted top-level package directory, one file entry per top-level
        file module, and the runtime entry when the compilation emitted a
        runtime. Test modules and residents are not business modules and
        stay unexposed. Keys sort so identical compilations emit
        identical bytes.
    **/
    function packageShellExports():Array<{key:String, target:String}> {
        final directories:Array<String> = [];
        final files:Array<String> = [];
        for (module in parts.keys()) {
            if (RuntimeResidents.isResident(module) || CompilationUnits.isTestModule(module)) {
                continue;
            }
            final segments = module.split(".");
            final topLevel = segments[0];
            final bucket = segments.length > 1 ? directories : files;
            if (bucket.indexOf(topLevel) < 0) {
                bucket.push(topLevel);
            }
        }
        final entries:Array<{key:String, target:String}> = [];
        for (directory in directories) {
            entries.push({key: './${directory}/*', target: './${directory}/*.ts'});
        }
        for (file in files) {
            entries.push({key: './${file}', target: './${file}.ts'});
        }
        final emitDir = RuntimeConfig.emitDir();
        if (anyRuntimeUsed() && emitDir != null) {
            entries.push({key: "./runtime", target: "./" + RuntimeConfig.emitPath(emitDir, "runtime.ts")});
        }
        entries.sort((a, b) -> Reflect.compare(a.key, b.key));
        return entries;
    }

    /**
        Packs the npm artifact (feature spec 25). The artifact manifest
        retargets the exports map of spec 24 at the compiled files: the
        source tree's manifest points consumers at `.ts`, while the
        tarball carries the `dist/` output of `package-tsc` and its
        manifest points at `.js` with a `types` condition. The manifest
        drops `private` (the tarball exists to travel through a
        registry) and the typescript devDependency (the artifact
        carries declarations, so consumers never typecheck it). The
        runtime test entry stays out of the compile set: it imports
        node:fs for the repository's test harness and has no role in an
        installed package.
    **/
    function emitNpmArtifact(outputDir:String):Void {
        final excluded:Array<String> = [];
        final emitDir = RuntimeConfig.emitDir();
        if (emitDir != null && anyRuntimeTestUsed()) {
            excluded.push(RuntimeConfig.emitPath(emitDir, "runtime/test.ts"));
        }
        PackageArtifacts.emitNpmTarGz(outputDir, npmArtifactManifest(), excluded);
    }

    /** The manifest packed into the npm tarball, aimed at `dist/`. */
    function npmArtifactManifest():String {
        final license = PackageShell.license();
        final lines = [
            "{",
            '  "name": ${jsonString(PackageShell.name())},',
            '  "version": ${jsonString(PackageShell.version())},',
        ];
        if (license != null) {
            lines.push('  "license": ${jsonString(license)},');
        }
        lines.push('  "type": "module",');
        lines.push('  "exports": {');
        final exportEntries = packageShellExports();
        for (index in 0...exportEntries.length) {
            // One target of the shape "./pack/*.ts" loses its "./"
            // prefix and ".ts" suffix and becomes the dist stem
            // "pack/*".
            final target = exportEntries[index].target;
            final stem = target.substring(2, target.length - 3);
            final comma = index < exportEntries.length - 1 ? "," : "";
            lines.push('    ${jsonString(exportEntries[index].key)}: {');
            lines.push('      "types": ${jsonString("./dist/" + stem + ".d.ts")},');
            lines.push('      "default": ${jsonString("./dist/" + stem + ".js")}');
            lines.push('    }' + comma);
        }
        final dependencies = PackageShell.dependencies();
        // A dependency list is the only field after the exports map; without
        // one the map is the last field and must not carry a trailing comma.
        lines.push(dependencies.length > 0 ? "  }," : "  }");
        if (dependencies.length > 0) {
            lines.push('  "dependencies": {');
            for (index in 0...dependencies.length) {
                final comma = index < dependencies.length - 1 ? "," : "";
                lines.push('    ${jsonString(dependencies[index].name)}: ${jsonString(PackageShell.dependencySpec(dependencies[index]))}${comma}');
            }
            lines.push("  }");
        }
        lines.push("}");
        return lines.join("\n") + "\n";
    }

    /** A JSON string literal with the two escapes a manifest value needs. */
    static function jsonString(value:String):String {
        final escaped = StringTools.replace(value, "\\", "\\\\");
        return '"' + StringTools.replace(escaped, '"', '\\"') + '"';
    }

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

    function contextFor(module:String):TsDecl {
        current = contexts.exists(module) ? contexts.get(module) : null;
        if (current == null) {
            current = new TsDecl(module);
            contexts.set(module, current);
            parts.set(module, []);
        }
        return current;
    }

    function assembleModule(header:String, imports:String, helpers:String, body:SourceOriginFragment):SourceOriginFragment {
        final pieces = [
            SourceOriginFragment.unmapped(header, "generated-header"),
            SourceOriginFragment.unmapped(imports, "generated-imports"),
            SourceOriginFragment.plain(imports.length > 0 ? "\n" : ""),
            SourceOriginFragment.unmapped(helpers, "generated-helper"),
            SourceOriginFragment.plain(helpers.length > 0 ? "\n" : ""),
            body,
            SourceOriginFragment.plain("\n")
        ];
        return SourceOriginFragment.join(pieces, "");
    }

    function saveModule(path:String, fragment:SourceOriginFragment):Void {
        PackageArtifacts.saveTreeFile(output, path, fragment.text);
        if (!Context.defined("ts-source-origins"))
            return;
        final entries:Array<SourceOriginSidecarEntry> = [];
        for (span in fragment.spans) {
            final start:SourceOriginSidecarPosition = positionAt(fragment.text, span.start);
            final end:SourceOriginSidecarPosition = positionAt(fragment.text, span.end);
            final generated:SourceOriginSidecarGenerated = {
                file: path,
                start: start,
                end: end
            };
            if (span.origin == null) {
                entries.push({
                    status: "unmapped",
                    generated: generated,
                    source: null,
                    reason: span.unmappedReason == null ? "no-source-lineage" : span.unmappedReason
                });
            } else {
                entries.push({
                    status: "mapped",
                    generated: generated,
                    reason: null,
                    source: {
                        occurrenceId: span.origin.occurrenceId,
                        file: span.origin.sourceFile,
                        start: span.origin.sourceStart,
                        end: span.origin.sourceEnd
                    }
                });
            }
        }
        final sidecar = {
            version: 1,
            coordinateUnit: "utf16-code-units",
            defaultResolution: "Unmapped",
            output: path,
            spans: entries
        };
        PackageArtifacts.saveTreeFile(output, path + ".origins.json", haxe.Json.stringify(sidecar, null, "\t") + "\n");
    }

    function positionAt(text:String, offset:Int):SourceOriginSidecarPosition {
        var line = 1;
        var column = 1;
        var consumed = 0;
        for (codePoint in new haxe.iterators.StringIteratorUnicode(text)) {
            if (consumed >= offset)
                break;
            final width = codePoint > 0xFFFF ? 2 : 1;
            if (codePoint == 10) {
                line++;
                column = 1;
            } else {
                column += width;
            }
            consumed += width;
        }
        return {line: line, column: column};
    }

    /**
        The compilation scope is the intercepted source roots: a
        declaration lowers when its position file lies under one of them,
        whatever its package. The output path mirrors the module path:
        `pack.Module` maps to `pack/Module.ts`.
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

    function modulePath(module:String):String {
        return module.split(".").join("/") + ".ts";
    }
}
#end

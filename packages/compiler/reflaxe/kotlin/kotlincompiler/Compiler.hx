package kotlincompiler;

#if (macro || reflaxe_runtime)
import AssetModules;
import haxe.macro.Context;
import haxe.macro.Type;
import CompilationUnits;
import PolicyQueries;
import TestApplicability;
import TestClassEntries;
import TestClassFlush;
import reflaxe.kotlin.KotlinTestMeta;
import reflaxe.BaseCompiler.BaseCompilerFileOutputType;
import reflaxe.PluginCompiler;
import reflaxe.ReflectCompiler;
import reflaxe.data.ClassFuncData;
import reflaxe.data.ClassVarData;
import reflaxe.data.EnumOptionData;
import EmitSink;

/**
    reflaxe plugin producing the Kotlin target of the translatable subset.

    Output layout is one file per Haxe module at the module's own path,
    plus runtime shims for the standard library on demand, all written
    through the framework's output manager so `-D kotlin-output=<dir>`
    controls placement.

    The compilation scope is the intercepted source roots: a declaration
    lowers when its position file lies under one of them, whatever its
    package.
**/
class Compiler extends PluginCompiler<Compiler> {
    /** Module path to declaration parts, in arrival order. */
    final parts:Map<String, Array<String>> = [];

    /** Module path to emission context. */
    final contexts:Map<String, KotlinDecl> = [];

    final state:KotlinEmissionState;

    var current:Null<KotlinDecl> = null;

    /** Set once the bypass probe line has been appended (test-only). */
    var bypassProbeEmitted = false;

    public static function use() {
        // The emitter runs during typing (expression lowering), well before
        // generateFilesManually(); activating here catches every record.
        if (Context.defined("kotlin_emit_origins"))
            EmitSink.activate();
        final compiler = new Compiler();
        haxe.macro.Context.onAfterTyping(ValueTypeSupport.validateModules);
        // Registered before the framework's own callback so the linkage
        // scan completes before any per-declaration lowering runs.
        haxe.macro.Context.onAfterTyping(compiler.preScan);
        // Emitter-synthesized references name support modules no
        // consumer source reaches: the stdlib/08 string-buffer fault
        // throws std.UStringException, the test host entry calls
        // Test.run, and non-concat float stringification routes through
        // runtime.TestCore. Typing them here keeps every build that
        // names a runtime package, including consumer builds whose
        // entry list omits them, able to emit them on demand; `keep`
        // alone cannot do this because it only protects an
        // already-typed module from DCE.
        Context.getType("std.UStringException");
        // The std.Fs lowering synthesizes std.FsException throws carrying an
        // std.FsError variant (stdlib/17) even when the consumer source
        // scope omits samples/. Force both through typing like the
        // string-buffer fault module above.
        Context.getType("std.FsException");
        Context.getType("std.FsError");
        // TestCore is a resident module: compiling it derives its
        // output package from `runtime-import`, and a build without
        // that define cannot compile it. Skip the forced typing there;
        // such a build has no way to reference the runtime package.
        if (RuntimeConfig.importName() != null) {
            Context.getType("runtime.TestCore");
            // runtime.StringTools backs the StringTools statics that have
            // no inline lowering (lpad, rpad, ltrim, rtrim, replace, ...).
            // The Kotlin target rewrites those calls at static REF time
            // into the runtime module, which Haxe never types from a
            // business reference, so force it here exactly like TestCore.
            Context.getType("runtime.StringTools");
            // Force the WHOLE resident set: a consumer build whose entry list omits
            // the `runtime.*` roots still reaches these through the std extern
            // interface. Forcing only TestCore and StringTools left
            // `runtime.UString` / `runtime.Graphemes` / `runtime.SortedTable`
            // absent, so such a consumer emitted references to declarations
            // that were never typed (tests/haxe/resident-consumer-closure,
            // variant a).
            for (resident in RuntimeResidents.MODULES)
                if (Context.getType(resident) == null)
                    throw 'kotlin resident module not typed: ' + resident;
            for (resident in RuntimeResidents.TEST_MODULES)
                if (Context.getType(resident) == null)
                    throw 'kotlin resident module not typed: ' + resident;
        }
        ReflectCompiler.AddCompiler(compiler, {
            fileOutputType: BaseCompilerFileOutputType.Manual,
            fileOutputExtension: ".kt",
            outputDirDefineName: "kotlin-output",
            unwrapTypedefs: false,
            normalizeEIE: false,
            preventRepeatVars: false,
            ignoreExterns: true,
        });
    }

    public function new() {
        super();
        state = new KotlinEmissionState();
    }

    // ------------------------------------------------------------------
    // Declarations
    // ------------------------------------------------------------------

    public function compileClassImpl(classType:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Null<String> {
        AssetModules.registerClass(classType);
        // Resident runtime modules sit under src/runtime, outside the
        // sample source roots, but compile through this same pipeline.
        final isResident = RuntimeResidents.isResident(classType.module);
        // Guaranteed std modules compile past the scope filter so a
        // consumer build can still write them; the write step drops the
        // file when generated output never referenced the module.
        final isGuaranteedStd = KotlinImports.isGuaranteedStdModule(classType.module);
        final inScope = inSourceScope(classType.pos);
        if (isGuaranteedStd && !inScope) {
            state.outOfScopeGuaranteedStd.set(classType.module, true);
        }
        final valueType = ValueTypeSupport.infoOfClass(classType);
        if (valueType != null) {
            if (!ValueTypeSupport.isValidAbstract(valueType.abstractType)) {
                return null;
            }
            StaticFunctionMarkers.validateAll(funcFields);
            StaticFunctionMarkers.validateAllVars(varFields);
            final decl = contextFor(classType.module);
            final result = decl.valueTypeDecl(classType, valueType, varFields, funcFields);
            parts.get(classType.module).push(result);
            return result;
        }
        if (classType.module == "std.Result" && classType.name == "ResultTools") {
            return null;
        }
        if (classType.isExtern || (!isResident && !isGuaranteedStd && !inScope)) {
            return null;
        }
        SealedVariantHelper.validateClass(classType);
        if (isSyntheticImpl(classType.name)) {
            // A synthetic abstract-implementation class emits only when a
            // generated reference names its statics (`Name_Impl_.field`):
            // a sub-type abstract whose non-inline static another module
            // calls needs the `_Impl_` companion to resolve (features/49).
            // Unreferenced synthetic impls (including fully-inline
            // integrated abstracts, whose calls inline before any reference
            // survives) stay dropped.
            if (!state.referencedImpls.exists(classType.module)) {
                return null;
            }
        } else if (!classType.isInterface && isInlineOnly(classType, varFields, funcFields)) {
            return null;
        }
        StaticFunctionMarkers.validateAll(funcFields);
        StaticFunctionMarkers.validateAllVars(varFields);

        var hasTestMethods = false;
        for (f in funcFields) {
            if (f.field.meta.has(":test")) {
                hasTestMethods = true;
                break;
            }
        }

        if (hasTestMethods) {
            final testOutput = Context.definedValue("kotlin-test-output");
            if (testOutput == null) {
                Context.error("kotlin-test-output define is required to emit tests", classType.pos);
            }

            final sortedFuncs = funcFields.copy();
            sortedFuncs.sort((a, b) -> Reflect.compare(Context.getPosInfos(a.field.pos).min, Context.getPosInfos(b.field.pos).min));

            final testFuncNames:Array<String> = [];
            var flushEntry:Null<String> = null;
            for (f in sortedFuncs) {
                if (TestClassFlush.isEntry(f)) {
                    // The conventional flush entry is not a test: it takes
                    // no id, and the generated runner calls it once the
                    // class's tests returned (feature spec 27).
                    TestClassFlush.validate(f, classType.name);
                    flushEntry = f.field.name;
                    continue;
                }
                if (!f.field.meta.has(":test")) {
                    continue;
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
                testFuncNames.push(f.field.name);
            }

            state.testClasses.set(classType.module, {
                cls: classType,
                funcs: testFuncNames,
                flush: flushEntry
            });
        }

        // The conventional class test entry of feature spec 19 belongs to a
        // class the @:test collection leaves out. A class that also carries
        // @:test functions reaches the runner through that collection, so
        // the entry there is a member the test-class lowering rejects; the
        // error names the two conventions in place of the member.
        for (f in funcFields) {
            if (!TestClassEntries.isEntry(f)) {
                continue;
            }
            if (hasTestMethods) {
                Context.error("class test entry " + classType.name + "." + TestClassEntries.ENTRY_NAME
                    + " belongs to a class with no @:test function", f.field.pos);
            }
            TestClassEntries.validate(f, classType.name);
            state.testEntryClasses.set(classType.module + "." + classType.name, {cls: classType, entry: f.field.name});
        }

        final decl = contextFor(classType.module);
        final result = decl.classDecl(classType, varFields, funcFields);
        if (result != null && result.length > 0) {
            parts.get(classType.module).push(result);
        }
        return result;
    }

    public function compileEnumImpl(enumType:EnumType, options:Array<EnumOptionData>):Null<String> {
        if (!inSourceScope(enumType.pos) || KotlinType.isStdResultEnum(enumType)) {
            return null;
        }
        SealedVariantHelper.validateEnum(enumType);
        if (state.payloadEnumOwners.exists(enumType.module)) {
            // Folded into its exception class as the sealed hierarchy.
            return null;
        }
        final decl = contextFor(enumType.module);
        final result = decl.enumDecl(enumType, options);
        if (result != null && result.length > 0) {
            parts.get(enumType.module).push(result);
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
        }
        return result;
    }

    public function compileExpressionImpl(e:TypedExpr, topLevel:Bool):Null<String> {
        final decl = current != null ? current : new KotlinDecl("eval", state);
        return topLevel ? decl.topLevelStatements(e) : decl.rawExpression(e);
    }

    // ------------------------------------------------------------------
    // Output
    // ------------------------------------------------------------------

    public override function generateFilesManually() {
        // Flush externalized asset files into the Gradle resources layout
        // (classpath root), so getResourceAsStream resolves the bare name.
        for (asset in AssetModules.pendingAssets()) {
            PackageArtifacts.saveTreeFile(output, "resources/" + asset.file, asset.content);
        }
        final modules = [];
        for (module in parts.keys())
            modules.push(module);
        modules.sort(Reflect.compare);
        CompilationUnits.dumpIfRequested(modules);

        final kotlinOutput = Context.definedValue("kotlin-output");
        final kotlinTestOutput = Context.definedValue("kotlin-test-output");

        for (module in modules) {
            if (PackageDependencies.provides(module)) {
                // Provided by a dependency artifact; the dependant resolves
                // the declarations by Kotlin package path.
                continue;
            }
            if (state.payloadEnumOwners.exists(module)) {
                // The enum declaration is folded into the sealed exception;
                // other declarations in the same module still need writing.
            }
            if (state.outOfScopeGuaranteedStd.exists(module) && !state.shimsUsed.exists(module)) {
                // A consumer build whose generated output never named
                // this guaranteed std module writes no file for it.
                continue;
            }
            if (RuntimeResidents.isResident(module)) {
                emitResidentModule(module);
                continue;
            }
            final decl = contexts.get(module);
            final imports = decl.renderImports();
            final body = assembleModuleBody(module, parts.get(module));
            final content = maybeAppendBypassProbe(imports + (imports.length > 0 ? "\n" : "") + body + "\n");

            if (isTestModule(module)) {
                final testFileRel = kotlinTestOutput + "/" + modulePath(module);
                final savePath = computeRelativePath(kotlinOutput, testFileRel);
                PackageArtifacts.saveTreeFile(output, savePath, content);
                writeOriginSidecar(savePath, content);
                removeDepartedTreeCopy(kotlinOutput, modulePath(module));
            } else {
                final savePath = modulePath(module);
                PackageArtifacts.saveTreeFile(output, savePath, content);
                writeOriginSidecar(savePath, content);
                removeDepartedTreeCopy(kotlinTestOutput, modulePath(module));
            }
        }

        emitShim("std.UStringRT", "UString.kt", KotlinRuntime.USTRING_SOURCE);
        // The test host below (emitTestHostShim) references FPHelper
        // unconditionally: KotlinRuntime.testSource imports it and its
        // assertion formatting calls FPHelper.formatFloat. A build that
        // uses the test extern but whose business code has no float still
        // needs the FPHelper shim, so register the transitive dependency
        // under the same extern usage condition the test host itself
        // gates on, before emitShim reads the usage flag.
        if (state.shimsUsed.exists(RuntimeResidents.externsOf("runtime.TestCore")[0])) {
            state.shimsUsed.set("haxe.io.FPHelper", true);
        }
        emitShim("haxe.io.FPHelper", "FPHelper.kt", KotlinRuntime.fpHelperSource());
        emitShim("haxe.io.BytesBuffer", "BytesBuffer.kt", KotlinRuntime.BYTES_BUFFER_SOURCE);
        emitShim("runtime.ListFill", "ListFill.kt", KotlinRuntime.LIST_FILL_SOURCE);
        emitShim("std.Console", "Console.kt", KotlinRuntime.CONSOLE_SOURCE);
        emitShim("std.Env", "Env.kt", KotlinRuntime.ENV_SOURCE);
        emitShim("std.Process", "Process.kt", KotlinRuntime.PROCESS_SOURCE);
        emitShim("std.Result", "BoringResult.kt", KotlinRuntime.RESULT_SOURCE);
        emitTestHostShim();
        // std.SortedMap and std.SortedSet no longer emit shims: the
        // sorted tables compile from the runtime.SortedTable resident,
        // gated through the extern usage flags these modules still set.

        if ((hasAnyKey(state.testClasses) || hasAnyKey(state.testEntryClasses)) && kotlinTestOutput != null) {
            generateTestHelper(kotlinTestOutput, kotlinOutput);
            generateTestMain(kotlinTestOutput, kotlinOutput);
            // Kotlin reserves the kotlin package for its own standard library,
            // so the emitted test annotation lives in the runtime's own package
            // instead; the coordinates are shared through KotlinTestMeta.
            final annotContent = KotlinTestMeta.annotationContent;
            final annotRel = kotlinTestOutput + "/tests/TestAnnotations.kt";
            final annotSave = computeRelativePath(kotlinOutput, annotRel);
            PackageArtifacts.saveTreeFile(output, annotSave, annotContent);
        }

        if (PackageShell.enabled()) {
            PackageArtifacts.saveTreeFile(output, "build.gradle.kts", packageManifest());
        }
        if (PackageArtifacts.enabled()) {
            PackageArtifacts.requireShell();
            PackageArtifacts.emitMaven(kotlinOutput);
        }
    }

    /**
        Reassembles a module's declaration parts, nesting file-private
        top-level classes into the module's primary type.

        Haxe file-private (module-private) classes share their name across
        modules, but Kotlin rejects same-named top-level `private` classes
        across files within one package: kotlinc reports redeclaration even
        for file-private top-levels. Lower each file-private top-level class
        into its module's primary type as a private nested class, which is the
        Kotlin idiom for a file-local helper and keeps the name private and
        distinct without altering other output. Only modules that contain
        file-private top-level classes are restructured; every other module is
        joined exactly as before.
    **/
    static function assembleModuleBody(module:String, moduleParts:Array<String>):String {
        final privateParts = [for (p in moduleParts) if (isFilePrivateClassPart(p)) p];
        if (privateParts.length == 0) {
            return moduleParts.join("\n\n");
        }
        final leaf = module.split(".").pop();
        var primaryIndex = -1;
        for (i in 0...moduleParts.length) {
            if (!isFilePrivateClassPart(moduleParts[i]) && isPrimaryTypePart(moduleParts[i], leaf)) {
                primaryIndex = i;
                break;
            }
        }
        if (primaryIndex < 0) {
            // No primary type to host the nesting; keep the current
            // top-level shape. This only hits modules made up solely of
            // file-private classes, which are not exercised here.
            return moduleParts.join("\n\n");
        }
        final indented = [for (p in privateParts) indentLines(p, 4)].join("\n");
        final out = [];
        for (i in 0...moduleParts.length) {
            final p = moduleParts[i];
            if (isFilePrivateClassPart(p)) {
                continue;
            }
            if (i == primaryIndex) {
                out.push(nestIntoPrimary(p, indented));
            } else {
                out.push(p);
            }
        }
        return out.join("\n\n");
    }

    static function isFilePrivateClassPart(part:String):Bool {
        return StringTools.startsWith(part, "private class ") || StringTools.startsWith(part, "private data class ");
    }

    static function isPrimaryTypePart(part:String, leaf:String):Bool {
        if (!StringTools.endsWith(StringTools.rtrim(part), "}")) {
            return false;
        }
        final firstLine = part.split("\n")[0];
        final headers = ["object ", "class ", "sealed class ", "sealed interface ", "interface ", "data class ", "final class ", "abstract class "];
        for (h in headers) {
            final candidate = h + leaf;
            if (StringTools.startsWith(firstLine, candidate)) {
                final rest = firstLine.substr(candidate.length);
                return rest.length == 0 || rest.charAt(0) == " " || rest.charAt(0) == "{" || rest.charAt(0) == "<" || rest.charAt(0) == "(";
            }
        }
        return false;
    }

    static function indentLines(part:String, indent:Int):String {
        final pad = StringTools.rpad("", " ", indent);
        return [for (line in part.split("\n")) pad + line].join("\n");
    }

    static function nestIntoPrimary(primaryPart:String, nested:String):String {
        final head = StringTools.rtrim(primaryPart);
        final body = head.substr(0, head.length - 1);
        return body + nested + "\n}";
    }

    /**
        The build manifest of the generated tree (feature spec 24). A
        plain JVM module: the main source set points at the output
        directory and the stdlib arrives with the plugin. Including the
        module in a build is a settings configuration for the consumer
        side; this file compiles inside any Gradle build that includes
        it. `package-license` has no field to fill in a build script, so
        the define is not read.
    **/
    function packageManifest():String {
        final lines = [
            "// Generated by the reflaxe Kotlin target. Do not edit.",
            "plugins {",
            '    kotlin(\"jvm\") version \"2.4.10\"',
            "}",
            "",
            "repositories {",
            "    mavenCentral()",
            "}"
        ];
        final dependencies = PackageShell.dependencies();
        if (dependencies.length > 0) {
            lines.push("");
            lines.push("dependencies {");
            for (dependency in dependencies) {
                if (dependency.group == "") {
                    Context.error("kotlin dependency " + dependency.name + " needs mavenGroup in its package block", Context.currentPos());
                }
                lines.push("    implementation(\"" + dependency.group + ":" + dependency.name + ":" + dependency.version + "\")");
            }
            lines.push("}");
        }
        lines.push("");
        lines.push("sourceSets {");
        lines.push("    main {");
        lines.push("        kotlin.srcDir(\".\")");
        lines.push("        resources.srcDir(\"resources\")");
        lines.push("    }");
        lines.push("}");
        return lines.join("\n") + "\n";
    }
    function generateTestHelper(kotlinTestOutput:String, kotlinOutput:String):Void {
        final runtimePackage = RuntimeConfig.requireImportName("TestHelper");
        // The floating-point overloads follow the module real of the
        // compilation (feature spec 23); Test.formatFloat switches with
        // the same target.
        final real = FloatPrecision.isF32() ? "Float" : "Double";
        final lines = [
            "package tests",
            "",
            "import " + runtimePackage + ".test.Test",
            "",
            "object TestHelper {",
            "    fun equalsValue(a: Boolean, b: Boolean): Boolean = a == b",
            "    fun formatValue(v: Boolean): String = if (v) \"true\" else \"false\"",
            "    fun assertEquals(expected: Boolean, actual: Boolean, message: String? = null) {",
            "        if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual))",
            "    }",
            "",
            "    fun equalsValue(a: Int, b: Int): Boolean = a == b",
            "    fun formatValue(v: Int): String = v.toString()",
            "    fun assertEquals(expected: Int, actual: Int, message: String? = null) {",
            "        if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual))",
            "    }",
            "",
            '    fun equalsValue(a: ${real}, b: ${real}): Boolean = a == b',
            '    fun formatValue(v: ${real}): String = Test.formatFloat(v)',
            '    fun assertEquals(expected: ${real}, actual: ${real}, message: String? = null) {',
            "        if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual))",
            "    }",
            "",
            "    fun equalsValue(a: String?, b: String?): Boolean = a == b",
            "    fun formatValue(v: String?): String = if (v == null) \"null\" else \"\\\"\" + Test.escapeJson(v) + \"\\\"\"",
            "    fun assertEquals(expected: String?, actual: String?, message: String? = null) {",
            "        if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual))",
            "    }",
            "",
            "    fun equalsValue(a: ByteArray, b: ByteArray): Boolean = a.contentEquals(b)",
            "    fun formatValue(v: ByteArray): String = Test.formatBytes(v)",
            "    fun assertEquals(expected: ByteArray, actual: ByteArray, message: String? = null) {",
            "        if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual))",
            "    }"
        ];

        final dummyDecl = new KotlinDecl("tests", state);
        final dummyImports = new KotlinImports("tests", state);
        final types = new KotlinType(dummyImports, state);

        final sortedKeys = [for (k in state.testReachableTypes.keys()) k];
        sortedKeys.sort(Reflect.compare);

        final emittedListHelpers:Map<String, Bool> = [];
        for (k in sortedKeys) {
            final t = state.testReachableTypes.get(k);
            switch (t) {
                case TInst(c, params) if (c.get().name == "Array"):
                    final elemType = params[0];
                    final elemTypeStr = qualifiedType(elemType);
                    final safeName = elemTypeStr.split(".").join("_").split("<").join("_").split(">").join("_");
                    if (!emittedListHelpers.exists(safeName)) {
                        emittedListHelpers.set(safeName, true);
                        lines.push("");
                        lines.push('    @JvmName("equalsValue_list_$safeName")');
                        lines.push('    fun equalsValue(a: List<$elemTypeStr>?, b: List<$elemTypeStr>?): Boolean = if (a == null || b == null) a == b else a.size == b.size && a.indices.all { equalsValue(a[it], b[it]) }');
                        lines.push('    @JvmName("formatValue_list_$safeName")');
                        lines.push('    fun formatValue(v: List<$elemTypeStr>?): String = if (v == null) "null" else "[" + v.map { formatValue(it) }.joinToString(", ") + "]"');
                        lines.push('    @JvmName("assertEquals_list_$safeName")');
                        lines.push('    fun assertEquals(expected: List<$elemTypeStr>?, actual: List<$elemTypeStr>?, message: String? = null) { if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual)) }');
                    }
                case TAbstract(a, params) if (a.get().name == "ReadOnlyArray"
                    || (a.get().pack.join(".") == "std" && a.get().name == "ReadOnlyArray")):
                    final elemType = params[0];
                    final elemTypeStr = qualifiedType(elemType);
                    final safeName = elemTypeStr.split(".").join("_").split("<").join("_").split(">").join("_");
                    if (!emittedListHelpers.exists(safeName)) {
                        emittedListHelpers.set(safeName, true);
                        lines.push("");
                        lines.push('    @JvmName("equalsValue_list_$safeName")');
                        lines.push('    fun equalsValue(a: List<$elemTypeStr>?, b: List<$elemTypeStr>?): Boolean = if (a == null || b == null) a == b else a.size == b.size && a.indices.all { equalsValue(a[it], b[it]) }');
                        lines.push('    @JvmName("formatValue_list_$safeName")');
                        lines.push('    fun formatValue(v: List<$elemTypeStr>?): String = if (v == null) "null" else "[" + v.map { formatValue(it) }.joinToString(", ") + "]"');
                        lines.push('    @JvmName("assertEquals_list_$safeName")');
                        lines.push('    fun assertEquals(expected: List<$elemTypeStr>?, actual: List<$elemTypeStr>?, message: String? = null) { if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual)) }');
                    }
                case TType(def, _):
                    final d = def.get();
                    switch (d.type) {
                        case TAnonymous(anonRef):
                            final typeName = d.pack.concat([d.name]).join(".");
                            final fields = anonRef.get().fields.copy();
                            fields.sort((x, y) -> Reflect.compare(Context.getPosInfos(x.pos).min, Context.getPosInfos(y.pos).min));
                            final eqChecks = [for (f in fields) 'equalsValue(a.${f.name}, b.${f.name})'].join(" && ");
                            final fmtFields = [for (f in fields) '"' + f.name + ': " + formatValue(v.' + f.name + ')'].join(' + ", " + ');
                            lines.push("");
                            lines.push('    fun equalsValue(a: $typeName, b: $typeName): Boolean = ' + (eqChecks.length > 0 ? eqChecks : "true"));
                            lines.push('    fun formatValue(v: $typeName): String = "{" + ' + (fmtFields.length > 0 ? fmtFields : '""') + ' + "}"');
                            lines.push('    fun assertEquals(expected: $typeName, actual: $typeName, message: String? = null) { if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual)) }');
                        case _:
                    }
                case TEnum(e, _):
                    final en = e.get();
                    final owner = state.payloadEnumOwners.get(en.module);
                    final typeName = owner != null ? en.pack.concat([owner]).join(".") : en.pack.concat([en.name]).join(".");
                    lines.push("");
                    lines.push('    fun equalsValue(a: $typeName?, b: $typeName?): Boolean = a == b');
                    final isValueEnum = PolicyQueries.isValueEnum(en);
                    final arms = [];
                    for (opt in en.constructs) {
                        switch (Context.follow(opt.type)) {
                            case TFun(args, _):
                                final argFmts = [for (arg in args) 'formatValue(v.' + arg.name + ')'].join(' + ", " + ');
                                arms.push('            is $typeName.${opt.name} -> "${opt.name}(" + $argFmts + ")"');
                            case _:
                                final prefix = isValueEnum ? "" : "is ";
                                arms.push('            $prefix$typeName.${opt.name} -> "${opt.name}"');
                        }
                    }
                    lines.push('    fun formatValue(v: $typeName?): String = if (v == null) "null" else when(v) {\n' + arms.join("\n") + '\n    }');
                    lines.push('    fun assertEquals(expected: $typeName?, actual: $typeName?, message: String? = null) { if (!equalsValue(expected, actual)) Test.reportFailure(message, formatValue(expected), formatValue(actual)) }');
                case _:
            }
        }
        lines.push("}");
        lines.push("");

        final helperRel = kotlinTestOutput + "/tests/TestHelper.kt";
        final savePath = computeRelativePath(kotlinOutput, helperRel);
        PackageArtifacts.saveTreeFile(output, savePath, lines.join("\n"));
    }

    function qualifiedType(t:Type):String {
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                final path = abs.pack.concat([abs.name]).join(".");
                switch (path) {
                    case "Int": "Int";
                    case "Float": FloatPrecision.isF32() ? "Float" : "Double";
                    case "Bool": "Boolean";
                    case "std.ReadOnlyArray": "List<" + qualifiedType(params[0]) + ">";
                    case _: abs.name;
                }
            case TInst(c, params):
                final cls = c.get();
                if (cls.name == "String") "String"; else if (cls.name == "Array") "List<" + qualifiedType(params[0]) + ">"; else if (cls.name == "Bytes"
                    || (cls.pack.join(".") == "haxe.io" && cls.name == "Bytes")) "ByteArray"; else cls.pack.concat([cls.name]).join(".");
            case TType(def, params):
                final d = def.get();
                d.pack.concat([d.name]).join(".");
            case TEnum(e, params):
                final en = e.get();
                final owner = state.payloadEnumOwners.get(en.module);
                owner != null ? en.pack.concat([owner]).join(".") : en.pack.concat([en.name]).join(".");
            case _: "Unit";
        };
    }

    /**
        Whether a module belongs to the test source root: it holds a class the
        @:test collection reached, or a class that declares the conventional
        class test entry (feature spec 19). Both are test code, so both write
        into the test root and stay out of the shipping tree.
    **/
    function isTestModule(module:String):Bool {
        return CompilationUnits.isTestModule(module) || isTestSupportModule(module);
    }

    /**
        Test support by construction (feature spec 19): a module whose leaf
        name ends in TestSupport, or whose package carries a test segment, is
        support code for the test tree even when the reference closure cannot
        see it. A support cluster that references itself keeps every member in
        main under the single-pass closure, because each member still sees
        another member as a main referencer; the construction rule lets the
        Kotlin tree place the whole cluster in the test root, so JVM-only host
        calls in test support never enter the shipping source set. This is the
        Kotlin counterpart of the Rust target's _test_support leaf rule
        (feature spec 19, Rust section).
    **/
    static function isTestSupportModule(module:String):Bool {
        final segments = module.split(".");
        if (segments.length == 0) {
            return false;
        }
        if (StringTools.endsWith(segments[segments.length - 1], "TestSupport")) {
            return true;
        }
        for (i in 0...(segments.length - 1)) {
            if (segments[i] == "test") {
                return true;
            }
        }
        return false;
    }

    function generateTestMain(kotlinTestOutput:String, kotlinOutput:String):Void {
        final lines:Array<String> = [];
        final withArgs = state.processArgsReferenced;
        if (withArgs) {
            // std.Process.args is referenced: the entry takes the program
            // arguments and stores them for the lowered calls (stdlib/17).
            final runtimePackage = RuntimeConfig.requireImportName("module std.Process");
            state.shimsUsed.set("std.Process", true);
            lines.push("import " + runtimePackage + ".Process");
            lines.push("");
            lines.push("fun main(args: Array<String>) {");
            lines.push("    Process.storeArgs(args)");
        } else {
            lines.push("fun main() {");
        }
        lines.push("    var hasFailure = false");
        var idx = 0;
        for (module in state.testClasses.keys()) {
            final data = state.testClasses.get(module);
            final varName = "t" + idx;
            final className = data.cls.pack.concat([data.cls.name]).join(".");
            lines.push('    val $varName = ${className}()');
            for (func in data.funcs) {
                lines.push('    try { $varName.$func() } catch (t: Throwable) { hasFailure = true }');
            }
            final flushEntry = data.flush;
            if (flushEntry != null) {
                // The class carries the conventional flush entry (feature
                // spec 27). It runs on the instance the runner already
                // holds, after every test of the class returned, and a
                // throwing write fails the run like a throwing test.
                lines.push('    try { $varName.$flushEntry() } catch (t: Throwable) { hasFailure = true }');
            }
            idx++;
        }
        // The conventional class test entry (feature spec 19): the class
        // runs from the consumer's own runner, and this collection holds no
        // id for it. The call takes no instance, because the entry is a
        // static member of a class the @:test collection leaves out.
        for (key in state.testEntryClasses.keys()) {
            final record = state.testEntryClasses.get(key);
            final entryClass = record.cls.pack.concat([record.cls.name]).join(".");
            lines.push('    try { ' + entryClass + '.' + record.entry + '() } catch (t: Throwable) { hasFailure = true }');
        }
        lines.push('    if (hasFailure) {');
        lines.push('        kotlin.system.exitProcess(1)');
        lines.push('    }');
        lines.push("}");
        lines.push("");

        final mainRel = kotlinTestOutput + "/TestMain.kt";
        final savePath = computeRelativePath(kotlinOutput, mainRel);
        PackageArtifacts.saveTreeFile(output, savePath, lines.join("\n"));
    }

    /**
        Writes a used shim into the runtime-emit directory under the
        configured runtime package. Bring-your-own mode writes nothing;
        the references already point at the consumer's package.
    **/
    function emitShim(module:String, fileName:String, source:String, subPackage:String = "", intoTestRoot:Bool = false):Void {
        if (!state.shimsUsed.exists(module)) {
            return;
        }
        final dir = RuntimeConfig.emitDir();
        if (dir == null) {
            return;
        }
        final runtimePackage = RuntimeConfig.requireImportName("module " + module);
        // A subPackage writes the file in a nested package directory; the
        // test entry uses this so the general entry stays browser-loadable.
        final pkg = subPackage.length > 0 ? runtimePackage + "." + subPackage : runtimePackage;
        final path = RuntimeConfig.emitPath(dir, fileName);
        final content = "package " + pkg + "\n\n" + StringTools.trim(source) + "\n";
        final testOutput = Context.definedValue("kotlin-test-output");
        final mainOutput = Context.definedValue("kotlin-output");
        if (intoTestRoot && testOutput != null && mainOutput != null) {
            // A host file that only the test tree instantiates belongs beside
            // the tests: it may name JVM-only APIs, and the shipping source
            // set is compiled for every Kotlin platform.
            final testPath = testOutput + "/" + path;
            PackageArtifacts.saveTreeFile(output, computeRelativePath(mainOutput, testPath), content);
            return;
        }
        PackageArtifacts.saveTreeFile(output, path, content);
    }

    /**
        Writes the test host entry beside the test runtime. The host
        source names the runtime package, so rendering it requires the
        runtime-import define; call-site arguments render eagerly, so
        the call itself gates on the test extern usage flag and a build
        that never references the test extern compiles without it.
    **/
    function emitTestHostShim():Void {
        final externModule = RuntimeResidents.externsOf("runtime.TestCore")[0];
        if (!state.shimsUsed.exists(externModule)) {
            return;
        }
        // The host reads the runner's result path and appends to its result
        // file, so it is test-only. It writes into the test root when one is
        // configured; a shipping source set compiled for every Kotlin
        // platform cannot carry java.io.
        emitShim(externModule, "test/Test.kt", KotlinRuntime.testSource(state.shimsUsed.exists("std.Result")), "test", true);
    }

    /**
        Writes one resident runtime module (RuntimeResidents) into the
        runtime-emit directory. The module compiled through the normal
        typed pipeline like a business module; only its destination and
        package differ. Emission follows the extern's usage flag so
        unreferenced residents write nothing, matching the shims.
    **/
    function emitResidentModule(module:String):Void {
        var externUsed = false;
        for (externModule in RuntimeResidents.externsOf(module)) {
            if (state.shimsUsed.exists(externModule)) {
                externUsed = true;
                break;
            }
        }
        if (!externUsed) {
            return;
        }
        final dir = RuntimeConfig.emitDir();
        if (dir == null) {
            return;
        }
        final decl = contexts.get(module);
        final moduleParts = parts.get(module);
        if (decl == null || moduleParts == null || moduleParts.length == 0) {
            return;
        }
        final imports = decl.renderImports();
        final body = moduleParts.join("\n\n");
        final segments = module.split(".");
        // Test residents emit beside the test host entry in the test
        // subpackage; general residents emit at the runtime root.
        final leaf = segments[segments.length - 1] + ".kt";
        final fileName = RuntimeResidents.isTestResident(module) ? "test/" + leaf : leaf;
        final content = imports + (imports.length > 0 ? "\n" : "") + body + "\n";
        final path = RuntimeConfig.emitPath(dir, fileName);
        final testOutput = Context.definedValue("kotlin-test-output");
        final mainOutput = Context.definedValue("kotlin-output");
        if (RuntimeResidents.isTestResident(module) && testOutput != null && mainOutput != null) {
            // A test resident backs the test host and no shipping module
            // references it, so it writes into the test root beside the host.
            // The shipping source set is compiled for every Kotlin platform,
            // and the resident's host edge is JVM-shaped.
            PackageArtifacts.saveTreeFile(output, computeRelativePath(mainOutput, testOutput + "/" + path), content);
            return;
        }
        PackageArtifacts.saveTreeFile(output, path, content);
        writeOriginSidecar(path, content);
    }

    public static function computeRelativePath(fromDir:String, toFile:String):String {
        final fromParts = fromDir.split("/").filter(p -> p.length > 0 && p != ".");
        final toParts = toFile.split("/").filter(p -> p.length > 0 && p != ".");
        var shared = 0;
        while (shared < fromParts.length && shared < toParts.length && fromParts[shared] == toParts[shared]) {
            shared += 1;
        }
        final parts:Array<String> = [];
        for (i in 0...(fromParts.length - shared)) {
            parts.push("..");
        }
        for (i in shared...toParts.length) {
            parts.push(toParts[i]);
        }
        final res = parts.join("/");
        return StringTools.startsWith(res, ".") ? res : "./" + res;
    }

    static function hasAnyKey(map:Map<String, Dynamic>):Bool {
        for (_ in map.keys()) {
            return true;
        }
        return false;
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    /**
        Walks every typed module once, before per-declaration lowering,
        recording the exception-payload linkage of the sealed fold. The
        scan runs ahead of the lowering pass so the linkage is visible
        whatever order the typer hands declarations over in.
    **/
    function preScan(mtypes:Array<haxe.macro.Type.ModuleType>):Void {
        KotlinAccessGrants.collect(mtypes);
        CompilationUnits.registerFromModuleTypes(mtypes, true);
        for (mt in mtypes) {
            switch (mt) {
                case TClassDecl(c):
                    final cls = c.get();
                    // Guaranteed std modules register their payload fold
                    // in consumer builds too; the throw lowering reads
                    // the linkage in `exceptionPayloads`.
                    if (cls.isExtern
                        || isSyntheticImpl(cls.name)
                        || (!inSourceScope(cls.pos) && !KotlinImports.isGuaranteedStdModule(cls.module))) {
                        continue;
                    }
                    if (KotlinDecl.isExceptionSubclass(cls)) {
                        final ctor = cls.constructor != null ? cls.constructor.get() : null;
                        if (ctor != null) {
                            switch (ctor.type) {
                                case TFun(args, _):
                                    for (a in args) {
                                        switch (a.t) {
                                            case TEnum(e, _):
                                                final payload = e.get();
                                                state.payloadEnumOwners.set(payload.module, cls.name);
                                                state.exceptionPayloads.set(cls.module, payload.module);
                                            case _:
                                        }
                                    }
                                case _:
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
                            final sig = KotlinDecl.structureSignature(anon);
                            final existing = state.structTypedefs.get(sig);
                            if (existing != null && (existing.name != d.name || existing.module != d.module)) {
                                Context.error("typedefs " + existing.name + " and " + d.name + " share one anonymous structure shape", d.pos);
                            }
                            state.structTypedefs.set(sig, {module: d.module, name: d.name});
                        case _:
                    }
                case _:
            }
        }
    }

    function contextFor(module:String):KotlinDecl {
        EmitSink.setCurrentModule(module);
        current = contexts.exists(module) ? contexts.get(module) : null;
        if (current == null) {
            current = new KotlinDecl(module, state);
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

    function modulePath(module:String):String {
        return module.split(".").join("/") + ".kt";
    }

    /**
        A module belongs to exactly one tree. The unit decision above routes
        it, and the tree it left keeps no copy: output trees are reused
        across runs, and a module whose unit changed (a `@:mainOnly` added to
        the types only test code references) would otherwise stay in both
        trees, so a consumer that compiles the main output together with the
        test root reports a redeclaration for every type the file declares.
    **/
    function removeDepartedTreeCopy(tree:Null<String>, path:String):Void {
        if (tree == null) {
            return;
        }
        final stale = tree + "/" + path;
        for (candidate in [stale, stale + ".emit-origin.json"]) {
            if (sys.FileSystem.exists(candidate) && !sys.FileSystem.isDirectory(candidate)) {
                sys.FileSystem.deleteFile(candidate);
            }
        }
    }

    /** Test-only invariant-checker positive control: when
        kotlin_coerce_bypass_probe is defined, append one top-level !!
        expression emitted OUTSIDE KotlinCoerce.coerce (so it has no
        CoerceEvent) to the first saved module; the checker must then
        flag it and report its emission call stack. */
    function maybeAppendBypassProbe(content:String):String {
        #if kotlin_coerce_bypass_probe
        if (bypassProbeEmitted)
            return content;
        bypassProbeEmitted = true;
        final line = "internal val __coerce_bypass_probe__: Int = (0 as Int?)!!";
        EmitSink.record("BYPASS_PROBE", null, line);
        return content + line + "\n";
        #else
        return content;
        #end
    }

    /** Writes the emit-origin sidecar for a saved module when the define is active. */
    function writeOriginSidecar(savePath:String, content:String):Void {
        if (!Context.defined("kotlin_emit_origins"))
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

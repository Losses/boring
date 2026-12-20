package tscompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import CompilationUnits;

/**
    Collects the module references one generated file needs, splitting
    value references (constructors, static calls) from type-only
    references so every emitted file imports exactly what it uses.

    References resolve per Haxe MODULE. A module holding
    several types is one sibling file, and references from inside that
    module to itself are skipped.
**/
class TsImports {
    public final selfModule:String;

    public final selfResident:Bool;

    final valueNames:Map<String, Map<String, Bool>> = [];
    final typeNames:Map<String, Map<String, Bool>> = [];
    final aliases:Map<String, Map<String, String>> = [];
    final localNames:Map<String, Bool> = [];
    // Modules the speculative pre-walk saw. They inform alias decisions
    // but never render an import line; real imports register at emission.
    final observedNames:Map<String, Map<String, Bool>> = [];
    final runtimeNames:Map<String, Bool> = [];
    final runtimeTestNames:Map<String, Bool> = [];

    public function new(selfModule:String) {
        this.selfModule = selfModule;
        this.selfResident = RuntimeResidents.isResident(selfModule);
    }

    public function value(moduleBase:String, name:String):Void {
        add(valueNames, moduleBase, name);
    }

    /** Records a module-file function reference without importing private declarations. */
    public function functionRef(moduleBase:String, name:String, isPublic:Bool):String {
        if (isPublic) {
            value(moduleBase, name);
        }
        return name;
    }

    public function type(moduleBase:String, name:String):Void {
        add(typeNames, moduleBase, name);
    }

    public function reserveAlias(moduleBase:String, name:String):Void {
        if (moduleBase == selfModule) return;
        if (!aliases.exists(moduleBase)) aliases.set(moduleBase, []);
        final names = aliases.get(moduleBase);
        if (names != null) names.set(name, collisionAlias(moduleBase, name));
    }

    /**
        Records one name this file declares itself. An imported symbol that
        shares its short name with a local declaration must bind under an
        alias, because the import block renders after every body and the
        bodies must already use the aliased spelling.
    **/
    public function declareLocal(name:String):Void {
        localNames.set(name, true);
    }

    /** Records one module reference the speculative pre-walk found. **/
    public function observeType(moduleBase:String, name:String):Void {
        if (moduleBase == selfModule) return;
        if (!observedNames.exists(moduleBase)) observedNames.set(moduleBase, []);
        final names = observedNames.get(moduleBase);
        if (names != null) names.set(name, true);
    }


    public function typeName(moduleBase:String, name:String):String {
        type(moduleBase, name);
        return localName(moduleBase, name);
    }

    public function valueName(moduleBase:String, name:String):String {
        value(moduleBase, name);
        return localName(moduleBase, name);
    }

    function localName(moduleBase:String, name:String):String {
        if (moduleBase == selfModule) return name;
        final names = aliases.get(moduleBase);
        final reserved = names != null ? names.get(name) : null;
        if (reserved != null) return reserved;
        // A short name binds ambiguous when this file imports it from more
        // than one module or declares it locally. Both facts stay stable
        // across emission order for the pre-registered field types, and
        // the alias spelling is a pure function of the module path, so the
        // emitted references and the rendered bindings always agree.
        if (localNames.exists(name) || collidingModules(name) > 1) return collisionAlias(moduleBase, name);
        return name;
    }

    function collidingModules(name:String):Int {
        final modules:Map<String, Bool> = [];
        for (module in valueNames.keys()) {
            final values = valueNames.get(module);
            if (values != null && values.exists(name)) modules.set(module, true);
        }
        for (module in typeNames.keys()) {
            final types = typeNames.get(module);
            if (types != null && types.exists(name)) modules.set(module, true);
        }
        for (module in observedNames.keys()) {
            final observed = observedNames.get(module);
            if (observed != null && observed.exists(name)) modules.set(module, true);
        }
        var count = 0;
        for (_ in modules.keys()) count++;
        return count;
    }

    function collisionAlias(moduleBase:String, name:String):String {
        // Segment lengths keep distinct module paths distinct after joining.
        return name + "_" + [for (part in moduleBase.split(".")) part.length + "_" + part].join("_");
    }

    /**
        Renders the named bindings of one module's import statement. A name
        referenced only through a type position binds with the inline
        `type` modifier, so the emitted tree erases it before the target
        runtime resolves module exports: an interface or typedef has no
        runtime binding, and a value import of one throws
        "does not provide an export named" under Node ESM. A name also
        referenced as a value stays a plain binding, because it is read at
        runtime.
    **/
    function importedNames(moduleBase:String, names:Array<String>):String {
        final types = typeNames.get(moduleBase);
        final values = valueNames.get(moduleBase);
        return [for (name in names) {
            final local = localName(moduleBase, name);
            final binding = name == local ? name : name + " as " + local;
            final typeOnly = types != null && types.exists(name) && (values == null || !values.exists(name));
            typeOnly ? "type " + binding : binding;
        }].join(", ");
    }

    /**
        Records a runtime-symbol reference. The specifier comes from the
        runtime-import define; an unset define is an error here because
        the import statement cannot be written without it.
    **/
    public function runtime(name:String):Void {
        if (selfResident) {
            // Resident modules append into runtime.ts itself; a
            // runtime reference from one resolves in the same file.
            return;
        }
        RuntimeConfig.requireImportName("symbol " + name);
        runtimeNames.set(name, true);
    }

    /**
        Records a reference to a runtime symbol of the test entry. The
        test entry lives at the `/test` subpath of the runtime import
        name; the same define guards it.
    **/
    public function runtimeTest(name:String):Void {
        RuntimeConfig.requireImportName("test symbol " + name);
        runtimeTestNames.set(name, true);
    }

    /** Whether any runtime symbol was referenced from this module. */
    public function usesRuntime():Bool {
        return hasAnyKey(runtimeNames) || hasAnyKey(runtimeTestNames);
    }

    /** Whether any test-entry runtime symbol was referenced. */
    public function usesRuntimeTest():Bool {
        return hasAnyKey(runtimeTestNames);
    }

    /**
        Modules under `std.` that the runtime package provides. Every other
        std module is a compiled file and imports like any other module.
    **/
    /** Modules whose declarations are synthesized as target support. */
    static final GUARANTEED_STD_MODULES:Map<String, Bool> = [
        "std.UStringException" => true,
        "std.UStringFault" => true,
        "std.FsException" => true,
        "std.FsError" => true,
    ];

    public static function isGuaranteedStdModule(module:String):Bool {
        return GUARANTEED_STD_MODULES.exists(module);
    }

    static final runtimeProvidedModules:Map<String, Bool> = [
        "std.Functional" => true,
        "std.ReadOnlyArray" => true,
        "std.Result" => true,
        "std.SortedMap" => true,
        "std.SortedMapBuilder" => true,
        "std.SortedSet" => true,
        "std.SortedSetBuilder" => true,
        "std.StringBuf" => true,
        "std.UString" => true,
        "std.UStringRT" => true,
        "std.Graphemes" => true,
    ];

    function add(into:Map<String, Map<String, Bool>>, module:String, name:String):Void {
        if (!selfResident && RuntimeResidents.isResident(module)) {
            // A business module may name a resident module directly. Its
            // declarations live in the single runtime entry and the
            // importing business file uses the runtime binding path.
            // Both value and type references must route there: omitting
            // the type reference leaves generic inference at `unknown`.
            runtime(name);
            return;
        }
        if (module == selfModule) {
            // A same-module extern (e.g. a private @:jsRequire class used
            // by a sibling in the same file) needs its binding appended to
            // this module's own file. The early return below would drop the
            // note and leave the reference name unbound.
            if (into == valueNames) {
                ExternBindings.note(module, name);
            }
            return;
        }
        if (module == "Math" || module == "String" || module == "Std" || module == "haxe.Int64" || module == "haxe.Exception" || module == "haxe.io.Bytes"
            || runtimeProvidedModules.exists(module)) {
            return;
        }
        if (selfResident) {
            if (RuntimeResidents.isResident(module)) {
                // Fellow residents append into the same runtime.ts.
                return;
            }
            Context.error("resident runtime module "
                + selfModule
                + " references "
                + module
                + "; the runtime package must not depend on generated business modules",
                Context.currentPos());
        }
        if (!into.exists(module)) {
            into.set(module, []);
        }
        final names = into.get(module);
        if (names != null) {
            names.set(name, true);
        }
        if (into == valueNames) {
            // Value imports are the ones needing a runtime binding when
            // the target module holds only externs; the writer consults
            // the registry (ExternBindings).
            ExternBindings.note(module, name);
        }
    }

    /**
        Module-path-relative specifier: same-package modules resolve as
        siblings and other packages walk up and down. The runtime module
        is not a module path: its specifier is the configured
        runtime-import name, rendered verbatim.
    **/
    static function relativeModule(from:String, to:String):String {
        final fromSegments = from.split(".");
        final toSegments = to.split(".");
        final toName = toSegments[toSegments.length - 1];
        final fromDir = fromSegments.slice(0, fromSegments.length - 1);
        final toDir = toSegments.slice(0, toSegments.length - 1);
        var shared = 0;
        while (shared < fromDir.length && shared < toDir.length && fromDir[shared] == toDir[shared]) {
            shared += 1;
        }
        final parts:Array<String> = [];
        for (i in 0...(fromDir.length - shared)) {
            parts.push("..");
        }
        for (i in shared...toDir.length) {
            parts.push(toDir[i]);
        }
        parts.push(toName);
        return "./" + parts.join("/");
    }

    /**
        Renders the import block for the file at the emitting module's own
        path, relative to the sibling modules and the runtime module at
        the output root. Import keys are full module paths.
    **/
    public function render():String {
        final moduleSet:Map<String, Bool> = [];
        for (module in valueNames.keys())
            moduleSet.set(module, true);
        for (module in typeNames.keys())
            moduleSet.set(module, true);
        final modules = [];
        for (module in moduleSet.keys())
            modules.push(module);
        modules.sort(Reflect.compare);

        final lines = [];
        for (module in modules) {
            final nameSet:Map<String, Bool> = [];
            final values = valueNames.get(module);
            if (values != null)
                for (name in values.keys())
                    nameSet.set(name, true);
            final types = typeNames.get(module);
            if (types != null)
                for (name in types.keys())
                    nameSet.set(name, true);
            final names = [];
            for (name in nameSet.keys())
                names.push(name);
            names.sort(Reflect.compare);
            final provided = PackageDependencies.specifier(module);
            // A package specifier resolves through the dependency's exports
            // map, which names the module without an extension; only a
            // tree-relative import carries the .ts suffix.
            final specifier = provided == null ? relativeModule(selfModule, module) + ".ts" : provided;
            lines.push('import { ${importedNames(module, names)} } from "'
                + specifier + '";');
        }
        if (hasAnyKey(runtimeNames)) {
            final names = [];
            for (name in runtimeNames.keys())
                names.push(name);
            names.sort(Reflect.compare);
            final formatted = [for (n in names) n == "BoringResult" ? "type BoringResult" : n];
            lines.push('import { ${formatted.join(", ")} } from "' + runtimeSpecifierFrom(moduleDirPath(selfModule), "", false) + '";');
        }
        if (hasAnyKey(runtimeTestNames)) {
            final names = [];
            for (name in runtimeTestNames.keys())
                names.push(name);
            names.sort(Reflect.compare);
            lines.push('import { ${names.join(", ")} } from "' + runtimeSpecifierFrom(moduleDirPath(selfModule), "", true) + '";');
        }
        return lines.length == 0 ? "" : lines.join("\n") + "\n";
    }

    public function renderTestImports(testOutputDir:String, mainOutputDir:String, testRunner:String):String {
        final testSuffix = testRunner == "deno" ? "_test.ts" : ".test.ts";
        final lines = [];
        if (testRunner == "bun") {
            // The native timer is a second verdict on the same test, and a
            // synchronous body cannot be preempted: bun fails the test
            // after the body returned, past the point where the entry
            // could still see it. The entry raises its own timeout at
            // Test.runnerTimeoutBudgetMs, and the runner timer runs above
            // that value so the two never disagree.
            lines.push('import { test, setDefaultTimeout } from "bun:test";');
        } else if (testRunner == "node") {
            lines.push('import { test } from "node:test";');
        }

        final fromSegments = selfModule.split(".");
        final fromDir = testOutputDir + "/" + fromSegments.slice(0, fromSegments.length - 1).join("/");

        if (hasAnyKey(runtimeNames)) {
            final names = [];
            for (name in runtimeNames.keys())
                names.push(name);
            names.sort(Reflect.compare);
            final formatted = [for (n in names) n == "BoringResult" ? "type BoringResult" : n];
            lines.push('import { ${formatted.join(", ")} } from "' + runtimeSpecifierFrom(fromDir, mainOutputDir, false) + '";');
        }
        if (hasAnyKey(runtimeTestNames)) {
            final names = [];
            for (name in runtimeTestNames.keys())
                names.push(name);
            names.sort(Reflect.compare);
            lines.push('import { ${names.join(", ")} } from "' + runtimeSpecifierFrom(fromDir, mainOutputDir, true) + '";');
        }

        final moduleSet:Map<String, Bool> = [];
        for (module in valueNames.keys())
            moduleSet.set(module, true);
        for (module in typeNames.keys())
            moduleSet.set(module, true);
        final modules = [];
        for (module in moduleSet.keys())
            modules.push(module);
        modules.sort(Reflect.compare);

        for (module in modules) {
            final nameSet:Map<String, Bool> = [];
            final values = valueNames.get(module);
            if (values != null)
                for (name in values.keys())
                    nameSet.set(name, true);
            final types = typeNames.get(module);
            if (types != null)
                for (name in types.keys())
                    nameSet.set(name, true);
            final names = [];
            for (name in nameSet.keys())
                names.push(name);
            names.sort(Reflect.compare);

            final toFile = if (CompilationUnits.isTestModule(module)) {
                testOutputDir + "/" + module.split(".").join("/") + testSuffix;
            } else {
                mainOutputDir + "/" + module.split(".").join("/") + ".ts";
            };
            final relPath = computeRelativePath(fromDir, toFile);
            lines.push('import { ${importedNames(module, names)} } from "' + relPath + '";');
        }
        if (testRunner == "bun" && hasAnyKey(runtimeTestNames)) {
            // The margin between the entry budget and the runner timer
            // lives in Test.runnerTimeoutBudgetMs, so one value rules both.
            lines.push("setDefaultTimeout(Test.runnerTimeoutBudgetMs());");
        }
        return lines.length == 0 ? "" : lines.join("\n") + "\n";
    }

    /** Top-level std.Fs helper declarations, keyed by helper name. */
    final fsHelpers:Map<String, String> = [];

    /**
        Registers the top-level std.Fs lowering for one member
        (stdlib/17) and returns its name. The helper is one named arrow
        per used member at the file top, outside every loop body, so the
        call site lowers to a plain call expression and no loop body
        carries a closure. The loader probe stays inside the helper
        body, so `node:fs` still loads lazily per call.
    **/
    public function fsHelper(member:String, source:String):String {
        final name = "fs" + member.charAt(0).toUpperCase() + member.substring(1);
        fsHelpers.set(name, source);
        return name;
    }

    /** Renders the top-level std.Fs helper declarations, names sorted. */
    public function renderFsHelpers():String {
        final names = [];
        for (name in fsHelpers.keys())
            names.push(name);
        names.sort(Reflect.compare);
        final lines = [];
        for (name in names) {
            final source = fsHelpers.get(name);
            if (source != null) {
                lines.push(source);
            }
        }
        return lines.length == 0 ? "" : lines.join("\n") + "\n";
    }

    /**
        Whether a runtime-import define value selects relative mode. A
        relative specifier makes the generated tree self-contained: the
        import resolves against files the compilation itself wrote
        (feature spec 24).
    **/
    public static function isRelativeSpecifier(name:String):Bool {
        return StringTools.startsWith(name, "./") || StringTools.startsWith(name, "../");
    }

    /**
        The runtime import specifier as seen from one importing
        directory. A by-name define renders verbatim. A relative define
        selects the mode where the entry locations come from
        runtime-emit, and the per-file path is computed exactly as the
        sibling-module imports compute theirs: `toRoot` anchors the
        entry inside the main output tree (empty means the importing
        file already sits there).
    **/
    static function runtimeSpecifierFrom(fromDir:String, toRoot:String, test:Bool):String {
        final emitDir = RuntimeConfig.emitDir();
        if (emitDir != null) {
            // runtime-emit set: the runtime files are emitted as part of the
            // output tree, so imports resolve against them with a relative
            // path. A by-name runtime-import that is not a relative
            // specifier would otherwise emit a package name that does not
            // resolve against the locally-emitted files.
            final entry = test ? RuntimeConfig.emitPath(emitDir, "runtime/test.ts") : RuntimeConfig.emitPath(emitDir, "runtime.ts");
            return computeRelativePath(fromDir, toRoot == "" ? entry : toRoot + "/" + entry);
        }
        final name = RuntimeConfig.importName();
        if (!isRelativeSpecifier(name)) {
            return test ? name + "/test" : name;
        }
        Context.error("relative runtime-import requires runtime-emit: the compiler must know where it wrote the runtime files", Context.currentPos());
        return "";
    }

    /** The output-root-relative directory holding one module's file. */
    static function moduleDirPath(module:String):String {
        final segments = module.split(".");
        return segments.slice(0, segments.length - 1).join("/");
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

    static function hasAnyKey(map:Map<String, Bool>):Bool {
        for (_ in map.keys()) {
            return true;
        }
        return false;
    }
}
#end

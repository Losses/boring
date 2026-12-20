package rustcompiler;

#if (macro || reflaxe_runtime)
/**
    Tracks imports for one generated Rust module.
**/
class RustImports {
    /** Modules of the standard library that lower to emitted shims. */
    static final SHIM_MODULES:Map<String, Bool> = [
        "haxe.io.FPHelper" => true,
        "haxe.io.BytesBuffer" => true,
        "haxe.Exception" => true,
        "std.Console" => true,
        "std.Env" => true,
        "std.Fs" => true,
        "std.Process" => true,
        "std.Functional" => true,
        "Lambda" => true,
        "std.SortedMap" => true,
        "std.SortedMapBuilder" => true,
        "std.SortedSet" => true,
        "std.SortedSetBuilder" => true,
        "std.UStringRT" => true,
    ];

    /** Resident table class behind each sorted extern (runtime.SortedTable). */
    static final SORTED_TABLE_CLASSES:Map<String, String> = [
        "std.SortedMap" => "SortedMapTable",
        "std.SortedMapBuilder" => "SortedMapTableBuilder",
        "std.SortedSet" => "SortedSetTable",
        "std.SortedSetBuilder" => "SortedSetTableBuilder",
    ];

    public final selfModule:String;

    public static function isShimModule(module:String):Bool {
        return SHIM_MODULES.exists(module);
    }

    final state:RustEmissionState;
    final imports:Map<String, Bool> = [];
    /** Symbols each glob import contributes, recorded at its require site. */
    final globSymbols:Map<String, Array<String>> = [];

    public function new(selfModule:String, state:RustEmissionState) {
        this.selfModule = selfModule;
        this.state = state;
    }

    public function require(importPath:String):Void {
        imports.set(importPath, true);
    }

    /**
        Registers a glob import plus the symbol the emitter renders for it,
        so renderFiltered can intersect the module exports with the body
        (Requirement 6).
    **/
    public function requireGlob(importPath:String, symbol:String):Void {
        require(importPath);
        final syms = globSymbols.get(importPath);
        if (syms == null) {
            globSymbols.set(importPath, [symbol]);
        } else if (syms.indexOf(symbol) < 0) {
            syms.push(symbol);
        }
    }

    public function requireType(module:String, name:String):Void {
        if (module == "Std" || module == "Math" || module == "String" || module == "haxe.Int64" || module == "haxe.io.Bytes") {
            return;
        }
        if (module == "std.Result" && (name == "Result" || name == "ResultTools")) {
            return;
        }
        // The sorted externs front the runtime.SortedTable resident: the
        // table classes live in one module under their resident names.
        final sortedClass = SORTED_TABLE_CLASSES.get(module);
        if (sortedClass != null) {
            final runtimePackage = RuntimeConfig.requireImportName("module " + module);
            state.shimsUsed.set(module, true);
            require(runtimePackage + "::sorted_table::" + sortedClass);
            return;
        }
        if (module == "std.ReadOnlyArray" && name == "SharedSlice") {
            final runtimePackage = RuntimeConfig.requireImportName("module " + module);
            state.shimsUsed.set(module, true);
            require(runtimePackage + "::shared_slice::SharedSlice");
            return;
        }
        if (module == "std.Process" && (name == "ProcessEnv" || name == "ProcessResult")) {
            require("crate::std::process::" + name);
            return;
        }
        if (SHIM_MODULES.exists(module)) {
            final runtimePackage = RuntimeConfig.requireImportName("module " + module);
            state.shimsUsed.set(module, true);
            final modName = if (module == "std.UStringRT") {
                "ustring";
            } else {
                toSnakeCase(name);
            };
            require(runtimePackage + "::" + modName + "::" + name);
            return;
        }
        // Requiring a type from a resident module is what the emission gate
        // treats as usage (emitResidentModule walks the module's externs
        // against shimsUsed): light the fronting externs here so the resident
        // emits with its importers, so no dangling mod entry is left.
        if (RuntimeResidents.isResident(module)) {
            for (externModule in RuntimeResidents.externsOf(module)) {
                state.shimsUsed.set(externModule, true);
            }
        }
        final emitted = state.payloadEnumEmittedIn(module);
        final targetModule = emitted != null ? emitted : module;
        if (targetModule != selfModule) {
            require(RustSymbols.path(targetModule, name, selfModule));
        }
    }

    public function render():String {
        final items = [];
        for (imp in imports.keys()) {
            items.push(imp);
        }
        items.sort(Reflect.compare);
        if (items.length == 0) {
            return "";
        }
        final lines = [for (imp in items) "use " + imp + ";"];
        return lines.join("\n") + "\n\n";
    }

    /**
        Renders against the finished module body: the sorted-table import
        follows a type mention that can vanish when every use of the extern
        lowered to a different spelling, so it stays only when the body
        names the table symbol.
    **/
    public function renderFiltered(body:String):String {
        final items = [];
        for (imp in imports.keys()) {
            items.push(imp);
        }
        items.sort(Reflect.compare);
        final lines = [];
        final seenSymbols = new Map<String, Bool>();
        for (imp in items) {
            // An import stays only when the body names its symbol: a
            // required type whose mentions all lowered away would emit an
            // unused use line. Macro-borne trait imports stay
            // unfiltered: write! resolves fmt::Write without naming it.
            // (BodyGroundedImports)
            if (imp == "std::fmt::Write" || imp == "std::io::Write") {
                lines.push("use " + imp + ";");
                continue;
            }
            // An aliased import grounds on its alias: the body names the
            // alias, never the aliased path tail. (AliasedGlobImportGrounding)
            // A glob import uses this module's exported symbols: it stays
            // only when the body names one of the symbols recorded at the
            // require site. Requirement 6 keeps the require site as the single
            // source. (GlobSymbolIntersection)
            final glob = StringTools.endsWith(imp, "::*");
            if (glob) {
                var used = false;
                final syms = globSymbols.get(imp);
                if (syms != null) {
                    for (s in syms) {
                        if (bodyNamesSymbol(body, s)) {
                            used = true;
                            break;
                        }
                    }
                }
                if (used)
                    lines.push("use " + imp + ";");
                continue;
            }
            final aliasIndex = imp.lastIndexOf(" as ");
            final symbol = aliasIndex >= 0 ? imp.substr(aliasIndex + 4) : imp.substr(imp.lastIndexOf("::") + 2);
            if (seenSymbols.exists(symbol) || !bodyNamesSymbol(body, symbol))
                continue;
            seenSymbols.set(symbol, true);
            lines.push("use " + imp + ";");
        }
        if (lines.length == 0) {
            return "";
        }
        return lines.join("\n") + "\n\n";
    }

    /** Whether the body names the symbol outside string literals: a
        mention inside generated text alone does not ground an import.
        (BodyGroundedImports) */
    static function bodyNamesSymbol(body:String, symbol:String):Bool {
        var inString = false;
        var i = 0;
        while (i <= body.length - symbol.length) {
            final c = body.charAt(i);
            if (inString) {
                if (c == "\\") {
                    i++;
                } else if (c == "\"") {
                    inString = false;
                }
                i++;
                continue;
            }
            if (c == "\"") {
                inString = true;
                i++;
                continue;
            }
            if (body.substr(i, symbol.length) == symbol) {
                final beforeAlnum = i > 0 && isIdentChar(body.charAt(i - 1));
                final after = i + symbol.length;
                final afterAlnum = after < body.length && isIdentChar(body.charAt(after));
                if (!beforeAlnum && !afterAlnum)
                    return true;
            }
            i++;
        }
        return false;
    }

    static function isIdentChar(c:String):Bool {
        return c == "_"
            || (c.charCodeAt(0) >= "a".code && c.charCodeAt(0) <= "z".code)
            || (c.charCodeAt(0) >= "A".code && c.charCodeAt(0) <= "Z".code)
            || (c.charCodeAt(0) >= "0".code && c.charCodeAt(0) <= "9".code);
    }

    public static function moduleToRustPath(module:String):String {
        final parts = module.split(".");
        final out = [];
        for (p in parts) {
            out.push(toSnakeCase(p));
        }
        return out.join("::");
    }

    public static function toScreamingSnakeCase(s:String):String {
        return rawSnakeCase(s).toUpperCase();
    }

    /**
        Recovers the declaration name of an extern class whose `@:native`
        value replaces the reflected class name. The typer presents such a
        class under its native name with an empty package, so a reference
        reads `console` or `process` while the emitted shim declares the
        name written in the module: std.Console declares Console. A native
        name that opens with a lowercase letter identifies the case, so the
        module's last segment answers; every other name is already the
        declaration name and stays as written. Both the shim routing and
        the general static dispatch call this helper, so the reference and
        the shim declaration carry one spelling. (StdConsoleShimReference)
    **/
    public static function declarationName(module:String, name:String):String {
        if (name.length == 0)
            return name;
        final first = name.charAt(0);
        if (first < "a" || first > "z")
            return name;
        final dot = module.lastIndexOf(".");
        return module.substr(dot + 1);
    }

    public static function emittedTypeName(s:String):String {
        // The Haxe typer wraps the functions of a module into a synthetic
        // class named `<Module>_Fields_`; the trailing underscore keeps
        // rustc's non_camel_case_types lint from passing, so that suffix
        // takes the same camel mapping as the `_Impl_` wrapper names. The
        // snake-cased member names (toSnakeCase over the mapped prefix)
        // stay byte-identical, so declarations and call sites rename
        // together.
        if (StringTools.endsWith(s, "_Impl_") || StringTools.endsWith(s, "_Fields_"))
            return toUpperCamelCase(s);
        return s;
    }

    public static function toUpperCamelCase(s:String):String {
        return [
            for (part in rawSnakeCase(s).split("_"))
                if (part.length > 0) part.charAt(0).toUpperCase() + part.substr(1)
        ].join("");
    }

    /**
        Merges consecutive underscores into one. Synthetic bindings that
        prefix a snake-cased name apply the merge at construction so
        every render path emits the identical identifier.
    **/
    public static function collapseUnderscores(name:String):String {
        var out = name;
        while (out.indexOf("__") >= 0) {
            out = StringTools.replace(out, "__", "_");
        }
        return out;
    }

    public static function toSnakeCase(s:String):String {
        var name = rawSnakeCase(s);
        // A Haxe field can have a punctuation-only name. Never pass an empty
        // result to Rust's declaration or import syntax.
        if (name == null || name.length == 0) {
            return "_invalid_identifier";
        }
        // Rust reserves `self` even from raw identifier syntax.
        if (name == "self") {
            return "self_";
        }
        // Merge consecutive underscores: they trigger the non-snake-case
        // lint on the generated method and function names.
        name = collapseUnderscores(name);
        return RUST_KEYWORDS.exists(name) ? "r#" + name : name;
    }

    static final RUST_KEYWORDS:Map<String, Bool> = [
        "as" => true,
        "break" => true,
        "const" => true,
        "continue" => true,
        "crate" => true,
        "else" => true,
        "enum" => true,
        "extern" => true,
        "false" => true,
        "fn" => true,
        "for" => true,
        "if" => true,
        "impl" => true,
        "in" => true,
        "let" => true,
        "loop" => true,
        "match" => true,
        "mod" => true,
        "move" => true,
        "mut" => true,
        "pub" => true,
        "ref" => true,
        "return" => true,
        "self" => true,
        "static" => true,
        "struct" => true,
        "super" => true,
        "trait" => true,
        "true" => true,
        "type" => true,
        "unsafe" => true,
        "use" => true,
        "where" => true,
        "while" => true,
        "async" => true,
        "await" => true,
        "dyn" => true,
        "abstract" => true,
        "become" => true,
        "box" => true,
        "do" => true,
        "final" => true,
        "macro" => true,
        "override" => true,
        "priv" => true,
        "typeof" => true,
        "unsized" => true,
        "virtual" => true,
        "yield" => true,
        "try" => true,
        "gen" => true
    ];

    static function rawSnakeCase(s:String):String {
        if (s == null || s.length == 0) {
            return s;
        }
        var isAllUpper = true;
        for (i in 0...s.length) {
            final c = s.charCodeAt(i);
            if (c >= 97 && c <= 122) {
                isAllUpper = false;
                break;
            }
        }
        if (isAllUpper) {
            var hasLetter = false;
            for (i in 0...s.length) {
                final c = s.charCodeAt(i);
                if (c >= 65 && c <= 90)
                    hasLetter = true;
            }
            return hasLetter ? s.toLowerCase() : s;
        }

        final buf = new StringBuf();
        for (i in 0...s.length) {
            final c = s.charAt(i);
            final code = s.charCodeAt(i);
            final isUpper = code >= 65 && code <= 90;
            if (isUpper) {
                if (i > 0) {
                    final prevCode = s.charCodeAt(i - 1);
                    final prevIsLowerOrDigit = (prevCode >= 97 && prevCode <= 122) || (prevCode >= 48 && prevCode <= 57);
                    final nextIsLower = (i + 1 < s.length) && (s.charCodeAt(i + 1) >= 97 && s.charCodeAt(i + 1) <= 122);
                    final prevIsUpper = prevCode >= 65 && prevCode <= 90;
                    if (prevIsLowerOrDigit || (prevIsUpper && nextIsLower)) {
                        buf.addChar("_".code);
                    }
                }
                buf.addChar(code + 32);
            } else {
                buf.add(c);
            }
        }
        return buf.toString();
    }
}
#end

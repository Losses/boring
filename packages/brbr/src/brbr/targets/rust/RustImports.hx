package brbr.targets.rust;

import brbr.pipeline.CompileContext;

typedef GlobSymbolEntry = {
	importPath:String,
	symbols:Array<String>
}

typedef SortedTableEntry = {
	module:String,
	residentClass:String
}

/**
 * Tracks imports for one generated Rust module.
 *
 * Pure Boring migration of `rustcompiler/RustImports.hx`
 * using instance-based sorted Arrays and `CompileContext`.
 */
class RustImports {
	/** Modules of the standard library that lower to emitted shims. */
	static final SHIM_MODULES:Array<String> = [
		"haxe.io.FPHelper",
		"haxe.io.BytesBuffer",
		"haxe.crypto.Sha256",
		"haxe.Exception",
		"std.Console",
		"std.Env",
		"std.Fs",
		"std.Process",
		"EReg",
		"std.Functional",
		"Lambda",
		"std.SortedMap",
		"std.SortedMapBuilder",
		"std.SortedSet",
		"std.SortedSetBuilder",
		"std.UStringRT"
	];

	/** Resident table class behind each sorted extern (runtime.SortedTable). */
	static final SORTED_TABLE_CLASSES:Array<SortedTableEntry> = [
		{module: "std.SortedMap", residentClass: "SortedMapTable"},
		{module: "std.SortedMapBuilder", residentClass: "SortedMapTableBuilder"},
		{module: "std.SortedSet", residentClass: "SortedSetTable"},
		{module: "std.SortedSetBuilder", residentClass: "SortedSetTableBuilder"},
		{module: "runtime.SortedMapTable", residentClass: "SortedMapTable"},
		{module: "runtime.SortedMapTableBuilder", residentClass: "SortedMapTableBuilder"},
		{module: "runtime.SortedSetTable", residentClass: "SortedSetTable"},
		{module: "runtime.SortedSetTableBuilder", residentClass: "SortedSetTableBuilder"}
	];

	static final RESIDENT_MODULES:Array<String> = [
		"runtime.StringTools",
		"runtime.UString",
		"runtime.GraphemeWalk",
		"runtime.Graphemes",
		"runtime.SortedTable",
		"runtime.TestCore"
	];

	static final RUST_KEYWORDS:Array<String> = [
		"as", "break", "const", "continue", "crate", "else", "enum", "extern",
		"false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod",
		"move", "mut", "pub", "ref", "return", "self", "static", "struct",
		"super", "trait", "true", "type", "unsafe", "use", "where", "while",
		"async", "await", "dyn", "abstract", "become", "box", "do", "final",
		"macro", "override", "priv", "typeof", "unsized", "virtual", "yield",
		"try", "gen"
	];

	public final selfModule:String;

	final ctx:CompileContext;
	final symbols:Null<RustSymbols>;
	final imports:Array<String>;
	final globSymbols:Array<GlobSymbolEntry>;
	final shimsUsed:Array<String>;

	public function new(selfModule:String, ctx:CompileContext, ?symbols:RustSymbols) {
		this.selfModule = selfModule;
		this.ctx = ctx;
		this.symbols = symbols;
		this.imports = [];
		this.globSymbols = [];
		this.shimsUsed = [];
	}

	public static function isShimModule(module:String):Bool {
		return SHIM_MODULES.indexOf(module) >= 0;
	}

	public static function isResidentModule(module:String):Bool {
		return RESIDENT_MODULES.indexOf(module) >= 0;
	}

	static function sortedTableClassOf(module:String):Null<String> {
		var i = 0;
		while (i < SORTED_TABLE_CLASSES.length) {
			if (SORTED_TABLE_CLASSES[i].module == module) {
				return SORTED_TABLE_CLASSES[i].residentClass;
			}
			i = i + 1;
		}
		return null;
	}

	public function markShimUsed(module:String):Void {
		if (shimsUsed.indexOf(module) < 0) {
			shimsUsed.push(module);
		}
	}

	public function usedShims():Array<String> {
		return shimsUsed.copy();
	}

	public function require(importPath:String):Void {
		if (imports.indexOf(importPath) < 0) {
			imports.push(importPath);
		}
	}

	/**
	 * Registers a glob import plus the symbol the emitter renders for it,
	 * so renderFiltered can intersect the module exports with the body.
	 */
	public function requireGlob(importPath:String, symbol:String):Void {
		require(importPath);
		var i = 0;
		while (i < globSymbols.length) {
			if (globSymbols[i].importPath == importPath) {
				if (globSymbols[i].symbols.indexOf(symbol) < 0) {
					globSymbols[i].symbols.push(symbol);
				}
				return;
			}
			i = i + 1;
		}
		globSymbols.push({importPath: importPath, symbols: [symbol]});
	}

	public function requireType(module:String, name:String):Void {
		if (name == "UStringFault" || name == "FsError") {
			require("crate::_extern_::" + name);
			return;
		}
		if (module == "__extern__") {
			return;
		}
		if (module == "_extern_" || StringTools.startsWith(module, "_extern_.")) {
			return;
		}
		if (module == "Std" || module == "Math" || module == "String" || module == "haxe.Int64" || module == "haxe.io.Bytes") {
			return;
		}
		if (name == "Int64" || name == "ReadOnlyArray") {
			return;
		}
		if (module == "std.Result" && (name == "Result" || name == "ResultTools")) {
			return;
		}
		var sortedClass = sortedTableClassOf(module);
		if (sortedClass != null) {
			var runtimePkg = requireRuntimeImportName("module " + module);
			markShimUsed(module);
			require(runtimePkg + "::sorted_table::" + sortedClass);
			return;
		}
		if (module == "std.ReadOnlyArray" && name == "SharedSlice") {
			var runtimePkg = requireRuntimeImportName("module " + module);
			markShimUsed(module);
			require(runtimePkg + "::shared_slice::SharedSlice");
			return;
		}
		if (module == "std.Process" && (name == "ProcessEnv" || name == "ProcessResult")) {
			require("crate::std::process::" + name);
			return;
		}
		if (isShimModule(module)) {
			var runtimePkg = requireRuntimeImportName("module " + module);
			markShimUsed(module);
			var modName = module == "std.UStringRT" ? "ustring" : toSnakeCase(name);
			require(runtimePkg + "::" + modName + "::" + name);
			return;
		}
		if (isResidentModule(module)) {
			markShimUsed(module);
		}
		var emitted = symbols != null ? symbols.payloadEnumEmittedForModule(module) : null;
		var targetModule = emitted != null ? emitted : module;
		if (targetModule != selfModule) {
			var resolvedPath = symbols != null
				? symbols.path(targetModule, name, selfModule)
				: "crate::" + moduleToRustPath(targetModule) + "::" + name;
			require(resolvedPath);
		}
	}

	function requireRuntimeImportName(what:String):String {
		var name = ctx.definedValue("runtime-import");
		if (name == null || name == "") {
			ctx.error(
				"runtime-import define is required to reference the runtime package ("
				+ what
				+ "); the consumer's package identity is not derivable from the compilation and no default exists"
			);
			return "";
		}
		return StringTools.replace(name, "-", "_");
	}

	public function render():String {
		if (imports.length == 0) {
			return "";
		}
		var items = imports.copy();
		sortStrings(items);
		var lines:Array<String> = [];
		var i = 0;
		while (i < items.length) {
			lines.push("use " + items[i] + ";");
			i = i + 1;
		}
		return lines.join("\n") + "\n\n";
	}

	/**
	 * Renders against the finished module body: an import stays only when
	 * the body names its symbol outside string literals.
	 */
	public function renderFiltered(body:String):String {
		var items = imports.copy();
		sortStrings(items);
		var lines:Array<String> = [];
		var seenSymbols:Array<String> = [];
		var i = 0;
		while (i < items.length) {
			var imp = items[i];
			if (imp == "std::fmt::Write" || imp == "std::io::Write") {
				lines.push("use " + imp + ";");
				i = i + 1;
				continue;
			}
			var isGlob = StringTools.endsWith(imp, "::*");
			if (isGlob) {
				var used = false;
				var syms = findGlobSymbols(imp);
				if (syms != null) {
					var si = 0;
					while (si < syms.length) {
						if (bodyNamesSymbol(body, syms[si])) {
							used = true;
							break;
						}
						si = si + 1;
					}
				}
				if (used) {
					lines.push("use " + imp + ";");
				}
				i = i + 1;
				continue;
			}
			var aliasIndex = imp.lastIndexOf(" as ");
			var symbol = aliasIndex >= 0 ? imp.substr(aliasIndex + 4) : imp.substr(imp.lastIndexOf("::") + 2);
			if (seenSymbols.indexOf(symbol) >= 0 || !bodyNamesSymbol(body, symbol) || (aliasIndex < 0 && bodyDeclaresType(body, symbol))) {
				i = i + 1;
				continue;
			}
			seenSymbols.push(symbol);
			lines.push("use " + imp + ";");
			i = i + 1;
		}
		if (lines.length == 0) {
			return "";
		}
		return lines.join("\n") + "\n\n";
	}

	function findGlobSymbols(importPath:String):Null<Array<String>> {
		var i = 0;
		while (i < globSymbols.length) {
			if (globSymbols[i].importPath == importPath) {
				return globSymbols[i].symbols;
			}
			i = i + 1;
		}
		return null;
	}

	/** Whether the body names the symbol outside string literals. */
	static function bodyDeclaresType(body:String, symbol:String):Bool {
		var prefixes = [
			"pub struct " + symbol,
			"struct " + symbol,
			"pub enum " + symbol,
			"enum " + symbol,
			"pub type " + symbol,
			"type " + symbol
		];
		var pi = 0;
		while (pi < prefixes.length) {
			var p = prefixes[pi];
			var idx = body.indexOf(p);
			while (idx >= 0) {
				var atStart = idx == 0 || body.charAt(idx - 1) == "\n" || body.charAt(idx - 1) == " " || body.charAt(idx - 1) == "\t";
				var end = idx + p.length;
				var next = end < body.length ? body.charAt(end) : "";
				var atEnd = end >= body.length || next == " " || next == "{" || next == "<" || next == ";" || next == "(" || next == "\n" || next == "\r";
				if (atStart && atEnd) {
					return true;
				}
				idx = body.indexOf(p, end);
			}
			pi = pi + 1;
		}
		return false;
	}

	static function bodyNamesSymbol(body:String, symbol:String):Bool {
		var inString = false;
		var i = 0;
		while (i <= body.length - symbol.length) {
			var c = body.charAt(i);
			if (inString) {
				if (c == "\\") {
					i = i + 1;
				} else if (c == "\"") {
					inString = false;
				}
				i = i + 1;
				continue;
			}
			if (c == "\"") {
				inString = true;
				i = i + 1;
				continue;
			}
			if (body.substr(i, symbol.length) == symbol) {
				var beforeAlnum = i > 0 && isIdentChar(body.charAt(i - 1));
				var after = i + symbol.length;
				var afterAlnum = after < body.length && isIdentChar(body.charAt(after));
				if (!beforeAlnum && !afterAlnum) {
					return true;
				}
			}
			i = i + 1;
		}
		return false;
	}

	static function isIdentChar(c:String):Bool {
		var code = c.charCodeAt(0);
		if (code == null) {
			return false;
		}
		return c == "_"
			|| (code >= "a".code && code <= "z".code)
			|| (code >= "A".code && code <= "Z".code)
			|| (code >= "0".code && code <= "9".code);
	}

	public static function moduleToRustPath(module:String):String {
		var parts = module.split(".");
		var out:Array<String> = [];
		var i = 0;
		while (i < parts.length) {
			out.push(toSnakeCase(parts[i]));
			i = i + 1;
		}
		return out.join("::");
	}

	public static function toScreamingSnakeCase(s:String):String {
		return rawSnakeCase(s).toUpperCase();
	}

	/**
	 * Recovers the declaration name of an extern class whose `@:native`
	 * value replaces the reflected class name.
	 */
	public static function declarationName(module:String, name:String):String {
		if (name.length == 0) {
			return name;
		}
		var first = name.charAt(0);
		if (first < "a" || first > "z") {
			return emittedTypeName(name);
		}
		if (module == "__extern__" || module == "_extern_") {
			return name;
		}
		var dot = module.lastIndexOf(".");
		return module.substr(dot + 1);
	}

	public static function emittedTypeName(s:String):String {
		if (StringTools.endsWith(s, "_Impl_") || StringTools.endsWith(s, "_Fields_")) {
			return toUpperCamelCase(s);
		}
		return s;
	}

	public static function toUpperCamelCase(s:String):String {
		var parts = rawSnakeCase(s).split("_");
		var out:Array<String> = [];
		var i = 0;
		while (i < parts.length) {
			var part = parts[i];
			if (part.length > 0) {
				out.push(part.charAt(0).toUpperCase() + part.substr(1));
			}
			i = i + 1;
		}
		return out.join("");
	}

	/** Merges consecutive underscores into one. */
	public static function collapseUnderscores(name:String):String {
		var out = name;
		while (out.indexOf("__") >= 0) {
			out = StringTools.replace(out, "__", "_");
		}
		return out;
	}

	public static function toSnakeCase(s:String):String {
		var name = rawSnakeCase(s);
		if (name == null || name.length == 0) {
			return "_invalid_identifier";
		}
		if (name == "self") {
			return "self_";
		}
		name = collapseUnderscores(name);
		return RUST_KEYWORDS.indexOf(name) >= 0 ? "r#" + name : name;
	}

	static function rawSnakeCase(s:String):String {
		if (s == null || s.length == 0) {
			return s;
		}
		var isAllUpper = true;
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c != null && c >= 97 && c <= 122) {
				isAllUpper = false;
				break;
			}
			i = i + 1;
		}
		if (isAllUpper) {
			var hasLetter = false;
			var j = 0;
			while (j < s.length) {
				var c = s.charCodeAt(j);
				if (c != null && c >= 65 && c <= 90) {
					hasLetter = true;
				}
				j = j + 1;
			}
			return hasLetter ? s.toLowerCase() : s;
		}

		var buf = new StringBuf();
		var k = 0;
		while (k < s.length) {
			var ch = s.charAt(k);
			var code = s.charCodeAt(k);
			var isUpper = code != null && code >= 65 && code <= 90;
			if (isUpper && code != null) {
				if (k > 0) {
					var prevCode = s.charCodeAt(k - 1);
					var nextCode = k + 1 < s.length ? s.charCodeAt(k + 1) : null;
					var prevIsLowerOrDigit = prevCode != null && ((prevCode >= 97 && prevCode <= 122) || (prevCode >= 48 && prevCode <= 57));
					var nextIsLower = nextCode != null && nextCode >= 97 && nextCode <= 122;
					var prevIsUpper = prevCode != null && prevCode >= 65 && prevCode <= 90;
					if (prevIsLowerOrDigit || (prevIsUpper && nextIsLower)) {
						buf.addChar("_".code);
					}
				}
				buf.addChar(code + 32);
			} else {
				buf.add(ch);
			}
			k = k + 1;
		}
		return buf.toString();
	}

	static function sortStrings(items:Array<String>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b] > cur) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}
}

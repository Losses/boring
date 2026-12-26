package brbr.printer;

import brbr.tast.CoreAst.TImport;
import brbr.tast.CoreAst.TImportItem;
import brbr.tast.CoreAst.TImportKind;

/**
 * Deterministic, indented source buffer with structured import and runtime
 * helper collection.
 *
 * Guarantees byte-identical output across Stage-1 and Stage-2 bootstraps by
 * avoiding unordered hash tables and sorting all collected imports and helpers
 * lexicographically before emission.
 */
class SourceWriter {
	final buf:StringBuf;
	var indentLevel:Int;
	var atLineStart:Bool;
	var lineNum:Int;
	final indentUnit:String;
	final requiredHelpers:Array<String>;
	final collectedImports:Array<TImport>;

	public function new(?indentUnit:String) {
		this.buf = new StringBuf();
		this.indentLevel = 0;
		this.atLineStart = true;
		this.lineNum = 1;
		this.indentUnit = indentUnit == null ? "  " : indentUnit;
		this.requiredHelpers = [];
		this.collectedImports = [];
	}

	/** 1-based line number of the next character to be written. */
	public function currentLine():Int {
		return lineNum;
	}

	public function write(s:String):Void {
		var len = s.length;
		if (len == 0) {
			return;
		}
		var start = 0;
		var i = 0;
		while (i < len) {
			if (s.charCodeAt(i) == 10) {
				if (i > start) {
					emitIndentIfNeeded();
					buf.add(s.substr(start, i - start));
				}
				buf.add("\n");
				lineNum++;
				atLineStart = true;
				start = i + 1;
			}
			i++;
		}
		if (start < len) {
			emitIndentIfNeeded();
			buf.add(s.substr(start, len - start));
			atLineStart = false;
		}
	}

	public function writeln(s:String):Void {
		write(s);
		newline();
	}

	public function newline():Void {
		buf.add("\n");
		lineNum++;
		atLineStart = true;
	}

	public function indent():Void {
		indentLevel++;
	}

	public function dedent():Void {
		if (indentLevel > 0) {
			indentLevel--;
		}
	}

	public function withIndent(fn:Void->Void):Void {
		indent();
		fn();
		dedent();
	}

	/**
	 * Writes multi-line text with the current indentation applied to every
	 * non-blank line. Blank or whitespace-only lines emit only a newline so
	 * trailing whitespace is never produced.
	 */
	public function writeIndentedLines(text:String):Void {
		var len = text.length;
		if (len == 0) {
			return;
		}
		var lines = text.split("\n");
		var count = lines.length;
		if (count > 0 && lines[count - 1].length == 0) {
			count--;
		}
		var i = 0;
		while (i < count) {
			var line = stripTrailingCr(lines[i]);
			if (isBlankLine(line)) {
				newline();
			} else {
				writeln(line);
			}
			i++;
		}
	}

	public function requireHelper(key:String):Void {
		if (key.length == 0) {
			return;
		}
		var i = 0;
		while (i < requiredHelpers.length) {
			if (requiredHelpers[i] == key) {
				return;
			}
			i++;
		}
		requiredHelpers.push(key);
	}

	public function requireImport(imp:TImport):Void {
		collectedImports.push(cloneImport(imp));
	}

	/**
	 * Returns all recorded helper keys sorted lexicographically with duplicates
	 * removed.
	 */
	public function sortedHelpers():Array<String> {
		var copy:Array<String> = [];
		var i = 0;
		while (i < requiredHelpers.length) {
			copy.push(requiredHelpers[i]);
			i++;
		}
		copy.sort(compareStrings);
		var result:Array<String> = [];
		var j = 0;
		while (j < copy.length) {
			var item = copy[j];
			if (result.length == 0 || result[result.length - 1] != item) {
				result.push(item);
			}
			j++;
		}
		return result;
	}

	/**
	 * Returns all recorded imports deduplicated and sorted by
	 * (isTestOnly, kindOrder, sortKey, canonicalPath). Named and type-only
	 * imports sharing (canonicalPath, isTestOnly, kind) have their item lists
	 * merged, deduplicated, and sorted deterministically.
	 */
	public function sortedImports():Array<TImport> {
		var merged:Array<TImport> = [];
		var i = 0;
		while (i < collectedImports.length) {
			var imp = collectedImports[i];
			var idx = findMergeTarget(merged, imp);
			if (idx < 0) {
				merged.push(normalizeImport(imp));
			} else {
				merged[idx] = mergeImports(merged[idx], imp);
			}
			i++;
		}
		merged.sort(compareImports);
		return merged;
	}

	public function finish():String {
		return buf.toString();
	}

	function emitIndentIfNeeded():Void {
		if (!atLineStart) {
			return;
		}
		var i = 0;
		while (i < indentLevel) {
			buf.add(indentUnit);
			i++;
		}
		atLineStart = false;
	}

	static function stripTrailingCr(s:String):String {
		if (s.length > 0 && s.charCodeAt(s.length - 1) == 13) {
			return s.substr(0, s.length - 1);
		}
		return s;
	}

	static function isBlankLine(s:String):Bool {
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c != 32 && c != 9 && c != 13) {
				return false;
			}
			i++;
		}
		return true;
	}

	static function compareStrings(a:String, b:String):Int {
		if (a < b) {
			return -1;
		}
		if (a > b) {
			return 1;
		}
		return 0;
	}

	static function compareNullableStrings(a:Null<String>, b:Null<String>):Int {
		if (a == null && b == null) {
			return 0;
		}
		if (a == null) {
			return -1;
		}
		if (b == null) {
			return 1;
		}
		return compareStrings(a, b);
	}

	static function compareImportItems(a:TImportItem, b:TImportItem):Int {
		var c = compareStrings(a.name, b.name);
		if (c != 0) {
			return c;
		}
		return compareNullableStrings(a.alias, b.alias);
	}

	static function normalizeImportItems(items:Array<TImportItem>):Array<TImportItem> {
		var copy:Array<TImportItem> = [];
		var i = 0;
		while (i < items.length) {
			var item = items[i];
			copy.push({
				name: item.name,
				alias: item.alias
			});
			i++;
		}
		copy.sort(compareImportItems);
		var result:Array<TImportItem> = [];
		var j = 0;
		while (j < copy.length) {
			var cur = copy[j];
			if (result.length == 0 || compareImportItems(result[result.length - 1], cur) != 0) {
				result.push(cur);
			}
			j++;
		}
		return result;
	}

	static function cloneImport(imp:TImport):TImport {
		var kindCopy:TImportKind = switch (imp.kind) {
			case TIKModule: TIKModule;
			case TIKNamed(names): TIKNamed(copyImportItems(names));
			case TIKWildcard(alias): TIKWildcard(alias);
			case TIKTypeOnly(names): TIKTypeOnly(copyImportItems(names));
			case TIKPrefixed(alias): TIKPrefixed(alias);
			case TIKRuntimeHelper(helperKey): TIKRuntimeHelper(helperKey);
			case TIKHostEdge(edgeKey): TIKHostEdge(edgeKey);
			case TIKPart(relPath): TIKPart(relPath);
			case TIKPartOf(relPath): TIKPartOf(relPath);
		};
		return {
			kind: kindCopy,
			canonicalPath: imp.canonicalPath,
			sortKey: imp.sortKey,
			isTestOnly: imp.isTestOnly
		};
	}

	static function copyImportItems(items:Array<TImportItem>):Array<TImportItem> {
		var out:Array<TImportItem> = [];
		var i = 0;
		while (i < items.length) {
			var item = items[i];
			out.push({
				name: item.name,
				alias: item.alias
			});
			i++;
		}
		return out;
	}

	static function normalizeImport(imp:TImport):TImport {
		var kindCopy:TImportKind = switch (imp.kind) {
			case TIKNamed(names): TIKNamed(normalizeImportItems(names));
			case TIKTypeOnly(names): TIKTypeOnly(normalizeImportItems(names));
			case TIKModule: TIKModule;
			case TIKWildcard(alias): TIKWildcard(alias);
			case TIKPrefixed(alias): TIKPrefixed(alias);
			case TIKRuntimeHelper(helperKey): TIKRuntimeHelper(helperKey);
			case TIKHostEdge(edgeKey): TIKHostEdge(edgeKey);
			case TIKPart(relPath): TIKPart(relPath);
			case TIKPartOf(relPath): TIKPartOf(relPath);
		};
		return {
			kind: kindCopy,
			canonicalPath: imp.canonicalPath,
			sortKey: imp.sortKey,
			isTestOnly: imp.isTestOnly
		};
	}

	static function kindOrder(kind:TImportKind):Int {
		return switch (kind) {
			case TIKPartOf(_): 0;
			case TIKModule: 1;
			case TIKPrefixed(_): 2;
			case TIKWildcard(_): 3;
			case TIKNamed(_): 4;
			case TIKTypeOnly(_): 5;
			case TIKRuntimeHelper(_): 6;
			case TIKHostEdge(_): 7;
			case TIKPart(_): 8;
		};
	}

	static function kindDetail(kind:TImportKind):String {
		return switch (kind) {
			case TIKModule: "";
			case TIKNamed(names): formatItemsKey(names);
			case TIKWildcard(alias): alias;
			case TIKTypeOnly(names): formatItemsKey(names);
			case TIKPrefixed(alias): alias;
			case TIKRuntimeHelper(helperKey): helperKey;
			case TIKHostEdge(edgeKey): edgeKey;
			case TIKPart(relPath): relPath;
			case TIKPartOf(relPath): relPath;
		};
	}

	static function formatItemsKey(items:Array<TImportItem>):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < items.length) {
			if (i > 0) {
				buf.add(",");
			}
			var item = items[i];
			buf.add(item.name);
			var alias = item.alias;
			if (alias != null) {
				buf.add(":");
				buf.add(alias);
			}
			i++;
		}
		return buf.toString();
	}

	static function findMergeTarget(list:Array<TImport>, imp:TImport):Int {
		var impOrder = kindOrder(imp.kind);
		var impMergeable = isMergeableKind(imp.kind);
		var i = 0;
		while (i < list.length) {
			var existing = list[i];
			if (existing.isTestOnly == imp.isTestOnly
				&& existing.canonicalPath == imp.canonicalPath
				&& kindOrder(existing.kind) == impOrder) {
				if (impMergeable) {
					return i;
				}
				if (kindDetail(existing.kind) == kindDetail(imp.kind)) {
					return i;
				}
			}
			i++;
		}
		return -1;
	}

	static function isMergeableKind(kind:TImportKind):Bool {
		return switch (kind) {
			case TIKNamed(_): true;
			case TIKTypeOnly(_): true;
			case TIKModule: false;
			case TIKWildcard(_): false;
			case TIKPrefixed(_): false;
			case TIKRuntimeHelper(_): false;
			case TIKHostEdge(_): false;
			case TIKPart(_): false;
			case TIKPartOf(_): false;
		};
	}

	static function mergeImports(a:TImport, b:TImport):TImport {
		var sortKey = compareStrings(a.sortKey, b.sortKey) <= 0 ? a.sortKey : b.sortKey;
		var mergedKind:TImportKind = switch (a.kind) {
			case TIKNamed(aNames):
				switch (b.kind) {
					case TIKNamed(bNames):
						TIKNamed(normalizeImportItems(concatItems(aNames, bNames)));
					case _:
						TIKNamed(normalizeImportItems(aNames));
				}
			case TIKTypeOnly(aNames):
				switch (b.kind) {
					case TIKTypeOnly(bNames):
						TIKTypeOnly(normalizeImportItems(concatItems(aNames, bNames)));
					case _:
						TIKTypeOnly(normalizeImportItems(aNames));
				}
			case _:
				a.kind;
		};
		return {
			kind: mergedKind,
			canonicalPath: a.canonicalPath,
			sortKey: sortKey,
			isTestOnly: a.isTestOnly
		};
	}

	static function concatItems(a:Array<TImportItem>, b:Array<TImportItem>):Array<TImportItem> {
		var out:Array<TImportItem> = [];
		var i = 0;
		while (i < a.length) {
			out.push(a[i]);
			i++;
		}
		var j = 0;
		while (j < b.length) {
			out.push(b[j]);
			j++;
		}
		return out;
	}

	static function compareImports(a:TImport, b:TImport):Int {
		if (a.isTestOnly != b.isTestOnly) {
			return a.isTestOnly ? 1 : -1;
		}
		var ka = kindOrder(a.kind);
		var kb = kindOrder(b.kind);
		if (ka != kb) {
			return ka < kb ? -1 : 1;
		}
		var sk = compareStrings(a.sortKey, b.sortKey);
		if (sk != 0) {
			return sk;
		}
		var cp = compareStrings(a.canonicalPath, b.canonicalPath);
		if (cp != 0) {
			return cp;
		}
		return compareStrings(kindDetail(a.kind), kindDetail(b.kind));
	}
}

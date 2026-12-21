package brbr.targets.swift;

/**
 * Output-tree path arithmetic for the Swift emitter.
 *
 * The `swift-output` and `swift-test-output` defines are absolute paths on
 * every host. On Windows they carry backslash separators and a drive
 * prefix (`D:\a\boring\boring\reference\swift\gen`), while
 * the compiler writes through the output manager with `/`-separated,
 * output-root relative paths. Normalizing separators and treating drive
 * prefixes as single components yields consistent relative paths across
 * POSIX and Windows hosts.
 *
 * Pure Boring migration of `legacy Swift compiler/OutputPaths.hx`.
 */
class OutputPaths {
	/**
	 * The path from one directory to another location. Both arguments are
	 * absolute or both are output-root relative.
	 */
	public static function relativeFromTo(fromDir:String, toPath:String):String {
		var fromParts = components(fromDir);
		var toParts = components(toPath);
		var fromDrive = driveOf(fromParts);
		var toDrive = driveOf(toParts);
		if (fromDrive != null && toDrive != null && !sameComponent(fromDrive, toDrive)) {
			throw "swift output trees are on different drives: " + fromDir + " and " + toPath;
		}
		var shared = 0;
		while (shared < fromParts.length && shared < toParts.length && sameComponent(fromParts[shared], toParts[shared])) {
			shared = shared + 1;
		}
		var out:Array<String> = [];
		var i = shared;
		while (i < fromParts.length) {
			out.push("..");
			i = i + 1;
		}
		var j = shared;
		while (j < toParts.length) {
			out.push(toParts[j]);
			j = j + 1;
		}
		return out.join("/");
	}

	/** The non-empty, non-"." components of either separator convention. */
	static function components(path:String):Array<String> {
		var parts = StringTools.replace(path, "\\", "/").split("/");
		var out:Array<String> = [];
		var i = 0;
		while (i < parts.length) {
			var part = parts[i];
			if (part != "" && part != ".") {
				out.push(part);
			}
			i = i + 1;
		}
		return out;
	}

	/** The drive component of a split path ("D:"), or null for a POSIX or relative path. */
	static function driveOf(parts:Array<String>):Null<String> {
		if (parts.length == 0) {
			return null;
		}
		var first = parts[0];
		return first.length == 2 && first.charAt(1) == ":" ? first : null;
	}

	/** Whether two components name the same segment; drive letters compare case-insensitively. */
	static function sameComponent(a:String, b:String):Bool {
		if (a == b) {
			return true;
		}
		return a.length == 2 && b.length == 2 && a.charAt(1) == ":" && b.charAt(1) == ":" && a.toLowerCase() == b.toLowerCase();
	}
}

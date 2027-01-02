package brbr.pipeline;

import brbr.pipeline.EmitPlan.ModuleRoute;

/**
 * Pure character/segment path normalization and relative-import arithmetic
 * shared across all brbr target backends.
 *
 * Guarantees POSIX `/` separators, resolves `.` and `..` segments, handles
 * Windows drive prefixes (`C:/...`) consistently with `OutputPaths`, and
 * computes every relative import strictly from `ModuleRoute.canonicalAbsPath`
 * so disk output location and import base depth cannot diverge (F-07).
 *
 * Boring self-hosting safe: zero `EReg`, zero `Array.shift()`, zero
 * `haxe.ds.Map`, zero `Dynamic`, zero `Reflect.`, zero `Type.`.
 */
class ModulePathResolver {
	/**
	 * Replaces all backslash separators with POSIX `/`.
	 */
	public static function normalizeSeparators(path:String):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < path.length) {
			var ch = path.charAt(i);
			if (ch == "\\") {
				buf.add("/");
			} else {
				buf.add(ch);
			}
			i = i + 1;
		}
		return buf.toString();
	}

	/**
	 * Normalizes a path to POSIX `/` separators, collapsing redundant slashes,
	 * `.` segments, and `..` segments using a stack (`push`/`pop` only).
	 */
	public static function normalizePath(path:String):String {
		var norm = normalizeSeparators(path);
		if (norm.length == 0) {
			return ".";
		}

		var drive = extractDrivePrefix(norm);
		var isAbs = false;
		var rest = norm;

		if (drive != null) {
			isAbs = true;
			rest = norm.substr(2);
			if (rest.length > 0 && rest.charAt(0) == "/") {
				rest = rest.substr(1);
			}
		} else if (norm.charAt(0) == "/") {
			isAbs = true;
			rest = norm.substr(1);
		}

		var rawSegs = splitOnSlash(rest);
		var stack:Array<String> = [];
		var i = 0;
		while (i < rawSegs.length) {
			var seg = rawSegs[i];
			if (seg.length == 0 || seg == ".") {
				i = i + 1;
				continue;
			}
			if (seg == "..") {
				if (stack.length > 0 && stack[stack.length - 1] != "..") {
					stack.pop();
				} else if (!isAbs) {
					stack.push("..");
				}
			} else {
				stack.push(seg);
			}
			i = i + 1;
		}

		if (drive != null) {
			return stack.length == 0 ? drive + "/" : drive + "/" + stack.join("/");
		}
		if (isAbs) {
			return stack.length == 0 ? "/" : "/" + stack.join("/");
		}
		return stack.length == 0 ? "." : stack.join("/");
	}

	/**
	 * Resolves `relPath` against `dir` and returns a canonical POSIX-normalized
	 * path. If `relPath` is already absolute (POSIX `/` or Windows drive), it
	 * overrides `dir` and is normalized directly.
	 */
	public static function canonicalize(dir:String, relPath:String):String {
		var normRel = normalizeSeparators(relPath);
		if (normRel.length == 0 || normRel == ".") {
			return normalizePath(dir);
		}
		if (isAbsolute(normRel)) {
			return normalizePath(normRel);
		}
		var normDir = normalizeSeparators(dir);
		if (normDir.length == 0) {
			return normalizePath(normRel);
		}
		if (normDir.charAt(normDir.length - 1) == "/") {
			return normalizePath(normDir + normRel);
		}
		return normalizePath(normDir + "/" + normRel);
	}

	/**
	 * Computes the relative import path from `fromRoute` to `toRoute` strictly
	 * from each route's `canonicalAbsPath` (never from separate saved vs emit
	 * path expressions).
	 *
	 * Returns:
	 * - `./foo` for same-directory targets (and `./sub/foo` for nested children)
	 * - `../foo`, `../../lib/foo` for parent-directory targets
	 * - `../other/bar` for sibling-directory targets
	 */
	public static function relativeImport(fromRoute:ModuleRoute, toRoute:ModuleRoute):String {
		return relativeFromTo(dirname(fromRoute.canonicalAbsPath), toRoute.canonicalAbsPath);
	}

	/**
	 * Returns the relative POSIX path from directory `fromDir` to target path
	 * `toPath`. Same-directory and child paths are prefixed with `./`.
	 */
	public static function relativeFromTo(fromDir:String, toPath:String):String {
		var normFrom = normalizePath(fromDir);
		var normTo = normalizePath(toPath);

		var fromDrive = extractDrivePrefix(normFrom);
		var toDrive = extractDrivePrefix(normTo);
		if ((fromDrive != null) != (toDrive != null) || (fromDrive != null && toDrive != null && !sameSegment(fromDrive, toDrive))) {
			throw "output trees are on different drives: " + fromDir + " and " + toPath;
		}

		var fromParts = segmentsWithoutDrive(normFrom, fromDrive);
		var toParts = segmentsWithoutDrive(normTo, toDrive);

		var shared = 0;
		while (shared < fromParts.length && shared < toParts.length && sameSegment(fromParts[shared], toParts[shared])) {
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

		if (out.length == 0) {
			return ".";
		}
		var joined = out.join("/");
		if (out[0] != "..") {
			return "./" + joined;
		}
		return joined;
	}

	/**
	 * Returns the parent directory of `path` in canonical POSIX form.
	 */
	public static function dirname(path:String):String {
		var norm = normalizePath(path);
		var lastSlash = lastIndexOfChar(norm, "/");
		if (lastSlash < 0) {
			return ".";
		}
		if (lastSlash == 0) {
			return "/";
		}
		if (lastSlash == 2 && isDrivePrefix(norm.substr(0, 2))) {
			return norm.substr(0, 3);
		}
		return norm.substr(0, lastSlash);
	}

	static function isAbsolute(normPath:String):Bool {
		if (normPath.length == 0) {
			return false;
		}
		if (normPath.charAt(0) == "/") {
			return true;
		}
		return extractDrivePrefix(normPath) != null;
	}

	static function extractDrivePrefix(normPath:String):Null<String> {
		if (normPath.length < 2) {
			return null;
		}
		var candidate = normPath.substr(0, 2);
		if (!isDrivePrefix(candidate)) {
			return null;
		}
		if (normPath.length == 2 || normPath.charAt(2) == "/") {
			return candidate;
		}
		return null;
	}

	static function isDrivePrefix(seg:String):Bool {
		if (seg.length != 2 || seg.charAt(1) != ":") {
			return false;
		}
		var code = seg.charCodeAt(0);
		if (code == null) {
			return false;
		}
		return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
	}

	static function segmentsWithoutDrive(normPath:String, drive:Null<String>):Array<String> {
		var rest = normPath;
		if (drive != null) {
			rest = normPath.substr(2);
		}
		var parts = splitOnSlash(rest);
		var out:Array<String> = [];
		var i = 0;
		while (i < parts.length) {
			var seg = parts[i];
			if (seg.length > 0 && seg != ".") {
				out.push(seg);
			}
			i = i + 1;
		}
		return out;
	}

	static function sameSegment(a:String, b:String):Bool {
		if (a == b) {
			return true;
		}
		if (isDrivePrefix(a) && isDrivePrefix(b)) {
			return a.toLowerCase() == b.toLowerCase();
		}
		return false;
	}

	static function splitOnSlash(s:String):Array<String> {
		var out:Array<String> = [];
		var start = 0;
		var i = 0;
		while (i < s.length) {
			if (s.charAt(i) == "/") {
				out.push(s.substr(start, i - start));
				start = i + 1;
			}
			i = i + 1;
		}
		out.push(s.substr(start, s.length - start));
		return out;
	}

	static function lastIndexOfChar(s:String, target:String):Int {
		var i = s.length - 1;
		while (i >= 0) {
			if (s.charAt(i) == target) {
				return i;
			}
			i = i - 1;
		}
		return -1;
	}
}

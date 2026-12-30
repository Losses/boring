package beep;

import std.Fs;

/**
 * Resolves repository-relative test fixture paths across runner working directories.
 */
class BeepTestPaths {
	public static function resolveRepoPath(rel:String):String {
		if (Fs.exists(rel)) {
			return rel;
		}
		var prefixes:Array<String> = ["../", "../../", "../../../", "../../../../"];
		var i = 0;
		while (i < prefixes.length) {
			var candidate = prefixes[i] + rel;
			if (Fs.exists(candidate)) {
				return candidate;
			}
			i = i + 1;
		}
		return rel;
	}
}

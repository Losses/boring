package brbr.host;

import bir.IrTypes.BirResult;

/**
 * Thin host I/O abstraction for the standalone brbr compiler.
 *
 * This is the ONLY file in packages/brbr permitted to use
 * `#if (haxe && !boring_selfhost)` so Stage-0 OCaml Haxe builds route through
 * `sys.io.File` / `sys.FileSystem` / `Sys`, while native self-hosted Boring
 * builds route through `std.Fs`.
 */
class HostIo {
	public static function readFile(path:String):BirResult<String, String> {
		#if (haxe && !boring_selfhost)
		#if sys
		if (!sys.FileSystem.exists(path)) {
			return Err("file not found: " + path);
		}
		return try {
			Ok(sys.io.File.getContent(path));
		} catch (e:haxe.Exception) {
			Err("failed to read " + path + ": " + e.message);
		};
		#elseif js
		if (!exists(path)) {
			return Err("file not found: " + path);
		}
		return try {
			var content:String = js.Syntax.code("require('fs').readFileSync({0}, 'utf8')", path);
			Ok(content);
		} catch (e:haxe.Exception) {
			Err("failed to read " + path + ": " + e.message);
		};
		#else
		return Err("HostIo.readFile unavailable without sys target: " + path);
		#end
		#else
		if (!std.Fs.exists(path)) {
			return Err("file not found: " + path);
		}
		return try {
			Ok(std.Fs.readText(path));
		} catch (e:haxe.Exception) {
			Err("failed to read " + path + ": " + e.message);
		};
		#end
	}

	public static function writeFile(path:String, content:String):BirResult<Bool, String> {
		#if (haxe && !boring_selfhost)
		#if sys
		var dir = parentDir(path);
		if (dir.length > 0 && !sys.FileSystem.exists(dir)) {
			var mkRes = createDirRecursive(dir);
			switch (mkRes) {
				case Err(msg):
					return Err(msg);
				case Ok(_):
			}
		}
		return try {
			sys.io.File.saveContent(path, content);
			Ok(true);
		} catch (e:haxe.Exception) {
			Err("failed to write " + path + ": " + e.message);
		};
		#elseif js
		var dir = parentDir(path);
		if (dir.length > 0 && !exists(dir)) {
			var mkRes = createDirRecursive(dir);
			switch (mkRes) {
				case Err(msg):
					return Err(msg);
				case Ok(_):
			}
		}
		return try {
			js.Syntax.code("require('fs').writeFileSync({0}, {1}, 'utf8')", path, content);
			Ok(true);
		} catch (e:haxe.Exception) {
			Err("failed to write " + path + ": " + e.message);
		};
		#else
		return Err("HostIo.writeFile unavailable without sys target: " + path);
		#end
		#else
		var dir = parentDir(path);
		if (dir.length > 0 && !std.Fs.exists(dir)) {
			var mkRes = createDirRecursive(dir);
			switch (mkRes) {
				case Err(msg):
					return Err(msg);
				case Ok(_):
			}
		}
		return try {
			std.Fs.writeText(path, content);
			Ok(true);
		} catch (e:haxe.Exception) {
			Err("failed to write " + path + ": " + e.message);
		};
		#end
	}

	public static function exists(path:String):Bool {
		#if (haxe && !boring_selfhost)
		#if sys
		return sys.FileSystem.exists(path);
		#elseif js
		return js.Syntax.code("require('fs').existsSync({0})", path);
		#else
		return false;
		#end
		#else
		return std.Fs.exists(path);
		#end
	}

	public static function createDirRecursive(path:String):BirResult<Bool, String> {
		#if (haxe && !boring_selfhost)
		#if sys
		return try {
			sys.FileSystem.createDirectory(path);
			Ok(true);
		} catch (e:haxe.Exception) {
			Err("failed to create directory " + path + ": " + e.message);
		};
		#elseif js
		return try {
			js.Syntax.code("require('fs').mkdirSync({0}, { recursive: true })", path);
			Ok(true);
		} catch (e:haxe.Exception) {
			Err("failed to create directory " + path + ": " + e.message);
		};
		#else
		return Err("HostIo.createDirRecursive unavailable without sys target: " + path);
		#end
		#else
		return try {
			std.Fs.createDirectory(path);
			Ok(true);
		} catch (e:haxe.Exception) {
			Err("failed to create directory " + path + ": " + e.message);
		};
		#end
	}

	public static function args():Array<String> {
		#if (haxe && !boring_selfhost)
		#if sys
		return Sys.args();
		#elseif js
		return js.Syntax.code("process.argv.slice(2)");
		#else
		return [];
		#end
		#else
		return std.Process.args();
		#end
	}

	public static function printLine(line:String):Void {
		#if (haxe && !boring_selfhost)
		#if sys
		Sys.println(line);
		#elseif js
		js.Syntax.code("console.log({0})", line);
		#else
		trace(line);
		#end
		#else
		std.Console.println(line);
		#end
	}

	public static function exit(code:Int):Void {
		#if (haxe && !boring_selfhost)
		#if sys
		Sys.exit(code);
		#elseif js
		js.Syntax.code("process.exit({0})", code);
		#else
		if (code != 0) {
			throw "exit " + Std.string(code);
		}
		#end
		#else
		std.Process.exit(code);
		#end
	}

	public static function parentDir(path:String):String {
		var normalized = StringTools.replace(path, "\\", "/");
		var idx = normalized.lastIndexOf("/");
		if (idx <= 0) {
			return "";
		}
		return normalized.substr(0, idx);
	}
}

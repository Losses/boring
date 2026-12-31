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
	public static function forEachLine(path:String, onLine:String->BirResult<Bool, String>):BirResult<Bool, String> {
		#if (haxe && !boring_selfhost)
		#if sys
		if (!sys.FileSystem.exists(path)) {
			return Err("file not found: " + path);
		}
		var fin:Null<sys.io.FileInput> = null;
		return try {
			fin = sys.io.File.read(path, false);
			var errMsg:Null<String> = null;
			try {
				while (true) {
					var line = fin.readLine();
					switch (onLine(line)) {
						case Err(msg):
							errMsg = msg;
							break;
						case Ok(_):
					}
				}
			} catch (_:haxe.io.Eof) {
				// Normal end of file.
			}
			fin.close();
			fin = null;
			if (errMsg != null) Err(errMsg) else Ok(true);
		} catch (e:haxe.Exception) {
			if (fin != null) {
				try {
					fin.close();
				} catch (_:haxe.Exception) {}
			}
			Err("failed to read " + path + ": " + e.message);
		};
		#elseif js
		if (!exists(path)) {
			return Err("file not found: " + path);
		}
		return try {
			var errMsg:Null<String> = js.Syntax.code("(function(p, cb) {
				const fs = require('fs');
				const fd = fs.openSync(p, 'r');
				const chunkSize = 65536;
				const buf = Buffer.allocUnsafe(chunkSize);
				let pending = [];
				let err = null;
				try {
					while (true) {
						const bytesRead = fs.readSync(fd, buf, 0, chunkSize, null);
						if (bytesRead === 0) break;
						let start = 0;
						while (start < bytesRead) {
							const nl = buf.indexOf(10, start);
							if (nl === -1 || nl >= bytesRead) {
								const tail = Buffer.allocUnsafe(bytesRead - start);
								buf.copy(tail, 0, start, bytesRead);
								pending.push(tail);
								break;
							}
							let line;
							if (pending.length === 0) {
								line = buf.toString('utf8', start, nl);
							} else {
								if (nl > start) {
									const part = Buffer.allocUnsafe(nl - start);
									buf.copy(part, 0, start, nl);
									pending.push(part);
								}
								line = Buffer.concat(pending).toString('utf8');
								pending = [];
							}
							const r = cb(line);
							if (r && r._hx_index === 1) {
								err = r.error;
								break;
							}
							start = nl + 1;
						}
						if (err !== null) break;
					}
					if (err === null && pending.length > 0) {
						const line = Buffer.concat(pending).toString('utf8');
						pending = [];
						const r = cb(line);
						if (r && r._hx_index === 1) {
							err = r.error;
						}
					}
				} finally {
					fs.closeSync(fd);
				}
				return err;
			})({0}, {1})", path, onLine);
			if (errMsg != null) Err(errMsg) else Ok(true);
		} catch (e:haxe.Exception) {
			Err("failed to read " + path + ": " + e.message);
		};
		#else
		return Err("HostIo.forEachLine unavailable without sys target: " + path);
		#end
		#else
		if (!std.Fs.exists(path)) {
			return Err("file not found: " + path);
		}
		// Self-hosted std.Fs exposes whole-file readText with no line-streaming
		// handle, so read the file once and iterate newline slices without splitting.
		var content:String = "";
		switch (std.Fs.readText(path)) {
			case Ok(text):
				content = text;
			case Err(err):
				return Err("failed to read " + path + ": " + formatFsError(err));
		}
		var start = 0;
		var len = content.length;
		while (start <= len) {
			var nl = content.indexOf("\n", start);
			var line:String;
			if (nl < 0) {
				line = content.substring(start, len);
				start = len + 1;
			} else {
				line = content.substring(start, nl);
				start = nl + 1;
			}
			switch (onLine(line)) {
				case Err(msg):
					return Err(msg);
				case Ok(_):
			}
		}
		return Ok(true);
		#end
	}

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
		return switch (std.Fs.readText(path)) {
			case Ok(text):
				Ok(text);
			case Err(err):
				Err("failed to read " + path + ": " + formatFsError(err));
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
		return switch (std.Fs.writeText(path, content)) {
			case Ok(_):
				Ok(true);
			case Err(err):
				Err("failed to write " + path + ": " + formatFsError(err));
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
		return switch (std.Fs.makeDirs(path)) {
			case Ok(_):
				Ok(true);
			case Err(err):
				Err("failed to create directory " + path + ": " + formatFsError(err));
		};
		#end
	}

	#if (!haxe || boring_selfhost)
	static function formatFsError(err:std.FsError):String {
		return Std.string(err);
	}
	#end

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
		while (normalized.length > 1 && StringTools.endsWith(normalized, "/")) {
			if (normalized.length == 3 && normalized.charAt(1) == ":") {
				break;
			}
			normalized = normalized.substr(0, normalized.length - 1);
		}
		var idx = normalized.lastIndexOf("/");
		if (idx < 0) {
			return "";
		}
		if (idx == 0) {
			return "/";
		}
		if (idx == 2 && normalized.charAt(1) == ":") {
			return normalized.substr(0, 3);
		}
		return normalized.substr(0, idx);
	}
}

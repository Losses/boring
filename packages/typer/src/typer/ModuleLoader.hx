package typer;

import std.Fs;
import std.HashMap;
import std.Path;
import std.Result;

typedef ModuleEntry = {
	modulePath:String,
	filePath:String,
	fileIdx:Int,
	pack:Array<String>,
	name:String
}

/**
 * Discovers, maps, and caches Haxe source modules across `-cp` classpaths.
 */
class ModuleLoader {
	public final classPaths:Array<String>;
	final modulesByName:HashMap<String, ModuleEntry>;
	final modulesByFile:HashMap<String, ModuleEntry>;
	final moduleList:Array<ModuleEntry>;
	final sourceCache:HashMap<String, String>;

	public function new(classPaths:Array<String>) {
		this.classPaths = [];
		var i = 0;
		while (i < classPaths.length) {
			this.classPaths.push(Path.normalize(classPaths[i]));
			i = i + 1;
		}
		this.modulesByName = new HashMap<String, ModuleEntry>();
		this.modulesByFile = new HashMap<String, ModuleEntry>();
		this.moduleList = [];
		this.sourceCache = new HashMap<String, String>();
	}

	/**
	 * Recursively discovers all `.hx` files across configured classpaths.
	 * Pass an empty `packagePrefixes` array or `["*"]` to include all modules.
	 * Returns the number of newly registered modules.
	 */
	public function discoverAll(packagePrefixes:Array<String>):Int {
		var added = 0;
		var i = 0;
		while (i < this.classPaths.length) {
			var root = this.classPaths[i];
			if (Fs.exists(root) && Fs.isDirectory(root)) {
				added = added + walkDir(root, root, [], packagePrefixes);
			}
			i = i + 1;
		}
		return added;
	}

	function walkDir(root:String, dir:String, pack:Array<String>, packagePrefixes:Array<String>):Int {
		var added = 0;
		var entries:Array<String> = [];
		switch (Fs.readDir(dir)) {
			case Ok(list): entries = list;
			case Err(_): return 0;
		}
		sortStrings(entries);
		var i = 0;
		while (i < entries.length) {
			var entryName = entries[i];
			if (entryName.length > 0 && entryName.charAt(0) != ".") {
				var fullPath = Path.join(dir, entryName);
				if (Fs.isDirectory(fullPath)) {
					var nextPack:Array<String> = [];
					var p = 0;
					while (p < pack.length) {
						nextPack.push(pack[p]);
						p = p + 1;
					}
					nextPack.push(entryName);
					added = added + walkDir(root, fullPath, nextPack, packagePrefixes);
				} else if (StringTools.endsWith(entryName, ".hx")) {
					var baseName = entryName.substr(0, entryName.length - 3);
					var modPath = pack.length > 0 ? pack.join(".") + "." + baseName : baseName;
					var normFull = Path.normalize(fullPath);
					if (matchesPackageFilter(modPath, packagePrefixes) && !this.modulesByName.exists(modPath) && !this.modulesByFile.exists(normFull)) {
						registerFile(modPath, normFull);
						added = added + 1;
					}
				}
			}
			i = i + 1;
		}
		return added;
	}

	public function registerFile(modulePath:String, filePath:String):ModuleEntry {
		var existing = this.modulesByName.get(modulePath);
		if (existing != null) {
			return existing;
		}
		var normFile = Path.normalize(filePath);
		var existingByFile = this.modulesByFile.get(normFile);
		if (existingByFile != null) {
			return existingByFile;
		}
		var parts = modulePathToParts(modulePath);
		var pack:Array<String> = [];
		var i = 0;
		while (i < parts.length - 1) {
			pack.push(parts[i]);
			i = i + 1;
		}
		var name = parts.length > 0 ? parts[parts.length - 1] : modulePath;
		var entry:ModuleEntry = {
			modulePath: modulePath,
			filePath: normFile,
			fileIdx: this.moduleList.length,
			pack: pack,
			name: name
		};
		this.modulesByName.set(modulePath, entry);
		this.modulesByFile.set(normFile, entry);
		this.moduleList.push(entry);
		return entry;
	}

	public function lookupModule(modulePath:String):Null<ModuleEntry> {
		return this.modulesByName.get(modulePath);
	}

	public function lookupByFile(filePath:String):Null<ModuleEntry> {
		return this.modulesByFile.get(Path.normalize(filePath));
	}

	public function readSource(modulePath:String):Result<String, String> {
		var entry = this.modulesByName.get(modulePath);
		if (entry == null) {
			return Result.Err("module not found: " + modulePath);
		}
		return readSourceByFile(entry.filePath);
	}

	public function readSourceByFile(filePath:String):Result<String, String> {
		var normFile = Path.normalize(filePath);
		var cached = this.sourceCache.get(normFile);
		if (cached != null) {
			return Result.Ok(cached);
		}
		var readRes = Fs.readText(normFile);
		switch (readRes) {
			case Ok(text):
				this.sourceCache.set(normFile, text);
				return Result.Ok(text);
			case Err(err):
				return Result.Err("failed to read " + normFile + ": " + Std.string(err));
		}
	}

	public function listModules():Array<ModuleEntry> {
		var out:Array<ModuleEntry> = [];
		var i = 0;
		while (i < this.moduleList.length) {
			out.push(this.moduleList[i]);
			i = i + 1;
		}
		var a = 1;
		while (a < out.length) {
			var cur = out[a];
			var b = a - 1;
			while (b >= 0 && out[b].modulePath > cur.modulePath) {
				out[b + 1] = out[b];
				b = b - 1;
			}
			out[b + 1] = cur;
			a = a + 1;
		}
		return out;
	}

	public function moduleCount():Int {
		return this.moduleList.length;
	}

	public static function modulePathToParts(modulePath:String):Array<String> {
		if (modulePath.length == 0) {
			return [];
		}
		return modulePath.split(".");
	}

	public static function matchesPackageFilter(modulePath:String, prefixes:Array<String>):Bool {
		if (prefixes.length == 0) {
			return true;
		}
		var i = 0;
		while (i < prefixes.length) {
			var prefix = prefixes[i];
			if (prefix == "*") {
				return true;
			}
			if (modulePath == prefix || StringTools.startsWith(modulePath, prefix + ".")) {
				return true;
			}
			i = i + 1;
		}
		return false;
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

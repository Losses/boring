package brbr.targets.swift;

import brbr.host.HostIo;
import brbr.pipeline.CompileContext;

/**
 * One dependency bundle entry mapping a Haxe module name to the Swift
 * module name that provides it.
 */
typedef SwiftPackageDependencyEntry = {
	module:String,
	moduleName:String
}

/**
 * Modules another bundle provides as a Swift module. The dependant skips
 * writing them and imports the dependency's module; SwiftPM converts
 * hyphens in a target name to underscores in the module name.
 *
 * Pure Boring migration of `legacy Swift compiler/PackageDependencies.hx`.
 */
class PackageDependencies {
	final entries:Array<SwiftPackageDependencyEntry>;
	var loaded:Bool;

	public function new() {
		this.entries = [];
		this.loaded = false;
	}

	public function reset():Void {
		while (entries.length > 0) {
			entries.pop();
		}
		loaded = false;
	}

	public function load(ctx:CompileContext):Void {
		if (loaded) {
			return;
		}
		loaded = true;
		var path = ctx.definedValue("package-dependency-file");
		if (path == null || path == "") {
			return;
		}
		if (!HostIo.exists(path)) {
			return;
		}
		switch (HostIo.readFile(path)) {
			case Err(msg):
				ctx.warning("failed to read package-dependency-file " + path + ": " + msg);
			case Ok(content):
				loadFromText(content);
		}
	}

	public function loadFromText(content:String):Void {
		loaded = true;
		var lines = content.split("\n");
		var i = 0;
		while (i < lines.length) {
			var trimmed = StringTools.trim(lines[i]);
			if (trimmed != "") {
				var tab = trimmed.indexOf("\t");
				if (tab >= 0) {
					var modName = trimmed.substr(0, tab);
					var swiftModuleName = StringTools.replace(trimmed.substr(tab + 1), "-", "_");
					add(modName, swiftModuleName);
				}
			}
			i = i + 1;
		}
	}

	public function add(module:String, moduleName:String):Void {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].module == module) {
				entries[i].moduleName = moduleName;
				return;
			}
			i = i + 1;
		}
		entries.push({module: module, moduleName: moduleName});
	}

	public function provides(module:String, ?ctx:CompileContext):Bool {
		if (ctx != null) {
			load(ctx);
		}
		var i = 0;
		while (i < entries.length) {
			if (entries[i].module == module) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	/** The distinct dependency module names, sorted for deterministic output. */
	public function modules(?ctx:CompileContext):Array<String> {
		if (ctx != null) {
			load(ctx);
		}
		var names:Array<String> = [];
		var i = 0;
		while (i < entries.length) {
			var name = entries[i].moduleName;
			if (names.indexOf(name) < 0) {
				names.push(name);
			}
			i = i + 1;
		}
		sortStrings(names);
		return names;
	}

	public function count():Int {
		return entries.length;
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

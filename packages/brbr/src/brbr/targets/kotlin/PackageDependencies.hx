package brbr.targets.kotlin;

import brbr.host.HostIo;
import brbr.pipeline.CompileContext;

/**
 * One dependency bundle entry mapping a module name to the package name
 * that provides it.
 */
typedef PackageDependencyEntry = {
	module:String,
	packageName:String
}

/**
 * Modules another bundle provides as a Kotlin package. The dependant skips
 * writing them; Kotlin resolves the declarations from the dependency
 * artifact on the compile classpath by package path.
 *
 * Pure Boring migration of the legacy Kotlin package dependency loader:
 * instance-based state and typed Array storage with pure BIR inputs.
 */
class PackageDependencies {
	final entries:Array<PackageDependencyEntry>;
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
					var pkgName = trimmed.substr(tab + 1);
					add(modName, pkgName);
				}
			}
			i = i + 1;
		}
	}

	public function add(module:String, packageName:String):Void {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].module == module) {
				entries[i].packageName = packageName;
				return;
			}
			i = i + 1;
		}
		entries.push({module: module, packageName: packageName});
	}

	public function packageOf(module:String, ?ctx:CompileContext):Null<String> {
		if (ctx != null) {
			load(ctx);
		}
		var i = 0;
		while (i < entries.length) {
			if (entries[i].module == module) {
				return entries[i].packageName;
			}
			i = i + 1;
		}
		return null;
	}

	public function provides(module:String, ?ctx:CompileContext):Bool {
		return packageOf(module, ctx) != null;
	}

	public function count():Int {
		return entries.length;
	}
}

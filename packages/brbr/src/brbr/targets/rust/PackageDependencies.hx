package brbr.targets.rust;

import brbr.host.HostIo;
import brbr.pipeline.CompileContext;

/**
 * One dependency bundle entry mapping a module name to the Rust crate name
 * that provides it.
 */
typedef PackageDependencyEntry = {
	module:String,
	crateName:String
}

/**
 * Modules another bundle provides as a crate. The dependant skips writing
 * them and imports them through the dependency's crate path; the driver
 * writes `<module> TAB <package name>` for each declared dependsOn tree.
 *
 * Pure Boring migration of `rustcompiler/PackageDependencies.hx`
 * using instance-based typed Array storage and `CompileContext`.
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
					var crateName = StringTools.replace(trimmed.substr(tab + 1), "-", "_");
					add(modName, crateName);
				}
			}
			i = i + 1;
		}
	}

	public function add(module:String, crateName:String):Void {
		var normalized = StringTools.replace(crateName, "-", "_");
		var i = 0;
		while (i < entries.length) {
			if (entries[i].module == module) {
				entries[i].crateName = normalized;
				return;
			}
			i = i + 1;
		}
		entries.push({module: module, crateName: normalized});
	}

	public function crateOf(module:String, ?ctx:CompileContext):Null<String> {
		if (ctx != null) {
			load(ctx);
		}
		var i = 0;
		while (i < entries.length) {
			if (entries[i].module == module) {
				return entries[i].crateName;
			}
			i = i + 1;
		}
		return null;
	}

	public function count():Int {
		return entries.length;
	}
}

package brbr.targets.kotlin;

import brbr.pipeline.CompileContext;

/**
 * Tracks the import list of one generated Kotlin module and derives its
 * package directive from the module path. Type references record the
 * cross-package imports they need; references to the standard-library
 * modules additionally mark those shims as used so the compiler emits
 * them on demand.
 *
 * Pure Boring migration of the legacy Kotlin import tracker:
 * uses typed Arrays, insertion sort, and `CompileContext` in place of
 * global configuration state.
 */
class KotlinImports {
	/** Modules of the standard library that lower to emitted shims. */
	static final SHIM_MODULES:Array<String> = [
		"haxe.io.FPHelper",
		"haxe.io.BytesBuffer",
		"haxe.crypto.Sha256",
		"std.Console",
		"std.Env",
		"std.Process",
		"std.SortedMap",
		"std.SortedMapBuilder",
		"std.SortedSet",
		"std.SortedSetBuilder",
		"std.UStringRT",
		"std.Graphemes",
		"std.Fs",
		"Fs",
		"EReg",
		"runtime.ListFill"
	];

	/** Resident runtime modules compiled into the configured runtime package. */
	static final RESIDENT_MODULES:Array<String> = [
		"runtime.StringTools",
		"runtime.UString",
		"runtime.GraphemeWalk",
		"runtime.Graphemes",
		"runtime.SortedTable"
	];

	/** Test resident runtime modules emitted beside the test host entry. */
	static final RESIDENT_TEST_MODULES:Array<String> = [
		"runtime.TestCore"
	];

	/** Compiled std modules whose presence generated output guarantees. */
	static final GUARANTEED_STD_MODULES:Array<String> = [
		"std.UStringException",
		"std.FsException",
		"std.FsError"
	];

	public static function isGuaranteedStdModule(module:String):Bool {
		return GUARANTEED_STD_MODULES.indexOf(module) >= 0;
	}

	public static function isShimModule(module:String):Bool {
		return SHIM_MODULES.indexOf(module) >= 0;
	}

	public static function isResidentModule(module:String):Bool {
		return RESIDENT_MODULES.indexOf(module) >= 0 || RESIDENT_TEST_MODULES.indexOf(module) >= 0;
	}

	public static function isTestResidentModule(module:String):Bool {
		return RESIDENT_TEST_MODULES.indexOf(module) >= 0;
	}

	/**
	 * Recovers the declaration name of an extern class whose `@:native`
	 * value replaces the reflected class name. A native name starting with
	 * a lowercase letter identifies the case; every other name is already
	 * the declaration name.
	 */
	public static function declarationName(module:String, name:String):String {
		if (name.length == 0) {
			return name;
		}
		var first = name.charAt(0);
		if (first < "a" || first > "z") {
			return name;
		}
		var dot = module.lastIndexOf(".");
		return dot >= 0 ? module.substr(dot + 1) : module;
	}

	public final selfPack:String;
	public final selfResident:Bool;
	public final selfModule:String;

	final state:KotlinEmissionState;
	final ctx:CompileContext;
	final imports:Array<String>;
	public final collidingNames:Array<String>;

	public function new(selfModule:String, state:KotlinEmissionState, ctx:CompileContext) {
		this.selfResident = isResidentModule(selfModule);
		this.selfModule = selfModule;
		this.state = state;
		this.ctx = ctx;
		this.imports = [];
		this.collidingNames = [];

		var segments = selfModule.split(".");
		if (this.selfResident) {
			var base = requireRuntimeImportName("module " + selfModule);
			this.selfPack = isTestResidentModule(selfModule) ? base + ".test" : base;
		} else {
			this.selfPack = segments.length <= 1 ? "" : segments.slice(0, segments.length - 1).join(".");
		}
	}

	public function require(importPath:String):Void {
		if (importPath == "args" || importPath == "exit" || importPath == "println" || importPath == "log" || importPath == "Result" || importPath == "BytesBuffer" || importPath == "Sha256") {
			return;
		}
		if (importPath == "Test") {
			var runtimePackage = requireRuntimeImportName("module std.Test");
			state.markShimUsed("std.Test");
			var full = runtimePackage + ".test.Test";
			if (imports.indexOf(full) < 0) {
				imports.push(full);
			}
			return;
		}
		if (importPath == "EReg") {
			var runtimePackage = requireRuntimeImportName("module EReg");
			state.markShimUsed("EReg");
			var full = runtimePackage + ".EReg";
			if (imports.indexOf(full) < 0) {
				imports.push(full);
			}
			return;
		}
		if (imports.indexOf(importPath) < 0) {
			imports.push(importPath);
		}
	}

	public function requireBoringErr():Void {
		var runtimePackage = requireRuntimeImportName("module std.Result");
		state.markShimUsed("std.Result");
		require(runtimePackage + "._BoringErr");
	}

	public function requireBoringResult():Void {
		var runtimePackage = requireRuntimeImportName("module std.Result");
		state.markShimUsed("std.Result");
		require(runtimePackage + ".BoringResult");
	}

	public function requireBoringCapture():Void {
		var runtimePackage = requireRuntimeImportName("module std.Result");
		state.markShimUsed("std.Result");
		require(runtimePackage + ".boringCapture");
	}

	/**
	 * Records a reference to a named type. Types in the same package are
	 * visible without an import. Standard-library shim and resident modules
	 * map into the configured runtime package and mark their shims used.
	 */
	public function requireType(module:String, name:String):Void {
		var resolvedName = name;
		if ((module == "Test" || module == "std.Test") && resolvedName == "Test") {
			var runtimePackage = requireRuntimeImportName("module std.Test");
			state.markShimUsed("std.Test");
			require(runtimePackage + ".test.Test");
			return;
		}
		if (module == "std.Result" && (resolvedName == "Result" || resolvedName == "ResultTools")) {
			return;
		}
		if (module == "std.IntRange" || resolvedName == "IntRange") {
			return;
		}
		if ((module == "Map" || module == "haxe.ds.Map") && resolvedName == "Map") {
			return;
		}
		if (module == "Type" && resolvedName == "Type") {
			return;
		}
		if ((module == "std" || packOf(module) == "") && (resolvedName == "SortedMap" || resolvedName == "SortedSet" || resolvedName == "SortedMapBuilder" || resolvedName == "SortedSetBuilder" || resolvedName == "SortedMapTable" || resolvedName == "SortedSetTable" || resolvedName == "SortedMapTableBuilder" || resolvedName == "SortedSetTableBuilder" || resolvedName == "compareStrings" || resolvedName == "mapBuilder" || resolvedName == "setBuilder")) {
			var runtimePackage = requireRuntimeImportName("module std.SortedMap");
			state.markShimUsed("std.SortedMap");
			var mappedName = switch (resolvedName) {
				case "SortedMapBuilder": "SortedMapTableBuilder";
				case "SortedSetBuilder": "SortedSetTableBuilder";
				case _: resolvedName;
			};
			require(runtimePackage + "." + mappedName);
			return;
		}
		if (module == "std.SortedMap" || module == "std.SortedMapBuilder" || module == "std.SortedSet" || module == "std.SortedSetBuilder") {
			var runtimePackage = requireRuntimeImportName("module " + module);
			state.markShimUsed("std.SortedMap");
			var mappedName = switch (resolvedName) {
				case "SortedMapBuilder": "SortedMapTableBuilder";
				case "SortedSetBuilder": "SortedSetTableBuilder";
				case _: resolvedName;
			};
			require(runtimePackage + "." + mappedName);
			return;
		}
		if (module == "Std" || module == "Math" || module == "String" || module == "haxe.Int64" || module == "haxe.Exception" || module == "haxe.Log" || module == "Log" || module == "args" || module == "exit" || module == "println" || module == "fail" || resolvedName == "fail") {
			return;
		}
		if (module == "Fs" || module == "std.Fs") {
			if (collidingNames.indexOf("Fs") >= 0) {
				return;
			}
			var runtimePackage = requireRuntimeImportName("module std.Fs");
			state.markShimUsed("std.Fs");
			require(runtimePackage + ".Fs");
			return;
		}
		if (module == "std.Process" && (resolvedName == "ProcessEnv" || resolvedName == "ProcessResult")) {
			var runtimePackage = requireRuntimeImportName("module std.Process");
			state.markShimUsed("std.Process");
			require(runtimePackage + "." + resolvedName);
			return;
		}
		if (isShimModule(module)) {
			var runtimePackage = requireRuntimeImportName("module " + module);
			state.markShimUsed(module);
			var mappedShim = resolvedName == "UStringRT" ? "UString" : resolvedName;
			require(runtimePackage + "." + mappedShim);
			return;
		}
		if (isResidentModule(module)) {
			markResidentExternsUsed(module);
			var targetBase = requireRuntimeImportName("module " + module);
			var targetPack = isTestResidentModule(module) ? targetBase + ".test" : targetBase;
			if (targetPack != selfPack) {
				require(targetPack + "." + resolvedName);
			}
			return;
		}
		if (isGuaranteedStdModule(module)) {
			state.markShimUsed(module);
		}
		if (module == "std.decimal" || module == "std.json" || module == "std.bytes" || module == "std.unicode" || module == "std.time" || module == "std.typed") {
			return;
		}
		var pack = packOf(module);
		if (pack != selfPack) {
			if (collidingNames.indexOf(resolvedName) >= 0) {
				return;
			}
			require(pack.length > 0 ? pack + "." + resolvedName : resolvedName);
		}
	}

	public function isColliding(name:String):Bool {
		return collidingNames.indexOf(name) >= 0;
	}

	public function qualify(module:String, name:String):String {
		if (!isColliding(name)) {
			return name;
		}
		var pack = packOf(module);
		return pack.length == 0 ? name : pack + "." + name;
	}

	public function registerCollisions(names:Array<String>):Void {
		var i = 0;
		while (i < names.length) {
			if (collidingNames.indexOf(names[i]) < 0) {
				collidingNames.push(names[i]);
			}
			i = i + 1;
		}
	}

	public function findCollidingNames():Array<String> {
		var seenNames:Array<String> = [];
		var seenPacks:Array<String> = [];
		var collisions:Array<String> = [];
		var i = 0;
		while (i < imports.length) {
			var imp = imports[i];
			var dot = imp.lastIndexOf(".");
			if (dot > 0) {
				var pack = imp.substr(0, dot);
				var shortName = imp.substr(dot + 1);
				var idx = seenNames.indexOf(shortName);
				if (idx < 0) {
					seenNames.push(shortName);
					seenPacks.push(pack);
				} else if (seenPacks[idx] != pack && collisions.indexOf(shortName) < 0) {
					collisions.push(shortName);
				}
			}
			i = i + 1;
		}
		return collisions;
	}

	/** Records a file-scope function import when the declaration is public. */
	public function functionRef(module:String, name:String, isPublic:Bool):String {
		if (isPublic) {
			requireType(module, name);
		}
		return name;
	}

	public function requireRuntimeImportName(what:String):String {
		var name = ctx.definedValue("runtime-import");
		if (name == null || name == "") {
			ctx.error(
				"runtime-import define is required to reference the Kotlin runtime package ("
				+ what
				+ "); no default package exists"
			);
			return "";
		}
		return name;
	}

	public function render():String {
		var lines:Array<String> = selfPack.length == 0 ? [] : ["package " + selfPack];
		var items = imports.copy();
		sortStrings(items);
		if (items.length > 0) {
			if (lines.length > 0) {
				lines.push("");
			}
			var i = 0;
			while (i < items.length) {
				var imp = items[i];
				if (imp.indexOf("haxe.ds.") != 0
					&& imp != "std.decimal" && imp != "std.json" && imp != "std.bytes"
					&& imp != "std.unicode" && imp != "std.time" && imp != "std.typed") {
					lines.push("import " + imp);
				}
				i = i + 1;
			}
		}
		return lines.length > 0 ? lines.join("\n") + "\n" : "";
	}

	function markResidentExternsUsed(module:String):Void {
		if (module == "runtime.TestCore") {
			state.markShimUsed("std.Test");
		} else if (module == "runtime.SortedTable") {
			state.markShimUsed("std.SortedMap");
			state.markShimUsed("std.SortedSet");
		} else if (module == "runtime.UString") {
			state.markShimUsed("std.UString");
		} else if (module == "runtime.Graphemes" || module == "runtime.GraphemeWalk") {
			state.markShimUsed("std.Graphemes");
		}
	}

	static function packOf(module:String):String {
		var segments = module.split(".");
		return segments.length <= 1 ? "" : segments.slice(0, segments.length - 1).join(".");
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

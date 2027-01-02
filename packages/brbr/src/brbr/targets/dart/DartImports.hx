package brbr.targets.dart;

import brbr.pipeline.CompileContext;

typedef DartModulePrefixEntry = {
	module:String,
	prefix:String
}

/**
 * Import table of one generated Dart library. Every cross-module
 * reference resolves through a relative import of the referenced
 * library, prefixed by the referenced module's file stem so top-level
 * functions of two statics-only modules never collide in one file.
 * The runtime package and the test host import the same way; a resident
 * module compiles into the runtime library itself, so its references
 * stay same-library.
 *
 * Uses plain sorted Arrays for deterministic output without maps.
 */
class DartImports {
	public final selfModule:String;
	public final selfResident:Bool;

	final ctx:CompileContext;

	/** Module path to its import prefix, in first-reference order. */
	final modules:Array<DartModulePrefixEntry>;
	final reservedNames:Array<String>;

	/** Modules whose unnamed extensions must be imported without a prefix. */
	final extensionModules:Array<String>;

	final runtimeNames:Array<String>;
	final runtimeTestNames:Array<String>;
	var testHelperUsed:Bool;
	var platformHostUsed:Bool;

	var dartMathUsed:Bool;
	var dartIoUsed:Bool;
	var dartIoAliasUsed:Bool;
	var typedDataUsed:Bool;
	var convertUsed:Bool;

	static final RESIDENT_MODULES:Array<String> = [
		"runtime.StringTools",
		"runtime.UString",
		"runtime.GraphemeWalk",
		"runtime.Graphemes",
		"runtime.SortedTable"
	];

	static final RESIDENT_TEST_MODULES:Array<String> = [
		"runtime.TestCore"
	];

	public static var activeSelfModule:String = "";
	public static var activeCollidingNames:Array<String> = [];
	public static var activeImports:Null<DartImports> = null;

	/** Sets the colliding imported symbol names for the module currently being lowered. */
	public static function setModuleCollisions(selfMod:String, names:Array<String>, ?imports:DartImports):Void {
		activeSelfModule = selfMod;
		activeCollidingNames = names;
		activeImports = imports;
	}

	/** Returns the disambiguated import prefix for `ownerMod` from the active module's import table.
	 *  Returns `""` when `ownerMod` is same-library, resident, `std.Result`, or otherwise unprefixed.
	 */
	public static function activePrefixOf(ownerMod:String):String {
		if (activeImports != null) {
			return activeImports.prefixOf(ownerMod);
		}
		if (ownerMod == "Math" || ownerMod == "String" || ownerMod == "Std" || ownerMod == "std.Result" || ownerMod == "__extern__") {
			return "";
		}
		return importPrefixOf(ownerMod);
	}

	/** Read-only counterpart to `activePrefixOf` that does not register new imports into `activeImports`. */
	public static function activePrefixOfReadOnly(ownerMod:String):String {
		if (activeImports != null) {
			return activeImports.peekPrefixOf(ownerMod);
		}
		if (ownerMod == "Math" || ownerMod == "String" || ownerMod == "Std" || ownerMod == "std.Result" || ownerMod == "__extern__") {
			return "";
		}
		return importPrefixOf(ownerMod);
	}

	/** Read-only counterpart to `prefixOf` that resolves an existing prefix without mutating import tables. */
	public function peekPrefixOf(module:String):String {
		if (module == selfModule || module == "Math" || module == "String" || module == "Std" || module == "std.Result" || module == "__extern__") {
			return "";
		}
		if (isResidentModule(module) && isResidentModule(selfModule)) {
			if (isTestResidentModule(module) == isTestResidentModule(selfModule)) {
				return "";
			}
		}
		if (isResidentModule(module) && !isResidentModule(selfModule)) {
			return "runtime";
		}
		var i = 0;
		while (i < modules.length) {
			if (modules[i].module == module) {
				return modules[i].prefix;
			}
			i = i + 1;
		}
		return "";
	}

	/** Returns the import prefix when `symbolName` collides across imported modules. */
	public static function qualifyPrefixIfColliding(ownerMod:String, symbolName:String):Null<String> {
		if (ownerMod == null || ownerMod == "" || ownerMod == activeSelfModule) {
			return null;
		}
		if (activeCollidingNames.indexOf(symbolName) >= 0) {
			if (activeImports != null) {
				var resolved = activeImports.prefixOf(ownerMod);
				if (resolved != "") {
					return resolved;
				}
			}
			return importPrefixOf(ownerMod);
		}
		return null;
	}

	/** Resolves `typeFullName`'s module through `view` and returns the import prefix on collision. */
	public static function qualifyTypeMemberIfColliding(
		typeFullName:String,
		symbolName:String,
		?view:brbr.ir.IrView
	):Null<String> {
		var ownerMod = if (view != null) {
			var entry = view.getType(typeFullName);
			entry != null ? entry.moduleName : brbr.pipeline.SymbolOwnershipTable.moduleOf(typeFullName);
		} else {
			brbr.pipeline.SymbolOwnershipTable.moduleOf(typeFullName);
		};
		return qualifyPrefixIfColliding(ownerMod, symbolName);
	}

	public function new(selfModule:String, ctx:CompileContext) {
		this.selfModule = selfModule;
		this.selfResident = isResidentModule(selfModule);
		this.ctx = ctx;

		this.modules = [];
		this.reservedNames = [];
		this.extensionModules = [];
		this.runtimeNames = [];
		this.runtimeTestNames = [];
		this.testHelperUsed = false;
		this.platformHostUsed = false;

		this.dartMathUsed = false;
		this.dartIoUsed = false;
		this.dartIoAliasUsed = false;
		this.typedDataUsed = false;
		this.convertUsed = false;
	}

	public static function isResidentModule(module:String):Bool {
		return RESIDENT_MODULES.indexOf(module) >= 0 || RESIDENT_TEST_MODULES.indexOf(module) >= 0;
	}

	public static function isTestResidentModule(module:String):Bool {
		return RESIDENT_TEST_MODULES.indexOf(module) >= 0;
	}

	/** Records that this module referenced a dart:math member (Math.sqrt). */
	public function useDartMath():Void {
		dartMathUsed = true;
	}

	/** Whether this module needs the dart:math import. */
	public function usesDartMath():Bool {
		return dartMathUsed;
	}

	/** Records that this module references a dart:io member (std.Fs). */
	public function useDartIo():Void {
		dartIoUsed = true;
	}

	/** Whether this module needs the dart:io import. */
	public function usesDartIo():Bool {
		return dartIoUsed;
	}

	/** Records a dart:io call that must avoid a generated name collision. */
	public function useDartIoAlias():Void {
		dartIoAliasUsed = true;
	}

	public function usesDartIoAlias():Bool {
		return dartIoAliasUsed;
	}

	public function useTypedData():Void {
		typedDataUsed = true;
	}

	public function usesTypedData():Bool {
		return typedDataUsed;
	}

	public function useConvert():Void {
		convertUsed = true;
	}

	public function usesConvert():Bool {
		return convertUsed;
	}

	/** The cross-module imports recorded so far, sorted by module path. */
	public function moduleList():Array<DartModulePrefixEntry> {
		var out:Array<DartModulePrefixEntry> = [];
		var i = 0;
		while (i < modules.length) {
			out.push({module: modules[i].module, prefix: modules[i].prefix});
			i = i + 1;
		}
		var a = 1;
		while (a < out.length) {
			var cur = out[a];
			var b = a - 1;
			while (b >= 0 && out[b].module > cur.module) {
				out[b + 1] = out[b];
				b = b - 1;
			}
			out[b + 1] = cur;
			a = a + 1;
		}
		return out;
	}

	/** Records a runtime-package reference. */
	public function runtime(name:String):Void {
		if (runtimeNames.indexOf(name) < 0) {
			runtimeNames.push(name);
		}
	}

	/** Records a reference to a symbol of the test host entry. */
	public function runtimeTest(name:String):Void {
		if (runtimeTestNames.indexOf(name) < 0) {
			runtimeTestNames.push(name);
		}
	}

	/** Whether this file references the generated composite assertion helper. */
	public function usesTestHelper():Bool {
		return testHelperUsed;
	}

	/** Records a generated composite assertion helper reference. */
	public function useTestHelper():Void {
		testHelperUsed = true;
	}

	/**
	 * Records that this module calls the synthesized platform host
	 * (std.Env and std.Process.args).
	 */
	public function platformHost():Void {
		platformHostUsed = true;
	}

	/** Whether this module references the synthesized platform host. */
	public function usesPlatformHost():Bool {
		return platformHostUsed;
	}

	/**
	 * The prefix runtime-package references render under: `runtime` for
	 * a business library importing the emitted runtime library, empty
	 * for a resident module that compiles into it.
	 */
	public function runtimePrefix():String {
		if (selfResident) {
			return "";
		}
		runtime("*");
		return "runtime";
	}

	/**
	 * The prefix test-host references render under: `test_host` for a
	 * generated library importing the host entry, empty for the
	 * resident that compiles into it.
	 */
	public function runtimeTestPrefix():String {
		if (isTestResidentModule(selfModule)) {
			return "";
		}
		runtimeTest("*");
		return "test_host";
	}

	/** Whether any runtime symbol was referenced from this module. */
	public function usesRuntime():Bool {
		return runtimeNames.length > 0;
	}

	/** Whether any test-host symbol was referenced. */
	public function usesRuntimeTest():Bool {
		return runtimeTestNames.length > 0;
	}

	/** Returns the names of all modules registered in this import table. */
	public function moduleNames():Array<String> {
		var out:Array<String> = [];
		for (m in modules) {
			if (out.indexOf(m.module) < 0) {
				out.push(m.module);
			}
		}
		return out;
	}

	/**
	 * Records a cross-module business reference and returns the prefix
	 * the reference renders under. A same-module reference returns the
	 * empty prefix: the declaration sits in this library.
	 */
	public function value(module:String, name:String):String {
		return prefixOf(module);
	}

	public function type(module:String, name:String):String {
		return prefixOf(module);
	}

	public function reserveName(name:String):Void {
		if (reservedNames.indexOf(name) < 0) {
			reservedNames.push(name);
		}
	}

	/** Whether a name is already assigned as a cross-module import prefix. */
	public function hasPrefix(name:String):Bool {
		var i = 0;
		while (i < modules.length) {
			if (modules[i].prefix == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	/** Records an extension library import, which must remain unprefixed. */
	public function useExtension(module:String):Void {
		checkPurity(module);
		if (module == selfModule) {
			return;
		}
		if (isResidentModule(module)
			&& isResidentModule(selfModule)
			&& isTestResidentModule(module) == isTestResidentModule(selfModule)) {
			return;
		}
		if (extensionModules.indexOf(module) < 0) {
			extensionModules.push(module);
		}
	}

	/** Extension libraries in stable module order for the import block. */
	public function extensionModuleList():Array<String> {
		var out = extensionModules.copy();
		sortStrings(out);
		return out;
	}

	public function prefixOf(module:String):String {
		checkPurity(module);
		if (module == selfModule || module == "Math" || module == "String" || module == "Std" || module == "std.Result" || module == "__extern__") {
			return "";
		}
		if (isResidentModule(module) && isResidentModule(selfModule)) {
			if (isTestResidentModule(module) == isTestResidentModule(selfModule)) {
				return "";
			}
		}
		if (isResidentModule(module) && !isResidentModule(selfModule)) {
			return runtimePrefix();
		}
		var i = 0;
		while (i < modules.length) {
			if (modules[i].module == module) {
				return modules[i].prefix;
			}
			i = i + 1;
		}
		var basePrefix = importPrefixOf(module);
		var prefix = basePrefix;
		var suffix = 2;
		while (reservedNames.indexOf(prefix) >= 0 || hasPrefix(prefix)) {
			prefix = basePrefix + Std.string(suffix);
			suffix = suffix + 1;
		}
		modules.push({module: module, prefix: prefix});
		return prefix;
	}

	/** The import prefix of a module: the snake-case stem of its library file. */
	public static function importPrefixOf(module:String):String {
		var parts = module.split(".");
		return snakeCase(parts[parts.length - 1]);
	}

	/** The emitted library path of a module: `pack.Module` maps to `pack/module.dart`. */
	public static function libraryPathOf(module:String):String {
		var parts = module.split(".");
		var pack = parts.slice(0, parts.length - 1);
		var stem = snakeCase(parts[parts.length - 1]);
		return (pack.length > 0 ? pack.join("/") + "/" : "") + stem + ".dart";
	}

	/** Converts CamelCase identifiers into snake_case Dart file stems. */
	public static function snakeCase(s:String):String {
		var b = new StringBuf();
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c == null) {
				i = i + 1;
				continue;
			}
			if (c >= "A".code && c <= "Z".code) {
				if (i > 0) {
					b.add("_");
				}
				b.addChar(c + 32);
			} else {
				b.addChar(c);
			}
			i = i + 1;
		}
		return b.toString();
	}

	function checkPurity(module:String):Void {
		if (module == selfModule || module == "Math" || module == "String" || module == "Std" || isResidentModule(module)) {
			return;
		}
		if (selfResident) {
			ctx.error(
				"resident runtime module "
				+ selfModule
				+ " references "
				+ module
				+ "; the runtime package must not depend on generated business modules"
			);
		}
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

package brbr.targets.ts;

import brbr.pipeline.CompileContext;

typedef ImportModuleNames = {
	module:String,
	names:Array<String>
}

typedef ImportAliasItem = {
	name:String,
	alias:String
}

typedef ImportModuleAliases = {
	module:String,
	entries:Array<ImportAliasItem>
}

typedef FsHelperEntry = {
	name:String,
	source:String
}

/**
 * Collects the module references one generated file needs, splitting
 * value references (constructors, static calls) from type-only
 * references so every emitted file imports exactly what it uses.
 *
 * References resolve per Haxe MODULE. A module holding several types
 * is one sibling file, and references from inside that module to itself
 * are skipped.
 *
 * Uses plain sorted Arrays in place of haxe.ds.Map and Reflect.compare.
 */
class TsImports {
	public final selfModule:String;
	public final selfResident:Bool;

	final ctx:CompileContext;
	final externBindings:Null<ExternBindings>;
	final packageSpecifierFn:Null<String->Null<String>>;
	final isTestModuleFn:Null<String->Bool>;

	final valueNames:Array<ImportModuleNames>;
	final typeNames:Array<ImportModuleNames>;
	final aliases:Array<ImportModuleAliases>;
	final localNames:Array<String>;
	final observedNames:Array<ImportModuleNames>;
	final runtimeNames:Array<String>;
	final runtimeTestNames:Array<String>;
	final fsHelpers:Array<FsHelperEntry>;
	final pathHelpers:Array<FsHelperEntry>;
	final childProcessHelpers:Array<FsHelperEntry>;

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

	static final GUARANTEED_STD_MODULES:Array<String> = [
		"std.UStringException",
		"std.UStringFault",
		"std.FsException",
		"std.FsError"
	];

	static final RUNTIME_PROVIDED_MODULES:Array<String> = [
		"std.Functional",
		"std.ReadOnlyArray",
		"std.Result",
		"std.SortedMap",
		"std.SortedMapBuilder",
		"std.SortedSet",
		"std.SortedSetBuilder",
		"std.StringBuf",
		"std.UString",
		"std.UStringRT",
		"std.Graphemes"
	];

	public function new(
		selfModule:String,
		ctx:CompileContext,
		?externBindings:ExternBindings,
		?packageSpecifierFn:String->Null<String>,
		?isTestModuleFn:String->Bool
	) {
		this.selfModule = selfModule;
		this.selfResident = isResidentModule(selfModule);
		this.ctx = ctx;
		this.externBindings = externBindings;
		this.packageSpecifierFn = packageSpecifierFn;
		this.isTestModuleFn = isTestModuleFn;

		this.valueNames = [];
		this.typeNames = [];
		this.aliases = [];
		this.localNames = [];
		this.observedNames = [];
		this.runtimeNames = [];
		this.runtimeTestNames = [];
		this.fsHelpers = [];
		this.pathHelpers = [];
		this.childProcessHelpers = [];
	}

	public static function isResidentModule(module:String):Bool {
		return RESIDENT_MODULES.indexOf(module) >= 0 || RESIDENT_TEST_MODULES.indexOf(module) >= 0;
	}

	public static function isTestResidentModule(module:String):Bool {
		return RESIDENT_TEST_MODULES.indexOf(module) >= 0;
	}

	public static function isGuaranteedStdModule(module:String):Bool {
		return GUARANTEED_STD_MODULES.indexOf(module) >= 0;
	}

	public function value(moduleBase:String, name:String):Void {
		add(valueNames, true, moduleBase, name);
	}

	/** Records a module-file function reference without importing private declarations. */
	public function functionRef(moduleBase:String, name:String, isPublic:Bool):String {
		if (isPublic) {
			value(moduleBase, name);
		}
		return name;
	}

	public function type(moduleBase:String, name:String):Void {
		add(typeNames, false, moduleBase, name);
	}

	public function reserveAlias(moduleBase:String, name:String):Void {
		if (moduleBase == selfModule) {
			return;
		}
		var gi = -1;
		var g = 0;
		while (g < aliases.length) {
			if (aliases[g].module == moduleBase) {
				gi = g;
				break;
			}
			g = g + 1;
		}
		if (gi < 0) {
			aliases.push({module: moduleBase, entries: []});
			gi = aliases.length - 1;
		}
		var alias = collisionAlias(moduleBase, name);
		var i = 0;
		while (i < aliases[gi].entries.length) {
			if (aliases[gi].entries[i].name == name) {
				aliases[gi].entries[i].alias = alias;
				return;
			}
			i = i + 1;
		}
		aliases[gi].entries.push({name: name, alias: alias});
	}

	/**
	 * Records one name this file declares itself. An imported symbol that
	 * shares its short name with a local declaration must bind under an
	 * alias, because the import block renders after every body and the
	 * bodies must already use the aliased spelling.
	 */
	public function declareLocal(name:String):Void {
		if (localNames.indexOf(name) < 0) {
			localNames.push(name);
		}
	}

	/** Records one module reference the speculative pre-walk found. */
	public function observeType(moduleBase:String, name:String):Void {
		if (moduleBase == selfModule) {
			return;
		}
		var gi = 0;
		while (gi < observedNames.length) {
			if (observedNames[gi].module == moduleBase) {
				if (observedNames[gi].names.indexOf(name) < 0) {
					observedNames[gi].names.push(name);
				}
				return;
			}
			gi = gi + 1;
		}
		observedNames.push({module: moduleBase, names: [name]});
	}

	public function typeName(moduleBase:String, name:String):String {
		type(moduleBase, name);
		return localName(moduleBase, name);
	}

	public function valueName(moduleBase:String, name:String):String {
		value(moduleBase, name);
		return localName(moduleBase, name);
	}

	function localName(moduleBase:String, name:String):String {
		if (moduleBase == selfModule) {
			return name;
		}
		var reserved = findAlias(moduleBase, name);
		if (reserved != null) {
			return reserved;
		}
		if (localNames.indexOf(name) >= 0 || collidingModules(name) > 1) {
			return collisionAlias(moduleBase, name);
		}
		return name;
	}

	function collidingModules(name:String):Int {
		var modules:Array<String> = [];
		collectModulesContaining(valueNames, name, modules);
		collectModulesContaining(typeNames, name, modules);
		collectModulesContaining(observedNames, name, modules);
		return modules.length;
	}

	static function collectModulesContaining(groups:Array<ImportModuleNames>, name:String, out:Array<String>):Void {
		var i = 0;
		while (i < groups.length) {
			if (groups[i].names.indexOf(name) >= 0 && out.indexOf(groups[i].module) < 0) {
				out.push(groups[i].module);
			}
			i = i + 1;
		}
	}

	static function collisionAlias(moduleBase:String, name:String):String {
		var parts = moduleBase.split(".");
		var encoded:Array<String> = [];
		var i = 0;
		while (i < parts.length) {
			encoded.push(Std.string(parts[i].length) + "_" + parts[i]);
			i = i + 1;
		}
		return name + "_" + encoded.join("_");
	}

	function importedNames(moduleBase:String, names:Array<String>):String {
		var types = findNameGroup(typeNames, moduleBase);
		var values = findNameGroup(valueNames, moduleBase);
		var out:Array<String> = [];
		var i = 0;
		while (i < names.length) {
			var name = names[i];
			var local = localName(moduleBase, name);
			var binding = name == local ? name : name + " as " + local;
			var inTypes = types != null && types.names.indexOf(name) >= 0;
			var inValues = values != null && values.names.indexOf(name) >= 0;
			var typeOnly = inTypes && !inValues;
			out.push(typeOnly ? "type " + binding : binding);
			i = i + 1;
		}
		return out.join(", ");
	}

	/**
	 * Records a runtime-symbol reference. The specifier comes from the
	 * runtime-import define; an unset define is an error here because
	 * the import statement cannot be written without it.
	 */
	public function runtime(name:String):Void {
		if (selfResident) {
			return;
		}
		requireRuntimeImportName("symbol " + name);
		if (runtimeNames.indexOf(name) < 0) {
			runtimeNames.push(name);
		}
	}

	/**
	 * Records a reference to a runtime symbol of the test entry. The
	 * test entry lives at the `/test` subpath of the runtime import
	 * name; the same define guards it.
	 */
	public function runtimeTest(name:String):Void {
		requireRuntimeImportName("test symbol " + name);
		if (runtimeTestNames.indexOf(name) < 0) {
			runtimeTestNames.push(name);
		}
	}

	/** Whether any runtime symbol was referenced from this module. */
	public function usesRuntime():Bool {
		return runtimeNames.length > 0 || runtimeTestNames.length > 0;
	}

	/** Whether a specific runtime symbol was referenced from this module. */
	public function usesRuntimeSymbol(name:String):Bool {
		return runtimeNames.indexOf(name) >= 0;
	}

	/** Whether any test-entry runtime symbol was referenced. */
	public function usesRuntimeTest():Bool {
		return runtimeTestNames.length > 0;
	}

	/** Whether this module recorded a value or type import of `module`. */
	public function referencesModule(module:String):Bool {
		return findNameGroup(valueNames, module) != null || findNameGroup(typeNames, module) != null;
	}

	function add(into:Array<ImportModuleNames>, isValue:Bool, module:String, name:String):Void {
		if (!selfResident && isResidentModule(module)) {
			runtime(name);
			return;
		}
		if (module == selfModule) {
			if (isValue && externBindings != null) {
				externBindings.note(module, name);
			}
			return;
		}
		if (module == "Math"
			|| module == "String"
			|| module == "Std"
			|| module == "haxe.Int64"
			|| module == "haxe.Exception"
			|| module == "haxe.io.Bytes"
			|| module == "__extern__"
			|| module == "_extern_"
			|| RUNTIME_PROVIDED_MODULES.indexOf(module) >= 0) {
			return;
		}
		if (selfResident) {
			if (isResidentModule(module)) {
				return;
			}
			ctx.error(
				"resident runtime module "
				+ selfModule
				+ " references "
				+ module
				+ "; the runtime package must not depend on generated business modules"
			);
		}
		var gi = 0;
		var found = false;
		while (gi < into.length) {
			if (into[gi].module == module) {
				if (into[gi].names.indexOf(name) < 0) {
					into[gi].names.push(name);
				}
				found = true;
				break;
			}
			gi = gi + 1;
		}
		if (!found) {
			into.push({module: module, names: [name]});
		}
		if (isValue && externBindings != null) {
			externBindings.note(module, name);
		}
	}

	static function relativeModule(from:String, to:String):String {
		var fromSegments = from.split(".");
		var toSegments = to.split(".");
		var toName = toSegments[toSegments.length - 1];
		var fromDir = fromSegments.slice(0, fromSegments.length - 1);
		var toDir = toSegments.slice(0, toSegments.length - 1);
		var shared = 0;
		while (shared < fromDir.length && shared < toDir.length && fromDir[shared] == toDir[shared]) {
			shared = shared + 1;
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < fromDir.length - shared) {
			parts.push("..");
			i = i + 1;
		}
		var j = shared;
		while (j < toDir.length) {
			parts.push(toDir[j]);
			j = j + 1;
		}
		parts.push(toName);
		return "./" + parts.join("/");
	}

	/**
	 * Renders the import block for the file at the emitting module's own
	 * path, relative to the sibling modules and the runtime module at
	 * the output root. Import keys are full module paths.
	 */
	public function render():String {
		var modules = collectAllReferencedModules();
		sortStrings(modules);

		var lines:Array<String> = [];
		if (fsHelpers.length > 0) {
			lines.push('import * as fs from "node:fs";');
		}
		if (pathHelpers.length > 0) {
			lines.push('import * as path from "node:path";');
		}
		if (childProcessHelpers.length > 0) {
			lines.push('import { spawnSync } from "node:child_process";');
		}
		var mi = 0;
		while (mi < modules.length) {
			var module = modules[mi];
			var names = collectNamesForModule(module);
			sortStrings(names);
			var provided:Null<String> = packageSpecifierFn != null ? packageSpecifierFn(module) : null;
			var specifier = provided == null ? relativeModule(selfModule, module) + ".ts" : provided;
			lines.push('import { ${importedNames(module, names)} } from "' + specifier + '";');
			mi = mi + 1;
		}
		if (runtimeNames.length > 0) {
			var rNames = runtimeNames.copy();
			sortStrings(rNames);
			var formatted:Array<String> = [];
			var ri = 0;
			while (ri < rNames.length) {
				var n = rNames[ri];
				formatted.push(n == "BoringResult" ? "type BoringResult" : n);
				ri = ri + 1;
			}
			lines.push('import { ${formatted.join(", ")} } from "' + runtimeSpecifierFrom(moduleDirPath(selfModule), "", false) + '";');
		}
		if (runtimeTestNames.length > 0) {
			var tNames = runtimeTestNames.copy();
			sortStrings(tNames);
			lines.push('import { ${tNames.join(", ")} } from "' + runtimeSpecifierFrom(moduleDirPath(selfModule), "", true) + '";');
		}
		return lines.length == 0 ? "" : lines.join("\n") + "\n";
	}

	public function renderTestImports(testOutputDir:String, mainOutputDir:String, testRunner:String):String {
		var testSuffix = testRunner == "deno" ? "_test.ts" : ".test.ts";
		var lines:Array<String> = [];
		if (testRunner == "bun") {
			lines.push('import { test, setDefaultTimeout } from "bun:test";');
		} else if (testRunner == "node") {
			lines.push('import { test } from "node:test";');
		}

		var fromSegments = selfModule.split(".");
		var fromDir = testOutputDir + "/" + fromSegments.slice(0, fromSegments.length - 1).join("/");

		if (runtimeNames.length > 0) {
			var rNames = runtimeNames.copy();
			sortStrings(rNames);
			var formatted:Array<String> = [];
			var ri = 0;
			while (ri < rNames.length) {
				var n = rNames[ri];
				formatted.push(n == "BoringResult" ? "type BoringResult" : n);
				ri = ri + 1;
			}
			lines.push('import { ${formatted.join(", ")} } from "' + runtimeSpecifierFrom(fromDir, mainOutputDir, false) + '";');
		}
		if (runtimeTestNames.length > 0) {
			var tNames = runtimeTestNames.copy();
			sortStrings(tNames);
			lines.push('import { ${tNames.join(", ")} } from "' + runtimeSpecifierFrom(fromDir, mainOutputDir, true) + '";');
		}

		var modules = collectAllReferencedModules();
		sortStrings(modules);

		var mi = 0;
		while (mi < modules.length) {
			var module = modules[mi];
			var names = collectNamesForModule(module);
			sortStrings(names);
			var isTest = isTestModuleFn != null ? isTestModuleFn(module) : false;
			var toFile = isTest
				? testOutputDir + "/" + module.split(".").join("/") + testSuffix
				: mainOutputDir + "/" + module.split(".").join("/") + ".ts";
			var relPath = computeRelativePath(fromDir, toFile);
			lines.push('import { ${importedNames(module, names)} } from "' + relPath + '";');
			mi = mi + 1;
		}
		if (testRunner == "bun" && runtimeTestNames.length > 0) {
			lines.push("setDefaultTimeout(Test.runnerTimeoutBudgetMs());");
		}
		return lines.length == 0 ? "" : lines.join("\n") + "\n";
	}

	/**
	 * Registers the top-level std.Fs lowering for one member (stdlib/17)
	 * and returns its name.
	 */
	public function fsHelper(member:String, source:String):String {
		var name = "fs" + member.charAt(0).toUpperCase() + member.substring(1);
		var i = 0;
		while (i < fsHelpers.length) {
			if (fsHelpers[i].name == name) {
				fsHelpers[i].source = source;
				return name;
			}
			i = i + 1;
		}
		fsHelpers.push({name: name, source: source});
		return name;
	}

	/**
	 * Registers a top-level std.Path lowering for one member and returns its name.
	 */
	public function pathHelper(member:String, source:String):String {
		var name = "path" + member.charAt(0).toUpperCase() + member.substring(1);
		var i = 0;
		while (i < pathHelpers.length) {
			if (pathHelpers[i].name == name) {
				pathHelpers[i].source = source;
				return name;
			}
			i = i + 1;
		}
		pathHelpers.push({name: name, source: source});
		return name;
	}

	/**
	 * Registers a top-level std.Process lowering for one member and returns its name.
	 */
	public function childProcessHelper(member:String, source:String):String {
		var name = "process" + member.charAt(0).toUpperCase() + member.substring(1);
		var i = 0;
		while (i < childProcessHelpers.length) {
			if (childProcessHelpers[i].name == name) {
				childProcessHelpers[i].source = source;
				return name;
			}
			i = i + 1;
		}
		childProcessHelpers.push({name: name, source: source});
		return name;
	}

	/** Renders the top-level std.Fs, std.Path, and std.Process helper declarations, names sorted. */
	public function renderFsHelpers():String {
		var names:Array<String> = [];
		var i = 0;
		while (i < fsHelpers.length) {
			names.push(fsHelpers[i].name);
			i = i + 1;
		}
		var pi = 0;
		while (pi < pathHelpers.length) {
			names.push(pathHelpers[pi].name);
			pi = pi + 1;
		}
		var ci = 0;
		while (ci < childProcessHelpers.length) {
			names.push(childProcessHelpers[ci].name);
			ci = ci + 1;
		}
		sortStrings(names);
		var lines:Array<String> = [];
		var ni = 0;
		while (ni < names.length) {
			var src = findAnyHelper(names[ni]);
			if (src != null) {
				lines.push(src);
			}
			ni = ni + 1;
		}
		return lines.length == 0 ? "" : lines.join("\n") + "\n";
	}

	/**
	 * Whether a runtime-import define value selects relative mode.
	 */
	public static function isRelativeSpecifier(name:String):Bool {
		return StringTools.startsWith(name, "./") || StringTools.startsWith(name, "../");
	}

	function runtimeSpecifierFrom(fromDir:String, toRoot:String, test:Bool):String {
		var emitDir = runtimeEmitDir();
		if (emitDir != null) {
			var entry = test ? emitPath(emitDir, "runtime/test.ts") : emitPath(emitDir, "runtime.ts");
			return computeRelativePath(fromDir, toRoot == "" ? entry : toRoot + "/" + entry);
		}
		var name = ctx.definedValue("runtime-import");
		if (name == null) {
			ctx.error("runtime-import define is required to reference the runtime package");
			return "";
		}
		if (!isRelativeSpecifier(name)) {
			return test ? name + "/test" : name;
		}
		ctx.error("relative runtime-import requires runtime-emit: the compiler must know where it wrote the runtime files");
		return "";
	}

	function runtimeEmitDir():Null<String> {
		var value = ctx.definedValue("runtime-emit");
		if (value == null || value == "none") {
			return null;
		}
		return value;
	}

	function requireRuntimeImportName(what:String):String {
		var name = ctx.definedValue("runtime-import");
		if (name == null) {
			ctx.error(
				"runtime-import define is required to reference the runtime package ("
				+ what
				+ "); the consumer's package identity is not derivable from the compilation and no default exists"
			);
			return "";
		}
		return name;
	}

	static function emitPath(dir:String, fileName:String):String {
		return dir == "." ? fileName : dir + "/" + fileName;
	}

	static function moduleDirPath(module:String):String {
		var segments = module.split(".");
		return segments.slice(0, segments.length - 1).join("/");
	}

	public static function computeRelativePath(fromDir:String, toFile:String):String {
		var fromRaw = fromDir.split("/");
		var fromParts:Array<String> = [];
		var fi = 0;
		while (fi < fromRaw.length) {
			if (fromRaw[fi].length > 0 && fromRaw[fi] != ".") {
				fromParts.push(fromRaw[fi]);
			}
			fi = fi + 1;
		}
		var toRaw = toFile.split("/");
		var toParts:Array<String> = [];
		var ti = 0;
		while (ti < toRaw.length) {
			if (toRaw[ti].length > 0 && toRaw[ti] != ".") {
				toParts.push(toRaw[ti]);
			}
			ti = ti + 1;
		}
		var shared = 0;
		while (shared < fromParts.length && shared < toParts.length && fromParts[shared] == toParts[shared]) {
			shared = shared + 1;
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < fromParts.length - shared) {
			parts.push("..");
			i = i + 1;
		}
		var j = shared;
		while (j < toParts.length) {
			parts.push(toParts[j]);
			j = j + 1;
		}
		var res = parts.join("/");
		return StringTools.startsWith(res, ".") ? res : "./" + res;
	}

	function collectAllReferencedModules():Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < valueNames.length) {
			if (out.indexOf(valueNames[i].module) < 0) {
				out.push(valueNames[i].module);
			}
			i = i + 1;
		}
		var j = 0;
		while (j < typeNames.length) {
			if (out.indexOf(typeNames[j].module) < 0) {
				out.push(typeNames[j].module);
			}
			j = j + 1;
		}
		return out;
	}

	function collectNamesForModule(module:String):Array<String> {
		var out:Array<String> = [];
		var values = findNameGroup(valueNames, module);
		if (values != null) {
			var i = 0;
			while (i < values.names.length) {
				if (out.indexOf(values.names[i]) < 0) {
					out.push(values.names[i]);
				}
				i = i + 1;
			}
		}
		var types = findNameGroup(typeNames, module);
		if (types != null) {
			var j = 0;
			while (j < types.names.length) {
				if (out.indexOf(types.names[j]) < 0) {
					out.push(types.names[j]);
				}
				j = j + 1;
			}
		}
		return out;
	}

	function findNameGroup(groups:Array<ImportModuleNames>, module:String):Null<ImportModuleNames> {
		var i = 0;
		while (i < groups.length) {
			if (groups[i].module == module) {
				return groups[i];
			}
			i = i + 1;
		}
		return null;
	}

	function findAliasGroup(module:String):Null<ImportModuleAliases> {
		var i = 0;
		while (i < aliases.length) {
			if (aliases[i].module == module) {
				return aliases[i];
			}
			i = i + 1;
		}
		return null;
	}

	function findAlias(module:String, name:String):Null<String> {
		var group = findAliasGroup(module);
		if (group == null) {
			return null;
		}
		var i = 0;
		while (i < group.entries.length) {
			if (group.entries[i].name == name) {
				return group.entries[i].alias;
			}
			i = i + 1;
		}
		return null;
	}

	function findFsHelper(name:String):Null<String> {
		var i = 0;
		while (i < fsHelpers.length) {
			if (fsHelpers[i].name == name) {
				return fsHelpers[i].source;
			}
			i = i + 1;
		}
		return null;
	}

	function findAnyHelper(name:String):Null<String> {
		var fsMatch = findFsHelper(name);
		if (fsMatch != null) {
			return fsMatch;
		}
		var pi = 0;
		while (pi < pathHelpers.length) {
			if (pathHelpers[pi].name == name) {
				return pathHelpers[pi].source;
			}
			pi = pi + 1;
		}
		var ci = 0;
		while (ci < childProcessHelpers.length) {
			if (childProcessHelpers[ci].name == name) {
				return childProcessHelpers[ci].source;
			}
			ci = ci + 1;
		}
		return null;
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

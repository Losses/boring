package brbr.targets.swift;

import brbr.pipeline.CompileContext;

/**
 * Tracks the runtime-package references of one generated Swift file. The
 * Swift target emits every module into one Swift module, so cross-module
 * references need no import statements; what remains of the import table
 * is the runtime-usage flag that gates Runtime.swift emission, platform
 * framework imports, host-edge helper keys, and the resident-purity rule.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftImports.hx`:
 * uses typed Arrays in place of generic map APIs and dynamic compare.
 */
class SwiftImports {
	public final selfModule:String;
	public final selfResident:Bool;

	final ctx:CompileContext;
	var needsFoundation:Bool;
	var needsSystemPackage:Bool;
	final runtimeNames:Array<String>;
	final runtimeTestNames:Array<String>;
	final hostEdges:Array<String>;
	final modules:Array<String>;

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

	/** Modules whose declarations are synthesized as target support. */
	static final GUARANTEED_STD_MODULES:Array<String> = [
		"std.UStringException",
		"std.UStringFault",
		"std.FsException",
		"std.FsError",
		"swift.Out",
		"swift.Buffer",
		"swift.ConstBuffer",
		"swift.Opaque",
		"swift.RawPointer"
	];

	public static function isResidentModule(module:String):Bool {
		return RESIDENT_MODULES.indexOf(module) >= 0 || RESIDENT_TEST_MODULES.indexOf(module) >= 0;
	}

	public static function isTestResidentModule(module:String):Bool {
		return RESIDENT_TEST_MODULES.indexOf(module) >= 0;
	}

	public static function isGuaranteedStdModule(module:String):Bool {
		return GUARANTEED_STD_MODULES.indexOf(module) >= 0;
	}

	public function new(selfModule:String, ctx:CompileContext) {
		this.selfModule = selfModule;
		this.selfResident = isResidentModule(selfModule);
		this.ctx = ctx;
		this.needsFoundation = false;
		this.needsSystemPackage = false;
		this.runtimeNames = [];
		this.runtimeTestNames = [];
		this.hostEdges = [];
		this.modules = [];
	}

	/** Records a runtime-symbol reference. */
	public function runtime(name:String):Void {
		if (selfResident) {
			return;
		}
		if (runtimeNames.indexOf(name) < 0) {
			runtimeNames.push(name);
		}
	}

	/** Records use of APIs supplied by Foundation. */
	public function foundation():Void {
		needsFoundation = true;
	}

	public function usesFoundation():Bool {
		return needsFoundation;
	}

	/** Records a reference to the swift-system package (stdlib/17). */
	public function systemPackage():Void {
		needsSystemPackage = true;
	}

	public function usesSystemPackage():Bool {
		return needsSystemPackage;
	}

	/** Records a platform module the generated file imports. */
	public function importModule(name:String):Void {
		if (modules.indexOf(name) < 0) {
			modules.push(name);
		}
	}

	/** The platform modules this file imports, sorted for stable output. */
	public function importedModuleNames():Array<String> {
		var out = modules.copy();
		sortStrings(out);
		return out;
	}

	/** Records a reference to one stdlib/17 host-edge helper. */
	public function hostEdge(name:String):Void {
		if (hostEdges.indexOf(name) < 0) {
			hostEdges.push(name);
		}
	}

	public function usesHostEdge(name:String):Bool {
		return hostEdges.indexOf(name) >= 0;
	}

	public function hostEdgeNames():Array<String> {
		var out = hostEdges.copy();
		sortStrings(out);
		return out;
	}

	/** Records a reference to a symbol of the test host entry. */
	public function runtimeTest(name:String):Void {
		if (runtimeTestNames.indexOf(name) < 0) {
			runtimeTestNames.push(name);
		}
	}

	/** Whether any runtime symbol was referenced from this module. */
	public function usesRuntime():Bool {
		return runtimeNames.length > 0 || runtimeTestNames.length > 0;
	}

	/** Whether any test-host symbol was referenced. */
	public function usesRuntimeTest():Bool {
		return runtimeTestNames.length > 0;
	}

	public function value(module:String, name:String):Void {
		checkPurity(module);
	}

	public function type(module:String, name:String):Void {
		checkPurity(module);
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

package brbr.pipeline;

import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.tast.CoreAst.TTarget;

/**
 * Classifies which layer owns a declared or runtime symbol across all five
 * brbr targets (Rust, TypeScript, Dart, Kotlin, Swift).
 *
 * Precedence order (highest first; first registration claims the name):
 *   1. SORuntimeBuiltin
 *   2. SOStdGuaranteed
 *   3. SOTestResident
 *   4. SOUserModule / SOTopLevelFunc
 *   5. SOExtern
 */
enum SymbolOwner {
	SORuntimeBuiltin(targetRuntimeFile:String);
	SOStdGuaranteed(moduleName:String);
	SOUserModule(moduleName:String);
	SOTestResident(moduleName:String);
	SOExtern(moduleName:String, targetSymbol:String);
	SOTopLevelFunc(moduleName:String, fnName:String);
}

/**
 * One symbol ownership record keyed primarily by `fullName`.
 */
typedef SymbolOwnershipEntry = {
	fullName:String,
	shortName:String,
	owner:SymbolOwner
}

/**
 * Target-aware decision for emitting an extern declaration.
 */
enum ExternEmitDecision {
	EEDEmit(symbolName:String);
	EEDSkipOwned(owner:SymbolOwner);
	EEDEmitQualified(qualifiedName:String, collidingOwner:SymbolOwner);
}

/**
 * Centralized, namespace-aware symbol ownership table replacing scattered
 * per-backend `RUNTIME_TYPE_NAMES`, `RESIDENT_MODULES`, `isGuaranteedStdModule`,
 * `isResidentModule`, and `collectNonExternTypes` checks.
 *
 * Boring self-hosting compliant: pure Arrays, explicit switch matching,
 * zero Dynamic/Reflect/Type/Map/EReg/Array.shift/unwrap/expect.
 */
class SymbolOwnershipTable {
	/**
	 * Top-level runtime types provided directly by target runtime files.
	 * Grounded in `SwiftCompiler.RUNTIME_TYPE_NAMES` (`Runtime.swift`).
	 */
	static final RUNTIME_TYPE_NAMES:Array<String> = [
		"Int64Halves",
		"BytesBuffer",
		"BoringThrownErr",
		"BoringResult",
		"EReg",
		"UStringFault",
		"UString",
		"TestFailure",
		"Test",
		"BoringArray",
		"ReadOnlyArray",
		"SortedMapTable",
		"SortedMapTableBuilder",
		"SortedMap",
		"SortedSetTable",
		"SortedSetTableBuilder",
		"SortedSet"
	];

	/** Resident runtime modules compiled into the target runtime library. */
	static final RESIDENT_MODULES:Array<String> = [
		"runtime.StringTools",
		"runtime.UString",
		"runtime.GraphemeWalk",
		"runtime.Graphemes",
		"runtime.SortedTable"
	];

	/** Resident test runtime modules emitted in test builds. */
	static final RESIDENT_TEST_MODULES:Array<String> = [
		"runtime.TestCore"
	];

	/** Standard library modules guaranteed present in generated output (shared). */
	static final BASE_GUARANTEED_STD_MODULES:Array<String> = [
		"std.UStringException",
		"std.UStringFault",
		"std.FsException",
		"std.FsError"
	];

	/** Additional Swift guaranteed stdlib / host-bridge modules (`SwiftImports.GUARANTEED_STD_MODULES`). */
	static final SWIFT_EXTRA_GUARANTEED_STD_MODULES:Array<String> = [
		"swift.Out",
		"swift.Buffer",
		"swift.ConstBuffer",
		"swift.Opaque",
		"swift.RawPointer"
	];

	/**
	 * Standard-library modules whose types and functions are lowered directly
	 * to each backend's native or runtime representation. They are excluded
	 * from standalone module emission and sibling user imports.
	 *
	 * Data-type modules (`std.FsError`, `std.FsException`,
	 * `std.UStringException`, `std.UStringFault`) are intentionally excluded
	 * because backends emit or guarantee them separately.
	 */
	static final RUNTIME_PROVIDED_STD_MODULES:Array<String> = [
		"std.Console",
		"std.Env",
		"std.Fs",
		"std.Functional",
		"std.Graphemes",
		"std.HashMap",
		"std.IntRange",
		"std.Process",
		"std.ReadOnlyArray",
		"std.Result",
		"std.ResultTools",
		"std.SortedMap",
		"std.SortedMapBuilder",
		"std.SortedSet",
		"std.SortedSetBuilder",
		"std.StringBuf",
		"std.Test",
		"std.UString",
		"std.UStringRT"
	];

	final entries:Array<SymbolOwnershipEntry>;
	final topLevelVars:Map<String, Bool>;

	public function new() {
		this.entries = [];
		this.topLevelVars = new Map<String, Bool>();
	}

	/** Builds a fully populated ownership table from an `IrView` in strict 5-level order. */
	public static function buildFromIrView(view:IrView, target:TTarget):SymbolOwnershipTable {
		var table = new SymbolOwnershipTable();

		// Level 1: Runtime builtins
		table.registerRuntimeBuiltins(target);

		// Level 2: Guaranteed standard library modules
		table.registerStdGuaranteed(target);

		// Level 3: Test-resident modules
		table.registerTestResidents(target);

		var modules = view.program.modules;

		// Level 4: User modules, resident modules, and @:topLevel / @:free static functions
		var mi = 0;
		while (mi < modules.length) {
			var mod = modules[mi];
			if (mod.name == "__extern__") {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerUserDecl(cls.fullName, cls.name, mod.name);
						}
						registerTopLevelStatics(table, cls.fullName, mod.name, cls.statics, cls.classKind == CKTopLevel);
					case IDInterface(iface):
						if (!IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerUserDecl(iface.fullName, iface.name, mod.name);
						}
					case IDEnum(en):
						if (!IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerUserDecl(en.fullName, en.name, mod.name);
						}
					case IDTypedef(def):
						if (!IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerUserDecl(def.fullName, def.name, mod.name);
						}
					case IDAbstract(abs):
						if (!IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerUserDecl(abs.fullName, abs.name, mod.name);
						}
						registerTopLevelStatics(table, abs.fullName, mod.name, abs.statics);
				}
				di = di + 1;
			}
			mi = mi + 1;
		}

		// Level 5: Extern declarations (__extern__ module or DeclMetaFlags.EXTERN)
		mi = 0;
		while (mi < modules.length) {
			var emod = modules[mi];
			var isExternMod = emod.name == "__extern__";
			var edi = 0;
			while (edi < emod.decls.length) {
				switch (emod.decls[edi]) {
					case IDClass(cls):
						if (isExternMod || IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerExtern(cls.fullName, cls.name, emod.name, cls.name);
						}
					case IDInterface(iface):
						if (isExternMod || IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerExtern(iface.fullName, iface.name, emod.name, iface.name);
						}
					case IDEnum(en):
						if (isExternMod || IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerExtern(en.fullName, en.name, emod.name, en.name);
						}
					case IDTypedef(def):
						if (isExternMod || IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerExtern(def.fullName, def.name, emod.name, def.name);
						}
					case IDAbstract(abs):
						if (isExternMod || IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
							table.registerExtern(abs.fullName, abs.name, emod.name, abs.name);
						}
				}
				edi = edi + 1;
			}
			mi = mi + 1;
		}

		return table;
	}

	static function registerTopLevelStatics(
		table:SymbolOwnershipTable,
		ownerFullName:String,
		moduleName:String,
		statics:Array<IrField>,
		isTopLevelOwner:Bool = false
	):Void {
		var i = 0;
		while (i < statics.length) {
			var sf = statics[i];
			switch (sf.kind) {
				case IFKMethod(_):
					if (isTopLevelOwner || IrView.hasMeta(sf.meta, ":topLevel") || IrView.hasMeta(sf.meta, ":free")) {
						table.registerTopLevelFunc(ownerFullName + "." + sf.name, moduleName, sf.name);
					}
				case IFKVar(_, _):
					if (isTopLevelOwner) {
						table.registerTopLevelVar(ownerFullName + "." + sf.name);
					}
			}
			i = i + 1;
		}
	}

	/** Level 1: Registers all target runtime builtin types (first-wins). */
	public function registerRuntimeBuiltins(target:TTarget):Void {
		var runtimeFile = runtimeFileFor(target);
		var names = runtimeBuiltinNames(target);
		var i = 0;
		while (i < names.length) {
			var name = names[i];
			registerFirstWins(name, name, SORuntimeBuiltin(runtimeFile));
			i = i + 1;
		}
	}

	/** Registers a single Level 1 runtime builtin entry (first-wins). */
	public function registerRuntimeBuiltin(fullName:String, shortName:String, targetRuntimeFile:String):Bool {
		return registerFirstWins(fullName, shortName, SORuntimeBuiltin(targetRuntimeFile));
	}

	/** Level 2: Registers guaranteed standard library modules for the target (first-wins). */
	public function registerStdGuaranteed(target:TTarget):Void {
		var mods = guaranteedStdModules(target);
		var i = 0;
		while (i < mods.length) {
			var modName = mods[i];
			registerFirstWins(modName, shortNameOf(modName), SOStdGuaranteed(modName));
			i = i + 1;
		}
	}

	/** Registers a single Level 2 guaranteed stdlib entry (first-wins). */
	public function registerStdGuaranteedEntry(fullName:String, shortName:String, moduleName:String):Bool {
		return registerFirstWins(fullName, shortName, SOStdGuaranteed(moduleName));
	}

	/** Level 3: Registers test-resident runtime modules for the target (first-wins). */
	public function registerTestResidents(target:TTarget):Void {
		var mods = testResidentModules(target);
		var i = 0;
		while (i < mods.length) {
			var modName = mods[i];
			registerFirstWins(modName, shortNameOf(modName), SOTestResident(modName));
			i = i + 1;
		}
	}

	/** Registers a single Level 3 test-resident entry (first-wins). */
	public function registerTestResident(fullName:String, shortName:String, moduleName:String):Bool {
		return registerFirstWins(fullName, shortName, SOTestResident(moduleName));
	}

	/** Level 4: Registers a user/source module declaration (first-wins). */
	public function registerUserDecl(fullName:String, shortName:String, moduleName:String):Bool {
		return registerFirstWins(fullName, shortName, SOUserModule(moduleName));
	}

	/** Level 4: Registers a `@:topLevel` or `@:free` static function (first-wins). */
	public function registerTopLevelFunc(fullName:String, moduleName:String, fnName:String):Bool {
		return registerFirstWins(fullName, fnName, SOTopLevelFunc(moduleName, fnName));
	}

	/** Level 5: Registers an extern declaration (first-wins; skipped if Levels 1-4 own `fullName`). */
	public function registerExtern(
		fullName:String,
		shortName:String,
		moduleName:String,
		targetSymbol:String
	):Bool {
		return registerFirstWins(fullName, shortName, SOExtern(moduleName, targetSymbol));
	}

	/**
	 * Looks up the ownership entry by exact `fullName`.
	 */
	public function lookup(fullName:String):Null<SymbolOwnershipEntry> {
		if (fullName == null || fullName == "") {
			return null;
		}
		var i = 0;
		while (i < entries.length) {
			if (entries[i].fullName == fullName) {
				return entries[i];
			}
			i = i + 1;
		}
		return null;
	}

	/** Returns the owner for `fullName`, or null when unregistered. */
	public function ownerOf(fullName:String):Null<SymbolOwner> {
		var entry = lookup(fullName);
		return entry != null ? entry.owner : null;
	}

	/** Looks up the first registered entry matching `shortName`. */
	public function lookupByShortName(shortName:String):Null<SymbolOwnershipEntry> {
		if (shortName == null || shortName == "") {
			return null;
		}
		var i = 0;
		while (i < entries.length) {
			if (entries[i].shortName == shortName) {
				return entries[i];
			}
			i = i + 1;
		}
		return null;
	}

	/** Returns a shallow copy of all registered entries in registration order. */
	public function allEntries():Array<SymbolOwnershipEntry> {
		return entries.copy();
	}

	/** Returns the total number of registered entries. */
	public function count():Int {
		return entries.length;
	}

	/**
	 * Decides whether and how an extern declaration should be emitted for `target`.
	 *
	 * - Primary key is always `fullName` across all 5 targets: any extern whose
	 *   `fullName` is already owned by Levels 1-4 returns `EEDSkipOwned`.
	 * - Namespaced targets (`TTRust`, `TTTypeScript`, `TTDart`, `TTKotlin`): never
	 *   suppress an `SOExtern` solely because another module shares `shortName`.
	 * - Flat-namespace target (`TTSwift`): detect `shortName` collisions against
	 *   Levels 1-4 and return a deterministic qualified name via `EEDEmitQualified`.
	 */
	public function shouldEmitExtern(
		fullName:String,
		shortName:String,
		target:TTarget
	):ExternEmitDecision {
		var existing = lookup(fullName);
		if (existing != null) {
			switch (existing.owner) {
				case SOExtern(_, targetSymbol):
					return checkFlatNamespaceCollision(fullName, targetSymbol, shortName, target);
				case _:
					return EEDSkipOwned(existing.owner);
			}
		}
		return checkFlatNamespaceCollision(fullName, shortName, shortName, target);
	}

	function checkFlatNamespaceCollision(
		fullName:String,
		emitSymbol:String,
		shortName:String,
		target:TTarget
	):ExternEmitDecision {
		switch (target) {
			case TTSwift:
				var colliding = findHigherTierByShortName(shortName);
				if (colliding != null) {
					return EEDEmitQualified(qualifyExternName(fullName, shortName), colliding.owner);
				}
				var externColliding = findOtherExternByShortName(fullName, shortName);
				if (externColliding != null) {
					return EEDEmitQualified(qualifyExternName(fullName, shortName), externColliding.owner);
				}
				return EEDEmit(emitSymbol);
			case TTRust, TTTypeScript, TTDart, TTKotlin:
				return EEDEmit(emitSymbol);
		}
	}

	function findOtherExternByShortName(fullName:String, shortName:String):Null<SymbolOwnershipEntry> {
		if (shortName == null || shortName == "") {
			return null;
		}
		var i = 0;
		while (i < entries.length) {
			var e = entries[i];
			if (e.shortName == shortName && e.fullName != fullName) {
				switch (e.owner) {
					case SOExtern(_, _):
						return e;
					case _:
				}
			}
			i = i + 1;
		}
		return null;
	}

	function findHigherTierByShortName(shortName:String):Null<SymbolOwnershipEntry> {
		if (shortName == null || shortName == "") {
			return null;
		}
		var i = 0;
		while (i < entries.length) {
			var e = entries[i];
			if (e.shortName == shortName && isOwnedNonExtern(e.owner)) {
				return e;
			}
			i = i + 1;
		}
		return null;
	}

	static function isOwnedNonExtern(owner:SymbolOwner):Bool {
		return switch (owner) {
			case SOExtern(_, _): false;
			case SORuntimeBuiltin(_),
				SOStdGuaranteed(_),
				SOTestResident(_),
				SOUserModule(_),
				SOTopLevelFunc(_, _):
				true;
		};
	}

	/** Returns true when `fullName` is registered as a `@:topLevel` / `@:free` function. */
	public function isTopLevelFunc(fullName:String):Bool {
		return resolveTopLevelFunc(fullName) != null;
	}

	/** Registers a top-level var/const field belonging to a `CKTopLevel` module class. */
	public function registerTopLevelVar(fullName:String):Void {
		topLevelVars.set(fullName, true);
	}

	/** Returns true when `fullName` is a top-level var/const field on a `CKTopLevel` module class. */
	public function isTopLevelVar(fullName:String):Bool {
		return topLevelVars.exists(fullName);
	}

	/**
	 * Resolves `{moduleName, fnName}` for a `@:topLevel` / `@:free` function,
	 * or null when `fullName` is not registered as `SOTopLevelFunc`.
	 */
	public function resolveTopLevelFunc(fullName:String):Null<{moduleName:String, fnName:String}> {
		var entry = lookup(fullName);
		if (entry == null) {
			return null;
		}
		return switch (entry.owner) {
			case SOTopLevelFunc(moduleName, fnName):
				{moduleName: moduleName, fnName: fnName};
			case _:
				null;
		};
	}

	function registerFirstWins(fullName:String, shortName:String, owner:SymbolOwner):Bool {
		if (fullName == null || fullName == "") {
			return false;
		}
		if (lookup(fullName) != null) {
			return false;
		}
		var resolvedShort = (shortName != null && shortName != "") ? shortName : shortNameOf(fullName);
		entries.push({
			fullName: fullName,
			shortName: resolvedShort,
			owner: owner
		});
		return true;
	}

	/** Returns the target's canonical runtime source filename. */
	public static function runtimeFileFor(target:TTarget):String {
		return switch (target) {
			case TTRust: "runtime.rs";
			case TTTypeScript: "runtime.ts";
			case TTDart: "runtime.dart";
			case TTKotlin: "Runtime.kt";
			case TTSwift: "Runtime.swift";
		};
	}

	/** Returns the list of top-level runtime builtin type names for `target`. */
	public static function runtimeBuiltinNames(target:TTarget):Array<String> {
		return switch (target) {
			case TTSwift, TTRust, TTTypeScript, TTDart, TTKotlin:
				RUNTIME_TYPE_NAMES.copy();
		};
	}

	/** Returns guaranteed standard library modules for `target`. */
	public static function guaranteedStdModules(target:TTarget):Array<String> {
		var out = BASE_GUARANTEED_STD_MODULES.copy();
		switch (target) {
			case TTSwift:
				var i = 0;
				while (i < SWIFT_EXTRA_GUARANTEED_STD_MODULES.length) {
					out.push(SWIFT_EXTRA_GUARANTEED_STD_MODULES[i]);
					i = i + 1;
				}
			case TTRust, TTTypeScript, TTDart, TTKotlin:
		}
		return out;
	}

	/** Returns resident runtime modules for `target`. */
	public static function residentModules(target:TTarget):Array<String> {
		return switch (target) {
			case TTRust:
				var out = RESIDENT_MODULES.copy();
				var i = 0;
				while (i < RESIDENT_TEST_MODULES.length) {
					out.push(RESIDENT_TEST_MODULES[i]);
					i = i + 1;
				}
				out;
			case TTTypeScript, TTDart, TTKotlin, TTSwift:
				RESIDENT_MODULES.copy();
		};
	}

	/** Returns test-resident modules for `target`. */
	public static function testResidentModules(target:TTarget):Array<String> {
		return switch (target) {
			case TTRust, TTTypeScript, TTDart, TTKotlin, TTSwift:
				RESIDENT_TEST_MODULES.copy();
		};
	}

	/** Returns true if `moduleName` is a resident runtime or test-resident module. */
	public static function isResidentModule(moduleName:String):Bool {
		return RESIDENT_MODULES.indexOf(moduleName) >= 0
			|| RESIDENT_TEST_MODULES.indexOf(moduleName) >= 0;
	}

	/** Returns true if `moduleName` is a test-resident runtime module. */
	public static function isTestResidentModule(moduleName:String):Bool {
		return RESIDENT_TEST_MODULES.indexOf(moduleName) >= 0;
	}

	/**
	 * Returns true if `moduleName` is a runtime-provided stdlib module that
	 * backends must not emit as a standalone file or import as a sibling module.
	 */
	public static function isRuntimeProvidedStdModule(moduleName:String):Bool {
		return RUNTIME_PROVIDED_STD_MODULES.indexOf(moduleName) >= 0;
	}

	/** Returns true if `moduleName` is a guaranteed stdlib module for `target`. */
	public static function isGuaranteedStdModule(moduleName:String, target:TTarget):Bool {
		if (BASE_GUARANTEED_STD_MODULES.indexOf(moduleName) >= 0) {
			return true;
		}
		return switch (target) {
			case TTSwift: SWIFT_EXTRA_GUARANTEED_STD_MODULES.indexOf(moduleName) >= 0;
			case TTRust, TTTypeScript, TTDart, TTKotlin: false;
		};
	}

	/** Extracts the short unqualified name from a dotted `fullName`. */
	public static function shortNameOf(fullName:String):String {
		if (fullName == null) {
			return "";
		}
		var dot = fullName.lastIndexOf(".");
		return dot >= 0 ? fullName.substr(dot + 1) : fullName;
	}

	/** Extracts the module/package prefix from a dotted `fullName`, or empty string. */
	public static function moduleOf(fullName:String):String {
		if (fullName == null) {
			return "";
		}
		var dot = fullName.lastIndexOf(".");
		return dot >= 0 ? fullName.substr(0, dot) : "";
	}

	/**
	 * Produces a deterministic module-qualified identifier for flat-namespace
	 * targets (Swift) when an extern's `shortName` collides with a Level 1-4 owner.
	 */
	public static function qualifyExternName(fullName:String, shortName:String):String {
		if (fullName == null || fullName == "") {
			return shortName;
		}
		var buf = new StringBuf();
		var i = 0;
		while (i < fullName.length) {
			var ch = fullName.charAt(i);
			if (ch == ".") {
				buf.add("__");
			} else if (isIdentChar(ch)) {
				buf.add(ch);
			} else {
				buf.add("_");
			}
			i = i + 1;
		}
		var result = buf.toString();
		if (result == shortName) {
			return "extern__" + result;
		}
		return result;
	}

	static function isIdentChar(ch:String):Bool {
		if (ch.length == 0) {
			return false;
		}
		var code = ch.charCodeAt(0);
		if (code == null) {
			return false;
		}
		return (code >= 48 && code <= 57)
			|| (code >= 65 && code <= 90)
			|| (code >= 97 && code <= 122)
			|| code == 95;
	}
}

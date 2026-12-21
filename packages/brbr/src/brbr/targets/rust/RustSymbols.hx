package brbr.targets.rust;

import brbr.pipeline.CompileContext;

/**
 * Identifies a declared symbol by its Haxe module and raw class/enum/typedef
 * name. Two payload enums (or two exception classes) can live in one Haxe
 * module; keying by "module.name" keeps them distinct.
 */
typedef SymbolRef = {
	var module:String;
	var name:String;
}

typedef SymbolReferenceRecord = {
	ref:SymbolRef,
	fromModule:String
}

typedef ModuleReferenceRecord = {
	fromModule:String,
	targetModule:String
}

typedef SymbolDefinitionRecord = {
	key:String,
	ref:SymbolRef
}

typedef PayloadEnumRedirect = {
	key:String,
	emittedModule:String
}

/**
 * Instance-based reference-definition resolution tracker for Rust emission.
 *
 * Every refer() call registers a reference record (who referred what from
 * where) and returns the Rust path text. Every emitted() call registers a
 * definition (which symbol was written into the output). checkAll() runs at
 * the end of generation and fails any reference that matches no definition,
 * unless -D rust_refer_ablate is active.
 *
 * Pure Boring migration of `rustcompiler/RustSymbols.hx`
 * using instance-based typed Arrays and `CompileContext`.
 */
class RustSymbols {
	/**
	 * Prefix markers for a path that crosses the generated crate split.
	 * A test-unit source renders main-unit targets with MAIN_PREFIX and
	 * test-unit targets with TEST_PREFIX; the writer substitutes the
	 * library crate name or the test-support crate name. Main-unit
	 * sources keep plain crate:: paths.
	 */
	public static final MAIN_PREFIX = "\u0001MAIN::";
	public static final TEST_PREFIX = "\u0001TEST::";
	public static final SUPPORT_PREFIX = "\u0001SUPPORT::";

	final packageDependencies:Null<PackageDependencies>;
	final isTestModuleFn:Null<String->Bool>;
	final ctx:Null<CompileContext>;

	final references:Array<SymbolReferenceRecord>;
	final moduleReferences:Array<ModuleReferenceRecord>;
	final moduleReferenceKeys:Array<String>;
	final definitions:Array<SymbolDefinitionRecord>;
	final payloadEnumModules:Array<PayloadEnumRedirect>;
	final testModules:Array<String>;
	final mainEmittedTestModules:Array<String>;

	public function new(
		?packageDependencies:PackageDependencies,
		?isTestModuleFn:String->Bool,
		?ctx:CompileContext
	) {
		this.packageDependencies = packageDependencies;
		this.isTestModuleFn = isTestModuleFn;
		this.ctx = ctx;

		this.references = [];
		this.moduleReferences = [];
		this.moduleReferenceKeys = [];
		this.definitions = [];
		this.payloadEnumModules = [];
		this.testModules = [];
		this.mainEmittedTestModules = [];
	}

	public static function identityKey(module:String, name:String):String {
		return module + "." + name;
	}

	public function addTestModule(module:String):Void {
		if (testModules.indexOf(module) < 0) {
			testModules.push(module);
		}
	}

	public function addMainEmittedTestModule(module:String):Void {
		if (mainEmittedTestModules.indexOf(module) < 0) {
			mainEmittedTestModules.push(module);
		}
	}

	public function registerPayloadEnumModule(module:String, name:String, emittedModule:String):Void {
		var key = identityKey(module, name);
		var i = 0;
		while (i < payloadEnumModules.length) {
			if (payloadEnumModules[i].key == key) {
				payloadEnumModules[i].emittedModule = emittedModule;
				return;
			}
			i = i + 1;
		}
		payloadEnumModules.push({key: key, emittedModule: emittedModule});
	}

	public function payloadEnumEmittedIn(module:String, name:String):Null<String> {
		var key = identityKey(module, name);
		var i = 0;
		while (i < payloadEnumModules.length) {
			if (payloadEnumModules[i].key == key) {
				return payloadEnumModules[i].emittedModule;
			}
			i = i + 1;
		}
		return null;
	}

	public function payloadEnumEmittedForModule(module:String):Null<String> {
		var prefix = module + ".";
		var i = 0;
		while (i < payloadEnumModules.length) {
			if (StringTools.startsWith(payloadEnumModules[i].key, prefix)) {
				return payloadEnumModules[i].emittedModule;
			}
			i = i + 1;
		}
		return null;
	}

	/** True when the module is a test-unit module emitted outside the library. */
	public function isTestTarget(module:String):Bool {
		if (mainEmittedTestModules.indexOf(module) >= 0) {
			return false;
		}
		if (StringTools.endsWith(module, "TestSupport")) {
			return true;
		}
		return isTestModuleFn != null ? isTestModuleFn(module) : false;
	}

	/** True when the module is emitted into a test crate. */
	public function isTestSource(module:String):Bool {
		if (mainEmittedTestModules.indexOf(module) >= 0) {
			return false;
		}
		if (module == "tests") {
			return true;
		}
		if (StringTools.endsWith(module, "TestSupport")) {
			return true;
		}
		return isTestModuleFn != null ? isTestModuleFn(module) : false;
	}

	/** Clears the per-compilation reference state. */
	public function resetReferences():Void {
		while (references.length > 0) {
			references.pop();
		}
		while (moduleReferences.length > 0) {
			moduleReferences.pop();
		}
		while (moduleReferenceKeys.length > 0) {
			moduleReferenceKeys.pop();
		}
	}

	/** Records that fromModule's rendered source names targetModule. */
	public function recordModuleReference(fromModule:String, targetModule:String):Void {
		if (fromModule == null || targetModule == null || fromModule == targetModule) {
			return;
		}
		var key = fromModule + "|" + targetModule;
		if (moduleReferenceKeys.indexOf(key) >= 0) {
			return;
		}
		moduleReferenceKeys.push(key);
		moduleReferences.push({fromModule: fromModule, targetModule: targetModule});
	}

	/** The recorded module-to-module references, for the file split. */
	public function recordedModuleReferences():Array<ModuleReferenceRecord> {
		return moduleReferences.copy();
	}

	/**
	 * Register a reference and return the crate-qualified Rust path.
	 * Applies payload-enum emitted-module redirection when registered.
	 */
	public function refer(ref:SymbolRef, fromModule:String):String {
		references.push({ref: ref, fromModule: fromModule});
		var redirected = payloadEnumEmittedIn(ref.module, ref.name);
		var targetModule = redirected != null ? redirected : ref.module;
		if (targetModule == fromModule) {
			return RustImports.emittedTypeName(ref.name);
		}
		var prefix = isTestSource(fromModule)
			? (isTestTarget(targetModule)
				? (testModules.indexOf(fromModule) >= 0 ? SUPPORT_PREFIX : TEST_PREFIX)
				: MAIN_PREFIX)
			: "crate::";
		return prefix
			+ RustImports.moduleToRustPath(targetModule)
			+ "::"
			+ RustImports.emittedTypeName(ref.name);
	}

	/**
	 * Return the crate path of a non-type Rust item (a generated helper
	 * function or a static/const item) without registering a symbol
	 * reference.
	 */
	public function path(module:String, name:String, ?fromModule:String):String {
		var provided = packageDependencies != null ? packageDependencies.crateOf(module, ctx) : null;
		if (fromModule != null) {
			if (module == fromModule) {
				return name;
			}
			recordModuleReference(fromModule, module);
			if (provided != null) {
				return provided + "::" + RustImports.moduleToRustPath(module) + "::" + name;
			}
			var prefix = isTestSource(fromModule)
				? (isTestTarget(module)
					? (testModules.indexOf(fromModule) >= 0 ? SUPPORT_PREFIX : TEST_PREFIX)
					: MAIN_PREFIX)
				: "crate::";
			return prefix + RustImports.moduleToRustPath(module) + "::" + name;
		}
		if (provided != null) {
			return provided + "::" + RustImports.moduleToRustPath(module) + "::" + name;
		}
		return "crate::" + RustImports.moduleToRustPath(module) + "::" + name;
	}

	/**
	 * The path of a raw type name (a synthetic fault union member), with
	 * the same same-module rule as path().
	 */
	public function typePath(module:String, name:String, fromModule:String):String {
		if (module == fromModule) {
			return name;
		}
		recordModuleReference(fromModule, module);
		var provided = packageDependencies != null ? packageDependencies.crateOf(module, ctx) : null;
		if (provided != null) {
			return provided + "::" + RustImports.moduleToRustPath(module) + "::" + name;
		}
		var prefix = isTestSource(fromModule)
			? (isTestTarget(module) ? TEST_PREFIX : MAIN_PREFIX)
			: "crate::";
		return prefix + RustImports.moduleToRustPath(module) + "::" + name;
	}

	/** Register a definition that has been emitted into the output. */
	public function emitted(ref:SymbolRef):Void {
		var key = identityKey(ref.module, ref.name);
		var i = 0;
		while (i < definitions.length) {
			if (definitions[i].key == key) {
				definitions[i].ref = ref;
				return;
			}
			i = i + 1;
		}
		definitions.push({key: key, ref: ref});
	}

	public function hasDefinition(key:String):Bool {
		var i = 0;
		while (i < definitions.length) {
			if (definitions[i].key == key) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	/**
	 * Verify every reference matches a registered definition.
	 * Skipped when -D rust_refer_ablate is defined.
	 */
	public function checkAll(context:CompileContext):Void {
		if (context.defined("rust_refer_ablate")) {
			return;
		}
		var i = 0;
		while (i < references.length) {
			var rec = references[i];
			var key = identityKey(rec.ref.module, rec.ref.name);
			if (!hasDefinition(key)) {
				context.error(
					"unresolved symbol: "
					+ rec.ref.module
					+ "."
					+ rec.ref.name
					+ " (referred from "
					+ rec.fromModule
					+ ")"
				);
			}
			i = i + 1;
		}
	}
}

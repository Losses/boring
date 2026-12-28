package brbr.targets.kotlin;

import bir.IrAst.IrClassDecl;
import bir.IrTypes.IrType;

typedef StringPairEntry = {
	key:String,
	value:String
}

typedef StructTypedefRef = {
	module:String,
	name:String
}

typedef StructTypedefMapEntry = {
	signature:String,
	ref:StructTypedefRef
}

typedef ReachableTypeEntry = {
	key:String,
	ty:IrType
}

typedef TestClassRecord = {
	key:String,
	cls:IrClassDecl,
	funcs:Array<String>,
	flush:Null<String>
}

typedef TestEntryClassRecord = {
	key:String,
	cls:IrClassDecl,
	entry:String
}

/**
 * State shared by the emitters of one Kotlin compilation: shim usage
 * tracked for demand-driven runtime emission, the payload-enum linkage
 * of the sealed error fold, the structure-to-typedef index backing
 * nominal object literals, test reachable types, and JVM access grants.
 *
 * Uses typed Array tables and instance-based fields with zero mutable
 * static globals.
 */
class KotlinEmissionState {
	/** Shim file paths (no extension) referenced by emitted code. */
	public final shimsUsed:Array<String>;

	/** Payload-enum module to the exception class that folded it. */
	public final payloadEnumOwners:Array<StringPairEntry>;

	/** Exception-class module to the payload enum module it folds. */
	public final exceptionPayloads:Array<StringPairEntry>;

	/** Anonymous-structure signature to the typedef naming it. */
	public final structTypedefs:Array<StructTypedefMapEntry>;

	/** Synthetic abstract-implementation classes whose statics are referenced. */
	public final referencedImpls:Array<String>;

	/** Types reachable at test assertion call sites for type-guided helpers. */
	public final testReachableTypes:Array<ReachableTypeEntry>;

	/** Test classes compiled with their `@:test` methods. */
	public final testClasses:Array<TestClassRecord>;

	/** Classes carrying a conventional test entry without `@:test` methods. */
	public final testEntryClasses:Array<TestEntryClassRecord>;

	/** Whether any compiled module referenced `std.Process.args`. */
	public var processArgsReferenced:Bool;

	/** Guaranteed std modules that reached compilation only via scope bypass. */
	public final outOfScopeGuaranteedStd:Array<String>;

	/** Package-qualified top-level constant name to owning declaration. */
	public final topLevelConstOwners:Array<StringPairEntry>;

	/** Static fields initialized to null despite non-null Haxe type (`module:field`). */
	public final nullInitializedFields:Array<String>;

	/** Class full name to declaring module name (for cross-unit smart-cast checks). */
	public final classModules:Array<StringPairEntry>;

	/** Modules placed in the test compilation unit when `kotlin-test-output` is set. */
	public final testUnitModules:Array<String>;

	/** Private static members widened to `internal` for inlined defaults. */
	public final accessGrants:KotlinAccessGrants;

	public function new() {
		this.shimsUsed = [];
		this.payloadEnumOwners = [];
		this.exceptionPayloads = [];
		this.structTypedefs = [];
		this.referencedImpls = [];
		this.testReachableTypes = [];
		this.testClasses = [];
		this.testEntryClasses = [];
		this.processArgsReferenced = false;
		this.outOfScopeGuaranteedStd = [];
		this.topLevelConstOwners = [];
		this.nullInitializedFields = [];
		this.classModules = [];
		this.testUnitModules = [];
		this.accessGrants = new KotlinAccessGrants();
	}

	public function markShimUsed(module:String):Void {
		if (shimsUsed.indexOf(module) < 0) {
			shimsUsed.push(module);
		}
	}

	public function isShimUsed(module:String):Bool {
		return shimsUsed.indexOf(module) >= 0;
	}

	public function setPayloadEnumOwner(enumModule:String, owner:String):Void {
		setPair(payloadEnumOwners, enumModule, owner);
	}

	public function getPayloadEnumOwner(enumModule:String):Null<String> {
		return getPair(payloadEnumOwners, enumModule);
	}

	public function setExceptionPayload(exceptionModule:String, payloadModule:String):Void {
		setPair(exceptionPayloads, exceptionModule, payloadModule);
	}

	public function getExceptionPayload(exceptionModule:String):Null<String> {
		return getPair(exceptionPayloads, exceptionModule);
	}

	public function setStructTypedef(signature:String, module:String, name:String):Void {
		var i = 0;
		while (i < structTypedefs.length) {
			if (structTypedefs[i].signature == signature) {
				// Keep the first registered canonical typedef for this structural signature
				// so structurally identical typedefs (e.g. I64Pair / U64Pair) unify.
				return;
			}
			i = i + 1;
		}
		structTypedefs.push({signature: signature, ref: {module: module, name: name}});
	}

	public function getStructTypedef(signature:String):Null<StructTypedefRef> {
		var i = 0;
		while (i < structTypedefs.length) {
			if (structTypedefs[i].signature == signature) {
				return structTypedefs[i].ref;
			}
			i = i + 1;
		}
		return null;
	}

	public function markReferencedImpl(fullName:String):Void {
		if (referencedImpls.indexOf(fullName) < 0) {
			referencedImpls.push(fullName);
		}
	}

	public function isReferencedImpl(fullName:String):Bool {
		return referencedImpls.indexOf(fullName) >= 0;
	}

	public function setTestReachableType(key:String, ty:IrType):Void {
		var i = 0;
		while (i < testReachableTypes.length) {
			if (testReachableTypes[i].key == key) {
				testReachableTypes[i].ty = ty;
				return;
			}
			i = i + 1;
		}
		testReachableTypes.push({key: key, ty: ty});
	}

	public function markOutOfScopeGuaranteedStd(module:String):Void {
		if (outOfScopeGuaranteedStd.indexOf(module) < 0) {
			outOfScopeGuaranteedStd.push(module);
		}
	}

	public function isOutOfScopeGuaranteedStd(module:String):Bool {
		return outOfScopeGuaranteedStd.indexOf(module) >= 0;
	}

	public function setTopLevelConstOwner(key:String, owner:String):Void {
		setPair(topLevelConstOwners, key, owner);
	}

	public function getTopLevelConstOwner(key:String):Null<String> {
		return getPair(topLevelConstOwners, key);
	}

	public function registerNullInitializedField(key:String):Void {
		if (nullInitializedFields.indexOf(key) < 0) {
			nullInitializedFields.push(key);
		}
	}

	public function isNullInitializedField(key:String):Bool {
		return nullInitializedFields.indexOf(key) >= 0;
	}

	public function setClassModule(fullName:String, moduleName:String):Void {
		setPair(classModules, fullName, moduleName);
	}

	public function moduleOfClass(fullName:String):String {
		var mapped = getPair(classModules, fullName);
		return mapped != null ? mapped : fullName;
	}

	public function markTestUnitModule(moduleName:String):Void {
		if (testUnitModules.indexOf(moduleName) < 0) {
			testUnitModules.push(moduleName);
		}
	}

	public function isTestUnitModule(moduleName:String):Bool {
		return testUnitModules.indexOf(moduleName) >= 0;
	}

	static function setPair(table:Array<StringPairEntry>, key:String, value:String):Void {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				table[i].value = value;
				return;
			}
			i = i + 1;
		}
		table.push({key: key, value: value});
	}

	static function getPair(table:Array<StringPairEntry>, key:String):Null<String> {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				return table[i].value;
			}
			i = i + 1;
		}
		return null;
	}
}

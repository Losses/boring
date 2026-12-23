package brbr.targets.rust;

import bir.IrAst.IrClassDecl;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.policy.SemanticPolicy.RepresentationPlan;
import brbr.targets.rust.RustSymbols.SymbolRef;

typedef StringPairEntry = {
	key:String,
	value:String
}

typedef SymbolRefEntry = {
	key:String,
	value:SymbolRef
}

typedef SymbolRefListEntry = {
	key:String,
	value:Array<SymbolRef>
}

typedef RepresentationPlanEntry = {
	key:String,
	value:RepresentationPlan
}

typedef StringListEntry = {
	key:String,
	value:Array<String>
}

typedef IntListEntry = {
	key:String,
	value:Array<Int>
}

typedef IntStringEntry = {
	key:Int,
	value:String
}

typedef InterfaceMethodShape = {
	isFallible:Bool,
	isMutating:Bool,
	errorModule:Null<String>,
	errorName:Null<String>
}

typedef InterfaceMethodShapeEntry = {
	key:String,
	value:InterfaceMethodShape
}

typedef FieldProjectionEntry = {
	key:String,
	engineName:String,
	fields:Array<{name:String, snake:String}>
}

typedef SyntheticErrorMemberDecl = {
	name:String,
	members:Array<SymbolRef>
}

typedef SyntheticErrorModuleEntry = {
	module:String,
	decls:Array<SyntheticErrorMemberDecl>
}

typedef SyntheticErrorVariantEntry = {
	errorName:String,
	variants:Array<StringPairEntry>
}

typedef GrowthVariantEntry = {
	calleePath:String,
	calleeName:String,
	variant:String
}

typedef EnumGrowthEntry = {
	key:String,
	items:Array<GrowthVariantEntry>
}

typedef TypeEntry = {
	key:String,
	ty:IrType
}

/**
 * Emission state shared across modules for the Rust target.
 *
 * Pure Boring migration of `rustcompiler/RustEmissionState.hx`.
 * All state is instance-based (zero mutable static globals) and uses typed
 * `Array` registries.
 */
class RustEmissionState {
	/**
	 * Unique key for a declared type: its module path plus its own name.
	 */
	public static inline function identityKey(module:String, name:String):String {
		return module + "." + name;
	}

	/**
	 * ThrowFaultVariantGrowth identity predicate.
	 */
	public static function throwGrowthKey(fnError:Null<SymbolRef>, memberName:String):Null<String> {
		if (fnError == null || !StringTools.endsWith(fnError.name, "Fault")) {
			return null;
		}
		if (fnError.name == memberName) {
			return null;
		}
		return identityKey(fnError.module, fnError.name);
	}

	/** The module component of an identityKey-constructed key. */
	public static function moduleOfIdentity(identity:String):String {
		final idx = identity.lastIndexOf(".");
		return idx < 0 ? "" : identity.substr(0, idx);
	}

	public static function interfaceMethodKey(module:String, name:String, method:String):String {
		return module + "." + name + "." + method;
	}

	public static function funcKey(module:String, name:String, isStatic:Bool):String {
		return module + "::" + (isStatic ? "s." : "i.") + name;
	}

	public static function handleClassKey(cls:IrClassDecl):String {
		return identityKey(moduleOfClass(cls), cls.name);
	}

	static function moduleOfClass(cls:IrClassDecl):String {
		return cls.pack.length > 0 ? cls.pack.join(".") + "." + cls.name : cls.name;
	}

	public static function runtimeShimIsFallible(name:String):Bool {
		return name == "readU16" || name == "readU32" || name == "readF64" || name == "readAscii" || name == "ensureRemaining";
	}

	public static function stdFsFallibleMember(module:String, name:String):Bool {
		if (module != "std.Fs") {
			return false;
		}
		return switch (name) {
			case "readText" | "writeText" | "appendText" | "makeDirs" | "readDir" | "deleteFile" | "deleteTree" | "rename": true;
			case _: false;
		};
	}

	public static function nodeFsExternFallibleMember(cls:IrClassDecl, name:String):Bool {
		if (name != "mkdirSync" && name != "writeFileSync") {
			return false;
		}
		return cls.name == "NodeFileSystem" || IrView.hasMeta(cls.meta, ":jsRequire");
	}

	/** Maps payload enum identity to its owning exception class name. */
	public final payloadEnumOwners:Array<StringPairEntry>;

	/**
	 * Set while emitting one instance member, true when that member's body
	 * formats a class type parameter for printing.
	 */
	public var memberPrintsTypeParam:Bool = false;

	/** Representation plans already decided for this compilation. */
	public final representationPlans:Array<RepresentationPlanEntry>;

	/** Maps payload enum identity to its owning exception class module path. */
	public final payloadEnumModules:Array<StringPairEntry>;

	/** Maps exception class identity ("module.name") to its payload enum's module path. */
	public final exceptionPayloads:Array<StringPairEntry>;

	/** Maps exception class identity to the declared name of its payload enum. */
	public final exceptionPayloadNames:Array<StringPairEntry>;

	/** Maps payload enum identity to the enum's declared name. */
	public final payloadEnumNames:Array<StringPairEntry>;

	/** Maps exception class ("<class module>::<class name>") to its payload enum ref. */
	public final exceptionPayloadEnums:Array<SymbolRefEntry>;

	/** Message-only exception classes represented by their own Rust error enum. */
	public final messageOnlyExceptions:Array<StringPairEntry>;

	/** Exception classes a rethrow names inside a growth-variant payload. */
	public final exceptionClassRefs:Array<String>;

	/** Maps anonymous structure signatures to their defining typedef name and module. */
	public final structTypedefs:Array<SymbolRefEntry>;

	/** Synthetic abstract-implementation classes referenced by generated code. */
	public final referencedImpls:Array<String>;

	/** Private static functions reachable from emitted code. */
	public final referencedStatics:Array<String>;

	/** Standard-library shims used during compilation. */
	public final shimsUsed:Array<String>;

	/** Error enum module and name for Result<T, Error>. */
	public var errorModule:Null<String> = null;
	public var errorName:Null<String> = null;
	public var overflowVariant:Null<String> = null;

	/** Payload enum modules that define a CountOverflow variant. */
	public final countOverflowEnums:Array<String>;

	/** Functions that can throw, with the error enum they throw, keyed by funcKey. */
	public final funcErrorEnums:Array<SymbolRefEntry>;

	/** Functions the fallibility scan observed. */
	public final funcErrorKnown:Array<String>;

	public final escapingHandleMethods:Array<String>;

	/**
	 * Index of the escaping scan by class: "<module>::<name>" for every class
	 * with at least one escaping method (instance-based in Boring).
	 */
	public final escapingHandleClassKeys:Array<String>;

	/** Adapter structs already emitted for one class. */
	public final emittedAdapterStructs:Array<String>;

	public final interfaceMethodShapes:Array<InterfaceMethodShapeEntry>;

	/** Extension-method claims by receiver type. */
	public final extensionMethodClaims:Array<StringListEntry>;

	/** Functions whose reachable error set requires a per-function union. */
	public final funcEnumConflicts:Array<String>;

	/** Complete reachable payload set for each fallible function. */
	public final funcErrorUnionMembers:Array<SymbolRefListEntry>;

	/** Resolved Result error type for each fallible function. */
	public final funcErrorTypes:Array<SymbolRefEntry>;

	/** Synthetic union members, grouped by owning Haxe module. */
	public final syntheticErrorEnums:Array<SyntheticErrorModuleEntry>;

	public final syntheticErrorVariants:Array<SyntheticErrorVariantEntry>;

	public final emittedSyntheticErrorModules:Array<String>;

	/** Fallible-block parameters per funcKey. */
	public final fallibleBlockParams:Array<IntListEntry>;

	/** Field-projection map per funcKey. */
	public final fieldProjections:Array<FieldProjectionEntry>;

	/** Fallible-block region error names, keyed by `funcKey#paramIndex`. */
	public final fallibleBlockRegions:Array<StringPairEntry>;

	/** Local variables bound to a function literal for a fallible-block slot. */
	public final fallibleBlockLocalSlots:Array<IntStringEntry>;

	/** Growth variants registered against declared fault enums. */
	public final enumGrowth:Array<EnumGrowthEntry>;

	public final recordCloneTypes:Array<String>;

	/** Sealed interfaces whose implementors all derive Clone. */
	public final sealedCloneInterfaces:Array<String>;

	/** Types reachable at test assertion call sites. */
	public final testReachableTypes:Array<TypeEntry>;

	/** Modules containing @:test methods. */
	public final testModules:Array<String>;

	/** Handle classes that may be mutably borrowed after construction. */
	public final mutatedHandleClasses:Array<String>;

	public function new() {
		this.payloadEnumOwners = [];
		this.representationPlans = [];
		this.payloadEnumModules = [];
		this.exceptionPayloads = [];
		this.exceptionPayloadNames = [];
		this.payloadEnumNames = [];
		this.exceptionPayloadEnums = [];
		this.messageOnlyExceptions = [];
		this.exceptionClassRefs = [];
		this.structTypedefs = [];
		this.referencedImpls = [];
		this.referencedStatics = [];
		this.shimsUsed = [];
		this.countOverflowEnums = [];
		this.funcErrorEnums = [];
		this.funcErrorKnown = [];
		this.escapingHandleMethods = [];
		this.escapingHandleClassKeys = [];
		this.emittedAdapterStructs = [];
		this.interfaceMethodShapes = [];
		this.extensionMethodClaims = [];
		this.funcEnumConflicts = [];
		this.funcErrorUnionMembers = [];
		this.funcErrorTypes = [];
		this.syntheticErrorEnums = [];
		this.syntheticErrorVariants = [];
		this.emittedSyntheticErrorModules = [];
		this.fallibleBlockParams = [];
		this.fieldProjections = [];
		this.fallibleBlockRegions = [];
		this.fallibleBlockLocalSlots = [];
		this.enumGrowth = [];
		this.recordCloneTypes = [];
		this.sealedCloneInterfaces = [];
		this.testReachableTypes = [];
		this.testModules = [];
		this.mutatedHandleClasses = [];
	}

	public static function getString(table:Array<StringPairEntry>, key:String):Null<String> {
		for (entry in table) {
			if (entry.key == key) {
				return entry.value;
			}
		}
		return null;
	}

	public static function setString(table:Array<StringPairEntry>, key:String, value:String):Void {
		for (entry in table) {
			if (entry.key == key) {
				entry.value = value;
				return;
			}
		}
		table.push({key: key, value: value});
	}

	public static function addUniqueString(table:Array<String>, key:String):Void {
		if (table.indexOf(key) < 0) {
			table.push(key);
		}
	}

	public static function getSymbolRef(table:Array<SymbolRefEntry>, key:String):Null<SymbolRef> {
		for (entry in table) {
			if (entry.key == key) {
				return entry.value;
			}
		}
		return null;
	}

	public static function setSymbolRef(table:Array<SymbolRefEntry>, key:String, value:SymbolRef):Void {
		for (entry in table) {
			if (entry.key == key) {
				entry.value = value;
				return;
			}
		}
		table.push({key: key, value: value});
	}

	public function payloadEnumEmittedIn(module:String):Null<String> {
		for (entry in payloadEnumModules) {
			if (moduleOfIdentity(entry.key) == module) {
				return entry.value;
			}
		}
		return null;
	}

	public function extensionNameIsContested(receiverKey:String, method:String):Bool {
		final key = receiverKey + "::" + method;
		for (entry in extensionMethodClaims) {
			if (entry.key == key) {
				return entry.value.length > 1;
			}
		}
		return false;
	}

	public function isMessageOnlyErrorName(name:String):Bool {
		return messageOnlyModuleFor(name) != null;
	}

	public function messageOnlyModuleFor(name:String):Null<String> {
		for (entry in messageOnlyExceptions) {
			if (entry.value == name) {
				return entry.key;
			}
		}
		return null;
	}

	public function isSyntheticErrorType(name:String):Bool {
		for (mod in syntheticErrorEnums) {
			for (decl in mod.decls) {
				if (decl.name == name) {
					return true;
				}
			}
		}
		return false;
	}

	public function syntheticErrorMembers(name:String):Null<Array<SymbolRef>> {
		for (mod in syntheticErrorEnums) {
			for (decl in mod.decls) {
				if (decl.name == name) {
					return decl.members;
				}
			}
		}
		return null;
	}

	public function syntheticErrorVariant(name:String, member:SymbolRef):Null<String> {
		for (entry in syntheticErrorVariants) {
			if (entry.errorName == name) {
				return getString(entry.variants, member.module + "::" + member.name);
			}
		}
		return null;
	}

	public function registerFaultConversion(callerEnum:String, calleePath:String, calleeName:String):String {
		final variant = calleeName;
		var growth:Null<EnumGrowthEntry> = null;
		for (entry in enumGrowth) {
			if (entry.key == callerEnum) {
				growth = entry;
				break;
			}
		}
		if (growth == null) {
			growth = {key: callerEnum, items: []};
			enumGrowth.push(growth);
		}
		for (item in growth.items) {
			if (item.calleeName == calleeName) {
				return variant;
			}
		}
		growth.items.push({calleePath: calleePath, calleeName: calleeName, variant: variant});
		return variant;
	}

	public function enumGrowthFor(enumName:String, ?module:String):Null<Array<GrowthVariantEntry>> {
		if (module == null) {
			return null;
		}
		final key = identityKey(module, enumName);
		for (entry in enumGrowth) {
			if (entry.key == key) {
				return entry.items;
			}
		}
		return null;
	}

	public function isMutatedHandleClass(cls:Null<IrClassDecl>):Bool {
		if (cls == null || (cls.metaFlags & DeclMetaFlags.EXTERN) != 0 || (cls.metaFlags & DeclMetaFlags.INTERFACE) != 0) {
			return true;
		}
		return mutatedHandleClasses.indexOf(handleClassKey(cls)) >= 0;
	}

	public function mergeInterfaceMethodShape(key:String, isMutating:Bool, isFallible:Bool, errorModule:Null<String>, errorName:Null<String>):Void {
		var i = 0;
		while (i < interfaceMethodShapes.length) {
			if (interfaceMethodShapes[i].key == key) {
				var cur = interfaceMethodShapes[i].value;
				if (isMutating) {
					cur.isMutating = true;
				}
				if (isFallible) {
					cur.isFallible = true;
				}
				if (cur.errorModule == null && errorModule != null) {
					cur.errorModule = errorModule;
				}
				if (cur.errorName == null && errorName != null) {
					cur.errorName = errorName;
				}
				return;
			}
			i = i + 1;
		}
		interfaceMethodShapes.push({
			key: key,
			value: {
				isFallible: isFallible,
				isMutating: isMutating,
				errorModule: errorModule,
				errorName: errorName
			}
		});
	}
}

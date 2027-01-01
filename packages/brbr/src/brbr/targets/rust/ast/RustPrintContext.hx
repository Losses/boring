package brbr.targets.rust.ast;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

typedef ShadowedBorrowedParams = {
	var immut:Array<String>;
	var mut:Array<String>;
};

class RustPrintContext {
	public var boxedSelfFields:Array<String> = [];
	public var boxedFieldNullable:Map<String, Bool> = new Map();
	public var enumBoxedFieldNullable:Map<String, Map<String, Bool>> = new Map();
	public var currentStructName:String = "";
	public var borrowedImmutParams:Map<String, Bool> = new Map();
	public var inImmutSelfMethod:Bool = false;
	public var borrowedStrParams:Map<String, Bool> = new Map();
	public var borrowedOptStrParams:Map<String, Bool> = new Map();
	public var borrowedMutParams:Map<String, Bool> = new Map();
	public var refLocals:Map<String, Bool> = new Map();
	public var narrowedOptionNames:Map<String, Bool> = new Map();
	public var narrowedOptionExprs:Map<String, Bool> = new Map();
	public var mutRefNarrowedOptions:Map<String, Bool> = new Map();
	public var mutOptLetElseOuter:Map<String, String> = new Map();
	public var mutOptAliasWritebacks:Map<String, String> = new Map();
	public var deadOptWbLocals:Map<String, Bool> = new Map();
	public var optionEnumRecordLocals:Map<String, Bool> = new Map();
	public var i32CharCodeLocals:Map<String, Bool> = new Map();
	public var lazyLockStaticMap:Map<String, String> = new Map();
	public var structPhantomFields:Map<String, Array<String>> = new Map();
	public var structFieldOrder:Map<String, Array<String>> = new Map();
	public var structFieldTypes:Map<String, Map<String, TType<RustTyExt>>> = new Map();
	public var enumVariantCounts:Map<String, Int> = new Map();
	public var enumBoxedFields:Map<String, Map<String, Bool>> = new Map();
	public var enumFieldTypes:Map<String, Map<String, TType<RustTyExt>>> = new Map();
	public var inLValue:Bool = false;
	public var inFunctionBody:Bool = false;
	public var inReturnValue:Bool = false;
	public var emitBeepEnumImpl:Bool = false;
	public var compressStaticTables:Bool = true;
	public var testSuiteRecords:Null<Map<String, {id:String, name:String, excluded:Bool}>> = null;
	public var inUnitMatchArm:Bool = false;
	public var hoistedStaticReads:Map<String, String> = new Map();
	public var unwrappedOptLocals:Map<String, Bool> = new Map();
	public var optLocals:Map<String, Bool> = new Map();
	public var mutOptLocals:Map<String, Bool> = new Map();
	public var nonNullLocals:Map<String, Bool> = new Map();
	public var currentFnRetTy:Null<TType<RustTyExt>> = null;
	public var emptyStructs:Map<String, Bool> = new Map();
	public var partialEqTypes:Map<String, Bool> = new Map();
	public var partialEqTypesInitialized:Bool = false;
	public var displayTypes:Map<String, Bool> = new Map();
	public var copyTypes:Map<String, Bool> = new Map();
	public var currentModuleName:String = "";
	public var defaultTypes:Map<String, Bool> = new Map();
	public var unionTypeAliases:Map<String, Bool> = new Map();
	public var threadLocalStatics:Map<String, Bool> = new Map();
	public var threadLocalDirectRcStatics:Map<String, Bool> = new Map();
	public var lazyLockStatics:Map<String, Bool> = new Map();
	public var mutSelfMethods:Map<String, Bool> = new Map();

	public function new() {}

	public function applyPassState(state:brbr.targets.rust.passes.RustPassState):Void {
		if (state == null) return;
		threadLocalStatics = state.threadLocalStatics;
		threadLocalDirectRcStatics = state.threadLocalDirectRcStatics;
		lazyLockStatics = state.lazyLockStatics;
		mutSelfMethods = state.mutSelfMethods;
	}

	public static function create():RustPrintContext {
		return new RustPrintContext();
	}

	public function resetPartialEqTypes():Void {
		partialEqTypes = new Map();
		partialEqTypesInitialized = false;
		displayTypes = new Map();
		copyTypes = new Map();
		structFieldTypes = new Map();
		enumVariantCounts = new Map();
		enumBoxedFields = new Map();
		enumFieldTypes = new Map();
		enumBoxedFieldNullable = new Map();
		boxedSelfFields = [];
		boxedFieldNullable = new Map();
	}

	public function isPartialEqType(name:String):Bool {
		return partialEqTypes.exists(name);
	}

	public function isCopyType(mod:String, name:String):Bool {
		if (mod != null && mod != "") {
			if (mod == name || StringTools.endsWith(mod, "." + name)) {
				return copyTypes.exists(mod);
			}
			return copyTypes.exists(mod + "." + name);
		}
		if (currentModuleName != "" && copyTypes.exists(currentModuleName + "." + name)) {
			return true;
		}
		return copyTypes.exists(name);
	}

	public function pushNarrowedOptions(names:Array<String>):Array<String> {
		var added:Array<String> = [];
		for (n in names) {
			if (!narrowedOptionNames.exists(n)) {
				narrowedOptionNames.set(n, true);
				added.push(n);
			}
		}
		return added;
	}

	public function popNarrowedOptions(added:Array<String>):Void {
		for (n in added) {
			narrowedOptionNames.remove(n);
		}
	}

	public function pushMutRefNarrowedOptions(names:Array<String>):Array<String> {
		var added:Array<String> = [];
		for (n in names) {
			if (!mutRefNarrowedOptions.exists(n)) {
				mutRefNarrowedOptions.set(n, true);
				added.push(n);
			}
		}
		return added;
	}

	public function popMutRefNarrowedOptions(added:Array<String>):Void {
		for (n in added) {
			mutRefNarrowedOptions.remove(n);
		}
	}

	public function shadowBorrowedParams(names:Array<String>):ShadowedBorrowedParams {
		var saved:ShadowedBorrowedParams = { immut: [], mut: [] };
		for (n in names) {
			if (borrowedImmutParams.exists(n)) {
				saved.immut.push(n);
				borrowedImmutParams.remove(n);
			}
			if (borrowedMutParams.exists(n)) {
				saved.mut.push(n);
				borrowedMutParams.remove(n);
			}
		}
		return saved;
	}

	public function restoreBorrowedParams(saved:ShadowedBorrowedParams):Void {
		for (n in saved.immut) {
			borrowedImmutParams.set(n, true);
		}
		for (n in saved.mut) {
			borrowedMutParams.set(n, true);
		}
	}
}

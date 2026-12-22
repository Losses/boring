package brbr.targets.swift;

import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.IrType;

/** Swift storage representation already produced for an operand. */
enum SwiftArrayStorage {
	MutableArrayWrapper;
	ReadOnlyArrayView;
	ContextualEmptyLiteral;
	NullArrayValue;
	OtherArrayStorage;
}

/** Optionality of the prepared Swift operand after applicable flow facts. */
enum SwiftArrayOptionality {
	RequiredOperand;
	OptionalOperand;
}

/** Why a nullable source is currently represented by a required value. */
enum SwiftArrayPresenceFact {
	SourceTypeRequired;
	LiteralProvenPresent;
	GuardProvenPresent;
	BranchValuesRequired;
	DefaultMaterializedPresent;
	NoPresenceProof;
}

/** Target storage operation selected for one boundary. */
enum SwiftArrayStorageOp {
	KeepPrepared;
	ToReadOnlyView;
	ToMutableArray;
	ContextualReadOnlyEmpty;
}

/** One expression lowering's text and the representation facts it established. */
typedef SwiftArrayPreparedOperand = {
	final text:String;
	final sourceType:Null<IrType>;
	final storage:SwiftArrayStorage;
	final optionality:SwiftArrayOptionality;
	final presenceFact:SwiftArrayPresenceFact;
}

/** Immutable result of preparing a typed source-to-destination boundary. */
typedef SwiftArrayBoundaryPlan = {
	final sourceType:Null<IrType>;
	final destinationType:Null<IrType>;
	final sourceStorage:SwiftArrayStorage;
	final sourceOptionality:SwiftArrayOptionality;
	final presenceFact:SwiftArrayPresenceFact;
	final destinationOptional:Bool;
	final resultStorage:SwiftArrayStorage;
	final resultOptionality:SwiftArrayOptionality;
	final elementType:Null<IrType>;
	final operation:SwiftArrayStorageOp;
}

/**
 * Swift-local storage and conversion decisions for Haxe array boundaries.
 * Pure Boring migration of `legacy Swift compiler/SwiftArrayBoundary.hx`.
 */
class SwiftArrayBoundary {
	static function withoutNull(t:Null<IrType>, symtab:IrSymtab):Null<IrType> {
		if (t == null) {
			return null;
		}
		return IrQueries.unwrapNull(t, symtab);
	}

	public static function isMutableArray(t:Null<IrType>, symtab:IrSymtab):Bool {
		var u = withoutNull(t, symtab);
		if (u == null) {
			return false;
		}
		return switch (IrQueries.follow(u, symtab)) {
			case TClass(fullName, _): fullName == "Array";
			case TAbstract(fullName, _, _): fullName == "Array";
			case _: false;
		};
	}

	public static function isReadOnlyArray(t:Null<IrType>, symtab:IrSymtab):Bool {
		var u = withoutNull(t, symtab);
		if (u == null) {
			return false;
		}
		return switch (IrQueries.follow(u, symtab)) {
			case TAbstract(fullName, _, _): fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case TTypedef(_, fullName, _, _): fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case TClass(fullName, _): fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case _: false;
		};
	}

	public static function isOptionalArrayType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return IrQueries.isNullable(t, symtab);
	}

	public static function elementType(t:Null<IrType>, symtab:IrSymtab):Null<IrType> {
		var unwrapped = withoutNull(t, symtab);
		if (unwrapped == null) {
			return null;
		}
		return switch (IrQueries.follow(unwrapped, symtab)) {
			case TClass(fullName, params) if ((fullName == "Array" || fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray") && params.length > 0): params[0];
			case TAbstract(fullName, params, _) if ((fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray") && params.length > 0): params[0];
			case TTypedef(_, fullName, params, _) if ((fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray") && params.length > 0): params[0];
			case _: null;
		};
	}

	/** Distinguish a container boundary from an ordinary assignment. */
	public static function isBoundary(sourceType:Null<IrType>, destinationType:Null<IrType>, symtab:IrSymtab):Bool {
		return isReadOnlyArray(destinationType, symtab)
			|| (isMutableArray(destinationType, symtab) && isReadOnlyArray(sourceType, symtab));
	}

	/** Classify source syntax; it does not replace a prepared storage fact. */
	public static function sourceStorage(t:Null<IrType>, symtab:IrSymtab, emptyLiteral:Bool = false, nullLiteral:Bool = false):SwiftArrayStorage {
		if (nullLiteral) {
			return NullArrayValue;
		}
		if (emptyLiteral) {
			return ContextualEmptyLiteral;
		}
		if (isReadOnlyArray(t, symtab)) {
			return ReadOnlyArrayView;
		}
		if (isMutableArray(t, symtab)) {
			return MutableArrayWrapper;
		}
		return OtherArrayStorage;
	}

	/**
	 * Prepare a boundary from actual emitted representation and flow state.
	 * Source and destination types preserve Haxe type evidence; they never
	 * override prepared storage or optionality.
	 */
	public static function prepare(
		operand:SwiftArrayPreparedOperand,
		destinationType:Null<IrType>,
		symtab:IrSymtab,
		destinationOptionalOverride:Null<Bool> = null
	):Null<SwiftArrayBoundaryPlan> {
		var sourceType = operand.sourceType;
		var preparedStorage = operand.storage;
		var preparedOptionality = operand.optionality;
		var presenceFact = operand.presenceFact;
		var destReadOnly = isReadOnlyArray(destinationType, symtab);
		var destMutable = isMutableArray(destinationType, symtab);
		var destOptional = destinationOptionalOverride == null ? isOptionalArrayType(destinationType, symtab) : destinationOptionalOverride;
		var operation:Null<SwiftArrayStorageOp> = null;
		var resultStorage = preparedStorage;
		var resultOptionality = preparedOptionality;
		var element = destReadOnly ? elementType(destinationType, symtab) : elementType(sourceType, symtab);

		if (destReadOnly) {
			switch (preparedStorage) {
				case ContextualEmptyLiteral:
					if (element != null) {
						operation = ContextualReadOnlyEmpty;
						resultStorage = ReadOnlyArrayView;
						resultOptionality = RequiredOperand;
					}
				case NullArrayValue:
					operation = KeepPrepared;
					resultStorage = NullArrayValue;
					resultOptionality = OptionalOperand;
				case MutableArrayWrapper:
					if (element != null) {
						operation = ToReadOnlyView;
						resultStorage = ReadOnlyArrayView;
					}
				case ReadOnlyArrayView:
					operation = KeepPrepared;
				case OtherArrayStorage:
			}
		} else if (destMutable && preparedStorage == ReadOnlyArrayView && element != null) {
			operation = ToMutableArray;
			resultStorage = MutableArrayWrapper;
		}

		if (operation == null) {
			return null;
		}

		return {
			sourceType: sourceType,
			destinationType: destinationType,
			sourceStorage: preparedStorage,
			sourceOptionality: preparedOptionality,
			presenceFact: presenceFact,
			destinationOptional: destOptional,
			resultStorage: resultStorage,
			resultOptionality: resultOptionality,
			elementType: element,
			operation: operation
		};
	}
}

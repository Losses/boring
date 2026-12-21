package brbr.policy;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrField;
import bir.IrTypes.IrType;

/**
 * Field classification for target `@:dataClass` comparator generation.
 */
enum ComparatorFieldKind {
	NullableScalar(inner:IrType);
	NullableArray(element:IrType);
	ReadOnlyArrayField(element:IrType);
	PlainField;
}

typedef ComparatorEntry = {
	final field:IrField;
	final kind:ComparatorFieldKind;
}

/**
 * Shared field classification for `@:dataClass` comparators over `bir.IrAst.IrClassDecl`.
 * Peels `Null<T>` and `ReadOnlyArray<T>` layers once; the two strictness flags
 * reproduce each target's own `ReadOnlyArray` detection.
 */
class ComparatorPlan {
	public static function entries(cls:IrClassDecl, outerStrict:Bool, innerStrict:Bool):Array<ComparatorEntry> {
		var result:Array<ComparatorEntry> = [];
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			var comparable = switch (f.kind) {
				case IFKVar(_, _): true;
				case IFKMethod(_): false;
			};
			if (comparable) {
				result.push({
					field: f,
					kind: classify(f.ty, outerStrict, innerStrict)
				});
			}
			i = i + 1;
		}
		return result;
	}

	static function classify(t:IrType, outerStrict:Bool, innerStrict:Bool):ComparatorFieldKind {
		return switch (t) {
			case TNull(inner):
				var elem = readOnlyArrayElement(inner, innerStrict);
				if (elem == null) {
					NullableScalar(inner);
				} else {
					NullableArray(elem);
				}
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				var elem = readOnlyArrayElement(params[0], innerStrict);
				if (elem == null) {
					NullableScalar(params[0]);
				} else {
					NullableArray(elem);
				}
			case TAbstract(fullName, params, _) if (readOnlyArrayMatch(fullName, outerStrict) && params.length == 1):
				ReadOnlyArrayField(params[0]);
			case _:
				PlainField;
		};
	}

	static function readOnlyArrayMatch(fullName:String, strict:Bool):Bool {
		if (fullName == "std.ReadOnlyArray") {
			return true;
		}
		return !strict && fullName == "ReadOnlyArray";
	}

	static function readOnlyArrayElement(t:IrType, strict:Bool):Null<IrType> {
		return switch (t) {
			case TAbstract(fullName, params, _) if (readOnlyArrayMatch(fullName, strict) && params.length == 1):
				params[0];
			case _:
				null;
		};
	}
}

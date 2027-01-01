package brbr.targets.kotlin;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;

/**
 * Pure Boring IR comparison operation tree for Kotlin sorted-key
 * comparators (`@:dataClass`, `SortedMap`, `SortedSet`).
 */
enum KotlinCmpOp {
	KCOIntegerOrder;
	KCOUtf16StringOrder;
	KCOParameterOrder(index:Int);
	KCOEnumOrdinalOrder(en:IrEnumDecl);
	KCORecordOrder(cls:IrClassDecl, argOps:Array<KotlinCmpOp>);
	KCONullBeforePresent(child:KotlinCmpOp);
	KCOLexicographic(child:KotlinCmpOp);
	KCOHashMapOrder;
	KCOMapOrder(key:KotlinCmpOp, value:KotlinCmpOp);
	KCOSetOrder(element:KotlinCmpOp);
}

/**
 * Kotlin expression renderer for sorted-key comparison operations.
 *
 * Pure Boring migration of `KotlinComparisonPlan.hx`.
 */
class KotlinComparisonPlan {
	final imports:KotlinImports;
	final symtab:IrSymtab;
	final ctx:CompileContext;

	public function new(imports:KotlinImports, symtab:IrSymtab, ctx:CompileContext) {
		this.imports = imports;
		this.symtab = symtab;
		this.ctx = ctx;
	}

	/**
	 * Builds the comparison operation for a given IR type, or returns null
	 * when the type is not supported as a sorted key.
	 */
	public function operationForType(t:IrType, ?typeParams:Array<String>):Null<KotlinCmpOp> {
		return switch (IrQueries.follow(t, symtab)) {
			case TInt(_):
				KCOIntegerOrder;
			case TString:
				KCOUtf16StringOrder;
			case TNull(inner):
				var child = operationForType(inner, typeParams);
				child != null ? KCONullBeforePresent(child) : null;
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					var child = operationForType(params[0], typeParams);
					child != null ? KCONullBeforePresent(child) : null;
				} else if (fullName == "std.ReadOnlyArray" && params.length == 1) {
					var elem = operationForType(params[0], typeParams);
					elem != null ? KCOLexicographic(elem) : null;
				} else {
					null;
				}
			case TClass(fullName, params):
				if (fullName == "String") {
					KCOUtf16StringOrder;
				} else if (fullName == "Array" && params.length == 1) {
					var elem = operationForType(params[0], typeParams);
					elem != null ? KCOLexicographic(elem) : null;
				} else if (fullName == "std.SortedSet" && params.length == 1) {
					var elem = operationForType(params[0], typeParams);
					elem != null ? KCOSetOrder(elem) : null;
				} else if (fullName == "std.SortedMap" && params.length == 2) {
					var k = operationForType(params[0], typeParams);
					var v = operationForType(params[1], typeParams);
					k != null && v != null ? KCOMapOrder(k, v) : null;
				} else if (fullName == "std.HashMap" && params.length == 2) {
					ctx.error("Kotlin sorted comparator does not support unordered HashMap");
					null;
				} else {
					var cls = symtab.findClass(fullName);
					if (cls != null && canEmitDataClassComparator(cls, symtab)) {
						var argOps:Array<KotlinCmpOp> = [];
						var i = 0;
						while (i < params.length) {
							var op = operationForType(params[i], typeParams);
							if (op == null) {
								return null;
							}
							argOps.push(op);
							i = i + 1;
						}
						KCORecordOrder(cls, argOps);
					} else {
						null;
					}
				}
			case TEnum(fullName, _):
				var en = symtab.findEnum(fullName);
				en != null && PolicyQueries.isParameterlessEnum(en) ? KCOEnumOrdinalOrder(en) : null;
			case TParam(info):
				var idx = typeParams != null ? typeParams.indexOf(info.name) : -1;
				if (idx < 0) {
					ctx.error("Kotlin sorted comparator could not resolve type parameter " + info.name);
					null;
				} else {
					KCOParameterOrder(idx);
				}
			case TFloat(_), TBool:
				ctx.error("Kotlin sorted comparator received an equality-only type");
				null;
			case _:
				null;
		};
	}

	public function render(operation:KotlinCmpOp, left:String, right:String, depth:Int = 0):String {
		return switch (operation) {
			case KCOIntegerOrder | KCOUtf16StringOrder:
				left + ".compareTo(" + right + ")";
			case KCOParameterOrder(index):
				"compareParam" + Std.string(index) + "(" + left + ", " + right + ")";
			case KCOEnumOrdinalOrder(en):
				imports.requireType(en.fullName, en.name);
				var leftOrd = renderEnumOrdinal(en, left);
				var rightOrd = renderEnumOrdinal(en, right);
				leftOrd + ".compareTo(" + rightOrd + ")";
			case KCORecordOrder(cls, argOps):
				var qualifier = cls.pack.length == 0 ? "" : cls.pack.join(".") + ".";
				var passed:Array<String> = [];
				var i = 0;
				while (i < argOps.length) {
					passed.push("{ left, right -> " + render(argOps[i], "left", "right", depth + 1) + " }");
					i = i + 1;
				}
				var suffix = passed.length == 0 ? "" : ", " + passed.join(", ");
				qualifier + "compare" + cls.name + "(" + left + ", " + right + suffix + ")";
			case KCONullBeforePresent(child):
				var a = "nullableLeft" + Std.string(depth);
				var b = "nullableRight" + Std.string(depth);
				var compared = render(child, a, b, depth + 1);
				"run { val " + a + " = " + left + "; val " + b + " = " + right
				+ "; when { " + a + " == null && " + b + " == null -> 0; "
				+ a + " == null -> -1; " + b + " == null -> 1; else -> " + compared + " } }";
			case KCOLexicographic(child):
				var a = "sequenceLeft" + Std.string(depth);
				var b = "sequenceRight" + Std.string(depth);
				var index = "index" + Std.string(depth);
				var difference = "difference" + Std.string(depth);
				var compared = render(child, a + "[" + index + "]", b + "[" + index + "]", depth + 1);
				"run { val " + a + " = " + left + "; val " + b + " = " + right
				+ "; var " + index + " = 0; var " + difference + " = 0"
				+ "; while (" + index + " < " + a + ".size && " + index + " < " + b + ".size) { "
				+ difference + " = " + compared + "; if (" + difference + " != 0) break; "
				+ index + " += 1 }; if (" + difference + " != 0) " + difference
				+ " else " + a + ".size.compareTo(" + b + ".size) }";
			case KCOHashMapOrder:
				ctx.error("Kotlin sorted comparator does not support unordered HashMap");
				"0";
			case KCOMapOrder(key, value):
				var a = "mapLeft" + Std.string(depth);
				var b = "mapRight" + Std.string(depth);
				var index = "mapIndex" + Std.string(depth);
				var difference = "mapDifference" + Std.string(depth);
				var keyCompared = render(key, a + ".keyAt(" + index + ")", b + ".keyAt(" + index + ")", depth + 1);
				var valueCompared = render(value, a + ".valueAt(" + index + ")", b + ".valueAt(" + index + ")", depth + 1);
				"run { val " + a + " = " + left + "; val " + b + " = " + right
				+ "; var " + index + " = 0; var " + difference + " = 0"
				+ "; while (" + index + " < " + a + ".size && " + index + " < " + b + ".size) { "
				+ difference + " = " + keyCompared + "; if (" + difference + " != 0) break; "
				+ difference + " = " + valueCompared + "; if (" + difference + " != 0) break; "
				+ index + " += 1 }; if (" + difference + " != 0) " + difference
				+ " else " + a + ".size.compareTo(" + b + ".size) }";
			case KCOSetOrder(element):
				var a = "setLeft" + Std.string(depth);
				var b = "setRight" + Std.string(depth);
				var index = "setIndex" + Std.string(depth);
				var difference = "setDifference" + Std.string(depth);
				var compared = render(element, a + ".at(" + index + ")", b + ".at(" + index + ")", depth + 1);
				"run { val " + a + " = " + left + "; val " + b + " = " + right
				+ "; var " + index + " = 0; var " + difference + " = 0"
				+ "; while (" + index + " < " + a + ".size && " + index + " < " + b + ".size) { "
				+ difference + " = " + compared + "; if (" + difference + " != 0) break; "
				+ index + " += 1 }; if (" + difference + " != 0) " + difference
				+ " else " + a + ".size.compareTo(" + b + ".size) }";
		};
	}

	function renderEnumOrdinal(en:IrEnumDecl, value:String):String {
		var sorted = PolicyQueries.sortedEnumCtors(en);
		var arms:Array<String> = [];
		var i = 0;
		while (i < sorted.length) {
			var ctor = sorted[i];
			var pattern = ctor.args.length > 0
				? "is " + en.name + "." + ctor.name
				: en.name + "." + ctor.name;
			arms.push(pattern + " -> " + Std.string(ctor.index));
			i = i + 1;
		}
		return "when (" + value + ") { " + arms.join("; ") + " }";
	}

	static function canEmitDataClassComparator(cls:IrClassDecl, symtab:IrSymtab):Bool {
		return canEmitDataClassComparatorSeen(cls, symtab, []);
	}

	static function canEmitDataClassComparatorSeen(cls:IrClassDecl, symtab:IrSymtab, seen:Array<String>):Bool {
		if (!bir.IrTypes.IrTypeUtil.hasFlag(cls.metaFlags, bir.IrTypes.DeclMetaFlags.DATA_CLASS)) {
			return false;
		}
		if (seen.indexOf(cls.fullName) >= 0) {
			return true;
		}
		seen.push(cls.fullName);
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!isComputedGetterField(cls, f) && !isDataClassFieldKeySeen(f.ty, symtab, seen)) {
						return false;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return true;
	}

	static function isComputedGetterField(cls:IrClassDecl, field:bir.IrAst.IrField):Bool {
		if (field.isStatic || field.init != null) {
			return false;
		}
		var getterName = "get_" + field.name;
		var setterName = "set_" + field.name;
		var hasGetter = false;
		var hasSetter = false;
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			if (!f.isStatic) {
				switch (f.kind) {
					case IFKMethod(_):
						if (f.name == getterName) hasGetter = true;
						if (f.name == setterName) hasSetter = true;
					case IFKVar(_, _):
				}
			}
			i = i + 1;
		}
		if (!hasGetter || hasSetter) {
			return false;
		}
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(fn):
					var ai = 0;
					while (ai < fn.args.length) {
						if (fn.args[ai].name == field.name) {
							return false;
						}
						ai = ai + 1;
					}
				case IFKVar(_, _):
			}
		}
		return true;
	}

	static function isDataClassFieldKeySeen(t:IrType, symtab:IrSymtab, seen:Array<String>):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TInt(_), TString:
				true;
			case TNull(inner):
				isDataClassFieldKeySeen(inner, symtab, seen);
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isDataClassFieldKeySeen(params[0], symtab, seen);
				} else if (fullName == "std.ReadOnlyArray" && params.length == 1) {
					isDataClassFieldKeySeen(params[0], symtab, seen);
				} else {
					false;
				}
			case TClass(fullName, params):
				if (fullName == "Array" && params.length == 1) {
					isDataClassFieldKeySeen(params[0], symtab, seen);
				} else {
					var cls = symtab.findClass(fullName);
					cls != null && canEmitDataClassComparatorSeen(cls, symtab, seen);
				}
			case TEnum(fullName, _):
				var en = symtab.findEnum(fullName);
				en != null && PolicyQueries.isParameterlessEnum(en);
			case _:
				false;
		};
	}
}

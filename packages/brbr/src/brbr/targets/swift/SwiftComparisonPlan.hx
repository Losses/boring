package brbr.targets.swift;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.targets.swift.lower.SwiftLowerType;

enum SwiftComparisonRequest {
	OptionalEqualityCapability;
	SortedKey;
}

enum SwiftComparisonPlanResult {
	SwiftComparisonPlanReady(plan:SwiftRecordPlan);
	SwiftComparisonPlanFailed(path:String, reason:String, sourceType:Null<IrType>);
	SwiftComparisonPlanUnresolved(path:String, reason:String);
}

enum SwiftOperationResult {
	SwiftOperationReady(operation:SwiftComparisonOperation);
	SwiftOperationFailed(reason:String, sourceType:Null<IrType>);
	SwiftOperationUnresolved(reason:String);
}

typedef SwiftPlannedField = {
	final field:IrField;
	final operation:SwiftComparisonOperation;
}

typedef SwiftEnumOrderHelper = {
	final name:String;
	final declaration:IrEnumDecl;
	final arguments:Array<IrType>;
	final constructors:Array<IrEnumCtor>;
}

enum SwiftComparisonOperation {
	SwiftIntegerOrder;
	SwiftUtf16StringOrder;
	SwiftFloatOrder;
	SwiftBooleanOrder;
	SwiftEnumOrdinalOrder(helper:String, declaration:IrEnumDecl, arguments:Array<IrType>);
	SwiftParameterOrder(index:Int);
	SwiftRecordOrder(record:SwiftRecordPlan, arguments:Array<IrType>);
	SwiftNullBeforePresent(child:SwiftComparisonOperation);
	SwiftLexicographic(child:SwiftComparisonOperation);
	SwiftMapOrder(key:SwiftComparisonOperation, value:SwiftComparisonOperation);
	SwiftSetOrder(element:SwiftComparisonOperation);
	SwiftHashMapOrder;
}

class SwiftRecordPlan {
	public final declaration:IrClassDecl;
	public final typeArguments:Array<IrType>;
	public final name:String;
	public final fields:Array<SwiftPlannedField>;
	public var enumHelpers:Array<SwiftEnumOrderHelper>;
	public var dependencies:Array<String>;
	public var complete:Bool;
	public var requiredArguments:Array<Int>;

	public function new(declaration:IrClassDecl, typeArguments:Array<IrType>, name:String) {
		this.declaration = declaration;
		this.typeArguments = typeArguments;
		this.name = name;
		this.fields = [];
		this.enumHelpers = [];
		this.dependencies = [];
		this.complete = false;
		this.requiredArguments = [];
	}

	public function schemaParameterIndex(ty:IrType):Null<Int> {
		var targetName = switch (ty) {
			case TParam(info): info.name;
			case _: return null;
		};
		var i = 0;
		while (i < declaration.typeParams.length) {
			if (declaration.typeParams[i].name == targetName) {
				return i;
			}
			i = i + 1;
		}
		return null;
	}
}

/**
 * Target realization of structural comparison and equality operation graphs
 * for `@:dataClass` declarations in the pure Boring IR pipeline.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftComparisonPlan.hx`.
 */
class SwiftComparisonPlan {
	public static function select(
		declaration:IrClassDecl,
		typeArgs:Array<IrType>,
		request:SwiftComparisonRequest,
		symtab:IrSymtab
	):SwiftComparisonPlanResult {
		var builder = new SwiftPlanBuilder(symtab, request);
		var result = builder.realize(declaration, typeArgs, "");
		switch (result) {
			case SwiftComparisonPlanReady(_):
				builder.finalizeRequiredArguments();
			case _:
		}
		return result;
	}

	public static function selectSchema(
		declaration:IrClassDecl,
		request:SwiftComparisonRequest,
		symtab:IrSymtab
	):SwiftComparisonPlanResult {
		var schemaArgs:Array<IrType> = [];
		var i = 0;
		while (i < declaration.typeParams.length) {
			schemaArgs.push(TParam(declaration.typeParams[i]));
			i = i + 1;
		}
		return select(declaration, schemaArgs, request, symtab);
	}

	public static function schemaParameterIndex(ty:IrType, parentArgs:Array<IrType>):Null<Int> {
		var targetName = switch (ty) {
			case TParam(info): info.name;
			case _: return null;
		};
		var i = 0;
		while (i < parentArgs.length) {
			switch (parentArgs[i]) {
				case TParam(info) if (info.name == targetName):
					return i;
				case _:
			}
			i = i + 1;
		}
		return null;
	}
}

private class SwiftPlanBuilder {
	final symtab:IrSymtab;
	final request:SwiftComparisonRequest;
	final records:Array<SwiftRecordPlan>;

	public function new(symtab:IrSymtab, request:SwiftComparisonRequest) {
		this.symtab = symtab;
		this.request = request;
		this.records = [];
	}

	public function realize(declaration:IrClassDecl, typeArgs:Array<IrType>, path:String):SwiftComparisonPlanResult {
		var ri = 0;
		while (ri < records.length) {
			if (records[ri].declaration.fullName == declaration.fullName) {
				return SwiftComparisonPlanReady(records[ri]);
			}
			ri = ri + 1;
		}

		var realization = new SwiftRecordPlan(declaration, typeArgs.copy(), recordName(declaration));
		records.push(realization);

		var fi = 0;
		while (fi < declaration.fields.length) {
			var field:IrField = declaration.fields[fi];
			switch (field.kind) {
				case IFKVar(_, _):
					var fieldPath = path == "" ? field.name : path + "_" + field.name;
					switch (planType(field.ty, fieldPath, realization)) {
						case SwiftOperationReady(selected):
							realization.fields.push({field: field, operation: selected});
						case SwiftOperationFailed(reason, sourceType):
							return SwiftComparisonPlanFailed(fieldPath, reason, sourceType);
						case SwiftOperationUnresolved(reason):
							return SwiftComparisonPlanUnresolved(fieldPath, reason);
					}
				case IFKMethod(_):
			}
			fi = fi + 1;
		}

		realization.requiredArguments = computeRequiredArguments(realization);
		realization.complete = true;
		return SwiftComparisonPlanReady(realization);
	}

	public function finalizeRequiredArguments():Void {
		var changed = true;
		while (changed) {
			changed = false;
			var ri = 0;
			while (ri < records.length) {
				var plan = records[ri];
				var updated = computeRequiredArguments(plan);
				if (!sameInts(updated, plan.requiredArguments)) {
					plan.requiredArguments = updated;
					changed = true;
				}
				ri = ri + 1;
			}
		}
	}

	static function sameInts(a:Array<Int>, b:Array<Int>):Bool {
		if (a.length != b.length) return false;
		var i = 0;
		while (i < a.length) {
			if (a[i] != b[i]) return false;
			i = i + 1;
		}
		return true;
	}

	function computeRequiredArguments(plan:SwiftRecordPlan):Array<Int> {
		var result:Array<Int> = [];
		function add(index:Int):Void {
			if (result.indexOf(index) < 0) {
				result.push(index);
			}
		}
		function collectTypeParams(ty:IrType):Void {
			var followed = IrQueries.follow(ty, symtab);
			switch (followed) {
				case TParam(_):
					var parentIndex = SwiftComparisonPlan.schemaParameterIndex(followed, plan.typeArguments);
					if (parentIndex != null) {
						add(parentIndex);
					}
				case TNull(inner):
					collectTypeParams(inner);
				case TTypedef(_, _, _, target):
					collectTypeParams(target);
				case TAbstract(_, params, underlying):
					if (params.length > 0) {
						var pi = 0;
						while (pi < params.length) {
							collectTypeParams(params[pi]);
							pi = pi + 1;
						}
					} else if (underlying != followed) {
						collectTypeParams(underlying);
					}
				case TClass(_, params):
					var pi = 0;
					while (pi < params.length) {
						collectTypeParams(params[pi]);
						pi = pi + 1;
					}
				case TEnum(_, params):
					var pi = 0;
					while (pi < params.length) {
						collectTypeParams(params[pi]);
						pi = pi + 1;
					}
				case _:
			}
		}
		function collect(operation:SwiftComparisonOperation):Void {
			switch (operation) {
				case SwiftParameterOrder(index):
					add(index);
				case SwiftRecordOrder(nested, arguments):
					var ni = 0;
					while (ni < nested.requiredArguments.length) {
						var nestedIndex = nested.requiredArguments[ni];
						if (nestedIndex < arguments.length) {
							collectTypeParams(arguments[nestedIndex]);
						}
						ni = ni + 1;
					}
				case SwiftNullBeforePresent(child) | SwiftLexicographic(child):
					collect(child);
				case SwiftMapOrder(key, value):
					collect(key);
					collect(value);
				case SwiftSetOrder(element):
					collect(element);
				case _:
			}
		}
		var fi = 0;
		while (fi < plan.fields.length) {
			collect(plan.fields[fi].operation);
			fi = fi + 1;
		}
		sortInts(result);
		return result;
	}

	function planType(ty:IrType, path:String, owner:SwiftRecordPlan):SwiftOperationResult {
		var followed = IrQueries.follow(ty, symtab);
		return switch (followed) {
			case TInt(_):
				SwiftOperationReady(SwiftIntegerOrder);
			case TFloat(_):
				SwiftOperationReady(SwiftFloatOrder);
			case TBool:
				SwiftOperationReady(SwiftBooleanOrder);
			case TString:
				addDependency(owner, "compareUnitOrder");
				SwiftOperationReady(SwiftUtf16StringOrder);
			case TNull(inner):
				switch (planType(inner, path, owner)) {
					case SwiftOperationReady(selected): SwiftOperationReady(SwiftNullBeforePresent(selected));
					case SwiftOperationFailed(reason, sourceType): SwiftOperationFailed(reason, sourceType);
					case SwiftOperationUnresolved(reason): SwiftOperationUnresolved(reason);
				}
			case TParam(info):
				var idx = owner.schemaParameterIndex(TParam(info));
				if (idx != null) {
					SwiftOperationReady(SwiftParameterOrder(idx));
				} else {
					SwiftOperationFailed("unresolved type parameter " + info.name, ty);
				}
			case TAbstract(fullName, params, underlying):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					switch (planType(params[0], path, owner)) {
						case SwiftOperationReady(selected): SwiftOperationReady(SwiftNullBeforePresent(selected));
						case SwiftOperationFailed(reason, sourceType): SwiftOperationFailed(reason, sourceType);
						case SwiftOperationUnresolved(reason): SwiftOperationUnresolved(reason);
					}
				} else if ((fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1) {
					switch (planType(params[0], path + "_element", owner)) {
						case SwiftOperationReady(selected): SwiftOperationReady(SwiftLexicographic(selected));
						case SwiftOperationFailed(reason, sourceType): SwiftOperationFailed(reason, sourceType);
						case SwiftOperationUnresolved(reason): SwiftOperationUnresolved(reason);
					}
				} else if (fullName == "Int" || fullName == "StdTypes.Int") {
					SwiftOperationReady(SwiftIntegerOrder);
				} else if (fullName == "Float" || fullName == "StdTypes.Float") {
					SwiftOperationReady(SwiftFloatOrder);
				} else if (fullName == "Bool" || fullName == "StdTypes.Bool") {
					SwiftOperationReady(SwiftBooleanOrder);
				} else {
					var absDecl = symtab.findAbstract(fullName);
					if (absDecl != null && SwiftLowerType.isValueTypeAbstract(absDecl)) {
						SwiftOperationReady(SwiftIntegerOrder);
					} else {
						planType(underlying, path, owner);
					}
				}
			case TClass(fullName, params):
				if (fullName == "String" || fullName == "std.String") {
					addDependency(owner, "compareUnitOrder");
					SwiftOperationReady(SwiftUtf16StringOrder);
				} else if ((fullName == "Array" || fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray") && params.length == 1) {
					switch (planType(params[0], path + "_element", owner)) {
						case SwiftOperationReady(selected): SwiftOperationReady(SwiftLexicographic(selected));
						case SwiftOperationFailed(reason, sourceType): SwiftOperationFailed(reason, sourceType);
						case SwiftOperationUnresolved(reason): SwiftOperationUnresolved(reason);
					}
				} else if (fullName == "std.SortedSet" && params.length == 1) {
					switch (planType(params[0], path + "_element", owner)) {
						case SwiftOperationReady(selected): SwiftOperationReady(SwiftSetOrder(selected));
						case SwiftOperationFailed(reason, sourceType): SwiftOperationFailed(reason, sourceType);
						case SwiftOperationUnresolved(reason): SwiftOperationUnresolved(reason);
					}
				} else if (fullName == "std.SortedMap" && params.length == 2) {
					switch (planType(params[0], path + "_key", owner)) {
						case SwiftOperationReady(selectedKey):
							switch (planType(params[1], path + "_value", owner)) {
								case SwiftOperationReady(selectedValue): SwiftOperationReady(SwiftMapOrder(selectedKey, selectedValue));
								case SwiftOperationFailed(reason, sourceType): SwiftOperationFailed(reason, sourceType);
								case SwiftOperationUnresolved(reason): SwiftOperationUnresolved(reason);
							}
						case SwiftOperationFailed(reason, sourceType): SwiftOperationFailed(reason, sourceType);
						case SwiftOperationUnresolved(reason): SwiftOperationUnresolved(reason);
					}
				} else if (fullName == "std.HashMap" && params.length == 2) {
					switch (request) {
						case SortedKey: SwiftOperationFailed("HashMap is not a valid sorted key field", ty);
						case OptionalEqualityCapability: SwiftOperationReady(SwiftHashMapOrder);
					}
				} else {
					var cls = symtab.findClass(fullName);
					if (cls == null) {
						SwiftOperationUnresolved("missing class declaration " + fullName);
					} else if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						SwiftOperationFailed("non-@:dataClass field " + fullName + " has no structural comparator", ty);
					} else {
						switch (realize(cls, params, path)) {
							case SwiftComparisonPlanReady(nested):
								SwiftOperationReady(SwiftRecordOrder(nested, params.copy()));
							case SwiftComparisonPlanFailed(failedPath, reason, sourceType):
								SwiftOperationFailed(failedPath + ": " + reason, sourceType);
							case SwiftComparisonPlanUnresolved(failedPath, reason):
								SwiftOperationUnresolved(failedPath + ": " + reason);
						}
					}
				}
			case TEnum(fullName, params):
				var en = symtab.findEnum(fullName);
				if (en == null) {
					SwiftOperationUnresolved("missing enum declaration " + fullName);
				} else {
					var ctors = en.ctors.copy();
					sortCtorsByIndex(ctors);
					var isParameterless = true;
					var ci = 0;
					while (ci < ctors.length) {
						if (ctors[ci].args.length > 0) {
							isParameterless = false;
							break;
						}
						ci = ci + 1;
					}
					if (!isParameterless) {
						SwiftOperationFailed("payload enum " + fullName + " has no ordinal comparator", ty);
					} else {
						var helperName = owner.name + "_enumOrder" + owner.enumHelpers.length;
						owner.enumHelpers.push({
							name: helperName,
							declaration: en,
							arguments: params.copy(),
							constructors: ctors
						});
						SwiftOperationReady(SwiftEnumOrdinalOrder(helperName, en, params.copy()));
					}
				}
			case _:
				SwiftOperationFailed("type has no Swift structural comparator: " + IrTypeUtil.formatCanonical(ty), ty);
		};
	}

	function addDependency(owner:SwiftRecordPlan, name:String):Void {
		if (owner.dependencies.indexOf(name) < 0) {
			owner.dependencies.push(name);
		}
	}

	static function recordName(declaration:IrClassDecl):String {
		var segments = declaration.fullName.split(".");
		var encoded:Array<String> = [];
		var i = 0;
		while (i < segments.length) {
			encoded.push(Std.string(segments[i].length) + "_" + segments[i]);
			i = i + 1;
		}
		return "compareRecord_" + encoded.join("_");
	}

	static function sortInts(items:Array<Int>):Void {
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

	static function sortCtorsByIndex(items:Array<IrEnumCtor>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b].index > cur.index) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}
}

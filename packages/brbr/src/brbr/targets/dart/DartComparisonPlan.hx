package brbr.targets.dart;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrField;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;
import brbr.targets.dart.lower.DartLowerControlAndDecl;

enum DartComparisonOp {
	IntegerOrder;
	Utf16StringOrder;
	FloatOrder;
	BooleanOrder;
	EnumOrdinalOrder(en:IrEnumDecl, ctors:Array<IrEnumCtor>);
	ParameterOrder(index:Int);
	RecordOrder(cls:IrClassDecl, args:Array<IrType>);
	NullBeforePresent(child:DartComparisonOp);
	Lexicographic(child:DartComparisonOp);
	HashMapOrder;
	MapOrder(key:DartComparisonOp, value:DartComparisonOp);
	SetOrder(element:DartComparisonOp);
}

typedef DartFieldComparison = {
	field:IrField,
	operation:DartComparisonOp
}

typedef DartRecordComparisonPlan = {
	cls:IrClassDecl,
	fields:Array<DartFieldComparison>
}

/**
 * Dart callback requirements and concrete callback expressions for one
 * finite source comparison graph over Boring IR.
 */
class DartComparisonPlan {
	/**
	 * Constructor ordering for record fields (stdlib/16), independent of payload
	 * equality. A switch evaluates its subject once and preserves sealed
	 * exhaustiveness.
	 */
	public static function enumOrdinal(
		en:IrEnumDecl,
		operand:String,
		imports:DartImports,
		view:IrView,
		?ctors:Array<IrEnumCtor>
	):String {
		if (PolicyQueries.isParameterlessEnum(en)) {
			return operand + ".index";
		}
		var list = ctors == null ? PolicyQueries.sortedEnumCtors(en) : ctors.copy();
		var modName = moduleOf(en.fullName, view);
		var arms:Array<String> = [];
		var i = 0;
		while (i < list.length) {
			var ctor = list[i];
			var name = DartLowerControlAndDecl.constructClassName(en.name, ctor.name);
			var prefix = imports.type(modName, name);
			arms.push((prefix.length > 0 ? prefix + "." : "") + name + "() => " + Std.string(ctor.index));
			i = i + 1;
		}
		return "(switch (" + operand + ") { " + arms.join(", ") + " })";
	}

	/**
	 * Builds the finite comparison plan for a `@:dataClass` record, or returns
	 * null if any field is not a supported sorted-key domain.
	 */
	public static function schema(cls:IrClassDecl, view:IrView):Null<DartRecordComparisonPlan> {
		if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
			return null;
		}
		var fields:Array<DartFieldComparison> = [];
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					var op = classifyOp(f.ty, cls, view.symtab, [cls.fullName]);
					if (op == null) {
						return null;
					}
					fields.push({field: f, operation: op});
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return {cls: cls, fields: fields};
	}

	static function canCompareClass(cls:IrClassDecl, symtab:IrSymtab, visited:Array<String>):Bool {
		if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
			return false;
		}
		if (visited.indexOf(cls.fullName) >= 0) {
			return false;
		}
		var nextVisited = visited.copy();
		nextVisited.push(cls.fullName);
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (classifyOp(f.ty, cls, symtab, nextVisited) == null) {
						return false;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return true;
	}

	static function classifyOp(ty:IrType, owner:IrClassDecl, symtab:IrSymtab, ?visited:Array<String>):Null<DartComparisonOp> {
		var seen = visited != null ? visited : [];
		return switch (IrQueries.follow(ty, symtab)) {
			case TInt(_):
				IntegerOrder;
			case TFloat(_):
				FloatOrder;
			case TBool:
				BooleanOrder;
			case TString:
				Utf16StringOrder;
			case TParam(info):
				var idx = paramIndex(owner, info.name);
				idx >= 0 ? ParameterOrder(idx) : null;
			case TNull(inner):
				var child = classifyOp(inner, owner, symtab, seen);
				child != null ? NullBeforePresent(child) : null;
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					var child = classifyOp(params[0], owner, symtab, seen);
					child != null ? NullBeforePresent(child) : null;
				} else if ((fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1) {
					var child = classifyOp(params[0], owner, symtab, seen);
					child != null ? Lexicographic(child) : null;
				} else {
					null;
				}
			case TEnum(fullName, _):
				var en = symtab.findEnum(fullName);
				en != null ? EnumOrdinalOrder(en, PolicyQueries.sortedEnumCtors(en)) : null;
			case TClass(fullName, params):
				if (fullName == "String") {
					Utf16StringOrder;
				} else if (fullName == "Array" && params.length == 1) {
					var child = classifyOp(params[0], owner, symtab, seen);
					child != null ? Lexicographic(child) : null;
				} else if (fullName == "std.HashMap") {
					HashMapOrder;
				} else if (fullName == "std.SortedMap" && params.length == 2) {
					var kOp = classifyOp(params[0], owner, symtab, seen);
					var vOp = classifyOp(params[1], owner, symtab, seen);
					(kOp != null && vOp != null) ? MapOrder(kOp, vOp) : null;
				} else if (fullName == "std.SortedSet" && params.length == 1) {
					var eOp = classifyOp(params[0], owner, symtab, seen);
					eOp != null ? SetOrder(eOp) : null;
				} else {
					var nested = symtab.findClass(fullName);
					if (nested != null && canCompareClass(nested, symtab, seen)) {
						RecordOrder(nested, params);
					} else {
						null;
					}
				}
			case _:
				null;
		};
	}

	static function collectReachableOp(op:DartComparisonOp, view:IrView, seenNames:Array<String>, records:Array<DartRecordComparisonPlan>):Void {
		switch (op) {
			case RecordOrder(childCls, _):
				var childPlan = schema(childCls, view);
				if (childPlan != null) {
					collectReachableRecords(childPlan, view, seenNames, records);
				}
			case NullBeforePresent(child) | Lexicographic(child):
				collectReachableOp(child, view, seenNames, records);
			case MapOrder(k, v):
				collectReachableOp(k, view, seenNames, records);
				collectReachableOp(v, view, seenNames, records);
			case SetOrder(e):
				collectReachableOp(e, view, seenNames, records);
			case _:
		}
	}

	static function collectReachableRecords(plan:DartRecordComparisonPlan, view:IrView, seenNames:Array<String>, records:Array<DartRecordComparisonPlan>):Void {
		if (seenNames.indexOf(plan.cls.fullName) >= 0) {
			return;
		}
		seenNames.push(plan.cls.fullName);
		records.push(plan);
		var fi = 0;
		while (fi < plan.fields.length) {
			collectReachableOp(plan.fields[fi].operation, view, seenNames, records);
			fi = fi + 1;
		}
	}

	static function addDemandSlot(set:Array<Int>, index:Int):Bool {
		if (set.indexOf(index) >= 0) {
			return false;
		}
		set.push(index);
		return true;
	}

	static function collectTypeDemandSlots(ty:IrType, owner:IrClassDecl, view:IrView, out:Array<Int>):Void {
		switch (IrQueries.follow(ty, view.symtab)) {
			case TParam(info):
				var idx = paramIndex(owner, info.name);
				if (idx >= 0) {
					addDemandSlot(out, idx);
				}
			case TNull(inner):
				collectTypeDemandSlots(inner, owner, view, out);
			case TAbstract(_, args, _) | TClass(_, args) | TInterface(_, args) | TEnum(_, args) | TTypedef(_, _, args, _):
				var ai = 0;
				while (ai < args.length) {
					collectTypeDemandSlots(args[ai], owner, view, out);
					ai = ai + 1;
				}
			case _:
		}
	}

	static function collectDemandedOp(
		op:DartComparisonOp,
		rec:DartRecordComparisonPlan,
		demanded:Array<Int>,
		seenNames:Array<String>,
		demands:Array<Array<Int>>,
		view:IrView
	):Bool {
		var didChange = false;
		switch (op) {
			case ParameterOrder(index):
				if (addDemandSlot(demanded, index)) {
					didChange = true;
				}
			case RecordOrder(childCls, args):
				var childIdx = seenNames.indexOf(childCls.fullName);
				if (childIdx >= 0) {
					var childDemands = demands[childIdx];
					var ci = 0;
					while (ci < childDemands.length) {
						var slot = childDemands[ci];
						if (slot < args.length) {
							var found:Array<Int> = [];
							collectTypeDemandSlots(args[slot], rec.cls, view, found);
							var ki = 0;
							while (ki < found.length) {
								if (addDemandSlot(demanded, found[ki])) {
									didChange = true;
								}
								ki = ki + 1;
							}
						}
						ci = ci + 1;
					}
				}
			case NullBeforePresent(child) | Lexicographic(child):
				if (collectDemandedOp(child, rec, demanded, seenNames, demands, view)) {
					didChange = true;
				}
			case MapOrder(k, v):
				if (collectDemandedOp(k, rec, demanded, seenNames, demands, view)) {
					didChange = true;
				}
				if (collectDemandedOp(v, rec, demanded, seenNames, demands, view)) {
					didChange = true;
				}
			case SetOrder(e):
				if (collectDemandedOp(e, rec, demanded, seenNames, demands, view)) {
					didChange = true;
				}
			case _:
		}
		return didChange;
	}

	/**
	 * Finds demanded schema type-parameter slots to a fixed point, including
	 * recursive edges across nested records.
	 */
	public static function requiredArguments(root:DartRecordComparisonPlan, view:IrView):Array<Int> {
		var records:Array<DartRecordComparisonPlan> = [];
		var seenNames:Array<String> = [];
		collectReachableRecords(root, view, seenNames, records);

		var demands:Array<Array<Int>> = [];
		var ri = 0;
		while (ri < records.length) {
			demands.push([]);
			ri = ri + 1;
		}

		var changed = true;
		while (changed) {
			changed = false;
			var i = 0;
			while (i < records.length) {
				var rec = records[i];
				var demanded = demands[i];
				var fi = 0;
				while (fi < rec.fields.length) {
					if (collectDemandedOp(rec.fields[fi].operation, rec, demanded, seenNames, demands, view)) {
						changed = true;
					}
					fi = fi + 1;
				}
				i = i + 1;
			}
		}
		var result = demands[0].copy();
		sortInts(result);
		return result;
	}

	/**
	 * Render an argument callback expression for a concrete or symbolic
	 * source type.
	 */
	public static function comparatorForType(
		ty:IrType,
		imports:DartImports,
		view:IrView,
		ctx:CompileContext,
		?owner:DartRecordComparisonPlan
	):String {
		var followed = IrQueries.follow(ty, view.symtab);
		if (owner != null) {
			switch (followed) {
				case TParam(info):
					var slot = paramIndex(owner.cls, info.name);
					if (slot >= 0) {
						return "compareArg" + Std.string(slot);
					}
				case _:
			}
		}
		return switch (followed) {
			case TNull(inner):
				var child = comparatorForType(inner, imports, view, ctx, owner);
				"(left, right) { if (left == null) return right == null ? 0 : -1; if (right == null) return 1; return " + child + "(left, right); }";
			case TAbstract(fullName, args, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && args.length == 1) {
					var child = comparatorForType(args[0], imports, view, ctx, owner);
					"(left, right) { if (left == null) return right == null ? 0 : -1; if (right == null) return 1; return " + child + "(left, right); }";
				} else if ((fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && args.length == 1) {
					var child = comparatorForType(args[0], imports, view, ctx, owner);
					"(left, right) { for (var index = 0; index < left.length && index < right.length; index++) { final order = "
						+ child + "(left[index], right[index]); if (order != 0) return order; } return left.length.compareTo(right.length); }";
				} else if (fullName == "Int" || fullName == "StdTypes.Int") {
					"(left, right) => left.compareTo(right)";
				} else {
					ctx.error("Dart key callback has no target operation for " + IrTypeUtil.formatCanonical(ty));
					"";
				}
			case TInt(_), TFloat(_):
				"(left, right) => left.compareTo(right)";
			case TBool:
				"(left, right) => (left == right) ? 0 : (left ? 1 : -1)";
			case TString:
				"(left, right) => left.compareTo(right)";
			case TEnum(fullName, _):
				var en = view.getEnum(fullName);
				if (en == null) {
					ctx.error("Dart key callback enum not found: " + fullName);
					"";
				} else {
					"(left, right) => " + enumOrdinal(en, "left", imports, view)
						+ ".compareTo(" + enumOrdinal(en, "right", imports, view) + ")";
				}
			case TClass(fullName, args):
				if (fullName == "String") {
					"(left, right) => left.compareTo(right)";
				} else if (fullName == "Array" && args.length == 1) {
					var child = comparatorForType(args[0], imports, view, ctx, owner);
					"(left, right) { for (var index = 0; index < left.length && index < right.length; index++) { final order = "
						+ child + "(left[index], right[index]); if (order != 0) return order; } return left.length.compareTo(right.length); }";
				} else if (fullName == "std.SortedMap" && args.length == 2) {
					var keyFn = comparatorForType(args[0], imports, view, ctx, owner);
					var valFn = comparatorForType(args[1], imports, view, ctx, owner);
					"(left, right) { if (left.size() != right.size()) return left.size().compareTo(right.size()); for (var index = 0; index < left.size(); index++) { final order = "
						+ keyFn + "(left.keyAt(index), right.keyAt(index)); if (order != 0) return order; final orderValue = "
						+ valFn + "(left.valueAt(index), right.valueAt(index)); if (orderValue != 0) return orderValue; } return 0; }";
				} else if (fullName == "std.SortedSet" && args.length == 1) {
					var elemFn = comparatorForType(args[0], imports, view, ctx, owner);
					"(left, right) { if (left.size() != right.size()) return left.size().compareTo(right.size()); for (var index = 0; index < left.size(); index++) { final order = "
						+ elemFn + "(left.at(index), right.at(index)); if (order != 0) return order; } return 0; }";
				} else {
					var cls = view.getClass(fullName);
					if (cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						var plan = schema(cls, view);
						if (plan == null) {
							ctx.error("Dart key callback has no source ordering plan for " + cls.name, cls.span);
							"";
						} else {
							var modName = moduleOf(cls.fullName, view);
							var prefix = imports.value(modName, "compare" + cls.name);
							var name = (prefix.length > 0 ? prefix + "." : "") + "compare" + cls.name;
							var req = requiredArguments(plan, view);
							var callbacks:Array<String> = [];
							var ri = 0;
							while (ri < req.length) {
								var slot = req[ri];
								if (slot < args.length) {
									callbacks.push(comparatorForType(args[slot], imports, view, ctx, owner));
								}
								ri = ri + 1;
							}
							if (callbacks.length == 0) {
								name;
							} else {
								"(left, right) => " + name + "(left, right, " + callbacks.join(", ") + ")";
							}
						}
					} else {
						ctx.error("Dart key callback has no target operation for " + fullName);
						"";
					}
				}
			case _:
				ctx.error("Dart key callback has no target operation for " + IrTypeUtil.formatCanonical(ty));
				"";
		};
	}

	static function paramIndex(cls:IrClassDecl, name:String):Int {
		var i = 0;
		while (i < cls.typeParams.length) {
			if (cls.typeParams[i].name == name) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	static function moduleOf(fullName:String, view:IrView):String {
		var entry = view.getType(fullName);
		if (entry != null) {
			return entry.moduleName;
		}
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(0, dot);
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
}

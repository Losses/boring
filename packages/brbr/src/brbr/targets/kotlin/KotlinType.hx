package brbr.targets.kotlin;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.FloatPrecision;
import brbr.policy.PolicyQueries;
import brbr.policy.PolicyQueries.KeyDomain;

/**
 * Type mapping from the translatable Boring IR subset to Kotlin, per
 * docs/specs/features/14-type-system-mapping.md and stdlib rulings.
 * Cross-package types record their imports; the payload enum of the
 * sealed error fold resolves to its exception class.
 */
class KotlinType {
	final imports:KotlinImports;
	final state:KotlinEmissionState;
	final view:IrView;
	final ctx:CompileContext;

	public function new(imports:KotlinImports, state:KotlinEmissionState, view:IrView, ctx:CompileContext) {
		this.imports = imports;
		this.state = state;
		this.view = view;
		this.ctx = ctx;
	}

	public function of(t:Null<IrType>):String {
		if (t == null) {
			return "Unit";
		}
		return switch (t) {
			case TVoid:
				"Unit";
			case TBool:
				"Boolean";
			case TInt(_):
				"Int";
			case TFloat(_):
				FloatPrecision.isF32(ctx) ? "Float" : "Double";
			case TString:
				"String";
			case TNull(inner):
				wrapNullable(inner);
			case TAbstract(fullName, params, underlying):
				var absDecl = view.getAbstract(fullName);
				if (absDecl != null && isValueTypeAbstract(absDecl)) {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					imports.requireType(modName, shortName);
					shortName;
				} else {
					switch (fullName) {
						case "Int", "StdTypes.Int":
							"Int";
						case "Float", "StdTypes.Float":
							FloatPrecision.isF32(ctx) ? "Float" : "Double";
						case "Bool", "StdTypes.Bool":
							"Boolean";
						case "Void", "StdTypes.Void":
							"Unit";
						case "Null", "StdTypes.Null" if (params.length == 1):
							wrapNullable(params[0]);
						case "haxe.ds.Map", "Map" if (params.length == 2):
							"MutableMap<" + of(params[0]) + ", " + of(params[1]) + ">";
						case "std.ReadOnlyArray" if (params.length == 1):
							"List<" + of(params[0]) + ">";
						case "haxe.Int64":
							"Long";
						case _:
							of(underlying);
					}
				}
			case TClass(fullName, params):
				lowerNamedClass(fullName, params);
			case TInterface(fullName, params):
				lowerNamedClass(fullName, params);
			case TTypedef(_, fullName, params, target):
				if (fullName == "haxe.io.Bytes") {
					"ByteArray";
				} else if (fullName == "Map" && params.length == 2) {
					"MutableMap<" + of(params[0]) + ", " + of(params[1]) + ">";
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					if (KotlinImports.isResidentModule(modName)) {
						of(target);
					} else if (isNullableAlias(target)) {
						of(target);
					} else if (params.length == 0) {
						imports.requireType(modName, shortName);
						imports.qualify(modName, shortName);
					} else {
						fail(t);
					}
				}
			case TEnum(fullName, params):
				if (isStdResultEnum(fullName) && params.length == 2) {
					imports.requireBoringResult();
					"BoringResult<" + of(params[0]) + ", " + of(params[1]) + ">";
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					var owner = state.getPayloadEnumOwner(modName);
					if (owner != null) {
						var ownerMod = replaceLastSegment(modName, owner);
						imports.requireType(ownerMod, owner);
						imports.qualify(ownerMod, owner);
					} else {
						imports.requireType(modName, shortName);
						var qName = imports.qualify(modName, shortName);
						if (params.length > 0) {
							var renderedParams:Array<String> = [];
							var i = 0;
							while (i < params.length) {
								renderedParams.push(of(params[i]));
								i = i + 1;
							}
							qName + "<" + renderedParams.join(", ") + ">";
						} else {
							qName;
						}
					}
				}
			case TFn(args, ret):
				var argParts:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					argParts.push(of(args[i].ty));
					i = i + 1;
				}
				"(" + argParts.join(", ") + ") -> " + of(ret);
			case TAnon(_, _):
				ctx.error("anonymous structure types must be named typedefs before Kotlin translation");
				"Any";
			case TParam(info):
				info.name;
			case TTypeRef(target):
				of(target);
			case TError:
				"Any?";
		};
	}

	function lowerNamedClass(fullName:String, params:Array<IrType>):String {
		return switch (fullName) {
			case "String":
				"String";
			case "haxe.Exception":
				"RuntimeException";
			case "std.StringBuf", "StringBuf":
				"StringBuilder";
			case "Array" if (params.length == 1):
				"MutableList<" + of(params[0]) + ">";
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				"List<" + of(params[0]) + ">";
			case "haxe.io.Bytes":
				"ByteArray";
			case "haxe.io.BytesBuffer":
				imports.requireType(moduleOf(fullName), "BytesBuffer");
				"BytesBuffer";
			case "std.HashMap" if (params.length == 2):
				"HashMap<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "Map", "haxe.ds.Map" if (params.length == 2):
				"MutableMap<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "std.SortedMap" if (params.length == 2):
				imports.requireType(fullName, "SortedMapTable");
				"SortedMapTable<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "std.SortedMapBuilder" if (params.length == 2):
				imports.requireType(fullName, "SortedMapTableBuilder");
				"SortedMapTableBuilder<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "std.SortedSet" if (params.length == 1):
				imports.requireType(fullName, "SortedSetTable");
				"SortedSetTable<" + of(params[0]) + ">";
			case "std.SortedSetBuilder" if (params.length == 1):
				imports.requireType(fullName, "SortedSetTableBuilder");
				"SortedSetTableBuilder<" + of(params[0]) + ">";
			case _:
				var modName = moduleOf(fullName);
				var rawShort = shortNameOf(fullName);
				var declared = KotlinImports.declarationName(modName, rawShort);
				imports.requireType(modName, declared);
				if (params.length > 0) {
					var renderedParams:Array<String> = [];
					var i = 0;
					while (i < params.length) {
						renderedParams.push(of(params[i]));
						i = i + 1;
					}
					declared + "<" + renderedParams.join(", ") + ">";
				} else {
					declared;
				}
		};
	}

	/** Wraps a type in `TNull` so `of` renders it as a Kotlin nullable `T?`. */
	public function makeNullable(t:IrType):IrType {
		return switch (t) {
			case TNull(_): t;
			case TAbstract(fullName, _, _) if (fullName == "Null" || fullName == "StdTypes.Null"): t;
			case _: TNull(t);
		};
	}

	public static function isStdResultEnum(fullName:String):Bool {
		return fullName == "std.Result.Result" || fullName == "std.Result";
	}

	public static function stdResultParams(t:Null<IrType>, symtab:IrSymtab):Null<{ok:IrType, err:IrType}> {
		if (t == null) {
			return null;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TEnum(fullName, params) if (isStdResultEnum(fullName) && params.length == 2):
				{ok: params[0], err: params[1]};
			case _:
				null;
		};
	}

	public static function isStdResultType(t:Null<IrType>, symtab:IrSymtab):Bool {
		return stdResultParams(t, symtab) != null;
	}

	public static function isNullableType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TNull(_): true;
			case TAbstract(fullName, _, _) if (fullName == "Null" || fullName == "StdTypes.Null"): true;
			case _: false;
		};
	}

	static function isNullableAlias(t:IrType):Bool {
		return switch (t) {
			case TNull(_): true;
			case TAbstract(fullName, _, _) if (fullName == "Null" || fullName == "StdTypes.Null"): true;
			case _: false;
		};
	}

	public static function isValueTypeAbstract(abs:IrAbstractDecl):Bool {
		return IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(abs.meta, ":valueType");
	}

	public static function isValueTypeClass(cls:IrClassDecl):Bool {
		return IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(cls.meta, ":valueType");
	}

	public function moduleOf(fullName:String):String {
		var entry = view.getType(fullName);
		if (entry != null) {
			return entry.moduleName;
		}
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(0, dot);
	}

	public static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}

	public static function classifyKey(t:Null<IrType>, symtab:IrSymtab, ctx:CompileContext):KeyDomain {
		return PolicyQueries.classifyKey(t, symtab, ctx);
	}

	public static function canEmitDataClassComparator(cls:IrClassDecl, symtab:IrSymtab):Bool {
		return canEmitDataClassComparatorSeen(cls, symtab, []);
	}

	public static function isComputedGetterField(cls:IrClassDecl, field:IrField):Bool {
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

	static function canEmitDataClassComparatorSeen(cls:IrClassDecl, symtab:IrSymtab, seen:Array<String>):Bool {
		if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
			return false;
		}
		if (seen.indexOf(cls.fullName) >= 0) {
			return true;
		}
		seen.push(cls.fullName);
		var i = 0;
		while (i < cls.fields.length) {
			var f:IrField = cls.fields[i];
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

	public static function isDataClassFieldKey(t:IrType, symtab:IrSymtab):Bool {
		return isDataClassFieldKeySeen(t, symtab, []);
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
				if (fullName == "String") {
					true;
				} else if (fullName == "Array" && params.length == 1) {
					isDataClassFieldKeySeen(params[0], symtab, seen);
				} else if (fullName == "std.SortedSet" && params.length == 1) {
					isDataClassFieldKeySeen(params[0], symtab, seen);
				} else if (fullName == "std.SortedMap" && params.length == 2) {
					isDataClassFieldKeySeen(params[0], symtab, seen) && isDataClassFieldKeySeen(params[1], symtab, seen);
				} else if (fullName == "std.HashMap" && params.length == 2) {
					isDataClassFieldKeySeen(params[0], symtab, seen) && isDataClassFieldKeySeen(params[1], symtab, seen);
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

	static function replaceLastSegment(modName:String, replacement:String):String {
		var dot = modName.lastIndexOf(".");
		return dot < 0 ? replacement : modName.substr(0, dot + 1) + replacement;
	}

	function wrapNullable(inner:IrType):String {
		var rendered = of(inner);
		var isFn = switch (IrQueries.follow(inner, view.symtab)) {
			case TFn(_, _): true;
			case _: false;
		};
		if (isFn) {
			return "(" + rendered + ")?";
		}
		if (StringTools.endsWith(rendered, "?")) {
			return rendered;
		}
		return rendered + "?";
	}

	function fail(t:IrType):String {
		ctx.error("type has no Kotlin lowering in the translatable subset: " + IrTypeUtil.formatCanonical(t));
		return "";
	}
}

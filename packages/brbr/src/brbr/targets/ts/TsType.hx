package brbr.targets.ts;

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
import brbr.policy.PolicyQueries;
import brbr.policy.PolicyQueries.KeyDomain;

/**
 * Type mapping from the translatable Boring IR subset to TypeScript, per
 * docs/specs/features/14-type-system-mapping.md and the stdlib rulings:
 * haxe.io.Bytes is Uint8Array (stdlib/01), haxe.io.BytesBuffer is the
 * runtime growth class (stdlib/02), haxe.Int64 stays out of value
 * domain (stdlib/05), ReadOnlyArray<T> is `readonly T[]` (features/18).
 */
class TsType {
	final imports:TsImports;
	final view:IrView;
	final ctx:CompileContext;

	public function new(imports:TsImports, view:IrView, ctx:CompileContext) {
		this.imports = imports;
		this.view = view;
		this.ctx = ctx;
	}

	public function of(t:Null<IrType>):String {
		if (t == null) {
			return "void";
		}
		return switch (t) {
			case TVoid:
				"void";
			case TBool:
				"boolean";
			case TInt(_):
				"number";
			case TFloat(_):
				"number";
			case TString:
				"string";
			case TNull(inner):
				var innerText = of(inner);
				switch (IrQueries.follow(inner, view.symtab)) {
					case TFn(_, _): "(" + innerText + ") | null";
					case _: innerText + " | null";
				};
			case TAbstract(fullName, params, underlying):
				var absDecl = view.getAbstract(fullName);
				if (absDecl != null && isValueTypeAbstract(absDecl)) {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					imports.type(modName, shortName);
					shortName;
				} else {
					switch (fullName) {
						case "Int", "Float", "StdTypes.Int", "StdTypes.Float":
							"number";
						case "Bool", "StdTypes.Bool":
							"boolean";
						case "Void", "StdTypes.Void":
							"void";
						case "Null", "StdTypes.Null" if (params.length == 1):
							var innerText = of(params[0]);
							switch (IrQueries.follow(params[0], view.symtab)) {
								case TFn(_, _): "(" + innerText + ") | null";
								case _: innerText + " | null";
							};
						case "haxe.ds.Map", "Map" if (params.length == 2):
							"Map<" + of(params[0]) + ", " + of(params[1]) + ">";
						case "std.ReadOnlyArray" if (params.length == 1):
							"readonly " + arrayElement(params[0]) + "[]";
						case "haxe.Int64":
							"bigint";
						case _:
							of(underlying);
					}
				}
			case TClass(fullName, params):
				lowerNamedClass(fullName, params);
			case TInterface(fullName, params):
				lowerNamedClass(fullName, params);
			case TTypedef(_, fullName, params, _):
				if (fullName == "haxe.io.Bytes") {
					"Uint8Array";
				} else if (fullName == "std.FsError" || fullName == "std.Fs.FsError" || fullName == "__extern__.FsError" || fullName == "FsError") {
					imports.typeName("std.FsError", "FsError");
				} else if (fullName == "Map" && params.length == 2) {
					"Map<" + of(params[0]) + ", " + of(params[1]) + ">";
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					if (TsImports.isResidentModule(modName) && params.length > 0) {
						var renderedParams:Array<String> = [];
						var pi = 0;
						while (pi < params.length) {
							renderedParams.push(of(params[pi]));
							pi = pi + 1;
						}
						shortName + "<" + renderedParams.join(", ") + ">";
					} else if (params.length == 0) {
						imports.type(modName, shortName);
						shortName;
					} else {
						var localName = imports.typeName(modName, shortName);
						var renderedParams:Array<String> = [];
						var pi = 0;
						while (pi < params.length) {
							renderedParams.push(of(params[pi]));
							pi = pi + 1;
						}
						localName + "<" + renderedParams.join(", ") + ">";
					}
				}
			case TEnum(fullName, params):
				if (isStdResultEnum(fullName) && params.length == 2) {
					imports.runtime("BoringResult");
					"BoringResult<" + of(params[0]) + ", " + of(params[1]) + ">";
				} else if (fullName == "std.FsError" || fullName == "std.Fs.FsError" || fullName == "FsError") {
					imports.typeName("std.FsError", "FsError");
				} else if (fullName == "std.UStringFault" || fullName == "UStringFault") {
					imports.typeName("std.UStringFault", "UStringFault");
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					var localName = imports.typeName(modName, shortName);
					if (params.length > 0) {
						var renderedParams:Array<String> = [];
						var i = 0;
						while (i < params.length) {
							renderedParams.push(of(params[i]));
							i = i + 1;
						}
						localName + "<" + renderedParams.join(", ") + ">";
					} else {
						localName;
					}
				}
			case TFn(args, ret):
				var argParts:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					var arg = args[i];
					var argName = arg.name != "" ? arg.name : "a" + Std.string(i);
					argParts.push(argName + ": " + of(arg.ty));
					i = i + 1;
				}
				"(" + argParts.join(", ") + ") => " + of(ret);
			case TAnon(_, fields):
				var fieldParts:Array<String> = [];
				var i = 0;
				while (i < fields.length) {
					fieldParts.push(fields[i].name + ": " + of(fields[i].ty));
					i = i + 1;
				}
				"{" + fieldParts.join("; ") + "}";
			case TParam(info):
				info.name;
			case TTypeRef(target):
				of(target);
			case TError:
				"unknown";
		};
	}

	function lowerNamedClass(fullName:String, params:Array<IrType>):String {
		return switch (fullName) {
			case "String":
				"string";
			case "std.StringBuf", "StringBuf":
				"string[]";
			case "Array" if (params.length == 1):
				arrayElement(params[0]) + "[]";
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				"readonly " + arrayElement(params[0]) + "[]";
			case "haxe.Exception":
				"Error";
			case "EReg":
				"RegExp";
			case "std.HashMap" if (params.length == 2):
				"Map<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "haxe.io.Bytes":
				"Uint8Array";
			case "haxe.io.BytesBuffer":
				imports.runtime("BytesBuffer");
				"BytesBuffer";
			case "std.SortedMap" | "runtime.SortedMapTable" if (params.length == 2):
				imports.runtime("SortedMapTable");
				"SortedMapTable<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "std.SortedMapBuilder" | "runtime.SortedMapTableBuilder" if (params.length == 2):
				imports.runtime("SortedMapTableBuilder");
				"SortedMapTableBuilder<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "std.SortedSet" | "runtime.SortedSetTable" if (params.length == 1):
				imports.runtime("SortedSetTable");
				"SortedSetTable<" + of(params[0]) + ">";
			case "std.SortedSetBuilder" | "runtime.SortedSetTableBuilder" if (params.length == 1):
				imports.runtime("SortedSetTableBuilder");
				"SortedSetTableBuilder<" + of(params[0]) + ">";
			case _:
				var modName = moduleOf(fullName);
				var shortName = shortNameOf(fullName);
				var localName = imports.typeName(modName, shortName);
				if (params.length > 0) {
					var renderedParams:Array<String> = [];
					var i = 0;
					while (i < params.length) {
						renderedParams.push(of(params[i]));
						i = i + 1;
					}
					localName + "<" + renderedParams.join(", ") + ">";
				} else {
					localName;
				}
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

	public static function isValueTypeAbstract(abs:IrAbstractDecl):Bool {
		return IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(abs.meta, ":valueType");
	}

	public static function isValueTypeClass(cls:IrClassDecl):Bool {
		return IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(cls.meta, ":valueType");
	}

	public function moduleBase(module:String):String {
		var parts = module.split(".");
		return parts[parts.length - 1];
	}

	/** Resolves the declaring module path for a fully-qualified type name. */
	public function moduleOf(fullName:String):String {
		var entry = view.getType(fullName);
		if (entry != null) {
			return entry.moduleName;
		}
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(0, dot);
	}

	/** Extracts the unqualified type name from a fully-qualified type name. */
	public static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}

	/**
	 * An array element that is itself a nullable or ReadOnlyArray type renders
	 * wrapped in parentheses so postfix `[]` binds to the whole element type.
	 */
	function arrayElement(elem:IrType):String {
		return switch (elem) {
			case TNull(_): "(" + of(elem) + ")";
			case TAbstract(fullName, _, _) if (fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray"):
				"(" + of(elem) + ")";
			case TClass(fullName, _) if (fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray"):
				"(" + of(elem) + ")";
			case _:
				of(elem);
		};
	}

	public static function classifyKey(t:Null<IrType>, symtab:IrSymtab, ctx:CompileContext):KeyDomain {
		return PolicyQueries.classifyKey(t, symtab, ctx);
	}

	public static function isGetterOnlyProperty(cls:IrClassDecl, field:IrField):Bool {
		if (IrView.hasMeta(field.meta, ":getterOnly")) {
			return true;
		}
		if (field.isStatic || field.isFinal) {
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
						if (f.name == getterName) {
							hasGetter = true;
						} else if (f.name == setterName) {
							hasSetter = true;
						}
					case IFKVar(_, _):
				}
			}
			i = i + 1;
		}
		return hasGetter && !hasSetter;
	}

	public static function canEmitDataClassComparator(cls:IrClassDecl, symtab:IrSymtab):Bool {
		var visited:Array<String> = [];
		return canEmitDataClassComparatorInner(cls, symtab, visited);
	}

	static function canEmitDataClassComparatorInner(cls:IrClassDecl, symtab:IrSymtab, visited:Array<String>):Bool {
		if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
			return false;
		}
		if (visited.indexOf(cls.fullName) >= 0) {
			return true;
		}
		visited.push(cls.fullName);
		var i = 0;
		while (i < cls.fields.length) {
			var f:IrField = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _) if (!isGetterOnlyProperty(cls, f)):
					if (!isDataClassFieldKeyInner(f.ty, symtab, visited)) {
						return false;
					}
				case _:
			}
			i = i + 1;
		}
		return true;
	}

	public static function isDataClassFieldKey(t:IrType, symtab:IrSymtab):Bool {
		var visited:Array<String> = [];
		return isDataClassFieldKeyInner(t, symtab, visited);
	}

	static function isDataClassFieldKeyInner(t:IrType, symtab:IrSymtab, visited:Array<String>):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TInt(_), TFloat(_), TString, TBool:
				true;
			case TNull(inner):
				isDataClassFieldKeyInner(inner, symtab, visited);
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isDataClassFieldKeyInner(params[0], symtab, visited);
				} else if (fullName == "std.ReadOnlyArray" && params.length == 1) {
					isDataClassFieldKeyInner(params[0], symtab, visited);
				} else {
					false;
				}
			case TClass(fullName, params):
				if (fullName == "String") {
					true;
				} else if ((fullName == "Array" || fullName == "std.ReadOnlyArray") && params.length == 1) {
					isDataClassFieldKeyInner(params[0], symtab, visited);
				} else if (fullName == "std.SortedSet" && params.length == 1) {
					isDataClassFieldKeyInner(params[0], symtab, visited);
				} else if (fullName == "std.SortedMap" && params.length == 2) {
					isDataClassFieldKeyInner(params[0], symtab, visited) && isDataClassFieldKeyInner(params[1], symtab, visited);
				} else if (fullName == "std.HashMap" && params.length == 2) {
					isDataClassFieldKeyInner(params[0], symtab, visited) && isDataClassFieldKeyInner(params[1], symtab, visited);
				} else {
					var cls = symtab.findClass(fullName);
					cls != null && canEmitDataClassComparatorInner(cls, symtab, visited);
				}
			case TEnum(fullName, _):
				var en = symtab.findEnum(fullName);
				en != null && PolicyQueries.isParameterlessEnum(en);
			case _:
				false;
		};
	}

	function fail(t:IrType):String {
		ctx.error("type has no TypeScript lowering in the translatable subset: " + IrTypeUtil.formatCanonical(t));
		return "";
	}
}

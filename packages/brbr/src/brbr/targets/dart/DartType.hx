package brbr.targets.dart;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.FloatPrecision;
import brbr.policy.PolicyQueries;
import brbr.policy.PolicyQueries.KeyDomain;

typedef ResolvedStructRef = {
	module:String,
	name:String
}

typedef StructLookupFn = Array<IrAnonField>->Null<ResolvedStructRef>;

/**
 * Type mapping from the translatable Boring IR subset to Dart:
 * Int is `int` and Float is `double` (Dart VM integer is a 64-bit word,
 * Float is IEEE 754 binary64; `-D float-precision=f32` is rejected),
 * haxe.io.Bytes is `Uint8List`, haxe.io.BytesBuffer is `List<int>`,
 * String is native `String`, ReadOnlyArray<T> erases to `List<T>`,
 * haxe.Exception is `BoringException`, and std.Result<T, E> is
 * `BoringResult<T, E>`.
 */
class DartType {
	final imports:DartImports;
	final view:IrView;
	final ctx:CompileContext;
	var structLookup:Null<StructLookupFn>;

	public function new(
		imports:DartImports,
		view:IrView,
		ctx:CompileContext,
		?structLookup:StructLookupFn
	) {
		this.imports = imports;
		this.view = view;
		this.ctx = ctx;
		this.structLookup = structLookup;
	}

	public function setStructLookup(fn:StructLookupFn):Void {
		this.structLookup = fn;
	}

	/**
	 * Dart does not support an f32 value representation (double is always binary64).
	 * Rejects `-D float-precision=f32` with a clear compile error.
	 */
	public static function checkFloatPrecision(ctx:CompileContext):Bool {
		if (FloatPrecision.isF32(ctx)) {
			ctx.error("Dart target does not support -D float-precision=f32; use f64 (double)");
			return false;
		}
		return true;
	}

	public function of(t:Null<IrType>):String {
		if (t == null) {
			return "void";
		}
		return switch (t) {
			case TVoid:
				"void";
			case TBool:
				"bool";
			case TInt(_):
				"int";
			case TFloat(_):
				"double";
			case TString:
				"String";
			case TNull(inner):
				wrapOptional(of(inner));
			case TAbstract(fullName, params, underlying):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					wrapOptional(of(params[0]));
				} else {
					var absDecl = view.getAbstract(fullName);
					if (absDecl != null && isValueTypeAbstract(absDecl)) {
						var modName = moduleOf(fullName);
						var shortName = shortNameOf(fullName);
						var prefix = imports.type(modName, shortName);
						prefix.length > 0 ? prefix + "." + shortName : shortName;
					} else {
						switch (fullName) {
							case "Int", "StdTypes.Int":
								"int";
							case "Float", "StdTypes.Float":
								"double";
							case "Bool", "StdTypes.Bool":
								"bool";
							case "Void", "StdTypes.Void":
								"void";
							case "Null", "StdTypes.Null" if (params.length == 1):
								wrapOptional(of(params[0]));
							case "haxe.ds.Map", "Map" if (params.length == 2):
								"Map<" + of(params[0]) + ", " + of(params[1]) + ">";
							case "std.ReadOnlyArray" if (params.length == 1):
								"List<" + of(params[0]) + ">";
							case "haxe.Int64":
								"int";
							case _:
								of(underlying);
						}
					}
				}
			case TClass(fullName, params):
				lowerNamedClass(fullName, params);
			case TInterface(fullName, params):
				lowerNamedClass(fullName, params);
			case TTypedef(_, fullName, params, target):
				if (fullName == "haxe.io.Bytes") {
					imports.useTypedData();
					"Uint8List";
				} else if (fullName == "Map" && params.length == 2) {
					"Map<" + of(params[0]) + ", " + of(params[1]) + ">";
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					if (DartImports.isResidentModule(modName) && params.length > 0) {
						of(target);
					} else if (params.length == 0) {
						var prefix = imports.type(modName, shortName);
						prefix.length > 0 ? prefix + "." + shortName : shortName;
					} else {
						fail(t);
					}
				}
			case TEnum(fullName, params):
				if (isStdResultEnum(fullName) && params.length == 2) {
					runtimeTypeRef("BoringResult", params);
				} else if (fullName == "std.UStringFault" || fullName == "UStringFault") {
					imports.runtime("UStringFault");
					var prefix = imports.runtimePrefix();
					prefix.length > 0 ? prefix + ".UStringFault" : "UStringFault";
				} else if (fullName == "std.FsError") {
					"String";
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					var prefix = imports.type(modName, shortName);
					var head = prefix.length > 0 ? prefix + "." + shortName : shortName;
					if (params.length > 0) {
						var renderedParams:Array<String> = [];
						var i = 0;
						while (i < params.length) {
							renderedParams.push(of(params[i]));
							i = i + 1;
						}
						head + "<" + renderedParams.join(", ") + ">";
					} else {
						head;
					}
				}
			case TFn(args, ret):
				// Dart spells a function type with the return first.
				var argParts:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					argParts.push(of(args[i].ty));
					i = i + 1;
				}
				of(ret) + " Function(" + argParts.join(", ") + ")";
			case TAnon(_, fields):
				var lookup = structLookup;
				if (lookup != null) {
					var resolved:Null<ResolvedStructRef> = lookup(fields);
					if (resolved != null) {
						var modName:String = resolved.module;
						var resName:String = resolved.name;
						var prefix = imports.type(modName, resName);
						return prefix.length > 0 ? prefix + "." + resName : resName;
					}
				}
				var fieldNames:Array<String> = [];
				var i = 0;
				while (i < fields.length) {
					fieldNames.push(fields[i].name);
					i = i + 1;
				}
				sortStrings(fieldNames);
				ctx.error("anonymous structure types must be named typedefs before translation (fields: " + fieldNames.join(", ") + ")");
				"";
			case TParam(info):
				info.name;
			case TTypeRef(target):
				of(target);
			case TError:
				"Object?";
		};
	}

	function lowerNamedClass(fullName:String, params:Array<IrType>):String {
		return switch (fullName) {
			case "String":
				"String";
			case "haxe.Exception":
				runtimeExceptionTypeRef();
			case "EReg":
				imports.runtime("EReg");
				var p = imports.runtimePrefix();
				p.length > 0 ? p + ".EReg" : "EReg";
			case "std.StringBuf", "StringBuf":
				"StringBuffer";
			case "Array" if (params.length == 1):
				"List<" + of(params[0]) + ">";
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				"List<" + of(params[0]) + ">";
			case "haxe.io.Bytes":
				imports.useTypedData();
				"Uint8List";
			case "haxe.io.BytesBuffer":
				"List<int>";
			case "std.HashMap" if (params.length == 2):
				"Map<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "std.SortedMap", "runtime.SortedMapTable", "SortedMapTable" if (params.length == 2):
				runtimeTypeRef("SortedMapTable", params);
			case "std.SortedMapBuilder", "runtime.SortedMapTableBuilder", "SortedMapTableBuilder" if (params.length == 2):
				runtimeTypeRef("SortedMapTableBuilder", params);
			case "std.SortedSet", "runtime.SortedSetTable", "SortedSetTable" if (params.length == 1):
				runtimeTypeRef("SortedSetTable", params);
			case "std.SortedSetBuilder", "runtime.SortedSetTableBuilder", "SortedSetTableBuilder" if (params.length == 1):
				runtimeTypeRef("SortedSetTableBuilder", params);
			case _:
				var modName = moduleOf(fullName);
				var shortName = shortNameOf(fullName);
				var prefix = imports.value(modName, shortName);
				var head = prefix.length > 0 ? prefix + "." + shortName : shortName;
				if (params.length > 0) {
					var renderedParams:Array<String> = [];
					var i = 0;
					while (i < params.length) {
						renderedParams.push(of(params[i]));
						i = i + 1;
					}
					head + "<" + renderedParams.join(", ") + ">";
				} else {
					head;
				}
		};
	}

	/**
	 * A type of the runtime library with its arguments applied.
	 */
	function runtimeTypeRef(name:String, params:Array<IrType>):String {
		var rtKey = (name == "SortedMapTable" || name == "SortedMapTableBuilder" || name == "SortedSetTable" || name == "SortedSetTableBuilder")
			? "SortedTable"
			: name;
		imports.runtime(rtKey);
		var prefix = imports.runtimePrefix();
		var head = prefix.length > 0 ? prefix + "." + name : name;
		var renderedParams:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			renderedParams.push(of(params[i]));
			i = i + 1;
		}
		return head + "<" + renderedParams.join(", ") + ">";
	}

	/** The bare haxe.Exception base as the runtime BoringException type. */
	function runtimeExceptionTypeRef():String {
		var prefix = imports.runtimePrefix();
		return prefix.length > 0 ? prefix + ".BoringException" : "BoringException";
	}

	/** Optional rendering: a trailing question mark on the whole type. */
	public static function wrapOptional(inner:String):String {
		return StringTools.endsWith(inner, "?") ? inner : inner + "?";
	}

	public static function isNullableType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TNull(_): true;
			case TAbstract(fullName, _, _): fullName == "Null" || fullName == "StdTypes.Null";
			case _: false;
		};
	}

	public static function isFloatType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TFloat(_): true;
			case TNull(inner): isFloatType(inner, symtab);
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isFloatType(params[0], symtab);
				} else {
					fullName == "Float" || fullName == "StdTypes.Float";
				}
			case _: false;
		};
	}

	public static function isIntType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TInt(_): true;
			case TNull(inner): isIntType(inner, symtab);
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isIntType(params[0], symtab);
				} else {
					fullName == "Int" || fullName == "StdTypes.Int" || fullName == "haxe.Int64";
				}
			case _: false;
		};
	}

	public static function isListType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TNull(inner): isListType(inner, symtab);
			case TClass(fullName, _): fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case TAbstract(fullName, params, _):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isListType(params[0], symtab);
				} else {
					fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
				}
			case _: false;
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
		return IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(abs.meta, "valueType") || IrView.hasMeta(abs.meta, ":valueType");
	}

	public static function isValueTypeClass(cls:IrClassDecl):Bool {
		return IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(cls.meta, "valueType") || IrView.hasMeta(cls.meta, ":valueType");
	}

	public static function classifyKey(t:Null<IrType>, symtab:IrSymtab, ctx:CompileContext):KeyDomain {
		return PolicyQueries.classifyKey(t, symtab, ctx);
	}

	public static function canEmitDataClassComparator(cls:IrClassDecl, view:IrView):Bool {
		return DartComparisonPlan.schema(cls, view) != null;
	}

	/**
	 * Renders an empty array literal with its explicit Dart element type
	 * (`<T>[]`) so Dart never infers `List<dynamic>`.
	 */
	public function emptyArrayLiteral(elemType:Null<IrType>):String {
		if (elemType == null) {
			return "<Object?>[]";
		}
		return switch (elemType) {
			case TError: "<Object?>[]";
			case _: "<" + of(elemType) + ">[]";
		};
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

	static function sortStrings(items:Array<String>):Void {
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

	function fail(t:IrType):String {
		ctx.error("type has no Dart lowering in the translatable subset: " + IrTypeUtil.formatCanonical(t));
		return "";
	}
}

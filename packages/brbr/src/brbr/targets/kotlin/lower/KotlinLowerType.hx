package brbr.targets.kotlin.lower;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinImports;
import brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt;

/**
 * Lowers `bir.IrTypes.IrType` directly into typed `TType<KotlinTyExt>` nodes
 * without emitting target source strings.
 *
 * Preserves Kotlin mappings:
 *   - Void / TVoid -> `Unit` (`TSUnit`)
 *   - Bool -> `Boolean` (`TSBool`)
 *   - Int (8/16/32/64) -> `Byte` / `Short` / `Int` / `Long`
 *   - UInt (8/16/32/64) -> `UByte` / `UShort` / `UInt` / `ULong`
 *   - Float (32/64) -> `Float` / `Double`
 *   - String -> `String` (`TSString`)
 *   - Char -> `Char` (`TSChar`)
 *   - haxe.io.Bytes -> `ByteArray` (`TSBytes`)
 *   - Null<T> / TNull(T) -> `T?` (`TTyNullable`)
 *   - Array<T> -> `MutableList<T>` (`TTyArray(..., false)`)
 *   - std.ReadOnlyArray<T> -> `List<T>` (`TTyArray(..., true)`)
 *   - std.Result<Ok, Err> -> `BoringResult<Ok, Err>` (`TTyResult`)
 *   - TFn -> Kotlin function type (`TTyFn`)
 *   - Star projection / non-null / variance -> `KotlinTyExt`
 */
class KotlinLowerType {
	public static var activePrivateTypeRenames:Null<Map<String, String>> = null;

	public static function resolvePrivateTypeName(fullName:String, fallbackShort:String):String {
		if (activePrivateTypeRenames != null && fullName != null) {
			var renamed = activePrivateTypeRenames.get(fullName);
			if (renamed != null) {
				return renamed;
			}
		}
		return fallbackShort;
	}

	final view:Null<IrView>;
	final ownership:Null<SymbolOwnershipTable>;
	final float32:Bool;

	public function new(?view:IrView, ?ownership:SymbolOwnershipTable, float32:Bool = false) {
		this.view = view;
		this.ownership = ownership;
		this.float32 = float32;
	}

	public function lowerType(t:Null<IrType>):TType<KotlinTyExt> {
		if (t == null) {
			return CoreAst.unitType();
		}
		return switch (t) {
			case TVoid:
				CoreAst.unitType();
			case TBool:
				CoreAst.boolType();
			case TInt(width):
				lowerIntWidth(width, true);
			case TFloat(role):
				var bits = (float32 || (KotlinLowerExpr.getBeepFloatRoleMode() && role == FRValue)) ? 32 : 64;
				CoreAst.floatType(bits, role);
			case TString:
				CoreAst.stringType();
			case TNull(inner):
				wrapNullableType(lowerType(inner));
			case TClass(fullName, params):
				lowerNamedClass(fullName, params);
			case TInterface(fullName, params):
				lowerNamedClass(fullName, params);
			case TEnum(fullName, params):
				lowerEnum(fullName, params);
			case TAbstract(fullName, params, underlying):
				lowerAbstract(fullName, params, underlying);
			case TTypedef(_, fullName, params, target):
				lowerTypedef(fullName, params, target);
			case TAnon(typeId, _):
				TTyNamed("anon#" + Std.string(typeId), "Anon" + Std.string(typeId), []);
			case TFn(args, ret):
				var fnParams:Array<TFnParamType<KotlinTyExt>> = [];
				var i = 0;
				while (i < args.length) {
					var a = args[i];
					fnParams.push({
						name: a.name != "" ? a.name : null,
						ty: lowerType(a.ty),
						isOptional: a.isOptional
					});
					i = i + 1;
				}
				TTyFn(fnParams, lowerReturnType(ret));
			case TParam(info):
				TTyParam(info.name);
			case TTypeRef(target):
				lowerType(target);
			case TError:
				CoreAst.nullableType(TTyNamed("kotlin.Any", "Any", []));
		};
	}

	public function lowerReturnType(t:Null<IrType>):TType<KotlinTyExt> {
		if (t == null) {
			return CoreAst.unitType();
		}
		return lowerType(t);
	}

	public function lowerTypeParams(params:Array<IrTypeParamInfo>):Array<TTypeParam<KotlinTyExt>> {
		var out:Array<TTypeParam<KotlinTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var bounds:Array<TType<KotlinTyExt>> = [];
			var j = 0;
			while (j < p.constraints.length) {
				bounds.push(lowerType(p.constraints[j]));
				j = j + 1;
			}
			out.push({
				name: p.name,
				bounds: bounds
			});
			i = i + 1;
		}
		return out;
	}

	public static function starProjection():TType<KotlinTyExt> {
		return TTyExt(KTStarProjection);
	}

	public static function nonNullType(inner:TType<KotlinTyExt>):TType<KotlinTyExt> {
		return TTyExt(KTNonNull(inner));
	}

	public static function varianceType(isOut:Bool, inner:TType<KotlinTyExt>):TType<KotlinTyExt> {
		return TTyExt(KTVariance(isOut, inner));
	}

	public static function isStdResultEnum(fullName:String):Bool {
		return fullName == "std.Result.Result" || fullName == "std.Result" || fullName == "Result";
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

	public static function isValueTypeAbstract(abs:IrAbstractDecl):Bool {
		return IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE)
			|| IrView.hasMeta(abs.meta, "valueType")
			|| IrView.hasMeta(abs.meta, ":valueType");
	}

	public static function isValueTypeClass(cls:IrClassDecl):Bool {
		return IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE)
			|| IrView.hasMeta(cls.meta, "valueType")
			|| IrView.hasMeta(cls.meta, ":valueType");
	}

	public static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}

	function lowerNamedClass(fullName:String, params:Array<IrType>):TType<KotlinTyExt> {
		return switch (fullName) {
			case "String":
				CoreAst.stringType();
			case "haxe.Exception", "Exception":
				TTyNamed("haxe.Exception", "RuntimeException", []);
			case "std.StringBuf", "StringBuf":
				TTyNamed("std.StringBuf", "StringBuilder", []);
			case "Array" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), false);
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "std.ReadOnlySlice", "ReadOnlySlice" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "std.ReadOnlyInt32View", "ReadOnlyInt32View":
				TTyNamed(fullName, "java.nio.IntBuffer", []);
			case "std.BytesView", "BytesView":
				TTyNamed(fullName, "java.nio.ByteBuffer", []);
			case "haxe.io.Bytes":
				CoreAst.bytesType();
			case "haxe.io.BytesBuffer":
				TTyNamed("haxe.io.BytesBuffer", "BytesBuffer", []);
			case "Int64", "std.Int64", "haxe.Int64":
				CoreAst.int64Type();
			case "UInt64", "std.UInt64", "haxe.UInt64":
				CoreAst.uint64Type();
			case "std.HashMap" if (params.length == 2):
				TTyNamed(fullName, "HashMap", lowerTypeList(params));
			case "haxe.ds.StringMap", "StringMap" if (params.length == 1):
				TTyNamed(fullName, "HashMap", [CoreAst.stringType(), lowerType(params[0])]);
			case "haxe.ds.IntMap", "IntMap" if (params.length == 1):
				TTyNamed(fullName, "HashMap", [CoreAst.int32Type(), lowerType(params[0])]);
			case "Map", "haxe.ds.Map" if (params.length == 2):
				TTyNamed(fullName, "MutableMap", lowerTypeList(params));
			case "std.SortedMap", "runtime.SortedMapTable", "SortedMapTable" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTable", lowerTypeList(params));
			case "std.SortedMapBuilder", "runtime.SortedMapTableBuilder", "SortedMapTableBuilder" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTableBuilder", lowerTypeList(params));
			case "std.SortedSet", "runtime.SortedSetTable", "SortedSetTable" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTable", lowerTypeList(params));
			case "std.SortedSetBuilder", "runtime.SortedSetTableBuilder", "SortedSetTableBuilder" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTableBuilder", lowerTypeList(params));
			case _:
				var modName = moduleOf(fullName);
				var declared = resolvePrivateTypeName(fullName, KotlinImports.declarationName(modName, shortNameOf(fullName)));
				TTyNamed(fullName, declared, lowerTypeList(params));
		};
	}

	function lowerEnum(fullName:String, params:Array<IrType>):TType<KotlinTyExt> {
		if (isStdResultEnum(fullName) && params.length == 2) {
			return CoreAst.resultType(lowerType(params[0]), lowerType(params[1]));
		}
		return TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params));
	}

	function lowerAbstract(fullName:String, params:Array<IrType>, underlying:IrType):TType<KotlinTyExt> {
		if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
			return wrapNullableType(lowerType(params[0]));
		}
		if (view != null) {
			var absDecl = view.getAbstract(fullName);
			if (absDecl != null && isValueTypeAbstract(absDecl)) {
				return TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params));
			}
		}
		return switch (fullName) {
			case "Int", "StdTypes.Int", "Int32", "std.Int32":
				CoreAst.int32Type();
			case "Int8", "std.Int8":
				CoreAst.int8Type();
			case "Int16", "std.Int16":
				CoreAst.int16Type();
			case "Int64", "std.Int64", "haxe.Int64":
				CoreAst.int64Type();
			case "UInt8", "std.UInt8":
				CoreAst.uint8Type();
			case "UInt16", "std.UInt16":
				CoreAst.uint16Type();
			case "UInt32", "std.UInt32", "UInt", "StdTypes.UInt":
				CoreAst.uint32Type();
			case "UInt64", "std.UInt64", "haxe.UInt64":
				CoreAst.uint64Type();
			case "Float", "StdTypes.Float":
				CoreAst.floatType(float32 ? 32 : 64, FRValue);
			case "Float32", "std.Float32":
				CoreAst.floatType(32, FRValue);
			case "Float64", "std.Float64":
				CoreAst.floatType(64, FRValue);
			case "Bool", "StdTypes.Bool":
				CoreAst.boolType();
			case "Void", "StdTypes.Void":
				CoreAst.unitType();
			case "Char", "std.Char":
				CoreAst.charType();
			case "Array" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), false);
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "std.ReadOnlySlice", "ReadOnlySlice" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "std.ReadOnlyInt32View", "ReadOnlyInt32View":
				TTyNamed(fullName, "java.nio.IntBuffer", []);
			case "std.BytesView", "BytesView":
				TTyNamed(fullName, "java.nio.ByteBuffer", []);
			case "haxe.ds.Map", "Map" if (params.length == 2):
				TTyNamed(fullName, "MutableMap", lowerTypeList(params));
			case _:
				lowerType(underlying);
		};
	}

	function lowerTypedef(fullName:String, params:Array<IrType>, target:IrType):TType<KotlinTyExt> {
		if (fullName == "haxe.io.Bytes") {
			return CoreAst.bytesType();
		}
		if (fullName == "Map" && params.length == 2) {
			return TTyNamed(fullName, "MutableMap", lowerTypeList(params));
		}
		var modName = moduleOf(fullName);
		if (SymbolOwnershipTable.isResidentModule(modName)) {
			return lowerType(target);
		}
		if (isNullableType(target)) {
			return lowerType(target);
		}
		if (params.length == 0) {
			return TTyNamed(fullName, shortNameOf(fullName), []);
		}
		return TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params));
	}

	function lowerTypeList(params:Array<IrType>):Array<TType<KotlinTyExt>> {
		var out:Array<TType<KotlinTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			out.push(lowerType(params[i]));
			i = i + 1;
		}
		return out;
	}

	function lowerIntWidth(width:Int, isSigned:Bool):TType<KotlinTyExt> {
		if (isSigned) {
			return switch (width) {
				case 8: CoreAst.int8Type();
				case 16: CoreAst.int16Type();
				case 64: CoreAst.int64Type();
				case _: CoreAst.int32Type();
			};
		}
		return switch (width) {
			case 8: CoreAst.uint8Type();
			case 16: CoreAst.uint16Type();
			case 64: CoreAst.uint64Type();
			case _: CoreAst.uint32Type();
		};
	}

	function moduleOf(fullName:String):String {
		if (view != null) {
			var entry = view.getType(fullName);
			if (entry != null) {
				return entry.moduleName;
			}
		}
		return SymbolOwnershipTable.moduleOf(fullName);
	}

	static function wrapNullableType(inner:TType<KotlinTyExt>):TType<KotlinTyExt> {
		return switch (inner) {
			case TTyNullable(_):
				inner;
			case TTyScalar(TSVoid) | TTyScalar(TSUnit):
				inner;
			case _:
				CoreAst.nullableType(inner);
		};
	}
}

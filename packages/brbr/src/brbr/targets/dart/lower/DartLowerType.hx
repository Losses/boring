package brbr.targets.dart.lower;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.policy.FloatPrecision;
import brbr.tast.CoreAst;
import brbr.targets.dart.DartComparisonPlan;
import brbr.targets.dart.ast.DartExt;
import brbr.targets.dart.ast.DartPrinterType;

/**
 * Lowers `bir.IrTypes.IrType` directly into typed `TType<DartTyExt>` nodes
 * without emitting target source strings.
 *
 * Preserves Dart 3 mappings:
 *   - Int (all widths) -> `int`
 *   - Float (all roles) -> `double` (binary64)
 *   - Bool -> `bool`
 *   - String -> `String`
 *   - haxe.io.Bytes -> `Uint8List` (`TSBytes`)
 *   - Null<T> / TNull(T) -> `T?` (`TTyNullable`)
 *   - Array<T> / ReadOnlyArray<T> -> `List<T>` (`TTyArray`)
 *   - std.Result<Ok, Err> -> `BoringResult<Ok, Err>` (`TTyResult`)
 *   - TFn -> `DartTyExt.DTFunction`
 *   - TAnon -> `DartTyExt.DTRecord`
 */
class DartLowerType {
	public static var activeBeepFloatRoleMode:Bool = false;

	final view:Null<IrView>;
	final ownership:Null<SymbolOwnershipTable>;

	public function new(?view:IrView, ?ownership:SymbolOwnershipTable) {
		this.view = view;
		this.ownership = ownership;
	}

	public function of(t:Null<IrType>):String {
		return DartPrinterType.printType(lowerType(t));
	}

	public function lowerType(t:Null<IrType>):TType<DartTyExt> {
		if (t == null) {
			return CoreAst.voidType();
		}
		return switch (t) {
			case TVoid:
				CoreAst.voidType();
			case TBool:
				CoreAst.boolType();
			case TInt(width):
				lowerIntWidth(width);
			case TFloat(role):
				var bits = (activeBeepFloatRoleMode && role == FRValue) ? 32 : 64;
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
			case TAnon(_, fields):
				var named:Array<{name:String, ty:TType<DartTyExt>}> = [];
				for (f in fields) {
					var fTy = lowerType(f.ty);
					if (f.isOptional) {
						fTy = wrapNullableType(fTy);
					}
					named.push({name: f.name, ty: fTy});
				}
				TTyExt(DTRecord([], named));
			case TFn(args, ret):
				var posParams:Array<TType<DartTyExt>> = [];
				var namedParams:Array<{name:String, ty:TType<DartTyExt>, required:Bool}> = [];
				for (a in args) {
					var argTy = lowerType(a.ty);
					posParams.push(argTy);
				}
				TTyExt(DTFunction(posParams, namedParams, lowerReturnType(ret)));
			case TParam(info):
				TTyParam(info.name);
			case TTypeRef(target):
				lowerType(target);
			case TError:
				CoreAst.nullableType(TTyNamed("dart.core.Object", "Object", []));
		};
	}

	public function lowerReturnType(t:Null<IrType>):TType<DartTyExt> {
		if (t == null) {
			return CoreAst.voidType();
		}
		return lowerType(t);
	}

	public function lowerTypeParams(params:Array<IrTypeParamInfo>):Array<TTypeParam<DartTyExt>> {
		var out:Array<TTypeParam<DartTyExt>> = [];
		for (p in params) {
			var bounds:Array<TType<DartTyExt>> = [];
			for (c in p.constraints) {
				bounds.push(lowerType(c));
			}
			out.push({
				name: p.name,
				bounds: bounds
			});
		}
		return out;
	}

	public static function checkFloatPrecision(ctx:CompileContext):Bool {
		if (FloatPrecision.isF32(ctx)) {
			ctx.error("Dart target does not support -D float-precision=f32; use f64 (double)");
			return false;
		}
		return true;
	}

	public static function canEmitDataClassComparator(cls:IrClassDecl, view:IrView):Bool {
		return DartComparisonPlan.schema(cls, view) != null;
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

	function lowerNamedClass(fullName:String, params:Array<IrType>):TType<DartTyExt> {
		return switch (fullName) {
			case "String":
				CoreAst.stringType();
			case "haxe.Exception", "Exception":
				TTyNamed("haxe.Exception", "BoringException", []);
			case "EReg":
				TTyNamed("EReg", "EReg", []);
			case "std.StringBuf", "StringBuf":
				TTyNamed("dart.core.StringBuffer", "StringBuffer", []);
			case "Array" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), false);
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "ReadOnlySlice", "beep.ReadOnlySlice", "std.ReadOnlySlice":
				TTyNamed(fullName, "Int32List", []);
			case "BytesView", "beep.BytesView", "std.BytesView":
				TTyNamed(fullName, "Uint8List", []);
			case "haxe.Int64", "Int64", "beep.Int64", "std.Int64", "UInt64", "beep.UInt64", "std.UInt64" if (activeBeepFloatRoleMode):
				TTyNamed("fixnum.Int64", "fixnum.Int64", []);
			case "haxe.io.Bytes":
				CoreAst.bytesType();
			case "haxe.io.BytesBuffer":
				TTyNamed("haxe.io.BytesBuffer", "BytesBuffer", []);
			case "std.HashMap", "haxe.ds.Map", "Map", "std.Map" if (params.length == 2):
				TTyNamed(fullName, "Map", [lowerType(params[0]), lowerType(params[1])]);
			case "haxe.ds.StringMap", "StringMap" if (params.length == 1):
				TTyNamed(fullName, "Map", [CoreAst.stringType(), lowerType(params[0])]);
			case "haxe.ds.IntMap", "IntMap" if (params.length == 1):
				TTyNamed(fullName, "Map", [CoreAst.int32Type(), lowerType(params[0])]);
			case "std.SortedMap", "runtime.SortedMapTable", "SortedMapTable" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTable", [lowerType(params[0]), lowerType(params[1])]);
			case "std.SortedMapBuilder", "runtime.SortedMapTableBuilder", "SortedMapTableBuilder" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTableBuilder", [lowerType(params[0]), lowerType(params[1])]);
			case "std.SortedSet", "runtime.SortedSetTable", "SortedSetTable" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTable", [lowerType(params[0])]);
			case "std.SortedSetBuilder", "runtime.SortedSetTableBuilder", "SortedSetTableBuilder" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTableBuilder", [lowerType(params[0])]);
			case _:
				TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params));
		};
	}

	function lowerEnum(fullName:String, params:Array<IrType>):TType<DartTyExt> {
		if (isStdResultEnum(fullName) && params.length == 2) {
			return CoreAst.resultType(lowerType(params[0]), lowerType(params[1]));
		}
		if (fullName == "std.UStringFault" || fullName == "UStringFault") {
			return TTyNamed("std.UStringFault", "UStringFault", []);
		}
		var shortName = shortNameOf(fullName);
		var collPrefix = DartImports.qualifyPrefixIfColliding(moduleOf(fullName), shortName);
		if (collPrefix != null) {
			return TTyNamed(fullName, collPrefix + "." + shortName, lowerTypeList(params));
		}
		return TTyNamed(fullName, shortName, lowerTypeList(params));
	}

	function lowerAbstract(fullName:String, params:Array<IrType>, underlying:IrType):TType<DartTyExt> {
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
			case "Int", "StdTypes.Int":
				CoreAst.int32Type();
			case "Float", "StdTypes.Float":
				CoreAst.floatType(64, FRValue);
			case "Bool", "StdTypes.Bool":
				CoreAst.boolType();
			case "Void", "StdTypes.Void":
				CoreAst.voidType();
			case "haxe.ds.Map", "Map" if (params.length == 2):
				TTyNamed(fullName, "Map", [lowerType(params[0]), lowerType(params[1])]);
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "ReadOnlySlice", "beep.ReadOnlySlice", "std.ReadOnlySlice":
				TTyNamed(fullName, "Int32List", []);
			case "BytesView", "beep.BytesView", "std.BytesView":
				TTyNamed(fullName, "Uint8List", []);
			case "haxe.Int64", "Int64", "beep.Int64", "std.Int64", "UInt64", "beep.UInt64", "std.UInt64":
				activeBeepFloatRoleMode
					? TTyNamed("fixnum.Int64", "fixnum.Int64", [])
					: CoreAst.int64Type();
			case _:
				lowerType(underlying);
		};
	}

	function lowerTypedef(fullName:String, params:Array<IrType>, target:IrType):TType<DartTyExt> {
		if (fullName == "haxe.io.Bytes") {
			return CoreAst.bytesType();
		}
		if (fullName == "Map" && params.length == 2) {
			return TTyNamed(fullName, "Map", [lowerType(params[0]), lowerType(params[1])]);
		}
		var modName = moduleOf(fullName);
		if (SymbolOwnershipTable.isResidentModule(modName) && params.length > 0) {
			return lowerType(target);
		}
		if (params.length == 0) {
			return TTyNamed(fullName, shortNameOf(fullName), []);
		}
		return TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params));
	}

	function lowerTypeList(params:Array<IrType>):Array<TType<DartTyExt>> {
		var out:Array<TType<DartTyExt>> = [];
		for (p in params) {
			out.push(lowerType(p));
		}
		return out;
	}

	function lowerIntWidth(width:Int):TType<DartTyExt> {
		return switch (width) {
			case 8: CoreAst.int8Type();
			case 16: CoreAst.int16Type();
			case 64: activeBeepFloatRoleMode
				? TTyNamed("fixnum.Int64", "fixnum.Int64", [])
				: CoreAst.int64Type();
			case _: CoreAst.int32Type();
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

	static function wrapNullableType(inner:TType<DartTyExt>):TType<DartTyExt> {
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

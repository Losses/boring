package brbr.targets.ts.lower;

import bir.IrAst.IrAbstractDecl;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsTyExt;

/**
 * Lowers `bir.IrTypes.IrType` directly into typed `TType<TsTyExt>` nodes
 * without emitting target source strings.
 */
class TsLowerType {
	final view:Null<IrView>;
	final ownership:Null<SymbolOwnershipTable>;

	public function new(?view:IrView, ?ownership:SymbolOwnershipTable) {
		this.view = view;
		this.ownership = ownership;
	}

	public function lowerType(t:Null<IrType>):TType<TsTyExt> {
		if (t == null) {
			return CoreAst.voidType();
		}
		return switch (t) {
			case TVoid:
				CoreAst.voidType();
			case TBool:
				CoreAst.boolType();
			case TInt(width):
				lowerIntWidth(width, true);
			case TFloat(role):
				CoreAst.floatType(64, role);
			case TString:
				CoreAst.stringType();
			case TNull(inner):
				CoreAst.nullableType(lowerType(inner));
			case TAbstract(fullName, params, underlying):
				lowerAbstract(fullName, params, underlying);
			case TClass(fullName, params):
				lowerNamedClass(fullName, params);
			case TInterface(fullName, params):
				lowerNamedClass(fullName, params);
			case TEnum(fullName, params):
				lowerEnum(fullName, params);
			case TTypedef(_, fullName, params, _):
				lowerTypedef(fullName, params);
			case TAnon(_, fields):
				lowerAnon(fields);
			case TFn(args, ret):
				var fnParams:Array<TFnParamType<TsTyExt>> = [];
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
				TTyExt(TTUnknown);
		};
	}

	public function lowerReturnType(t:Null<IrType>):TType<TsTyExt> {
		if (t == null) {
			return CoreAst.voidType();
		}
		return lowerType(t);
	}

	public function lowerTypeParams(params:Array<IrTypeParamInfo>):Array<TTypeParam<TsTyExt>> {
		var out:Array<TTypeParam<TsTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var bounds:Array<TType<TsTyExt>> = [];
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

	public function isBigIntType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TInt(width):
				width == 64;
			case TAbstract(fullName, _, underlying):
				if (fullName == "Int64"
					|| fullName == "std.Int64"
					|| fullName == "haxe.Int64"
					|| fullName == "UInt64"
					|| fullName == "std.UInt64"
					|| fullName == "haxe.UInt64") {
					true;
				} else {
					isBigIntType(underlying);
				}
			case TClass(fullName, _):
				fullName == "Int64"
					|| fullName == "std.Int64"
					|| fullName == "haxe.Int64"
					|| fullName == "UInt64"
					|| fullName == "std.UInt64"
					|| fullName == "haxe.UInt64";
			case TTypedef(_, _, _, target):
				isBigIntType(target);
			case TTypeRef(target):
				isBigIntType(target);
			case _:
				false;
		};
	}

	public function isFloat32Type(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TAbstract(fullName, _, underlying):
				if (fullName == "Float32" || fullName == "std.Float32") {
					true;
				} else {
					isFloat32Type(underlying);
				}
			case TTypedef(_, fullName, _, target):
				if (fullName == "Float32" || fullName == "std.Float32") {
					true;
				} else {
					isFloat32Type(target);
				}
			case TTypeRef(target):
				isFloat32Type(target);
			case _:
				false;
		};
	}

	public static function isStdResultEnum(fullName:String):Bool {
		return fullName == "std.Result.Result" || fullName == "std.Result" || fullName == "Result";
	}

	public static function isValueTypeAbstract(abs:IrAbstractDecl):Bool {
		return IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(abs.meta, ":valueType");
	}

	public static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}

	function lowerAbstract(fullName:String, params:Array<IrType>, underlying:IrType):TType<TsTyExt> {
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
				CoreAst.floatType(64, FRValue);
			case "Float32", "std.Float32":
				CoreAst.floatType(32, FRValue);
			case "Bool", "StdTypes.Bool":
				CoreAst.boolType();
			case "Void", "StdTypes.Void":
				CoreAst.voidType();
			case "Null", "StdTypes.Null" if (params.length == 1):
				CoreAst.nullableType(lowerType(params[0]));
			case "haxe.ds.Map", "Map" if (params.length == 2):
				TTyNamed(fullName, "Map", lowerTypeList(params));
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "std.ReadOnlySlice", "ReadOnlySlice" if (params.length == 1):
				// JS/TS has no memory-page read-only enforcement; tsc --strict enforces readonly view types.
				CoreAst.arrayType(lowerType(params[0]), true);
			case "std.ReadOnlyInt32View", "ReadOnlyInt32View":
				// JS/TS has no memory-page read-only enforcement; tsc --strict enforces readonly number[].
				CoreAst.arrayType(CoreAst.int32Type(), true);
			case _:
				lowerType(underlying);
		};
	}

	function lowerNamedClass(fullName:String, params:Array<IrType>):TType<TsTyExt> {
		return switch (fullName) {
			case "String":
				CoreAst.stringType();
			case "std.StringBuf", "StringBuf":
				TTyNamed("std.StringBuf", "StringBuf", []);
			case "Array" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), false);
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "std.ReadOnlySlice", "ReadOnlySlice" if (params.length == 1):
				// JS/TS has no memory-page read-only enforcement; tsc --strict enforces readonly view types.
				CoreAst.arrayType(lowerType(params[0]), true);
			case "std.ReadOnlyInt32View", "ReadOnlyInt32View":
				// JS/TS has no memory-page read-only enforcement; tsc --strict enforces readonly number[].
				CoreAst.arrayType(CoreAst.int32Type(), true);
			case "haxe.Exception", "Exception":
				TTyNamed(fullName, "Error", []);
			case "EReg":
				TTyNamed("EReg", "RegExp", []);
			case "haxe.ds.StringMap", "StringMap" if (params.length == 1):
				TTyNamed(fullName, "Map", [CoreAst.stringType(), lowerType(params[0])]);
			case "haxe.ds.IntMap", "IntMap" if (params.length == 1):
				TTyNamed(fullName, "Map", [CoreAst.int32Type(), lowerType(params[0])]);
			case "std.HashMap" if (params.length == 2):
				TTyNamed(fullName, "Map", lowerTypeList(params));
			case "haxe.io.Bytes":
				CoreAst.bytesType();
			case "haxe.io.BytesBuffer":
				TTyNamed("haxe.io.BytesBuffer", "BytesBuffer", []);
			case "Int64", "std.Int64", "haxe.Int64":
				CoreAst.int64Type();
			case "UInt64", "std.UInt64", "haxe.UInt64":
				CoreAst.uint64Type();
			case "std.SortedMap", "runtime.SortedMapTable" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTable", lowerTypeList(params));
			case "std.SortedMapBuilder", "runtime.SortedMapTableBuilder" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTableBuilder", lowerTypeList(params));
			case "std.SortedSet", "runtime.SortedSetTable" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTable", lowerTypeList(params));
			case "std.SortedSetBuilder", "runtime.SortedSetTableBuilder" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTableBuilder", lowerTypeList(params));
			case "Record" if (params.length == 0):
				TTyNamed("Record", "object", []);
			case _:
				TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params));
		};
	}

	function lowerEnum(fullName:String, params:Array<IrType>):TType<TsTyExt> {
		if (isStdResultEnum(fullName) && params.length == 2) {
			return CoreAst.resultType(lowerType(params[0]), lowerType(params[1]));
		}
		if (fullName == "std.FsError" || fullName == "std.Fs.FsError" || fullName == "FsError") {
			return TTyNamed("std.FsError", "FsError", []);
		}
		if (fullName == "std.UStringFault" || fullName == "UStringFault") {
			return TTyNamed("std.UStringFault", "UStringFault", []);
		}
		return TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params));
	}

	function lowerTypedef(fullName:String, params:Array<IrType>):TType<TsTyExt> {
		if (fullName == "haxe.io.Bytes") {
			return CoreAst.bytesType();
		}
		if (fullName == "std.FsError" || fullName == "std.Fs.FsError" || fullName == "__extern__.FsError" || fullName == "FsError") {
			return TTyNamed("std.FsError", "FsError", []);
		}
		if (fullName == "Map" && params.length == 2) {
			return TTyNamed("Map", "Map", lowerTypeList(params));
		}
		if (fullName == "Record" && params.length == 0) {
			return TTyNamed("Record", "Record", [CoreAst.stringType(), TTyExt(TTUnknown)]);
		}
		return TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params));
	}

	function lowerAnon(fields:Array<IrAnonField>):TType<TsTyExt> {
		var out:Array<{name:String, ty:TType<TsTyExt>, isOptional:Bool, isReadOnly:Bool}> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var loweredTy = lowerType(f.ty);
			if (f.isOptional) {
				loweredTy = switch (loweredTy) {
					case TTyNullable(_): loweredTy;
					case _: TTyNullable(loweredTy);
				};
			}
			out.push({
				name: f.name,
				ty: loweredTy,
				isOptional: f.isOptional,
				isReadOnly: f.isFinal
			});
			i = i + 1;
		}
		return TTyExt(TTRecordType(out));
	}

	function lowerTypeList(params:Array<IrType>):Array<TType<TsTyExt>> {
		var out:Array<TType<TsTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			out.push(lowerType(params[i]));
			i = i + 1;
		}
		return out;
	}

	function lowerIntWidth(width:Int, isSigned:Bool):TType<TsTyExt> {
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
}

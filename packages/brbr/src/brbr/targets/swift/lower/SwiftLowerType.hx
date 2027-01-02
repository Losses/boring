package brbr.targets.swift.lower;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;

/**
 * Lowers `bir.IrTypes.IrType` directly into typed `TType<SwiftTyExt>` nodes
 * without emitting target source strings.
 *
 * Preserves Swift 5.9+ mappings:
 *   - TVoid / Void -> `Void`
 *   - TBool / Bool -> `Bool`
 *   - TInt(8/16/32/64) -> `Int8` / `Int16` / `Int32` / `Int64`
 *   - UInt8 / UInt16 / UInt32 / UInt64 -> `UInt8` / `UInt16` / `UInt32` / `UInt64`
 *   - TFloat(role) -> `Float` (f32 mode or Float32) / `Double` (default binary64)
 *   - TString / String -> `String`
 *   - haxe.io.Bytes -> `[UInt8]` (`TSBytes`)
 *   - TNull(T) / Null<T> -> `T?` (`TTyNullable`)
 *   - Array<T> / ReadOnlyArray<T> -> `[T]` (`TTyArray`)
 *   - std.Result<Ok, Err> -> `TTyResult`
 *   - TInterface -> `any Protocol` (`STExistential`) for non-generic interfaces
 *   - TAnon -> Swift tuple (`TTyTuple`)
 *   - TFn -> Swift closure (`TTyFn`)
 */
class SwiftLowerType {
	public static var activeBeepFloatRoleMode:Bool = false;
	public static var activeTestImportModule:String = "";
	public static var activeLibraryModuleCheck:Null<String->Bool> = null;

	final view:Null<IrView>;
	final ownership:Null<SymbolOwnershipTable>;
	final useF32:Bool;

	public function new(?view:IrView, ?ownership:SymbolOwnershipTable, useF32:Bool = false) {
		this.view = view;
		this.ownership = ownership;
		this.useF32 = useF32;
	}

	public function lowerType(t:Null<IrType>):TType<SwiftTyExt> {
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
				var bits = (useF32 || (activeBeepFloatRoleMode && role == FRValue)) ? 32 : 64;
				CoreAst.floatType(bits, role);
			case TString:
				CoreAst.stringType();
			case TNull(inner):
				wrapNullableType(lowerType(inner));
			case TClass(fullName, params):
				lowerNamedClass(fullName, params);
			case TInterface(fullName, params):
				lowerInterface(fullName, params);
			case TEnum(fullName, params):
				lowerEnum(fullName, params);
			case TAbstract(fullName, params, underlying):
				lowerAbstract(fullName, params, underlying);
			case TTypedef(_, fullName, params, target):
				lowerTypedef(fullName, params, target);
			case TAnon(_, fields):
				lowerAnon(fields);
			case TFn(args, ret):
				lowerFn(args, ret);
			case TParam(info):
				TTyParam(info.name);
			case TTypeRef(target):
				lowerType(target);
			case TError:
				TTyNamed("Swift.Any", "Any", []);
		};
	}

	public function lowerReturnType(t:Null<IrType>):TType<SwiftTyExt> {
		if (t == null) {
			return CoreAst.voidType();
		}
		return lowerType(t);
	}

	public function lowerTypeParams(params:Array<IrTypeParamInfo>):Array<TTypeParam<SwiftTyExt>> {
		var out:Array<TTypeParam<SwiftTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var bounds:Array<TType<SwiftTyExt>> = [];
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

	public function lowerEscapingFnType(args:Array<IrFnArg>, ret:IrType):TType<SwiftTyExt> {
		return TTyExt(STEscaping(lowerFn(args, ret)));
	}

	public function lowerInOutType(t:Null<IrType>):TType<SwiftTyExt> {
		return TTyExt(STInOut(lowerType(t)));
	}

	public function lowerExistentialType(protocolName:String):TType<SwiftTyExt> {
		return TTyExt(STExistential(shortNameOf(protocolName)));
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

	function lowerNamedClass(fullName:String, params:Array<IrType>):TType<SwiftTyExt> {
		if ((fullName == "StringMap" || fullName == "haxe.ds.StringMap" || fullName == "std.StringMap") && params.length == 1) {
			return TTyNamed(fullName, "Dictionary", [CoreAst.stringType(), lowerType(params[0])]);
		}
		if ((fullName == "IntMap" || fullName == "haxe.ds.IntMap" || fullName == "std.IntMap") && params.length == 1) {
			return TTyNamed(fullName, "Dictionary", [CoreAst.int32Type(), lowerType(params[0])]);
		}
		if (isMapName(fullName) && params.length == 2) {
			return TTyNamed(fullName, "Dictionary", [lowerType(params[0]), lowerType(params[1])]);
		}
		if ((fullName == "swift.Buffer" || fullName == "Buffer") && params.length == 1) {
			return TTyNamed(fullName, "UnsafeMutablePointer", [lowerType(params[0])]);
		}
		if ((fullName == "swift.ConstBuffer" || fullName == "ConstBuffer") && params.length == 1) {
			return TTyNamed(fullName, "UnsafePointer", [lowerType(params[0])]);
		}
		return switch (fullName) {
			case "swift.RawPointer":
				activeBeepFloatRoleMode
					? TTyNamed(fullName, "Page", [])
					: TTyNamed(fullName, "UnsafeRawPointer", []);
			case "beep.Page", "Page":
				TTyNamed(fullName, "Page", []);
			case "String":
				CoreAst.stringType();
			case "std.StringBuf", "StringBuf":
				TTyNamed(fullName, "BoringStringBuf", []);
			case "haxe.Exception", "Exception":
				TTyNamed(fullName, "BoringException", []);
			case "Array" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), false);
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case "haxe.io.Bytes":
				CoreAst.bytesType();
			case "haxe.io.BytesBuffer":
				TTyNamed("haxe.io.BytesBuffer", "BytesBuffer", []);
			case "Int64", "std.Int64", "haxe.Int64":
				CoreAst.int64Type();
			case "UInt64", "std.UInt64", "haxe.UInt64":
				CoreAst.uint64Type();
			case "std.SortedMap", "runtime.SortedMapTable", "SortedMapTable" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTable", [lowerType(params[0]), lowerType(params[1])]);
			case "std.SortedMapBuilder", "runtime.SortedMapTableBuilder", "SortedMapTableBuilder" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTableBuilder", [lowerType(params[0]), lowerType(params[1])]);
			case "std.SortedSet", "runtime.SortedSetTable", "SortedSetTable" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTable", [lowerType(params[0])]);
			case "std.SortedSetBuilder", "runtime.SortedSetTableBuilder", "SortedSetTableBuilder" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTableBuilder", [lowerType(params[0])]);
			case _:
				TTyNamed(fullName, resolveLocalName(fullName), lowerTypeList(params));
		};
	}

	function lowerInterface(fullName:String, params:Array<IrType>):TType<SwiftTyExt> {
		var localName = resolveLocalName(fullName);
		if (params.length == 0) {
			return TTyExt(STExistential(localName));
		}
		return TTyNamed(fullName, localName, lowerTypeList(params));
	}

	function lowerEnum(fullName:String, params:Array<IrType>):TType<SwiftTyExt> {
		if (isStdResultEnum(fullName) && params.length == 2) {
			if (activeBeepFloatRoleMode) {
				return TTyNamed(fullName, "BeepResult", [lowerType(params[0]), lowerType(params[1])]);
			}
			return CoreAst.resultType(lowerType(params[0]), lowerType(params[1]));
		}
		if (fullName == "std.UStringFault" || fullName == "UStringFault") {
			return TTyNamed("std.UStringFault", "UStringFault", []);
		}
		if (fullName == "std.FsError" || fullName == "std.Fs.FsError" || fullName == "FsError") {
			return TTyNamed("std.FsError", "FsError", []);
		}
		return TTyNamed(fullName, resolveLocalName(fullName), lowerTypeList(params));
	}

	function lowerAbstract(fullName:String, params:Array<IrType>, underlying:IrType):TType<SwiftTyExt> {
		if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
			return wrapNullableType(lowerType(params[0]));
		}
		if (isMapName(fullName) && params.length == 2) {
			return TTyNamed(fullName, "Dictionary", [lowerType(params[0]), lowerType(params[1])]);
		}
		if ((fullName == "swift.Buffer" || fullName == "Buffer") && params.length == 1) {
			return TTyNamed(fullName, "UnsafeMutablePointer", [lowerType(params[0])]);
		}
		if ((fullName == "swift.ConstBuffer" || fullName == "ConstBuffer") && params.length == 1) {
			return TTyNamed(fullName, "UnsafePointer", [lowerType(params[0])]);
		}
		if (view != null) {
			var absDecl = view.getAbstract(fullName);
			if (absDecl != null) {
				var mi = 0;
				while (mi < absDecl.meta.length) {
					var m = absDecl.meta[mi];
					if (m.name == ":swiftNativeType" && m.params.length == 1 && m.params[0].length > 0) {
						return TTyNamed(fullName, m.params[0], lowerTypeList(params));
					}
					mi = mi + 1;
				}
				if (isValueTypeAbstract(absDecl)) {
					return TTyNamed(fullName, resolveLocalName(fullName), lowerTypeList(params));
				}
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
				CoreAst.floatType(useF32 ? 32 : 64, FRValue);
			case "Float32", "std.Float32":
				CoreAst.floatType(32, FRValue);
			case "Bool", "StdTypes.Bool":
				CoreAst.boolType();
			case "Void", "StdTypes.Void":
				CoreAst.voidType();
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0]), true);
			case _:
				lowerType(underlying);
		};
	}

	function lowerTypedef(fullName:String, params:Array<IrType>, target:IrType):TType<SwiftTyExt> {
		if (fullName == "haxe.io.Bytes") {
			return CoreAst.bytesType();
		}
		if (isMapName(fullName) && params.length == 2) {
			return TTyNamed(fullName, "Dictionary", [lowerType(params[0]), lowerType(params[1])]);
		}
		if ((fullName == "swift.Buffer" || fullName == "Buffer") && params.length == 1) {
			return TTyNamed(fullName, "UnsafeMutablePointer", [lowerType(params[0])]);
		}
		if ((fullName == "swift.ConstBuffer" || fullName == "ConstBuffer") && params.length == 1) {
			return TTyNamed(fullName, "UnsafePointer", [lowerType(params[0])]);
		}
		if (fullName == "std.FsError" || fullName == "std.Fs.FsError" || fullName == "__extern__.FsError" || fullName == "FsError") {
			return TTyNamed("std.FsError", "FsError", []);
		}
		var modName = moduleOf(fullName);
		if (SymbolOwnershipTable.isResidentModule(modName) && params.length > 0) {
			return lowerType(target);
		}
		return TTyNamed(fullName, resolveLocalName(fullName), lowerTypeList(params));
	}

	function lowerAnon(fields:Array<IrAnonField>):TType<SwiftTyExt> {
		var elems:Array<TType<SwiftTyExt>> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var fTy = lowerType(f.ty);
			if (f.isOptional) {
				fTy = wrapNullableType(fTy);
			}
			elems.push(fTy);
			i = i + 1;
		}
		return TTyTuple(elems);
	}

	function lowerFn(args:Array<IrFnArg>, ret:IrType):TType<SwiftTyExt> {
		var fnParams:Array<TFnParamType<SwiftTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			var isInoutArg = (a.isInout == true)
				|| (a.ownership == bir.IrTypes.OwnershipKind.OKInout);
			var paramTy = lowerType(a.ty);
			if (isInoutArg) {
				paramTy = TTyExt(STInOut(paramTy));
			}
			fnParams.push({
				name: a.name != "" ? a.name : null,
				ty: paramTy,
				isOptional: a.isOptional
			});
			i = i + 1;
		}
		return TTyFn(fnParams, lowerReturnType(ret));
	}

	function lowerTypeList(params:Array<IrType>):Array<TType<SwiftTyExt>> {
		var out:Array<TType<SwiftTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			out.push(lowerType(params[i]));
			i = i + 1;
		}
		return out;
	}

	function lowerIntWidth(width:Int, isSigned:Bool):TType<SwiftTyExt> {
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

	function resolveLocalName(fullName:String):String {
		var shortName = shortNameOf(fullName);
		var resolved = shortName;
		if (ownership != null) {
			resolved = switch (ownership.shouldEmitExtern(fullName, shortName, TTSwift)) {
				case EEDEmit(symbolName): symbolName;
				case EEDSkipOwned(_): shortName;
				case EEDEmitQualified(qualifiedName, _): qualifiedName;
			};
		}
		if (activeTestImportModule.length > 0 && activeLibraryModuleCheck != null && resolved.indexOf(".") < 0 && !StringTools.startsWith(resolved, "AnonStruct_")) {
			var modName = moduleOf(fullName);
			if (modName.length > 0 && activeLibraryModuleCheck(modName)) {
				return activeTestImportModule + "." + resolved;
			}
		}
		return resolved;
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

	static function isMapName(fullName:String):Bool {
		return fullName == "Map" || fullName == "std.Map" || fullName == "std.HashMap" || fullName.indexOf(".ds.Map") >= 0;
	}

	static function wrapNullableType(inner:TType<SwiftTyExt>):TType<SwiftTyExt> {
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

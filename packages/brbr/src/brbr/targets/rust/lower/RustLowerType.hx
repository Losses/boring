package brbr.targets.rust.lower;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrQueries;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import brbr.ir.IrView;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef LowerBoolCacheEntry = {
	key:String,
	value:Bool
}

private typedef LowerTypeParamBinding = {
	name:String,
	ty:IrType
}

/**
 * Lowers `bir.IrTypes.IrType` directly into typed `TType<RustTyExt>` nodes
 * without emitting target source strings.
 */
class RustLowerType {
	public var activeBeepFloatRoleMode:Bool = false;

	final view:Null<IrView>;
	final ownership:Null<SymbolOwnershipTable>;
	final useF32:Bool;
	final plainClassHandles:Array<String>;
	final directEnumCycleCache:Array<LowerBoolCacheEntry>;
	final directEnumReachCache:Array<LowerBoolCacheEntry>;

	public function new(?view:IrView, ?ownership:SymbolOwnershipTable, useF32:Bool = false) {
		this.view = view;
		this.ownership = ownership;
		this.useF32 = useF32;
		this.plainClassHandles = [];
		this.directEnumCycleCache = [];
		this.directEnumReachCache = [];
	}

	public function registerPlainClassHandle(fullName:String):Void {
		if (plainClassHandles.indexOf(fullName) < 0) {
			plainClassHandles.push(fullName);
		}
	}

	public function isPlainClassHandle(fullName:String):Bool {
		return plainClassHandles.indexOf(fullName) >= 0;
	}

	public function lowerType(t:Null<IrType>, isParam:Bool = false):TType<RustTyExt> {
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
				var bits = (useF32 || (activeBeepFloatRoleMode && role == FRValue)) ? 32 : 64;
				CoreAst.floatType(bits, role);
			case TString:
				CoreAst.stringType();
			case TNull(inner):
				CoreAst.nullableType(lowerType(inner, false));
			case TAbstract(fullName, params, underlying):
				lowerAbstract(fullName, params, underlying, isParam);
			case TClass(fullName, params):
				lowerNamedClass(fullName, params, isParam);
			case TInterface(fullName, params):
				var argTys = lowerTypeList(params, false);
				var dynTy:TType<RustTyExt> = TTyNamed(fullName, "dyn " + shortNameOf(fullName), argTys);
				TTyExt(RTRcRefCell(dynTy));
			case TTypedef(_, fullName, params, target):
				lowerTypedef(fullName, params, target, isParam);
			case TEnum(fullName, params):
				if (isStdResultEnum(fullName) && params.length == 2) {
					CoreAst.resultType(lowerType(params[0], false), lowerType(params[1], false));
				} else {
					TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params, false));
				}
			case TFn(args, ret):
				var argTyStrs:Array<String> = [];
				for (a in args) {
					var aTy = lowerType(a.ty, false);
					var isInoutArg = (a.isInout == true)
						|| (a.ownership == bir.IrTypes.OwnershipKind.OKInout);
					if (isInoutArg) {
						var alreadyMutRef = switch (aTy) {
							case TTyExt(RTRef(true, _, _)): true;
							case _: false;
						};
						if (!alreadyMutRef) {
							aTy = TTyExt(RTRef(true, null, aTy));
						}
					}
					var aStr = switch (aTy) {
						case TTyScalar(TSVoid | TSUnit): "()";
						case _: brbr.targets.rust.ast.RustPrinterType.printType(aTy);
					};
					argTyStrs.push(aStr);
				}
				var retStr = brbr.targets.rust.ast.RustPrinterType.printType(lowerReturnType(ret));
				var dynFn = "dyn FnMut(" + argTyStrs.join(", ") + ") -> " + retStr;
				TTyExt(RTRcRefCell(TTyNamed("FnMut", dynFn, [])));
			case TAnon(typeId, _):
				TTyNamed("anon#" + Std.string(typeId), "Anon" + Std.string(typeId), []);
			case TParam(info):
				TTyParam(info.name);
			case TTypeRef(target):
				lowerType(target, isParam);
			case TError:
				CoreAst.unitType();
		};
	}

	public function lowerReturnType(t:Null<IrType>):TType<RustTyExt> {
		if (t == null) {
			return CoreAst.unitType();
		}
		return lowerType(t, false);
	}

	public function lowerFallibleReturnType(t:Null<IrType>, errTy:TType<RustTyExt>):TType<RustTyExt> {
		return CoreAst.resultType(lowerReturnType(t), errTy);
	}

	public function lowerTypeParams(params:Array<IrTypeParamInfo>):Array<TTypeParam<RustTyExt>> {
		var out:Array<TTypeParam<RustTyExt>> = [];
		for (p in params) {
			var bounds:Array<TType<RustTyExt>> = [];
			for (c in p.constraints) {
				bounds.push(lowerType(c, false));
			}
			out.push({
				name: p.name,
				bounds: bounds
			});
		}
		return out;
	}

	public function lowerRecursiveEnumField(t:IrType, root:IrEnumDecl):TType<RustTyExt> {
		return switch (t) {
			case TNull(inner):
				CoreAst.nullableType(lowerRecursiveEnumField(inner, root));
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				CoreAst.nullableType(lowerRecursiveEnumField(params[0], root));
			case _:
				var followed = view != null ? IrQueries.follow(t, view.symtab) : t;
				switch (followed) {
					case TEnum(fullName, _) if (fullName == root.fullName):
						wrapRc(lowerType(t, false));
					case TEnum(_, _) if (needsRcBox(t, root)):
						wrapRc(lowerType(t, false));
					case TClass(fullName, params) if (fullName == "Array" && params.length == 1):
						CoreAst.arrayType(lowerType(params[0], false), false);
					case TClass(_, _) if (needsRcBox(t, root)):
						wrapRc(lowerType(t, false));
					case TTypedef(_, _, _, _) if (needsRcBox(t, root)):
						wrapRc(lowerType(t, false));
					case TAnon(_, _) if (needsRcBox(t, root)):
						wrapRc(lowerType(t, false));
					case _:
						lowerType(t, false);
				}
		};
	}

	public function lowerRecursiveClassField(t:IrType, root:IrClassDecl):TType<RustTyExt> {
		return switch (t) {
			case TNull(inner):
				CoreAst.nullableType(lowerRecursiveClassField(inner, root));
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				CoreAst.nullableType(lowerRecursiveClassField(params[0], root));
			case _:
				var followed = view != null ? IrQueries.follow(t, view.symtab) : t;
				switch (followed) {
					case TClass(fullName, _) if (fullName == root.fullName):
						if (isPlainClassHandle(root.fullName)) {
							lowerType(t, false);
						} else {
							TTyExt(RTBox(lowerType(t, false)));
						}
					case _:
						lowerType(t, false);
				}
		};
	}

	public function needsRcBox(t:IrType, root:IrEnumDecl):Bool {
		return typeReachesEnumDirectly(root, t, [], 0);
	}

	public function hasDirectEnumCycle(root:IrEnumDecl):Bool {
		var cached = getBoolCache(directEnumCycleCache, root.fullName);
		if (cached != null) {
			return cached;
		}
		var found = false;
		var visiting:Array<String> = [];
		for (ctor in root.ctors) {
			for (arg in ctor.args) {
				if (typeReachesEnumDirectly(root, arg.ty, visiting, 0)) {
					found = true;
					break;
				}
			}
			if (found) {
				break;
			}
		}
		setBoolCache(directEnumCycleCache, root.fullName, found);
		return found;
	}

	public function typeReachesEnumDirectly(root:IrEnumDecl, t:IrType, visiting:Array<String>, depth:Int = 0):Bool {
		return typeReachesEnumDirectlyEnv(root, t, visiting, depth, []);
	}

	public static function isCopyType(t:TType<RustTyExt>):Bool {
		return switch (t) {
			case TTyScalar(scalar):
				switch (scalar) {
					case TSVoid | TSUnit | TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar | TSNever:
						true;
					case TSString | TSBytes:
						false;
				};
			case TTyFloat(_, _):
				true;
			case TTyNullable(inner):
				isCopyType(inner);
			case TTyTuple(elems):
				var allCopy = true;
				for (e in elems) {
					if (!isCopyType(e)) {
						allCopy = false;
						break;
					}
				}
				allCopy;
			case TTyFn(_, _):
				true;
			case TTyExt(ext):
				switch (ext) {
					case RTRef(isMut, _, _): !isMut;
					case RTSlice(isMut, _): !isMut;
					case RTBox(_) | RTRcRefCell(_) | RTArcMutex(_) | RTNamedWithLifetime(_, _, _): false;
				};
			case TTyNamed(_, _, _) | TTyParam(_) | TTyArray(_, _) | TTyResult(_, _):
				false;
		};
	}

	public static function isStdResultEnum(fullName:String):Bool {
		return fullName == "std.Result" || fullName == "Result";
	}

	public static function shortNameOf(fullName:String):String {
		var idx = fullName.lastIndexOf(".");
		return idx >= 0 ? fullName.substr(idx + 1) : fullName;
	}

	function lowerAbstract(fullName:String, params:Array<IrType>, underlying:IrType, isParam:Bool):TType<RustTyExt> {
		return switch (fullName) {
			case "Int", "StdTypes.Int":
				CoreAst.int32Type();
			case "Float", "StdTypes.Float":
				CoreAst.floatType(useF32 ? 32 : 64, FRValue);
			case "Float32", "std.Float32":
				CoreAst.floatType(32, FRValue);
			case "Bool", "StdTypes.Bool":
				CoreAst.boolType();
			case "Void", "StdTypes.Void":
				CoreAst.unitType();
			case "Null", "StdTypes.Null" if (params.length == 1):
				CoreAst.nullableType(lowerType(params[0], false));
			case "std.IntRange", "IntRange":
				lowerType(underlying, isParam);
			case "haxe.Int64", "Int64":
				CoreAst.int64Type();
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				var elemTy = lowerType(params[0], false);
				isParam ? TTyExt(RTSlice(false, elemTy)) : CoreAst.arrayType(elemTy, true);
			case "std.ReadOnlySlice", "ReadOnlySlice" if (params.length == 1):
				var elemTy = lowerType(params[0], false);
				isParam ? TTyExt(RTSlice(false, elemTy)) : CoreAst.arrayType(elemTy, true);
			case "std.Bytes", "Bytes", "haxe.io.Bytes":
				isParam ? TTyExt(RTSlice(false, CoreAst.uint8Type())) : CoreAst.bytesType();
			case "std.BytesView", "BytesView":
				isParam ? TTyExt(RTSlice(false, CoreAst.uint8Type())) : TTyNamed("std.sync.Arc", "std::sync::Arc", [TTyNamed("[u8]", "[u8]", [])]);
			case "std.Sendable", "Sendable" if (params.length == 1):
				TTyNamed("std.sync.Arc", "std::sync::Arc", [lowerType(params[0], false)]);
			case "haxe.ds.Map", "Map" if (params.length == 2):
				TTyNamed("std.collections.HashMap", "HashMap", [lowerType(params[0], false), lowerType(params[1], false)]);
			case _:
				var isKnownOwned = ownership != null && ownership.lookup(fullName) != null;
				if (isKnownOwned && fullName != "std.UInt8" && fullName != "std.UInt16" && fullName != "std.UInt32" && fullName != "std.UInt64") {
					TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params, false));
				} else {
					lowerType(underlying, isParam);
				}
		};
	}

	function lowerTypedef(fullName:String, params:Array<IrType>, target:IrType, isParam:Bool):TType<RustTyExt> {
		if (fullName == "haxe.io.Bytes") {
			return isParam ? TTyExt(RTSlice(false, CoreAst.uint8Type())) : CoreAst.bytesType();
		}
		if (fullName == "Map" && params.length == 2) {
			return TTyNamed("std.collections.HashMap", "HashMap", [lowerType(params[0], false), lowerType(params[1], false)]);
		}
		if (params.length == 0) {
			return TTyNamed(fullName, shortNameOf(fullName), []);
		}
		return TTyNamed(fullName, shortNameOf(fullName), lowerTypeList(params, false));
	}

	function lowerNamedClass(fullName:String, params:Array<IrType>, isParam:Bool):TType<RustTyExt> {
		return switch (fullName) {
			case "String", "haxe.Exception", "Exception":
				CoreAst.stringType();
			case "std.StringBuf", "StringBuf":
				TTyNamed("crate.boring_rt.BoringStringBuf", "crate::boring_rt::BoringStringBuf", []);
			case "Array" if (params.length == 1):
				CoreAst.arrayType(lowerType(params[0], false), false);
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				var elemTy = lowerType(params[0], false);
				isParam ? TTyExt(RTSlice(false, elemTy)) : CoreAst.arrayType(elemTy, true);
			case "haxe.Int64", "Int64":
				CoreAst.int64Type();
			case "haxe.io.Bytes", "std.Bytes", "Bytes":
				isParam ? TTyExt(RTSlice(false, CoreAst.uint8Type())) : CoreAst.bytesType();
			case "std.BytesView", "BytesView":
				isParam ? TTyExt(RTSlice(false, CoreAst.uint8Type())) : TTyNamed("std.sync.Arc", "std::sync::Arc", [TTyNamed("[u8]", "[u8]", [])]);
			case "std.ReadOnlySlice", "ReadOnlySlice" if (params.length == 1):
				var elemTy = lowerType(params[0], false);
				isParam ? TTyExt(RTSlice(false, elemTy)) : CoreAst.arrayType(elemTy, true);
			case "haxe.io.BytesBuffer":
				TTyNamed("Vec", "Vec", [TTyNamed("u8", "u8", [])]);
			case "haxe.ds.StringMap" if (params.length == 1):
				TTyNamed("crate.boring_rt.BoringOrderedMap", "crate::boring_rt::BoringOrderedMap", [CoreAst.stringType(), lowerType(params[0], false)]);
			case "haxe.ds.IntMap" if (params.length == 1):
				TTyNamed("crate.boring_rt.BoringOrderedMap", "crate::boring_rt::BoringOrderedMap", [CoreAst.int32Type(), lowerType(params[0], false)]);
			case "haxe.ds.Map", "Map", "std.Map", "haxe.ds.HashMap" if (params.length == 2):
				TTyNamed("crate.boring_rt.BoringOrderedMap", "crate::boring_rt::BoringOrderedMap", [lowerType(params[0], false), lowerType(params[1], false)]);
			case "std.HashMap" if (params.length == 2):
				TTyNamed("std.collections.HashMap", "std::collections::HashMap", [lowerType(params[0], false), lowerType(params[1], false)]);
			case "std.SortedMap", "runtime.SortedMapTable" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTable", [lowerType(params[0], false), lowerType(params[1], false)]);
			case "std.SortedMapBuilder", "runtime.SortedMapTableBuilder" if (params.length == 2):
				TTyNamed(fullName, "SortedMapTableBuilder", [lowerType(params[0], false), lowerType(params[1], false)]);
			case "std.SortedSet", "runtime.SortedSetTable" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTable", [lowerType(params[0], false)]);
			case "std.SortedSetBuilder", "runtime.SortedSetTableBuilder" if (params.length == 1):
				TTyNamed(fullName, "SortedSetTableBuilder", [lowerType(params[0], false)]);
			case _:
				var argTys = lowerTypeList(params, false);
				if (view != null) {
					var cls = view.getClass(fullName);
					if (cls != null && (cls.metaFlags & bir.IrTypes.DeclMetaFlags.INTERFACE) != 0) {
						var dynTy:TType<RustTyExt> = TTyNamed(fullName, "dyn " + shortNameOf(fullName), argTys);
						return TTyExt(RTRcRefCell(dynTy));
					}
				}
				var named:TType<RustTyExt> = TTyNamed(fullName, shortNameOf(fullName), argTys);
				if (isPlainClassHandle(fullName)) {
					TTyExt(RTRcRefCell(named));
				} else {
					named;
				}
		};
	}

	function lowerTypeList(params:Array<IrType>, isParam:Bool):Array<TType<RustTyExt>> {
		var out:Array<TType<RustTyExt>> = [];
		for (p in params) {
			out.push(lowerType(p, isParam));
		}
		return out;
	}

	function lowerIntWidth(width:Int, isSigned:Bool):TType<RustTyExt> {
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

	static function wrapRc(inner:TType<RustTyExt>):TType<RustTyExt> {
		return TTyNamed("std.rc.Rc", "std::rc::Rc", [inner]);
	}

	function typeReachesEnumDirectlyEnv(
		root:IrEnumDecl,
		t:IrType,
		visiting:Array<String>,
		depth:Int,
		env:Array<LowerTypeParamBinding>
	):Bool {
		if (depth > 16) {
			return false;
		}
		var topCacheKey:Null<String> = null;
		if (depth == 0 && env.length == 0) {
			switch (t) {
				case TTypedef(_, fullName, params, _):
					topCacheKey = root.fullName + "|T:" + fullName + (params.length > 0 ? "<" + typeKeyList(params) + ">" : "");
				case TEnum(fullName, params):
					topCacheKey = root.fullName + "|E:" + fullName + (params.length > 0 ? "<" + typeKeyList(params) + ">" : "");
				case TClass(fullName, params):
					topCacheKey = root.fullName + "|C:" + fullName + (params.length > 0 ? "<" + typeKeyList(params) + ">" : "");
				case _:
			}
			if (topCacheKey != null) {
				var cached = getBoolCache(directEnumReachCache, topCacheKey);
				if (cached != null) {
					return cached;
				}
			}
		}
		var result = typeReachesEnumDirectlyImpl(root, t, visiting, depth, env);
		if (topCacheKey != null) {
			setBoolCache(directEnumReachCache, topCacheKey, result);
		}
		return result;
	}

	function typeReachesEnumDirectlyImpl(
		root:IrEnumDecl,
		t:IrType,
		visiting:Array<String>,
		depth:Int,
		env:Array<LowerTypeParamBinding>
	):Bool {
		if (depth > 16) {
			return true;
		}
		var cur = substituteTypeParams(t, env);
		return switch (cur) {
			case TNull(inner):
				typeReachesEnumDirectlyEnv(root, inner, visiting, depth + 1, env);
			case TEnum(fullName, params):
				if (fullName == root.fullName) {
					return true;
				}
				var key = "E:" + fullName + (params.length > 0 ? "<" + typeKeyList(params) + ">" : "");
				if (visiting.indexOf(key) >= 0) {
					return false;
				}
				visiting.push(key);
				var reached = false;
				if (view != null) {
					var en = view.getEnum(fullName);
					if (en != null) {
						var nextEnv = buildTypeParamEnv(en.typeParams, params, env);
						for (ctor in en.ctors) {
							for (arg in ctor.args) {
								if (typeReachesEnumDirectlyEnv(root, arg.ty, visiting, depth + 1, nextEnv)) {
									reached = true;
									break;
								}
							}
							if (reached) {
								break;
							}
						}
					}
				}
				visiting.pop();
				reached;
			case TTypedef(_, fullName, params, target):
				var key = "T:" + fullName + (params.length > 0 ? "<" + typeKeyList(params) + ">" : "");
				if (visiting.indexOf(key) >= 0) {
					return false;
				}
				visiting.push(key);
				var nextEnv = env;
				if (view != null) {
					var td = view.getTypedef(fullName);
					if (td != null && td.typeParams.length > 0 && params.length == td.typeParams.length) {
						nextEnv = buildTypeParamEnv(td.typeParams, params, env);
					}
				}
				var reached = typeReachesEnumDirectlyEnv(root, target, visiting, depth + 1, nextEnv);
				visiting.pop();
				reached;
			case TClass(fullName, params):
				if (fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") {
					return false;
				}
				var key = "C:" + fullName + (params.length > 0 ? "<" + typeKeyList(params) + ">" : "");
				if (visiting.indexOf(key) >= 0) {
					return false;
				}
				visiting.push(key);
				var reached = false;
				if (view != null && !isPlainClassHandle(fullName)) {
					var cls = view.getClass(fullName);
					if (cls != null) {
						var nextEnv = buildTypeParamEnv(cls.typeParams, params, env);
						for (f in cls.fields) {
							switch (f.kind) {
								case IFKVar(_, _):
									if (typeReachesEnumDirectlyEnv(root, f.ty, visiting, depth + 1, nextEnv)) {
										reached = true;
										break;
									}
								case IFKMethod(_):
							}
						}
					}
				}
				visiting.pop();
				reached;
			case TAnon(_, fields):
				var reached = false;
				for (f in fields) {
					if (typeReachesEnumDirectlyEnv(root, f.ty, visiting, depth + 1, env)) {
						reached = true;
						break;
					}
				}
				reached;
			case TAbstract(fullName, params, underlying):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					typeReachesEnumDirectlyEnv(root, params[0], visiting, depth + 1, env);
				} else {
					typeReachesEnumDirectlyEnv(root, underlying, visiting, depth + 1, env);
				}
			case TTypeRef(target):
				typeReachesEnumDirectlyEnv(root, target, visiting, depth + 1, env);
			case _:
				false;
		};
	}

	function typeKey(t:IrType):String {
		return switch (t) {
			case TNull(inner): "N(" + typeKey(inner) + ")";
			case TAbstract(fullName, params, _):
				params.length > 0 ? "A:" + fullName + "<" + typeKeyList(params) + ">" : "A:" + fullName;
			case TEnum(fullName, params):
				params.length > 0 ? "E:" + fullName + "<" + typeKeyList(params) + ">" : "E:" + fullName;
			case TClass(fullName, params):
				params.length > 0 ? "C:" + fullName + "<" + typeKeyList(params) + ">" : "C:" + fullName;
			case TTypedef(_, fullName, params, _):
				params.length > 0 ? "T:" + fullName + "<" + typeKeyList(params) + ">" : "T:" + fullName;
			case TParam(info): "P:" + info.name;
			case TInt(bits): "I:" + Std.string(bits);
			case TFloat(_): "F";
			case TBool: "B";
			case TString: "S";
			case TVoid: "V";
			case TAnon(id, _): "An:" + Std.string(id);
			case TInterface(fullName, params):
				params.length > 0 ? "If:" + fullName + "<" + typeKeyList(params) + ">" : "If:" + fullName;
			case TFn(_, _): "Fn";
			case TTypeRef(target): "TR:" + typeKey(target);
			case TError: "Err";
		};
	}

	function typeKeyList(params:Array<IrType>):String {
		var parts:Array<String> = [];
		for (p in params) {
			parts.push(typeKey(p));
		}
		return parts.join(",");
	}

	function substituteTypeParams(t:IrType, env:Array<LowerTypeParamBinding>):IrType {
		if (env.length == 0) {
			return t;
		}
		return switch (t) {
			case TParam(info):
				var i = env.length - 1;
				while (i >= 0) {
					if (env[i].name == info.name) {
						return env[i].ty;
					}
					i--;
				}
				t;
			case TNull(inner):
				TNull(substituteTypeParams(inner, env));
			case TAbstract(fullName, params, underlying):
				TAbstract(fullName, substituteTypeParamList(params, env), underlying);
			case TEnum(fullName, params):
				TEnum(fullName, substituteTypeParamList(params, env));
			case TClass(fullName, params):
				TClass(fullName, substituteTypeParamList(params, env));
			case TTypedef(id, fullName, params, target):
				TTypedef(id, fullName, substituteTypeParamList(params, env), target);
			case TAnon(id, fields):
				var subFields:Array<IrAnonField> = [];
				for (f in fields) {
					subFields.push({name: f.name, ty: substituteTypeParams(f.ty, env), isOptional: f.isOptional, isFinal: f.isFinal});
				}
				TAnon(id, subFields);
			case _:
				t;
		};
	}

	function substituteTypeParamList(params:Array<IrType>, env:Array<LowerTypeParamBinding>):Array<IrType> {
		var out:Array<IrType> = [];
		for (p in params) {
			out.push(substituteTypeParams(p, env));
		}
		return out;
	}

	function buildTypeParamEnv(
		typeParams:Array<IrTypeParamInfo>,
		args:Array<IrType>,
		outerEnv:Array<LowerTypeParamBinding>
	):Array<LowerTypeParamBinding> {
		var next:Array<LowerTypeParamBinding> = [];
		var i = 0;
		while (i < typeParams.length && i < args.length) {
			next.push({name: typeParams[i].name, ty: substituteTypeParams(args[i], outerEnv)});
			i++;
		}
		return next;
	}

	static function getBoolCache(cache:Array<LowerBoolCacheEntry>, key:String):Null<Bool> {
		for (e in cache) {
			if (e.key == key) {
				return e.value;
			}
		}
		return null;
	}

	static function setBoolCache(cache:Array<LowerBoolCacheEntry>, key:String, value:Bool):Void {
		for (e in cache) {
			if (e.key == key) {
				e.value = value;
				return;
			}
		}
		cache.push({key: key, value: value});
	}
}

package brbr.targets.swift;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.FloatPrecision;
import brbr.policy.PolicyQueries;
import brbr.policy.PolicyQueries.KeyDomain;

/**
 * Type mapping from the translatable Boring IR subset to Swift.
 *
 * Every module renders `String` as `[UInt16]` (the runtime unit-array ABI)
 * so UTF-16 indexing is O(1) and string building amortizes to array append.
 * `Int` is `Int32`, `Float` is `Double` (or `Float` under `float-precision=f32`),
 * `Array<T>` is `BoringArray<T>`, `ReadOnlyArray<T>` is `ReadOnlyArray<T>`,
 * `haxe.io.Bytes` is `[UInt8]`, and `haxe.Exception` is `BoringException`.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftType.hx`.
 */
class SwiftType {
	public final imports:SwiftImports;
	public final view:IrView;
	public final ctx:CompileContext;
	public final resident:Bool;

	final packageDeps:Null<PackageDependencies>;
	final isTestModuleFn:Null<String->Bool>;

	public function new(
		imports:SwiftImports,
		view:IrView,
		ctx:CompileContext,
		?packageDeps:PackageDependencies,
		?isTestModuleFn:String->Bool
	) {
		this.imports = imports;
		this.view = view;
		this.ctx = ctx;
		this.resident = true;
		this.packageDeps = packageDeps;
		this.isTestModuleFn = isTestModuleFn;
	}

	/**
	 * A zero-argument `Void` callback is the thunk shape the test harness
	 * passes around; Haxe function types carry no throw bit, so the
	 * emitted type always admits a throwing closure body.
	 */
	public static function isThrowingThunk(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TFn(args, ret): stdResultParams(ret, symtab) != null || isThrowingThunkType(args.length, ret, symtab);
			case _: false;
		};
	}

	/** Whether accessing `fieldName` on `targetTy` yields a function-typed field lowered as `() throws -> Void`. */
	public static function isThrowingThunkField(targetTy:Null<IrType>, fieldName:String, symtab:IrSymtab):Bool {
		if (targetTy == null) {
			return false;
		}
		var followed = IrQueries.follow(IrQueries.unwrapNull(targetTy, symtab), symtab);
		return switch (followed) {
			case TClass(fullName, _):
				var cls = symtab.findClass(fullName);
				if (cls == null) {
					false;
				} else {
					var found = false;
					var i = 0;
					while (i < cls.fields.length) {
						var f = cls.fields[i];
						if (!f.isStatic && f.name == fieldName) {
							switch (f.kind) {
								case IFKVar(_, _):
									found = isThrowingThunk(f.ty, symtab);
								case _:
							}
							break;
						}
						i = i + 1;
					}
					found;
				}
			case TAnon(_, fields):
				var found = false;
				var i = 0;
				while (i < fields.length) {
					if (fields[i].name == fieldName) {
						found = isThrowingThunk(fields[i].ty, symtab);
						break;
					}
					i = i + 1;
				}
				found;
			case _:
				false;
		};
	}

	static function isThrowingThunkType(argCount:Int, ret:IrType, symtab:IrSymtab):Bool {
		return argCount == 0 && isVoidType(ret, symtab);
	}

	static function isVoidType(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TVoid: true;
			case TAbstract(fullName, _, _): fullName == "Void" || fullName == "StdTypes.Void";
			case _: false;
		};
	}

	public function of(t:Null<IrType>):String {
		if (t == null) {
			return "Void";
		}
		return switch (t) {
			case TVoid:
				"Void";
			case TBool:
				"Bool";
			case TInt(_):
				"Int32";
			case TFloat(_):
				FloatPrecision.isF32(ctx) ? "Float" : "Double";
			case TString:
				"[UInt16]";
			case TNull(inner):
				nullOptional(inner, of);
			case TAbstract(fullName, params, underlying):
				var absDecl = view.getAbstract(fullName);
				if (absDecl != null) {
					var native = SwiftInterop.nativeTypeName(absDecl, ctx);
					if (native != null) {
						return native;
					}
					if (isValueTypeAbstract(absDecl)) {
						return absDecl.name;
					}
				}
				switch (fullName) {
					case "Int", "StdTypes.Int":
						"Int32";
					case "Float", "StdTypes.Float":
						FloatPrecision.isF32(ctx) ? "Float" : "Double";
					case "Bool", "StdTypes.Bool":
						"Bool";
					case "Void", "StdTypes.Void":
						"Void";
					case "Null", "StdTypes.Null" if (params.length == 1):
						nullOptional(params[0], of);
					case "haxe.ds.Map", "Map" if (params.length == 2):
						"[" + of(params[0]) + ": " + of(params[1]) + "]";
					case "std.ReadOnlyArray" if (params.length == 1):
						imports.runtime("ReadOnlyArray");
						"ReadOnlyArray<" + of(params[0]) + ">";
					case "haxe.Int64":
						"Int64";
					case _:
						of(underlying);
				}
			case TClass(fullName, params):
				lowerNamedClass(fullName, params);
			case TInterface(fullName, params):
				lowerNamedClass(fullName, params);
			case TTypedef(_, fullName, params, target):
				if (fullName == "haxe.io.Bytes") {
					"[UInt8]";
				} else if (fullName == "Map" && params.length == 2) {
					"[" + of(params[0]) + ": " + of(params[1]) + "]";
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					if (SwiftImports.isResidentModule(modName) && params.length > 0) {
						var def = view.getTypedef(fullName);
						if (def != null) {
							ofSubstituted(def.target, def.typeParams, params);
						} else {
							fail(t);
						}
					} else if (params.length == 0) {
						imports.type(modName, shortName);
						libraryTypeName(modName, shortName, fullName);
					} else {
						fail(t);
					}
				}
			case TEnum(fullName, params):
				if (isStdResultEnum(fullName) && params.length == 2) {
					imports.runtime("BoringResult");
					"BoringResult<" + of(params[0]) + ", " + of(params[1]) + ">";
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					imports.type(modName, shortName);
					var enDecl = view.getEnum(fullName);
					var isExtern = enDecl != null && IrTypeUtil.hasFlag(enDecl.metaFlags, DeclMetaFlags.EXTERN);
					var base = isExtern ? shortName : libraryTypeName(modName, shortName, fullName);
					if (params.length > 0) {
						var argParts:Array<String> = [];
						var pi = 0;
						while (pi < params.length) {
							argParts.push(of(params[pi]));
							pi = pi + 1;
						}
						base + "<" + argParts.join(", ") + ">";
					} else {
						base;
					}
				}
			case TFn(args, ret):
				var res = stdResultParams(ret, view.symtab);
				var argParts:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					argParts.push(of(args[i].ty));
					i = i + 1;
				}
				if (res != null) {
					"(" + argParts.join(", ") + ") throws -> " + of(res.ok);
				} else {
					var throwsSuffix = isThrowingThunkType(args.length, ret, view.symtab) ? " throws" : "";
					"(" + argParts.join(", ") + ")" + throwsSuffix + " -> " + of(ret);
				}
			case TParam(info):
				info.name;
			case TTypeRef(target):
				of(target);
			case TAnon(_, _):
				ctx.error("anonymous structure types must be named typedefs before translation");
				"";
			case TError:
				"Any";
		};
	}

	function lowerNamedClass(fullName:String, params:Array<IrType>):String {
		var clsDecl = view.getClass(fullName);
		if (clsDecl != null) {
			var nativeClass = SwiftInterop.nativeTypeOfClass(clsDecl, ctx);
			if (nativeClass != null) {
				return SwiftInterop.applyNativeType(nativeClass, params, of);
			}
		}
		return switch (fullName) {
			case "swift.RawPointer":
				"UnsafeRawPointer";
			case "haxe.Exception":
				imports.runtime("BoringException");
				"BoringException";
			case "String":
				"[UInt16]";
			case "std.StringBuf", "StringBuf":
				"[UInt16]";
			case "Array" if (params.length == 1):
				imports.runtime(SwiftRuntime.ARRAY_CLASS);
				SwiftRuntime.ARRAY_CLASS + "<" + of(params[0]) + ">";
			case "haxe.io.Bytes":
				"[UInt8]";
			case "haxe.io.BytesBuffer":
				imports.runtime("BytesBuffer");
				"BytesBuffer";
			case "haxe.ds.Map", "Map" if (params.length == 2):
				"[" + of(params[0]) + ": " + of(params[1]) + "]";
			case "std.HashMap" if (params.length == 2):
				"[" + of(params[0]) + ": " + of(params[1]) + "]";
			case "std.SortedMap" if (params.length == 2):
				imports.runtime("SortedMapTable");
				"SortedMapTable<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "std.SortedMapBuilder" if (params.length == 2):
				imports.runtime("SortedMapTableBuilder");
				var vRes = stdResultParams(params[1], view.symtab);
				"SortedMapTableBuilder<" + of(params[0]) + ", " + of(vRes != null ? vRes.ok : params[1]) + ">";
			case "std.SortedSet" if (params.length == 1):
				imports.runtime("SortedSetTable");
				"SortedSetTable<" + of(params[0]) + ">";
			case "std.SortedSetBuilder" if (params.length == 1):
				imports.runtime("SortedSetTableBuilder");
				"SortedSetTableBuilder<" + of(params[0]) + ">";
			case _:
				var modName = moduleOf(fullName);
				var shortName = shortNameOf(fullName);
				imports.value(modName, shortName);
				var isExtern = clsDecl != null && IrTypeUtil.hasFlag(clsDecl.metaFlags, DeclMetaFlags.EXTERN);
				var name = isExtern ? shortName : libraryTypeName(modName, shortName, fullName);
				if (params.length > 0) {
					var renderedParams:Array<String> = [];
					var i = 0;
					while (i < params.length) {
						renderedParams.push(of(params[i]));
						i = i + 1;
					}
					name + "<" + renderedParams.join(", ") + ">";
				} else {
					name;
				}
		};
	}

	function ofSubstituted(t:IrType, params:Array<IrTypeParamInfo>, args:Array<IrType>):String {
		return switch (t) {
			case TParam(info):
				var idx = resolveParam(params, info.name);
				idx < args.length ? of(args[idx]) : info.name;
			case TNull(inner):
				nullOptional(inner, function(x) return ofSubstituted(x, params, args));
			case TAbstract(fullName, params2, underlying):
				var idx = resolveParamIndex(params, fullName);
				if (idx >= 0 && idx < args.length) {
					return of(args[idx]);
				}
				var absDecl = view.getAbstract(fullName);
				if (absDecl != null) {
					var native = SwiftInterop.nativeTypeName(absDecl, ctx);
					if (native != null) {
						return native;
					}
				}
				switch (fullName) {
					case "Int", "StdTypes.Int": "Int32";
					case "Float", "StdTypes.Float": FloatPrecision.isF32(ctx) ? "Float" : "Double";
					case "Bool", "StdTypes.Bool": "Bool";
					case "Void", "StdTypes.Void": "Void";
					case "Null", "StdTypes.Null" if (params2.length == 1):
						nullOptional(params2[0], function(x) return ofSubstituted(x, params, args));
					case "std.ReadOnlyArray" if (params2.length == 1):
						"[" + ofSubstituted(params2[0], params, args) + "]";
					case _:
						ofSubstituted(underlying, params, args);
				}
			case TClass(fullName, params2) | TInterface(fullName, params2):
				var clsDecl = view.getClass(fullName);
				if (clsDecl != null) {
					var nativeClass = SwiftInterop.nativeTypeOfClass(clsDecl, ctx);
					if (nativeClass != null) {
						return SwiftInterop.applyNativeType(nativeClass, params2, function(x) return ofSubstituted(x, params, args));
					}
				}
				switch (fullName) {
					case "String": "[UInt16]";
					case "std.StringBuf", "StringBuf": "[UInt16]";
					case "Array" if (params2.length == 1):
						imports.runtime(SwiftRuntime.ARRAY_CLASS);
						SwiftRuntime.ARRAY_CLASS + "<" + ofSubstituted(params2[0], params, args) + ">";
					case "haxe.io.Bytes": "[UInt8]";
					case _:
						var idx = resolveParamIndex(params, fullName);
						if (idx >= 0 && idx < args.length) {
							of(args[idx]);
						} else {
							var modName = moduleOf(fullName);
							var shortName = shortNameOf(fullName);
							var isExtern = clsDecl != null && IrTypeUtil.hasFlag(clsDecl.metaFlags, DeclMetaFlags.EXTERN);
							isExtern ? shortName : libraryTypeName(modName, shortName, fullName);
						}
				}
			case TTypedef(_, fullName, params2, _):
				var modName = moduleOf(fullName);
				var shortName = shortNameOf(fullName);
				if (SwiftImports.isResidentModule(modName) && params2.length > 0) {
					var def = view.getTypedef(fullName);
					if (def != null) {
						var subArgs:Array<IrType> = [];
						var i = 0;
						while (i < params2.length) {
							subArgs.push(substituteType(params2[i], params, args));
							i = i + 1;
						}
						ofSubstituted(def.target, def.typeParams, subArgs);
					} else {
						fail(t);
					}
				} else if (params2.length == 0) {
					imports.type(modName, shortName);
					libraryTypeName(modName, shortName, fullName);
				} else {
					fail(t);
				}
			case TEnum(fullName, _):
				var modName = moduleOf(fullName);
				var shortName = shortNameOf(fullName);
				imports.type(modName, shortName);
				var enDecl = view.getEnum(fullName);
				var isExtern = enDecl != null && IrTypeUtil.hasFlag(enDecl.metaFlags, DeclMetaFlags.EXTERN);
				isExtern ? shortName : libraryTypeName(modName, shortName, fullName);
			case TFn(args2, ret):
				var parts:Array<String> = [];
				var i = 0;
				while (i < args2.length) {
					parts.push(ofSubstituted(args2[i].ty, params, args));
					i = i + 1;
				}
				var throwsSuffix = isThrowingThunkType(args2.length, ret, view.symtab) ? " throws" : "";
				"(" + parts.join(", ") + ")" + throwsSuffix + " -> " + ofSubstituted(ret, params, args);
			case TVoid:
				"Void";
			case TBool:
				"Bool";
			case TInt(_):
				"Int32";
			case TFloat(_):
				FloatPrecision.isF32(ctx) ? "Float" : "Double";
			case TString:
				"[UInt16]";
			case _:
				fail(t);
		};
	}

	public function libraryTypeName(module:String, name:String, ?fullName:String):String {
		var resolved = resolveTypeName(fullName != null ? fullName : module + "." + name);
		var testImport = ctx.definedValue("swift-test-import");
		if (testImport == null || isTestModuleFn == null) {
			return resolved;
		}
		if (!isTestModuleFn(imports.selfModule) || isTestModuleFn(module)) {
			return resolved;
		}
		if (packageDeps != null && packageDeps.provides(module, ctx)) {
			return resolved;
		}
		return testImport + "." + name;
	}

	static function resolveParamIndex(params:Array<IrTypeParamInfo>, name:String):Int {
		var i = 0;
		while (i < params.length) {
			if (params[i].name == name) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	static function resolveParam(params:Array<IrTypeParamInfo>, name:String):Int {
		var idx = resolveParamIndex(params, name);
		return idx >= 0 ? idx : 0;
	}

	static function substituteType(t:IrType, params:Array<IrTypeParamInfo>, args:Array<IrType>):IrType {
		return switch (t) {
			case TParam(info):
				var idx = resolveParamIndex(params, info.name);
				(idx >= 0 && idx < args.length) ? args[idx] : t;
			case TNull(inner):
				TNull(substituteType(inner, params, args));
			case TAbstract(fullName, ps, underlying):
				var idx = resolveParamIndex(params, fullName);
				if (idx >= 0 && idx < args.length) {
					args[idx];
				} else {
					var mapped:Array<IrType> = [];
					var i = 0;
					while (i < ps.length) {
						mapped.push(substituteType(ps[i], params, args));
						i = i + 1;
					}
					TAbstract(fullName, mapped, substituteType(underlying, params, args));
				}
			case TClass(fullName, ps):
				var mapped:Array<IrType> = [];
				var i = 0;
				while (i < ps.length) {
					mapped.push(substituteType(ps[i], params, args));
					i = i + 1;
				}
				TClass(fullName, mapped);
			case TInterface(fullName, ps):
				var mapped:Array<IrType> = [];
				var i = 0;
				while (i < ps.length) {
					mapped.push(substituteType(ps[i], params, args));
					i = i + 1;
				}
				TInterface(fullName, mapped);
			case TTypedef(typeId, fullName, ps, target):
				var mapped:Array<IrType> = [];
				var i = 0;
				while (i < ps.length) {
					mapped.push(substituteType(ps[i], params, args));
					i = i + 1;
				}
				TTypedef(typeId, fullName, mapped, target);
			case TEnum(fullName, ps):
				var mapped:Array<IrType> = [];
				var i = 0;
				while (i < ps.length) {
					mapped.push(substituteType(ps[i], params, args));
					i = i + 1;
				}
				TEnum(fullName, mapped);
			case TFn(fargs, ret):
				var mappedArgs = [];
				var i = 0;
				while (i < fargs.length) {
					mappedArgs.push({name: fargs[i].name, ty: substituteType(fargs[i].ty, params, args), isOptional: fargs[i].isOptional});
					i = i + 1;
				}
				TFn(mappedArgs, substituteType(ret, params, args));
			case _:
				t;
		};
	}

	function nullOptional(inner:IrType, render:IrType->String):String {
		return switch (inner) {
			case TNull(_): render(inner);
			case TAbstract(fullName, _, _) if (fullName == "Null" || fullName == "StdTypes.Null"): render(inner);
			case TFn(_, _): "(" + render(inner) + ")?";
			case _: render(inner) + "?";
		};
	}

	public function optionalNone(t:Null<IrType>):String {
		if (t == null) {
			return "nil";
		}
		return switch (t) {
			case TNull(inner):
				"Optional<" + of(inner) + ">.none";
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				"Optional<" + of(params[0]) + ">.none";
			case _:
				"nil";
		};
	}

	public function moduleOf(fullName:String):String {
		var entry = view.getType(fullName);
		if (entry != null) {
			return entry.moduleName;
		}
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(0, dot);
	}

	public static var collidingFullNames:Array<String> = [];

	public static function resolveTypeName(fullName:String):String {
		var i = 0;
		while (i < collidingFullNames.length) {
			if (collidingFullNames[i] == fullName) {
				return fullName.split(".").join("_");
			}
			i = i + 1;
		}
		return shortNameOf(fullName);
	}

	public static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}

	public static function isValueTypeAbstract(abs:IrAbstractDecl):Bool {
		return IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(abs.meta, ":valueType");
	}

	public static function isValueTypeClass(cls:IrClassDecl):Bool {
		return IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(cls.meta, ":valueType");
	}

	public static function classifyKey(t:Null<IrType>, symtab:IrSymtab, ctx:CompileContext):KeyDomain {
		return PolicyQueries.classifyKey(t, symtab, ctx);
	}

	public static function canEmitOptionalDataClassEquality(cls:IrClassDecl, symtab:IrSymtab, ctx:CompileContext, ?typeArgs:Array<IrType>):Bool {
		var applied:Array<IrType> = typeArgs != null ? typeArgs : {
			var arr:Array<IrType> = [];
			var i = 0;
			while (i < cls.typeParams.length) {
				arr.push(TParam(cls.typeParams[i]));
				i = i + 1;
			}
			arr;
		};
		return switch (SwiftComparisonPlan.select(cls, applied, OptionalEqualityCapability, symtab)) {
			case SwiftComparisonPlanReady(_): true;
			case SwiftComparisonPlanFailed(_, _, _): false;
			case SwiftComparisonPlanUnresolved(path, reason):
				ctx.error("Swift optional equality analysis incomplete at " + path + ": " + reason, cls.span);
				false;
		};
	}

	/**
	 * Whether `t` renders as a Swift class whose `==` is not synthesized.
	 */
	public function usesIdentityEquality(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(IrQueries.unwrapNull(t, view.symtab), view.symtab)) {
			case TClass(fullName, _):
				switch (fullName) {
					case "String" | "std.StringBuf" | "StringBuf" | "Array" | "haxe.io.Bytes":
						false;
					case _:
						var cls = view.getClass(fullName);
						if (cls == null) {
							true;
						} else if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
							true;
						} else {
							!canEmitOptionalDataClassEquality(cls, view.symtab, ctx);
						}
				}
			case _:
				false;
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

	function fail(t:IrType):String {
		ctx.error("type has no Swift lowering in the translatable subset: " + IrTypeUtil.formatCanonical(t));
		return "";
	}
}

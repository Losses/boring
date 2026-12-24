package brbr.targets.rust;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrModule.IrSymtab;
import bir.IrAst.IrTypeDecl;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;
import brbr.policy.PolicyQueries.KeyDomain;

typedef BoolCacheEntry = {
	key:String,
	value:Bool
}

typedef TypeParamBinding = {
	name:String,
	ty:IrType
}

typedef ExceptionPayloadEntry = {
	classKey:String,
	payloadModule:String,
	payloadName:String
}

/**
 * Type mapping and trait-derivation queries from the translatable Boring IR
 * subset to Rust.
 *
 * Pure Boring migration of `rustcompiler/RustType.hx`
 * using instance-based typed Array caches, `IrView`, `IrQueries`, and `CompileContext`.
 */
class RustType {
	final imports:RustImports;
	final view:IrView;
	final ctx:CompileContext;

	final directEnumCycleCache:Array<BoolCacheEntry>;
	final directEnumReachCache:Array<BoolCacheEntry>;
	final enumHashCache:Array<BoolCacheEntry>;
	final enumHashWithFloatCache:Array<BoolCacheEntry>;
	final recordHashWithFloatCache:Array<BoolCacheEntry>;
	final enumEqCache:Array<BoolCacheEntry>;
	final recordEqCache:Array<BoolCacheEntry>;
	final recordPartialEqCache:Array<BoolCacheEntry>;
	var collidingEnumShortNamesBuilt:Bool;
	final collidingEnumShortNames:Array<String>;

	final exceptionPayloads:Array<ExceptionPayloadEntry>;
	final messageOnlyExceptions:Array<String>;
	final sharedInterfaces:Array<String>;
	final plainClassHandles:Array<String>;
	final recordModules:Array<String>;

	public function new(imports:RustImports, view:IrView, ctx:CompileContext) {
		this.imports = imports;
		this.view = view;
		this.ctx = ctx;

		this.directEnumCycleCache = [];
		this.directEnumReachCache = [];
		this.enumHashCache = [];
		this.enumHashWithFloatCache = [];
		this.recordHashWithFloatCache = [];
		this.enumEqCache = [];
		this.recordEqCache = [];
		this.recordPartialEqCache = [];
		this.collidingEnumShortNamesBuilt = false;
		this.collidingEnumShortNames = [];

		this.exceptionPayloads = [];
		this.messageOnlyExceptions = [];
		this.sharedInterfaces = [];
		this.plainClassHandles = [];
		this.recordModules = [];
	}

	public function registerExceptionPayload(classFullName:String, payloadModule:String, payloadName:String):Void {
		var i = 0;
		while (i < exceptionPayloads.length) {
			if (exceptionPayloads[i].classKey == classFullName) {
				exceptionPayloads[i].payloadModule = payloadModule;
				exceptionPayloads[i].payloadName = payloadName;
				return;
			}
			i = i + 1;
		}
		exceptionPayloads.push({classKey: classFullName, payloadModule: payloadModule, payloadName: payloadName});
	}

	public function findExceptionPayload(classFullName:String):Null<ExceptionPayloadEntry> {
		var i = 0;
		while (i < exceptionPayloads.length) {
			if (exceptionPayloads[i].classKey == classFullName) {
				return exceptionPayloads[i];
			}
			i = i + 1;
		}
		return null;
	}

	public function registerMessageOnlyException(module:String):Void {
		if (messageOnlyExceptions.indexOf(module) < 0) {
			messageOnlyExceptions.push(module);
		}
	}

	public function registerSharedInterface(fullName:String):Void {
		if (sharedInterfaces.indexOf(fullName) < 0) {
			sharedInterfaces.push(fullName);
		}
	}

	public function isSharedInterface(fullName:String):Bool {
		return sharedInterfaces.indexOf(fullName) >= 0;
	}

	public function registerPlainClassHandle(fullName:String):Void {
		if (plainClassHandles.indexOf(fullName) < 0) {
			plainClassHandles.push(fullName);
		}
	}

	public function isPlainClassHandle(fullName:String):Bool {
		return plainClassHandles.indexOf(fullName) >= 0;
	}

	public function registerRecordModule(module:String):Void {
		if (recordModules.indexOf(module) < 0) {
			recordModules.push(module);
		}
	}

	public function isRecordModule(module:String):Bool {
		return recordModules.indexOf(module) >= 0;
	}

	function functionValueOf(args:Array<IrFnArg>, ret:IrType, lifetime:String = ""):String {
		imports.require("std::rc::Rc");
		imports.require("std::cell::RefCell");
		var renderedArgs:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			renderedArgs.push(of(args[i].ty, true));
			i = i + 1;
		}
		return "Rc<RefCell<dyn FnMut(" + renderedArgs.join(", ") + ") -> " + of(ret, false) + lifetime + ">>";
	}

	function residentFunctionValueOf(t:IrType):String {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TFn(args, ret): functionValueOf(args, ret);
			case _: of(t);
		};
	}

	public function hasDirectEnumCycle(root:IrEnumDecl):Bool {
		var key = root.fullName;
		var cached = getBoolCache(directEnumCycleCache, key);
		if (cached != null) {
			return cached;
		}
		var found = false;
		var visiting:Array<String> = [];
		var ci = 0;
		while (ci < root.ctors.length) {
			var ctor = root.ctors[ci];
			var ai = 0;
			while (ai < ctor.args.length) {
				if (typeReachesEnumDirectly(root, ctor.args[ai].ty, visiting)) {
					found = true;
					break;
				}
				ai = ai + 1;
			}
			if (found) {
				break;
			}
			ci = ci + 1;
		}
		setBoolCache(directEnumCycleCache, key, found);
		return found;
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
			case TParam(info):
				"P:" + info.name;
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
		var i = 0;
		while (i < params.length) {
			parts.push(typeKey(params[i]));
			i = i + 1;
		}
		return parts.join(",");
	}

	function lookupTypeParamBinding(env:Array<TypeParamBinding>, name:String):Null<IrType> {
		var i = env.length - 1;
		while (i >= 0) {
			if (env[i].name == name) {
				return env[i].ty;
			}
			i = i - 1;
		}
		return null;
	}

	function substituteTypeParams(t:IrType, env:Array<TypeParamBinding>):IrType {
		if (env.length == 0) {
			return t;
		}
		return switch (t) {
			case TParam(info):
				var bound = lookupTypeParamBinding(env, info.name);
				bound != null ? bound : t;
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
				var subFields:Array<bir.IrTypes.IrAnonField> = [];
				var fi = 0;
				while (fi < fields.length) {
					var f = fields[fi];
					subFields.push({name: f.name, ty: substituteTypeParams(f.ty, env), isOptional: f.isOptional, isFinal: f.isFinal});
					fi = fi + 1;
				}
				TAnon(id, subFields);
			case _:
				t;
		};
	}

	function substituteTypeParamList(params:Array<IrType>, env:Array<TypeParamBinding>):Array<IrType> {
		var out:Array<IrType> = [];
		var i = 0;
		while (i < params.length) {
			out.push(substituteTypeParams(params[i], env));
			i = i + 1;
		}
		return out;
	}

	function buildTypeParamEnv(typeParams:Array<bir.IrTypes.IrTypeParamInfo>, args:Array<IrType>, outerEnv:Array<TypeParamBinding>):Array<TypeParamBinding> {
		var next:Array<TypeParamBinding> = [];
		var i = 0;
		while (i < typeParams.length && i < args.length) {
			next.push({name: typeParams[i].name, ty: substituteTypeParams(args[i], outerEnv)});
			i = i + 1;
		}
		return next;
	}

	public function typeReachesEnumDirectly(root:IrEnumDecl, t:IrType, visiting:Array<String>, depth:Int = 0):Bool {
		return typeReachesEnumDirectlyEnv(root, t, visiting, depth, []);
	}

	function typeReachesEnumDirectlyEnv(root:IrEnumDecl, t:IrType, visiting:Array<String>, depth:Int, env:Array<TypeParamBinding>):Bool {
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

	function typeReachesEnumDirectlyImpl(root:IrEnumDecl, t:IrType, visiting:Array<String>, depth:Int, env:Array<TypeParamBinding>):Bool {
		if (depth > 16) {
			return false;
		}
		var cur = t;
		var curEnv = env;
		while (true) {
			switch (cur) {
				case TTypedef(_, fullName, params, target):
					var subParams = substituteTypeParamList(params, curEnv);
					var tkey = "T:" + fullName + (subParams.length > 0 ? "<" + typeKeyList(subParams) + ">" : "");
					if (visiting.indexOf(tkey) >= 0) {
						return false;
					}
					visiting.push(tkey);
					var td = view.getTypedef(fullName);
					if (td != null && td.typeParams.length > 0 && subParams.length == td.typeParams.length) {
						curEnv = buildTypeParamEnv(td.typeParams, subParams, []);
					}
					cur = target;
				case _:
					break;
			}
		}
		return switch (IrQueries.follow(cur, view.symtab)) {
			case TParam(info):
				var bound = lookupTypeParamBinding(curEnv, info.name);
				if (bound == null) {
					return false;
				}
				var pkey = "P:" + info.name + "=" + typeKey(bound);
				if (visiting.indexOf(pkey) >= 0) {
					return false;
				}
				visiting.push(pkey);
				typeReachesEnumDirectlyEnv(root, bound, visiting, depth + 1, []);
			case TNull(inner):
				typeReachesEnumDirectlyEnv(root, inner, visiting, depth + 1, curEnv);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				typeReachesEnumDirectlyEnv(root, params[0], visiting, depth + 1, curEnv);
			case TEnum(fullName, params):
				if (fullName == root.fullName) {
					return true;
				}
				var subParams = substituteTypeParamList(params, curEnv);
				var key = "E:" + fullName + (subParams.length > 0 ? "<" + typeKeyList(subParams) + ">" : "");
				if (visiting.indexOf(key) >= 0) {
					return false;
				}
				visiting.push(key);
				final target = view.getEnum(fullName);
				if (target != null) {
					var nextEnv = (target.typeParams.length > 0 && subParams.length == target.typeParams.length)
						? buildTypeParamEnv(target.typeParams, subParams, [])
						: curEnv;
					var ci = 0;
					while (ci < target.ctors.length) {
						var ctor = target.ctors[ci];
						var ai = 0;
						while (ai < ctor.args.length) {
							if (typeReachesEnumDirectlyEnv(root, ctor.args[ai].ty, visiting, depth + 1, nextEnv)) {
								return true;
							}
							ai = ai + 1;
						}
						ci = ci + 1;
					}
				}
				false;
			case TClass(fullName, params):
				if (fullName == "Array"
					|| fullName == "String"
					|| fullName == "StringBuf"
					|| fullName == "std.StringBuf"
					|| fullName == "EReg"
					|| fullName == "haxe.io.Bytes"
					|| fullName == "haxe.io.BytesBuffer"
					|| fullName == "std.ReadOnlyArray"
					|| fullName == "std.SortedSet"
					|| fullName == "std.SortedMap"
					|| fullName == "std.HashMap") {
					return false;
				}
				var cls = view.getClass(fullName);
				if (cls == null
					|| IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)
					|| IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)) {
					return false;
				}
				var subParams = substituteTypeParamList(params, curEnv);
				var key = "C:" + fullName + (subParams.length > 0 ? "<" + typeKeyList(subParams) + ">" : "");
				if (visiting.indexOf(key) >= 0) {
					return false;
				}
				visiting.push(key);
				var nextEnv = (cls.typeParams.length > 0 && subParams.length == cls.typeParams.length)
					? buildTypeParamEnv(cls.typeParams, subParams, [])
					: curEnv;
				var fi = 0;
				while (fi < cls.fields.length) {
					var f = cls.fields[fi];
					switch (f.kind) {
						case IFKVar(_, _):
							if (typeReachesEnumDirectlyEnv(root, f.ty, visiting, depth + 1, nextEnv)) {
								return true;
							}
						case IFKMethod(_):
					}
					fi = fi + 1;
				}
				false;
			case TAnon(_, fields):
				if (depth > 4) {
					return false;
				}
				var fi = 0;
				while (fi < fields.length) {
					if (typeReachesEnumDirectlyEnv(root, fields[fi].ty, visiting, depth + 1, curEnv)) {
						return true;
					}
					fi = fi + 1;
				}
				false;
			case _:
				false;
		};
	}

	public function recursiveEnumField(t:IrType, root:IrEnumDecl):String {
		return switch (t) {
			case TNull(inner):
				"Option<" + recursiveEnumField(inner, root) + ">";
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				"Option<" + recursiveEnumField(params[0], root) + ">";
			case _:
				switch (IrQueries.follow(t, view.symtab)) {
					case TEnum(fullName, _) if (fullName == root.fullName):
						"std::rc::Rc<" + of(t) + ">";
					case TEnum(_, _) if (typeReachesEnumDirectly(root, t, [])):
						"std::rc::Rc<" + of(t) + ">";
					case TClass(fullName, params) if (fullName == "Array" && params.length == 1):
						"Vec<" + of(params[0]) + ">";
					case TClass(_, _) if (typeReachesEnumDirectly(root, t, [])):
						"std::rc::Rc<" + of(t) + ">";
					case TAnon(_, _) if (typeReachesEnumDirectly(root, t, [])):
						"std::rc::Rc<" + of(t) + ">";
					case _:
						of(t);
				}
		};
	}

	public function isBoxedEnumField(t:IrType, root:IrEnumDecl):Bool {
		return StringTools.startsWith(recursiveEnumField(t, root), "std::rc::Rc<");
	}

	public function isOptionBoxedEnumField(t:IrType, root:IrEnumDecl):Bool {
		return StringTools.startsWith(recursiveEnumField(t, root), "Option<std::rc::Rc<");
	}

	public function recursiveClassField(t:IrType, root:IrClassDecl):String {
		return switch (t) {
			case TNull(inner):
				"Option<" + recursiveClassField(inner, root) + ">";
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				"Option<" + recursiveClassField(params[0], root) + ">";
			case _:
				switch (IrQueries.follow(t, view.symtab)) {
					case TClass(fullName, _) if (fullName == root.fullName):
						isPlainClassHandle(root.fullName) ? of(t) : "Box<" + shortNameOf(root.fullName) + ">";
					case _:
						of(t);
				}
		};
	}

	static function sortedMapValueType(t:IrType, symtab:IrSymtab):IrType {
		return switch (t) {
			case TNull(inner):
				isErasedScalar(inner, symtab) ? inner : t;
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				isErasedScalar(params[0], symtab) ? params[0] : t;
			case _:
				t;
		};
	}

	static function isErasedScalar(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TInt(_), TFloat(_), TBool: true;
			case TAbstract(fullName, _, _):
				fullName == "Int" || fullName == "Bool" || fullName == "Float" || fullName == "haxe.Int64"
					|| fullName == "StdTypes.Int" || fullName == "StdTypes.Bool" || fullName == "StdTypes.Float";
			case _: false;
		};
	}

	public function of(t:Null<IrType>, isParam:Bool = false):String {
		if (t == null) {
			return "()";
		}
		if (isTypeParam(t, view.symtab)) {
			var name = switch (IrQueries.follow(t, view.symtab)) {
				case TParam(info): info.name;
				case _: "";
			};
			return name;
		}
		return switch (t) {
			case TVoid:
				"()";
			case TBool:
				"bool";
			case TInt(_):
				"i32";
			case TFloat(_):
				"crate::TiqianFloat";
			case TString:
				imports.requireType("runtime.UString", "UString");
				imports.requireType("runtime.UString", "UStr");
				isParam ? "&UStr" : "UString";
			case TNull(inner):
				"Option<" + of(inner, false) + ">";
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
							"i32";
						case "Float", "StdTypes.Float":
							"crate::TiqianFloat";
						case "Bool", "StdTypes.Bool":
							"bool";
						case "Void", "StdTypes.Void":
							"()";
						case "Null", "StdTypes.Null" if (params.length == 1):
							"Option<" + of(params[0], false) + ">";
						case "haxe.ds.Map", "Map" if (params.length == 2):
							imports.require("std::collections::HashMap");
							"HashMap<" + of(params[0]) + ", " + of(params[1]) + ">";
						case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
							if (isParam) {
								"&[" + of(params[0]) + "]";
							} else {
								imports.requireType("std.ReadOnlyArray", "SharedSlice");
								"SharedSlice<" + of(params[0]) + ">";
							}
						case "haxe.Int64":
							"i64";
						case _:
							of(underlying, isParam);
					}
				}
			case TClass(fullName, params):
				lowerNamedClass(fullName, params, isParam);
			case TInterface(fullName, params):
				var modName = moduleOf(fullName);
				var shortName = shortNameOf(fullName);
				imports.requireType(modName, shortName);
				imports.require("std::rc::Rc");
				imports.require("std::cell::RefCell");
				"Rc<RefCell<dyn " + shortName + ">>";
			case TTypedef(_, fullName, params, target):
				var modName = moduleOf(fullName);
				if (fullName == "haxe.io.Bytes") {
					isParam ? "&[u8]" : "Vec<u8>";
				} else if (fullName == "Map" && params.length == 2) {
					imports.require("std::collections::HashMap");
					"HashMap<" + of(params[0]) + ", " + of(params[1]) + ">";
				} else if (RustImports.isResidentModule(modName)) {
					residentFunctionValueOf(target);
				} else if (params.length == 0) {
					var shortName = shortNameOf(fullName);
					imports.requireType(modName, shortName);
					shortName;
				} else {
					var shortName = shortNameOf(fullName);
					imports.requireType(modName, shortName);
					var pStrs:Array<String> = [];
					for (p in params) {
						pStrs.push(of(p));
					}
					shortName + "<" + pStrs.join(", ") + ">";
				}
			case TEnum(fullName, params):
				if (isStdResultEnum(fullName) && params.length == 2) {
					"Result<" + of(params[0]) + ", " + of(params[1]) + ">";
				} else {
					var modName = moduleOf(fullName);
					var shortName = shortNameOf(fullName);
					imports.requireType(modName, shortName);
					if (params.length > 0) {
						var pStrs:Array<String> = [];
						for (p in params) {
							pStrs.push(of(p));
						}
						shortName + "<" + pStrs.join(", ") + ">";
					} else {
						shortName;
					}
				}
			case TFn(args, ret):
				functionValueOf(args, ret);
			case TAnon(_, _):
				ctx.error("anonymous structure types must be named typedefs before translation");
				"()";
			case TParam(info):
				info.name;
			case TTypeRef(target):
				of(target, isParam);
			case TError:
				"()";
		};
	}

	function lowerNamedClass(fullName:String, params:Array<IrType>, isParam:Bool):String {
		var cls = view.getClass(fullName);
		var modName = moduleOf(fullName);
		var shortName = shortNameOf(fullName);
		if (cls != null && isExceptionSubclass(cls)) {
			if (messageOnlyExceptions.indexOf(modName) >= 0) {
				imports.requireType(modName, shortName);
				return shortName;
			}
			var payload = findExceptionPayload(fullName);
			if (payload != null) {
				imports.requireType(payload.payloadModule, payload.payloadName);
				return payload.payloadName;
			}
		}
		if (cls != null && implementsSharedInterface(cls)) {
			imports.require("std::rc::Rc");
			imports.require("std::cell::RefCell");
			return "Rc<RefCell<" + shortName + ">>";
		}
		return switch (fullName) {
			case "String":
				imports.requireType("runtime.UString", "UString");
				imports.requireType("runtime.UString", "UStr");
				isParam ? "&UStr" : "UString";
			case "haxe.Exception", "Exception":
				imports.requireType("runtime.UString", "UString");
				imports.requireType("runtime.UString", "UStr");
				isParam ? "&UStr" : "UString";
			case "std.StringBuf", "StringBuf":
				isParam ? "&mut Vec<u16>" : "Vec<u16>";
			case "EReg":
				imports.markShimUsed("EReg");
				imports.requireType("runtime.e_reg", "EReg");
				isParam ? "&EReg" : "EReg";
			case "Array" if (params.length == 1):
				isParam ? "&Vec<" + of(params[0]) + ">" : "Vec<" + of(params[0]) + ">";
			case "std.ReadOnlyArray", "ReadOnlyArray" if (params.length == 1):
				if (isParam) {
					"&[" + of(params[0]) + "]";
				} else {
					imports.requireType("std.ReadOnlyArray", "SharedSlice");
					"SharedSlice<" + of(params[0]) + ">";
				}
			case "haxe.Int64", "Int64":
				"i64";
			case "haxe.io.Bytes":
				isParam ? "&[u8]" : "Vec<u8>";
			case "haxe.io.BytesBuffer":
				imports.markShimUsed("haxe.io.BytesBuffer");
				imports.require("crate::runtime::bytes_buffer::BytesBuffer");
				"BytesBuffer";
			case "std.HashMap", "haxe.ds.Map", "Map", "std.Map", "haxe.ds.HashMap" if (params.length == 2):
				imports.require("std::collections::HashMap");
				"HashMap<" + of(params[0]) + ", " + of(params[1]) + ">";
			case "haxe.ds.StringMap" if (params.length == 1):
				imports.require("std::collections::HashMap");
				imports.requireType("runtime.UString", "UString");
				"HashMap<UString, " + of(params[0]) + ">";
			case "haxe.ds.IntMap" if (params.length == 1):
				imports.require("std::collections::HashMap");
				"HashMap<i32, " + of(params[0]) + ">";
			case "std.SortedMap", "runtime.SortedMapTable" if (params.length == 2):
				imports.requireType("std.SortedMap", "SortedMapTable");
				"SortedMapTable<" + of(params[0]) + ", " + of(sortedMapValueType(params[1], view.symtab)) + ">";
			case "std.SortedMapBuilder", "runtime.SortedMapTableBuilder" if (params.length == 2):
				imports.requireType("std.SortedMapBuilder", "SortedMapTableBuilder");
				"SortedMapTableBuilder<" + of(params[0]) + ", " + of(sortedMapValueType(params[1], view.symtab)) + ">";
			case "std.SortedSet", "runtime.SortedSetTable" if (params.length == 1):
				imports.requireType("std.SortedSet", "SortedSetTable");
				"SortedSetTable<" + of(params[0]) + ">";
			case "std.SortedSetBuilder", "runtime.SortedSetTableBuilder" if (params.length == 1):
				imports.requireType("std.SortedSetBuilder", "SortedSetTableBuilder");
				"SortedSetTableBuilder<" + of(params[0]) + ">";
			case _:
				imports.requireType(modName, shortName);
				var bareName = shortName;
				if (params.length > 0) {
					var renderedParams:Array<String> = [];
					var i = 0;
					while (i < params.length) {
						renderedParams.push(of(params[i]));
						i = i + 1;
					}
					bareName = shortName + "<" + renderedParams.join(", ") + ">";
				}
				if (isPlainClassHandle(fullName)) {
					imports.require("std::rc::Rc");
					imports.require("std::cell::RefCell");
					"Rc<RefCell<" + bareName + ">>";
				} else {
					bareName;
				}
		};
	}

	public function implementsSharedInterface(cls:IrClassDecl):Bool {
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)) {
			return false;
		}
		var i = 0;
		while (i < cls.interfaces.length) {
			switch (cls.interfaces[i]) {
				case TInterface(ifName, _), TClass(ifName, _):
					if (isSharedInterface(ifName)) {
						return true;
					}
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	public function isExceptionSubclass(cls:IrClassDecl):Bool {
		return PolicyQueries.exceptionDepth(cls, view.symtab) > 0;
	}

	/**
	 * A returned function value carries `'static` when it has no reference
	 * parameters, or `'_` otherwise.
	 */
	public function functionReturnOf(t:Null<IrType>):String {
		if (t == null) {
			return "()";
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TFn(args, ret):
				imports.require("std::rc::Rc");
				imports.require("std::cell::RefCell");
				var argStrs:Array<String> = [];
				var hasRef = false;
				var i = 0;
				while (i < args.length) {
					var s = of(args[i].ty, true);
					if (s.indexOf("&") >= 0) {
						hasRef = true;
					}
					argStrs.push(s);
					i = i + 1;
				}
				"Rc<RefCell<dyn FnMut(" + argStrs.join(", ") + ") -> " + of(ret, false) + (hasRef ? " + '_>>" : " + 'static>>");
			case _:
				of(t, false);
		};
	}

	/**
	 * Parameter type for a non-escaping stack closure callback parameter.
	 */
	public function stackFnMutParamOf(t:Null<IrType>):String {
		if (t == null) {
			return "()";
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TFn(args, ret):
				var argStrs:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					argStrs.push(of(args[i].ty, true));
					i = i + 1;
				}
				"&mut dyn FnMut(" + argStrs.join(", ") + ") -> " + of(ret, false);
			case _:
				of(t, true);
		};
	}

	/**
	 * A local function value that can throw carries `Result<ret, error>`.
	 */
	public function functionReturnOfFallible(t:Null<IrType>, errorName:String):String {
		if (t == null) {
			return "()";
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TFn(args, ret):
				imports.require("std::rc::Rc");
				imports.require("std::cell::RefCell");
				var argStrs:Array<String> = [];
				var hasRef = false;
				var i = 0;
				while (i < args.length) {
					var s = of(args[i].ty, true);
					if (s.indexOf("&") >= 0) {
						hasRef = true;
					}
					argStrs.push(s);
					i = i + 1;
				}
				"Rc<RefCell<dyn FnMut(" + argStrs.join(", ") + ") -> Result<" + of(ret, false) + ", " + errorName + ">" + (hasRef ? " + '_>>" : " + 'static>>");
			case _:
				of(t, false);
		};
	}

	/** Rust static function fields use capture-free function pointers. */
	public function staticFunctionOf(t:Null<IrType>):String {
		if (t == null) {
			return "()";
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TFn(args, ret):
				var argStrs:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					argStrs.push(of(args[i].ty, true));
					i = i + 1;
				}
				"fn(" + argStrs.join(", ") + ") -> " + of(ret, false);
			case _:
				of(t, false);
		};
	}

	public static function isStdResultEnum(fullName:String):Bool {
		return fullName == "std.Result.Result" || fullName == "std.Result";
	}

	public static function isStdResultType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TEnum(fullName, params): isStdResultEnum(fullName) && params.length == 2;
			case _: false;
		};
	}

	public static function isTypeParam(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		switch (t) {
			case TNull(_):
				return false;
			case TAbstract(fullName, _, _) if (fullName == "Null" || fullName == "StdTypes.Null"):
				return false;
			case _:
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TParam(_): true;
			case _: false;
		};
	}

	public static function isValueTypeAbstract(abs:IrAbstractDecl):Bool {
		return IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE) || IrView.hasMeta(abs.meta, ":valueType");
	}

	public static function isFloatRepresentation(abs:IrAbstractDecl):Bool {
		return switch (abs.underlying) {
			case TFloat(_): true;
			case TAbstract(fullName, _, _): fullName == "Float" || fullName == "StdTypes.Float";
			case _: false;
		};
	}

	public static function classifyKey(t:Null<IrType>, symtab:IrSymtab, ctx:CompileContext):KeyDomain {
		return PolicyQueries.classifyKey(t, symtab, ctx);
	}

	public function moduleOf(fullName:String):String {
		var entry = view.getType(fullName);
		if (entry != null) {
			return entry.moduleName;
		}
		var dot = fullName.lastIndexOf(".");
		var pkgPrefix = dot < 0 ? "" : fullName.substr(0, dot + 1);
		var shortName = dot < 0 ? fullName : fullName.substr(dot + 1);
		var i = 0;
		while (i < view.symtab.entries.length) {
			var se = view.symtab.entries[i];
			if (se.moduleName != null && (pkgPrefix.length == 0 || StringTools.startsWith(se.moduleName, pkgPrefix))) {
				if (shortNameOf(se.fullName) == shortName) {
					return se.moduleName;
				}
			}
			i = i + 1;
		}
		return dot < 0 ? fullName : fullName.substr(0, dot);
	}

	public static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}

	public static function isContentEqSortedTable(fullName:String):Bool {
		return fullName == "runtime.SortedTable.SortedMapTable"
			|| fullName == "runtime.SortedTable.SortedSetTable"
			|| fullName == "runtime.SortedMapTable"
			|| fullName == "runtime.SortedSetTable"
			|| fullName == "std.SortedSet"
			|| fullName == "std.SortedMap"
			|| fullName == "SortedSet"
			|| fullName == "SortedMap";
	}

	static function isSortedTableBuilder(fullName:String):Bool {
		return fullName == "runtime.SortedTable.SortedMapTableBuilder"
			|| fullName == "runtime.SortedTable.SortedSetTableBuilder"
			|| fullName == "std.SortedSetBuilder"
			|| fullName == "std.SortedMapBuilder";
	}

	public function isPartialEqType(t:IrType):Bool {
		return isPartialEqTypeDepth(t, []);
	}

	function isPartialEqTypeDepth(t:IrType, visiting:Array<String>):Bool {
		return switch (t) {
			case TInt(_), TBool, TFloat(_), TString, TParam(_):
				true;
			case TNull(inner):
				isPartialEqTypeDepth(inner, visiting);
			case TAbstract(fullName, params, _):
				var abs = view.getAbstract(fullName);
				if (abs != null && isValueTypeAbstract(abs)) {
					true;
				} else if ((fullName == "Int" || fullName == "Bool" || fullName == "Float"
					|| fullName == "StdTypes.Int" || fullName == "StdTypes.Bool" || fullName == "StdTypes.Float")
					&& params.length == 0) {
					true;
				} else if ((fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray")
					&& params.length == 1) {
					isPartialEqTypeDepth(params[0], visiting);
				} else {
					false;
				}
			case TEnum(_, _):
				true;
			case TClass(fullName, params):
				if (isSortedTableBuilder(fullName)) {
					false;
				} else if (fullName == "String") {
					true;
				} else if (fullName == "Array") {
					params.length == 1 && isPartialEqTypeDepth(params[0], visiting);
				} else if (isContentEqSortedTable(fullName)) {
					allSatisfy(params, function(p) return isPartialEqTypeDepth(p, visiting));
				} else {
					var cls = view.getClass(fullName);
					if (cls == null) {
						false;
					} else if (implementsSharedInterface(cls)) {
						false;
					} else if (isExceptionSubclass(cls)) {
						true;
					} else if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)) {
						false;
					} else if (isPlainClassHandle(fullName)) {
						recordFieldsAllPartialEq(cls, visiting);
					} else {
						recordFieldsAllPartialEq(cls, visiting);
					}
				}
			case TInterface(_, _), TFn(_, _), TVoid, TError:
				false;
			case TTypedef(_, _, _, target):
				isPartialEqTypeDepth(target, visiting);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (!isPartialEqTypeDepth(fields[i].ty, visiting)) {
						return false;
					}
					i = i + 1;
				}
				true;
			case TTypeRef(target):
				isPartialEqTypeDepth(target, visiting);
		};
	}

	function recordFieldsAllPartialEq(cls:IrClassDecl, visiting:Array<String>):Bool {
		var key = cls.fullName;
		var cached:Null<Bool> = getBoolCache(recordPartialEqCache, key);
		if (cached != null) {
			return cached;
		}
		if (visiting.indexOf(key) >= 0) {
			return true;
		}
		if (visiting.length > 8) {
			return false;
		}
		var wasEmpty = visiting.length == 0;
		visiting.push(key);
		var all = true;
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!f.isStatic && !isPartialEqTypeDepth(f.ty, visiting)) {
						all = false;
						break;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		visiting.pop();
		if (!all || wasEmpty) {
			setBoolCache(recordPartialEqCache, key, all);
		}
		return all;
	}

	public function isPartialEqTypeFields(fields:Array<IrField>):Bool {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!f.isStatic && !isPartialEqType(f.ty)) {
						return false;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return true;
	}

	public function isHashType(t:IrType):Bool {
		return isHashTypeDepth(t, []);
	}

	function isHashTypeDepth(t:IrType, visiting:Array<String>):Bool {
		return switch (t) {
			case TInt(_), TBool, TString, TParam(_):
				true;
			case TFloat(_), TFn(_, _), TInterface(_, _), TVoid, TError:
				false;
			case TNull(inner):
				isHashTypeDepth(inner, visiting);
			case TAbstract(fullName, params, _):
				var abs = view.getAbstract(fullName);
				if ((fullName == "Int" || fullName == "Bool" || fullName == "StdTypes.Int" || fullName == "StdTypes.Bool")
					&& params.length == 0) {
					true;
				} else if (abs != null && isValueTypeAbstract(abs) && !isFloatRepresentation(abs)) {
					true;
				} else if ((fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray")
					&& params.length == 1) {
					isHashTypeDepth(params[0], visiting);
				} else {
					false;
				}
			case TEnum(fullName, _):
				var cachedEnum:Null<Bool> = getBoolCache(enumHashCache, "enum:" + fullName);
				if (cachedEnum != null) {
					cachedEnum;
				} else {
					var en = view.getEnum(fullName);
					en != null && enumAllHash(en, visiting, false, false);
				}
			case TClass(fullName, params):
				if (fullName == "String") {
					true;
				} else if (fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") {
					params.length == 1 && isHashTypeDepth(params[0], visiting);
				} else if (isContentEqSortedTable(fullName)) {
					allSatisfy(params, function(p) return isHashTypeDepth(p, visiting));
				} else {
					var cls = view.getClass(fullName);
					cls != null
						&& IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)
						&& !isExceptionSubclass(cls)
						&& recordFieldsAllHashWithFloat(cls, visiting);
				}
			case TTypedef(_, _, _, target):
				isHashTypeDepth(target, visiting);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (!isHashTypeDepth(fields[i].ty, visiting)) {
						return false;
					}
					i = i + 1;
				}
				true;
			case TTypeRef(target):
				isHashTypeDepth(target, visiting);
		};
	}

	public function hasCollidingEnumShortName(shortName:String):Bool {
		if (!collidingEnumShortNamesBuilt) {
			collidingEnumShortNamesBuilt = true;
			var seen:Array<String> = [];
			var i = 0;
			while (i < view.symtab.entries.length) {
				var entry = view.symtab.entries[i];
				switch (entry.decl) {
					case IDEnum(_):
						var sn = shortNameOf(entry.fullName);
						if (seen.indexOf(sn) >= 0) {
							if (collidingEnumShortNames.indexOf(sn) < 0) {
								collidingEnumShortNames.push(sn);
							}
						} else {
							seen.push(sn);
						}
					default:
				}
				i = i + 1;
			}
		}
		return collidingEnumShortNames.indexOf(shortName) >= 0;
	}

	function enumAllHash(en:IrEnumDecl, visiting:Array<String>, withFloat:Bool, allowFloatDirect:Bool):Bool {
		var key = withFloat
			? ("enum:" + en.fullName + (allowFloatDirect ? ":1" : ":0"))
			: ("enum:" + en.fullName);
		var cached:Null<Bool> = withFloat
			? getBoolCache(enumHashWithFloatCache, key)
			: getBoolCache(enumHashCache, key);
		if (cached != null) {
			return cached;
		}
		if (visiting.indexOf(key) >= 0) {
			return true;
		}
		var wasEmpty = visiting.length == 0;
		visiting.push(key);
		var all = true;
		var ci = 0;
		while (ci < en.ctors.length) {
			var ctor = en.ctors[ci];
			var ai = 0;
			while (ai < ctor.args.length) {
				var ok = withFloat
					? isHashTypeDepthWithFloat(ctor.args[ai].ty, visiting, allowFloatDirect)
					: isHashTypeDepth(ctor.args[ai].ty, visiting);
				if (!ok) {
					all = false;
					break;
				}
				ai = ai + 1;
			}
			if (!all) {
				break;
			}
			ci = ci + 1;
		}
		visiting.pop();
		if (!all || wasEmpty) {
			if (withFloat) {
				setBoolCache(enumHashWithFloatCache, key, all);
			} else {
				setBoolCache(enumHashCache, key, all);
			}
		}
		return all;
	}

	public function isHashTypeFields(fields:Array<IrField>):Bool {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!f.isStatic && !isHashType(f.ty)) {
						return false;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return true;
	}

	public function isEqType(t:IrType):Bool {
		return isEqTypeDepth(t, []);
	}

	function isEqTypeDepth(t:IrType, visiting:Array<String>):Bool {
		return switch (t) {
			case TInt(_), TBool, TString, TParam(_):
				true;
			case TFloat(_), TFn(_, _), TInterface(_, _), TVoid, TError:
				false;
			case TNull(inner):
				isEqTypeDepth(inner, visiting);
			case TAbstract(fullName, params, _):
				var abs = view.getAbstract(fullName);
				if ((fullName == "Int" || fullName == "Bool" || fullName == "StdTypes.Int" || fullName == "StdTypes.Bool")
					&& params.length == 0) {
					true;
				} else if (abs != null && isValueTypeAbstract(abs) && !isFloatRepresentation(abs)) {
					true;
				} else if ((fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray")
					&& params.length == 1) {
					isEqTypeDepth(params[0], visiting);
				} else if (isContentEqSortedTable(fullName)) {
					allSatisfy(params, function(p) return isEqTypeDepth(p, visiting));
				} else {
					false;
				}
			case TEnum(fullName, _):
				var cachedEq:Null<Bool> = getBoolCache(enumEqCache, fullName);
				if (cachedEq != null) {
					cachedEq;
				} else {
					var en = view.getEnum(fullName);
					en != null && enumAllEq(en, visiting);
				}
			case TClass(fullName, params):
				if (fullName == "String") {
					true;
				} else if (fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") {
					params.length == 1 && isEqTypeDepth(params[0], visiting);
				} else if (isContentEqSortedTable(fullName)) {
					allSatisfy(params, function(p) return isEqTypeDepth(p, visiting));
				} else {
					var cls = view.getClass(fullName);
					cls != null
						&& IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)
						&& !isExceptionSubclass(cls)
						&& recordFieldsAllEq(cls, visiting);
				}
			case TTypedef(_, _, _, target):
				isEqTypeDepth(target, visiting);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (!isEqTypeDepth(fields[i].ty, visiting)) {
						return false;
					}
					i = i + 1;
				}
				true;
			case TTypeRef(target):
				isEqTypeDepth(target, visiting);
		};
	}

	function enumAllEq(en:IrEnumDecl, visiting:Array<String>):Bool {
		var key = en.fullName;
		var cached:Null<Bool> = getBoolCache(enumEqCache, key);
		if (cached != null) {
			return cached;
		}
		if (visiting.indexOf(key) >= 0) {
			return true;
		}
		if (visiting.length > 8) {
			return false;
		}
		var wasEmpty = visiting.length == 0;
		visiting.push(key);
		var all = true;
		var ci = 0;
		while (ci < en.ctors.length) {
			var ctor = en.ctors[ci];
			var ai = 0;
			while (ai < ctor.args.length) {
				if (!isEqTypeDepth(ctor.args[ai].ty, visiting)) {
					all = false;
					break;
				}
				ai = ai + 1;
			}
			if (!all) {
				break;
			}
			ci = ci + 1;
		}
		visiting.pop();
		if (!all || wasEmpty) {
			setBoolCache(enumEqCache, key, all);
		}
		return all;
	}

	function recordFieldsAllEq(cls:IrClassDecl, visiting:Array<String>):Bool {
		var key = cls.fullName;
		var cached:Null<Bool> = getBoolCache(recordEqCache, key);
		if (cached != null) {
			return cached;
		}
		if (visiting.indexOf(key) >= 0) {
			return true;
		}
		if (visiting.length > 8) {
			return false;
		}
		var wasEmpty = visiting.length == 0;
		visiting.push(key);
		var all = true;
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!f.isStatic && !isEqTypeDepth(f.ty, visiting)) {
						all = false;
						break;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		visiting.pop();
		if (!all || wasEmpty) {
			setBoolCache(recordEqCache, key, all);
		}
		return all;
	}

	public function isEqTypeFields(fields:Array<IrField>):Bool {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!f.isStatic && !isEqType(f.ty)) {
						return false;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return true;
	}

	public static function isDirectFloatType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TFloat(_): true;
			case TAbstract(fullName, params, _):
				(fullName == "Float" || fullName == "StdTypes.Float") && params.length == 0;
			case _: false;
		};
	}

	public static function isNullableFloatType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TNull(inner): isDirectFloatType(inner);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				isDirectFloatType(params[0]);
			case _: false;
		};
	}

	/**
	 * Canonical Haxe float hash token: +-0.0 map to zero bits, NaN maps to
	 * quiet-NaN bits, and other values keep their IEEE bits.
	 */
	public static function canonicalFloatHashBits(access:String, isRef:Bool):String {
		var cmp = isRef ? "*" + access + " == 0.0" : access + " == 0.0";
		return "(if " + cmp + " { crate::TIQIAN_ZERO_BITS } else if " + access + ".is_nan() { crate::TIQIAN_NAN_BITS } else { " + access + ".to_bits() })";
	}

	public static function hasDirectFloatField(fields:Array<IrField>):Bool {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!f.isStatic && isDirectFloatType(f.ty)) {
						return true;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return false;
	}

	public function isHashTypeWithFloat(t:IrType):Bool {
		return isHashTypeDepthWithFloat(t, [], true);
	}

	function isHashTypeDepthWithFloat(t:IrType, visiting:Array<String>, allowFloatDirect:Bool):Bool {
		return switch (t) {
			case TInt(_), TBool, TString, TParam(_):
				true;
			case TFloat(_):
				allowFloatDirect;
			case TFn(_, _), TInterface(_, _), TVoid, TError:
				false;
			case TNull(inner):
				isHashTypeDepthWithFloat(inner, visiting, allowFloatDirect);
			case TAbstract(fullName, params, _):
				var abs = view.getAbstract(fullName);
				if ((fullName == "Int" || fullName == "Bool" || fullName == "StdTypes.Int" || fullName == "StdTypes.Bool")
					&& params.length == 0) {
					true;
				} else if ((fullName == "Float" || fullName == "StdTypes.Float") && params.length == 0) {
					allowFloatDirect;
				} else if (abs != null && isValueTypeAbstract(abs) && !isFloatRepresentation(abs)) {
					true;
				} else if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isHashTypeDepthWithFloat(params[0], visiting, allowFloatDirect);
				} else if (fullName == "std.ReadOnlyArray" && params.length == 1) {
					isHashTypeDepthWithFloat(params[0], visiting, false);
				} else if (isContentEqSortedTable(fullName)) {
					allSatisfy(params, function(p) return isHashTypeDepthWithFloat(p, visiting, false));
				} else {
					false;
				}
			case TEnum(fullName, _):
				var cachedHwF:Null<Bool> = getBoolCache(enumHashWithFloatCache, "enum:" + fullName + ":1");
				if (cachedHwF != null) {
					cachedHwF;
				} else {
					var en = view.getEnum(fullName);
					en != null && enumAllHash(en, visiting, true, true);
				}
			case TClass(fullName, params):
				if (fullName == "String") {
					true;
				} else if (fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") {
					params.length == 1 && isHashTypeDepthWithFloat(params[0], visiting, false);
				} else if (isContentEqSortedTable(fullName)) {
					allSatisfy(params, function(p) return isHashTypeDepthWithFloat(p, visiting, false));
				} else {
					var cls = view.getClass(fullName);
					cls != null
						&& IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)
						&& !isExceptionSubclass(cls)
						&& recordFieldsAllHashWithFloat(cls, visiting);
				}
			case TTypedef(_, _, _, target):
				isHashTypeDepthWithFloat(target, visiting, allowFloatDirect);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (!isHashTypeDepthWithFloat(fields[i].ty, visiting, allowFloatDirect)) {
						return false;
					}
					i = i + 1;
				}
				true;
			case TTypeRef(target):
				isHashTypeDepthWithFloat(target, visiting, allowFloatDirect);
		};
	}

	function recordFieldsAllHashWithFloat(cls:IrClassDecl, visiting:Array<String>):Bool {
		var key = cls.fullName;
		var cached = getBoolCache(recordHashWithFloatCache, key);
		if (cached != null) {
			return cached;
		}
		if (visiting.indexOf(key) >= 0) {
			return true;
		}
		var wasEmpty = visiting.length == 0;
		visiting.push(key);
		var all = true;
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!f.isStatic && !isHashTypeDepthWithFloat(f.ty, visiting, true)) {
						all = false;
						break;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		visiting.pop();
		if (!all || wasEmpty) {
			setBoolCache(recordHashWithFloatCache, key, all);
		}
		return all;
	}

	public function isHashTypeFieldsWithFloat(fields:Array<IrField>):Bool {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!f.isStatic && !isHashTypeWithFloat(f.ty)) {
						return false;
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		return true;
	}

	static function allSatisfy(params:Array<IrType>, predicate:IrType->Bool):Bool {
		var i = 0;
		while (i < params.length) {
			if (!predicate(params[i])) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function getBoolCache(cache:Array<BoolCacheEntry>, key:String):Null<Bool> {
		var i = 0;
		while (i < cache.length) {
			if (cache[i].key == key) {
				return cache[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	static function setBoolCache(cache:Array<BoolCacheEntry>, key:String, value:Bool):Void {
		var i = 0;
		while (i < cache.length) {
			if (cache[i].key == key) {
				cache[i].value = value;
				return;
			}
			i = i + 1;
		}
		cache.push({key: key, value: value});
	}

	function fail(t:IrType):String {
		ctx.error("type has no Rust lowering in the translatable subset: " + IrTypeUtil.formatCanonical(t));
		return "()";
	}
}

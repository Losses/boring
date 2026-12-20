package swiftcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import haxe.macro.Type.TypedExpr;
import haxe.macro.TypedExprTools;

/**
	Tracks functions whose Array parameters are directly mutated in the function body,
	lowering them to `inout` in Swift declarations and adding `&` at call sites.
**/
class SwiftInoutParams {
	static final mutatingParamNames: Map<String, Map<String, Bool>> = [];
	static final mutatingParamIndices: Map<String, Map<Int, Bool>> = [];

	public static function key(module: String, className: String, fieldName: String): String {
		final mod = module != null && module != "" ? module : className;
		return mod + "::" + className + "." + fieldName;
	}

	public static function hasMutatingParams(module: String, className: String, fieldName: String): Bool {
		return mutatingParamNames.exists(key(module, className, fieldName));
	}

	public static function isMutatingParam(module: String, className: String, fieldName: String, paramName: String, paramIndex: Int = -1): Bool {
		final k = key(module, className, fieldName);
		final nameMap = mutatingParamNames.get(k);
		if(nameMap != null && nameMap.exists(paramName)) {
			return true;
		}
		if(paramIndex >= 0) {
			final indexMap = mutatingParamIndices.get(k);
			if(indexMap != null && indexMap.exists(paramIndex)) {
				return true;
			}
		}
		return false;
	}

	public static function isMutatingCallArg(fn: TypedExpr, argIndex: Int): Bool {
		return switch(stripWrap(fn).expr) {
			case TField(_, FInstance(c, _, cf)) | TField(_, FStatic(c, cf)):
				final cls = c.get();
				final fName = cf.get().name;
				final mod = cls.module != null && cls.module != "" ? cls.module : (cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name);
				final sigArgs = switch(Context.follow(fn.t)) {
					case TFun(args, _): args;
					case _: switch(Context.follow(cf.get().type)) {
						case TFun(args, _): args;
						case _: null;
					};
				};
				final paramName = (sigArgs != null && argIndex >= 0 && argIndex < sigArgs.length) ? sigArgs[argIndex].name : "";
				isMutatingParam(mod, cls.name, fName, paramName, argIndex);
			case _: false;
		};
	}

	public static function collect(mtypes: Array<ModuleType>): Void {
		for(k in mutatingParamNames.keys()) mutatingParamNames.remove(k);
		for(k in mutatingParamIndices.keys()) mutatingParamIndices.remove(k);

		final funcs: Array<{module: String, className: String, fieldName: String, tfunc: TFunc, params: Map<Int, {name: String, index: Int}>}> = [];
		for(mt in mtypes) {
			switch(mt) {
				case TClassDecl(c):
					final cls = c.get();
					final resident = RuntimeResidents.isResident(cls.module);
					if(cls.isExtern || (!resident && !inScope(cls.pos)) || (StringTools.endsWith(cls.name, "_Impl_") && ValueTypeSupport.markedAbstractOfClass(cls) == null)) {
						continue;
					}
					for(field in cls.statics.get()) {
						collectFieldFunc(cls.module, cls.name, field, funcs);
					}
					for(field in cls.fields.get()) {
						collectFieldFunc(cls.module, cls.name, field, funcs);
					}
					final ctor = cls.constructor;
					if(ctor != null) {
						collectFieldFunc(cls.module, cls.name, ctor.get(), funcs);
					}
				case _:
			}
		}

		// Fixed-point loop: propagate direct mutations and transitive inout calls.
		var changed = true;
		while(changed) {
			changed = false;
			for(fnInfo in funcs) {
				final k = key(fnInfo.module, fnInfo.className, fnInfo.fieldName);
				var mutatedNames = mutatingParamNames.get(k);
				var mutatedIndices = mutatingParamIndices.get(k);
				if(mutatedNames == null) mutatedNames = [];
				if(mutatedIndices == null) mutatedIndices = [];
				final before = countKeys(mutatedIndices);
				scanExprForMutations(fnInfo.tfunc.expr, fnInfo.params, mutatedNames, mutatedIndices);
				final after = countKeys(mutatedIndices);
				if(after > 0) {
					mutatingParamNames.set(k, mutatedNames);
					mutatingParamIndices.set(k, mutatedIndices);
				}
				if(after > before) {
					changed = true;
				}
			}
		}
	}

	static function countKeys(m: Map<Int, Bool>): Int {
		var n = 0;
		for(_ in m.keys()) n++;
		return n;
	}

	static function collectFieldFunc(
		module: String,
		className: String,
		field: ClassField,
		out: Array<{module: String, className: String, fieldName: String, tfunc: TFunc, params: Map<Int, {name: String, index: Int}>}>
	): Void {
		switch(field.kind) {
			case FMethod(_):
				final e = field.expr();
				if(e == null) return;
				switch(e.expr) {
					case TFunction(tfunc):
						final params: Map<Int, {name: String, index: Int}> = [];
						var hasParam = false;
						for(i in 0...tfunc.args.length) {
							final arg = tfunc.args[i];
							if(isMutatableValueType(arg.v.t)) {
								params.set(arg.v.id, {name: arg.v.name, index: i});
								hasParam = true;
							}
						}
						if(hasParam) {
							out.push({module: module, className: className, fieldName: field.name, tfunc: tfunc, params: params});
						}
					case _:
				}
			case _:
		}
	}

	static function inScope(pos: haxe.macro.Expr.Position): Bool {
		final file = Context.getPosInfos(pos).file;
		for(root in Intercept.sourceRoots()) {
			final prefix = root.charAt(root.length - 1) == "/" ? root : root + "/";
			if(StringTools.startsWith(file, prefix)
				|| StringTools.startsWith(file, "./" + prefix)
				|| file.indexOf("/" + prefix) >= 0) {
				return true;
			}
		}
		return false;
	}

	public static function isArrayType(t: Type): Bool {
		return switch(Context.follow(t)) {
			case TInst(c, _):
				final cls = c.get();
				final p = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
				p == "Array" || p == "haxe.ds.Array";
			case _: false;
		};
	}

	static function isStringBufType(t: Type): Bool {
		return switch(Context.follow(t)) {
			case TInst(c, _):
				final cls = c.get();
				final p = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
				p == "StringBuf" || p == "std.StringBuf";
			case _: false;
		};
	}

	static function isMapType(t: Type): Bool {
		return switch(Context.follow(t)) {
			case TInst(c, _):
				final cls = c.get();
				final n = cls.name;
				final p = cls.pack.join(".");
				(p == "haxe.ds" && (n == "StringMap" || n == "IntMap" || n == "ObjectMap" || n == "EnumValueMap" || n == "BalancedTree"))
					|| (p == "" && n == "Map");
			case _: false;
		};
	}

	static function isStructTypedefType(t: Type): Bool {
		return switch(t) {
			case TType(ref, _):
				switch(Context.follow(t)) {
					case TAnonymous(_): true;
					case _: false;
				}
			case TAnonymous(_): true;
			case _: false;
		};
	}

	static function isMutatableValueType(t: Type): Bool {
		return isArrayType(t) || isStringBufType(t) || isMapType(t) || isStructTypedefType(t);
	}

	public static function stripWrap(e: TypedExpr): TypedExpr {
		return switch(e.expr) {
			case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): stripWrap(inner);
			case _: e;
		};
	}

	public static function rootLocal(e: TypedExpr): Null<TVar> {
		return switch(stripWrap(e).expr) {
			case TLocal(v): v;
			case TField(subj, _): rootLocal(subj);
			case TArray(arr, _): rootLocal(arr);
			case _: null;
		};
	}

	static function scanExprForMutations(
		e: TypedExpr,
		arrayParams: Map<Int, {name: String, index: Int}>,
		mutatedNames: Map<String, Bool>,
		mutatedIndices: Map<Int, Bool>
	): Void {
		switch(e.expr) {
			case TBinop(OpAssign, t, _) | TBinop(OpAssignOp(_), t, _):
				switch(stripWrap(t).expr) {
					case TArray(arr, _):
						final v = rootLocal(arr);
						if(v != null && arrayParams.exists(v.id)) {
							final info = arrayParams.get(v.id);
							mutatedNames.set(info.name, true);
							mutatedIndices.set(info.index, true);
						}
					case TField(subj, _):
						final v = rootLocal(subj);
						if(v != null && arrayParams.exists(v.id)) {
							final info = arrayParams.get(v.id);
							mutatedNames.set(info.name, true);
							mutatedIndices.set(info.index, true);
						}
					case _:
				}
			case TCall(fn, args):
				for(i in 0...args.length) {
					if(isMutatingCallArg(fn, i)) {
						final v = rootLocal(args[i]);
						if(v != null && arrayParams.exists(v.id)) {
							final info = arrayParams.get(v.id);
							mutatedNames.set(info.name, true);
							mutatedIndices.set(info.index, true);
						}
					}
				}
				switch(stripWrap(fn).expr) {
					case TField(subj, FInstance(_, _, cf)):
						final n = cf.get().name;
						// StringBuf mutates through add/addChar; Array through the
						// element mutators; Map through set/remove/clear.
						final mutates = n == "push" || n == "pop" || n == "shift" || n == "unshift"
							|| n == "splice" || n == "set" || n == "insert" || n == "remove" || n == "clear"
							|| n == "add" || n == "addChar" || n == "append";
						if(mutates) {
							final v = rootLocal(subj);
							if(v != null && arrayParams.exists(v.id)) {
								final info = arrayParams.get(v.id);
								mutatedNames.set(info.name, true);
								mutatedIndices.set(info.index, true);
							}
						}
					case _:
				}
			case _:
		}
		TypedExprTools.iter(e, x -> scanExprForMutations(x, arrayParams, mutatedNames, mutatedIndices));
	}
}
#end

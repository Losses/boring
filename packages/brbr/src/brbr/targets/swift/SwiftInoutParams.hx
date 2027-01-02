package brbr.targets.swift;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;

typedef InoutParamInfo = {
	varId:Int,
	name:String,
	index:Int
}

typedef InoutFuncEntry = {
	key:String,
	names:Array<String>,
	indices:Array<Int>
}

typedef InoutFuncScan = {
	module:String,
	className:String,
	fieldName:String,
	func:IrFunc,
	params:Array<InoutParamInfo>
}

/**
 * Tracks functions whose mutable value parameters (Array, StringBuf, Map,
 * struct typedefs) are directly mutated in the function body, lowering them
 * to `inout` in Swift declarations and adding `&` at call sites.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftInoutParams.hx`:
 * instance-based tables backed by typed Arrays (no mutable static globals,
 * no generic map APIs, no macro APIs).
 */
class SwiftInoutParams {
	static final MUTATING_METHODS:Array<String> = [
		"push",
		"pop",
		"shift",
		"unshift",
		"splice",
		"set",
		"insert",
		"remove",
		"clear",
		"add",
		"addChar",
		"append"
	];

	final entries:Array<InoutFuncEntry>;

	public function new() {
		this.entries = [];
	}

	public function reset():Void {
		while (entries.length > 0) {
			entries.pop();
		}
	}

	public static function key(module:String, className:String, fieldName:String):String {
		var mod = (module != null && module != "") ? module : className;
		return mod + "::" + className + "." + fieldName;
	}

	public function hasMutatingParams(module:String, className:String, fieldName:String):Bool {
		var entry = findEntry(key(module, className, fieldName));
		return entry != null && entry.indices.length > 0;
	}

	public function isMutatingParam(
		module:String,
		className:String,
		fieldName:String,
		paramName:String,
		paramIndex:Int = -1
	):Bool {
		var entry = findEntry(key(module, className, fieldName));
		if (entry == null) {
			return false;
		}
		if (entry.names.indexOf(paramName) >= 0) {
			return true;
		}
		if (paramIndex >= 0 && entry.indices.indexOf(paramIndex) >= 0) {
			return true;
		}
		return false;
	}

	public function isMutatingCallArg(fn:IrExpr, argIndex:Int, symtab:IrSymtab):Bool {
		return switch (stripWrap(fn).kind) {
			case EField(subj, fieldName, isStatic):
				var targetFullName:Null<String> = if (isStatic) {
					switch (subj.kind) {
						case ETypeExpr(fullName): fullName;
						case _:
							switch (IrQueries.follow(subj.ty, symtab)) {
								case TClass(fullName, _) | TInterface(fullName, _): fullName;
								case _: null;
							}
					}
				} else {
					switch (IrQueries.follow(subj.ty, symtab)) {
						case TClass(fullName, _) | TInterface(fullName, _): fullName;
						case _: null;
					}
				};
				if (targetFullName == null) {
					return false;
				}
				var mod = moduleOf(targetFullName);
				var name = shortNameOf(targetFullName);
				var paramName = switch (IrQueries.follow(fn.ty, symtab)) {
					case TFn(args, _) if (argIndex >= 0 && argIndex < args.length): args[argIndex].name;
					case _: "";
				};
				isMutatingParam(mod, name, fieldName, paramName, argIndex);
			case _:
				false;
		};
	}

	public function collect(view:IrView):Void {
		reset();
		var funcs:Array<InoutFuncScan> = [];
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				var decl:IrTypeDecl = mod.decls[di];
				switch (decl) {
					case IDClass(cls):
						if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)
							&& !StringTools.endsWith(cls.name, "_Impl_")) {
							collectClassFuncs(moduleOf(cls.fullName), cls, view.symtab, funcs);
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}

		// Fixed-point loop: propagate direct mutations and transitive inout calls.
		var changed = true;
		while (changed) {
			changed = false;
			var fi = 0;
			while (fi < funcs.length) {
				var info = funcs[fi];
				var k = key(info.module, info.className, info.fieldName);
				var entryIdx = getOrCreateEntryIndex(k);
				var before = entries[entryIdx].indices.length;
				if (info.func.body != null) {
					scanExprForMutations(info.func.body, info.params, entryIdx, view.symtab);
				}
				if (entries[entryIdx].indices.length > before) {
					changed = true;
				}
				fi = fi + 1;
			}
		}
	}

	function collectClassFuncs(moduleName:String, cls:IrClassDecl, symtab:IrSymtab, out:Array<InoutFuncScan>):Void {
		var si = 0;
		while (si < cls.statics.length) {
			collectFieldFunc(moduleName, cls.name, cls.statics[si], symtab, out);
			si = si + 1;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			collectFieldFunc(moduleName, cls.name, cls.fields[fi], symtab, out);
			fi = fi + 1;
		}
		if (cls.ctor != null) {
			collectFieldFunc(moduleName, cls.name, cls.ctor, symtab, out);
		}
	}

	function collectFieldFunc(
		module:String,
		className:String,
		field:IrField,
		symtab:IrSymtab,
		out:Array<InoutFuncScan>
	):Void {
		switch (field.kind) {
			case IFKMethod(func):
				if (func.body == null) {
					return;
				}
				var params:Array<InoutParamInfo> = [];
				var i = 0;
				while (i < func.args.length) {
					var arg = func.args[i];
					if (isMutatableValueType(arg.ty, symtab)) {
						params.push({varId: arg.id, name: arg.name, index: i});
					}
					i = i + 1;
				}
				if (params.length > 0) {
					out.push({
						module: module,
						className: className,
						fieldName: field.name,
						func: func,
						params: params
					});
				}
			case IFKVar(_, _):
		}
	}

	public static function isArrayType(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, _): fullName == "Array" || fullName == "haxe.ds.Array";
			case _: false;
		};
	}

	static function isStringBufType(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, _): fullName == "StringBuf" || fullName == "std.StringBuf";
			case _: false;
		};
	}

	static function isMapType(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, _):
				fullName == "haxe.ds.StringMap"
				|| fullName == "haxe.ds.IntMap"
				|| fullName == "haxe.ds.ObjectMap"
				|| fullName == "haxe.ds.EnumValueMap"
				|| fullName == "haxe.ds.BalancedTree"
				|| fullName == "std.HashMap"
				|| fullName == "HashMap"
				|| fullName == "Map";
			case _: false;
		};
	}

	static function isStructTypedefType(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TAnon(_, _): true;
			case _: false;
		};
	}

	static function isMutatableValueType(t:IrType, symtab:IrSymtab):Bool {
		return isArrayType(t, symtab)
			|| isStringBufType(t, symtab)
			|| isMapType(t, symtab)
			|| isStructTypedefType(t, symtab);
	}

	public static function stripWrap(e:IrExpr):IrExpr {
		return switch (e.kind) {
			case ECast(inner, _, _) | EMeta(_, inner): stripWrap(inner);
			case _: e;
		};
	}

	public static function rootLocal(e:IrExpr):Null<IrVar> {
		return switch (stripWrap(e).kind) {
			case ELocal(v): v;
			case EField(subj, _, _): rootLocal(subj);
			case EArray(arr, _): rootLocal(arr);
			case _: null;
		};
	}

	function scanExprForMutations(
		e:IrExpr,
		params:Array<InoutParamInfo>,
		entryIdx:Int,
		symtab:IrSymtab
	):Void {
		switch (e.kind) {
			case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
				switch (stripWrap(lhs).kind) {
					case EArray(arr, _):
						markIfParam(rootLocal(arr), params, entryIdx);
					case EField(subj, _, _):
						markIfParam(rootLocal(subj), params, entryIdx);
					case _:
				}
				scanExprForMutations(lhs, params, entryIdx, symtab);
				scanExprForMutations(rhs, params, entryIdx, symtab);
			case ECall(fn, args):
				var ai = 0;
				while (ai < args.length) {
					if (isMutatingCallArg(fn, ai, symtab)) {
						markIfParam(rootLocal(args[ai]), params, entryIdx);
					}
					ai = ai + 1;
				}
				switch (stripWrap(fn).kind) {
					case EField(subj, methodName, false):
						if (MUTATING_METHODS.indexOf(methodName) >= 0) {
							markIfParam(rootLocal(subj), params, entryIdx);
						}
					case _:
				}
				scanExprForMutations(fn, params, entryIdx, symtab);
				ai = 0;
				while (ai < args.length) {
					scanExprForMutations(args[ai], params, entryIdx, symtab);
					ai = ai + 1;
				}
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					scanExprForMutations(stmts[i], params, entryIdx, symtab);
					i = i + 1;
				}
			case EVar(_, init):
				if (init != null) {
					scanExprForMutations(init, params, entryIdx, symtab);
				}
			case EIf(cond, thenBranch, elseBranch):
				scanExprForMutations(cond, params, entryIdx, symtab);
				scanExprForMutations(thenBranch, params, entryIdx, symtab);
				if (elseBranch != null) {
					scanExprForMutations(elseBranch, params, entryIdx, symtab);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				scanExprForMutations(startExpr, params, entryIdx, symtab);
				scanExprForMutations(endExpr, params, entryIdx, symtab);
				scanExprForMutations(body, params, entryIdx, symtab);
			case EWhile(cond, body, _):
				scanExprForMutations(cond, params, entryIdx, symtab);
				scanExprForMutations(body, params, entryIdx, symtab);
			case ESwitch(subject, cases, defaultBody, _):
				scanExprForMutations(subject, params, entryIdx, symtab);
				var ci = 0;
				while (ci < cases.length) {
					var vi = 0;
					while (vi < cases[ci].values.length) {
						scanExprForMutations(cases[ci].values[vi], params, entryIdx, symtab);
						vi = vi + 1;
					}
					scanExprForMutations(cases[ci].body, params, entryIdx, symtab);
					ci = ci + 1;
				}
				if (defaultBody != null) {
					scanExprForMutations(defaultBody, params, entryIdx, symtab);
				}
			case ETry(body, catches):
				scanExprForMutations(body, params, entryIdx, symtab);
				var ci = 0;
				while (ci < catches.length) {
					scanExprForMutations(catches[ci].body, params, entryIdx, symtab);
					ci = ci + 1;
				}
			case EReturn(value):
				if (value != null) {
					scanExprForMutations(value, params, entryIdx, symtab);
				}
			case EThrow(value):
				scanExprForMutations(value, params, entryIdx, symtab);
			case EBinOp(_, lhs, rhs):
				scanExprForMutations(lhs, params, entryIdx, symtab);
				scanExprForMutations(rhs, params, entryIdx, symtab);
			case EUnOp(_, _, operand):
				scanExprForMutations(operand, params, entryIdx, symtab);
			case EArray(target, index):
				scanExprForMutations(target, params, entryIdx, symtab);
				scanExprForMutations(index, params, entryIdx, symtab);
			case EField(target, _, _):
				scanExprForMutations(target, params, entryIdx, symtab);
			case ECast(inner, _, _) | EMeta(_, inner):
				scanExprForMutations(inner, params, entryIdx, symtab);
			case EArrayDecl(elements):
				var i = 0;
				while (i < elements.length) {
					scanExprForMutations(elements[i], params, entryIdx, symtab);
					i = i + 1;
				}
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					scanExprForMutations(fields[i].expr, params, entryIdx, symtab);
					i = i + 1;
				}
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					scanExprForMutations(args[i], params, entryIdx, symtab);
					i = i + 1;
				}
			case EFunction(_):
				// Do not propagate mutations inside nested closures to the enclosing function's inout params;
				// Swift forbids escaping closures from capturing `inout` parameters.
			case EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				scanExprForMutations(inner, params, entryIdx, symtab);
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
		}
	}

	function markIfParam(v:Null<IrVar>, params:Array<InoutParamInfo>, entryIdx:Int):Void {
		if (v == null) {
			return;
		}
		var i = 0;
		while (i < params.length) {
			if (params[i].varId == v.id) {
				if (entries[entryIdx].names.indexOf(params[i].name) < 0) {
					entries[entryIdx].names.push(params[i].name);
				}
				if (entries[entryIdx].indices.indexOf(params[i].index) < 0) {
					entries[entryIdx].indices.push(params[i].index);
				}
				return;
			}
			i = i + 1;
		}
	}

	function findEntry(k:String):Null<InoutFuncEntry> {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].key == k) {
				return entries[i];
			}
			i = i + 1;
		}
		return null;
	}

	function getOrCreateEntryIndex(k:String):Int {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].key == k) {
				return i;
			}
			i = i + 1;
		}
		var idx = entries.length;
		entries.push({key: k, names: [], indices: []});
		return idx;
	}

	static function moduleOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(0, dot);
	}

	static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}
}

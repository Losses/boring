package brbr.targets.ts;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrModule.IrModule;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;

typedef StringBufParamInfo = {
	id:Int,
	name:String,
	index:Int
}

typedef MutatedStringBufEntry = {
	key:String,
	paramNames:Array<String>,
	paramIndices:Array<Int>
}

/**
 * Tracks functions whose StringBuf parameters are mutated in the function
 * body. The TypeScript target erases std.StringBuf to `string[]` (mutable
 * buffer) and threads mutated StringBuf parameters back through the return
 * value so callers reassign the argument (`out = appendJsonString(out, v)`).
 *
 * Uses plain Arrays in place of haxe.ds.Map and direct IrExpr recursion
 * in place of TypedExprTools.iter.
 */
class TsStringBufParams {
	final entries:Array<MutatedStringBufEntry>;

	public function new() {
		this.entries = [];
	}

	public function reset():Void {
		while (entries.length > 0) {
			entries.pop();
		}
	}

	public static function key(module:String, className:String, fieldName:String):String {
		var mod = module != null && module != "" ? module : className;
		return mod + "::" + className + "." + fieldName;
	}

	public function hasMutatedStringBufParam(module:String, className:String, fieldName:String):Bool {
		return findEntry(key(module, className, fieldName)) != null;
	}

	public function isMutatedStringBufParam(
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
		if (entry.paramNames.indexOf(paramName) >= 0) {
			return true;
		}
		if (paramIndex >= 0 && entry.paramIndices.indexOf(paramIndex) >= 0) {
			return true;
		}
		return false;
	}

	public function collect(modules:Array<IrModule>, view:IrView, ctx:CompileContext):Void {
		reset();
		var mi = 0;
		while (mi < modules.length) {
			var mod = modules[mi];
			var resident = TsImports.isResidentModule(mod.name);
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						var pos = view.getPosInfos(cls.span);
						if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)
							&& (resident || PolicyQueries.inSourceScope(pos.file, ctx.target.sourceRoots))) {
							scanClass(mod.name, cls, view.symtab);
						}
					case IDInterface(_), IDEnum(_), IDAbstract(_), IDTypedef(_):
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	function scanClass(moduleName:String, cls:IrClassDecl, symtab:IrSymtab):Void {
		var si = 0;
		while (si < cls.statics.length) {
			scanField(moduleName, cls, cls.statics[si], symtab);
			si = si + 1;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			scanField(moduleName, cls, cls.fields[fi], symtab);
			fi = fi + 1;
		}
		if (cls.ctor != null) {
			scanField(moduleName, cls, cls.ctor, symtab);
		}
	}

	public static function isStringBufType(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, _):
				fullName == "std.StringBuf" || fullName == "StringBuf";
			case _:
				false;
		};
	}

	function scanField(moduleName:String, cls:IrClassDecl, field:IrField, symtab:IrSymtab):Void {
		switch (field.kind) {
			case IFKMethod(func):
				if (func.body == null) {
					return;
				}
				var bufParams:Array<StringBufParamInfo> = [];
				var i = 0;
				while (i < func.args.length) {
					var arg = func.args[i];
					if (isStringBufType(arg.ty, symtab)) {
						bufParams.push({id: arg.id, name: arg.name, index: i});
					}
					i = i + 1;
				}
				if (bufParams.length == 0) {
					return;
				}
				var mutatedNames:Array<String> = [];
				var mutatedIndices:Array<Int> = [];
				scanExprForMutations(func.body, cls, bufParams, mutatedNames, mutatedIndices, symtab);
				if (mutatedNames.length > 0) {
					entries.push({
						key: key(moduleName, cls.name, field.name),
						paramNames: mutatedNames,
						paramIndices: mutatedIndices
					});
				}
			case IFKVar(_, _):
		}
	}

	static function stripWrap(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case ECast(inner, _, _): cur = inner;
				case EMeta(_, inner): cur = inner;
				case _: return cur;
			}
		}
	}

	static function rootIsParam(e:IrExpr, bufParams:Array<StringBufParamInfo>):Null<StringBufParamInfo> {
		return switch (stripWrap(e).kind) {
			case ELocal(v): findParamById(bufParams, v.id);
			case EField(subj, _, _): rootIsParam(subj, bufParams);
			case EArray(subj, _): rootIsParam(subj, bufParams);
			case _: null;
		};
	}

	static function findParamById(bufParams:Array<StringBufParamInfo>, id:Int):Null<StringBufParamInfo> {
		var i = 0;
		while (i < bufParams.length) {
			if (bufParams[i].id == id) {
				return bufParams[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function recordMutation(
		info:StringBufParamInfo,
		mutatedNames:Array<String>,
		mutatedIndices:Array<Int>
	):Void {
		if (mutatedNames.indexOf(info.name) < 0) {
			mutatedNames.push(info.name);
		}
		if (mutatedIndices.indexOf(info.index) < 0) {
			mutatedIndices.push(info.index);
		}
	}

	static function scanExprForMutations(
		e:IrExpr,
		enclosingClass:IrClassDecl,
		bufParams:Array<StringBufParamInfo>,
		mutatedNames:Array<String>,
		mutatedIndices:Array<Int>,
		symtab:IrSymtab
	):Void {
		switch (e.kind) {
			case EBinOp(BOAssign, target, _) | EBinOp(BOAssignOp(_), target, _):
				var info = rootIsParam(target, bufParams);
				if (info != null) {
					recordMutation(info, mutatedNames, mutatedIndices);
				}
			case ECall(fn, args):
				switch (stripWrap(fn).kind) {
					case EField(subj, fieldName, isStatic):
						if (!isStatic && (fieldName == "add" || fieldName == "addChar")) {
							var info = rootIsParam(subj, bufParams);
							if (info != null) {
								recordMutation(info, mutatedNames, mutatedIndices);
							}
						}
						// If calling a known helper that mutates a StringBuf arg,
						// propagate the mutation to the caller's parameter.
						var calleeField = resolveCalleeField(subj, fieldName, isStatic, enclosingClass, symtab);
						if (calleeField != null) {
							switch (calleeField.kind) {
								case IFKMethod(calleeFunc) if (calleeFunc.body != null):
									var ai = 0;
									while (ai < args.length && ai < calleeFunc.args.length) {
										var info = rootIsParam(args[ai], bufParams);
										var p = calleeFunc.args[ai];
										if (info != null && isStringBufType(p.ty, symtab)) {
											if (calleeMutatesStringBuf(calleeFunc.body, p.name)) {
												recordMutation(info, mutatedNames, mutatedIndices);
											}
										}
										ai = ai + 1;
									}
								case _:
							}
						}
					case _:
				}
			case _:
		}
		walkChildren(e, child -> scanExprForMutations(child, enclosingClass, bufParams, mutatedNames, mutatedIndices, symtab));
	}

	static function resolveCalleeField(
		subj:IrExpr,
		fieldName:String,
		isStatic:Bool,
		enclosingClass:IrClassDecl,
		symtab:IrSymtab
	):Null<IrField> {
		var targetClass:Null<IrClassDecl> = null;
		if (isStatic) {
			switch (stripWrap(subj).kind) {
				case ETypeExpr(fullName):
					targetClass = symtab.findClass(fullName);
				case _:
			}
		} else {
			switch (IrQueries.follow(subj.ty, symtab)) {
				case TClass(fullName, _) | TInterface(fullName, _):
					targetClass = symtab.findClass(fullName);
				case _:
					targetClass = enclosingClass;
			}
		}
		if (targetClass == null) {
			return null;
		}
		var list = isStatic ? targetClass.statics : targetClass.fields;
		var i = 0;
		while (i < list.length) {
			if (list[i].name == fieldName) {
				return list[i];
			}
			i = i + 1;
		}
		return null;
	}

	/** Whether a callee body mutates a StringBuf parameter by name. */
	static function calleeMutatesStringBuf(body:IrExpr, paramName:String):Bool {
		var found = false;
		function root(x:IrExpr):Bool {
			return switch (stripWrap(x).kind) {
				case ELocal(v): v.name == paramName;
				case EField(s, _, _): root(s);
				case EArray(s, _): root(s);
				case _: false;
			};
		}
		function walk(x:IrExpr):Void {
			if (found) {
				return;
			}
			switch (x.kind) {
				case EBinOp(BOAssign, t, _) | EBinOp(BOAssignOp(_), t, _):
					if (root(t)) {
						found = true;
					}
				case ECall(fn, _):
					switch (stripWrap(fn).kind) {
						case EField(s, fieldName, false) if (root(s) && (fieldName == "add" || fieldName == "addChar")):
							found = true;
						case _:
					}
				case _:
			}
			if (!found) {
				walkChildren(x, walk);
			}
		}
		walk(body);
		return found;
	}

	static function walkChildren(e:IrExpr, visit:IrExpr->Void):Void {
		switch (e.kind) {
			case EConst(_), ELocal(_), ETypeExpr(_), EBreak, EContinue:
			case EArray(target, index):
				visit(target);
				visit(index);
			case EBinOp(_, lhs, rhs):
				visit(lhs);
				visit(rhs);
			case EUnOp(_, _, operand):
				visit(operand);
			case EField(target, _, _):
				visit(target);
			case ECall(callee, args):
				visit(callee);
				visitAll(args, visit);
			case ENew(_, _, args):
				visitAll(args, visit);
			case EFunction(func):
				if (func.body != null) {
					visit(func.body);
				}
			case EVar(_, init):
				if (init != null) {
					visit(init);
				}
			case EBlock(stmts):
				visitAll(stmts, visit);
			case EIf(cond, thenBranch, elseBranch):
				visit(cond);
				visit(thenBranch);
				if (elseBranch != null) {
					visit(elseBranch);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				visit(startExpr);
				visit(endExpr);
				visit(body);
			case EWhile(cond, body, _):
				visit(cond);
				visit(body);
			case ESwitch(subject, cases, defaultBody, _):
				visit(subject);
				var ci = 0;
				while (ci < cases.length) {
					visitAll(cases[ci].values, visit);
					visit(cases[ci].body);
					ci = ci + 1;
				}
				if (defaultBody != null) {
					visit(defaultBody);
				}
			case ETry(body, catches):
				visit(body);
				var ki = 0;
				while (ki < catches.length) {
					visit(catches[ki].body);
					ki = ki + 1;
				}
			case EReturn(value):
				if (value != null) {
					visit(value);
				}
			case EThrow(value):
				visit(value);
			case ECast(inner, _, _):
				visit(inner);
			case EArrayDecl(elements):
				visitAll(elements, visit);
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					visit(fields[fi].expr);
					fi = fi + 1;
				}
			case EMeta(_, inner):
				visit(inner);
			case EEnumIndex(inner):
				visit(inner);
			case EEnumParameter(inner, _, _, _):
				visit(inner);
		}
	}

	static function visitAll(items:Array<IrExpr>, visit:IrExpr->Void):Void {
		var i = 0;
		while (i < items.length) {
			visit(items[i]);
			i = i + 1;
		}
	}

	function findEntry(k:String):Null<MutatedStringBufEntry> {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].key == k) {
				return entries[i];
			}
			i = i + 1;
		}
		return null;
	}
}

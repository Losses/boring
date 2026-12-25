package bir.analysis;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrUnOp;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.OwnershipKind;

typedef BoolEntry = {
	key:String,
	value:Bool
}

typedef IntArrayEntry = {
	key:String,
	value:Array<Int>
}

typedef FieldExprEntry = {
	key:String,
	expr:Null<IrExpr>
}

typedef MethodRef = {
	final key:String;
	final cls:Null<IrClassDecl>;
	final cf:IrField;
	final isStatic:Bool;
};

typedef ForwardedArgEdge = {
	final calleeRefId:Int;
	final calleeParamName:String;
	final isArrayOrMutRef:Bool;
};

typedef ForwardedArgListEntry = {
	key:String,
	edges:Array<ForwardedArgEdge>
}

typedef StructForwardEdge = {
	final calleeCls:IrClassDecl;
	final calleeField:IrField;
	final calleeIsStatic:Bool;
	final calleeParamName:String;
	final calleeParamType:IrType;
};

typedef StructForwardListEntry = {
	key:String,
	edges:Array<StructForwardEdge>
}

typedef MethodMutationFacts = {
	final mutatedParams:Array<String>;
	final forwardedEdges:Array<ForwardedArgListEntry>;
	final selfMutated:Bool;
	final selfCallEdges:Array<Int>;
};

typedef MutationFactsEntry = {
	key:String,
	facts:MethodMutationFacts
}

typedef StructParamScan = {
	final escaped:Array<String>;
	final forwardEdges:Array<StructForwardListEntry>;
};

typedef StructParamScanEntry = {
	key:String,
	scan:StructParamScan
}

typedef ResolvedFieldTargetMeta = {
	final cfName:String;
	final isFnKind:Bool;
	final methodKey:String;
	final ifaceKey:String;
	final refId:Int;
	final calleeParams:Null<Array<IrFnArg>>;
};

typedef ResolvedFieldTargetMetaEntry = {
	key:String,
	meta:Null<ResolvedFieldTargetMeta>
}

typedef OwnershipSummaryTarget = {
	final cls:Null<IrClassDecl>;
	final cf:IrField;
	final isStatic:Bool;
};

typedef ParamOwnershipSummary = {
	final name:String;
	final index:Int;
	final containsCowContainer:Bool;
	final nonEscapingMut:Bool;
	final ownership:OwnershipKind;
	final mutated:Bool;
	final escapes:Bool;
};

typedef ReturnOwnershipSummary = {
	final containsCowContainer:Bool;
	final returnsParamIndices:Array<Int>;
};

typedef FunctionOwnershipSummary = {
	final methodKey:String;
	final params:Array<ParamOwnershipSummary>;
	final ret:ReturnOwnershipSummary;
	final selfMutated:Bool;
	final converged:Bool;
	final iterations:Int;
};

typedef ParamForwardCallEdge = {
	final callerParamIdx:Int;
	final calleeIdx:Int;
	final calleeKey:String;
	final calleeParamIdx:Int;
};

/**
 * Hooks supplied by target adapters (such as Rust backend or Beep Typer)
 * so `bir.analysis.OwnershipSummary` stays target-neutral with zero
 * dependencies on `brbr.*` or `beep.*`.
 */
typedef OwnershipSummaryHooks = {
	function isMutableRefParamType(ty:IrType):Bool;
	function isStructRefCandidateType(ty:IrType):Bool;
	function isNullArrayParamType(ty:IrType):Bool;
	function usesHandleIdentity(cls:IrClassDecl):Bool;
	function isVirtualOrInterfaceMethod(cls:IrClassDecl, cf:IrField, isStatic:Bool):Bool;
	function isMutatingTraitMethod(key:String):Bool;
	function isExternField(cf:IrField):Bool;
	function interfaceMethodKey(ifaceMod:String, clsName:String, fieldName:String):String;
}

/**
 * Centralized, memoized, instance-based ownership and mutability pre-analysis
 * over pure BIR (`bir.IrAst`, `bir.IrTypes`, `bir.IrModule.IrSymtab`).
 *
 * Shared by Beep Standalone Typer and the Rust backend adapter
 * (`brbr.targets.rust.RustOwnershipSummary`).
 *
 * All caches are instance fields using typed `Array` tables (zero mutable
 * static globals).
 */
class OwnershipSummary {
	final symtab:IrSymtab;
	final hooks:OwnershipSummaryHooks;

	var fieldExprCache:Array<FieldExprEntry>;
	var fieldExprByFieldCache:Array<FieldExprEntry>;
	var mutationFactsCache:Array<MutationFactsEntry>;
	var fieldTargetMetaCache:Array<ResolvedFieldTargetMetaEntry>;
	var fieldWritesReceiverCache:Array<BoolEntry>;
	var argIsMutatedCache:Array<BoolEntry>;
	var readOnlyNullArrayCache:Array<BoolEntry>;
	var readOnlyStructParamCache:Array<BoolEntry>;
	var structParamScanCache:Array<StructParamScanEntry>;
	var mutableParamPositionsCache:Array<IntArrayEntry>;
	var optVecRefParamPositionsCache:Array<IntArrayEntry>;
	var structRefParamPositionsCache:Array<IntArrayEntry>;
	var readOnlyArraySliceCache:Array<BoolEntry>;
	var escapingReadOnlyArrayCache:Array<BoolEntry>;
	var escapingReadOnlyArrayPositionsCache:Array<IntArrayEntry>;
	var tornOffMethods:Array<String>;

	var receiverMutationVisiting:Array<String>;
	var argMutationVisiting:Array<String>;
	var methodRefKeys:Array<String>;
	var methodRefs:Array<MethodRef>;
	var tornOffScanned:Bool;

	public function new(symtab:IrSymtab, hooks:OwnershipSummaryHooks) {
		this.symtab = symtab;
		this.hooks = hooks;
		this.fieldExprCache = [];
		this.fieldExprByFieldCache = [];
		this.mutationFactsCache = [];
		this.fieldTargetMetaCache = [];
		this.fieldWritesReceiverCache = [];
		this.argIsMutatedCache = [];
		this.readOnlyNullArrayCache = [];
		this.readOnlyStructParamCache = [];
		this.structParamScanCache = [];
		this.mutableParamPositionsCache = [];
		this.optVecRefParamPositionsCache = [];
		this.structRefParamPositionsCache = [];
		this.readOnlyArraySliceCache = [];
		this.escapingReadOnlyArrayCache = [];
		this.escapingReadOnlyArrayPositionsCache = [];
		this.tornOffMethods = [];
		this.receiverMutationVisiting = [];
		this.argMutationVisiting = [];
		this.methodRefKeys = [];
		this.methodRefs = [];
		this.tornOffScanned = false;
	}

	public function reset():Void {
		fieldExprCache = [];
		fieldExprByFieldCache = [];
		mutationFactsCache = [];
		fieldTargetMetaCache = [];
		fieldWritesReceiverCache = [];
		argIsMutatedCache = [];
		readOnlyNullArrayCache = [];
		readOnlyStructParamCache = [];
		structParamScanCache = [];
		mutableParamPositionsCache = [];
		optVecRefParamPositionsCache = [];
		structRefParamPositionsCache = [];
		readOnlyArraySliceCache = [];
		escapingReadOnlyArrayCache = [];
		escapingReadOnlyArrayPositionsCache = [];
		tornOffMethods = [];
		receiverMutationVisiting = [];
		argMutationVisiting = [];
		methodRefKeys = [];
		methodRefs = [];
		tornOffScanned = false;
	}

	public function invalidateParamCaches():Void {
		mutationFactsCache = [];
		argIsMutatedCache = [];
		readOnlyNullArrayCache = [];
		readOnlyStructParamCache = [];
		structParamScanCache = [];
		mutableParamPositionsCache = [];
		optVecRefParamPositionsCache = [];
		structRefParamPositionsCache = [];
		readOnlyArraySliceCache = [];
		escapingReadOnlyArrayCache = [];
		escapingReadOnlyArrayPositionsCache = [];
		argMutationVisiting = [];
	}

	public static inline function methodKey(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):String {
		final clsKey = cls != null ? cls.fullName : "";
		return (isStatic ? "S:" : "I:") + clsKey + "::" + cf.name;
	}

	static inline function fieldPosKey(cf:IrField):String {
		return cf.name + "@" + cf.span.fileIdx + ":" + cf.span.start + "-" + cf.span.end;
	}

	static inline function bodyKey(body:IrExpr):String {
		return body.span.fileIdx + ":" + body.span.start + "-" + body.span.end;
	}

	static function lookupBool(table:Array<BoolEntry>, key:String):Null<Bool> {
		for (entry in table) {
			if (entry.key == key) {
				return entry.value;
			}
		}
		return null;
	}

	static function storeBool(table:Array<BoolEntry>, key:String, value:Bool):Void {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				table[i].value = value;
				return;
			}
			i = i + 1;
		}
		table.push({key: key, value: value});
	}

	static function lookupIntArray(table:Array<IntArrayEntry>, key:String):Null<Array<Int>> {
		for (entry in table) {
			if (entry.key == key) {
				return entry.value;
			}
		}
		return null;
	}

	static function storeIntArray(table:Array<IntArrayEntry>, key:String, value:Array<Int>):Void {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				table[i].value = value;
				return;
			}
			i = i + 1;
		}
		table.push({key: key, value: value});
	}

	static function addUnique(table:Array<String>, value:String):Void {
		if (table.indexOf(value) < 0) {
			table.push(value);
		}
	}

	static function addUniqueInt(table:Array<Int>, value:Int):Void {
		if (table.indexOf(value) < 0) {
			table.push(value);
		}
	}

	static function iterChildren(e:IrExpr, fn:IrExpr->Void):Void {
		switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
			case EArray(target, index):
				fn(target);
				fn(index);
			case EBinOp(_, lhs, rhs):
				fn(lhs);
				fn(rhs);
			case EUnOp(_, _, operand):
				fn(operand);
			case EField(target, _, _):
				fn(target);
			case ECall(callee, args):
				fn(callee);
				for (a in args) {
					fn(a);
				}
			case ENew(_, _, args):
				for (a in args) {
					fn(a);
				}
			case EFunction(func):
				if (func.body != null) {
					fn(func.body);
				}
			case EVar(_, init):
				if (init != null) {
					fn(init);
				}
			case EBlock(stmts):
				for (s in stmts) {
					fn(s);
				}
			case EIf(cond, thenBranch, elseBranch):
				fn(cond);
				fn(thenBranch);
				if (elseBranch != null) {
					fn(elseBranch);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				fn(startExpr);
				fn(endExpr);
				fn(body);
			case EWhile(cond, body, _):
				fn(cond);
				fn(body);
			case ESwitch(subject, cases, defaultBody, _):
				fn(subject);
				for (c in cases) {
					for (v in c.values) {
						fn(v);
					}
					fn(c.body);
				}
				if (defaultBody != null) {
					fn(defaultBody);
				}
			case ETry(body, catches):
				fn(body);
				for (c in catches) {
					fn(c.body);
				}
			case EReturn(value):
				if (value != null) {
					fn(value);
				}
			case EThrow(value):
				fn(value);
			case ECast(expr, _, _):
				fn(expr);
			case EArrayDecl(elements):
				for (el in elements) {
					fn(el);
				}
			case EObjectDecl(_, fields):
				for (f in fields) {
					fn(f.expr);
				}
			case EMeta(_, inner):
				fn(inner);
			case EEnumIndex(expr):
				fn(expr);
			case EEnumParameter(expr, _, _, _):
				fn(expr);
		}
	}

	static function fieldBodyOf(cf:IrField):Null<IrExpr> {
		return switch (cf.kind) {
			case IFKMethod(func): func.body;
			case IFKVar(_, _): cf.init;
		};
	}

	static function isFunctionKind(kind:IrFieldKind):Bool {
		return switch (kind) {
			case IFKMethod(_): true;
			case _: false;
		};
	}

	static function stripDecorations(e:IrExpr):IrExpr {
		var cur = e;
		while (cur != null) {
			switch (cur.kind) {
				case EMeta(_, inner):
					cur = inner;
				case _:
					return cur;
			}
		}
		return e;
	}

	static function rootLocalName(e:IrExpr):Null<String> {
		return switch (e.kind) {
			case ELocal(v): v.name;
			case EField(s, _, _): rootLocalName(s);
			case EArray(s, _): rootLocalName(s);
			case EMeta(_, s): rootLocalName(s);
			case _: null;
		};
	}

	static function ownFieldRoot(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICThis): true;
			case EField(subj, _, _): ownFieldRoot(subj);
			case EArray(subj, _): ownFieldRoot(subj);
			case EMeta(_, subj): ownFieldRoot(subj);
			case _: false;
		};
	}

	static function findInstanceField(cls:IrClassDecl, name:String):Null<IrField> {
		for (f in cls.fields) {
			if (f.name == name) {
				return f;
			}
		}
		return null;
	}

	static function findStaticField(cls:IrClassDecl, name:String):Null<IrField> {
		for (f in cls.statics) {
			if (f.name == name) {
				return f;
			}
		}
		return null;
	}

	function resolveFieldTarget(target:IrExpr, fieldName:String, isStatic:Bool):Null<{cls:IrClassDecl, cf:IrField}> {
		final node = stripDecorations(target);
		if (isStatic) {
			final clsName = switch (node.kind) {
				case ETypeExpr(name): name;
				case _: null;
			};
			if (clsName == null) {
				return null;
			}
			final cls = symtab.findClass(clsName);
			if (cls == null) {
				return null;
			}
			final cf = findStaticField(cls, fieldName);
			return cf == null ? null : {cls: cls, cf: cf};
		}
		final clsName = switch (IrQueries.follow(target.ty, symtab)) {
			case TClass(fullName, _): fullName;
			case TInterface(fullName, _): fullName;
			case _: null;
		};
		if (clsName == null) {
			return null;
		}
		final cls = symtab.findClass(clsName);
		if (cls == null) {
			return null;
		}
		final cf = findInstanceField(cls, fieldName);
		return cf == null ? null : {cls: cls, cf: cf};
	}

	function resolveFieldTargetMeta(target:IrExpr, fieldName:String, isStatic:Bool):Null<ResolvedFieldTargetMeta> {
		final clsName:Null<String> = if (isStatic) {
			switch (stripDecorations(target).kind) {
				case ETypeExpr(name): name;
				case _: null;
			}
		} else {
			switch (IrQueries.follow(target.ty, symtab)) {
				case TClass(fullName, _): fullName;
				case TInterface(fullName, _): fullName;
				case _: null;
			}
		};
		if (clsName == null) {
			return null;
		}
		final cacheKey = clsName + "|" + fieldName + "|" + (isStatic ? "S" : "I");
		var ci = 0;
		while (ci < fieldTargetMetaCache.length) {
			if (fieldTargetMetaCache[ci].key == cacheKey) {
				return fieldTargetMetaCache[ci].meta;
			}
			ci = ci + 1;
		}
		final cls = symtab.findClass(clsName);
		if (cls == null) {
			fieldTargetMetaCache.push({key: cacheKey, meta: null});
			return null;
		}
		final cf = isStatic ? findStaticField(cls, fieldName) : findInstanceField(cls, fieldName);
		if (cf == null) {
			fieldTargetMetaCache.push({key: cacheKey, meta: null});
			return null;
		}
		final ifaceMod = cls.pack.length > 0 ? cls.pack.join(".") + "." + cls.name : cls.name;
		final meta:ResolvedFieldTargetMeta = {
			cfName: cf.name,
			isFnKind: isFunctionKind(cf.kind),
			methodKey: methodKey(cls, cf, isStatic),
			ifaceKey: hooks.interfaceMethodKey(ifaceMod, cls.name, cf.name),
			refId: internMethodRef(cls, cf, isStatic),
			calleeParams: funcParamsOf(cf, symtab)
		};
		fieldTargetMetaCache.push({key: cacheKey, meta: meta});
		return meta;
	}

	static function funcParamsOf(cf:IrField, symtab:IrSymtab):Null<Array<IrFnArg>> {
		return switch (IrQueries.follow(cf.ty, symtab)) {
			case TFn(args, _): args;
			case _:
				switch (cf.kind) {
					case IFKMethod(func):
						final out:Array<IrFnArg> = [];
						for (a in func.args) {
							out.push({name: a.name, ty: a.ty, isOptional: false});
						}
						out;
					case _: null;
				}
		};
	}

	static function funcRetOf(cf:IrField, symtab:IrSymtab):IrType {
		return switch (IrQueries.follow(cf.ty, symtab)) {
			case TFn(_, ret): ret;
			case _:
				switch (cf.kind) {
					case IFKMethod(func): func.retTy;
					case IFKVar(_, _): cf.ty;
				}
		};
	}

	public function fieldExpr(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Null<IrExpr> {
		if (cls != null) {
			final key = methodKey(cls, cf, isStatic);
			for (entry in fieldExprCache) {
				if (entry.key == key) {
					return entry.expr;
				}
			}
			final e = fieldBodyOf(cf);
			fieldExprCache.push({key: key, expr: e});
			return e;
		}
		final fkey = fieldPosKey(cf);
		for (entry in fieldExprByFieldCache) {
			if (entry.key == fkey) {
				return entry.expr;
			}
		}
		final e = fieldBodyOf(cf);
		fieldExprByFieldCache.push({key: fkey, expr: e});
		return e;
	}

	public function isTornOff(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Bool {
		if (!tornOffScanned || cls == null) {
			return false;
		}
		return tornOffMethods.indexOf(methodKey(cls, cf, isStatic)) >= 0;
	}

	public function scanTornOffFunctions(classes:Array<IrClassDecl>):Void {
		tornOffScanned = true;
		function walk(e:IrExpr):Void {
			switch (e.kind) {
				case ECall(target, args):
					final stripped = stripDecorations(target);
					switch (stripped.kind) {
						case EField(subj, _, _):
							walk(subj);
						case _:
							walk(target);
					}
					for (a in args) {
						walk(a);
					}
					return;
				case EField(subj, fieldName, isStatic):
					final resolved = resolveFieldTargetMeta(subj, fieldName, isStatic);
					if (resolved != null && resolved.isFnKind) {
						addUnique(tornOffMethods, resolved.methodKey);
					}
					walk(subj);
					return;
				case _:
			}
			iterChildren(e, walk);
		}
		for (cls in classes) {
			if ((cls.metaFlags & DeclMetaFlags.EXTERN) != 0 || (cls.metaFlags & DeclMetaFlags.INTERFACE) != 0) {
				continue;
			}
			for (cf in cls.statics) {
				final b = fieldExpr(cls, cf, true);
				if (b != null) {
					walk(b);
				}
			}
			for (cf in cls.fields) {
				final b = fieldExpr(cls, cf, false);
				if (b != null) {
					walk(b);
				}
			}
			if (cls.ctor != null) {
				final b = fieldExpr(cls, cls.ctor, false);
				if (b != null) {
					walk(b);
				}
			}
		}
	}

	static function isKnownMutatingMethodName(name:String):Bool {
		return switch (name) {
			case "push" | "insert" | "pop" | "shift" | "unshift" | "remove" | "removeAt" | "splice" | "resize" | "clear" | "reverse" | "sort" | "set" | "put" | "update" | "add" | "addByte" | "addChar" | "blit" | "fill": true;
			case _: false;
		};
	}

	static function isKnownReceiverMutatorName(name:String):Bool {
		return switch (name) {
			case "addByte" | "add" | "addChar" | "set" | "blit" | "fill" | "put" | "update" | "writeU16" | "writeU32" | "writeF64" | "writeF32" | "writeF16" | "writeAscii": true;
			case "push" | "insert" | "pop" | "shift" | "unshift" | "remove" | "removeAt" | "splice" | "resize" | "clear" | "reverse" | "sort" | "finish" | "getBytes": true;
			case _: false;
		};
	}

	function isArrayOrMutRefType(t:IrType):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, _):
				fullName == "Array" || fullName == "std.Array" || hooks.isMutableRefParamType(t);
			case TAnon(_, _):
				hooks.isMutableRefParamType(t);
			case _: false;
		};
	}

	static function getForwardedEdges(list:Array<ForwardedArgListEntry>, paramName:String):Null<Array<ForwardedArgEdge>> {
		for (entry in list) {
			if (entry.key == paramName) {
				return entry.edges;
			}
		}
		return null;
	}

	function internMethodRef(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Int {
		final key = cls != null ? methodKey(cls, cf, isStatic) : fieldPosKey(cf);
		final idx = methodRefKeys.indexOf(key);
		if (idx >= 0) {
			return idx;
		}
		final id = methodRefs.length;
		methodRefKeys.push(key);
		methodRefs.push({key: key, cls: cls, cf: cf, isStatic: isStatic});
		return id;
	}

	static function sameForwardedEdge(a:ForwardedArgEdge, b:ForwardedArgEdge):Bool {
		return a.calleeRefId == b.calleeRefId
			&& a.calleeParamName == b.calleeParamName
			&& a.isArrayOrMutRef == b.isArrayOrMutRef;
	}

	static function addForwardedEdge(list:Array<ForwardedArgListEntry>, paramName:String, edge:ForwardedArgEdge):Void {
		var i = 0;
		while (i < list.length) {
			if (list[i].key == paramName) {
				var j = 0;
				while (j < list[i].edges.length) {
					if (sameForwardedEdge(list[i].edges[j], edge)) {
						return;
					}
					j = j + 1;
				}
				list[i].edges.push(edge);
				return;
			}
			i = i + 1;
		}
		list.push({key: paramName, edges: [edge]});
	}

	public function collectMutationFacts(body:IrExpr, key:String):MethodMutationFacts {
		for (entry in mutationFactsCache) {
			if (entry.key == key) {
				return entry.facts;
			}
		}
		final mutatedParams:Array<String> = [];
		final forwardedEdges:Array<ForwardedArgListEntry> = [];
		final vecElemAliasParams:Array<{localId:Int, rootName:String}> = [];
		var selfMutated = false;
		final selfCallEdges:Array<Int> = [];
		final selfCallSeen:Array<String> = [];

		function walk(e:IrExpr):Void {
			switch (e.kind) {
				case EVar(v, init) if (init != null):
					switch (stripDecorations(init).kind) {
						case EArray(arrExpr, _):
							final arrRoot = rootLocalName(arrExpr);
							if (arrRoot != null) {
								vecElemAliasParams.push({localId: v.id, rootName: arrRoot});
							}
						case _:
					}
				case EBinOp(BOAssign | BOAssignOp(_), l, _):
					final r = rootLocalName(l);
					if (r != null) {
						addUnique(mutatedParams, r);
					}
					switch (stripDecorations(l).kind) {
						case EField(fTarget, _, false):
							switch (stripDecorations(fTarget).kind) {
								case ELocal(lv):
									for (a in vecElemAliasParams) {
										if (a.localId == lv.id) {
											addUnique(mutatedParams, a.rootName);
											break;
										}
									}
								case _:
							}
						case _:
					}
					if (!selfMutated && ownFieldRoot(l)) {
						selfMutated = true;
					}
				case EUnOp(UOIncrement | UODecrement, _, l):
					final r = rootLocalName(l);
					if (r != null) {
						addUnique(mutatedParams, r);
					}
					if (!selfMutated && ownFieldRoot(l)) {
						selfMutated = true;
					}
				case ECall(fn, args):
					switch (stripDecorations(fn).kind) {
						case EField(subj, fieldName, isStatic):
							final resolved = resolveFieldTargetMeta(subj, fieldName, isStatic);
							if (resolved != null) {
								final calleeParams = resolved.calleeParams;
								final refId = resolved.refId;
								if (calleeParams != null) {
									for (i in 0...args.length) {
										if (i < calleeParams.length) {
											final r = rootLocalName(args[i]);
											if (r != null && mutatedParams.indexOf(r) < 0 && isArrayOrMutRefType(calleeParams[i].ty)) {
												addForwardedEdge(forwardedEdges, r, {
													calleeRefId: refId,
													calleeParamName: calleeParams[i].name,
													isArrayOrMutRef: true
												});
											}
										}
									}
								}
								if (isStatic) {
									if (!selfMutated && ownFieldRoot(subj) && isKnownReceiverMutatorName(resolved.cfName)) {
										selfMutated = true;
									}
								} else {
									final rSubj = rootLocalName(subj);
									if (rSubj != null && mutatedParams.indexOf(rSubj) < 0) {
										if (isKnownMutatingMethodName(resolved.cfName) || hooks.isMutatingTraitMethod(resolved.ifaceKey)) {
											addUnique(mutatedParams, rSubj);
										} else {
											addForwardedEdge(forwardedEdges, rSubj, {
												calleeRefId: refId,
												calleeParamName: "",
												isArrayOrMutRef: false
											});
										}
									}
									if (!selfMutated && ownFieldRoot(subj)) {
										if (isKnownReceiverMutatorName(resolved.cfName)) {
											selfMutated = true;
										} else {
											final ek = resolved.methodKey;
											if (selfCallSeen.indexOf(ek) < 0) {
												selfCallSeen.push(ek);
												selfCallEdges.push(refId);
											}
										}
									}
								}
							} else if (!isStatic) {
								final rSubj = rootLocalName(subj);
								if (rSubj != null && isKnownMutatingMethodName(fieldName)) {
									addUnique(mutatedParams, rSubj);
								}
								if (!selfMutated && ownFieldRoot(subj) && isKnownReceiverMutatorName(fieldName)) {
									selfMutated = true;
								}
							}
						case _:
					}
				case _:
			}
			iterChildren(e, walk);
		}
		walk(body);
		final facts:MethodMutationFacts = {
			mutatedParams: mutatedParams,
			forwardedEdges: forwardedEdges,
			selfMutated: selfMutated,
			selfCallEdges: selfCallEdges
		};
		mutationFactsCache.push({key: key, facts: facts});
		return facts;
	}

	function fieldExprByRef(refId:Int):Null<IrExpr> {
		final key = methodRefKeys[refId];
		for (entry in fieldExprCache) {
			if (entry.key == key) {
				return entry.expr;
			}
		}
		final mref = methodRefs[refId];
		return fieldExpr(mref.cls, mref.cf, mref.isStatic);
	}

	function fieldWritesReceiverByRef(refId:Int, flag:Array<Bool>):Bool {
		final key = methodRefKeys[refId];
		final cached = lookupBool(fieldWritesReceiverCache, key);
		if (cached != null) {
			return cached;
		}
		final mref = methodRefs[refId];
		return fieldWritesReceiverRec(mref.cf, mref.cls, flag);
	}

	public function fieldWritesReceiver(cf:IrField, ?cls:IrClassDecl):Bool {
		final flag:Array<Bool> = [false];
		return fieldWritesReceiverRec(cf, cls, flag);
	}

	function fieldWritesReceiverRec(cf:IrField, cls:Null<IrClassDecl>, flag:Array<Bool>):Bool {
		final key = cls != null ? methodKey(cls, cf, false) : fieldPosKey(cf);
		final cached = lookupBool(fieldWritesReceiverCache, key);
		if (cached != null) {
			return cached;
		}
		if (receiverMutationVisiting.indexOf(key) >= 0) {
			flag[0] = true;
			return false;
		}
		final body = fieldExpr(cls, cf, false);
		if (body == null) {
			storeBool(fieldWritesReceiverCache, key, false);
			return false;
		}
		final savedCycle = flag[0];
		flag[0] = false;
		receiverMutationVisiting.push(key);
		final facts = collectMutationFacts(body, key);
		var mutates = facts.selfMutated;
		if (!mutates) {
			for (refId in facts.selfCallEdges) {
				if (fieldWritesReceiverByRef(refId, flag)) {
					mutates = true;
					break;
				}
			}
		}
		final hitCycle = flag[0];
		flag[0] = savedCycle || hitCycle;
		receiverMutationVisiting.remove(key);
		if (mutates || !hitCycle) {
			storeBool(fieldWritesReceiverCache, key, mutates);
		}
		return mutates;
	}

	public function bodyMutatesSelf(body:Null<IrExpr>):Bool {
		if (body == null) {
			return false;
		}
		final key = "BODY:" + bodyKey(body);
		final facts = collectMutationFacts(body, key);
		if (facts.selfMutated) {
			return true;
		}
		final flag:Array<Bool> = [false];
		for (refId in facts.selfCallEdges) {
			if (fieldWritesReceiverByRef(refId, flag)) {
				return true;
			}
		}
		return false;
	}

	public function argIsMutated(
		body:Null<IrExpr>,
		name:String,
		depth:Int = 0,
		?cacheKey:String
	):Bool {
		if (body == null) {
			return false;
		}
		final flag:Array<Bool> = [false];
		final fKeys:Array<String> = [];
		final fDepths:Array<Int> = [];
		return argIsMutatedRec(body, name, depth, cacheKey, flag, fKeys, fDepths);
	}

	function argIsMutatedRec(
		body:IrExpr,
		name:String,
		depth:Int,
		cacheKey:Null<String>,
		flag:Array<Bool>,
		fKeys:Array<String>,
		fDepths:Array<Int>
	):Bool {
		if (depth > 8) {
			flag[0] = true;
			return false;
		}
		final bKey = bodyKey(body);
		final memoKey = cacheKey != null ? cacheKey : bKey + "::" + name;
		final cached = lookupBool(argIsMutatedCache, memoKey);
		if (cached != null) {
			return cached;
		}
		if (argMutationVisiting.indexOf(memoKey) >= 0) {
			flag[0] = true;
			return false;
		}
		final fIdx = fKeys.indexOf(memoKey);
		if (fIdx >= 0 && fDepths[fIdx] <= depth) {
			flag[0] = true;
			return false;
		}
		final savedCycle = flag[0];
		flag[0] = false;
		argMutationVisiting.push(memoKey);
		final facts = collectMutationFacts(body, bKey);
		var found = facts.mutatedParams.indexOf(name) >= 0;
		if (!found) {
			final edges = getForwardedEdges(facts.forwardedEdges, name);
			if (edges != null) {
				for (edge in edges) {
					if (edge.isArrayOrMutRef) {
						final calleeRaw = fieldExprByRef(edge.calleeRefId);
						if (calleeRaw != null && argIsMutatedRec(calleeRaw, edge.calleeParamName, depth + 1, null, flag, fKeys, fDepths)) {
							found = true;
							break;
						}
					} else if (fieldWritesReceiverByRef(edge.calleeRefId, flag)) {
						found = true;
						break;
					}
				}
			}
		}
		final hitCycle = flag[0];
		flag[0] = savedCycle || hitCycle;
		argMutationVisiting.remove(memoKey);
		if (found || !hitCycle) {
			storeBool(argIsMutatedCache, memoKey, found);
		} else if (!found) {
			if (fIdx >= 0) {
				if (depth < fDepths[fIdx]) {
					fDepths[fIdx] = depth;
				}
			} else {
				fKeys.push(memoKey);
				fDepths.push(depth);
			}
		}
		return found;
	}

	static function containsBareLocal(e:IrExpr, name:String):Bool {
		return switch (e.kind) {
			case ELocal(v): v.name == name;
			case EMeta(_, inner) | ECast(inner, _, _): containsBareLocal(inner, name);
			case EIf(_, t, f): containsBareLocal(t, name) || (f != null && containsBareLocal(f, name));
			case ESwitch(subject, cases, defaultBody, _):
				if (containsBareLocal(subject, name)) {
					return true;
				}
				for (c in cases) {
					if (containsBareLocal(c.body, name)) {
						return true;
					}
				}
				defaultBody != null && containsBareLocal(defaultBody, name);
			case EBlock(stmts): stmts.length > 0 && containsBareLocal(stmts[stmts.length - 1], name);
			case _: false;
		};
	}

	static function collectBareLocals(e:IrExpr, out:Array<String>):Void {
		switch (e.kind) {
			case ELocal(v):
				addUnique(out, v.name);
			case EMeta(_, inner) | ECast(inner, _, _):
				collectBareLocals(inner, out);
			case EIf(_, t, f):
				collectBareLocals(t, out);
				if (f != null) {
					collectBareLocals(f, out);
				}
			case EBlock(stmts) if (stmts.length > 0):
				collectBareLocals(stmts[stmts.length - 1], out);
			case ESwitch(_, cases, def, _):
				for (c in cases) {
					collectBareLocals(c.body, out);
				}
				if (def != null) {
					collectBareLocals(def, out);
				}
			case _:
		}
	}

	function isNonOverriddenMethod(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool, isTraitImpl:Bool):Bool {
		if (isTraitImpl) {
			return false;
		}
		if (cls != null && ((cls.metaFlags & DeclMetaFlags.EXTERN) != 0 || (cls.metaFlags & DeclMetaFlags.INTERFACE) != 0)) {
			return false;
		}
		if (cf.isExtern || hooks.isExternField(cf)) {
			return false;
		}
		if (isTornOff(cls, cf, isStatic)) {
			return false;
		}
		if (!isStatic && (cls == null || cls.superClass != null || hooks.isVirtualOrInterfaceMethod(cls, cf, false))) {
			return false;
		}
		return true;
	}

	public function isReadOnlyNullArrayParam(
		cls:Null<IrClassDecl>,
		cf:IrField,
		body:Null<IrExpr>,
		name:String,
		isStatic:Bool,
		isTraitImpl:Bool = false
	):Bool {
		if (body == null || !isNonOverriddenMethod(cls, cf, isStatic, isTraitImpl)) {
			return false;
		}
		final clsKey = cls != null ? cls.fullName : "";
		final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::nullarr::" + name;
		final cached = lookupBool(readOnlyNullArrayCache, visitKey);
		if (cached != null) {
			return cached;
		}
		if (argIsMutated(body, name)) {
			storeBool(readOnlyNullArrayCache, visitKey, false);
			return false;
		}
		var safe = true;
		function walkClosure(e:IrExpr):Void {
			if (!safe) {
				return;
			}
			switch (e.kind) {
				case ELocal(v) if (v.name == name):
					safe = false;
				case _:
					iterChildren(e, walkClosure);
			}
		}
		function walk(e:IrExpr):Void {
			if (!safe) {
				return;
			}
			switch (e.kind) {
				case EFunction(fn):
					if (fn.body != null) {
						walkClosure(fn.body);
					}
					return;
				case EReturn(ret) if (ret != null && containsBareLocal(ret, name)):
					safe = false;
					return;
				case EBinOp(BOAssign | BOAssignOp(_), _, rhs) if (containsBareLocal(rhs, name)):
					safe = false;
					return;
				case EVar(_, init) if (init != null && containsBareLocal(init, name)):
					safe = false;
					return;
				case EObjectDecl(_, fields):
					for (fl in fields) {
						if (containsBareLocal(fl.expr, name)) {
							safe = false;
							return;
						}
					}
				case EArrayDecl(elems):
					for (el in elems) {
						if (containsBareLocal(el, name)) {
							safe = false;
							return;
						}
					}
				case ECall(target, _):
					switch (stripDecorations(target).kind) {
						case EField(subj, fieldName, false) if (containsBareLocal(subj, name) && fieldName == "copy"):
							safe = false;
							return;
						case _:
					}
				case _:
			}
			iterChildren(e, walk);
		}
		walk(body);
		storeBool(readOnlyNullArrayCache, visitKey, safe);
		return safe;
	}

	static function getStructForwards(list:Array<StructForwardListEntry>, paramName:String):Null<Array<StructForwardEdge>> {
		for (entry in list) {
			if (entry.key == paramName) {
				return entry.edges;
			}
		}
		return null;
	}

	static function sameStructForward(a:StructForwardEdge, b:StructForwardEdge):Bool {
		return a.calleeCls.fullName == b.calleeCls.fullName
			&& a.calleeIsStatic == b.calleeIsStatic
			&& a.calleeParamName == b.calleeParamName
			&& a.calleeField.name == b.calleeField.name
			&& a.calleeField.span.fileIdx == b.calleeField.span.fileIdx
			&& a.calleeField.span.start == b.calleeField.span.start;
	}

	static function addStructForward(list:Array<StructForwardListEntry>, paramName:String, edge:StructForwardEdge):Void {
		var i = 0;
		while (i < list.length) {
			if (list[i].key == paramName) {
				var j = 0;
				while (j < list[i].edges.length) {
					if (sameStructForward(list[i].edges[j], edge)) {
						return;
					}
					j = j + 1;
				}
				list[i].edges.push(edge);
				return;
			}
			i = i + 1;
		}
		list.push({key: paramName, edges: [edge]});
	}

	function scanStructParams(body:IrExpr, scanKey:String):StructParamScan {
		for (entry in structParamScanCache) {
			if (entry.key == scanKey) {
				return entry.scan;
			}
		}
		final escaped:Array<String> = [];
		final forwardEdges:Array<StructForwardListEntry> = [];
		function markEscaped(e:IrExpr):Void {
			final locals:Array<String> = [];
			collectBareLocals(e, locals);
			for (n in locals) {
				addUnique(escaped, n);
			}
		}
		function walkClosure(e:IrExpr):Void {
			switch (e.kind) {
				case ELocal(v):
					addUnique(escaped, v.name);
				case _:
					iterChildren(e, walkClosure);
			}
		}
		function walk(e:IrExpr):Void {
			switch (e.kind) {
				case EFunction(fn):
					if (fn.body != null) {
						walkClosure(fn.body);
					}
					return;
				case EReturn(ret) if (ret != null):
					markEscaped(ret);
				case EThrow(ex):
					markEscaped(ex);
				case EBinOp(BOAssign | BOAssignOp(_) | BOEq | BONotEq, lhs, rhs):
					markEscaped(lhs);
					markEscaped(rhs);
				case EVar(_, init) if (init != null):
					markEscaped(init);
				case EObjectDecl(_, fields):
					for (fl in fields) {
						markEscaped(fl.expr);
					}
				case EArrayDecl(elems):
					for (el in elems) {
						markEscaped(el);
					}
				case ENew(_, _, args):
					for (a in args) {
						markEscaped(a);
					}
				case ECall(target, args):
					final stripped = stripDecorations(target);
					switch (stripped.kind) {
						case EField(subj, fieldName, isStatic):
							final resolved = resolveFieldTarget(subj, fieldName, isStatic);
							if (resolved != null) {
								final calleeParams = funcParamsOf(resolved.cf, symtab);
								for (ai in 0...args.length) {
									final locals:Array<String> = [];
									collectBareLocals(args[ai], locals);
									if (locals.length == 0) {
										continue;
									}
									if (calleeParams != null && ai < calleeParams.length && hooks.isStructRefCandidateType(calleeParams[ai].ty)) {
										for (n in locals) {
											addStructForward(forwardEdges, n, {
												calleeCls: resolved.cls,
												calleeField: resolved.cf,
												calleeIsStatic: isStatic,
												calleeParamName: calleeParams[ai].name,
												calleeParamType: calleeParams[ai].ty
											});
										}
									} else {
										for (n in locals) {
											addUnique(escaped, n);
										}
									}
								}
							} else {
								for (a in args) {
									markEscaped(a);
								}
							}
						case _:
							for (a in args) {
								markEscaped(a);
							}
					}
				case _:
			}
			iterChildren(e, walk);
		}
		walk(body);
		final scan:StructParamScan = {escaped: escaped, forwardEdges: forwardEdges};
		structParamScanCache.push({key: scanKey, scan: scan});
		return scan;
	}

	public function isReadOnlyStructParam(
		cls:Null<IrClassDecl>,
		cf:IrField,
		body:Null<IrExpr>,
		name:String,
		isStatic:Bool,
		isTraitImpl:Bool = false,
		?visited:Array<String>,
		?cycleFlag:Array<Bool>
	):Bool {
		if (body == null || !isNonOverriddenMethod(cls, cf, isStatic, isTraitImpl)) {
			return false;
		}
		if (!isStatic && cls != null && hooks.usesHandleIdentity(cls)) {
			return false;
		}
		final clsKey = cls != null ? cls.fullName : "";
		final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::" + name;
		final cached = lookupBool(readOnlyStructParamCache, visitKey);
		if (cached != null) {
			return cached;
		}
		final isTopLevel = visited == null;
		final seen = visited != null ? visited : [];
		final flag = cycleFlag != null ? cycleFlag : [false];
		if (seen.indexOf(visitKey) >= 0) {
			flag[0] = true;
			return false;
		}
		if (argIsMutated(body, name, 0, visitKey + "::mut")) {
			storeBool(readOnlyStructParamCache, visitKey, false);
			return false;
		}
		final savedCycle = flag[0];
		flag[0] = false;
		seen.push(visitKey);
		final scan = scanStructParams(body, clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::scan");
		var safe = scan.escaped.indexOf(name) < 0;
		if (safe) {
			final edges = getStructForwards(scan.forwardEdges, name);
			if (edges != null) {
				for (edge in edges) {
					final calleeBody = fieldExpr(edge.calleeCls, edge.calleeField, edge.calleeIsStatic);
					if (calleeBody == null
						|| !isReadOnlyStructParam(edge.calleeCls, edge.calleeField, calleeBody, edge.calleeParamName, edge.calleeIsStatic, false, seen, flag)) {
						safe = false;
						break;
					}
				}
			}
		}
		final hitCycle = flag[0];
		flag[0] = savedCycle || hitCycle;
		seen.remove(visitKey);
		if (safe || !hitCycle || isTopLevel) {
			storeBool(readOnlyStructParamCache, visitKey, safe);
		}
		return safe;
	}

	public function mutableParamPositions(cf:IrField, ?cls:IrClassDecl, isStatic:Bool = false):Array<Int> {
		final key = cls != null ? methodKey(cls, cf, isStatic) : fieldPosKey(cf);
		final cached = lookupIntArray(mutableParamPositionsCache, key);
		if (cached != null) {
			return cached;
		}
		final out:Array<Int> = [];
		final ps = funcParamsOf(cf, symtab);
		if (ps != null) {
			final body = fieldExpr(cls, cf, isStatic);
			if (body != null) {
				for (i in 0...ps.length) {
					if (argIsMutated(body, ps[i].name)) {
						out.push(i);
					}
				}
				storeIntArray(mutableParamPositionsCache, key, out);
			}
		}
		return out;
	}

	public function optVecRefParamPositions(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Array<Int> {
		final key = cls != null ? methodKey(cls, cf, isStatic) : ((isStatic ? "S:" : "I:") + fieldPosKey(cf));
		final cached = lookupIntArray(optVecRefParamPositionsCache, key);
		if (cached != null) {
			return cached;
		}
		final out:Array<Int> = [];
		final ps = funcParamsOf(cf, symtab);
		if (ps != null) {
			final body = fieldExpr(cls, cf, isStatic);
			if (body != null) {
				for (i in 0...ps.length) {
					if (hooks.isNullArrayParamType(ps[i].ty)
						&& isReadOnlyNullArrayParam(cls, cf, body, ps[i].name, isStatic, false)) {
						out.push(i);
					}
				}
				storeIntArray(optVecRefParamPositionsCache, key, out);
			}
		}
		return out;
	}

	public function structRefParamPositions(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Array<Int> {
		final key = cls != null ? methodKey(cls, cf, isStatic) : ((isStatic ? "S:" : "I:") + fieldPosKey(cf));
		final cached = lookupIntArray(structRefParamPositionsCache, key);
		if (cached != null) {
			return cached;
		}
		final out:Array<Int> = [];
		final ps = funcParamsOf(cf, symtab);
		if (ps != null) {
			final body = fieldExpr(cls, cf, isStatic);
			if (body != null) {
				for (i in 0...ps.length) {
					if (hooks.isStructRefCandidateType(ps[i].ty)
						&& isReadOnlyStructParam(cls, cf, body, ps[i].name, isStatic, false)) {
						out.push(i);
					}
				}
			}
		}
		storeIntArray(structRefParamPositionsCache, key, out);
		return out;
	}

	public static function isReadOnlyArrayParamType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TAbstract(fullName, params, _) if (params.length == 1
				&& (fullName == "ReadOnlyArray" || fullName == "std.ReadOnlyArray")): true;
			case _: false;
		};
	}

	public function isArrayParamType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, params):
				(fullName == "Array" || fullName == "std.Array") && params.length == 1;
			case _: false;
		};
	}

	static function isSafeSliceReadMethod(name:String):Bool {
		return switch (name) {
			case "iterator" | "keyValueIterator" | "slice" | "concat" | "join" | "toString" | "indexOf" | "lastIndexOf" | "contains" | "filter" | "map" | "length": true;
			case _: false;
		};
	}

	public function isEscapingReadOnlyArrayParam(
		cls:Null<IrClassDecl>,
		cf:IrField,
		body:Null<IrExpr>,
		name:String,
		isStatic:Bool,
		isTraitImpl:Bool = false
	):Bool {
		if (body == null || !isNonOverriddenMethod(cls, cf, isStatic, isTraitImpl)) {
			return false;
		}
		final clsKey = cls != null ? cls.fullName : "";
		final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::roesc::" + name;
		final cached = lookupBool(escapingReadOnlyArrayCache, visitKey);
		if (cached != null) {
			return cached;
		}
		final escapes = paramEscapes(body, name);
		storeBool(escapingReadOnlyArrayCache, visitKey, escapes);
		return escapes;
	}

	public function isReadOnlySliceArrayParam(
		cls:Null<IrClassDecl>,
		cf:IrField,
		body:Null<IrExpr>,
		name:String,
		isStatic:Bool,
		isTraitImpl:Bool = false,
		?visited:Array<String>,
		?cycleFlag:Array<Bool>,
		depth:Int = 0
	):Bool {
		if (body == null || !isNonOverriddenMethod(cls, cf, isStatic, isTraitImpl)) {
			return false;
		}
		final clsKey = cls != null ? cls.fullName : "";
		final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::arrslice::" + name;
		final cached = lookupBool(readOnlyArraySliceCache, visitKey);
		if (cached != null) {
			return cached;
		}
		final isTopLevel = visited == null;
		final seen = visited != null ? visited : [];
		final flag = cycleFlag != null ? cycleFlag : [false];
		if (depth > 8 || seen.indexOf(visitKey) >= 0) {
			flag[0] = true;
			return false;
		}
		if (argIsMutated(body, name, 0, visitKey + "::mut")) {
			storeBool(readOnlyArraySliceCache, visitKey, false);
			return false;
		}
		final savedCycle = flag[0];
		flag[0] = false;
		seen.push(visitKey);

		var safe = true;
		function walkClosure(e:IrExpr):Void {
			if (!safe) {
				return;
			}
			switch (e.kind) {
				case ELocal(v) if (v.name == name):
					safe = false;
				case _:
					iterChildren(e, walkClosure);
			}
		}
		function checkCalleeArg(calleeCls:Null<IrClassDecl>, calleeField:IrField, calleeIsStatic:Bool, paramIndex:Int):Void {
			if (!safe) {
				return;
			}
			final calleeParams = funcParamsOf(calleeField, symtab);
			if (calleeParams == null || paramIndex >= calleeParams.length) {
				safe = false;
				return;
			}
			final pt = calleeParams[paramIndex].ty;
			final pname = calleeParams[paramIndex].name;
			if (isReadOnlyArrayParamType(pt)) {
				final calleeBody = fieldExpr(calleeCls, calleeField, calleeIsStatic);
				if (calleeBody != null && isEscapingReadOnlyArrayParam(calleeCls, calleeField, calleeBody, pname, calleeIsStatic, false)) {
					safe = false;
				}
				return;
			}
			if (isArrayParamType(pt)) {
				final calleeBody = fieldExpr(calleeCls, calleeField, calleeIsStatic);
				if (!calleeIsStatic
					|| calleeBody == null
					|| !isReadOnlySliceArrayParam(calleeCls, calleeField, calleeBody, pname, calleeIsStatic, false, seen, flag, depth + 1)) {
					safe = false;
				}
				return;
			}
			if (hooks.isNullArrayParamType(pt)) {
				final calleeBody = fieldExpr(calleeCls, calleeField, calleeIsStatic);
				if (calleeBody == null
					|| !isReadOnlyNullArrayParam(calleeCls, calleeField, calleeBody, pname, calleeIsStatic, false)) {
					safe = false;
				}
				return;
			}
			safe = false;
		}
		function walk(e:IrExpr):Void {
			if (!safe) {
				return;
			}
			switch (e.kind) {
				case EFunction(fn):
					if (fn.body != null) {
						walkClosure(fn.body);
					}
					return;
				case EReturn(ret) if (ret != null && containsBareLocal(ret, name)):
					safe = false;
					return;
				case EThrow(ex) if (containsBareLocal(ex, name)):
					safe = false;
					return;
				case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs) if (containsBareLocal(lhs, name) || containsBareLocal(rhs, name)):
					safe = false;
					return;
				case EVar(_, init) if (init != null && containsBareLocal(init, name)):
					safe = false;
					return;
				case ENew(_, _, args):
					for (a in args) {
						if (containsBareLocal(a, name)) {
							safe = false;
							return;
						}
					}
				case EObjectDecl(_, fields):
					for (fl in fields) {
						if (containsBareLocal(fl.expr, name)) {
							safe = false;
							return;
						}
					}
				case EArrayDecl(elems):
					for (el in elems) {
						if (containsBareLocal(el, name)) {
							safe = false;
							return;
						}
					}
				case ECall(target, args):
					final stripped = stripDecorations(target);
					switch (stripped.kind) {
						case EField(subj, fieldName, isStatic):
							if (!isStatic && containsBareLocal(subj, name)) {
								if (!isSafeSliceReadMethod(fieldName)) {
									safe = false;
									return;
								}
							}
							final resolved = resolveFieldTarget(subj, fieldName, isStatic);
							if (resolved != null) {
								for (ai in 0...args.length) {
									if (containsBareLocal(args[ai], name)) {
										checkCalleeArg(resolved.cls, resolved.cf, isStatic, ai);
									}
								}
							} else {
								for (a in args) {
									if (containsBareLocal(a, name)) {
										safe = false;
										return;
									}
								}
							}
						case _:
							for (a in args) {
								if (containsBareLocal(a, name)) {
									safe = false;
									return;
								}
							}
					}
				case _:
			}
			iterChildren(e, walk);
		}
		walk(body);
		final hitCycle = flag[0];
		flag[0] = savedCycle || hitCycle;
		seen.remove(visitKey);
		if (safe || !hitCycle || isTopLevel) {
			storeBool(readOnlyArraySliceCache, visitKey, safe);
		}
		return safe;
	}

	public function escapingReadOnlyArrayPositions(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Array<Int> {
		final key = cls != null ? methodKey(cls, cf, isStatic) : ((isStatic ? "S:" : "I:") + fieldPosKey(cf));
		final cached = lookupIntArray(escapingReadOnlyArrayPositionsCache, key);
		if (cached != null) {
			return cached;
		}
		final out:Array<Int> = [];
		final ps = funcParamsOf(cf, symtab);
		if (ps != null) {
			final body = fieldExpr(cls, cf, isStatic);
			if (body != null) {
				for (i in 0...ps.length) {
					if (isReadOnlyArrayParamType(ps[i].ty)
						&& isEscapingReadOnlyArrayParam(cls, cf, body, ps[i].name, isStatic, false)) {
						out.push(i);
					}
				}
			}
		}
		storeIntArray(escapingReadOnlyArrayPositionsCache, key, out);
		return out;
	}

	static function isCowContainerName(fullName:String):Bool {
		return switch (fullName) {
			case "Array" | "std.Array" | "MutArray" | "std.MutArray" | "Map" | "std.Map" | "HashMap" | "std.HashMap" | "StringMap" | "std.StringMap" | "IntMap" | "std.IntMap" | "ObjectMap" | "std.ObjectMap" | "MutMap" | "std.MutMap" | "Set" | "std.Set" | "MutSet" | "std.MutSet" | "Bytes" | "std.Bytes" | "haxe.ds.StringMap" | "haxe.ds.IntMap" | "haxe.ds.ObjectMap" | "haxe.io.Bytes": true;
			case _: false;
		};
	}

	static function isKnownReadOnlyMethodName(name:String):Bool {
		return switch (name) {
			case "indexOf" | "lastIndexOf" | "contains" | "includes" | "exists" | "get" | "slice" | "copy" | "iterator" | "keyValueIterator" | "keys" | "values" | "toString" | "join" | "charAt" | "charCodeAt" | "substr" | "substring" | "startsWith" | "endsWith" | "toLowerCase" | "toUpperCase" | "trim" | "split" | "length" | "equals": true;
			case _: false;
		};
	}

	/**
	 * Returns true if `ty` is or transitively contains a mutable / COW container
	 * (such as `Array`, `MutArray`, `Map`, `MutMap`, `Set`, `MutSet`, or `Bytes`)
	 * across record fields, inherited fields, anonymous structs, enum payloads,
	 * nullable wrappers, and type arguments. Cycle-safe via `visited`.
	 */
	public function containsCowContainer(ty:IrType, ?visited:Array<String>):Bool {
		final seen = visited != null ? visited : [];
		return switch (IrQueries.follow(ty, symtab)) {
			case TVoid | TBool | TInt(_) | TFloat(_) | TString | TError | TParam(_) | TFn(_, _):
				false;
			case TNull(inner) | TTypeRef(inner):
				containsCowContainer(inner, seen);
			case TTypedef(_, _, _, target):
				containsCowContainer(target, seen);
			case TAnon(typeId, fields):
				final k = "anon:" + typeId;
				if (seen.indexOf(k) >= 0) {
					return false;
				}
				seen.push(k);
				var found = false;
				for (f in fields) {
					if (containsCowContainer(f.ty, seen)) {
						found = true;
						break;
					}
				}
				seen.remove(k);
				found;
			case TClass(fullName, params):
				if (isCowContainerName(fullName)) {
					return true;
				}
				final k = "cls:" + fullName;
				if (seen.indexOf(k) >= 0) {
					return false;
				}
				seen.push(k);
				var found = false;
				for (p in params) {
					if (containsCowContainer(p, seen)) {
						found = true;
						break;
					}
				}
				if (!found) {
					final cls = symtab.findClass(fullName);
					if (cls != null) {
						if (cls.superClass != null && containsCowContainer(cls.superClass, seen)) {
							found = true;
						}
						if (!found) {
							for (cf in cls.fields) {
								switch (cf.kind) {
									case IFKVar(_, _):
										if (containsCowContainer(cf.ty, seen)) {
											found = true;
											break;
										}
									case IFKMethod(_):
								}
							}
						}
					}
				}
				seen.remove(k);
				found;
			case TInterface(fullName, params):
				if (isCowContainerName(fullName)) {
					return true;
				}
				for (p in params) {
					if (containsCowContainer(p, seen)) {
						return true;
					}
				}
				false;
			case TEnum(fullName, params):
				if (isCowContainerName(fullName)) {
					return true;
				}
				for (p in params) {
					if (containsCowContainer(p, seen)) {
						return true;
					}
				}
				final k = "enum:" + fullName;
				if (seen.indexOf(k) >= 0) {
					return false;
				}
				seen.push(k);
				var found = false;
				final en = symtab.findEnum(fullName);
				if (en != null) {
					for (ctor in en.ctors) {
						for (arg in ctor.args) {
							if (containsCowContainer(arg.ty, seen)) {
								found = true;
								break;
							}
						}
						if (found) {
							break;
						}
					}
				}
				seen.remove(k);
				found;
			case TAbstract(fullName, params, underlying):
				if (isCowContainerName(fullName)) {
					return true;
				}
				final k = "abs:" + fullName;
				if (seen.indexOf(k) >= 0) {
					return false;
				}
				seen.push(k);
				var found = false;
				for (p in params) {
					if (containsCowContainer(p, seen)) {
						found = true;
						break;
					}
				}
				if (!found) {
					found = containsCowContainer(underlying, seen);
				}
				seen.remove(k);
				found;
		};
	}

	/**
	 * Direct (intra-procedural) escape check for a parameter `name` inside `body`.
	 * Flags returns, throws, closure captures, assignment RHS, var initializers,
	 * constructor calls, object literals, and array literals.
	 */
	public static function paramEscapes(body:Null<IrExpr>, name:String):Bool {
		return paramEscapesInner(body, name, true);
	}

	static function paramEscapesInner(body:Null<IrExpr>, name:String, treatCallsAsEscaping:Bool):Bool {
		if (body == null) {
			return false;
		}
		var escapes = false;
		function walkClosure(e:IrExpr):Void {
			if (escapes) {
				return;
			}
			switch (e.kind) {
				case ELocal(v) if (v.name == name):
					escapes = true;
				case _:
					iterChildren(e, walkClosure);
			}
		}
		function walk(e:IrExpr):Void {
			if (escapes) {
				return;
			}
			switch (e.kind) {
				case EFunction(fn):
					if (fn.body != null) {
						walkClosure(fn.body);
					}
					return;
				case EReturn(ret) if (ret != null && containsBareLocal(ret, name)):
					escapes = true;
					return;
				case EThrow(ex) if (containsBareLocal(ex, name)):
					escapes = true;
					return;
				case EBinOp(BOAssign | BOAssignOp(_), _, rhs) if (containsBareLocal(rhs, name)):
					escapes = true;
					return;
				case EVar(_, init) if (init != null && containsBareLocal(init, name)):
					escapes = true;
					return;
				case ENew(_, _, args):
					for (a in args) {
						if (containsBareLocal(a, name)) {
							escapes = true;
							return;
						}
					}
				case EObjectDecl(_, fields):
					for (fl in fields) {
						if (containsBareLocal(fl.expr, name)) {
							escapes = true;
							return;
						}
					}
				case EArrayDecl(elems):
					for (el in elems) {
						if (containsBareLocal(el, name)) {
							escapes = true;
							return;
						}
					}
				case ECall(fn, args):
					if (treatCallsAsEscaping) {
						// Read-only method names only guarantee the receiver itself does not escape;
						// passing the local as a regular argument (e.g. `other.get(xs)`) may still escape it.
						for (a in args) {
							if (containsBareLocal(a, name)) {
								escapes = true;
								return;
							}
						}
					}
				case _:
			}
			iterChildren(e, walk);
		}
		walk(body);
		return escapes;
	}

	/**
	 * Computes per-parameter and return ownership summaries (`containsCowContainer`,
	 * `nonEscapingMut`, `ownership`) across a group of functions using bounded
	 * fixed-point iteration. Safe for intra-package mutual recursion/imports.
	 */
	public function summarizeFunctionsFixedPoint(
		targets:Array<OwnershipSummaryTarget>,
		maxIterations:Int = 16
	):Array<FunctionOwnershipSummary> {
		final n = targets.length;
		final keys:Array<String> = [];
		final paramsList:Array<Array<IrFnArg>> = [];
		final mutatedFlags:Array<Array<Bool>> = [];
		final escapeFlags:Array<Array<Bool>> = [];
		final selfMutatedFlags:Array<Bool> = [];
		final returnedParamIndices:Array<Array<Int>> = [];
		final callForwardEdges:Array<Array<ParamForwardCallEdge>> = [];
		final receiverCallEdges:Array<Array<{callerParamIdx:Int, calleeIdx:Int}>> = [];
		final returnCallEdges:Array<Array<{calleeIdx:Int, calleeParamIdx:Int, callerParamIdx:Int}>> = [];
		final selfCallKeys:Array<Array<String>> = [];

		function indexOfKey(k:String):Int {
			var i = 0;
			while (i < keys.length) {
				if (keys[i] == k) {
					return i;
				}
				i = i + 1;
			}
			return -1;
		}

		// Initialize target tables.
		for (t in targets) {
			final k = methodKey(t.cls, t.cf, t.isStatic);
			keys.push(k);
			final ps = funcParamsOf(t.cf, symtab);
			final params = ps != null ? ps : [];
			paramsList.push(params);
			final mArr:Array<Bool> = [];
			final eArr:Array<Bool> = [];
			for (_ in params) {
				mArr.push(false);
				eArr.push(false);
			}
			mutatedFlags.push(mArr);
			escapeFlags.push(eArr);
			selfMutatedFlags.push(false);
			returnedParamIndices.push([]);
			callForwardEdges.push([]);
			receiverCallEdges.push([]);
			returnCallEdges.push([]);
			selfCallKeys.push([]);
		}

		function addForwardEdge(ti:Int, callerParamIdx:Int, calleeIdx:Int, calleeKey:String, calleeParamIdx:Int):Void {
			final list = callForwardEdges[ti];
			var ei = 0;
			while (ei < list.length) {
				final e = list[ei];
				if (e.callerParamIdx == callerParamIdx && e.calleeIdx == calleeIdx && e.calleeParamIdx == calleeParamIdx) {
					return;
				}
				ei = ei + 1;
			}
			list.push({
				callerParamIdx: callerParamIdx,
				calleeIdx: calleeIdx,
				calleeKey: calleeKey,
				calleeParamIdx: calleeParamIdx
			});
		}

		// Seed direct local facts and extract inter-procedural forwarding edges.
		for (ti in 0...n) {
			final t = targets[ti];
			final body = fieldExpr(t.cls, t.cf, t.isStatic);
			if (body == null) {
				continue;
			}
			final params = paramsList[ti];
			final facts = collectMutationFacts(body, keys[ti]);
			selfMutatedFlags[ti] = facts.selfMutated;
			for (refId in facts.selfCallEdges) {
				if (refId >= 0 && refId < methodRefKeys.length) {
					addUnique(selfCallKeys[ti], methodRefKeys[refId]);
				}
			}
			for (pi in 0...params.length) {
				final pname = params[pi].name;
				if (facts.mutatedParams.indexOf(pname) >= 0) {
					mutatedFlags[ti][pi] = true;
				}
				if (paramEscapesInner(body, pname, false)) {
					escapeFlags[ti][pi] = true;
				}
				final fwdEdges = getForwardedEdges(facts.forwardedEdges, pname);
				if (fwdEdges != null) {
					for (edge in fwdEdges) {
						if (edge.calleeRefId >= 0 && edge.calleeRefId < methodRefKeys.length) {
							final ck = methodRefKeys[edge.calleeRefId];
							final cIdx = indexOfKey(ck);
							if (cIdx >= 0) {
								if (edge.isArrayOrMutRef) {
									final cParams = paramsList[cIdx];
									for (cp in 0...cParams.length) {
										if (cParams[cp].name == edge.calleeParamName) {
											addForwardEdge(ti, pi, cIdx, ck, cp);
											break;
										}
									}
								}
							}
						}
					}
				}
			}

			// Collect return-param indices and all direct call forwarding edges.
			function walkCallsAndReturns(e:IrExpr):Void {
				switch (e.kind) {
					case EReturn(ret) if (ret != null):
						for (pi in 0...params.length) {
							if (containsBareLocal(ret, params[pi].name)) {
								addUniqueInt(returnedParamIndices[ti], pi);
							}
						}
						switch (stripDecorations(ret).kind) {
							case ECall(retFn, retArgs):
								switch (stripDecorations(retFn).kind) {
									case EField(retSubj, retField, retIsStatic):
										final retResolved = resolveFieldTargetMeta(retSubj, retField, retIsStatic);
										if (retResolved != null) {
											final rcIdx = indexOfKey(retResolved.methodKey);
											if (rcIdx >= 0) {
												for (ai in 0...retArgs.length) {
													if (ai < paramsList[rcIdx].length) {
														for (pi in 0...params.length) {
															if (containsBareLocal(retArgs[ai], params[pi].name)) {
																returnCallEdges[ti].push({
																	calleeIdx: rcIdx,
																	calleeParamIdx: ai,
																	callerParamIdx: pi
																});
															}
														}
													}
												}
											}
										}
									case _:
								}
							case _:
						}
					case ECall(fn, args):
						final stripped = stripDecorations(fn);
						switch (stripped.kind) {
							case EField(subj, fieldName, isStatic):
								final resolved = resolveFieldTargetMeta(subj, fieldName, isStatic);
								if (resolved != null) {
									final cIdx = indexOfKey(resolved.methodKey);
									if (cIdx >= 0) {
										if (!isStatic) {
											for (pi in 0...params.length) {
												if (containsBareLocal(subj, params[pi].name)) {
													receiverCallEdges[ti].push({
														callerParamIdx: pi,
														calleeIdx: cIdx
													});
												}
											}
										}
										for (ai in 0...args.length) {
											if (ai < paramsList[cIdx].length) {
												for (pi in 0...params.length) {
													if (containsBareLocal(args[ai], params[pi].name)) {
														addForwardEdge(ti, pi, cIdx, resolved.methodKey, ai);
													}
												}
											}
										}
									} else {
										// Resolved callee outside target set: read-only name only protects receiver,
										// never regular arguments (e.g. `other.get(xs)`).
										for (a in args) {
											for (pi in 0...params.length) {
												if (containsBareLocal(a, params[pi].name)) {
													escapeFlags[ti][pi] = true;
												}
											}
										}
									}
								} else {
									// Unknown callee: read-only name only protects receiver, never regular arguments.
									for (a in args) {
										for (pi in 0...params.length) {
											if (containsBareLocal(a, params[pi].name)) {
												escapeFlags[ti][pi] = true;
											}
										}
									}
								}
							case _:
								for (a in args) {
									for (pi in 0...params.length) {
										if (containsBareLocal(a, params[pi].name)) {
											escapeFlags[ti][pi] = true;
										}
									}
								}
						}
					case _:
				}
				iterChildren(e, walkCallsAndReturns);
			}
			walkCallsAndReturns(body);
		}

		// Bounded fixed-point propagation.
		var iter = 0;
		var converged = false;
		final cap = maxIterations < 1 ? 1 : maxIterations;
		while (iter < cap) {
			iter = iter + 1;
			var changed = false;
			for (ti in 0...n) {
				if (!selfMutatedFlags[ti]) {
					for (ck in selfCallKeys[ti]) {
						final cIdx = indexOfKey(ck);
						if (cIdx >= 0 && selfMutatedFlags[cIdx]) {
							selfMutatedFlags[ti] = true;
							changed = true;
							break;
						}
					}
				}
				for (re in receiverCallEdges[ti]) {
					if (selfMutatedFlags[re.calleeIdx] && !mutatedFlags[ti][re.callerParamIdx]) {
						mutatedFlags[ti][re.callerParamIdx] = true;
						changed = true;
					}
				}
				for (rce in returnCallEdges[ti]) {
					if (returnedParamIndices[rce.calleeIdx].indexOf(rce.calleeParamIdx) >= 0
						&& returnedParamIndices[ti].indexOf(rce.callerParamIdx) < 0) {
						returnedParamIndices[ti].push(rce.callerParamIdx);
						changed = true;
					}
				}
				for (edge in callForwardEdges[ti]) {
					final cIdx = edge.calleeIdx;
					if (cIdx < 0) {
						continue;
					}
					if (edge.calleeParamIdx < mutatedFlags[cIdx].length
						&& mutatedFlags[cIdx][edge.calleeParamIdx]
						&& !mutatedFlags[ti][edge.callerParamIdx]) {
						mutatedFlags[ti][edge.callerParamIdx] = true;
						changed = true;
					}
					if (edge.calleeParamIdx < escapeFlags[cIdx].length
						&& escapeFlags[cIdx][edge.calleeParamIdx]
						&& !escapeFlags[ti][edge.callerParamIdx]) {
						escapeFlags[ti][edge.callerParamIdx] = true;
						changed = true;
					}
				}
			}
			if (!changed) {
				converged = true;
				break;
			}
		}

		// Build immutable output summaries.
		final out:Array<FunctionOwnershipSummary> = [];
		for (ti in 0...n) {
			final t = targets[ti];
			final params = paramsList[ti];
			final pSummaries:Array<ParamOwnershipSummary> = [];
			for (pi in 0...params.length) {
				final mut = mutatedFlags[ti][pi];
				final esc = converged ? escapeFlags[ti][pi] : true;
				final nonEscMut = converged && mut && !esc;
				final own:OwnershipKind = (!converged || esc) ? OKOwned : (mut ? OKInout : OKBorrowed);
				pSummaries.push({
					name: params[pi].name,
					index: pi,
					containsCowContainer: containsCowContainer(params[pi].ty),
					nonEscapingMut: nonEscMut,
					ownership: own,
					mutated: mut,
					escapes: esc
				});
			}
			final retTy = funcRetOf(t.cf, symtab);
			out.push({
				methodKey: keys[ti],
				params: pSummaries,
				ret: {
					containsCowContainer: containsCowContainer(retTy),
					returnsParamIndices: returnedParamIndices[ti]
				},
				selfMutated: selfMutatedFlags[ti],
				converged: converged,
				iterations: iter
			});
		}
		return out;
	}
}

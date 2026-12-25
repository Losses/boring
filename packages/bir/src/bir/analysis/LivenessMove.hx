package bir.analysis;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;

/**
 * Compact integer key-value entry avoiding target-specific map types.
 */
typedef IntIntEntry = {
	key:Int,
	value:Int
}

/**
 * Pure predicate and local-set callbacks consumed by `LivenessMove`.
 * Accepts only `bir.*` types so `packages/bir/` stays free of backend imports.
 */
typedef LivenessMovePredicates = {
	final symtab:IrSymtab;
	final sharedClosureArrays:Array<Int>;
	final sharedClosureScalars:Array<Int>;
	final mutatedIds:Array<Int>;
	final paramVarIds:Array<Int>;
	final ownedNonCopyParamIds:Array<Int>;
	final borrowedLoopVarIds:Array<Int>;
	final borrowedVecAliasIds:Array<Int>;
	final borrowedArrayElemIds:Array<Int>;
	final lastUseMoveIds:Array<Int>;
	final deadOptionLocalIds:Array<Int>;
	function stripWrap(e:IrExpr):IrExpr;
	function isNullType(ty:IrType):Bool;
	function isTypeCopy(ty:IrType):Bool;
	function isOwnedVecType(ty:IrType):Bool;
	function usesHandleIdentity(cls:IrClassDecl):Bool;
	function isBorrowedLocal(v:IrVar):Bool;
	function isBorrowedOptVecParamLocal(v:IrVar):Bool;
	function isMapBackingReceiver(arr:IrExpr):Bool;
	function hasStaticGuardOfNullable(arr:IrExpr):Bool;
	function getNullInnerType(ty:IrType):IrType;
}

/**
 * Per-statement Perceus RC / ownership lifecycle decisions computed from
 * pure `bir.IrAst` liveness analysis for BeepVM (`move_local` 0x2E / `drop_local` 0x25).
 */
typedef LivenessLifecycleResult = {
	lastUseMoveIds:Array<Int>,
	dropLocalIds:Array<Int>,
	preservedDeferIds:Array<Int>,
	preservedFlowIds:Array<Int>,
	useAfterMoveIds:Array<Int>
}

/**
 * Pure target-neutral liveness, move-on-last-use, borrow-alias, and
 * Perceus RC (`move_local` / `drop_local`) analysis over `bir.IrAst`.
 *
 * Shared by target backend adapters and the Beep Standalone Typer / BeepVM lowering pipeline.
 */
class LivenessMove {
	public static function isHandleType(host:LivenessMovePredicates, ty:IrType):Bool {
		return switch (IrQueries.follow(ty, host.symtab)) {
			case TClass(fullName, _):
				final cls = host.symtab.findClass(fullName);
				cls != null && host.usesHandleIdentity(cls);
			case _: false;
		};
	}

	public static function isHandleOrInterfaceType(host:LivenessMovePredicates, ty:IrType):Bool {
		return switch (IrQueries.follow(ty, host.symtab)) {
			case TInterface(_, _): true;
			case TClass(fullName, _):
				final cls = host.symtab.findClass(fullName);
				cls != null && (host.usesHandleIdentity(cls) || (cls.metaFlags & DeclMetaFlags.INTERFACE) != 0);
			case _: false;
		};
	}

	public static function childrenOf(e:IrExpr):Array<IrExpr> {
		final out:Array<IrExpr> = [];
		iterChildren(e, function(child:IrExpr):Void {
			out.push(child);
		});
		return out;
	}

	public static function iterChildren(e:IrExpr, fn:IrExpr->Void):Void {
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

	public static function lookupInt(table:Array<IntIntEntry>, key:Int, fallback:Int):Int {
		for (entry in table) {
			if (entry.key == key) {
				return entry.value;
			}
		}
		return fallback;
	}

	public static function setInt(table:Array<IntIntEntry>, key:Int, value:Int):Void {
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

	public static function incrementInt(table:Array<IntIntEntry>, key:Int):Void {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				table[i].value += 1;
				return;
			}
			i = i + 1;
		}
		table.push({key: key, value: 1});
	}

	public static function isNonRefCellPlaceChain(host:LivenessMovePredicates, e:IrExpr):Bool {
		return switch (host.stripWrap(e).kind) {
			case ELocal(v):
				!host.isNullType(v.ty)
					&& host.sharedClosureArrays.indexOf(v.id) < 0
					&& host.sharedClosureScalars.indexOf(v.id) < 0
					&& !isHandleType(host, v.ty);
			case EField(base, _, false):
				!host.isNullType(e.ty) && !isHandleType(host, e.ty) && isNonRefCellPlaceChain(host, base);
			case _: false;
		};
	}

	public static function placeRootLocalId(host:LivenessMovePredicates, e:IrExpr):Int {
		return switch (host.stripWrap(e).kind) {
			case ELocal(v): v.id;
			case EField(base, _, _): placeRootLocalId(host, base);
			case EArray(base, _): placeRootLocalId(host, base);
			case _: -1;
		};
	}

	public static function isPurePlaceChain(host:LivenessMovePredicates, e:IrExpr):Bool {
		return switch (host.stripWrap(e).kind) {
			case ELocal(_): true;
			case EField(base, _, _): isPurePlaceChain(host, base);
			case _: false;
		};
	}

	public static function isReadOnlyRootMethod(name:String):Bool {
		return name == "length" || name == "len" || name == "get" || name == "has"
			|| name == "size" || name == "keyAt" || name == "valueAt"
			|| name == "charCodeAt" || name == "indexOf" || name == "lastIndexOf"
			|| name == "iterator" || name == "keyValueIterator" || name == "contains"
			|| name == "startsWith" || name == "endsWith" || name == "toString"
			|| name == "charAt" || name == "substr" || name == "substring"
			|| name == "split" || name == "toLowerCase" || name == "toUpperCase"
			|| name == "trim";
	}

	public static function mutatesRootInRest(host:LivenessMovePredicates, stmts:Array<IrExpr>, rootId:Int):Bool {
		if (rootId < 0) {
			return false;
		}
		var found = false;
		function walk(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (host.stripWrap(node).kind) {
				case EFunction(_):
					if (exprMentionsLocalId(node, rootId)) {
						found = true;
						return;
					}
					return;
				case EBinOp(BOAssign | BOAssignOp(_), target, rhs):
					if (placeRootLocalId(host, target) == rootId) {
						found = true;
						return;
					}
					walk(target);
					walk(rhs);
					return;
				case EUnOp(UOIncrement | UODecrement, _, target):
					if (placeRootLocalId(host, target) == rootId) {
						found = true;
						return;
					}
					walk(target);
					return;
				case ECall({kind: EField(subj, fieldName, _)}, args):
					if (placeRootLocalId(host, subj) == rootId) {
						if (!isPurePlaceChain(host, subj) || !isReadOnlyRootMethod(fieldName)) {
							found = true;
							return;
						}
						for (a in args) {
							walk(a);
						}
						return;
					}
				case EField(subj, _, _):
					if (isPurePlaceChain(host, subj) && placeRootLocalId(host, subj) == rootId) {
						return;
					}
				case EArray(subj, idx):
					if (isPurePlaceChain(host, subj) && placeRootLocalId(host, subj) == rootId) {
						walk(idx);
						return;
					}
				case ELocal(v) if (v.id == rootId):
					found = true;
					return;
				case _:
			}
			iterChildren(node, walk);
		}
		for (s in stmts) {
			walk(s);
			if (found) {
				return true;
			}
		}
		return false;
	}

	public static function isReadOnlyVecAliasExpr(host:LivenessMovePredicates, node:IrExpr, aliasId:Int):Bool {
		var ok = true;
		function walk(e:IrExpr):Void {
			if (!ok) {
				return;
			}
			switch (host.stripWrap(e).kind) {
				case EFunction(_):
					if (exprMentionsLocalId(e, aliasId)) {
						ok = false;
					}
					return;
				case EField(subj, fieldName, _):
					switch (host.stripWrap(subj).kind) {
						case ELocal(v) if (v.id == aliasId):
							if (fieldName != "length") {
								ok = false;
							}
							return;
						case _:
					}
				case ECall({kind: EField(subj, fieldName, _)}, args):
					switch (host.stripWrap(subj).kind) {
						case ELocal(v) if (v.id == aliasId):
							if (fieldName != "iterator" && fieldName != "keyValueIterator" && fieldName != "get") {
								ok = false;
								return;
							}
							for (a in args) {
								walk(a);
							}
							return;
						case _:
					}
				case EArray(subj, idx):
					switch (host.stripWrap(subj).kind) {
						case ELocal(v) if (v.id == aliasId):
							walk(idx);
							return;
						case _:
					}
				case EBinOp(BOAssign | BOAssignOp(_), target, rhs):
					if (placeRootLocalId(host, target) == aliasId) {
						ok = false;
						return;
					}
					switch (host.stripWrap(target).kind) {
						case EArray(subj, _):
							switch (host.stripWrap(subj).kind) {
								case ELocal(v) if (v.id == aliasId):
									ok = false;
									return;
								case _:
							}
						case _:
					}
					walk(target);
					walk(rhs);
					return;
				case ELocal(v) if (v.id == aliasId):
					ok = false;
					return;
				case _:
			}
			iterChildren(e, walk);
		}
		walk(node);
		return ok;
	}

	public static function exprMentionsLocalId(node:IrExpr, id:Int):Bool {
		var found = false;
		function walk(e:IrExpr):Void {
			if (found) {
				return;
			}
			switch (e.kind) {
				case ELocal(v) if (v.id == id):
					found = true;
					return;
				case _:
			}
			iterChildren(e, walk);
		}
		walk(node);
		return found;
	}

	public static function canBorrowVecAlias(host:LivenessMovePredicates, v:IrVar, init:IrExpr, rest:Array<IrExpr>):Bool {
		if (!host.isOwnedVecType(v.ty) || host.isTypeCopy(v.ty) || host.isNullType(v.ty) || host.mutatedIds.indexOf(v.id) >= 0) {
			return false;
		}
		if (rest.length == 0) {
			return false;
		}
		final inner = host.stripWrap(init);
		final placeOk = switch (inner.kind) {
			case ELocal(src):
				host.paramVarIds.indexOf(src.id) < 0
					&& !host.isBorrowedLocal(src)
					&& host.borrowedLoopVarIds.indexOf(src.id) < 0
					&& host.borrowedVecAliasIds.indexOf(src.id) < 0
					&& host.borrowedArrayElemIds.indexOf(src.id) < 0
					&& host.sharedClosureArrays.indexOf(src.id) < 0
					&& host.sharedClosureScalars.indexOf(src.id) < 0
					&& !host.isNullType(src.ty);
			case EField(base, _, false):
				isNonRefCellPlaceChain(host, base);
			case _: false;
		};
		if (!placeOk) {
			return false;
		}
		final rootId = placeRootLocalId(host, inner);
		if (mutatesRootInRest(host, rest, rootId)) {
			return false;
		}
		var seen = false;
		for (s in rest) {
			if (!isReadOnlyVecAliasExpr(host, s, v.id)) {
				return false;
			}
			if (exprMentionsLocalId(s, v.id)) {
				seen = true;
			}
		}
		return seen;
	}

	public static function isReadOnlyElemMethod(name:String):Bool {
		return name == "len" || name == "toString" || name == "charAt" || name == "charCodeAt"
			|| name == "substr" || name == "substring" || name == "indexOf" || name == "lastIndexOf"
			|| name == "split" || name == "toLowerCase" || name == "toUpperCase"
			|| name == "startsWith" || name == "endsWith" || name == "trim"
			|| name == "get" || name == "has" || name == "contains" || name == "size";
	}

	public static function isReadOnlyBorrowedElemExpr(host:LivenessMovePredicates, node:IrExpr, aliasId:Int):Bool {
		var ok = true;
		function walk(e:IrExpr):Void {
			if (!ok) {
				return;
			}
			switch (host.stripWrap(e).kind) {
				case EFunction(_):
					if (exprMentionsLocalId(e, aliasId)) {
						ok = false;
					}
					return;
				case EBinOp(BOAssign | BOAssignOp(_), target, rhs):
					if (placeRootLocalId(host, target) == aliasId) {
						ok = false;
						return;
					}
					walk(target);
					walk(rhs);
					return;
				case EUnOp(UOIncrement | UODecrement, _, target):
					if (placeRootLocalId(host, target) == aliasId) {
						ok = false;
						return;
					}
					walk(target);
					return;
				case ECall({kind: EField(subj, fieldName, _)}, args):
					if (placeRootLocalId(host, subj) == aliasId) {
						if (!isPurePlaceChain(host, subj) || !isReadOnlyElemMethod(fieldName)) {
							ok = false;
							return;
						}
						for (a in args) {
							walk(a);
						}
						return;
					}
				case EField(subj, _, _):
					if (isPurePlaceChain(host, subj) && placeRootLocalId(host, subj) == aliasId) {
						return;
					}
				case ELocal(v) if (v.id == aliasId):
					ok = false;
					return;
				case _:
			}
			iterChildren(e, walk);
		}
		walk(node);
		return ok;
	}

	public static function canBorrowArrayElemAlias(host:LivenessMovePredicates, v:IrVar, init:IrExpr, rest:Array<IrExpr>):Bool {
		if (host.isTypeCopy(v.ty) || host.isNullType(v.ty) || host.mutatedIds.indexOf(v.id) >= 0) {
			return false;
		}
		if (rest.length == 0) {
			return false;
		}
		if (isHandleOrInterfaceType(host, v.ty)) {
			return false;
		}
		final arr = switch (host.stripWrap(init).kind) {
			case EArray(a, _): a;
			case _: return false;
		};
		if (host.isMapBackingReceiver(arr) || host.hasStaticGuardOfNullable(arr)) {
			return false;
		}
		final arrInner = host.stripWrap(arr);
		final arrOk = switch (arrInner.kind) {
			case ELocal(arrVar):
				host.sharedClosureArrays.indexOf(arrVar.id) < 0
					&& host.sharedClosureScalars.indexOf(arrVar.id) < 0
					&& !host.isNullType(arrVar.ty);
			case EField(base, _, false):
				isNonRefCellPlaceChain(host, base);
			case _: false;
		};
		if (!arrOk) {
			return false;
		}
		final rootId = placeRootLocalId(host, arrInner);
		if (mutatesRootInRest(host, rest, rootId)) {
			return false;
		}
		var seen = false;
		for (s in rest) {
			if (!isReadOnlyBorrowedElemExpr(host, s, v.id)) {
				return false;
			}
			if (exprMentionsLocalId(s, v.id)) {
				seen = true;
			}
		}
		return seen;
	}

	public static function populateLastUseMoveIds(
		host:LivenessMovePredicates,
		stmt:IrExpr,
		stmtIdx:Int,
		lastMentionIdx:Array<IntIntEntry>,
		blockLocalIds:Array<Int>
	):Void {
		while (host.lastUseMoveIds.length > 0) {
			host.lastUseMoveIds.pop();
		}
		switch (host.stripWrap(stmt).kind) {
			case EWhile(_, _, _) | ERangeFor(_, _, _, _) | EFunction(_):
				return;
			case _:
		}
		final counts:Array<IntIntEntry> = [];
		final unsafe:Array<Int> = [];
		final stack:Array<{expr:IrExpr, inNestedControl:Bool}> = [{expr: stmt, inNestedControl: false}];
		while (stack.length > 0) {
			final item = stack.pop();
			final node = item.expr;
			final inNestedControl = item.inNestedControl;
			switch (node.kind) {
				case EWhile(_, _, _) | ERangeFor(_, _, _, _) | EFunction(_):
					final children = childrenOf(node);
					var ci = children.length - 1;
					while (ci >= 0) {
						stack.push({expr: children[ci], inNestedControl: true});
						ci = ci - 1;
					}
					continue;
				case ELocal(v):
					if (inNestedControl) {
						if (unsafe.indexOf(v.id) < 0) {
							unsafe.push(v.id);
						}
					} else if (blockLocalIds.indexOf(v.id) >= 0
						&& (host.paramVarIds.indexOf(v.id) < 0 || host.ownedNonCopyParamIds.indexOf(v.id) >= 0)
						&& !host.isBorrowedLocal(v)
						&& host.borrowedLoopVarIds.indexOf(v.id) < 0
						&& host.borrowedVecAliasIds.indexOf(v.id) < 0
						&& host.borrowedArrayElemIds.indexOf(v.id) < 0
						&& host.sharedClosureArrays.indexOf(v.id) < 0
						&& host.sharedClosureScalars.indexOf(v.id) < 0) {
						incrementInt(counts, v.id);
					}
					continue;
				case _:
			}
			final children = childrenOf(node);
			var ci = children.length - 1;
			while (ci >= 0) {
				stack.push({expr: children[ci], inNestedControl: inNestedControl});
				ci = ci - 1;
			}
		}
		for (entry in counts) {
			if (entry.value != 1 || unsafe.indexOf(entry.key) >= 0) {
				continue;
			}
			final lastIdx = lookupInt(lastMentionIdx, entry.key, -1);
			if (lastIdx <= stmtIdx && host.lastUseMoveIds.indexOf(entry.key) < 0) {
				host.lastUseMoveIds.push(entry.key);
			}
		}
	}

	public static function populateDeadOptionLocalIds(
		host:LivenessMovePredicates,
		stmt:IrExpr,
		stmtIdx:Int,
		lastMentionIdx:Array<IntIntEntry>,
		optionBlockLocalIds:Array<Int>
	):Void {
		while (host.deadOptionLocalIds.length > 0) {
			host.deadOptionLocalIds.pop();
		}
		switch (host.stripWrap(stmt).kind) {
			case EWhile(_, _, _) | ERangeFor(_, _, _, _) | EFunction(_):
				return;
			case _:
		}
		for (id in optionBlockLocalIds) {
			final lastIdx = lookupInt(lastMentionIdx, id, -1);
			if (lastIdx <= stmtIdx && host.deadOptionLocalIds.indexOf(id) < 0) {
				host.deadOptionLocalIds.push(id);
			}
		}
	}

	public static function canMoveOptionMatchSubject(
		host:LivenessMovePredicates,
		subject:IrExpr,
		narrowedBranch:IrExpr,
		otherBranch:Null<IrExpr>,
		prefixTail:Null<IrExpr>
	):Bool {
		final v = switch (host.stripWrap(subject).kind) {
			case ELocal(local): local;
			case _: return false;
		};
		if (host.deadOptionLocalIds.indexOf(v.id) < 0) {
			return false;
		}
		if (host.isTypeCopy(host.getNullInnerType(subject.ty)) || host.isBorrowedOptVecParamLocal(v)) {
			return false;
		}
		if ((host.paramVarIds.indexOf(v.id) >= 0 && host.ownedNonCopyParamIds.indexOf(v.id) < 0)
			|| host.isBorrowedLocal(v)
			|| host.borrowedLoopVarIds.indexOf(v.id) >= 0
			|| host.borrowedVecAliasIds.indexOf(v.id) >= 0
			|| host.borrowedArrayElemIds.indexOf(v.id) >= 0
			|| host.sharedClosureArrays.indexOf(v.id) >= 0
			|| host.sharedClosureScalars.indexOf(v.id) >= 0) {
			return false;
		}
		function refsVar(node:Null<IrExpr>):Bool {
			if (node == null) {
				return false;
			}
			var hit = false;
			function scan(e:IrExpr):Void {
				if (hit) {
					return;
				}
				switch (e.kind) {
					case ELocal(lv) if (lv.id == v.id):
						hit = true;
						return;
					case _:
						iterChildren(e, scan);
				}
			}
			scan(node);
			return hit;
		}
		if (refsVar(prefixTail) || refsVar(otherBranch)) {
			return false;
		}
		function isDirectLocal(e:IrExpr):Bool {
			return switch (host.stripWrap(e).kind) {
				case ELocal(lv): lv.id == v.id;
				case _: false;
			};
		}
		final stripped = host.stripWrap(narrowedBranch);
		if (isDirectLocal(stripped)) {
			return true;
		}
		return switch (stripped.kind) {
			case EReturn(ret) if (ret != null): isDirectLocal(ret);
			case EBlock(stmts) if (stmts.length == 1):
				switch (host.stripWrap(stmts[0]).kind) {
					case EReturn(ret) if (ret != null): isDirectLocal(ret);
					case _: isDirectLocal(stmts[0]);
				}
			case _: false;
		};
	}

	public static function bodyPushesToLocal(host:LivenessMovePredicates, body:Null<IrExpr>, localId:Int):Bool {
		var found = false;
		function walk(node:Null<IrExpr>):Void {
			if (found || node == null) {
				return;
			}
			switch (host.stripWrap(node).kind) {
				case ECall({kind: EField(subj, fieldName, _)}, _):
					switch (host.stripWrap(subj).kind) {
						case ELocal(v) if (v.id == localId && fieldName == "push"):
							found = true;
							return;
						case _:
					}
				case _:
			}
			iterChildren(node, walk);
		}
		walk(body);
		return found;
	}

	public static function bodyListPushesToLocal(host:LivenessMovePredicates, stmts:Array<IrExpr>, localId:Int):Bool {
		for (s in stmts) {
			if (bodyPushesToLocal(host, s, localId)) {
				return true;
			}
		}
		return false;
	}

	/**
	 * Computes the highest statement index where each `IrVar.id` is mentioned
	 * across `stmts`. Loop bodies and closures count as mentions at their
	 * enclosing statement index so loop-carried variables remain live.
	 */
	public static function computeLastMentionIndices(
		stmts:Array<IrExpr>,
		stripWrap:IrExpr->IrExpr
	):Array<IntIntEntry> {
		final lastMention:Array<IntIntEntry> = [];
		var i = 0;
		while (i < stmts.length) {
			final idx = i;
			function walk(node:IrExpr):Void {
				final unwrapped = stripWrap(node);
				switch (unwrapped.kind) {
					case EVar(v, init):
						setInt(lastMention, v.id, idx);
						if (init != null) {
							walk(init);
						}
						return;
					case ELocal(v):
						setInt(lastMention, v.id, idx);
						return;
					case _:
				}
				iterChildren(unwrapped, walk);
			}
			walk(stmts[i]);
			i = i + 1;
		}
		return lastMention;
	}

	/**
	 * Computes Perceus RC lifecycle decisions for `stmts[stmtIdx]`:
	 * - `lastUseMoveIds`: non-copy locals moved via `move_local` (0x2E) at their single last use
	 * - `dropLocalIds`: non-copy locals released via `drop_local` (0x25) with post-statement release
	 *   semantics (emitted once at the exact statement `lastIdx == stmtIdx` where the local dies,
	 *   never repeated on later statements, and excluding copy types and already-moved locals)
	 * - `preservedDeferIds`: locals captured by an active `DeferStack` entry (kept alive across `return expr`)
	 * - `preservedFlowIds`: locals live in a `FlowFrame` across `await`/`checkpoint`
	 * - `useAfterMoveIds`: any `IrVar.id` read in `stmts[stmtIdx]` that was already moved earlier
	 */
	public static function computeLastUseActions(
		stmts:Array<IrExpr>,
		stmtIdx:Int,
		blockLocals:Array<IrVar>,
		deferCapturedIds:Array<Int>,
		flowLiveIds:Array<Int>,
		isCopy:IrType->Bool,
		stripWrap:IrExpr->IrExpr,
		?priorMovedIds:Array<Int>,
		?precomputedLastMention:Array<IntIntEntry>
	):LivenessLifecycleResult {
		final result:LivenessLifecycleResult = {
			lastUseMoveIds: [],
			dropLocalIds: [],
			preservedDeferIds: [],
			preservedFlowIds: [],
			useAfterMoveIds: []
		};
		if (stmtIdx < 0 || stmtIdx >= stmts.length) {
			return result;
		}

		final lastMention = precomputedLastMention != null
			? precomputedLastMention
			: computeLastMentionIndices(stmts, stripWrap);
		final blockLocalIds:Array<Int> = [];
		for (v in blockLocals) {
			blockLocalIds.push(v.id);
		}
		final stmt = stmts[stmtIdx];
		final unwrappedStmt = stripWrap(stmt);
		final inLoopOrFn = switch (unwrappedStmt.kind) {
			case EWhile(_, _, _) | ERangeFor(_, _, _, _) | EFunction(_): true;
			case _: false;
		};

		final counts:Array<IntIntEntry> = [];
		final unsafe:Array<Int> = [];
		final movedBefore = priorMovedIds != null ? priorMovedIds : [];
		final stack:Array<{expr:IrExpr, inNestedControl:Bool}> = [{expr: stmt, inNestedControl: false}];
		while (stack.length > 0) {
			final item = stack.pop();
			final node = stripWrap(item.expr);
			final inNestedControl = item.inNestedControl;
			switch (node.kind) {
				case EWhile(_, _, _) | ERangeFor(_, _, _, _) | EFunction(_):
					final children = childrenOf(node);
					var ci = children.length - 1;
					while (ci >= 0) {
						stack.push({expr: children[ci], inNestedControl: true});
						ci = ci - 1;
					}
					continue;
				case ELocal(v):
					if (movedBefore.indexOf(v.id) >= 0 && result.useAfterMoveIds.indexOf(v.id) < 0) {
						result.useAfterMoveIds.push(v.id);
					}
					if (inNestedControl) {
						if (unsafe.indexOf(v.id) < 0) {
							unsafe.push(v.id);
						}
					} else if (blockLocalIds.indexOf(v.id) >= 0 && !isCopy(v.ty)) {
						incrementInt(counts, v.id);
					}
					continue;
				case _:
			}
			final children = childrenOf(node);
			var ci = children.length - 1;
			while (ci >= 0) {
				stack.push({expr: children[ci], inNestedControl: inNestedControl});
				ci = ci - 1;
			}
		}

		if (!inLoopOrFn) {
			for (entry in counts) {
				final id = entry.key;
				final lastIdx = lookupInt(lastMention, id, -1);
				if (lastIdx > stmtIdx || entry.value != 1 || unsafe.indexOf(id) >= 0) {
					continue;
				}
				if (deferCapturedIds.indexOf(id) >= 0) {
					if (result.preservedDeferIds.indexOf(id) < 0) {
						result.preservedDeferIds.push(id);
					}
					continue;
				}
				if (flowLiveIds.indexOf(id) >= 0) {
					if (result.preservedFlowIds.indexOf(id) < 0) {
						result.preservedFlowIds.push(id);
					}
					continue;
				}
				if (result.lastUseMoveIds.indexOf(id) < 0) {
					result.lastUseMoveIds.push(id);
				}
			}
		}

		for (v in blockLocals) {
			if (isCopy(v.ty)) {
				continue;
			}
			final id = v.id;
			final lastIdx = lookupInt(lastMention, id, -1);
			if (lastIdx == stmtIdx && movedBefore.indexOf(id) < 0) {
				if (deferCapturedIds.indexOf(id) >= 0) {
					if (result.preservedDeferIds.indexOf(id) < 0) {
						result.preservedDeferIds.push(id);
					}
					continue;
				}
				if (flowLiveIds.indexOf(id) >= 0) {
					if (result.preservedFlowIds.indexOf(id) < 0) {
						result.preservedFlowIds.push(id);
					}
					continue;
				}
				if (result.lastUseMoveIds.indexOf(id) < 0 && result.dropLocalIds.indexOf(id) < 0) {
					result.dropLocalIds.push(id);
				}
			}
		}

		return result;
	}

	/**
	 * Scans `stmts` flow-sensitively and returns every `IrVar.id` read after a prior
	 * move point (`movedBeforeIds` or an explicit `EMeta("move_local", ...)`).
	 * Clones move state across `EIf`/`ESwitch`/`ETry` branches and runs two passes
	 * over `EWhile`/`ERangeFor` bodies to detect cross-iteration use-after-move.
	 */
	public static function detectUseAfterMove(
		stmts:Array<IrExpr>,
		movedBeforeIds:Array<Int>,
		stripWrap:IrExpr->IrExpr
	):Array<Int> {
		final moved:Array<Int> = movedBeforeIds.copy();
		final violations:Array<Int> = [];
		function unionInto(dst:Array<Int>, src:Array<Int>):Void {
			for (id in src) {
				if (dst.indexOf(id) < 0) {
					dst.push(id);
				}
			}
		}
		function replaceWith(dst:Array<Int>, src:Array<Int>):Void {
			while (dst.length > 0) {
				dst.pop();
			}
			unionInto(dst, src);
		}
		function alwaysTerminates(e:IrExpr):Bool {
			final unwrapped = stripWrap(e);
			return switch (unwrapped.kind) {
				case EReturn(_) | EThrow(_) | EBreak | EContinue: true;
				case EBlock(ss):
					for (s in ss) {
						if (alwaysTerminates(s)) {
							return true;
						}
					}
					false;
				case EIf(_, t, el): el != null && alwaysTerminates(t) && alwaysTerminates(el);
				case ESwitch(_, cases, defaultBody, isExhaustive):
					if (cases.length == 0 && defaultBody == null) {
						return false;
					}
					for (c in cases) {
						if (!alwaysTerminates(c.body)) {
							return false;
						}
					}
					if (defaultBody != null) {
						alwaysTerminates(defaultBody);
					} else {
						isExhaustive;
					}
				case ETry(body, catches):
					if (!alwaysTerminates(body)) {
						return false;
					}
					for (c in catches) {
						if (!alwaysTerminates(c.body)) {
							return false;
						}
					}
					true;
				case EMeta(_, inner) | ECast(inner, _, _):
					alwaysTerminates(inner);
				case _: false;
			};
		}
		function walkWith(node:IrExpr, curMoved:Array<Int>):Void {
			final unwrapped = stripWrap(node);
			switch (unwrapped.kind) {
				case EMeta(meta, inner) if (meta.name == "move_local"):
					switch (stripWrap(inner).kind) {
						case ELocal(v):
							if (curMoved.indexOf(v.id) >= 0) {
								if (violations.indexOf(v.id) < 0) {
									violations.push(v.id);
								}
							} else {
								curMoved.push(v.id);
							}
							return;
						case _:
					}
				case EBinOp(BOAssign, lhs, rhs):
					walkWith(rhs, curMoved);
					switch (stripWrap(lhs).kind) {
						case ELocal(lhsVar):
							final idx = curMoved.indexOf(lhsVar.id);
							if (idx >= 0) {
								curMoved.splice(idx, 1);
							}
							return;
						case _:
							walkWith(lhs, curMoved);
							return;
					}
				case ELocal(v):
					if (curMoved.indexOf(v.id) >= 0 && violations.indexOf(v.id) < 0) {
						violations.push(v.id);
					}
					return;
				case EIf(cond, thenBranch, elseBranch):
					walkWith(cond, curMoved);
					final thenMoved = curMoved.copy();
					walkWith(thenBranch, thenMoved);
					final joined:Array<Int> = [];
					if (!alwaysTerminates(thenBranch)) {
						unionInto(joined, thenMoved);
					}
					if (elseBranch != null) {
						final elseMoved = curMoved.copy();
						walkWith(elseBranch, elseMoved);
						if (!alwaysTerminates(elseBranch)) {
							unionInto(joined, elseMoved);
						}
					} else {
						unionInto(joined, curMoved);
					}
					replaceWith(curMoved, joined);
					return;
				case ESwitch(subject, cases, defaultBody, _):
					walkWith(subject, curMoved);
					final joined:Array<Int> = [];
					for (c in cases) {
						for (val in c.values) {
							walkWith(val, curMoved);
						}
						final caseMoved = curMoved.copy();
						walkWith(c.body, caseMoved);
						if (!alwaysTerminates(c.body)) {
							unionInto(joined, caseMoved);
						}
					}
					if (defaultBody != null) {
						final defMoved = curMoved.copy();
						walkWith(defaultBody, defMoved);
						if (!alwaysTerminates(defaultBody)) {
							unionInto(joined, defMoved);
						}
					} else {
						unionInto(joined, curMoved);
					}
					replaceWith(curMoved, joined);
					return;
				case ETry(body, catches):
					final bodyMoved = curMoved.copy();
					walkWith(body, bodyMoved);
					final joined:Array<Int> = [];
					if (!alwaysTerminates(body)) {
						unionInto(joined, bodyMoved);
					}
					for (c in catches) {
						final catchMoved = curMoved.copy();
						unionInto(catchMoved, bodyMoved);
						walkWith(c.body, catchMoved);
						if (!alwaysTerminates(c.body)) {
							unionInto(joined, catchMoved);
						}
					}
					replaceWith(curMoved, joined);
					return;
				case EWhile(cond, body, isDoWhile):
					final pass1 = curMoved.copy();
					if (isDoWhile) {
						walkWith(body, pass1);
						walkWith(cond, pass1);
					} else {
						walkWith(cond, pass1);
						walkWith(body, pass1);
					}
					unionInto(curMoved, pass1);
					final pass2 = curMoved.copy();
					if (isDoWhile) {
						walkWith(body, pass2);
						walkWith(cond, pass2);
					} else {
						walkWith(cond, pass2);
						walkWith(body, pass2);
					}
					unionInto(curMoved, pass2);
					return;
				case ERangeFor(_, startExpr, endExpr, body):
					walkWith(startExpr, curMoved);
					walkWith(endExpr, curMoved);
					final pass1 = curMoved.copy();
					walkWith(body, pass1);
					unionInto(curMoved, pass1);
					final pass2 = curMoved.copy();
					walkWith(body, pass2);
					unionInto(curMoved, pass2);
					return;
				case _:
			}
			iterChildren(unwrapped, function(child:IrExpr):Void {
				walkWith(child, curMoved);
			});
		}
		for (s in stmts) {
			walkWith(s, moved);
		}
		return violations;
	}
}

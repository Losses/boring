package brbr.targets.rust;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import brbr.passes.ExprNorm;
import brbr.targets.rust.RustPlaceBorrow.PlaceBorrowHost;

typedef IntIntEntry = {
	key:Int,
	value:Int
}

/**
 * Host interface satisfied by the Rust expression emitter (`RustExpr` in Wave 3C/3D)
 * so `RustLivenessMove` compiles cleanly without circular dependencies.
 */
typedef LivenessMoveHost = {
	> PlaceBorrowHost,
	final mutatedIds:Array<Int>;
	final paramVarIds:Array<Int>;
	final ownedNonCopyParamIds:Array<Int>;
	final borrowedLoopVarIds:Array<Int>;
	final borrowedVecAliasIds:Array<Int>;
	final borrowedArrayElemIds:Array<Int>;
	final lastUseMoveIds:Array<Int>;
	final deadOptionLocalIds:Array<Int>;
	final reassignedLocals:Array<Int>;
	function isBorrowedLocal(v:IrVar):Bool;
	function isBorrowedOptVecParamLocal(v:IrVar):Bool;
	function isMapBackingReceiver(arr:IrExpr):Bool;
	function hasStaticGuardOfNullable(arr:IrExpr):Bool;
	function getNullInnerType(ty:IrType):IrType;
	function isIntType(ty:IrType):Bool;
	function isReadOnlyArrayType(ty:IrType):Bool;
	function isArrayClass(fullName:String):Bool;
	function isCollectionEnum(subj:IrExpr):Bool;
	function rustTypeOf(ty:IrType):String;
	function matchInterval(stmt:IrExpr):Null<{start:IrExpr, bound:IrExpr, body:Array<IrExpr>}>;
}

/**
 * Per-block ownership, liveness, move-on-last-use, borrow-alias checks,
 * and bounded-loop `Vec::with_capacity` capacity inference for the Rust
 * backend.
 *
 * Pure Boring migration of `rustcompiler/RustLivenessMove.hx`
 * using typed `Array` tables.
 */
class RustLivenessMove {
	static function isHandleType(host:LivenessMoveHost, ty:IrType):Bool {
		return switch (IrQueries.follow(ty, host.symtab)) {
			case TClass(fullName, _):
				final cls = host.symtab.findClass(fullName);
				cls != null && host.usesHandleIdentity(cls);
			case _: false;
		};
	}

	static function isHandleOrInterfaceType(host:LivenessMoveHost, ty:IrType):Bool {
		return switch (IrQueries.follow(ty, host.symtab)) {
			case TInterface(_, _): true;
			case TClass(fullName, _):
				final cls = host.symtab.findClass(fullName);
				cls != null && (host.usesHandleIdentity(cls) || (cls.metaFlags & DeclMetaFlags.INTERFACE) != 0);
			case _: false;
		};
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

	static function lookupInt(table:Array<IntIntEntry>, key:Int, fallback:Int):Int {
		for (entry in table) {
			if (entry.key == key) {
				return entry.value;
			}
		}
		return fallback;
	}

	static function incrementInt(table:Array<IntIntEntry>, key:Int):Void {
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

	public static function isNonRefCellPlaceChain(host:LivenessMoveHost, e:IrExpr):Bool {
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

	public static function placeRootLocalId(host:LivenessMoveHost, e:IrExpr):Int {
		return switch (host.stripWrap(e).kind) {
			case ELocal(v): v.id;
			case EField(base, _, _): placeRootLocalId(host, base);
			case EArray(base, _): placeRootLocalId(host, base);
			case _: -1;
		};
	}

	public static function isPurePlaceChain(host:LivenessMoveHost, e:IrExpr):Bool {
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

	public static function mutatesRootInRest(host:LivenessMoveHost, stmts:Array<IrExpr>, rootId:Int):Bool {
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

	public static function isReadOnlyVecAliasExpr(host:LivenessMoveHost, node:IrExpr, aliasId:Int):Bool {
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

	public static function canBorrowVecAlias(host:LivenessMoveHost, v:IrVar, init:IrExpr, rest:Array<IrExpr>):Bool {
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

	public static function isReadOnlyBorrowedElemExpr(host:LivenessMoveHost, node:IrExpr, aliasId:Int):Bool {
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

	public static function canBorrowArrayElemAlias(host:LivenessMoveHost, v:IrVar, init:IrExpr, rest:Array<IrExpr>):Bool {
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
		host:LivenessMoveHost,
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
					final children = ExprNorm.childrenOf(node);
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
			final children = ExprNorm.childrenOf(node);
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
		host:LivenessMoveHost,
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
		host:LivenessMoveHost,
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

	static function bodyPushesToLocal(host:LivenessMoveHost, body:Null<IrExpr>, localId:Int):Bool {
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

	static function bodyListPushesToLocal(host:LivenessMoveHost, stmts:Array<IrExpr>, localId:Int):Bool {
		for (s in stmts) {
			if (bodyPushesToLocal(host, s, localId)) {
				return true;
			}
		}
		return false;
	}

	static function pureBoundCapacityExpr(host:LivenessMoveHost, bound:IrExpr, arrId:Int):Null<String> {
		final b = host.stripWrap(bound);
		return switch (b.kind) {
			case EConst(ICInt(n)):
				n > 0 ? Std.string(n) : null;
			case EField(subj, fieldName, false) if (fieldName == "length"):
				if (host.isCollectionEnum(subj)) {
					return null;
				}
				if (!host.isOwnedVecType(subj.ty)) {
					return null;
				}
				if (placeRootLocalId(host, subj) == arrId) {
					return null;
				}
				final path = RustPlaceBorrow.nonRefCellFieldChainPath(host, subj);
				path == null ? null : path + ".len()";
			case ELocal(bv):
				if (bv.id == arrId
					|| host.substIds.indexOf(bv.id) >= 0
					|| host.sharedClosureScalars.indexOf(bv.id) >= 0
					|| host.isNullType(bv.ty)
					|| !host.isIntType(bv.ty)) {
					return null;
				}
				final name = RustImports.toSnakeCase(host.localName(bv));
				"usize::try_from(" + name + ").unwrap_or(0)";
			case EField(_, _, false):
				if (host.isNullType(b.ty) || !host.isIntType(b.ty)) {
					return null;
				}
				if (placeRootLocalId(host, b) == arrId) {
					return null;
				}
				final path = RustPlaceBorrow.nonRefCellFieldChainPath(host, b);
				path == null ? null : "usize::try_from(" + path + ").unwrap_or(0)";
			case _:
				null;
		};
	}

	/**
	 * When `declStmt` declares an empty owned `Vec<T>` and `nextStmt` is
	 * immediately a bounded range loop (`0...n`) that pushes into it,
	 * returns a pure `usize` capacity expression for `Vec::with_capacity(...)`.
	 */
	public static function inferVecCapacityHint(
		host:LivenessMoveHost,
		declStmt:IrExpr,
		nextStmt:IrExpr
	):Null<{varId:Int, expr:String}> {
		final v = switch (declStmt.kind) {
			case EVar(local, init) if (init != null):
				final isEmptyArray = switch (host.stripWrap(init).kind) {
					case EArrayDecl(elems): elems.length == 0;
					case ENew(clsName, _, args): args.length == 0 && host.isArrayClass(clsName);
					case _: false;
				};
				if (!isEmptyArray) {
					return null;
				}
				local;
			case _:
				return null;
		};
		if (host.isNullType(v.ty)
			|| !host.isOwnedVecType(v.ty)
			|| host.isReadOnlyArrayType(v.ty)
			|| host.sharedClosureArrays.indexOf(v.id) >= 0
			|| host.reassignedLocals.indexOf(v.id) >= 0) {
			return null;
		}
		final rustType = host.rustTypeOf(v.ty);
		if (!StringTools.startsWith(rustType, "Vec<")) {
			return null;
		}

		final interval = host.matchInterval(nextStmt);
		if (interval != null) {
			final isStartZero = switch (host.stripWrap(interval.start).kind) {
				case EConst(ICInt(0)): true;
				case _: false;
			};
			if (!isStartZero || !bodyListPushesToLocal(host, interval.body, v.id)) {
				return null;
			}
			final cap = pureBoundCapacityExpr(host, interval.bound, v.id);
			return cap == null ? null : {varId: v.id, expr: cap};
		}

		return switch (host.stripWrap(nextStmt).kind) {
			case ERangeFor(_, startExpr, endExpr, body):
				if (!bodyPushesToLocal(host, body, v.id)) {
					return null;
				}
				final isStartZero = switch (host.stripWrap(startExpr).kind) {
					case EConst(ICInt(0)): true;
					case _: false;
				};
				if (!isStartZero) {
					return null;
				}
				final cap = pureBoundCapacityExpr(host, endExpr, v.id);
				cap == null ? null : {varId: v.id, expr: cap};
			case _:
				null;
		};
	}
}

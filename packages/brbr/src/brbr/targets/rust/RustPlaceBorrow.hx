package brbr.targets.rust;

import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrVar;
import bir.analysis.PlaceBorrow;
import bir.analysis.PlaceBorrow.PlaceBorrowPredicates;

/**
 * Host interface satisfied by the Rust expression lowering layer
 * so `RustPlaceBorrow` can run with zero circular dependencies.
 */
typedef PlaceBorrowHost = {
	> PlaceBorrowPredicates,
	final thisBindingName:String;
	function receiverNeedsRcBorrow(subj:IrExpr):Bool;
	function isBorrowedExpression(subj:IrExpr):Bool;
	function readOnlyReceiverText(subj:IrExpr):String;
	function renderExpr(e:IrExpr):String;
}

/**
 * Rust backend adapter over pure `bir.analysis.PlaceBorrow`.
 *
 * Delegates all target-neutral place-chain extraction, root lookup,
 * local-mention/mutation checks, and sibling conflict guards to
 * `bir.analysis.PlaceBorrow`, keeping only Rust syntax rendering here.
 */
class RustPlaceBorrow {
	/**
	 * The bare field path of an owned non-Copy Vec field read (e.g. `self.keys`),
	 * or null.
	 */
	public static function ownedVecFieldIndexPath(host:PlaceBorrowHost, arr:IrExpr):Null<String> {
		if (host.isNullType(arr.ty)) {
			return null;
		}
		if (!host.isOwnedVecType(arr.ty)) {
			return null;
		}
		return switch (host.stripWrap(arr).kind) {
			case EField(subj, name, false):
				if (name == "length") {
					return null;
				}
				if (host.isTypeCopy(arr.ty) || host.isNullType(arr.ty)) {
					return null;
				}
				final thisField = switch (host.stripWrap(subj).kind) {
					case EConst(ICThis): true;
					case _: false;
				};
				if (thisField) {
					final access = host.receiverNeedsRcBorrow(subj)
						? host.renderExpr(subj) + ".borrow()"
						: host.renderExpr(subj);
					return access + "." + RustImports.toSnakeCase(name);
				}
				final chainPath = nonRefCellFieldChainPath(host, subj);
				if (chainPath != null) {
					return chainPath + "." + RustImports.toSnakeCase(name);
				}
				if (host.isBorrowedExpression(subj)) {
					return host.readOnlyReceiverText(subj) + "." + RustImports.toSnakeCase(name);
				}
				return null;
			case _:
				return null;
		};
	}

	/**
	 * Renders a pure non-Handle, non-Option local/field chain directly so
	 * indexing a nested Vec field borrows the place without cloning
	 * intermediate structs or the outer Vec. (NonHandleFieldVecIndexBorrow)
	 */
	public static function nonRefCellFieldChainPath(host:PlaceBorrowHost, e:IrExpr):Null<String> {
		final chain = PlaceBorrow.nonRefCellFieldChain(host, e);
		if (chain == null) {
			return null;
		}
		var out = RustImports.toSnakeCase(host.localName(chain.root));
		for (f in chain.fields) {
			out = out + "." + RustImports.toSnakeCase(f);
		}
		return out;
	}

	public static function nonRefCellChainRootLocal(host:PlaceBorrowHost, e:IrExpr):Null<IrVar> {
		return PlaceBorrow.nonRefCellChainRootLocal(host, e);
	}

	public static function exprMentionsLocal(e:IrExpr, localId:Int):Bool {
		return PlaceBorrow.exprMentionsLocal(e, localId);
	}

	public static function exprHasCallOrClosureMentioningLocal(host:PlaceBorrowHost, e:IrExpr, localId:Int):Bool {
		return PlaceBorrow.exprHasCallOrClosureMentioningLocal(host, e, localId);
	}

	public static function exprMutatesLocal(host:PlaceBorrowHost, e:Null<IrExpr>, localId:Int):Bool {
		return PlaceBorrow.exprMutatesLocal(host, e, localId);
	}

	public static function siblingMayMutateChainRoot(
		host:PlaceBorrowHost,
		allArgs:Array<IrExpr>,
		argIndex:Int,
		rootId:Int,
		paramOffset:Int,
		mutablePositions:Null<Array<Int>>
	):Bool {
		return PlaceBorrow.siblingMayMutateChainRoot(host, allArgs, argIndex, rootId, paramOffset, mutablePositions);
	}

	public static function borrowStructRefPlacePath(host:PlaceBorrowHost, e:IrExpr):Null<String> {
		return switch (host.stripWrap(e).kind) {
			case EConst(ICThis):
				host.thisBindingName;
			case ELocal(v):
				if (host.substIds.indexOf(v.id) >= 0
					|| (host.optionNarrowingCount > 0 && host.narrowedSubject(e) != null)
					|| host.sharedClosureArrays.indexOf(v.id) >= 0
					|| host.sharedClosureScalars.indexOf(v.id) >= 0
					|| host.closureBoxedIds.indexOf(v.id) >= 0
					|| host.captureOwnedStringCopies.indexOf(v.id) >= 0
					|| host.f64AccumLocals.indexOf(v.id) >= 0
					|| host.isNullType(v.ty)) {
					return null;
				}
				if (PlaceBorrow.isHandleType(host, v.ty)) {
					return null;
				}
				RustImports.toSnakeCase(host.localName(v));
			case EField(base, name, false):
				if (name == "length" || host.isNullType(e.ty)) {
					return null;
				}
				if (PlaceBorrow.isHandleType(host, e.ty)) {
					return null;
				}
				final basePath = borrowStructRefPlacePath(host, base);
				basePath == null ? null : basePath + "." + RustImports.toSnakeCase(name);
			case EArray(arr, idx):
				if (host.isNullType(arr.ty) || !host.isOwnedVecType(arr.ty) || host.isNullType(e.ty)) {
					return null;
				}
				if (PlaceBorrow.isHandleType(host, e.ty)) {
					return null;
				}
				final arrPath = borrowStructRefPlacePath(host, arr);
				if (arrPath == null) {
					return null;
				}
				final root = PlaceBorrow.structRefPlaceRootLocal(host, arr);
				if (root != null && PlaceBorrow.exprHasCallOrClosureMentioningLocal(host, idx, root.id)) {
					return null;
				}
				final idxStr = host.renderExpr(idx);
				if (StringTools.contains(idxStr, "?") || StringTools.contains(idxStr, ".borrow_mut()")) {
					return null;
				}
				arrPath + "[usize::try_from(" + idxStr + ").unwrap_or(0)]";
			case _:
				null;
		};
	}

	public static function structRefPlaceRootLocal(host:PlaceBorrowHost, e:IrExpr):Null<IrVar> {
		return PlaceBorrow.structRefPlaceRootLocal(host, e);
	}

	static function exprMentionsThis(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICThis): true;
			case EMeta(_, inner) | ECast(inner, _, _) | EUnOp(_, _, inner) | EEnumIndex(inner) | EEnumParameter(inner, _, _, _) | EThrow(inner):
				exprMentionsThis(inner);
			case EReturn(inner):
				inner != null && exprMentionsThis(inner);
			case EVar(_, init):
				init != null && exprMentionsThis(init);
			case EField(base, _, false):
				exprMentionsThis(base);
			case EArray(arr, idx):
				exprMentionsThis(arr) || exprMentionsThis(idx);
			case EBinOp(_, l, r):
				exprMentionsThis(l) || exprMentionsThis(r);
			case ECall(fn, args):
				var hit = exprMentionsThis(fn);
				if (!hit) {
					for (a in args) {
						if (exprMentionsThis(a)) {
							hit = true;
							break;
						}
					}
				}
				hit;
			case ENew(_, _, args):
				var hit = false;
				for (a in args) {
					if (exprMentionsThis(a)) {
						hit = true;
						break;
					}
				}
				hit;
			case EBlock(stmts):
				var hit = false;
				for (s in stmts) {
					if (exprMentionsThis(s)) {
						hit = true;
						break;
					}
				}
				hit;
			case EIf(c, t, f):
				exprMentionsThis(c) || exprMentionsThis(t) || (f != null && exprMentionsThis(f));
			case ERangeFor(_, startExpr, endExpr, body):
				exprMentionsThis(startExpr) || exprMentionsThis(endExpr) || exprMentionsThis(body);
			case EWhile(cond, body, _):
				exprMentionsThis(cond) || exprMentionsThis(body);
			case ESwitch(subj, cases, def, _):
				var hit = exprMentionsThis(subj) || (def != null && exprMentionsThis(def));
				if (!hit) {
					for (c in cases) {
						for (v in c.values) {
							if (exprMentionsThis(v)) {
								hit = true;
								break;
							}
						}
						if (hit || exprMentionsThis(c.body)) {
							hit = true;
							break;
						}
					}
				}
				hit;
			case ETry(body, catches):
				var hit = exprMentionsThis(body);
				if (!hit) {
					for (c in catches) {
						if (exprMentionsThis(c.body)) {
							hit = true;
							break;
						}
					}
				}
				hit;
			case EFunction(fn):
				fn.body != null && exprMentionsThis(fn.body);
			case EArrayDecl(elems):
				var hit = false;
				for (el in elems) {
					if (exprMentionsThis(el)) {
						hit = true;
						break;
					}
				}
				hit;
			case EObjectDecl(_, fields):
				var hit = false;
				for (f in fields) {
					if (exprMentionsThis(f.expr)) {
						hit = true;
						break;
					}
				}
				hit;
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EField(_, _, true) | EBreak | EContinue:
				false;
		};
	}

	static function exprIsThisRooted(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICThis): true;
			case EMeta(_, inner) | ECast(inner, _, _): exprIsThisRooted(inner);
			case EField(base, _, false): exprIsThisRooted(base);
			case EArray(arr, _): exprIsThisRooted(arr);
			case _: false;
		};
	}

	static function exprMayMutateThis(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner) | ECast(inner, _, _):
				exprMayMutateThis(inner);
			case EBinOp(BOAssign, lhs, rhs):
				exprIsThisRooted(lhs) || exprMayMutateThis(lhs) || exprMayMutateThis(rhs);
			case EBinOp(op, lhs, rhs):
				if (exprIsThisRooted(lhs)) {
					switch (op) {
						case BOAdd | BOSub | BOMul | BODiv | BOMod | BOAnd | BOOr | BOEq | BONotEq | BOLt | BOLtEq | BOGt | BOGtEq:
						case _: return true;
					}
				}
				exprMayMutateThis(lhs) || exprMayMutateThis(rhs);
			case EUnOp(op, _, inner):
				switch (op) {
					case UOIncrement | UODecrement if (exprIsThisRooted(inner)): true;
					case _: exprMayMutateThis(inner);
				}
			case ECall(fn, args):
				if (exprMentionsThis(fn)) {
					return true;
				}
				for (a in args) {
					if (exprMentionsThis(a)) {
						return true;
					}
				}
				false;
			case EBlock(stmts):
				var hit = false;
				for (s in stmts) {
					if (exprMayMutateThis(s)) {
						hit = true;
						break;
					}
				}
				hit;
			case EIf(c, t, f):
				exprMayMutateThis(c) || exprMayMutateThis(t) || (f != null && exprMayMutateThis(f));
			case ESwitch(subj, cases, def, _):
				var hit = exprMayMutateThis(subj) || (def != null && exprMayMutateThis(def));
				if (!hit) {
					for (c in cases) {
						for (v in c.values) {
							if (exprMayMutateThis(v)) {
								hit = true;
								break;
							}
						}
						if (hit || exprMayMutateThis(c.body)) {
							hit = true;
							break;
						}
					}
				}
				hit;
			case ETry(body, catches):
				var hit = exprMayMutateThis(body);
				if (!hit) {
					for (c in catches) {
						if (exprMayMutateThis(c.body)) {
							hit = true;
							break;
						}
					}
				}
				hit;
			case EWhile(cond, body, _):
				exprMayMutateThis(cond) || exprMayMutateThis(body);
			case ERangeFor(_, startExpr, endExpr, body):
				exprMayMutateThis(startExpr) || exprMayMutateThis(endExpr) || exprMayMutateThis(body);
			case EVar(_, init):
				init != null && exprMayMutateThis(init);
			case EReturn(inner):
				inner != null && exprMayMutateThis(inner);
			case EThrow(inner):
				exprMayMutateThis(inner);
			case EArray(arr, idx):
				exprMayMutateThis(arr) || exprMayMutateThis(idx);
			case EField(base, _, false):
				exprMayMutateThis(base);
			case ENew(_, _, args):
				var hit = false;
				for (a in args) {
					if (exprMayMutateThis(a)) {
						hit = true;
						break;
					}
				}
				hit;
			case EArrayDecl(elems):
				var hit = false;
				for (el in elems) {
					if (exprMayMutateThis(el)) {
						hit = true;
						break;
					}
				}
				hit;
			case EObjectDecl(_, fields):
				var hit = false;
				for (f in fields) {
					if (exprMayMutateThis(f.expr)) {
						hit = true;
						break;
					}
				}
				hit;
			case EFunction(fn):
				fn.body != null && exprMayMutateThis(fn.body);
			case EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				exprMayMutateThis(inner);
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EField(_, _, true) | EBreak | EContinue:
				false;
		};
	}

	static function siblingMayMutateThis(
		allArgs:Array<IrExpr>,
		argIndex:Int,
		paramOffset:Int,
		mutablePositions:Null<Array<Int>>
	):Bool {
		for (j in 0...allArgs.length) {
			if (j == argIndex) {
				continue;
			}
			final sibling = allArgs[j];
			final sibParamIndex = j + paramOffset;
			if (mutablePositions != null && mutablePositions.indexOf(sibParamIndex) >= 0 && exprMentionsThis(sibling)) {
				return true;
			}
			if (exprMayMutateThis(sibling)) {
				return true;
			}
		}
		return false;
	}

	public static function canBorrowStructRefPlaceArg(
		host:PlaceBorrowHost,
		arg:Null<IrExpr>,
		allArgs:Array<IrExpr>,
		argIndex:Int,
		paramOffset:Int,
		mutablePositions:Null<Array<Int>>
	):Bool {
		if (arg == null || host.isNullType(arg.ty)) {
			return false;
		}
		final path = borrowStructRefPlacePath(host, arg);
		if (path == null || (path.indexOf(".") < 0 && path.indexOf("[") < 0)) {
			return false;
		}
		final root = PlaceBorrow.structRefPlaceRootLocal(host, arg);
		if (root != null) {
			return !PlaceBorrow.siblingMayMutateChainRoot(host, allArgs, argIndex, root.id, paramOffset, mutablePositions);
		}
		if (exprIsThisRooted(arg)) {
			return !siblingMayMutateThis(allArgs, argIndex, paramOffset, mutablePositions);
		}
		return true;
	}

	public static function canBorrowNonRefCellFieldChainArg(
		host:PlaceBorrowHost,
		arg:Null<IrExpr>,
		allArgs:Array<IrExpr>,
		argIndex:Int,
		paramOffset:Int,
		mutablePositions:Null<Array<Int>>
	):Bool {
		return PlaceBorrow.canBorrowNonRefCellFieldChainArg(host, arg, allArgs, argIndex, paramOffset, mutablePositions);
	}

	/**
	 * True when `arg` is a non-null field read of a non-null Handle local
	 * (e.g. `h.flat`, `h.tags`, `ctx.items`) and no sibling argument in the
	 * same call may mutably borrow or mutate that Handle. Safe to emit a
	 * direct borrow (`&h.borrow().flat`) without cloning via `__handle_read`.
	 */
	public static function canBorrowImmutableHandleFieldArg(
		host:PlaceBorrowHost,
		arg:Null<IrExpr>,
		allArgs:Array<IrExpr>,
		argIndex:Int,
		paramOffset:Int,
		mutablePositions:Null<Array<Int>>
	):Bool {
		return PlaceBorrow.canBorrowImmutableHandleFieldArg(host, arg, allArgs, argIndex, paramOffset, mutablePositions);
	}
}

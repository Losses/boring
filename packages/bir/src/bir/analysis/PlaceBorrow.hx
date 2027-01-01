package bir.analysis;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.IrType;

/**
 * Root of a structured place path: either a local variable or `this`.
 */
enum PlaceRoot {
	PRLocal(id:Int, name:String);
	PRThis;
}

/**
 * A single projection step in a structured place path rooted at an `IrVar` or `this`.
 */
enum PlaceSegment {
	PSField(name:String);
	// Retains `indexExpr` for diagnostics and future constant-index precision;
	// `placePathsOverlap` conservatively treats any index overlap as conflicting.
	PSIndex(indexExpr:Null<IrExpr>);
}

/**
 * Target-neutral structured place path (e.g. `a.b[i].c` or `this.x`) rooted at `PlaceRoot`.
 */
typedef PlacePath = {
	root:PlaceRoot,
	segments:Array<PlaceSegment>
}

/**
 * Pair of argument indices whose extracted place paths overlap.
 */
typedef PlaceOverlapPair = {
	i:Int,
	j:Int
}

/**
 * Pure predicate and local-set callbacks consumed by `PlaceBorrow`.
 * Accepts only `bir.*` types so `packages/bir/` stays free of backend imports.
 */
typedef PlaceBorrowPredicates = {
	final symtab:IrSymtab;
	final substIds:Array<Int>;
	final optionNarrowingCount:Int;
	final sharedClosureArrays:Array<Int>;
	final sharedClosureScalars:Array<Int>;
	final closureBoxedIds:Array<Int>;
	final captureOwnedStringCopies:Array<Int>;
	final f64AccumLocals:Array<Int>;
	function stripWrap(e:IrExpr):IrExpr;
	function isNullType(ty:IrType):Bool;
	function isOwnedVecType(ty:IrType):Bool;
	function isTypeCopy(ty:IrType):Bool;
	function usesHandleIdentity(cls:IrClassDecl):Bool;
	function narrowedSubject(e:IrExpr):Null<IrExpr>;
	function localName(v:IrVar):String;
	function targetMentions(lhs:IrExpr, localId:Int):Bool;
}

/**
 * Pure target-neutral place-path extraction, prefix/overlap conflict detection,
 * and sibling-argument mutation-conflict analysis over `bir.IrAst`.
 *
 * Shared by target backend borrow checkers and the Beep `inout` exclusivity checker.
 */
class PlaceBorrow {
	public static function isHandleType(host:PlaceBorrowPredicates, ty:IrType):Bool {
		return switch (IrQueries.follow(ty, host.symtab)) {
			case TClass(fullName, _):
				final cls = host.symtab.findClass(fullName);
				cls != null && host.usesHandleIdentity(cls);
			case _: false;
		};
	}

	/**
	 * Extracts a structured `PlacePath` rooted at an `ELocal` or `EConst(ICThis)`
	 * with field and index projections. Returns `null` if the expression is not a place.
	 */
	public static function extractPlacePath(e:IrExpr, stripWrap:IrExpr->IrExpr):Null<PlacePath> {
		final segments:Array<PlaceSegment> = [];
		var cur = stripWrap(e);
		while (true) {
			switch (cur.kind) {
				case ELocal(v):
					segments.reverse();
					return {
						root: PRLocal(v.id, v.name),
						segments: segments
					};
				case EConst(ICThis):
					segments.reverse();
					return {
						root: PRThis,
						segments: segments
					};
				case EField(base, name, false) if (name != "length"):
					segments.push(PSField(name));
					cur = stripWrap(base);
				case EArray(arr, idx):
					segments.push(PSIndex(idx));
					cur = stripWrap(arr);
				case _:
					return null;
			}
		}
	}

	static function placeRootsEqual(a:PlaceRoot, b:PlaceRoot):Bool {
		return switch (a) {
			case PRLocal(idA, _):
				switch (b) {
					case PRLocal(idB, _): idA == idB;
					case PRThis: false;
				}
			case PRThis:
				switch (b) {
					case PRThis: true;
					case PRLocal(_, _): false;
				}
		};
	}

	/**
	 * Returns `true` when two structured place paths may alias or overlap:
	 * - Different roots (`x` vs `y`, `this` vs `x`) do not overlap.
	 * - Identical paths (`x` vs `x`, `a.b` vs `a.b`, `this.x` vs `this.x`) overlap.
	 * - Parent/child prefixes (`a` vs `a.b`, `this` vs `this.x`, `arr` vs `arr[i]`) overlap.
	 * - Disjoint sibling fields (`a.x` vs `a.y`, `this.x` vs `this.y`) do not overlap.
	 * - Dual array index borrows (`arr[i]` vs `arr[j]`) conservatively overlap.
	 */
	public static function placePathsOverlap(a:PlacePath, b:PlacePath):Bool {
		if (!placeRootsEqual(a.root, b.root)) {
			return false;
		}
		final minLen = a.segments.length < b.segments.length ? a.segments.length : b.segments.length;
		var i = 0;
		while (i < minLen) {
			switch (a.segments[i]) {
				case PSField(fa):
					switch (b.segments[i]) {
						case PSField(fb):
							if (fa != fb) {
								return false;
							}
						case PSIndex(_):
							return true;
					}
				case PSIndex(_):
					return true;
			}
			i = i + 1;
		}
		return true;
	}

	/**
	 * Convenience overlap check directly on two `IrExpr` place expressions.
	 * Returns `false` if either expression does not denote a local place.
	 */
	public static function exprPlacePathsOverlap(a:IrExpr, b:IrExpr, stripWrap:IrExpr->IrExpr):Bool {
		final pa = extractPlacePath(a, stripWrap);
		if (pa == null) {
			return false;
		}
		final pb = extractPlacePath(b, stripWrap);
		if (pb == null) {
			return false;
		}
		return placePathsOverlap(pa, pb);
	}

	/**
	 * Finds all argument index pairs `(i, j)` with `i < j` whose extracted
	 * place paths overlap. Used for `inout` exclusivity checking.
	 */
	public static function findOverlappingArgPairs(
		args:Array<IrExpr>,
		stripWrap:IrExpr->IrExpr
	):Array<PlaceOverlapPair> {
		final paths:Array<Null<PlacePath>> = [];
		for (a in args) {
			paths.push(extractPlacePath(a, stripWrap));
		}
		final conflicts:Array<PlaceOverlapPair> = [];
		var i = 0;
		while (i < paths.length) {
			final pi = paths[i];
			if (pi != null) {
				var j = i + 1;
				while (j < paths.length) {
					final pj = paths[j];
					if (pj != null && placePathsOverlap(pi, pj)) {
						conflicts.push({i: i, j: j});
					}
					j = j + 1;
				}
			}
			i = i + 1;
		}
		return conflicts;
	}

	/**
	 * Extracts the root `IrVar` and field names of a pure non-Handle,
	 * non-Option local/field chain, or `null` if any segment is disqualified.
	 */
	public static function nonRefCellFieldChain(
		host:PlaceBorrowPredicates,
		e:IrExpr
	):Null<{root:IrVar, fields:Array<String>}> {
		return switch (host.stripWrap(e).kind) {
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
				if (isHandleType(host, v.ty)) {
					return null;
				}
				{root: v, fields: []};
			case EField(base, name, false):
				if (name == "length" || host.isNullType(e.ty)) {
					return null;
				}
				if (isHandleType(host, e.ty)) {
					return null;
				}
				final baseChain = nonRefCellFieldChain(host, base);
				if (baseChain == null) {
					return null;
				}
				baseChain.fields.push(name);
				baseChain;
			case _:
				null;
		};
	}

	public static function nonRefCellChainRootLocal(host:PlaceBorrowPredicates, e:IrExpr):Null<IrVar> {
		return switch (host.stripWrap(e).kind) {
			case ELocal(v): v;
			case EField(base, _, false): nonRefCellChainRootLocal(host, base);
			case _: null;
		};
	}

	public static function structRefPlaceRootLocal(host:PlaceBorrowPredicates, e:IrExpr):Null<IrVar> {
		return switch (host.stripWrap(e).kind) {
			case ELocal(v): v;
			case EField(base, _, false): structRefPlaceRootLocal(host, base);
			case EArray(arr, _): structRefPlaceRootLocal(host, arr);
			case _: null;
		};
	}

	public static function exprMentionsLocal(e:IrExpr, localId:Int):Bool {
		var found = false;
		function walk(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (node.kind) {
				case ELocal(v) if (v.id == localId):
					found = true;
					return;
				case _:
			}
			LivenessMove.iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	public static function exprHasCallOrClosureMentioningLocal(
		host:PlaceBorrowPredicates,
		e:IrExpr,
		localId:Int
	):Bool {
		var found = false;
		function checkArg(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (host.stripWrap(node).kind) {
				case ELocal(v) if (v.id == localId):
					found = true;
					return;
				case EField(base, _, _) if (host.isTypeCopy(node.ty)):
					if (nonRefCellFieldChain(host, node) != null) {
						return;
					}
					checkArg(base);
					return;
				case EField(_, _, _):
					if (exprMentionsLocal(node, localId)) {
						found = true;
						return;
					}
				case _:
					LivenessMove.iterChildren(node, checkArg);
			}
		}
		function walk(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (node.kind) {
				case ECall(callee, callArgs):
					switch (host.stripWrap(callee).kind) {
						case EField(subj, methodName, _) if (LivenessMove.isReadOnlyRootMethod(methodName, host.symtab, subj.ty)):
							// Known read-only method on receiver does not mutate localId,
							// but still inspect receiver subexpressions for side effects.
							walk(subj);
						case _:
							if (exprMentionsLocal(callee, localId)) {
								found = true;
								return;
							}
							walk(callee);
					}
					for (ca in callArgs) {
						checkArg(ca);
					}
					return;
				case ENew(_, _, ctorArgs):
					for (ca in ctorArgs) {
						checkArg(ca);
					}
					return;
				case EFunction(_):
					if (exprMentionsLocal(node, localId)) {
						found = true;
						return;
					}
				case _:
			}
			LivenessMove.iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	public static function exprMutatesLocal(
		host:PlaceBorrowPredicates,
		e:Null<IrExpr>,
		localId:Int
	):Bool {
		var found = false;
		function walk(node:Null<IrExpr>):Void {
			if (found || node == null) {
				return;
			}
			switch (node.kind) {
				case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
					if (host.targetMentions(lhs, localId)) {
						found = true;
						return;
					}
					walk(lhs);
					walk(rhs);
					return;
				case EUnOp(UOIncrement | UODecrement, _, subj):
					if (host.targetMentions(subj, localId)) {
						found = true;
						return;
					}
					walk(subj);
					return;
				case _:
			}
			LivenessMove.iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	public static function siblingMayMutateChainRoot(
		host:PlaceBorrowPredicates,
		allArgs:Array<IrExpr>,
		argIndex:Int,
		rootId:Int,
		paramOffset:Int,
		mutablePositions:Null<Array<Int>>
	):Bool {
		for (j in 0...allArgs.length) {
			if (j == argIndex) {
				continue;
			}
			final sibling = allArgs[j];
			if (exprMutatesLocal(host, sibling, rootId)) {
				return true;
			}
			final sibParamIndex = j + paramOffset;
			if (mutablePositions != null && mutablePositions.indexOf(sibParamIndex) >= 0 && exprMentionsLocal(sibling, rootId)) {
				return true;
			}
			if (exprHasCallOrClosureMentioningLocal(host, sibling, rootId)) {
				return true;
			}
		}
		return false;
	}

	public static function canBorrowNonRefCellFieldChainArg(
		host:PlaceBorrowPredicates,
		arg:Null<IrExpr>,
		allArgs:Array<IrExpr>,
		argIndex:Int,
		paramOffset:Int,
		mutablePositions:Null<Array<Int>>
	):Bool {
		if (arg == null || host.isNullType(arg.ty)) {
			return false;
		}
		final chain = nonRefCellFieldChain(host, arg);
		if (chain == null || chain.fields.length == 0) {
			return false;
		}
		return !siblingMayMutateChainRoot(host, allArgs, argIndex, chain.root.id, paramOffset, mutablePositions);
	}

	/**
	 * True when `arg` is a non-null field read of a non-null Handle local
	 * and no sibling argument in the same call may mutably borrow or mutate
	 * that Handle.
	 */
	public static function canBorrowImmutableHandleFieldArg(
		host:PlaceBorrowPredicates,
		arg:Null<IrExpr>,
		allArgs:Array<IrExpr>,
		argIndex:Int,
		paramOffset:Int,
		mutablePositions:Null<Array<Int>>
	):Bool {
		if (arg == null || host.isNullType(arg.ty)) {
			return false;
		}
		return switch (host.stripWrap(arg).kind) {
			case EField(base, name, false) if (name != "length"):
				switch (host.stripWrap(base).kind) {
					case ELocal(v):
						if (host.substIds.indexOf(v.id) >= 0
							|| (host.optionNarrowingCount > 0 && host.narrowedSubject(base) != null)
							|| host.isNullType(v.ty)
							|| !isHandleType(host, v.ty)) {
							return false;
						}
						!siblingMayMutateChainRoot(host, allArgs, argIndex, v.id, paramOffset, mutablePositions);
					case _:
						false;
				}
			case _:
				false;
		};
	}
}

package brbr.targets.rust;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.IrType;

/**
 * Host interface satisfied by the Rust expression emitter (`RustExpr` in Wave 3C/3D)
 * so `RustPlaceBorrow` can run with zero circular dependencies.
 */
typedef PlaceBorrowHost = {
	final symtab:IrSymtab;
	final thisBindingName:String;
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
	function receiverNeedsRcBorrow(subj:IrExpr):Bool;
	function isBorrowedExpression(subj:IrExpr):Bool;
	function readOnlyReceiverText(subj:IrExpr):String;
	function narrowedSubject(e:IrExpr):Null<IrExpr>;
	function localName(v:IrVar):String;
	function targetMentions(lhs:IrExpr, localId:Int):Bool;
	function renderExpr(e:IrExpr):String;
}

/**
 * Centralized AST place-borrowing and mutation-conflict analysis for the
 * Rust backend. All pure non-RefCell field-chain checks, `&Struct` place
 * borrowing, owned Vec field index path extraction, and sibling-argument
 * mutation-conflict guards live here.
 *
 * Pure Boring migration of `rustcompiler/RustPlaceBorrow.hx`.
 */
class RustPlaceBorrow {
	static function isHandleType(host:PlaceBorrowHost, ty:IrType):Bool {
		return switch (IrQueries.follow(ty, host.symtab)) {
			case TClass(fullName, _):
				final cls = host.symtab.findClass(fullName);
				cls != null && host.usesHandleIdentity(cls);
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
				RustImports.toSnakeCase(host.localName(v));
			case EField(base, name, false):
				if (name == "length" || host.isNullType(e.ty)) {
					return null;
				}
				if (isHandleType(host, e.ty)) {
					return null;
				}
				final basePath = nonRefCellFieldChainPath(host, base);
				basePath == null ? null : basePath + "." + RustImports.toSnakeCase(name);
			case _:
				null;
		};
	}

	public static function nonRefCellChainRootLocal(host:PlaceBorrowHost, e:IrExpr):Null<IrVar> {
		return switch (host.stripWrap(e).kind) {
			case ELocal(v): v;
			case EField(base, _, false): nonRefCellChainRootLocal(host, base);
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
			iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	public static function exprHasCallOrClosureMentioningLocal(host:PlaceBorrowHost, e:IrExpr, localId:Int):Bool {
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
					if (nonRefCellFieldChainPath(host, node) != null) {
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
					iterChildren(node, checkArg);
			}
		}
		function walk(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (node.kind) {
				case ECall(callee, callArgs):
					walk(callee);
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
			iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	public static function exprMutatesLocal(host:PlaceBorrowHost, e:Null<IrExpr>, localId:Int):Bool {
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
			iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	public static function siblingMayMutateChainRoot(
		host:PlaceBorrowHost,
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
				if (isHandleType(host, v.ty)) {
					return null;
				}
				RustImports.toSnakeCase(host.localName(v));
			case EField(base, name, false):
				if (name == "length" || host.isNullType(e.ty)) {
					return null;
				}
				if (isHandleType(host, e.ty)) {
					return null;
				}
				final basePath = borrowStructRefPlacePath(host, base);
				basePath == null ? null : basePath + "." + RustImports.toSnakeCase(name);
			case EArray(arr, idx):
				if (host.isNullType(arr.ty) || !host.isOwnedVecType(arr.ty) || host.isNullType(e.ty)) {
					return null;
				}
				if (isHandleType(host, e.ty)) {
					return null;
				}
				final arrPath = borrowStructRefPlacePath(host, arr);
				if (arrPath == null) {
					return null;
				}
				final root = structRefPlaceRootLocal(host, arr);
				if (root != null && exprHasCallOrClosureMentioningLocal(host, idx, root.id)) {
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
		return switch (host.stripWrap(e).kind) {
			case ELocal(v): v;
			case EField(base, _, false): structRefPlaceRootLocal(host, base);
			case EArray(arr, _): structRefPlaceRootLocal(host, arr);
			case _: null;
		};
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
		final root = structRefPlaceRootLocal(host, arg);
		if (root != null) {
			return !siblingMayMutateChainRoot(host, allArgs, argIndex, root.id, paramOffset, mutablePositions);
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
		if (arg == null || host.isNullType(arg.ty)) {
			return false;
		}
		final path = nonRefCellFieldChainPath(host, arg);
		if (path == null || path.indexOf(".") < 0) {
			return false;
		}
		final root = nonRefCellChainRootLocal(host, arg);
		if (root == null) {
			return false;
		}
		return !siblingMayMutateChainRoot(host, allArgs, argIndex, root.id, paramOffset, mutablePositions);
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

package brbr.targets.rust;

import bir.IrAst.IrExpr;
import bir.IrAst.IrVar;
import bir.IrTypes.IrType;
import bir.analysis.LivenessMove;
import bir.analysis.LivenessMove.IntIntEntry as BirIntIntEntry;
import brbr.targets.rust.RustPlaceBorrow.PlaceBorrowHost;

typedef IntIntEntry = BirIntIntEntry;

/**
 * Host interface satisfied by the Rust expression lowering layer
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
 * Rust backend adapter over pure `bir.analysis.LivenessMove`.
 *
 * Delegates all target-neutral liveness, move-on-last-use, and borrow-alias
 * checks to `bir.analysis.LivenessMove`, keeping only Rust-specific
 * `Vec::with_capacity` capacity expression emission here.
 */
class RustLivenessMove {
	public static function isNonRefCellPlaceChain(host:LivenessMoveHost, e:IrExpr):Bool {
		return LivenessMove.isNonRefCellPlaceChain(host, e);
	}

	public static function placeRootLocalId(host:LivenessMoveHost, e:IrExpr):Int {
		return LivenessMove.placeRootLocalId(host, e);
	}

	public static function isPurePlaceChain(host:LivenessMoveHost, e:IrExpr):Bool {
		return LivenessMove.isPurePlaceChain(host, e);
	}

	public static function isReadOnlyRootMethod(name:String):Bool {
		return LivenessMove.isReadOnlyRootMethod(name);
	}

	public static function mutatesRootInRest(host:LivenessMoveHost, stmts:Array<IrExpr>, rootId:Int):Bool {
		return LivenessMove.mutatesRootInRest(host, stmts, rootId);
	}

	public static function isReadOnlyVecAliasExpr(host:LivenessMoveHost, node:IrExpr, aliasId:Int):Bool {
		return LivenessMove.isReadOnlyVecAliasExpr(host, node, aliasId);
	}

	public static function exprMentionsLocalId(node:IrExpr, id:Int):Bool {
		return LivenessMove.exprMentionsLocalId(node, id);
	}

	public static function canBorrowVecAlias(host:LivenessMoveHost, v:IrVar, init:IrExpr, rest:Array<IrExpr>):Bool {
		return LivenessMove.canBorrowVecAlias(host, v, init, rest);
	}

	public static function isReadOnlyElemMethod(name:String):Bool {
		return LivenessMove.isReadOnlyElemMethod(name);
	}

	public static function isReadOnlyBorrowedElemExpr(host:LivenessMoveHost, node:IrExpr, aliasId:Int):Bool {
		return LivenessMove.isReadOnlyBorrowedElemExpr(host, node, aliasId);
	}

	public static function canBorrowArrayElemAlias(host:LivenessMoveHost, v:IrVar, init:IrExpr, rest:Array<IrExpr>):Bool {
		return LivenessMove.canBorrowArrayElemAlias(host, v, init, rest);
	}

	public static function populateLastUseMoveIds(
		host:LivenessMoveHost,
		stmt:IrExpr,
		stmtIdx:Int,
		lastMentionIdx:Array<IntIntEntry>,
		blockLocalIds:Array<Int>
	):Void {
		LivenessMove.populateLastUseMoveIds(host, stmt, stmtIdx, lastMentionIdx, blockLocalIds);
	}

	public static function populateDeadOptionLocalIds(
		host:LivenessMoveHost,
		stmt:IrExpr,
		stmtIdx:Int,
		lastMentionIdx:Array<IntIntEntry>,
		optionBlockLocalIds:Array<Int>
	):Void {
		LivenessMove.populateDeadOptionLocalIds(host, stmt, stmtIdx, lastMentionIdx, optionBlockLocalIds);
	}

	public static function canMoveOptionMatchSubject(
		host:LivenessMoveHost,
		subject:IrExpr,
		narrowedBranch:IrExpr,
		otherBranch:Null<IrExpr>,
		prefixTail:Null<IrExpr>
	):Bool {
		return LivenessMove.canMoveOptionMatchSubject(host, subject, narrowedBranch, otherBranch, prefixTail);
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
				if (LivenessMove.placeRootLocalId(host, subj) == arrId) {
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
				if (LivenessMove.placeRootLocalId(host, b) == arrId) {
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
			if (!isStartZero || !LivenessMove.bodyListPushesToLocal(host, interval.body, v.id)) {
				return null;
			}
			final cap = pureBoundCapacityExpr(host, interval.bound, v.id);
			return cap == null ? null : {varId: v.id, expr: cap};
		}

		return switch (host.stripWrap(nextStmt).kind) {
			case ERangeFor(_, startExpr, endExpr, body):
				if (!LivenessMove.bodyPushesToLocal(host, body, v.id)) {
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

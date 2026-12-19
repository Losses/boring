package rustcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Expr.Binop;
import haxe.macro.Expr.Unop;
import haxe.macro.Type;
import haxe.macro.Type.TypedExpr;
import haxe.macro.TypedExprTools;
import StaticFieldHelper;

/**
    Per-block ownership, liveness, move-on-last-use, borrow-alias checks,
    and bounded-loop `Vec::with_capacity` capacity inference for the Rust
    backend.
**/
class RustLivenessMove {
    public static function isNonRefCellPlaceChain(re:RustExpr, e:TypedExpr):Bool {
        return switch (re.stripWrap(e).expr) {
            case TLocal(v):
                final isHandle = switch (Context.follow(v.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                !re.isNullType(v.t)
                && !re.sharedClosureArrays.exists(v.id)
                && !re.sharedClosureScalars.exists(v.id)
                && !isHandle;
            case TField(base, FInstance(_, _, _)) | TField(base, FAnon(_)):
                final isHandle = switch (Context.follow(e.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                !re.isNullType(e.t) && !isHandle && isNonRefCellPlaceChain(re, base);
            case _: false;
        };
    }

    public static function placeRootLocalId(re:RustExpr, e:TypedExpr):Int {
        return switch (re.stripWrap(e).expr) {
            case TLocal(v): v.id;
            case TField(base, _): placeRootLocalId(re, base);
            case TArray(base, _): placeRootLocalId(re, base);
            case _: -1;
        };
    }

    public static function isPurePlaceChain(re:RustExpr, e:TypedExpr):Bool {
        return switch (re.stripWrap(e).expr) {
            case TLocal(_): true;
            case TField(base, _): isPurePlaceChain(re, base);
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

    public static function mutatesRootInRest(re:RustExpr, stmts:Array<TypedExpr>, rootId:Int):Bool {
        if (rootId < 0)
            return false;
        var found = false;
        function walk(node:TypedExpr):Void {
            if (found)
                return;
            switch (re.stripWrap(node).expr) {
                case TFunction(_):
                    if (exprMentionsLocalId(node, rootId)) {
                        found = true;
                        return;
                    }
                    return;
                case TBinop(OpAssign, target, rhs) | TBinop(OpAssignOp(_), target, rhs):
                    if (placeRootLocalId(re, target) == rootId) {
                        found = true;
                        return;
                    }
                    walk(target);
                    walk(rhs);
                    return;
                case TUnop(OpIncrement | OpDecrement, _, target):
                    if (placeRootLocalId(re, target) == rootId) {
                        found = true;
                        return;
                    }
                    walk(target);
                    return;
                case TCall({expr: TField(subj, fa)}, args):
                    if (placeRootLocalId(re, subj) == rootId) {
                        if (!isPurePlaceChain(re, subj) || !isReadOnlyRootMethod(re.fieldName(fa))) {
                            found = true;
                            return;
                        }
                        for (a in args)
                            walk(a);
                        return;
                    }
                case TField(subj, _):
                    if (isPurePlaceChain(re, subj) && placeRootLocalId(re, subj) == rootId)
                        return;
                case TArray(subj, idx):
                    if (isPurePlaceChain(re, subj) && placeRootLocalId(re, subj) == rootId) {
                        walk(idx);
                        return;
                    }
                case TFor(_, iter, body):
                    if (isPurePlaceChain(re, iter) && placeRootLocalId(re, iter) == rootId) {
                        walk(body);
                        return;
                    }
                case TLocal(v) if (v.id == rootId):
                    found = true;
                    return;
                case _:
            }
            TypedExprTools.iter(node, walk);
        }
        for (s in stmts) {
            walk(s);
            if (found)
                return true;
        }
        return false;
    }

    public static function isReadOnlyVecAliasExpr(re:RustExpr, node:TypedExpr, aliasId:Int):Bool {
        var ok = true;
        function walk(e:TypedExpr):Void {
            if (!ok)
                return;
            switch (re.stripWrap(e).expr) {
                case TFunction(_):
                    if (exprMentionsLocalId(e, aliasId)) {
                        ok = false;
                    }
                    return;
                case TField(subj, fa):
                    switch (re.stripWrap(subj).expr) {
                        case TLocal(v) if (v.id == aliasId):
                            if (re.fieldName(fa) != "length") {
                                ok = false;
                            }
                            return;
                        case _:
                    }
                case TCall({expr: TField(subj, fa)}, args):
                    switch (re.stripWrap(subj).expr) {
                        case TLocal(v) if (v.id == aliasId):
                            final fn = re.fieldName(fa);
                            if (fn != "iterator" && fn != "keyValueIterator" && fn != "get") {
                                ok = false;
                                return;
                            }
                            for (a in args)
                                walk(a);
                            return;
                        case _:
                    }
                case TArray(subj, idx):
                    switch (re.stripWrap(subj).expr) {
                        case TLocal(v) if (v.id == aliasId):
                            walk(idx);
                            return;
                        case _:
                    }
                case TBinop(OpAssign, target, rhs) | TBinop(OpAssignOp(_), target, rhs):
                    if (placeRootLocalId(re, target) == aliasId) {
                        ok = false;
                        return;
                    }
                    switch (re.stripWrap(target).expr) {
                        case TArray(subj, _):
                            switch (re.stripWrap(subj).expr) {
                                case TLocal(v) if (v.id == aliasId):
                                    ok = false;
                                    return;
                                case _:
                            }
                        case _:
                    }
                    walk(target);
                    walk(rhs);
                    return;
                case TLocal(v) if (v.id == aliasId):
                    ok = false;
                    return;
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(node);
        return ok;
    }

    public static function exprMentionsLocalId(node:TypedExpr, id:Int):Bool {
        var found = false;
        function walk(e:TypedExpr):Void {
            if (found)
                return;
            switch (e.expr) {
                case TLocal(v) if (v.id == id):
                    found = true;
                    return;
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(node);
        return found;
    }

    public static function canBorrowVecAlias(re:RustExpr, v:TVar, init:TypedExpr, rest:Array<TypedExpr>):Bool {
        if (!re.isOwnedVecType(v.t) || re.isTypeCopy(v.t) || re.isNullType(v.t) || re.mutated.exists(v.id))
            return false;
        if (rest.length == 0)
            return false;
        final inner = re.stripWrap(init);
        final placeOk = switch (inner.expr) {
            case TLocal(src):
                !re.paramVarIds.exists(src.id)
                && !re.isBorrowedLocal(src)
                && !re.borrowedLoopVarIds.exists(src.id)
                && !re.borrowedVecAliasIds.exists(src.id)
                && !re.borrowedArrayElemIds.exists(src.id)
                && !re.sharedClosureArrays.exists(src.id)
                && !re.sharedClosureScalars.exists(src.id)
                && !re.isNullType(src.t);
            case TField(base, FInstance(_, _, _)) | TField(base, FAnon(_)):
                isNonRefCellPlaceChain(re, base);
            case _: false;
        };
        if (!placeOk)
            return false;
        final rootId = placeRootLocalId(re, inner);
        if (mutatesRootInRest(re, rest, rootId))
            return false;
        var seen = false;
        for (s in rest) {
            if (!isReadOnlyVecAliasExpr(re, s, v.id))
                return false;
            if (exprMentionsLocalId(s, v.id))
                seen = true;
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

    public static function isReadOnlyBorrowedElemExpr(re:RustExpr, node:TypedExpr, aliasId:Int):Bool {
        var ok = true;
        function walk(e:TypedExpr):Void {
            if (!ok)
                return;
            switch (re.stripWrap(e).expr) {
                case TFunction(_):
                    if (exprMentionsLocalId(e, aliasId))
                        ok = false;
                    return;
                case TBinop(OpAssign, target, rhs) | TBinop(OpAssignOp(_), target, rhs):
                    if (placeRootLocalId(re, target) == aliasId) {
                        ok = false;
                        return;
                    }
                    walk(target);
                    walk(rhs);
                    return;
                case TUnop(OpIncrement | OpDecrement, _, target):
                    if (placeRootLocalId(re, target) == aliasId) {
                        ok = false;
                        return;
                    }
                    walk(target);
                    return;
                case TCall({expr: TField(subj, fa)}, args):
                    if (placeRootLocalId(re, subj) == aliasId) {
                        if (!isPurePlaceChain(re, subj) || !isReadOnlyElemMethod(re.fieldName(fa))) {
                            ok = false;
                            return;
                        }
                        for (a in args)
                            walk(a);
                        return;
                    }
                case TField(subj, _):
                    if (isPurePlaceChain(re, subj) && placeRootLocalId(re, subj) == aliasId) {
                        return;
                    }
                case TLocal(v) if (v.id == aliasId):
                    ok = false;
                    return;
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(node);
        return ok;
    }

    public static function canBorrowArrayElemAlias(re:RustExpr, v:TVar, init:TypedExpr, rest:Array<TypedExpr>):Bool {
        if (re.isTypeCopy(v.t) || re.isNullType(v.t) || re.mutated.exists(v.id))
            return false;
        if (rest.length == 0)
            return false;
        switch (Context.follow(v.t)) {
            case TInst(c, _) if (RustDecl.usesHandleIdentity(c.get()) || c.get().isInterface):
                return false;
            case _:
        }
        final arr = switch (re.stripWrap(init).expr) {
            case TArray(a, _): a;
            case _: return false;
        };
        if (re.mapBackingReceiver(arr) != null || re.staticGuardOfNullable(arr, false) != null)
            return false;
        final arrInner = re.stripWrap(arr);
        final arrOk = switch (arrInner.expr) {
            case TLocal(arrVar):
                !re.sharedClosureArrays.exists(arrVar.id)
                && !re.sharedClosureScalars.exists(arrVar.id)
                && !re.isNullType(arrVar.t);
            case TField(base, FInstance(_, _, _)) | TField(base, FAnon(_)):
                isNonRefCellPlaceChain(re, base);
            case _: false;
        };
        if (!arrOk)
            return false;
        final rootId = placeRootLocalId(re, arrInner);
        if (mutatesRootInRest(re, rest, rootId))
            return false;
        var seen = false;
        for (s in rest) {
            if (!isReadOnlyBorrowedElemExpr(re, s, v.id))
                return false;
            if (exprMentionsLocalId(s, v.id))
                seen = true;
        }
        return seen;
    }

    public static function populateLastUseMoveIds(
        re:RustExpr,
        stmt:TypedExpr,
        stmtIdx:Int,
        lastMentionIdx:Map<Int, Int>,
        blockLocalIds:Map<Int, Bool>
    ):Void {
        re.lastUseMoveIds.clear();
        switch (re.stripWrap(stmt).expr) {
            case TWhile(_, _, _) | TFor(_, _, _) | TFunction(_):
                return;
            case _:
        }
        final counts:Map<Int, Int> = [];
        final unsafe:Map<Int, Bool> = [];
        var inNestedControl = false;
        function collect(node:TypedExpr):Void {
            switch (node.expr) {
                case TWhile(_, _, _) | TFor(_, _, _) | TFunction(_):
                    final prev = inNestedControl;
                    inNestedControl = true;
                    TypedExprTools.iter(node, collect);
                    inNestedControl = prev;
                    return;
                case TLocal(v):
                    if (inNestedControl) {
                        unsafe.set(v.id, true);
                    } else if (blockLocalIds.exists(v.id)
                        && (!re.paramVarIds.exists(v.id) || re.ownedNonCopyParamIds.exists(v.id))
                        && !re.isBorrowedLocal(v)
                        && !re.borrowedLoopVarIds.exists(v.id)
                        && !re.borrowedVecAliasIds.exists(v.id)
                        && !re.borrowedArrayElemIds.exists(v.id)
                        && !re.sharedClosureArrays.exists(v.id)
                        && !re.sharedClosureScalars.exists(v.id)) {
                        counts.set(v.id, (counts.exists(v.id) ? counts.get(v.id) : 0) + 1);
                    }
                    return;
                case _:
            }
            TypedExprTools.iter(node, collect);
        }
        collect(stmt);
        for (id => c in counts) {
            if (c != 1 || unsafe.exists(id))
                continue;
            final lastIdx = lastMentionIdx.exists(id) ? lastMentionIdx.get(id) : -1;
            if (lastIdx <= stmtIdx)
                re.lastUseMoveIds.set(id, true);
        }
    }

    public static function populateDeadOptionLocalIds(
        re:RustExpr,
        stmt:TypedExpr,
        stmtIdx:Int,
        lastMentionIdx:Map<Int, Int>,
        optionBlockLocalIds:Map<Int, Bool>
    ):Void {
        re.deadOptionLocalIds.clear();
        switch (re.stripWrap(stmt).expr) {
            case TWhile(_, _, _) | TFor(_, _, _) | TFunction(_):
                return;
            case _:
        }
        for (id in optionBlockLocalIds.keys()) {
            final lastIdx = lastMentionIdx.exists(id) ? lastMentionIdx.get(id) : -1;
            if (lastIdx <= stmtIdx)
                re.deadOptionLocalIds.set(id, true);
        }
    }

    public static function canMoveOptionMatchSubject(
        re:RustExpr,
        subject:TypedExpr,
        narrowedBranch:TypedExpr,
        otherBranch:Null<TypedExpr>,
        prefixTail:Null<TypedExpr>
    ):Bool {
        final v = switch (re.stripWrap(subject).expr) {
            case TLocal(local): local;
            case _: return false;
        };
        if (!re.deadOptionLocalIds.exists(v.id))
            return false;
        if (re.isTypeCopy(re.getNullInnerType(subject.t)) || re.isBorrowedOptVecParamLocal(v))
            return false;
        if ((re.paramVarIds.exists(v.id) && !re.ownedNonCopyParamIds.exists(v.id))
            || re.isBorrowedLocal(v)
            || re.borrowedLoopVarIds.exists(v.id)
            || re.borrowedVecAliasIds.exists(v.id)
            || re.borrowedArrayElemIds.exists(v.id)
            || re.sharedClosureArrays.exists(v.id)
            || re.sharedClosureScalars.exists(v.id))
            return false;
        function refsVar(node:Null<TypedExpr>):Bool {
            if (node == null)
                return false;
            var hit = false;
            function scan(e:TypedExpr):Void {
                if (hit)
                    return;
                switch (e.expr) {
                    case TLocal(lv) if (lv.id == v.id):
                        hit = true;
                        return;
                    case _:
                        TypedExprTools.iter(e, scan);
                }
            }
            scan(node);
            return hit;
        }
        if (refsVar(prefixTail) || refsVar(otherBranch))
            return false;
        function isDirectLocal(e:TypedExpr):Bool {
            return switch (re.stripWrap(e).expr) {
                case TLocal(lv): lv.id == v.id;
                case _: false;
            };
        }
        final stripped = re.stripWrap(narrowedBranch);
        if (isDirectLocal(stripped))
            return true;
        return switch (stripped.expr) {
            case TReturn(ret) if (ret != null): isDirectLocal(ret);
            case TBlock(stmts) if (stmts.length == 1):
                switch (re.stripWrap(stmts[0]).expr) {
                    case TReturn(ret) if (ret != null): isDirectLocal(ret);
                    case _: isDirectLocal(stmts[0]);
                }
            case _: false;
        };
    }

    static function bodyPushesToLocal(re:RustExpr, body:TypedExpr, localId:Int):Bool {
        var found = false;
        function walk(node:TypedExpr):Void {
            if (found || node == null)
                return;
            switch (re.stripWrap(node).expr) {
                case TCall({expr: TField(subj, fa)}, _):
                    switch (re.stripWrap(subj).expr) {
                        case TLocal(v) if (v.id == localId && re.fieldName(fa) == "push"):
                            found = true;
                            return;
                        case _:
                    }
                case _:
            }
            TypedExprTools.iter(node, walk);
        }
        walk(body);
        return found;
    }

    static function bodyListPushesToLocal(re:RustExpr, stmts:Array<TypedExpr>, localId:Int):Bool {
        for (s in stmts) {
            if (bodyPushesToLocal(re, s, localId))
                return true;
        }
        return false;
    }

    static function pureBoundCapacityExpr(re:RustExpr, bound:TypedExpr, arrId:Int):Null<String> {
        final b = re.stripWrap(bound);
        return switch (b.expr) {
            case TConst(TInt(n)):
                n > 0 ? Std.string(n) : null;
            case TField(subj, fa) if (re.fieldName(fa) == "length"):
                if (EnumQueryExpander.collectionEnum(subj) != null)
                    return null;
                if (!re.isOwnedVecType(subj.t))
                    return null;
                if (placeRootLocalId(re, subj) == arrId)
                    return null;
                final path = RustPlaceBorrow.nonRefCellFieldChainPath(re, subj);
                path == null ? null : path + ".len()";
            case TLocal(bv):
                if (bv.id == arrId
                    || re.subst.exists(bv.id)
                    || re.sharedClosureScalars.exists(bv.id)
                    || re.isNullType(bv.t)
                    || !re.isIntType(bv.t))
                    return null;
                final name = RustImports.toSnakeCase(re.localName(bv));
                "usize::try_from(" + name + ").unwrap_or(0)";
            case TField(_, FInstance(_, _, _) | FAnon(_)):
                if (re.isNullType(b.t) || !re.isIntType(b.t))
                    return null;
                if (placeRootLocalId(re, b) == arrId)
                    return null;
                final path = RustPlaceBorrow.nonRefCellFieldChainPath(re, b);
                path == null ? null : "usize::try_from(" + path + ").unwrap_or(0)";
            case _:
                null;
        };
    }

    /**
        inferVecCapacityHint: when `declStmt` declares an empty owned `Vec<T>`
        (`var arr:Array<T> = [];`) and `nextStmt` is immediately a bounded
        range loop (`0...n`) or array/slice iteration loop that pushes into
        `arr`, returns a pure `usize` capacity expression for
        `Vec::with_capacity(...)`. Returns null if the bound has side effects,
        borrows a `RefCell`, or cannot be safely evaluated at declaration time.
    **/
    public static function inferVecCapacityHint(
        re:RustExpr,
        declStmt:TypedExpr,
        nextStmt:TypedExpr
    ):Null<{varId:Int, expr:String}> {
        final v = switch (declStmt.expr) {
            case TVar(local, init) if (init != null):
                final isEmptyArray = switch (re.stripWrap(init).expr) {
                    case TArrayDecl(elems): elems.length == 0;
                    case TNew(c, _, args): args.length == 0 && re.isArrayClass(c.get());
                    case _: false;
                };
                if (!isEmptyArray)
                    return null;
                local;
            case _:
                return null;
        };
        if (re.isNullType(v.t)
            || !re.isOwnedVecType(v.t)
            || StaticFieldHelper.isReadOnlyArrayType(v.t)
            || re.sharedClosureArrays.exists(v.id)
            || re.reassignedLocals.exists(v.id))
            return null;
        final rustType = re.types.of(v.t, false);
        if (!StringTools.startsWith(rustType, "Vec<"))
            return null;

        final interval = re.matchInterval(nextStmt);
        if (interval != null) {
            final isStartZero = switch (re.stripWrap(interval.start).expr) {
                case TConst(TInt(0)): true;
                case _: false;
            };
            if (!isStartZero || !bodyListPushesToLocal(re, interval.body, v.id))
                return null;
            final cap = pureBoundCapacityExpr(re, interval.bound, v.id);
            return cap == null ? null : {varId: v.id, expr: cap};
        }

        return switch (re.stripWrap(nextStmt).expr) {
            case TFor(_, iter, body):
                if (!bodyPushesToLocal(re, body, v.id))
                    return null;
                final it = re.stripWrap(iter);
                switch (it.expr) {
                    case TBinop(OpInterval, start, end):
                        final isStartZero = switch (re.stripWrap(start).expr) {
                            case TConst(TInt(0)): true;
                            case _: false;
                        };
                        if (!isStartZero)
                            return null;
                        final cap = pureBoundCapacityExpr(re, end, v.id);
                        cap == null ? null : {varId: v.id, expr: cap};
                    case TLocal(_) | TField(_, FInstance(_, _, _) | FAnon(_)):
                        if (!re.isOwnedVecType(it.t) || placeRootLocalId(re, it) == v.id)
                            return null;
                        final path = RustPlaceBorrow.nonRefCellFieldChainPath(re, it);
                        path == null ? null : {varId: v.id, expr: path + ".len()"};
                    case _:
                        null;
                }
            case _:
                null;
        };
    }
}
#end

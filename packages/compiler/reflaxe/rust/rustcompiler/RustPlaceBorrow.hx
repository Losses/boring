package rustcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Expr.Binop;
import haxe.macro.Expr.Unop;
import haxe.macro.Type;
import haxe.macro.Type.TypedExpr;
import haxe.macro.TypedExprTools;

/**
    Centralized AST place-borrowing and mutation-conflict analysis for the
    Rust backend. All pure non-RefCell field-chain checks, `&Struct` place
    borrowing, owned Vec field index path extraction, and sibling-argument
    mutation-conflict guards live here so `RustExpr` delegates cleanly.
**/
class RustPlaceBorrow {
    /**
        ownedVecFieldIndexPath: the bare field path of an owned non-Copy
        Vec field read (e.g. `self.keys`), or null. The value read of such a
        field clones the whole container at the read site; indexing wants
        the field in place so the element-read clone alone covers the read.
    **/
    public static function ownedVecFieldIndexPath(re:RustExpr, arr:TypedExpr):Null<String> {
        if (re.isNullType(arr.t))
            return null;
        if (!re.isOwnedVecType(arr.t))
            return null;
        return switch (re.stripWrap(arr).expr) {
            case TField(subj, FInstance(_, _, cf)):
                final name = cf.get().name;
                if (name == "length")
                    return null;
                if (re.isTypeCopy(cf.get().type) || re.isNullType(cf.get().type))
                    return null;
                final thisField = switch (re.stripWrap(subj).expr) {
                    case TConst(TThis): true;
                    case _: false;
                };
                if (thisField) {
                    final access = re.receiverNeedsRcBorrow(subj) ? re.expr(subj) + ".borrow()" : re.expr(subj);
                    return access + "." + RustImports.toSnakeCase(name);
                }
                final chainPath = nonRefCellFieldChainPath(re, subj);
                if (chainPath != null)
                    return chainPath + "." + RustImports.toSnakeCase(name);
                if (re.isBorrowedExpression(subj))
                    return re.readOnlyReceiverText(subj) + "." + RustImports.toSnakeCase(name);
                return null;
            case _:
                return null;
        };
    }

    /**
        nonRefCellFieldChainPath: renders a pure non-Handle, non-Option
        local/field chain directly (e.g. `plan.line_solution`) so indexing a
        nested Vec field borrows the place without cloning intermediate structs
        or the outer Vec. (NonHandleFieldVecIndexBorrow)
    **/
    public static function nonRefCellFieldChainPath(re:RustExpr, e:TypedExpr):Null<String> {
        return switch (re.stripWrap(e).expr) {
            case TLocal(v):
                if (re.subst.exists(v.id)
                    || (re.optionNarrowings.length > 0 && re.narrowedSubject(e) != null)
                    || re.sharedClosureArrays.exists(v.id)
                    || re.sharedClosureScalars.exists(v.id)
                    || re.captureOwnedStringCopies.exists(v.id)
                    || re.f64AccumLocals.exists(v.id)
                    || re.isNullType(v.t))
                    return null;
                final isHandle = switch (Context.follow(v.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                if (isHandle) return null;
                RustImports.toSnakeCase(re.localName(v));
            case TField(base, FInstance(_, _, cf)):
                if (cf.get().name == "length" || re.isNullType(e.t) || re.isNullType(cf.get().type)) return null;
                final isHandle = switch (Context.follow(e.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                if (isHandle) return null;
                final basePath = nonRefCellFieldChainPath(re, base);
                basePath == null ? null : basePath + "." + RustImports.toSnakeCase(cf.get().name);
            case TField(base, FAnon(cf)):
                if (cf.get().name == "length" || re.isNullType(e.t) || re.isNullType(cf.get().type)) return null;
                final isHandle = switch (Context.follow(e.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                if (isHandle) return null;
                final basePath = nonRefCellFieldChainPath(re, base);
                basePath == null ? null : basePath + "." + RustImports.toSnakeCase(cf.get().name);
            case _:
                null;
        };
    }

    public static function nonRefCellChainRootLocal(re:RustExpr, e:TypedExpr):Null<TVar> {
        return switch (re.stripWrap(e).expr) {
            case TLocal(v): v;
            case TField(base, FInstance(_, _, _) | FAnon(_)): nonRefCellChainRootLocal(re, base);
            case _: null;
        };
    }

    public static function exprMentionsLocal(e:TypedExpr, localId:Int):Bool {
        var found = false;
        function walk(node:TypedExpr):Void {
            if (found)
                return;
            switch (node.expr) {
                case TLocal(v) if (v.id == localId):
                    found = true;
                    return;
                case _:
            }
            TypedExprTools.iter(node, walk);
        }
        walk(e);
        return found;
    }

    public static function exprHasCallOrClosureMentioningLocal(re:RustExpr, e:TypedExpr, localId:Int):Bool {
        var found = false;
        function checkArg(node:TypedExpr):Void {
            if (found)
                return;
            switch (re.stripWrap(node).expr) {
                case TLocal(v) if (v.id == localId):
                    found = true;
                    return;
                case TField(base, _) if (re.isTypeCopy(node.t)):
                    if (nonRefCellFieldChainPath(re, node) != null)
                        return;
                    checkArg(base);
                    return;
                case TField(_, _):
                    if (exprMentionsLocal(node, localId)) {
                        found = true;
                        return;
                    }
                case _:
                    TypedExprTools.iter(node, checkArg);
            }
        }
        function walk(node:TypedExpr):Void {
            if (found)
                return;
            switch (node.expr) {
                case TCall(callee, callArgs):
                    walk(callee);
                    for (ca in callArgs)
                        checkArg(ca);
                    return;
                case TNew(_, _, ctorArgs):
                    for (ca in ctorArgs)
                        checkArg(ca);
                    return;
                case TFunction(_):
                    if (exprMentionsLocal(node, localId)) {
                        found = true;
                        return;
                    }
                case _:
            }
            TypedExprTools.iter(node, walk);
        }
        walk(e);
        return found;
    }

    public static function exprMutatesLocal(re:RustExpr, e:TypedExpr, localId:Int):Bool {
        var found = false;
        function walk(node:TypedExpr):Void {
            if (found || node == null)
                return;
            switch (node.expr) {
                case TBinop(OpAssign | OpAssignOp(_), lhs, rhs):
                    if (re.targetMentions(lhs, localId)) {
                        found = true;
                        return;
                    }
                    walk(lhs);
                    walk(rhs);
                    return;
                case TUnop(OpIncrement | OpDecrement, _, subj):
                    if (re.targetMentions(subj, localId)) {
                        found = true;
                        return;
                    }
                    walk(subj);
                    return;
                case _:
            }
            TypedExprTools.iter(node, walk);
        }
        walk(e);
        return found;
    }

    public static function siblingMayMutateChainRoot(
        re:RustExpr,
        allArgs:Array<TypedExpr>,
        argIndex:Int,
        rootId:Int,
        paramOffset:Int,
        mutablePositions:Null<Array<Int>>
    ):Bool {
        for (j in 0...allArgs.length) {
            if (j == argIndex)
                continue;
            final sibling = allArgs[j];
            if (exprMutatesLocal(re, sibling, rootId))
                return true;
            final sibParamIndex = j + paramOffset;
            if (mutablePositions != null && mutablePositions.indexOf(sibParamIndex) >= 0 && exprMentionsLocal(sibling, rootId))
                return true;
            if (exprHasCallOrClosureMentioningLocal(re, sibling, rootId))
                return true;
        }
        return false;
    }

    public static function borrowStructRefPlacePath(re:RustExpr, e:TypedExpr):Null<String> {
        return switch (re.stripWrap(e).expr) {
            case TConst(TThis):
                re.thisBindingName;
            case TLocal(v):
                if (re.subst.exists(v.id)
                    || (re.optionNarrowings.length > 0 && re.narrowedSubject(e) != null)
                    || re.sharedClosureArrays.exists(v.id)
                    || re.sharedClosureScalars.exists(v.id)
                    || re.captureOwnedStringCopies.exists(v.id)
                    || re.f64AccumLocals.exists(v.id)
                    || re.isNullType(v.t))
                    return null;
                final isHandle = switch (Context.follow(v.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                if (isHandle) return null;
                RustImports.toSnakeCase(re.localName(v));
            case TField(base, FInstance(_, _, cf)):
                if (cf.get().name == "length" || re.isNullType(e.t) || re.isNullType(cf.get().type)) return null;
                final isHandle = switch (Context.follow(e.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                if (isHandle) return null;
                final basePath = borrowStructRefPlacePath(re, base);
                basePath == null ? null : basePath + "." + RustImports.toSnakeCase(cf.get().name);
            case TField(base, FAnon(cf)):
                if (cf.get().name == "length" || re.isNullType(e.t) || re.isNullType(cf.get().type)) return null;
                final isHandle = switch (Context.follow(e.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                if (isHandle) return null;
                final basePath = borrowStructRefPlacePath(re, base);
                basePath == null ? null : basePath + "." + RustImports.toSnakeCase(cf.get().name);
            case TArray(arr, idx):
                if (re.isNullType(arr.t) || !re.isOwnedVecType(arr.t) || re.isNullType(e.t)) return null;
                final isHandle = switch (Context.follow(e.t)) {
                    case TInst(c, _): RustDecl.usesHandleIdentity(c.get());
                    case _: false;
                };
                if (isHandle) return null;
                final arrPath = borrowStructRefPlacePath(re, arr);
                if (arrPath == null) return null;
                final root = structRefPlaceRootLocal(re, arr);
                if (root != null && exprHasCallOrClosureMentioningLocal(re, idx, root.id)) return null;
                final idxStr = re.expr(idx);
                if (StringTools.contains(idxStr, "?") || StringTools.contains(idxStr, ".borrow_mut()")) return null;
                arrPath + "[usize::try_from(" + idxStr + ").unwrap_or(0)]";
            case _:
                null;
        };
    }

    public static function structRefPlaceRootLocal(re:RustExpr, e:TypedExpr):Null<TVar> {
        return switch (re.stripWrap(e).expr) {
            case TLocal(v): v;
            case TField(base, FInstance(_, _, _) | FAnon(_)): structRefPlaceRootLocal(re, base);
            case TArray(arr, _): structRefPlaceRootLocal(re, arr);
            case _: null;
        };
    }

    public static function canBorrowStructRefPlaceArg(
        re:RustExpr,
        arg:TypedExpr,
        allArgs:Array<TypedExpr>,
        argIndex:Int,
        paramOffset:Int,
        mutablePositions:Null<Array<Int>>
    ):Bool {
        if (arg == null || re.isNullType(arg.t))
            return false;
        final path = borrowStructRefPlacePath(re, arg);
        if (path == null || (path.indexOf(".") < 0 && path.indexOf("[") < 0))
            return false;
        final root = structRefPlaceRootLocal(re, arg);
        if (root != null)
            return !siblingMayMutateChainRoot(re, allArgs, argIndex, root.id, paramOffset, mutablePositions);
        return true;
    }

    public static function canBorrowNonRefCellFieldChainArg(
        re:RustExpr,
        arg:TypedExpr,
        allArgs:Array<TypedExpr>,
        argIndex:Int,
        paramOffset:Int,
        mutablePositions:Null<Array<Int>>
    ):Bool {
        if (arg == null || re.isNullType(arg.t))
            return false;
        final path = nonRefCellFieldChainPath(re, arg);
        if (path == null || path.indexOf(".") < 0)
            return false;
        final root = nonRefCellChainRootLocal(re, arg);
        if (root == null)
            return false;
        return !siblingMayMutateChainRoot(re, allArgs, argIndex, root.id, paramOffset, mutablePositions);
    }
}
#end

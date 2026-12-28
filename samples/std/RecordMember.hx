package std;

#if macro
import haxe.macro.Context;
import haxe.macro.Expr;
import haxe.macro.Type;

/**
 * Stage 1 build macro for the printed member of class records
 * (docs/specs/features/31-record-tostring-member.md). The generated field
 * carries a marker so Kotlin can keep its native data-class synthesis.
 */
class RecordMember {
    macro public static function build():Array<Field> {
        final fields = Context.getBuildFields();
        final localClass = Context.getLocalClass();
        if (localClass == null) {
            return fields;
        }
        final cls = localClass.get();
        // Feature spec 40 ruling 4: the stage 1 reference build rewrites
        // payload-enum Std.string operands into the labeled switch; the
        // generated targets keep the interception of feature spec 34 and
        // never define boring_oracle.
        if (Context.defined("boring_oracle")) {
            EnumText.rewriteStringCalls(fields);
            rewriteCrossSiteDefaults(fields);
        }
        // Spec 32 rule 2: the bare-name singleton form belongs to a class
        // with no instance fields. A field-carrying class whose constructor
        // parameters all hold defaults constructs with zero arguments too,
        // and keeps the spec 31 labeled form through @:dataClass instead.
        final singleton = !declaresInstanceFields(fields) && hasSelfConstructionStatic(fields, cls);
        if (!singleton && !cls.meta.has(":dataClass")) {
            return fields;
        }

        for (field in fields) {
            if (field.name != "toString") {
                continue;
            }
            switch (field.kind) {
                case FFun(fun) if (fun.args.length == 0):
                    return fields;
                case _:
            }
        }

        if (singleton) {
            final pos = Context.currentPos();
            final body:Expr = {
                expr: EBlock([
                    {
                        expr: EReturn({expr: EConst(CString(cls.name)), pos: pos}),
                        pos: pos
                    }
                ]),
                pos: pos
            };
            fields.push({
                name: "toString",
                doc: "Synthesized singleton printed form.",
                meta: [{name: ":recordMember", params: [], pos: pos}],
                access: [APublic],
                kind: FFun({args: [], ret: macro :String, expr: body}),
                pos: pos
            });
            return fields;
        }

        final shape = RecordShape.local(fields);
        final pos = Context.currentPos();
        final receiver:Expr = {expr: EConst(CIdent("this")), pos: pos};
        final printed = RecordShape.assemble(receiver, shape);
        final body:Expr = {
            expr: EBlock([{expr: EReturn(printed), pos: pos}]),
            pos: pos
        };
        fields.push({
            name: "toString",
            doc: "Synthesized record printed form.",
            meta: [{name: ":recordMember", params: [], pos: pos}],
            access: [APublic],
            kind: FFun({args: [], ret: macro :String, expr: body}),
            pos: pos
        });
        return fields;
    }

    static function hasSelfConstructionStatic(fields:Array<Field>, cls:ClassType):Bool {
        for (field in fields) {
            if (field.access.indexOf(AStatic) < 0 || field.access.indexOf(AFinal) < 0) {
                continue;
            }
            final declared:Null<ComplexType> = switch (field.kind) {
                case FVar(type, _): type;
                case _: null;
            };
            final initializer:Null<Expr> = switch (field.kind) {
                case FVar(_, expr): expr;
                case _: null;
            };
            if (declared == null || initializer == null) {
                continue;
            }
            final declaredType = Context.follow(Context.resolveType(declared, field.pos));
            final unwrapped = stripDecorations(initializer);
            switch (unwrapped.expr) {
                case ENew(path, args) if (args.length == 0):
                    final constructedType = Context.follow(Context.resolveType(TPath(path), unwrapped.pos));
                    if (isLocalClass(declaredType, cls) && isLocalClass(constructedType, cls)) {
                        return true;
                    }
                case _:
            }
        }
        return false;
    }

    static function declaresInstanceFields(fields:Array<Field>):Bool {
        for (field in fields) {
            if (field.access.indexOf(AStatic) >= 0) {
                continue;
            }
            switch (field.kind) {
                case FVar(_, _) | FProp(_, _, _, _):
                    return true;
                case _:
            }
        }
        return false;
    }

    static function isLocalClass(type:Type, cls:ClassType):Bool {
        return switch (type) {
            case TInst(ref, _): final other = ref.get(); other.module == cls.module && other.name == cls.name;
            case _:
                false;
        };
    }


    /**
     * Spec 22 stage-1 normalization: in plain Haxe execution (`boring_oracle`),
     * a later coalescing default that reads an earlier coalesced parameter
     * observes the raw nullable binding before normalization.
     * Rewrite those bare parameter reads into `(p == null ? E : p)` where `E`
     * is a deep copy of the earlier parameter's default expression.
     */
    static function rewriteCrossSiteDefaults(fields:Array<Field>):Void {
        for (field in fields) {
            switch (field.kind) {
                case FFun(fun) if (fun.expr != null && fun.args.length >= 2):
                    rewriteCrossSiteReadsInFunction(fun.args, fun.expr);
                case _:
            }
        }
    }

    static function rewriteCrossSiteReadsInFunction(args:Array<FunctionArg>, body:Expr):Void {
        final paramIndex = new Map<String, Int>();
        for (i in 0...args.length) {
            final arg = args[i];
            if (arg.opt == true && arg.value == null) {
                paramIndex.set(arg.name, i);
            }
        }
        if (Lambda.count(paramIndex) < 2) {
            return;
        }
        final stmts = switch (body.expr) {
            case EBlock(items): items;
            case _: [body];
        };
        final sites:Array<{name:String, argIdx:Int, defaultExpr:Expr}> = [];
        for (stmt in stmts) {
            final rhs = extractCoalescingRhs(stmt);
            if (rhs == null) {
                continue;
            }
            final matched = matchCoalescingTernary(rhs);
            if (matched == null) {
                continue;
            }
            final idx = paramIndex.get(matched.paramName);
            if (idx == null) {
                continue;
            }
            sites.push({name: matched.paramName, argIdx: idx, defaultExpr: matched.defaultExpr});
        }
        if (sites.length < 2) {
            return;
        }
        final coalescedByName = new Map<String, {name:String, argIdx:Int, defaultExpr:Expr}>();
        for (site in sites) {
            if (!coalescedByName.exists(site.name)) {
                coalescedByName.set(site.name, site);
            }
        }
        for (site in sites) {
            final replacements = new Map<String, Expr>();
            for (name => earlier in coalescedByName) {
                if (earlier.argIdx < site.argIdx) {
                    replacements.set(name, makeNormalizationTernary(name, cloneExpr(earlier.defaultExpr), earlier.defaultExpr.pos));
                }
            }
            if (Lambda.count(replacements) == 0) {
                continue;
            }
            final updated = replaceParameterReads(site.defaultExpr, replacements);
            site.defaultExpr.expr = updated.expr;
        }
    }

    static function extractCoalescingRhs(stmt:Expr):Null<Expr> {
        return switch (stripDecorations(stmt).expr) {
            case EVars(vars) if (vars.length == 1 && vars[0].expr != null):
                vars[0].expr;
            case EBinop(OpAssign, _, rhs):
                rhs;
            case _:
                null;
        };
    }

    static function matchCoalescingTernary(expr:Expr):Null<{paramName:String, defaultExpr:Expr}> {
        return switch (stripDecorations(expr).expr) {
            case ETernary(cond, eif, eelse):
                switch (stripDecorations(cond).expr) {
                    case EBinop(OpEq, lhs, rhs):
                        final p = matchParamAndNull(lhs, rhs);
                        if (p != null && isIdentNamed(eelse, p)) {
                            {paramName: p, defaultExpr: eif};
                        } else {
                            null;
                        }
                    case EBinop(OpNotEq, lhs, rhs):
                        final p = matchParamAndNull(lhs, rhs);
                        if (p != null && isIdentNamed(eif, p)) {
                            {paramName: p, defaultExpr: eelse};
                        } else {
                            null;
                        }
                    case _:
                        null;
                }
            case _:
                null;
        };
    }

    static function matchParamAndNull(lhs:Expr, rhs:Expr):Null<String> {
        final l = stripDecorations(lhs).expr;
        final r = stripDecorations(rhs).expr;
        return switch ([l, r]) {
            case [EConst(CIdent(name)), EConst(CIdent("null"))] if (name != "null"): name;
            case [EConst(CIdent("null")), EConst(CIdent(name))] if (name != "null"): name;
            case _: null;
        };
    }

    static function isIdentNamed(expr:Expr, name:String):Bool {
        return switch (stripDecorations(expr).expr) {
            case EConst(CIdent(n)): n == name;
            case _: false;
        };
    }

    static function replaceParameterReads(e:Expr, replacements:Map<String, Expr>):Expr {
        switch (e.expr) {
            case EConst(CIdent(name)):
                final replacement = replacements.get(name);
                if (replacement != null) {
                    return cloneExpr(replacement);
                }
            case _:
        }
        return haxe.macro.ExprTools.map(e, child -> replaceParameterReads(child, replacements));
    }

    static function makeNormalizationTernary(parameterName:String, defaultExprCopy:Expr, pos:Position):Expr {
        final paramRead:Expr = {pos: pos, expr: EConst(CIdent(parameterName))};
        final nullLiteral:Expr = {pos: pos, expr: EConst(CIdent("null"))};
        final condition:Expr = {pos: pos, expr: EBinop(OpEq, paramRead, nullLiteral)};
        final fallbackRead:Expr = {pos: pos, expr: EConst(CIdent(parameterName))};
        final ternary:Expr = {pos: pos, expr: ETernary(condition, defaultExprCopy, fallbackRead)};
        return {pos: pos, expr: EParenthesis(ternary)};
    }

    static function cloneExpr(e:Expr):Expr {
        return haxe.macro.ExprTools.map(e, child -> cloneExpr(child));
    }

    static function stripDecorations(expr:Expr):Expr {
        return switch (expr.expr) {
            case EMeta(_, inner) | EParenthesis(inner): stripDecorations(inner);
            case _: expr;
        };
    }
}
#end

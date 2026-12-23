#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Expr.Position;
import haxe.macro.Type;

typedef ResultTypeArgs = {
    ok:Type,
    err:Type
};

typedef ResultCtorCall = {
    name:String,
    isOk:Bool,
    arg:TypedExpr
};

typedef ResultPropagation = {
    subject:TypedExpr,
    okType:Type,
    errType:Type,
    errVarId:Int,
    mapFn:Null<TypedExpr>,
    errPos:Position,
    preamble:Array<TypedExpr>,
    callExpr:TypedExpr
};

enum ResultExpectedKind {
    Value;
    ThrowingResult;
    NonThrowingClosure;
}

enum ResultCallLowering {
    EmitDirect;
    EmitDirectThrowing;
    Capture;
    CaptureThrowing;
}

enum ResultReturnKind {
    ROk(arg:TypedExpr);
    RErr(arg:TypedExpr);
    RPropagate(info:ResultPropagation);
    RDirectCall(expr:TypedExpr);
    RValue(expr:TypedExpr);
}

typedef ResultBoundarySnapshot = {
    currentResultParams:Null<ResultTypeArgs>,
    functionTypeExpected:Bool,
    nonThrowingClosureDepth:Int,
    suppressResultPropTryDepth:Int
};

/**
    Unified per-function / per-closure tracking for `std.Result<T, E>` to
    target-native `throw` / `throws` lowering across expression emitters.
**/
class ResultBoundaryContext {
    public var currentResultParams:Null<ResultTypeArgs> = null;
    public var functionTypeExpected:Bool = false;
    public var nonThrowingClosureDepth:Int = 0;
    public var suppressResultPropTryDepth:Int = 0;
    public var resultTempCounter:Int = 0;

    public final directResultLocals:Map<Int, Bool> = new Map();
    public final unboxedResultLocals:Map<Int, Bool> = new Map();
    public final stdResultPayloadIds:Map<Int, Bool> = new Map();

    public function new() {}

    public function inThrowingResult():Bool {
        return currentResultParams != null && nonThrowingClosureDepth == 0;
    }

    public function expectedKindForCall(expectFunctionType:Bool = false):ResultExpectedKind {
        if (expectFunctionType || functionTypeExpected) {
            return Value;
        }
        if (nonThrowingClosureDepth > 0) {
            return NonThrowingClosure;
        }
        if (currentResultParams != null) {
            return ThrowingResult;
        }
        return Value;
    }

    public function save():ResultBoundarySnapshot {
        return {
            currentResultParams: currentResultParams,
            functionTypeExpected: functionTypeExpected,
            nonThrowingClosureDepth: nonThrowingClosureDepth,
            suppressResultPropTryDepth: suppressResultPropTryDepth
        };
    }

    public function restore(snapshot:ResultBoundarySnapshot):Void {
        currentResultParams = snapshot.currentResultParams;
        functionTypeExpected = snapshot.functionTypeExpected;
        nonThrowingClosureDepth = snapshot.nonThrowingClosureDepth;
        suppressResultPropTryDepth = snapshot.suppressResultPropTryDepth;
    }

    public function nextTempId():Int {
        resultTempCounter += 1;
        return resultTempCounter;
    }

    public function markDirectResultLocal(id:Int):Void {
        directResultLocals.set(id, true);
    }

    public function isDirectResultLocal(id:Int):Bool {
        return directResultLocals.exists(id);
    }

    public function markUnboxedResultLocal(id:Int):Void {
        unboxedResultLocals.set(id, true);
    }

    public function isUnboxedResultLocal(id:Int):Bool {
        return unboxedResultLocals.exists(id);
    }

    public function markPayloadId(id:Int):Void {
        stdResultPayloadIds.set(id, true);
    }

    public function isPayloadId(id:Int):Bool {
        return stdResultPayloadIds.exists(id);
    }
}

/**
    Shared cross-target classification and lowering decisions for
    `std.Result<T, E>` boundaries.
**/
class ResultBoundary {
    public static function isStdResultEnum(en:EnumType):Bool {
        return en.name == "Result" && (en.module == "std.Result" || (en.pack.length == 1 && en.pack[0] == "std"));
    }

    public static function stdResultParams(t:Null<Type>):Null<ResultTypeArgs> {
        if (t == null) {
            return null;
        }
        return switch (Context.follow(t)) {
            case TEnum(e, params) if (isStdResultEnum(e.get()) && params.length == 2):
                {ok: params[0], err: params[1]};
            case TLazy(f):
                stdResultParams(f());
            case _:
                null;
        };
    }

    public static function isStdResultType(t:Null<Type>):Bool {
        return stdResultParams(t) != null;
    }

    public static function stripWraps(e:TypedExpr, stripTypedCasts:Bool = true):TypedExpr {
        var cur = e;
        while (cur != null) {
            switch (cur.expr) {
                case TMeta(_, inner) | TParenthesis(inner):
                    cur = inner;
                case TCast(inner, t) if (stripTypedCasts || t == null):
                    cur = inner;
                case _:
                    break;
            }
        }
        return cur;
    }

    public static function isResultConstructor(e:TypedExpr, stripTypedCasts:Bool = true):Bool {
        return matchResultCtorCall(e, stripTypedCasts) != null;
    }

    public static function matchResultCtorCall(e:TypedExpr, stripTypedCasts:Bool = true):Null<ResultCtorCall> {
        final inner = stripWraps(e, stripTypedCasts);
        return switch (inner.expr) {
            case TCall(fn, args) if (args.length == 1):
                switch (stripWraps(fn, stripTypedCasts).expr) {
                    case TField(_, FEnum(en, ef)) if (isStdResultEnum(en.get()) && (ef.name == "Ok" || ef.name == "Err")):
                        {name: ef.name, isOk: ef.name == "Ok", arg: args[0]};
                    case _:
                        null;
                }
            case _:
                null;
        };
    }

    public static function isInlineHostStaticClass(cls:ClassType):Bool {
        final m = cls.module != "" ? cls.module : (cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name);
        return m == "std.Fs"
            || m == "std.Env"
            || m == "std.Process"
            || m == "std.UStringPlatform"
            || m == "Std"
            || StringTools.endsWith(cls.name, "_Impl_");
    }

    public static function isDirectResultCall(
        e:TypedExpr,
        ?ctx:ResultBoundaryContext,
        ?requireMethodField:Bool = false,
        ?stripTypedCasts:Bool = true
    ):Bool {
        if (e == null) {
            return false;
        }
        final inner = stripWraps(e, stripTypedCasts);
        if (!isStdResultType(inner.t)) {
            return false;
        }
        return switch (inner.expr) {
            case TCall(fn, _):
                switch (stripWraps(fn, stripTypedCasts).expr) {
                    case TField(_, FEnum(en, _)) if (isStdResultEnum(en.get())):
                        false;
                    case TLocal(v):
                        ctx != null ? ctx.isDirectResultLocal(v.id) : !requireMethodField;
                    case TField(_, FInstance(_, _, cf)) | TField(_, FStatic(_, cf)) | TField(_, FAnon(cf)) if (requireMethodField):
                        switch (cf.get().kind) {
                            case FMethod(_): true;
                            case FVar(_, _): false;
                        }
                    case TField(_, FClosure(_, _)) if (requireMethodField):
                        true;
                    case _:
                        !requireMethodField;
                }
            case _:
                false;
        };
    }

    public static function isDirectResultBlock(
        e:TypedExpr,
        ?ctx:ResultBoundaryContext,
        ?requireMethodField:Bool = false,
        ?stripTypedCasts:Bool = true
    ):Bool {
        return switch (stripWraps(e, stripTypedCasts).expr) {
            case TBlock(stmts) if (stmts.length > 0):
                isDirectResultCall(stmts[stmts.length - 1], ctx, requireMethodField, stripTypedCasts);
            case _:
                isDirectResultCall(e, ctx, requireMethodField, stripTypedCasts);
        };
    }

    public static function decideCallLowering(
        expected:ResultExpectedKind,
        isDirect:Bool
    ):ResultCallLowering {
        if (!isDirect) {
            return EmitDirect;
        }
        return switch (expected) {
            case ThrowingResult: CaptureThrowing;
            case Value | NonThrowingClosure: Capture;
        };
    }

    public static function classifyResultReturn(
        ret:TypedExpr,
        ?ctx:ResultBoundaryContext,
        ?stripTypedCasts:Bool = true,
        ?customDirect:TypedExpr->Bool
    ):ResultReturnKind {
        final inner = stripWraps(ret, stripTypedCasts);
        final ctor = matchResultCtorCall(inner, stripTypedCasts);
        if (ctor != null) {
            return ctor.isOk ? ROk(ctor.arg) : RErr(ctor.arg);
        }
        final prop = matchResultPropagation(inner, true, false, stripTypedCasts);
        if (prop != null) {
            return RPropagate(prop);
        }
        final isDirect = customDirect != null ? customDirect(inner) : isDirectResultCall(inner, ctx, false, stripTypedCasts);
        if (isDirect) {
            return RDirectCall(inner);
        }
        return RValue(inner);
    }

    public static function flattenBlockStmts(e:TypedExpr, stripTypedCasts:Bool = true):Array<TypedExpr> {
        final out:Array<TypedExpr> = [];
        function walk(cur:TypedExpr):Void {
            final inner = stripWraps(cur, stripTypedCasts);
            switch (inner.expr) {
                case TBlock(stmts):
                    for (s in stmts) {
                        walk(s);
                    }
                case _:
                    out.push(inner);
            }
        }
        walk(e);
        return out;
    }

    /**
        Matches a `std.Result` propagation switch lowered from
        `ResultTools.propagate` or `ResultTools.propagateWith`.
        Accepts either a bare `TSwitch` or a 2-statement `TBlock([TVar(tmp, init), TSwitch(tmp, ...)])`.
    **/
    public static function matchResultPropagation(
        e:TypedExpr,
        requireLocalSubject:Bool = true,
        allowDirectEnumParam:Bool = false,
        stripTypedCasts:Bool = true
    ):Null<ResultPropagation> {
        final inner = stripWraps(e, stripTypedCasts);
        var tempId = -1;
        var initExpr:Null<TypedExpr> = null;
        var swExpr:Null<TypedExpr> = null;
        switch (inner.expr) {
            case TBlock(stmts) if (stmts.length == 2):
                switch (stripWraps(stmts[0], stripTypedCasts).expr) {
                    case TVar(v, init) if (init != null && isStdResultType(v.t)):
                        tempId = v.id;
                        initExpr = init;
                    case _:
                        return null;
                }
                swExpr = stripWraps(stmts[1], stripTypedCasts);
            case TSwitch(_, _, _):
                swExpr = inner;
            case _:
                return null;
        }
        final swParts = switch (swExpr.expr) {
            case TSwitch(subj, cases, def) if (def == null && cases.length == 2):
                {subj: stripWraps(subj, stripTypedCasts), cases: cases};
            case _:
                return null;
        };
        final se = switch (swParts.subj.expr) {
            case TEnumIndex(x): stripWraps(x, stripTypedCasts);
            case _: swParts.subj;
        };
        if (tempId >= 0) {
            switch (se.expr) {
                case TLocal(v) if (v.id == tempId):
                case _: return null;
            }
        } else {
            initExpr = se;
        }
        final en = switch (Context.follow(initExpr.t)) {
            case TEnum(er, _): er.get();
            case _: return null;
        };
        final matched = matchResultPropagationSwitch(
            initExpr,
            en,
            swParts.cases,
            null,
            tempId < 0 ? requireLocalSubject : false,
            allowDirectEnumParam,
            stripTypedCasts
        );
        if (matched == null) {
            return null;
        }
        final preamble:Array<TypedExpr> = [];
        var callExpr = stripWraps(initExpr, stripTypedCasts);
        switch (callExpr.expr) {
            case TBlock(initStmts) if (initStmts.length >= 1):
                for (i in 0...initStmts.length - 1) {
                    preamble.push(initStmts[i]);
                }
                callExpr = stripWraps(initStmts[initStmts.length - 1], stripTypedCasts);
            case _:
        }
        matched.preamble = preamble;
        matched.callExpr = callExpr;
        if (tempId >= 0) {
            matched.errPos = e.pos;
        }
        return matched;
    }

    /**
        Matches an already-deconstructed `std.Result` propagation `TSwitch`
        with `Ok` returning the payload and `Err` returning `Err(e)` or `Err(mapFn(e))`.
    **/
    public static function matchResultPropagationSwitch(
        se:TypedExpr,
        en:EnumType,
        cases:Array<{values:Array<TypedExpr>, expr:TypedExpr}>,
        def:Null<TypedExpr>,
        requireLocalSubject:Bool = true,
        allowDirectEnumParam:Bool = false,
        stripTypedCasts:Bool = true
    ):Null<ResultPropagation> {
        if (def != null || cases.length != 2 || !isStdResultEnum(en)) {
            return null;
        }
        final rp = stdResultParams(se.t);
        if (rp == null) {
            return null;
        }
        final okEf = en.constructs.get("Ok");
        final errEf = en.constructs.get("Err");
        if (okEf == null || errEf == null) {
            return null;
        }
        var okCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        var errCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        for (c in cases) {
            if (c.values.length != 1) {
                return null;
            }
            switch (stripWraps(c.values[0], stripTypedCasts).expr) {
                case TConst(TInt(i)) if (i == okEf.index): okCase = c;
                case TConst(TInt(i)) if (i == errEf.index): errCase = c;
                case _: return null;
            }
        }
        if (okCase == null || errCase == null) {
            return null;
        }
        final subjectLocal = switch (se.expr) {
            case TLocal(l): l.id;
            case _: -1;
        };
        if (requireLocalSubject && subjectLocal < 0) {
            return null;
        }

        function unpackArm(armExpr:TypedExpr, expectedEfIndex:Int):Null<{vid:Int, tail:TypedExpr, directParam:Bool}> {
            final boundIds:Map<Int, Bool> = new Map();
            var lastBoundId = -1;
            var tail:Null<TypedExpr> = null;
            final stmts = flattenBlockStmts(armExpr, stripTypedCasts);
            for (s in stmts) {
                switch (s.expr) {
                    case TVar(v, init) if (init != null):
                        switch (stripWraps(init, stripTypedCasts).expr) {
                            case TEnumParameter(se2, ef2, 0) if (ef2.index == expectedEfIndex):
                                if (subjectLocal >= 0 && requireLocalSubject) {
                                    switch (stripWraps(se2, stripTypedCasts).expr) {
                                        case TLocal(l2) if (l2.id == subjectLocal):
                                            boundIds.set(v.id, true);
                                            lastBoundId = v.id;
                                        case _:
                                            return null;
                                    }
                                } else {
                                    boundIds.set(v.id, true);
                                    lastBoundId = v.id;
                                }
                            case TLocal(src) if (boundIds.exists(src.id)):
                                boundIds.set(v.id, true);
                                lastBoundId = v.id;
                            case _:
                                return null;
                        }
                    case _:
                        if (tail != null) {
                            return null;
                        }
                        tail = s;
                }
            }
            if (tail == null) {
                return null;
            }
            if (lastBoundId < 0) {
                if (!allowDirectEnumParam) {
                    return null;
                }
                return {vid: -1, tail: tail, directParam: true};
            }
            return {vid: lastBoundId, tail: tail, directParam: false};
        }

        final okArm = unpackArm(okCase.expr, okEf.index);
        if (okArm == null) {
            return null;
        }
        final okTail = stripWraps(okArm.tail, stripTypedCasts);
        final okMatches = if (okArm.directParam) {
            switch (okTail.expr) {
                case TEnumParameter(_, ef, 0) if (ef.index == okEf.index): true;
                case _: false;
            }
        } else {
            switch (okTail.expr) {
                case TLocal(l) if (l.id == okArm.vid): true;
                case _: false;
            }
        };
        if (!okMatches) {
            return null;
        }

        final errArm = unpackArm(errCase.expr, errEf.index);
        if (errArm == null) {
            return null;
        }
        final retInner = switch (stripWraps(errArm.tail, stripTypedCasts).expr) {
            case TReturn(r) if (r != null): stripWraps(r, stripTypedCasts);
            case _: return null;
        };
        final errCtor = matchResultCtorCall(retInner, stripTypedCasts);
        if (errCtor == null || errCtor.isOk) {
            return null;
        }
        final errArg = stripWraps(errCtor.arg, stripTypedCasts);

        function matchesErrVar(expr:TypedExpr):Bool {
            return if (errArm.directParam) {
                switch (expr.expr) {
                    case TEnumParameter(_, ef, 0) if (ef.index == errEf.index): true;
                    case _: false;
                }
            } else {
                switch (expr.expr) {
                    case TLocal(l) if (l.id == errArm.vid): true;
                    case _: false;
                }
            };
        }

        var mapFn:Null<TypedExpr> = null;
        if (matchesErrVar(errArg)) {
            mapFn = null;
        } else {
            switch (errArg.expr) {
                case TCall(fn, args) if (args.length == 1 && matchesErrVar(stripWraps(args[0], stripTypedCasts))):
                    mapFn = stripWraps(fn, stripTypedCasts);
                case _:
                    return null;
            }
        }

        return {
            subject: se,
            okType: rp.ok,
            errType: rp.err,
            errVarId: errArm.vid,
            mapFn: mapFn,
            errPos: retInner.pos,
            preamble: [],
            callExpr: se
        };
    }
}
#end

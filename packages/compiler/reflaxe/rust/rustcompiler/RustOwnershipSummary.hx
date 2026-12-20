package rustcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import haxe.macro.TypedExprTools;

typedef FieldExprEntry = {
    final expr:Null<TypedExpr>;
};

typedef ForwardedArgEdge = {
    final calleeCls:Null<ClassType>;
    final calleeField:ClassField;
    final calleeIsStatic:Bool;
    final calleeParamName:String;
    final isArrayOrMutRef:Bool;
};

typedef StructForwardEdge = {
    final calleeCls:ClassType;
    final calleeField:ClassField;
    final calleeIsStatic:Bool;
    final calleeParamName:String;
    final calleeParamType:Type;
};

typedef MethodMutationFacts = {
    final mutatedParams:Map<String, Bool>;
    final forwardedEdges:Map<String, Array<ForwardedArgEdge>>;
    final selfMutated:Bool;
    final selfCallEdges:Array<{cls:Null<ClassType>, cf:ClassField}>;
};

typedef StructParamScan = {
    final escaped:Map<String, Bool>;
    final forwardEdges:Map<String, Array<StructForwardEdge>>;
};

/**
    Centralized, memoized ownership and mutability pre-analysis for the Rust
    backend. All per-field Haxe macro `cf.expr()` fetches, receiver mutation
    checks, parameter mutation scans, read-only `Option<&Vec<T>>` / `&Struct`
    analyses, and first-class function tear-off checks live here so each
    method body is walked once with O(1) subsequent lookups.
**/
class RustOwnershipSummary {
    static var fieldExprCache:Map<String, FieldExprEntry> = new Map();
    static var fieldExprByFieldCache:Map<String, FieldExprEntry> = new Map();
    static var mutationFactsCache:Map<String, MethodMutationFacts> = new Map();
    static var fieldWritesReceiverCache:Map<String, Bool> = new Map();
    static var argIsMutatedCache:Map<String, Bool> = new Map();
    static var readOnlyNullArrayCache:Map<String, Bool> = new Map();
    static var readOnlyStructParamCache:Map<String, Bool> = new Map();
    static var structParamScanCache:Map<String, StructParamScan> = new Map();
    static var mutableParamPositionsCache:Map<String, Array<Int>> = new Map();
    static var optVecRefParamPositionsCache:Map<String, Array<Int>> = new Map();
    static var structRefParamPositionsCache:Map<String, Array<Int>> = new Map();
    static var readOnlyArraySliceCache:Map<String, Bool> = new Map();
    static var escapingReadOnlyArrayCache:Map<String, Bool> = new Map();
    static var escapingReadOnlyArrayPositionsCache:Map<String, Array<Int>> = new Map();
    static var tornOffMethods:Map<String, Bool> = new Map();

    static var receiverMutationVisiting:Map<String, Bool> = new Map();
    static var argMutationVisiting:Map<String, Bool> = new Map();
    static var tornOffScanned:Bool = false;

    public static function reset():Void {
        fieldExprCache = new Map();
        fieldExprByFieldCache = new Map();
        mutationFactsCache = new Map();
        fieldWritesReceiverCache = new Map();
        argIsMutatedCache = new Map();
        readOnlyNullArrayCache = new Map();
        readOnlyStructParamCache = new Map();
        structParamScanCache = new Map();
        mutableParamPositionsCache = new Map();
        optVecRefParamPositionsCache = new Map();
        structRefParamPositionsCache = new Map();
        readOnlyArraySliceCache = new Map();
        escapingReadOnlyArrayCache = new Map();
        escapingReadOnlyArrayPositionsCache = new Map();
        tornOffMethods = new Map();
        receiverMutationVisiting = new Map();
        argMutationVisiting = new Map();
        tornOffScanned = false;
    }

    /**
        Clears parameter-mutability and read-only parameter caches after
        `mutatingTraitMethods` finishes populating, keeping `fieldExprCache`
        and `fieldWritesReceiverCache` warm.
    **/
    public static function invalidateParamCaches():Void {
        mutationFactsCache = new Map();
        argIsMutatedCache = new Map();
        readOnlyNullArrayCache = new Map();
        readOnlyStructParamCache = new Map();
        structParamScanCache = new Map();
        mutableParamPositionsCache = new Map();
        optVecRefParamPositionsCache = new Map();
        structRefParamPositionsCache = new Map();
        readOnlyArraySliceCache = new Map();
        escapingReadOnlyArrayCache = new Map();
        escapingReadOnlyArrayPositionsCache = new Map();
        argMutationVisiting = new Map();
    }

    public static inline function methodKey(cls:Null<ClassType>, cf:ClassField, isStatic:Bool):String {
        final clsKey = cls != null ? cls.module + "." + cls.name : "";
        return (isStatic ? "S:" : "I:") + clsKey + "::" + cf.name;
    }

    public static inline function fieldPosKey(cf:ClassField):String {
        return cf.name + "@" + Std.string(cf.pos);
    }

    static function bodyKey(body:TypedExpr):String {
        return Std.string(body.pos);
    }

    static function unwrapFuncBody(raw:Null<TypedExpr>):Null<TypedExpr> {
        if (raw == null)
            return null;
        return switch (raw.expr) {
            case TFunction(tf): tf.expr;
            case _: raw;
        };
    }

    /**
        Memoized `cf.expr()` lookup keyed by `(cls, cf, isStatic)` or field pos.
        Avoids repeated Haxe macro AST re-hydration across analysis passes.
    **/
    public static function fieldExpr(cls:Null<ClassType>, cf:ClassField, isStatic:Bool):Null<TypedExpr> {
        if (cls != null) {
            final key = methodKey(cls, cf, isStatic);
            final hit = fieldExprCache.get(key);
            if (hit != null)
                return hit.expr;
            final e = cf.expr();
            fieldExprCache.set(key, {expr: e});
            return e;
        }
        final fkey = fieldPosKey(cf);
        final hit = fieldExprByFieldCache.get(fkey);
        if (hit != null)
            return hit.expr;
        final e = cf.expr();
        fieldExprByFieldCache.set(fkey, {expr: e});
        return e;
    }

    public static function isTornOff(cls:Null<ClassType>, cf:ClassField, isStatic:Bool):Bool {
        if (!tornOffScanned || cls == null)
            return false;
        return tornOffMethods.exists(methodKey(cls, cf, isStatic));
    }

    /**
        Single-pass scan over all typed class methods to find static and
        instance methods referenced as first-class function values outside a
        direct `TCall` callee position. Torn-off methods retain owned
        parameter signatures so function value types stay consistent.
    **/
    public static function scanTornOffFunctions(mtypes:Array<ModuleType>):Void {
        tornOffScanned = true;
        function walk(e:TypedExpr):Void {
            switch (e.expr) {
                case TCall(target, args):
                    final stripped = stripDecorations(target);
                    switch (stripped.expr) {
                        case TField(subj, FStatic(_, _)):
                            if (subj != null)
                                walk(subj);
                        case TField(subj, FInstance(_, _, _)):
                            if (subj != null)
                                walk(subj);
                        case TField(subj, FAnon(_)):
                            if (subj != null)
                                walk(subj);
                        case _:
                            walk(target);
                    }
                    for (a in args)
                        walk(a);
                    return;
                case TField(subj, FStatic(c, cf)):
                    final field = cf.get();
                    if (isFunctionKind(field.kind))
                        tornOffMethods.set(methodKey(c.get(), field, true), true);
                    if (subj != null)
                        walk(subj);
                    return;
                case TField(subj, FInstance(c, _, cf)):
                    final field = cf.get();
                    if (isFunctionKind(field.kind))
                        tornOffMethods.set(methodKey(c.get(), field, false), true);
                    if (subj != null)
                        walk(subj);
                    return;
                case TField(subj, FClosure(cOpt, cf)):
                    final field = cf.get();
                    if (cOpt != null && isFunctionKind(field.kind))
                        tornOffMethods.set(methodKey(cOpt.c.get(), field, false), true);
                    if (subj != null)
                        walk(subj);
                    return;
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        function scanClass(cls:ClassType):Void {
            if (cls.isExtern || cls.isInterface)
                return;
            for (cf in cls.statics.get()) {
                final b = fieldExpr(cls, cf, true);
                if (b != null)
                    walk(b);
            }
            for (cf in cls.fields.get()) {
                final b = fieldExpr(cls, cf, false);
                if (b != null)
                    walk(b);
            }
            if (cls.constructor != null) {
                final ctor = cls.constructor.get();
                final b = fieldExpr(cls, ctor, false);
                if (b != null)
                    walk(b);
            }
        }
        for (mt in mtypes) {
            switch (mt) {
                case TClassDecl(c):
                    scanClass(c.get());
                case _:
            }
        }
    }

    static function isFunctionKind(kind:FieldKind):Bool {
        return switch (kind) {
            case FMethod(_): true;
            case _: false;
        };
    }

    static function stripDecorations(e:TypedExpr):TypedExpr {
        var cur = e;
        while (cur != null) {
            switch (cur.expr) {
                case TParenthesis(inner) | TMeta(_, inner):
                    cur = inner;
                case _:
                    return cur;
            }
        }
        return e;
    }

    static function rootLocalName(e:TypedExpr):Null<String> {
        return switch (e.expr) {
            case TLocal(v): v.name;
            case TField(s, _): rootLocalName(s);
            case TArray(s, _): rootLocalName(s);
            case TParenthesis(s): rootLocalName(s);
            case TMeta(_, s): rootLocalName(s);
            case _: null;
        };
    }

    static function ownFieldRoot(e:TypedExpr):Bool {
        return switch (e.expr) {
            case TConst(TThis): true;
            case TField(subj, _): ownFieldRoot(subj);
            case TArray(subj, _): ownFieldRoot(subj);
            case TParenthesis(subj): ownFieldRoot(subj);
            case TMeta(_, subj): ownFieldRoot(subj);
            case _: false;
        };
    }

    static function isKnownMutatingMethodName(name:String):Bool {
        return switch (name) {
            case "push" | "insert" | "pop" | "shift" | "unshift" | "remove" | "removeAt" | "splice" | "reverse" | "sort" | "set" | "add" | "addByte" | "addChar": true;
            case _: false;
        };
    }

    static function isKnownReceiverMutatorName(name:String):Bool {
        return switch (name) {
            case "addByte" | "add" | "addChar" | "set" | "blit" | "fill" | "put" | "update" | "writeU16" | "writeU32" | "writeF64" | "writeF32" | "writeF16" | "writeAscii": true;
            case "push" | "insert" | "pop" | "shift" | "unshift" | "remove" | "removeAt" | "splice" | "reverse" | "sort" | "finish" | "getBytes": true;
            case _: false;
        };
    }

    static function isArrayOrMutRefType(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().name == "Array" || RustDecl.isMutableRefParamType(t);
            case TAnonymous(_): RustDecl.isMutableRefParamType(t);
            case _: false;
        };
    }

    /**
        Walks a method body once to collect local mutations, receiver
        mutations, and forwarding call edges without invoking `cf.expr()` on
        unrelated callees.
    **/
    static function collectMutationFacts(body:TypedExpr, key:String):MethodMutationFacts {
        final hit = mutationFactsCache.get(key);
        if (hit != null)
            return hit;
        final mutatedParams:Map<String, Bool> = new Map();
        final forwardedEdges:Map<String, Array<ForwardedArgEdge>> = new Map();
        var selfMutated = false;
        final selfCallEdges:Array<{cls:Null<ClassType>, cf:ClassField}> = [];
        final selfCallSeen:Map<String, Bool> = new Map();

        function addEdge(paramName:String, edge:ForwardedArgEdge):Void {
            var list = forwardedEdges.get(paramName);
            if (list == null) {
                list = [];
                forwardedEdges.set(paramName, list);
            }
            list.push(edge);
        }

        function walk(e:TypedExpr):Void {
            switch (e.expr) {
                case TBinop(OpAssign, l, _) | TBinop(OpAssignOp(_), l, _) | TUnop(OpIncrement | OpDecrement, _, l):
                    final r = rootLocalName(l);
                    if (r != null)
                        mutatedParams.set(r, true);
                    if (!selfMutated && ownFieldRoot(l))
                        selfMutated = true;
                case TCall(fn, args):
                    switch (fn.expr) {
                        case TField(subj, FStatic(c, cf)):
                            final calleeCls = c.get();
                            final calleeCf = cf.get();
                            final calleeArgs = switch (Context.follow(calleeCf.type)) {
                                case TFun(ps, _): ps;
                                case _: null;
                            };
                            if (calleeArgs != null) {
                                for (i in 0...args.length) {
                                    if (i < calleeArgs.length) {
                                        final r = rootLocalName(args[i]);
                                        if (r != null && !mutatedParams.exists(r) && isArrayOrMutRefType(calleeArgs[i].t)) {
                                            addEdge(r, {
                                                calleeCls: calleeCls,
                                                calleeField: calleeCf,
                                                calleeIsStatic: true,
                                                calleeParamName: calleeArgs[i].name,
                                                isArrayOrMutRef: true
                                            });
                                        }
                                    }
                                }
                            }
                            if (subj != null && !selfMutated && ownFieldRoot(subj)) {
                                if (isKnownReceiverMutatorName(calleeCf.name))
                                    selfMutated = true;
                            }
                        case TField(subj, FInstance(c, _, cf)):
                            final calleeCls = c.get();
                            final calleeCf = cf.get();
                            final calleeArgs = switch (Context.follow(calleeCf.type)) {
                                case TFun(ps, _): ps;
                                case _: null;
                            };
                            if (calleeArgs != null) {
                                for (i in 0...args.length) {
                                    if (i < calleeArgs.length) {
                                        final r = rootLocalName(args[i]);
                                        if (r != null && !mutatedParams.exists(r) && isArrayOrMutRefType(calleeArgs[i].t)) {
                                            addEdge(r, {
                                                calleeCls: calleeCls,
                                                calleeField: calleeCf,
                                                calleeIsStatic: false,
                                                calleeParamName: calleeArgs[i].name,
                                                isArrayOrMutRef: true
                                            });
                                        }
                                    }
                                }
                            }
                            final rSubj = rootLocalName(subj);
                            if (rSubj != null && !mutatedParams.exists(rSubj)) {
                                if (isKnownMutatingMethodName(calleeCf.name)
                                    || RustDecl.mutatingTraitMethods.exists(RustEmissionState.interfaceMethodKey(calleeCls.module, calleeCls.name, calleeCf.name))) {
                                    mutatedParams.set(rSubj, true);
                                } else {
                                    addEdge(rSubj, {
                                        calleeCls: calleeCls,
                                        calleeField: calleeCf,
                                        calleeIsStatic: false,
                                        calleeParamName: "",
                                        isArrayOrMutRef: false
                                    });
                                }
                            }
                            if (!selfMutated && ownFieldRoot(subj)) {
                                if (isKnownReceiverMutatorName(calleeCf.name)) {
                                    selfMutated = true;
                                } else {
                                    final ek = methodKey(calleeCls, calleeCf, false);
                                    if (!selfCallSeen.exists(ek)) {
                                        selfCallSeen.set(ek, true);
                                        selfCallEdges.push({cls: calleeCls, cf: calleeCf});
                                    }
                                }
                            }
                        case TField(subj, FAnon(cf)):
                            final calleeCf = cf.get();
                            final calleeArgs = switch (Context.follow(calleeCf.type)) {
                                case TFun(ps, _): ps;
                                case _: null;
                            };
                            if (calleeArgs != null) {
                                for (i in 0...args.length) {
                                    if (i < calleeArgs.length) {
                                        final r = rootLocalName(args[i]);
                                        if (r != null && !mutatedParams.exists(r) && isArrayOrMutRefType(calleeArgs[i].t)) {
                                            addEdge(r, {
                                                calleeCls: null,
                                                calleeField: calleeCf,
                                                calleeIsStatic: false,
                                                calleeParamName: calleeArgs[i].name,
                                                isArrayOrMutRef: true
                                            });
                                        }
                                    }
                                }
                            }
                            final rSubj = rootLocalName(subj);
                            if (rSubj != null && !mutatedParams.exists(rSubj)) {
                                if (isKnownMutatingMethodName(calleeCf.name)) {
                                    mutatedParams.set(rSubj, true);
                                } else {
                                    addEdge(rSubj, {
                                        calleeCls: null,
                                        calleeField: calleeCf,
                                        calleeIsStatic: false,
                                        calleeParamName: "",
                                        isArrayOrMutRef: false
                                    });
                                }
                            }
                            if (!selfMutated && ownFieldRoot(subj)) {
                                if (isKnownReceiverMutatorName(calleeCf.name)) {
                                    selfMutated = true;
                                } else {
                                    final ek = fieldPosKey(calleeCf);
                                    if (!selfCallSeen.exists(ek)) {
                                        selfCallSeen.set(ek, true);
                                        selfCallEdges.push({cls: null, cf: calleeCf});
                                    }
                                }
                            }
                        case _:
                    }
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(body);
        final facts:MethodMutationFacts = {
            mutatedParams: mutatedParams,
            forwardedEdges: forwardedEdges,
            selfMutated: selfMutated,
            selfCallEdges: selfCallEdges
        };
        mutationFactsCache.set(key, facts);
        return facts;
    }

    /**
        Memoized check for whether a class field's body writes to `self`.
        Breaks mutual recursion cycles cleanly via a class-qualified key.
    **/
    public static function fieldWritesReceiver(cf:ClassField, ?cls:ClassType, ?cycleFlag:Null<Array<Bool>>):Bool {
        final key = cls != null ? methodKey(cls, cf, false) : fieldPosKey(cf);
        if (fieldWritesReceiverCache.exists(key))
            return fieldWritesReceiverCache.get(key);
        if (cycleFlag == null)
            cycleFlag = [false];
        if (receiverMutationVisiting.exists(key)) {
            cycleFlag[0] = true;
            return false;
        }
        final body = fieldExpr(cls, cf, false);
        if (body == null) {
            fieldWritesReceiverCache.set(key, false);
            return false;
        }
        final savedCycle = cycleFlag[0];
        cycleFlag[0] = false;
        receiverMutationVisiting.set(key, true);
        final facts = collectMutationFacts(body, key);
        var mutates = facts.selfMutated;
        if (!mutates) {
            for (edge in facts.selfCallEdges) {
                if (fieldWritesReceiver(edge.cf, edge.cls, cycleFlag)) {
                    mutates = true;
                    break;
                }
            }
        }
        final hitCycle = cycleFlag[0];
        cycleFlag[0] = savedCycle || hitCycle;
        receiverMutationVisiting.remove(key);
        if (mutates || !hitCycle)
            fieldWritesReceiverCache.set(key, mutates);
        return mutates;
    }

    public static function bodyMutatesSelf(body:Null<TypedExpr>):Bool {
        if (body == null)
            return false;
        final key = "BODY:" + bodyKey(body);
        final facts = collectMutationFacts(body, key);
        if (facts.selfMutated)
            return true;
        for (edge in facts.selfCallEdges) {
            if (fieldWritesReceiver(edge.cf, edge.cls))
                return true;
        }
        return false;
    }

    public static function argIsMutated(body:Null<TypedExpr>, name:String, depth:Int = 0, ?cacheKey:String, ?cycleFlag:Null<Array<Bool>>):Bool {
        if (body == null)
            return false;
        if (cycleFlag == null)
            cycleFlag = [false];
        if (depth > 8) {
            cycleFlag[0] = true;
            return false;
        }
        final bKey = bodyKey(body);
        final memoKey = cacheKey != null ? cacheKey : bKey + "::" + name;
        if (argIsMutatedCache.exists(memoKey))
            return argIsMutatedCache.get(memoKey);
        if (argMutationVisiting.exists(memoKey)) {
            cycleFlag[0] = true;
            return false;
        }
        final savedCycle = cycleFlag[0];
        cycleFlag[0] = false;
        argMutationVisiting.set(memoKey, true);
        final facts = collectMutationFacts(body, bKey);
        var found = facts.mutatedParams.exists(name);
        if (!found) {
            final edges = facts.forwardedEdges.get(name);
            if (edges != null) {
                for (edge in edges) {
                    if (edge.isArrayOrMutRef) {
                        final calleeRaw = fieldExpr(edge.calleeCls, edge.calleeField, edge.calleeIsStatic);
                        if (calleeRaw != null && argIsMutated(calleeRaw, edge.calleeParamName, depth + 1, null, cycleFlag)) {
                            found = true;
                            break;
                        }
                    } else {
                        if (fieldWritesReceiver(edge.calleeField, edge.calleeCls, cycleFlag)) {
                            found = true;
                            break;
                        }
                    }
                }
            }
        }
        final hitCycle = cycleFlag[0];
        cycleFlag[0] = savedCycle || hitCycle;
        argMutationVisiting.remove(memoKey);
        if (found || (depth == 0 && !hitCycle))
            argIsMutatedCache.set(memoKey, found);
        return found;
    }

    public static function isReadOnlyNullArrayParam(
        cls:Null<ClassType>,
        cf:ClassField,
        body:Null<TypedExpr>,
        name:String,
        isStatic:Bool,
        isTraitImpl:Bool = false
    ):Bool {
        if (body == null || isTraitImpl)
            return false;
        if (cls != null && (cls.isExtern || cls.isInterface))
            return false;
        if (cf.isExtern || cf.meta.has(":extern"))
            return false;
        if (isTornOff(cls, cf, isStatic))
            return false;
        if (!isStatic && (cls == null || cls.superClass != null || RustDecl.isVirtualOrInterfaceMethod(cls, cf, false)))
            return false;
        final clsKey = cls != null ? cls.module + "." + cls.name : "";
        final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::nullarr::" + name;
        if (readOnlyNullArrayCache.exists(visitKey))
            return readOnlyNullArrayCache.get(visitKey);
        if (argIsMutated(body, name)) {
            readOnlyNullArrayCache.set(visitKey, false);
            return false;
        }
        var safe = true;
        function containsBareLocal(e:TypedExpr):Bool {
            return switch (e.expr) {
                case TLocal(v): v.name == name;
                case TParenthesis(inner) | TMeta(_, inner) | TCast(inner, _): containsBareLocal(inner);
                case TIf(_, t, f): containsBareLocal(t) || (f != null && containsBareLocal(f));
                case TBlock(stmts): stmts.length > 0 && containsBareLocal(stmts[stmts.length - 1]);
                case _: false;
            };
        }
        function walkClosure(e:TypedExpr):Void {
            if (!safe)
                return;
            switch (e.expr) {
                case TLocal(v) if (v.name == name):
                    safe = false;
                case _:
                    TypedExprTools.iter(e, walkClosure);
            }
        }
        function walk(e:TypedExpr):Void {
            if (!safe)
                return;
            switch (e.expr) {
                case TFunction(fn):
                    walkClosure(fn.expr);
                    return;
                case TReturn(ret) if (ret != null && containsBareLocal(ret)):
                    safe = false;
                    return;
                case TBinop(OpAssign | OpAssignOp(_), _, rhs) if (containsBareLocal(rhs)):
                    safe = false;
                    return;
                case TVar(_, init) if (init != null && containsBareLocal(init)):
                    safe = false;
                    return;
                case TObjectDecl(fields):
                    for (fl in fields)
                        if (containsBareLocal(fl.expr)) {
                            safe = false;
                            return;
                        }
                case TArrayDecl(elems):
                    for (el in elems)
                        if (containsBareLocal(el)) {
                            safe = false;
                            return;
                        }
                case TCall(target, _):
                    switch (stripDecorations(target).expr) {
                        case TField(subj, FInstance(_, _, mf)) if (subj != null && containsBareLocal(subj) && mf.get().name == "copy"):
                            safe = false;
                            return;
                        case _:
                    }
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(body);
        readOnlyNullArrayCache.set(visitKey, safe);
        return safe;
    }

    static function collectBareLocals(e:TypedExpr, out:Array<String>):Void {
        switch (e.expr) {
            case TLocal(v):
                out.push(v.name);
            case TParenthesis(inner) | TMeta(_, inner) | TCast(inner, _):
                collectBareLocals(inner, out);
            case TIf(_, t, f):
                collectBareLocals(t, out);
                if (f != null)
                    collectBareLocals(f, out);
            case TBlock(stmts) if (stmts.length > 0):
                collectBareLocals(stmts[stmts.length - 1], out);
            case _:
        }
    }

    /**
        Single-pass escape and forwarding scan for all struct parameters of a
        method. Only resolves `calleeField` types (never `cf.expr()`) when a
        call argument actually passes a bare local.
    **/
    static function scanStructParams(body:TypedExpr, scanKey:String):StructParamScan {
        final hit = structParamScanCache.get(scanKey);
        if (hit != null)
            return hit;
        final escaped:Map<String, Bool> = new Map();
        final forwardEdges:Map<String, Array<StructForwardEdge>> = new Map();

        function markEscaped(e:TypedExpr):Void {
            final locals:Array<String> = [];
            collectBareLocals(e, locals);
            for (n in locals)
                escaped.set(n, true);
        }
        function addForward(paramName:String, edge:StructForwardEdge):Void {
            var list = forwardEdges.get(paramName);
            if (list == null) {
                list = [];
                forwardEdges.set(paramName, list);
            }
            list.push(edge);
        }
        function walkClosure(e:TypedExpr):Void {
            switch (e.expr) {
                case TLocal(v):
                    escaped.set(v.name, true);
                case _:
                    TypedExprTools.iter(e, walkClosure);
            }
        }
        function walk(e:TypedExpr):Void {
            switch (e.expr) {
                case TFunction(fn):
                    walkClosure(fn.expr);
                    return;
                case TReturn(ret) if (ret != null):
                    markEscaped(ret);
                case TThrow(ex):
                    markEscaped(ex);
                case TBinop(OpAssign | OpAssignOp(_) | OpEq | OpNotEq, lhs, rhs):
                    markEscaped(lhs);
                    markEscaped(rhs);
                case TVar(_, init) if (init != null):
                    markEscaped(init);
                case TObjectDecl(fields):
                    for (fl in fields)
                        markEscaped(fl.expr);
                case TArrayDecl(elems):
                    for (el in elems)
                        markEscaped(el);
                case TNew(_, _, args):
                    for (a in args)
                        markEscaped(a);
                case TCall(target, args):
                    final stripped = stripDecorations(target);
                    switch (stripped.expr) {
                        case TField(_, FStatic(c, calleeCf)):
                            final argLocals:Array<Array<String>> = [];
                            var anyBare = false;
                            for (ai in 0...args.length) {
                                final locals:Array<String> = [];
                                collectBareLocals(args[ai], locals);
                                argLocals.push(locals);
                                if (locals.length > 0)
                                    anyBare = true;
                            }
                            if (anyBare) {
                                final calleeCls = c.get();
                                final calleeField = calleeCf.get();
                                final calleeParams = switch (Context.follow(calleeField.type)) {
                                    case TFun(ps, _): ps;
                                    case _: null;
                                };
                                for (ai in 0...args.length) {
                                    final locals = argLocals[ai];
                                    if (locals.length == 0)
                                        continue;
                                    if (calleeParams != null && ai < calleeParams.length && RustDecl.isStructRefCandidateType(calleeParams[ai].t)) {
                                        for (n in locals) {
                                            addForward(n, {
                                                calleeCls: calleeCls,
                                                calleeField: calleeField,
                                                calleeIsStatic: true,
                                                calleeParamName: calleeParams[ai].name,
                                                calleeParamType: calleeParams[ai].t
                                            });
                                        }
                                    } else {
                                        for (n in locals)
                                            escaped.set(n, true);
                                    }
                                }
                            }
                        case TField(_, FInstance(c, _, calleeCf)):
                            final argLocals:Array<Array<String>> = [];
                            var anyBare = false;
                            for (ai in 0...args.length) {
                                final locals:Array<String> = [];
                                collectBareLocals(args[ai], locals);
                                argLocals.push(locals);
                                if (locals.length > 0)
                                    anyBare = true;
                            }
                            if (anyBare) {
                                final calleeCls = c.get();
                                final calleeField = calleeCf.get();
                                final calleeParams = switch (Context.follow(calleeField.type)) {
                                    case TFun(ps, _): ps;
                                    case _: null;
                                };
                                for (ai in 0...args.length) {
                                    final locals = argLocals[ai];
                                    if (locals.length == 0)
                                        continue;
                                    if (calleeParams != null && ai < calleeParams.length && RustDecl.isStructRefCandidateType(calleeParams[ai].t)) {
                                        for (n in locals) {
                                            addForward(n, {
                                                calleeCls: calleeCls,
                                                calleeField: calleeField,
                                                calleeIsStatic: false,
                                                calleeParamName: calleeParams[ai].name,
                                                calleeParamType: calleeParams[ai].t
                                            });
                                        }
                                    } else {
                                        for (n in locals)
                                            escaped.set(n, true);
                                    }
                                }
                            }
                        case _:
                            for (a in args)
                                markEscaped(a);
                    }
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(body);
        final scan:StructParamScan = {
            escaped: escaped,
            forwardEdges: forwardEdges
        };
        structParamScanCache.set(scanKey, scan);
        return scan;
    }

    public static function isReadOnlyStructParam(
        cls:Null<ClassType>,
        cf:ClassField,
        body:Null<TypedExpr>,
        name:String,
        isStatic:Bool,
        isTraitImpl:Bool = false,
        visited:Null<Map<String, Bool>> = null,
        cycleFlag:Null<Array<Bool>> = null
    ):Bool {
        if (body == null || isTraitImpl)
            return false;
        if (cls != null && (cls.isExtern || cls.isInterface))
            return false;
        if (cf.isExtern || cf.meta.has(":extern"))
            return false;
        if (isTornOff(cls, cf, isStatic))
            return false;
        if (!isStatic && (cls == null || cls.superClass != null || RustDecl.usesHandleIdentity(cls) || RustDecl.isVirtualOrInterfaceMethod(cls, cf, false)))
            return false;
        final clsKey = cls != null ? cls.module + "." + cls.name : "";
        final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::" + name;
        if (readOnlyStructParamCache.exists(visitKey))
            return readOnlyStructParamCache.get(visitKey);
        final isTopLevel = visited == null;
        if (visited == null)
            visited = new Map();
        if (cycleFlag == null)
            cycleFlag = [false];
        if (visited.exists(visitKey)) {
            cycleFlag[0] = true;
            return false;
        }
        if (argIsMutated(body, name, 0, visitKey + "::mut")) {
            readOnlyStructParamCache.set(visitKey, false);
            return false;
        }
        final savedCycle = cycleFlag[0];
        cycleFlag[0] = false;
        visited.set(visitKey, true);
        final scan = scanStructParams(body, clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::scan");
        var safe = !scan.escaped.exists(name);
        if (safe) {
            final edges = scan.forwardEdges.get(name);
            if (edges != null) {
                for (edge in edges) {
                    final calleeRaw = fieldExpr(edge.calleeCls, edge.calleeField, edge.calleeIsStatic);
                    final calleeBody = unwrapFuncBody(calleeRaw);
                    if (calleeBody == null
                        || !isReadOnlyStructParam(edge.calleeCls, edge.calleeField, calleeBody, edge.calleeParamName, edge.calleeIsStatic, false, visited, cycleFlag)) {
                        safe = false;
                        break;
                    }
                }
            }
        }
        final hitCycle = cycleFlag[0];
        cycleFlag[0] = savedCycle || hitCycle;
        visited.remove(visitKey);
        if (safe || !hitCycle || isTopLevel)
            readOnlyStructParamCache.set(visitKey, safe);
        return safe;
    }

    public static function mutableParamPositions(cf:ClassField, ?cls:ClassType, isStatic:Bool = false):Array<Int> {
        final key = cls != null ? methodKey(cls, cf, isStatic) : fieldPosKey(cf);
        if (mutableParamPositionsCache.exists(key))
            return mutableParamPositionsCache.get(key);
        final out:Array<Int> = [];
        switch (Context.follow(cf.type)) {
            case TFun(ps, _):
                final body = fieldExpr(cls, cf, isStatic);
                if (body != null) {
                    for (i in 0...ps.length)
                        if (argIsMutated(body, ps[i].name))
                            out.push(i);
                    mutableParamPositionsCache.set(key, out);
                }
            case _:
        }
        return out;
    }

    public static function optVecRefParamPositions(cls:Null<ClassType>, cf:ClassField, isStatic:Bool):Array<Int> {
        final key = cls != null ? methodKey(cls, cf, isStatic) : ((isStatic ? "S:" : "I:") + fieldPosKey(cf));
        if (optVecRefParamPositionsCache.exists(key))
            return optVecRefParamPositionsCache.get(key);
        final out:Array<Int> = [];
        switch (Context.follow(cf.type)) {
            case TFun(ps, _):
                final body = unwrapFuncBody(fieldExpr(cls, cf, isStatic));
                if (body != null) {
                    for (i in 0...ps.length)
                        if (RustDecl.isNullArrayParamType(ps[i].t)
                            && isReadOnlyNullArrayParam(cls, cf, body, ps[i].name, isStatic, false))
                            out.push(i);
                    optVecRefParamPositionsCache.set(key, out);
                }
            case _:
        }
        return out;
    }

    public static function structRefParamPositions(cls:Null<ClassType>, cf:ClassField, isStatic:Bool):Array<Int> {
        final key = cls != null ? methodKey(cls, cf, isStatic) : ((isStatic ? "S:" : "I:") + fieldPosKey(cf));
        if (structRefParamPositionsCache.exists(key))
            return structRefParamPositionsCache.get(key);
        final out:Array<Int> = [];
        switch (Context.follow(cf.type)) {
            case TFun(ps, _):
                final body = unwrapFuncBody(fieldExpr(cls, cf, isStatic));
                if (body != null) {
                    for (i in 0...ps.length)
                        if (RustDecl.isStructRefCandidateType(ps[i].t)
                            && isReadOnlyStructParam(cls, cf, body, ps[i].name, isStatic, false))
                            out.push(i);
                }
            case _:
        }
        structRefParamPositionsCache.set(key, out);
        return out;
    }

    public static function isReadOnlyArrayParamType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (t) {
            case TAbstract(a, params) if (params.length == 1
                && (a.get().name == "ReadOnlyArray"
                    || (a.get().pack.join(".") == "std" && a.get().name == "ReadOnlyArray"))): true;
            case _: false;
        };
    }

    public static function isArrayParamType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, params): c.get().name == "Array" && params.length == 1;
            case _: false;
        };
    }

    static function isSafeSliceReadMethod(name:String):Bool {
        return switch (name) {
            case "iterator" | "keyValueIterator" | "slice" | "concat" | "join" | "toString" | "indexOf" | "lastIndexOf" | "contains" | "filter" | "map" | "length": true;
            case _: false;
        };
    }

    /**
        True when a `std.ReadOnlyArray<T>` parameter escapes as an owned
        `SharedSlice<T>` (returned, stored in a field/object/array, passed to
        a constructor, assigned, or captured by a closure). Such parameters
        lower to `SharedSlice<T>` so escaping uses an O(1) Arc::clone rather
        than an O(N) slice-to-Vec copy.
    **/
    public static function isEscapingReadOnlyArrayParam(
        cls:Null<ClassType>,
        cf:ClassField,
        body:Null<TypedExpr>,
        name:String,
        isStatic:Bool,
        isTraitImpl:Bool = false
    ):Bool {
        if (body == null || isTraitImpl)
            return false;
        if (cls != null && (cls.isExtern || cls.isInterface))
            return false;
        if (cf.isExtern || cf.meta.has(":extern"))
            return false;
        if (isTornOff(cls, cf, isStatic))
            return false;
        if (!isStatic && (cls == null || cls.superClass != null || RustDecl.isVirtualOrInterfaceMethod(cls, cf, false)))
            return false;
        final clsKey = cls != null ? cls.module + "." + cls.name : "";
        final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::roesc::" + name;
        if (escapingReadOnlyArrayCache.exists(visitKey))
            return escapingReadOnlyArrayCache.get(visitKey);
        var escapes = false;
        function containsBareLocal(e:TypedExpr):Bool {
            return switch (e.expr) {
                case TLocal(v): v.name == name;
                case TParenthesis(inner) | TMeta(_, inner) | TCast(inner, _): containsBareLocal(inner);
                case TIf(_, t, f): containsBareLocal(t) || (f != null && containsBareLocal(f));
                case TBlock(stmts): stmts.length > 0 && containsBareLocal(stmts[stmts.length - 1]);
                case _: false;
            };
        }
        function walkClosure(e:TypedExpr):Void {
            if (escapes)
                return;
            switch (e.expr) {
                case TLocal(v) if (v.name == name):
                    escapes = true;
                case _:
                    TypedExprTools.iter(e, walkClosure);
            }
        }
        function walk(e:TypedExpr):Void {
            if (escapes)
                return;
            switch (e.expr) {
                case TFunction(fn):
                    walkClosure(fn.expr);
                    return;
                case TReturn(ret) if (ret != null && containsBareLocal(ret)):
                    escapes = true;
                    return;
                case TBinop(OpAssign | OpAssignOp(_), _, rhs) if (containsBareLocal(rhs)):
                    escapes = true;
                    return;
                case TVar(_, init) if (init != null && containsBareLocal(init)):
                    escapes = true;
                    return;
                case TNew(_, _, args):
                    for (a in args) {
                        if (containsBareLocal(a)) {
                            escapes = true;
                            return;
                        }
                    }
                case TObjectDecl(fields):
                    for (fl in fields) {
                        if (containsBareLocal(fl.expr)) {
                            escapes = true;
                            return;
                        }
                    }
                case TArrayDecl(elems):
                    for (el in elems) {
                        if (containsBareLocal(el)) {
                            escapes = true;
                            return;
                        }
                    }
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(body);
        escapingReadOnlyArrayCache.set(visitKey, escapes);
        return escapes;
    }

    /**
        True when a non-escaping, unmutated `Array<T>` parameter can lower from
        `&Vec<T>` to `&[T]`, allowing `SharedSlice<T>`, `Vec<T>`, and `&[T]`
        callers to pass a slice borrow with zero `.to_vec()` copy.
    **/
    public static function isReadOnlySliceArrayParam(
        cls:Null<ClassType>,
        cf:ClassField,
        body:Null<TypedExpr>,
        name:String,
        isStatic:Bool,
        isTraitImpl:Bool = false,
        visited:Null<Map<String, Bool>> = null,
        cycleFlag:Null<Array<Bool>> = null,
        depth:Int = 0
    ):Bool {
        if (body == null || isTraitImpl)
            return false;
        if (cls != null && (cls.isExtern || cls.isInterface))
            return false;
        if (cf.isExtern || cf.meta.has(":extern"))
            return false;
        if (isTornOff(cls, cf, isStatic))
            return false;
        if (!isStatic && (cls == null || cls.superClass != null || RustDecl.isVirtualOrInterfaceMethod(cls, cf, false)))
            return false;
        final clsKey = cls != null ? cls.module + "." + cls.name : "";
        final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::arrslice::" + name;
        if (readOnlyArraySliceCache.exists(visitKey))
            return readOnlyArraySliceCache.get(visitKey);
        final isTopLevel = visited == null;
        if (visited == null)
            visited = new Map();
        if (cycleFlag == null)
            cycleFlag = [false];
        if (depth > 8 || visited.exists(visitKey)) {
            cycleFlag[0] = true;
            return false;
        }
        if (argIsMutated(body, name, 0, visitKey + "::mut")) {
            readOnlyArraySliceCache.set(visitKey, false);
            return false;
        }
        final savedCycle = cycleFlag[0];
        cycleFlag[0] = false;
        visited.set(visitKey, true);

        var safe = true;
        function containsBareLocal(e:TypedExpr):Bool {
            return switch (e.expr) {
                case TLocal(v): v.name == name;
                case TParenthesis(inner) | TMeta(_, inner) | TCast(inner, _): containsBareLocal(inner);
                case TIf(_, t, f): containsBareLocal(t) || (f != null && containsBareLocal(f));
                case TBlock(stmts): stmts.length > 0 && containsBareLocal(stmts[stmts.length - 1]);
                case _: false;
            };
        }
        function walkClosure(e:TypedExpr):Void {
            if (!safe)
                return;
            switch (e.expr) {
                case TLocal(v) if (v.name == name):
                    safe = false;
                case _:
                    TypedExprTools.iter(e, walkClosure);
            }
        }
        function checkCalleeArg(calleeCls:Null<ClassType>, calleeField:ClassField, calleeIsStatic:Bool, paramIndex:Int):Void {
            if (!safe)
                return;
            final calleeParams = switch (Context.follow(calleeField.type)) {
                case TFun(ps, _): ps;
                case _: null;
            };
            if (calleeParams == null || paramIndex >= calleeParams.length) {
                safe = false;
                return;
            }
            final pt = calleeParams[paramIndex].t;
            final pname = calleeParams[paramIndex].name;
            if (isReadOnlyArrayParamType(pt)) {
                final calleeRaw = fieldExpr(calleeCls, calleeField, calleeIsStatic);
                final calleeBody = unwrapFuncBody(calleeRaw);
                if (calleeBody != null && isEscapingReadOnlyArrayParam(calleeCls, calleeField, calleeBody, pname, calleeIsStatic, false))
                    safe = false;
                return;
            }
            if (isArrayParamType(pt)) {
                final calleeRaw = fieldExpr(calleeCls, calleeField, calleeIsStatic);
                final calleeBody = unwrapFuncBody(calleeRaw);
                if (calleeBody == null
                    || !isReadOnlySliceArrayParam(calleeCls, calleeField, calleeBody, pname, calleeIsStatic, false, visited, cycleFlag, depth + 1))
                    safe = false;
                return;
            }
            if (RustDecl.isNullArrayParamType(pt)) {
                final calleeRaw = fieldExpr(calleeCls, calleeField, calleeIsStatic);
                final calleeBody = unwrapFuncBody(calleeRaw);
                if (calleeBody == null
                    || !isReadOnlyNullArrayParam(calleeCls, calleeField, calleeBody, pname, calleeIsStatic, false))
                    safe = false;
                return;
            }
            safe = false;
        }
        function walk(e:TypedExpr):Void {
            if (!safe)
                return;
            switch (e.expr) {
                case TFunction(fn):
                    walkClosure(fn.expr);
                    return;
                case TReturn(ret) if (ret != null && containsBareLocal(ret)):
                    safe = false;
                    return;
                case TThrow(ex) if (containsBareLocal(ex)):
                    safe = false;
                    return;
                case TBinop(OpAssign | OpAssignOp(_), lhs, rhs) if (containsBareLocal(lhs) || containsBareLocal(rhs)):
                    safe = false;
                    return;
                case TVar(_, init) if (init != null && containsBareLocal(init)):
                    safe = false;
                    return;
                case TNew(_, _, args):
                    for (a in args) {
                        if (containsBareLocal(a)) {
                            safe = false;
                            return;
                        }
                    }
                case TObjectDecl(fields):
                    for (fl in fields) {
                        if (containsBareLocal(fl.expr)) {
                            safe = false;
                            return;
                        }
                    }
                case TArrayDecl(elems):
                    for (el in elems) {
                        if (containsBareLocal(el)) {
                            safe = false;
                            return;
                        }
                    }
                case TCall(target, args):
                    final stripped = stripDecorations(target);
                    switch (stripped.expr) {
                        case TField(subj, FInstance(_, _, mf)) if (subj != null && containsBareLocal(subj)):
                            if (!isSafeSliceReadMethod(mf.get().name)) {
                                safe = false;
                                return;
                            }
                        case TField(_, FStatic(c, calleeCf)):
                            for (ai in 0...args.length) {
                                if (containsBareLocal(args[ai]))
                                    checkCalleeArg(c.get(), calleeCf.get(), true, ai);
                            }
                        case TField(_, FInstance(c, _, calleeCf)):
                            for (ai in 0...args.length) {
                                if (containsBareLocal(args[ai]))
                                    checkCalleeArg(c.get(), calleeCf.get(), false, ai);
                            }
                        case _:
                            for (a in args) {
                                if (containsBareLocal(a)) {
                                    safe = false;
                                    return;
                                }
                            }
                    }
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(body);
        final hitCycle = cycleFlag[0];
        cycleFlag[0] = savedCycle || hitCycle;
        visited.remove(visitKey);
        if (safe || !hitCycle || isTopLevel)
            readOnlyArraySliceCache.set(visitKey, safe);
        return safe;
    }

    public static function escapingReadOnlyArrayPositions(cls:Null<ClassType>, cf:ClassField, isStatic:Bool):Array<Int> {
        final key = cls != null ? methodKey(cls, cf, isStatic) : ((isStatic ? "S:" : "I:") + fieldPosKey(cf));
        if (escapingReadOnlyArrayPositionsCache.exists(key))
            return escapingReadOnlyArrayPositionsCache.get(key);
        final out:Array<Int> = [];
        switch (Context.follow(cf.type)) {
            case TFun(ps, _):
                final body = unwrapFuncBody(fieldExpr(cls, cf, isStatic));
                if (body != null) {
                    for (i in 0...ps.length) {
                        if (isReadOnlyArrayParamType(ps[i].t)
                            && isEscapingReadOnlyArrayParam(cls, cf, body, ps[i].name, isStatic, false))
                            out.push(i);
                    }
                }
            case _:
        }
        escapingReadOnlyArrayPositionsCache.set(key, out);
        return out;
    }
}
#end

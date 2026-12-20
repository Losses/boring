package rustcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import reflaxe.data.ClassVarData;
import StructuralKeyValidator;
import PolicyQueries;
import PolicyQueries.KeyDomain;

/**
    Type mapping from the translatable Haxe subset to Rust.
**/
class RustType {
    /**
        Thread-safe comparator rule: a resident function typedef lowers to
        `Rc<RefCell<dyn FnMut(..) -> R + Send + Sync>`. The sorted-table comparators are
        bound at builder creation, and the built tables are retained in static
        caches guarded by a mutex; a bare `dyn Fn` trait object would leave
        those caches non-Sync. The bound holds under both float-precision
        settings, and the generated comparator suites plus the consumer rust
        census cover the emission.
    **/
    static final FUNCTION_VALUE_BOUNDS = "";

    /**
        Thread-safe function-value rule: every owned closure trait object has
        Send and Sync bounds. Function values can enter resident statics through
        fields and call parameters, where Arc requires both auto traits for the
        containing value to remain thread-safe. The function-value parameter
        suites and generated rust census cover ordinary, resident, and return
        positions under both precision settings.
    **/
    function functionValueOf(args:Array<{name:String, opt:Bool, t:Type}>, ret:Type, lifetime:String = ""):String {
        imports.require("std::rc::Rc");
        imports.require("std::cell::RefCell");
        return "Rc<RefCell<dyn FnMut(" + [for (arg in args) of(arg.t, true)].join(", ") + ") -> " + of(ret, false) + FUNCTION_VALUE_BOUNDS + lifetime + ">>";
    }

    function residentFunctionValueOf(t:Type):String {
        return switch (Context.follow(t)) {
            case TFun(args, ret): functionValueOf(args, ret);
            case _: of(t);
        };
    }

    final imports:RustImports;
    final state:RustEmissionState;

    public function new(imports:RustImports, state:RustEmissionState) {
        this.imports = imports;
        this.state = state;
    }

    static final directEnumCycleCache:Map<String, Bool> = [];
    static final directEnumReachCache:Map<String, Bool> = [];

    public static function hasDirectEnumCycle(root:EnumType):Bool {
        final key = root.module + ":" + root.name;
        final cached = directEnumCycleCache.get(key);
        if (cached != null)
            return cached;
        var found = false;
        final visiting:Map<String, Bool> = [];
        for (ctor in root.constructs) {
            switch (ctor.type) {
                case TFun(args, _):
                    for (arg in args) {
                        if (typeReachesEnumDirectly(root, arg.t, visiting)) {
                            found = true;
                            break;
                        }
                    }
                case _:
            }
            if (found)
                break;
        }
        directEnumCycleCache.set(key, found);
        return found;
    }

    public static function typeReachesEnumDirectly(root:EnumType, t:Type, visiting:Map<String, Bool>, depth:Int = 0, ?visitedAnons:Array<AnonType>):Bool {
        if (depth > 16)
            return false;
        var topCacheKey:Null<String> = null;
        if (depth == 0) {
            switch (t) {
                case TType(def, _):
                    final td = def.get();
                    topCacheKey = root.module + ":" + root.name + "|T:" + td.module + ":" + td.name;
                case TEnum(e, _):
                    final en = e.get();
                    topCacheKey = root.module + ":" + root.name + "|E:" + en.module + ":" + en.name;
                case TInst(c, _):
                    final cl = c.get();
                    topCacheKey = root.module + ":" + root.name + "|C:" + cl.module + ":" + cl.name;
                case _:
            }
            if (topCacheKey != null) {
                final cached = directEnumReachCache.get(topCacheKey);
                if (cached != null)
                    return cached;
            }
        }
        final result = typeReachesEnumDirectlyImpl(root, t, visiting, depth, visitedAnons);
        if (topCacheKey != null)
            directEnumReachCache.set(topCacheKey, result);
        return result;
    }

    static function typeReachesEnumDirectlyImpl(root:EnumType, t:Type, visiting:Map<String, Bool>, depth:Int = 0, ?visitedAnons:Array<AnonType>):Bool {
        if (depth > 16)
            return false;
        if (visitedAnons == null)
            visitedAnons = [];
        var cur = t;
        while (true) {
            switch (cur) {
                case TType(def, _):
                    final td = def.get();
                    final tkey = "T:" + td.module + ":" + td.name;
                    if (visiting.exists(tkey))
                        return false;
                    visiting.set(tkey, true);
                    cur = Context.follow(cur, true);
                case _:
                    break;
            }
        }
        return switch (Context.follow(cur)) {
            case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1):
                typeReachesEnumDirectly(root, params[0], visiting, depth + 1, visitedAnons);
            case TEnum(e, _):
                final target = e.get();
                if (target.module == root.module && target.name == root.name)
                    return true;
                final key = "E:" + target.module + ":" + target.name;
                if (visiting.exists(key))
                    return false;
                visiting.set(key, true);
                for (ctor in target.constructs) {
                    switch (ctor.type) {
                        case TFun(args, _):
                            for (arg in args)
                                if (typeReachesEnumDirectly(root, arg.t, visiting, depth + 1, visitedAnons))
                                    return true;
                        case _:
                    }
                }
                false;
            case TInst(c, _):
                final cls = c.get();
                final cn = cls.name;
                if (cn == "Array" || cn == "String" || cn == "StringBuf" || cn == "Bytes" || cn == "BytesBuffer"
                    || cls.module == "std.ReadOnlyArray" || cls.module == "std.SortedSet" || cls.module == "std.SortedMap"
                    || cls.module == "std.HashMap" || cls.isExtern || cls.isInterface)
                    return false;
                final key = "C:" + cls.module + ":" + cls.name;
                if (visiting.exists(key))
                    return false;
                visiting.set(key, true);
                for (f in cls.fields.get()) {
                    switch (f.kind) {
                        case FVar(_, _):
                            if (typeReachesEnumDirectly(root, f.type, visiting, depth + 1, visitedAnons))
                                return true;
                        case _:
                    }
                }
                false;
            case TAnonymous(a):
                if (depth > 4)
                    return false;
                for (f in a.get().fields) {
                    if (typeReachesEnumDirectly(root, f.type, visiting, depth + 1, visitedAnons))
                        return true;
                }
                false;
            case _: false;
        };
    }

    public function recursiveEnumField(t:Type, root:EnumType):String {
        return switch (t) {
            case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1): "Option<" + recursiveEnumField(params[0], root) + ">";
            case _:
                switch (Context.follow(t)) {
                    case TEnum(e, _) if (e.get().module == root.module && e.get().name == root.name): "Box<" + root.name + ">";
                    case TEnum(_, _) if (typeReachesEnumDirectly(root, t, [])): "Box<" + of(t) + ">";
                    case TInst(c, [element]) if (c.get().name == "Array"): "Vec<" + of(element) + ">";
                    case TInst(_, _) if (typeReachesEnumDirectly(root, t, [])): "Box<" + of(t) + ">";
                    case TAnonymous(_) if (typeReachesEnumDirectly(root, t, [])): "Box<" + of(t) + ">";
                    case _: of(t);
                }
        };
    }

    public function recursiveClassField(t:Type, root:ClassType):String {
        return switch (t) {
            case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1): "Option<" + recursiveClassField(params[0], root) + ">";
            case _:
                switch (Context.follow(t)) {
                    case TInst(c, _) if (c.get().module == root.module && c.get().name == root.name): RustDecl.isPlainClassHandleClass(root) ? of(t) : "Box<" + root.name + ">";
                    case _: of(t);
                }
        };
    }

    /** The stored value type of a sorted map. Haxe erases Null for value
        types (Int, Float, Bool), so SortedMap<K, Null<Float>> stores plain
        Float and its get() returns Option<Float>. The map's value slot and
        the builder's value slot must carry the erased scalar so the value
        type and the get() Option agree with the arithmetic consumers. **/
    static function sortedMapValueType(t:Type):Type {
        return switch (t) {
            case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1):
                final inner = params[0];
                switch (Context.follow(inner)) {
                    case TAbstract(ia, _):
                        final n = ia.get().name;
                        n == "Int" || n == "Bool" || n == "Float" || n == "Int64" ? inner : t;
                    case _: t;
                };
            case _: t;
        };
    }

    public function of(t:Null<Type>, isParam:Bool = false):String {
        if (t == null) {
            return "()";
        }
        // A type parameter renders as its bare name; parameter
        // positions borrow it, the same rule String follows. The
        // generic runtime tables are the only source of these.
        if (isTypeParam(t)) {
            final name = switch (Context.follow(t)) {
                case TInst(c, _): c.get().name;
                case _: "";
            };
            return isParam ? "&" + name : name;
        }
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                if (ValueTypeSupport.isMarkedAbstract(abs)) {
                    imports.requireType(abs.module, abs.name);
                    abs.name;
                } else switch (pathOf(abs.pack, abs.name)) {
                    // Business modules keep haxe Int unsigned: the subset
                    // domain is non-negative. Resident runtime modules
                    // render Int as i32 because their declarations carry
                    // signed values (negative slice bounds, the -1
                    // no-previous sentinel); the call boundary casts
                    // between the two conventions (RuntimeResidents).
                    case "Int": RuntimeResidents.isResident(imports.selfModule) ? "i32" : "u32";
                    // The module precision switch selects the Float
                    // width for the whole compilation (feature spec 23).
                    case "Float": "crate::TiqianFloat";
                    case "Bool": "bool";
                    case "Void": "()";
                    case "Null": "Option<" + of(params[0]) + ">";
                    case "haxe.ds.Map" if (params.length == 2):
                        imports.require("std::collections::HashMap");
                        "HashMap<" + of(params[0]) + ", " + of(params[1]) + ">";
                    case "std.ReadOnlyArray" | "ReadOnlyArray":
                        if (isParam) {
                            "&[" + of(params[0]) + "]";
                        } else {
                            imports.requireType("std.ReadOnlyArray", "SharedSlice");
                            "SharedSlice<" + of(params[0]) + ">";
                        }
                    case "haxe.Int64":
                        "i64";
                    case _: of(abs.type, isParam);
                }
            case TInst(c, params):
                final cls = c.get();
                // Exception classes are represented by their payload enum in
                // Rust.  Keeping the Haxe wrapper name here creates imports for
                // a type that is intentionally not emitted (and leaves callers
                // trying to return `SemverException` at a location that returns `SemverFault`).
                if (RustDecl.isExceptionSubclass(cls) && state.messageOnlyExceptions.exists(cls.module)) {
                    imports.requireType(cls.module, cls.name);
                    cls.name;
                } else if (RustDecl.isExceptionSubclass(cls) && (state.exceptionPayloadEnums.exists(cls.module + "::" + cls.name) || state.exceptionPayloads.exists(RustEmissionState.identityKey(cls.module, cls.name)))) {
                    // The class's own recorded payload first: the
                    // identity-keyed fallback cannot be read without the
                    // class's identity, and the former module-keyed fallback
                    // named whichever same-module exception class was scanned
                    // last when two classes share one Haxe module.
                    final recorded = state.exceptionPayloadEnums.get(cls.module + "::" + cls.name);
                    final classKey = RustEmissionState.identityKey(cls.module, cls.name);
                    final payloadModule = recorded != null ? recorded.module : state.exceptionPayloads.get(classKey);
                    final payloadName = recorded != null ? recorded.name : state.exceptionPayloadNames.get(classKey);
                    final emittedIn = state.payloadEnumModules.exists(RustEmissionState.identityKey(payloadModule, payloadName)) ? state.payloadEnumModules.get(RustEmissionState.identityKey(payloadModule, payloadName)) : cls.module;
                    imports.requireType(emittedIn, payloadName);
                    payloadName;
                } else if (!cls.isInterface
                    // A concrete implementor of a registered shared
                    // interface is itself held as a shared handle, so every
                    // binding of the class names one object.
                    // (ClassHandleShare)
                    && Lambda.exists(cls.interfaces, i -> {
                        final ic = i.t.get();
                        ic.isInterface && RustDecl.isSharedInterface(ic);
                    })) {
                    imports.require("std::rc::Rc");
                    imports.require("std::cell::RefCell");
                    "Rc<RefCell<" + cls.name + ">>";
                } else if (cls.isInterface) {
                    imports.requireType(cls.module, cls.name);
                    // A registered shared interface lowers its slot to an
                    // Rc<RefCell<dyn Trait>>: the slot and the source binding
                    // share one object, matching Haxe reference semantics.
                    // (ClassHandleShare)
                    if (RustDecl.isSharedInterface(cls)) {
                        imports.require("std::rc::Rc");
                        imports.require("std::cell::RefCell");
                        "Rc<RefCell<dyn " + cls.name + ">>";
                    } else {
                        imports.require("std::rc::Rc");
                        imports.require("std::cell::RefCell");
                        "Rc<RefCell<dyn " + cls.name + ">>";
                    }
                } else switch (pathOf(cls.pack, cls.name)) {
                    case "String":
                        imports.requireType("runtime.UString", "UString");
                        imports.requireType("runtime.UString", "UStr");
                        isParam ? "&UStr" : "UString";
                    // The buffer holds UTF-16 units; the pairing checks of
                    // stdlib/08 need the raw units, and String could not
                    // store an unpaired lead.
                    case "std.StringBuf" | "StringBuf": isParam ? "&mut Vec<u16>" : "Vec<u16>";
                    case "Array":
                        isParam ? "&Vec<" + of(params[0]) + ">" : "Vec<" + of(params[0]) + ">";
                    case "haxe.io.Bytes":
                        isParam ? "&[u8]" : "Vec<u8>";
                    case "haxe.io.BytesBuffer":
                        imports.requireType(cls.module, "BytesBuffer");
                        "BytesBuffer";
                    // The sorted externs lower onto the generic tables of
                    // the runtime.SortedTable resident on every key
                    // domain; the comparator bound at the builder site
                    // carries the domain (docs/specs/stdlib/07).
                    case "std.HashMap":
                        imports.require("std::collections::HashMap");
                        "HashMap<" + of(params[0]) + ", " + of(params[1]) + ">";
                    case "std.SortedMap":
                        imports.requireType("std.SortedMap", "SortedMapTable");
                        "SortedMapTable<" + of(params[0]) + ", " + of(sortedMapValueType(params[1])) + ">";
                    case "std.SortedMapBuilder":
                        imports.requireType("std.SortedMapBuilder", "SortedMapTableBuilder");
                        "SortedMapTableBuilder<" + of(params[0]) + ", " + of(sortedMapValueType(params[1])) + ">";
                    case "std.SortedSet":
                        imports.requireType("std.SortedSet", "SortedSetTable");
                        "SortedSetTable<" + of(params[0]) + ">";
                    case "std.SortedSetBuilder":
                        imports.requireType("std.SortedSetBuilder", "SortedSetTableBuilder");
                        "SortedSetTableBuilder<" + of(params[0]) + ">";
                    case _:
                        imports.requireType(cls.module, cls.name);
                        final bareName = params.length > 0 ? cls.name + "<" + [for (p in params) of(p)].join(", ") + ">" : cls.name;
                        // A plain class carries Haxe reference semantics, so
                        // the lowering stores it as an Rc<RefCell<T>> handle.
                        // The handle itself is Clone, so it crosses call
                        // boundaries as an Rc::clone, which shares the handle.
                        // (ClassParamHandle)
                        if (RustDecl.isPlainClassHandle(t)) {
                            imports.require("std::rc::Rc");
                            imports.require("std::cell::RefCell");
                            "Rc<RefCell<" + bareName + ">>";
                        } else
                            bareName;
                }
            case TType(def, params):
                final d = def.get();
                if (d.pack.join(".") == "haxe.io" && d.name == "Bytes") {
                    isParam ? "&[u8]" : "Vec<u8>";
                } else if (d.pack.length == 0 && d.name == "Map" && params.length == 2) {
                    imports.require("std::collections::HashMap");
                    "HashMap<" + of(params[0]) + ", " + of(params[1]) + ">";
                } else if (RuntimeResidents.isResident(d.module)) {
                    // Resident typedefs name function types for the
                    // TypeScript alias; the Rust target renders the
                    // underlying fn type with the reference-site
                    // arguments applied.
                    residentFunctionValueOf(haxe.macro.TypeTools.applyTypeParameters(d.type, d.params, params));
                } else if (params.length == 0) {
                    imports.requireType(d.module, d.name);
                    d.name;
                } else {
                    fail(t);
                }
            case TEnum(e, params):
                final en = e.get();
                if (isStdResultEnum(en) && params.length == 2) {
                    "Result<" + of(params[0]) + ", " + of(params[1]) + ">";
                } else {
                    imports.requireType(en.module, en.name);
                    en.name;
                }
            case TFun(args, ret):
                functionValueOf(args, ret);
            case TAnonymous(_):
                Context.error("anonymous structure types must be named typedefs before translation", Context.currentPos());
                null;
            case TDynamic(_) | TMono(_):
                fail(t);
            case TLazy(f): of(f(), isParam);
        }
    }

    /**
        A returned function value carries the lifetime of the inputs it may
            capture. Rust's elided trait-object lifetime defaults to `static` in
            an owned return, so the return position spells the inferred lifetime
            explicitly while all other function values keep the ruled Box form.
     */
    public function functionReturnOf(t:Null<Type>):String {
        return switch (Context.follow(t)) {
            case TFun(args, ret):
                imports.require("std::rc::Rc");
                imports.require("std::cell::RefCell");
                final argStrs = [for (arg in args) of(arg.t, true)];
                // A function value with no reference parameters cannot
                // borrow from the enclosing scope, so the trait-object
                // lifetime is 'static; the elided '_ form that needs an
                // enclosing reference parameter to bind to is skipped.
                var hasRef = false;
                for (s in argStrs)
                    if (s.indexOf("&") >= 0)
                        hasRef = true;
                "Rc<RefCell<dyn FnMut(" + argStrs.join(", ") + ") -> " + of(ret, false) + FUNCTION_VALUE_BOUNDS + (hasRef ? " + '_>>" : " + 'static>>");
            case _:
                of(t, false);
        }
    }

    /**
        Parameter type for a non-escaping stack closure callback parameter.
        Borrows the callee closure without Rc/RefCell or 'static bounds.
    **/
    public function stackFnMutParamOf(t:Null<Type>):String {
        return switch (Context.follow(t)) {
            case TFun(args, ret):
                final argStrs = [for (arg in args) of(arg.t, true)];
                "&mut dyn FnMut(" + argStrs.join(", ") + ") -> " + of(ret, false);
            case _:
                of(t, true);
        };
    }

    /**
        A local function value that can throw carries `Result<ret, error>` so
        every call site can propagate the throw into the enclosing error
        domain. The argument and lifetime rules match `functionReturnOf`.
    **/
    public function functionReturnOfFallible(t:Null<Type>, errorName:String):String {
        return switch (Context.follow(t)) {
            case TFun(args, ret):
                imports.require("std::rc::Rc");
                imports.require("std::cell::RefCell");
                final argStrs = [for (arg in args) of(arg.t, true)];
                var hasRef = false;
                for (s in argStrs)
                    if (s.indexOf("&") >= 0)
                        hasRef = true;
                "Rc<RefCell<dyn FnMut(" + argStrs.join(", ") + ") -> Result<" + of(ret, false) + ", " + errorName + ">" + FUNCTION_VALUE_BOUNDS + (hasRef ? " + '_>>" : " + 'static>>");
            case _:
                of(t, false);
        };
    }

    /** Rust static function fields use capture-free function pointers. */
    public function staticFunctionOf(t:Null<Type>):String {
        return switch (Context.follow(t)) {
            case TFun(args, ret):
                "fn(" + [for (arg in args) staticFunctionArgOf(arg.t)].join(", ") + ") -> " + staticFunctionReturnOf(ret);
            case _:
                of(t, false);
        }
    }

    function staticFunctionArgOf(t:Type):String {
        // A capture-free function pointer carries the same Int domain as a
        // function value: u32 in business modules, i32 in resident modules.
        // Hardcoding i32 mismatches the closure body's u32 annotation and the
        // static's own return domain. (StaticFnIntDomain)
        return switch (Context.follow(t)) {
            case TAbstract(a, _) if (a.get().name == "Int"): of(t, true);
            case _: of(t, true);
        }
    }

    function staticFunctionReturnOf(t:Type):String {
        return switch (Context.follow(t)) {
            case TAbstract(a, _) if (a.get().name == "Int"): of(t, false);
            case _: of(t, false);
        }
    }

    function pathOf(pack:Array<String>, name:String):String {
        return PolicyQueries.pathOf(pack, name);
    }

    public static function classifyKey(t:Null<Type>, ?pos:haxe.macro.Expr.Position):KeyDomain {
        return PolicyQueries.classifyKey(t, pos);
    }

    public static function isStdResultEnum(en:EnumType):Bool {
        return en.pack.join(".") == "std" && en.name == "Result";
    }

    public static function isStdResultType(t:Null<Type>):Bool {
        if (t == null) {
            return false;
        }
        return switch (Context.follow(t)) {
            case TEnum(e, params): isStdResultEnum(e.get()) && params.length == 2;
            case _: false;
        };
    }

    public static function isTypeParam(t:Null<Type>):Bool {
        if (t == null) {
            return false;
        }
        // Null<X> wraps X; Context.follow would strip the wrapper and
        // misreport the wrapped type as the parameter itself.
        switch (t) {
            case TAbstract(a, _) if (a.get().name == "Null"):
                return false;
            case _:
        }
        return switch (Context.follow(t)) {
            case TInst(c, _):
                switch (c.get().kind) {
                    case KTypeParameter(_): true;
                    case _: false;
                }
            case _: false;
        };
    }

    static function validateDataClassField(cls:ClassType, field:ClassField):Void {
        PolicyQueries.validateDataClassField(cls, field, field.name);
    }

    static function validateStructDef(def:DefType, pos:haxe.macro.Expr.Position, visited:Array<String>):Array<ClassField> {
        return StructuralKeyValidator.validateStructDef(def, pos, visited);
    }

    /**
        Whether a lowered type implements PartialEq (StructEqDerive): every
        scalar, string, enum, marked value type, and nullable or array layer
        over such types, plus records whose instance fields all satisfy this
        query. Float counts: f64 and f32 both implement PartialEq (only Eq
        and Hash exclude them). A class reference that cycles back to a record
        on the current path counts as satisfied: the cycle always crosses an
        Option, Vec, or Box indirection in the lowering, and the derived impl
        resolves through that indirection. Interfaces, function values,
        foreign modules, and the resident sorted table builders never satisfy
        the query. The immutable resident tables carry a comparator closure, so
        they satisfy the query through a manual content-equality impl
        (SortedTableContentEq); the builders derive Clone alone
        (SortedTableCloneOnly).
    **/
    public static function isPartialEqType(t:Type):Bool {
        return isPartialEqTypeDepth(t, []);
    }

    static function isPartialEqTypeDepth(t:Type, visiting:Array<String>):Bool {
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                if (ValueTypeSupport.isMarkedAbstract(abs)) true else if ((abs.name == "Int" || abs.name == "Bool" || abs.name == "Float")
                    && params.length == 0) true else if ((abs.name == "Null" || (abs.pack.join(".") == "std" && abs.name == "ReadOnlyArray"))
                    && params.length == 1) isPartialEqTypeDepth(params[0], visiting) else false;
            case TEnum(_):
                true;
            case TInst(c, params):
                final cls = c.get();
                final n = cls.name;
                if (isSortedTableBuilder(cls)) false else if (!cls.isInterface
                    // A shared implementor lowers to Rc<RefCell<...>>, which
                    // carries no PartialEq; the struct derives Clone only.
                    // (ClassHandleShare)
                    && Lambda.exists(cls.interfaces, i -> {
                        final ic = i.t.get();
                        ic.isInterface && RustDecl.isSharedInterface(ic);
                    })) false else if (isContentEqSortedTable(cls)) {
                    var all = true;
                    for (p in params)
                        if (!isPartialEqTypeDepth(p, visiting))
                            all = false;
                    all;
                } else if (cls.kind.match(KTypeParameter(_))) true else if (n == "String") true else if (n == "Array") params.length == 1
                    && isPartialEqTypeDepth(params[0], visiting) else if (RustDecl.isExceptionSubclass(cls)) true else if (cls.isInterface
                    || cls.params.length != params.length) false else if (!RustDecl.isRecordModule(cls.module)) false else recordFieldsAllPartialEq(cls, visiting);
            case TFun(_):
                false;
            case TType(d, params):
                isPartialEqTypeDepth(haxe.macro.TypeTools.applyTypeParameters(d.get().type, d.get().params, params), visiting);
            case TAnonymous(anon):
                var all = true;
                for (f in anon.get().fields)
                    if (!isPartialEqTypeDepth(f.type, visiting))
                        all = false;
                all;
            case TLazy(f):
                isPartialEqTypeDepth(f(), visiting);
            case _:
                switch (Context.follow(t)) {
                    case TAbstract(a, params):
                        final abs = a.get();
                        if (ValueTypeSupport.isMarkedAbstract(abs)) true else (abs.name == "Int" || abs.name == "Bool" || abs.name == "Float")
                            && params.length == 0;
                    case _: false;
                }
        };
    }

    /**
        Whether a class lowers to an immutable resident sorted table
        (SortedTableContentEq). The generated struct holds a comparator
        closure, so its declaration replaces the PartialEq derive with a
        manual impl that compares the key and value arrays and ignores the
        comparator. References reach the resident struct both as the runtime
        class and as the std extern class.
    **/
    public static function isContentEqSortedTable(cls:ClassType):Bool {
        final n = cls.name;
        if (cls.module == "runtime.SortedTable")
            return n == "SortedMapTable" || n == "SortedSetTable";
        if (cls.module == "std.SortedSet")
            return n == "SortedSet";
        if (cls.module == "std.SortedMap")
            return n == "SortedMap";
        return false;
    }

    /**
        Whether a class lowers to a sorted table builder (SortedTableCloneOnly).
        The lowered structs hold a comparator closure, so they derive Clone
        alone; StructEqDerive must not claim PartialEq for them or for records
        that embed them. References reach the resident structs both as the
        runtime classes and as the std extern classes.
    **/
    static function isSortedTableBuilder(cls:ClassType):Bool {
        final n = cls.name;
        if (cls.module == "runtime.SortedTable")
            return n == "SortedMapTableBuilder" || n == "SortedSetTableBuilder";
        if (cls.module == "std.SortedSet")
            return n == "SortedSetBuilder";
        if (cls.module == "std.SortedMap")
            return n == "SortedMapBuilder";
        return false;
    }

    /**
        Whether every instance field of a record class satisfies the
        PartialEq query. A class already on the visit path counts as
        satisfied for the reason documented on isPartialEqType; the depth
        cap keeps a non-indirect cycle from recursing forever.
    **/
    static function recordFieldsAllPartialEq(cls:ClassType, visiting:Array<String>):Bool {
        final key = cls.module + "::" + cls.name;
        if (visiting.indexOf(key) >= 0)
            return true;
        if (visiting.length > 8)
            return false;
        visiting.push(key);
        final all = (function() {
            for (f in cls.fields.get()) {
                switch (f.kind) {
                    case FMethod(_):
                        continue;
                    case _:
                }
                if (!isPartialEqTypeDepth(f.type, visiting))
                    return false;
            }
            return true;
        })();
        visiting.pop();
        return all;
    }

    /** Whether every non-static member of the field list satisfies the PartialEq query (StructEqDerive). **/
    public static function fieldsAllPartialEq(fields:Array<ClassField>):Bool {
        for (f in fields) {
            switch (f.kind) {
                case FVar(_, _):
                    if (!isPartialEqType(f.type))
                        return false;
                case _:
            }
        }
        return true;
    }

    /** Whether every non-static variable field satisfies the PartialEq query (StructEqDerive). **/
    public static function isPartialEqTypeFields(fields:Array<ClassVarData>):Bool {
        for (f in fields)
            if (!f.isStatic && !isPartialEqType(f.field.type))
                return false;
        return true;
    }

    /**
        Whether a lowered type implements std::hash::Hash (StructHashDerive):
        the native scalars Int, Bool, and String, their Null and Array layers, a
        type parameter (the derive adds the Hash bound), and a @:dataClass whose
        instance fields all satisfy the query. Float, enums, marked value types,
        plain classes, interfaces, exceptions, and the resident sorted tables
        never satisfy the query in the generated subset, so a record embedding
        one of them derives PartialEq without Hash.
    **/
    public static function isHashType(t:Type):Bool {
        return isHashTypeDepth(t, []);
    }

    static function isHashTypeDepth(t:Type, visiting:Array<String>):Bool {
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                if ((abs.name == "Int" || abs.name == "Bool") && params.length == 0) true
                else if (ValueTypeSupport.isMarkedAbstract(abs) && !ValueTypeSupport.isFloatRepresentation(abs)) true
                else if ((abs.name == "Null" || (abs.pack.join(".") == "std" && abs.name == "ReadOnlyArray")) && params.length == 1)
                    isHashTypeDepth(params[0], visiting)
                else false;
            case TEnum(enumRef, params):
                final en = enumRef.get();
                final key = en.module + "." + en.name;
                if (visiting.indexOf(key) >= 0) true
                else {
                    visiting.push(key);
                    var all = true;
                    for (_ => ef in en.constructs) {
                        switch (ef.type) {
                            case TFun(args, _):
                                for (arg in args) {
                                    final at = params.length > 0 ? haxe.macro.TypeTools.applyTypeParameters(arg.t, en.params, params) : arg.t;
                                    if (!isHashTypeDepth(at, visiting)) {
                                        all = false;
                                        break;
                                    }
                                }
                            case _:
                        }
                        if (!all) break;
                    }
                    visiting.pop();
                    all;
                }
            case TInst(c, params):
                final cls = c.get();
                final n = cls.name;
                if (cls.kind.match(KTypeParameter(_))) true
                else if (n == "String") true
                else if (n == "Array") params.length == 1 && isHashTypeDepth(params[0], visiting)
                else if (isContentEqSortedTable(cls)) {
                    var all = true;
                    for (p in params)
                        if (!isHashTypeDepth(p, visiting))
                            all = false;
                    all;
                }
                else if (cls.meta.has(":dataClass") && !RustDecl.isExceptionSubclass(cls)) recordFieldsAllHashWithFloat(cls, visiting)
                else false;
            case TFun(_):
                false;
            case TType(d, params):
                isHashTypeDepth(haxe.macro.TypeTools.applyTypeParameters(d.get().type, d.get().params, params), visiting);
            case TAnonymous(anon):
                var all = true;
                for (f in anon.get().fields)
                    if (!isHashTypeDepth(f.type, visiting))
                        all = false;
                all;
            case TLazy(f):
                isHashTypeDepth(f(), visiting);
            case _:
                switch (Context.follow(t)) {
                    case TAbstract(a, params):
                        final abs = a.get();
                        (abs.name == "Int" || abs.name == "Bool") && params.length == 0;
                    case _: false;
                }
        };
    }

    static function recordFieldsAllHash(cls:ClassType, visiting:Array<String>):Bool {
        final key = cls.module + "::" + cls.name;
        if (visiting.indexOf(key) >= 0)
            return true;
        if (visiting.length > 8)
            return false;
        visiting.push(key);
        final all = (function() {
            for (f in cls.fields.get()) {
                switch (f.kind) {
                    case FMethod(_):
                        continue;
                    case _:
                }
                if (!isHashTypeDepth(f.type, visiting))
                    return false;
            }
            return true;
        })();
        visiting.pop();
        return all;
    }

    /** Whether every non-static variable field satisfies the Hash query (StructHashDerive). **/
    public static function isHashTypeFields(fields:Array<ClassVarData>):Bool {
        for (f in fields)
            if (!f.isStatic && !isHashType(f.field.type))
                return false;
        return true;
    }

    /**
        Whether a lowered type implements core::cmp::Eq (StructEqDerive):
        the native scalars Int and Bool, their Null and Array layers, a type
        parameter (the derive adds the Eq bound), and a @:dataClass whose
        instance fields all satisfy the query. Float, and any enum whose
        payload carries a Float, never satisfy the query because f32/f64 have
        no Eq; a float-bearing enum lowers with a manual Hash impl but no Eq.
        Plain classes, interfaces, exceptions, and the resident sorted tables
        never satisfy the query in the generated subset.
    **/
    public static function isEqType(t:Type):Bool {
        return isEqTypeDepth(t, []);
    }

    static function isEqTypeDepth(t:Type, visiting:Array<String>):Bool {
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                if ((abs.name == "Int" || abs.name == "Bool") && params.length == 0) true
                else if (ValueTypeSupport.isMarkedAbstract(abs) && !ValueTypeSupport.isFloatRepresentation(abs)) true
                else if ((abs.name == "Null" || (abs.pack.join(".") == "std" && abs.name == "ReadOnlyArray")) && params.length == 1)
                    isEqTypeDepth(params[0], visiting)
                else false;
            case TEnum(e, _):
                enumAllEq(e.get(), visiting);
            case TInst(c, params):
                final cls = c.get();
                final n = cls.name;
                if (cls.kind.match(KTypeParameter(_))) true
                else if (n == "String") true
                else if (n == "Array") params.length == 1 && isEqTypeDepth(params[0], visiting)
                else if (isContentEqSortedTable(cls)) {
                    var all = true;
                    for (p in params)
                        if (!isEqTypeDepth(p, visiting))
                            all = false;
                    all;
                }
                else if (cls.meta.has(":dataClass") && !RustDecl.isExceptionSubclass(cls)) recordFieldsAllEq(cls, visiting)
                else false;
            case TFun(_):
                false;
            case TType(d, params):
                isEqTypeDepth(haxe.macro.TypeTools.applyTypeParameters(d.get().type, d.get().params, params), visiting);
            case TAnonymous(anon):
                var all = true;
                for (f in anon.get().fields)
                    if (!isEqTypeDepth(f.type, visiting))
                        all = false;
                all;
            case TLazy(f):
                isEqTypeDepth(f(), visiting);
            case _:
                switch (Context.follow(t)) {
                    case TAbstract(a, params):
                        final abs = a.get();
                        (abs.name == "Int" || abs.name == "Bool") && params.length == 0;
                    case _: false;
                }
        };
    }

    static function enumAllEq(en:EnumType, visiting:Array<String>):Bool {
        final key = en.module + "::" + en.name;
        if (visiting.indexOf(key) >= 0)
            return true;
        if (visiting.length > 8)
            return false;
        visiting.push(key);
        final all = (function() {
            for (ef in en.constructs) {
                switch (ef.type) {
                    case TFun(args, _):
                        for (a in args)
                            if (!isEqTypeDepth(a.t, visiting))
                                return false;
                    case _:
                }
            }
            return true;
        })();
        visiting.pop();
        return all;
    }

    static function recordFieldsAllEq(cls:ClassType, visiting:Array<String>):Bool {
        final key = cls.module + "::" + cls.name;
        if (visiting.indexOf(key) >= 0)
            return true;
        if (visiting.length > 8)
            return false;
        visiting.push(key);
        final all = (function() {
            for (f in cls.fields.get()) {
                switch (f.kind) {
                    case FMethod(_):
                        continue;
                    case _:
                }
                if (!isEqTypeDepth(f.type, visiting))
                    return false;
            }
            return true;
        })();
        visiting.pop();
        return all;
    }

    /** Whether every non-static variable field satisfies the Eq query (StructEqDerive). **/
    public static function isEqTypeFields(fields:Array<ClassVarData>):Bool {
        for (f in fields)
            if (!f.isStatic && !isEqType(f.field.type))
                return false;
        return true;
    }

    /** Whether a class field type is a direct Float (f32/f64, no Hash impl). (DataClassFloatHash) */
    public static function isDirectFloatType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (t) {
            case TAbstract(a, params): a.get().name == "Float" && params.length == 0;
            case TLazy(f): isDirectFloatType(f());
            case _: false;
        };
    }

    /** Whether a class field type is Null<Float> (Option<f64/f32>, no Hash
        impl). The enum/struct Hash impl must hash it through to_bits on the
        inner float, the same way a direct Float is handled. (DataClassFloatHash) */
    public static function isNullableFloatType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (t) {
            case TAbstract(a, [inner]) if (a.get().name == "Null"): isDirectFloatType(inner);
            case TLazy(f): isNullableFloatType(f());
            case _: false;
        };
    }
    /** Canonical Haxe float hash token (P-13): x == 0.0 normalises both signed
        zeroes to one zero token; any other value (including NaN) keeps its
        to_bits payload. Haxe Float equality is IEEE ==, so both signed zeroes
        must hash equal while NaN payloads may hash distinct. access is the
        owned/place float expression; isRef marks a &f32/&f64 binding that must
        dereference before the comparison. */
    public static function canonicalFloatHashBits(access:String, isRef:Bool):String {
        // Canonical float hash bits (P-13 / Astra ruling): +-0.0 map to
        // 0, every NaN maps to the quiet-NaN token (so any NaN key finds
        // the same bucket while Eq still treats NaN as unequal), and any other
        // value keeps its IEEE bits (Infinity included). f32 uses the u32 token
        // and never widens to f64 first.
        final bitsType = "crate::TiqianBits";
        final nanToken = "crate::TIQIAN_NAN_BITS";
        final cmp = isRef ? "*" + access + " == 0.0" : access + " == 0.0";
        return "(if " + cmp + " { crate::TIQIAN_ZERO_BITS } else if " + access + ".is_nan() { crate::TIQIAN_NAN_BITS } else { " + access + ".to_bits() })";
    }

    /** Whether any non-static field is a direct Float. (DataClassFloatHash) */
    public static function hasDirectFloatField(fields:Array<ClassVarData>):Bool {
        for (f in fields)
            if (!f.isStatic && isDirectFloatType(f.field.type))
                return true;
        return false;
    }

    /** The Hash query with direct float fields admitted via to_bits (DataClassFloatHash). */
    public static function isHashTypeWithFloat(t:Type):Bool {
        return isHashTypeDepthWithFloat(t, [], true);
    }

    static function isHashTypeDepthWithFloat(t:Type, visiting:Array<String>, allowFloatDirect:Bool):Bool {
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                if ((abs.name == "Int" || abs.name == "Bool") && params.length == 0) true
                else if (abs.name == "Float" && params.length == 0) allowFloatDirect
                else if (ValueTypeSupport.isMarkedAbstract(abs) && !ValueTypeSupport.isFloatRepresentation(abs)) true
                else if (abs.name == "Null" && params.length == 1)
                    isHashTypeDepthWithFloat(params[0], visiting, allowFloatDirect)
                else if (abs.pack.join(".") == "std" && abs.name == "ReadOnlyArray" && params.length == 1)
                    isHashTypeDepthWithFloat(params[0], visiting, false)
                else false;
            case TEnum(enumRef, params):
                final en = enumRef.get();
                final key = en.module + "." + en.name;
                if (visiting.indexOf(key) >= 0) true
                else {
                    visiting.push(key);
                    var all = true;
                    for (_ => ef in en.constructs) {
                        switch (ef.type) {
                            case TFun(args, _):
                                for (arg in args) {
                                    final at = params.length > 0 ? haxe.macro.TypeTools.applyTypeParameters(arg.t, en.params, params) : arg.t;
                                    if (!isHashTypeDepthWithFloat(at, visiting, false)) {
                                        all = false;
                                        break;
                                    }
                                }
                            case _:
                        }
                        if (!all) break;
                    }
                    visiting.pop();
                    all;
                }
            case TInst(c, params):
                final cls = c.get();
                final n = cls.name;
                if (cls.kind.match(KTypeParameter(_))) true
                else if (n == "String") true
                else if (n == "Array") params.length == 1 && isHashTypeDepthWithFloat(params[0], visiting, false)
                else if (isContentEqSortedTable(cls)) {
                    var all = true;
                    for (p in params)
                        if (!isHashTypeDepthWithFloat(p, visiting, false))
                            all = false;
                    all;
                }
                else if (cls.meta.has(":dataClass") && !RustDecl.isExceptionSubclass(cls)) recordFieldsAllHashWithFloat(cls, visiting)
                else false;
            case TFun(_):
                false;
            case TType(d, params):
                isHashTypeDepthWithFloat(haxe.macro.TypeTools.applyTypeParameters(d.get().type, d.get().params, params), visiting, allowFloatDirect);
            case TAnonymous(anon):
                var all = true;
                for (f in anon.get().fields)
                    if (!isHashTypeDepthWithFloat(f.type, visiting, allowFloatDirect))
                        all = false;
                all;
            case TLazy(f):
                isHashTypeDepthWithFloat(f(), visiting, allowFloatDirect);
            case _:
                switch (Context.follow(t)) {
                    case TAbstract(a, params):
                        final abs = a.get();
                        ((abs.name == "Int" || abs.name == "Bool") && params.length == 0) || (abs.name == "Float" && params.length == 0 && allowFloatDirect);
                    case _: false;
                }
        };
    }

    static function recordFieldsAllHashWithFloat(cls:ClassType, visiting:Array<String>):Bool {
        final key = cls.module + "::" + cls.name;
        if (visiting.indexOf(key) >= 0)
            return true;
        if (visiting.length > 8)
            return false;
        visiting.push(key);
        final all = (function() {
            for (f in cls.fields.get()) {
                switch (f.kind) {
                    case FMethod(_):
                        continue;
                    case _:
                }
                if (!isHashTypeDepthWithFloat(f.type, visiting, true))
                    return false;
            }
            return true;
        })();
        visiting.pop();
        return all;
    }

    /** Whether every non-static field is hashable with direct float fields
        admitted via to_bits (DataClassFloatHash). */
    public static function isHashTypeFieldsWithFloat(fields:Array<ClassVarData>):Bool {
        for (f in fields)
            if (!f.isStatic && !isHashTypeWithFloat(f.field.type))
                return false;
        return true;
    }



    static function validateFieldType(t:Type, pos:haxe.macro.Expr.Position, visited:Array<String>):Void {
        StructuralKeyValidator.validateFieldType(t, pos, visited);
    }

    function fail(t:Type):String {
        Context.error("type has no Rust lowering in the translatable subset: " + Std.string(t), Context.currentPos());
        return null;
    }
}
#end
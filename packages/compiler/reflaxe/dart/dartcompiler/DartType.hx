package dartcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import StructuralKeyValidator;
import PolicyQueries;

/**
    Type mapping from the translatable Haxe subset to Dart, per
    docs/specs/stdlib/06-std-modules.md and the stdlib rulings: Int is `int` and
    Float is `double` (numbers ruling; the VM integer is a 64-bit machine
    word, wider than the i32 domain exactly as `number` is on the
    TypeScript target), haxe.io.Bytes is `List<int>` (stdlib/01),
    haxe.io.BytesBuffer erases to the same list (stdlib/02), String is
    native `String` on business modules and residents alike because the
    language stores UTF-16 natively, and ReadOnlyArray erases to the
    `List` it wraps (features/18). Sorted tables keep the resident
    generated classes of runtime.SortedTable.
**/
class DartType {
    final imports:DartImports;

    public function new(imports:DartImports) {
        this.imports = imports;
    }

    public function of(t:Null<Type>):String {
        if (t == null) {
            return "void";
        }
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                // Null<T> must unwrap before any other shape check: the
                // path-spelled "Null" case misses the StdTypes module path
                // and falls through to the underlying enum/enum-like type,
                // dropping the "?" from a declared local annotation.
                if (abs.name == "Null" && params.length == 1) {
                    return wrapOptional(of(params[0]));
                }
                if (ValueTypeSupport.isMarkedAbstract(abs)) {
                    final prefix = imports.type(abs.module, abs.name);
                    prefix.length > 0 ? prefix + "." + abs.name : abs.name;
                } else switch (pathOf(abs.pack, abs.name)) {
                    case "Int": "int";
                    case "Float": "double";
                    case "Bool": "bool";
                    case "Void": "void";
                    case "Null": wrapOptional(of(params[0]));
                    case "haxe.ds.Map" if (params.length == 2): "Map<" + of(params[0]) + ", " + of(params[1]) + ">";
                    case "std.ReadOnlyArray": "List<" + of(params[0]) + ">";
                    case "haxe.Int64": "int";
                    case _: of(abs.type);
                }
            case TInst(c, params):
                final cls = c.get();
                switch (pathOf(cls.pack, cls.name)) {
                    case "String": "String";
                    // The bare haxe.Exception base maps to the runtime
                    // BoringException; subclasses lower through DartDecl's
                    // exception chain and never reach this case.
                    case "haxe.Exception": runtimeExceptionTypeRef();
                    case "std.StringBuf" | "StringBuf": "List<int>";
                    case "Array": "List<" + of(params[0]) + ">";
                    case "haxe.io.Bytes":
                        imports.useTypedData();
                        "Uint8List";
                    case "haxe.io.BytesBuffer": "List<int>";
                    case "std.HashMap": "Map<" + of(params[0]) + ", " + of(params[1]) + ">";
                    case "std.SortedMap": runtimeTypeRef("SortedMapTable", params);
                    case "std.SortedMapBuilder": runtimeTypeRef("SortedMapTableBuilder", params);
                    case "std.SortedSet": runtimeTypeRef("SortedSetTable", params);
                    case "std.SortedSetBuilder": runtimeTypeRef("SortedSetTableBuilder", params);
                    case _:
                        final prefix = imports.value(cls.module, cls.name);
                        final head = prefix.length > 0 ? prefix + "." + cls.name : cls.name;
                        params.length > 0 ? head + "<" + [for (p in params) of(p)].join(", ") + ">" : head;
                }
            case TType(def, params):
                final d = def.get();
                if (d.pack.join(".") == "haxe.io" && d.name == "Bytes") {
                    imports.useTypedData();
                    "Uint8List";
                } else if (d.pack.length == 0 && d.name == "Map" && params.length == 2) {
                    "Map<" + of(params[0]) + ", " + of(params[1]) + ">";
                } else if (RuntimeResidents.isResident(d.module) && params.length > 0) {
                    // A resident named function type expands inline with its
                    // arguments applied; the comparator alias of the sorted
                    // tables reaches its fields this way.
                    ofSubstituted(d.type, d.params, params);
                } else if (params.length == 0) {
                    final prefix = imports.type(d.module, d.name);
                    prefix.length > 0 ? prefix + "." + d.name : d.name;
                } else {
                    fail(t);
                }
            case TEnum(e, params):
                final en = e.get();
                if (isStdResultEnum(en) && params.length == 2) {
                    return runtimeTypeRef("BoringResult", params);
                }
                final prefix = imports.type(en.module, en.name);
                final head = prefix.length > 0 ? prefix + "." + en.name : en.name;
                params.length > 0 ? head + "<" + [for (p in params) of(p)].join(", ") + ">" : head;
            case TFun(args, ret):
                // Dart spells a function type with the return first.
                of(ret) + " Function(" + [for (arg in args) of(arg.t)].join(", ") + ")";
            case TAnonymous(anon):
                final resolved = resolveAnonymousStructTypedef(anon);
                if (resolved != null) {
                    final prefix = imports.type(resolved.module, resolved.name);
                    return prefix.length > 0 ? prefix + "." + resolved.name : resolved.name;
                }
                final fields = anon.get().fields;
                final fieldNames = [for (f in fields) f.name];
                fieldNames.sort((a, b) -> Reflect.compare(a, b));
                final pos = fields.length > 0 ? fields[0].pos : Context.currentPos();
                Context.error("anonymous structure types must be named typedefs before translation (fields: " + fieldNames.join(", ") + ")", pos);
                null;
            case TDynamic(_) | TMono(_):
                fail(t);
            case TLazy(f): of(f());
        }
    }

    /**
        A type of the runtime library with its arguments applied. The
        prefix registers the runtime reference: business files import the
        runtime library as `runtime`, resident files already live in it.
    **/
    function runtimeTypeRef(name:String, params:Array<Type>):String {
        final prefix = imports.runtimePrefix();
        final head = prefix.length > 0 ? prefix + "." + name : name;
        return head + "<" + [for (p in params) of(p)].join(", ") + ">";
    }

    /** The bare haxe.Exception base as the runtime BoringException type. */
    function runtimeExceptionTypeRef():String {
        final prefix = imports.runtimePrefix();
        return prefix.length > 0 ? prefix + ".BoringException" : "BoringException";
    }

    /**
        Renders a type with its type parameters replaced by applied
        arguments, the resident-alias twin of `of`: the comparator alias
        of the sorted-table resident reaches its fields as a typedef
        applied to the class parameters.
    **/
    function ofSubstituted(t:Type, params:Array<TypeParameter>, args:Array<Type>):String {
        return switch (t) {
            case TAbstract(a, params2):
                final abs = a.get();
                for (i in 0...params.length) {
                    if (params[i].name == abs.name) {
                        return of(args[i]);
                    }
                }
                switch (pathOf(abs.pack, abs.name)) {
                    case "Int": "int";
                    case "Float": "double";
                    case "Bool": "bool";
                    case "Void": "void";
                    case "Null": wrapOptional(ofSubstituted(params2[0], params, args));
                    case "std.ReadOnlyArray": "List<" + ofSubstituted(params2[0], params, args) + ">";
                    case _: ofSubstituted(abs.type, params, args);
                }
            case TInst(c, params2):
                final cls = c.get();
                switch (pathOf(cls.pack, cls.name)) {
                    case "String": "String";
                    case "std.StringBuf" | "StringBuf": "List<int>";
                    case "Array": "List<" + ofSubstituted(params2[0], params, args) + ">";
                    case "haxe.io.Bytes":
                        imports.useTypedData();
                        "Uint8List";
                    case _:
                        for (i in 0...params.length) {
                            if (params[i].name == cls.name) {
                                return of(args[i]);
                            }
                        }
                        switch (cls.kind) {
                            case KTypeParameter(_): of(args[resolveParam(params, cls.name)]);
                            case _: cls.name;
                        }
                }
            case TType(def, params2):
                final d = def.get();
                if (d.pack.join(".") == "haxe.io" && d.name == "Bytes") {
                    "List<int>";
                } else if (d.pack.join(".") == "std" && d.name == "ReadOnlyArray") {
                    "List<" + ofSubstituted(params2[0], params, args) + ">";
                } else if (RuntimeResidents.isResident(d.module) && params2.length > 0) {
                    ofSubstituted(d.type, d.params, [for (p in params2) substituteType(p, params, args)]);
                } else if (params2.length == 0) {
                    d.name;
                } else {
                    fail(t);
                }
            case TEnum(e, _):
                e.get().name;
            case TFun(args2, ret):
                // Dart spells a function type with the return first.
                ofSubstituted(ret, params, args) + " Function(" + [for (arg in args2) ofSubstituted(arg.t, params, args)].join(", ") + ")";
            case TLazy(f): ofSubstituted(f(), params, args);
            case _: fail(t);
        }
    }

    static function resolveParam(params:Array<TypeParameter>, name:String):Int {
        for (i in 0...params.length) {
            if (params[i].name == name) {
                return i;
            }
        }
        return 0;
    }

    /**
        Type parameter substitution, the structure-preserving counterpart
        of `ofSubstituted`: rebuilds a type with its parameters replaced
        by applied arguments so a nested alias application carries real
        types, with no rendered-text substitution.
    **/
    static function substituteType(t:Type, params:Array<TypeParameter>, args:Array<Type>):Type {
        return switch (t) {
            case TAbstract(a, ps):
                final abs = a.get();
                for (i in 0...params.length) {
                    if (params[i].name == abs.name) {
                        return args[i];
                    }
                }
                TAbstract(a, [for (p in ps) substituteType(p, params, args)]);
            case TInst(c, ps):
                final cls = c.get();
                switch (cls.kind) {
                    case KTypeParameter(_):
                        args[resolveParam(params, cls.name)];
                    case _:
                        TInst(c, [for (p in ps) substituteType(p, params, args)]);
                }
            case TType(d, ps):
                TType(d, [for (p in ps) substituteType(p, params, args)]);
            case TEnum(e, ps):
                TEnum(e, [for (p in ps) substituteType(p, params, args)]);
            case TFun(fargs, ret):
                TFun([
                    for (a in fargs)
                        {name: a.name, t: substituteType(a.t, params, args), opt: a.opt}
                ], substituteType(ret, params, args));
            case TLazy(f):
                substituteType(f(), params, args);
            case _:
                t;
        }
    }

    /** Optional rendering: a trailing question mark on the whole type. */
    function wrapOptional(inner:String):String {
        return StringTools.endsWith(inner, "?") ? inner : inner + "?";
    }

    function pathOf(pack:Array<String>, name:String):String {
        return PolicyQueries.pathOf(pack, name);
    }

    public static function classifyKey(t:Null<Type>, ?pos:haxe.macro.Expr.Position):KeyDomain {
        return PolicyQueries.classifyKey(t, pos);
    }

    static function validateDataClassField(cls:ClassType, field:ClassField):Void {
        PolicyQueries.validateDataClassField(cls, field, field.name);
    }

    public static function canEmitDataClassComparator(cls:ClassType):Bool {
        return PolicyQueries.canEmitDataClassComparator(cls);
    }

    static function isDataClassFieldKey(t:Type):Bool {
        return PolicyQueries.isDataClassFieldKey(t);
    }

    static function validateStructDef(def:DefType, pos:haxe.macro.Expr.Position, visited:Array<String>):Array<ClassField> {
        return StructuralKeyValidator.validateStructDef(def, pos, visited);
    }

    static function validateFieldType(t:Type, pos:haxe.macro.Expr.Position, visited:Array<String>):Void {
        StructuralKeyValidator.validateFieldType(t, pos, visited);
    }

    public static function isStdResultEnum(en:EnumType):Bool {
        return en.pack.length == 1 && en.pack[0] == "std" && en.name == "Result";
    }

    public static function stdResultParams(t:Null<Type>):Null<{ok:Type, err:Type}> {
        if (t == null) {
            return null;
        }
        return switch (Context.follow(t)) {
            case TEnum(e, params) if (params.length == 2 && isStdResultEnum(e.get())):
                {ok: params[0], err: params[1]};
            case _: null;
        };
    }

    public static function isStdResultType(t:Null<Type>):Bool {
        return stdResultParams(t) != null;
    }

    static function resolveAnonymousStructTypedef(anon:Ref<AnonType>):Null<DefType> {
        final def = DartDecl.structTypedefs.get(DartDecl.structureSignature(anon));
        if (def != null) {
            return def.get();
        }
        final unified = PolicyQueries.matchStructTypedefDefByUnification(anon, DartDecl.structTypedefs);
        return unified == null ? null : unified.get();
    }

    function fail(t:Type):String {
        Context.error("type has no Dart lowering in the translatable subset: " + Std.string(t), Context.currentPos());
        return null;
    }
}
#end

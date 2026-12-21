package kotlincompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import StructuralKeyValidator;
import PolicyQueries;
import DefaultArgExpander;

/**
    Type mapping from the translatable Haxe subset to Kotlin, per
    docs/specs/features/14-type-system-mapping.md and stdlib rulings.
    Cross-package types record their imports; the payload enum of the
    sealed error fold resolves to its exception class.
**/
class KotlinType {
    final imports:KotlinImports;
    final state:KotlinEmissionState;

    public function new(imports:KotlinImports, state:KotlinEmissionState) {
        this.imports = imports;
        this.state = state;
    }

    public function of(t:Null<Type>):String {
        if (t == null) {
            return "Unit";
        }
        return switch (t) {
            case TAbstract(a, params):
                final abs = a.get();
                if (ValueTypeSupport.isMarkedAbstract(abs)) {
                    imports.requireType(abs.module, abs.name);
                    abs.name;
                } else switch (pathOf(abs.pack, abs.name)) {
                    case "Int": "Int";
                    // The module precision switch selects the Float
                    // width for the whole compilation (feature spec 23).
                    case "Float": FloatPrecision.isF32() ? "Float" : "Double";
                    case "Bool": "Boolean";
                    case "Void": "Unit";
                    case "Null": of(params[0]) + "?";
                    case "haxe.ds.Map" if (params.length == 2): "MutableMap<" + of(params[0]) + ", " + of(params[1]) + ">";
                    case "std.ReadOnlyArray":
                        "List<" + of(params[0]) + ">";
                    case "haxe.Int64":
                        "Long";
                    case _: of(abs.type);
                }
            case TInst(c, params):
                final cls = c.get();
                switch (pathOf(cls.pack, cls.name)) {
                    case "String": "String";
                    case "haxe.Exception": "RuntimeException";
                    case "std.StringBuf" | "StringBuf": "StringBuilder";
                    case "Array":
                        "MutableList<" + of(params[0]) + ">";
                    case "haxe.io.Bytes": "ByteArray";
                    case "haxe.io.BytesBuffer":
                        imports.requireType(cls.module, "BytesBuffer");
                        "BytesBuffer";
                    case "std.HashMap": "HashMap<" + of(params[0]) + ", " + of(params[1]) + ">";
                    case "std.SortedMap":
                        imports.requireType(cls.module, "SortedMapTable");
                        // A nullable value type argument stays nullable: the
                        // stored values are the same domain the caller puts,
                        // so null must survive the round trip.
                        // (GenericReceiverParamNullability)
                        "SortedMapTable<" + of(params[0]) + ", " + of(params[1]) + ">";
                    case "std.SortedMapBuilder":
                        imports.requireType(cls.module, "SortedMapTableBuilder");
                        "SortedMapTableBuilder<" + of(params[0]) + ", " + of(params[1]) + ">";
                    case "std.SortedSet":
                        imports.requireType(cls.module, "SortedSetTable");
                        "SortedSetTable<" + of(params[0]) + ">";
                    case "std.SortedSetBuilder":
                        imports.requireType(cls.module, "SortedSetTableBuilder");
                        "SortedSetTableBuilder<" + of(params[0]) + ">";
                    case _:
                        // The declaration name of an @:native extern, so a
                        // type reference and its import agree with the
                        // emitted shim.
                        final declared = KotlinImports.declarationName(cls.module, cls.name);
                        imports.requireType(cls.module, declared);
                        if (params.length > 0) {
                            declared + "<" + [for (p in params) of(p)].join(", ") + ">";
                        } else {
                            declared;
                        }
                }
            case TType(def, params):
                final d = def.get();
                if (d.pack.join(".") == "haxe.io" && d.name == "Bytes") {
                    "ByteArray";
                } else if (d.pack.length == 0 && d.name == "Map" && params.length == 2) {
                    "MutableMap<" + of(params[0]) + ", " + of(params[1]) + ">";
                } else if (RuntimeResidents.isResident(d.module)) {
                    // Resident typedefs name function types for the
                    // TypeScript alias; Kotlin carries no named-alias
                    // requirement, so the reference lowers to the
                    // underlying function type with the arguments
                    // applied at the reference site.
                    of(haxe.macro.TypeTools.applyTypeParameters(d.type, d.params, params));
                } else if (isNullableAlias(d.type)) {
                    // A nullable alias has no Kotlin declaration. Preserve its
                    // nullable payload at the use site.
                    of(haxe.macro.TypeTools.applyTypeParameters(d.type, d.params, params));
                } else if (params.length == 0) {
                    imports.requireType(d.module, d.name);
                    d.name;
                } else {
                    fail(t);
                }
            case TEnum(e, params):
                final en = e.get();
                if (isStdResultEnum(en) && params.length == 2) {
                    imports.requireBoringResult();
                    "BoringResult<" + of(params[0]) + ", " + of(params[1]) + ">";
                } else {
                    final owner = state.payloadEnumOwners.get(en.module);
                    if (owner != null) {
                        imports.requireType(en.pack.concat([owner]).join("."), owner);
                        owner;
                    } else {
                        imports.requireType(en.module, en.name);
                        en.name;
                    }
                }
            case TFun(args, ret):
                "(" + [for (arg in args) of(arg.t)].join(", ") + ") -> " + of(ret);
            case TAnonymous(_):
                Context.error("anonymous structure types must be named typedefs before translation", Context.currentPos());
                null;
            case TDynamic(_) | TMono(_):
                fail(t);
            case TLazy(f): of(f());
        }
    }

    public static function isStdResultEnum(en:EnumType):Bool {
        return en.pack.join(".") == "std" && en.name == "Result";
    }

    public static function stdResultParams(t:Null<Type>):Null<{ok:Type, err:Type}> {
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

    static function isNullableAlias(t:Type):Bool {
        return switch (t) {
            case TAbstract(a, _): a.get().name == "Null";
            case _: false;
        };
    }

    function pathOf(pack:Array<String>, name:String):String {
        return PolicyQueries.pathOf(pack, name);
    }

    /** Wraps a Haxe type in Null<T> so `of` renders it as a Kotlin nullable T?. */
    public function makeNullable(t:Type):Type {
        final nullAbst = switch (Context.getType("Null")) {
            case TAbstract(a, _): a;
            case _: return t;
        };
        return TAbstract(nullAbst, [t]);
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

    function fail(t:Type):String {
        Context.error("type has no Kotlin lowering in the translatable subset: " + Std.string(t), Context.currentPos());
        return null;
    }
}
#end

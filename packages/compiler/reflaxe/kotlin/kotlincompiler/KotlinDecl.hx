package kotlincompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import reflaxe.data.ClassFuncData;
import reflaxe.data.ClassFuncArg;
import reflaxe.data.ClassVarData;
import reflaxe.data.EnumOptionData;
import ValueTypeSupport;
import PolicyQueries;
import TestApplicability;
import reflaxe.kotlin.KotlinTestMeta;
import SourceComparisonAnalysis;
import SourceComparisonAnalysis.SourceComparisonRequest;
import SourceComparisonAnalysis.SourceAdmissionResult;
import SourceComparisonAnalysis.SourceComparisonPlanResult;
import SourceComparisonAnalysis.SourceComparisonOperation;
import SourceComparisonAnalysis.SourceRecordComparisonPlan;
import ValueTypeSupport.ValueTypeOperator;
import ValueTypeSupport.ValueTypeInfo;

/**
    Declaration lowering for Kotlin: classes, objects, sealed error
    hierarchies, and data classes. Every emission derives from the typed
    AST; the exception fold reads the payload enum's options and the
    message function's switch cases.
**/
class KotlinDecl {
    static function isNullType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (t) {
            case TAbstract(a, _): a.get().name == "Null";
            case TLazy(f): isNullType(f());
            case _: false;
        };
    }

    final imports:KotlinImports;
    final types:KotlinType;
    final expr:KotlinExpr;
    final state:KotlinEmissionState;

    public function new(selfModule:String, state:KotlinEmissionState) {
        this.imports = new KotlinImports(selfModule, state);
        this.types = new KotlinType(imports, state);
        this.expr = new KotlinExpr(imports, types, state);
        this.state = state;
    }

    public function renderImports():String {
        return imports.render();
    }

    public function topLevelStatements(e:TypedExpr):String {
        return expr.topLevelStatements(e);
    }

    public function rawExpression(e:TypedExpr):String {
        return expr.rawExpression(e);
    }

    // ------------------------------------------------------------------
    // Classes & Objects
    // ------------------------------------------------------------------

    public function classDecl(cls:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):String {
        expr.resetLocalNames();
        // Kotlin's data class already supplies the same printed form while
        // its parameter order matches the field declaration order. The
        // stage 1 build macro marks its synthetic member so this target can
        // drop it; a reordered class keeps the member as an explicit
        // override (feature spec 37 rule 3).
        funcFields = [for (f in funcFields) if (!isSynthesizedRecordToString(cls, f)) f];
        if (cls.isInterface) {
            final lines:Array<String> = [];
            final sealed = SealedVariantHelper.isSealedInterface(cls) ? "sealed " : "";
            lines.push(sealed + "interface " + cls.name + " {");
            // Kotlin consumers use Haxe getter-only fields with property syntax.
            // Keep the interface facade in sync with the class lowering below.
            for (field in cls.fields.get()) {
                if (!isGetterOnlyProperty(field)) {
                    continue;
                }
                var hasInstanceGetter = false;
                for (f in funcFields) {
                    if (!f.isStatic && f.field.name == "get_" + field.name) {
                        hasInstanceGetter = true;
                        break;
                    }
                }
                if (hasInstanceGetter) {
                    final vis = field.isPublic ? "" : (field.meta.has(":allow") ? "" : "private ");
                    final overrideStr = hasGetterPropertyInInterface(cls, field.name) ? "override " : "";
                    lines.push('    ${vis}${overrideStr}val ${KotlinNameEscape.escape(field.name)}: ${types.of(field.type)} get() = get_${KotlinNameEscape.escape(field.name)}()');
                }
            }
            for (f in funcFields) {
                final args = [
                    for (a in f.args)
                        parameterText(cls, f.field.name, a, !isInterfaceMethod(cls, f))
                ].join(", ");
                final resultParams = KotlinType.stdResultParams(f.ret);
                final retType = resultParams != null ? types.of(resultParams.ok) : types.of(f.ret);
                final ret = retType == "Unit" ? "" : ": " + retType;
                final overridesAny = (f.field.name == "toString" || f.field.name == "hashCode") && f.args.length == 0;
                final overrideStr = overridesAny ? "override " : "";
                lines.push('    ${overrideStr}fun ${KotlinNameEscape.escape(f.field.name)}($args)$ret');
            }
            lines.push("}");
            return lines.join("\n");
        }

        if (isExceptionSubclass(cls)) {
            final payload = payloadEnumOf(funcFields);
            if (payload == null) {
                if (isMessageOnlyException(cls))
                    return messageOnlyExceptionDecl(cls);
                Context.error("exception subclass without a payload enum constructor has no Kotlin lowering", cls.pos);
                return null;
            }
            return sealedExceptionDecl(cls, payload, funcFields);
        }

        var hasTestMethods = false;
        for (f in funcFields) {
            if (f.field.meta.has(":test")) {
                hasTestMethods = true;
                break;
            }
        }

        if (hasTestMethods) {
            // Test classes carry their test functions and the conventional
            // flush entry (feature spec 27); shared logic belongs in an
            // ordinary class, whose member lowering every target already
            // renders.
            for (v in varFields) {
                Context.error("test class " + cls.name + " carries a non-test member " + v.field.name + "; shared logic belongs in an ordinary class",
                    v.field.pos);
            }
            final lines:Array<String> = [];
            lines.push("class " + cls.name + " {");
            var sep = false;
            final sortedFuncs = funcFields.copy();
            sortedFuncs.sort((a, b) -> Reflect.compare(Context.getPosInfos(a.field.pos).min, Context.getPosInfos(b.field.pos).min));
            for (f in sortedFuncs) {
                if (TestClassFlush.isEntry(f)) {
                    // The flush entry renders as an instance method beside
                    // the test functions: the generated runner holds one
                    // instance per class and calls the entry on it once
                    // the class's tests returned.
                    TestClassFlush.validate(f, cls.name);
                    if (sep)
                        lines.push("");
                    sep = true;
                    for (l in flushEntryDecl(cls, f))
                        lines.push(l);
                    continue;
                }
                if (!f.field.meta.has(":test")) {
                    Context.error("test class " + cls.name + " carries a non-test member " + f.field.name + "; shared logic belongs in an ordinary class",
                        f.field.pos);
                }
                if (sep)
                    lines.push("");
                sep = true;
                for (l in testFuncDecl(cls, f))
                    lines.push(l);
            }
            lines.push("}");
            return lines.join("\n");
        }

        final extractedFuncs = [for (f in funcFields) if (StaticFunctionMarkers.isMarked(f.field)) f];
        final ordinaryFuncs = [for (f in funcFields) if (!StaticFunctionMarkers.isMarked(f.field)) f];
        // A marked static field leaves its holder's namespace entirely: the
        // declaration emits at file top level, so neither the object nor the
        // companion below ever sees it. Extracting and emitting are one
        // decision, so the top-level constant and the namespace member cannot
        // both exist (features/10 field form).
        final extractedVars = [for (v in varFields) if (v.isStatic && StaticFunctionMarkers.isTopLevelField(v.field)) v];
        final remainingVars = [for (v in varFields) if (!(v.isStatic && StaticFunctionMarkers.isTopLevelField(v.field))) v];
        final extractedParts:Array<String> = [];
        for (f in extractedFuncs) {
            extractedParts.push(extractedFuncDecl(cls, f).join("\n"));
        }
        for (v in extractedVars) {
            extractedParts.push(topLevelFieldDecl(cls, v).join("\n"));
        }
        if (remainingVars.length == 0 && ordinaryFuncs.length == 0) {
            return extractedParts.join("\n\n");
        }

        validateAbiCollisions(cls, ordinaryFuncs);

        final isObject = isAllStatic(remainingVars, ordinaryFuncs);
        final lines:Array<String> = [];

        if (isObject) {
            lines.push("object " + cls.name + " {");
            for (v in remainingVars) {
                for (l in objectVarDecl(v, cls))
                    lines.push(l);
            }
            var sep = remainingVars.length > 0 && ordinaryFuncs.length > 0;
            for (f in ordinaryFuncs) {
                if (sep)
                    lines.push("");
                sep = true;
                for (l in funcDecl(cls, f, true))
                    lines.push(l);
            }
            lines.push("}");
            return withExtracted(extractedParts, lines.join("\n"));
        }

        // Instance class
        final constructorFunc = findConstructor(funcFields);
        final constructorArgNames:Map<String, Bool> = [];
        if (constructorFunc != null) {
            for (a in constructorFunc.args) {
                constructorArgNames.set(a.name, true);
            }
        }

        final ctorHeader = constructorFunc != null ? buildPrimaryConstructor(cls, constructorFunc, remainingVars) : "";
        // The implements clause names every interface; a cross-package
        // interface needs its import recorded here, exactly like a
        // field-type reference does. Same-package interfaces emit no import.
        final ifaces = [
            for (i in cls.interfaces) {
                final iface = i.t.get();
                imports.requireType(iface.module, iface.name);
                iface.name;
            }
        ];
        final tableKind = sortedTableKind(cls);
        if (tableKind == "map") {
            ifaces.push("Map<K, V>");
        } else if (tableKind == "set") {
            ifaces.push("Set<K>");
        }
        final ifaceStr = ifaces.length > 0 ? " : " + ifaces.join(", ") : "";
        final classParams = cls.params.length > 0 ? "<" + [for (p in cls.params) p.name].join(", ") + ">" : "";
        // @:dataClass opts into the Kotlin data class prefix (feature spec 27);
        // every constructor parameter must be a field for the synthesized
        // copy/equals/printed form to cover the whole state.
        final isDataClass = cls.meta.has(":dataClass");
        if (isDataClass) {
            if (constructorFunc == null || constructorFunc.args.length == 0) {
                Context.error("@:dataClass requires at least one constructor parameter", cls.pos);
            }
            for (a in constructorFunc.args) {
                var isField = false;
                for (v in varFields) {
                    if (v.field.name == a.name) {
                        isField = true;
                        break;
                    }
                }
                if (!isField) {
                    Context.error("@:dataClass requires every constructor parameter to be a class field", cls.pos);
                }
            }
        }
        // Constructor body renders into one init block (feature spec 27).
        // Parameter self-assignments are implicit in the primary
        // constructor and drop out; assignments to fields the constructor
        // does not receive as parameters initialize those fields here, so
        // their declarations carry no initializer. Kotlin requires the
        // stored-property declarations to precede the init block's
        // assignments, so the block follows the declarations.
        final ctorInit = constructorFunc != null
            && constructorFunc.expr != null ? expr.initBlockStatements(cls, constructorFunc) : {lines: [], assigned: [], superDelegation: null};

        // When a constructor contains a super(...) call, Kotlin requires
        // it as a delegation in the class header and forbids it as a
        // statement inside the init block.  Extract the delegation and
        // append it after the interface clause.
        var superDecl:String = "";
        if (ctorInit.superDelegation != null) {
            if (cls.superClass != null) {
                final parent = cls.superClass.t.get();
                imports.requireType(parent.module, parent.name);
                superDecl = " : " + parent.name + ctorInit.superDelegation;
            }
        }

        final ifaceAndSuper = ifaceStr + superDecl;
        lines.push((isDataClass ? "data " : "") + (cls.isPrivate ? "private " : "") + "class " + cls.name + classParams + ctorHeader + ifaceAndSuper + " {");

        // Stored properties without a constructor parameter; getter-only
        // properties keep no storage (feature spec 27).
        // An explicit setX/getX method in the same class collides with the
        // property's synthesized JVM accessor (same erased signature), so
        // such backing fields go out private and the explicit method owns
        // the public access path.
        final explicitAccessorNames:Array<String> = [
            for (f in funcFields)
                if (!f.isStatic && !StaticFunctionMarkers.isMarked(f.field)) f.field.name
        ];
        final bodyDirectAssigned:Map<String, Bool> = [];
        if (constructorFunc != null && constructorFunc.expr != null) {
            final stmts = switch (constructorFunc.expr.expr) {
                case TBlock(ss): ss;
                case _: [constructorFunc.expr];
            };
            for (s in stmts) {
                switch (s.expr) {
                    case TBinop(OpAssign, {expr: TField({expr: TConst(TThis)}, FInstance(_, _, cf))}, {expr: TLocal(v)})
                        if (cf.get().name == v.name):
                        bodyDirectAssigned.set(v.name, true);
                    case _:
                }
            }
        }
        for (v in remainingVars) {
            if (v.isStatic) {
                continue;
            }
            final ctorArg = constructorFunc != null ? Lambda.find(constructorFunc.args, a -> a.name == v.field.name) : null;
            final boundary = ctorArg != null
                && ((!bodyDirectAssigned.exists(v.field.name))
                    || (isNullType(ctorArg.type)
                        && !isNullType(v.field.type)
                        && DefaultArgExpander.defaultAt(cls, constructorFunc.field.name, ctorArg.index) == null));
            if ((constructorArgNames.exists(v.field.name) && !boundary) || isGetterOnlyProperty(v.field)) {
                continue;
            }
            if (ctorInit.assigned.indexOf(v.field.name) >= 0) {
                final decl = '    ${(v.field.isFinal ? "val" : "var")} ${KotlinNameEscape.escape(v.field.name)}: ${types.of(v.field.type)}';
                for (l in accessorRenameAnnotations(explicitAccessorNames, v.field.name).concat([decl]))
                    lines.push(l);
            } else {
                for (l in classVarDecl(v, explicitAccessorNames))
                    lines.push(l);
            }
        }

        for (l in ctorInitBlock(ctorInit.lines))
            lines.push(l);

        // Getter-only property facade (feature spec 27): var x(get, never)
        // with the standard read accessor renders a Kotlin property beside
        // the generated get_x function, so consumers use property syntax for
        // computed and stored values alike.
        for (field in cls.fields.get()) {
            if (!isGetterOnlyProperty(field)) {
                continue;
            }
            var hasInstanceGetter = false;
            for (f in funcFields) {
                if (!f.isStatic && f.field.name == "get_" + field.name) {
                    hasInstanceGetter = true;
                    break;
                }
            }
            if (hasInstanceGetter) {
                // @:allow members use Kotlin public visibility so allowed cross-module references compile.
                final vis = field.isPublic ? "" : (field.meta.has(":allow") ? "" : "private ");
                final overrideStr = hasGetterPropertyInInterface(cls, field.name) ? "override " : "";
                lines.push('    ${vis}${overrideStr}val ${KotlinNameEscape.escape(field.name)}: ${types.of(field.type)} get() = get_${KotlinNameEscape.escape(field.name)}()');
            }
        }

        final instanceFuncs = [for (f in ordinaryFuncs) if (!f.isStatic && f.field.name != "new") f];
        final staticFuncs = [for (f in ordinaryFuncs) if (f.isStatic) f];
        final staticVars = [for (v in remainingVars) if (v.isStatic && !isFunctionType(v.field.type)) v];
        final staticFunctionVars = [for (v in remainingVars) if (v.isStatic && isFunctionType(v.field.type)) v];

        var sep = remainingVars.length > 0 && instanceFuncs.length > 0;
        for (f in instanceFuncs) {
            if (sep)
                lines.push("");
            sep = true;
            for (l in funcDecl(cls, f, false))
                lines.push(l);
        }

        // The resident runtime is one source shared by every target, so it
        // keeps the shape the other targets see.
        if (!isDataClass && !RuntimeResidents.isResident(cls.module) && constructorFunc != null && constructorFunc.args.length > 0
            && recordShapeCtor(constructorFunc, varFields) && !declaresCopyMember(instanceFuncs, varFields)) {
            lines.push("");
            for (l in recordCopyDecl(cls, constructorFunc, classParams, varFields))
                lines.push(l);
        }

        if (staticVars.length > 0 || staticFuncs.length > 0 || staticFunctionVars.length > 0) {
            if (instanceFuncs.length > 0 || remainingVars.length > 0)
                lines.push("");
            lines.push("    companion object {");
            var csep = false;
            for (v in staticVars) {
                if (csep)
                    lines.push("");
                csep = true;
                for (l in objectVarDecl(v, cls))
                    lines.push("    " + l);
            }
            for (v in staticFunctionVars) {
                if (csep)
                    lines.push("");
                csep = true;
                for (l in staticFunctionVarDecl(cls, v))
                    lines.push("    " + l);
            }
            for (f in staticFuncs) {
                if (csep)
                    lines.push("");
                csep = true;
                for (l in funcDecl(cls, f, true))
                    lines.push("    " + l);
            }
            lines.push("    }");
        }

        if (isDataClass) {
            var needsManualHash = false;
            for (a in constructorFunc.args) {
                if (isSortedTable(a.type) || expr.isFloatType(a.type)) {
                    needsManualHash = true;
                    break;
                }
            }
            if (needsManualHash) {
                final sortedNames:Map<String, Bool> = [];
                // The field type decides whether a float hashes through the
                // null arm: a constructor argument of type Null<Float> can
                // still be normalized into a non-null field, and the emitted
                // field is what this.hashX reads. (FloatHashFieldNullability)
                final fieldTypes:Map<String, haxe.macro.Type.Type> = [];
                for (f in cls.fields.get())
                    fieldTypes.set(f.name, f.type);
                for (a in constructorFunc.args) if (isSortedTable(a.type)) sortedNames.set(a.name, true);
                final eqTerms:Array<String> = [];
                final hashTerms:Array<String> = [];
                for (a in constructorFunc.args) {
                    final name = KotlinNameEscape.escape(a.name);
                    if (sortedNames.exists(a.name)) {
                        // Comparison by content, independent of the printed
                        // form: runtime.SortedTable's
                        // contentEquals compares size + element at every index,
                        // and the hash agrees with it (equal content implies
                        // equal size, so size().hashCode() is consistent even
                        // though it collides across equal-sized tables).
                        eqTerms.push('this.' + name + '.contentEquals(other.' + name + ')');
                        hashTerms.push('this.' + name + '.size.hashCode()');
                    } else if (expr.isFloatType(a.type)) {
                        eqTerms.push('this.' + name + ' == other.' + name);
                        final fieldType = fieldTypes.exists(a.name) ? fieldTypes.get(a.name) : a.type;
                        hashTerms.push(floatHashBits('this.' + name, isNullableType(fieldType)));
                    } else {
                        eqTerms.push('this.' + name + ' == other.' + name);
                        hashTerms.push('this.' + name + '.hashCode()');
                    }
                }
                lines.push("");
                lines.push("    override fun equals(other: Any?): Boolean {");
                lines.push("        if (this === other) return true");
                lines.push("        if (other !is " + cls.name + ") return false");
                lines.push("        return " + eqTerms.join(" && "));
                lines.push("    }");
                lines.push("");
                lines.push("    override fun hashCode(): Int {");
                lines.push("        var h = 1");
                for (term in hashTerms) lines.push("        h = 31 * h + " + term);
                lines.push("        return h");
                lines.push("    }");
            }
        }

        if (tableKind == "map") {
            lines.push("");
            for (l in sortedMapInterfaceMembers())
                lines.push(l);
        } else if (tableKind == "set") {
            lines.push("");
            for (l in sortedSetInterfaceMembers())
                lines.push(l);
        }

        lines.push("}");
        final result = withExtracted(extractedParts, lines.join("\n"));
        return cls.meta.has(":dataClass") ? result + "\n\n" + dataClassComparator(cls) : result;
    }

    /** Canonical Haxe float hash bits (P-13 / Astra ruling), then Kotlin's
        Int fold via Long.hashCode(). Both signed zeroes hash to zero bits,
        every NaN to the width's quiet-NaN token, and any other value to its
        IEEE bits. Kotlin's toBits() already maps every NaN payload to the
        canonical token, so only the signed zero needs the explicit
        comparison. (P-13 float canonical)

        A nullable float (Null<Float>) first checks null and hashes it to 0,
        matching Haxe's hashCode(null) = 0 so the null hash is stable across
        targets; a non-null value still follows the P-13 canonical bits above.
        The result stays a single expression so the surrounding hash fold is
        unaffected. */
    function floatHashBits(access:String, nullable:Bool = false):String {
        final zero = FloatPrecision.isF32() ? "0.0f" : "0.0";
        final zeroBits = FloatPrecision.isF32() ? "0" : "0L";
        final canonical = "(if (" + (nullable ? "__fv" : access) + " == " + zero + ") " + zeroBits
            + " else " + (nullable ? "__fv" : access) + ".toBits()).hashCode()";
        if (!nullable)
            return canonical;
        // A Null<Float> field is Double? on Kotlin: a stable smart cast is not
        // available for a mutable property, so the non-null path is bound
        // through let and a null receiver hashes to 0 (Haxe hashCode(null)).
        return "(" + access + "?.let { __fv -> " + canonical + " } ?: 0)";
    }

    /** True when the Haxe type is Null<T> (Kotlin T?). */
    static function isNullableType(t:haxe.macro.Type):Bool {
        return switch (t) {
            case TAbstract(td, _): td.get().name == "Null";
            case _: false;
        };
    }

    function dataClassComparator(cls:ClassType):String {
        final declaration = SourceComparisonAnalysis.declarationReference(cls);
        final arguments = [for (parameter in cls.params) parameter.t];
        final summary = switch (SourceComparisonAnalysis.admit(declaration, arguments, SortedKey)) {
            case SourceAdmissionAdmitted(ready): ready;
            case SourceAdmissionRejected(_, _, _) | SourceAdmissionIncomplete(_, _, _):
                // A data class need not be used as a sorted key. Its ordinary
                // data-class lowering remains valid without a comparator; a
                // sorted key use is diagnosed at the key selection boundary.
                return "";
        };
        final source = SourceComparisonAnalysis.analyzeRecordSchema(declaration);
        final plan = switch (SourceComparisonAnalysis.comparisonPlan(source, SortedKey)) {
            case ComparisonPlanReady(ready): ready;
            case ComparisonPlanFailed(_, _, _):
                // A stored payload-enum field (or another unsupported sorted
                // shape) makes the record unsortable. Its ordinary data-class
                // lowering stays valid without a comparator; a sorted key use
                // is diagnosed at the key selection boundary.
                return "";
            case ComparisonPlanUnresolved(path, reason):
                Context.error("Kotlin sorted comparator incomplete at " + path + ": " + reason, cls.pos);
                null;
        };
        final typeParameters = cls.params.length == 0 ? "" : "<" + [for (parameter in cls.params) parameter.name].join(", ") + "> ";
        final typeArguments = cls.params.length == 0 ? "" : "<" + [for (parameter in cls.params) parameter.name].join(", ") + ">";
        final comparisonArguments = [
            for (slot in summary.requiredSlots)
                ', compareParam$slot: (${cls.params[slot].name}, ${cls.params[slot].name}) -> Int'
        ].join("");
        final selected = new KotlinComparisonPlan(imports);
        final lines = [
            'fun $typeParameters' + 'compare${cls.name}(a: ${cls.name}$typeArguments, b: ${cls.name}$typeArguments$comparisonArguments): Int {',
            '    var cmp = 0'
        ];
        for (entry in plan.fields) {
            final field = KotlinNameEscape.escape(entry.field.name);
            final compared = selected.render(entry.operation, 'a.$field', 'b.$field', plan);
            lines.push('    cmp = $compared');
            lines.push('    if (cmp != 0) return cmp');
        }
        lines.push('    return 0');
        lines.push('}');
        return lines.join("\n");
    }

    /** Emits a marked abstract as a Kotlin data class. */
    public function valueTypeDecl(cls:ClassType, info:ValueTypeInfo, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):String {
        final abs = info.abstractType;
        final ctor = ValueTypeSupport.constructorField(abs);
        final first = ctor == null ? null : ValueTypeSupport.firstArgument(ctor);
        if (ctor != null && first == null) {
            Context.error("value type constructor must take its representation", cls.pos);
        }
        // An abstract may declare no constructor and build its values through
        // a static factory instead; the wrapper still stores one
        // representation field, and representationFieldName names it.
        final fieldName = first != null ? first.name : ValueTypeSupport.representationFieldName(abs);
        final representation = types.of(info.representation);
        // features/02-abstract-types.md:197 rules the Kotlin representation:
        // "@JvmInline value class Name(val field: Rep)" with the declared
        // members, so the wrapper stays unboxed at the primitive boundary.
        // kotlin.jvm.JvmInline is an optional expectation available on every
        // platform, but only the JVM target adds kotlin.jvm.* to the default
        // imports; a common source set resolves the annotation only through
        // this explicit import. Dropping the annotation is not an option: a
        // value class without it is rejected outside JVM source sets.
        imports.require("kotlin.jvm.JvmInline");
        final lines:Array<String> = [
            "@JvmInline\nvalue class " + info.name + "(val " + fieldName + ": " + representation + ") {"
        ];

        if (ctor != null && ValueTypeSupport.constructorThrows(abs)) {
            lines.push("    init {");
            for (line in expr.valueTypeConstructorBody(cls, findFunc(funcFields, "_new")))
                lines.push(line);
            lines.push("    }");
        }

        final companionFuncs:Array<ClassFuncData> = [];
        for (f in funcFields) {
            if (f.field.name == "_new" || (ValueTypeSupport.isInlineHelper(f.field) && ValueTypeSupport.operatorOf(abs, f.field) == null))
                continue;
            final op = ValueTypeSupport.operatorOf(abs, f.field);
            final isOperator = op != null;
            final receiver = ValueTypeSupport.hasReceiver(f.field);
            // A static factory of the wrapper belongs on the companion: it
            // takes no representation receiver, and a Kotlin value class
            // reaches it there. An abstract's instance members are statics
            // of its implementation class and carry the hidden this receiver;
            // operator statics stay instance members because Kotlin
            // dispatches them on the receiver.
            if (f.isStatic && !isOperator && !receiver) {
                companionFuncs.push(f);
                continue;
            }
            final start = isOperator ? (switch (op) {
                case Binary(_): 1;
                case Unary(_): f.args.length;
            }) : (receiver ? 1 : 0);
            final args:Array<String> = [];
            for (i in start...f.args.length) {
                final a = f.args[i];
                final name = isOperator && i == 1 ? "other" : a.name;
                final type = isOperator ? info.name : types.of(a.type);
                args.push(name + (a.opt ? "?" : "") + ": " + type);
            }
            final ret = types.of(f.ret);
            // @:allow members use Kotlin public visibility so allowed cross-module references compile.
            final vis = isOperator || f.field.isPublic ? "" : (f.field.meta.has(":allow") ? "" : "private ");
            final name = isOperator ? kotlinOperatorName(op) : f.field.name;
            final overrideKw = f.field.name == "toString" ? "override " : "";
            lines.push("");
            lines.push("    " + vis + overrideKw + (isOperator ? "operator " : "") + "fun " + name + "(" + args.join(", ") + "): " + ret + " {");
            for (line in expr.valueTypeFunctionBody(cls, f, fieldName))
                lines.push("    " + line);
            lines.push("    }");
        }

        final staticVars = [for (v in varFields) if (v.isStatic) v];
        if (staticVars.length > 0 || companionFuncs.length > 0) {
            lines.push("");
            lines.push("    companion object {");
            for (i in 0...staticVars.length) {
                final v = staticVars[i];
                final initializer = v.field.expr();
                if (initializer == null)
                    Context.error("value type static field must have an initializer", v.field.pos);
                // A bare representation literal reaches the renderer as a cast
                // into the wrapper, so unwrap before rendering the literal and
                // wrap it exactly once here.
                final initText = ValueTypeSupport.isBareRepresentationLiteral(initializer, info.representation)
                    ? info.name + "(" + expr.rawExpression(ValueTypeSupport.unwrapDecorations(initializer)) + ")"
                    : expr.rawExpression(initializer);
                final val = initText;
                lines.push("        " + (v.field.isPublic ? "" : "private ") + "val " + v.field.name + ": " + info.name + " = " + val);
            }
            for (f in companionFuncs) {
                lines.push("");
                for (l in funcDecl(cls, f, true))
                    lines.push("    " + l);
            }
            lines.push("    }");
        }
        lines.push("}");
        return lines.join("\n");
    }

    function findFunc(funcFields:Array<ClassFuncData>, name:String):ClassFuncData {
        return PolicyQueries.findFunc(funcFields, name, "value type constructor is missing");
    }

    function kotlinOperatorName(op:ValueTypeOperator):String {
        return switch (op) {
            case Binary(binary): switch (binary) {
                    case OpAdd: "plus";
                    case OpSub: "minus";
                    case OpMult: "times";
                    case OpDiv: "div";
                    case OpMod: "rem";
                    case OpEq: "equals";
                    case OpNotEq: "equals";
                    case OpLt: "compareTo";
                    case OpLte: "compareTo";
                    case OpGt: "compareTo";
                    case OpGte: "compareTo";
                    case _: "plus";
                };
            case Unary(unary): switch (unary) {
                    case OpNeg: "unaryMinus";
                    case _: "unaryPlus";
                };
        };
    }

    function withExtracted(extractedParts:Array<String>, classPart:String):String {
        return extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
    }

    /** A haxe.Exception subclass folds, with its payload enum, into a sealed hierarchy. */
    public static function isExceptionSubclass(cls:ClassType):Bool {
        if (cls.superClass == null) {
            return false;
        }
        final parent = cls.superClass.t.get();
        return parent.pack.join(".") == "haxe" && parent.name == "Exception";
    }

    /**
        Signature identifying an anonymous structure: its field names and
        types, sorted. Nominal lowering matches object literals against
        typedefs through this signature.
    **/
    public static function structureSignature(anon:Ref<AnonType>):String {
        return PolicyQueries.structureSignature(anon);
    }

    function messageOnlyExceptionDecl(cls:ClassType):String {
        return 'class ${cls.name}(override val message: String) : RuntimeException(message)';
    }

    public static function isMessageOnlyException(cls:ClassType):Bool {
        if (!isExceptionSubclass(cls) || cls.constructor == null) return false;
        return switch (Context.follow(cls.constructor.get().type)) {
            case TFun(args, _) if (args.length == 1):
                switch (Context.follow(args[0].t)) {
                    case TInst(c, _): c.get().pack.length == 0 && c.get().name == "String";
                    case _: false;
                }
            case _: false;
        };
    }

    function payloadEnumOf(funcFields:Array<ClassFuncData>):Null<EnumType> {
        final ctor = findConstructor(funcFields);
        if (ctor == null) {
            return null;
        }
        for (a in ctor.args) {
            switch (a.type) {
                case TEnum(e, _):
                    return e.get();
                case _:
            }
        }
        return null;
    }

    /**
        The message function is the class's static function taking the
        payload enum and returning String; its switch supplies each
        variant's super-call argument.
    **/
    function findMessageFunc(cls:ClassType, funcFields:Array<ClassFuncData>, payload:EnumType):Null<ClassFuncData> {
        var found:Null<ClassFuncData> = null;
        for (f in funcFields) {
            if (!f.isStatic || f.args.length != 1) {
                continue;
            }
            switch (f.args[0].type) {
                case TEnum(e, _):
                    if (e.get().module == payload.module) {
                        if (found != null) {
                            Context.error("exception class carries more than one message function", cls.pos);
                            return null;
                        }
                        found = f;
                    }
                case _:
            }
        }
        return found;
    }

    function sealedExceptionDecl(cls:ClassType, payload:EnumType, funcFields:Array<ClassFuncData>):String {
        final options = [for (_ => ef in payload.constructs) ef];
        options.sort((a, b) -> Reflect.compare(a.index, b.index));

        final messageFunc = findMessageFunc(cls, funcFields, payload);
        if (messageFunc == null || messageFunc.expr == null) {
            Context.error("exception class carries no message function for its payload enum", cls.pos);
            return null;
        }
        final messages = new Map<String, String>();
        collectMessageCases(messageFunc.expr, options, messages);

        // The override re-exposes Throwable's nullable message at the
        // non-null String the fold always constructs, so handlers read
        // `error.message` without a null assertion (features/06).
        final lines = [
            'sealed class ${cls.name}(override val message: String) : RuntimeException(message) {'
        ];
        for (o in options) {
            final message = messages.get(o.name);
            if (message == null) {
                Context.error("message function misses a case for " + o.name, cls.pos);
                return null;
            }
            final args = enumFieldParams(o);
            if (args.length == 0) {
                lines.push('    data object ${o.name} : ${cls.name}(${message})');
            } else {
                final params = [
                    for (arg in args)
                        '${arg.name == "message" ? "override " : ""}val ${KotlinNameEscape.escape(arg.name)}: ${types.of(arg.type)}'
                ].join(", ");
                lines.push('    data class ${o.name}($params) :');
                lines.push('        ${cls.name}(${message})');
            }
        }
        lines.push("}");
        return lines.join("\n");
    }

    /** Constructor argument names and types, read off the enum field's function type. */
    function enumFieldParams(ef:haxe.macro.Type.EnumField):Array<{name:String, type:Type}> {
        return switch (ef.type) {
            case TFun(args, _): [for (a in args) {name: a.name, type: a.t}];
            case _: [];
        };
    }

    /**
        Walks the message function's switch and records, per constructor,
        the rendered super-call argument. Plain string constants stay
        quoted; expressions render through the expression compiler with
        the case's pattern variables in scope.
    **/
    function collectMessageCases(e:TypedExpr, options:Array<haxe.macro.Type.EnumField>, out:Map<String, String>):Void {
        switch (e.expr) {
            case TReturn(r) if (r != null):
                collectMessageCases(r, options, out);
            case TBlock(stmts):
                for (s in stmts)
                    collectMessageCases(s, options, out);
                collectCollapsedCase(stmts, options, out);
            case TMeta(_, inner):
                collectMessageCases(inner, options, out);
            case TSwitch(_, cases, _):
                for (c in cases) {
                    if (c.values.length == 0) {
                        continue;
                    }
                    for (value in c.values) {
                        final name = caseConstructorName(value, options);
                        if (name != null) {
                            bindPatternLocals(c.expr);
                            final body = unwrapReturn(c.expr);
                            final message = switch (body.expr) {
                                case TConst(TString(s)): '"' + s + '"';
                                case _: expr.rawExpression(body);
                            };
                            out.set(name, message);
                        }
                    }
                }
            case _:
        }
    }

    /**
        Renames a case body's pattern captures to the payload argument
        names of their constructors, following plain local aliases. The
        typer hands captures over as generated temporaries; the emitted
        variant exposes the payload as its constructor property, whose
        name is the declaration's argument name.
    **/
    /**
        A single-case switch never survives typing: it arrives as a block
        holding the pattern capture and the case body, so the TSwitch walk
        in collectMessageCases cannot see it. Recover the constructor from
        the capture's payload extraction and the message from the trailing
        return.
    **/
    function collectCollapsedCase(stmts:Array<TypedExpr>, options:Array<haxe.macro.Type.EnumField>, out:Map<String, String>):Void {
        if (options.length == 1 && enumFieldParams(options[0]).length == 0) {
            // A single-variant enum with no payload reduces to the body
            // with no pattern capture (there is nothing to bind), so no
            // TEnumParameter marks the constructor. A payload-carrying
            // variant still arrives as the two-statement capture form and
            // takes the shared path below. Attribute the rendered body
            // to the one option.
            final name = options[0].name;
            final body = unwrapReturn(stmts[stmts.length - 1]);
            bindPatternLocals(stmts[stmts.length - 1]);
            switch (stripDecorations(body).expr) {
                case TConst(TString(s)):
                    out.set(name, '"' + s + '"');
                case _:
                    out.set(name, expr.rawExpression(body));
            }
            return;
        }
        if (stmts.length != 2) {
            return;
        }
        switch (stmts[0].expr) {
            case TVar(_, init) if (init != null):
                switch (stripDecorations(init).expr) {
                    case TEnumParameter(_, ef, _):
                        final name = ef.name;
                        for (o in options) {
                            if (o.name != name) {
                                continue;
                            }
                            bindPatternLocals(stmts[0]);
                            bindPatternLocals(stmts[1]);
                            final body = unwrapReturn(stmts[1]);
                            switch (body.expr) {
                                case TConst(TString(s)):
                                    out.set(name, '"' + s + '"');
                                case _:
                                    out.set(name, expr.rawExpression(body));
                            }
                        }
                    case _:
                }
            case _:
        }
    }

    function bindPatternLocals(e:TypedExpr):Void {
        switch (e.expr) {
            case TBlock(stmts):
                for (s in stmts)
                    bindPatternLocals(s);
            case TVar(v, init) if (init != null):
                switch (stripDecorations(init).expr) {
                    case TEnumParameter(_, ef, index):
                        expr.bindLocalName(v, expr.payloadName(ef, index));
                    case TLocal(source):
                        final bound = expr.boundNameOf(source);
                        if (bound != null) {
                            expr.bindLocalName(v, bound);
                        }
                    case _:
                }
            case _:
        }
    }

    function stripDecorations(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): stripDecorations(inner);
            case _: e;
        }
    }

    function caseConstructorName(value:TypedExpr, options:Array<haxe.macro.Type.EnumField>):Null<String> {
        switch (value.expr) {
            // Enum switches lower to a switch on the constructor index;
            // the payload enum's own constructs carry the index mapping.
            case TConst(TInt(index)):
                for (o in options) {
                    if (o.index == index) {
                        return o.name;
                    }
                }
                return null;
            case TField(_, FEnum(_, ef)):
                return ef.name;
            case TEnumParameter(_, ef, _):
                return ef.name;
            case _:
                return null;
        }
    }

    function unwrapReturn(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TReturn(r) if (r != null): unwrapReturn(r);
            case TBlock(stmts) if (stmts.length > 0):
                // Leading pattern-variable bindings drop out: inside the
                // emitted variant the payload name is the constructor
                // property, so the rendered body refers to it directly.
                unwrapReturn(stmts[stmts.length - 1]);
            case _: e;
        }
    }

    function isAllStatic(varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Bool {
        for (v in varFields) {
            if (!v.isStatic)
                return false;
        }
        for (f in funcFields) {
            if (f.field.name == "new")
                return false;
            if (!f.isStatic)
                return false;
        }
        return true;
    }

    function findConstructor(funcFields:Array<ClassFuncData>):Null<ClassFuncData> {
        return PolicyQueries.findConstructor(funcFields);
    }

    /**
        The names of a function's own type parameters, in first-use order
        over the signature. A generic method references its parameters as
        type-parameter classes; the enclosing class owns its parameters
        in the class header.
    **/
    function collectMethodTypeParams(cls:ClassType, f:ClassFuncData):Array<String> {
        final classParamNames = [for (p in cls.params) p.name];
        final found:Array<String> = [];
        collectTypeParamsInto(f.ret, classParamNames, found);
        for (a in f.args) {
            collectTypeParamsInto(a.type, classParamNames, found);
        }
        return found;
    }

    function collectTypeParamsInto(t:Null<Type>, skip:Array<String>, found:Array<String>):Void {
        return PolicyQueries.collectTypeParamsInto(t, skip, found);
    }

    /**
        The Kotlin type a parameter renders with: a registered default keeps
        the nullable form when it can be null, and an explicit override pins
        the stored field's type across a nullable boundary parameter.
    **/
    function parameterKotlinType(cls:ClassType, fieldName:String, a:ClassFuncArg, ?typeOverride:Null<Type>):Type {
        final registered = DefaultArgExpander.defaultAt(cls, fieldName, a.index);
        var parameterType = typeOverride != null ? typeOverride : (registered != null ? DefaultArgExpander.defaultParameterType(registered, a.type) : a.type);
        if (registered != null && !isNullType(parameterType)) {
            switch (registered) {
                case VNull:
                    parameterType = types.makeNullable(parameterType);
                case VCoalescing(value) if (DefaultArgExpander.coalescingCanBeNull(value)):
                    parameterType = types.makeNullable(parameterType);
                case _:
            }
        }
        return parameterType;
    }

    function parameterText(cls:ClassType, fieldName:String, a:ClassFuncArg, emitDefault:Bool = true, ?typeOverride:Null<Type>):String {
        final registered = DefaultArgExpander.defaultAt(cls, fieldName, a.index);
        final defaultText = registered != null && emitDefault ? " = " + expr.defaultArgText(registered, a.type) : "";
        final rawName = a.tvar != null ? expr.localName(a.tvar) : KotlinNameEscape.escape(a.name);
        final renderedName = sortedTableFieldName(cls, rawName);
        return renderedName + ": " + types.of(parameterKotlinType(cls, fieldName, a, typeOverride)) + defaultText;
    }

    /**
        The emitted type list of a called field, with the same nullability
        decision `parameterText` applies: a registered default keeps the
        Kotlin nullable type when it can be null and drops the wrapper
        otherwise. A call site reads this list to decide whether an omitted
        slot accepts the null literal.
    **/
    public static function emittedParameterTypes(cls:ClassType, fieldName:String):Array<Type> {
        final field = fieldName == "new" ? (cls.constructor == null ? null : cls.constructor.get()) : lookupDeclaredField(cls, fieldName);
        if (field == null)
            return [];
        return switch (Context.follow(field.type)) {
            case TFun(values, _):
                [for (i in 0...values.length) emittedParameterType(cls, fieldName, i, values[i].t)];
            case _: [];
        };
    }

    static function emittedParameterType(cls:ClassType, fieldName:String, index:Int, t:Type):Type {
        final registered = DefaultArgExpander.defaultAt(cls, fieldName, index);
        if (registered == null)
            return t;
        return DefaultArgExpander.defaultParameterType(registered, t);
    }

    static function lookupDeclaredField(cls:ClassType, name:String):Null<ClassField> {
        for (f in cls.fields.get())
            if (f.name == name)
                return f;
        for (f in cls.statics.get())
            if (f.name == name)
                return f;
        if (cls.superClass != null)
            return lookupDeclaredField(cls.superClass.t.get(), name);
        return null;
    }

    function buildPrimaryConstructor(cls:ClassType, ctor:ClassFuncData, varFields:Array<ClassVarData>):String {
        if (ctor.args.length == 0)
            return "";
        final params:Array<String> = [];
        final bodyDirectAssigned:Map<String, Bool> = [];
        if (ctor.expr != null) {
            final stmts = switch (ctor.expr.expr) {
                case TBlock(ss): ss;
                case _: [ctor.expr];
            };
            for (s in stmts) {
                switch (s.expr) {
                    case TBinop(OpAssign, {expr: TField({expr: TConst(TThis)}, FInstance(_, _, cf))}, {expr: TLocal(v)})
                        if (cf.get().name == v.name):
                        bodyDirectAssigned.set(v.name, true);
                    case _:
                }
            }
        }
        for (a in ctor.args) {
            var isField = false;
            var isFinal = true;
            var isPublic = false;
            var fieldType:Null<Type> = null;
            for (v in varFields) {
                if (v.field.name == a.name) {
                    isField = true;
                    isFinal = v.field.isFinal;
                    isPublic = v.field.isPublic;
                    fieldType = v.field.type;
                    break;
                }
            }
            final directAssign = bodyDirectAssigned.exists(a.name);
            final boundary = isField
                && ((!directAssign)
                    || (fieldType != null
                        && !isNullType(fieldType)
                        && isNullType(a.type)
                        && DefaultArgExpander.defaultAt(cls, ctor.field.name, a.index) == null));
            // A required Null<T> constructor parameter cannot be a Kotlin
            // property parameter when the stored field is non-null. Keep the
            // nullable boundary parameter separate from the initialized field.
            // A Kotlin property parameter generates get<Name>/set<Name>; a Haxe
            // class may legitimately also declare a method with that name (the
            // sample has `var value` next to `function setValue`), and the two
            // share the JVM signature (setValue(I)V). A public field suppresses
            // the accessors with @JvmField, so the property stays usable as
            // `obj.value` and the explicit method keeps its name. Kotlin rejects
            // @JvmField on a private property, and a private property has no
            // accessor to collide with, so the private field omits it.
            // (JvmAccessorClash)
            final accessorClash = isField && !boundary && declaresAccessorNamed(cls, a.name);
            final privateField = isField && !boundary && !isPublic;
            // A private property generates no JVM accessor that can collide with an
            // explicit method of the same name, so it needs no @JvmField either;
            // only a public property does. (JvmAccessorClash)
            final prefix = isField && !boundary
                ? (accessorClash && !privateField ? "@JvmField " : "")
                    + (privateField ? "private " : "")
                    + (isFinal ? "val " : "var ")
                : "";
            final typeOverride = isField && !boundary && fieldType != null && isNullType(a.type) && !isNullType(fieldType) ? fieldType : null;
            params.push(prefix + parameterText(cls, ctor.field.name, a, true, typeOverride));
        }
        return "(" + params.join(", ") + ")";
    }

    /**
        Whether every primary-constructor parameter names a stored instance
        field: the shape whose copy reconstructs the whole state, which is
        what the Kotlin data class supplies.
    **/
    static function recordShapeCtor(ctor:ClassFuncData, varFields:Array<ClassVarData>):Bool {
        for (a in ctor.args) {
            var found = false;
            for (v in varFields) {
                if (!v.isStatic && v.field.name == a.name) {
                    found = true;
                    break;
                }
            }
            if (!found)
                return false;
        }
        return true;
    }

    static function declaresCopyMember(instanceFuncs:Array<ClassFuncData>, varFields:Array<ClassVarData>):Bool {
        for (f in instanceFuncs)
            if (f.field.name == "copy")
                return true;
        for (v in varFields)
            if (!v.isStatic && v.field.name == "copy")
                return true;
        return false;
    }

    /**
        The rewritten copy of a generated record: one defaulted parameter
        per primary-constructor parameter, each defaulting to the receiver's
        own field, and a reconstruction through the same constructor. The
        Kotlin data class supplies this for data-class records; an ordinary
        record needs it emitted so a consumer can derive a changed value
        without restating every field.
    **/
    function recordCopyDecl(cls:ClassType, ctor:ClassFuncData, classParams:String, varFields:Array<ClassVarData>):Array<String> {
        final params:Array<String> = [];
        final args:Array<String> = [];
        for (a in ctor.args) {
            var fieldType:Null<Type> = null;
            for (v in varFields) {
                if (!v.isStatic && v.field.name == a.name) {
                    fieldType = v.field.type;
                    break;
                }
            }
            final boundary = fieldType != null && !isNullType(fieldType) && isNullType(a.type)
                && DefaultArgExpander.defaultAt(cls, ctor.field.name, a.index) == null;
            final typeOverride = fieldType != null && !boundary && isNullType(a.type) && !isNullType(fieldType) ? fieldType : null;
            final name = a.tvar != null ? expr.localName(a.tvar) : KotlinNameEscape.escape(a.name);
            params.push(name + ": " + types.of(parameterKotlinType(cls, ctor.field.name, a, typeOverride)) + " = this." + name);
            args.push(name);
        }
        return ["    fun copy(" + params.join(", ") + "): " + cls.name + classParams + " = " + cls.name + "(" + args.join(", ") + ")"];
    }

    /**
        Whether the class (or an ancestor) declares a method whose JVM name
        collides with the accessor a Kotlin property parameter would generate.
        Only then does the field need @JvmField. (JvmAccessorClash)
    **/
    static function declaresAccessorNamed(cls:ClassType, fieldName:String):Bool {
        if (fieldName.length == 0) return false;
        final cap = fieldName.charAt(0).toUpperCase() + fieldName.substr(1);
        final wanted = ["get" + cap, "set" + cap, "is" + cap];
        var c:Null<ClassType> = cls;
        while (c != null) {
            for (f in c.fields.get()) {
                if (wanted.indexOf(f.name) >= 0) return true;
            }
            c = c.superClass == null ? null : c.superClass.t.get();
        }
        return false;
    }

    /**
        The surviving init-block lines wrapped as one init block, the first
        class member (feature spec 27). A constructor with nothing left to
        render emits nothing.
    **/
    function ctorInitBlock(body:Array<String>):Array<String> {
        if (body.length == 0) {
            return [];
        }
        return ["    init {"].concat(body).concat(["    }"]);
    }

    function hasGetterPropertyInInterface(cls:ClassType, name:String):Bool {
        for (iface in cls.interfaces) {
            for (field in iface.t.get().fields.get())
                if (field.name == name && isGetterOnlyProperty(field))
                    return true;
        }
        return false;
    }

    /** A `var x(get, never)` field renders no storage on this target (feature spec 27). */
    function isGetterOnlyProperty(field:ClassField):Bool {
        return PolicyQueries.isGetterOnlyProperty(field);
    }

    /**
        The synthesized record print is dropped only while the Kotlin data
        class native print produces the same text. The native print follows
        the primary constructor's parameter order, and the synthesized print
        follows field declaration order (feature spec 37 rule 3); a class
        whose two orders differ keeps the member as an explicit override.
    **/
    static function isSynthesizedRecordToString(cls:ClassType, f:ClassFuncData):Bool {
        if (!(cls.meta.has(":dataClass") && f.field.name == "toString" && f.field.meta.has(":recordMember"))) {
            return false;
        }
        if (hasHashMapCtorParam(cls)) {
            return false;
        }
        return constructorOrderMatchesFieldOrder(cls);
    }

    /**
        Whether a constructor-parameter field is a std.HashMap. The native
        Kotlin data-class print renders such a field through HashMap.toString
        (hash-ordered content), which never matches the deterministic "{}" the
        shared member synthesis emits; keep the synthesized member in that case
        so Kotlin prints the same placeholder the other four targets print.
    **/
    static function hasHashMapCtorParam(cls:ClassType):Bool {
        final ctor = cls.constructor;
        if (ctor == null) {
            return false;
        }
        final args = switch (ctor.get().type) {
            case TFun(args, _): args;
            case _: return false;
        };
        final fields = new Map<String, ClassField>();
        for (field in cls.fields.get()) {
            fields.set(field.name, field);
        }
        for (arg in args) {
            final field = fields.get(arg.name);
            if (field == null) {
                continue;
            }
            switch (Context.follow(field.type)) {
                case TInst(c, params) if (c.get().module == "std.HashMap" && params.length == 2):
                    return true;
                case _:
            }
        }
        return false;
    }

    /**
        Compares the constructor parameter order with the declaration order
        of the fields holding the parameters, the same position comparison
        the stage 1 shape applies. A parameter without a field fails the
        dataClass validation in classDecl; the native print stays until
        that error fires.
    **/
    static function constructorOrderMatchesFieldOrder(cls:ClassType):Bool {
        final ctor = cls.constructor;
        if (ctor == null) {
            return true;
        }
        final args = switch (ctor.get().type) {
            case TFun(args, _): args;
            case _: return true;
        };
        final positions = new Map<String, Int>();
        for (field in cls.fields.get()) {
            positions.set(field.name, Context.getPosInfos(field.pos).min);
        }
        var last = -1;
        for (arg in args) {
            final position = positions.get(arg.name);
            if (position == null) {
                return true;
            }
            if (position < last) {
                return false;
            }
            last = position;
        }
        return true;
    }

    function objectVarDecl(v:ClassVarData, cls:ClassType):Array<String> {
        final field = v.field;
        if (v.isStatic && isFunctionType(field.type)) {
            return staticFunctionVarDecl(cls, v);
        }
        if (v.isStatic && DataTableHelper.isDataTableField(field)) {
            final elems = DataTableHelper.getDataTableElements(field.expr());
            if (elems != null) {
                final formatted = [for (x in elems) (x >= 0 && x <= 9) ?Std.string(x):"0x" + StringTools.hex(x).toLowerCase()];
                // JVM bytecode caps a single method at 64KB. A literal
                // intArrayOf(...)/listOf(...) (and any single builder
                // method) over ~9300 elements exceeds it, so an oversized
                // table must be split. Kotlin merges every object field
                // initializer into one <clinit>, so splitting into several
                // fields would not help; instead emit a builder that fills
                // one IntArray across several chunk methods, each safely
                // under the limit.
                final CHUNK = 8000;
                if (elems.length > CHUNK) {
                    final name = KotlinNameEscape.escape(field.name);
                    final typeText = "MutableList<Int>";
                    final lines:Array<String> = ['    val $name: $typeText = build$name()'];
                    lines.push('    private fun build$name(): $typeText {');
                    lines.push('        val a = IntArray(${elems.length})');
                    final nChunks = Std.int(Math.ceil(elems.length / CHUNK));
                    for (c in 0...nChunks)
                        lines.push('        fill${name}$c(a)');
                    lines.push('        return a.toMutableList()');
                    lines.push('    }');
                    for (c in 0...nChunks) {
                        lines.push('    private fun fill${name}$c(a: IntArray) {');
                        final start = c * CHUNK;
                        final end = Std.int(Math.min(start + CHUNK, elems.length));
                        for (i in start...end)
                            lines.push('        a[$i] = ${formatted[i]}');
                        lines.push('    }');
                    }
                    return lines;
                }
                final chunks:Array<String> = [];
                var i = 0;
                while (i < formatted.length) {
                    final end = Std.int(Math.min(i + 8, formatted.length));
                    chunks.push("        " + formatted.slice(i, end).join(", "));
                    i = end;
                }
                // A resident table crosses into ReadOnlyArray parameters
                // (List<T> here), so it renders as a list; business
                // tables stay primitive arrays because business code
                // indexes them directly and never passes them along.
                final wrapper = "mutableListOf";
                // JVM caps every method at 64KB of bytecode, and the
                // object initializer is one method: a table whose element
                // constants exceed the cap loads through part functions,
                // each a separate method under the cap. The initializer
                // then only joins the parts. (KotlinChunkedTableInit)
                final chunkElements = 8192;
                if (formatted.length > chunkElements) {
                    final partType = "List<Int>";
                    final lowered = field.name.charAt(0).toLowerCase() + field.name.substr(1);
                    final outLines:Array<String> = [];
                    final partCount = Math.ceil(formatted.length / chunkElements);
                    var p = 0;
                    while (p < partCount) {
                        final start = p * chunkElements;
                        final end = Std.int(Math.min(start + chunkElements, formatted.length));
                        final partLines:Array<String> = [];
                        var j = start;
                        while (j < end) {
                            final stop = Std.int(Math.min(j + 8, end));
                            partLines.push("        " + formatted.slice(j, stop).join(", "));
                            j = stop;
                        }
                        outLines.push('    private fun ${lowered}Part${p + 1}(): $partType = $wrapper(\n'
                            + partLines.join(",\n") + '\n    )');
                        outLines.push("");
                        p++;
                    }
                    final joined = [for (q in 0...partCount) '${lowered}Part${q + 1}()'].join(" + ");
                    outLines.push('    val ${field.name}: MutableList<Int> = ($joined).toMutableList()');
                    return outLines;
                }
                return ['    val ${field.name} = $wrapper(\n' + chunks.join(",\n") + '\n    )'];
            }
        }
        if (v.isStatic) {
            final init = StaticFieldHelper.validatedInitializer(field, cls);
            final nullInitialized = switch (init == null ? null : init.expr) {
                case TConst(TNull): !PolicyQueries.isNullableType(field.type) && isNullableReferenceType(field.type);
                default: false;
            };
            if (nullInitialized)
                KotlinExpr.registerNullInitializedField(cls.module + ":" + field.name);
            // A declaration-only static (no initializer; assigned before use)
            // renders as lateinit var (mutable, non-null) or a nullable val
            // fallback; Kotlin has no bare declaration form.
            if (init == null) {
                final vis0 = field.isPublic ? "" : (field.meta.has(":allow") ? "" : "private ");
                final type0 = types.of(field.type);
                // A mutable non-null reference uses lateinit var so the
                // function bodies read the field without safe-call noise;
                // everything else falls back to a nullable val.
                if (!field.isFinal && !StringTools.endsWith(type0, "?")) {
                    return ['    ${vis0}lateinit var ${KotlinNameEscape.escape(field.name)}: $type0'];
                }
                final nullableType0 = StringTools.endsWith(type0, "?") ? type0 : type0 + "?";
                return ['    ${vis0}val ${KotlinNameEscape.escape(field.name)}: $nullableType0 = null'];
            }
            final rawInit = StaticFieldHelper.isNonEmptyArrayLiteral(init)
                && StaticFieldHelper.isReadOnlyArrayType(field.type) ? expr.rawArrayExpression(init, "listOf") : expr.rawExpression(init);
            final kw = field.isFinal && StaticFieldHelper.isConstValue(field) ? "const val" : (field.isFinal ? "val" : "var");
            // For const val, Int initializers must be emitted as Float literals
            // (e.g. 16 -> 16.0) because (16).toDouble() is not a compile-time constant.
            final initStr = kw == "const val"
                && expr.isIntOrLongType(init.t)
                && expr.isFloatType(field.type) ? expr.constValFloatLiteral(rawInit) : rawInit;
            // @:allow members use Kotlin public visibility so allowed cross-module references compile.
            final vis = field.isPublic ? "" : (field.meta.has(":allow") ? "" : "private ");
            final typeText = nullInitialized ? types.of(field.type) + "?" : types.of(field.type);
            final decl = '    $vis$kw ${KotlinNameEscape.escape(field.name)}: $typeText = $initStr';
            final renames = kw == "const val" ? [] : accessorRenameAnnotations(staticMemberNames(cls), field.name);
            return renames.concat([decl]);
        }
        if (field.meta.has(":value")) {
            Context.error("instance field default has no lowering; assign it in the constructor", field.pos);
        }
        return ['    val ${KotlinNameEscape.escape(field.name)}: ${types.of(field.type)}'];
    }

    /**
        A `@:topLevel` static final field: the declaration emits at file top
        level, so a consumer imports the constant name itself
        (`import p.NAME`) and never reads it off the holder object, and
        the holder keeps no member for it. Kotlin spells the form
        `const val`, which requires a compile-time constant initializer, so
        every other initializer shape is rejected
        (features/10 field form).
    **/
    function topLevelFieldDecl(cls:ClassType, v:ClassVarData):Array<String> {
        final field = v.field;
        if (!StaticFieldHelper.isConstValue(field)) {
            Context.error(StaticFunctionMarkers.FIELD_MARKER_ERROR, field.pos);
            return [];
        }
        final init = StaticFieldHelper.validatedInitializer(field, cls);
        if (init == null) {
            Context.error(StaticFunctionMarkers.FIELD_MARKER_ERROR, field.pos);
            return [];
        }
        // Top-level declarations share the package namespace across files, so
        // two holders in one package naming the same constant would emit two
        // declarations Kotlin rejects. The owner is part of the key so a
        // repeated visit of the same declaration stays legal.
        final owner = cls.module + ":" + field.name;
        final key = (cls.pack.length == 0 ? "" : cls.pack.join(".") + ".") + field.name;
        final existing = state.topLevelConstOwners.get(key);
        if (existing == null) {
            state.topLevelConstOwners.set(key, owner);
        } else if (existing != owner) {
            Context.error("duplicate top-level declaration " + key + " from " + existing + " and " + owner, field.pos);
        }
        final rawInit = expr.rawExpression(init);
        // An Int literal assigned to a Float constant renders as a Float
        // literal, exactly as the object-member form does.
        final initStr = expr.isIntOrLongType(init.t) && expr.isFloatType(field.type) ? expr.constValFloatLiteral(rawInit) : rawInit;
        // @:allow members use Kotlin public visibility so allowed cross-module references compile.
        final vis = field.isPublic ? "" : (field.meta.has(":allow") ? "" : "private ");
        return ['${vis}const val ${KotlinNameEscape.escape(field.name)}: ${types.of(field.type)} = $initStr'];
    }

    static function isNullableReferenceType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(_, _): true;
            case TAbstract(a, _) if (a.get().name != "Null" && a.get().name != "Int" && a.get().name != "Float" && a.get().name != "Bool"): true;
            case _: false;
        };
    }

    function staticFunctionVarDecl(cls:ClassType, v:ClassVarData):Array<String> {
        final field = v.field;
        final initializer = field.expr();
        if (initializer == null) {
            Context.error("static function fields require initializers", field.pos);
            return [];
        }
        // The initializer renders inside one prepared scope so a nested
        // function literal finds its source facts. (StaticFunctionVarInitializer)
        return [
            '    val ${KotlinNameEscape.escape(field.name)}: ${types.of(field.type)} = ${expr.preparedInitializer(cls, field.name, initializer)}'
        ];
    }

    static function isFunctionType(t:Null<Type>):Bool {
        return PolicyQueries.isFunctionType(t);
    }

    /** Whether the class declares an explicit setX/getX method for the field. */
    function hasExplicitAccessorFor(methodNames:Array<String>, fieldName:String):Bool {
        final cap = fieldName.charAt(0).toUpperCase() + fieldName.substr(1);
        return methodNames.indexOf("set" + cap) >= 0 || methodNames.indexOf("get" + cap) >= 0;
    }

    /**
        JVM accessor renames for a property whose Kotlin accessor would
        collide with an explicit getX/setX method. The implicit Haxe accessor
        keeps its get_/set_ name, and the explicit method keeps its camelCase
        name. The suffix is the field name, so it is deterministic and
        independent of declaration order.
    **/
    function accessorRenameAnnotations(methodNames:Array<String>, fieldName:String):Array<String> {
        final cap = fieldName.charAt(0).toUpperCase() + fieldName.substr(1);
        final lines:Array<String> = [];
        if (methodNames.indexOf("get" + cap) >= 0) {
            lines.push('    @get:JvmName("get_' + fieldName + '")');
        }
        if (methodNames.indexOf("set" + cap) >= 0) {
            lines.push('    @set:JvmName("set_' + fieldName + '")');
        }
        return lines;
    }

    function staticMemberNames(cls:ClassType):Array<String> {
        return [for (f in cls.statics.get()) f.name];
    }

    function jvmErasure(t:Null<Type>):String {
        switch (Context.follow(t)) {
            case TAbstract(a, params):
                switch (a.get().name) {
                    case "Int": return "I";
                    case "Float": return "F";
                    case "Bool": return "Z";
                    case "Void": return "V";
                    case "Null": return jvmErasure(params[0]);
                    case "String": return "Ljava/lang/String;";
                    default: return "Ljava/lang/Object;";
                }
            case TInst(c, params):
                final cn = c.get();
                if (cn.name == "Array" && params.length > 0) {
                    final e = jvmErasure(params[0]);
                    return (e == "I" || e == "F" || e == "Z") ? "[" + e : "Ljava/util/List;";
                }
                return "L" + StringTools.replace(cn.module, ".", "/") + "/" + cn.name + ";";
            case TEnum(e, _):
                return "L" + StringTools.replace(e.get().module, ".", "/") + "/" + e.get().name + ";";
            case TType(t, _):
                return jvmErasure(t.get().type);
            default:
                return "Ljava/lang/Object;";
        }
    }

    function validateAbiCollisions(cls:ClassType, funcFields:Array<ClassFuncData>):Void {
        final seen:Map<String, String> = [];
        for (f in funcFields) {
            final params = [for (a in f.args) jvmErasure(a.type)].join("");
            final sig = (f.isStatic ? "static" : "instance") + ":" + f.field.name + "(" + params + ")";
            final symbol = cls.name + "." + f.field.name;
            if (seen.exists(sig)) {
                Context.error("ABI collision: " + seen.get(sig) + " and " + symbol + " share JVM signature " + sig, f.field.pos);
            }
            seen.set(sig, symbol);
        }
    }

    function classVarDecl(v:ClassVarData, methodNames:Array<String>):Array<String> {
        final field = v.field;
        final kw = field.isFinal ? "val" : "var";
        // @:allow members use Kotlin public visibility so allowed cross-module references compile.
        final vis = field.isPublic ? "" : (field.meta.has(":allow") ? "" : "private ");
        var initStr = "";
        var lateStr = "";
        switch (field.kind) {
            case FVar(_, _):
                // Uninitialized fields carry the platform default: numeric
                // types zero, buffer types a fresh empty instance.
                switch (field.type) {
                    case TAbstract(a, _) if (a.get().name == "Int"):
                        initStr = " = 0";
                    case TInst(c, _) if (isModuleType(c.get(), "haxe.io", "BytesBuffer")):
                        imports.requireType(c.get().module, "BytesBuffer");
                        initStr = " = BytesBuffer()";
                    case _:
                        // No platform default covers the type. A nullable
                        // property takes null; a non-null reference property
                        // takes lateinit, which keeps the declared type and
                        // defers the assignment the constructor never makes.
                        if (isNullType(field.type)) {
                            initStr = " = null";
                        } else if (!field.isFinal && acceptsLateinit(field.type)) {
                            lateStr = "lateinit ";
                        }
                }
            case _:
        }
#if (kotlin_fold_debug || kotlin_emit_origins)
        // Trace class-field declarations so generated lines like
        // "var next: WidenedFieldNonNull" map back to the Haxe field.
        KotlinExpr.emissionTrace("FIELDDECL", KotlinNameEscape.escape(field.name), field.pos);
#end
        final decl = '    ${vis}${lateStr}${kw} ${KotlinNameEscape.escape(field.name)}: ${types.of(field.type)}$initStr';
        return accessorRenameAnnotations(methodNames, field.name).concat([decl]);
    }

    /**
        Whether a stored property of this type accepts Kotlin's lateinit
        modifier. lateinit covers non-null reference types only: primitive
        mappings, the nullable wrapper, and type parameters with a nullable
        upper bound are excluded.
    **/
    static function acceptsLateinit(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, _):
                !c.get().kind.match(KTypeParameter(_));
            case TEnum(_, _) | TFun(_, _):
                true;
            case TAbstract(a, _):
                final abs = a.get();
                switch (abs.name) {
                    case "Int" | "Float" | "Bool" | "Void" | "Int64" | "Null": false;
                    case _: acceptsLateinit(abs.type);
                }
            case _:
                false;
        };
    }

    function isModuleType(cls:ClassType, packDot:String, name:String):Bool {
        return cls.pack.join(".") == packDot && cls.name == name;
    }

    /**
        An override preserves the interface return type for an implementation
        reached through an inherited class or interface.
        Safe-call bodies can render nullable expressions, but Kotlin override
        declarations must retain their inherited non-null return type.
    **/
    function isInterfaceMethod(cls:ClassType, f:ClassFuncData):Bool {
        return inheritsInterfaceMethod(cls, f.field.name);
    }

    function inheritsInterfaceMethod(cls:ClassType, name:String):Bool {
        for (iface in cls.interfaces) {
            if (interfaceDeclaresMethod(iface.t.get(), name)) {
                return true;
            }
        }
        return cls.superClass != null && inheritsInterfaceMethod(cls.superClass.t.get(), name);
    }

    function interfaceDeclaresMethod(iface:ClassType, name:String):Bool {
        for (field in iface.fields.get()) {
            if (field.name == name) {
                return true;
            }
        }
        for (parent in iface.interfaces) {
            if (interfaceDeclaresMethod(parent.t.get(), name)) {
                return true;
            }
        }
        return false;
    }

    function funcDecl(cls:ClassType, f:ClassFuncData, isObject:Bool):Array<String> {
        expr.resetLocalNames();
        // The resident sorted tables render their size as the Map/Set
        // property so the class can implement the interface; every call
        // site renders `.size` for the same receiver set.
        final tableKind = sortedTableKind(cls);
        if (tableKind != "" && f.field.name == "size") {
            for (a in f.args) {
                expr.reserveName(a.name);
            }
            final artifact = expr.prepareSource(cls, f, FunctionBody);
            final body = expr.bodyFrom(artifact, cls, f, false);
            return ['    override val size: ' + types.of(f.ret) + ' get() {'].concat(body.map(l -> "    " + l)).concat(["    }"]);
        }
        // An override adopts the interface's parameter names: Kotlin's
        // supertype-name warning fires when the two differ.
        // (OverrideAdoptsInterfaceNames)
        if (isInterfaceMethod(cls, f)) {
            for (ifaceRef in cls.interfaces) {
                final iface = ifaceRef.t.get();
                var ifaceMethod:haxe.macro.Type.ClassField = null;
                for (field in iface.fields.get())
                    if (field.name == f.field.name)
                        ifaceMethod = field;
                if (ifaceMethod == null)
                    continue;
                final ifaceArgs = switch (Context.follow(ifaceMethod.type)) {
                    case TFun(iargs, _): iargs;
                    case _: [];
                };
                for (i in 0...f.args.length) {
                    if (i < ifaceArgs.length) {
                        final a = f.args[i];
                        if (a.tvar != null && ifaceArgs[i].name != a.name)
                            expr.adoptParamName(a.tvar, ifaceArgs[i].name);
                    }
                }
                break;
            }
        }
        for (a in f.args) {
            expr.reserveName(a.name);
        }
        final args = [
            for (a in f.args)
                parameterText(cls, f.field.name, a, !isInterfaceMethod(cls, f))
        ].join(", ");
        final resultParams = KotlinType.stdResultParams(f.ret);
        var retType = resultParams != null ? types.of(resultParams.ok) : types.of(f.ret);
        // A body whose returns call a method on an unproven nullable receiver
        // renders with the safe-call form, so the kotlin result is nullable
        // even though the Haxe signature is not; widen the rendered return.
        // An interface method has a fixed Kotlin return type. Its Haxe
        // body may contain a nullable receiver whose fallback is proven
        // non-null by the expression renderer, so widening the override
        // would violate Kotlin's invariant return type rule.
        // One prepared artifact serves the return-shape decision and the body.
        final artifact = expr.prepareSource(cls, f, FunctionBody);
        final mayWidenSafeCallReturn = !isInterfaceMethod(cls, f);
        if (mayWidenSafeCallReturn && expr.returnWidening(artifact, cls, f, mayWidenSafeCallReturn) && !isNullType(f.ret))
            retType = retType + "?";
        final ret = retType == "Unit" ? "" : ": " + retType;
        // Zero-argument toString and hashCode override kotlin.Any's members;
        // the modifier is required even though Haxe models no Any root, so
        // no superclass link exists to derive it from (feature spec 27).
        final overridesAny = (f.field.name == "toString" || f.field.name == "hashCode") && f.args.length == 0;
        // Map.get is the one Haxe member whose Kotlin name already matches
        // the injected interface, so it needs the modifier.
        final overridesInjected = tableKind == "map" && f.field.name == "get";
        final overrideStr = (isInterfaceMethod(cls, f) || overridesAny || overridesInjected) ? "override " : "";
        // Kotlin requires override members to be at least as visible as the
        // overridden member (interface members are public), so drop private and
        // internal visibility when the override modifier is present.
        // @:allow members use Kotlin public visibility so allowed cross-module
        // references compile; members a parameter default inlines at call sites
        // use Kotlin module visibility so the inlined reference compiles.
        final vis = overrideStr.length > 0 ? "" : (f.field.isPublic ? "" : (f.field.meta.has(":allow") ? ""
            : (KotlinAccessGrants.isWidened(cls, f.field.name) ? "internal " : "private ")));
        // A method's own type parameters (the resident builders'
        // factory functions) render as method generics; the class's own
        // parameters stay in the class header only.
        final methodParams = collectMethodTypeParams(cls, f);
        final genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + "> " : "";
        final head = '    ${vis}${overrideStr}fun ${genericStr}${KotlinNameEscape.escape(f.field.name)}($args)$ret {';

        final boundary = StaticFieldHelper.isReadOnlyArrayType(f.ret);
        expr.setDecodeBoundary(boundary);
        final body = expr.bodyFrom(artifact, cls, f, mayWidenSafeCallReturn);
        expr.setDecodeBoundary(false);

        return [head].concat(body.map(l -> "    " + l)).concat(["    }"]);
    }

    function extractedFuncDecl(cls:ClassType, f:ClassFuncData):Array<String> {
        expr.resetLocalNames();
        for (a in f.args) {
            expr.reserveName(a.name);
        }
        final isExtension = StaticFunctionMarkers.isExtension(f.field);
        final firstArg = isExtension ? 1 : 0;
        final args = [
            for (i in firstArg...f.args.length) {
                final a = f.args[i];
                final registered = DefaultArgExpander.defaultAt(cls, f.field.name, a.index);
                final parameterType = registered != null ? DefaultArgExpander.defaultParameterType(registered, a.type) : a.type;
                final defaultText = registered != null ? " = " + expr.defaultArgText(registered, a.type) : "";
                '${a.tvar != null ? expr.localName(a.tvar) : KotlinNameEscape.escape(a.name)}: ${types.of(parameterType)}$defaultText';
            }
        ].join(", ");
        final resultParams = KotlinType.stdResultParams(f.ret);
        final retType = resultParams != null ? types.of(resultParams.ok) : types.of(f.ret);
        final ret = retType == "Unit" ? "" : ": " + retType;
        // @:allow members use Kotlin public visibility so allowed cross-module references compile.
        final vis = f.field.isPublic ? "" : (f.field.meta.has(":allow") ? "" : "private ");
        final methodParams = collectMethodTypeParams(cls, f);
        final genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + "> " : "";
        final receiver = isExtension ? types.of(f.args[0].type) + "." : "";
        final head = '${vis}fun ${genericStr}${receiver}${KotlinNameEscape.escape(f.field.name)}($args)$ret {';
        if (isExtension && f.args[0].tvar != null) {
            expr.bindLocalName(f.args[0].tvar, "this");
        }
        final boundary = StaticFieldHelper.isReadOnlyArrayType(f.ret);
        expr.setDecodeBoundary(boundary);
        final body = expr.bodyFrom(expr.prepareSource(cls, f, FunctionBody), cls, f, true);
        expr.setDecodeBoundary(false);
        return [head].concat(body).concat(["}"]);
    }

    /**
        The conventional per-class flush entry of a test class (feature
        spec 27): a public static function taking no arguments and
        returning Void. It renders as an instance method beside the test
        functions and without the Test.run wrapper, because it reports no
        result of its own; the generated runner calls it after the class's
        tests returned.
    **/
    public function flushEntryDecl(cls:ClassType, f:ClassFuncData):Array<String> {
        expr.resetLocalNames();
        final body = expr.bodyFrom(expr.prepareSource(cls, f, FunctionBody), cls, f, true);
        return ['    fun ${KotlinNameEscape.escape(f.field.name)}() {'].concat(body.map(l -> "    " + l)).concat(["    }"]);
    }

    public function testFuncDecl(cls:ClassType, f:ClassFuncData):Array<String> {
        expr.resetLocalNames();
        final id = cls.module + "." + f.field.name;
        var desc:Null<String> = null;
        for (entry in f.field.meta.extract(":test")) {
            if (entry.params != null && entry.params.length > 0) {
                switch (entry.params[0].expr) {
                    case EConst(CString(s)):
                        desc = s;
                    case _:
                }
            }
        }
        final runnerName = desc != null ? id + ": " + desc : id;
        final runtimePackage = RuntimeConfig.requireImportName("test module " + cls.module);
        imports.require(runtimePackage + ".test.Test");
        // The Test.run call is emitter-synthesized: no consumer source
        // names std.Test, so the reference itself marks the test host
        // entry and the runtime.TestCore resident as used.
        state.shimsUsed.set(RuntimeResidents.externsOf("runtime.TestCore")[0], true);
        if (TestApplicability.isExcluded(f.field, "kotlin")) {
            // The test declares this target in its except argument: the
            // entry does not run the body and writes the not-applicable
            // record instead, so the id stays in the cross-target set
            // (feature spec 19).
            return [
                KotlinTestMeta.annotationUsage,
                '    fun ${KotlinNameEscape.escape(f.field.name)}() {',
                '        Test.recordNotApplicable("${escapeKotlinString(id)}", "${escapeKotlinString(runnerName)}")',
                "    }"
            ];
        }
        expr.setTestRunnerLambda(true);
        final body = expr.bodyFrom(expr.prepareSource(cls, f, FunctionBody), cls, f, true);
        expr.setTestRunnerLambda(false);
        final indented = body.map(l -> "            " + l);
        return [
            KotlinTestMeta.annotationUsage,
            '    fun ${KotlinNameEscape.escape(f.field.name)}() {',
            '        Test.run("${escapeKotlinString(id)}", "${escapeKotlinString(runnerName)}") {',
        ].concat(indented).concat(["        }", "    }"]);
    }

    static function escapeKotlinString(s:String):String {
        final out = new StringBuf();
        for (i in 0...s.length) {
            final c = s.charAt(i);
            if (c == '"')
                out.add('\\"');
            else if (c == "\\")
                out.add("\\\\");
            else if (c == "\n")
                out.add("\\n");
            else if (c == "\r")
                out.add("\\r");
            else if (c == "\t")
                out.add("\\t");
            else if (c == "$")
                out.add("\\$");
            else
                out.add(c);
        }
        return out.toString();
    }

    // ------------------------------------------------------------------
    // Enums (stdlib/03)
    // ------------------------------------------------------------------

    public function enumDecl(en:EnumType, options:Array<EnumOptionData>):String {
        final sorted = PolicyQueries.sortedEnumOptions(options);
        final valueEnum = PolicyQueries.isValueEnumOptions(sorted);
        if (valueEnum) {
            final lines = [
                'enum class ${en.name} {\n    ' + [for (o in sorted) o.name].join(",\n    ") + '\n}'
            ];
            lines.push('fun compare${en.name}(a: ${en.name}, b: ${en.name}): Int = a.ordinal - b.ordinal');
            return lines.join("\n");
        }
        final lines = ['sealed interface ${en.name} {'];
        for (o in sorted) {
            if (o.args.length == 0) {
                lines.push('    data object ${o.name} : ${en.name}');
            } else {
                final params = [for (arg in o.args) 'val ${arg.name}: ${types.of(arg.type)}'].join(", ");
                lines.push('    data class ${o.name}($params) : ${en.name}');
            }
        }
        lines.push("}");
        return lines.join("\n");
    }

    // ------------------------------------------------------------------
    // Typedefs (features/03, features/18)
    // ------------------------------------------------------------------

    public function typedefDecl(def:DefType):String {
        switch (def.type) {
            case TAnonymous(anonRef):
                final fields = PolicyQueries.sortedAnonFields(anonRef);
                final fieldLines = [for (field in fields) '    var ${field.name}: ${types.of(field.type)}'];
                final dataClassStr = ['data class ${def.name}(', fieldLines.join(",\n"), ')'].join("\n");

                if (isStructKeyCandidate(fields)) {
                    final cmpLines = [
                        'fun compare(a: ${def.name}, b: ${def.name}): Int {',
                        '    if (a === b) return 0',
                        '    var cmp = 0'
                    ];
                    for (f in fields) {
                        switch (Context.follow(f.type)) {
                            case TAbstract(a, _) if (a.get().name == "Int" || a.get().name == "Bool"):
                                cmpLines.push('    cmp = a.${f.name}.compareTo(b.${f.name})');
                                cmpLines.push('    if (cmp != 0) return cmp');
                            case TInst(c, _) if (c.get().name == "String"):
                                cmpLines.push('    cmp = a.${f.name}.compareTo(b.${f.name})');
                                cmpLines.push('    if (cmp != 0) return cmp');
                            case _:
                                switch (f.type) {
                                    case TType(innerDef, _):
                                        imports.requireType(innerDef.get().module, "compare");
                                        cmpLines.push('    cmp = compare(a.${f.name}, b.${f.name})');
                                        cmpLines.push('    if (cmp != 0) return cmp');
                                    case _:
                                }
                        }
                    }
                    cmpLines.push('    return 0');
                    cmpLines.push('}');
                    return dataClassStr + "\n\n" + cmpLines.join("\n");
                }

                return dataClassStr;
            case TType(_, _):
                // An alias typedef lowers to a platform alias of the
                // underlying named type.
                return 'typealias ${def.name} = ${types.of(def.type)}';
            case _:
                return null;
        }
    }

    function isStructKeyCandidate(fields:Array<ClassField>):Bool {
        return PolicyQueries.isStructKeyCandidate(fields);
    }

    /**
        The Kotlin collection interface a resident sorted table conforms
        to, or the empty string elsewhere. The conformance is emitted from
        this backend only: the one Haxe runtime source and the other four
        targets keep the table shape.
    **/
    static function sortedTableKind(cls:ClassType):String {
        if (!RuntimeResidents.isResident(cls.module)) {
            return "";
        }
        return switch (cls.name) {
            case "SortedMapTable": "map";
            case "SortedSetTable": "set";
            case _: "";
        };
    }

    /**
        The emitted Kotlin name of a resident table field. The backing
        arrays rename so a class that implements Map can carry the ruled
        keys/values properties.
    **/
    static function sortedTableFieldName(cls:ClassType, name:String):String {
        if (sortedTableKind(cls) == "") {
            return name;
        }
        return switch (name) {
            case "keys": "_keys";
            case "values": "_values";
            case _: name;
        };
    }

    /** The injected members that complete Map<K, V> on SortedMapTable. **/
    static function sortedMapInterfaceMembers():Array<String> {
        return [
            '    override val keys: Set<K> = object : AbstractSet<K>() {',
            '        override val size: Int get() = this@SortedMapTable.size',
            '        override fun contains(element: K): Boolean = this@SortedMapTable.containsKey(element)',
            '        override fun iterator(): Iterator<K> = object : Iterator<K> {',
            '            private var index = 0',
            '            override fun hasNext(): Boolean = index < this@SortedMapTable.size',
            '            override fun next(): K = this@SortedMapTable.keyAt(index++)',
            '        }',
            '    }',
            '',
            '    override val values: Collection<V> = object : AbstractCollection<V>() {',
            '        override val size: Int get() = this@SortedMapTable.size',
            '        override fun contains(element: V): Boolean = this@SortedMapTable.containsValue(element)',
            '        override fun iterator(): Iterator<V> = object : Iterator<V> {',
            '            private var index = 0',
            '            override fun hasNext(): Boolean = index < this@SortedMapTable.size',
            '            override fun next(): V = this@SortedMapTable.valueAt(index++)',
            '        }',
            '    }',
            '',
            '    override val entries: Set<Map.Entry<K, V>> = object : AbstractSet<Map.Entry<K, V>>() {',
            '        override val size: Int get() = this@SortedMapTable.size',
            '        override fun iterator(): Iterator<Map.Entry<K, V>> = object : Iterator<Map.Entry<K, V>> {',
            '            private var index = 0',
            '            override fun hasNext(): Boolean = index < this@SortedMapTable.size',
            '            override fun next(): Map.Entry<K, V> {',
            '                val i = index++',
            '                val k = this@SortedMapTable.keyAt(i)',
            '                val v = this@SortedMapTable.valueAt(i)',
            '                return object : Map.Entry<K, V> {',
            '                    override val key: K get() = k',
            '                    override val value: V get() = v',
            '                }',
            '            }',
            '        }',
            '    }',
            '',
            '    override fun isEmpty(): Boolean = this._keys.isEmpty()',
            '    override fun containsKey(key: K): Boolean = this.locate(key) >= 0',
            '    override fun containsValue(value: V): Boolean = this._values.contains(value)',
        ];
    }

    /** The injected members that complete Set<K> on SortedSetTable. **/
    static function sortedSetInterfaceMembers():Array<String> {
        return [
            '    override fun isEmpty(): Boolean = this._keys.isEmpty()',
            '    override fun contains(element: K): Boolean = this.locate(element) >= 0',
            '    override fun containsAll(elements: Collection<K>): Boolean = elements.all { this.contains(it) }',
            '    override fun iterator(): Iterator<K> = object : Iterator<K> {',
            '        private var index = 0',
            '        override fun hasNext(): Boolean = index < this@SortedSetTable.size',
            '        override fun next(): K = this@SortedSetTable.at(index++)',
            '    }',
        ];
    }

    function isSortedTable(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _):
                final cls = c.get();
                final p = PolicyQueries.pathOf(cls.pack, cls.name);
                p == "std.SortedMap" || p == "std.SortedSet";
            case _: false;
        };
    }

    function isFieldKeyCandidate(t:Type):Bool {
        return PolicyQueries.isFieldKeyCandidate(t);
    }
}
#end

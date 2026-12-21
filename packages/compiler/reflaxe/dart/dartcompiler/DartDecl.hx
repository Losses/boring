package dartcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import reflaxe.data.ClassFuncData;
import reflaxe.data.ClassVarData;
import reflaxe.data.EnumOptionData;
import ValueTypeSupport;
import PolicyQueries;
import SourceComparisonAnalysis;
import SourceComparisonAnalysis.SourceComparisonOperation;
import SourceComparisonAnalysis.SourceRecordComparisonPlan;
import dartcompiler.DartComparisonPlan;
import ValueTypeSupport.ValueTypeInfo;
import ValueTypeSupport.ValueTypeOperator;
import NameConversion;

/**
    Declaration lowering: classes, variant enums, and record typedefs
    (docs/specs/stdlib/06-std-modules.md). One DartDecl instance owns the
    per-module emission context (imports, types, expression state) so
    every declaration in the same Haxe module is written to one Dart library
    at `pack/module.dart`. Top-level names of the library are claimed
    through this instance so the flattened, nominal, and generated
    forms never collide.
**/
class DartDecl {
    public final imports:DartImports;

    final types:DartType;
    final expr:DartExpr;

    function qualifiedRef(module:String, name:String):String {
        final prefix = imports.value(module, name);
        return prefix.length > 0 ? prefix + "." + name : name;
    }

    final topLevelNames:Map<String, Bool> = [];

    /** Whether any emitted equality compares a list field. */
    var seqEqualsNeeded = false;

    /**
        Extension declarations are grouped per library (spec 10): every
        marked extension function over the same receiver type shares one
        declaration, and Dart rejects a second extension of the same name
        inside one library. A grouping per class lets two classes of one
        Haxe module emit that declaration twice, so the grouping covers the
        whole module. The first class of a module that
        contributes a receiver inserts a placeholder at its declaration
        position; generateFilesManually renders the merged block there once
        every class of the module has been lowered.
    **/
    final extensionOwners:Map<String, Array<{cls:ClassType, f:ClassFuncData}>> = [];
    final extensionReceiverOrder:Array<String> = [];

    /** The placeholder paragraph standing in for one receiver's merged block. */
    public function extensionPlaceholder(receiverType:String):String {
        return "\u0001dart-extension:" + receiverType + "\u0001";
    }

    /**
        Record one class's marked functions for one receiver. The first
        contribution returns the placeholder that marks this library's
        declaration position; later contributions return null and only add
        their functions to the same block.
    **/
    public function groupExtensions(cls:ClassType, receiverType:String, funcs:Array<ClassFuncData>):Null<String> {
        if (!extensionOwners.exists(receiverType)) {
            extensionOwners.set(receiverType, []);
            extensionReceiverOrder.push(receiverType);
            for (f in funcs)
                extensionOwners.get(receiverType).push({cls: cls, f: f});
            return extensionPlaceholder(receiverType);
        }
        for (f in funcs)
            extensionOwners.get(receiverType).push({cls: cls, f: f});
        return null;
    }

    /**
        Replace every placeholder in one library body with its merged
        extension block. Idempotent: a rendered body holds no placeholder.
    **/
    public function renderExtensionBlocks(body:String):String {
        for (receiverType in extensionReceiverOrder) {
            final placeholder = extensionPlaceholder(receiverType);
            if (body.indexOf(placeholder) < 0)
                continue;
            body = StringTools.replace(body, placeholder, extensionDeclGroup(receiverType, extensionOwners.get(receiverType)).join("\n"));
        }
        return body;
    }

    public function new(selfModule:String) {
        this.imports = new DartImports(selfModule);
        this.types = new DartType(imports);
        this.expr = new DartExpr(imports, types);
        reserveModuleFlattenedNames();
    }

    /** Whether this module references any runtime-package symbol. */
    public function usesRuntime():Bool {
        return imports.usesRuntime();
    }

    /** Whether this module references any test-host symbol. */
    public function usesRuntimeTest():Bool {
        return imports.usesRuntimeTest();
    }

    /** Whether this module needs the private list-equality helper. */
    public function needsSeqEquals():Bool {
        return seqEqualsNeeded;
    }

    /** Widen an Int const val initializer to Float when the field type is Float. */
    function constValFloatInit(init:TypedExpr, fieldType:Type):String {
        final text = expr.rawExpression(init);
        if (expr.isIntOrLongType(expr.emittedType(init)) && expr.isFloatType(fieldType))
            return expr.intToFloatText(text);
        return text;
    }

    public function topLevelStatements(e:TypedExpr):String {
        return expr.topLevelStatements(e);
    }

    /** Reserve flattened static helper names before test bodies allocate imports. */
    function reserveFlattenedNames(cls:ClassType):Void {
        if (cls == null || cls.constructor != null || cls.superClass != null || cls.interfaces.length > 0 || cls.fields.get().length > 0)
            return;
        for (field in cls.statics.get()) {
            if (field.name != "new") {
                final name = dartMemberName(field);
                expr.reserveTopLevelName(name);
                imports.reserveName(name);
            }
        }
    }

    function reserveModuleFlattenedNames():Void {
        for (moduleType in Context.getModule(imports.selfModule)) {
            switch (moduleType) {
                case TInst(ref, _):
                    final cls = ref.get();
                    reserveFlattenedNames(cls);
                    for (field in cls.fields.get()) {
                        imports.reserveName(dartMemberName(field));
                    }
                case TType(ref, _):
                    switch (Context.follow(ref.get().type)) {
                        case TAnonymous(a):
                            for (field in a.get().fields) {
                                imports.reserveName(dartMemberName(field));
                            }
                        default:
                    }
                default:
            }
        }
    }

    public function rawExpression(e:TypedExpr):String {
        return expr.rawExpression(e);
    }

    // ------------------------------------------------------------------
    // Classes
    // ------------------------------------------------------------------

    public function classDecl(cls:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):String {
        // Reserve every member name before any import prefix is assigned,
        // so a member (a getter-only property, a field, a method) never
        // collides with a cross-module import prefix it references inside
        // the class body. Dart shadows an import prefix with a same-named
        // class member, breaking the prefixed reference.
        for (v in varFields)
            imports.reserveName(dartMemberName(v.field));
        for (f in funcFields)
            imports.reserveName(dartMemberName(f.field));
        for (f in funcFields) {
            if (StringTools.startsWith(f.field.name, "get_")) {
                final propName = f.field.name.substring("get_".length);
                for (field in cls.fields.get()) {
                    if (field.name == propName && isGetterOnlyProperty(field)) {
                        imports.reserveName(propName);
                    }
                }
            }
        }
        if (cls.isInterface) {
            // An interface lowers to an abstract class; the implementing
            // class names it in its implements clause.
            final lines:Array<String> = ["abstract class " + cls.name + classParamsOf(cls) + " {"];
            for (f in funcFields) {
                // A getter-only property's accessor renders as an abstract
                // getter declaration (feature spec 27). The call site reads
                // the public Dart property facade (.x), so the interface
                // must declare the getter; the accessor method itself is
                // private in the implementation and is not part of the
                // interface.
                if (StringTools.startsWith(f.field.name, "get_")) {
                    final propName = f.field.name.substring("get_".length);
                    var matched:ClassField = null;
                    for (field in cls.fields.get()) {
                        if (field.name == propName && isGetterOnlyProperty(field)) {
                            matched = field;
                            break;
                        }
                    }
                    if (matched != null) {
                        lines.push("  " + types.of(f.ret) + " get " + dartMemberName(matched) + ";");
                        continue;
                    }
                }
                lines.push("  " + methodSignature(cls, f) + ";");
            }
            lines.push("}");
            return lines.join("\n");
        }

        if (cls.superClass != null && PolicyQueries.exceptionDepth(cls) == 0) {
            final parent = cls.superClass.t.get();
            final parentPath = parent.pack.length == 0 ? parent.name : parent.pack.join(".") + "." + parent.name;
            Context.error("super class has no Dart lowering in the subset: " + parentPath, cls.pos);
        }

        final module = cls.module;
        for (f in funcFields) {
            if (StaticFunctionMarkers.isMarked(f.field) || f.isStatic) {
                final name = dartMemberName(f.field);
                expr.reserveTopLevelName(name);
                imports.reserveName(name);
            }
        }
        // A marked extension function whose member name another declaration
        // of the same library already renders stays in its declaring class: a
        // Dart extension cannot overload a member (see Compiler.extensionFallbacks).
        final extractedFuncs = [for (f in funcFields) if (StaticFunctionMarkers.isMarked(f.field) && !Compiler.isExtensionFallback(cls, f.field.name)) f];
        final ordinaryFuncs = [for (f in funcFields) if (!StaticFunctionMarkers.isMarked(f.field) || Compiler.isExtensionFallback(cls, f.field.name)) f];
        // A marked static final leaves its holder namespace: the declaration
        // emits as a constant at library scope, which is the shape the reference
        // site already reads (features/10 field form).
        final extractedVars = [for (v in varFields) if (v.isStatic && StaticFunctionMarkers.isTopLevel(v.field)) v];
        final remainingVars = [for (v in varFields) if (!(v.isStatic && StaticFunctionMarkers.isTopLevel(v.field))) v];
        if (flattenStatics(cls) && isStaticsOnly(remainingVars, ordinaryFuncs) && !Compiler.keepStaticsClass(cls)) {
            for (f in ordinaryFuncs) {
                final name = dartMemberName(f.field);
                expr.reserveTopLevelName(name);
                imports.reserveName(name);
            }
        }
        // One extension name covers every function over the same receiver
        // in the library: Dart rejects a second extension of the same name
        // in a library, so same-receiver functions from every class of the
        // module share one declaration (spec 10). A grouping per class would
        // emit that declaration once per class. The first contributing
        // class leaves a placeholder at
        // its position; the merged block renders there at file assembly.
        // The receiver order is the first-encounter order, keeping the
        // output independent of map iteration order.
        final extractedParts:Array<String> = [];
        for (v in extractedVars) {
            extractedParts.push(topLevelConstDecl(cls, module, v));
        }
        final extensionOrder:Array<String> = [];
        final extensionGroups = new Map<String, Array<ClassFuncData>>();
        for (f in extractedFuncs) {
            if (StaticFunctionMarkers.isTopLevel(f.field)) {
                extractedParts.push(topLevelFuncDecl(module, cls, f).join("\n"));
                continue;
            }
            final receiverType = types.of(f.args[0].type);
            if (!extensionGroups.exists(receiverType)) {
                extensionGroups.set(receiverType, []);
                extensionOrder.push(receiverType);
            }
            extensionGroups.get(receiverType).push(f);
        }
        for (receiverType in extensionOrder) {
            final placeholder = groupExtensions(cls, receiverType, extensionGroups.get(receiverType));
            if (placeholder != null)
                extractedParts.push(placeholder);
        }
        if (remainingVars.length == 0 && ordinaryFuncs.length == 0) {
            return extractedParts.join("\n\n");
        }
        final lines:Array<String> = [];

        // A statics-only business class lowers to top-level functions
        // because Dart keeps them library-scoped; an instance class
        // lowers to a final class (the samples carry no subclassing
        // outside haxe.Exception). Resident modules always keep the
        // class: the runtime library merges several modules whose
        // top-level function names would collide.
        if (flattenStatics(cls) && isStaticsOnly(remainingVars, ordinaryFuncs) && !Compiler.keepStaticsClass(cls)) {
            // Reserve flattened function names before rendering bodies. Imports
            // and local-name allocation both need the complete library scope.
            for (f in ordinaryFuncs) {
                final name = dartMemberName(f.field);
                expr.reserveTopLevelName(name);
                imports.reserveName(name);
            }
            // The data tables of a statics-only class become top-level
            // constants of its library (a top-level variable needs no
            // static keyword).
            for (v in remainingVars) {
                final decl = varDeclTopLevel(cls, module, v);
                if (decl.length == 0) {
                    continue;
                }
                if (lines.length > 0) {
                    lines.push("");
                }
                for (l in decl) {
                    lines.push(l);
                }
            }
            for (f in ordinaryFuncs) {
                if (lines.length > 0) {
                    lines.push("");
                }
                for (l in funcDecl(module, cls, f, true)) {
                    lines.push(l);
                }
            }
            final classPart = lines.join("\n");
            return extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
        }

        final depth = PolicyQueries.exceptionDepth(cls);
        final extendsClause = depth == 1 ? " extends " + runtimeBoringException() : depth >= 2 ? " extends "
            + qualifiedRef(cls.superClass.t.get().module, cls.superClass.t.get().name) : "";
        final implementsClauses:Array<String> = [];
        for (i in cls.interfaces) {
            final iface = i.t.get();
            final prefix = imports.value(iface.module, iface.name);
            implementsClauses.push(prefix.length > 0 ? prefix + "." + iface.name : iface.name);
        }
        final implementsClause = implementsClauses.length > 0 ? " implements " + implementsClauses.join(", ") : "";
        // Deeper exception classes extend their lowered parent; BoringException
        // is inherited through that chain, so it must not be repeated here.
        lines.push((depth >= 1 ? "class " : "final class ") + cls.name + classParamsOf(cls) + extendsClause + implementsClause + " {");

        // One blank line between members; none inside a member's body.
        // A coalescing constructor default assigns the field in the
        // body, which Dart accepts only under a late declaration.
        final lateFields = expr.coalescedBodyFields(cls, ordinaryFuncs);
        for (v in remainingVars) {
            final decl = varDecl(cls, module, v, lateFields);
            if (decl.length == 0) {
                continue;
            }
            if (lines.length > 1) {
                lines.push("");
            }
            for (l in decl) {
                lines.push(l);
            }
        }
        for (f in ordinaryFuncs) {
            if (lines.length > 1) {
                lines.push("");
            }
            // A computed property renders beside its accessor function
            // (feature spec 27).
            if (!f.isStatic && StringTools.startsWith(f.field.name, "get_")) {
                final propName = f.field.name.substring("get_".length);
                for (field in cls.fields.get()) {
                    if (field.name == propName && isGetterOnlyProperty(field)) {
                        for (l in propertyDecl(cls, field)) {
                            lines.push(l);
                        }
                        lines.push("");
                    }
                }
            }
            for (l in funcDecl(module, cls, f, false)) {
                lines.push(l);
            }
        }

        if (cls.meta.has(":dataClass")) {
            // A data class is a structural value used as a Map key, so it
            // needs value equality on top of the comparison plan (DataClassEq).
            lines.push("");
            lines.push("  @override");
            lines.push("  bool operator ==(Object other) {");
            lines.push("    if (identical(this, other)) return true;");
            final comparisons:Array<String> = [];
            for (v in remainingVars) {
                if (v.isStatic)
                    continue;
                final fname = dartMemberName(v.field);
                if (isListType(v.field.type)) {
                    seqEqualsNeeded = true;
                    comparisons.push("_seqEquals(this." + fname + ", other." + fname + ")");
                } else {
                    comparisons.push("other." + fname + " == this." + fname);
                }
            }
            lines.push("    return other is " + cls.name + (comparisons.length > 0 ? " && " + comparisons.join(" && ") : "") + ";");
            lines.push("  }");
            lines.push("");
            lines.push("  @override");
            lines.push("  int get hashCode {");
            lines.push("    var hash = 17;");
            for (v in remainingVars) {
                if (v.isStatic)
                    continue;
                final fname = dartMemberName(v.field);
                final hashExpr = isListType(v.field.type)
                    ? "Object.hashAll(this." + fname + ")"
                    : (expr.isFloatType(v.field.type)
                        ? (isNullableType(v.field.type)
                            ? "(this." + fname + " == null ? 0 : " + runtimeHaxeFloatHashBits() + "(this." + fname + "!))"
                            : runtimeHaxeFloatHashBits() + "(this." + fname + ")")
                        : "this." + fname + ".hashCode");
                lines.push("    hash = 37 * hash + " + hashExpr + ";");
            }
            lines.push("    return hash;");
            lines.push("  }");
        }
        if (cls.module == "runtime.SortedTable" && (cls.name == "SortedMapTable" || cls.name == "SortedSetTable")) {
            // A content-equality sorted table compares its key/value arrays and
            // skips the comparator strategy value (SortedTableContentEq).
            lines.push("");
            lines.push("  @override");
            lines.push("  bool operator ==(Object other) {");
            lines.push("    if (identical(this, other)) return true;");
            final stComparisons:Array<String> = [];
            for (v in varFields) {
                if (v.isStatic || v.field.name == "compare")
                    continue;
                final fname = dartMemberName(v.field);
                seqEqualsNeeded = true;
                stComparisons.push("_seqEquals(this." + fname + ", other." + fname + ")");
            }
            lines.push("    return other is " + cls.name + (stComparisons.length > 0 ? " && " + stComparisons.join(" && ") : "") + ";");
            lines.push("  }");
            lines.push("");
            lines.push("  @override");
            lines.push("  int get hashCode {");
            lines.push("    var hash = 17;");
            for (v in varFields) {
                if (v.isStatic || v.field.name == "compare")
                    continue;
                final fname = dartMemberName(v.field);
                lines.push("    hash = 37 * hash + Object.hashAll(this." + fname + ");");
            }
            lines.push("    return hash;");
            lines.push("  }");
        }
        lines.push("}");
        final classPart = lines.join("\n");
        final result = extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
        final comparator = cls.meta.has(":dataClass") ? DartComparisonPlan.schema(cls) : null;
        return comparator == null ? result : result + "\n\n" + dataClassComparator(cls, comparator);
    }

    /** True when the Haxe type is Null<T> (Dart T?). */
    static function isNullableType(t:haxe.macro.Type):Bool {
        return switch (t) {
            case TAbstract(td, _): td.get().name == "Null";
            case _: false;
        };
    }

    /** Render the finite source ordering plan. Source owns field order, null
        placement and sequence composition; Dart supplies native operations. */
    function dataClassComparator(cls:ClassType, plan:SourceRecordComparisonPlan):String {
        final generic = cls.params.length == 0 ? "" : "<" + [for (parameter in cls.params) parameter.name].join(", ") + ">";
        final callbacks = [for (index in DartComparisonPlan.requiredArguments(plan))
            "int Function(" + cls.params[index].name + ", " + cls.params[index].name + ") compareArg" + index];
        final lines = ["int compare" + cls.name + generic + "(" + cls.name + generic + " a, "
            + cls.name + generic + " b" + (callbacks.length == 0 ? "" : ", " + callbacks.join(", ")) + ") {"];
        var nextLocal = 0;
        function local():String return "comparison" + nextLocal++;
        function emit(operation:SourceComparisonOperation, left:String, right:String, indent:String):Void {
            switch (operation) {
                case IntegerOrder | Utf16StringOrder | FloatOrder | BooleanOrder:
                    final result = local();
                    lines.push(indent + "final " + result + " = " + left + ".compareTo(" + right + ");");
                    lines.push(indent + "if (" + result + " != 0) return " + result + ";");
                case EnumOrdinalOrder(declaration, _, constructors):
                    final result = local();
                    lines.push(indent + "final " + result + " = " + DartComparisonPlan.enumOrdinal(declaration, left, imports, constructors)
                        + ".compareTo(" + DartComparisonPlan.enumOrdinal(declaration, right, imports, constructors) + ");");
                    lines.push(indent + "if (" + result + " != 0) return " + result + ";");
                case ParameterOrder(index):
                    final result = local();
                    lines.push(indent + "final " + result + " = compareArg" + index + "(" + left + ", " + right + ");");
                    lines.push(indent + "if (" + result + " != 0) return " + result + ";");
                case RecordOrder(record, arguments):
                    final nested = record.source.declaration;
                    final prefix = imports.value(nested.module, "compare" + nested.name);
                    final name = (prefix.length > 0 ? prefix + "." : "") + "compare" + nested.name;
                    final callbacks = [for (index in DartComparisonPlan.requiredArguments(record))
                        DartComparisonPlan.comparatorForType(arguments[index], imports, plan)];
                    final result = local();
                    lines.push(indent + "final " + result + " = " + name + "(" + left + ", " + right
                        + (callbacks.length == 0 ? "" : ", " + callbacks.join(", ")) + ");");
                    lines.push(indent + "if (" + result + " != 0) return " + result + ";");
                case NullBeforePresent(child):
                    // Array indexing and property reads are not promotable in
                    // Dart. Bind each operand once before testing presence.
                    final nullableLeft = local();
                    final nullableRight = local();
                    lines.push(indent + "final " + nullableLeft + " = " + left + ";");
                    lines.push(indent + "final " + nullableRight + " = " + right + ";");
                    lines.push(indent + "if (" + nullableLeft + " == null && " + nullableRight + " != null) return -1;");
                    lines.push(indent + "if (" + nullableLeft + " != null && " + nullableRight + " == null) return 1;");
                    lines.push(indent + "if (" + nullableLeft + " != null && " + nullableRight + " != null) {");
                    emit(child, nullableLeft, nullableRight, indent + "  ");
                    lines.push(indent + "}");
                case Lexicographic(child):
                    final index = local();
                    lines.push(indent + "for (var " + index + " = 0; " + index + " < " + left + ".length && " + index + " < " + right + ".length; " + index + "++) {");
                    emit(child, left + "[" + index + "]", right + "[" + index + "]", indent + "  ");
                    lines.push(indent + "}");
                    final lengthOrder = local();
                    lines.push(indent + "final " + lengthOrder + " = " + left + ".length.compareTo(" + right + ".length);");
                    lines.push(indent + "if (" + lengthOrder + " != 0) return " + lengthOrder + ";");
                case HashMapOrder:
                    lines.push(indent + "if (" + left + ".toString() != " + right + ".toString()) return 1;");
                case MapOrder(key, value):
                    final index = local();
                    lines.push(indent + "for (var " + index + " = 0; " + index + " < " + left + ".size() && " + index + " < " + right + ".size(); " + index + "++) {");
                    emit(key, left + ".keyAt(" + index + ")", right + ".keyAt(" + index + ")", indent + "  ");
                    emit(value, left + ".valueAt(" + index + ")", right + ".valueAt(" + index + ")", indent + "  ");
                    lines.push(indent + "}");
                    final sizeOrder = local();
                    lines.push(indent + "final " + sizeOrder + " = " + left + ".size().compareTo(" + right + ".size());");
                    lines.push(indent + "if (" + sizeOrder + " != 0) return " + sizeOrder + ";");
                case SetOrder(element):
                    final index = local();
                    lines.push(indent + "for (var " + index + " = 0; " + index + " < " + left + ".size() && " + index + " < " + right + ".size(); " + index + "++) {");
                    emit(element, left + ".at(" + index + ")", right + ".at(" + index + ")", indent + "  ");
                    lines.push(indent + "}");
                    final sizeOrder = local();
                    lines.push(indent + "final " + sizeOrder + " = " + left + ".size().compareTo(" + right + ".size());");
                    lines.push(indent + "if (" + sizeOrder + " != 0) return " + sizeOrder + ";");
            }
        }
        for (field in plan.fields) {
            final left = local();
            final right = local();
            lines.push("  final " + left + " = a." + field.field.name + ";");
            lines.push("  final " + right + " = b." + field.field.name + ";");
            emit(field.operation, left, right, "  ");
        }
        lines.push("  return 0;");
        lines.push("}");
        return lines.join("\n");
    }

    public function valueTypeDecl(cls:ClassType, info:ValueTypeInfo, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):String {
        final abs = info.abstractType;
        final ctor = ValueTypeSupport.constructorField(abs);
        final first = ctor == null ? null : ValueTypeSupport.firstArgument(ctor);
        if (first == null)
            Context.error("value type constructor must take its representation", cls.pos);
        final fieldName = valueTypeFieldName(abs, [for (f in funcFields) f.field]);
        representationFields.set(representationKey(abs), fieldName);
        final lines:Array<String> = [
            "extension type " + info.name + "(" + types.of(info.representation) + " " + fieldName + ") {"
        ];
        for (f in funcFields) {
            if (f.field.name == "_new"
                || f.field.name == "toString"
                || (ValueTypeSupport.isInlineHelper(f.field) && ValueTypeSupport.operatorOf(abs, f.field) == null))
                continue;
            final op = ValueTypeSupport.operatorOf(abs, f.field);
            final isOperator = op != null;
            final receiver = ValueTypeSupport.hasReceiver(f.field);
            final start = isOperator ? (switch (op) {
                case Binary(_): 1;
                case Unary(_): f.args.length;
            }) : (receiver ? 1 : 0);
            final retType = DartType.isStdResultType(f.ret) ? switch (Context.follow(f.ret)) {
                case TEnum(_, [ok, _]): ok;
                case _: f.ret;
            } : f.ret;
            final ret = types.of(retType);
            final signature = if (isOperator) {
                switch (op) {
                    case Binary(_): ret + " operator " + dartOperatorName(op) + "(" + info.name + " other)";
                    case Unary(_): ret + " operator " + dartOperatorName(op) + "()";
                }
            } else {
                expr.assignScopedLocalNames(f);
                final args = [
                    for (i in start...f.args.length) {
                        final a = f.args[i];
                        types.of(a.type) + " " + (a.tvar != null ? expr.localName(a.tvar) : a.name);
                    }
                ].join(", ");
                final stat = receiver ? "" : "static ";
                stat + ret + " " + f.field.name + "(" + args + ")";
            };
            lines.push("");
            lines.push("  " + signature + " {");
            for (line in expr.valueTypeFunctionBody(cls, f, fieldName))
                lines.push(line);
            lines.push("  }");
        }
        if (ValueTypeSupport.memberField(abs, "toString") != null) {
            final f = findFunc(funcFields, "toString");
            lines.push("");
            // Dart extension types cannot redeclare Object.toString. The
            // source member is routed to this equivalent value method at
            // call sites while Object.toString remains available to Dart.
            lines.push("  String toStringValue() {");
            for (line in expr.valueTypeFunctionBody(cls, f, fieldName))
                lines.push(line);
            lines.push("  }");
        }
        for (v in varFields) {
            if (!v.isStatic)
                continue;
            final initializer = v.field.expr();
            if (initializer == null)
                Context.error("value type static field must have an initializer", v.field.pos);
            final initText = constValFloatInit(initializer, v.field.type);
            final val = ValueTypeSupport.isBareRepresentationLiteral(initializer, info.representation) ? info.name + "(" + initText + ")" : initText;
            lines.push("");
            lines.push("  static final " + info.name + " " + v.field.name + " = " + val + ";");
        }
        lines.push("}");
        final result = lines.copy();
        if (ctor != null && ValueTypeSupport.constructorThrows(abs)) {
            result.push("");
            result.push(info.name + " " + ValueTypeSupport.constructorName(abs) + "(" + types.of(info.representation) + " " + fieldName + ") {");
            for (line in expr.valueTypeConstructorBody(cls, findFunc(funcFields, "_new")))
                result.push(line);
            result.push("  return " + info.name + "(" + fieldName + ");");
            result.push("}");
        }
        return result.join("\n");
    }

    function findFunc(funcFields:Array<ClassFuncData>, name:String):ClassFuncData {
        return PolicyQueries.findFunc(funcFields, name, "value type member is missing: " + name);
    }

    /**
        The representation field name of a value type on this target. The
        extension type member namespace holds the representation field
        beside the instance methods, so a constructor parameter sharing a
        rendered member name moves to `representation` (suffixed while that
        name also collides). Wrappers without a clash keep the constructor
        parameter name, leaving their output byte-identical.
    **/
    /**
        The representation field name each declaration chose, keyed by the
        abstract's module and name, so a read in another module uses the
        same name the declaration emitted.
    **/
    static final representationFields:Map<String, String> = [];

    static function representationKey(abs:AbstractType):String {
        return abs.module + "|" + abs.name;
    }

    /** The representation field of a marked value type. */
    public static function representationField(abs:AbstractType):String {
        final key = representationKey(abs);
        if (representationFields.exists(key))
            return representationFields.get(key);
        return ValueTypeSupport.representationFieldName(abs);
    }

    public static function valueTypeFieldName(abs:AbstractType, fields:Array<ClassField>):String {
        final ctor = ValueTypeSupport.constructorField(abs);
        final first = ctor == null ? null : ValueTypeSupport.firstArgument(ctor);
        final base = first == null ? "value" : first.name;
        final rendered = renderedValueTypeMemberNames(abs, fields);
        if (rendered.indexOf(base) < 0)
            return base;
        var candidate = "representation";
        var suffix = 0;
        while (rendered.indexOf(candidate) >= 0) {
            suffix++;
            candidate = "representation" + suffix;
        }
        return candidate;
    }

    /**
        Every member name the declaration renders for a value type: the
        members the `continue` filter keeps (operator implementations
        included under their source names) plus `toString`, which the loop
        skips but the `toStringValue` declaration still renders.
    **/
    static function renderedValueTypeMemberNames(abs:AbstractType, fields:Array<ClassField>):Array<String> {
        final out:Array<String> = [];
        for (field in fields) {
            if (field.name == "_new"
                || field.name == "toString"
                || (ValueTypeSupport.isInlineHelper(field) && ValueTypeSupport.operatorOf(abs, field) == null))
                continue;
            out.push(field.name);
        }
        if (ValueTypeSupport.memberField(abs, "toString") != null) {
            out.push("toString");
            out.push("toStringValue");
        }
        return out;
    }

    function dartOperatorName(op:ValueTypeOperator):String {
        return switch (op) {
            case Binary(binary): switch (binary) {
                    case OpAdd: "+";
                    case OpSub: "-";
                    case OpMult: "*";
                    case OpDiv: "/";
                    case OpMod: "%";
                    case OpEq: "==";
                    case OpNotEq: "!=";
                    case OpLt: "<";
                    case OpLte: "<=";
                    case OpGt: ">";
                    case OpGte: ">=";
                    case _: "+";
                };
            case Unary(unary): switch (unary) {
                    case OpNeg: "-";
                    case _: "+";
                };
        };
    }

    /** Whether this module's statics lower as top-level functions of their own library. */
    static function flattenStatics(cls:ClassType):Bool {
        return !RuntimeResidents.isResident(cls.module);
    }

    static function isStaticsOnly(varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):Bool {
        for (v in varFields) {
            if (!v.isStatic) {
                return false;
            }
        }
        for (f in funcFields) {
            if (!f.isStatic) {
                return false;
            }
        }
        return true;
    }

    /** A class whose super chain reaches haxe.Exception is an exception class. */
    static function isException(cls:ClassType):Bool {
        return PolicyQueries.exceptionDepth(cls) >= 1;
    }

    /** The exception base as this library references it. */
    function runtimeBoringException():String {
        final prefix = imports.runtimePrefix();
        return prefix.length > 0 ? prefix + ".BoringException" : "BoringException";
    }

    /** The canonical float-hash runtime helper as this library references it. */
    function runtimeHaxeFloatHashBits():String {
        imports.runtime("haxeFloatHashBits");
        final prefix = imports.runtimePrefix();
        return prefix.length > 0 ? prefix + ".haxeFloatHashBits" : "haxeFloatHashBits";
    }

    function classParamsOf(cls:ClassType):String {
        return cls.params.length > 0 ? "<" + [for (p in cls.params) p.name].join(", ") + ">" : "";
    }

    // ------------------------------------------------------------------
    // Record shape registry
    // ------------------------------------------------------------------

    /**
        Structure signature to the named record typedef of that shape.
        The typer leaves an object literal's own type anonymous even where
        unification matched a named typedef, so nominal lowering matches
        literals against typedefs through this signature.
    **/
    public static final structTypedefs:Map<String, Ref<DefType>> = [];

    /**
        Signature identifying an anonymous structure: its field names and
        types, sorted. Nominal lowering matches object literals against
        typedefs through this signature.
    **/
    public static function structureSignature(anon:Ref<AnonType>):String {
        return PolicyQueries.structureSignature(anon);
    }

    /** Registers one record typedef; two names for one shape would make nominal matching ambiguous. */
    public static function registerStructTypedef(def:Ref<DefType>):Void {
        switch (def.get().type) {
            case TAnonymous(anon):
                final sig = structureSignature(anon);
                final existing = structTypedefs.get(sig);
                if (existing != null && (existing.get().name != def.get().name || existing.get().module != def.get().module)) {
                    Context.error("typedefs " + existing.get().name + " and " + def.get().name + " share one anonymous structure shape", def.get().pos);
                }
                structTypedefs.set(sig, def);
            case _:
        }
    }

    /**
        A marked static final field emits as a constant at library scope, so a
        consumer reads the name itself and never the holder namespace
        (features/10 field form).
    **/
    function topLevelConstDecl(cls:ClassType, module:String, v:ClassVarData):String {
        final field = v.field;
        if (!StaticFieldHelper.isConstValue(field)) {
            Context.error(StaticFunctionMarkers.FIELD_MARKER_ERROR, field.pos);
            return "";
        }
        final init = StaticFieldHelper.validatedInitializer(field, cls);
        if (init == null) {
            Context.error(StaticFunctionMarkers.FIELD_MARKER_ERROR, field.pos);
            return "";
        }
        final name = claimTopLevel(dartMemberName(field), field.pos);
        expr.reserveTopLevelName(name);
        imports.reserveName(name);
        return "const " + name + " = " + constValFloatInit(init, field.type) + ";";
    }

    function varDecl(cls:ClassType, module:String, v:ClassVarData, lateFields:Map<String, Bool>):Array<String> {
        final field = v.field;
        if (v.isStatic && DataTableHelper.isDataTableField(field)) {
            final elems = DataTableHelper.getDataTableElements(field.expr());
            if (elems != null) {
                return ["  static final List<int> "
                    + claimTopLevel(dartMemberName(field), field.pos)
                    + " = ["
                    + renderDataTableElements(elems)
                    + "];"];
            }
        }
        if (v.isStatic && isFunctionType(field.type)) {
            final initializer = field.expr();
            if (initializer == null) {
                Context.error("static function fields require initializers", field.pos);
                return [];
            }
            final name = dartMemberName(field);
            return [
                "  static final " + types.of(field.type) + " " + name + " = " + expr.rawExpression(initializer) + ";"
            ];
        }
        if (v.isStatic) {
            final init = StaticFieldHelper.validatedInitializer(field, cls);
            final name = dartMemberName(field);
            final kw = field.isFinal ? "final " : "";
            final type = StaticFieldHelper.isSelfConstruction(field, cls, init) ? "" : types.of(field.type) + " ";
            return ["  static " + kw + type + name + " = " + expr.rawExpression(init) + ";"];
        }
        // The Haxe typer places instance field defaults in the
        // constructor; the constructor lowering routes those
        // assignments into Dart's initializer list.
        // A `var x(get, never)` field renders no storage; the getter
        // beside the accessor function is the lowering (feature spec 27).
        if (isGetterOnlyProperty(field)) {
            return [];
        }
        // A private field renders under its `_`-prefixed Dart name
        // (feature spec 27). A final Haxe field pins the reference, not
        // the contents: an array field still grows in place (the sorted
        // builders), and a Dart final pins exactly the reference, so the
        // keywords agree. A mutable field names its type; Dart spells
        // mutable without a keyword.
        final name = dartMemberName(field);
        // A field the constructor initializes through a coalescing
        // body site declares late (late final on final fields);
        // definite-assignment analysis accepts no other body shape
        // (feature spec 22).
        final late = lateFields.exists(field.name) ? "late " : "";
        if (field.isFinal) {
            return ["  " + late + "final " + types.of(field.type) + " " + name + ";"];
        }
        return ["  " + late + types.of(field.type) + " " + name + ";"];
    }

    /** Builtin Dart type names a member cannot carry without shadowing
        the type inside its own class body; such members take a Value
        suffix (bool -> boolValue). Shared by the declaration and the
        call-site renderers so the two paths stay consistent. */
    public static final builtinTypeNames:Array<String> = [
        "bool", "int", "double", "num", "String", "List", "Map", "Set", "Object", "dynamic", "Function"
    ];

    /** A member name with builtin Dart type names suffixed to Value. */
    public static function builtinValueName(name:String):String {
        return builtinTypeNames.indexOf(name) >= 0 ? name + "Value" : name;
    }

    // @:allow members use a public Dart name so allowed cross-library references compile.
    // Dart's Object.hashCode is a getter, so a source method with that name
    // must use a distinct Dart member name to avoid a method and getter clash.
    public static function dartMemberName(field:ClassField):String {
        final base = field.name == "hashCode" ? "hashCodeValue" : builtinValueName(field.name);
        return field.isPublic || field.meta.has(":allow") ? base : "_" + base;
    }

    static function isFunctionType(t:Null<Type>):Bool {
        return PolicyQueries.isFunctionType(t);
    }

    /** A `var x(get, never)` field renders no storage on this target (feature spec 27). */
    static function isGetterOnlyProperty(field:ClassField):Bool {
        return PolicyQueries.isGetterOnlyProperty(field);
    }

    /**
        A getter-only property renders as a Dart getter reading the
        standard accessor (feature spec 27). The typer lowers property
        reads to `get_x()` calls, so the getter serves consuming Dart
        code; the accessor's own privacy gives its Dart name.
    **/
    function propertyDecl(cls:ClassType, field:ClassField):Array<String> {
        final accessor = "get_" + field.name;
        var getter = accessor;
        for (f in cls.fields.get()) {
            if (f.name == accessor) {
                getter = f.isPublic ? f.name : "_" + f.name;
                break;
            }
        }
        final name = dartMemberName(field);
        return ["  " + types.of(field.type) + " get " + name + " => " + getter + "();"];
    }

    /**
        The static data table of a flattened statics-only class: a
        top-level constant of the library, otherwise the member shape of
        `varDecl`.
    **/
    function varDeclTopLevel(cls:ClassType, module:String, v:ClassVarData):Array<String> {
        final field = v.field;
        if (v.isStatic && DataTableHelper.isDataTableField(field)) {
            final elems = DataTableHelper.getDataTableElements(field.expr());
            if (elems != null) {
                // Preserve Dart privacy when flattening private table statics.
                return [
                    "final List<int> " + claimTopLevel(dartMemberName(field), field.pos) + " = [" + renderDataTableElements(elems) + "];"
                ];
            }
        }
        if (v.isStatic && isFunctionType(field.type)) {
            final initializer = field.expr();
            if (initializer == null) {
                Context.error("static function fields require initializers", field.pos);
                return [];
            }
            final name = claimTopLevel(dartMemberName(field), field.pos);
            return [
                "final " + types.of(field.type) + " " + name + " = " + constValFloatInit(initializer, field.type) + ";"
            ];
        }
        if (v.isStatic) {
            final init = StaticFieldHelper.validatedInitializer(field, cls);
            final name = dartMemberName(field);
            final kw = field.isFinal ? "final " : "";
            // A mutable static initialized with null (Haxe `var x:T = null`)
            // declares a nullable Dart field; Haxe permits the null even
            // though the declared type is non-nullable, and the field is
            // assigned a real value before any read.
            final nullable = !field.isFinal && init != null && StaticFieldHelper.isNullInitializer(init) && !StaticFieldHelper.isNullableType(field.type);
            final type = StaticFieldHelper.isSelfConstruction(field, cls, init) ? "" : types.of(field.type) + (nullable ? "?" : "") + " ";
            return [kw + type + name + " = " + constValFloatInit(init, field.type) + ";"];
        }
        Context.error("a statics-only class carries data tables and inline constants only", field.pos);
        return [];
    }

    function renderDataTableElements(elems:Array<Int>):String {
        final formatted = [for (x in elems) (x >= 0 && x <= 9) ?Std.string(x):"0x" + StringTools.hex(x).toLowerCase()];
        final chunks:Array<String> = [];
        var i = 0;
        while (i < formatted.length) {
            final end = Std.int(Math.min(i + 8, formatted.length));
            chunks.push("\n    " + formatted.slice(i, end).join(", "));
            i = end;
        }
        return chunks.join(",") + "\n  ";
    }

    /**
        One @:test function (features/19): a top-level function of the
        test module's library. The runner entry that calls it is written in
        main.dart.
    **/
    public function testFuncDecl(cls:ClassType, f:ClassFuncData):Array<String> {
        reserveModuleFlattenedNames();
        for (a in f.args) {
            expr.reserveName(a.name);
        }
        final resultRet = DartType.stdResultParams(f.ret);
        final retTy = resultRet != null ? types.of(resultRet.ok) : "void";
        final head = retTy + " " + claimTopLevel(f.field.name, f.field.pos) + "() {";
        return [head].concat(expr.functionBody(cls, f, 1)).concat(["}"]);
    }

    /**
        One member declaration. A top-level function renders unindented
        without the static keyword (the flattened statics-only form and
        the @:test functions); a class member renders indented with
        `static` on statics.
    **/
    function funcDecl(module:String, cls:ClassType, f:ClassFuncData, topLevel:Bool):Array<String> {
        // Assign the scoped parameter/local names before the signature
        // renders so the parameter list and the body agree on every name
        // (a parameter colliding with a reserved top-level name or an
        // import prefix renders suffixed in both).
        expr.assignScopedLocalNames(f);
        // Haxe types constructors as FMethod(MethNormal) with field name
        // "new"; the name is the constructor marker. Dart initializes
        // fields through the parameter list and the initializer list,
        // and the superinitializer renders last.
        if (f.field.name == "new") {
            for (a in f.args) {
                expr.reserveName(a.name);
            }
            final parts = expr.constructorParts(cls, f);
            final params = constructorParamList(cls, f, parts.formalFields);
            final initializers:Array<String> = parts.fieldInits.copy();
            if (parts.superCall != null) {
                initializers.push(parts.superCall);
            }
            final head = "  " + cls.name + "(" + params + ")" + (initializers.length > 0 ? " : " + initializers.join(", ") : "") + " {";
            return [head].concat(parts.body).concat(["  }"]);
        }
        for (a in f.args) {
            expr.reserveName(a.name);
        }
        // Pre-register signature type imports before assigning scoped local
        // names so parameters colliding with an import prefix rename
        // consistently in both the signature and the body.
        for (a in f.args) {
            types.of(a.type);
        }
        resultReturnType(f.ret);
        expr.assignScopedLocalNames(f);
        final methodParams = collectMethodTypeParams(cls, f);
        final genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
        // A private function renders under its `_`-prefixed Dart name
        // (feature spec 27), member and flattened top-level alike.
        final name = dartMemberName(f.field);
        if (topLevel) {
            claimTopLevel(name, f.field.pos);
            if (name == "main" && f.args.length == 0) {
                // A regular Dart entry receives arguments directly. Store
                // them for std.Process.args in any generated module.
                imports.platformHost();
                return ["void main(List<String> _cliArgs) {", "  platform_host.storeArgs(_cliArgs);"]
                    .concat(expr.functionBody(cls, f, 1)).concat(["}"]);
            }
            final retText = resultReturnType(f.ret);
            final head = '$retText $name$genericStr${paramList(cls, f)} {';
            return [head].concat(expr.functionBody(cls, f, 1)).concat(["}"]);
        }
        final stat = f.isStatic ? "static " : "";
        final retText = resultReturnType(f.ret);
        final head = '  ${stat}$retText $name$genericStr${paramList(cls, f)} {';
        return [head].concat(expr.functionBody(cls, f, 2)).concat(["  }"]);
    }

    function resultReturnType(t:Null<Type>):String {
        final rp = DartType.stdResultParams(t);
        return rp != null ? types.of(rp.ok) : types.of(t);
    }

    function topLevelFuncDecl(module:String, cls:ClassType, f:ClassFuncData):Array<String> {
        return funcDecl(module, cls, f, true);
    }

    /**
        One extension declaration holding every marked extension function
        over the same receiver type in this library. Dart rejects a second
        extension of the same name inside one library, so the grouping is
        mandatory (spec 10). Each entry keeps the class that declared the
        function: scoped local names and the body render against it.
    **/
    function extensionDeclGroup(receiverType:String, entries:Array<{cls:ClassType, f:ClassFuncData}>):Array<String> {
        final lines:Array<String> = ["extension " + dartExtensionName(receiverType) + " on " + receiverType + " {"];
        for (entry in entries) {
            final cls = entry.cls;
            final f = entry.f;
            for (a in f.args) {
                expr.reserveName(a.name);
            }
            // Scoped names must precede the parameter list so a colliding
            // parameter renames in both the signature and the body.
            expr.assignScopedLocalNames(f);
            final methodParams = collectMethodTypeParams(cls, f);
            final genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
            final name = dartMemberName(f.field);
            final head = '  ${resultReturnType(f.ret)} $name$genericStr${paramList(cls, f, 1)} {';
            if (f.args[0].tvar != null) {
                expr.bindLocalName(f.args[0].tvar, "this");
            }
            lines.push(head);
            for (l in expr.functionBody(cls, f, 2)) {
                lines.push(l);
            }
            lines.push("  }");
        }
        lines.push("}");
        return lines;
    }

    /** The signature of one method without body or leading indent. */
    function methodSignature(cls:ClassType, f:ClassFuncData):String {
        final ret = resultReturnType(f.ret);
        return '$ret ${f.field.name}${paramList(cls, f)}';
    }

    /**
        The Dart extension name for one receiver type. Unnamed extensions
        resolve only inside their declaring library, so cross-library
        consumers need a named extension (spec 10). Characters outside
        identifiers drop from the rendered receiver type.
    **/
    function dartExtensionName(receiverType:String):String {
        final safe = new EReg("[^A-Za-z0-9_]", "g").replace(receiverType, "");
        return safe + "Extension";
    }

    /**
        Parameter rendering. Dart's optional positional group is reserved for
        coalescing defaults; constant defaults have already been materialized
        at every call site and remain required parameters.
    **/
    function paramList(cls:ClassType, f:ClassFuncData, start:Int = 0):String {
        // A parameter renders in the optional positional group only when
        // every parameter from it to the end is optional (VNull nullable
        // or VCoalescing). Dart requires optional positionals to be a
        // trailing group, so a required parameter after an optional one
        // forces the whole tail to stay required.
        final required:Array<String> = [];
        final optional:Array<String> = [];
        var optionalStarted = false;
        for (i in start...f.args.length) {
            final a = f.args[i];
            final part = types.of(a.type) + " " + expr.parameterName(a.tvar, a.name);
            if (!optionalStarted && isTrailingOptionalGroup(cls, f, i)) {
                optionalStarted = true;
            }
            if (optionalStarted) {
                optional.push(part);
            } else {
                required.push(part);
            }
        }
        final groups = required.copy();
        if (optional.length > 0) {
            groups.push("[" + optional.join(", ") + "]");
        }
        return "(" + groups.join(", ") + ")";
    }

    /** Whether every parameter from `fromIndex` to the end is optional. */
    function isTrailingOptionalGroup(cls:ClassType, f:ClassFuncData, fromIndex:Int):Bool {
        for (i in fromIndex...f.args.length) {
            if (!DefaultArgExpander.isOptionalDefaultAt(cls, f.field.name, f.args[i].index)) {
                return false;
            }
        }
        return true;
    }

    /** Constructor parameters use the same optional positional group, while
        retaining Dart's initializing-formal spelling for direct assignments. */
    function constructorParamList(cls:ClassType, f:ClassFuncData, formalFields:Map<String, String>):String {
        final required:Array<String> = [];
        final optional:Array<String> = [];
        var optionalStarted = false;
        for (a in f.args) {
            final part = formalFields.exists(a.name) ? "this." + formalFields.get(a.name) : types.of(a.type) + " " + expr.parameterName(a.tvar, a.name);
            if (!optionalStarted && isTrailingOptionalGroup(cls, f, a.index)) {
                optionalStarted = true;
            }
            if (optionalStarted) {
                optional.push(part);
            } else {
                required.push(part);
            }
        }
        final groups = required.copy();
        if (optional.length > 0) {
            groups.push("[" + optional.join(", ") + "]");
        }
        return groups.join(", ");
    }

    /**
        The names of a function's own type parameters, in first-use
        order over the signature. A generic method references its
        parameters as type-parameter classes; the enclosing class owns its
        parameters in the class header.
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

    // ------------------------------------------------------------------
    // Variant enums (features/01)
    // ------------------------------------------------------------------

    /**
        A variant enum lowers to a sealed class with one final subclass
        per construct (docs/specs/stdlib/06-std-modules.md). The subclasses carry
        their payloads as public final fields, and the generated equality
        and hashCode back the construct comparisons the samples run
        (`mode == Mode.Write`) and the pattern switches exhaust over the
        sealed hierarchy with no default arm.
    **/
    public function enumDecl(en:EnumType, options:Array<EnumOptionData>):String {
        final sorted = PolicyQueries.sortedEnumOptions(options);
        final valueEnum = PolicyQueries.isValueEnumOptions(sorted);
        if (valueEnum) {
            final lines = ['enum ${claimTopLevel(en.name, en.pos)} {'];
            for (i in 0...sorted.length) {
                final o = sorted[i];
                lines.push('  ${dartSafeName(lowerFirst(o.name))}("${o.name}")' + (i == sorted.length - 1 ? ";" : ","));
            }
            lines.push("");
            lines.push("  final String label;");
            lines.push('  const ${en.name}(this.label);');
            lines.push("}");
            lines.push("");
            lines.push("int compare" + en.name + "(" + en.name + " a, " + en.name + " b) => a.index.compareTo(b.index);");
            final use = EnumQueryExpander.usage(en);
            if (use != null && use.lookup) {
                final fn = EnumQueryExpander.lowerFirst(en.name) + "OfName";
                lines.push("");
                lines.push('${en.name}? $fn(String name) {');
                for (o in sorted)
                    lines.push('  if (name == "${o.name}") return ${en.name}.${dartSafeName(lowerFirst(o.name))};');
                lines.push("  return null;");
                lines.push("}");
            }
            return lines.join("\n");
        }
        final lines:Array<String> = ["sealed class " + claimTopLevel(en.name, en.pos) + " {"];
        lines.push("}");
        for (o in sorted) {
            lines.push("");
            for (l in constructDecl(en, o)) {
                lines.push(l);
            }
        }
        return lines.join("\n");
    }

    function constructDecl(en:EnumType, o:EnumOptionData):Array<String> {
        final clsName = constructClassName(en.name, o.name);
        final lines:Array<String> = [
            "final class " + claimTopLevel(clsName, o.field.pos) + " extends " + en.name + " {"
        ];
        final payloadArgs = o.args;
        if (payloadArgs.length > 0) {
            for (arg in payloadArgs) {
                lines.push("  final " + types.of(arg.type) + " " + arg.name + ";");
            }
            lines.push("");
            lines.push("  " + clsName + "(" + [for (arg in payloadArgs) "this." + arg.name].join(", ") + ");");
        }
        final comparisons:Array<String> = [];
        for (arg in payloadArgs) {
            comparisons.push("other." + arg.name + " == " + arg.name);
        }
        lines.push("");
        lines.push("  @override");
        lines.push("  bool operator ==(Object other) {");
        lines.push("    if (identical(this, other)) {");
        lines.push("      return true;");
        lines.push("    }");
        lines.push("    return other is " + clsName + (comparisons.length > 0 ? " && " + comparisons.join(" && ") : "") + ";");
        lines.push("  }");
        lines.push("");
        lines.push("  @override");
        lines.push("  int get hashCode {");
        if (payloadArgs.length == 0) {
            lines.push("    return 17;");
        } else {
            lines.push("    var hash = 17;");
            for (arg in payloadArgs) {
                lines.push("    hash = 37 * hash + " + arg.name + ".hashCode;");
            }
            lines.push("    return hash;");
        }
        lines.push("  }");
        lines.push("}");
        return lines;
    }

    /** The generated subclass name of one variant construct. */
    public static function constructClassName(enumName:String, constructName:String):String {
        return enumName + upperFirst(constructName);
    }

    public static function lowerFirst(s:String):String {
        return NameConversion.lowerFirst(s);
    }

    /** Dart reserved words that cannot name an enum member or field. */
    static final dartKeywords:Array<String> = [
        "abstract", "as", "assert", "async", "await", "base", "break", "case", "catch", "class", "const", "continue",
        "covariant", "default", "deferred", "do", "dynamic", "else", "enum", "export", "extends", "extension", "external",
        "factory", "false", "final", "finally", "for", "function", "get", "hide", "if", "implements", "import", "in",
        "interface", "is", "late", "library", "mixin", "new", "null", "on", "operator", "part", "required", "rethrow",
        "return", "sealed", "set", "show", "static", "super", "switch", "sync", "this", "throw", "true", "try", "typedef",
        "var", "void", "when", "while", "with", "yield"
    ];

    /** A Dart identifier safe for enum members and fields: keywords get a
        trailing underscore (the same convention as generated locals). */
    public static function dartSafeName(name:String):String {
        return dartKeywords.indexOf(name) >= 0 ? name + "_" : name;
    }

    // ------------------------------------------------------------------
    // Record typedefs (features/03, features/18)
    // ------------------------------------------------------------------

    public function typedefDecl(def:DefType):String {
        switch (def.type) {
            case TAnonymous(anonRef):
                final fields = PolicyQueries.sortedAnonFields(anonRef);
                final lines:Array<String> = ["class " + claimTopLevel(def.name, def.pos) + " {"];
                for (field in fields) {
                    lines.push("  " + types.of(field.type) + " " + field.name + ";");
                }
                lines.push("");
                lines.push("  " + def.name + "(" + [for (f in fields) "this." + f.name].join(", ") + ");");
                lines.push("");
                lines.push("  @override");
                lines.push("  bool operator ==(Object other) {");
                lines.push("    if (identical(this, other)) {");
                lines.push("      return true;");
                lines.push("    }");
                final comparisons:Array<String> = [];
                for (f in fields) {
                    if (isListType(f.type)) {
                        seqEqualsNeeded = true;
                        comparisons.push("_seqEquals(" + f.name + ", other." + f.name + ")");
                    } else {
                        comparisons.push("other." + f.name + " == " + f.name);
                    }
                }
                lines.push("    return other is " + def.name + (comparisons.length > 0 ? " && " + comparisons.join(" && ") : "") + ";");
                lines.push("  }");
                lines.push("");
                lines.push("  @override");
                lines.push("  int get hashCode {");
                lines.push("    var hash = 17;");
                for (f in fields) {
                    lines.push("    hash = 37 * hash + " + (isListType(f.type) ? "Object.hashAll(" + f.name + ")" : f.name + ".hashCode") + ";");
                }
                lines.push("    return hash;");
                lines.push("  }");
                lines.push("}");
                if (isStructKeyCandidate(fields)) {
                    return lines.join("\n") + "\n\n" + comparatorDecl(def, fields).join("\n");
                }
                return lines.join("\n");
            case _:
                Context.error("typedef alias has no lowering; name the structure instead", def.pos);
                return null;
        }
    }

    static function isListType(t:Type):Bool {
        return switch (t) {
            case TInst(c, _): final cl = c.get(); (cl.pack.length == 0 && cl.name == "Array") || (cl.pack.join(".") == "std" && cl.name == "ReadOnlyArray");
            case TLazy(f): isListType(f());
            case _: false;
        };
    }

    /**
        The private list equality of one library; element equality is the
        elements' own operator. Emitted once per compilation unit by the
        compiler (Dart privates are library-scoped, so per-class emission
        would collide when one module declares several list-field structures).
    **/
    public static function seqEqualsSource():String {
        return [
            "bool _seqEquals(List<dynamic> a, List<dynamic> b) {",
            "  if (a.length != b.length) {",
            "    return false;",
            "  }",
            "  for (var i = 0; i < a.length; i++) {",
            "    final x = a[i];",
            "    final y = b[i];",
            "    if (x is List && y is List) {",
            "      if (!_seqEquals(x, y)) {",
            "        return false;",
            "      }",
            "    } else if (x != y) {",
            "      return false;",
            "    }",
            "  }",
            "  return true;",
            "}"
        ].join("\n");
    }

    /**
        The per-type key comparator stdlib/07 binds into sorted builders
        with structure keys. Integer fields subtract; Bool fields branch;
        String fields compare through native compareTo, which uses
        UTF-16 code-unit order on this target; nested structures
        delegate to their comparator.
    **/
    function comparatorDecl(def:DefType, fields:Array<ClassField>):Array<String> {
        final fnName = claimTopLevel("compare" + def.name, def.pos);
        final lines:Array<String> = ["int " + fnName + "(" + def.name + " a, " + def.name + " b) {"];
        for (f in fields) {
            switch (Context.follow(f.type)) {
                case TAbstract(a, _) if (a.get().name == "Int"):
                    lines.push("  if (a." + f.name + " != b." + f.name + ") {");
                    lines.push("    return a." + f.name + " - b." + f.name + ";");
                    lines.push("  }");
                case TAbstract(a, _) if (a.get().name == "Bool"):
                    lines.push("  if (a." + f.name + " != b." + f.name + ") {");
                    lines.push("    return a." + f.name + " ? 1 : -1;");
                    lines.push("  }");
                case TInst(c, _) if (c.get().name == "String"):
                    lines.push("  if (a." + f.name + " != b." + f.name + ") {");
                    lines.push("    return a." + f.name + ".compareTo(b." + f.name + ");");
                    lines.push("  }");
                case _:
                    switch (f.type) {
                        case TType(innerDef, _):
                            final inner = innerDef.get();
                            final orderName = "order" + upperFirst(f.name);
                            lines.push("  final " + orderName + " = compare" + inner.name + "(a." + f.name + ", b." + f.name + ");");
                            lines.push("  if (" + orderName + " != 0) {");
                            lines.push("    return " + orderName + ";");
                            lines.push("  }");
                        case _:
                    }
            }
        }
        lines.push("  return 0;");
        lines.push("}");
        return lines;
    }

    static function upperFirst(s:String):String {
        return NameConversion.upperFirst(s);
    }

    /** The Dart file stem of a module: `pack.ModuleName` maps to `pack/module_name.dart`. */
    public static function snakeCase(s:String):String {
        final b = new StringBuf();
        for (i in 0...s.length) {
            final c = s.charCodeAt(i);
            if (c >= "A".code && c <= "Z".code) {
                if (i > 0) {
                    b.add("_");
                }
                b.addChar(c + 32);
            } else {
                b.addChar(c);
            }
        }
        return b.toString();
    }

    static function isStructKeyCandidate(fields:Array<ClassField>):Bool {
        return PolicyQueries.isStructKeyCandidate(fields);
    }

    static function isFieldKeyCandidate(t:Type):Bool {
        return PolicyQueries.isFieldKeyCandidate(t);
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    /**
        Claims one top-level name for this library. The flattened
        functions, the generated record and construct classes, and the
        comparators share one namespace per file; the compiler reports a
        collision as a naming error.
    **/
    function claimTopLevel(name:String, pos:haxe.macro.Expr.Position):String {
        if (topLevelNames.exists(name)) {
            Context.error("top-level name " + name + " is claimed twice in " + imports.selfModule, pos);
        }
        topLevelNames.set(name, true);
        return name;
    }
}
#end

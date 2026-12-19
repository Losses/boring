package rustcompiler;

#if (macro || reflaxe_runtime)
import haxe.macro.Context;
import haxe.macro.Type;
import reflaxe.data.ClassFuncData;
import reflaxe.data.ClassVarData;
import reflaxe.data.EnumOptionData;
import EmitSink;
import ValueTypeSupport;
import PolicyQueries;
import TestApplicability;
import SourceComparisonAnalysis;
import ValueTypeSupport.ValueTypeInfo;
import ValueTypeSupport.ValueTypeOperator;

/**
    Declaration lowering for Rust: structs, impl blocks, and enums.
**/
class RustDecl {
    /**
        The hash statement of one nullable-float field. A `match` is the form
        the loop-structure guard allows; `as_ref().map(..)` would need
        functional iteration and closures in generated code, and the derived
        `Hash` bodies
        are generated text like any other. The statement hashes the same
        `Option<u32|u64>` the map form produced, so the distribution is
        unchanged, and it never appears in a const context.
    **/
    static function nullableFloatHash(access:String):String {
        return "{ let __h = match " + access + ".as_ref() { Some(v) => Some("
            + RustType.canonicalFloatHashBits("v", true)
            + "), None => None }; core::hash::Hash::hash(&__h, state) }";
    }

    final imports:RustImports;
    final types:RustType;
    final expr:RustExpr;
    final state:RustEmissionState;

    /**
        Trait methods emitted with a `&mut self` receiver, keyed by method
        name. The static parameter-mutability scan (argIsMutated) consults
        this table: a by-value parameter whose field carries a call to a
        mutating trait method must itself be declared mutable, because the
        receiver field is owned by the parameter binding.
    **/
    public static var mutatingTraitMethods:Map<String, Bool> = new Map();

    /**
        Whether the interface lowers its slot to a shared handle
        (ClassHandleShare). Haxe object references are shared: when a
        caller hands a stateful implementor (a cache, a shaper) to an
        engine through an interface slot, the engine's writes must be
        visible to the caller's later reads. Cloning into the slot breaks
        that. Interfaces annotated @:sharedHandle at their declaration
        lower their interface slots to Rc<RefCell<dyn Trait>>, so the slot
        and the source binding share one object. (ClassHandleShare)
    **/
    public static function isSharedInterface(cls:ClassType):Bool {
        return cls.isInterface && cls.meta.has(":sharedHandle");
    }

    // Method names visited by the current bodyMutatesSelf recursion; breaks
    // self-call cycles when a mutating method transitively calls itself.
    static var mutationVisited:Map<String, Bool> = [];

    public function new(selfModule:String, state:RustEmissionState) {
        this.imports = new RustImports(selfModule, state);
        this.state = state;
        this.types = new RustType(imports, state);
        this.expr = new RustExpr(imports, types, state);
    }

    public function renderImports():String {
        return imports.render();
    }

    public function renderImportsFiltered(body:String):String {
        return imports.renderFiltered(body);
    }

    public function topLevelStatements(e:TypedExpr):String {
        return expr.topLevelStatements(e);
    }

    public function rawExpression(e:TypedExpr):String {
        return expr.rawExpression(e);
    }

    /** Widen an Int const val initializer to Float when the field type is Float. */
    /** UTF-16 unit literal for a const UStr: the single code point below 0x10000
        occupies one unit; a supplementary code point splits into lead and trail surrogates. */
    static function u16ConstLiteral(s:String):String {
        final out:Array<Int> = [];
        for (i in 0...s.length) {
            final code = s.charCodeAt(i);
            if (code >= 0x10000) {
                final c = code - 0x10000;
                out.push(0xD800 + (c >> 10));
                out.push(0xDC00 + (c & 0x3FF));
            } else {
                out.push(code);
            }
        }
        // Route every const UStr literal through the single proven safe
        // constructor in the runtime (UStr::from_slice), so business
        // modules never emit a bare unsafe reinterpretation (unsafe { &*(...) }).
        return "crate::runtime::u_string::UStr::from_slice(&[" + [for (u in out) "0x" + StringTools.hex(u, 4) + "u16"].join(", ") + "])";
    }

    function constValFloatInit(init:TypedExpr, fieldType:Type):String {
        final text = expr.rawExpression(init);
        if (expr.isIntType(expr.emittedType(init)) && expr.isFloatType(fieldType))
            // The Float field is the crate alias slot; rename the
            // generation-time cast so the --features f32 build matches.
            // (FloatSlotAliasCast)
            return expr.floatSlotAliasCast(expr.intToFloatText(text));
        return text;
    }

    public function enumOperand(t:Type, value:String, depth:Int = 0, deref:Bool = false):String {
        // (RustNullOperand) A Null payload is emitted as Option<T> (types.of),
        // but Context.follow unwraps Null<T> to T here, so the bare inner form
        // printed an Option and failed E0277. Haxe EnumText routes a nullable
        // enum argument through Std.string: None reads "null" and Some(v) falls
        // through to the inner operand form (feature spec 31 "null on every
        // target"). Match by reference so an array element / anon field place is
        // borrowed, so no move occurs; both arms render String for one format!
        // operand type.
        switch (t) {
            case TAbstract(a, [inner]) if (a.get().name == "Null"):
                final scrutinee = deref ? value : "&" + value;
                return 'match ' + scrutinee + ' { Some(__o) => format!("{}", ' + enumOperand(inner, "__o", depth, true) + '), None => "null".to_string() }';
            case _:
        }
        return switch (Context.follow(t)) {
            case TInst(c, [element]) if (c.get().name == "Array"):
                imports.require("std::fmt::Write");
                final index = "j" + depth;
                '{\n            let mut out = String::new();\n            out.push(\'[\');\n            let mut ${index} = 0usize;\n            while ${index} < ${value}.len() {\n                if ${index} > 0 { out.push_str(", "); }\n                let _ = write!(out, "{}", ${enumOperand(element, value + "[" + index + "]", depth + 1)});\n                ${index} += 1;\n            }\n            out.push(\']\');\n            out\n        }';
            case TAbstract(a, params) if (a.get().module == "std.ReadOnlyArray"):
                enumOperand(haxe.macro.TypeTools.applyTypeParameters(a.get().type, a.get().params, params), value, depth);
            case TAnonymous(anon):
                final fields = anon.get().fields;
                final formatString = "{{" + [for (f in fields) f.name + "={}"].join(", ") + "}}";
                final values = [
                    for (f in fields)
                        enumOperand(f.type, value + "." + RustImports.toSnakeCase(f.name), depth)
                ];
                'format!("${formatString}",\n            ${values.join(",\n            ")}\n        )';
            case TAbstract(a, _) if (a.get().name == "Int"):
                // A business-module Haxe Int is u32, so a negative payload
                // stored as two's-complement bits prints unsigned under a
                // bare to_string read. Reinterpret through int_text; a
                // resident module already renders i32 and keeps the direct
                // read. The direct field binding is &u32 (deref) while an
                // array element / anon field access is already a u32 value.
                // (RustIntStringSign)
                if (RuntimeResidents.isResident(imports.selfModule))
                    "(" + value + ").to_string()";
                else {
                    state.shimsUsed.set("std.IntText", true);
                    "crate::runtime::int_text::IntText::int_text(" + (deref ? "*" : "") + value + ")";
                }
            case TAbstract(a, _) if (a.get().name == "Float" || a.get().name == "Bool"):
                "(" + value + ").to_string()";
            case TInst(c, _) if (c.get().name == "String"):
                "(" + value + ").clone()";
            // haxe.io.Bytes has no Display (spec 34 labeled form still
            // applies); the growth variants already lean on Debug for
            // payloads without one.
            case TInst(c, _) if (c.get().pack.join(".") == "haxe.io" && c.get().name == "Bytes"):
                'format!("{:?}", ' + value + ')';
            case _:
                "(" + value + ").to_string()";
        };
    }

    // ------------------------------------------------------------------
    // Classes & Structs
    // ------------------------------------------------------------------

    public function classDecl(cls:ClassType, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):String {
        final emittedName = RustImports.emittedTypeName(cls.name);
        if (cls.isInterface) {
            final lines:Array<String> = [];
            final isCloneIface = state.sealedCloneInterfaces.exists(cls.module + "::" + cls.name);
            // Thread-safe interface rule: every trait carries Send and Sync
            // supertraits. Interface values are Box<dyn ...> struct fields,
            // and function values already require Send + Sync
            // (FUNCTION_VALUE_BOUNDS); a closure capturing a struct that
            // holds an interface is only Send when the trait object is.
            // The generated implementors hold owned data and Arcs only, so
            // the bounds hold for every implementor.
            lines.push("pub trait " + emittedName + " {");
            lines.push("    fn __haxe_type_name(&self) -> &'static str;");
            lines.push("    fn as_any(&self) -> &dyn std::any::Any;");
            if (isCloneIface)
                lines.push("    fn clone_box(&self) -> Box<dyn " + emittedName + ">;");
            for (f in funcFields) {
                final paramList = [
                    for (a in f.args)
                        RustImports.toSnakeCase(a.name) + ": " + types.of(a.type, true)
                ].join(", ");
                final shape = state.interfaceMethodShapes.get(RustEmissionState.interfaceMethodKey(cls.module, cls.name, f.field.name));
                final isMutating = shape != null ? shape.isMutating : (!f.isStatic && isMethodMutating(f));
                // The registry itself is pre-populated before rendering
                // (Compiler.hx walks the interfaces after the shapes
                // precompute), so every consumer sees the same verdicts
                // regardless of module order.
                final selfPrefix = f.isStatic ? "" : (isMutating ? "&mut self" : "&self") + (f.args.length > 0 ? ", " : "");
                final isFallible = shape != null ? shape.isFallible : funcIsFallible(f);
                final errOwner = isFallible && shape != null && shape.errorName != null
                    ? {name: shape.errorName, module: shape.errorModule, hasOverflow: false}
                    : (isFallible ? resolveErrorOwner(f, cls) : null);
                if (errOwner != null)
                    imports.requireType(errOwner.module, errOwner.name);
                final rawRetType = methodReturnType(f.ret, f.field.name);
                final errorName = errOwner != null ? errOwner.name : null;
                final retType = isFallible ? 'Result<$rawRetType, $errorName>' : rawRetType;
                final ret = retType == "()" ? "" : " -> " + retType;
                final methodParams = collectMethodTypeParams(f, [for (p in cls.params) p.name]);
                final methodGenericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
                lines.push('    fn ${RustImports.toSnakeCase(f.field.name)}$methodGenericStr($selfPrefix$paramList)$ret;');
            }
            lines.push("}");
            if (isCloneIface) {
                lines.push("");
                lines.push("impl Clone for Box<dyn " + emittedName + "> {");
                lines.push('    fn clone(&self) -> Self {');
                lines.push("        self.clone_box()");
                lines.push("    }");
                lines.push("}");
            }
            // A shared interface keeps the Debug impl for the trait object:
            // Rc<RefCell<dyn X>> is Debug through it, so structs that derive
            // Debug over the shared handle stay printable.
            // (ClassHandleShare)
            final isSharedIface = isSharedInterface(cls);
            if (isCloneIface || isSharedIface) {
                lines.push("");
                lines.push("impl std::fmt::Debug for dyn " + emittedName + " {");
                lines.push("    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
                lines.push('        write!(f, "{}", self.__haxe_type_name())');
                lines.push("    }");
                lines.push("}");
            }
            return lines.join("\n");
        }

        if (isExceptionSubclass(cls)) {
            final payload = payloadEnumOf(funcFields);
            if (payload == null) {
                if (isMessageOnlyException(cls))
                    return messageOnlyExceptionDecl(cls);
                Context.error("exception subclass without a payload enum constructor has no Rust lowering", cls.pos);
                return null;
            }
            return exceptionErrorDecl(cls, payload, funcFields);
        }

        var hasTestMethods = false;
        for (f in funcFields) {
            if (f.field.meta.has(":test")) {
                hasTestMethods = true;
                break;
            }
        }

        if (hasTestMethods) {
            final lines:Array<String> = [];
            var sep = false;
            final sortedFuncs = funcFields.copy();
            sortedFuncs.sort((a, b) -> Reflect.compare(Context.getPosInfos(a.field.pos).min, Context.getPosInfos(b.field.pos).min));
            for (f in sortedFuncs) {
                if (!f.field.meta.has(":test"))
                    continue;
                if (sep)
                    lines.push("");
                sep = true;
                for (l in testFuncDecl(cls, f))
                    lines.push(l);
            }
            return lines.join("\n");
        }

        final extractedFuncs = [for (f in funcFields) if (StaticFunctionMarkers.isMarked(f.field)) f];
        final ordinaryFuncs = [for (f in funcFields) if (!StaticFunctionMarkers.isMarked(f.field)) f];
        // A marked static final leaves its holder namespace: the declaration
        // emits as a constant at module scope under its plain screaming-snake
        // name, which is what the reference site already imports (features/10
        // field form).
        final extractedVars = [for (v in varFields) if (v.isStatic && StaticFunctionMarkers.isTopLevel(v.field)) v];
        final remainingVars = [for (v in varFields) if (!(v.isStatic && StaticFunctionMarkers.isTopLevel(v.field))) v];
        final extractedParts:Array<String> = [];
        for (f in extractedFuncs) {
            extractedParts.push(extractedFuncDecl(cls, f).join("\n"));
        }
        for (v in extractedVars) {
            extractedParts.push(topLevelConstDecl(cls, v));
        }
        if (remainingVars.length == 0 && ordinaryFuncs.length == 0) {
            return extractedParts.join("\n\n");
        }

        final tableLines:Array<String> = [];
        for (v in varFields) {
            if (v.isStatic && DataTableHelper.isDataTableField(v.field)) {
                final elems = DataTableHelper.getDataTableElements(v.field.expr());
                if (elems != null) {
                    tableLines.push(renderRustDataTable(v.field, elems));
                }
            }
        }
        final moduleStaticLines:Array<String> = [];
        for (v in varFields) {
            for (l in moduleStaticVarDecl(cls, v))
                moduleStaticLines.push(l);
        }
        final staticFunctionLines:Array<String> = [];
        for (v in varFields) {
            for (l in staticFunctionDecl(cls, v))
                staticFunctionLines.push(l);
        }
        final prefixLines = tableLines.concat(moduleStaticLines).concat(staticFunctionLines);

        final isStaticClass = isAllStatic(varFields, ordinaryFuncs);
        final lines:Array<String> = [];

        if (isStaticClass) {
            // A class with only statics lowers to a unit struct. Every value
            // of it is a zero-sized constant, so the capture and clone rules
            // that treat a class value as an owned read still apply.
            EmitSink.record("TYPE", cls.pos, "derive(Clone");
            EmitSink.record("TYPE", cls.pos, "pub struct " + emittedName);
            lines.push("#[derive(Clone, Copy)]");
            lines.push("pub struct " + emittedName + ";\n");
            lines.push("impl " + emittedName + " {");
            for (v in varFields) {
                for (l in staticVarDecl(cls, v))
                    lines.push(l);
            }
            var sep = varFields.length > 0 && ordinaryFuncs.length > 0;
            for (f in ordinaryFuncs) {
                if (sep)
                    lines.push("");
                sep = true;
                for (l in staticFuncDecl(cls, f))
                    lines.push(l);
            }
            lines.push("}");
            final prefix = prefixLines.length > 0 ? prefixLines.join("\n") + "\n\n" : "";
            final classPart = prefix + lines.join("\n");
            return extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
        }

        // Instance class
        final borrowedBytes = borrowedByteFields(funcFields);
        final hasLifetime = classHasLifetime(varFields, borrowedBytes);
        if (hasLifetime)
            borrowedByteFieldNames.set(cls.module, [for (name in borrowedBytes.keys()) name]);
        // Generic classes carry their type parameters on the struct and
        // the impl. Every parameter takes a Clone bound on the impl:
        // reads of stored elements clone out of the arrays, and the one
        // source of these classes is the sorted-table resident. A member
        // that formats a parameter for printing goes into a second impl
        // whose parameters also carry Debug, so callers that never print
        // keep the Clone-only bound set.
        final classParams = [for (p in cls.params) p.name];
        final genericList = hasLifetime ? ["'a"].concat(classParams) : classParams;
        final genericStr = genericList.length > 0 ? "<" + genericList.join(", ") + ">" : "";
        final implBoundList = hasLifetime ? ["'a"].concat([for (n in classParams) n + ": Clone"]) : [for (n in classParams) n + ": Clone"];
        final debugBoundList = hasLifetime ? ["'a"].concat([for (n in classParams) n + ": Clone + std::fmt::Debug"]) : [
            for (n in classParams)
                n + ": Clone + std::fmt::Debug"
        ];
        final implGenerics = implBoundList.length > 0 ? "<" + implBoundList.join(", ") + ">" : "";
        final ltParam = genericStr;

        final hasCoalescingClone = true;
        EmitSink.record("TYPE", cls.pos, "derive(");
        if ((state.recordCloneTypes.exists(cls.module + "::" + cls.name) || hasCoalescingClone)
            && !StaticFieldHelper.hasSelfConstructionStatic(cls)
            && !cls.meta.has(":dataClass")
            && cls.module.indexOf("registry.") != 0
            && isAllClone(varFields, cls)
            && classParams.length == 0) {
            lines.push(RustType.isPartialEqTypeFields(varFields) ? "#[derive(Clone, PartialEq)]" : "#[derive(Clone)]");
        } else if (classParams.length == 0
            && !StaticFieldHelper.hasSelfConstructionStatic(cls)
            && !cls.meta.has(":dataClass")
            && cls.module.indexOf("registry.") != 0
            && RustType.isPartialEqTypeFields(varFields)) {
            // A struct that is not Clone-capable can still compare: PartialEq
            // derives independently of Clone (StructEqDerive).
            lines.push("#[derive(PartialEq)]");
        }
        // Call sites clone every non-Copy data-class value. Keep the derive
        // gate aligned with that ownership rule so data classes can satisfy
        // those reads even when their fields are not Copy.
        // Interface-typed fields lower to Box<dyn Trait>, which cannot
        // satisfy Clone; keep the isAllClone gate for every shape so the
        // the derive is emitted only when the lowered fields are cloneable.
        // When every field also implements PartialEq, add that derive so
        // containing structs can derive PartialEq over the data class.
        final isSortedTableResident = RustType.isContentEqSortedTable(cls);
        final isHashManual = RustType.hasDirectFloatField(varFields) && RustType.isHashTypeFieldsWithFloat(varFields);
        if ((StaticFieldHelper.hasSelfConstructionStatic(cls) || cls.meta.has(":dataClass") || classParams.length > 0 || isSortedTableResident)
            && (isAllClone(varFields, cls) || isSortedTableResident)) {
            final isDebug = cls.meta.has(":dataClass") && isAllDebug(varFields, cls);
            final isPartialEq = RustType.isPartialEqTypeFields(varFields);
            final isEq = RustType.isEqTypeFields(varFields);
            final isHash = RustType.isHashTypeFields(varFields);
            final deriveTraits = [];
            if (isDebug) deriveTraits.push("Debug");
            deriveTraits.push("Clone");
            if (isPartialEq) deriveTraits.push("PartialEq");
            if (isEq) deriveTraits.push("Eq");
            if (isHash) deriveTraits.push("Hash");
            lines.push("#[derive(" + deriveTraits.join(", ") + ")]");
        }
        if (cls.module.indexOf("registry.") == 0) {
            lines.push("#[derive(Debug, Clone, PartialEq)]");
        }
        // A type parameter no field type references would leave the Rust
        // declaration unconstrained (E0392). The zero-sized PhantomData
        // marker names the parameter in the struct; its Clone, Debug, and
        // PartialEq impls are unconditional, so the derive above stays legal.
        // (GenericCtorParamMarker)
        final markerParams = unusedMarkerParams(cls);
        EmitSink.record("TYPE", cls.pos, "pub struct " + emittedName);
        lines.push("pub struct " + emittedName + genericStr + " {");
        for (v in varFields) {
            if (v.isStatic)
                continue;
            for (l in instanceVarDecl(cls, v, hasLifetime, borrowedBytes))
                lines.push(l);
        }
        for (p in markerParams)
            lines.push("    __phantom_" + p.toLowerCase() + ": core::marker::PhantomData<" + p + ">,");
        lines.push("}\n");

        if (isHashManual) {
            // A direct Float field needs a manual impl for both Eq and Hash
            // because f32/f64 have no Eq or Hash. (DataClassFloatHash)
            // The Eq marker is sound because the derived PartialEq on the
            // record's float fields is never exposed to NaN.
            final eqBoundList = [for (n in classParams) n + ": Eq"];
            final eqGenericStr = eqBoundList.length > 0 ? "<" + eqBoundList.join(", ") + ">" : "";
            lines.push("impl" + eqGenericStr + " Eq for " + emittedName + genericStr + " {}");
            final hashBoundList = [for (n in classParams) n + ": core::hash::Hash"];
            final hashGenericStr = hashBoundList.length > 0 ? "<" + hashBoundList.join(", ") + ">" : "";
            lines.push("impl" + hashGenericStr + " core::hash::Hash for " + emittedName + genericStr + " {");
            lines.push("    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {");
            for (v in varFields) {
                if (v.isStatic)
                    continue;
                final fname = RustImports.toSnakeCase(v.field.name);
                lines.push("        " + (RustType.isDirectFloatType(v.field.type)
                    ? "core::hash::Hash::hash(&" + RustType.canonicalFloatHashBits("self." + fname, false) + ", state)"
                    : RustType.isNullableFloatType(v.field.type)
                        ? nullableFloatHash("self." + fname)
                        : "self." + fname + ".hash(state)") + ";");
            }
            lines.push("    }");
            lines.push("}");
        }

        if (isSortedTableResident) {
            // The comparator closure keeps the declaration on the Clone-only
            // derive, so content equality is written here (SortedTableContentEq).
            // Comparing the key and value arrays treats two tables with the
            // same entries as equal, the value semantics of spec 07. The
            // comparator is a strategy value and stays out of the
            // comparison.
            final eqBoundList = [for (g in genericList) g == "'a" ? g : g + ": PartialEq"];
            final eqGenericStr = eqBoundList.length > 0 ? "<" + eqBoundList.join(", ") + ">" : "";
            final eqConditions = [
                for (v in varFields)
                    if (!v.isStatic && RustType.isPartialEqType(v.field.type)) "self." + RustImports.toSnakeCase(v.field.name) + " == other." + RustImports.toSnakeCase(v.field.name)
            ];
            lines.push("impl" + eqGenericStr + " PartialEq for " + emittedName + genericStr + " {");
            lines.push("    fn eq(&self, other: &Self) -> bool {");
            lines.push("        " + (eqConditions.length > 0 ? eqConditions.join(" && ") : "true"));
            lines.push("    }");
            lines.push("}");
            // The key-and-value comparison is an equivalence relation when the
            // element types are Eq, so Eq derives from the same bounds. (SortedTableEq)
            final eqEqBoundList = [for (g in genericList) g == "'a" ? g : g + ": Eq"];
            final eqEqGenericStr = eqEqBoundList.length > 0 ? "<" + eqEqBoundList.join(", ") + ">" : "";
            lines.push("impl" + eqEqGenericStr + " Eq for " + emittedName + genericStr + " {}");
            // Content equality hashes the key and value arrays and skips the
            // comparator closure, mirroring the PartialEq above (spec 07 value
            // semantics: equal entries hash equal).
            final hashBoundList = [for (g in genericList) g == "'a" ? g : g + ": core::hash::Hash"];
            final hashGenericStr = hashBoundList.length > 0 ? "<" + hashBoundList.join(", ") + ">" : "";
            final hashConditions = [
                for (v in varFields)
                    if (!v.isStatic && RustType.isHashType(v.field.type)) "self." + RustImports.toSnakeCase(v.field.name) + ".hash(state)"
            ];
            lines.push("impl" + hashGenericStr + " core::hash::Hash for " + emittedName + genericStr + " {");
            lines.push("    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {");
            for (condition in hashConditions)
                lines.push("        " + condition + ";");
            lines.push("    }");
            lines.push("}");
        }

        lines.push("impl" + implGenerics + " " + emittedName + genericStr + " {");
        var sep = false;
        for (v in varFields) {
            if (!v.isStatic)
                continue;
            final declarations = staticVarDecl(cls, v);
            if (declarations.length == 0)
                continue;
            if (sep)
                lines.push("");
            sep = true;
            for (l in declarations)
                lines.push(l);
        }
        final printingMembers:Array<Array<String>> = [];
        final contentComparingMembers:Array<Array<String>> = [];
        for (f in ordinaryFuncs) {
            if (f.isStatic) {
                if (sep)
                    lines.push("");
                sep = true;
                for (l in staticFuncDecl(cls, f))
                    lines.push(l);
            } else {
                state.memberPrintsTypeParam = false;
                // A plain-class method lowers to a shared inner helper (logic on
                // the bare struct) plus a thin concrete delegation that borrows
                // the handle. (InnerHelperArchitecture)
                final isPlainHandleMethod = usesHandleIdentity(cls) && f.field.name != "new";
                final snakeN = RustImports.toSnakeCase(f.field.name);
                final innerName = snakeN + "_inner";
                // A non-interface plain class has no trait impl to share the
                // inner helper with, so the concrete method carries the full
                // body on the handle directly; the inner helper would hold the
                // bare struct and could not pass the handle to cross-class
                // callees that take it. (InnerHelperNeedsInterface)
                // A method whose body needs the whole handle (it forwards
                // "this" to a handle-taking callee, transitively) lowers
                // full-body concrete so the handle stays in scope; it has no
                // inner helper. (EscapingHandleMethod)
                final fk = RustEmissionState.funcKey(cls.module, f.field.name, false);
                final escaping = state.escapingHandleMethods.exists(fk);
                final memberLines = isPlainHandleMethod
                    ? (escaping
                        ? instanceFuncDecl(cls, f, hasLifetime, false, null, null, null, false, null)
                        : (cls.interfaces.length > 0
                            ? instanceFuncDecl(cls, f, hasLifetime, true, null, null, innerName, true)
                                .concat(instanceFuncDecl(cls, f, hasLifetime, false, null, null, null, false, innerName))
                            : instanceFuncDecl(cls, f, hasLifetime, false, null, null, null, false, null)))
                    : instanceFuncDecl(cls, f, hasLifetime);
                if (state.memberPrintsTypeParam) {
                    printingMembers.push(memberLines);
                } else if (isSortedTableContentEquals(cls, f)) {
                    contentComparingMembers.push(memberLines);
                } else {
                    if (sep)
                        lines.push("");
                    sep = true;
                    for (l in memberLines)
                        lines.push(l);
                }
            }
        }
        lines.push("}");

        if (printingMembers.length > 0) {
            final debugGenerics = debugBoundList.length > 0 ? "<" + debugBoundList.join(", ") + ">" : "";
            lines.push("\nimpl" + debugGenerics + " " + cls.name + genericStr + " {");
            var debugSep = false;
            for (memberLines in printingMembers) {
                if (debugSep)
                    lines.push("");
                debugSep = true;
                for (l in memberLines)
                    lines.push(l);
            }
            lines.push("}");
        }

        if (contentComparingMembers.length > 0) {
            final eqBoundList = hasLifetime
                ? ["'a"].concat([for (n in classParams) n + ": Clone + PartialEq"])
                : [for (n in classParams) n + ": Clone + PartialEq"];
            final eqGenerics = eqBoundList.length > 0 ? "<" + eqBoundList.join(", ") + ">" : "";
            lines.push("\nimpl" + eqGenerics + " " + emittedName + genericStr + " {");
            var eqSep = false;
            for (memberLines in contentComparingMembers) {
                if (eqSep)
                    lines.push("");
                eqSep = true;
                for (l in memberLines)
                    lines.push(l);
            }
            lines.push("}");
        }

        for (iface in cls.interfaces) {
            final ifaceCls = iface.t.get();
            // A cross-module interface needs its trait import recorded
            // here, exactly like a field-type reference does; a
            // same-module interface needs no import.
            imports.requireType(ifaceCls.module, ifaceCls.name);
            // A gated shared-interface implementor does not implement the
            // trait on the bare struct at all: its escaping bodies need the
            // handle, which a bare trait-object receiver cannot recover.
            // The slot-side companion is the adapter struct, whose methods
            // delegate on the stored handle. (TraitIdentityAdapter)
            // P-4a decides by the identity-sensitive body alone: every
            // interface a gated class implements gets its impl on the
            // adapter, whether or not the interface is @:sharedHandle.
            if (isTraitAdapterClass(cls)) {
                for (l in handleAdapterTraitImpl(cls, ifaceCls, ordinaryFuncs, implGenerics, genericStr))
                    lines.push(l);
                continue;
            }
            final ifaceCloneable = state.sealedCloneInterfaces.exists(ifaceCls.module + "::" + ifaceCls.name);
            lines.push("\nimpl" + implGenerics + " " + ifaceCls.name + " for " + cls.name + genericStr + " {");
            lines.push('    fn __haxe_type_name(&self) -> &\'static str {');
            lines.push('        "${cls.module}.${cls.name}"');
            lines.push("    }");
            lines.push('    fn as_any(&self) -> &dyn std::any::Any {');
            lines.push("        self");
            lines.push("    }");
            var ifaceSep = false;
            if (ifaceCloneable) {
                lines.push('    fn clone_box(&self) -> Box<dyn ${ifaceCls.name}> {');
                lines.push('        Box::new(self.clone())');
                lines.push("    }");
                ifaceSep = true;
            }
            for (f in ordinaryFuncs) {
                if (f.field.name == "new")
                    continue;
                var inIface = false;
                for (ifField in ifaceCls.fields.get()) {
                    if (ifField.name == f.field.name) {
                        inIface = true;
                        break;
                    }
                }
                if (!inIface)
                    for (ifField in ifaceCls.statics.get()) {
                        if (ifField.name == f.field.name) {
                            inIface = true;
                            break;
                        }
                    }
                if (inIface) {
                    if (ifaceSep)
                        lines.push("");
                    ifaceSep = true;
                    if (usesHandleIdentity(cls)) {
                        final snakeI = RustImports.toSnakeCase(f.field.name);
                        for (l in instanceFuncDecl(cls, f, hasLifetime, true, ifaceCls.module, ifaceCls.name, null, false, snakeI + "_inner"))
                            lines.push(l);
                    } else {
                        for (l in instanceFuncDecl(cls, f, hasLifetime, true, ifaceCls.module, ifaceCls.name))
                            lines.push(l);
                    }
                }
            }
            lines.push("}");
        }

        final classPart = prefixLines.length > 0 ? prefixLines.join("\n\n") + "\n\n" + lines.join("\n") : lines.join("\n");
        final result = extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
        final comparator = cls.meta.has(":dataClass") ? sortedComparisonPlan(cls) : null;
        return comparator == null ? result : result + "\n\n" + dataClassComparator(cls, comparator);
    }

    function sortedComparisonPlan(cls:ClassType):Null<SourceRecordComparisonPlan> {
        final declaration = SourceComparisonAnalysis.declarationReference(cls);
        final admitted = SourceComparisonAnalysis.admit(declaration,
            [for (parameter in cls.params) parameter.t], SortedKey);
        switch (admitted) {
            case SourceAdmissionAdmitted(_):
            case SourceAdmissionRejected(_, _, _): return null;
            case SourceAdmissionIncomplete(reason, site, _):
                Context.error("Rust sorted comparator admission incomplete at " + Std.string(site) + ": " + Std.string(reason), cls.pos);
                return null;
        }
        return switch (SourceComparisonAnalysis.comparisonPlan(
            SourceComparisonAnalysis.analyzeRecordSchema(declaration, false), SortedKey)) {
            case ComparisonPlanReady(plan): rustComparatorAvailable(plan, []) ? plan : null;
            case ComparisonPlanFailed(_, _, _): null;
            case ComparisonPlanUnresolved(path, reason):
                Context.error("Rust sorted comparator analysis incomplete at " + path + ": " + reason, cls.pos);
                null;
        };
    }

    /** Keep target operation support separate from source admission. */
    function rustComparatorAvailable(plan:SourceRecordComparisonPlan, visited:Array<SourceRecordComparisonPlan>):Bool {
        if (visited.indexOf(plan) >= 0)
            return true;
        visited.push(plan);
        function available(operation:SourceComparisonOperation):Bool {
            return switch (operation) {
                case FloatOrder | BooleanOrder: false;
                case RecordOrder(nested, _): rustComparatorAvailable(nested, visited);
                case NullBeforePresent(child) | Lexicographic(child): available(child);
                case MapOrder(key, value): available(key) && available(value);
                case SetOrder(element): available(element);
                case HashMapOrder: false;
                case _: true;
            };
        }
        for (field in plan.fields)
            if (!available(field.operation))
                return false;
        return true;
    }

    function dataClassComparator(cls:ClassType, plan:SourceRecordComparisonPlan):String {
        imports.requireType("runtime.SortedTable", "SortedTable");
        final lines:Array<String> = [];
        final helperPrefix = RustImports.toSnakeCase(cls.name);
        final parameterTrait = "CompareParameter" + cls.name;
        var helperIndex = 0;
        function operationText(operation:SourceComparisonOperation, left:String, right:String):String {
            return switch (operation) {
                case IntegerOrder:
                    cmpToI32(signedI32("*(" + left + ")") + ".cmp(&" + signedI32("*(" + right + ")") + ")");
                case BooleanOrder:
                    cmpToI32("(" + left + ").cmp(" + right + ")");
                case Utf16StringOrder:
                    "SortedTable::sorted_table_compare_strings((" + left + ").as_ustr(), (" + right + ").as_ustr())";
                case ParameterOrder(index):
                    final parameter = cls.params[index].name;
                    '<$parameter as $parameterTrait>::compare_order($left, $right)';
                case FloatOrder:
                    Context.error("Rust sorted comparator received an unsupported source operation", cls.pos);
                    "0";
                case EnumOrdinalOrder(declaration, _, constructors):
                    final name = helperPrefix + "_order_" + helperIndex++;
                    final arms = [for (constructor in constructors)
                        '        ${declaration.name}::${RustImports.toUpperCamelCase(constructor.name)}'
                        + (enumHasPayload(constructor) ? ' { .. }' : '') + ' => ${constructor.index},'];
                    lines.push('fn $name(v: &${declaration.name}) -> i32 {\n    match v {\n'
                        + arms.join("\n") + '\n    }\n}');
                    cmpToI32('$name($left).cmp(&$name($right))');
                case RecordOrder(record, _):
                    final nested = record.source.declaration;
                    if (nested.module != imports.selfModule)
                        imports.require(RustSymbols.path(nested.module, "compare_" + RustImports.toSnakeCase(nested.name), imports.selfModule));
                    'compare_${RustImports.toSnakeCase(nested.name)}($left, $right)';
                case NullBeforePresent(child):
                    'match ($left, $right) { (None, None) => 0, (None, Some(_)) => -1, '
                        + '(Some(_), None) => 1, (Some(av), Some(bv)) => '
                        + operationText(child, "av", "bv") + ' }';
                case Lexicographic(child):
                    '{ let mut cmp = 0; for (av, bv) in (' + left + ').iter().zip((' + right
                        + ').iter()) { cmp = ' + operationText(child, "av", "bv")
                        + '; if cmp != 0 { break; } } if cmp == 0 { cmp = '
                        + cmpToI32('(' + left + ').len().cmp(&(' + right + ').len())') + '; } cmp }';
                case HashMapOrder:
                    Context.error("Rust sorted comparator received an unsupported hash map operation", cls.pos);
                    "0";
                case MapOrder(key, value):
                    '{ let mut cmp = 0; for i in 0..(' + left + ').size() { cmp = '
                        + operationText(key, '&(' + left + ').key_at(i)', '&(' + right + ').key_at(i)')
                        + '; if cmp != 0 { break; } cmp = '
                        + operationText(value, '&(' + left + ').value_at(i)', '&(' + right + ').value_at(i)')
                        + '; if cmp != 0 { break; } } if cmp == 0 { cmp = '
                        + cmpToI32('(' + left + ').size().cmp(&(' + right + ').size())') + '; } cmp }';
                case SetOrder(element):
                    '{ let mut cmp = 0; for i in 0..(' + left + ').size() { cmp = '
                        + operationText(element, '&(' + left + ').at(i)', '&(' + right + ').at(i)')
                        + '; if cmp != 0 { break; } } if cmp == 0 { cmp = '
                        + cmpToI32('(' + left + ').size().cmp(&(' + right + ').size())') + '; } cmp }';
            };
        }
        // A field whose nested record is generic instantiates the nested
        // comparator with the outer parameter as an actual argument. The
        // nested function carries its own parameter trait bound, so the
        // outer parameter lists the nested trait bound beside its own.
        // A parameter lists its own trait bound only when the plan compares
        // the parameter value directly; an unused parameter carries no
        // comparison obligation and takes no bound.
        final extraBounds:Map<String, Array<String>> = new Map();
        final directSlots:Array<Int> = [];
        function addBound(parameterName:String, bound:String):Void {
            if (!extraBounds.exists(parameterName))
                extraBounds.set(parameterName, []);
            final list = extraBounds.get(parameterName);
            if (list.indexOf(bound) < 0)
                list.push(bound);
        }
        if (cls.params.length > 0) {
            final ownKeys = [for (parameter in cls.params)
                SourceComparisonAnalysis.parameterIdentity(parameter.t)];
            function collectOperations(operation:SourceComparisonOperation):Void {
                switch (operation) {
                    case ParameterOrder(slot):
                        if (directSlots.indexOf(slot) < 0)
                            directSlots.push(slot);
                    case RecordOrder(record, arguments):
                        final nested = record.source.declaration;
                        if (nested.params.length == 0)
                            return;
                        for (index in 0...nested.params.length) {
                            if (index >= arguments.length)
                                continue;
                            final actualKey = SourceComparisonAnalysis.parameterIdentity(arguments[index]);
                            if (actualKey != null) {
                                final slot = ownKeys.indexOf(actualKey);
                                if (slot >= 0)
                                    addBound(cls.params[slot].name, "CompareParameter" + nested.name);
                            }
                        }
                    case NullBeforePresent(child) | Lexicographic(child):
                        collectOperations(child);
                    case MapOrder(key, value):
                        collectOperations(key);
                        collectOperations(value);
                    case SetOrder(element):
                        collectOperations(element);
                    case _:
                }
            }
            for (field in plan.fields)
                collectOperations(field.operation);
        }
        if (cls.params.length > 0 && directSlots.length > 0) {
            imports.requireType("runtime.UString", "UString");
            lines.push('pub trait $parameterTrait { fn compare_order(a: &Self, b: &Self) -> i32; }'
                + '\nimpl $parameterTrait for u32 { fn compare_order(a: &Self, b: &Self) -> i32 { '
                + cmpToI32(signedI32("*a") + ".cmp(&" + signedI32("*b") + ")") + ' } }'
                + '\nimpl $parameterTrait for UString { fn compare_order(a: &Self, b: &Self) -> i32 { '
                + 'SortedTable::sorted_table_compare_strings(a.as_ustr(), b.as_ustr()) } }');
        }
        function parameterBoundText(slot:Int):String {
            final name = cls.params[slot].name;
            final bounds:Array<String> = [];
            if (directSlots.indexOf(slot) >= 0)
                bounds.push(parameterTrait);
            if (extraBounds.exists(name))
                for (bound in extraBounds.get(name))
                    bounds.push(bound);
            return bounds.length == 0 ? "" : ": " + bounds.join(" + ");
        }
        final generic = cls.params.length == 0 ? "" : "<" + [for (index in 0...cls.params.length)
            cls.params[index].name + parameterBoundText(index)].join(", ") + ">";
        final applied = cls.params.length == 0 ? "" : "<" + [for (parameter in cls.params) parameter.name].join(", ") + ">";
        final body = ['pub fn compare_${helperPrefix}$generic(a: &${cls.name}$applied, b: &${cls.name}$applied) -> i32 {'];
        for (field in plan.fields) {
            final name = RustImports.toSnakeCase(field.field.name);
            final comparison = operationText(field.operation, "&a." + name, "&b." + name);
            body.push('    let cmp_$name = $comparison;');
            body.push('    if cmp_$name != 0 { return cmp_$name; }');
        }
        body.push("    0");
        body.push("}");
        lines.push(body.join("\n"));
        return lines.join("\n\n");
    }

    function enumHasPayload(ef:haxe.macro.Type.EnumField):Bool {
        return switch (ef.type) {
            case TFun(args, _): args.length > 0;
            case _: false;
        };
    }

    /** An `Ordering` expression to the i32 trichotomy the comparators carry. */
    static function cmpToI32(cmpExpr:String):String {
        return "match " + cmpExpr + " { core::cmp::Ordering::Less => -1, core::cmp::Ordering::Equal => 0, core::cmp::Ordering::Greater => 1 }";
    }

    // Reinterpret same-width integer storage into the signed i32 domain by
    // byte copy, never by an as cast: u32 business storage and i32 resident
    // storage both render the identical bits, so the comparator orders the
    // source signed value (Haxe Int is signed 32-bit) without changing the
    // stored width or reusing the existing conversion helper.
    static function signedI32(expr:String):String {
        return "i32::from_ne_bytes((" + expr + ").to_ne_bytes())";
    }

    public function valueTypeDecl(cls:ClassType, info:ValueTypeInfo, varFields:Array<ClassVarData>, funcFields:Array<ClassFuncData>):String {
        final abs = info.abstractType;
        final ctor = ValueTypeSupport.constructorField(abs);
        final ctorData = findFunc(funcFields, "_new");
        final representation = types.of(info.representation, false);
        final derives = ValueTypeSupport.isFloatRepresentation(abs) ? "Debug, Clone, PartialEq" : "Debug, Clone, PartialEq, Eq, Hash";
        final lines:Array<String> = [
            "#[derive(" + derives + ")]",
            "pub struct " + info.name + "(pub " + representation + ");",
            "",
            "impl " + info.name + " {"
        ];
        final hasCtorThrow = ctor != null && ValueTypeSupport.constructorThrows(abs);
        var ctorError:Null<{name:String, module:String, hasOverflow:Bool}> = null;
        if (hasCtorThrow)
            ctorError = resolveErrorOwner(ctorData, cls);
        if (hasCtorThrow && ctorError != null)
            imports.requireType(ctorError.module, ctorError.name);
        final ctorArgType = isStringRepresentation(info.representation) ? "&UStr" : representation;
        lines.push("    pub fn new(value: "
            + ctorArgType
            + ")"
            + (hasCtorThrow ? " -> Result<Self, " + ctorError.name + ">" : " -> Self")
            + " {");
        if (hasCtorThrow) {
            expr.setFallible(true, ctorError.name, ctorError.hasOverflow ? state.overflowVariant : null, ctorError.module);
            for (line in expr.valueTypeConstructorBody(cls, ctorData))
                lines.push("    " + line);
        }
        final ctorValue = isStringRepresentation(info.representation) ? "value.to_ustring()" : "value";
        lines.push("        " + (hasCtorThrow ? "return Ok(Self(" + ctorValue + "));" : "return Self(" + ctorValue + ");"));
        lines.push("    }");

        for (f in funcFields) {
            if (f.field.name == "_new"
                || f.field.name == "toString"
                || ValueTypeSupport.operatorOf(abs, f.field) != null
                || ValueTypeSupport.isInlineHelper(f.field))
                continue;
            final receiver = ValueTypeSupport.hasReceiver(f.field);
            final start = receiver ? 1 : 0;
            final isFallible = funcIsFallible(f);
            final errOwner = isFallible ? resolveErrorOwner(f, cls) : null;
            if (isFallible && errOwner != null)
                imports.requireType(errOwner.module, errOwner.name);
            expr.setFallible(isFallible, errOwner != null ? errOwner.name : null, errOwner != null
                && errOwner.hasOverflow ? state.overflowVariant : null, errOwner != null ? errOwner.module : null);
            final rawRet = types.of(f.ret, false);
            final ret = isFallible ? " -> Result<" + rawRet + ", " + errOwner.name + ">" : (rawRet == "()" ? "" : " -> " + rawRet);
            final args = [
                for (i in start...f.args.length) {
                    final a = f.args[i];
                    RustImports.toSnakeCase(a.name) + ": " + types.of(a.type, true);
                }
            ].join(", ");
            final allArgs = receiver ? (args.length > 0 ? "&self, " + args : "&self") : args;
            // @:allow members use crate visibility so allowed cross-module references compile.
            final vis = f.field.isPublic ? "pub " : (f.field.meta.has(":allow") ? "pub " : "");
            lines.push("");
            lines.push("    " + vis + "fn " + RustImports.toSnakeCase(f.field.name) + "(" + allArgs + ")" + ret + " {");
            final receiverName = isStringRepresentation(info.representation) && f.field.name == "toString" ? "self.0.clone()" : "self.0";
            for (line in expr.valueTypeFunctionBody(cls, f, receiverName))
                lines.push("    " + line);
            lines.push("    }");
        }

        if (ValueTypeSupport.memberField(abs, "toString") != null) {
            final f = findFunc(funcFields, "toString");
            lines.push("");
            imports.requireType("runtime.UString", "UString");
            lines.push("    fn to_string(&self) -> UString {");
            expr.setFallible(false);
            for (line in expr.valueTypeFunctionBody(cls, f, isStringRepresentation(info.representation) ? "self.0.clone()" : "self.0"))
                lines.push("    " + line);
            lines.push("    }");
        }

        for (v in varFields) {
            if (!v.isStatic)
                continue;
            final initializer = v.field.expr();
            if (initializer == null)
                Context.error("value type static field must have an initializer", v.field.pos);
            final initText = constValFloatInit(initializer, v.field.type);
            final val = ValueTypeSupport.isBareRepresentationLiteral(initializer, info.representation) ? info.name + "(" + initText + ")" : initText;
            final isConst = valueTypeStaticIsConst(v.field);
            final staticName = isConst ? RustImports.toScreamingSnakeCase(v.field.name) : RustImports.toSnakeCase(v.field.name);
            lines.push("");
            if (isConst) {
                lines.push("    pub const " + staticName + ": " + info.name + " = " + val + ";");
            } else {
                // Non-constant value-type members use a function because Rust
                // does not permit associated statics in an impl block.
                lines.push("    pub fn " + staticName + "() -> " + info.name + " { " + val + " }");
            }
        }
        lines.push("}");

        for (f in funcFields) {
            final op = ValueTypeSupport.operatorOf(abs, f.field);
            if (op == null)
                continue;
            final trait = rustTraitName(op);
            final method = rustTraitMethod(op);
            lines.push("");
            lines.push("impl std::ops::" + trait + " for " + info.name + " {");
            lines.push("    type Output = " + info.name + ";");
            final args = switch (op) {
                case Binary(_): "self, rhs: " + info.name;
                case Unary(_): "self";
            };
            lines.push("    fn " + method + "(" + args + ") -> " + info.name + " {");
            expr.setFallible(false);
            for (line in expr.valueTypeFunctionBody(cls, f, "self.0"))
                lines.push("    " + line);
            lines.push("    }");
            lines.push("}");
        }

        lines.push("");
        lines.push("impl std::fmt::Display for " + info.name + " {");
        lines.push("    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
        if (ValueTypeSupport.memberField(abs, "toString") != null)
            lines.push("        write!(formatter, \"{}\", self.to_string())");
        else
            lines.push("        write!(formatter, \"{}\", self.0)");
        lines.push("    }");
        lines.push("}");
        return lines.join("\n");
    }

    /** Value-type constructed statics are accessors, even when final. This keeps
        associated-member calls aligned with the emitted declaration. */
    function valueTypeStaticIsConst(field:ClassField):Bool {
        return StaticFieldHelper.isConstValue(field) && !StaticFieldHelper.isConstruction(field.expr());
    }

    function findFunc(funcFields:Array<ClassFuncData>, name:String):ClassFuncData {
        return PolicyQueries.findFunc(funcFields, name, "value type member is missing: " + name);
    }

    function isStringRepresentation(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().name == "String";
            case _: false;
        };
    }

    function rustTraitName(op:ValueTypeOperator):String {
        return switch (op) {
            case Binary(binary): switch (binary) {
                    case OpAdd: "Add";
                    case OpSub: "Sub";
                    case OpMult: "Mul";
                    case OpDiv: "Div";
                    case OpMod: "Rem";
                    case _: "Add";
                };
            case Unary(unary): switch (unary) {
                    case OpNeg: "Neg";
                    case _: "Neg";
                };
        };
    }

    function rustTraitMethod(op:ValueTypeOperator):String {
        return switch (op) {
            case Binary(binary): switch (binary) {
                    case OpAdd: "add";
                    case OpSub: "sub";
                    case OpMult: "mul";
                    case OpDiv: "div";
                    case OpMod: "rem";
                    case _: "add";
                };
            case Unary(unary): switch (unary) {
                    case OpNeg: "neg";
                    case _: "neg";
                };
        };
    }

    public static function isExceptionSubclass(cls:ClassType):Bool {
        if (cls.superClass == null) {
            return false;
        }
        var parent = cls.superClass.t.get();
        while (parent != null) {
            if (parent.pack.join(".") == "haxe" && parent.name == "Exception")
                return true;
            parent = parent.superClass == null ? null : parent.superClass.t.get();
        }
        return false;
    }

    public static function isMessageOnlyException(cls:ClassType):Bool {
        if (!isExceptionSubclass(cls) || cls.constructor == null)
            return false;
        return switch (Context.follow(cls.constructor.get().type)) {
            case TFun(args, _) if (args.length == 1):
                switch (Context.follow(args[0].t)) {
                    case TInst(c, _): c.get().name == "String";
                    case _: false;
                }
            case _: false;
        };
    }

    function messageOnlyExceptionDecl(cls:ClassType):String {
        final name = RustImports.emittedTypeName(cls.name);
        return ["#[derive(Debug, Clone, PartialEq, Eq, Hash)]", "pub struct " + name + " {", "    pub message: String,", "}",
            "impl " + name + " {", "    pub fn new(message: &str) -> Self {", "        Self { message: message.to_string() }", "    }", "}",
            "impl std::fmt::Display for " + name + " {", "    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {", "        write!(formatter, \"{}\", self.message)", "    }", "}",
            "impl std::error::Error for " + name + " {}"].join("\n");
    }

    public static function structureSignature(anon:Ref<AnonType>):String {
        return PolicyQueries.structureSignature(anon);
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

    function exceptionErrorDecl(cls:ClassType, payload:EnumType, funcFields:Array<ClassFuncData>):String {
        final enumName = payload.name;
        final options = [for (_ => ef in payload.constructs) ef];
        options.sort((a, b) -> Reflect.compare(a.index, b.index));

        final messageFunc = findMessageFunc(cls, funcFields, payload);
        if (messageFunc == null || messageFunc.expr == null) {
            Context.error("exception class carries no message function for its payload enum", cls.pos);
            return null;
        }
        final messages = new Map<String, {format:String, args:Array<String>}>();
        collectMessageCases(messageFunc.expr, options, messages);

        final lines = ["#[derive(Debug, Clone, PartialEq)]", "pub enum " + enumName + " {"];
        for (o in options) {
            final args = enumFieldParams(o);
            if (args.length == 0) {
                lines.push("    " + RustImports.toUpperCamelCase(o.name) + ",");
            } else {
                final params = [
                    for (arg in args)
                        RustImports.toSnakeCase(arg.name) + ": " + fieldType(arg.type, arg.name)
                ].join(", ");
                lines.push("    " + RustImports.toUpperCamelCase(o.name) + " { " + params + " },");
            }
        }
        // Fault conversions registered while lowering fallible callees grow
        // wrapping variants here too: the union payload the variant carries
        // keeps propagating through a message function it does not declare.
        final growth = state.enumGrowthFor(enumName, payload.module);
        if (growth != null)
            for (item in growth)
                lines.push("    " + item.variant + "(Box<" + item.calleePath + ">),");
        lines.push("}\n");

        // Display impl
        lines.push("impl std::fmt::Display for " + enumName + " {");
        lines.push("    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
        lines.push("        match self {");
        for (o in options) {
            final message = messages.get(o.name);
            final args = enumFieldParams(o);
            final format = message != null ? message.format : exceptionFallbackFormat(args);
            final formatArgs = message != null ? message.args : [for (arg in args) RustImports.toSnakeCase(arg.name)];
            if (args.length == 0) {
                lines.push('            ${enumName}::${RustImports.toUpperCamelCase(o.name)} => write!(formatter, ${format}),');
            } else {
                // Bind only the fields the message reads; `..` covers the
                // rest so a variant field it omits (Unavailable has no
                // nativeDetail) is not an unused binding.
                final fieldNames = [for (arg in args) RustImports.toSnakeCase(arg.name)];
                final referenced = new Map<String, Bool>();
                for (a in formatArgs)
                    referenced.set(a, true);
                final bound = [for (n in fieldNames) if (referenced.exists(n)) n];
                final pattern = bound.length == fieldNames.length
                    ? bound.join(", ")
                    : (bound.length == 0 ? ".." : bound.join(", ") + ", ..");
                lines.push('            ${enumName}::${RustImports.toUpperCamelCase(o.name)} { ${pattern} } => {');
                final call = formatArgs.length == 0 ? 'write!(formatter, ${format})' : 'write!(formatter, ${format}, ${formatArgs.join(", ")})';
                lines.push('                ' + call);
                lines.push("            }");
            }
        }
        if (growth != null)
            for (item in growth)
                lines.push("            " + enumName + "::" + item.variant + "(inner) => write!(formatter, \"{:?}\", inner),");
        lines.push("        }");
        lines.push("    }");
        lines.push("}\n");

        // Error impl
        lines.push("impl std::error::Error for " + enumName + " {}");

        // The canonical std.Fs host failure converts into the Haxe-facing
        // identity in the module that declares std.FsException: the Rust
        // runtime owns the host classification, this side owns the normalized
        // kind a catch clause reads, and `?` then carries the failure value
        // with no panic (docs/specs/stdlib/17-platform-modules.md).
        if (cls.module == "std.FsException") {
            state.shimsUsed.set("std.Fs", true);
            final runtimePackage = RuntimeConfig.requireImportName("std.Fs");
            final hostError = runtimePackage + "::fs::FsError";
            final hostKind = runtimePackage + "::fs::FsErrorKind";
            final kinds = ["NotFound", "PermissionDenied", "NotDirectory", "IsDirectory", "AlreadyExists", "InvalidInput", "Unavailable", "Other"];
            lines.push("");
            lines.push("impl From<" + hostError + "> for " + enumName + " {");
            lines.push("    fn from(error: " + hostError + ") -> Self {");
            lines.push("        match error.kind {");
            for (kind in kinds) {
                final option = optionNamed(options, kind);
                if (option == null)
                    continue;
                final fields = [for (arg in enumFieldParams(option)) RustImports.toSnakeCase(arg.name) + ": error." + RustImports.toSnakeCase(arg.name)];
                lines.push("            " + hostKind + "::" + kind + " => " + enumName + "::" + RustImports.toUpperCamelCase(option.name) + " { " + fields.join(", ") + " },");
            }
            lines.push("        }");
            lines.push("    }");
            lines.push("}");
        }

        // A rethrow of a caught exception value names the exception class in
        // a growth-variant payload, so the class emits beside its payload
        // enum with the single-payload constructor the throw renders. Its
        // Display goes through the payload enum's own Display.
        // (ThrowFaultVariantGrowth)
        if (state.exceptionClassRefs.exists(cls.module + "::" + cls.name)) {
            final ctor = cls.constructor != null ? cls.constructor.get() : null;
            if (ctor != null) switch (ctor.type) {
                case TFun([ctorArg], _):
                    switch (Context.follow(ctorArg.t)) {
                        case TEnum(en, _) if (en.get().module == payload.module && en.get().name == enumName):
                            final fieldName = RustImports.toSnakeCase(ctorArg.name);
                            final fieldTypeText = fieldType(ctorArg.t, ctorArg.name);
                            lines.push("");
                            lines.push("#[derive(Debug, Clone, PartialEq)]");
                            lines.push("pub struct " + cls.name + " {");
                            lines.push("    pub " + fieldName + ": " + fieldTypeText + ",");
                            lines.push("}");
                            lines.push("impl " + cls.name + " {");
                            lines.push("    pub fn new(" + fieldName + ": " + fieldTypeText + ") -> Self {");
                            lines.push("        " + cls.name + " { " + fieldName + " }");
                            lines.push("    }");
                            lines.push("}");
                            lines.push("impl std::fmt::Display for " + cls.name + " {");
                            lines.push("    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
                            lines.push('        write!(formatter, "{}", self.' + fieldName + ")");
                            lines.push("    }");
                            lines.push("}");
                        case _:
                    }
                case _:
            }
        }

        return lines.join("\n");
    }

    function fieldType(t:Type, name:String):String {
        return switch (t) {
            case TAbstract(a, _) if (a.get().name == "Int"):
                types.of(t);
            case _: types.of(t);
        }
    }

    function enumFieldParams(ef:haxe.macro.Type.EnumField):Array<{name:String, type:Type}> {
        return switch (ef.type) {
            case TFun(args, _): [for (a in args) {name: a.name, type: a.t}];
            case _: [];
        };
    }

    function collectMessageCases(e:TypedExpr, options:Array<haxe.macro.Type.EnumField>, out:Map<String, {format:String, args:Array<String>}>):Void {
        switch (e.expr) {
            case TReturn(r) if (r != null):
                collectMessageCases(r, options, out);
            case TConst(TString(s)) if (options.length == 1):
                // A single-variant exception folds its message function
                // down to the bare string literal: the typer reduces a
                // one-case switch, so there is no TSwitch to scan. The
                // message belongs to the sole option.
                out.set(options[0].name, {format: '"' + s + '"', args: []});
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
                    final name = caseConstructorName(c.values[0], options);
                    if (name == null) {
                        continue;
                    }
                    bindPatternLocals(c.expr);
                    final body = unwrapReturn(c.expr);
                    switch (body.expr) {
                        case TConst(TString(s)):
                            out.set(name, {format: '"' + s + '"', args: []});
                        case _:
                            out.set(name, renderDisplayFormat(body));
                    }
                }
            case _:
        }
    }

    /**
        A single-case switch in statement position becomes one payload
        binding per variant field followed by the body after typing, so the
        binding count follows the variant arity. Recover the case so Display
        keeps its message for a multi-field variant too.
    **/
    function collectCollapsedCase(stmts:Array<TypedExpr>, options:Array<haxe.macro.Type.EnumField>, out:Map<String, {format:String, args:Array<String>}>):Void {
        if (stmts.length < 2) {
            return;
        }
        var field:Null<haxe.macro.Type.EnumField> = null;
        var bodyIndex = 0;
        while (bodyIndex < stmts.length) {
            final ef = collapsedPayloadField(stmts[bodyIndex]);
            if (ef == null) {
                break;
            }
            if (field == null) {
                field = ef;
            }
            bodyIndex++;
        }
        if (field == null || bodyIndex >= stmts.length) {
            return;
        }
        for (o in options) {
            if (o.name != field.name) {
                continue;
            }
            for (i in 0...bodyIndex)
                bindPatternLocals(stmts[i]);
            bindPatternLocals(stmts[bodyIndex]);
            final body = unwrapReturn(stmts[bodyIndex]);
            switch (body.expr) {
                case TConst(TString(s)):
                    out.set(o.name, {format: '"' + s + '"', args: []});
                case _:
                    out.set(o.name, renderDisplayFormat(body));
            }
        }
    }

    /** The variant a collapsed payload binding belongs to, or null. **/
    function collapsedPayloadField(e:TypedExpr):Null<haxe.macro.Type.EnumField> {
        switch (e.expr) {
            case TVar(_, init) if (init != null):
                switch (stripDecorations(init).expr) {
                    case TEnumParameter(_, ef, _):
                        return ef;
                    case _:
                }
            case _:
        }
        return null;
    }

    /**
        Flatten a variant message into one Rust format string plus the
        operands it references, in order. A Haxe interpolated string types
        as a nested `OpAdd` chain, so a variant may carry any number of
        fields; only the referenced operands are passed to `write!`, so a
        variant field the message omits (Unavailable carries no
        nativeDetail) is never an unused format argument.
    **/
    function renderDisplayFormat(e:TypedExpr):{format:String, args:Array<String>} {
        final parts:Array<String> = [];
        final args:Array<String> = [];
        flattenMessageParts(e, parts, args);
        return {format: '"' + parts.join("") + '"', args: args};
    }

    function flattenMessageParts(e:TypedExpr, parts:Array<String>, args:Array<String>):Void {
        switch (e.expr) {
            case TBinop(OpAdd, l, r):
                flattenMessageParts(l, parts, args);
                flattenMessageParts(r, parts, args);
            case TConst(TString(s)):
                parts.push(StringTools.replace(StringTools.replace(s, "{", "{{"), "}", "}}"));
            case _:
                parts.push(rustDisplayFormat(e));
                args.push(expr.rawExpression(e));
        }
    }

    /** The payload variant with this name, or null when the domain lacks it. **/
    function optionNamed(options:Array<haxe.macro.Type.EnumField>, name:String):Null<haxe.macro.Type.EnumField> {
        for (o in options)
            if (o.name == name)
                return o;
        return null;
    }

    function rustDisplayFormat(e:TypedExpr):String {
        return rustDisplayFormatForType(e.t);
    }

    function rustDisplayFormatForType(t:Type):String {
        // Null<T> remains an Option in Rust even when Context.follow exposes
        // the marked value type. Option implements Debug; use its debug form
        // at the nullable boundary in generated record formatting.
        switch (t) {
            case TAbstract(a, [_]) if (a.get().name == "Null"):
                return "{:?}";
            case _:
        }
        return switch (Context.follow(t)) {
            case TAbstract(a, _) if (ValueTypeSupport.isMarkedAbstract(a.get())):
                ValueTypeSupport.memberField(a.get(), "toString") != null ? "{}" : "{:?}";
            case _: "{}";
        };
    }

    // The Display format string for an exception payload variant the message
    // function does not cover. A Null payload field is an Option in Rust with
    // no Display impl, so the bare placeholder the fallback used to emit made
    // the generated write! fail to compile (E0277); route it through Debug
    // exactly like the message path, one placeholder per field so a
    // multi-field variant's format arity matches its arguments.
    function exceptionFallbackFormat(args:Array<{name:String, type:Type}>):String {
        if (args.length == 0)
            return '""';
        return '"' + [for (arg in args) rustDisplayFormatForType(arg.type)].join(" ") + '"';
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

    /**
        Returns whether an extension receiver belongs to the same generated
        Rust module family as its declaring class. Standard-library and
        resident types stay on the free-function path.
    **/
    public static function isCrateOwnedReceiver(ownerModule:String, t:Null<Type>):Bool {
        final receiverModule = receiverModuleOf(t);
        if (receiverModule == null || isForeignReceiverModule(receiverModule)) {
            return false;
        }
        return moduleFamily(ownerModule) == moduleFamily(receiverModule);
    }

    static function receiverModuleOf(t:Null<Type>):Null<String> {
        if (t == null) {
            return null;
        }
        return switch (t) {
            case TInst(c, _): c.get().module;
            case TEnum(e, _): e.get().module;
            case TType(d, _): d.get().module;
            case TLazy(f): receiverModuleOf(f());
            case _: null;
        };
    }

    /**
        Whether an `@:extension` receiver type is one this crate declares, so
        an inherent `impl <receiver>` may name it. A plain-class handle
        (`Rc<RefCell<T>>`, also behind a Null wrapper) and a trait object are
        external types: Rust rejects an inherent impl there (E0116), so an
        extension whose receiver lowers that way cannot use the impl form.
        (ExtensionReceiverOwnership)
    **/
    public static function receiverSupportsInherentImpl(t:Null<Type>):Bool {
        if (t == null) {
            return false;
        }
        return switch (Context.follow(t)) {
            case TInst(c, _):
                final cls = c.get();
                !cls.isInterface && !cls.isExtern
                    && !isPlainClassHandleOrNull(t)
                    && !isSharedImplementorHandleType(t)
                    && !isTraitAdapterType(t);
            case TEnum(_, _): true;
            case _: false;
        };
    }

    /** The identity an extension claim is keyed by: the receiver type the
        inherent impl form would name. (ExtensionNameCollision) **/
    public static function receiverClaimKey(t:Null<Type>):Null<String> {
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().module + "::" + c.get().name;
            case TEnum(e, _): e.get().module + "::" + e.get().name;
            case _: null;
        };
    }

    /**
        A marked static emits as a free function when it carries
        `@:topLevel`, when its `@:extension` receiver type lives outside the
        crate family, when the receiver lowers to a type this crate does not
        declare (an inherent impl there is E0116), or when another extension
        class already claims the same method name for that receiver (an
        inherent impl carries one method of a name: a duplicate is E0592).
        The free form keeps the plain function name and puts every extension
        in its own module namespace, which is what resolves both.
        (ExtensionReceiverOwnership, ExtensionNameCollision)
    **/
    public static function usesFreeFunctionForm(state:RustEmissionState, ownerModule:String, field:ClassField,
            receiverType:Null<Type>):Bool {
        if (StaticFunctionMarkers.isTopLevel(field)) {
            return true;
        }
        if (!StaticFunctionMarkers.isExtension(field) || receiverType == null) {
            return false;
        }
        if (!isCrateOwnedReceiver(ownerModule, receiverType)) {
            return true;
        }
        if (!receiverSupportsInherentImpl(receiverType)) {
            return true;
        }
        final claimKey = receiverClaimKey(receiverType);
        return claimKey != null && state.extensionNameIsContested(claimKey, RustImports.toSnakeCase(field.name));
    }

    /**
        The module-scope name one free-form marked static carries. Every class
        of one Haxe module emits into one Rust module file, so a plain name two
        of them claim is one definition declared twice (E0428); the module's
        file-named class keeps the plain name and every other claimant prefixes
        its declaring class, the member-qualified spelling the inherent-impl
        form already uses. Declaration and reference resolve through this one
        function so a call site and its declaration always agree.
        (ExtensionNameCollision)
    **/
    public static function freeFormFunctionName(state:RustEmissionState, cls:ClassType, field:ClassField,
            receiverType:Null<Type>):String {
        final plain = RustImports.toSnakeCase(field.name);
        final claimKey = receiverClaimKey(receiverType);
        if (claimKey == null)
            return plain;
        final owners = state.extensionMethodClaims.get(claimKey + "::" + plain);
        if (owners == null || owners.length < 2)
            return plain;
        final prefix = cls.module + ".";
        final sameModule = [for (owner in owners) if (StringTools.startsWith(owner, prefix)) owner];
        if (sameModule.length < 2)
            return plain;
        final naturalOwner = moduleFileClass(cls.module, sameModule);
        return naturalOwner == prefix + cls.name ? plain : RustImports.toSnakeCase(cls.name + "_" + field.name);
    }

    /**
        The class whose name matches its Haxe module's file stem: the natural
        claimant of the bare module-scope name. Falls back to the first owner
        in sort order so the choice stays deterministic.
    **/
    static function moduleFileClass(module:String, owners:Array<String>):String {
        final base = module.substr(module.lastIndexOf(".") + 1);
        final wanted = module + "." + base;
        if (owners.indexOf(wanted) >= 0)
            return wanted;
        final sorted = owners.copy();
        sorted.sort(Reflect.compare);
        return sorted.length > 0 ? sorted[0] : "";
    }

    static function isForeignReceiverModule(module:String):Bool {
        if (module == "String" || module == "Array" || module == "Map" || module == "Std" || module == "Math") {
            return true;
        }
        return StringTools.startsWith(module, "haxe.") || StringTools.startsWith(module, "std.");
    }

    static function moduleFamily(module:String):String {
        final parts = module.split(".");
        return parts.length <= 1 ? "" : parts.slice(0, parts.length - 1).join(".");
    }

    function classHasLifetime(varFields:Array<ClassVarData>, borrowedBytes:Map<String, Bool>):Bool {
        for (v in varFields) {
            switch (v.field.type) {
                case TInst(c, _) if (c.get().module == "haxe.io.Bytes"):
                    if (borrowedBytes.exists(v.field.name))
                        return true;
                case TType(d, _) if (d.get().module == "haxe.io.Bytes"):
                    if (borrowedBytes.exists(v.field.name))
                        return true;
                case _:
            }
        }
        return false;
    }

    function borrowedByteFields(funcFields:Array<ClassFuncData>):Map<String, Bool> {
        final names:Map<String, Bool> = [];
        for (f in funcFields)
            if (f.field.name == "new") {
                for (arg in f.args)
                    if (isBytesType(arg.type))
                        names.set(arg.name, true);
            }
        return names;
    }

    /**
        Borrowed byte field names per module, recorded when the struct
        declaration computes the lifetime set; the declaration pass runs
        before the method bodies of the same module render, so the read
        sites consult the completed set. (BorrowedByteFieldRecord)
    **/
    public static var borrowedByteFieldNames:Map<String, Array<String>> = new Map();

    /**
        Whether the parameter type lowers as a mutable object reference when
        the body mutates it: a plain owned class instance and none of the
        borrowed primitives (Array, String, StringBuf, Bytes); no
        interface (trait objects carry their own mutation machinery) and
        no optional (Option storage mutates differently).
        (MutableRefObjectParam)
    **/
    public static function isMutableRefParamType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, _):
                final cls = c.get();
                !cls.isInterface
                    && cls.name != "Array" && cls.name != "String" && cls.name != "StringBuf"
                    && !(cls.pack.join(".") == "haxe.io" && cls.name == "Bytes");
            case _: false;
        }
    }

    /**
        Whether the type lowers to a shared plain-class handle: a concrete
        non-interface class outside the @:dataClass value types, the
        exception subclasses, the registry markers, and the concrete
        implementors of a registered shared interface. Plain classes carry
        Haxe reference semantics, so the lowering stores one object and
        every binding names the same object through an Rc<RefCell<T>>
        handle (ClassParamHandle).
    **/
    /**
        Whether the type lowers to a shared plain-class handle, directly or
        behind a Null wrapper (Option<Rc<RefCell<T>>>). The Null abstract is
        not a TInst, so isPlainClassHandle alone misses the nullable handle
        slot; callers that render a method receiver, a field borrow, or a
        by-value argument must recognise both shapes. (ClassParamHandle)
    **/
    public static function isPlainClassHandleOrNull(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TAbstract(a, [inner]) if (a.get().name == "Null"): isPlainClassHandle(inner);
            case _: isPlainClassHandle(t);
        }
    }

    public static function isPlainClassHandle(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, _):
                final cls = c.get();
                usesHandleIdentity(cls);
            case _: false;
        }
    }

    /** The ClassType counterpart of isPlainClassHandle: a concrete class
        that lowers to an Rc<RefCell<T>> handle. (ClassParamHandle)
        Shared-interface implementors are excluded by default and opt in
        per class through usesHandleIdentity, so only implementors whose
        bodies need handle identity switch ABI. */
    public static function isPlainClassHandleClass(cls:ClassType):Bool {
        return isHandleAbiEligible(cls) && !implementsSharedInterface(cls);
    }

    /** Whether the class may lower to the Rc<RefCell<T>> handle ABI at all.
        Value classes (@:dataClass), exceptions, and the std/runtime shadow
        modules keep their value representation; the escaping scan must not
        switch them to a handle because a body returns or stores this.
        (P-4a) */
    public static function isHandleAbiEligible(cls:ClassType):Bool {
        // Only business modules use the
        // Rc<RefCell> handle. Extern and shadow classes keep their specific
        // Rust type mappings.
        final module = cls.module;
        return !cls.isInterface
            && !cls.meta.has(":dataClass")
            && !isExceptionSubclass(cls)
            && module.indexOf("haxe.") != 0
            && module.indexOf("std.") != 0
            && module.indexOf("registry.") != 0
            && module.indexOf("runtime.") != 0
            && cls.name != "Array" && cls.name != "String" && cls.name != "StringBuf"
            && !(cls.pack.join(".") == "haxe.io" && cls.name == "Bytes");
    }

    /** Whether a concrete class renders with the explicit-handle ABI. A
        shared-interface implementor opts in only when the escaping scan
        marked one of its methods as needing handle identity: such a body
        forwards "this" to a handle-taking callee, and the value ABI would
        lower the forward as a value copy (rustc E0308). Gating per class
        keeps implementors without escaping bodies on the value ABI.
        (TraitIdentityAdapter) */
    /** A shared-interface implementor whose escaping bodies force the
        adapter ABI: interface slots hold Rc<RefCell<C__HandleAdapter>>,
        not the bare class, so a slot call and the concrete body borrow
        two distinct RefCells and never overlap. (TraitIdentityAdapter) */
    public static function isTraitAdapterClass(cls:ClassType):Bool {
        return RustEmissionState.escapingHandleClassKeys.exists(cls.module + "::" + cls.name);
    }

    /** The counterpart of isTraitAdapterClass for a type. */
    public static function isTraitAdapterType(t:Null<Type>):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): isTraitAdapterClass(c.get());
            case _: false;
        };
    }

    public static function usesHandleIdentity(cls:ClassType):Bool {
        if (cls.isInterface)
            return false;
        if (isPlainClassHandleClass(cls))
            return true;
        // The escaping scan decides by itself: a body that reads this as a
        // handle value needs the handle ABI, whether or not the implemented
        // interface carries @:sharedHandle. Value classes stay excluded.
        // (P-4a)
        return isHandleAbiEligible(cls)
            && RustEmissionState.escapingHandleClassKeys.exists(cls.module + "::" + cls.name);
    }

    public static function implementsSharedInterface(cls:ClassType):Bool {
        return Lambda.exists(cls.interfaces, i -> {
            final ic = i.t.get();
            ic.isInterface && isSharedInterface(ic);
        });
    }

    /** Whether the type names a concrete implementor of a shared
        interface. Such a value always travels through an Rc<RefCell<...>>
        handle at the call boundary (ClassHandleShare), so a body
        forwarding "this" into it needs handle identity even though the
        class itself is excluded from isPlainClassHandle by default.
        (TraitIdentityAdapter) */
    public static function isSharedImplementorHandleType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, _):
                final cls = c.get();
                !cls.isInterface && implementsSharedInterface(cls);
            case _: false;
        };
    }

    /** Whether a static's rendered type holds an Rc<RefCell<T>> handle,
        directly or nested inside a container (Vec/HashMap/Option). The
        top-level isPlainClassHandle misses the container case, which still
        needs the ThreadAffine realization because Rc is not Send+Sync.
        (RcContainerStatic) */
    public static function isPlainClassHandleStaticType(typeStr:String):Bool {
        return typeStr.indexOf("Rc<RefCell") >= 0;
    }

    /** A container (Vec/HashMap) of Rc handles needs interior mutation
        (push/insert), so its static lowering must stay assignable even when
        the Haxe binding is `final`. (RcContainerStatic) */
    public static function isPlainClassHandleContainerStaticType(typeStr:String):Bool {
        return typeStr.indexOf("Vec<") == 0 || typeStr.indexOf("HashMap<") == 0;
    }

    /**
        Whether the Rust lowering of a Haxe value carries an Rc/RefCell
        handle anywhere inside it: an interface or a shared-interface
        implementor (Rc<RefCell<dyn T>>), a plain-class handle, a function
        value, or a value class, enum or container whose members reach one.
        The rendered top-level type name cannot tell: a @:dataClass value
        names its bare struct even when one of its fields holds a handle.
        (StaticRealizationTransitive, policy P-1a)
    **/
    public static function valueHoldsHandle(t:Null<Type>):Bool {
        return valueHoldsHandleDepth(t, []);
    }

    static function valueHoldsHandleDepth(t:Null<Type>, seen:Array<String>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TAbstract(a, params):
                final abs = a.get();
                if (ValueTypeSupport.isMarkedAbstract(abs))
                    valueHoldsHandleDepth(haxe.macro.TypeTools.applyTypeParameters(abs.type, abs.params, params), seen);
                else switch (abs.name) {
                    case "Int" | "Float" | "Bool" | "Void" | "haxe.Int64": false;
                    case "Null" if (params.length == 1): valueHoldsHandleDepth(params[0], seen);
                    case "ReadOnlyArray" if (params.length == 1): valueHoldsHandleDepth(params[0], seen);
                    case _: valueHoldsHandleDepth(haxe.macro.TypeTools.applyTypeParameters(abs.type, abs.params, params), seen);
                }
            case TInst(c, params):
                final cls = c.get();
                if (cls.kind.match(KTypeParameter(_))
                    || cls.isInterface
                    || (!cls.isInterface && implementsSharedInterface(cls))
                    || isPlainClassHandle(t)) {
                    true;
                } else switch (cls.pack.concat([cls.name]).join(".")) {
                    case "String" | "std.StringBuf" | "StringBuf" | "haxe.io.Bytes" | "haxe.io.BytesBuffer": false;
                    case "Array": params.length == 1 && valueHoldsHandleDepth(params[0], seen);
                    case "std.HashMap" | "std.SortedMap" | "std.SortedMapBuilder" | "std.SortedSet" | "std.SortedSetBuilder":
                        anyParamHoldsHandle(params, seen);
                    case _: classMembersHoldHandle(cls, cls.params, params, seen);
                }
            case TEnum(e, params):
                enumPayloadsHoldHandle(e.get(), params, seen);
            case TFun(_, _): true;
            case TType(d, params):
                valueHoldsHandleDepth(haxe.macro.TypeTools.applyTypeParameters(d.get().type, d.get().params, params), seen);
            case TLazy(f): valueHoldsHandleDepth(f(), seen);
            case _: false;
        }
    }

    static function anyParamHoldsHandle(params:Array<Type>, seen:Array<String>):Bool {
        for (param in params)
            if (valueHoldsHandleDepth(param, seen))
                return true;
        return false;
    }

    static function classMembersHoldHandle(cls:ClassType, ownParams:Array<TypeParameter>, params:Array<Type>, seen:Array<String>):Bool {
        final key = cls.module + "::" + cls.name;
        if (seen.indexOf(key) >= 0)
            return false;
        seen.push(key);
        for (field in cls.fields.get()) {
            switch (field.kind) {
                case FMethod(_): continue;
                case _:
            }
            final fieldType = ownParams.length > 0 && params.length > 0
                ? haxe.macro.TypeTools.applyTypeParameters(field.type, ownParams, params)
                : field.type;
            if (valueHoldsHandleDepth(fieldType, seen))
                return true;
        }
        return false;
    }

    static function enumPayloadsHoldHandle(en:EnumType, params:Array<Type>, seen:Array<String>):Bool {
        final key = en.module + "::" + en.name;
        if (seen.indexOf(key) >= 0)
            return false;
        seen.push(key);
        for (constructor in en.constructs) {
            final ctorType = haxe.macro.TypeTools.applyTypeParameters(constructor.type, en.params, params);
            switch (Context.follow(ctorType)) {
                case TFun(args, _):
                    for (arg in args)
                        if (valueHoldsHandleDepth(arg.t, seen))
                            return true;
                case _:
            }
        }
        return false;
    }

    /**
        Whether one static field lowers to an owner-thread handle slot: the
        rendered type names an Rc<RefCell<..>> handle directly or inside a
        container (RcContainerStatic), or the Haxe value contains one
        through its members (StaticRealizationTransitive). The emitter's
        mode choice and every reader consult this one predicate, so the
        emitted slot and the read form agree. (policy P-1a)
    **/
    public static function isHandleBackedStaticField(field:Null<ClassField>, typeStr:String):Bool {
        if (isPlainClassHandleStaticType(typeStr))
            return true;
        return field != null && valueHoldsHandle(field.type);
    }

    /** A mutable plain-class static whose declared Haxe type is non-null but
        whose initializer is the null literal. Haxe lets a class-typed static
        hold null, so the Rust slot carries Option<T> even though the Haxe
        type names T; reads that consume the value unwrap it and a null
        comparison observes the Option. (NullableStaticInit) */
    public static function isNullBackedPlainClassStatic(field:ClassField, typeStr:String):Bool {
        if (field == null || field.isFinal)
            return false;
        if (StaticFieldHelper.isNullableType(field.type))
            return false;
        if (!isPlainClassHandleStaticType(typeStr))
            return false;
        return StaticFieldHelper.isNullInitializer(StaticFieldHelper.initializer(field));
    }

    /**
        Whether the named field lowers as a borrowed byte reference. The
        field's Rust type is then a shared reference, which is Copy, so a
        defensive clone at the read site is redundant.
    **/
    public static function isBorrowedByteField(module:String, fieldName:String):Bool {
        final names = borrowedByteFieldNames.get(module);
        return names != null && names.indexOf(fieldName) >= 0;
    }

    function findConstructor(funcFields:Array<ClassFuncData>):Null<ClassFuncData> {
        return PolicyQueries.findConstructor(funcFields);
    }

    function renderRustDataTable(field:ClassField, elems:Array<Int>):String {
        // @:allow members use crate visibility so allowed cross-module references compile.
        final vis = field.isPublic ? "pub " : (field.meta.has(":allow") ? "pub " : "");
        // Resident runtime modules render Int as i32 (RuntimeResidents),
        // so their tables carry the same element type as the functions
        // that index them.
        final elemType = RuntimeResidents.isResident(imports.selfModule) ? "i32" : "u32";
        final formatted = [for (x in elems) (x >= 0 && x <= 9) ?Std.string(x):"0x" + StringTools.hex(x).toLowerCase()];
        final chunks:Array<String> = [];
        var i = 0;
        while (i < formatted.length) {
            final end = Std.int(Math.min(i + 8, formatted.length));
            chunks.push("    " + formatted.slice(i, end).join(", "));
            i = end;
        }
        final item = '${vis}static ${RustImports.toScreamingSnakeCase(field.name)}: [${elemType}; ${elems.length}] = [\n' + chunks.join(",\n") + "\n];";
        RustStaticRealization.verifyItem(StaticRealizationMode.ImmutableLazy, item, imports.selfModule + "." + field.name, field.pos);
        return item;
    }

    function isFunctionType(t:Null<Type>):Bool {
        return PolicyQueries.isFunctionType(t);
    }

    function isStaticFunctionField(v:ClassVarData):Bool {
        return v.isStatic && isFunctionType(v.field.type);
    }

    function staticFunctionDecl(cls:ClassType, v:ClassVarData):Array<String> {
        if (!isStaticFunctionField(v)) {
            return [];
        }
        final field = v.field;
        final initializer = field.expr();
        if (initializer == null || !isCaptureFreeStaticInitializer(initializer)) {
            Context.error("static function fields accept capture-free initializers only", field.pos);
            return [];
        }
        switch (stripDecorations(initializer).expr) {
            case TFunction(_):
            case _:
                Context.error("static function fields accept capture-free initializers only", field.pos);
                return [];
        }
        // @:allow members use crate visibility so allowed cross-module references compile.
        final vis = field.isPublic ? "pub " : (field.meta.has(":allow") ? "pub " : "");
        final name = RustImports.toScreamingSnakeCase(cls.name + "_" + field.name);
        final initializerText = expr.rawFunctionInitializer(initializer);
        final item = vis + "static " + name + ": " + types.staticFunctionOf(field.type) + " = " + initializerText + ";";
        RustStaticRealization.verifyItem(StaticRealizationMode.ImmutableLazy, item, cls.name + "." + field.name, field.pos);
        return [item];
    }

    /**
        Checks the outer function body for locals that are not its own
        arguments or declarations. Nested literals may capture the outer
        function's arguments; that is still a capture-free static
        initializer because the static value itself has no environment.
    **/
    function isCaptureFreeStaticInitializer(e:TypedExpr):Bool {
        return switch (stripDecorations(e).expr) {
            case TFunction(f):
                final locals:Map<Int, Bool> = [];
                for (arg in f.args)
                    locals.set(arg.v.id, true);
                var captures = false;
                function walk(x:TypedExpr):Void {
                    if (captures)
                        return;
                    switch (x.expr) {
                        case TLocal(v):
                            if (!locals.exists(v.id))
                                captures = true;
                        case TField(_, FInstance(_, _, _)) | TField(_, FAnon(_)):
                            captures = true;
                        case TField(_, FStatic(_, cf)) if (cf.get().kind.match(FVar(_, _))):
                            captures = true;
                        case TVar(v, init):
                            if (init != null)
                                haxe.macro.TypedExprTools.iter(init, walk);
                            locals.set(v.id, true);
                        case TFor(v, source, body):
                            walk(source);
                            locals.set(v.id, true);
                            walk(body);
                        case TFunction(_):
                            // A nested closure's capture of this function's
                            // arguments does not capture the static value.
                        case _:
                            haxe.macro.TypedExprTools.iter(x, walk);
                    }
                }
                walk(f.expr);
                !captures;
            case _:
                false;
        };
    }

    /**
        A marked static final field emits as a constant at module scope under its
        plain screaming-snake name, so a consumer imports the name itself and
        never the holder type (features/10 field form).
    **/
    function topLevelConstDecl(cls:ClassType, v:ClassVarData):String {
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
        final valStr = constValFloatInit(init, field.type);
        final typeStr = switch (field.type) {
            case TInst(c, _) if (c.get().name == "String"): "&UStr";
            case _: types.of(field.type);
        };
        // @:allow members use crate visibility so allowed cross-module references compile.
        final vis = field.isPublic ? "pub " : (field.meta.has(":allow") ? "pub " : "");
        final name = RustImports.toScreamingSnakeCase(field.name);
        if (typeStr == "&UStr") {
            imports.requireType("runtime.UString", "UStr");
            final s = switch (init.expr) {
                case TConst(TString(s)): s;
                case _: throw "const String field must be a string literal: " + cls.name + "." + field.name;
            };
            return '${vis}const ${name}: ${typeStr} = ${u16ConstLiteral(s)};';
        }
        return '${vis}const ${name}: ${typeStr} = $valStr;';
    }

    function staticVarDecl(cls:ClassType, v:ClassVarData):Array<String> {
        final field = v.field;
        if (isStaticFunctionField(v)) {
            return [];
        }
        if (v.isStatic && StaticFunctionMarkers.isTopLevel(field)) {
            // The marked constant emits at module level instead.
            return [];
        }
        if (v.isStatic && DataTableHelper.isDataTableField(field)) {
            return [];
        }
        if (v.isStatic && StaticFieldHelper.isConstValue(field)) {
            final init = StaticFieldHelper.validatedInitializer(field, cls);
            final valStr = constValFloatInit(init, field.type);
            final typeStr = switch (field.type) {
                case TInst(c, _) if (c.get().name == "String"): "&UStr";
                case _: types.of(field.type);
            };
            // @:allow members use crate visibility so allowed cross-module references compile.
            final vis = field.isPublic ? "pub " : (field.meta.has(":allow") ? "pub " : "");
            final name = RustImports.toScreamingSnakeCase(cls.name + "_" + field.name);
            if (typeStr == "&UStr") {
                imports.requireType("runtime.UString", "UStr");
                final s = switch (init.expr) {
                    case TConst(TString(s)): s;
                    case _: throw "const String field must be a string literal: " + cls.name + "." + field.name;
                };
                final val = u16ConstLiteral(s);
                return ['    ${vis}const ${name}: ${typeStr} = $val;'];
            }
            return ['    ${vis}const ${name}: ${typeStr} = $valStr;'];
        }
        return [];
    }

    /**
        LazyLockStaticEmission identifies module statics whose initializer
        cannot be emitted as a direct Rust static. Reads use this same policy
        so every value boundary dereferences the LazyLock referent.
    **/
    public static function usesLazyLockStatic(cls:ClassType, field:ClassField, state:RustEmissionState):Bool {
        final init = StaticFieldHelper.initializer(field);
        if (field.isFinal && StaticFieldHelper.isNonEmptyArrayLiteral(init) && !StaticFieldHelper.isIntLiteralArray(init))
            return true;
        if (StaticFieldHelper.isConstruction(init) && !StaticFieldHelper.isSelfConstruction(field, cls, init))
            return true;
        // A self-construction singleton whose constructor is fallible emits
        // a non-const `new().unwrap()` that a Mutex static cannot hold
        // (E0015). LazyLock's closure body may call non-const functions, so
        // such a singleton lowers as a LazyLock; the Mutex-static form does not apply to it.
        if (StaticFieldHelper.isSelfConstruction(field, cls, init)
            && state.funcErrorEnums.exists(RustEmissionState.funcKey(cls.module, "new", false)))
            return true;
        return false;
    }

    public static function isNonSendStaticType(typeStr:String):Bool {
        // Trait objects and Rc-backed function values are not Sync-safe in a
        // process-wide Rust static. Keep this conservative until a stronger
        // ownership proof is available.
        return typeStr.indexOf("Rc<dyn") >= 0 || typeStr.indexOf("Box<dyn") >= 0;
    }

    /**
        The string literals of an array-literal initializer, or null when the
        initializer is not an array of plain string literals.
    **/
    static function stringLiteralArray(init:TypedExpr):Null<Array<String>> {
        return switch (StaticFieldHelper.stripDecorations(init).expr) {
            case TArrayDecl(values):
                final out = [];
                var ok = true;
                for (v in values) {
                    switch (StaticFieldHelper.stripDecorations(v).expr) {
                        case TConst(TString(s)): out.push(s);
                        case _: ok = false;
                    }
                }
                ok ? out : null;
            case _: null;
        }
    }

    function moduleStaticVarDecl(cls:ClassType, v:ClassVarData):Array<String> {
        final field = v.field;
        if (isStaticFunctionField(v)) {
            return [];
        }
        if (!v.isStatic || DataTableHelper.isDataTableField(field) || StaticFieldHelper.isConstValue(field)) {
            return [];
        }
        final init = StaticFieldHelper.validatedInitializer(field, cls);
        if (init == null) {
            // A static var spelled without an initializer reaches here as a
            // null validated initializer; passing it to the expression
            // renderer dereferences null inside expr(). Report a compile
            // error instead: the sanctioned static-initializer language
            // requires an explicit initializer spelling.
            Context.error("static var " + cls.name + "." + field.name
                + " has no initializer; declare it with an explicit initializer (for example = null or = [])", field.pos);
            return [];
        }
            // A nullable container static has no Rust representation: the
            // container lowers to a Mutex-wrapped static whose value slot
            // cannot carry the None that a bare null initializer renders
            // (spec: static initializers outside the repr domain). Report a
            // compile error on the same route as the missing-initializer
            // case above, so no mismatched code is emitted.
            if (StaticFieldHelper.isNullInitializer(init) && StaticFieldHelper.isContainerSourceType(field.type)) {
                Context.error("static var " + cls.name + "." + field.name
                    + " is a container static initialized with null; the null-container static spelling has no Rust representation. Initialize it with an array literal (for example = [])", field.pos);
                return [];
            }
        // Static initializer default completion: the per-function default
        // completion never visits static initializers, so every construction
        // nested anywhere in the initializer (a direct construction, an array
        // of constructions, a call argument) completes its omitted
        // coalescing-default arguments to None before the initializer is
        // rendered. Completing only the direct-construction shape leaves a
        // nested call rendering an omitted default whose parameter read is
        // out of scope at the static site.
        DefaultArgExpander.completeStaticInitializerForRust(cls, field.name, init);
        // @:allow members use crate visibility so allowed cross-module references compile.
        final vis = field.isPublic ? "pub " : (field.meta.has(":allow") ? "pub " : "");
        final typeStr = types.of(field.type);
        final name = RustImports.toScreamingSnakeCase(cls.name + "_" + field.name);
        final directIntArray = field.isFinal
            && StaticFieldHelper.isNonEmptyArrayLiteral(init)
            && StaticFieldHelper.isIntLiteralArray(init);
        final handleBacked = isHandleBackedStaticField(field, typeStr);
        final nonSend = !handleBacked && isNonSendStaticType(typeStr);

        // A large static array of string literals is a data table: the
        // direct vec![UString::from(..), ...] initializer over thousands of
        // elements dominates type checking and monomorphization in a crate
        // that does not share the library's instantiations. Emit one joined
        // string plus a split+map instead; the resulting value is identical.
        final compressSetting = Context.definedValue("rust_static_table_compress");
        final compressEnabled = compressSetting == null || compressSetting != "none";
        final stringTable = compressEnabled ? stringLiteralArray(init) : null;
        final compressedTable = stringTable != null && stringTable.length > 256 && typeStr == "Vec<UString>";
        final lazyBacked = !handleBacked && !nonSend && !directIntArray
            && (compressedTable || usesLazyLockStatic(cls, field, state));

        // Every emitted static declares one of the three realizations and
        // the item text is checked against that declaration.
        final mode = RustStaticRealization.modeOf(handleBacked, nonSend, lazyBacked, directIntArray);
        final label = cls.name + "." + field.name;
        RustStaticRealization.checkHarness(mode, label, field.pos);
        switch (mode) {
            case ImmutableLazy:
                if (directIntArray) {
                    final elementType = types.of(StaticFieldHelper.arrayElementType(field.type));
                    final elements = switch (StaticFieldHelper.stripDecorations(init).expr) {
                        case TArrayDecl(values): values.length;
                        case _: 0;
                    };
                    final item = '${vis}static ${name}: [${elementType}; ${elements}] = ${expr.rawArrayLiteral(init)};';
                    RustStaticRealization.verifyItem(mode, item, label, field.pos);
                    return [item];
                }
                if (compressedTable) {
                    var joinable = true;
                    for (value in stringTable) {
                        if (value.indexOf("|") >= 0 || value.indexOf('"') >= 0 || value.indexOf("\\") >= 0) {
                            joinable = false;
                            break;
                        }
                        for (i in 0...value.length) {
                            final code = value.charCodeAt(i);
                            if (code < 0x20 || code == 0x7F) {
                                joinable = false;
                                break;
                            }
                        }
                        if (!joinable)
                            break;
                    }
                    if (joinable) {
                        imports.require("std::sync::LazyLock");
                        imports.requireType("runtime.UString", "UString");
                        final data = stringTable.join("|");
                        final item = '${vis}static ${name}: LazyLock<${typeStr}> = LazyLock::new(|| { const __DATA: &str = "${data}"; __DATA.split(\'|\').map(|__s| UString::from(__s).to_ustring()).collect() });';
                        RustStaticRealization.verifyItem(mode, item, label, field.pos);
                        return [item];
                    }
                }
                imports.require("std::sync::LazyLock");
                final item = '${vis}static ${name}: LazyLock<${typeStr}> = LazyLock::new(|| ${expr.rawExpression(init)});';
                RustStaticRealization.verifyItem(mode, item, label, field.pos);
                return [item];
            case ThreadAffine:
                // The value is not Send+Sync, so no process-global static can
                // carry it. The owner-thread slot holds it and every access
                // runs on that thread. (StaticRealization)
                if (handleBacked) {
                    imports.require("std::cell::RefCell");
                    final nullBacked = RustDecl.isNullBackedPlainClassStatic(field, typeStr);
                    // A null-initialized class static stores None in an Option
                    // slot even though the Haxe type names the class; every
                    // read unwraps and every assignment wraps.
                    // (NullableStaticInit)
                    final slotType = nullBacked ? "Option<" + typeStr + ">" : typeStr;
                    // A reassignable static var keeps its slot in a RefCell so
                    // the owner thread can replace the value. A final static
                    // is never reassigned, so its slot is the value itself.
                    // (RcContainerStatic)
                    final item = !field.isFinal
                        ? 'thread_local! {\n    ${vis}static ${name}: RefCell<${slotType}> = RefCell::new(${expr.rawExpression(init)});\n}'
                        : 'thread_local! {\n    ${vis}static ${name}: ${slotType} = ${expr.rawExpression(init)};\n}';
                    RustStaticRealization.verifyItem(mode, item, label, field.pos);
                    return [item];
                }
                imports.require("std::cell::RefCell");
                final item = 'thread_local! {\n    ${vis}static ${name}: RefCell<${typeStr}> = RefCell::new(${expr.rawExpression(init)});\n}';
                RustStaticRealization.verifyItem(mode, item, label, field.pos);
                return [item];
            case ThreadSafeShared:
                imports.require("std::sync::Mutex");
                final initText = expr.rawExpression(init);
                if (StringTools.startsWith(initText, "UString::from(")) {
                    // UString::from is not const, so a final Mutex static
                    // holding one initializes through LazyLock.
                    imports.require("std::sync::LazyLock");
                    final item = '${vis}static ${name}: LazyLock<Mutex<${typeStr}>> = LazyLock::new(|| Mutex::new(${initText}));';
                    RustStaticRealization.verifyItem(mode, item, label, field.pos);
                    return [item];
                }
                final item = '${vis}static ${name}: Mutex<${typeStr}> = Mutex::new(${initText});';
                RustStaticRealization.verifyItem(mode, item, label, field.pos);
                return [item];
        }
    }

    function isStringType(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().name == "String";
            case TType(d, params): isStringType(d.get().type);
            case _: false;
        };
    }

    function ctorArgType(t:Type, hasLifetime:Bool, owningClass:Bool):String {
        // A constructor moves its arguments into fields. On the generic
        // resident classes an Array parameter becomes an owned Vec that
        // the field initializer takes over; other classes keep the
        // borrowed parameter forms.
        switch (Context.follow(t)) {
            case TInst(c, _) if (c.get().name == "Array"):
                return types.of(t, false);
            case TAbstract(a, _) if (a.get().name == "ReadOnlyArray"
                || (a.get().pack.join(".") == "std" && a.get().name == "ReadOnlyArray")):
                return types.of(t, false);
            case _:
        }
        return hasLifetime && isBytesType(t) ? "&'a [u8]" : types.of(t, true);
    }

    /** The type parameters no instance field type references. Such a
        parameter is absent from the lowered struct, so the declaration
        carries it as a zero-sized PhantomData marker field instead. **/
    function unusedMarkerParams(cls:ClassType):Array<String> {
        final staticNames:Map<String, Bool> = new Map();
        for (s in cls.statics.get())
            staticNames.set(s.name, true);
        final identities = [for (p in cls.params) SourceComparisonAnalysis.parameterIdentity(p.t)];
        return [for (index in 0...cls.params.length)
            if (!fieldTypeMentionsParameter(cls, staticNames, identities[index])) cls.params[index].name];
    }

    function fieldTypeMentionsParameter(cls:ClassType, staticNames:Map<String, Bool>, identity:String):Bool {
        for (field in cls.fields.get()) {
            switch (field.kind) {
                case FVar(_, _):
                    if (!staticNames.exists(field.name) && typeMentionsParameter(field.type, identity))
                        return true;
                case _:
            }
        }
        return false;
    }

    function typeMentionsParameter(t:Null<Type>, identity:String):Bool {
        if (t == null)
            return false;
        final self = SourceComparisonAnalysis.parameterIdentity(t);
        if (self != null)
            return self == identity;
        switch (t) {
            case TType(d, ps):
                if (typeMentionsParameter(d.get().type, identity))
                    return true;
                for (p in ps)
                    if (typeMentionsParameter(p, identity))
                        return true;
                return false;
            case TLazy(f):
                return typeMentionsParameter(f(), identity);
            case _:
        }
        switch (Context.follow(t)) {
            case TInst(c, ps):
                for (p in ps)
                    if (typeMentionsParameter(p, identity))
                        return true;
            case TAbstract(a, ps):
                for (p in ps)
                    if (typeMentionsParameter(p, identity))
                        return true;
            case TEnum(e, ps):
                for (p in ps)
                    if (typeMentionsParameter(p, identity))
                        return true;
            case _:
        }
        return false;
    }

    /** A `var x(get, never)` field renders no storage on this target (feature spec 27). */
    static function isGetterOnlyProperty(field:haxe.macro.Type.ClassField):Bool {
        return PolicyQueries.isGetterOnlyProperty(field);
    }

    function instanceVarDecl(cls:ClassType, v:ClassVarData, hasLifetime:Bool, borrowedBytes:Map<String, Bool>):Array<String> {
        final field = v.field;
        // A `var x(get, never)` field renders no storage on this target;
        // the get_x() method is the lowering (feature spec 27).
        if (isGetterOnlyProperty(field)) {
            return [];
        }
        final snake = RustImports.toSnakeCase(field.name);
        final typeStr = switch (field.type) {
            case TInst(c, _) if (c.get().module == "haxe.io.Bytes"):
                borrowedBytes.exists(field.name) ? "&'a [u8]" : "Vec<u8>";
            case TType(d, _) if (d.get().module == "haxe.io.Bytes"):
                borrowedBytes.exists(field.name) ? "&'a [u8]" : "Vec<u8>";
            case TAbstract(a, _) if (a.get().name == "Int" && (field.name == "offset" || field.name == "length")):
                "u32";
            case _:
                // A constructor coalescing normalization whose default
                // cannot be null proves the field never stores null; the
                // storage then narrows to the inner type through the same
                // coalescingParameterType query the other targets apply to
                // constructor parameters.
                final localCoalescing = DefaultArgExpander.coalescingDefaultForLocalParam(cls, "new", field.name, field.name);
                final coalescing = localCoalescing != null ? localCoalescing : DefaultArgExpander.coalescingDefaultForParam(cls, "new", field.name);
                final fieldType = coalescing != null ? DefaultArgExpander.coalescingParameterType(coalescing, field.type) : field.type;
                types.recursiveClassField(fieldType, cls);
        };
        // Instance-field visibility follows the Haxe declaration. Public
        // fields are part of the generated crate's API; private fields stay
        // available to the crate's own lowering and tests only.
        final visibility = field.isPublic ? "pub" : "pub";
        return ['    $visibility $snake: $typeStr,'];
    }

    function staticFuncDecl(cls:ClassType, f:ClassFuncData, firstArg:Int = 0, receiverMethod:Bool = false):Array<String> {
        for (a in f.args) {
            expr.reserveName(a.name);
            expr.setArgType(a.name, types.of(a.type, true));
        }
        // A parameter the body never mentions and no default-argument
        // prologue rebinds takes the underscore prefix; the lowering leaves
        // it otherwise unused.
        final coalescedParams:Map<String, Bool> = [];
        for (site in DefaultArgExpander.coalescingSitesForFunction(f.expr)) {
            coalescedParams.set(site.parameter, true);
        }
        final freeForm = f.args.length > 0
            ? usesFreeFunctionForm(state, cls.module, f.field, f.args[0].type)
            : StaticFunctionMarkers.isTopLevel(f.field);
        final snakeName = receiverMethod
            ? RustImports.toSnakeCase(f.field.name)
            : (freeForm
                ? freeFormFunctionName(state, cls, f.field, f.args.length > 0 ? f.args[0].type : null)
                : (RustDecl.usesUnqualifiedCodecStaticName(cls)
                    ? RustImports.toSnakeCase(f.field.name)
                    : RustImports.toSnakeCase(RustImports.emittedTypeName(cls.name) + "_" + f.field.name)));
        final funcKey = RustEmissionState.funcKey(f.classType.module, f.field.name, f.isStatic);
        final fallibleBlockIdx = state.fallibleBlockParams.get(funcKey);
        final isFallible = funcIsFallible(f);
        final errOwner = isFallible ? resolveErrorOwner(f, cls) : null;
        final proj = state.fieldProjections.get(funcKey);
        final argsList:Array<String> = [];
        for (i in firstArg...f.args.length) {
            final a = f.args[i];
            if (proj != null && a.name == proj.engineName) {
                // FieldProjection: expand the projected handle parameter into
                // one owned handle parameter per read field, in field order.
                final engineCls = switch (Context.follow(a.type)) { case TInst(c, _): c.get(); case _: null; };
                for (fld in proj.fields) {
                    var ft:Null<Type> = null;
                    if (engineCls != null)
                        for (fl in engineCls.fields.get())
                            if (fl.name == fld.name) { ft = fl.type; break; }
                    argsList.push(RustImports.toSnakeCase(fld.name) + ": " + (ft != null ? types.of(ft, true) : types.of(a.type, true)));
                }
            } else {
                // A fallible block propagates into the try region that encloses
                // the callee's call, so the slot names that region's error type
                // and not the callee's own error enum. Without a known region
                // there is no type to name, so the slot stays a plain closure.
                final blockRegion = state.fallibleBlockRegions.get(funcKey + "#" + i);
                if (blockRegion != null) {
                    // The slot names an error type the file may not otherwise
                    // mention, so the declaration imports it the way a use would.
                    final regionModule = state.messageOnlyModuleFor(blockRegion);
                    if (regionModule != null)
                        imports.requireType(regionModule, blockRegion);
                }
                var pType = if (fallibleBlockIdx != null && fallibleBlockIdx.indexOf(i) >= 0 && isFunctionType(a.type) && blockRegion != null) {
                    types.functionReturnOfFallible(a.type, blockRegion);
                } else {
                    types.of(a.type, true);
                };
                final mutatedArg = argIsMutated(f.expr, a.name);
                if (mutatedArg) {
                    // A mutated borrowed array borrows mutably; a mutated
                    // owned class instance passes by mutable reference so
                    // the caller observes the callee's writes.
                    // (MutableRefObjectParam)
                    if (StringTools.startsWith(pType, "&Vec<"))
                        pType = "&mut " + pType.substr(1);
                    else if (isMutableRefParamType(a.type) && !StringTools.startsWith(pType, "Rc<RefCell<"))
                        pType = "&mut " + pType;
                } else if (isNullArrayParamType(a.type)
                    && StringTools.startsWith(pType, "Option<Vec<")
                    && isReadOnlyNullArrayParam(cls, f.field, f.expr, a.name, true, false)) {
                    pType = optVecRefTypeName(pType);
                } else if (isStructRefCandidateType(a.type)
                    && !StringTools.startsWith(pType, "&")
                    && !StringTools.startsWith(pType, "Rc<")
                    && !StringTools.startsWith(pType, "Box<")
                    && !StringTools.startsWith(pType, "Option<")
                    && !StringTools.startsWith(pType, "Vec<")
                    && !StringTools.startsWith(pType, "dyn ")
                    && !StringTools.startsWith(pType, "UString")
                    && !StringTools.startsWith(pType, "UStr")
                    && !StringTools.startsWith(pType, "Sorted")
                    && isReadOnlyStructParam(cls, f.field, f.expr, a.name, true, false)) {
                    pType = "&" + pType;
                }
                expr.setArgType(a.name, pType);
                final mut = mutatedArg && !StringTools.startsWith(pType, "&mut") ? "mut " : "";
                final mentioned = argIsMentioned(f.expr, a.name) || coalescedParams.exists(a.name);
                argsList.push(mut + (mentioned ? "" : "_") + RustImports.toSnakeCase(a.name) + ": " + pType);
            }
        }
        final args = argsList.join(", ");
        final allArgs = if (receiverMethod) {
            args.length > 0 ? "&self, " + args : "&self";
        } else {
            args;
        };
        final rawMethodParams = collectMethodTypeParams(f, [for (p in cls.params) p.name]);

        if (isFallible && errOwner != null) {
            imports.requireType(errOwner.module, errOwner.name);
        }
        expr.setFallible(isFallible, errOwner != null ? errOwner.name : null, errOwner != null
            && errOwner.hasOverflow ? state.overflowVariant : null, errOwner != null ? errOwner.module : null);

        var rawRetType = returnsArgArray(f) ? types.of(f.ret, true) : types.functionReturnOf(f.ret);
        // A business function that directly returns that lowering uses the
        // signed result type; other Null<Int> results use the module's u32
        // domain.
        if (directParseReturn(f) && rawRetType == "Option<u32>") {
            rawRetType = "Option<i32>";
        }
        final retType = isFallible ? 'Result<$rawRetType, ${errOwner.name}>' : rawRetType;
        final ret = retType == "()" ? "" : " -> " + retType;
        // @:allow members use crate visibility so allowed cross-module references compile.
        // Non-public static functions are visible throughout the crate so that
        // constructor default-parameter inlining can place call sites in other
        // modules (E0624 private associated function).
        final vis = f.field.isPublic ? "pub " : (f.field.meta.has(":allow") ? "pub " : "pub ");

        // A private static function called from another module in the same
        // crate needs crate visibility; Haxe package-private statics are
        // shared across the package's generated modules.
        final isStatic = !receiverMethod;
        final effectiveVis = if (isStatic && !f.field.isPublic) "pub " else vis;

        // The body may format a type parameter with `{:?}` (IsTypeParameter).
        // That path sets `memberPrintsTypeParam`; capture it so the header
        // can carry the Debug bound.
        state.memberPrintsTypeParam = false;
        if (receiverMethod && f.args[0].tvar != null) {
            expr.bindLocalName(f.args[0].tvar, receiverBodyName(f.args[0].type));
        }

        expr.setReturnUnsigned(rawRetType == "u32");
        expr.setReturnTypeName(rawRetType);
        expr.setReturnType(f.ret);
        EmitSink.record("FUNC", f.field.pos, snakeName + "(");
        final body = expr.functionBody(cls, f);
        final prints = state.memberPrintsTypeParam;
        state.memberPrintsTypeParam = false;
        final methodParamsBase = staticParamBounds(f, rawMethodParams);
        final methodParams = prints ? [for (b in methodParamsBase) {
            if (b.indexOf(": Clone") >= 0) StringTools.replace(b, ": Clone", ": Clone + std::fmt::Debug")
            else if (rawMethodParams.indexOf(b) >= 0) b + ": std::fmt::Debug"
            else b;
        }] : methodParamsBase;
        // Upgrade any remaining non-Clone params when printing was detected
        // but the Clone walk missed the param (defensive).
        final finalMethodParams = prints ? [for (b in methodParams) {
            var out = b;
            // If the param prints but only had Debug, also add Clone because the
            // generated body clones before formatting (`(...).clone()`).
            if (b.indexOf("std::fmt::Debug") >= 0 && b.indexOf("Clone") < 0) {
                out = StringTools.replace(b, ": std::fmt::Debug", ": Clone + std::fmt::Debug");
                if (out == b) out = b + ": Clone";
            }
            out;
        }] : methodParams;
        final methodGenericStr = finalMethodParams.length > 0 ? "<" + finalMethodParams.join(", ") + ">" : "";
        final head = '    ${effectiveVis}fn ${snakeName}${methodGenericStr}($allArgs)$ret {';
        return [head].concat(body.map(l -> "    " + l)).concat(["    }"]);
    }

    /**
        True for the sorted-table content comparators. They compare the
        resident's type parameters element by element, so their impl block
        carries `PartialEq` on top of the Clone bound every other resident
        member needs; the sort key's `get`/`has`/`size` reads keep the
        Clone-only bound set. (SortedTableContentEq)
    **/
    static function isSortedTableContentEquals(cls:ClassType, f:reflaxe.data.ClassFuncData):Bool {
        if (f.field.name != "contentEquals")
            return false;
        final name = RustImports.emittedTypeName(cls.name);
        return name == "SortedMapTable" || name == "SortedSetTable";
    }

    /** True when the body names the local anywhere, read or assignment target. */
    public static function argIsMentioned(body:Null<TypedExpr>, name:String):Bool {
        if (body == null)
            return false;
        var found = false;
        function walk(e:TypedExpr) {
            if (found)
                return;
            switch (e.expr) {
                case TLocal(v):
                    if (v.name == name)
                        found = true;
                    return;
                case _:
            }
            haxe.macro.TypedExprTools.iter(e, walk);
        }
        walk(body);
        return found;
    }

    static var argIsMutatedCache:Map<String, Bool> = new Map();

    public static function argIsMutated(body:Null<TypedExpr>, name:String, depth:Int = 0, ?cacheKey:String):Bool {
        if (body == null)
            return false;
        // A recursive callee (a helper that calls itself with the same
        // array argument) would analyze its own body forever; the
        // direct mutations the walk detects already settled the answer
        // above the recursion, so a deep chain stops conservatively.
        if (depth > 8)
            return false;
        final memoKey = cacheKey != null ? cacheKey : (body.pos != null ? Std.string(body.pos) + "::" + name : null);
        if (memoKey != null && argIsMutatedCache.exists(memoKey))
            return argIsMutatedCache.get(memoKey);
        var found = false;
        function root(e:TypedExpr):Bool
            return switch (e.expr) {
                case TLocal(v): v.name == name;
                case TField(s, _): root(s);
                case TArray(s, _): root(s);
                case TParenthesis(s): root(s);
                case TMeta(_, s): root(s);
                case _: false;
            };
        function walk(e:TypedExpr) {
            switch (e.expr) {
                case TBinop(OpAssign, l, _) | TBinop(OpAssignOp(_), l, _) | TUnop(OpIncrement | OpDecrement, _, l):
                    // A compound or increment assignment through a field or
                    // element of the argument mutates the binding itself: the
                    // emitter renders the update on the owned binding, so the
                    // parameter needs the mutable marker exactly like a plain
                    // assignment does. Covers the parameter field-update family.
                    if (root(l))
                        found = true;
                case TCall(fn, args):
                    // A call to a helper that mutates an Array argument mutates
                    // the corresponding caller argument as well; otherwise the
                    // declaration is emitted as &Vec while the call requires &mut.
                    switch (fn.expr) {
                        case TField(_, FStatic(_, cf)) | TField(_, FInstance(_, _, cf)) | TField(_, FAnon(cf)):
                            final calleeArgs = switch (Context.follow(cf.get().type)) {
                                case TFun(ps, _): ps;
                                case _: [];
                            };
                            for (i in 0...args.length)
                                if (i < calleeArgs.length && root(args[i])) {
                                    final p = calleeArgs[i];
                                    if (switch (Context.follow(p.t)) {
                                            // The borrowed-array family and the
                                            // mutable-reference class family
                                            // both forward writes to the
                                            // callee: a pass-through argument
                                            // inherits the callee's mutation.
                                            // (MutableRefObjectParam)
                                            case TInst(c, _): c.get().name == "Array" || isMutableRefParamType(p.t);
                                            case _: false;
                                        }) {
                                        final calleeBody = cf.get().expr();
                                        if (calleeBody != null && argIsMutated(calleeBody, p.name, depth + 1))
                                            found = true;
                                        }
                                }
                        case _:
                    }
                    switch (fn.expr) {
                        case TField(s, FInstance(c, _, cf)) if (root(s)):
                            if ([
                                "push",
                                "insert",
                                "pop",
                                "shift",
                                "unshift",
                                "remove",
                                "removeAt",
                                "splice",
                                "reverse",
                                "sort",
                                "set",
                                "add",
                                "addChar"
                            ].indexOf(cf.get().name) >= 0) found = true;
                            // A field call to a trait method emitted with a
                            // `&mut self` receiver mutates the owned field, so
                            // the parameter binding holding it needs mut. The
                            // registry is keyed by interface and method: a
                            // bare-name match would taint every same-named
                            // method call program-wide (for example a
                            // mutating `get` on one interface marking the
                            // read-only SortedMapTable.get as mutating).
                            // (InterfaceKeyedTraitMutation)
                            if (mutatingTraitMethods.exists(RustEmissionState.interfaceMethodKey(c.get().module, c.get().name, cf.get().name)))
                                found = true;
                            // The declaration side decides `&mut self` from
                            // bodyMutatesSelf on the callee body; the
                            // parameter side must reach the same verdict for
                            // any receiver rooted at this binding; the earlier rule covered
                            // for the closed name list.
                            if (!found && cf.get().expr() != null && fieldWritesReceiver(cf.get()))
                                found = true;
                        case TField(s, FAnon(cf)) if (root(s)):
                            if ([
                                "push",
                                "insert",
                                "pop",
                                "shift",
                                "unshift",
                                "remove",
                                "removeAt",
                                "splice",
                                "reverse",
                                "sort",
                                "set",
                                "add",
                                "addChar"
                            ].indexOf(cf.get().name) >= 0) found = true;
                            if (!found && cf.get().expr() != null && fieldWritesReceiver(cf.get()))
                                found = true;
                        case _:
                    }
                case _:
            }
            haxe.macro.TypedExprTools.iter(e, walk);
        }
        walk(body);
        if (memoKey != null && (found || depth == 0))
            argIsMutatedCache.set(memoKey, found);
        return found;
    }

    public static function isNullArrayParamType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (t) {
            case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1):
                switch (Context.follow(params[0])) {
                    case TInst(c, cparams): c.get().name == "Array" && cparams.length == 1;
                    case _: false;
                }
            case _: false;
        };
    }

    public static function optVecRefTypeName(pType:String):String {
        return StringTools.startsWith(pType, "Option<Vec<")
            ? "Option<&Vec<" + pType.substr("Option<Vec<".length)
            : pType;
    }

    public static function isVirtualOrInterfaceMethod(cls:Null<ClassType>, cf:ClassField, isStatic:Bool):Bool {
        if (isStatic || cls == null)
            return false;
        if (cls.isInterface)
            return true;
        for (ov in cls.overrides)
            if (ov.get().name == cf.name)
                return true;
        for (iface in cls.interfaces) {
            for (mf in iface.t.get().fields.get())
                if (mf.name == cf.name)
                    return true;
        }
        return false;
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
        if (!isStatic && (cls == null || cls.superClass != null || isVirtualOrInterfaceMethod(cls, cf, false)))
            return false;
        if (argIsMutated(body, name))
            return false;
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
                    haxe.macro.TypedExprTools.iter(e, walkClosure);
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
                case _:
            }
            haxe.macro.TypedExprTools.iter(e, walk);
        }
        walk(body);
        return safe;
    }

    public static function isStructRefCandidateType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        switch (t) {
            case TAbstract(a, _) if (a.get().name == "Null"):
                return false;
            case _:
        }
        return switch (Context.follow(t)) {
            case TInst(c, params):
                final cls = c.get();
                params.length == 0
                    && !cls.isInterface
                    && !cls.isExtern
                    && cls.superClass == null
                    && !usesHandleIdentity(cls)
                    && !RuntimeResidents.isResident(cls.module)
                    && cls.name != "Array"
                    && cls.name != "String"
                    && cls.name != "StringBuf"
                    && cls.name != "Class"
                    && cls.name != "Dynamic"
                    && !(cls.pack.join(".") == "haxe.io" && cls.name == "Bytes")
                    && !StringTools.startsWith(cls.name, "SortedMap")
                    && !StringTools.startsWith(cls.name, "SortedSet")
                    && !StringTools.startsWith(cls.name, "SortedTable");
            case _: false;
        };
    }

    static var readOnlyStructParamCache:Map<String, Bool> = new Map();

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
        if (!isStatic && (cls == null || cls.superClass != null || usesHandleIdentity(cls) || isVirtualOrInterfaceMethod(cls, cf, false)))
            return false;
        final clsKey = cls != null ? cls.module + "." + cls.name : "";
        final visitKey = clsKey + "::" + (isStatic ? "s:" : "i:") + cf.name + "::" + name;
        if (readOnlyStructParamCache.exists(visitKey))
            return readOnlyStructParamCache.get(visitKey);
        if (visited == null)
            visited = new Map();
        if (cycleFlag == null)
            cycleFlag = [false];
        if (visited.exists(visitKey)) {
            cycleFlag[0] = true;
            return false;
        }
        if (argIsMutated(body, name, 0, visitKey)) {
            readOnlyStructParamCache.set(visitKey, false);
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
                    haxe.macro.TypedExprTools.iter(e, walkClosure);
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
                case TThrow(ex) if (containsBareLocal(ex)):
                    safe = false;
                    return;
                case TBinop(OpAssign | OpAssignOp(_) | OpEq | OpNotEq, lhs, rhs)
                    if (containsBareLocal(lhs) || containsBareLocal(rhs)):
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
                case TNew(_, _, args):
                    for (a in args)
                        if (containsBareLocal(a)) {
                            safe = false;
                            return;
                        }
                case TCall(target, args):
                    switch (target.expr) {
                        case TField(_, FStatic(c, calleeCf)):
                            final calleeCls = c.get();
                            final calleeField = calleeCf.get();
                            final calleeRaw = calleeField.expr();
                            final calleeBody = calleeRaw != null ? (switch (calleeRaw.expr) { case TFunction(tf): tf.expr; case _: calleeRaw; }) : null;
                            final calleeParams = switch (Context.follow(calleeField.type)) { case TFun(ps, _): ps; case _: null; };
                            for (ai in 0...args.length) {
                                if (!containsBareLocal(args[ai]))
                                    continue;
                                final acceptsRef = calleeParams != null && ai < calleeParams.length && calleeBody != null
                                    && isStructRefCandidateType(calleeParams[ai].t)
                                    && isReadOnlyStructParam(calleeCls, calleeField, calleeBody, calleeParams[ai].name, true, false, visited, cycleFlag);
                                if (!acceptsRef) {
                                    safe = false;
                                    return;
                                }
                            }
                        case TField(_, FInstance(c, _, calleeCf)):
                            final calleeCls = c.get();
                            final calleeField = calleeCf.get();
                            final calleeRaw = calleeField.expr();
                            final calleeBody = calleeRaw != null ? (switch (calleeRaw.expr) { case TFunction(tf): tf.expr; case _: calleeRaw; }) : null;
                            final calleeParams = switch (Context.follow(calleeField.type)) { case TFun(ps, _): ps; case _: null; };
                            for (ai in 0...args.length) {
                                if (!containsBareLocal(args[ai]))
                                    continue;
                                final acceptsRef = calleeParams != null && ai < calleeParams.length && calleeBody != null
                                    && isStructRefCandidateType(calleeParams[ai].t)
                                    && isReadOnlyStructParam(calleeCls, calleeField, calleeBody, calleeParams[ai].name, false, false, visited, cycleFlag);
                                if (!acceptsRef) {
                                    safe = false;
                                    return;
                                }
                            }
                        case _:
                            for (a in args)
                                if (containsBareLocal(a)) {
                                    safe = false;
                                    return;
                                }
                    }
                case _:
            }
            haxe.macro.TypedExprTools.iter(e, walk);
        }
        walk(body);
        final hitCycle = cycleFlag[0];
        cycleFlag[0] = savedCycle || hitCycle;
        visited.remove(visitKey);
        if (safe || !hitCycle)
            readOnlyStructParamCache.set(visitKey, safe);
        return safe;
    }

    function receiverBodyName(t:Type):String {
        return switch (Context.follow(t)) {
            case TEnum(_, _): "*self";
            case _: "self";
        };
    }

    /**
        True when the function body is exactly a return of one `Std.parseInt`
        call: the emitted rust signature must carry the lowering's signed
        `Option<i32>` result for the lowering; other Null<Int> results use
        the module's unsigned domain.
    **/
    function directParseReturn(f:ClassFuncData):Bool {
        if (f.expr == null) {
            return false;
        }
        final last = switch (f.expr.expr) {
            case TBlock(stmts): stmts.length > 0 ? stmts[stmts.length - 1] : null;
            case _: f.expr;
        };
        if (last == null) {
            return false;
        }
        switch (last.expr) {
            case TReturn(ret) if (ret != null):
                switch (ret.expr) {
                    case TCall(callee, args):
                        switch (callee.expr) {
                            case TField(_, FStatic(c, cf)):
                                return c.get().module == "Std" && cf.get().name == "parseInt" && args.length == 1;
                            case _:
                        }
                    case _:
                }
            case _:
        }
        return false;
    }

    function extractedFuncDecl(cls:ClassType, f:ClassFuncData):Array<String> {
        if (usesFreeFunctionForm(state, cls.module, f.field, f.args.length > 0 ? f.args[0].type : null)) {
            return unindentRustFunction(staticFuncDecl(cls, f));
        }
        final receiverType = types.of(f.args[0].type, false);
        return ["impl " + receiverType + " {"].concat(staticFuncDecl(cls, f, 1, true)).concat(["}"]);
    }

    function unindentRustFunction(lines:Array<String>):Array<String> {
        return [
            for (line in lines)
                StringTools.startsWith(line, "    ") ? line.substring(4) : line
        ];
    }

    /**
        A static method that returns an instantiation of a generic class
        calls that class's impl inside its body, and the impl carries the
        class-parameter Clone bounds. The method's own type parameters
        take the same bound when they reach the instantiation, so the
        body resolves against the impl. A type parameter read at a value
        boundary also clones (array element reads, returns), so the bound
        follows any such read in the body.
     */
    function staticParamBounds(f:ClassFuncData, methodParams:Array<String>):Array<String> {
        if (methodParams.length == 0)
            return methodParams;
        final reached:Array<String> = [];
        final compared:Array<String> = [];
        if (f.ret != null) {
            switch (Context.follow(f.ret)) {
                case TInst(c, ps) if (c.get().params.length > 0 && c.get().name != "Array"):
                    for (p in ps) {
                        switch (Context.follow(p)) {
                            case TInst(pc, _):
                                final pn = pc.get();
                                if (pn.kind.match(KTypeParameter(_)) && methodParams.indexOf(pn.name) >= 0) {
                                    reached.push(pn.name);
                                }
                            case _:
                        }
                    }
                case _:
            }
        }
        // A type-parameter value read clones at the boundary (array element,
        // return, push), so the parameter needs the Clone bound the emitter
        // relies on. Walk the body for any value-producing node whose type is
        // the parameter and add that parameter's name.
        if (f.expr != null) {
            function typeParamName(t:Type):Null<String> {
                return switch (Context.follow(t)) {
                    case TInst(c, _):
                        final cls = c.get();
                        cls.kind.match(KTypeParameter(_)) ? cls.name : null;
                    case _: null;
                };
            }
            function walk(e:TypedExpr):Void {
                switch (e.expr) {
                    case TLocal(_) | TArray(_, _) | TField(_, _):
                        final pn = typeParamName(e.t);
                        if (pn != null && methodParams.indexOf(pn) >= 0 && reached.indexOf(pn) < 0)
                            reached.push(pn);
                    case TBinop(OpEq | OpNotEq, l, r):
                        // A type-parameter value compared with ==/!= renders
                        // as &T (borrowed parameter), and &T == &T requires
                        // T: PartialEq.
                        for (operand in [l, r]) {
                            final pn = typeParamName(operand.t);
                            if (pn != null && methodParams.indexOf(pn) >= 0 && compared.indexOf(pn) < 0)
                                compared.push(pn);
                        }
                    case _:
                }
                haxe.macro.TypedExprTools.iter(e, walk);
            }
            walk(f.expr);
        }
        return [for (n in methodParams) compared.indexOf(n) >= 0
            ? (reached.indexOf(n) >= 0 ? n + ": Clone + PartialEq" : n + ": PartialEq")
            : (reached.indexOf(n) >= 0 ? n + ": Clone" : n)];
    }

    function returnsArgArray(f:ClassFuncData):Bool {
        if (f.expr == null)
            return false;
        return switch (f.ret) {
            case TInst(c, _) if (c.get().name == "Array"):
                final retExpr = unwrapReturn(f.expr);
                switch (retExpr.expr) {
                    case TLocal(v):
                        var isArg = false;
                        for (a in f.args) {
                            if (a.name == v.name) {
                                isArg = true;
                                break;
                            }
                        }
                        isArg;
                    case _: false;
                }
            case _: false;
        };
    }

    function findErrorOwner():String {
        if (state.errorName != null) {
            return state.errorName;
        }
        for (owner in state.payloadEnumOwners) {
            return owner;
        }
        Context.error("no error enum exists in AST for fallible function", Context.currentPos());
        return null;
    }

    /**
        Resolves the error enum owning this function's Result from what the body
        actually throws. The global names stay as the fallback for functions
        that are fallible only through helper calls.
    **/
    function resolveErrorOwner(f:ClassFuncData, cls:ClassType):{name:String, module:String, hasOverflow:Bool} {
        final key = RustEmissionState.funcKey(f.classType.module, f.field.name, f.isStatic);
        final syntheticType = state.funcErrorTypes.get(key);
        if (syntheticType != null && state.isSyntheticErrorType(syntheticType.name)) {
            return {name: syntheticType.name, module: syntheticType.module, hasOverflow: false};
        }
        if (state.funcEnumConflicts.exists(key)) {
            final synthetic = state.funcErrorTypes.get(key);
            if (synthetic != null)
                return {name: synthetic.name, module: synthetic.module, hasOverflow: false};
        }
        var unique:Null<{name:String, module:String}> = null;
        for (thrown in collectThrownPayloadEnums(f.expr)) {
            if (unique == null) {
                unique = thrown;
            } else if (unique.module != thrown.module) {
                Context.error("function throws payloads of " + unique.module + " and " + thrown.module
                    + "; the Rust lowering supports one error enum per function",
                    f.field.pos);
            }
        }
        if (unique == null) {
            // No direct throw: the error enum arrived through a call edge.
            final inherited = state.funcErrorEnums.get(key);
            if (inherited != null) {
                unique = inherited;
            }
        }
        if (f.field.name == "require" && cls.name == "Semver") {
            return {name: "SemverFault", module: cls.module, hasOverflow: false};
        }
        if (unique != null) {
            return {
                name: unique.name,
                module: emittedErrorModule(unique, cls),
                hasOverflow: state.countOverflowEnums.exists(unique.module)
            };
        }
        return {
            name: findErrorOwner(),
            module: state.errorModule != null ? state.errorModule : cls.module,
            hasOverflow: true
        };
    }

    /**
        The module the emitted error type is declared in. The registered
        payload enum module wins; a message-only exception is emitted beside
        its own declaration; otherwise the error enum uses the declaring
        class module.
    **/
    function emittedErrorModule(unique:{name:String, module:String}, cls:ClassType):String {
        if (state.payloadEnumModules.exists(RustEmissionState.identityKey(unique.module, unique.name))) {
            return state.payloadEnumModules.get(RustEmissionState.identityKey(unique.module, unique.name));
        }
        if (state.messageOnlyExceptions.exists(unique.module)
            && state.messageOnlyExceptions.get(unique.module) == unique.name) {
            return unique.module;
        }
        // A declared payload enum whose owning exception was never scanned
        // still lives in its own declared module. Returning the caller's
        // module here emits the error name into a file that never declares
        // it, so the reference reader imports a symbol that does not exist.
        return unique.module;
    }

    function collectThrownPayloadEnums(e:TypedExpr):Array<{name:String, module:String}> {
        final out:Array<{name:String, module:String}> = [];
        if (e == null) {
            return out;
        }
        // Throws of a domain the surrounding region catches do not reach
        // the signature, so the walk carries the absorbed modules.
        function walk(x:TypedExpr, absorbed:Array<String>) {
            function descend() {
                haxe.macro.TypedExprTools.iter(x, function(child) walk(child, absorbed));
            }
            switch (x.expr) {
                        case TThrow(t):
                            switch (stripDecorations(t).expr) {
                                case TNew(c, _, args) if (args.length > 0):
                                    final en = payloadEnumOfArg(args[0]);
                                    final thrown = c.get();
                                    // The registry is keyed by module, so a second
                                    // message-only exception in one Haxe module
                                    // overwrites the first. Reading the name back out
                                    // of it named the module's last registered class
                                    // for every throw in that module. Classify the
                                    // thrown class and push its own identity, which is
                                    // what scanFallibility's thrownPayloadEnum records.
                                    final messageOnly = state.messageOnlyExceptions.exists(thrown.module)
                                        && isMessageOnlyException(thrown);
                                    if (messageOnly && absorbed.indexOf(thrown.module) < 0)
                                        out.push({name: thrown.name, module: thrown.module});
                                    else if (en != null && state.exceptionPayloads.exists(RustEmissionState.identityKey(c.get().module, c.get().name))) {
                                        if (absorbed.indexOf(en.get().module) < 0)
                                            out.push({name: en.get().name, module: en.get().module});
                                    }
                                case _:
                            }
                            descend();
                case TTry(regionBody, regionCatches):
                    final caught = [for (c in regionCatches) caughtPayloadEnumModuleOf(c.v)];
                    final absorbedBody = absorbed.concat([for (m in caught) if (m != null) m]);
                    walk(regionBody, absorbedBody);
                    for (c in regionCatches) {
                        walk(c.expr, absorbed);
                    }
                case _:
                    descend();
            }
        }
        walk(e, []);
        return out;
    }

    /**
        Returns the payload enum module a catch clause handles, or null when
        the caught class carries no payload enum.
    **/
    function caughtPayloadEnumModuleOf(v:haxe.macro.Type.TVar):Null<String> {
        return switch (v.t) {
            case TInst(c, _):
                // The class's own recorded payload first: the identity-keyed
                // fallback cannot be read without the class's identity, and
                // the former module-keyed fallback could not distinguish two
                // exception classes sharing one Haxe module.
                final caught = c.get();
                final recorded = state.exceptionPayloadEnums.get(caught.module + "::" + caught.name);
                if (recorded != null)
                    return recorded.module;
                return state.exceptionPayloads.exists(RustEmissionState.identityKey(caught.module, caught.name)) ? state.exceptionPayloads.get(RustEmissionState.identityKey(caught.module, caught.name)) : null;
            case _: null;
        }
    }

    function payloadEnumOfArg(arg:TypedExpr):Null<Ref<haxe.macro.Type.EnumType>> {
        return switch (stripDecorations(arg).expr) {
            case TField(_, FEnum(en, _)): en;
            case TCall(fn, _):
                switch (stripDecorations(fn).expr) {
                    case TField(_, FEnum(en, _)): en;
                    case _: null;
                }
            case _: null;
        };
    }

    function isRecursiveClassField(cls:ClassType, name:String):Bool {
        for (field in cls.fields.get()) {
            if (field.name == name)
                return types.recursiveClassField(field.type, cls) != types.of(field.type);
        }
        return false;
    }

    function getFieldOptType(cls:ClassType, name:String):Null<String> {
        for (field in cls.fields.get()) {
            switch (field.kind) {
                case FVar(_, _) if (field.name == name):
                    return types.of(field.type);
                case _:
            }
        }
        return null;
    }

    function getFieldType(cls:ClassType, name:String):Null<Type> {
        for (field in cls.fields.get()) {
            switch (field.kind) {
                case FVar(_, _) if (field.name == name):
                    return field.type;
                case _:
            }
        }
        return null;
    }

    /** An empty sorted-map construction for a non-Option map field, or null
        when the field is not a sorted map. A nullable sorted-map parameter
        feeding a non-Option map field has no Default impl, so the absent
        value is an empty map built with the field's key comparator. **/
    function emptySortedMapFor(fieldType:Null<Type>):Null<String> {
        if (fieldType == null)
            return null;
        final params = switch (Context.follow(fieldType)) {
            case TInst(c, ps) if (c.get().name == "SortedMapTable" && ps.length == 2): ps;
            case TInst(c, ps) if (c.get().name == "SortedMap" && ps.length == 2): ps;
            case _: null;
        };
        if (params == null)
            return null;
        imports.requireType("runtime.SortedTable", "SortedTable");
        return "SortedTable::sorted_table_map_builder::<" + types.of(params[0]) + ", " + types.of(params[1]) + ">("
            + expr.sortedComparator(params[0], Context.currentPos()) + ").build()";
    }

    function instanceFuncDecl(cls:ClassType, f:ClassFuncData, hasLifetime:Bool, isTraitImpl:Bool = false, interfaceModule:Null<String> = null, interfaceName:Null<String> = null, nameOverride:Null<String> = null, isInnerHelper:Bool = false, delegateToInner:Null<String> = null):Array<String> {
        final isConstructor = f.field.name == "new";
        final snakeName = nameOverride != null ? nameOverride : (isConstructor ? "new" : RustImports.toSnakeCase(f.field.name));

        for (a in f.args) {
            expr.reserveName(a.name);
        }

        if (isConstructor) {
            final args = [
                for (a in f.args)
                    RustImports.toSnakeCase(a.name) + ": " + ctorArgType(a.type, hasLifetime, cls.params.length > 0)
            ].join(", ");
            // A throwing constructor returns Result<Self, E> through the
            // fallibility machinery; its statements render before the
            // struct literal, so the source construction invariants
            // survive on this target (feature spec 27).
            final ctorFallible = funcIsFallible(f);
            final errOwner = ctorFallible ? resolveErrorOwner(f, cls) : null;
            if (ctorFallible && errOwner != null) {
                imports.requireType(errOwner.module, errOwner.name);
            }
            expr.setFallible(ctorFallible, errOwner != null ? errOwner.name : null, errOwner != null
                && errOwner.hasOverflow ? state.overflowVariant : null, errOwner != null ? errOwner.module : null);
            final isHandleCtor = usesHandleIdentity(cls);
            if (isHandleCtor) {
                imports.require("std::rc::Rc");
                imports.require("std::cell::RefCell");
            }
            final selfTy = isHandleCtor ? "Rc<RefCell<Self>>" : "Self";
            final ret = ctorFallible ? " -> Result<" + selfTy + ", " + errOwner.name + ">" : " -> " + selfTy;
            var hasInstanceFields = false;
            for (field in cls.fields.get()) {
                switch (field.kind) {
                    case FVar(_, _):
                        var isStatic = false;
                        for (staticField in cls.statics.get()) {
                            if (staticField.name == field.name) {
                                isStatic = true;
                                break;
                            }
                        }
                        if (!isStatic) {
                            hasInstanceFields = true;
                            break;
                        }
                    case _:
                }
            }
            final constCtor = !ctorFallible && !hasInstanceFields && !isHandleCtor;
            final head = '    pub ${constCtor ? "const " : ""}fn new($args)$ret {';
            final parts = expr.constructorBody(cls, f);
            final lines = [head];
            // A constructor that uses `this` as a value (instance-method
            // receiver or bare assignment target) has no `self` in the
            // static `new()`. Build the struct into a mutable local (a fresh
            // name, since `self` is a keyword and cannot be shadowed), run
            // the body against it, and return it.
            final thisAsValue = parts.thisAsValue && !ctorFallible;
            final selfName = thisAsValue ? parts.selfLocalName : "self";
            if (thisAsValue) {
                lines.push("        let mut " + selfName + " = Self {");
            } else {
                for (l in parts.statementLines) {
                    lines.push("    " + l);
                }
                lines.push("        " + (ctorFallible
                    ? "Ok(" + (isHandleCtor ? "Rc::new(RefCell::new(Self {" : "Self {")
                    : (isHandleCtor ? "Rc::new(RefCell::new(Self {" : "Self {")));
            }
            for (a in f.args) {
                if (!hasInstanceField(cls, a.name))
                    continue;
                final sname = RustImports.toSnakeCase(a.name);
                if (parts.fieldInits.exists(a.name) && !thisAsValue) {
                    final fieldType = getFieldOptType(cls, a.name);
                    final value = parts.fieldInits.get(a.name);
                    if (fieldType != null && StringTools.startsWith(fieldType, "Option<")
                        && !StringTools.startsWith(types.of(a.type, false), "Option<")
                        && value != "None" && !StringTools.startsWith(value, "Some(")) {
                        lines.push('            $sname: Some($value),');
                    } else {
                        lines.push('            $sname: $value,');
                    }
                    continue;
                }
                final coalescingAt = DefaultArgExpander.coalescingDefaultAt(cls, f.field.name, f.args.indexOf(a));
                if (coalescingAt != null) {
                    // A sanctioned null default does not narrow the field: the
                    // normalized constructor parameter is still Option<T>.
                    // Only unwrap when the default proves that null cannot be
                    // stored (feature spec 27).
                    final keepsNull = DefaultArgExpander.coalescingCanBeNull(coalescingAt);
                    if (keepsNull) {
                        lines.push('            $sname: $sname,');
                    } else {
                        final innerType = DefaultArgExpander.withoutNull(a.type);
                        final defaultText = expr.coalescingDefaultText(coalescingAt, innerType, false);
                        lines.push('            $sname: $sname.unwrap_or($defaultText),');
                    }
                    continue;
                }
                // A String parameter borrows as &str while the field owns
                // a String; the initializer converts (feature spec 27).
                // The unit-storage twin borrows as &UStr while the field
                // owns a UString; to_ustring() converts the borrow.
                final isStringParam = types.of(a.type, true) == "&str";
                final isUStringParam = types.of(a.type, true) == "&UStr";
                final isNullableStringParam = types.of(a.type, false) == "Option<String>";
                if (isStringParam) {
                    lines.push('            $sname: ${sname}.to_string(),');
                } else if (isUStringParam) {
                    lines.push('            $sname: ${sname}.to_ustring(),');
                } else if (isNullableStringParam) {
                    final localCoalescing = DefaultArgExpander.coalescingDefaultForLocalParam(cls, f.field.name, a.name, a.name);
                    final coalescing = localCoalescing != null ? localCoalescing : DefaultArgExpander.coalescingDefaultForParam(cls, f.field.name, a.name);
                    // A coalescing parameter re-binds before the struct
                    // initializer; the rebound local already carries the
                    // narrowed field's exact type.
                    lines.push(coalescing != null ? '            $sname: $sname,' : '            $sname: match $sname { Some(v) => Some(v.to_string()), None => None },');
                } else if (isRecursiveClassField(cls, a.name)) {
                    final argType = types.of(a.type, false);
                    // The iterator spec records no callback-driven call sites
                    // in generated trees, so the optional box wrap renders as
                    // a match.
                    lines.push(StringTools.startsWith(argType,
                        "Option<") ? '            $sname: match $sname { Some(v) => Some(Rc::new(RefCell::new(v))), None => None },'
                        : '            $sname: Rc::new(RefCell::new($sname)),');
                } else {
                    final argTypeStr = types.of(a.type, false);
                    final fieldTypeStr = types.of(getFieldType(cls, a.name));
                    if (StringTools.startsWith(argTypeStr, "Option<") && !StringTools.startsWith(fieldTypeStr, "Option<")) {
                        // A nullable sorted-map parameter feeding a
                        // non-Option map field has no Default impl; the
                        // absent value is an empty map built with the
                        // field's key comparator, and a present argument
                        // keeps its table. (NullableMapParamFieldInit)
                        final emptyMap = emptySortedMapFor(getFieldType(cls, a.name));
                        if (emptyMap != null)
                            lines.push('            $sname: $sname.unwrap_or($emptyMap),');
                        else
                            lines.push('            $sname: $sname.unwrap_or_default(),');
                    } else if (thisAsValue && !isTypeCopy(a.type)) {
                        // The body runs after the struct literal, so a
                        // non-Copy parameter the body still reads must not be
                        // moved into the literal; clone it there instead.
                        lines.push('            $sname: $sname.clone(),');
                    } else {
                        // A generic class constructor borrows its type
                        // parameter (RustType parameter face) while the field
                        // owns the value; the impl Clone bound supplies the
                        // initializer clone. (GenericCtorParamClone)
                        if (cls.params.length > 0 && RustType.isTypeParam(a.type)) {
                            lines.push('            $sname: $sname.clone(),');
                        } else {
                            lines.push('            $sname,');
                        }
                    }
                }
            }
            // Fields the constructor initializes from their own
            // expressions, and fields with no constructor assignment at
            // all; a getter-only property renders no storage (feature
            // spec 27).
            for (field in cls.fields.get()) {
                switch (field.kind) {
                    case FVar(_, _):
                        if (field.name != "new" && !hasArg(f.args, field.name) && !isGetterOnlyProperty(field)) {
                            final sname = RustImports.toSnakeCase(field.name);
                            if (thisAsValue) {
                                // The body-computed field initializer runs
                                // after the body, against the self local; the
                                // literal slot starts from Default (or an
                                // empty sorted map, which has no Default).
                                final emptyMap = emptySortedMapFor(field.type);
                                lines.push('            $sname: ' + (emptyMap != null ? emptyMap : "Default::default()") + ',');
                                continue;
                            }
                            final init = parts.fieldInits.exists(field.name) ? parts.fieldInits.get(field.name) : switch (field.type) {
                                case TAbstract(a, _) if (a.get().name == "Int"): "0";
                                case TInst(c, _) if (c.get().name == "BytesBuffer"): "BytesBuffer::new()";
                                case _: "Default::default()";
                            };
                            final ownedInit = switch (Context.follow(field.type)) {
                                case TInst(c, _) if (c.get().name == "String" && StringTools.startsWith(init, "\"")): init + ".to_string()";
                                case _: init;
                            };
                            // A shared implementor field stores the shared
                            // handle; the initializer wraps once here.
                            // (ClassHandleShare)
                            final sharedInit = sharedImplementorField(field.type)
                                && !StringTools.startsWith(ownedInit, "Rc::new(RefCell::new(")
                                && ownedInit != "Default::default()"
                                && ownedInit != "None" ? "Rc::new(RefCell::new(" + ownedInit + "))" : ownedInit;
                            final fieldType = types.of(field.type);
                            final wrappedInit = StringTools.startsWith(fieldType, "Option<")
                                && init != "None" && !StringTools.startsWith(sharedInit, "Some(")
                                && !StringTools.startsWith(sharedInit, "match ") ? "Some(" + sharedInit + ")" : sharedInit;
                            lines.push('            $sname: $wrappedInit,');
                        }
                    case _:
                }
            }
            // A PhantomData marker field names a type parameter no stored
            // field references; the literal supplies its zero-sized value.
            // (GenericCtorParamMarker)
            for (p in unusedMarkerParams(cls))
                lines.push("            __phantom_" + p.toLowerCase() + ": core::marker::PhantomData,");
            if (thisAsValue) {
                lines.push("        };");
                if (parts.handleName != null) {
                    imports.require("std::rc::Rc");
                    imports.require("std::cell::RefCell");
                    lines.push("        let " + parts.handleName + " = Rc::new(RefCell::new(" + selfName + "));");
                }
                for (l in parts.statementLines) {
                    lines.push("    " + l);
                }
                // Body-computed field initializers run after the body,
                // against the self local (both param-named and non-param).
                for (field in cls.fields.get()) {
                    switch (field.kind) {
                        case FVar(_, _):
                            if (parts.fieldInits.exists(field.name)) {
                                final sname = RustImports.toSnakeCase(field.name);
                                final writeTarget = parts.handleName != null ? parts.handleName + '.borrow_mut().' + sname : selfName + '.' + sname;
                                lines.push('            ' + writeTarget + ' = ' + parts.fieldInits.get(field.name) + ';');
                            }
                        case _:
                    }
                }
                imports.require("std::rc::Rc");
                imports.require("std::cell::RefCell");
                lines.push("        return " + (parts.handleName != null ? parts.handleName : (isHandleCtor ? "Rc::new(RefCell::new(" + selfName + "))" : selfName)) + ";");
            } else {
                lines.push("        " + (ctorFallible
                    ? (isHandleCtor ? "})))" : "})")
                    : (isHandleCtor ? "}))" : "}")));
            }
            lines.push("    }");
            return lines;
        }

        final interfaceShape = isTraitImpl ? state.interfaceMethodShapes.get(RustEmissionState.interfaceMethodKey(
            interfaceModule != null ? interfaceModule : f.classType.module,
            interfaceName != null ? interfaceName : cls.name,
            f.field.name)) : null;
        final isMutating = interfaceShape != null ? interfaceShape.isMutating : isMethodMutating(f);
        // The sorted-table builder transfers its boxed comparator into the
        // immutable table, so its build method consumes the builder instead
        // of moving that box out of a shared borrow.
        final consumesSelf = cls.module == "runtime.SortedTable" && f.field.name == "build";
        final selfParam = f.isStatic && isTraitImpl ? "" : (consumesSelf ? "self" : (usesHandleIdentity(cls) && !isTraitImpl ? "this: &Rc<RefCell<Self>>" : (isMutating ? "&mut self" : "&self")));
        final coalescedParams:Map<String, Bool> = [];
        for (site in DefaultArgExpander.coalescingSitesForFunction(f.expr)) {
            coalescedParams.set(site.parameter, true);
        }
        final otherArgs = [
            for (a in f.args) {
                var pType = paramType(a.type, f.field.name, a.name);
                // A hand-rolled face spelling UString/UStr registers the
                // runtime types the same way types.of does. (RawFaceImport)
                if (pType.indexOf("UStr") >= 0)
                    imports.requireType("runtime.UString", "UStr");
                if (pType.indexOf("UString") >= 0)
                    imports.requireType("runtime.UString", "UString");
                if (argIsMutated(f.expr, a.name) && StringTools.startsWith(pType, "&Vec<")) pType = "&mut " + pType.substr(1);
                else if (argIsMutated(f.expr, a.name) && isMutableRefParamType(a.type) && !StringTools.startsWith(pType, "Rc<RefCell<")) pType = "&mut " + pType;
                else if (interfaceShape == null
                    && isNullArrayParamType(a.type)
                    && StringTools.startsWith(pType, "Option<Vec<")
                    && isReadOnlyNullArrayParam(cls, f.field, f.expr, a.name, f.isStatic, isTraitImpl)) {
                    pType = optVecRefTypeName(pType);
                } else if (interfaceShape == null
                    && isStructRefCandidateType(a.type)
                    && !StringTools.startsWith(pType, "&")
                    && !StringTools.startsWith(pType, "Rc<")
                    && !StringTools.startsWith(pType, "Box<")
                    && !StringTools.startsWith(pType, "Option<")
                    && !StringTools.startsWith(pType, "Vec<")
                    && !StringTools.startsWith(pType, "dyn ")
                    && !StringTools.startsWith(pType, "UString")
                    && !StringTools.startsWith(pType, "UStr")
                    && !StringTools.startsWith(pType, "Sorted")
                    && isReadOnlyStructParam(cls, f.field, f.expr, a.name, f.isStatic, isTraitImpl)) {
                    pType = "&" + pType;
                }
                expr.setArgType(a.name, pType);
                final mentioned = argIsMentioned(f.expr, a.name) || coalescedParams.exists(a.name);
                (mentioned ? "" : "_") + RustImports.toSnakeCase(a.name) + ": " + pType;
            }
        ].join(", ");
        final allArgs = selfParam.length == 0 ? otherArgs : (otherArgs.length > 0 ? selfParam + ", " + otherArgs : selfParam);

        final isFallible = interfaceShape != null ? interfaceShape.isFallible : funcIsFallible(f);
        final errOwner = isFallible && interfaceShape != null && interfaceShape.errorName != null
            ? {name: interfaceShape.errorName, module: interfaceShape.errorModule, hasOverflow: false}
            : (isFallible ? resolveErrorOwner(f, cls) : null);
        if (isFallible && errOwner != null) {
            imports.requireType(errOwner.module, errOwner.name);
        }
        expr.setFallible(isFallible, errOwner != null ? errOwner.name : null, errOwner != null
            && errOwner.hasOverflow ? state.overflowVariant : null, errOwner != null ? errOwner.module : null);

        final rawRetType = methodReturnType(f.ret, f.field.name);
        final retType = isFallible ? 'Result<$rawRetType, ${errOwner.name}>' : rawRetType;
        final ret = retType == "()" ? "" : " -> " + retType;
        // @:allow members use crate visibility so allowed cross-module
        // references compile; trait impls stay unmarked per Rust rules.
        final isGetterAccessor = StringTools.startsWith(f.field.name, "get_") && [
            for (field in cls.fields.get())
                if (field.name == f.field.name.substring("get_".length) && isGetterOnlyProperty(field)) field
        ].length > 0;
        final vis = isTraitImpl ? "" : (f.field.isPublic || isGetterAccessor ? "pub " : (f.field.meta.has(":allow") ? "pub " : ""));
        final methodParams = collectMethodTypeParams(f, [for (p in cls.params) p.name]);
        final methodGenericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
        // The handle ABI takes `this: &Rc<RefCell<Self>>` on every method,
        // including the ones whose body never reads it; rustc flags those as
        // unused_variables. The parameter is part of the calling convention, so
        // allow it per method and keep the name (the body may still refer
        // to `this` through paths the AST scan does not see). (HandleAbiThis)
        final thisAllow = (selfParam.indexOf("this: &Rc<RefCell<Self>>") >= 0) ? "#[allow(unused_variables)] " : "";
        final head = '    ${thisAllow}${vis}fn ${snakeName}${methodGenericStr}($allArgs)$ret {';

        expr.setReturnUnsigned(rawRetType == "u32");
        expr.setReturnTypeName(rawRetType);
        expr.setReturnType(f.ret);
        EmitSink.record("FUNC", f.field.pos, snakeName + "(");
        final argNamesStr = [for (a in f.args) (argIsMentioned(f.expr, a.name) || coalescedParams.exists(a.name) ? "" : "_") + RustImports.toSnakeCase(a.name)].join(", ");
        // A thin delegation forwards to the shared inner helper: the concrete
        // method borrows the handle, the direct impl passes self through.
        // (InnerHelperDelegation)
        final innerCall = (isTraitImpl ? "self" : "this") + (isTraitImpl ? "" : (isMutating ? ".borrow_mut()" : ".borrow()")) + "." + delegateToInner + "(" + argNamesStr + ")";
        // A fallible interface method whose concrete body never throws
        // forwards the inner helper's plain value through Ok(...) so the
        // direct impl matches the trait's Result return. A concrete body that
        // throws a different fault maps the inner helper's error into the
        // interface union via the generated From impl, so the variant need not
        // be named; same-fault delegations return the Result directly.
        // (InnerHelperFallibility)
        final delegatedBody = if (isFallible && !funcIsFallible(f)) {
            "Ok(" + innerCall + ")";
        } else if (isFallible && interfaceShape != null && errOwner != null && funcIsFallible(f)) {
            final innerOwner = resolveErrorOwner(f, cls);
            (innerOwner != null && innerOwner.name != errOwner.name) ? innerCall + ".map_err(|e| e.into())" : innerCall;
        } else innerCall;
        // An escaping interface method lowers full-body concrete on the
        // handle; its struct trait impl cannot recover the Rc from &mut Self
        // (unsizing-canonical forbids it), and no dyn dispatch reaches it, so
        // the body fails closed with a diagnostic panic. (EscapingTraitImplFailClosed)
        final escapingMethod = isTraitImpl && state.escapingHandleMethods.exists(RustEmissionState.funcKey(cls.module, f.field.name, false));
        final body = escapingMethod
            ? ["panic!(\"" + cls.name + "::" + f.field.name + ": this trait method requires handle identity and cannot run through a bare trait-object (&mut Self). Call it on the concrete handle (Rc<RefCell<" + cls.name + ">) instead. The dyn " + (interfaceName != null ? interfaceName : cls.name) + " dispatch path is not wired.\")"]
            : delegateToInner != null
                ? [delegatedBody]
                : expr.functionBody(cls, f, isTraitImpl, isInnerHelper);
        return [head].concat(body.map(l -> "    " + l)).concat(["    }"]);
    }

    /**
        The Rc<RefCell<T>> wrapper delegation for a plain-class trait
        implementation: each interface method forwards to the bare struct
        impl through a borrow, so the handle satisfies the trait object.
        (ClassParamHandle)
    **/
    /**
        The adapter type + trait impl for a gated shared-interface
        implementor: the slot holds Rc<RefCell<C__HandleAdapter>>, and each
        interface method delegates to the concrete handle-receiver method
        through the stored handle. The slot call borrows the adapter's
        RefCell while the body borrows the class's own, so the two borrows
        never overlap. (TraitIdentityAdapter)
    **/
    function handleAdapterTraitImpl(cls:ClassType, ifaceCls:ClassType, ordinaryFuncs:Array<ClassFuncData>, implGenerics:String, genericStr:String):Array<String> {
        final lines:Array<String> = [];
        final adapterName = cls.name + "__HandleAdapter";
        imports.require("std::rc::Rc");
        imports.require("std::cell::RefCell");
        // One adapter struct serves every interface the class implements;
        // emit its definition once and add one trait impl per interface.
        final adapterKey = cls.module + "::" + cls.name;
        if (!state.emittedAdapterStructs.exists(adapterKey)) {
            state.emittedAdapterStructs.set(adapterKey, true);
            lines.push("");
            lines.push("#[derive(Clone)]");
            // The double underscore cannot collide with a Haxe class name, so
            // the adapter keeps it and silences the naming lint. (HandleAdapterName)
            lines.push("#[allow(non_camel_case_types)]");
            lines.push("pub struct " + adapterName + implGenerics + "(pub Rc<RefCell<" + cls.name + genericStr + ">>);");
        }
        lines.push("");
        lines.push("impl" + implGenerics + " " + ifaceCls.name + " for " + adapterName + genericStr + " {");
        lines.push("    fn __haxe_type_name(&self) -> &'static str {");
        lines.push("        \"" + cls.module + "." + cls.name + "\"");
        lines.push("    }");
        lines.push("    fn as_any(&self) -> &dyn std::any::Any {");
        lines.push("        self");
        lines.push("    }");
        final ifaceCloneable = state.sealedCloneInterfaces.exists(ifaceCls.module + "::" + ifaceCls.name);
        if (ifaceCloneable) {
            lines.push("    fn clone_box(&self) -> Box<dyn " + ifaceCls.name + "> {");
            lines.push("        Box::new(self.clone())");
            lines.push("    }");
        }
        for (f in ordinaryFuncs) {
            if (f.field.name == "new")
                continue;
            var inIface = false;
            for (ifField in ifaceCls.fields.get())
                if (ifField.name == f.field.name) {
                    inIface = true;
                    break;
                }
            if (!inIface)
                continue;
            lines.push("");
            final snakeName = RustImports.toSnakeCase(f.field.name);
            final interfaceShape = state.interfaceMethodShapes.get(RustEmissionState.interfaceMethodKey(ifaceCls.module, ifaceCls.name, f.field.name));
            final isMutating = interfaceShape != null ? interfaceShape.isMutating : isMethodMutating(f);
            final selfParam = isMutating ? "&mut self" : "&self";
            final otherArgs = [for (a in f.args) RustImports.toSnakeCase(a.name) + ": " + paramType(a.type, f.field.name, a.name)].join(", ");
            final allArgs = otherArgs.length > 0 ? selfParam + ", " + otherArgs : selfParam;
            final isFallible = interfaceShape != null ? interfaceShape.isFallible : funcIsFallible(f);
            final errOwner = isFallible && interfaceShape != null && interfaceShape.errorName != null
                ? {name: interfaceShape.errorName, module: interfaceShape.errorModule, hasOverflow: false}
                : (isFallible ? resolveErrorOwner(f, cls) : null);
            if (isFallible && errOwner != null)
                imports.requireType(errOwner.module, errOwner.name);
            final rawRetType = methodReturnType(f.ret, f.field.name);
            final retType = isFallible && errOwner != null ? "Result<" + rawRetType + ", " + errOwner.name + ">" : rawRetType;
            final ret = retType == "()" ? "" : " -> " + retType;
            final methodParams = collectMethodTypeParams(f, [for (p in cls.params) p.name]);
            final methodGenericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
            lines.push("    fn " + snakeName + methodGenericStr + "(" + allArgs + ")" + ret + " {");
            final argNames = [for (a in f.args) RustImports.toSnakeCase(a.name)].join(", ");
            final delegatedCall = cls.name + "::" + snakeName + "(&self.0"
                + (argNames.length > 0 ? ", " + argNames : "") + ")";
            final concreteFallible = funcIsFallible(f);
            final body = isFallible && errOwner != null
                ? (concreteFallible ? delegatedCall + ".map_err(" + errOwner.name + "::from)" : "Ok(" + delegatedCall + ")")
                : delegatedCall;
            lines.push("        " + body);
            lines.push("    }");
        }
        lines.push("}");
        return lines;
    }

    function rcHandleTraitImpl(cls:ClassType, ifaceCls:ClassType, ordinaryFuncs:Array<ClassFuncData>):Array<String> {
        final lines:Array<String> = [];
        lines.push("\nimpl " + ifaceCls.name + " for Rc<RefCell<" + cls.name + ">> {");
        lines.push("    fn __haxe_type_name(&self) -> &'static str {");
        lines.push("        \"" + cls.module + "." + cls.name + "\"");
        lines.push("    }");
        lines.push("    fn as_any(&self) -> &dyn std::any::Any {");
        lines.push("        self");
        lines.push("    }");
        final ifaceCloneable = state.sealedCloneInterfaces.exists(ifaceCls.module + "::" + ifaceCls.name);
        if (ifaceCloneable) {
            lines.push("    fn clone_box(&self) -> Box<dyn " + ifaceCls.name + "> {");
            lines.push("        Box::new(self.clone())");
            lines.push("    }");
        }
        for (f in ordinaryFuncs) {
            if (f.field.name == "new")
                continue;
            var inIface = false;
            for (ifField in ifaceCls.fields.get())
                if (ifField.name == f.field.name) {
                    inIface = true;
                    break;
                }
            if (!inIface)
                for (ifField in ifaceCls.statics.get())
                    if (ifField.name == f.field.name) {
                        inIface = true;
                        break;
                    }
            if (!inIface)
                continue;
            final snakeName = RustImports.toSnakeCase(f.field.name);
            final interfaceShape = state.interfaceMethodShapes.get(RustEmissionState.interfaceMethodKey(ifaceCls.module, ifaceCls.name, f.field.name));
            final isMutating = interfaceShape != null ? interfaceShape.isMutating : isMethodMutating(f);
            final selfParam = "&self";
            final otherArgs = [for (a in f.args) RustImports.toSnakeCase(a.name) + ": " + paramType(a.type, f.field.name, a.name)].join(", ");
            final allArgs = otherArgs.length > 0 ? selfParam + ", " + otherArgs : selfParam;
            final isFallible = interfaceShape != null ? interfaceShape.isFallible : funcIsFallible(f);
            final errOwner = isFallible && interfaceShape != null && interfaceShape.errorName != null
                ? {name: interfaceShape.errorName, module: interfaceShape.errorModule, hasOverflow: false}
                : (isFallible ? resolveErrorOwner(f, cls) : null);
            if (isFallible && errOwner != null)
                imports.requireType(errOwner.module, errOwner.name);
            final rawRetType = methodReturnType(f.ret, f.field.name);
            final retType = isFallible && errOwner != null ? "Result<" + rawRetType + ", " + errOwner.name + ">" : rawRetType;
            final ret = retType == "()" ? "" : " -> " + retType;
            final methodParams = collectMethodTypeParams(f, [for (p in cls.params) p.name]);
            final methodGenericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
            final argNames = [for (a in f.args) RustImports.toSnakeCase(a.name)].join(", ");
            final borrow = isMutating ? "self.borrow_mut()" : "self.borrow()";
            lines.push("    fn " + snakeName + methodGenericStr + "(" + allArgs + ")" + ret + " {");
            final delegatedCall = borrow + "." + snakeName + "(" + argNames + ")";
            // An interface slot can be fallible while the concrete method is
            // not (Haxe lets a non-throwing method satisfy a throwing one);
            // then the raw concrete result wraps in Ok, with no map_err.
            // (RcHandleTraitFallible)
            final concreteFallible = funcIsFallible(f);
            final body = isFallible && errOwner != null
                ? (concreteFallible ? delegatedCall + ".map_err(" + errOwner.name + "::from)" : "Ok(" + delegatedCall + ")")
                : delegatedCall;
            lines.push("        " + body);
            lines.push("    }");
        }
        lines.push("}");
        return lines;
    }

    /**
        Type parameters a method signature introduces beyond its class's
        own: collected from the argument and return types in appearance
        order. The generic builder statics of the sorted-table resident
        are the source of these.
    **/
    function collectMethodTypeParams(f:ClassFuncData, classParamNames:Array<String>):Array<String> {
        final found:Array<String> = [];
        function walk(t:Null<Type>):Void {
            if (t == null) {
                return;
            }
            switch (Context.follow(t)) {
                case TInst(c, ps):
                    final cls = c.get();
                    switch (cls.kind) {
                        case KTypeParameter(_):
                            if (classParamNames.indexOf(cls.name) < 0 && found.indexOf(cls.name) < 0) {
                                found.push(cls.name);
                            }
                        case _:
                    }
                    for (p in ps)
                        walk(p);
                case TAbstract(_, ps) | TEnum(_, ps) | TType(_, ps):
                    for (p in ps)
                        walk(p);
                case TFun(fargs, fret):
                    for (a in fargs)
                        walk(a.t);
                    walk(fret);
                case _:
            }
        }
        for (a in f.args) {
            walk(a.type);
        }
        walk(f.ret);
        return found;
    }

    function isBytesType(t:Type):Bool {
        return switch (t) {
            case TInst(c, _) if (c.get().module == "haxe.io.Bytes"): true;
            case TType(d, _) if (d.get().module == "haxe.io.Bytes"): true;
            case _: false;
        };
    }

    /** Whether the type names a concrete class implementing a registered
        shared interface; such fields store the shared handle.
        (ClassHandleShare) */
    public static function sharedImplementorField(t:Type):Bool {
        final inner = DefaultArgExpander.withoutNull(t);
        return switch (Context.follow(inner)) {
            case TInst(c, _):
                final cc = c.get();
                !cc.isInterface && Lambda.exists(cc.interfaces, i -> {
                    final ic = i.t.get();
                    ic.isInterface && isSharedInterface(ic);
                });
            case _: false;
        };
    }

    function hasInstanceField(cls:ClassType, name:String):Bool {
        for (field in cls.fields.get()) {
            switch (field.kind) {
                case FVar(_, _) if (field.name == name && !isGetterOnlyProperty(field)):
                    return true;
                case _:
            }
        }
        return false;
    }

    function hasArg(args:Array<reflaxe.data.ClassFuncArg>, name:String):Bool {
        for (a in args) {
            if (a.name == name)
                return true;
        }
        return false;
    }

    function paramType(t:Type, funcName:String, paramName:String):String {
        if (funcName == "readAscii" || funcName == "ensureRemaining") {
            return "u32";
        }
        if (funcName == "writeU16") {
            return "u16";
        }
        if (funcName == "writeU32") {
            return "u32";
        }
        if (funcName == "writeAscii") {
            return "&UStr";
        }
        return types.of(t, true);
    }

    function methodReturnType(t:Type, funcName:String):String {
        if (funcName == "readU16")
            return "u16";
        if (funcName == "readU32")
            return "u32";
        if (funcName == "readF64" || funcName == "readF32" || funcName == "readF16")
            return "crate::TiqianFloat";
        if (funcName == "readAscii")
            return "UString";
        if (funcName == "remaining" || funcName == "consumed")
            return "u32";
        if (funcName == "ensureRemaining")
            return "()";
        return types.functionReturnOf(t);
    }

    function isMethodMutating(f:ClassFuncData):Bool {
        final name = f.field.name;
        if (name == "parse" || name == "value" || name == "string" || name == "number" || name == "word" || name == "skip" || name == "takeCode") {
            return true;
        }
        if (name == "readU16" || name == "readU32" || name == "readF64" || name == "readF32" || name == "readF16" || name == "readAscii"
            || name == "writeU16" || name == "writeU32" || name == "writeF64" || name == "writeF32" || name == "writeF16" || name == "writeAscii") {
            return true;
        }
        if (name == "finish" || name == "bump") {
            return true;
        }
        return bodyMutatesSelf(f.expr);
    }

    /**
        Whether the field body writes through the receiver: a field of
        `this` assigned, an element of an own-field array assigned, or a
        mutating array method called on an own-field array. The
        name list above stays for the extern reader and writer faces;
        this walk covers declared classes, whose storage the resident
        runtime tables own.
    **/
    public static function fieldWritesReceiver(cf:ClassField):Bool {
        return bodyMutatesSelf(cf.expr());
    }

    /**
        Names of resident mutators whose extern declarations have no Haxe
        body. This keeps shared-field receiver lowering borrowed only when the
        call actually writes through the receiver.
    **/
    /** True for the sorted-table builder terminators that consume the
        builder by value: a shared (Mutex-guarded) receiver must clone
        through the guard before such a call. (SharedClosureArrays) */
    public static function methodConsumesSelf(cf:ClassField):Bool {
        return cf.name == "build";
    }

    public static function methodWritesReceiver(cf:ClassField):Bool {
        if (fieldWritesReceiver(cf))
            return true;
        return switch (cf.name) {
            case "addByte" | "add" | "addChar" | "set" | "blit" | "fill" | "put" | "update" | "writeU16" | "writeU32" | "writeF64" | "writeF32" | "writeF16" | "writeAscii": true;
            case "push" | "insert" | "pop" | "shift" | "unshift" | "remove" | "removeAt" | "splice" | "reverse" | "sort" | "finish" | "getBytes": true;
            case _: false;
        };
    }

    static function bodyMutatesSelf(body:Null<TypedExpr>):Bool {
        if (body == null) {
            return false;
        }
        var mutates = false;
        function walk(e:TypedExpr) {
            switch (e.expr) {
                case TBinop(OpAssign, lhs, _) | TBinop(OpAssignOp(_), lhs, _) | TUnop(OpIncrement | OpDecrement, _, lhs):
                    if (ownFieldRoot(lhs)) {
                        mutates = true;
                    }
                case TCall(fn, _):
                    switch (fn.expr) {
                        case TField(subj, FInstance(_, _, cf) | FAnon(cf)):
                            final n = cf.get().name;
                            if (n == "addByte" || n == "add" || n == "addChar" || n == "set" || n == "blit" || n == "fill" || n == "put" || n == "update"
                                || n == "writeU16" || n == "writeU32" || n == "writeF64" || n == "writeF32" || n == "writeF16" || n == "writeAscii"
                                || n == "push" || n == "insert" || n == "pop" || n == "shift" || n == "unshift" || n == "remove" || n == "removeAt"
                                || n == "splice" || n == "reverse" || n == "sort" || n == "finish" || n == "getBytes") {
                                if (ownFieldRoot(subj)) {
                                    mutates = true;
                                }
                            }
                            // A call to a method on self delegates the
                            // mutation check to the callee: if the
                            // called method mutates self, the caller
                            // does too. The visited set breaks cycles.
                            if (!mutates && subj != null && ownFieldRoot(subj)) {
                                final key = cf.get().name;
                                final visiting = mutationVisited;
                                if (!visiting.exists(key)) {
                                    visiting.set(key, true);
                                    final body = cf.get().expr();
                                    if (body != null && bodyMutatesSelf(body))
                                        mutates = true;
                                    // The break-recursion entry guards only
                                    // the active recursion chain: leaving it
                                    // set poisons every later independent
                                    // query for the same method name.
                                    visiting.remove(key);
                                }
                            }
                        case _:
                    }
                case _:
            }
            haxe.macro.TypedExprTools.iter(e, walk);
        }
        walk(body);
        return mutates;
    }

    // Whether an expression reads storage rooted at `this`: the
    // receiver itself, or a field or array read whose subject recurses
    // back to it.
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

    function funcIsFallible(f:ClassFuncData):Bool {
        if (f.expr == null)
            return false;
        // The preScan fixpoint owns fallibility: direct throws, runtime-shim
        // calls, u32 length writes, and inheritance through call edges all
        // appear in the registry.
        if (state.funcErrorEnums.exists(RustEmissionState.funcKey(f.classType.module, f.field.name, f.isStatic))) {
            return true;
        }
        // Local re-check of direct fallibility on the body as emitted; the
        // registry cannot fall behind this without a compile error following.
        // Region bodies absorb the domains their clauses catch (features/06).
        var throwsOrCallsFallible = false;
        function walk(e:TypedExpr, absorbed:Array<String>) {
            function descend() {
                haxe.macro.TypedExprTools.iter(e, function(child) walk(child, absorbed));
            }
            switch (e.expr) {
                case TThrow(t):
                    switch (stripDecorations(t).expr) {
                        case TNew(c, _, args) if (args.length > 0):
                            final en = payloadEnumOfArg(args[0]);
                            final messageOnly = state.messageOnlyExceptions.get(c.get().module);
                            if (messageOnly != null) {
                                if (absorbed.indexOf(c.get().module) < 0) {
                                    throwsOrCallsFallible = true;
                                }
                            } else if (en != null && state.exceptionPayloads.exists(RustEmissionState.identityKey(c.get().module, c.get().name))) {
                                if (absorbed.indexOf(en.get().module) < 0) {
                                    throwsOrCallsFallible = true;
                                }
                            } else if (!state.exceptionPayloads.exists(RustEmissionState.identityKey(c.get().module, c.get().name))) {
                                throwsOrCallsFallible = true;
                            }
                        case _:
                            throwsOrCallsFallible = true;
                    }
                    descend();
                case TCall(fn, callArgs):
                    switch (fn.expr) {
                        case TField(_, FInstance(cc, _, cf)) | TField(_, FStatic(cc, cf)):
                            final calleeEnum = state.funcErrorEnums.get(RustEmissionState.funcKey(cc.get().module, cf.get().name, switch (fn.expr) {
                                case TField(_, FStatic(_, _)): true;
                                case _: false;
                            }));
                            if (calleeEnum != null && absorbed.indexOf(calleeEnum.module) < 0) {
                                throwsOrCallsFallible = true;
                            }
                            if (isStringBufFaultOp(cc.get().module, cf.get().name)) {
                                // stdlib/08: the buffer checks end the owner
                                // in std.UStringFault unless a region absorbs it.
                                final payload = state.exceptionPayloads.get(RustEmissionState.identityKey("std.UStringException", "UStringException"));
                                final faultModule = payload != null ? payload : "std.UStringFault";
                                if (absorbed.indexOf(faultModule) < 0) {
                                    throwsOrCallsFallible = true;
                                }
                            }
                            if (RustEmissionState.runtimeShimIsFallible(cf.get().name)) {
                                if (!(state.errorModule != null && absorbed.indexOf(state.errorModule) >= 0)) {
                                    throwsOrCallsFallible = true;
                                }
                            }
                            if (isLengthConversion(cf.get().name, callArgs)) {
                                if (!(state.errorModule != null && absorbed.indexOf(state.errorModule) >= 0)) {
                                    throwsOrCallsFallible = true;
                                }
                            }
                        case _:
                    }
                    descend();
                case TTry(regionBody, regionCatches):
                    final caught = [for (c in regionCatches) caughtPayloadEnumModuleOf(c.v)];
                    final absorbedBody = absorbed.concat([for (m in caught) if (m != null) m]);
                    walk(regionBody, absorbedBody);
                    for (c in regionCatches) {
                        walk(c.expr, absorbed);
                    }
                case _:
                    descend();
            }
        }
        walk(f.expr, []);
        return throwsOrCallsFallible;
    }

    /**
        Recognizes writeU32(x.length): the Rust lowering narrows the count
        through u32::try_from(x)?, so the call makes its owner fallible
        regardless of the Haxe signature.
    **/
    /**
        stdlib/08: add, addChar, and toString on std.StringBuf carry the
        unpaired-surrogate check, so a call makes its owner fallible in
        std.UStringFault like a std.UString construction check.
    **/
    function isStringBufFaultOp(module:String, calleeName:String):Bool {
        if (module != "std.StringBuf" && module != "StringBuf") {
            return false;
        }
        return calleeName == "add" || calleeName == "addChar" || calleeName == "toString";
    }

    function isLengthConversion(calleeName:String, args:Array<TypedExpr>):Bool {
        if (calleeName != "writeU32" || args.length != 1) {
            return false;
        }
        return switch (stripDecorations(args[0]).expr) {
            case TField(_, fa):
                switch (fa) {
                    case FInstance(_, _, cf) | FStatic(_, cf) | FAnon(cf) | FClosure(_, cf): cf.get().name == "length";
                    case FEnum(_, ef): ef.name == "length";
                    case FDynamic(n): n == "length";
                }
            case _: false;
        }
    }

    public function testFuncDecl(cls:ClassType, f:ClassFuncData):Array<String> {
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
        final snake = RustImports.toSnakeCase(f.field.name);
        // A test entry always lowers to testlib::run / testlib::record_not_applicable,
        // so the import is unconditional. Light the TestCore extern so the test
        // runtime emits alongside the entry points; a bundle without the extern
        // would otherwise leave the import dangling (E0432); lighting it also
        // emits the runtime the call needs. (TestEntryEmitsRuntime)
        final testExtern = RuntimeResidents.externsOf("runtime.TestCore")[0];
        state.shimsUsed.set(testExtern, true);
        imports.require("crate::runtime::test as testlib");
        if (TestApplicability.isExcluded(f.field, "rust")) {
            // The test declares this target in its except argument: the
            // entry does not run the body and writes the not-applicable
            // record instead, so the id stays in the cross-target set
            // (feature spec 19).
            return [
                "#[test]",
                'fn $snake() {',
                '    testlib::record_not_applicable("${escapeRustString(id)}", "${escapeRustString(runnerName)}");',
                "}"
            ];
        }
        // Tests are the error boundary: a fault inside one is a recorded
        // failure, so the body lowers as infallible and fallible callees
        // unwrap through the catch_unwind harness.
        expr.setFallible(false);
        expr.setReturnTypeName("()");
        final body = expr.functionBody(cls, f);
        final indented = body.map(l -> "    " + l);
        // The wrapper below names testlib directly, so this decl owns the
        // import; assertion lowering inside the body only adds test_core.
        return [
            "#[test]",
            'fn $snake() {',
            '    testlib::run("${escapeRustString(id)}", "${escapeRustString(runnerName)}", || {',
        ].concat(indented).concat(["    });", "}"]);
    }

    static function escapeRustString(s:String):String {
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
            else
                out.add(c);
        }
        return out.toString();
    }

    // ------------------------------------------------------------------
    // Enums
    // ------------------------------------------------------------------

    public function enumDecl(en:EnumType, options:Array<EnumOptionData>):String {
        final sorted = PolicyQueries.sortedEnumOptions(options);
        // A payload-free enum is a plain discriminant: every value is Copy,
        // so branches and helper parameters pass it by value.
        var allPlain = true;
        for (o in sorted) {
            if (o.args.length > 0) {
                allPlain = false;
                break;
            }
        }
        final allEnumEq = allPlain || (function() { for (o in sorted) for (arg in o.args) if (!RustType.isEqType(arg.type)) return false; return true; })();
        final allEnumHash = allPlain || (function() { for (o in sorted) for (arg in o.args) if (!RustType.isHashType(arg.type)) return false; return true; })();
        final deriveAttr = allPlain ? "#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]" : "#[derive(Debug, Clone, PartialEq" + (allEnumEq ? ", Eq" : "") + (allEnumHash ? ", Hash" : "") + ")]";
        EmitSink.record("TYPE", en.pos, "derive(");
        EmitSink.record("TYPE", en.pos, "pub enum " + en.name);
        final lines = [deriveAttr, "pub enum " + en.name + " {"];
        for (o in sorted) {
            if (o.args.length == 0) {
                lines.push("    " + RustImports.toUpperCamelCase(o.name) + ",");
            } else {
                final params = [
                    for (arg in o.args)
                        RustImports.toSnakeCase(arg.name) + ": " + (EnumCycleDetector.isCyclic(en) ? types.recursiveEnumField(arg.type,
                            en) : types.of(arg.type))
                ].join(", ");
                lines.push("    " + RustImports.toUpperCamelCase(o.name) + " { " + params + " },");
            }
        }
        // Fault conversions registered while lowering fallible callees: each
        // grows a wrapping variant so `?` names a real constructor. The Debug
        // derive covers the Display arm because the payload fault derives it.
        final growth = state.enumGrowthFor(en.name, en.module);
        final maxIndex = sorted.length > 0 ? sorted[sorted.length - 1].field.index + 1 : 0;
        if (growth != null) {
            for (item in growth)
                lines.push("    " + item.variant + "(Box<" + item.calleePath + ">),");
        }
        lines.push("}");
        // An enum with a direct Float field needs a manual Hash impl because
        // f32/f64 have no Hash. (DataClassFloatHash)
        final hasEnumFloat = (function() { for (o in sorted) for (arg in o.args) if (RustType.isDirectFloatType(arg.type)) return true; return false; })();
        if (hasEnumFloat) {
            lines.push("impl core::hash::Hash for " + en.name + " {");
            lines.push("    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {");
            lines.push("        match self {");
            for (o in sorted) {
                final variant = RustImports.toUpperCamelCase(o.name);
                if (o.args.length == 0) {
                    lines.push("            " + en.name + "::" + variant + " => {},");
                } else {
                    final params = [for (arg in o.args) RustImports.toSnakeCase(arg.name)];
                    lines.push("            " + en.name + "::" + variant + " { " + params.join(", ") + " } => {");
                    for (arg in o.args) {
                        final fname = RustImports.toSnakeCase(arg.name);
                        lines.push("                " + (RustType.isDirectFloatType(arg.type)
                    ? "core::hash::Hash::hash(&" + RustType.canonicalFloatHashBits(fname, true) + ", state)"
                    : RustType.isNullableFloatType(arg.type)
                        ? nullableFloatHash(fname)
                        : fname + ".hash(state)") + ";");
                    }
                    lines.push("            }");
                }
            }
            if (growth != null)
                lines.push("            _ => {},");
            lines.push("        }");
            lines.push("    }");
            lines.push("}");
        }
        if (allPlain) {
            lines.push("");
            lines.push("pub fn compare_" + RustImports.toSnakeCase(en.name) + "(a: &" + en.name + ", b: &" + en.name + ") -> i32 {");
            lines.push("    if a == b { return 0; }");
            lines.push("    fn rank(v: &" + en.name + ") -> i32 {");
            lines.push("        match v {");
            for (o in sorted)
                lines.push("            " + en.name + "::" + RustImports.toUpperCamelCase(o.name) + " => " + o.field.index + ",");
            lines.push("        }");
            if (growth != null)
                for (item in growth)
                    lines.push('            ${en.name}::${item.variant}(_) => ${maxIndex},');
            lines.push("    }");
            lines.push("    rank(a) - rank(b)");
            lines.push("}");
        }
        if (!allPlain) {
            lines.push("");
            lines.push("impl " + en.name + " {");
            lines.push("    pub fn to_string(&self) -> String {");
            lines.push("        match self {");
            for (o in sorted) {
                final args = [for (arg in o.args) RustImports.toSnakeCase(arg.name)];
                if (args.length == 0)
                    lines.push('            ${en.name}::${RustImports.toUpperCamelCase(o.name)} => "${o.name}".to_string(),');
                else {
                    final params = [for (arg in o.args) RustImports.toSnakeCase(arg.name)];
                    final values = [for (i in 0...o.args.length) enumOperand(o.args[i].type, params[i], 0, true)];
                    lines.push('            ${en.name}::${RustImports.toUpperCamelCase(o.name)} { ${params.join(", ")} } => format!("${o.name}(${[for(a in params) a + "={}"].join(", ")})", ${values.join(", ")}),');
                }
            }
            
            if (growth != null)
                for (item in growth)
                    lines.push('            ${en.name}::${item.variant}(inner) => format!("{:?}", inner),');

            if (growth != null)
                for (item in growth)
                    lines.push('            ${en.name}::${item.variant}(inner) => format!("{:?}", inner),');
lines.push("        }");
            lines.push("    }");
            lines.push("}");
        }
        if (allPlain) {
            lines.push("");
            lines.push("impl " + en.name + " {");
            lines.push("    pub fn to_string(&self) -> String {");
            lines.push("        match self {");
            for (o in sorted)
                lines.push('            ${en.name}::${RustImports.toUpperCamelCase(o.name)} => "${o.name}".to_string(),');
            lines.push("        }");
            lines.push("    }");
            lines.push("}");
        }
        final use = EnumQueryExpander.usage(en);
        if (allPlain && use != null) {
            lines.push("");
            lines.push('impl ${en.name} {');
            if (use.collection)
                lines.push('    pub const ALL: [${en.name}; ${sorted.length}] = ['
                    + [for (o in sorted) '${en.name}::${RustImports.toUpperCamelCase(o.name)}'].join(", ") + '];');
            if (use.name) {
                lines.push("    pub fn name(&self) -> &'static str {");
                lines.push("        match self {");
                for (o in sorted)
                    lines.push('            ${en.name}::${RustImports.toUpperCamelCase(o.name)} => "${o.name}",');
                
                if (growth != null)
                    for (item in growth)
                        lines.push('            ${en.name}::${item.variant}(inner) => "${item.calleeName}",');
lines.push("        }");
                lines.push("    }");
            }
            if (use.lookup) {
                imports.requireType("runtime.UString", "UStr");
                lines.push('    pub fn from_name(name: &UStr) -> Option<${en.name}> {');
                lines.push("        match name.to_utf8_lossy().as_str() {");
                for (o in sorted)
                    lines.push('            "${o.name}" => Some(${en.name}::${RustImports.toUpperCamelCase(o.name)}),');
                lines.push("            _ => None,");
                lines.push("        }");
                lines.push("    }");
            }
            lines.push("}");
        }
        return lines.join("\n");
    }

    // ------------------------------------------------------------------
    // Typedefs (features/03)
    // ------------------------------------------------------------------

    public function typedefDecl(def:DefType):String {
        switch (def.type) {
            case TAnonymous(anonRef):
                final fields = PolicyQueries.sortedAnonFields(anonRef);
                final fieldLines = [
                    for (field in fields)
                        '    pub ${RustImports.toSnakeCase(field.name)}: ${types.of(field.type)},'
                ];
                final fieldsHash = (function() { for (field in fields) if (!RustType.isHashType(field.type)) return false; return true; })();
                // The Eq query matches the enum path (enumAllEq treats a record
                // typedef as Eq when its fields are): an enum whose payload nests
                // this struct derives Eq, so the struct must derive it too.
                final fieldsEq = (function() { for (field in fields) if (!RustType.isEqType(field.type)) return false; return true; })();
                final allPartialEq = RustType.fieldsAllPartialEq(fields);
                final recordDebug = (function() {
                    for (field in fields)
                        if (!isDebugTypeDepth(field.type, 0, null, state.sealedCloneInterfaces, null)) return false;
                    return true;
                })();
                final deriveTraits = recordDebug ? ["Debug", "Clone"] : ["Clone"];
                if (isAllCopy(fields)) deriveTraits.push("Copy");
                if (allPartialEq) deriveTraits.push("PartialEq");
                if (allPartialEq && fieldsEq) deriveTraits.push("Eq");
                if (allPartialEq && fieldsHash) deriveTraits.push("Hash");
                final deriveAttr = "#[derive(" + deriveTraits.join(", ") + ")]";
                final structStr = [deriveAttr, 'pub struct ${def.name} {', fieldLines.join("\n"), "}"].join("\n");

                // A record with a Float field derives PartialEq but not Hash
                // (f32/f64 have no Hash). Generate a manual canonical Hash impl
                // so the record can key a Map or nest in a hashed enum variant.
                // (P-13 record-float-hash)
                final hasRecordFloat = (function() { for (field in fields) if (RustType.isDirectFloatType(field.type) || RustType.isNullableFloatType(field.type)) return true; return false; })();
                final allRecordHashWithFloat = (function() { for (field in fields) if (!RustType.isHashTypeWithFloat(field.type)) return false; return true; })();
                var recordHashImpl = "";
                if (hasRecordFloat && allRecordHashWithFloat && RustType.fieldsAllPartialEq(fields)) {
                    final rname = def.name;
                    recordHashImpl = "\n\nimpl Eq for " + rname + " {}\nimpl core::hash::Hash for " + rname + " {\n    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {\n";
                    for (field in fields) {
                        final rfname = RustImports.toSnakeCase(field.name);
                        recordHashImpl += "        " + (RustType.isDirectFloatType(field.type)
                            ? "core::hash::Hash::hash(&" + RustType.canonicalFloatHashBits("self." + rfname, false) + ", state)"
                            : RustType.isNullableFloatType(field.type)
                                ? nullableFloatHash("self." + rfname)
                                : "self." + rfname + ".hash(state)") + ";\n";
                    }
                    recordHashImpl += "    }\n}";
                }

                if (isStructKeyCandidate(fields)) {
                    // The comparator matches the resident table signature,
                    // fn(&K, &K) -> i32: integer fields order the signed
                    // 32-bit domain through the byte re-interpretation shared
                    // with the resident direct-Int rule, boolean fields use
                    // the trichotomy directly, string fields reuse the
                    // resident string walk, nested structures call their
                    // comparator.
                    final fnName = "compare_" + RustImports.toSnakeCase(def.name);
                    final cmpLines = ['pub fn $fnName(a: &${def.name}, b: &${def.name}) -> i32 {'];
                    for (f in fields) {
                        final fieldSnake = RustImports.toSnakeCase(f.name);
                        switch (Context.follow(f.type)) {
                            case TAbstract(a, _) if (a.get().name == "Int"):
                                // Haxe Int is signed 32-bit while business
                                // modules store it as u32. The u32/i32 byte
                                // identity orders the source signed value
                                // through the same re-interpretation the
                                // direct-Int builder rule and the dataClass
                                // IntegerOrder rule emit; a raw u32 comparison
                                // reverses every negative value and the signed
                                // 32-bit extremes.
                                cmpLines.push('    let cmp_$fieldSnake = ' + cmpToI32(signedI32("a." + fieldSnake) + ".cmp(&" + signedI32("b." + fieldSnake) + ")") + ';');
                                cmpLines.push('    if cmp_$fieldSnake != 0 { return cmp_$fieldSnake; }');
                            case TAbstract(a, _) if (a.get().name == "Bool"):
                                cmpLines.push('    let cmp_$fieldSnake = if a.$fieldSnake < b.$fieldSnake { -1 } else if a.$fieldSnake > b.$fieldSnake { 1 } else { 0 };');
                                cmpLines.push('    if cmp_$fieldSnake != 0 { return cmp_$fieldSnake; }');
                            case TInst(c, _) if (c.get().name == "String"):
                                state.shimsUsed.set("std.SortedMap", true);
                                imports.requireType("runtime.SortedTable", "SortedTable");
                                cmpLines.push('    let cmp_$fieldSnake = SortedTable::sorted_table_compare_strings(a.$fieldSnake.as_ustr(), b.$fieldSnake.as_ustr());');
                                cmpLines.push('    if cmp_$fieldSnake != 0 { return cmp_$fieldSnake; }');
                            case _:
                                switch (f.type) {
                                    case TType(innerDef, _):
                                        final innerCmp = "compare_" + RustImports.toSnakeCase(innerDef.get().name);
                                        imports.requireType(innerDef.get().module, innerCmp);
                                        cmpLines.push('    let cmp_$fieldSnake = $innerCmp(&a.$fieldSnake, &b.$fieldSnake);');
                                        cmpLines.push('    if cmp_$fieldSnake != 0 { return cmp_$fieldSnake; }');
                                    case _:
                                }
                        }
                    }
                    cmpLines.push('    0');
                    cmpLines.push("}");
                    return structStr + recordHashImpl + "\n\n" + cmpLines.join("\n");
                }

                return structStr + recordHashImpl;
            case TType(_, _):
                return 'pub type ${def.name} = ${types.of(def.type)};';
            case _:
                return null;
        }
    }

    function isAllClone(fields:Array<ClassVarData>, root:Null<ClassType> = null):Bool {
        for (f in fields) {
            if (f.isStatic)
                continue;
            // A shared interface lowers to Rc<RefCell<dyn Trait>>, which is
            // always Clone regardless of the trait's clone_box sealing, so
            // it keeps the owner's Clone derive. (SharedInterfaceClone)
            final sharedIface = switch (Context.follow(f.field.type)) {
                case TInst(c, _): final cls = c.get(); cls.isInterface && isSharedInterface(cls);
                case _: false;
            };
            if (sharedIface)
                continue;
            if (!isCloneTypeDepth(f.field.type, 0, root, state.sealedCloneInterfaces, null))
                return false;
        }
        return true;
    }

    function isAllDebug(fields:Array<ClassVarData>, root:Null<ClassType> = null):Bool {
        for (f in fields)
            if (!f.isStatic && !isDebugTypeDepth(f.field.type, 0, root, state.sealedCloneInterfaces, null))
                return false;
        return true;
    }

    static function isDebugTypeDepth(t:Type, depth:Int, root:Null<ClassType>, sealedCloneInterfaces:Map<String, Bool>, selfIfaceKey:Null<String>):Bool {
        return switch (Context.follow(t)) {
            case TAbstract(a, params):
                final abs = a.get();
                if (ValueTypeSupport.isMarkedAbstract(abs)) true
                else if ((abs.name == "Int" || abs.name == "Bool" || abs.name == "Float") && params.length == 0) true
                else if (abs.name == "ReadOnlyArray" && params.length == 1) isDebugTypeDepth(params[0], depth, root, sealedCloneInterfaces, selfIfaceKey)
                else if (abs.name == "Null" && params.length == 1) isDebugTypeDepth(params[0], depth, root, sealedCloneInterfaces, selfIfaceKey)
                else if ((abs.pack.join(".") == "std" && abs.name == "ReadOnlyArray") && params.length == 1) isDebugTypeDepth(params[0], depth, root, sealedCloneInterfaces, selfIfaceKey)
                else if ((abs.name == "Map" || abs.name == "haxe.ds.Map") && params.length == 2) {
                    var all = true;
                    for (p in params) if (!isDebugTypeDepth(p, depth, root, sealedCloneInterfaces, selfIfaceKey)) all = false;
                    all;
                } else if ((abs.name == "SortedMap" || abs.name == "SortedSet") && params.length >= 1) false
                else isDebugTypeDepth(haxe.macro.TypeTools.applyTypeParameters(abs.type, abs.params, params), depth + 1, root, sealedCloneInterfaces, selfIfaceKey);
            case TEnum(_): true;
            case TInst(c, params):
                final cls = c.get();
                final n = cls.name;
                if (root != null && cls.module == root.module && cls.name == root.name) true
                else if (cls.kind.match(KTypeParameter(_))) true
                else if (n == "String" || n == "StringBuf") true
                else if (n == "Array" && params.length == 1) isDebugTypeDepth(params[0], depth, root, sealedCloneInterfaces, selfIfaceKey)
                else if (n == "HashMap" && params.length == 2) {
                    var all = true;
                    for (p in params) if (!isDebugTypeDepth(p, depth, root, sealedCloneInterfaces, selfIfaceKey)) all = false;
                    all;
                } else if (n == "SortedMapTable" || n == "SortedSetTable" || n == "SortedMapTableBuilder" || n == "SortedSetTableBuilder" || n == "SortedMap" || n == "SortedSet" || n == "SortedMapBuilder" || n == "SortedSetBuilder") false
                else if (cls.isInterface) false
                else if (cls.meta.has(":dataClass")) dataClassFieldsAllDebug(cls, depth, root, sealedCloneInterfaces, selfIfaceKey)
                else if (cls.module == "std" || cls.module.indexOf("haxe.") == 0) false
                else false;
            case TFun(_): false;
            case TType(d, params): isDebugTypeDepth(haxe.macro.TypeTools.applyTypeParameters(d.get().type, d.get().params, params), depth, root, sealedCloneInterfaces, selfIfaceKey);
            case TAnonymous(anon):
                var all = true;
                for (f in anon.get().fields) if (!isDebugTypeDepth(f.type, depth + 1, root, sealedCloneInterfaces, selfIfaceKey)) all = false;
                all;
            case TLazy(f): isDebugTypeDepth(f(), depth, root, sealedCloneInterfaces, selfIfaceKey);
            case _: false;
        };
    }

    static function dataClassFieldsAllDebug(cls:ClassType, depth:Int, root:Null<ClassType>, sealedCloneInterfaces:Map<String, Bool>, selfIfaceKey:Null<String>):Bool {
        if (depth > 8) return false;
        for (f in cls.fields.get()) {
            switch (f.kind) {
                case FMethod(_): continue;
                case _:
            }
            if (!isDebugTypeDepth(f.type, depth + 1, root, sealedCloneInterfaces, selfIfaceKey)) return false;
        }
        return true;
    }

    /**
        Whether a class lowers to a struct that derives Clone: every instance
        field is Clone-capable and the class carries no class params. Used by
        the compiler pre-scan to decide whether a sealed interface's whole
        implementor set can take a Clone supertrait.
    **/
    public static function isCloneableClass(cls:ClassType, sealedCloneInterfaces:Map<String, Bool>, selfIfaceKey:Null<String> = null):Bool {
        if (cls.params.length > 0)
            return false;
        for (f in cls.fields.get()) {
            switch (f.kind) {
                case FMethod(_):
                    continue;
                case _:
            }
            if (!isCloneTypeDepth(f.type, 0, cls, sealedCloneInterfaces, selfIfaceKey))
                return false;
        }
        return true;
    }

    function isCloneType(t:Type):Bool {
        return isCloneTypeDepth(t, 0, null, state.sealedCloneInterfaces, null);
    }

    static function isCloneTypeDepth(t:Type, depth:Int, root:Null<ClassType>, sealedCloneInterfaces:Map<String, Bool>, selfIfaceKey:Null<String>):Bool {
        // Mutually recursive types form a cycle here; treat the cycle as
        // Clone-capable the same way a direct self-reference is (Box<Self>);
        // the recursion stops at the depth guard.
        if (depth > 64) return true;
        return switch (Context.follow(t)) {
            case TAbstract(a, params): // `follow` unwraps Null<T> but keeps plain abstracts, so
                // ReadOnlyArray must recurse into its element type here.
                // A @:valueType abstract lowers to a single-field tuple struct
                // that always derives Clone (RustDecl.valueTypeDecl), so a
                // value-type field keeps its owner's derive.
                if (ValueTypeSupport.isMarkedAbstract(a.get()))
                    true
                else if (["Int", "Bool", "Float"].indexOf(a.get().name) >= 0
                    && params.length == 0) true
                else if (a.get().name == "ReadOnlyArray" && params.length == 1 && isCloneTypeDepth(params[0], depth, root, sealedCloneInterfaces, selfIfaceKey)) true
                else if ((a.get().name == "SortedSet" || a.get().name == "SortedMap") && params.length >= 1 && (function() {
                        for (p in params) if (!isCloneTypeDepth(p, depth, root, sealedCloneInterfaces, selfIfaceKey)) return false;
                        return true;
                    })()) true
                else
                    // A plain abstract lowers to its underlying type
                    // through RustType.of, so it is Clone-capable exactly
                    // when that underlying type is. Business string
                    // abstracts (FontFaceId and peers) reach this arm.
                    isCloneTypeDepth(haxe.macro.TypeTools.applyTypeParameters(a.get().type, a.get().params, params), depth + 1, root, sealedCloneInterfaces, selfIfaceKey);
            case TEnum(_):
                // Every generated enum derives Clone at its declaration
                // site, so an enum-typed field keeps its owner's derive.
                true;
            case TInst(c, params):
                final cls = c.get();
                final n = cls.name;
                // A recursive self-reference lowers to Box<Self>, which is
                // always Clone, so it keeps the owner's derive without
                // recursing to the depth cap.
                if (root != null && cls.module == root.module && cls.name == root.name)
                    true
                else if (cls.kind.match(KTypeParameter(_))) true else if (n == "String" || n == "SortedSet" || n == "SortedMap" || n == "StringBuf") true else if (n == "SortedMapTable" || n == "SortedSetTable") (function() {
                    // The resident sorted tables derive Clone when their
                    // key and value params are Clone-capable.
                    for (p in params) if (!isCloneTypeDepth(p, depth, root, sealedCloneInterfaces, selfIfaceKey)) return false;
                    return true;
                })() else if (n == "Array") params.length == 1 && isCloneTypeDepth(params[0], depth, root, sealedCloneInterfaces, selfIfaceKey) else if (n == "HashMap" && params.length == 2) (function() {
                    // std.HashMap lowers to std::collections::HashMap, which is
                    // Clone when its key and value types are. Without this arm
                    // the gate misses a Clone-capable field set and the owner
                    // loses its derive while read sites still clone it.
                    // (StdHashMapClone)
                    for (p in params) if (!isCloneTypeDepth(p, depth, root, sealedCloneInterfaces, selfIfaceKey)) return false;
                    return true;
                })() else if (cls.isInterface)
                    sealedCloneInterfaces.exists(cls.module + "::" + cls.name) || (selfIfaceKey != null && selfIfaceKey == cls.module + "::" + cls.name) else if (cls.meta.has(":dataClass"))
                    dataClassFieldsAllClone(cls, depth, root, sealedCloneInterfaces, selfIfaceKey) else plainClassAllClone(cls, depth, root, sealedCloneInterfaces, selfIfaceKey);
            case TFun(_):
                true;
            case TType(d, params): isCloneTypeDepth(haxe.macro.TypeTools.applyTypeParameters(d.get().type, d.get().params, params), depth, root, sealedCloneInterfaces, selfIfaceKey);
            case TAnonymous(anon):
                var all = true;
                for (f in anon.get().fields)
                    if (!isCloneTypeDepth(f.type, depth + 1, root, sealedCloneInterfaces, selfIfaceKey))
                        all = false;
                all;
            case _: false;
        };
    }

    /**
        A nested data class keeps its owner's derive(Clone) when its own
        instance fields are Clone-capable; the depth cap keeps a cyclic
        alias chain from recursing forever.
    **/
    static function dataClassFieldsAllClone(cls:ClassType, depth:Int, root:Null<ClassType>, sealedCloneInterfaces:Map<String, Bool>, selfIfaceKey:Null<String>):Bool {
        if (depth > 8)
            return false;
        // `fields` lists instance members only; statics live on `statics`.
        for (f in cls.fields.get()) {
            switch (f.kind) {
                case FMethod(_):
                    continue;
                case _:
            }
            if (!isCloneTypeDepth(f.type, depth + 1, root, sealedCloneInterfaces, selfIfaceKey))
                return false;
        }
        return true;
    }

    /**
        Whether a class module holds a lowered record whose instance fields
        StructEqDerive may inspect. The runtime, std, and compiled business
        namespaces qualify; foreign modules and the Haxe standard library do
        not, so a foreign class with no inspectable fields never counts as
        PartialEq.
    **/
    public static function usesUnqualifiedCodecStaticName(cls:ClassType):Bool {
        return StringTools.endsWith(cls.name, "Codec") || StringTools.endsWith(cls.name, "Sort");
    }

    public static function isRecordModule(module:String):Bool {
        return module.indexOf("haxe.") != 0
            && module.indexOf("std.") != 0;
    }

    /**
        A plain class lowers to a struct that derives Clone when its instance
        fields are Clone-capable and it carries no class params and no
        self-construction static. Mirror that gate here so a @:dataClass or
        array holding a plain-class value keeps the derive that the read-site
        `.clone()` calls depend on.
    **/
    static function plainClassAllClone(cls:ClassType, depth:Int, root:Null<ClassType>, sealedCloneInterfaces:Map<String, Bool>, selfIfaceKey:Null<String>):Bool {
        if (depth > 8)
            return false;
        // Only business classes join the plain-class descent; std/haxe
        // wrappers keep their explicit Clone list above.
        if (!isRecordModule(cls.module))
            return false;
        if (cls.params.length > 0 || StaticFieldHelper.hasSelfConstructionStatic(cls))
            return false;
        for (f in cls.fields.get()) {
            switch (f.kind) {
                case FMethod(_):
                    continue;
                case _:
            }
            if (!isCloneTypeDepth(f.type, depth + 1, root, sealedCloneInterfaces, selfIfaceKey))
                return false;
        }
        return true;
    }

    function isAllCopy(fields:Array<ClassField>):Bool {
        for (f in fields) {
            if (!isTypeCopy(f.type))
                return false;
        }
        return true;
    }

    function isTypeCopy(t:Type):Bool {
        return switch (t) {
            case TAbstract(a, _): final n = a.get().name; n == "Int" || n == "Bool" || n == "Float";
            case TType(d, _):
                switch (d.get().type) {
                    case TAnonymous(anon):
                        isAllCopy(anon.get().fields);
                    case _: false;
                }
            case TLazy(fn):
                isTypeCopy(fn());
            case _: false;
        };
    }

    function isStructKeyCandidate(fields:Array<ClassField>):Bool {
        return PolicyQueries.isStructKeyCandidate(fields);
    }

    function isFieldKeyCandidate(t:Type):Bool {
        return PolicyQueries.isFieldKeyCandidate(t);
    }
}
#end

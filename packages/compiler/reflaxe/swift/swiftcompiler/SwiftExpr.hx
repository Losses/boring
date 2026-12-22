package swiftcompiler;

#if (macro || reflaxe_runtime)
import AssetModules;
import haxe.macro.Context;
import haxe.macro.Expr.Binop;
import haxe.macro.Expr.Unop;
import haxe.macro.Type;
import haxe.macro.Type.FieldAccess;
import haxe.macro.Type.TypedExpr;
import haxe.macro.TypedExprTools;
import reflaxe.data.ClassFuncData;
import ExpressionPredicates;
import LoweredValue.Lowered;
import LoweredValue.Presence;
import PolicyQueries;
import SourceComparisonAnalysis;
import SourceComparisonAnalysis.SourceRecordNode;
import SourceComparisonAnalysis.SourceComparisonShape;
import swiftcompiler.SwiftComparisonPlan;
import swiftcompiler.SwiftComparisonPlan.SwiftComparisonPlanResult;
import SourceComparisonAnalysis.SourceComparisonRequest;
import ExpressionBlockNorm;
import ConstantFold;
import ConstantFold.FoldedReal;
import AssignTargetPlan;
import AssignTargetPlan.AssignTargetFieldKind;
import PolicyQueries.StdStringCategory;
import PolicyQueries.Int64Op;
import PolicyQueries.VariantArmStep;
import PolicyQueries.EnumQueryStep;
import FusionPlan;
import FusionPlan.FusionStep;
import VarFusionPlan;
import ValueTypeSupport;
import ValueTypePlan;
import ValueTypeSupport.ValueTypeOperator;
import swiftcompiler.SwiftArrayBoundary.SwiftArrayOptionality;
import swiftcompiler.SwiftArrayBoundary.SwiftArrayPresenceFact;
import swiftcompiler.SwiftArrayBoundary.SwiftArrayPreparedOperand;
import swiftcompiler.SwiftArrayBoundary.SwiftArrayStorage;
import Destination.Destination;
import Destination.DestinationRole;
import swiftcompiler.SwiftParameterPlan.SwiftParameterDecision;
import swiftcompiler.SwiftParameterPlan.SwiftParameterDefaultMode;
import EmitSink;

/**
    Statement and expression lowering from the Haxe typed AST to Swift.
    Every lowering is named after the ruling that requires it and derives
    from the shapes the typer and the pipeline expander produce (counted
    loops arrive as two hidden TVar statements plus a TWhile; the loop
    variable is captured through a post-increment of the hidden counter).

    - features/09 IntervalLoopRecognition: the counted loop re-emits as
      `for i in stride(from: a, to: b, by: 1)`. Stride reads both bounds
      once and yields an empty range when the bound precedes the start.
      The length hoist and allocation clamp used by the TS target have no
      Swift equivalent: `a..<b` would trap on a negative decoded count,
      while stride handles it.
    - features/09 CountedFillLowering: a fresh `[T]()` filled by a
      counted loop whose body only stores elements (indexed store or one
      append) reserves the bound once and appends. Array value semantics
      make a let-bound array structurally read-only, so the decode read-only
      handling used by the TS target has no Swift equivalent.
    - stdlib/03 enum lowering: variants become cases of an Equatable
      enum; construct comparisons read as `==`; variant switches lower as
      a switch statement over the cases.
    - stdlib/04 ConstantAsciiFold: writeAscii of an all-ASCII constant
      of width 4 or 2 folds to writeU32/writeU16 of the packed
      big-endian word.
    - stdlib/01: haxe.io.Bytes.get(i) lowers to an Int32-wrapped UInt8
      array index read; haxe.io.FPHelper bit conversions lower to the
      runtime helpers (stdlib/05).
    - features/06 plus the numbers ruling: a call that can throw takes
      the `try` marker at its statement, and every try region closes with
      a bare rethrow arm because typed catch patterns never exhaust;
      Haxe `/` on two Int operands yields Float, so it widens to Double;
      `>>>` reinterprets through the bit-pattern initializers because
      `UInt32(Int32)` traps on a negative argument.
**/
class SwiftExpr {
    // EnumCycleDetector classification is shared by PolicyQueries.
    final imports:SwiftImports;
    final types:SwiftType;

    /** True while emitting a function whose return type is ReadOnlyArray. */
    var decodeBoundary:Bool = false;

    /** Enum-capture locals mapped to the payload expression they stand for. */
    final subst:Map<Int, String> = [];

    /** Locals reassigned after their declaration; emitted with var. */
    final mutated:Map<Int, Bool> = [];

    /** Names written in the scanned body; parameter names are recorded directly. */
    final mutatedNames:Map<String, Bool> = [];

    /** Locals backed by the FPHelper high/low boundary object. */
    final fpInt64Halves:Map<Int, Bool> = [];

    /**
        Locals whose initializer is optional while the declared type is
        plain: the pipeline expander types a get()-initialized bucket as
        the plain value, and Swift infers the optional from the
        initializer. Value uses of such locals unwrap.
    **/
    final optionalInferred:Map<Int, Bool> = [];

    /** Locals initialized from a character code call whose result is known non-optional. */
    final nonOptionalInferred:Map<Int, Bool> = [];

    /** Locals whose emitted declaration annotation is optional. */
    final optionalAnnotated:Map<Int, Bool> = [];

    /**
        Parameters whose Swift signature is plain despite a Null-typed Haxe
        parameter: a constant default supplies the value, so the optional
        wrapper never reaches the signature and value uses must not unwrap.
    **/
    final nonOptionalDeclared:Map<Int, Bool> = [];

    /** Locals proven non-null by an enclosing guard; value uses unwrap. */
    final narrowedLocals:Map<Int, Bool> = [];

    /** Locals shadowed by an 'if let x = x' guard; their proven value reads
        render as bare non-optional bindings (Swift has no smart-cast). */
    final ifLetShadowedLocals:Map<Int, Bool> = [];

    /** Guard-proven non-null member paths, for narrowing derived locals. */
    var narrowedAccess:Array<TypedExpr> = [];

    /** Rendered constructor arguments available to defaults that read parameters. */
    var constructorParameterValues:Null<Map<String, String>> = null;

    /**
        Rendered call-site arguments per callee parameter name, active
        while one call's coalescing defaults render. A registered
        default that reads an earlier parameter is written for the
        callee body, where that parameter is a local binding; the call
        site has no such binding, so the read resolves against the
        argument this call passes for it. (OmittedDefaultReads)
    **/
    var callParameterValues:Null<Map<String, String>> = null;

    final coalescingLocals:Map<Int, Bool> = [];
    var currentFuncReturnsOptional:Bool = false;
    var currentFuncReturnsFloat:Bool = false;

    /** Names used by parameters and locals; generated names avoid them. */
    final usedNames:Map<String, Bool> = [];

    /** Local declarations that `localName` may rename; parameters stay raw. */
    final localDeclIds:Map<Int, Bool> = [];

    // Locals whose binding the full method body never reads: their
    // declarations take the underscore name Swift treats as intentionally
    // unused. (UnusedLocalNaming)
    final swiftUnusedLocals:Map<Int, Bool> = [];
    // Declarations the typer shares with a later for binding: the loop
    // re-initializes the var and every read sits inside the loop, so the
    // declaration line drops. (ForSharedBindingDeclaration)
    final swiftShadowedLocals:Map<Int, Bool> = [];
    // Locals whose declaration renders an optional annotation (a Null
    // wrapper or a null-literal initializer): their reads compare against
    // nil live. (NonOptionalNilComparison)
    final optionalBindingLocals:Map<Int, Bool> = [];
    // Locals compared against null in the enclosing function body keep their
    // optional Swift annotation even when initialized from a non-null expression.
    final localsComparedToNull:Map<Int, Bool> = [];

    /** Stable Swift container representation selected by each local declaration. */
    final localArrayBindingStorages:Map<Int, SwiftArrayStorage> = [];

    final parameterPlansByLocal:Map<Int, SwiftParameterDecision> = [];

    /** Local function bodies by variable id, for call-site fallibility. */
    final localFunctions:Map<Int, TypedExpr> = [];

    /** Local function variable ids whose body can throw. */
    final localFunctionThrows:Map<Int, Bool> = [];

    /** Swift name chosen for each local; a duplicate Haxe name mints a
        distinct Swift name here. */
    final assignedLocalNames:Map<Int, String> = [];

    /** Active runtime renderers for cyclic enum stringification. */
    final enumStringNaming:EnumStringHelperNaming = new EnumStringHelperNaming();

    /** Catch variables in scope, keyed by TVar id (features/06). */
    final catchVars:Map<Int, Bool> = [];

    /** Counted-loop variables use Swift's native Int stride index type. */
    final rangeLoopVars:Map<Int, Bool> = [];

    final hiddenNames:Map<Int, String> = [];
    var hiddenCounter:Int = 0;

    /** Fresh names for the trailing-unit reads of stdlib/08 checks. */
    var stringBufTailCounter:Int = 0;

    /** Fresh names for the guarded put of a nullable SortedMap value. */
    var nullablePutCounter:Int = 0;

    /** Nesting depth for reserved enum payload binding names (_p0, _p1_0, ...). */
    var payloadScopeDepth:Int = 0;

    /**
        Declarations of inout call arguments materialized into temporary
        locals while the current call renders; the call wrapper folds them
        into an immediately-invoked closure around the call text.
    **/
    var inoutTemps:Array<String> = [];

    /** Fresh names for materialized inout temporaries. */
    var inoutTempCounter:Int = 0;

    /**
        Lifetime brackets collected while the current call renders. A bridged
        C argument whose conversion needs a scope (a C string or a buffer
        pointer) renders as the bound name inside the call; the whole call text
        is wrapped once the argument list is complete, because the bracket has
        to enclose the call that consumes the pointer.
    **/
    var scopedBridges:Array<{value:String, scope:String, bound:String}> = [];

    /** Fresh names for the values a lifetime bracket binds. */
    var scopedBridgeCounter:Int = 0;

    /**
        Locals initialized from a SortedMap/SortedSet builder's `get`:
        Haxe treats the retrieved value as a reference into the builder, so a
        later mutation of the local must be written back to the builder.
        Swift arrays are value types, so the generator emits the write-back
        itself. Maps local id to the builder expression and key expression.
    **/
    final builderBacked:Map<Int, {builder:TypedExpr, key:TypedExpr}> = [];

    /**
        String locals built only through `+=` accumulation and never used as a
        method/field receiver. They lower to a [UInt16] builder: per-character
        appends become O(1) amortized array pushes (versus O(n) native-String
        copies that make reverse/zeros quadratic), and a value use decodes the
        buffer once. (StringAccumulatorBuilder)
    **/
    final stringAccumulators:Map<Int, Bool> = [];

    /** Function context used to distinguish a sanctioned coalescing site. */
    var currentClass:Null<ClassType> = null;

    var currentField:Null<String> = null;
    var currentLocalName:Null<String> = null;

    /** Return type of the function currently being lowered; null outside function context. */
    var currentReturnType:Null<Type> = null;
    var nonThrowingClosureDepth:Int = 0;
    var suppressHostEdgeCapture = false;
    /** Depth of enclosing Swift rethrows operators (??, ||, &&) that already emit an outer `try`. */
    var suppressResultPropTryDepth:Int = 0;

    public function new(imports:SwiftImports, types:SwiftType) {
        this.imports = imports;
        this.types = types;
    }

    /** Records the ordinary runtime dependency for an emitted Haxe array. */
    function arrayRuntimeText(text:String):String {
        imports.runtime(SwiftRuntime.ARRAY_CLASS);
        return text;
    }

    public function reserveName(name:String):Void {
        usedNames.set(name, true);
    }

    /** Binds a declaration parameter to its native receiver name. */
    public function bindLocalName(v:TVar, name:String):Void {
        subst.set(v.id, name);
    }

    public function setDecodeBoundary(value:Bool):Void {
        decodeBoundary = value;
    }

    /** Expression entry for callers holding a bare typed expression. */
    public function expressionOf(e:TypedExpr):String {
        return expr(e);
    }

    /** Entry at statement scope for framework-initiated compiles. */
    public function topLevelStatements(e:TypedExpr):String {
        beginLocalScope();
        scanLocals(e);
        scanUnusedLocals(e);
        resolveLocalFunctionThrows();
        return blockLines(statementsOf(e), 0).join("\n");
    }

    public function rawExpression(e:TypedExpr):String {
        return expr(e);
    }

    function coalescingSiteFor(e:TypedExpr):Null<{
        parameter:String,
        defaultExpr:TypedExpr,
        valueExpr:TypedExpr,
        value:DefaultArgExpander.CoalescingDefaultValue
    }> {
        if (currentClass == null || currentField == null)
            return null;
        final site = DefaultArgExpander.coalescingSite(e);
        final value = currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, currentLocalName,
            site == null ? "" : site.parameter) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, site == null ? "" : site.parameter);
        if (site == null || value == null) {
            return null;
        }
        return {
            parameter: site.parameter,
            defaultExpr: site.defaultExpr,
            valueExpr: site.valueExpr,
            value: value
        };
    }

    /** Lower the selected registered default once and return its output facts. */
    function lowerCoalescingExpression(site:{
        parameter:String,
        defaultExpr:TypedExpr,
        valueExpr:TypedExpr,
        value:DefaultArgExpander.CoalescingDefaultValue
    }):{
        text:String,
        materialized:Bool,
        sourceType:Null<Type>,
        storage:SwiftArrayStorage,
        optionality:SwiftArrayOptionality,
        presenceFact:SwiftArrayPresenceFact
    } {
        final value = site.value;
        final valueText = expr(site.valueExpr);
        final parameterPlan = switch (stripWrap(site.valueExpr).expr) {
            case TLocal(v): parameterPlansByLocal.get(v.id);
            case _: null;
        };
        final sourceType = parameterPlan == null ? site.valueExpr.t : parameterPlan.sourceType;
        final sourceStorage = parameterPlan == null ? SwiftArrayBoundary.sourceStorage(sourceType) : parameterPlan.bodyStorage;
        final canProduceNull = DefaultArgExpander.coalescingCanBeNull(value);
        if (parameterPlan != null && parameterPlan.bodyOptionality == SwiftArrayOptionality.RequiredOperand) {
            return {
                text: valueText,
                materialized: false,
                sourceType: sourceType,
                storage: parameterPlan.bodyStorage,
                optionality: parameterPlan.bodyOptionality,
                presenceFact: parameterPlan.bodyPresenceFact
            };
        }
        if (SwiftParameterPlan.coalescingDefaultThrows(value)) {
            return {
                text: throwingCoalescingText(value, valueText, site.valueExpr.t),
                materialized: true,
                sourceType: sourceType,
                storage: sourceStorage,
                optionality: canProduceNull ? SwiftArrayOptionality.OptionalOperand : SwiftArrayOptionality.RequiredOperand,
                presenceFact: canProduceNull ? SwiftArrayPresenceFact.NoPresenceProof : SwiftArrayPresenceFact.DefaultMaterializedPresent
            };
        }
        if (ternaryNonNullBothArms(site.valueExpr)) {
            return {
                text: valueText,
                materialized: false,
                sourceType: sourceType,
                storage: sourceStorage,
                optionality: SwiftArrayOptionality.RequiredOperand,
                presenceFact: SwiftArrayPresenceFact.BranchValuesRequired
            };
        }
        final liftTry = suppressResultPropTryDepth == 0 && (containsResultProp(site.valueExpr) || containsResultProp(site.defaultExpr));
        if (liftTry)
            suppressResultPropTryDepth++;
        final defaultText = coalescingDefaultText(value, site.valueExpr.t);
        if (liftTry)
            suppressResultPropTryDepth--;
        final body = valueText + " ?? " + defaultText;
        return {
            text: liftTry ? "try (" + body + ")" : body,
            materialized: true,
            sourceType: sourceType,
            storage: sourceStorage,
            optionality: canProduceNull ? SwiftArrayOptionality.OptionalOperand : SwiftArrayOptionality.RequiredOperand,
            presenceFact: canProduceNull ? SwiftArrayPresenceFact.NoPresenceProof : SwiftArrayPresenceFact.DefaultMaterializedPresent
        };
    }

    /**
        The body-side conditional for a throwing sanctioned default. The
        `??` operator takes a non-throwing autoclosure on its right, so a
        default that can throw renders as an explicit conditional; the
        condition proves the local arm non-nil in the false branch, which
        makes the force unwrap safe. The inner `try` covers the default
        expression itself; a `try` marker the statement pipeline adds over
        the same call is legal and stays.
    **/
    function throwingCoalescingText(value:DefaultArgExpander.CoalescingDefaultValue, valueText:String, targetType:Type):String {
        return "(" + valueText + " == nil ? try " + coalescingDefaultText(value, targetType) + " : " + valueText + "!)";
    }

    /**
        Static types of the enclosing member's parameters, keyed by Haxe
        parameter name; set by every member-body entry point. The coalescing
        default tree is an untyped macro-Expr grammar (DefaultArgExpander),
        so a `length` field access inside it has no receiver type of its own;
        this map is the only way to resolve one. Null outside a body render.
    **/
    var currentParameterTypes:Null<Map<String, Type>> = null;

    function beginParameterTypes(fieldType:Type):Void {
        currentParameterTypes = switch (Context.follow(fieldType)) {
            case TFun(args, _): [for (a in args) a.name => a.t];
            case _: null;
        };
    }

    /**
        Resolves the static type of a coalescing receiver read when the body
        context knows it: a parameter of the enclosing member or an instance
        field of the current class. Null for every other receiver shape.
    **/
    function coalescingReceiverType(value:DefaultArgExpander.CoalescingDefaultValue):Null<Type> {
        return switch (value) {
            case CParameterRead(name): currentParameterTypes == null ? null : currentParameterTypes.get(name);
            case CInstanceFieldRead(name):
                final cls = currentClass;
                if (cls == null)
                    return null;
                for (field in cls.fields.get())
                    if (field.name == name)
                        return field.type;
                return null;
            case _: null;
        };
    }

    /**
        `length` on a coalescing receiver. Haxe String.length counts UTF-16
        code units; Swift String.count counts grapheme clusters, and resident
        modules render String as [UInt16] where .count already counts units.
        This mirrors the expression path's split (strideValue/instanceField).
        The receiver is untyped in the coalescing tree, so the String
        discriminator consults coalescingReceiverType; when the type is
        unknown the emission stays `.count`, which is correct for every
        non-String receiver (arrays, ReadOnlyArray) and only leaves String
        receivers in unresolvable contexts on the old unit.
    **/
    function coalescingLengthText(receiver:DefaultArgExpander.CoalescingDefaultValue, targetType:Type):String {
        final isString = switch (coalescingReceiverType(receiver)) {
            case null: false;
            case t: switch (Context.follow(t)) {
                case TInst(c, _): c.get().name == "String";
                case _: false;
            }
        };
        if (!isString)
            return "Int32(" + coalescingDefaultText(receiver, targetType) + ".count)";
        return "Int32(" + coalescingDefaultText(receiver, targetType) + (types.resident ? ".count)" : ".utf16.count)");
    }

    /** Renders a sanctioned default in Swift's native parameter context. */
    public function coalescingDefaultText(value:DefaultArgExpander.CoalescingDefaultValue, targetType:Type):String {
        return switch (value) {
            case CInt(v): isFloatLeafType(targetType) ? intToFloatText(Std.string(v)) : Std.string(v);
            case CFloat(s): s;
            case CString(s): stringLiteralExpr(s);
            case CBool(b): b ? "true" : "false";
            case CNull: types.optionalNone(targetType);
            case CEmptyArray:
                if (StaticFieldHelper.isReadOnlyArrayType(DefaultArgExpander.withoutNull(targetType))) {
                    final element = StaticFieldHelper.arrayElementType(DefaultArgExpander.withoutNull(targetType));
                    arrayRuntimeText(element == null ?throw new haxe.Exception("read-only empty default is missing its element type"):"ReadOnlyArray<"
                        + types.of(element)
                        + ">()");
                } else {
                    arrayRuntimeText(SwiftRuntime.ARRAY_CLASS + "()");
                }
            case CEmptyMap: "[:]";
            case CPositiveInfinity: FloatPrecision.isF32() ? "Float.infinity" : "Double.infinity";
            case CNegativeInfinity: FloatPrecision.isF32() ? "-Float.infinity" : "-Double.infinity";
            case CEnum(enumRef, enumField): types.of(Type.TEnum(enumRef, [])) + "." + SwiftDecl.lowerFirst(enumField.name);
            case CParameterRead(name): callParameterValues != null && callParameterValues.exists(name) ? callParameterValues.get(name) : (constructorParameterValues != null
                    && constructorParameterValues.exists(name) ? constructorParameterValues.get(name) : name);
            case CInstanceFieldRead(name): "self." + SwiftNameEscape.escape(name);
            case CLocalRead(name): name;
            case CFieldAccess(CParameterRead(staticPath), ""): constructorParameterValues != null && constructorParameterValues.exists(staticPath) ? constructorParameterValues.get(staticPath) : coalescingStaticFieldText(staticPath);
            case CFieldAccess(receiver, fieldName): fieldName == "length" ? coalescingLengthText(receiver, targetType) : coalescingDefaultText(receiver, targetType)
                + "."
                + SwiftNameEscape.escape(fieldName);
            case CMethodCall(receiver, "substring", args) if (args.length == 2):
                // Swift String has no two-index substring; the sanctioned
                // default lowers through the same UTF-16 helper the
                // expression path uses. The typer passes a synthesized null
                // for an omitted end index.
                final s = coalescingDefaultText(receiver, targetType);
                final start = coalescingDefaultText(args[0], targetType);
                final endOmitted = switch (args[1]) {
                    case CNull: true;
                    case _: false;
                };
                if (endOmitted) types.resident ? "Array(" + s + "[max(0, Int(" + start + "))...])" : "String(decoding: "
                    + s
                    + ".utf16.dropFirst(Int(Swift.max(0, "
                    + start
                    + "))), as: UTF16.self)"; else if (types.resident) "Array(" + s + "[Int(" + start + ")..<Int("
                    + coalescingDefaultText(args[1],
                        targetType) + ")])"; else "substringUnits(" + s + ", " + start + ", " + coalescingDefaultText(args[1], targetType) + ")";
            case CMethodCall(receiver, methodName, args):
                final recv = coalescingDefaultText(receiver, targetType);
                if (types.resident && (methodName == "toUpperCase" || methodName == "toLowerCase"))
                    "Array(String(decoding: " + recv + ", as: UTF16.self)." + swiftMethodName(methodName) + "().utf16)";
                else
                    recv + "." + swiftMethodName(methodName) + "(" + [for (a in args) coalescingDefaultText(a, targetType)].join(", ") + ")";
            case CStaticCall(modulePath, className, methodName, args):
                coalescingStaticCallText(modulePath, className, methodName, args, targetType);
            case CConditional(c, t, f):
                "("
                + coalescingDefaultText(c, targetType)
                + " ? "
                + coalescingDefaultText(t, targetType)
                + " : "
                + coalescingDefaultText(f, targetType)
                + ")";
            case CBinaryOp(op, left, right):
                coalescingDefaultText(left, targetType)
                + " "
                + opStr(op, isIntLeafType(targetType))
                + " "
                + coalescingDefaultText(right, targetType);
            case CConstructorCall(modulePath, className, args):
                imports.value(modulePath, className);
                className
                + "("
                + completeCoalescingCallArgs(modulePath, "new", className, args, targetType).join(", ")
                + ")";
        };
    }

    /** Explicit arguments plus the callee's omitted-parameter defaults; a swift signature carries no constant defaults. */
    function completeCoalescingCallArgs(modulePath:String, fieldName:String, className:Null<String>, args:Array<DefaultArgExpander.CoalescingDefaultValue>,
            targetType:Type):Array<String> {
        final rendered = [for (a in args) coalescingDefaultText(a, targetType)];
        final omitted = DefaultArgExpander.omittedCallDefaults(modulePath, fieldName, args.length, className);
        if (omitted != null) {
            // The class a coalescing constructor call names lives in a module
            // whose own name differs; omittedCallDefaults carries the same
            // module-and-class resolution the Kotlin path proved, so slice
            // the leading slots from its full default list.
            final allDefaults = DefaultArgExpander.omittedCallDefaults(modulePath, "new", 0, className);
            final prefix = allDefaults == null ? null : allDefaults.slice(0, allDefaults.length - args.length);
            if (prefix != null)
                return [for (o in prefix) coalescingDefaultText(o.value, o.type)].concat(rendered);
            for (o in omitted)
                rendered.push(coalescingDefaultText(o.value, o.type));
        }
        return rendered;
    }

    function coalescingStaticCallText(modulePath:String, className:String, methodName:String, args:Array<DefaultArgExpander.CoalescingDefaultValue>,
            targetType:Type):String {
        if (modulePath == "std.SortedSet" && methodName == "builder") {
            imports.runtime("SortedTable");
            return "SortedTable.setBuilder(" + sortedComparator(switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            }, Context.currentPos()) + ")";
        }
        if (modulePath == "std.SortedMap" && methodName == "builder") {
            imports.runtime("SortedTable");
            return "SortedTable.mapBuilder(" + sortedComparator(switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            }, Context.currentPos()) + ")";
        }
        imports.value(modulePath, className);
        return className
            + "."
            + methodName
            + "("
            + completeCoalescingCallArgs(modulePath, methodName, null, args, targetType).join(", ")
            + ")";
    }

    function coalescingStaticFieldText(path:String):String {
        final parts = path.split(".");
        if (parts.length < 2)
            return path;
        final fieldName = parts[parts.length - 1];
        final typePath = parts.slice(0, parts.length - 1).join(".");
        try {
            switch (Context.getType(typePath)) {
                case TInst(clsRef, _):
                    return staticRef(clsRef.get(), fieldName);
                case TAbstract(absRef, _) if (ValueTypeSupport.isMarkedAbstract(absRef.get()) && absRef.get().impl != null):
                    return staticRef(absRef.get().impl.get(), fieldName);
                default:
            }
        } catch (_:Dynamic) {}
        return path;
    }

    static function swiftMethodName(name:String):String {
        return name == "toUpperCase" ? "uppercased" : (name == "toLowerCase" ? "lowercased" : name);
    }

    static function opStr(op:Binop, wrapping:Bool = false):String {
        return switch (op) {
            case OpAdd: wrapping ? "&+" : "+";
            case OpSub: wrapping ? "&-" : "-";
            case OpMult: wrapping ? "&*" : "*";
            case OpDiv: "/";
            case OpMod: "%";
            case OpEq: "==";
            case OpNotEq: "!=";
            case OpLt: "<";
            case OpLte: "<=";
            case OpGt: ">";
            case OpGte: ">=";
            case OpBoolAnd: "&&";
            case OpBoolOr: "||";
            case OpShl: "<<";
            case OpShr: ">>";
            case OpXor: "^";
            case OpAssign: "=";
            case _: "?";
        };
    }

    // ------------------------------------------------------------------
    // Function bodies
    // ------------------------------------------------------------------

    public function functionBody(cls:ClassType, f:ClassFuncData, depth:Int = 2):Array<String> {
        if (f.expr == null) {
            Context.error("function field has no body to lower", f.field.pos);
        }
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        beginParameterTypes(f.field.type);
        currentReturnType = switch (Context.follow(f.field.type)) {
            case TFun(_, ret): ret;
            case _: null;
        };
        currentFuncReturnsOptional = switch (f.field.type) {
            case TFun(_, ret): isNullLeafType(ret);
            case _: false;
        };
        currentFuncReturnsFloat = switch (f.field.type) {
            case TFun(_, ret): isFloatLeafType(ret);
            case _: false;
        };
        // Depth 2: one level under the member's own indentation.
        beginLocalScope();
        markNonOptionalParams(cls, f);
        scanLocals(f.expr);
        scanUnusedLocals(f.expr);
        scanStringAccumulators(f.expr);
        resolveLocalFunctionThrows();
        final result = blockLines(statementsOf(f.expr), depth);
        currentReturnType = null;
        return result;
    }

    /** Body lowering for a member declared on a value wrapper. */
    public function valueTypeFunctionBody(cls:ClassType, f:ClassFuncData, fieldName:String):Array<String> {
        final abs = ValueTypeSupport.markedAbstractOfClass(cls);
        final op = abs == null ? null : ValueTypeSupport.operatorOf(abs, f.field);
        if (op != null) {
            switch (op) {
                case Binary(_):
                    if (f.args.length > 0)
                        bindLocalName(f.args[0].tvar, "lhs." + fieldName);
                    if (f.args.length > 1)
                        bindLocalName(f.args[1].tvar, "rhs");
                case Unary(_):
                    if (f.args.length > 0)
                        bindLocalName(f.args[0].tvar, "value." + fieldName);
            }
        } else if (ValueTypeSupport.hasReceiver(f.field) && f.args.length > 0) {
            bindLocalName(f.args[0].tvar, fieldName);
        }
        return functionBody(cls, f, 1);
    }

    /** Drops Haxe's synthetic representation assignment from a wrapper init. */
    public function valueTypeConstructorBody(cls:ClassType, f:ClassFuncData):Array<String> {
        if (f.expr == null)
            Context.error("value type constructor has no body to lower", f.field.pos);
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        beginParameterTypes(f.field.type);
        currentFuncReturnsOptional = switch (f.field.type) {
            case TFun(_, ret): isNullLeafType(ret);
            case _: false;
        };
        currentFuncReturnsFloat = switch (f.field.type) {
            case TFun(_, ret): isFloatLeafType(ret);
            case _: false;
        };
        beginLocalScope();
        markNonOptionalParams(cls, f);
        scanLocals(f.expr);
        scanUnusedLocals(f.expr);
        resolveLocalFunctionThrows();
        final out:Array<String> = [];
        for (stmt in statementsOf(f.expr)) {
            if (ValueTypeSupport.isThisDeclaration(stmt) || ValueTypeSupport.isThisAssignment(stmt) || ValueTypeSupport.isThisReturn(stmt))
                continue;
            for (line in stmtLines(stmt, 1))
                out.push(line);
        }
        return out;
    }

    /**
        Constructor body. Swift initializes stored properties before the
        super call, the reverse of the TypeScript requirement, so field
        assignments move ahead of it. A missing super call on an
        exception class initializes the base with the empty message.
    **/
    public function constructorBody(cls:ClassType, className:String, f:ClassFuncData, isException:Bool):Array<String> {
        if (f.expr == null) {
            Context.error("constructor has no body to lower", f.field.pos);
        }
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        beginParameterTypes(f.field.type);
        currentFuncReturnsOptional = switch (f.field.type) {
            case TFun(_, ret): isNullLeafType(ret);
            case _: false;
        };
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        beginLocalScope();
        markNonOptionalParams(cls, f);
        scanLocals(f.expr);
        scanUnusedLocals(f.expr);
        resolveLocalFunctionThrows();
        final stmts = statementsOf(f.expr);
        final out:Array<String> = [];
        var superIdx = -1;
        for (i in 0...stmts.length) {
            switch (stmts[i].expr) {
                case TCall({expr: TConst(TSuper)}, _):
                    superIdx = i;
                case _:
            }
        }
        final bodyStmts:Array<TypedExpr> = [];
        for (i in 0...stmts.length) {
            if (i != superIdx)
                bodyStmts.push(stmts[i]);
        }
        for (l in blockLines(bodyStmts, 2))
            out.push(l);
        if (superIdx >= 0) {
            for (l in stmtLines(stmts[superIdx], 2))
                out.push(l);
        } else if (isException) {
            if (SwiftDecl.exceptionDepth(cls) >= 2) {
                out.push(indent(2) + "super.init()");
            } else {
                out.push(indent(2) + "super.init(message: \"\")");
            }
        }
        return out;
    }

    // ------------------------------------------------------------------
    // Statements
    // ------------------------------------------------------------------

    function statementsOf(e:TypedExpr):Array<TypedExpr> {
        return PolicyQueries.statementsOf(e);
    }

    function stmtLines(e:TypedExpr, depth:Int):Array<String> {
        switch (e.expr) {
            case TVar(v, init) if (init != null && isTryRegion(init)):
                return tryBindingLines(v, init, depth);
            case TVar(v, init) if (init != null && resultPropagationInfo(init) != null):
                return resultPropBindingLines(v, resultPropagationInfo(init), depth);
            case TVar(v, init) if (init != null && SwiftType.isStdResultType(v.t) && isDirectResultCall(init)):
                imports.runtime("BoringResult");
                final kw = mutated.exists(v.id) ? "var" : "let";
                final cap = (nonThrowingClosureDepth == 0 && currentReturnType != null && SwiftType.isStdResultType(currentReturnType)) ? "try captureResultThrowing" : "captureResult";
                return [indent(depth) + kw + " " + localName(v) + ": " + types.of(v.t) + " = " + cap + " { return try " + expr(stripResultCasts(init)) + " }"];
            case TVar(v, init) if (init != null && isStringBufToStringCall(init)):
                return stringBufToStringBindingLines(v, stripWrap(init), depth);
            case TVar(v, init) if (init != null && isSwitch(init)):
                return switchBindingLines(v, init, depth);
            case TVar(v, init) if (init != null && isTypeReference(init)):
                // A Haxe local bound to a class reference is a compile-time
                // alias for the type. Swift has no class values, so it lowers
                // to a local typealias that keeps `S.staticMember` resolving.
                return [indent(depth) + "typealias " + localName(v) + " = " + expr(init)];
            case TVar(v, init) if (stringAccumulators.exists(v.id)):
                return stringAccumulatorDeclLines(v, init, depth);
            case TVar(v, init) if (init != null):
                final builderSource = sortedBuilderGetSource(init);
                if (builderSource != null)
                    builderBacked.set(v.id, builderSource);
                final coalescing = coalescingSiteFor(init);
                if (coalescing != null)
                    coalescingLocals.set(v.id, true);
                final kw = mutated.exists(v.id) ? "var" : "let";
                // Five initializers cannot carry their type to Swift's
                // inference: an empty array literal, an integer
                // initializer (a bare literal infers the 64-bit Int), an
                // array literal of integer literals (the elements default
                // to the 64-bit Int, nesting included), a sorted-builder
                // factory (the comparator fixes only the key), and a bare
                // nil. The declaration names the type instead.
                // (features/14: Int is Int32 for this target.)
                // On the f32 configuration a Float-typed declaration names its type
                // too: a bare float initializer infers the default Double
                // width (feature spec 23).
                final coalescingValue = coalescing == null ? null : (currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass,
                    currentField, currentLocalName,
                    coalescing.parameter) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, coalescing.parameter));
                final localType = coalescingValue != null ? DefaultArgExpander.coalescingLocalType(coalescingValue, v.t) : v.t;
                // A local declared with a plain type and bound to a bare
                // nil carries no Swift context on the right side, so the
                // annotation turns the declaration optional instead.
                final nullLiteralInit = switch (init.expr) {
                    case TConst(TNull): true;
                    case _: false;
                };
                final optionalNullAnnotation = nullLiteralInit && coalescing == null && !isNullLeafType(localType);
                final provenNonOptionalInit = !mutated.exists(v.id) && coalescing == null && !nullLiteralInit
                    && isNullLeafType(localType) && swiftPresence(init) == Present
                    && !localsComparedToNull.exists(v.id);
                final annotatedType = provenNonOptionalInit ? switch (localType) {
                    case TAbstract(a, [inner]) if (a.get().pack.length == 0 && a.get().name == "Null"): inner;
                    case _: localType;
                } : localType;
                final hasTypeAnnotation = localDeclarationNeedsTypeAnnotation(v.t, init, coalescing != null) || optionalNullAnnotation;
                if (provenNonOptionalInit) {
                    optionalBindingLocals.remove(v.id);
                    optionalAnnotated.remove(v.id);
                    nonOptionalDeclared.set(v.id, true);
                    nonOptionalInferred.set(v.id, true);
                } else if (hasTypeAnnotation && (isNullLeafType(localType) || optionalNullAnnotation)) {
                    optionalBindingLocals.set(v.id, true);
                    optionalAnnotated.set(v.id, true);
                } else if (isNullLeafType(v.t) && coalescingValue != null && !isNullLeafType(localType)) {
                    // The sanctioned coalescing default supplies the value, so
                    // the emitted annotation is plain while the Haxe type keeps
                    // its Null wrapper; a value use must not unwrap it.
                    // (CoalescingLocalPlainBinding)
                    nonOptionalDeclared.set(v.id, true);
                }
                final annotation = hasTypeAnnotation ? ": " + (optionalNullAnnotation ? types.of(localType) + "?" : types.of(annotatedType)) : "";
                final unwrapNullableInitializer = isNullLeafType(init.t) && coalescing == null && !isNullLeafType(v.t) && hasTypeAnnotation
                    && !optionalNullAnnotation && !isIfLetShadowed(init);
                final arrayBoundary = SwiftArrayBoundary.isBoundary(init.t, v.t);
                var boundaryResult:Null<SwiftArrayPreparedOperand> = null;
                var initText = if (arrayBoundary) {
                    boundaryResult = lowerArrayBoundary(init, v.t);
                    boundaryResult.text;
                } else switch (init.expr) {
                    case TFunction(fn): functionLiteralNamed(v.name, fn);
                    default: {
                            final narrowedInit = isNarrowedLocalRead(init);
                            if (narrowedInit)
                                nonOptionalInferred.set(v.id, true);
                            if (!hasTypeAnnotation && (isNullLeafType(v.t) || isNullLeafType(init.t)) && coalescing == null && swiftPresence(init) == Present) {
                                nonOptionalDeclared.set(v.id, true);
                                nonOptionalInferred.set(v.id, true);
                            }
                            var rendered = narrowedInit ? narrowedLocalText(init) : SwiftCoerce.coerce(
                                { text: expr(init), storage: null, presence: (swiftPresence(init) != Present ? MaybeAbsent : Present), errorDomain: null, unit: null, origin: null, pos: init.pos },
                                { type: init.t, admitsAbsence: (!hasTypeAnnotation || isNullLeafType(v.t) || optionalNullAnnotation), role: Assignment(""), errorSlot: null });
                            rendered;
                        }
                };
                if (isIntType(emittedType(init)) && isFloatLeafType(v.t))
                    initText = intToFloatText(initText);
                if (unwrapNullableInitializer && !arrayBoundary)
                    initText = SwiftCoerce.coerce(
                        { text: initText, storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, pos: init.pos },
                        { type: v.t, admitsAbsence: false, role: Assignment(""), errorSlot: null });
                // The rendered initializer may already carry its own try
                // marker (the call's inout-temps closure puts one before the
                // closure invocation); a second one before the same text
                // would emit "try try".
                final tryKw = containsThrowingCall(init) && !(initText.substr(0, 4) == "try ") ? "try " : "";
                if (swiftShadowedLocals.exists(v.id))
                    return [];
                if (swiftUnusedLocals.exists(v.id)) {
                    // A local nobody reads and whose initializer has no
                    // observable evaluation is dropped outright; anything that
                    // can run code keeps its evaluation as `_ = init`.
                    // (DeadPureBinding)
                    if (swiftInitHasNoEffect(init))
                        return [];
                    return [indent(depth) + "_ = " + tryKw + initText];
                }
                return [indent(depth) + '$kw ${localName(v)}$annotation = $tryKw$initText'];
            case TVar(v, _):
                // A declaration without initializer: definite
                // initialization assigns it on every path before use.
                // A local this pass proves unmentioned renders nothing:
                // a bare var-name-type line would trade one diagnostic
                // for another. (UnusedLocalNaming)
                if (swiftUnusedLocals.exists(v.id))
                    return [];
                return [indent(depth) + "var " + localName(v) + ": " + types.of(v.t)];
            case TBlock(stmts):
                final out = [indent(depth) + "do {"];
                for (l in blockLines(stmts, depth + 1))
                    out.push(l);
                out.push(indent(depth) + "}");
                return out;
            case TIf(c, t, f):
                return ifLines(c, t, f, depth);
            case TWhile(c, b, true):
                final out = [indent(depth) + "while " + conditionText(c) + " {"];
                final snapshot = saveNarrowed();
                applyNarrowed(c, true);
                for (l in blockLines(statementsOf(b), depth + 1))
                    out.push(l);
                restoreNarrowed(snapshot);
                out.push(indent(depth) + "}");
                return out;
            case TWhile(_, _, false):
                return fail(e, "do-while has no lowering in the subset");
            case TReturn(ret) if (ret != null && currentReturnType != null && SwiftType.isStdResultType(currentReturnType)):
                return resultReturnLines(ret, depth);
            case TReturn(ret) if (ret != null && isTryRegion(ret)):
                return tryReturnLines(ret, depth);
            case TReturn(ret) if (ret != null && isStringBufToStringCall(ret)):
                return stringBufToStringReturnLines(stripWrap(ret), depth);
            case TReturn(ret) if (ret == null):
                return [indent(depth) + "return"];
            case TReturn(ret):
                final inner = stripWrap(ret);
                switch (inner.expr) {
                    case TSwitch(_, _, _):
                        // The return type being satisfied is the actual
                        // destination. (DestinationRequirementCarried)
                        return switchReturn(inner, depth, false, currentReturnType);
                    case _:
                        final readOnlyReturn = currentReturnType != null && StaticFieldHelper.isReadOnlyArrayType(currentReturnType);
                        var retText = readOnlyReturn ? arrayBoundaryText(ret, currentReturnType) : returnValue(ret);
                        if (isIntType(emittedType(ret)) && currentReturnType != null && isFloatLeafType(currentReturnType))
                            retText = intToFloatText(retText);
                        final tryKw = containsThrowingCall(ret) ? "try " : "";
                        return [indent(depth) + "return " + tryKw + retText];
                }
            case TThrow(x):
                // A Haxe throw whose value is the diagnostic text itself has no
                // Error-conforming type in Swift. Wrap the text in the runtime
                // exception class, mirroring the Kotlin string-throw lowering;
                // every other throw operand is already Error-shaped.
                if (isStringTyped(stripWrap(x))) {
                    imports.runtime("BoringException");
                    return [indent(depth) + "throw BoringException(message: String(decoding: " + expr(x) + ", as: UTF16.self))"];
                }
                return [indent(depth) + "throw " + expr(x)];
            case TBinop(OpAssign, target, value) if (isSwitch(value)):
                return switchAssign(target, value, depth);
            case TSwitch(_, _, _):
                return switchStatement(e, depth);
            case TTry(body, catches) if (catches.length == 1):
                return tryStatementLines(body, catches[0], depth);
            case TTry(_, _):
                return fail(e, "try region handles exactly one exception domain");
            case TConst(TNull):
                // A bare `null;` statement is a no-op; Swift rejects a
                // context-free `nil`, and a switch case body may not be
                // empty, so emit the unit value instead.
                return [indent(depth) + "()"];
            case TBreak:
                return [indent(depth) + "break"];
            case TContinue:
                return [indent(depth) + "continue"];
            case TCall(fn, args) if (stringBufMutationParts(fn) != null):
                return stringBufMutationLines(fn, args, depth);
            case TCall(fn, args) if (nullableSortedPutLines(e, depth) != null):
                return nullableSortedPutLines(e, depth);
            case TMeta(_, inner):
                return stmtLines(inner, depth);
            // Increment/decrement statements retain their direct assignment form.
            // In a value position unop() must instead preserve the old/new value.
            case TUnop(OpIncrement, _, subj):
                return [indent(depth) + expr(subj) + " += 1"];
            case TUnop(OpDecrement, _, subj):
                return [indent(depth) + expr(subj) + " -= 1"];
            case TBinop(OpAssign, l, r):
                // A self-assignment of a plain local (`x = x`, e.g. after the
                // typer folds `x = x + 0`) is a no-op; Swift rejects it as a
                // hard error ("assigning a variable to itself"). Skip it.
                // (SelfAssignNoop)
                {
                    final lw = stripWrap(l).expr;
                    final rw = stripWrap(r).expr;
                    switch (lw) {
                        case TLocal(a):
                            switch (rw) {
                                case TLocal(b) if (a.id == b.id): return [];
                                case _:
                            }
                        case _:
                    }
                }
                // The binding's declaration already rendered as an underscore
                // discard (UnusedLocalNaming); the assignment keeps the right
                // side's evaluation and discards the store.
                // (WriteTargetIsNotRead)
                switch (stripWrap(l).expr) {
                    case TLocal(v) if (swiftUnusedLocals.exists(v.id)):
                        final discardTry = containsThrowingCall(r) ? "try " : "";
                        return [indent(depth) + "_ = " + discardTry + assignmentValue(l, r)];
                    case _:
                }
                // A sanctioned coalescing conditional renders as its value
                // read alone: the throwing default was hoisted into the
                // normalization binding, so the throw the syntax tree
                // carries never reaches the rendered statement and the
                // marker must drop with it. Every other throw in the tree
                // keeps its marker. (CoalescedThrowHoisted)
                final hoisted = switch (stripWrap(r).expr) {
                    case TIf(_, _, _): coalescingSiteFor(r) != null;
                    case _: false;
                };
                final tryKw = !hoisted && containsThrowingCall(r) ? "try " : "";
                final map = mapAssignment(l);
                final growing = map == null ? growingArrayStoreLines(l, r, depth, tryKw) : null;
                if (growing != null)
                    return growing;
                final targetText = map == null ? assignTarget(l) : expr(map.receiver) + "[" + mapKeyText(map.key) + "]";
                final rhsText = tryKw + assignmentValue(l, r);
                if (map == null && targetText == rhsText)
                    return [indent(depth) + "_ = ()"];
                return [indent(depth) + targetText + " = " + rhsText];
            case TBinop(OpAssignOp(inner), l, r):
                final tryKw = containsThrowingCall(r) ? "try " : "";
                // Haxe appends any value to a String with its string form;
                // Swift's `+=` needs the converted right side.
                if (inner == OpAdd && isStringTyped(l)) {
                    final acc = accumulatorLocal(l);
                    if (acc != null) {
                        return [indent(depth) + localName(acc) + " += " + tryKw + accumulatorAppendText(r)];
                    }
                    return [indent(depth) + assignTarget(l) + " += " + tryKw + stdString(r, false)];
                }
                // Only a bare optional read unwraps; a compound right side
                // (a coalescing ternary) would bind the `!` to its tail.
                final rhs = switch (stripWrap(r).expr) {
                    case TLocal(_) | TField(_, _): assignmentValue(l, r);
                    case _: expr(r);
                };
                // Haxe promotes Int into Float compound arithmetic; Swift has
                // no implicit conversion, so the Int right side widens first
                // (numbers ruling).
                final widened = isArithmeticOp(inner) && isFloatTyped(l) && isIntType(emittedType(r)) ? intToFloatText(rhs) : rhs;
                return [
                    indent(depth) + assignTarget(l) + " " + symbolOf(inner, l, r) + "= " + tryKw + widened
                ];
            case _:
                final builderMutation = builderBackedMutationLines(e, depth);
                if (builderMutation != null)
                    return builderMutation;
                final rendered = expr(e);
                final tryKw = containsThrowingCall(e) && !(rendered.substr(0, 4) == "try ") ? "try " : "";
                // A call whose result the source discards reads as an
                // explicit discard; Swift warns on a bare non-Void call
                // in statement position.
                final discard = isDiscardedCall(e) ? "_ = " : "";
                return [indent(depth) + discard + tryKw + rendered];
        }
    }

    function ifLines(c:TypedExpr, t:TypedExpr, f:Null<TypedExpr>, depth:Int):Array<String> {
        // A condition the emitter folded to its constant renders the live
        // branch alone; the dead branch would earn a will-never-be-executed
        // diagnostic. Each branch keeps its own side effects.
        // (FoldedConditionArm)
        final folded = conditionText(c);
        if (folded == "true" || folded == "false") {
            final takeTrue = folded == "true";
            final foldedSnapshot = saveNarrowed();
            applyNarrowed(c, takeTrue);
            var out:Array<String> = [];
            if (takeTrue)
                out = out.concat(blockLines(statementsOf(t), depth));
            else if (f != null)
                out = out.concat(blockLines(statementsOf(f), depth));
            restoreNarrowed(foldedSnapshot);
            return out;
        }
        // A positive null-guard over a single local shadows the proven value:
        // 'if let x = x {' makes the Swift binding non-optional inside the
        // branch, so value uses render bare.
        final shadow = ifLetLocalGuard(c);
        final bindKw = shadow != null && bodyMutatesLocal(statementsOf(t), shadow.id) ? "var " : "let ";
        final header = shadow == null ? folded : (bodyUsesLocal(statementsOf(t), shadow.id) ? bindKw + shadow.name + " = " + shadow.name : "let _ = " + shadow.name);
        final out = [indent(depth) + "if " + header + " {"];
        final trueSnapshot = saveNarrowed();
        applyNarrowed(c, true);
        if (shadow != null)
            ifLetShadowedLocals.set(shadow.id, true);
        for (l in blockLines(statementsOf(t), depth + 1))
            out.push(l);
        restoreNarrowed(trueSnapshot);
        if (f != null) {
            final elseStmts = statementsOf(f);
            if (elseStmts.length == 1) {
                switch (stripWrap(elseStmts[0]).expr) {
                    case TIf(_, _, _):
                        // A sole nested else-if chains onto the brace.
                        final elseSnapshot = saveNarrowed();
                        applyNarrowed(c, false);
                        final inner = stmtLines(elseStmts[0], depth);
                        restoreNarrowed(elseSnapshot);
                        out.push(indent(depth) + "} else " + StringTools.ltrim(inner[0]));
                        for (i in 1...inner.length)
                            out.push(inner[i]);
                        return out;
                    case _:
                }
            }
            out.push(indent(depth) + "} else {");
            final elseSnapshot = saveNarrowed();
            applyNarrowed(c, false);
            for (l in blockLines(elseStmts, depth + 1))
                out.push(l);
            restoreNarrowed(elseSnapshot);
        }
        out.push(indent(depth) + "}");
        return out;
    }

    /** A condition with its try marker, when the test itself can throw. */
    function conditionText(c:TypedExpr):String {
        final rendered = expr(c);
        // Haxe treats a null Bool as false; Swift rejects an optional test,
        // so the condition coalesces it to the same falsy default.
        final text = isOptionalBool(c) ? "(" + rendered + " ?? false)" : (containsThrowingCall(c) && !(rendered.substr(0, 4) == "try ") ? "try " + rendered : rendered);
        // A condition that opens with a closure literal (the post-increment
        // lowering) would let Swift read the `{` as the statement body, so
        // the whole condition carries its own parentheses.
        return StringTools.startsWith(rendered, "{") ? "(" + text + ")" : text;
    }

    function isOptionalBool(e:TypedExpr):Bool {
        return swiftPresence(e) != Present && switch (Context.follow(e.t)) {
            case TAbstract(a, _): a.get().name == "Bool";
            case _: false;
        };
    }

    /**
        Null narrowing within a condition or a guarded block. Haxe keeps a
        `Null<T>` local nullable after a `x != null` test; Swift rejects the
        unbounded read, so the emitter records the locals a guard proves
        non-null and force-unwraps their value uses in that scope.
    **/
    function saveNarrowed():{locals:Map<Int, Bool>, access:Array<TypedExpr>, shadowed:Map<Int, Bool>} {
        return {locals: narrowedLocals.copy(), access: narrowedAccess.copy(), shadowed: ifLetShadowedLocals.copy()};
    }

    function restoreNarrowed(snapshot:{locals:Map<Int, Bool>, access:Array<TypedExpr>, shadowed:Map<Int, Bool>}):Void {
        narrowedLocals.clear();
        for (k in snapshot.locals.keys())
            narrowedLocals.set(k, snapshot.locals.get(k));
        narrowedAccess = snapshot.access;
        ifLetShadowedLocals.clear();
        for (k in snapshot.shadowed.keys())
            ifLetShadowedLocals.set(k, snapshot.shadowed.get(k));
    }

    /** The non-null targets a condition proves when it evaluates to `whenTrue`. */
    function truthFacts(c:TypedExpr, whenTrue:Bool):Array<TypedExpr> {
        final out:Array<TypedExpr> = [];
        collectTruthFacts(stripWrap(c), whenTrue, out);
        return out;
    }

    function collectTruthFacts(c:TypedExpr, whenTrue:Bool, out:Array<TypedExpr>):Void {
        switch (c.expr) {
            case TUnop(OpNot, _, subj):
                collectTruthFacts(stripWrap(subj), !whenTrue, out);
            case TBinop(OpBoolAnd, l, r) if (whenTrue):
                collectTruthFacts(stripWrap(l), true, out);
                collectTruthFacts(stripWrap(r), true, out);
            case TBinop(OpBoolOr, l, r) if (!whenTrue):
                collectTruthFacts(stripWrap(l), false, out);
                collectTruthFacts(stripWrap(r), false, out);
            case TBinop(OpNotEq, l, r) if (whenTrue):
                addNullTarget(l, r, out);
                addNullTarget(r, l, out);
            case TBinop(OpEq, l, r) if (!whenTrue):
                addNullTarget(l, r, out);
                addNullTarget(r, l, out);
            case _:
        }
    }

    function addNullTarget(target:TypedExpr, other:TypedExpr, out:Array<TypedExpr>):Void {
        if (!isNullExpr(other))
            return;
        switch (stripWrap(target).expr) {
            case TLocal(_) | TField(_, _):
                out.push(stripWrap(target));
            case _:
        }
    }

    function applyNarrowed(c:TypedExpr, whenTrue:Bool):Void {
        for (f in truthFacts(c, whenTrue))
            addNarrowedFact(f);
    }

    function addNarrowedFact(f:TypedExpr):Void {
        final inner = stripWrap(f);
        switch (inner.expr) {
            case TLocal(v):
                narrowedLocals.set(v.id, true);
            case _:
                for (a in narrowedAccess) {
                    if (sameAccess(a, inner))
                        return;
                }
                narrowedAccess.push(inner);
        }
    }

    /** A guard clause that leaves the block keeps its negated facts after it. */
    function absorbNarrowing(s:TypedExpr):Void {
        // A write replaces the value whose prior non-null test justified an
        // unwrap. Drop that flow fact before considering whether this same
        // assignment copies a separately narrowed value.
        switch (stripWrap(s).expr) {
            case TBinop(OpAssign | OpAssignOp(_), target, _):
                invalidateNarrowing(target);
            case TVar(v, _):
                narrowedLocals.remove(v.id);
            case _:
        }
        switch (stripWrap(s).expr) {
            case TIf(c, body, els) if (els == null && escapesBlock(body)):
                for (f in truthFacts(c, false))
                    addNarrowedFact(f);
            case TVar(v, init) if (init != null && matchNarrowedAccess(init) && isNullableLocal(v)):
                narrowedLocals.set(v.id, true);
            case TBinop(OpAssign, {expr: TLocal(v)}, r) if (matchNarrowedAccess(r) && isNullableLocal(v)):
                narrowedLocals.set(v.id, true);
            case _:
        }
    }

    function invalidateNarrowing(target:TypedExpr):Void {
        final inner = stripWrap(target);
        switch (inner.expr) {
            case TLocal(v):
                narrowedLocals.remove(v.id);
            case TField(_, _):
                var i = narrowedAccess.length - 1;
                while (i >= 0) {
                    if (sameAccess(narrowedAccess[i], inner))
                        narrowedAccess.splice(i, 1);
                    i--;
                }
            case _:
        }
    }

    function escapesBlock(e:TypedExpr):Bool {
        final stmts = statementsOf(e);
        if (stmts.length == 0)
            return false;
        return switch (stmts[stmts.length - 1].expr) {
            case TReturn(_) | TBreak | TContinue | TThrow(_): true;
            case _: false;
        };
    }

    function isNullableLocal(v:TVar):Bool {
        return isNullLeafType(v.t) || optionalAnnotated.exists(v.id) || optionalInferred.exists(v.id);
    }

    function matchNarrowedAccess(e:TypedExpr):Bool {
        for (a in narrowedAccess) {
            if (sameAccess(a, stripWrap(e)))
                return true;
        }
        return false;
    }

    /** Whether a value use refers to a local or member a guard proved non-null. */
    function isNarrowed(e:TypedExpr):Bool {
        final inner = stripWrap(e);
        return switch (inner.expr) {
            case TLocal(v): narrowedLocals.exists(v.id) && isNullableLocal(v);
            case TField(_, _): staticallyOptional(inner) && matchNarrowedAccess(inner);
            case _: false;
        };
    }

    /** Whether a value use names a local an 'if let' guard shadowed to a
        non-optional binding; such reads render bare. */
    function isIfLetShadowed(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): ifLetShadowedLocals.exists(v.id);
            case _: false;
        };
    }

    /** If 'c' is a positive null-guard over a single local ('x != nil'),
        returns the local's Swift name and var id for an 'if let x = x'
        shadow; otherwise null. A member guard ('obj.field != nil') has no
        same-name shadow and keeps force-unwrapping. */
    function ifLetLocalGuard(c:TypedExpr):Null<{name:String, id:Int}> {
        final inner = stripWrap(c);
        return switch (inner.expr) {
            case TBinop(OpNotEq, l, r):
                final target = nullGuardLocal(l, r);
                switch (target == null ? null : stripWrap(target).expr) {
                    case TLocal(v): {name: subst.exists(v.id) ? subst.get(v.id) : localName(v), id: v.id};
                    case _: null;
                }
            case _: null;
        };
    }

    /** Whether a statement list reads the given local binding. An 'if let
        x = x' whose body never reads x binds an unused value, which Swift
        warns about; the binding takes '_' instead. (UnusedIfLetBinding) */
    function bodyUsesLocal(stmts:Array<TypedExpr>, id:Int):Bool {
        var found = false;
        function scan(e:TypedExpr):Void {
            if (found || e == null)
                return;
            switch (e.expr) {
                case TLocal(v) if (v.id == id): found = true;
                case _:
            }
            haxe.macro.TypedExprTools.iter(e, scan);
        }
        for (st in stmts)
            scan(st);
        return found;
    }

    /** Whether a statement list mutates the given local binding itself (so an
        'if let x = x' shadow only upgrades to 'var' when needed). */
    function bodyMutatesLocal(stmts:Array<TypedExpr>, id:Int):Bool {
        var found = false;
        function scan(e:TypedExpr):Void {
            if (found || e == null)
                return;
            switch (e.expr) {
                case TBinop(OpAssign, t, _) | TBinop(OpAssignOp(_), t, _):
                    switch (stripWrap(t).expr) {
                        case TLocal(v) if (v.id == id): found = true;
                        case TField(subj, FInstance(_, _, _)) | TField(subj, FAnon(_)):
                            final v = SwiftInoutParams.rootLocal(subj);
                            if (v != null && v.id == id && !isClassInstanceType(v.t))
                                found = true;
                        case TArray(arr, _):
                            final receiver = mapBackingReceiver(arr);
                            switch (stripWrap(receiver == null ? arr : receiver).expr) {
                                case TLocal(v) if (v.id == id && (!isClassInstanceType(v.t) || isBytesLeafType(v.t))):
                                    found = true;
                                case _:
                            }
                        case _:
                    }
                case TUnop(OpIncrement, _, t) | TUnop(OpDecrement, _, t):
                    switch (stripWrap(t).expr) {
                        case TLocal(v) if (v.id == id): found = true;
                        case _:
                    }
                case TCall(fn, args):
                    for (i in 0...args.length) {
                        if (SwiftInoutParams.isMutatingCallArg(fn, i)) {
                            final v = SwiftInoutParams.rootLocal(args[i]);
                            if (v != null && v.id == id)
                                found = true;
                        }
                    }
                    switch (fn.expr) {
                        case TField(subj, FInstance(_, _, cf)):
                            final n = cf.get().name;
                            final mutates = (isStringBuf(subj) && (n == "add" || n == "addChar"))
                                || n == "push" || n == "pop" || n == "shift" || n == "unshift"
                                || n == "splice" || n == "set" || n == "insert" || n == "remove" || n == "clear";
                            if (mutates) {
                                switch (stripWrap(subj).expr) {
                                    case TLocal(v) if (v.id == id && (isStringBuf(subj) || !isClassInstanceType(v.t) || isBytesLeafType(v.t))):
                                        found = true;
                                    case _:
                                }
                            }
                        case _:
                    }
                case _:
            }
            if (!found)
                haxe.macro.TypedExprTools.iter(e, scan);
        }
        for (st in stmts)
            scan(st);
        return found;
    }

    /** The local operand of a two-sided comparison whose other side is null. */
    function nullGuardLocal(a:TypedExpr, b:TypedExpr):Null<TypedExpr> {
        if (isNullExpr(b))
            return stripWrap(a);
        if (isNullExpr(a))
            return stripWrap(b);
        return null;
    }

    function narrowedText(e:TypedExpr):String {
        final rendered = expr(e);
        if (isIfLetShadowed(e))
            return rendered;
        if (StringTools.endsWith(rendered, "!"))
            return rendered;
        // A guard-proven read unwraps tight (bare !) even for a member access;
        // a plain optional operand parenthesises any non-local text before !.
        final role:DestinationRole = isNarrowed(e) ? Assignment("") : ArithmeticOperand;
        return SwiftCoerce.coerce(
            { text: rendered, storage: null, presence: (swiftPresence(e) != Present ? MaybeAbsent : Present), errorDomain: null, unit: null, origin: null, pos: e.pos },
            { type: e.t, admitsAbsence: false, role: role, errorSlot: null });
    }

    /** Whether a value read is a narrowed local whose Swift type is optional. */
    function isNarrowedLocalRead(e:TypedExpr):Bool {
        final inner = stripWrap(e);
        return switch (inner.expr) {
            case TLocal(v): narrowedLocals.exists(v.id) && (isNullLeafType(inner.t) || optionalAnnotated.exists(v.id));
            case _: false;
        };
    }

    /** A narrowed local read force-unwraps so its binding types as a value. */
    function narrowedLocalText(e:TypedExpr):String {
        final text = expr(e);
        if (isIfLetShadowed(e) || !isNarrowedLocalRead(e) || StringTools.endsWith(text, "!"))
            return text;
        return SwiftCoerce.coerce(
            { text: text, storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, pos: e.pos },
            { type: e.t, admitsAbsence: false, role: Assignment(""), errorSlot: null });
    }

    function isVarAssigned(e:TypedExpr, varId:Int):Bool {
        return ExpressionPredicates.isVarAssigned(e, varId);
    }

    function fuseUninitializedVars(stmts:Array<TypedExpr>):Array<TypedExpr> {
        final byDecl = new Map<Int, VarFusionPlan.VarFusionPlanEntry>();
        final removed = new Map<Int, Bool>();
        for (step in VarFusionPlan.plan(stmts, stripCast)) {
            byDecl.set(step.declIdx, step);
            removed.set(step.assignIdx, true);
        }
        final remaining = [for (i in 0...stmts.length) if (!removed.exists(i)) stmts[i]];
        final out:Array<TypedExpr> = [];
        for (i in 0...stmts.length) {
            if (removed.exists(i))
                continue;
            final step = byDecl.get(i);
            if (step == null) {
                out.push(stmts[i]);
                continue;
            }
            switch (stmts[i].expr) {
                case TVar(v, _):
                    out.push({expr: TVar(v, step.rhs), pos: stmts[i].pos, t: stmts[i].t});
                    var otherAssign = false;
                    for (s in remaining) {
                        if (isVarAssigned(s, v.id)) {
                            otherAssign = true;
                            break;
                        }
                    }
                    if (!otherAssign) {
                        mutated.remove(v.id);
                    }
                case _:
                    out.push(stmts[i]);
            }
        }
        return out;
    }

    /** Expression-position block lowering (features/43). */
    function blockExpression(stmts:Array<TypedExpr>):String {
        if (stmts.length > 0 && switch (stripWrap(stmts[stmts.length - 1]).expr) { case TSwitch(_): true; case _: false; }) {
            final last = stmts[stmts.length - 1];
            final out = ["({ () -> " + types.of(last.t) + " in"];
            nonThrowingClosureDepth += 1;
            for (s in stmts.slice(0, stmts.length - 1))
                for (line in stmtLines(s, 1))
                    out.push(line);
            for (line in switchReturn(last, 1))
                out.push(line);
            nonThrowingClosureDepth -= 1;
            out.push("})()");
            return out.join("\n");
        }
        stmts = ExpressionBlockNorm.normalize(stmts, (e, message) -> fail(e, message), _ -> "expression block must end in a value statement (features/43)",
            "expression block allows only declarations before its value statement (features/43)");
        final out = ["({ () -> " + types.of(stmts[stmts.length - 1].t) + " in"];
        // Keep the typer's extraction local. Substituting it with the
        // payload label leaves forwarding declarations as `let text = text`;
        // rendering TEnumParameter instead performs a scoped enum match.
        nonThrowingClosureDepth += 1;
        for (s in stmts.slice(0, stmts.length - 1))
            for (line in stmtLines(s, 1))
                out.push(line);
        final value = stmts[stmts.length - 1];
        // The value's destination is THIS block's own result type -- the same
        // types.of(stmts[last].t) the closure header above declares. This block is
        // an inline helper's body (blockExpression is reached only from argument
        // position), so its value is not the enclosing member's or lambda's return
        // type; reading currentReturnType here converted it to that return type's
        // read-only array whenever one was present. Consumers that need a read-only
        // boundary already apply it around the whole IIFE.
        out.push(indent(1) + "return " + expr(value));
        nonThrowingClosureDepth -= 1;
        out.push("})()");
        return out.join("\n");
    }

    /**
        Fuses Haxe-decomposed array compound assignments back into a single
        Swift compound-assignment. The Haxe typed AST decomposes
        `arr[idx] += rhs` into `var base = arr; var index = idx;
        base[index] += rhs`. Swift arrays are value types, so a faithful
        rendering of the decomposition copies the array into `base` and the
        mutation is lost. This pass inlines `base` and `index` back into the
        compound assignment so Swift receives a direct `arr[idx] += rhs` that
        mutates the original array. (ArrayCompoundAssignFusion)
    **/
    function fuseArrayCompoundAssign(stmts:Array<TypedExpr>):Array<TypedExpr> {
        final out:Array<TypedExpr> = [];
        var i = 0;
        while (i < stmts.length) {
            var fused = false;
            if (i + 2 < stmts.length) {
                switch (stmts[i].expr) {
                    case TVar(base, baseInit) if (baseInit != null):
                        switch (stripWrap(baseInit).expr) {
                            case TLocal(_) | TField(_, _):
                                if (isSwiftArrayType(base.t)) {
                                    switch (stmts[i + 1].expr) {
                                        case TVar(index, indexInit):
                                            if (indexInit != null
                                                && isCompoundAssignTarget(stmts[i + 2], base)
                                                && !restMentionsLocal(base.id, stmts, i + 3)
                                                && !restMentionsLocal(index.id, stmts, i + 3)) {
                                                final subst = new Map<Int, TypedExpr>();
                                                subst.set(base.id, baseInit);
                                                subst.set(index.id, indexInit);
                                                out.push(substituteLocals(stmts[i + 2], subst));
                                                i += 3;
                                                fused = true;
                                            }
                                        case _:
                                    }
                                    if (!fused
                                        && isCompoundAssignTarget(stmts[i + 1], base)
                                        && !restMentionsLocal(base.id, stmts, i + 2)) {
                                        final subst = new Map<Int, TypedExpr>();
                                        subst.set(base.id, baseInit);
                                        out.push(substituteLocals(stmts[i + 1], subst));
                                        i += 2;
                                        fused = true;
                                    }
                                }
                            case _:
                        }
                    case _:
                }
            }
            if (!fused) {
                out.push(stmts[i]);
                i++;
            }
        }
        return out;
    }

    function isCompoundAssignTarget(e:TypedExpr, base:TVar):Bool {
        final inner = stripWrap(e);
        return switch (inner.expr) {
            case TBinop(OpAssignOp(_), lhs, _):
                switch (stripWrap(lhs).expr) {
                    case TArray(_, _): isAliasOfLoc(lhs, base.id);
                    case _: false;
                }
            case _: false;
        };
    }

    function isAliasOfLoc(expr:TypedExpr, id:Int):Bool {
        final arg = switch (stripWrap(expr).expr) {
            case TArray(arr, _): arr;
            case _: expr;
        };
        return switch (stripWrap(arg).expr) {
            case TLocal(v): v.id == id;
            case _: false;
        };
    }

    function restMentionsLocal(varId:Int, stmts:Array<TypedExpr>, start:Int):Bool {
        for (j in start...stmts.length) {
            if (mentionsLocalId(stmts[j], varId))
                return true;
        }
        return false;
    }

    function mentionsLocalId(e:TypedExpr, id:Int):Bool {
        var found = false;
        function scan(node:TypedExpr) {
            switch (node.expr) {
                case TLocal(v):
                    if (v.id == id)
                        found = true;
                case _:
            }
            if (!found)
                TypedExprTools.iter(node, scan);
        }
        scan(e);
        return found;
    }

    function substituteLocals(e:TypedExpr, subst:Map<Int, TypedExpr>):TypedExpr {
        function replace(node:TypedExpr):TypedExpr {
            return switch (node.expr) {
                case TLocal(v) if (subst.exists(v.id)): subst.get(v.id);
                case _: TypedExprTools.map(node, replace);
            };
        };
        return replace(e);
    }

    function isSwiftArrayType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TAbstract(a, _) if (a.get().module == "std.ReadOnlyArray"): true;
            case TInst(c, [_]) if (c.get().name == "Array"): true;
            case _: false;
        };
    }

    function blockLines(stmts:Array<TypedExpr>, depth:Int):Array<String> {
        stmts = fuseUninitializedVars(stmts);
        stmts = fuseArrayCompoundAssign(stmts);
        stmts = regroupLoops(stmts);
        final snapshot = saveNarrowed();
        final out:Array<String> = [];
        var i = 0;
        // Whether a statement already emitted diverges (returns, throws, or a
        // switch whose every arm diverges). Once set, everything after it is
        // unreachable in the Haxe semantics, so it is not emitted: a trailing
        // statement after an exhaustive returning switch rendered a Swift
        // `will never be executed` build-phase warning (the W1 counterexample),
        // and 02-translator-implementation-standard.md:78/:80 counts any
        // build-phase warning as an emitter defect. The judgement is local to
        // the emitted statement list, so the emitted text and the emitter's
        // own reachability knowledge can never disagree.
        var diverged = false;
        while (i < stmts.length) {
            if (diverged)
                break;
            final fused = fillFusion(stmts, i, depth);
            if (fused != null) {
                for (l in fused)
                    out.push(l);
                if (stmtDiverges(stmts[i]) || stmtDiverges(stmts[i + 1]))
                    diverged = true;
                i += 2;
                continue;
            }
            final loop = matchInterval(stmts[i]);
            if (loop != null) {
                for (l in loopLines(loop, depth))
                    out.push(l);
                i += 1;
                continue;
            }
            for (l in stmtLines(stmts[i], depth))
                out.push(l);
            absorbNarrowing(stmts[i]);
            if (stmtDiverges(stmts[i]))
                diverged = true;
            i += 1;
        }
        restoreNarrowed(snapshot);
        return out;
    }

    /**
        Conservative local divergence judgement: true only when the statement
        hands control back to the caller on every path. It reuses exactly the
        knowledge the switch lowering itself uses (`enumTable`, the constant
        arm indices, the arms' own bodies), so a switch judged divergent here
        is one that rendered as a Swift switch with a `return` in every arm.
        Anything the judgement cannot prove returns false, and the statement
        after it is emitted exactly as before.
    **/
    function stmtDiverges(e:TypedExpr):Bool {
        final s = stripWrap(e);
        return switch (s.expr) {
            case TReturn(_): true;
            case TThrow(_): true;
            case TBlock(_):
                final ss = statementsOf(s);
                ss.length > 0 && stmtDiverges(ss[ss.length - 1]);
            case TIf(_, a, b): b != null && stmtDiverges(a) && stmtDiverges(b);
            case TTry(body, catches):
                stmtDiverges(body) && Lambda.foreach(catches, c -> stmtDiverges(c.expr));
            case TSwitch(subj, cases, def):
                final se = switch (stripWrap(subj).expr) {
                    case TEnumIndex(inner): inner;
                    case _: stripWrap(subj);
                }
                // Only a variant switch the lowering itself can render
                // (enumTable succeeds) is judged; anything else stays false.
                final variant = switch (se.t) {
                    case TEnum(_): true;
                    case _: false;
                }
                if (!variant)
                    false;
                else {
                    var all = def == null || stmtDiverges(def);
                    final covered = new Map<Int, Bool>();
                    for (c in cases) {
                        if (!stmtDiverges(c.expr))
                            all = false;
                        for (v in c.values)
                            switch (stripWrap(v).expr) {
                                case TConst(TInt(index)): covered.set(index, true);
                                case _: all = false;
                            }
                    }
                    final table = enumTable(se);
                    for (index => _ in table)
                        if (!covered.exists(index))
                            all = false;
                    all;
                }
            case _: false;
        };
    }

    // ------------------------------------------------------------------
    // Counted loops (features/09)
    // ------------------------------------------------------------------

    /**
        The typer flattens a counted for-loop when it sits directly in a
        statement list: the counter declaration, bound declaration, and
        while are three sibling statements with no wrapping block.
        Regrouping restores the block form the loop lowerings match on.
    **/
    function regroupLoops(stmts:Array<TypedExpr>):Array<TypedExpr> {
        return PolicyQueries.regroupLoops(stmts);
    }

    function intervalCore(counterDecl:TypedExpr, boundDecl:TypedExpr, whileExpr:TypedExpr):Null<{
        index:TVar,
        start:TypedExpr,
        bound:TypedExpr,
        body:Array<TypedExpr>,
        counter:TVar
    }> {
        return PolicyQueries.intervalCore(counterDecl, boundDecl, whileExpr);
    }

    function matchInterval(e:TypedExpr):Null<{
        index:TVar,
        start:TypedExpr,
        bound:TypedExpr,
        body:Array<TypedExpr>,
        counter:TVar
    }> {
        return PolicyQueries.matchInterval(e);
    }

    function intervalShort(counterDecl:TypedExpr, whileExpr:TypedExpr):Null<{
        index:TVar,
        start:TypedExpr,
        bound:TypedExpr,
        body:Array<TypedExpr>,
        counter:TVar
    }> {
        return PolicyQueries.intervalShort(counterDecl, whileExpr);
    }

    function strideValue(e:TypedExpr):String {
        return switch (stripWrap(e).expr) {
            case TConst(TInt(_)): "Int32(" + expr(e) + ")";
            case TField(subj, fa) if (fieldName(fa) == "length"):
                // Haxe String.length counts UTF-16 code units. Swift's String.count
                // counts grapheme clusters.
                // Resident modules render String as [UInt16], where .count already
                // counts units; business modules need .utf16.count to keep index
                // loops aligned with the UTF-16 indexing ABI.
                if (isStringSubject(subj) && !types.resident)
                    return "Int32(" + receiverText(stripCast(subj)) + ".utf16.count)";
                // The receiver strips the typer's projection cast for the same reason
                // TArray does: indexing/counting never crosses the mutable line, and the
                // Null<ReadOnlyArray> -> Array unwrap cast must not become a container
                // conversion. (ReadOnlyIndexReceiver)
                return "Int32(" + receiverText(stripCast(subj)) + ".count)";
            case _: expr(e);
        };
    }

    function loopLines(loop:{
        index:TVar,
        start:TypedExpr,
        bound:TypedExpr,
        body:Array<TypedExpr>
    }, depth:Int):Array<String> {
        // The element loop drops the index binding only when it starts at
        // zero and the remaining body never reads that index.
        if (loop.body.length > 0 && switch (loop.start.expr) {
                case TConst(TInt(0)): true;
                case _: false;
            }) {
            var readsIndex = false;
            for (s in loop.body.slice(1)) {
                if (mentionsLocal(s, loop.index)) {
                    readsIndex = true;
                    break;
                }
            }
            if (!readsIndex)
                switch [loop.bound.expr, loop.body[0].expr] {
                    case [TField(array, fa), TVar(item, init)] if (fieldName(fa) == "length" && init != null):
                        switch (stripWrap(init).expr) {
                            case TArray(_, {expr: TLocal(index)}) if (index.id == loop.index.id):
                                final out = [indent(depth) + "for " + localName(item) + " in " + optionalExpr(array) + " {"];
                                final gb = matchGroupByBody(loop.body.slice(1));
                                if (gb != null) {
                                    for (l in blockLines(gb.prefix, depth + 1))
                                        out.push(l);
                                    out.push(indent(depth + 1) + "let " + localName(gb.entryVar) + " = " + expr(gb.entryInit));
                                    // The bucket is a class instance: append and
                                    // the put-back mutate the referenced object,
                                    // not the binding. The plain assignment in the
                                    // matched miss branch is consumed by this
                                    // restructure, so the emitted text never
                                    // reassigns the local and let is safe; a
                                    // reassignment elsewhere would fail the
                                    // swiftc compile gate loudly.
                                    out.push(indent(depth + 1) + "let " + localName(gb.bucketVar) + " = " + expr(gb.getCall) + " ?? "
                                        + types.of(gb.bucketVar.t) + "()");
                                    out.push(indent(depth + 1) + localName(gb.bucketVar) + ".append(" + expr(gb.valArg) + ")");
                                    out.push(indent(depth + 1) + expr(gb.builderSubj) + ".put(" + expr(gb.keyArg) + ", " + localName(gb.bucketVar) + ")");
                                } else {
                                    for (l in blockLines(loop.body.slice(1), depth + 1))
                                        out.push(l);
                                }
                                out.push(indent(depth) + "}");
                                return out;
                            default:
                        }
                    default:
                }
            }
        // A body that never reads the loop variable discards the binding.
        var readsIndex = false;
        for (s in loop.body) {
            if (mentionsLocal(s, loop.index)) {
                readsIndex = true;
                break;
            }
        }
        final name = readsIndex ? localName(loop.index) : "_";
        final out = [indent(depth)
            + "for "
            + name
            + " in stride(from: "
            + strideValue(loop.start)
            + ", to: "
            + strideValue(loop.bound)
            + ", by: 1) {"];
        final gb = matchGroupByBody(loop.body);
        if (gb != null) {
            // GroupByBucketValueSemantics: Swift arrays are value types,
            // so the builder put stores a copy and the trailing push
            // would never reach it. The loop re-emits as get-or-empty,
            // append, put, mirroring the Rust restructure macros/03
            // records for the same reason.
            for (l in blockLines(gb.prefix, depth + 1))
                out.push(l);
            out.push(indent(depth + 1) + "let " + localName(gb.entryVar) + " = " + expr(gb.entryInit));
            // The bucket is a class instance. Append and put-back update
            // the referenced object. This restructure consumes the plain
            // assignment in the matched miss branch, leaving the local
            // binding unchanged, so let is valid. swiftc reports any other
            // reassignment during compilation.
            out.push(indent(depth + 1)
                + "let "
                + localName(gb.bucketVar)
                + " = "
                + expr(gb.getCall)
                + " ?? "
                + types.of(gb.bucketVar.t)
                + "()");
            out.push(indent(depth + 1) + localName(gb.bucketVar) + ".append(" + expr(gb.valArg) + ")");
            out.push(indent(depth + 1) + expr(gb.builderSubj) + ".put(" + expr(gb.keyArg) + ", " + localName(gb.bucketVar) + ")");
            out.push(indent(depth) + "}");
            return out;
        }
        for (l in blockLines(loop.body, depth + 1))
            out.push(l);
        out.push(indent(depth) + "}");
        return out;
    }

    /**
        The expander's groupBy core (macros/03): an entry declaration, a
        bucket bound to the builder get, the miss branch that allocates
        and puts, and the push. Returns the pieces the restructured
        emission needs; anything else leaves the loop untouched.
    **/
    function matchGroupByBody(body:Array<TypedExpr>):Null<{
        prefix:Array<TypedExpr>,
        entryVar:TVar,
        entryInit:TypedExpr,
        builderSubj:TypedExpr,
        keyArg:TypedExpr,
        getCall:TypedExpr,
        bucketVar:TVar,
        valArg:TypedExpr
    }> {
        if (body.length < 1) {
            return null;
        }
        // The lambda body is one trailing TBlock containing the four core
        // statements, or as the four statements themselves.
        final core:Array<TypedExpr> = switch (body[body.length - 1].expr) {
            case TBlock(s) if (s.length == 4): s;
            case _: body.length == 4 ? body : null;
        }
        if (core == null) {
            return null;
        }
        final prefix = core == body ? [] : body.slice(0, body.length - 1);
        final entry = switch (core[0].expr) {
            case TVar(v, init) if (init != null): {v: v, init: init};
            case _: null;
        }
        if (entry == null) {
            return null;
        }
        final bucket = switch (core[1].expr) {
            case TVar(v, init) if (init != null):
                switch (stripWrap(init).expr) {
                    case TCall({expr: TField(subj, fa)}, args) if (fieldName(fa) == "get" && args.length == 1 && isSortedBuilderSubject(subj)):
                        {
                            v: v,
                            getCall: init,
                            builderSubj: subj,
                            keyArg: args[0]
                        };
                    case _: null;
                }
            case _: null;
        }
        if (bucket == null) {
            return null;
        }
        final missIsBucketIf = switch (core[2].expr) {
            case TIf(cond, _, _): mentionsLocal(cond, bucket.v);
            case _: false;
        }
        if (!missIsBucketIf) {
            return null;
        }
        final push = switch (core[3].expr) {
            case TCall({expr: TField(subj, fa)}, args) if (fieldName(fa) == "push" && args.length == 1):
                switch (stripWrap(subj).expr) {
                    case TLocal(v) if (v.id == bucket.v.id): args[0];
                    case _: null;
                }
            case _: null;
        }
        if (push == null) {
            return null;
        }
        return {
            prefix: prefix,
            entryVar: entry.v,
            entryInit: entry.init,
            builderSubj: bucket.builderSubj,
            keyArg: bucket.keyArg,
            getCall: bucket.getCall,
            bucketVar: bucket.v,
            valArg: push
        };
    }

    /** Whether a subject expression is a sorted-table builder instance. */
    function isSortedBuilderSubject(subj:TypedExpr):Bool {
        return switch (Context.follow(subj.t)) {
            case TInst(c, _): final cls = c.get(); cls.pack.join(".") == "std" && StringTools.startsWith(cls.name, "Sorted");
            case _: false;
        };
    }

    /**
        A `builder.get(key)` call on a SortedMap/SortedSet builder subject.
        The retrieved value is a reference into the builder in Haxe
        semantics; the generator tracks such locals so a later mutation can
        be written back. (BuilderBackedReference)
    **/
    function sortedBuilderGetSource(e:TypedExpr):Null<{builder:TypedExpr, key:TypedExpr}> {
        return switch (stripWrap(e).expr) {
            case TCall(fn, [key]):
                switch (stripWrap(fn).expr) {
                    case TField(subject, fa) if (fieldName(fa) == "get" && isSortedBuilderSubject(subject) && isSortedBuilderClass(subject.t)):
                        {builder: subject, key: key};
                    case _: null;
                }
            case _: null;
        };
    }

    /**
        True when the subject's Haxe type is a SortedMapBuilder or
        SortedSetBuilder (the mutable builder) and never the immutable built
        table. Only the builder carries `put`, so only a builder-backed
        local can be written back.
    **/
    function isSortedBuilderClass(t:Null<Type>):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): StringTools.endsWith(c.get().name, "Builder");
            case _: false;
        };
    }

    /**
        A SortedMap whose value type is Null<V> can store nil, but the
        Swift runtime keeps the value array non-optional (the type
        renderer strips the inner Null so get returns one optional layer).
        A put of a possibly-nil value therefore cannot force-unwrap; the
        nil case must not reach the store. Reads treat an absent
        key and a nil value the same (get returns nil for both), so
        guarding the put preserves the observable reads. (NullableSortedPut)
    **/
    function nullableSortedPutLines(e:TypedExpr, depth:Int):Null<Array<String>> {
        return switch (e.expr) {
            case TCall({expr: TField(subj, FInstance(_, _, cf))}, args)
                if (cf.get().name == "put" && args.length == 2 && isSortedBuilderSubject(subj) && swiftPresence(args[1]) != Present):
                nullablePutCounter += 1;
                final name = "np" + nullablePutCounter;
                [indent(depth)
                    + "if let "
                    + name
                    + " = "
                    + expr(args[1])
                    + " { "
                    + expr(subj)
                    + ".put("
                    + expr(args[0])
                    + ", "
                    + name
                    + ") }"];
            case _: null;
        };
    }

    /**
        A mutating method call on a local that was initialized from a
        builder's `get` writes the mutated value back to the builder. Haxe
        treats the retrieved value as a reference into the builder, so the
        mutation must persist; Swift arrays are value types and the local is
        a copy, so the generator emits the write-back itself.
        (BuilderBackedReference)
    **/
    function builderBackedMutationLines(e:TypedExpr, depth:Int):Null<Array<String>> {
        return switch (e.expr) {
            case TCall(fn, _):
                switch (stripWrap(fn).expr) {
                    case TField(subj, FInstance(_, _, cf)) if (isMutatingMethodName(cf.get().name)):
                        switch (stripWrap(subj).expr) {
                            case TLocal(v) if (builderBacked.exists(v.id)):
                                final src = builderBacked.get(v.id);
                                final tryKw = containsThrowingCall(e) ? "try " : "";
                                final discard = isDiscardedCall(e) ? "_ = " : "";
                                nullablePutCounter += 1;
                                final name = "np" + nullablePutCounter;
                                [indent(depth) + discard + tryKw + expr(e),
                                    indent(depth)
                                    + "if let "
                                    + name
                                    + " = "
                                    + localName(v)
                                    + " { "
                                    + expr(src.builder)
                                    + ".put("
                                    + expr(src.key)
                                    + ", "
                                    + name
                                    + ") }"];
                            case _: null;
                        }
                    case _: null;
                }
            case _: null;
        };
    }

    function isMutatingMethodName(name:String):Bool {
        return name == "push" || name == "pop" || name == "shift" || name == "unshift" || name == "splice" || name == "set" || name == "insert";
    }

    /**
        A Haxe array subscript store grows the array when the index equals
        its length, while Swift's subscript requires a valid index. The
        store binds the value once and appends when the index is at or past
        the end, so a loop that fills a fresh array from index zero works.
        (GrowingArrayStore)
    **/
    function growingArrayStoreLines(l:TypedExpr, r:TypedExpr, depth:Int, tryKw:String):Null<Array<String>> {
        return switch (stripWrap(l).expr) {
            case TArray(arr, idx):
                final arrText = expr(arr);
                final idxText = "Int(" + expr(idx) + ")";
                final valText = assignmentValue(l, r);
                // Only one branch runs, so the value is evaluated once
                // whichever way the bounds check falls.
                [indent(depth)
                    + "if "
                    + idxText
                    + " < "
                    + arrText
                    + ".count { "
                    + arrText
                    + "["
                    + idxText
                    + "] = "
                    + tryKw
                    + valText
                    + " } else { "
                    + arrText
                    + ".append("
                    + tryKw
                    + valText
                    + ") }"];
            case _: null;
        };
    }

    // ------------------------------------------------------------------
    // Counted fill (features/09)
    // ------------------------------------------------------------------

    /**
        CountedFillLowering: `TVar arr = new Array<T>()` immediately
        followed by a counted loop whose only use of arr is storing one
        element per iteration (an indexed store at the loop index, or a
        single push) reserves the bound once and appends per iteration.
    **/
    function fillFusion(stmts:Array<TypedExpr>, i:Int, depth:Int):Null<Array<String>> {
        final alloc = FusionPlan.allocOf(stmts, i);
        if (alloc == null) {
            return null;
        }
        final loop = matchInterval(stmts[i + 1]);
        if (loop == null) {
            return null;
        }
        final plan = FusionPlan.plan(alloc, loop);
        if (plan == null) {
            return null;
        }

        final arrName = localName(alloc.arr);
        final out:Array<String> = [];
        // append and reserveCapacity update the object referenced by this
        // class instance. Use var when the local binding receives a
        // different array.
        out.push(indent(depth)
            + (mutated.exists(alloc.arr.id) ? "var " : "let ")
            + arrName
            + " = "
            + arrayRuntimeText(SwiftRuntime.ARRAY_CLASS + "<" + types.of(alloc.elem) + ">()"));
        out.push(indent(depth) + arrName + ".reserveCapacity(Int(max(" + expr(loop.bound) + ", 0)))");
        out.push(indent(depth) + "for " + (plan.readsIndex ? localName(loop.index) : "_") + " in stride(from: " + strideValue(loop.start) + ", to: "
            + strideValue(loop.bound) + ", by: 1) {");
        for (step in plan.steps) {
            switch (step) {
                case NonStoreBatch(batch):
                    for (l in blockLines(batch, depth + 1))
                        out.push(l);
                case StoreValue(value):
                    // expr() carries no try marker for a plain call; the
                    // append statement adds one, unless the rendered value
                    // already begins with its own marker.
                    final storeText = expr(value);
                    final storeTry = containsThrowingCall(value) && !(storeText.substr(0, 4) == "try ") ? "try " : "";
                    out.push(indent(depth + 1) + arrName + ".append(" + storeTry + storeText + ")");
                case PushValue(arg):
                    final pushText = expr(arg);
                    final pushTry = containsThrowingCall(arg) && !(pushText.substr(0, 4) == "try ") ? "try " : "";
                    out.push(indent(depth + 1) + arrName + ".append(" + pushTry + pushText + ")");
            }
        }
        out.push(indent(depth) + "}");
        return out;
    }

    // ------------------------------------------------------------------
    // Expressions
    // ------------------------------------------------------------------

    function floatLiteral(f:String):String {
        final withInteger = (f.length > 0 && f.charAt(0) == ".") ? "0" + f : (f.length > 2
            && f.charAt(0) == "-"
            && f.charAt(1) == "." ? "-0" + f.substr(1) : f);
        return StringTools.endsWith(withInteger, ".") ? withInteger + "0" : withInteger;
    }

    /**
        P5.2: lower(e) wraps expr(e) with the fact-carrying Lowered value.
        presence comes from swiftPresence (P5.1); other axes null until
        their migration steps. Callers migrate to coerce(lower(...), dest)
        starting P5.3.
    **/
    function lower(e:TypedExpr):Lowered {
        return lowerText(e, expr(e));
    }

    function lowerText(e:TypedExpr, text:String):Lowered {
        return {
            text: text,
            storage: null,
            presence: swiftPresence(e),
            errorDomain: null,
            unit: null,
            origin: null,
            pos: e.pos
        };
    }

    function expr(e:TypedExpr):String {
        final int64Expr = int64Expression(e);
        if (int64Expr != null)
            return int64Expr;
        final wrapperValue = ValueTypeSupport.syntheticValue(e);
        if (wrapperValue != null)
            return valueTypeSynthetic(e, wrapperValue);
        final query = enumQuery(e);
        if (query != null)
            return query;
        switch (e.expr) {
            case TTry(_, _):
                return fail(e, "try region lowers at statement, initializer, or return position");
            case TSwitch(_, _, _):
                return switchExpression(e);
            case TConst(c):
                switch (c) {
                    case TInt(v): return Std.string(v);
                    case TFloat(f):
                        // A literal the target precision cannot represent folds
                        // to the value its runtime conversion yields; swiftc
                        // reports the unfolded spelling as underflow/overflow
                        // during conversion. (ConstantFold)
                        final foldedLiteral = ConstantFold.outOfRangeLiteral(f, FloatPrecision.isF32());
                        if (foldedLiteral == null)
                            return floatLiteral(f);
                        return switch (foldedLiteral) {
                            case FRPosInfinity: FloatPrecision.isF32() ? "Float.infinity" : "Double.infinity";
                            case FRNegInfinity: FloatPrecision.isF32() ? "-Float.infinity" : "-Double.infinity";
                            case FRZero(negative): floatLiteral(negative ? "-0.0" : "0.0");
                            case FRNan: floatLiteral(f);
                            case FRLeastNonzero: FloatPrecision.isF32() ? "Float.leastNonzeroMagnitude" : "Double.leastNonzeroMagnitude";
                        };
                    case TString(s):
                        // The resident ABI carries strings as unit arrays
                        // (docs/specs/features/08-strings-and-unicode.md); business modules keep the
                        // native literal. The resident branch already materializes the unit array
                        // (O(n) once), so it uses the raw literal; the native branch wraps large
                        // non-ASCII literals so the parse loop is not O(n^2) on a non-native String.
                        return stringLiteralExpr(s);
                    case TBool(b): return b ? "true" : "false";
                    case TNull: return "nil";
                    case TThis: return "self";
                    case TSuper: return "super";
                    case _: return fail(e, "constant has no Swift lowering");
                }
            case TLocal(v):
                if (subst.exists(v.id)) {
                    return subst.get(v.id);
                }
                if (stringAccumulators.exists(v.id)) {
                    return "String(decoding: " + localName(v) + ", as: UTF16.self)";
                }
                return localName(v);
            case TArray(arr, idx):
                final mapReceiver = mapBackingReceiver(arr);
                // The receiver strips the typer's projection cast: indexing a
                // Null<ReadOnlyArray> field inserts an unsafe cast into the
                // read-only view path. Rendering that projection as a new
                // mutable container would change storage for a value read
                // that never crosses the mutable line.
                // (ReadOnlyIndexReceiver)
                final receiver = mapReceiver == null ? stripCast(arr) : arr;
                final read = mapReceiver == null ? receiverText(receiver) + "[Int(" + narrowedText(idx) + ")]" : expr(mapReceiver)
                    + "["
                    + narrowedText(idx)
                    + "]";
                // haxe.io.Bytes reads carry UInt8 elements; the Haxe
                // access widens to Int.
                return mapReceiver == null && isBytesType(arr) ? "Int32(" + read + ")" : read;
            case TBinop(op, l, r):
                return binop(e, op, l, r);
            case TUnop(op, post, subj):
                return unop(e, op, post, subj);
            case TField(subj, fa):
                return field(subj, fa);
            case TTypeExpr(t):
                return typeExpr(t);
            case TParenthesis(inner):
                return expr(inner);
            case TObjectDecl(fields):
                return objectLiteral(e, fields);
            case TArrayDecl(elems):
                final elemType = switch (e.t) {
                    case TInst(_, params) if (params.length > 0): params[0];
                    case _: null;
                };
                final elemFloat = isFloatLeafType(elemType);
                final renderedElems = [
                    for (x in elems) {
                        var t = elemType != null
                            && StaticFieldHelper.isReadOnlyArrayType(elemType) ? arrayBoundaryText(x, elemType) : expr(x);
                        if (elemFloat && isIntType(emittedType(x))) t = intToFloatText(t);
                        // A non-optional element type rejects a nullable
                        // element; the element unwraps at the literal. A
                        // compound element carries the wrap in parentheses so
                        // the bang binds to the whole value, and a null
                        // literal has no value to unwrap.
                        // (ArrayLiteralElementDemand)
                        if (elemType != null && !isNullLeafType(elemType) && swiftPresence(x) == MaybeAbsent && !StringTools.endsWith(t,
                            "!")) t = switch (stripWrap(x).expr) {
                                case TLocal(_): t + "!";
                                case _: "(" + t + ")!";
                            };
                        t;
                    }
                ];
                final inner = "[" + renderedElems.join(", ") + "]";
                // A Swift array literal of concrete implementations infers
                // `[Any]` when the Haxe element type is an interface, losing
                // the protocol members; the interface element type is carried
                // explicitly so the existential stays in the array.
                final body = isInterfaceType(elemType) ? "(" + inner + " as [" + types.of(elemType) + "])" : inner;
                return arrayRuntimeText(elemType == null ? SwiftRuntime.ARRAY_CLASS + "(" + body + ")" : SwiftRuntime.ARRAY_CLASS + "<" + types.of(elemType) + ">(" + body + ")");
            case TCall(fn, args):
                final interop = swiftInteropCall(e, fn, args);
                return interop != null ? interop : call(fn, args);
            case TNew(c, params, args):
                final interopNew = swiftInteropNew(e, c.get(), args);
                return interopNew != null ? interopNew : newExpr(c, params, args);
            case TMeta(_, inner):
                return expr(inner);
            case TCast(inner, _):
                return castText(inner, e.t);
            case TEnumParameter(se, ef, index):
                final en = switch (Context.follow(se.t)) {
                    case TEnum(r, _): r.get();
                    case _: return fail(e, "enum payload only lowers inside a variant switch arm");
                };
                final names = payloadNames(ef);
                final pat = [for (i in 0...names.length) i == index ? "let " + names[i] : "_"].join(", ");
                final n = names[index];
                final defArm = Lambda.count(en.constructs) > 1 ? "\n    default: fatalError(\"unreachable enum payload\")" : "";
                return "({ () -> " + types.of(e.t) + " in\n    switch " + expr(se) + " {\n    case ." + SwiftDecl.lowerFirst(ef.name) + "(" + pat
                    + "): return " + n + defArm + "\n    }\n})()";
            case TEnumIndex(inner):
                return expr(inner);
            case TFunction(f):
                return functionLiteral(f);
            case TIf(c, t, f) if (f != null):
                final coalescing = coalescingSiteFor(e);
                if (coalescing != null)
                    return lowerCoalescingExpression(coalescing).text;
                final optional = optionalIf(e, c, t, f);
                if (optional != null)
                    return optional;
                final guarded = guardedLookupIf(e, c, t, f);
                if (guarded != null)
                    return guarded;
                // A flow-narrowed optional local is proven non-nil inside this
                // guarded scope, so its Swift declaration stays optional while the
                // value is not: the ternary test force-unwraps it like every other
                // narrowed read. (NarrowedTernaryCondition)
                final condition = isNarrowed(c) ? narrowedText(c) : expr(c);
                // A condition the emitter already folded to its constant
                // renders the live arm alone; the dead arm would earn a
                // will-never-be-executed diagnostic from Swift.
                // (FoldedConditionArm)
                if (condition == "true" || condition == "false") {
                    final takeTrue = condition == "true";
                    final foldedSnapshot = saveNarrowed();
                    applyNarrowed(c, takeTrue);
                    final armText = ternaryBranch(takeTrue ? t : f, e);
                    restoreNarrowed(foldedSnapshot);
                    return armText;
                }
                final trueSnapshot = saveNarrowed();
                applyNarrowed(c, true);
                final trueText = ternaryBranch(t, e);
                restoreNarrowed(trueSnapshot);
                final falseSnapshot = saveNarrowed();
                applyNarrowed(c, false);
                final falseText = ternaryBranch(f, e);
                restoreNarrowed(falseSnapshot);
                return "(" + condition + " ? " + trueText + " : " + falseText + ")";
            case TBlock(stmts):
                final prop = resultPropagationInfo(e);
                if (prop != null) {
                    return resultPropExpr(prop);
                }
                return blockExpression(stmts);
            case TIf(_, _, null) | TWhile(_, _, _):
                return "({\n" + stmtLines(e, 1).join("\n") + "\n})()";
            case _:
                return fail(e, "expression has no Swift lowering in the subset");
        }
    }

    /**
        A ternary branch must match its sibling's Swift type. When the
        ternary itself is non-optional, an optional branch is unwrapped.
    **/
    function ternaryBranch(b:TypedExpr, whole:TypedExpr):String {
        var text = expr(b);
        // An optional arm (or a laundering cast of one) unwraps only when the
        // whole ternary is non-optional; a local appends !, a field access
        // parenthesises, and any other shape stays as-is.
        final role:DestinationRole = switch (stripWrap(b).expr) {
            case TLocal(_) | TField(_, _): ArithmeticOperand;
            case _: Discard;
        };
        final presence:Presence = (swiftPresence(b) != Present || castLaundersOptional(b)) ? MaybeAbsent : Present;
        text = SwiftCoerce.coerce(
            { text: text, storage: null, presence: presence, errorDomain: null, unit: null, origin: null, pos: b.pos },
            { type: b.t, admitsAbsence: (swiftPresence(whole) != Present), role: role, errorSlot: null });
        // Haxe unifies an Int arm with a Float sibling, so the ternary's Haxe
        // type is the module real while that arm still renders as an integer.
        // Widen the arm here so both Swift arms share one type.
        if (isFloatLeafType(whole.t) && isIntType(emittedType(b)))
            text = intToFloatText(text);
        // Swift needs both arms to share a type; a concrete branch widens to
        // the interface the Haxe ternary unified on.
        if (isInterfaceType(whole.t) && isNamedRefType(b.t) && types.of(b.t) != types.of(whole.t))
            text = "(" + text + " as " + types.of(whole.t) + ")";
        return text;
    }

    function enumIndexEqualityExpr(l:TypedExpr, r:TypedExpr, op:Binop):Null<String> {
        final lIsInt = switch (stripWrap(l).expr) { case TConst(TInt(_)): true; case _: false; };
        final rIsInt = switch (stripWrap(r).expr) { case TConst(TInt(_)): true; case _: false; };
        if (lIsInt == rIsInt)
            return null;
        final intSide = lIsInt ? l : r;
        final otherSide = lIsInt ? r : l;
        final enumSide = switch (stripWrap(otherSide).expr) {
            case TEnumIndex(inner): inner;
            case _: otherSide;
        };
        final idx = switch (stripWrap(intSide).expr) {
            case TConst(TInt(v)): v;
            case _: return null;
        };
        final en = switch (Context.follow(enumSide.t)) {
            case TEnum(eRef, _): eRef.get();
            case _: return null;
        };
        var matched:Null<EnumField> = null;
        for (ef in en.constructs) {
            if (ef.index == idx) {
                matched = ef;
                break;
            }
        }
        if (matched == null)
            return null;
        final argCount = switch (matched.type) {
            case TFun(args, _): args.length;
            case _: 0;
        };
        final pat = "." + SwiftDecl.lowerFirst(matched.name) + (argCount > 0 ? "(" + [for (_ in 0...argCount) "_"].join(", ") + ")" : "");
        final hit = op == OpEq ? "true" : "false";
        final miss = op == OpEq ? "false" : "true";
        return "({ switch " + expr(enumSide) + " { case " + pat + ": return " + hit + "; default: return " + miss + " } })()";
    }

    function isNamedRefType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(_, _): true;
            case _: false;
        };
    }

    public static function emissionTrace(tag:String, text:String, pos:haxe.macro.Expr.Position = null):Void {
        #if boring_fold_debug
        Sys.stderr().writeString("KTRACE " + tag + " [" + text + "]\n");
        #end
        EmitSink.record(tag, pos, text);
    }

    function optionalIf(e:TypedExpr, c:TypedExpr, ifTrue:TypedExpr, ifFalse:TypedExpr):Null<String> {
        final site = optionalIfSite(c, ifTrue, ifFalse);
        if (site == null)
            return null;
        final liftTry = suppressResultPropTryDepth == 0 && (containsResultProp(site.target) || containsResultProp(site.fallback));
        if (liftTry)
            suppressResultPropTryDepth++;
        final targetText = expr(site.target);
        // A parameter carrying a native Swift default is bound non-optionally
        // (SwiftParameterPlan.NativeValueDefault), so a Haxe null guard over it
        // can never be taken and "p ?? fallback" warns that the left side is
        // non-optional. The value arm of the guard is the whole expression then.
        final declaredParam = switch (stripWrap(site.target).expr) {
            case TLocal(v): parameterPlansByLocal.get(v.id);
            case _: null;
        };
        if (declaredParam != null && !isNullLeafType(declaredParam.parameterType)) {
            if (liftTry) {
                suppressResultPropTryDepth--;
                return "try " + targetText;
            }
            return targetText;
        }
        emissionTrace("OPTIONAL_IF", targetText, e.pos);
        final fallbackText = coalescingFallbackText(site.fallback, e.t);
        if (liftTry)
            suppressResultPropTryDepth--;
        final body = targetText + " ?? " + fallbackText;
        return liftTry ? "try (" + body + ")" : "(" + body + ")";
    }

    /** Shared structural decision for nil-merge lowering and array boundaries. */
    function optionalIfSite(c:TypedExpr, ifTrue:TypedExpr, ifFalse:TypedExpr):Null<{target:TypedExpr, fallback:TypedExpr}> {
        var target:Null<TypedExpr> = null;
        var comparison:Null<Binop> = null;
        switch (stripWrap(c).expr) {
            case TBinop(op, left, right) if (op == OpEq || op == OpNotEq):
                comparison = op;
                if (isNullExpr(right)) {
                    target = optionalGuardTarget(left);
                } else if (isNullExpr(left)) {
                    target = optionalGuardTarget(right);
                }
            case _:
        }
        if (target == null) {
            return null;
        }
        final trueMatches = branchIsTarget(ifTrue, target);
        final falseMatches = branchIsTarget(ifFalse, target);
        // Only the exactly-one-matching-arm shape is a coalescing site: two
        // matching arms are a redundant compare, no matching arm is not a
        // narrow at all.  Check the shape before the default-argument
        // provenance guard: an ordinary null guard can also be recognized as
        // a coalescing site by the expander, but must not be left as a Swift
        // ternary with an optional arm.
        if (trueMatches == falseMatches) {
            return null;
        }
        // The target arm must be selected by the non-null outcome of the
        // comparison; otherwise a nil-merge would change the original branch.
        if ((comparison == OpNotEq) != trueMatches)
            return null;
        final fallback = trueMatches ? ifFalse : ifTrue;
        return {target: target, fallback: fallback};
    }

    /**
        The operand of a null comparison whose matched arm can be proven
        non-optional. Locals and member chains are stable (no side effects)
        and render the same in the condition and the arm.
    **/
    function optionalGuardTarget(e:TypedExpr):Null<TypedExpr> {
        return switch (stripWrap(e).expr) {
            case TLocal(v): valueExpr(v);
            case TField(_, _): stripWrap(e);
            case TCall(fn, _) if (isStableLookupCall(fn)): stripWrap(e);
            case _: null;
        };
    }

    /** A `receiver.get(k)`/`receiver.at(i)` lookup is stable across a guard and its arm. */
    function isStableLookupCall(fn:TypedExpr):Bool {
        return switch (stripWrap(fn).expr) {
            case TField(subj, FInstance(_, _, cf)): (cf.get().name == "get" || cf.get().name == "at") && isStableAccess(subj);
            case _: false;
        };
    }

    function isStableAccess(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(_) | TField(_, _): true;
            case _: false;
        };
    }

    function branchIsTarget(e:TypedExpr, target:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TBlock([single]): branchIsTarget(single, target);
            case _: sameAccess(e, target);
        };
    }

    /**
        Structural identity for the stable access shapes a null guard can
        narrow: locals and member chains. Rendered text is not compared
        because the same node can render differently under a wrapper.
    **/
    function sameAccess(a:TypedExpr, b:TypedExpr):Bool {
        return switch [stripWrap(a).expr, stripWrap(b).expr] {
            case [TLocal(va), TLocal(vb)]: va.id == vb.id;
            case [TField(sa, fa), TField(sb, fb)]: fieldName(fa) == fieldName(fb) && sameAccess(sa, sb);
            case [TIdent(na), TIdent(nb)]: na == nb;
            case [TConst(ca), TConst(cb)]: Type.enumEq(ca, cb);
            case [TCall(fa, aa), TCall(fb, ab)]: isStableLookupCall(fa) && aa.length == ab.length && sameAccess(fa, fb) && sameAccessAll(aa, ab);
            case _: false;
        };
    }

    function sameAccessAll(a:Array<TypedExpr>, b:Array<TypedExpr>):Bool {
        for (i in 0...a.length) {
            if (!sameAccess(a[i], b[i]))
                return false;
        }
        return true;
    }

    /**
        `map.has(k) ? map.get(k) : fallback`: the guard proves the lookup is
        present, so nil-coalescing both keeps the check and drops the optional
        arm Swift rejects in a non-optional context.
    **/
    function guardedLookupIf(e:TypedExpr, c:TypedExpr, ifTrue:TypedExpr, ifFalse:TypedExpr):Null<String> {
        final guard = mapHasKey(c);
        if (guard == null) {
            return null;
        }
        final trueGet = matchingMapGet(ifTrue, guard);
        final falseGet = matchingMapGet(ifFalse, guard);
        // Exactly one arm may be the guarded lookup; both is a redundant
        // comparison and neither is not a guarded lookup at all.
        if ((trueGet == null) == (falseGet == null)) {
            return null;
        }
        final getCall = trueGet != null ? trueGet : falseGet;
        final fallback = trueGet != null ? ifFalse : ifTrue;
        // `get(k) ?? nil` would infer the double-optional overload of `??`,
        // so the nil fallback renders as the lookup itself: `get` already
        // returns nil when the key is absent.
        if (isNullExpr(fallback)) {
            return expr(getCall);
        }
        final liftTry = suppressResultPropTryDepth == 0 && (containsResultProp(getCall) || containsResultProp(fallback));
        if (liftTry)
            suppressResultPropTryDepth++;
        final getText = expr(getCall);
        emissionTrace("GUARD_LOOKUP", getText, e.pos);
        final fallbackText = coalescingFallbackText(fallback, e.t);
        if (liftTry)
            suppressResultPropTryDepth--;
        final body = getText + " ?? " + fallbackText;
        return liftTry ? "try (" + body + ")" : body;
    }

    function mapHasKey(e:TypedExpr):Null<{subject:TypedExpr, key:TypedExpr}> {
        return switch (stripWrap(e).expr) {
            case TCall(fn, [key]):
                switch (stripWrap(fn).expr) {
                    case TField(subject, fa) if (fieldName(fa) == "has"):
                        {subject: subject, key: key};
                    case _: null;
                }
            case _: null;
        };
    }

    function matchingMapGet(e:TypedExpr, guard:{subject:TypedExpr, key:TypedExpr}):Null<TypedExpr> {
        return switch (stripWrap(e).expr) {
            case TCall(fn, [key]):
                switch (stripWrap(fn).expr) {
                    case TField(subject, fa) if (fieldName(fa) == "get" && sameAccess(subject, guard.subject) && sameAccess(key, guard.key)):
                        stripWrap(e);
                    case _: null;
                }
            case _: null;
        };
    }

    function valueExpr(v:TVar):TypedExpr {
        return {t: v.t, pos: Context.currentPos(), expr: TLocal(v)};
    }

    /** Lowers an abstract implementation block to a Swift value wrapper. */
    function valueTypeSynthetic(wrapper:TypedExpr, value:TypedExpr):String {
        final plan = ValueTypePlan.planValueTypeSynthetic(wrapper, value, {
            markedAbstractOfType: ValueTypeSupport.markedAbstractOfType,
            localValues: valueTypeLocalValues,
            activeAbstract: () -> currentClass == null ? null : ValueTypeSupport.markedAbstractOfClass(currentClass),
            activeField: (a, n) -> n == null ? null : ValueTypeSupport.memberField(a, n),
            activeFieldName: () -> currentField,
            stripValue: stripWrap,
            wrapNative: true
        });
        final abs = plan.abstractType;
        if (abs == null)
            return expr(value);
        final locals = plan.locals;
        final nativeOperator = plan.nativeOperator;
        return switch (plan.kind) {
            case ValueTypeBinary(op, left, right):
                final field = plan.field;
                if (field == null) expr(value) else {
                    // Swift wrapper types are structs: the inlined wrapper
                    // operator body performs the arithmetic on the stored
                    // representation, so both operands are read as that field
                    // and the result is wrapped again. Leaving an operand
                    // wrapped would emit e.g. `Double + Ic` because the
                    // wrapper has no implicit conversion to its representation.
                    // (ValueTypeArithmeticOperand)
                    final rendered = valueTypeOperand(left, locals, abs, true) + " " + opStr(op, isIntTyped(left) && isIntTyped(right)) + " "
                        + valueTypeOperand(right, locals, abs, true);
                    abs.name + "(" + rendered + ")";
                }
            case ValueTypeUnary(op, subject):
                final field = plan.field;
                if (field == null) expr(value) else {
                    final rendered = "-" + valueTypeOperand(subject, locals, abs, true);
                    abs.name + "(" + rendered + ")";
                }
            case _:
                // An inline wrapper constructor binds its argument to a local
                // named after the parameter; that binding is a synthetic local
                // of the wrapper block, so the representation value resolves
                // through it exactly like a binary operator operand.
                final resolved = switch (stripWrap(value).expr) {
                    case TLocal(v) if (locals.exists(v.id)): locals.get(v.id);
                    case _: value;
                };
                final text = optionalExpr(resolved);
                abs.name
                + "("
                + (isIntType(emittedType(resolved)) && ValueTypeSupport.isFloatRepresentation(abs) ? intToFloatText(text) : text)
                + ")";
        };
    }

    function valueTypeLocalValues(wrapper:TypedExpr):Map<Int, TypedExpr> {
        return PolicyQueries.valueTypeLocalValues(wrapper);
    }

    function valueTypeOperand(value:TypedExpr, locals:Map<Int, TypedExpr>, ?abs:AbstractType, asRepresentation:Bool = false):String {
        // A synthetic local of the wrapper block stands for its bound value;
        // resolve it before the representation decision so an accessor over a
        // static field is unboxed like any other wrapper operand.
        // (ValueTypeArithmeticOperand)
        final resolved = switch (stripWrap(value).expr) {
            case TLocal(v) if (locals.exists(v.id)): locals.get(v.id);
            case _: value;
        };
        var source = resolved;
        var wrapperOperand = false;
        var decorated = true;
        while (decorated) {
            if (abs != null) {
                final sourceAbs = ValueTypeSupport.markedAbstractOfType(source.t);
                if (sourceAbs != null && ValueTypeSupport.sameAbstract(sourceAbs, abs))
                    wrapperOperand = true;
            }
            switch (source.expr) {
                case TCast(inner, _):
                    source = inner;
                case TMeta(_, inner):
                    source = inner;
                case _:
                    decorated = false;
            }
        }
        // A representation operand strips the unboxing cast: this function
        // appends the stored field itself, so rendering the cast would name the
        // field twice. Non-wrapper operands keep their cast rendering because
        // no field is appended for them. (ValueTypeCastUnbox)
        final rendered = expr(asRepresentation && wrapperOperand ? source : resolved);
        final fieldName = abs == null ? "" : ValueTypeSupport.representationFieldName(abs);
        final alreadyRepresentation = switch (stripWrap(resolved).expr) {
            case TLocal(v) if (subst.exists(v.id)
                && (subst.get(v.id) == fieldName || StringTools.endsWith(subst.get(v.id), "." + fieldName))): true;
            case _: false;
        };
        return asRepresentation && wrapperOperand && !alreadyRepresentation ? rendered + "." + fieldName : rendered;
    }

    function enumQuery(e:TypedExpr):Null<String> {
        return switch (PolicyQueries.enumQueryPlan(e)) {
            case null: null;
            case LengthCount(count): Std.string(count);
            case AliasIndex(subj, index): expr(subj) + "[Int(" + expr(index) + ")]";
            case EntryIndex(en, index):
                imports.type(en.module, en.name);
                en.name + ".allCases[Int(" + expr(index) + ")]";
            case EnumKindQuery(kind, en, args):
                imports.type(en.module, en.name);
                switch (kind) {
                    case QCollection: en.name + ".allCases";
                    case QName:
                        // A name read on a createEnum result unwraps the
                        // failable raw-value initializer the lookup emits.
                        final subject = args[0];
                        final unwrap = isNullLeafType(subject.t) || EnumQueryExpander.markerKind(subject) == QLookup;
                        types.resident
                            ? "Array(" + expr(subject) + (unwrap ? "!" : "") + ".rawValue.utf16)"
                            : expr(subject) + (unwrap ? "!" : "") + ".rawValue";
                    case QLookup: types.resident ? en.name + "(rawValue: String(decoding: " + expr(args[1]) + ", as: UTF16.self))" : en.name + "(rawValue: " + expr(args[1]) + ")";
                }
        }
    }

    function functionLiteral(f:TFunc):String {
        final previousOptional = currentFuncReturnsOptional;
        final previousReturn = currentReturnType;
        currentFuncReturnsOptional = isNullLeafType(f.t);
        // TFunc.t is the lambda's own return type; return-position sites read
        // currentReturnType, which without this seeding holds the enclosing
        // MEMBER's return type. Sites whose destination is NOT this return type
        // (blockExpression: an inline helper's block) must not read it.
        currentReturnType = Context.follow(f.t);
        final result = functionLiteralInner(f);
        currentReturnType = previousReturn;
        currentFuncReturnsOptional = previousOptional;
        return result;
    }

    function functionLiteralInner(f:TFunc):String {
        final params = [for (a in f.args) a.v.name + ": " + types.of(a.v.t)].join(", ");
        // TFunc.t is the declared return type of the literal.
        final resultRet = SwiftType.stdResultParams(f.t);
        final ret = resultRet != null ? types.of(resultRet.ok) : types.of(f.t);
        // A zero-argument Void literal is the thunk shape the harness
        // passes around; a throwing body must say so to match the
        // parameter's `() throws -> Void` type.
        final throwsKw = (resultRet != null || (f.args.length == 0 && isVoidReturnType(f.t) && containsThrowingCall(f.expr))) ? "throws " : "";
        final head = "{ (" + params + ") " + throwsKw + "-> " + ret + " in";
        final bodyStmts = statementsOf(f.expr);
        if (resultRet == null && bodyStmts.length == 1) {
            switch (bodyStmts[0].expr) {
                case TReturn(r) if (r != null):
                    // The fast path must apply the same destination handling
                    // as the multi-statement path below: the lambda's own
                    // return type is the destination, so a ReadOnlyArray return
                    // (or an Int-into-Float widening) has to convert the
                    // returned value too. A switch subject keeps the
                    // multi-statement rendering, which routes through
                    // switchReturn. (DestinationRequirementCarried)
                    final isSwitchExpr = switch (stripWrap(r).expr) {
                        case TSwitch(_, _, _): true;
                        case _: false;
                    };
                    if (!isSwitchExpr) {
                        var retText = expr(r);
                        final readOnlyReturn = currentReturnType != null && StaticFieldHelper.isReadOnlyArrayType(currentReturnType);
                        if (readOnlyReturn)
                            retText = arrayBoundaryText(r, currentReturnType);
                        if (isIntType(emittedType(r)) && currentReturnType != null && isFloatLeafType(currentReturnType))
                            retText = intToFloatText(retText);
                        final tryKw = containsThrowingCall(r) ? "try " : "";
                        return head + " " + tryKw + retText + " }";
                    }
                case _:
            }
        }
        return head + "\n" + blockLines(bodyStmts, 1).join("\n") + "\n}";
    }

    function isVoidReturnType(t:Null<Type>):Bool {
        if (t == null)
            return true;
        return switch (Context.follow(t)) {
            case TAbstract(a, _): a.get().name == "Void";
            case _: false;
        };
    }

    function functionLiteralNamed(name:String, f:TFunc):String {
        final previous = currentLocalName;
        currentLocalName = name;
        final result = functionLiteral(f);
        currentLocalName = previous;
        return result;
    }

    function binop(e:TypedExpr, op:Binop, l:TypedExpr, r:TypedExpr):String {
        switch (op) {
            case OpBoolAnd:
                final liftTry = suppressResultPropTryDepth == 0 && (containsResultProp(l) || containsResultProp(r));
                if (liftTry)
                    suppressResultPropTryDepth++;
                final left = operand(l, op, false);
                final snapshot = saveNarrowed();
                applyNarrowed(l, true);
                final right = operand(r, op, true);
                restoreNarrowed(snapshot);
                if (liftTry)
                    suppressResultPropTryDepth--;
                final body = left + " && " + right;
                return liftTry ? "try (" + body + ")" : body;
            case OpBoolOr:
                final liftTry = suppressResultPropTryDepth == 0 && (containsResultProp(l) || containsResultProp(r));
                if (liftTry)
                    suppressResultPropTryDepth++;
                final left = operand(l, op, false);
                final snapshot = saveNarrowed();
                applyNarrowed(l, false);
                final right = operand(r, op, true);
                restoreNarrowed(snapshot);
                if (liftTry)
                    suppressResultPropTryDepth--;
                final body = left + " || " + right;
                return liftTry ? "try (" + body + ")" : body;
            case OpAssign:
                final map = mapAssignment(l);
                final rhs = assignmentValue(l, r);
                return map == null ? assignTarget(l) + " = " + rhs : expr(map.receiver) + "[" + mapKeyText(map.key) + "] = " + rhs;
            case OpAssignOp(OpAdd) if (isStringTyped(l)):
                // Haxe appends any value to a String with its string form;
                // Swift's `+=` needs the converted right side. A builder-backed
                // accumulator appends the unit-array form instead.
                final acc = accumulatorLocal(l);
                if (acc != null) {
                    return localName(acc) + " += " + accumulatorAppendText(r);
                }
                return assignTarget(l) + " += " + stdString(r, false);
            case OpAssignOp(inner):
                final rhs = expr(r);
                // Haxe promotes Int into Float compound arithmetic; Swift has
                // no implicit conversion, so the Int right side widens first
                // (numbers ruling).
                final widened = isArithmeticOp(inner) && isFloatTyped(l) && isIntType(emittedType(r)) ? intToFloatText(rhs) : rhs;
                return assignTarget(l) + " " + symbolOf(inner, l, r) + "= " + widened;
            case OpAdd:
                if (isUnitArrayTyped(e) && addLeafCount(e) >= 4) {
                    return splitConcat(e);
                }
                if (isStringTyped(e)) {
                    return templateLiteral(l, r);
                }
                // Haxe promotes Int into Float addition; Swift does not, so
                // the Int side widens exactly as in the generic arithmetic.
                if ((isFloatTyped(l) || isFloatTyped(r)) && (isFloatTyped(l) != isFloatTyped(r))) {
                    return floatAware(operand(l, op, false), l) + " " + symbolOf(op, l, r) + " " + floatAware(operand(r, op, true), r);
                }
                return optionalOperand(l, op, false) + " " + symbolOf(op, l, r) + " " + optionalOperand(r, op, true);
            case OpUShr:
                // `>>>` reinterprets the bits: UInt32(Int32) traps on a
                // negative argument, so both sides cross through the
                // bit-pattern initializers (numbers ruling).
                return "Int32(bitPattern: UInt32(bitPattern: " + expr(l) + ") >> UInt32(bitPattern: " + expr(r) + "))";
            case OpDiv:
                // Haxe `/` on two Int operands yields Float; Swift `/` on
                // Int32 stays integral, so the operands widen first. The
                // widening target is the module real (feature spec 23).
                if (isIntTyped(l) && isIntTyped(r)) {
                    final right = switch (stripWrap(r).expr) {
                        case TConst(TInt(n)): Std.string(n);
                        case _: realType() + "(" + expr(r) + ")";
                    };
                    return realType() + "(" + expr(l) + ") / " + right;
                }
                return floatAware(operand(l, op, false), l) + " / " + floatAware(operand(r, op, true), r);
            case OpMod if (isFloatTyped(l) || isFloatTyped(r)):
                // Swift has no `%` for a floating point operand.
                return floatAware(operand(l, op, false), l) + ".truncatingRemainder(dividingBy: " + floatAware(operand(r, op, true), r) + ")";
            case OpEq | OpNotEq:
                if (!isNullConstant(l) && !isNullConstant(r) && (isTypeParameterType(l.t) || isTypeParameterType(r.t))) {
                    // A bare generic operand has no Equatable constraint, so the
                    // comparison renders through the value description, the same
                    // route the test-helper comparators use.
                    final compare = op == OpEq ? "==" : "!=";
                    return "String(describing: " + expr(l) + ") " + compare + " String(describing: " + expr(r) + ")";
                }
                if (!isNullConstant(l) && !isNullConstant(r) && types.usesIdentityEquality(l.t) && types.usesIdentityEquality(r.t)) {
                    final identity = op == OpEq ? "===" : "!==";
                    return identityOperand(l, op, false) + " " + identity + " " + identityOperand(r, op, true);
                }
                if (!isNullConstant(l) && !isNullConstant(r) && SwiftInoutParams.isArrayType(l.t) && SwiftInoutParams.isArrayType(r.t)
                    && (!SwiftDecl.fieldTypeSupportsEquatable(l.t, []) || !SwiftDecl.fieldTypeSupportsEquatable(r.t, []))) {
                    final identity = op == OpEq ? "===" : "!==";
                    return identityOperand(l, op, false) + " " + identity + " " + identityOperand(r, op, true);
                }
                final enumIdxCmp = enumIndexEqualityExpr(l, r, op);
                if (enumIdxCmp != null)
                    return enumIdxCmp;
                final nullSide = isNullConstant(l) || isNullConstant(r);
                // A subject whose emitted binding is non-optional never
                // compares equal to the null literal: Swift rejects the
                // comparison outright, so the test lowers as its constant.
                // A Null wrapper or a null-literal-initialized binding keeps
                // the optional form and the comparison stays live: Haxe's
                // typer narrows the flow type at the comparison, but the
                // runtime value stays nil. (NonOptionalNilComparison)
                if (nullSide) {
                    final subject = isNullConstant(l) ? r : l;
                    final declared = switch (stripWrap(subject).expr) {
                        case TLocal(v): v.t;
                        case TField(_, FInstance(_, _, cf)) | TField(_, FAnon(cf)): cf.get().type;
                        case _: subject.t;
                    };
                    final optionalBinding = switch (stripWrap(subject).expr) {
                        case TLocal(v): optionalBindingLocals.exists(v.id);
                        case _: false;
                    };
                    if (!isNullLeafType(declared) && !optionalBinding) {
                        // Observable signal at the fold site; the fold itself is
                        // required (Swift rejects the comparison), and the warning
                        // brings a silently weakened test into view where it
                        // happens. (NonOptionalNilComparison)
                        Context.warning("NonOptionalNilComparison folded `" + (op == OpNotEq ? "!= null" : "== null") + "` to "
                            + (op == OpNotEq ? "true" : "false") + "; subject is non-optional: " + (switch (stripWrap(subject).expr) {
                                case TLocal(v): "local " + v.name;
                                case TField(_, FInstance(_, _, cf)) | TField(_, FAnon(cf)): "field " + cf.get().name;
                                case _: Std.string(stripWrap(subject).expr).substr(0, 80);
                            }), e.pos);
                        return op == OpNotEq ? "true" : "false";
                    }
                }
                final lOperand = nullSide ? expr(l) : operand(l, op, false, true);
                final rOperand = nullSide ? expr(r) : operand(r, op, true, true);
                final lFinal = isIntType(emittedType(l)) && isFloatTyped(r) ? intToFloatText(lOperand) : lOperand;
                final rFinal = isIntType(emittedType(r)) && isFloatTyped(l) ? intToFloatText(rOperand) : rOperand;
                return lFinal + " " + symbolOf(op, l, r) + " " + rFinal;
            case OpGt | OpGte | OpLt | OpLte if (types.resident && (isStringLeafType(l.t) || isStringLeafType(r.t))):
                imports.runtime("compareUnitOrder");
                final cmp = switch (op) {
                    case OpGt: "> 0";
                    case OpGte: ">= 0";
                    case OpLt: "< 0";
                    case OpLte: "<= 0";
                    case _: "< 0";
                };
                return "compareUnitOrder(" + operand(l, op, false) + ", " + operand(r, op, true) + ") " + cmp;
            case _:
                // Haxe mixes Int into Float arithmetic and comparison
                // with promotion; Swift has no implicit conversion, so
                // the Int side widens when the other side is Float.
                if ((isFloatTyped(l) || isFloatTyped(r)) && (isFloatTyped(l) != isFloatTyped(r))) {
                    return floatAware(operand(l, op, false), l) + " " + symbolOf(op, l, r) + " " + floatAware(operand(r, op, true), r);
                }
                return operand(l, op, false) + " " + symbolOf(op, l, r) + " " + operand(r, op, true);
        }
    }

    /**
        An operand of a Swift identity comparison. A Haxe interface lowers
        to a protocol, so its existential (`any P`) is not class-constrained
        and `===`/`!==` reject it; the reference is recovered through an
        `AnyObject` coercion. Concrete class operands pass unchanged.
    **/
    function identityOperand(e:TypedExpr, parent:Binop, isRight:Bool):String {
        final text = operand(e, parent, isRight, true);
        return isInterfaceType(e.t) ? "(" + text + " as AnyObject)" : text;
    }

    function isInterfaceType(t:Null<Type>):Bool {
        if (t == null) {
            return false;
        }
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().isInterface;
            case _: false;
        };
    }

    /**
        A checked Haxe cast renders as a Swift force-cast only when the
        target is not already an accepted form of the source; upcasts and
        coercions stay transparent.
    **/
    function castText(inner:TypedExpr, target:Type):String {
        if (SwiftArrayBoundary.isBoundary(inner.t, target))
            return arrayBoundaryText(inner, target);
        final rendered = expr(inner);
        // A cast out of a marked value wrapper to its representation reads the
        // stored field. Swift stores the representation in the wrapper struct,
        // so the unify check below would otherwise treat the cast as identity
        // and pass the wrapper into a representation-typed slot; Haxe lowers
        // an inline accessor that returns `this` as the representation to
        // exactly this cast. Inside the wrapper's own body the synthetic this
        // local is already bound to the field name, so it is not named twice.
        // (ValueTypeCastUnbox)
        final castWrapper = switch (Context.follow(inner.t)) {
            case TAbstract(ref, params) if (params.length == 0):
                final abs = ref.get();
                ValueTypeSupport.isMarkedAbstract(abs) ? abs : null;
            case _: null;
        };
        if (castWrapper != null && ValueTypeSupport.isRepresentationOf(target, castWrapper)) {
            final representationName = ValueTypeSupport.representationFieldName(castWrapper);
            final alreadyField = switch (stripWrap(inner).expr) {
                case TLocal(v) if (subst.exists(v.id)):
                    final bound = subst.get(v.id);
                    bound == representationName || StringTools.endsWith(bound, "." + representationName);
                case _: false;
            };
            if (!alreadyField)
                return rendered + "." + representationName;
        }
        // Haxe unifies Int with Float, so an Int operand in a Float cast is
        // transparent; Swift needs the explicit conversion.
        if (isFloatLeafType(target) && isIntType(emittedType(inner)) && !isFloatTyped(inner))
            return intToFloatText(rendered);
        // features/18: a Haxe Array<->ReadOnlyArray implicit cast crosses the
        // mutable/immutable container boundary, and the two lower to different
        // Swift types (BoringArray vs the ReadOnlyArray view); the unify check
        // below would accept the cast silently, so the container conversion
        // renders first.
        if (Context.unify(inner.t, target)) {
            return rendered;
        }
        return switch (Context.follow(target)) {
            case TInst(_, _):
                switch (Context.follow(inner.t)) {
                    case TInst(_, _) | TDynamic(_) | TMono(_): "(" + rendered + " as! " + types.of(target) + ")";
                    case _: rendered;
                }
            case _: rendered;
        };
    }

    /**
        The container conversion of an Array<->ReadOnlyArray boundary cast,
        or null when the cast does not cross the mutable/immutable line
        (features/18). Mutable Array lowers to BoringArray while
        ReadOnlyArray lowers to a reference view over BoringArray, so implicit
        casts on the Haxe side render as the Swift view initializer.
    **/
    function arrayBoundaryText(inner:TypedExpr, target:Type, actualOptional:Null<Bool> = null, destinationOptionalOverride:Null<Bool> = null,
            role:DestinationRole = Discard):String
        return lowerArrayBoundary(inner, target, actualOptional, destinationOptionalOverride, role).text;

    /**
        A value-producing route's arm value, lowered against the route's ACTUAL
        destination requirement -- the binding, the assignment place, the
        parameter, or the return type being satisfied. The arm value
        converts against that requirement; an unconverted emission or a
        borrow from the unrelated return type cannot occur. `fallbackText` is
        returned unchanged when the destination does not sit on the array
        boundary. (DestinationRequirementCarried)
    **/
    function destinationValueText(value:Null<TypedExpr>, destination:Null<Type>, fallbackText:String):String {
        if (value == null || destination == null)
            return fallbackText;
        if (SwiftArrayBoundary.isBoundary(value.t, destination))
            return arrayBoundaryText(value, destination);
        return fallbackText;
    }

    /**
        Render one boundary and retain its actual result facts. For direct
        expressions the storage producer is SwiftType's Haxe Array or
        ReadOnlyArray mapping: locals, fields, parameters, calls, branches,
        and collection constructors preserve that declared container type.
        Empty and null literals have their own producer identity. A completed
        boundary returns the plan's result representation so a consumer need
        not guess from its rendered text.
    **/
    function lowerArrayBoundary(inner:TypedExpr, target:Type, actualOptional:Null<Bool> = null,
            destinationOptionalOverride:Null<Bool> = null, role:DestinationRole = Discard):SwiftArrayPreparedOperand {
        if (!SwiftArrayBoundary.isBoundary(inner.t, target))
            return fail(inner, "array boundary renderer called for a non-boundary");
        final defaultSite = coalescingSiteFor(inner);
        if (defaultSite == null) {
            switch (inner.expr) {
                case TIf(condition, whenTrue, whenFalse):
                    return lowerArrayConditionalBoundary(inner, condition, whenTrue, whenFalse, target, destinationOptionalOverride, role);
                case _:
            }
        }
        final operand:SwiftArrayPreparedOperand = if (defaultSite != null) {
            final lowered = lowerCoalescingExpression(defaultSite);
            {
                text: lowered.text,
                sourceType: lowered.sourceType,
                storage: lowered.storage,
                optionality: lowered.optionality,
                presenceFact: lowered.presenceFact
            };
        } else {
            final guardedOptional = guardedOptionalBoundaryOperand(inner, target);
            if (guardedOptional != null) {
                guardedOptional;
            } else {
                prepareArrayOperand(inner, actualOptional);
            }
        };
        final plan = SwiftArrayBoundary.prepare(operand, target, destinationOptionalOverride);
        if (plan == null)
            return fail(inner, "array boundary has no prepared storage decision");
        if (plan.elementType == null)
            return fail(inner, "array boundary is missing its element type");
        final elementText = types.of(plan.elementType);
        final dest:Destination = {
            type: target,
            admitsAbsence: plan.destinationOptional,
            role: role,
            errorSlot: null
        };
        final coerced = SwiftCoerce.coerceArrayBoundary(operand.text, inner.pos, dest, operand.optionality, plan, elementText);
        return {
            text: arrayRuntimeText(coerced.text),
            sourceType: target,
            storage: plan.resultStorage,
            optionality: coerced.optionality,
            presenceFact: plan.presenceFact
        };
    }

    /** Lower both lazy arms to one destination representation before rendering the conditional. */
    function lowerArrayConditionalBoundary(inner:TypedExpr, condition:TypedExpr, whenTrue:TypedExpr, whenFalse:TypedExpr, target:Type,
            destinationOptionalOverride:Null<Bool>, role:DestinationRole):SwiftArrayPreparedOperand {
        final nilMerge = optionalIfSite(condition, whenTrue, whenFalse);
        if (nilMerge != null) {
            final liftTry = suppressResultPropTryDepth == 0 && (containsResultProp(nilMerge.target) || containsResultProp(nilMerge.fallback));
            if (liftTry)
                suppressResultPropTryDepth++;
            final targetValue = lowerArrayBoundary(nilMerge.target, target, null, true, role);
            final fallbackValue = lowerArrayBoundary(nilMerge.fallback, target, null, destinationOptionalOverride, role);
            if (liftTry)
                suppressResultPropTryDepth--;
            final body = targetValue.optionality == SwiftArrayOptionality.RequiredOperand ? targetValue.text : targetValue.text + " ?? " + fallbackValue.text;
            final text = liftTry ? "try (" + body + ")" : body;
            final optionality = targetValue.optionality == SwiftArrayOptionality.OptionalOperand
                && fallbackValue.optionality == SwiftArrayOptionality.OptionalOperand ? SwiftArrayOptionality.OptionalOperand : SwiftArrayOptionality.RequiredOperand;
            final storage = targetValue.storage == SwiftArrayStorage.NullArrayValue ? fallbackValue.storage : targetValue.storage;
            return {
                text: text,
                sourceType: inner.t,
                storage: storage,
                optionality: optionality,
                presenceFact: optionality == SwiftArrayOptionality.OptionalOperand ? SwiftArrayPresenceFact.NoPresenceProof : SwiftArrayPresenceFact.BranchValuesRequired
            };
        }

        final trueValue = lowerArrayBoundary(whenTrue, target, null, destinationOptionalOverride, role);
        final falseValue = lowerArrayBoundary(whenFalse, target, null, destinationOptionalOverride, role);
        final optionality = trueValue.optionality == SwiftArrayOptionality.OptionalOperand
            || falseValue.optionality == SwiftArrayOptionality.OptionalOperand ? SwiftArrayOptionality.OptionalOperand : SwiftArrayOptionality.RequiredOperand;
        if (optionality == SwiftArrayOptionality.OptionalOperand && destinationOptionalOverride == false)
            return fail(inner, "optional conditional array result cannot satisfy a required boundary");
        final storage = trueValue.storage == SwiftArrayStorage.NullArrayValue ? falseValue.storage : trueValue.storage;
        return {
            text: conditionText(condition) + " ? " + trueValue.text + " : " + falseValue.text,
            sourceType: inner.t,
            storage: storage,
            optionality: optionality,
            presenceFact: optionality == SwiftArrayOptionality.OptionalOperand ? SwiftArrayPresenceFact.NoPresenceProof : SwiftArrayPresenceFact.BranchValuesRequired
        };
    }

    /**
        Prepare the source of a structural null merge before its contextual
        result type can hide the source storage. The shared nil-merge decision
        guarantees one stable target arm and a nil fallback, so lowering the
        target preserves branch behavior and evaluates it once.
    **/
    function guardedOptionalBoundaryOperand(inner:TypedExpr, target:Type):Null<SwiftArrayPreparedOperand> {
        final nilMerge = switch (inner.expr) {
            case TIf(condition, whenTrue, whenFalse): optionalIfSite(condition, whenTrue, whenFalse);
            case _: null;
        };
        if (nilMerge == null || !isNullExpr(nilMerge.fallback))
            return null;
        final source = nilMerge.target;
        if (!SwiftArrayBoundary.isOptionalArrayType(source.t)
            || SwiftArrayBoundary.sourceStorage(source.t) != SwiftArrayStorage.MutableArrayWrapper
            || !SwiftArrayBoundary.isBoundary(source.t, target))
            return null;
        return prepareArrayOperand(source);
    }

    /** Prepare one operand's rendered text and actual representation facts together. */
    function prepareArrayOperand(e:TypedExpr, actualOptional:Null<Bool> = null):SwiftArrayPreparedOperand {
        final isOptional = actualOptional == null ? arrayBoundaryOperandOptional(e) : actualOptional;
        final recorded = switch (stripWrap(e).expr) {
            case TLocal(v): localArrayBindingStorages.get(v.id);
            case _: null;
        };
        return {
            text: arrayOperandText(e),
            sourceType: e.t,
            storage: recorded == null ? SwiftArrayBoundary.sourceStorage(e.t, isEmptyArrayDecl(e), isNullLiteral(e)) : recorded,
            optionality: isOptional ? SwiftArrayOptionality.OptionalOperand : SwiftArrayOptionality.RequiredOperand,
            presenceFact: arrayOperandPresenceFact(e)
        };
    }

    /**
        Optionality of an array-boundary operand. Replicates the former
        arrayOperandOptionality order verbatim but delegates the fallback to
        swiftPresence; only the array-boundary parameter plan stays here (it
        must not leak into the general value sites - arch-review P5.1). Order
        matters: a narrowed or both-arms-non-null operand is required before a
        plan decides, and only after the plan does the nullable-leaf fallback
        apply.
    **/
    function arrayBoundaryOperandOptional(e:TypedExpr):Bool {
        if (isNarrowed(e) || ternaryNonNullBothArms(e))
            return false;
        switch (stripWrap(e).expr) {
            case TLocal(v) if (parameterPlansByLocal.exists(v.id)):
                return parameterPlansByLocal.get(v.id).bodyOptionality == SwiftArrayOptionality.OptionalOperand;
            case _:
        }
        if (isNullLeafType(e.t) && isNonOptionalDeclared(e))
            return false;
        // A nullable leaf type is optional storage at a boundary even when
        // the value use is a plain-bound (coalescing) local - the operand
        // slot itself stays OptionalOperand.
        return swiftPresence(e) != Present || isNullLeafType(e.t);
    }

    function arrayOperandPresenceFact(e:TypedExpr):SwiftArrayPresenceFact {
        if (isIfLetShadowed(e))
            return SwiftArrayPresenceFact.SourceTypeRequired;
        if (isNarrowed(e))
            return SwiftArrayPresenceFact.GuardProvenPresent;
        if (ternaryNonNullBothArms(e))
            return SwiftArrayPresenceFact.BranchValuesRequired;
        switch (stripWrap(e).expr) {
            case TLocal(v) if (parameterPlansByLocal.exists(v.id)):
                return parameterPlansByLocal.get(v.id).bodyPresenceFact;
            case _:
        }
        if (!SwiftArrayBoundary.isOptionalArrayType(e.t))
            return SwiftArrayPresenceFact.SourceTypeRequired;
        if (isNonOptionalDeclared(e))
            return SwiftArrayPresenceFact.DefaultMaterializedPresent;
        return SwiftArrayPresenceFact.NoPresenceProof;
    }

    /** Whether the type is the mutable Haxe Array, which lowers to BoringArray. */
    function isMutableArrayType(t:Null<Type>):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().pack.length == 0 && c.get().name == "Array";
            case _: false;
        };
    }

    /** The module real's Swift name; Int sides of Float operations widen to it. */
    function isNullConstant(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TConst(TNull): true;
            case _: false;
        };
    }

    function realType():String {
        return FloatPrecision.isF32() ? "Float" : "Double";
    }

    /**
        The `??` fallback arm with an Int side widened when the merge type is
        the module real: Haxe unifies the Int fallback with the Float lookup,
        while Swift's `??` needs both sides of the same type.
    **/
    function coalescingFallbackText(fallback:TypedExpr, merged:Type):String {
        final text = expr(fallback);
        return isFloatLeafType(merged) && isIntType(emittedType(fallback)) ? intToFloatText(text) : text;
    }

    /**
        A return value into a read-only slot renders array literals as the
        native container: the slot type drives the literal's element
        inference, which a merged ternary or an empty literal's monomorph
        hides from the Haxe type check. (ReadOnlyAssignBoundary)
    **/
    function arrayOperandText(e:TypedExpr):String
        // Bare name only: the presence axis owns every force-unwrap, so a
        // guard-proven 'x!' never leaks past the ablated presence axis.
        return expr(e);

    /** Only the arithmetic compound ops accept a widened operand. */
    function isArithmeticOp(op:Binop):Bool {
        return switch (op) {
            case OpAdd | OpSub | OpMult | OpDiv | OpMod: true;
            case _: false;
        };
    }

    /** The operand text with an Int side of a Float operation widened. */
    function floatAware(text:String, side:TypedExpr):String {
        if (!isIntTyped(side)) {
            return text;
        }
        return switch (stripWrap(side).expr) {
            // A bare literal converts in context once wrapped.
            case TConst(TInt(n)): realType() + "(" + n + ")";
            case _: realType() + "(" + text + ")";
        };
    }

    function isFloatTyped(e:TypedExpr):Bool {
        return switch (Context.follow(e.t)) {
            case TAbstract(a, _): a.get().name == "Float";
            case TLazy(f): switch (f()) {
                    case TAbstract(a, _): a.get().name == "Float";
                    case _: false;
                };
            case _: false;
        };
    }

    /**
        Parenthesization under Swift's own precedence table: a child
        below the parent's tier wraps, and an equal-tier right child
        wraps unless the same associative operator chains. Bitwise `|`
        and `^` share the additive tier and `&` the multiplicative tier,
        so mixed operators on one tier always wrap on the right.
    **/
    function assignmentValue(target:TypedExpr, value:TypedExpr):String {
        if (SwiftArrayBoundary.isBoundary(value.t, target.t))
            return arrayBoundaryText(value, target.t, null, null, Assignment(""));
        var rendered = expr(value);
        if (isIntType(emittedType(value)) && isFloatTyped(target))
            rendered = intToFloatText(rendered);
        // features/18: an assignment whose slot and value sit on opposite
        // sides of the mutable/immutable container line (a constructor body
        // storing a mutable Array parameter into a ReadOnlyArray field, say)
        // crosses the boundary with no explicit cast in the Haxe source, so the container
        // conversion renders here the same way it does for casts and
        // declarations. The merged type of a sanctioned coalescing ternary
        // unifies to the read-only slot type, so the boundary reads the
        // underlying parameter's declared type through the site.
        // (ReadOnlyAssignBoundary)
        final presence:Presence = swiftPresence(value) != Present ? MaybeAbsent : Present;
        return SwiftCoerce.coerce({ text: rendered, storage: null, presence: presence, errorDomain: null, unit: null, origin: null, pos: value.pos },
            { type: target.t, admitsAbsence: isNullLeafType(target.t), role: Assignment(""), errorSlot: null });
    }

    function optionalExpr(a:TypedExpr):String {
        return switch (stripWrap(a).expr) {
            case TConst(TNull): "nil";
            case _: {
                    final text = expr(a);
                    if (swiftPresence(a) == Present || StringTools.endsWith(text, "!"))
                        text;
                    else
                        switch (stripWrap(a).expr) {
                            case TLocal(_): text + "!";
                            case _: "(" + text + ")!";
                        }
                };
        };
    }

    function isInferredOptionalLocal(a:TypedExpr):Bool {
        return switch (stripWrap(a).expr) {
            case TLocal(v): optionalInferred.exists(v.id);
            case _: false;
        };
    }

    function returnValue(ret:TypedExpr):String {
        // Haxe Float is represented by Swift's Double, regardless of expression shape.
        if (currentFuncReturnsFloat && !isFloatTyped(ret))
            return realType() + "(" + expr(ret) + ")";
        return switch (stripWrap(ret).expr) {
            case TConst(TNull): expr(ret);
            case TCall(_, _) if (isNullLeafType(ret.t)): currentFuncReturnsOptional ? expr(ret) : expr(ret) + "!";
            case TLocal(v) if (currentFuncReturnsOptional): expr(ret);
            // An optional local unwraps here, ahead of the Float conversion:
            // an optional numeric local must force-unwrap (x!), never wrap in
            // Double(x) while its storage is still Double?.
            case TLocal(v) if (swiftPresence(ret) != Present): expr(ret) + "!";
            case TLocal(_):
                switch (Context.follow(ret.t)) {
                    case TAbstract(a, _) if (a.get().name == "Float"): realType() + "(" + expr(ret) + ")";
                    case _: currentFuncReturnsOptional ? expr(ret) : (swiftPresence(ret) != Present ? expr(ret) + "!" : expr(ret));
                }
            case _:
                currentFuncReturnsOptional ? expr(ret) : (swiftPresence(ret) != Present ? expr(ret) + "!" : expr(ret));
        };
    }

    function isStringCharCodeAt(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TCall(fn, _) if (isStringCharCodeAtFunction(fn)): true;
            case _: false;
        };
    }

    function isNonOptionalStringCharCodeAt(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TCall(fn, _) if (isStringCharCodeAtFunction(fn)): true;
            case _: false;
        };
    }

    function isStringCharCodeAtFunction(fn:TypedExpr):Bool {
        return switch (fn.expr) {
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "charCodeAt" && isStringSubject(subj)): true;
            case _: false;
        };
    }

    function optionalOperand(e:TypedExpr, parent:Binop, isRight:Bool):String {
        final rendered = switch (stripWrap(e).expr) {
            case TConst(TNull): expr(e);
            case _: swiftPresence(e) != Present ? "(" + expr(e) + ")!" : expr(e);
        };
        return switch (stripWrap(e).expr) {
            case TBinop(op, _, _):
                final cp = precedenceOf(op);
                final pp = precedenceOf(parent);
                var parens = cp < pp;
                if (cp == pp) {
                    parens = isShift(op) && isShift(parent) || isRight && !(op == parent && associative(op));
                }
                parens ? "(" + rendered + ")" : rendered;
            case TIf(_, _, _):
                // A null-guard ternary lowers to ??; that operator binds
                // looser than every arithmetic tier in Swift, so an elvis
                // operand takes parentheses. A plain ternary already emits
                // its own (SwiftExpr.ternary path).
                rendered.indexOf(" ?? ") != -1 ? "(" + rendered + ")" : rendered;
            case _: rendered;
        };
    }

    function operand(e:TypedExpr, parent:Binop, isRight:Bool, suppressUnwrap:Bool = false):String {
        final rendered = switch (stripWrap(e).expr) {
            case TConst(TNull): expr(e);
            case _: !suppressUnwrap && !isIfLetShadowed(e) && (isLocalOptional(e)
                    || isNarrowed(e)
                    || isStringCharCodeAt(e)) ? "(" + expr(e) + ")!" : expr(e);
        };
        switch (stripWrap(e).expr) {
            case TBinop(op, _, _):
                final cp = precedenceOf(op);
                final pp = precedenceOf(parent);
                var parens = cp < pp;
                if (cp == pp) {
                    parens = isShift(op) && isShift(parent) || isRight && !(op == parent && associative(op));
                }
                return parens ? "(" + rendered + ")" : rendered;
            case TIf(_, _, _):
                // See optionalOperand: only the elvis form (??) needs the
                // extra parentheses; a plain ternary already emits its own.
                return rendered.indexOf(" ?? ") != -1 ? "(" + rendered + ")" : rendered;
            case _:
                return rendered;
        }
    }

    function isLocalOptional(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): isNullLeafType(e.t) && !coalescingLocals.exists(v.id) && !nonOptionalDeclared.exists(v.id);
            case _: false;
        };
    }

    /** Whether a value's Swift declaration is plain despite a Null Haxe type. */
    function isNonOptionalDeclared(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): nonOptionalDeclared.exists(v.id) || coalescingLocals.exists(v.id);
            case _: false;
        };
    }

    function unop(e:TypedExpr, op:Unop, post:Bool, subj:TypedExpr):String {
        final inner = switch (op) {
            case OpNeg | OpNegBits: narrowedText(subj);
            case _: expr(subj);
        };
        final wrapped = switch (stripWrap(subj).expr) {
            case TBinop(_, _, _): "(" + inner + ")";
            case _: inner;
        }
        switch (op) {
            case OpNot:
                return "!" + wrapped;
            case OpNegBits:
                return "~" + wrapped;
            case OpNeg:
                return "-" + wrapped;
            case OpIncrement:
                return post ? "{ let t = " + inner + "; " + inner + " += 1; return t }()" : "{ " + inner + " += 1; return " + inner + " }()";
            case OpDecrement:
                return post ? "{ let t = " + inner + "; " + inner + " -= 1; return t }()" : "{ " + inner + " -= 1; return " + inner + " }()";
            case _:
                {
                    final infos = Context.getPosInfos(e.pos);
                    return fail(e, "unary operator has no lowering in the subset: " + Std.string(op) + " at " + infos.file + ":" + infos.min);
                }
        }
    }

    function int64Expression(e:TypedExpr):Null<String> {
        return switch (e.expr) {
            case TCall(fn, args): int64Call(fn, args);
            case _: null;
        };
    }

    function int64Operand(e:TypedExpr, parent:Binop, isRight:Bool):String {
        final rendered = expr(e);
        final child = switch (stripWrap(e).expr) {
            case TBinop(op, _, _): op;
            case TCall(fn, _): int64CallOperator(fn);
            case _: null;
        };
        if (child == null)
            return rendered;
        final cp = precedenceOf(child);
        final pp = precedenceOf(parent);
        var parens = cp < pp;
        if (cp == pp) {
            parens = isShift(child) && isShift(parent) || isRight && !(child == parent && associative(child));
        }
        return parens ? "(" + rendered + ")" : rendered;
    }

    function int64CallOperator(fn:TypedExpr):Null<Binop> {
        return switch (stripWrap(fn).expr) {
            case TField(_, FStatic(classRef, fieldRef)) if (classRef.get().module == "haxe.Int64" && classRef.get().name == "Int64_Impl_"):
                switch (fieldRef.get().name) {
                    case "add": OpAdd;
                    case "sub": OpSub;
                    case "mul" | "mulInt": OpMult;
                    case "and": OpAnd;
                    case "or": OpOr;
                    case "xor": OpXor;
                    case "shl": OpShl;
                    case "shr" | "ushr": OpShr;
                    case _: null;
                }
            default: null;
        };
    }

    /** A prefix operator binds tighter than every binary tier in Swift,
        so an operand rendered as a binary expression wraps unconditionally. */
    function int64Prefixed(e:TypedExpr):String {
        final rendered = expr(e);
        final binaryForm = switch (stripWrap(e).expr) {
            case TBinop(_, _, _): true;
            case TCall(fn, _): int64CallOperator(fn) != null;
            case _: false;
        }
        return binaryForm ? "(" + rendered + ")" : rendered;
    }

    function int64Call(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        return switch (PolicyQueries.int64OpOf(fn, args)) {
            case Make(high, low): "Int64(bitPattern: (UInt64(UInt32(bitPattern: "
                + expr(high)
                + ")) << 32) | UInt64(UInt32(bitPattern: "
                + expr(low)
                + ")))";
            case OfInt(value): "Int64(" + expr(value) + ")";
            case GetHigh(value): if (isFpHelperInt64Halves(value)) expr(value) + ".high" else "Int32(truncatingIfNeeded: " + expr(value) + " >> 32)";
            case GetLow(value): if (isFpHelperInt64Halves(value)) expr(value) + ".low" else "Int32(truncatingIfNeeded: " + expr(value) + ")";
            case Add(l, r): int64Operand(l, OpAdd, false) + " &+ " + int64Operand(r, OpAdd, true);
            case Sub(l, r): int64Operand(l, OpSub, false) + " &- " + int64Operand(r, OpSub, true);
            case Mul(l, r): int64Operand(l, OpMult, false) + " &* " + int64Operand(r, OpMult, true);
            case MulInt(l, r): int64Operand(l, OpMult, false) + " &* Int64(" + expr(r) + ")";
            case And(l, r): int64Operand(l, OpAnd, false) + " & " + int64Operand(r, OpAnd, true);
            case Or(l, r): int64Operand(l, OpOr, false) + " | " + int64Operand(r, OpOr, true);
            case Xor(l, r): int64Operand(l, OpXor, false) + " ^ " + int64Operand(r, OpXor, true);
            case Complement(value): "~" + int64Prefixed(value);
            case Shl(l, r): int64Operand(l, OpShl, false) + " &<< Int64(" + int64Operand(r, OpAnd, false) + " & 63)";
            case Shr(l, r): int64Operand(l, OpShr, false) + " &>> Int64(" + int64Operand(r, OpAnd, false) + " & 63)";
            case Ushr(l, r): "Int64(bitPattern: UInt64(bitPattern: "
                + expr(l)
                + ") >> UInt64("
                + int64Operand(r, OpAnd, false)
                + " & 63))";
            case Eq(l, r): expr(l) + " == " + expr(r);
            case Neq(l, r): expr(l) + " != " + expr(r);
            case Lt(l, r): expr(l) + " < " + expr(r);
            case Gt(l, r): expr(l) + " > " + expr(r);
            case Lte(l, r): expr(l) + " <= " + expr(r);
            case Gte(l, r): expr(l) + " >= " + expr(r);
            case null: null;
        };
    }

    function isFpHelperInt64Halves(e:TypedExpr):Bool {
        return PolicyQueries.isFpHelperInt64Halves(e, fpInt64Halves);
    }

    function isFpHelperInt64Call(fn:TypedExpr):Bool {
        return PolicyQueries.isFpHelperInt64Call(fn);
    }

    function field(subj:TypedExpr, fa:FieldAccess):String {
        switch (fa) {
            case FStatic(c, cf):
                return staticRef(c.get(), cf.get().name);
            case FEnum(en, ef):
                // A construct without payload in value position; the
                // qualified name carries the type context.
                final enumDef = en.get();
                imports.type(enumDef.module, enumDef.name);
                return enumDef.name + "." + SwiftDecl.lowerFirst(ef.name);
            case FInstance(owner, _, cf):
                final name = cf.get().name;
                if (name == "previous" || name == "get_previous") {
                    final previous = foldedExceptionPrevious(stripCast(subj));
                    if (previous != null)
                        return previous;
                }
                final getterProperty = getterOnlyPropertyName(owner.get(), name);
                if (getterProperty != null)
                    return receiverText(subj) + "." + SwiftNameEscape.escape(getterProperty);
                return instanceField(subj, name);
            case FAnon(cf):
                return instanceField(subj, cf.get().name);
            case FDynamic(name):
                if ((name == "length" || name == "get_length") && isStringBuf(subj))
                    return "Int32(" + expr(subj) + ".count)";
                return fail(subj, "dynamic field access has no lowering: " + name);
            case FClosure(_):
                return fail(subj, "function value has no lowering (V08)");
        }
    }

    function instanceField(subj:TypedExpr, name:String):String {
        final target = stripCast(subj);
        final folded = foldedExceptionMessage(target, name);
        if (folded != null)
            return folded;
        if (name == "previous" || name == "get_previous") {
            final previous = foldedExceptionPrevious(target);
            if (previous != null)
                return previous;
        }
        if (name == "length") {
            // Same projection-cast strip as TArray/count: a length read never
            // crosses the mutable line. (ReadOnlyIndexReceiver)
            final receiver = stripCast(subj);
            if (isStringBuf(subj))
                return "Int32(" + receiverText(receiver) + ".count)";
            if (isStringSubject(subj) && !types.resident)
                return "Int32(" + receiverText(receiver) + ".utf16.count)";
            return "Int32(" + receiverText(receiver) + ".count)";
        }
        return receiverText(subj) + "." + SwiftNameEscape.escape(name);
    }

    function getterOnlyPropertyName(owner:ClassType, accessorName:String):Null<String> {
        if (!StringTools.startsWith(accessorName, "get_"))
            return null;
        final propertyName = accessorName.substring("get_".length);
        for (field in owner.fields.get()) {
            if (field.name == propertyName && PolicyQueries.isGetterOnlyProperty(field))
                return field.name;
        }
        return null;
    }

    function staticRef(cls:ClassType, name:String):String {
        final valueType = ValueTypeSupport.markedAbstractOfClass(cls);
        if (valueType != null) {
            return valueType.name + "." + SwiftNameEscape.escape(name);
        }
        final markedField = findStaticField(cls, name);
        if (markedField != null && StaticFunctionMarkers.isMarked(markedField)) {
            if (markedField.isPublic) {
                imports.value(cls.module, name);
            }
            // A C enum member or an initializer-shaped seam may need a Swift
            // spelling the C name cannot express; the declaration carries it.
            final external = SwiftInterop.externalName(markedField);
            return external != null ? external : SwiftNameEscape.escape(name);
        }
        final path = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
        final module = cls.module != "" ? cls.module : path;
        switch (module) {
            case "Math":
                // The stdlib members map onto the Swift standard library:
                // no Foundation import runs for arithmetic. The f32 configuration
                // reads every member from the Float family (feature
                // spec 23).
                if (FloatPrecision.isF32()) {
                    if (name == "NaN")
                        return "Float.nan";
                    if (name == "POSITIVE_INFINITY")
                        return "Float.infinity";
                    if (name == "NEGATIVE_INFINITY")
                        return "-Float.infinity";
                }
                if (name == "NaN")
                    return "Double.nan";
                if (name == "POSITIVE_INFINITY")
                    return "Double.infinity";
                if (name == "NEGATIVE_INFINITY")
                    return "-Double.infinity";
                if (name == "abs" || name == "max" || name == "min")
                    return name;
                return fail(null, "Math." + name + " has no direct Swift lowering; the call site lowers it");
            case "String":
                if (name == "fromCharCode") {
                    return fail(null, "String.fromCharCode lowers at its call site");
                }
                return "String." + name;
            case "Std":
                if (name == "int" || name == "string") {
                    return fail(null, "Std." + name + " lowers at its call site");
                }
                return "Std." + name;
            case "haxe.io.FPHelper":
                // stdlib/05: the bit conversions live in the runtime module.
                // The f32 configuration swaps the two value-edge calls to the
                // binary32 variants; the 8-byte wire layout keeps its f64
                // shape for both target configurations (feature spec 23).
                if (FloatPrecision.isF32()) {
                    if (name == "i64ToDouble") {
                        imports.runtime("i64ToF32");
                        return "i64ToF32";
                    }
                    if (name == "doubleToI64") {
                        imports.runtime("f32ToI64");
                        return "f32ToI64";
                    }
                    if (name == "floatToI32") {
                        imports.runtime("floatToI32F32");
                        return "floatToI32F32";
                    }
                    if (name == "i32ToFloat") {
                        imports.runtime("i32ToFloatF32");
                        return "i32ToFloatF32";
                    }
                }
                imports.runtime(name);
                return name;
            case _ if (SwiftTestBinding.isTestExtern(cls)):
                imports.runtimeTest("Test");
                return "Test." + name;
            case "std.UStringRT":
                imports.runtime("UString");
                return "UString." + name;
            case "std.Graphemes":
                imports.runtime("Graphemes");
                return "Graphemes." + name;
            case "std.SortedMap":
                // The sorted resident owns the factory functions; the
                // extern's `builder` maps onto the map flavor.
                imports.runtime("SortedTable");
                return "SortedTable." + (name == "builder" ? "mapBuilder" : name);
            case "std.SortedSet":
                imports.runtime("SortedTable");
                return "SortedTable." + (name == "builder" ? "setBuilder" : name);
            case "runtime.SortedTable":
                // The business ABI carries native String, so the resident
                // unit-array string comparator does not fit; the overloaded
                // prelude helper covers both shapes.
                if (name == "compareStrings" && !types.resident) {
                    imports.runtime("compareUnitOrder");
                    return "compareUnitOrder";
                }
                imports.runtime("SortedTable");
                return "SortedTable." + SwiftNameEscape.escape(name);
            case _:
                if (cls.module != "" && StringTools.endsWith(cls.name, "_Impl_")) {
                    // A sub-type abstract's non-inline static (for example
                    // `FontId.of`) lowers to the synthetic implementation's
                    // `_Impl_`. The call site names that symbol, so
                    // compileClassImpl must not drop the referenced `_Impl_`
                    // even though ordinary synthetic impls never emit.
                    Compiler.referencedImplModules.set(cls.module, true);
                }
                imports.value(module, cls.name);
                return cls.name + "." + name;
        }
    }

    function findStaticField(cls:ClassType, name:String):Null<ClassField> {
        return PolicyQueries.findStaticField(cls, name);
    }

    function typeExpr(t:ModuleType):String {
        switch (t) {
            case TClassDecl(c):
                final cls = c.get();
                if (SwiftTestBinding.isTestExtern(cls)) {
                    imports.runtimeTest("Test");
                    return "Test";
                }
                if (cls.pack.length == 1 && cls.pack[0] == "haxe" && cls.name == "Exception") {
                    imports.runtime("BoringException");
                    return "BoringException";
                }
                imports.value(cls.module, cls.name);
                return cls.name;
            case TEnumDecl(en):
                final enumDef = en.get();
                imports.value(enumDef.module, enumDef.name);
                return enumDef.name;
            case _:
                Context.error("type expression has no value lowering", Context.currentPos());
                return null;
        }
    }

    /**
        A switch expression used as a call argument lowers its closure against
        the callee parameter (the destination that owns the argument route);
        the switch's own AST type stays out of the decision. Every other
        argument renders exactly as before. A cast-wrapped switch keeps its
        `castText` rendering. (DestinationRequirementCarried)
    **/
    function switchArgText(a:TypedExpr, pt:Null<Type>):String {
        final direct = switch (a.expr) {
            case TParenthesis(inner) | TMeta(_, inner): inner;
            case _: a;
        };
        final isSwitchArg = switch (direct.expr) {
            case TSwitch(_, _, _): true;
            case _: false;
        };
        return pt != null && isSwitchArg ? switchExpression(a, pt) : expr(a);
    }

    /**
        Call arguments unwrap optionals when the parameter demands a plain
        value: Haxe flows Null<T> into T implicitly (a null reaching the
        callee traps there), while Swift needs the explicit unwrap.
        Optional parameters and untyped parameters keep the argument as
        rendered.
    **/
    function argTexts(fn:TypedExpr, args:Array<TypedExpr>):Array<String> {
        final paramTypes:Array<Null<Type>> = switch (fn.expr) {
            case TField(_, FInstance(_, _, cf)) | TField(_, FStatic(_, cf)):
                switch (cf.get().type) {
                    case TFun(fargs, _): [for (a in fargs) a.t];
                    case _: [for (_ in args) null];
                }
            case TLocal(_):
                switch (Context.follow(fn.t)) {
                    case TFun(fargs, _): [for (a in fargs) a.t];
                    case _: [for (_ in args) null];
                }
            case _:
                [for (_ in args) null];
        };
        final rendered = [
            for (i in 0...args.length) {
                final a = args[i];
                final pt = i < paramTypes.length ? paramTypes[i] : null;
                final demandsValue = pt != null && !isNullLeafType(pt);
                var t = if (pt != null && StaticFieldHelper.isReadOnlyArrayType(pt) && !SwiftInoutParams.isMutatingCallArg(fn, i)) {
                    arrayBoundaryText(a, pt, null, null, Argument(""));
                } else if (SwiftInoutParams.isMutatingCallArg(fn, i)) {
                    switch (stripWrap(a).expr) {
                        case TLocal(_) | TField(_):
                            "&" + expr(a);
                        case _:
                            // Swift requires an inout argument to be a
                            // mutable lvalue; Haxe accepts any expression
                            // there because the callee mutates its own
                            // copy. The argument materializes into a fresh
                            // var declared immediately before the call, and the
                            // call passes its address. The fresh name goes
                            // through reserveName so it can never shadow a
                            // user identifier; the declaration is collected
                            // and wrapped by the call wrapper.
                            inoutTempCounter += 1;
                            final tempName = "inoutTmp" + inoutTempCounter;
                            reserveName(tempName);
                            // A bare array literal of integer literals
                            // infers the 64-bit Int element (features/14:
                            // Haxe Int is Int32), and an empty literal carries
                            // no element type at all; the temporary names the
                            // argument's container type so the inout slot
                            // accepts it. (InoutTempContainerType)
                            final literalHazard = isEmptyArrayDecl(a) || isIntLiteralArrayDecl(a) || isFloatLiteralArrayDecl(a);
                            final tempAnnotation = literalHazard ? ": " + types.of(a.t) : "";
                            inoutTemps.push("var " + tempName + tempAnnotation + " = " + switchArgText(a, pt));
                            "&" + tempName;
                    }
                } else {
                    // The argument route carries the callee parameter as the
                    // switch destination. inout arguments are handled above and
                    // must keep their & prefix, so they never reach this coercion.
                    final argText = switchArgText(a, pt);
                    final presence:Presence = (swiftPresence(a) != Present || (isNullLeafType(a.t) && !isNonOptionalDeclared(a) && !isIfLetShadowed(a)))
                        ? MaybeAbsent : swiftPresence(a);
                    SwiftCoerce.coerce({ text: argText, storage: null, presence: presence, errorDomain: null, unit: null, origin: null, pos: a.pos },
                        { type: pt, admitsAbsence: !demandsValue, role: Argument(""), errorSlot: null });
                };
                if (pt != null && isIntType(emittedType(a)) && isFloatLeafType(pt)) t = intToFloatText(t);
                if (pt != null && SwiftInterop.isOutParam(pt)) {
                    // A C out parameter needs an addressable local: the
                    // wrapper's field is the storage the callee writes.
                    if (isNullLiteral(a)) {
                        t = "nil";
                    } else {
                        if (!SwiftInterop.isStableLValue(stripWrap(a))) {
                            Context.error("an out parameter needs a plain local or field", a.pos);
                        }
                        t = "&" + expr(a) + ".value";
                    }
                } else if (pt != null && SwiftInterop.isMutableBuffer(pt)) {
                    t = expr(a);
                } else if (pt != null && SwiftInterop.isConstBuffer(pt)) {
                    t = expr(a);
                } else {
                final bridge = SwiftInterop.bridgeOf(pt);
                if (bridge != null
                    && types.of(DefaultArgExpander.withoutNull(pt)) == bridge.native
                    && types.of(DefaultArgExpander.withoutNull(a.t)) != bridge.native
                    && Context.unify(DefaultArgExpander.withoutNull(a.t), bridge.source)) {
                    // The value template converts the argument; a bridged
                    // argument that may be absent would need a nil-conditional
                    // conversion, which the bridge declaration cannot express,
                    // so the source has to bind it first.
                    if (swiftPresence(a) != Present) {
                        Context.error("a bridged C argument must be provably present; bind it to a local first", a.pos);
                    }
                    final valueText = SwiftInterop.applyValue(bridge, t);
                    final scopeText = bridge.scope;
                    if (scopeText == null) {
                        t = valueText;
                    } else {
                        scopedBridgeCounter += 1;
                        final bound = "swiftBridge" + scopedBridgeCounter;
                        reserveName(bound);
                        scopedBridges.push({value: valueText, scope: scopeText, bound: bound});
                        t = SwiftInterop.applyArgument(bridge, bound);
                    }
                }
                }
                t;
            }
        ];
        switch (fn.expr) {
            case TLocal(v) if (currentClass != null && currentField != null):
                for (i in args.length...paramTypes.length) {
                    if (DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, v.name, switch (Context.follow(fn.t)) {
                        case TFun(values, _): values[i].name;
                        case _: "";
                    }) != null) {
                        rendered.push("nil");
                    }
                }
            default:
        }
        return rendered;
    }

    /** A method receiver unwraps when the receiver expression is optional. */
    function receiverText(subj:TypedExpr):String {
        final inner = stripWrap(subj);
        // A Haxe flow-narrowed local's expression type is already non-null
        // while its Swift declaration stays optional, so a narrowed subject
        // still unwraps. A coalescing local is the opposite: its Swift
        // declaration is plain while the Haxe type keeps the Null wrapper,
        // so that wrapper must not unwrap here either.
        // (CoalescingLocalPlainBinding)
        if ((swiftPresence(subj) == Present
            && !isNullLeafType(subj.t)
            && swiftPresence(inner) == Present
            && !isNullLeafType(inner.t)
            && !isNarrowed(subj))
            || plainBoundCoalescingLocal(inner)
            || isIfLetShadowed(inner)) {
            return expr(subj);
        }
        final base = expr(subj);
        return SwiftCoerce.coerce(
            { text: base, storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, pos: subj.pos },
            { type: subj.t, admitsAbsence: false, role: Receiver(""), errorSlot: null });
    }

    /**
        A local the coalescing machinery bound to a plain Swift value: the
        Haxe type keeps the Null wrapper while the emitted declaration is
        plain, so a value use neither unwraps nor nil-compares it.
        (CoalescingLocalPlainBinding)
    **/
    function plainBoundCoalescingLocal(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): coalescingLocals.exists(v.id) || nonOptionalDeclared.exists(v.id);
            case _: false;
        };
    }

    /**
        Static optionality: whether the expression's Swift storage is
        optional, ignoring flow narrowing. This is the pre-merge
        optionalValued body kept as a primitive because isNarrowed itself
        must ask it without re-entering swiftPresence (a narrowed-member test
        needs the raw static answer, ahead of any narrowing correction).
    **/
    function staticallyOptional(e:TypedExpr):Bool {
        if (EnumQueryExpander.markerKind(e) == QLookup)
            return true;
        if (isNullLeafType(e.t) && !plainBoundCoalescingLocal(e))
            return true;
        return switch (stripWrap(e).expr) {
            case TLocal(v): optionalAnnotated.exists(v.id) || (optionalInferred.exists(v.id) && !nonOptionalInferred.exists(v.id));
            case TIf(_, t, f) if (f != null): isNullExpr(t) || isNullExpr(f);
            case _: false;
        };
    }

    /**
        Unified Swift value presence: replaces the former
        arrayOperandOptionality / optionalValued pair with one 4-way
        authority (arch-review P5.1).

        Rulings, first match wins, each justified:
        1. An explicit null literal lowers to nil: NullLiteral.
        2. A statically-optional storage (nullable read, or an
           annotated/inferred optional local) may be absent: MaybeAbsent.
        3. Anything else renders a plain non-null Swift value: Present.

        Flow narrowing is deliberately NOT folded in here: a guard-narrowed
        value's Swift declaration stays optional, so the general value sites
        must still unwrap it (staticallyOptional reports the same MaybeAbsent
        as the former optionalValued). The array boundary, which needs the
        narrowing truth, keeps its own isNarrowed -> false pre-check in
        arrayBoundaryOperandOptional. Callers therefore convert
        `optionalValued(x)` to `swiftPresence(x) != Present`, reserving
        `== MaybeAbsent` for the one site that already excluded null literals.

        Unreachable is never produced: every expression the Swift lowerer
        emits is either a definite value or nil, faithful to both former
        functions.
    **/
    function swiftPresence(e:TypedExpr):Presence {
        if (isNullLiteral(e))
            return NullLiteral;
        // An 'if let x = x' shadow is a non-optional Swift binding, so its
        // value reads are plain and report Present despite the optional Haxe
        // source type.
        if (isIfLetShadowed(e))
            return Present;
        // A null-check ternary lowered to `target ?? fallback` inherits the
        // fallback's presence: `a ?? nonOptional` renders a plain non-null value
        // even though the Haxe ternary type stays Null<T>.
        switch (stripWrap(e).expr) {
            case TIf(c, t, f) if (f != null):
                final site = optionalIfSite(c, t, f);
                if (site != null)
                    return swiftPresence(site.fallback);
                // `map.has(k) ? map.get(k) : fallback` lowers to
                // `get(k) ?? fallback`, so it inherits the fallback's presence.
                final guard = mapHasKey(c);
                if (guard != null) {
                    final trueGet = matchingMapGet(t, guard);
                    final falseGet = matchingMapGet(f, guard);
                    if ((trueGet == null) != (falseGet == null)) {
                        final fallback = trueGet != null ? f : t;
                        return swiftPresence(fallback);
                    }
                }
                // Both arms are non-null values: the lowered ternary is a plain
                // non-optional even though the Haxe type stays Null<T> under a
                // nullable parameter unification.
                if (ternaryNonNullBothArms(e))
                    return Present;
            case _:
        }
        if (staticallyOptional(e))
            return MaybeAbsent;
        return Present;
    }

    /**
        A coercive Haxe cast between a nullable read and its non-null leaf
        type is transparent in Swift: `castText` returns the inner text, so
        the emitted arm keeps the optional even though the Haxe type no
        longer does. A non-optional ternary must unwrap that arm like any
        other optional branch. (CastLaunderedOptional)
    **/
    function castLaundersOptional(e:TypedExpr):Bool {
        var didCast = false;
        var cur = e;
        var done = false;
        while (!done) {
            switch (cur.expr) {
                case TParenthesis(inner) | TMeta(_, inner):
                    cur = inner;
                case TCast(inner, _):
                    // Only the `Context.unify` passthrough is transparent; an
                    // array-boundary conversion, a numeric widening or an
                    // `as!` downcast all produce a non-optional value.
                    if (SwiftArrayBoundary.isBoundary(inner.t, cur.t) || !Context.unify(inner.t, cur.t))
                        return false;
                    didCast = true;
                    cur = inner;
                case _:
                    done = true;
            }
        }
        return didCast && swiftPresence(cur) != Present;
    }

    function stdString(arg:TypedExpr, inConcat:Bool):String {
        final fromSource = PolicyQueries.inSourceScope(arg.pos);
        final nullable = PolicyQueries.isNullableType(arg.t);
        if (fromSource && nullable) {
            Context.error("Std.string does not accept Null<T> operands; compare against null first", arg.pos);
        }
        // A payload enum operand renders through its constructor switch,
        // whose `case .none` arm performs the narrowing itself; asserting
        // such an operand strips the optional and breaks that switch.
        final narrowsInSwitch = isNullLeafType(arg.t) && switch (Context.follow(arg.t)) {
            case TEnum(en, _): !isParameterlessEnum(en.get()) && !EnumCycleDetector.isCyclic(en.get());
            case _: false;
        };
        final rendered = expr(arg);
        // A local declared with a non-null Haxe type but a nil initializer
        // binds an optional Swift value; `swiftPresence` sees the annotation
        // even though the Haxe flow type stays plain.
        final presence:Presence = ((!fromSource && nullable) || (swiftPresence(arg) != Present && !isNullLeafType(arg.t)))
            ? MaybeAbsent : Present;
        final value = SwiftCoerce.coerce(
            { text: rendered, storage: null, presence: presence, errorDomain: null, unit: null, origin: null, pos: arg.pos },
            { type: arg.t, admitsAbsence: narrowsInSwitch, role: StringConcatArgument, errorSlot: null });
        return stdStringType(arg.t, value, inConcat, arg);
    }

    function stdIsOfType(args:Array<TypedExpr>):String {
        final target = TypeCheckHelper.classOfTypeExpr(args[1]);
        if (target == null) {
            Context.error("Std.isOfType requires a class type expression", args[1].pos);
            return "false";
        }
        final known = TypeCheckHelper.knownIsOfType(args[0], target);
        if (known != null)
            return known ? "true" : "false";
        // A nullable static type whose unwrapped class is the target or its
        // subclass decides the check except for null, and nil compares false:
        // the nil check reports exactly Std.isOfType's result, without the
        // optional-vs-type 'is' test Swift flags. (NullableIsOfTypeNilCheck)
        if (TypeCheckHelper.nullableClassIsTarget(args[0], target))
            return expr(args[0]) + " != nil";
        return expr(args[0]) + " is " + expr(args[1]);
    }

    function stdStringType(t:Type, value:String, inConcat:Bool, origin:TypedExpr, depth:Int = 0):String {
        // A Null-typed value reaches the category lowerings through the
        // array/set/map element recursion, where no caller unwrapped it.
        // Assert it here unless a payload-enum switch performs the
        // narrowing itself; the top-level caller already asserts and
        // passes a `!`-terminated value.
        if (isNullLeafType(t) && !StringTools.endsWith(value, "!") && !(isNullLeafType(t) && switch (Context.follow(t)) {
            case TEnum(en, _): !isParameterlessEnum(en.get()) && !EnumCycleDetector.isCyclic(en.get());
            case _: false;
        })) {
            value = "(" + value + ")!";
        }
        return switch (PolicyQueries.stdStringCategory(t)) {
            case IsString: value;
            case IsArray(element):
                final index = depth == 0 ? "i" : "i" + depth;
                final item = stdStringType(element, value + "[" + index + "]", !types.resident, origin, depth + 1);
                types.resident
                    ? '{ () -> [UInt16] in var out = Array("[".utf16); let n = ${value}.count; var ${index} = 0; while ${index} < n { if ${index} > 0 { out += Array(", ".utf16); }; out += ${item}; ${index} += 1; }; out += Array("]".utf16); return out }()'
                    : '{ () -> String in var out = "["; let n = ${value}.count; var ${index} = 0; while ${index} < n { if ${index} > 0 { out += ", "; }; out += ${item}; ${index} += 1; }; out += "]"; return out }()';
            case IsSortedSet(element):
                final index = depth == 0 ? "i" : "i" + depth;
                final item = stdStringType(element, value + ".at(" + index + ")", !types.resident, origin, depth + 1);
                types.resident
                    ? '{ () -> [UInt16] in var out = Array("[".utf16); let n = ${value}.size(); var ${index}: Int32 = 0; while ${index} < n { if ${index} > 0 { out += Array(", ".utf16); }; out += ${item}; ${index} += 1; }; out += Array("]".utf16); return out }()'
                    : '{ () -> String in var out = "["; let n = ${value}.size(); var ${index}: Int32 = 0; while ${index} < n { if ${index} > 0 { out += ", "; }; out += ${item}; ${index} += 1; }; out += "]"; return out }()';
            case IsSortedMap(key, val):
                final index = depth == 0 ? "i" : "i" + depth;
                final itemKey = stdStringType(key, value + ".keyAt(" + index + ")", !types.resident, origin, depth + 1);
                final itemVal = stdStringType(val, value + ".valueAt(" + index + ")", !types.resident, origin, depth + 1);
                types.resident
                    ? '{ () -> [UInt16] in var out = Array("{".utf16); let n = ${value}.size(); var ${index}: Int32 = 0; while ${index} < n { if ${index} > 0 { out += Array(", ".utf16); }; out += ${itemKey}; out += Array("=".utf16); out += ${itemVal}; ${index} += 1; }; out += Array("}".utf16); return out }()'
                    : '{ () -> String in var out = "{"; let n = ${value}.size(); var ${index}: Int32 = 0; while ${index} < n { if ${index} > 0 { out += ", "; }; out += ${itemKey}; out += "="; out += ${itemVal}; ${index} += 1; }; out += "}"; return out }()';
            case IsHashMap(_, _): types.resident ? 'Array("{}".utf16)' : '"{}"';
            case IsRecordLike | IsInstanceToString: recordToStringText(t, value);
            case IsMarkedAbstract(abs):
                final rendered = ValueTypeSupport.memberField(abs, "toString") != null ? value + ".description" : "String(describing: "
                    + value
                    + "."
                    + ValueTypeSupport.representationFieldName(abs)
                    + ")";
                types.resident ? "Array(" + rendered + ".utf16)" : rendered;
            case IsFloat:
                imports.runtime("formatFloatRuntime");
                types.resident ? "formatFloatRuntime(" + value + ")" : (depth > 0 ? "\"\\(" + value + ")\"" : "formatFloatRuntime(" + value + ")");
            case IsInt | IsBool: types.resident ? "Array(String(" + value + ").utf16)" : (depth > 0 ? "\"\\(" + value + ")\"" : (inConcat ? value : "Array(String(" + value + ").utf16)"));
            case IsTypeParameter:
                types.resident ? "Array(String(describing: " + value + ").utf16)" : (inConcat ? value : "String(describing: " + value + ")");
            case IsReadOnlyArray(underlying):
                stdStringType(underlying, value, inConcat, origin, depth);
            case IsParameterlessEnum(en): types.resident ? "Array(" + value + ".rawValue.utf16)" : value + ".rawValue";
            case IsCyclicEnum(en): types.resident ? "Array(" + cyclicEnumString(en, value, inConcat, origin) + ".utf16)" : cyclicEnumString(en, value, inConcat, origin);
            case IsPayloadEnum(en): types.resident ? "Array(" + enumLabeledText(en, value, origin) + ".utf16)" : enumLabeledText(en, value, origin);
            case IsNull | IsUnsupported:
                Context.error("Std.string accepts scalars, enum values, records, and arrays of them only", origin.pos);
                null;
        };
    }

    function hasInstanceToString(cls:ClassType):Bool {
        return PolicyQueries.hasInstanceToString(cls);
    }

    /**
        Member toString rendering for Std.string. A toString built on the
        checked string buffer throws (stdlib/08), and the contexts this
        text enters (string interpolation segments and the array, set,
        and map join closures) accept no throwing call, so a throwing
        toString takes the forced try, matching the property accessor
        rendering in SwiftDecl. The lookup walks to the declaring class
        because the fallibility table keys functions on the declarer.
    **/
    function recordToStringText(t:Type, value:String):String {
        var cls = switch (Context.follow(t)) {
            case TInst(c, _): c.get();
            case _: null;
        };
        while (cls != null) {
            final declares = [for (field in cls.fields.get()) field.name].indexOf("toString") >= 0;
            if (declares)
                return (SwiftFallibility.isThrowing(cls.module, cls.name, "toString", false) ? "try! " : "") + value + ".toString()";
            cls = cls.superClass == null ? null : cls.superClass.t.get();
        }
        return value + ".toString()";
    }

    function cyclicEnumString(en:EnumType, value:String, inConcat:Bool, origin:TypedExpr):String {
        final existing = enumStringNaming.existing(en);
        if (existing != null)
            return existing + "(" + value + ")";
        final name = enumStringNaming.open(en, "stdString" + en.name);
        final body = enumLabeledText(en, "v", origin);
        enumStringNaming.close(en);
        return "{ () -> String in func "
            + name
            + "(_ v: "
            + en.name
            + ") -> String { return "
            + body
            + " }; return "
            + name
            + "("
            + value
            + ") }()";
    }

    function isParameterlessEnum(en:EnumType):Bool {
        return PolicyQueries.isParameterlessEnum(en);
    }

    /**
        A payload enum operand renders the labeled constructor form of
        features/34 ruling 2: the immediately-invoked closure form of
        stdlib spec 12 ruling 6 switching over every constructor in
        declaration order with no catch-all arm. A payload arm binds the
        parameter names and interpolates each argument through its
        operand form; a parameterless arm returns the constructor name.
    **/
    function enumLabeledText(en:EnumType, value:String, origin:TypedExpr):String {
        final constructs = [for (ef in en.constructs) ef];
        constructs.sort((a, b) -> Reflect.compare(a.index, b.index));
        final arms:Array<String> = [];
        if (isNullLeafType(origin.t))
            arms.push("case .none: return \"null\";");
        for (ef in constructs) {
            final args = switch (ef.type) {
                case TFun(args, _): args;
                case _: [];
            };
            final label = SwiftDecl.lowerFirst(ef.name);
            if (args.length == 0) {
                arms.push("case ." + label + ": return \"" + ef.name + "\";");
                continue;
            }
            final bindings = [for (arg in args) "let " + arg.name].join(", ");
            final parts = [];
            for (i in 0...args.length) {
                final rendered = stdStringType(args[i].t, args[i].name, true, origin);
                parts.push(args[i].name + "=\\(" + (types.resident ? "String(decoding: " + rendered + ", as: UTF16.self)" : rendered) + ")");
            }
            arms.push("case ." + label + "(" + bindings + "): return \"" + ef.name + "(" + parts.join(", ") + ")\";");
        }
        return '{ () -> String in switch ${value} { ${arms.join(" ")} } }()';
    }

    function stdStringArg(e:TypedExpr):Null<TypedExpr> {
        return PolicyQueries.stdStringArg(e);
    }

    function stringToolsHex(args:Array<TypedExpr>):String {
        final validated = PolicyQueries.stringToolsHexArgs(args);
        final value = validated.value;
        final digits = validated.digits;
        final valueText = optionalExpr(value);
        // `hex` reads its argument as u32; a negative Int32 crosses
        // through the bit-pattern initializer to keep its bit pattern.
        final hex = "String(UInt32(bitPattern: " + valueText + "), radix: 16, uppercase: true)";
        if (digits == null) {
            return types.resident ? "Array(" + hex + ".utf16)" : hex;
        }
        final digitsText = "Int(" + optionalExpr(digits) + ")";
        final body = "{ let s = "
            + hex
            + "; return s.count < "
            + digitsText
            + " ? String(repeating: \"0\", count: "
            + digitsText
            + " - s.count) + s : s }()";
        return types.resident ? "Array(" + body + ".utf16)" : body;
    }

    function isNegativeIntLiteral(e:TypedExpr):Bool {
        return ExpressionPredicates.isNegativeIntLiteral(e);
    }

    function isNullExpr(e:TypedExpr):Bool {
        return ExpressionPredicates.isNullExpr(e);
    }

    /** Routes calls on a marked abstract implementation to Swift members. */
    function valueTypeCall(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        switch (stripWrap(fn).expr) {
            case TField(_, FStatic(c, cf)):
                final abs = ValueTypeSupport.markedAbstractOfClass(c.get());
                if (abs == null)
                    return null;
                final field = cf.get();
                if (field.name == "_new") {
                    if (args.length == 0)
                        return abs.name + "()";
                    var argText = expr(args[0]);
                    if (isIntType(emittedType(args[0])) && ValueTypeSupport.isFloatRepresentation(abs))
                        argText = intToFloatText(argText);
                    return abs.name + "(" + argText + ")";
                }
                if (field.name == "toString" && args.length > 0)
                    return types.resident ? "Array(" + receiverText(args[0]) + ".description.utf16)" : receiverText(args[0]) + ".description";
                final op = ValueTypeSupport.operatorOf(abs, field);
                if (op != null) {
                    return switch (op) {
                        case Binary(_): args.length >= 2 ? receiverText(args[0]) + " " + opStrForValue(op) + " " + expr(args[1]) : abs.name;
                        case Unary(_): args.length > 0 ? "-" + receiverText(args[0]) : abs.name;
                    };
                }
                if (ValueTypeSupport.hasReceiver(field) && args.length > 0) {
                    return receiverText(args[0]) + "." + field.name + "(" + [for (i in 1...args.length) expr(args[i])].join(", ") + ")";
                }
                return abs.name + "." + field.name + "(" + [for (a in args) expr(a)].join(", ") + ")";
            case TField(subj, FInstance(_, _, cf)) | TField(subj, FAnon(cf)):
                final abs = ValueTypeSupport.markedAbstractOfType(subj.t);
                if (abs == null)
                    return null;
                final field = cf.get();
                if (field.name == "toString")
                    return types.resident ? "Array(" + receiverText(subj) + ".description.utf16)" : receiverText(subj) + ".description";
                return receiverText(subj) + "." + field.name + "(" + [for (a in args) expr(a)].join(", ") + ")";
            case _:
        }
        return null;
    }

    function opStrForValue(op:ValueTypeOperator):String {
        return switch (op) {
            case Binary(binary): opStr(binary, false);
            case Unary(_): "-";
        };
    }

    /**
        Call lowering entry: a call whose inout argument is not an lvalue
        materializes that argument into a temporary local (argTexts), and
        expression lowering has no statement outlet for its declaration, so
        the call text is wrapped in an immediately-invoked closure carrying
        the collected declarations (the same shape the hoisted
        interpolation leaves use. Nested calls lower through this same
        wrapper, so each call folds only its own temporaries into its own
        text and an enclosing call never sees them.
    **/
    function call(fn:TypedExpr, args:Array<TypedExpr>):String {
        final savedTemps = inoutTemps;
        inoutTemps = [];
        final savedBridges = scopedBridges;
        scopedBridges = [];
        final text = callText(fn, args);
        final bridges = scopedBridges;
        scopedBridges = savedBridges;
        final temps = inoutTemps;
        inoutTemps = savedTemps;
        var emitted = text;
        if (bridges.length > 0) {
            // The bracket's closure is non-throwing (withCString /
            // withUnsafeBufferPointer are rethrowing only for a throwing
            // body); a throwing call would need a try marker inside the
            // bracket and a second one outside, which no current lowering
            // composes, so refuse it: an emitted call that cannot compile is worse.
            // compile.
            if (containsThrowingCall({expr: TCall(fn, args), pos: fn.pos, t: fn.t})) {
                Context.error("a C lifetime bracket cannot enclose a throwing call; split the call", fn.pos);
            }
            var i = bridges.length;
            while (i > 0) {
                i -= 1;
                final bridge = bridges[i];
                emitted = SwiftInterop.wrapScope(bridge.scope, bridge.value, bridge.bound, emitted);
            }
        }
        if (temps.length == 0)
            return emitted;
        final decls = temps.join("; ");
        if (!containsThrowingCall({expr: TCall(fn, args), pos: fn.pos, t: fn.t}))
            return "{ " + decls + "; return " + emitted + " }()";
        // A throwing call inside the closure needs its own try marker there
        // (an enclosing statement's marker does not reach into the closure
        // body), and the closure invocation is itself a throwing call, so it
        // declares its return type and carries try at the call.
        final ret = switch (Context.follow(fn.t)) {
            case TFun(_, r): isVoidReturnType(r) ? "Void" : types.of(r);
            case _: "Void";
        };
        // The emitted call may already carry its own try marker; a second
        // one directly before the closure invocation would read "try try".
        final closureTry = (emitted.substr(0, 4) == "try ") ? "" : "try ";
        return closureTry + "{ () throws -> " + ret + " in " + decls + "; return try " + emitted + " }()";
    }

    /**
        C interop call shapes that are not ordinary Swift calls: the buffer
        allocation and subscript, and the opaque-pointer unwrap. Their text
        depends on the call's result type, which the generic call path does not
        carry.
    **/
    function swiftInteropCall(e:TypedExpr, fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        return switch (stripWrap(fn).expr) {
            case TField(_, FStatic(c, cf)):
                final cls = c.get();
                final name = cf.get().name;
                if ((cls.module == SwiftInterop.BUFFER_MODULE || cls.module == SwiftInterop.CONST_BUFFER_MODULE) && name == "alloc") {
                    final pointerType = types.of(e.t);
                    final count = "Int(" + expr(args[0]) + ")";
                    "({ () -> " + pointerType + " in let p = " + pointerType + ".allocate(capacity: " + count
                        + "); p.initialize(repeating: " + expr(args[1]) + ", count: " + count + "); return p })()";
                } else if (cls.module == SwiftInterop.OPAQUE_MODULE && name == "takeUnretained") {
                    final pointer = expr(args[0]);
                    final unwrap = StringTools.endsWith(types.of(args[0].t), "?") && !isIfLetShadowed(stripWrap(args[0])) ? "!" : "";
                    final managed = types.of(DefaultArgExpander.withoutNull(e.t));
                    "Unmanaged<" + managed + ">.fromOpaque(" + pointer + unwrap + ").takeUnretainedValue()";
                } else if (cls.module == SwiftInterop.OPAQUE_MODULE && name == "passUnretained") {
                    final unwrap = StringTools.endsWith(types.of(args[0].t), "?") && !isIfLetShadowed(stripWrap(args[0])) ? "!" : "";
                    "UnsafeRawPointer(Unmanaged.passUnretained(" + expr(args[0]) + unwrap + ").toOpaque())";
                } else if (cls.module == SwiftInterop.OPAQUE_MODULE && name == "takeRetained") {
                    Context.error("takeRetainedValue is refused by default: prove the ownership transfer before using it", e.pos);
                    null;
                } else {
                    null;
                }
            case TField(subj, FInstance(c, _, cf)):
                final cls = c.get();
                final name = cf.get().name;
                if ((cls.module == SwiftInterop.BUFFER_MODULE || cls.module == SwiftInterop.CONST_BUFFER_MODULE) && name == "get") {
                    expr(subj) + "[Int(" + expr(args[0]) + ")]";
                } else if (cls.module == SwiftInterop.BUFFER_MODULE && name == "set") {
                    expr(subj) + "[Int(" + expr(args[0]) + ")] = " + expr(args[1]);
                } else if (cls.module == SwiftInterop.BUFFER_MODULE && name == "free") {
                    final count = "Int(" + expr(args[0]) + ")";
                    expr(subj) + ".deinitialize(count: " + count + "); " + expr(subj) + ".deallocate()";
                } else {
                    null;
                }
            default:
                null;
        };
    }

    function callText(fn:TypedExpr, args:Array<TypedExpr>):String {
        final int64CallText = int64Call(fn, args);
        if (int64CallText != null)
            return int64CallText;
        final wrapperCall = valueTypeCall(fn, args);
        if (wrapperCall != null)
            return wrapperCall;
        final inlineMapCall = mapHasOwnPropertyCall(fn, args);
        if (inlineMapCall != null) {
            return inlineMapCall;
        }
        final renderedArgs = callArgTexts(fn, args);
        final rendered = renderedArgs.join(", ");
        switch (fn.expr) {
            case TField(_, FStatic(c, cf)) if (c.get().module == "Std" && cf.get().name == "isOfType" && args.length == 2):
                return stdIsOfType(args);
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "get_message" && args.length == 0):
                final folded = foldedExceptionMessage(stripCast(subj), "get_message");
                if (folded != null) {
                    return folded;
                }
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "get_previous" && args.length == 0):
                final folded = foldedExceptionPrevious(stripCast(subj));
                if (folded != null) {
                    return folded;
                }
            case TField(subj, FStatic(c, cf)):
                final cls = c.get();
                final fName = cf.get().name;
                final module = cls.module != "" ? cls.module : (cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name);
                if (cls.pack.length == 0 && cls.name == "StringTools" && fName == "hex") {
                    return stringToolsHex(args);
                }
                if (cls.pack.length == 0 && cls.name == "StringTools" && fName == "trim") {
                    final source = receiverText(args[0]);
                    if (types.resident)
                        return "({ () -> [UInt16] in let s = String(decoding: " + source + ", as: UTF16.self); var start = s.startIndex; var end = s.endIndex; while start < end && s[start].isWhitespace { start = s.index(after: start) }; while start < end && s[s.index(before: end)].isWhitespace { end = s.index(before: end) }; return Array(String(s[start..<end]).utf16) }())";
                    return "({ () -> String in var start = " + source + ".startIndex; var end = " + source + ".endIndex; while start < end && " + source
                        + "[start].isWhitespace { start = " + source + ".index(after: start) }; while start < end && " + source + "[" + source
                        + ".index(before: end)].isWhitespace { end = " + source + ".index(before: end) }; return String(" + source + "[start..<end]) }())";
                }
                if (cls.pack.length == 0
                    && cls.name == "StringTools"
                    && (fName == "startsWith" || fName == "endsWith")
                    && args.length == 2) {
                    final suffix = fName == "startsWith" ? "Prefix" : "Suffix";
                    return types.resident
                        ? "String(decoding: " + receiverText(args[0]) + ", as: UTF16.self).has" + suffix + "(String(decoding: " + expr(args[1]) + ", as: UTF16.self))"
                        : receiverText(args[0]) + ".has" + suffix + "(" + optionalExpr(args[1]) + ")";
                }
                if (cls.pack.length == 0 && cls.name == "StringTools" && fName == "replace" && args.length == 3) {
                    imports.runtime("replaceUnitsArr");
                    final converted = [for (a in args) isStringSubject(a) && !types.resident ? unitArrayText(a) : expr(a)];
                    final callText = "replaceUnitsArr(" + converted.join(", ") + ")";
                    return switch (Context.follow(fn.t)) {
                        case TFun(_, ret): wrapResidentStringResult(callText, ret);
                        case _: callText;
                    };
                }
                if (cls.pack.length == 0 && cls.name == "StringTools") {
                    // StringTools statics without a native Swift/String
                    // inline lowering (lpad, rpad, ltrim, rtrim, replace,
                    // ...) route into the runtime module, mirroring the
                    // Kotlin target. The inline-lowered ones (hex, trim,
                    // startsWith, endsWith) are handled before this point.
                    return residentCall("StringTools", args, fn);
                }
                if (cls.pack.length == 0 && cls.name == "Lambda" && fName == "has" && args.length == 2) {
                    return expr(args[0]) + ".contains(" + expr(args[1]) + ")";
                }
                final markedField = findStaticField(cls, fName);
                if (markedField != null && StaticFunctionMarkers.isMarked(markedField)) {
                    final nativeName = staticRef(cls, fName);
                    if (SwiftInterop.isArcManagedRelease(nativeName)) {
                        Context.error(nativeName
                            + " is ARC-managed in Swift; remove the retain/release call and hold the class reference", fn.pos);
                    }
                    if (StaticFunctionMarkers.isExtension(markedField)) {
                        return renderedArgs[0] + "." + nativeName + "(" + renderedArgs.slice(1).join(", ") + ")";
                    }
                    final labels = SwiftInterop.labelNames(markedField);
                    if (labels.length == renderedArgs.length) {
                        final labeled = [for (i in 0...renderedArgs.length) (labels[i].length == 0 ? renderedArgs[i] : labels[i] + ": " + renderedArgs[i])];
                        return nativeName + "(" + labeled.join(", ") + ")";
                    }
                    return nativeName + "(" + rendered + ")";
                }
                if (module == "std.Console") {
                    if (fName == "log") return types.resident ? "print(String(decoding: " + expr(args[0]) + ", as: UTF16.self))" : "print(" + expr(args[0]) + ")";
                    if (fName == "error") {
                        imports.foundation();
                        return types.resident ? "FileHandle.standardError.write(Data((String(decoding: " + expr(args[0]) + ", as: UTF16.self) + \"\\n\").utf8))" : "FileHandle.standardError.write(Data((" + expr(args[0]) + " + \"\\n\").utf8))";
                    }
                    return fail(fn, "std.Console." + fName + " has no Swift lowering");
                }
                if (module == "std.Env" || module == "std.Fs") {
                    return platformModuleCall(module, fName, args, fn);
                }
                if (module == "std.Process" && fName == "args") {
                    // std.Process.args() reads the arguments after the
                    // program name (stdlib/17). The Haxe result is an
                    // Array, which lowers to BoringArray.
                    return arrayRuntimeText(types.resident ? SwiftRuntime.ARRAY_CLASS + "(Array(CommandLine.arguments.dropFirst().map { Array($0.utf16) }))" : SwiftRuntime.ARRAY_CLASS + "(Array(CommandLine.arguments.dropFirst()))");
                }
                if (module == "std.Process" && fName == "exit") {
                    imports.hostEdge("Process.exit");
                    return "boringProcessExit(" + expr(args[0]) + ")";
                }
                if (module == "std.Process" && fName == "cwd") {
                    imports.foundation();
                    return types.resident ? "Array(FileManager.default.currentDirectoryPath.utf16)" : "FileManager.default.currentDirectoryPath";
                }
                if (module == "std.Process" && fName == "platform") {
                    imports.hostEdge("Process.platform");
                    return "boringProcessPlatform()";
                }
                if (module == "std.Process" && fName == "run") {
                    imports.foundation();
                    imports.hostEdge("Process.run");
                    imports.runtime("BoringException");
                    return "boringProcessRun(" + argTexts(fn, args).join(", ") + ")";
                }
                if (module == "std.UStringPlatform") {
                    return ustringPlatformCall(fName, args, fn);
                }
                if (SwiftTestBinding.isTestPlatformExtern(module)) {
                    return testPlatformCall(fName, args, fn);
                }
                if (module == "std.UStringRT") {
                    return residentCall("UString", args, fn);
                }
                if (module == "std.Graphemes") {
                    return residentCall("Graphemes", args, fn);
                }
                if (module == "Math") {
                    if ((fName == "min" || fName == "max") && args.length == 2) {
                        // Swift's min/max do not propagate a NaN in the right
                        // operand. Bind both widened arguments once and make
                        // the Haxe/JavaScript semantics explicit.
                        final real = FloatPrecision.isF32() ? "Float" : "Double";
                        final a = mathFloatArg(args[0]);
                        final b = mathFloatArg(args[1]);
                        final zeroResult = fName == "min" ? "a.sign == .minus ? a : b" : "a.sign == .minus ? b : a";
                        final ordered = fName == "min" ? "a < b ? a : (b < a ? b : (a == 0.0 && b == 0.0 ? "
                            + zeroResult
                            + " : a))" : "a > b ? a : (b > a ? b : (a == 0.0 && b == 0.0 ? "
                            + zeroResult
                            + " : a))";
                        // Bind the widened arguments at the call site so a
                        // Haxe local named `a`/`b` in either argument is
                        // evaluated outside the closure and cannot be shadowed.
                        return "({ (a: " + real + ", b: " + real + ") -> " + real + " in if a.isNaN || b.isNaN { return " + real + ".nan }; return "
                            + ordered + " })(" + a + ", " + b + ")";
                    }
                    if (fName == "abs")
                        return "abs(" + mathFloatArg(args[0]) + ")";
                    if (fName == "pow" && args.length == 2) {
                        imports.foundation();
                        return "pow(" + mathFloatArg(args[0]) + ", " + mathFloatArg(args[1]) + ")";
                    }
                    if (fName == "isNaN")
                        return "(" + mathFloatArg(args[0]) + ").isNaN";
                    if (fName == "isFinite")
                        return "(" + mathFloatArg(args[0]) + ").isFinite";
                    // Members with no bare-function form lower onto the
                    // stdlib method or property of the argument.
                    switch (fName) {
                        // Haxe types floor, ceil, and round as Int (Int32
                        // here), so the Double-returning stdlib methods
                        // convert at the call site.
                        case "floor": return "Int32((" + mathFloatArg(args[0]) + ").rounded(.down))";
                        case "ceil": return "Int32((" + mathFloatArg(args[0]) + ").rounded(.up))";
                        case "round": return "Int32((" + expr(args[0]) + ").rounded())";
                        case "sqrt": return "(" + mathFloatArg(args[0]) + ").squareRoot()";
                        case "log": return "log(" + mathFloatArg(args[0]) + ")";
                        case "isNaN": return "(" + mathFloatArg(args[0]) + ").isNaN";
                        case "isFinite": return "(" + mathFloatArg(args[0]) + ").isFinite";
                        case _:
                    }
                }
                if (module == "String" && cls.pack.length == 0 && fName == "fromCharCode") {
                    // Haxe yields the string that holds one UTF-16 code
                    // unit, and the sample suite supplies lone surrogates. The
                    // scalar conversion traps on a surrogate and a Swift
                    // String carries no unpaired one, so the call decodes
                    // the unit and keeps the valid scalar and surrogate
                    // pair domains exact. A scalar above the BMP decodes
                    // as its surrogate pair so the pair stays intact.
                    // (FromCharCodeUnit)
                    final cp = swiftPresence(args[0]) != Present ? "(" + expr(args[0]) + ")!" : expr(args[0]);
                    final high = "UInt16(truncatingIfNeeded: 0xD800 + ((" + cp + " - 0x10000) >> 10))";
                    final low = "UInt16(truncatingIfNeeded: 0xDC00 + ((" + cp + " - 0x10000) & 0x3FF))";
                    final single = "UInt16(truncatingIfNeeded: " + cp + ")";
                    return types.resident
                        ? "((" + cp + " > 0xFFFF ? [" + high + ", " + low + "] : [" + single + "]))"
                        : "((" + cp + " > 0xFFFF ? String(decoding: [" + high + ", " + low + "], as: UTF16.self) : String(decoding: [" + single + "], as: UTF16.self)))";
                }
                if (module == "Std") {
                    final s = expr(args[0]);
                    if (fName == "parseFloat") {
                        final real = FloatPrecision.isF32() ? "Float" : "Double";
                        final decoded = types.resident ? "String(decoding: " + s + ", as: UTF16.self)" : s;
                        return '({ () -> '
                            + real
                            + ' in let t = String('
                            + decoded
                            +
                            '.drop(while: { $0 == " " || $0 == "\\t" || $0 == "\\n" || $0 == "\\u{0B}" || $0 == "\\u{0C}" || $0 == "\\r" }).reversed().drop(while: { $0 == " " || $0 == "\\t" || $0 == "\\n" || $0 == "\\u{0B}" || $0 == "\\u{0C}" || $0 == "\\r" }).reversed()); var i = t.unicodeScalars.makeIterator(); var state = 0; var digits = false; var ok = true; while let c = i.next() { let v = c.value; if v >= 48 && v <= 57 { digits = true } else if (v == 43 || v == 45) && state == 0 { state = 1 } else if v == 46 && state <= 1 { state = 2 } else if (v == 101 || v == 69) && digits && state <= 2 { state = 3 } else if (v == 43 || v == 45) && state == 3 { state = 4 } else { ok = false } }; return ok && digits ? '
                            + real
                            + '(t) ?? .nan : .nan }())';
                    }
                    if (fName == "parseInt") {
                        imports.runtime("parseIntRuntime");
                        return types.resident ? "parseIntRuntime(String(decoding: " + s + ", as: UTF16.self))" : "parseIntRuntime(" + s + ")";
                    }
                    if (fName == "int") {
                        final arg = stripWrap(args[0]);
                        switch (arg.expr) {
                            case TBinop(OpDiv, l, r) if (isIntTyped(l) && isIntTyped(r)):
                                // Truncating division of two Ints: the operands are already integral.
                                // The operands go through operand() so a compound
                                // sub-expression (e.g. Std.int((a + b) / 2)) keeps
                                // its parentheses under Swift's precedence table.
                                return operand(l, OpDiv, false) + " / " + operand(r, OpDiv, true);
                            case _:
                        }
                        return "Int32(" + expr(args[0]) + ")";
                    }
                    if (fName == "string")
                        return stdString(args[0], false);
                }
                if (SwiftTestBinding.isTestExtern(cls)) {
                    return testCall(fName, args, fn);
                }
                if (cls.name == "Functional" || cls.name == "__functional_shim" || module == "std.Functional") {
                    switch (fName) {
                        case "sortedBy":
                            return sortedByCall(args, fn);
                        case "sumOfFloat":
                            return sumOfFloatCall(args, fn);
                        case "sumOfInt":
                            return sumOfIntCall(args, fn);
                        case "forEach":
                            if (args.length == 2) return expr(args[0]) + ".forEach(" + expr(args[1]) + ")";
                        case _:
                    }
                }
                if (module == "std.SortedMap" && fName == "builder") {
                    // Swift call sites never spell generic arguments; the
                    // declaration annotation carries them instead.
                    imports.runtime("SortedTable");
                    return "SortedTable.mapBuilder(" + sortedComparator(kTypeOf(fn), fn.pos) + ")";
                }
                if (module == "std.SortedSet" && fName == "builder") {
                    imports.runtime("SortedTable");
                    return "SortedTable.setBuilder(" + sortedComparator(kTypeOf(fn), fn.pos) + ")";
                }
            case _:
        }
        switch (fn.expr) {
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "alloc" && args.length == 1):
                return "[UInt8](repeating: 0, count: Int(" + expr(args[0]) + "))";
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "ofString" && args.length == 1):
                return "Array(String(decoding: " + expr(args[0]) + ", as: UTF16.self).utf8)";
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "concat" && args.length == 2):
                return expr(args[0]) + " + " + expr(args[1]);
            case TCast(inner, _):
                return call(inner, args);
            case TField(subj, FDynamic(name)) if ((name == "length" || name == "get_length") && isStringBuf(subj)):
                return "Int32(" + expr(subj) + ".count)";
            case TField(subj, FInstance(owner, _, cf)):
                final name = cf.get().name;
                final getterProperty = getterOnlyPropertyName(owner.get(), name);
                if (getterProperty != null && args.length == 0)
                    return receiverText(subj) + "." + SwiftNameEscape.escape(getterProperty);
                if (isStringSubject(subj)) {
                    if (name == "toLowerCase")
                        return types.resident ? "Array(String(decoding: " + expr(subj) + ", as: UTF16.self).lowercased().utf16)" : expr(subj) + ".lowercased()";
                    if (name == "toUpperCase")
                        return types.resident ? "Array(String(decoding: " + expr(subj) + ", as: UTF16.self).uppercased().utf16)" : expr(subj) + ".uppercased()";
                }
                if (isMapType(subj.t)) {
                    if (name == "exists" && args.length == 1)
                        return "(" + expr(subj) + "[" + mapKeyText(args[0]) + "] != nil)";
                    if (name == "get" && args.length == 1)
                        return expr(subj) + "[" + mapKeyText(args[0]) + "]";
                    if (name == "set" && args.length == 2) {
                        // A map value on the Array/ReadOnlyArray boundary needs
                        // the same container conversion as an assignment or a
                        // parameter: the subscript's value type is the declared
                        // ReadOnlyArray, while the Haxe argument is the mutable
                        // Array. (ReadOnlyMapValue)
                        final valueType = mapValueType(subj.t);
                        final valueText = valueType != null && SwiftArrayBoundary.isBoundary(args[1].t, valueType)
                            ? arrayBoundaryText(args[1], valueType) : expr(args[1]);
                        return expr(subj) + "[" + mapKeyText(args[0]) + "] = " + valueText;
                    }
                    if (name == "remove" && args.length == 1)
                        return "(" + expr(subj) + ".removeValue(forKey: " + mapKeyText(args[0]) + ") != nil)";
                    if (name == "clear" && args.length == 0)
                        return expr(subj) + ".removeAll()";
                }
                if (isStringBuf(subj)) {
                    // stdlib/08: the checks throw, and a throw is a
                    // statement here, so the checked operations lower at
                    // statement, binding, or return position only.
                    if (name == "add") {
                        return fail(subj, "string buffer add has no expression lowering: keep the mutation a statement (stdlib/08)");
                    }
                    if (name == "addChar") {
                        return fail(subj, "string buffer addChar has no expression lowering: keep the mutation a statement (stdlib/08)");
                    }
                    if (name == "toString") {
                        return expr(subj);
                    }
                }
                final folded = constantAsciiFold(subj, name, args);
                if (folded != null) {
                    return folded;
                }
                // stdlib/01: Bytes.get(i) is a UInt8 index read widened
                // to Int32.
                if (name == "get" && isBytes(stripCast(subj))) {
                    return "Int32(" + receiverText(subj) + "[Int(" + expr(args[0]) + ")])";
                }
                if (name == "set" && args.length == 2 && isBytes(stripCast(subj))) {
                    return receiverText(subj) + "[Int(" + expr(args[0]) + ")] = UInt8(truncatingIfNeeded: " + expr(args[1]) + ")";
                }
                if (name == "blit" && args.length == 4 && isBytes(stripCast(subj))) {
                    return receiverText(subj) + ".replaceSubrange(Int(" + expr(args[0]) + ")..<Int(" + expr(args[0]) + " + " + expr(args[3]) + "), with: "
                        + receiverText(args[1]) + "[Int(" + expr(args[2]) + ")..<Int(" + expr(args[2]) + " + " + expr(args[3]) + ")])";
                }
                if (name == "fill" && args.length == 3 && isBytes(stripCast(subj))) {
                    return receiverText(subj) + ".replaceSubrange(Int(" + expr(args[0]) + ")..<Int(" + expr(args[0]) + " + " + expr(args[1])
                        + "), with: repeatElement(UInt8(truncatingIfNeeded: " + expr(args[2]) + "), count: Int(" + expr(args[1]) + ")))";
                }
                if (name == "sub" && args.length == 2 && isBytes(stripCast(subj))) {
                    return "Array(" + receiverText(subj) + "[Int(" + expr(args[0]) + ")..<Int(" + expr(args[0]) + " + " + expr(args[1]) + ")])";
                }
                if (name == "getString" && args.length == 2 && isBytes(stripCast(subj))) {
                    return "Array(String(decoding: " + receiverText(subj) + "[Int(" + expr(args[0]) + ")..<Int(" + expr(args[0]) + " + " + expr(args[1])
                        + ")], as: UTF8.self).utf16)";
                }
                if (name == "indexOf"
                    && isUnitArrayTyped(subj)
                    && !isStringSubject(subj)
                    && args.length >= 1
                    && (args.length == 1 || isNullLiteral(args[1]))) {
                    // Haxe Array.indexOf lowers onto the BoringArray member,
                    // which reports the -1 miss the subset uses.
                    return receiverText(subj) + ".indexOf(" + optionalExpr(args[0]) + ")";
                }
                if (name == "lastIndexOf" && isStringSubject(subj) && args.length >= 1) {
                    final s = receiverText(subj);
                    return "Int32(" + s + ".lastIndex(of: " + optionalExpr(args[0]) + ".first!).map { " + s + ".distance(from: " + s
                        + ".startIndex, to: $0) } ?? -1)";
                }
                if (name == "indexOf" && isStringSubject(subj) && args.length >= 2) {
                    // The two-argument form keeps the start offset: the
                    // needle scans the subject's UTF-16 units from the
                    // offset upward and reports the unit index of the first
                    // whole match. The stdlib signature declares the offset
                    // optional, so a call without one carries the null
                    // literal and reads as offset 0.
                    // (StringIndexOfFromOffset)
                    final s = receiverText(subj);
                    final tryKw = containsThrowingCall(subj) ? "try " : "";
                    final startText = switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): "0";
                        case _: "Int(" + expr(args[1]) + ")";
                    };
                    // The start-offset clamp exists for a negative runtime
                    // offset; a start the compiler already knows is zero or a
                    // non-negative constant never takes it, and Swift flags
                    // the branch as dead. A variable start keeps the clamp.
                    // (StringIndexOfDeadClamp)
                    final startClamp = switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): "";
                        case TConst(TInt(n)): n >= 0 ? "" : "; if i < 0 { i = 0 }";
                        case _: "; if i < 0 { i = 0 }";
                    };
                    return "Int32({ () -> Int in let h = "
                        + (types.resident ? tryKw + s : "Array(" + tryKw + s + ".utf16)")
                        + "; let n = "
                        + (types.resident ? expr(args[0]) : "Array(" + expr(args[0]) + ".utf16)")
                        + "; var i = "
                        + startText
                        + startClamp
                        + "; while i + n.count <= h.count { if Array(h[i..<(i + n.count)]) == n { return i }; i += 1 }; return -1 }())";
                }
                if (name == "indexOf" && isStringSubject(subj) && args.length >= 1) {
                    final s = receiverText(subj);
                    // The match index rides in a closure; a throwing receiver
                    // needs its own `try` inside that closure.
                    final tryKw = containsThrowingCall(subj) ? "try " : "";
                    return "Int32(" + s + ".firstIndex(of: " + optionalExpr(args[0]) + ".first!).map { " + tryKw + s + ".distance(from: " + s
                        + ".startIndex, to: $0) } ?? -1)";
                }
                if (name == "split" && isStringSubject(subj)) {
                    // stdlib spec 15 rules the empty delimiter over UTF-16
                    // code units, so the call yields one single-unit string
                    // per unit. The native separator forms cannot express
                    // that: `first!` on an empty separator traps, and a
                    // Character separator would cut at grapheme clusters
                    // and never the units. The empty separator therefore walks
                    // the UTF-16 view, matching the Kotlin chunked(1) and
                    // the TypeScript native split("") shape.
                    // (StringSplitEmptyDelimiter)
                    // Both forms yield a Haxe Array of String parts,
                    // which lowers to BoringArray; the bare Swift Array
                    // the map produces would not convert into a let or
                    // return slot of that container type.
                    // (StringSplitContainer)
                    if (isEmptyDelimiterSplit(name, args))
                        return arrayRuntimeText(SwiftRuntime.ARRAY_CLASS + "("
                            + (types.resident ? receiverText(subj) + ".map { [$0] }" : "Array("
                                + receiverText(subj)
                                + ".utf16).map { String(decoding: [$0], as: UTF16.self) }")
                            + ")");
                    imports.foundation();
                    return arrayRuntimeText(SwiftRuntime.ARRAY_CLASS + "("
                        + (types.resident ? "splitUnitsArr(" + receiverText(subj) + ", " + expr(args[0]) + ")" : receiverText(subj)
                            + ".split(separator: "
                            + expr(args[0])
                            + ", omittingEmptySubsequences: false).map { String($0) }")
                        + ")");
                }
                if (name == "push") {
                    final elemType = switch (subj.t) {
                        case TInst(_, params) if (params.length > 0): params[0];
                        case _: null;
                    };
                    final unwrap = elemType != null && !isNullLeafType(elemType);
                    return receiverText(subj) + ".append(" + (unwrap ? optionalExpr(args[0]) : expr(args[0])) + ")";
                }
                if (name == "pop" && isUnitArrayTyped(subj)) {
                    return receiverText(subj) + ".pop()";
                }
                if (name == "shift" && isUnitArrayTyped(subj)) {
                    return receiverText(subj) + ".shift()";
                }
                if (name == "unshift" && isUnitArrayTyped(subj)) {
                    return receiverText(subj) + ".unshift(" + expr(args[0]) + ")";
                }
                if (name == "insert" && isUnitArrayTyped(subj) && args.length == 2) {
                    // Haxe Array.insert(pos, x) bounds the position before
                    // the array sees it (ArrayInsertClamping); BoringArray
                    // clamps the same way.
                    final s = receiverText(subj);
                    return s + ".insert(" + expr(args[1]) + ", at: Int(" + expr(args[0]) + "))";
                }
                if (name == "remove" && isUnitArrayTyped(subj) && args.length == 1) {
                    // Haxe Array.remove(x) removes the first occurrence by
                    // value and reports presence; BoringArray has no
                    // remove-by-value, so lower to indexOf + remove(at:)
                    // with the receiver read once (mirrors the TS
                    // splice-by-indexOf IIFE).
                    final s = receiverText(subj);
                    return "{ () -> Bool in let _a = " + s + "; let _i = _a.indexOf(" + expr(args[0]) + "); if _i >= 0 { _ = _a.remove(at: Int(_i)); return true }; return false }()";
                }
                if (name == "concat" && isUnitArrayTyped(subj) && args.length == 1) {
                    return receiverText(subj) + ".concat(" + expr(args[0]) + ")";
                }
                if (name == "copy" && isUnitArrayTyped(subj) && args.length == 0) {
                    return receiverText(subj) + ".copy()";
                }
                if (name == "splice" && isUnitArrayTyped(subj) && args.length >= 2) {
                    // Haxe splice mutates and returns the removed sub-array,
                    // bounding the call before removing (ArraySpliceClamping);
                    // BoringArray clamps the same way.
                    final s = receiverText(subj);
                    return s + ".splice(Int(" + expr(args[0]) + "), Int(" + expr(args[1]) + "))";
                }
                if (name == "join") {
                    // Swift joined(separator:) is String-only; a non-string
                    // element array maps each value through its Haxe string
                    // form ([UInt16]) first, before the fold.
                    final elemType = arrayElementType(subj.t);
                    if (elemType != null && !isStringLeafType(elemType))
                        return "Array(" + receiverText(subj) + ".map { " + stdStringType(elemType, "$0", false, subj) + " }.joined(separator: " + rendered + "))";
                    final joined = receiverText(subj) + ".joined(separator: " + rendered + ")";
                    if (types.resident) {
                        return "Array(" + joined + ")";
                    }
                    return joined;
                }
                if (name == "slice" && (args.length == 1 || args.length == 2)) {
                    // Haxe bounds an Array slice at both ends before it
                    // copies: a negative bound counts from the end and stops
                    // at the first element, a bound past the end clamps to the
                    // length, and an end that reaches the start or passes it
                    // yields the empty array. The typer also passes a
                    // synthesized null for an omitted end, which Haxe reads as
                    // the length. The Swift range subscript traps on a bound
                    // outside the array, so both bounds are clamped and the
                    // omitted end becomes the count. The result is a
                    // Haxe Array, which lowers to BoringArray: the closure
                    // returns that container, so the let or return slot's
                    // declared type accepts it and never the bare Swift Array
                    // the range subscript yields. (ArraySliceClamping)
                    final endOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    final s = receiverText(subj);
                    final from = "Int(" + expr(args[0]) + ")";
                    final wrapped = isUnitArrayTyped(subj);
                    final open = wrapped ? SwiftRuntime.ARRAY_CLASS + "(Array(" : "Array(";
                    final close = wrapped ? "))" : ")";
                    var body = "({ () in let _a = "
                        + s
                        + "; let _n = _a.count; let _f = "
                        + from
                        + "; let _s = _f < 0 ? Swift.max(_n + _f, 0) : Swift.min(_f, _n);";
                    if (endOmitted) {
                        body += " return " + open + "_a[_s..<_n]" + close + " }())";
                    } else {
                        body += " let _t = Int(" + expr(args[1]) + "); let _e0 = _t < 0 ? Swift.max(_n + _t, 0) : Swift.min(_t, _n);"
                            + " let _e = _e0 < _s ? _s : _e0; return " + open + "_a[_s..<_e]" + close + " }())";
                    }
                    return wrapped ? arrayRuntimeText(body) : body;
                }
                if (name == "substring" && isStringSubject(subj)) {
                    // The haxe typer passes a synthesized null for an
                    // omitted ?endIndex; the platform one-argument
                    // overload carries the suffix call.
                    final endOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    final s = receiverText(subj);
                    if (types.resident) {
                        // The resident subject is already the unit array; the
                        // clamping mirrors substringUnits: a negative bound
                        // reads 0, a bound past the end clamps to the count,
                        // and a start past the end swaps (String.substring).
                        final from = "Int(" + expr(args[0]) + ")";
                        // The clamp is written with min/max ternaries: a literal bound such as
                        // substring(1) or substring(0, 3) makes each guard
                        // statically false and swiftc reports "will never be
                        // executed" for every emitted slice. The ternary form
                        // folds to the same value with no unreachable branch and
                        // matches the Array.slice lowering above.
                        if (endOmitted) {
                            return "({ () -> [UInt16] in let _a = " + s + "; let _n = _a.count; let _f = " + from + "; let _s = _f < 0 ? 0 : Swift.min(_f, _n); return Array(_a[_s..<_n]) }())";
                        }
                        final to = "Int(" + expr(args[1]) + ")";
                        return "({ () -> [UInt16] in let _a = " + s + "; let _n = _a.count; let _f = " + from + "; let _s = _f < 0 ? 0 : _f; let _t = " + to + "; let _e = _t < 0 ? 0 : _t; let _lo = _e < _s ? _e : _s; let _hi = _e < _s ? _s : _e; return Array(_a[Swift.min(_lo, _n)..<Swift.min(_hi, _n)]) }())";
                    }
                    if (endOmitted) {
                        // dropFirst counts Characters. The suffix cut uses UTF-16
                        // units through the unit view.
                        return "String(decoding: " + s + ".utf16.dropFirst(Int(Swift.max(0, " + expr(args[0]) + "))), as: UTF16.self)";
                    }
                    return "substringUnits(" + s + ", " + expr(args[0]) + ", " + expr(args[1]) + ")";
                }
                if (name == "substr" && isStringSubject(subj)) {
                    // The haxe typer passes a synthesized null for an
                    // omitted ?len; the runtime helper carries the
                    // from-the-end reading of a negative pos and the
                    // empty string for a negative len.
                    final lenOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    final s = receiverText(subj);
                    final lenText = lenOmitted ? "nil" : expr(args[1]);
                    if (types.resident) {
                        // The resident subject is the unit array.
                        return "substrUnitsArray(" + s + ", " + expr(args[0]) + ", " + lenText + ")";
                    }
                    return "substrUnits(" + s + ", " + expr(args[0]) + ", " + lenText + ")";
                }
                if (name == "charAt" && isStringSubject(subj)) {
                    // Haxe charAt reads one UTF-16 code unit and yields the
                    // empty string outside the subject. The Character view
                    // walk costs the index on every read and traps past the
                    // end, so the unit slice carries the read instead and the
                    // index binds once. (StringCharAtUnit)
                    final s = receiverText(subj);
                    if (types.resident) {
                        // The resident subject is the unit array.
                        return "({ () -> [UInt16] in let _i: Int32 = " + narrowedText(args[0]) + "; return substrUnitsArray(" + s + ", _i, 1) }())";
                    }
                    return "({ () -> String in let _i: Int32 = " + narrowedText(args[0]) + "; return substringUnits(" + s + ", _i, _i &+ 1) }())";
                }
                if (name == "charCodeAt" && isStringSubject(subj)) {
                    // charCodeAt yields Null<Int>: the [UInt16] read must
                    // bounds-check and wrap as Int32? so the surrounding
                    // optional handling (force-unwrap or pass-through) types,
                    // matching the native unitAtOptional Optional shape.
                    final code = types.resident
                        ? "({ () -> Int32? in let _i: Int32 = " + narrowedText(args[0]) + "; let _u = " + receiverText(subj) + "; return (_i >= 0 && _i < Int32(_u.count)) ? Int32(_u[Int(_i)]) : nil }())"
                        : "unitAtOptional(" + receiverText(subj) + ", " + expr(args[0]) + ")";
                    final optional = switch (Context.follow(fn.t)) {
                        case TFun(_, ret): isNullLeafType(ret);
                        case _: false;
                    };
                    return optional ? code : code + "!";
                }
                return receiverText(subj) + "." + SwiftNameEscape.escape(name) + "(" + rendered + ")";
            case TField(_, FEnum(en, ef)):
                final enumDef = en.get();
                if (SwiftType.isStdResultEnum(enumDef)) {
                    imports.runtime("BoringResult");
                    return "BoringResult." + (ef.name == "Ok" ? "ok" : "err") + "(" + rendered + ")";
                }
                return enumConstruct(enumDef.name, ef, args);
            case TConst(TSuper):
                // The exception base initializes through its message; a
                // deeper exception subclass calls its parent class's own
                // init, whose parameters carry no label.
                if (currentClass != null && SwiftDecl.exceptionDepth(currentClass) >= 2) {
                    if (args.length == 0) {
                        return "super.init()";
                    }
                    return "super.init(" + rendered + ")";
                }
                if (args.length == 0) {
                    return "super.init(message: \"\")";
                }
                if (args.length == 1) {
                    return types.resident ? "super.init(message: String(decoding: " + rendered + ", as: UTF16.self))" : "super.init(message: " + rendered + ")";
                }
                return types.resident ? "super.init(message: String(decoding: " + expr(args[0]) + ", as: UTF16.self), cause: " + expr(args[1]) + ")" : "super.init(message: " + expr(args[0]) + ", cause: " + expr(args[1]) + ")";
            case _:
                return expr(fn) + "(" + rendered + ")";
        }
    }

    /**
        std.UStringRT and std.Graphemes call sites: string arguments
        convert once into the resident unit array and string results
        decode back, the resident ABI of docs/specs/features/07-numeric-tower.md.
    **/
    function residentCall(resident:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        imports.runtime(resident);
        final fName = switch (fn.expr) {
            case TField(_, FStatic(_, cf)): cf.get().name;
            case _: "";
        };
        final converted = [
            for (a in args)
                isStringSubject(a) && !types.resident ? unitArrayText(a) : expr(a)
        ];
        final callText = resident + "." + fName + "(" + converted.join(", ") + ")";
        return switch (Context.follow(fn.t)) {
            case TFun(_, ret): wrapResidentStringResult(callText, ret);
            case _: callText;
        };
    }

    /**
        String results decode once at the boundary; optionals and string
        arrays decode element-wise through map. `Context.follow` is off
        here: it would unwrap Null<T> to T and lose the optionality.
    **/
    function wrapResidentStringResult(callText:String, ret:Type):String {
        return switch (ret) {
            case TAbstract(a, params) if (a.get().name == "Null" && !types.resident):
                switch (params[0]) {
                    case TInst(c, _) if (c.get().name == "String"):
                        callText + ".map { String(decoding: $0, as: UTF16.self) }";
                    case _:
                        callText;
                }
            case TInst(c, _) if (c.get().name == "String" && !types.resident):
                "String(decoding: " + callText + ", as: UTF16.self)";
            case TInst(c, params) if (c.get().name == "Array" && !types.resident):
                switch (params[0]) {
                    case TInst(inner, _) if (inner.get().name == "String"):
                        callText + ".map { String(decoding: $0, as: UTF16.self) }";
                    case _:
                        callText;
                }
            case TLazy(f):
                wrapResidentStringResult(callText, f());
            case _:
                callText;
        };
    }

    /**
        stdlib/17 platform modules: a std.Env or std.Fs static call lowers
        to a call on the file-scope host helper of the calling file. The
        helper carries the #if canImport arms, and the file imports the
        host modules (and SystemPackage for std.Fs) through its own
        header. Env helpers take the key and value strings; Fs helpers
        take the path and payload strings in declaration order.
    **/
    function platformModuleCall(module:String, fName:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        final short = module.indexOf(".") >= 0 ? module.substr(module.lastIndexOf(".") + 1) : module;
        final key = short + "." + fName;
        if (SwiftHostEdges.source(key) == null) {
            return fail(fn, module + "." + fName + " has no Swift lowering");
        }
        imports.hostEdge(key);
        if (SwiftHostEdges.needsSystemPackage(key))
            imports.systemPackage();
        // The raise of the throwing Fs helpers is std.FsException (the
        // stdlib/17 identity), a BoringException subclass resident in
        // Runtime.swift; marking the runtime used keeps that file emitted.
        // The kind-mapping helper is emitted once per file that uses any
        // throwing Fs key.
        if (SwiftHostEdges.throws(key)) {
            imports.runtime("BoringException");
            imports.hostEdge("Fs.error");
        }
        final helper = SwiftHostEdges.helperName(key);
        // The helper parameters are plain Strings; an optional argument
        // (a null-checked Null<String>) force-unwraps at the boundary
        // exactly like any other non-optional call parameter.
        final callArgs = argTexts(fn, args).join(", ");
        final text = helper + "(" + callArgs + ")";
        // The Fs.readDir helper returns a bare Swift array while the
        // Haxe call's result is a Haxe Array, which lowers to
        // BoringArray; the boundary wraps the helper call in that
        // container so a let slot's declared type accepts it.
        // (FsReadDirContainer)
        final ret = switch (Context.follow(fn.t)) {
            case TFun(_, r): r;
            case _: null;
        };
        if (ret != null && SwiftType.isStdResultType(ret) && SwiftHostEdges.throws(key)) {
            if (suppressHostEdgeCapture)
                return key == "Fs.readDir" ? arrayRuntimeText(SwiftRuntime.ARRAY_CLASS + "(" + text + ")") : text;
            imports.runtime("BoringResult");
            final inner = key == "Fs.readDir" ? arrayRuntimeText(SwiftRuntime.ARRAY_CLASS + "(" + text + ")") : text;
            return "(captureResult { return try " + inner + " } as " + types.of(ret) + ")";
        }
        if (ret != null && arrayElementType(ret) != null) {
            return arrayRuntimeText(SwiftRuntime.ARRAY_CLASS + "(" + text + ")");
        }
        return text;
    }

    /**
        Cursor primitives of the resident UString walk, inlined per call
        against the unit array: end is the unit count, codeAt is an
        integer subscript, advance adds the surrogate-pair width, and
        fromCodePoint encodes the scalar (an out-of-domain argument
        yields the NUL replacement, matching the Rust implementation).
        Business code never reaches these; it calls std.UString.
    **/
    function ustringPlatformCall(fName:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        if (!imports.selfResident) {
            Context.error("std.UStringPlatform is a resident runtime primitive; business code calls std.UString", fn.pos);
        }
        switch (fName) {
            case "end":
                return "Int32(" + expr(args[0]) + ".count)";
            case "codeAt":
                // A supplementary scalar is returned as one combined code point.
                return "unitCodePoint(" + expr(args[0]) + ", " + expr(args[1]) + ")";
            case "advance":
                final s = expr(args[0]);
                final i = expr(args[1]);
                // The width literal names Int32; a bare literal would
                // infer Int and mix with the Int32 cursor.
                return "(" + i + " + Int32(unitCodePoint(" + s + ", " + i + ") > 0xFFFF ? 2 : 1))";
            case "substringBetween":
                return "Array(" + expr(args[0]) + "[Int(" + expr(args[1]) + ")..<Int(" + expr(args[2]) + ")])";
            case "fromCodePoint":
                final cp = expr(args[0]);
                return "((" + cp + " >= 0 && " + cp + " <= 1114111 && !(" + cp + " >= 55296 && " + cp + " <= 57343)) ? (" + cp
                    + " > 65535 ? [UInt16(55296 + ((" + cp + " - 65536) >> 10)), UInt16(56320 + (" + cp + " & 1023))] : [UInt16(" + cp + ")])"
                    + " : [UInt16(0)])";
            case _:
                return fail(fn, "UStringPlatform." + fName + " has no Swift lowering");
        }
    }

    /**
        Host edges of the resident runtime.TestCore, inlined per call:
        raising is a throw of the host failure type, the running test id
        lives in the Test host of this same test entry, and plain numbers
        render through String. Business code never reaches these; it
        calls test extern.
    **/
    function testPlatformCall(fName:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        if (!imports.selfResident) {
            Context.error("test platform extern is a resident runtime primitive; business code calls test extern", fn.pos);
        }
        switch (fName) {
            case "raise":
                imports.runtimeTest("TestFailure");
                return "throw TestFailure(message: " + expr(args[0]) + ")";
            case "currentTestId":
                imports.runtimeTest("Test");
                return "Test.currentTestIdState()";
            case "intToString":
                return "Array(String(" + expr(args[0]) + ").utf16)";
            case "floatToString":
                return "Array(String(" + expr(args[0]) + ").utf16)";
            case _:
                return fail(fn, "TestPlatform." + fName + " has no Swift lowering");
        }
    }

    /**
        test extern assertions: scalars route to the TestCore checks with
        the message converted once; composite values route to the
        generated assertion of their tag (features/19).
    **/
    function testCall(fName:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        imports.runtimeTest("TestCore");
        switch (fName) {
            case "ok":
                return "TestCore.ok(" + expr(args[0]) + ", " + testMessageUnits(args, 1) + ")";
            case "fail":
                return "TestCore.fail(" + testMessageUnits(args, 0) + ")";
            case "equals":
                // The assertion type comes from the actual value: the
                // expected side may be the bare null literal, and
                // following it would unwrap the optionality the route
                // needs to see.
                final t = equalsAssertType(args);
                final message = testMessageUnits(args, 2);
                if (SwiftTestTypes.isScalarRoute(t)) {
                    return switch (t) {
                        case TAbstract(a, _) if (a.get().name == "Int"): "TestCore.equalsInt("
                            + expr(args[0])
                            + ", "
                            + expr(args[1])
                            + ", "
                            + message
                            + ")";
                        case TAbstract(a, _) if (a.get().name == "Float"): "TestCore.equalsFloat("
                            + expr(args[0])
                            + ", "
                            + expr(args[1])
                            + ", "
                            + message
                            + ")";
                        case TAbstract(a, _) if (a.get().name == "Bool"): "TestCore.equalsBool("
                            + expr(args[0])
                            + ", "
                            + expr(args[1])
                            + ", "
                            + message
                            + ")";
                        case TInst(c, _) if (c.get().name == "String"):
                            "TestCore.equalsString("
                            + unitArrayText(args[0])
                            + ", "
                            + unitArrayText(args[1])
                            + ", "
                            + message
                            + ")";
                        case _: fail(fn, "test assertion type has no Swift lowering");
                    };
                }
                final tag = SwiftTestTypes.register(t);
                return "assertEquals" + tag + "(" + expr(args[0]) + ", " + expr(args[1]) + ", " + message + ")";
            case _:
                return fail(fn, "test extern." + fName + " has no Swift lowering");
        }
    }

    /**
        The type a Test.equals assertion compares: the actual value's own
        type, unfollowed so Null wrappers keep their optionality. The
        expected side is the fallback when the actual carries no type.
    **/
    function equalsAssertType(args:Array<TypedExpr>):Type {
        if (args.length > 1 && args[1].t != null) {
            return args[1].t;
        }
        return args[0].t;
    }

    /** The message argument as the resident unit array; null renders empty. */
    function testMessageUnits(args:Array<TypedExpr>, index:Int):String {
        if (args.length <= index) {
            return "[]";
        }
        final m = args[index];
        switch (stripWrap(m).expr) {
            case TConst(TNull):
                return "[]";
            case _:
        }
        return switch (Context.follow(m.t)) {
            case TAbstract(a, _) if (a.get().name == "Null"): types.resident ? "(" + expr(m) + " ?? [])" : "Array((" + expr(m) + " ?? \"\").utf16)";
            case _: types.resident ? expr(m) : unitArrayText(m);
        };
    }

    /**
        The unit-array conversion of one string expression: postfix
        subjects bind `.utf16` directly, infix forms (a concatenation, a
        ternary) take parentheses first or the view would attach to the
        last operand alone.
    **/
    function unitArrayText(a:TypedExpr):String {
        final text = expr(a);
        if (types.resident)
            return text;
        return switch (stripWrap(a).expr) {
            case TBinop(_, _, _) | TIf(_, _, _): "Array((" + text + ").utf16)";
            case _: "Array(" + text + ".utf16)";
        };
    }

    /**
        The one pipeline call the expander leaves in place: sorting by a
        key function. The comparator closure binds the key expressions
        under the expander's parameter names; string keys compare through
        the unit-order helper because the native operators order by
        canonical equivalence (stdlib/07).
    **/
    function sortedByCall(args:Array<TypedExpr>, fn:TypedExpr):String {
        final receiver = args[0];
        final lambda = args[1];
        final func = unwrapLambda(lambda);
        if (func != null && func.args.length == 1) {
            final paramVar = func.args[0].v;
            final bodyExpr = lambdaBody(func.expr);
            subst.set(paramVar.id, "_a");
            final keyA = expr(bodyExpr);
            subst.set(paramVar.id, "_b");
            final keyB = expr(bodyExpr);
            subst.remove(paramVar.id);
            final comparator = isStringLeafType(bodyExpr.t) ? "compareUnitOrder(" + keyA + ", " + keyB + ") < 0" : keyA + " < " + keyB;
            return expr(receiver) + ".sorted { _a, _b in " + comparator + " }";
        }
        return fail(fn, "sortedBy requires a single-parameter key function");
    }

    /**
        std.Functional.sumOfFloat survived pipeline expansion (an open
        receiver or a side-effecting body): lower onto a reduce over the
        float domain the Haxe signature names.
    **/
    function sumOfFloatCall(args:Array<TypedExpr>, fn:TypedExpr):String {
        if (args.length == 2) {
            final func = unwrapLambda(args[1]);
            if (func != null && func.args.length == 1) {
                final param = func.args[0].v;
                final body = lambdaBody(func.expr);
                subst.set(param.id, "_v");
                final value = expr(body);
                subst.remove(param.id);
                final zero = FloatPrecision.isF32() ? "Float(0)" : "Double(0)";
                return expr(args[0]) + ".reduce(" + zero + ") { _acc, _v in _acc + (" + value + ") }";
            }
        }
        return fail(fn, "sumOfFloat requires a single-argument key function");
    }

    /** The Int-domain twin of sumOfFloat. **/
    function sumOfIntCall(args:Array<TypedExpr>, fn:TypedExpr):String {
        if (args.length == 2) {
            final func = unwrapLambda(args[1]);
            if (func != null && func.args.length == 1) {
                final param = func.args[0].v;
                final body = lambdaBody(func.expr);
                subst.set(param.id, "_v");
                final value = expr(body);
                subst.remove(param.id);
                return expr(args[0]) + ".reduce(Int32(0)) { _acc, _v in _acc + (" + value + ") }";
            }
        }
        return fail(fn, "sumOfInt requires a single-argument key function");
    }

    /** The key type argument of a sorted builder factory call. */
    function kTypeOf(fn:TypedExpr):Null<Type> {
        return PolicyQueries.kTypeOf(fn);
    }

    /** The value type argument of a sorted map builder factory call. */
    function vTypeOf(fn:TypedExpr):Null<Type> {
        return PolicyQueries.vTypeOf(fn);
    }

    /**
        The comparator a sorted builder binds at creation, per key domain
        (stdlib/07): integers take the resident comparator, strings take
        the unit-order helper of the runtime prelude (business keys stay
        native String), structures take the per-type generated
        comparison.
    **/
    function sortedComparator(kType:Null<Type>, pos:haxe.macro.Expr.Position):String {
        if (kType == null) {
            Context.error("sorted builder requires an explicit key type", pos);
        }
        return switch (SwiftType.classifyKey(kType, pos)) {
            case IntKey:
                imports.runtime("SortedTable");
                "SortedTable.compareInts";
            case StringKey:
                imports.runtime("compareUnitOrder");
                "compareUnitOrder";
            case StructKey(def, _):
                final cmpName = "compare" + def.name;
                imports.value(def.module, cmpName);
                cmpName;
            case DataClassKey(cls, _):
                final record:Null<SourceRecordNode> = switch (SourceComparisonAnalysis.analyzeShape(kType)) {
                    case RecordShape(record): record;
                    case _: null;
                };
                final selectedArguments = record == null ? [for (parameter in cls.params) parameter.t] : record.arguments;
                final declaration = record == null ? SourceComparisonAnalysis.declarationReference(cls) : record.declarationRef;
                final cmpName = switch (SwiftComparisonPlan.select(declaration, selectedArguments, SortedKey)) {
                    case SwiftComparisonPlanReady(plan): plan.name;
                    case SwiftComparisonPlanFailed(path, reason, _):
                        Context.error("Swift sorted key comparison plan failed at " + path + ": " + reason, pos);
                        "compare" + cls.name;
                    case SwiftComparisonPlanUnresolved(path, reason):
                        Context.error("Swift sorted key comparison analysis incomplete at " + path + ": " + reason, pos);
                        "compare" + cls.name;
                };
                imports.value(cls.module, cmpName);
                final schema = switch (SwiftComparisonPlan.selectSchema(declaration, SortedKey)) {
                    case SwiftComparisonPlanReady(plan): plan;
                    case _: null;
                };
                final evidence = schema == null ? [] : [for (index in schema.requiredArguments)
                    "compareArgument" + index + ": " + comparisonWitness(selectedArguments[index], pos)];
                evidence.length == 0 ? cmpName : "{ lhs, rhs in " + cmpName + "(lhs, rhs, " + evidence.join(", ") + ") }";
            case EnumKey(en):
                imports.value(en.module, "compare" + en.name);
                "compare" + en.name;
        };
    }

    function comparisonWitness(type:Type, pos:haxe.macro.Expr.Position):String {
        final facts = SourceContainerAnalysis.analyze(type);
        return switch (facts.wrapper) {
            case ExplicitOuterNull(inner):
                final child = comparisonWitness(inner, pos);
                "{ lhs, rhs in if lhs == nil && rhs != nil { return -1 }; if lhs != nil && rhs == nil { return 1 }; if let l = lhs, let r = rhs { return " + child + "(l, r) }; return 0 }";
            case WrapperUnresolved(_): Context.error("Swift comparator evidence requires a resolved generic argument", pos); "";
            case NoExplicitWrapper: switch (facts.face) {
                case ReadOnlyArrayFace(element):
                    final child = comparisonWitness(element, pos);
                    "{ lhs, rhs in var i = 0; while i < lhs.count && i < rhs.count { let c = " + child + "(lhs[i], rhs[i]); if c != 0 { return c }; i += 1 }; if lhs.count < rhs.count { return -1 }; if lhs.count > rhs.count { return 1 }; return 0 }";
                case SortedMapFace(key, value):
                    final keyWitness = comparisonWitness(key, pos);
                    final valueWitness = comparisonWitness(value, pos);
                    "{ lhs, rhs in if lhs.size() < rhs.size() { return -1 }; if lhs.size() > rhs.size() { return 1 }; var i: Int32 = 0; while i < lhs.size() { let c = " + keyWitness + "(lhs.keyAt(i), rhs.keyAt(i)); if c != 0 { return c }; let d = " + valueWitness + "(lhs.valueAt(i), rhs.valueAt(i)); if d != 0 { return d }; i += 1 }; return 0 }";
                case SortedSetFace(element):
                    final child = comparisonWitness(element, pos);
                    "{ lhs, rhs in if lhs.size() < rhs.size() { return -1 }; if lhs.size() > rhs.size() { return 1 }; var i: Int32 = 0; while i < lhs.size() { let c = " + child + "(lhs.at(i), rhs.at(i)); if c != 0 { return c }; i += 1 }; return 0 }";
                case MutableArray(_): Context.error("mutable arrays cannot supply sorted-key comparison evidence", pos); "";
                case UnresolvedSource(_): Context.error("Swift comparator evidence requires a resolved generic argument", pos); "";
                case OtherSourceType: switch (facts.resolvedType) {
                    case TAbstract(reference, _):
                        final abs = reference.get();
                        if (abs.name == "Int" && abs.module == "StdTypes") {
                            imports.runtime("SortedTable"); "SortedTable.compareInts";
                        } else if (abs.name == "Float" || abs.name == "Bool") {
                            Context.error("generic sorted-key evidence does not support " + abs.name, pos); "";
                        } else Context.error("generic sorted-key evidence has no Swift operation", pos);
                    case TInst(reference, arguments):
                        final cls = reference.get();
                        if (cls.name == "String" && cls.pack.length == 0) {
                            imports.runtime("compareUnitOrder"); "compareUnitOrder";
                        } else if (cls.meta.has(":dataClass")) {
                            final plan = switch (SwiftComparisonPlan.select(reference, arguments, SortedKey)) {
                                case SwiftComparisonPlanReady(selected): selected;
                                case SwiftComparisonPlanFailed(path, reason, _): Context.error("Swift comparator witness failed at " + path + ": " + reason, pos); null;
                                case SwiftComparisonPlanUnresolved(path, reason): Context.error("Swift comparator witness is incomplete at " + path + ": " + reason, pos); null;
                            };
                            final schema = switch (SwiftComparisonPlan.selectSchema(reference, SortedKey)) {
                                case SwiftComparisonPlanReady(selected): selected;
                                case _: null;
                            };
                            if (plan == null) "" else {
                                imports.value(cls.module, plan.name);
                                final evidence = schema == null ? [] : [for (index in schema.requiredArguments)
                                    "compareArgument" + index + ": " + comparisonWitness(arguments[index], pos)];
                                "{ lhs, rhs in " + plan.name + "(lhs, rhs" + (evidence.length == 0 ? "" : ", " + evidence.join(", ")) + ") }";
                            }
                        } else Context.error("generic sorted-key evidence has no Swift operation", pos);
                    case TEnum(reference, _):
                        imports.value(reference.get().module, "compare" + reference.get().name);
                        "compare" + reference.get().name;
                    case _: Context.error("generic sorted-key evidence has no Swift operation", pos); "";
                }
            }
        };
    }

    /** stdlib/04 ConstantAsciiFold: writeAscii of a width-4 or width-2 ASCII constant packs into one word write. */
    function constantAsciiFold(subj:TypedExpr, name:String, args:Array<TypedExpr>):Null<String> {
        final folded = ExpressionPredicates.asciiFoldWord(name, args);
        if (folded == null) {
            return null;
        }
        return ExpressionPredicates.asciiFoldCallText(expr(subj), folded);
    }

    /** A variant construct renders fully qualified; labels carry the payload names. */
    function enumConstruct(enumName:String, ef:EnumField, args:Array<TypedExpr>):String {
        final paramTypes:Array<Null<Type>> = switch (Context.follow(ef.type)) {
            case TFun(fargs, _): [for (a in fargs) a.t];
            case _: [for (_ in args) null];
        };
        final parts = [
            for (i in 0...args.length) {
                final a = args[i];
                final pt = i < paramTypes.length ? paramTypes[i] : null;
                pt != null
            && StaticFieldHelper.isReadOnlyArrayType(pt) ? arrayBoundaryText(a,
                pt) : pt != null && !isNullLeafType(pt) && swiftPresence(a) != Present ? expr(a) + "!" : expr(a);
            }
        ];
        final names = payloadNames(ef);
        final labeled = [];
        for (i in 0...parts.length) {
            final pname = i < names.length ? names[i] : "v" + i;
            labeled.push(pname + ": " + parts[i]);
        }
        return labeled.length == 0 ? enumName + "." + SwiftDecl.lowerFirst(ef.name) : enumName
            + "."
            + SwiftDecl.lowerFirst(ef.name)
            + "("
            + labeled.join(", ")
            + ")";
    }

    function callArgTexts(fn:TypedExpr, args:Array<TypedExpr>):Array<String> {
        final base = argTexts(fn, args);
        final target = switch (fn.expr) {
            case TField(_, FInstance(c, _, cf)) | TField(_, FStatic(c, cf)): {c: c.get(), n: cf.get().name, t: cf.get().type};
            default: null;
        };
        final ps = target == null ? [] : switch (Context.follow(target.t)) {
            case TFun(v, _): [for (x in v) x.t];
            case _: [];
        };
        final names = target == null ? [] : switch (Context.follow(target.t)) {
            case TFun(v, _): [for (x in v) x.name];
            case _: [];
        };
        final render = () -> [
            for (i in 0...args.length) {
                final p = i < ps.length ? ps[i] : null;
                final d = target == null ? null : DefaultArgExpander.defaultAt(target.c, target.n, i);
                if (p != null && SwiftType.isStdResultType(p) && isDirectResultCall(args[i])) {
                    imports.runtime("BoringResult");
                    "captureResult { return try " + expr(stripResultCasts(args[i])) + " }";
                } else if (p != null && StaticFieldHelper.isReadOnlyArrayType(p)) {
                    if (d != null && isNullLiteral(args[i]))
                        defaultArgText(d, p);
                    else {
                        final prepared = lowerArrayBoundary(args[i], p, null, (d != null && isNullLeafType(args[i].t)) ? true : null, Argument(""));
                        if (d != null && isNullLeafType(args[i].t) && prepared.optionality == SwiftArrayOptionality.OptionalOperand)
                            "("
                            + prepared.text
                            + " ?? "
                            + defaultArgText(d, p)
                            + ")";
                        else
                            prepared.text;
                    }
                } else if (d != null && p != null && isNullLiteral(args[i])) {
                    defaultArgText(d, p);
                } else if (d != null
                    && p != null
                    && swiftPresence(args[i]) != Present) {
                    "(" + expr(args[i]) + " ?? " + defaultArgText(d, p) + ")";
                } else {
                    base[i];
                }
            }
        ];
        final firstPass = render();
        final substitutions = callParameterSubstitutions(target, names, args, firstPass);
        if (substitutions == null) {
            return firstPass;
        }
        // The second pass renders with the parameter map bound, so a
        // materialized default that reads an earlier parameter resolves
        // against the argument this call passes for it and never the
        // bare parameter name, which is not in scope at the call site.
        // (OmittedDefaultReads)
        final saved = callParameterValues;
        callParameterValues = substitutions;
        final secondPass = render();
        callParameterValues = saved;
        return secondPass;
    }

    /**
        Rendered call-site text per callee parameter name, or null when
        the call needs no substitution. Only a registered coalescing
        default that reads a parameter of its own function needs the
        map; every other call keeps the single pass. (OmittedDefaultReads)
    **/
    function callParameterSubstitutions(target:Null<{c:ClassType, n:String, t:Type}>, names:Array<String>, args:Array<TypedExpr>,
            rendered:Array<String>):Null<Map<String, String>> {
        if (target == null) {
            return null;
        }
        var readsParameter = false;
        for (i in 0...args.length) {
            if (DefaultArgExpander.coalescingDefaultReadsParameter(target.c, target.n, i)) {
                readsParameter = true;
                break;
            }
        }
        if (!readsParameter) {
            return null;
        }
        final map:Map<String, String> = [];
        for (i in 0...rendered.length) {
            final name = i < names.length ? names[i] : null;
            if (name != null && !map.exists(name)) {
                map.set(name, rendered[i]);
            }
        }
        return map;
    }

    /**
        A null-guard ternary whose both branches carry non-null types
        renders as a non-optional in Swift: both arms are plain values, so
        the call-site default merge after it would read as never used.
        (NonOptionalTernaryArgument)
    **/
    function ternaryNonNullBothArms(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TIf(_, t, f) if (f != null): !isNullLeafType(t.t) && !isNullLiteral(t) && !isNullLeafType(f.t) && !isNullLiteral(f);
            case _: false;
        }
    }

    function constructorArgTexts(cls:ClassType, args:Array<TypedExpr>):Array<String> {
        final ps = cls.constructor == null ? [] : switch (Context.follow(cls.constructor.get().type)) {
            case TFun(v, _): [for (x in v) x.t];
            case _: [];
        };
        final names = cls.constructor == null ? [] : switch (Context.follow(cls.constructor.get().type)) {
            case TFun(v, _): [for (x in v) x.name];
            case _: [];
        };
        final prior = constructorParameterValues;
        constructorParameterValues = [];
        final rendered:Array<String> = [];
        for (i in 0...args.length) {
            final p = i < ps.length ? ps[i] : null;
            final d = DefaultArgExpander.defaultAt(cls, "new", i);
            var text = if (p != null && StaticFieldHelper.isReadOnlyArrayType(p)) {
                if (d != null && isNullLiteral(args[i]))
                    defaultArgText(d, p);
                else {
                    final prepared = lowerArrayBoundary(args[i], p, null, (d != null && isNullLeafType(args[i].t)) ? true : null, Argument(""));
                    if (d != null && isNullLeafType(args[i].t) && prepared.optionality == SwiftArrayOptionality.OptionalOperand)
                        "("
                        + prepared.text
                        + " ?? "
                        + defaultArgText(d, p)
                        + ")"
                    else
                        prepared.text;
                }
            } else if (d != null && p != null && isNullLiteral(args[i])) {
                defaultArgText(d, p);
            } else if (d != null
                && p != null
                && swiftPresence(args[i]) != Present) {
                "(" + expr(args[i]) + " ?? " + defaultArgText(d, p) + ")";
            } else if (p != null && !isNullLeafType(p) && swiftPresence(args[i]) != Present) {
                expr(args[i]) + "!";
            } else {
                expr(args[i]);
            };
            // Haxe promotes an Int argument into a Float field without an
            // explicit cast; Swift needs the widening conversion.
            if (p != null && isIntType(emittedType(args[i])) && isFloatLeafType(p))
                text = intToFloatText(text);
            rendered.push(text);
            if (i < names.length)
                constructorParameterValues.set(names[i], text);
        }
        constructorParameterValues = prior;
        return rendered;
    }

    function isNullLiteral(e:TypedExpr):Bool
        return switch (stripWrap(e).expr) {
            case TConst(TNull): true;
            case _: false;
        };

    function defaultArgText(v:DefaultArgExpander.DefaultArgValue, t:Type):String
        return switch (v) {
            case VInt(x): isFloatLeafType(t) ? intToFloatText(Std.string(x)) : Std.string(x);
            case VFloat(x): x;
            case VString(x): quoteString(x);
            case VBool(x): x ? "true" : "false";
            case VNull: types.optionalNone(t);
            case VEnum(e, f): types.of(Type.TEnum(e, [])) + "." + SwiftDecl.lowerFirst(f.name);
            case VCoalescing(x): coalescingDefaultText(x, t);
        };

    /** Constructors whose Swift spelling carries the applied generic arguments. */
    function swiftInteropNew(e:TypedExpr, cls:ClassType, args:Array<TypedExpr>):Null<String> {
        if (cls.module != SwiftInterop.OUT_MODULE) {
            return null;
        }
        return types.of(e.t) + "(" + [for (a in args) expr(a)].join(", ") + ")";
    }

    function newExpr(c:Ref<ClassType>, params:Array<Type>, args:Array<TypedExpr>):String {
        final cls = c.get();
        final valueType = ValueTypeSupport.markedAbstractOfClass(cls);
        if (valueType != null) {
            // A value-type constructor is the abstract's `_new`; Haxe unifies
            // an Int argument with a Float representation, so widen it the
            // same way the `_new` call path does.
            final widened = constructorArgTexts(cls, args);
            return valueType.name + "(" + widened.join(", ") + ")";
        }
        final rendered = constructorArgTexts(cls, args).join(", ");
        final path = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
        if (path == "haxe.Exception") {
            imports.runtime("BoringException");
            if (args.length > 1) {
                return "BoringException(message: " + expr(args[0]) + ", cause: " + expr(args[1]) + ")";
            }
            return "BoringException(message: " + rendered + ")";
        }
        switch (path) {
            case "std.StringBuf" | "StringBuf":
                return "[UInt16]()";
            case "haxe.ds._Map.Map_Impl_":
                return "[:]";
            case "std.HashMap":
                return "[" + types.of(params[0]) + ": " + types.of(params[1]) + "]()";
            case "haxe.io.BytesBuffer":
                imports.runtime("BytesBuffer");
                return "BytesBuffer()";
            case "Array":
                return arrayRuntimeText(SwiftRuntime.ARRAY_CLASS + "<" + types.of(params[0]) + ">()");
            case _:
                imports.value(cls.module, cls.name);
                return cls.name + "(" + rendered + ")";
        }
    }

    function isMapType(t:Type):Bool {
        return PolicyQueries.isMapType(t);
    }

    /**
        MapSubscriptKeyDemand: a Swift dictionary subscript demands a plain
        key. Haxe flows a Null<Int> key into Map.get, Map.set, and Map.exists,
        and the null key traps at the lookup, so the key takes the same force
        unwrap a value position takes.
    **/
    /** The declared value type of a map receiver, or null when it is not a map. */
    function mapValueType(t:Type):Null<Type> {
        return switch (Context.follow(t)) {
            case TInst(def, params) if (def.get().module == "std.HashMap" && params.length == 2): params[1];
            case TInst(def, params) if (def.get().pack.join(".") == "haxe" && def.get().name == "IMap" && params.length == 2): params[1];
            case TInst(def, params) if (PolicyQueries.isMapImplementation(def.get()) && params.length == 2): params[1];
            case TType(def, params) if (def.get().pack.length == 0 && def.get().name == "Map" && params.length == 2): params[1];
            case TAbstract(def, params) if (def.get().pack.join(".") == "haxe.ds" && def.get().name == "Map" && params.length == 2): params[1];
            case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1): mapValueType(params[0]);
            case _: null;
        };
    }

    function mapKeyText(key:TypedExpr):String {
        return narrowedText(key);
    }

    function isMapImplementation(cls:ClassType):Bool {
        return PolicyQueries.isMapImplementation(cls);
    }

    function mapBackingReceiver(e:TypedExpr):Null<TypedExpr> {
        return PolicyQueries.mapBackingReceiver(e);
    }

    function isMapBackingType(t:Type):Bool {
        return PolicyQueries.isMapBackingType(t);
    }

    function mapAssignment(e:TypedExpr):Null<{receiver:TypedExpr, key:TypedExpr}> {
        return PolicyQueries.mapAssignment(e);
    }

    function isHasOwnPropertyValue(e:TypedExpr):Bool {
        return PolicyQueries.isHasOwnPropertyValue(e);
    }

    function mapHasOwnPropertyCall(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        if (args.length != 2)
            return null;
        return switch (stripWrap(fn).expr) {
            case TField(subject, FInstance(_, _, cf)) if (cf.get().name == "call" && isHasOwnPropertyValue(subject)):
                final receiver = mapBackingReceiver(args[0]);
                receiver == null ? null : expr(receiver)
                + "["
                + expr(args[1])
                + "] != nil";
            case _: null;
        };
    }

    /**
        The [UInt16] form of one append into a builder accumulator: a
        charAt read becomes a direct O(1) unit fetch; the O(n)
        native-String slice that substringUnits performs; a String value
        becomes its unit array; anything else renders through its Haxe
        string form first. (StringAccumulatorBuilder)
    **/
    function accumulatorAppendText(r:TypedExpr):String {
        switch (stripWrap(r).expr) {
            case TCall(fn, args):
                switch (stripWrap(fn).expr) {
                    case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "charAt" && isStringSubject(subj) && args.length == 1):
                        // Bounds-check to match charAt's empty-string result past
                        // either end: unitAt alone would yield code unit 0 (NUL),
                        // appending a stray U+0000 where the native String slice
                        // appends nothing. (StringAccumulatorBuilder)
                        final charSubj = receiverText(subj);
                        return "({ () -> [UInt16] in let _i: Int32 = " + narrowedText(args[0]) + "; return (_i >= 0 && _i < Int32(" + charSubj + ".utf16.count)) ? [UInt16(truncatingIfNeeded: unitAt(" + charSubj + ", _i))] : [] }())";
                    case _:
                }
            case _:
        }
        switch (stripWrap(r).expr) {
            case TLocal(v) if (stringAccumulators.exists(v.id)):
                return localName(v);
            case _:
        }
        if (isStringTyped(r)) {
            return unitArrayText(r);
        }
        return "Array(" + stdString(r, false) + ".utf16)";
    }

    function accumulatorLocal(e:TypedExpr):Null<TVar> {
        return switch (stripWrap(e).expr) {
            case TLocal(v) if (stringAccumulators.exists(v.id)): v;
            case _: null;
        };
    }

    function stringAccumulatorDeclLines(v:TVar, init:Null<TypedExpr>, depth:Int):Array<String> {
        final tryKw = (init != null && containsThrowingCall(init)) ? "try " : "";
        final initText = init == null ? "[]" : unitArrayText(init);
        return [indent(depth) + "var " + localName(v) + ": [UInt16] = " + tryKw + initText];
    }

    function assignTarget(e:TypedExpr):String {
        return AssignTargetPlan.assignTarget(e, (arr, idx) -> expr(arr) + "[Int(" + expr(idx) + ")]", e -> switch (e.expr) {
            case TField(_, FStatic(c, cf)): staticRef(c.get(), cf.get().name);
            case _: fail(e, "assignment target has no Swift lowering");
        }, (subj, kind, _) -> switch (kind) {
            case Instance(_, cf) | Anonymous(cf): expr(subj) + "." + SwiftNameEscape.escape(cf.get().name);
        }, v -> localName(v),
            (e, _) -> fail(e, "assignment target has no Swift lowering"));
    }

    /**
        A record literal renders as the memberwise initializer of its
        named struct, with the parts reordered to the declaration order
        the initializer takes. The typer leaves the literal's own type
        anonymous even where unification matched the typedef, so the
        struct resolves through the shape registry when the expression
        type carries no name.
    **/
    function objectLiteral(e:TypedExpr, fields:Array<{name:String, expr:TypedExpr}>):String {
        final def = resolveRecordDef(e.t);
        if (def == null) {
            return fail(e, "object literal must be typed by a named record typedef");
        }
        final byName = new Map<String, TypedExpr>();
        for (f in fields) {
            byName.set(f.name, f.expr);
        }
        final parts = [];
        for (name in recordFieldNames(def)) {
            final value = byName.get(name);
            if (value == null) {
                return fail(e, "record literal misses field " + name);
            }
            final fieldType = recordFieldType(def, name);
            var text:String;
            if (fieldType != null && SwiftType.isStdResultType(fieldType) && isDirectResultCall(value)) {
                imports.runtime("BoringResult");
                text = "captureResult { return try " + expr(stripResultCasts(value)) + " }";
            } else {
                text = fieldType != null
                    ? SwiftCoerce.coerce({ text: expr(value), storage: null, presence: swiftPresence(value) != Present ? MaybeAbsent : Present, errorDomain: null, unit: null, origin: null, pos: value.pos },
                        { type: fieldType, admitsAbsence: isNullLeafType(fieldType), role: Assignment(""), errorSlot: null })
                    : expr(value);
            }
            parts.push(name + ": " + text);
        }
        return def.name + "(" + parts.join(", ") + ")";
    }

    /** The named record behind a literal's type: direct when named, by shape when the typer kept it anonymous. */
    function resolveRecordDef(t:Null<Type>):Null<DefType> {
        if (t == null) {
            return null;
        }
        return switch (Context.follow(t)) {
            case TType(d, _): d.get();
            case TAnonymous(anon): resolveAnonymousRecordDef(anon);
            case TLazy(f): resolveRecordDef(f());
            case _: null;
        };
    }

    /**
        A literal's anonymous structure against the shape registry: the exact
        signature first, then the unification fallback that the Rust and
        Kotlin backends already use. The fallback only differs by the type
        the typer inferred for each field (e.g. a Null<String> literal field
        against the typedef's String); the field-name sets must still be
        equal and every field type must unify, and an ambiguous fit stays a
        miss.
    **/
    function resolveAnonymousRecordDef(anon:Ref<AnonType>):Null<DefType> {
        final def = SwiftDecl.structTypedefs.get(SwiftDecl.structureSignature(anon));
        if (def != null) {
            return def.get();
        }
        final unified = PolicyQueries.matchStructTypedefDefByUnification(anon, SwiftDecl.structTypedefs);
        return unified == null ? null : unified.get();
    }

    /** The record's field names in declaration order, alias chains followed. */
    function recordFieldNames(def:DefType):Array<String> {
        return switch (def.type) {
            case TAnonymous(anon):
                final fields = anon.get().fields.copy();
                fields.sort((a, b) -> Reflect.compare(Context.getPosInfos(a.pos).min, Context.getPosInfos(b.pos).min));
                [for (f in fields) f.name];
            case TType(inner, _): recordFieldNames(inner.get());
            case _:
                Context.error("record typedef must be a structure", def.pos);
                [];
        }
    }

    /** A record field's declared type, alias chains followed. */
    function recordFieldType(def:DefType, name:String):Null<Type> {
        return switch (def.type) {
            case TAnonymous(anon):
                final field = Lambda.find(anon.get().fields, f -> f.name == name);
                field == null ? null : field.type;
            case TType(inner, _): recordFieldType(inner.get(), name);
            case _: null;
        }
    }

    // ------------------------------------------------------------------
    // Try regions (features/06)
    // ------------------------------------------------------------------

    /**
        Try regions lower as native do/catch with typed catch patterns.
        A typed pattern never makes the statement exhaustive, so every
        region closes with a bare rethrow arm; the enclosing function
        carries `throws` for exactly the domains no pattern names. The
        pattern binds the error only when the handler reads it.
    **/
    function isTryRegion(e:TypedExpr):Bool {
        return PolicyQueries.isTryRegion(e);
    }

    function tryRegionParts(e:TypedExpr):Null<{body:TypedExpr, c:{v:TVar, expr:TypedExpr}}> {
        return PolicyQueries.tryRegionParts(e);
    }

    /** The emitted class name behind the catch pattern, with its reference registered. */
    function exceptionClassOf(c:{v:TVar, expr:TypedExpr}):Null<String> {
        return switch (Context.follow(c.v.t)) {
            case TInst(cls, _):
                imports.value(cls.get().module, cls.get().name);
                cls.get().name;
            case _: null;
        };
    }

    /** Whether the handler reads the caught variable. */
    function handlerBindsError(c:{v:TVar, expr:TypedExpr}):Bool {
        return mentionsLocal(c.expr, c.v);
    }

    /**
        Splits a region body or handler into its leading statements and its
        trailing value expression; control-flow tails carry no value. A
        trailing checked toString carries its own check statements ahead of
        the decoded value it produces.
    **/
    /**
        Whether a statement-position expression is a call whose result the
        source discards: the callee returns a non-Void value Swift would
        flag. Array push is the exception: it returns the new length in
        Haxe but lowers to the Void-returning append.
    **/
    function isDiscardedCall(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TNew(_, _, _): true;
            case TCall(fn, _):
                switch (stripWrap(fn).expr) {
                    case TField(_, fa) if (fieldName(fa) == "push"): false;
                    case _:
                        switch (Context.follow(fn.t)) {
                            case TFun(_, ret):
                                switch (Context.follow(ret)) {
                                    case TAbstract(a, _): a.get().name != "Void";
                                    case _: true;
                                }
                            case _: false;
                        }
                }
            case _: false;
        };
    }

    /**
        Whether a region arm's statement prefix throws before its value:
        everything after the throw is unreachable, so the trailing
        assignment or return never renders.
    **/
    function armPrefixThrows(e:TypedExpr):Bool {
        for (s in statementsOf(e)) {
            switch (s.expr) {
                case TThrow(_):
                    return true;
                case _:
            }
        }
        return false;
    }

    function blockValueLines(e:TypedExpr, depth:Int):{lines:Array<String>, value:Null<String>} {
        final parts = PolicyQueries.blockValueParts(e);
        final subj = parts.stringBufSubject;
        if (subj != null) {
            final lines = blockLines(parts.body, depth);
            final checks = stringBufToStringCheckLines(subj, depth);
            return {lines: lines.concat(checks), value: "String(decoding: " + expr(subj) + ", as: UTF16.self)"};
        }
        return {lines: blockLines(parts.body, depth), value: parts.value == null ? null : expr(parts.value)};
    }

    function catchHeaderLine(c:{v:TVar, expr:TypedExpr}, clsName:String, depth:Int):String {
        if (handlerBindsError(c)) {
            return indent(depth) + "} catch let " + localName(c.v) + " as " + clsName + " {";
        }
        return indent(depth) + "} catch is " + clsName + " {";
    }

    function catchFooterLines(depth:Int):Array<String> {
        return [
            indent(depth) + "} catch {",
            indent(depth + 1) + "throw error",
            indent(depth) + "}"
        ];
    }

    /** Statement-position region: the handler runs as a block. */
    function tryStatementLines(body:TypedExpr, c:{v:TVar, expr:TypedExpr}, depth:Int):Array<String> {
        final clsName = exceptionClassOf(c);
        if (clsName == null) {
            return fail(c.expr, "try region catch type is not an exception class");
        }
        final out = [indent(depth) + "do {"];
        for (l in blockLines(statementsOf(body), depth + 1))
            out.push(l);
        out.push(catchHeaderLine(c, clsName, depth));
        catchVars.set(c.v.id, true);
        final handler = blockLines(statementsOf(c.expr), depth + 1);
        catchVars.remove(c.v.id);
        for (l in handler)
            out.push(l);
        for (l in catchFooterLines(depth))
            out.push(l);
        return out;
    }

    /**
        Initializer-position region: definite initialization lets the
        binding hoist to a let with both arms assigning it.
    **/
    function tryBindingLines(v:TVar, region:TypedExpr, depth:Int):Array<String> {
        final parts = tryRegionParts(region);
        if (parts == null) {
            return fail(region, "not a try region");
        }
        final clsName = exceptionClassOf(parts.c);
        if (clsName == null) {
            return fail(parts.c.expr, "try region catch type is not an exception class");
        }
        final name = localName(v);
        final kw = mutated.exists(v.id) ? "var" : "let";
        final out = [indent(depth) + kw + " " + name + ": " + types.of(v.t), indent(depth) + "do {"];
        final body = blockValueLines(parts.body, depth + 1);
        if (body.value == null) {
            return fail(region, "try region body has no value");
        }
        for (l in body.lines)
            out.push(l);
        final bodyTry = containsThrowingCall(stripToValue(parts.body)) ? "try " : "";
        // The binding's declared type (v.t) is this route's actual destination
        // requirement; both arms convert against it.
        // (DestinationRequirementCarried)
        final bodyValueExpr = PolicyQueries.blockValueParts(parts.body).value;
        if (!armPrefixThrows(parts.body)) {
            out.push(indent(depth + 1) + name + " = " + bodyTry + destinationValueText(bodyValueExpr, v.t, body.value));
        }
        out.push(catchHeaderLine(parts.c, clsName, depth));
        catchVars.set(parts.c.v.id, true);
        final handler = blockValueLines(parts.c.expr, depth + 1);
        catchVars.remove(parts.c.v.id);
        if (handler.value == null) {
            return fail(parts.c.expr, "try region handler has no value");
        }
        for (l in handler.lines)
            out.push(l);
        final handlerTry = containsThrowingCall(stripToValue(parts.c.expr)) ? "try " : "";
        final handlerValueExpr = PolicyQueries.blockValueParts(parts.c.expr).value;
        if (!armPrefixThrows(parts.c.expr)) {
            out.push(indent(depth + 1) + name + " = " + handlerTry + destinationValueText(handlerValueExpr, v.t, handler.value));
        }
        for (l in catchFooterLines(depth))
            out.push(l);
        return out;
    }

    /** Return-position region: both arms return inside the native statement. */
    function tryReturnLines(region:TypedExpr, depth:Int):Array<String> {
        final parts = tryRegionParts(region);
        if (parts == null) {
            return fail(region, "not a try region");
        }
        final clsName = exceptionClassOf(parts.c);
        if (clsName == null) {
            return fail(parts.c.expr, "try region catch type is not an exception class");
        }
        final out = [indent(depth) + "do {"];
        final body = blockValueLines(parts.body, depth + 1);
        if (body.value == null) {
            return fail(region, "try region body has no value");
        }
        for (l in body.lines)
            out.push(l);
        final bodyTry = containsThrowingCall(stripToValue(parts.body)) ? "try " : "";
        // The return type being satisfied (currentReturnType) is this
        // route's actual destination requirement. (DestinationRequirementCarried)
        final bodyValueExpr = PolicyQueries.blockValueParts(parts.body).value;
        if (!armPrefixThrows(parts.body)) {
            out.push(indent(depth + 1) + "return " + bodyTry + destinationValueText(bodyValueExpr, currentReturnType, body.value));
        }
        out.push(catchHeaderLine(parts.c, clsName, depth));
        catchVars.set(parts.c.v.id, true);
        final handler = blockValueLines(parts.c.expr, depth + 1);
        catchVars.remove(parts.c.v.id);
        if (handler.value == null) {
            return fail(parts.c.expr, "try region handler has no value");
        }
        for (l in handler.lines)
            out.push(l);
        final handlerTry = containsThrowingCall(stripToValue(parts.c.expr)) ? "try " : "";
        final handlerValueExpr = PolicyQueries.blockValueParts(parts.c.expr).value;
        if (!armPrefixThrows(parts.c.expr)) {
            out.push(indent(depth + 1) + "return " + handlerTry + destinationValueText(handlerValueExpr, currentReturnType, handler.value));
        }
        for (l in catchFooterLines(depth))
            out.push(l);
        return out;
    }

    /**
        The trailing value expression of a region arm, wrapper-tolerant:
        the try marker resolution scans the value expression. It ignores
        statements around it.
    **/
    function stripToValue(e:TypedExpr):TypedExpr {
        final stmts = statementsOf(e);
        if (stmts.length == 0) {
            return e;
        }
        final last = stmts[stmts.length - 1];
        return switch (last.expr) {
            case TReturn(_) | TThrow(_) | TVar(_, _) | TIf(_, _, _) | TWhile(_, _, _) | TBlock(_) | TBreak | TContinue | TBinop(OpAssign, _, _) |
                TBinop(OpAssignOp(_), _, _): e;
            case _: last;
        }
    }

    // ------------------------------------------------------------------
    // String buffer checks (stdlib/08)
    // ------------------------------------------------------------------

    /**
        stdlib/08 string-buffer checks (Swift): every checked operation
        reads the trailing UTF-16 unit through the integer subscript, and
        the fault constructs the compiled std.UStringException with the
        UnpairedSurrogate variant. A throw is a statement here, so the
        checked operations lower at statement, binding, or return
        position only. An empty buffer holds no trailing unit; -1 fails
        every range check, as in the TS implementation's NaN tail read.
    **/
    function stringBufMutationParts(fn:TypedExpr):Null<{name:String, subj:TypedExpr}> {
        return PolicyQueries.stringBufMutationParts(fn);
    }

    function isStringBufToStringCall(e:TypedExpr):Bool {
        return PolicyQueries.isStringBufToStringCall(e);
    }

    function stringBufToStringSubject(call:TypedExpr):TypedExpr {
        return PolicyQueries.stringBufToStringSubject(call);
    }

    function freshTailName():String {
        stringBufTailCounter += 1;
        return PolicyQueries.freshTailName(stringBufTailCounter);
    }

    /** The trailing-unit read every check opens with. */
    function stringBufTailLines(subj:TypedExpr, depth:Int):{name:String, lines:Array<String>} {
        imports.value("std.UStringException", "UStringException");
        final name = freshTailName();
        final buf = expr(subj);
        return {
            name: name,
            lines: [
                indent(depth) + "let " + name + " = " + buf + ".count > 0 ? Int32(" + buf + "[" + buf + ".count - 1]) : -1"
            ]
        };
    }

    function stringBufFaultThrow(depth:Int, unit:String):String {
        // The generated exception class initializes positionally (the
        // memberwise labels of a struct do not exist for classes).
        return indent(depth) + "throw UStringException(UStringFault.unpairedSurrogate(unit: " + unit + "))";
    }

    function stringBufMutationLines(fn:TypedExpr, args:Array<TypedExpr>, depth:Int):Array<String> {
        final parts = stringBufMutationParts(fn);
        if (parts == null) {
            return [fail(fn, "not a string buffer mutation")];
        }
        final buf = expr(parts.subj);
        final tailRead = stringBufTailLines(parts.subj, depth);
        final lines = tailRead.lines;
        final tail = tailRead.name;
        final tryKw = containsThrowingCall(args[0]) ? "try " : "";
        if (parts.name == "add") {
            final partText = optionalExpr(args[0]);
            // `.utf16` binds tighter than a concatenation, so a joined
            // part keeps its own parentheses before the view is taken.
            final part = switch (stripWrap(args[0]).expr) {
                case TBinop(_, _, _): "(" + partText + ")";
                case _: partText;
            };
            // The added string starts with a trail unit or the held lead
            // stays paired: only the unpaired case faults. The added value
            // may itself throw, so the guard condition and the append carry
            // the try marker.
            lines.push(indent(depth) + "if " + tryKw + tail + " >= 55296 && " + tail + " <= 56319 && !(" + part + ".count > 0 && " + part
                + "[0] >= 56320 && " + part + "[0] <= 57343) {");
            lines.push(stringBufFaultThrow(depth + 1, tail));
            lines.push(indent(depth) + "}");
            lines.push(indent(depth) + buf + " += " + tryKw + part);
        } else {
            final u = optionalExpr(args[0]);
            lines.push(indent(depth) + "if " + tryKw + u + " >= 56320 && " + u + " <= 57343 {");
            lines.push(indent(depth + 1) + "if !(" + tail + " >= 55296 && " + tail + " <= 56319) {");
            lines.push(stringBufFaultThrow(depth + 2, tryKw + u));
            lines.push(indent(depth + 1) + "}");
            lines.push(indent(depth) + "} else if " + tail + " >= 55296 && " + tail + " <= 56319 {");
            lines.push(stringBufFaultThrow(depth + 1, tail));
            lines.push(indent(depth) + "}");
            lines.push(indent(depth) + buf + ".append(UInt16(bitPattern: Int16(truncatingIfNeeded: " + tryKw + u + ")))");
        }
        return lines;
    }

    function stringBufToStringCheckLines(subj:TypedExpr, depth:Int):Array<String> {
        final tailRead = stringBufTailLines(subj, depth);
        final lines = tailRead.lines;
        final tail = tailRead.name;
        lines.push(indent(depth) + "if " + tail + " >= 55296 && " + tail + " <= 56319 {");
        lines.push(stringBufFaultThrow(depth + 1, tail));
        lines.push(indent(depth) + "}");
        return lines;
    }

    function stringBufToStringBindingLines(v:TVar, call:TypedExpr, depth:Int):Array<String> {
        final subj = stringBufToStringSubject(call);
        final lines = stringBufToStringCheckLines(subj, depth);
        final kw = mutated.exists(v.id) ? "var" : "let";
        lines.push(indent(depth) + kw + " " + localName(v) + " = " + expr(subj));
        return lines;
    }

    function stringBufToStringReturnLines(call:TypedExpr, depth:Int):Array<String> {
        final subj = stringBufToStringSubject(call);
        final lines = stringBufToStringCheckLines(subj, depth);
        lines.push(indent(depth) + "return " + expr(subj));
        return lines;
    }

    /**
        Message accessor on a folded exception: the sealed class overrides
        `message` with a non-null String, so any read maps to the native
        property whether or not the value sits in a catch-variable position
        (features/06 message lowering). Returns the lowered text when the
        subject resolves to a folded exception subclass, else null.
    **/
    function foldedExceptionMessage(subj:TypedExpr, name:String):Null<String> {
        if (name != "message" && name != "get_message") {
            return null;
        }
        switch (Context.follow(subj.t)) {
            case TInst(c, _):
                final cls = c.get();
                if (!SwiftDecl.isException(cls) && !(cls.pack.join(".") == "haxe" && cls.name == "Exception")) {
                    return null;
                }
                return types.resident ? "Array(" + receiverText(stripCast(subj)) + ".message.utf16)" : receiverText(stripCast(subj)) + ".message";
            case _:
                return null;
        }
    }

    /**
        A previous read on a folded exception uses the Swift runtime's
        nullable cause link. Generated exception classes retain Haxe previous
        chaining (features/06 previous chaining).
    **/
    function foldedExceptionPrevious(subj:TypedExpr):Null<String> {
        switch (Context.follow(subj.t)) {
            case TInst(c, _):
                final cls = c.get();
                if (SwiftDecl.isException(cls) || (cls.pack.join(".") == "haxe" && cls.name == "Exception")) {
                    return expr(stripCast(subj)) + ".cause";
                }
                return null;
            case _:
                return null;
        }
    }

    // ------------------------------------------------------------------
    // Variant switches (stdlib/03)
    // ------------------------------------------------------------------

    /**
        A variant switch lowers as a switch statement over the cases of
        its Equatable enum. The arms extract payloads through pattern
        bindings; exhaustive cases need no default arm.
    **/
    function isSwitch(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TSwitch(_, _, _): true;
            case _: false;
        };
    }

    /** Whether an initializer is a bare class/enum reference. */
    function isTypeReference(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TTypeExpr(_): true;
            case _: false;
        };
    }

    function switchBindingLines(v:TVar, sw:TypedExpr, depth:Int):Array<String> {
        // The local being bound carries the destination requirement: render
        // the closure against the declared binding type.
        // (DestinationRequirementCarried)
        return [
            indent(depth) + (mutated.exists(v.id) ? "var " : "let ") + localName(v) + " = " + switchExpression(sw, v.t)
        ];
    }

    function switchStatement(sw:TypedExpr, depth:Int):Array<String> {
        // Statement-position arms are rendered as statements: a plain last
        // value statement keeps its bare statement form (its value is
        // discarded, as in the Haxe source), and an arm's explicit `return`
        // is preserved: it returns from the enclosing function. The
        // value-mode renderer's `return ` prefix must not be spliced out of
        // the line text: that splice dropped an explicit arm return and
        // turned it into an unused expression, so every choice fell through
        // to the function's trailing return (W1).
        return switchReturn(sw, depth, true, null, true);
    }

    function switchAssign(target:TypedExpr, sw:TypedExpr, depth:Int):Array<String> {
        // The assignment place's requirement (the target's type) is the actual
        // destination for every arm value; arms lower against it.
        // (DestinationRequirementCarried)
        final lines = switchReturn(sw, depth, true, target.t);
        final marker = indent(depth + 2) + "return ";
        for (i in 0...lines.length)
            if (StringTools.startsWith(lines[i], marker))
                lines[i] = indent(depth + 2) + assignTarget(target) + " = " + lines[i].substr(marker.length);
        return lines;
    }

    /**
        Expression-position variant switches use an immediately-invoked
        closure so the native switch remains in Swift's permitted return
        position. `destination` is the destination the caller carries:
        the declared binding type on the binding route, the callee parameter
        on the argument route. Callers in expression positions that carry no
        destination keep the switch's own AST type as the fallback.
        (DestinationRequirementCarried)
    **/
    function switchExpression(sw:TypedExpr, destination:Null<Type> = null):String {
        // The closure this emits declares `types.of(dest)` as its result; that
        // type is the arms' actual destination requirement. A return type the
        // backend cannot render (an uninstantiated generic parameter, Dynamic)
        // is not usable and falls back to the switch's own AST type.
        // (DestinationRequirementCarried)
        final usable = switch (destination) {
            case null: false;
            case t: switch (Context.follow(t)) {
                case TMono(_) | TDynamic(_): false;
                case _: true;
            };
        };
        final dest = usable ? destination : sw.t;
        final lines = switchReturn(sw, 1, true, dest);
        final isThrowing = containsThrowingCall(sw);
        final out = ["({ () " + (isThrowing ? "throws " : "") + "-> " + types.of(dest) + " in"];
        for (line in lines)
            out.push(line);
        out.push("})()");
        return out.join("\n");
    }

    function armValue(e:TypedExpr):String {
        // Expression-position arms may contain a block that introduces the
        // typer's hidden payload locals. Register the same substitutions used
        // by statement-position arms before rendering that block; otherwise
        // its forwarding local is emitted as an undeclared name such as _g.
        function prepare(stmts:Array<TypedExpr>) {
            for (s in stmts) {
                switch (s.expr) {
                    case TVar(v, init) if (init != null):
                        switch (stripWrap(init).expr) {
                            case TEnumParameter(_, ef, index):
                                subst.set(v.id, payloadBindingName(ef, index));
                            case TLocal(source) if (!mutated.exists(v.id) && subst.exists(source.id)):
                                subst.set(v.id, subst.get(source.id));
                            case _:
                        }
                    case _:
                }
                TypedExprTools.iter(s, function(child) {
                    switch (child.expr) {
                        case TVar(v, init) if (init != null):
                            switch (stripWrap(init).expr) {
                                case TEnumParameter(_, ef, index):
                                    subst.set(v.id, payloadBindingName(ef, index));
                                case TLocal(source) if (!mutated.exists(v.id) && subst.exists(source.id)):
                                    subst.set(v.id, subst.get(source.id));
                                case _:
                            }
                        case _:
                    }
                });
            }
        }
        prepare(statementsOf(e));
        final ss = statementsOf(e);
        return expr(ss[ss.length - 1]);
    }

    function switchReturn(sw:TypedExpr, depth:Int, reservedPayloadNames:Bool = false, destination:Null<Type> = null, statementArms:Bool = false):Array<String> {
        sw = stripWrap(sw);
        final switchParts = switch (sw.expr) {
            case TSwitch(subj, cases, def): {subj: subj, cases: cases, def: def};
            case _: return fail(sw, "not a switch");
        }
        final subj = stripWrap(switchParts.subj);
        final se = switch (subj.expr) {
            case TEnumIndex(inner): inner;
            case _: subj;
        }
        final isEnumSubject = switch (subj.expr) {
            case TEnumIndex(_): true;
            case _:
                switch (Context.follow(se.t)) {
                    case TEnum(_, _): true;
                    case _: false;
                }
        };
        if (!isEnumSubject) {
            final out = [indent(depth) + "switch " + expr(se) + " {"];
            for (c in switchParts.cases) {
                final labels = [for (v in c.values) expr(v)].join(", ");
                out.push(indent(depth + 1) + "case " + labels + ":");
                for (l in valueSwitchArmLines(c.expr, depth + 2, statementArms))
                    out.push(l);
            }
            if (switchParts.def != null) {
                out.push(indent(depth + 1) + "default:");
                for (l in valueSwitchArmLines(switchParts.def, depth + 2, statementArms))
                    out.push(l);
            } else if (statementArms) {
                out.push(indent(depth + 1) + "default:");
                out.push(indent(depth + 2) + "break");
            }
            out.push(indent(depth) + "}");
            return out;
        }
        final subjRendered = expr(se);
        final table = enumTable(se);
        final out = [indent(depth) + "switch " + subjRendered + " {"];
        final payloadPrefix = payloadScopeDepth == 0 ? "_p" : "_p" + payloadScopeDepth + "_";
        payloadScopeDepth += 1;
        for (c in switchParts.cases) {
            // A Haxe arm may list several patterns with `|`; each pattern
            // needs its own Swift label, and the body repeats under each
            // because Swift rejects one label list whose bindings differ.
            for (value in c.values) {
                final index = switch (value.expr) {
                    case TConst(TInt(v)): v;
                    case _:
                        payloadScopeDepth -= 1;
                        return fail(sw, "variant switch case is not a constant index");
                }
                final info = table.get(index);
                if (info == null) {
                    payloadScopeDepth -= 1;
                    return fail(sw, "variant switch case index has no construct");
                }
                final names = payloadNames(info.field);
                final used = usedPayloadIndices(c.expr, info.field);
                final mutatedPayload = new Map<Int, Bool>();
                final payloadIdxById = new Map<Int, Int>();
                for (step in PolicyQueries.variantArmPlan(c.expr)) {
                    switch (step) {
                        case PayloadCapture(v, _, _, idx):
                            payloadIdxById.set(v.id, idx);
                            if (mutated.exists(v.id))
                                mutatedPayload.set(idx, true);
                        case ForwardOrDecl(v, _, source):
                            if (!mutated.exists(v.id) && payloadIdxById.exists(source.id)) {
                                final idx = payloadIdxById.get(source.id);
                                payloadIdxById.set(v.id, idx);
                            }
                        case _:
                    }
                }
                final bindings = [
                    for (i in 0...names.length)
                        used.indexOf(i) >= 0 ? (mutatedPayload.exists(i) ? "var " : "let ") + (reservedPayloadNames ? payloadBindingName(info.field, i, payloadPrefix) : names[i]) : "_"
                ].join(", ");
                out.push(indent(depth + 1) + "case ." + SwiftDecl.lowerFirst(info.name) + (names.length > 0 ? "(" + bindings + ")" : "") + ":");
                for (l in armLines(c.expr, depth + 2, reservedPayloadNames, destination, statementArms, payloadPrefix))
                    out.push(l);
            }
        }
        payloadScopeDepth -= 1;
        if (switchParts.def != null) {
            return fail(sw, "variant switch carries a default arm (V15)");
        }
        out.push(indent(depth) + "}");
        return out;
    }

    function armLines(e:TypedExpr, depth:Int, reservedPayloadNames:Bool = false, destination:Null<Type> = null, statementArms:Bool = false, payloadPrefix:String = "_p"):Array<String> {
        final out:Array<String> = [];
        var value:Null<String> = null;
        // Whether the arm's trailing value came from an explicit `return`
        // statement. Only the last
        // classified step decides: every earlier step is demoted to a
        // statement above before the next one is read.
        var valueIsReturn:Bool = false;
        var valueIsBareLocal:Bool = false;
        for (step in PolicyQueries.variantArmPlan(e)) {
            switch (step) {
                case PayloadCapture(v, _, ef, index):
                    subst.set(v.id, reservedPayloadNames ? payloadBindingName(ef, index, payloadPrefix) : payloadName(ef, index));
                case ForwardOrDecl(v, init, source):
                    // The typer binds the switch subject to a hidden local
                    // before extracting the payload; forward the substitution
                    // through that chain.
                    if (!mutated.exists(v.id) && subst.exists(source.id)) {
                        subst.set(v.id, subst.get(source.id));
                    } else {
                        if (value != null) {
                            out.push(indent(depth) + value);
                            value = null;
                            valueIsReturn = false;
                        }
                        final kw = mutated.exists(v.id) ? "var" : "let";
                        final needsAnn = localDeclarationNeedsTypeAnnotation(v.t, init, false);
                        if (needsAnn && isNullLeafType(v.t)) {
                            optionalBindingLocals.set(v.id, true);
                            optionalAnnotated.set(v.id, true);
                        }
                        final ann = needsAnn ? ": " + types.of(v.t) : "";
                        final tryKw = containsThrowingCall(init) ? "try " : "";
                        out.push(indent(depth) + kw + " " + localName(v) + ann + " = " + tryKw + expr(init));
                    }
                case PlainDecl(v, init):
                    if (value != null) {
                        out.push(indent(depth) + value);
                        value = null;
                        valueIsReturn = false;
                    }
                    final kw = mutated.exists(v.id) ? "var" : "let";
                    if (SwiftType.isStdResultType(v.t) && isDirectResultCall(init)) {
                        imports.runtime("BoringResult");
                        final cap = (nonThrowingClosureDepth == 0 && currentReturnType != null && SwiftType.isStdResultType(currentReturnType)) ? "try captureResultThrowing" : "captureResult";
                        out.push(indent(depth) + kw + " " + localName(v) + ": " + types.of(v.t) + " = " + cap + " { return try " + expr(stripResultCasts(init)) + " }");
                    } else {
                        if ((isNullLeafType(v.t) || isNullLeafType(init.t)) && coalescingSiteFor(init) == null && swiftPresence(init) == Present) {
                            optionalAnnotated.remove(v.id);
                            optionalBindingLocals.remove(v.id);
                            nonOptionalDeclared.set(v.id, true);
                            nonOptionalInferred.set(v.id, true);
                        }
                        final tryKw = containsThrowingCall(init) ? "try " : "";
                        final ann = (FloatPrecision.isF32() && isFloatLeafType(v.t)) ? ": " + types.of(v.t) : "";
                        out.push(indent(depth) + kw + " " + localName(v) + ann + " = " + tryKw + expr(init));
                    }
                case OtherStatement(s, returnValue, isLast):
                    // Every side-effect statement renders: an earlier
                    // assignment demotes to a plain statement so a multi-
                    // write arm keeps all its writes. (MultiStatementArm)
                    if (value != null)
                        out.push(indent(depth) + value);
                    // An explicit destination (assignment place, parameter)
                    // outranks the enclosing function's return type.
                    final boundaryDestination = destination != null ? destination : currentReturnType;
                    if (returnValue != null) {
                        if (statementArms && destination == null && currentReturnType != null && SwiftType.isStdResultType(currentReturnType)) {
                            for (line in resultReturnLines(returnValue, depth))
                                out.push(line);
                            return out;
                        }
                        valueIsReturn = true;
                        final rawVal = boundaryDestination != null
                            && StaticFieldHelper.isReadOnlyArrayType(boundaryDestination)
                            && SwiftArrayBoundary.isBoundary(returnValue.t,
                                boundaryDestination) ? arrayBoundaryText(returnValue, boundaryDestination) : expr(returnValue);
                        value = containsThrowingCall(returnValue) && !(rawVal.substr(0, 4) == "try ") ? "try " + rawVal : rawVal;
                    } else if (statementArms && switch (stripWrap(s).expr) { case TReturn(null): true; case _: false; }) {
                        valueIsReturn = true;
                        value = "";
                    } else if (statementArms && switch (stripWrap(s).expr) { case TBinop(OpAssign, l, r) if (assignTarget(l) == assignmentValue(l, r)): true; case _: false; }) {
                        valueIsReturn = false;
                        value = "()";
                    } else if (statementArms && switch (stripWrap(s).expr) { case TIf(_, _, _) | TSwitch(_, _, _): true; case _: false; }) {
                        valueIsReturn = false;
                        value = null;
                        for (line in stmtLines(s, depth))
                            out.push(line);
                    } else {
                        valueIsReturn = false;
                        valueIsBareLocal = switch (stripWrap(s).expr) { case TLocal(_): true; case _: false; };
                        value = isLast && destination != null
                            && StaticFieldHelper.isReadOnlyArrayType(destination)
                            && SwiftArrayBoundary.isBoundary(s.t, destination) ? arrayBoundaryText(s, destination) : expr(s);
                        if (!valueIsReturn && containsThrowingCall(s) && !(value.substr(0, 4) == "try "))
                            value = "try " + value;
                    }
                case MissingInit(s):
                    Context.error("swift target: declaration without initializer has no lowering", s.pos);
            }
        }
        if (value == null) {
            if (statementArms) {
                if (out.length == 0)
                    out.push(indent(depth) + "break");
                return out;
            }
            return fail(e, "variant switch arm has no value");
        }
        if (statementArms && !valueIsReturn) {
            // A statement-position arm's plain last value statement renders
            // as itself: its value is discarded, so no `return` is prefixed
            // and none is stripped. The bare nil constant has no type
            // context; the unit value keeps the required non-empty case
            // body. (StatementArmReturnPreserved)
            final stmt = value == "nil" ? "()" : (valueIsBareLocal ? "_ = " + value : value);
            out.push(indent(depth) + stmt);
        } else {
            // Value-mode arms (return position, expression, assignment) and
            // statement-position arms whose last step is an explicit
            // `return` emit the return: it returns from the enclosing
            // function. (StatementArmReturnPreserved)
            out.push(indent(depth) + (value == "" ? "return" : "return " + value));
        }
        return out;
    }

    function valueSwitchArmLines(e:TypedExpr, depth:Int, statementArms:Bool):Array<String> {
        final out:Array<String> = [];
        final stmts = switch (stripWrap(e).expr) {
            case TBlock(ss): ss;
            case _: [e];
        };
        if (stmts.length == 0) {
            if (statementArms) {
                out.push(indent(depth) + "break");
                return out;
            }
            return fail(e, "switch arm has no value");
        }
        var emittedReturn = false;
        var value:Null<String> = null;
        for (i in 0...stmts.length) {
            final s = stripWrap(stmts[i]);
            final isLast = i == stmts.length - 1;
            switch (s.expr) {
                case TReturn(ret):
                    if (ret == null) {
                        out.push(indent(depth) + "return");
                    } else {
                        out.push(indent(depth) + "return " + expr(ret));
                    }
                    emittedReturn = true;
                case _:
                    if (isLast && !statementArms) {
                        value = expr(s);
                    } else {
                        for (l in stmtLines(s, depth))
                            out.push(l);
                    }
            }
        }
        if (emittedReturn && value == null) {
            return out;
        }
        if (value == null) {
            if (statementArms) {
                out.push(indent(depth) + "break");
                return out;
            }
            return fail(e, "switch arm has no value");
        }
        out.push(indent(depth) + "return " + value);
        return out;
    }

    function enumTable(se:TypedExpr):Map<Int, {name:String, field:EnumField}> {
        final table = new Map<Int, {name:String, field:EnumField}>();
        switch (se.t) {
            case TEnum(e, _):
                final en = e.get();
                for (name => ef in en.constructs) {
                    table.set(ef.index, {name: name, field: ef});
                }
            case _:
                return fail(se, "variant switch subject is not a variant value");
        }
        return table;
    }

    function payloadNames(ef:EnumField):Array<String> {
        return [for (n in PolicyQueries.payloadNames(ef)) SwiftNameEscape.escape(n)];
    }

    /**
        The payload positions one arm reads. The typer binds every pattern
        variable through a hidden extraction local and, when the pattern
        names it, a forwarding declaration whose initializer is that local
        alone; a bare chain reference binds the name. A position
        counts as read only when the arm references the name it binds.
        Unread positions bind `_`; Swift warns on an unused `let` binding.
    **/
    function usedPayloadIndices(e:TypedExpr, ef:EnumField):Array<Int> {
        final live = new Map<Int, Bool>();
        final forwards = new Map<Int, Int>();
        final extraction = new Map<Int, Int>();
        function walk(x:TypedExpr) {
            switch (x.expr) {
                case TVar(v, init) if (init != null):
                    switch (stripWrap(init).expr) {
                        case TLocal(w):
                            forwards.set(v.id, w.id);
                        case TEnumParameter(_, ef2, index) if (ef2.index == ef.index):
                            extraction.set(v.id, index);
                            TypedExprTools.iter(init, walk);
                        case _:
                            TypedExprTools.iter(init, walk);
                    }
                case TLocal(v):
                    live.set(v.id, true);
                case _:
                    TypedExprTools.iter(x, walk);
            }
        }
        walk(e);
        var changed = true;
        while (changed) {
            changed = false;
            for (vId => wId in forwards) {
                if (live.exists(vId) && !live.exists(wId)) {
                    live.set(wId, true);
                    changed = true;
                }
            }
        }
        final used:Array<Int> = [];
        for (vId => index in extraction) {
            if (live.exists(vId) && used.indexOf(index) < 0) {
                used.push(index);
            }
        }
        return used;
    }

    function payloadBindingName(ef:EnumField, index:Int, prefix:String = "_p"):String {
        return prefix + index;
    }

    function payloadName(ef:EnumField, index:Int):String {
        final names = payloadNames(ef);
        return index < names.length ? names[index] : "v" + index;
    }

    // ------------------------------------------------------------------
    // String interpolation
    // ------------------------------------------------------------------

    /**
        Whether a `+` expression produces a string: Swift has no string
        concatenation with numbers, so a non-string leaf renders through
        interpolation; the TS implementation relies on implicit coercion
        here.
    **/
    function isStringTyped(e:TypedExpr):Bool {
        return isStringLeafType(e.t);
    }

    function isStringLeafType(t:Null<Type>):Bool {
        if (t == null) {
            return false;
        }
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().name == "String";
            case TLazy(f): isStringLeafType(f());
            case _: false;
        }
    }

    /**
        A string concatenation with any non-string leaf renders as a
        literal with interpolations; an all-string chain keeps the `+`
        operator. A leaf that is itself a weaker binary operator
        parenthesizes, because the flattened join no longer carries the
        nesting the operand rules would have restored.
    **/
    function addLeafCount(e:TypedExpr):Int {
        return switch (e.expr) {
            case TBinop(OpAdd, a, b): addLeafCount(a) + addLeafCount(b);
            case _: 1;
        };
    }

    function isUnitArrayTyped(e:TypedExpr):Bool {
        return switch (Context.follow(e.t)) {
            case TAbstract(a, _) if (a.get().module == "std.ReadOnlyArray"): true;
            case TInst(c, [_]): c.get().name == "Array";
            case _: false;
        };
    }

    /** The element type of an Array or ReadOnlyArray type, when known. */
    function arrayElementType(t:Null<Type>):Null<Type> {
        if (t == null)
            return null;
        return switch (Context.follow(t)) {
            case TAbstract(a, params) if (a.get().module == "std.ReadOnlyArray" && params.length > 0): params[0];
            case TInst(c, params) if (params.length > 0 && c.get().name == "Array"): params[0];
            case _: null;
        };
    }

    function splitConcat(e:TypedExpr):String {
        final leaves:Array<TypedExpr> = [];
        flattenAdd(e, leaves);
        final declarations = [
            for (i in 0...leaves.length)
                "let p" + i + " = " + (containsThrowingCall(leaves[i]) ? "try " : "") + optionalExpr(leaves[i])
        ].join("; ");
        return "{ " + declarations + "; return " + [for (i in 0...leaves.length) "p" + i].join(" + ") + " }()";
    }

    function templateLiteral(l:TypedExpr, r:TypedExpr):String {
        final leaves:Array<TypedExpr> = [];
        flattenAdd(l, leaves);
        leaves.push(r);
        if (types.resident) {
            imports.runtimeTest("TestCore");
            return "{ () -> [UInt16] in let p0 = "
                + (containsThrowingCall(leaves[0]) ? "try " : "")
                + residentConcatLeaf(leaves[0])
                + "; "
                + [
                    for (i in 1...leaves.length)
                        "let p"
                        + i
                        + " = "
                        + (containsThrowingCall(leaves[i]) ? "try " : "")
                        + residentConcatLeaf(leaves[i])
                        + "; "].join("") + "return " + [for (i in 0...leaves.length) "p" + i].join(" + ") + " }()";
        }
        var allStrings = true;
        for (leaf in leaves) {
            switch (leaf.expr) {
                case TConst(TString(_)):
                case _:
                    final stdArg = stdStringArg(leaf);
                    if (stdArg != null ? !isStringLeafType(stdArg.t) : !isStringLeafType(leaf.t)) {
                        allStrings = false;
                    }
            }
        }
        if (allStrings && leaves.length >= 4) {
            final declarations = [
                for (i in 0...leaves.length)
                    "let p" + i + " = " + (containsThrowingCall(leaves[i]) ? "try " : "") + templateLeaf(leaves[i])
            ].join("; ");
            return "{ " + declarations + "; return " + [for (i in 0...leaves.length) "p" + i].join(" + ") + " }()";
        }
        if (allStrings) {
            var out = "";
            for (i in 0...leaves.length) {
                out += (i > 0 ? " + " : "") + templateLeaf(leaves[i]);
            }
            return out;
        }
        final renderedLeaves:Array<Null<String>> = [];
        var needsHoist = false;
        for (leaf in leaves) {
            switch (leaf.expr) {
                case TConst(TString(_)):
                    renderedLeaves.push(null);
                case _:
                    final stdArg = stdStringArg(leaf);
                    var rendered = stdArg == null ? interpolationLeaf(leaf) : stdString(stdArg, true);
                    // A present non-String optional interpolates its value, not
                    // "Optional(x)"; an absent one prints "null", matching Haxe
                    // Std.string on Null<T>. The ternary carries a string
                    // literal, which Swift forbids inside an interpolation, so
                    // the leaf is hoisted into a let statement. Optional String
                    // leaves keep the describing form from interpolationLeaf.
                    // A coalescing local's declaration is plain, so its
                    // Null-wrapped Haxe type must not read as optional here.
                    // (CoalescingLocalPlainBinding)
                    if (StringTools.endsWith(types.of(leaf.t), "?")
                        && !plainBoundCoalescingLocal(leaf)
                        && !isOptionalStringLeafType(leaf.t)) {
                        rendered = "(" + rendered + " == nil ? \"null\" : String(describing: " + rendered + "!))";
                        needsHoist = true;
                    }
                    renderedLeaves.push(rendered);
                    if (rendered.indexOf("\n") >= 0)
                        needsHoist = true;
            }
        }
        // Keep statement-bodied closure operands outside the string literal:
        // their physical newlines must not become string source newlines.
        if (needsHoist) {
            final declarations:Array<String> = [];
            for (i in 0...leaves.length) {
                switch (leaves[i].expr) {
                    case TConst(TString(_)):
                    case _:
                        declarations.push("let p" + i + " = " + renderedLeaves[i]);
                }
            }
            final literal = new StringBuf();
            literal.addChar('"'.code);
            for (i in 0...leaves.length) {
                switch (leaves[i].expr) {
                    case TConst(TString(s)):
                        literal.add(escapeInterpolation(s));
                    case _:
                        literal.add("\\(p" + i + ")");
                }
            }
            literal.addChar('"'.code);
            return "{ " + declarations.join("; ") + "; return " + literal.toString() + " }()";
        }
        final b = new StringBuf();
        b.addChar('"'.code);
        for (i in 0...leaves.length) {
            switch (leaves[i].expr) {
                case TConst(TString(s)):
                    b.add(escapeInterpolation(s));
                case _:
                    b.add("\\(" + renderedLeaves[i] + ")");
            }
        }
        b.addChar('"'.code);
        return b.toString();
    }

    /**
        The interpolation operand of one concat leaf. An optional String
        leaf renders through `String(describing:)`: a bare interpolation
        of an optional carries a debug-description warning, and the
        describing form prints byte-identical text (nil prints "nil", a
        present value prints the same debug description) with no warning.
    **/
    function interpolationLeaf(leaf:TypedExpr):String {
        final rendered = expr(leaf);
        return isOptionalStringLeafType(leaf.t) ? "String(describing: " + rendered + ")" : rendered;
    }

    /** Whether a type is `Null<String>`, an optional string leaf. */
    function isOptionalStringLeafType(t:Null<Type>):Bool {
        if (t == null) {
            return false;
        }
        return switch (t) {
            case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1):
                switch (Context.follow(params[0])) {
                    case TInst(c, _): c.get().name == "String";
                    case _: false;
                };
            case TLazy(f): isOptionalStringLeafType(f());
            case _: false;
        };
    }

    /**
        A flattened leaf: right-nested additions keep no parentheses;
        weaker operators take them. An optional String leaf unwraps: the
        source guards it null before the concatenation (the Haxe typer
        flows the checked value through), and Swift needs the unwrap a
        guarded local does not get implicitly.
    **/
    function templateLeaf(leaf:TypedExpr):String {
        return switch (stripWrap(leaf).expr) {
            case TBinop(OpAdd, _, _): expr(leaf);
            case TBinop(_, _, _): "(" + expr(leaf) + ")";
            case _: optionalStringLeaf(leaf) ? expr(leaf) + "!" : expr(leaf);
        };
    }

    function residentConcatLeaf(leaf:TypedExpr):String {
        final optional = swiftPresence(leaf) != Present;
        final nilText = "Array(\"null\".utf16)";
        if (isStringLeafType(leaf.t)) {
            return optional ? SwiftCoerce.coalesce(expr(leaf), nilText, leaf.pos) : expr(leaf);
        }
        if (isUnitArrayTyped(leaf)) {
            return expr(leaf);
        }
        if (isIntTyped(leaf)) {
            // The shipping tree must not call into the test host. TestCore is
            // emitted beside the test entry, so a shipping module that named it
            // typechecks only when that host is compiled with it, and the gap
            // fixture's shipping typecheck has no such file. Its formatInt is
            // Array(String(v).utf16) already, so the runtime spelling keeps the
            // text identical and drops the dependency.
            return optional ? "(" + expr(leaf) + " == nil ? " + nilText + " : Array(String(" + expr(leaf) + "!).utf16))" : "Array(String(" + expr(leaf) + ").utf16)";
        }
        switch (Context.follow(leaf.t)) {
            case TAbstract(a, _):
                final abs = a.get();
                if (abs.name != "Int" && abs.name != "Float" && abs.name != "Bool" && abs.module != "std.ReadOnlyArray") {
                    final inner = expr(leaf) + (optional ? "!" : "") + "." + ValueTypeSupport.representationFieldName(abs);
                    final rendered = "Array(String(" + inner + ").utf16)";
                    return optional ? "(" + expr(leaf) + " == nil ? " + nilText + " : " + rendered + ")" : rendered;
                }
            case _:
        }
        return optional ? "(" + expr(leaf) + " == nil ? " + nilText + " : Array(String(" + expr(leaf) + "!).utf16))" : "Array(String(" + expr(leaf) + ").utf16)";
    }

    /** Whether a concat leaf is an optional string a guard has cleared. */
    function optionalStringLeaf(leaf:TypedExpr):Bool {
        if (swiftPresence(leaf) == Present) {
            return false;
        }
        return switch (Context.follow(leaf.t)) {
            case TInst(c, _): c.get().name == "String";
            case _: false;
        };
    }

    function flattenAdd(e:TypedExpr, into:Array<TypedExpr>):Void {
        return PolicyQueries.flattenAdd(e, into);
    }

    // ------------------------------------------------------------------
    // Throw marking (features/06)
    // ------------------------------------------------------------------

    /**
        Whether a statement's expression calls anything that can throw
        outside a nested try region: Swift marks every throwing call site
        with `try`. Regions and closures lower their own bodies, so their
        subtrees never mark the enclosing statement.
    **/
    public function containsThrowingCall(e:TypedExpr):Bool {
        var found = false;
        function walk(x:TypedExpr) {
            if (found) {
                return;
            }
            if (resultPropagationInfo(x) != null) {
                return;
            }
            switch (x.expr) {
                case TTry(_, _):
                    return;
                case TFunction(_):
                    return;
                case TVar(v, init) if (init != null && SwiftType.isStdResultType(v.t) && isDirectResultCall(init)):
                    if (nonThrowingClosureDepth == 0 && currentReturnType != null && SwiftType.isStdResultType(currentReturnType)) {
                        found = true;
                    }
                    return;
                case TObjectDecl(fields):
                    final def = resolveRecordDef(x.t);
                    for (f in fields) {
                        final ft = def != null ? recordFieldType(def, f.name) : null;
                        if (ft != null && SwiftType.isStdResultType(ft) && isDirectResultCall(f.expr)) {
                            continue;
                        }
                        walk(f.expr);
                    }
                    return;
                case TCall(fn, args):
                    final isCapturedHostEdge = !suppressHostEdgeCapture && switch (fn.expr) {
                        case TField(_, FStatic(c, cf)):
                            final cls = c.get();
                            final isStdPlatform = (cls.module == "std.Fs" || cls.module == "std.Env" || cls.module == "std.Process");
                            final short = cls.module.indexOf(".") >= 0 ? cls.module.substr(cls.module.lastIndexOf(".") + 1) : cls.module;
                            final key = short + "." + cf.get().name;
                            final ret = switch (Context.follow(fn.t)) {
                                case TFun(_, r): r;
                                case _: null;
                            };
                            isStdPlatform && ret != null && SwiftType.isStdResultType(ret) && SwiftHostEdges.throws(key);
                        case _: false;
                    };
                    if (isCapturedHostEdge) {
                        for (a in args) walk(a);
                        return;
                    }
                    if (callTargetThrows(fn)) {
                        found = true;
                        return;
                    }
                    TypedExprTools.iter(x, walk);
                case TNew(c, _, _):
                    // A construction of a throwing constructor needs the try
                    // marker at its statement (feature spec 27).
                    final valueType = ValueTypeSupport.markedAbstractOfClass(c.get());
                    if ((valueType != null && ValueTypeSupport.constructorThrows(valueType))
                        || SwiftFallibility.isThrowing(c.get().module, c.get().name, "new", false)) {
                        found = true;
                        return;
                    }
                    TypedExprTools.iter(x, walk);
                case _:
                    TypedExprTools.iter(x, walk);
            }
        }
        walk(e);
        return found;
    }

    function callTargetThrows(fn:TypedExpr):Bool {
        switch (fn.expr) {
            case TField(subj, FStatic(c, cf)):
                final valueType = ValueTypeSupport.markedAbstractOfClass(c.get());
                if (valueType != null && cf.get().name == "_new")
                    return ValueTypeSupport.constructorThrows(valueType);
                return SwiftFallibility.staticCallThrows(c.get(), cf.get().name);
            case TField(subj, FInstance(c, _, cf)):
                final name = cf.get().name;
                // The buffer checks lower with their own throw
                // statements; no try marker covers them.
                if (SwiftFallibility.isStringBufMethodCall(subj, name)) {
                    return false;
                }
                // A getter-only property renders as a computed property whose
                // accessor traps with try!; the call site reads a plain
                // property and never throws. (GetterPropertyTraps)
                if (getterOnlyPropertyName(c.get(), name) != null) {
                    return false;
                }
                return SwiftFallibility.isThrowing(c.get().module, c.get().name, name, false);
            case TLocal(v):
                // A local function closure is not a class field, so its
                // fallibility comes from the per-body resolution. A
                // parameter of the thunk type carries the harness callback
                // fault instead; the emitted type is `() throws -> Void`.
                final localReturnsResult = switch (Context.follow(v.t)) {
                    case TFun(_, ret) if (SwiftType.isStdResultType(ret)): true;
                    case _: false;
                };
                return localReturnsResult || localFunctionThrows.exists(v.id) || (!localFunctions.exists(v.id) && SwiftType.isThrowingThunk(v.t));
            case _:
                return false;
        }
    }

    // ------------------------------------------------------------------
    // Local analysis
    // ------------------------------------------------------------------

    /** A pass over the full method body: a local whose id it never reads
        takes the underscore name Swift treats as intentionally unused.
        Runs once per method, outside scanLocals' recursion.
        (UnusedLocalNaming) */
    public function scanUnusedLocals(e:TypedExpr, ?debugOwner:String):Void {
        swiftUnusedLocals.clear();
        swiftShadowedLocals.clear();
        final declNames:Map<Int, String> = [];
        final readCounts:Map<Int, Int> = [];
        final nullLiteralInits:Map<Int, Bool> = [];
        final assignedLocals:Map<Int, Bool> = [];
        function countReads(node:TypedExpr):Void {
            var skipIter = false;
            switch (node.expr) {
                case TVar(v, init):
                    if (!readCounts.exists(v.id)) {
                        readCounts.set(v.id, 0);
                        declNames.set(v.id, v.name);
                    }
                    // A null-literal initializer keeps the declared binding
                    // optional; the emitter's NonOptionalNilComparison fold
                    // does not fire for it, so its null comparisons stay
                    // real reads.
                    nullLiteralInits.set(v.id, init != null && init.expr.match(TConst(TNull)));
                case TLocal(v):
                    readCounts.set(v.id, (readCounts.exists(v.id) ? readCounts.get(v.id) : 0) + 1);
                case TBinop(OpAssign, l, r):
                    // The target of an assignment is written. Counting it
                    // as a read kept the dead siblings Haxe leaves behind when it
                    // splits a constant array literal into element locals. A local
                    // that receives a standalone assignment still needs its
                    // declaration, so it is recorded separately. (AssignTargetIsNotRead)
                    countReads(r);
                    switch (stripWrap(l).expr) {
                        case TLocal(v): assignedLocals.set(v.id, true);
                        case _: countReads(l);
                    }
                    return;
                case TBinop(OpEq, l, r) | TBinop(OpNotEq, l, r):
                    // The emitter folds a null comparison whose subject's
                    // binding is non-optional into its constant
                    // (NonOptionalNilComparison); the folded comparison
                    // renders no read of the binding, so it must not keep
                    // the binding alive here. (FoldedNullCompareRead)
                    final subject = isNullConstant(l) ? r : (isNullConstant(r) ? l : null);
                    if (subject != null) {
                        switch (stripWrap(subject).expr) {
                            case TLocal(v) if (!isNullLeafType(v.t) && !nullLiteralInits.get(v.id)):
                                skipIter = true;
                            case _:
                        }
                    }
                case _:
            }
            if (skipIter) return;
            switch (node.expr) {
                case TBlock(stmts):
                    // Mirror the statement form blockLines renders: the typer
                    // leaves `var x; x = value;` pairs that the emitter fuses, so
                    // the scan must fuse them too or the consumed assignment keeps
                    // its local looking assigned. (FusedFormScan)
                    for (st in fuseUninitializedVars(stmts)) countReads(st);
                case _:
                    haxe.macro.TypedExprTools.iter(node, countReads);
            }
        }
        countReads(e);
        for (id in readCounts.keys())
            if (readCounts.get(id) == 0 && !assignedLocals.exists(id))
                swiftUnusedLocals.set(id, true);
        // A declaration the typer shares with a counted loop's index rebinds
        // the same var: the interval machinery re-emits the loop as
        // `for index in stride(...)`, which declares its own binding, so
        // every read of the index or counter var inside the claimed loop is
        // a read of the rebound binding, never of the declaration. When a
        // var's every read sits in such loops, Swift reads the declaration
        // as shadowed dead code and the line drops.
        // (ForSharedBindingDeclaration)
        final boundIds:Map<Int, Int> = [];
        final readsInBound:Map<Int, Int> = [];
        function countId(node:TypedExpr, a:Int, b:Int):Void {
            switch (node.expr) {
                case TLocal(v) if (v.id == a || v.id == b):
                    readsInBound.set(v.id, (readsInBound.exists(v.id) ? readsInBound.get(v.id) : 0) + 1);
                case _:
                    haxe.macro.TypedExprTools.iter(node, child -> countId(child, a, b));
            }
        }
        function scanBound(node:TypedExpr):Void {
            final loop = matchInterval(node);
            if (loop != null) {
                boundIds.set(loop.index.id, (boundIds.exists(loop.index.id) ? boundIds.get(loop.index.id) : 0) + 1);
                countId(node, loop.index.id, loop.counter.id);
                for (b in loop.body)
                    scanBound(b);
                return;
            }
            switch (node.expr) {
                case TBlock(stmts):
                    // The counted-loop pattern reaches recognition only after
                    // regroupLoops reassembles it, so blocks scan in the same
                    // regrouped form blockLines renders. regroupLoops wraps a
                    // matched group in a synthetic block; matchInterval claims
                    // that block here so it never regroups again.
                    for (s in regroupLoops(stmts))
                        scanBound(s);
                case _:
                    haxe.macro.TypedExprTools.iter(node, scanBound);
            }
        }
        scanBound(e);
        for (id in boundIds.keys()) {
            final total = readCounts.exists(id) ? readCounts.get(id) : 0;
            final inside = readsInBound.exists(id) ? readsInBound.get(id) : 0;
            if (total > 0 && total == inside)
                swiftShadowedLocals.set(id, true);
        }
        #if boring_fold_debug
        if (debugOwner != null)
            for (id in boundIds.keys())
                Sys.stderr()
                    .writeString("SHAREDUMP " + debugOwner + " id=" + id + " forcount=" + boundIds.get(id) + " total="
                        + (readCounts.exists(id) ? readCounts.get(id) : 0) + " inside=" + (readsInBound.exists(id) ? readsInBound.get(id) : 0) + "\n");
        #end
    }

    function scanStringAccumulators(e:TypedExpr):Void {
        stringAccumulators.clear();
        // Resident modules already render String as [UInt16]; their `+=`
        // is the efficient array append this lowering would otherwise
        // double-wrap. Only the native-String business modules need it.
        if (types.resident) return;
        final declared:Map<Int, Bool> = [];
        final appended:Map<Int, Bool> = [];
        final disqualified:Map<Int, Bool> = [];
        function walk(x:TypedExpr):Void {
            switch (x.expr) {
                case TFunction(_):
                    return;
                case TVar(v, _):
                    if (isStringLeafType(v.t)) declared.set(v.id, true);
                    TypedExprTools.iter(x, walk);
                case TBinop(OpAssignOp(OpAdd), l, _):
                    switch (stripWrap(l).expr) {
                        case TLocal(v): appended.set(v.id, true);
                        case _:
                    }
                    TypedExprTools.iter(x, walk);
                case TBinop(OpAssign, l, _) | TBinop(OpAssignOp(_), l, _):
                    switch (stripWrap(l).expr) {
                        case TLocal(v): disqualified.set(v.id, true);
                        case _:
                    }
                    TypedExprTools.iter(x, walk);
                case TField(subj, _):
                    switch (stripWrap(subj).expr) {
                        case TLocal(v): disqualified.set(v.id, true);
                        case _:
                    }
                    TypedExprTools.iter(x, walk);
                case _:
                    TypedExprTools.iter(x, walk);
            }
        }
        walk(e);
        for (id in declared.keys()) {
            if (appended.exists(id) && !disqualified.exists(id)) stringAccumulators.set(id, true);
        }
    }

    function scanLocals(e:TypedExpr):Void {
        switch (e.expr) {
            case TVar(v, init):
                localDeclIds.set(v.id, true);
                if (init != null) {
                    switch (init.expr) {
                        case TFunction(fn): localFunctions.set(v.id, fn.expr);
                        case _:
                    }
                }
                PolicyQueries.noteDeclaredLocalName(v, usedNames, false);
                final coalescing = coalescingSiteFor(init);
                final coalescingValue = coalescing == null ? null : (currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass,
                    currentField, currentLocalName,
                    coalescing.parameter) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, coalescing.parameter));
                final localType = coalescingValue != null ? DefaultArgExpander.coalescingLocalType(coalescingValue, v.t) : v.t;
                final bindingStorage = SwiftArrayBoundary.sourceStorage(localType);
                if (bindingStorage != SwiftArrayStorage.OtherArrayStorage)
                    localArrayBindingStorages.set(v.id, bindingStorage);
                final hasTypeAnnotation = init != null && localDeclarationNeedsTypeAnnotation(v.t, init, coalescing != null);
                if (hasTypeAnnotation && isNullLeafType(localType))
                    optionalAnnotated.set(v.id, true);
                final unwrapNullableInitializer = init != null && isNullLeafType(init.t) && coalescing == null && !isNullLeafType(v.t) && hasTypeAnnotation;
                if (init != null && (isNonOptionalStringCharCodeAt(init) || (isNullLeafType(init.t) && coalescing == null && swiftPresence(init) == Present))) {
                    nonOptionalInferred.set(v.id, true);
                } else if (init != null && isNullLeafType(init.t) && coalescing == null && !unwrapNullableInitializer) {
                    optionalInferred.set(v.id, true);
                    // A local without an explicit annotation bound to an
                    // optional-valued initializer infers an optional Swift
                    // binding. Register it as an optional binding so a nil
                    // comparison stays live and does not fold to a constant
                    // and deleting the initialization branch. (OptionalInitBinding)
                    optionalBindingLocals.set(v.id, true);
                }
                PolicyQueries.noteFpInt64Init(v, init, fpInt64Halves);
            case TBinop(OpEq | OpNotEq, l, r):
                final target = nullGuardLocal(l, r);
                if (target != null) {
                    switch (stripWrap(target).expr) {
                        case TLocal(v): localsComparedToNull.set(v.id, true);
                        case _:
                    }
                }
            case TBinop(OpAssign, t, _) | TBinop(OpAssignOp(_), t, _):
                switch (t.expr) {
                    case TLocal(v): markMutated(v);
                    case TField(subj, FInstance(_, _, _)) | TField(subj, FAnon(_)):
                        final v = SwiftInoutParams.rootLocal(subj);
                        if (v != null) {
                            if (isClassInstanceType(v.t)) {
                                // A class instance's property writes do not require var;
                                // keep the name marker so parameter shadow emission is
                                // byte-identical, but the local can stay let.
                                if (v.name != "`") {
                                    mutatedNames.set(v.name, true);
                                }
                            } else {
                                markMutated(v);
                            }
                        }
                    case TArray(arr, _):
                        final receiver = mapBackingReceiver(arr);
                        switch (stripWrap(receiver == null ? arr : receiver).expr) {
                            case TLocal(v):
                                if (isClassInstanceType(v.t) && !isBytesLeafType(v.t)) {
                                    // Subscript writes update the referenced
                                    // object and leave the local binding unchanged.
                                    // This class-instance local can stay let. Bytes
                                    // uses native [UInt8] value storage and stays
                                    // var. (ValueArrayBindingVar)
                                    if (v.name != "`") {
                                        mutatedNames.set(v.name, true);
                                    }
                                } else {
                                    markMutated(v);
                                }
                            case _:
                        }
                    case _:
                }
            // An increment or decrement reassigns the local, so the
            // declaration needs var even without a plain assignment.
            case TUnop(OpIncrement, _, t) | TUnop(OpDecrement, _, t):
                switch (t.expr) {
                    case TLocal(v):
                        markMutated(v);
                    case _:
                }
            case TCall(fn, args):
                for (i in 0...args.length) {
                    if (SwiftInoutParams.isMutatingCallArg(fn, i)) {
                        final v = SwiftInoutParams.rootLocal(args[i]);
                        if (v != null) {
                            markMutated(v);
                        }
                    }
                }
                switch (fn.expr) {
                    case TField(subj, FInstance(_, _, cf)):
                        final n = cf.get().name;
                        final mutates = (isStringBuf(subj) && (n == "add" || n == "addChar"))
                            || n == "push"
                            || n == "pop"
                            || n == "shift"
                            || n == "unshift"
                            || n == "splice"
                            || n == "set"
                            || n == "insert"
                            || n == "remove"
                            || n == "clear";
                        if (mutates) {
                            switch (stripWrap(subj).expr) {
                                case TLocal(v):
                                    if (isStringBuf(subj)) {
                                        // StringBuf lowers to the native [UInt16]
                                        // value array: add/addChar write the binding
                                        // itself and require var.
                                        markMutated(v);
                                    } else if (isClassInstanceType(v.t) && !isBytesLeafType(v.t)) {
                                        // A class instance's method calls (push,
                                        // pop, set, ...) update the referenced
                                        // object and leave the binding unchanged.
                                        // Preserve the name marker for parameter
                                        // shadow emission; the local can stay let.
                                        // Bytes has a class-shaped source type and
                                        // uses native [UInt8] value storage, so it
                                        // stays var. (ValueArrayBindingVar)
                                        if (v.name != "`") {
                                            mutatedNames.set(v.name, true);
                                        }
                                    } else {
                                        markMutated(v);
                                    }
                                case _:
                            }
                        }
                    case _:
                }
            case _:
        }
        TypedExprTools.iter(e, scanLocals);
    }

    function isClassInstanceType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, _):
                final cls = c.get();
                cls.kind == KNormal && cls.module != "std.HashMap";
            case _: false;
        };
    }

    function markMutated(v:TVar):Void {
        mutated.set(v.id, true);
        // Parameter writes are recorded by name; the declaration site
        // holds the argument list and the body's TVar objects are separate.
        if (v.name != "`") {
            mutatedNames.set(v.name, true);
        }
    }

    /**
        Swift parameters are immutable; a body that writes one (directly,
        through a subscript, or through a mutating method) shadows it
        with a local of the same name at the top of the function. The
        parameter's own TVar decides: a same-named local elsewhere in
        the module must not shadow this one.
    **/
    public function parameterIsMutated(name:String):Bool {
        return mutatedNames.exists(name);
    }

    public function shadowMutatedParams(args:Array<{name:String, ?tvar:Null<TVar>}>, depth:Int = 2):Array<String> {
        final out:Array<String> = [];
        for (a in args) {
            if (a.name == null || a.name.length == 0) {
                continue;
            }
            if (currentClass != null
                && currentField != null
                && SwiftInoutParams.isMutatingParam(currentClass.module, currentClass.name, currentField, a.name)) {
                continue;
            }
            final written = a.tvar != null && a.tvar.id != null ? mutated.exists(a.tvar.id) : mutatedNames.exists(a.name);
            if (written) {
                out.push(indent(depth) + "var " + a.name + " = " + a.name);
            }
        }
        return out;
    }

    function mentionsRangeLoopVar(e:TypedExpr):Bool {
        var found = false;
        function walk(x:TypedExpr) {
            switch (x.expr) {
                case TLocal(v) if (rangeLoopVars.exists(v.id)):
                    found = true;
                case _:
            }
            TypedExprTools.iter(x, walk);
        }
        walk(e);
        return found;
    }

    function mentionsLocal(e:TypedExpr, v:TVar):Bool {
        return PolicyQueries.mentionsLocal(e, v);
    }

    /** Starts a function's local scope so duplicate Haxe names mint distinct Swift names. */
    /**
        Optional parameters that carry a constant default render as plain
        Swift parameters: the default supplies the value and Haxe's Null
        wrapper never reaches the signature. Record their locals as
        non-optional inferred so value uses do not force-unwrap a type
        that is already plain in Swift.
    **/
    function markNonOptionalParams(cls:ClassType, f:ClassFuncData):Void {
        for (a in f.args) {
            if (a.tvar == null)
                continue;
            final decision = SwiftParameterPlan.forArgument(cls, f.field.name, a.name, a.index, a.type);
            parameterPlansByLocal.set(a.tvar.id, decision);
            if (isNullLeafType(a.type) && decision.bodyOptionality == SwiftArrayOptionality.RequiredOperand)
                nonOptionalDeclared.set(a.tvar.id, true);
        }
    }

    function beginLocalScope():Void {
        localDeclIds.clear();
        swiftUnusedLocals.clear();
        swiftShadowedLocals.clear();
        optionalBindingLocals.clear();
        localsComparedToNull.clear();
        assignedLocalNames.clear();
        localFunctions.clear();
        localFunctionThrows.clear();
    }

    /**
        Settles which local functions can throw. A local function body is
        not a class field, so the fallibility table never sees it; the
        call sites read this set instead, and the enclosing signature
        already carries `throws` because the body scan walks nested
        function literals.
    **/
    function resolveLocalFunctionThrows():Void {
        localFunctionThrows.clear();
        var changed = true;
        while (changed) {
            changed = false;
            for (id in localFunctions.keys()) {
                if (localFunctionThrows.exists(id)) {
                    continue;
                }
                if (localBodyThrows(localFunctions.get(id))) {
                    localFunctionThrows.set(id, true);
                    changed = true;
                }
            }
        }
    }

    /**
        Whether a local function body can throw: a direct throw, a call to
        a throwing target, or a construction through a throwing
        constructor. Nested try regions and nested function literals lower
        their own throws, so the walk stops at both.
    **/
    function localBodyThrows(e:TypedExpr):Bool {
        var found = false;
        function walk(x:TypedExpr) {
            if (found) {
                return;
            }
            switch (x.expr) {
                case TThrow(_):
                    found = true;
                case TTry(_, _):
                    return;
                case TFunction(_):
                    return;
                case TCall(fn, _):
                    if (callTargetThrows(fn)) {
                        found = true;
                        return;
                    }
                    TypedExprTools.iter(x, walk);
                case TNew(c, _, _):
                    final valueType = ValueTypeSupport.markedAbstractOfClass(c.get());
                    if ((valueType != null && ValueTypeSupport.constructorThrows(valueType))
                        || SwiftFallibility.isThrowing(c.get().module, c.get().name, "new", false)) {
                        found = true;
                        return;
                    }
                    TypedExprTools.iter(x, walk);
                case _:
                    TypedExprTools.iter(x, walk);
            }
        }
        walk(e);
        return found;
    }

    function localNameAssigned(name:String):Bool {
        for (existing in assignedLocalNames) {
            if (existing == name) {
                return true;
            }
        }
        return false;
    }

    /**
        Whether evaluating this initializer is unobservable: literals, local
        reads, and array/object literals of those, through parentheses,
        casts and metadata. Calls, constructors, field reads (a Haxe
        property can run a getter) and operators (a division can trap) are
        observable and never eliminated. This is the single purity judgement
        the dead-binding paths use. (DeadPureBinding)
    **/
    function swiftInitHasNoEffect(e:TypedExpr):Bool {
        if (e == null) return true;
        return switch (stripWrap(e).expr) {
            case TConst(_) | TLocal(_): true;
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): swiftInitHasNoEffect(inner);
            case TArrayDecl(elems): swiftAllHaveNoEffect(elems);
            case TObjectDecl(fields): swiftAllHaveNoEffect([for (f in fields) f.expr]);
            case _: false;
        };
    }

    function swiftAllHaveNoEffect(list:Array<TypedExpr>):Bool {
        for (item in list) if (!swiftInitHasNoEffect(item)) return false;
        return true;
    }

    function localName(v:TVar):String {
        if (v.name != "`") {
            if (!localDeclIds.exists(v.id)) {
                return SwiftNameEscape.escape(v.name);
            }
            if (assignedLocalNames.exists(v.id)) {
                return assignedLocalNames.get(v.id);
            }
            if (swiftUnusedLocals.exists(v.id)) {
                // Swift only treats the bare underscore as intentionally
                // unused; a name like _v still warns. Multiple _ bindings
                // are legal. (UnusedLocalNaming)
                assignedLocalNames.set(v.id, "_");
                return "_";
            }
            final base = SwiftNameEscape.escape(v.name);
            if (!localNameAssigned(base)) {
                assignedLocalNames.set(v.id, base);
                return base;
            }
            var suffix = 1;
            var candidate = SwiftNameEscape.escape(v.name + suffix);
            while (usedNames.exists(candidate) || localNameAssigned(candidate)) {
                suffix += 1;
                candidate = SwiftNameEscape.escape(v.name + suffix);
            }
            assignedLocalNames.set(v.id, candidate);
            usedNames.set(candidate, true);
            return candidate;
        }
        if (hiddenNames.exists(v.id)) {
            return hiddenNames.get(v.id);
        }
        final candidates = ["i", "j", "k", "n", "m"];
        final taken:Map<String, Bool> = [];
        for (name in hiddenNames)
            taken.set(name, true);
        for (c in candidates) {
            if (!usedNames.exists(c) && !taken.exists(c)) {
                hiddenNames.set(v.id, c);
                return c;
            }
        }
        hiddenCounter += 1;
        final generated = "t" + hiddenCounter;
        hiddenNames.set(v.id, generated);
        return generated;
    }

    // ------------------------------------------------------------------
    // Operators, predicates, and rendering helpers
    // ------------------------------------------------------------------

    function symbolOf(op:Binop, ?left:TypedExpr, ?right:TypedExpr):String {
        final wrapping = left != null && isIntTyped(left) && (right == null || isIntTyped(right));
        return switch (op) {
            case OpAdd: wrapping ? "&+" : "+";
            case OpMult: wrapping ? "&*" : "*";
            case OpDiv: "/";
            case OpSub: wrapping ? "&-" : "-";
            case OpEq: "==";
            case OpNotEq: "!=";
            case OpGt: ">";
            case OpGte: ">=";
            case OpLt: "<";
            case OpLte: "<=";
            case OpShl: "<<";
            case OpShr: ">>";
            case OpUShr: ">>>";
            case OpAnd: "&";
            case OpOr: "|";
            case OpXor: "^";
            case OpBoolAnd: "&&";
            case OpBoolOr: "||";
            case OpMod: "%";
            case _: return fail(null, "operator has no Swift lowering");
        }
    }

    /**
        Swift's binary precedence table: shifts bind tightest, then
        multiplication with `&`, then addition with `|` and `^`, then
        comparisons, then the logical pair.
    **/
    function isShift(op:Binop):Bool {
        return switch (op) {
            case OpShl | OpShr | OpUShr: true;
            case _: false;
        };
    }

    function precedenceOf(op:Binop):Int {
        return switch (op) {
            case OpBoolOr: 1;
            case OpBoolAnd: 2;
            case OpEq | OpNotEq | OpGt | OpGte | OpLt | OpLte: 3;
            case OpAdd | OpSub | OpOr | OpXor: 7;
            case OpMult | OpDiv | OpMod | OpAnd: 8;
            case OpShl | OpShr | OpUShr: 9;
            case _: 0;
        }
    }

    function associative(op:Binop):Bool {
        return switch (op) {
            case OpOr | OpXor | OpAnd | OpBoolAnd | OpBoolOr | OpAdd | OpMult: true;
            case _: false;
        }
    }

    /**
        A Float-domain Math argument. The typer widens an Int operand to
        the Float parameter implicitly; the generic min and max free
        functions infer the operand type instead, so an int variable
        crosses through the explicit Double initializer (Float under the
        f32 configuration) while a bare int literal stays as written
        because the call context converts it.
    **/
    function mathFloatArg(a:TypedExpr):String {
        if (!isIntType(emittedType(a)))
            return optionalExpr(a);
        // Every int-typed operand widens, including a bare literal: the
        // Swift binding `let b = 0` infers the 64-bit Int, and the NaN
        // guard's `.isNaN` then has no member on the integer domain.
        return intToFloatText(expr(a));
    }

    public function isIntTyped(e:TypedExpr):Bool {
        return switch (Context.follow(e.t)) {
            case TAbstract(a, _): a.get().name == "Int";
            case TLazy(f): isIntLeafType(f());
            case _: false;
        }
    }

    /** Whether the type is Int, taking a Type directly. */
    public function isIntType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TAbstract(a, _): a.get().name == "Int";
            case _: false;
        };
    }

    /** Whether the type is an unconstrained function type parameter. */
    function isTypeParameterType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().kind.match(KTypeParameter(_));
            case _: false;
        };
    }

    function localDeclarationNeedsTypeAnnotation(t:Type, init:TypedExpr, hasCoalescing:Bool = false):Bool {
        return isEmptyArrayDecl(init) // features/18: a read-only declaration bound to the mutable
            // container annotates the native Array type; Swift inference
            // would otherwise pin BoringArray and reject later read-only
            // consumption.
            || (StaticFieldHelper.isReadOnlyArrayType(t) && switch (Context.follow(init.t)) {
                case TInst(c, _): c.get().pack.length == 0 && c.get().name == "Array";
                case _: false;
            })
            || (isIntLeafType(t) && !mentionsRangeLoopVar(init))
            || isIntLiteralArrayDecl(init)
            || isBuilderCall(init)
            || isSortedTableType(t)
            || isNullLeafType(t)
            || hasCoalescing
            || (FloatPrecision.isF32() && isFloatLeafType(t))
            || (FloatPrecision.isF32() && isFloatLiteralArrayDecl(init) && containsFloatType(t));
    }

    /**
        Sorted map/set and builder types carry a value parameter Swift
        cannot infer from the comparator alone; a local declaration pins
        the full type.
    **/
    function isSortedTableType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, _):
                switch (c.get().name) {
                    case "SortedMap" | "SortedMapBuilder" | "SortedSet" | "SortedSetBuilder" | "SortedMapTable" | "SortedMapTableBuilder" | "SortedSetTable" |
                        "SortedSetTableBuilder": true;
                    case _: false;
                };
            case _: false;
        };
    }

    function isIntLeafType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TAbstract(a, _): a.get().name == "Int";
            case _: false;
        }
    }

    public function isFloatLeafType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TAbstract(a, _): a.get().name == "Float";
            case _: false;
        };
    }

    /**
        Whether the initializer is an array literal whose elements are
        float literals (a float literal, or a nested array of them).
        On the f32 configuration Swift infers such a literal as [Double];
        the declaration annotation pins [Float] instead.
    **/
    function isFloatLiteralArrayDecl(init:TypedExpr):Bool {
        return switch (stripWrap(init).expr) {
            case TArrayDecl(elems):
                for (el in elems) {
                    if (!isFloatLiteralElement(el)) {
                        return false;
                    }
                }
                true;
            case _: false;
        };
    }

    function isFloatLiteralElement(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TConst(c):
                switch (c) {
                    case TFloat(_): true;
                    case _: false;
                }
            case TArrayDecl(_): isFloatLiteralArrayDecl(e);
            case _: false;
        };
    }

    /**
        Whether a type contains Float at any nesting level (e.g. Float,
        Array<Float>, Array<Array<Float>>).
    **/
    function containsFloatType(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TAbstract(a, _): a.get().name == "Float";
            case TInst(_, params):
                for (p in params) {
                    if (containsFloatType(p))
                        return true;
                }
                false;
            case TEnum(_, params):
                for (p in params) {
                    if (containsFloatType(p))
                        return true;
                }
                false;
            case TLazy(f): containsFloatType(f());
            case _: false;
        };
    }

    /** Convert an integer expression text to the module real (Float/Double). */
    public function intToFloatText(text:String):String {
        return (FloatPrecision.isF32() ? "Float(" : "Double(") + text + ")";
    }

    /**
        The "emitted" type of an expression: the type of the value the
        generator will actually emit as text. Haxe unification types
        Int-as-Float contexts as Float while the generator still emits
        Int text for the original Int sub-expression.
     */
    public function emittedType(e:TypedExpr):Null<Type> {
        switch (stripWrap(e).expr) {
            case TConst(TInt(_)):
                return Context.getType("Int");
            case TIf(_, t, f):
                final tt = emittedType(t);
                return tt != null ? tt : emittedType(f);
            case TBinop(op, l, r):
                switch (op) {
                    case OpAdd | OpSub | OpMult | OpDiv | OpMod:
                        final lt = emittedType(l);
                        if (lt != null && isIntType(lt))
                            return lt;
                        return emittedType(r);
                    case OpEq | OpNotEq | OpGt | OpGte | OpLt | OpLte:
                        final lt = emittedType(l);
                        if (lt != null)
                            return lt;
                        return emittedType(r);
                    case _:
                }
            case TLocal(v):
                return e.t;
            case TField(_, _):
                return e.t;
            case TCall(_, _):
                return e.t;
            case TParenthesis(inner):
                return emittedType(inner);
            case TCast(inner, _):
                return emittedType(inner);
            case _:
        }
        return e.t;
    }

    function isBytesType(e:TypedExpr):Bool {
        return isBytesLeafType(e.t);
    }

    function isBytesLeafType(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): final cls = c.get(); cls.pack.join(".") == "haxe.io" && cls.name == "Bytes";
            case TType(d, _): final def = d.get(); def.pack.join(".") == "haxe.io" && def.name == "Bytes";
            case TLazy(f): isBytesLeafType(f());
            case _: false;
        }
    }

    /** Whether the initializer is an array literal with no elements. */
    function isEmptyArrayDecl(init:TypedExpr):Bool {
        return switch (stripWrap(init).expr) {
            case TArrayDecl(elems): elems.length == 0;
            case _: false;
        };
    }

    /**
        Whether the initializer is an array literal whose elements are
        integer literals (an integer literal, or a nested array of them).
        Swift infers such a literal as the 64-bit Int element type; the
        declaration annotation pins Int32 instead.
    **/
    function isIntLiteralArrayDecl(init:TypedExpr):Bool {
        return switch (stripWrap(init).expr) {
            case TArrayDecl(elems):
                for (el in elems) {
                    if (!isIntLiteralElement(el)) {
                        return false;
                    }
                }
                true;
            case _: false;
        };
    }

    function isIntLiteralElement(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TConst(c):
                switch (c) {
                    case TInt(_): true;
                    case _: false;
                }
            case TArrayDecl(_): isIntLiteralArrayDecl(e);
            case _: false;
        };
    }

    /**
        Whether a type is the Null wrapper, without `Context.follow`:
        follow unwraps Null<T> to T and would lose the optionality the
        rendering needs to see.
    **/
    function isNullLeafType(t:Null<Type>):Bool {
        if (t == null) {
            return false;
        }
        return switch (t) {
            case TAbstract(a, _): a.get().name == "Null";
            case TLazy(f): isNullLeafType(f());
            case _: false;
        };
    }

    /** Whether the initializer is a sorted-table builder factory call. */
    function isBuilderCall(init:TypedExpr):Bool {
        return switch (stripWrap(init).expr) {
            case TCall({expr: TField(_, FStatic(c, cf))}, _): final cls = c.get(); (cls.module == "std.SortedMap" || cls.module == "std.SortedSet") && cf.get()
                    .name == "builder";
            case _: false;
        };
    }

    function fieldName(fa:FieldAccess):String {
        return switch (fa) {
            case FInstance(_, _, cf): cf.get().name;
            case FStatic(_, cf): cf.get().name;
            case FAnon(cf): cf.get().name;
            case FDynamic(n): n;
            case FClosure(_, cf): cf.get().name;
            case FEnum(_, ef): ef.name;
        }
    }

    function isBytes(e:TypedExpr):Bool {
        return isBytesType(e);
    }

    function isStringBuf(e:TypedExpr):Bool {
        return PolicyQueries.isStringBuf(e);
    }

    function unwrapLambda(e:TypedExpr):Null<TFunc> {
        return PolicyQueries.unwrapLambda(e);
    }

    function lambdaBody(e:TypedExpr):TypedExpr {
        return PolicyQueries.lambdaBody(e);
    }

    function stripCast(e:TypedExpr):TypedExpr {
        return ExpressionPredicates.stripCast(e);
    }

    function isStringSubject(e:TypedExpr):Bool {
        return PolicyQueries.isStringSubject(e);
    }

    /**
        True for the empty string literal. A `split` with an empty separator
        returns one element per UTF-16 code unit, independent of platform
        pattern matching.
    **/
    function isEmptyDelimiterSplit(name:String, args:Array<TypedExpr>):Bool {
        if (name != "split" || args.length != 1)
            return false;
        return switch (stripWrap(args[0]).expr) {
            case TConst(TString(separator)): separator.length == 0;
            case _: false;
        };
    }

    /**
        The filter stage between typing and generation wraps nodes in
        TParenthesis, coercive TCast, and TMeta; structural matchers look
        through all three.
    **/
    function stripWrap(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): stripWrap(inner);
            case _: e;
        }
    }

    /**
        Threshold (UTF-16 code units) above which a non-ASCII string literal
        is emitted through a native-converting expression. Below the threshold
        it stays a bare Swift literal. Swift stores a large literal containing non-ASCII
        scalars in a non-native representation where UTF16View.count and
        index(_:offsetBy:) are O(n) per call; the generated parse loops read
        one unit at a time and degrade to O(n^2) (see engine-haxe/out/
        swift-repro/FINDINGS.md: a 1.28M-char non-ASCII literal scanned
        200k positions in ~600s, while the same parse on a native String took
        291ms). Materializing the literal into a native String once keeps
        those operations O(1). The threshold is set so ordinary literals never
        pay the Array materialization, while any literal large enough to take
        the non-native representation is caught.
    **/
    static final NATIVE_STRING_LITERAL_THRESHOLD = 1024;

    /** Emits a Swift String literal, wrapping large non-ASCII literals in a
        native-converting expression (see NATIVE_STRING_LITERAL_THRESHOLD). */
    function assetReadExpr(s:String):Null<String> {
        if (!AssetModules.shouldExternalize(imports.selfModule, s))
            return null;
        imports.foundation();
        final parts = AssetModules.externalize(imports.selfModule, s);
        final reads = [for (p in parts) {
            final stem = p.substring(0, p.length - 4);
            "(try! String(contentsOf: Bundle.main.url(forResource: \"" + stem + "\", withExtension: \"txt\")!, encoding: .utf8))";
        }];
        return reads.join(" + ");
    }

    /** Full String-literal expression, externalized when the module is an
        asset module and s is large; resident modules wrap in Array(...utf16). */
    function stringLiteralExpr(s:String):String {
        final ext = assetReadExpr(s);
        if (ext != null)
            return types.resident ? "Array((" + ext + ").utf16)" : ext;
        return types.resident ? "Array(" + quoteStringRaw(s) + ".utf16)" : quoteString(s);
    }

    function quoteString(s:String):String {
        final ext = assetReadExpr(s);
        if (ext != null)
            return ext;
        final quoted = quoteStringRaw(s);
        if (s.length >= NATIVE_STRING_LITERAL_THRESHOLD && containsNonAscii(s))
            return "String(decoding: Array(" + quoted + ".utf16), as: UTF16.self)";
        return quoted;
    }

    /** True when the string holds any scalar above 0x7F. */
    static function containsNonAscii(s:String):Bool {
        for (i in 0...s.length)
            if (s.charCodeAt(i) > 0x7F)
                return true;
        return false;
    }

    /** Emits the bare escaped Swift string literal for s. */
    function quoteStringRaw(s:String):String {
        final b = new StringBuf();
        b.addChar('"'.code);
        for (i in 0...s.length) {
            switch (s.charCodeAt(i)) {
                case 34:
                    b.add('\\"');
                case 92:
                    b.add('\\\\');
                case 10:
                    b.add('\\n');
                case 13:
                    b.add('\\r');
                case 9:
                    b.add('\\t');
                case c if (c < 32 || c == 127):
                    b.add('\\u{' + StringTools.hex(c, 4) + '}');
                case c:
                    b.addChar(c);
            }
        }
        b.addChar('"'.code);
        return b.toString();
    }

    function escapeInterpolation(s:String):String {
        final b = new StringBuf();
        for (i in 0...s.length) {
            switch (s.charCodeAt(i)) {
                case 34:
                    b.add('\\"');
                case 92:
                    b.add('\\\\');
                case 10:
                    b.add('\\n');
                case 13:
                    b.add('\\r');
                case 9:
                    b.add('\\t');
                case c if (c < 32 || c == 127):
                    b.add('\\u{' + StringTools.hex(c, 4) + '}');
                case c:
                    b.addChar(c);
            }
        }
        return b.toString();
    }

    // ------------------------------------------------------------------
    // std.Result<T, E> zero-allocation lowering
    // ------------------------------------------------------------------

    function resultCallSite(e:TypedExpr):String {
        final info = Context.getPosInfos(e.pos);
        final file = info.file;
        final slash = file.lastIndexOf("/");
        final bslash = file.lastIndexOf("\\");
        final idx = slash > bslash ? slash : bslash;
        final base = idx >= 0 ? file.substr(idx + 1) : file;
        final line = haxe.io.Path.withoutDirectory(base) + ":" + lineNumberOf(e.pos);
        return line;
    }

    function lineNumberOf(pos:haxe.macro.Expr.Position):Int {
        final info = Context.getPosInfos(pos);
        if (info.file == "" || info.min < 0)
            return 0;
        try {
            final content = sys.io.File.getContent(info.file);
            var line = 1;
            final limit = info.min < content.length ? info.min : content.length;
            for (i in 0...limit) {
                if (content.charCodeAt(i) == 10)
                    line++;
            }
            return line;
        } catch (_:Dynamic) {
            return 0;
        }
    }

    function stripResultCasts(e:TypedExpr):TypedExpr {
        var cur = e;
        while (cur != null) {
            switch (cur.expr) {
                case TMeta(_, inner) | TParenthesis(inner) | TCast(inner, null):
                    cur = inner;
                case _:
                    break;
            }
        }
        return cur;
    }

    function isStdResultCtorCall(e:TypedExpr):Null<{isOk:Bool, arg:TypedExpr}> {
        final inner = stripResultCasts(e);
        return switch (inner.expr) {
            case TCall(fn, args) if (args.length == 1):
                switch (stripResultCasts(fn).expr) {
                    case TField(_, FEnum(en, ef)) if (SwiftType.isStdResultEnum(en.get())):
                        {isOk: ef.name == "Ok", arg: args[0]};
                    case _: null;
                }
            case _: null;
        };
    }

    function isDirectResultCall(e:TypedExpr):Bool {
        final inner = stripResultCasts(e);
        return switch (inner.expr) {
            case TCall(fn, _):
                switch (stripResultCasts(fn).expr) {
                    case TField(_, FStatic(c, cf)):
                        SwiftFallibility.isResultReturning(c.get().module, c.get().name, cf.get().name, true);
                    case TField(_, FInstance(c, _, cf)):
                        SwiftFallibility.isResultReturning(c.get().module, c.get().name, cf.get().name, false)
                            || (switch (Context.follow(cf.get().type)) {
                                case TFun(_, ret): SwiftType.isStdResultType(ret);
                                case _: false;
                            });
                    case TLocal(v):
                        switch (Context.follow(v.t)) {
                            case TFun(_, ret) if (SwiftType.isStdResultType(ret)): true;
                            case _: false;
                        }
                    case _: false;
                }
            case _: false;
        };
    }

    function resultReturnLines(ret:TypedExpr, depth:Int):Array<String> {
        final ctor = isStdResultCtorCall(ret);
        if (ctor != null) {
            if (ctor.isOk) {
                final rp = currentReturnType != null ? SwiftType.stdResultParams(currentReturnType) : null;
                final okType = rp != null ? rp.ok : null;
                final tryKw = containsThrowingCall(ctor.arg) ? "try " : "";
                final retText = if (okType != null && StaticFieldHelper.isReadOnlyArrayType(okType)) {
                    arrayBoundaryText(ctor.arg, okType);
                } else if (okType != null && !isNullLeafType(okType) && isNarrowedLocalRead(ctor.arg)) {
                    narrowedLocalText(ctor.arg);
                } else if (okType != null && !isNullLeafType(okType) && isNullLeafType(ctor.arg.t) && swiftPresence(ctor.arg) != Present) {
                    SwiftCoerce.coerce({ text: expr(ctor.arg), storage: null, presence: MaybeAbsent, errorDomain: null, unit: null, origin: null, pos: ctor.arg.pos },
                        { type: okType, admitsAbsence: false, role: Return(""), errorSlot: null });
                } else if (okType != null && isIntType(emittedType(ctor.arg)) && isFloatLeafType(okType)) {
                    intToFloatText(expr(ctor.arg));
                } else {
                    expr(ctor.arg);
                };
                return [indent(depth) + "return " + tryKw + retText];
            }
            imports.runtime("BoringThrownErr");
            final tryKw = containsThrowingCall(ctor.arg) ? "try " : "";
            return [indent(depth) + "throw BoringThrownErr(payload: " + tryKw + expr(ctor.arg) + ", origin: \"" + resultCallSite(ret) + "\")"];
        }
        final prop = resultPropagationInfo(ret);
        if (prop != null) {
            final tmpLines = resultPropCallLines("__res", prop, depth, true);
            return tmpLines;
        }
        if (isDirectResultCall(ret)) {
            return [indent(depth) + "return try " + expr(stripResultCasts(ret))];
        }
        imports.runtime("BoringThrownErr");
        final rendered = expr(ret);
        return [
            indent(depth) + "switch " + rendered + " {",
            indent(depth) + "case .ok(let __v):",
            indent(depth + 1) + "return __v",
            indent(depth) + "case .err(let __e):",
            indent(depth + 1) + "throw BoringThrownErr(payload: __e, origin: \"" + resultCallSite(ret) + "\")",
            indent(depth) + "}"
        ];
    }

    function resultPropagationInfo(e:TypedExpr):Null<{preamble:Array<TypedExpr>, callExpr:TypedExpr, mapFn:Null<TypedExpr>, errType:Type, okType:Type, pos:haxe.macro.Expr.Position}> {
        final inner = stripResultCasts(e);
        if (currentReturnType == null || !SwiftType.isStdResultType(currentReturnType)) {
            return null;
        }
        var tempId = -1;
        var initExpr:Null<TypedExpr> = null;
        var swExpr:Null<TypedExpr> = null;
        switch (inner.expr) {
            case TBlock(stmts) if (stmts.length == 2):
                switch (stmts[0].expr) {
                    case TVar(v, init) if (init != null && SwiftType.isStdResultType(v.t)):
                        tempId = v.id;
                        initExpr = init;
                    case _: return null;
                }
                swExpr = stripResultCasts(stmts[1]);
            case TSwitch(_, _, _):
                swExpr = inner;
            case _:
                return null;
        }
        final swParts = switch (swExpr.expr) {
            case TSwitch(subj, cases, def) if (def == null && cases.length == 2):
                {subj: stripResultCasts(subj), cases: cases};
            case _: return null;
        };
        final subjectInner = switch (swParts.subj.expr) {
            case TEnumIndex(x): stripResultCasts(x);
            case _: swParts.subj;
        };
        if (tempId >= 0) {
            switch (subjectInner.expr) {
                case TLocal(v) if (v.id == tempId):
                case _: return null;
            }
        } else {
            initExpr = subjectInner;
        }
        final resParams = SwiftType.stdResultParams(initExpr.t);
        if (resParams == null) {
            return null;
        }
        // Identify Ok (index 0) and Err (index 1) arms.
        var okCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        var errCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        for (c in swParts.cases) {
            if (c.values.length != 1)
                return null;
            switch (stripResultCasts(c.values[0]).expr) {
                case TConst(TInt(0)): okCase = c;
                case TConst(TInt(1)): errCase = c;
                case _: return null;
            }
        }
        if (okCase == null || errCase == null)
            return null;
        // Verify Ok arm returns the extracted payload directly.
        if (!isOkPassThroughArm(okCase.expr))
            return null;
        // Verify Err arm is `return Err(e)` or `return Err(mapFn(e))`.
        final errMatch = matchErrReturnArm(errCase.expr);
        if (errMatch == null)
            return null;
        // Split initExpr into optional preamble statements + final callExpr.
        final preamble:Array<TypedExpr> = [];
        var callExpr = stripResultCasts(initExpr);
        switch (callExpr.expr) {
            case TBlock(initStmts) if (initStmts.length >= 1):
                for (i in 0...initStmts.length - 1)
                    preamble.push(initStmts[i]);
                callExpr = stripResultCasts(initStmts[initStmts.length - 1]);
            case _:
        }
        return {
            preamble: preamble,
            callExpr: callExpr,
            mapFn: errMatch.mapFn,
            errType: resParams.err,
            okType: resParams.ok,
            pos: e.pos
        };
    }

    function flattenResultStmts(arm:TypedExpr):Array<TypedExpr> {
        final out:Array<TypedExpr> = [];
        function walk(x:TypedExpr):Void {
            final cur = stripResultCasts(x);
            switch (cur.expr) {
                case TBlock(stmts):
                    for (s in stmts)
                        walk(s);
                case _:
                    out.push(cur);
            }
        }
        walk(arm);
        return out;
    }

    function isOkPassThroughArm(arm:TypedExpr):Bool {
        final stmts = flattenResultStmts(arm);
        if (stmts.length == 0)
            return false;
        final aliases = new Map<Int, Bool>();
        for (i in 0...stmts.length - 1) {
            switch (stmts[i].expr) {
                case TVar(v, init) if (init != null):
                    switch (stripResultCasts(init).expr) {
                        case TEnumParameter(_, ef, 0) if (ef.name == "Ok"):
                            aliases.set(v.id, true);
                        case TLocal(src) if (aliases.exists(src.id)):
                            aliases.set(v.id, true);
                        case _: return false;
                    }
                case _: return false;
            }
        }
        final last = stripResultCasts(stmts[stmts.length - 1]);
        return switch (last.expr) {
            case TLocal(v) if (aliases.exists(v.id)): true;
            case TEnumParameter(_, ef, 0) if (ef.name == "Ok"): true;
            case _: false;
        };
    }

    function matchErrReturnArm(arm:TypedExpr):Null<{mapFn:Null<TypedExpr>}> {
        final stmts = flattenResultStmts(arm);
        if (stmts.length == 0)
            return null;
        final aliases = new Map<Int, Bool>();
        for (i in 0...stmts.length - 1) {
            switch (stmts[i].expr) {
                case TVar(v, init) if (init != null):
                    switch (stripResultCasts(init).expr) {
                        case TEnumParameter(_, ef, 0) if (ef.name == "Err"):
                            aliases.set(v.id, true);
                        case TLocal(src) if (aliases.exists(src.id)):
                            aliases.set(v.id, true);
                        case _: return null;
                    }
                case _: return null;
            }
        }
        final last = stripResultCasts(stmts[stmts.length - 1]);
        return switch (last.expr) {
            case TReturn(ret) if (ret != null):
                final ctor = isStdResultCtorCall(ret);
                if (ctor == null || ctor.isOk)
                    return null;
                final errArg = stripResultCasts(ctor.arg);
                switch (errArg.expr) {
                    case TLocal(v) if (aliases.exists(v.id)):
                        {mapFn: null};
                    case TEnumParameter(_, ef, 0) if (ef.name == "Err"):
                        {mapFn: null};
                    case TCall(mapFn, args) if (args.length == 1):
                        final a0 = stripResultCasts(args[0]);
                        switch (a0.expr) {
                            case TLocal(v) if (aliases.exists(v.id)):
                                {mapFn: stripResultCasts(mapFn)};
                            case TEnumParameter(_, ef, 0) if (ef.name == "Err"):
                                {mapFn: stripResultCasts(mapFn)};
                            case _: null;
                        }
                    case _: null;
                }
            case _: null;
        };
    }

    function renderResultMapper(mapFn:TypedExpr, payloadExpr:String, errType:Type):String {
        return switch (stripResultCasts(mapFn).expr) {
            case TField(_, FEnum(en, ef)):
                final enumDef = en.get();
                imports.type(enumDef.module, enumDef.name);
                final names = payloadNames(ef);
                final pname = names.length > 0 ? names[0] : "v0";
                enumDef.name + "." + SwiftDecl.lowerFirst(ef.name) + "(" + pname + ": " + payloadExpr + ")";
            case TFunction(f) if (f.args.length == 1):
                final paramName = f.args[0].v.name;
                final retType = types.of(f.t);
                "({ (" + paramName + ": " + types.of(errType) + ") -> " + retType + " in " + functionLiteralBodyText(f) + " })(" + payloadExpr + ")";
            case _:
                expr(mapFn) + "(" + payloadExpr + ")";
        };
    }

    function functionLiteralBodyText(f:TFunc):String {
        final stmts = statementsOf(f.expr);
        if (stmts.length == 1) {
            switch (stmts[0].expr) {
                case TReturn(r) if (r != null):
                    return "return " + expr(r);
                case _:
            }
        }
        return blockLines(stmts, 1).join("\n");
    }

    function resultPropBindingLines(v:TVar, prop:{preamble:Array<TypedExpr>, callExpr:TypedExpr, mapFn:Null<TypedExpr>, errType:Type, okType:Type, pos:haxe.macro.Expr.Position}, depth:Int):Array<String> {
        final out:Array<String> = [];
        for (p in prop.preamble) {
            for (line in stmtLines(p, depth))
                out.push(line);
        }
        final kw = mutated.exists(v.id) ? "var" : "let";
        final prevSuppress = suppressHostEdgeCapture;
        suppressHostEdgeCapture = true;
        final callText = expr(prop.callExpr);
        suppressHostEdgeCapture = prevSuppress;
        if (prop.mapFn == null) {
            out.push(indent(depth) + kw + " " + localName(v) + " = try " + callText);
            return out;
        }
        imports.runtime("BoringThrownErr");
        final okSwift = types.of(prop.okType);
        final errSwift = types.of(prop.errType);
        final mapped = renderResultMapper(prop.mapFn, "__ex.payload as! " + errSwift, prop.errType);
        final site = resultCallSite({expr: prop.callExpr.expr, pos: prop.pos, t: prop.callExpr.t});
        out.push(indent(depth) + kw + " " + localName(v) + ": " + okSwift);
        out.push(indent(depth) + "do {");
        out.push(indent(depth + 1) + localName(v) + " = try " + callText);
        out.push(indent(depth) + "} catch let __ex as BoringThrownErr {");
        out.push(indent(depth + 1) + "_ = __ex.pushTrace(\"" + site + "\")");
        out.push(indent(depth + 1) + "throw BoringThrownErr(payload: " + mapped + ", origin: __ex.origin, trail: __ex.trail)");
        out.push(indent(depth) + "}");
        return out;
    }

    function resultPropCallLines(name:String, prop:{preamble:Array<TypedExpr>, callExpr:TypedExpr, mapFn:Null<TypedExpr>, errType:Type, okType:Type, pos:haxe.macro.Expr.Position}, depth:Int, isReturn:Bool):Array<String> {
        final out:Array<String> = [];
        for (p in prop.preamble) {
            for (line in stmtLines(p, depth))
                out.push(line);
        }
        final prevSuppress = suppressHostEdgeCapture;
        suppressHostEdgeCapture = true;
        final callText = expr(prop.callExpr);
        suppressHostEdgeCapture = prevSuppress;
        if (prop.mapFn == null) {
            out.push(indent(depth) + (isReturn ? "return " : "let " + name + " = ") + "try " + callText);
            return out;
        }
        imports.runtime("BoringThrownErr");
        final errSwift = types.of(prop.errType);
        final mapped = renderResultMapper(prop.mapFn, "__ex.payload as! " + errSwift, prop.errType);
        final site = resultCallSite({expr: prop.callExpr.expr, pos: prop.pos, t: prop.callExpr.t});
        out.push(indent(depth) + "do {");
        out.push(indent(depth + 1) + (isReturn ? "return " : name + " = ") + "try " + callText);
        out.push(indent(depth) + "} catch let __ex as BoringThrownErr {");
        out.push(indent(depth + 1) + "_ = __ex.pushTrace(\"" + site + "\")");
        out.push(indent(depth + 1) + "throw BoringThrownErr(payload: " + mapped + ", origin: __ex.origin, trail: __ex.trail)");
        out.push(indent(depth) + "}");
        return out;
    }

    function containsResultProp(e:TypedExpr):Bool {
        var found = false;
        function walk(x:TypedExpr) {
            if (found)
                return;
            if (resultPropagationInfo(x) != null) {
                found = true;
                return;
            }
            switch (x.expr) {
                case TTry(_, _) | TFunction(_):
                    return;
                case _:
                    TypedExprTools.iter(x, walk);
            }
        }
        walk(e);
        return found;
    }

    function resultPropExpr(prop:{preamble:Array<TypedExpr>, callExpr:TypedExpr, mapFn:Null<TypedExpr>, errType:Type, okType:Type, pos:haxe.macro.Expr.Position}):String {
        if (prop.preamble.length == 0 && prop.mapFn == null) {
            return suppressResultPropTryDepth > 0 ? expr(prop.callExpr) : "(try " + expr(prop.callExpr) + ")";
        }
        final okSwift = types.of(prop.okType);
        final prevSuppressTry = suppressResultPropTryDepth;
        suppressResultPropTryDepth = 0;
        final lines = resultPropCallLines("__v", prop, 1, true);
        suppressResultPropTryDepth = prevSuppressTry;
        final open = suppressResultPropTryDepth > 0 ? "({ () throws -> " + okSwift + " in" : "try ({ () throws -> " + okSwift + " in";
        final out = [open];
        for (line in lines)
            out.push(line);
        out.push("})()");
        return out.join("\n");
    }

    function indent(depth:Int):String {
        final b = new StringBuf();
        for (i in 0...depth) {
            b.add("    ");
        }
        return b.toString();
    }

    function fail(e:Null<TypedExpr>, message:String):Dynamic {
        final pos = e != null ? e.pos : Context.currentPos();
        Context.error("swift target: " + message, pos);
        return null;
    }
}
#end

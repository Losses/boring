package kotlincompiler;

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
import CompilationUnits;
import ExpressionPredicates;
import PolicyQueries;
import SourceLocalPresenceAnalysis;
import SourceLocalPresenceAnalysis.SourceLocalPresenceFacts;
import SourceLocalPresenceAnalysis.SourceFactAvailability;
import SourceLocalPresenceAnalysis.SourcePresence;
import SourceLocalPresenceAnalysis.SourceCaptureSummaryKind;
import kotlincompiler.KotlinPreparedFunction.KotlinBodyContext;
import kotlincompiler.KotlinPreparedFunction.KotlinDeclarationStorage;
import kotlincompiler.KotlinPreparedFunction.EmitterState;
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
import SourceComparisonAnalysis;
import SourceComparisonAnalysis.SourceComparisonRequest;
import SourceComparisonAnalysis.SourceAdmissionResult;
import EmitSink;
import LoweredValue.Lowered;
import LoweredValue.Presence;
import Destination;
import Destination.DestinationRole;

/**
    Statement and expression lowering from the Haxe typed AST to Kotlin.
**/
class KotlinExpr {
    // EnumCycleDetector classification is shared by PolicyQueries.
    final imports:KotlinImports;
    final types:KotlinType;
    final state:KotlinEmissionState;

    /** True while emitting a function whose return type is ReadOnlyArray. */
    var decodeBoundary:Bool = false;

    /** True while rendering an expression used to initialize a writable array. */
    var mutableArrayAccess:Bool = false;

    /** Locals whose array values are modified through indexed assignment. */
    final mutableArrayLocals:Map<Int, Bool> = [];
    /** True while lowering a value position that expects a function type. */
    var functionTypeExpected:Bool = false;

    /** Enum-capture locals mapped to the payload expression they stand for. */
    final subst:Map<Int, String> = [];

    /** Catch variables of the region being lowered; features/06 catch-site lowering. */
    final catchVars:Map<Int, Bool> = [];

    /** Locals reassigned after their declaration; emitted with var. */
    final mutated:Map<Int, Bool> = [];

    /** Fill arrays returning as asList() when decodeBoundary holds. */
    final asListReturn:Map<Int, String> = [];

    /** Local functions returning std.Result lowered to unboxed T + throw _BoringErr. */
    final directResultLocals:Map<Int, Bool> = [];

    /** Locals backed by the FPHelper high/low boundary object. */
    final fpInt64Halves:Map<Int, Bool> = [];

    /** Names used by parameters and locals; generated names avoid them. */
    final usedNames:Map<String, Bool> = [];

    final hiddenNames:Map<Int, String> = [];

    /** Rendered local names already assigned in the current function. */
    final localNames:Map<Int, String> = [];
    final emittedLocalNames:Map<String, Int> = [];

    /** Active runtime renderers for cyclic enum stringification. */
    final enumStringNaming:EnumStringHelperNaming = new EnumStringHelperNaming();


    static final nullInitializedFields:Map<String, Bool> = [];

    public static function registerNullInitializedField(key:String):Void {
        nullInitializedFields.set(key, true);
    }

    /** A Condition destination for P1 migration sites. */
    static function conditionDest():Destination {
        return {type: null, admitsAbsence: false, role: Condition, errorSlot: null};
    }

    /** An ArithmeticOperand destination for P2.1 migration sites. */
    static function arithmeticOperandDest(admitsAbsence:Bool):Destination {
        return {type: null, admitsAbsence: admitsAbsence, role: ArithmeticOperand, errorSlot: null};
    }

    /** A RangeBound destination for P2.2 migration sites. */
    static function rangeBoundDest():Destination {
        return {type: null, admitsAbsence: false, role: RangeBound, errorSlot: null};
    }

    /** An Argument destination for P2.4 migration sites. admitsAbsence is
        read from the callee parameter type (an Any? parameter preserves a
        nullable argument), never from the argument's own type. */
    static function argumentDest(param:String, admitsAbsence:Bool):Destination {
        return {type: null, admitsAbsence: admitsAbsence, role: Argument(param), errorSlot: null};
    }

    /** A Receiver destination for P2.5 migration sites: instanceField
        member access (Property/Length, access operator . / ?.) and
        charCodeAt receiver capture (Method, !! extraction). */
    static function receiverDest(memberKind:String):Destination {
        return {type: null, admitsAbsence: false, role: Receiver(memberKind), errorSlot: null};
    }

    /** An Assignment destination for P2.3 migration sites. */
    static function assignmentDest(target:String, admitsAbsence:Bool):Destination {
        return {type: null, admitsAbsence: admitsAbsence, role: Assignment(target), errorSlot: null};
    }

    /** A StringConcatArgument destination for P2.6 migration sites: a
        binary + operand whose caller already encoded the "needs !!"
        extraction into presence (null-initialized storage) and marked a
        safe-call chain in storage for the ?.plus decision. */
    static function stringConcatArgumentDest():Destination {
        return {type: null, admitsAbsence: true, role: StringConcatArgument, errorSlot: null};
    }

    /** A Return destination for P2.7 migration sites: the returned value must
        satisfy the current function/lambda return type, read from the
        P1 rebound return type. admitsAbsence follows Null<T> and safe-call
        widened returns, so a non-null return type extracts a nullable value
        with "!!". The destination payload is empty because coerce/roleTag address
        the role by constructor name and only admitsAbsence drives the
        extraction (see roleTag / parseAblateRole). */
    static function returnDest(admitsAbsence:Bool):Destination {
        return {type: null, admitsAbsence: admitsAbsence, role: Return(""), errorSlot: null};
    }

    /** Field reads proven non-null by a dominating null check. */
    final nonNullFields:Map<String, Bool> = [];

    /** Enum locals narrowed to a constructor by the active switch arm. */
    final enumVariants:Map<Int, String> = [];

    /** Binop expressions whose rendered operands already widened to Float,
        so the rendered result is Float and an outer widening at a call or
        assignment boundary would repeat the conversion. Keyed by source
        position. (WideningIdempotence) */
    final floatRenderedBinops:Map<String, Bool> = [];

    final enumVariantExpressions:Map<String, String> = [];

    var hiddenCounter:Int = 0;

    /** Fresh names for the trailing-unit reads of stdlib/08 checks. */
    var stringBufTailCounter:Int = 0;

    /** Fresh names for the operands an Array growth guard binds. */
    var arrayGrowthCounter:Int = 0;

    /** Constructor parameter name -> rendered argument, for coalescing defaults that read an earlier parameter. */
    var constructorParameterValues:Null<Map<String, String>> = null;

    /**
        Rendered call-site argument text per callee parameter name, for the
        duration of one call-site argument list. A coalescing default that
        reads an earlier parameter cannot be materialized as a bare parameter
        name, because that name is not in scope outside the callee body; the
        call site substitutes the argument actually passed for the parameter.
     **/
    var callParameterValues:Null<Map<String, String>> = null;

    /** Function context used to distinguish a sanctioned coalescing site. */
    var currentClass:Null<ClassType> = null;

    var currentField:Null<String> = null;
    var currentLocalName:Null<String> = null;

    /** Return type of the function currently being lowered; null outside function context. */
    var currentReturnType:Null<Type> = null;

    /** Whether the declaration was widened because its body preserves a safe-call result. */
    var currentReturnAllowsNullable:Bool = false;

    /** Whether bare returns are being lowered inside the synthesized test runner lambda. */
    var inTestRunnerLambda:Bool = false;

    /** The prepared body whose facts and declaration storage are being read. */
    var prepared:Null<KotlinPreparedFunction> = null;

    public function new(imports:KotlinImports, types:KotlinType, state:KotlinEmissionState) {
        this.imports = imports;
        this.types = types;
        this.state = state;
    }

    public function setTestRunnerLambda(enabled:Bool):Void {
        inTestRunnerLambda = enabled;
    }

    public function reserveName(name:String):Void {
        usedNames.set(name, true);
    }

    /** Binds a local to a rendered name; pattern captures adopt the payload argument name this way. */
    public function bindLocalName(v:TVar, name:String):Void {
        subst.set(v.id, name);
    }

    /** The rendered name of a local, if a binding was recorded. */
    public function boundNameOf(v:TVar):Null<String> {
        return subst.get(v.id);
    }

    public function resetLocalNames():Void {
        hiddenNames.clear();
        localNames.clear();
        emittedLocalNames.clear();
    }

    public function setDecodeBoundary(value:Bool):Void {
        decodeBoundary = value;
    }

    public function setFunctionTypeExpected(value:Bool):Void {
        functionTypeExpected = value;
    }


    public function rawArrayExpression(e:TypedExpr, wrapper:String):String {
        return switch (stripWrap(e).expr) {
            case TArrayDecl(elements): wrapper + "(" + [for (x in elements) expr(x)].join(", ") + ")";
            case _: rawExpression(e);
        };
    }

    function coalescingSiteFor(e:TypedExpr):Null<{parameter:String, defaultExpr:TypedExpr, valueExpr:TypedExpr}> {
        if (currentClass == null || currentField == null)
            return null;
        final site = DefaultArgExpander.coalescingSite(e);
        final value = currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, currentLocalName,
            site == null ? "" : site.parameter) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, site == null ? "" : site.parameter);
        if (site == null)
            return null;
        if (value == null && !DefaultArgExpander.isNormalizationSource(site.defaultExpr.pos))
            return null;
        return site;
    }

    public function defaultArgText(value:DefaultArgExpander.DefaultArgValue, targetType:Type):String {
        return switch (value) {
            case VInt(v): isFloatExpectedType(targetType) ? intToFloatText(Std.string(v)) : Std.string(v);
            case VFloat(s): floatLiteral(s);
            case VString(s): quoteString(s);
            case VBool(b): b ? "true" : "false";
            case VNull: "null";
            case VEnum(enumRef, enumField): types.of(Type.TEnum(enumRef, [])) + "." + enumField.name;
            case VCoalescing(coalescing): coalescingDefaultText(coalescing, targetType);
        };
    }

    public function coalescingDefaultText(value:DefaultArgExpander.CoalescingDefaultValue, targetType:Type):String {
        return switch (value) {
            case CInt(v): isFloatExpectedType(targetType) ? intToFloatText(Std.string(v)) : Std.string(v);
            case CFloat(s): floatLiteral(s);
            case CString(s): quoteString(s);
            case CBool(b): b ? "true" : "false";
            case CNull: "null";
            case CEmptyArray:
                final element = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                    case TInst(_, params) if (params.length > 0): types.of(params[0]);
                    case TAbstract(a, params) if (a.get().name == "ReadOnlyArray" && params.length > 0): types.of(params[0]);
                    case _: "Nothing";
                };
                "mutableListOf<" + element + ">()";
            case CEmptyMap: "mutableMapOf()";
            case CPositiveInfinity: FloatPrecision.isF32() ? "Float.POSITIVE_INFINITY" : "Double.POSITIVE_INFINITY";
            case CNegativeInfinity: FloatPrecision.isF32() ? "Float.NEGATIVE_INFINITY" : "Double.NEGATIVE_INFINITY";
            case CEnum(enumRef, enumField): types.of(Type.TEnum(enumRef, [])) + "." + enumField.name;
            case CParameterRead(name):
                final bound = callParameterValues != null && callParameterValues.exists(name) ? callParameterValues.get(name) : (constructorParameterValues != null
                    && constructorParameterValues.exists(name) ? constructorParameterValues.get(name) : null);
                bound != null ? bound : KotlinNameEscape.escape(name);
            case CInstanceFieldRead(name): "this." + KotlinNameEscape.escape(name);
            case CLocalRead(name): KotlinNameEscape.escape(name);
            case CFieldAccess(CParameterRead(staticPath), ""): constructorParameterValues != null && constructorParameterValues.exists(staticPath) ? constructorParameterValues.get(staticPath) : coalescingStaticFieldText(staticPath);
            case CFieldAccess(receiver, fieldName): coalescingDefaultText(receiver, targetType)
                + "."
                + KotlinNameEscape.escape(fieldName == "length" ? "size" : fieldName);
            case CMethodCall(receiver, methodName, args):
                coalescingDefaultText(receiver, targetType)
                + "."
                + KotlinNameEscape.escape(kotlinMethodName(methodName))
                + "("
                + [for (a in args) coalescingDefaultText(a, targetType)].join(", ") + ")";
            case CStaticCall(modulePath, className, methodName, args):
                coalescingStaticCallText(modulePath, className, methodName, args, targetType);
            case CConditional(c, t, f):
                "if ("
                + coalescingDefaultText(c, targetType)
                + ") "
                + coalescingDefaultText(t, targetType)
                + " else "
                + coalescingDefaultText(f, targetType);
            case CBinaryOp(op, left, right):
                coalescingDefaultText(left, targetType)
                + " "
                + opStr(op)
                + " "
                + coalescingDefaultText(right, targetType);
            case CConstructorCall(modulePath, name, args):
                imports.requireType(modulePath, name);
                name + "(" + [for (a in args) coalescingDefaultText(a, targetType)].join(", ") + ")";
        };
    }

    function coalescingStaticCallText(modulePath:String, className:String, methodName:String, args:Array<DefaultArgExpander.CoalescingDefaultValue>,
            targetType:Type):String {
        final rendered = [for (a in args) coalescingDefaultText(a, targetType)].join(", ");
        if (modulePath == "std.SortedMap" && methodName == "builder") {
            final key = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            };
            final value = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 1): params[1];
                case _: null;
            };
            imports.requireType("std.SortedMap", "SortedTable");
            return "SortedTable.mapBuilder<"
                + types.of(key)
                + ", "
                + types.of(value)
                + ">("
                + sortedComparator("std.SortedMap", key, Context.currentPos())
                + ")";
        }
        if (modulePath == "std.SortedSet" && methodName == "builder") {
            final key = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            };
            imports.requireType("std.SortedSet", "SortedTable");
            return "SortedTable.setBuilder<" + types.of(key) + ">(" + sortedComparator("std.SortedSet", key, Context.currentPos()) + ")";
        }
        imports.requireType(modulePath, className);
        return className + "." + methodName + "(" + rendered + ")";
    }

    /**
        Renders a sanctioned coalescing default in a constructor-call context,
        resolving reads of earlier constructor parameters against the actual
        call arguments (mirrors Dart's constructorCoalescingText). A bare
        parameter read like `kind` in `locale = if (kind == Bopomofo) ...`
        is only in scope inside the class, so the call site substitutes
        the argument actually passed for that parameter.
     */
    function constructorCoalescingText(value:DefaultArgExpander.CoalescingDefaultValue, targetType:Type, cls:ClassType, args:Array<TypedExpr>):String {
        return switch (value) {
            case CParameterRead(name):
                final parameterIndex = switch (cls.constructor == null ? null : Context.follow(cls.constructor.get().type)) {
                    case TFun(values, _):
                        var found = -1;
                        for (i in 0...values.length)
                            if (values[i].name == name) found = i;
                        found;
                    case _: -1;
                };
                parameterIndex >= 0 && parameterIndex < args.length ? expr(args[parameterIndex]) : KotlinNameEscape.escape(name);
            case CConditional(c, ifTrue, ifFalse):
                "if ("
                + constructorCoalescingText(c, targetType, cls, args)
                + ") "
                + constructorCoalescingText(ifTrue, targetType, cls, args)
                + " else "
                + constructorCoalescingText(ifFalse, targetType, cls, args);
            case CFieldAccess(CParameterRead(staticPath), ""):
                coalescingStaticFieldText(staticPath);
            case CFieldAccess(receiver, fieldName):
                final renderedReceiver = constructorCoalescingText(receiver, targetType, cls, args);
                fieldName.length == 0 ? renderedReceiver : renderedReceiver + "." + KotlinNameEscape.escape(fieldName == "length" ? "size" : fieldName);
            case CMethodCall(receiver, methodName, callArgs):
                constructorCoalescingText(receiver, targetType, cls, args)
                + "."
                + KotlinNameEscape.escape(kotlinMethodName(methodName))
                + "("
                + [for (a in callArgs) constructorCoalescingText(a, targetType, cls, args)].join(", ")
                + ")";
            case CBinaryOp(op, left, right):
                constructorCoalescingText(left, targetType, cls, args)
                + " "
                + opStr(op)
                + " "
                + constructorCoalescingText(right, targetType, cls, args);
            case CConstructorCall(modulePath, name, callArgs):
                imports.requireType(modulePath, name);
                name + "(" + [for (a in callArgs) constructorCoalescingText(a, targetType, cls, args)].join(", ") + ")";
            case CStaticCall(modulePath, className, methodName, callArgs):
                constructorStaticCallText(modulePath, className, methodName, callArgs, targetType, cls, args);
            default: coalescingDefaultText(value, targetType);
        };
    }

    function constructorDefaultText(value:DefaultArgExpander.DefaultArgValue, targetType:Type, cls:ClassType, args:Array<TypedExpr>):String {
        return switch (value) {
            case VCoalescing(coalescing): constructorCoalescingText(coalescing, targetType, cls, args);
            default: defaultArgText(value, targetType);
        };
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
                default:
            }
        } catch (_:Dynamic) {}
        return path;
    }

    /**
        Static-call rendering inside a constructor coalescing default. Mirrors
        coalescingStaticCallText but resolves the call's own arguments through
        constructorCoalescingText so a parameter read (e.g. `region` in
        `PunctuationGluePlacements.forRegion(region)`) substitutes the actual
        constructor argument.
     */
    function constructorStaticCallText(modulePath:String, className:String, methodName:String, args:Array<DefaultArgExpander.CoalescingDefaultValue>,
            targetType:Type, cls:ClassType, ctorArgs:Array<TypedExpr>):String {
        final rendered = [for (a in args) constructorCoalescingText(a, targetType, cls, ctorArgs)].join(", ");
        if (modulePath == "std.SortedMap" && methodName == "builder") {
            final key = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            };
            final value = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 1): params[1];
                case _: null;
            };
            imports.requireType("std.SortedMap", "SortedTable");
            return "SortedTable.mapBuilder<"
                + types.of(key)
                + ", "
                + types.of(value)
                + ">("
                + sortedComparator("std.SortedMap", key, Context.currentPos())
                + ")";
        }
        if (modulePath == "std.SortedSet" && methodName == "builder") {
            final key = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            };
            imports.requireType("std.SortedSet", "SortedTable");
            return "SortedTable.setBuilder<" + types.of(key) + ">(" + sortedComparator("std.SortedSet", key, Context.currentPos()) + ")";
        }
        imports.requireType(modulePath, className);
        return className + "." + methodName + "(" + rendered + ")";
    }

    static function kotlinMethodName(name:String):String {
        return switch (name) {
            case "toUpperCase": "uppercase";
            case "toLowerCase": "lowercase";
            default: name;
        };
    }

    static function opStr(op:Binop):String {
        return switch (op) {
            case OpAdd: "+";
            case OpMult: "*";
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
            case OpShl: "shl";
            case OpShr: "shr";
            case OpXor: "xor";
            case OpAssign: "=";
            case _: "?";
        };
    }

    // ------------------------------------------------------------------
    // Function bodies
    // ------------------------------------------------------------------

    /** True when the block's last statement always exits.

        This is the printer's branch merge test. Replacing it with the
        reachability facts the analysis records is a named remaining consumer. */
    function blockTerminates(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TBlock(stmts): stmts.length > 0 && stmtTerminates(stmts[stmts.length - 1]);
            case _: stmtTerminates(e);
        }
    }

    function stmtTerminates(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TReturn(_) | TThrow(_): true;
            case TBlock(stmts): stmts.length > 0 && stmtTerminates(stmts[stmts.length - 1]);
            case _: false;
        }
    }

    // ------------------------------------------------------------------
    // Prepared body
    // ------------------------------------------------------------------

    /**
        Prepares one member body: the expansions, declaration fusion, the
        mutation scan, and the source facts. The declaration storage pass and
        the return-shape decision run later, inside the prepared scope, so
        their queries see this artifact.
    **/
    public function prepareSource(cls:ClassType, f:ClassFuncData, context:KotlinBodyContext):KotlinPreparedFunction {
        if (f.expr == null) {
            Context.error("function field has no body to lower", f.field.pos);
        }
        DefaultArgExpander.completeRootExprForKotlin(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        // Fuse declaration-plus-assignment pairs before the mutation scan.
        // The typer lowers abstract-inline receiver bindings as `TVar(v,
        // null)` followed by an assignment; the fused initializer is the
        // declaration's own initialization, so the scan must not read it as
        // a reassignment.
        final fusedRoot = fuseWithin(f.expr);
        scanLocals(fusedRoot);
        final parameters:Array<{binding:Int, written:Null<Type>}> = [];
        for (argument in f.args)
            if (argument.tvar != null)
                parameters.push({binding: argument.tvar.id, written: argument.tvar.t});
        final source = SourceLocalPresenceAnalysis.prepare({
            body: fusedRoot,
            parameters: parameters,
            outerCapturedWrites: [],
            outerSummaryKind: SourceCaptureSummaryKind.EnclosingAssignsNothing,
            outerCaptureFacts: []
        });
        tracePreparedRoot(fusedRoot, source, f.field.name, context);
        final declaredReturn = switch (Context.follow(f.field.type)) {
            case TFun(_, ret): ret;
            case _: null;
        };
        return new KotlinPreparedFunction(fusedRoot, source, context, declaredReturn, scanBodyWrites(fusedRoot), scanClosureWrites(fusedRoot));
    }

    /** Fixture-only evidence from the exact root the production emitter owns. */
    function tracePreparedRoot(root:TypedExpr, facts:SourceLocalPresenceFacts, field:String, context:KotlinBodyContext):Void {
        final tracePath = Context.definedValue("kotlin-local-presence-root-trace");
        if (tracePath == null)
            return;
        function walk(node:TypedExpr, bodyFacts:SourceLocalPresenceFacts, bodyContext:KotlinBodyContext):Void {
            switch (node.expr) {
                case TFunction(fn):
                    final nested = bodyFacts.nestedAt(node);
                    if (nested != null)
                        walk(fn.expr, nested, NestedBody);
                    return;
                case TLocal(v):
                    final read = bodyFacts.useFacts(node);
                    final occurrence = read.occurrence == null ? "none" : Std.string(read.occurrence.id);
                    final presence = switch (read.presence) {
                        case Present(_): "Present";
                        case Absent(_): "Absent";
                        case Unknown: "Unknown";
                    };
                    final output = sys.io.File.append(tracePath, false);
                    output.writeString(field + "\t" + Std.string(bodyContext) + "\t" + v.name + "\t"
                        + Std.string(read.availability) + "\t" + presence + "\t" + occurrence + "\n");
                    output.close();
                case _:
            }
            TypedExprTools.iter(node, child -> walk(child, bodyFacts, bodyContext));
        }
        walk(root, facts, context);
    }

    /**
        The write set of this body alone. `scanLocals` accumulates into an
        emitter-global map across members. Collect this body's writes here.
    **/
    function scanBodyWrites(root:TypedExpr):Map<Int, Bool> {
        final writes:Map<Int, Bool> = [];
        function walk(e:TypedExpr):Void {
            switch (e.expr) {
                case TBinop(OpAssign, target, _) | TBinop(OpAssignOp(_), target, _):
                    switch (ExpressionPredicates.stripWrap(target).expr) {
                        case TLocal(v): writes.set(v.id, true);
                        case TArray(arr, _):
                            switch (ExpressionPredicates.stripWrap(arr).expr) {
                                case TLocal(v): writes.set(v.id, true);
                                case _:
                            }
                        case _:
                    }
                case TUnop(OpIncrement, _, t) | TUnop(OpDecrement, _, t):
                    switch (ExpressionPredicates.stripWrap(t).expr) {
                        case TLocal(v): writes.set(v.id, true);
                        case _:
                    }
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(root);
        return writes;
    }

    /** The active body's writes decide declaration mutability and smart casts. */
    function bodyWritesLocal(binding:Int):Bool {
        return prepared == null ? mutated.exists(binding) : !prepared.nativePromotable(binding);
    }

    /**
        Whether a capturing closure in this body can rebind the binding. Kotlin
        refuses to smart-cast such a local for the whole function, so no proof
        recorded for one statement may license a bare read of it. (PIT-388)
    **/
    function closureWritesLocal(binding:Int):Bool {
        return prepared != null && prepared.closureWrites.exists(binding);
    }

    /**
        The bindings this body writes from inside a nested function: the
        capturing-closure half of Kotlin's smart-cast stability rule. Such a
        write has no source position to invalidate a proof at, because the
        closure runs at an arbitrary call, so the binding is unstable for the
        whole body. The scan keeps `scanBodyWrites`' own target forms and adds
        none. (PIT-388)
    **/
    function scanClosureWrites(root:TypedExpr):Map<Int, Bool> {
        final writes:Map<Int, Bool> = [];
        function note(e:TypedExpr):Void {
            switch (e.expr) {
                case TBinop(OpAssign, target, _) | TBinop(OpAssignOp(_), target, _):
                    switch (ExpressionPredicates.stripWrap(target).expr) {
                        case TLocal(v): writes.set(v.id, true);
                        case TArray(arr, _):
                            switch (ExpressionPredicates.stripWrap(arr).expr) {
                                case TLocal(v): writes.set(v.id, true);
                                case _:
                            }
                        case _:
                    }
                case TUnop(OpIncrement, _, t) | TUnop(OpDecrement, _, t):
                    switch (ExpressionPredicates.stripWrap(t).expr) {
                        case TLocal(v): writes.set(v.id, true);
                        case _:
                    }
                case _:
            }
        }
        function walk(e:TypedExpr, inside:Bool):Void {
            switch (e.expr) {
                case TFunction(fn):
                    walk(fn.expr, true);
                    return;
                case _:
            }
            if (inside)
                note(e);
            TypedExprTools.iter(e, child -> walk(child, inside));
        }
        walk(root, false);
        return writes;
    }

    /**
        The locals one generated run block writes that are declared outside it.
        The emitter renders a statement-position block as a run block, an
        inline lambda; Kotlin smart-casts a local mutated in one such block,
        but not when the block sits inside another lambda, where it reports
        "mutated in a capturing closure" at the read. A local the block itself
        declares is not captured, so it stays out of the set.
        (GeneratedRunBlockCapture)
    **/
    function scanBlockOuterWrites(stmts:Array<TypedExpr>):Map<Int, Bool> {
        final declared:Map<Int, Bool> = [];
        final written:Map<Int, Bool> = [];
        function scan(x:TypedExpr):Void {
            switch (x.expr) {
                case TVar(v, _):
                    declared.set(v.id, true);
                case TFor(v, _, _):
                    declared.set(v.id, true);
                case TBinop(OpAssign, target, _) | TBinop(OpAssignOp(_), target, _):
                    switch (ExpressionPredicates.stripWrap(target).expr) {
                        case TLocal(v): written.set(v.id, true);
                        case TArray(arr, _):
                            switch (ExpressionPredicates.stripWrap(arr).expr) {
                                case TLocal(v): written.set(v.id, true);
                                case _:
                            }
                        case _:
                    }
                case TUnop(OpIncrement, _, t) | TUnop(OpDecrement, _, t):
                    switch (ExpressionPredicates.stripWrap(t).expr) {
                        case TLocal(v): written.set(v.id, true);
                        case _:
                    }
                case _:
            }
            TypedExprTools.iter(x, scan);
        }
        for (s in stmts)
            scan(s);
        final outer:Map<Int, Bool> = [];
        for (id in written.keys())
            if (!declared.exists(id))
                outer.set(id, true);
        return outer;
    }

    /**
        Whether this read sits inside a generated run block that is itself
        nested in another lambda and writes the binding. Kotlin refuses the
        smart cast there, so the read keeps its own extraction.
        (GeneratedRunBlockCapture)
    **/
    function runBlockCaptured(binding:Int):Bool {
        if (runBlockScopes.length < 2)
            return false;
        return runBlockScopes[runBlockScopes.length - 1].exists(binding);
    }

    /**
        Renders one prepared body. The declaration storage pass runs inside the
        prepared scope, so its queries see the artifact, and the emitter state
        is restored on both normal and exceptional completion.
    **/
    public function bodyFrom(artifact:KotlinPreparedFunction, cls:ClassType, f:ClassFuncData, allowNullableReturn:Bool):Array<String> {
        return scoped(artifact, function():Array<String> {
            completePreparation(artifact, cls, f);
            currentClass = cls;
            currentField = f.field.name;
            currentLocalName = null;
            currentReturnType = artifact.declaredReturn;
            currentReturnAllowsNullable = allowNullableReturn && returnsSafeCallNullable(artifact, f);
            final result = blockLines(statementsOf(artifact.root), 1);
            currentReturnType = null;
            currentReturnAllowsNullable = false;
            return result;
        });
    }

    /**
        Whether the declaration widens its Kotlin return type. Evaluated over
        the prepared declaration storage, before the body prints, from the same
        decision the return site makes.
    **/
    public function returnWidening(artifact:KotlinPreparedFunction, cls:ClassType, f:ClassFuncData, allowNullableReturn:Bool):Bool {
        return scoped(artifact, function():Bool {
            completePreparation(artifact, cls, f);
            return returnsSafeCallNullable(artifact, f);
        });
    }

    /** Runs the declaration storage pass once for one artifact. */
    function completePreparation(artifact:KotlinPreparedFunction, cls:ClassType, f:ClassFuncData):Void {
        if (artifact.completed)
            return;
        artifact.completed = true;
        registerNonNullDefaultParams(cls, f, artifact);
        recordDeclarationStorage(artifact, artifact.root);
    }

    /** One scoped evaluation: the artifact and the emitter state it fills. */
    function scoped<T>(artifact:Null<KotlinPreparedFunction>, body:Void->T):T {
        final saved = savedEmitterState();
        final savedArtifact = prepared;
        final savedClass = currentClass;
        final savedField = currentField;
        final savedLocalName = currentLocalName;
        final savedReturnType = currentReturnType;
        final savedReturnAllowsNullable = currentReturnAllowsNullable;
        prepared = artifact;
        try {
            final result = body();
            restoreEmitterState(saved);
            prepared = savedArtifact;
            currentClass = savedClass;
            currentField = savedField;
            currentLocalName = savedLocalName;
            currentReturnType = savedReturnType;
            currentReturnAllowsNullable = savedReturnAllowsNullable;
            return result;
        } catch (problem:haxe.Exception) {
            restoreEmitterState(saved);
            prepared = savedArtifact;
            currentClass = savedClass;
            currentField = savedField;
            currentLocalName = savedLocalName;
            currentReturnType = savedReturnType;
            currentReturnAllowsNullable = savedReturnAllowsNullable;
            throw problem;
        }
    }

    /** Enters one prepared body and restores the emitter state afterwards. */
    function withPrepared<T>(artifact:KotlinPreparedFunction, body:Void->T):T {
        return scoped(artifact, body);
    }

    /** Evaluates with no prepared body, so no source fact can reach a query. */
    function withoutPreparedContext<T>(body:Void->T):T {
        return scoped(null, body);
    }

    function copyIntMap(source:Map<Int, Bool>):Map<Int, Bool> {
        final out:Map<Int, Bool> = [];
        for (key in source.keys())
            out.set(key, source.get(key));
        return out;
    }

    function copyStringMap(source:Map<String, Bool>):Map<String, Bool> {
        final out:Map<String, Bool> = [];
        for (key in source.keys())
            out.set(key, source.get(key));
        return out;
    }

    function copyIntStringMap(source:Map<Int, String>):Map<Int, String> {
        final out:Map<Int, String> = [];
        for (key in source.keys())
            out.set(key, source.get(key));
        return out;
    }

    function copyStringStringMap(source:Map<String, String>):Map<String, String> {
        final out:Map<String, String> = [];
        for (key in source.keys())
            out.set(key, source.get(key));
        return out;
    }

    function copyStringIntMap(source:Map<String, Int>):Map<String, Int> {
        final out:Map<String, Int> = [];
        for (key in source.keys())
            out.set(key, source.get(key));
        return out;
    }

    function replaceIntMap(target:Map<Int, Bool>, source:Map<Int, Bool>):Void {
        for (key in target.keys())
            target.remove(key);
        for (key in source.keys())
            target.set(key, source.get(key));
    }

    function replaceStringMap(target:Map<String, Bool>, source:Map<String, Bool>):Void {
        for (key in target.keys())
            target.remove(key);
        for (key in source.keys())
            target.set(key, source.get(key));
    }

    function replaceIntStringMap(target:Map<Int, String>, source:Map<Int, String>):Void {
        for (key in target.keys())
            target.remove(key);
        for (key in source.keys())
            target.set(key, source.get(key));
    }

    function replaceStringStringMap(target:Map<String, String>, source:Map<String, String>):Void {
        for (key in target.keys())
            target.remove(key);
        for (key in source.keys())
            target.set(key, source.get(key));
    }

    function replaceStringIntMap(target:Map<String, Int>, source:Map<String, Int>):Void {
        for (key in target.keys())
            target.remove(key);
        for (key in source.keys())
            target.set(key, source.get(key));
    }

    function savedEmitterState():EmitterState {
        return {
            // A literal may reserve parameter and temporary names while it
            // renders. Its local bindings must not rename later outer locals.
            usedNames: copyStringMap(usedNames),
            localNames: copyIntStringMap(localNames),
            emittedLocalNames: copyStringIntMap(emittedLocalNames),
            nonNullFields: copyStringMap(nonNullFields),
            extractedLocals: copyIntMap(extractedLocals),
            extractedFields: copyStringMap(extractedFields),
            assignedNonNullLocals: copyIntMap(assignedNonNullLocals),
            floatRenderedBinops: copyStringMap(floatRenderedBinops),
            enumVariants: copyIntStringMap(enumVariants),
            enumVariantExpressions: copyStringStringMap(enumVariantExpressions)
        };
    }

    function restoreEmitterState(saved:EmitterState):Void {
        replaceStringMap(usedNames, saved.usedNames);
        replaceIntStringMap(localNames, saved.localNames);
        replaceStringIntMap(emittedLocalNames, saved.emittedLocalNames);
        replaceStringMap(nonNullFields, saved.nonNullFields);
        replaceIntMap(extractedLocals, saved.extractedLocals);
        replaceStringMap(extractedFields, saved.extractedFields);
        replaceIntMap(assignedNonNullLocals, saved.assignedNonNullLocals);
        replaceStringMap(floatRenderedBinops, saved.floatRenderedBinops);
        replaceIntStringMap(enumVariants, saved.enumVariants);
        replaceStringStringMap(enumVariantExpressions, saved.enumVariantExpressions);
    }

    /** Whether one declared binding renders a nullable Kotlin declaration. */
    function declarationRendersNullable(v:TVar):Bool {
        if (prepared == null)
            return false;
        final storage = prepared.declaredStorage(v.id);
        return storage != null && (storage.nullInitialized || storage.rendersNullable);
    }

    /** Whether one declared binding was initialized from a `Null<T>` value. */
    function declarationNullableInit(v:TVar):Bool {
        if (prepared == null)
            return false;
        final storage = prepared.declaredStorage(v.id);
        return storage != null && storage.declaredNullableInit;
    }

    /** The recorded target storage of one declared binding. */
    function declarationRecord(v:TVar):KotlinDeclarationStorage {
        if (prepared == null)
            Context.error("declaration rendered outside a prepared body", Context.currentPos());
        final storage = prepared.declaredStorage(v.id);
        if (storage == null)
            Context.error("declaration storage was not recorded", Context.currentPos());
        return storage;
    }

    /** Records the declaration storage of every binding this body declares. */
    function recordDeclarationStorage(artifact:KotlinPreparedFunction, root:TypedExpr):Void {
        switch (root.expr) {
            case TFunction(_): return;
            case TVar(v, init) if (init != null):
                artifact.recordStorage(declarationStorage(artifact, root, v, init));
            case _:
        }
        TypedExprTools.iter(root, function(node:TypedExpr):Void {
            recordDeclarationStorage(artifact, node);
        });
    }

    /**
        The target storage one declaration was given, computed before printing.
        The return-shape decision and the declaration rendering read this one
        record, so they cannot disagree.
    **/
    function declarationStorage(artifact:KotlinPreparedFunction, declaration:TypedExpr, v:TVar, init:TypedExpr):KotlinDeclarationStorage {
        final nullInitialized = switch (ExpressionPredicates.stripWrap(init).expr) {
            case TConst(TNull): !isNullType(v.t) && isNullableReferenceType(v.t);
            default: false;
        }
        final initLocalProven = switch (ExpressionPredicates.stripWrap(init).expr) {
            case TLocal(_): localPresent(init);
            case _: false;
        }
        final extractsAtDecl = !isNullType(v.t) && isNullType(init.t) && !initLocalProven && !artifact.nullTestedAt(declaration)
            && switch (ExpressionPredicates.stripWrap(init).expr) {
                case TConst(TNull): false;
                case _: true;
            }
        final initRendersNullable = presenceOf(init) == MaybeAbsent;
        final extractRenderedNullable = !isNullType(v.t) && !isNullType(init.t) && initRendersNullable;
        final nullInitExtract = initRendersNullable && !isNullLiteral(init) && !bodyWritesLocal(v.id);
        return {
            binding: v.id,
            nullInitialized: nullInitialized,
            declaredNullableInit: isNullType(init.t),
            rendersNullable: initRendersNullable && !extractsAtDecl && !extractRenderedNullable && !nullInitExtract,
            extractsAtDecl: extractsAtDecl,
            extractRenderedNullable: extractRenderedNullable,
            nullInitExtract: nullInitExtract,
            initNullType: isNullType(init.t)
        };
    }

    /** Evaluates with no prepared body, so no source fact can reach a query. */
    public function topLevelStatements(e:TypedExpr):String {
        return withoutPreparedContext(function():String {
            scanLocals(e);
            return blockLines(statementsOf(e), 0).join("\n");
        });
    }

    public function rawExpression(e:TypedExpr):String {
        return withoutPreparedContext(function():String {
            return expr(e);
        });
    }

    /**
        Renders a static function-field initializer inside one prepared scope.
        The initializer becomes the artifact root, so a nested function literal
        keeps its object identity in the source facts and nestedAt finds it.
        (StaticFunctionVarInitializer)
    **/
    public function preparedInitializer(cls:ClassType, fieldName:String, e:TypedExpr):String {
        DefaultArgExpander.completeRootExprForKotlin(cls, fieldName, e);
        PipelineExpander.expandRootExpr(e);
        EnumQueryExpander.expandRootExpr(e);
        final fusedRoot = fuseWithin(e);
        scanLocals(fusedRoot);
        final source = SourceLocalPresenceAnalysis.prepare({
            body: fusedRoot,
            parameters: [],
            outerCapturedWrites: [],
            outerSummaryKind: SourceCaptureSummaryKind.EnclosingAssignsNothing,
            outerCaptureFacts: []
        });
        final artifact = new KotlinPreparedFunction(fusedRoot, source, FunctionBody, null, scanBodyWrites(fusedRoot), scanClosureWrites(fusedRoot));
        return scoped(artifact, function():String {
            return expr(fusedRoot);
        });
    }

    public function expressionOf(e:TypedExpr):String {
        return rawExpression(e);
    }

    public function functionBody(cls:ClassType, f:ClassFuncData, allowNullableReturn:Bool = true):Array<String> {
        final artifact = prepareSource(cls, f, FunctionBody);
        return bodyFrom(artifact, cls, f, allowNullableReturn);
    }

    /** Body lowering for members declared on a value wrapper. */
    public function valueTypeFunctionBody(cls:ClassType, f:ClassFuncData, fieldName:String):Array<String> {
        final valueType = ValueTypeSupport.markedAbstractOfClass(cls);
        if (valueType != null && ValueTypeSupport.operatorOf(valueType, f.field) != null) {
            if (f.args.length > 0)
                bindLocalName(f.args[0].tvar, fieldName);
            if (f.args.length > 1)
                bindLocalName(f.args[1].tvar, "other");
        } else if (ValueTypeSupport.hasReceiver(f.field) && f.args.length > 0) {
            bindLocalName(f.args[0].tvar, fieldName);
        }
        return functionBody(cls, f);
    }

    /** Drops the representation assignment from a validating wrapper init. */
    public function valueTypeConstructorBody(cls:ClassType, f:ClassFuncData):Array<String> {
        if (f.expr == null)
            Context.error("value type constructor has no body to lower", f.field.pos);
        DefaultArgExpander.completeRootExprForKotlin(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        for (a in f.args)
            reserveName(a.name);
        scanLocals(f.expr);
        final out:Array<String> = [];
        for (stmt in statementsOf(f.expr)) {
            if (ValueTypeSupport.isThisDeclaration(stmt) || ValueTypeSupport.isThisAssignment(stmt) || ValueTypeSupport.isThisReturn(stmt))
                continue;
            for (line in stmtLines(stmt, 2))
                out.push(line);
        }
        return out;
    }

    /**
        The constructor body's init-block lines and the fields it
        initializes (feature spec 27): every statement renders at
        init-block depth, except `this.f = f` where f is a constructor
        parameter, which the primary constructor already performs. An
        assignment to a field the constructor does not receive as a
        parameter is that field's initialization; its name joins
        `assigned` so the declaration drops its synthetic initializer. An
        assignment to a parameter field from any other expression stops
        the compilation.
    **/
    public function initBlockStatements(cls:ClassType, f:ClassFuncData):{lines:Array<String>, assigned:Array<String>, superDelegation:Null<String>} {
        if (f.expr == null) {
            return {lines: [], assigned: [], superDelegation: null};
        }
        final artifact = prepareSource(cls, f, ConstructorBody);
        return scoped(artifact, function() {
            completePreparation(artifact, cls, f);
            return initBlockFrom(artifact, cls, f);
        });
    }

    function initBlockFrom(artifact:KotlinPreparedFunction, cls:ClassType, f:ClassFuncData):{lines:Array<String>, assigned:Array<String>, superDelegation:Null<String>} {
        for (a in f.args) {
            reserveName(a.name);
            if (a.tvar != null)
                localName(a.tvar);
        }
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        final out:Array<String> = [];
        final assigned:Array<String> = [];
        final renderable:Array<TypedExpr> = [];
        var superDelegation:Null<String> = null;
        for (s in statementsOf(artifact.root)) {
            final info = ctorStmtInfo(s, f);
            if (info.render) {
                // Detect super() calls and extract delegation args instead
                // of rendering them as init-block statements.  Kotlin
                // requires constructor delegation in the class header, not
                // in the init block.
                switch (s.expr) {
                    case TCall({expr: TConst(TSuper)}, args) if (superDelegation == null):
                        final renderedArgs = [for (a in args) foldedSuperMessage(cls, a)];
                        superDelegation = "(" + renderedArgs.join(", ") + ")";
                        continue;
                    case _:
                }
                renderable.push(s);
            }
            if (info.initialized != null && assigned.indexOf(info.initialized) < 0) {
                assigned.push(info.initialized);
            }
        }
        for (l in blockLines(renderable, 1))
            out.push(l);
        return {lines: out, assigned: assigned, superDelegation: superDelegation};
    }

    /**
        Super-delegation argument into a folded sealed parent (features/06):
        the sealed parent constructor takes the message String, so a super
        argument typed as the parent payload enum renders as the constructed
        variant with its carried message read off. Any other argument
        renders unchanged.
    **/
    function foldedSuperMessage(cls:ClassType, a:TypedExpr):String {
        if (cls.superClass != null) {
            final parent = cls.superClass.t.get();
            final payloadModule = state.exceptionPayloads.get(parent.module);
            if (payloadModule != null) {
                switch (Context.follow(a.t)) {
                    case TEnum(e, _):
                        if (e.get().module == payloadModule) {
                            return expr(a) + ".message";
                        }
                    case _:
                }
            }
        }
        return expr(a);
    }

    /**
        Per-statement decision behind initBlockStatements: `render` says
        whether the statement reaches the init block, `initialized` names
        the field a non-parameter assignment initializes.
    **/
    function ctorStmtInfo(s:TypedExpr, f:ClassFuncData):{render:Bool, initialized:Null<String>} {
        switch (s.expr) {
            case TBinop(OpAssign, target, value):
                switch (target.expr) {
                    case TField({expr: TConst(TThis)}, FInstance(_, _, cf)):
                        final name = cf.get().name;
                        if (Lambda.exists(f.args, a -> a.name == name)) {
                            final coalescing = coalescingSiteFor(value);
                            if (coalescing != null && coalescing.parameter == name) {
                                return {render: false, initialized: null};
                            }
                            final registered = DefaultArgExpander.coalescingDefaultForParam(currentClass, f.field.name, name);
                            if (registered != null) {
                                return {render: false, initialized: null};
                            }
                            final directCoalescing = switch (value.expr) {
                                case TIf(_, t, f) if (t != null || f != null):
                                    switch (t.expr) {
                                        case TLocal(v) if (v.name == name): true;
                                        case _: switch (f.expr) {
                                                case TLocal(v) if (v.name == name): true;
                                                case _: false;
                                            }
                                    }
                                case _: false;
                            };
                            if (directCoalescing && !requiredNullableConstructorField(currentClass, f, name)) {
                                return {render: false, initialized: null};
                            }
                            if (directCoalescing) {
                                return {render: true, initialized: name};
                            }
                            final fromParam = switch (value.expr) {
                                case TLocal(v): v.name == name;
                                case _: false;
                            };
                            if (!fromParam) {
                                return {render: true, initialized: name};
                            }
                            // The primary constructor performs this
                            // initialization from its parameter.
                            return {render: false, initialized: null};
                        }
                        return {render: true, initialized: name};
                    case _:
                }
            case _:
        }
        return {render: true, initialized: null};
    }

    function requiredNullableConstructorField(cls:ClassType, f:ClassFuncData, name:String):Bool {
        final arg = Lambda.find(f.args, a -> a.name == name);
        if (arg == null || !isNullType(arg.type))
            return false;
        for (field in cls.fields.get())
            if (field.name == name)
                return !isNullType(field.type) && DefaultArgExpander.defaultAt(cls, f.field.name, arg.index) == null;
        return false;
    }

    // ------------------------------------------------------------------
    // Statements
    // ------------------------------------------------------------------

    public function statementsOf(e:TypedExpr):Array<TypedExpr> {
        return PolicyQueries.statementsOf(e);
    }

    /** The statement-position shift/pop lowering of (NullArmStatementFold):
        the array receiver and which member, or null elsewhere. **/
    function arrayPopShift(fn:TypedExpr):Null<{subj:TypedExpr, member:String}> {
        return switch (stripWrap(fn).expr) {
            case TField(subj, FInstance(c, _, cf)):
                final member = cf.get().name;
                if (c.get().name == "Array" && (member == "pop" || member == "shift")) {subj: subj, member: member};
                else null;
            case _:
                null;
        };
    }

    /**
        True when the rendered arm is the null literal, directly or as the
        single expression of a block: the arm carries no value and the
        statement-position if can drop it. (NullArmStatementFold)
    **/
    function isNullLiteralArm(e:Null<TypedExpr>):Bool {
        if (e == null)
            return false;
        return switch (stripWrap(e).expr) {
            case TConst(TNull): true;
            case TBlock(b) if (b.length == 1): stripWrap(b[0]).expr.match(TConst(TNull));
            case _: false;
        };
    }

    /**
        The one arm a null-comparison ternary always selects.

        A dominating guard transfers a local's presence to Present in the source
        facts (an early return on the null path), which is the same flow Kotlin
        tracks: the repeated comparison then tests a non-null local against
        null, kotlinc reports "condition is always false", and the other arm is
        dead. Folding is safe only when nothing in the kept arm reads the
        subject: inside the ternary arm the subject is smart-cast, and a bare
        read there would not carry that cast to the fold site, so such a shape
        keeps the ternary. (ConstantNullComparisonTernary)
    **/
    function constantNullComparisonArm(c:TypedExpr, t:TypedExpr, f:TypedExpr):Null<TypedExpr> {
        final operand = switch (stripWrap(c).expr) {
            case TBinop(OpEq, a, b) if (isNullLiteral(b)): {value: a, comparesNull: true};
            case TBinop(OpEq, a, b) if (isNullLiteral(a)): {value: b, comparesNull: true};
            case TBinop(OpNotEq, a, b) if (isNullLiteral(b)): {value: a, comparesNull: false};
            case TBinop(OpNotEq, a, b) if (isNullLiteral(a)): {value: b, comparesNull: false};
            case _: null;
        };
        if (operand == null)
            return null;
        final subject = stripWrap(operand.value);
        final binding = switch (subject.expr) {
            case TLocal(v): v;
            case _: null;
        };
        if (binding == null)
            return null;
        // Only a binding the body never rebinds keeps one stable presence
        // fact, and Kotlin only smart-casts it when no capturing closure can
        // write it.
        if (bodyWritesLocal(binding.id) || closureWritesLocal(binding.id))
            return null;
        if (!localPresent(subject))
            return null;
        final kept = operand.comparesNull ? f : t;
        if (mentionsLocal(kept, binding))
            return null;
        return kept;
    }

    /**
        The arm a statement-position null comparison always selects, when the
        subject is a local whose Kotlin declaration the storage pass already
        made non-null. The comparison is then a constant, kotlinc reports
        "condition is always false" (or "always true" for the negated form),
        and only the other arm can run. A local that is not a recorded
        declaration (a parameter, a deferred binding) states no storage fact
        and stays live, and a local the body or a capturing closure can rebind
        is excluded so the fold never outlives the storage it reads.
        (ConstantNullComparisonStatement)
    **/
    function constantNullComparisonStatement(c:TypedExpr, t:TypedExpr, f:Null<TypedExpr>):{folded:Bool, kept:Null<TypedExpr>} {
        final live = {folded: false, kept: null};
        final operand = switch (stripWrap(c).expr) {
            case TBinop(OpEq, a, b) if (isNullLiteral(b)): {value: a, comparesNull: true};
            case TBinop(OpEq, a, b) if (isNullLiteral(a)): {value: b, comparesNull: true};
            case TBinop(OpNotEq, a, b) if (isNullLiteral(b)): {value: a, comparesNull: false};
            case TBinop(OpNotEq, a, b) if (isNullLiteral(a)): {value: b, comparesNull: false};
            case _: null;
        };
        if (operand == null)
            return live;
        final subject = stripWrap(operand.value);
        final binding = switch (subject.expr) {
            case TLocal(v): v;
            case _: null;
        };
        if (binding == null || bodyWritesLocal(binding.id) || closureWritesLocal(binding.id))
            return live;
        if (prepared == null)
            return live;
        final storage = prepared.declaredStorage(binding.id);
        // The declared Kotlin type is non-null only when no nullable
        // annotation was printed and the initializer cannot infer one: a
        // Null<T> initializer keeps the nullable type even when the
        // presence model reads the call as present.
        if (storage == null || storage.nullInitialized || storage.rendersNullable || storage.initNullType)
            return live;
        final kept = operand.comparesNull ? f : t;
        if (kept != null && mentionsLocal(kept, binding))
            return live;
        return {folded: true, kept: kept};
    }

    function stmtLines(e:TypedExpr, depth:Int):Array<String> {
        switch (e.expr) {
            // A statement-position if whose one arm is the null literal
            // carries no value: rendering both arms turns the if into a
            // Kotlin expression whose value is discarded and warns
            // "expression is unused". Emit a single-branch statement.
            // (NullArmStatementFold)
            case TIf(c, t, f) if (f != null && isNullLiteralArm(t)):
                return ["if (!(" + expr(c) + ")) " + expr(f)];
            case TIf(c, t, f) if (t != null && isNullLiteralArm(f)):
                return ["if (" + expr(c) + ") " + expr(t)];
            // A statement-position shift/pop discards the removed element.
            // Emit the guarded removal in a single-branch if statement.
            // Kotlin treats the two-arm if as an expression and warns
            // "expression is unused" when its value is discarded.
            // (NullArmStatementFold)
            case TCall(fn, args) if (args.length == 0 && arrayPopShift(fn) != null):
                final ps = arrayPopShift(fn);
                final tail = ps.member == "pop" ? expr(ps.subj) + ".lastIndex" : "0";
                return ["if (!(" + expr(ps.subj) + ".isEmpty())) " + expr(ps.subj) + ".removeAt(" + tail + ")"];
            case TVar(v, init) if (init != null && isTryRegion(init)):
                final parts = tryRegionParts(init);
                if (regionTailValue(statementsOf(parts.body)) == null) {
                    return fail(init, "try region body has no value");
                }
                return tryLines(parts.body, parts.c, depth, 'val ${localName(v)} = ');
            case TVar(v, init) if (init != null && isStringBufToStringCall(init)):
                return stringBufToStringBindingLines(v, stripWrap(init), depth);
            case TVar(v, init) if (init != null):
                final kw = bodyWritesLocal(v.id) ? "var" : "val";
#if (kotlin_fold_debug || kotlin_emit_origins)
                if (bodyWritesLocal(v.id))
                    emissionTrace("MUTDECL", localName(v), e.pos);
#end
                switch (stripWrap(init).expr) {
                    case TLocal(origV) if (asListReturn.exists(origV.id)):
                        asListReturn.set(v.id, asListReturn.get(origV.id));
                    default:
                }
                // The declaration storage was recorded before printing, so
                // the return-shape decision and this rendering read one record.
                final storage = declarationRecord(v);
                final nullInitialized = storage.nullInitialized;
                final typeAnn = switch (stripWrap(init).expr) {
                    case TConst(TNull) if (nullInitialized): ": " + types.of(v.t) + "?";
                    case TConst(TNull): ": " + types.of(v.t);
                    default:
                        if (kw == "var" && (isNullType(v.t) || switch (Context.follow(v.t)) { case TEnum(_, _): true; case _: false; }))
                            ": " + types.of(v.t)
                        else
                            "";
                };
                var initText = switch (init.expr) {
                    case TFunction(fn):
                        if (KotlinType.isStdResultType(fn.t) && !functionTypeExpected) {
                            directResultLocals.set(v.id, true);
                        }
                        functionLiteralNamed(v.name, init, fn);
                    default:
                        final previousMutableArrayAccess = mutableArrayAccess;
                        final wasFunctionTypeExpected = functionTypeExpected;
                        mutableArrayAccess = mutableArrayLocals.exists(v.id);
                        functionTypeExpected = PolicyQueries.isFunctionType(v.t);
                        final rp = KotlinType.stdResultParams(v.t);
                        final rendered = (rp != null && isDirectResultCall(init))
                            ? renderCapturedResult(init, rp)
                            : expr(init);
                        functionTypeExpected = wasFunctionTypeExpected;
                        mutableArrayAccess = previousMutableArrayAccess;
                        rendered;
                };
                // Haxe permits binding a non-null local from a Null<T>
                // initializer (an unsound assignment); Kotlin infers the
                // initializer's nullable type, so the declaration extracts
                // once. The null-literal case keeps its declared-nullable
                // annotation above.
                // A local initializer proven present by a dominating guard
                // smart-casts in Kotlin, so the declaration needs no
                // assertion. (DeclaredLocalProof)
                final extractsAtDecl = storage.extractsAtDecl;
                final extractRenderedNullable = storage.extractRenderedNullable;
                final extractAtDecl = extractsAtDecl || extractRenderedNullable;
                final initLowered = lowerTextPresence(initText, extractAtDecl ? MaybeAbsent : Present, init.pos);
                final initDest = assignmentDest("local", isNullType(v.t));
                // (DeclaredLocalNonNull) A declaration that needs no extraction
                // prints an initializer the presence model already reads as
                // present; with no nullable annotation Kotlin infers the
                // non-null type for the local. Register it so later reads are
                // not asserted again.
                // The annotation says nothing when it is absent, so the
                // initializer decides what Kotlin infers. A `Null<T>` binding
                // keeps the initializer's type, so it is non-null only when the
                // initializer itself renders non-null: a guarded ternary or a
                // coalescing default does, a bare nullable read or a nullable
                // call does not. (DeclaredLocalNonNull)
                if (!extractAtDecl && typeAnn.indexOf("?") < 0 && !bodyWritesLocal(v.id)
                    && !blockShapedInit(init) && declarationRendersNonNull(init))
                    extractedLocals.set(v.id, true);
                // Haxe unifies Int and Float; widen Int initializers to Float
                // when the variable's declared type is Float. When the
                // initializer is also extracted to non-null, the widening
                // must follow the extraction; a widening call placed first
                // would apply to the nullable initializer receiver.
                if (isFloatType(v.t) && StringTools.startsWith(initText, "(kotlin.math.") && StringTools.endsWith(initText, ").toInt()")) {
                    initText = initText.substr(1, initText.length - 10);
                    return [indent(depth) + '$kw ${localName(v)}$typeAnn = $initText'];
                }
                if (isIntOrLongType(emittedType(init)) && isFloatType(v.t)
                    && !floatRenderedBinops.exists(Std.string(init.pos))) {
                    // A ternary that widened its own integer arms already
                    // renders binary64, so the declaration would repeat the
                    // conversion. (WideningIdempotence)
                    initText = intToFloatText(KotlinCoerce.coerce(initLowered, initDest));
                    return [indent(depth) + '$kw ${localName(v)}$typeAnn = $initText'];
                }
#if (kotlin_fold_debug || kotlin_emit_origins)
                if (extractAtDecl)
                    emissionTrace("DECL", initText, e.pos);
#end
                return [
                    indent(depth) + '$kw ${localName(v)}$typeAnn = ' + KotlinCoerce.coerce(initLowered, initDest)
                ];
            case TVar(v, init) if (init == null):
                // Deferred local declarations are initialized by later assignments;
                // Kotlin's definite-assignment analysis checks every read.
                return [indent(depth) + "var " + localName(v) + ": " + types.of(v.t)];
            case TBinop(OpAssign, l, r) if (arrayWriteTarget(l) != null):
                // A Haxe Array index write grows the array when the index
                // reaches past the end; Kotlin assignments are statements,
                // so the guard is its own line here and the assignment
                // follows it. (ArrayGrowthOnIndexWrite)
                return arrayWriteLines(l, assignValueText(l, r, true), depth);
            case TBlock(stmts):
                final out = [indent(depth) + "run {"];
                runBlockScopes.push(scanBlockOuterWrites(stmts));
                for (l in blockLines(stmts, depth + 1))
                    out.push(l);
                runBlockScopes.pop();
                out.push(indent(depth) + "}");
                return out;
            case TIf(c, t, f):
                // A null comparison on a local whose Kotlin declaration is
                // already non-null is constant, so only the live arm renders.
                // (ConstantNullComparisonStatement)
                final decided = constantNullComparisonStatement(c, t, f);
                if (decided.folded)
                    return decided.kept == null ? [] : blockLines(statementsOf(decided.kept), depth);
                final condition = KotlinCoerce.coerce(lower(c), conditionDest());
                final base = proofSnapshot();
                // Arms render in their own dominance scope: an assertion
                // inside one arm must not suppress a sibling read.
                // (ExtractionSuppressesRepeat)
                final armExtractions = extractionSnapshot();
                final thenProofs = conditionProofs(c).thenPath;
                addProofs(thenProofs);
                addLocalProofs(thenProofs);
                final out = [indent(depth) + "if (" + condition + ") {"];
                for (l in blockLines(statementsOf(t), depth + 1))
                    out.push(l);
                restoreExtractions(armExtractions);
                final afterThen = proofSnapshot();
                restoreProofs(base);
                final afterElse = if (f != null) {
                    final elseProofs = conditionProofs(c).elsePath;
                    addProofs(elseProofs);
                    addLocalProofs(elseProofs);
                    out.push(indent(depth) + "} else {");
                    for (l in blockLines(statementsOf(f), depth + 1))
                        out.push(l);
                    restoreExtractions(armExtractions);
                    proofSnapshot();
                } else {
                    final elseProofs = conditionProofs(c).elsePath;
                    addProofs(elseProofs);
                    addLocalProofs(elseProofs);
                    restoreExtractions(armExtractions);
                    proofSnapshot();
                };
                // A branch whose block terminates (return/throw) contributes no
                // survivors, so the merged state is the other branch alone.
                final thenTerminates = blockTerminates(t);
                final elseTerminates = f != null && blockTerminates(f);
                restoreProofs(if (thenTerminates != elseTerminates) (thenTerminates ? afterElse : afterThen) else intersectProofs(base, afterThen, afterElse));
                // (NullDefaultAssignPromotion) if (x == null) x = default
                // assigns a non-null value on the null path and falls
                // through, so x is definitely non-null after the if, even
                // when x was mutated earlier in the function.
                final defaultGuarded = nullGuardLocal(c);
                if (defaultGuarded != null && f == null && !isNotNullGuard(c)
                    && nullDefaultsBranch(t, defaultGuarded))
                    extractedLocals.set(defaultGuarded.id, true);
                out.push(indent(depth) + "}");
                return out;
            case TWhile(c, b, true):
                final out = [indent(depth) + "while (" + KotlinCoerce.coerce(lower(c), conditionDest()) + ") {"];
                // A loop body may run zero times: its assertions never
                // dominate reads after the loop. (ExtractionSuppressesRepeat)
                final bodyExtractions = extractionSnapshot();
                for (l in blockLines(statementsOf(b), depth + 1))
                    out.push(l);
                restoreExtractions(bodyExtractions);
                out.push(indent(depth) + "}");
                return out;
            case TWhile(_, _, false):
                return fail(e, "do-while has no lowering in the subset");
            case TReturn(ret) if (ret != null && isTryRegion(ret)):
                final parts = tryRegionParts(ret);
                if (regionTailValue(statementsOf(parts.body)) == null) {
                    return fail(ret, "try region body has no value");
                }
                return tryLines(parts.body, parts.c, depth, "return ");
            case TReturn(ret) if (ret == null):
                return [indent(depth) + (inTestRunnerLambda ? "return@run" : "return")];
            case TReturn(ret) if (ret != null && KotlinType.isStdResultType(currentReturnType)):
                final ctor = isStdResultCtorCall(ret);
                if (ctor != null) {
                    if (ctor.name == "Ok") {
                        final rp = KotlinType.stdResultParams(currentReturnType);
                        var okText = expr(ctor.arg);
                        if (rp != null) {
                            final argPresence = presenceFor(ctor.arg);
                            okText = KotlinCoerce.coerce(
                                lowerTextPresence(okText, argPresence, ctor.arg.pos),
                                returnDest(isNullType(rp.ok))
                            );
                        }
                        return [indent(depth) + "return " + okText];
                    }
                    imports.requireBoringErr();
                    final site = resultSiteLabel(ret.pos);
                    return [indent(depth) + 'throw _BoringErr(${expr(ctor.arg)}, "$site")'];
                }
                if (isDirectResultCall(ret)) {
                    return [indent(depth) + "return " + expr(ret)];
                }
                imports.requireBoringResult();
                imports.requireBoringErr();
                final site = resultSiteLabel(ret.pos);
                final resExpr = expr(ret);
                final rp = KotlinType.stdResultParams(ret.t);
                final okCast = rp != null ? " as " + types.of(rp.ok) : "";
                return switch (stripWrap(ret).expr) {
                    case TLocal(_):
                        [
                            indent(depth) + 'return when ($resExpr) {',
                            indent(depth + 1) + 'is BoringResult.Ok<*> -> $resExpr.value$okCast',
                            indent(depth + 1) + 'is BoringResult.Err<*> -> throw _BoringErr($resExpr.error, "$site")',
                            indent(depth + 1) + 'else -> throw IllegalStateException("Unexpected BoringResult")',
                            indent(depth) + '}'
                        ];
                    case _:
                        [
                            indent(depth) + 'return when (val __res = $resExpr) {',
                            indent(depth + 1) + 'is BoringResult.Ok<*> -> __res.value$okCast',
                            indent(depth + 1) + 'is BoringResult.Err<*> -> throw _BoringErr(__res.error, "$site")',
                            indent(depth + 1) + 'else -> throw IllegalStateException("Unexpected BoringResult")',
                            indent(depth) + '}'
                        ];
                };
            case TReturn(ret) if (isStringBufToStringCall(ret)):
                return stringBufToStringReturnLines(stripWrap(ret), depth);
            case TReturn(ret) if (isVariantSwitch(ret)):
                return whenReturnLines(stripWrap(ret), depth);
            case TReturn(ret):
                final inner = stripWrap(ret);
                switch (inner.expr) {
                    case TLocal(v) if (asListReturn.exists(v.id)):
                        return [indent(depth) + "return " + localName(v) + "." + asListReturn.get(v.id)];
                    case _:
                        final wasFunctionTypeExpected = functionTypeExpected;
                        functionTypeExpected = PolicyQueries.isFunctionType(currentReturnType);
                        var retText = expr(ret);
                        functionTypeExpected = wasFunctionTypeExpected;
                        final retPresence = presenceFor(ret);
#if (kotlin_fold_debug || kotlin_emit_origins)
                        if (retPresence == MaybeAbsent && !isNullType(currentReturnType) && !currentReturnAllowsNullable)
                            emissionTrace("RETURN", retText, ret.pos);
#end
                        retText = KotlinCoerce.coerce(
                            lowerTextPresence(retText, retPresence, ret.pos),
                            returnDest(isNullType(currentReturnType) || currentReturnAllowsNullable)
                        );
                        // Haxe unifies Int and Float; widen Int return values to
                        // Float when the function's return type is Float.
                        // Use emittedType because the typed AST type is Float
                        // (unified) while the generator emits Int text.
                        if (isIntOrLongType(emittedType(ret)) && isFloatType(currentReturnType))
                            retText = intToFloatText(retText);
                        return [indent(depth) + "return " + retText];
                }
            case TThrow(x):
                return [indent(depth) + "throw " + throwExpr(x)];
            case TTry(body, catches) if (catches.length == 1):
                return tryLines(body, catches[0], depth, "");
            case TTry(_, _):
                return fail(e, "try region handles exactly one exception domain");
            case TBreak:
                return [indent(depth) + "break"];
            case TContinue:
                return [indent(depth) + "continue"];
            case TCall(fn, args) if (stringBufMutationParts(fn) != null):
                return stringBufMutationLines(fn, args, depth);
            case TMeta(_, inner):
                return stmtLines(inner, depth);
            case _:
                return [indent(depth) + expr(e)];
        }
    }

    function throwExpr(x:TypedExpr):String {
        final inner = stripWrap(x);
        switch (inner.expr) {
            case TNew(c, _, args) if (args.length == 1 && KotlinDecl.isMessageOnlyException(c.get())):
                imports.requireType(c.get().module, c.get().name);
                return c.get().name + "(" + expr(args[0]) + ")";
            case TNew(c, _, args) if (args.length == 1 && state.exceptionPayloads.exists(c.get().module)):
                return exceptionVariant(c.get(), args[0]);
            case _:
        }
        final rendered = expr(x);
        // A Haxe throw whose value is the diagnostic text itself carries no
        // Throwable for Kotlin. Wrap the message in the class haxe.Exception
        // lowers to (KotlinType maps it to RuntimeException) so the text
        // survives at runtime; every other throw operand is already a
        // Throwable-shaped expression and stays untouched.
        return isStringType(inner.t) ? "RuntimeException(" + rendered + ")" : rendered;
    }

    /**
        stdlib/08 string-buffer checks (Kotlin): every checked operation
        reads the trailing UTF-16 unit, and the fault constructs the
        sealed UnpairedSurrogate variant of std.UStringException. A throw
        is an expression here, so the checked operations stay usable in
        expression position; statements take the flat form below.
    **/
    function stringBufMutationParts(fn:TypedExpr):Null<{name:String, subj:TypedExpr}> {
        return PolicyQueries.stringBufMutationParts(fn);
    }

    function stringBufTailRead(subj:TypedExpr):String {
        return expr(subj) + ".lastOrNull()?.code ?: -1";
    }

    function isStringBufToStringCall(e:TypedExpr):Bool {
        return PolicyQueries.isStringBufToStringCall(e);
    }

    function stringBufToStringSubject(call:TypedExpr):TypedExpr {
        return PolicyQueries.stringBufToStringSubject(call);
    }

    /** Flat check for binding and return positions: one bound tail read, then the fault. */
    function stringBufToStringCheckLines(subj:TypedExpr, depth:Int):Array<String> {
        final tail = freshTailName();
        final lines = [indent(depth) + "val " + tail + " = " + stringBufTailRead(subj)];
        lines.push(indent(depth) + "if (" + stringBufLeadCond(tail) + ") {");
        lines.push(indent(depth + 1) + "throw " + stringBufFaultConstructor(tail));
        lines.push(indent(depth) + "}");
        return lines;
    }

    function stringBufToStringBindingLines(v:TVar, call:TypedExpr, depth:Int):Array<String> {
        final subj = stringBufToStringSubject(call);
        final lines = stringBufToStringCheckLines(subj, depth);
        final kw = bodyWritesLocal(v.id) ? "var" : "val";
        lines.push(indent(depth) + kw + " " + localName(v) + " = " + expr(subj) + ".toString()");
        return lines;
    }

    function stringBufToStringReturnLines(call:TypedExpr, depth:Int):Array<String> {
        final subj = stringBufToStringSubject(call);
        final lines = stringBufToStringCheckLines(subj, depth);
        lines.push(indent(depth) + "return " + expr(subj) + ".toString()");
        return lines;
    }

    function stringBufLeadCond(x:String):String {
        return x + " >= 55296 && " + x + " <= 56319";
    }

    function stringBufTrailCond(x:String):String {
        return x + " >= 56320 && " + x + " <= 57343";
    }

    function stringBufAddFaultCond(subj:TypedExpr, partArg:TypedExpr):String {
        final part = expr(partArg);
        return stringBufLeadCond(stringBufTailRead(subj)) + " && " + part + ".length > 0" + " && !(" + part + "[0].code >= 56320 && " + part
            + "[0].code <= 57343)";
    }

    function stringBufAddCharFaultCond(subj:TypedExpr, unitArg:TypedExpr):String {
        return "(" + stringBufTrailCond(expr(unitArg)) + ") != (" + stringBufLeadCond(stringBufTailRead(subj)) + ")";
    }

    function stringBufDanglingCond(subj:TypedExpr):String {
        return stringBufLeadCond(stringBufTailRead(subj));
    }

    function stringBufFaultConstructor(unit:String):String {
        imports.requireType("std.UStringException", "UStringException");
        return "UStringException.UnpairedSurrogate(" + unit + ")";
    }

    function freshTailName():String {
        stringBufTailCounter += 1;
        return PolicyQueries.freshTailName(stringBufTailCounter);
    }

    /** Statement lowering: one bound tail read, the check, then the op. */
    function stringBufMutationLines(fn:TypedExpr, args:Array<TypedExpr>, depth:Int):Array<String> {
        final parts = stringBufMutationParts(fn);
        if (parts == null) {
            return [fail(fn, "not a string buffer mutation")];
        }
        final buf = expr(parts.subj);
        final tail = freshTailName();
        final lines = [indent(depth) + "val " + tail + " = " + stringBufTailRead(parts.subj)];
        if (parts.name == "add") {
            final part = stringBufPartText(args[0]);
            lines.push(indent(depth) + "if (" + stringBufLeadCond(tail) + " && " + part + ".length > 0" + " && !(" + part + "[0].code >= 56320 && " + part
                + "[0].code <= 57343)) {");
            lines.push(indent(depth + 1) + "throw " + stringBufFaultConstructor(tail));
            lines.push(indent(depth) + "}");
            lines.push(indent(depth) + buf + ".append(" + part + ")");
        } else {
            final uRaw = expr(args[0]);
            final u = isNullType(args[0].t) ? "(" + uRaw + "!!)" : uRaw;
            lines.push(indent(depth) + "if (" + stringBufTrailCond(u) + ") {");
            lines.push(indent(depth + 1) + "if (!(" + stringBufLeadCond(tail) + ")) {");
            lines.push(indent(depth + 2) + "throw " + stringBufFaultConstructor(u));
            lines.push(indent(depth + 1) + "}");
            lines.push(indent(depth) + "} else if (" + stringBufLeadCond(tail) + ") {");
            lines.push(indent(depth + 1) + "throw " + stringBufFaultConstructor(tail));
            lines.push(indent(depth) + "}");
            lines.push(indent(depth) + buf + ".append((" + u + ").toChar())");
        }
        return lines;
    }

    function stringBufPartText(part:TypedExpr):String {
        final rendered = expr(part);
        return switch (stripWrap(part).expr) {
            case TLocal(_) | TConst(_): rendered;
            case _: "(" + rendered + ")";
        };
    }

    /** Renders `Owner.Variant` or `Owner.Variant(args)` for an exception construction over its payload enum. */
    function exceptionVariant(cls:ClassType, payloadArg:TypedExpr):String {
        final owner = state.payloadEnumOwners.get(state.exceptionPayloads.get(cls.module));
        // The variant renders as a member of the exception class, so a
        // cross-package construction site needs the class import.
        imports.requireType(cls.module, cls.name);
        final arg = stripWrap(payloadArg);
        switch (arg.expr) {
            case TField(_, FEnum(_, ef)):
                return owner + "." + ef.name;
            case TCall(fn, callArgs):
                switch (stripWrap(fn).expr) {
                    case TField(_, FEnum(_, ef)):
                        return owner + "." + ef.name + "(" + [for (a in callArgs) expr(a)].join(", ") + ")";
                    case _:
                }
            case _:
        }
        // Any other payload expression already carries the folded enum
        // type, which renders as the owner's sealed type; the value is the
        // variant itself, so no construction wraps it.
        return expr(payloadArg);
    }

    function fuseWithin(e:TypedExpr):TypedExpr {
        if (ValueTypeSupport.markedAbstractOfType(e.t) != null) {
            switch (e.expr) {
                case TBlock(_):
                    return e;
                case _:
            }
        }
        return switch (e.expr) {
            case TBlock(stmts):
                final fused = fuseUninitializedVars([for (s in stmts) fuseWithin(s)]);
                {expr: TBlock(fused), pos: e.pos, t: e.t};
            case _:
                TypedExprTools.map(e, fuseWithin);
        }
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
                case _:
                    out.push(stmts[i]);
            }
        }
        return out;
    }

    /** Expression-position block lowering (features/43). */
    function blockExpression(stmts:Array<TypedExpr>):String {
        // Fold compiler-generated `{ var _g = init; switch (_g) { ... } }`
        // from ResultTools.propagate / ResultTools.propagateWith before ExpressionBlockNorm
        // rejects multi-statement initializers such as `{ count++; validatePositive(n); }`.
        if (stmts.length == 2 && KotlinType.isStdResultType(currentReturnType)) {
            final s0 = stripWrap(stmts[0]);
            final s1 = stripWrap(stmts[1]);
            switch ([s0.expr, s1.expr]) {
                case [TVar(gv, init), TSwitch(subj, cases, def)] if (init != null && def == null):
                    final se = switch (stripWrap(subj).expr) {
                        case TEnumIndex(inner): stripWrap(inner);
                        case _: null;
                    };
                    final matchesTemp = se != null && switch (se.expr) {
                        case TLocal(lv): lv.id == gv.id;
                        case _: false;
                    };
                    if (matchesTemp) {
                        final en = switch (Context.follow(se.t)) {
                            case TEnum(ref, _): ref.get();
                            case _: null;
                        };
                        if (en != null && KotlinType.isStdResultEnum(en)) {
                            final prop = tryResultPropagationForSubject(s1, init, en, cases, def);
                            if (prop != null) {
                                return prop;
                            }
                        }
                    }
                case _:
            }
        }
        if (stmts.length > 0 && switch (stripWrap(stmts[stmts.length - 1]).expr) { case TSwitch(_): true; case _: false; }) {
            final out = ["run {"];
            runBlockScopes.push(scanBlockOuterWrites(stmts));
            for (s in stmts.slice(0, stmts.length - 1))
                for (line in stmtLines(s, 1))
                    out.push(line);
            out.push(indent(1) + switchExpression(stmts[stmts.length - 1]));
            runBlockScopes.pop();
            out.push("}");
            return out.join("\n");
        }
        stmts = ExpressionBlockNorm.normalize(stmts, (e, message) -> fail(e, message), _ -> "expression block must end in a value statement (features/43)",
            "expression block allows only declarations before its value statement (features/43)");
        final out = ["run {"];
        runBlockScopes.push(scanBlockOuterWrites(stmts));
        for (line in blockLines(stmts, 1))
            out.push(line);
        runBlockScopes.pop();
        out.push("}");
        return out.join("\n");
    }

    function blockLines(stmts:Array<TypedExpr>, depth:Int):Array<String> {
        stmts = fuseUninitializedVars(stmts);
        stmts = regroupLoops(stmts);
        final out:Array<String> = [];
        var i = 0;
        while (i < stmts.length) {
            final fused = fillFusion(stmts, i, depth);
            if (fused != null) {
                for (l in fused)
                    out.push(l);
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
            i += 1;
        }
        return out;
    }

    // ------------------------------------------------------------------
    // Counted loops
    // ------------------------------------------------------------------
    function regroupLoops(stmts:Array<TypedExpr>):Array<TypedExpr> {
        return PolicyQueries.regroupLoops(stmts);
    }

    function intervalCore(counterDecl:TypedExpr, boundDecl:TypedExpr, whileExpr:TypedExpr):Null<{
        index:TVar,
        start:TypedExpr,
        bound:TypedExpr,
        body:Array<TypedExpr>
    }> {
        return PolicyQueries.intervalCore(counterDecl, boundDecl, whileExpr);
    }

    function matchInterval(e:TypedExpr):Null<{
        index:TVar,
        start:TypedExpr,
        bound:TypedExpr,
        body:Array<TypedExpr>
    }> {
        return PolicyQueries.matchInterval(e);
    }

    function intervalShort(counterDecl:TypedExpr, whileExpr:TypedExpr):Null<{
        index:TVar,
        start:TypedExpr,
        bound:TypedExpr,
        body:Array<TypedExpr>
    }> {
        return PolicyQueries.intervalShort(counterDecl, whileExpr);
    }

    function loopLines(loop, depth:Int):Array<String> {
        // Counted ArrayIteration lowering: recover the original element loop.
        if (loop.body.length > 0)
            switch [loop.bound.expr, loop.body[0].expr] {
                case [TField(array, fa), TVar(item, init)] if (fieldName(fa) == "length" && init != null):
                    switch (stripWrap(init).expr) {
                        case TArray(_, {expr: TLocal(index)}) if (index.id == loop.index.id):
                            // The element loop drops the index binding, so it is
                            // valid only when the counter starts at zero and the
                            // remaining body never reads the counter.
                            if (switch (loop.start.expr) {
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
                                if (!readsIndex) {
                                    final out = [indent(depth) + "for (" + localName(item) + " in " + expr(array) + ") {"];
                                    // Zero-iteration scope: body assertions
                                    // never dominate later reads.
                                    // (ExtractionSuppressesRepeat)
                                    final loopExtractions = extractionSnapshot();
                                    for (l in blockLines(loop.body.slice(1), depth + 1))
                                        out.push(l);
                                    restoreExtractions(loopExtractions);
                                    out.push(indent(depth) + "}");
                                    return out;
                                }
                                }
                        default:
                    }
                default:
            }

        final name = localName(loop.index);
        final startStr = expr(loop.start);
        final boundStr = loopBound(loop.bound);
        final out = [
            indent(depth) + "for (" + name + " in " + startStr + " until " + boundStr + ") {"
        ];
        // Zero-iteration scope: body assertions never dominate later
        // reads. (ExtractionSuppressesRepeat)
        final loopExtractions = extractionSnapshot();
        for (l in blockLines(loop.body, depth + 1))
            out.push(l);
        restoreExtractions(loopExtractions);
        out.push(indent(depth) + "}");
        return out;
    }

    function loopBound(bound:TypedExpr):String {
        final inner = stripWrap(bound);
        switch (inner.expr) {
            case TField(subj, fa) if (fieldName(fa) == "length"):
                final enumCollection = EnumQueryExpander.collectionEnum(subj);
                if (enumCollection != null)
                    return Std.string(EnumQueryExpander.constructorCount(enumCollection));
                // The subject may render nullable (e.g. a field read off a
                // nullable receiver or a nullable local); choose the suffix
                // from the rendered nullability so safe-navigation is emitted
                // when the value is nullable.
                final suffix = isString(subj) ? "length" : "size";
                // A range bound is an Int position, so a nullable receiver
                // still extracts; the safe-call form yields Int? and Kotlin
                // rejects it as a range endpoint (NonNullRangeBound).
                final nullable = !receiverProven(subj) && (isNullType(subj.t) || nullableChainHop(subj));
#if (kotlin_fold_debug || kotlin_emit_origins)
                if (nullable && isNullType(subj.t))
                    emissionTrace("LOOP_BOUND", expr(subj), subj.pos);
#end
                return KotlinCoerce.coerce(
                    lowerTextPresence(expr(subj) + (nullable ? "?." : ".") + suffix, nullable ? MaybeAbsent : Present, subj.pos),
                    rangeBoundDest());
            case TCall(_, _):
                return KotlinCoerce.coerce(lowerText(inner, expr(bound)), rangeBoundDest());
            case _:
                return expr(bound);
        }
    }

    // ------------------------------------------------------------------
    // Counted fill (Array(count) { ... })
    // ------------------------------------------------------------------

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

        final arrName = localName(plan.arr);
        final out:Array<String> = [];
        if (plan.pushFill) {
            // A push fill appends in iteration order, which a skipped
            // iteration (continue, break, or a guarded push) would
            // desynchronize from an indexed store; keep the list
            // unallocated and emit add so the result stays dense.
            out.push(indent(depth) + "val " + arrName + " = mutableListOf<" + types.of(alloc.elem) + ">()");
            out.push(indent(depth) + "for (" + localName(plan.loop.index) + " in " + expr(plan.loop.start) + " until " + loopBound(plan.loop.bound) + ") {");
            for (step in plan.steps) {
                switch (step) {
                    case NonStoreBatch(batch):
                        for (l in blockLines(batch, depth + 1))
                            out.push(l);
                    case StoreValue(value):
                        out.push(indent(depth + 1) + arrName + ".add(" + expr(value) + ")");
                    case PushValue(arg):
                        out.push(indent(depth + 1) + arrName + ".add(" + expr(arg) + ")");
                }
            }
            out.push(indent(depth) + "}");
            // mutableListOf<T>() already implements List<T> and has no .asList().
        } else {
            final boundStr = loopBound(plan.loop.bound);
            out.push(indent(depth) + "val " + arrName + " = Array(" + boundStr + ") { " + localName(plan.loop.index) + " ->");
            for (step in plan.steps) {
                switch (step) {
                    case NonStoreBatch(batch):
                        for (l in blockLines(batch, depth + 1))
                            out.push(l);
                    case StoreValue(value):
                        out.push(indent(depth + 1) + expr(value));
                    case PushValue(arg):
                        out.push(indent(depth + 1) + expr(arg));
                }
            }
            if (decodeBoundary) {
                out.push(indent(depth) + "}");
                asListReturn.set(plan.arr.id, "asList()");
            } else {
                out.push(indent(depth) + "}.toMutableList()");
            }
        }
        return out;
    }

    // ------------------------------------------------------------------
    // Expressions
    // ------------------------------------------------------------------

    function floatLiteral(source:String, addWidth:Bool = true):String {
        var s = source;
        final dot = s.indexOf(".");
        if (dot >= 0 && dot + 1 < s.length) {
            final next = s.charAt(dot + 1);
            if (next == "e" || next == "E")
                s = s.substring(0, dot + 1) + "0" + s.substring(dot + 1);
        } else if (dot == s.length - 1) {
            s += "0";
        } else if (dot < 0 && s.indexOf("e") < 0 && s.indexOf("E") < 0) {
            s += ".0";
        }
        return FloatPrecision.isF32() && addWidth ? s + "f" : s;
    }

    /** Render a folded real through the module-real NaN/infinity constants (spec 23). */
    function foldedRealText(folded:FoldedReal):String {
        return switch (folded) {
            case FRNan: FloatPrecision.isF32() ? "Float.NaN" : "Double.NaN";
            case FRPosInfinity: FloatPrecision.isF32() ? "Float.POSITIVE_INFINITY" : "Double.POSITIVE_INFINITY";
            case FRNegInfinity: FloatPrecision.isF32() ? "Float.NEGATIVE_INFINITY" : "Double.NEGATIVE_INFINITY";
            case FRZero(negative): floatLiteral(negative ? "-0.0" : "0.0");
            // Unreachable: kotlinc never reports the min-subnormal literal
            // spelling as a diagnostic, so floatDivision never yields it.
            case FRLeastNonzero: "0.0";
        };
    }

    /** Wrap expr(e) + bottom-up presence into a Lowered value object. */
    function lower(e:TypedExpr):Lowered {
        final v = lowerTextPresence(expr(e), presenceFor(e));
        v.pos = e.pos;
        return v;
    }

    /** Build a Lowered from already-rendered text + bottom-up presence. */
    function lowerText(e:TypedExpr, text:String):Lowered {
        final v = lowerTextPresence(text, presenceFor(e));
        v.pos = e.pos;
        return v;
    }

    /** Bottom-up presence for one expression. (Presence) */
    function presenceFor(e:TypedExpr):Presence {
        return presenceOf(e);
    }

    /** Build a Lowered from already-rendered text + an explicit presence.
        pos is the Haxe source position of the lowered value; carrying it here
        lets every CoerceEvent record a sourceFile for per-file attribution. */
    function lowerTextPresence(text:String, presence:Presence, ?pos:haxe.macro.Expr.Position):Lowered {
        return {
            text: text,
            storage: null,
            presence: presence,
            errorDomain: null,
            unit: null,
            origin: null,
            pos: pos,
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
            case TConst(c):
                switch (c) {
                    case TInt(v): return Std.string(v);
                    case TFloat(f):
                        final s = Std.string(f);
                        return floatLiteral(s);
                    case TString(s): return quoteString(s);
                    case TBool(b): return b ? "true" : "false";
                    case TNull: return "null";
                    case TThis: return "this";
                    case TSuper: return "super";
                    case _: return fail(e, "constant has no Kotlin lowering");
                }
            case TLocal(v):
                if (subst.exists(v.id)) {
                    return subst.get(v.id);
                }
                return localName(v);
            case TArray(arr, idx):
                final mapReceiver = mapBackingReceiver(arr);
                // Haxe does not null-check a plain subscript: for a
                // nullable receiver it throws at run time (measured on the
                // reference interpreter: `g[0][1]` with a null g raises
                // "Null Access", while `g?.length` yields null). Only the
                // safe navigation in the source propagates absence. So a
                // nullable receiver is asserted and then indexed - `?.get()`
                // would both silence the throw and make chained subscripts
                // (`grid?.get(0).set(1, 20)`) uncompilable. (NullIndexThrows)
                final receiver = mapReceiver == null ? arr : mapReceiver;
                if ((isNullType(receiver.t) || nullableChainHop(receiver)) && !receiverProven(receiver)) {
                    return expr(receiver) + "!![" + expr(idx) + "]";
                }
                return expr(receiver) + "[" + expr(idx) + "]";
            case TBinop(OpDiv, l, r):
                // A literal/literal division with a literal zero divisor folds
                // to its IEEE quotient; kotlinc reports the unfolded spelling
                // as "division by zero". (ConstantFold)
                final foldedDivision = ConstantFold.floatDivision(l, r);
                if (foldedDivision != null)
                    return foldedRealText(foldedDivision);
                return binop(e, OpDiv, l, r);
            case TBinop(op, l, r):
                return binop(e, op, l, r);
            case TUnop(op, post, subj):
                return unop(e, op, post, subj);
            case TField(subj, fa):
                return field(subj, fa);
            case TTypeExpr(t):
                return typeExpr(t);
            case TParenthesis(inner):
                return "(" + expr(inner) + ")";
            case TObjectDecl(fields):
                return objectLiteral(e, fields);
            case TArrayDecl(elems):
                final typeArg = switch (e.t) {
                    case TInst(c, params) if (c.get().name == "Array" && params.length > 0):
                        "<" + types.of(params[0]) + ">";
                    case _: "";
                };
                // Haxe unifies Int and Float; widen Int elements to Float when
                // the array's element type is Float.
                final elemType = switch (e.t) {
                    case TInst(_, params) if (params.length > 0): params[0];
                    case _: null;
                };
                final elemFloat = isFloatType(elemType);
                final renderedElems = [
                    for (x in elems) {
                        var t = expr(x);
                        if (elemFloat && isIntOrLongType(emittedType(x))) t = intToFloatText(t);
                        if (elemType != null && !isNullType(elemType) && requiresNonNullCallArgument(x, t)) {
                            if (!isNullInitialized(x))
                                addProofExpr(x);
                            t = hardenAppend(t, (valueProven(x))
                                ? "!!"
                                : " ?: throw IllegalArgumentException(\"argument is null\")");
                        }
                        t;
                    }
                ];
                return "mutableListOf" + typeArg + "(" + renderedElems.join(", ") + ")";
            case TCall(fn, args):
                return call(fn, args);
            case TNew(c, params, args):
                return newExpr(c, params, args);
            case TMeta(_, inner):
                return expr(inner);
            case TCast(inner, _):
                // A cast into a marked wrapper is the wrapper's construction:
                // an abstract whose value is built by a static factory casts
                // its representation there, and Kotlin stores the
                // representation inline, so the class call is the conversion.
                final castTarget = ValueTypeSupport.markedAbstractOfType(e.t);
                if (castTarget != null) {
                    final castSource = ValueTypeSupport.markedAbstractOfType(inner.t);
                    if (castSource == null || !ValueTypeSupport.sameAbstract(castSource, castTarget)) {
                        imports.requireType(castTarget.module, castTarget.name);
                        var castText = expr(inner);
                        if (ValueTypeSupport.isFloatRepresentation(castTarget)
                            && (isIntOrLongType(inner.t) || isIntOrLongType(emittedType(inner))))
                            castText = intToFloatText(castText);
                        return castTarget.name + "(" + castText + ")";
                    }
                }
                // A cast out of a marked wrapper to its representation reads
                // the stored field. Kotlin keeps the representation inline in
                // the value class and does not unbox it at an argument,
                // assignment or return, so an inline accessor that returns
                // `this` as the representation (Haxe lowers `value` to
                // `cast wrapper`) must name the field or the wrapper leaks
                // into a site that takes the representation.
                final castWrapper = switch (Context.follow(inner.t)) {
                    case TAbstract(ref, params) if (params.length == 0):
                        final abs = ref.get();
                        ValueTypeSupport.isMarkedAbstract(abs) ? abs : null;
                    case _: null;
                };
                if (castWrapper != null) {
                    final representationName = ValueTypeSupport.representationFieldName(castWrapper);
                    // Inside the wrapper's own body the synthetic this local is
                    // bound to the representation field, so the operand already
                    // names the representation and must not name it twice.
                    // (ValueTypeCastUnbox)
                    final alreadyField = switch (stripWrap(inner).expr) {
                        case TLocal(v) if (subst.exists(v.id)): subst.get(v.id) == representationName;
                        case _: false;
                    };
                    if (!alreadyField && ValueTypeSupport.isRepresentationOf(e.t, castWrapper))
                        return expr(inner) + "." + representationName;
                }
                return expr(inner);
            case TEnumParameter(se, ef, index):
                // A collapsed single-case switch reads the payload outside
                // any `when` arm; the cast names the variant, and a
                // single-variant domain keeps the cast total.
                final en = switch (Context.follow(se.t)) {
                    case TEnum(r, _): r.get();
                    case _: return fail(e, "payload read subject is not a variant value");
                };
                final owner = state.payloadEnumOwners.get(en.module);
                final variant = switch (stripWrap(se).expr) {
                    case TLocal(v): enumVariants.get(v.id);
                    case _: null;
                };
                final substituted = switch (stripWrap(se).expr) {
                    case TLocal(v): subst.exists(v.id);
                    case _: false;
                };
                final narrowed = !substituted && (variant == ef.name || enumVariantKey(se) != null && enumVariantExpressions.exists(enumVariantKey(se)));
                if (owner != null) {
                    imports.requireType(en.pack.concat([owner]).join("."), owner);
                    return (narrowed ? expr(se) : "(" + expr(se) + " as " + owner + "." + ef.name + ")") + "." + payloadName(ef, index);
                }
                imports.requireType(en.module, en.name);
                return (narrowed ? expr(se) : "(" + expr(se) + " as " + en.name + "." + ef.name + ")") + "." + payloadName(ef, index);
            case TEnumIndex(se):
                final en = switch (Context.follow(se.t)) {
                    case TEnum(r, _): r.get();
                    case _: return fail(e, "enum index only lowers inside a variant switch");
                };
                imports.requireType(en.module, en.name);
                final arms = [
                    for (name => ef in en.constructs) {
                        final hasPayload = switch (ef.type) {
                            case TFun(_, _): true;
                            case _: false;
                        };
                        (hasPayload ? "is " : "") + en.name + "." + name + " -> " + ef.index;
                    }
                ];
                return "when (" + expr(se) + ") { " + arms.join("; ") + " }";
            case TFunction(f):
                // A lambda body may run after (or without) the enclosing
                // statement: render it in its own dominance scope.
                // (ExtractionSuppressesRepeat)
                final fnExtractions = extractionSnapshot();
                final fnText = functionLiteral(e, f);
                restoreExtractions(fnExtractions);
                return fnText;
            case TIf(c, t, f) if (f != null):
                // A null comparison a dominating guard already decided renders
                // only its live arm. (ConstantNullComparisonTernary)
                final deadArm = constantNullComparisonArm(c, t, f);
                if (deadArm != null) {
                    final deadText = expr(deadArm);
                    if (isFloatType(e.t) && isIntOrLongType(emittedType(deadArm))) {
                        // The ternary widened an Int arm to the Float result
                        // type; the folded arm keeps that widening so an outer
                        // boundary does not repeat it. (WideningIdempotence)
                        floatRenderedBinops.set(Std.string(e.pos), true);
                        return intToFloatText(deadText);
                    }
                    return deadText;
                }
                final coalescing = coalescingSiteFor(e);
                if (coalescing != null) {
                    // `x ?: null` equals x for every value: a null default
                    // adds no branch, so the fold is the plain value.
                    // (NullDefaultIdentityFold)
                    final identityNull = isNullLiteral(coalescing.defaultExpr)
                        || (StringTools.trim(expr(coalescing.defaultExpr)) == "null");
                    if (currentLocalName != null && currentClass != null && currentField != null && !identityNull) {
                        final value = DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, currentLocalName, coalescing.parameter);
                        if (value != null)
                            return hardenAppend(expr(coalescing.valueExpr), " ?: " + coalescingDefaultText(value, coalescing.valueExpr.t));
                    }
                    if (identityNull)
                        return expr(coalescing.valueExpr);
                    if (DefaultArgExpander.isNormalizationSource(coalescing.defaultExpr.pos))
                        return hardenAppend(expr(coalescing.valueExpr), " ?: " + expr(coalescing.defaultExpr));
                    return expr(coalescing.valueExpr);
                }
                final condition = KotlinCoerce.coerce(lower(c), conditionDest());
                final base = proofSnapshot();
                // Arms render in their own dominance scope.
                // (ExtractionSuppressesRepeat)
                final armExtractions = extractionSnapshot();
                final thenProofs = conditionProofs(c).thenPath;
                addProofs(thenProofs);
                addLocalProofs(thenProofs);
                final thenTextRaw = expr(t);
                final thenText = switch (stripWrap(t).expr) {
                    case TArray(_, _) if (isNullType(t.t) && conditionChecksNotNull(c, thenTextRaw)):
                        KotlinCoerce.coerce(lowerTextPresence(thenTextRaw, MaybeAbsent, t.pos), returnDest(false));
                    case _: thenTextRaw;
                };
                restoreExtractions(armExtractions);
                final afterThen = proofSnapshot();
                restoreProofs(base);
                final elseProofs = conditionProofs(c).elsePath;
                addProofs(elseProofs);
                addLocalProofs(elseProofs);
                final elseText = expr(f);
                restoreExtractions(armExtractions);
                final afterElse = proofSnapshot();
                restoreProofs(intersectProofs(base, afterThen, afterElse));
                // Haxe promotes nullable Float branches with integer literals
                // to Float. Kotlin otherwise infers their common type as
                // Number & Comparable<*>, which cannot satisfy a Float result.
                final branchThen = isFloatType(e.t) && isIntOrLongType(emittedType(t)) ? intToFloatText(thenText) : thenText;
                final branchElse = isFloatType(e.t) && isIntOrLongType(emittedType(f)) ? intToFloatText(elseText) : elseText;
                // A widened arm renders a Float value inside the if: the
                // rendered if expression is Float, so an outer widening at
                // an argument or assignment boundary would repeat the
                // conversion. (WideningIdempotence)
                if (branchThen != thenText || branchElse != elseText)
                    floatRenderedBinops.set(Std.string(e.pos), true);
                return "(if (" + condition + ") " + branchThen + " else " + branchElse + ")";
            case TSwitch(_, _, _):
                return switchExpression(e);
            case TTry(body, catches) if (catches.length == 1):
                return tryExpression(body, catches[0]);
            case TTry(_, _):
                return fail(e, "try region handles exactly one exception domain");
            case TBlock(stmts):
                return blockExpression(stmts);
            case TIf(_, _, null) | TWhile(_, _, _):
                return "run {\n" + stmtLines(e, 1).join("\n") + "\n}";
            case _:
                return fail(e, "expression has no Kotlin lowering in the subset: " + Std.string(e.expr));
        }
    }

    /**
        The operand of a cast out of a marked wrapper to its representation.
        Such a cast names no field: the wrapper stores the representation, and
        the Kotlin emitter appends the stored field at the site that needs it.
    **/
    function wrapperCastInner(e:TypedExpr):Null<TypedExpr> {
        return switch (e.expr) {
            case TCast(inner, _):
                final abs = ValueTypeSupport.markedAbstractOfType(inner.t);
                abs != null && ValueTypeSupport.isRepresentationOf(e.t, abs) ? inner : null;
            case _: null;
        };
    }

    /**
        The two wrapper operands of an equality whose sides both unbox the same
        value wrapper. Kotlin compares value classes by their stored
        representation, so the wrapper comparison already carries the source's
        meaning and the operands are lowered without the unboxing cast.
    **/
    function sameWrapperCastPair(l:TypedExpr, r:TypedExpr):Null<{left:TypedExpr, right:TypedExpr}> {
        final left = wrapperCastInner(l);
        final right = wrapperCastInner(r);
        if (left == null || right == null)
            return null;
        final leftAbs = ValueTypeSupport.markedAbstractOfType(left.t);
        final rightAbs = ValueTypeSupport.markedAbstractOfType(right.t);
        return leftAbs != null && rightAbs != null && ValueTypeSupport.sameAbstract(leftAbs, rightAbs)
            ? {left: left, right: right} : null;
    }

    /** Lowers an abstract implementation block to a Kotlin value wrapper. */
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
        imports.requireType(abs.module, abs.name);
        final locals = plan.locals;
        final nativeOperator = plan.nativeOperator;
        return switch (plan.kind) {
            case ValueTypeBinary(op, left, right):
                final field = plan.field;
                if (field == null) expr(value) else {
                    final asRepresentation = nativeOperator && field.name == currentField;
                    final rendered = valueTypeOperand(left, locals, abs, asRepresentation) + " " + opStr(op) + " "
                        + valueTypeOperand(right, locals, abs, asRepresentation);
                    nativeOperator
                    && field.name == currentField ? abs.name + "(" + rendered + ")" : rendered;
                }
            case ValueTypeUnary(op, subject):
                final field = plan.field;
                if (field == null) expr(value) else {
                    final asRepresentation = nativeOperator && field.name == currentField;
                    final rendered = "-" + valueTypeOperand(subject, locals, abs, asRepresentation);
                    nativeOperator
                    && field.name == currentField ? abs.name + "(" + rendered + ")" : rendered;
                }
            case _: abs.name + "(" + valueTypeCtorArg(value, locals, abs) + ")";
        };
    }

    /**
        Value-type constructor argument widening for Kotlin calls. Haxe
        unifies Int and Float, so an Int argument to a Float-backed value
        wrapper renders Int text; the wrapper constructor takes the Float
        representation, so the argument widens. The plan locals map resolves
        the inline constructor's synthetic parameter local back to the
        original argument before the check.
    */
    function valueTypeCtorArg(value:TypedExpr, locals:Map<Int, TypedExpr>, abs:AbstractType):String {
        // An inline wrapper constructor binds its argument to a local named
        // after the parameter. That binding is a synthetic local of the
        // wrapper block, so the representation value resolves through it
        // and renders the original argument, never the parameter name.
        final resolved = switch (stripWrap(value).expr) {
            case TLocal(v) if (locals.exists(v.id)): locals.get(v.id);
            case _: value;
        };
        var text = expr(resolved);
        // A nullable field read narrowed by a guard still renders a nullable
        // value in Kotlin (cross-module public properties cannot smart-cast),
        // so the value-type wrapper needs a non-null argument. Extract before
        // any Int->Float widening. (ValueTypeCtorArgExtraction)
        final declaredNullableField = switch (stripWrap(resolved).expr) {
            case TField(_, FInstance(_, _, cf)) | TField(_, FStatic(_, cf)): isNullType(cf.get().type);
            case _: false;
        };
        if (requiresNonNullCallArgument(resolved, text) || declaredNullableField)
            text = hardenAppend(text, "!!");
        if (ValueTypeSupport.isFloatRepresentation(abs)
            && (isIntOrLongType(resolved.t) || isIntOrLongType(emittedType(resolved))))
            return intToFloatText(text);
        return text;
    }

    function valueTypeLocalValues(wrapper:TypedExpr):Map<Int, TypedExpr> {
        return PolicyQueries.valueTypeLocalValues(wrapper);
    }

    function valueTypeOperand(value:TypedExpr, locals:Map<Int, TypedExpr>, ?abs:AbstractType, asRepresentation:Bool = false):String {
        var source = value;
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
        switch (stripWrap(value).expr) {
            case TLocal(v) if (locals.exists(v.id)):
                return expr(locals.get(v.id));
            case _:
        }
        // The operator path appends the representation field itself, so an
        // outer unboxing cast on the operand is stripped here: its target is
        // exactly the value this function is about to name, and rendering it
        // would name the field twice. (ValueTypeCastUnbox)
        final renderedSource = switch (value.expr) {
            case TCast(inner, _) if (abs != null && wrapperCastInner(value) != null
                && ValueTypeSupport.sameAbstract(ValueTypeSupport.markedAbstractOfType(inner.t), abs)): inner;
            case _: value;
        };
        final rendered = expr(renderedSource);
        final fieldName = abs == null ? "" : ValueTypeSupport.representationFieldName(abs);
        final alreadyRepresentation = switch (stripWrap(value).expr) {
            case TLocal(v) if (subst.exists(v.id) && subst.get(v.id) == fieldName): true;
            case _: false;
        };
        return asRepresentation && wrapperOperand && !alreadyRepresentation ? rendered + "." + fieldName : rendered;
    }

    function enumQuery(e:TypedExpr):Null<String> {
        return switch (PolicyQueries.enumQueryPlan(e)) {
            case null: null;
            case LengthCount(count): Std.string(count);
            case AliasIndex(subj, index): expr(subj) + "[" + expr(index) + "]";
            case EntryIndex(en, index):
                imports.requireType(en.module, en.name);
                en.name + ".entries[" + expr(index) + "]";
            case EnumKindQuery(kind, en, args):
                imports.requireType(en.module, en.name);
                switch (kind) {
                    case QCollection: en.name + ".entries";
                    case QName:
                        // The argument may render nullable (e.g. Type.enumConstructor
                        // of a nullable expression); choose the separator from the
                        // rendered nullability.
                        final arg = args[0];
                        final argText = expr(arg);
                        final nullable = presenceOf(arg) == MaybeAbsent
                            || (isNullType(arg.t) && !receiverProven(arg))
                            || (nullableChainHop(arg) && !receiverProven(arg))
                            || (StringTools.endsWith(argText, "}") && argText.indexOf("firstOrNull {") >= 0);
                        argText + (nullable ? "?.name" : ".name");
                    case QLookup: en.name + ".entries.firstOrNull { it.name == " + expr(args[1]) + " }";
                }
        }
    }

    function functionLiteral(literal:TypedExpr, f:TFunc):String {
        final rp = KotlinType.stdResultParams(f.t);
        final captureResult = rp != null && functionTypeExpected;
        final ret = rp != null && !captureResult ? types.of(rp.ok) : types.of(f.t);
        final retStr = ret == "Unit" ? "" : ": " + ret;
        // A nested function or lambda declares its own return type in TFunc.t
        // and emits that declaration as the literal result annotation, so the
        // returns in its body are judged against the declaration and never against the
        // enclosing member return type. Without the swap a `return null` inside a
        // Null<T>-returning literal inherits the outer non-null return type and
        // hardens to `return null!!`. (NestedFunctionNullableReturn)
        if (prepared == null)
            Context.error("function literal has no prepared enclosing body", literal.pos);
        final nestedFacts = prepared.source.nestedAt(literal);
        if (nestedFacts == null)
            Context.error("function literal has no nested source facts", literal.pos);
        final nested = new KotlinPreparedFunction(f.expr, nestedFacts, NestedBody, f.t, scanBodyWrites(f.expr), scanClosureWrites(f.expr));
        final savedFunctionTypeExpected = functionTypeExpected;
        functionTypeExpected = false;
        final rendered = withPrepared(nested, function():{params:String, body:String} {
            for (a in f.args) {
                reserveName(a.v.name);
                localNames.set(a.v.id, KotlinNameEscape.escape(a.v.name));
            }
            final params = [for (a in f.args) '${localName(a.v)}: ${types.of(a.v.t)}'].join(", ");
            recordDeclarationStorage(nested, f.expr);
            currentReturnType = f.t;
            // A literal emits its declared return type verbatim.
            currentReturnAllowsNullable = false;
            return {params: params, body: blockLines(statementsOf(f.expr), 1).join("\n")};
        });
        functionTypeExpected = savedFunctionTypeExpected;
        if (captureResult) {
            imports.requireBoringCapture();
            final okType = types.of(rp.ok);
            final errType = types.of(rp.err);
            return 'fun(${rendered.params})$retStr {\n    return captureResult<$okType, $errType> {\n        fun __result_fn(): $okType {\n${rendered.body}\n        }\n        __result_fn()\n    }\n}';
        }
        return 'fun(${rendered.params})$retStr {\n' + rendered.body + '\n}';
    }

    // ------------------------------------------------------------------
    // Zero-allocation std.Result<T, E> lowering (features/06)
    // ------------------------------------------------------------------

    static final resultFileLinesCache:Map<String, String> = [];

    function resultSiteLabel(pos:haxe.macro.Expr.Position):String {
        final info = Context.getPosInfos(pos);
        final slash = Math.max(info.file.lastIndexOf("/"), info.file.lastIndexOf("\\"));
        final base = slash >= 0 ? info.file.substr(Std.int(slash) + 1) : info.file;
        var line = 1;
        if (info.min >= 0 && sys.FileSystem.exists(info.file)) {
            var content = resultFileLinesCache.get(info.file);
            if (content == null) {
                content = sys.io.File.getContent(info.file);
                resultFileLinesCache.set(info.file, content);
            }
            final limit = info.min < content.length ? info.min : content.length;
            for (i in 0...limit) {
                if (content.charCodeAt(i) == 10) {
                    line += 1;
                }
            }
        }
        return base + ":" + line;
    }

    function isStdResultCtorCall(e:TypedExpr):Null<{name:String, arg:TypedExpr}> {
        return switch (stripWrap(e).expr) {
            case TCall({expr: TField(_, FEnum(er, ef))}, args) if (KotlinType.isStdResultEnum(er.get()) && args.length == 1):
                {name: ef.name, arg: args[0]};
            case _:
                null;
        };
    }

    function isDirectResultCall(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TCall(fn, _) if (KotlinType.isStdResultType(e.t)):
                switch (stripWrap(fn).expr) {
                    case TField(_, FEnum(er, _)) if (KotlinType.isStdResultEnum(er.get())): false;
                    case TLocal(v): directResultLocals.exists(v.id);
                    case _: true;
                }
            case _:
                false;
        };
    }

    function isDirectResultBlock(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TBlock(stmts) if (stmts.length > 0):
                isDirectResultCall(stmts[stmts.length - 1]);
            case _:
                isDirectResultCall(e);
        };
    }

    function renderCapturedResult(e:TypedExpr, rp:{ok:Type, err:Type}):String {
        imports.requireBoringCapture();
        return "captureResult<" + types.of(rp.ok) + ", " + types.of(rp.err) + "> { " + expr(e) + " }";
    }

    function unpackResultArm(e:TypedExpr):{boundVar:Null<TVar>, body:TypedExpr} {
        final cur = stripWrap(e);
        return switch (cur.expr) {
            case TMeta(_, inner):
                unpackResultArm(inner);
            case TBlock(stmts) if (stmts.length == 2):
                switch (stripWrap(stmts[0]).expr) {
                    case TVar(v, init) if (init != null):
                        switch (stripWrap(init).expr) {
                            case TEnumParameter(_, _, 0):
                                followResultArmAlias(v, stmts[1]);
                            case _:
                                {boundVar: null, body: cur};
                        }
                    case _:
                        {boundVar: null, body: cur};
                }
            case TBlock(stmts) if (stmts.length == 1):
                unpackResultArm(stmts[0]);
            case _:
                {boundVar: null, body: cur};
        };
    }

    function followResultArmAlias(bound:TVar, body:TypedExpr):{boundVar:Null<TVar>, body:TypedExpr} {
        final cur = unwrapSingleBlock(body);
        return switch (cur.expr) {
            case TBlock(stmts) if (stmts.length == 2):
                switch (stripWrap(stmts[0]).expr) {
                    case TVar(alias, init) if (init != null):
                        switch (stripWrap(init).expr) {
                            case TLocal(lv) if (lv.id == bound.id):
                                followResultArmAlias(alias, stmts[1]);
                            case _:
                                {boundVar: bound, body: cur};
                        }
                    case _:
                        {boundVar: bound, body: cur};
                }
            case _:
                {boundVar: bound, body: cur};
        };
    }

    function unwrapSingleBlock(e:TypedExpr):TypedExpr {
        final cur = stripWrap(e);
        return switch (cur.expr) {
            case TMeta(_, inner): unwrapSingleBlock(inner);
            case TBlock(stmts) if (stmts.length == 1): unwrapSingleBlock(stmts[0]);
            case _: cur;
        };
    }

    function renderResultErrMapper(mapFn:TypedExpr, errType:Type, errExpr:String):String {
        final errTypeStr = types.of(errType);
        final typedErr = '($errExpr as $errTypeStr)';
        return switch (stripWrap(mapFn).expr) {
            case TField(_, FStatic(c, cf)):
                staticRef(c.get(), cf.get().name) + '($typedErr)';
            case TField(_, FEnum(er, ef)):
                final en = er.get();
                final owner = state.payloadEnumOwners.get(en.module);
                if (owner != null) {
                    imports.requireType(en.pack.concat([owner]).join("."), owner);
                    owner + "." + ef.name + '($typedErr)';
                } else {
                    imports.requireType(en.module, en.name);
                    en.name + "." + ef.name + '($typedErr)';
                }
            case TFunction(fn) if (fn.args.length == 1):
                final p = fn.args[0].v;
                final prev = subst.get(p.id);
                subst.set(p.id, typedErr);
                final bodyExpr = switch (stripWrap(fn.expr).expr) {
                    case TBlock(stmts) if (stmts.length == 1):
                        switch (stripWrap(stmts[0]).expr) {
                            case TReturn(inner) if (inner != null): expr(inner);
                            case _: expr(stmts[0]);
                        }
                    case TReturn(inner) if (inner != null): expr(inner);
                    case _: expr(fn.expr);
                };
                if (prev != null) subst.set(p.id, prev) else subst.remove(p.id);
                bodyExpr;
            case _:
                expr(mapFn) + '($typedErr)';
        };
    }

    function renderDirectSubjectExpr(se:TypedExpr):String {
        return switch (stripWrap(se).expr) {
            case TBlock(stmts):
                final out = ["run {"];
                runBlockScopes.push(scanBlockOuterWrites(stmts));
                for (l in blockLines(stmts, 1))
                    out.push(l);
                runBlockScopes.pop();
                out.push("}");
                out.join("\n");
            case _:
                expr(se);
        };
    }

    function tryResultPropagationForSubject(
        sw:TypedExpr,
        se:TypedExpr,
        en:EnumType,
        cases:Array<{values:Array<TypedExpr>, expr:TypedExpr}>,
        def:Null<TypedExpr>
    ):Null<String> {
        if (def != null || cases.length != 2) {
            return null;
        }
        final table = new Map<Int, EnumField>();
        for (_ => ef in en.constructs) {
            table.set(ef.index, ef);
        }
        var okCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        var errCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        for (c in cases) {
            if (c.values.length != 1) {
                return null;
            }
            final idx = switch (c.values[0].expr) {
                case TConst(TInt(v)): v;
                case _: return null;
            };
            final ef = table.get(idx);
            if (ef == null) {
                return null;
            }
            if (ef.name == "Ok") okCase = c;
            else if (ef.name == "Err") errCase = c;
            else return null;
        }
        if (okCase == null || errCase == null) {
            return null;
        }
        final okArm = unpackResultArm(okCase.expr);
        final errArm = unpackResultArm(errCase.expr);
        if (okArm.boundVar == null || errArm.boundVar == null) {
            return null;
        }
        // Ok arm must yield its bound value.
        final okMatches = switch (stripWrap(okArm.body).expr) {
            case TLocal(lv): lv.id == okArm.boundVar.id;
            case _: false;
        };
        if (!okMatches) {
            return null;
        }
        // Err arm must be `return std.Result.Err(errVar)` or `return std.Result.Err(mapFn(errVar))`.
        final retInner = switch (stripWrap(errArm.body).expr) {
            case TReturn(r) if (r != null): r;
            case _: return null;
        };
        final errCtor = isStdResultCtorCall(retInner);
        if (errCtor == null || errCtor.name != "Err") {
            return null;
        }
        final errArg = stripWrap(errCtor.arg);
        var mapFn:Null<TypedExpr> = null;
        switch (errArg.expr) {
            case TLocal(lv) if (lv.id == errArm.boundVar.id):
            case TCall(fn, args) if (args.length == 1):
                switch (stripWrap(args[0]).expr) {
                    case TLocal(lv) if (lv.id == errArm.boundVar.id):
                        mapFn = fn;
                    case _: return null;
                }
            case _:
                return null;
        }
        final site = resultSiteLabel(sw.pos);
        final direct = isDirectResultBlock(se);
        final errType = errArm.boundVar.t;
        if (mapFn == null) {
            // Same-domain propagation (ResultTools.propagate).
            if (direct) {
                return renderDirectSubjectExpr(se);
            }
            imports.requireBoringErr();
            imports.requireBoringResult();
            final subjStr = renderDirectSubjectExpr(se);
            final rp = KotlinType.stdResultParams(se.t);
            final okCast = rp != null ? " as " + types.of(rp.ok) : "";
            return 'when (val __res = $subjStr) {\n    is BoringResult.Ok<*> -> __res.value$okCast\n    is BoringResult.Err<*> -> throw _BoringErr(__res.error, "$site")\n}';
        } else {
            // Cross-domain propagation (ResultTools.propagateWith).
            imports.requireBoringErr();
            final mapped = renderResultErrMapper(mapFn, errType, "__ex.payload");
            if (direct) {
                final subjStr = renderDirectSubjectExpr(se);
                return 'try {\n    $subjStr\n} catch (__ex: _BoringErr) {\n    __ex.pushTrace("$site")\n    throw _BoringErr($mapped, __ex.origin, __ex.trail)\n}';
            }
            imports.requireBoringResult();
            final subjStr = renderDirectSubjectExpr(se);
            final rp = KotlinType.stdResultParams(se.t);
            final okCast = rp != null ? " as " + types.of(rp.ok) : "";
            final errArg = '(__res.error as ${types.of(errType)})';
            final mappedRes = renderResultErrMapper(mapFn, errType, errArg);
            return 'when (val __res = $subjStr) {\n    is BoringResult.Ok<*> -> __res.value$okCast\n    is BoringResult.Err<*> -> throw _BoringErr($mappedRes, "$site")\n}';
        }
    }

    function tryDirectResultSwitch(
        sw:TypedExpr,
        se:TypedExpr,
        en:EnumType,
        cases:Array<{values:Array<TypedExpr>, expr:TypedExpr}>
    ):Null<String> {
        if (cases.length != 2) {
            return null;
        }
        final table = new Map<Int, EnumField>();
        for (_ => ef in en.constructs) {
            table.set(ef.index, ef);
        }
        var okCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        var errCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        for (c in cases) {
            if (c.values.length != 1) return null;
            final idx = switch (c.values[0].expr) {
                case TConst(TInt(v)): v;
                case _: return null;
            };
            final ef = table.get(idx);
            if (ef == null) return null;
            if (ef.name == "Ok") okCase = c;
            else if (ef.name == "Err") errCase = c;
            else return null;
        }
        if (okCase == null || errCase == null) return null;
        final rp = KotlinType.stdResultParams(se.t);
        if (rp == null) return null;
        imports.requireBoringErr();
        final okArm = unpackResultArm(okCase.expr);
        final errArm = unpackResultArm(errCase.expr);
        final okBody = {
            if (okArm.boundVar != null) subst.set(okArm.boundVar.id, "__v");
            final b = expr(okArm.body);
            if (okArm.boundVar != null) subst.remove(okArm.boundVar.id);
            b;
        };
        final errTypeStr = types.of(rp.err);
        final errBody = {
            if (errArm.boundVar != null) subst.set(errArm.boundVar.id, '(__ex.payload as $errTypeStr)');
            final b = expr(errArm.body);
            if (errArm.boundVar != null) subst.remove(errArm.boundVar.id);
            b;
        };
        final callStr = expr(se);
        return 'try {\n    val __v = $callStr\n    $okBody\n} catch (__ex: _BoringErr) {\n    $errBody\n}';
    }

    // ------------------------------------------------------------------
    // Variant switches and try regions (features/01, features/06)
    // ------------------------------------------------------------------

    /**
        Renders an enum switch as a `when` expression. The typer hands the
        switch over with the subject wrapped in TEnumIndex and case values
        as construct-index constants; payload captures arrive as TEnumParameter
        initializations in the arm block and bind to property reads on the
        subject, which the `is` arm smart-casts to the variant type.
    **/
    function valueSwitchExpression(subj:TypedExpr, cases:Array<{values:Array<TypedExpr>, expr:TypedExpr}>, def:Null<TypedExpr>):String {
        final arms:Array<String> = [];
        for (c in cases) {
            final pats = [for (v in c.values) expr(v)];
            arms.push(pats.join(", ") + " -> " + valueSwitchArm(c.expr));
        }
        if (def != null) {
            arms.push("else -> " + valueSwitchArm(def));
        } else {
            arms.push("else -> Unit");
        }
        return "when (" + expr(subj) + ") { " + arms.join("; ") + " }";
    }

    function valueSwitchArm(body:TypedExpr):String {
        final stripped = stripWrap(body);
        switch (stripped.expr) {
            case TBlock(stmts) if (stmts.length == 0):
                return "Unit";
            case TBlock(stmts):
                final lines:Array<String> = [];
                for (i in 0...stmts.length) {
                    final s = stripWrap(stmts[i]);
                    if (i == stmts.length - 1) {
                        switch (s.expr) {
                            case TReturn(r) if (r != null): lines.push("return " + expr(r));
                            case TReturn(_): lines.push("return");
                            case TBreak: lines.push("break");
                            case TContinue: lines.push("continue");
                            case _:
                                final isVoid = switch (Context.follow(s.t)) {
                                    case TAbstract(a, _) if (a.get().name == "Void"): true;
                                    case _: false;
                                };
                                if (isVoid) {
                                    for (l in stmtLines(s, 0))
                                        lines.push(l);
                                } else {
                                    lines.push(expr(s));
                                }
                        }
                    } else {
                        for (l in stmtLines(s, 0))
                            lines.push(l);
                    }
                }
                return "{ " + lines.join("; ") + " }";
            case TReturn(r) if (r != null):
                return "return " + expr(r);
            case TReturn(_):
                return "return";
            case TBreak:
                return "break";
            case TContinue:
                return "continue";
            case _:
                final isVoid = switch (Context.follow(stripped.t)) {
                    case TAbstract(a, _) if (a.get().name == "Void"): true;
                    case _: false;
                };
                if (isVoid || switch (stripped.expr) { case TIf(_): true; case _: false; }) {
                    return "{ " + stmtLines(stripped, 0).join("; ") + " }";
                }
                return expr(stripped);
        }
    }

    function switchExpression(sw:TypedExpr):String {
        sw = stripWrap(sw);
        final parts = switch (sw.expr) {
            case TSwitch(subj, cases, def): {subj: subj, cases: cases, def: def};
            case _: return fail(sw, "not a switch");
        }
        final subj = stripWrap(parts.subj);
        final se = switch (subj.expr) {
            case TEnumIndex(inner): inner;
            case _: null;
        }
        if (se == null) {
            return valueSwitchExpression(subj, parts.cases, parts.def);
        }
        if (parts.def != null) {
            return fail(sw, "variant switch carries a default arm (V15)");
        }
        final en = switch (se.t) {
            case TEnum(enumRef, _): enumRef.get();
            case _: return fail(sw, "variant switch subject is not a variant value");
        }
        final isStdRes = KotlinType.isStdResultEnum(en);
        if (isStdRes) {
            if (KotlinType.isStdResultType(currentReturnType)) {
                final prop = tryResultPropagationForSubject(sw, se, en, parts.cases, parts.def);
                if (prop != null) {
                    return prop;
                }
            }
            if (isDirectResultCall(se)) {
                final direct = tryDirectResultSwitch(sw, se, en, parts.cases);
                if (direct != null) {
                    return direct;
                }
            }
            imports.requireBoringResult();
        }
        final subjStr = expr(se);
        final owner = state.payloadEnumOwners.get(en.module);
        final receiver = isStdRes ? "BoringResult" : (owner != null ? owner : en.name);
        if (!isStdRes) {
            if (owner != null) {
                imports.requireType(en.pack.concat([owner]).join("."), owner);
            } else {
                imports.requireType(en.module, en.name);
            }
        }
        final table = new Map<Int, EnumField>();
        for (name => ef in en.constructs) {
            table.set(ef.index, ef);
        }
        final out = ["when (" + subjStr + ") {"];
        for (c in parts.cases) {
            final fields:Array<EnumField> = [];
            for (value in c.values) {
                final index = switch (value.expr) {
                    case TConst(TInt(v)): v;
                    case _: return fail(sw, "variant switch case is not a constant index");
                }
                final ef = table.get(index);
                if (ef == null) {
                    return fail(sw, "variant switch case index has no construct");
                }
                fields.push(ef);
                switch (stripWrap(se).expr) {
                    case TLocal(v):
                        enumVariants.set(v.id, ef.name);
                    case _:
                }
                final variantKey = enumVariantKey(se);
                if (variantKey != null)
                    enumVariantExpressions.set(variantKey, ef.name);
            }
            // Each when arm renders in its own dominance scope.
            // (ExtractionSuppressesRepeat)
            final armExtractions = extractionSnapshot();
            final arm = armLines(c.expr, sw.t);
            restoreExtractions(armExtractions);
            // The `is` pattern smart-casts the subject to the variant, so
            // payload captures read as properties on it. Arms separate by
            // newline; Kotlin `when` takes no comma between arms.
            final patterns = [
                for (ef in fields) (isValueEnum(en) ? "" : "is ") + receiver + "." + ef.name + (isStdRes ? "<*>" : "")
            ];
            out.push("    " + patterns.join(", ") + " -> " + arm[0]);
            for (i in 1...arm.length) {
                out.push("    " + arm[i]);
            }
        }
        out.push("}");
        return out.join("\n");
    }

    static function isValueEnum(en:EnumType):Bool {
        return PolicyQueries.isValueEnum(en);
    }

    /**
        Renders one switch arm. Payload captures fold into property reads on
        the subject; other declarations stay; the trailing statement is the
        arm value. A single-expression arm renders inline, anything longer
        renders as a block.
    **/
    function armLines(e:TypedExpr, switchType:Null<Type>):Array<String> {
        final decls:Array<String> = [];
        final sideStmts:Array<String> = [];
        var value:Null<String> = null;
        var valueExpr:Null<TypedExpr> = null;
        for (step in PolicyQueries.variantArmPlan(e)) {
            switch (step) {
                case PayloadCapture(v, subject, ef, index):
                    final sub = stripWrap(subject);
                    final subSubstituted = switch (sub.expr) {
                        case TLocal(sv): subst.exists(sv.id);
                        case _: false;
                    };
                    final subjStr = if (!KotlinType.isStdResultType(subject.t) && subSubstituted) {
                        switch (Context.follow(subject.t)) {
                            case TEnum(er, _):
                                final en = er.get();
                                final owner = state.payloadEnumOwners.get(en.module);
                                if (owner != null) {
                                    imports.requireType(en.pack.concat([owner]).join("."), owner);
                                    "(" + expr(subject) + " as " + owner + "." + ef.name + ")";
                                } else {
                                    imports.requireType(en.module, en.name);
                                    "(" + expr(subject) + " as " + en.name + "." + ef.name + ")";
                                }
                            case _: expr(subject);
                        }
                    } else {
                        expr(subject);
                    };
                    final raw = subjStr + "." + payloadName(ef, index);
                    if (KotlinType.isStdResultType(subject.t)) {
                        subst.set(v.id, "(" + raw + " as " + types.of(v.t) + ")");
                    } else {
                        subst.set(v.id, raw);
                    }
                case ForwardOrDecl(v, init, source):
                    if (!mutated.exists(v.id) && !bodyWritesLocal(v.id) && subst.exists(source.id)) {
                        subst.set(v.id, subst.get(source.id));
                    } else {
                        if (valueExpr != null) {
                            sideStmts.push(value);
                            value = null;
                            valueExpr = null;
                        }
                        final ann = PolicyQueries.isNullableType(v.t) && !PolicyQueries.isNullableType(init.t) ? ": " + types.of(v.t) : "";
                        final line = (bodyWritesLocal(v.id) ? "var " : "val ") + localName(v) + ann + " = " + expr(init);
                        if (sideStmts.length > 0) sideStmts.push(line) else decls.push(line);
                    }
                case PlainDecl(v, init):
                    if (valueExpr != null) {
                        sideStmts.push(value);
                        value = null;
                        valueExpr = null;
                    }
                    final rp = KotlinType.stdResultParams(v.t);
                    final rendered = (rp != null && isDirectResultCall(init))
                        ? renderCapturedResult(init, rp)
                        : expr(init);
                    final line = (bodyWritesLocal(v.id) ? "var " : "val ") + localName(v) + " = " + rendered;
                    if (sideStmts.length > 0) sideStmts.push(line) else decls.push(line);
                case OtherStatement(s, _, _):
                    // Every side-effect statement renders: an earlier
                    // assignment demotes to a plain statement so a multi-
                    // write arm keeps all its writes. (MultiStatementArm)
                    if (valueExpr != null)
                        sideStmts.push(value);
                    value = switch (stripWrap(s).expr) {
                        case TReturn(null): inTestRunnerLambda ? "return@run" : "return";
                        case TReturn(ret):
                            final ctor = KotlinType.isStdResultType(currentReturnType) ? isStdResultCtorCall(ret) : null;
                            if (ctor != null) {
                                if (ctor.name == "Ok") {
                                    "return " + expr(ctor.arg);
                                } else {
                                    imports.requireBoringErr();
                                    final site = resultSiteLabel(ret.pos);
                                    'throw _BoringErr(${expr(ctor.arg)}, "$site")';
                                }
                            } else {
                                (inTestRunnerLambda ? "return@run " : "return ") + expr(ret);
                            }
                        case _:
                            final strippedS = stripWrap(s);
                            final isVoidStmt = switch (strippedS.expr) {
                                case TIf(_, _, _) | TWhile(_, _, _): switch (Context.follow(strippedS.t)) {
                                    case TAbstract(a, _) if (a.get().name == "Void"): true;
                                    case _: false;
                                };
                                case _: false;
                            };
                            if (isVoidStmt) {
                                for (l in stmtLines(s, 0))
                                    sideStmts.push(l);
                                "Unit";
                            } else {
                                expr(s);
                            }
                    };
                    valueExpr = s;
                case MissingInit(s):
                    Context.error("kotlin target: declaration without initializer has no lowering", s.pos);
            }
        }
        if (value == null) {
            return ["Unit"];
        }
        // Haxe unifies Int and Float; widen Int arm values to Float when the
        // switch's unified type is Float, or when the enclosing function
        // expects a Float return.
        final effectiveType = isFloatType(switchType) ? switchType : currentReturnType;
        if (isFloatType(effectiveType) && valueExpr != null && isIntOrLongType(emittedType(valueExpr)))
            value = intToFloatText(value);
        if (sideStmts.length == 0 && decls.length == 0) {
            return [value];
        }
        if (sideStmts.length == 0) {
            final out = ["{"];
            for (d in decls) {
                out.push("    " + d);
            }
            out.push("    " + value);
            out.push("}");
            return out;
        }
        // Multi-write arm: the writes render as bare statements and the
        // trailing value closes the block. (MultiStatementArm)
        final out = ["{"];
        for (d in decls) {
            out.push("    " + d);
        }
        for (st in sideStmts) {
            out.push("    " + st);
        }
        out.push("    " + value);
        out.push("}");
        return out;
    }

    /**
        Renders a try region. Kotlin `try` is an expression, so statement and
        expression positions share one shape; the catch variable is typed with
        the exception class and registered so payload access on it lowers to
        the variable itself (features/06 catch-site lowering). `prefix`
        carries the binding or return the region produces its value for.
    **/
    function tryLines(body:TypedExpr, c:{v:TVar, expr:TypedExpr}, depth:Int, prefix:String):Array<String> {
        final varName = localName(c.v);
        final varType = types.of(c.v.t);
        final out = [indent(depth) + prefix + "try {"];
        for (l in blockLines(statementsOf(body), depth + 1)) {
            out.push(l);
        }
        out.push(indent(depth) + "} catch (" + varName + ": " + varType + ") {");
        // The catch arm runs only when the body threw: render it in its
        // own dominance scope. (ExtractionSuppressesRepeat)
        final catchExtractions = extractionSnapshot();
        catchVars.set(c.v.id, true);
        final handler = blockLines(statementsOf(c.expr), depth + 1);
        catchVars.remove(c.v.id);
        restoreExtractions(catchExtractions);
        for (l in handler) {
            out.push(l);
        }
        out.push(indent(depth) + "}");
        return out;
    }

    function tryExpression(body:TypedExpr, c:{v:TVar, expr:TypedExpr}):String {
        return tryLines(body, c, 0, "").join("\n");
    }

    /** True when the expression is an enum switch over variant indices. */
    function isVariantSwitch(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TSwitch(_, _, _): true;
            case _: false;
        };
    }

    /** Return-position variant switch: the when value returns through the function edge. */
    function whenReturnLines(sw:TypedExpr, depth:Int):Array<String> {
        final lines = switchExpression(sw).split("\n");
        final out = [indent(depth) + "return " + lines[0]];
        for (i in 1...lines.length) {
            out.push(indent(depth) + lines[i]);
        }
        return out;
    }

    function isTryRegion(e:TypedExpr):Bool {
        return PolicyQueries.isTryRegion(e);
    }

    /**
        The trailing value of a region body: an expression statement whose
        value leaves the region. Declarations, control flow, assignments,
        and blocks never carry the tail value.
    **/
    function regionTailValue(stmts:Array<TypedExpr>):Null<TypedExpr> {
        if (stmts.length == 0) {
            return null;
        }
        final last = stmts[stmts.length - 1];
        return switch (last.expr) {
            case TReturn(_) | TThrow(_) | TVar(_, _) | TIf(_, _, _) | TWhile(_, _, _) | TFor(_, _, _) | TBlock(_) | TBreak | TContinue |
                TBinop(OpAssign, _, _) | TBinop(OpAssignOp(_), _, _):
                null;
            case _:
                last;
        };
    }

    function tryRegionParts(e:TypedExpr):{body:TypedExpr, c:{v:TVar, expr:TypedExpr}} {
        return PolicyQueries.tryRegionParts(e);
    }

    /**
        On a catch variable, the payload field of the exception class (the
        enum-typed field whose enum the region catches) reads as the variable
        itself: the folded tree makes the variable the variant value
        (features/06 catch-site lowering).
    **/
    /**
        A `message` or `get_message` read on a folded exception: the sealed
        class overrides `Throwable.message` with a non-null String, so any
        read maps to the native property whether or not the value sits in a
        catch-variable position. Without this, a read outside a catch emits
        the runtime-dependent `get_message()` accessor, which kotlinc
        rejects (features/06 message lowering).
    **/
    function foldedExceptionMessage(subj:TypedExpr):Null<String> {
        switch (Context.follow(subj.t)) {
            case TInst(c, _):
                final cls = c.get();
                if (KotlinDecl.isExceptionSubclass(cls)) {
                    return expr(subj) + ".message";
                }
                // The bare haxe.Exception base maps to RuntimeException, whose
                // platform message is nullable. Haxe's message is a non-null
                // String, so a null platform message realizes as the empty
                // string (features/06 message lowering).
                if (cls.pack.join(".") == "haxe" && cls.name == "Exception") {
                    return "(" + expr(subj) + ".message ?: \"\")";
                }
                return null;
            case _:
                return null;
        }
    }

    /**
        A `previous` or `get_previous` read on a folded exception: the
        sealed class and the bare haxe.Exception base both map to a Kotlin
        Throwable, whose native chaining is the nullable `cause` property.
        Haxe's `previous` is `Null<Exception>`, so the nullable `cause`
        maps directly (features/06 previous chaining).
    **/
    function foldedExceptionPrevious(subj:TypedExpr):Null<String> {
        switch (Context.follow(subj.t)) {
            case TInst(c, _):
                final cls = c.get();
                if (KotlinDecl.isExceptionSubclass(cls)) {
                    return expr(subj) + ".cause";
                }
                if (cls.pack.join(".") == "haxe" && cls.name == "Exception") {
                    return expr(subj) + ".cause";
                }
                return null;
            case _:
                return null;
        }
    }

    function catchPayloadAccess(subj:TypedExpr, name:String):Null<String> {
        switch (stripWrap(subj).expr) {
            case TLocal(v) if (catchVars.exists(v.id)):
                switch (Context.follow(v.t)) {
                    case TInst(c, _):
                        final cls = c.get();
                        final enumModule = state.exceptionPayloads.get(cls.module);
                        if (enumModule != null) {
                            for (f in cls.fields.get()) {
                                if (f.name == name) {
                                    switch (f.type) {
                                        case TEnum(en, _):
                                            if (en.get().module == enumModule) {
                                                return localName(v);
                                            }
                                        case _:
                                    }
                                }
                            }
                        }
                    case _:
                }
            case _:
        }
        return null;
    }

    function binop(e:TypedExpr, op:Binop, l:TypedExpr, r:TypedExpr):String {
        switch (op) {
            case OpAssign:
                final map = mapAssignment(l);
                final value = assignValueText(l, r, map == null);
                // The right side reads the target's old value, so the proof
                // it may still use is retired only after it has rendered.
                // (PIT-388)
                dropProofsForWriteTarget(l);
                switch (stripWrap(l).expr) {
                    case TLocal(v) if (!isNullType(r.t) && !isNullLiteral(r)
                        || isNonNullConstructedValue(r)):
                        // Assigning a non-null value smart-casts the local for
                        // the statements that follow. (AssignedNonNullPromotion)
                        extractedLocals.set(v.id, true);
                        assignedNonNullLocals.set(v.id, true);
                    case _:
                }
                if (map == null) {
                    // A Haxe Array index write grows the array when the index
                    // reaches past the end, so it needs the growth guard.
                    // Kotlin assignments are statements, so an index write
                    // appearing in expression position wraps the guard and
                    // the assignment in a run block.
                    final growth = arrayWriteLines(l, value, 0);
                    if (growth != null)
                        return "run { " + growth.join("; ") + " }";
                    return arrayIndexAssignText(l, value);
                }
                return expr(map.receiver) + ".put(" + expr(map.key) + ", " + value + ")";
            case OpAssignOp(inner):
                switch (inner) {
                    case OpAdd | OpSub | OpMult | OpDiv | OpMod:
                        var appliedValue = expr(r);
                        if (isIntOrLongType(emittedType(r)) && isFloatType(l.t))
                            appliedValue = intToFloatText(appliedValue);
                        final rendered = assignTarget(l) + " " + symbolOf(inner) + "= " + appliedValue;
                        // `x op= v` reads x before it rebinds it. (PIT-388)
                        dropProofsForWriteTarget(l);
                        return rendered;
                    case _:
                        final rendered = assignTarget(l) + " = " + binopCore(e, inner, l, r);
                        dropProofsForWriteTarget(l);
                        return rendered;
                }
            case _:
                return binopCore(e, op, l, r);
        }
    }

    /**
        The value side of one assignment: the target's expected-type
        context, the Haxe Int-to-Float widening, and the non-null extraction
        a safe-call value needs in a non-null target
        (NonNullAssignmentExtraction). A Map index keeps its own lowering and
        takes neither of the two target adjustments.
    **/
    function assignValueText(l:TypedExpr, r:TypedExpr, arrayOrLocalTarget:Bool):String {
        final wasFunctionTypeExpected = functionTypeExpected;
        functionTypeExpected = PolicyQueries.isFunctionType(l.t);
        final lowered = lower(r);
        functionTypeExpected = wasFunctionTypeExpected;
        if (!arrayOrLocalTarget)
            return lowered.text;
        var value = lowered.text;
        // Haxe unifies Int and Float; widen Int assignment values to Float
        // when the target's type is Float.
        if (isIntOrLongType(emittedType(r)) && isFloatType(l.t))
            value = intToFloatText(value);
#if (kotlin_fold_debug || kotlin_emit_origins)
        if (!isNullType(l.t) && lowered.presence == MaybeAbsent)
            emissionTrace("ASSIGN", value, r.pos);
#end
        return KotlinCoerce.coerce(
            lowerTextPresence(value, lowered.presence, r.pos),
            assignmentDest(assignmentTargetName(l), isNullType(l.t)));
    }

    /** The target kind of an assignment, feeding the Assignment role. */
    function assignmentTargetName(l:TypedExpr):String {
        return switch (stripWrap(l).expr) {
            case TLocal(_): "local";
            case TField(_, _): "field";
            case TArray(_, _): "array";
            case _: "other";
        };
    }

    /** The plain `<target> = <value>` text of an assignment, rendered with
        the array-access context the array lowering reads. */
    function arrayIndexAssignText(l:TypedExpr, value:String):String {
        final previous = mutableArrayAccess;
        mutableArrayAccess = arrayAccessContext(l);
        final target = assignTarget(l);
        mutableArrayAccess = previous;
        return target + " = " + value;
    }

    /** True while the assigned array is a local the compiler tracks as a
        Haxe Array, the context in which a `split` result becomes a
        writable list. */
    function arrayAccessContext(l:TypedExpr):Bool {
        return switch (stripWrap(l).expr) {
            case TArray(arr, _): switch (stripWrap(arr).expr) {
                case TLocal(v): mutableArrayLocals.exists(v.id);
                case _: false;
            }
            case _: false;
        };
    }

    /**
        The parts of one Haxe Array index write, or null when the target is
        not one. Haxe `a[i] = v` grows the Array when `i` reaches past the
        end and fills every skipped slot with the element type's default
        value (Array.set), so only the Array shape needs a growth guard: a
        Map index routes through its backing map, haxe.io.Bytes writes its
        own native array, and a ReadOnlyArray exposes no setter.
    **/
    function arrayWriteTarget(l:TypedExpr):Null<{arr:TypedExpr, index:TypedExpr, element:Type}> {
        if (mapAssignment(l) != null)
            return null;
        return switch (stripWrap(l).expr) {
            case TArray(arr, index):
                switch (Context.follow(arr.t)) {
                    case TInst(c, params) if (c.get().pack.length == 0 && c.get().name == "Array" && params.length == 1):
                        // ReadOnlyArray is checked before Context.follow,
                        // which erases the abstract to Array; a nullable
                        // array renders as the nullable list type the plain
                        // assignment already unwraps, so it keeps no guard.
                        isReadOnlyArrayType(arr.t) || StringTools.endsWith(types.of(arr.t), "?") ? null : {
                            arr: arr,
                            index: index,
                            element: params[0]
                        };
                    case _: null;
                }
            case _: null;
        };
    }

    function isReadOnlyArrayType(t:Type):Bool {
        return switch (t) {
            case TAbstract(a, _): a.get().pack.join(".") == "std" && a.get().name == "ReadOnlyArray";
            case _: false;
        };
    }

    /** True when re-rendering the subject for the growth guard cannot run a
        call twice: constants, locals, field reads, and the arithmetic over
        them. Anything else binds to a local first (ArrayGrowthBindsOperands). */
    function stableGrowthOperand(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TConst(_) | TLocal(_) | TTypeExpr(_): true;
            case TField(subj, _): stableGrowthOperand(subj);
            case TUnop(_, _, inner): stableGrowthOperand(inner);
            case TArray(arr, idx): stableGrowthOperand(arr) && stableGrowthOperand(idx);
            case TBinop(op, a, b):
                switch (op) {
                    case OpAssign | OpAssignOp(_): false;
                    default: stableGrowthOperand(a) && stableGrowthOperand(b);
                }
            case _: false;
        };
    }

    /** True when the index is a local or a constant: re-rendering it runs no
        call, and it cannot read the length of the array the guard grows, so
        a[a.length] = v cannot extend the bound it is compared against. */
    function simpleGrowthIndex(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TConst(_) | TLocal(_): true;
            case _: false;
        };
    }

    /** The zero of a Kotlin value element type, as the literal that element
        type itself accepts: a Double zero does not go into a
        MutableList<Float>. The element text and the width the float literal
        carries both come from the one Float mapping, so the value below is
        the element's own zero in either precision.
        (ArrayGrowthOnIndexWrite) A reference element type has no zero and
        fills with null instead. */
    function valueElementZero(elementText:String):Null<String> {
        return switch (elementText) {
            case "Int": "0";
            case "Long": "0L";
            case "Float" | "Double": constValFloatLiteral("0");
            case "Boolean": "false";
            case _: null;
        };
    }

    /**
        Pure-Kotlin scalar to string, replacing java.lang.Character.toChars
        so the generated code carries no java.* dependency and compiles on
        every Kotlin backend. A BMP scalar keeps its single UTF-16 unit; a
        supplementary scalar encodes as its surrogate pair.
    **/
    function codePointFromText(code:String):String {
        return "run { val _c = " + code
            + "; if (_c < 0x10000) _c.toChar().toString() else { val _v = _c - 0x10000"
            + "; (0xD800 + (_v shr 10)).toChar().toString() + (0xDC00 + (_v and 0x3FF)).toChar().toString() } }";
    }

    /**
        Pure-Kotlin code point at a UTF-16 cursor, replacing
        java.lang.String.codePointAt. A cursor on a high surrogate reads the
        pair; any other unit reads itself.
    **/
    function codePointAtText(s:String, i:String):String {
        return "run { val _s = " + s + "; val _i = " + i
            + "; val _c = _s[_i].code"
            + "; if (_c >= 0xD800 && _c <= 0xDBFF && _i + 1 < _s.length) { val _n = _s[_i + 1].code"
            + "; if (_n >= 0xDC00 && _n <= 0xDFFF) 0x10000 + ((_c - 0xD800) shl 10) + (_n - 0xDC00) else _c } else _c }";
    }

    /**
        Pure-Kotlin next cursor after one code point, replacing
        java.lang.Character.charCount and String.codePointAt together.
    **/
    function codePointAdvanceText(s:String, i:String):String {
        return "run { val _s = " + s + "; val _i = " + i
            + "; val _c = _s[_i].code"
            + "; _i + (if (_c >= 0xD800 && _c <= 0xDBFF && _i + 1 < _s.length && _s[_i + 1].code >= 0xDC00 && _s[_i + 1].code <= 0xDFFF) 2 else 1) }";
    }

    /**
        The growth guard of one Array index write, as a single Kotlin
        statement; the index arrives as an operand, already parenthesized
        when it is rendered text. Haxe's Array.set grows past the end and fills the skipped
        slots with the element type's default value, the way the JVM array it
        grows stores one: a value element type fills with its zero, a
        reference element type fills with null. A non-nullable reference
        element type has no null literal of its own, and the JDK copies null
        into a list of any element type, so one erased addAll carries the
        same default.
    **/
    function arrayGrowthGuard(list:String, index:String, elementType:Type):String {
        final elementText = types.of(elementType);
        if (isNullType(elementType))
            return "while (" + list + ".size <= " + index + ") { " + list + ".add(null) }";
        final zero = valueElementZero(elementText);
        if (zero != null)
            return "while (" + list + ".size <= " + index + ") { " + list + ".add(" + zero + ") }";
        imports.requireType("runtime.ListFill", "ListFill");
        return "if (" + list + ".size <= " + index + ") { " + list + ".addAll(ListFill.nCopies<" + elementText + ">(" + index + " + 1 - "
            + list + ".size, null)) }";
    }

    /**
        The statement lines of one Haxe Array index write: the growth guard
        Haxe applies, then the assignment. The guard re-renders the array and
        the index, as the other statement lowerings of this backend do; an
        operand that carries a call binds to a local first, so it still runs
        once and keeps the Haxe order of array, index, value.
        (ArrayGrowthOnIndexWrite) Returns null when the target is not an
        Array index write, leaving every other assignment to its own
        lowering.
    **/
    function arrayWriteLines(l:TypedExpr, valueText:String, depth:Int):Null<Array<String>> {
        final target = arrayWriteTarget(l);
        if (target == null)
            return null;
        final previous = mutableArrayAccess;
        mutableArrayAccess = arrayAccessContext(l);
        final out:Array<String> = [];
        var list = expr(target.arr);
        var index = expr(target.index);
        // The guard re-renders both operands, so an operand the re-render
        // could turn into a second call binds to a local, and the index
        // binds whenever re-reading it could observe the growth itself. An
        // index that keeps its rendered text is a local or a constant, so
        // the guard reads it as an operand without parentheses.
        var indexOperand = index;
        if (!stableGrowthOperand(target.arr) || !simpleGrowthIndex(target.index)) {
            arrayGrowthCounter += 1;
            if (!stableGrowthOperand(target.arr)) {
                final listName = "_growList" + arrayGrowthCounter;
                out.push(indent(depth) + "val " + listName + " = " + list);
                list = listName;
            }
            if (!simpleGrowthIndex(target.index)) {
                final indexName = "_growIndex" + arrayGrowthCounter;
                out.push(indent(depth) + "val " + indexName + " = " + index);
                index = indexName;
                indexOperand = indexName;
            }
        }
        out.push(indent(depth) + arrayGrowthGuard(list, indexOperand, target.element));
        out.push(indent(depth) + list + "[" + index + "] = " + valueText);
        mutableArrayAccess = previous;
        return out;
    }

    // Function-scope record of subjects an assertion already extracted.
    // Kotlin's smart cast from `!!` survives every enclosing branch of the
    // generated code, so the record must outlive the branch-scoped proof
    // snapshots; only an unreassigned local smart-casts.
    // (FunctionScopeExtraction)
    final extractedLocals:Map<Int, Bool> = [];
    // The generated run blocks currently being rendered, innermost last, each
    // with the outer locals it writes. (GeneratedRunBlockCapture)
    final runBlockScopes:Array<Map<Int, Bool>> = [];
    final extractedFields:Map<String, Bool> = [];
    // Locals a straight-line assignment bound to a non-null value, for the
    // statements that follow it in the same block. Kotlin's data flow
    // smart-casts a local after such an assignment even when the body rebinds
    // it elsewhere, so a later argument or receiver read needs no second
    // extraction. Every write retires the record, and the branch, loop, lambda
    // and catch snapshots restore it, so a record never outlives the dominance
    // scope that produced it. (AssignedNonNullPromotion)
    final assignedNonNullLocals:Map<Int, Bool> = [];
    // Locals whose Kotlin declaration infers an optional type: a non-null
    // Haxe annotation wrapped around a nullable initializer still infers
    // `T?`, so nil guards on them stay live. (NullableInferredLocal)
    function addProofExpr(e:TypedExpr):Void {
        switch (stripWrap(e).expr) {
            case TLocal(v):
                if (!bodyWritesLocal(v.id))
                    extractedLocals.set(v.id, true);
            case TField(_, _):
                final key = fieldAccessKey(e);
                if (key != null) {
                    // One extraction record feeds two questions: whether a
                    // repeat assertion is suppressed (extractedFields, read
                    // back through alreadyExtracted) and whether the subject
                    // counts as proven (nonNullFields, read back through
                    // fieldProven). Kotlin never smart-casts a mutable
                    // property, so a printed `!!` on a `var` field neither
                    // proves the subject nor licenses dropping the next
                    // assertion: both records stay reserved for the
                    // smart-castable subjects nullableAccess itself accepts,
                    // so the guard and the read answer one predicate for one
                    // subject. (MutableChainProofUniqueness)
                    if (smartCastableSubject(e)) {
                        nonNullFields.set(key, true);
                        extractedFields.set(key, true);
                    }
                }
            case _:
        }
    }

    /** Dominance scope for extraction suppression: a branch arm or lambda
        body renders in its own frame, so an assertion printed inside it
        never suppresses a read in a sibling arm or after the join, where
        the assertion may not have executed. (ExtractionSuppressesRepeat) */
    function extractionSnapshot():{locals:Map<Int, Bool>, fields:Map<String, Bool>, assigned:Map<Int, Bool>} {
        final l:Map<Int, Bool> = [], f:Map<String, Bool> = [], a:Map<Int, Bool> = [];
        for (k in extractedLocals.keys())
            l.set(k, true);
        for (k in extractedFields.keys())
            f.set(k, true);
        for (k in assignedNonNullLocals.keys())
            a.set(k, true);
        return {locals: l, fields: f, assigned: a};
    }

    function restoreExtractions(s:{locals:Map<Int, Bool>, fields:Map<String, Bool>, assigned:Map<Int, Bool>}):Void {
        extractedLocals.clear();
        extractedFields.clear();
        assignedNonNullLocals.clear();
        for (k in s.locals.keys())
            extractedLocals.set(k, true);
        for (k in s.fields.keys())
            extractedFields.set(k, true);
        for (k in s.assigned.keys())
            assignedNonNullLocals.set(k, true);
    }

    /** The field guard facts one branch contributed, for its own scope. */
    function proofSnapshot():{locals:Map<Int, Bool>, fields:Map<String, Bool>} {
        final f:Map<String, Bool> = [];
        for (k in nonNullFields.keys())
            f.set(k, true);
        return {locals: [], fields: f};
    }

    function restoreProofs(s:{locals:Map<Int, Bool>, fields:Map<String, Bool>}):Void {
        nonNullFields.clear();
        for (k in s.fields.keys())
            nonNullFields.set(k, true);
    }

    /** Emission-path attribution: prints the extraction site tag and the
        rendered text with the compiler call stack, so each Kotlin warning
        instance maps to the emitting branch. (EmissionTrace) */
    public static function emissionTrace(tag:String, text:String, pos:Dynamic):Void {
        #if kotlin_fold_debug
        Sys.stderr().writeString("EMITSTACK " + tag + " [" + text + "]\n" + haxe.CallStack.toString(haxe.CallStack.callStack()) + "\n");
        #end
        #if kotlin_emit_origins
        EmitSink.record(tag, pos, text);
        #end
    }

    function addProofs(p:{locals:Array<Int>, fields:Array<String>}):Void {
        for (k in p.fields)
            nonNullFields.set(k, true);
    }
    /**
        Applies the local half of a condition proof to the extraction set,
        so a local the condition smart-casts renders bare inside the arm.
        The caller scopes it with extractionSnapshot/restoreExtractions.
        (ConditionLocalProof)
    **/
    function addLocalProofs(p:{locals:Array<Int>, fields:Array<String>}):Void {
        for (k in p.locals)
            extractedLocals.set(k, true);
    }


    function intersectProofs(base:{locals:Map<Int, Bool>, fields:Map<String, Bool>}, a:{locals:Map<Int, Bool>, fields:Map<String, Bool>},
            b:{locals:Map<Int, Bool>, fields:Map<String, Bool>}):{locals:Map<Int, Bool>, fields:Map<String, Bool>} {
        final result = proofSnapshot();
        result.locals.clear();
        result.fields.clear();
        for (k in a.locals.keys())
            if (b.locals.exists(k))
                result.locals.set(k, true);
        for (k in a.fields.keys())
            if (b.fields.exists(k))
                result.fields.set(k, true);
        return result;
    }

    function conditionChecksNotNull(c:TypedExpr, targetText:String):Bool {
        return switch (stripWrap(c).expr) {
            case TBinop(OpBoolAnd, l, r):
                conditionChecksNotNull(l, targetText) || conditionChecksNotNull(r, targetText);
            case TBinop(OpNotEq, a, b) if (isNullLiteral(b)):
                expr(a) == targetText;
            case TBinop(OpNotEq, a, b) if (isNullLiteral(a)):
                expr(b) == targetText;
            case _: false;
        };
    }

    function conditionProofs(e:Null<TypedExpr>):{thenPath:{locals:Array<Int>, fields:Array<String>}, elsePath:{locals:Array<Int>, fields:Array<String>}} {
        final empty = function() return {locals: [], fields: []};
        if (e == null)
            return {thenPath: empty(), elsePath: empty()};
        switch (stripWrap(e).expr) {
            case TBinop(OpBoolAnd, l, r):
                final lp = conditionProofs(l), rp = conditionProofs(r);
                return {
                    thenPath: {locals: lp.thenPath.locals.concat(rp.thenPath.locals), fields: lp.thenPath.fields.concat(rp.thenPath.fields)},
                    elsePath: empty()
                };
            case TBinop(OpBoolOr, l, r):
                final lp = conditionProofs(l), rp = conditionProofs(r);
                return {
                    thenPath: intersectProofArrays(lp.thenPath, rp.thenPath),
                    elsePath: {locals: lp.elsePath.locals.concat(rp.elsePath.locals), fields: lp.elsePath.fields.concat(rp.elsePath.fields)}
                };
            case TBinop(OpEq, l, r) | TBinop(OpNotEq, l, r):
                final leftNull = isNullExpr(l), rightNull = isNullExpr(r);
                final subject = leftNull ? r : (rightNull ? l : null);
                if (subject != null) {
                    final p = proofFor(subject);
                    return switch (stripWrap(e).expr) {
                        case TBinop(OpNotEq, _, _): {thenPath: p, elsePath: empty()};
                        case _: {thenPath: empty(), elsePath: p};
                    };
                }
                final literalSubject = switch (stripWrap(l).expr) {
                    case TLocal(_) | TField(_, _): switch (stripWrap(r).expr) {
                            case TConst(_): l;
                            default: null;
                        };
                    case _: switch (stripWrap(r).expr) {
                            case TLocal(_) | TField(_, _): switch (stripWrap(l).expr) {
                                    case TConst(_): r;
                                    default: null;
                                };
                            case _: null;
                        }
                };
                return literalSubject == null ? {thenPath: empty(), elsePath: empty()} : {thenPath: proofFor(literalSubject), elsePath: empty()};
            case TBinop(op, cl, cr) if (op == OpGt || op == OpGte || op == OpLt || op == OpLte):
                // A comparison renders its nullable operand behind an
                // extraction, so Kotlin's flow proves the operand present
                // for everything after the comparison.
                // (ComparisonOperandProof)
                final lp = proofFor(cl);
                final rp = proofFor(cr);
#if kotlin_fold_debug
                Sys.stderr().writeString("CONDPROOF-CMP locals=" + lp.locals.concat(rp.locals).join(",") + "\n");
#end
                return {thenPath: {locals: lp.locals.concat(rp.locals), fields: lp.fields.concat(rp.fields)}, elsePath: empty()};
            case _:
                return {thenPath: empty(), elsePath: empty()};
        }
    }

    function intersectProofArrays(a:{locals:Array<Int>, fields:Array<String>},
            b:{locals:Array<Int>, fields:Array<String>}):{locals:Array<Int>, fields:Array<String>} {
        return {locals: [for (x in a.locals) if (b.locals.indexOf(x) >= 0) x], fields: [for (x in a.fields) if (b.fields.indexOf(x) >= 0) x]};
    }

    function proofFor(e:TypedExpr):{locals:Array<Int>, fields:Array<String>} {
        return switch (stripWrap(e).expr) {
            case TLocal(v): {locals: [v.id], fields: []};
            case TField(_, _):
                final key = fieldAccessKey(e);
                key == null ? {locals: [], fields: []} : {locals: [], fields: [key]};
            case _: {locals: [], fields: []};
        };
    }

    function isNullInitialized(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): declarationRendersNullable(v);
            case TField(_, FStatic(c, cf)): nullInitializedFields.exists(c.get().module + ":" + cf.get().name);
            case _: false;
        };
    }

    /**
        Whether one instance field read yields a non-null Kotlin value even
        though the Haxe field type is Null<T>: the primary constructor
        parameter of the same name carries a registered default that lifts the
        property to a non-null type, so the declaration prints
        "val field: T = <default>" and every read is that non-null value.
        `parameterText` and `buildPrimaryConstructor` make the same decision
        for the declaration. (DeclaredNonNullPropertyRead)
    **/
    function declaredNonNullPropertyRead(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TField(_, FInstance(c, _, cf)): declaredNonNullProperty(c.get(), cf.get());
            case _: false;
        }
    }

    function declaredNonNullProperty(cls:ClassType, field:ClassField):Bool {
        if (!field.kind.match(FVar(_, _)) || !isNullType(field.type))
            return false;
        final ctor = cls.constructor;
        if (ctor == null)
            return false;
        final ctorField = ctor.get();
        final args = switch (ctorField.type) {
            case TFun(args, _): args;
            case _: return false;
        };
        for (i in 0...args.length) {
            final a = args[i];
            if (a.name != field.name)
                continue;
            final registered = DefaultArgExpander.defaultAt(cls, ctorField.name, i);
            if (registered == null)
                return false;
            final parameterType = DefaultArgExpander.defaultParameterType(registered, a.t);
            if (isNullType(parameterType))
                return false;
            return switch (registered) {
                case VNull: false;
                case VCoalescing(value): !DefaultArgExpander.coalescingCanBeNull(value);
                case _: true;
            };
        }
        return false;
    }

    /**
        True when an instance field is emitted as a nullable Kotlin property
        while its Haxe type is non-null. The primary constructor decides the
        property type the same way `parameterText` does: a `Null<T>` argument
        becomes nullable unless a registered default keeps the property plain,
        and a required `Null<T>` argument keeps the field as a separate
        non-null declaration. Member access on the nullable property needs the
        safe call even though the Haxe field type is plain.
    **/
    function nullableRenderedField(cls:ClassType, field:ClassField):Bool {
        if (isNullType(field.type))
            return false;
        final ctor = cls.constructor;
        if (ctor == null)
            return false;
        final ctorField = ctor.get();
        final args = switch (ctorField.type) {
            case TFun(args, _): args;
            case _: return false;
        };
        for (i in 0...args.length) {
            final a = args[i];
            if (a.name != field.name)
                continue;
            final registered = DefaultArgExpander.defaultAt(cls, ctorField.name, i);
            // A required Null<T> argument keeps the field separate and plain.
            if (isNullType(a.t) && registered == null)
                return false;
            final typeOverride = isNullType(a.t) ? field.type : null;
            var parameterType = typeOverride != null ? typeOverride : (registered != null ? DefaultArgExpander.defaultParameterType(registered, a.t) : a.t);
            if (registered != null && !isNullType(parameterType)) {
                switch (registered) {
                    case VNull: return true;
                    case VCoalescing(value): return DefaultArgExpander.coalescingCanBeNull(value);
                    case _:
                }
            }
            return isNullType(parameterType);
        }
        return false;
    }

    function isNullableRenderedField(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TField(_, FInstance(c, _, cf)): nullableRenderedField(c.get(), cf.get());
            case _: false;
        };
    }

    /**
        The member-access separator rendered after a subject. A subject
        whose Haxe type is nullable takes `?.` until a dominating proof
        narrows it. A null-initialized subject declares a non-null Haxe
        type, so the program keeps the value present at every use and the
        extraction uses `!!`; its result stays non-null for the enclosing
        expression, which `?.` would widen into a type error inside
        arithmetic and assignment contexts. A proven subject takes `.`.
    **/
    function nullableAccess(subj:TypedExpr):String {
        final renderedNullableLocal = switch (stripWrap(subj).expr) {
            case TLocal(v): declarationRendersNullable(v);
            case _: false;
        };
        if (renderedNullableLocal && !valueProven(subj))
            return "?.";
        // The flow proof wins over the storage shape: a subject the
        // guards already proved present reads through a plain dot even
        // when its declaration is null-initialized.
        // (NullInitRespectsProof)
        // A local a capturing closure writes never smart-casts: its
        // extraction stays even when the guards prove it present. A local the
        // body itself rebinds is smart-castable once the flow analysis proves
        // the value present at this read, so only a captured write keeps the
        // extraction. (NullInitRespectsProof)
        final stableSubject = switch (stripWrap(subj).expr) {
            case TLocal(v): !closureWritesLocal(v.id) && !runBlockCaptured(v.id);
            case _: false;
        };
        if (isNullInitialized(subj) && !(stableSubject && (receiverProven(subj)))) {
            // A condition proof (a null guard in the same expression) smart
            // casts even a mutated local within the expression's scope, so
            // the extraction is redundant there. (ConditionProofSmartCast)
            final conditionProven = switch (stripWrap(subj).expr) {
                case TLocal(v): extractedLocals.exists(v.id) && !closureWritesLocal(v.id) && !runBlockCaptured(v.id);
                case _: false;
            };
            if (!conditionProven) {
#if (kotlin_fold_debug || kotlin_emit_origins)
                emissionTrace("ACCESS_NULLINIT", expr(subj), subj.pos);
#end
                // Decision only: no registration here. nullableAccess is also
                // consulted as a pure query (presenceOf, nullableChainHop),
                // and a write on that path would let a probe render register a
                // proof before the real emission decides. The emission sites
                // that actually print "!!." register instead. (PureAccessDecision)
                return "!!.";
            }
        }
        // The typer wraps an implicit Null<T> unwrap in TCast; the cast's
        // own type is the non-null target, so look through it before
        // deciding.
        switch (subj.expr) {
            case TCast(inner, _) if (isNullType(inner.t) && !valueProven(inner)):
                return "?.";
            case _:
        }
        if (!receiverProven(subj) && !guardedNonNullTernary(subj)
            && (isNullType(subj.t) || isNullableRenderedField(subj))
            && !extractedNonNullFieldRead(subj))
            return "?.";
        // A field read whose Haxe type the typer widened to Null<T> only
        // because the receiver is nullable yields the declared non-null
        // property value once the receiver renders through an extraction:
        // the extraction or plain-dot receiver already renders non-null, so
        // the read needs neither a safe call nor an extraction of its own.
        // (DeclaredFieldNonNull)
        if (isNullType(subj.t) && !valueProven(subj)
            && extractedNonNullFieldRead(subj))
            return ".";
        // A safe-navigation hop widens the value produced by the whole
        // receiver chain.  The typed AST records that widened intermediate
        // field as non-null, so inspect the chain root as well; otherwise a
        // later hop would incorrectly use a plain dot.
        if (nullableChainHop(subj) && !receiverProven(subj))
            return "?.";
        // A preceding safe-call can make a call result nullable even though
        // the typed receiver is recorded as a non-null String (for example
        // `value?.toString()?.plus(...)`). Preserve that nullability for the
        // next hop while retaining the intermediate nullable result.
        final safeCallResult = switch (stripWrap(subj).expr) {
            case TCall(_, _): presenceOf(subj) == MaybeAbsent;
            // An array index renders like a call result: presenceOf(TArray) recurses to its receiver.
            case TArray(_, _): presenceOf(subj) == MaybeAbsent;
            case _: false;
        };
        if (safeCallResult)
            return "?.";
        // The nullable-type fallback extracts only when no dominating value
        // proof holds: a proven subject reads through a plain dot, and a
        // needless assertion warns as redundant. (NullableAccessProof)
        // The question here is about the subject's *value*:
        // for a field read the receiver question also answers
        // yes when the chain's root local is present (`rootPresent`),
        // which says nothing about the field's own value and would leave a
        // bare dot exactly where Kotlin refuses the smart cast. (PIT-388)
        if (isNullType(subj.t) && !valueProven(subj)) {
#if (kotlin_fold_debug || kotlin_emit_origins)
            emissionTrace("ACCESS_FALLBACK", expr(subj), subj.pos);
#end
            return "!!.";
        }
        return ".";
    }

    /**
        True when a ternary renders non-null because both arms render non-null
        under the arm's own condition proof. Haxe joins a guarded nullable read
        into a nullable type, while Kotlin's `if` expression smart-casts the
        read and keeps the whole arm non-null. A method-call read is not a
        stable value, so the arm stays nullable and this returns false.
    **/
    function guardedNonNullTernary(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TIf(c, t, f) if (f != null):
                final base = proofSnapshot();
                addProofs(conditionProofs(c).thenPath);
                final thenNullable = presenceOf(t) == MaybeAbsent
                    || (isNullType(t.t) && switch (stripWrap(t).expr) { case TArray(_, _): true; case _: false; });
                restoreProofs(base);
                addProofs(conditionProofs(c).elsePath);
                final elseNullable = presenceOf(f) == MaybeAbsent
                    || (isNullType(f.t) && switch (stripWrap(f).expr) { case TArray(_, _): true; case _: false; });
                restoreProofs(base);
                !thenNullable && !elseNullable;
            case _: false;
        };
    }

    /** The subject of one null comparison, or null when the condition is not a null comparison. (IfExpressionCoversNull) **/
    function nullComparisonSubject(c:TypedExpr):Null<TypedExpr> {
        return switch (stripWrap(c).expr) {
            case TBinop(OpEq, a, b) if (isNullLiteral(b)): a;
            case TBinop(OpEq, a, b) if (isNullLiteral(a)): b;
            case TBinop(OpNotEq, a, b) if (isNullLiteral(b)): a;
            case TBinop(OpNotEq, a, b) if (isNullLiteral(a)): b;
            case _: null;
        };
    }

    /**
        Whether a rendered if-expression already covers the null case of the
        value it yields, so the wrapping elvis would always read the left side:
        the condition compares one local against null, one arm reads that
        local on the non-null path (where Kotlin smart-casts it), and the other
        arm renders a non-null value on its own. Any other ternary keeps its
        nullable Kotlin type even when the presence model reads every arm as
        present, as a has/get pair does, so it still needs the elvis.
        (IfExpressionCoversNull)
    **/
    function nullCoveringTernary(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TIf(c, t, f) if (f != null):
                final subject = nullComparisonSubject(c);
                if (subject == null)
                    return false;
                final binding = switch (stripWrap(subject).expr) {
                    case TLocal(v): v;
                    case _: null;
                };
                if (binding == null || closureWritesLocal(binding.id))
                    return false;
                final thenMentions = mentionsLocal(t, binding);
                final elseMentions = mentionsLocal(f, binding);
                if (thenMentions == elseMentions)
                    return false;
                final readingArm = thenMentions ? t : f;
                final otherArm = thenMentions ? f : t;
                final base = proofSnapshot();
                addProofs(thenMentions ? conditionProofs(c).thenPath : conditionProofs(c).elsePath);
                final readingNonNull = rendersNonNullValue(readingArm);
                restoreProofs(base);
                final otherBase = proofSnapshot();
                addProofs(thenMentions ? conditionProofs(c).elsePath : conditionProofs(c).thenPath);
                final otherNonNull = rendersNonNullValue(otherArm);
                restoreProofs(otherBase);
                readingNonNull && otherNonNull;
            case _: false;
        };
    }

    /**
        Whether one expression's rendered Kotlin value is non-null: its Haxe
        type is non-null, or it is a read Kotlin smart-casts under the proofs
        in scope. A call result keeps its nullable Kotlin type however present
        the presence model reads it, so it is not covered.
        (IfExpressionCoversNull)
    **/
    function rendersNonNullValue(e:TypedExpr):Bool {
        // A ternary's Kotlin type is the join of its arms, and Haxe's
        // unification can drop the Null wrapper from the whole expression, so
        // the arms decide it. (IfExpressionCoversNull)
        return switch (stripWrap(e).expr) {
            case TIf(c, t, f) if (f != null):
                final base = proofSnapshot();
                addProofs(conditionProofs(c).thenPath);
                final thenNonNull = rendersNonNullValue(t);
                restoreProofs(base);
                addProofs(conditionProofs(c).elsePath);
                final elseNonNull = rendersNonNullValue(f);
                restoreProofs(base);
                thenNonNull && elseNonNull;
            case _:
                if (!isNullType(e.t))
                    true;
                else switch (stripWrap(e).expr) {
                    case TLocal(v): !closureWritesLocal(v.id) && presenceOf(e) != MaybeAbsent;
                    case TField(_, _): fieldProven(e);
                    case _: false;
                }
        };
    }

    function nullableChainHop(e:TypedExpr):Bool {
        var current = stripWrap(e);
        while (true) {
            switch (current.expr) {
                case TField(subject, fa):
                    // A hop whose own rendering extracts the subject
                    // yields a non-null value, so the safe call must not
                    // propagate past it. `instanceField` extracts with
                    // `!!.` when a non-null declared property is read on
                    // an unproven nullable subject, and the
                    // (SafeCallHopHardening) rule hardens the same way
                    // after an earlier safe-call hop. A record field
                    // (a typedef anonymous structure) arrives as an FAnon
                    // access, and instanceField extracts it the same way,
                    // so the hop is exempt for both access kinds.
                    // (DeclaredFieldNonNull)
                    final hopExtracted = switch (fa) {
                        case FInstance(_, _, cf) | FAnon(cf):
                            final hopField = cf.get();
                            fieldName(fa) != "length"
                                && hopField.kind.match(FVar(_, _)) && !isNullType(hopField.type)
                                && ((isNullType(subject.t) && !receiverProven(subject))
                                    || (nullableChainHop(subject) && !receiverProven(subject)));
                        case _:
                            false;
                    };
                    if (hopExtracted)
                        return false;
                    final renderedNullableLocal = switch (stripWrap(subject).expr) {
                        case TLocal(v): declarationRendersNullable(v);
                        case _: false;
                    };
                    if ((isNullType(subject.t) || isNullableRenderedField(subject) || renderedNullableLocal) && nullableAccess(subject) == "?.") {
                        // A dominating condition can prove the chain root even
                        // when the intermediate field remains nullable in the
                        // typed AST.  Do not replace that proof with ?. on a
                        // later hop.
                        return !receiverProven(subject);
                    }
                    current = stripWrap(subject);
                case _:
                    return false;
            }
        }
    }

    /**
        True for a field read whose Haxe type the typer widened to Null<T>
        only because the receiver is nullable, while the field itself
        declares a non-null Kotlin property and the receiver renders through
        an extraction. The extraction already rejects a null receiver, so
        the read yields the declared non-null value: the widened Haxe type
        must not force a safe call or a second extraction.
        (DeclaredFieldNonNull)
    **/
    function extractedNonNullFieldRead(e:TypedExpr):Bool {
        final inner = stripWrap(e);
        return switch (inner.expr) {
            case TField(recv, FInstance(c, _, cf)):
                memberReadNonNull(c, cf, recv);
            // A getter-property read the typer lowers to a nullary call:
            // the call's field is the accessor member, and the Kotlin
            // side renders it as the declared property.
            // (DeclaredFieldNonNull)
            case TCall(fn, args) if (args.length == 0):
                switch (stripWrap(fn).expr) {
                    case TField(recv, FInstance(c, _, cf)):
                        memberReadNonNull(c, cf, recv);
                    case _:
                        false;
                }
            case _:
                false;
        };
    }

    /**
        The shared test of (DeclaredFieldNonNull) for one member read: the
        member declares a non-null Kotlin property (a regular val field or
        a non-Null getter property, never the length/size lowering), the
        receiver is a nullable-typed local the renderer extracts, and no
        dominating proof already narrowed it.
    **/
    function memberReadNonNull(c:Ref<ClassType>, cf:Ref<ClassField>, recv:TypedExpr):Bool {
        final field = cf.get();
        if (isNullType(field.type))
            return false;
        var propertyName = field.name;
        if (!field.kind.match(FVar(_, _))) {
            if (StringTools.startsWith(propertyName, "get_")) {
                propertyName = propertyName.substr(4);
            } else {
                return false;
            }
        }
        if (propertyName == "length")
            return false;
        for (prop in c.get().fields.get()) {
            final pf = prop;
            if (pf.name == propertyName)
                return !isNullType(pf.type) && !nullableRenderedField(c.get(), pf)
                    && isNullType(recv.t) && !receiverProven(recv);
        }
        return !isNullType(field.type) && !nullableRenderedField(c.get(), field)
            && isNullType(recv.t) && !receiverProven(recv);
    }

    function isNullableReferenceType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(_, _): true;
            case TAbstract(a, _) if (a.get().name != "Null" && a.get().name != "Int" && a.get().name != "Float" && a.get().name != "Bool"): true;
            case _: false;
        };
    }

    /**
        Bottom-up presence: each rendering branch writes its own presence from
        the access form it chose (TField/TCall read nullableAccess, TArray
        passes the receiver through, TParenthesis/TCast pass the inner through)
        and a TIf folds its two arms' presence inside each arm's own condition
        proof window, the same window the text renderer opens. (PresenceBottomUp)
    **/
    function presenceOf(e:TypedExpr):Presence {
        // Type.enumConstructor's QName marker renders "?.name" for a nullable
        // argument (enumQuery hardcodes the separator from its own decision),
        // so presence tracks the same AST predicates, with rendered text
        // kept out of the decision. QCollection always renders present; QLookup
        // lowers to entries.firstOrNull { ... }, which is nullable.
        // (EnumQueryNullableName)
        switch (EnumQueryExpander.markerKind(e)) {
            case QName:
                final qargs = EnumQueryExpander.callArgs(e);
                if (qargs.length > 0) {
                    final arg = qargs[0];
                    if (presenceOf(arg) == MaybeAbsent
                        || (isNullType(arg.t) && !receiverProven(arg))
                        || (nullableChainHop(arg) && !receiverProven(arg)))
                        return MaybeAbsent;
                }
                return Present;
            case QCollection:
                return Present;
            case QLookup:
            // Type.createEnum lowers to entries.firstOrNull { ... }, which is
            // nullable in Kotlin even though Haxe's createEnum never returns null.
            // Track the rendered nullability so QName (Type.enumConstructor) and
            // call arguments harden the value. (EnumQueryLookupNullable)
                return MaybeAbsent;
            case null:
        }
        // A local a straight-line assignment bound to a non-null value is
        // smart-cast by Kotlin for the statements that follow, so the value it
        // produces is present even though its declaration is null-initialized.
        // A local a capturing closure can write keeps its extraction: Kotlin
        // refuses that smart cast. (AssignedNonNullPresence)
        switch (stripWrap(e).expr) {
            case TLocal(v) if (assignedNonNullLocals.exists(v.id) && !closureWritesLocal(v.id)):
                return Present;
            case _:
        }
        if (isNullType(e.t) && !valueProven(e)) {
            if (extractedNonNullFieldRead(e))
                return Present;
            // A property whose declaration type is non-null carries a
            // non-null value whatever the Haxe field type says.
            // (DeclaredNonNullPropertyRead)
            if (declaredNonNullPropertyRead(e))
                return Present;
            return MaybeAbsent;
        }
        if (isNullInitialized(e) && !valueProven(e))
            return MaybeAbsent;
        if (isNullableRenderedField(e) && !valueProven(e))
            return MaybeAbsent;
        if (nullableChainHop(e) && !receiverProven(e))
            return MaybeAbsent;
        final inner = stripWrap(e);
        if (inner != e && isNullType(inner.t) && !valueProven(inner))
            return MaybeAbsent;
        switch (inner.expr) {
            case TIf(c, t, f) if (f != null):
                final base = proofSnapshot();
                addProofs(conditionProofs(c).thenPath);
                final thenPresence = presenceOf(t);
                restoreProofs(base);
                addProofs(conditionProofs(c).elsePath);
                final elsePresence = presenceOf(f);
                restoreProofs(base);
                return (thenPresence == MaybeAbsent || elsePresence == MaybeAbsent) ? MaybeAbsent : Present;
            case TIf(_, t, _):
                return presenceOf(t);
            case TField(subj, _):
                if (extractedNonNullFieldRead(e))
                    return Present;
                return nullableAccess(subj) == "?." ? MaybeAbsent : Present;
            case TArray(receiver, _):
                return presenceOf(receiver);
            case TCall(fn, args):
                return callPresence(fn, args);
            case TParenthesis(pinner) | TCast(pinner, _):
                return presenceOf(pinner);
            case _:
                return Present;
        }
    }

    /**
        Call result presence: a call is nullable when its receiver is read
        through a safe call (the receiver's own presence plus the ?. access
        form), or when the callee itself is nullable. StringTools startsWith /
        endsWith lower from static Haxe helpers to receiver calls, so their
        first argument is the receiver. (CallPresenceBottomUp)
    **/
    function callPresence(fn:TypedExpr, args:Array<TypedExpr>):Presence {
        return switch (stripWrap(fn).expr) {
            case TField(_, FInstance(c, _, cf))
                if (c.get().name == "Array" && (cf.get().name == "splice" || cf.get().name == "insert")):
                // Both lowerings read the receiver through a run block's own
                // local before they touch it, and neither has a safe-call
                // form: a null receiver throws exactly where the Haxe member
                // call would, so the result is never null whatever the
                // receiver's presence. (SpliceReceiverDereference)
                Present;
            case TField(receiver, FInstance(_, _, _)) | TField(receiver, FAnon(_)):
                (presenceOf(receiver) == MaybeAbsent && nullableAccess(receiver) == "?.") ? MaybeAbsent : Present;
            case TField(_, FStatic(cls, field))
                if (cls.get().pack.length == 0 && cls.get().name == "StringTools"
                    && (field.get().name == "startsWith" || field.get().name == "endsWith") && args.length > 0):
                presenceOf(args[0]);
            case _:
                presenceOf(fn);
        };
    }

    /** True when any return statement calls a method on an unproven nullable
        receiver, whose kotlin rendering is the safe-call form and therefore
        produces a nullable value. */
    function receiverBase(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TField(subj, _) | TCall(subj, _): receiverBase(subj);
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): receiverBase(inner);
            case _: e;
        };
    }

    function isNullType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (t) {
            case TAbstract(a, _): a.get().name == "Null";
            case TLazy(f): isNullType(f());
            case _: false;
        };
    }

    /**
        Parameters whose Kotlin signature renders a non-null type while the
        Haxe type is nullable (a registered default argument lifts the
        `x == null ? D : x` pattern into `x: T = D`) are never null at body
        start, so they join the proof set before the body renders.
    **/
    function registerNonNullDefaultParams(cls:ClassType, f:ClassFuncData, artifact:KotlinPreparedFunction):Void {
        for (a in f.args) {
            final registered = DefaultArgExpander.defaultAt(cls, f.field.name, a.index);
            if (registered == null || !isNullType(a.type) || isNullType(DefaultArgExpander.defaultParameterType(registered, a.type)))
                continue;
            if (a.tvar != null)
                artifact.targetEntryNonNull.set(a.tvar.id, true);
        }
    }

    // ------------------------------------------------------------------
    // Source fact queries
    // ------------------------------------------------------------------

    /**
        Whether one use carries a promotable local presence proof. Every source
        distinction is kept: the subject must be a local read, the analysis must
        have transferred it, and the presence must be `Present`, so `Absent`,
        `Unknown`, an unreachable path, and an unavailable query each stay
        distinct and none of them proves presence.
    **/
    function localPresent(e:TypedExpr):Bool {
        if (prepared == null)
            return false;
        final result = prepared.localPresent(e);
        final tracePath = Context.definedValue("kotlin-local-presence-trace");
        if (tracePath != null) {
            switch (ExpressionPredicates.stripWrap(e).expr) {
                case TLocal(v):
                    final facts = prepared.localRead(e);
                    final occurrence = facts.occurrence == null ? "none" : Std.string(facts.occurrence.id);
                    final presence = switch (facts.presence) {
                        case Present(_): "Present";
                        case Absent(_): "Absent";
                        case Unknown: "Unknown";
                    };
                    final line = currentField + "\t" + Std.string(prepared.context) + "\t" + v.name + "\t"
                        + Std.string(facts.availability) + "\t" + presence + "\t" + occurrence + "\t" + result + "\n";
                    final output = sys.io.File.append(tracePath, false);
                    output.writeString(line);
                    output.close();
                case _:
            }
        }
        return result;
    }

    /**
        Whether this binding's Kotlin storage makes a read legal on its own: a
        parameter whose signature lifted a `Null<T>` default to non-null is
        never null at body start, whatever the source says.
    **/
    function targetEntryLegal(e:TypedExpr):Bool {
        if (prepared == null)
            return false;
        return switch (ExpressionPredicates.stripWrap(e).expr) {
            case TLocal(v):
                final legal = prepared.targetEntryNonNull.exists(v.id);
                final tracePath = Context.definedValue("kotlin-local-presence-trace");
                if (tracePath != null) {
                    final output = sys.io.File.append(tracePath, false);
                    output.writeString(currentField + "\tTargetEntry\t" + v.name + "\t" + legal + "\n");
                    output.close();
                }
                legal;
            case _: false;
        }
    }

    /**
        Whether the root binding of one access chain carries a local presence
        proof. A field read asks this question about its receiver, never about
        its own value.
    **/
    function rootPresent(e:TypedExpr):Bool {
        if (prepared == null)
            return false;
        final root = subjectRootLocalNode(e);
        return root != null && localPresent(root);
    }

    /** The root local node of one access chain, or null. */
    function subjectRootLocalNode(e:TypedExpr):Null<TypedExpr> {
        var root = ExpressionPredicates.stripWrap(e);
        while (true) {
            switch (root.expr) {
                case TLocal(_): return root;
                case TField(subject, _): root = ExpressionPredicates.stripWrap(subject);
                case _: return null;
            }
        }
        return null;
    }

    /**
        The local half of the receiver question one member access asks. A
        `TLocal` receiver answers from its own fact; a projection answers from
        the root binding it reads through; any other form states no local fact
        and the target storage decides.
    **/
    function receiverPresent(e:TypedExpr):Bool {
        return switch (ExpressionPredicates.stripWrap(e).expr) {
            case TLocal(_): localPresent(e);
            case TField(_, _): rootPresent(e);
            case _: false;
        }
    }

    /**
        The flow half of one field read's proof: a dominating guard (or an
        emission that printed the assertion) recorded the property as present.
        This is the *value* fact on its own, with Kotlin's smart-cast rule not
        yet applied; `fieldProven` is the composite the read path may act on.
        (PIT-388)
    **/
    function fieldGuarded(e:TypedExpr):Bool {
        final key = fieldAccessKey(e);
        return key != null && nonNullFields.exists(key);
    }

    /**
        Whether the field policy states a proof *Kotlin will act on* for one
        field read: the guard's flow fact together with the one smart-cast
        predicate. A dominating guard proves the property is present, but
        Kotlin only turns that proof into a smart cast when
        `smartCastableSubject` holds, so the flow proof alone is not the
        predicate. (PIT-388)
    **/
    function fieldProven(e:TypedExpr):Bool {
        return fieldGuarded(e) && smartCastableSubject(e);
    }

    /**
        Whether the root local of one access chain is a Kotlin-stable value:
        not rebound by the body (`rebind`, non-prepared `mutated`) and not
        written by a capturing closure (`closurewrite`, prepared
        `closureWrites`). A root that is not a local at all (`this`, a call
        result, a literal) states no local instability here and is left to the
        access form: the key that reaches this predicate is already a
        `TLocal`/`this` receiver. `drop=rebind` / `drop=closurewrite` drop the
        matching half (GP-ABLATE).
    **/
    function receiverRootStable(e:TypedExpr):Bool {
        final root = subjectRootLocal(e);
        if (root == null)
            return true;
        if (prepared == null)
            return dropped("rebind") || !mutated.exists(root.id);
        return dropped("closurewrite") || !prepared.closureWrites.exists(root.id);
    }

    /**
        Retires the field proofs one write can invalidate, at the emission
        that prints the write. Rebinding the root local changes every
        `root.field` projection, so all of that local's keys go; assigning the
        field itself changes that one key. A write that happens *before* a
        guard removes nothing and does not stop the guard's own proof from
        taking effect, which is what keeps a plain dot on the shapes
        Kotlin's data flow still proves, with no redundant `!!`.
        (PIT-388)
    **/
    function dropProofsForWriteTarget(target:TypedExpr):Void {
        switch (stripWrap(target).expr) {
            case TLocal(v):
                // Any write retires the pending assignment proof, whatever the
                // written value turns out to be: the record means "the last
                // statement that touched this local bound a non-null value".
                // (AssignedNonNullPromotion)
                assignedNonNullLocals.remove(v.id);
                if (dropped("rebind"))
                    return;
                final prefix = "field:" + v.id + ".";
                for (key in nonNullFields.keys())
                    if (StringTools.startsWith(key, prefix))
                        nonNullFields.remove(key);
            case TField(_, _):
                final key = fieldAccessKey(target);
                if (key != null)
                    nonNullFields.remove(key);
            case _:
        }
    }

    /**
        THE smart-cast predicate: whether Kotlin turns a proof about this
        subject into a smart cast, i.e. whether the subject may render through
        a bare dot. One judgement, one source (Requirement 6): the guard side
        (`addProofExpr`, deciding whether a printed `!!` may register the field
        key) and the read path (`fieldProven`) both call this function, so the
        two can no longer answer the same question differently. Same family as
        PIT-388 / PIT-416 / TCN-162.

        Kotlin smart-casts a property only when every clause below holds, and
        each clause names one fixture. GP-ABLATE: `-D
        kotlin_smartcast_drop=<clause>` drops that one clause, so its fixture
        smart-casts anyway and kotlinc reports the error the clause prevents.
        Two clauses (`open`, `getter`) have no reachable negative shape, so
        dropping them is a no-op (see the table).

        | clause         | judgement                                  | fixture -> kotlinc error |
        | -------------- | ------------------------------------------ | ------------------------ |
        | `val`          | immutable property (`FVar` + `isFinal`)    | `var` field -> "mutable property" |
        | `getter`       | no custom getter (`!isGetterOnlyProperty`) | none (vacuous: `var X(get, never)` is `isFinal=false` so `val` rejects it first, and `final X(get, never)` is a Haxe syntax error) |
        | `open`         | not `open` (structurally always true)      | none (vacuous; `drop=open` no-op) |
        | `sameunit`     | declaring class and use site in one compilation unit | cross-unit `val` read |
        | `closurewrite` | root local not written by a capturing closure | closure rebinds root -> "capturing closure" |
        | `rebind`       | root local not rebound in the body         | root rebound between guard/use |

        The local half is the same question for a plain binding: only a
        binding the body leaves alone smart-casts. (VarFieldSmartCast)
    **/
    function smartCastableSubject(e:TypedExpr):Bool {
        return switch (ExpressionPredicates.stripWrap(e).expr) {
            case TLocal(v): dropped("rebind") || !bodyWritesLocal(v.id);
            case TField(receiver, FInstance(c, _, cf)) | TField(receiver, FStatic(c, cf)): {
                final cls = currentClass;
                final useSiteModule = cls == null ? Context.getLocalModule() : (cls : ClassType).module;
                fieldPropertyStable(cf.get()) && receiverRootStable(e)
                    && nullableAccess(receiver) != "?."
                    && (dropped("sameunit")
                        // Kotlin's restriction is about the COMPILATION the
                        // declaring class and the use site are compiled into,
                        // and the Haxe module each was written in is not what
                        // decides it: the generated tree
                        // compiles main and tests as two separate kotlinc
                        // invocations, and a public-API val read across that
                        // boundary is not smart-castable. Comparing Haxe
                        // module names was a proxy that also hardened
                        // same-compilation reads written in another Haxe
                        // module. (PIT-389 / PIT-388)
                        || CompilationUnits.sameUnit(c.get().module, useSiteModule));
            }
            case TField(receiver, FAnon(cf)):
                fieldPropertyStable(cf.get()) && receiverRootStable(e)
                    && nullableAccess(receiver) != "?.";
            case _: false;
        };
    }

    /**
        The property-shape clauses (`val`, no custom getter, non-`open`) on one
        field. `drop=val` admits a mutable property. `getter` is unreachable:
        a getter-only property is always `var` (`isFinal=false`, caught by the
        `val` clause first) and Haxe cannot declare a `final` field with
        accessors (`final X(get, never)` is a syntax error), so no field is both
        final and getter-only; `drop=getter` therefore changes nothing.
    **/
    function fieldPropertyStable(cf:ClassField):Bool {
        if (!cf.kind.match(FVar(_, _)))
            return false;
        if (!dropped("val") && !cf.isFinal)
            return false;
        if (!dropped("getter") && PolicyQueries.isGetterOnlyProperty(cf))
            return false;
        return true;
    }

    /**
        GP-ABLATE: whether `-D kotlin_smartcast_drop=<clause>` asks this build
        to drop one smart-cast clause (see the table above). Parse-only in
        shipped output; `open` and `getter` are recognized but drop nothing
        (both have no reachable negative shape).
    **/
    function dropped(clause:String):Bool {
        return Context.definedValue("kotlin_smartcast_drop") == clause;
    }

    /**
        The receiver question one member access asks: whether the receiver's
        own value is present, so the read needs neither a safe call nor an
        extraction of its own. For a field read this is the field's *own* flow
        proof, never the presence of the chain's root local: `rootPresent`
        answers a question about the root, and taking it as the field's own
        proof is the bypass PIT-416 records -- it licenses a bare dot on a
        field whose value nothing proved. (PIT-416)
    **/
    function receiverProven(e:TypedExpr):Bool {
        return switch (ExpressionPredicates.stripWrap(e).expr) {
            case TLocal(v): (localPresent(e) || targetEntryLegal(e) || extractedLocals.exists(v.id))
                && !runBlockCaptured(v.id);
            case TField(_, _): fieldGuarded(e);
            case _: false;
        }
    }

    /**
        The value question one read asks: a local fact for a local read, the
        field policy for a field read, and nothing for any other form. A field
        read never takes its root's presence as its own value's proof.
    **/
    /**
        Whether an initializer is a value-producing block or switch. Those read
        as present in the presence model while one branch can still yield null
        (a bounds-checked read lowers to a block whose else arm is null), so
        Kotlin infers a nullable local and a later assertion stays required.
        (DeclaredLocalNonNullExcludesBlocks)
    **/
    function blockShapedInit(e:TypedExpr):Bool {
        return switch (ExpressionPredicates.stripWrap(e).expr) {
            case TBlock(_): true;
            case TSwitch(_, _, _): true;
            // A String code-unit read lowers to a bounds-checked block whose
            // miss arm is null, so the declaration infers Int?.
            case TCall({expr: TField(_, FInstance(_, _, cf))}, _)
                if (cf.get().name == "charCodeAt" || cf.get().name == "codeAt"): true;
            case TCall({expr: TField(_, FStatic(_, cf))}, _)
                if (cf.get().name == "charCodeAt" || cf.get().name == "codeAt"): true;
            case _: false;
        };
    }

    /**
        Whether a declaration initializer renders a non-null Kotlin value, so
        the local Kotlin infers from it is non-null too. The presence model
        answers for a plain read or call; a ternary whose arms are non-null
        under the condition's own proof answers through its arm proofs; and a
        coalescing default renders `value ?: default`, which is non-null
        unless the default is the null literal (that fold is the value itself).
        (DeclaredLocalNonNull)
    **/
    function declarationRendersNonNull(init:TypedExpr):Bool {
        if (presenceOf(init) == Present)
            return true;
        if (guardedNonNullTernary(init))
            return true;
        final coalescing = coalescingSiteFor(init);
        return coalescing != null && !isNullLiteral(coalescing.defaultExpr);
    }

    function valueProven(e:TypedExpr):Bool {
        return switch (ExpressionPredicates.stripWrap(e).expr) {
            case TLocal(v): localPresent(e) || targetEntryLegal(e) || extractedLocals.exists(v.id);
            case TField(_, _): fieldProven(e);
            case _: false;
        }
    }

    /**
        Whether the body's returns produce a nullable Kotlin value, decided over
        the prepared declaration storage and the shared source facts.
    **/
    function returnsSafeCallNullable(artifact:KotlinPreparedFunction, f:ClassFuncData):Bool {
        if (artifact.root.expr == null)
            return false;
        var found = false;
        function scan(e:TypedExpr):Void {
            if (found)
                return;
            var scanChildren = true;
            switch (e.expr) {
                case TReturn(inner):
                    if (inner != null) {
                        switch (ExpressionPredicates.stripWrap(inner).expr) {
                            case TCall(callee, _):
                                final callReceiver = switch (ExpressionPredicates.stripWrap(callee).expr) {
                                    case TField(r, _) | TCall(r, _): r;
                                    case _: callee;
                                };
                                final receiver = receiverBase(callee);
                                if ((isNullType(receiver.t) || isNullableRenderedField(callReceiver))
                                    && !receiverProven(receiver)
                                    && !guardedNonNullTernary(receiver))
                                    found = true;
                            case TBinop(OpAdd, l, r):
                                final receiver = receiverBase(l);
                                if ((isStringType(l.t) || isStringType(r.t))
                                    && (isNullType(receiver.t) || isNullableRenderedField(l))
                                    && !receiverProven(receiver)
                                    && !guardedNonNullTernary(receiver))
                                    found = true;
                            case _:
                        }
                    }
                case TFunction(_):
                    scanChildren = false;
                case _:
            }
            if (!found && scanChildren)
                TypedExprTools.iter(e, scan);
        }
        scan(artifact.root);
        return found;
    }

    function nullGuardLocal(e:Null<TypedExpr>):Null<TVar> {
        if (e == null)
            return null;
        return switch (stripWrap(e).expr) {
            case TBinop(OpEq, l, r) | TBinop(OpNotEq, l, r):
                switch (stripWrap(r).expr) {
                    case TConst(TNull): switch (stripWrap(l).expr) {
                            case TLocal(v): v;
                            case _: null;
                        }
                    case _: switch (stripWrap(l).expr) {
                            case TConst(TNull): switch (stripWrap(r).expr) {
                                    case TLocal(v): v;
                                    case _: null;
                                };
                            case _: null;
                        }
                }
            case _: null;
        };
    }

    function isNotNullGuard(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TBinop(OpNotEq, _, _): true;
            case _: false;
        };
    }

    /**
        Whether a then-arm assigns a non-null value to the guarded local
        (the null-defaulting form if (x == null) x = default). The local
        is definitely non-null after the if even when it was mutated
        earlier in the function. (NullDefaultAssignPromotion)
    **/
    function nullDefaultsBranch(e:TypedExpr, v:TVar):Bool {
        return switch (stripWrap(e).expr) {
            case TBinop(OpAssign, lhs, rhs):
                switch (stripWrap(lhs).expr) {
                    case TLocal(lv): lv.id == v.id && !isNullType(rhs.t) && !isNullInitialized(rhs) && !isNullLiteral(rhs);
                    case _: false;
                }
            case TBlock(stmts):
                // The arm's LAST assignment to the local decides: an earlier
                // non-null write can be overwritten by a later nullable one,
                // and the arm may keep working around the assignment after it.
                // (NullArmAssignPromotion)
                armLeavesNonNull(stmts, v);
            case _: false;
        };
    }

    /** Whether an assigned value is constructed here, so it cannot be null
        regardless of the type Haxe unified into the target. (AssignedNonNullPromotion) **/
    function isNonNullConstructedValue(e:TypedExpr):Bool {
        return switch (ExpressionPredicates.stripWrap(e).expr) {
            case TArrayDecl(_): true;
            case TObjectDecl(_): true;
            case TNew(_, _, _): true;
            case TConst(_): true;
            case TFunction(_): true;
            case TTypeExpr(_): true;
            case _: false;
        };
    }

    /** The verdict of the arm's last assignment to v (false when the arm
        never assigns it). (NullArmAssignPromotion) **/
    function armLeavesNonNull(stmts:Array<TypedExpr>, v:TVar):Bool {
        var found = false;
        for (s in stmts) {
            switch (stripWrap(s).expr) {
                case TBinop(OpAssign, lhs, rhs):
                    switch (stripWrap(lhs).expr) {
                        case TLocal(lv) if (lv.id == v.id):
                            found = !isNullType(rhs.t) && !isNullInitialized(rhs) && !isNullLiteral(rhs);
                        case _:
                    }
                case _:
            }
        }
        return found;
    }

    function provenNonNull(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(_): localPresent(e);
            case TField(_, _): fieldProven(e);
            case _: false;
        };
    }

    function nullGuardFields(e:Null<TypedExpr>):Array<String> {
        if (e == null)
            return [];
        return switch (stripWrap(e).expr) {
            case TBinop(OpNotEq, l, r):
                final value = isNullExpr(l) ? r : (isNullExpr(r) ? l : null);
                final key = value == null ? null : fieldAccessKey(value);
                key == null ? [] : [key];
            case TBinop(OpBoolAnd, l, r):
                final left = nullGuardFields(l);
                final right = nullGuardFields(r);
                left.concat(right);
            case _: [];
        };
    }

    function isCompleteNullGuard(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TBinop(OpNotEq, l, r) | TBinop(OpEq, l, r): final value = isNullExpr(l) ? r : (isNullExpr(r) ? l : null); value != null && fieldAccessKey(value) != null;
            case TBinop(OpBoolAnd, l, r): isCompleteNullGuard(l) && isCompleteNullGuard(r);
            case _: false;
        };
    }

    function saveNonNullFields(keys:Array<String>):Map<String, Bool> {
        final saved:Map<String, Bool> = [];
        for (key in keys) {
            saved.set(key, nonNullFields.exists(key) && nonNullFields.get(key));
            nonNullFields.set(key, true);
        }
        return saved;
    }

    function restoreNonNullFields(saved:Map<String, Bool>):Void {
        for (key in saved.keys()) {
            if (saved.get(key))
                nonNullFields.set(key, true);
            else
                nonNullFields.remove(key);
        }
    }

    function enumVariantKey(e:TypedExpr):Null<String> {
        return switch (stripWrap(e).expr) {
            case TLocal(v): "local:" + localName(v);
            case TField(_, _):
                final key = fieldAccessKey(e);
                key == null ? null : "field:" + key;
            case _: null;
        };
    }

    function fieldAccessKey(e:TypedExpr):Null<String> {
        return switch (stripWrap(e).expr) {
            case TField(receiver, FInstance(_, _, cf)) | TField(receiver, FAnon(cf)):
                switch (stripWrap(receiver).expr) {
                    // The key uses the typed AST structure. Calling expr()
                    // here would render the read and its nested emissions
                    // would write the registries this decision consults.
                    // (PureAccessDecision)
                    case TLocal(v): "field:" + v.id + "." + cf.get().name;
                    case TConst(TThis): "field:this." + cf.get().name;
                    case _: null;
                }
            case _: null;
        };
    }

    /** The stable local a subject chain is rooted at, or null. */
    function subjectRootLocal(e:TypedExpr):Null<TVar> {
        var root = stripWrap(e);
        while (true) {
            switch (root.expr) {
                case TLocal(v): return v;
                case TField(subject, _): root = stripWrap(subject);
                case _: return null;
            }
        }
        return null;
    }

    function isStringType(t:Type):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TInst(c, _): c.get().name == "String";
            case _: false;
        };
    }

    function binopCore(e:TypedExpr, op:Binop, l:TypedExpr, r:TypedExpr):String {
        switch (op) {
            case OpAdd if (isStringType(l.t) || isStringType(r.t)):
                final leftStd = stdStringArg(l);
                final rightStd = stdStringArg(r);
                // The typer types Std.string(x) as String while the
                // rendered operand decides whether Kotlin's + resolves:
                // only String carries plus. A non-String argument
                // therefore renders through its standalone conversion
                // spelling (inConcat false), which is itself a String
                // expression; a bare inConcat spelling would leave
                // Enum + String or Int + String unresolved. The left
                // operand is the receiver of that same call, and Kotlin
                // declares the operator on String?, so a null receiver
                // renders "null" too and does not raise. A nullable Haxe
                // type therefore keeps its nullable rendering on either
                // side; the nullable Kotlin storage of a non-null Haxe
                // value still extracts, because keepsNull reads the Haxe
                // type. (ConcatenationNullableReceiver)
                final leftLowered = leftStd == null ? stringConcatOperand(l) : null;
                final leftText = leftLowered != null ? KotlinCoerce.coerce(leftLowered, stringConcatArgumentDest()) : stdString(leftStd, isStringType(leftStd.t));
                // The right operand is the argument of Kotlin's
                // String.plus(Any?), which renders a null argument as
                // "null", the text Std.string(null) produces. Extracting
                // the operand with "!!" would raise instead, so a
                // nullable right operand keeps its nullable rendering
                // (ConcatenationNullableArgument).
                final rightText = rightStd == null ? KotlinCoerce.coerce(stringConcatOperand(r), stringConcatArgumentDest()) : stdString(rightStd, true);
                // A nullable safe-call left operand propagates null through
                // the concatenation: plus on the nullable receiver yields
                // null; a plain + would coerce to the "null" string. Only a
                // chain that actually rendered a safe call takes this route
                // (Lowered.storage marks it), so a plain nullable value
                // becomes the receiver of String?.plus, whose null renders
                // as the text "null".
                if (leftLowered != null && leftLowered.storage == "SafeCallChain") {
                    return leftText + "?.plus(" + rightText + ")";
                }
                if (!isStringType(l.t)) {
                    return "(" + leftText + ").toString() + " + rightText;
                }
                return leftText + " + " + rightText;
            case OpBoolAnd:
                final leftText = operand(l, op, false);
                final saved = proofSnapshot();
                final savedExtractions = extractionSnapshot();
                final andProofs = conditionProofs(l).thenPath;
                addProofs(andProofs);
                addLocalProofs(andProofs);
                final rightText = operand(r, op, true);
                restoreExtractions(savedExtractions);
                restoreProofs(saved);
                return leftText + " && " + rightText;
            case OpGt | OpGte | OpLt | OpLte:
                // The operand proofs stay alive after the comparison: a
                // guarded operand's extraction proves it for the rest of
                // the statement, and branch merges restore the boundary.
                // (ComparisonOperandProof)
                final leftText = KotlinCoerce.coerce(lower(l), arithmeticOperandDest(false));
                addProofExpr(l);
                // Register r only after it renders: marking r here would
                // suppress its extraction, leaving a nullable operand.
                // (ComparisonOperandProofOrder)
                final rightText = KotlinCoerce.coerce(lower(r), arithmeticOperandDest(false));
                addProofExpr(r);
                final leftFinal = isIntOrLongType(emittedType(l)) && isFloatType(emittedType(r)) ? intToFloatText(leftText) : leftText;
                final rightFinal = isIntOrLongType(emittedType(r)) && isFloatType(emittedType(l)) ? intToFloatText(rightText) : rightText;
                return leftFinal + " " + symbolOf(op) + " " + rightFinal;
            case OpAdd | OpSub | OpMult | OpDiv | OpMod | OpEq | OpNotEq:
                // A Kotlin value class compares structurally, so an equality
                // whose two sides both read the same wrapper's representation
                // keeps the wrapper comparison the source wrote; the stored
                // representation is what Kotlin compares either way.
                // (ValueTypeEquality)
                if (op == OpEq || op == OpNotEq) {
                    final wrapperPair = sameWrapperCastPair(l, r);
                    if (wrapperPair != null) {
                        l = wrapperPair.left;
                        r = wrapperPair.right;
                    }
                }
                // A null comparison on a subject whose Haxe type carries no
                // Null wrapper is a constant: the Swift target applies the
                // same rule. (NonOptionalNilComparison)
                if (op == OpEq || op == OpNotEq) {
                    if (isNullExpr(l) || isNullExpr(r)) {
                        final subject = isNullExpr(l) ? r : l;
                        // A subject whose Kotlin storage stays optional
                        // (null-initialized or safe-call-initialized
                        // locals) keeps a live guard: folding it would
                        // break the flow narrowing around the read.
                        // (NonOptionalNilComparison)
                        final ktNonOptional = !isNullType(subject.t) && !isNullInitialized(subject)
                            && !(switch (stripWrap(subject).expr) {
                                case TLocal(v): declarationNullableInit(v);
                                case _: false;
                            });
                        if (ktNonOptional)
                            return op == OpNotEq ? "true" : "false";
                    }
                }
                final admitsAbsence = op == OpEq || op == OpNotEq;
                final lowerL = lower(l);
                final leftText = KotlinCoerce.coerce(lowerL, arithmeticOperandDest(admitsAbsence));
                if (lowerL.presence == MaybeAbsent && !admitsAbsence)
                    addProofExpr(l);
                final lowerR = lower(r);
                final rightText = KotlinCoerce.coerce(lowerR, arithmeticOperandDest(admitsAbsence));
                if (lowerR.presence == MaybeAbsent && !admitsAbsence)
                    addProofExpr(r);
                // Haxe types an Int divided by an Int as Float, while Kotlin
                // renders `/` on two Int operands as truncating Int
                // division. Both operands widen to the module real so the
                // quotient keeps the Float value the source names; the
                // integral spelling (Std.int over the quotient) renders its
                // own division instead. (IntDivisionFloatQuotient)
                if (op == OpDiv && isIntDivision(e) && isFloatType(e.t)) {
                    return intToFloatText(leftText) + " / " + intToFloatText(rightText);
                }
                final leftFinal = isIntOrLongType(emittedType(l)) && isFloatType(emittedType(r)) ? intToFloatText(leftText) : leftText;
                final rightFinal = isIntOrLongType(emittedType(r)) && isFloatType(emittedType(l)) ? intToFloatText(rightText) : rightText;
                // Mixed Int/Float arithmetic renders both operands widened,
                // so the rendered result is already Float: an outer
                // widening at an argument or assignment boundary would
                // repeat the conversion. (WideningIdempotence)
                if (leftFinal != leftText || rightFinal != rightText)
                    floatRenderedBinops.set(Std.string(e.pos), true);
                return leftFinal + " " + symbolOf(op) + " " + rightFinal;
            case OpBoolOr:
                // Kotlin's flow analysis treats a evaluated-false left
                // operand as establishing the left null guard's else path,
                // so the right operand renders under that proof.
                final leftText = operand(l, op, false);
                final saved = proofSnapshot();
                final savedExtractions = extractionSnapshot();
                final orProofs = conditionProofs(l).elsePath;
                addProofs(orProofs);
                addLocalProofs(orProofs);
                final rightText = operand(r, op, true);
                restoreExtractions(savedExtractions);
                restoreProofs(saved);
                return leftText + " || " + rightText;
            case OpShl:
                return "((" + operand(l, op, false) + ") shl (" + operand(r, op, true) + "))";
            case OpShr:
                return "((" + operand(l, op, false) + ") shr (" + operand(r, op, true) + "))";
            case OpUShr:
                return "((" + operand(l, op, false) + ") ushr (" + operand(r, op, true) + "))";
            case OpAnd:
                return "((" + operand(l, op, false) + ") and (" + operand(r, op, true) + "))";
            case OpOr:
                return "((" + operand(l, op, false) + ") or (" + operand(r, op, true) + "))";
            case OpXor:
                return "((" + operand(l, op, false) + ") xor (" + operand(r, op, true) + "))";
            case _:
                return fail(null, "unsupported binary operator: " + Std.string(op));
        }
    }

    /** P2.6: build the Lowered for one operand of a string concatenation.
        presence records the "needs !!" fact (a null-initialized non-null
        Haxe value extracts; a nullable Haxe type and a safe-call chain pass
        through, because Kotlin's String?.plus renders a null receiver as
        the text "null"); storage records a safe-call chain so binopCore can
        choose ?.plus without re-reading the rendered text. */
    function stringConcatOperand(e:TypedExpr):Lowered {
        final rendered = expr(e);
        final hasSafeCallText = expressionRendersSafeCall(e);
        final safeChain = isNullType(receiverBase(e).t) && !receiverProven(receiverBase(e)) && hasSafeCallText;
        final keepsNull = isNullType(e.t) && !valueProven(e);
        final nullInit = isNullInitialized(e) && !valueProven(e);
        final widenedExtracted = extractedNonNullFieldRead(e);
        final needsBang = !isNullLiteral(e) && !hasSafeCallText && !keepsNull && !widenedExtracted
            && (nullInit || presenceOf(e) == MaybeAbsent);
        return {
            text: rendered,
            storage: safeChain ? "SafeCallChain" : null,
            presence: needsBang ? MaybeAbsent : Present,
            errorDomain: null,
            unit: null,
            origin: null,
        };
    }

    // --- Text-sniff mirror ---------------------------------------------------
    // stringConcatOperand used to decide safe-call presence by scanning the
    // already rendered text (rendered.indexOf of the ?. literal). Rendering
    // twice to recover the same fact would re-run the stateful lowerer, so
    // these helpers answer the question "does expr(e) emit a safe call ?."
    // from the expression shape alone. They are pure: they never call expr()
    // or any mutating renderer. The only ambient reads are the live
    // extracted-locals/fields registries, which the lowerer has already
    // settled by the time the post-render walk runs, and mutableArrayAccess
    // (read, never written).
    function expressionRendersSafeCall(e:TypedExpr):Bool {
        final plan = PolicyQueries.enumQueryPlan(e);
        if (plan != null) {
            return switch (plan) {
                case LengthCount(_):
                    false;
                case AliasIndex(subj, index):
                    expressionRendersSafeCall(subj) || expressionRendersSafeCall(index);
                case EntryIndex(_, index):
                    expressionRendersSafeCall(index);
                case EnumKindQuery(kind, _, args):
                    switch (kind) {
                        case QCollection:
                            false;
                        case QName:
                            if (args.length == 0) {
                                false;
                            } else {
                                final arg = args[0];
                                presenceOf(arg) == MaybeAbsent
                                    || (isNullType(arg.t) && !receiverProven(arg))
                                    || (nullableChainHop(arg) && !receiverProven(arg))
                                    || expressionRendersFirstOrNullTail(arg)
                                    || expressionRendersSafeCall(arg);
                            }
                        case QLookup:
                            args.length > 1 && expressionRendersSafeCall(args[1]);
                    }
            };
        }
        return switch (e.expr) {
            case TMeta(_, inner) | TParenthesis(inner) | TCast(inner, _):
                expressionRendersSafeCall(inner);
            case TField(subj, fa):
                fieldAccessRendersSafeCall(subj, fa) || expressionRendersSafeCall(subj);
            case TArray(arr, idx):
                final backing = mapBackingReceiver(arr);
                final receiver = backing == null ? arr : backing;
                if ((isNullType(receiver.t) && !receiverProven(receiver))
                    || (nullableChainHop(receiver) && !receiverProven(receiver))) {
                    true;
                } else {
                    expressionRendersSafeCall(receiver) || expressionRendersSafeCall(idx);
                }
            case TCall(fn, args):
                callRendersSafeCall(fn, args);
            case TBinop(_, l, r):
                expressionRendersSafeCall(l) || expressionRendersSafeCall(r);
            case TUnop(_, _, inner):
                expressionRendersSafeCall(inner);
            case TIf(c, t, f):
                expressionRendersSafeCall(c) || expressionRendersSafeCall(t) || (f != null && expressionRendersSafeCall(f));
            case TObjectDecl(fields):
                Lambda.exists(fields, f -> expressionRendersSafeCall(f.expr));
            case TArrayDecl(elems):
                Lambda.exists(elems, el -> expressionRendersSafeCall(el));
            case TNew(_, _, args):
                Lambda.exists(args, a -> expressionRendersSafeCall(a));
            case _:
                false;
        };
    }

    function expressionRendersFirstOrNullTail(e:TypedExpr):Bool {
        return switch (PolicyQueries.enumQueryPlan(e)) {
            case EnumKindQuery(QLookup, _, _): true;
            case _:
                switch (e.expr) {
                    case TMeta(_, inner) | TParenthesis(inner) | TCast(inner, _): expressionRendersFirstOrNullTail(inner);
                    case _: false;
                }
        }
    }

    function isFoldedExceptionSubj(subj:TypedExpr):Bool {
        return switch (Context.follow(subj.t)) {
            case TInst(c, _):
                final cls = c.get();
                KotlinDecl.isExceptionSubclass(cls) || (cls.pack.join(".") == "haxe" && cls.name == "Exception");
            case _:
                false;
        }
    }

    function isMethodOnNullableCast(subj:TypedExpr, cf:Ref<ClassField>):Bool {
        return switch (subj.expr) {
            case TCast(inner, _) if (!cf.get().kind.match(FVar(_, _)) && isNullType(inner.t) && !receiverProven(inner)):
                true;
            case _:
                false;
        }
    }

    function fieldAccessRendersSafeCall(subj:TypedExpr, fa:FieldAccess):Bool {
        switch (fa) {
            case FStatic(_, _) | FEnum(_, _) | FDynamic(_) | FClosure(_, _):
                return false;
            case FInstance(owner, _, cf):
                final name = cf.get().name;
                if (isMethodOnNullableCast(subj, cf))
                    return true;
                final getterProperty = getterOnlyProperty(owner.get(), name);
                if (getterProperty != null)
                    return getterPropertyAccessRendersSafeCall(subj, getterProperty);
                return instanceFieldAccessRendersSafeCall(subj, name, cf);
            case FAnon(cf):
                return instanceFieldAccessRendersSafeCall(subj, cf.get().name, cf);
        }
        return false;
    }

    function instanceFieldAccessRendersSafeCall(subj:TypedExpr, name:String, cf:Null<Ref<ClassField>>):Bool {
        if (catchPayloadAccess(subj, name) != null)
            return false;
        if ((name == "message" || name == "get_message" || name == "previous" || name == "get_previous")
            && isFoldedExceptionSubj(subj))
            return false;
        if (name == "length")
            return nullableAccess(subj) == "?.";
        final fieldType = cf != null ? cf.get().type : null;
        final isProperty = cf != null && cf.get().kind.match(FVar(_, _));
        final bareSubject = switch (stripWrap(subj).expr) {
            case TLocal(_): true;
            case _: false;
        };
        final root = subjectRootLocal(subj);
        final alreadyExtracted = root != null
            && !bodyWritesLocal(root.id)
            && switch (stripWrap(subj).expr) {
                case TLocal(v): extractedLocals.exists(v.id);
                case _: fieldAccessKey(subj) != null && extractedFields.exists(fieldAccessKey(subj));
            };
        if (alreadyExtracted)
            return false;
        var access = nullableAccess(subj);
        if (isProperty && fieldType != null && !isNullType(fieldType) && isNullType(subj.t) && !receiverProven(subj))
            access = "!!.";
        if (!receiverProven(subj) && !bareSubject && access == "?.")
            access = "!!.";
        return access == "?.";
    }

    function getterPropertyAccessRendersSafeCall(subj:TypedExpr, property:ClassField):Bool {
        final fieldType = property.type;
        final access = (fieldType != null && !isNullType(fieldType) && isNullType(subj.t) && !receiverProven(subj))
            ? "!!."
            : nullableAccess(subj);
        return access == "?.";
    }

    function callRendersSafeCall(fn:TypedExpr, args:Array<TypedExpr>):Bool {
        final argsSafe = Lambda.exists(args, a -> expressionRendersSafeCall(a));
        switch (fn.expr) {
            case TCast(inner, _):
                return callRendersSafeCall(inner, args);
            case TField(subj, FInstance(_, _, _)):
                return expressionRendersSafeCall(subj) || callAccessRendersSafeCall(fn, args) || argsSafe;
            case TField(subj, FDynamic(_)):
                return expressionRendersSafeCall(subj) || argsSafe;
            case TField(_, FStatic(_, _)):
                return callAccessRendersSafeCall(fn, args) || argsSafe;
            case TField(_, FEnum(_, _)) | TField(_, FClosure(_, _)):
                return argsSafe;
            case TConst(TSuper):
                return argsSafe;
            case _:
                return expressionRendersSafeCall(fn) || argsSafe;
        }
    }

    function callAccessRendersSafeCall(fn:TypedExpr, args:Array<TypedExpr>):Bool {
        switch (fn.expr) {
            case TCast(inner, _):
                return callAccessRendersSafeCall(inner, args);
            case TField(subj, FInstance(owner, _, cf)):
                final name = cf.get().name;
                if ((name == "get_message" || name == "get_previous") && args.length == 0) {
                    if (isFoldedExceptionSubj(subj))
                        return false;
                    return instanceCallAccessRendersSafeCall(subj, owner, cf, args);
                }
                if (name == "call" && args.length == 2 && isHasOwnPropertyValue(subj))
                    return false;
                if ((name == "indexOf" || name == "lastIndexOf") && owner.get().pack.length == 0
                    && owner.get().name == "Array" && args.length >= 1)
                    return nullableAccess(subj) == "?.";
                return instanceCallAccessRendersSafeCall(subj, owner, cf, args);
            case TField(_, FDynamic(_)):
                return false;
            case TField(_, FStatic(c, cf)):
                final cls = c.get();
                final name = cf.get().name;
                if (cls.pack.length == 0 && cls.name == "StringTools"
                    && (name == "startsWith" || name == "endsWith") && args.length == 2) {
                    final firstArg = args[0];
                    return (isNullType(firstArg.t) && !receiverProven(firstArg))
                        || (nullableChainHop(firstArg) && !receiverProven(firstArg));
                }
                return false;
            case _:
                return false;
        }
    }

    function instanceCallAccessRendersSafeCall(subj:TypedExpr, owner:Ref<ClassType>, cf:Ref<ClassField>, args:Array<TypedExpr>):Bool {
        final name = cf.get().name;
        if (isMethodOnNullableCast(subj, cf) && args.length == 0)
            return true;
        final getterProperty = getterOnlyProperty(owner.get(), name);
        if (getterProperty != null && args.length == 0)
            return getterPropertyAccessRendersSafeCall(subj, getterProperty);
        if (isString(subj) || isNullStringReceiver(subj)) {
            if (name == "toLowerCase" || name == "toUpperCase")
                return nullableAccess(subj) == "?.";
        }
        if (name == "toChar" && isNullType(subj.t))
            return false;
        if (isMapType(subj.t)) {
            if ((name == "exists" && args.length == 1)
                || (name == "get" && args.length == 1)
                || (name == "set" && args.length == 2)
                || (name == "remove" && args.length == 1)
                || (name == "clear" && args.length == 0))
                return false;
        }
        if (isStringBuf(subj)) {
            // add/addChar/toString render a fault guard whose tail read emits
            // a literal safe-call on code; get_length/length lower to a plain
            // dot. Those results are non-null or Void, so none of them drive
            // the concat decision; the access hop itself is a plain dot.
            return false;
        }
        if (name == "get" && isBytes(stripCast(subj)))
            return false;
        if (name == "set" && args.length == 2 && isBytes(stripCast(subj)))
            return false;
        if (name == "blit" && args.length == 4 && isBytes(stripCast(subj)))
            return false;
        if (name == "fill" && args.length == 3 && isBytes(stripCast(subj)))
            return false;
        if (name == "sub" && args.length == 2 && isBytes(stripCast(subj)))
            return false;
        if (name == "getString" && args.length == 2 && isBytes(stripCast(subj)))
            return false;
        if (name == "charAt" && isString(stripCast(subj)))
            return false;
        if (name == "charCodeAt")
            return false;
        if (name == "indexOf" && isString(stripCast(subj)) && args.length >= 1)
            return false;
        if (name == "lastIndexOf" && isString(stripCast(subj)) && args.length >= 1)
            return false;
        if (name == "substring" && isString(stripCast(subj)))
            return false;
        if (name == "substr" && isString(stripCast(subj)))
            return false;
        final arrayReceiver = switch (Context.follow(subj.t)) {
            case TInst(c, _): c.get().name == "Array";
            case _: false;
        };
        if (arrayReceiver) {
            switch (name) {
                case "push" | "concat" | "copy" | "pop" | "shift" | "unshift" | "insert" | "splice" | "get_length" | "length":
                    return false;
                case _:
            }
        }
        if (name == "push")
            return false;
        if (name == "join")
            return presenceOf(subj) == MaybeAbsent;
        if ((args.length == 1 || args.length == 2) && name == "slice" && owner.get().pack.length == 0
            && owner.get().name == "Array")
            return nullableAccess(subj) == "?.";
        if (name == "split" && mutableArrayAccess && isString(stripCast(subj)))
            return false;
        if (name == "split" && isString(stripCast(subj)) && isEmptyDelimiterSplit(name, args))
            return nullableAccess(subj) == "?.";
        return nullableAccess(subj) == "?.";
    }

    function operand(e:TypedExpr, parent:Binop, isRight:Bool):String {
        var rendered = expr(e);
        // Nullable values still need extraction unless the Haxe expression
        // has already been normalized, or control flow proved the local is
        // non-null. Kotlin's smart casts then make `!!` redundant. A
        // null-initialized local carries a non-null Haxe type as a program
        // invariant: it extracts on every use and never joins the proof
        // set, because render-order proofs misjudge assignments inside
        // loops and branches.
        final proven = valueProven(e);
        final nullInit = isNullInitialized(e);
        // A field read the typer widened to Null<T> whose rendering already
        // extracts the receiver and reads a non-null declared property
        // (`recv!!.member`) is non-null text: the operand needs no
        // extraction of its own. (DeclaredFieldNonNull)
        final widenedExtracted = extractedNonNullFieldRead(e);
        if (!isNullLiteral(e) && !widenedExtracted
            && ((isNullType(e.t) && !proven) || (nullInit && !proven) || presenceOf(e) == MaybeAbsent)
            && parent != OpEq && parent != OpNotEq) {
#if (kotlin_fold_debug || kotlin_emit_origins)
            emissionTrace("OPERAND proven=" + (valueProven(e)) + " id=" + (switch (stripWrap(e).expr) { case TLocal(v): Std.string(v.id); case _: "f"; }) + " nullInit=" + nullInit, rendered, e.pos);
#end
            rendered = KotlinCoerce.coerce(lowerText(e, rendered), arithmeticOperandDest(false));
            // Kotlin's flow proves the subject from the assertion itself,
            // so every extraction registers: a null-initialized local read
            // again later must not extract twice.
            // (ExtractionRegistersProof)
            addProofExpr(e);
        }
        switch (e.expr) {
            case TBinop(op, _, _):
                final cp = precedenceOf(op);
                final pp = precedenceOf(parent);
                var parens = cp < pp || (cp == pp && isRight && !associative(op));
                return parens ? "(" + rendered + ")" : rendered;
            case _:
                return rendered;
        }
    }

    function unop(e:TypedExpr, op:Unop, post:Bool, subj:TypedExpr):String {
        final inner = expr(subj);
        switch (op) {
            case OpNot:
                return "!(" + KotlinCoerce.coerce(lowerText(subj, inner), conditionDest()) + ")";
            case OpNegBits:
                return inner + ".inv()";
            case OpNeg:
                return "-" + inner;
            case OpIncrement:
                // The increment rebinds the local, so its proofs retire here.
                // (PIT-388)
                dropProofsForWriteTarget(subj);
                return post ? inner + "++" : "++" + inner;
            case OpDecrement:
                dropProofsForWriteTarget(subj);
                return post ? inner + "--" : "--" + inner;
            case _:
                return fail(e, "unary operator has no lowering: " + Std.string(op));
        }
    }

    function int64Expression(e:TypedExpr):Null<String> {
        return switch (e.expr) {
            case TCall(fn, args): int64Call(fn, args);
            case _: null;
        };
    }

    function int64LongOperand(e:TypedExpr):String {
        return switch (stripWrap(e).expr) {
            case TConst(TInt(value)): Std.string(value) + "L";
            case _: "(" + expr(e) + ").toLong()";
        };
    }

    function int64Operand(e:TypedExpr, parentPrec:Int, isRight:Bool, parentAssociative:Bool):String {
        final rendered = expr(e);
        final ownPrec = switch (stripWrap(e).expr) {
            case TBinop(op, _, _): precedenceOf(op);
            case TCall(callFn, _): int64CallPrecedence(callFn);
            case _: 100;
        };
        return ownPrec < parentPrec || (ownPrec == parentPrec && isRight && !parentAssociative) ? "(" + rendered + ")" : rendered;
    }

    function int64CallPrecedence(fn:TypedExpr):Int {
        return switch (stripWrap(fn).expr) {
            case TField(_, FStatic(c, f)) if (c.get().module == "haxe.Int64" && c.get().name == "Int64_Impl_"):
                switch (f.get().name) {
                    case "eq" | "neq": 4;
                    case "lt" | "gt" | "lte" | "gte": 5;
                    case "add" | "sub": 7;
                    case "mul" | "mulInt": 8;
                    case _: 100;
                };
            case _: 100;
        };
    }

    function int64Call(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        return switch (PolicyQueries.int64OpOf(fn, args)) {
            case Make(high, low): "((" + int64LongOperand(high) + " shl 32) or (" + int64LongOperand(low) + " and 0xFFFFFFFFL))";
            case OfInt(value): expr(value) + ".toLong()";
            case GetHigh(value): if (isFpHelperInt64Halves(value)) expr(value) + ".high" else "(" + expr(value) + " shr 32).toInt()";
            case GetLow(value): if (isFpHelperInt64Halves(value)) expr(value) + ".low" else expr(value) + ".toInt()";
            case Add(l, r): int64Operand(l, 7, false, true) + " + " + int64Operand(r, 7, true, true);
            case Sub(l, r): int64Operand(l, 7, false, false) + " - " + int64Operand(r, 7, true, false);
            case Mul(l, r): int64Operand(l, 8, false, true) + " * " + int64Operand(r, 8, true, true);
            case MulInt(l, r): int64Operand(l, 8, false, true) + " * (" + int64Operand(r, 100, false, true) + ").toLong()";
            case And(l, r): "((" + expr(l) + ") and (" + expr(r) + "))";
            case Or(l, r): "((" + expr(l) + ") or (" + expr(r) + "))";
            case Xor(l, r): "((" + expr(l) + ") xor (" + expr(r) + "))";
            case Complement(value): "(" + expr(value) + ").inv()";
            case Shl(l, r): "((" + expr(l) + ") shl ((" + expr(r) + ") and 63))";
            case Shr(l, r): "((" + expr(l) + ") shr ((" + expr(r) + ") and 63))";
            case Ushr(l, r): "((" + expr(l) + ") ushr ((" + expr(r) + ") and 63))";
            case Eq(l, r): int64Operand(l, 4, false, false) + " == " + int64Operand(r, 4, true, false);
            case Neq(l, r): int64Operand(l, 4, false, false) + " != " + int64Operand(r, 4, true, false);
            case Lt(l, r): int64Operand(l, 5, false, false) + " < " + int64Operand(r, 5, true, false);
            case Gt(l, r): int64Operand(l, 5, false, false) + " > " + int64Operand(r, 5, true, false);
            case Lte(l, r): int64Operand(l, 5, false, false) + " <= " + int64Operand(r, 5, true, false);
            case Gte(l, r): int64Operand(l, 5, false, false) + " >= " + int64Operand(r, 5, true, false);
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
                final cls = c.get();
                final field = cf.get();
                final rendered = staticRef(cls, field.name);
                if (DataTableHelper.isDataTableField(field))
                    return rendered;
                // Static methods referenced as function values need a Kotlin
                // callable reference (::); kotlinc rejects property-access (.)
                // with "function invocation 'X' expected". Static vars (FVar)
                // keep dot access; only methods become references.
                if (functionTypeExpected && !field.kind.match(FVar(_, _)))
                    return referencePath(rendered);
                return rendered;
            case FEnum(e, ef):
                final en = e.get();
                if (KotlinType.isStdResultEnum(en)) {
                    imports.requireBoringResult();
                    return "BoringResult." + ef.name;
                }
                final owner = state.payloadEnumOwners.get(en.module);
                if (owner != null) {
                    imports.requireType(en.pack.concat([owner]).join("."), owner);
                    return owner + "." + ef.name;
                }
                imports.requireType(en.module, en.name);
                return en.name + "." + ef.name;
            case FInstance(owner, _, cf):
                final name = cf.get().name;
                final methodOnNullableCast = switch (subj.expr) {
                    case TCast(inner, _) if (!cf.get().kind.match(FVar(_, _)) && isNullType(inner.t)
                        && !receiverProven(inner)): true;
                    case _: false;
                };
                if (methodOnNullableCast)
                    return expr(subj) + "?." + KotlinNameEscape.escape(name);
                final getterProperty = getterOnlyProperty(owner.get(), name);
                if (getterProperty != null)
                    return getterPropertyAccess(subj, getterProperty);
                return instanceField(subj, sortedTableFieldName(owner.get(), name), cf);
            case FAnon(cf):
                return instanceField(subj, cf.get().name, cf);
            case FDynamic(name):
                if ((name == "length" || name == "get_length") && isStringBuf(subj)) {
                    return expr(subj) + ".length";
                }
                return fail(subj, "dynamic field access has no lowering");
            case FClosure(_):
                return fail(subj, "closure has no lowering");
        }
    }

    /**
        The subject rendered as a Kotlin value. A Haxe assignment in subject
        position carries the assigned value (a member read or extraction may
        postfix onto it), but Kotlin treats target = value as a statement.
        Hoist the assignment into a run block that performs the write and
        reads the target back, so the receiver keeps a value to postfix onto.
        (AssignmentReceiverValue)
    */
    function receiverValue(subj:TypedExpr):String {
        return switch (stripWrap(subj).expr) {
            case TBinop(OpAssign, target, _) | TBinop(OpAssignOp(_), target, _):
                "run { " + expr(stripWrap(subj)) + "; " + assignTarget(target) + " }";
            case _:
                expr(subj);
        }
    }

    function instanceField(subj:TypedExpr, name:String, cf:Null<Ref<ClassField>> = null):String {
        {
            final bound = catchPayloadAccess(subj, name);
            if (bound != null)
                return bound;
        }
        if (name == "message" || name == "get_message") {
            final folded = foldedExceptionMessage(subj);
            if (folded != null)
                return folded;
        }
        if (name == "previous" || name == "get_previous") {
            final folded = foldedExceptionPrevious(subj);
            if (folded != null)
                return folded;
        }
        if (name == "length") {
            final access = nullableAccess(subj);
            final receiverText = access == "!!." ? receiverValue(subj) + "!!" : receiverValue(subj);
            if (access == "!!.")
                EmitSink.recordCoerce(subj.pos, "Receiver", "MaybeAbsent", false, "!!");
            final presence = access == "?." ? MaybeAbsent : Present;
            return KotlinCoerce.coerce(
                lowerTextPresence(receiverText, presence, subj.pos), receiverDest("Length"))
                + (isString(subj) ? "length" : "size");
        }
        // A nullable subject accessing a non-null field needs `!!. ` (not `?.`)
        // so the result type stays non-null; Haxe's typed AST types the field
        // read as non-null even when the receiver is Null<T>.
        final fieldType = cf != null ? cf.get().type : null;
        // Nullable receivers call methods safely. A nullable receiver reading
        // a non-null property still needs extraction so the property access
        // keeps its declared Kotlin type. This distinction covers Null<T>
        // toString calls while preserving non-null field result types.
        final isProperty = cf != null && switch (cf.get().kind) {
            case FVar(_, _): true;
            case _: false;
        };
        // The whole decision runs before any rendering: a probe that renders
        // the subject would let its nested emissions write the very proof
        // and extraction registries this decision consults. The pure
        // nullableAccess walk replaces the old rendered-text probe.
        // (PureAccessDecision)
        final bareSubject = switch (stripWrap(subj).expr) {
            case TLocal(_): true;
            case _: false;
        };
        // Kotlin smart-casts a stable receiver from the first printed `!!`
        // for the rest of the scope, so a subject an emission of this same
        // read already extracted reads through a plain dot; a second
        // assertion would warn as redundant. The registry is consulted
        // before any rendering and is written only by the emission that
        // actually prints the assertion. (ExtractionSuppressesRepeat)
        final root = subjectRootLocal(subj);
        final alreadyExtracted = root != null && !bodyWritesLocal(root.id)
            && switch (stripWrap(subj).expr) {
                case TLocal(v): extractedLocals.exists(v.id);
                case _: (fieldAccessKey(subj) != null && extractedFields.exists(fieldAccessKey(subj)));
            };
        if (alreadyExtracted)
            return expr(subj) + "." + KotlinNameEscape.escape(name);
        final access = {
            var acc = nullableAccess(subj);
            // Non-null property on nullable unproven receiver forces
            // extraction so the result type stays non-null (the Haxe type
            // records the field type as non-null even when the receiver is
            // Null<T>).
            // (PureAccessDecision)
            if (isProperty && fieldType != null && !isNullType(fieldType)
                && isNullType(subj.t) && !receiverProven(subj)) {
                acc = "!!.";
            }
            // SafeCallHopHardening: a safe-call hop earlier in the receiver
            // chain leaves the value nullable regardless of the Haxe type
            // (the hop itself was an emitter safety choice); the Haxe
            // member read would NPE there, so this hop hardens with !!.
            // A bare local never renders a safe call. Detected here through
            // the access result, with no extra render probe.
            // (SafeCallHopHardening)
            if (!receiverProven(subj) && !bareSubject && acc == "?.") {
                acc = "!!.";
            }
            acc;
        };
        // Register only the emission that actually prints the assertion:
        // the write must not happen on the decision path, which queries
        // also traverse. (PureAccessDecision)
        if (access == "!!.")
            addProofExpr(subj);
        final receiverText = access == "!!."
            ? KotlinCoerce.coerce(lowerTextPresence(receiverValue(subj), MaybeAbsent, subj.pos), receiverDest("Method"))
            : receiverValue(subj);
        if (access == "!!.")
            EmitSink.recordCoerce(subj.pos, "Receiver", "MaybeAbsent", false, "!!");
        final presence = access == "?." ? MaybeAbsent : Present;
        return KotlinCoerce.coerce(
            lowerTextPresence(receiverText, presence, subj.pos), receiverDest("Property"))
            + KotlinNameEscape.escape(name);
    }

    function getterOnlyProperty(owner:ClassType, accessorName:String):Null<ClassField> {
        if (!StringTools.startsWith(accessorName, "get_"))
            return null;
        final propertyName = accessorName.substring("get_".length);
        for (field in owner.fields.get()) {
            if (field.name == propertyName && PolicyQueries.isGetterOnlyProperty(field))
                return field;
        }
        return null;
    }

    /**
        Access text for a getter-only property. A nullable receiver reading a
        non-null property extracts with `!!.` so the property keeps its
        declared Kotlin type, matching instanceField. The `?.` form would
        widen every read into a nullable value and break arithmetic and
        argument boundaries that Haxe types as non-null
        (NonNullGetterPropertyRead).
    **/
    function getterPropertyAccess(subj:TypedExpr, property:ClassField):String {
        final fieldType = property.type;
        final access = (fieldType != null && !isNullType(fieldType)
            && isNullType(subj.t) && !receiverProven(subj)) ? "!!." : nullableAccess(subj);
        final rendered = expr(subj) + access + KotlinNameEscape.escape(property.name);
        if (access == "!!.")
            EmitSink.recordCoerce(subj.pos, "Receiver", "MaybeAbsent", false, "!!");
        return rendered;
    }

    function staticRef(cls:ClassType, name:String):String {
        final valueType = ValueTypeSupport.markedAbstractOfClass(cls);
        if (valueType != null) {
            // Static members of a synthetic abstract implementation are
            // emitted on the value class, so the class reference targets
            // the value class module that declares them.
            imports.requireType(cls.module, valueType.name);
            return valueType.name + "." + name;
        }
        final markedField = findStaticField(cls, name);
        if (markedField != null && StaticFunctionMarkers.isMarked(markedField)) {
            return imports.functionRef(cls.module, name, markedField.isPublic);
        }
        final path = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
        switch (path) {
            case "String":
                return "String." + name;
            case "haxe.io.FPHelper":
                // The f32 configuration uses the two value-edge calls for
                // binary32; the 8-byte wire layout retains its f64 shape on
                // both configurations (feature spec 23).
                imports.requireType(cls.module, cls.name);
                if (FloatPrecision.isF32()) {
                    if (name == "i64ToDouble")
                        return "FPHelper.i64ToF32";
                    if (name == "doubleToI64")
                        return "FPHelper.f32ToI64";
                }
                return "FPHelper." + name;
            case "Math":
                // The f32 configuration reads every Math static from the Float family;
                // kotlin.math free functions carry Float overloads, so the
                // java.lang.Math (Double-only) reference is never emitted
                // under the switch (feature spec 23).
                if (FloatPrecision.isF32()) {
                    if (name == "NaN")
                        return "Float.NaN";
                    if (name == "POSITIVE_INFINITY")
                        return "Float.POSITIVE_INFINITY";
                    if (name == "NEGATIVE_INFINITY")
                        return "Float.NEGATIVE_INFINITY";
                    return "kotlin.math." + name;
                }
                if (name == "NaN")
                    return "Double.NaN";
                if (name == "POSITIVE_INFINITY")
                    return "Double.POSITIVE_INFINITY";
                if (name == "NEGATIVE_INFINITY")
                    return "Double.NEGATIVE_INFINITY";
                return "Math." + name;
            case _ if (KotlinTestBinding.isTestExtern(cls)):
                final runtimePackage = RuntimeConfig.requireImportName("module test extern");
                state.shimsUsed.set(RuntimeResidents.externsOf("runtime.TestCore")[0], true);
                imports.require(runtimePackage + ".test.Test");
                return "Test." + name;
            case "std.SortedMap":
                // The sorted resident owns the factory functions; the
                // extern's `builder` maps onto the map flavor.
                imports.requireType("std.SortedMap", "SortedTable");
                return "SortedTable." + (name == "builder" ? "mapBuilder" : name);
            case "std.SortedSet":
                imports.requireType("std.SortedSet", "SortedTable");
                return "SortedTable." + (name == "builder" ? "setBuilder" : name);
            case "std.UStringRT":
                final runtimePackage = RuntimeConfig.requireImportName("module std.UStringRT");
                state.shimsUsed.set("std.UStringRT", true);
                imports.require(runtimePackage + ".UString");
                return "UString." + name;
            case "StringTools":
                // StringTools statics without a native Kotlin lowering
                // (lpad, rpad, ltrim, rtrim, replace, ...) route into the
                // runtime module, avoiding an unresolvable top-level
                // StringTools reference. The inline-lowered ones (hex,
                // trim, startsWith, endsWith) are handled before staticRef.
                // The call renders fully qualified so no bare `StringTools.`
                // identifier leaks into a generated tree (docs/specs
                // stdlib/06: StringTools conversions stay inline-lowered).
                final strToolsPackage = RuntimeConfig.requireImportName("module StringTools");
                state.shimsUsed.set("StringTools", true);
                return strToolsPackage + ".StringTools." + name;
            case "std.Graphemes":
                final graphemesPackage = RuntimeConfig.requireImportName("module std.Graphemes");
                state.shimsUsed.set("std.Graphemes", true);
                imports.require(graphemesPackage + ".Graphemes");
                return "Graphemes." + name;
            case _:
                if (KotlinTestBinding.isTestExtern(cls)) {
                    final runtimePackage = RuntimeConfig.requireImportName("module test extern");
                    state.shimsUsed.set(RuntimeResidents.externsOf("runtime.TestCore")[0], true);
                    imports.require(runtimePackage + ".test.Test");
                    return "Test." + name;
                }
                if (cls.module == "std.SortedMap") {
                    imports.requireType("std.SortedMap", "SortedTable");
                    return "SortedTable." + (name == "builder" ? "mapBuilder" : name);
                }
                if (cls.module == "std.SortedSet") {
                    imports.requireType("std.SortedSet", "SortedTable");
                    return "SortedTable." + (name == "builder" ? "setBuilder" : name);
                }
                if (cls.module == "std.UStringRT") {
                    final runtimePackage = RuntimeConfig.requireImportName("module std.UStringRT");
                    state.shimsUsed.set("std.UStringRT", true);
                    imports.require(runtimePackage + ".UString");
                    return "UString." + name;
                }
                if (cls.module == "std.Graphemes") {
                    final graphemesPackage = RuntimeConfig.requireImportName("module std.Graphemes");
                    state.shimsUsed.set("std.Graphemes", true);
                    imports.require(graphemesPackage + ".Graphemes");
                    return "Graphemes." + name;
                }
                if (cls.module == "std.Fs" || cls.module == "std.Env") {
                    Context.error("std.Fs and std.Env statics lower at their call site; a bare reference has no lowering", Context.currentPos());
                }
                if (cls.module != "" && StringTools.endsWith(cls.name, "_Impl_")) {
                    // A sub-type abstract's non-inline static (for example
                    // `FontId.of`) lowers to the synthetic implementation's
                    // `_Impl_` companion. The call site names that object, so
                    // compileClassImpl must not drop the referenced `_Impl_`
                    // even though ordinary synthetic impls never emit.
                    state.referencedImpls.set(cls.module, true);
                }
                // An @:native extern reaches this arm under its native
                // name and an empty package, so std.Console arrives as
                // `console`; the emitted shim declares the module's
                // declaration name (`object Console`). Import and
                // reference both use that declaration name so the
                // generated Kotlin resolves.
                final declared = KotlinImports.declarationName(cls.module, cls.name);
                imports.requireType(cls.module, declared);
                return declared + "." + name;
        }
    }

    function findStaticField(cls:ClassType, name:String):Null<ClassField> {
        return PolicyQueries.findStaticField(cls, name);
    }

    /** Converts a dot-separated class reference into a Kotlin callable reference. */
    function referencePath(rendered:String):String {
        final dotIdx = rendered.lastIndexOf(".");
        return dotIdx >= 0 ? rendered.substring(0, dotIdx) + "::" + rendered.substring(dotIdx + 1) : "::" + rendered;
    }

    function typeExpr(t:ModuleType):String {
        switch (t) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.pack.length == 1 && cls.pack[0] == "haxe" && cls.name == "Exception") {
                    return "RuntimeException";
                }
                if (KotlinTestBinding.isTestExtern(cls)) {
                    final runtimePackage = RuntimeConfig.requireImportName("module test extern");
                    state.shimsUsed.set(RuntimeResidents.externsOf("runtime.TestCore")[0], true);
                    imports.require(runtimePackage + ".test.Test");
                    return "Test";
                }
                imports.requireType(cls.module, cls.name);
                return cls.name;
            case TEnumDecl(e):
                final en = e.get();
                final owner = state.payloadEnumOwners.get(en.module);
                if (owner != null) {
                    return owner;
                }
                imports.requireType(en.module, en.name);
                return en.name;
            case _:
                Context.error("type expression has no value lowering", Context.currentPos());
                return null;
        }
    }

    function stdString(arg:TypedExpr, inConcat:Bool):String {
        final fromSource = PolicyQueries.inSourceScope(arg.pos);
        final nullable = PolicyQueries.isNullableType(arg.t);
        if (fromSource && nullable) {
            Context.error("Std.string does not accept Null<T> operands; compare against null first", arg.pos);
        }
        // A nullable non-source operand extracts with "!!": pre-wrap the
        // text so the Argument coerce appends "!!" directly (giving (x)!!),
        // and drive presence off the Haxe nullability.
        final rendered = expr(arg);
        final wrap = !fromSource && nullable;
        return stdStringType(arg.t, KotlinCoerce.coerce(lowerTextPresence(wrap ? "(" + rendered + ")" : rendered, wrap ? MaybeAbsent : Present, arg.pos), argumentDest("value", false)), inConcat, arg);
    }

    function stdIsOfType(args:Array<TypedExpr>):String {
        final target = TypeCheckHelper.classOfTypeExpr(args[1]);
        if (target == null) {
            Context.error("Std.isOfType requires a class type expression", args[1].pos);
            return "false";
        }
        // A nullable-typed value can be null, and null fails the check. The
        // helper follows Null away and would fold the condition to true, so a
        // null cache miss would enter the present-value branch. Keep the
        // runtime check whenever the value type is nullable
        // (NullableRuntimeIsOfType).
        final known = isNullType(args[0].t) ? null : TypeCheckHelper.knownIsOfType(args[0], target);
        return known != null ? (known ? "true" : "false") : expr(args[0]) + " is " + expr(args[1]);
    }

    /** The block local that holds one stringified collection receiver. */
    static function collectionReceiverName(depth:Int):String {
        return depth == 0 ? "_a" : "_a" + depth;
    }

    function stdStringType(t:Type, value:String, inConcat:Bool, origin:TypedExpr, depth:Int = 0):String {
        return switch (PolicyQueries.stdStringCategory(t)) {
            case IsString: value;
            case IsArray(element):
                final index = depth == 0 ? "i" : "i" + depth;
                // The receiver renders once into a block local. A nullable
                // receiver wrapped as "(x)!!" must not repeat the assertion:
                // Kotlin smart-casts from the first printed "!!" for the rest
                // of the block, so a second one warns as redundant. Binding
                // also keeps one evaluation of the operand, which is what
                // Haxe's single Std.string argument does.
                // (ArrayStringReceiverBinding)
                final receiver = collectionReceiverName(depth);
                final item = stdStringType(element, receiver + "[" + index + "]", true, origin, depth + 1);
                'run { val sb = StringBuilder(); val ${receiver} = ${value}; sb.append(\'[\'); val n = ${receiver}.size; var ${index} = 0; while (${index} < n) { if (${index} > 0) { sb.append(", "); }; sb.append(${item}); ${index} += 1; }; sb.append(\']\'); sb.toString() }';
            case IsSortedSet(element):
                final index = depth == 0 ? "i" : "i" + depth;
                final receiver = collectionReceiverName(depth);
                final item = stdStringType(element, receiver + ".at(" + index + ")", true, origin, depth + 1);
                'run { val sb = StringBuilder(); val ${receiver} = ${value}; sb.append(\'[\'); val n = ${receiver}.size; var ${index} = 0; while (${index} < n) { if (${index} > 0) { sb.append(", "); }; sb.append(${item}); ${index} += 1; }; sb.append(\']\'); sb.toString() }';
            case IsSortedMap(key, val):
                final index = depth == 0 ? "i" : "i" + depth;
                final receiver = collectionReceiverName(depth);
                final itemKey = stdStringType(key, receiver + ".keyAt(" + index + ")", true, origin, depth + 1);
                final itemVal = stdStringType(val, receiver + ".valueAt(" + index + ")", true, origin, depth + 1);
                'run { val sb = StringBuilder(); val ${receiver} = ${value}; sb.append(\'{\'); val n = ${receiver}.size; var ${index} = 0; while (${index} < n) { if (${index} > 0) { sb.append(", "); }; sb.append(${itemKey}); sb.append("="); sb.append(${itemVal}); ${index} += 1; }; sb.append(\'}\'); sb.toString() }';
            case IsHashMap(_, _): '"{}"';
            case IsRecordLike: value + ".toString()";
            case IsInstanceToString: value + ".toString()";
            case IsMarkedAbstract(abs):
                if (ValueTypeSupport.memberField(abs, "toString") != null) {
                    value + ".toString()";
                } else {
                    final representation = value + "." + ValueTypeSupport.representationFieldName(abs);
                    inConcat ? representation : "(" + representation + ").toString()";
                }
            case IsFloat:
                final runtimePackage = RuntimeConfig.requireImportName("module haxe.io.FPHelper");
                imports.require(runtimePackage + ".FPHelper");
                state.shimsUsed.set("haxe.io.FPHelper", true);
                runtimePackage
                + ".FPHelper.formatFloat("
                + value
                + ")";
            case IsInt | IsBool:
                inConcat ? value : "(" + value + ").toString()";
            case IsTypeParameter:
                inConcat ? value + ".toString()" : "(" + value + ").toString()";
            case IsReadOnlyArray(underlying):
                stdStringType(underlying, value, inConcat, origin, depth);
            case IsParameterlessEnum(en):
                // The rendered value may itself be nullable (e.g. Std.string of
                // a field read off a nullable receiver); choose the suffix
                // from the rendered nullability so safe-navigation is emitted
                // when the value is nullable. An extracted value ends in "!!".
                final suffix = if (!PolicyQueries.inSourceScope(origin.pos) && PolicyQueries.isNullableType(origin.t)) ".name" else nullableAccessEnumName(origin);
                value + (inConcat ? "" : suffix);
            case IsCyclicEnum(en): cyclicEnumString(en, value, inConcat, origin);
            case IsPayloadEnum(_): inConcat ? value : value + ".toString()";
            case IsNull | IsUnsupported:
                Context.error("Std.string accepts scalars, enum values, records, and arrays of them only", origin.pos);
                null;
        };
    }

    /** Suffix for reading a parameterless enum value's name: ".name" when the
        value is non-null, "?." prefixed otherwise. Mirrors nullableAccess but
        emits the field name too. **/
    function nullableAccessEnumName(subj:TypedExpr):String {
        if (isNullType(subj.t) && !receiverProven(subj))
            return "?.name";
        if (nullableChainHop(subj) && !receiverProven(subj))
            return "?.name";
        return ".name";
    }

    function hasInstanceToString(cls:ClassType):Bool {
        return PolicyQueries.hasInstanceToString(cls);
    }

    function cyclicEnumString(en:EnumType, value:String, inConcat:Bool, origin:TypedExpr):String {
        final existing = enumStringNaming.existing(en);
        if (existing != null)
            return existing + "(" + value + ")";
        final name = enumStringNaming.open(en, "stdString" + en.name);
        final arms:Array<String> = [];
        for (ef in en.constructs) {
            final args = switch (ef.type) {
                case TFun(a, _): a;
                case _: [];
            };
            if (args.length == 0) {
                arms.push(en.name + "." + ef.name + " -> \"" + ef.name + "\"");
            } else {
                final pieces = [
                    for (a in args)
                        "\"" + a.name + "=\" + (" + stdStringType(a.t, "v." + a.name, true, origin) + ")"
                ];
                arms.push("is " + en.name + "." + ef.name + " -> \"" + ef.name + "(\" + " + pieces.join(" + \", \" + ") + " + \")\"");
            }
        }
        enumStringNaming.close(en);
        return "run { fun "
            + name
            + "(v: "
            + en.name
            + "): String { return when (v) { "
            + arms.join("\n")
            + " } }; "
            + name
            + "("
            + value
            + ") }";
    }

    function isParameterlessEnum(en:EnumType):Bool {
        return PolicyQueries.isParameterlessEnum(en);
    }

    function stdStringArg(e:TypedExpr):Null<TypedExpr> {
        return PolicyQueries.stdStringArg(e);
    }

    function stringToolsHex(args:Array<TypedExpr>):String {
        final validated = PolicyQueries.stringToolsHexArgs(args);
        final value = validated.value;
        final digits = validated.digits;
        final valueText = "(" + expr(value) + ")";
        final hex = valueText + ".toUInt().toString(16).uppercase()";
        return digits == null ? hex : hex + ".padStart(" + expr(digits) + ", '0')";
    }

    function isNegativeIntLiteral(e:TypedExpr):Bool {
        return ExpressionPredicates.isNegativeIntLiteral(e);
    }

    function isNullExpr(e:TypedExpr):Bool {
        return ExpressionPredicates.isNullExpr(e);
    }

    /** Routes calls on a marked abstract implementation to value members. */
    function valueTypeCall(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        switch (stripWrap(fn).expr) {
            case TField(_, FStatic(c, cf)):
                final abs = ValueTypeSupport.markedAbstractOfClass(c.get());
                if (abs == null) {
                    final returnAbs = switch (Context.follow(fn.t)) {
                        case TFun(_, ret): ValueTypeSupport.markedAbstractOfType(ret);
                        case _: null;
                    };
                    if (returnAbs != null && args.length > 0 && ValueTypeSupport.isFloatRepresentation(returnAbs)) {
                        final params = paramsForCall(fn);
                        // Widen an Int argument only when the helper parameter
                        // expects a float. The Int-taking spelling of the same
                        // value helper (IntIc.ic) keeps its Int argument, or
                        // the call passes a Double to an Int parameter
                        // (FloatParamIntWidening).
                        final firstIsFloat = params.length > 0 && isFloatExpectedType(params[0]);
                        var helperArg = expr(args[0]);
                        if (firstIsFloat && (isIntOrLongType(args[0].t) || isIntOrLongType(emittedType(args[0]))))
                            helperArg = intToFloatText(helperArg);
                        return staticRef(c.get(), cf.get().name) + "(" + helperArg
                            + (args.length > 1 ? ", " + renderCallArgs(args.slice(1), paramsForCall(fn)).join(", ") : "") + ")";
                    }
                    if ((c.get().name == "IntIc" || c.get().name == "FloatIc") && cf.get().name == "ic" && args.length == 1) {
                        final icArg = expr(args[0]);
                        // Haxe unifies Int and Float; an Int argument renders
                        // unchanged for the Int-taking helper, while a
                        // Float-typed non-Int argument to a Float-taking
                        // helper with the same name widens to the parameter.
                        final takesFloat = switch (Context.follow(cf.get().type)) {
                            case TFun(values, _) if (values.length > 0): isFloatType(values[0].t);
                            case _: false;
                        };
                        final floatArg = isFloatType(args[0].t) && !isIntOrLongType(emittedType(args[0]));
                        return staticRef(c.get(), cf.get().name) + "(" + (takesFloat && floatArg ? intToFloatText(icArg) : icArg) + ")";
                    }
                    return null;
                }
                final field = cf.get();
                if (field.name == "_new") {
                    if (args.length == 0)
                        return abs.name;
                    var argText = expr(args[0]);
                    // Haxe unifies Int and Float; widen Int arguments to Float
                    // when the value type's representation is Float.
                    if ((isIntOrLongType(args[0].t) || isIntOrLongType(emittedType(args[0]))) && ValueTypeSupport.isFloatRepresentation(abs))
                        argText = intToFloatText(argText);
                    return abs.name + "(" + argText + ")";
                }
                final op = ValueTypeSupport.operatorOf(abs, field);
                if (op != null) {
                    return switch (op) {
                        case Binary(_): args.length >= 2 ? expr(args[0]) + " " + opStrForValue(op) + " " + expr(args[1]) : abs.name;
                        case Unary(_): args.length > 0 ? "-" + expr(args[0]) : abs.name;
                    };
                }
                if (ValueTypeSupport.hasReceiver(field) && args.length > 0) {
                    final tail = renderCallArgs(args.slice(1), paramsForCall(fn)).join(", ");
                    return expr(args[0]) + "." + kotlinMethodName(field.name) + "(" + tail + ")";
                }
                return abs.name + "." + field.name + "(" + renderCallArgs(args, paramsForCall(fn)).join(", ") + ")";
            case TField(subj, FInstance(_, _, cf)) | TField(subj, FAnon(cf)):
                final abs = ValueTypeSupport.markedAbstractOfType(subj.t);
                if (abs == null)
                    return null;
                return expr(subj) + "." + kotlinMethodName(cf.get().name) + "(" + renderCallArgs(args, paramsForCall(fn)).join(", ") + ")";
            case _:
        }
        return null;
    }

    function opStrForValue(op:ValueTypeOperator):String {
        return switch (op) {
            case Binary(binary): opStr(binary);
            case Unary(_): "-";
        };
    }

    /**
        Call shapes that render their argument text themselves (so they must
        not let localCallArgs register proofs for discarded renderings). The
        fromCharCode template appends its own `!!` for unproven nullable
        arguments and registers the proof, matching renderCallArgs.
    **/
    function selfRenderedCallText(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        switch (fn.expr) {
            case TField(subj, FInstance(owner, _, cf))
                if (owner.get().pack.length == 0 && owner.get().name == "Array"
                    && (cf.get().name == "indexOf" || cf.get().name == "lastIndexOf") && args.length >= 1):
                // The platform list type carries the element-only indexOf and
                // lastIndexOf, so both array searches render here, and the
                // synthesized null the haxe typer passes for an omitted
                // ?fromIndex never reaches the call. Rendering the element
                // argument here keeps localCallArgs from registering a proof
                // for a discarded rendering. (ArrayIndexSearch)
                return arrayIndexSearchText(subj, cf.get().name, args, fn, owner.get());
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "alloc" && args.length == 1):
                return "ByteArray(" + expr(args[0]) + ")";
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "ofString" && args.length == 1):
                return expr(args[0]) + ".encodeToByteArray()";
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "concat" && args.length == 2):
                return expr(args[0]) + " + " + expr(args[1]);
            case TField(_, FStatic(c, cf)) if (c.get().pack.length == 0 && c.get().name == "String" && cf.get().name == "fromCharCode" && args.length == 1):
                final code = expr(args[0]);
                final assertNeeded = isNullType(args[0].t) && !valueProven(args[0]);
                if (assertNeeded)
                    addProofExpr(args[0]);
                final unwrapped = KotlinCoerce.coerce(
                    lowerTextPresence("(" + code + ")", assertNeeded ? MaybeAbsent : Present, args[0].pos),
                    argumentDest("value", false));
                // Haxe's fromCharCode takes a scalar; a supplementary scalar
                // encodes as its surrogate pair. Kotlin's Char is one UTF-16
                // unit, so the pair splits through pure Kotlin arithmetic
                // (codePointFromText), with java.lang.Character.toChars left out.
                // A BMP value (surrogate range included) keeps the
                // single-char form the existing callers rely on.
                // (FromCharCodeScalar) (RedundantToStringFold)
                return codePointFromText(unwrapped);
            case _:
                return null;
        }
    }

    /**
        A Haxe `Array` index search. The platform list type carries the
        element-only `indexOf` and `lastIndexOf`, so the element-only shape
        renders as a plain platform call. A start index has no platform
        overload: an `indexOf` scan starts at `from` and runs towards the
        end, and a `lastIndexOf` scan starts at `from` and runs towards
        index 0, so each shape searches the sublist its start index bounds
        and the `indexOf` result is offset back into the receiver's own
        numbering.
        Haxe array search clamps the start index before the sublist exists: a
        negative `from` counts from the end, an index at or past the end
        searches the whole array forwards (or reports a miss) and one before
        the start reports a miss, which keeps the sublist bounds valid.
        (ArrayIndexSearch)
    **/
    function arrayIndexSearchText(subj:TypedExpr, name:String, args:Array<TypedExpr>, fn:TypedExpr, owner:ClassType):String {
        final subjText = expr(subj);
        final access = nullableAccess(subj);
        final elementText = renderCallArgs([args[0]], paramsForCall(fn), owner, name)[0];
        final fromOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
            case TConst(TNull): true;
            case _: false;
        };
        if (fromOmitted)
            return subjText + access + name + "(" + elementText + ")";
        final steps = "val _n = _a.size"
            + "; val _x = "
            + elementText
            + "; val _from = "
            + expr(args[1]);
        final body = if (name == "indexOf")
            steps
            + "; val _start = if (_from < 0) maxOf(_n + _from, 0) else _from"
            + "; if (_start >= _n) -1 else { val _i = _a.subList(_start, _n).indexOf(_x); if (_i < 0) -1 else _i + _start }"
        else
            steps
            + "; val _start = if (_from < 0) _n + _from else if (_from >= _n) _n - 1 else _from"
            + "; if (_start < 0) -1 else _a.subList(0, _start + 1).lastIndexOf(_x)";
        if (access == ".")
            return "run { val _a = " + subjText + "; " + body + " }";
        return subjText + access + "let { _a -> " + body + " }";
    }

    /**
        The trailing `, from` of a Haxe `String.indexOf` / `lastIndexOf` call,
        or the empty text when the caller supplied no start index. The haxe
        typer passes a synthesized null for an omitted `?startIndex`, which
        must not reach the platform call: the one-argument overload is the
        search from the start, and rendering the null would not type-check.
        (StringSearchFromIndex)
    **/
    function optionalStartIndexArg(args:Array<TypedExpr>):String {
        if (args.length < 2)
            return "";
        return switch (stripWrap(args[1]).expr) {
            case TConst(TNull): "";
            case _: ", " + expr(args[1]);
        }
    }

    /** A StringTools receiver argument renders with a null extraction when
        its Haxe type is nullable, mirroring renderCallArgs. */
    function nullableFirstArg(a:TypedExpr):String {
        final rendered = expr(a);
        final nullable = isNullType(a.t) && !valueProven(a);
        if (nullable)
            addProofExpr(a);
        return KotlinCoerce.coerce(
            lowerTextPresence(rendered, nullable ? MaybeAbsent : Present, a.pos),
            argumentDest("value", false));
    }

    function call(fn:TypedExpr, args:Array<TypedExpr>):String {
        final int64CallText = int64Call(fn, args);
        if (int64CallText != null)
            return int64CallText;
        final wrapperCall = valueTypeCall(fn, args);
        if (wrapperCall != null)
            return wrapperCall;
        switch (fn.expr) {
            case TField(_, FStatic(c, cf)) if (c.get().module == "Std" && cf.get().name == "string" && args.length == 1):
                return stdString(args[0], false);
            case TField(_, FStatic(c, cf)) if (c.get().module == "Std" && cf.get().name == "isOfType" && args.length == 2):
                return stdIsOfType(args);
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "get_message" && args.length == 0):
                final folded = foldedExceptionMessage(subj);
                if (folded != null) {
                    return folded;
                }
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "get_previous" && args.length == 0):
                final folded = foldedExceptionPrevious(subj);
                if (folded != null) {
                    return folded;
                }
            case TField(subj, FStatic(c, cf)):
                final cls = c.get();
                final name = cf.get().name;
                if (cls.pack.length == 0 && cls.name == "StringTools" && name == "hex") {
                    return stringToolsHex(args);
                }
                if (cls.pack.length == 0 && cls.name == "StringTools" && name == "trim" && args.length == 1) {
                    return nullableFirstArg(args[0]) + ".trim()";
                }
                if (cls.pack.length == 0
                    && cls.name == "StringTools"
                    && (name == "startsWith" || name == "endsWith")
                    && args.length == 2) {
                    // nullableFirstArg only appends "!!" for a null-typed
                    // argument; a non-null-typed argument can still render
                    // nullable (e.g. a field read off a nullable receiver), so
                    // choose the separator from the argument's nullability.
                    final firstArg = args[0];
                    final nullable = (isNullType(firstArg.t) && !receiverProven(firstArg))
                        || (nullableChainHop(firstArg) && !receiverProven(firstArg));
                    return expr(firstArg) + (nullable ? "?." : ".") + name + "(" + expr(args[1]) + ")";
                }
                if (cls.pack.length == 0 && cls.name == "Lambda" && name == "has" && args.length == 2) {
                    return expr(args[0]) + ".contains(" + expr(args[1]) + ")";
                }
                if (cls.module == "Math" && name == "isNaN")
                    return "(" + kotlinMathFloatArg(args[0]) + ").isNaN()";
                if (cls.module == "Math" && name == "isFinite")
                    return "(" + kotlinMathFloatArg(args[0]) + ").isFinite()";
                if (cls.module == "Math" && name == "pow" && args.length == 2) {
                    imports.require("kotlin.math.pow");
                    return "(" + kotlinMathFloatArg(args[0]) + ").pow(" + kotlinMathFloatArg(args[1]) + ")";
                }
                if (cls.module == "Math" && name == "sqrt")
                    return "kotlin.math.sqrt(" + kotlinMathFloatArg(args[0]) + ")";
                if (cls.module == "Math" && (name == "floor" || name == "ceil" || name == "round")) {
                    // Haxe types floor, ceil, and round as Int. floor and
                    // ceil convert through kotlin.math (Float and Double
                    // overloads). round keeps the half-up tie rule that the
                    // TypeScript target's Math.round uses; kotlin.math.round
                    // rounds ties to even, so the lowering spells the rule out
                    // as floor(x + 0.5) and matches java.lang.Math.round
                    // (float: (int) floor(f + 0.5f); double: (long) floor(d +
                    // 0.5) narrowed to Int). Every call stays inside
                    // kotlin.math, whose functions exist on every Kotlin
                    // platform, so the shipped tree is not JVM-only.
                    final mathRetFloat = switch (Context.follow(fn.t)) {
                        case TFun(_, ret): isFloatType(ret);
                        case _: false;
                    };
                    if (name == "round") {
                        final arg = "(" + kotlinMathFloatArg(args[0]) + ")";
                        if (mathRetFloat) {
                            return FloatPrecision.isF32()
                                ? "kotlin.math.floor(" + arg + " + 0.5f)"
                                : "kotlin.math.floor(" + arg + " + 0.5)";
                        }
                        return FloatPrecision.isF32()
                            ? "(kotlin.math.floor(" + arg + " + 0.5f)).toInt()"
                            : "(kotlin.math.floor(" + arg + " + 0.5)).toLong().toInt()";
                    }
                    final call = "kotlin.math." + name + "(" + kotlinMathFloatArg(args[0]) + ")";
                    return mathRetFloat ? call : "(" + call + ").toInt()";
                }
                if (cls.module == "Std" && (name == "parseFloat" || name == "parseInt") && args.length == 1) {
                    final s = expr(args[0]);
                    final real = FloatPrecision.isF32() ? "Float" : "Double";
                    final nan = FloatPrecision.isF32() ? "Float.NaN" : "Double.NaN";
                    if (name == "parseFloat")
                        return "run { val s = "
                            + s
                            +
                            "; val t = s.trim(' ', '\\t', '\\n', '\\r', '\\u000B', '\\u000C'); var i = 0; if (i < t.length && (t[i] == '+' || t[i] == '-')) i++; val before = i; while (i < t.length && t[i] in '0'..'9') i++; val hasBefore = i > before; var hasAfter = false; if (i < t.length && t[i] == '.') { i++; val start = i; while (i < t.length && t[i] in '0'..'9') i++; hasAfter = i > start } else if (!hasBefore) return@run "
                            + nan
                            + "; if (!hasBefore && !hasAfter) return@run "
                            + nan
                            +
                            "; if (i < t.length && (t[i] == 'e' || t[i] == 'E')) { i++; if (i < t.length && (t[i] == '+' || t[i] == '-')) i++; val start = i; while (i < t.length && t[i] in '0'..'9') i++; if (i == start) return@run "
                            + nan
                            + " }; if (i != t.length) "
                            + nan
                            + " else t."
                            + (FloatPrecision.isF32() ? "toFloatOrNull() ?: Float.NaN" : "toDoubleOrNull() ?: Double.NaN")
                            + " }";
                    return "run { val s = "
                        + s
                        +
                        "; val t = s.trim(' ', '\\t', '\\n', '\\r', '\\u000B', '\\u000C'); val neg = t.startsWith(\"-\"); val sign = if (neg || t.startsWith(\"+\")) 1 else 0; val hex = t.startsWith(\"0x\", sign) || t.startsWith(\"0X\", sign); val d = if (hex) t.substring(sign + 2) else t.substring(sign); if (!hex) { var i = sign; val start = i; while (i < t.length && t[i] in '0'..'9') i++; if (i != t.length || i == start) null else t.toIntOrNull() } else { var i = 0; while (i < d.length && d[i] in '0'..'9' || i < d.length && d[i] in 'a'..'f' || i < d.length && d[i] in 'A'..'F') i++; if (i != d.length || d.isEmpty()) null else { val n = d.toLongOrNull(16); if (n == null) null else { val v = if (neg) -n else n; if (v >= -2147483648L && v <= 2147483647L) v.toInt() else null } } } }";
                }
                final markedField = findStaticField(cls, name);
                if (markedField != null && StaticFunctionMarkers.isMarked(markedField)) {
                    final nativeName = staticRef(cls, name);
                    final rendered = renderCallArgs(args, paramsForCall(fn), cls, name);
                    if (StaticFunctionMarkers.isExtension(markedField)) {
                        return rendered[0] + "." + nativeName + "(" + rendered.slice(1).join(", ") + ")";
                    }
                    return nativeName + "(" + rendered.join(", ") + ")";
                }
                if (cls.module == "std.UStringPlatform") {
                    // Cursor primitives of the resident UString walk, inlined
                    // per call: a cursor is a UTF-16 unit index here, so end
                    // is the unit length and codeAt combines surrogate pairs
                    // with pure Kotlin arithmetic, keeping the resident on
                    // every Kotlin backend. Business code never reaches
                    // these; it calls std.UString.
                    switch (name) {
                        case "end":
                            return expr(args[0]) + ".length";
                        case "codeAt":
                            return codePointAtText(expr(args[0]), expr(args[1]));
                        case "advance":
                            return codePointAdvanceText(expr(args[0]), expr(args[1]));
                        case "substringBetween":
                            return expr(args[0]) + ".substring(" + expr(args[1]) + ", " + expr(args[2]) + ")";
                        case "fromCodePoint":
                            return codePointFromText(expr(args[0]));
                        case _:
                    }
                }
                if (cls.module == "std.Fs") {
                    return fsCall(name, args, fn);
                }
                if (cls.module == "std.Env") {
                    return envCall(name, args, fn);
                }
                if (cls.module == "std.Process" && name == "args") {
                    return processArgs(fn);
                }
                if (KotlinTestBinding.isTestPlatformExtern(cls.module)) {
                    // Host edges of the resident runtime.TestCore, inlined
                    // per call: raising is an AssertionError, the running
                    // test id lives in the Test host of this same package,
                    // and plain numbers render through toString. Marking the
                    // test extern shim used keeps that host emitted beside this
                    // resident. Business code never reaches these; it calls
                    // test extern.
                    if (!imports.selfResident) {
                        Context.error("test platform extern is a resident runtime primitive; business code calls test extern", fn.pos);
                    }
                    state.shimsUsed.set(RuntimeResidents.externsOf("runtime.TestCore")[0], true);
                    switch (name) {
                        case "raise":
                            return "throw AssertionError(" + expr(args[0]) + ")";
                        case "currentTestId":
                            return "Test.currentTestIdState()";
                        case "intToString":
                            return "(" + expr(args[0]) + ").toString()";
                        case "floatToString":
                            return "(" + expr(args[0]) + ").toString().replace(\"E\", \"e\").replace(\".0e\", \"e\")";
                        case _:
                    }
                }
                if ((cls.name == "Functional"
                    || cls.name == "__functional_shim"
                    || cls.module == "std.Functional"
                    || cls.pack.join(".") + "." + cls.name == "std.Functional")) {
                    final receiver = args[0];
                    if (name == "sortedBy") {
                        final lambda = args[1];
                        final func = unwrapLambda(lambda);
                        if (func != null && func.args.length == 1) {
                            final paramName = KotlinNameEscape.escape(func.args[0].v.name);
                            final keyExpr = expr(lambdaBody(func.expr));
                            return expr(receiver) + ".toMutableList().apply { sortBy { " + paramName + " -> " + keyExpr + " } }";
                        }
                    }
                    if (name == "sumOfFloat") {
                        final func = unwrapLambda(args[1]);
                        if (func != null && func.args.length == 1) {
                            final paramName = KotlinNameEscape.escape(func.args[0].v.name);
                            // The accumulator is binary64 on both
                            // configurations, so the selector widens to
                            // Double. A selector that already renders Double
                            // needs no conversion; an Int-rendered one and a
                            // binary32 Float both do. Widening only the
                            // Int-rendered selector left a Float selector
                            // bare, and kotlinc then chose between the Int and
                            // UInt sumOf overloads.
                            // (SumOfFloatWideningIdempotence)
                            final selectorBody = lambdaBody(func.expr);
                            final selectorText = expr(selectorBody);
                            final selectorRendersDouble = !FloatPrecision.isF32()
                                && isFloatType(emittedType(selectorBody));
                            final valueExpr = selectorRendersDouble
                                ? selectorText
                                : "(" + selectorText + ").toDouble()";
                            // The selector widens to Double, so the accumulator
                            // is binary64 on both configurations; the closing
                            // narrowing is the binary32 module real only
                            // (feature spec 23 ruling 2, the dispatch
                            // intToFloatText uses).
                            final narrow = FloatPrecision.isF32() ? ".toFloat()" : "";
                            return expr(receiver) + ".sumOf { " + paramName + " -> " + valueExpr + " }" + narrow;
                        }
                        return fail(fn, "sumOfFloat requires a one-argument lambda");
                    }
                    if (name == "forEach") {
                        return expr(receiver) + ".forEach(" + expr(args[1]) + ")";
                    }
                }
            case _:
        }
        final inlineMapCall = mapHasOwnPropertyCall(fn, args);
        if (inlineMapCall != null) {
            return inlineMapCall;
        }
        // Branches that render their own argument text must run before
        // localCallArgs: renderCallArgs registers a non-null proof for every
        // `!!` it appends, so a rendering whose text is then discarded would
        // leave a phantom proof that later emissions trust.
        final selfRendered = selfRenderedCallText(fn, args);
        if (selfRendered != null) {
            return selfRendered;
        }
        final renderedArgs = localCallArgs(fn, args);
        switch (fn.expr) {
            case TCast(inner, _):
                return call(inner, args);
            case TField(subj, FDynamic(name)) if ((name == "length" || name == "get_length") && isStringBuf(subj)):
                return expr(subj) + ".length";
            case TField(subj, FInstance(owner, _, cf)):
                final name = cf.get().name;
                if (name == "size" && args.length == 0 && isSortedTableOwner(owner.get())) {
                    return expr(subj) + ".size";
                }
                final methodOnNullableCast = switch (subj.expr) {
                    case TCast(inner, _) if (!cf.get().kind.match(FVar(_, _)) && isNullType(inner.t)
                        && !receiverProven(inner)): true;
                    case _: false;
                };
                if (methodOnNullableCast && args.length == 0)
                    return expr(subj) + "?." + KotlinNameEscape.escape(name) + "()";
                final getterProperty = getterOnlyProperty(owner.get(), name);
                if (getterProperty != null && args.length == 0)
                    return getterPropertyAccess(subj, getterProperty);
                if (isString(subj) || isNullStringReceiver(subj)) {
                    if (name == "toLowerCase")
                        return expr(subj) + nullableAccess(subj) + "lowercase()";
                    if (name == "toUpperCase")
                        return expr(subj) + nullableAccess(subj) + "uppercase()";
                }
                if (name == "toChar" && isNullType(subj.t))
                    return "(" + expr(subj) + ")!!.toChar()";
                if (isMapType(subj.t)) {
                    if (name == "exists" && args.length == 1)
                        return expr(subj) + ".containsKey(" + expr(args[0]) + ")";
                    if (name == "get" && args.length == 1)
                        return expr(subj) + "[" + expr(args[0]) + "]";
                    if (name == "set" && args.length == 2)
                        return expr(subj) + ".put(" + expr(args[0]) + ", " + expr(args[1]) + ")";
                    if (name == "remove" && args.length == 1)
                        return "(" + expr(subj) + ".remove(" + expr(args[0]) + ") != null)";
                    if (name == "clear" && args.length == 0)
                        return expr(subj) + ".clear()";
                }
                if (name == "toChar" && isNullType(subj.t))
                    return "(" + expr(subj) + ")!!.toChar()";
                if (isStringBuf(subj)) {
                    // stdlib/08: a Kotlin throw is an expression, so the
                    // checked operations stay expression-capable; the
                    // statement form below emits the flat check + op pair.
                    if (name == "add") {
                        return "if (" + stringBufAddFaultCond(subj, args[0]) + ") throw " + stringBufFaultConstructor(stringBufTailRead(subj)) + " else "
                            + expr(subj) + ".append(" + expr(args[0]) + ")";
                    }
                    if (name == "addChar") {
                        final uRaw = expr(args[0]);
                        final u = isNullType(args[0].t) ? "(" + uRaw + "!!)" : uRaw;
                        final unit = "if (" + stringBufTrailCond(u) + ") " + u + " else " + stringBufTailRead(subj);
                        final faultCond = "(" + stringBufTrailCond(u) + ") != (" + stringBufLeadCond(stringBufTailRead(subj)) + ")";
                        return "if (" + faultCond + ") throw " + stringBufFaultConstructor(unit) + " else " + expr(subj)
                            + ".append((" + u + ").toChar())";
                    }
                    if (name == "toString") {
                        return "if (" + stringBufDanglingCond(subj) + ") throw " + stringBufFaultConstructor(stringBufTailRead(subj)) + " else "
                            + expr(subj) + ".toString()";
                    }
                    if (name == "get_length" || name == "length") {
                        return expr(subj) + ".length";
                    }
                }
                if (name == "get" && isBytes(stripCast(subj))) {
                    return "(( " + expr(subj) + "[" + expr(args[0]) + "].toInt() and 0xFF ))";
                }
                if (name == "set" && args.length == 2 && isBytes(stripCast(subj))) {
                    return expr(subj) + "[" + expr(args[0]) + "] = " + expr(args[1]) + ".toByte()";
                }
                if (name == "blit" && args.length == 4 && isBytes(stripCast(subj))) {
                    return "(" + expr(args[1]) + ").copyInto(" + expr(subj) + ", " + expr(args[0]) + ", " + expr(args[2]) + ", " + expr(args[2]) + " + "
                        + expr(args[3]) + ")";
                }
                if (name == "fill" && args.length == 3 && isBytes(stripCast(subj))) {
                    return expr(subj)
                        + ".fill("
                        + expr(args[2])
                        + ".toByte(), "
                        + expr(args[0])
                        + ", "
                        + expr(args[0])
                        + " + "
                        + expr(args[1])
                        + ")";
                }
                if (name == "sub" && args.length == 2 && isBytes(stripCast(subj))) {
                    return expr(subj) + ".copyOfRange(" + expr(args[0]) + ", " + expr(args[0]) + " + " + expr(args[1]) + ")";
                }
                if (name == "getString" && args.length == 2 && isBytes(stripCast(subj))) {
                    return expr(subj) + ".copyOfRange(" + expr(args[0]) + ", " + expr(args[0]) + " + " + expr(args[1]) + ").decodeToString()";
                }
                if (name == "charAt" && isString(stripCast(subj))) {
                    return expr(subj) + "[" + expr(args[0]) + "].toString()";
                }
                if (name == "charCodeAt" && (isString(stripCast(subj)) || isNullStringReceiver(subj))) {
                    // stdlib/15: capture both operands once, then make the
                    // platform bounds check explicit so the result is Null<Int>.
                    // A receiver whose rendered value is nullable unwraps so
                    // the captured `_s` is a plain String; a non-null String
                    // needs no assertion. (CharCodeAtReceiverExtraction)
                    final charCodeNullable = presenceOf(subj) == MaybeAbsent;
                    final rendered = expr(subj);
#if (kotlin_fold_debug || kotlin_emit_origins)
                    if (charCodeNullable)
                        emissionTrace("CHARCODE", rendered, subj.pos);
#end
                    final receiver = KotlinCoerce.coerce(
                        lowerTextPresence(rendered, charCodeNullable ? MaybeAbsent : Present, subj.pos),
                        receiverDest("Method"));
                    return "run { val _s = "
                        + receiver
                        + "; val _i = "
                        + expr(args[0])
                        + "; if (_i >= 0 && _i < _s.length) _s[_i].code else null }";
                }
                if (name == "charCodeAt") {
                    // Fallback: treat charCodeAt on any receiver the same way
                    // when the type-checking didn't recognise a String type.
                    final charCodeNullable = presenceOf(subj) == MaybeAbsent;
                    final rendered = expr(subj);
                    final receiver = KotlinCoerce.coerce(
                        lowerTextPresence(rendered, charCodeNullable ? MaybeAbsent : Present, subj.pos),
                        receiverDest("Method"));
                    return "run { val _s = "
                        + receiver
                        + "; val _i = "
                        + expr(args[0])
                        + "; if (_i >= 0 && _i < _s.length) _s[_i].code else null }";
                }
                if (name == "indexOf" && isString(stripCast(subj)) && args.length >= 1) {
                    // Haxe's String.indexOf carries an optional start index
                    // and the platform overload has the same (sub, from)
                    // shape, so an explicit from belongs in the rendered
                    // call. Dropping it restarts the search at index 0,
                    // which matches an occurrence before from: a scan that
                    // resumes past an earlier block then reads that block's
                    // own delimiter.
                    // (StringSearchFromIndex)
                    return expr(subj) + ".indexOf(" + expr(args[0]) + optionalStartIndexArg(args) + ")";
                }
                if (name == "lastIndexOf" && isString(stripCast(subj)) && args.length >= 1) {
                    // Same (sub, from) shape as indexOf: the search runs
                    // backwards from from, so the argument is part of the
                    // call. (StringSearchFromIndex)
                    return expr(subj) + ".lastIndexOf(" + expr(args[0]) + optionalStartIndexArg(args) + ")";
                }
                if (name == "substring" && isString(stripCast(subj))) {
                    // The haxe typer passes a synthesized null for an
                    // omitted ?endIndex; the platform one-argument
                    // overload is the suffix call, so the null argument
                    // is omitted from the rendered call.
                    final endOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    if (endOmitted) {
                        return "run { val _s = "
                            + expr(subj)
                            + "; val _from = "
                            + expr(args[0])
                            + "; val _start = if (_from < 0) 0 else if (_from > _s.length) _s.length else _from; _s.substring(_start) }";
                    }
                    return "run { val _s = "
                        + expr(subj)
                        + "; val _from = "
                        + expr(args[0])
                        + "; val _to = "
                        + expr(args[1])
                        + "; val _start = if (_from < 0) 0 else if (_from > _s.length) _s.length else _from"
                        + "; val _end = if (_to < 0) 0 else if (_to > _s.length) _s.length else _to"
                        + "; if (_start > _end) _s.substring(_end, _start) else _s.substring(_start, _end) }";
                }
                if (name == "substr" && isString(stripCast(subj))) {
                    // The haxe typer passes a synthesized null for an
                    // omitted ?len; the native call is index-based, so
                    // the length converts to an end bound after the pos
                    // clamping, and a negative len yields the empty
                    // string like the JavaScript target.
                    final lenOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    if (lenOmitted) {
                        return "run { val _s = "
                            + expr(subj)
                            + "; val _pos = "
                            + expr(args[0])
                            + "; val _start = if (_pos < 0) maxOf(0, _s.length + _pos) else minOf(_pos, _s.length); _s.substring(_start) }";
                    }
                    return "run { val _s = "
                        + expr(subj)
                        + "; val _pos = "
                        + expr(args[0])
                        + "; val _len = "
                        + expr(args[1])
                        + "; val _start = if (_pos < 0) maxOf(0, _s.length + _pos) else minOf(_pos, _s.length)"
                        + "; if (_len < 0) \"\" else { val _end = minOf(_s.length, _start + _len); _s.substring(_start, _end) } }";
                }
                final arrayReceiver = switch (Context.follow(subj.t)) {
                    case TInst(c, _): c.get().name == "Array";
                    case _: false;
                };
                if (arrayReceiver) {
                    switch (name) {
                        case "push": return expr(subj) + nullableAccess(subj) + "add(" + renderedArgs + ")";
                        // No join case here. Context.follow unwraps Null on a
                        // reference array type, so a nullable array receiver
                        // reaches this branch. The general join handler below
                        // keeps the safe call for that receiver.
                        case "concat": return "(" + expr(subj) + " + " + renderedArgs + ").toMutableList()";
                        case "copy": return expr(subj) + ".toMutableList()";
                        case "pop": return "if (" + expr(subj) + ".isEmpty()) null else " + expr(subj) + ".removeAt(" + expr(subj) + ".lastIndex)";
                        case "shift": return "if (" + expr(subj) + ".isEmpty()) null else " + expr(subj) + ".removeAt(0)";
                        case "unshift": return expr(subj) + ".add(0, " + renderedArgs + ")";
                        // Haxe bounds the position before the list sees it: a
                        // negative position counts from the end of the list
                        // and stops at the first element, and a position past
                        // the end clamps to the length. MutableList.add throws
                        // IndexOutOfBoundsException on an index outside the
                        // list, so the position is clamped first.
                        // (ArrayInsertClamping)
                        case "insert": return "run { val _a = " + expr(subj) + "; val _n = _a.size; val _pos = " + expr(args[0])
                                + "; val _at = if (_pos < 0) maxOf(0, _n + _pos) else minOf(_pos, _n); _a.add(_at, " + expr(args[1]) + ") }";
                        case "splice":
                            // Haxe bounds the call before it removes anything:
                            // a negative length or a position past the length
                            // removes nothing and leaves the array alone, a
                            // negative position counts from the end and stops
                            // at the first element, and a length that reaches
                            // past the end removes only the tail. The platform
                            // subList throws on a bound outside the list, so
                            // the position is clamped into it, the count is
                            // trimmed to the elements that remain, and the two
                            // refused calls return an empty list of the same
                            // element type through an empty subList, which
                            // leaves the array unchanged. (ArraySpliceClamping)
                            return "run { val _a = "
                                + expr(subj)
                                + "; val _p0 = "
                                + expr(args[0])
                                + "; val _l = "
                                + expr(args[1])
                                + "; val _sz = _a.size"
                                + "; val _p = if (_p0 < 0) maxOf(_sz + _p0, 0) else _p0"
                                + "; if (_l < 0 || _p0 > _sz) _a.subList(0, 0).toMutableList()"
                                + " else { val _c = minOf(_l, _sz - _p)"
                                + "; val _r = _a.subList(_p, _p + _c).toMutableList(); _a.subList(_p, _p + _c).clear(); _r } }";
                        case "get_length" | "length": return expr(subj) + ".size";
                        case _:
                    }
                }
                if (name == "push") {
                    return expr(subj) + nullableAccess(subj) + "add(" + renderedArgs + ")";
                }
                if (name == "join") {
                    // The receiver may render nullable (e.g. a Map.get result);
                    // emit safe call when it is nullable.
                    return expr(subj) + (presenceOf(subj) == MaybeAbsent ? "?." : ".") + "joinToString(" + renderedArgs + ")";
                }
                if ((args.length == 1 || args.length == 2) && name == "slice" && owner.get().pack.length == 0
                    && owner.get().name == "Array") {
                    // The haxe slice bounds are end-exclusive, so the
                    // platform range overload receives the half-open
                    // interval, like the Swift and Dart lowerings. Haxe
                    // bounds that interval at both ends before it copies: a
                    // negative bound counts from the end of the array, a
                    // bound past the end clamps to the length, and an end
                    // that reaches the start or passes it yields the empty
                    // array. The platform slice throws when the interval
                    // reaches past the list, so both bounds are clamped here
                    // and the interval stays inside it. (ArraySliceClamping)
                    final subjText = expr(subj);
                    final access = nullableAccess(subj);
                    final omittedEnd = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    var steps = "val _n = _a.size"
                        + "; val _from = "
                        + expr(args[0])
                        + "; val _start = if (_from < 0) maxOf(0, _n + _from) else minOf(_from, _n)";
                    if (omittedEnd) {
                        steps += "; val _stop = _n";
                    } else {
                        steps += "; val _to = "
                            + expr(args[1])
                            + "; val _end = if (_to < 0) maxOf(0, _n + _to) else minOf(_to, _n)"
                            + "; val _stop = if (_end < _start) _start else _end";
                    }
                    final body = steps + "; _a.slice(_start until _stop)";
                    if (access == ".")
                        return "run { val _a = " + subjText + "; " + body + " }";
                    return subjText + access + "let { _a -> " + body + " }";
                }
                if (name == "split" && mutableArrayAccess && isString(stripCast(subj))) {
                    // Haxe string split gives an empty delimiter one
                    // element per UTF-16 code unit, which is what the
                    // JavaScript target produces; the platform split seeds a
                    // leading and a trailing empty string around the units
                    // instead, so that separator lowers to the unit slice.
                    if (isEmptyDelimiterSplit(name, args))
                        return expr(subj) + ".chunked(1).toMutableList()";
                    return expr(subj) + ".split(" + renderedArgs + ").toMutableList()";
                }
                // A string receiver outside a mutable array binding takes the
                // general path below, which keeps one UTF-16 unit per item for
                // the empty delimiter.
                if (name == "split" && isString(stripCast(subj)) && isEmptyDelimiterSplit(name, args))
                    return expr(subj) + nullableAccess(subj) + "chunked(1).toMutableList()";
                if (name == "split" && isString(stripCast(subj)))
                    return expr(subj) + nullableAccess(subj) + "split(" + renderedArgs + ").toMutableList()";
                // Kotlin resolves toString on a nullable receiver through the
                // null-safe Any?.toString() extension in every compilation, so
                // a call the guards already prove present reads through a
                // plain dot: the same text, with no assertion to warn about,
                // and no smart cast for the declaring-class clause to block.
                // (AnyMemberNullSafeCall)
                if (name == "toString" && receiverProven(subj))
                    return expr(subj) + "." + name + "(" + renderedArgs + ")";
                return expr(subj) + nullableAccess(subj) + name + "(" + renderedArgs + ")";
            case TField(_, FStatic(c, cf)):
                final cls = c.get();
                final name = cf.get().name;
                if (cls.pack.join(".") == "std" && cls.name == "Process" && name == "exit") {
                    imports.require("kotlin.system.exitProcess");
                }
                if (KotlinTestBinding.isTestExtern(cls)) {
                    if (name == "equals") {
                        final expectedArg = args[0];
                        final actualArg = args[1];
                        final msgArg = args.length > 2 ? expr(args[2]) : null;
                        final renderedTestArgs = [for (a in args) expr(a)];
                        if (isScalarType(expectedArg.t)) {
                            final runtimePackage = RuntimeConfig.requireImportName("module test extern");
                            state.shimsUsed.set(RuntimeResidents.externsOf("runtime.TestCore")[0], true);
                            imports.require(runtimePackage + ".test.Test");
                            return "Test.equals(" + renderedTestArgs.join(", ") + ")";
                        } else {
                            recordAggregateType(expectedArg.t);
                            imports.require("tests.TestHelper");
                            return "TestHelper.assertEquals(" + renderedTestArgs.join(", ") + ")";
                        }
                    }
                }
                if (cls.pack.length == 0 && cls.name == "Math" && name == "isNaN") {
                    return "(" + kotlinMathFloatArg(args[0]) + ").isNaN()";
                }
                if (cls.pack.length == 0 && cls.name == "Math" && name == "isFinite") {
                    return "(" + kotlinMathFloatArg(args[0]) + ").isFinite()";
                }
                if (cls.pack.length == 0 && cls.name == "Std" && name == "int") {
                    // toInt on an Int expression is the identity; the
                    // Kotlin compiler reports the call as redundant.
                    if (isIntType(args[0].t)) {
                        return expr(args[0]);
                    }
                    // Haxe types Int/Int division as Float and Kotlin
                    // truncates the same operands, so this conversion emits
                    // the division itself: the widening the quotient takes
                    // elsewhere (IntDivisionFloatQuotient) would leave a
                    // Float where the conversion promises Int.
                    final intDivision = intDivisionText(args[0]);
                    if (intDivision != null) {
                        return intDivision;
                    }
                    return "(" + expr(args[0]) + ").toInt()";
                }
                if (cls.pack.join(".") == "std" && cls.name == "SortedMap" && name == "builder") {
                    final kType = switch (fn.t) {
                        case TFun(_, TInst(_, params)) if (params.length > 0): params[0];
                        case _: null;
                    };
                    final vType = switch (fn.t) {
                        case TFun(_, TInst(_, params)) if (params.length > 1): params[1];
                        case _: null;
                    };
                    return "SortedTable.mapBuilder<" + types.of(kType) + ", " + types.of(vType) + ">(" + sortedComparator("std.SortedMap", kType, fn.pos) + ")";
                }
                if (cls.module == "runtime.SortedTable" && name == "mapBuilder") {
                    final kType = switch (fn.t) {
                        case TFun(_, TInst(_, params)) if (params.length > 0): params[0];
                        case _: null;
                    };
                    final vType = switch (fn.t) {
                        case TFun(_, TInst(_, params)) if (params.length > 1): params[1];
                        case _: null;
                    };
                    return "SortedTable.mapBuilder<" + types.of(kType) + ", " + types.of(vType) + ">(" + sortedComparator("std.SortedMap", kType, fn.pos) + ")";
                }
                if (cls.pack.join(".") == "std" && cls.name == "SortedSet" && name == "builder") {
                    final kType = switch (fn.t) {
                        case TFun(_, TInst(_, params)) if (params.length > 0): params[0];
                        case _: null;
                    };
                    return "SortedTable.setBuilder<" + types.of(kType) + ">(" + sortedComparator("std.SortedSet", kType, fn.pos) + ")";
                }
                return staticRef(cls, name) + "(" + renderedArgs + ")";
            case TField(subj, FEnum(e, ef)):
                final en = e.get();
                if (KotlinType.isStdResultEnum(en)) {
                    imports.requireBoringResult();
                    return "BoringResult." + ef.name + "(" + renderedArgs + ")";
                }
                final owner = state.payloadEnumOwners.get(en.module);
                if (owner != null) {
                    imports.requireType(en.pack.concat([owner]).join("."), owner);
                    return owner + "." + ef.name + "(" + renderedArgs + ")";
                }
                imports.requireType(en.module, en.name);
                return isValueEnum(en) ? en.name + "." + ef.name : en.name + "." + ef.name + "(" + renderedArgs + ")";
            case TConst(TSuper):
                return "super(" + renderedArgs + ")";
            case _:
                return expr(fn) + "(" + renderedArgs + ")";
        }
    }

    function renderCallArgs(args:Array<TypedExpr>, params:Array<Type>, owner:Null<ClassType> = null, fieldName:Null<String> = null, allowNullable:Bool = false):Array<String> {
        if (owner == null || fieldName == null)
            return [for (i in 0...args.length) renderCallArg(args[i], i, params, owner, fieldName, allowNullable)];
        final rendered = [for (i in 0...args.length) renderCallArg(args[i], i, params, owner, fieldName, allowNullable)];
        final substitutions = callParameterSubstitutions(args, rendered, params, owner, fieldName);
        if (substitutions == null)
            return rendered;
        final savedCallParameters = callParameterValues;
        callParameterValues = substitutions;
        final withDefaults = [for (i in 0...args.length) renderCallArg(args[i], i, params, owner, fieldName, allowNullable)];
        callParameterValues = savedCallParameters;
        return withDefaults;
    }

    /**
        Rendered call-site text per callee parameter name, or null when the call
        needs no substitution. A registered coalescing default that reads an
        earlier parameter is written for the callee body, where that parameter
        is a local binding; the call site has no such binding, so the default
        text resolves each read against the parameter's declared default or
        against the argument this call passes for it. Without the map the
        call-site materialization of such a default would emit a bare parameter
        name, an unresolved reference at the call site. (OmittedDefaultReads)
     **/
    function callParameterSubstitutions(args:Array<TypedExpr>, rendered:Array<String>, params:Array<Type>, owner:ClassType, fieldName:String):Null<Map<String, String>> {
        var readsParameter = false;
        for (i in 0...args.length)
            if (registeredDefaultReadsParameter(owner, fieldName, i)) {
                readsParameter = true;
                break;
            }
        if (!readsParameter)
            return null;
        final formalNames = declaredCallParameterNames(owner, fieldName);
        final map:Map<String, String> = [];
        for (i in 0...rendered.length) {
            final name = i < formalNames.length ? formalNames[i] : null;
            if (name != null && !map.exists(name))
                map.set(name, rendered[i]);
        }
        for (i in 0...formalNames.length) {
            final name = formalNames[i];
            if (map.exists(name))
                continue;
            final resolved = resolvedOmittedParameterText(owner, fieldName, i, map, i < params.length ? params[i] : null);
            if (resolved == null)
                return null;
            map.set(name, resolved);
        }
        return map;
    }

    /** The declared parameter names a call into one field binds, in order. */
    function declaredCallParameterNames(owner:ClassType, fieldName:String):Array<String> {
        if (fieldName == "new") {
            if (owner.constructor == null)
                return [];
            return switch (Context.follow(owner.constructor.get().type)) {
                case TFun(values, _): [for (v in values) v.name];
                case _: [];
            };
        }
        for (f in owner.fields.get())
            if (f.name == fieldName)
                return switch (Context.follow(f.type)) {
                    case TFun(values, _): [for (v in values) v.name];
                    case _: [];
                };
        for (f in owner.statics.get())
            if (f.name == fieldName)
                return switch (Context.follow(f.type)) {
                    case TFun(values, _): [for (v in values) v.name];
                    case _: [];
                };
        if (owner.superClass != null) {
            final inherited = declaredCallParameterNames(owner.superClass.t.get(), fieldName);
            if (inherited.length > 0)
                return inherited;
        }
        for (iface in owner.interfaces) {
            final declared = declaredCallParameterNames(iface.t.get(), fieldName);
            if (declared.length > 0)
                return declared;
        }
        return [];
    }

    /** True when the registered default at one argument position reads a parameter of its own function. */
    function registeredDefaultReadsParameter(owner:ClassType, fieldName:String, i:Int):Bool {
        return DefaultArgExpander.coalescingDefaultReadsParameter(owner, fieldName, i);
    }

    /**
        The call-site text for a parameter this call does not pass. A nullable
        rendered parameter accepts the null literal; a parameter whose
        registered default is itself renderable at the call site contributes
        that default, which preserves the callee's own resolution order when a
        later default reads it.
     **/
    function resolvedOmittedParameterText(owner:ClassType, fieldName:String, i:Int, substitutions:Map<String, String>,
            paramType:Null<Type>):Null<String> {
        if (paramType == null)
            return null;
        // The declaration is the authority on the rendered parameter type: a
        // registered default drops the Null wrapper unless the default value
        // itself can be null. The call resolves against that same type, so the
        // null literal is passed only where the parameter accepts it.
        final declaredTypes = KotlinDecl.emittedParameterTypes(owner, fieldName);
        final declaredType = i < declaredTypes.length ? declaredTypes[i] : paramType;
        if (isNullType(declaredType))
            return "null";
        final coalescing = DefaultArgExpander.coalescingDefaultValueAt(owner, fieldName, i);
        if (coalescing == null)
            return null;
        if (DefaultArgExpander.coalescingDefaultReadsParameter(owner, fieldName, i))
            return null;
        final saved = callParameterValues;
        callParameterValues = substitutions;
        final text = defaultArgText(coalescing, paramType);
        callParameterValues = saved;
        return text;
    }

    function renderCallArg(a:TypedExpr, i:Int, params:Array<Type>, owner:Null<ClassType>, fieldName:Null<String>, allowNullable:Bool = false):String {
        final expected = i < params.length ? params[i] : null;
        final expectedResultParams = expected != null ? KotlinType.stdResultParams(expected) : null;
        final actualResultParams = KotlinType.stdResultParams(a.t);
        final resultParams = actualResultParams != null ? actualResultParams : expectedResultParams;
        if (resultParams != null && isDirectResultCall(a)) {
            return renderCapturedResult(a, resultParams);
        }
        final registered = owner != null && fieldName != null ? DefaultArgExpander.defaultAt(owner, fieldName, i) : null;
        final wasFunctionTypeExpected = functionTypeExpected;
        functionTypeExpected = PolicyQueries.isFunctionType(expected);
        final text = expr(a);
        functionTypeExpected = wasFunctionTypeExpected;
        if (registered != null && expected != null && isNullLiteral(a)) {
            return defaultArgText(registered, expected);
        } else if (isNullLiteral(a)) {
            // Null is a value at nullable assertion and sentinel boundaries;
            // do not turn it into a non-null argument failure expression.
            return text;
        } else if (!allowNullable && registered != null && expected != null && requiresNonNullCallArgument(a, text)) {
            // A rendered if-expression whose arms both render non-null is
            // already non-null, so the wrapping elvis would always read the
            // left side. A ternary over a nullable read keeps its nullable
            // Kotlin type however present the presence model reads the read,
            // so it still needs the elvis. (IfExpressionCoversNull)
            if (nullCoveringTernary(a))
                return text;
            // A null default is an identity: `x ?: null` equals x for
            // every value, so the wrap only warns. (NullDefaultIdentityFold)
            if (StringTools.trim(defaultArgText(registered, expected)) == "null")
                return text;
            return "(" + text + " ?: " + defaultArgText(registered, expected) + ")";
        } else if (!allowNullable && expected != null && !isNullType(expected) && requiresNonNullCallArgument(a, text)) {
            if (!isNullInitialized(a))
                addProofExpr(a);
            if (valueProven(a)) {
#if (kotlin_fold_debug || kotlin_emit_origins)
                emissionTrace("ARG_ASSERT", text, a.pos);
#end
                return KotlinCoerce.coerce(lowerTextPresence(text, MaybeAbsent, a.pos), argumentDest("value", false));
            }
            else {
#if (kotlin_fold_debug || kotlin_emit_origins)
                emissionTrace("ARG_ELVIS", text, a.pos);
#end
                return hardenAppend(text, " ?: throw IllegalArgumentException(\"argument is null\")");
            }
        } else if (isIntOrLongType(emittedType(a)) && isFloatExpectedType(expected)) {
            // (WideningIdempotence) a Float-rendered binop needs no second
            // conversion at the argument boundary.
            return floatRenderedBinops.exists(Std.string(a.pos)) ? text : intToFloatText(text);
        } else return text;
    }

    /**
        Constructor-call argument renderer. Identical to renderCallArgs except
        that a coalescing default which reads an earlier constructor parameter
        (e.g. `locale = if (kind == Bopomofo) "zh-TW" else null`) resolves the
        read against the argument actually passed for that parameter. The bare
        parameter name is out of scope at the call site.
     */
    function renderConstructorArgs(cls:ClassType, applied:Array<Type>, args:Array<TypedExpr>):Array<String> {
        // The constructor signature names the class type parameters; the
        // constructed type's arguments say whether a parameter accepts null.
        // (GenericReceiverParamNullability)
        final params = classAppliedParams(constructorParams(cls), cls, applied);
        return [
            for (i in 0...args.length) {
                final a = args[i];
                final expected = i < params.length ? params[i] : null;
                final registered = DefaultArgExpander.defaultAt(cls, "new", i);
                final wasFunctionTypeExpected = functionTypeExpected;
                functionTypeExpected = PolicyQueries.isFunctionType(expected);
                final text = expr(a);
                functionTypeExpected = wasFunctionTypeExpected;
                if (registered != null && expected != null && isNullLiteral(a)) {
                    constructorDefaultText(registered, expected, cls, args);
                } else if (isNullLiteral(a)) {
                    // Preserve literal null for nullable parameter types and
                    // equality/assertion expected values.
                    text;
                } else if (registered != null && expected != null && requiresNonNullCallArgument(a, text)) {
                    if (nullCoveringTernary(a))
                        text;
                    else if (StringTools.trim(constructorDefaultText(registered, expected, cls, args)) == "null")
                        // A null default is an identity. (NullDefaultIdentityFold)
                        text;
                    else
                        "(" + text + " ?: " + constructorDefaultText(registered, expected, cls, args) + ")";
                } else if (expected != null && !isNullType(expected) && requiresNonNullCallArgument(a, text)) {
                    if (!isNullInitialized(a))
                        addProofExpr(a);
                    if (valueProven(a)) {
#if (kotlin_fold_debug || kotlin_emit_origins)
                        emissionTrace("CTOR_ASSERT", text, a.pos);
#end
                        KotlinCoerce.coerce(lowerTextPresence(text, MaybeAbsent, a.pos), argumentDest("value", false));
                    }
                    else {
#if (kotlin_fold_debug || kotlin_emit_origins)
                        emissionTrace("CTOR_ELVIS", text, a.pos);
#end
                        hardenAppend(text, " ?: throw IllegalArgumentException(\"argument is null\")");
                    }
                } else if (isIntOrLongType(emittedType(a)) && isFloatExpectedType(expected)) {
                    floatRenderedBinops.exists(Std.string(a.pos)) ? text : intToFloatText(text);
                } else text;
            }
        ];
    }

    /**
        Whether a call argument renders as nullable at a Kotlin non-null
        parameter boundary. This covers both explicit Null<T> values and
        non-null Haxe expressions widened by Kotlin safe-call rendering.
        Enum reflection lowerings whose Haxe AST does not retain the nullable
        receiver edge are handled by presenceOf's QName-marker branch.
    **/
    function requiresNonNullCallArgument(e:TypedExpr, rendered:String):Bool {
        // A proven value, or a value the enclosing guards already proved,
        // needs no second extraction: Kotlin smart-casts those proofs, so
        // the added assertion or elvis would warn as redundant. Only a
        // val-like local smart-casts: a mutable property or a
        // closure-shared binding keeps its extraction. (NonNullArgumentExtraction)
        if (isNullLiteral(e))
            return false;
        // Only a val-like local and a final property smart-cast in Kotlin: a
        // mutable property or a reassigned binding keeps its extraction even
        // when the program's control flow proves the value present. Asking the
        // same predicate the read path asks keeps one source for this
        // judgement, so no second, narrower copy lives here.
        // (NonNullArgumentExtraction)
        final smartCastable = smartCastableSubject(e);
        final proven = valueProvenNonNull(e) || valueProven(e);
        if (smartCastable && proven)
            return false;
        // An assignment of a non-null value smart-casts the local for the
        // statements that follow even when the body rebinds it elsewhere, so
        // the argument needs no second extraction. The record is write-retired
        // and scope-snapshotted, and a local a capturing closure can mutate is
        // excluded because Kotlin refuses that smart cast.
        // (AssignedNonNullPromotion)
        final assignedProof = switch (stripWrap(e).expr) {
            case TLocal(v): assignedNonNullLocals.exists(v.id) && !closureWritesLocal(v.id);
            case _: false;
        };
        if (assignedProof)
            return false;
        // A local read the source facts prove present at this exact
        // occurrence is already smart-cast by Kotlin, so the argument needs no
        // extraction even when its declaration is null-initialized or the body
        // rebinds it elsewhere. A local a capturing closure can write is
        // excluded because Kotlin refuses that smart cast.
        // (SourcePresenceArgument)
        final sourceProof = switch (stripWrap(e).expr) {
            case TLocal(v): localPresent(e) && !closureWritesLocal(v.id);
            case _: false;
        };
        if (sourceProof)
            return false;
        // A field read the typer widened to Null<T> whose rendering already
        // extracts the receiver and reads a non-null declared property
        // (`recv!!.member`) is non-null text: a second extraction or elvis
        // would warn as redundant. (DeclaredFieldNonNull)
        if (extractedNonNullFieldRead(e))
            return false;
        final effectiveProven = smartCastable && proven;
#if kotlin_fold_debug
        Sys.stderr().writeString("REQNONNULL [" + rendered + "]"
            + " isNullType=" + (isNullType(e.t) && !effectiveProven)
            + " isNullableType=" + (PolicyQueries.isNullableType(e.t) && !effectiveProven)
            + " renderedField=" + isNullableRenderedField(e)
            + " nullInit=" + isNullInitialized(e)
            + " chainHop=" + nullableChainHop(e)
            + " presenceNullable=" + (presenceOf(e) == MaybeAbsent) + "\n");
#end
        // A rendered ternary is non-null only when both arms render non-null.
        // The presence model reads a has/get pair as present, but the get
        // keeps its nullable Kotlin type, so the boundary still needs its
        // extraction. (IfExpressionCoversNull)
        if (switch (stripWrap(e).expr) {
            case TIf(_, _, _): true;
            case _: false;
        })
            return !rendersNonNullValue(e);
        return (isNullType(e.t) && !effectiveProven)
            || (PolicyQueries.isNullableType(e.t) && !effectiveProven)
            || isNullableRenderedField(e)
            || isNullInitialized(e)
            || nullableChainHop(e)
            || presenceOf(e) == MaybeAbsent;
    }

    /**
        Whether a rendered expression can take a postfix `!!`, an infix elvis,
        or an access operator appended without parentheses. Kotlin binds `?:`
        tighter than any comparison, so appending an elvis to
        `holder?.flag != null` parses as `holder?.flag != (null ?: ...)` and
        evaluates the right side unconditionally. Only a single
        primary/postfix expression (identifier, literal, call chain, index,
        parenthesized group) appends safely; a text whose top level holds a
        binary operator, a keyword form (`is`, `as`, an if/ternary), a lambda
        body or whitespace must be parenthesized first.
        (HardenAppendAtomicity)
    **/
    function isAtomicAppendTarget(text:String):Bool {
        var depth = 0;
        var i = 0;
        final n = text.length;
        while (i < n) {
            final c = text.charAt(i);
            switch (c) {
                case "(" | "[":
                    depth++;
                case ")" | "]":
                    depth--;
                    if (depth < 0)
                        return false;
                case "{" | "}":
                    // A lambda or block body is never a bare postfix operand.
                    return false;
                case "\"" | "'":
                    i = skipQuotedText(text, i);
                case "!":
                    // `!!` is a postfix operator; a lone `!` is a prefix one
                    // that would take the appended suffix as its own operand.
                    if (depth == 0) {
                        if (i + 1 < n && text.charAt(i + 1) == "!")
                            i++;
                        else
                            return false;
                    }
                case "?":
                    if (depth == 0 && !(i + 1 < n && text.charAt(i + 1) == "."))
                        return false;
                case ":":
                    if (depth == 0 && !(i + 1 < n && text.charAt(i + 1) == ":") && !(i > 0 && text.charAt(i - 1) == ":"))
                        return false;
                case ".":
                    if (depth == 0 && i + 1 < n && text.charAt(i + 1) == ".")
                        return false;
                case "+" | "-" | "*" | "/" | "%" | "=" | "<" | ">" | "&" | "|" | "^" | "," | ";" | " " | "\t" | "\n" | "\r":
                    if (depth == 0)
                        return false;
                case _:
            }
            i++;
        }
        return depth == 0 && StringTools.trim(text).length > 0;
    }

    /** Index of the closing quote of the string or char literal that starts at
        `start` (`text.length` when it never closes), so a literal's own
        operators stay out of the atomicity scan. */
    function skipQuotedText(text:String, start:Int):Int {
        final quote = text.charAt(start);
        var i = start + 1;
        while (i < text.length) {
            final c = text.charAt(i);
            if (c == "\\")
                i++;
            else if (c == quote)
                return i;
            i++;
        }
        return text.length;
    }

    /**
        Appends `suffix` to a rendered expression, parenthesizing a text whose
        top level is not a single expression so the appended operator binds to
        the whole value and never to its last operand. (HardenAppendAtomicity)
    **/
    function hardenAppend(text:String, suffix:String):String {
        return isAtomicAppendTarget(text) ? text + suffix : "(" + text + ")" + suffix;
    }

    function isNullLiteral(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TConst(TNull): true;
            case _: false;
        };
    }

    /**
        Whether a nullable-typed expression's value is proven present. A
        dominating guard on the root local proves the receiver is present, so
        a field read is safe to perform, but it does not prove the field value
        itself. Only a proof that names the field exempts a field read here; the
        caller still extracts the value when the argument boundary needs
        non-null (FieldValueProof).
    **/
    function valueProvenNonNull(e:TypedExpr):Bool {
        if (valueProven(e))
            return true;
        return switch (stripWrap(e).expr) {
            case TField(_, _): false;
            case _: localPresent(e);
        };
    }

    function isFloatExpectedType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        final followed = Context.follow(t);
        final base = isNullType(followed) ? switch (followed) {
            case TAbstract(_, params) if (params.length == 1): params[0];
            case _: followed;
        } : followed;
        return switch (Context.follow(base)) {
            case TAbstract(a, _): a.get().name == "Float" || ValueTypeSupport.isFloatRepresentation(a.get());
            case _: false;
        };
    }

    function localCallArgs(fn:TypedExpr, args:Array<TypedExpr>):String {
        final target = switch (fn.expr) {
            case TField(_, FInstance(c, _, cf)): {owner: c.get(), field: cf.get().name};
            case TField(_, FStatic(c, cf)): {owner: c.get(), field: cf.get().name};
            default: null;
        };
        final rendered = renderCallArgs(args, paramsForCall(fn), target == null ? null : target.owner, target == null ? null : target.field);
        switch (fn.expr) {
            case TLocal(v) if (currentClass != null && currentField != null):
                final params = switch (Context.follow(fn.t)) {
                    case TFun(values, _): values;
                    case _: [];
                };
                for (i in args.length...params.length) {
                    if (DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, v.name, params[i].name) != null) {
                        rendered.push("null");
                    }
                }
            default:
        }
        return rendered.join(", ");
    }

    function paramsForCall(fn:TypedExpr):Array<Type> {
        final fieldParams = switch (fn.expr) {
            case TField(subj, FInstance(c, applied, cf)):
                // A declared signature names the class type parameters, which
                // are not Kotlin types: only the arguments the receiver
                // applies decide whether the parameter accepts null.
                // (GenericReceiverParamNullability)
                classAppliedParams(fieldSignatureParams(cf.get().type), c.get(), receiverTypeArgs(subj, c.get(), applied));
            case TField(_, FStatic(_, cf)):
                fieldSignatureParams(cf.get().type);
            case _: [];
        };
        if (fieldParams.length > 0)
            return fieldParams;
        return switch (Context.follow(fn.t)) {
            case TFun(values, _): [for (v in values) v.t];
            case _: [];
        };
    }

    function fieldSignatureParams(t:Type):Array<Type> {
        return switch (Context.follow(t)) {
            case TFun(values, _): [for (v in values) v.t];
            case _: [];
        };
    }

    /**
        The type arguments the call site applies to the receiver's class. A
        receiver whose followed type is not that class (a subclass carrying
        its own parameters, or an unresolved monomorph) leaves the
        field-access parameters as the only source.
    **/
    function receiverTypeArgs(subj:TypedExpr, cls:ClassType, fallback:Array<Type>):Array<Type> {
        return switch (Context.follow(subj.t)) {
            case TInst(rc, params) if (params.length == cls.params.length && sameClass(rc.get(), cls)): params;
            case _: fallback;
        };
    }

    function sameClass(a:ClassType, b:ClassType):Bool {
        return a == b || (a.module == b.module && a.name == b.name);
    }

    /**
        Replaces the class type parameters a signature names with the
        arguments the receiver applies, so a bare type parameter reads as the
        Null-wrapped argument the receiver carries and a nullable argument is
        not hardened into a runtime throw. Substitution only ever makes an
        expected type more nullable, never less, so a non-null
        parameter keeps its assertion.
        (GenericReceiverParamNullability)
    **/
    function classAppliedParams(params:Array<Type>, cls:ClassType, applied:Array<Type>):Array<Type> {
        if (applied == null || applied.length == 0 || applied.length != cls.params.length)
            return params;
        return [for (p in params) haxe.macro.TypeTools.applyTypeParameters(p, cls.params, applied)];
    }

    function constructorParams(cls:ClassType):Array<Type> {
        if (cls.constructor != null)
            return switch (Context.follow(cls.constructor.get().type)) {
                case TFun(values, _): [for (v in values) v.t];
                case _: [];
            };
        if (cls.init != null)
            return switch (Context.follow(cls.init.t)) {
                case TFun(values, _): [for (v in values) v.t];
                case _: [];
            };
        return [];
    }

    function functionLiteralNamed(name:String, literal:TypedExpr, f:TFunc):String {
        final previous = currentLocalName;
        currentLocalName = name;
        final result = functionLiteral(literal, f);
        currentLocalName = previous;
        return result;
    }

    function newExpr(c:Ref<ClassType>, params:Array<Type>, args:Array<TypedExpr>):String {
        final cls = c.get();
        final valueType = ValueTypeSupport.markedAbstractOfClass(cls);
        if (valueType != null) {
            if (args.length == 0)
                return valueType.name;
            var argText = expr(args[0]);
            // Haxe unifies Int and Float; widen Int arguments to Float when
            // the value type's representation is Float.
            final emType = emittedType(args[0]);
            final isFloat = ValueTypeSupport.isFloatRepresentation(valueType);
            if ((isIntOrLongType(args[0].t) || isIntOrLongType(emittedType(args[0]))) && isFloat)
                argText = intToFloatText(argText);
            return valueType.name + "(" + argText + ")";
        }
        final renderedArgsText = renderConstructorArgs(cls, params, args).join(", ");
        final path = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
        if (path == "haxe.Exception") {
            return "RuntimeException(" + renderedArgsText + ")";
        }
        switch (path) {
            case "std.StringBuf" | "StringBuf":
                return "StringBuilder()";
            case "haxe.ds._Map.Map_Impl_":
                return "mutableMapOf()";
            case "std.HashMap":
                return "HashMap<" + types.of(params[0]) + ", " + types.of(params[1]) + ">()";
            case "haxe.io.BytesBuffer":
                imports.requireType(path, "BytesBuffer");
                return "BytesBuffer(" + renderedArgsText + ")";
            case "Array":
                // The declared Kotlin type for Haxe Array is MutableList<T>;
                // a zero-arg construction must also be MutableList so later
                // assignments of MutableList results type-check. Sized
                // construction (new Array(n)) keeps ArrayList, which is the
                // only Kotlin shape carrying an initial capacity.
                if (args.length == 0)
                    return "mutableListOf<" + types.of(params[0]) + ">()";
                return "ArrayList<" + types.of(params[0]) + ">(" + renderedArgsText + ")";
            case _:
                if (args.length == 1 && state.exceptionPayloads.exists(cls.module)) {
                    return exceptionVariant(cls, args[0]);
                }
                imports.requireType(cls.module, cls.name);
                return cls.name + "(" + renderedArgsText + ")";
        }
    }

    function isMapType(t:Type):Bool {
        return PolicyQueries.isMapType(t);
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
                + ".containsKey("
                + expr(args[1])
                + ")";
            case _: null;
        };
    }

    function assignTarget(e:TypedExpr):String {
        return AssignTargetPlan.assignTarget(e, (arr, idx) -> expr(arr) + "[" + expr(idx) + "]", e -> switch (e.expr) {
            case TField(_, FStatic(c, cf)): staticRef(c.get(), cf.get().name);
            case _: fail(e, "assignment target has no Kotlin lowering");
        }, (subj, kind, _) -> switch (kind) {
            case Instance(_, cf) | Anonymous(cf): expr(subj) + "." + KotlinNameEscape.escape(cf.get().name);
        }, v -> localName(v),
            (e, _) -> fail(e, "assignment target has no Kotlin lowering: " + Std.string(e.expr)));
    }

    function objectLiteral(e:TypedExpr, fields:Array<{name:String, expr:TypedExpr}>):String {
        final typeName = resolveTypeName(e.t);
        final fieldTypes = switch (Context.follow(e.t)) {
            case TType(def, _):
                final anon = switch (Context.follow(def.get().type)) {
                    case TAnonymous(a): a.get();
                    case _: null;
                };
                anon == null ? null : [for (f in anon.fields) f.name => f.type];
            case TAnonymous(anon):
                [for (f in anon.get().fields) f.name => f.type];
            case _: null;
        };
        final parts = [
            for (f in fields) {
                final fieldType = fieldTypes == null ? null : fieldTypes.get(f.name);
                final rp = fieldType != null ? KotlinType.stdResultParams(fieldType) : null;
                var valText = (rp != null && isDirectResultCall(f.expr))
                    ? renderCapturedResult(f.expr, rp)
                    : expr(f.expr);
                // Haxe unifies Int and Float; widen Int fields to Float when
                // the record type declares the field Float.
                final widen = fieldType != null && isFloatType(fieldType)
                    && (isIntOrLongType(f.expr.t) || isIntOrLongType(emittedType(f.expr)));
                if (widen)
                    valText = intToFloatText(valText);
                if (fieldType != null && !isNullType(fieldType) && requiresNonNullCallArgument(f.expr, valText)) {
                    if (!isNullInitialized(f.expr))
                        addProofExpr(f.expr);
                    valText = hardenAppend(valText, valueProven(f.expr)
                        ? "!!"
                        : " ?: throw IllegalArgumentException(\"argument is null\")");
                }
                f.name + " = " + valText;
            }
        ];
        return typeName + "(" + parts.join(", ") + ")";
    }

    function resolveTypeName(t:Type):String {
        return switch (t) {
            case TType(def, _):
                final d = def.get();
                imports.requireType(d.module, d.name);
                d.name;
            case TAnonymous(anon):
                var match = state.structTypedefs.get(KotlinDecl.structureSignature(anon));
                if (match == null)
                    match = PolicyQueries.matchStructTypedefByUnification(anon, state.structTypedefs);
                if (match == null) {
                    Context.error("anonymous structure literal has no matching named typedef", Context.currentPos());
                    null;
                } else {
                    imports.requireType(match.module, match.name);
                    match.name;
                }
            case _:
                Context.error("object literal must be typed by a named typedef before translation", Context.currentPos());
                null;
        }
    }

    // ------------------------------------------------------------------
    // Local analysis
    // ------------------------------------------------------------------

    function scanLocals(e:TypedExpr):Void {
        switch (e.expr) {
            case TVar(v, init):
                PolicyQueries.noteDeclaredLocalName(v, usedNames, true);
                PolicyQueries.noteFpInt64Init(v, init, fpInt64Halves);
            case TBinop(OpAssign, t, _) | TBinop(OpAssignOp(_), t, _):
                switch (t.expr) {
                    case TLocal(v): mutated.set(v.id, true);
                    case TArray(arr, _):
                        switch (stripWrap(arr).expr) {
                            case TLocal(v): mutableArrayLocals.set(v.id, true);
                            case _: 
                        }
                    case _:
                }
            // An increment or decrement reassigns the local, so the
            // declaration needs var even without a plain assignment.
            case TUnop(OpIncrement, _, t) | TUnop(OpDecrement, _, t):
                switch (t.expr) {
                    case TLocal(v): mutated.set(v.id, true);
                    case _:
                }
            case _:
        }
        TypedExprTools.iter(e, scanLocals);
    }

    function mentionsLocal(e:TypedExpr, v:TVar):Bool {
        return PolicyQueries.mentionsLocal(e, v);
    }

    /** Adopts an interface-declared parameter name for this variable: the
        override signature and every body reference render with the
        supertype name, so Kotlin named arguments use the declared name.
        (OverrideAdoptsInterfaceNames) */
    public function adoptParamName(v:TVar, name:String):Void {
        localNames.set(v.id, KotlinNameEscape.escape(name));
    }

    public function localName(v:TVar):String {
#if kotlin_fold_debug
        if (v.name == "faceTop")
            Sys.stderr().writeString("FACELOCAL id=" + v.id + "\n");
#end
        // Kotlin gates a `_` local behind the experimental
        // UnnamedLocalVariables flag. Haxe treats `_` as a readable
        // identifier, so it goes through the same generated-name path
        // as the compiler's ` temporaries.
        if (localNames.exists(v.id)) {
            return localNames.get(v.id);
        }
        if (v.name != "`" && !~/^_+$/.match(v.name)) {
            var name = KotlinNameEscape.escape(v.name);
            if (emittedLocalNames.exists(name) && emittedLocalNames.get(name) != v.id) {
                var suffix = 2;
                final base = name;
                while (emittedLocalNames.exists(name)) {
                    name = base + "_" + suffix;
                    suffix += 1;
                }
            }
            localNames.set(v.id, name);
            emittedLocalNames.set(name, v.id);
            return name;
        }
        if (hiddenNames.exists(v.id)) {
            return hiddenNames.get(v.id);
        }
        final candidates = ["i", "j", "k", "n", "m", "index", "write", "read"];
        final taken:Map<String, Bool> = [];
        for (name in hiddenNames)
            taken.set(name, true);
        for (c in candidates) {
            if (!usedNames.exists(c) && !taken.exists(c)) {
                hiddenNames.set(v.id, c);
                localNames.set(v.id, c);
                emittedLocalNames.set(c, v.id);
                return c;
            }
        }
        hiddenCounter += 1;
        final generated = "t" + hiddenCounter;
        hiddenNames.set(v.id, generated);
        localNames.set(v.id, generated);
        emittedLocalNames.set(generated, v.id);
        return generated;
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function symbolOf(op:Binop):String {
        return switch (op) {
            case OpAdd: "+";
            case OpMult: "*";
            case OpDiv: "/";
            case OpSub: "-";
            case OpEq: "==";
            case OpNotEq: "!=";
            case OpGt: ">";
            case OpGte: ">=";
            case OpLt: "<";
            case OpLte: "<=";
            case OpBoolAnd: "&&";
            case OpBoolOr: "||";
            case OpMod: "%";
            case _: fail(null, "operator symbol has no Kotlin lowering: " + Std.string(op));
        }
    }

    function precedenceOf(op:Binop):Int {
        return switch (op) {
            case OpBoolOr: 1;
            case OpBoolAnd: 2;
            case OpOr | OpXor | OpAnd: 3;
            case OpEq | OpNotEq: 4;
            case OpLt | OpLte | OpGt | OpGte: 5;
            case OpShl | OpShr | OpUShr: 6;
            case OpAdd | OpSub: 7;
            case OpMult | OpDiv | OpMod: 8;
            case _: 0;
        }
    }

    function associative(op:Binop):Bool {
        return switch (op) {
            case OpBoolAnd | OpBoolOr | OpAdd | OpMult: true;
            case _: false;
        }
    }

    /**
        The Kotlin name of a resident sorted table field: the backing
        arrays rename so the emitted class can carry Map.keys/values.
    **/
    static function sortedTableFieldName(owner:ClassType, name:String):String {
        if (!RuntimeResidents.isResident(owner.module)) {
            return name;
        }
        if (owner.name != "SortedMapTable" && owner.name != "SortedSetTable") {
            return name;
        }
        return switch (name) {
            case "keys": "_keys";
            case "values": "_values";
            case _: name;
        };
    }

    /**
        Whether the owning member belongs to a resident sorted table or
        its extern. The Kotlin size member of such a receiver is the
        interface property, so call sites render `.size`.
    **/
    static function isSortedTableOwner(owner:ClassType):Bool {
        if (owner.module == "std.SortedMap" || owner.module == "std.SortedSet") {
            return true;
        }
        return RuntimeResidents.isResident(owner.module) && (owner.name == "SortedMapTable" || owner.name == "SortedSetTable");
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

    /** The declared argument name of an enum constructor's payload. */
    public function payloadName(ef:EnumField, index:Int):String {
        return switch (ef.type) {
            case TFun(args, _) if (index < args.length): args[index].name;
            case _: "v" + index;
        }
    }

    function isBytes(e:TypedExpr):Bool {
        return switch (e.t) {
            case TInst(c, _): final cls = c.get(); cls.pack.join(".") == "haxe.io" && cls.name == "Bytes";
            case _: false;
        }
    }

    /**
     * True for the empty string literal, the `split` separator whose haxe
     * result is one element per UTF-16 code unit and never a platform
     * pattern match.
     */
    function isEmptyDelimiterSplit(name:String, args:Array<TypedExpr>):Bool {
        if (name != "split" || args.length != 1)
            return false;
        return switch (stripWrap(args[0]).expr) {
            case TConst(TString(separator)): separator.length == 0;
            case _: false;
        };
    }

    function isString(e:TypedExpr):Bool {
        return switch (Context.follow(e.t)) {
            case TInst(c, _): final cls = c.get(); cls.pack.join(".") == "" && cls.name == "String";
            case _: false;
        }
    }

    /** True when the expression's type is `Null<String>` (or `String`). */
    function isNullStringReceiver(e:TypedExpr):Bool {
        return switch (Context.follow(e.t)) {
            case TInst(c, _): final cls = c.get(); cls.pack.join(".") == "" && cls.name == "String";
            case _: false;
        }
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

    function stripWrap(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): stripWrap(inner);
            case _: e;
        }
    }

    function quoteString(s:String):String {
        if (AssetModules.shouldExternalize(imports.selfModule, s)) {
            final parts = AssetModules.externalize(imports.selfModule, s);
            return [for (p in parts) "Thread.currentThread().contextClassLoader.getResourceAsStream(\"" + p + "\")!!.readBytes().toString(Charsets.UTF_8)"].join(" + ");
        }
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
                case 36:
                    b.add('\\$');
                case c:
                    b.addChar(c);
            }
        }
        b.addChar('"'.code);
        return b.toString();
    }

    function indent(depth:Int):String {
        final b = new StringBuf();
        for (i in 0...depth) {
            b.add("    ");
        }
        return b.toString();
    }

    function isScalarType(t:Type):Bool {
        final followed = Context.follow(t);
        return switch (followed) {
            case TAbstract(a, _): final name = a.get().name; name == "Bool" || name == "Int" || name == "Float";
            case TInst(c, _):
                c.get().name == "String";
            case _: false;
        };
    }

    /**
        Math-module Float widening for Kotlin calls. Haxe unifies Int and
        Float, so an Int-typed argument renders Int text while the
        kotlin.math overload takes Float or Double; the argument widens.
        Both the declared type and the emitted type are read because
        unification may already type the expression Float.
    */
    function kotlinMathFloatArg(a:TypedExpr):String {
        if (!isIntOrLongType(a.t) && !isIntOrLongType(emittedType(a)))
            return expr(a);
        return intToFloatText(expr(a));
    }

    function isIntType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (Context.follow(t)) {
            case TAbstract(a, _): a.get().name == "Int";
            case _: false;
        };
    }

    /** Whether the type is a 32-bit or 64-bit integer (Int or haxe.Int64),
        unwrapping Null<T> to inspect the inner type. */
    public function isIntOrLongType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        final followed = Context.follow(t);
        final base = isNullType(followed) ? switch (followed) {
            case TAbstract(_, params) if (params.length == 1): params[0];
            case _: followed;
        } : followed;
        return switch (Context.follow(base)) {
            case TAbstract(a, _): final n = a.get().name; n == "Int" || n == "Int64";
            case _: false;
        };
    }

    /** Whether the type is Float (the unified Haxe Float abstract),
        unwrapping Null<T> to inspect the inner type. */
    public function isFloatType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        final followed = Context.follow(t);
        final base = isNullType(followed) ? switch (followed) {
            case TAbstract(_, params) if (params.length == 1): params[0];
            case _: followed;
        } : followed;
        return switch (Context.follow(base)) {
            case TAbstract(a, _): a.get().name == "Float";
            case _: false;
        };
    }

    /** Convert an integer expression text to Float/Double when the target expects Float. */
    function intToFloatText(text:String):String {
        return "(" + text + ")." + (FloatPrecision.isF32() ? "toFloat()" : "toDouble()");
    }

    /** Emit an integer literal as a Float/Double literal for const val initializers,
        where (x).toDouble() is not a compile-time constant. */
    public function constValFloatLiteral(text:String):String {
        return text + (FloatPrecision.isF32() ? ".0f" : ".0");
    }

    /**
        The "emitted" type of an expression: the type of the value the
        generator will actually emit as text. For most expressions this is
        the same as the typed AST type, but Haxe unification types Int-as-Float
        contexts (return positions, comparisons, arithmetic) as Float while the
        generator still emits Int text for the original Int sub-expression.
        This walks the expression to find the type the generated text carries.
     */
    function emittedType(e:TypedExpr):Null<Type> {
        switch (stripWrap(e).expr) {
            case TConst(TInt(_)):
                // An Int literal always emits Int text, even when the typer
                // types it as Float due to unification. Tag it with the Int
                // type so callers can widen it to Float.
                return Context.getType("Int");
            case TIf(_, t, f):
                // A Float-typed if renders Float: Int arms are widened to
                // Float at render time, and Float arms already render Float.
                // Report Float so an outer widening boundary (return,
                // assignment, argument) does not re-wrap. A nullable arm
                // (e.g. Float? ?: 0) has a Number/Comparable type; retain
                // the arm type reported by the typed AST.
                // (WideningIdempotence)
                if (isFloatType(e.t) && presenceOf(e) == Present)
                    return Context.getType("Float");
                final tt = emittedType(t);
                return tt != null ? tt : emittedType(f);
            case TBinop(OpDiv, l, r) if (isIntDivision(e)):
                // IntDivisionFloatQuotient: an Int divided by an Int emits
                // the widened Float quotient, so the emitted type is Float
                // even though both operands render as Int. A comparison
                // against an Int operand widens that side, which keeps both
                // sides on one numeric type.
                return Context.getType("Float");
            case TBinop(op, l, r):
                // EmittedNumericComparisonWidening: retain the operand's
                // rendered numeric type so Int literals are widened for both
                // float-precision=f32 and float-precision=f64 comparisons.
                return switch (op) {
                    case OpAdd | OpSub | OpMult | OpDiv | OpMod:
                        // A mixed Int/Float arithmetic binop widens the Int
                        // side to Float at render time, so the rendered
                        // result is Float even when the left operand is Int.
                        // Report Float so an outer widening boundary does not
                        // re-wrap. (WideningIdempotence)
                        final lt = emittedType(l);
                        final rt = emittedType(r);
                        if (lt != null && isFloatType(lt)) return lt;
                        if (rt != null && isFloatType(rt)) return rt;
                        lt != null ? lt : rt;
                    case OpEq | OpNotEq | OpGt | OpGte | OpLt | OpLte:
                        final lt = emittedType(l);
                        lt != null ? lt : emittedType(r);
                    case _: e.t;
                };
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

    /** Whether both operands of a division carry Int, so Kotlin
        renders it as truncating Int division. Haxe types the quotient
        Float, and the two renderings diverge unless the quotient stays
        integral (Std.int over it). */
    function isIntDivision(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TBinop(OpDiv, l, r): isIntType(l.t) && isIntType(r.t);
            case _: false;
        };
    }

    /** The truncating Int division an Int/Int quotient renders as where
        the quotient stays integral, or null for any other expression.
        The conversion spelling Std.int asks for, and the one the widened
        quotient must not replace. */
    function intDivisionText(e:TypedExpr):Null<String> {
        if (!isIntDivision(e))
            return null;
        return switch (stripWrap(e).expr) {
            case TBinop(OpDiv, l, r): "(" + operand(l, OpDiv, false) + " / " + operand(r, OpDiv, true) + ")";
            case _: null;
        };
    }

    function isStringBuf(e:TypedExpr):Bool {
        return PolicyQueries.isStringBuf(e);
    }

    function recordAggregateType(t:Type):Void {
        switch (t) {
            case TInst(c, params) if (c.get().name == "Array"):
                final key = "Array_" + formatTypeKey(params[0]);
                if (!state.testReachableTypes.exists(key)) {
                    state.testReachableTypes.set(key, t);
                    recordAggregateType(params[0]);
                }
            case TAbstract(a, params) if (a.get().name == "ReadOnlyArray"
                || (a.get().pack.join(".") == "std" && a.get().name == "ReadOnlyArray")):
                final key = "Array_" + formatTypeKey(params[0]);
                if (!state.testReachableTypes.exists(key)) {
                    state.testReachableTypes.set(key, t);
                    recordAggregateType(params[0]);
                }
            case TType(def, params):
                final d = def.get();
                final key = d.module + "." + d.name;
                if (!state.testReachableTypes.exists(key)) {
                    state.testReachableTypes.set(key, t);
                    switch (d.type) {
                        case TAnonymous(anon):
                            for (f in anon.get().fields) {
                                recordAggregateType(f.type);
                            }
                        case _:
                    }
                }
            case TEnum(e, params):
                final en = e.get();
                final owner = state.payloadEnumOwners.get(en.module);
                final typeName = owner != null ? en.pack.concat([owner]).join(".") : en.module + "." + en.name;
                final key = typeName;
                if (!state.testReachableTypes.exists(key)) {
                    state.testReachableTypes.set(key, t);
                    for (ef in en.constructs) {
                        switch (Context.follow(ef.type)) {
                            case TFun(args, _):
                                for (a in args)
                                    recordAggregateType(a.t);
                            case _:
                        }
                    }
                }
            case _:
        }
    }

    function formatTypeKey(t:Type):String {
        return switch (t) {
            case TAbstract(a, params):
                if (a.get().name == "ReadOnlyArray" || (a.get().pack.join(".") == "std" && a.get().name == "ReadOnlyArray")) "Array_"
                    + formatTypeKey(params[0]) else a.get().name;
            case TInst(c, params):
                final cls = c.get();
                if (cls.name == "Array") "Array_" + formatTypeKey(params[0]); else if (cls.name == "Bytes"
                    || (cls.pack.join(".") == "haxe.io" && cls.name == "Bytes")) "Bytes"; else cls.module + "." + cls.name;
            case TType(def, params): def.get().module + "." + def.get().name;
            case TEnum(e, params):
                final en = e.get();
                final owner = state.payloadEnumOwners.get(en.module);
                owner != null ? en.pack.concat([owner]).join(".") : en.module + "." + en.name;
            case _: "Unknown";
        };
    }

    /**
        The comparator a sorted builder binds at creation, per key domain
        (stdlib/07): integers take the resident comparator reference,
        strings compare with the platform operator (the ruled UTF-16
        code-unit order), structures take the per-type generated
        comparison. The explicit type arguments at the call site make the
        reference and lambda parameter types resolve.
    **/
    function sortedComparator(externModule:String, kType:Null<Type>, pos:haxe.macro.Expr.Position):String {
        if (kType == null) {
            Context.error("sorted builder requires an explicit key type", pos);
        }
        imports.requireType(externModule, "SortedTable");
        return switch (KotlinType.classifyKey(kType, pos)) {
            case IntKey: "SortedTable::compareInts";
            case StringKey: "SortedTable::compareStrings";
            case StructKey(def, _):
                imports.requireType(def.module, "compare");
                "::compare";
            case DataClassKey(cls, _):
                imports.requireType(cls.module, "compare" + cls.name);
                final selected = new KotlinComparisonPlan(imports);
                final declaration = SourceComparisonAnalysis.declarationReference(cls);
                final arguments = switch (kType) {
                    case TInst(_, parameters): parameters;
                    case _: [];
                };
                final slots = selected.requiredSlots(declaration, arguments);
                if (slots.length == 0) {
                    "::compare" + cls.name;
                } else {
                    final keyType = types.of(kType);
                    final operations = [for (slot in slots) selected.argumentComparator(arguments[slot])];
                    '{ left: $keyType, right: $keyType -> compare${cls.name}(left, right, ${operations.join(", ")}) }';
                }
            case EnumKey(en): "{ a, b -> a.ordinal - b.ordinal }";
        };
    }

    function fail(e:Null<TypedExpr>, message:String):Dynamic {
        final pos = e != null ? e.pos : Context.currentPos();
        Context.error("kotlin target: " + message, pos);
        return null;
    }

    // ------------------------------------------------------------------
    // Platform modules (docs/specs/stdlib/17-platform-modules.md)
    // ------------------------------------------------------------------

    /**
        A std.Fs static call (stdlib/17). The java.nio.file calls lower
        inline at the call site; no runtime module implements std.Fs. Host
        failures raise the native exception, which the target's exception
        mapping carries.
    **/
    function fsCall(name:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        imports.require("java.nio.file.Files");
        imports.require("java.nio.file.Paths");
        final p = expr(args[0]);
        final raw = switch (name) {
            case "exists":
                "Files.exists(Paths.get(" + p + "))";
            case "readText":
                // java.nio.file.Files.readString and writeString exist in the
                // JDK but not in the Android SDK's android.jar, so the Android
                // target cannot resolve them. readAllBytes/write carry the
                // same java.nio.file failure signatures (an EISDIR read stays a
                // plain java.io.IOException, a directory write stays a
                // FileSystemException whose file names the path) and both are
                // available from API 26, so the FsException mapping below is
                // unchanged.
                "String(Files.readAllBytes(Paths.get(" + p + ")), Charsets.UTF_8)";
            case "writeText":
                "run { Files.write(Paths.get(" + p + "), (" + expr(args[1]) + ").toByteArray(Charsets.UTF_8)); true }";
            case "appendText":
                imports.require("java.nio.file.StandardOpenOption");
                "run { Files.write(Paths.get("
                + p
                + "), ("
                + expr(args[1])
                + ").toByteArray(Charsets.UTF_8), StandardOpenOption.CREATE, StandardOpenOption.APPEND); true }";
            case "makeDirs":
                "run { Files.createDirectories(Paths.get(" + p + ")); true }";
            case "readDir":
                "Files.newDirectoryStream(Paths.get(" + p + ")).use { s -> s.map { it.fileName.toString() }.toMutableList() }";
            case "isDirectory":
                "Files.isDirectory(Paths.get(" + p + "))";
            case "deleteFile":
                imports.require("java.nio.file.LinkOption");
                "run { val __fsDeletePath = " + p
                + "; val __fsDeleteTarget = java.nio.file.Paths.get(__fsDeletePath)"
                + "; if (java.nio.file.Files.isDirectory(__fsDeleteTarget, java.nio.file.LinkOption.NOFOLLOW_LINKS)) { "
                + "throw _BoringErr(FsException.IsDirectory(" + '"' + name + '"' + ", __fsDeletePath, \"EISDIR\"), \"std/Fs.hx:0\")"
                + " } else { java.nio.file.Files.delete(__fsDeleteTarget); true } }";
            case "deleteTree":
                imports.require("java.nio.file.LinkOption");
                "run { val __fsTreePath = " + p
                + "; val __fsTreeTarget = java.nio.file.Paths.get(__fsTreePath)"
                + "; if (java.nio.file.Files.exists(__fsTreeTarget, java.nio.file.LinkOption.NOFOLLOW_LINKS)"
                + " && !java.nio.file.Files.isDirectory(__fsTreeTarget, java.nio.file.LinkOption.NOFOLLOW_LINKS)) { "
                + "throw _BoringErr(FsException.NotDirectory(" + '"' + name + '"' + ", __fsTreePath, \"ENOTDIR\"), \"std/Fs.hx:0\") }"
                + "; fun __fsDeleteEntry(entry: java.nio.file.Path) { "
                + "if (java.nio.file.Files.isDirectory(entry, java.nio.file.LinkOption.NOFOLLOW_LINKS)) { "
                + "java.nio.file.Files.newDirectoryStream(entry).use { s -> s.forEach { __fsDeleteEntry(it) } } }"
                + "; java.nio.file.Files.delete(entry) }"
                + "; __fsDeleteEntry(__fsTreeTarget); true }";
            case "rename":
                imports.require("java.nio.file.StandardCopyOption");
                "run { Files.move(Paths.get(" + p + "), Paths.get(" + expr(args[1])
                + "), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING); true }";
            case _:
                Context.error("std.Fs has no lowering for member " + name, fn.pos);
                "null";
        };
        if (name == "exists" || name == "isDirectory") {
            return raw;
        }
        imports.requireBoringErr();
        imports.requireType("std.FsException", "FsException");
        final op = '"' + name + '"';
        final detail = "e.message ?: e.toString()";
        final throwKind = function(kind:String):String {
            return "throw _BoringErr(FsException." + kind + "(" + op + ", " + p + ", " + detail + "), \"std/Fs.hx:0\")";
        };
        // A directory path is the EISDIR condition only for the members that read or
        // write one file: reading or writing a directory necessarily fails with
        // EISDIR, while rename has several directory outcomes. deleteFile refuses a
        // directory before the call (its arm), so its catch stays Other. `e.file` is
        // used so the path expression is not evaluated twice. The JVM has no
        // structured ENOTDIR signal, so that case stays Other in every locale,
        // English included. (FsErrorStructured)
        final directoryProbe = name == "writeText" || name == "appendText";
        final fsCatch = directoryProbe
            ? "catch (e: java.nio.file.FileSystemException) { if (java.nio.file.Files.isDirectory(java.nio.file.Paths.get(e.file))) { "
                + throwKind("IsDirectory") + " } else { " + throwKind("Other") + " } } "
            : "catch (e: java.nio.file.FileSystemException) { " + throwKind("Other") + " } ";
        // Files.readAllBytes on a directory fails with a plain java.io.IOException
        // (not FileSystemException), so the read probe belongs in the last catch;
        // reading a directory has no second failure meaning, so path state decides.
        final ioCatch = name == "readText"
            ? "catch (e: java.io.IOException) { if (java.nio.file.Files.isDirectory(java.nio.file.Paths.get(" + p + "))) { "
                + throwKind("IsDirectory") + " } else { " + throwKind("Other") + " } }"
            : "catch (e: java.io.IOException) { " + throwKind("Other") + " }";
        return "try { " + raw + " } "
            + "catch (e: java.nio.file.NoSuchFileException) { " + throwKind("NotFound") + " } "
            + "catch (e: java.nio.file.NotDirectoryException) { " + throwKind("NotDirectory") + " } "
            + "catch (e: java.nio.file.AccessDeniedException) { " + throwKind("PermissionDenied") + " } "
            + "catch (e: java.nio.file.FileAlreadyExistsException) { " + throwKind("AlreadyExists") + " } "
            + "catch (e: java.nio.file.InvalidPathException) { " + throwKind("InvalidInput") + " } "
            + fsCatch 
            + ioCatch;
    }

    /**
        A std.Env static call (stdlib/17). The JVM exposes the process
        environment read-only, so get, set, and remove route through the
        process-local overlay shim, which records writes and falls back to
        the host for keys it has never seen.
    **/
    function envCall(name:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        final runtimePackage = RuntimeConfig.requireImportName("module std.Env");
        state.shimsUsed.set("std.Env", true);
        imports.require(runtimePackage + ".Env");
        return switch (name) {
            case "get":
                "Env.get(" + expr(args[0]) + ")";
            case "set":
                "Env.set(" + expr(args[0]) + ", " + expr(args[1]) + ")";
            case "remove":
                "Env.remove(" + expr(args[0]) + ")";
            case _:
                Context.error("std.Env has no lowering for member " + name, fn.pos);
                "null";
        }
    }

    /** std.Process.args() reads the arguments the test entry stored (stdlib/17). */
    function processArgs(fn:TypedExpr):String {
        final runtimePackage = RuntimeConfig.requireImportName("module std.Process");
        state.shimsUsed.set("std.Process", true);
        imports.require(runtimePackage + ".Process");
        state.processArgsReferenced = true;
        return "Process.args()";
    }
}
#end

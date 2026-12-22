package dartcompiler;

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
import PolicyQueries;
import dartcompiler.DartComparisonPlan;
import ExpressionBlockNorm;
import AssignTargetPlan;
import AssignTargetPlan.AssignTargetFieldKind;
import PolicyQueries.StdStringCategory;
import PolicyQueries.Int64Op;
import PolicyQueries.VariantArmStep;
import PolicyQueries.EnumQueryStep;
import FusionPlan;
import FusionPlan.FusionStep;
import VarFusionPlan;
import TerminationAnalysis;
import ValueTypeSupport;
import ValueTypePlan;
import ValueTypeSupport.ValueTypeOperator;
import EmitSink;
import LoweredValue.Lowered;
import LoweredValue.Presence;
import Destination.Destination;
import Destination.DestinationRole;
import dartcompiler.DartCoerce;
import DeadLocalElimination;

/**
    Statement and expression lowering from the Haxe typed AST to Dart.
    Every lowering is named after the ruling that requires it and derives
    from the shapes the typer and the pipeline expander produce (counted
    loops arrive as two hidden TVar statements plus a TWhile; the loop
    variable is captured through a post-increment of the hidden counter).

    - features/09 IntervalLoopRecognition: the counted loop re-emits as
      `for (var i = a; i < b; i++)`. The bound is the hoisted hidden
      local, so the condition reads one TLocal per iteration.
    - features/09 CountedFillLowering: a fresh `<T>[]` filled by a
      counted loop whose body only stores elements (indexed store or one
      append) appends per iteration. Dart lists grow amortized, so the
      capacity reservation used by the Swift target has no Dart counterpart.
    - stdlib/03 enum lowering: variants become subclasses of a sealed
      class; construct comparisons read as `==` through the generated
      equality; variant switches lower as exhaustive switch statements
      over object patterns.
    - stdlib/04 ConstantAsciiFold: writeAscii of an all-ASCII constant
      of width 4 or 2 folds to writeU32/writeU16 of the packed
      big-endian word.
    - stdlib/01: haxe.io.Bytes.get(i) lowers to a plain list index read;
      haxe.io.FPHelper bit conversions lower to the runtime helpers
      (stdlib/05).
    - numbers ruling: Int is the 64-bit `int` of the VM exactly as
      `number` has the domain on the TypeScript target; `/` on two
      Int operands yields `double` natively (the Haxe semantics), and
      Std.int of that division folds to `~/`.
**/
class DartExpr {
    // EnumCycleDetector is consumed by the shared Std.string classifier.

    /**
        Whether any compiled module referenced std.Process.args: the test
        entry then takes the program arguments and stores them for the
        lowered calls (stdlib/17). One haxe process compiles one target
        tree, so a static flag is the shared note the entry generator
        reads after the expressions lowered.
    **/
    public static var processArgsReferenced:Bool = false;

    final imports:DartImports;
    final types:DartType;

    /** Enum-capture locals mapped to the payload expression they stand for. */
    final subst:Map<Int, String> = [];

    /** Locals reassigned after their declaration; emitted with var. */
    final mutated:Map<Int, Bool> = [];

    /** Names written in the scanned body; parameter names are recorded directly. */
    final mutatedNames:Map<String, Bool> = [];

    final fpInt64Halves:Map<Int, Bool> = [];

    /**
        Locals whose initializer is optional while the declared type is
        plain: the pipeline expander types a get()-initialized bucket as
        the plain value, and Dart infers the optional from the
        initializer. Value uses of such locals unwrap.
    **/
    final optionalInferred:Map<Int, Bool> = [];

    /** Locals proven non-null by normalization or a null guard. */
    var currentFunctionReturnsNullable:Bool = false;

    final nonNullLocals:Map<Int, Bool> = [];
    // Locals promoted non-null in the current flow scope by an earlier `!`
    // assertion: dart's own flow promotion makes later `!`s redundant, and
    // the analyzer flags them. Function-scoped; cleared at each body.
    // (FlowPromotedDedup)
    final flowPromotedNonNull:Map<Int, Bool> = [];
    /** Conditional-branch render depth: GuardReturnPromotion's post-if
        escape is sound only at statement level, never inside a branch whose
        merge the null path can still reach. (BranchPromotionScope) */
    var branchRenderDepth:Int = 0;
    // Assignments that still come AFTER the statement being rendered, within
    // the enclosing statement list. A Dart flow promotion survives until an
    // assignment kills it, so "this local is assigned somewhere in the
    // function" is too strong a blocker: it drops the promotion an early-exit
    // null guard or a non-null initializer establishes, and the later "!" then
    // reports no effect. (AssignmentAfterPromotion)
    final futureAssigned:Map<Int, Bool> = [];
    var futureAssignedKnown:Bool = false;
    var probeTextEmitted:Bool = false;
    var payloadScopeDepth:Int = 0;

    /** Optional parameters materialized by default expansion. */
    final nonNullOptionalParams:Map<Int, Bool> = [];

    /** Names used by parameters and locals; generated names avoid them. */
    final usedNames:Map<String, Bool> = [];

    /** Dart names assigned to the parameters and locals of the active function. */
    final scopedLocalNames:Map<Int, String> = [];

    /** Number of bindings assigned to each source name in the active function. */
    final scopedNameCounts:Map<String, Int> = [];

    /** Top-level declarations whose names must not be used by locals. */
    final reservedTopLevelNames:Map<String, Bool> = [];

    /** Active runtime renderers for cyclic enum stringification. */
    final enumStringNaming:EnumStringHelperNaming = new EnumStringHelperNaming();

    /** Catch variables in scope, keyed by TVar id (features/06). */
    final catchVars:Map<Int, Bool> = [];

    /**
        Locals bound to a statics-only class value (a typing-time alias
        whose every use lowers through the flattened top-level function
        names). Tracked during scanLocals so a binding that is only used
        as a static-field receiver can drop; a bare value read keeps it.
    **/
    final classValueAliasLocals:Map<Int, Bool> = [];

    /**
        Class-value-alias locals read as a bare value (not as a static
        field receiver). A bare read has no Dart lowering, so such a
        binding must not drop.
    **/
    final classValueAliasReadAsValue:Map<Int, Bool> = [];

    final hiddenNames:Map<Int, String> = [];
    var hiddenCounter:Int = 0;

    /** Fresh names for the trailing-unit reads of stdlib/08 checks. */
    var stringBufTailCounter:Int = 0;

    /** Function context used to distinguish a sanctioned coalescing site. */
    var currentClass:Null<ClassType> = null;

    var currentField:Null<String> = null;
    var currentLocalName:Null<String> = null;

    /** Return type of the function currently being lowered; null outside function context. */
    var currentReturnType:Null<Type> = null;

    var currentResultParams:Null<{ok:Type, err:Type}> = null;
    final unboxedResultLocals:Map<Int, Bool> = [];
    /** Local functions returning std.Result lowered to unboxed T + throw. */
    final directResultLocals:Map<Int, Bool> = [];
    var resultTempCounter:Int = 0;
    static final posFileCache:Map<String, String> = [];

    public function new(imports:DartImports, types:DartType) {
        this.imports = imports;
        this.types = types;
    }

    public function reserveName(name:String):Void {
        usedNames.set(name, true);
    }

    public function reserveTopLevelName(name:String):Void {
        reservedTopLevelNames.set(name, true);
    }

    /** Binds a declaration parameter to its native extension receiver name. */
    public function bindLocalName(v:TVar, name:String):Void {
        subst.set(v.id, name);
    }

    /** Statements at library top level (the framework's expression entry). */
    public function topLevelStatements(e:TypedExpr):String {
        scanLocals(e);
        return blockLines(statementsOf(e), 0, true).join("\n");
    }

    /** One expression at current-statement position (the framework's expression entry). */
    public function rawExpression(e:TypedExpr):String {
        scanLocals(e);
        return expr(e);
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

    /** Renders the sanctioned expression in Dart expression position. */
    function coalescingDefaultText(value:DefaultArgExpander.CoalescingDefaultValue, targetType:Type):String {
        return switch (value) {
            case CInt(v): isFloatType(targetType) ? intToFloatText(Std.string(v)) : Std.string(v);
            case CFloat(s): floatLiteral(s);
            case CString(s): quoteString(s);
            case CBool(b): b ? "true" : "false";
            case CNull: "null";
            case CEmptyArray:
                final element = switch (DefaultArgExpander.withoutNull(targetType)) {
                    case TInst(c, params) if (c.get().name == "Array" && params.length > 0): types.of(params[0]);
                    case TAbstract(a, params) if (a.get().name == "ReadOnlyArray" && params.length > 0): types.of(params[0]);
                    case TType(_, params) if (params.length > 0): types.of(params[0]);
                    case _: "dynamic";
                };
                "<" + element + ">[]";
            case CEmptyMap:
                final mapParams = switch (DefaultArgExpander.withoutNull(targetType)) {
                    case TType(def, params) if (def.get().name == "Map" && params.length == 2): params;
                    case TAbstract(def, params) if (def.get().pack.join(".") == "haxe.ds"
                        && def.get().name == "Map"
                        && params.length == 2): params;
                    case _: [];
                };
                mapParams.length == 2 ? "<" + types.of(mapParams[0]) + ", " + types.of(mapParams[1]) + ">{}" : "<dynamic, dynamic>{}";
            case CPositiveInfinity: "double.infinity";
            case CNegativeInfinity: "-double.infinity";
            case CEnum(enumRef, enumField):
                final en = enumRef.get();
                final prefix = imports.value(en.module, en.name);
                final head = prefix.length > 0 ? prefix + "." + en.name : en.name;
                isValueEnum(en) ? head + "." + DartDecl.lowerFirst(enumField.name) : (prefix.length > 0 ? prefix + "." : "") + en.name + enumField.name + "()";
            case CParameterRead(name):
                // Spec 22, Evaluation ordering: a read of an earlier coalescing
                // parameter resolves through that parameter's own default, so
                // the raw nullable binding wraps in its default here.
                final earlier = currentClass != null
                    && currentField != null ? (currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField,
                        currentLocalName, name) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, name)) : null;
                earlier != null ? "(" + name + " ?? " + coalescingDefaultText(earlier, targetType) + ")" : name;
            case CInstanceFieldRead(name): "this." + name;
            case CLocalRead(name): name;
            case CFieldAccess(CParameterRead(staticPath), ""): coalescingStaticFieldText(staticPath);
            case CFieldAccess(receiver, fieldName): coalescingDefaultText(receiver, targetType) + "." + fieldName;
            case CMethodCall(receiver, methodName, args):
                coalescingDefaultText(receiver, targetType)
                + "."
                + methodName
                + "("
                + [for (a in args) coalescingDefaultText(a, targetType)].join(", ") + ")";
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
                + opStr(op)
                + " "
                + coalescingDefaultText(right, targetType);
            case CConstructorCall(modulePath, className, args):
                final prefix = imports.value(modulePath, className);
                (prefix.length > 0 ? prefix + "." : "")
                    + className
                    + "("
                    + completeCoalescingCallArgs(modulePath, "new", className, args, targetType).join(", ")
                    + ")";
        };
    }

    /** Explicit arguments plus the callee's omitted-parameter defaults; a dart signature carries no defaults. */
    function completeCoalescingCallArgs(modulePath:String, fieldName:String, className:Null<String>, args:Array<DefaultArgExpander.CoalescingDefaultValue>,
            targetType:Type):Array<String> {
        final rendered = [for (a in args) coalescingDefaultText(a, targetType)];
        final omitted = DefaultArgExpander.omittedCallDefaults(modulePath, fieldName, args.length, className);
        if (omitted != null) {
            if (fieldName == "new") {
                // Slice the leading slots from omittedCallDefaults' full list;
                // its module-and-class resolution is the proven Kotlin shape.
                final allDefaults = DefaultArgExpander.omittedCallDefaults(modulePath, "new", 0, className);
                final prefix = allDefaults == null ? null : allDefaults.slice(0, allDefaults.length - args.length);
                if (prefix != null)
                    return [for (o in prefix) coalescingDefaultText(o.value, o.type)].concat(rendered);
            }
            for (o in omitted)
                rendered.push(coalescingDefaultText(o.value, o.type));
        }
        return rendered;
    }

    function coalescingStaticCallText(modulePath:String, className:String, methodName:String, args:Array<DefaultArgExpander.CoalescingDefaultValue>,
            targetType:Type):String {
        if (modulePath == "std.SortedSet" && methodName == "builder")
            return runtimeQualified("SortedTable.setBuilder") + "(" + [for (a in args) coalescingDefaultText(a, targetType)].join(", ") + ")";
        if (modulePath == "std.SortedMap" && methodName == "builder") {
            // The builder factory cannot infer its value parameter from the
            // comparator; spell both from the coalescing target's map type
            // and synthesize the comparator from the key type.
            final params = switch (DefaultArgExpander.withoutNull(targetType)) {
                case TInst(c, ps) if (ps.length == 2 && (c.get().name == "SortedMap" || c.get().name == "SortedMapBuilder")): ps;
                case _: [];
            };
            final renderedArgs = [for (a in args) coalescingDefaultText(a, targetType)];
            if (renderedArgs.length == 0 && params.length == 2)
                renderedArgs.push(sortedComparator(params[0], Context.currentPos()));
            return runtimeQualified("SortedTable.mapBuilder")
                + (params.length == 2 ? "<" + types.of(params[0]) + ", " + types.of(DefaultArgExpander.withoutNull(params[1])) + ">" : "")
                + "("
                + renderedArgs.join(", ")
                + ")";
        }
        final resolved = tryResolveTypePath(modulePath + "." + className);
        final target = switch (resolved) {
            case TInst(clsRef, _):
                final cls = clsRef.get();
                // A private static lowers under its `_`-prefixed Dart name
                // (feature spec 27). Cross-library inlining of a private
                // static is skipped by the caller (the value passes
                // through), so this path only renders same-module or
                // public references where the underscored name is valid.
                final field = findStaticField(cls, methodName);
                final dartName = (field != null && !field.isPublic && !field.meta.has(":allow"))
                    ? "_" + methodName : methodName;
                staticRef(cls, dartName);
            case _: null;
        };
        if (target != null)
            return target + "(" + completeCoalescingCallArgs(modulePath, methodName, className, args, targetType).join(", ") + ")";
        final prefix = imports.value(modulePath, className);
        return (prefix.length > 0 ? prefix + "." : "") + className + "." + methodName + "("
            + completeCoalescingCallArgs(modulePath, methodName, className, args, targetType).join(", ") + ")";
    }

    function coalescingStaticFieldText(path:String):String {
        final parts = path.split(".");
        if (parts.length < 2)
            return path;
        final fieldName = parts[parts.length - 1];
        final typePath = parts.slice(0, parts.length - 1).join(".");
        try {
            final resolvedPath = tryResolveTypePath(typePath);
            if (resolvedPath != null) {
                return switch (resolvedPath) {
                    case TInst(clsRef, _): staticRef(clsRef.get(), fieldName);
                    case TAbstract(absRef, _):
                        final abs = absRef.get();
                        final prefix = imports.value(abs.module, abs.name);
                        (prefix.length > 0 ? prefix + "." : "") + abs.name + "." + fieldName;
                    case _: path;
                };
            }
        } catch (_:Dynamic) {}
        return path;
    }

    function tryResolveTypePath(path:String):Null<Type> {
        try {
            return Context.getType(path);
        } catch (_:Dynamic) {}
        if (currentClass != null) {
            final candidates = [currentClass.module + "." + path, currentClass.pack.join(".") + "." + path];
            for (candidate in candidates) {
                if (candidate.length == 0)
                    continue;
                try {
                    return Context.getType(candidate);
                } catch (_:Dynamic) {}
            }
        }
        return null;
    }

    static function opStr(op:Binop):String {
        return switch (op) {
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
            case OpBoolAnd: "&&";
            case OpBoolOr: "||";
            case OpShl: "<<";
            case OpShr: ">>";
            case OpXor: "^";
            case _: "?";
        };
    }

    function coalescingDefaultTextFor(site:{parameter:String, defaultExpr:TypedExpr, valueExpr:TypedExpr}):String {
        if (currentClass != null && currentField != null) {
            final value = currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, currentLocalName,
                site.parameter) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, site.parameter);
            if (value != null) {
                return coalescingDefaultText(value, DefaultArgExpander.withoutNull(site.valueExpr.t));
            }
        }
        return expr(site.defaultExpr);
    }

    // ------------------------------------------------------------------
    // Function bodies
    // ------------------------------------------------------------------

    public function functionBody(cls:ClassType, f:ClassFuncData, depth:Int = 2):Array<String> {
        flowPromotedNonNull.clear();
        if (f.expr == null) {
            Context.error("function field has no body to lower", f.field.pos);
        }
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        currentReturnType = switch (Context.follow(f.field.type)) {
            case TFun(_, ret): ret;
            case _: null;
        };
        currentResultParams = DartType.stdResultParams(currentReturnType);
        unboxedResultLocals.clear();
        currentFunctionReturnsNullable = switch (Context.follow(f.field.type)) {
            case TFun(_, ret): isNullLeafType(ret);
            case _: false;
        };
        nonNullLocals.clear();
        nonNullOptionalParams.clear();
        classValueAliasLocals.clear();
        classValueAliasReadAsValue.clear();
        assignScopedLocalNames(f);
        // Coalescing defaults are materialized by every Dart call site. Their
        // optional signature slots therefore carry a concrete value throughout
        // the Haxe method body, even when the typed read has already lost the
        // Null wrapper.
        for (a in f.args) {
            if (DefaultArgExpander.coalescingDefaultAt(cls, f.field.name, a.index) != null && a.tvar != null) {
                nonNullLocals.set(a.tvar.id, true);
                nonNullOptionalParams.set(a.tvar.id, true);
            }
        }

        scanLocals(f.expr);
        scanClassValueAliasReads(f.expr);
        final bodyStmts = statementsOf(f.expr);
        final returnsValue = currentReturnType != null && !switch (Context.follow(currentReturnType)) {
            case TAbstract(a, _) if (a.get().name == "Void"): true;
            case _: false;
        };
        final normalizedStmts = if (returnsValue && bodyStmts.length > 0 && tailEndsWithSwitch(bodyStmts[bodyStmts.length - 1])) {
            final copy = bodyStmts.copy();
            copy[copy.length - 1] = wrapTailSwitchAsReturn(copy[copy.length - 1]);
            copy;
        } else {
            bodyStmts;
        };
        final result = blockLines(normalizedStmts, depth, true);
        currentReturnType = null;
        currentResultParams = null;
        return result;
    }

    function tailEndsWithSwitch(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TSwitch(subj, cases, def):
                final unwrapped = stripWrap(subj);
                final se = switch (unwrapped.expr) {
                    case TEnumIndex(inner): inner;
                    case _: unwrapped;
                };
                if (switch (Context.follow(se.t)) {
                    case TEnum(r, _) if (DartType.isStdResultEnum(r.get())): true;
                    case _: false;
                }) return false;
                final arms = [for (c in cases) c.expr];
                if (def != null) arms.push(def);
                if (arms.length == 0) return false;
                for (arm in arms) {
                    if (TerminationAnalysis.alwaysTerminates(arm)) continue;
                    final inner = switch (stripWrap(arm).expr) {
                        case TBlock(ss) if (ss.length > 0): ss[ss.length - 1];
                        case _: arm;
                    };
                    final isVoid = switch (Context.follow(inner.t)) {
                        case TAbstract(a, _) if (a.get().name == "Void"): true;
                        case _: false;
                    };
                    if (isVoid) return false;
                }
                true;
            case TBlock(inner) if (inner.length > 0): tailEndsWithSwitch(inner[inner.length - 1]);
            case _: false;
        };
    }

    function wrapTailSwitchAsReturn(e:TypedExpr):TypedExpr {
        return switch (stripWrap(e).expr) {
            case TSwitch(_, _, _):
                {expr: TReturn(e), pos: e.pos, t: e.t};
            case TBlock(inner) if (inner.length > 0):
                final copy = inner.copy();
                copy[copy.length - 1] = wrapTailSwitchAsReturn(copy[copy.length - 1]);
                {expr: TBlock(copy), pos: e.pos, t: e.t};
            case _: e;
        };
    }

    /** Body lowering for a member declared on a value wrapper. */
    public function valueTypeFunctionBody(cls:ClassType, f:ClassFuncData, fieldName:String):Array<String> {
        final abs = ValueTypeSupport.markedAbstractOfClass(cls);
        final op = abs == null ? null : ValueTypeSupport.operatorOf(abs, f.field);
        if (op != null) {
            if (f.args.length > 0)
                bindLocalName(f.args[0].tvar, fieldName);
            if (f.args.length > 1)
                bindLocalName(f.args[1].tvar, "other");
        } else if (ValueTypeSupport.hasReceiver(f.field) && f.args.length > 0) {
            bindLocalName(f.args[0].tvar, fieldName);
        }
        return functionBody(cls, f, 2);
    }

    /** Drops Haxe's synthetic representation assignment from a validating factory. */
    public function valueTypeConstructorBody(cls:ClassType, f:ClassFuncData):Array<String> {
        if (f.expr == null)
            Context.error("value type constructor has no body to lower", f.field.pos);
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        nonNullLocals.clear();
        assignScopedLocalNames(f);
        scanLocals(f.expr);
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
        Constructor emission pieces: assignments of `this.field` to their
        own parameter become initializing formals (keyed by parameter
        name), the remaining field assignments become the initializer
        list, the super call is kept apart so it renders last (Dart only
        allows the superinitializer at the end of the list), and the rest
        keeps statement form (Dart forbids assigning a final field in the
        constructor body).
    **/
    public function constructorParts(cls:ClassType, f:ClassFuncData):{
        formalFields:Map<String, String>,
        fieldInits:Array<String>,
        superCall:Null<String>,
        body:Array<String>
    } {
        if (f.expr == null) {
            Context.error("constructor has no body to lower", f.field.pos);
        }
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        assignScopedLocalNames(f);
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        scanLocals(f.expr);
        final constructorLocals = constructorLocalNames(f.expr, f);
        final formalFields = new Map<String, String>();
        final fieldInits:Array<String> = [];
        var superCall:Null<String> = null;
        final body:Array<String> = [];
        // Pipeline expansion emits counted-map allocation and loop as a pair;
        // run the same Dart fill fusion here as in ordinary statement blocks.
        final statements = statementsOf(f.expr);
        // Count direct parameter-to-field assignments before selecting
        // initializing formals. A parameter assigned to multiple fields must
        // remain named so every initializer is preserved.
        final parameterFields = new Map<String, Array<String>>();
        for (stmt in statements)
            switch (stmt.expr) {
                case TBinop(OpAssign, target, value):
                    switch (stripWrap(target).expr) {
                        case TField({expr: TConst(TThis)}, FInstance(owner, _, cf)):
                            final param = paramLocalOf(value, f);
                            if (param != null) {
                                final field = memberName(owner.get().module, cf, stmt.pos);
                                var fields = parameterFields.get(param);
                                if (fields == null) {
                                    fields = [];
                                    parameterFields.set(param, fields);
                                }
                                if (fields.indexOf(field) < 0)
                                    fields.push(field);
                            }
                        case _:
                    }
                case _:
            }
        var statementIndex = 0;
        while (statementIndex < statements.length) {
            // The expander's counted loop is flat in a constructor body. Pack
            // its counter, bound, and while siblings only for fillFusion.
            var fillStatements = statements;
            var fillIndex = statementIndex;
            var packedLoop = false;
            if (statementIndex + 3 < statements.length) {
                final loop = intervalCore(statements[statementIndex + 1], statements[statementIndex + 2], statements[statementIndex + 3]);
                if (loop != null) {
                    final grouped:TypedExpr = {
                        expr: TBlock([
                            statements[statementIndex + 1],
                            statements[statementIndex + 2],
                            statements[statementIndex + 3]
                        ]),
                        pos: statements[statementIndex + 1].pos,
                        t: statements[statementIndex + 3].t
                    };
                    fillStatements = [statements[statementIndex], grouped];
                    fillIndex = 0;
                    packedLoop = true;
                }
            }
            final fused = fillFusion(fillStatements, fillIndex, 2, packedLoop ? [
                statements[statementIndex + 1],
                statements[statementIndex + 2],
                statements[statementIndex + 3]
            ] : null);
            if (fused != null) {
                for (line in terminated(fused))
                    body.push(line);
                statementIndex += packedLoop ? 4 : 2;
                continue;
            }
            final stmt = statements[statementIndex];
            switch (stmt.expr) {
                case TBinop(OpAssign, target, value):
                    switch (stripWrap(target).expr) {
                        case TField({expr: TConst(TThis)}, FInstance(owner, _, cf)):
                            final coalescing = coalescingSiteFor(value);
                            if (coalescing != null) {
                                for (l in stmtLines(stmt, 2))
                                    body.push(l);
                                statementIndex++;
                                continue;
                            }
                            // A private field initializes under its
                            // `_`-prefixed Dart name (feature spec 27).
                            final field = memberName(owner.get().module, cf, stmt.pos);
                            final param = paramLocalOf(value, f);
                            final valueText = expr(value);
                            if (param != null && parameterFields.exists(param) && parameterFields.get(param).length == 1) {
                                // An optional parameter initializing a
                                // non-nullable field must not use the
                                // initializing formal: Dart's `[this.field]`
                                // gives the field an implicit null default,
                                // which a non-nullable field rejects. Keep
                                // the field non-nullable and initialize it in
                                // the body with the type's empty default.
                                final fieldType = cf.get().type;
                                final paramOptional = DefaultArgExpander.isOptionalDefaultAt(cls, f.field.name, paramIndex(f, param));
                                if (paramOptional && !PolicyQueries.isNullableType(fieldType)) {
                                    final defaultText = isArrayType(fieldType) ? emptyArrayText(fieldType) : "null";
                                    fieldInits.push(field + " = (" + valueText + " ?? " + defaultText + ")!");
                                } else {
                                    formalFields.set(param, field);
                                    // The initializing formal `this.field` makes
                                    // the field name the body's binding for the
                                    // parameter, so body references render the
                                    // field name (feature spec 27 privacy).
                                    final tvar = paramTvarOf(param, f);
                                    if (tvar != null)
                                        bindLocalName(tvar, field);
                                }
                            } else if (param != null && parameterFields.exists(param) && parameterFields.get(param).length > 1) {
                                fieldInits.push(field + " = " + valueText);
                            } else if (mentionsConstructorLocalExpr(value, constructorLocals) || mentionsThisExpr(value)) {
                                for (l in stmtLines(stmt, 2))
                                    body.push(l);
                                statementIndex++;
                                continue;
                            } else {
                                fieldInits.push(field + " = " + valueText);
                            }
                        case _:
                            for (l in stmtLines(stmt, 2))
                                body.push(l);
                    }
                case TCall({expr: TConst(TSuper)}, args):
                    superCall = "super(" + [for (a in args) expr(a)].join(", ") + ")";
                case _:
                    for (l in stmtLines(stmt, 2))
                        body.push(l);
            }
            statementIndex++;
        }
        return {
            formalFields: formalFields,
            fieldInits: fieldInits,
            superCall: superCall,
            body: body
        };
    }

    /**
        Instance fields a constructor initializes through a coalescing
        site in the body. Dart's definite-assignment analysis credits
        field formals and initializer-list entries only, so those
        fields declare `late` (feature spec 22).
    **/
    public function coalescedBodyFields(cls:ClassType, funcFields:Array<ClassFuncData>):Map<String, Bool> {
        final out = new Map<String, Bool>();
        final savedClass = currentClass;
        final savedField = currentField;
        final savedLocal = currentLocalName;
        currentClass = cls;
        currentField = "new";
        currentLocalName = null;
        for (f in funcFields) {
            if (f.field.name != "new" || f.expr == null) {
                continue;
            }
            final constructorLocals = constructorLocalNames(f.expr, f);
            for (stmt in statementsOf(f.expr)) {
                coalescedBodyFieldsWalk(stmt, f, constructorLocals, out);
            }
        }
        currentClass = savedClass;
        currentField = savedField;
        currentLocalName = savedLocal;
        return out;
    }

    /**
        Recursively walk constructor-body statements to find field
        assignments inside control flow (TIf, TBlock). The top-level
        switch in coalescedBodyFields only matches TBinop; default-arg
        expansion emits TIf blocks whose branches assign fields into the
        constructor body (feature spec 22).
    **/
    function coalescedBodyFieldsWalk(stmt:TypedExpr, cf:ClassFuncData, constructorLocals:Map<String, Bool>, out:Map<String, Bool>):Void {
        switch (stmt.expr) {
            case TBinop(OpAssign, target, value):
                switch (stripWrap(target).expr) {
                    case TField({expr: TConst(TThis)}, FInstance(_, _, fieldRef)):
                        out.set(fieldRef.get().name, true);
                    case _:
                }
            case TIf(_, t, el):
                if (t != null) coalescedBodyFieldsWalk(t, cf, constructorLocals, out);
                if (el != null) coalescedBodyFieldsWalk(el, cf, constructorLocals, out);
            case TBlock(stmts):
                for (inner in stmts)
                    coalescedBodyFieldsWalk(inner, cf, constructorLocals, out);
            case _:
        }
    }

    /** Collect names declared in the constructor, including pipeline temporaries. */
    function constructorLocalNames(e:TypedExpr, f:ClassFuncData):Map<String, Bool> {
        final out:Map<String, Bool> = [];
        function walk(x:TypedExpr):Void {
            switch (x.expr) {
                case TVar(v, _):
                    if (v.name != "`") {
                        out.set(v.name, true);
                        if (v.name == "_")
                            out.set("_i", true);
                    }
                case _:
            }
            TypedExprTools.iter(x, walk);
        }
        walk(e);
        return out;
    }

    /** Whether a typed value reads a name introduced in the constructor body. */
    function mentionsConstructorLocalExpr(e:TypedExpr, locals:Map<String, Bool>):Bool {
        var found = false;
        function walk(x:TypedExpr):Void {
            switch (x.expr) {
                case TLocal(v) if (locals.exists(v.name)):
                    found = true;
                case _:
            }
            if (!found)
                TypedExprTools.iter(x, walk);
        }
        walk(e);
        return found;
    }

    /** Whether a typed value references `this` (disallowed in Dart initializer lists). */
    function mentionsThisExpr(e:TypedExpr):Bool {
        var found = false;
        function walk(x:TypedExpr):Void {
            switch (x.expr) {
                case TConst(TThis):
                    found = true;
                case _:
            }
            if (!found)
                TypedExprTools.iter(x, walk);
        }
        walk(e);
        return found;
    }

    /** The constructor parameter a bare local reads, or null when the value is not one. */
    function paramLocalOf(e:TypedExpr, f:ClassFuncData):Null<String> {
        return switch (stripWrap(e).expr) {
            case TLocal(v):
                for (a in f.args) {
                    if (a.name == v.name) {
                        return v.name;
                    }
                }
                null;
            case _: null;
        };
    }

    /** The TVar of the parameter named `name`, or null when absent. */
    function paramTvarOf(name:String, f:ClassFuncData):Null<TVar> {
        for (a in f.args) {
            if (a.name == name) {
                return a.tvar;
            }
        }
        return null;
    }

    /** The argument index of the parameter named `name`, or -1 when absent. */
    function paramIndex(f:ClassFuncData, name:String):Int {
        for (a in f.args) {
            if (a.name == name) {
                return a.index;
            }
        }
        return -1;
    }

    // ------------------------------------------------------------------
    // Statements
    // ------------------------------------------------------------------

    function statementsOf(e:TypedExpr):Array<TypedExpr> {
        return PolicyQueries.statementsOf(e);
    }

    function stmtLines(e:TypedExpr, depth:Int):Array<String> {
        return terminated(stmtLinesRaw(e, depth));
    }

    /**
        Statement termination: every line of a lowered statement ends on
        its own terminator. Openers, closers, case labels, and
        continuation commas already end on one; everything else takes a
        semicolon.
    **/
    function terminated(lines:Array<String>):Array<String> {
        for (i in 0...lines.length) {
            final t = StringTools.rtrim(lines[i]);
            if (t.length == 0) {
                continue;
            }
            final c = t.charAt(t.length - 1);
            if (c == "{" || StringTools.ltrim(t) == "}" || c == ";" || c == ":" || c == ",") {
                continue;
            }
            lines[i] = t + ";";
        }
        return lines;
    }

    function stmtLinesRaw(e:TypedExpr, depth:Int):Array<String> {
        switch (e.expr) {
            case TVar(v, init) if (init != null && isTryRegion(init)):
                return tryBindingLines(v, init, depth);
            case TVar(v, init) if (init != null && isStringBufToStringCall(init)):
                return stringBufToStringBindingLines(v, stripWrap(init), depth);
            case TVar(v, init) if (init != null && isDeadClassValueBinding(v, init)):
                // A statics-only class lowers to top-level functions of
                // its library; a local bound to the class value is a
                // typing-time alias whose every use lowers through the
                // flattened function names. The binding itself has no
                // Dart lowering (there is no class object to name), so
                // it drops.
                return [];
            case TVar(v, init) if (init != null && isSwitch(init)):
                final propLines = tryResultPropBindingLines(v, init, depth);
                if (propLines != null) {
                    return propLines;
                }
                final target:TypedExpr = {expr: TLocal(v), t: v.t, pos: init.pos};
                // Definite initialization assigns it on every path before use.
                final out = [indent(depth) + types.of(v.t) + " " + localName(v)];
                for (l in switchAssign(target, init, depth))
                    out.push(l);
                return out;
            case TVar(v, init) if (init != null):
                final blockPropLines = tryResultPropBlockBindingLines(v, init, depth);
                if (blockPropLines != null) {
                    return blockPropLines;
                }
                DartExpr.emissionTrace("TVAR", localName(v), e.pos);
                if (isNonNullNormalization(init) && !isNullLeafType(v.t))
                    nonNullLocals.set(v.id, true);
                // (DeclarationPromotion) dart promotes a local whose
                // initializer cannot carry null: the declared nullable
                // annotation does not matter, the promoted type holds from
                // the declaration until a possibly-null assignment, and a
                // later assignment in the function kills it. A second "!"
                // after such a declaration reports no effect. Minimal probe:
                // /tmp/warnstd/promo/t5.dart P1 (t9.dart P10: reassignment
                // kills it, hence the mutated guard).
                // A local whose initializer Dart has already promoted (a
                // null-guarded local read) is itself non-null from the
                // declaration onward, even when the initializer's static
                // type is nullable: a bare "final x = init" carries the
                // promoted type even under a nullable annotation. The type
                // test below cannot see that promotion, so a later read
                // gained an "!" dart reports as having no effect
                // (unnecessary_non_null_assertion).
                // (DeclarationPromotionFromPromotedInit)
                final initDartPromoted = flowPromotedLocal(init);
                if (!mutated.exists(v.id)
                    && (initDartPromoted
                        || (!isNullLeafType(init.t) && !optionalValued(init)
                            && !nullableValue(init) && !isNullLiteral(init))))
                    flowPromotedNonNull.set(v.id, true);
                final kw = mutated.exists(v.id) ? "var" : "final";
                final coalescing = coalescingSiteFor(init);
                // One initializer cannot carry its type to Dart's
                // inference: a bare null infers Null and rejects the
                // later value assignment. The declaration names the
                // nullable type instead; a named type carries no
                // keyword when the binding reassigns.
                if (coalescing != null || isNullLeafType(v.t)) {
                    final head = kw == "final" ? "final " : "";
                    final coalescingValue = coalescing == null ? null : (currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass,
                        currentField, currentLocalName,
                        coalescing.parameter) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, coalescing.parameter));
                    // A coalescing site with a non-null default (a
                    // normalization source or a registered field default)
                    // yields a non-null value; narrow the local so Dart
                    // accepts it where a String is demanded.
                    final localType = if (coalescing != null && coalescingValue == null && !isNullLeafType(coalescing.defaultExpr.t))
                        DefaultArgExpander.withoutNull(v.t)
                    else if (coalescingValue != null)
                        DefaultArgExpander.coalescingLocalType(coalescingValue, v.t)
                    else if (!mutated.exists(v.id) && (!isNullLeafType(init.t)
                        || guardedTernaryNonNullInit(init)
                        || flowPromotedLocal(init))
                        && EnumQueryExpander.markerKind(init) != QLookup)
                        // Haxe already narrowed the initializer (a null-guard
                        // ternary types as the non-null element), but Dart does
                        // not promote a final local declared with an explicit
                        // nullable annotation, so a later use fails E_nullable.
                        // Declare the non-null element instead. (FinalLocalPromotion)
                        // A read of a local the emitter already declared non-null
                        // carries the same proof: `final dRef = maxStretch` must
                        // not name a nullable type while `maxStretch` itself
                        // renders non-null. (PromotedLocalInitializer)
                        DefaultArgExpander.withoutNull(v.t)
                    else
                        v.t;
                    if (!isNullLeafType(localType)) {
                        if (coalescing != null)
                            nonNullLocals.set(v.id, true);
                        // (DeclaredNonNullLocal) The declaration names a
                        // non-nullable type, so Dart's static type already
                        // proves the local non-null while it stays unassigned:
                        // a later "!" on it reports no effect.
                        if (!mutated.exists(v.id))
                            flowPromotedNonNull.set(v.id, true);
                    } else {
                        optionalInferred.set(v.id, true);
                    }
                    var initText = switch (init.expr) {
                        case TFunction(fn):
                            if (DartType.isStdResultType(fn.t)) {
                                directResultLocals.set(v.id, true);
                            }
                            functionLiteralNamed(v.name, fn);
                        default: expr(init);
                    };
                    if (isIntOrLongType(emittedType(init)) && isFloatType(v.t))
                        initText = intToFloatText(initText);
                    return [
                        indent(depth) + head + types.of(localType) + " " + localName(v) + " = " + initText
                    ];
                }
                var initText = switch (init.expr) {
                    case TFunction(fn):
                        if (DartType.isStdResultType(fn.t)) {
                            directResultLocals.set(v.id, true);
                        }
                        functionLiteralNamed(v.name, fn);
                    default:
                        if (DartType.isStdResultType(v.t) && !unboxedResultLocals.exists(v.id) && isResultReturningCall(init)) {
                            materializeResultCall(init);
                        } else {
                            final rendered = representationText(init);
                            if (!isNullLeafType(v.t) && (isNullLeafType(init.t) || nullableValue(init))) {
                                switch (stripWrap(init).expr) {
                                    case TLocal(iv) if (mutated.exists(iv.id) && !StringTools.endsWith(rendered, "!")):
                                        rendered + "!";
                                    case _:
                                        rendered;
                                }
                            } else {
                                rendered;
                            }
                        }
                };
                if (isFloatType(v.t) && (StringTools.endsWith(initText, ").floor()") || StringTools.endsWith(initText, ").ceil()") || StringTools.endsWith(initText, ").round()"))) {
                    final dot = initText.lastIndexOf(".");
                    initText = initText.substr(0, dot + 1) + initText.substr(dot + 1, initText.length - dot - 3) + "ToDouble()";
                }
                if (isIntOrLongType(emittedType(init)) && isFloatType(v.t))
                    initText = intToFloatText(initText);
                if (mutated.exists(v.id) && switch (Context.follow(v.t)) { case TEnum(_, _): true; case _: false; })
                    return [indent(depth) + types.of(v.t) + " " + localName(v) + " = " + initText];
                return [indent(depth) + kw + " " + localName(v) + " = " + initText];
            case TVar(v, _):
                // A declaration without initializer: definite
                // initialization assigns it on every path before use.
                return [indent(depth) + types.of(v.t) + " " + localName(v)];
            case TBlock(stmts):
                final out = [indent(depth) + "{"];
                for (l in blockLines(stmts, depth + 1, true))
                    out.push(l);
                out.push(indent(depth) + "}");
                return out;
            case TIf(c, t, f):
                final guarded = nullGuardLocal(c);                // (DeadNullGuard) A null comparison on a local Dart already sees
                // as non-null is statically false, so the then-arm is
                // unreachable and the statement has no effect. Dropping it keeps
                // the analyzer's unnecessary_null_comparison and dead_code quiet
                // after a declaration narrowing made the local non-null.
                if (guarded != null && f == null && !isNotNullGuard(c)
                    && promotionSafe(guarded)
                    && (flowPromotedNonNull.exists(guarded.id) || nonNullLocals.exists(guarded.id)))
                    return [];
                if (guarded != null && isNotNullGuard(c)) {
                    final wasProven = nonNullLocals.exists(guarded.id);
                    if (f == null) {
                        nonNullLocals.set(guarded.id, true);
                        final lines = ifLines(c, t, f, depth);
                        if (!wasProven)
                            nonNullLocals.remove(guarded.id);
                        return lines;
                    }
                    // (GuardThenArmWithElse) The proven arm of a not-null guard
                    // promotes the local in Dart's flow whether or not an else
                    // follows; the promotion must not leak into the else arm.
                    return ifLines(c, t, f, depth, wasProven ? null : guarded);
                }
                final lines = ifLines(c, t, f, depth);
                // (GuardReturnPromotion) `if (x == null)` whose then arm
                // always exits promotes x for every statement after the if:
                // the null path never reaches them. The mutated guard mirrors
                // a later assignment killing the promotion. Minimal probes:
                // /tmp/warnstd/promo/t5.dart P2/P7/P8, t9.dart P9 (not-null
                // guard with a terminating else arm).
                if (guarded != null && f == null && !isNotNullGuard(c)
                    && promotionSafe(guarded) && branchTerminates(t))
                    flowPromotedNonNull.set(guarded.id, true);
                // (OrGuardReturnPromotion) A chain guard whose null case exits
                // leaves the local non-null after the if, even though
                // nullGuardLocal cannot match the whole condition.
                final orGuarded = nullGuardLocalAny(c);
                if (orGuarded != null && f == null && branchTerminates(t)
                    && promotionSafe(orGuarded) && branchRenderDepth == 0) {
                    flowPromotedNonNull.set(orGuarded.id, true);
                    nonNullLocals.set(orGuarded.id, true);
                }
                // A null-defaulting branch promotes its local after the
                // branch only when the then arm exits: on a fall-through
                // path the local may still be null, so promoting it here
                // suppressed the required `!` downstream
                // (unchecked_use_of_nullable_value). Probe:
                // tests/haxe/dc-null-guard-fallthrough (p2 vs p7).
                // A later re-assignment kills the promotion the same way
                // it kills flowPromotedNonNull above: markMutated runs in
                // the scanLocals pre-pass, before this render-time write,
                // so the pre-pass removal cannot undo it and the gate has
                // to consult `mutated` here (GuardThenReassign). Probe:
                // tests/haxe/dc-null-guard-fallthrough p8/p10.
                if (guarded != null && f == null && !isNotNullGuard(c)
                    && promotionSafe(guarded) && branchTerminates(t)
                    && branchRenderDepth == 0)
                    nonNullLocals.set(guarded.id, true);
                // (NullArmAssignPromotion) if (x == null) { x = nonNull; ... }
                // assigns the null path a non-null value and falls through, so x
                // is non-null after the if even when the arm does not end in a
                // return and even though x was assigned earlier.
                if (guarded != null && f == null && !isNotNullGuard(c)
                    && promotionSafe(guarded) && !branchTerminates(t)
                    && armAssignsNonNull(t, guarded) && branchRenderDepth == 0) {
                    flowPromotedNonNull.set(guarded.id, true);
                    nonNullLocals.set(guarded.id, true);
                }
                // (NullDefaultAssignPromotion) if (x == null) x = default
                // assigns a non-null value on the null path and falls
                // through, so x is definitely non-null after the if, even
                // when x was mutated earlier in the function.
                if (guarded != null && f == null && !isNotNullGuard(c)
                    && nullDefaultsBranch(t, guarded))
                    nonNullLocals.set(guarded.id, true);
                return lines;
            case TWhile(c, b, true):
                // Promotions recorded inside the body die at the back edge:
                // dart restarts each iteration from the pre-loop state.
                // (PromotionMergeReset)
                final savedLoopPromoted = flowPromotedNonNull.copy();
                final out = [indent(depth) + "while (" + conditionText(c) + ") {"];
                branchRenderDepth++;
                for (l in blockLines(statementsOf(b), depth + 1, true))
                    out.push(l);
                branchRenderDepth--;
                flowPromotedNonNull.clear();
                for (k in savedLoopPromoted.keys())
                    flowPromotedNonNull.set(k, savedLoopPromoted.get(k));
                out.push(indent(depth) + "}");
                return out;
            case TWhile(_, _, false):
                return fail(e, "do-while has no lowering in the subset");
            case TReturn(ret) if (ret != null && isTryRegion(ret)):
                return tryReturnLines(ret, depth);
            case TReturn(ret) if (ret != null && isStringBufToStringCall(ret)):
                return stringBufToStringReturnLines(stripWrap(ret), depth);
            case TReturn(ret) if (ret == null):
                return [indent(depth) + "return"];
            case TReturn(ret):
                if (currentResultParams != null) {
                    final rLines = resultReturnLines(ret, depth);
                    if (rLines != null) {
                        return rLines;
                    }
                }
                final inner = stripWrap(ret);
                switch (inner.expr) {
                    case TSwitch(_, _, _):
                        return switchReturn(inner, depth);
                    case _:
                        var rendered = representationText(ret);
                        if (isIntOrLongType(emittedType(ret)) && isFloatType(currentReturnType))
                            rendered = intToFloatText(rendered);
                        final nonNullReturn = switch (inner.expr) {
                            case TLocal(v): nonNullLocals.exists(v.id) || flowPromotedNonNull.exists(v.id);
                            case _: false;
                        };
                        // A function that declares a nullable return already
                        // accepts null, so an assertion at its return can only
                        // throw; every arm, including the optional-inferred
                        // local one, is gated on a non-null return type.
                        // (NullableReturnNoAssert)
                        DartExpr.emissionTrace("RETURN", "return " + rendered, e.pos);
                        return [
                            indent(depth) + "return " + (!currentFunctionReturnsNullable
                                && (optionalValued(ret)
                                    || (isNullLeafType(ret.t) && !isLocalExpr(ret) && !isNullLiteral(ret)))
                                && !nonNullReturn ? rendered
                                + "!" : rendered)
                        ];
                }
            case TThrow(x):
                return [indent(depth) + "throw " + expr(x)];
            case TTry(body, catches) if (catches.length == 1):
                return tryStatementLines(body, catches[0], depth);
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
            case TSwitch(_, _, _):
                return switchStatement(e, depth);
            case TBinop(OpAssign, target, value) if (isSwitch(value)):
                return switchAssign(target, value, depth);
            case TBinop(OpAssign, l, r):
                DartExpr.emissionTrace("ASSIGN", expr(l), e.pos);
                final map = mapAssignment(l);
                var rText = expr(r);
                if (map == null && isIntOrLongType(emittedType(r)) && isFloatType(l.t))
                    rText = intToFloatText(rText);
                // A nullable value assigned to a non-nullable target (an
                // array element or a field) unwraps; Haxe narrowed the
                // value in the enclosing branch, but Dart does not promote
                // a field access across the null check.
                if (map == null && nullableValue(r) && !isNullLeafType(l.t))
                    rText = requiredValueText(r);
                if (map == null) {
                    switch (stripWrap(l).expr) {
                        case TLocal(v):
                            // (AssignedNonNullPromotion) Dart promotes a local
                            // assigned a non-null value, and un-promotes it on a
                            // nullable assignment; mirror that so a following
                            // "!" in the same block is not emitted.
                            if (!isNullLeafType(r.t) && !nullableValue(r) && !isNullLiteral(r))
                                flowPromotedNonNull.set(v.id, true);
                            else
                                flowPromotedNonNull.remove(v.id);
                        case _:
                    }
                    final growth = arrayGrowthGuardLine(l, depth);
                    if (growth != null) {
                        return [growth, indent(depth) + assignTarget(l) + " = " + rText];
                    }
                }
                final target = map == null ? assignTarget(l) + " = " : expr(map.receiver) + "[" + expr(map.key) + "] = ";
                return [indent(depth) + target + rText];
            case TBinop(OpAssignOp(OpAdd), l, r) if (isStringTyped(l)):
                // Dart has no String += with a non-string operand; a
                // String accumulator appending a number (s += i) must
                // interpolate the right side. The left stays a plain
                // `s = s + ...` so the accumulator's type is preserved.
                return [indent(depth) + assignTarget(l) + " = " + templateLiteral(l, r)];
            case TBinop(OpAssignOp(OpMod), l, r) if (isIntTyped(l)):
                // Statement-position Int %= narrows through the truncated
                // remainder too; Dart's compound %= would keep the
                // Euclidean modulo for a negative dividend.
                return [indent(depth) + assignTarget(l) + " = (" + assignTarget(l) + ").remainder(" + expr(r) + ")"];
            case TBinop(OpAssignOp(inner), l, r):
                return [indent(depth) + assignTarget(l) + " " + symbolOf(inner) + "= " + expr(r)];
            case _:
                return [indent(depth) + expr(e)];
        }
    }

    function conditionText(c:TypedExpr):String {
        if (isNullLeafType(c.t)) {
            // (BoolPromotionCondition) A nullable bool the enclosing guard
            // already promoted (if (x != null) { ... }) is a plain bool in
            // Dart's flow too, so "x ?? false" renders a dead right operand.
            final promoted = switch (stripWrap(c).expr) {
                case TLocal(v): promotionSafe(v) && (nonNullLocals.exists(v.id) || flowPromotedNonNull.exists(v.id));
                case _: false;
            };
            if (!promoted)
                return "(" + expr(c) + ") ?? false";
        }
        return expr(c);
    }

    function ifLines(c:TypedExpr, t:TypedExpr, f:Null<TypedExpr>, depth:Int, ?thenPromoted:TVar):Array<String> {
        // Dart's flow promotion inside the if arm does not reach the else
        // arm; the pre-if state is snapshotted so the else can restart.
        // The snapshot is taken AFTER the condition renders: the condition
        // is evaluated on every path through the statement, so a promotion
        // it records (an operand `x!`, a null guard) holds in both arms and
        // after the merge: snapshotting before the render rolled those
        // back at the merge, a later `x!` on the same local re-emitted and
        // dart read it as redundant. (ConditionRenderPromotionSurvives)
        final out = [indent(depth) + "if (" + conditionText(c) + ") {"];
        final savedPromoted = flowPromotedNonNull.copy();
        if (thenPromoted != null)
            nonNullLocals.set(thenPromoted.id, true);
        branchRenderDepth++;
        for (l in blockLines(statementsOf(t), depth + 1, true))
            out.push(l);
        branchRenderDepth--;
        if (thenPromoted != null) {
            // The guard promotes the local in the then arm only; the else arm
            // and the merge point restart from the pre-if state.
            nonNullLocals.remove(thenPromoted.id);
            flowPromotedNonNull.remove(thenPromoted.id);
        }
        if (f != null) {
            flowPromotedNonNull.clear();
            for (k in savedPromoted.keys())
                flowPromotedNonNull.set(k, savedPromoted.get(k));
            final elseStmts = statementsOf(f);
            if (elseStmts.length == 1) {
                switch (stripWrap(elseStmts[0]).expr) {
                    case TIf(_, _, _):
                        // A sole nested else-if chains onto the brace.
                        final inner = stmtLines(elseStmts[0], depth);
                        out.push(indent(depth) + "} else " + StringTools.ltrim(inner[0]));
                        for (i in 1...inner.length)
                            out.push(inner[i]);
                        return out;
                    case _:
                }
            }
            out.push(indent(depth) + "} else {");
            branchRenderDepth++;
            for (l in blockLines(elseStmts, depth + 1, true))
                out.push(l);
            branchRenderDepth--;
        }
        // The promotion a branch recorded dies at the merge point: dart
        // restarts from the pre-if state after the statement.
        // (PromotionMergeReset)
        flowPromotedNonNull.clear();
        for (k in savedPromoted.keys())
            flowPromotedNonNull.set(k, savedPromoted.get(k));
        out.push(indent(depth) + "}");
        return out;
    }

    function isVarAssigned(e:TypedExpr, varId:Int):Bool {
        return ExpressionPredicates.isVarAssigned(e, varId);
    }

    function fuseUninitializedVars(stmts:Array<TypedExpr>):Array<TypedExpr> {
        final byDecl = new Map<Int, VarFusionPlan.VarFusionPlanEntry>();
        final removed = new Map<Int, Bool>();
        for (step in VarFusionPlan.plan(stmts, stripWrap)) {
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
        if (stmts.length >= 2) {
            final last = stripWrap(stmts[stmts.length - 1]);
            if (isSwitch(last)) {
                final prop = matchResultPropagation(last);
                if (prop != null) {
                    final prev = stmts[stmts.length - 2];
                    final leading = stmts.slice(0, stmts.length - 2);
                    switch (prev.expr) {
                        case TVar(tmp, init) if (init != null && isResultPropagationSubject(prop.subject, tmp.id)):
                            final collapsed = tryResultPropExpressionWithInit(prop, init);
                            if (leading.length == 0) {
                                return collapsed;
                            }
                            final out = ["(() {"];
                            for (s in leading)
                                for (line in stmtLines(s, 1))
                                    out.push(line);
                            out.push(indent(1) + "return " + collapsed + ";");
                            out.push("})()");
                            return out.join("\n");
                        case _:
                    }
                }
            }
        }
        if (currentResultParams != null && stmts.length >= 2) {
            final tail = stmts[stmts.length - 1];
            final hasPropTail = isSwitch(stripWrap(tail)) && matchResultPropagation(stripWrap(tail)) != null;
            if (hasPropTail || DartType.isStdResultType(tail.t)) {
                final out = ["(() {"];
                for (s in stmts.slice(0, stmts.length - 1))
                    for (line in stmtLines(s, 1))
                        out.push(line);
                out.push(indent(1) + "return " + expr(tail) + ";");
                out.push("})()");
                return out.join("\n");
            }
        }
        if (stmts.length > 0 && switch (stripWrap(stmts[stmts.length - 1]).expr) { case TSwitch(_): true; case _: false; }) {
            final out = ["(() {"];
            for (s in stmts.slice(0, stmts.length - 1))
                for (line in stmtLines(s, 1))
                    out.push(line);
            for (line in switchReturn(stmts[stmts.length - 1], 1)) {
                final trimmed = StringTools.rtrim(line);
                if (StringTools.startsWith(StringTools.ltrim(trimmed), "return ") && !StringTools.endsWith(trimmed, ";"))
                    out.push(trimmed + ";");
                else
                    out.push(trimmed);
            }
            out.push("})()");
            return out.join("\n");
        }
        stmts = ExpressionBlockNorm.normalize(stmts, (e, message) -> fail(e, message), _ -> "expression block must end in a value statement (features/43)",
            "expression block allows only declarations before its value statement (features/43)");
        markUnboxedResultLocals(stmts);
        final out = ["(() {"];
        // Do not erase single-case payload declarations: their initializer
        // must render the enum match. Erasing them makes `final text = text`.
        for (s in stmts.slice(0, stmts.length - 1))
            for (line in stmtLines(s, 1))
                out.push(line);
        out.push(indent(1) + "return " + expr(stmts[stmts.length - 1]) + ";");
        out.push("})()");
        return out.join("\n");
    }

    /**
        Renders a statement list. scopeComplete says this list is the whole
        scope of the locals it declares (no statement of it was moved elsewhere
        for rendering), which is what lets the unused-local elimination read a
        declaration as dead. (see DeadLocalElimination)
    **/
    function blockLines(stmts:Array<TypedExpr>, depth:Int, scopeComplete:Bool = false):Array<String> {
        stmts = fuseUninitializedVars(stmts);
        stmts = regroupLoops(stmts);
        markUnboxedResultLocals(stmts);
        // The Haxe analyzer inlines a read-only array literal into element
        // locals and substitutes only the accessed element; the rest are
        // assigned and never read, which dart analyze reports as
        // unused_local_variable. Drop the dead declarations here, keeping any
        // effectful initializer as an expression statement.
        if (scopeComplete)
            stmts = DeadLocalElimination.filterStmts(stmts,
                init -> isTryRegion(init) || isStringBufToStringCall(init) || isSwitch(init));
        // (AssignmentAfterPromotion) The promotion gates read the assignments
        // that still follow the statement being rendered. A branch rendered in
        // the middle of this list starts from its own after-set and restores
        // this one on the way out.
        final afterAssigns = futureAssignmentSets(stmts);
        final savedFuture = futureAssigned.copy();
        final savedFutureKnown = futureAssignedKnown;
        final out:Array<String> = [];
        var i = 0;
        while (i < stmts.length) {
            futureAssignedKnown = true;
            futureAssigned.clear();
            if (i < afterAssigns.length)
                for (k in afterAssigns[i].keys())
                    futureAssigned.set(k, true);
            // Statements after one that ends control are unreachable text
            // the analyzer rejects, so emission stops at the terminator.
            if (TerminationAnalysis.alwaysTerminates(stmts[i])) {
                for (l in stmtLines(stmts[i], depth))
                    out.push(l);
                break;
            }
            final fused = fillFusion(stmts, i, depth);
            if (fused != null) {
                for (l in terminated(fused))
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
        futureAssigned.clear();
        for (k in savedFuture.keys())
            futureAssigned.set(k, savedFuture.get(k));
        futureAssignedKnown = savedFutureKnown;
        return out;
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

    function iterableText(array:TypedExpr):String {
        return isNullLeafType(array.t) ? "(" + expr(array) + " ?? <dynamic>[])" : expr(array);
    }

    function loopLines(loop:{
        index:TVar,
        start:TypedExpr,
        bound:TypedExpr,
        body:Array<TypedExpr>
    }, depth:Int):Array<String> {
        if (loop.body.length > 0)
            switch [loop.bound.expr, loop.body[0].expr] {
                case [TField(array, fa), TVar(item, init)] if (fieldName(fa) == "length" && init != null):
                    switch (stripWrap(init).expr) {
                        case TArray(_, {expr: TLocal(index)}) if (index.id == loop.index.id):
                            // The element loop iterates from index 0 and drops the
                            // index binding, so it is valid only when the counter
                            // starts at zero and the remaining body never reads
                            // the counter.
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
                                    final out = [indent(depth) + "for (var " + localName(item) + " in " + iterableText(array) + ") {"];
                                    for (l in blockLines(loop.body.slice(1), depth + 1))
                                        out.push(l);
                                    out.push(indent(depth) + "}");
                                    return out;
                                }
                                }
                        default:
                    }
                default:
            }

        var readsIndex = false;
        for (s in loop.body) {
            if (mentionsLocal(s, loop.index)) {
                readsIndex = true;
                break;
            }
        }
        // An unread counter renders as `_i`: Dart does not bind a bare
        // underscore as a name.
        final name = readsIndex ? localName(loop.index) : "_i";
        final out = [indent(depth)
            + "for (var "
            + name
            + " = "
            + expr(loop.start)
            + "; "
            + name
            + " < "
            + expr(loop.bound)
            + "; "
            + name
            + "++) {"];
        for (l in blockLines(loop.body, depth + 1, true))
            out.push(l);
        out.push(indent(depth) + "}");
        return out;
    }

    // ------------------------------------------------------------------
    // Counted fill (features/09)
    // ------------------------------------------------------------------

    /**
        CountedFillLowering: `TVar arr = new Array<T>()` immediately
        followed by a counted loop whose only use of arr is storing one
        element per iteration (an indexed store at the loop index, or a
        single push) appends per iteration. Dart lists are reference
        values and grow amortized, so no capacity reservation and no
        read-only wrapper are required.
    **/
    function fillFusion(stmts:Array<TypedExpr>, i:Int, depth:Int, flatLoop:Null<Array<TypedExpr>> = null):Null<Array<String>> {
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
        out.push(indent(depth) + "final " + arrName + " = <" + types.of(alloc.elem) + ">[]");
        if (flatLoop != null) {
            final counter = switch (flatLoop[0].expr) {
                case TVar(v, _): v;
                case _: return null;
            };
            final boundVar = switch (flatLoop[1].expr) {
                case TVar(v, _): v;
                case _: return null;
            };
            final start = switch (flatLoop[0].expr) {
                case TVar(_, value): value;
                case _: return null;
            };
            final bound = switch (flatLoop[1].expr) {
                case TVar(_, value): value;
                case _: return null;
            };
            if (start == null || bound == null)
                return null;
            out.push(indent(depth) + "var " + localName(counter) + " = " + expr(start));
            out.push(indent(depth) + "final " + localName(boundVar) + " = " + expr(bound));
            out.push(indent(depth) + "while (" + localName(counter) + " < " + localName(boundVar) + ") {");
            out.push(indent(depth + 1) + "final " + localName(loop.index) + " = " + localName(counter) + "++");
        } else {
            out.push(indent(depth) + "for (var " + (plan.readsIndex ? localName(loop.index) : "_i") + " = " + expr(loop.start) + "; "
                + (plan.readsIndex ? localName(loop.index) : "_i") + " < " + expr(loop.bound) + "; " + (plan.readsIndex ? localName(loop.index) : "_i")
                + "++) {");
        }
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
        return out;
    }

    // ------------------------------------------------------------------
    // Expressions
    // ------------------------------------------------------------------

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
                    case TFloat(f): return floatLiteral(Std.string(f));
                    case TString(s): return quoteString(s);
                    case TBool(b): return b ? "true" : "false";
                    case TNull: return "null";
                    case TThis: return "this";
                    case TSuper: return "super";
                    case _: return fail(e, "constant has no Dart lowering");
                }
            case TLocal(v):
                if (subst.exists(v.id)) {
                    return subst.get(v.id);
                }
                return localName(v);
            case TArray(arr, idx):
                final mapReceiver = mapBackingReceiver(arr);
                final arrayReceiver = mapReceiver == null ? receiverText(arr) : receiverText(mapReceiver);
                // A guard-narrowed nullable index (a local assigned from a
                // null-checked field) still carries its nullable type in
                // Dart; Haxe only admits Int indices, so unwrap.
                return arrayReceiver + "[" + (isNullLeafType(idx.t) || optionalValued(idx) ? requiredValueText(idx) : expr(idx)) + "]";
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
                return arrayLiteral(e, elems);
            case TCall(fn, args):
                return call(fn, args);
            case TNew(c, params, args):
                return newExpr(c, params, args);
            case TMeta(_, inner):
                return expr(inner);
            case TCast(inner, _):
                return expr(inner);
            case TEnumParameter(se, ef, index):
                final en = switch (Context.follow(se.t)) {
                    case TEnum(r, _): r.get();
                    case _: return fail(e, "enum payload only lowers inside a variant switch arm");
                };
                final n = payloadName(ef, index);
                final cls = qualifiedRef(en.module, DartDecl.constructClassName(en.name, ef.name));
                final defArm = Lambda.count(en.constructs) > 1 ? " default: throw StateError('unreachable enum payload');" : "";
                return "(() { final _v = "
                    + expr(se)
                    + "; switch (_v) { case "
                    + cls
                    + "("
                    + n
                    + ": var "
                    + n
                    + "): return "
                    + n
                    + ";"
                    + defArm
                    + " } })()";
            case TEnumIndex(se):
                final en = switch (Context.follow(se.t)) {
                    case TEnum(r, _): r.get();
                    case _: return fail(e, "enum index only lowers inside a variant switch");
                };
                final valueEnum = isValueEnum(en);
                final arms = [
                    for (name => ef in en.constructs) {
                        final pat = valueEnum ? qualifiedRef(en.module, en.name) + "." + DartDecl.lowerFirst(name) : qualifiedRef(en.module,
                            DartDecl.constructClassName(en.name, name)) + "()";
                        pat + " => " + ef.index;
                    }
                ];
                return "(switch (" + expr(se) + ") { " + arms.join(", ") + " })";
            case TFunction(f):
                return functionLiteral(f);
            case TIf(c, t, f) if (f != null):
                final coalescing = coalescingSiteFor(e);
                if (coalescing != null) {
                    final probe = renderedNonNullValue(coalescing.valueExpr);
                    if (probe)
                        return expr(coalescing.valueExpr);
                    // The default arm runs only on null; its renders must
                    // not leave promotions behind. (BooleanArmFlowScope)
                    final valueText = expr(coalescing.valueExpr);
                    final coalesceFlow = flowPromotedNonNull.copy();
                    final defaultText = coalescingDefaultTextFor(coalescing);
                    restoreFlowSnapshot(coalesceFlow);
                    return valueText + " ?? " + defaultText;
                }
                final guarded = nullGuardExpr(c);
                final hasGuarded = hasGuardExpr(c);
                // Decision before rendering (DecisionBeforeRender): whether
                // each branch is the guard-proven read is a pure predicate
                // over the AST. It runs before any branch text exists, so
                // structural probes cannot observe promotions recorded
                // during branch rendering. The probes also leave promotion
                // state unchanged for later unwrap decisions. Each branch
                // renders once, and the unwrap uses its saved text through
                // requiredValueTextOf. A second requiredValueText render
                // would read changed promotion state.
                final andGuardCond = switch (stripWrap(c).expr) {
                    case TBinop(OpBoolAnd, _, r): r;
                    case _: c;
                };
                final andGuarded = andGuardCond != c ? nullGuardExpr(andGuardCond) : null;
                final tGuardProven = (guarded != null && isNotNullGuard(c) && structurallySame(t, guarded))
                    || (andGuarded != null && isNotNullGuard(andGuardCond) && structurallySame(t, andGuarded));
                final fGuardProven = guarded != null && !isNotNullGuard(c) && structurallySame(f, guarded);
                final tMapRead = hasGuarded != null && isGuardedMapRead(t, hasGuarded);
                final fMapRead = hasGuarded != null && isGuardedMapRead(f, hasGuarded);
                // A null-guard ternary (`A == null ? default : A`) proves
                // the guarded branch non-null; Dart still sees the nullable
                // type, so unwrap the branch the guard protects. A has-guard
                // ternary (`m.has(k) ? m.get(k) : default`) proves its
                // value branch the same way: `get` is typed `Null<V>`, so
                // the taken branch unwraps to keep the ternary non-null.
                // The condition renders before the branches: it is the
                // first thing dart evaluates, and any flow note it leaves
                // (a promoted local) is the state the arms start from. A
                // branch rendered first marks its locals promoted and
                // wrongly strips the condition's own unwraps.
                final condText = conditionText(c);
                // A Float-typed ternary with an int literal branch types
                // as num in Dart; Haxe's Float unification promises
                // double, so widen the int branch. Each branch runs only
                // when taken: its emissions must not write the register.
                // dart promotes a local from `x!` only where the `!` is
                // unconditionally evaluated, so the promotions the branch
                // renders record are rolled back once both branch texts
                // exist. (BooleanArmFlowScope)
                final branchFlow = flowPromotedNonNull.copy();
                // A null-comparison guard on an unmutated local promotes the
                // subject inside the proven arm (dart's own flow: the
                // condition is evaluated before either arm), so the arm
                // renders with the subject already registered: receiver
                // unwraps and the guard-proven unwrap dedup-read it bare.
                // Probes: /tmp/warnstd/dart6-probe/p1.dart, p5.dart.
                // (GuardTernaryLocalPromotion)
                final guardVar = nullGuardLocal(c);
                final guardPromotes = guardVar != null;
                final provenIsThen = isNotNullGuard(c);
                if (guardPromotes && provenIsThen)
                    flowPromotedNonNull.set(guardVar.id, true);
                final tText = isFloatType(e.t) && isIntOrLongType(emittedType(t)) ? intToFloatText(expr(t)) : expr(t);
                if (guardPromotes && !provenIsThen)
                    flowPromotedNonNull.set(guardVar.id, true);
                final fText = isFloatType(e.t) && isIntOrLongType(emittedType(f)) ? intToFloatText(expr(f)) : expr(f);
                // The unwrap predicate mirrors requiredValueText's skip
                // conditions; only the render is reused. For a
                // local-subject guard the promotion replaces the unwrap: the
                // proven arm is promoted, so a rendered `!` reports no effect.
                final tFinal = unwrapDecided(t, (tGuardProven && !guardPromotes) || tMapRead) ? requiredValueTextOf(tText, t) : tText;
                final fFinal = unwrapDecided(f, (fGuardProven && !guardPromotes) || fMapRead) ? requiredValueTextOf(fText, f) : fText;
                restoreFlowSnapshot(branchFlow);
                return "(" + condText + " ? " + tFinal + " : " + fFinal + ")";
            case TBlock(stmts):
                return blockExpression(stmts);
            case TIf(_, _, null) | TWhile(_, _, _):
                return "(() {\n" + stmtLines(e, 1).join("\n") + "\n})()";
            case _:
                return fail(e, "expression has no Dart lowering in the subset");
        }
    }

    /** Lowers an abstract implementation block to a Dart extension value. */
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
        final wrapperName = qualifiedRef(abs.module, abs.name);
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
                    && field.name == currentField ? wrapperName + "(" + rendered + ")" : rendered;
                }
            case ValueTypeUnary(op, subject):
                final field = plan.field;
                if (field == null) expr(value) else {
                    final asRepresentation = nativeOperator && field.name == currentField;
                    final rendered = "-" + valueTypeOperand(subject, locals, abs, asRepresentation);
                    nativeOperator
                    && field.name == currentField ? wrapperName + "(" + rendered + ")" : rendered;
                }
            case _:
                // The value-type constructor takes the representation; an
                // Int argument to a Float representation widens explicitly
                // (Dart's extension-type constructor has no implicit widening).
                // A synthetic local argument resolves through the local map,
                // so the constructor receives the local's initializer. A
                // nullable value into a non-null representation unwraps
                // (Haxe flowed Null<T> into T; Dart needs the explicit `!`).
                var rendered = isIntOrLongType(emittedType(value)) && ValueTypeSupport.isFloatRepresentation(abs) ? intToFloatText(valueTypeOperand(value, locals, abs)) : valueTypeOperand(value, locals, abs);
                if (nullableValue(value) && !isNullLeafType(abs.type))
                    rendered = rendered + "!";
                wrapperName + "(" + rendered + ")";
        };
    }

    function valueTypeLocalValues(wrapper:TypedExpr):Map<Int, TypedExpr> {
        return PolicyQueries.valueTypeLocalValues(wrapper);
    }

    /**
        The implementation statics backing a value type, for the
        declaration's rendered-name set when body lowering runs without
        declaration context. The set matches the declaration site, so
        renamed representation references stay consistent there too.
    **/
    /**
        A value rendered in a position that demands the representation type
        (argument, return, initializer, assignment): a cast out of a marked
        wrapper to its representation reads the stored field there.
        Operator operands keep the wrapper and render through
        valueTypeOperand, so this rule lists the positions that unbox.
        (ValueTypeCastUnboxAtPosition)
    **/
    function representationText(e:TypedExpr):String {
        final node = stripOuterNonCast(e);
        final castWrapper = switch (node.expr) {
            case TCast(inner, _):
                final abs = ValueTypeSupport.markedAbstractOfType(inner.t);
                abs != null && ValueTypeSupport.isRepresentationOf(node.t, abs) ? abs : null;
            case _: null;
        };
        if (castWrapper != null) {
            final representationName = DartDecl.representationField(castWrapper);
            final inner = switch (node.expr) {
                case TCast(inner, _): inner;
                case _: node;
            };
            final innerText = expr(inner);
            if (representationName.length > 0 && !StringTools.endsWith(innerText, "." + representationName))
                return innerText + "." + representationName;
        }
        return expr(e);
    }

    /** Parenthesis and metadata wrappers only; a cast stays visible. */
    function stripOuterNonCast(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TParenthesis(inner) | TMeta(_, inner): stripOuterNonCast(inner);
            case _: e;
        };
    }

    function implStaticFields(abs:AbstractType):Array<ClassField> {
        return abs.impl == null ? [] : abs.impl.get().statics.get();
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
        final rendered = expr(value);
        final fieldName = abs == null ? "" : DartDecl.valueTypeFieldName(abs, implStaticFields(abs));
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
            case EntryIndex(en, index): qualifiedRef(en.module, en.name) + ".values[" + expr(index) + "]";
            case EnumKindQuery(kind, en, args):
                switch (kind) {
                    case QCollection: qualifiedRef(en.module, en.name) + ".values";
                    case QName:
                    // A name read on a createEnum result unwraps the
                    // nullable lookup helper the lowering emits.
                    final subject = args[0];
                    final unwrap = isNullLeafType(subject.t) || EnumQueryExpander.markerKind(subject) == QLookup;
                    expr(subject) + (unwrap ? "!" : "") + ".label";
                    case QLookup: qualifiedRef(en.module, EnumQueryExpander.lowerFirst(en.name) + "OfName") + "(" + expr(args[1]) + ")";
                }
        }
    }

    /**
        A list literal: an empty one carries its element type because Dart
        infers the empty literal as the dynamic list otherwise; non-empty
        literals infer from their elements.
    **/
    function arrayLiteral(e:TypedExpr, elems:Array<TypedExpr>):String {
        if (elems.length == 0) {
            final elem = switch (Context.follow(e.t)) {
                case TInst(_, params) if (params.length > 0): types.of(params[0]);
                case TAbstract(a, params) if (a.get().name == "ReadOnlyArray" && params.length > 0): types.of(params[0]);
                case _: "dynamic";
            };
            return "<" + elem + ">[]";
        }
        final elemType = switch (e.t) {
            case TInst(_, params) if (params.length > 0): params[0];
            case _: null;
        };
        final elemFloat = isFloatType(elemType);
        final renderedElems = [
            for (x in elems) {
                var t = (elemType != null && !isNullLeafType(elemType) && nullableValue(x)) ? requiredValueText(x) : expr(x);
                if (elemFloat && isIntOrLongType(emittedType(x))) t = intToFloatText(t);
                t;
            }
        ];
        return "[" + renderedElems.join(", ") + "]";
    }

    function functionLiteral(f:TFunc):String {
        // A closure body starts from a clean promotion slate for mutated
        // captured locals only: Dart's flow analysis DOES promote an
        // unmutated captured local inside a closure (DartClosurePromotionFix,
        // confirmed by native dart analyze on the warnstd FlowPromotedDedupe
        // probe). For a local that IS assigned after capture, promotion must
        // be cleared because the closure may read a later null write.
        // (ClosurePromotionReset)
        final savedClosurePromoted = flowPromotedNonNull.copy();
        flowPromotedNonNull.clear();
        for (k in savedClosurePromoted.keys())
            if (!mutated.exists(k)) flowPromotedNonNull.set(k, savedClosurePromoted.get(k));
        // Same reset for the nonNullLocals plane: a stale entry (e.g. from
        // a terminating guard) leaking into the closure body suppresses
        // the required `!` on captured reads, yet the closure may run at
        // a time when the captured local's promotion no longer holds.
        // (ClosurePromotionReset; probes p9/p11)
        final savedClosureProven = nonNullLocals.copy();
        nonNullLocals.clear();
        for (k in savedClosureProven.keys())
            if (!mutated.exists(k)) nonNullLocals.set(k, savedClosureProven.get(k));
        final result = functionLiteralInner(f);
        nonNullLocals.clear();
        for (k in savedClosureProven.keys())
            nonNullLocals.set(k, savedClosureProven.get(k));
        flowPromotedNonNull.clear();
        for (k in savedClosurePromoted.keys())
            flowPromotedNonNull.set(k, savedClosurePromoted.get(k));
        return result;
    }

    function functionLiteralInner(f:TFunc):String {
        final required:Array<String> = [];
        final optional:Array<String> = [];
        var optionalStarted = false;
        for (a in f.args) {
            final coalescing = currentLocalName != null
                && currentClass != null
                && currentField != null
                && DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, currentLocalName, a.v.name) != null;
            if (coalescing)
                optionalStarted = true;
            final part = types.of(a.v.t) + " " + a.v.name;
            if (optionalStarted)
                optional.push(part)
            else
                required.push(part);
        }
        final paramGroups = required.copy();
        if (optional.length > 0)
            paramGroups.push("[" + optional.join(", ") + "]");
        final params = paramGroups.join(", ");
        final bodyStmts = statementsOf(f.expr);
        final savedResultParams = currentResultParams;
        currentResultParams = DartType.stdResultParams(f.t);
        if (bodyStmts.length == 1 && currentResultParams == null) {
            switch (bodyStmts[0].expr) {
                case TReturn(r) if (r != null):
                    // A closure returning a nullable value into a non-null
                    // function type must unwrap (Dart infers the closure's
                    // return from context). Haxe narrowed the value on the
                    // return path; Dart needs the explicit `!`.
                    final retText = expr(r);
                    final unwrapped = (!optionalValued(r) && nullableValue(r) && !provenNonNull(r) && !isNullLeafType(f.t))
                        ? requiredValueText(r)
                        : retText;
                    currentResultParams = savedResultParams;
                    return "(" + params + ") => " + unwrapped;
                case _:
            }
        }
        final renderedBody = blockLines(bodyStmts, 1, true).join("\n");
        currentResultParams = savedResultParams;
        return "(" + params + ") {\n" + renderedBody + "\n}";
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
            case OpAssign:
                final map = mapAssignment(l);
                var rText = representationText(r);
                if (map == null && isIntOrLongType(emittedType(r)) && isFloatType(l.t))
                    rText = intToFloatText(rText);
                return map == null ? assignTarget(l) + " = " + rText : expr(map.receiver) + "[" + expr(map.key) + "] = " + rText;
            case OpAssignOp(OpAdd) if (isStringTyped(l)):
                // Dart has no String += with a non-string operand; a
                // String accumulator appending a number (s += i) must
                // interpolate the right side. The left stays a plain
                // `s = s + ...` so the accumulator's type is preserved.
                return assignTarget(l) + " = " + templateLiteral(l, r);
            case OpAssignOp(OpMod) if (isIntTyped(l)):
                // Dart's compound %= keeps the Euclidean modulo, while the
                // Haxe Int %= narrows through the truncated remainder; the
                // compound spelling rewrites onto int.remainder so negative
                // dividends keep the parity the plain binop already has.
                final target = assignTarget(l);
                return target + " = (" + target + ").remainder(" + expr(r) + ")";
            case OpAssignOp(inner):
                return assignTarget(l) + " " + symbolOf(inner) + "= " + expr(r);
            case OpBoolAnd:
                // The chain flattens and renders left to right with each
                // leading null guard promoting its local for the whole
                // remainder of the chain: dart's own promotion from
                // `pending != null && ...` reaches every later operand,
                // so the unwraps those operands would add report no
                // effect. The old single-pair form lost the promotion at
                // the left-associative nesting boundary.
                // (AndChainGuardPromotion)
                final chainOps:Array<TypedExpr> = [];
                flattenBoolAnd(l, chainOps);
                flattenBoolAnd(r, chainOps);
                final promotedVars:Array<{v:TVar, wasProven:Bool}> = [];
                final parts:Array<String> = [];
                // An operand's `!` promotes only where it is unconditionally
                // evaluated; the chain's own operand renders record their
                // promotions for later operands in this chain and are rolled
                // back at the chain boundary. (BooleanArmFlowScope)
                final chainFlow = flowPromotedNonNull.copy();
                var headFlow:Null<Map<Int, Bool>> = null;
                for (i in 0...chainOps.length) {
                    for (j in 0...i) {
                        final gv = nullGuardLocal(chainOps[j]);
                        if (gv != null && isNotNullGuard(chainOps[j]) && !mutated.exists(gv.id) && !nonNullLocals.exists(gv.id)) {
                            nonNullLocals.set(gv.id, true);
                            promotedVars.push({v: gv, wasProven: false});
                        }
                    }
                    parts.push(operand(chainOps[i], op, i > 0));
                    if (i == 0) {
                        // The first operand runs on every path through the
                        // chain, so its promotions survive past the chain;
                        // the later operands run only conditionally and
                        // theirs die at the chain boundary (dart promotes
                        // from `x!` only where the `!` is unconditionally
                        // evaluated). (BooleanArmFlowScope)
                        headFlow = flowPromotedNonNull.copy();
                    }
                }
                for (p in promotedVars)
                    if (!p.wasProven)
                        nonNullLocals.remove(p.v.id);
                restoreFlowSnapshot(headFlow == null ? chainFlow : headFlow);
                return parts.join(" && ");
            case OpAdd:
                if (isStringTyped(e)) {
                    return templateLiteral(l, r);
                }
                final addL = operand(l, op, false);
                final addR = operand(r, op, true);
                final addLFinal = isIntOrLongType(emittedType(l)) && isFloatType(emittedType(r)) ? intToFloatText(addL) : addL;
                final addRFinal = isIntOrLongType(emittedType(r)) && isFloatType(emittedType(l)) ? intToFloatText(addR) : addR;
                // Dart's int is a 64-bit word; the source's Int is a
                // 32-bit one, so an int addition whose result leaves the
                // domain re-signs into it, the same wrap the targets
                // with a native 32-bit int perform in hardware.
                return isIntTyped(l) && isIntTyped(r)
                    ? "(" + addLFinal + " + " + addRFinal + ").toSigned(32)"
                    : addLFinal + " + " + addRFinal;
            case OpSub | OpMult | OpDiv:
                final lStr = operand(l, op, false);
                final rStr = operand(r, op, true);
                final lFinal = isIntOrLongType(emittedType(l)) && isFloatType(emittedType(r)) ? intToFloatText(lStr) : lStr;
                final rFinal = isIntOrLongType(emittedType(r)) && isFloatType(emittedType(l)) ? intToFloatText(rStr) : rStr;
                if (op != OpDiv && isIntTyped(l) && isIntTyped(r)) {
                    // The i32 domain of OpSub and OpMult mirrors OpShl:
                    // a result outside the source's Int re-signs into it.
                    return "(" + lFinal + " " + symbolOf(op) + " " + rFinal + ").toSigned(32)";
                }
                return lFinal + " " + symbolOf(op) + " " + rFinal;
            case OpMod if (isIntTyped(l) && isIntTyped(r)):
                // Dart's `%` is the Euclidean modulo (the result is always
                // non-negative), while Haxe's Int `%` is the truncated
                // remainder whose sign follows the dividend; `int.remainder`
                // is the truncated one, so the i32 domain keeps the parity
                // the other targets' native `%` already has.
                return "(" + operand(l, op, false) + ").remainder(" + operand(r, op, true) + ")";
            case OpShl:
                // The i32 domain of features/14: Dart's int is a 64-bit
                // word, so a shifted value can leave the domain the
                // source's Int promises; the result re-signs into it.
                return "(" + operand(l, op, false) + " << " + operand(r, op, true) + ").toSigned(32)";
            case OpUShr:
                // The unsigned shift reads its left side as u32 and the
                // result re-signs into i32, the wrap targets with a
                // native 32-bit int perform in hardware.
                return "(" + operand(l, op, false) + ".toUnsigned(32) >> " + operand(r, op, true) + ").toSigned(32)";
            case OpLt | OpLte | OpGt | OpGte if (isStringLeafType(l.t) && isStringLeafType(r.t)):
                final cmp = expr(l) + ".compareTo(" + expr(r) + ")";
                final cmpOp = switch (op) {
                    case OpLt: "<";
                    case OpLte: "<=";
                    case OpGt: ">";
                    case OpGte: ">=";
                    case _: "<";
                };
                return cmp + " " + cmpOp + " 0";
            case OpBoolOr:
                // The right operand runs only when the left answered false,
                // so the promotions the operand renders record must not
                // outlive the operator: dart promotes a local from `x!`
                // only where the `!` is unconditionally evaluated.
                // (BooleanArmFlowScope)
                final orFlow = flowPromotedNonNull.copy();
                final orL = operand(l, op, false);
                final leftFlow = flowPromotedNonNull.copy();
                // For a == null || Y, the right operand runs only when the
                // left answered false, so a != null there; promote the guarded
                // local for the right operand and drop the promotion at the
                // boundary (the short-circuited path keeps a null).
                // (OrChainGuardPromotion)
                final orGuard = nullGuardLocal(l);
                if (orGuard != null && !isNotNullGuard(l))
                    flowPromotedNonNull.set(orGuard.id, true);
                final orR = operand(r, op, true);
                // The left operand runs on every path, the right only when
                // the left answered false, so only the left's promotions
                // survive past the operator. (BooleanArmFlowScope)
                restoreFlowSnapshot(leftFlow == null ? orFlow : leftFlow);
                return orL + " || " + orR;
            case _:
                final lStr = operand(l, op, false);
                final rStr = operand(r, op, true);
                final lFinal = isIntOrLongType(emittedType(l)) && isFloatType(emittedType(r)) ? intToFloatText(lStr) : lStr;
                final rFinal = isIntOrLongType(emittedType(r)) && isFloatType(emittedType(l)) ? intToFloatText(rStr) : rStr;
                return lFinal + " " + symbolOf(op) + " " + rFinal;
        }
    }

    /**
        Parenthesization under Dart's own precedence table: a child below
        the parent's tier wraps, and an equal-tier right child wraps
        unless the same associative operator chains.
    **/
    function operand(e:TypedExpr, parent:Binop, isRight:Bool):String {
        var rendered = expr(e);
        // A normalized local, or one cleared by a null guard, is already
        // non-null in the generated Dart flow.
        // A local asserted '!' earlier in the same flow is promoted by
        // dart's own analysis; a second assertion in that flow reports
        // no effect. Consulted only here, at the comparison-operand
        // boundary where the duplicates occur. (FlowPromotedOperandDedup)
        final flowPromotedDup = switch (stripWrap(e).expr) {
            case TLocal(v): flowPromotedNonNull.exists(v.id);
            case _: false;
        };
        if ((isNullLeafType(e.t) || optionalValued(e)) && !provenNonNull(e) && !flowPromotedDup && parent != OpEq && parent != OpNotEq && !isNullLiteral(e)) {
            rendered += "!";
            switch (stripWrap(e).expr) {
                case TLocal(v): flowPromotedNonNull.set(v.id, true);
                case _:
            }
        }
        switch (stripWrap(e).expr) {
            case TBinop(op, _, _):
                final cp = precedenceOf(op);
                final pp = precedenceOf(parent);
                var parens = cp < pp;
                if (cp == pp && isRight) {
                    parens = !(op == parent && associative(op));
                }
                return parens ? "(" + rendered + ")" : rendered;
            case _:
                return rendered;
        }
    }

    function unop(e:TypedExpr, op:Unop, post:Bool, subj:TypedExpr):String {
        final inner = expr(subj);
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
                return post ? wrapped + "++" : "++" + wrapped;
            case OpDecrement:
                return post ? wrapped + "--" : "--" + wrapped;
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

    function int64Call(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        return switch (PolicyQueries.int64OpOf(fn, args)) {
            case Make(high, low): "(((" + expr(high) + ").toSigned(32) << 32) | ((" + expr(low) + ").toUnsigned(32))).toSigned(64)";
            case OfInt(value): "(" + expr(value) + ").toSigned(64)";
            case GetHigh(value): if (isFpHelperInt64Halves(value)) expr(value) + ".high" else "((" + expr(value) + " >> 32).toSigned(32))";
            case GetLow(value): if (isFpHelperInt64Halves(value)) expr(value) + ".low" else "(" + expr(value) + ").toSigned(32)";
            case Add(l, r): "(" + expr(l) + " + " + expr(r) + ").toSigned(64)";
            case Sub(l, r): "(" + expr(l) + " - " + expr(r) + ").toSigned(64)";
            case Mul(l, r): "(" + expr(l) + " * " + expr(r) + ").toSigned(64)";
            case MulInt(l, r): "(" + expr(l) + " * " + expr(r) + ").toSigned(64)";
            case And(l, r): "(" + expr(l) + " & " + expr(r) + ").toSigned(64)";
            case Or(l, r): "(" + expr(l) + " | " + expr(r) + ").toSigned(64)";
            case Xor(l, r): "(" + expr(l) + " ^ " + expr(r) + ").toSigned(64)";
            case Complement(value): "(~" + expr(value) + ").toSigned(64)";
            case Shl(l, r): "(" + expr(l) + " << (" + expr(r) + " & 63)).toSigned(64)";
            case Shr(l, r): "(" + expr(l) + " >> (" + expr(r) + " & 63)).toSigned(64)";
            case Ushr(l, r): "(" + expr(l) + " >>> (" + expr(r) + " & 63)).toSigned(64)";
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
                final cls = c.get();
                // A private static lowers under its `_`-prefixed Dart
                // name (feature spec 27); Haxe keeps private statics
                // inside their module, so the reference stays
                // same-library.
                final ownerModule = cls.module != "" ? cls.module : (cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name);
                return staticRef(cls, memberName(ownerModule, cf, subj.pos));
            case FEnum(en, ef):
                // A construct without payload in value position: the
                // generated subclass instance carries the identity.
                final enumDef = en.get();
                // Enum constructors are value-position references, so record
                // the prefixed import used by the emitted value expression.
                final enumPrefix = imports.value(enumDef.module, enumDef.name);
                final enumHead = enumPrefix.length > 0 ? enumPrefix + "." + enumDef.name : enumDef.name;
                return isValueEnum(enumDef) ? enumHead + "." + DartDecl.dartSafeName(DartDecl.lowerFirst(ef.name)) : (enumPrefix.length > 0 ? enumPrefix + "." : "")
                    + DartDecl.constructClassName(enumDef.name, ef.name) + "()";
            case FInstance(owner, _, cf):
                final name = cf.get().name;
                final target = stripCast(subj);
                if (isCatchMessageAccess(target, name)) {
                    return expr(target) + ".message";
                }
                // A public getter-only property is represented in the typed
                // tree by its (possibly private) get_x accessor. Read the
                // public Dart property facade; do not reference the private
                // accessor across libraries.
                final property = getterOnlyPropertyName(owner.get(), name);
                if (property != null) {
                    return instanceFieldReceiver(subj, cf) + "." + property;
                }
                // A private member renders under its `_`-prefixed Dart
                // name (feature spec 27). String length is the UTF-16
                // unit count natively; list length and the lowered
                // buffer carry `.length` alike.
                return instanceFieldReceiver(subj, cf) + "." + memberName(owner.get().module, cf, subj.pos);
            case FAnon(cf):
                final name = cf.get().name;
                final target = stripCast(subj);
                if (isCatchMessageAccess(target, name)) {
                    return expr(target) + ".message";
                }
                // String length is the UTF-16 unit count natively; list
                // length and the lowered buffer carry `.length` alike.
                return instanceFieldReceiver(subj, cf) + "." + name;
            case FDynamic(name):
                if ((name == "length" || name == "get_length") && isStringBuf(subj)) {
                    return expr(subj) + ".length";
                }
                return fail(subj, "dynamic field access has no lowering: " + name);
            case FClosure(_):
                return fail(subj, "function value has no lowering (V08)");
        }
    }

    /** Receiver text for an instance field access: appends `!` when the
        subject is a nullable local accessing a non-null field, so the result
        type stays non-null. Haxe's typed AST types the field read as non-null
        even when the receiver is Null<T>. **/
    function instanceFieldReceiver(subj:TypedExpr, cf:Ref<ClassField>):String {
        final fieldType = cf.get().type;
        // A nullable Haxe field is emitted as a nullable Dart field even when
        // the typed AST has already unwrapped it for indexing/member access.
        // Dart does not promote repeated field reads, so assert at the
        // receiver boundary; a preceding field guard is insufficient.
        final inner = stripWrap(subj);
        final nullableSubject = PolicyQueries.isNullableType(inner.t) || optionalValued(subj) || switch (inner.expr) {
            case TField(_, FInstance(_, _, ownerField)) | TField(_, FAnon(ownerField)):
                PolicyQueries.isNullableType(ownerField.get().type);
            case _: false;
        };
        // A subject already flow-promoted in this scope (a null guard
        // earlier in the same expression) renders bare: dart reads the
        // promoted local without a redundant !.
        // (InstanceFieldReceiverFlowPromoted)
        final flowPromoted = switch (stripWrap(subj).expr) {
            case TLocal(v): flowPromotedNonNull.exists(v.id);
            case _: false;
        };
        if (nullableSubject && !PolicyQueries.isNullableType(fieldType) && !provenNonNull(subj) && !flowPromoted) {
            // A null guard on the subject promotes it for the whole guarded
            // block; Dart reads the promoted local bare and reports a `!` on
            // it as having no effect. (GuardPromotedReceiverUnwrap)
            final base = expr(subj);
            return switch (stripWrap(subj).expr) {
                case TLocal(v):                    base + "!";
                case _: "(" + base + ")!";
            };
        }
        return receiverText(subj);
    }

    /**
        The reference a top-level name of another module renders under:
        the module's import prefix, or nothing when the declaration sits
        in this same library.
    **/
    function qualifiedRef(module:String, name:String):String {
        final prefix = imports.value(module, name);
        return prefix.length > 0 ? prefix + "." + name : name;
    }

    function staticRef(cls:ClassType, name:String):String {
        final valueType = ValueTypeSupport.markedAbstractOfClass(cls);
        if (valueType != null) {
            return qualifiedRef(valueType.module, valueType.name) + "." + name;
        }
        final markedField = findStaticField(cls, name);
        if (markedField != null && StaticFunctionMarkers.isMarked(markedField)) {
            final nativeName = markedField.isPublic ? name : "_" + name;
            return qualifiedRef(cls.module, nativeName);
        }
        final path = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
        final module = cls.module != "" ? cls.module : path;
        switch (module) {
            case "Math":
                // The stdlib members map onto the core members and
                // dart:math; the call sites lower the functional ones.
                if (name == "NaN")
                    return "double.nan";
                if (name == "POSITIVE_INFINITY")
                    return "double.infinity";
                if (name == "NEGATIVE_INFINITY")
                    return "double.negativeInfinity";
                return fail(null, "Math." + name + " has no direct Dart lowering; the call site lowers it");
            case "String":
                if (name == "fromCharCode") {
                    return fail(null, "String.fromCharCode lowers at its call site");
                }
                return "String." + name;
            case "Std":
                return fail(null, "Std." + name + " lowers at its call site");
            case "haxe.io.FPHelper":
                // stdlib/05: the bit conversions live in the runtime library.
                return runtimeQualified(name);
            case _ if (DartTestBinding.isTestExtern(cls)):
                return fail(null, "test extern." + name + " lowers at its call site");
            case "std.UStringRT":
                return runtimeQualified("UString." + name);
            case "std.Graphemes":
                return runtimeQualified("Graphemes." + name);
            case "std.SortedMap":
                // The sorted resident owns the factory functions; the
                // extern's `builder` maps onto the map flavor.
                return runtimeQualified("SortedTable." + (name == "builder" ? "mapBuilder" : name));
            case "std.SortedSet":
                return runtimeQualified("SortedTable." + (name == "builder" ? "setBuilder" : name));
            case "std.Fs" | "std.Env":
                return fail(null, "std.Fs and std.Env statics lower at their call site; a bare reference has no lowering");
            case _:
                if (isStaticsOnlyClass(cls) && !RuntimeResidents.isResident(module) && !Compiler.keepStaticsClass(cls)) {
                    // A statics-only business class lowers to top-level
                    // functions of its own library; the reference carries no
                    // class. Resident statics keep the class: the runtime
                    // library merges several modules whose top-level
                    // function names would collide.
                    if (module != "" && StringTools.endsWith(cls.name, "_Impl_")) {
                        // A sub-type abstract's non-inline static (for
                        // example `FontId.of`) lowers to the synthetic
                        // implementation's statics. The call site names that
                        // module, so compileClassImpl must not drop the
                        // referenced `_Impl_` even though ordinary synthetic
                        // impls never emit (features/49).
                        Compiler.referencedImplModules.set(module, true);
                    }
                    return qualifiedRef(module, name);
                }
                final prefix = imports.value(module, cls.name);
                final head = prefix.length > 0 ? prefix + "." + cls.name : cls.name;
                return head + "." + name;
        }
    }

    function findStaticField(cls:ClassType, name:String):Null<ClassField> {
        return PolicyQueries.findStaticField(cls, name);
    }

    /**
        Whether a class lowers to top-level functions: no instance
        members and no constructor at all (constructors live among the
        statics, so the ctor check covers the instantiated classes).
    **/
    public static function isStaticsOnlyClass(cls:ClassType):Bool {
        if (cls.isInterface || cls.superClass != null || cls.interfaces.length > 0) {
            return false;
        }
        if (cls.constructor != null) {
            return false;
        }
        if (cls.fields.get().length > 0) {
            return false;
        }
        for (sf in cls.statics.get()) {
            if (sf.name == "new") {
                return false;
            }
        }
        return true;
    }

    function typeExpr(t:ModuleType):String {
        switch (t) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.pack.length == 1 && cls.pack[0] == "haxe" && cls.name == "Exception") {
                    imports.runtime("BoringException");
                    final prefix = imports.runtimePrefix();
                    return prefix.length > 0 ? prefix + ".BoringException" : "BoringException";
                }
                return qualifiedRef(cls.module, cls.name);
            case TEnumDecl(en):
                final enumDef = en.get();
                return qualifiedRef(enumDef.module, enumDef.name);
            case _:
                Context.error("type expression has no value lowering", Context.currentPos());
                return null;
        }
    }

    /**
        Call arguments unwrap optionals when the parameter demands a
        plain value: Haxe flows Null<T> into T implicitly (a null
        reaching the callee traps there), while Dart needs the explicit
        unwrap. Optional parameters and untyped parameters keep the
        argument as rendered.
    **/
    /**
        Whether this exact local was already asserted earlier in the same
        dominating flow (the register is written only where `!` was
        emitted, and frames end at if-arms, loops, closures and catch
        arms), and no assignment anywhere in the function can kill the
        promotion. A second assertion there reports no effect.
        (FlowPromotedRequiredDedup)
    **/
    function flowPromotedLocal(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): promotionSafe(v) && flowPromotedNonNull.exists(v.id);
            case _: false;
        };
    }

    /**
        Whether a promotion recorded for this local survives the statements
        still to be rendered in the enclosing list. A later assignment kills a
        Dart flow promotion, so the gate is "no assignment after this point",
        not "never assigned" (see futureAssigned). Outside a statement list the
        old whole-function reading is kept: it is the conservative one.
    **/
    function promotionSafe(v:TVar):Bool {
        return futureAssignedKnown ? !futureAssigned.exists(v.id) : !mutated.exists(v.id);
    }

    /** Locals assigned per statement index: entry i holds the ids assigned by
        the statements AFTER i. Built in one backwards pass. **/
    function futureAssignmentSets(stmts:Array<TypedExpr>):Array<Map<Int, Bool>> {
        final out:Array<Map<Int, Bool>> = [];
        final acc = new Map<Int, Bool>();
        var i = stmts.length;
        while (i > 0) {
            i--;
            final snapshot = new Map<Int, Bool>();
            for (k in acc.keys())
                snapshot.set(k, true);
            out[i] = snapshot;
            collectAssignedIds(stmts[i], acc);
        }
        return out;
    }

    /** Adds every local id this expression assigns (plain, compound,
        increment, decrement) to "into". **/
    function collectAssignedIds(e:TypedExpr, into:Map<Int, Bool>):Void {
        if (e == null)
            return;
        switch (e.expr) {
            case TBinop(OpAssign, t, _) | TBinop(OpAssignOp(_), t, _):
                switch (stripWrap(t).expr) {
                    case TLocal(v): into.set(v.id, true);
                    case _:
                }
            case TUnop(OpIncrement, _, t) | TUnop(OpDecrement, _, t):
                switch (stripWrap(t).expr) {
                    case TLocal(v): into.set(v.id, true);
                    case _:
                }
            case _:
        }
        haxe.macro.TypedExprTools.iter(e, child -> collectAssignedIds(child, into));
    }

    /**
        Whether a null-guard then-arm leaves the guarded local holding a
        non-null value: the last assignment to it inside the arm is non-null
        (the arm may do other work around it, e.g. use the fresh value).
        (NullArmAssignPromotion)
    **/
    function armAssignsNonNull(branch:TypedExpr, v:TVar):Bool {
        var found = false;
        for (stmt in statementsOf(branch)) {
            if (isVarAssigned(stmt, v.id)) {
                found = switch (stripWrap(stmt).expr) {
                    case TBinop(OpAssign, t, rhs):
                        switch (stripWrap(t).expr) {
                            case TLocal(lv): lv.id == v.id && !isNullLeafType(rhs.t) && !nullableValue(rhs) && !isNullLiteral(rhs);
                            case _: false;
                        }
                    case _: false;
                };
            }
        }
        return found;
    }

    /** Restores the promotion registry to a snapshot (BooleanArmFlowScope). */
    function restoreFlowSnapshot(saved:Map<Int, Bool>):Void {
        flowPromotedNonNull.clear();
        for (k in saved.keys())
            flowPromotedNonNull.set(k, saved.get(k));
    }

    function requiredValueText(e:TypedExpr):String {
        final text = expr(e);
        return coerceRequiredValue(text, e);
    }

    /**
        Shared presence+coerce path for a required value: dartPresence folds
        the existing Dart null state (isNullLiteral, nullableValue,
        provenNonNull, coalescingYieldsNonNull, flowPromotedLocal) into one
        Presence; a MaybeAbsent value gains its "!" through dartCoerce, the
        single coerce entry, so -D dart_coerce_ablate=Argument drops the
        unwrap for the guard (GP-ABLATE). The local whose text gains "!" is
        registered in flowPromotedNonNull (FlowPromotedRequiredDedup): the
        assert holds on every path to here, so a later "!" on the same local
        would report no effect.
    **/
    function coerceRequiredValue(text:String, e:TypedExpr):String {
        final presence = dartPresence(e);
        if (presence != MaybeAbsent)
            return text;
        final lowered:Lowered = {
            text: text,
            storage: null,
            presence: presence,
            errorDomain: null,
            unit: null,
            origin: null,
            pos: e.pos
        };
        final dest:Destination = {
            type: e.t,
            admitsAbsence: false,
            role: Argument(""),
            errorSlot: null
        };
        final out = dartCoerce(lowered, dest);
        if (out != text) {
            switch (stripWrap(e).expr) {
                case TLocal(v):                    flowPromotedNonNull.set(v.id, true);
                case _:
            }
        }
        return out;
    }

    /**
        The assertion of requiredValueText for an argument the call site
        pre-rendered (the base of callArgTexts, the padded text of
        constructorArgTexts). The pre-rendered text is the one that gets
        emitted, so derive the assertion from it and do not render the
        argument a second time: the first pass already recorded the local
        into flowPromotedNonNull, and a second render of the same field
        access would silently drop the receiver assertion.
    **/
    function requiredValueTextOf(preRendered:String, e:TypedExpr):String {
        return coerceRequiredValue(preRendered, e);
    }

    /**
        Whether a decided branch actually takes the unwrap: mirrors
        requiredValueText's skip conditions (pure reads only), so the
        ternary renderer can decide before rendering and apply the
        unwrap to the one pre-rendered text. (DecisionBeforeRender)
    **/
    function unwrapDecided(e:TypedExpr, decided:Bool):Bool {
        return decided && nullableValue(e) && !provenNonNull(e) && !coalescingYieldsNonNull(e) && !isNullLiteral(e);
    }

    /**
        A registered coalescing value whose fallback side is non-null
        yields a non-null value: the rendered `param ?? default` reads as
        non-null in Dart's own flow whenever `default` is, so an unwrap
        after the coalescing reports no effect. Unregistered ternaries
        keep their unwrap: a has-guarded branch is provable only in Haxe,
        not in Dart flow. (CoalescingNonNullFlow)
    **/
    function coalescingYieldsNonNull(e:TypedExpr):Bool {
        final coalescing = coalescingSiteFor(e);
        return coalescing != null && !PolicyQueries.isNullableType(coalescing.defaultExpr.t);
    }

    /** Whether an emitted expression can still contain a nullable value even
        when Haxe has unified its enclosing expression with a required type. */
    /**
        A null-guard ternary whose proven arm unwraps (`x == null ? d : x`)
        and whose other arm is already non-null renders a value Dart can
        never see as null, even though Haxe types the whole ternary as the
        nullable element. A final local it initializes may declare the
        non-null element. (GuardTernaryNonNullInit)
    **/
    function guardedTernaryNonNullInit(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TIf(c, t, f) if (f != null):
                final guardCond = switch (stripWrap(c).expr) {
                    case TBinop(OpBoolAnd, _, r): r;
                    case _: c;
                };
                final guarded = nullGuardExpr(guardCond);
                if (guarded == null)
                    false;
                else {
                    final provenArm = isNotNullGuard(guardCond) ? t : f;
                    final otherArm = isNotNullGuard(guardCond) ? f : t;
                    structurallySame(provenArm, guarded) && !nullableValue(otherArm);
                }
            case _: false;
        };
    }

    function nullableValue(e:TypedExpr):Bool {
        if (isNullLeafType(e.t) || optionalValued(e))
            return true;
        return switch (stripWrap(e).expr) {
            case TIf(c, t, f) if (f != null):
                final guardVar = nullGuardLocal(c);
                if (guardVar != null && promotionSafe(guardVar))
                    // A null-comparison guard on an unmutated local promotes
                    // the subject in the proven arm, so the ternary's result
                    // reads null only through the other arm. Without this
                    // the caller of nullableValue adds an unwrap on the whole
                    // ternary that dart reads as having no effect.
                    // (GuardTernaryLocalPromotion)
                    isNotNullGuard(c) ? nullableValue(f) : nullableValue(t);
                else
                    nullableValue(t) || nullableValue(f);
            case TField(_, FInstance(_, _, cf)) | TField(_, FAnon(cf)): isNullLeafType(cf.get().type);
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): nullableValue(inner);
            case _: false;
        };
    }

    /**
        (GenericParamResolvedForArgs) A member of a generic class carries
        its class type parameters unsubstituted, so the value parameter of
        SortedMapTableBuilder.put reads as V even when the receiver bound
        a nullable type to it. An argument of such a parameter would then
        look like one a non-null slot demands, and the unwrap it appends
        throws on exactly the null the builder stores. The bound type is
        the one the demand test must see.
    **/
    function resolveClassParamType(pt:Null<Type>, cls:ClassType, args:Array<Type>):Null<Type> {
        if (pt == null || args.length == 0)
            return pt;
        return switch (Context.follow(pt)) {
            case TInst(c, params) if (params.length == 0):
                switch (c.get().kind) {
                    case KTypeParameter(_):
                        final name = c.get().name;
                        var index = -1;
                        for (i in 0...cls.params.length)
                            if (cls.params[i].name == name)
                                index = i;
                        index >= 0 && index < args.length ? args[index] : pt;
                    case _: pt;
                }
            case _: pt;
        };
    }

    function argTexts(fn:TypedExpr, args:Array<TypedExpr>):Array<String> {
        final paramTypes:Array<Null<Type>> = switch (fn.expr) {
            case TField(_, FInstance(cls, classArgs, cf)):
                switch (cf.get().type) {
                    case TFun(fargs, _): [for (a in fargs) resolveClassParamType(a.t, cls.get(), classArgs)];
                    case _: [for (_ in args) null];
                }
            case TField(_, FStatic(_, cf)):
                switch (cf.get().type) {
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
                var t = (demandsValue && nullableValue(a)) ? requiredValueText(a) : representationText(a);
                if (pt != null && isIntOrLongType(emittedType(a)) && isFloatType(pt)) t = intToFloatText(t);
                t;
            }
        ];
        return rendered;
    }

    /**
        A Float-domain Math argument. The typer widens an Int operand to
        the Float parameter implicitly; math.min and math.max infer their
        type parameter from the double call context, which accepts an int
        literal but not an int variable, so the variable crosses through
        the explicit toDouble.
    **/
    function mathFloatArg(a:TypedExpr):String {
        if (!isIntOrLongType(emittedType(a)))
            return nullableValue(a) && !provenNonNull(a) ? requiredValueText(a) : expr(a);
        return switch (stripWrap(a).expr) {
            case TConst(TInt(_)): expr(a);
            case _: intToFloatText(expr(a));
        };
    }

    /** A method receiver unwraps when the receiver expression is optional. */
    function receiverText(subj:TypedExpr):String {
        final inner = stripWrap(subj);
        final nullableField = switch (inner.expr) {
            case TField(_, FInstance(_, _, cf)) | TField(_, FAnon(cf)): PolicyQueries.isNullableType(cf.get().type);
            // A static field declared nullable (a mutable static
            // initialized with null) unwraps at the receiver.
            case TField(_, FStatic(_, cf)): isNullableStaticField(cf.get());
            case _: false;
        };
        final localNullable = switch (inner.expr) {
            case TLocal(v): isNullLeafType(v.t);
            case _: false;
        };
        if ((!isNullLeafType(inner.t) && !optionalValued(subj) && !nullableField && !localNullable) || provenNonNull(subj) || isNullLiteral(subj)) {
            return expr(subj);
        }
        final base = expr(subj);
        // A subject already promoted in this flow scope (an earlier `!` on
        // the same local) renders bare: dart's flow analysis holds the
        // promotion, so a second `!` is redundant.
        // (ReceiverTextFlowPromoted)
        if (switch (stripWrap(subj).expr) {
            case TLocal(v): flowPromotedNonNull.exists(v.id);
            case _: false;
        }) {
            return base;
        }
        return switch (stripWrap(subj).expr) {
            case TLocal(v):                flowPromotedNonNull.set(v.id, true);
                base + "!";
            case _: "(" + base + ")!";
        };
    }

    /** Whether a value-position expression carries an optional at runtime. */
    function isLocalExpr(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(_): true;
            case _: false;
        };
    }

    function optionalValued(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): optionalInferred.exists(v.id);
            case _: false;
        };
    }

    function stdString(arg:TypedExpr, inConcat:Bool):String {
        final fromSource = PolicyQueries.inSourceScope(arg.pos);
        final nullable = PolicyQueries.isNullableType(arg.t);
        if (fromSource && nullable) {
            Context.error("Std.string does not accept Null<T> operands; compare against null first", arg.pos);
        }
        return stdStringType(arg.t, !fromSource
            && nullable ? "(" + expr(arg) + ")!" : expr(arg), inConcat, arg, 0, !fromSource && nullable);
    }

    function stdIsOfType(args:Array<TypedExpr>):String {
        final target = TypeCheckHelper.classOfTypeExpr(args[1]);
        if (target == null) {
            Context.error("Std.isOfType requires a class type expression", args[1].pos);
            return "false";
        }
        final known = TypeCheckHelper.knownIsOfType(args[0], target);
        return known != null ? (known ? "true" : "false") : expr(args[0]) + " is " + expr(args[1]);
    }

    function stdStringType(t:Type, value:String, inConcat:Bool, origin:TypedExpr, depth:Int = 0, subjectUnwrapped:Bool = false):String {
        return switch (PolicyQueries.stdStringCategory(t)) {
            case IsString: value;
            case IsArray(element):
                final index = depth == 0 ? "i" : "i" + depth;
                final item = stdStringType(element, value + "[" + index + "]", true, origin, depth + 1);
                '(() { final sb = StringBuffer("["); final n = ${value}.length; var ${index} = 0; while (${index} < n) { if (${index} > 0) { sb.write(", "); } sb.write(${item}); ${index} += 1; } sb.write("]"); return sb.toString(); })()';
            case IsSortedSet(element):
                final index = depth == 0 ? "i" : "i" + depth;
                final item = stdStringType(element, value + ".at(" + index + ")", true, origin, depth + 1);
                '(() { final sb = StringBuffer("["); final n = ${value}.size(); var ${index} = 0; while (${index} < n) { if (${index} > 0) { sb.write(", "); } sb.write(${item}); ${index} += 1; } sb.write("]"); return sb.toString(); })()';
            case IsSortedMap(key, val):
                final index = depth == 0 ? "i" : "i" + depth;
                final itemKey = stdStringType(key, value + ".keyAt(" + index + ")", true, origin, depth + 1);
                final itemVal = stdStringType(val, value + ".valueAt(" + index + ")", true, origin, depth + 1);
                '(() { final sb = StringBuffer("{"); final n = ${value}.size(); var ${index} = 0; while (${index} < n) { if (${index} > 0) { sb.write(", "); } sb.write(${itemKey}); sb.write("="); sb.write(${itemVal}); ${index} += 1; } sb.write("}"); return sb.toString(); })()';
            case IsHashMap(_, _): '"{}"';
            case IsRecordLike: value + ".toString()";
            case IsInstanceToString: value + ".toString()";
            case IsMarkedAbstract(abs):
                ValueTypeSupport.memberField(abs, "toString") != null ? receiverText(origin) + ".toStringValue()" : value
                    + "."
                    + DartDecl.valueTypeFieldName(abs, implStaticFields(abs))
                    + ".toString()";
            case IsFloat: runtimeQualified("formatFloat") + "(" + value + ")";
            case IsInt | IsBool: inConcat && depth == 0 ? value : "'${" + value + "}'";
            case IsTypeParameter: inConcat ? value : "'${" + value + "}'";
            case IsReadOnlyArray(underlying):
                stdStringType(underlying, value, inConcat, origin, depth);
            case IsParameterlessEnum(en): value + ".label";
            case IsCyclicEnum(en): cyclicEnumString(en, value, inConcat, origin, subjectUnwrapped);
            case IsPayloadEnum(en): enumLabeledText(en, value, origin, isNullLeafType(t) && !subjectUnwrapped);
            case IsNull | IsUnsupported:
                Context.error("Std.string accepts scalars, enum values, records, and arrays of them only", origin.pos);
                null;
        };
    }

    function hasInstanceToString(cls:ClassType):Bool {
        return PolicyQueries.hasInstanceToString(cls);
    }

    function cyclicEnumString(en:EnumType, value:String, inConcat:Bool, origin:TypedExpr, subjectUnwrapped:Bool = false):String {
        final existing = enumStringNaming.existing(en);
        if (existing != null)
            return existing + "(" + value + ")";
        final name = enumStringNaming.open(en, "stdString" + en.name);
        final body = enumLabeledText(en, "v", origin, !subjectUnwrapped && isNullLeafType(origin.t));
        enumStringNaming.close(en);
        return "(() { String " + name + "(dynamic v) { return " + body + "!; } return " + name + "(" + value + "); })()";
    }

    function isParameterlessEnum(en:EnumType):Bool {
        return PolicyQueries.isParameterlessEnum(en);
    }

    /**
        A payload enum operand renders the labeled constructor form of
        features/34 ruling 2: an immediately-invoked closure switching
        over the generated subclasses, the exhaustive enum subject form
        of features/01 with no default arm. A payload arm binds the
        parameter names and interpolates each argument through its
        operand form; a parameterless arm returns the constructor name.
    **/
    function enumLabeledText(en:EnumType, value:String, origin:TypedExpr, subjectNullable:Bool):String {
        final constructs = [for (ef in en.constructs) ef];
        constructs.sort((a, b) -> Reflect.compare(a.index, b.index));
        final arms:Array<String> = [];
        if (subjectNullable)
            arms.push("case null: return \"null\";");
        for (ef in constructs) {
            final args = switch (ef.type) {
                case TFun(args, _): args;
                case _: [];
            };
            final cls = DartDecl.constructClassName(en.name, ef.name);
            final pattern = qualifiedRef(en.module, cls)
                + (args.length > 0 ? "(" + [for (arg in args) arg.name + ": var " + arg.name].join(", ") + ")" : "()");
            if (args.length == 0) {
                arms.push("case " + pattern + ": return \"" + ef.name + "\";");
                continue;
            }
            final parts = [];
            for (i in 0...args.length) {
                parts.push(args[i].name + "=${" + stdStringType(args[i].t, args[i].name, true, origin) + "}");
            }
            arms.push("case " + pattern + ": return \"" + ef.name + "(" + parts.join(", ") + ")\";");
        }
        return '(() { switch (${value}) { ${arms.join(" ")} } })()';
    }

    function stdStringArg(e:TypedExpr):Null<TypedExpr> {
        return PolicyQueries.stdStringArg(e);
    }

    function stringToolsHex(args:Array<TypedExpr>):String {
        final validated = PolicyQueries.stringToolsHexArgs(args);
        final value = validated.value;
        final digits = validated.digits;
        final valueText = "(" + expr(value) + ")";
        // `hex` reads its argument as u32; a negative int must pass the
        // unsigned view or toRadixString prints a sign (numbers ruling).
        final hex = valueText + ".toUnsigned(32).toRadixString(16).toUpperCase()";
        return digits == null ? hex : hex + ".padLeft(" + expr(digits) + ", \"0\")";
    }

    function isNegativeIntLiteral(e:TypedExpr):Bool {
        return ExpressionPredicates.isNegativeIntLiteral(e);
    }

    function isNullExpr(e:TypedExpr):Bool {
        return ExpressionPredicates.isNullExpr(e);
    }

    /**
        Whether a local binding is a typing-time alias to a statics-only
        class value. Such a class lowers to top-level functions of its
        library; every use of the alias lowers through the flattened
        function names (S.c -> c), so the binding has no Dart lowering
        and drops. The alias must not be read as a bare value or passed
        around, only used as a static-field receiver.
    **/
    function isDeadClassValueBinding(v:TVar, init:TypedExpr):Bool {
        return isStaticsOnlyClassValue(init) && !classValueAliasReadAsValue.exists(v.id);
    }

    /** Routes calls on a marked abstract implementation to extension members. */
    function valueTypeCall(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        switch (stripWrap(fn).expr) {
            case TField(_, FStatic(c, cf)):
                final abs = ValueTypeSupport.markedAbstractOfClass(c.get());
                if (abs == null)
                    return null;
                final field = cf.get();
                if (field.name == "_new") {
                    if (args.length == 0)
                        return qualifiedRef(c.get().module, abs.name) + "()";
                    var argText = expr(args[0]);
                    // A nullable argument into a non-null value-type
                    // representation unwraps (Haxe flowed Null<T> into T;
                    // Dart needs the explicit `!`).
                    if (nullableValue(args[0]) && !isNullLeafType(abs.type))
                        argText = requiredValueText(args[0]);
                    if (isIntOrLongType(emittedType(args[0])) && ValueTypeSupport.isFloatRepresentation(abs))
                        argText = intToFloatText(argText);
                    return ValueTypeSupport.constructorThrows(abs) ? qualifiedRef(c.get().module, ValueTypeSupport.constructorName(abs))
                        + "("
                        + argText
                        + ")" : qualifiedRef(c.get().module, abs.name)
                        + "("
                        + argText
                        + ")";
                }
                if (field.name == "toString" && args.length > 0)
                    return receiverText(args[0]) + ".toStringValue()";
                final op = ValueTypeSupport.operatorOf(abs, field);
                if (op != null) {
                    return switch (op) {
                        case Binary(_): args.length >= 2 ? expr(args[0]) + " " + opStrForValue(op) + " " + expr(args[1]) : qualifiedRef(c.get().module,
                                abs.name);
                        case Unary(_): args.length > 0 ? "-" + expr(args[0]) : qualifiedRef(c.get().module, abs.name);
                    };
                }
                if (ValueTypeSupport.hasReceiver(field) && args.length > 0) {
                    return expr(args[0]) + "." + field.name + "(" + [for (i in 1...args.length) expr(args[i])].join(", ") + ")";
                }
                return qualifiedRef(c.get().module, abs.name) + "." + field.name + "(" + [for (a in args) expr(a)].join(", ") + ")";
            case TField(subj, FInstance(_, _, cf)) | TField(subj, FAnon(cf)):
                final abs = ValueTypeSupport.markedAbstractOfType(subj.t);
                if (abs == null)
                    return null;
                final name = cf.get().name == "toString" ? "toStringValue" : cf.get().name;
                return receiverText(subj) + "." + name + "(" + [for (a in args) expr(a)].join(", ") + ")";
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

    function call(fn:TypedExpr, args:Array<TypedExpr>):String {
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
        // (EmittedChannelRegistry) callArgTexts pre-renders every argument to
        // resolve defaults and records the nullable locals it unwraps. For the
        // inline-lowered special cases below that record is a probe render:
        // its text is discarded, the special case re-renders the argument, and
        // only the second render's text is emitted. Registry writes belong to
        // the emitting render, so the keys the pre-render added are rolled back
        // here; callSpecial re-applies them for the handlers that do emit the
        // pre-rendered text.
        final savedFlow = flowPromotedNonNull.copy();
        final renderedArgs = callArgTexts(fn, args);
        final probeAdded = [for (k in flowPromotedNonNull.keys()) if (!savedFlow.exists(k)) k];
        for (k in probeAdded)
            flowPromotedNonNull.remove(k);
        final outerProbeFlag = probeTextEmitted;
        probeTextEmitted = false;
        final rendered = renderedArgs.join(", ");
        final emitted = callSpecial(fn, args, renderedArgs, rendered);
        final consumed = probeTextEmitted;
        probeTextEmitted = outerProbeFlag;
        if (consumed)
            for (k in probeAdded)
                flowPromotedNonNull.set(k, true);
        return emitted;
    }

    /**
        The inline-lowered special cases of call, dispatched with the
        pre-rendered argument texts. A handler that emits renderedArgs or
        rendered marks probeTextEmitted so call re-applies the pre-render's
        promotions; a handler that re-renders its arguments leaves it false,
        and its own renders are the emitted ones that write the registry.
    **/
    function callSpecial(fn:TypedExpr, args:Array<TypedExpr>, renderedArgs:Array<String>, rendered:String):String {
        switch (fn.expr) {
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "copy" && isArrayType(subj.t)):
                return receiverText(subj) + ".toList()";
            default:
        }
        switch (fn.expr) {
            case TField(_, FStatic(c, cf)) if (c.get().module == "Std" && cf.get().name == "isOfType" && args.length == 2):
                return stdIsOfType(args);
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "get_message" && args.length == 0):
                // Property getter on an exception: the native message
                // field (features/06: messages are display text).
                return receiverText(subj) + ".message";
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "get_previous" && args.length == 0):
                // Property getter on an exception: the chained previous
                // exception (features/06 previous chaining).
                return receiverText(subj) + ".previous";
            case TField(subj, FStatic(c, cf)):
                final cls = c.get();
                final fName = cf.get().name;
                final module = cls.module != "" ? cls.module : (cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name);
                if (cls.pack.length == 0 && cls.name == "StringTools" && fName == "hex") {
                    return stringToolsHex(args);
                }
                if (cls.pack.length == 0 && cls.name == "StringTools" && fName == "trim") {
                    return expr(args[0]) + ".trim()";
                }
                if (cls.pack.length == 0
                    && cls.name == "StringTools"
                    && (fName == "startsWith" || fName == "endsWith")
                    && args.length == 2) {
                    probeTextEmitted = true;
                    return renderedArgs[0] + "." + fName + "(" + renderedArgs[1] + ")";
                }
                if (cls.pack.length == 0 && cls.name == "StringTools") {
                    // StringTools statics without a native Dart/String inline
                    // lowering (lpad, rpad, ltrim, rtrim, replace, ...) route
                    // into the runtime module, mirroring the Kotlin target.
                    // The inline-lowered ones (hex, trim, startsWith,
                    // endsWith) are handled before this point.
                    probeTextEmitted = true;
                    return runtimeQualified("StringTools." + fName) + "(" + rendered + ")";
                }
                if (cls.pack.length == 0 && cls.name == "Lambda" && fName == "has" && args.length == 2) {
                    probeTextEmitted = true;
                    return renderedArgs[0] + ".contains(" + renderedArgs[1] + ")";
                }
                final markedField = findStaticField(cls, fName);
                if (markedField != null && StaticFunctionMarkers.isMarked(markedField)) {
                    final nativeName = markedField.isPublic ? fName : "_" + fName;
                    if (StaticFunctionMarkers.isExtension(markedField)) {
                        if (Compiler.isExtensionFallback(cls, fName)) {
                            // A colliding member name keeps the class namespace:
                            // the receiver stays the first argument of the
                            // class-qualified static call. staticRef is not
                            // usable here because the field is still marked
                            // and it would render the top-level form.
                            final classPrefix = imports.value(cls.module, cls.name);
                            final classHead = classPrefix.length > 0 ? classPrefix + "." + cls.name : cls.name;
                            probeTextEmitted = true;
                            return classHead + "." + nativeName + "(" + rendered + ")";
                        }
                        if (markedField.isPublic) {
                            imports.useExtension(module);
                        }
                        probeTextEmitted = true;
                        return renderedArgs[0] + "." + nativeName + "(" + renderedArgs.slice(1).join(", ") + ")";
                    }
                    probeTextEmitted = true;
                    return qualifiedRef(module, nativeName) + "(" + rendered + ")";
                }
                if (module == "std.UStringPlatform") {
                    return ustringPlatformCall(fName, args, fn);
                }
                if (module == "std.Console") {
                    imports.useDartIo();
                    return switch (fName) {
                        case "log": "stdout.writeln(" + expr(args[0]) + ")";
                        case "error": "stderr.writeln(" + expr(args[0]) + ")";
                        case _: fail(fn, "std.Console." + fName + " has no Dart lowering");
                    };
                }
                if (module == "std.Fs") {
                    return fsCall(fName, args, fn);
                }
                if (module == "std.Env") {
                    return envCall(fName, args, fn);
                }
                if (module == "std.Process") {
                    return processCall(fName, args, fn);
                }
                if (DartTestBinding.isTestPlatformExtern(module)) {
                    return testPlatformCall(fName, args, fn);
                }
                if (module == "std.UStringRT") {
                    probeTextEmitted = true;
                    return runtimeQualified("UString." + fName) + "(" + rendered + ")";
                }
                if (module == "std.Graphemes") {
                    probeTextEmitted = true;
                    return runtimeQualified("Graphemes." + fName) + "(" + rendered + ")";
                }
                if (module == "Math") {
                    // Members with no bare-function form lower onto the
                    // core member of the argument.
                    final mathRetFloat = switch (Context.follow(fn.t)) {
                        case TFun(_, ret): isFloatType(ret);
                        case _: false;
                    };
                    switch (fName) {
                        case "floor":
                            final m = mathRetFloat ? "floorToDouble" : "floor";
                            return "(" + expr(args[0]) + ")." + m + "()";
                        case "ceil":
                            final m = mathRetFloat ? "ceilToDouble" : "ceil";
                            return "(" + expr(args[0]) + ")." + m + "()";
                        case "round":
                            final m = mathRetFloat ? "roundToDouble" : "round";
                            return "(" + expr(args[0]) + ")." + m + "()";
                        case "abs": return "(" + mathFloatArg(args[0]) + ").abs()";
                        case "sqrt":
                            imports.useDartMath();
                            return "math.sqrt(" + mathFloatArg(args[0]) + ")";
                        case "log":
                            imports.useDartMath();
                            return "math.log(" + mathFloatArg(args[0]) + ")";
                        case "min":
                            // Dart's math.min returns num when an int
                            // literal meets a double operand; Haxe's
                            // Math.min(a:Float,b:Float):Float always
                            // promises double, so narrow the result.
                            imports.useDartMath();
                            return "math.min(" + mathFloatArg(args[0]) + ", " + mathFloatArg(args[1]) + ").toDouble()";
                        case "max":
                            imports.useDartMath();
                            return "math.max(" + mathFloatArg(args[0]) + ", " + mathFloatArg(args[1]) + ").toDouble()";
                        case "pow":
                            // math.pow returns num; the call site narrows
                            // to the double the Haxe signature promises.
                            imports.useDartMath();
                            return "math.pow(" + mathFloatArg(args[0]) + ", " + mathFloatArg(args[1]) + ").toDouble()";
                        case "isNaN": return "(" + mathFloatArg(args[0]) + ").isNaN";
                        case "isFinite": return "(" + mathFloatArg(args[0]) + ").isFinite";
                        case _:
                    }
                }
                if (module == "String" && cls.pack.length == 0 && fName == "fromCharCode") {
                    // Dart's factory encodes a supplementary scalar as its
                    // pair, the Haxe semantics for the valid domain.
                    return "String.fromCharCode(" + requiredValueText(args[0]) + ")";
                }
                if (module == "Std") {
                    final s = expr(args[0]);
                    if (fName == "parseFloat")
                        return "(() { final s = "
                            + s
                            +
                            "; var a = 0, b = s.length; bool sp(String c) => c == ' ' || c == '\\t' || c == '\\n' || c == '\\v' || c == '\\f' || c == '\\r'; while (a < b && sp(s[a])) a++; while (b > a && sp(s[b - 1])) b--; final t = s.substring(a, b); var i = 0; if (i < t.length && (t[i] == '+' || t[i] == '-')) i++; var before = 0; while (i < t.length && t.codeUnitAt(i) >= 48 && t.codeUnitAt(i) <= 57) { i++; before++; }; var after = 0; if (i < t.length && t[i] == '.') { i++; while (i < t.length && t.codeUnitAt(i) >= 48 && t.codeUnitAt(i) <= 57) { i++; after++; } }; if (before == 0 && after == 0) return double.nan; if (i < t.length && (t[i] == 'e' || t[i] == 'E')) { i++; if (i < t.length && (t[i] == '+' || t[i] == '-')) i++; final start = i; while (i < t.length && t.codeUnitAt(i) >= 48 && t.codeUnitAt(i) <= 57) i++; if (i == start) return double.nan; }; return i == t.length ? (double.tryParse(t) ?? double.nan) : double.nan; })()";
                    if (fName == "parseInt")
                        return "(() { final s = "
                            + s
                            +
                            "; var a = 0, b = s.length; bool sp(String c) => c == ' ' || c == '\\t' || c == '\\n' || c == '\\v' || c == '\\f' || c == '\\r'; while (a < b && sp(s[a])) a++; while (b > a && sp(s[b - 1])) b--; final t = s.substring(a, b); final neg = t.startsWith('-'); final p = (neg || t.startsWith('+')) ? 1 : 0; final d = t.substring(p); final isHex = d.startsWith('0x') || d.startsWith('0X'); final q = isHex ? d.substring(2) : d; if (q.isEmpty) return null; var i = 0; while (i < q.length && ((q.codeUnitAt(i) >= 48 && q.codeUnitAt(i) <= 57) || (isHex && ((q.codeUnitAt(i) >= 65 && q.codeUnitAt(i) <= 70) || (q.codeUnitAt(i) >= 97 && q.codeUnitAt(i) <= 102))))) i++; if (i != q.length) return null; final n = int.tryParse(isHex ? q : d, radix: isHex ? 16 : 10); if (n == null) return null; final v = neg ? -n : n; return v >= -2147483648 && v <= 2147483647 ? v : null; })()";
                    if (fName == "int") {
                        final arg = stripWrap(args[0]);
                        switch (arg.expr) {
                            case TBinop(OpDiv, l, r) if (isIntTyped(l) && isIntTyped(r)):
                                // Truncating division of two Ints. The
                                // operands must stay parenthesized: a bare
                                // additive left child would otherwise bind
                                // looser than ~/ and the fold would read
                                // `a + (b ~/ 2)` where the intended grouping is `(a + b) ~/ 2`
                                // (StdIntTruncDivParens).
                                return "(" + expr(l) + ") ~/ (" + expr(r) + ")";
                            case _:
                        }
                        return "(" + expr(args[0]) + ").truncate()";
                    }
                    if (fName == "string") {
                        return stdString(args[0], false);
                    }
                }
                if (DartTestBinding.isTestExtern(cls)) {
                    return testCall(fName, args, fn);
                }
                if ((cls.name == "Functional" || cls.name == "__functional_shim" || module == "std.Functional") && fName == "sortedBy") {
                    return sortedByCall(args, fn);
                }
                if ((cls.name == "Functional" || cls.name == "__functional_shim" || module == "std.Functional") && fName == "sumOfFloat" && args.length == 2) {
                    // A closed-list call that survived pipeline expansion
                    // (a closure body or a non-Array receiver) lowers onto
                    // a reduce over the float domain the Haxe signature
                    // names, mirroring the Kotlin and Swift targets.
                    final func = unwrapLambda(args[1]);
                    if (func != null && func.args.length == 1) {
                        final param = func.args[0].v;
                        final body = lambdaBody(func.expr);
                        subst.set(param.id, "_v");
                        final value = expr(body);
                        subst.remove(param.id);
                        return expr(args[0]) + ".fold(0.0, (_acc, _v) => _acc + " + value + ")";
                    }
                    return fail(fn, "sumOfFloat requires a single-argument key function");
                }
                if ((cls.name == "Functional" || cls.name == "__functional_shim" || module == "std.Functional") && fName == "sumOfInt" && args.length == 2) {
                    final func = unwrapLambda(args[1]);
                    if (func != null && func.args.length == 1) {
                        final param = func.args[0].v;
                        final body = lambdaBody(func.expr);
                        subst.set(param.id, "_v");
                        final value = expr(body);
                        subst.remove(param.id);
                        return expr(args[0]) + ".fold(0, (_acc, _v) => _acc + " + value + ")";
                    }
                    return fail(fn, "sumOfInt requires a single-argument key function");
                }
                if ((cls.name == "Functional" || cls.name == "__functional_shim" || module == "std.Functional") && fName == "forEach" && args.length == 2) {
                    return expr(args[0]) + ".forEach(" + expr(args[1]) + ")";
                }
                if (module == "std.SortedMap" && fName == "builder") {
                    // The factory fixes only the comparator's key, so the
                    // value argument cannot infer; the call spells both.
                    // The value type keeps the nullable wrapper Haxe
                    // inferred: Dart generics are covariant, so the built
                    // table still reaches a non-null target field, while
                    // dropping the wrapper narrows put to a non-null
                    // parameter and asserts on every nullable value pushed
                    // into the builder. (BuilderValueKeepsNull)
                    return runtimeQualified("SortedTable.mapBuilder") + "<" + types.of(kTypeOf(fn)) + ", " + types.of(
                        vTypeOf(fn)) + ">(" + sortedComparator(kTypeOf(fn), fn.pos) + ")";
                }
                if (module == "runtime.SortedTable" && (fName == "mapBuilder" || fName == "builder")) {
                    // The map flavor fixes only the comparator's key, so
                    // the value argument cannot infer; the call spells both.
                    return runtimeQualified("SortedTable.mapBuilder") + "<" + types.of(kTypeOf(fn)) + ", " + types.of(vTypeOf(fn)) + ">("
                        + sortedComparator(kTypeOf(fn), fn.pos) + ")";
                }
                if (module == "std.SortedSet" && fName == "builder") {
                    return runtimeQualified("SortedTable.setBuilder")
                        + "<"
                        + types.of(kTypeOf(fn))
                        + ">("
                        + sortedComparator(kTypeOf(fn), fn.pos)
                        + ")";
                }
            case _:
        }
        switch (fn.expr) {
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "alloc" && args.length == 1):
                imports.useTypedData();
                return "Uint8List(" + expr(args[0]) + ")";
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "ofString" && args.length == 1):
                imports.useConvert();
                return "Uint8List.fromList(utf8.encode(" + expr(args[0]) + "))";
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "concat" && args.length == 2):
                imports.useTypedData();
                return "(() { final r = Uint8List(" + expr(args[0]) + ".length + " + expr(args[1]) + ".length); r.setRange(0, " + expr(args[0])
                    + ".length, " + expr(args[0]) + "); r.setRange(" + expr(args[0]) + ".length, r.length, " + expr(args[1]) + "); return r; })()";
            case TCast(inner, _):
                return call(inner, args);
            case TField(subj, FDynamic(name)) if ((name == "length" || name == "get_length") && isStringBuf(subj)):
                return expr(subj) + ".length";
            case TField(subj, FInstance(owner, _, cf)):
                final name = cf.get().name;
                if (isStringSubject(subj)) {
                    if (name == "toLowerCase")
                        return expr(subj) + ".toLowerCase()";
                    if (name == "toUpperCase")
                        return expr(subj) + ".toUpperCase()";
                }
                if (isMapType(subj.t)) {
                    if (name == "exists" && args.length == 1)
                        return expr(subj) + ".containsKey(" + expr(args[0]) + ")";
                    if (name == "get" && args.length == 1)
                        return expr(subj) + "[" + expr(args[0]) + "]";
                    if (name == "set" && args.length == 2)
                        return expr(subj) + "[" + expr(args[0]) + "] = " + expr(args[1]);
                    if (name == "remove" && args.length == 1)
                        return "(" + expr(subj) + ".remove(" + expr(args[0]) + ") != null)";
                    if (name == "clear" && args.length == 0)
                        return expr(subj) + ".clear()";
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
                        return "String.fromCharCodes(" + expr(subj) + ")";
                    }
                }
                final folded = constantAsciiFold(subj, name, args);
                if (folded != null) {
                    return folded;
                }
                // stdlib/01: Bytes.get(i) is a plain index read of the
                // lowered list.
                if (name == "get" && isBytes(stripCast(subj).t)) {
                    return receiverText(subj) + "[" + expr(args[0]) + "]";
                }
                if (name == "set" && args.length == 2 && isBytes(stripCast(subj).t)) {
                    return receiverText(subj) + "[" + expr(args[0]) + "] = " + expr(args[1]);
                }
                if (name == "blit" && args.length == 4 && isBytes(stripCast(subj).t)) {
                    return receiverText(subj) + ".setRange(" + expr(args[0]) + ", " + expr(args[0]) + " + " + expr(args[3]) + ", " + expr(args[1])
                        + ".sublist(" + expr(args[2]) + ", " + expr(args[2]) + " + " + expr(args[3]) + "))";
                }
                if (name == "fill" && args.length == 3 && isBytes(stripCast(subj).t)) {
                    return receiverText(subj)
                        + ".fillRange("
                        + expr(args[0])
                        + ", "
                        + expr(args[0])
                        + " + "
                        + expr(args[1])
                        + ", "
                        + expr(args[2])
                        + ")";
                }
                if (name == "sub" && args.length == 2 && isBytes(stripCast(subj).t)) {
                    imports.useTypedData();
                    return "Uint8List.fromList("
                        + receiverText(subj)
                        + ".sublist("
                        + expr(args[0])
                        + ", "
                        + expr(args[0])
                        + " + "
                        + expr(args[1])
                        + "))";
                }
                if (name == "getString" && args.length == 2 && isBytes(stripCast(subj).t)) {
                    imports.useConvert();
                    return "utf8.decode(" + receiverText(subj) + ".sublist(" + expr(args[0]) + ", " + expr(args[0]) + " + " + expr(args[1])
                        + "), allowMalformed: true)";
                }
                // stdlib/02: the growable byte sink is the plain int
                // list; addByte appends one element.
                if (name == "addByte" && isBytesBuffer(stripCast(subj).t)) {
                    return receiverText(subj) + ".add(" + expr(args[0]) + ")";
                }
                if (name == "add" && args.length == 1 && isBytesBuffer(stripCast(subj).t)) {
                    return receiverText(subj) + ".addAll(" + expr(args[0]) + ")";
                }
                if (name == "getBytes" && isBytesBuffer(stripCast(subj).t)) {
                    imports.useTypedData();
                    return "Uint8List.fromList(" + receiverText(subj) + ")";
                }
                if (name == "push") {
                    probeTextEmitted = true;
                    return receiverText(subj) + ".add(" + rendered + ")";
                }
                if (name == "join") {
                    probeTextEmitted = true;
                    return receiverText(subj) + ".join(" + rendered + ")";
                }
                if (name == "slice" && (args.length == 1 || args.length == 2)) {
                    // Haxe bounds an Array slice at both ends before it
                    // copies: a negative bound counts from the end and stops
                    // at the first element, a bound past the end clamps to
                    // the length, and an end that reaches the start or passes
                    // it yields the empty list. The typer also passes a
                    // synthesized null for an omitted end, which Haxe reads
                    // as the length. Dart's sublist throws on a bound outside
                    // the list, so both bounds are clamped and the omitted end
                    // becomes the length. (ArraySliceClamping)
                    final endOmitted = args.length < 2 || isNullLiteral(args[1]);
                    var body = "(() { final _a = "
                        + receiverText(subj)
                        + "; final _n = _a.length"
                        + "; final _f = "
                        + expr(args[0])
                        + "; final _s = _f < 0 ? (_n + _f < 0 ? 0 : _n + _f) : (_f > _n ? _n : _f);";
                    if (endOmitted) {
                        body += " return _a.sublist(_s); })()";
                    } else {
                        body += " final _t = "
                            + expr(args[1])
                            + "; final _e = _t < 0 ? (_n + _t < 0 ? 0 : _n + _t) : (_t > _n ? _n : _t);"
                            + " return _a.sublist(_s, _e < _s ? _s : _e); })()";
                    }
                    return body;
                }
                if (name == "indexOf" && args.length >= 1) {
                    if (isStringSubject(subj)) {
                        // Haxe String.indexOf searches forward from
                        // startIndex and answers -1 when the needle is
                        // absent; dropping the argument turns a
                        // search-from call into a search-from-zero, so a
                        // loop that advances its own start spins forever.
                        // Dart's String.indexOf throws a RangeError for a
                        // startIndex outside 0..length, where java.lang
                        // String converges it into that range: a negative
                        // start counts from 0 and a start past the length
                        // is clamped to the length (an empty needle then
                        // answers the length, as on the JVM), so the start
                        // is bound once, clamped, and passed through.
                        // The typer passes a synthesized null for an
                        // omitted startIndex, which keeps the plain
                        // one-argument call. (StringIndexOfStartKept)
                        final end = args.length >= 2 && isNullLiteral(args[1]) ? 1 : renderedArgs.length;
                        if (end == 1) {
                            probeTextEmitted = true;
                            return receiverText(subj) + ".indexOf(" + renderedArgs[0] + ")";
                        }
                        probeTextEmitted = true;
                        return "(() { final _s = " + receiverText(subj)
                            + "; final _n = " + renderedArgs[0]
                            + "; final _st0 = " + renderedArgs[1]
                            + "; final _st = _st0 < 0 ? 0 : (_st0 > _s.length ? _s.length : _st0);"
                            + " return _s.indexOf(_n, _st); })()";
                    }
                    final end = args.length >= 2 && isNullLiteral(args[1]) ? 1 : renderedArgs.length;
                    probeTextEmitted = true;
                    return receiverText(subj) + ".indexOf(" + renderedArgs.slice(0, end).join(", ") + ")";
                }
                // Haxe Array members Dart's List names differently or
                // implements under another operation; pop and shift
                // answer null on an empty list like the other targets.
                if (isArrayType(subj.t)) {
                    switch (name) {
                        case "concat" if (args.length == 1):
                            return "(" + receiverText(subj) + " + " + expr(args[0]) + ")";
                        case "splice" if (args.length == 2):
                            // Haxe bounds the call before it removes anything:
                            // a negative length or a position past the length
                            // removes nothing and leaves the list alone, a
                            // negative position counts from the end and stops
                            // at the first element, and a length that reaches
                            // past the end removes only the tail. Dart's
                            // sublist and removeRange throw on a bound outside
                            // the list, so the position is clamped into it and
                            // the count is trimmed to the elements that
                            // remain. (ArraySpliceClamping)
                            return "(() { final _a = "
                                + receiverText(subj)
                                + "; final _sz = _a.length"
                                + "; final _p0 = "
                                + expr(args[0])
                                + "; final _l = "
                                + expr(args[1])
                                + "; final _p = _p0 < 0 ? (_sz + _p0 < 0 ? 0 : _sz + _p0) : (_p0 > _sz ? _sz : _p0);"
                                + " final _c = (_l < 0 || _p0 > _sz) ? 0 : (_l < _sz - _p ? _l : _sz - _p);"
                                + " final _r = _a.sublist(_p, _p + _c); _a.removeRange(_p, _p + _c); return _r; })()";
                        case "reverse" if (args.length == 0):
                            final r = receiverText(subj);
                            return r + ".setAll(0, " + r + ".reversed.toList())";
                        case "unshift" if (args.length == 1):
                            probeTextEmitted = true;
                            return receiverText(subj) + ".insert(0, " + rendered + ")";
                        case "insert" if (args.length == 2):
                            // Haxe bounds the position before the list sees
                            // it: a negative position counts from the end of
                            // the list and stops at the first element, and a
                            // position past the end clamps to the length.
                            // List.insert throws RangeError on an index
                            // outside the list, so the position is clamped
                            // first. (ArrayInsertClamping)
                            return "(() { final _a = " + receiverText(subj) + "; final _n = _a.length; final _p = " + expr(args[0])
                                + "; final _at = _p < 0 ? (_n + _p < 0 ? 0 : _n + _p) : (_p > _n ? _n : _p); _a.insert(_at, " + expr(args[1])
                                + "); })()";
                        case "pop" if (args.length == 0):
                            return "(() { final _a = " + receiverText(subj) + "; return _a.isEmpty ? null : _a.removeLast(); })()";
                        case "shift" if (args.length == 0):
                            return "(() { final _a = " + receiverText(subj) + "; return _a.isEmpty ? null : _a.removeAt(0); })()";
                        case _:
                    }
                }
                if (name == "substring" && isStringSubject(subj)) {
                    // The haxe typer passes a synthesized null for an
                    // omitted ?endIndex; the native suffix overload
                    // carries the one-argument cut.
                    final endOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    if (endOmitted) {
                        return "(() { final _s = "
                            + receiverText(subj)
                            + "; final _from = "
                            + expr(args[0])
                            + "; final _start = _from < 0 ? 0 : (_from > _s.length ? _s.length : _from); return _s.substring(_start); })()";
                    }
                    return "((String _s, int _from, int _to) { final _start = _from < 0 ? 0 : (_from > _s.length ? _s.length : _from); final _end = _to < 0 ? 0 : (_to > _s.length ? _s.length : _to); return _start > _end ? _s.substring(_end, _start) : _s.substring(_start, _end); })("
                        + receiverText(subj)
                        + ", "
                        + expr(args[0])
                        + ", "
                        + expr(args[1])
                        + ")";
                }
                if (name == "substr" && isStringSubject(subj)) {
                    // The haxe typer passes a synthesized null for an
                    // omitted ?len; a negative pos counts from the end
                    // of the code-unit sequence and a negative len
                    // yields the empty string.
                    final lenOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    if (lenOmitted) {
                        return "(() { final _s = "
                            + receiverText(subj)
                            + "; final _pos = "
                            + expr(args[0])
                            +
                            "; final _start = _pos < 0 ? (_s.length + _pos < 0 ? 0 : _s.length + _pos) : (_pos > _s.length ? _s.length : _pos); return _s.substring(_start); })()";
                    }
                    return "(() { final _s = "
                        + receiverText(subj)
                        + "; final _pos = "
                        + expr(args[0])
                        + "; final _len = "
                        + expr(args[1])
                        +
                        "; if (_len < 0) return ''; final _start = _pos < 0 ? (_s.length + _pos < 0 ? 0 : _s.length + _pos) : (_pos > _s.length ? _s.length : _pos); final _end = _start + _len > _s.length ? _s.length : _start + _len; return _s.substring(_start, _end); })()";
                }
                if (name == "charAt" && isStringSubject(subj)) {
                    return receiverText(subj) + "[" + expr(args[0]) + "]";
                }
                if (name == "charCodeAt" && isStringSubject(subj)) {
                    // stdlib/15: evaluate receiver and index once. An out-of-range
                    // index returns null, matching String.charCodeAt on the Haxe
                    // target.
                    return "(() { final _s = "
                        + receiverText(subj)
                        + "; final _i = "
                        + expr(args[0])
                        + "; return _i >= 0 && _i < _s.length ? _s.codeUnitAt(_i) : null; })()";
                }
                // Property reads are typed as calls to get_x. When the
                // accessor is private, use the public Dart getter facade
                // across the library privacy boundary.
                final property = getterOnlyPropertyName(owner.get(), name);
                if (property != null && args.length == 0) {
                    return receiverText(subj) + "." + property;
                }
                // A private method renders under its `_`-prefixed Dart
                // name (feature spec 27); the special cases above are
                // public library APIs.
                probeTextEmitted = true;
                return receiverText(subj) + "." + memberName(owner.get().module, cf, subj.pos) + "(" + rendered + ")";
            case TField(_, FEnum(en, ef)):
                return enumConstruct(en.get(), ef, args);
            case TConst(TSuper):
                // Constructors lower through constructorParts; this arm
                // only serves the analysis fallback.
                probeTextEmitted = true;
                return "super(" + rendered + ")";
            case _:
                probeTextEmitted = true;
                return expr(fn) + "(" + rendered + ")";
        }
    }

    /** A runtime-library top-level or class-static reference with its prefix. */
    function runtimeQualified(name:String):String {
        final prefix = imports.runtimePrefix();
        return prefix.length > 0 ? prefix + "." + name : name;
    }

    /**
        Cursor primitives of the resident UString walk, inlined per call
        against the native string: end is the unit count, codeAt is the
        pair-combining codePointAt, advance adds the surrogate-pair
        width, and fromCodePoint guards the valid domain (an
        out-of-domain argument yields the NUL replacement, matching the
        other target implementations). Business code calls
        std.UString.
    **/
    function ustringPlatformCall(fName:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        if (!imports.selfResident) {
            Context.error("std.UStringPlatform is a resident runtime primitive; business code calls std.UString", fn.pos);
        }
        switch (fName) {
            case "end":
                return expr(args[0]) + ".length";
            case "codeAt":
                // The private pair-combining helper of whichever library
                // inlines the walk (the runtime prelude and the test host
                // each carry one).
                return "_codePointAt(" + expr(args[0]) + ", " + expr(args[1]) + ")";
            case "advance":
                final s = expr(args[0]);
                final i = expr(args[1]);
                return "(" + i + " + (_codePointAt(" + s + ", " + i + ") > 65535 ? 2 : 1))";
            case "substringBetween":
                return expr(args[0]) + ".substring(" + expr(args[1]) + ", " + expr(args[2]) + ")";
            case "fromCodePoint":
                final cp = expr(args[0]);
                return "((" + cp + " >= 0 && " + cp + " <= 1114111 && !(" + cp + " >= 55296 && " + cp + " <= 57343)) ? String.fromCharCode(" + cp
                    + ") : String.fromCharCode(0))";
            case _:
                return fail(fn, "UStringPlatform." + fName + " has no Dart lowering");
        }
    }

    /**
        Host edges of the resident runtime.TestCore, inlined per call:
        raising is a throw of the host failure type, the running test id
        lives in the private top-level state of the test host library
        (this same library TestCore appends into), and plain numbers
        render through toString. Business code never reaches these; it
        calls test extern.
    **/
    function testPlatformCall(fName:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        if (!RuntimeResidents.isTestResident(imports.selfModule)) {
            Context.error("test platform extern is a resident runtime primitive; business code calls test extern", fn.pos);
        }
        switch (fName) {
            case "raise":
                return "throw TestFailure(" + expr(args[0]) + ")";
            case "currentTestId":
                return "_currentTestId";
            case "intToString":
                return "(" + expr(args[0]) + ").toString()";
            case "floatToString":
                return "(" + expr(args[0]) + ").toString()";
            case _:
                return fail(fn, "TestPlatform." + fName + " has no Dart lowering");
        }
    }

    /**
        test extern assertions: scalars route to the TestCore checks with
        the message passed natively; composite values route to the
        generated assertion of their tag (features/19).
    **/
    function testCall(fName:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        final host = imports.runtimeTestPrefix();
        final core = host.length > 0 ? host + ".TestCore" : "TestCore";
        switch (fName) {
            case "ok":
                return core + ".ok(" + expr(args[0]) + ", " + testMessageText(args, 1) + ")";
            case "fail":
                return core + ".fail(" + testMessageText(args, 0) + ")";
            case "equals":
                // The assertion type comes from the actual value: the
                // expected side may be the bare null literal, and
                // following it would unwrap the optionality the route
                // needs to see.
                final t = equalsAssertType(args);
                final message = testMessageText(args, 2);
                if (DartTestTypes.isScalarRoute(t)) {
                    return switch (t) {
                        case TAbstract(a, _) if (a.get().name == "Int"): core
                            + ".equalsInt("
                            + expr(args[0])
                            + ", "
                            + expr(args[1])
                            + ", "
                            + message
                            + ")";
                        case TAbstract(a, _) if (a.get()
                            .name == "Float"): core + ".equalsFloat(" + expr(args[0]) + ", " + expr(args[1]) + ", " + message + ")";
                        case TAbstract(a, _) if (a.get().name == "Bool"): core
                            + ".equalsBool("
                            + expr(args[0])
                            + ", "
                            + expr(args[1])
                            + ", "
                            + message
                            + ")";
                        case TInst(c, _) if (c.get().name == "String"):
                            core
                            + ".equalsString("
                            + expr(args[0])
                            + ", "
                            + expr(args[1])
                            + ", "
                            + message
                            + ")";
                        case _: fail(fn, "test assertion type has no Dart lowering");
                    };
                }
                final tag = DartTestTypes.register(t);
                imports.useTestHelper();
                return "test_helper.assertEquals" + tag + "(" + expr(args[0]) + ", " + expr(args[1]) + ", " + message + ")";
            case _:
                return fail(fn, "test extern." + fName + " has no Dart lowering");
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

    /** The message argument as the native string; null renders empty. */
    function testMessageText(args:Array<TypedExpr>, index:Int):String {
        if (args.length <= index) {
            return "''";
        }
        final m = args[index];
        switch (stripWrap(m).expr) {
            case TConst(TNull):
                return "''";
            case _:
        }
        return switch (Context.follow(m.t)) {
            case TAbstract(a, _) if (a.get().name == "Null"): "(" + expr(m) + " ?? '')";
            case _: expr(m);
        };
    }

    /**
        The one pipeline call the expander leaves in place: sorting by a
        key function. The comparator closure binds the key expressions
        under the expander's parameter names; string keys compare
        through compareTo because native String order is the UTF-16 unit
        order stdlib/07 rules for keys, and integer keys use the same
        numerator. The sort itself is a copy-then-sort cascade: the
        cascade evaluates to the sorted copy.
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
            final comparator = isStringLeafType(bodyExpr.t)
                || isIntLeafType(bodyExpr.t) ? keyA + ".compareTo(" + keyB + ")" : "compare"
                + structKeyTagName(bodyExpr.t)
                + "("
                + keyA
                + ", "
                + keyB
                + ") < 0";
            return "[..." + expr(receiver) + "]..sort((_a, _b) => " + comparator + ")";
        }
        return fail(fn, "sortedBy requires a single-parameter key function");
    }

    /** The record name a structure key carries, per the shape registry. */
    function structKeyTagName(t:Null<Type>):String {
        return switch (Context.follow(t)) {
            case TType(d, _): d.get().name;
            case TAnonymous(anon):
                final def = DartDecl.structTypedefs.get(DartDecl.structureSignature(anon));
                if (def == null) {
                    Context.error("sortedBy key literal must match a named structure typedef", Context.currentPos());
                }
                def.get().name;
            case _: Context.error("sortedBy structure key has no Dart lowering", Context.currentPos());
        };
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
        the unit-order helper of the runtime prelude (native compareTo
        wrapped for the tear-off shape), structures take the per-type
        generated comparison.
    **/
    function sortedComparator(kType:Null<Type>, pos:haxe.macro.Expr.Position):String {
        if (kType == null) {
            Context.error("sorted builder requires an explicit key type", pos);
        }
        return switch (DartType.classifyKey(kType, pos)) {
            case IntKey:
                runtimeQualified("SortedTable.compareInts");
            case StringKey:
                runtimeQualified("compareUnitOrder");
            case StructKey(def, _):
                final cmpName = "compare" + def.name;
                qualifiedRef(def.module, cmpName);
            case DataClassKey(cls, _):
                DartComparisonPlan.comparatorForType(kType, imports);
            case EnumKey(en):
                qualifiedRef(en.module, "compare" + en.name);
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

    /** A variant construct renders as its generated subclass constructor, arguments positional. */
    function enumConstruct(enumDef:EnumType, ef:EnumField, args:Array<TypedExpr>):String {
        if (DartType.isStdResultEnum(enumDef)) {
            final rp = DartType.stdResultParams(ef.type);
            final prefix = imports.runtimePrefix();
            final p = prefix.length > 0 ? prefix + "." : "";
            final typeArgs = rp != null ? "<" + types.of(rp.ok) + ", " + types.of(rp.err) + ">" : "";
            if (ef.name == "Ok") {
                return p + "BoringOk" + typeArgs + "(" + expr(args[0]) + ")";
            }
            return p + "BoringErr" + typeArgs + "(" + expr(args[0]) + ")";
        }
        final enumPrefix = imports.value(enumDef.module, enumDef.name);
        final enumHead = enumPrefix.length > 0 ? enumPrefix + "." + enumDef.name : enumDef.name;
        if (isValueEnum(enumDef))
            return enumHead + "." + DartDecl.dartSafeName(DartDecl.lowerFirst(ef.name));
        final paramTypes = switch (Context.follow(ef.type)) {
            case TFun(v, _): [for (x in v) x.t];
            case _: [];
        };
        final parts = [
            for (i in 0...args.length) {
                final a = args[i];
                final pt = i < paramTypes.length ? paramTypes[i] : null;
                if (pt != null && !isNullLeafType(pt) && !isNullLiteral(a) && nullableValue(a))
                    requiredValueText(a);
                else
                    expr(a);
            }
        ];
        final cls = DartDecl.constructClassName(enumDef.name, ef.name);
        return (enumPrefix.length > 0 ? enumPrefix + "." : "") + cls + "(" + parts.join(", ") + ")";
    }

    static function isValueEnum(en:EnumType):Bool {
        return PolicyQueries.isValueEnum(en);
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
        return [for (i in 0...args.length) {
            final p = i < ps.length ? ps[i] : null;
            final d = target == null ? null : DefaultArgExpander.defaultAt(target.c, target.n, i);
            if (d != null && p != null && isNullLiteral(args[i]))
                // The caller's literal null passes through as null: the
                // callee body materializes the coalescing (param ??
                // default), so null is exactly the value that body is
                // written to consume. Rendering the default text here
                // would leak the callee's own parameter identifier
                // (the CParameterRead default) into the caller's scope,
                // where it does not exist.
                "null";
            else if (d != null && p != null && isNullLeafType(args[i].t)) {
                final isVNull = switch (d) { case VNull: true; default: false; };
                if (isVNull && !isNullLeafType(p))
                    requiredValueText(args[i]);
                else if (guardTernaryNonNull(args[i]))
                    // The argument is a null-guard ternary whose both arms
                    // dart reads non-null (the taken branch unwraps, the
                    // default branch is a typed non-null value), so the
                    // call-site fallback never executes.
                    // (GuardTernaryArgNonNull)
                    expr(args[i]);
                else
                    "(" + expr(args[i]) + " ?? " + defaultArgText(d, p) + ")";
            } else if (p != null && DartType.isStdResultType(p) && isResultReturningCall(args[i]))
                materializeResultCall(args[i]);
            else
                base[i];
        }
        ];
    }

    function constructorArgTexts(cls:ClassType, args:Array<TypedExpr>):Array<String> {
        final ps = cls.constructor == null ? [] : switch (Context.follow(cls.constructor.get().type)) {
            case TFun(v, _): [for (x in v) x.t];
            case _: [];
        };
        // Render every slot up to the full parameter list. A Haxe call may
        // omit trailing parameters that carry a default; Dart's constructor
        // signature keeps such a slot required when a later non-optional
        // parameter follows (e.g. a constant-default `kind` before an
        // optional `locale`), so the call site must supply the default
        // explicitly. The padded texts are threaded into sibling-default
        // resolution so a later default reading an earlier omitted slot
        // resolves to that slot's padded value. For slots the call passes
        // explicitly the padded text is the slot's only render: the second
        // loop must not render the argument again, or a receiver assertion
        // the first pass already emitted (and promoted) is lost.
        final padded:Array<String> = [];
        for (i in 0...ps.length) {
            if (i >= args.length) {
                final d = DefaultArgExpander.defaultAt(cls, "new", i);
                if (d == null) {
                    Context.error("omitted constructor parameter has no default", Context.currentPos());
                }
                final skipInline = switch (d) {
                    case VCoalescing(value): coalescingReferencesPrivateStatic(value);
                    default: false;
                };
                padded.push(skipInline ? "null" : constructorDefaultText(d, ps[i], cls, args, padded));
            } else {
                padded.push(expr(args[i]));
            }
        }
        final out:Array<String> = [];
        for (i in 0...ps.length) {
            final p = ps[i];
            if (i >= args.length) {
                out.push(padded[i]);
                continue;
            }
            final d = DefaultArgExpander.defaultAt(cls, "new", i);
            if (d != null && p != null && isNullLiteral(args[i]) && isArrayType(p)) {
                out.push(emptyArrayText(p));
            } else if (d != null && p != null && isNullLiteral(args[i])) {
                out.push(constructorDefaultText(d, p, cls, args, padded));
            } else if (d != null && p != null && isNullLeafType(args[i].t)) {
                // A coalescing default that references a private static of
                // another module cannot be inlined cross-library; pass the
                // nullable value through and let the callee apply the
                // default internally.
                final skipInline = switch (d) {
                    case VCoalescing(value): coalescingReferencesPrivateStatic(value);
                    default: false;
                };
                if (skipInline) {
                    out.push(padded[i]);
                } else {
                    final isVNull = switch (d) { case VNull: true; default: false; };
                    if (isVNull && !isNullLeafType(p)) {
                        // When the default is null and the parameter type is
                        // non-nullable, coalescing to null is a no-op in Dart;
                        // apply the null assertion instead, deriving it from
                        // the slot's pre-rendered text.
                        out.push(requiredValueTextOf(padded[i], args[i]));
                    } else if (guardTernaryNonNull(args[i])) {
                        // A guard ternary whose arms dart reads non-null
                        // makes the call-site fallback dead.
                        // (GuardTernaryArgNonNull)
                        out.push(padded[i]);
                    } else {
                        // DartCtorCallSiblingDefault: a call-site wrapper applies
                        // the callee default to the passed argument. A default
                        // that reads a sibling parameter resolves to the
                        // argument passed for that sibling slot, so a static
                        // caller with differently named locals never emits the
                        // callee parameter name unbound. No configuration
                        // switch; the report maps this rule to its test.
                        out.push("(" + padded[i] + " ?? " + constructorDefaultText(d, p, cls, args, padded) + ")");
                    }
                }
            } else {
                // The slot was already rendered for the padded array above;
                // reuse that text so a receiver assertion emitted in the
                // first pass survives (a second render would see the local
                // promoted and drop the "!").
                var rendered = padded[i];
                if (p != null && !isNullLiteral(args[i]) && nullableValue(args[i]) && !isNullLeafType(p))
                    rendered = requiredValueTextOf(padded[i], args[i]);
                out.push(isIntOrLongType(emittedType(args[i])) && p != null && isFloatType(p) ? intToFloatText(rendered) : rendered);
            }
        }
        return out;
    }

    function isArrayType(t:Type):Bool {
        return switch (Context.follow(DefaultArgExpander.withoutNull(t))) {
            case TInst(c, _) if (c.get().name == "Array"): true;
            case _: false;
        };
    }

    /** The element type of a Haxe Array, or null for any other shape. */
    function arrayElementType(t:Type):Null<Type> {
        return switch (Context.follow(DefaultArgExpander.withoutNull(t))) {
            case TInst(c, params) if (c.get().name == "Array" && params.length > 0): params[0];
            case _: null;
        };
    }

    /**
        (ArrayGrowthOnIndexWrite) A Haxe Array index write grows the array
        when the index reaches past the end and fills the skipped slots with
        the element type's default; a Dart List throws a RangeError instead.
        The guard grows the list before the write. Only element types whose
        Dart default is representable grow: a nullable element type fills
        with null, a value type with its zero. The guard re-renders the array
        and the index, so it fires only when both are side-effect free to
        re-render. Returns null for every other target shape, leaving that
        assignment to its own lowering.
    **/
    function arrayGrowthGuardLine(l:TypedExpr, depth:Int):Null<String> {
        final target = switch (stripWrap(l).expr) {
            case TArray(arr, index): {arr: arr, index: index};
            case _: return null;
        };
        if (!stableGrowthOperand(target.arr) || !stableGrowthOperand(target.index))
            return null;
        final element = arrayElementType(target.arr.t);
        if (element == null)
            return null;
        final fill = isNullLeafType(element) ? "null" : switch (types.of(element)) {
            case "int" | "double": "0";
            case "bool": "false";
            case _: null;
        };
        if (fill == null)
            return null;
        final list = expr(target.arr);
        final index = expr(target.index);
        return indent(depth) + "while (" + list + ".length <= " + index + ") { " + list + ".add(" + fill + "); }";
    }

    /** Whether re-rendering an operand cannot run anything a second time. */
    function stableGrowthOperand(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(_) | TConst(_) | TTypeExpr(_): true;
            case TField(subj, _): stableGrowthOperand(subj);
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): stableGrowthOperand(inner);
            case _: false;
        };
    }

    /** Whether a coalescing default references a private static of another
        module. Such a default cannot be inlined at a cross-library call
        site (the `_`-prefixed Dart name is library-private); the call site
        passes the nullable value through and the callee applies the
        default internally. */
    function coalescingReferencesPrivateStatic(value:DefaultArgExpander.CoalescingDefaultValue):Bool {
        return switch (value) {
            case CStaticCall(modulePath, className, methodName, _):
                final resolved = tryResolveTypePath(modulePath + "." + className);
                final field = switch (resolved) {
                    case TInst(clsRef, _): findStaticField(clsRef.get(), methodName);
                    case _: null;
                };
                field != null && !field.isPublic && !field.meta.has(":allow") && modulePath != imports.selfModule;
            case CMethodCall(receiver, _, args):
                coalescingReferencesPrivateStatic(receiver) || Lambda.exists(args, coalescingReferencesPrivateStatic);
            case CFieldAccess(receiver, _): coalescingReferencesPrivateStatic(receiver);
            case CConditional(c, t, f): coalescingReferencesPrivateStatic(c) || coalescingReferencesPrivateStatic(t) || coalescingReferencesPrivateStatic(f);
            case CBinaryOp(_, l, r): coalescingReferencesPrivateStatic(l) || coalescingReferencesPrivateStatic(r);
            case CConstructorCall(_, _, args): Lambda.exists(args, coalescingReferencesPrivateStatic);
            default: false;
        };
    }

    function emptyArrayText(t:Type):String {
        return switch (Context.follow(DefaultArgExpander.withoutNull(t))) {
            case TInst(_, params) if (params.length > 0): "<" + types.of(params[0]) + ">[]";
            case TAbstract(a, params) if (a.get().name == "ReadOnlyArray" && params.length > 0): "<" + types.of(params[0]) + ">[]";
            case _: "<dynamic>[]";
        };
    }

    function isNullLiteral(e:TypedExpr):Bool
        return switch (stripWrap(e).expr) {
            case TConst(TNull): true;
            case _: false;
        };

    /** Whether a static field declares nullable: a mutable static
        initialized with null (Haxe `var x:T = null`). */
    function isNullableStaticField(field:ClassField):Bool {
        if (field.isFinal)
            return false;
        final init = StaticFieldHelper.validatedInitializer(field);
        return StaticFieldHelper.isNullInitializer(init);
    }

    function constructorDefaultText(v:DefaultArgExpander.DefaultArgValue, t:Type, cls:ClassType, args:Array<TypedExpr>, renderedArgs:Array<String>):String {
        return switch (v) {
            case VCoalescing(value): constructorCoalescingText(value, t, cls, args, renderedArgs);
            default: defaultArgText(v, t);
        };
    }

    function constructorCoalescingText(value:DefaultArgExpander.CoalescingDefaultValue, targetType:Type, cls:ClassType, args:Array<TypedExpr>, renderedArgs:Array<String>):String {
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
                if (parameterIndex >= 0 && parameterIndex < args.length) {
                    expr(args[parameterIndex]);
                } else if (parameterIndex >= 0 && parameterIndex < renderedArgs.length) {
                    renderedArgs[parameterIndex];
                } else {
                    name;
                }
            case CFieldAccess(CParameterRead(staticPath), ""):
                // A static-field root: the "parameter" carries the Haxe
                // dotted path of the constant; the call-site render must
                // resolve it like the expression-position renderer does,
                // never printing the raw path.
                coalescingStaticFieldText(staticPath);
            case CConditional(c, ifTrue, ifFalse): "(" + constructorCoalescingText(c, targetType, cls, args, renderedArgs) + " ? "
                + constructorCoalescingText(ifTrue, targetType, cls, args, renderedArgs) + " : "
                + constructorCoalescingText(ifFalse, targetType, cls, args, renderedArgs) + ")";
            case CFieldAccess(receiver, fieldName):
                final renderedReceiver = constructorCoalescingText(receiver, targetType, cls, args, renderedArgs);
                fieldName.length == 0 ? renderedReceiver : renderedReceiver + "." + fieldName;
            case CMethodCall(receiver, methodName, callArgs): constructorCoalescingText(receiver, targetType, cls, args, renderedArgs) + "." + methodName + "("
                + [for (a in callArgs) constructorCoalescingText(a, targetType, cls, args, renderedArgs)].join(", ") + ")";
            case CBinaryOp(op, left, right): constructorCoalescingText(left, targetType, cls, args, renderedArgs) + " " + opStr(op) + " "
                + constructorCoalescingText(right, targetType, cls, args, renderedArgs);
            case CStaticCall(modulePath, className, methodName, callArgs):
                constructorStaticCallText(modulePath, className, methodName, callArgs, targetType, cls, args, renderedArgs);
            default: coalescingDefaultText(value, targetType);
        };
    }

    /**
        Static-call rendering inside a constructor coalescing default. Mirrors
        coalescingStaticCallText but resolves the call's own arguments through
        constructorCoalescingText so a parameter read (e.g. `region` in
        `PunctuationGluePlacements.forRegion(region)`) substitutes the actual
        constructor argument.
     */
    function constructorStaticCallText(modulePath:String, className:String, methodName:String, args:Array<DefaultArgExpander.CoalescingDefaultValue>,
            targetType:Type, cls:ClassType, ctorArgs:Array<TypedExpr>, renderedArgs:Array<String>):String {
        if (modulePath == "std.SortedSet" && methodName == "builder")
            return runtimeQualified("SortedTable.setBuilder") + "(" + [for (a in args) constructorCoalescingText(a, targetType, cls, ctorArgs, renderedArgs)].join(", ") + ")";
        if (modulePath == "std.SortedMap" && methodName == "builder") {

            final params = switch (DefaultArgExpander.withoutNull(targetType)) {
                case TInst(c, ps) if (ps.length == 2 && (c.get().name == "SortedMap" || c.get().name == "SortedMapBuilder")): ps;
                case _: [];
            };
            final renderedArgs2 = [for (a in args) constructorCoalescingText(a, targetType, cls, ctorArgs, renderedArgs)];
            if (renderedArgs2.length == 0 && params.length == 2)
                renderedArgs2.push(sortedComparator(params[0], Context.currentPos()));
            return runtimeQualified("SortedTable.mapBuilder")
                + (params.length == 2 ? "<" + types.of(params[0]) + ", " + types.of(DefaultArgExpander.withoutNull(params[1])) + ">" : "")
                + "("
                + renderedArgs2.join(", ")
                + ")";
        }
        final resolved = tryResolveTypePath(modulePath + "." + className);
        final target = switch (resolved) {
            case TInst(clsRef, _):
                // DartPrivateStaticDefault: a static call rendered inside a
                // constructor default resolves the callee through staticRef,
                // the same path the expression renderer uses, so a private
                // callee renders under its `_`-prefixed Dart name wherever
                // the default applies. No configuration switch; the report
                // maps this rule to its test.
                final field = findStaticField(clsRef.get(), methodName);
                final dartName = (field != null && !field.isPublic && !field.meta.has(":allow")) ? "_" + methodName : methodName;
                staticRef(clsRef.get(), dartName);
            case _: null;
        };
        if (target != null)
            return target + "(" + [for (a in args) constructorCoalescingText(a, targetType, cls, ctorArgs, renderedArgs)].join(", ") + ")";
        final prefix = imports.value(modulePath, className);
        return (prefix.length > 0 ? prefix + "." : "") + className + "." + methodName + "("
            + [for (a in args) constructorCoalescingText(a, targetType, cls, ctorArgs, renderedArgs)].join(", ") + ")";
    }

    function defaultArgText(v:DefaultArgExpander.DefaultArgValue, t:Type):String
        return switch (v) {
            case VInt(x): isFloatType(t) ? intToFloatText(Std.string(x)) : Std.string(x);
            case VFloat(x): x;
            case VString(x): quoteString(x);
            case VBool(x): x ? "true" : "false";
            case VNull: "null";
            case VEnum(e, f):
                final enumDef = e.get();
                final prefix = imports.value(enumDef.module, enumDef.name);
                (prefix.length > 0 ? prefix + "." : "") + enumDef.name + "." + DartDecl.lowerFirst(f.name);
            case VCoalescing(x): coalescingDefaultText(x, t);
        };

    function newExpr(c:Ref<ClassType>, params:Array<Type>, args:Array<TypedExpr>):String {
        final cls = c.get();
        final rendered = constructorArgTexts(cls, args).join(", ");
        final valueType = ValueTypeSupport.markedAbstractOfClass(cls);
        if (valueType != null) {
            return ValueTypeSupport.constructorThrows(valueType) ? qualifiedRef(cls.module, ValueTypeSupport.constructorName(valueType))
                + "("
                + rendered
                + ")" : qualifiedRef(cls.module, valueType.name)
                + "("
                + rendered
                + ")";
        }
        final path = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
        if (path == "haxe.Exception") {
            imports.runtime("BoringException");
            return "BoringException(" + rendered + ")";
        }
        switch (path) {
            case "std.StringBuf" | "StringBuf":
                return "<int>[]";
            case "haxe.ds._Map.Map_Impl_":
                return "Map()";
            case "std.HashMap":
                return "Map<" + types.of(params[0]) + ", " + types.of(params[1]) + ">()";
            case "haxe.io.BytesBuffer":
                // The growable byte sink is the plain int list.
                return "<int>[]";
            case "Array":
                return "<" + types.of(params[0]) + ">[]";
            case _:
                // The type arguments ride on the constructor so the call
                // needs no inference to bind them.
                final head = qualifiedRef(cls.module, cls.name);
                return (params.length > 0 ? head + "<" + [for (p in params) types.of(p)].join(", ") + ">" : head) + "(" + rendered + ")";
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
            case TField(_, FStatic(c, cf)):
                // A private static writes under its `_`-prefixed Dart name
                // (feature spec 27), matching the read path and the
                // declaration.
                final cls = c.get();
                final ownerModule = cls.module != "" ? cls.module : (cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name);
                staticRef(cls, memberName(ownerModule, cf, e.pos));
            case _: fail(e, "assignment target has no Dart lowering");
        }, (subj, kind, original) -> switch (kind) {
            case Instance(owner, cf): expr(subj) + "." + memberName(owner.get().module, cf, original.pos);
            case Anonymous(cf): expr(subj) + "." + cf.get().name;
        }, v -> localName(v), (e, _) -> fail(e, "assignment target has no Dart lowering"));
    }

    /**
        A record literal renders as the positional constructor of its
        named class, with the parts reordered to the declaration order
        the constructor takes. The typer leaves the literal's own type
        anonymous even where unification matched the typedef, so the
        class resolves through the shape registry when the expression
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
            if (isResultReturningCall(value)) {
                parts.push(materializeResultCall(value));
            } else {
                parts.push(expr(value));
            }
        }
        final prefix = imports.type(def.module, def.name);
        return (prefix.length > 0 ? prefix + "." + def.name : def.name) + "(" + parts.join(", ") + ")";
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
        final def = DartDecl.structTypedefs.get(DartDecl.structureSignature(anon));
        if (def != null) {
            return def.get();
        }
        final unified = PolicyQueries.matchStructTypedefDefByUnification(anon, DartDecl.structTypedefs);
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

    // ------------------------------------------------------------------
    // Try regions (features/06)
    // ------------------------------------------------------------------

    /**
        Try regions lower as native try/on with typed catch arms. An
        `on` clause only catches its own domain, so unmatched
        exceptions propagate with no rethrow footer. This target has no
        call-site marking. The arm binds the error when
        the handler reads it.
    **/
    function isTryRegion(e:TypedExpr):Bool {
        return PolicyQueries.isTryRegion(e);
    }

    function tryRegionParts(e:TypedExpr):Null<{body:TypedExpr, c:{v:TVar, expr:TypedExpr}}> {
        return PolicyQueries.tryRegionParts(e);
    }

    /** The emitted class name behind the catch arm, with its reference registered. */
    function exceptionClassOf(c:{v:TVar, expr:TypedExpr}):Null<String> {
        return switch (Context.follow(c.v.t)) {
            case TInst(cls, _):
                qualifiedRef(cls.get().module, cls.get().name);
            case _: null;
        };
    }

    /** Whether the handler reads the caught variable. */
    function handlerBindsError(c:{v:TVar, expr:TypedExpr}):Bool {
        return mentionsLocal(c.expr, c.v);
    }

    /**
        Splits a region body or handler into its leading statements and
        its trailing value expression; control-flow tails carry no value.
    **/
    function blockValueLines(e:TypedExpr, depth:Int):{lines:Array<String>, value:Null<String>} {
        final parts = PolicyQueries.blockValueParts(e);
        final subj = parts.stringBufSubject;
        if (subj != null) {
            final lines = blockLines(parts.body, depth);
            final checks = stringBufToStringCheckLines(subj, depth);
            return {lines: lines.concat(checks), value: "String.fromCharCodes(" + expr(subj) + ")"};
        }
        return {lines: blockLines(parts.body, depth), value: parts.value == null ? null : expr(parts.value)};
    }

    function catchHeaderLine(c:{v:TVar, expr:TypedExpr}, clsName:String, depth:Int):String {
        if (handlerBindsError(c)) {
            return indent(depth) + "} on " + clsName + " catch (" + localName(c.v) + ") {";
        }
        return indent(depth) + "} on " + clsName + " {";
    }

    /** Statement-position region: the handler runs as a block. */
    function tryStatementLines(body:TypedExpr, c:{v:TVar, expr:TypedExpr}, depth:Int):Array<String> {
        final clsName = exceptionClassOf(c);
        if (clsName == null) {
            return fail(c.expr, "try region catch type is not an exception class");
        }
        final out = [indent(depth) + "try {"];
        final savedTryPromoted = flowPromotedNonNull.copy();
        for (l in blockLines(statementsOf(body), depth + 1, true))
            out.push(l);
        out.push(catchHeaderLine(c, clsName, depth));
        catchVars.set(c.v.id, true);
        // The try body's promotions do not reach the catch arm: dart
        // restarts flow at the arm from the pre-try state, because the
        // exception could have been thrown anywhere in the body.
        // (CatchArmPromotionReset)
        flowPromotedNonNull.clear();
        for (k in savedTryPromoted.keys())
            flowPromotedNonNull.set(k, savedTryPromoted.get(k));
        final handler = blockLines(statementsOf(c.expr), depth + 1, true);
        catchVars.remove(c.v.id);
        for (l in handler)
            out.push(l);
        // Nothing asserted inside the body survives the merge either.
        flowPromotedNonNull.clear();
        for (k in savedTryPromoted.keys())
            flowPromotedNonNull.set(k, savedTryPromoted.get(k));
        out.push(indent(depth) + "}");
        return out;
    }

    /**
        Initializer-position region: definite assignment binds the local
        through both arms. The declaration carries the type because it
        has no initializer to infer from.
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
        final out = [indent(depth) + types.of(v.t) + " " + name, indent(depth) + "try {"];
        final body = blockValueLines(parts.body, depth + 1);
        if (body.value == null) {
            return fail(region, "try region body has no value");
        }
        for (l in body.lines)
            out.push(l);
        if (!armPrefixThrows(parts.body)) {
            out.push(indent(depth + 1) + name + " = " + body.value);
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
        if (!armPrefixThrows(parts.c.expr)) {
            out.push(indent(depth + 1) + name + " = " + handler.value);
        }
        out.push(indent(depth) + "}");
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
        final out = [indent(depth) + "try {"];
        final body = blockValueLines(parts.body, depth + 1);
        if (body.value == null) {
            return fail(region, "try region body has no value");
        }
        for (l in body.lines)
            out.push(l);
        if (!armPrefixThrows(parts.body)) {
            out.push(indent(depth + 1) + "return " + body.value);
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
        if (!armPrefixThrows(parts.c.expr)) {
            out.push(indent(depth + 1) + "return " + handler.value);
        }
        out.push(indent(depth) + "}");
        return out;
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

    // ------------------------------------------------------------------
    // String buffer checks (stdlib/08)
    // ------------------------------------------------------------------

    /**
        stdlib/08 string-buffer checks (Dart): the buffer is the int list
        of its UTF-16 units, every checked operation reads the trailing
        unit through a list index, and the fault constructs the compiled
        std.UStringException with the UnpairedSurrogate variant. A throw
        is a statement here, so the checked operations lower at
        statement, binding, or return position only. An empty buffer
        holds no trailing unit; -1 fails every range check the way the
        NaN tail read in the TS implementation.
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
        final name = freshTailName();
        final buf = expr(subj);
        return {
            name: name,
            lines: [
                indent(depth) + "final " + name + " = " + buf + ".length > 0 ? " + buf + "[" + buf + ".length - 1] : -1"
            ]
        };
    }

    function stringBufFaultThrow(depth:Int, unit:String):String {
        return indent(depth)
            + "throw "
            + qualifiedRef("std.UStringException", "UStringException")
            + "("
            + qualifiedRef("std.UStringFault", DartDecl.constructClassName("UStringFault", "UnpairedSurrogate"))
            + "("
            + unit
            + "))";
    }

    function needsStringBufPartParens(part:String):Bool {
        return part.indexOf(" + ") >= 0 || part.indexOf(" ? ") >= 0 || part.indexOf(" ?? ") >= 0;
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
        if (parts.name == "add") {
            final part = expr(args[0]);
            // The added string starts with a trail unit or the held lead
            // stays paired: only the unpaired case faults. codeUnits is
            // the unit view of the native string; the argument
            // expressions are pure (locals, parameters, literals).
            // The added part may be a string concatenation; parenthesize
            // before appending the unit-view reads so `.length` binds to
            // the whole part.
            final partParen = needsStringBufPartParens(part) ? "(" + part + ")" : part;
            lines.push(indent(depth) + "if (" + tail + " >= 55296 && " + tail + " <= 56319 && !(" + partParen + ".length > 0 && " + partParen
                + ".codeUnitAt(0) >= 56320 && " + partParen + ".codeUnitAt(0) <= 57343)) {");
            lines.push(stringBufFaultThrow(depth + 1, tail));
            lines.push(indent(depth) + "}");
            lines.push(indent(depth) + buf + ".addAll(" + partParen + ".codeUnits)");
        } else {
            final uRaw = expr(args[0]);
            final u = isNullLeafType(args[0].t) ? "(" + uRaw + ")!" : uRaw;
            lines.push(indent(depth) + "if (" + u + " >= 56320 && " + u + " <= 57343) {");
            lines.push(indent(depth + 1) + "if (!(" + tail + " >= 55296 && " + tail + " <= 56319)) {");
            lines.push(stringBufFaultThrow(depth + 2, u));
            lines.push(indent(depth + 1) + "}");
            lines.push(indent(depth) + "} else if (" + tail + " >= 55296 && " + tail + " <= 56319) {");
            lines.push(stringBufFaultThrow(depth + 1, tail));
            lines.push(indent(depth) + "}");
            lines.push(indent(depth) + buf + ".add(" + u + ")");
        }
        return lines;
    }

    function stringBufToStringCheckLines(subj:TypedExpr, depth:Int):Array<String> {
        final tailRead = stringBufTailLines(subj, depth);
        final lines = tailRead.lines;
        final tail = tailRead.name;
        lines.push(indent(depth) + "if (" + tail + " >= 55296 && " + tail + " <= 56319) {");
        lines.push(stringBufFaultThrow(depth + 1, tail));
        lines.push(indent(depth) + "}");
        return lines;
    }

    function stringBufToStringBindingLines(v:TVar, call:TypedExpr, depth:Int):Array<String> {
        final subj = stringBufToStringSubject(call);
        final lines = stringBufToStringCheckLines(subj, depth);
        final kw = mutated.exists(v.id) ? "var" : "final";
        lines.push(indent(depth) + kw + " " + localName(v) + " = String.fromCharCodes(" + expr(subj) + ")");
        return lines;
    }

    function stringBufToStringReturnLines(call:TypedExpr, depth:Int):Array<String> {
        final subj = stringBufToStringSubject(call);
        final lines = stringBufToStringCheckLines(subj, depth);
        lines.push(indent(depth) + "return String.fromCharCodes(" + expr(subj) + ")");
        return lines;
    }

    /**
        Message accessor on a caught exception: the property getter reads as
        the native message field (features/06: messages are display text).
    **/
    function isCatchMessageAccess(subj:TypedExpr, name:String):Bool {
        if (name != "message" && name != "get_message") {
            return false;
        }
        return switch (stripWrap(subj).expr) {
            case TLocal(v): catchVars.exists(v.id);
            case _: false;
        };
    }

    // ------------------------------------------------------------------
    // Variant switches (stdlib/03)
    // ------------------------------------------------------------------

    /**
        A variant switch lowers as a switch statement over object
        patterns of the generated subclasses. The arms bind payloads
        through `field: var name` subpatterns; the sealed hierarchy
        keeps the statement exhaustive with no default arm.
    **/
    function switchStatement(sw:TypedExpr, depth:Int):Array<String> {
        final stripped = stripWrap(sw);
        switch (stripped.expr) {
            case TSwitch(subj, cases, def):
                final unwrappedSubj = stripWrap(subj);
                final se = switch (unwrappedSubj.expr) {
                    case TEnumIndex(inner): inner;
                    case _: unwrappedSubj;
                };
                final rSwitch = resultSwitchReturn(stripped, se, cases, def, depth, true, true);
                if (rSwitch != null) {
                    return rSwitch;
                }
            case _:
        }
        final lines = switchReturn(sw, depth, true);
        final out:Array<String> = [];
        for (line in lines) {
            final marker = "return ";
            final p = line.indexOf(marker);
            if (p >= 0) {
                out.push(line.substr(0, p) + line.substr(p + marker.length));
                // Statement-position switch arms must not fall through to the
                // next variant. Return-position arms retain their returns.
                out.push(indent(depth + 2) + "break;");
            } else {
                out.push(line);
            }
        }
        return out;
    }

    function switchAssign(target:TypedExpr, sw:TypedExpr, depth:Int):Array<String> {
        final lines = switchReturn(sw, depth, true);
        final prefix = indent(depth + 2) + "return ";
        final out:Array<String> = [];
        for (line in lines) {
            if (StringTools.startsWith(line, prefix)) {
                out.push(indent(depth + 2) + assignTarget(target) + " = " + line.substr(prefix.length));
                // Statement-position switch arms must not fall through to the
                // next variant. Return-position arms retain their returns.
                out.push(indent(depth + 2) + "break;");
            } else {
                out.push(line);
            }
        }
        return out;
    }

    /**
        Expression-position variant switches use a small immediately-invoked
        function. The existing statement lowering keeps the target's pattern
        matching and arm handling in one place; the closure supplies the value
        that Dart requires when the switch is nested in another expression.
    **/
    function switchExpression(sw:TypedExpr):String {
        final propExpr = tryResultPropExpression(sw);
        if (propExpr != null) {
            return propExpr;
        }
        final lines = switchReturn(sw, 1);
        final out = ["(() {"];
        for (line in lines) {
            final trimmed = StringTools.rtrim(line);
            if (StringTools.startsWith(StringTools.ltrim(trimmed), "return ") && !StringTools.endsWith(trimmed, ";"))
                out.push(trimmed + ";");
            else
                out.push(trimmed);
        }
        out.push("})()");
        return out.join("\n");
    }

    function switchReturn(sw:TypedExpr, depth:Int, reservedPayloadNames:Bool = false):Array<String> {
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
        final rSwitch = resultSwitchReturn(sw, se, switchParts.cases, switchParts.def, depth, reservedPayloadNames);
        if (rSwitch != null) {
            return rSwitch;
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
            final out = [indent(depth) + "switch (" + expr(se) + ") {"];
            for (c in switchParts.cases) {
                for (v in c.values) {
                    out.push(indent(depth + 1) + "case " + expr(v) + ":");
                }
                for (l in valueSwitchArmLines(c.expr, depth + 2))
                    out.push(l);
            }
            if (switchParts.def != null) {
                out.push(indent(depth + 1) + "default:");
                for (l in valueSwitchArmLines(switchParts.def, depth + 2))
                    out.push(l);
            }
            out.push(indent(depth) + "}");
            return out;
        }
        final subjRendered = expr(se);
        final table = enumTable(se);
        final out = [indent(depth) + "switch (" + subjRendered + ") {"];
        final payloadPrefix = payloadScopeDepth == 0 ? "_p" : "_p" + payloadScopeDepth + "_";
        payloadScopeDepth += 1;
        for (c in switchParts.cases) {
            // A Haxe case may list several constructors sharing one arm
            // (`case CjkText | CjkPunctuation:`). Dart spells each as its
            // own consecutive case label over the same body.
            final patterns = [
                for (v in c.values)
                    switch (v.expr) {
                        case TConst(TInt(idx)):
                            final info = table.get(idx);
                            if (info == null) {
                                payloadScopeDepth -= 1;
                                return fail(sw, "variant switch case index has no construct");
                            }
                            final names = payloadNames(info.field);
                            final used = usedPayloadIndices(c.expr, info.field);
                            final bindings = [
                                for (i in 0...names.length)
                                    if (used.indexOf(i) >= 0) names[i] + ": var " + (reservedPayloadNames ? payloadBindingName(info.field, i, payloadPrefix) : names[i])
                            ];
                            final cls = DartDecl.constructClassName(info.enumName, info.name);
                            bindings.length == 0
                                && info.valueEnum ? qualifiedRef(info.module,
                                    info.enumName) + "." + DartDecl.lowerFirst(info.name) : qualifiedRef(info.module,
                                        cls) + (bindings.length > 0 ? "(" + bindings.join(", ") + ")" : "()");
                        case _:
                            payloadScopeDepth -= 1;
                            return fail(sw, "variant switch case is not a constant index");
                    }
            ];
            for (p in patterns)
                out.push(indent(depth + 1) + "case " + p + ":");
            for (l in armLines(c.expr, depth + 2, reservedPayloadNames, sw.t, payloadPrefix))
                out.push(l);
        }
        payloadScopeDepth -= 1;
        if (switchParts.def != null) {
            return fail(sw, "variant switch carries a default arm (V15)");
        }
        out.push(indent(depth) + "}");
        return out;
    }

    function armLines(e:TypedExpr, depth:Int, reservedPayloadNames:Bool = false, ?switchType:Type, payloadPrefix:String = "_p"):Array<String> {
        final out:Array<String> = [];
        var value:Null<String> = null;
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
                        final declHead = PolicyQueries.isNullableType(v.t) && !PolicyQueries.isNullableType(init.t)
                            ? types.of(v.t) + " "
                            : (mutated.exists(v.id) ? "var " : "final ");
                        out.push(indent(depth) + declHead + localName(v) + " = " + expr(init) + ";");
                    }
                case PlainDecl(v, init):
                    final kw = mutated.exists(v.id) ? "var " : "final ";
                    out.push(indent(depth) + kw + localName(v) + " = " + expr(init) + ";");
                case OtherStatement(s, returnValue, isLast):
                    if (isLast) {
                        final armStmt = returnValue == null ? stripWrap(s) : null;
                        final isVoidType = armStmt != null && switch (Context.follow(armStmt.t)) {
                            case TAbstract(a, _) if (a.get().name == "Void"): true;
                            case _: false;
                        };
                        final isVoidArm = armStmt != null && switch (armStmt.expr) {
                            case TIf(_, _, null) | TWhile(_, _, _): true;
                            case TIf(_, _, _) if (isVoidType): true;
                            case _: false;
                        };
                        if (isVoidArm) {
                            for (l in stmtLines(s, depth))
                                out.push(l);
                        } else {
                            // A Float-typed switch with an int literal arm types
                            // as num in Dart; Haxe's Float unification promises
                            // double, so widen the int arm.
                            final armValue = returnValue != null ? returnValue : s;
                            value = if (switchType != null && isFloatType(switchType) && isIntOrLongType(emittedType(armValue)))
                                intToFloatText(expr(armValue)) else (returnValue != null ? expr(returnValue) : expr(s));
                        }
                    } else {
                        // A case body may carry statements before its value
                        // expression (a mutation, a guard check that throws);
                        // each renders before the arm value and only the final
                        // statement supplies the value
                        // (DartSwitchArmStatements).
                        for (l in stmtLines(s, depth + 1))
                            out.push(l);
                    }
                case MissingInit(s):
                    Context.error("dart target: declaration without initializer has no lowering", s.pos);
            }
        }
        if (value == null) {
            final isVoid = switch (Context.follow(e.t)) {
                case TAbstract(a, _) if (a.get().name == "Void"): true;
                case _: false;
            };
            if (isVoid) {
                out.push(indent(depth) + "break;");
                return out;
            }
            return fail(e, "variant switch arm has no value");
        }
        out.push(indent(depth) + "return " + value);
        return out;
    }

    function valueSwitchArmLines(e:TypedExpr, depth:Int):Array<String> {
        final out:Array<String> = [];
        final stmts = switch (stripWrap(e).expr) {
            case TBlock(ss): ss;
            case _: [e];
        };
        if (stmts.length == 0) {
            out.push(indent(depth) + "break;");
            return out;
        }
        final isVoid = switch (Context.follow(e.t)) {
            case TAbstract(a, _) if (a.get().name == "Void"): true;
            case _: false;
        };
        var emittedReturn = false;
        var value:Null<String> = null;
        for (i in 0...stmts.length) {
            final s = stripWrap(stmts[i]);
            final isLast = i == stmts.length - 1;
            switch (s.expr) {
                case TReturn(ret):
                    if (ret == null) {
                        out.push(indent(depth) + "return;");
                    } else {
                        out.push(indent(depth) + "return " + expr(ret) + ";");
                    }
                    emittedReturn = true;
                case TBreak | TContinue:
                    for (l in stmtLines(s, depth))
                        out.push(l);
                    emittedReturn = true;
                case _:
                    if (isLast && !isVoid) {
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
            out.push(indent(depth) + "break;");
            return out;
        }
        out.push(indent(depth) + "return " + value + ";");
        return out;
    }

    function enumTable(se:TypedExpr):Map<Int, {
        name:String,
        field:EnumField,
        enumName:String,
        module:String,
        valueEnum:Bool
    }> {
        final table = new Map<Int, {
            name:String,
            field:EnumField,
            enumName:String,
            module:String,
            valueEnum:Bool
        }>();
        switch (se.t) {
            case TEnum(e, _):
                final en = e.get();
                for (name => ef in en.constructs) {
                    table.set(ef.index, {
                        name: name,
                        field: ef,
                        enumName: en.name,
                        module: en.module,
                        valueEnum: isValueEnum(en)
                    });
                }
            case _:
                return fail(se, "variant switch subject is not a variant value");
        }
        return table;
    }

    function payloadBindingName(ef:EnumField, index:Int, prefix:String = "_p"):String {
        return prefix + index;
    }

    function payloadNames(ef:EnumField):Array<String> {
        return PolicyQueries.payloadNames(ef);
    }

    /**
        The payload positions one arm reads. The typer binds every pattern
        variable through a hidden extraction local and, when the pattern
        names it, a forwarding declaration whose initializer is that local
        alone; a bare chain reference binds the name. A position
        counts as read only when the arm references the name it binds.
        Unread positions drop their subpatterns entirely.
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

    function payloadName(ef:EnumField, index:Int):String {
        final names = payloadNames(ef);
        return index < names.length ? names[index] : "v" + index;
    }

    // ------------------------------------------------------------------
    // String interpolation
    // ------------------------------------------------------------------

    /**
        Whether a `+` expression produces a string: Dart has no string
        concatenation with numbers, so a non-string leaf renders through
        interpolation instead.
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
        };
    }

    /**
        A string concatenation with any non-string leaf renders as a
        literal with interpolations; an all-string chain keeps the `+`
        operator. A leaf that is itself a weaker binary operator
        parenthesizes, because the flattened join no longer carries the
        nesting the operand rules would have restored.
    **/
    function templateLiteral(l:TypedExpr, r:TypedExpr):String {
        final leaves:Array<TypedExpr> = [];
        flattenAdd(l, leaves);
        leaves.push(r);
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
        if (allStrings) {
            var out = "";
            for (i in 0...leaves.length) {
                out += (i > 0 ? " + " : "") + templateLeaf(leaves[i]);
            }
            return out;
        }
        final b = new StringBuf();
        b.addChar('"'.code);
        for (leaf in leaves) {
            switch (leaf.expr) {
                case TConst(TString(s)):
                    b.add(escapeInterpolation(s));
                // Dart interpolation carries no escape: the braces alone
                // delimit the hole.
                case _:
                    final stdArg = stdStringArg(leaf);
                    b.add("${" + (stdArg == null ? expr(leaf) : stdString(stdArg, true)) + "}");
            }
        }
        b.addChar('"'.code);
        return b.toString();
    }

    /**
        A flattened leaf: right-nested additions keep no parentheses;
        weaker operators take them. An optional String leaf unwraps: the
        source guards it null before the concatenation (the Haxe typer
        flows the checked value through), and Dart needs the unwrap a
        guarded local does not get implicitly.
    **/
    function templateLeaf(leaf:TypedExpr):String {
        return switch (stripWrap(leaf).expr) {
            case TBinop(OpAdd, _, _): expr(leaf);
            case TBinop(_, _, _): "(" + expr(leaf) + ")";
            case TLocal(_) if (optionalValued(leaf)): expr(leaf);
            case _:
                // A leaf already proven non-null in this flow scope (a null
                // guard, a non-null initializer, an earlier unwrap) renders
                // bare: dart reports the unwrap of a promoted local as having
                // no effect. (TemplateLeafPromoted)
                nullableStringLeaf(leaf) && !provenNonNull(leaf) && !flowPromotedLocal(leaf) ? expr(leaf) + "!" : expr(leaf);
        };
    }

    /** Whether a concat leaf is a nullable String that needs unwrapping. */
    function nullableStringLeaf(leaf:TypedExpr):Bool {
        if (!isNullLeafType(leaf.t) && !optionalValued(leaf)) {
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

    function provenNonNull(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): nonNullLocals.exists(v.id);
            case _: false;
        };
    }



    /**
        Bottom-up presence derivation for one value use (phase-1 foundation,
        mirrors Kotlin presenceOf). Folds the existing Dart null state -
        isNullLiteral, nullableValue, provenNonNull, coalescingYieldsNonNull,
        flowPromotedLocal - into one Presence enum. A MaybeAbsent result is
        exactly the value that currently gains a postfix "!": the skip
        conditions match requiredValueText one-for-one. requiredValueText /
        requiredValueTextOf (the central "!" emission) consume this from
        phase 2; the remaining inline "!" sites and the dead null-aware sites
        follow in later phases.

        -d dart_presence_crosscheck=<path> records each decision to <path> so
        the derived presence can be compared against dart analyze's own flow
        judgment (the analyzer is the second direction of the comparison).
    **/
    function dartPresence(e:TypedExpr):Presence {
        if (isNullLiteral(e)) {
            tracePresenceDecision(e, NullLiteral, false, false, false, false, true);
            return NullLiteral;
        }
        final nullable = nullableValue(e);
        final proven = provenNonNull(e);
        final coalescing = coalescingYieldsNonNull(e);
        final flow = flowPromotedLocal(e);
        final needsUnwrap = nullable && !proven && !coalescing && !flow;
        final presence = needsUnwrap ? MaybeAbsent : Present;
        tracePresenceDecision(e, presence, nullable, proven, coalescing, flow, false);
        return presence;
    }

    /**
        Crosscheck trace: writes one presence decision per value use to the
        path named by -d dart_presence_crosscheck. Each line records the
        decision plus every contributing predicate so the derived presence can
        be compared against dart analyze's own flow judgment.
    **/
    function tracePresenceDecision(e:TypedExpr, presence:Presence, nullable:Bool, proven:Bool,
            coalescing:Bool, flow:Bool, nullLit:Bool):Void {
        final tracePath = Context.definedValue("dart_presence_crosscheck");
        if (tracePath == null)
            return;
        final unwrapped = stripWrap(e);
        final line = Std.string(currentField) + "\t" + Std.string(unwrapped.pos) + "\t"
            + Std.string(presence) + "\t"
            + "nullable=" + nullable + "\t"
            + "proven=" + proven + "\t"
            + "coalescing=" + coalescing + "\t"
            + "flow=" + flow + "\t"
            + "nullLit=" + nullLit + "\n";
        final output = sys.io.File.append(tracePath, false);
        output.writeString(line);
        output.close();
    }

    /**
        Phase-1 coerce adapter: routes a lowered value through DartCoerce.coerce
        so the entry type-checks before any site consumes it (phase 2). Uncalled
        here, so output stays byte-identical.
    **/
    function dartCoerce(value:Lowered, dest:Destination):String {
        return DartCoerce.coerce(value, dest);
    }
    function isNonNullNormalization(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TIf(c, _, f) if (f != null): nullGuardLocal(c) != null;
            case _: false;
        };
    }

    /**
        (GuardReturnPromotion) Whether a branch exits on every path by
        return or throw, so a null guard paired with this branch promotes
        the guarded local for the statements that follow. Only the last
        statement of the branch is inspected: guards rendered by this
        backend end in a return.
    **/
    function branchTerminates(e:TypedExpr):Bool {
        final stmts = statementsOf(e);
        if (stmts.length == 0)
            return false;
        return switch (stripWrap(stmts[stmts.length - 1]).expr) {
            case TReturn(_): true;
            case TThrow(_): true;
            // continue/break leave the guarded path too: the null case never
            // reaches the statements after the if. (GuardContinueBreak)
            case TContinue: true;
            case TBreak: true;
            case _: false;
        };
    }

    /**
        Whether a then-arm assigns a non-null value to the guarded local
        (the null-defaulting form if (x == null) x = default). The
        local is definitely non-null after the if even when it was
        mutated earlier in the function. (NullDefaultAssignPromotion)
    **/
    function nullDefaultsBranch(e:TypedExpr, v:TVar):Bool {
        return switch (stripWrap(e).expr) {
            case TBinop(OpAssign, lhs, rhs):
                switch (stripWrap(lhs).expr) {
                    case TLocal(lv): lv.id == v.id && !isNullLeafType(rhs.t) && !optionalValued(rhs) && !isNullLiteral(rhs);
                    case _: false;
                }
            case TBlock(stmts):
                stmts.length > 0 && nullDefaultsBranch(stmts[stmts.length - 1], v);
            case _: false;
        };
    }

    function isNotNullGuard(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TBinop(OpNotEq, _, _): true;
            case _: false;
        };
    }

    /** Flatten a boolean-and chain into its operands, left to right. */
    function flattenBoolAnd(e:TypedExpr, into:Array<TypedExpr>):Void {
        return switch (stripWrap(e).expr) {
            case TBinop(OpBoolAnd, l, r):
                flattenBoolAnd(l, into);
                flattenBoolAnd(r, into);
            case _: into.push(stripWrap(e));
        };
    }

    /**
        The local a boolean-OR chain null-guards. The null case makes the whole
        chain true, so a terminating then arm leaves the local non-null
        afterwards. (OrGuardReturn)
    **/
    function nullGuardLocalAny(e:TypedExpr):Null<TVar> {
        if (e == null)
            return null;
        return switch (stripWrap(e).expr) {
            case TBinop(OpBoolOr, l, r):
                final left = nullGuardLocalAny(l);
                left != null ? left : nullGuardLocalAny(r);
            case TBinop(OpEq, l, r):
                switch (stripWrap(r).expr) {
                    case TConst(TNull): switch (stripWrap(l).expr) {
                            case TLocal(v): v;
                            case _: null;
                        }
                    case _: null;
                }
            case _: null;
        };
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

    /**
        The non-null operand of a null comparison, or null when the
        comparison does not guard a single expression. Unlike
        nullGuardLocal this accepts any expression shape (a method call
        like `map.get(k)`), so the ternary renderer can unwrap the branch
        the guard protects.
    **/
    function nullGuardExpr(e:Null<TypedExpr>):Null<TypedExpr> {
        if (e == null)
            return null;
        return switch (stripWrap(e).expr) {
            case TBinop(OpEq, l, r) | TBinop(OpNotEq, l, r):
                switch (stripWrap(r).expr) {
                    case TConst(TNull): l;
                    case _: switch (stripWrap(l).expr) {
                            case TConst(TNull): r;
                            case _: null;
                        }
                }
            case _: null;
        };
    }

    /**
        The receiver and key of a has-guard condition (`m.has(k)` or a
        map `m.exists(k)`), or null when the condition is not one. The
        ternary renderer pairs this with the branch that reads the same
        receiver and key through `get` to unwrap it.
    **/
    function hasGuardExpr(e:Null<TypedExpr>):Null<{receiver:TypedExpr, key:TypedExpr}> {
        if (e == null)
            return null;
        return switch (stripWrap(e).expr) {
            case TCall(fn, args) if (args.length == 1):
                switch (stripWrap(fn).expr) {
                    case TField(subj, fa) if (fieldName(fa) == "has" || fieldName(fa) == "exists"):
                        {receiver: subj, key: args[0]};
                    case _: null;
                }
            case _: null;
        };
    }

    /** Whether the branch reads the guarded map entry (a `get` call on the
        same receiver with the same key, rendered-text comparison). **/
    function isGuardedMapRead(branch:TypedExpr, guard:{receiver:TypedExpr, key:TypedExpr}):Bool {
        return switch (stripWrap(branch).expr) {
            case TCall(fn, args) if (args.length == 1):
                switch (stripWrap(fn).expr) {
                    case TField(subj, fa) if (fieldName(fa) == "get"):
                        structurallySame(subj, guard.receiver) && structurallySame(args[0], guard.key);
                    case _: false;
                }
            case _: false;
        };
    }
    /** TEMP: whether the rendered value of a coalescing is flow non-null. */
    function renderedNonNullValue(e:TypedExpr):Bool {
        final inner = stripWrap(e);
        return switch (inner.expr) {
            case TIf(c, t, f) if (f != null):
                final g = nullGuardExpr(c);
                if (g == null) {
                    false;
                } else {
                    final taken = isNotNullGuard(c) ? t : f;
                    final other = isNotNullGuard(c) ? f : t;
                    final same = structurallySame(taken, g);
                    final otherNullable = PolicyQueries.isNullableType(other.t);
                    same && !otherNullable;
                }
            case _:
                false;
        };
    }
    /**
        Whether an argument renders as a null-guard ternary whose result
        dart's own flow reads non-null: the guarded branch the renderer
        unwraps (`x != null ? x! : y`) cannot produce null, and the other
        branch carries a typed non-null value. (GuardTernaryArgNonNull)
    **/
    function guardTernaryNonNull(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TIf(c, t, f) if (f != null):
                final g = nullGuardExpr(c);
                if (g == null)
                    false;
                else {
                    final taken = isNotNullGuard(c) ? t : f;
                    final other = isNotNullGuard(c) ? f : t;
                    structurallySame(taken, g) && !nullableValue(other);
                }
            case _: false;
        };
    }

    /**
        Whether two expressions render to the same Dart text. The probe
        render must not leave flow notes behind: it runs out of program
        order, and a promotion it records would wrongly suppress a real
        unwrap later in the same statement. (StructuralProbeNoSideEffect)
    **/
    function structurallySame(a:TypedExpr, b:TypedExpr):Bool {
        final savedPromoted = flowPromotedNonNull.copy();
        final same = expr(a) == expr(b);
        flowPromotedNonNull.clear();
        for (k in savedPromoted.keys())
            flowPromotedNonNull.set(k, savedPromoted.get(k));
        return same;
    }

    function scanLocals(e:TypedExpr):Void {
        switch (e.expr) {
            case TVar(v, init):
                PolicyQueries.noteDeclaredLocalName(v, usedNames, false);
                if (v.name != "`" && v.name != "_")
                    imports.reserveName(v.name);
                if (init != null && isNullLeafType(init.t)) {
                    optionalInferred.set(v.id, true);
                }
                PolicyQueries.noteFpInt64Init(v, init, fpInt64Halves);
                if (init != null && isStaticsOnlyClassValue(init)) {
                    classValueAliasLocals.set(v.id, true);
                }
            case TBinop(OpAssign, t, _) | TBinop(OpAssignOp(_), t, _):
                switch (t.expr) {
                    case TLocal(v):
                        markMutated(v);
                    case TArray(arr, _):
                        // Storing through an index reads the reference
                        // only; the list itself stays final.
                        switch (stripWrap(arr).expr) {
                            case TLocal(_):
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
            case TCall(fn, _):
                switch (fn.expr) {
                    case TField(subj, FInstance(_, _, cf)):
                        final n = cf.get().name;
                        final mutates = (isStringBuf(subj) && (n == "add" || n == "addChar"));
                        if (mutates) {
                            switch (stripWrap(subj).expr) {
                                case TLocal(v): markMutated(v);
                                case _:
                            }
                        }
                    case _:
                }
            case _:
        }
        TypedExprTools.iter(e, scanLocals);
    }

    function markMutated(v:TVar):Void {
        mutated.set(v.id, true);
        nonNullLocals.remove(v.id);
        // Parameter writes are recorded by name; the declaration site
        // holds the argument list and the body's TVar objects are separate.
        if (v.name != "`") {
            mutatedNames.set(v.name, true);
        }
    }

    /**
        Whether a local's initializer is a statics-only class value (a
        typing-time alias). Such a class lowers to top-level functions of
        its library; the alias's uses lower through the flattened names.
    **/
    function isStaticsOnlyClassValue(init:TypedExpr):Bool {
        return switch (stripWrap(init).expr) {
            case TTypeExpr(TClassDecl(c)):
                final cls = c.get();
                isStaticsOnlyClass(cls) && !RuntimeResidents.isResident(cls.module) && !Compiler.keepStaticsClass(cls);
            case _: false;
        };
    }

    /**
        Records every class-value alias read as a bare value (not as a
        static-field receiver). A bare read has no Dart lowering, so a
        binding with one must not drop; a receiver-only alias drops.
    **/
    function scanClassValueAliasReads(e:TypedExpr):Void {
        function walk(x:TypedExpr):Void {
            switch (x.expr) {
                case TField(subj, _):
                    // A static-field receiver read is fine; the field
                    // accessor lowers through the flattened names. Do not
                    // descend into the receiver.
                    switch (stripWrap(subj).expr) {
                        case TLocal(_):
                            // Receiver only; nothing to scan beneath.
                        case _:
                            TypedExprTools.iter(subj, walk);
                    }
                case TLocal(v):
                    if (classValueAliasLocals.exists(v.id)) {
                        classValueAliasReadAsValue.set(v.id, true);
                    }
                case _:
                    TypedExprTools.iter(x, walk);
            }
        }
        walk(e);
    }

    function mentionsLocal(e:TypedExpr, v:TVar):Bool {
        return PolicyQueries.mentionsLocal(e, v);
    }

    /** Assigns the Dart names parameters and locals render under, so the
        signature and the body agree. Runs before a signature renders so
        `paramList` sees the same renames the body applies (a parameter
        whose name collides with a reserved top-level name or an import
        prefix renders suffixed in both). */
    public function assignScopedLocalNames(f:ClassFuncData):Void {
        scopedLocalNames.clear();
        scopedNameCounts.clear();
        for (a in f.args) {
            if (a.tvar != null)
                assignScopedLocalName(a.tvar, false);
        }
        function walk(e:TypedExpr):Void {
            switch (e.expr) {
                case TVar(v, _): assignScopedLocalName(v, true);
                case TFunction(_): return;
                case _:
            }
            TypedExprTools.iter(e, walk);
        }
        walk(f.expr);
    }

    function assignScopedLocalName(v:TVar, isLocal:Bool):Void {
        if (v.name == "`" || v.name == "_")
            return;
        final count = scopedNameCounts.exists(v.name) ? scopedNameCounts.get(v.name) + 1 : 1;
        scopedNameCounts.set(v.name, count);
        final reserved = reservedTopLevelNames.exists(v.name) || imports.hasPrefix(v.name);
        var nextNum = count + (reserved ? 1 : 0);
        var candidate = (count == 1 && !reserved) ? v.name : v.name + nextNum;
        var taken = true;
        while (taken) {
            taken = false;
            for (existing in scopedLocalNames) {
                if (existing == candidate) {
                    taken = true;
                    break;
                }
            }
            if (taken) {
                nextNum += 1;
                candidate = v.name + nextNum;
            }
        }
        scopedLocalNames.set(v.id, candidate);
    }

    public function parameterName(v:Null<TVar>, fallback:String):String {
        return v == null ? fallback : localName(v);
    }

    public function localName(v:TVar):String {
        // A bare underscore is not a name Dart binds (the wildcard
        // marker); loop counters written `_` render as `_i`.
        if (v.name == "_") {
            return "_i";
        }
        if (v.name != "`") {
            return scopedLocalNames.exists(v.id) ? scopedLocalNames.get(v.id) : v.name;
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
            case OpShl: "<<";
            case OpShr: ">>";
            case OpUShr: ">>>";
            case OpAnd: "&";
            case OpOr: "|";
            case OpXor: "^";
            case OpBoolAnd: "&&";
            case OpBoolOr: "||";
            case OpMod: "%";
            case _: return fail(null, "operator has no Dart lowering");
        }
    }

    /**
        Dart's binary precedence table: multiplication binds tightest,
        then addition, shifts, `&`, `^`, `|`, comparisons, equality, and
        the logical pair.
    **/
    function precedenceOf(op:Binop):Int {
        return switch (op) {
            case OpBoolOr: 1;
            case OpBoolAnd: 2;
            case OpEq | OpNotEq: 3;
            case OpGt | OpGte | OpLt | OpLte: 4;
            case OpOr: 5;
            case OpXor: 6;
            case OpAnd: 7;
            case OpShl | OpShr | OpUShr: 8;
            case OpAdd | OpSub: 9;
            case OpMult | OpDiv | OpMod: 10;
            case _: 0;
        }
    }

    function associative(op:Binop):Bool {
        return switch (op) {
            case OpOr | OpXor | OpAnd | OpBoolAnd | OpBoolOr | OpAdd | OpMult: true;
            case _: false;
        }
    }

    function isIntTyped(e:TypedExpr):Bool {
        return isIntLeafType(e.t);
    }

    function isIntLeafType(t:Null<Type>):Bool {
        if (t == null) {
            return false;
        }
        return switch (Context.follow(t)) {
            case TAbstract(a, _): a.get().name == "Int";
            case TLazy(f): isIntLeafType(f());
            case _: false;
        };
    }

    /** Whether the type is a 32-bit or 64-bit integer (Int or haxe.Int64),
        unwrapping Null<T> to inspect the inner type. */
    public function isIntOrLongType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        final followed = Context.follow(t);
        final base = isNullLeafType(followed) ? switch (followed) {
            case TAbstract(_, params) if (params.length == 1): params[0];
            case _: followed;
        } : followed;
        return switch (Context.follow(base)) {
            case TAbstract(a, _): final n = a.get().name; n == "Int" || n == "Int64";
            case _: false;
        };
    }

    /** Whether the type is Float, unwrapping Null<T> to inspect the inner type. */
    public function isFloatType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        final followed = Context.follow(t);
        final base = isNullLeafType(followed) ? switch (followed) {
            case TAbstract(_, params) if (params.length == 1): params[0];
            case _: followed;
        } : followed;
        return switch (Context.follow(base)) {
            case TAbstract(a, _): a.get().name == "Float";
            case _: false;
        };
    }

    /** Render a Haxe float literal using Dart's required digits around the decimal point. */
    function floatLiteral(text:String):String {
        var rendered = text;
        final dot = rendered.indexOf(".");
        if (dot >= 0) {
            if (dot == 0)
                rendered = "0" + rendered;
            if (rendered.charAt(rendered.length - 1) == ".")
                rendered += "0";
        }
        return rendered;
    }

    /** Convert an integer expression text to Double. */
    public function intToFloatText(text:String):String {
        return "(" + text + ").toDouble()";
    }

    /**
        The "emitted" type of an expression: the type of the value the
        generator will actually emit as text. For most expressions this is
        the same as the typed AST type, but Haxe unification types Int-as-Float
        contexts (return positions, comparisons, arithmetic) as Float while the
        generator still emits Int text for the original Int sub-expression.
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
                        if (lt != null && isIntOrLongType(lt))
                            return lt;
                        return emittedType(r);
                    case OpEq | OpNotEq | OpGt | OpGte | OpLt | OpLte:
                        // A comparison emits bool text whatever its
                        // operands are; reporting the left operand's
                        // numeric type mislabels the value and widens a
                        // bool condition with toDouble.
                        return Context.getType("Bool");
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

    function isBytes(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): final cls = c.get(); cls.pack.join(".") == "haxe.io" && cls.name == "Bytes";
            case TType(d, _): final def = d.get(); def.pack.join(".") == "haxe.io" && def.name == "Bytes";
            case TLazy(f): isBytes(f());
            case _: false;
        };
    }

    function isBytesBuffer(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): final cls = c.get(); cls.pack.join(".") == "haxe.io" && cls.name == "BytesBuffer";
            case TLazy(f): isBytesBuffer(f());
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

    function fieldName(fa:FieldAccess):String {
        return switch (fa) {
            case FInstance(_, _, cf): cf.get().name;
            case FStatic(_, cf): cf.get().name;
            case FAnon(cf): cf.get().name;
            case FDynamic(n): n;
            case FClosure(_, cf): cf.get().name;
            case FEnum(_, ef): ef.name;
        };
    }

    /**
        The Dart name of an instance member (feature spec 27): a private
        member of this library renders with the `_` prefix; a private
        member of another library has no lowering, because Dart privacy
        is library-scoped and the generated tree holds one library per
        module.
    **/
    function getterOnlyPropertyName(owner:ClassType, accessorName:String):Null<String> {
        if (!StringTools.startsWith(accessorName, "get_")) {
            return null;
        }
        final propertyName = accessorName.substring("get_".length);
        for (field in owner.fields.get()) {
            if (field.name == propertyName && PolicyQueries.isGetterOnlyProperty(field)) {
                return field.name;
            }
        }
        return null;
    }

    function memberName(ownerModule:String, cf:Ref<ClassField>, pos:haxe.macro.Expr.Position):String {
        final field = cf.get();
        final base = field.name == "hashCode" ? "hashCodeValue" : DartDecl.builtinValueName(field.name);
        if (field.isPublic || field.meta.has(":allow")) {
            // @:allow members use a public Dart name across libraries.
            return base;
        }
        if (ownerModule != imports.selfModule) {
            Context.error("private member " + field.name + " of " + ownerModule + " has no Dart lowering outside its library", pos);
        }
        return "_" + base;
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

    function isSwitch(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TSwitch(_, _, _): true;
            case _: false;
        };
    }

    function quoteString(s:String):String {
        if (AssetModules.shouldExternalize(imports.selfModule, s)) {
            imports.useDartIo();
            final parts = AssetModules.externalize(imports.selfModule, s);
            return [for (p in parts) "File(\"assets/" + p + "\").readAsStringSync()"].join(" + ");
        }
        final b = new StringBuf();
        b.addChar('"'.code);
        for (i in 0...s.length) {
            switch (s.charCodeAt(i)) {
                case 34:
                    b.add('\\"');
                case 92:
                    b.add('\\\\');
                case 36:
                    b.add('\\$');
                case 10:
                    b.add('\\n');
                case 13:
                    b.add('\\r');
                case 9:
                    b.add('\\t');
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
                case 36:
                    b.add('\\$');
                case 10:
                    b.add('\\n');
                case 13:
                    b.add('\\r');
                case 9:
                    b.add('\\t');
                case c:
                    b.addChar(c);
            }
        }
        return b.toString();
    }

    function indent(depth:Int):String {
        final b = new StringBuf();
        for (i in 0...depth) {
            b.add("  ");
        }
        return b.toString();
    }

    function fail(e:Null<TypedExpr>, message:String):Dynamic {
        final pos = e != null ? e.pos : Context.currentPos();
        Context.error("dart target: " + message, pos);
        return null;
    }

    // ------------------------------------------------------------------
    // Platform modules (docs/specs/stdlib/17-platform-modules.md)
    // ------------------------------------------------------------------

    /**
        A std.Fs static call (stdlib/17). The dart:io operations lower
        inline at the call site; no runtime module implements std.Fs. Host
        failures raise the native exception, which the target's exception
        mapping carries.
    **/
    function fsCall(name:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        imports.useDartIo();
        final p = expr(args[0]);
        final pRef = (name == "exists" || name == "isDirectory") ? p : "__fsPath";
        final raw = switch (name) {
            case "exists":
                // A comparison lowering is not an atom: a surrounding
                // unary ! would otherwise bind to the first operand.
                "(FileSystemEntity.typeSync(" + pRef + ") != FileSystemEntityType.notFound)";
            case "readText":
                "File(" + pRef + ").readAsStringSync()";
            case "writeText":
                "File(" + pRef + ").writeAsStringSync(" + expr(args[1]) + ")";
            case "appendText":
                "File(" + pRef + ").writeAsStringSync(" + expr(args[1]) + ", mode: FileMode.append)";
            case "makeDirs":
                "Directory(" + pRef + ").createSync(recursive: true)";
            case "readDir":
                "Directory(" + pRef + ").listSync().map((e) => e.path.split(RegExp(r'[/\\\\]')).last).toList()";
            case "isDirectory":
                "FileSystemEntity.isDirectorySync(" + pRef + ")";
            case "deleteFile":
                // stdlib/17: a symbolic link is removed itself, its target untouched.
                "((String __fsFilePath) { if (FileSystemEntity.typeSync(__fsFilePath, followLinks: false) == FileSystemEntityType.link) { "
                + "Link(__fsFilePath).deleteSync(); } else { File(__fsFilePath).deleteSync(); } })(" + pRef + ")";
            case "deleteTree":
                // stdlib/17: deleteTree removes a directory tree without following
                // symbolic links; a path that is not a directory raises NotDirectory.
                final notDirectory = "throw " + runtimeName("BoringThrownErr") + "("
                    + qualifiedRef("std.FsError", DartDecl.constructClassName("FsError", "NotDirectory"))
                    + "(\"" + name + "\", __fsTreePath, \"ENOTDIR\"), \"std/Fs.hx:0\")";
                "((String __fsTreePath) { final __fsTreeType = FileSystemEntity.typeSync(__fsTreePath, followLinks: false); "
                + "if (__fsTreeType != FileSystemEntityType.notFound && __fsTreeType != FileSystemEntityType.directory) { "
                + notDirectory + "; } "
                + "Directory(__fsTreePath).deleteSync(recursive: true); })(" + pRef + ")";
            case "rename":
                "File(" + pRef + ").renameSync(" + expr(args[1]) + ")";
            case _:
                fail(fn, "std.Fs has no lowering for member " + name);
                "null";
        };
        if (name == "exists" || name == "isDirectory") {
            return raw;
        }
        final op = '"' + name + '"';
        final detail = "e.toString()";
        final kindThrow = function(kind:String):String {
            return "throw " + runtimeName("BoringThrownErr") + "("
                + qualifiedRef("std.FsError", DartDecl.constructClassName("FsError", kind))
                + "(" + op + ", " + pRef + ", " + detail + "), \"std/Fs.hx:0\")";
        };
        final isValue = name == "readText" || name == "readDir";
        final tryBody = isValue ? "return " + raw + "; " : raw + "; return true; ";
        return "((String __fsPath) { try { " + tryBody + "} "
            + "on PathNotFoundException catch (e) { " + kindThrow("NotFound") + "; } "
            + "on PathAccessException catch (e) { " + kindThrow("PermissionDenied") + "; } "
            + "on PathExistsException catch (e) { " + kindThrow("AlreadyExists") + "; } "
            + "on FileSystemException catch (e) { final code = e.osError?.errorCode; "
            + "if (code == 2) { " + kindThrow("NotFound") + "; } "
            + "if (code == 20) { " + kindThrow("NotDirectory") + "; } "
            + "if (code == 13 || code == 1) { " + kindThrow("PermissionDenied") + "; } "
            + "if (code == 17) { " + kindThrow("AlreadyExists") + "; } "
            + "if (code == 22) { " + kindThrow("InvalidInput") + "; } "
            + "if (code == 21) { " + kindThrow("IsDirectory") + "; } "
            + kindThrow("Other") + "; } })(" + p + ")";
    }

    /**
        A std.Env static call (stdlib/17). The Dart VM exposes the process
        environment read-only, so get, set, and remove route through the
        synthesized platform host, which records writes and falls back to
        the host for keys it has never seen.
    **/
    function envCall(name:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        imports.platformHost();
        return switch (name) {
            case "get":
                "platform_host.envGet(" + expr(args[0]) + ")";
            case "set":
                "platform_host.envSet(" + expr(args[0]) + ", " + expr(args[1]) + ")";
            case "remove":
                "platform_host.envRemove(" + expr(args[0]) + ")";
            case _:
                fail(fn, "std.Env has no lowering for member " + name);
                "null";
        }
    }

    /** std.Process.args() reads the arguments the test entry stored (stdlib/17). */
    function processArgsCall(fn:TypedExpr):String {
        imports.platformHost();
        processArgsReferenced = true;
        return "platform_host.processArgs()";
    }

    function processCall(name:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        return switch (name) {
            case "exit":
                imports.useDartIoAlias();
                "dart_io.exit(" + expr(args[0]) + ")";
            case "args": processArgsCall(fn);
            case "cwd":
                imports.useDartIo();
                "Directory.current.path";
            case "platform":
                imports.useDartIo();
                "(Platform.isMacOS ? 'darwin' : Platform.isWindows ? 'windows' : 'linux')";
            case "run":
                imports.useDartIo();
                final prefix = imports.type("std.Process", "ProcessResult");
                final resultType = prefix == "" ? "ProcessResult" : prefix + ".ProcessResult";
                "(() { final overrides = <String, String>{}; for (final entry in "
                + expr(args[3])
                + ") { overrides[entry.name] = entry.value; } final result = Process.runSync("
                + expr(args[0])
                + ", "
                + expr(args[1])
                + ", workingDirectory: "
                + expr(args[2])
                + ", environment: overrides); return "
                + resultType
                + "(result.exitCode, result.stdout.toString(), result.stderr.toString()); })()";
            case _:
                fail(fn, "std.Process has no lowering for member " + name);
                "null";
        };
    }

    /** Emission-path attribution: records the emission branch and rendered text so a host diagnostic maps back to the emitting branch. */
    public static function emissionTrace(tag:String, text:String, pos:haxe.macro.Expr.Position = null):Void {
        #if dart_fold_debug
        Sys.stderr().writeString("EMITSTACK " + tag + " [" + text + "]\n" + haxe.CallStack.toString(haxe.CallStack.callStack()) + "\n");
        #end
        #if dart_emit_origins
        EmitSink.record(tag, pos, text);
        #end
    }

    // ------------------------------------------------------------------
    // Zero-allocation std.Result<T, E> lowering
    // ------------------------------------------------------------------

    function runtimeName(name:String):String {
        final prefix = imports.runtimePrefix();
        return prefix.length > 0 ? prefix + "." + name : name;
    }

    function originSite(pos:haxe.macro.Expr.Position):String {
        final info = haxe.macro.Context.getPosInfos(pos);
        var base = info.file;
        final slash = Std.int(Math.max(base.lastIndexOf("/"), base.lastIndexOf("\\")));
        if (slash >= 0) {
            base = base.substr(slash + 1);
        }
        var content = posFileCache.get(info.file);
        if (content == null) {
            if (sys.FileSystem.exists(info.file)) {
                content = sys.io.File.getContent(info.file);
                posFileCache.set(info.file, content);
            } else {
                content = "";
            }
        }
        var line = 1;
        if (content.length > 0) {
            final limit = info.min < content.length ? info.min : content.length;
            for (i in 0...limit) {
                if (content.charCodeAt(i) == 10) {
                    line += 1;
                }
            }
        }
        return base + ":" + line;
    }

    function isResultReturningCall(e:TypedExpr):Bool {
        if (!DartType.isStdResultType(e.t)) {
            return false;
        }
        return switch (stripWrap(e).expr) {
            case TCall(fn, _):
                switch (stripWrap(fn).expr) {
                    // Ok(...) / Err(...) already construct a BoringResult.
                    case TField(_, FEnum(_, _)): false;
                    // Function-value calls (e.g. `block()` where `block: () -> Result<T, E>`)
                    // already return BoringResult directly without throwing.
                    case TLocal(v): directResultLocals.exists(v.id);
                    case TField(_, FInstance(_, _, cf)) | TField(_, FStatic(_, cf)) | TField(_, FAnon(cf)):
                        switch (cf.get().kind) {
                            case FMethod(_): true;
                            case FVar(_, _): false;
                        }
                    case TField(_, FClosure(_, _)): true;
                    case _: false;
                }
            case _: false;
        };
    }

    function materializeResultCall(e:TypedExpr):String {
        final rp = DartType.stdResultParams(e.t);
        if (rp == null) {
            return expr(e);
        }
        final capture = runtimeName("captureResult") + "<" + types.of(rp.ok) + ", " + types.of(rp.err) + ">";
        switch (stripWrap(e).expr) {
            case TCall(fn, args) if (args.length > 0):
                final isInlineStatic = switch (stripWrap(fn).expr) {
                    case TField(_, FStatic(cRef, _)):
                        final cls = cRef.get();
                        final m = cls.module != "" ? cls.module : (cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name);
                        m == "std.Fs" || m == "std.Env" || m == "std.Process" || m == "std.UStringPlatform" || m == "Std" || StringTools.endsWith(cls.name, "_Impl_");
                    case _: false;
                };
                if (isInlineStatic) {
                    return capture + "(() => " + expr(e) + ")";
                }
                // Evaluate arguments outside the captureResult closure so Dart's
                // flow-analysis non-null promotion on outer locals is preserved.
                final fnParams = switch (Context.follow(fn.t)) {
                    case TFun(params, _): params;
                    case _: [];
                };
                final paramDecls = new Array<String>();
                final paramRefs = new Array<String>();
                final argExprs = new Array<String>();
                for (i in 0...args.length) {
                    final pname = "__resArg" + i;
                    final fp = i < fnParams.length ? fnParams[i] : null;
                    final paramType = fp != null ? fp.t : args[i].t;
                    final baseType = types.of(paramType);
                    final needsNull = (isNullLiteral(args[i]) || (fp == null && isNullLeafType(args[i].t))) && !StringTools.endsWith(baseType, "?");
                    final declType = needsNull && baseType != "dynamic" ? baseType + "?" : baseType;
                    paramDecls.push(declType + " " + pname);
                    paramRefs.push(pname);
                    final rawArg = expr(args[i]);
                    final argText = isFloatType(paramType) && isIntOrLongType(emittedType(args[i])) && !isNullLiteral(args[i])
                        ? intToFloatText(rawArg)
                        : rawArg;
                    argExprs.push(argText);
                }
                return "((" + paramDecls.join(", ") + ") => " + capture + "(() => " + expr(fn) + "(" + paramRefs.join(", ") + ")))(" + argExprs.join(", ") + ")";
            case _:
                return capture + "(() => " + expr(e) + ")";
        }
    }

    function resultReturnLines(ret:TypedExpr, depth:Int):Null<Array<String>> {
        final rp = currentResultParams;
        if (rp == null) {
            return null;
        }
        final inner = stripWrap(ret);
        switch (inner.expr) {
            case TCall(fn, args) if (args.length == 1):
                switch (stripWrap(fn).expr) {
                    case TField(_, FEnum(eRef, ef)) if (DartType.isStdResultEnum(eRef.get())):
                        if (ef.name == "Ok") {
                            return [indent(depth) + "return " + expr(args[0])];
                        }
                        if (ef.name == "Err") {
                            final site = originSite(inner.pos);
                            return [indent(depth) + "throw " + runtimeName("BoringThrownErr") + "(" + expr(args[0]) + ", '" + site + "')"];
                        }
                    case _ if (DartType.isStdResultType(inner.t) && !isResultReturningCall(inner)):
                        resultTempCounter += 1;
                        final tmpName = "__ret" + resultTempCounter;
                        final okType = types.of(rp.ok);
                        final errType = types.of(rp.err);
                        final okCls = runtimeName("BoringOk");
                        final errCls = runtimeName("BoringErr");
                        final thrownCls = runtimeName("BoringThrownErr");
                        final site = originSite(inner.pos);
                        return [
                            indent(depth) + "final " + tmpName + " = " + expr(inner) + ";",
                            indent(depth) + "if (" + tmpName + " is " + okCls + "<" + okType + ", " + errType + ">) {",
                            indent(depth + 1) + "return " + tmpName + ".value;",
                            indent(depth) + "}",
                            indent(depth) + "throw " + thrownCls + "((" + tmpName + " as " + errCls + "<" + okType + ", " + errType + ">).error, '" + site + "')"
                        ];
                    case _:
                }
            case TLocal(v) if (!unboxedResultLocals.exists(v.id) && DartType.isStdResultType(v.t)):
                final name = localName(v);
                final okType = types.of(rp.ok);
                final errType = types.of(rp.err);
                final okCls = runtimeName("BoringOk");
                final errCls = runtimeName("BoringErr");
                final thrownCls = runtimeName("BoringThrownErr");
                final site = originSite(inner.pos);
                return [
                    indent(depth) + "if (" + name + " is " + okCls + "<" + okType + ", " + errType + ">) {",
                    indent(depth + 1) + "return " + name + ".value;",
                    indent(depth) + "}",
                    indent(depth) + "throw " + thrownCls + "((" + name + " as " + errCls + "<" + okType + ", " + errType + ">).error, '" + site + "')"
                ];
            case _ if (DartType.isStdResultType(inner.t) && !isResultReturningCall(inner)):
                resultTempCounter += 1;
                final tmpName = "__ret" + resultTempCounter;
                final okType = types.of(rp.ok);
                final errType = types.of(rp.err);
                final okCls = runtimeName("BoringOk");
                final errCls = runtimeName("BoringErr");
                final thrownCls = runtimeName("BoringThrownErr");
                final site = originSite(inner.pos);
                return [
                    indent(depth) + "final " + tmpName + " = " + expr(inner) + ";",
                    indent(depth) + "if (" + tmpName + " is " + okCls + "<" + okType + ", " + errType + ">) {",
                    indent(depth + 1) + "return " + tmpName + ".value;",
                    indent(depth) + "}",
                    indent(depth) + "throw " + thrownCls + "((" + tmpName + " as " + errCls + "<" + okType + ", " + errType + ">).error, '" + site + "')"
                ];
            case _:
        }
        return null;
    }

    function markUnboxedResultLocals(stmts:Array<TypedExpr>):Void {
        for (s in stmts) {
            switch (s.expr) {
                case TVar(v, init) if (init != null && isSwitch(init) && matchResultPropagation(init) != null):
                    unboxedResultLocals.set(v.id, true);
                case _:
            }
        }
    }

    function matchResultPropagation(sw:TypedExpr):Null<{subject:TypedExpr, errType:Type, mapFn:Null<TypedExpr>, errPos:haxe.macro.Expr.Position}> {
        if (currentResultParams == null) {
            return null;
        }
        final parts = switch (stripWrap(sw).expr) {
            case TSwitch(subj, cases, def) if (def == null && cases.length == 2):
                {subj: subj, cases: cases};
            case _: return null;
        };
        final subj = stripWrap(parts.subj);
        final se = switch (subj.expr) {
            case TEnumIndex(inner): stripWrap(inner);
            case _: subj;
        };
        final rp = DartType.stdResultParams(se.t);
        if (rp == null) {
            return null;
        }
        final en = switch (Context.follow(se.t)) {
            case TEnum(er, _): er.get();
            case _: return null;
        };
        final okEf = en.constructs.get("Ok");
        final errEf = en.constructs.get("Err");
        if (okEf == null || errEf == null) {
            return null;
        }
        var okCase = null;
        var errCase = null;
        for (c in parts.cases) {
            if (c.values.length != 1) {
                return null;
            }
            switch (c.values[0].expr) {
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
        if (subjectLocal < 0) {
            return null;
        }
        function unpackArm(armExpr:TypedExpr, expectedEfIndex:Int):Null<{vid:Int, tail:TypedExpr}> {
            final boundIds:Map<Int, Bool> = [];
            var lastBoundId = -1;
            var tail:Null<TypedExpr> = null;
            var ok = true;
            function walk(bs:Array<TypedExpr>):Void {
                for (s in bs) {
                    if (!ok) {
                        return;
                    }
                    switch (stripWrap(s).expr) {
                        case TBlock(inner):
                            walk(inner);
                        case TMeta(_, inner):
                            walk([inner]);
                        case TVar(v, init) if (init != null):
                            switch (stripWrap(init).expr) {
                                case TEnumParameter(se2, ef2, 0) if (ef2.index == expectedEfIndex):
                                    switch (stripWrap(se2).expr) {
                                        case TLocal(l2) if (l2.id == subjectLocal):
                                            boundIds.set(v.id, true);
                                            lastBoundId = v.id;
                                        case _: ok = false;
                                    }
                                case TLocal(src) if (boundIds.exists(src.id)):
                                    boundIds.set(v.id, true);
                                    lastBoundId = v.id;
                                case _: ok = false;
                            }
                        case _:
                            if (tail != null) {
                                ok = false;
                                return;
                            }
                            tail = s;
                    }
                }
            }
            walk(statementsOf(armExpr));
            if (!ok || lastBoundId < 0 || tail == null) {
                return null;
            }
            return {vid: lastBoundId, tail: tail};
        }
        final okArm = unpackArm(okCase.expr, okEf.index);
        if (okArm == null) {
            return null;
        }
        switch (stripWrap(okArm.tail).expr) {
            case TLocal(l) if (l.id == okArm.vid):
            case _: return null;
        }
        final errArm = unpackArm(errCase.expr, errEf.index);
        if (errArm == null) {
            return null;
        }
        final retInner = switch (stripWrap(errArm.tail).expr) {
            case TReturn(r) if (r != null): stripWrap(r);
            case _: return null;
        };
        switch (retInner.expr) {
            case TCall(fn, args) if (args.length == 1):
                switch (stripWrap(fn).expr) {
                    case TField(_, FEnum(eRef, ef)) if (DartType.isStdResultEnum(eRef.get()) && ef.name == "Err"):
                        final arg = stripWrap(args[0]);
                        switch (arg.expr) {
                            case TLocal(lv) if (lv.id == errArm.vid):
                                return {subject: se, errType: rp.err, mapFn: null, errPos: retInner.pos};
                            case TCall(mapFn, mapArgs) if (mapArgs.length == 1):
                                switch (stripWrap(mapArgs[0]).expr) {
                                    case TLocal(lv) if (lv.id == errArm.vid):
                                        return {subject: se, errType: rp.err, mapFn: mapFn, errPos: retInner.pos};
                                    case _:
                                }
                            case _:
                        }
                    case _:
                }
            case _:
        }
        return null;
    }

    function renderResultMapCall(mapFn:TypedExpr, payloadExpr:String):String {
        final fn = stripWrap(mapFn);
        switch (fn.expr) {
            case TField(_, FEnum(eRef, ef)):
                final enumDef = eRef.get();
                final enumPrefix = imports.value(enumDef.module, enumDef.name);
                final cls = DartDecl.constructClassName(enumDef.name, ef.name);
                return (enumPrefix.length > 0 ? enumPrefix + "." : "") + cls + "(" + payloadExpr + ")";
            case TFunction(f):
                final pName = f.args.length == 1 ? f.args[0].v.name : null;
                final bodyStmts = statementsOf(f.expr);
                if (pName != null && bodyStmts.length == 1) {
                    switch (bodyStmts[0].expr) {
                        case TReturn(r) if (r != null):
                            final saved = subst.get(f.args[0].v.id);
                            subst.set(f.args[0].v.id, payloadExpr);
                            final inlined = expr(r);
                            if (saved == null) {
                                subst.remove(f.args[0].v.id);
                            } else {
                                subst.set(f.args[0].v.id, saved);
                            }
                            return inlined;
                        case _:
                    }
                }
                return "(" + functionLiteral(f) + ")(" + payloadExpr + ")";
            case _:
                return expr(fn) + "(" + payloadExpr + ")";
        }
    }

    function isResultPropagationSubject(subj:TypedExpr, varId:Int):Bool {
        return switch (stripWrap(subj).expr) {
            case TLocal(v): v.id == varId;
            case _: false;
        };
    }

    function tryResultPropBlockBindingLines(v:TVar, init:TypedExpr, depth:Int):Null<Array<String>> {
        final stmts = switch (stripWrap(init).expr) {
            case TBlock(bs) if (bs.length == 2): bs;
            case _: return null;
        };
        final last = stripWrap(stmts[1]);
        if (!isSwitch(last)) {
            return null;
        }
        final prop = matchResultPropagation(last);
        if (prop == null) {
            return null;
        }
        return switch (stmts[0].expr) {
            case TVar(tmp, callInit) if (callInit != null && isResultPropagationSubject(prop.subject, tmp.id)):
                unboxedResultLocals.set(v.id, true);
                final initText = expr(callInit);
                if (prop.mapFn == null) {
                    [indent(depth) + "final " + localName(v) + " = " + initText];
                } else {
                    resultTempCounter += 1;
                    final exName = "__ex" + resultTempCounter;
                    final site = originSite(prop.errPos);
                    final errType = types.of(prop.errType);
                    final mapped = renderResultMapCall(prop.mapFn, exName + ".payload as " + errType);
                    final thrownCls = runtimeName("BoringThrownErr");
                    [
                        indent(depth) + "final " + types.of(v.t) + " " + localName(v) + ";",
                        indent(depth) + "try {",
                        indent(depth + 1) + localName(v) + " = " + initText + ";",
                        indent(depth) + "} on " + thrownCls + " catch (" + exName + ") {",
                        indent(depth + 1) + exName + ".pushTrace('" + site + "');",
                        indent(depth + 1) + "throw " + thrownCls + "(" + mapped + ", " + exName + ".origin, " + exName + ".trail);",
                        indent(depth) + "}"
                    ];
                }
            case _: null;
        };
    }

    function tryResultPropBindingLines(v:TVar, sw:TypedExpr, depth:Int):Null<Array<String>> {
        final prop = matchResultPropagation(sw);
        if (prop == null) {
            return null;
        }
        unboxedResultLocals.set(v.id, true);
        final subjText = expr(prop.subject);
        if (prop.mapFn == null) {
            return [indent(depth) + "final " + localName(v) + " = " + subjText];
        }
        resultTempCounter += 1;
        final exName = "__ex" + resultTempCounter;
        final site = originSite(prop.errPos);
        final errType = types.of(prop.errType);
        final mapped = renderResultMapCall(prop.mapFn, exName + ".payload as " + errType);
        final thrownCls = runtimeName("BoringThrownErr");
        return [
            indent(depth) + "final " + types.of(v.t) + " " + localName(v) + ";",
            indent(depth) + "try {",
            indent(depth + 1) + localName(v) + " = " + subjText + ";",
            indent(depth) + "} on " + thrownCls + " catch (" + exName + ") {",
            indent(depth + 1) + exName + ".pushTrace('" + site + "');",
            indent(depth + 1) + "throw " + thrownCls + "(" + mapped + ", " + exName + ".origin, " + exName + ".trail);",
            indent(depth) + "}"
        ];
    }

    function tryResultPropExpressionWithInit(prop:{subject:TypedExpr, errType:Type, mapFn:Null<TypedExpr>, errPos:haxe.macro.Expr.Position}, init:TypedExpr):String {
        final initText = expr(init);
        if (prop.mapFn == null) {
            return initText;
        }
        resultTempCounter += 1;
        final exName = "__ex" + resultTempCounter;
        final site = originSite(prop.errPos);
        final errType = types.of(prop.errType);
        final mapped = renderResultMapCall(prop.mapFn, exName + ".payload as " + errType);
        final thrownCls = runtimeName("BoringThrownErr");
        return "(() { try { return " + initText + "; } on " + thrownCls + " catch (" + exName + ") { " + exName + ".pushTrace('" + site + "'); throw " + thrownCls + "(" + mapped + ", " + exName + ".origin, " + exName + ".trail); } })()";
    }

    function tryResultPropExpression(sw:TypedExpr):Null<String> {
        final prop = matchResultPropagation(sw);
        if (prop == null) {
            return null;
        }
        return tryResultPropExpressionWithInit(prop, prop.subject);
    }

    function resultSwitchReturn(sw:TypedExpr, se:TypedExpr, cases:Array<{values:Array<TypedExpr>, expr:TypedExpr}>, def:Null<TypedExpr>, depth:Int, reservedPayloadNames:Bool, asStatement:Bool = false):Null<Array<String>> {
        final rp = DartType.stdResultParams(se.t);
        if (rp == null || def != null || cases.length != 2) {
            return null;
        }
        var okCase = null;
        var errCase = null;
        for (c in cases) {
            if (c.values.length != 1) {
                return null;
            }
            switch (c.values[0].expr) {
                case TConst(TInt(0)): okCase = c;
                case TConst(TInt(1)): errCase = c;
                case _: return null;
            }
        }
        if (okCase == null || errCase == null) {
            return null;
        }
        final prop = matchResultPropagation(sw);
        if (!asStatement && prop != null && currentResultParams != null) {
            final subjText = expr(prop.subject);
            if (prop.mapFn == null) {
                return [indent(depth) + "return " + subjText];
            }
            resultTempCounter += 1;
            final exName = "__ex" + resultTempCounter;
            final site = originSite(prop.errPos);
            final errType = types.of(prop.errType);
            final mapped = renderResultMapCall(prop.mapFn, exName + ".payload as " + errType);
            final thrownCls = runtimeName("BoringThrownErr");
            return [
                indent(depth) + "try {",
                indent(depth + 1) + "return " + subjText + ";",
                indent(depth) + "} on " + thrownCls + " catch (" + exName + ") {",
                indent(depth + 1) + exName + ".pushTrace('" + site + "');",
                indent(depth + 1) + "throw " + thrownCls + "(" + mapped + ", " + exName + ".origin, " + exName + ".trail);",
                indent(depth) + "}"
            ];
        }
        final okType = types.of(rp.ok);
        final errType = types.of(rp.err);
        if (isResultReturningCall(se)) {
            resultTempCounter += 1;
            final okName = "__ok" + resultTempCounter;
            final exName = "__ex" + resultTempCounter;
            final errName = "__e" + resultTempCounter;
            final okFlag = asStatement ? "__okFlag" + resultTempCounter : "";
            final thrownCls = runtimeName("BoringThrownErr");
            final out = [
                indent(depth) + (asStatement ? okType + "? " + okName + ";" : "final " + okType + " " + okName + ";"),
            ];
            if (asStatement) {
                out.push(indent(depth) + "var " + okFlag + " = false;");
            }
            out.push(indent(depth) + "try {");
            out.push(indent(depth + 1) + okName + " = " + expr(se) + ";");
            if (asStatement) {
                out.push(indent(depth + 1) + okFlag + " = true;");
            }
            out.push(indent(depth) + "} on " + thrownCls + " catch (" + exName + ") {");
            out.push(indent(depth + 1) + "final " + errName + " = " + exName + ".payload as " + errType + ";");
            for (l in armLinesWithResultOverride(errCase.expr, depth + 1, reservedPayloadNames, sw.t, errName, "Err", asStatement)) {
                out.push(l);
            }
            out.push(indent(depth) + "}");
            if (asStatement) {
                out.push(indent(depth) + "if (" + okFlag + ") {");
                for (l in armLinesWithResultOverride(okCase.expr, depth + 1, reservedPayloadNames, sw.t, "(" + okName + " as " + okType + ")", "Ok", true)) {
                    out.push(l);
                }
                out.push(indent(depth) + "}");
            } else {
                for (l in armLinesWithResultOverride(okCase.expr, depth, reservedPayloadNames, sw.t, okName, "Ok", false)) {
                    out.push(l);
                }
            }
            return out;
        }
        final subjText = expr(se);
        final okCls = runtimeName("BoringOk");
        final errCls = runtimeName("BoringErr");
        final out = [
            indent(depth) + "if (" + subjText + " is " + okCls + "<" + okType + ", " + errType + ">) {"
        ];
        for (l in armLinesWithResultOverride(okCase.expr, depth + 1, reservedPayloadNames, sw.t, subjText + ".value", "Ok", asStatement)) {
            out.push(l);
        }
        out.push(indent(depth) + "} else {");
        for (l in armLinesWithResultOverride(errCase.expr, depth + 1, reservedPayloadNames, sw.t, "(" + subjText + " as " + errCls + "<" + okType + ", " + errType + ">).error", "Err", asStatement)) {
            out.push(l);
        }
        out.push(indent(depth) + "}");
        return out;
    }

    function armLinesWithResultOverride(e:TypedExpr, depth:Int, reservedPayloadNames:Bool, switchType:Type, overrideText:String, ctorName:String, asStatement:Bool = false):Array<String> {
        final stmts = statementsOf(e);
        final savedIds:Array<Int> = [];
        final savedVals:Array<Null<String>> = [];
        final bodyStmts:Array<TypedExpr> = [];
        for (s in stmts) {
            switch (s.expr) {
                case TVar(v, init) if (init != null):
                    switch (stripWrap(init).expr) {
                        case TEnumParameter(_, ef, 0) if (ef.name == ctorName):
                            savedIds.push(v.id);
                            savedVals.push(subst.get(v.id));
                            subst.set(v.id, overrideText);
                        case _:
                            bodyStmts.push(s);
                    }
                case _:
                    bodyStmts.push(s);
            }
        }
        final out:Array<String> = [];
        if (asStatement) {
            for (s in bodyStmts) {
                for (l in stmtLines(s, depth)) {
                    out.push(l);
                }
            }
        } else if (bodyStmts.length > 0) {
            final valueStmt = bodyStmts[bodyStmts.length - 1];
            for (s in bodyStmts.slice(0, bodyStmts.length - 1)) {
                for (l in stmtLines(s, depth)) {
                    out.push(l);
                }
            }
            switch (stripWrap(valueStmt).expr) {
                case TReturn(ret) if (ret != null):
                    for (l in stmtLines(valueStmt, depth)) {
                        out.push(l);
                    }
                case TSwitch(_, _, _):
                    for (l in switchReturn(valueStmt, depth, reservedPayloadNames)) {
                        out.push(l);
                    }
                case _:
                    out.push(indent(depth) + "return " + expr(valueStmt) + ";");
            }
        }
        for (i in 0...savedIds.length) {
            if (savedVals[i] == null) {
                subst.remove(savedIds[i]);
            } else {
                subst.set(savedIds[i], savedVals[i]);
            }
        }
        return out;
    }
}
#end

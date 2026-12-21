package tscompiler;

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
import ValueTypeSupport;
import ValueTypePlan;
import SourceOriginFragment;
import SourceOriginTrace;

/**
    Statement and expression lowering from the Haxe typed AST to
    TypeScript. Every lowering here is named after the ruling that
    requires it and derived from the shapes the typer actually produces
    (counted for loops arrive as two hidden TVar statements plus a
    TWhile; the loop variable is captured through a post-increment of
    the hidden counter).

    - features/09 IntervalLoopRecognition: the counted loop re-emits as
      `for (let i = a; i < b; i += 1)`.
    - features/09 LengthHoist: a `.length` bound is read once. With an
      earlier reader in the block it becomes a const placed before that
      reader; read only by the loop, it folds into the for-init as a
      comma declaration.
    - features/09 CountedFillLowering: a fresh `new Array<T>()` filled
      by a counted loop whose body only stores elements (indexed store
      or one push) is emitted as `new Array<T>(bound)` plus indexed
      stores.
    - features/18 DecodeBoundaryFreeze: functions returning
      ReadOnlyArray returns records with read-only properties.
      (including nested records) and at the return.
    - stdlib/03 enum lowering: variants become `{ kind: "Name", ... }`
      objects; variant switches dispatch on `kind`.
    - stdlib/04 ConstantAsciiFold: writeAscii of an all-ASCII constant
      of width 4 or 2 folds to writeU32/writeU16 of the packed
      big-endian word.
    - stdlib/01: haxe.io.Bytes.get(i) lowers to a Uint8Array index
      read; haxe.io.FPHelper bit conversions lower to the runtime
      helpers (stdlib/05).
**/
class TsExpr {
    // EnumCycleDetector classification is shared by PolicyQueries.
    final imports:TsImports;
    final types:TsType;

    /** True while emitting a function whose return type is ReadOnlyArray. */
    var decodeBoundary:Bool = false;

    /** Enum-capture locals mapped to the payload expression they stand for. */
    final subst:Map<Int, String> = [];

    /** Active runtime renderers for cyclic enum stringification. */
    final enumStringNaming:EnumStringHelperNaming = new EnumStringHelperNaming();

    /** Hoisted bound names active for a statement range. */
    final boundSubst:Map<Int, String> = [];

    /** Locals reassigned after their declaration; emitted with let. */
    final mutated:Map<Int, Bool> = [];

    /** Reads injected into dropDeadLocals so a fill-loop item declaration
        (a NonStoreBatch) is not dropped before the later Store/Push value
        that reads it; the store lives in a separate step and is otherwise
        invisible to the batch's own blockLines call. */
    final deadLocalGuard:Map<Int, Bool> = [];

    /** Locals whose declaration was dropped as dead but whose later plain
        assignments survive as statements; those writes are stripped by
        dropDeadLocals so a write-only binding vanishes entirely. */
    final writeOnlyLocals:Map<Int, Bool> = [];

    /** Target-language aliases for Haxe's synthetic wrapper receivers. */
    final localAliases:Map<Int, String> = [];

    /** Fill arrays frozen at the return when decodeBoundary holds. */
    final frozenFill:Map<Int, Bool> = [];

    /** Names used by parameters and locals; generated names avoid them. */
    final usedNames:Map<String, Bool> = [];

    /** Target names assigned to locals in the active function. */
    final scopedLocalNames:Map<Int, String> = [];

    /** Number of locals assigned to each source name in the active function. */
    final scopedNameCounts:Map<String, Int> = [];

    /** Locals backed by the FPHelper high/low boundary object. */
    final fpInt64Halves:Map<Int, Bool> = [];

    /** Catch variables in scope, keyed by TVar id (features/06). */
    final catchVars:Map<Int, Bool> = [];

    /** Variables whose init is nullable but should be narrowed with ! */
    final nullableBindings:Map<Int, Bool> = [];

    /** Locals that are optional parameters, whose TS type carries undefined. */
    final optionalParamLocals:Map<Int, Bool> = [];

    final hiddenNames:Map<Int, String> = [];
    var hiddenCounter:Int = 0;
    var hoistCounter:Int = 0;

    /** Parse helpers discovered while lowering the current loop body. */
    var activeLoopParseHoists:Null<Array<{name:String, declaration:String}>> = null;

    /**
        Ordinal of Std.parseInt loop helpers emitted within the current field.
        Sibling loop scopes each own a fresh `activeLoopParseHoists` list, so
        the per-scope dedupe cannot see helpers hoisted by an earlier sibling;
        distinct names keep their declarations out of a TS2451 redeclare.
    **/
    var parseHelperOrdinal:Int = 0;

    /** Fresh names for the trailing-unit reads of stdlib/08 checks. */
    var stringBufTailCounter:Int = 0;

    /** Function context used to distinguish a sanctioned coalescing site. */
    var currentClass:Null<ClassType> = null;

    var currentField:Null<String> = null;
    var currentLocalName:Null<String> = null;
    var currentFuncReturnsNullable:Bool = false;

    /** Whether the function being lowered returns Array<T>. */
    var currentFuncReturnsArray:Bool = false;

    /** Type parameters of the enclosing function's std.Result return, or null. */
    var currentResultParams:Null<{ok:Type, err:Type}> = null;
    var currentStringBufReturn:Null<String> = null;

    /** Locals bound to unboxed Result calls (consumed only by propagate/propagateWith). */
    final unboxedResultLocals:Map<Int, Bool> = [];

    /** Counter for fresh temp variable names in Result lowering. */
    var resultTempCounter:Int = 0;

    /** File content cache for Haxe position line number lookup. */
    static final posFileCache:Map<String, String> = [];

    /**
        Depth of Array<T> consumption slots being rendered. A data table
        emits as Int32Array (spec 20); only a consumption slot whose static
        type is Array<T> receives an Array.from copy, decided at the slot
        so the table's other uses pay nothing.
    **/
    var arraySlotDepth:Int = 0;

    /**
        Variant switch arms narrow their subject to one variant; a nested
        `Std.string(subject)` then re-checks `kind` against every variant,
        which TypeScript flags as TS2367 (no overlap) and narrows the chain
        tail to never (TS2339). Each active arm records the subject local id
        and the variant name; the stringifier emits only that variant's arm.
    **/
    final narrowedVariants:Array<{id:Int, variant:String}> = [];

    public function new(imports:TsImports, types:TsType) {
        this.imports = imports;
        this.types = types;
    }

    public function reserveName(name:String):Void {
        usedNames.set(name, true);
    }

    /** Gives a synthetic wrapper receiver its target-language parameter name. */
    public function bindLocalName(v:Null<TVar>, name:String):Void {
        if (v != null) {
            localAliases.set(v.id, name);
            reserveName(name);
        }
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
        prepareLocals(e);
        return blockLines(statementsOf(e), 0).join("\n");
    }

    public function rawExpression(e:TypedExpr):String {
        return expr(e);
    }

    function coalescingSiteFor(e:TypedExpr):Null<{parameter:String, defaultExpr:TypedExpr, valueExpr:TypedExpr}> {
        if (currentClass == null || currentField == null)
            return null;
        final site = DefaultArgExpander.coalescingSite(e);
        final value = currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, currentLocalName,
            site == null ? "" : site.parameter) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, site == null ? "" : site.parameter);
        if (site == null) {
            return null;
        }
        if (value == null && !DefaultArgExpander.isNormalizationSource(site.defaultExpr.pos))
            return null;
        return site;
    }

    /** Default side of a recognized site, in the target's sanctioned spelling. */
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

    /** Renders a sanctioned default in the TypeScript parameter type context. */
    public function coalescingDefaultText(value:DefaultArgExpander.CoalescingDefaultValue, targetType:Type):String {
        return switch (value) {
            case CInt(v): Std.string(v);
            case CFloat(s): s;
            case CString(s): quoteString(s);
            case CBool(b): b ? "true" : "false";
            case CNull: "null";
            case CEmptyArray: "[]";
            case CEmptyMap: "new Map()";
            case CPositiveInfinity: "Infinity";
            case CNegativeInfinity: "-Infinity";
            case CEnum(enumRef, enumField):
                final en = enumRef.get();
                final enumLocal = imports.valueName(en.module, en.name);
                // An enum constant is a frozen variant object whose
                // TypeScript type is the single variant (e.g. `Bopomofo`).
                // Comparing two such constants narrows each side to its
                // literal variant, so `A === B` trips TS2367 (no overlap).
                // Widening the constant to the enum union keeps the
                // comparison legal; the cast is erased at runtime.
                "(" + enumLocal + "." + enumField.name + " as " + enumLocal + ")";
            case CParameterRead(name):
                // Spec 22, Evaluation ordering: a read of an earlier coalescing
                // parameter resolves through that parameter's own default.
                final earlier = currentClass != null && currentField != null ? (currentLocalName != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass,
                    currentField, currentLocalName, name) : DefaultArgExpander.coalescingDefaultForParam(currentClass, currentField, name)) : null;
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
                final ctorLocal = imports.valueName(modulePath, className);
                "new "
                + ctorLocal
                + "("
                + completeCoalescingCallArgs(modulePath, "new", className, args, targetType).join(", ")
                + ")";
        };
    }

    /** Explicit arguments plus the callee's omitted-parameter defaults; a ts signature carries no defaults. */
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
        if (modulePath == "std.SortedSet" && methodName == "builder") {
            final key = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            };
            imports.runtime("SortedTable");
            return "SortedTable.setBuilder<" + types.of(key) + ">(" + sortedComparator(key, Context.currentPos()) + ")";
        }
        if (modulePath == "std.SortedMap" && methodName == "builder") {
            final key = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            };
            final value = switch (Context.follow(DefaultArgExpander.withoutNull(targetType))) {
                case TInst(_, params) if (params.length > 1): params[1];
                case _: null;
            };
            imports.runtime("SortedTable");
            return "SortedTable.mapBuilder<" + types.of(key) + ", " + types.of(value) + ">(" + sortedComparator(key, Context.currentPos()) + ")";
        }
        final callLocal = imports.valueName(modulePath, className);
        return callLocal
            + "."
            + methodName
            + "("
            + completeCoalescingCallArgs(modulePath, methodName, className, args, targetType).join(", ")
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
                case TAbstract(a, _):
                    final abs = a.get();
                    if (ValueTypeSupport.isMarkedAbstract(abs)) {
                        final field = ValueTypeSupport.memberField(abs, fieldName);
                        return field == null ? fieldName : imports.functionRef(abs.module, fieldName, field.isPublic);
                    }
                    final abstractLocal = imports.valueName(abs.module, abs.name);
                    return abstractLocal + "." + fieldName;
                case TEnum(enRef, _):
                    final en = enRef.get();
                    if (en.constructs.exists(fieldName)) {
                        final constantLocal = imports.valueName(en.module, en.name);
                        // An enum constant is a frozen variant object whose
                        // TypeScript type is the single variant (e.g.
                        // `Bopomofo`). Comparing two such constants narrows
                        // each side to its literal variant, so `A === B`
                        // trips TS2367 (no overlap). Widening the constant
                        // to the enum union keeps the comparison legal; the
                        // cast is erased at runtime.
                        return "(" + constantLocal + "." + fieldName + " as " + constantLocal + ")";
                    }
                    return path;
                default:
            }
        } catch (_:Dynamic) {}
        return path;
    }

    static function opStr(op:Binop):String {
        return switch (op) {
            case OpAdd: "+";
            case OpSub: "-";
            case OpMult: "*";
            case OpDiv: "/";
            case OpMod: "%";
            case OpEq: "===";
            case OpNotEq: "!==";
            case OpLt: "<";
            case OpLte: "<=";
            case OpGt: ">";
            case OpGte: ">=";
            case OpBoolAnd: "&&";
            case OpBoolOr: "||";
            case OpShl: "<<";
            case OpShr: ">>";
            case OpUShr: ">>>";
            case OpXor: "^";
            case OpAssign: "=";
            case _: "?";
        };
    }

    // ------------------------------------------------------------------
    // Function bodies
    // ------------------------------------------------------------------

    public function functionBody(cls:ClassType, f:ClassFuncData):Array<String> {
        final text = functionBodyFragment(cls, f).text;
        return text.length == 0 ? [] : text.split("\n");
    }

    public function functionBodyFragment(cls:ClassType, f:ClassFuncData):SourceOriginFragment {
        if (f.expr == null) {
            Context.error("function field has no body to lower", f.field.pos);
        }
        final originTrace = SourceOriginTrace.beforeRewrites(f.expr, cls.module, cls.name, f.field.name);
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        currentFuncReturnsNullable = switch (f.field.type) {
            case TFun(_, ret): PolicyQueries.isNullableType(ret);
            case _: false;
        };
        currentFuncReturnsArray = switch (f.field.type) {
            case TFun(_, ret): isArraySlotType(ret);
            case _: false;
        };
        currentResultParams = switch (f.field.type) {
            case TFun(_, ret): TsType.stdResultParams(ret);
            case _: null;
        };
        currentStringBufReturn = null;
        for (a in f.args) {
            if (isStringBufType(a.type)
                && TsStringBufParams.isMutatedStringBufParam(cls.module, cls.name, f.field.name, a.name, a.index)) {
                currentStringBufReturn = a.name;
                break;
            }
        }
        unboxedResultLocals.clear();
        activeLoopParseHoists = null;
        parseHelperOrdinal = 0;
        registerOptionalParams(cls, f);

        prepareLocals(f.expr);
        final lines = blockLines(statementsOf(f.expr), 2, originTrace);
        return originTrace.fragment(lines);
    }

    /**
        A non-nullable-returning function that returns a Null<T>-typed
        expression appends the non-null assertion, mirroring the Swift
        return narrowing; the nullable field keeps its faithful union
        spelling (features/04).
    **/
    function returnValue(ret:TypedExpr):String {
        final outerSlot = arraySlotDepth;
        if (currentFuncReturnsArray)
            arraySlotDepth++;
        final rendered = returnValueBody(ret);
        arraySlotDepth = outerSlot;
        return rendered;
    }

    function returnValueBody(ret:TypedExpr):String {
        switch (stripWrap(ret).expr) {
            case TConst(TNull):
                return expr(ret);
            case _:
        }
        if (currentFuncReturnsNullable) {
            return expr(ret);
        }
        final rendered = expr(ret);
        return (PolicyQueries.isNullableType(ret.t) || argCarriesNull(ret)) && !StringTools.endsWith(rendered, "!") ? rendered + "!" : rendered;
    }

    /** Body lowering shared by value-wrapper member functions. */
    public function valueTypeFunctionBody(cls:ClassType, f:ClassFuncData, receiverName:String = "value"):Array<String> {
        if (f.args.length > 0 && ValueTypeSupport.hasReceiver(f.field)) {
            bindLocalName(f.args[0].tvar, receiverName);
        }
        return functionBody(cls, f);
    }

    /**
        A Haxe abstract constructor assigns the synthetic `this` local and
        returns it. The representation is already the wrapper's value on this
        target, so only validation statements survive in the factory body.
    **/
    public function valueTypeConstructorBody(cls:ClassType, f:ClassFuncData):Array<String> {
        if (f.expr == null) {
            Context.error("value type constructor has no body to lower", f.field.pos);
        }
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        currentFuncReturnsNullable = switch (f.field.type) {
            case TFun(_, ret): PolicyQueries.isNullableType(ret);
            case _: false;
        };
        currentFuncReturnsArray = switch (f.field.type) {
            case TFun(_, ret): isArraySlotType(ret);
            case _: false;
        };
        if (f.args.length > 0)
            bindLocalName(f.args[0].tvar, f.args[0].name);
        prepareLocals(f.expr);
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
        Constructor body. TypeScript requires super() before any this
        access; Haxe allows field assignments before the super call, so
        the super call moves first. Subclasses of haxe.Exception also
        stamp this.name with the class name (stdlib/03).
    **/
    /**
        Registers which optional-parameter locals can still carry undefined
        in the body about to render. Coalescing-defaulted parameters carry a
        null initializer and body-normalized ones fold undefined away, so
        neither registers. Both the function and the constructor entry call
        this; a stale map from a previous body would wrap assignments that
        the strict profile reads clean. (OptionalParamRegistration)
    **/
    function registerOptionalParams(cls:ClassType, f:ClassFuncData):Void {
        optionalParamLocals.clear();
        for (ai in 0...f.args.length) {
            final a = f.args[ai];
            if (!a.opt || a.tvar == null)
                continue;
            if (DefaultArgExpander.coalescingDefaultAt(cls, f.field.name, a.index) != null)
                continue;
            if (isNullType(a.tvar.t)) {
                var trailing = true;
                for (j in ai...f.args.length) {
                    if (!DefaultArgExpander.isOptionalDefaultAt(cls, f.field.name, f.args[j].index)) {
                        trailing = false;
                        break;
                    }
                }
                if (trailing)
                    continue;
            }
            optionalParamLocals.set(a.tvar.id, true);
        }
    }

    public function constructorBody(cls:ClassType, className:String, f:ClassFuncData, isException:Bool):Array<String> {
        if (f.expr == null) {
            Context.error("constructor has no body to lower", f.field.pos);
        }
        registerOptionalParams(cls, f);
        // Constructors use the same common expansions and statement pipeline
        // as ordinary functions. In particular, comprehensions and pipeline
        // calls become statement sequences before TypeScript expression
        // lowering sees their assignment RHS or lambda bodies.
        DefaultArgExpander.completeRootExpr(cls, f.field.name, f.expr);
        PipelineExpander.expandRootExpr(f.expr);
        EnumQueryExpander.expandRootExpr(f.expr);
        currentClass = cls;
        currentField = f.field.name;
        currentLocalName = null;
        currentFuncReturnsNullable = switch (f.field.type) {
            case TFun(_, ret): PolicyQueries.isNullableType(ret);
            case _: false;
        };
        currentFuncReturnsArray = switch (f.field.type) {
            case TFun(_, ret): isArraySlotType(ret);
            case _: false;
        };
        prepareLocals(f.expr);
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
        if (superIdx < 0 && isException) {
            out.push(indent(2) + "super();");
        }
        if (superIdx >= 0) {
            for (l in stmtLines(stmts[superIdx], 2))
                out.push(l);
        }
        if (isException) {
            out.push(indent(2) + 'this.name = "$className";');
        }
        final bodyStmts:Array<TypedExpr> = [];
        for (i in 0...stmts.length) {
            if (i != superIdx)
                bodyStmts.push(stmts[i]);
        }
        for (l in blockLines(bodyStmts, 2))
            out.push(l);
        return out;
    }

    // ------------------------------------------------------------------
    // Statements
    // ------------------------------------------------------------------

    function statementsOf(e:TypedExpr):Array<TypedExpr> {
        return PolicyQueries.statementsOf(e);
    }

    function stmtLines(e:TypedExpr, depth:Int, originTrace:Null<SourceOriginTrace> = null, originLineIndex:Int = -1):Array<String> {
        switch (e.expr) {
            case TVar(v, init) if (init != null && isTryRegion(init)):
                return tryBindingLines(v, init, depth);
            case TVar(v, init) if (init != null && isStringBufToStringCall(init)):
                return stringBufToStringBindingLines(v, stripWrap(init), depth);
            case TVar(v, init) if (init != null && isSwitch(init)):
                final propBinding = tryResultPropBindingLines(v, init, depth);
                if (propBinding != null) {
                    return propBinding;
                }
                return switchBindingLines(v, init, depth);
            case TVar(v, init) if (init != null):
                if (decodeBoundary) {
                    switch (stripWrap(init).expr) {
                        case TLocal(src) if (frozenFill.exists(src.id)):
                            frozenFill.set(v.id, true);
                        case _:
                    }
                }
                final kw = mutated.exists(v.id) ? "let" : "const";
                var initText = switch (init.expr) {
                    case TFunction(fn): functionLiteralNamed(v.name, fn);
                    default:
                        if (TsType.isStdResultType(v.t) && !unboxedResultLocals.exists(v.id) && isResultReturningCall(init)) {
                            materializeResultCall(init);
                        } else {
                            withArraySlot(isArraySlotType(v.t), () -> expr(init));
                        }
                };
                // Add non-null assertion when init is nullable but variable type is not.
                // A lowering that already ends in an extraction keeps a single
                // assertion: stacking a second one renders a double assertion,
                // which the lint subset rejects without changing semantics.
                if (nullableBindings.exists(v.id) && initText.charAt(initText.length - 1) != "!") {
                    initText = initText + "!";
                }
                final ann = (TsType.isStdResultType(v.t) && unboxedResultLocals.exists(v.id))
                    ? ""
                    : localTypeAnnotation(v, cast init);
                return [
                    indent(depth) + '$kw ${localName(v)}$ann = $initText;'
                ];
            case TVar(v, init) if (init == null):
                return [indent(depth) + "let " + localName(v) + ": " + types.of(v.t) + ";"];
            case TBlock(stmts):
                // Preserve the lexical scope of typer-unrolled statement blocks.
                final out = [indent(depth) + "{"];
                for (l in blockLines(stmts, depth + 1))
                    out.push(l);
                out.push(indent(depth) + "}");
                return out;
            case TIf(c, t, f):
                final out = [indent(depth) + "if (" + expr(c) + ") {"];
                for (l in blockLines(statementsOf(t), depth + 1))
                    out.push(l);
                if (f != null) {
                    out.push(indent(depth) + "} else {");
                    for (l in blockLines(statementsOf(f), depth + 1))
                        out.push(l);
                }
                out.push(indent(depth) + "}");
                return out;
            case TWhile(c, b, true):
                final out:Array<String> = [];
                final outerParseHoists = activeLoopParseHoists;
                activeLoopParseHoists = [];
                final bodyLines = blockLines(statementsOf(b), depth + 1);
                final parseHoists = activeLoopParseHoists;
                activeLoopParseHoists = outerParseHoists;
                if (parseHoists != null) {
                    for (h in parseHoists)
                        out.push(indent(depth) + h.declaration);
                }
                out.push(indent(depth) + "while (" + expr(c) + ") {");
                for (l in bodyLines)
                    out.push(l);
                out.push(indent(depth) + "}");
                return out;
            case TWhile(_, _, false):
                return fail(e, "do-while has no lowering in the subset");
            case TReturn(ret) if (ret != null && isTryRegion(ret)):
                return tryReturnLines(ret, depth);
            case TReturn(ret) if (ret != null && isStringBufToStringCall(ret)):
                return stringBufToStringReturnLines(stripWrap(ret), depth);
            case TReturn(ret) if (ret == null):
                return [indent(depth) + (currentStringBufReturn != null ? "return " + currentStringBufReturn + ";" : "return;")];
            case TReturn(ret) if (ret != null && currentResultParams != null):
                final resultRet = resultTailLines(ret, depth);
                if (resultRet != null) {
                    return resultRet;
                }
                final inner = stripWrap(ret);
                switch (inner.expr) {
                    case TLocal(v) if (frozenFill.exists(v.id)):
                        return [indent(depth) + "return Object.freeze(" + localName(v) + ");"];
                    case _:
                        return [indent(depth) + "return " + returnValue(ret) + ";"];
                }
            case TReturn(ret):
                final inner = stripWrap(ret);
                switch (inner.expr) {
                    case TSwitch(_, _, _):
                        return switchReturn(inner, depth);
                    case TLocal(v) if (frozenFill.exists(v.id)):
                        return [indent(depth) + "return Object.freeze(" + localName(v) + ");"];
                    case _:
                        return [indent(depth) + "return " + returnValue(ret) + ";"];
                }
            case TThrow(x):
                return [indent(depth) + "throw " + expr(x) + ";"];
            case TBinop(OpAssign, target, value) if (isSwitch(value)):
                return switchAssign(target, value, depth);
            case TSwitch(_, _, _):
                return switchStatement(e, depth);
            case TTry(body, catches) if (catches.length == 1):
                return tryStatementLines(body, catches[0], depth);
            case TTry(_, _):
                return fail(e, "try region handles exactly one exception domain");
            case TBreak:
                return [indent(depth) + "break;"];
            case TContinue:
                return [indent(depth) + "continue;"];
            case TCall(fn, args) if (stringBufMutationParts(fn) != null):
                return stringBufMutationLines(fn, args, depth);
            case TCall(fn, args) if (stringBufThreadingCall(fn, args) != null):
                return [indent(depth) + stringBufThreadingCall(fn, args) + ";"];
            case TMeta(_, inner):
                return stmtLines(inner, depth);
            case _:
                final rendered = indent(depth) + expr(e) + ";";
                if (originTrace != null)
                    originTrace.noteDirectCall(e, originLineIndex, rendered);
                return [rendered];
        }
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
        markUnboxedResultLocals(stmts);
        if (stmts.length >= 1) {
            final last = stripWrap(stmts[stmts.length - 1]);
            switch (last.expr) {
                case TSwitch(_, _, _):
                    final prop = tryResultPropExpression(last);
                    if (prop != null) {
                        if (stmts.length == 2) {
                            switch (stmts[0].expr) {
                                case TVar(v, init) if (init != null && isResultPropagationSubject(last, v.id)):
                                    final propWithInit = tryResultPropExpressionWithInit(last, init);
                                    if (propWithInit != null) {
                                        return propWithInit;
                                    }
                                case _:
                            }
                        }
                        final out = ["(() => {"];
                        for (s in stmts.slice(0, stmts.length - 1))
                            for (line in stmtLines(s, 1))
                                out.push(line);
                        out.push(indent(1) + "return " + prop + ";");
                        out.push("})()");
                        return out.join("\n");
                    }
                case _:
            }
            if (currentResultParams != null && isResultReturningCall(last)) {
                final out = ["(() => {"];
                for (s in stmts.slice(0, stmts.length - 1))
                    for (line in stmtLines(s, 1))
                        out.push(line);
                out.push(indent(1) + "return " + expr(last) + ";");
                out.push("})()");
                return out.join("\n");
            }
        }
        if (stmts.length > 0 && switch (stripWrap(stmts[stmts.length - 1]).expr) { case TSwitch(_): true; case _: false; }) {
            final out = ["(() => {"];
            for (s in stmts.slice(0, stmts.length - 1))
                for (line in stmtLines(s, 1))
                    out.push(line);
            for (line in switchReturn(stmts[stmts.length - 1], 1))
                out.push(line);
            out.push("})()");
            return out.join("\n");
        }
        var normalized = stmts;
        var wrapped = true;
        while (wrapped && normalized.length > 0) {
            wrapped = switch (normalized[normalized.length - 1].expr) {
                case TBlock(inner):
                    normalized = normalized.slice(0, normalized.length - 1).concat(inner);
                    true;
                case _:
                    false;
            };
        }
        if (normalized.length == 0) {
            return fail(null, "expression block must end in a value statement (features/43)");
        }
        switch (normalized[normalized.length - 1].expr) {
            case TReturn(_) | TThrow(_) | TVar(_, _) | TIf(_, _, _) | TWhile(_, _, _) | TFor(_, _, _) |
                TSwitch(_, _, _) | TTry(_, _) | TBlock(_) | TBreak | TContinue |
                TBinop(OpAssign, _, _) | TBinop(OpAssignOp(_), _, _):
                return fail(normalized[normalized.length - 1],
                    "expression block must end in a value statement (features/43): " + Std.string(normalized[normalized.length - 1].expr));
            case _:
        }
        stmts = normalized;
        final out = ["(() => {"];
        for (s in stmts.slice(0, stmts.length - 1))
            for (line in stmtLines(s, 1))
                out.push(line);
        out.push(indent(1) + "return " + expr(stmts[stmts.length - 1]) + ";");
        out.push("})()");
        return out.join("\n");
    }

    function blockLines(stmts:Array<TypedExpr>, depth:Int, originTrace:Null<SourceOriginTrace> = null, value:Null<TypedExpr> = null):Array<String> {
        stmts = fuseUninitializedVars(stmts);
        stmts = regroupLoops(stmts);
        stmts = fuseOverwrittenLiteralInits(stmts);
        stmts = dropDeadLocals(stmts, value);
        markUnboxedResultLocals(stmts);
        if (stmts.length > 1) {
            var i = 0;
            while (i + 1 < stmts.length) {
                switch (stmts[i].expr) {
                    case TVar(v, init) if (init != null && isLiteralExpr(init) && safeTryInitialization(v, stmts[i + 1])):
                        stmts[i] = {expr: TVar(v, null), pos: stmts[i].pos, t: stmts[i].t};
                    case _:
                }
                i++;
            }
        }
        final out:Array<String> = [];

        // features/09 LengthHoist: counted loops whose bound reads
        // subject.length hoist that read into a single read placed
        // before its first use. A bound with an earlier reader becomes
        // a block const ahead of that reader; a bound read only by the
        // loop folds into the for-init as a comma declaration, so it
        // never occupies a name in the current block.
        final hoists:Array<{
            firstUse:Int,
            loopAt:Int,
            subject:TVar,
            name:String
        }> = [];
        for (i in 0...stmts.length) {
            final loop = matchInterval(stmts[i]);
            if (loop == null) {
                continue;
            }
            final subject = boundLengthSubject(loop.bound);
            if (subject == null || hoistedFor(hoists, subject) != null) {
                continue;
            }
            if (EnumQueryExpander.aliasById(subject.id) != null)
                continue;
            var firstUse = i;
            for (j in 0...i) {
                if (usesLengthOf(stmts[j], subject)) {
                    firstUse = j;
                    break;
                }
            }
            // features/09 LengthHoist: a `.length` read is hoisted only when
            // the subject is not mutated between the hoist point and the
            // loop. A statement that mutates the array (a push, splice, set,
            // indexed store, or a call to a helper that mutates it) makes the
            // cached length stale, so the read must stay live at its use.
            var mutatesBetween = false;
            for (j in firstUse...i) {
                if (mutatesArraySubject(stmts[j], subject)) {
                    mutatesBetween = true;
                    break;
                }
            }
            if (mutatesBetween) {
                continue;
            }
            hoists.push({
                firstUse: firstUse,
                loopAt: i,
                subject: subject,
                name: freshHoistName()
            });
        }

        var i = 0;
        while (i < stmts.length) {
            // A hoist with an earlier reader keeps its block const at
            // that reader, so the read happens exactly once.
            for (h in hoists) {
                if (h.firstUse == i && h.firstUse != h.loopAt) {
                    boundSubst.set(h.subject.id, h.name);
                    out.push(indent(depth) + "const " + h.name + " = " + localName(h.subject) + ".length;");
                }
            }
            final fused = fillFusion(stmts, i, depth, hoists);
            if (fused != null) {
                for (h in hoists) {
                    if (h.loopAt == i + 1 && h.firstUse == h.loopAt) {
                        boundSubst.set(h.subject.id, h.name);
                        out.push(indent(depth) + "const " + h.name + " = " + localName(h.subject) + ".length;");
                    }
                }
                for (l in fused)
                    out.push(l);
                clearHoistsAt(hoists, i + 1);
                i += 2;
                continue;
            }
            final loop = matchInterval(stmts[i]);
            if (loop != null) {
                // A bound with no earlier reader folds into the for-init
                // as a comma declaration; the block const form is not used.
                var fold:Null<String> = null;
                for (h in hoists) {
                    if (h.loopAt == i && h.firstUse == i) {
                        boundSubst.set(h.subject.id, h.name);
                        fold = h.name + " = " + localName(h.subject) + ".length";
                    }
                }
                for (l in loopLines(loop, depth, fold))
                    out.push(l);
                clearHoistsAt(hoists, i);
                i += 1;
                continue;
            }
            final batch = stringBufAddBatch(stmts, i, depth);
            if (batch != null) {
                for (l in batch.lines)
                    out.push(l);
                clearHoistsAt(hoists, i);
                i += batch.count;
                continue;
            }
            for (l in stmtLines(stmts[i], depth, originTrace, out.length))
                out.push(l);
            clearHoistsAt(hoists, i);
            i += 1;
        }
        return out;
    }

    function isLiteralExpr(e:TypedExpr):Bool {
        return switch (stripCast(e).expr) {
            case TConst(_): true;
            case _: false;
        };
    }

    /**
        True when the expression is side-effect free, so a declaration
        initialized with it may be fused with (or dropped ahead of) a
        following establishing assignment without observable change.
    **/
    function isPureExpr(e:TypedExpr):Bool {
        return switch (stripCast(e).expr) {
            case TConst(_) | TField(_) | TLocal(_): true;
            case _: false;
        };
    }

    function isLocalId(e:TypedExpr, varId:Int):Bool {
        return switch (e.expr) {
            case TLocal(w): w.id == varId;
            case _: false;
        };
    }

    /**
        Fuses a pure-initialized declaration whose next statement is a
        plain assignment establishing the local (no read of it happens
        first) into that assignment. Keeping the dead initializer as a
        separate binding renders as a useless assignment, and keeping the
        declaration uninitialized renders as a let that is only assigned
        once, which the lint subset also rejects; the fused single
        declaration preserves the observable values either way.
    **/
    function fuseOverwrittenLiteralInits(stmts:Array<TypedExpr>):Array<TypedExpr> {
        final out:Array<TypedExpr> = [];
        var i = 0;
        while (i < stmts.length) {
            var fused = false;
            if (i + 1 < stmts.length) {
                switch (stmts[i].expr) {
                    case TVar(v, init) if (init != null && isPureExpr(init)):
                        switch (stmts[i + 1].expr) {
                            case TBinop(OpAssign, t, rhs) if (isLocalId(stripCast(t), v.id) && assignsBeforeRead(stmts[i + 1], v.id)):
                                out.push({expr: TVar(v, rhs), pos: stmts[i].pos, t: stmts[i].t});
                                // The establishing assignment is gone; when no
                                // other statement reassigns the local the
                                // declaration no longer needs let.
                                var otherAssign = false;
                                for (s in stmts) {
                                    if (s != stmts[i + 1] && reassignsVar(s, v.id)) {
                                        otherAssign = true;
                                        break;
                                    }
                                }
                                if (!otherAssign) {
                                    mutated.remove(v.id);
                                }
                                fused = true;
                            case _:
                        }
                    case _:
                }
            }
            if (!fused)
                out.push(stmts[i]);
            i += fused ? 2 : 1;
        }
        return out;
    }

    /** Plain assignment, compound assignment, or in/decrement of the local. */
    function reassignsVar(e:TypedExpr, varId:Int):Bool {
        var found = false;
        function walk(x:TypedExpr) {
            if (found)
                return;
            switch (x.expr) {
                case TBinop(OpAssign | OpAssignOp(_), t, _) | TUnop(OpIncrement | OpDecrement, _, t):
                    if (isLocalId(stripCast(t), varId))
                        found = true;
                case _:
                }
            TypedExprTools.iter(x, walk);
        }
        walk(e);
        return found;
    }

    /**
        True when discarding the expression's value has no observable effect,
        so a dead binding or a write to a dead local can be dropped outright,
        leaving no bare statement. Constants, type expressions, local
        reads, and pure array reads qualify; calls, constructors, field reads,
        and operators are deliberately excluded because they may invoke user
        code or accessors.
    **/
    function isEffectFreeExpr(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TConst(_) | TTypeExpr(_) | TLocal(_): true;
            case TArray(subj, index): isEffectFreeExpr(subj) && isEffectFreeExpr(index);
            case _: false;
        };
    }

    /**
        Eliminates declarations of locals that are never reassigned and never
        read in the block. The lowering materializes such locals for values it
        ends up not using (constant-folded positions, folded switches, class
        aliases inlined to their class name by field(), and side-effecting
        calls whose returned binding is discarded), and the lint subset flags
        the leftover binding as unused. A side-effect-free initializer is
        dropped outright; a side-effecting one (a call or construction) is kept
        as a bare expression statement so its effect survives while the dead
        binding disappears.
    **/
    function dropDeadLocals(stmts:Array<TypedExpr>, value:Null<TypedExpr> = null):Array<TypedExpr> {
        final reads = new Map<Int, Bool>();
        for (s in stmts)
            markVarReads(s, reads);
        if (value != null)
            markVarReads(value, reads);
        for (g in deadLocalGuard.keys())
            reads.set(g, true);
        final out:Array<TypedExpr> = [];
        var changed = false;
        for (s in stmts) {
            switch (s.expr) {
                case TVar(v, init) if (!reads.exists(v.id)):
                    // Never read in this block's subtree: dead. This covers the
                    // plain unused local and the write-only local (declared,
                    // reassigned, never read); the latter is recorded so its
                    // plain assignments are stripped below.
                    changed = true;
                    if (mutated.exists(v.id))
                        writeOnlyLocals.set(v.id, true);
                    if (init == null || isEffectFreeExpr(init))
                        continue;
                    // Keep a side-effecting initializer as a bare statement so
                    // its effect survives without the dead binding.
                    out.push(init);
                case TBinop(OpAssign, target, rhs) if (isWriteOnlyLocal(target)):
                    // A plain write to a dead local: the binding is gone, so the
                    // write is dropped. A side-effecting right-hand side
                    // survives as a bare statement.
                    changed = true;
                    if (isEffectFreeExpr(rhs))
                        continue;
                    out.push(rhs);
                case _:
                    out.push(s);
            }
        }
        return changed ? out : stmts;
    }

    function markVarReads(e:TypedExpr, reads:Map<Int, Bool>):Void {
        switch (e.expr) {
            case TLocal(w):
                reads.set(w.id, true);
                return;
            // A static field access inlines its class name (field() ignores
            // the subject), so a class-ref alias local in subject position is
            // never emitted as the local and must not count as a read.
            case TField(_, FStatic(_, _)):
                return;
            // A direct `local = x` only writes its target, but a field or
            // array write (`a.field = x`, `a[i] = x`) still reads the object
            // it writes through, so walk a non-local target to count that
            // object local as read. Compound assignment (`+=`, ...) reads its
            // target and is handled by the generic walk. Mirrors the Rust
            // scanUnusedLocals classification.
            case TBinop(OpAssign, target, rhs):
                markVarReads(rhs, reads);
                switch (stripWrap(target).expr) {
                    case TLocal(_):
                    case _: markVarReads(target, reads);
                }
                return;
            case _:
        }
        TypedExprTools.iter(e, function(x) markVarReads(x, reads));
    }

    /** Returns every local var id the body reads, classified the same way dead
        local elimination does (a pure write to a plain local is not a read; a
        field or array write still reads the object it writes through). Method
        declaration emission uses this to find parameters the body never
        references so it can prefix their names without changing their types. */
    public function readVarIds(e:TypedExpr):Map<Int, Bool> {
        final reads = new Map<Int, Bool>();
        markVarReads(e, reads);
        return reads;
    }

    /** True when the assignment target is a local already marked write-only. */
    function isWriteOnlyLocal(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): writeOnlyLocals.exists(v.id);
            case _: false;
        };
    }

    function safeTryInitialization(v:TVar, next:TypedExpr):Bool {
        final region = switch (next.expr) {
            case TTry(_, _): next;
            case TMeta(_, inner): inner;
            case _: null;
        };
        if (region == null)
            return false;
        switch (region.expr) {
            case TTry(body, catches):
                if (catches.length == 0 || !assignsBeforeRead(body, v.id))
                    return false;
                var i = 0;
                while (i < catches.length) {
                    if (!catchTerminates(catches[i].expr))
                        return false;
                    i++;
                }
                return true;
            case _:
                return false;
        }
    }

    /**
        Reports whether the local receives a plain assignment before any
        read of it inside `e`, so a preceding literal initializer can be
        dropped without leaving a use-before-assign path. A compound
        assignment (`+=`, `++`) reads the local first and therefore does
        not count as the establishing assignment.
    **/
    function assignsBeforeRead(e:TypedExpr, varId:Int):Bool {
        var assigned = false;
        var violated = false;
        function walk(x:TypedExpr) {
            if (violated)
                return;
            switch (x.expr) {
                case TBinop(OpAssign, t, r):
                    switch (stripCast(t).expr) {
                        case TLocal(w) if (w.id == varId):
                            walk(r);
                            if (!violated)
                                assigned = true;
                            return;
                        case _:
                    }
                case TLocal(w) if (w.id == varId && !assigned):
                    violated = true;
                    return;
                case _:
            }
            TypedExprTools.iter(x, walk);
        }
        walk(e);
        return !violated && assigned;
    }

    function catchTerminates(e:TypedExpr):Bool {
        return switch (e.expr) {
            case TThrow(_) | TReturn(_): true;
            case TBlock(stmts) if (stmts.length > 0): catchTerminates(stmts[stmts.length - 1]);
            case TIf(_, t, f) if (f != null): catchTerminates(t) && catchTerminates(f);
            case _: false;
        };
    }

    function clearHoistsAt(hoists:Array<{
        firstUse:Int,
        loopAt:Int,
        subject:TVar,
        name:String
    }>, at:Int):Void {
        var i = 0;
        while (i < hoists.length) {
            final h = hoists[i];
            if (h.loopAt == at) {
                boundSubst.remove(h.subject.id);
                // A hoist folded into a for-init (firstUse == loopAt) is
                // scoped to that loop only; dropping it from the array keeps
                // a later loop on the same subject from reusing the now
                // out-of-scope name. A block-const hoist (firstUse < loopAt)
                // stays live for later loops in this block.
                if (h.firstUse == h.loopAt) {
                    hoists.splice(i, 1);
                    continue;
                }
            }
            i++;
        }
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

    function isSortedSetSizeBound(bound:TypedExpr):Bool {
        return switch (stripWrap(bound).expr) {
            case TCall({expr: TField(subj, FInstance(_, _, cf))}, args) if (cf.get().name == "size" && args.length == 0):
                switch (stripWrap(subj).t) {
                    case TInst(cls, _) if (cls.get().module == "std.SortedSet"): true;
                    case _: false;
                }
            case _: false;
        };
    }

    function boundLengthSubject(bound:TypedExpr):Null<TVar> {
        final inner = stripWrap(bound);
        switch (inner.expr) {
            case TField(subj, fa) if (fieldName(fa) == "length"):
                switch (stripWrap(subj).expr) {
                    case TLocal(v): return v;
                    case _: return null;
                }
            case _:
                return null;
        }
    }

    function loopLines(loop, depth:Int, fold:Null<String>):Array<String> {
        final name = localName(loop.index);
        final boundText = expr(loop.bound);
        // Member reads and pure collection-size calls must be evaluated once
        // before the loop. A literal bound needs no hoist; hoisting it would
        // shadow the existing local with count = count and trip the temporal
        // dead zone at runtime.
        final boundNeedsHoist = fold == null && (boundText.indexOf(".") >= 0 || isSortedSetSizeBound(loop.bound));
        final hoistName = boundNeedsHoist ? freshHoistName() : null;
        final init = "let "
            + name
            + " = "
            + expr(loop.start)
            + (fold != null ? ", " + fold : "")
            + (hoistName != null ? ", " + hoistName + " = " + boundText : "");
        final conditionBound = hoistName != null ? hoistName : boundText;
        final out:Array<String> = [];
        final outerParseHoists = activeLoopParseHoists;
        activeLoopParseHoists = [];
        final bodyLines = blockLines(loop.body, depth + 1);
        final parseHoists = activeLoopParseHoists;
        activeLoopParseHoists = outerParseHoists;
        if (parseHoists != null) {
            for (h in parseHoists)
                out.push(indent(depth) + h.declaration);
        }
        out.push(indent(depth) + "for (" + init + "; " + name + " < " + conditionBound + "; " + name + " += 1) {");
        for (l in bodyLines)
            out.push(l);
        out.push(indent(depth) + "}");
        return out;
    }

    function hoistedFor(hoists:Array<{
        firstUse:Int,
        loopAt:Int,
        subject:TVar,
        name:String
    }>, subject:TVar):Null<String> {
        for (h in hoists) {
            if (h.subject.id == subject.id) {
                return h.name;
            }
        }
        return null;
    }

    function freshHoistName():String {
        while (true) {
            hoistCounter += 1;
            final base = hoistCounter == 1 ? "count" : "count" + hoistCounter;
            if (!usedNames.exists(base)) {
                return base;
            }
        }
    }

    function usesLengthOf(e:TypedExpr, subject:TVar):Bool {
        var found = false;
        function walk(x:TypedExpr) {
            switch (x.expr) {
                case TField(subj, fa) if (fieldName(fa) == "length"):
                    final target = stripWrap(subj);
                    switch (target.expr) {
                        case TLocal(v) if (v.id == subject.id): found = true;
                        case _:
                    }
                case _:
            }
            if (found)
                return;
            // A `.length` read inside a nested statement list belongs to that
            // nested block's own LengthHoist pass, which re-hoists it and
            // scopes its own const. Descending into it here would move this
            // block's `firstUse` earlier than any reader at the same level, emit a
            // block const, and let the nested pass shadow it, leaving an
            // orphaned const (TS6133). Only expressions at the same level (if/while
            // conditions, for iteration sources, call arguments, RHS values)
            // count as readers.
            switch (x.expr) {
                case TIf(cond, _, _):
                    walk(cond);
                case TWhile(cond, _, _):
                    walk(cond);
                case TFor(_, it, _):
                    walk(it);
                case TBlock(_) | TFunction(_) | TSwitch(_, _, _) | TTry(_, _):
                    return; // nested statement lists; do not descend
                case _:
                    TypedExprTools.iter(x, walk);
            }
        }
        walk(e);
        return found;
    }

    /**
        Reports whether a statement mutates the contents of the subject
        array, so a hoisted `.length` read would go stale. Covers a direct
        mutation (push, splice, set, insert, indexed store, or a reassigning
        assignment to the binding) and a call to a helper that mutates the
        array argument (features/09 LengthHoist safety).
    **/
    function mutatesArraySubject(e:TypedExpr, subject:TVar):Bool {
        var found = false;
        function root(x:TypedExpr):Bool {
            return switch (stripWrap(x).expr) {
                case TLocal(v): v.id == subject.id;
                case TField(s, _): root(s);
                case TArray(s, _): root(s);
                case TParenthesis(s): root(s);
                case TMeta(_, s): root(s);
                case _: false;
            };
        }
        function walk(x:TypedExpr) {
            if (found)
                return;
            switch (x.expr) {
                case TBinop(OpAssign, t, _) | TBinop(OpAssignOp(_), t, _):
                    // A reassignment of the binding or an indexed store
                    // through it mutates the array contents.
                    if (root(t))
                        found = true;
                case TCall(fn, args):
                    switch (stripWrap(fn).expr) {
                        case TField(s, FInstance(_, _, cf) | FAnon(cf)) if (root(s)):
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
                                "set"
                            ].indexOf(cf.get().name) >= 0)
                                found = true;
                        case _:
                    }
                case _:
            }
            if (!found)
                TypedExprTools.iter(x, walk);
        }
        walk(e);
        return found;
    }

    // ------------------------------------------------------------------
    // Counted fill (features/09) and read-only decode handling (features/18)
    // ------------------------------------------------------------------

    /**
        CountedFillLowering: `TVar arr = new Array<T>()` immediately
        followed by a counted loop whose only use of arr is storing one
        element per iteration (an indexed store at the loop index, or a
        single push) becomes `new Array<T>(bound)` with indexed stores.
    **/
    function fillFusion(stmts:Array<TypedExpr>, i:Int, depth:Int, hoists:Array<{
        firstUse:Int,
        loopAt:Int,
        subject:TVar,
        name:String
    }>):Null<Array<String>> {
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

        // A store/push value reads the loop's item declaration, which is
        // emitted as a NonStoreBatch step before it. Record those reads so
        // dropDeadLocals keeps the item declaration, so it survives as a live
        // local (the store lives in a separate step, so the
        // batch's own blockLines call cannot see the read).
        final savedGuard:Array<Int> = [for (k in deadLocalGuard.keys()) k];
        for (k in [for (k in deadLocalGuard.keys()) k])
            deadLocalGuard.remove(k);
        for (step in plan.steps)
            switch (step) {
                case StoreValue(value): markVarReads(value, deadLocalGuard);
                case PushValue(arg): markVarReads(arg, deadLocalGuard);
                case NonStoreBatch(_):
            }

        final elem = types.of(alloc.elem);
        final arrName = localName(alloc.arr);
        final subject = boundLengthSubject(loop.bound);
        final hoistName = subject != null ? hoistedFor(hoists, subject) : null;
        final sizeHoist = isSortedSetSizeBound(loop.bound);
        final sizeHoistName = sizeHoist ? freshHoistName() : null;
        final allocBound = hoistName != null ? hoistName : (sizeHoistName != null ? "Math.max(" + sizeHoistName + ", 0)" : allocationBound(loop.bound));
        final condBound = hoistName != null ? hoistName : (sizeHoistName != null ? sizeHoistName : expr(loop.bound));
        final name = localName(loop.index);
        final out:Array<String> = [];
        if (sizeHoistName != null)
            out.push(indent(depth) + "const " + sizeHoistName + " = " + expr(loop.bound) + ";");
        // A push fill appends in iteration order, which a skipped iteration
        // (continue, break, or a guarded push) would desynchronize from an
        // indexed store; keep the array unallocated and emit push so the
        // result stays dense.
        if (!plan.pushFill)
            out.push(indent(depth) + 'const $arrName: ${elem}[] = new Array<$elem>($allocBound);');
        else
            out.push(indent(depth) + 'const $arrName: ${elem}[] = [];');
        out.push(indent(depth)
            + "for (let "
            + name
            + " = "
            + expr(loop.start)
            + "; "
            + name
            + " < "
            + condBound
            + "; "
            + name
            + " += 1) {");
        for (step in plan.steps) {
            switch (step) {
                case NonStoreBatch(batch):
                    for (l in blockLines(batch, depth + 1))
                        out.push(l);
                case StoreValue(value):
                    out.push(indent(depth + 1) + arrName + "[" + name + "] = " + fillValue(value) + ";");
                case PushValue(arg):
                    out.push(indent(depth + 1) + arrName + ".push(" + fillValue(arg) + ");");
            }
        }
        out.push(indent(depth) + "}");
        if (decodeBoundary) {
            frozenFill.set(alloc.arr.id, true);
        }
        for (k in [for (k in deadLocalGuard.keys()) k])
            deadLocalGuard.remove(k);
        for (k in savedGuard)
            deadLocalGuard.set(k, true);
        return out;
    }

    /**
        Allocation bound safety: `new Array(n)` throws RangeError for a
        negative n while the counted loop `i < n` would skip outright, so
        a bound that is not structurally non-negative (a `.length` read or
        a non-negative Int constant) is clamped. Without this a decoded
        count of -1 (0xFFFFFFFF read as signed Int32) raises RangeError
        where Haxe falls through to the trailing-bytes check.
    **/
    function allocationBound(bound:TypedExpr):String {
        final text = expr(bound);
        return switch (stripWrap(bound).expr) {
            case TConst(TInt(n)) if (n >= 0): text;
            case TField(_, fa) if (fieldName(fa) == "length"): text;
            case _: "Math.max(" + text + ", 0)";
        }
    }

    /** features/18 DecodeBoundaryFreeze wraps record literals stored into a decode fill. */
    function fillValue(value:TypedExpr):String {
        final inner = stripWrap(value);
        switch (inner.expr) {
            case TObjectDecl(fields) if (decodeBoundary):
                return objectLiteral(fields, true);
            case _:
                return expr(value);
        }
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
                    case TFloat(f): return Std.string(f);
                    case TString(s): return quoteString(s);
                    case TBool(b): return b ? "true" : "false";
                    case TNull: return "null";
                    case TThis: return "this";
                    case TSuper: return "super";
                    case _: return fail(e, "constant has no TypeScript lowering");
                }
            case TLocal(v):
                if (subst.exists(v.id)) {
                    return subst.get(v.id);
                }
                return localName(v);
            case TArray(arr, idx):
                final table = dataTableStatic(arr);
                if (table != null)
                    return staticRef(table.cls, table.name) + "[" + expr(idx) + "]!";
                final mapReceiver = mapBackingReceiver(arr);
                return mapReceiver == null ? receiverText(arr) + "[" + expr(idx) + "]!" : expr(mapReceiver) + ".get(" + expr(idx) + ")!";
            case TBinop(op, l, r):
                final assignOp = switch (op) { case OpAssign | OpAssignOp(_): true; case _: false; };
                if (assignOp && isArraySlotType(stripCast(l).t))
                    return withArraySlot(true, () -> binop(e, op, l, r));
                return binop(e, op, l, r);
            case TUnop(op, post, subj):
                return unop(e, op, subj);
            case TField(subj, fa):
                return field(subj, fa);
            case TTypeExpr(t):
                return typeExpr(t);
            case TParenthesis(inner):
                return expr(inner);
            case TObjectDecl(fields):
                return objectLiteral(fields, false);
            case TArrayDecl(elems):
                return "[" + [for (x in elems) arrayElementText(x)].join(", ") + "]";
            case TCall(fn, args):
                return renderCall(fn, args);
            case TNew(c, params, args):
                return newExpr(c, params, args);
            case TMeta(_, inner):
                return expr(inner);
            case TCast(inner, _):
                return expr(inner);
            case TEnumParameter(se, ef, index):
                return expr(se) + "." + payloadName(ef, index);
            case TEnumIndex(inner):
                return expr(inner) + ".kind";
            case TFunction(f):
                return functionLiteral(f);
            case TIf(c, t, f) if (f != null):
                final coalescing = coalescingSiteFor(e);
                if (coalescing != null) {
                    // Spec 51 rule 5 keeps the coalescing operation in the body
                    // for TypeScript, so every recognized site renders `p ?? E`.
                    return expr(coalescing.valueExpr) + " ?? " + coalescingDefaultTextFor(coalescing);
                }
                return guardedTernaryText(c, t, f);
            case TBlock(stmts):
                return blockExpression(stmts);
            case _:
                return fail(e, "expression has no TypeScript lowering in the subset");
        }
    }

    function conditionalText(c:TypedExpr, t:TypedExpr, f:TypedExpr):String {
        final a = switch (t.expr) {
            case TIf(ic, it, iff): conditionalText(ic, it, iff);
            default: expr(t);
        };
        final b = switch (f.expr) {
            case TIf(ic, it, iff): conditionalText(ic, it, iff);
            default: expr(f);
        };
        return "(" + expr(c) + " ? " + a + " : " + b + ")";
    }

    /**
        Value-wrapper operations are represented by blocks which assign the
        underlying Haxe `this`. At a use site TypeScript calls the generated
        module function; inside that function the erased representation can
        use the native operator directly.
    **/
    function valueTypeSynthetic(wrapper:TypedExpr, value:TypedExpr):String {
        final plan = ValueTypePlan.planValueTypeSynthetic(wrapper, value, {
            markedAbstractOfType: ValueTypeSupport.markedAbstractOfType,
            localValues: valueTypeLocalValues,
            activeAbstract: () -> currentClass == null ? null : ValueTypeSupport.markedAbstractOfClass(currentClass),
            activeField: (a, n) -> n == null ? null : ValueTypeSupport.memberField(a, n),
            activeFieldName: () -> currentField,
            stripValue: stripWrap,
            wrapNative: false
        });
        final abs = plan.abstractType;
        if (abs == null)
            return expr(value);
        final localValues = plan.locals;
        final nativeOperator = plan.nativeOperator;
        return switch (plan.kind) {
            case ValueTypeBinary(op, left, right):
                final field = plan.field;
                if (field == null) expr(value) else if (nativeOperator && field.name == currentField) {
                    valueTypeOperand(left, localValues) + " " + symbolOf(op) + " " + valueTypeOperand(right, localValues);
                } else {imports.functionRef(abs.module, field.name, true)
                    + "("
                    + valueTypeOperand(left, localValues)
                    + ", "
                    + valueTypeOperand(right, localValues)
                    + ")";
                }
            case ValueTypeUnary(op, subject):
                final field = plan.field;
                if (field == null) expr(value) else if (nativeOperator && field.name == currentField) {
                    "-" + valueTypeOperand(subject, localValues);
                } else {
                    imports.functionRef(abs.module, field.name, true) + "(" + valueTypeOperand(subject, localValues) + ")";
                }
            case _: valueTypeOperand(value, localValues);
        };
    }

    function valueTypeLocalValues(wrapper:TypedExpr):Map<Int, TypedExpr> {
        return PolicyQueries.valueTypeLocalValues(wrapper);
    }

    function valueTypeOperand(value:TypedExpr, locals:Map<Int, TypedExpr>):String {
        switch (stripWrap(value).expr) {
            case TLocal(v) if (locals.exists(v.id)):
                return expr(locals.get(v.id));
            case _:
        }
        return expr(value);
    }

    function enumQuery(e:TypedExpr):Null<String> {
        return switch (PolicyQueries.enumQueryPlan(e)) {
            case null: null;
            case LengthCount(count): Std.string(count);
            case AliasIndex(subj, index): expr(subj) + "[" + expr(index) + "]!";
            case EntryIndex(en, index):
                final allName = imports.valueName(en.module, EnumQueryExpander.upperSnake(en.name) + "_ALL");
                allName + "[" + expr(index) + "]!";
            case EnumKindQuery(kind, en, args):
                switch (kind) {
                    case QCollection:
                        final allLocal = imports.valueName(en.module, EnumQueryExpander.upperSnake(en.name) + "_ALL");
                        allLocal;
                    case QName:
                        // A name read on a createEnum result unwraps the
                        // nullable lookup helper the lowering emits.
                        final subject = args[0];
                        final unwrap = PolicyQueries.isNullableType(subject.t) || EnumQueryExpander.markerKind(subject) == QLookup;
                        final rendered = expr(subject);
                        // A low-precedence receiver must be parenthesized
                        // before the non-null assertion and the `.kind` read
                        // bind; otherwise `!` and `.kind` grab only the
                        // trailing operand. A binary or ternary receiver is
                        // wrapped uniformly; the guarded ternary form
                        // `(c ? a : b)` already carries its own inner parens,
                        // so the wrap adds one deliberate outer layer.
                        final needsParens = switch (stripWrap(subject).expr) {
                            case TBinop(_, _, _): true;
                            case TIf(_, _, f) if (f != null): true;
                            case _: false;
                        };
                        (needsParens ? "(" + rendered + ")" : rendered) + (unwrap ? "!" : "") + ".kind";
                    case QLookup:
                        final fn = EnumQueryExpander.lowerFirst(en.name) + "OfName";
                        final fnLocal = imports.valueName(en.module, fn);
                        fnLocal + "(" + expr(args[1]) + ")";
                }
        }
    }

    function functionLiteral(f:TFunc):String {
        final params = [
            for (a in f.args) {
                final value = currentLocalName != null
                    && currentClass != null
                    && currentField != null ? DefaultArgExpander.coalescingDefaultForLocalParam(currentClass, currentField, currentLocalName, a.v.name) : null;
                final parameterType = value != null ? DefaultArgExpander.coalescingParameterType(value, a.v.t) : a.v.t;
                final defaultText = value != null ? " = " + coalescingDefaultText(value, a.v.t) : "";
                '${a.v.name}: ${types.of(parameterType)}$defaultText';
            }
        ].join(", ");
        final savedResultParams = currentResultParams;
        final savedStringBufReturn = currentStringBufReturn;
        final resultRet = TsType.stdResultParams(f.t);
        currentResultParams = resultRet;
        currentStringBufReturn = null;
        final ret = resultRet != null ? types.of(resultRet.ok) : types.of(f.t);
        final bodyText = blockLines(statementsOf(f.expr), 2).join("\n");
        currentResultParams = savedResultParams;
        currentStringBufReturn = savedStringBufReturn;
        return '($params): $ret => {\n' + bodyText + '\n}';
    }

    function functionLiteralNamed(name:String, f:TFunc):String {
        final previous = currentLocalName;
        currentLocalName = name;
        final result = functionLiteral(f);
        currentLocalName = previous;
        return result;
    }

    function isEnumConstruct(e:TypedExpr):Null<EnumField> {
        if (e == null)
            return null;
        return switch (stripWrap(e).expr) {
            case TField(_, FEnum(_, ef)): ef;
            case _: null;
        };
    }

    /** True when the operand type compares by content (record-like dataClass
        or self-constructed struct), matching std.HashMap's dictKey keys. */
    function isRecordLikeOperand(e:TypedExpr):Bool {
        return switch (PolicyQueries.stdStringCategory(e.t)) {
            case IsRecordLike: true;
            case _: false;
        };
    }

    function binop(e:TypedExpr, op:Binop, l:TypedExpr, r:TypedExpr):String {
        switch (op) {
            case OpAssign:
                final map = mapAssignment(l);
                return map == null ? assignTarget(l) + " = " + fieldAssignmentRhs(l, r) : expr(map.receiver) + ".set(" + expr(map.key) + ", " + expr(r) + ")";
            case OpAssignOp(inner):
                // A compound assignment reads the element before writing it.
                // Under noUncheckedIndexedAccess the read carries
                // undefined; the non-null assertion restates the dense-array
                // guarantee already carried by every element read on this
                // target (Haxe Int-typed arrays read OOB as null and throw
                // on the arithmetic, which the assertion mirrors).
                final elemRead = switch (stripWrap(l).expr) {
                    case TArray(arr, idx): receiverText(arr) + "[" + expr(idx) + "]!";
                    case _: null;
                };
                return elemRead == null
                    ? assignTarget(l) + " " + symbolOf(inner) + "= " + expr(r)
                    : assignTarget(l) + " = " + elemRead + " " + symbolOf(inner) + " " + expr(r);
            case OpAdd:
                if (isStringLeaf(l)) {
                    return templateLiteral(l, r);
                }
                return operand(l, op, false) + " + " + operand(r, op, true);
            case OpEq | OpNotEq:
                final sym = op == OpEq ? "===" : "!==";
                final leftIdxCmp = enumIndexCompare(l, r, sym);
                if (leftIdxCmp != null)
                    return leftIdxCmp;
                final rightIdxCmp = enumIndexCompare(r, l, sym);
                if (rightIdxCmp != null)
                    return rightIdxCmp;
                final leftEnum = isEnumConstruct(l);
                final rightEnum = isEnumConstruct(r);
                if (leftEnum != null && rightEnum == null) {
                    final value = expr(r);
                    // Haxe: null == EnumValue is false; guard the nullable side.
                    // The guard evaluates the subject twice, and TypeScript
                    // cannot narrow a second fresh evaluation from the first,
                    // so the dereferencing occurrence keeps its own non-null
                    // assertion (both runtimes throw on a null deref).
                    if (PolicyQueries.isNullableType(r.t)) {
                        final deref = StringTools.endsWith(value, "!") ? value : value + "!";
                        return op == OpEq
                            ? "(" + value + " !== null && " + deref + ".kind === \"" + leftEnum.name + "\")"
                            : "(" + value + " === null || " + deref + ".kind !== \"" + leftEnum.name + "\")";
                    }
                    return value + ".kind " + sym + ' "${leftEnum.name}"';
                }
                if (rightEnum != null && leftEnum == null) {
                    final value = expr(l);
                    if (PolicyQueries.isNullableType(l.t)) {
                        final deref = StringTools.endsWith(value, "!") ? value : value + "!";
                        return op == OpEq
                            ? "(" + value + " !== null && " + deref + ".kind === \"" + rightEnum.name + "\")"
                            : "(" + value + " === null || " + deref + ".kind !== \"" + rightEnum.name + "\")";
                    }
                    return value + ".kind " + sym + ' "${rightEnum.name}"';
                }
                // Null comparisons never need structural equality; the
                // dictKey serialization of a null check is a performance trap
                // when the non-null side is a large record. (NullFastPath)
                if (isNullExpr(l) || isNullExpr(r)) {
                    // fall through to the default ===/!== below
                } else if (isRecordLikeOperand(l) && isRecordLikeOperand(r)) {
                    imports.runtime("dictKey");
                    return "dictKey(" + operand(l, op, false) + ") " + sym + " dictKey(" + operand(r, op, true) + ")";
                }
                return operand(l, op, false) + " " + symbolOf(op) + " " + operand(r, op, true);
            case OpGt | OpGte | OpLt | OpLte:
                // A nullable operand in a comparison carries a non-null
                // assertion so the TypeScript strict checker accepts the
                // comparison. The `!` is erased at runtime, so the
                // JS coercion of null to 0 (null >= 48 → false) gives
                // the same result as Haxe's null ordering (null < any
                // number → null >= 48 is false). (NullableComparison)
                var leftText = operand(l, op, false);
                var rightText = operand(r, op, true);
                if (PolicyQueries.isNullableType(l.t) && !StringTools.endsWith(leftText, "!"))
                    leftText = leftText + "!";
                if (PolicyQueries.isNullableType(r.t) && !StringTools.endsWith(rightText, "!"))
                    rightText = rightText + "!";
                return leftText + " " + symbolOf(op) + " " + rightText;
            case _:
                return operand(l, op, false) + " " + symbolOf(op) + " " + operand(r, op, true);
        }
    }

    function operand(e:TypedExpr, parent:Binop, isRight:Bool):String {
        final rendered = expr(e);
        switch (stripWrap(e).expr) {
            case TBinop(op, _, _):
                final cp = precedenceOf(op);
                final pp = precedenceOf(parent);
                var parens = cp < pp || (cp == pp && isRight && !(op == parent && associative(op)));
                if (!parens && isShift(op) && isBitwiseLogical(parent)) {
                    // Style: keep shift operands parenthesized under
                    // bitwise-logical operators, matching the hand-written tree.
                    parens = true;
                }
                return parens ? "(" + rendered + ")" : rendered;
            case _:
                return rendered;
        }
    }

    function unop(e:TypedExpr, op:Unop, subj:TypedExpr):String {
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
                return wrapped + "++";
            case OpDecrement:
                return wrapped + "--";
            case _:
                {
                    final infos = Context.getPosInfos(e.pos);
                    return fail(e, "unary operator has no lowering in the subset: " + Std.string(op) + " at " + infos.file + ":" + infos.min);
                }
        }
    }

    /**
        Renders an array-literal element. When the element's Haxe type is
        nullable and the rendered text does not already carry a non-null
        assertion, a `!` is appended so the array type reads as non-null
        in TypeScript. The `!` is erased at runtime. (NullableArrayElem)
    **/
    function arrayElementText(e:TypedExpr):String {
        final rendered = expr(e);
        if (StringTools.endsWith(rendered, "!"))
            return rendered;
        if (PolicyQueries.isNullableType(e.t))
            return rendered + "!";
        return rendered;
    }

    function int64Expression(e:TypedExpr):Null<String> {
        return switch (e.expr) {
            case TCall(fn, args): int64Call(fn, args);
            case _: null;
        };
    }

    function int64Call(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        return switch (PolicyQueries.int64OpOf(fn, args)) {
            case Make(high, low):
                "BigInt.asIntN(64, (BigInt(" + expr(high) + ") << 32n) | BigInt.asUintN(32, BigInt(" + expr(low) + ")))";
            case OfInt(value):
                // ofInt feeds a 32-bit Int; BigInt of it is already inside
                // signed-64 range, so the asIntN(64, ...) wrap is redundant.
                // Fold a constant integer argument to a BigInt literal.
                switch (stripCast(value).expr) {
                    case TConst(TInt(v)): v + "n";
                    case _: "BigInt(" + expr(value) + ")";
                };
            case GetHigh(value):
                if (isFpHelperInt64Halves(value)) expr(value) + ".high" else "Number(BigInt.asIntN(32, " + expr(value) + " >> 32n))";
            case GetLow(value):
                if (isFpHelperInt64Halves(value)) expr(value) + ".low" else "Number(BigInt.asIntN(32, " + expr(value) + "))";
            case Add(l, r): "BigInt.asIntN(64, " + expr(l) + " + " + expr(r) + ")";
            case Sub(l, r): "BigInt.asIntN(64, " + expr(l) + " - " + expr(r) + ")";
            case Mul(l, r): "BigInt.asIntN(64, " + expr(l) + " * " + expr(r) + ")";
            case MulInt(l, r): "BigInt.asIntN(64, " + expr(l) + " * BigInt(" + expr(r) + "))";
            case And(l, r): "BigInt.asIntN(64, " + expr(l) + " & " + expr(r) + ")";
            case Or(l, r): "BigInt.asIntN(64, " + expr(l) + " | " + expr(r) + ")";
            case Xor(l, r): "BigInt.asIntN(64, " + expr(l) + " ^ " + expr(r) + ")";
            case Complement(value): "BigInt.asIntN(64, ~" + expr(value) + ")";
            case Shl(l, r): "BigInt.asIntN(64, " + expr(l) + " << BigInt(" + expr(r) + "))";
            case Shr(l, r): "BigInt.asIntN(64, " + expr(l) + " >> BigInt(" + expr(r) + "))";
            case Ushr(l, r): "BigInt.asIntN(64, BigInt.asUintN(64, " + expr(l) + ") >> BigInt(" + expr(r) + "))";
            case Eq(l, r): expr(l) + " === " + expr(r);
            case Neq(l, r): expr(l) + " !== " + expr(r);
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

    /**
        Records a cross-class private access: when the current class differs
        from the owner and the member is private, the emitted member must be
        public so the reference resolves (Haxe same-module private access).
    **/
    function notePrivateAccess(owner:ClassType, cf:ClassField):Void {
        if (currentClass == null || cf.isPublic || cf.meta.has(":allow"))
            return;
        final cur = currentClass;
        if (cur.module == owner.module && cur.name != owner.name) {
            Compiler.noteCrossClassPrivateAccess(owner.module, owner.name, cf.name);
        }
    }

    /**
        The static data table this expression names, if any. The length
        read and computed index reads are native on the emitted Int32Array
        (feature spec 20: indexed reads yield number), so they bypass the
        general-position Array.from conversion in field(), which would copy
        the whole table on every access inside a loop.
    **/
    function dataTableStatic(e:TypedExpr):Null<{ cls:ClassType, name:String }> {
        final target = stripCast(e);
        return switch (target.expr) {
            case TField(_, FStatic(c, cf)) if (DataTableHelper.isDataTableField(cf.get())):
                { cls: c.get(), name: cf.get().name };
            case _: null;
        };
    }

    /** Haxe Array<T> slot type, per PolicyQueries' lazy-type discipline. */
    function isArraySlotType(t:Null<Type>):Bool {
        if (t == null)
            return false;
        return switch (t) {
            case TAbstract(a, params) if (a.get().name == "Null" && params.length == 1): isArraySlotType(params[0]);
            case TInst(c, _) if (c.get().pack.length == 0 && c.get().name == "Array"): true;
            case TLazy(f): isArraySlotType(f());
            case _: false;
        };
    }

    /** Renders inside one Array<T> slot when the slot is active. */
    function withArraySlot<T>(on:Bool, render:Void -> T):T {
        final outer = arraySlotDepth;
        if (on)
            arraySlotDepth++;
        final rendered = render();
        arraySlotDepth = outer;
        return rendered;
    }

    /**
        A call renders with an Array<T> slot active only when one of its
        arguments is a data table and that argument's formal parameter is
        typed Array<T>. Without formal typing the conversion is refused at
        compile time, so no guess is made.
    **/
    function renderCall(fn:TypedExpr, args:Array<TypedExpr>):String {
        final outer = arraySlotDepth;
        arraySlotDepth = 0;
        final rendered = withArraySlot(callNeedsArraySlot(fn, args), () -> call(fn, args));
        arraySlotDepth = outer;
        return rendered;
    }

    function callNeedsArraySlot(fn:TypedExpr, args:Array<TypedExpr>):Bool {
        var hasTableArg = false;
        for (a in args) {
            if (a != null && dataTableStatic(a) != null)
                hasTableArg = true;
        }
        if (!hasTableArg)
            return false;
        final fun = stripCast(fn);
        final formal:Null<Array<Null<Type>>> = switch (fun.expr) {
            case TField(_, FStatic(_, cf)): formalArgsOf(cf.get());
            case TField(_, FInstance(_, _, cf)): formalArgsOf(cf.get());
            case TField(_, FClosure(_, cf)): formalArgsOf(cf.get());
            case _: null;
        };
        if (formal == null)
            Context.error("data table argument at a call site with no formal parameter typing; cannot decide the Array.from conversion", Context.currentPos());
        for (i in 0...args.length) {
            if (args[i] != null && dataTableStatic(args[i]) != null && i < formal.length && isArraySlotType(formal[i]))
                return true;
        }
        return false;
    }

    function formalArgsOf(cf:ClassField):Null<Array<Null<Type>>> {
        return switch (cf.type) {
            case TLazy(f): formalArgsOfType(f());
            case TFun(fargs, _): [for (a in fargs) a.t];
            case _: null;
        };
    }

    function formalArgsOfType(t:Type):Null<Array<Null<Type>>> {
        return switch (t) {
            case TFun(fargs, _): [for (a in fargs) a.t];
            case _: null;
        };
    }

    function field(subj:TypedExpr, fa:FieldAccess):String {
        switch (fa) {
            case FStatic(c, cf):
                final cls = c.get();
                notePrivateAccess(cls, cf.get());
                final rendered = staticRef(cls, cf.get().name);
                if (!DataTableHelper.isDataTableField(cf.get()) || RuntimeResidents.isResident(cls.module))
                    return rendered;
                // Conversion at the site: the table emits as Int32Array, and
                // only a slot typed Array<T> gets an Array.from copy. A use
                // outside any classified slot is a compile error, so a silent guess is
                // impossible (length and index reads lower directly and
                // never reach this branch).
                if (arraySlotDepth > 0)
                    return "Array.from(" + rendered + ")";
                Context.error("data table " + cls.module + "." + cf.get().name
                    + " is consumed at a site whose slot type is not Array<T>;"
                    + " no site typing to decide the Array.from conversion", subj.pos);
                return rendered;
            case FEnum(en, ef):
                final enumDef = en.get();
                if (isValueEnum(enumDef)) {
                    // Widen the const member to the full enum union so TS CFA
                    // cannot narrow a for-unrolled `const x: E = E.Member` to
                    // the single discriminant member (TS2339/TS2367, B1-B4).
                    final enumLocal = imports.valueName(enumDef.module, enumDef.name);
                    return "(" + enumLocal + "." + ef.name + " as " + enumLocal + ")";
                }
                // A payload enum lowers to a type union with no runtime
                // binding: the object literal is the value, and the enum name
                // appears only as the cast type, so the reference is type-only.
                final enumLocal = imports.typeName(enumDef.module, enumDef.name);
                return "({ kind: \"" + ef.name + "\" } as " + enumLocal + ")";
            case FInstance(owner, _, cf):
                final name = cf.get().name;
                notePrivateAccess(owner.get(), cf.get());
                final getterProperty = getterOnlyPropertyName(owner.get(), name);
                if (getterProperty != null)
                    return expr(subj) + "." + getterProperty;
                return instanceFieldRead(subj, name);
            case FAnon(cf):
                final name = cf.get().name;
                return instanceFieldRead(subj, name);
            case FDynamic(name):
                if ((name == "length" || name == "get_length") && isStringBuf(subj)) {
                    return expr(subj) + '.join("").length';
                }
                return fail(subj, "dynamic field access has no lowering: " + name);
            case FClosure(_):
                return fail(subj, "function value has no lowering (V08)");
        }
    }

    function instanceFieldRead(subj:TypedExpr, name:String):String {
        final target = stripCast(subj);
        if ((name == "high" || name == "low") && isFpHelperInt64Halves(target))
            return expr(target) + "." + name;
        switch (target.expr) {
            case TLocal(v) if (name == "length" && boundSubst.exists(v.id)):
                return boundSubst.get(v.id);
            case _:
        }
        if (name == "length") {
            final table = dataTableStatic(target);
            if (table != null)
                return staticRef(table.cls, table.name) + ".length";
        }
        final folded = foldedExceptionMessage(target, name);
        if (folded != null)
            return folded;
        final base = expr(subj);
        // The receiver's rendered TypeScript type still includes null
        // while Haxe reads the member straight off it: both runtimes throw
        // on a null receiver, so the assertion only restates the Haxe
        // type and satisfies the strict reading.
        // (NullableReceiverUnwrap)
        if (PolicyQueries.isNullableType(subj.t) && !StringTools.endsWith(base, "!"))
            return base + "!." + name;
        return base + "." + name;
    }

    /**
        Renders a receiver for a member call or an element-access base.
        When the receiver's Haxe type still includes null while Haxe reads
        the member straight off it, both runtimes throw on a null receiver,
        so the assertion only restates what Haxe guarantees. (NullableReceiverUnwrap,
        call and element-access variants)
    **/
    function receiverText(subj:TypedExpr):String {
        final base = expr(subj);
        if (PolicyQueries.isNullableType(subj.t) && !StringTools.endsWith(base, "!"))
            return base + "!";
        return base;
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
            final field = ValueTypeSupport.memberField(valueType, name);
            return field == null ? name : imports.functionRef(valueType.module, name, field.isPublic);
        }
        final markedField = findStaticField(cls, name);
        if (markedField != null && StaticFunctionMarkers.isMarked(markedField)) {
            final emitted = TsMarkedNames.emittedName(cls.module, cls.name, name);
            return imports.functionRef(cls.module, emitted, markedField.isPublic);
        }
        final path = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
        switch (path) {
            case "String":
                return "String." + name;
            case "Math":
                if (name == "NaN")
                    return "Number.NaN";
                if (name == "isNaN")
                    return "Number.isNaN";
                if (name == "POSITIVE_INFINITY")
                    return "Infinity";
                if (name == "NEGATIVE_INFINITY")
                    return "-Infinity";
                return "Math." + name;
            case "Std":
                if (name == "int")
                    return "Math.trunc";
                if (name == "string")
                    return "String";
                if (name == "parseFloat")
                    return "Number.parseFloat";
                if (name == "parseInt")
                    return "Number.parseInt";
                return "Std." + name;
            case "haxe.io.FPHelper":
                // stdlib/05: the bit conversions live in the runtime module.
                imports.runtime(name);
                return name;
            case _ if (TsTestBinding.isTestExtern(cls)):
                imports.runtimeTest("Test");
                return "Test." + name;
            case "std.SortedMap":
                // The sorted resident owns the factory functions; the
                // extern's `builder` maps onto the map flavor.
                imports.runtime("SortedTable");
                return "SortedTable." + (name == "builder" ? "mapBuilder" : name);
            case "std.SortedSet":
                imports.runtime("SortedTable");
                return "SortedTable." + (name == "builder" ? "setBuilder" : name);
            case "std.UStringRT":
                imports.runtime("UString");
                return "UString." + name;
            case "std.Graphemes":
                imports.runtime("Graphemes");
                return "Graphemes." + name;
            case _:
                if (TsTestBinding.isTestExtern(cls)) {
                    imports.runtimeTest("Test");
                    return "Test." + name;
                }
                if (cls.module == "std.SortedMap") {
                    imports.runtime("SortedTable");
                    return "SortedTable." + (name == "builder" ? "mapBuilder" : name);
                }
                if (cls.module == "std.SortedSet") {
                    imports.runtime("SortedTable");
                    return "SortedTable." + (name == "builder" ? "setBuilder" : name);
                }
                if (cls.module == "std.UStringRT") {
                    imports.runtime("UString");
                    return "UString." + name;
                }
                if (cls.module == "std.Graphemes") {
                    imports.runtime("Graphemes");
                    return "Graphemes." + name;
                }
                for (field in cls.statics.get()) {
                    if (field.name == name && DataTableHelper.isDataTableField(field)) {
                        return name;
                    }
                }
                if (cls.module == "std.Fs" || cls.module == "std.Env") {
                    Context.error("std.Fs and std.Env statics lower at their call site; a bare reference has no lowering", Context.currentPos());
                }
                if (cls.module != "" && StringTools.endsWith(cls.name, "_Impl_")) {
                    // A sub-type abstract's non-inline static (for example
                    // `FontId.of`) lowers to the synthetic implementation's
                    // `_Impl_`. The call site names that symbol, so
                    // compileClassImpl must not drop the referenced `_Impl_`
                    // even though ordinary synthetic impls never emit.
                    Compiler.referencedImplModules.set(cls.module, true);
                }
                final staticLocal = imports.valueName(cls.module, cls.name);
                return staticLocal + "." + name;
        }
    }

    function findStaticField(cls:ClassType, name:String):Null<ClassField> {
        return PolicyQueries.findStaticField(cls, name);
    }

    function typeExpr(t:ModuleType):String {
        switch (t) {
            case TClassDecl(c):
                final cls = c.get();
                if (cls.pack.length == 0 && (cls.name == "String" || cls.name == "Math")) {
                    return cls.name;
                }
                if (TsTestBinding.isTestExtern(cls)) {
                    imports.runtimeTest("Test");
                    return "Test";
                }
                return imports.valueName(cls.module, cls.name);
                Context.error("type expression has no value lowering: " + cls.name, Context.currentPos());
                return null;
            case TEnumDecl(e):
                final en = e.get();
                return imports.valueName(en.module, en.name);
                Context.error("enum type expression has no value lowering: " + en.name, Context.currentPos());
                return null;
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
        return stdStringType(arg.t, expr(arg), inConcat, arg);
    }

    function stdIsOfType(args:Array<TypedExpr>):String {
        final target = TypeCheckHelper.classOfTypeExpr(args[1]);
        if (target == null) {
            Context.error("Std.isOfType requires a class type expression", args[1].pos);
            return "false";
        }
        final known = TypeCheckHelper.knownIsOfType(args[0], target);
        if (known != null) {
            return known ? "true" : "false";
        }
        if (target.isInterface) {
            Context.error("Std.isOfType interface checks require a statically typed implementor on the TypeScript target", args[1].pos);
            return "false";
        }
        return expr(args[0]) + " instanceof " + expr(args[1]);
    }

    function stdStringType(t:Type, value:String, inConcat:Bool, origin:TypedExpr, depth:Int = 0):String {
        return switch (PolicyQueries.stdStringCategory(t)) {
            case IsString: value;
            case IsArray(element):
                final index = depth == 0 ? "i" : "i" + depth;
                final item = stdStringType(element, value + "[" + index + "]!", true, origin, depth + 1);
                '(() => { let out = "["; const n = ${value}.length; for (let ${index} = 0; ${index} < n; ${index} += 1) { if (${index} > 0) { out += ", "; } out += ${item}; } out += "]"; return out; })()';
            case IsSortedSet(element):
                final index = depth == 0 ? "i" : "i" + depth;
                final item = stdStringType(element, value + ".at(" + index + ")", true, origin, depth + 1);
                '(() => { let out = "["; const n = ${value}.size(); for (let ${index} = 0; ${index} < n; ${index} += 1) { if (${index} > 0) { out += ", "; } out += ${item}; } out += "]"; return out; })()';
            case IsSortedMap(key, val):
                final index = depth == 0 ? "i" : "i" + depth;
                final itemKey = stdStringType(key, value + ".keyAt(" + index + ")", true, origin, depth + 1);
                final itemVal = stdStringType(val, value + ".valueAt(" + index + ")", true, origin, depth + 1);
                final item = itemKey + " + \"=\" + " + itemVal;
                '(() => { let out = "{"; const n = ${value}.size(); for (let ${index} = 0; ${index} < n; ${index} += 1) { if (${index} > 0) { out += ", "; } out += ${item}; } out += "}"; return out; })()';
            case IsHashMap(_, _): '"{}"';
            case IsRecordLike: value + ".toString()";
            case IsInstanceToString: value + ".toString()";
            case IsMarkedAbstract(abs):
                final toString = ValueTypeSupport.memberField(abs, "toString");
                toString == null ? (inConcat ? value : "String(" + value + ")") : imports.functionRef(abs.module, "toString", toString.isPublic)
                + "("
                + value
                + ")";
            case IsFloat: runtimeFloatString(value, inConcat);
            case IsInt | IsBool:
                inConcat ? value : "String(" + value + ")";
            case IsTypeParameter:
                inConcat ? value : "String(" + value + ")";
            case IsReadOnlyArray(underlying):
                stdStringType(underlying, value, inConcat, origin, depth);
            case IsParameterlessEnum(_): value + ".kind";
            case IsCyclicEnum(en): cyclicEnumString(en, value, inConcat, origin);
            case IsPayloadEnum(en): payloadEnumString(en, value, inConcat, origin);
            case IsNull | IsUnsupported:
                Context.error("Std.string accepts scalars, enum values, records, and arrays of them only", origin.pos);
                null;
        };
    }

    function runtimeFloatString(value:String, inConcat:Bool):String {
        // The resident is only referenced on the non-concat arm; registering
        // it for the concat arm emits an import nothing uses.
        if (inConcat)
            return value;
        imports.runtime("formatFloatRuntime");
        return "formatFloatRuntime(" + value + ")";
    }

    function hasInstanceToString(cls:ClassType):Bool {
        return PolicyQueries.hasInstanceToString(cls);
    }

    function cyclicEnumString(en:EnumType, value:String, inConcat:Bool, origin:TypedExpr):String {
        final existing = enumStringNaming.existing(en);
        if (existing != null)
            return existing + "(" + value + ")";
        final name = enumStringNaming.open(en, "stdString" + en.name);
        final body = payloadEnumString(en, "v", false, origin);
        enumStringNaming.close(en);
        return '(() => { function ${name}(v: ${en.name}): string { return ${body}; } return ${name}(${value}); })()';
    }

    function payloadEnumString(en:EnumType, value:String, inConcat:Bool, origin:TypedExpr):String {
        final fields = [for (ef in en.constructs) ef];
        fields.sort((a, b) -> Reflect.compare(a.index, b.index));
        // A switch arm has already narrowed the value to one variant; a full
        // `kind ===` chain would compare the narrowed literal against every
        // other variant (TS2367) and narrow the tail to never (TS2339).
        // Emit only the active variant's arm.
        final narrowed = narrowedVariantFor(origin);
        var out = "";
        var emitted = false;
        for (i in 0...fields.length) {
            final ef = fields[i];
            if (narrowed != null && ef.name != narrowed)
                continue;
            final args = switch (ef.type) {
                case TFun(a, _): a;
                case _: [];
            };
            var arm = '"${ef.name}"';
            if (args.length > 0) {
                // Parameterized variants cast through interfaces (e.g. `(v as Ring)`)
                // that live in the enum's own module; cross-module files need them
                // imported. TsImports.add skips the enum's own module automatically.
                imports.type(en.module, ef.name);
                var body = '"${ef.name}(';
                for (j in 0...args.length)
                    body += (j == 0 ? "" : ' + ", ') + args[j].name
                        + '=" + '
                        + stdStringType(args[j].t, "(" + value + " as " + ef.name + ")." + args[j].name, true, origin, 0);
                arm = "(" + body + ' + ")")';
            }
            out = emitted ? value + '.kind === "${ef.name}" ? ${arm} : ${out}' : arm;
            emitted = true;
        }
        return out;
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
        final hex = "((" + valueText + ") >>> 0).toString(16).toUpperCase()";
        return digits == null ? hex : hex + ".padStart(" + expr(digits) + ", \"0\")";
    }

    function isNegativeIntLiteral(e:TypedExpr):Bool {
        return ExpressionPredicates.isNegativeIntLiteral(e);
    }

    function isNullExpr(e:TypedExpr):Bool {
        return ExpressionPredicates.isNullExpr(e);
    }

    /** Routes calls on a marked abstract implementation to its erased API. */
    function valueTypeCall(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        switch (stripWrap(fn).expr) {
            case TField(_, FStatic(c, cf)):
                final abs = ValueTypeSupport.markedAbstractOfClass(c.get());
                if (abs == null)
                    return null;
                final field = cf.get();
                if (field.name == "_new") {
                    if (args.length == 0)
                        return abs.name;
                    if (ValueTypeSupport.constructorThrows(abs)) {
                        final constructor = ValueTypeSupport.constructorName(abs);
                        imports.functionRef(abs.module, constructor, true);
                        return constructor + "(" + expr(args[0]) + ")";
                    }
                    return expr(args[0]);
                }
                return imports.functionRef(abs.module, field.name, field.isPublic) + "(" + [for (a in args) expr(a)].join(", ") + ")";
            case TField(subj, FInstance(_, _, cf)) | TField(subj, FAnon(cf)):
                final abs = ValueTypeSupport.markedAbstractOfType(subj.t);
                if (abs == null)
                    return null;
                final field = cf.get();
                return imports.functionRef(abs.module, field.name, field.isPublic)
                    + "("
                    + ([expr(subj)].concat([for (a in args) expr(a)])).join(", ")
                    + ")";
            case _:
        }
        return null;
    }

    function call(fn:TypedExpr, args:Array<TypedExpr>):String {
        final int64CallText = int64Call(fn, args);
        if (int64CallText != null)
            return int64CallText;
        final wrapperCall = valueTypeCall(fn, args);
        if (wrapperCall != null)
            return wrapperCall;
        switch (fn.expr) {
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "alloc" && args.length == 1):
                return "new Uint8Array(" + expr(args[0]) + ")";
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "ofString" && args.length == 1):
                return "new TextEncoder().encode(" + expr(args[0]) + ")";
            case TField(_, FStatic(c, cf)) if (c.get().module == "haxe.io.Bytes" && cf.get().name == "concat" && args.length == 2):
                return "((a, b) => { const r = new Uint8Array(a.length + b.length); r.set(a, 0); r.set(b, a.length); return r; })("
                    + expr(args[0])
                    + ", "
                    + expr(args[1])
                    + ")";
            case TField(_, FStatic(c, cf)) if (c.get().module == "Std" && cf.get().name == "string" && args.length == 1):
                return stdString(args[0], false);
            case TField(_, FStatic(c, cf)) if (c.get().module == "Std" && cf.get().name == "isOfType" && args.length == 2):
                return stdIsOfType(args);
            case TField(subj, FInstance(_, _, cf)) if (cf.get().name == "get_message" && args.length == 0):
                final folded = foldedExceptionMessage(stripCast(subj), "get_message");
                if (folded != null) {
                    return folded;
                }
            case TField(subj, FStatic(c, cf)):
                final cls = c.get();
                final fName = cf.get().name;
                if (cls.pack.length == 0 && cls.name == "StringTools" && fName == "hex") {
                    return stringToolsHex(args);
                }
                if (cls.pack.length == 0 && cls.name == "StringTools" && fName == "trim" && args.length == 1) {
                    return expr(args[0]) + ".trim()";
                }
                if (cls.pack.length == 0
                    && cls.name == "StringTools"
                    && (fName == "startsWith" || fName == "endsWith")
                    && args.length == 2) {
                    final recv = expr(args[0]);
                    final needsAssert = argCarriesNull(args[0]);
                    return (needsAssert && !StringTools.endsWith(recv, "!") ? recv + "!" : recv) + "." + fName + "(" + expr(args[1]) + ")";
                }
                if (cls.pack.length == 0 && cls.name == "StringTools") {
                    // StringTools statics without a native JS/String inline
                    // lowering (lpad, rpad, ltrim, rtrim, replace, ...) route
                    // into the runtime module, mirroring the Kotlin target.
                    // The inline-lowered ones (hex, trim, startsWith,
                    // endsWith) are handled before this point.
                    imports.runtime("StringTools");
                    return "StringTools." + fName + "(" + [for (a in args) expr(a)].join(", ") + ")";
                }
                if (cls.pack.length == 0 && cls.name == "String" && fName == "fromCharCode" && args.length == 1) {
                    // Haxe's fromCharCode takes a scalar; a supplementary scalar
                    // encodes as its surrogate pair. JS String.fromCharCode
                    // truncates to the low 16 bits, so the pair goes through
                    // String.fromCodePoint. (FromCharCodeScalar)
                    final rendered = expr(args[0]);
                    final needsAssert = argCarriesNull(args[0]);
                    return "String.fromCodePoint(" + (needsAssert && !StringTools.endsWith(rendered, "!") ? "(" + rendered + ")!" : rendered) + ")";
                }
                if (cls.pack.length == 0 && cls.name == "Lambda" && fName == "has" && args.length == 2) {
                    return expr(args[0]) + ".includes(" + expr(args[1]) + ")";
                }
                if (cls.module == "Std" && (fName == "parseFloat" || fName == "parseInt") && args.length == 1) {
                    final s = expr(args[0]);
                    if (fName == "parseFloat")
                        return
                            "((s) => { let a = 0, z = s.length; while (a < z) { const c = s.charCodeAt(a); if (c === 32 || (c >= 9 && c <= 13)) { a++; } else { break; } } while (z > a) { const c = s.charCodeAt(z - 1); if (c === 32 || (c >= 9 && c <= 13)) { z--; } else { break; } } let i = a; const c0 = s.charCodeAt(i); if (c0 === 43 || c0 === 45) { i++; } let before = 0; while (i < z) { const c = s.charCodeAt(i); if (c >= 48 && c <= 57) { i++; before++; } else { break; } } let after = 0; if (i < z && s.charCodeAt(i) === 46) { i++; while (i < z) { const c = s.charCodeAt(i); if (c >= 48 && c <= 57) { i++; after++; } else { break; } } } let ok = before > 0 || after > 0; if (ok && i < z) { const e = s.charCodeAt(i); if (e === 101 || e === 69) { i++; const c1 = s.charCodeAt(i); if (c1 === 43 || c1 === 45) { i++; } let m = 0; while (i < z) { const c = s.charCodeAt(i); if (c >= 48 && c <= 57) { i++; m++; } else { break; } } ok = m > 0; } else { ok = false; } } return ok && i === z ? Number.parseFloat(s.substring(a, z)) : Number.NaN; })("
                            + s
                            + ")";
                    final body = "let a = 0, z = s.length; while (a < z) { const c = s.charCodeAt(a); if (c === 32 || (c >= 9 && c <= 13)) { a++; } else { break; } } while (z > a) { const c = s.charCodeAt(z - 1); if (c === 32 || (c >= 9 && c <= 13)) { z--; } else { break; } } let i = a; const c0 = s.charCodeAt(i); if (c0 === 43 || c0 === 45) { i++; } let radix = 10; if (i + 1 < z && s.charCodeAt(i) === 48 && (s.charCodeAt(i + 1) === 120 || s.charCodeAt(i + 1) === 88)) { i += 2; radix = 16; } const st = i; while (i < z) { const c = s.charCodeAt(i); if ((c >= 48 && c <= 57) || (radix === 16 && ((c >= 97 && c <= 102) || (c >= 65 && c <= 70)))) { i++; } else { break; } } if (i === st || i !== z) { return null; } const n = Number.parseInt(s.substring(a, z), radix); if (n >= -2147483648 && n <= 2147483647) { return n; } return null;";
                    if (activeLoopParseHoists != null) {
                        var helperName:Null<String> = null;
                        for (h in activeLoopParseHoists)
                            if (h.declaration.indexOf("const ") == 0)
                                helperName = h.name;
                        if (helperName == null) {
                            // Sibling loops each start a fresh hoist list, so
                            // name the helper uniquely per field render; the
                            // first keeps the historical `parseHexCode` shape.
                            parseHelperOrdinal++;
                            helperName = parseHelperOrdinal == 1
                                ? "parseHexCode"
                                : "parseHexCode" + parseHelperOrdinal;
                            activeLoopParseHoists.push({
                                name: helperName,
                                declaration: "const " + helperName + " = (s: string): number | null => { " + body + " };"
                            });
                        }
                        return helperName + "(" + s + ")";
                    }
                    return "((s) => { " + body + " })(" + s + ")";
                }
                if (cls.module == "Math" && fName == "isNaN" && args.length == 1)
                    return "Number.isNaN(" + expr(args[0]) + ")";
                if (cls.module == "Math" && fName == "isFinite" && args.length == 1)
                    return "Number.isFinite(" + expr(args[0]) + ")";
                if (cls.module == "String" && fName == "fromCharCode" && args.length == 1)
                    // Haxe's fromCharCode takes a scalar (haxe/std/String.hx:168-174),
                    // so a supplementary scalar encodes as its surrogate pair. The
                    // JavaScript builtin of that name keeps sixteen bits, which
                    // drops the high surrogate; fromCodePoint carries the same
                    // values for the BMP and encodes the pair above it. (FromCharCodeScalar)
                    return "String.fromCodePoint(" + expr(args[0]) + ")";
                if (cls.module == "std.UStringPlatform") {
                    // Cursor primitives of the resident UString walk, inlined
                    // per call: a cursor is a UTF-16 unit index here, so end
                    // is the unit length and codePointAt combines surrogate
                    // pairs. Business code never reaches these; it calls
                    // std.UString.
                    switch (fName) {
                        case "end":
                            return expr(args[0]) + ".length";
                        case "codeAt":
                            return expr(args[0]) + ".codePointAt(" + expr(args[1]) + ")!";
                        case "advance":
                            return "(" + expr(args[1]) + " + (" + expr(args[0]) + ".codePointAt(" + expr(args[1]) + ")! > 0xffff ? 2 : 1))";
                        case "substringBetween":
                            return expr(args[0]) + ".substring(" + expr(args[1]) + ", " + expr(args[2]) + ")";
                        case "fromCodePoint":
                            return "String.fromCodePoint(" + expr(args[0]) + ")";
                        case _:
                    }
                }
                if (TsTestBinding.isTestPlatformExtern(cls.module)) {
                    // Host edges of the resident runtime.TestCore, inlined
                    // per call: raising is a throw, the running test id
                    // lives in the Test host of this same test entry, and
                    // plain numbers render through String. Business code
                    // never reaches these; it calls test extern.
                    if (!imports.selfResident) {
                        Context.error("test platform extern is a resident runtime primitive; business code calls test extern", fn.pos);
                    }
                    switch (fName) {
                        case "raise":
                            return "throw new Error(" + expr(args[0]) + ")";
                        case "currentTestId":
                            return "Test.currentTestIdState()";
                        case "intToString":
                            return "String(" + expr(args[0]) + ")";
                        case "floatToString":
                            return "String(" + expr(args[0]) + ")";
                        case _:
                    }
                }
                if (cls.module == "std.Fs" || cls.pack.join(".") + "." + cls.name == "std.Fs") {
                    return fsCall(fName, args, fn);
                }
                if (cls.module == "std.Env" || cls.pack.join(".") + "." + cls.name == "std.Env") {
                    return envCall(fName, args, fn);
                }
                if (cls.module == "std.Process" || cls.pack.join(".") + "." + cls.name == "std.Process") {
                    return processCall(fName, args, fn);
                }
                if ((cls.name == "Functional"
                    || cls.name == "__functional_shim"
                    || cls.module == "std.Functional"
                    || cls.pack.join(".") + "." + cls.name == "std.Functional")
                    && fName == "sortedBy") {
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
                        return expr(receiver) + ".slice().sort((_a, _b) => { const _ka = " + keyA + "; const _kb = " + keyB
                            + "; return _ka < _kb ? -1 : (_ka > _kb ? 1 : 0); })";
                    }
                }
                if ((cls.name == "Functional"
                    || cls.name == "__functional_shim"
                    || cls.module == "std.Functional"
                    || cls.pack.join(".") + "." + cls.name == "std.Functional")
                    && fName == "sumOfFloat"
                    && args.length == 2) {
                    final receiver = args[0];
                    final func = unwrapLambda(args[1]);
                    if (func != null && func.args.length == 1) {
                        final paramVar = func.args[0].v;
                        final bodyExpr = lambdaBody(func.expr);
                        subst.set(paramVar.id, "_acc");
                        final valueExpr = expr(bodyExpr);
                        subst.remove(paramVar.id);
                        return expr(receiver) + ".reduce((_sum, _acc) => _sum + " + valueExpr + ", 0)";
                    }
                }
                if ((cls.name == "Functional"
                    || cls.name == "__functional_shim"
                    || cls.module == "std.Functional"
                    || cls.pack.join(".") + "." + cls.name == "std.Functional")
                    && fName == "forEach"
                    && args.length == 2) {
                    return expr(args[0]) + ".forEach(" + expr(args[1]) + ")";
                }
            case _:
        }
        final rendered = callArgTexts(fn, args).join(", ");
        final inlineMapCall = mapHasOwnPropertyCall(fn, args);
        if (inlineMapCall != null) {
            return inlineMapCall;
        }
        switch (fn.expr) {
            case TCast(inner, _):
                return call(inner, args);
            case TField(subj, FDynamic(name)) if ((name == "length" || name == "get_length") && isStringBuf(subj)):
                return expr(subj) + '.join("").length';
            case TField(subj, FInstance(owner, _, cf)):
                final name = cf.get().name;
                final getterProperty = getterOnlyPropertyName(owner.get(), name);
                if (getterProperty != null && args.length == 0)
                    return receiverText(subj) + "." + getterProperty;
                if (isStringSubject(subj)) {
                    if (name == "toLowerCase")
                        return expr(subj) + ".toLowerCase()";
                    if (name == "toUpperCase")
                        return expr(subj) + ".toUpperCase()";
                }
                if (isArraySubject(subj) && (name == "pop" || name == "shift") && args.length == 0) {
                    return "(" + expr(subj) + "." + name + "() ?? null)";
                }
                if (isMapType(subj.t)) {
                    imports.runtime("dictKey");
                    if (name == "exists" && args.length == 1)
                        return expr(subj) + ".has(dictKey(" + expr(args[0]) + "))";
                    if (name == "get" && args.length == 1)
                        // haxe.ds.Map.get carries the Null<V> type, so
                        // an absent key reads as null. The native Map reads it
                        // as undefined, and the target compares null with the
                        // strict operators, so the lookup normalizes the
                        // absent key here. A later null comparison then
                        // matches, and a value that never passes a comparison
                        // still carries null into string conversion, variant
                        // switching, and table storage.
                        return "(" + expr(subj) + ".get(dictKey(" + expr(args[0]) + ")) ?? null)";
                    if (name == "set" && args.length == 2)
                        return expr(subj) + ".set(dictKey(" + expr(args[0]) + "), " + expr(args[1]) + ")";
                    // The native Map deletes a key through delete. The Haxe
                    // member name remove carries the same type (returns
                    // whether the key was present).
                    if (name == "remove" && args.length == 1)
                        return expr(subj) + ".delete(dictKey(" + expr(args[0]) + "))";
                    // The native Map clears through clear, matching the Haxe
                    // member.
                    if (name == "clear" && args.length == 0)
                        return expr(subj) + ".clear()";
                    // The remaining members have no native Map equivalent or
                    // are rejected by the subset: iteration over a Map is V01
                    // IteratorLoop, and the native Map string form is not the
                    // Haxe form.
                    if (name == "keys" || name == "iterator" || name == "keyValueIterator")
                        return fail(subj, "map " + name + " has no translation: iteration over haxe.ds.Map is rejected by V01 IteratorLoop");
                    if (name == "copy")
                        return fail(subj, "map copy has no translation: haxe.ds.Map.copy has no native Map equivalent");
                    if (name == "toString")
                        return fail(subj, "map toString has no translation: the native Map string form is not the Haxe form");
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
                        return expr(subj) + '.join("")';
                    }
                    if (name == "get_length" || name == "length") {
                        return expr(subj) + '.join("").length';
                    }
                }
                final folded = constantAsciiFold(subj, name, args);
                if (folded != null) {
                    return folded;
                }
                // stdlib/01: Bytes.get(i) is a Uint8Array index read.
                if (name == "get" && isBytes(stripCast(subj))) {
                    return expr(subj) + "[" + expr(args[0]) + "]!";
                }
                if (name == "set" && args.length == 2 && isBytes(stripCast(subj))) {
                    return expr(subj) + "[" + expr(args[0]) + "] = " + expr(args[1]);
                }
                if (name == "blit" && args.length == 4 && isBytes(stripCast(subj))) {
                    return expr(subj) + ".set(" + expr(args[1]) + ".subarray(" + expr(args[2]) + ", " + expr(args[2]) + " + " + expr(args[3]) + "), "
                        + expr(args[0]) + ")";
                }
                if (name == "fill" && args.length == 3 && isBytes(stripCast(subj))) {
                    return expr(subj) + ".fill(" + expr(args[2]) + ", " + expr(args[0]) + ", " + expr(args[0]) + " + " + expr(args[1]) + ")";
                }
                if (name == "sub" && args.length == 2 && isBytes(stripCast(subj))) {
                    return expr(subj) + ".slice(" + expr(args[0]) + ", " + expr(args[0]) + " + " + expr(args[1]) + ")";
                }
                if (name == "getString" && args.length == 2 && isBytes(stripCast(subj))) {
                    return "new TextDecoder().decode("
                        + expr(subj)
                        + ".subarray("
                        + expr(args[0])
                        + ", "
                        + expr(args[0])
                        + " + "
                        + expr(args[1])
                        + "))";
                }
                if (name == "charCodeAt" && isStringSubject(subj) && args.length == 1) {
                    // stdlib/15: charCodeAt's NaN sentinel must become null.
                    // A pure subject and index may be rendered twice: both
                    // evaluations have the same value and no observable effect,
                    // so this remains an expression and introduces no closure.
                    // Anything less restricted is evaluated once by readUnit;
                    // an expression-only lowering has no let binding with which
                    // to preserve that guarantee.
                    final subjectText = expr(subj);
                    final indexText = expr(args[0]);
                    if (isPureReadUnitOperand(subj) && isPureReadUnitOperand(args[0])) {
                        return "(Number.isNaN("
                            + subjectText
                            + ".charCodeAt("
                            + indexText
                            + ")) ? null : "
                            + subjectText
                            + ".charCodeAt("
                            + indexText
                            + "))!";
                    }
                    imports.runtime("readUnit");
                    return "readUnit(" + subjectText + ", " + indexText + ")!";
                }
                if (name == "substring" && isStringSubject(subj)) {
                    // The haxe typer passes a synthesized null for an
                    // omitted ?endIndex; String.prototype.substring
                    // coerces that null to 0 and swaps the bounds, so
                    // the null argument is dropped and the platform
                    // one-argument overload carries the suffix call.
                    final endOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    if (endOmitted) {
                        return expr(subj) + ".substring(" + expr(args[0]) + ")";
                    }
                }
                if (name == "substr" && isStringSubject(subj)) {
                    // The same synthesized null arrives for an omitted
                    // ?len; String.prototype.substr types its length
                    // parameter as number, and a null argument fails
                    // strict typechecking, so the null is dropped and
                    // the one-argument overload carries the suffix call
                    // (features/08 ruling 8).
                    final lenOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    if (lenOmitted) {
                        return expr(subj) + ".substr(" + expr(args[0]) + ")";
                    }
                }
                if (name == "copy" && isArraySubject(subj) && args.length == 0) {
                    // Haxe Array.copy has no JavaScript prototype equivalent;
                    // slice preserves a shallow copy and its mutable array type.
                    return expr(subj) + ".slice()";
                }
                if (name == "slice" && isArraySubject(subj) && (args.length == 1 || args.length == 2)) {
                    // The haxe typer passes a synthesized null for an omitted
                    // ?end. Array.prototype.slice coerces that null to 0, so
                    // the two-argument form returns the empty array where Haxe
                    // reads the omitted end as the length. The null is dropped
                    // and the one-argument prototype overload carries the
                    // suffix call, exactly as the substring and substr
                    // lowerings drop their own omitted bound. Every other
                    // Haxe bound already agrees with the prototype slice: a
                    // negative bound counts from the end, a bound past the
                    // length clamps to it, and an end that reaches the start
                    // or passes it yields the empty array.
                    // (ArraySliceClamping)
                    final endOmitted = args.length < 2 || switch (stripWrap(args[1]).expr) {
                        case TConst(TNull): true;
                        case _: false;
                    };
                    if (endOmitted) {
                        return expr(subj) + ".slice(" + expr(args[0]) + ")";
                    }
                }
                if (name == "insert" && isArraySubject(subj) && args.length == 2) {
                    // Haxe Array.insert(pos, x) has no JS prototype
                    // equivalent; splice inserts in place.
                    return expr(subj) + ".splice(" + expr(args[0]) + ", 0, " + expr(args[1]) + ")";
                }
                if (name == "remove" && isArraySubject(subj) && args.length == 1) {
                    // Haxe Array.remove(x) removes the first occurrence and
                    // reports whether it was present. TS has no Array.remove;
                    // splice by the first indexOf match, receiver read once.
                    return "(() => { const _a = " + expr(subj) + "; const i = _a.indexOf(" + expr(args[0]) + "); if (i >= 0) { _a.splice(i, 1); return true; } return false; })()";
                }
                if ((name == "indexOf" || name == "lastIndexOf") && (isStringSubject(subj) || isArraySubject(subj)) && args.length == 2) {
                    // The same synthesized null arrives for an omitted
                    // ?pos, on String and on Array; both prototype
                    // methods type the position parameter as number, so
                    // a null argument fails strict typechecking, and the
                    // prototype coerces it to 0, which turns an omitted
                    // lastIndexOf start index into a search that stops at
                    // index 0. Dropping the null selects the
                    // one-argument overload: indexOf searches from the
                    // start and lastIndexOf from the last element index,
                    // which is what the haxe std rule does with the
                    // omitted argument (features/08 ruling 8).
                    switch (stripWrap(args[1]).expr) {
                        case TConst(TNull):
                            return expr(subj) + "." + name + "(" + callArgTexts(fn, [args[0]]).join(", ") + ")";
                        case _:
                    }
                }
                return receiverText(subj) + "." + name + "(" + rendered + ")";
            case TField(subj, FStatic(c, cf)):
                final cls = c.get();
                final fName = cf.get().name;

                if (cls.module == "runtime.SortedTable" && fName == "mapBuilder") {
                    return "SortedTable.mapBuilder<" + types.of(kTypeOf(fn)) + ", " + types.of(vTypeOf(fn)) + ">(" + rendered + ")";
                }
                if (cls.module == "runtime.SortedTable" && fName == "setBuilder") {
                    return "SortedTable.setBuilder<" + types.of(kTypeOf(fn)) + ">(" + rendered + ")";
                }
                if ((cls.module == "std.SortedMap" || cls.pack.join(".") + "." + cls.name == "std.SortedMap") && fName == "builder") {
                    // Explicit type arguments: the annotated Haxe local
                    // does not reach the emitted declaration.
                    return "SortedTable.mapBuilder<" + types.of(kTypeOf(fn)) + ", " + types.of(vTypeOf(fn)) + ">(" + sortedComparator(kTypeOf(fn), fn.pos)
                        + ")";
                }
                if ((cls.module == "std.SortedSet" || cls.pack.join(".") + "." + cls.name == "std.SortedSet") && fName == "builder") {
                    return "SortedTable.setBuilder<" + types.of(kTypeOf(fn)) + ">(" + sortedComparator(kTypeOf(fn), fn.pos) + ")";
                }
                return staticRef(c.get(), cf.get().name) + "(" + rendered + ")";
            case TField(_, FEnum(en, ef)):
                return enumConstruct(en.get(), ef, args);
            case TConst(TSuper):
                return "super(" + rendered + ")";
            case _:
                return expr(fn) + "(" + rendered + ")";
        }
    }

    /** The key type argument of a sorted builder factory call. */
    function kTypeOf(fn:TypedExpr):Null<Type> {
        // The call node may retain a lazy/aliased function type. Follow it
        // before inspecting the builder result; otherwise the generic
        // arguments disappear and TS infers mapBuilder's result as unknown.
        return switch (Context.follow(fn.t)) {
            case TFun(_, result): switch (Context.follow(result)) {
                case TInst(_, params) if (params.length > 0): params[0];
                case _: null;
            };
            case _: null;
        };
    }

    /** The value type argument of a sorted map builder factory call. */
    function vTypeOf(fn:TypedExpr):Null<Type> {
        return switch (Context.follow(fn.t)) {
            case TFun(_, result): switch (Context.follow(result)) {
                case TInst(_, params) if (params.length > 1): params[1];
                case _: null;
            };
            case _: null;
        };
    }

    // ------------------------------------------------------------------
    // Platform modules (docs/specs/stdlib/17-platform-modules.md)
    // ------------------------------------------------------------------
    static final FS_UNAVAILABLE = "std.Fs is not available on this host";

    /**
        A std.Fs static call (stdlib/17). The member lowers to one named
        arrow at the file top, one per used member, registered on the
        module context: the loader probe and the unavailability throw sit
        inside the helper body and evaluate per call, so `node:fs` still
        loads lazily and host support stays decided at the call. The call
        site lowers to a plain call of that helper, which keeps loop
        bodies free of closures (the loop-structure invariant). The file
        still gains no top-level `node:` import.
    **/
    function fsCall(name:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        final rendered = [for (a in args) expr(a)];
        final member = switch (name) {
            case "exists": "existsSync(p)";
            case "readText": 'readFileSync(p, "utf8")';
            case "writeText": 'writeFileSync(p, d, "utf8")';
            case "appendText": 'appendFileSync(p, d, "utf8")';
            case "makeDirs": "mkdirSync(p, { recursive: true })";
            case "readDir": "readdirSync(p)";
            case "isDirectory": "statSync(p).isDirectory()";
            case "deleteFile": "unlinkSync(p)";
            case "deleteTree": "rmSync(p, { recursive: true })";
            case "rename": "renameSync(p, d)";
            case _:
                Context.error("std.Fs has no lowering for member " + name, fn.pos);
                return "null";
        }
        final params = (name == "writeText" || name == "appendText" || name == "rename") ? "p: string, d: string" : "p: string";
        // The host probe goes through process.getBuiltinModule, which Node
        // and Bun expose on globalThis without a node: import, and which a
        // bare require cannot reach in ESM evaluation. The access is spelled
        // through structural aliases because the strict package stage
        // typechecks the generated tree without DOM/Node globals.
        final upper = name.charAt(0).toUpperCase() + name.substring(1);
        final retType = switch (name) {
            case "exists" | "isDirectory": ": boolean";
            case "readText": ": string";
            case "readDir": ": string[]";
            case _: ": boolean";
        };
        final retCast = switch (name) {
            case "exists" | "isDirectory": " as boolean";
            case "readText": " as string";
            case "readDir": " as string[]";
            case _: "";
        };
        final returns = (name == "writeText" || name == "appendText" || name == "makeDirs" || name == "deleteFile" || name == "deleteTree" || name == "rename") ? false : true;
        // A path that does not exist is not a directory: the predicate
        // returns false, so the host stat error never escapes. That
        // is the cross-target ruling recorded for stdlib/17 (Kotlin, Dart and
        // Rust already read a missing path as false). This catch covers only
        // the stat call; the unavailability throw above still escapes.
        // isDirectory is a non-fallible pre-checked predicate: every
        // statSync failure (missing, permission, not-a-directory) answers
        // false and never fails; existsSync is already total.
        // deleteTree removes a directory tree without following symbolic links;
        // a path that is not a directory raises the ENOTDIR code the mapping reads.
        final rawBody = (name == "isDirectory")
            ? "try { return fs.statSync(p).isDirectory(); } catch { return false; }"
            : (name == "deleteTree")
            ? "if (!fs.lstatSync(p).isDirectory()) { throw Object.assign(new Error(\"ENOTDIR: not a directory, \" + p), { code: \"ENOTDIR\" }); } fs."
                + member + "; return true;"
            : (returns ? "return fs." + member + retCast + ";" : "fs." + member + "; return true;");
        // stdlib/17: a failing read/write member maps the host failure to
        // _BoringErr carrying the normalized std.FsError kind, the
        // operation and the path; the native error text is attached for
        // display only. The pre-checked predicates exists/isDirectory keep
        // their Bool return type and stay raw.
        imports.runtime("_BoringErr");
        final kindTest = "const detail = String(e); const code = (e as { code?: string } | null)?.code;";
        function kindThrow(code:String, kind:String):String {
            return " if (code === \"" + code + "\") { throw new _BoringErr({ kind: \"" + kind + "\", operation: \"" + name
                + "\", path: p, nativeDetail: detail }, \"std/Fs.hx:0\"); }";
        }
        final body = (name == "exists" || name == "isDirectory") ? rawBody : (
            "try { " + rawBody + " } catch (e) {"
            + " " + kindTest
            + kindThrow("ENOENT", "NotFound")
            + kindThrow("ENOTDIR", "NotDirectory")
            + " if (code === \"EACCES\" || code === \"EPERM\") { throw new _BoringErr({ kind: \"PermissionDenied\", operation: \"" + name + "\", path: p, nativeDetail: detail }, \"std/Fs.hx:0\"); }"
            + kindThrow("EEXIST", "AlreadyExists")
            + " if (code === \"EINVAL\" || code === \"ENAMETOOLONG\") { throw new _BoringErr({ kind: \"InvalidInput\", operation: \"" + name + "\", path: p, nativeDetail: detail }, \"std/Fs.hx:0\"); }"
            + kindThrow("EISDIR", "IsDirectory")
            + " throw new _BoringErr({ kind: \"Other\", operation: \"" + name + "\", path: p, nativeDetail: detail }, \"std/Fs.hx:0\");"
            + " }"
        );
        // The module alias is a named structural type whose members return
        // exact values: under noUncheckedIndexedAccess an index-signature
        // record types every member as possibly undefined, and the strict
        // package stage rejects the call (TS2722).
        final moduleAlias = switch (name) {
            case "exists": "{ existsSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string) => boolean;";
            case "readText": "{ readFileSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string, options: string) => string;";
            case "writeText": "{ writeFileSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string, data: string, options: string) => void;";
            case "appendText": "{ appendFileSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string, data: string, options: string) => void;";
            case "makeDirs": "{ mkdirSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string, options: Record<string, boolean>) => unknown;";
            case "readDir": "{ readdirSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string) => string[];";
            case "isDirectory": "{ statSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string) => HostFsStat" + upper + ";";
            // Merge of integration/cutover-pin-driver: std.Fs gains deleteFile
            // and a two-param rename lowering, so the structural-alias scheme
            // needs HostFsModule aliases for both like every other member.
            case "deleteFile": "{ unlinkSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string) => void;";
            case "deleteTree": "{ lstatSync: HostFsFnLstat" + upper + "; rmSync: HostFsFn" + upper + " }; type HostFsFn" + upper
                + " = (p: string, options: Record<string, boolean>) => void; type HostFsFnLstat" + upper + " = (p: string) => HostFsLstat"
                + upper + "; type HostFsLstat" + upper + " = { isDirectory: HostFsFnLstatIsDirectory" + upper
                + " }; type HostFsFnLstatIsDirectory" + upper + " = () => boolean;";
            case "rename": "{ renameSync: HostFsFn" + upper + " }; type HostFsFn" + upper + " = (p: string, d: string) => void;";
            case _: "";
        };
        final statAlias = (name == "isDirectory")
            ? " type HostFsStat" + upper + " = { isDirectory: HostFsFnIsDirectoryStat }; type HostFsFnIsDirectoryStat = () => boolean;"
            : "";
        final helper = imports.fsHelper(name,
            "type HostFsModule"
            + upper
            + " = "
            + moduleAlias
            + "; type HostModuleLoader"
            + upper
            + " = (id: string) => unknown;"
            + statAlias
            + " const fs"
            + upper
            + " = ("
            + params
            + ")"
            + retType
            + " => { const host = globalThis as Record<string, unknown>;"
            + " const probe = (host[\"process\"] as Record<string, unknown> | undefined)?.getBuiltinModule as HostModuleLoader"
            + upper
            + " | undefined;"
            + " const fs = probe !== undefined ? probe(\"node:fs\") as HostFsModule"
            + upper
            + " : null; if (fs === null) { throw new _BoringErr({ kind: \"Unavailable\", operation: \"" + name + "\", path: p }, \"std/Fs.hx:0\"); } "
            + body
            + " };");
        return helper + "(" + rendered.join(", ") + ")";
    }

    /**
        A std.Env static call (stdlib/17). A browser host maps to
        localStorage (missing key null, the direct Null<String> match); a
        node host maps to process.env with `?? null` for an absent entry.
    **/
    function envCall(name:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        final rendered = [for (a in args) expr(a)];
        switch (name) {
            case "get":
                return
                    "((k) => { if (typeof localStorage !== \"undefined\" && localStorage !== null) { return localStorage.getItem(k); } return (typeof process !== \"undefined\" && process.env ? process.env[k] : null) ?? null; })("
                    + rendered[0]
                    + ")";
            case "set":
                return
                    "((k, v) => { if (typeof localStorage !== \"undefined\" && localStorage !== null) { localStorage.setItem(k, v); return; } if (typeof process !== \"undefined\" && process.env) { process.env[k] = v; } })("
                    + rendered[0]
                    + ", "
                    + rendered[1]
                    + ")";
            case "remove":
                return
                    "((k) => { if (typeof localStorage !== \"undefined\" && localStorage !== null) { localStorage.removeItem(k); return; } if (typeof process !== \"undefined\" && process.env) { delete process.env[k]; } })("
                    + rendered[0]
                    + ")";
            case _:
                Context.error("std.Env has no lowering for member " + name, fn.pos);
                return "null";
        }
    }

    /** std.Process.args() reads process.argv.slice(2) lazily (stdlib/17). */
    function processArgs(fn:TypedExpr):String {
        return "((typeof process !== \"undefined\" && process.argv ? process.argv : []).slice(2))";
    }

    function processCall(name:String, args:Array<TypedExpr>, fn:TypedExpr):String {
        return switch (name) {
            case "exit": "process.exit(" + expr(args[0]) + ")";
            case "args": processArgs(fn);
            case "cwd": "process.cwd()";
            case "platform": "(process.platform === \"darwin\" ? \"darwin\" : process.platform === \"win32\" ? \"windows\" : \"linux\")";
            case "run":
                imports.type("std.Process", "ProcessEnv");
                final helper = imports.fsHelper("processRun",
                    "const fsProcessRun = (command: string, args: string[], cwd: string, env: ProcessEnv[]) => { "
                    + "const loader = typeof require === \"function\" ? require : null; const child = loader ? loader(\"node:child_process\") : null; "
                    + "if (child === null) throw new Error(\"std.Process is not available on this host\"); "
                    + "const variables = { ...process.env }; const variableCount = env.length; for (let i = 0; i < variableCount; i += 1) { const entry = env[i]!; variables[entry.name] = entry.value; } "
                    + "const result = child.spawnSync(command, args, { cwd, env: variables, encoding: \"utf8\" }); "
                    + "if (result.error) throw result.error; "
                    + "return { code: result.status ?? 1, stdout: result.stdout ?? \"\", stderr: result.stderr ?? \"\" }; };");
                helper + "(" + [for (a in args) expr(a)].join(", ") + ")";
            case _:
                Context.error("std.Process has no lowering for member " + name, fn.pos);
                "null";
        };
    }

    /** A double-quoted TypeScript string literal. */
    static function tsStringLiteral(s:String):String {
        return '"' + StringTools.replace(StringTools.replace(s, "\\", "\\\\"), '"', '\\"') + '"';
    }

    /**
        The comparator a sorted builder binds at creation, per key domain
        (stdlib/07): integers take the resident comparator, strings
        compare with the platform operator (the ruled UTF-16 code-unit
        order), structures take the per-type generated comparison.
    **/
    function sortedComparator(kType:Null<Type>, pos:haxe.macro.Expr.Position):String {
        if (kType == null) {
            Context.error("sorted builder requires an explicit key type", pos);
        }
        imports.runtime("SortedTable");
        return switch (TsType.classifyKey(kType, pos)) {
            case IntKey: "SortedTable.compareInts";
            case StringKey: "SortedTable.compareStrings";
            case StructKey(def, _):
                final cmpName = "compare" + def.name;
                return imports.valueName(def.module, cmpName);
            case DataClassKey(cls, _):
                final cmpName = "compare" + cls.name;
                return imports.valueName(cls.module, cmpName);
            case EnumKey(en):
                // The emitted comparator compares discriminants only and never
                // reads the enum name at runtime; record a type-only reference
                // so the module stays imported without claiming a value binding.
                imports.typeName(en.module, en.name);
                "(a, b) => { if (a === b) return 0; " + [
                    for (ef in en.constructs)
                        "if (a.kind === \""
                        + ef.name
                        + "\") return "
                        + ef.index
                        + " - (b.kind === \""
                        + ef.name
                        + "\" ? "
                        + ef.index
                        + " : 0);"].join(" ") + " return 0; }";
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

    function enumConstruct(en:EnumType, ef:EnumField, args:Array<TypedExpr>):String {
        if (TsType.isStdResultEnum(en)) {
            if (ef.name == "Ok" && args.length == 1) {
                return "{ ok: true, value: " + expr(args[0]) + " }";
            }
            if (ef.name == "Err" && args.length == 1) {
                return "{ ok: false, error: " + expr(args[0]) + " }";
            }
        }
        if (isValueEnum(en)) {
            return imports.valueName(en.module, en.name) + "." + ef.name;
        }
        // A payload enum has no runtime binding; the constructed object
        // literal is the value and the enum name is only the cast type.
        final enumLocal = imports.typeName(en.module, en.name);
        final parts = ['kind: "${ef.name}"'];
        final names = payloadNames(ef);
        for (i in 0...args.length) {
            final pname = i < names.length ? names[i] : "v" + i;
            parts.push(pname + ": " + expr(args[i]));
        }
        // Object literals widen string members when they occur as call
        // arguments.  Keep the enum's discriminated-union type at the
        // construction boundary, without relying on an absent contextual
        // type to preserve `kind` as its literal.
        return "({ " + parts.join(", ") + " } as " + enumLocal + ")";
    }

    function callArgTexts(fn:TypedExpr, args:Array<TypedExpr>):Array<String> {
        final target = switch (fn.expr) {
            case TField(_, FInstance(c, _, cf)): {owner: c.get(), name: cf.get().name, type: cf.get().type};
            case TField(_, FStatic(c, cf)): {owner: c.get(), name: cf.get().name, type: cf.get().type};
            default: null;
        };
        final typesOf = target == null ? [] : switch (Context.follow(target.type)) {
            case TFun(p, _): [for (x in p) x.t];
            case _: [];
        };
        final paramOpts = target == null ? [] : switch (Context.follow(target.type)) {
            case TFun(p, _): [for (x in p) x.opt];
            case _: [];
        };
        return [
            for (i in 0...args.length) {
                final expected = i < typesOf.length ? typesOf[i] : null;
                final d = target != null ? DefaultArgExpander.defaultAt(target.owner, target.name, i) : null;
                if (expected != null && TsType.isStdResultType(expected) && isResultReturningCall(args[i])) {
                    materializeResultCall(args[i]);
                } else if (d != null && expected != null && isNullLiteral(args[i]) && !escapesToCalleeScope(d)) defaultArgText(d,
                    expected) else if (d != null && expected != null && isNullType(args[i].t)
                    && !isNullDefault(d) && !escapesToCalleeScope(d) && !provablyNonNull(args[i])) "("
                    + expr(args[i])
                    + " ?? "
                    + defaultArgText(d, expected)
                    + ")" else requiredArgText(args[i], expected, trailingOptionalAt(paramOpts, i));
            }
        ];
    }

    /**
        Whether the target parameter at `i` renders with the optional `?`
        (and therefore accepts undefined). A front-optional parameter is
        optional in Haxe but rendered required in TypeScript (a required
        parameter cannot follow an optional one), so the trailing-optional
        rule is what the emitted signature actually carries.
    **/
    function trailingOptionalAt(paramOpts:Array<Bool>, i:Int):Bool {
        for (j in i...paramOpts.length) {
            if (!paramOpts[j])
                return false;
        }
        return true;
    }

    /**
        Renders a call argument that is not covered by a coalescing default.
        When the argument's TypeScript type carries a null or undefined
        component the target parameter does not accept, the non-null
        assertion restates the Haxe narrowing (the call compiles only when
        Haxe proved the value non-null) and satisfies the strict reading.
        The `!` is erased at runtime, so it never changes behavior.
        (RequiredArgUnwrap)
    **/
    function requiredArgText(a:TypedExpr, expected:Null<Type>, targetOpt:Bool):String {
        final rendered = expr(a);
        if (StringTools.endsWith(rendered, "!"))
            return rendered;
        final hasNull = argCarriesNull(a);
        final hasUndefined = argCarriesUndefined(a);
        final targetAcceptsNull = expected != null && isNullType(expected);
        final targetAcceptsUndefined = targetOpt;
        if ((hasNull && !targetAcceptsNull) || (hasUndefined && !targetAcceptsUndefined))
            return "(" + rendered + ")!";
        return rendered;
    }

    /**
        Whether an argument's rendered TypeScript type can carry null. The
        Haxe type alone is not enough: a runtime method (e.g. SortedTable.get)
        renders nullable even when the Haxe return type is non-null, so the
        shape is walked for nullable leaves (a nullable field read, a ternary
        with a nullable branch). (RequiredArgNullShape)
    **/
    function argCarriesNull(e:TypedExpr):Bool {
        if (isNullType(e.t) || isNullLiteral(e))
            return true;
        return switch (stripWrap(e).expr) {
            case TIf(_, t, f) if (f != null): argCarriesNull(t) || argCarriesNull(f);
            case TField(_, FInstance(_, _, cf)): isNullType(cf.get().type);
            case TField(_, FAnon(cf)): isNullType(cf.get().type);
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): argCarriesNull(inner);
            case _: false;
        };
    }

    /**
        Whether an argument's rendered TypeScript type can carry undefined,
        which comes from optional parameters (the `?` on the declaration).
        A ternary with an optional-parameter branch inherits it.
        (RequiredArgUndefinedShape)
    **/
    function argCarriesUndefined(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TLocal(v): optionalParamLocals.exists(v.id);
            case TIf(_, t, f) if (f != null): argCarriesUndefined(t) || argCarriesUndefined(f);
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): argCarriesUndefined(inner);
            case _: false;
        };
    }

    /**
        Renders the right-hand side of a field assignment (`this.f = v`). A
        field never carries undefined in its declared TypeScript type, so an
        optional-parameter value (which does) is unwrapped; a nullable value
        is unwrapped when the field is declared non-null. The `!` is erased at
        runtime, so behavior is unchanged. (FieldAssignmentUnwrap)
    **/
    function fieldAssignmentRhs(l:TypedExpr, r:TypedExpr):String {
        final rendered = expr(r);
        if (StringTools.endsWith(rendered, "!"))
            return rendered;
        final fieldType = switch (stripWrap(l).expr) {
            case TField(_, FInstance(_, _, cf)): cf.get().type;
            case _: null;
        };
        if (fieldType == null)
            return rendered;
        // A recognized coalescing site renders p ?? E with a sanctioned
        // non-null default, so the rendered value is already non-null and a
        // null-unwrap assertion would only bolt a pin-breaking wrapper onto
        // constructor field assignments. A null default still carries null.
        final coalescing = coalescingSiteFor(r);
        if (coalescing != null && coalescingDefaultTextFor(coalescing) != "null")
            return rendered;
        final needsNull = argCarriesNull(r) && !isNullType(fieldType);
        final needsUndefined = argCarriesUndefined(r);
        if (needsNull || needsUndefined)
            return "(" + rendered + ")!";
        return rendered;
    }

    function constructorArgTexts(cls:ClassType, args:Array<TypedExpr>):Array<String> {
        final ps = cls.constructor == null ? [] : switch (Context.follow(cls.constructor.get().type)) {
            case TFun(p, _): [for (x in p) x.t];
            case _: [];
        };
        final paramOpts = cls.constructor == null ? [] : switch (Context.follow(cls.constructor.get().type)) {
            case TFun(p, _): [for (x in p) x.opt];
            case _: [];
        };
        final rendered = [for (i in 0...args.length) {
            final d = DefaultArgExpander.defaultAt(cls, "new", i);
            final p = i < ps.length ? ps[i] : null;
            d != null
            && p != null && isNullLiteral(args[i]) && !escapesToCalleeScope(d) ? constructorDefaultText(d, p, cls,
                args) : d != null && p != null && isNullType(args[i].t)
            && !isNullDefault(d) && !escapesToCalleeScope(d) && !provablyNonNull(args[i]) ? "("
            + expr(args[i])
            + " ?? "
            + constructorDefaultText(d, p, cls, args)
            + ")" : requiredArgText(args[i], p, trailingOptionalAt(paramOpts, i));
        }
        ];
        // A call may omit parameters that the emitted signature renders as
        // required (a front-optional `?param:Null<T>` or a constant default
        // that carries no `= default`). Materialize every omitted slot up to
        // and including the last required one so positional alignment holds;
        // coalescing-default slots carry `= default` in the signature and
        // stay omitted only when no later slot is required.
        if (args.length < ps.length) {
            var lastRequired = -1;
            for (i in args.length...ps.length) {
                if (DefaultArgExpander.coalescingDefaultAt(cls, "new", i) == null)
                    lastRequired = i;
            }
            if (lastRequired >= 0) {
                final omitted = DefaultArgExpander.omittedCallDefaults(cls.module, "new", args.length, cls.name);
                if (omitted != null) {
                    final count = lastRequired - args.length + 1;
                    for (i in 0...count) {
                        if (i < omitted.length)
                            rendered.push(constructorCoalescingText(omitted[i].value, omitted[i].type, cls, args));
                    }
                }
            }
        }
        return rendered;
    }

    /**
        Renders a sanctioned coalescing default in a constructor-call context,
        resolving reads of earlier constructor parameters against the actual
        call arguments. A bare parameter read like `kind` in
        `locale = kind === Bopomofo ? "zh-TW" : null` is only in scope inside
        the class, so the call site substitutes the argument passed for it.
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
                parameterIndex >= 0 && parameterIndex < args.length ? expr(args[parameterIndex]) : name;
            case CConditional(c, ifTrue, ifFalse):
                "("
                + constructorCoalescingText(c, targetType, cls, args)
                + " ? "
                + constructorCoalescingText(ifTrue, targetType, cls, args)
                + " : "
                + constructorCoalescingText(ifFalse, targetType, cls, args)
                + ")";
            case CFieldAccess(CParameterRead(staticPath), ""):
                coalescingStaticFieldText(staticPath);
            case CFieldAccess(receiver, fieldName):
                final renderedReceiver = constructorCoalescingText(receiver, targetType, cls, args);
                fieldName.length == 0 ? renderedReceiver : renderedReceiver + "." + fieldName;
            case CMethodCall(receiver, methodName, callArgs):
                constructorCoalescingText(receiver, targetType, cls, args)
                + "."
                + methodName
                + "("
                + [for (a in callArgs) constructorCoalescingText(a, targetType, cls, args)].join(", ")
                + ")";
            case CBinaryOp(op, left, right):
                constructorCoalescingText(left, targetType, cls, args)
                + " "
                + opStr(op)
                + " "
                + constructorCoalescingText(right, targetType, cls, args);
            case CConstructorCall(modulePath, className, callArgs):
                final coalescingCtorLocal = imports.valueName(modulePath, className);
                "new "
                + coalescingCtorLocal
                + "("
                + completeCoalescingCallArgs(modulePath, "new", className, callArgs, targetType).join(", ")
                + ")";
            case CStaticCall(modulePath, className, methodName, callArgs):
                constructorStaticCallText(modulePath, className, methodName, callArgs, targetType, cls, args);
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
            targetType:Type, cls:ClassType, ctorArgs:Array<TypedExpr>):String {
        final rendered = [for (a in args) constructorCoalescingText(a, targetType, cls, ctorArgs)].join(", ");
        final coalescingCallLocal = imports.valueName(modulePath, className);
        return coalescingCallLocal + "." + methodName + "(" + rendered + ")";
    }

    function constructorDefaultText(value:DefaultArgExpander.DefaultArgValue, targetType:Type, cls:ClassType, args:Array<TypedExpr>):String {
        return switch (value) {
            case VCoalescing(coalescing): constructorCoalescingText(coalescing, targetType, cls, args);
            default: defaultArgText(value, targetType);
        };
    }

    function isNullLiteral(e:TypedExpr):Bool
        return switch (stripWrap(e).expr) {
            case TConst(TNull): true;
            case _: false;
        };

    /**
        True when the registered default's text belongs to the callee scope, so
        the call site must not materialize it. A coalescing default that reads a
        parameter of its own function names a binding that does not exist at the
        call site; the declaration already carries the null default and the
        callee body coalesces it, so the call passes the null literal and keeps
        the parameter position. (OmittedDefaultReads)
     **/
    function escapesToCalleeScope(d:DefaultArgExpander.DefaultArgValue):Bool
        return switch (d) {
            case VCoalescing(value): DefaultArgExpander.readsParameter(value);
            default: false;
        };

    /** True when the registered default renders as the null literal, making a `?? null` wrap a semantic no-op. */
    function isNullDefault(d:DefaultArgExpander.DefaultArgValue):Bool
        return switch (d) {
            case VNull: true;
            case VCoalescing(DefaultArgExpander.CoalescingDefaultValue.CNull): true;
            case _: false;
        };

    /**
        A collection get whose Haxe guard already proved the key present
        (m.has(k) / m.exists(k)) or whose null comparison picked the
        non-null branch still renders with a nullable type, because the
        collection edge is typed Null<T>. The guarded branch takes the
        non-null assertion, which restates the Haxe narrowing; the ! is
        erased at runtime. (GuardedGetUnwrap)
    **/
    function guardedTernaryText(c:TypedExpr, t:TypedExpr, f:TypedExpr):String {
        final g = getGuardSite(c);
        return "(" + expr(c) + " ? "
            + guardedBranchText(g, t, g != null && g.thenNonNull) + " : "
            + guardedBranchText(g, f, g != null && !g.thenNonNull) + ")";
    }

    function guardedBranchText(g:Null<{recv:String, key:String, thenNonNull:Bool}>, branch:TypedExpr, assertNonNull:Bool):String {
        final rendered = expr(branch);
        if (g == null || !assertNonNull || StringTools.endsWith(rendered, "!"))
            return rendered;
        final b = stripWrap(branch);
        switch (b.expr) {
            case TCall(fn, [arg]):
                final site = getCallSite(fn, "get", arg);
                if (site != null && site.recv == g.recv && site.key == g.key)
                    return rendered + "!";
            case _:
        }
        return rendered;
    }

    function getGuardSite(c:TypedExpr):Null<{recv:String, key:String, thenNonNull:Bool}> {
        final e = stripWrap(c);
        switch (e.expr) {
            case TCall(fn, [arg]):
                final has = getCallSite(fn, "has", arg);
                if (has != null)
                    return {recv: has.recv, key: has.key, thenNonNull: true};
                final exists = getCallSite(fn, "exists", arg);
                if (exists != null)
                    return {recv: exists.recv, key: exists.key, thenNonNull: true};
            case TBinop(op, l, r) if (op == OpEq || op == OpNotEq):
                final getSide = if (isNullLiteral(l)) r else if (isNullLiteral(r)) l else null;
                if (getSide != null) {
                    final gs = stripWrap(getSide);
                    switch (gs.expr) {
                        case TCall(fn, [arg]):
                            final site = getCallSite(fn, "get", arg);
                            if (site != null)
                                return {recv: site.recv, key: site.key, thenNonNull: op == OpNotEq};
                        case _:
                    }
                }
            case _:
        }
        return null;
    }

    function getCallSite(fn:TypedExpr, name:String, arg:TypedExpr):Null<{recv:String, key:String}> {
        return switch (stripWrap(fn).expr) {
            case TField(obj, FInstance(_, _, cf)) if (cf.get().name == name):
                {recv: expr(obj), key: expr(arg)};
            case _: null;
        };
    }
    /** True when an expression is provably non-null at runtime, so a `?? default` wrap is unreachable. */
    function provablyNonNull(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TConst(TInt(_)) | TConst(TFloat(_)) | TConst(TString(_)) | TConst(TBool(_)): true;
            case TNew(_, _, _) | TArrayDecl(_) | TObjectDecl(_): true;
            case TIf(_, t, f) if (f != null): provablyNonNull(t) && provablyNonNull(f);
            case _: false;
        };
    }

    function isNullType(t:Null<Type>):Bool
        return t != null && switch (t) {
            case TAbstract(a, _): a.get().name == "Null";
            case TLazy(f): isNullType(f());
            case _: false;
        };

    function defaultArgText(v:DefaultArgExpander.DefaultArgValue, t:Type):String
        return switch (v) {
            case VInt(x): Std.string(x);
            case VFloat(x): x;
            case VString(x): quoteString(x);
            case VBool(x): x ? "true" : "false";
            case VNull: "null";
            case VEnum(e, f): e.get().name + "." + f.name;
            case VCoalescing(x): coalescingDefaultText(x, t);
        };

    static function isValueEnum(en:EnumType):Bool {
        return PolicyQueries.isValueEnum(en);
    }

    function newExpr(c:Ref<ClassType>, params:Array<Type>, args:Array<TypedExpr>):String {
        final cls = c.get();
        final rendered = constructorArgTexts(cls, args).join(", ");
        final path = cls.pack.length == 0 ? cls.name : cls.pack.join(".") + "." + cls.name;
        switch (path) {
            case "std.StringBuf" | "StringBuf":
                return "[]";
            case "haxe.ds._Map.Map_Impl_":
                return "new Map()";
            case "std.HashMap":
                return "new Map<" + types.of(params[0]) + ", " + types.of(params[1]) + ">()";
            case "haxe.io.BytesBuffer":
                imports.runtime("BytesBuffer");
                return "new BytesBuffer(" + rendered + ")";
            case "Array":
                return "new Array<" + types.of(params[0]) + ">(" + rendered + ")";
            case _:
                final clsLocal = imports.valueName(cls.module, cls.name);
                return "new " + clsLocal + "(" + rendered + ")";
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
                + ".has("
                + expr(args[1])
                + ")";
            case _: null;
        };
    }

    function assignTarget(e:TypedExpr):String {
        return AssignTargetPlan.assignTarget(e, (arr, idx) -> expr(arr) + "[" + expr(idx) + "]", e -> switch (e.expr) {
            case TField(_, FStatic(c, cf)): staticRef(c.get(), cf.get().name);
            case _: fail(e, "assignment target has no TypeScript lowering");
        }, (subj, kind, original) -> switch (kind) {
            case Instance(_, cf) | Anonymous(cf): expr(subj) + "." + cf.get().name;
        }, v -> localName(v),
            (e, _) -> fail(e, "assignment target has no TypeScript lowering"));
    }

    function objectLiteral(fields:Array<{name:String, expr:TypedExpr}>, freeze:Bool):String {
        final parts = [];
        for (f in fields) {
            if (freeze) {
                parts.push(f.name + ": " + frozenValue(f.expr));
            } else if (isResultReturningCall(f.expr)) {
                parts.push(f.name + ": " + materializeResultCall(f.expr));
            } else {
                parts.push(f.name + ": " + expr(f.expr));
            }
        }
        final core = "{ " + parts.join(", ") + " }";
        return freeze ? "Object.freeze(" + core + ")" : core;
    }

    function frozenValue(e:TypedExpr):String {
        final inner = stripCast(e);
        switch (inner.expr) {
            case TObjectDecl(fields):
                return objectLiteral(fields, true);
            case _:
                return expr(e);
        }
    }

    // ------------------------------------------------------------------
    // Variant switches (stdlib/03)
    // ------------------------------------------------------------------

    /**
        Try regions lower as native try/catch with instanceof narrowing on
        the exception class (features/06). The non-matching arm rethrows the
        caught value unchanged.
    **/
    function isTryRegion(e:Null<TypedExpr>):Bool {
        return PolicyQueries.isTryRegion(e);
    }

    function tryRegionParts(e:TypedExpr):Null<{body:TypedExpr, c:{v:TVar, expr:TypedExpr}}> {
        return PolicyQueries.tryRegionParts(e);
    }

    /** The emitted class name behind `instanceof`, with its import registered. */
    function exceptionClassOf(c:{v:TVar, expr:TypedExpr}):Null<String> {
        return switch (Context.follow(c.v.t)) {
            case TInst(cls, _):
                imports.valueName(cls.get().module, cls.get().name);
            case _: null;
        };
    }

    /**
        Splits a region body or handler into its leading statements and its
        trailing value expression; control-flow tails carry no value.
    **/
    function blockValueLines(e:TypedExpr, depth:Int):{lines:Array<String>, value:Null<String>} {
        final parts = PolicyQueries.blockValueParts(e);
        return {lines: blockLines(parts.body, depth, null, parts.value), value: parts.value == null ? null : expr(parts.value)};
    }

    function catchHeaderLines(c:{v:TVar, expr:TypedExpr}, clsName:String, depth:Int):Array<String> {
        final name = localName(c.v);
        return [
            indent(depth) + "} catch (" + name + ") {",
            indent(depth + 1) + "if (" + name + " instanceof " + clsName + ") {"
        ];
    }

    function catchFooterLines(c:{v:TVar, expr:TypedExpr}, depth:Int):Array<String> {
        final name = localName(c.v);
        return [
            indent(depth + 1) + "} else {",
            indent(depth + 2) + "throw " + name + ";",
            indent(depth + 1) + "}",
            indent(depth) + "}"
        ];
    }

    /** Statement-position region: the handler runs as a block. */
    function tryStatementLines(body:TypedExpr, c:{v:TVar, expr:TypedExpr}, depth:Int):Array<String> {
        final clsName = exceptionClassOf(c);
        if (clsName == null) {
            return fail(c.expr, "try region catch type is not an exception class");
        }
        final out = [indent(depth) + "try {"];
        for (l in blockLines(statementsOf(body), depth + 1))
            out.push(l);
        for (l in catchHeaderLines(c, clsName, depth))
            out.push(l);
        catchVars.set(c.v.id, true);
        final handler = blockLines(statementsOf(c.expr), depth + 2);
        catchVars.remove(c.v.id);
        for (l in handler)
            out.push(l);
        for (l in catchFooterLines(c, depth))
            out.push(l);
        return out;
    }

    /**
        Initializer-position region: the try statement produces no value, so
        the binding hoists to a `let` and both arms assign it (features/06).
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
        final out = [
            indent(depth) + "let " + name + ": " + types.of(v.t) + ";",
            indent(depth) + "try {"
        ];
        final body = blockValueLines(parts.body, depth + 1);
        if (body.value == null) {
            return fail(region, "try region body has no value");
        }
        for (l in body.lines)
            out.push(l);
        out.push(indent(depth + 1) + name + " = " + body.value + ";");
        for (l in catchHeaderLines(parts.c, clsName, depth))
            out.push(l);
        catchVars.set(parts.c.v.id, true);
        final handler = blockValueLines(parts.c.expr, depth + 2);
        catchVars.remove(parts.c.v.id);
        if (handler.value == null) {
            return fail(parts.c.expr, "try region handler has no value");
        }
        for (l in handler.lines)
            out.push(l);
        out.push(indent(depth + 2) + name + " = " + handler.value + ";");
        for (l in catchFooterLines(parts.c, depth))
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
        final out = [indent(depth) + "try {"];
        final body = blockValueLines(parts.body, depth + 1);
        if (body.value == null) {
            return fail(region, "try region body has no value");
        }
        for (l in body.lines)
            out.push(l);
        out.push(indent(depth + 1) + "return " + body.value + ";");
        for (l in catchHeaderLines(parts.c, clsName, depth))
            out.push(l);
        catchVars.set(parts.c.v.id, true);
        final handler = blockValueLines(parts.c.expr, depth + 2);
        catchVars.remove(parts.c.v.id);
        if (handler.value == null) {
            return fail(parts.c.expr, "try region handler has no value");
        }
        for (l in handler.lines)
            out.push(l);
        out.push(indent(depth + 2) + "return " + handler.value + ";");
        for (l in catchFooterLines(parts.c, depth))
            out.push(l);
        return out;
    }

    /**
        stdlib/08 string-buffer checks (TypeScript): every checked
        operation reads the trailing UTF-16 unit, and the fault constructs
        the compiled std.UStringException with the UnpairedSurrogate
        variant. A throw is a statement here, so the checked operations
        lower at statement, binding, or return position only.
    **/
    function stringBufMutationParts(fn:TypedExpr):Null<{name:String, subj:TypedExpr}> {
        return PolicyQueries.stringBufMutationParts(fn);
    }

    /**
        stdlib/08: a call to a function whose StringBuf parameter is mutated
        in the body threads the mutated buffer back through the return value
        (the TypeScript target erases StringBuf to an immutable string). At
        a statement call site the argument is reassigned from the result:
        `out = appendJsonString(out, value)`. Returns the rendered
        reassignment statement text, or null when the call does not target a
        mutated-StringBuf function.
    **/
    function stringBufThreadingCall(fn:TypedExpr, args:Array<TypedExpr>):Null<String> {
        final target = switch (fn.expr) {
            case TField(_, FStatic(c, cf)): {owner: c.get(), name: cf.get().name};
            case TField(_, FInstance(c, _, cf)): {owner: c.get(), name: cf.get().name};
            default: null;
        };
        if (target == null)
            return null;
        final sigArgs = switch (Context.follow(fn.t)) {
            case TFun(ps, _): ps;
            case _: null;
        };
        // Resolve the callee's parameter types from its function type.
        final paramTypes = switch (Context.follow(fn.t)) {
            case TFun(ps, _): [for (p in ps) p.t];
            case _: null;
        };
        if (paramTypes == null)
            return null;
        for (i in 0...args.length) {
            if (i >= paramTypes.length)
                continue;
            if (!isStringBufType(paramTypes[i]))
                continue;
            if (!TsStringBufParams.isMutatedStringBufParam(target.owner.module, target.owner.name, target.name,
                sigArgs != null && i < sigArgs.length ? sigArgs[i].name : "", i)) {
                continue;
            }
            // The mutated StringBuf argument must be a plain local so the
            // reassignment writes back to the caller's binding.
            switch (stripWrap(args[i]).expr) {
                case TLocal(v):
                    final callee = switch (fn.expr) {
                        case TField(_, FStatic(c, _)): staticRef(c.get(), target.name);
                        case TField(subj, FInstance(_, _, _)): expr(subj) + "." + target.name;
                        default: expr(fn);
                    };
                    final rendered = callArgTexts(fn, args).join(", ");
                    return localName(v) + " = " + callee + "(" + rendered + ")";
                case _:
            }
        }
        return null;
    }

    function isStringBufType(t:Type):Bool {
        return switch (Context.follow(t)) {
            case TInst(c, _): final cls = c.get(); (cls.pack.join(".") == "std" && cls.name == "StringBuf") || (cls.pack.length == 0 && cls.name == "StringBuf");
            case _: false;
        };
    }

    function isStringBufToStringCall(e:Null<TypedExpr>):Bool {
        return PolicyQueries.isStringBufToStringCall(e);
    }

    function stringBufToStringSubject(call:TypedExpr):TypedExpr {
        return PolicyQueries.stringBufToStringSubject(call);
    }

    function freshTailName():String {
        stringBufTailCounter += 1;
        return PolicyQueries.freshTailName(stringBufTailCounter);
    }

    /** The trailing-unit read every check opens with; NaN compares false on an empty buffer. */
    function stringBufTailLines(subj:TypedExpr, depth:Int):{name:String, lines:Array<String>} {
        imports.value("std.UStringException", "UStringException");
        final name = freshTailName();
        final buf = expr(subj);
        return {
            name: name,
            lines: [
                indent(depth) + "const " + name + " = " + buf + ".length > 0 ? " + buf + "[" + buf + ".length - 1]!.charCodeAt(" + buf + "[" + buf + ".length - 1]!.length - 1) : NaN;"
            ]
        };
    }

    /** The Int value of a constant integer argument, or null when it is not one. */
    function constIntOf(e:TypedExpr):Null<Int> {
        return switch (stripCast(e).expr) {
            case TConst(TInt(v)): v;
            case _: null;
        };
    }

    /** The literal text of a pure-ASCII string constant, or null when the
        expression is not one. Every UTF-16 code unit below 0x80 means the
        literal has no surrogate pair, so an add of it can fold the
        trail-start pairing branch and the nonempty-length guard (stdlib/08). */
    function asciiStringLiteral(e:TypedExpr):Null<String> {
        final s = switch (stripCast(e).expr) {
            case TConst(TString(v)): v;
            case _: return null;
        };
        for (i in 0...s.length) {
            if (s.charCodeAt(i) >= 0x80) {
                return null;
            }
        }
        return s;
    }

    function stringBufFaultThrow(depth:Int, unit:String):String {
        return indent(depth) + 'throw new UStringException({ kind: "UnpairedSurrogate", unit: ' + unit + " });";
    }

    function stringBufMutationLines(fn:TypedExpr, args:Array<TypedExpr>, depth:Int):Array<String> {
        final parts = stringBufMutationParts(fn);
        if (parts == null) {
            return [fail(fn, "not a string buffer mutation")];
        }
        final buf = expr(parts.subj);
        if (parts.name == "add") {
            final ascii = asciiStringLiteral(args[0]);
            if (ascii != null && ascii.length == 0) {
                // An empty ASCII literal appends nothing and never faults
                // (stdlib/08: the fault premise requires a nonempty argument).
                return [];
            }
        }
        final tailRead = stringBufTailLines(parts.subj, depth);
        final lines = tailRead.lines;
        final tail = tailRead.name;
        if (parts.name == "add") {
            final part = expr(args[0]);
            final ascii = asciiStringLiteral(args[0]);
            if (ascii != null) {
                // A pure-ASCII literal cannot start with a trail surrogate and
                // is compile-time nonempty (the empty case returned above), so
                // only the leading tail check and an unconditional push remain.
                lines.push(indent(depth) + "if (" + tail + " >= 55296 && " + tail + " <= 56319) {");
                lines.push(stringBufFaultThrow(depth + 1, tail));
                lines.push(indent(depth) + "}");
                lines.push(indent(depth) + buf + ".push(" + part + ");");
            } else {
                lines.push(indent(depth) + "if (" + tail + " >= 55296 && " + tail + " <= 56319 && " + part + ".length > 0" + " && !(" + part
                    + ".charCodeAt(0) >= 56320 && " + part + ".charCodeAt(0) <= 57343)) {");
                lines.push(stringBufFaultThrow(depth + 1, tail));
                lines.push(indent(depth) + "}");
                lines.push(indent(depth) + "if (" + part + ".length > 0) {");
                lines.push(indent(depth + 1) + buf + ".push(" + part + ");");
                lines.push(indent(depth) + "}");
            }
        } else {
            final u = expr(args[0]);
            final unitConst = constIntOf(args[0]);
            // A literal unit outside the low-surrogate range can never
            // enter the first arm, so emitting it would render a constant
            // condition the lint subset rejects; the tail check alone
            // keeps the guard's observable behavior.
            if (unitConst != null && !(unitConst >= 56320 && unitConst <= 57343)) {
                lines.push(indent(depth) + "if (" + tail + " >= 55296 && " + tail + " <= 56319) {");
                lines.push(stringBufFaultThrow(depth + 1, tail));
                lines.push(indent(depth) + "}");
                lines.push(indent(depth) + buf + ".push(String.fromCharCode(" + u + "));");
            } else {
                lines.push(indent(depth) + "if (" + u + " >= 56320 && " + u + " <= 57343) {");
                lines.push(indent(depth + 1) + "if (!(" + tail + " >= 55296 && " + tail + " <= 56319)) {");
                lines.push(stringBufFaultThrow(depth + 2, u));
                lines.push(indent(depth + 1) + "}");
                lines.push(indent(depth) + "} else if (" + tail + " >= 55296 && " + tail + " <= 56319) {");
                lines.push(stringBufFaultThrow(depth + 1, tail));
                lines.push(indent(depth) + "}");
                lines.push(indent(depth) + buf + ".push(String.fromCharCode(" + u + "));");
            }
        }
        return lines;
    }

    /**
        stdlib/08: a run of consecutive StringBuf.add statements whose
        arguments are pure-ASCII string literals on the same local buffer
        fuses into one tail read, one leading-lead check, and one push of the
        concatenated literal. The interior boundaries join ASCII to ASCII,
        which never forms or breaks a surrogate pair, so the fused emission
        preserves the fault behavior exactly. Returns the fused lines and the
        number of statements consumed, or null when the run has fewer than
        two fusible statements (a single add stays on the generic mutation
        path, where asciiStringLiteral already folds its dead branches).
    **/
    function stringBufAddBatch(stmts:Array<TypedExpr>, at:Int, depth:Int):Null<{lines:Array<String>, count:Int}> {
        final first = switch (stmts[at].expr) {
            case TCall(fn, args):
                final p = stringBufMutationParts(fn);
                if (p == null || p.name != "add") return null;
                final ascii = asciiStringLiteral(args[0]);
                if (ascii == null) return null;
                {subj: p.subj, text: ascii};
            case _: return null;
        };
        // The buffer must be a plain local so consecutive reads name the same
        // binding and no side effect separates them.
        final subjectId = switch (stripCast(first.subj).expr) {
            case TLocal(v): v.id;
            case _: return null;
        };
        var merged = first.text;
        var count = 1;
        while (at + count < stmts.length) {
            final candidate = stmts[at + count];
            var nextText:Null<String> = null;
            var nextId = -1;
            switch (candidate.expr) {
                case TCall(fn, args):
                    final p = stringBufMutationParts(fn);
                    if (p != null && p.name == "add") {
                        final ascii = asciiStringLiteral(args[0]);
                        if (ascii != null) {
                            switch (stripCast(p.subj).expr) {
                                case TLocal(v):
                                    nextId = v.id;
                                    nextText = ascii;
                                case _:
                            }
                        }
                    }
                case _:
            }
            if (nextText == null || nextId != subjectId) {
                break;
            }
            if (merged.length + nextText.length > 1024) {
                break;
            }
            merged += nextText;
            count += 1;
        }
        if (count < 2) {
            return null;
        }
        final tailRead = stringBufTailLines(first.subj, depth);
        final lines = tailRead.lines;
        final tail = tailRead.name;
        lines.push(indent(depth) + "if (" + tail + " >= 55296 && " + tail + " <= 56319) {");
        lines.push(stringBufFaultThrow(depth + 1, tail));
        lines.push(indent(depth) + "}");
        lines.push(indent(depth) + expr(first.subj) + ".push(" + quoteString(merged) + ");");
        return {lines: lines, count: count};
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
        final kw = mutated.exists(v.id) ? "let" : "const";
        lines.push(indent(depth) + kw + " " + localName(v) + " = " + expr(subj) + '.join("")');
        return lines;
    }

    function stringBufToStringReturnLines(call:TypedExpr, depth:Int):Array<String> {
        final subj = stringBufToStringSubject(call);
        final lines = stringBufToStringCheckLines(subj, depth);
        lines.push(indent(depth) + "return " + expr(subj) + '.join("")');
        return lines;
    }

    /**
        Message accessor on a folded exception: the sealed class overrides
        Throwable.message with a non-null String, so any read maps to the
        native property whether or not the value sits in a catch-variable
        position (features/06 message lowering). Named `isCatchMessageAccess`
        historically because the catch-variable form was the first shape the
        typer produced; a read outside a catch carries the same folded type,
        so the property lowering is the same. Returns the lowered text when
        the subject resolves to a folded exception subclass, else null.
    **/
    function foldedExceptionMessage(subj:TypedExpr, name:String):Null<String> {
        if (name != "message" && name != "get_message") {
            return null;
        }
        switch (Context.follow(subj.t)) {
            case TInst(c, _):
                final cls = c.get();
                if (cls.pack.join(".") == "haxe" && cls.name == "Exception") {
                    return expr(stripCast(subj)) + ".message";
                }
                if (cls.superClass == null) {
                    return null;
                }
                final parent = cls.superClass.t.get();
                if (parent.pack.join(".") != "haxe" || parent.name != "Exception") {
                    return null;
                }
                return expr(stripCast(subj)) + ".message";
            case _:
                return null;
        }
    }

    function isSwitch(e:TypedExpr):Bool {
        return switch (stripWrap(e).expr) {
            case TSwitch(_, _, _): true;
            case _: false;
        };
    }

    function switchBindingLines(v:TVar, sw:TypedExpr, depth:Int):Array<String> {
        return [
            indent(depth) + (mutated.exists(v.id) ? "let " : "const ") + localName(v) + " = " + switchExpression(sw) + ";"
        ];
    }

    function switchStatement(sw:TypedExpr, depth:Int):Array<String> {
        return switchReturn(sw, depth, "");
    }

    function switchAssign(target:TypedExpr, sw:TypedExpr, depth:Int):Array<String> {
        return switchReturn(sw, depth, expr(target) + " = ");
    }

    function switchExpression(sw:TypedExpr):String {
        sw = stripWrap(sw);
        final propExpr = tryResultPropExpression(sw);
        if (propExpr != null) {
            return propExpr;
        }
        final out = ["(() => {"];
        for (line in switchReturn(sw, 1))
            out.push(line);
        out.push("})()");
        return out.join("\n");
    }

    /** Records the variant a switch arm narrows its subject to. */
    function pushNarrowedVariant(subject:TypedExpr, variant:String):Void {
        switch (stripWrap(subject).expr) {
            case TLocal(v):
                narrowedVariants.push({id: v.id, variant: variant});
            case _:
        }
    }

    function popNarrowedVariant():Void {
        if (narrowedVariants.length > 0)
            narrowedVariants.pop();
    }

    /** The variant an expression is narrowed to by an enclosing switch arm, or null. */
    function narrowedVariantFor(e:TypedExpr):Null<String> {
        switch (stripWrap(e).expr) {
            case TLocal(v):
                for (i in 0...narrowedVariants.length) {
                    final n = narrowedVariants[narrowedVariants.length - 1 - i];
                    if (n.id == v.id)
                        return n.variant;
                }
            case _:
        }
        return null;
    }

    function switchReturn(sw:TypedExpr, depth:Int, armTailPrefix:Null<String> = null, unboxResultTail:Bool = false):Array<String> {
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
        final resultSwitch = resultSwitchReturn(sw, se, switchParts.cases, switchParts.def, depth, armTailPrefix, unboxResultTail);
        if (resultSwitch != null) {
            return resultSwitch;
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
            final subjRendered = expr(se);
            final out = [indent(depth) + "switch (" + subjRendered + ") {"];
            for (c in switchParts.cases) {
                for (v in c.values) {
                    out.push(indent(depth) + "  case " + expr(v) + ":");
                }
                for (l in valueSwitchArmLines(c.expr, depth + 2, armTailPrefix, unboxResultTail))
                    out.push(l);
            }
            if (switchParts.def != null) {
                out.push(indent(depth) + "  default:");
                for (l in valueSwitchArmLines(switchParts.def, depth + 2, armTailPrefix, unboxResultTail))
                    out.push(l);
            }
            out.push(indent(depth) + "}");
            return out;
        }
        final subjRendered = expr(se);
        final table = enumTable(se);
        final out = [indent(depth) + "switch (" + subjRendered + ".kind) {"];
        for (c in switchParts.cases) {
            // A Haxe switch arm may list several patterns with `|`; the typed
            // AST keeps them in one case entry. Emit one `case` label per
            // pattern, sharing the single arm body across them.
            final names = [for (v in c.values) {
                final index = switch (v.expr) {
                    case TConst(TInt(v)): v;
                    case _: return fail(sw, "variant switch case is not a constant index");
                }
                final info = table.get(index);
                if (info == null) {
                    return fail(sw, "variant switch case index has no construct");
                }
                info.name;
            }];
            for (name in names)
                out.push(indent(depth) + '  case "${name}":');
            pushNarrowedVariant(se, names[0]);
            if (armHasDeclarations(c.expr)) {
                out.push(indent(depth + 1) + "{");
                for (l in armLines(c.expr, depth + 2, armTailPrefix, true, unboxResultTail))
                    out.push(l);
                out.push(indent(depth + 1) + "}");
            } else {
                for (l in armLines(c.expr, depth + 2, armTailPrefix, true, unboxResultTail))
                    out.push(l);
            }
            popNarrowedVariant();
        }
        if (switchParts.def != null) {
            out.push(indent(depth) + "  default:");
            if (armHasDeclarations(switchParts.def)) {
                out.push(indent(depth + 1) + "{");
                for (l in armLines(switchParts.def, depth + 2, armTailPrefix, true, unboxResultTail))
                    out.push(l);
                out.push(indent(depth + 1) + "}");
            } else {
                for (l in armLines(switchParts.def, depth + 2, armTailPrefix, true, unboxResultTail))
                    out.push(l);
            }
        }
        out.push(indent(depth) + "}");
        return out;
    }

    /** True if a variant switch arm declares locals that would collide with
        sibling arms under TypeScript's shared switch scope. Wrapping such an
        arm in a block gives each its own lexical scope. **/
    function armHasDeclarations(e:TypedExpr):Bool {
        for (step in PolicyQueries.variantArmPlan(e)) {
            switch (step) {
                case ForwardOrDecl(v, _, source): if (!subst.exists(source.id)) return true;
                case PlainDecl(_, _): return true;
                case _:
            }
        }
        return false;
    }

    /**
        Pattern payload declarations are normally statement-shaped, but the
        typer can retain one below a conditional or an expression block.  The
        arm renderer still visits that expression through `expr`, so seed the
        substitution map from the complete typed subtree before rendering any
        arm value.  Without this prepass a payload used in such a nested
        expression falls through to its source name (for example `kind`),
        although no TypeScript local was emitted for it.
    **/
    function seedNestedPatternBindings(e:TypedExpr):Void {
        function walk(x:TypedExpr):Void {
            switch (x.expr) {
                case TVar(v, init) if (init != null):
                    switch (stripWrap(init).expr) {
                        case TEnumParameter(subject, ef, index):
                            subst.set(v.id, expr(subject) + "." + payloadName(ef, index));
                        case TLocal(source) if (!mutated.exists(v.id) && subst.exists(source.id)):
                            subst.set(v.id, subst.get(source.id));
                        case _:
                    }
                case _:
            }
            TypedExprTools.iter(x, walk);
        }
        walk(e);
    }

    function armLines(e:TypedExpr, depth:Int, armTailPrefix:Null<String> = null, emitBreak:Bool = false, unboxResultTail:Bool = false):Array<String> {
        final out:Array<String> = [];
        var value:Null<String> = null;
        var emittedReturn = false;
        seedNestedPatternBindings(e);
        for (step in PolicyQueries.variantArmPlan(e)) {
            switch (step) {
                case PayloadCapture(v, subject, ef, index):
                    subst.set(v.id, expr(subject) + "." + payloadName(ef, index));
                case ForwardOrDecl(v, init, source):
                    // The typer binds the switch subject to a hidden local
                    // before extracting the payload; forward the substitution
                    // through that chain.
                    if (!mutated.exists(v.id) && subst.exists(source.id)) {
                        subst.set(v.id, subst.get(source.id));
                    } else {
                        final kw = mutated.exists(v.id) ? "let" : "const";
                        final initText = (TsType.isStdResultType(v.t) && !unboxedResultLocals.exists(v.id) && isResultReturningCall(init))
                            ? materializeResultCall(init)
                            : expr(init);
                        final ann = (TsType.isStdResultType(v.t) && unboxedResultLocals.exists(v.id))
                            ? ""
                            : localTypeAnnotation(v, init);
                        out.push(indent(depth) + kw + " " + localName(v) + ann + " = " + initText + ";");
                    }
                case PlainDecl(v, init):
                    final kw = mutated.exists(v.id) ? "let" : "const";
                    final initText = (TsType.isStdResultType(v.t) && !unboxedResultLocals.exists(v.id) && isResultReturningCall(init))
                        ? materializeResultCall(init)
                        : expr(init);
                    final ann = (TsType.isStdResultType(v.t) && unboxedResultLocals.exists(v.id))
                        ? ""
                        : localTypeAnnotation(v, init);
                    out.push(indent(depth) + kw + " " + localName(v) + ann + " = " + initText + ";");
                case OtherStatement(s, _, isLast):
                    // A case body may carry statements before its value
                    // expression (an argument check that throws, a
                    // mutation); each renders before the branch value's
                    // return, and the final expression is the value.
                    // In statement-position arms, a trailing bare `return;`
                    // (TReturn(null)) lowers directly to a return statement.
                    switch (stripWrap(s).expr) {
                        case TReturn(ret) if (armTailPrefix != null):
                            if (ret == null) {
                                out.push(indent(depth) + (currentStringBufReturn != null ? "return " + currentStringBufReturn + ";" : "return;"));
                            } else if (currentResultParams != null) {
                                final resultRet = resultReturnLines(ret, depth);
                                if (resultRet != null) {
                                    for (rl in resultRet)
                                        out.push(rl);
                                } else {
                                    out.push(indent(depth) + "return " + returnValue(ret) + ";");
                                }
                            } else {
                                out.push(indent(depth) + "return " + returnValue(ret) + ";");
                            }
                            emittedReturn = true;
                        case _:
                            if (isLast && armTailPrefix != "") {
                                if (armTailPrefix == null && unboxResultTail && currentResultParams != null) {
                                    final resultRet = resultTailLines(s, depth);
                                    if (resultRet != null) {
                                        for (rl in resultRet)
                                            out.push(rl);
                                        emittedReturn = true;
                                        continue;
                                    }
                                }
                                value = expr(s);
                            } else {
                                for (l in stmtLines(s, depth))
                                    out.push(l);
                            }
                    }
                case MissingInit(s):
                    Context.error("ts target: declaration without initializer has no lowering", s.pos);
            }
        }
        if (emittedReturn && value == null) {
            return out;
        }
        if (value == null) {
            if (armTailPrefix == "") {
                if (emitBreak) {
                    out.push(indent(depth) + "break;");
                }
                return out;
            }
            return fail(e, "variant switch arm has no value");
        }
        if (armTailPrefix == null) {
            out.push(indent(depth) + "return " + value + ";");
        } else {
            out.push(indent(depth) + armTailPrefix + value + ";");
            if (emitBreak) {
                out.push(indent(depth) + "break;");
            }
        }
        return out;
    }

    function valueSwitchArmLines(e:TypedExpr, depth:Int, armTailPrefix:Null<String>, unboxResultTail:Bool = false):Array<String> {
        final out:Array<String> = [];
        final stmts = switch (stripWrap(e).expr) {
            case TBlock(ss): ss;
            case _: [e];
        };
        if (stmts.length == 0) {
            if (armTailPrefix == "") {
                out.push(indent(depth) + "break;");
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
                        out.push(indent(depth) + (currentStringBufReturn != null ? "return " + currentStringBufReturn + ";" : "return;"));
                    } else if (currentResultParams != null) {
                        final resultRet = resultReturnLines(ret, depth);
                        if (resultRet != null) {
                            for (rl in resultRet)
                                out.push(rl);
                        } else {
                            out.push(indent(depth) + "return " + returnValue(ret) + ";");
                        }
                    } else {
                        out.push(indent(depth) + "return " + returnValue(ret) + ";");
                    }
                    emittedReturn = true;
                case _:
                    if (isLast && armTailPrefix != "") {
                        if (armTailPrefix == null && unboxResultTail && currentResultParams != null) {
                            final resultRet = resultTailLines(s, depth);
                            if (resultRet != null) {
                                for (rl in resultRet)
                                    out.push(rl);
                                emittedReturn = true;
                                continue;
                            }
                        }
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
            if (armTailPrefix == "") {
                out.push(indent(depth) + "break;");
                return out;
            }
            return fail(e, "switch arm has no value");
        }
        if (armTailPrefix == null) {
            out.push(indent(depth) + "return " + value + ";");
        } else {
            out.push(indent(depth) + armTailPrefix + value + ";");
            out.push(indent(depth) + "break;");
        }
        return out;
    }

    function enumIndexCompare(idxExpr:TypedExpr, intExpr:TypedExpr, sym:String):Null<String> {
        final inner = switch (stripWrap(idxExpr).expr) {
            case TEnumIndex(x): stripWrap(x);
            case _: return null;
        };
        final index = switch (stripWrap(intExpr).expr) {
            case TConst(TInt(i)): i;
            case _: return null;
        };
        switch (inner.t) {
            case TEnum(e, _):
                final en = e.get();
                for (_ => ef in en.constructs) {
                    if (ef.index == index) {
                        if (TsType.isStdResultEnum(en)) {
                            final flag = ef.name == "Ok" ? "true" : "false";
                            return expr(inner) + ".ok " + sym + " " + flag;
                        }
                        return expr(inner) + ".kind " + sym + ' "${ef.name}"';
                    }
                }
            case _:
        }
        return null;
    }

    function enumTable(se:TypedExpr):Map<Int, {name:String}> {
        final table = new Map<Int, {name:String}>();
        switch (se.t) {
            case TEnum(e, _):
                final en = e.get();
                for (name => ef in en.constructs) {
                    table.set(ef.index, {name: ef.name});
                }
            case _:
                return fail(se, "variant switch subject is not a variant value");
        }
        return table;
    }

    function payloadNames(ef:EnumField):Array<String> {
        return PolicyQueries.payloadNames(ef);
    }

    function payloadName(ef:EnumField, index:Int):String {
        final names = payloadNames(ef);
        return index < names.length ? names[index] : "v" + index;
    }

    // ------------------------------------------------------------------
    // String interpolation
    // ------------------------------------------------------------------

    function isStringLeaf(e:TypedExpr):Bool {
        switch (e.expr) {
            case TConst(TString(_)):
                return true;
            case TBinop(OpAdd, l, _):
                return isStringLeaf(l);
            case _:
                return false;
        }
    }

    function templateLiteral(l:TypedExpr, r:TypedExpr):String {
        final leaves:Array<TypedExpr> = [];
        flattenAdd(l, leaves);
        leaves.push(r);
        final b = new StringBuf();
        b.addChar("`".code);
        for (leaf in leaves) {
            switch (leaf.expr) {
                case TConst(TString(s)):
                    b.add(escapeTemplate(s));
                case _:
                    final stdArg = stdStringArg(leaf);
                    b.add("${" + (stdArg == null ? expr(leaf) : stdString(stdArg, true)) + "}");
            }
        }
        b.addChar("`".code);
        return b.toString();
    }

    function flattenAdd(e:TypedExpr, into:Array<TypedExpr>):Void {
        return PolicyQueries.flattenAdd(e, into);
    }

    // ------------------------------------------------------------------
    // Local analysis
    // ------------------------------------------------------------------

    function prepareLocals(e:TypedExpr):Void {
        scopedLocalNames.clear();
        scopedNameCounts.clear();
        scanLocals(e);
    }

    function scanLocals(e:TypedExpr):Void {
        switch (e.expr) {
            case TVar(v, init):
                PolicyQueries.noteDeclaredLocalName(v, usedNames, false);
                if (v.name != "`" && v.name != "_") {
                    final count = scopedNameCounts.exists(v.name) ? scopedNameCounts.get(v.name) + 1 : 1;
                    scopedNameCounts.set(v.name, count);
                    scopedLocalNames.set(v.id, count == 1 ? v.name : v.name + count);
                }
                PolicyQueries.noteFpInt64Init(v, init, fpInt64Halves);
                // Mark nullable bindings for non-null assertion. A bare null
                // literal init (a Haxe `var x:T = null` that later narrows)
                // carries a non-Null-abstract type, so the literal is checked
                // explicitly alongside the Null<T> type test.
                if (init != null && (PolicyQueries.isNullableType(stripWrap(init).t) || isNullLiteral(init)) && !PolicyQueries.isNullableType(v.t)) {
                    nullableBindings.set(v.id, true);
                }
            case TBinop(OpAssign, t, _) | TBinop(OpAssignOp(_), t, _):
                switch (stripWrap(t).expr) {
                    case TLocal(v): mutated.set(v.id, true);
                    case _:
                }
            // An increment or decrement reassigns the local, so the
            // declaration needs let even without a plain assignment.
            case TUnop(OpIncrement, _, t) | TUnop(OpDecrement, _, t):
                switch (stripWrap(t).expr) {
                    case TLocal(v): mutated.set(v.id, true);
                    case _:
                }
            case TCall(fn, _):
                switch (fn.expr) {
                    case TField(subj, FInstance(_, _, cf)):
                        final n = cf.get().name;
                        if (isStringBuf(subj) && (n == "add" || n == "addChar")) {
                            switch (stripWrap(subj).expr) {
                                case TLocal(v): mutated.set(v.id, true);
                                case _:
                            }
                        }
                    case _:
                }
            case _:
        }
        TypedExprTools.iter(e, scanLocals);
    }

    public function localName(v:TVar):String {
        if (localAliases.exists(v.id)) {
            return localAliases.get(v.id);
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
            case OpEq: "===";
            case OpNotEq: "!==";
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
            case _: return fail(null, "operator has no TypeScript lowering");
        }
    }

    function precedenceOf(op:Binop):Int {
        return switch (op) {
            case OpBoolOr: 1;
            case OpBoolAnd: 2;
            case OpOr: 3;
            case OpXor: 4;
            case OpAnd: 5;
            case OpEq | OpNotEq: 6;
            case OpLt | OpLte | OpGt | OpGte: 7;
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

    function isShift(op:Binop):Bool {
        return switch (op) {
            case OpShl | OpShr | OpUShr: true;
            case _: false;
        }
    }

    function isBitwiseLogical(op:Binop):Bool {
        return switch (op) {
            case OpOr | OpXor | OpAnd: true;
            case _: false;
        }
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
        return switch (e.t) {
            case TInst(c, _): final cls = c.get(); cls.pack.join(".") == "haxe.io" && cls.name == "Bytes";
            case _: false;
        }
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
        The expression form below reads its operands twice. These are the
        only operand shapes for which that is semantics-preserving: locals,
        constants, and a chain of non-mutating field reads. Calls, indexing,
        constructors, and operators are deliberately not included.
    **/
    function isPureReadUnitOperand(e:TypedExpr):Bool {
        return switch (e.expr) {
            case TLocal(_): true;
            case TConst(_): true;
            case TParenthesis(inner) | TCast(inner, _) | TMeta(_, inner): isPureReadUnitOperand(inner);
            case TField(subject, _): isPureReadUnitOperand(subject);
            case _: false;
        }
    }

    /**
        Three initializer forms cannot carry their declared type through
        TypeScript inference: a bare null widens to the evolving any and
        loses the null-model typing of features/04, an empty array
        literal stays an implicit any[] whenever the local is read
        through a path the evolving-array analysis rejects, and an enum
        constructor literal widens its kind tag to string, so a later
        discriminated-union use rejects the local. Those declarations
        name the declared type instead, mirroring the declaration-naming
        rule the Swift target already carries (features/14).
    **/
    function localTypeAnnotation(v:TVar, init:TypedExpr):String {
        // A mutable BoringResult<T, E> local initialized with an Ok/Err object
        // literal would otherwise be inferred as { ok: boolean; value: T } or
        // { ok: boolean; error: E }, rejecting reassignment to the other arm.
        if (mutated.exists(v.id) && TsType.isStdResultType(v.t)) {
            return ": " + types.of(v.t);
        }
        return switch (stripWrap(init).expr) {
            case TConst(TNull) | TConst(TThis) | TField(_, FEnum(_, _)): ": " + types.of(v.t);
            case TArrayDecl(elements) if (elements.length == 0): ": " + types.of(v.t);
            case TObjectDecl(fields):
                var hasEmptyArray = false;
                for (f in fields) {
                    switch (stripWrap(f.expr).expr) {
                        case TArrayDecl(elements) if (elements.length == 0):
                            hasEmptyArray = true;
                        case _:
                    }
                }
                hasEmptyArray ? ": " + types.of(v.t) : "";
            // A StringBuf lowers to a mutable string[] initialized by the
            // empty literal, so the declaration must name the element type
            // or the local is an implicit any[] (noImplicitAny).
            case TNew(_, _, _) if (isStringBufType(v.t)): ": " + types.of(v.t);
            case TLocal(_) | TCall(_, _):
                // When the declared type is nullable, the explicit
                // annotation keeps TS from inferring a non-null type from
                // a narrowed init (and breaks TS7022 circular initializers
                // for Map.get loops). (NullableLocalAnnotation)
                if (PolicyQueries.isNullableType(v.t))
                    return ": " + types.of(v.t);
                "";
            case _: "";
        };
    }
    function isArraySubject(e:TypedExpr):Bool {
        return switch (Context.follow(stripCast(e).t)) {
            case TInst(c, _): c.get().name == "Array";
            case _: false;
        }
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

    function stripMeta(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TMeta(_, inner): stripMeta(inner);
            case _: e;
        }
    }

    function quoteString(s:String):String {
        if (AssetModules.shouldExternalize(imports.selfModule, s)) {
            final parts = AssetModules.externalize(imports.selfModule, s);
            final helper = imports.fsHelper("asset",
                "type HostModuleLoaderAsset = (id: string) => unknown;"
                + " const fsAsset = (p: URL): string => {"
                + " const host = globalThis as Record<string, unknown>;"
                + " const probe = (host['process'] as Record<string, unknown> | undefined)?.getBuiltinModule as HostModuleLoaderAsset | undefined;"
                + " const fs = probe !== undefined ? probe('node:fs') as { readFileSync: (p: URL, o: string) => string } : null;"
                + " if (fs === null) { throw new Error('asset read requires node:fs'); }"
                + " return fs.readFileSync(p, 'utf8');"
                + " };");
            return [for (p in parts) helper + "(new URL(\"" + p + "\", import.meta.url))"].join(" + ");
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
                case c:
                    b.addChar(c);
            }
        }
        b.addChar('"'.code);
        return b.toString();
    }

    function escapeTemplate(s:String):String {
        final b = new StringBuf();
        for (i in 0...s.length) {
            switch (s.charCodeAt(i)) {
                case 92:
                    b.add('\\\\');
                case 96:
                    b.add('\\`');
                case 36:
                    b.add('\\$');
                // A raw LF or CR inside a template literal either breaks the
                // declaration split-and-indent pass or loses its byte: the
                // parser normalizes CR and CRLF to LF. Both escape.
                // (TemplateLiteralNewlineEscape)
                case 10:
                    b.add('\\n');
                case 13:
                    b.add('\\r');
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

    // ------------------------------------------------------------------
    // Zero-allocation std.Result<T, E> lowering (features/06)
    // ------------------------------------------------------------------

    function originSite(pos:haxe.macro.Expr.Position):String {
        final info = Context.getPosInfos(pos);
        final base = haxe.io.Path.withoutDirectory(info.file);
        if (info.file == "?" || !sys.FileSystem.exists(info.file)) {
            return base + ":" + info.min;
        }
        var content = posFileCache.get(info.file);
        if (content == null) {
            content = sys.io.File.getContent(info.file);
            posFileCache.set(info.file, content);
        }
        var line = 1;
        final limit = info.min < content.length ? info.min : content.length;
        for (i in 0...limit) {
            if (content.charCodeAt(i) == 10)
                line++;
        }
        return base + ":" + line;
    }

    function isResultReturningCall(e:TypedExpr):Bool {
        if (e == null)
            return false;
        final inner = stripWrap(e);
        if (!TsType.isStdResultType(inner.t))
            return false;
        return switch (inner.expr) {
            case TCall(fn, _):
                switch (stripWrap(fn).expr) {
                    case TField(_, FEnum(en, _)) if (TsType.isStdResultEnum(en.get())): false;
                    case _: true;
                }
            case _: false;
        };
    }

    function materializeResultCall(e:TypedExpr):String {
        final rp = TsType.stdResultParams(e.t);
        imports.runtime("captureResult");
        if (rp != null) {
            return "captureResult<" + types.of(rp.ok) + ", " + types.of(rp.err) + ">(() => " + expr(e) + ")";
        }
        return "captureResult(() => " + expr(e) + ")";
    }

    function resultReturnLines(ret:TypedExpr, depth:Int):Null<Array<String>> {
        final inner = stripWrap(ret);
        switch (inner.expr) {
            case TCall(fn, [arg]):
                switch (stripWrap(fn).expr) {
                    case TField(_, FEnum(en, ef)) if (TsType.isStdResultEnum(en.get())):
                        if (ef.name == "Ok") {
                            switch (stripWrap(arg).expr) {
                                case TLocal(v) if (frozenFill.exists(v.id)):
                                    return [indent(depth) + "return Object.freeze(" + localName(v) + ");"];
                                case _:
                                    return [indent(depth) + "return " + expr(arg) + ";"];
                            }
                        }
                        if (ef.name == "Err") {
                            imports.runtime("_BoringErr");
                            return [indent(depth) + 'throw new _BoringErr(${expr(arg)}, "${originSite(inner.pos)}");'];
                        }
                    case _:
                }
            case TLocal(v) if (TsType.isStdResultType(v.t) && !unboxedResultLocals.exists(v.id)):
                imports.runtime("_BoringErr");
                final name = localName(v);
                return [
                    indent(depth) + 'if (!$name.ok) throw new _BoringErr($name.error, "${originSite(inner.pos)}");',
                    indent(depth) + 'return $name.value;'
                ];
            case _:
        }
        return null;
    }

    function resultTailLines(ret:TypedExpr, depth:Int):Null<Array<String>> {
        final direct = resultReturnLines(ret, depth);
        if (direct != null) {
            return direct;
        }
        final inner = stripWrap(ret);
        return switch (inner.expr) {
            case TSwitch(_, _, _):
                switchReturn(inner, depth, null, true);
            case TBlock(ss) if (ss.length > 0):
                final tail = resultTailLines(ss[ss.length - 1], depth);
                if (tail == null) {
                    null;
                } else {
                    final out:Array<String> = [];
                    for (i in 0...(ss.length - 1)) {
                        for (l in stmtLines(ss[i], depth))
                            out.push(l);
                    }
                    for (l in tail)
                        out.push(l);
                    out;
                }
            case TIf(cond, thenExpr, elseExpr):
                final thenTail = resultTailLines(thenExpr, depth + 1);
                final elseTail = elseExpr != null ? resultTailLines(elseExpr, depth + 1) : null;
                if (thenTail == null && elseTail == null) {
                    null;
                } else {
                    final out = [indent(depth) + "if (" + expr(cond) + ") {"];
                    if (thenTail != null) {
                        for (l in thenTail)
                            out.push(l);
                    } else {
                        out.push(indent(depth + 1) + "return " + returnValue(thenExpr) + ";");
                    }
                    if (elseExpr != null) {
                        out.push(indent(depth) + "} else {");
                        if (elseTail != null) {
                            for (l in elseTail)
                                out.push(l);
                        } else {
                            out.push(indent(depth + 1) + "return " + returnValue(elseExpr) + ";");
                        }
                    }
                    out.push(indent(depth) + "}");
                    out;
                }
            case _:
                null;
        };
    }

    function markUnboxedResultLocals(stmts:Array<TypedExpr>):Void {
        function scan(e:Null<TypedExpr>):Void {
            if (e == null)
                return;
            final inner = stripWrap(e);
            switch (inner.expr) {
                case TSwitch(subj, cases, def):
                    final se = switch (stripWrap(subj).expr) {
                        case TEnumIndex(x): stripWrap(x);
                        case _: stripWrap(subj);
                    };
                    if (matchResultPropagation(se, cases, def) != null) {
                        switch (se.expr) {
                            case TLocal(v):
                                unboxedResultLocals.set(v.id, true);
                            case _:
                        }
                    }
                case _:
            }
            TypedExprTools.iter(e, scan);
        }
        for (s in stmts)
            scan(s);
    }

    function matchResultPropagation(se:TypedExpr, cases:Array<{values:Array<TypedExpr>, expr:TypedExpr}>, def:Null<TypedExpr>):Null<{
        kind:String,
        subject:TypedExpr,
        errVarId:Int,
        mapFn:Null<TypedExpr>,
        pos:haxe.macro.Expr.Position
    }> {
        if (currentResultParams == null || def != null || cases.length != 2)
            return null;
        final rp = TsType.stdResultParams(se.t);
        if (rp == null)
            return null;
        final en = switch (Context.follow(se.t)) {
            case TEnum(er, _): er.get();
            case _: return null;
        };
        final okEf = en.constructs.get("Ok");
        final errEf = en.constructs.get("Err");
        if (okEf == null || errEf == null)
            return null;
        var okCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        var errCase:Null<{values:Array<TypedExpr>, expr:TypedExpr}> = null;
        for (c in cases) {
            if (c.values.length != 1)
                return null;
            switch (c.values[0].expr) {
                case TConst(TInt(i)) if (i == okEf.index): okCase = c;
                case TConst(TInt(i)) if (i == errEf.index): errCase = c;
                case _: return null;
            }
        }
        if (okCase == null || errCase == null)
            return null;
        final subjectLocal = switch (se.expr) {
            case TLocal(l): l.id;
            case _: -1;
        };
        if (subjectLocal < 0)
            return null;

        function unpackArm(armExpr:TypedExpr, expectedEfIndex:Int):Null<{vid:Int, tail:TypedExpr}> {
            final boundIds:Map<Int, Bool> = [];
            var lastBoundId = -1;
            var tail:Null<TypedExpr> = null;
            var ok = true;
            function walk(bs:Array<TypedExpr>):Void {
                for (s in bs) {
                    if (!ok)
                        return;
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
            if (!ok || lastBoundId < 0 || tail == null)
                return null;
            return {vid: lastBoundId, tail: tail};
        }

        final okArm = unpackArm(okCase.expr, okEf.index);
        if (okArm == null)
            return null;
        switch (stripWrap(okArm.tail).expr) {
            case TLocal(l) if (l.id == okArm.vid):
            case _: return null;
        }
        final errArm = unpackArm(errCase.expr, errEf.index);
        if (errArm == null)
            return null;
        final retInner = switch (stripWrap(errArm.tail).expr) {
            case TReturn(r) if (r != null): stripWrap(r);
            case _: return null;
        };
        final errArgs = switch (retInner.expr) {
            case TCall(retFn, rArgs) if (rArgs.length == 1):
                switch (stripWrap(retFn).expr) {
                    case TField(_, FEnum(retEn, retEf)) if (TsType.isStdResultEnum(retEn.get()) && retEf.name == "Err"):
                        rArgs;
                    case _: return null;
                }
            case _: return null;
        };
        final errArg = stripWrap(errArgs[0]);
        return switch (errArg.expr) {
            case TLocal(l) if (l.id == errArm.vid):
                {kind: "try", subject: se, errVarId: errArm.vid, mapFn: null, pos: errInnerPos(errArm.tail)};
            case TCall(mapFn, [mapArg]):
                switch (stripWrap(mapArg).expr) {
                    case TLocal(l) if (l.id == errArm.vid):
                        {kind: "tryMap", subject: se, errVarId: errArm.vid, mapFn: stripWrap(mapFn), pos: errInnerPos(errArm.tail)};
                    case _: null;
                }
            case _: null;
        };
    }

    static function errInnerPos(e:TypedExpr):haxe.macro.Expr.Position {
        return e.pos;
    }

    function renderResultMapCall(mapFn:TypedExpr, errExpr:String):String {
        return switch (mapFn.expr) {
            case TField(_, FEnum(en, ef)):
                final targetEn = en.get();
                final enumLocal = imports.typeName(targetEn.module, targetEn.name);
                final pname = payloadName(ef, 0);
                '({ kind: "${ef.name}", $pname: $errExpr } as $enumLocal)';
            case _:
                expr(mapFn) + "(" + errExpr + ")";
        };
    }

    function tryResultPropBindingLines(v:TVar, sw:TypedExpr, depth:Int):Null<Array<String>> {
        final inner = stripWrap(sw);
        final parts = switch (inner.expr) {
            case TSwitch(subj, cases, def): {subj: subj, cases: cases, def: def};
            case _: return null;
        };
        final se = switch (stripWrap(parts.subj).expr) {
            case TEnumIndex(x): stripWrap(x);
            case _: stripWrap(parts.subj);
        };
        final prop = matchResultPropagation(se, parts.cases, parts.def);
        if (prop == null)
            return null;
        final kw = mutated.exists(v.id) ? "let" : "const";
        if (prop.kind == "try") {
            return [indent(depth) + '$kw ${localName(v)} = ${expr(prop.subject)};'];
        }
        final rp = TsType.stdResultParams(prop.subject.t);
        final errType = rp != null ? types.of(rp.err) : "unknown";
        final exName = "__ex" + (resultTempCounter++);
        final site = originSite(prop.pos);
        imports.runtime("_BoringErr");
        final mapped = renderResultMapCall(prop.mapFn, '($exName.payload as $errType)');
        return [
            indent(depth) + 'let ${localName(v)}: ${types.of(v.t)};',
            indent(depth) + 'try {',
            indent(depth + 1) + '${localName(v)} = ${expr(prop.subject)};',
            indent(depth) + '} catch ($exName) {',
            indent(depth + 1) + 'if (!($exName instanceof _BoringErr)) throw $exName;',
            indent(depth + 1) + '$exName.pushTrace("$site");',
            indent(depth + 1) + 'throw new _BoringErr($mapped, $exName.origin, $exName.trail);',
            indent(depth) + '}'
        ];
    }

    function isResultPropagationSubject(sw:TypedExpr, varId:Int):Bool {
        final parts = switch (sw.expr) {
            case TSwitch(subj, cases, def): {subj: subj, cases: cases, def: def};
            case _: return false;
        };
        final se = switch (stripWrap(parts.subj).expr) {
            case TEnumIndex(x): stripWrap(x);
            case _: stripWrap(parts.subj);
        };
        if (matchResultPropagation(se, parts.cases, parts.def) == null)
            return false;
        return switch (se.expr) {
            case TLocal(v): v.id == varId;
            case _: false;
        };
    }

    function renderPropagatedResultSubject(subj:TypedExpr, pos:haxe.macro.Expr.Position, mapFn:Null<TypedExpr>):Null<String> {
        return switch (stripWrap(subj).expr) {
            case TCall(fn, [arg]):
                switch (stripWrap(fn).expr) {
                    case TField(_, FEnum(en, ef)) if (TsType.isStdResultEnum(en.get())):
                        if (ef.name == "Ok") {
                            expr(arg);
                        } else if (ef.name == "Err") {
                            imports.runtime("_BoringErr");
                            final site = originSite(pos);
                            final errText = mapFn != null ? renderResultMapCall(mapFn, expr(arg)) : expr(arg);
                            '(() => { throw new _BoringErr($errText, "$site"); })()';
                        } else {
                            null;
                        }
                    case _: null;
                }
            case _: null;
        };
    }

    function tryResultPropExpressionWithInit(sw:TypedExpr, init:TypedExpr):Null<String> {
        final parts = switch (sw.expr) {
            case TSwitch(subj, cases, def): {subj: subj, cases: cases, def: def};
            case _: return null;
        };
        final se = switch (stripWrap(parts.subj).expr) {
            case TEnumIndex(x): stripWrap(x);
            case _: stripWrap(parts.subj);
        };
        final prop = matchResultPropagation(se, parts.cases, parts.def);
        if (prop == null)
            return null;
        final ctorProp = renderPropagatedResultSubject(init, prop.pos, prop.kind == "try" ? null : prop.mapFn);
        if (ctorProp != null) {
            return ctorProp;
        }
        if (prop.kind == "try") {
            return expr(init);
        }
        final rp = TsType.stdResultParams(prop.subject.t);
        final errType = rp != null ? types.of(rp.err) : "unknown";
        final exName = "__ex" + (resultTempCounter++);
        final site = originSite(prop.pos);
        imports.runtime("_BoringErr");
        final mapped = renderResultMapCall(prop.mapFn, '($exName.payload as $errType)');
        return '(() => { try { return ${expr(init)}; } catch ($exName) { if (!($exName instanceof _BoringErr)) throw $exName; $exName.pushTrace("$site"); throw new _BoringErr($mapped, $exName.origin, $exName.trail); } })()';
    }

    function tryResultPropExpression(sw:TypedExpr):Null<String> {
        final parts = switch (sw.expr) {
            case TSwitch(subj, cases, def): {subj: subj, cases: cases, def: def};
            case _: return null;
        };
        final se = switch (stripWrap(parts.subj).expr) {
            case TEnumIndex(x): stripWrap(x);
            case _: stripWrap(parts.subj);
        };
        final prop = matchResultPropagation(se, parts.cases, parts.def);
        if (prop == null)
            return null;
        final ctorProp = renderPropagatedResultSubject(prop.subject, prop.pos, prop.kind == "try" ? null : prop.mapFn);
        if (ctorProp != null) {
            return ctorProp;
        }
        if (prop.kind == "try") {
            return expr(prop.subject);
        }
        final rp = TsType.stdResultParams(prop.subject.t);
        final errType = rp != null ? types.of(rp.err) : "unknown";
        final exName = "__ex" + (resultTempCounter++);
        final site = originSite(prop.pos);
        imports.runtime("_BoringErr");
        final mapped = renderResultMapCall(prop.mapFn, '($exName.payload as $errType)');
        return '(() => { try { return ${expr(prop.subject)}; } catch ($exName) { if (!($exName instanceof _BoringErr)) throw $exName; $exName.pushTrace("$site"); throw new _BoringErr($mapped, $exName.origin, $exName.trail); } })()';
    }

    function resultSwitchReturn(
        sw:TypedExpr,
        se:TypedExpr,
        cases:Array<{values:Array<TypedExpr>, expr:TypedExpr}>,
        def:Null<TypedExpr>,
        depth:Int,
        armTailPrefix:Null<String> = null,
        unboxResultTail:Bool = false
    ):Null<Array<String>> {
        final rp = TsType.stdResultParams(se.t);
        if (rp == null)
            return null;
        final en = switch (Context.follow(se.t)) {
            case TEnum(er, _): er.get();
            case _: return null;
        };
        final okEf = en.constructs.get("Ok");
        final errEf = en.constructs.get("Err");
        if (okEf == null || errEf == null)
            return null;
        // Partition cases into Ok arm and Err arms (preserving sub-switches / nested patterns on Err).
        final okCases:Array<{values:Array<TypedExpr>, expr:TypedExpr}> = [];
        final errCases:Array<{values:Array<TypedExpr>, expr:TypedExpr}> = [];
        for (c in cases) {
            var isOk = false;
            for (v in c.values) {
                switch (v.expr) {
                    case TConst(TInt(i)) if (i == okEf.index): isOk = true;
                    case _:
                }
            }
            if (isOk) okCases.push(c) else errCases.push(c);
        }
        // Unboxed propagation switch inside Result-returning function.
        final prop = matchResultPropagation(se, cases, def);
        if (prop != null) {
            if (prop.kind == "try") {
                return [indent(depth) + (armTailPrefix == null ? "return " : armTailPrefix) + expr(prop.subject) + ";"];
            }
            final errType = types.of(rp.err);
            final exName = "__ex" + (resultTempCounter++);
            final site = originSite(prop.pos);
            imports.runtime("_BoringErr");
            final mapped = renderResultMapCall(prop.mapFn, '($exName.payload as $errType)');
            return [
                indent(depth) + 'try {',
                indent(depth + 1) + (armTailPrefix == null ? "return " : armTailPrefix) + '${expr(prop.subject)};',
                indent(depth) + '} catch ($exName) {',
                indent(depth + 1) + 'if (!($exName instanceof _BoringErr)) throw $exName;',
                indent(depth + 1) + '$exName.pushTrace("$site");',
                indent(depth + 1) + 'throw new _BoringErr($mapped, $exName.origin, $exName.trail);',
                indent(depth) + '}'
            ];
        }
        // Direct switch on a Result-returning call: try { const __v = call(); ... } catch (__ex) { ... }
        if (isResultReturningCall(se)) {
            final okTmp = "__res" + (resultTempCounter++);
            final exName = "__ex" + (resultTempCounter++);
            final errTmp = "__err" + (resultTempCounter++);
            final errType = types.of(rp.err);
            imports.runtime("_BoringErr");
            final out:Array<String> = [];
            out.push(indent(depth) + "try {");
            out.push(indent(depth + 1) + 'const $okTmp = ${expr(se)};');
            for (c in okCases) {
                for (l in armLinesWithResultOverride(c.expr, se, okEf.index, okTmp, depth + 1, armTailPrefix, unboxResultTail))
                    out.push(l);
            }
            out.push(indent(depth) + '} catch ($exName) {');
            out.push(indent(depth + 1) + 'if (!($exName instanceof _BoringErr)) throw $exName;');
            out.push(indent(depth + 1) + 'const $errTmp = $exName.payload as $errType;');
            if (errCases.length == 1) {
                for (l in armLinesWithResultOverride(errCases[0].expr, se, errEf.index, errTmp, depth + 1, armTailPrefix, unboxResultTail))
                    out.push(l);
            } else if (def != null) {
                for (l in armLines(def, depth + 1, armTailPrefix, false, unboxResultTail))
                    out.push(l);
            }
            out.push(indent(depth) + "}");
            return out;
        }
        // Materialized BoringResult<T, E> switch: narrow with === true / === false
        // so tsc accepts .value and .error even when strictNullChecks is off.
        final out:Array<String> = [];
        final subjName = switch (stripWrap(se).expr) {
            case TLocal(_): expr(se);
            case _:
                final tmp = "__res" + (resultTempCounter++);
                out.push(indent(depth) + 'const $tmp = ${expr(se)};');
                tmp;
        };
        out.push(indent(depth) + 'if ($subjName.ok === true) {');
        for (c in okCases) {
            for (l in armLines(c.expr, depth + 1, armTailPrefix, false, unboxResultTail))
                out.push(l);
        }
        out.push(indent(depth) + '} else {');
        if (errCases.length == 1) {
            for (l in armLines(errCases[0].expr, depth + 1, armTailPrefix, false, unboxResultTail))
                out.push(l);
        } else if (def != null) {
            for (l in armLines(def, depth + 1, armTailPrefix, false, unboxResultTail))
                out.push(l);
        }
        out.push(indent(depth) + '}');
        return out;
    }

    function armLinesWithResultOverride(armExpr:TypedExpr, se:TypedExpr, efIndex:Int, replacement:String, depth:Int, armTailPrefix:Null<String> = null, unboxResultTail:Bool = false):Array<String> {
        final seId = switch (se.expr) {
            case TLocal(v): v.id;
            case _: -1;
        };
        final saved:Array<{id:Int, prev:Null<String>}> = [];
        function overrideWalk(x:TypedExpr):Void {
            switch (x.expr) {
                case TVar(v, init) if (init != null):
                    switch (stripWrap(init).expr) {
                        case TEnumParameter(s2, ef2, 0) if (ef2.index == efIndex && (seId < 0 || switch (stripWrap(s2).expr) {
                            case TLocal(l2): l2.id == seId;
                            case _: false;
                        })):
                            saved.push({id: v.id, prev: subst.get(v.id)});
                            subst.set(v.id, replacement);
                        case TLocal(src) if (subst.exists(src.id)):
                            saved.push({id: v.id, prev: subst.get(v.id)});
                            subst.set(v.id, subst.get(src.id));
                        case _:
                    }
                case _:
            }
            TypedExprTools.iter(x, overrideWalk);
        }
        overrideWalk(armExpr);
        final lines = armLines(armExpr, depth, armTailPrefix, false, unboxResultTail);
        for (entry in saved) {
            if (entry.prev == null) subst.remove(entry.id) else subst.set(entry.id, entry.prev);
        }
        return lines;
    }

    function fail(e:Null<TypedExpr>, message:String):Dynamic {
        final pos = e != null ? e.pos : Context.currentPos();
        Context.error("ts target: " + message, pos);
        return null;
    }
}
#end

package brbr.targets.kotlin;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrQueries;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.passes.DefaultArgPass;
import brbr.passes.DefaultArgPass.DefaultArgValue;
import brbr.passes.ExprNorm;
import brbr.pipeline.CompileContext;
import brbr.policy.Destination;
import brbr.policy.Destination.DestinationRole;
import brbr.policy.FloatPrecision;
import brbr.policy.LoweredValue.Lowered;
import brbr.policy.LoweredValue.Presence;
import brbr.policy.PolicyQueries;
import brbr.policy.PolicyQueries.Int64Op;
import brbr.policy.PolicyQueries.KeyDomain;
import brbr.policy.PolicyQueries.StdStringCategory;
import brbr.targets.kotlin.KotlinCoerce.CoerceRecord;
import brbr.targets.kotlin.KotlinDecl.KotlinExprHooks;
import brbr.targets.kotlin.KotlinDecl.KotlinInitBlock;
import brbr.targets.kotlin.KotlinPreparedFunction.IntStringEntry;
import brbr.targets.kotlin.KotlinPreparedFunction.KotlinBodyContext;
import brbr.targets.kotlin.KotlinPreparedFunction.StringIntEntry;
import brbr.targets.kotlin.KotlinPreparedFunction.StringPairMapEntry;

/**
 * Pure Boring expression and statement lowering from structured BIR to Kotlin.
 * Implements `KotlinExprHooks` consumed by `KotlinDecl` and mirrors Kotlin
 * target semantics: half-up `Math.round`, presence coercion via `KotlinCoerce`,
 * smart-cast narrowing stability, `when` pattern matching, sealed exceptions,
 * `data class`, `@JvmInline value class`, and standard-library lowerings.
 */
class KotlinExpr {
	final imports:KotlinImports;
	final types:KotlinType;
	final state:KotlinEmissionState;
	final view:IrView;
	final ctx:CompileContext;
	final coercer:KotlinCoerce;

	final subst:Array<IntStringEntry>;
	final boundNames:Array<IntStringEntry>;
	final usedNames:Array<String>;
	final localNames:Array<IntStringEntry>;
	final emittedLocalNames:Array<StringIntEntry>;
	final nonNullFields:Array<String>;
	final smartCastUnstableFields:Array<String>;
	final nonNullLocals:Array<Int>;
	final mutatedIds:Array<Int>;
	final closureWrittenIds:Array<Int>;
	final catchVarIds:Array<Int>;
	final mutableArrayIds:Array<Int>;
	final enumVariants:Array<IntStringEntry>;
	final enumVariantExprs:Array<StringPairMapEntry>;
	final directResultLocals:Array<Int>;
	final localFuncIds:Array<Int>;
	final fpInt64HalvesIds:Array<Int>;
	final kotlinNullableVarIds:Array<Int>;
	final localArrayLikeIds:Array<Int>;
	final widenedListElemTypes:Array<IntStringEntry>;

	var decodeBoundary:Bool;
	var inTestRunnerLambda:Bool;
	var currentBlockStmts:Array<IrExpr>;
	var lambdaReturnLabel:Null<String>;
	var lambdaLabelCounter:Int;
	var mutableArrayAccess:Bool;
	var currentClass:Null<IrClassDecl>;
	var currentField:Null<String>;
	var currentReturnType:Null<IrType>;
	var currentReturnAllowsNullable:Bool;
	var expectedExprType:Null<IrType>;
	var valueTypeReceiverName:String;
	var valueTypeFieldName:String;
	var prepared:Null<KotlinPreparedFunction>;
	var hiddenCounter:Int;
	var tempCounter:Int;
	final switchSubjectRaw:Array<String>;
	final switchSubjectVar:Array<String>;
	var switchSubjectCounter:Int;

	public function new(
		imports:KotlinImports,
		types:KotlinType,
		state:KotlinEmissionState,
		view:IrView,
		ctx:CompileContext
	) {
		this.imports = imports;
		this.types = types;
		this.state = state;
		this.view = view;
		this.ctx = ctx;
		this.coercer = new KotlinCoerce(ctx);

		this.subst = [];
		this.boundNames = [];
		this.usedNames = [];
		this.localNames = [];
		this.emittedLocalNames = [];
		this.nonNullFields = [];
		this.smartCastUnstableFields = [];
		this.nonNullLocals = [];
		this.mutatedIds = [];
		this.closureWrittenIds = [];
		this.catchVarIds = [];
		this.mutableArrayIds = [];
		this.enumVariants = [];
		this.enumVariantExprs = [];
		this.directResultLocals = [];
		this.localFuncIds = [];
		this.fpInt64HalvesIds = [];
		this.kotlinNullableVarIds = [];
		this.localArrayLikeIds = [];
		this.widenedListElemTypes = [];

		this.decodeBoundary = false;
		this.inTestRunnerLambda = false;
		this.currentBlockStmts = [];
		this.lambdaReturnLabel = null;
		this.lambdaLabelCounter = 0;
		this.mutableArrayAccess = false;
		this.currentClass = null;
		this.currentField = null;
		this.currentReturnType = null;
		this.currentReturnAllowsNullable = false;
		this.expectedExprType = null;
		this.valueTypeReceiverName = "";
		this.valueTypeFieldName = "";
		this.prepared = null;
		this.hiddenCounter = 0;
		this.tempCounter = 0;
		this.switchSubjectRaw = [];
		this.switchSubjectVar = [];
		this.switchSubjectCounter = 0;
	}

	/**
	 * Callback table consumed by `KotlinDecl`.
	 */
	public function hooks():KotlinExprHooks {
		return {
			resetLocalNames: resetLocalNames,
			reserveName: reserveName,
			localName: localName,
			bindLocalName: bindLocalName,
			boundNameOf: boundNameOf,
			adoptParamName: adoptParamName,
			rawExpression: rawExpression,
			rawArrayExpression: rawArrayExpression,
			topLevelStatements: topLevelStatements,
			preparedInitializer: preparedInitializer,
			initBlockStatements: initBlockStatements,
			functionBody: functionBody,
			returnWidening: returnWidening,
			valueTypeConstructorBody: valueTypeConstructorBody,
			valueTypeFunctionBody: valueTypeFunctionBody,
			defaultArgText: defaultArgText,
			constValFloatLiteral: constValFloatLiteral,
			payloadName: payloadName,
			setDecodeBoundary: setDecodeBoundary,
			setTestRunnerLambda: setTestRunnerLambda,
			isFloatType: isFloatType,
			isIntOrLongType: isIntOrLongType
		};
	}

	public function coerceRecords():Array<CoerceRecord> {
		return coercer.records;
	}

	// ------------------------------------------------------------------
	// Hook state & naming helpers
	// ------------------------------------------------------------------

	public function resetLocalNames():Void {
		clearIntString(localNames);
		clearStringInt(emittedLocalNames);
		clearIntString(subst);
		clearIntString(boundNames);
		clearStrings(usedNames);
		clearStrings(nonNullFields);
		clearStrings(smartCastUnstableFields);
		clearInts(nonNullLocals);
		clearInts(mutatedIds);
		clearInts(closureWrittenIds);
		clearInts(catchVarIds);
		clearInts(mutableArrayIds);
		clearIntString(enumVariants);
		clearStringPairs(enumVariantExprs);
		clearInts(directResultLocals);
		clearInts(localFuncIds);
		clearInts(fpInt64HalvesIds);
		clearInts(kotlinNullableVarIds);
		clearInts(localArrayLikeIds);
		while (widenedListElemTypes.length > 0) {
			widenedListElemTypes.pop();
		}
		hiddenCounter = 0;
		tempCounter = 0;
	}

	public function reserveName(name:String):Void {
		if (usedNames.indexOf(name) < 0) {
			usedNames.push(name);
		}
	}

	public function bindLocalName(v:IrVar, name:String):Void {
		setIntString(subst, v.id, name);
		setIntString(boundNames, v.id, name);
		reserveName(name);
	}

	public function boundNameOf(v:IrVar):Null<String> {
		return getIntString(boundNames, v.id);
	}

	public function adoptParamName(v:IrVar, name:String):Void {
		if (getIntString(localNames, v.id) != null) {
			return;
		}
		var esc = KotlinNameEscape.escape(name);
		setIntString(localNames, v.id, esc);
		setStringInt(emittedLocalNames, esc, v.id);
		reserveName(name);
	}

	public function localName(v:IrVar):String {
		var sub = getIntString(subst, v.id);
		if (sub != null) {
			return sub;
		}
		var existing = getIntString(localNames, v.id);
		if (existing != null) {
			return existing;
		}
		var base = v.name == "" ? "_t" : v.name;
		var candidate = base;
		var suffix = 0;
		while (true) {
			var owner = getStringInt(emittedLocalNames, candidate);
			if (owner == null || owner == v.id) {
				break;
			}
			suffix = suffix + 1;
			candidate = base + "_" + Std.string(suffix);
		}
		var esc = KotlinNameEscape.escape(candidate);
		setIntString(localNames, v.id, esc);
		setStringInt(emittedLocalNames, esc, v.id);
		reserveName(candidate);
		return esc;
	}

	public function setDecodeBoundary(value:Bool):Void {
		decodeBoundary = value;
	}

	public function setTestRunnerLambda(enabled:Bool):Void {
		inTestRunnerLambda = enabled;
	}

	public function isFloatType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TFloat(_): true;
			case TAbstract(fullName, _, _): fullName == "Float" || fullName == "StdTypes.Float";
			case TNull(inner): isFloatType(inner);
			case _: false;
		};
	}

	public function isIntOrLongType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TInt(_): true;
			case TAbstract(fullName, _, _):
				fullName == "Int" || fullName == "StdTypes.Int" || fullName == "haxe.Int64";
			case TNull(inner): isIntOrLongType(inner);
			case _: false;
		};
	}

	public function constValFloatLiteral(s:String):String {
		return floatLiteral(s);
	}

	public function payloadName(enumFullName:String, ctorName:String, index:Int):String {
		var en = view.getEnum(enumFullName);
		if (en != null) {
			var i = 0;
			while (i < en.ctors.length) {
				if (en.ctors[i].name == ctorName && index >= 0 && index < en.ctors[i].args.length) {
					return KotlinNameEscape.escape(en.ctors[i].args[index].name);
				}
				i = i + 1;
			}
		}
		return "p" + Std.string(index);
	}

	public function defaultArgText(value:DefaultArgValue, targetType:IrType):String {
		return switch (value) {
			case DAVInt(v): isFloatType(targetType) ? intToFloatText(Std.string(v)) : Std.string(v);
			case DAVFloat(s): floatLiteral(s);
			case DAVString(s): quoteString(s);
			case DAVBool(b): b ? "true" : "false";
			case DAVNull: "null";
			case DAVEnum(enumFullName, ctorName, _):
				var mod = types.moduleOf(enumFullName);
				var name = KotlinType.shortNameOf(enumFullName);
				imports.requireType(mod, name);
				name + "." + ctorName;
		};
	}

	// ------------------------------------------------------------------
	// Entry points invoked by KotlinDecl
	// ------------------------------------------------------------------

	public function rawExpression(e:IrExpr):String {
		return expr(e);
	}

	public function rawArrayExpression(e:IrExpr, wrapper:String):String {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EArrayDecl(elements):
				var parts:Array<String> = [];
				var i = 0;
				while (i < elements.length) {
					parts.push(expr(elements[i]));
					i = i + 1;
				}
				wrapper + "(" + parts.join(", ") + ")";
			case _:
				rawExpression(e);
		};
	}

	public function topLevelStatements(e:IrExpr):String {
		var lines = blockLines(PolicyQueries.statementsOf(e), 0);
		return lines.join("\n");
	}

	public function preparedInitializer(cls:IrClassDecl, field:IrField, init:IrExpr):String {
		var savedClass = currentClass;
		var savedField = currentField;
		currentClass = cls;
		currentField = field.name;
		var prevMutable = mutableArrayAccess;
		mutableArrayAccess = ExprNorm.isArrayType(field.ty, view.symtab);
		var result = expr(init);
		mutableArrayAccess = prevMutable;
		currentClass = savedClass;
		currentField = savedField;
		return result;
	}

	public function initBlockStatements(cls:IrClassDecl, field:IrField, func:IrFunc):KotlinInitBlock {
		var lines:Array<String> = [];
		var assigned:Array<String> = [];
		var superDelegation:Null<String> = null;

		if (func.body == null) {
			return {lines: lines, assigned: assigned, superDelegation: superDelegation};
		}

		var savedClass = currentClass;
		var savedField = currentField;
		var savedRet = currentReturnType;
		currentClass = cls;
		currentField = field.name;
		currentReturnType = null;

		var bodyPrepared = prepareFunction(func.body, ConstructorBody, null, func.args);
		var savedPrepared = prepared;
		prepared = bodyPrepared;

		var ai = 0;
		while (ai < func.args.length) {
			adoptParamName(func.args[ai], func.args[ai].name);
			ai = ai + 1;
		}

		var stmts = PolicyQueries.statementsOf(func.body);
		var si = 0;
		while (si < stmts.length) {
			var s = ExprNorm.stripWrap(stmts[si]);
			switch (s.kind) {
				case ECall(callee, args) if (isSuperCall(callee)):
					var argParts:Array<String> = [];
					var j = 0;
					while (j < args.length) {
						var superArg = args[j];
						if (j == 0 && args.length == 1 && cls.superClass != null) {
							var unwrapped = unwrapSealedExceptionMessageArg(cls.superClass, superArg);
							if (unwrapped != null) {
								superArg = unwrapped;
							}
						}
						argParts.push(expr(superArg));
						j = j + 1;
					}
					superDelegation = "(" + argParts.join(", ") + ")";
				case EBinOp(BOAssign, lhs, rhs):
					var fieldName = thisFieldName(lhs);
					if (fieldName != null && assigned.indexOf(fieldName) < 0) {
						assigned.push(fieldName);
					}
					var stmtLines = statementLines(s, 0);
					var li = 0;
					while (li < stmtLines.length) {
						lines.push(stmtLines[li]);
						li = li + 1;
					}
				case _:
					var stmtLines = statementLines(s, 0);
					var li = 0;
					while (li < stmtLines.length) {
						lines.push(stmtLines[li]);
						li = li + 1;
					}
			}
			si = si + 1;
		}

		prepared = savedPrepared;
		currentClass = savedClass;
		currentField = savedField;
		currentReturnType = savedRet;
		return {lines: lines, assigned: assigned, superDelegation: superDelegation};
	}

	public function returnWidening(cls:IrClassDecl, field:IrField, func:IrFunc, allowNullableReturn:Bool):Bool {
		if (!allowNullableReturn || func.body == null) {
			return false;
		}
		if (KotlinType.isNullableType(func.retTy) || isVoidType(func.retTy)) {
			return false;
		}
		return returnsSafeCallNullable(func.body);
	}

	public function functionBody(cls:IrClassDecl, field:IrField, func:IrFunc, allowNullableReturn:Bool):Array<String> {
		if (func.body == null) {
			return [];
		}
		var savedClass = currentClass;
		var savedField = currentField;
		var savedRet = currentReturnType;
		var savedAllows = currentReturnAllowsNullable;
		var savedPrepared = prepared;
		var savedLocalNames = copyIntString(localNames);
		var savedEmitted = copyStringInt(emittedLocalNames);
		var savedUsed = usedNames.copy();
		var savedNonNull = nonNullLocals.copy();
		var savedNonNullFields = nonNullFields.copy();

		currentClass = cls;
		currentField = field.name;
		currentReturnType = func.retTy;
		currentReturnAllowsNullable = allowNullableReturn && returnsSafeCallNullable(func.body);
		prepared = prepareFunction(func.body, FunctionBody, func.retTy, func.args);

		var ai = 0;
		while (ai < func.args.length) {
			adoptParamName(func.args[ai], func.args[ai].name);
			ai = ai + 1;
		}

		var stmts = PolicyQueries.statementsOf(func.body);
		var out = blockLines(stmts, 1);

		prepared = savedPrepared;
		currentClass = savedClass;
		currentField = savedField;
		currentReturnType = savedRet;
		currentReturnAllowsNullable = savedAllows;
		replaceIntString(localNames, savedLocalNames);
		replaceStringInt(emittedLocalNames, savedEmitted);
		replaceStrings(usedNames, savedUsed);
		replaceInts(nonNullLocals, savedNonNull);
		replaceStrings(nonNullFields, savedNonNullFields);
		return out;
	}

	public function valueTypeConstructorBody(cls:IrClassDecl, field:IrField, func:IrFunc):Array<String> {
		if (func.body == null) {
			return [];
		}
		var savedClass = currentClass;
		var savedField = currentField;
		var savedRet = currentReturnType;
		currentClass = cls;
		currentField = field.name;
		currentReturnType = null;
		var stmts = PolicyQueries.statementsOf(func.body);
		var filtered:Array<IrExpr> = [];
		var si = 0;
		while (si < stmts.length) {
			var skip = switch (ExprNorm.stripWrap(stmts[si]).kind) {
				case EBinOp(BOAssign, lhs, _):
					switch (ExprNorm.stripWrap(lhs).kind) {
						case EConst(ICThis): true;
						case _: false;
					}
				case _: false;
			};
			if (!skip) {
				filtered.push(stmts[si]);
			}
			si = si + 1;
		}
		var out = blockLines(filtered, 1);
		currentClass = savedClass;
		currentField = savedField;
		currentReturnType = savedRet;
		return out;
	}

	public function valueTypeFunctionBody(cls:IrClassDecl, field:IrField, func:IrFunc, recvFieldName:String):Array<String> {
		if (func.body == null) {
			return [];
		}
		var savedRecv = valueTypeReceiverName;
		var savedFieldName = valueTypeFieldName;
		var savedSubst = copyIntString(subst);
		valueTypeFieldName = recvFieldName;
		if (func.args.length > 0 && func.args[0].name == "this") {
			valueTypeReceiverName = "this";
			setIntString(subst, func.args[0].id, "this");
		}
		var out = functionBody(cls, field, func, false);
		valueTypeReceiverName = savedRecv;
		valueTypeFieldName = savedFieldName;
		replaceIntString(subst, savedSubst);
		return out;
	}

	// ------------------------------------------------------------------
	// Prepared function analysis (smart-cast stability & writes)
	// ------------------------------------------------------------------

	function prepareFunction(
		root:IrExpr,
		kind:KotlinBodyContext,
		declaredReturn:Null<IrType>,
		args:Array<IrVar>
	):KotlinPreparedFunction {
		var writes:Array<Int> = [];
		var closureWrites:Array<Int> = [];
		var nullTested:Array<Int> = [];
		scanWrites(root, false, writes, closureWrites, nullTested);

		var wi = 0;
		while (wi < writes.length) {
			if (mutatedIds.indexOf(writes[wi]) < 0) {
				mutatedIds.push(writes[wi]);
			}
			wi = wi + 1;
		}
		var ci = 0;
		while (ci < closureWrites.length) {
			if (closureWrittenIds.indexOf(closureWrites[ci]) < 0) {
				closureWrittenIds.push(closureWrites[ci]);
			}
			ci = ci + 1;
		}

		var pf = new KotlinPreparedFunction(root, kind, declaredReturn, writes, closureWrites, nullTested);
		var ai = 0;
		while (ai < args.length) {
			if (!KotlinType.isNullableType(args[ai].ty)) {
				pf.markTargetEntryNonNull(args[ai].id);
			}
			ai = ai + 1;
		}
		pf.completed = true;
		return pf;
	}

	function scanWrites(
		e:IrExpr,
		insideClosure:Bool,
		writes:Array<Int>,
		closureWrites:Array<Int>,
		nullTested:Array<Int>
	):Void {
		switch (e.kind) {
			case EFunction(fn):
				if (fn.body != null) {
					scanWrites(fn.body, true, writes, closureWrites, nullTested);
				}
				return;
			case EBinOp(BOAssign, lhs, _) | EBinOp(BOAssignOp(_), lhs, _):
				var t = ExprNorm.stripWrap(lhs);
				switch (t.kind) {
					case ELocal(v):
						addUniqueInt(writes, v.id);
						if (insideClosure) {
							addUniqueInt(closureWrites, v.id);
						}
					case EArray(arr, _):
						switch (ExprNorm.stripWrap(arr).kind) {
							case ELocal(v):
								addUniqueInt(mutableArrayIds, v.id);
							case _:
						}
					case _:
				}
			case EUnOp(UOIncrement, _, operand) | EUnOp(UODecrement, _, operand):
				switch (ExprNorm.stripWrap(operand).kind) {
					case ELocal(v):
						addUniqueInt(writes, v.id);
						if (insideClosure) {
							addUniqueInt(closureWrites, v.id);
						}
					case _:
				}
			case EBinOp(BOEq, lhs, rhs) | EBinOp(BONotEq, lhs, rhs):
				var ls = ExprNorm.stripWrap(lhs);
				var rs = ExprNorm.stripWrap(rhs);
				if (isNullConst(rs)) {
					switch (ls.kind) {
						case ELocal(v): addUniqueInt(nullTested, v.id);
						case _:
					}
				} else if (isNullConst(ls)) {
					switch (rs.kind) {
						case ELocal(v): addUniqueInt(nullTested, v.id);
						case _:
					}
				}
			case _:
		}
		ExprNorm.iterChildren(e, function(child:IrExpr):Void {
			scanWrites(child, insideClosure, writes, closureWrites, nullTested);
		});
	}

	function returnsSafeCallNullable(e:IrExpr):Bool {
		var found = false;
		function hasNullBranch(v:IrExpr):Bool {
			var s = ExprNorm.stripWrap(v);
			return switch (s.kind) {
				case EConst(ICNull): true;
				case EIf(_, t, el): hasNullBranch(t) || (el != null && hasNullBranch(el));
				case _: false;
			};
		}
		function walk(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (node.kind) {
				case EFunction(_):
					return;
				case EReturn(val) if (val != null):
					if (hasNullBranch(val)) {
						found = true;
					}
					return;
				case _:
			}
			ExprNorm.iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	// ------------------------------------------------------------------
	// Statements
	// ------------------------------------------------------------------

	function blockLines(stmts:Array<IrExpr>, indent:Int, preserveTrailingNull:Bool = false):Array<String> {
		var savedBlockStmts = currentBlockStmts;
		currentBlockStmts = stmts;
		var lines:Array<String> = [];
		var i = 0;
		while (i < stmts.length) {
			var isLast = preserveTrailingNull && i == stmts.length - 1;
			var sl = statementLines(stmts[i], indent, isLast);
			var j = 0;
			while (j < sl.length) {
				lines.push(sl[j]);
				j = j + 1;
			}
			if (isLast) {
				switch (ExprNorm.stripMeta(stmts[i]).kind) {
					case EWhile(_, _, _):
						lines.push(indentPad(indent) + "null");
					case _:
				}
			}
			i = i + 1;
		}
		currentBlockStmts = savedBlockStmts;
		return lines;
	}

	function indentPad(level:Int):String {
		var s = "";
		var i = 0;
		while (i < level) {
			s = s + "    ";
			i = i + 1;
		}
		return s;
	}

	function statementLines(e:IrExpr, indent:Int, preserveTrailingNull:Bool = false):Array<String> {
		var pad = indentPad(indent);
		var s = ExprNorm.stripMeta(e);
		return switch (s.kind) {
			case EBlock(stmts):
				blockLines(stmts, indent, preserveTrailingNull);
			case EVar(v, init):
				[emitVarStmt(v, init, pad)];
			case EReturn(val):
				[emitReturnStmt(val, pad)];
			case EThrow(val):
				[pad + "throw " + wrapThrowableExpr(val)];
			case EBreak:
				[pad + "break"];
			case EContinue:
				[pad + "continue"];
			case EIf(cond, thenB, elseB):
				emitIfLines(cond, thenB, elseB, indent, preserveTrailingNull);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				emitRangeForLines(iterVar, startExpr, endExpr, body, indent);
			case EWhile(cond, body, isDoWhile):
				emitWhileLines(cond, body, isDoWhile, indent);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				var switchAsExpr = preserveTrailingNull && !(isExhaustive && cases.length > 0 && allSwitchArmsSingleReturn(cases, defaultBody));
				emitSwitchLines(subject, cases, defaultBody, isExhaustive, indent, switchAsExpr);
			case ETry(body, catches):
				emitTryLines(body, catches, indent);
			case EConst(ICNull):
				preserveTrailingNull ? [pad + "null"] : [];
			case _:
				[pad + expr(s)];
		};
	}

	function emitVarStmt(v:IrVar, init:Null<IrExpr>, pad:String):String {
		var name = localName(v);
		var isMutable = v.isMutable || mutatedIds.indexOf(v.id) >= 0;
		var kw = isMutable ? "var" : "val";
		var declaredTy = v.ty;

		if (init == null) {
			var tyText = types.of(declaredTy);
			return pad + kw + " " + name + ": " + tyText;
		}

		var initStripped = ExprNorm.stripWrap(init);
		if (!isMutable) {
			switch (initStripped.kind) {
				case EFunction(func) if (func.body != null && containsLocalRef(func.body, v.id)):
					addUniqueInt(localFuncIds, v.id);
					return emitLocalFunDecl(name, func, pad);
				case _:
			}
		}
		var prevMutable = mutableArrayAccess;
		mutableArrayAccess = isMutable || mutableArrayIds.indexOf(v.id) >= 0 || ExprNorm.isArrayType(declaredTy, view.symtab);
		var initText = exprWithExpected(init, declaredTy);
		mutableArrayAccess = prevMutable;

		if (isNullConst(initStripped)) {
			addUniqueInt(kotlinNullableVarIds, v.id);
			var tyText = KotlinType.isNullableType(declaredTy)
				? types.of(declaredTy)
				: types.of(types.makeNullable(declaredTy));
			return pad + kw + " " + name + ": " + tyText + " = null";
		}

		if (!KotlinType.isNullableType(declaredTy) && exprCanBeNull(initStripped)) {
			addUniqueInt(kotlinNullableVarIds, v.id);
			declaredTy = types.makeNullable(declaredTy);
		}
		var destAllowsNull = KotlinType.isNullableType(declaredTy);
		var presence = presenceOf(init);
		var coerced = coercer.coerce(
			{text: initText, storage: null, presence: presence, errorDomain: null, unit: null, origin: null, span: init.span},
			{type: null, admitsAbsence: destAllowsNull, role: Assignment(name), errorSlot: null}
		);

		var mapValTy = mapGetValueType(initStripped);
		if (mapValTy != null) {
			var mv = unwrapNullType(IrQueries.follow(mapValTy, view.symtab));
			if (ExprNorm.isArrayType(mv, view.symtab) || ExprNorm.isReadOnlyArrayType(mv, view.symtab)) {
				addUniqueInt(localArrayLikeIds, v.id);
			}
		}
		if (StringTools.startsWith(coerced, "mapBuilder(")) {
			var mbArgs = inferMapBuilderTypeArgs(v.id, currentBlockStmts);
			if (mbArgs != "") {
				coerced = "mapBuilder" + mbArgs + coerced.substr("mapBuilder".length);
			}
		}
		var tyText = types.of(declaredTy);
		switch (initStripped.kind) {
			case EArrayDecl(elements) if (elements.length >= 2):
				var elemNames:Array<String> = [];
				var distinctNames:Array<String> = [];
				var ei = 0;
				while (ei < elements.length) {
					var eClass = classOrInterfaceNameOf(unwrapNullType(elements[ei].ty));
					if (eClass != null) {
						elemNames.push(eClass);
						if (distinctNames.indexOf(eClass) < 0) {
							distinctNames.push(eClass);
						}
					}
					ei = ei + 1;
				}
				if (distinctNames.length >= 2 && elemNames.length == elements.length) {
					var sup = commonSupertypeName(distinctNames);
					var declElem = ExprNorm.arrayElementType(unwrapNullType(declaredTy), view.symtab);
					var declElemName = declElem != null ? classOrInterfaceNameOf(unwrapNullType(declElem)) : null;
					if (sup != null && sup != declElemName) {
						var supShort = KotlinType.shortNameOf(sup);
						imports.requireType(types.moduleOf(sup), supShort);
						var qSup = imports.qualify(types.moduleOf(sup), supShort);
						var isRo = StringTools.startsWith(tyText, "List<");
						var nullSuffix = StringTools.endsWith(tyText, "?") ? "?" : "";
						tyText = (isRo ? "List<" : "MutableList<") + qSup + ">" + nullSuffix;
						widenedListElemTypes.push({key: v.id, value: qSup});
					}
				}
			case EArray(arrExpr, _):
				switch (ExprNorm.stripWrap(arrExpr).kind) {
					case ELocal(arrVar):
						var widenedElem:Null<String> = null;
						var wi = widenedListElemTypes.length - 1;
						while (wi >= 0) {
							if (widenedListElemTypes[wi].key == arrVar.id) {
								widenedElem = widenedListElemTypes[wi].value;
								break;
							}
							wi = wi - 1;
						}
						if (widenedElem != null) {
							var nullSuffix = destAllowsNull ? "?" : "";
							tyText = widenedElem + nullSuffix;
						}
					case _:
				}
			case EIf(_, tBranch, elBranch) if (elBranch != null):
				var tName = classOrInterfaceNameOf(unwrapNullType(tBranch.ty));
				var eName = classOrInterfaceNameOf(unwrapNullType(elBranch.ty));
				if (tName != null && eName != null && tName != eName) {
					var sup = commonSupertypeName([tName, eName]);
					var declName = classOrInterfaceNameOf(unwrapNullType(declaredTy));
					if (sup != null && sup != declName) {
						var supShort = KotlinType.shortNameOf(sup);
						imports.requireType(types.moduleOf(sup), supShort);
						var qSup = imports.qualify(types.moduleOf(sup), supShort);
						var nullSuffix = destAllowsNull ? "?" : "";
						tyText = qSup + nullSuffix;
					}
				}
			case _:
		}
		if (valueTypeFieldOf(declaredTy) == null) {
			var vtInit = valueTypeFieldOf(initStripped.ty);
			if (vtInit != null && types.of(vtInit.underlying) == tyText && !StringTools.endsWith(coerced, "." + vtInit.field)) {
				coerced = (KotlinCoerce.isAtomicAppendTarget(coerced) ? coerced : "(" + coerced + ")") + "." + vtInit.field;
			}
		}
		if (isFloatType(declaredTy) && isIntLiteralExpr(initStripped)) {
			coerced = intToFloatText(coerced);
		}
		if (isIntOrLongType(declaredTy) && isLongType(declaredTy) && isIntLiteralExpr(initStripped)) {
			coerced = coerced + "L";
		}
		var isEnumParamInit = switch (initStripped.kind) {
			case EEnumParameter(_, _, _, _): true;
			case _: false;
		};
		var isSwitchMutableListInit = StringTools.startsWith(tyText, "MutableList<") && StringTools.endsWith(tyText, "?>") && switch (initStripped.kind) {
			case ESwitch(_, _, _, _): true;
			case _: false;
		};
		if (isFpInt64HalvesInit(initStripped)) {
			addUniqueInt(fpInt64HalvesIds, v.id);
			return pad + kw + " " + name + " = " + coerced;
		}
		if (tyText == "Any?" || tyText == "Any" || isEnumParamInit || isSwitchMutableListInit) {
			return pad + kw + " " + name + " = " + coerced;
		}
		return pad + kw + " " + name + ": " + tyText + " = " + coerced;
	}

	function exprCanBeNull(e:IrExpr):Bool {
		var s = ExprNorm.stripWrap(e);
		return switch (s.kind) {
			case EConst(ICNull): true;
			case EIf(_, t, el): exprCanBeNull(t) || (el != null && exprCanBeNull(el));
			case _: false;
		};
	}

	function containsLocalRef(e:IrExpr, varId:Int):Bool {
		var found = false;
		function walk(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (node.kind) {
				case ELocal(v) if (v.id == varId):
					found = true;
					return;
				case _:
			}
			ExprNorm.iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	function emitLocalFunDecl(name:String, func:IrFunc, pad:String):String {
		var savedSubst = copyIntString(subst);
		var savedLocalNames = copyIntString(localNames);
		var savedEmitted = copyStringInt(emittedLocalNames);
		var savedRet = currentReturnType;
		var savedAllows = currentReturnAllowsNullable;
		var savedLabel = lambdaReturnLabel;

		currentReturnType = func.retTy;
		currentReturnAllowsNullable = KotlinType.isNullableType(func.retTy);
		lambdaReturnLabel = null;

		var params:Array<String> = [];
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			params.push(localName(a) + ": " + types.of(a.ty));
			i = i + 1;
		}
		var retTyText = types.of(func.retTy);
		var retPart = retTyText == "Unit" ? "" : ": " + retTyText;
		var stmts = func.body != null ? PolicyQueries.statementsOf(func.body) : [];
		var bodyLines = blockLines(stmts, 1);

		replaceIntString(subst, savedSubst);
		replaceIntString(localNames, savedLocalNames);
		replaceStringInt(emittedLocalNames, savedEmitted);
		currentReturnType = savedRet;
		currentReturnAllowsNullable = savedAllows;
		lambdaReturnLabel = savedLabel;

		if (bodyLines.length == 0) {
			return pad + "fun " + name + "(" + params.join(", ") + ")" + retPart + " {}";
		}
		var out:Array<String> = [pad + "fun " + name + "(" + params.join(", ") + ")" + retPart + " {"];
		var bi = 0;
		while (bi < bodyLines.length) {
			out.push(pad + bodyLines[bi]);
			bi = bi + 1;
		}
		out.push(pad + "}");
		return out.join("\n");
	}

	function emitReturnStmt(val:Null<IrExpr>, pad:String):String {
		var retKw = if (lambdaReturnLabel != null) {
			if (lambdaReturnLabel == "run" && val != null && isResultExpr(val) && !KotlinType.isStdResultType(currentReturnType, view.symtab)) {
				"return";
			} else {
				"return@" + lambdaReturnLabel;
			}
		} else if (inTestRunnerLambda) {
			"return@run";
		} else {
			"return";
		};
		if (val == null) {
			return pad + retKw;
		}
		var retTy = currentReturnType;
		var retText = exprWithExpected(val, retTy);
		var admitsAbsence = currentReturnAllowsNullable
			|| (retTy != null && KotlinType.isNullableType(retTy));
		if (retTy != null && !isVoidType(retTy)) {
			retText = coercer.coerce(
				{text: retText, storage: null, presence: presenceOf(val), errorDomain: null, unit: null, origin: null, span: val.span},
				{type: null, admitsAbsence: admitsAbsence, role: Return(""), errorSlot: null}
			);
			var retInner = unwrapNullType(retTy);
			if (isFloatType(retInner) || isIntOrLongType(retInner)) {
				retText = unwrapNumericValueType(val, retText);
			}
			if (isFloatType(retTy) && isIntLiteralExpr(ExprNorm.stripWrap(val))) {
				retText = intToFloatText(retText);
			} else if (isFloatType(retTy) && isIntOrLongType(unwrapNullType(val.ty)) && !isFloatType(unwrapNullType(val.ty))) {
				retText = (KotlinCoerce.isAtomicAppendTarget(retText) ? retText : "(" + retText + ")") + (FloatPrecision.isF32(ctx) ? ".toFloat()" : ".toDouble()");
			}
		}
		if (retTy != null && KotlinType.isStdResultType(retTy, view.symtab)
			&& StringTools.startsWith(StringTools.trim(retText), "UString.fromCodePoint(")) {
			retText = "BoringResult.Ok(" + retText + ")";
		}
		return pad + retKw + " " + retText;
	}

	function emitIfLines(cond:IrExpr, thenBranch:IrExpr, elseBranch:Null<IrExpr>, indent:Int, preserveTrailingNull:Bool = false):Array<String> {
		var pad = indentPad(indent);
		var condText = coerceCondition(cond);
		var savedNonNull = nonNullLocals.copy();
		var savedNonNullFields = nonNullFields.copy();
		var savedUnstableFields = smartCastUnstableFields.copy();

		applyNullNarrowing(cond, true);
		markReboundFieldsInBranch(thenBranch, savedNonNullFields.length);
		var thenLines = blockLines(PolicyQueries.statementsOf(thenBranch), indent + 1, preserveTrailingNull);
		replaceInts(nonNullLocals, savedNonNull);
		replaceStrings(nonNullFields, savedNonNullFields);
		replaceStrings(smartCastUnstableFields, savedUnstableFields);

		var out:Array<String> = [pad + "if (" + condText + ") {"];
		var ti = 0;
		while (ti < thenLines.length) {
			out.push(thenLines[ti]);
			ti = ti + 1;
		}

		if (elseBranch != null) {
			var es = ExprNorm.stripMeta(elseBranch);
			switch (es.kind) {
				case EIf(c2, t2, e2):
					applyNullNarrowing(cond, false);
					var sub = emitIfLines(c2, t2, e2, indent, preserveTrailingNull);
					replaceInts(nonNullLocals, savedNonNull);
					replaceStrings(nonNullFields, savedNonNullFields);
					replaceStrings(smartCastUnstableFields, savedUnstableFields);
					if (sub.length > 0) {
						out.push(pad + "} else " + StringTools.ltrim(sub[0]));
						var si = 1;
						while (si < sub.length) {
							out.push(sub[si]);
							si = si + 1;
						}
					} else {
						out.push(pad + "}");
					}
				case _:
					applyNullNarrowing(cond, false);
					markReboundFieldsInBranch(elseBranch, savedNonNullFields.length);
					var elseLines = blockLines(PolicyQueries.statementsOf(elseBranch), indent + 1, preserveTrailingNull);
					replaceInts(nonNullLocals, savedNonNull);
					replaceStrings(nonNullFields, savedNonNullFields);
					replaceStrings(smartCastUnstableFields, savedUnstableFields);
					out.push(pad + "} else {");
					var ei = 0;
					while (ei < elseLines.length) {
						out.push(elseLines[ei]);
						ei = ei + 1;
					}
					if (preserveTrailingNull && elseLines.length == 0) {
						out.push(indentPad(indent + 1) + "null");
					}
					out.push(pad + "}");
			}
		} else {
			if (preserveTrailingNull) {
				out.push(pad + "} else {");
				out.push(indentPad(indent + 1) + "null");
			}
			out.push(pad + "}");
			if (alwaysTerminates(thenBranch)) {
				applyNullNarrowing(cond, false);
			}
		}
		return out;
	}

	function alwaysTerminates(e:IrExpr):Bool {
		var stmts = PolicyQueries.statementsOf(e);
		if (stmts.length == 0) {
			return false;
		}
		return switch (ExprNorm.stripMeta(stmts[stmts.length - 1]).kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue: true;
			case EIf(_, t, el) if (el != null): alwaysTerminates(t) && alwaysTerminates(el);
			case _: false;
		};
	}

	function emitRangeForLines(iterVar:IrVar, startExpr:IrExpr, endExpr:IrExpr, body:IrExpr, indent:Int):Array<String> {
		var pad = indentPad(indent);
		var name = localName(iterVar);
		if (name == "_") {
			tempCounter = tempCounter + 1;
			name = "_u_" + tempCounter;
		}
		var startText = coercer.coerce(
			{text: expr(startExpr), storage: null, presence: presenceOf(startExpr), errorDomain: null, unit: null, origin: null, span: startExpr.span},
			{type: null, admitsAbsence: false, role: RangeBound, errorSlot: null}
		);
		var endText = coercer.coerce(
			{text: expr(endExpr), storage: null, presence: presenceOf(endExpr), errorDomain: null, unit: null, origin: null, span: endExpr.span},
			{type: null, admitsAbsence: false, role: RangeBound, errorSlot: null}
		);
		var out:Array<String> = [pad + "for (" + name + " in " + startText + " until " + endText + ") {"];
		var bodyLines = blockLines(PolicyQueries.statementsOf(body), indent + 1);
		var i = 0;
		while (i < bodyLines.length) {
			out.push(bodyLines[i]);
			i = i + 1;
		}
		out.push(pad + "}");
		return out;
	}

	function emitWhileLines(cond:IrExpr, body:IrExpr, isDoWhile:Bool, indent:Int):Array<String> {
		var pad = indentPad(indent);
		var condText = coerceCondition(cond);
		var out:Array<String> = [];
		var savedNonNull = nonNullLocals.copy();
		var savedNonNullFields = nonNullFields.copy();
		if (!isDoWhile) {
			applyNullNarrowing(cond, true);
		}
		var bodyLines = blockLines(PolicyQueries.statementsOf(body), indent + 1);
		replaceInts(nonNullLocals, savedNonNull);
		replaceStrings(nonNullFields, savedNonNullFields);
		if (isDoWhile) {
			out.push(pad + "do {");
			var i = 0;
			while (i < bodyLines.length) {
				out.push(bodyLines[i]);
				i = i + 1;
			}
			out.push(pad + "} while (" + condText + ")");
		} else {
			out.push(pad + "while (" + condText + ") {");
			var i = 0;
			while (i < bodyLines.length) {
				out.push(bodyLines[i]);
				i = i + 1;
			}
			out.push(pad + "}");
		}
		return out;
	}

	function emitTryLines(body:IrExpr, catches:Array<IrCatch>, indent:Int):Array<String> {
		var pad = indentPad(indent);
		var out:Array<String> = [pad + "try {"];
		var bodyLines = blockLines(PolicyQueries.statementsOf(body), indent + 1);
		var i = 0;
		while (i < bodyLines.length) {
			out.push(bodyLines[i]);
			i = i + 1;
		}
		var ci = 0;
		while (ci < catches.length) {
			var c = catches[ci];
			var name = localName(c.local);
			var tyText = catchTypeText(c.local.ty);
			addUniqueInt(catchVarIds, c.local.id);
			out.push(pad + "} catch (" + name + ": " + tyText + ") {");
			var cLines = blockLines(PolicyQueries.statementsOf(c.body), indent + 1);
			var li = 0;
			while (li < cLines.length) {
				out.push(cLines[li]);
				li = li + 1;
			}
			ci = ci + 1;
		}
		out.push(pad + "}");
		return out;
	}

	function catchTypeText(ty:IrType):String {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass("haxe.Exception", _): "RuntimeException";
			case TClass("String", _): "Throwable";
			case _: types.of(ty);
		};
	}

	function emitSwitchLines(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		isExhaustive:Bool,
		indent:Int,
		asExpression:Bool
	):Array<String> {
		var pad = indentPad(indent);
		var armPad = indentPad(indent + 1);
		var subjStripped = ExprNorm.stripWrap(subject);
		var enumDecl:Null<IrEnumDecl> = null;
		var isStdResultSwitch = false;
		switch (subjStripped.kind) {
			case EEnumIndex(inner):
				var innerStripped = ExprNorm.stripWrap(inner);
				var innerTy = IrQueries.follow(innerStripped.ty, view.symtab);
				switch (innerTy) {
					case TEnum(fullName, _) if (KotlinType.isStdResultEnum(fullName)):
						subjStripped = innerStripped;
						isStdResultSwitch = true;
						imports.requireBoringResult();
					case TEnum(fullName, _):
						var maybeEnum = view.getEnum(fullName);
						if (maybeEnum != null) {
							subjStripped = innerStripped;
							enumDecl = maybeEnum;
						}
					case _:
				}
			case _:
				switch (IrQueries.follow(subjStripped.ty, view.symtab)) {
					case TEnum(fullName, _) if (KotlinType.isStdResultEnum(fullName)):
						isStdResultSwitch = true;
						imports.requireBoringResult();
					case TEnum(fullName, _):
						enumDecl = view.getEnum(fullName);
					case _:
				}
		}
		var subjText = expr(subjStripped);
		var cachedSwitch = false;
		var cachedSubjName = "";
		if ((isStdResultSwitch || enumDecl != null) && isStatefulSwitchSubject(subjStripped)) {
			switchSubjectCounter = switchSubjectCounter + 1;
			cachedSubjName = "_sw" + switchSubjectCounter;
			switchSubjectRaw.push(subjText);
			switchSubjectVar.push(cachedSubjName);
			cachedSwitch = true;
		}
		var whenSubjText = cachedSwitch ? cachedSubjName : subjText;

		var liftReturn = !asExpression && isExhaustive && cases.length > 0 && allSwitchArmsSingleReturn(cases, defaultBody);
		var retExp:Null<IrType> = currentReturnType;
		var expTy:Null<IrType> = expectedExprType;
		var preserveArmNull = asExpression && (
			currentReturnAllowsNullable
			|| (retExp != null && KotlinType.isNullableType(retExp))
			|| (expTy != null && KotlinType.isNullableType(expTy))
		);
		var out:Array<String> = [];
		if (cachedSwitch) {
			if (asExpression) {
				out.push(pad + "run {");
				out.push(armPad + "val " + cachedSubjName + " = " + subjText);
				out.push(armPad + "when (" + whenSubjText + ") {");
			} else {
				out.push(pad + "val " + cachedSubjName + " = " + subjText);
				out.push(pad + (liftReturn ? "return when (" : "when (") + whenSubjText + ") {");
			}
		} else {
			out.push(pad + (liftReturn ? "return when (" : "when (") + whenSubjText + ") {");
		}
		var hasElse = false;
		var ci = 0;
		while (ci < cases.length) {
			if (hasElse) {
				ci = ci + 1;
				continue;
			}
			var c = cases[ci];
			var savedVariants = copyIntString(enumVariants);
			var bodyStmts = PolicyQueries.statementsOf(c.body);
			var patterns:Array<String> = [];
			var vi = 0;
			while (vi < c.values.length) {
				var patExpr = c.values[vi];
				if (c.values.length == 1 && isCatchAllBindingPattern(patExpr, bodyStmts)) {
					patterns.push("else");
					hasElse = true;
				} else {
					var patText = isStdResultSwitch
						? emitStdResultSwitchPattern(patExpr)
						: emitSwitchPattern(patExpr, enumDecl, subjStripped);
					if (patText == "null" && c.values.length == 1 && ci == cases.length - 1 && defaultBody == null && enumDecl == null && !isStdResultSwitch) {
						patText = "else";
					}
					if (patText == "else") {
						hasElse = true;
					}
					patterns.push(patText);
				}
				vi = vi + 1;
			}
			if (liftReturn && bodyStmts.length == 1) {
				var retVal = extractSingleReturnValue(bodyStmts[0]);
				var armRetText = if (retVal == null) {
					"Unit";
				} else if (retExp != null) {
					coerceIntToFloatArg(retVal, retExp, exprWithExpected(retVal, retExp));
				} else {
					expr(retVal);
				};
				out.push(armPad + patterns.join(", ") + " -> " + armRetText);
			} else if (bodyStmts.length == 0) {
				out.push(armPad + patterns.join(", ") + " -> {}");
			} else if (bodyStmts.length == 1 && !isBlockOnlyStmt(bodyStmts[0])) {
				if (asExpression) {
					var armTxt = expTy != null ? coerceIntToFloatArg(bodyStmts[0], expTy, exprWithExpected(bodyStmts[0], expTy)) : expr(bodyStmts[0]);
					out.push(armPad + patterns.join(", ") + " -> " + armTxt);
				} else {
					var sLines = statementLines(bodyStmts[0], 0);
					if (sLines.length == 0) {
						out.push(armPad + patterns.join(", ") + " -> {}");
					} else if (sLines.length == 1) {
						out.push(armPad + patterns.join(", ") + " -> " + StringTools.ltrim(sLines[0]));
					} else {
						out.push(armPad + patterns.join(", ") + " -> {");
						var bLines = blockLines(bodyStmts, indent + 2);
						var bi = 0;
						while (bi < bLines.length) {
							out.push(bLines[bi]);
							bi = bi + 1;
						}
						out.push(armPad + "}");
					}
				}
			} else {
				out.push(armPad + patterns.join(", ") + " -> {");
				var bLines = blockLines(bodyStmts, indent + 2, preserveArmNull);
				var bi = 0;
				while (bi < bLines.length) {
					out.push(bLines[bi]);
					bi = bi + 1;
				}
				out.push(armPad + "}");
			}
			replaceIntString(enumVariants, savedVariants);
			ci = ci + 1;
		}

		if (defaultBody != null && !hasElse) {
			hasElse = true;
			var dStmts = PolicyQueries.statementsOf(defaultBody);
			if (liftReturn && dStmts.length == 1) {
				var retVal = extractSingleReturnValue(dStmts[0]);
				var defRetText = if (retVal == null) {
					"Unit";
				} else if (retExp != null) {
					coerceIntToFloatArg(retVal, retExp, exprWithExpected(retVal, retExp));
				} else {
					expr(retVal);
				};
				out.push(armPad + "else -> " + defRetText);
			} else if (dStmts.length == 0) {
				out.push(armPad + (asExpression ? "else -> null" : "else -> {}"));
			} else if (dStmts.length == 1 && !isBlockOnlyStmt(dStmts[0])) {
				if (asExpression) {
					var defTxt = expTy != null ? coerceIntToFloatArg(dStmts[0], expTy, exprWithExpected(dStmts[0], expTy)) : expr(dStmts[0]);
					out.push(armPad + "else -> " + defTxt);
				} else {
					var sLines = statementLines(dStmts[0], 0);
					if (sLines.length == 0) {
						out.push(armPad + "else -> {}");
					} else if (sLines.length == 1) {
						out.push(armPad + "else -> " + StringTools.ltrim(sLines[0]));
					} else {
						out.push(armPad + "else -> {");
						var dLines = blockLines(dStmts, indent + 2);
						var di = 0;
						while (di < dLines.length) {
							out.push(dLines[di]);
							di = di + 1;
						}
						out.push(armPad + "}");
					}
				}
			} else {
				out.push(armPad + "else -> {");
				var dLines = blockLines(dStmts, indent + 2, preserveArmNull);
				var di = 0;
				while (di < dLines.length) {
					out.push(dLines[di]);
					di = di + 1;
				}
				out.push(armPad + "}");
			}
		} else if (asExpression && !hasElse && enumDecl == null && !isStdResultSwitch) {
			out.push(armPad + "else -> null");
		}
		if (cachedSwitch) {
			switchSubjectRaw.pop();
			switchSubjectVar.pop();
			if (asExpression) {
				out.push(armPad + "}");
				out.push(pad + "}");
			} else {
				out.push(pad + "}");
			}
		} else {
			out.push(pad + "}");
		}
		return out;
	}

	function isStatefulSwitchSubject(e:IrExpr):Bool {
		var s = ExprNorm.stripWrap(e);
		return switch (s.kind) {
			case ELocal(_) | EConst(_) | ETypeExpr(_): false;
			case EField(target, _, _): isStatefulSwitchSubject(target);
			case _: true;
		};
	}

	function emitStdResultSwitchPattern(pattern:IrExpr):String {
		var p = ExprNorm.stripWrap(pattern);
		return switch (p.kind) {
			case EConst(ICInt(0)): "is BoringResult.Ok<*>";
			case EConst(ICInt(1)): "is BoringResult.Err<*>";
			case EEnumIndex(inner): emitStdResultSwitchPattern(inner);
			case EField(_, "Ok", _): "is BoringResult.Ok<*>";
			case EField(_, "Err", _): "is BoringResult.Err<*>";
			case ECall(callee, _): emitStdResultSwitchPattern(callee);
			case _: expr(p);
		};
	}

	function extractSingleReturnValue(e:IrExpr):Null<IrExpr> {
		return switch (ExprNorm.stripMeta(e).kind) {
			case EReturn(val): val;
			case _: null;
		};
	}

	function isCatchAllBindingPattern(pat:IrExpr, bodyStmts:Array<IrExpr>):Bool {
		var v = switch (ExprNorm.stripWrap(pat).kind) {
			case ELocal(lv): lv;
			case _: return false;
		};
		if (bodyStmts.length == 0) {
			return false;
		}
		return switch (ExprNorm.stripMeta(bodyStmts[0]).kind) {
			case EVar(bv, _) if (bv.id == v.id || bv.name == v.name): true;
			case _: false;
		};
	}

	function allSwitchArmsSingleReturn(cases:Array<IrSwitchCase>, defaultBody:Null<IrExpr>):Bool {
		var i = 0;
		while (i < cases.length) {
			var stmts = PolicyQueries.statementsOf(cases[i].body);
			if (stmts.length != 1) {
				return false;
			}
			switch (ExprNorm.stripMeta(stmts[0]).kind) {
				case EReturn(val) if (val != null):
				case _: return false;
			}
			i = i + 1;
		}
		if (defaultBody != null) {
			var dStmts = PolicyQueries.statementsOf(defaultBody);
			if (dStmts.length != 1) {
				return false;
			}
			switch (ExprNorm.stripMeta(dStmts[0]).kind) {
				case EReturn(val) if (val != null):
				case _: return false;
			}
		}
		return true;
	}

	function emitSwitchPattern(pattern:IrExpr, enumDecl:Null<IrEnumDecl>, subject:IrExpr):String {
		var p = ExprNorm.stripWrap(pattern);
		switch (p.kind) {
			case EConst(ICNull):
				if (!IrQueries.isNullable(subject.ty, view.symtab) || presenceOf(subject) == Present) {
					return "else";
				}
			case _:
		}
		if (enumDecl != null) {
			var ctorName = extractEnumCtorName(p, enumDecl);
			if (ctorName != null) {
				var enumMod = types.moduleOf(enumDecl.fullName);
				var owner = state.getPayloadEnumOwner(enumMod);
				var qualifier = owner != null ? owner : enumDecl.name;
				if (owner != null) {
					var dot = enumMod.lastIndexOf(".");
					var ownerMod = dot < 0 ? owner : enumMod.substr(0, dot + 1) + owner;
					imports.requireType(ownerMod, owner);
				} else {
					imports.requireType(enumMod, enumDecl.name);
				}
				var ctor = findEnumCtor(enumDecl, ctorName);
				switch (subject.kind) {
					case ELocal(v):
						setIntString(enumVariants, v.id, qualifier + "." + ctorName);
					case _:
				}
				if (ctor != null && ctor.args.length > 0) {
					var usedIdx = KotlinDecl.enumCtorTypeParamIndices(enumDecl, ctor);
					if (usedIdx.length > 0) {
						var stars:Array<String> = [];
						var si = 0;
						while (si < usedIdx.length) {
							stars.push("*");
							si = si + 1;
						}
						return "is " + qualifier + "." + ctorName + "<" + stars.join(", ") + ">";
					}
					return "is " + qualifier + "." + ctorName;
				}
				return qualifier + "." + ctorName;
			}
		}
		return expr(p);
	}

	function extractEnumCtorName(p:IrExpr, en:IrEnumDecl):Null<String> {
		return switch (p.kind) {
			case EEnumIndex(inner):
				extractEnumCtorName(ExprNorm.stripWrap(inner), en);
			case EConst(ICInt(idx)):
				var i = 0;
				while (i < en.ctors.length) {
					if (en.ctors[i].index == idx) {
						return en.ctors[i].name;
					}
					i = i + 1;
				}
				null;
			case EField(_, fieldName, _):
				findEnumCtor(en, fieldName) != null ? fieldName : null;
			case ECall(callee, _):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(_, fieldName, _):
						findEnumCtor(en, fieldName) != null ? fieldName : null;
					case _:
						null;
				}
			case _:
				null;
		};
	}

	function isBlockOnlyStmt(e:IrExpr):Bool {
		return switch (ExprNorm.stripMeta(e).kind) {
			case EBlock(_) | EIf(_, _, _) | EWhile(_, _, _) | ERangeFor(_, _, _, _) | ESwitch(_, _, _, _) | ETry(_, _): true;
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Expressions
	// ------------------------------------------------------------------

	function exprWithExpected(e:IrExpr, expected:Null<IrType>):String {
		if (expected != null && isFloatType(unwrapNullType(expected))) {
			switch (ExprNorm.stripWrap(e).kind) {
				case EConst(ICInt(v)):
					return intToFloatText(Std.string(v));
				case _:
			}
		}
		var saved = expectedExprType;
		expectedExprType = expected;
		var res = expr(e);
		expectedExprType = saved;
		return res;
	}

	function expr(e:IrExpr):String {
		var s = ExprNorm.stripMeta(e);
		return switch (s.kind) {
			case EConst(c):
				constExpr(c, s.ty);
			case ELocal(v):
				localFuncIds.indexOf(v.id) >= 0 ? "::" + localName(v) : localName(v);
			case EArray(target, index):
				arrayAccessExpr(target, index);
			case EBinOp(op, lhs, rhs):
				binOpExpr(op, lhs, rhs, s.ty, s.span);
			case EUnOp(op, isPostfix, operand):
				unOpExpr(op, isPostfix, operand);
			case EField(target, fieldName, isStatic):
				fieldExpr(target, fieldName, isStatic, s.ty, s.span);
			case ETypeExpr(fullName):
				typeRefExpr(fullName);
			case ECall(callee, args):
				callExpr(callee, args, s.ty, s.span);
			case ENew(classFullName, typeParams, args):
				newExpr(classFullName, typeParams, args, s.ty);
			case EFunction(func):
				functionExpr(func, s.ty);
			case EVar(v, init):
				emitVarStmt(v, init, "");
			case EBlock(stmts):
				blockExpr(stmts, s.ty);
			case EIf(cond, thenB, elseB):
				ifExpr(cond, thenB, elseB);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				emitSwitchLines(subject, cases, defaultBody, isExhaustive, 0, true).join("\n");
			case ERangeFor(iterVar, startExpr, endExpr, body):
				emitRangeForLines(iterVar, startExpr, endExpr, body, 0).join("\n");
			case EWhile(cond, body, isDoWhile):
				emitWhileLines(cond, body, isDoWhile, 0).join("\n");
			case ETry(body, catches):
				emitTryLines(body, catches, 0).join("\n");
			case EReturn(val):
				emitReturnStmt(val, "");
			case EBreak:
				"break";
			case EContinue:
				"continue";
			case EThrow(val):
				"throw " + wrapThrowableExpr(val);
			case ECast(inner, targetTy, castKind):
				castExpr(inner, targetTy, castKind);
			case EArrayDecl(elements):
				arrayDeclExpr(elements, s.ty);
			case EObjectDecl(typeId, fields):
				objectDeclExpr(typeId, fields, s.ty);
			case EMeta(_, inner):
				expr(inner);
			case EEnumIndex(inner):
				enumIndexExpr(inner);
			case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
				enumParameterExpr(inner, enumFullName, ctorName, paramIndex);
		};
	}

	function constExpr(c:IrConst, ty:IrType):String {
		return switch (c) {
			case ICInt(v):
				if (isLongType(ty)) {
					Std.string(v) + "L";
				} else if (isFloatType(ty)) {
					intToFloatText(Std.string(v));
				} else if (v > 2147483647 || v < -2147483648) {
					Std.string(v) + "L.toInt()";
				} else {
					Std.string(v);
				}
			case ICFloat(s):
				floatLiteral(s);
			case ICString(s):
				quoteString(s);
			case ICBool(b):
				b ? "true" : "false";
			case ICNull:
				"null";
			case ICThis:
				if (valueTypeReceiverName != "" && valueTypeFieldName != "") {
					valueTypeReceiverName + "." + KotlinNameEscape.escape(valueTypeFieldName);
				} else {
					valueTypeReceiverName != "" ? valueTypeReceiverName : "this";
				}
			case ICSuper:
				"super";
		};
	}

	function arrayAccessExpr(target:IrExpr, index:IrExpr):String {
		var savedExp = expectedExprType;
		expectedExprType = null;
		var targetTxt = expr(target);
		var indexTxt = expr(index);
		expectedExprType = savedExp;
		var recv = coercer.coerce(
			{text: targetTxt, storage: null, presence: presenceOf(target), errorDomain: null, unit: null, origin: null, span: target.span},
			{type: null, admitsAbsence: false, role: Receiver("Method"), errorSlot: null}
		);
		var idx = coercer.coerce(
			{text: indexTxt, storage: null, presence: presenceOf(index), errorDomain: null, unit: null, origin: null, span: index.span},
			{type: null, admitsAbsence: false, role: Argument("index"), errorSlot: null}
		);
		return recv + "[" + idx + "]";
	}

	function binOpExpr(op:IrBinOp, lhs:IrExpr, rhs:IrExpr, resultTy:IrType, span:IrSpan):String {
		return switch (op) {
			case BOAssign:
				var rhsText = exprWithExpected(rhs, lhs.ty);
				var destAllowsNull = KotlinType.isNullableType(lhs.ty);
				var lhsStrip = ExprNorm.stripWrap(lhs);
				switch (lhsStrip.kind) {
					case EArray(arrExpr, idxExpr) if (ExprNorm.isArrayType(arrExpr.ty, view.symtab)):
						var elemTy = arrayElementType(arrExpr.ty);
						if (elemTy != null && KotlinType.isNullableType(elemTy)) {
							var arrTxt = expr(arrExpr);
							var idxTxt = expr(idxExpr);
							var coercedElemRhs = coercer.coerce(
								{text: rhsText, storage: null, presence: presenceOf(rhs), errorDomain: null, unit: null, origin: null, span: rhs.span},
								{type: null, admitsAbsence: destAllowsNull, role: Assignment(arrTxt + "[" + idxTxt + "]"), errorSlot: null}
							);
							if (isFloatType(unwrapNullType(lhs.ty)) && !isFloatType(unwrapNullType(rhs.ty))) {
								if (isIntLiteralExpr(ExprNorm.stripWrap(rhs))) {
									coercedElemRhs = intToFloatText(coercedElemRhs);
								} else if (isIntOrLongType(unwrapNullType(rhs.ty))) {
									coercedElemRhs = coercedElemRhs + (FloatPrecision.isF32(ctx) ? ".toFloat()" : ".toDouble()");
								}
							}
							return "run { val _arr = " + arrTxt + "; val _idx = " + idxTxt + "; while (_arr.size <= _idx) _arr.add(null); _arr[_idx] = " + coercedElemRhs + " }";
						}
					case _:
				}
				var lhsText = expr(lhs);
				var coercedRhs = coercer.coerce(
					{text: rhsText, storage: null, presence: presenceOf(rhs), errorDomain: null, unit: null, origin: null, span: rhs.span},
					{type: null, admitsAbsence: destAllowsNull, role: Assignment(lhsText), errorSlot: null}
				);
				if (isFloatType(unwrapNullType(lhs.ty)) && !isFloatType(unwrapNullType(rhs.ty))) {
					if (isIntLiteralExpr(ExprNorm.stripWrap(rhs))) {
						coercedRhs = intToFloatText(coercedRhs);
					} else if (isIntOrLongType(unwrapNullType(rhs.ty))) {
						coercedRhs = coercedRhs + (FloatPrecision.isF32(ctx) ? ".toFloat()" : ".toDouble()");
					}
				}
				lhsText + " = " + coercedRhs;
			case BOAssignOp(innerOp):
				switch (innerOp) {
					case BOShl: expr(lhs) + " = " + expr(lhs) + " shl (" + expr(rhs) + ")";
					case BOShr: expr(lhs) + " = " + expr(lhs) + " shr (" + expr(rhs) + ")";
					case BOUShr: expr(lhs) + " = " + expr(lhs) + " ushr (" + expr(rhs) + ")";
					case BOAnd: expr(lhs) + " = " + expr(lhs) + " and (" + expr(rhs) + ")";
					case BOOr: expr(lhs) + " = " + expr(lhs) + " or (" + expr(rhs) + ")";
					case BOXor: expr(lhs) + " = " + expr(lhs) + " xor (" + expr(rhs) + ")";
					case _: expr(lhs) + " " + assignOpSymbol(innerOp) + " " + expr(rhs);
				}
			case BOAdd:
				var isStr = isStringType(resultTy) || isStringType(lhs.ty) || isStringType(rhs.ty);
				if (isStr) {
					var l = coercer.coerce(
						{text: expr(lhs), storage: null, presence: presenceOf(lhs), errorDomain: null, unit: null, origin: null, span: lhs.span},
						{type: null, admitsAbsence: true, role: StringConcatArgument, errorSlot: null}
					);
					var r = coercer.coerce(
						{text: expr(rhs), storage: null, presence: presenceOf(rhs), errorDomain: null, unit: null, origin: null, span: rhs.span},
						{type: null, admitsAbsence: true, role: StringConcatArgument, errorSlot: null}
					);
					if (!isStringType(lhs.ty) && isStringType(rhs.ty)) {
						l = "(" + l + ").toString()";
					}
					if (isStringType(lhs.ty) && !isStringType(rhs.ty)) {
						switch (ExprNorm.stripWrap(rhs).kind) {
							case EBinOp(_, _, _): r = "(" + r + ")";
							case _:
						}
					}
					l + " + " + r;
				} else {
					var l = coerceArith(lhs);
					var r = coerceArith(rhs);
					if (isFloatType(resultTy) && !isFloatType(lhs.ty) && isIntLiteralExpr(ExprNorm.stripWrap(lhs))) {
						l = intToFloatText(l);
					}
					if (isFloatType(resultTy) && !isFloatType(rhs.ty) && isIntLiteralExpr(ExprNorm.stripWrap(rhs))) {
						r = intToFloatText(r);
					}
					wrapForArith(lhs, l, 1, false) + " + " + wrapForArith(rhs, r, 1, true);
				}
			case BOSub:
				wrapForArith(lhs, coerceArith(lhs), 1, false) + " - " + wrapForArith(rhs, coerceArith(rhs), 1, true);
			case BOMul:
				wrapForArith(lhs, coerceArith(lhs), 2, false) + " * " + wrapForArith(rhs, coerceArith(rhs), 2, true);
			case BODiv:
				var l = wrapForArith(lhs, coerceArith(lhs), 2, false);
				var r = wrapForArith(rhs, coerceArith(rhs), 2, true);
				var toReal = FloatPrecision.isF32(ctx) ? ".toFloat()" : ".toDouble()";
				var lOut = isFloatType(lhs.ty) ? l : (isIntLiteralExpr(ExprNorm.stripWrap(lhs)) ? intToFloatText(l) : l + toReal);
				var rOut = isFloatType(rhs.ty) ? r : (isIntLiteralExpr(ExprNorm.stripWrap(rhs)) ? intToFloatText(r) : r + toReal);
				lOut + " / " + rOut;
			case BOMod:
				wrapForArith(lhs, coerceArith(lhs), 2, false) + " % " + wrapForArith(rhs, coerceArith(rhs), 2, true);
			case BOEq:
				emitEqBinOp(" == ", lhs, rhs);
			case BONotEq:
				emitEqBinOp(" != ", lhs, rhs);
			case BOLt:
				coerceArith(lhs) + " < " + coerceArith(rhs);
			case BOLtEq:
				coerceArith(lhs) + " <= " + coerceArith(rhs);
			case BOGt:
				coerceArith(lhs) + " > " + coerceArith(rhs);
			case BOGtEq:
				coerceArith(lhs) + " >= " + coerceArith(rhs);
			case BOBoolAnd:
				var l = coerceCondition(lhs);
				var savedNonNull = nonNullLocals.copy();
				var savedNonNullFields = nonNullFields.copy();
				applyNullNarrowing(lhs, true);
				var r = coerceCondition(rhs);
				replaceInts(nonNullLocals, savedNonNull);
				replaceStrings(nonNullFields, savedNonNullFields);
				if (isBoolOrBinOp(lhs)) {
					l = "(" + l + ")";
				}
				if (isBoolOrBinOp(rhs)) {
					r = "(" + r + ")";
				}
				l + " && " + r;
			case BOBoolOr:
				var l = coerceCondition(lhs);
				var savedNonNull = nonNullLocals.copy();
				var savedNonNullFields = nonNullFields.copy();
				applyNullNarrowing(lhs, false);
				var r = coerceCondition(rhs);
				replaceInts(nonNullLocals, savedNonNull);
				replaceStrings(nonNullFields, savedNonNullFields);
				l + " || " + r;
			case BOAnd:
				"(" + coerceArith(lhs) + ") and (" + coerceArith(rhs) + ")";
			case BOOr:
				"(" + coerceArith(lhs) + ") or (" + coerceArith(rhs) + ")";
			case BOXor:
				"(" + coerceArith(lhs) + ") xor (" + coerceArith(rhs) + ")";
			case BOShl:
				"(" + coerceArith(lhs) + ") shl (" + coerceArith(rhs) + ")";
			case BOShr:
				"(" + coerceArith(lhs) + ") shr (" + coerceArith(rhs) + ")";
			case BOUShr:
				"(" + coerceArith(lhs) + ") ushr (" + coerceArith(rhs) + ")";
			case BOInterval:
				expr(lhs) + " until " + expr(rhs);
			case BOArrow:
				expr(lhs) + " to " + expr(rhs);
		};
	}

	static function arithPrec(op:IrBinOp):Int {
		return switch (op) {
			case BOMul | BODiv | BOMod: 2;
			case BOAdd | BOSub: 1;
			case _: 0;
		};
	}

	static function wrapForArith(operand:IrExpr, text:String, parentPrec:Int, isRight:Bool):String {
		return switch (ExprNorm.stripWrap(operand).kind) {
			case EBinOp(innerOp, _, _):
				var innerPrec = arithPrec(innerOp);
				if (innerPrec == 0 || innerPrec < parentPrec || (isRight && innerPrec == parentPrec)) {
					"(" + text + ")";
				} else {
					text;
				}
			case _:
				text;
		};
	}

	static function isBoolOrBinOp(e:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EBinOp(BOBoolOr, _, _): true;
			case _: false;
		};
	}

	function assignOpSymbol(op:IrBinOp):String {
		return switch (op) {
			case BOAdd: "+=";
			case BOSub: "-=";
			case BOMul: "*=";
			case BODiv: "/=";
			case BOMod: "%=";
			case _: "=";
		};
	}

	function unOpExpr(op:IrUnOp, isPostfix:Bool, operand:IrExpr):String {
		var inner = expr(operand);
		return switch (op) {
			case UOIncrement: isPostfix ? inner + "++" : "++" + inner;
			case UODecrement: isPostfix ? inner + "--" : "--" + inner;
			case UONot:
				var c = coercer.coerce(
					{text: inner, storage: null, presence: presenceOf(operand), errorDomain: null, unit: null, origin: null, span: operand.span},
					{type: null, admitsAbsence: false, role: Condition, errorSlot: null}
				);
				"!" + (needsParensForNot(c) ? "(" + c + ")" : c);
			case UONeg:
				var negInner = unwrapNumericValueType(operand, inner);
				"-" + (needsParensForNeg(negInner) ? "(" + negInner + ")" : negInner);
			case UONegBits: inner + ".inv()";
			case UOSpread: "*" + inner;
		};
	}

	function fieldExpr(target:IrExpr, fieldName:String, isStatic:Bool, ty:IrType, span:IrSpan, allowMethodRef:Bool = true, nonNullRecv:Bool = false):String {
		if (isStatic) {
			var typeName = staticOwnerName(target);
			if (typeName == "std.Process" && fieldName == "args") {
				state.processArgsReferenced = true;
				imports.requireType("std.Process", "Process");
				return "Process.args()";
			}
			if (typeName != null) {
				var modName = types.moduleOf(typeName);
				var shortName = KotlinType.shortNameOf(typeName);
				if (shortName == "Math" && fieldName == "PI") {
					return FloatPrecision.isF32(ctx) ? "kotlin.math.PI.toFloat()" : "kotlin.math.PI";
				}
				if (shortName == "Math" && fieldName == "POSITIVE_INFINITY") {
					return FloatPrecision.isF32(ctx) ? "Float.POSITIVE_INFINITY" : "Double.POSITIVE_INFINITY";
				}
				if (shortName == "Math" && fieldName == "NEGATIVE_INFINITY") {
					return FloatPrecision.isF32(ctx) ? "Float.NEGATIVE_INFINITY" : "Double.NEGATIVE_INFINITY";
				}
				if (shortName == "Math" && fieldName == "NaN") {
					return FloatPrecision.isF32(ctx) ? "Float.NaN" : "Double.NaN";
				}
				if (PolicyQueries.isSyntheticImpl(shortName)) {
					state.markReferencedImpl(typeName);
				}
				var ownerCls = view.getClass(typeName);
				if (ownerCls != null) {
					var sf = findStaticField(ownerCls, fieldName);
					if (sf != null && (IrView.hasMeta(sf.meta, "topLevel") || IrView.hasMeta(sf.meta, ":topLevel"))) {
						var escapedField = KotlinNameEscape.escape(fieldName);
						imports.requireType(modName, escapedField);
						return escapedField;
					}
				}
				imports.requireType(modName, shortName);
				var qName = imports.qualify(modName, shortName);
				var cls = allowMethodRef ? ownerCls : null;
				if (cls != null && isStaticMethodField(cls, fieldName)) {
					return qName + "::" + KotlinNameEscape.escape(fieldName);
				}
				return qName + "." + KotlinNameEscape.escape(fieldName);
			}
		}

		var tStripped = ExprNorm.stripWrap(target);
		var isRecvValueType = valueTypeReceiverName != "" && valueTypeFieldName != ""
			&& switch (tStripped.kind) {
				case EConst(ICThis): true;
				case ELocal(v) if (v.name == "this"): true;
				case _: false;
			};

		var targetText = expr(target);
		var op = coercer.coerce(
			{text: targetText, storage: null, presence: presenceOf(target), errorDomain: null, unit: null, origin: null, span: span},
			{type: null, admitsAbsence: false, role: Receiver("Property"), errorSlot: null}
		);
		if (StringTools.endsWith(op, "?.")) {
			op = op.substr(0, op.length - 2) + "!!.";
		} else if (isNarrowedMutableField(target) && StringTools.endsWith(op, ".") && !StringTools.endsWith(op, "!!.") && !StringTools.endsWith(op, "?.")) {
			op = op.substr(0, op.length - 1) + "!!.";
		}
		if (fieldName == "code") {
			switch (tStripped.kind) {
				case EConst(ICString(sv)) if (sv.length == 1):
					var cc = sv.charCodeAt(0);
					if (cc != null) {
						return Std.string(cc);
					}
				case _:
			}
		}
		if (fieldName == "get_message") {
			var nnTy = unwrapNullType(target.ty);
			if (isExceptionType(nnTy)) {
				return op + "message";
			}
		}
		if (fieldName == "length") {
			var nnTy = unwrapNullType(target.ty);
			if (isStringType(nnTy)) {
				return op + "length";
			}
			if (ExprNorm.isArrayType(nnTy, view.symtab) || ExprNorm.isReadOnlyArrayType(nnTy, view.symtab)) {
				return op + "size";
			}
			if (isBytesType(nnTy)) {
				return op + "size";
			}
			if (targetText == "args") {
				return op + "size";
			}
			switch (ExprNorm.stripWrap(target).kind) {
				case ELocal(lv) if (containsErrorType(nnTy) && localArrayLikeIds.indexOf(lv.id) >= 0):
					return op + "size";
				case _:
			}
		}
		if (isRecvValueType && fieldName == valueTypeFieldName) {
			return "this." + KotlinNameEscape.escape(fieldName);
		}
		if (allowMethodRef && isInstanceMethodField(target.ty, fieldName)) {
			return targetText + "::" + KotlinNameEscape.escape(fieldName);
		}
		return op + KotlinNameEscape.escape(fieldName);
	}

	function unwrapNullType(ty:IrType):IrType {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TNull(inner): unwrapNullType(inner);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				unwrapNullType(params[0]);
			case other: other;
		};
	}

	function arrayElementType(ty:IrType):Null<IrType> {
		return switch (unwrapNullType(ty)) {
			case TClass(fullName, params) if ((fullName == "Array" || fullName == "haxe.ds.ReadOnlyArray") && params.length == 1):
				params[0];
			case _: null;
		};
	}

	function isExceptionType(ty:IrType):Bool {
		return switch (unwrapNullType(ty)) {
			case TClass(fullName, _):
				fullName == "haxe.Exception" || fullName == "Exception" || StringTools.endsWith(fullName, "Exception") || fullName == "std.FsException" || fullName == "std.UStringException";
			case _: false;
		};
	}

	function wrapThrowableExpr(val:IrExpr):String {
		var txt = expr(val);
		var nn = unwrapNullType(val.ty);
		if (isStringType(nn)) {
			return "RuntimeException(" + txt + ")";
		}
		return txt;
	}

	function findStaticField(cls:IrClassDecl, name:String):Null<IrField> {
		var i = 0;
		while (i < cls.statics.length) {
			if (cls.statics[i].name == name) {
				return cls.statics[i];
			}
			i = i + 1;
		}
		return null;
	}

	function isStaticMethodField(cls:IrClassDecl, name:String):Bool {
		var i = 0;
		while (i < cls.statics.length) {
			if (cls.statics[i].name == name) {
				return switch (cls.statics[i].kind) {
					case IFKMethod(_): true;
					case IFKVar(_, _): false;
				};
			}
			i = i + 1;
		}
		return false;
	}

	function isInstanceMethodField(ty:IrType, name:String):Bool {
		var fullName = switch (unwrapNullType(ty)) {
			case TClass(fn, _): fn;
			case TInterface(fn, _): fn;
			case _: null;
		};
		if (fullName == null || fullName == "String" || fullName == "Array" || fullName == "std.HashMap" || fullName == "std.SortedMap" || fullName == "std.SortedSet") {
			return false;
		}
		var cls = view.getClass(fullName);
		if (cls == null) {
			return false;
		}
		var i = 0;
		while (i < cls.fields.length) {
			if (cls.fields[i].name == name) {
				return switch (cls.fields[i].kind) {
					case IFKMethod(_): true;
					case IFKVar(_, _): false;
				};
			}
			i = i + 1;
		}
		return false;
	}

	function typeRefExpr(fullName:String):String {
		var modName = types.moduleOf(fullName);
		var shortName = KotlinType.shortNameOf(fullName);
		if (shortName == "Math") {
			return "kotlin.math";
		}
		if (PolicyQueries.isSyntheticImpl(shortName)) {
			state.markReferencedImpl(fullName);
		}
		imports.requireType(modName, shortName);
		return imports.qualify(modName, shortName);
	}

	function callExpr(callee:IrExpr, args:Array<IrExpr>, retTy:IrType, span:IrSpan):String {
		var c = ExprNorm.stripWrap(callee);

		// Int64 operator lowering
		var int64Op = PolicyQueries.int64OpOf(c, args);
		if (int64Op != null) {
			return emitInt64Op(int64Op, args);
		}

		switch (c.kind) {
			case ETypeExpr("args") | ETypeExpr("Process.args") if (args.length == 0):
				state.processArgsReferenced = true;
				imports.requireType("std.Process", "Process");
				return "Process.args()";
			case ETypeExpr("exit") | ETypeExpr("Process.exit") if (args.length == 1):
				imports.requireType("std.Process", "Process");
				return "Process.exit(" + renderArgs(args) + ")";
			case ETypeExpr("println") if (args.length == 1):
				imports.requireType("std.Console", "Console");
				return "Console.println(" + renderArgs(args) + ")";
			case ETypeExpr("fail") | ETypeExpr("Test.fail"):
				return args.length == 0 ? "error(\"Assertion failed.\")" : (KotlinType.isNullableType(args[0].ty) ? "error(" + expr(args[0]) + " ?: \"Assertion failed.\")" : "error(" + expr(args[0]) + ")");
			case ETypeExpr("equalsFloat") | ETypeExpr("Test.equalsFloat") | ETypeExpr("std.Test.equalsFloat"):
				state.markShimUsed("std.Test");
				return "Test.equalsFloat(" + renderArgs(args) + ")";
			case ETypeExpr("expectErr") | ETypeExpr("Test.expectErr") | ETypeExpr("std.Test.expectErr"):
				state.markShimUsed("std.Test");
				state.markShimUsed("std.Result");
				imports.requireBoringResult();
				return "Test.expectErr(" + renderArgs(args) + ")";
			case ETypeExpr(tName) if (args.length == 1 && (tName == "mapBuilder" || tName == "setBuilder" || StringTools.endsWith(tName, ".mapBuilder") || StringTools.endsWith(tName, ".setBuilder"))):
				var fnName = (tName == "mapBuilder" || StringTools.endsWith(tName, ".mapBuilder")) ? "mapBuilder" : "setBuilder";
				imports.requireType(fnName, fnName);
				var a0 = expr(args[0]);
				if (a0 == "compareStrings" || StringTools.endsWith(a0, ".compareStrings")) {
					imports.requireType("compareStrings", "compareStrings");
					a0 = "::compareStrings";
				}
				var typeSuffix = "";
				if (fnName == "mapBuilder" && currentReturnType != null) {
					switch (IrQueries.follow(currentReturnType, view.symtab)) {
						case TClass(rc, rParams) if (isSortedOrHashMapName(rc) && rParams.length == 2):
							typeSuffix = "<" + types.of(rParams[0]) + ", " + types.of(rParams[1]) + ">";
						case _:
					}
				}
				return fnName + typeSuffix + "(" + a0 + ")";
			case ETypeExpr("Console.log") | ETypeExpr("log") if (args.length == 1):
				imports.requireType("std.Console", "Console");
				return "Console.log(" + renderArgs(args) + ")";
			case ETypeExpr("Ok") if (args.length == 1):
				imports.requireBoringResult();
				return "BoringResult.Ok(" + expr(args[0]) + ")";
			case ETypeExpr("Err") if (args.length == 1):
				imports.requireBoringResult();
				return "BoringResult.Err(" + expr(args[0]) + ")";
			case EField(target, fieldName, isStatic):
				if (isStatic) {
					var owner = staticOwnerName(target);
					var lowered = lowerStaticCall(owner, fieldName, args, retTy, span);
					if (lowered != null) {
						return lowered;
					}
				} else {
					if (fieldName == "get_message" && args.length == 0 && isExceptionType(unwrapNullType(target.ty))) {
						return fieldExpr(target, "get_message", false, retTy, span, false);
					}
					var lowered = lowerInstanceCall(target, fieldName, args, retTy, span);
					if (lowered != null) {
						return lowered;
					}
				}
			case EConst(ICSuper):
				var argParts:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					argParts.push(expr(args[i]));
					i = i + 1;
				}
				return "super(" + argParts.join(", ") + ")";
			case _:
		}

		// Explicit type arguments for SortedMap.builder<K, V>(...).build() / SortedSet.builder<K>(...).build()
		switch (c.kind) {
			case EField(builderCall, "build", false) if (args.length == 0):
				var bc = ExprNorm.stripWrap(builderCall);
				switch (bc.kind) {
					case ECall(builderCallee, builderArgs):
						var bce = ExprNorm.stripWrap(builderCallee);
						switch (bce.kind) {
							case EField(target, "builder", true):
								var owner = staticOwnerName(target);
								if (owner == "std.SortedMap" || owner == "SortedMap") {
									switch (IrQueries.follow(retTy, view.symtab)) {
										case TClass(_, params) if (params.length == 2):
											var kt = types.of(params[0]);
											var vt = types.of(params[1]);
											imports.requireType("std.SortedMap", "SortedMap");
											return "SortedMap.builder<" + kt + ", " + vt + ">(" + renderArgs(builderArgs) + ").build()";
										case _:
									}
								} else if (owner == "std.SortedSet" || owner == "SortedSet") {
									switch (IrQueries.follow(retTy, view.symtab)) {
										case TClass(_, params) if (params.length == 1):
											var kt = types.of(params[0]);
											imports.requireType("std.SortedSet", "SortedSet");
											return "SortedSet.builder<" + kt + ">(" + renderArgs(builderArgs) + ").build()";
										case _:
									}
								}
							case _:
						}
					case _:
				}
			case _:
		}

		var calleeText = switch (c.kind) {
			case ELocal(v): localName(v);
			case EField(target, fieldName, isStatic):
				fieldExpr(target, fieldName, isStatic, c.ty, c.span, false, !KotlinType.isNullableType(retTy));
			case _: expr(callee);
		};
		var paramArgs = switch (c.ty) {
			case TFn(pa, _): pa;
			case _: null;
		};
		var enumArgTypes:Null<Array<IrVar>> = null;
		if (paramArgs == null) {
			switch (c.kind) {
				case EField(target, fieldName, true):
					var enOwner = staticOwnerName(target);
					if (enOwner != null) {
						var en = view.getEnum(enOwner);
						if (en != null) {
							var ctor = findEnumCtor(en, fieldName);
							if (ctor != null) {
								enumArgTypes = ctor.args;
							}
						}
					}
				case _:
			}
		}
		var renderedArgs:Array<String> = [];
		var aligned:Null<Array<Null<IrExpr>>> = null;
		if (paramArgs != null && args.length > 0 && args.length < paramArgs.length) {
			aligned = alignArgsToParams(args, paramArgs);
		}
		if (aligned != null) {
			var ai = 0;
			while (ai < aligned.length) {
				var slot = aligned[ai];
				var expectedArgTy:Null<IrType> = (paramArgs != null && ai < paramArgs.length) ? paramArgs[ai].ty : null;
				if (slot == null) {
					renderedArgs.push("null");
				} else {
					var txt = exprWithExpected(slot, expectedArgTy);
					var paramNonNull = expectedArgTy != null && !KotlinType.isNullableType(expectedArgTy);
					if (!isNullConst(ExprNorm.stripWrap(slot)) && (isNarrowedMutableField(slot) || (paramNonNull && !isSmartCastedField(slot) && KotlinType.isNullableType(slot.ty)))) {
						var isBoolParam = expectedArgTy != null && switch (IrQueries.follow(unwrapNullType(expectedArgTy), view.symtab)) {
							case TBool: true;
							case _: false;
						};
						txt = isBoolParam ? ("(" + txt + " == true)") : (txt + "!!");
					}
					txt = coerceIntToFloatArg(slot, expectedArgTy, txt);
					var projected = maybeProjectStructTypedef(slot.ty, expectedArgTy, txt);
					if (projected != null) {
						txt = projected;
					}
					renderedArgs.push(txt);
				}
				ai = ai + 1;
			}
		} else {
			var i = 0;
			while (i < args.length) {
				var a = args[i];
				var expectedArgTy:Null<IrType> = (paramArgs != null && i < paramArgs.length)
					? paramArgs[i].ty
					: ((enumArgTypes != null && i < enumArgTypes.length) ? enumArgTypes[i].ty : null);
				var txt = exprWithExpected(a, expectedArgTy);
				var paramNonNull = expectedArgTy != null && !KotlinType.isNullableType(expectedArgTy);
				if (!isNullConst(ExprNorm.stripWrap(a)) && (isNarrowedMutableField(a) || (paramNonNull && !isSmartCastedField(a) && (KotlinType.isNullableType(a.ty) || isNullableMapGetExpr(a))))) {
					var isBoolParam = expectedArgTy != null && switch (IrQueries.follow(unwrapNullType(expectedArgTy), view.symtab)) {
						case TBool: true;
						case _: false;
					};
					txt = isBoolParam ? ("(" + txt + " == true)") : (txt + "!!");
				}
				txt = coerceIntToFloatArg(a, expectedArgTy, txt);
				var projected = maybeProjectStructTypedef(a.ty, expectedArgTy, txt);
				if (projected != null) {
					txt = projected;
				}
				renderedArgs.push(txt);
				i = i + 1;
			}
		}
		if (KotlinType.isNullableType(c.ty)) {
			return calleeText + "!!.invoke(" + renderedArgs.join(", ") + ")";
		}
		return calleeText + "(" + renderedArgs.join(", ") + ")";
	}

	function lowerStaticCall(
		owner:Null<String>,
		methodName:String,
		args:Array<IrExpr>,
		retTy:IrType,
		span:IrSpan
	):Null<String> {
		if (owner == null) {
			return null;
		}
		var f32 = FloatPrecision.isF32(ctx);

		// Type.createEnum(Enum, name) -> Enum.valueOf(name)
		if (owner == "Type" && methodName == "createEnum" && args.length == 2) {
			return expr(args[0]) + ".valueOf(" + expr(args[1]) + ")";
		}

		// haxe.Log.trace -> println(...)
		if ((owner == "haxe.Log" || owner == "Log") && methodName == "trace") {
			return args.length == 0 ? "println()" : "println(" + expr(args[0]) + ")";
		}

		// Std.* lowerings
		if (owner == "Std") {
			if (methodName == "isOfType" && args.length == 2) {
				var targetTy = expr(args[1]);
				return "(" + expr(args[0]) + " is " + targetTy + ")";
			}
			if (methodName == "string" && args.length == 1) {
				return "(" + expr(args[0]) + ").toString()";
			}
			if (methodName == "int" && args.length == 1) {
				return "(" + coerceArith(args[0]) + ").toInt()";
			}
		}

		// Type.* lowerings
		if (owner == "Type") {
			if (methodName == "enumConstructor" && args.length == 1) {
				return "(" + expr(args[0]) + ").name";
			}
			if (methodName == "allEnums" && args.length == 1) {
				return expr(args[0]) + ".entries.toMutableList()";
			}
		}

		// Math.* lowerings (note: Math.round uses Haxe half-up floor(x + 0.5))
		if (owner == "Math") {
			if (methodName == "round" && args.length == 1) {
				var a = coerceArith(args[0]);
				if (!isFloatType(args[0].ty) && isIntLiteralExpr(ExprNorm.stripWrap(args[0]))) {
					a = intToFloatText(a);
				}
				return KotlinRuntime.mathRoundExpr(a, f32);
			}
			if (methodName == "floor" && args.length == 1) {
				return "kotlin.math.floor(" + coerceArith(args[0]) + ").toInt()";
			}
			if (methodName == "ceil" && args.length == 1) {
				return "kotlin.math.ceil(" + coerceArith(args[0]) + ").toInt()";
			}
			if (methodName == "abs" && args.length == 1) {
				return "kotlin.math.abs(" + coerceArith(args[0]) + ")";
			}
			if (methodName == "sqrt" && args.length == 1) {
				return "kotlin.math.sqrt(" + coerceArith(args[0]) + ")";
			}
			if ((methodName == "min" || methodName == "max") && args.length == 2) {
				var t0 = unwrapNullType(args[0].ty);
				var t1 = unwrapNullType(args[1].ty);
				var f0 = isFloatType(t0);
				var f1 = isFloatType(t1);
				var wantFloat = f0 || f1 || isFloatType(unwrapNullType(retTy));
				var a0 = coerceArith(args[0]);
				var a1 = coerceArith(args[1]);
				if (wantFloat) {
					var suffix = FloatPrecision.isF32(ctx) ? "toFloat()" : "toDouble()";
					if (!f0) {
						a0 = isIntLiteralExpr(ExprNorm.stripWrap(args[0]))
							? intToFloatText(a0)
							: (KotlinCoerce.isAtomicAppendTarget(a0) ? a0 : "(" + a0 + ")") + "." + suffix;
					}
					if (!f1) {
						a1 = isIntLiteralExpr(ExprNorm.stripWrap(args[1]))
							? intToFloatText(a1)
							: (KotlinCoerce.isAtomicAppendTarget(a1) ? a1 : "(" + a1 + ")") + "." + suffix;
					}
				}
				return "kotlin.math." + methodName + "(" + a0 + ", " + a1 + ")";
			}
			if (methodName == "pow" && args.length == 2) {
				var a0 = coerceArith(args[0]);
				var a1 = coerceArith(args[1]);
				if (!isFloatType(unwrapNullType(args[0].ty))) {
					a0 = isIntLiteralExpr(ExprNorm.stripWrap(args[0]))
						? intToFloatText(a0)
						: (KotlinCoerce.isAtomicAppendTarget(a0) ? a0 : "(" + a0 + ")") + ".toDouble()";
				}
				if (!isFloatType(unwrapNullType(args[1].ty))) {
					a1 = isIntLiteralExpr(ExprNorm.stripWrap(args[1]))
						? intToFloatText(a1)
						: (KotlinCoerce.isAtomicAppendTarget(a1) ? a1 : "(" + a1 + ")") + ".toDouble()";
				}
				return "java.lang.Math.pow(" + a0 + ", " + a1 + ")";
			}
			if (methodName == "isNaN" && args.length == 1) {
				return coerceArith(args[0]) + ".isNaN()";
			}
			if (methodName == "isFinite" && args.length == 1) {
				return coerceArith(args[0]) + ".isFinite()";
			}
			if (methodName == "sin" || methodName == "cos" || methodName == "tan" || methodName == "log" || methodName == "exp") {
				return "kotlin.math." + methodName + "(" + coerceArith(args[0]) + ")";
			}
		}

		// Std.* lowerings
		if (owner == "Std") {
			if (methodName == "string" && args.length == 1) {
				return emitStdString(args[0]);
			}
			if (methodName == "int" && args.length == 1) {
				return "(" + coerceArith(args[0]) + ").toInt()";
			}
			if (methodName == "parseInt" && args.length == 1) {
				return "run { val _s = (" + expr(args[0]) + ").trimStart(); var _i = 0; var _neg = false; if (_i < _s.length && (_s[_i] == '-' || _s[_i] == '+')) { _neg = _s[_i] == '-'; _i++ }; if (_i + 1 < _s.length && _s[_i] == '0' && (_s[_i + 1] == 'x' || _s[_i + 1] == 'X')) { _i += 2; var _e = _i; while (_e < _s.length && (_s[_e] in '0'..'9' || _s[_e] in 'a'..'f' || _s[_e] in 'A'..'F')) _e++; if (_e == _i) null else { val _v = _s.substring(_i, _e).toLongOrNull(16)?.toInt(); if (_v != null && _neg) -_v else _v } } else { var _e = _i; while (_e < _s.length && _s[_e] in '0'..'9') _e++; if (_e == _i) null else { val _v = _s.substring(_i, _e).toLongOrNull()?.toInt(); if (_v != null && _neg) -_v else _v } } }";
			}
			if (methodName == "parseFloat" && args.length == 1) {
				return "((" + expr(args[0]) + ")" + (f32 ? ".toFloatOrNull() ?: Float.NaN)" : ".toDoubleOrNull() ?: Double.NaN)");
			}
		}

		// String.fromCharCode
		if (owner == "String" && methodName == "fromCharCode" && args.length == 1) {
			return "run { val _cp = " + coerceArith(args[0]) + "; if (_cp in 0..0xFFFF) _cp.toChar().toString() else String(Character.toChars(_cp)) }";
		}

		// Synthetic value-type *_Impl_.toString(x) -> x.toString() (parens only if non-atomic)
		if (StringTools.endsWith(owner, "_Impl_") && methodName == "toString" && args.length == 1) {
			var recvText = expr(args[0]);
			return (KotlinCoerce.isAtomicAppendTarget(recvText) ? recvText : "(" + recvText + ")") + ".toString()";
		}
		if (StringTools.endsWith(owner, "_Impl_") && methodName != "_new" && args.length >= 1) {
			var vt0 = valueTypeFieldOf(args[0].ty);
			if (vt0 != null) {
				var recvText = expr(args[0]);
				var rendered:Array<String> = [];
				var ai = 1;
				while (ai < args.length) {
					rendered.push(expr(args[ai]));
					ai = ai + 1;
				}
				return "(" + recvText + ")." + KotlinNameEscape.escape(methodName) + "(" + rendered.join(", ") + ")";
			}
		}

		// std.Console
		if (owner == "std.Console") {
			imports.requireType("std.Console", "Console");
			return "Console." + methodName + "(" + renderArgs(args) + ")";
		}

		// std.Env
		if (owner == "std.Env") {
			imports.requireType("std.Env", "Env");
			return "Env." + methodName + "(" + renderArgs(args) + ")";
		}

		// std.Process
		if (owner == "std.Process") {
			if (methodName == "args") {
				state.processArgsReferenced = true;
			}
			imports.requireType("std.Process", "Process");
			return "Process." + methodName + "(" + renderArgs(args) + ")";
		}

		// std.Fs
		if (owner == "std.Fs" || owner == "Fs") {
			imports.requireType("std.Fs", "Fs");
			return "Fs." + methodName + "(" + renderArgs(args) + ")";
		}

		// std.UString / std.UStringRT
		if (owner == "std.UString" || owner == "std.UStringRT") {
			imports.requireType("std.UStringRT", "UString");
			return "UString." + methodName + "(" + renderArgs(args) + ")";
		}

		// StringTools
		if (owner == "StringTools") {
			if (methodName == "trim" && args.length == 1) {
				return stringToolRecv(args[0]) + ".trim()";
			}
			if (methodName == "ltrim" && args.length == 1) {
				return stringToolRecv(args[0]) + ".trimStart()";
			}
			if (methodName == "rtrim" && args.length == 1) {
				return stringToolRecv(args[0]) + ".trimEnd()";
			}
			if (methodName == "startsWith" && args.length == 2) {
				return stringToolRecv(args[0]) + ".startsWith(" + expr(args[1]) + ")";
			}
			if (methodName == "endsWith" && args.length == 2) {
				return stringToolRecv(args[0]) + ".endsWith(" + expr(args[1]) + ")";
			}
			if (methodName == "contains" && args.length == 2) {
				return stringToolRecv(args[0]) + ".contains(" + expr(args[1]) + ")";
			}
			if (methodName == "lpad" && args.length == 3) {
				return stringToolRecv(args[0]) + ".padStart(" + expr(args[2]) + ", " + expr(args[1]) + "[0])";
			}
			if (methodName == "rpad" && args.length == 3) {
				return stringToolRecv(args[0]) + ".padEnd(" + expr(args[2]) + ", " + expr(args[1]) + "[0])";
			}
			if (methodName == "isSpace" && args.length == 2) {
				var sTxt = stringToolRecv(args[0]);
				var iTxt = expr(args[1]);
				return "run { val _sc = " + sTxt + ".getOrNull(" + iTxt + "); _sc != null && ((_sc.code > 8 && _sc.code < 14) || _sc.code == 32) }";
			}
			if (methodName == "replace" && args.length == 3) {
				return stringToolRecv(args[0]) + ".replace(" + expr(args[1]) + ", " + expr(args[2]) + ")";
			}
			if (methodName == "hex" && args.length == 1) {
				return "(" + expr(args[0]) + ").toUInt().toString(16).uppercase()";
			}
			if (methodName == "hex" && args.length == 2) {
				return "(" + expr(args[0]) + ").toUInt().toString(16).uppercase().padStart(" + expr(args[1]) + ", '0')";
			}
			if (methodName == "isEof" && args.length == 1) {
				return "(" + expr(args[0]) + " == -1)";
			}
			if (methodName == "fastCodeAt" && args.length == 2) {
				return "(" + expr(args[0]) + ".getOrNull(" + expr(args[1]) + ")?.code ?: -1)";
			}
			imports.requireType("runtime.StringTools", "StringTools");
			return "StringTools." + methodName + "(" + renderArgs(args) + ")";
		}

		// haxe.io.Bytes.alloc
		if (owner == "haxe.io.Bytes" && methodName == "alloc" && args.length == 1) {
			return "ByteArray(" + coerceArith(args[0]) + ")";
		}
		if (owner == "haxe.io.Bytes" && methodName == "ofString" && args.length == 1) {
			return expr(args[0]) + ".encodeToByteArray()";
		}

		// haxe.crypto.Sha256
		if (owner == "haxe.crypto.Sha256") {
			imports.requireType("haxe.crypto.Sha256", "Sha256");
			return "Sha256." + methodName + "(" + renderArgs(args) + ")";
		}

		// haxe.io.FPHelper
		if (owner == "haxe.io.FPHelper") {
			imports.requireType("haxe.io.FPHelper", "FPHelper");
			return "FPHelper." + methodName + "(" + renderArgs(args) + ")";
		}

		// std.Test lowerings
		if (owner == "std.Test" || owner == "Test") {
			if (methodName == "equals" && args.length >= 2) {
				state.markShimUsed("std.Test");
				imports.requireType("std.Test", "Test");
				var parts:Array<String> = [];
				var ai = 0;
				while (ai < args.length) {
					var a = args[ai];
					var s = ExprNorm.stripWrap(a);
					if (ai < 2 && isNullConst(s)) {
						parts.push("(null as Any?)");
					} else {
						parts.push(expr(a));
					}
					ai = ai + 1;
				}
				return "Test.equals(" + parts.join(", ") + ")";
			}
			if (methodName == "equalsFloat") {
				state.markShimUsed("std.Test");
				return "Test.equalsFloat(" + renderArgs(args) + ")";
			}
			if (methodName == "expectErr") {
				state.markShimUsed("std.Test");
				state.markShimUsed("std.Result");
				imports.requireBoringResult();
				return "Test.expectErr(" + renderArgs(args) + ")";
			}
		}

		// @:extension static methods are emitted as top-level Kotlin extension functions
		if (args.length >= 1) {
			var ownerCls = view.getClass(owner);
			if (ownerCls != null) {
				var sf = findStaticField(ownerCls, methodName);
				if (sf != null && IrView.hasMeta(sf.meta, ":extension")) {
					var modName = types.moduleOf(owner);
					var escapedMethod = KotlinNameEscape.escape(methodName);
					imports.requireType(modName, escapedMethod);
					var admitsNullRecv = switch (sf.ty) {
						case TFn(pa, _) if (pa.length > 0): KotlinType.isNullableType(pa[0].ty);
						case _: false;
					};
					var recv = coercer.coerce(
						{text: expr(args[0]), storage: null, presence: presenceOf(args[0]), errorDomain: null, unit: null, origin: null, span: args[0].span},
						{type: null, admitsAbsence: admitsNullRecv, role: Receiver("Method"), errorSlot: null}
					);
					if (!admitsNullRecv && isNarrowedMutableField(args[0]) && !StringTools.endsWith(recv, "!!")) {
						recv = recv + "!!";
					}
					var restArgs = args.slice(1);
					return recv + "." + escapedMethod + "(" + renderArgs(restArgs) + ")";
				}
			}
		}

		// std.Result constructors
		if (KotlinType.isStdResultEnum(owner)) {
			imports.requireBoringResult();
			var resParams = expectedExprType != null ? KotlinType.stdResultParams(expectedExprType, view.symtab) : null;
			if (methodName == "Ok" && args.length == 1) {
				var okTy = resParams != null ? resParams.ok : null;
				var argTxt = okTy != null ? exprWithExpected(args[0], okTy) : expr(args[0]);
				if (okTy != null && !KotlinType.isNullableType(okTy) && (isNarrowedMutableField(args[0]) || KotlinType.isNullableType(args[0].ty))) {
					argTxt = argTxt + "!!";
				}
				return "BoringResult.Ok(" + argTxt + ")";
			}
			if (methodName == "Err" && args.length == 1) {
				var errTy = resParams != null ? resParams.err : null;
				var argTxt = errTy != null ? exprWithExpected(args[0], errTy) : expr(args[0]);
				if (errTy != null && !KotlinType.isNullableType(errTy) && (isNarrowedMutableField(args[0]) || KotlinType.isNullableType(args[0].ty))) {
					argTxt = argTxt + "!!";
				}
				return "BoringResult.Err(" + argTxt + ")";
			}
		}

		return null;
	}

	function lowerInstanceCall(
		target:IrExpr,
		methodName:String,
		args:Array<IrExpr>,
		retTy:IrType,
		span:IrSpan
	):Null<String> {
		var admitsNullRecv = methodName == "toString" && args.length == 0;
		var recv = coercer.coerce(
			{text: expr(target), storage: null, presence: presenceOf(target), errorDomain: null, unit: null, origin: null, span: span},
			{type: null, admitsAbsence: admitsNullRecv, role: Receiver("Method"), errorSlot: null}
		);
		if (!admitsNullRecv && isNarrowedMutableField(target) && !StringTools.endsWith(recv, "!!")) {
			recv = recv + "!!";
		}

		var recvTy = unwrapNullType(target.ty);

		// String methods
		if (isStringType(recvTy)) {
			return switch (methodName) {
				case "toUpperCase": recv + ".uppercase()";
				case "toLowerCase": recv + ".lowercase()";
				case "charAt":
					"run { val _s = " + recv + "; val _i = " + expr(args[0]) + "; if (_i < 0 || _i >= _s.length) \"\" else _s[_i].toString() }";
				case "charCodeAt": recv + ".getOrNull(" + renderArgs(args) + ")?.code";
				case "indexOf": recv + ".indexOf(" + renderArgs(args) + ")";
				case "lastIndexOf": recv + ".lastIndexOf(" + renderArgs(args) + ")";
				case "substr" if (args.length == 1):
					"run { val _s = " + recv + "; val _n = _s.length; var _p = " + expr(args[0]) + "; if (_p < 0) _p = (_n + _p).coerceAtLeast(0); if (_p >= _n) \"\" else _s.substring(_p) }";
				case "substr" if (args.length == 2):
					var start = expr(args[0]);
					var len = expr(args[1]);
					"run { val _s = " + recv + "; val _n = _s.length; var _p = " + start + "; val _l = " + len + "; if (_p < 0) _p = (_n + _p).coerceAtLeast(0); if (_l <= 0 || _p >= _n) \"\" else _s.substring(_p, (_p + _l).coerceAtMost(_n)) }";
				case "substring" if (args.length == 1):
					"run { val _s = " + recv + "; _s.substring((" + expr(args[0]) + ").coerceIn(0, _s.length)) }";
				case "substring" if (args.length == 2):
					"run { val _s = " + recv + "; val _n = _s.length; var _a = (" + expr(args[0]) + ").coerceIn(0, _n); var _b = (" + expr(args[1]) + ").coerceIn(0, _n); if (_a > _b) { val _t = _a; _a = _b; _b = _t }; _s.substring(_a, _b) }";
				case "substring":
					recv + ".substring(" + renderArgs(args) + ")";
				case "split":
					var isEmptySep = args.length == 1 && switch (ExprNorm.stripWrap(args[0]).kind) {
						case EConst(ICString("")): true;
						case _: false;
					};
					if (isEmptySep) {
						recv + ".map { it.toString() }.toMutableList()";
					} else {
						recv + ".split(" + renderArgs(args) + ").toMutableList()";
					}
				case "toString":
					recv;
				case _:
					null;
			};
		}

		// Array / ReadOnlyArray methods
		if (ExprNorm.isArrayType(recvTy, view.symtab) || ExprNorm.isReadOnlyArrayType(recvTy, view.symtab)) {
			var elemTy = arrayElementType(recvTy);
			return switch (methodName) {
				case "push" if (args.length == 1):
					recv + ".add(" + renderArrayElemArg(args[0], elemTy) + ")";
				case "push":
					recv + ".add(" + renderArgs(args) + ")";
				case "unshift" if (args.length == 1):
					recv + ".add(0, " + renderArrayElemArg(args[0], elemTy) + ")";
				case "unshift":
					recv + ".add(0, " + renderArgs(args) + ")";
				case "insert" if (args.length == 2):
					recv + ".add(" + expr(args[0]) + ", " + renderArrayElemArg(args[1], elemTy) + ")";
				case "pop": recv + ".removeLastOrNull()";
				case "shift": recv + ".removeFirstOrNull()";
				case "resize" if (args.length == 1):
					var nExpr = ExprNorm.stripWrap(args[0]);
					switch (nExpr.kind) {
						case EConst(ICInt(0)): recv + ".clear()";
						case _: "run { val _n = " + expr(args[0]) + "; if (_n < " + recv + ".size) " + recv + ".subList(_n, " + recv + ".size).clear() }";
					};
				case "splice" if (args.length == 2):
					var s0 = expr(args[0]);
					recv + ".subList(" + s0 + ", " + s0 + " + " + expr(args[1]) + ").clear()";
				case "join": recv + ".joinToString(" + renderArgs(args) + ")";
				case "concat": "(" + recv + " + " + renderArgs(args) + ").toMutableList()";
				case "copy": recv + ".toMutableList()";
				case "reverse": recv + ".reverse()";
				case "sort" if (args.length == 1):
					recv + ".sortWith(Comparator(" + expr(args[0]) + "))";
				case "indexOf": recv + ".indexOf(" + renderArgs(args) + ")";
				case "contains": recv + ".contains(" + renderArgs(args) + ")";
				case "slice" if (args.length == 1):
					"run { val _l = " + recv + "; val _n = _l.size; var _s = " + expr(args[0]) + "; if (_s < 0) _s = (_n + _s).coerceAtLeast(0); if (_s >= _n) mutableListOf() else _l.subList(_s, _n).toMutableList() }";
				case "slice" if (args.length == 2):
					"run { val _l = " + recv + "; val _n = _l.size; var _s = " + expr(args[0]) + "; var _e = " + expr(args[1]) + "; if (_s < 0) _s = (_n + _s).coerceAtLeast(0); if (_e < 0) _e = (_n + _e).coerceAtLeast(0); _s = _s.coerceIn(0, _n); _e = _e.coerceIn(0, _n); if (_s >= _e) mutableListOf() else _l.subList(_s, _e).toMutableList() }";
				case "toString":
					recv + ".joinToString(\", \", \"[\", \"]\")";
				case _:
					null;
			};
		}

		// StringBuf -> StringBuilder
		if (isStringBufType(recvTy)) {
			return switch (methodName) {
				case "add": recv + ".append(" + renderArgs(args) + ")";
				case "addChar": recv + ".append((" + coerceArith(args[0]) + ").toChar())";
				case "toString": recv + ".toString()";
				case _: null;
			};
		}

		// Map / HashMap
		if (PolicyQueries.isMapType(recvTy, view.symtab)) {
			return switch (methodName) {
				case "get": recv + "[" + renderArgs(args) + "]";
				case "set" if (args.length == 2): recv + "[" + expr(args[0]) + "] = " + expr(args[1]);
				case "exists": recv + ".containsKey(" + renderArgs(args) + ")";
				case "remove": recv + ".remove(" + renderArgs(args) + ") != null";
				case "keys": recv + ".keys.iterator()";
				case "iterator": recv + ".values.iterator()";
				case _: null;
			};
		}

		// ByteArray
		if (isBytesType(recvTy)) {
			return switch (methodName) {
				case "get": "(" + recv + "[" + renderArgs(args) + "].toInt() and 0xFF)";
				case "set" if (args.length == 2): recv + "[" + expr(args[0]) + "] = (" + expr(args[1]) + " and 0xFF).toByte()";
				case "sub" if (args.length == 2): recv + ".copyOfRange(" + expr(args[0]) + ", (" + expr(args[0]) + ") + (" + expr(args[1]) + "))";
				case "blit" if (args.length == 4): "(" + expr(args[1]) + ").copyInto(" + recv + ", " + expr(args[0]) + ", " + expr(args[2]) + ", (" + expr(args[2]) + ") + (" + expr(args[3]) + "))";
				case "getString" if (args.length == 2): recv + ".decodeToString(" + expr(args[0]) + ", (" + expr(args[0]) + ") + (" + expr(args[1]) + "))";
				case "toString": recv + ".decodeToString()";
				case _: null;
			};
		}

		if (methodName == "toString" && args.length == 0) {
			return recv + ".toString()";
		}

		return null;
	}

	function newExpr(classFullName:String, typeParams:Array<IrType>, args:Array<IrExpr>, retTy:IrType):String {
		if (classFullName == "Array") {
			if (args.length == 0) {
				var elem = typeParams.length > 0 ? types.of(typeParams[0]) : "Any?";
				return "mutableListOf<" + elem + ">()";
			}
		}
		if (classFullName == "std.StringBuf" || classFullName == "StringBuf") {
			return "StringBuilder(" + renderArgs(args) + ")";
		}
		if (classFullName == "haxe.io.BytesBuffer") {
			imports.requireType("haxe.io.BytesBuffer", "BytesBuffer");
			return "BytesBuffer()";
		}
		if (classFullName == "std.HashMap" || classFullName == "haxe.ds.StringMap" || classFullName == "haxe.ds.IntMap") {
			var tp = renderTypeParams(typeParams);
			return "HashMap" + tp + "()";
		}
		if (classFullName == "Map" || classFullName == "haxe.ds.Map") {
			var tp = renderTypeParams(typeParams);
			return "mutableMapOf" + tp + "()";
		}
		if (classFullName == "std.SortedMap" || classFullName == "SortedMap") {
			var tp = renderTypeParams(typeParams);
			imports.requireType("std.SortedMap", "SortedMapTable");
			return "SortedMapTable" + tp + "(mutableListOf(), mutableListOf())";
		}
		var modName = types.moduleOf(classFullName);
		var shortName = KotlinType.shortNameOf(classFullName);
		imports.requireType(modName, shortName);
		var ctorArgs:Null<Array<IrVar>> = null;
		var cls = view.getClass(classFullName);
		if (cls != null && cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(fn): ctorArgs = fn.args;
				case _:
			}
		}
		var parts:Array<String> = [];
		var aligned:Null<Array<Null<IrExpr>>> = null;
		if (ctorArgs != null && args.length > 0 && args.length < ctorArgs.length) {
			var ctorName = cls != null && cls.ctor != null ? cls.ctor.name : "new";
			var ctorDefs = DefaultArgPass.lastPass != null ? DefaultArgPass.lastPass.findDefaults(classFullName, ctorName) : null;
			var ctorParams:Array<{ty:IrType, isOptional:Bool}> = [];
			var ci = 0;
			while (ci < ctorArgs.length) {
				var hasDef = ctorDefs != null && ci < ctorDefs.length && ctorDefs[ci] != null;
				ctorParams.push({ty: ctorArgs[ci].ty, isOptional: KotlinType.isNullableType(ctorArgs[ci].ty) || hasDef});
				ci = ci + 1;
			}
			aligned = alignArgsToParams(args, ctorParams);
		}
		if (aligned != null) {
			var ai = 0;
			while (ai < aligned.length) {
				var slot = aligned[ai];
				var expTy = (ctorArgs != null && ai < ctorArgs.length) ? ctorArgs[ai].ty : null;
				if (slot == null) {
					parts.push("null");
				} else {
					var txt = exprWithExpected(slot, expTy);
					var slotIsStaticEnum = switch (ExprNorm.stripWrap(slot).kind) {
						case EField(owner, _, true):
							var oName = staticOwnerName(owner);
							oName != null && view.getEnum(oName) != null;
						case _: false;
					};
					if (isNarrowedMutableField(slot) || (!slotIsStaticEnum && expTy != null && !KotlinType.isNullableType(expTy) && KotlinType.isNullableType(slot.ty))) {
						txt = txt + "!!";
					}
					txt = coerceIntToFloatArg(slot, expTy, txt);
					parts.push(txt);
				}
				ai = ai + 1;
			}
		} else {
			var i = 0;
			while (i < args.length) {
				var a = args[i];
				var expTy = (ctorArgs != null && i < ctorArgs.length) ? ctorArgs[i].ty : null;
				var txt = exprWithExpected(a, expTy);
				if (isNarrowedMutableField(a) || (expTy != null && !KotlinType.isNullableType(expTy) && KotlinType.isNullableType(a.ty))) {
					txt = txt + "!!";
				}
				txt = coerceIntToFloatArg(a, expTy, txt);
				parts.push(txt);
				i = i + 1;
			}
		}
		return shortName + renderTypeParams(typeParams) + "(" + parts.join(", ") + ")";
	}

	function functionExpr(func:IrFunc, ty:IrType):String {
		var savedSubst = copyIntString(subst);
		var savedLocalNames = copyIntString(localNames);
		var savedEmitted = copyStringInt(emittedLocalNames);
		var savedRet = currentReturnType;
		var savedAllows = currentReturnAllowsNullable;
		var savedLabel = lambdaReturnLabel;

		currentReturnType = func.retTy;
		currentReturnAllowsNullable = KotlinType.isNullableType(func.retTy);

		var params:Array<String> = [];
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			var name = localName(a);
			params.push(name + ": " + types.of(a.ty));
			i = i + 1;
		}
		var header = params.length > 0 ? params.join(", ") + " -> " : "";
		var stmts = func.body != null ? PolicyQueries.statementsOf(func.body) : [];
		var labelPrefix = "";
		var body = if (stmts.length == 0) {
			"";
		} else if (stmts.length == 1) {
			switch (ExprNorm.stripMeta(stmts[0]).kind) {
				case EReturn(val):
					if (val == null) {
						"Unit";
					} else {
						var needsLabel = containsDirectReturn(val);
						if (needsLabel) {
							lambdaLabelCounter = lambdaLabelCounter + 1;
							var lbl = "_r" + lambdaLabelCounter;
							lambdaReturnLabel = lbl;
							labelPrefix = lbl + "@";
						} else {
							lambdaReturnLabel = null;
						}
						var retTy = currentReturnType;
						var retText = exprWithExpected(val, retTy);
						var admitsAbsence = currentReturnAllowsNullable
							|| (retTy != null && KotlinType.isNullableType(retTy));
						if (retTy != null && !isVoidType(retTy)) {
							retText = coercer.coerce(
								{text: retText, storage: null, presence: presenceOf(val), errorDomain: null, unit: null, origin: null, span: val.span},
								{type: null, admitsAbsence: admitsAbsence, role: Return(""), errorSlot: null}
							);
							if (isFloatType(retTy) && isIntLiteralExpr(ExprNorm.stripWrap(val))) {
								retText = intToFloatText(retText);
							}
						}
						retText;
					}
				case _:
					var needsLabel = containsDirectReturn(stmts[0]);
					if (needsLabel) {
						lambdaLabelCounter = lambdaLabelCounter + 1;
						var lbl = "_r" + lambdaLabelCounter;
						lambdaReturnLabel = lbl;
						labelPrefix = lbl + "@";
					} else {
						lambdaReturnLabel = null;
					}
					var sLines = statementLines(stmts[0], 0);
					if (sLines.length == 0) {
						"";
					} else if (sLines.length == 1) {
						StringTools.ltrim(sLines[0]);
					} else {
						"\n" + blockLines(stmts, 1).join("\n") + "\n";
					}
			}
		} else {
			var needsLabel = false;
			var si = 0;
			while (si < stmts.length) {
				if (containsDirectReturn(stmts[si])) {
					needsLabel = true;
					break;
				}
				si = si + 1;
			}
			if (needsLabel) {
				lambdaLabelCounter = lambdaLabelCounter + 1;
				var lbl = "_r" + lambdaLabelCounter;
				lambdaReturnLabel = lbl;
				labelPrefix = lbl + "@";
			} else {
				lambdaReturnLabel = null;
			}
			"\n" + blockLines(stmts, 1).join("\n") + "\n";
		};

		replaceIntString(subst, savedSubst);
		replaceIntString(localNames, savedLocalNames);
		replaceStringInt(emittedLocalNames, savedEmitted);
		currentReturnType = savedRet;
		currentReturnAllowsNullable = savedAllows;
		lambdaReturnLabel = savedLabel;
		return labelPrefix + "{ " + header + body + " }";
	}

	function containsDirectReturn(e:IrExpr):Bool {
		var found = false;
		function walk(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (node.kind) {
				case EFunction(_):
					return;
				case EReturn(_):
					found = true;
					return;
				case _:
			}
			ExprNorm.iterChildren(node, walk);
		}
		walk(e);
		return found;
	}

	function hasNonResultDirectReturn(e:IrExpr, enclosingRetTy:Null<IrType>):Bool {
		var enclosingIsResult = enclosingRetTy != null && KotlinType.isStdResultType(enclosingRetTy, view.symtab);
		var found = false;
		function walk(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (ExprNorm.stripMeta(node).kind) {
				case EFunction(_):
				case EReturn(val):
					if (val != null) {
						if (!enclosingIsResult || !isResultExpr(val)) {
							found = true;
						}
					}
				case EBlock(stmts):
					for (st in stmts) walk(st);
				case EIf(c, t, el):
					walk(c); walk(t); if (el != null) walk(el);
				case ESwitch(subj, cases, def, _):
					walk(subj);
					for (cs in cases) walk(cs.body);
					if (def != null) walk(def);
				case EWhile(c, b, _):
					walk(c); walk(b);
				case ERangeFor(_, a, b, body):
					walk(a); walk(b); walk(body);
				case ETry(b, catches):
					walk(b);
					for (ct in catches) walk(ct.body);
				case _:
			}
		}
		walk(e);
		return found;
	}

	function isResultExpr(e:IrExpr):Bool {
		var s = ExprNorm.stripWrap(e);
		if (KotlinType.isStdResultType(s.ty, view.symtab)) {
			return true;
		}
		return switch (s.kind) {
			case ECall(callee, _):
				switch (callee.kind) {
					case ETypeExpr("Ok") | ETypeExpr("Err"): true;
					case _: false;
				}
			case _: false;
		};
	}

	function blockExpr(stmts:Array<IrExpr>, blockTy:IrType):String {
		if (stmts.length == 0) {
			return "Unit";
		}
		if (stmts.length == 1) {
			return expr(stmts[0]);
		}
		if (stmts.length == 2) {
			var s0 = ExprNorm.stripWrap(stmts[0]);
			var s1 = ExprNorm.stripWrap(stmts[1]);
			switch ([s0.kind, s1.kind]) {
				case [EVar(v, initExpr), ELocal(retVar)] if (v.id == retVar.id && initExpr != null):
					if (types.of(initExpr.ty) == types.of(blockTy) || (v.name == "this" && valueTypeFieldOf(initExpr.ty) != null)) {
						var prevExp = expectedExprType;
						expectedExprType = blockTy;
						var simplified = expr(initExpr);
						expectedExprType = prevExp;
						var vt = valueTypeFieldOf(initExpr.ty);
						if (vt != null && types.of(initExpr.ty) != types.of(blockTy) && !StringTools.endsWith(simplified, "." + vt.field)) {
							return simplified + "." + vt.field;
						}
						return simplified;
					}
				case _:
			}
		}
		var retTy = currentReturnType;
		var expTy = expectedExprType;
		var preserveNull = currentReturnAllowsNullable
			|| (retTy != null && KotlinType.isNullableType(retTy))
			|| (expTy != null && KotlinType.isNullableType(expTy));
		var savedLabel = lambdaReturnLabel;
		var savedBlockRet = currentReturnType;
		var shouldLabelRun = false;
		var bi = 0;
		while (bi < stmts.length) {
			if (hasNonResultDirectReturn(stmts[bi], retTy)) {
				shouldLabelRun = true;
				break;
			}
			bi = bi + 1;
		}
		if (shouldLabelRun) {
			lambdaReturnLabel = "run";
			currentReturnType = isVoidType(blockTy) ? null : blockTy;
		}
		var body = "run {\n" + blockLines(stmts, 1, preserveNull).join("\n") + "\n}";
		lambdaReturnLabel = savedLabel;
		currentReturnType = savedBlockRet;
		var vt = valueTypeFieldOf(blockTy);
		if (vt != null && isInlinedValueTypeCtorBlock(stmts)) {
			imports.requireType(types.moduleOf(vt.fullName), vt.name);
			return vt.name + "(" + body + ")";
		}
		return body;
	}

	function isInlinedValueTypeCtorBlock(stmts:Array<IrExpr>):Bool {
		if (stmts.length == 0) {
			return false;
		}
		var last = ExprNorm.stripWrap(stmts[stmts.length - 1]);
		switch (last.kind) {
			case EBlock(inner) if (inner.length > 0):
				return isInlinedValueTypeCtorBlock(inner);
			case ELocal(v) if (v.name == "this"):
			case _:
				return false;
		}
		if (stmts.length < 2) {
			return false;
		}
		var i = 0;
		while (i < stmts.length - 1) {
			switch (ExprNorm.stripWrap(stmts[i]).kind) {
				case EVar(v, null) if (v.name == "this"):
					return true;
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	function valueTypeFieldOf(ty:IrType):Null<{name:String, fullName:String, field:String, underlying:IrType}> {
		var abs = switch (IrQueries.follow(unwrapNullType(ty), view.symtab)) {
			case TAbstract(fullName, _, _): view.getAbstract(fullName);
			case _: null;
		};
		if (abs == null || !KotlinType.isValueTypeAbstract(abs)) {
			return null;
		}
		var implCls = abs.implFullName != "" ? view.getClass(abs.implFullName) : null;
		var field = "value";
		if (implCls != null) {
			var si = 0;
			while (si < implCls.statics.length) {
				var f = implCls.statics[si];
				if (f.name == "_new") {
					switch (f.kind) {
						case IFKMethod(fn) if (fn.args.length > 0):
							field = fn.args[0].name;
						case _:
					}
					break;
				}
				si = si + 1;
			}
		}
		return {name: abs.name, fullName: abs.fullName, field: KotlinNameEscape.escape(field), underlying: abs.underlying};
	}

	function unwrapNumericValueType(operand:IrExpr, txt:String):String {
		var vt = valueTypeFieldOf(operand.ty);
		if (vt == null) {
			switch (ExprNorm.stripWrap(operand).kind) {
				case ELocal(v):
					vt = valueTypeFieldOf(v.ty);
				case _:
			}
		}
		if (vt == null) {
			return txt;
		}
		var u = unwrapNullType(IrQueries.follow(vt.underlying, view.symtab));
		if (!isFloatType(u) && !isIntOrLongType(u)) {
			return txt;
		}
		var suffix = "." + vt.field;
		if (StringTools.endsWith(txt, suffix)) {
			return txt;
		}
		return KotlinCoerce.isAtomicAppendTarget(txt) ? txt + suffix : "(" + txt + ")" + suffix;
	}

	function ifExpr(cond:IrExpr, thenBranch:IrExpr, elseBranch:Null<IrExpr>):String {
		var expTy = expectedExprType;
		var expNonNull = expTy != null && !KotlinType.isNullableType(expTy);
		var branchFloat = (expTy != null && isFloatType(unwrapNullType(expTy)))
			|| (elseBranch != null && (isFloatType(unwrapNullType(thenBranch.ty)) || isFloatType(unwrapNullType(elseBranch.ty))));
		var branchExpTy = if (branchFloat && (expTy == null || !isFloatType(unwrapNullType(expTy)))) {
			elseBranch != null && isFloatType(unwrapNullType(thenBranch.ty)) ? unwrapNullType(thenBranch.ty) : (elseBranch != null ? unwrapNullType(elseBranch.ty) : expTy);
		} else {
			expTy;
		};
		var condText = coerceCondition(cond);
		var savedNonNull = nonNullLocals.copy();
		var savedNonNullFields = nonNullFields.copy();
		applyNullNarrowing(cond, true);
		var thenText = exprWithExpected(thenBranch, branchExpTy);
		if (expNonNull && isNarrowedMutableField(thenBranch)) {
			thenText = thenText + "!!";
		}
		if (branchFloat && !isNullConst(thenBranch)) {
			thenText = coerceIntToFloatArg(thenBranch, branchExpTy, thenText);
		}
		replaceInts(nonNullLocals, savedNonNull);
		replaceStrings(nonNullFields, savedNonNullFields);
		if (elseBranch == null) {
			return "if (" + condText + ") " + thenText;
		}
		applyNullNarrowing(cond, false);
		var elseText = exprWithExpected(elseBranch, branchExpTy);
		if (expNonNull && isNarrowedMutableField(elseBranch)) {
			elseText = elseText + "!!";
		}
		if (branchFloat && !isNullConst(elseBranch)) {
			elseText = coerceIntToFloatArg(elseBranch, branchExpTy, elseText);
		}
		replaceInts(nonNullLocals, savedNonNull);
		replaceStrings(nonNullFields, savedNonNullFields);
		return "(if (" + condText + ") " + thenText + " else " + elseText + ")";
	}

	function castExpr(inner:IrExpr, targetTy:IrType, castKind:CastKind):String {
		var innerText = expr(inner);
		var targetText = types.of(targetTy);
		if (isFloatType(targetTy) && isIntOrLongType(inner.ty)) {
			if (isIntLiteralExpr(ExprNorm.stripWrap(inner))) {
				return intToFloatText(innerText);
			}
			return innerText + (FloatPrecision.isF32(ctx) ? ".toFloat()" : ".toDouble()");
		}
		if (isIntOrLongType(targetTy) && isFloatType(inner.ty)) {
			var needsParens = switch (ExprNorm.stripWrap(inner).kind) {
				case EBinOp(_, _, _) | EUnOp(_, _, _) | EIf(_, _, _): true;
				case _: false;
			};
			return (needsParens ? "(" + innerText + ")" : innerText) + (isLongType(targetTy) ? ".toLong()" : ".toInt()");
		}
		if (isLongType(targetTy) && isIntOrLongType(inner.ty) && !isLongType(inner.ty)) {
			return innerText + ".toLong()";
		}
		return switch (castKind) {
			case CKDowncast: "(" + innerText + " as " + targetText + ")";
			case CKArrayBoundary: innerText + ".toMutableList()";
			case CKTransparent: innerText;
			case CKNumericConvert: innerText;
		};
	}

	function arrayDeclExpr(elements:Array<IrExpr>, ty:IrType):String {
		var elemTy = ExprNorm.arrayElementType(ty, view.symtab);
		var expTy = expectedExprType;
		if (expTy != null) {
			var expElemTy = ExprNorm.arrayElementType(unwrapNullType(expTy), view.symtab);
			if (expElemTy != null) {
				elemTy = expElemTy;
			}
		}
		var isReadOnly = ExprNorm.isReadOnlyArrayType(ty, view.symtab) || (decodeBoundary && !mutableArrayAccess);
		if (elements.length == 1) {
			var single = ExprNorm.stripWrap(elements[0]);
			switch (single.kind) {
				case ERangeFor(_, _, _, _) | EWhile(_, _, _):
					tempCounter = tempCounter + 1;
					var arrName = "_comp_" + tempCounter;
					var elemTypeText = elemTy != null && !containsErrorType(elemTy) ? types.of(elemTy) : "Any?";
					var out:Array<String> = ["run {"];
					out.push(indentPad(1) + "val " + arrName + ": MutableList<" + elemTypeText + "> = mutableListOf<" + elemTypeText + ">()");
					var bodyLines = emitArrayCompLines(single, arrName, elemTy, 1);
					var bi = 0;
					while (bi < bodyLines.length) {
						out.push(bodyLines[bi]);
						bi = bi + 1;
					}
					out.push(indentPad(1) + (isReadOnly ? arrName + ".toList()" : arrName));
					out.push("}");
					return out.join("\n");
				case _:
			}
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < elements.length) {
			var elemTxt = exprWithExpected(elements[i], elemTy);
			if ((isNarrowedMutableField(elements[i]) || presenceOf(elements[i]) == MaybeAbsent)
				&& elemTy != null && !KotlinType.isNullableType(elemTy) && !StringTools.endsWith(elemTxt, "!!")) {
				elemTxt = elemTxt + "!!";
			}
			parts.push(elemTxt);
			i = i + 1;
		}
		var fn = isReadOnly ? "listOf" : "mutableListOf";
		if (elements.length == 0 && elemTy != null && !containsErrorType(elemTy)) {
			return fn + "<" + types.of(elemTy) + ">()";
		}
		return fn + "(" + parts.join(", ") + ")";
	}

	function emitArrayCompLines(e:IrExpr, arrName:String, elemTy:Null<IrType>, indent:Int):Array<String> {
		var pad = indentPad(indent);
		var s = ExprNorm.stripMeta(e);
		return switch (s.kind) {
			case ERangeFor(iterVar, startExpr, endExpr, body):
				var name = localName(iterVar);
				if (name == "_") {
					tempCounter = tempCounter + 1;
					name = "_u_" + tempCounter;
				}
				var startText = coercer.coerce(
					{text: expr(startExpr), storage: null, presence: presenceOf(startExpr), errorDomain: null, unit: null, origin: null, span: startExpr.span},
					{type: null, admitsAbsence: false, role: RangeBound, errorSlot: null}
				);
				var endText = coercer.coerce(
					{text: expr(endExpr), storage: null, presence: presenceOf(endExpr), errorDomain: null, unit: null, origin: null, span: endExpr.span},
					{type: null, admitsAbsence: false, role: RangeBound, errorSlot: null}
				);
				var out:Array<String> = [pad + "for (" + name + " in " + startText + " until " + endText + ") {"];
				var inner = emitArrayCompLines(body, arrName, elemTy, indent + 1);
				var i = 0;
				while (i < inner.length) {
					out.push(inner[i]);
					i = i + 1;
				}
				out.push(pad + "}");
				out;
			case EWhile(cond, body, isDoWhile):
				var condText = coerceCondition(cond);
				var out:Array<String> = [];
				var savedNonNull = nonNullLocals.copy();
				var savedNonNullFields = nonNullFields.copy();
				if (!isDoWhile) {
					applyNullNarrowing(cond, true);
				}
				var inner = emitArrayCompLines(body, arrName, elemTy, indent + 1);
				replaceInts(nonNullLocals, savedNonNull);
				replaceStrings(nonNullFields, savedNonNullFields);
				if (isDoWhile) {
					out.push(pad + "do {");
					var i = 0;
					while (i < inner.length) {
						out.push(inner[i]);
						i = i + 1;
					}
					out.push(pad + "} while (" + condText + ")");
				} else {
					out.push(pad + "while (" + condText + ") {");
					var i = 0;
					while (i < inner.length) {
						out.push(inner[i]);
						i = i + 1;
					}
					out.push(pad + "}");
				}
				out;
			case EIf(cond, thenB, elseB):
				var condText = coerceCondition(cond);
				var savedNonNull = nonNullLocals.copy();
				var savedNonNullFields = nonNullFields.copy();
				applyNullNarrowing(cond, true);
				var thenLines = emitArrayCompLines(thenB, arrName, elemTy, indent + 1);
				replaceInts(nonNullLocals, savedNonNull);
				replaceStrings(nonNullFields, savedNonNullFields);
				var out:Array<String> = [pad + "if (" + condText + ") {"];
				var ti = 0;
				while (ti < thenLines.length) {
					out.push(thenLines[ti]);
					ti = ti + 1;
				}
				if (elseB != null) {
					applyNullNarrowing(cond, false);
					var elseLines = emitArrayCompLines(elseB, arrName, elemTy, indent + 1);
					replaceInts(nonNullLocals, savedNonNull);
					replaceStrings(nonNullFields, savedNonNullFields);
					out.push(pad + "} else {");
					var ei = 0;
					while (ei < elseLines.length) {
						out.push(elseLines[ei]);
						ei = ei + 1;
					}
				}
				out.push(pad + "}");
				out;
			case EBlock(stmts):
				if (stmts.length == 0) {
					[];
				} else {
					var out:Array<String> = [];
					if (stmts.length > 1) {
						var prefix = stmts.slice(0, stmts.length - 1);
						var prefixLines = blockLines(prefix, indent);
						var pi = 0;
						while (pi < prefixLines.length) {
							out.push(prefixLines[pi]);
							pi = pi + 1;
						}
					}
					var tail = emitArrayCompLines(stmts[stmts.length - 1], arrName, elemTy, indent);
					var ti = 0;
					while (ti < tail.length) {
						out.push(tail[ti]);
						ti = ti + 1;
					}
					out;
				}
			case _:
				[pad + arrName + ".add(" + renderArrayElemArg(s, elemTy) + ")"];
		};
	}

	function containsErrorType(ty:IrType):Bool {
		return switch (ty) {
			case TError: true;
			case TNull(inner): containsErrorType(inner);
			case TTypeRef(inner): containsErrorType(inner);
			case TAbstract(_, params, underlying):
				var i = 0;
				while (i < params.length) {
					if (containsErrorType(params[i])) {
						return true;
					}
					i = i + 1;
				}
				containsErrorType(underlying);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params):
				var i = 0;
				while (i < params.length) {
					if (containsErrorType(params[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TTypedef(_, _, params, target):
				var i = 0;
				while (i < params.length) {
					if (containsErrorType(params[i])) {
						return true;
					}
					i = i + 1;
				}
				containsErrorType(target);
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					if (containsErrorType(args[i].ty)) {
						return true;
					}
					i = i + 1;
				}
				containsErrorType(ret);
			case _: false;
		};
	}

	function unwrapNullOnly(ty:IrType):IrType {
		return switch (ty) {
			case TNull(inner): unwrapNullOnly(inner);
			case TTypeRef(inner): unwrapNullOnly(inner);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				unwrapNullOnly(params[0]);
			case other: other;
		};
	}

	function isAnonStructType(ty:IrType):Bool {
		return switch (unwrapNullOnly(ty)) {
			case TTypedef(_, fullName, _, _):
				StringTools.startsWith(KotlinType.shortNameOf(fullName), "AnonStruct_");
			case TClass(fullName, _):
				StringTools.startsWith(KotlinType.shortNameOf(fullName), "AnonStruct_");
			case _: false;
		};
	}

	function anonFieldsOf(ty:Null<IrType>):Null<Array<IrAnonField>> {
		if (ty == null) {
			return null;
		}
		var u = unwrapNullOnly(ty);
		return switch (u) {
			case TTypedef(_, _, _, target):
				anonFieldsOf(target);
			case TAnon(_, tFields):
				tFields;
			case _:
				null;
		};
	}

	function maybeProjectStructTypedef(actualTy:Null<IrType>, expectedTy:Null<IrType>, exprText:String):Null<String> {
		if (actualTy == null || expectedTy == null) {
			return null;
		}
		var aU = unwrapNullOnly(actualTy);
		var eU = unwrapNullOnly(expectedTy);
		var aName = switch (aU) {
			case TTypedef(_, fn, _, _): fn;
			case _: return null;
		};
		var eName = switch (eU) {
			case TTypedef(_, fn, _, _): fn;
			case _: return null;
		};
		if (aName == eName) {
			return null;
		}
		var eFields = anonFieldsOf(eU);
		var aFields = anonFieldsOf(aU);
		if (eFields == null || aFields == null || eFields.length == 0 || aFields.length <= eFields.length) {
			return null;
		}
		var i = 0;
		while (i < eFields.length) {
			if (anonFieldType(aU, eFields[i].name) == null) {
				return null;
			}
			i = i + 1;
		}
		var eTypeText = types.of(eU);
		var parts:Array<String> = [];
		var j = 0;
		while (j < eFields.length) {
			var fn = KotlinNameEscape.escape(eFields[j].name);
			parts.push(fn + " = " + exprText + "." + fn);
			j = j + 1;
		}
		return eTypeText + "(" + parts.join(", ") + ")";
	}

	function anonFieldType(ty:Null<IrType>, fieldName:String):Null<IrType> {
		if (ty == null) {
			return null;
		}
		var u = unwrapNullOnly(ty);
		return switch (u) {
			case TTypedef(_, _, _, target):
				anonFieldType(target, fieldName);
			case TAnon(_, tFields):
				var fi = 0;
				while (fi < tFields.length) {
					if (tFields[fi].name == fieldName) {
						return tFields[fi].ty;
					}
					fi = fi + 1;
				}
				null;
			case _:
				null;
		};
	}

	function objectDeclExpr(typeId:Int, fields:Array<IrObjectField>, ty:IrType):String {
		var effTy = ty;
		var expTy = expectedExprType;
		if (expTy != null) {
			var expUnwrapped = unwrapNullOnly(expTy);
			switch (expUnwrapped) {
				case TTypedef(_, fullName, _, _):
					if (!StringTools.startsWith(KotlinType.shortNameOf(fullName), "AnonStruct_") || matchesAnonFields(expUnwrapped, fields)) {
						effTy = expUnwrapped;
					}
				case _:
			}
		}
		var args:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var fieldExpTy = anonFieldType(effTy, f.name);
			var valTxt = exprWithExpected(f.expr, fieldExpTy);
			if (isNarrowedMutableField(f.expr) && fieldExpTy != null && !KotlinType.isNullableType(fieldExpTy)) {
				valTxt = valTxt + "!!";
			} else if (fieldExpTy != null && !KotlinType.isNullableType(fieldExpTy) && KotlinType.isNullableType(f.expr.ty) && !isNullConst(ExprNorm.stripWrap(f.expr)) && !StringTools.endsWith(valTxt, "!!")) {
				valTxt = valTxt + "!!";
			}
			if (fieldExpTy != null && isFloatType(fieldExpTy) && !isFloatType(f.expr.ty) && !isNullConst(ExprNorm.stripWrap(f.expr))) {
				valTxt = isIntLiteralExpr(ExprNorm.stripWrap(f.expr)) ? intToFloatText(valTxt) : "(" + valTxt + ")" + (FloatPrecision.isF32(ctx) ? ".toFloat()" : ".toDouble()");
			}
			args.push(KotlinNameEscape.escape(f.name) + " = " + valTxt);
			i = i + 1;
		}
		var tyName = types.of(effTy);
		return tyName + "(" + args.join(", ") + ")";
	}

	function matchesAnonFields(ty:IrType, fields:Array<IrObjectField>):Bool {
		var u = unwrapNullOnly(ty);
		return switch (u) {
			case TTypedef(_, _, _, target):
				matchesAnonFields(target, fields);
			case TAnon(_, tFields):
				if (tFields.length != fields.length) {
					return false;
				}
				var i = 0;
				while (i < fields.length) {
					if (anonFieldType(u, fields[i].name) == null) {
						return false;
					}
					i = i + 1;
				}
				true;
			case _:
				false;
		};
	}

	function enumIndexExpr(inner:IrExpr):String {
		return switch (ExprNorm.stripWrap(inner).kind) {
			case EConst(ICInt(v)): Std.string(v);
			case _:
				var recv = expr(inner);
				if (isNarrowedMutableField(inner) || presenceOf(inner) == MaybeAbsent) {
					recv = recv + "!!";
				}
				recv + ".ordinal";
		};
	}

	function resolveCachedSwitchSubject(rendered:String):String {
		var i = switchSubjectRaw.length - 1;
		while (i >= 0) {
			if (switchSubjectRaw[i] == rendered) {
				return switchSubjectVar[i];
			}
			i = i - 1;
		}
		return rendered;
	}

	function enumParameterExpr(inner:IrExpr, enumFullName:String, ctorName:String, paramIndex:Int):String {
		var recv = resolveCachedSwitchSubject(expr(inner));
		if (KotlinType.isStdResultEnum(enumFullName)) {
			imports.requireBoringResult();
			var enumParams:Array<IrType> = switch (IrQueries.follow(inner.ty, view.symtab)) {
				case TEnum(_, ps): ps;
				case _: [];
			};
			var fieldName = ctorName == "Ok" ? "value" : "error";
			var typeArg = if (ctorName == "Ok" && enumParams.length >= 1) {
				types.of(enumParams[0]);
			} else if (ctorName == "Err" && enumParams.length >= 2) {
				types.of(enumParams[1]);
			} else {
				"*";
			};
			return "(" + recv + " as BoringResult." + ctorName + "<" + typeArg + ">)." + fieldName;
		}
		var pName = payloadName(enumFullName, ctorName, paramIndex);
		var enumMod = types.moduleOf(enumFullName);
		var owner = state.getPayloadEnumOwner(enumMod);
		var qualifier = owner != null ? owner : KotlinType.shortNameOf(enumFullName);
		if (owner != null) {
			var dot = enumMod.lastIndexOf(".");
			var ownerMod = dot < 0 ? owner : enumMod.substr(0, dot + 1) + owner;
			imports.requireType(ownerMod, owner);
		} else {
			imports.requireType(enumMod, qualifier);
		}
		var typeArgsSuffix = "";
		var en = view.getEnum(enumFullName);
		if (en != null && en.typeParams.length > 0) {
			var ctor = findEnumCtor(en, ctorName);
			if (ctor != null) {
				var usedIdx = KotlinDecl.enumCtorTypeParamIndices(en, ctor);
				if (usedIdx.length > 0) {
					var enumParams:Array<IrType> = switch (IrQueries.follow(inner.ty, view.symtab)) {
						case TEnum(_, ps): ps;
						case _: [];
					};
					var args:Array<String> = [];
					var ui = 0;
					while (ui < usedIdx.length) {
						var idx = usedIdx[ui];
						args.push(idx < enumParams.length ? types.of(enumParams[idx]) : "*");
						ui = ui + 1;
					}
					typeArgsSuffix = "<" + args.join(", ") + ">";
				}
			}
		}
		return "(" + recv + " as " + qualifier + "." + ctorName + typeArgsSuffix + ")." + pName;
	}

	function emitInt64Op(op:Int64Op, args:Array<IrExpr>):String {
		return switch (op) {
			case Make(high, low): "((" + expr(high) + ".toLong() shl 32) or (" + expr(low) + ".toLong() and 0xFFFFFFFFL))";
			case OfInt(value): expr(value) + ".toLong()";
			case GetHigh(value):
				var isHalves = switch (ExprNorm.stripWrap(value).kind) {
					case ELocal(v): fpInt64HalvesIds.indexOf(v.id) >= 0;
					case _: false;
				};
				isHalves ? expr(value) + ".high" : "(" + expr(value) + " ushr 32).toInt()";
			case GetLow(value):
				var isHalves = switch (ExprNorm.stripWrap(value).kind) {
					case ELocal(v): fpInt64HalvesIds.indexOf(v.id) >= 0;
					case _: false;
				};
				isHalves ? expr(value) + ".low" : "(" + expr(value) + ").toInt()";
			case Complement(value): "(" + expr(value) + ").inv()";
			case Add(l, r): "(" + expr(l) + " + " + expr(r) + ")";
			case Sub(l, r): "(" + expr(l) + " - " + expr(r) + ")";
			case Mul(l, r): "(" + expr(l) + " * " + expr(r) + ")";
			case MulInt(l, r): "(" + expr(l) + " * " + expr(r) + ".toLong())";
			case And(l, r): "(" + expr(l) + " and " + expr(r) + ")";
			case Or(l, r): "(" + expr(l) + " or " + expr(r) + ")";
			case Xor(l, r): "(" + expr(l) + " xor " + expr(r) + ")";
			case Shl(l, r): "(" + expr(l) + " shl " + expr(r) + ")";
			case Shr(l, r): "(" + expr(l) + " shr " + expr(r) + ")";
			case Ushr(l, r): "(" + expr(l) + " ushr " + expr(r) + ")";
			case Eq(l, r): "(" + expr(l) + " == " + expr(r) + ")";
			case Neq(l, r): "(" + expr(l) + " != " + expr(r) + ")";
			case Lt(l, r): "(" + expr(l) + " < " + expr(r) + ")";
			case Gt(l, r): "(" + expr(l) + " > " + expr(r) + ")";
			case Lte(l, r): "(" + expr(l) + " <= " + expr(r) + ")";
			case Gte(l, r): "(" + expr(l) + " >= " + expr(r) + ")";
		};
	}

	function emitStdString(e:IrExpr):String {
		var cat = PolicyQueries.stdStringCategory(e.ty, view.symtab);
		var txt = expr(e);
		return switch (cat) {
			case IsString: txt;
			case IsBool: "(" + txt + ").toString()";
			case IsInt: "(" + txt + ").toString()";
			case IsFloat:
				imports.requireType("haxe.io.FPHelper", "FPHelper");
				"FPHelper.formatFloat(" + txt + ")";
			case IsNull: isNullConst(ExprNorm.stripWrap(e)) ? "\"null\"" : "(" + txt + ").toString()";
			case _: "(" + txt + ").toString()";
		};
	}

	// ------------------------------------------------------------------
	// Coercion, nullability & literal helpers
	// ------------------------------------------------------------------

	function presenceOf(e:IrExpr):Presence {
		var s = ExprNorm.stripWrap(e);
		if (isNullConst(s)) {
			return NullLiteral;
		}
		switch (s.kind) {
			case ELocal(v):
				if (nonNullLocals.indexOf(v.id) >= 0) {
					return Present;
				}
				if (kotlinNullableVarIds.indexOf(v.id) >= 0) {
					return MaybeAbsent;
				}
				if (prepared != null && prepared.isTargetEntryNonNull(v.id)) {
					return Present;
				}
			case EField(target, fieldName, _):
				var key = fieldNarrowKey(target, fieldName);
				if (key != null && nonNullFields.indexOf(key) >= 0) {
					return Present;
				}
			case _:
		}
		if (KotlinType.isNullableType(s.ty) || isWidenedNullableReturnCall(s)) {
			return MaybeAbsent;
		}
		return Present;
	}

	function unwrapSealedExceptionMessageArg(superTy:IrType, arg:IrExpr):Null<IrExpr> {
		var sTy = unwrapNullType(IrQueries.follow(superTy, view.symtab));
		var superCls = switch (sTy) {
			case TClass(name, _): view.getClass(name);
			case _: null;
		};
		if (superCls == null || superCls.superClass == null) {
			return null;
		}
		if (!isExceptionType(superTy)) {
			return null;
		}
		var a = ExprNorm.stripWrap(arg);
		return switch (a.kind) {
			case ECall(callee, cargs) if (cargs.length == 1):
				var isSingleString = switch (IrQueries.follow(cargs[0].ty, view.symtab)) {
					case TString: true;
					case _: false;
				};
				if (!isSingleString) {
					return null;
				}
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(owner, _, _):
						switch (IrQueries.follow(owner.ty, view.symtab)) {
							case TEnum(_, _): cargs[0];
							case _:
								var oName = staticOwnerName(owner);
								if (oName != null && view.getEnum(oName) != null) cargs[0] else null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	function isWidenedNullableReturnCall(e:IrExpr):Bool {
		var s = ExprNorm.stripWrap(e);
		return switch (s.kind) {
			case ECall(callee, _):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(target, fieldName, isStatic):
						var cls:Null<IrClassDecl> = null;
						if (isStatic) {
							var owner = staticOwnerName(target);
							if (owner != null) {
								cls = view.getClass(owner);
							}
						} else {
							var tTy = unwrapNullType(IrQueries.follow(target.ty, view.symtab));
							switch (tTy) {
								case TClass(name, _): cls = view.getClass(name);
								case _:
							}
						}
						if (cls == null || IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)) {
							return false;
						}
						var fields = isStatic ? cls.statics : cls.fields;
						var fi = 0;
						while (fi < fields.length) {
							var f = fields[fi];
							if (f.name == fieldName) {
								switch (f.kind) {
									case IFKMethod(fn) if (fn.body != null && !KotlinType.isNullableType(fn.retTy) && !isVoidType(fn.retTy)):
										return returnsSafeCallNullable(fn.body);
									case _:
								}
								return false;
							}
							fi = fi + 1;
						}
						false;
					case _: false;
				}
			case _: false;
		};
	}

	function classOrInterfaceNameOf(ty:IrType):Null<String> {
		var t = IrQueries.follow(ty, view.symtab);
		return switch (t) {
			case TClass(name, _): isArrayLikeName(name) ? null : name;
			case TInterface(name, _): name;
			case _: null;
		};
	}

	function ancestorsOf(typeName:String):Array<String> {
		var out:Array<String> = [];
		var queue:Array<String> = [typeName];
		var qi = 0;
		while (qi < queue.length) {
			var cur = queue[qi];
			qi = qi + 1;
			if (out.indexOf(cur) >= 0) {
				continue;
			}
			out.push(cur);
			var cls = view.getClass(cur);
			if (cls == null) {
				continue;
			}
			if (cls.superClass != null) {
				switch (IrQueries.follow(cls.superClass, view.symtab)) {
					case TClass(sName, _): queue.push(sName);
					case _:
				}
			}
			var ii = 0;
			while (ii < cls.interfaces.length) {
				switch (IrQueries.follow(cls.interfaces[ii], view.symtab)) {
					case TInterface(iName, _) | TClass(iName, _): queue.push(iName);
					case _:
				}
				ii = ii + 1;
			}
		}
		return out;
	}

	function commonSupertypeName(typeNames:Array<String>):Null<String> {
		if (typeNames.length < 2) {
			return null;
		}
		var firstAnc = ancestorsOf(typeNames[0]);
		var ti = 1;
		var shared:Array<String> = firstAnc;
		while (ti < typeNames.length) {
			var anc = ancestorsOf(typeNames[ti]);
			var next:Array<String> = [];
			var si = 0;
			while (si < shared.length) {
				if (anc.indexOf(shared[si]) >= 0) {
					next.push(shared[si]);
				}
				si = si + 1;
			}
			shared = next;
			ti = ti + 1;
		}
		var ci = 0;
		while (ci < shared.length) {
			var name = shared[ci];
			if (name != null && name != "Any" && name != "Dynamic" && name != "std.Any") {
				return name;
			}
			ci = ci + 1;
		}
		return null;
	}

	function coerceCondition(cond:IrExpr):String {
		var savedExp = expectedExprType;
		expectedExprType = null;
		var txt = expr(cond);
		expectedExprType = savedExp;
		var res = coercer.coerce(
			{text: txt, storage: null, presence: presenceOf(cond), errorDomain: null, unit: null, origin: null, span: cond.span},
			{type: null, admitsAbsence: false, role: Condition, errorSlot: null}
		);
		if (KotlinType.isNullableType(cond.ty) && !StringTools.endsWith(res, "== true") && !StringTools.endsWith(res, "!= null") && !StringTools.endsWith(res, "== null")) {
			return "(" + res + " == true)";
		}
		return res;
	}

	function tryQualifyBareEnumCtor(side:IrExpr, peer:IrExpr):Null<String> {
		var s = ExprNorm.stripWrap(side);
		var bareName:Null<String> = switch (s.kind) {
			case ETypeExpr(fullName) if (fullName.indexOf(".") < 0): fullName;
			case _: null;
		};
		if (bareName == null) {
			return null;
		}
		var peerTy = unwrapNullType(IrQueries.follow(peer.ty, view.symtab));
		switch (peerTy) {
			case TEnum(fullName, _):
				var decl = view.getEnum(fullName);
				if (decl != null) {
					var ci = 0;
					while (ci < decl.ctors.length) {
						if (decl.ctors[ci].name == bareName) {
							var modName = types.moduleOf(fullName);
							var shortName = KotlinType.shortNameOf(fullName);
							imports.requireType(modName, shortName);
							return imports.qualify(modName, shortName) + "." + bareName;
						}
						ci = ci + 1;
					}
				}
			case _:
		}
		return null;
	}

	function emitEqBinOp(op:String, lhs:IrExpr, rhs:IrExpr):String {
		var qualR = tryQualifyBareEnumCtor(rhs, lhs);
		var qualL = qualR == null ? tryQualifyBareEnumCtor(lhs, rhs) : null;
		var l = qualL != null ? qualL : expr(lhs);
		var r = qualR != null ? qualR : expr(rhs);
		var lf = isFloatType(lhs.ty);
		var rf = isFloatType(rhs.ty);
		if (lf && !rf && isIntOrLongType(rhs.ty)) {
			r = isIntLiteralExpr(ExprNorm.stripWrap(rhs))
				? intToFloatText(r)
				: (FloatPrecision.isF32(ctx) ? r + ".toFloat()" : r + ".toDouble()");
		} else if (rf && !lf && isIntOrLongType(lhs.ty)) {
			l = isIntLiteralExpr(ExprNorm.stripWrap(lhs))
				? intToFloatText(l)
				: (FloatPrecision.isF32(ctx) ? l + ".toFloat()" : l + ".toDouble()");
		}
		return l + op + r;
	}

	function stringToolRecv(a:IrExpr):String {
		var txt = expr(a);
		if ((isNarrowedMutableField(a) || KotlinType.isNullableType(a.ty)) && !StringTools.endsWith(txt, "!!")) {
			txt = txt + "!!";
		}
		return txt;
	}

	function coerceArith(operand:IrExpr):String {
		var txt = expr(operand);
		var coerced = coercer.coerce(
			{text: txt, storage: null, presence: presenceOf(operand), errorDomain: null, unit: null, origin: null, span: operand.span},
			{type: null, admitsAbsence: false, role: ArithmeticOperand, errorSlot: null}
		);
		return unwrapNumericValueType(operand, coerced);
	}

	function applyNullNarrowing(cond:IrExpr, inThenBranch:Bool):Void {
		var c = ExprNorm.stripWrap(cond);
		switch (c.kind) {
			case EBinOp(BOBoolAnd, lhs, rhs) if (inThenBranch):
				applyNullNarrowing(lhs, true);
				applyNullNarrowing(rhs, true);
			case EBinOp(BOBoolOr, lhs, rhs) if (!inThenBranch):
				applyNullNarrowing(lhs, false);
				applyNullNarrowing(rhs, false);
			case EBinOp(op, lhs, rhs) if (op == BONotEq || op == BOEq):
				var isNotNullCheck = (op == BONotEq && inThenBranch) || (op == BOEq && !inThenBranch);
				if (!isNotNullCheck) {
					return;
				}
				var ls = ExprNorm.stripWrap(lhs);
				var rs = ExprNorm.stripWrap(rhs);
				var target = isNullConst(rs) ? ls : (isNullConst(ls) ? rs : null);
				if (target == null) {
					return;
				}
				switch (target.kind) {
					case ELocal(v):
						if (prepared == null || prepared.nativePromotable(v.id)) {
							addUniqueInt(nonNullLocals, v.id);
						}
					case EField(recv, fieldName, _):
						var key = fieldNarrowKey(recv, fieldName);
						if (key != null && nonNullFields.indexOf(key) < 0) {
							nonNullFields.push(key);
						}
					case _:
				}
			case _:
		}
	}

	function fieldNarrowKey(target:IrExpr, fieldName:String):Null<String> {
		return switch (ExprNorm.stripWrap(target).kind) {
			case EConst(ICThis): "this." + fieldName;
			case ELocal(v): "local:" + Std.string(v.id) + "." + fieldName;
			case EField(inner, innerField, false):
				var parentKey = fieldNarrowKey(inner, innerField);
				parentKey != null ? parentKey + "." + fieldName : null;
			case _: null;
		};
	}

	function floatLiteral(s:String):String {
		var clean = s;
		if (clean.indexOf(".") < 0 && clean.indexOf("e") < 0 && clean.indexOf("E") < 0) {
			clean = clean + ".0";
		} else if (StringTools.endsWith(clean, ".")) {
			clean = clean + "0";
		}
		return FloatPrecision.isF32(ctx) ? clean + "f" : clean;
	}

	function intToFloatText(s:String):String {
		if (s.indexOf(".") >= 0 || s.indexOf("e") >= 0 || s.indexOf("E") >= 0 || StringTools.endsWith(s, "f") || StringTools.endsWith(s, "F")) {
			return s;
		}
		return FloatPrecision.isF32(ctx) ? s + ".0f" : s + ".0";
	}

	function quoteString(s:String):String {
		var buf = new StringBuf();
		buf.add('"');
		var i = 0;
		var n = s.length;
		while (i < n) {
			var ch = s.charAt(i);
			switch (ch) {
				case "\\": buf.add("\\\\");
				case '"': buf.add('\\"');
				case "\n": buf.add("\\n");
				case "\r": buf.add("\\r");
				case "\t": buf.add("\\t");
				case "$": buf.add("\\$");
				case _: buf.add(ch);
			}
			i = i + 1;
		}
		buf.add('"');
		return buf.toString();
	}

	static function isSortedOrHashMapName(fn:String):Bool {
		return fn == "std.SortedMap" || fn == "SortedMap" || fn == "std.HashMap"
			|| fn == "Map" || fn == "haxe.ds.Map"
			|| fn == "SortedMapTable" || fn == "runtime.SortedMapTable"
			|| fn == "boring.runtime.SortedMapTable"
			|| StringTools.endsWith(fn, ".SortedMapTable")
			|| StringTools.endsWith(fn, ".SortedMap");
	}

	function isNullableMapGetExpr(a:IrExpr):Bool {
		var s = ExprNorm.stripWrap(a);
		return switch (s.kind) {
			case ECall(callee, callArgs) if (callArgs.length == 1):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(recv, "get", false):
						var rt = unwrapNullType(IrQueries.follow(recv.ty, view.symtab));
						switch (rt) {
							case TClass(fn, _) if (isSortedOrHashMapName(fn)): true;
							case TAbstract(fn, _, _) if (isSortedOrHashMapName(fn)): true;
							case TTypedef(_, fn, _, _) if (isSortedOrHashMapName(fn)): true;
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
	}

	function mapGetValueType(a:IrExpr):Null<IrType> {
		var s = ExprNorm.stripWrap(a);
		return switch (s.kind) {
			case ECall(callee, callArgs) if (callArgs.length == 1):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(recv, "get", false):
						var rt = unwrapNullType(IrQueries.follow(recv.ty, view.symtab));
						switch (rt) {
							case TClass(fn, params) if (params.length == 2 && isSortedOrHashMapName(fn)): params[1];
							case TAbstract(fn, params, _) if (params.length == 2 && isSortedOrHashMapName(fn)): params[1];
							case TTypedef(_, fn, params, _) if (params.length == 2 && isSortedOrHashMapName(fn)): params[1];
							case _: null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	function inferMapBuilderTypeArgs(varId:Int, stmts:Array<IrExpr>):String {
		var keyTy:Null<IrType> = null;
		var valTy:Null<IrType> = null;
		function walk(node:IrExpr):Void {
			if (keyTy != null && valTy != null) {
				return;
			}
			var s = ExprNorm.stripWrap(node);
			switch (s.kind) {
				case ECall(callee, callArgs) if (callArgs.length == 2):
					switch (ExprNorm.stripWrap(callee).kind) {
						case EField(recv, "put", false):
							switch (ExprNorm.stripWrap(recv).kind) {
								case ELocal(lv) if (lv.id == varId):
									var kt = IrQueries.follow(callArgs[0].ty, view.symtab);
									var vt = IrQueries.follow(callArgs[1].ty, view.symtab);
									if (!containsErrorType(kt) && !containsErrorType(vt)) {
										keyTy = kt;
										valTy = vt;
										return;
									}
								case _:
							}
						case _:
					}
				case _:
			}
			ExprNorm.iterChildren(node, walk);
		}
		var i = 0;
		while (i < stmts.length && (keyTy == null || valTy == null)) {
			walk(stmts[i]);
			i = i + 1;
		}
		if (keyTy != null && valTy != null) {
			return "<" + types.of(keyTy) + ", " + types.of(valTy) + ">";
		}
		return "";
	}

	function isNarrowedMutableField(e:IrExpr):Bool {
		var s = ExprNorm.stripWrap(e);
		return switch (s.kind) {
			case EField(target, fieldName, _):
				var key = fieldNarrowKey(target, fieldName);
				key != null && nonNullFields.indexOf(key) >= 0 && !smartCastableSubject(target, fieldName, key);
			case _: false;
		};
	}

	function isSmartCastedField(e:IrExpr):Bool {
		var s = ExprNorm.stripWrap(e);
		return switch (s.kind) {
			case EField(target, fieldName, _):
				var key = fieldNarrowKey(target, fieldName);
				key != null && nonNullFields.indexOf(key) >= 0 && smartCastableSubject(target, fieldName, key);
			case _: false;
		};
	}

	function smartCastDropClause(clause:String):Bool {
		return ctx.definedValue("kotlin_smartcast_drop") == clause;
	}

	function rootLocalIdOf(e:IrExpr):Int {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ELocal(v): v.id;
			case EField(inner, _, false): rootLocalIdOf(inner);
			case _: -1;
		};
	}

	function isInstanceFieldFinal(ty:IrType, fieldName:String):Bool {
		var fullName = switch (unwrapNullType(IrQueries.follow(ty, view.symtab))) {
			case TClass(fn, _): fn;
			case _: null;
		};
		if (fullName == null) {
			return false;
		}
		var cls = view.getClass(fullName);
		if (cls == null) {
			return false;
		}
		var i = 0;
		while (i < cls.fields.length) {
			if (cls.fields[i].name == fieldName) {
				var f = cls.fields[i];
				return f.isFinal && switch (f.kind) {
					case IFKVar(isFinal, _): isFinal;
					case IFKMethod(_): false;
				};
			}
			i = i + 1;
		}
		return false;
	}

	function isSameCompilationUnit(ty:IrType):Bool {
		var testOut = ctx.definedValue("kotlin-test-output");
		if (testOut == null || testOut == "") {
			return true;
		}
		var fullName = switch (unwrapNullType(IrQueries.follow(ty, view.symtab))) {
			case TClass(fn, _): fn;
			case _: null;
		};
		if (fullName == null) {
			return true;
		}
		var declMod = state.moduleOfClass(fullName);
		return state.isTestUnitModule(imports.selfModule) == state.isTestUnitModule(declMod);
	}

	function smartCastableSubject(target:IrExpr, fieldName:String, key:String):Bool {
		// Clause `val`: a mutable Kotlin `var` property is never smart-castable.
		if (!smartCastDropClause("val") && !isInstanceFieldFinal(target.ty, fieldName)) {
			return false;
		}
		// Clause `closurewrite`: receiver root written in a capturing closure.
		var rootId = rootLocalIdOf(target);
		if (!smartCastDropClause("closurewrite") && rootId >= 0 && closureWrittenIds.indexOf(rootId) >= 0) {
			return false;
		}
		// Clause `rebind`: receiver root reassigned inside the guarded branch.
		if (!smartCastDropClause("rebind") && smartCastUnstableFields.indexOf(key) >= 0) {
			return false;
		}
		// Clause `sameunit`: public API property declared in another module is never smart-castable.
		if (!smartCastDropClause("sameunit") && !isSameCompilationUnit(target.ty)) {
			return false;
		}
		return true;
	}

	function markReboundFieldsInBranch(branch:IrExpr, startIdx:Int):Void {
		if (startIdx >= nonNullFields.length) {
			return;
		}
		var branchWrites:Array<Int> = [];
		var branchClosureWrites:Array<Int> = [];
		var branchNullTested:Array<Int> = [];
		scanWrites(branch, false, branchWrites, branchClosureWrites, branchNullTested);
		if (branchWrites.length == 0) {
			return;
		}
		var i = startIdx;
		while (i < nonNullFields.length) {
			var key = nonNullFields[i];
			if (StringTools.startsWith(key, "local:")) {
				var dot = key.indexOf(".");
				if (dot > 6) {
					var id = Std.parseInt(key.substr(6, dot - 6));
					if (id != null && branchWrites.indexOf(id) >= 0 && smartCastUnstableFields.indexOf(key) < 0) {
						smartCastUnstableFields.push(key);
					}
				}
			}
			i = i + 1;
		}
	}

	function coerceIntToFloatArg(a:IrExpr, expectedTy:Null<IrType>, txt:String):String {
		if (expectedTy == null || !isFloatType(expectedTy)) {
			return txt;
		}
		var argInner = unwrapNullType(a.ty);
		if (isFloatType(argInner) || isNullConst(a)) {
			return txt;
		}
		var stripped = ExprNorm.stripWrap(a);
		if (isIntLiteralExpr(stripped)) {
			return intToFloatText(txt);
		}
		if (isIntOrLongType(argInner)) {
			var suffix = FloatPrecision.isF32(ctx) ? "toFloat()" : "toDouble()";
			var alreadyNonNull = StringTools.endsWith(txt, "!!") || StringTools.endsWith(txt, "!!)");
			var sep = (KotlinType.isNullableType(a.ty) && !alreadyNonNull) ? "?." : ".";
			var base = KotlinCoerce.isAtomicAppendTarget(txt) ? txt : "(" + txt + ")";
			return base + sep + suffix;
		}
		return txt;
	}

	function renderArrayElemArg(a:IrExpr, elemTy:Null<IrType>):String {
		var u = ExprNorm.stripMeta(a);
		switch (u.kind) {
			case EReturn(val) if (val != null):
				u = ExprNorm.stripMeta(val);
			case _:
		}
		var savedRet = currentReturnType;
		currentReturnType = elemTy;
		var txt = exprWithExpected(u, elemTy);
		currentReturnType = savedRet;
		var elemNonNull = elemTy != null && !KotlinType.isNullableType(elemTy);
		if (isNarrowedMutableField(u) || (elemNonNull && KotlinType.isNullableType(u.ty))) {
			txt = txt + "!!";
		}
		return coerceIntToFloatArg(u, elemTy, txt);
	}

	function renderArgs(args:Array<IrExpr>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			var txt = expr(a);
			if (isNarrowedMutableField(a)) {
				txt = txt + "!!";
			}
			parts.push(txt);
			i = i + 1;
		}
		return parts.join(", ");
	}

	function alignArgsToParams(args:Array<IrExpr>, params:Array<{ty:IrType, isOptional:Bool}>):Null<Array<Null<IrExpr>>> {
		if (args.length == 0 || args.length >= params.length) {
			return null;
		}
		var hasMismatch = false;
		var i = 0;
		while (i < args.length) {
			if (!isArgCompatibleWithParam(args[i], params[i].ty)) {
				hasMismatch = true;
				break;
			}
			i = i + 1;
		}
		if (!hasMismatch) {
			return null;
		}
		var n = args.length;
		var m = params.length;
		var inf = 1000000;
		var cost:Array<Array<Int>> = [];
		var take:Array<Array<Bool>> = [];
		var r = 0;
		while (r <= n) {
			var crow:Array<Int> = [];
			var trow:Array<Bool> = [];
			var c = 0;
			while (c <= m) {
				crow.push(inf);
				trow.push(false);
				c = c + 1;
			}
			cost.push(crow);
			take.push(trow);
			r = r + 1;
		}
		var c0 = 0;
		while (c0 <= m) {
			cost[n][c0] = 0;
			c0 = c0 + 1;
		}
		var ai = n - 1;
		while (ai >= 0) {
			var pi = m - 1;
			while (pi >= 0) {
				var best = inf;
				var bestTake = false;
				if (isArgCompatibleWithParam(args[ai], params[pi].ty) && cost[ai + 1][pi + 1] < inf) {
					var matchCost = cost[ai + 1][pi + 1];
					if (matchCost < best) {
						best = matchCost;
						bestTake = true;
					}
				}
				if ((params[pi].isOptional || KotlinType.isNullableType(params[pi].ty)) && cost[ai][pi + 1] < inf) {
					var skipCost = cost[ai][pi + 1] + 1;
					if (skipCost < best) {
						best = skipCost;
						bestTake = false;
					}
				}
				cost[ai][pi] = best;
				take[ai][pi] = bestTake;
				pi = pi - 1;
			}
			ai = ai - 1;
		}
		if (cost[0][0] >= inf) {
			return null;
		}
		var out:Array<Null<IrExpr>> = [];
		var aIdx = 0;
		var pIdx = 0;
		while (aIdx < n && pIdx < m) {
			if (take[aIdx][pIdx]) {
				out.push(args[aIdx]);
				aIdx = aIdx + 1;
				pIdx = pIdx + 1;
			} else {
				out.push(null);
				pIdx = pIdx + 1;
			}
		}
		if (aIdx < n) {
			return null;
		}
		return out;
	}

	function isArgCompatibleWithParam(arg:IrExpr, paramTy:IrType):Bool {
		if (isNullConst(arg)) {
			return KotlinType.isNullableType(paramTy) || switch (IrQueries.follow(paramTy, view.symtab)) {
				case TParam(_) | TError: true;
				case _: false;
			};
		}
		var stripped = ExprNorm.stripWrap(arg);
		switch (stripped.kind) {
			case EArrayDecl(elements) if (elements.length > 0):
				var pElem = ExprNorm.arrayElementType(unwrapNullType(IrQueries.follow(paramTy, view.symtab)), view.symtab);
				if (pElem == null) {
					return false;
				}
				return isArgCompatibleWithParam(elements[0], pElem);
			case EField(owner, _, true):
				var oName = staticOwnerName(owner);
				if (oName != null && view.getEnum(oName) != null) {
					return isArgTypeCompatible(TEnum(oName, []), paramTy);
				}
			case _:
		}
		return isArgTypeCompatible(arg.ty, paramTy);
	}

	function isArgTypeCompatible(argTy:IrType, paramTy:IrType):Bool {
		var aTy = unwrapNullType(IrQueries.follow(argTy, view.symtab));
		var pTy = unwrapNullType(IrQueries.follow(paramTy, view.symtab));
		if (KotlinType.isNullableType(argTy) && !KotlinType.isNullableType(paramTy)) {
			return false;
		}
		return switch ([aTy, pTy]) {
			case [TError, _] | [_, TError] | [TParam(_), _] | [_, TParam(_)]: true;
			case [TInt(_), TInt(_)] | [TBool, TBool] | [TString, TString]: true;
			case [TFloat(_), TFloat(_)] | [TInt(_), TFloat(_)]: true;
			case [TClass(ac, aParams), TClass(pc, pParams)]:
				if (ac == pc) {
					if (isArrayLikeName(ac) && aParams.length == pParams.length) {
						areTypeArgsCompatible(aParams, pParams);
					} else {
						true;
					}
				} else {
					isSubtypeOrImpl(ac, pc);
				}
			case [TClass(ac, _), TInterface(pc, _)] | [TInterface(ac, _), TInterface(pc, _)] | [TInterface(ac, _), TClass(pc, _)]:
				ac == pc || isSubtypeOrImpl(ac, pc);
			case [TEnum(ae, _), TEnum(pe, _)]: ae == pe;
			case [TAbstract(aa, aParams, _), TAbstract(pa, pParams, _)]:
				if (aa == pa) {
					if (isArrayLikeName(aa) && aParams.length == pParams.length) {
						areTypeArgsCompatible(aParams, pParams);
					} else {
						true;
					}
				} else {
					false;
				}
			case [TAbstract(_, _, au), _]:
				isArgTypeCompatible(au, paramTy);
			case [_, TAbstract(_, _, pu)]:
				isArgTypeCompatible(argTy, pu);
			case [TFn(aArgs, _), TFn(pArgs, _)]: aArgs.length == pArgs.length;
			case _: false;
		};
	}

	static function isArrayLikeName(fullName:String):Bool {
		return fullName == "Array" || fullName == "ReadOnlyArray" || StringTools.endsWith(fullName, ".ReadOnlyArray");
	}

	function areTypeArgsCompatible(aParams:Array<IrType>, pParams:Array<IrType>):Bool {
		var i = 0;
		while (i < aParams.length) {
			if (!isArgTypeCompatible(aParams[i], pParams[i])) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function isSubtypeOrImpl(subFullName:String, superFullName:String):Bool {
		if (subFullName == superFullName) {
			return true;
		}
		var stack:Array<String> = [subFullName];
		var seen:Array<String> = [];
		while (stack.length > 0) {
			var cur = stack.pop();
			if (cur == null || seen.indexOf(cur) >= 0) {
				continue;
			}
			seen.push(cur);
			var cls = view.getClass(cur);
			if (cls == null) {
				continue;
			}
			if (cls.superClass != null) {
				switch (cls.superClass) {
					case TClass(sName, _):
						if (sName == superFullName) {
							return true;
						}
						stack.push(sName);
					case _:
				}
			}
			var ii = 0;
			while (ii < cls.interfaces.length) {
				switch (cls.interfaces[ii]) {
					case TInterface(iName, _) | TClass(iName, _):
						if (iName == superFullName) {
							return true;
						}
						stack.push(iName);
					case _:
				}
				ii = ii + 1;
			}
		}
		return false;
	}

	function renderTypeParams(params:Array<IrType>):String {
		if (params.length == 0) {
			return "";
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			parts.push(types.of(params[i]));
			i = i + 1;
		}
		return "<" + parts.join(", ") + ">";
	}

	function staticOwnerName(target:IrExpr):Null<String> {
		return switch (ExprNorm.stripWrap(target).kind) {
			case ETypeExpr(fullName): fullName;
			case _: null;
		};
	}

	function isSuperCall(callee:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(callee).kind) {
			case EConst(ICSuper): true;
			case _: false;
		};
	}

	function thisFieldName(lhs:IrExpr):Null<String> {
		return switch (ExprNorm.stripWrap(lhs).kind) {
			case EField(target, fieldName, false):
				switch (ExprNorm.stripWrap(target).kind) {
					case EConst(ICThis): fieldName;
					case _: null;
				}
			case _: null;
		};
	}

	function isNullConst(e:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EConst(ICNull): true;
			case _: false;
		};
	}

	function isIntLiteralExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICInt(_)): true;
			case EUnOp(UONeg, false, inner): isIntLiteralExpr(ExprNorm.stripWrap(inner));
			case _: false;
		};
	}

	function isVoidType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TVoid: true;
			case _: false;
		};
	}

	function isStringType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TString: true;
			case TClass("String", _): true;
			case _: false;
		};
	}

	function isStringBufType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass(fullName, _): fullName == "std.StringBuf" || fullName == "StringBuf";
			case _: false;
		};
	}

	function isBytesType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass("haxe.io.Bytes", _): true;
			case TTypedef(_, "haxe.io.Bytes", _, _): true;
			case _: false;
		};
	}

	function isFpInt64HalvesInit(init:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(init).kind) {
			case ECall(callee, _):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(subj, "doubleToI64", true):
						switch (ExprNorm.stripWrap(subj).kind) {
							case ETypeExpr("haxe.io.FPHelper"): true;
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
	}

	function isLongType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TAbstract("haxe.Int64", _, _): true;
			case _: false;
		};
	}

	function findEnumCtor(en:IrEnumDecl, name:String):Null<IrEnumCtor> {
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].name == name) {
				return en.ctors[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function needsParensForNot(s:String):Bool {
		return s.indexOf(" ") >= 0 && !StringTools.startsWith(s, "(");
	}

	static function needsParensForNeg(s:String):Bool {
		return (s.indexOf(" ") >= 0 || StringTools.startsWith(s, "-")) && !StringTools.startsWith(s, "(");
	}

	// ------------------------------------------------------------------
	// Typed array map helpers
	// ------------------------------------------------------------------

	static function addUniqueInt(arr:Array<Int>, val:Int):Void {
		if (arr.indexOf(val) < 0) {
			arr.push(val);
		}
	}

	static function setIntString(arr:Array<IntStringEntry>, key:Int, value:String):Void {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].key == key) {
				arr[i].value = value;
				return;
			}
			i = i + 1;
		}
		arr.push({key: key, value: value});
	}

	static function getIntString(arr:Array<IntStringEntry>, key:Int):Null<String> {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].key == key) {
				return arr[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	static function setStringInt(arr:Array<StringIntEntry>, key:String, value:Int):Void {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].key == key) {
				arr[i].value = value;
				return;
			}
			i = i + 1;
		}
		arr.push({key: key, value: value});
	}

	static function getStringInt(arr:Array<StringIntEntry>, key:String):Null<Int> {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].key == key) {
				return arr[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	static function copyIntString(src:Array<IntStringEntry>):Array<IntStringEntry> {
		var out:Array<IntStringEntry> = [];
		var i = 0;
		while (i < src.length) {
			out.push({key: src[i].key, value: src[i].value});
			i = i + 1;
		}
		return out;
	}

	static function copyStringInt(src:Array<StringIntEntry>):Array<StringIntEntry> {
		var out:Array<StringIntEntry> = [];
		var i = 0;
		while (i < src.length) {
			out.push({key: src[i].key, value: src[i].value});
			i = i + 1;
		}
		return out;
	}

	static function replaceIntString(dst:Array<IntStringEntry>, src:Array<IntStringEntry>):Void {
		clearIntString(dst);
		var i = 0;
		while (i < src.length) {
			dst.push({key: src[i].key, value: src[i].value});
			i = i + 1;
		}
	}

	static function replaceStringInt(dst:Array<StringIntEntry>, src:Array<StringIntEntry>):Void {
		clearStringInt(dst);
		var i = 0;
		while (i < src.length) {
			dst.push({key: src[i].key, value: src[i].value});
			i = i + 1;
		}
	}

	static function replaceStrings(dst:Array<String>, src:Array<String>):Void {
		clearStrings(dst);
		var i = 0;
		while (i < src.length) {
			dst.push(src[i]);
			i = i + 1;
		}
	}

	static function replaceInts(dst:Array<Int>, src:Array<Int>):Void {
		clearInts(dst);
		var i = 0;
		while (i < src.length) {
			dst.push(src[i]);
			i = i + 1;
		}
	}

	static function clearIntString(arr:Array<IntStringEntry>):Void {
		while (arr.length > 0) arr.pop();
	}

	static function clearStringInt(arr:Array<StringIntEntry>):Void {
		while (arr.length > 0) arr.pop();
	}

	static function clearStringPairs(arr:Array<StringPairMapEntry>):Void {
		while (arr.length > 0) arr.pop();
	}

	static function clearStrings(arr:Array<String>):Void {
		while (arr.length > 0) arr.pop();
	}

	static function clearInts(arr:Array<Int>):Void {
		while (arr.length > 0) arr.pop();
	}
}

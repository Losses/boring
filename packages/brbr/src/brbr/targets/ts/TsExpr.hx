package brbr.targets.ts;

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
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrQueries;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.passes.ExprNorm;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;
import brbr.policy.PolicyQueries.Int64Op;
import brbr.policy.PolicyQueries.StdStringCategory;
import brbr.policy.PolicyQueries.VariantArmStep;
import brbr.targets.ts.TsDecl.TsExprHooks;

typedef IntStringEntry = {
	id:Int,
	value:String
}

typedef StringIntEntry = {
	key:String,
	value:Int
}

typedef NarrowedVariantEntry = {
	id:Int,
	variant:String
}

typedef IntTypeEntry = {
	id:Int,
	ty:IrType
}

/**
 * Statement and expression lowering from structured `bir.IrExpr` to
 * TypeScript. Operates directly on `bir.IrExpr` / `bir.IrTypes` /
 * `brbr.ir.IrView` with zero `haxe.macro.*`, zero `reflaxe.*`, zero
 * `Dynamic`, zero `Reflect.*`, zero `Type.*`, and zero `haxe.ds.Map`.
 */
class TsExpr {
	final imports:TsImports;
	final types:TsType;
	final view:IrView;
	final ctx:CompileContext;
	final markedNames:TsMarkedNames;
	final stringBufParams:TsStringBufParams;

	var decodeBoundary:Bool;
	var currentClass:Null<IrClassDecl>;
	var currentModule:String;
	var currentFieldName:Null<String>;
	var currentStringBufReturn:Null<String>;
	var currentFuncReturnsNullable:Bool;
	var currentFuncReturnsArray:Bool;
	var currentResultOk:Null<IrType>;
	var currentResultErr:Null<IrType>;
	var currentLambdaResultTy:Null<IrType>;
	var currentFuncBody:Null<IrExpr>;
	var valueTypeReceiverId:Int;
	var valueTypeReceiverName:String;
	var arraySlotDepth:Int;
	var hiddenCounter:Int;
	var tempCounter:Int;
	var inSwitchDepth:Int;
	var inSwitchExprDepth:Int;
	var loopLabelCounter:Int;
	var currentLoopBreakLabel:Null<String>;

	final subst:Array<IntStringEntry>;
	final boundSubst:Array<IntStringEntry>;
	final localAliases:Array<IntStringEntry>;
	final scopedLocalNames:Array<IntStringEntry>;
	final scopedNameCounts:Array<StringIntEntry>;
	final mutatedIds:Array<Int>;
	final catchVarIds:Array<Int>;
	final fpInt64HalvesIds:Array<Int>;
	final nullableWidenedVarIds:Array<Int>;
	final zeroArgEnumVarIds:Array<Int>;
	final frozenFillIds:Array<Int>;
	final unboxedResultIds:Array<Int>;
	final sortedMapBuilderVarIds:Array<Int>;
	final resultUnwrappedBuilderVarIds:Array<Int>;
	final usedNames:Array<String>;
	var crossClassPrivateAccessKeys:Null<Array<String>>;
	final narrowedVariants:Array<NarrowedVariantEntry>;
	final hoistedVarTypes:Array<IntTypeEntry>;
	final currentInScopeTypeParams:Array<String>;

	public function new(
		imports:TsImports,
		types:TsType,
		view:IrView,
		ctx:CompileContext,
		?markedNames:TsMarkedNames,
		?stringBufParams:TsStringBufParams
	) {
		this.imports = imports;
		this.types = types;
		this.view = view;
		this.ctx = ctx;
		this.markedNames = markedNames != null ? markedNames : new TsMarkedNames();
		this.stringBufParams = stringBufParams != null ? stringBufParams : new TsStringBufParams();

		this.decodeBoundary = false;
		this.currentClass = null;
		this.currentModule = imports.selfModule;
		this.currentFieldName = null;
		this.currentStringBufReturn = null;
		this.currentFuncReturnsNullable = false;
		this.currentFuncReturnsArray = false;
		this.currentResultOk = null;
		this.currentResultErr = null;
		this.currentLambdaResultTy = null;
		this.currentFuncBody = null;
		this.crossClassPrivateAccessKeys = null;
		this.valueTypeReceiverId = -1;
		this.valueTypeReceiverName = "";
		this.arraySlotDepth = 0;
		this.hiddenCounter = 0;
		this.tempCounter = 0;
		this.inSwitchDepth = 0;
		this.inSwitchExprDepth = 0;
		this.loopLabelCounter = 0;
		this.currentLoopBreakLabel = null;

		this.subst = [];
		this.boundSubst = [];
		this.localAliases = [];
		this.scopedLocalNames = [];
		this.scopedNameCounts = [];
		this.mutatedIds = [];
		this.catchVarIds = [];
		this.fpInt64HalvesIds = [];
		this.nullableWidenedVarIds = [];
		this.zeroArgEnumVarIds = [];
		this.frozenFillIds = [];
		this.unboxedResultIds = [];
		this.sortedMapBuilderVarIds = [];
		this.resultUnwrappedBuilderVarIds = [];
		this.usedNames = [];
		this.narrowedVariants = [];
		this.hoistedVarTypes = [];
		this.currentInScopeTypeParams = [];
	}

	/**
	 * Returns the callback table expected by `brbr.targets.ts.TsDecl`.
	 */
	public function hooks():TsExprHooks {
		return {
			rawExpression: rawExpression,
			topLevelStatements: topLevelStatements,
			functionBody: functionBody,
			constructorBody: constructorBody,
			valueTypeConstructorBody: valueTypeConstructorBody,
			valueTypeFunctionBody: valueTypeFunctionBody,
			setDecodeBoundary: setDecodeBoundary,
			reserveName: reserveName,
			localName: localName,
			bindLocalName: bindLocalName,
			readVarIds: readVarIds,
			hasCrossClassPrivateAccess: hasCrossClassPrivateAccess
		};
	}

	public function setDecodeBoundary(value:Bool):Void {
		decodeBoundary = value;
	}

	public function reserveName(name:String):Void {
		if (usedNames.indexOf(name) < 0) {
			usedNames.push(name);
		}
	}

	public function bindLocalName(v:IrVar, name:String):Void {
		setIntString(localAliases, v.id, name);
		reserveName(name);
	}

	public function localName(v:IrVar):String {
		var alias = getIntString(localAliases, v.id);
		if (alias != null) {
			return alias;
		}
		if (valueTypeReceiverId >= 0 && v.id == valueTypeReceiverId) {
			return valueTypeReceiverName;
		}
		var scoped = getIntString(scopedLocalNames, v.id);
		if (scoped != null) {
			return scoped;
		}
		if (v.name == "" || v.name == "_g") {
			var existing = getIntString(scopedLocalNames, v.id);
			if (existing != null) {
				return existing;
			}
			hiddenCounter = hiddenCounter + 1;
			var generated = "_tmp" + Std.string(hiddenCounter);
			setIntString(scopedLocalNames, v.id, generated);
			return generated;
		}
		return escapeKeyword(v.name);
	}

	public function rawExpression(e:IrExpr):String {
		return expr(e);
	}

	public function topLevelStatements(e:IrExpr):String {
		resetFunctionState();
		prepareLocals(e);
		return blockLines(PolicyQueries.statementsOf(e), 0).join("\n");
	}

	public function functionBody(cls:IrClassDecl, field:IrField, func:IrFunc):Array<String> {
		resetFunctionState();
		currentClass = cls;
		currentModule = types.moduleOf(cls.fullName);
		currentFieldName = field.name;
		captureInScopeTypeParams(cls, func);
		currentFuncReturnsNullable = PolicyQueries.isNullableType(func.retTy, view.symtab);
		currentFuncReturnsArray = ExprNorm.isArrayType(func.retTy, view.symtab);
		var resParams = TsType.stdResultParams(func.retTy, view.symtab);
		if (resParams != null) {
			currentResultOk = resParams.ok;
			currentResultErr = resParams.err;
		}
		if (field.isStatic && func.args.length > 0 && func.args[0].name == "this") {
			valueTypeReceiverId = func.args[0].id;
			valueTypeReceiverName = escapeKeyword("this");
			reserveName(valueTypeReceiverName);
		}
		var ai = 0;
		while (ai < func.args.length) {
			var a = func.args[ai];
			reserveName(localName(a));
			if (TsStringBufParams.isStringBufType(a.ty, view.symtab)
				&& stringBufParams.isMutatedStringBufParam(currentModule, cls.name, field.name, a.name, ai)) {
				currentStringBufReturn = localName(a);
			}
			ai = ai + 1;
		}
		if (func.body == null) {
			return [];
		}
		prepareLocals(func.body);
		var lines = blockLines(PolicyQueries.statementsOf(func.body), 2);
		clearFunctionContext();
		return lines;
	}

	public function constructorBody(
		cls:IrClassDecl,
		_className:String,
		field:IrField,
		func:IrFunc,
		isException:Bool
	):Array<String> {
		resetFunctionState();
		currentClass = cls;
		currentModule = types.moduleOf(cls.fullName);
		currentFieldName = field.name;
		captureInScopeTypeParams(cls, func);
		var ai = 0;
		while (ai < func.args.length) {
			reserveName(localName(func.args[ai]));
			ai = ai + 1;
		}
		if (func.body == null) {
			clearFunctionContext();
			return isException ? ["    super();"] : [];
		}
		prepareLocals(func.body);
		var stmts = PolicyQueries.statementsOf(func.body);
		var lines = blockLines(stmts, 2);
		if (isException) {
			if (!hasSuperCall(stmts)) {
				var prefix:Array<String> = ["    super();"];
				var i = 0;
				while (i < lines.length) {
					prefix.push(lines[i]);
					i = i + 1;
				}
				lines = prefix;
			} else {
				var superIdx = -1;
				var i = 0;
				while (i < lines.length) {
					if (StringTools.startsWith(StringTools.ltrim(lines[i]), "super(")) {
						superIdx = i;
						break;
					}
					i = i + 1;
				}
				if (superIdx > 0) {
					var superLine = lines[superIdx];
					var reordered:Array<String> = [superLine];
					var j = 0;
					while (j < lines.length) {
						if (j != superIdx) {
							reordered.push(lines[j]);
						}
						j = j + 1;
					}
					lines = reordered;
				}
			}
		}
		clearFunctionContext();
		return lines;
	}

	public function valueTypeConstructorBody(cls:IrClassDecl, field:IrField, func:IrFunc):Array<String> {
		resetFunctionState();
		currentClass = cls;
		currentModule = types.moduleOf(cls.fullName);
		currentFieldName = field.name;
		captureInScopeTypeParams(cls, func);
		if (func.args.length > 0) {
			valueTypeReceiverId = func.args[0].id;
			valueTypeReceiverName = "value";
			reserveName("value");
		}
		if (func.body == null) {
			clearFunctionContext();
			return [];
		}
		prepareLocals(func.body);
		var stmts = PolicyQueries.statementsOf(func.body);
		var filtered:Array<IrExpr> = [];
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i].kind) {
				case EReturn(_):
				case _: filtered.push(stmts[i]);
			}
			i = i + 1;
		}
		var lines = blockLines(filtered, 1);
		clearFunctionContext();
		return lines;
	}

	public function valueTypeFunctionBody(
		cls:IrClassDecl,
		field:IrField,
		func:IrFunc,
		receiverName:String
	):Array<String> {
		resetFunctionState();
		currentClass = cls;
		currentModule = types.moduleOf(cls.fullName);
		currentFieldName = field.name;
		captureInScopeTypeParams(cls, func);
		if (func.args.length > 0 && func.args[0].name == "this") {
			valueTypeReceiverId = func.args[0].id;
			valueTypeReceiverName = receiverName;
			reserveName(receiverName);
		}
		var ai = 0;
		while (ai < func.args.length) {
			reserveName(localName(func.args[ai]));
			ai = ai + 1;
		}
		if (func.body == null) {
			clearFunctionContext();
			return [];
		}
		prepareLocals(func.body);
		var lines = blockLines(PolicyQueries.statementsOf(func.body), 1);
		clearFunctionContext();
		return lines;
	}

	/**
	 * Returns true if any other class in the program reads or writes
	 * `memberName` on `className`, so TsDecl omits TypeScript `private`.
	 */
	public function hasCrossClassPrivateAccess(moduleName:String, className:String, memberName:String):Bool {
		if (crossClassPrivateAccessKeys == null) {
			crossClassPrivateAccessKeys = buildCrossClassPrivateAccessKeys();
		}
		var keys = crossClassPrivateAccessKeys;
		var target = (moduleName == className || StringTools.endsWith(moduleName, "." + className))
			? moduleName + "." + memberName
			: moduleName + "." + className + "." + memberName;
		var lo = 0;
		var hi = keys.length - 1;
		while (lo <= hi) {
			var mid = (lo + hi) >> 1;
			var k = keys[mid];
			if (k == target) {
				return true;
			}
			if (k < target) {
				lo = mid + 1;
			} else {
				hi = mid - 1;
			}
		}
		return false;
	}

	function buildCrossClassPrivateAccessKeys():Array<String> {
		var keys:Array<String> = [];
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(otherCls):
						collectCrossClassAccesses(otherCls, keys);
					case IDInterface(_), IDEnum(_), IDAbstract(_), IDTypedef(_):
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		keys.sort(function(a:String, b:String):Int {
			return a < b ? -1 : (a > b ? 1 : 0);
		});
		var dedup:Array<String> = [];
		var i = 0;
		while (i < keys.length) {
			if (i == 0 || keys[i] != keys[i - 1]) {
				dedup.push(keys[i]);
			}
			i = i + 1;
		}
		return dedup;
	}

	function collectCrossClassAccesses(cls:IrClassDecl, out:Array<String>):Void {
		function walk(e:IrExpr):Void {
			switch (e.kind) {
				case EField(subj, name, isStatic):
					if (isStatic) {
						switch (ExprNorm.stripWrap(subj).kind) {
							case ETypeExpr(fn) if (fn != cls.fullName):
								out.push(fn + "." + name);
							case _:
						}
					} else {
						var recvTy = IrQueries.follow(subj.ty, view.symtab);
						switch (recvTy) {
							case TNull(inner):
								recvTy = IrQueries.follow(inner, view.symtab);
							case TAbstract(an, params, _) if ((an == "Null" || an == "StdTypes.Null") && params.length == 1):
								recvTy = IrQueries.follow(params[0], view.symtab);
							case _:
						}
						switch (recvTy) {
							case TClass(fn, _) if (fn != cls.fullName):
								out.push(fn + "." + name);
							case _:
						}
					}
				case _:
			}
			ExprNorm.iterChildren(e, walk);
		}
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (sf.init != null) {
				walk(sf.init);
			}
			switch (sf.kind) {
				case IFKMethod(func) if (func.body != null): walk(func.body);
				case _:
			}
			si = si + 1;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (f.init != null) {
				walk(f.init);
			}
			switch (f.kind) {
				case IFKMethod(func) if (func.body != null): walk(func.body);
				case _:
			}
			fi = fi + 1;
		}
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(func) if (func.body != null): walk(func.body);
				case _:
			}
		}
	}

	/**
	 * Collects all local variable ids read anywhere inside `e`.
	 */
	public function readVarIds(e:IrExpr):Array<Int> {
		var ids:Array<Int> = [];
		var stack:Array<IrExpr> = [e];
		while (stack.length > 0) {
			var x = stack.pop();
			switch (x.kind) {
				case ELocal(v):
					addUniqueInt(ids, v.id);
				case EVar(_, init):
					if (init != null) {
						stack.push(init);
					}
				case _:
					var children = ExprNorm.childrenOf(x);
					var ci = children.length - 1;
					while (ci >= 0) {
						stack.push(children[ci]);
						ci = ci - 1;
					}
			}
		}
		return ids;
	}

	// ------------------------------------------------------------------
	// Per-function state management
	// ------------------------------------------------------------------

	function resetFunctionState():Void {
		clearArray(subst);
		clearArray(boundSubst);
		clearArray(localAliases);
		clearArray(scopedLocalNames);
		clearArray(scopedNameCounts);
		clearIntArray(mutatedIds);
		clearIntArray(catchVarIds);
		clearIntArray(fpInt64HalvesIds);
		clearIntArray(nullableWidenedVarIds);
		clearIntArray(zeroArgEnumVarIds);
		clearIntArray(frozenFillIds);
		clearIntArray(unboxedResultIds);
		clearIntArray(sortedMapBuilderVarIds);
		clearIntArray(resultUnwrappedBuilderVarIds);
		clearStringArray(usedNames);
		clearArray(narrowedVariants);
		clearArray(hoistedVarTypes);
		hiddenCounter = 0;
		tempCounter = 0;
		inSwitchDepth = 0;
		inSwitchExprDepth = 0;
		loopLabelCounter = 0;
		currentLoopBreakLabel = null;
		arraySlotDepth = 0;
		currentStringBufReturn = null;
		currentFuncReturnsNullable = false;
		currentFuncReturnsArray = false;
		currentResultOk = null;
		currentResultErr = null;
		currentLambdaResultTy = null;
		currentFuncBody = null;
		valueTypeReceiverId = -1;
		while (currentInScopeTypeParams.length > 0) {
			currentInScopeTypeParams.pop();
		}
		valueTypeReceiverName = "";
	}

	function clearFunctionContext():Void {
		currentClass = null;
		currentFieldName = null;
		currentStringBufReturn = null;
		currentFuncReturnsNullable = false;
		currentFuncReturnsArray = false;
		currentResultOk = null;
		currentResultErr = null;
		currentLambdaResultTy = null;
		currentFuncBody = null;
		valueTypeReceiverId = -1;
		while (currentInScopeTypeParams.length > 0) {
			currentInScopeTypeParams.pop();
		}
		valueTypeReceiverName = "";
	}

	function prepareLocals(e:IrExpr):Void {
		currentFuncBody = e;
		function walk(x:IrExpr):Void {
			switch (x.kind) {
				case EVar(v, init):
					assignScopedLocalName(v);
					if (v.isMutable) {
						addUniqueInt(mutatedIds, v.id);
					}
					if (init != null) {
						if (isFpInt64HalvesInit(init)) {
							addUniqueInt(fpInt64HalvesIds, v.id);
						}
						walk(init);
					}
				case EBinOp(BOAssign, lhs, _) | EBinOp(BOAssignOp(_), lhs, _):
					switch (ExprNorm.stripWrap(lhs).kind) {
						case ELocal(v): addUniqueInt(mutatedIds, v.id);
						case _:
					}
					ExprNorm.iterChildren(x, walk);
				case EUnOp(UOIncrement, _, operand) | EUnOp(UODecrement, _, operand):
					switch (ExprNorm.stripWrap(operand).kind) {
						case ELocal(v): addUniqueInt(mutatedIds, v.id);
						case _:
					}
					ExprNorm.iterChildren(x, walk);
				case ERangeFor(iterVar, startExpr, endExpr, body):
					assignScopedLocalName(iterVar);
					addUniqueInt(mutatedIds, iterVar.id);
					walk(startExpr);
					walk(endExpr);
					walk(body);
				case ETry(body, catches):
					walk(body);
					var i = 0;
					while (i < catches.length) {
						assignScopedLocalName(catches[i].local);
						addUniqueInt(catchVarIds, catches[i].local.id);
						walk(catches[i].body);
						i = i + 1;
					}
				case EFunction(func):
					var i = 0;
					while (i < func.args.length) {
						assignScopedLocalName(func.args[i]);
						i = i + 1;
					}
					if (func.body != null) {
						walk(func.body);
					}
				case _:
					ExprNorm.iterChildren(x, walk);
			}
		}
		walk(e);
	}

	function assignScopedLocalName(v:IrVar):Void {
		if (getIntString(localAliases, v.id) != null || getIntString(scopedLocalNames, v.id) != null) {
			return;
		}
		var base = escapeKeyword(v.name == "" ? "_tmp" : v.name);
		var count = getStringInt(scopedNameCounts, base);
		if (count == 0 && usedNames.indexOf(base) < 0) {
			setStringInt(scopedNameCounts, base, 1);
			setIntString(scopedLocalNames, v.id, base);
			reserveName(base);
		} else {
			var next = count + 1;
			var candidate = base + "_" + Std.string(next);
			while (usedNames.indexOf(candidate) >= 0) {
				next = next + 1;
				candidate = base + "_" + Std.string(next);
			}
			setStringInt(scopedNameCounts, base, next);
			setIntString(scopedLocalNames, v.id, candidate);
			reserveName(candidate);
		}
	}

	function freshTemp(prefix:String):String {
		tempCounter = tempCounter + 1;
		var name = prefix + "_" + Std.string(tempCounter);
		while (usedNames.indexOf(name) >= 0) {
			tempCounter = tempCounter + 1;
			name = prefix + "_" + Std.string(tempCounter);
		}
		reserveName(name);
		return name;
	}

	// ------------------------------------------------------------------
	// Statement lowering
	// ------------------------------------------------------------------

	function blockLines(stmts:Array<IrExpr>, indentLevel:Int):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < stmts.length) {
			var lines = stmtLines(stmts[i], indentLevel);
			var j = 0;
			while (j < lines.length) {
				out.push(lines[j]);
				j = j + 1;
			}
			i = i + 1;
		}
		return out;
	}

	function stmtLines(e:IrExpr, indentLevel:Int):Array<String> {
		var ind = indentStr(indentLevel);
		var unwrapped = stripMetaForStmt(e);
		if (unwrapped.meta != null && unwrapped.meta.name == ":mapInit") {
			return [ind + expr(unwrapped.inner) + ";"];
		}
		var node = unwrapped.inner;
		return switch (node.kind) {
			case EBlock(stmts):
				blockLines(stmts, indentLevel);
			case EVar(v, init):
				emitVarStmt(v, init, indentLevel);
			case EReturn(value):
				emitReturnStmt(value, indentLevel);
			case EThrow(value):
				[ind + "throw " + emitThrowValue(value) + ";"];
			case EBreak:
				[ind + (inSwitchDepth > 0 && currentLoopBreakLabel != null ? "break " + currentLoopBreakLabel + ";" : "break;")];
			case EContinue:
				[ind + "continue;"];
			case EIf(cond, thenBranch, elseBranch):
				emitIfStmt(cond, thenBranch, elseBranch, indentLevel);
			case EWhile(cond, body, isDoWhile):
				emitWhileStmt(cond, body, isDoWhile, indentLevel);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				emitRangeForStmt(iterVar, startExpr, endExpr, body, indentLevel);
			case ESwitch(subject, cases, defaultBody, _):
				emitSwitchStmt(subject, cases, defaultBody, indentLevel);
			case ETry(body, catches):
				emitTryStmt(body, catches, indentLevel);
			case EBinOp(BOAssign, lhs, rhs):
				var hoistedAssign = tryEmitHoistedAssignStmt(lhs, rhs, indentLevel);
				hoistedAssign != null ? hoistedAssign : [ind + emitAssignStmt(lhs, rhs) + ";"];
			case EBinOp(BOAssignOp(op), lhs, rhs):
				[ind + emitAssignOpStmt(op, lhs, rhs) + ";"];
			case EConst(ICNull) | EConst(ICBool(_)) | EConst(ICInt(_)) | EConst(ICFloat(_)) | EConst(ICString(_)):
				[];
			case _:
				var rendered = expr(node);
				rendered == "" ? [] : [ind + rendered + ";"];
		};
	}

	function stripMetaForStmt(e:IrExpr):{meta:Null<IrMetaEntry>, inner:IrExpr} {
		var cur = e;
		var lastMeta:Null<IrMetaEntry> = null;
		while (true) {
			switch (cur.kind) {
				case EMeta(m, inner):
					lastMeta = m;
					cur = inner;
				case _:
					return {meta: lastMeta, inner: cur};
			}
		}
	}

	function emitVarStmt(v:IrVar, init:Null<IrExpr>, indentLevel:Int):Array<String> {
		var ind = indentStr(indentLevel);
		var name = localName(v);
		var keyword = (mutatedIds.indexOf(v.id) >= 0 || v.isMutable) ? "let" : "const";
		if (init == null) {
			if (v.name == "this" && currentClass != null && currentFieldName == "_new") {
				switch (currentClass.classKind) {
					case CKAbstractImpl(_):
						valueTypeReceiverId = v.id;
						valueTypeReceiverName = name;
					case _:
				}
			}
			var tyText = types.of(v.ty);
			if (keyword == "const") {
				keyword = "let";
			}
			return [ind + keyword + " " + name + ": " + tyText + ";"];
		}
		// Detect `std.Result` unboxed capture bindings if marked.
		var unwrappedInit = ExprNorm.stripWrap(init);
		var hoisted = tryEmitHoistedVarStmt(v, unwrappedInit, indentLevel);
		if (hoisted != null) {
			return hoisted;
		}
		var initMeta = stripMetaForStmt(init);
		if (initMeta.meta != null && initMeta.meta.name == ":mapInit") {
			switch (initMeta.inner.kind) {
				case ENew(clsFull, _, _) if (clsFull == "std.SortedMap" || clsFull == "SortedMap"):
					switch (IrQueries.follow(v.ty, view.symtab)) {
						case TClass(_, params) if (params.length == 2):
							imports.runtime("SortedMapTableBuilder");
							addUniqueInt(sortedMapBuilderVarIds, v.id);
							var tp = "<" + types.of(params[0]) + ", " + types.of(params[1]) + ">";
							var cmpExpr = sortedKeyComparatorExpr(params[0]);
							return [ind + "const " + name + " = new SortedMapTableBuilder" + tp + "([], [], " + cmpExpr + ");"];
						case _:
					}
				case _:
			}
		}
		if (currentResultOk == null) {
			switch (unwrappedInit.kind) {
				case ECall(callee, args) if (args.length == 0):
					switch (ExprNorm.stripWrap(callee).kind) {
						case EField(target, "builder", true):
							switch (ExprNorm.stripWrap(target).kind) {
								case ETypeExpr(fn) if (fn == "std.SortedMap" || fn == "SortedMap"):
									switch (IrQueries.follow(v.ty, view.symtab)) {
										case TClass("std.SortedMapBuilder", params) if (params.length == 2):
											var resP = TsType.stdResultParams(params[1], view.symtab);
											if (resP != null) {
												imports.runtime("SortedMapTableBuilder");
												addUniqueInt(resultUnwrappedBuilderVarIds, v.id);
												var tp = "<" + types.of(params[0]) + ", " + types.of(resP.ok) + ">";
												var cmpExpr = sortedKeyComparatorExpr(params[0]);
												return [ind + keyword + " " + name + " = new SortedMapTableBuilder" + tp + "([], [], " + cmpExpr + ");"];
											}
										case _:
									}
								case _:
							}
						case _:
					}
				case _:
			}
		}
		var tyAnnotation = "";
		if (ExprNorm.isNullExpr(unwrappedInit) && !PolicyQueries.isNullableType(v.ty, view.symtab) && keyword == "let") {
			if (!hasUnboundTypeParam(v.ty)) {
				var tStr = types.of(v.ty);
				if (tStr != "unknown" && !StringTools.endsWith(tStr, " | null")) {
					addUniqueInt(nullableWidenedVarIds, v.id);
					var nullableStr = switch (IrQueries.follow(v.ty, view.symtab)) {
						case TFn(_, _): "(" + tStr + ") | null";
						case _: tStr + " | null";
					};
					return [ind + "let " + name + ": " + nullableStr + " = null;"];
				}
			}
		}
		if (needsExplicitVarType(v.ty, unwrappedInit) && !hasUnboundTypeParam(v.ty)) {
			var tStr = types.of(v.ty);
			if (isNullTernaryBranch(unwrappedInit) && !PolicyQueries.isNullableType(v.ty, view.symtab) && tStr != "unknown" && !StringTools.endsWith(tStr, " | null")) {
				tStr = switch (IrQueries.follow(v.ty, view.symtab)) {
					case TFn(_, _): "(" + tStr + ") | null";
					case _: tStr + " | null";
				};
				addUniqueInt(nullableWidenedVarIds, v.id);
			}
			tyAnnotation = ": " + tStr;
		} else if (isVoidType(v.ty)) {
			var inferredEnumTy = enumTypeOfFieldLiteral(unwrappedInit);
			if (inferredEnumTy != null) {
				tyAnnotation = ": " + types.of(inferredEnumTy);
			}
		}
		if (tyAnnotation == "" && (PolicyQueries.isNullableType(unwrappedInit.ty, view.symtab) || calleeReturnIsNullable(unwrappedInit))) {
			addUniqueInt(nullableWidenedVarIds, v.id);
		}
		var initEn = enumDeclOfType(v.ty);
		if (initEn == null) {
			initEn = enumDeclOfType(unwrappedInit.ty);
		}
		if (initEn == null) {
			initEn = zeroArgEnumDeclOfExpr(unwrappedInit);
		}
		if (initEn != null && isZeroArgEnumExpr(unwrappedInit, initEn) && (currentFuncBody == null || !ExprNorm.isVarAssigned(currentFuncBody, v.id))) {
			addUniqueInt(zeroArgEnumVarIds, v.id);
		}
		var initText = "";
		var initIsArraySlot = ExprNorm.isArrayType(v.ty, view.symtab) || ExprNorm.isReadOnlyArrayType(v.ty, view.symtab);
		if (initIsArraySlot) {
			arraySlotDepth = arraySlotDepth + 1;
			initText = expr(init);
			arraySlotDepth = arraySlotDepth - 1;
			if (isDataTableRef(unwrappedInit)) {
				initText = "Array.from(" + initText + ")";
			}
		} else {
			initText = switch (unwrappedInit.kind) {
				case EObjectDecl(tid, fields) if (!isVoidType(v.ty)):
					emitObjectDecl(tid, fields, v.ty);
				case _:
					expr(init);
			};
		}
		if (!PolicyQueries.isNullableType(v.ty, view.symtab) && StringTools.startsWith(initText, "readUnit(") && !StringTools.endsWith(initText, "!")) {
			initText = initText + "!";
		}
		var varResParams = TsType.stdResultParams(v.ty, view.symtab);
		if (varResParams != null && isCapturingResultCall(unwrappedInit) && currentFuncBody != null && isResultVarConsumedUnwrapped(v.id, currentFuncBody)) {
			tyAnnotation = ": " + types.of(varResParams.ok);
			return [ind + keyword + " " + name + tyAnnotation + " = " + initText + ";"];
		}
		initText = maybeCaptureResult(unwrappedInit, initText, v.ty);
		return [ind + keyword + " " + name + tyAnnotation + " = " + initText + ";"];
	}

	function isResultVarConsumedUnwrapped(varId:Int, body:IrExpr):Bool {
		var usedAsResult = false;
		var usedUnwrapped = false;
		function isThisVar(e:IrExpr):Bool {
			return switch (ExprNorm.stripWrap(e).kind) {
				case ELocal(lv): lv.id == varId;
				case _: false;
			};
		}
		function walk(e:IrExpr):Void {
			if (usedAsResult) {
				return;
			}
			switch (e.kind) {
				case ESwitch(subj, _, _, _) if (isThisVar(subj)):
					usedAsResult = true;
					return;
				case EEnumIndex(inner) if (isThisVar(inner)):
					usedAsResult = true;
					return;
				case EEnumParameter(inner, _, _, _) if (isThisVar(inner)):
					usedAsResult = true;
					return;
				case EReturn(val) if (val != null && isThisVar(val)):
					usedAsResult = true;
					return;
				case EField(subj, fieldName, false) if (isThisVar(subj)):
					if (fieldName == "ok" || fieldName == "value" || fieldName == "error") {
						usedAsResult = true;
						return;
					}
					usedUnwrapped = true;
				case EArray(subj, _) if (isThisVar(subj)):
					usedUnwrapped = true;
				case ECall(callee, args):
					switch (IrQueries.follow(callee.ty, view.symtab)) {
						case TFn(tyArgs, _):
							var ai = 0;
							while (ai < args.length && ai < tyArgs.length) {
								if (isThisVar(args[ai])) {
									if (TsType.stdResultParams(tyArgs[ai].ty, view.symtab) != null) {
										usedAsResult = true;
										return;
									}
									usedUnwrapped = true;
								}
								ai = ai + 1;
							}
						case _:
					}
				case _:
			}
			ExprNorm.iterChildren(e, walk);
		}
		walk(body);
		return usedUnwrapped && !usedAsResult;
	}

	function enumTypeOfFieldLiteral(e:IrExpr, allowParameterless:Bool = false):Null<IrType> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EField(target, _, _):
				switch (ExprNorm.stripWrap(target).kind) {
					case ETypeExpr(fullName):
						var en = view.getEnum(fullName);
						if (en != null && (allowParameterless || !PolicyQueries.isParameterlessEnum(en)) && !TsType.isStdResultEnum(fullName)) {
							TEnum(fullName, []);
						} else {
							null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	function maybeCaptureResult(e:IrExpr, eText:String, targetTy:IrType):String {
		if (TsType.stdResultParams(targetTy, view.symtab) == null) {
			return eText;
		}
		var resParams = TsType.stdResultParams(e.ty, view.symtab);
		if (resParams == null) {
			resParams = TsType.stdResultParams(targetTy, view.symtab);
		}
		if (resParams != null && isCapturingResultCall(e)) {
			var trimmed = StringTools.trim(eText);
			if (!StringTools.startsWith(trimmed, "{ ok: ")) {
				imports.runtime("boringCapture");
				return "boringCapture<" + types.of(resParams.ok) + ", " + types.of(resParams.err) + ">(() => " + eText + ")";
			}
		}
		return eText;
	}

	function isCapturingResultCall(e:IrExpr):Bool {
		var u = ExprNorm.stripWrap(e);
		return switch (u.kind) {
			case EBlock(stmts) if (stmts.length == 1):
				isCapturingResultCall(stmts[0]);
			case ECall(callee, _):
				var retRes = TsType.stdResultParams(u.ty, view.symtab);
				if (retRes == null) {
					return false;
				}
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(target, _, _):
						switch (ExprNorm.stripWrap(target).kind) {
							case ETypeExpr(fn) if (TsType.isStdResultEnum(fn)):
								false;
							case ETypeExpr(fn) if ((fn == "std.Fs" || fn == "Fs") && !ctx.defined("boring_selfhost")):
								false;
							case _:
								true;
						}
					case ELocal(_):
						false;
					case _:
						true;
				}
			case _:
				false;
		};
	}

	function captureInScopeTypeParams(cls:IrClassDecl, func:IrFunc):Void {
		while (currentInScopeTypeParams.length > 0) {
			currentInScopeTypeParams.pop();
		}
		var ci = 0;
		while (ci < cls.typeParams.length) {
			var name = cls.typeParams[ci].name;
			if (currentInScopeTypeParams.indexOf(name) < 0) {
				currentInScopeTypeParams.push(name);
			}
			ci = ci + 1;
		}
		collectInScopeTypeParams(func.retTy);
		var ai = 0;
		while (ai < func.args.length) {
			collectInScopeTypeParams(func.args[ai].ty);
			ai = ai + 1;
		}
	}

	function collectInScopeTypeParams(t:Null<IrType>):Void {
		if (t == null) {
			return;
		}
		switch (t) {
			case TParam(info):
				if (currentInScopeTypeParams.indexOf(info.name) < 0) {
					currentInScopeTypeParams.push(info.name);
				}
			case TNull(inner):
				collectInScopeTypeParams(inner);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TAbstract(_, params, _) | TTypedef(_, _, params, _):
				var i = 0;
				while (i < params.length) {
					collectInScopeTypeParams(params[i]);
					i = i + 1;
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					collectInScopeTypeParams(args[i].ty);
					i = i + 1;
				}
				collectInScopeTypeParams(ret);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectInScopeTypeParams(fields[i].ty);
					i = i + 1;
				}
			case TTypeRef(target):
				collectInScopeTypeParams(target);
			case TVoid, TBool, TInt(_), TFloat(_), TString, TError:
		}
	}

	function hasUnboundTypeParam(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TParam(info):
				currentInScopeTypeParams.indexOf(info.name) < 0;
			case TNull(inner):
				hasUnboundTypeParam(inner);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TAbstract(_, params, _) | TTypedef(_, _, params, _):
				var i = 0;
				var found = false;
				while (i < params.length) {
					if (hasUnboundTypeParam(params[i])) {
						found = true;
						break;
					}
					i = i + 1;
				}
				found;
			case TFn(args, ret):
				var i = 0;
				var found = hasUnboundTypeParam(ret);
				while (!found && i < args.length) {
					if (hasUnboundTypeParam(args[i].ty)) {
						found = true;
					}
					i = i + 1;
				}
				found;
			case TAnon(_, fields):
				var i = 0;
				var found = false;
				while (i < fields.length) {
					if (hasUnboundTypeParam(fields[i].ty)) {
						found = true;
						break;
					}
					i = i + 1;
				}
				found;
			case TTypeRef(target):
				hasUnboundTypeParam(target);
			case TVoid, TBool, TInt(_), TFloat(_), TString, TError:
				false;
		};
	}

	static function isParameterizedType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TTypedef(_, _, params, _): params.length > 0;
			case TClass(_, params): params.length > 0;
			case TInterface(_, params): params.length > 0;
			case TEnum(_, params): params.length > 0;
			case TNull(inner): isParameterizedType(inner);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				isParameterizedType(params[0]);
			case _: false;
		};
	}

	function needsExplicitVarType(varTy:IrType, init:IrExpr):Bool {
		if (ExprNorm.isNullExpr(init)) {
			return true;
		}
		switch (init.kind) {
			case EConst(ICThis):
				return true;
			case ECall(_, _) | EIf(_, _, _) if (isParameterizedType(varTy) && !hasUnboundTypeParam(varTy)):
				return true;
			case _:
		}
		switch (varTy) {
			case TNull(_):
				return true;
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				return true;
			case _:
		}
		switch (IrQueries.follow(varTy, view.symtab)) {
			case TEnum(_, _):
				return true;
			case _:
		}
		return switch (init.kind) {
			case EArrayDecl(elems) if (elems.length == 0 || hasNullElement(elems) || hasObjectDeclElement(elems) || isEnumArrayType(varTy)): true;
			case EObjectDecl(_): true;
			case ENew(cls, _, _) if (cls == "Array" || cls == "std.HashMap" || cls == "std.SortedMap" || cls == "std.SortedSet"): true;
			case _:
				var res = TsType.stdResultParams(varTy, view.symtab);
				res != null;
		};
	}

	static function isNullTernaryBranch(e:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EIf(_, thenBranch, elseBranch) if (elseBranch != null):
				ExprNorm.isNullExpr(thenBranch) || ExprNorm.isNullExpr(elseBranch);
			case _: false;
		};
	}

	function isEnumArrayType(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TClass("Array", [elem]):
				enumDeclOfType(elem) != null;
			case _:
				false;
		};
	}

	static function hasNullElement(elems:Array<IrExpr>):Bool {
		var i = 0;
		while (i < elems.length) {
			if (ExprNorm.isNullExpr(elems[i])) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function hasObjectDeclElement(elems:Array<IrExpr>):Bool {
		var i = 0;
		while (i < elems.length) {
			switch (ExprNorm.stripWrap(elems[i]).kind) {
				case EObjectDecl(_, _):
					return true;
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	function emitReturnStmt(value:Null<IrExpr>, indentLevel:Int):Array<String> {
		var ind = indentStr(indentLevel);
		if (value == null) {
			if (currentStringBufReturn != null) {
				return [ind + "return " + currentStringBufReturn + ";"];
			}
			return [ind + "return;"];
		}
		var unwrappedVal = ExprNorm.stripWrap(value);
		switch (unwrappedVal.kind) {
			case ESwitch(subj, cases, defaultBody, _):
				var retCases:Array<IrSwitchCase> = [];
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					retCases.push({
						values: c.values,
						body: wrapTailReturn(c.body),
						span: c.span
					});
					ci = ci + 1;
				}
				var retDef = defaultBody != null ? wrapTailReturn(defaultBody) : null;
				return emitSwitchStmt(subj, retCases, retDef, indentLevel);
			case _:
		}
		if (inSwitchExprDepth > 0) {
			var errVal = tryUnwrapResultErr(value);
			if (errVal != null) {
				imports.runtime("_BoringErr");
				var origin = currentClass != null && currentFieldName != null
					? currentClass.name + "." + currentFieldName
					: currentModule;
				return [ind + "throw new _BoringErr(" + expr(errVal) + ", " + quoteString(origin) + ");"];
			}
		}
		if (currentLambdaResultTy != null) {
			var lamRetText = expr(value);
			return [ind + "return " + maybeCaptureResult(unwrappedVal, lamRetText, currentLambdaResultTy) + ";"];
		}
		if (currentResultOk != null) {
			var okVal = tryUnwrapResultOk(value);
			if (okVal != null) {
				var okText = expr(okVal);
				return [ind + "return " + maybeAssertNonNull(okVal, okText, currentResultOk) + ";"];
			}
			var errVal = tryUnwrapResultErr(value);
			if (errVal != null) {
				imports.runtime("_BoringErr");
				var origin = currentClass != null && currentFieldName != null
					? currentClass.name + "." + currentFieldName
					: currentModule;
				return [ind + "throw new _BoringErr(" + expr(errVal) + ", " + quoteString(origin) + ");"];
			}
			if (TsType.stdResultParams(value.ty, view.symtab) != null && !isCapturingResultCall(value)) {
				imports.runtime("_BoringErr");
				var origin = currentClass != null && currentFieldName != null
					? currentClass.name + "." + currentFieldName
					: currentModule;
				var rVal = expr(value);
				var rTmp = freshTemp("_ret");
				return [
					ind + "const " + rTmp + " = " + rVal + ";",
					ind + "if (" + rTmp + ".ok) { return " + rTmp + ".value; }",
					ind + "throw new _BoringErr(" + rTmp + ".error, " + quoteString(origin) + ");"
				];
			}
		}
		if (decodeBoundary && (ExprNorm.isReadOnlyArrayType(value.ty, view.symtab) || ExprNorm.isArrayType(value.ty, view.symtab))) {
			return [ind + "return Object.freeze(" + expr(value) + ");"];
		}
		if (currentFuncReturnsArray) {
			arraySlotDepth = arraySlotDepth + 1;
			var arrText = expr(value);
			arraySlotDepth = arraySlotDepth - 1;
			return [ind + "return " + arrText + ";"];
		}
		var retText = expr(value);
		var unwrappedRet = ExprNorm.stripWrap(value);
		var retNullable = PolicyQueries.isNullableType(value.ty, view.symtab) || switch (unwrappedRet.kind) {
			case ELocal(v): PolicyQueries.isNullableType(v.ty, view.symtab) || nullableWidenedVarIds.indexOf(v.id) >= 0;
			case EIf(_, tb, eb) if (eb != null):
				ExprNorm.isNullExpr(tb) || ExprNorm.isNullExpr(eb) || isNullableLocalOrType(tb) || isNullableLocalOrType(eb);
			case _: false;
		};
		if (!currentFuncReturnsNullable && retNullable) {
			switch (unwrappedRet.kind) {
				case EConst(ICNull):
				case _: retText = "(" + retText + ")!";
			}
		}
		return [ind + "return " + retText + ";"];
	}

	function emitThrowValue(value:IrExpr):String {
		var errTy = IrQueries.follow(value.ty, view.symtab);
		return switch (errTy) {
			case TClass(fullName, _) if (fullName == "haxe.Exception"):
				expr(value);
			case _:
				expr(value);
		};
	}

	function emitIfStmt(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		indentLevel:Int
	):Array<String> {
		var ind = indentStr(indentLevel);
		var out:Array<String> = [];
		out.push(ind + "if (" + expr(cond) + ") {");
		var thenLines = stmtLines(thenBranch, indentLevel + 1);
		appendAll(out, thenLines);
		if (elseBranch != null) {
			switch (ExprNorm.stripMeta(elseBranch).kind) {
				case EIf(ec, et, ee):
					var nested = emitIfStmt(ec, et, ee, indentLevel);
					if (nested.length > 0) {
						out.push(ind + "} else " + StringTools.ltrim(nested[0]));
						var k = 1;
						while (k < nested.length) {
							out.push(nested[k]);
							k = k + 1;
						}
					} else {
						out.push(ind + "}");
					}
				case _:
					out.push(ind + "} else {");
					appendAll(out, stmtLines(elseBranch, indentLevel + 1));
					out.push(ind + "}");
			}
		} else {
			out.push(ind + "}");
		}
		return out;
	}

	function hasBreakInsideSwitch(e:IrExpr):Bool {
		var found = false;
		function walk(x:IrExpr, inSw:Bool):Void {
			if (found) return;
			switch (x.kind) {
				case EBreak if (inSw):
					found = true;
				case EFunction(_):
				case EWhile(_, _, _) | ERangeFor(_, _, _, _):
					// nested loop traps its own break
				case ESwitch(subj, cases, def, _):
					walk(subj, inSw);
					var isValueSwitch = true;
					var subjTy = effectiveTypeOf(subj);
					if (TsType.stdResultParams(subjTy, view.symtab) != null) {
						isValueSwitch = false;
					} else {
						switch (ExprNorm.stripWrap(subj).kind) {
							case EEnumIndex(inner) if (TsType.stdResultParams(effectiveTypeOf(inner), view.symtab) != null):
								isValueSwitch = false;
							case _:
						}
					}
					var nextInSw = isValueSwitch ? true : inSw;
					var ci = 0;
					while (ci < cases.length) {
						walk(cases[ci].body, nextInSw);
						ci = ci + 1;
					}
					if (def != null) walk(def, nextInSw);
				case _:
					ExprNorm.iterChildren(x, function(ch) walk(ch, inSw));
			}
		}
		walk(e, false);
		return found;
	}

	function emitWhileStmt(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		indentLevel:Int
	):Array<String> {
		var ind = indentStr(indentLevel);
		var out:Array<String> = [];
		var needLabel = hasBreakInsideSwitch(body);
		var prevLabel = currentLoopBreakLabel;
		var prevSwDepth = inSwitchDepth;
		var labelPrefix = "";
		if (needLabel) {
			loopLabelCounter = loopLabelCounter + 1;
			var lbl = "_loop_" + Std.string(loopLabelCounter);
			currentLoopBreakLabel = lbl;
			labelPrefix = lbl + ": ";
		} else {
			currentLoopBreakLabel = null;
		}
		inSwitchDepth = 0;
		if (isDoWhile) {
			out.push(ind + labelPrefix + "do {");
			appendAll(out, stmtLines(body, indentLevel + 1));
			out.push(ind + "} while (" + expr(cond) + ");");
		} else {
			out.push(ind + labelPrefix + "while (" + expr(cond) + ") {");
			appendAll(out, stmtLines(body, indentLevel + 1));
			out.push(ind + "}");
		}
		currentLoopBreakLabel = prevLabel;
		inSwitchDepth = prevSwDepth;
		return out;
	}

	function emitRangeForStmt(
		iterVar:IrVar,
		startExpr:IrExpr,
		endExpr:IrExpr,
		body:IrExpr,
		indentLevel:Int
	):Array<String> {
		var ind = indentStr(indentLevel);
		var iName = localName(iterVar);
		var startText = expr(startExpr);
		var boundExpr = ExprNorm.stripWrap(endExpr);
		var out:Array<String> = [];
		var needLabel = hasBreakInsideSwitch(body);
		var prevLabel = currentLoopBreakLabel;
		var prevSwDepth = inSwitchDepth;
		var labelPrefix = "";
		if (needLabel) {
			loopLabelCounter = loopLabelCounter + 1;
			var lbl = "_loop_" + Std.string(loopLabelCounter);
			currentLoopBreakLabel = lbl;
			labelPrefix = lbl + ": ";
		} else {
			currentLoopBreakLabel = null;
		}
		inSwitchDepth = 0;
		var boundIsSimple = switch (boundExpr.kind) {
			case EConst(ICInt(_)) | ELocal(_): true;
			case _: false;
		};
		if (boundIsSimple) {
			out.push(ind + labelPrefix + "for (let " + iName + " = " + startText + "; " + iName + " < " + expr(boundExpr) + "; " + iName + " += 1) {");
		} else {
			var boundName = freshTemp("_end");
			out.push(ind + labelPrefix + "for (let " + iName + " = " + startText + ", " + boundName + " = " + expr(boundExpr) + "; " + iName + " < " + boundName + "; " + iName + " += 1) {");
		}
		appendAll(out, stmtLines(body, indentLevel + 1));
		out.push(ind + "}");
		currentLoopBreakLabel = prevLabel;
		inSwitchDepth = prevSwDepth;
		return out;
	}

	function emitSwitchStmt(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		indentLevel:Int
	):Array<String> {
		var ind = indentStr(indentLevel);
		var unwrappedSubj = ExprNorm.stripWrap(subject);
		switch (unwrappedSubj.kind) {
			case EEnumIndex(inner):
				var innerTy = effectiveTypeOf(inner);
				var innerResParams = TsType.stdResultParams(innerTy, view.symtab);
				if (innerResParams != null) {
					return emitResultSwitchStmt(inner, cases, defaultBody, indentLevel);
				}
				var innerEnum = enumDeclOfType(innerTy);
				if (innerEnum != null) {
					return emitEnumSwitchStmt(inner, innerEnum, cases, defaultBody, indentLevel);
				}
			case _:
		}
		var subjTy = effectiveTypeOf(subject);
		// Check for std.Result<T, E> switch dispatch.
		var resParams = TsType.stdResultParams(subjTy, view.symtab);
		if (resParams != null) {
			return emitResultSwitchStmt(subject, cases, defaultBody, indentLevel);
		}
		// Check for enum variant switch dispatch.
		var subjEnum = enumDeclOfType(subjTy);
		if (subjEnum != null) {
			return emitEnumSwitchStmt(subject, subjEnum, cases, defaultBody, indentLevel);
		}
		var out:Array<String> = [];
		out.push(ind + "switch (" + expr(subject) + ") {");
		inSwitchDepth = inSwitchDepth + 1;
		var emittedDefault = false;
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var hasNullWildcard = false;
			var vi = 0;
			while (vi < c.values.length) {
				switch (ExprNorm.stripWrap(c.values[vi]).kind) {
					case EConst(ICNull):
						hasNullWildcard = true;
					case ELocal(lv) if (isSwitchWildcardBinder(lv, c.body)):
						hasNullWildcard = true;
					case _:
						out.push(ind + "  case " + expr(c.values[vi]) + ":");
				}
				vi = vi + 1;
			}
			if (hasNullWildcard && !emittedDefault) {
				out.push(ind + "  default:");
				emittedDefault = true;
			} else if (hasNullWildcard) {
				ci = ci + 1;
				continue;
			}
			var bodyLines = stmtLines(c.body, indentLevel + 2);
			appendAll(out, bodyLines);
			if (!endsWithTerminator(c.body)) {
				out.push(ind + "    break;");
			}
			ci = ci + 1;
		}
		if (defaultBody != null && !emittedDefault) {
			out.push(ind + "  default:");
			appendAll(out, stmtLines(defaultBody, indentLevel + 2));
			if (!endsWithTerminator(defaultBody)) {
				out.push(ind + "    break;");
			}
		}
		inSwitchDepth = inSwitchDepth - 1;
		out.push(ind + "}");
		return out;
	}

	function emitResultSwitchStmt(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		indentLevel:Int
	):Array<String> {
		var ind = indentStr(indentLevel);
		var subjExpr = ExprNorm.stripWrap(subject);
		var subjText = expr(subject);
		var subjId = switch (subjExpr.kind) {
			case ELocal(v): v.id;
			case _: -1;
		};
		var needTemp = subjId < 0;
		var holder = needTemp ? freshTemp("_res") : subjText;
		var out:Array<String> = [];
		if (needTemp) {
			subjText = maybeCaptureResult(subject, subjText, effectiveTypeOf(subject));
			out.push(ind + "const " + holder + " = " + subjText + ";");
		}
		var okCase:Null<IrSwitchCase> = null;
		var errCase:Null<IrSwitchCase> = null;
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var ctor = caseResultCtor(c);
			if (ctor == "Ok") {
				okCase = c;
			} else if (ctor == "Err") {
				errCase = c;
			}
			ci = ci + 1;
		}
		if (okCase != null) {
			out.push(ind + "if (" + holder + ".ok) {");
			var okLines = emitVariantArmBody(okCase.body, holder, "Ok", null, indentLevel + 1);
			appendAll(out, okLines);
			if (errCase != null) {
				out.push(ind + "} else {");
				appendAll(out, emitVariantArmBody(errCase.body, holder, "Err", null, indentLevel + 1));
			} else if (defaultBody != null) {
				out.push(ind + "} else {");
				appendAll(out, stmtLines(defaultBody, indentLevel + 1));
			}
			out.push(ind + "}");
		} else if (errCase != null) {
			out.push(ind + "if (!" + holder + ".ok) {");
			appendAll(out, emitVariantArmBody(errCase.body, holder, "Err", null, indentLevel + 1));
			if (defaultBody != null) {
				out.push(ind + "} else {");
				appendAll(out, stmtLines(defaultBody, indentLevel + 1));
			}
			out.push(ind + "}");
		} else if (defaultBody != null) {
			appendAll(out, stmtLines(defaultBody, indentLevel));
		}
		return out;
	}

	function emitEnumSwitchStmt(
		subject:IrExpr,
		en:IrEnumDecl,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		indentLevel:Int
	):Array<String> {
		var ind = indentStr(indentLevel);
		var subjExpr = ExprNorm.stripWrap(subject);
		var subjText = expr(subject);
		var subjId = switch (subjExpr.kind) {
			case ELocal(v): v.id;
			case _: -1;
		};
		var needTemp = subjId < 0;
		var holder = needTemp ? freshTemp("_sw") : subjText;
		var out:Array<String> = [];
		if (needTemp) {
			out.push(ind + "const " + holder + " = " + subjText + ";");
		}
		var subjNullable = isNullableLocalOrType(subject);
		out.push(ind + "switch (" + holder + (subjNullable ? "?.kind" : ".kind") + ") {");
		inSwitchDepth = inSwitchDepth + 1;
		var emittedDefault = false;
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var ctorNames:Array<String> = [];
			var hasNullWildcard = false;
			var vi = 0;
			while (vi < c.values.length) {
				switch (ExprNorm.stripWrap(c.values[vi]).kind) {
					case EConst(ICNull) | ELocal(_):
						hasNullWildcard = true;
					case _:
						var cName = enumCtorNameForCase(en, c.values[vi]);
						if (cName != null) {
							ctorNames.push(cName);
						}
				}
				vi = vi + 1;
			}
			if (hasNullWildcard && !emittedDefault) {
				out.push(ind + "  default:");
				emittedDefault = true;
			} else if (hasNullWildcard) {
				ci = ci + 1;
				continue;
			}
			var splitOrArm = !hasNullWildcard && ctorNames.length > 1 && hasMultiCtorCaptures(c.body, en, ctorNames);
			if (splitOrArm) {
				var ki = 0;
				while (ki < ctorNames.length) {
					var activeCtor = ctorNames[ki];
					out.push(ind + '  case "' + activeCtor + '": {');
					var pushedNarrow = false;
					if (subjId >= 0) {
						narrowedVariants.push({id: subjId, variant: activeCtor});
						pushedNarrow = true;
					}
					var bodyLines = emitVariantArmBody(c.body, holder, activeCtor, en, indentLevel + 2);
					appendAll(out, bodyLines);
					if (!endsWithTerminator(c.body)) {
						out.push(ind + "    break;");
					}
					out.push(ind + "  }");
					if (pushedNarrow) {
						narrowedVariants.pop();
					}
					ki = ki + 1;
				}
				ci = ci + 1;
				continue;
			}
			if (!hasNullWildcard) {
				var vj = 0;
				while (vj < c.values.length) {
					var cName = enumCtorNameForCase(en, c.values[vj]);
					if (cName != null) {
						out.push(ind + '  case "' + cName + '":');
					} else {
						out.push(ind + "  case " + expr(c.values[vj]) + ":");
					}
					vj = vj + 1;
				}
			}
			var singleCtor = ctorNames.length == 1 ? ctorNames[0] : null;
			var pushedNarrow = false;
			if (subjId >= 0 && singleCtor != null) {
				narrowedVariants.push({id: subjId, variant: singleCtor});
				pushedNarrow = true;
			}
			var bodyLines = emitVariantArmBody(c.body, holder, singleCtor, en, indentLevel + 2);
			appendAll(out, bodyLines);
			if (!endsWithTerminator(c.body)) {
				out.push(ind + "    break;");
			}
			if (pushedNarrow) {
				narrowedVariants.pop();
			}
			ci = ci + 1;
		}
		if (defaultBody != null && !emittedDefault) {
			out.push(ind + "  default:");
			appendAll(out, stmtLines(defaultBody, indentLevel + 2));
			if (!endsWithTerminator(defaultBody)) {
				out.push(ind + "    break;");
			}
		}
		inSwitchDepth = inSwitchDepth - 1;
		out.push(ind + "}");
		return out;
	}

	static function isSwitchWildcardBinder(lv:IrVar, body:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(body).kind) {
			case EVar(bv, _): bv.id == lv.id;
			case EBlock(stmts) if (stmts.length > 0):
				switch (ExprNorm.stripWrap(stmts[0]).kind) {
					case EVar(bv, _): bv.id == lv.id;
					case _: false;
				}
			case _: false;
		};
	}

	static function hasMultiCtorCaptures(body:IrExpr, en:IrEnumDecl, ctorNames:Array<String>):Bool {
		var plan = PolicyQueries.variantArmPlan(body);
		var seenCtors:Array<String> = [];
		var pi = 0;
		while (pi < plan.length) {
			switch (plan[pi]) {
				case PayloadCapture(_, _, enumFullName, cName, _):
					if (enumFullName == en.fullName && ctorNames.indexOf(cName) >= 0 && seenCtors.indexOf(cName) < 0) {
						seenCtors.push(cName);
					}
				case OtherStatement(s, _, _):
					switch (ExprNorm.stripWrap(s).kind) {
						case EEnumParameter(_, enumFullName, cName, _):
							if (enumFullName == en.fullName && ctorNames.indexOf(cName) >= 0 && seenCtors.indexOf(cName) < 0) {
								seenCtors.push(cName);
							}
						case _:
					}
				case _:
			}
			pi = pi + 1;
		}
		return seenCtors.length > 1;
	}

	function emitVariantArmBody(
		body:IrExpr,
		holder:String,
		ctorName:Null<String>,
		en:Null<IrEnumDecl>,
		indentLevel:Int
	):Array<String> {
		var savedSubst = subst.copy();
		var plan = PolicyQueries.variantArmPlan(body);
		var out:Array<String> = [];
		var pi = 0;
		while (pi < plan.length) {
			switch (plan[pi]) {
				case PayloadCapture(v, subject, enumFullName, cName, index):
					if (en == null && TsType.isStdResultEnum(enumFullName)) {
						var prop = cName == "Ok" ? "value" : "error";
						setIntString(subst, v.id, holder + "." + prop);
					} else if (ctorName != null && cName == ctorName && (en == null || en.fullName == enumFullName)) {
						var fieldName = enumPayloadFieldName(en, cName, index);
						setIntString(subst, v.id, holder + "." + fieldName);
					} else if (ctorName != null && en != null && en.fullName == enumFullName) {
						var resolvedIndex = -1;
						var qi = 0;
						while (qi < plan.length) {
							switch (plan[qi]) {
								case PayloadCapture(qv, _, qEnum, qCtor, qIdx):
									if (qEnum == enumFullName && qCtor == ctorName && qv.name == v.name) {
										resolvedIndex = qIdx;
										break;
									}
								case _:
							}
							qi = qi + 1;
						}
						if (resolvedIndex < 0) {
							var srcOrdinal = 0;
							var si = 0;
							while (si < pi) {
								switch (plan[si]) {
									case PayloadCapture(_, _, sEnum, sCtor, _) if (sEnum == enumFullName && sCtor == cName):
										srcOrdinal = srcOrdinal + 1;
									case OtherStatement(ss, _, _):
										switch (ExprNorm.stripWrap(ss).kind) {
											case EEnumParameter(_, sEnum, sCtor, _) if (sEnum == enumFullName && sCtor == cName):
												srcOrdinal = srcOrdinal + 1;
											case _:
										}
									case _:
								}
								si = si + 1;
							}
							var actOrdinal = 0;
							var ai = 0;
							while (ai < plan.length) {
								var matchedActIdx = -1;
								switch (plan[ai]) {
									case PayloadCapture(_, _, aEnum, aCtor, aIdx) if (aEnum == enumFullName && aCtor == ctorName):
										matchedActIdx = aIdx;
									case OtherStatement(sa, _, _):
										switch (ExprNorm.stripWrap(sa).kind) {
											case EEnumParameter(_, aEnum, aCtor, aIdx) if (aEnum == enumFullName && aCtor == ctorName):
												matchedActIdx = aIdx;
											case _:
										}
									case _:
								}
								if (matchedActIdx >= 0) {
									if (actOrdinal == srcOrdinal) {
										resolvedIndex = matchedActIdx;
										break;
									}
									actOrdinal = actOrdinal + 1;
								}
								ai = ai + 1;
							}
						}
						if (resolvedIndex < 0) {
							resolvedIndex = index;
						}
						var fieldName = enumPayloadFieldName(en, ctorName, resolvedIndex);
						setIntString(subst, v.id, holder + "." + fieldName);
					} else if (en == null || en.fullName != enumFullName) {
						setIntString(subst, v.id, emitEnumParameter(subject, enumFullName, cName, index));
					} else if (ctorName == null) {
						var targetEnum = view.getEnum(enumFullName);
						var fieldName = enumPayloadFieldName(targetEnum, cName, index);
						var localCtor = imports.typeName(types.moduleOf(enumFullName), cName);
						if (targetEnum != null && targetEnum.typeParams.length > 0) {
							var typeArgs:Array<String> = [];
							var pi2 = 0;
							while (pi2 < targetEnum.typeParams.length) {
								typeArgs.push("any");
								pi2 = pi2 + 1;
							}
							localCtor = localCtor + "<" + typeArgs.join(", ") + ">";
						}
						var access = "(" + holder + " as " + localCtor + ")." + fieldName;
						var existing = getIntString(subst, v.id);
						if (existing != null && existing != access) {
							setIntString(subst, v.id, "(" + holder + '.kind === "' + cName + '" ? ' + access + " : " + existing + ")");
						} else {
							setIntString(subst, v.id, access);
						}
					}
				case ForwardOrDecl(v, init, _):
					appendAll(out, emitVarStmt(v, init, indentLevel));
				case PlainDecl(v, init):
					appendAll(out, emitVarStmt(v, init, indentLevel));
				case OtherStatement(s, _, _):
					var skipDeadParam = false;
					if (ctorName != null && en != null) {
						switch (ExprNorm.stripWrap(s).kind) {
							case EEnumParameter(_, enumFullName, _, _) if (enumFullName == en.fullName):
								skipDeadParam = true;
							case _:
						}
					}
					if (!skipDeadParam) {
						appendAll(out, stmtLines(s, indentLevel));
					}
				case MissingInit(s):
					appendAll(out, stmtLines(s, indentLevel));
			}
			pi = pi + 1;
		}
		restoreSubst(savedSubst);
		return out;
	}

	function restoreSubst(saved:Array<IntStringEntry>):Void {
		clearArray(subst);
		var i = 0;
		while (i < saved.length) {
			subst.push(saved[i]);
			i = i + 1;
		}
	}

	function emitTryStmt(body:IrExpr, catches:Array<IrCatch>, indentLevel:Int):Array<String> {
		var ind = indentStr(indentLevel);
		var out:Array<String> = [];
		out.push(ind + "try {");
		appendAll(out, stmtLines(body, indentLevel + 1));
		if (catches.length == 0) {
			out.push(ind + "} catch (_err) {");
			out.push(ind + "}");
			return out;
		}
		if (catches.length == 1) {
			var c = catches[0];
			var name = localName(c.local);
			out.push(ind + "} catch (" + name + ": unknown) {");
			var bodyLines = emitCatchBody(c, name, indentLevel + 1);
			appendAll(out, bodyLines);
			out.push(ind + "}");
			return out;
		}
		var errName = freshTemp("_err");
		out.push(ind + "} catch (" + errName + ": unknown) {");
		var i = 0;
		while (i < catches.length) {
			var c = catches[i];
			var cName = localName(c.local);
			var guard = catchTypeGuard(errName, c.local.ty);
			var head = i == 0 ? "if (" : "} else if (";
			out.push(ind + "  " + head + guard + ") {");
			out.push(ind + "    const " + cName + " = " + errName + " as " + types.of(c.local.ty) + ";");
			appendAll(out, stmtLines(c.body, indentLevel + 2));
			i = i + 1;
		}
		out.push(ind + "  } else {");
		out.push(ind + "    throw " + errName + ";");
		out.push(ind + "  }");
		out.push(ind + "}");
		return out;
	}

	function emitCatchBody(c:IrCatch, errName:String, indentLevel:Int):Array<String> {
		var ind = indentStr(indentLevel);
		var out:Array<String> = [];
		var catchTy = IrQueries.follow(c.local.ty, view.symtab);
		switch (catchTy) {
			case TClass(fullName, _) if (fullName == "haxe.Exception"):
				var bound = errName + "_ex";
				out.push(ind + "const " + bound + " = " + errName + " instanceof Error ? " + errName + " : new Error(String(" + errName + "));");
				var saved = subst.copy();
				setIntString(subst, c.local.id, bound);
				appendAll(out, stmtLines(c.body, indentLevel));
				restoreSubst(saved);
			case _:
				appendAll(out, stmtLines(c.body, indentLevel));
		}
		return out;
	}

	function catchTypeGuard(errName:String, ty:IrType):String {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass(fullName, _):
				if (fullName == "haxe.Exception") {
					errName + " instanceof Error";
				} else if (fullName == "String") {
					"typeof " + errName + ' === "string"';
				} else {
					var modName = types.moduleOf(fullName);
					var shortName = TsType.shortNameOf(fullName);
					errName + " instanceof " + imports.valueName(modName, shortName);
				}
			case TString:
				"typeof " + errName + ' === "string"';
			case TInt(_) | TFloat(_):
				"typeof " + errName + ' === "number"';
			case TBool:
				"typeof " + errName + ' === "boolean"';
			case _:
				"true";
		};
	}

	function emitAssignLhs(lhs:IrExpr):String {
		return switch (lhs.kind) {
			case EArray(target, index):
				expr(target) + "[" + expr(index) + "]";
			case _:
				expr(lhs);
		};
	}

	function emitAssignStmt(lhs:IrExpr, rhs:IrExpr):String {
		// Check for StringBuf mutated param call: `buf.add(...)` or `helper(buf, ...)`
		var unwrappedLhs = ExprNorm.stripWrap(lhs);
		var correctedEnumRhs = tryEmitCorrectedEnumCtor(lhs.ty, rhs);
		if (correctedEnumRhs != null) {
			return emitAssignLhs(unwrappedLhs) + " = " + correctedEnumRhs;
		}
		if (ExprNorm.isArrayType(lhs.ty, view.symtab)) {
			arraySlotDepth = arraySlotDepth + 1;
			var rhsText = expr(rhs);
			arraySlotDepth = arraySlotDepth - 1;
			return emitAssignLhs(unwrappedLhs) + " = " + rhsText;
		}
		var rhsText = maybeCaptureResult(rhs, expr(rhs), lhs.ty);
		rhsText = maybeAssertNonNull(rhs, rhsText, lhs.ty);
		rhsText = maybeBuildSortedMapVar(rhs, rhsText);
		return emitAssignLhs(unwrappedLhs) + " = " + rhsText;
	}

	function maybeBuildSortedMapVar(e:IrExpr, eText:String):String {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ELocal(v) if (sortedMapBuilderVarIds.indexOf(v.id) >= 0):
				eText + ".build()";
			case _:
				eText;
		};
	}

	function tryEmitCorrectedEnumCtor(expectedTy:IrType, rhs:IrExpr):Null<String> {
		var expectedEn = enumDeclOfType(expectedTy);
		if (expectedEn == null) {
			return null;
		}
		return switch (ExprNorm.stripWrap(rhs).kind) {
			case ECall(callee, args):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(target, ctorName, _):
						switch (ExprNorm.stripWrap(target).kind) {
							case ETypeExpr(wrongFullName) if (wrongFullName != expectedEn.fullName):
								var wrongEn = view.getEnum(wrongFullName);
								var wrongCtor = wrongEn != null ? findEnumCtor(wrongEn, ctorName) : null;
								var expCtor = findEnumCtor(expectedEn, ctorName);
								if (wrongCtor != null && expCtor != null && wrongCtor.args.length != args.length && expCtor.args.length == args.length) {
									emitEnumCtorCall(expectedEn, ctorName, args);
								} else {
									null;
								}
							case _:
								null;
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	function emitAssignOpStmt(op:IrBinOp, lhs:IrExpr, rhs:IrExpr):String {
		var lText = expr(lhs);
		var rText = expr(rhs);
		var isInt = isIntType(lhs.ty) && isIntType(rhs.ty);
		return switch (op) {
			case BODiv if (isInt):
				lText + " = ((" + lText + " / " + rText + ") | 0)";
			case BOAdd:
				isInt ? (lText + " = ((" + lText + " + " + rText + ") | 0)") : (lText + " += " + rText);
			case BOSub:
				isInt ? (lText + " = ((" + lText + " - " + rText + ") | 0)") : (lText + " -= " + rText);
			case BOMul:
				isInt ? (lText + " = Math.imul(" + lText + ", " + rText + ")") : (lText + " *= " + rText);
			case _:
				lText + " " + binOpToken(op) + "= " + rText;
		};
	}

	function endsWithTerminator(e:IrExpr):Bool {
		return switch (ExprNorm.stripMeta(e).kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue: true;
			case EBlock(stmts) if (stmts.length > 0): endsWithTerminator(stmts[stmts.length - 1]);
			case EIf(_, t, el) if (el != null): endsWithTerminator(t) && endsWithTerminator(el);
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Expression lowering
	// ------------------------------------------------------------------

	function expr(e:IrExpr):String {
		return switch (e.kind) {
			case EConst(c):
				emitConst(c);
			case ELocal(v):
				emitLocal(v);
			case EArray(target, index):
				emitArrayAccess(target, index, e.ty);
			case EBinOp(op, lhs, rhs):
				emitBinOp(op, lhs, rhs, e.ty);
			case EUnOp(op, isPostfix, operand):
				emitUnOp(op, isPostfix, operand);
			case EField(target, fieldName, isStatic):
				emitField(target, fieldName, isStatic, e.ty);
			case ETypeExpr(fullName):
				emitTypeExpr(fullName);
			case ECall(callee, args):
				emitCall(callee, args, e.ty);
			case ENew(classFullName, typeParams, args):
				emitNew(classFullName, typeParams, args);
			case EFunction(func):
				emitFunction(func);
			case EVar(v, init):
				// Expression-position var (rare; emit init or undefined).
				init != null ? expr(init) : "undefined";
			case EBlock(stmts):
				emitBlockExpr(stmts, e.ty);
			case EIf(cond, thenBranch, elseBranch):
				emitIfExpr(cond, thenBranch, elseBranch);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				emitIifeStmt(emitRangeForStmt(iterVar, startExpr, endExpr, body, 1));
			case EWhile(cond, body, isDoWhile):
				emitIifeStmt(emitWhileStmt(cond, body, isDoWhile, 1));
			case ESwitch(subject, cases, defaultBody, _):
				emitSwitchExpr(subject, cases, defaultBody, e.ty);
			case ETry(body, catches):
				emitTryExpr(body, catches, e.ty);
			case EReturn(value):
				value != null ? expr(value) : "undefined";
			case EBreak:
				"";
			case EContinue:
				"";
			case EThrow(value):
				"(() => { throw " + emitThrowValue(value) + "; })()";
			case ECast(inner, targetTy, castKind):
				emitCast(inner, targetTy, castKind);
			case EArrayDecl(elements):
				emitArrayDecl(elements, e.ty);
			case EObjectDecl(typeId, fields):
				emitObjectDecl(typeId, fields, e.ty);
			case EMeta(meta, inner):
				emitMeta(meta, inner, e.ty);
			case EEnumIndex(inner):
				emitEnumIndex(inner);
			case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
				emitEnumParameter(inner, enumFullName, ctorName, paramIndex);
		};
	}

	function emitConst(c:IrConst):String {
		return switch (c) {
			case ICInt(v): Std.string(v | 0);
			case ICFloat(s):
				switch (s) {
					case "least_nonzero": "Number.MIN_VALUE";
					case "pos_inf": "Infinity";
					case "neg_inf": "-Infinity";
					case "nan": "NaN";
					case "neg_zero": "-0";
					case "pos_zero": "0";
					case _: s;
				}
			case ICString(s): quoteString(s);
			case ICBool(b): b ? "true" : "false";
			case ICNull: "null";
			case ICThis: valueTypeReceiverId >= 0 ? valueTypeReceiverName : "this";
			case ICSuper: "super";
		};
	}

	function emitLocal(v:IrVar):String {
		var sub = getIntString(subst, v.id);
		if (sub != null) {
			return sub;
		}
		var bSub = getIntString(boundSubst, v.id);
		if (bSub != null) {
			return bSub;
		}
		return localName(v);
	}

	function emitArrayAccess(target:IrExpr, index:IrExpr, elemTy:IrType):String {
		var tText = expr(target);
		var iText = expr(index);
		if (isBytesType(target.ty)) {
			return tText + "[" + iText + "]!";
		}
		return tText + "[" + iText + "]!";
	}

	function emitBinOp(op:IrBinOp, lhs:IrExpr, rhs:IrExpr, resTy:IrType):String {
		switch (op) {
			case BOAssign:
				return emitAssignStmt(lhs, rhs);
			case BOAssignOp(innerOp):
				return emitAssignOpStmt(innerOp, lhs, rhs);
			case _:
		}
		var lText = expr(lhs);
		var rText = expr(rhs);
		var intMath = isIntType(lhs.ty) && isIntType(rhs.ty);
		var isAdd = switch (op) {
			case BOAdd: true;
			case _: false;
		};
		var strConcat = isAdd && (PolicyQueries.isStringSubject(lhs, view.symtab) || PolicyQueries.isStringSubject(rhs, view.symtab));
		if (strConcat) {
			var lStr = PolicyQueries.isStringSubject(lhs, view.symtab) ? lText : emitStdStringExpr(lhs);
			var rStr = PolicyQueries.isStringSubject(rhs, view.symtab) ? rText : emitStdStringExpr(rhs);
			return "(" + lStr + " + " + rStr + ")";
		}
		return switch (op) {
			case BOAdd:
				var la = maybeAssertNonNullNum(lhs, lText);
				var ra = maybeAssertNonNullNum(rhs, rText);
				intMath ? "((" + la + " + " + ra + ") | 0)" : "(" + la + " + " + ra + ")";
			case BOSub:
				var la = maybeAssertNonNullNum(lhs, lText);
				var ra = maybeAssertNonNullNum(rhs, rText);
				intMath ? "((" + la + " - " + ra + ") | 0)" : "(" + la + " - " + ra + ")";
			case BOMul:
				var la = maybeAssertNonNullNum(lhs, lText);
				var ra = maybeAssertNonNullNum(rhs, rText);
				intMath ? "Math.imul(" + la + ", " + ra + ")" : "(" + la + " * " + ra + ")";
			case BODiv:
				var la = maybeAssertNonNullNum(lhs, lText);
				var ra = maybeAssertNonNullNum(rhs, rText);
				isIntType(resTy) && intMath
					? "((" + la + " / " + ra + ") | 0)"
					: "(" + la + " / " + ra + ")";
			case BOMod:
				var la = maybeAssertNonNullNum(lhs, lText);
				var ra = maybeAssertNonNullNum(rhs, rText);
				intMath ? "((" + la + " % " + ra + ") | 0)" : "(" + la + " % " + ra + ")";
			case BOEq:
				emitEquality(lhs, rhs, lText, rText, true);
			case BONotEq:
				emitEquality(lhs, rhs, lText, rText, false);
			case BOLt:
				"(" + maybeAssertNonNullNum(lhs, lText) + " < " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOLtEq:
				"(" + maybeAssertNonNullNum(lhs, lText) + " <= " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOGt:
				"(" + maybeAssertNonNullNum(lhs, lText) + " > " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOGtEq:
				"(" + maybeAssertNonNullNum(lhs, lText) + " >= " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOAnd:
				"(" + maybeAssertNonNullNum(lhs, lText) + " & " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOOr:
				"(" + maybeAssertNonNullNum(lhs, lText) + " | " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOXor:
				"(" + maybeAssertNonNullNum(lhs, lText) + " ^ " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOBoolAnd:
				"(" + maybeAssertNonNullNum(lhs, lText) + " && " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOBoolOr:
				"(" + maybeAssertNonNullNum(lhs, lText) + " || " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOShl:
				"(" + maybeAssertNonNullNum(lhs, lText) + " << " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOShr:
				"(" + maybeAssertNonNullNum(lhs, lText) + " >> " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOUShr:
				"(" + maybeAssertNonNullNum(lhs, lText) + " >>> " + maybeAssertNonNullNum(rhs, rText) + ")";
			case BOInterval:
				lText + ".." + rText;
			case BOArrow:
				lText + " => " + rText;
			case _:
				lText + " = " + rText;
		};
	}

	static function hasEnumCtor(en:IrEnumDecl, name:String):Bool {
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function isNullableEqualityExpr(e:IrExpr):Bool {
		if (PolicyQueries.isNullableType(e.ty, view.symtab)) {
			return true;
		}
		var stripped = ExprNorm.stripWrap(e);
		return switch (stripped.kind) {
			case ELocal(v): nullableWidenedVarIds.indexOf(v.id) >= 0;
			case EIf(_, t, el) if (el != null && (ExprNorm.isNullExpr(t) || ExprNorm.isNullExpr(el))): true;
			case _: false;
		};
	}

	function emitEquality(lhs:IrExpr, rhs:IrExpr, lText:String, rText:String, eq:Bool):String {
		var op = eq ? " === " : " !== ";
		// Enum equality compares `.kind` for parameterless enums or reference/value.
		if (ExprNorm.isNullExpr(lhs) || ExprNorm.isNullExpr(rhs)) {
			return "(" + lText + op + rText + ")";
		}
		var lEn = enumDeclOfType(lhs.ty);
		var rEn = enumDeclOfType(rhs.ty);
		if (lEn != null && rEn == null) {
			switch (ExprNorm.stripWrap(rhs).kind) {
				case ETypeExpr(ctorName) if (ctorName.indexOf(".") < 0 && hasEnumCtor(lEn, ctorName)):
					var lNull = isNullableEqualityExpr(lhs);
					var rResolved = imports.valueName(types.moduleOf(lEn.fullName), lEn.name) + "." + ctorName;
					if (PolicyQueries.isParameterlessEnum(lEn)) {
						return "(" + lText + (lNull ? "?.kind" : ".kind") + op + rResolved + ".kind)";
					}
					return "(" + lText + op + rResolved + ")";
				case _:
			}
		}
		if (rEn != null && lEn == null) {
			switch (ExprNorm.stripWrap(lhs).kind) {
				case ETypeExpr(ctorName) if (ctorName.indexOf(".") < 0 && hasEnumCtor(rEn, ctorName)):
					var rNull = isNullableEqualityExpr(rhs);
					var lResolved = imports.valueName(types.moduleOf(rEn.fullName), rEn.name) + "." + ctorName;
					if (PolicyQueries.isParameterlessEnum(rEn)) {
						return "(" + lResolved + ".kind" + op + rText + (rNull ? "?.kind" : ".kind") + ")";
					}
					return "(" + lResolved + op + rText + ")";
				case _:
			}
		}
		if (lEn != null && rEn == null && isZeroArgEnumExpr(rhs, lEn)) {
			var lNull = isNullableEqualityExpr(lhs);
			var rNull = isNullableEqualityExpr(rhs);
			return "(" + lText + (lNull ? "?.kind" : ".kind") + op + rText + (rNull ? "?.kind" : ".kind") + ")";
		}
		if (rEn != null && lEn == null && isZeroArgEnumExpr(lhs, rEn)) {
			var lNull = isNullableEqualityExpr(lhs);
			var rNull = isNullableEqualityExpr(rhs);
			return "(" + lText + (lNull ? "?.kind" : ".kind") + op + rText + (rNull ? "?.kind" : ".kind") + ")";
		}
		if (lEn != null && rEn != null && lEn.fullName == rEn.fullName) {
			if (PolicyQueries.isParameterlessEnum(lEn) || isZeroArgEnumExpr(lhs, lEn) || isZeroArgEnumExpr(rhs, rEn)) {
				var lNull = isNullableEqualityExpr(lhs);
				var rNull = isNullableEqualityExpr(rhs);
				return "(" + lText + (lNull ? "?.kind" : ".kind") + op + rText + (rNull ? "?.kind" : ".kind") + ")";
			}
		}
		var rKind = zeroArgEnumLiteralKind(rText);
		if (rKind != null) {
			var lNull = isNullableEqualityExpr(lhs);
			return "(" + lText + (lNull ? "?.kind" : ".kind") + op + '"' + rKind + '")';
		}
		var lKind = zeroArgEnumLiteralKind(lText);
		if (lKind != null) {
			var rNull = isNullableEqualityExpr(rhs);
			return '("' + lKind + '"' + op + rText + (rNull ? "?.kind" : ".kind") + ")";
		}
		return "(" + lText + op + rText + ")";
	}

	function zeroArgEnumDeclOfExpr(e:IrExpr):Null<IrEnumDecl> {
		var u = ExprNorm.stripWrap(e);
		return switch (u.kind) {
			case EField(target, fieldName, true):
				switch (ExprNorm.stripWrap(target).kind) {
					case ETypeExpr(fullName):
						var en = view.getEnum(fullName);
						if (en != null) {
							var ctor = findEnumCtor(en, fieldName);
							ctor != null && ctor.args.length == 0 ? en : null;
						} else {
							null;
						}
					case _:
						null;
				}
			case EIf(_, thenBranch, elseBranch) if (elseBranch != null):
				var tEn = zeroArgEnumDeclOfExpr(thenBranch);
				var eEn = zeroArgEnumDeclOfExpr(elseBranch);
				tEn != null && eEn != null && tEn.fullName == eEn.fullName ? tEn : null;
			case _:
				null;
		};
	}

	function isZeroArgEnumExpr(e:IrExpr, en:IrEnumDecl):Bool {
		var u = ExprNorm.stripWrap(e);
		return switch (u.kind) {
			case EField(target, fieldName, true):
				switch (ExprNorm.stripWrap(target).kind) {
					case ETypeExpr(fullName) if (fullName == en.fullName):
						var ctor = findEnumCtor(en, fieldName);
						ctor != null && ctor.args.length == 0;
					case _:
						false;
				}
			case ETypeExpr(ctorName) if (ctorName.indexOf(".") < 0):
				var ctor = findEnumCtor(en, ctorName);
				ctor != null && ctor.args.length == 0;
			case EIf(_, thenBranch, elseBranch) if (elseBranch != null):
				isZeroArgEnumExpr(thenBranch, en) && isZeroArgEnumExpr(elseBranch, en);
			case ELocal(v):
				zeroArgEnumVarIds.indexOf(v.id) >= 0;
			case _:
				false;
		};
	}

	static function zeroArgEnumLiteralKind(text:String):Null<String> {
		var prefix = '{ kind: "';
		var suffix = '" as const }';
		if (StringTools.startsWith(text, prefix) && StringTools.endsWith(text, suffix)) {
			var inner = text.substr(prefix.length, text.length - prefix.length - suffix.length);
			if (inner.indexOf('"') < 0 && inner.indexOf(",") < 0) {
				return inner;
			}
		}
		return null;
	}

	function emitUnOp(op:IrUnOp, isPostfix:Bool, operand:IrExpr):String {
		var oText = expr(operand);
		return switch (op) {
			case UOIncrement:
				isPostfix ? "(" + oText + "++)" : "(++" + oText + ")";
			case UODecrement:
				isPostfix ? "(" + oText + "--)" : "(--" + oText + ")";
			case UONot:
				"(!" + oText + ")";
			case UONeg:
				var negArg = StringTools.startsWith(oText, "-") ? "(" + oText + ")" : oText;
				isIntType(operand.ty) ? "((-" + negArg + ") | 0)" : "(-" + negArg + ")";
			case UONegBits:
				"(~" + oText + ")";
			case UOSpread:
				"..." + oText;
		};
	}

	function emitTypeExpr(fullName:String):String {
		if (fullName == "Math" || fullName == "String" || fullName == "Std" || fullName == "Array") {
			return fullName;
		}
		if (fullName == "haxe.Exception") {
			return "Error";
		}
		if (fullName == "std.StringBuf" || fullName == "StringBuf") {
			return "Array";
		}
		if (fullName == "Test" || fullName == "std.Test") {
			imports.runtimeTest("Test");
			return "Test";
		}
		if (fullName == "SortedTable.compareStrings" || fullName == "runtime.SortedTable.compareStrings" || fullName == "std.SortedTable.compareStrings") {
			imports.runtime("compareSortedStrings");
			return "compareSortedStrings";
		}
		var modName = types.moduleOf(fullName);
		var shortName = TsType.shortNameOf(fullName);
		var cls = view.getClass(fullName);
		if (cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
			shortName = ExternBindings.referenceName(cls);
		}
		return imports.valueName(modName, shortName);
	}

	function emitField(target:IrExpr, fieldName:String, isStatic:Bool, fieldTy:IrType):String {
		var stripped = ExprNorm.stripWrap(target);
		if (isStatic) {
			switch (stripped.kind) {
				case ETypeExpr(fullName):
					// Math static constants
					if (fullName == "Math") {
						return switch (fieldName) {
							case "PI": "Math.PI";
							case "NaN": "Number.NaN";
							case "POSITIVE_INFINITY": "Infinity";
							case "NEGATIVE_INFINITY": "-Infinity";
							case _: "Math." + fieldName;
						};
					}
					// Enum constructor without arguments (e.g., Color.Red)
					var en = view.getEnum(fullName);
					if (en != null) {
						var modName = types.moduleOf(fullName);
						if (PolicyQueries.isParameterlessEnum(en)) {
							return imports.valueName(modName, en.name) + "." + fieldName;
						}
						return '{ kind: "' + fieldName + '" as const }';
					}
					// Marked top-level or extension statics
					var cls = view.getClass(fullName);
					if (cls != null) {
						var modName = types.moduleOf(fullName);
						var sf = findStaticFieldByName(cls, fieldName);
						if (sf != null && TsMarkedNames.isMarked(sf)) {
							var emitted = markedNames.emittedName(modName, cls.name, fieldName);
							return imports.functionRef(modName, emitted, sf.isPublic);
						}
						if (sf != null && IrView.hasMeta(sf.meta, ":dataTable")) {
							return fieldName;
						}
						var ownerName = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN) ? ExternBindings.referenceName(cls) : cls.name;
						var ownerLocal = imports.valueName(modName, ownerName);
						return ownerLocal + "." + fieldName;
					}
					// Value type static fields
					var absDecl = view.getAbstract(fullName);
					if (absDecl != null && TsType.isValueTypeAbstract(absDecl)) {
						var modName = types.moduleOf(fullName);
						return imports.valueName(modName, fieldName);
					}
					return emitTypeExpr(fullName) + "." + fieldName;
				case _:
			}
		}

		var tText = expr(target);
		// StringBuf length
		if (TsStringBufParams.isStringBufType(target.ty, view.symtab) && fieldName == "length") {
			return tText + '.join("").length';
		}
		// FPHelper high/low 32-bit field access
		switch (stripped.kind) {
			case ELocal(v) if (fpInt64HalvesIds.indexOf(v.id) >= 0 && (fieldName == "high" || fieldName == "low")):
				return tText + "." + fieldName;
			case _:
		}
		// haxe.Exception.message
		if (fieldName == "message" && isExceptionType(target.ty)) {
			return tText + ".message";
		}
		// Haxe String.code compile-time char code
		if (fieldName == "code" && PolicyQueries.isStringSubject(target, view.symtab)) {
			return tText + ".charCodeAt(0)";
		}
		if (isNullableLocalOrType(target)) {
			switch (stripped.kind) {
				case EConst(ICNull):
				case _: tText = "(" + tText + ")!";
			}
		}
		return tText + "." + fieldName;
	}

	function emitCall(callee:IrExpr, args:Array<IrExpr>, retTy:IrType):String {
		// 1. Check haxe.Int64 ops
		var i64Op = PolicyQueries.int64OpOf(callee, args);
		if (i64Op != null) {
			return emitInt64Op(i64Op);
		}

		var stripped = ExprNorm.stripWrap(callee);
		switch (stripped.kind) {
			case ETypeExpr(fullName) if (fullName == "trace" || fullName == "haxe.Log.trace"):
				return "console.log(" + emitArgs(args) + ")";
			case ETypeExpr(fullName) if (fullName == "Ok" && args.length == 1):
				return "{ ok: true, value: " + expr(args[0]) + " }";
			case ETypeExpr(fullName) if (fullName == "Err" && args.length == 1):
				return "{ ok: false, error: " + expr(args[0]) + " }";
			case ETypeExpr(fullName) if (fullName == "Test.fail" || fullName == "std.Test.fail"):
				var msgExpr = if (args.length == 0) {
					'"Test failed"';
				} else if (PolicyQueries.isNullableType(args[0].ty, view.symtab)) {
					"(" + expr(args[0]) + " === null ? \"Test failed\" : " + expr(args[0]) + ")";
				} else {
					expr(args[0]);
				};
				return "(() => { throw new Error(" + msgExpr + "); })()";
			case ETypeExpr(fullName) if (fullName == "Test.equalsFloat" || fullName == "std.Test.equalsFloat"):
				imports.runtimeTest("Test");
				return "Test.equalsFloat(" + emitArgs(args) + ")";
			case ETypeExpr(fullName) if (fullName == "Test.expectErr" || fullName == "std.Test.expectErr"):
				imports.runtimeTest("Test");
				if (args.length >= 1) {
					var resArg = args[0];
					var resTy = effectiveTypeOf(resArg);
					var resText = if (TsType.stdResultParams(resTy, view.symtab) != null) {
						maybeCaptureResult(resArg, expr(resArg), resTy);
					} else {
						imports.runtime("boringCapture");
						"boringCapture<unknown, unknown>(() => " + expr(resArg) + ")";
					};
					var parts:Array<String> = [resText];
					var ai = 1;
					while (ai < args.length) {
						parts.push(expr(args[ai]));
						ai = ai + 1;
					}
					return "Test.expectErr(" + parts.join(", ") + ")";
				}
				return "Test.expectErr(" + emitArgs(args) + ")";
			case ETypeExpr(fullName) if (fullName == "SortedTable.mapBuilder" || fullName == "runtime.SortedTable.mapBuilder" || fullName == "std.SortedTable.mapBuilder"):
				imports.runtime("SortedMapTableBuilder");
				var typeParams = "";
				switch (IrQueries.follow(retTy, view.symtab)) {
					case TClass(_, params) if (params.length == 2):
						typeParams = "<" + types.of(params[0]) + ", " + types.of(params[1]) + ">";
					case _:
						if (args.length > 0) {
							var argText = expr(args[0]);
							if (argText == "compareSortedStrings") {
								typeParams = "<string, number[]>";
							}
						}
				}
				var cmpText = args.length > 0 ? expr(args[0]) : "compareSortedKeys";
				if (args.length == 0) {
					imports.runtime("compareSortedKeys");
				}
				return "new SortedMapTableBuilder" + typeParams + "([], [], " + cmpText + ")";
			case ETypeExpr(fullName) if (StringTools.startsWith(fullName, "std.Fs.") || StringTools.startsWith(fullName, "Fs.")):
				var prefix = StringTools.startsWith(fullName, "std.Fs.") ? "std.Fs." : "Fs.";
				var fsRes = emitFsCall(fullName.substr(prefix.length), args, retTy);
				if (fsRes != null) {
					return fsRes;
				}
			case ETypeExpr(fullName) if (StringTools.startsWith(fullName, "std.Console.") || StringTools.startsWith(fullName, "Console.")):
				var prefix = StringTools.startsWith(fullName, "std.Console.") ? "std.Console." : "Console.";
				var conRes = emitConsoleCall(fullName.substr(prefix.length), args);
				if (conRes != null) {
					return conRes;
				}
			case ETypeExpr(fullName) if (StringTools.startsWith(fullName, "std.Process.") || StringTools.startsWith(fullName, "Process.")):
				var prefix = StringTools.startsWith(fullName, "std.Process.") ? "std.Process." : "Process.";
				var procRes = emitProcessCall(fullName.substr(prefix.length), args);
				if (procRes != null) {
					return procRes;
				}
			case ETypeExpr(fullName) if (StringTools.startsWith(fullName, "std.Env.") || StringTools.startsWith(fullName, "Env.")):
				var prefix = StringTools.startsWith(fullName, "std.Env.") ? "std.Env." : "Env.";
				var envRes = emitEnvCall(fullName.substr(prefix.length), args);
				if (envRes != null) {
					return envRes;
				}
			case ETypeExpr(fullName) if (StringTools.startsWith(fullName, "std.Path.") || StringTools.startsWith(fullName, "Path.")):
				var prefix = StringTools.startsWith(fullName, "std.Path.") ? "std.Path." : "Path.";
				var pathRes = emitPathCall(fullName.substr(prefix.length), args);
				if (pathRes != null) {
					return pathRes;
				}
			case ETypeExpr(fullName) if (StringTools.startsWith(fullName, "haxe.crypto.Sha256.") || StringTools.startsWith(fullName, "Sha256.")):
				var prefix = StringTools.startsWith(fullName, "haxe.crypto.Sha256.") ? "haxe.crypto.Sha256." : "Sha256.";
				var shaRes = emitSha256Call(fullName.substr(prefix.length), args);
				if (shaRes != null) {
					return shaRes;
				}
			case EField(target, methodName, isStatic):
				var targetIsType = switch (ExprNorm.stripWrap(target).kind) {
					case ETypeExpr(_): true;
					case _: false;
				};
				if (isStatic || targetIsType) {
					var staticResult = emitStaticCall(target, methodName, args, retTy);
					if (staticResult != null) {
						return staticResult;
					}
				} else {
					var instResult = emitInstanceCall(target, methodName, args, retTy);
					if (instResult != null) {
						return instResult;
					}
				}
			case EConst(ICSuper):
				return "super(" + emitArgs(args) + ")";
			case _:
		}
		var calleeStr = expr(callee);
		switch (stripped.kind) {
			case ELocal(v) if (nullableWidenedVarIds.indexOf(v.id) >= 0):
				calleeStr = "(" + calleeStr + ")!";
			case _:
		}
		return calleeStr + "(" + emitArgsForCallee(args, callee.ty) + ")";
	}

	function emitStaticCall(target:IrExpr, methodName:String, args:Array<IrExpr>, retTy:IrType):Null<String> {
		var fullName = switch (ExprNorm.stripWrap(target).kind) {
			case ETypeExpr(fn): fn;
			case _: return null;
		};

		// std.Result Ok/Err constructors
		if (TsType.isStdResultEnum(fullName)) {
			if (methodName == "Ok" && args.length == 1) {
				return "{ ok: true, value: " + expr(args[0]) + " }";
			}
			if (methodName == "Err" && args.length == 1) {
				return "{ ok: false, error: " + expr(args[0]) + " }";
			}
		}

		// std.Test / Test lowerings
		if (fullName == "std.Test" || fullName == "Test") {
			imports.runtimeTest("Test");
			if (methodName == "equalsFloat") {
				return "Test.equalsFloat(" + emitArgs(args) + ")";
			}
			if (methodName == "expectErr") {
				if (args.length >= 1) {
					var resArg = args[0];
					var resTy = effectiveTypeOf(resArg);
					var resText = if (TsType.stdResultParams(resTy, view.symtab) != null) {
						maybeCaptureResult(resArg, expr(resArg), resTy);
					} else {
						imports.runtime("boringCapture");
						"boringCapture<unknown, unknown>(() => " + expr(resArg) + ")";
					};
					var parts:Array<String> = [resText];
					var ai = 1;
					while (ai < args.length) {
						parts.push(expr(args[ai]));
						ai = ai + 1;
					}
					return "Test.expectErr(" + parts.join(", ") + ")";
				}
				return "Test.expectErr(" + emitArgs(args) + ")";
			}
		}

		// Type.enumConstructor / Type.allEnums
		if (fullName == "Type") {
			if (methodName == "enumConstructor" && args.length == 1) {
				return expr(args[0]) + ".kind";
			}
			if (methodName == "createEnum" && args.length == 2) {
				return "{ kind: " + expr(args[1]) + " }";
			}
			if (methodName == "allEnums" && args.length == 1) {
				switch (ExprNorm.stripWrap(args[0]).kind) {
					case ETypeExpr(enumFull):
						var en = view.getEnum(enumFull);
						if (en != null && PolicyQueries.isParameterlessEnum(en)) {
							var enumLocal = imports.valueName(types.moduleOf(enumFull), en.name);
							var items:Array<String> = [];
							var ci = 0;
							while (ci < en.ctors.length) {
								items.push(enumLocal + "." + en.ctors[ci].name);
								ci = ci + 1;
							}
							return "[" + items.join(", ") + "]";
						}
					case _:
				}
			}
		}

		// std.SortedMap.builder() / std.SortedSet.builder()
		if ((fullName == "std.SortedMap" || fullName == "SortedMap") && methodName == "builder" && args.length == 0) {
			imports.runtime("SortedMapTableBuilder");
			var typeParams = "";
			var keyTy:Null<IrType> = null;
			switch (retTy) {
				case TClass("std.SortedMapBuilder", params) if (params.length == 2):
					keyTy = params[0];
					typeParams = "<" + types.of(params[0]) + ", " + types.of(params[1]) + ">";
				case _:
			}
			var cmpExpr = sortedKeyComparatorExpr(keyTy);
			return "new SortedMapTableBuilder" + typeParams + "([], [], " + cmpExpr + ")";
		}
		if ((fullName == "std.SortedSet" || fullName == "SortedSet") && methodName == "builder" && args.length == 0) {
			imports.runtime("SortedSetTableBuilder");
			var typeParams = "";
			var keyTy:Null<IrType> = null;
			switch (retTy) {
				case TClass("std.SortedSetBuilder", params) if (params.length == 1):
					keyTy = params[0];
					typeParams = "<" + types.of(params[0]) + ">";
				case _:
			}
			var cmpExpr = sortedKeyComparatorExpr(keyTy);
			return "new SortedSetTableBuilder" + typeParams + "([], " + cmpExpr + ")";
		}

		// Math.*
		if (fullName == "Math") {
			return emitMathCall(methodName, args);
		}

		// Std.*
		if (fullName == "Std") {
			return emitStdCall(methodName, args);
		}

		// String.fromCharCode
		if (fullName == "String" && methodName == "fromCharCode" && args.length == 1) {
			var codeArg = expr(args[0]);
			return "String.fromCodePoint(" + maybeAssertNonNullNum(args[0], codeArg) + ")";
		}

		// StringTools.*
		if (fullName == "StringTools") {
			return emitStringToolsCall(methodName, args);
		}

		// std.UString.*
		if (fullName == "std.UString" || fullName == "UString") {
			return switch (methodName) {
				case "count" if (args.length == 1):
					"Array.from(" + expr(args[0]) + ").length";
				case "slice" if (args.length == 2):
					"Array.from(" + expr(args[0]) + ").slice(" + expr(args[1]) + ").join(\"\")";
				case "slice" if (args.length == 3):
					"Array.from(" + expr(args[0]) + ").slice(" + expr(args[1]) + ", " + expr(args[2]) + ").join(\"\")";
				case "at" if (args.length == 2):
					"(Array.from(" + expr(args[0]) + ")[" + expr(args[1]) + "]?.codePointAt(0) ?? -1)";
				case "fromCodePoint" if (args.length == 1):
					"String.fromCodePoint(" + expr(args[0]) + ")";
				case _:
					null;
			};
		}

		// haxe.io.Bytes statics
		if (fullName == "haxe.io.Bytes") {
			return emitBytesStaticCall(methodName, args);
		}

		// haxe.io.FPHelper statics
		if (fullName == "haxe.io.FPHelper") {
			return emitFpHelperCall(methodName, args);
		}

		// std.Fs statics
		if (fullName == "std.Fs" || fullName == "Fs") {
			return emitFsCall(methodName, args, retTy);
		}

		// std.Console statics
		if (fullName == "std.Console" || fullName == "Console") {
			return emitConsoleCall(methodName, args);
		}

		// haxe.Log.trace
		if (fullName == "haxe.Log" && methodName == "trace") {
			return "console.log(" + emitArgs(args) + ")";
		}

		// std.Process statics
		if (fullName == "std.Process" || fullName == "Process") {
			return emitProcessCall(methodName, args);
		}

		// std.Env statics
		if (fullName == "std.Env" || fullName == "Env") {
			return emitEnvCall(methodName, args);
		}

		// std.Path statics
		if (fullName == "std.Path" || fullName == "Path") {
			return emitPathCall(methodName, args);
		}

		// haxe.crypto.Sha256 statics
		if (fullName == "haxe.crypto.Sha256" || fullName == "Sha256") {
			return emitSha256Call(methodName, args);
		}

		// Enum constructor call with arguments: MyEnum.Ctor(a, b)
		var en = view.getEnum(fullName);
		if (en != null) {
			return emitEnumCtorCall(en, methodName, args);
		}

		// Marked top-level / extension functions
		var cls = view.getClass(fullName);
		if (cls != null) {
			var modName = types.moduleOf(fullName);
			var sf = findStaticFieldByName(cls, methodName);
			if (sf != null && TsMarkedNames.isMarked(sf)) {
				var emitted = markedNames.emittedName(modName, cls.name, methodName);
				var ref = imports.functionRef(modName, emitted, sf.isPublic);
				return ref + "(" + emitArgsForCallee(args, sf.ty) + ")";
			}
			var ownerName = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN) ? ExternBindings.referenceName(cls) : cls.name;
			var owner = imports.valueName(modName, ownerName);
			return owner + "." + methodName + "(" + (sf != null ? emitArgsForCallee(args, sf.ty) : emitArgs(args)) + ")";
		}

		// Value type static method
		var absDecl = view.getAbstract(fullName);
		if (absDecl != null && TsType.isValueTypeAbstract(absDecl)) {
			var modName = types.moduleOf(fullName);
			return imports.valueName(modName, methodName) + "(" + emitArgs(args) + ")";
		}

		return null;
	}

	function isERegType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass(fullName, _): fullName == "EReg";
			case _: false;
		};
	}

	function emitInstanceCall(target:IrExpr, methodName:String, args:Array<IrExpr>, retTy:IrType):Null<String> {
		var tText = expr(target);
		if (methodName == "set" && args.length == 2) {
			switch (ExprNorm.stripWrap(target).kind) {
				case ELocal(v) if (sortedMapBuilderVarIds.indexOf(v.id) >= 0):
					return tText + ".put(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case _:
			}
		}
		if (methodName == "put" && args.length == 2) {
			switch (ExprNorm.stripWrap(target).kind) {
				case ELocal(v) if (resultUnwrappedBuilderVarIds.indexOf(v.id) >= 0):
					return tText + ".put(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case _:
			}
		}

		// Getter-only property accessor call `x.get_prop()` -> `x.prop`
		if (args.length == 0 && StringTools.startsWith(methodName, "get_")) {
			var propName = methodName.substring(4);
			var wasNullable = false;
			var recvTy = IrQueries.follow(target.ty, view.symtab);
			switch (recvTy) {
				case TNull(inner):
					wasNullable = true;
					recvTy = IrQueries.follow(inner, view.symtab);
				case TAbstract(absFull, params, _) if ((absFull == "Null" || absFull == "StdTypes.Null") && params.length == 1):
					wasNullable = true;
					recvTy = IrQueries.follow(params[0], view.symtab);
				case _:
			}
			switch (recvTy) {
				case TClass(clsFull, _) | TInterface(clsFull, _):
					var clsDecl = view.getClass(clsFull);
					if (clsDecl != null) {
						var getterField:Null<IrField> = null;
						var gi = 0;
						while (gi < clsDecl.fields.length) {
							if (!clsDecl.fields[gi].isStatic && clsDecl.fields[gi].name == methodName) {
								getterField = clsDecl.fields[gi];
								break;
							}
							gi = gi + 1;
						}
						if (!wasNullable || (getterField != null && !getterField.isPublic)) {
							var fi = 0;
							while (fi < clsDecl.fields.length) {
								var fld = clsDecl.fields[fi];
								if (fld.name == propName && TsType.isGetterOnlyProperty(clsDecl, fld)) {
									return tText + "." + propName;
								}
								fi = fi + 1;
							}
						}
					}
				case _:
			}
		}

		// ASCII fold optimization: writeAscii("ABCD") -> writeU32(0x41424344)
		var folded = ExprNorm.asciiFoldWord(methodName, args);
		if (folded != null) {
			return ExprNorm.asciiFoldCallText(tText, folded);
		}

		// EReg instance methods (lowered to JS RegExp)
		if (isERegType(target.ty)) {
			return switch (methodName) {
				case "match" if (args.length == 1):
					tText + ".test(" + expr(args[0]) + ")";
				case "replace" if (args.length == 2):
					expr(args[0]) + ".replace(" + tText + ", " + expr(args[1]) + ")";
				case _:
					null;
			};
		}

		// StringBuf instance methods
		if (TsStringBufParams.isStringBufType(target.ty, view.symtab)) {
			return switch (methodName) {
				case "add" if (args.length == 1):
					tText + ".push(" + (PolicyQueries.isStringSubject(args[0], view.symtab) ? expr(args[0]) : emitStdStringExpr(args[0])) + ")";
				case "addChar" if (args.length == 1):
					tText + ".push(String.fromCodePoint(" + maybeAssertNonNullNum(args[0], expr(args[0])) + "))";
				case "toString" if (args.length == 0):
					tText + '.join("")';
				case "clear" if (args.length == 0):
					tText + ".length = 0";
				case _:
					null;
			};
		}

		// String instance methods
		if (PolicyQueries.isStringSubject(target, view.symtab)) {
			return switch (methodName) {
				case "charCodeAt" if (args.length == 1):
					imports.runtime("readUnit");
					"readUnit(" + tText + ", " + expr(args[0]) + ")";
				case "charAt" if (args.length == 1):
					tText + ".charAt(" + expr(args[0]) + ")";
				case "indexOf":
					args.length == 2
						? tText + ".indexOf(" + expr(args[0]) + ", " + expr(args[1]) + ")"
						: tText + ".indexOf(" + expr(args[0]) + ")";
				case "lastIndexOf":
					args.length == 2
						? tText + ".lastIndexOf(" + expr(args[0]) + ", " + expr(args[1]) + ")"
						: tText + ".lastIndexOf(" + expr(args[0]) + ")";
				case "substr":
					args.length == 2
						? tText + ".substr(" + expr(args[0]) + ", " + expr(args[1]) + ")"
						: tText + ".substr(" + expr(args[0]) + ")";
				case "substring":
					args.length == 2
						? tText + ".substring(" + expr(args[0]) + ", " + expr(args[1]) + ")"
						: tText + ".substring(" + expr(args[0]) + ")";
				case "split" if (args.length == 1):
					tText + ".split(" + expr(args[0]) + ")";
				case "toUpperCase" if (args.length == 0):
					tText + ".toUpperCase()";
				case "toLowerCase" if (args.length == 0):
					tText + ".toLowerCase()";
				case "toString" if (args.length == 0):
					tText;
				case _:
					null;
			};
		}

		// haxe.Exception.get_message() -> .message
		if (methodName == "get_message" && args.length == 0 && isExceptionType(target.ty)) {
			return tText + ".message";
		}

		// Array / ReadOnlyArray instance methods
		var targetTyNonNull = switch (IrQueries.follow(target.ty, view.symtab)) {
			case TNull(inner): inner;
			case other: other;
		};
		if (ExprNorm.isArrayType(targetTyNonNull, view.symtab) || ExprNorm.isReadOnlyArrayType(targetTyNonNull, view.symtab)) {
			return switch (methodName) {
				case "push" if (args.length == 1):
					var elemTy = switch (IrQueries.follow(targetTyNonNull, view.symtab)) {
						case TClass("Array", params) if (params.length == 1): params[0];
						case _: null;
					};
					var argText = switch (ExprNorm.stripWrap(args[0]).kind) {
						case EObjectDecl(tid, fields) if (elemTy != null):
							emitObjectDecl(tid, fields, elemTy);
						case _:
							var raw = expr(args[0]);
							if (elemTy != null) {
								raw = maybeCaptureResult(args[0], raw, elemTy);
								raw = maybeAssertNonNull(args[0], raw, elemTy);
							}
							raw;
					};
					tText + ".push(" + argText + ")";
				case "copy" if (args.length == 0):
					tText + ".slice()";
				case "resize" if (args.length == 1):
					tText + ".length = " + expr(args[0]);
				case "insert" if (args.length == 2):
					tText + ".splice(" + expr(args[0]) + ", 0, " + expr(args[1]) + ")";
				case "remove" if (args.length == 1):
					"((a, v) => { const i = a.indexOf(v); if (i < 0) return false; a.splice(i, 1); return true; })(" + tText + ", " + expr(args[0]) + ")";
				case "contains" if (args.length == 1):
					tText + ".includes(" + expr(args[0]) + ")";
				case "pop" if (args.length == 0):
					"(" + tText + ".pop() ?? null)";
				case _:
					null;
			};
		}

		// haxe.io.Bytes instance methods
		if (isBytesType(target.ty)) {
			return switch (methodName) {
				case "get" if (args.length == 1):
					tText + "[" + expr(args[0]) + "]!";
				case "set" if (args.length == 2):
					tText + "[" + expr(args[0]) + "] = " + expr(args[1]);
				case "sub" if (args.length == 2):
					tText + ".slice(" + expr(args[0]) + ", " + expr(args[0]) + " + " + expr(args[1]) + ")";
				case "blit" if (args.length == 4):
					tText + ".set(" + expr(args[1]) + ".subarray(" + expr(args[2]) + ", " + expr(args[2]) + " + " + expr(args[3]) + "), " + expr(args[0]) + ")";
				case "getString" if (args.length == 2):
					"new TextDecoder().decode(" + tText + ".subarray(" + expr(args[0]) + ", " + expr(args[0]) + " + " + expr(args[1]) + "))";
				case "toString" if (args.length == 0):
					"new TextDecoder().decode(" + tText + ")";
				case _:
					null;
			};
		}

		// std.HashMap instance methods (backed by JS Map)
		if (isHashMapType(target.ty)) {
			return emitHashMapMethod(tText, target.ty, methodName, args);
		}

		// std.SortedMap / SortedMapBuilder / SortedSet / SortedSetBuilder
		if (isSortedTableType(target.ty)) {
			return null;
		}

		return null;
	}

	function emitNew(classFullName:String, typeParams:Array<IrType>, args:Array<IrExpr>):String {
		if (classFullName == "std.StringBuf" || classFullName == "StringBuf") {
			return "[]";
		}
		if (classFullName == "Array") {
			return args.length == 0 ? "[]" : "new Array(" + emitArgs(args) + ")";
		}
		if (classFullName == "std.HashMap") {
			return "new Map()";
		}
		if (classFullName == "haxe.Exception") {
			return "new Error(" + emitArgs(args) + ")";
		}
		if (classFullName == "EReg") {
			return "new RegExp(" + emitArgs(args) + ")";
		}
		if (classFullName == "haxe.io.BytesBuffer") {
			imports.runtime("BytesBuffer");
			return "new BytesBuffer()";
		}
		if (classFullName == "std.SortedMapBuilder") {
			imports.runtime("SortedMapTableBuilder");
			return "new SortedMapTableBuilder(" + emitArgs(args) + ")";
		}
		if (classFullName == "std.SortedSetBuilder") {
			imports.runtime("SortedSetTableBuilder");
			return "new SortedSetTableBuilder(" + emitArgs(args) + ")";
		}
		var absDecl = view.getAbstract(classFullName);
		if (absDecl != null && TsType.isValueTypeAbstract(absDecl)) {
			var modName = types.moduleOf(classFullName);
			return imports.valueName(modName, "new" + absDecl.name) + "(" + emitArgs(args) + ")";
		}
		var modName = types.moduleOf(classFullName);
		var shortName = TsType.shortNameOf(classFullName);
		var localCtor = imports.valueName(modName, shortName);
		var paramText = "";
		if (typeParams.length > 0) {
			var parts:Array<String> = [];
			var i = 0;
			while (i < typeParams.length) {
				parts.push(types.of(typeParams[i]));
				i = i + 1;
			}
			paramText = "<" + parts.join(", ") + ">";
		}
		var clsDeclForNew = view.getClass(classFullName);
		var argsText = (clsDeclForNew != null && clsDeclForNew.ctor != null)
			? emitArgsForNew(args, clsDeclForNew.ctor.ty)
			: emitArgs(args);
		if (shouldRedirectNewToCreate(classFullName, args.length)) {
			return localCtor + ".create" + paramText + "(" + argsText + ")";
		}
		return "new " + localCtor + paramText + "(" + argsText + ")";
	}

	function requiredArgCountOfField(f:IrField):Int {
		return switch (f.ty) {
			case TFn(fnArgs, _):
				var i = fnArgs.length;
				while (i > 0 && fnArgs[i - 1].isOptional) {
					i = i - 1;
				}
				i;
			case _: -1;
		};
	}

	function shouldRedirectNewToCreate(classFullName:String, argCount:Int):Bool {
		var cls = view.getClass(classFullName);
		if (cls == null || cls.ctor == null) {
			return false;
		}
		var ctorReq = requiredArgCountOfField(cls.ctor);
		if (ctorReq < 0 || argCount >= ctorReq) {
			return false;
		}
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (sf.name == "create") {
				switch (sf.ty) {
					case TFn(cArgs, retTy):
						var createReq = cArgs.length;
						while (createReq > 0 && cArgs[createReq - 1].isOptional) {
							createReq = createReq - 1;
						}
						if (argCount >= createReq && argCount <= cArgs.length) {
							var res = TsType.stdResultParams(retTy, view.symtab);
							var okTy = res != null ? res.ok : retTy;
							return switch (IrQueries.follow(okTy, view.symtab)) {
								case TClass(retCls, _): retCls == classFullName;
								case _: false;
							};
						}
					case _:
				}
			}
			si = si + 1;
		}
		return false;
	}

	function emitFunction(func:IrFunc):String {
		var savedMutated = mutatedIds.copy();
		var savedScoped = scopedLocalNames.copy();
		var argParts:Array<String> = [];
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			assignScopedLocalName(a);
			argParts.push(localName(a) + ": " + types.of(a.ty));
			i = i + 1;
		}
		var retText = types.of(func.retTy);
		if (func.body == null) {
			restoreIntArray(mutatedIds, savedMutated);
			restoreSubstArray(scopedLocalNames, savedScoped);
			return "(" + argParts.join(", ") + "): " + retText + " => {}";
		}
		var savedFuncBody = currentFuncBody;
		prepareLocals(func.body);
		var savedResultOk = currentResultOk;
		var savedLambdaResultTy = currentLambdaResultTy;
		if (TsType.stdResultParams(func.retTy, view.symtab) != null) {
			currentResultOk = null;
			currentLambdaResultTy = func.retTy;
		} else {
			currentLambdaResultTy = null;
		}
		var bodyLines = blockLines(PolicyQueries.statementsOf(func.body), 1);
		currentResultOk = savedResultOk;
		currentLambdaResultTy = savedLambdaResultTy;
		currentFuncBody = savedFuncBody;
		restoreIntArray(mutatedIds, savedMutated);
		restoreSubstArray(scopedLocalNames, savedScoped);
		if (bodyLines.length == 0) {
			return "(" + argParts.join(", ") + "): " + retText + " => {}";
		}
		return "(" + argParts.join(", ") + "): " + retText + " => {\n" + bodyLines.join("\n") + "\n}";
	}

	function emitBlockExpr(stmts:Array<IrExpr>, resTy:IrType):String {
		if (stmts.length == 0) {
			return "undefined";
		}
		if (stmts.length == 1) {
			return expr(stmts[0]);
		}
		var out:Array<String> = [];
		var i = 0;
		while (i < stmts.length - 1) {
			appendAll(out, stmtLines(stmts[i], 1));
			i = i + 1;
		}
		var last = stmts[stmts.length - 1];
		switch (last.kind) {
			case EReturn(_) | EThrow(_):
				appendAll(out, stmtLines(last, 1));
			case _:
				out.push("  return " + maybeBuildSortedMapVar(last, expr(last)) + ";");
		}
		return "(() => {\n" + out.join("\n") + "\n})()";
	}

	function emitIfExpr(cond:IrExpr, thenBranch:IrExpr, elseBranch:Null<IrExpr>):String {
		var cText = expr(cond);
		var tText = expr(thenBranch);
		var eText = elseBranch != null ? expr(elseBranch) : "null";
		return "(" + cText + " ? " + tText + " : " + eText + ")";
	}

	function emitSwitchExpr(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		_resTy:IrType
	):String {
		var mappedCases:Array<IrSwitchCase> = [];
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			mappedCases.push({
				values: c.values,
				body: wrapTailReturn(c.body),
				span: c.span
			});
			ci = ci + 1;
		}
		var mappedDefault = defaultBody != null ? wrapTailReturn(defaultBody) : null;
		var savedLambdaResultTy = currentLambdaResultTy;
		currentLambdaResultTy = null;
		inSwitchExprDepth = inSwitchExprDepth + 1;
		var lines = emitSwitchStmt(subject, mappedCases, mappedDefault, 1);
		inSwitchExprDepth = inSwitchExprDepth - 1;
		currentLambdaResultTy = savedLambdaResultTy;
		return "(() => {\n" + lines.join("\n") + "\n})()";
	}

	function shouldHoistInit(e:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ESwitch(_, _, _, _): true;
			case EIf(_, _, _) | ETry(_, _) | EBlock(_):
				hasControlFlowEscape(e, false);
			case _:
				false;
		};
	}

	function hasControlFlowEscape(e:IrExpr, inLoop:Bool):Bool {
		var found = false;
		function walk(x:IrExpr, insideLoop:Bool):Void {
			if (found) {
				return;
			}
			switch (x.kind) {
				case EReturn(_):
					found = true;
				case EBreak | EContinue:
					if (!insideLoop) {
						found = true;
					}
				case EFunction(_):
					// nested function traps its own return/break/continue
				case EWhile(cond, body, _):
					walk(cond, insideLoop);
					walk(body, true);
				case ERangeFor(_, startExpr, endExpr, body):
					walk(startExpr, insideLoop);
					walk(endExpr, insideLoop);
					walk(body, true);
				case _:
					ExprNorm.iterChildren(x, function(ch) walk(ch, insideLoop));
			}
		}
		walk(e, inLoop);
		return found;
	}

	function tryEmitHoistedVarStmt(v:IrVar, init:IrExpr, indentLevel:Int):Null<Array<String>> {
		if (!shouldHoistInit(init)) {
			return null;
		}
		var ind = indentStr(indentLevel);
		var name = localName(v);
		var isUnknownVarTy = isVoidType(v.ty) || switch (v.ty) {
			case TError: true;
			case _: false;
		};
		var effectiveTy = isUnknownVarTy ? inferTailType(init) : v.ty;
		if (effectiveTy != null && isUnknownVarTy) {
			setIntType(hoistedVarTypes, v.id, effectiveTy);
		}
		var tyText = effectiveTy != null ? types.of(effectiveTy) : "any";
		var out:Array<String> = [];
		out.push(ind + "let " + name + "!: " + tyText + ";");
		var assigned = assignTailTo(v, init);
		appendAll(out, stmtLines(assigned, indentLevel));
		return out;
	}

	function effectiveTypeOf(e:IrExpr):IrType {
		if (!isVoidType(e.ty)) {
			return e.ty;
		}
		return switch (ExprNorm.stripWrap(e).kind) {
			case ELocal(v):
				var recorded = getIntType(hoistedVarTypes, v.id);
				recorded != null ? recorded : e.ty;
			case _:
				e.ty;
		};
	}

	static function isVoidOrError(t:Null<IrType>):Bool {
		if (t == null) {
			return true;
		}
		return switch (t) {
			case TVoid | TError: true;
			case _: false;
		};
	}

	function inferTailType(e:IrExpr):Null<IrType> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue:
				null;
			case EBlock(stmts):
				if (stmts.length == 0) null else inferTailType(stmts[stmts.length - 1]);
			case EIf(_, thenBranch, elseBranch):
				var t = inferTailType(thenBranch);
				if (!isVoidOrError(t)) t else (elseBranch != null ? inferTailType(elseBranch) : null);
			case ESwitch(_, cases, defaultBody, _):
				var ci = 0;
				while (ci < cases.length) {
					var ct = inferTailType(cases[ci].body);
					if (!isVoidOrError(ct)) {
						return ct;
					}
					ci = ci + 1;
				}
				defaultBody != null ? inferTailType(defaultBody) : null;
			case ETry(body, catches):
				var bt = inferTailType(body);
				if (!isVoidOrError(bt)) return bt;
				var ki = 0;
				while (ki < catches.length) {
					var kt = inferTailType(catches[ki].body);
					if (!isVoidOrError(kt)) {
						return kt;
					}
					ki = ki + 1;
				}
				null;
			case _:
				isVoidType(e.ty) ? null : e.ty;
		};
	}

	function tryEmitHoistedAssignStmt(lhs:IrExpr, rhs:IrExpr, indentLevel:Int):Null<Array<String>> {
		if (!shouldHoistInit(rhs)) {
			return null;
		}
		var unwrapped = ExprNorm.stripWrap(lhs);
		return switch (unwrapped.kind) {
			case ELocal(_) | EField(_, _):
				stmtLines(assignTailToExpr(unwrapped, rhs), indentLevel);
			case _:
				null;
		};
	}

	function assignTailTo(targetVar:IrVar, e:IrExpr):IrExpr {
		var lhs:IrExpr = {
			kind: ELocal(targetVar),
			ty: targetVar.ty,
			span: e.span,
			floatRole: FRNone,
			useMode: UMWrite
		};
		return assignTailToExpr(lhs, e);
	}

	function assignTailToExpr(targetLhs:IrExpr, e:IrExpr):IrExpr {
		return switch (e.kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue:
				e;
			case EBlock(stmts):
				if (stmts.length == 0) {
					e;
				} else {
					var copy:Array<IrExpr> = [];
					var i = 0;
					while (i < stmts.length - 1) {
						copy.push(stmts[i]);
						i = i + 1;
					}
					copy.push(assignTailToExpr(targetLhs, stmts[stmts.length - 1]));
					{
						kind: EBlock(copy),
						ty: TVoid,
						span: e.span,
						floatRole: e.floatRole,
						useMode: e.useMode
					};
				}
			case EIf(cond, thenBranch, elseBranch):
				{
					kind: EIf(cond, assignTailToExpr(targetLhs, thenBranch), elseBranch != null ? assignTailToExpr(targetLhs, elseBranch) : null),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				var newCases:Array<IrSwitchCase> = [];
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					newCases.push({
						values: c.values,
						body: assignTailToExpr(targetLhs, c.body),
						span: c.span
					});
					ci = ci + 1;
				}
				{
					kind: ESwitch(subject, newCases, defaultBody != null ? assignTailToExpr(targetLhs, defaultBody) : null, isExhaustive),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
			case ETry(body, catches):
				var newCatches:Array<IrCatch> = [];
				var ki = 0;
				while (ki < catches.length) {
					var k = catches[ki];
					newCatches.push({
						local: k.local,
						body: assignTailToExpr(targetLhs, k.body),
						span: k.span
					});
					ki = ki + 1;
				}
				{
					kind: ETry(assignTailToExpr(targetLhs, body), newCatches),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
			case EMeta(meta, inner):
				{
					kind: EMeta(meta, assignTailToExpr(targetLhs, inner)),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
			case _:
				{
					kind: EBinOp(BOAssign, targetLhs, e),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
		};
	}

	function emitTryExpr(body:IrExpr, catches:Array<IrCatch>, resTy:IrType):String {
		var isVal = !isVoidType(resTy);
		var mappedBody = isVal ? wrapTailReturn(body) : body;
		var mappedCatches:Array<IrCatch> = [];
		var ki = 0;
		while (ki < catches.length) {
			var k = catches[ki];
			mappedCatches.push({
				local: k.local,
				body: isVal ? wrapTailReturn(k.body) : k.body,
				span: k.span
			});
			ki = ki + 1;
		}
		var lines = emitTryStmt(mappedBody, mappedCatches, 1);
		return "(() => {\n" + lines.join("\n") + "\n})()";
	}

	function emitIifeStmt(lines:Array<String>):String {
		return "(() => {\n" + lines.join("\n") + "\n})()";
	}

	function isVoidType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TVoid: true;
			case _: false;
		};
	}

	function wrapTailReturn(e:IrExpr):IrExpr {
		return switch (e.kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue:
				e;
			case EBlock(stmts):
				if (stmts.length == 0) {
					e;
				} else {
					var copy:Array<IrExpr> = [];
					var i = 0;
					while (i < stmts.length - 1) {
						copy.push(stmts[i]);
						i = i + 1;
					}
					copy.push(wrapTailReturn(stmts[stmts.length - 1]));
					{
						kind: EBlock(copy),
						ty: TVoid,
						span: e.span,
						floatRole: e.floatRole,
						useMode: e.useMode
					};
				}
			case EIf(cond, thenBranch, elseBranch):
				{
					kind: EIf(cond, wrapTailReturn(thenBranch), elseBranch != null ? wrapTailReturn(elseBranch) : null),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				var newCases:Array<IrSwitchCase> = [];
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					newCases.push({
						values: c.values,
						body: wrapTailReturn(c.body),
						span: c.span
					});
					ci = ci + 1;
				}
				{
					kind: ESwitch(subject, newCases, defaultBody != null ? wrapTailReturn(defaultBody) : null, isExhaustive),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
			case ETry(body, catches):
				var newCatches:Array<IrCatch> = [];
				var ki = 0;
				while (ki < catches.length) {
					var k = catches[ki];
					newCatches.push({
						local: k.local,
						body: wrapTailReturn(k.body),
						span: k.span
					});
					ki = ki + 1;
				}
				{
					kind: ETry(wrapTailReturn(body), newCatches),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
			case EMeta(meta, inner):
				{
					kind: EMeta(meta, wrapTailReturn(inner)),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
			case _:
				{
					kind: EReturn(e),
					ty: TVoid,
					span: e.span,
					floatRole: e.floatRole,
					useMode: e.useMode
				};
		};
	}

	function emitCast(inner:IrExpr, targetTy:IrType, castKind:CastKind):String {
		var innerText = expr(inner);
		return switch (castKind) {
			case CKTransparent:
				innerText;
			case CKNumericConvert:
				if (isIntType(targetTy)) {
					"(" + innerText + " | 0)";
				} else {
					innerText;
				}
			case CKArrayBoundary:
				if (ExprNorm.isReadOnlyArrayType(targetTy, view.symtab)) {
					"Object.freeze(" + innerText + ")";
				} else {
					innerText;
				}
			case CKDowncast:
				var targetStr = types.of(targetTy);
				if (PolicyQueries.isNullableType(inner.ty, view.symtab)
					&& !PolicyQueries.isNullableType(targetTy, view.symtab)
					&& types.of(inner.ty) == targetStr + " | null") {
					"(" + innerText + ")!";
				} else {
					"(" + innerText + " as " + targetStr + ")";
				}
		};
	}

	function emitArrayDecl(elements:Array<IrExpr>, arrTy:IrType):String {
		if (elements.length == 1) {
			var only = ExprNorm.stripWrap(elements[0]);
			switch (only.kind) {
				case ERangeFor(iterVar, startExpr, endExpr, body):
					return emitArrayComprehension(iterVar, startExpr, endExpr, body, arrTy);
				case EWhile(cond, body, false):
					return emitWhileArrayComprehension([], cond, body, arrTy);
				case EBlock(stmts) if (stmts.length > 0):
					switch (ExprNorm.stripWrap(stmts[stmts.length - 1]).kind) {
						case EWhile(cond, body, false):
							var prefix:Array<IrExpr> = [];
							var pi = 0;
							while (pi < stmts.length - 1) {
								prefix.push(stmts[pi]);
								pi = pi + 1;
							}
							return emitWhileArrayComprehension(prefix, cond, body, arrTy);
						case _:
					}
				case _:
			}
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < elements.length) {
			parts.push(expr(elements[i]));
			i = i + 1;
		}
		var lit = "[" + parts.join(", ") + "]";
		if (decodeBoundary && ExprNorm.isReadOnlyArrayType(arrTy, view.symtab)) {
			return "Object.freeze(" + lit + ")";
		}
		return lit;
	}

	function emitArrayComprehension(iterVar:IrVar, startExpr:IrExpr, endExpr:IrExpr, body:IrExpr, arrTy:IrType):String {
		var arrName = freshTemp("_comp");
		var elemTy:Null<IrType> = switch (IrQueries.follow(arrTy, view.symtab)) {
			case TClass("Array", params) | TClass("std.ReadOnlyArray", params) | TClass("ReadOnlyArray", params) if (params.length == 1):
				params[0];
			case TAbstract("std.ReadOnlyArray", params, _) | TAbstract("ReadOnlyArray", params, _) if (params.length == 1):
				params[0];
			case _: null;
		};
		var declTy = elemTy != null ? types.of(TClass("Array", [elemTy])) : "unknown[]";
		var lines:Array<String> = ["(() => {", "  const " + arrName + ": " + declTy + " = [];"];
		var iName = localName(iterVar);
		var startText = expr(startExpr);
		var boundExpr = ExprNorm.stripWrap(endExpr);
		var boundIsSimple = switch (boundExpr.kind) {
			case EConst(ICInt(_)) | ELocal(_): true;
			case _: false;
		};
		if (boundIsSimple) {
			lines.push("  for (let " + iName + " = " + startText + "; " + iName + " < " + expr(boundExpr) + "; " + iName + " += 1) {");
		} else {
			var boundName = freshTemp("_end");
			lines.push("  for (let " + iName + " = " + startText + ", " + boundName + " = " + expr(boundExpr) + "; " + iName + " < " + boundName + "; " + iName + " += 1) {");
		}
		appendAll(lines, emitArrayCompBody(arrName, body, 2));
		lines.push("  }");
		lines.push("  return " + (decodeBoundary && ExprNorm.isReadOnlyArrayType(arrTy, view.symtab) ? "Object.freeze(" + arrName + ")" : arrName) + ";");
		lines.push("})()");
		return lines.join("\n");
	}

	function emitWhileArrayComprehension(prefixStmts:Array<IrExpr>, cond:IrExpr, body:IrExpr, arrTy:IrType):String {
		var arrName = freshTemp("_comp");
		var elemTy:Null<IrType> = switch (IrQueries.follow(arrTy, view.symtab)) {
			case TClass("Array", params) | TClass("std.ReadOnlyArray", params) | TClass("ReadOnlyArray", params) if (params.length == 1):
				params[0];
			case TAbstract("std.ReadOnlyArray", params, _) | TAbstract("ReadOnlyArray", params, _) if (params.length == 1):
				params[0];
			case _: null;
		};
		var declTy = elemTy != null ? types.of(TClass("Array", [elemTy])) : "unknown[]";
		var lines:Array<String> = ["(() => {", "  const " + arrName + ": " + declTy + " = [];"];
		var pi = 0;
		while (pi < prefixStmts.length) {
			appendAll(lines, stmtLines(prefixStmts[pi], 1));
			pi = pi + 1;
		}
		lines.push("  while (" + expr(cond) + ") {");
		appendAll(lines, emitArrayCompBody(arrName, body, 2));
		lines.push("  }");
		lines.push("  return " + (decodeBoundary && ExprNorm.isReadOnlyArrayType(arrTy, view.symtab) ? "Object.freeze(" + arrName + ")" : arrName) + ";");
		lines.push("})()");
		return lines.join("\n");
	}

	function emitArrayCompBody(arrName:String, body:IrExpr, indentLevel:Int):Array<String> {
		var ind = indentStr(indentLevel);
		var node = ExprNorm.stripWrap(body);
		return switch (node.kind) {
			case EIf(cond, thenBranch, elseBranch):
				var out:Array<String> = [ind + "if (" + expr(cond) + ") {"];
				appendAll(out, emitArrayCompBody(arrName, thenBranch, indentLevel + 1));
				if (elseBranch != null) {
					out.push(ind + "} else {");
					appendAll(out, emitArrayCompBody(arrName, elseBranch, indentLevel + 1));
				}
				out.push(ind + "}");
				out;
			case EBlock(stmts) if (stmts.length > 0):
				var out:Array<String> = [];
				var i = 0;
				while (i < stmts.length - 1) {
					appendAll(out, stmtLines(stmts[i], indentLevel));
					i = i + 1;
				}
				appendAll(out, emitArrayCompBody(arrName, stmts[stmts.length - 1], indentLevel));
				out;
			case ERangeFor(iv, se, ee, b):
				var out:Array<String> = [];
				var iName = localName(iv);
				var boundExpr = ExprNorm.stripWrap(ee);
				var boundIsSimple = switch (boundExpr.kind) {
					case EConst(ICInt(_)) | ELocal(_): true;
					case _: false;
				};
				if (boundIsSimple) {
					out.push(ind + "for (let " + iName + " = " + expr(se) + "; " + iName + " < " + expr(boundExpr) + "; " + iName + " += 1) {");
				} else {
					var bn = freshTemp("_end");
					out.push(ind + "for (let " + iName + " = " + expr(se) + ", " + bn + " = " + expr(boundExpr) + "; " + iName + " < " + bn + "; " + iName + " += 1) {");
				}
				appendAll(out, emitArrayCompBody(arrName, b, indentLevel + 1));
				out.push(ind + "}");
				out;
			case EWhile(cond, wBody, false):
				var out:Array<String> = [ind + "while (" + expr(cond) + ") {"];
				appendAll(out, emitArrayCompBody(arrName, wBody, indentLevel + 1));
				out.push(ind + "}");
				out;
			case _:
				[ind + arrName + ".push(" + expr(node) + ");"];
		};
	}

	function emitObjectDecl(_typeId:Int, fields:Array<IrObjectField>, resTy:IrType):String {
		if (fields.length == 0) {
			return "{}";
		}
		var expectedFields = switch (IrQueries.follow(resTy, view.symtab)) {
			case TAnon(_, ef): ef;
			case _: null;
		};
		var parts:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var valText = expr(f.expr);
			if (expectedFields != null) {
				var ei = 0;
				while (ei < expectedFields.length) {
					if (expectedFields[ei].name == f.name) {
						valText = maybeAssertNonNull(f.expr, valText, expectedFields[ei].ty);
						break;
					}
					ei = ei + 1;
				}
			}
			parts.push(f.name + ": " + valText);
			i = i + 1;
		}
		return "{ " + parts.join(", ") + " }";
	}

	function emitMeta(meta:IrMetaEntry, inner:IrExpr, resTy:IrType):String {
		if (meta.name == ":foldedReal" && meta.params.length > 0) {
			return switch (meta.params[0]) {
				case "least_nonzero": "Number.MIN_VALUE";
				case "pos_inf": "Infinity";
				case "neg_inf": "-Infinity";
				case "nan": "NaN";
				case "neg_zero": "-0";
				case "pos_zero": "0";
				case other: other;
			};
		}
		if (meta.name == ":enumValueQuery") {
			return expr(inner);
		}
		if (meta.name == ":mapInit") {
			return expr(inner);
		}
		return expr(inner);
	}

	function emitEnumIndex(inner:IrExpr):String {
		switch (ExprNorm.stripWrap(inner).kind) {
			case EConst(ICInt(idx)):
				return Std.string(idx);
			case _:
		}
		var en = enumDeclOfType(inner.ty);
		var subjText = expr(inner);
		if (TsType.stdResultParams(effectiveTypeOf(inner), view.symtab) != null) {
			return "(" + subjText + ".ok ? 0 : 1)";
		}
		if (en == null) {
			return "0";
		}
		var ctors = PolicyQueries.sortedEnumCtors(en);
		var kindAccess = isNullableLocalOrType(inner) ? "?.kind" : ".kind";
		var out = "0";
		var i = ctors.length - 1;
		while (i >= 0) {
			out = "(" + subjText + kindAccess + ' === "' + ctors[i].name + '" ? ' + Std.string(ctors[i].index) + " : " + out + ")";
			i = i - 1;
		}
		return out;
	}

	function emitEnumParameter(inner:IrExpr, enumFullName:String, ctorName:String, paramIndex:Int):String {
		var subjText = expr(inner);
		if (TsType.isStdResultEnum(enumFullName)) {
			var prop = ctorName == "Ok" ? "value" : "error";
			var okFlag = ctorName == "Ok" ? "true" : "false";
			var rp = TsType.stdResultParams(effectiveTypeOf(inner), view.symtab);
			var payloadTy = rp != null ? types.of(ctorName == "Ok" ? rp.ok : rp.err) : "unknown";
			return "(" + subjText + " as { readonly ok: " + okFlag + "; readonly " + prop + ": " + payloadTy + " })." + prop;
		}
		var en = view.getEnum(enumFullName);
		var fieldName = enumPayloadFieldName(en, ctorName, paramIndex);
		var localCtor = imports.typeName(types.moduleOf(enumFullName), ctorName);
		if (en != null && en.typeParams.length > 0) {
			var typeArgs:Array<String> = [];
			switch (IrQueries.follow(inner.ty, view.symtab)) {
				case TEnum(_, params) if (params.length == en.typeParams.length):
					var pi = 0;
					while (pi < params.length) {
						typeArgs.push(types.of(params[pi]));
						pi = pi + 1;
					}
				case _:
					var pi = 0;
					while (pi < en.typeParams.length) {
						typeArgs.push("any");
						pi = pi + 1;
					}
			}
			localCtor = localCtor + "<" + typeArgs.join(", ") + ">";
		}
		return "(" + subjText + " as " + localCtor + ")." + fieldName;
	}

	function emitEnumCtorCall(en:IrEnumDecl, ctorName:String, args:Array<IrExpr>):String {
		var ctor = findEnumCtor(en, ctorName);
		if (ctor == null || ctor.args.length == 0) {
			if (PolicyQueries.isParameterlessEnum(en)) {
				return imports.valueName(types.moduleOf(en.fullName), en.name) + "." + ctorName;
			}
			return '{ kind: "' + ctorName + '" as const }';
		}
		var parts:Array<String> = ['kind: "' + ctorName + '" as const'];
		var i = 0;
		while (i < args.length && i < ctor.args.length) {
			parts.push(TsDecl.escapeEnumFieldName(ctor.args[i].name) + ": " + maybeAssertNonNull(args[i], expr(args[i]), ctor.args[i].ty));
			i = i + 1;
		}
		return "{ " + parts.join(", ") + " }";
	}

	// ------------------------------------------------------------------
	// Stdlib & runtime lowering
	// ------------------------------------------------------------------

	function emitMathCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "round" if (args.length == 1):
				"Math.floor(" + expr(args[0]) + " + 0.5)";
			case "fround" if (args.length == 1):
				"Math.floor(" + expr(args[0]) + " + 0.5)";
			case "floor" if (args.length == 1):
				"(Math.floor(" + expr(args[0]) + ") | 0)";
			case "ceil" if (args.length == 1):
				"(Math.ceil(" + expr(args[0]) + ") | 0)";
			case "ffloor" if (args.length == 1):
				"Math.floor(" + expr(args[0]) + ")";
			case "fceil" if (args.length == 1):
				"Math.ceil(" + expr(args[0]) + ")";
			case "isNaN" if (args.length == 1):
				"Number.isNaN(" + expr(args[0]) + ")";
			case "isFinite" if (args.length == 1):
				"Number.isFinite(" + expr(args[0]) + ")";
			case "abs" | "sqrt" | "sin" | "cos" | "tan" | "asin" | "acos" | "atan" | "atan2"
				| "exp" | "log" | "pow" | "min" | "max" | "random":
				"Math." + methodName + "(" + emitArgs(args) + ")";
			case _:
				null;
		};
	}

	function emitStdCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "int" if (args.length == 1):
				"(" + expr(args[0]) + " | 0)";
			case "string" if (args.length == 1):
				emitStdStringExpr(args[0]);
			case "parseInt" if (args.length == 1):
				"((s) => { const n = Number.parseInt(s, 0); return Number.isNaN(n) ? null : (n | 0); })(" + expr(args[0]) + ")";
			case "parseFloat" if (args.length == 1):
				"Number.parseFloat(" + expr(args[0]) + ")";
			case "isOfType" if (args.length == 2):
				emitIsOfType(args[0], args[1]);
			case _:
				null;
		};
	}

	function emitIsOfType(valExpr:IrExpr, typeExpr:IrExpr):String {
		var vText = expr(valExpr);
		return switch (ExprNorm.stripWrap(typeExpr).kind) {
			case ETypeExpr("Int") | ETypeExpr("Float"):
				"(typeof " + vText + ' === "number")';
			case ETypeExpr("Bool"):
				"(typeof " + vText + ' === "boolean")';
			case ETypeExpr("String"):
				"(typeof " + vText + ' === "string")';
			case ETypeExpr("Array"):
				"Array.isArray(" + vText + ")";
			case ETypeExpr("haxe.Exception"):
				"(" + vText + " instanceof Error)";
			case ETypeExpr(fullName):
				var modName = types.moduleOf(fullName);
				var shortName = TsType.shortNameOf(fullName);
				"(" + vText + " instanceof " + imports.valueName(modName, shortName) + ")";
			case _:
				"(" + vText + " instanceof " + expr(typeExpr) + ")";
		};
	}

	function isExceptionMessageExpr(arg:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(arg).kind) {
			case EField(target, "message", false):
				isExceptionType(target.ty);
			case ECall(callee, args) if (args.length == 0):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(target, "get_message", false):
						isExceptionType(target.ty);
					case _:
						false;
				}
			case _:
				false;
		};
	}

	function emitStdStringExpr(arg:IrExpr):String {
		var text = expr(arg);
		var effectiveTy = arg.ty;
		if (isExceptionMessageExpr(arg)) {
			effectiveTy = TString;
		}
		var inferredEnumTy = enumTypeOfFieldLiteral(ExprNorm.stripWrap(arg), true);
		if (inferredEnumTy != null) {
			switch (PolicyQueries.stdStringCategory(effectiveTy, view.symtab)) {
				case IsParameterlessEnum(_) | IsPayloadEnum(_):
				case _:
					effectiveTy = inferredEnumTy;
			}
		}
		var followedEff = IrQueries.follow(effectiveTy, view.symtab);
		var cat = PolicyQueries.stdStringCategory(effectiveTy, view.symtab);
		var skipStdStringValidation = false;
		if (cat == IsUnsupported) {
			switch (followedEff) {
				case TClass("std.ReadOnlyArray", params) if (params.length == 1):
					cat = IsReadOnlyArray(effectiveTy);
					skipStdStringValidation = true;
				case TAbstract(_, _, underlying) if (ExprNorm.isPrimitiveValueType(underlying, view.symtab)):
					effectiveTy = underlying;
					cat = PolicyQueries.stdStringCategory(effectiveTy, view.symtab);
				case TError:
					skipStdStringValidation = true;
				case _:
			}
		}
		switch (cat) {
			case IsNull:
				skipStdStringValidation = true;
			case IsArray(elem):
				switch (IrQueries.follow(elem, view.symtab)) {
					case TNull(_) | TAbstract("Null", _, _) | TAbstract("StdTypes.Null", _, _):
						skipStdStringValidation = true;
					case _:
				}
			case IsReadOnlyArray(_):
				skipStdStringValidation = true;
			case IsTypeParameter:
				skipStdStringValidation = true;
			case _:
		}
		if (!skipStdStringValidation) {
			ExprNorm.validateStdStringType(effectiveTy, view.symtab, ctx, arg.span, false);
		}
		return switch (cat) {
			case IsString:
				text;
			case IsFloat:
				imports.runtime("formatFloatRuntime");
				"formatFloatRuntime(" + text + ")";
			case IsInt | IsBool:
				"String(" + text + ")";
			case IsNull:
				"(" + text + ' === null ? "null" : String(' + text + "))";
			case IsInstanceToString:
				text + ".toString()";
			case IsParameterlessEnum(en):
				var narrowed = narrowedVariantFor(arg);
				if (narrowed != null) {
					quoteString(narrowed);
				} else {
					text + ".kind";
				}
			case IsPayloadEnum(en):
				emitPayloadEnumToString(text, en, narrowedVariantFor(arg));
			case IsArray(elem):
				switch (PolicyQueries.stdStringCategory(elem, view.symtab)) {
					case IsPayloadEnum(en):
						'("[" + ' + text + ".map(x => " + emitPayloadEnumToString("x", en, null) + ').join(", ") + "]")';
					case _:
						'("[" + ' + text + '.map(x => String(x)).join(", ") + "]")';
				}
			case IsReadOnlyArray(underlying):
				var elemTy:Null<IrType> = switch (IrQueries.follow(effectiveTy, view.symtab)) {
					case TClass("std.ReadOnlyArray", params) if (params.length == 1): params[0];
					case TAbstract(_, params, _) if (params.length == 1): params[0];
					case _:
						switch (IrQueries.follow(underlying, view.symtab)) {
							case TClass(_, params) if (params.length == 1): params[0];
							case _: null;
						}
				};
				var payloadEn = elemTy != null ? switch (PolicyQueries.stdStringCategory(elemTy, view.symtab)) {
					case IsPayloadEnum(en): en;
					case _: null;
				} : null;
				if (payloadEn != null) {
					'("[" + ' + text + ".map(x => " + emitPayloadEnumToString("x", payloadEn, null) + ').join(", ") + "]")';
				} else {
					'("[" + ' + text + '.map(x => String(x)).join(", ") + "]")';
				}
			case IsSortedSet(_) | IsSortedMap(_, _) | IsHashMap(_, _):
				"String(" + text + ")";
			case IsRecordLike | IsTypeParameter | IsUnsupported:
				"String(" + text + ")";
		};
	}

	function emitPayloadEnumToString(text:String, en:IrEnumDecl, narrowed:Null<String>):String {
		var ctors = PolicyQueries.sortedEnumCtors(en);
		if (narrowed == null && StringTools.startsWith(text, '{ kind: "')) {
			var qEnd = text.indexOf('"', 9);
			if (qEnd > 9) {
				narrowed = text.substr(9, qEnd - 9);
			}
		}
		if (narrowed != null) {
			var ctor = findEnumCtor(en, narrowed);
			if (ctor != null) {
				return formatCtorToString(text, ctor);
			}
		}
		if (en.typeParams.length == 0) {
			var enumRef = imports.typeName(types.moduleOf(en.fullName), TsType.shortNameOf(en.fullName));
			var holder = freshTemp("_e");
			var cases:Array<String> = [];
			var i = 0;
			while (i < ctors.length) {
				var c = ctors[i];
				cases.push('case "' + c.name + '": return ' + formatCtorToString(holder, c) + ";");
				i = i + 1;
			}
			return "((" + holder + ": " + enumRef + "): string => { switch (" + holder + ".kind) { " + cases.join(" ") + " } })(" + text + ")";
		}
		var out = '""';
		var i = ctors.length - 1;
		while (i >= 0) {
			var c = ctors[i];
			out = "(" + text + '.kind === "' + c.name + '" ? ' + formatCtorToString(text, c) + " : " + out + ")";
			i = i - 1;
		}
		return out;
	}

	function formatCtorToString(text:String, c:IrEnumCtor):String {
		if (c.args.length == 0) {
			return quoteString(c.name);
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < c.args.length) {
			parts.push("String(" + text + "." + TsDecl.escapeEnumFieldName(c.args[i].name) + ")");
			i = i + 1;
		}
		return "(" + quoteString(c.name + "(") + " + " + parts.join(' + ", " + ') + ' + ")")';
	}

	function emitStringToolsCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "startsWith" if (args.length == 2):
				maybeAssertNonNull(args[0], expr(args[0]), TString) + ".startsWith(" + expr(args[1]) + ")";
			case "endsWith" if (args.length == 2):
				maybeAssertNonNull(args[0], expr(args[0]), TString) + ".endsWith(" + expr(args[1]) + ")";
			case "contains" if (args.length == 2):
				"(" + maybeAssertNonNull(args[0], expr(args[0]), TString) + ".includes(" + expr(args[1]) + "))";
			case "trim" if (args.length == 1):
				maybeAssertNonNull(args[0], expr(args[0]), TString) + ".trim()";
			case "ltrim" if (args.length == 1):
				maybeAssertNonNull(args[0], expr(args[0]), TString) + ".trimStart()";
			case "rtrim" if (args.length == 1):
				maybeAssertNonNull(args[0], expr(args[0]), TString) + ".trimEnd()";
			case "replace" if (args.length == 3):
				maybeAssertNonNull(args[0], expr(args[0]), TString) + ".replaceAll(" + expr(args[1]) + ", " + expr(args[2]) + ")";
			case "hex" if (args.length == 1 || args.length == 2):
				if (ExprNorm.isNegativeIntLiteral(args[0]) || (args.length == 2 && ExprNorm.isNegativeIntLiteral(args[1]))) {
					ctx.error(ExprNorm.STRINGTOOLS_HEX_NEGATIVE, args[0].span);
				}
				imports.value("runtime.StringTools", "hex");
				var hexArg0 = maybeAssertNonNullNum(args[0], expr(args[0]));
				args.length == 2
					? "hex(" + hexArg0 + ", " + expr(args[1]) + ")"
					: "hex(" + hexArg0 + ")";
			case "lpad" if (args.length == 3):
				imports.value("runtime.StringTools", "lpad");
				"lpad(" + emitArgs(args) + ")";
			case "rpad" if (args.length == 3):
				imports.value("runtime.StringTools", "rpad");
				"rpad(" + emitArgs(args) + ")";
			case "fastCodeAt" if (args.length == 2):
				expr(args[0]) + ".charCodeAt(" + expr(args[1]) + ")";
			case "isSpace" if (args.length == 2):
				imports.value("runtime.StringTools", "isSpace");
				"isSpace(" + emitArgs(args) + ")";
			case _:
				null;
		};
	}

	function emitBytesStaticCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "alloc" if (args.length == 1):
				"new Uint8Array(" + expr(args[0]) + ")";
			case "ofString" if (args.length == 1):
				"new TextEncoder().encode(" + expr(args[0]) + ")";
			case "ofData" if (args.length == 1):
				expr(args[0]);
			case _:
				null;
		};
	}

	function emitFpHelperCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "doubleToI64" if (args.length == 1):
				imports.runtime("doubleToI64");
				"doubleToI64(" + expr(args[0]) + ")";
			case "i64ToDouble" if (args.length == 2):
				imports.runtime("i64ToDouble");
				"i64ToDouble(" + expr(args[0]) + ", " + expr(args[1]) + ")";
			case "floatToI32" if (args.length == 1):
				imports.runtime("floatToI32");
				"floatToI32(" + expr(args[0]) + ")";
			case "i32ToFloat" if (args.length == 1):
				imports.runtime("i32ToFloat");
				"i32ToFloat(" + expr(args[0]) + ")";
			case _:
				null;
		};
	}

	function emitInt64Op(op:Int64Op):String {
		return switch (op) {
			case Make(high, low):
				"((BigInt(" + expr(high) + " >>> 0) << 32n) | BigInt(" + expr(low) + " >>> 0))";
			case OfInt(value):
				"BigInt(" + expr(value) + " | 0)";
			case GetHigh(value):
				var vStrip = ExprNorm.stripWrap(value);
				var isHalves = switch (vStrip.kind) {
					case ELocal(v): fpInt64HalvesIds.indexOf(v.id) >= 0;
					case _: false;
				};
				isHalves ? expr(value) + ".high" : "Number(BigInt.asIntN(32, (" + expr(value) + ") >> 32n))";
			case GetLow(value):
				var vStrip = ExprNorm.stripWrap(value);
				var isHalves = switch (vStrip.kind) {
					case ELocal(v): fpInt64HalvesIds.indexOf(v.id) >= 0;
					case _: false;
				};
				isHalves ? expr(value) + ".low" : "Number(BigInt.asIntN(32, " + expr(value) + "))";
			case Complement(value):
				"BigInt.asIntN(64, ~(" + expr(value) + "))";
			case Add(l, r):
				"BigInt.asIntN(64, (" + expr(l) + ") + (" + expr(r) + "))";
			case Sub(l, r):
				"BigInt.asIntN(64, (" + expr(l) + ") - (" + expr(r) + "))";
			case Mul(l, r):
				"BigInt.asIntN(64, (" + expr(l) + ") * (" + expr(r) + "))";
			case MulInt(l, r):
				"BigInt.asIntN(64, (" + expr(l) + ") * BigInt(" + expr(r) + "))";
			case And(l, r):
				"((" + expr(l) + ") & (" + expr(r) + "))";
			case Or(l, r):
				"((" + expr(l) + ") | (" + expr(r) + "))";
			case Xor(l, r):
				"((" + expr(l) + ") ^ (" + expr(r) + "))";
			case Shl(l, r):
				"BigInt.asIntN(64, (" + expr(l) + ") << BigInt(" + expr(r) + " & 63))";
			case Shr(l, r):
				"BigInt.asIntN(64, (" + expr(l) + ") >> BigInt(" + expr(r) + " & 63))";
			case Ushr(l, r):
				"BigInt.asIntN(64, BigInt.asUintN(64, " + expr(l) + ") >> BigInt(" + expr(r) + " & 63))";
			case Eq(l, r):
				"((" + expr(l) + ") === (" + expr(r) + "))";
			case Neq(l, r):
				"((" + expr(l) + ") !== (" + expr(r) + "))";
			case Lt(l, r):
				"((" + expr(l) + ") < (" + expr(r) + "))";
			case Gt(l, r):
				"((" + expr(l) + ") > (" + expr(r) + "))";
			case Lte(l, r):
				"((" + expr(l) + ") <= (" + expr(r) + "))";
			case Gte(l, r):
				"((" + expr(l) + ") >= (" + expr(r) + "))";
		};
	}

	function isStdResultType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TEnum(fullName, _): TsType.isStdResultEnum(fullName);
			case _: false;
		};
	}

	function fsResultHelper(member:String, op:String, body:String, params:String, okType:String):String {
		imports.runtime("BoringResult");
		var fsErrTy = imports.typeName("std.FsError", "FsError");
		var src = "function fs" + member.charAt(0).toUpperCase() + member.substring(1)
			+ "(" + params + "): BoringResult<" + okType + ", " + fsErrTy + "> { try { " + body + " } catch (e) { "
			+ "const detail = String(e); const code = (e as { code?: string } | null)?.code; "
			+ 'if (code === "ENOENT") return { ok: false, error: { kind: "NotFound", operation: "' + op + '", path: p, nativeDetail: detail } }; '
			+ 'if (code === "ENOTDIR") return { ok: false, error: { kind: "NotDirectory", operation: "' + op + '", path: p, nativeDetail: detail } }; '
			+ 'if (code === "EACCES" || code === "EPERM") return { ok: false, error: { kind: "PermissionDenied", operation: "' + op + '", path: p, nativeDetail: detail } }; '
			+ 'if (code === "EEXIST") return { ok: false, error: { kind: "AlreadyExists", operation: "' + op + '", path: p, nativeDetail: detail } }; '
			+ 'if (code === "EINVAL" || code === "ENAMETOOLONG") return { ok: false, error: { kind: "InvalidInput", operation: "' + op + '", path: p, nativeDetail: detail } }; '
			+ 'if (code === "EISDIR") return { ok: false, error: { kind: "IsDirectory", operation: "' + op + '", path: p, nativeDetail: detail } }; '
			+ 'return { ok: false, error: { kind: "Other", operation: "' + op + '", path: p, nativeDetail: detail } }; } }';
		return imports.fsHelper(member, src);
	}

	function emitFsCall(methodName:String, args:Array<IrExpr>, retTy:IrType):Null<String> {
		var wantsResult = isStdResultType(retTy);
		return switch (methodName) {
			case "readBytes" if (args.length == 1):
				var helper = imports.fsHelper("readBytes", 'function fsReadBytes(p: string): Uint8Array { return new Uint8Array(fs.readFileSync(p)); }');
				helper + "(" + expr(args[0]) + ")";
			case "readText" if (args.length == 1 && wantsResult):
				var helper = fsResultHelper("readTextResult", "readText", 'return { ok: true, value: fs.readFileSync(p, "utf8") };', "p: string", "string");
				helper + "(" + expr(args[0]) + ")";
			case "readText" if (args.length == 1):
				var helper = imports.fsHelper("readText", 'function fsReadText(p: string): string { return fs.readFileSync(p, "utf8"); }');
				helper + "(" + expr(args[0]) + ")";
			case "writeBytes" if (args.length == 2):
				var helper = imports.fsHelper("writeBytes", "function fsWriteBytes(p: string, b: Uint8Array): void { fs.writeFileSync(p, b); }");
				helper + "(" + expr(args[0]) + ", " + expr(args[1]) + ")";
			case "writeText" if (args.length == 2 && wantsResult):
				var helper = fsResultHelper("writeTextResult", "writeText", 'fs.writeFileSync(p, s, "utf8"); return { ok: true, value: true };', "p: string, s: string", "boolean");
				helper + "(" + expr(args[0]) + ", " + expr(args[1]) + ")";
			case "writeText" if (args.length == 2):
				var helper = imports.fsHelper("writeText", 'function fsWriteText(p: string, s: string): void { fs.writeFileSync(p, s, "utf8"); }');
				helper + "(" + expr(args[0]) + ", " + expr(args[1]) + ")";
			case "appendText" if (args.length == 2):
				var helper = fsResultHelper("appendTextResult", "appendText", 'fs.appendFileSync(p, s, "utf8"); return { ok: true, value: true };', "p: string, s: string", "boolean");
				helper + "(" + expr(args[0]) + ", " + expr(args[1]) + ")";
			case "exists" if (args.length == 1):
				var helper = imports.fsHelper("exists", "function fsExists(p: string): boolean { return fs.existsSync(p); }");
				helper + "(" + expr(args[0]) + ")";
			case "createDirectory" if (args.length == 1):
				var helper = imports.fsHelper("createDirectory", "function fsCreateDirectory(p: string): void { fs.mkdirSync(p, { recursive: true }); }");
				helper + "(" + expr(args[0]) + ")";
			case "makeDirs" if (args.length == 1):
				var helper = fsResultHelper("makeDirsResult", "makeDirs", "fs.mkdirSync(p, { recursive: true }); return { ok: true, value: true };", "p: string", "boolean");
				helper + "(" + expr(args[0]) + ")";
			case "readDirectory" if (args.length == 1):
				var helper = imports.fsHelper("readDirectory", "function fsReadDirectory(p: string): string[] { return fs.readdirSync(p).sort(); }");
				helper + "(" + expr(args[0]) + ")";
			case "readDir" if (args.length == 1):
				var helper = fsResultHelper("readDirResult", "readDir", "return { ok: true, value: fs.readdirSync(p).sort() };", "p: string", "string[]");
				helper + "(" + expr(args[0]) + ")";
			case "isDirectory" if (args.length == 1):
				var helper = imports.fsHelper("isDirectory", "function fsIsDirectory(p: string): boolean { try { return fs.statSync(p).isDirectory(); } catch { return false; } }");
				helper + "(" + expr(args[0]) + ")";
			case "deleteFile" if (args.length == 1 && wantsResult):
				var helper = fsResultHelper("deleteFileResult", "deleteFile", "fs.unlinkSync(p); return { ok: true, value: true };", "p: string", "boolean");
				helper + "(" + expr(args[0]) + ")";
			case "deleteFile" if (args.length == 1):
				var helper = imports.fsHelper("deleteFile", "function fsDeleteFile(p: string): void { fs.unlinkSync(p); }");
				helper + "(" + expr(args[0]) + ")";
			case "deleteTree" if (args.length == 1):
				var helper = fsResultHelper("deleteTreeResult", "deleteTree", 'if (!fs.lstatSync(p).isDirectory()) { throw Object.assign(new Error("ENOTDIR: not a directory, " + p), { code: "ENOTDIR" }); } fs.rmSync(p, { recursive: true, force: true }); return { ok: true, value: true };', "p: string", "boolean");
				helper + "(" + expr(args[0]) + ")";
			case "rename" if (args.length == 2):
				var helper = fsResultHelper("renameResult", "rename", "fs.renameSync(p, d); return { ok: true, value: true };", "p: string, d: string", "boolean");
				helper + "(" + expr(args[0]) + ", " + expr(args[1]) + ")";
			case _:
				null;
		};
	}

	function emitConsoleCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "log" if (args.length == 1):
				"console.log(" + expr(args[0]) + ")";
			case "error" if (args.length == 1):
				"console.error(" + expr(args[0]) + ")";
			case "println" if (args.length == 1):
				"console.log(" + expr(args[0]) + ")";
			case "print" if (args.length == 1):
				"process.stdout.write(" + expr(args[0]) + ")";
			case "eprintln" if (args.length == 1):
				"console.error(" + expr(args[0]) + ")";
			case _:
				null;
		};
	}

	function emitPathCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "dirname" if (args.length == 1):
				var helper = imports.pathHelper("dirname", 'function pathDirname(p: string): string { return p === "" ? "." : path.posix.dirname(p.replaceAll("\\\\", "/")); }');
				helper + "(" + expr(args[0]) + ")";
			case "join" if (args.length == 2):
				var helper = imports.pathHelper("join", 'function pathJoin(a: string, b: string): string { const nb = b.replaceAll("\\\\", "/"); if (a === "" || nb.startsWith("/")) return path.posix.normalize(nb); return path.posix.normalize(a.replaceAll("\\\\", "/") + "/" + nb); }');
				helper + "(" + expr(args[0]) + ", " + expr(args[1]) + ")";
			case "normalize" if (args.length == 1):
				var helper = imports.pathHelper("normalize", 'function pathNormalize(p: string): string { return path.posix.normalize(p.replaceAll("\\\\", "/")); }');
				helper + "(" + expr(args[0]) + ")";
			case _:
				null;
		};
	}

	function emitSha256Call(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "make" if (args.length == 1):
				imports.runtime("boringSha256");
				"boringSha256(" + expr(args[0]) + ")";
			case _:
				null;
		};
	}

	function emitProcessCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "args" if (args.length == 0):
				"process.argv.slice(2)";
			case "exit" if (args.length == 1):
				"process.exit(" + expr(args[0]) + ")";
			case "cwd" if (args.length == 0):
				"process.cwd()";
			case "platform" if (args.length == 0):
				'(process.platform === "win32" ? "windows" : process.platform)';
			case "run" if (args.length == 4):
				var helper = imports.childProcessHelper(
					"run",
					'function processRun(command: string, args: string[], cwd: string, extra: Array<{ name: string; value: string }>): { code: number; stdout: string; stderr: string } { const env: Record<string, string | undefined> = { ...process.env }; for (const entry of extra) { env[entry.name] = entry.value; } const res = spawnSync(command, args, { cwd, env, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 }); if (res.error) { return { code: -1, stdout: "", stderr: String(res.error) }; } return { code: res.status ?? -1, stdout: res.stdout ?? "", stderr: res.stderr ?? "" }; }'
				);
				helper + "(" + expr(args[0]) + ", " + expr(args[1]) + ", " + expr(args[2]) + ", " + expr(args[3]) + ")";
			case _:
				null;
		};
	}

	function emitEnvCall(methodName:String, args:Array<IrExpr>):Null<String> {
		return switch (methodName) {
			case "get" if (args.length == 1):
				"(process.env[" + expr(args[0]) + "] ?? null)";
			case "set" if (args.length == 2):
				"(process.env[" + expr(args[0]) + "] = " + expr(args[1]) + ")";
			case "remove" if (args.length == 1):
				"delete process.env[" + expr(args[0]) + "]";
			case _:
				null;
		};
	}

	function emitHashMapMethod(tText:String, mapTy:IrType, methodName:String, args:Array<IrExpr>):Null<String> {
		var needsDictKey = hashMapNeedsDictKey(mapTy);
		function wrapKey(k:IrExpr):String {
			if (!needsDictKey) {
				return expr(k);
			}
			imports.runtime("dictKey");
			return "dictKey(" + expr(k) + ")";
		}
		return switch (methodName) {
			case "get" if (args.length == 1):
				"(" + tText + ".get(" + wrapKey(args[0]) + ") ?? null)";
			case "set" if (args.length == 2):
				tText + ".set(" + wrapKey(args[0]) + ", " + expr(args[1]) + ")";
			case "exists" | "has" if (args.length == 1):
				tText + ".has(" + wrapKey(args[0]) + ")";
			case "remove" if (args.length == 1):
				tText + ".delete(" + wrapKey(args[0]) + ")";
			case "size" if (args.length == 0):
				tText + ".size";
			case "clear" if (args.length == 0):
				tText + ".clear()";
			case _:
				null;
		};
	}

	function hashMapNeedsDictKey(mapTy:IrType):Bool {
		return switch (IrQueries.follow(mapTy, view.symtab)) {
			case TClass("std.HashMap", params) if (params.length == 2):
				switch (IrQueries.follow(params[0], view.symtab)) {
					case TInt(_) | TFloat(_) | TBool | TString: false;
					case TClass("String", _): false;
					case _: true;
				}
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Small helpers
	// ------------------------------------------------------------------

	function isNullableLocalOrType(e:IrExpr):Bool {
		if (PolicyQueries.isNullableType(e.ty, view.symtab)) {
			return true;
		}
		return switch (ExprNorm.stripWrap(e).kind) {
			case ELocal(v): PolicyQueries.isNullableType(v.ty, view.symtab) || nullableWidenedVarIds.indexOf(v.id) >= 0;
			case _: false;
		};
	}

	function isDataTableRef(e:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EField(target, fieldName, true):
				switch (ExprNorm.stripWrap(target).kind) {
					case ETypeExpr(fullName):
						var cls = view.getClass(fullName);
						if (cls == null) {
							return false;
						}
						var sf = findStaticFieldByName(cls, fieldName);
						sf != null && IrView.hasMeta(sf.meta, ":dataTable");
					case _: false;
				}
			case _: false;
		};
	}

	function calleeReturnIsNullable(e:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ECall(callee, _):
				switch (IrQueries.follow(callee.ty, view.symtab)) {
					case TFn(_, ret) if (PolicyQueries.isNullableType(ret, view.symtab)):
						return true;
					case _:
				}
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(target, fieldName, isStatic):
						var clsName = switch (ExprNorm.stripWrap(target).kind) {
							case ETypeExpr(n) if (isStatic): n;
							case _:
								switch (IrQueries.follow(target.ty, view.symtab)) {
									case TClass(n, _): n;
									case TNull(TClass(n, _)): n;
									case _: null;
								}
						};
						if (clsName != null) {
							if ((clsName == "runtime.SortedMapTable" || clsName == "SortedMapTable") && fieldName == "get") {
								return true;
							}
							var cls = view.getClass(clsName);
							if (cls != null) {
								var list = isStatic ? cls.statics : cls.fields;
								var i = 0;
								while (i < list.length) {
									if (list[i].name == fieldName) {
										return switch (IrQueries.follow(list[i].ty, view.symtab)) {
											case TFn(_, ret): PolicyQueries.isNullableType(ret, view.symtab);
											case _: false;
										};
									}
									i = i + 1;
								}
							}
						}
						false;
					case _: false;
				}
			case _: false;
		};
	}

	function maybeAssertNonNull(e:IrExpr, text:String, expectedTy:IrType):String {
		var u = ExprNorm.stripWrap(e);
		var isNullable = PolicyQueries.isNullableType(e.ty, view.symtab)
			|| calleeReturnIsNullable(u)
			|| switch (u.kind) {
				case ELocal(v): PolicyQueries.isNullableType(v.ty, view.symtab) || nullableWidenedVarIds.indexOf(v.id) >= 0;
				case _: false;
			};
		if (!PolicyQueries.isNullableType(expectedTy, view.symtab) && isNullable) {
			return switch (u.kind) {
				case EConst(ICNull): text;
				case _: "(" + text + ")!";
			};
		}
		return text;
	}

	function maybeAssertNonNullNum(e:IrExpr, text:String):String {
		if (PolicyQueries.isNullableType(e.ty, view.symtab)) {
			return switch (ExprNorm.stripWrap(e).kind) {
				case EConst(ICNull): text;
				case _: "(" + text + ")!";
			};
		}
		if (StringTools.startsWith(text, "readUnit(") && !StringTools.endsWith(text, "!")) {
			return "(" + text + ")!";
		}
		return text;
	}

	function arrayElemTypeOf(ty:IrType):Null<IrType> {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass("Array", params) if (params.length == 1): params[0];
			case TAbstract("haxe.ds.ReadOnlyArray" | "ReadOnlyArray", params, _) if (params.length == 1): params[0];
			case TNull(inner): arrayElemTypeOf(inner);
			case _: null;
		};
	}

	function emitArgsForNew(args:Array<IrExpr>, calleeTy:IrType):String {
		var fnArgs = switch (IrQueries.follow(calleeTy, view.symtab)) {
			case TFn(a, _): a;
			case _: null;
		};
		if (fnArgs == null) {
			return emitArgs(args);
		}
		var aligned = alignOptionalArgs(args, fnArgs);
		if (aligned == null) {
			return emitArgsForCallee(args, calleeTy);
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < aligned.length) {
			var argExpr = aligned[i];
			if (argExpr == null) {
				parts.push("null");
			} else {
				var t = expr(argExpr);
				if (i < fnArgs.length) {
					var elemTy = arrayElemTypeOf(fnArgs[i].ty);
					if (elemTy != null && !PolicyQueries.isNullableType(elemTy, view.symtab)) {
						switch (ExprNorm.stripWrap(argExpr).kind) {
							case EArrayDecl(elems) if (elems.length > 0):
								var eParts:Array<String> = [];
								var ei = 0;
								while (ei < elems.length) {
									var et = expr(elems[ei]);
									eParts.push(maybeAssertNonNull(elems[ei], et, elemTy));
									ei = ei + 1;
								}
								t = "[" + eParts.join(", ") + "]";
							case _:
						}
					}
					t = maybeCaptureResult(argExpr, t, fnArgs[i].ty);
					t = maybeAssertNonNull(argExpr, t, fnArgs[i].ty);
					if (ExprNorm.isNullExpr(argExpr) && !PolicyQueries.isNullableType(fnArgs[i].ty, view.symtab)) {
						t = "null!";
					}
				}
				parts.push(t);
			}
			i = i + 1;
		}
		return parts.join(", ");
	}

	function alignOptionalArgs(args:Array<IrExpr>, fnArgs:Array<IrFnArg>):Null<Array<Null<IrExpr>>> {
		if (args.length == 0 || args.length >= fnArgs.length) {
			return null;
		}
		var allMatch = true;
		var k = 0;
		while (k < args.length) {
			if (!argCompatibleWithParam(args[k], fnArgs[k].ty, fnArgs[k].isOptional)) {
				allMatch = false;
				break;
			}
			k = k + 1;
		}
		if (allMatch) {
			return null;
		}
		var out:Array<Null<IrExpr>> = [];
		var pi = 0;
		while (pi < fnArgs.length) {
			out.push(null);
			pi = pi + 1;
		}
		var stride = fnArgs.length + 1;
		var failed:Array<Bool> = [];
		var fi = 0;
		while (fi < (args.length + 1) * stride) {
			failed.push(false);
			fi = fi + 1;
		}
		var maxUsed = matchOptionalArgs(args, 0, fnArgs, 0, out, failed, stride);
		if (maxUsed < 0) {
			return null;
		}
		while (out.length > maxUsed + 1) {
			out.pop();
		}
		return out;
	}

	function matchOptionalArgs(
		args:Array<IrExpr>,
		ai:Int,
		fnArgs:Array<IrFnArg>,
		pj:Int,
		out:Array<Null<IrExpr>>,
		failed:Array<Bool>,
		stride:Int
	):Int {
		if (ai == args.length) {
			return pj - 1;
		}
		if (pj >= fnArgs.length) {
			return -1;
		}
		var key = ai * stride + pj;
		if (failed[key]) {
			return -1;
		}
		if (argCompatibleWithParam(args[ai], fnArgs[pj].ty, fnArgs[pj].isOptional)) {
			out[pj] = args[ai];
			var rest = matchOptionalArgs(args, ai + 1, fnArgs, pj + 1, out, failed, stride);
			if (rest >= 0) {
				return rest;
			}
			out[pj] = null;
		}
		var canSkip = fnArgs[pj].isOptional || PolicyQueries.isNullableType(fnArgs[pj].ty, view.symtab);
		if (canSkip) {
			out[pj] = null;
			var skipRest = matchOptionalArgs(args, ai, fnArgs, pj + 1, out, failed, stride);
			if (skipRest >= 0) {
				return skipRest;
			}
		}
		failed[key] = true;
		return -1;
	}

	function argCompatibleWithParam(arg:IrExpr, paramTy:IrType, paramIsOpt:Bool):Bool {
		if (ExprNorm.isNullExpr(arg)) {
			return paramIsOpt || PolicyQueries.isNullableType(paramTy, view.symtab);
		}
		var pTy = switch (IrQueries.follow(paramTy, view.symtab)) {
			case TNull(inner): inner;
			case other: other;
		};
		switch (ExprNorm.stripWrap(arg).kind) {
			case EArrayDecl(elems):
				var pElem = arrayElemTypeOf(pTy);
				if (pElem == null) {
					return false;
				}
				if (elems.length == 0) {
					return true;
				}
				return argCompatibleWithParam(elems[0], pElem, false);
			case EField(target, _, true):
				switch (ExprNorm.stripWrap(target).kind) {
					case ETypeExpr(fullName) if (view.getEnum(fullName) != null):
						return typesCompatibleForArg(TEnum(fullName, []), pTy);
					case _:
				}
			case _:
		}
		return typesCompatibleForArg(arg.ty, pTy);
	}

	function typesCompatibleForArg(argTy:IrType, paramTy:IrType):Bool {
		var a = switch (IrQueries.follow(argTy, view.symtab)) {
			case TNull(inner): inner;
			case other: other;
		};
		var p = switch (IrQueries.follow(paramTy, view.symtab)) {
			case TNull(inner): inner;
			case other: other;
		};
		switch (a) {
			case TError | TParam(_): return true;
			case _:
		}
		switch (p) {
			case TError | TParam(_): return true;
			case _:
		}
		var aElem = arrayElemTypeOf(a);
		var pElem = arrayElemTypeOf(p);
		if (aElem != null && pElem != null) {
			return typesCompatibleForArg(aElem, pElem);
		}
		return IrQueries.isAssignableTo(a, p, view.symtab);
	}

	function emitArgsForCallee(args:Array<IrExpr>, calleeTy:IrType):String {
		var fnArgs = switch (IrQueries.follow(calleeTy, view.symtab)) {
			case TFn(a, _): a;
			case _: null;
		};
		if (fnArgs == null) {
			return emitArgs(args);
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			var argExpr = args[i];
			var t = expr(argExpr);
			if (i < fnArgs.length) {
				var elemTy = arrayElemTypeOf(fnArgs[i].ty);
				if (elemTy != null && !PolicyQueries.isNullableType(elemTy, view.symtab)) {
					switch (ExprNorm.stripWrap(argExpr).kind) {
						case EArrayDecl(elems) if (elems.length > 0):
							var eParts:Array<String> = [];
							var ei = 0;
							while (ei < elems.length) {
								var et = expr(elems[ei]);
								eParts.push(maybeAssertNonNull(elems[ei], et, elemTy));
								ei = ei + 1;
							}
							t = "[" + eParts.join(", ") + "]";
						case _:
					}
				}
				t = maybeCaptureResult(argExpr, t, fnArgs[i].ty);
				t = maybeAssertNonNull(argExpr, t, fnArgs[i].ty);
				if (ExprNorm.isNullExpr(argExpr) && !PolicyQueries.isNullableType(fnArgs[i].ty, view.symtab)) {
					t = "null!";
				}
			}
			parts.push(t);
			i = i + 1;
		}
		return parts.join(", ");
	}

	function emitArgs(args:Array<IrExpr>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			parts.push(expr(args[i]));
			i = i + 1;
		}
		return parts.join(", ");
	}

	function isIntType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TInt(_): true;
			case TAbstract("Int" | "StdTypes.Int", _, _): true;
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

	function isExceptionType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass("haxe.Exception", _): true;
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				cls != null && PolicyQueries.exceptionDepth(cls, view.symtab) >= 1;
			case _: false;
		};
	}

	function isHashMapType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass("std.HashMap" | "Map" | "haxe.ds.Map", _): true;
			case TAbstract("haxe.ds.Map" | "Map", _, _): true;
			case _: false;
		};
	}

	function isSortedTableType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TClass("std.SortedMap" | "std.SortedMapBuilder" | "std.SortedSet" | "std.SortedSetBuilder", _): true;
			case _: false;
		};
	}

	function sortedKeyComparatorExpr(keyTy:Null<IrType>):String {
		if (keyTy != null) {
			switch (IrQueries.follow(keyTy, view.symtab)) {
				case TInt(_) | TFloat(_):
					imports.runtime("compareSortedInts");
					return "compareSortedInts";
				case TString:
					imports.runtime("compareSortedStrings");
					return "compareSortedStrings";
				case TClass("Int" | "StdTypes.Int" | "Float" | "StdTypes.Float", _):
					imports.runtime("compareSortedInts");
					return "compareSortedInts";
				case TAbstract("Int" | "StdTypes.Int" | "Float" | "StdTypes.Float", _, _):
					imports.runtime("compareSortedInts");
					return "compareSortedInts";
				case TClass("String", _) | TAbstract("String", _, _):
					imports.runtime("compareSortedStrings");
					return "compareSortedStrings";
				case TEnum(fullName, _):
					var en = view.getEnum(fullName);
					if (en != null) {
						var ci = 0;
						while (ci < en.ctors.length) {
							if (en.ctors[ci].args.length > 0) {
								ctx.error("enums with payloads are not keys", en.span);
								break;
							}
							ci = ci + 1;
						}
					}
				case TClass(fullName, _):
					var cls = view.getClass(fullName);
					if (cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS) && TsType.canEmitDataClassComparator(cls, view.symtab)) {
						var cmpName = "compare" + cls.name;
						var mod = types.moduleOf(fullName);
						if (mod != currentModule) {
							imports.value(mod, cmpName);
						}
						return imports.valueName(mod, cmpName);
					}
				case _:
			}
		}
		imports.runtime("compareSortedKeys");
		return "compareSortedKeys";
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

	static function syntheticFsErrorEnum():IrEnumDecl {
		var sp:bir.IrAst.IrSpan = {fileIdx: 0, start: 0, end: 0, line: 0, col: 0};
		function mkArg(id:Int, name:String):IrVar {
			return {
				id: id,
				name: name,
				ty: TString,
				isMutable: false,
				isCaptured: false,
				isInout: false,
				floatRole: FRNone,
				useMode: UMRead,
				span: sp
			};
		}
		var selfTy = TEnum("std.FsError", []);
		function detailCtor(name:String, idx:Int):IrEnumCtor {
			return {
				name: name,
				index: idx,
				args: [
					mkArg(0, "operation"),
					mkArg(1, "path"),
					mkArg(2, "nativeDetail")
				],
				ty: selfTy,
				declOrder: idx,
				span: sp
			};
		}
		return {
			typeId: -1,
			fullName: "std.FsError",
			pack: ["std"],
			name: "FsError",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				detailCtor("NotFound", 0),
				detailCtor("PermissionDenied", 1),
				detailCtor("NotDirectory", 2),
				detailCtor("AlreadyExists", 3),
				detailCtor("InvalidInput", 4),
				detailCtor("IsDirectory", 5),
				{
					name: "Unavailable",
					index: 6,
					args: [
						mkArg(0, "operation"),
						mkArg(1, "path")
					],
					ty: selfTy,
					declOrder: 6,
					span: sp
				},
				detailCtor("Other", 7)
			],
			declOrder: 0,
			span: sp
		};
	}

	function enumDeclOfType(ty:IrType):Null<IrEnumDecl> {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TEnum(fullName, _):
				var found = view.getEnum(fullName);
				if (found == null && (fullName == "std.FsError" || fullName == "std.Fs.FsError" || fullName == "FsError")) {
					syntheticFsErrorEnum();
				} else {
					found;
				}
			case TTypedef(_, fullName, _, _) if (fullName == "std.FsError" || fullName == "std.Fs.FsError" || fullName == "__extern__.FsError" || fullName == "FsError"):
				syntheticFsErrorEnum();
			case TNull(inner): enumDeclOfType(inner);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				enumDeclOfType(params[0]);
			case _: null;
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

	function enumPayloadFieldName(en:Null<IrEnumDecl>, ctorName:String, index:Int):String {
		if (en != null) {
			var ctor = findEnumCtor(en, ctorName);
			if (ctor != null && index >= 0 && index < ctor.args.length) {
				return TsDecl.escapeEnumFieldName(ctor.args[index].name);
			}
		}
		return "arg" + Std.string(index);
	}

	function enumCtorNameForCase(en:IrEnumDecl, val:IrExpr):Null<String> {
		var s = ExprNorm.stripWrap(val);
		switch (s.kind) {
			case EEnumIndex(inner):
				return enumCtorNameForCase(en, inner);
			case _:
		}
		return switch (s.kind) {
			case EConst(ICInt(idx)):
				var i = 0;
				while (i < en.ctors.length) {
					if (en.ctors[i].index == idx) {
						return en.ctors[i].name;
					}
					i = i + 1;
				}
				null;
			case ETypeExpr(name):
				var shortName = TsType.shortNameOf(name);
				findEnumCtor(en, shortName) != null ? shortName : null;
			case ELocal(v):
				findEnumCtor(en, v.name) != null ? v.name : null;
			case EField(_, name, _):
				findEnumCtor(en, name) != null ? name : null;
			case ECall(callee, _):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(_, name, _): findEnumCtor(en, name) != null ? name : null;
					case _: null;
				}
			case _:
				null;
		};
	}

	function caseResultCtor(c:IrSwitchCase):Null<String> {
		if (c.values.length == 0) {
			return null;
		}
		var v = ExprNorm.stripWrap(c.values[0]);
		switch (v.kind) {
			case EEnumIndex(inner):
				v = ExprNorm.stripWrap(inner);
			case _:
		}
		return switch (v.kind) {
			case EConst(ICInt(0)): "Ok";
			case EConst(ICInt(1)): "Err";
			case EField(_, "Ok", _): "Ok";
			case EField(_, "Err", _): "Err";
			case ECall(callee, _):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(_, "Ok", _): "Ok";
					case EField(_, "Err", _): "Err";
					case _: null;
				}
			case _: null;
		};
	}

	function tryUnwrapResultOk(e:IrExpr):Null<IrExpr> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ECall(callee, args) if (args.length == 1):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(subj, "Ok", _):
						switch (ExprNorm.stripWrap(subj).kind) {
							case ETypeExpr(fn) if (TsType.isStdResultEnum(fn)): args[0];
							case _: null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	function tryUnwrapResultErr(e:IrExpr):Null<IrExpr> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ECall(callee, args) if (args.length == 1):
				switch (ExprNorm.stripWrap(callee).kind) {
					case EField(subj, "Err", _):
						switch (ExprNorm.stripWrap(subj).kind) {
							case ETypeExpr(fn) if (TsType.isStdResultEnum(fn)): args[0];
							case _: null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	function narrowedVariantFor(e:IrExpr):Null<String> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ELocal(v):
				var i = narrowedVariants.length - 1;
				while (i >= 0) {
					if (narrowedVariants[i].id == v.id) {
						return narrowedVariants[i].variant;
					}
					i = i - 1;
				}
				null;
			case _: null;
		};
	}

	function findStaticFieldByName(cls:IrClassDecl, name:String):Null<IrField> {
		var i = 0;
		while (i < cls.statics.length) {
			if (cls.statics[i].name == name) {
				return cls.statics[i];
			}
			i = i + 1;
		}
		return null;
	}

	function hasSuperCall(stmts:Array<IrExpr>):Bool {
		var i = 0;
		while (i < stmts.length) {
			switch (ExprNorm.stripWrap(stmts[i]).kind) {
				case ECall(callee, _):
					switch (ExprNorm.stripWrap(callee).kind) {
						case EConst(ICSuper): return true;
						case _:
					}
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	static function binOpToken(op:IrBinOp):String {
		return switch (op) {
			case BOAdd: "+";
			case BOSub: "-";
			case BOMul: "*";
			case BODiv: "/";
			case BOMod: "%";
			case BOAnd: "&";
			case BOOr: "|";
			case BOXor: "^";
			case BOShl: "<<";
			case BOShr: ">>";
			case BOUShr: ">>>";
			case BOEq: "===";
			case BONotEq: "!==";
			case BOLt: "<";
			case BOLtEq: "<=";
			case BOGt: ">";
			case BOGtEq: ">=";
			case BOBoolAnd: "&&";
			case BOBoolOr: "||";
			case BOAssign: "=";
			case BOAssignOp(inner): binOpToken(inner);
			case BOInterval: "..";
			case BOArrow: "=>";
		};
	}

	static function quoteString(s:String):String {
		var out = new StringBuf();
		out.add('"');
		var start = 0;
		var i = 0;
		var len = s.length;
		while (i < len) {
			var code = s.charCodeAt(i);
			if (code == 34) {
				if (i > start) out.add(s.substring(start, i));
				out.add('\\"');
				start = i + 1;
			} else if (code == 92) {
				if (i > start) out.add(s.substring(start, i));
				out.add('\\\\');
				start = i + 1;
			} else if (code == 10) {
				if (i > start) out.add(s.substring(start, i));
				out.add('\\n');
				start = i + 1;
			} else if (code == 13) {
				if (i > start) out.add(s.substring(start, i));
				out.add('\\r');
				start = i + 1;
			} else if (code == 9) {
				if (i > start) out.add(s.substring(start, i));
				out.add('\\t');
				start = i + 1;
			}
			i = i + 1;
		}
		if (len > start) out.add(s.substring(start, len));
		out.add('"');
		return out.toString();
	}

	static function escapeKeyword(name:String):String {
		return switch (name) {
			case "function", "return", "var", "let", "const", "class", "interface",
				"type", "enum", "export", "import", "from", "default", "switch",
				"case", "break", "continue", "throw", "try", "catch", "finally",
				"new", "delete", "typeof", "instanceof", "void", "in", "of",
				"with", "debugger", "extends", "implements", "super", "this":
				"_" + name;
			case _:
				name;
		};
	}

	static function indentStr(level:Int):String {
		var out = new StringBuf();
		var i = 0;
		while (i < level) {
			out.add("  ");
			i = i + 1;
		}
		return out.toString();
	}

	static function appendAll(dst:Array<String>, src:Array<String>):Void {
		var i = 0;
		while (i < src.length) {
			dst.push(src[i]);
			i = i + 1;
		}
	}

	static function getIntString(list:Array<IntStringEntry>, id:Int):Null<String> {
		var i = 0;
		while (i < list.length) {
			if (list[i].id == id) {
				return list[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	static function setIntString(list:Array<IntStringEntry>, id:Int, value:String):Void {
		var i = 0;
		while (i < list.length) {
			if (list[i].id == id) {
				list[i].value = value;
				return;
			}
			i = i + 1;
		}
		list.push({id: id, value: value});
	}

	static function getIntType(list:Array<IntTypeEntry>, id:Int):Null<IrType> {
		var i = 0;
		while (i < list.length) {
			if (list[i].id == id) {
				return list[i].ty;
			}
			i = i + 1;
		}
		return null;
	}

	static function setIntType(list:Array<IntTypeEntry>, id:Int, ty:IrType):Void {
		var i = 0;
		while (i < list.length) {
			if (list[i].id == id) {
				list[i].ty = ty;
				return;
			}
			i = i + 1;
		}
		list.push({id: id, ty: ty});
	}

	static function getStringInt(list:Array<StringIntEntry>, key:String):Int {
		var i = 0;
		while (i < list.length) {
			if (list[i].key == key) {
				return list[i].value;
			}
			i = i + 1;
		}
		return 0;
	}

	static function setStringInt(list:Array<StringIntEntry>, key:String, value:Int):Void {
		var i = 0;
		while (i < list.length) {
			if (list[i].key == key) {
				list[i].value = value;
				return;
			}
			i = i + 1;
		}
		list.push({key: key, value: value});
	}

	static function addUniqueInt(list:Array<Int>, id:Int):Void {
		if (list.indexOf(id) < 0) {
			list.push(id);
		}
	}

	static function clearArray<T>(list:Array<T>):Void {
		while (list.length > 0) {
			list.pop();
		}
	}

	static function clearIntArray(list:Array<Int>):Void {
		while (list.length > 0) {
			list.pop();
		}
	}

	static function clearStringArray(list:Array<String>):Void {
		while (list.length > 0) {
			list.pop();
		}
	}

	static function restoreIntArray(dst:Array<Int>, saved:Array<Int>):Void {
		clearIntArray(dst);
		var i = 0;
		while (i < saved.length) {
			dst.push(saved[i]);
			i = i + 1;
		}
	}

	static function restoreSubstArray(dst:Array<IntStringEntry>, saved:Array<IntStringEntry>):Void {
		clearArray(dst);
		var i = 0;
		while (i < saved.length) {
			dst.push(saved[i]);
			i = i + 1;
		}
	}
}

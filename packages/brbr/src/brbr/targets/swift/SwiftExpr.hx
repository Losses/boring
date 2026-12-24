package brbr.targets.swift;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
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
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.Destination;
import brbr.policy.Destination.DestinationRole;
import brbr.policy.FloatPrecision;
import brbr.policy.PolicyQueries;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayOptionality;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayPresenceFact;
import brbr.targets.swift.SwiftComparisonPlan.SwiftComparisonPlanResult;
import brbr.targets.swift.SwiftComparisonPlan.SwiftComparisonRequest;
import brbr.targets.swift.SwiftDecl.SwiftExprHooks;

typedef SwiftIntStringEntry = {
	id:Int,
	value:String
}

typedef SwiftStringBoolEntry = {
	key:String,
	value:Bool
}

typedef SwiftIntBoolEntry = {
	id:Int,
	value:Bool
}

typedef SwiftEnumSubjectBinding = {
	raw:String,
	tmp:String
}

typedef SwiftStructLookupFn = String->Null<bir.IrAst.IrTypedefDecl>;

/**
 * Pure Boring statement and expression emitter for the Swift target.
 *
 * Operates directly on structured `bir.IrExpr` / `bir.IrTypes` / `brbr.ir.IrView`
 * with instance-based state and typed array registries. All type assignability,
 * cast classification, bridge matching, and transparent-cast checks delegate to
 * stateless `bir.IrQueries`.
 */
class SwiftExpr {
	public final imports:SwiftImports;
	public final types:SwiftType;
	public final view:IrView;
	public final ctx:CompileContext;
	public final fallibility:SwiftFallibility;
	public final inoutParams:SwiftInoutParams;
	public final interop:SwiftInterop;
	public final accessGrants:AccessGrants;

	var structLookup:Null<SwiftStructLookupFn>;
	var decodeBoundary:Bool;
	var currentClass:Null<IrClassDecl>;
	var currentModule:String;
	var currentFieldName:Null<String>;
	var currentFuncThrows:Bool;
	var currentFuncReturnsOptional:Bool;
	var currentFuncReturnType:Null<IrType>;
	var currentFuncIsResult:Bool;
	var currentFuncBody:Null<IrExpr>;
	var valueTypeReceiverId:Int;
	var valueTypeReceiverName:String;
	var tempCounter:Int;
	var scopedBridgeCounter:Int;
	var suppressNarrowing:Bool;

	final localNames:Array<SwiftIntStringEntry>;
	final reservedNames:Array<String>;
	final mutatedParamNames:Array<String>;
	final mutatedVarIds:Array<Int>;
	final usedVarIds:Array<Int>;
	final declaredLocalIds:Array<Int>;
	final optionalLocalIds:Array<Int>;
	final throwingLocalIds:Array<Int>;
	final narrowedNonNullKeys:Array<String>;
	final ifLetShadowedIds:Array<Int>;
	final activeEnumSubjectBindings:Array<SwiftEnumSubjectBinding>;
	/** Depth of enclosing Swift rethrows operators (??, ||, &&) that already emit an outer `try`. */
	var suppressResultPropTryDepth:Int;

	public function new(
		imports:SwiftImports,
		types:SwiftType,
		view:IrView,
		ctx:CompileContext,
		?fallibility:SwiftFallibility,
		?inoutParams:SwiftInoutParams,
		?interop:SwiftInterop,
		?accessGrants:AccessGrants,
		?structLookup:SwiftStructLookupFn
	) {
		this.imports = imports;
		this.types = types;
		this.view = view;
		this.ctx = ctx;
		this.fallibility = fallibility != null ? fallibility : new SwiftFallibility();
		this.inoutParams = inoutParams != null ? inoutParams : new SwiftInoutParams();
		this.interop = interop != null ? interop : new SwiftInterop();
		this.accessGrants = accessGrants != null ? accessGrants : new AccessGrants();
		this.structLookup = structLookup;

		this.decodeBoundary = false;
		this.currentClass = null;
		this.currentModule = imports.selfModule;
		this.currentFieldName = null;
		this.currentFuncThrows = false;
		this.currentFuncReturnsOptional = false;
		this.currentFuncReturnType = null;
		this.currentFuncIsResult = false;
		this.currentFuncBody = null;
		this.valueTypeReceiverId = -1;
		this.valueTypeReceiverName = "";
		this.tempCounter = 0;
		this.scopedBridgeCounter = 0;
		this.suppressNarrowing = false;

		this.localNames = [];
		this.reservedNames = [];
		this.mutatedParamNames = [];
		this.mutatedVarIds = [];
		this.usedVarIds = [];
		this.declaredLocalIds = [];
		this.optionalLocalIds = [];
		this.throwingLocalIds = [];
		this.narrowedNonNullKeys = [];
		this.ifLetShadowedIds = [];
		this.activeEnumSubjectBindings = [];
		this.suppressResultPropTryDepth = 0;
	}

	public function setStructLookup(fn:Null<SwiftStructLookupFn>):Void {
		this.structLookup = fn;
	}

	/** Builds the SwiftExprHooks record consumed by SwiftDecl. */
	public function hooks():SwiftExprHooks {
		return {
			rawExpression: rawExpression,
			topLevelStatements: topLevelStatements,
			functionBody: functionBody,
			constructorBody: constructorBody,
			valueTypeConstructorBody: valueTypeConstructorBody,
			valueTypeFunctionBody: valueTypeFunctionBody,
			setDecodeBoundary: setDecodeBoundary,
			reserveName: reserveName,
			bindLocalName: bindLocalName,
			shadowMutatedParams: shadowMutatedParams,
			scanUnusedLocals: scanUnusedLocals,
			parameterIsMutated: parameterIsMutated,
			containsThrowingCall: containsThrowingCall,
			isIntType: isIntType,
			isFloatLeafType: isFloatLeafType,
			intToFloatText: intToFloatText
		};
	}

	// ------------------------------------------------------------------
	// SwiftExprHooks implementation
	// ------------------------------------------------------------------

	public function setDecodeBoundary(active:Bool):Void {
		this.decodeBoundary = active;
	}

	public function reserveName(name:String):Void {
		if (name != null && name.length > 0 && reservedNames.indexOf(name) < 0) {
			reservedNames.push(name);
		}
	}

	public function bindLocalName(v:IrVar, name:String):Void {
		setIntString(localNames, v.id, name);
		reserveName(name);
	}

	public function localNameOf(v:IrVar):String {
		var mapped = findIntString(localNames, v.id);
		if (mapped != null) {
			return mapped;
		}
		if (v.id == valueTypeReceiverId && valueTypeReceiverName.length > 0) {
			return valueTypeReceiverName;
		}
		var escaped = SwiftNameEscape.escape(v.name);
		return escaped;
	}

	public function parameterIsMutated(name:String):Bool {
		return mutatedParamNames.indexOf(name) >= 0;
	}

	public function shadowMutatedParams(args:Array<IrVar>, indentLevel:Int):Array<String> {
		var out:Array<String> = [];
		var pad = indent(indentLevel);
		var i = 0;
		while (i < args.length) {
			var p = args[i];
			var pName = localNameOf(p);
			if (mutatedParamNames.indexOf(pName) >= 0 || mutatedVarIds.indexOf(p.id) >= 0) {
				var promotedInout = currentClass != null
					&& inoutParams.isMutatingParam(currentModule, currentClass.name, currentFieldName, p.name, i);
				if (!p.isInout && !promotedInout) {
					out.push(pad + "var " + pName + " = " + pName);
				}
			}
			i = i + 1;
		}
		return out;
	}

	public function scanUnusedLocals(body:Null<IrExpr>, prefix:String):Void {
		clearIntArray(usedVarIds);
		clearIntArray(declaredLocalIds);
		clearIntArray(mutatedVarIds);
		while (mutatedParamNames.length > 0) {
			mutatedParamNames.pop();
		}
		if (body == null) {
			return;
		}
		scanExprUsage(body, true);
		if (prefix != null && prefix.length > 0) {
			reserveName(prefix);
		}
	}

	public function rawExpression(e:IrExpr):String {
		return expr(e);
	}

	public function topLevelStatements(e:IrExpr):String {
		var lines = stmtLines(e, 0);
		return lines.join("\n");
	}

	public function functionBody(cls:IrClassDecl, f:IrField, func:IrFunc, indentLevel:Int):Array<String> {
		resetBodyState(cls, f.name, func);
		var isExtension = IrView.hasMeta(f.meta, ":extension");
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			bindLocalName(a, (isExtension && i == 0) ? "self" : SwiftNameEscape.escape(a.name));
			i = i + 1;
		}
		collectMutatedVars(func.body, func.args);
		var lines:Array<String> = [];
		var shadows = shadowMutatedParams(func.args, indentLevel);
		var si = 0;
		while (si < shadows.length) {
			lines.push(shadows[si]);
			si = si + 1;
		}
		if (func.body == null) {
			return lines;
		}
		var bodyLines = blockBodyLines(func.body, indentLevel, !isVoidType(func.retTy));
		var bi = 0;
		while (bi < bodyLines.length) {
			lines.push(bodyLines[bi]);
			bi = bi + 1;
		}
		return lines;
	}

	public function constructorBody(
		cls:IrClassDecl,
		className:String,
		f:IrField,
		func:IrFunc,
		isValueType:Bool
	):Array<String> {
		resetBodyState(cls, f.name, func);
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			bindLocalName(a, SwiftNameEscape.escape(a.name));
			i = i + 1;
		}
		collectMutatedVars(func.body, func.args);
		var lines:Array<String> = [];
		var shadows = shadowMutatedParams(func.args, 2);
		var si = 0;
		while (si < shadows.length) {
			lines.push(shadows[si]);
			si = si + 1;
		}
		if (func.body == null) {
			return lines;
		}
		var bodyLines = blockBodyLines(func.body, 2, false);
		var bi = 0;
		while (bi < bodyLines.length) {
			lines.push(bodyLines[bi]);
			bi = bi + 1;
		}
		return lines;
	}

	public function valueTypeConstructorBody(cls:IrClassDecl, f:IrField, func:IrFunc):Array<String> {
		return constructorBody(cls, cls.name, f, func, true);
	}

	public function valueTypeFunctionBody(cls:IrClassDecl, f:IrField, func:IrFunc, recvName:String):Array<String> {
		resetBodyState(cls, f.name, func);
		this.valueTypeReceiverName = recvName != null && recvName.length > 0 ? recvName : "self";
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			var name = SwiftNameEscape.escape(a.name);
			bindLocalName(a, name);
			if (i == 0 && (a.name == "this" || a.name == "self")) {
				this.valueTypeReceiverId = a.id;
			}
			i = i + 1;
		}
		collectMutatedVars(func.body, func.args);
		var lines:Array<String> = [];
		var shadows = shadowMutatedParams(func.args, 2);
		var si = 0;
		while (si < shadows.length) {
			lines.push(shadows[si]);
			si = si + 1;
		}
		if (func.body == null) {
			return lines;
		}
		var bodyLines = blockBodyLines(func.body, 2, !isVoidType(func.retTy));
		var bi = 0;
		while (bi < bodyLines.length) {
			lines.push(bodyLines[bi]);
			bi = bi + 1;
		}
		return lines;
	}

	// ------------------------------------------------------------------
	// Type predicates
	// ------------------------------------------------------------------

	public function isIntType(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TInt(_): true;
			case TAbstract(fullName, _, _) if (fullName == "Int" || fullName == "StdTypes.Int" || fullName == "UInt" || fullName == "StdTypes.UInt"): true;
			case _: false;
		};
	}

	public function isFloatLeafType(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TFloat(_): true;
			case TAbstract(fullName, _, _) if (fullName == "Float" || fullName == "StdTypes.Float"): true;
			case _: false;
		};
	}

	public function intToFloatText(text:String):String {
		var target = FloatPrecision.isF32(ctx) ? "Float" : "Double";
		return target + "(" + text + ")";
	}

	function isStringType(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TString: true;
			case TClass(fullName, _) if (fullName == "String"): true;
			case _: false;
		};
	}

	function isBoolType(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TBool: true;
			case TAbstract(fullName, _, _) if (fullName == "Bool" || fullName == "StdTypes.Bool"): true;
			case _: false;
		};
	}

	function isVoidType(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TVoid: true;
			case TAbstract(fullName, _, _) if (fullName == "Void" || fullName == "StdTypes.Void"): true;
			case _: false;
		};
	}

	function isOptionalType(t:IrType):Bool {
		return IrQueries.isNullable(t, view.symtab);
	}

	function floatTypeName():String {
		return FloatPrecision.isF32(ctx) ? "Float" : "Double";
	}

	// ------------------------------------------------------------------
	// Fallibility inspection
	// ------------------------------------------------------------------

	public function containsThrowingCall(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(_), ELocal(_), ETypeExpr(_), EBreak, EContinue:
				false;
			case EThrow(_):
				true;
			case ECall(callee, args):
				switch (unwrapMeta(callee).kind) {
					case ETypeExpr(fn) if (fn == "Test.equalsFloat" || fn == "std.Test.equalsFloat" || fn == "Test.expectErr" || fn == "std.Test.expectErr"):
						return true;
					case _:
				}
				if (calleeCanThrow(callee)) {
					return true;
				}
				if (containsThrowingCall(callee)) {
					return true;
				}
				switch (callee.kind) {
					case EField(target, "push", false) if (args.length == 1):
						var elemTy:Null<IrType> = switch (IrQueries.follow(target.ty, view.symtab)) {
							case TClass(_, tp) if (tp.length == 1): tp[0];
							case _: null;
						};
						if (elemTy != null && SwiftType.isStdResultType(elemTy, view.symtab) && isResultReturningCall(args[0])) {
							return containsThrowingCall(target);
						}
					case _:
				}
				anyThrows(args);
			case ENew(classFullName, _, args):
				var mod = moduleOf(classFullName);
				var clsName = shortNameOf(classFullName);
				if (fallibility.callThrows(mod, clsName, "new", false)) {
					return true;
				}
				anyThrows(args);
			case EArray(target, index):
				containsThrowingCall(target) || containsThrowingCall(index);
			case EBinOp(_, lhs, rhs):
				containsThrowingCall(lhs) || containsThrowingCall(rhs);
			case EUnOp(_, _, operand):
				containsThrowingCall(operand);
			case EField(target, _, _):
				containsThrowingCall(target);
			case EVar(v, init):
				init != null && !(SwiftType.isStdResultType(v.ty, view.symtab) && isResultReturningCall(init)) && containsThrowingCall(init);
			case EBlock(stmts):
				anyThrows(stmts);
			case EIf(cond, thenBranch, elseBranch):
				containsThrowingCall(cond)
				|| containsThrowingCall(thenBranch)
				|| (elseBranch != null && containsThrowingCall(elseBranch));
			case ERangeFor(_, startExpr, endExpr, body):
				containsThrowingCall(startExpr) || containsThrowingCall(endExpr) || containsThrowingCall(body);
			case EWhile(cond, body, _):
				containsThrowingCall(cond) || containsThrowingCall(body);
			case ESwitch(subject, cases, defaultBody, _):
				if (containsThrowingCall(subject)) {
					return true;
				}
				var i = 0;
				while (i < cases.length) {
					if (containsThrowingCall(cases[i].body)) {
						return true;
					}
					i = i + 1;
				}
				defaultBody != null && containsThrowingCall(defaultBody);
			case ETry(body, catches):
				var i = 0;
				while (i < catches.length) {
					if (containsThrowingCall(catches[i].body)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EReturn(value):
				if (value == null) {
					return false;
				}
				if (SwiftType.stdResultParams(currentFuncReturnType, view.symtab) != null) {
					var ctor = resultCtorCall(value);
					if (ctor != null && !ctor.isOk) {
						return true;
					}
					if (ctor == null && SwiftType.isStdResultType(value.ty, view.symtab) && !isResultReturningCall(value)) {
						return true;
					}
				}
				containsThrowingCall(value);
			case ECast(inner, _, _):
				containsThrowingCall(inner);
			case EArrayDecl(elements):
				anyThrows(elements);
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (containsThrowingCall(fields[i].expr)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EMeta(_, inner):
				containsThrowingCall(inner);
			case EEnumIndex(inner):
				!(SwiftType.isStdResultType(inner.ty, view.symtab) && isResultReturningCall(inner)) && containsThrowingCall(inner);
			case EEnumParameter(inner, enumFullName, _, _):
				!(SwiftType.isStdResultEnum(enumFullName) && isResultReturningCall(inner)) && containsThrowingCall(inner);
			case EFunction(_):
				false;
		};
	}

	function anyThrows(items:Array<IrExpr>):Bool {
		var i = 0;
		while (i < items.length) {
			if (containsThrowingCall(items[i])) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function calleeCanThrow(callee:IrExpr):Bool {
		return switch (callee.kind) {
			case EField(target, fieldName, isStatic):
				if (isStatic) {
					switch (target.kind) {
						case ETypeExpr(fullName):
							if ((fullName == "Test" || fullName == "std.Test") && fieldName == "expectErr") {
								return true;
							}
							var mod = moduleOf(fullName);
							var cls = shortNameOf(fullName);
							if (fullName == "std.Fs" || fullName == "std.Process") {
								var hk = hostEdgeKeyFor(fullName, fieldName);
								if (hk != null && SwiftHostEdges.doesThrow(hk)) {
									return true;
								}
							}
							fallibility.callThrows(mod, cls, fieldName, true);
						case _:
							switch (IrQueries.follow(target.ty, view.symtab)) {
								case TTypeRef(inner):
									switch (IrQueries.follow(inner, view.symtab)) {
										case TClass(fullName, _) | TInterface(fullName, _):
											fallibility.callThrows(moduleOf(fullName), shortNameOf(fullName), fieldName, true);
										case _:
											false;
									}
								case _:
									false;
							}
					}
				} else {
					if (SwiftFallibility.isStringBufMethodCall(target, fieldName, view.symtab)) {
						return true;
					}
					if (SwiftType.isThrowingThunkField(target.ty, fieldName, view.symtab)) {
						return true;
					}
					switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
						case TClass(fullName, _) | TInterface(fullName, _):
							fallibility.callThrows(moduleOf(fullName), shortNameOf(fullName), fieldName, false);
						case TTypeRef(inner):
							switch (IrQueries.follow(inner, view.symtab)) {
								case TClass(fullName, _) | TInterface(fullName, _):
									fallibility.callThrows(moduleOf(fullName), shortNameOf(fullName), fieldName, true);
								case _:
									false;
							}
						case _:
							false;
					}
				}
			case ELocal(v):
				throwingLocalIds.indexOf(v.id) >= 0 || SwiftType.isThrowingThunk(v.ty, view.symtab);
			case _:
				false;
		};
	}

	// ------------------------------------------------------------------
	// Cast classification & optional laundering (IrQueries)
	// ------------------------------------------------------------------

	function castExpr(inner:IrExpr, targetTy:IrType, precomputedKind:CastKind):String {
		var rendered = expr(inner);
		var isBoundary = SwiftArrayBoundary.isBoundary(inner.ty, targetTy, view.symtab);
		var kind = precomputedKind != null
			? precomputedKind
			: IrQueries.classifyCast(inner.ty, targetTy, isBoundary, view.symtab);

		if (isBoundary) {
			return renderArrayBoundaryCast(inner, targetTy, rendered);
		}
		return switch (kind) {
			case CKArrayBoundary:
				renderArrayBoundaryCast(inner, targetTy, rendered);
			case CKNumericConvert:
				if (isFloatLeafType(targetTy) && isIntType(inner.ty)) {
					intToFloatText(rendered);
				} else if (isIntType(targetTy) && isFloatLeafType(inner.ty)) {
					"Int(" + rendered + ")";
				} else {
					rendered;
				}
			case CKTransparent:
				if (isFloatLeafType(targetTy) && isIntType(inner.ty) && inner.floatRole != FloatRole.FRValue) {
					intToFloatText(rendered);
				} else {
					rendered;
				}
			case CKDowncast:
				switch (IrQueries.follow(targetTy, view.symtab)) {
					case TClass(_, _), TInterface(_, _):
						switch (IrQueries.follow(inner.ty, view.symtab)) {
							case TClass(_, _), TInterface(_, _), TAbstract(_, _, _), TParam(_):
								"(" + rendered + " as! " + types.of(targetTy) + ")";
							case _:
								rendered;
						}
					case _:
						rendered;
				}
		};
	}

	function renderArrayBoundaryCast(inner:IrExpr, targetTy:IrType, rendered:String):String {
		var isEmptyLit = switch (inner.kind) {
			case EArrayDecl(elems): elems.length == 0;
			case _: false;
		};
		var isNullLit = switch (inner.kind) {
			case EConst(ICNull): true;
			case _: false;
		};
		var alreadyUnwrapped = StringTools.endsWith(rendered, "!");
		var innerNonNull = alreadyUnwrapped || isDefinitelyNonNull(inner);
		var srcOpt = (isOptionalType(inner.ty) && !innerNonNull) ? SwiftArrayOptionality.OptionalOperand : SwiftArrayOptionality.RequiredOperand;
		var fact = isNullLit
			? SwiftArrayPresenceFact.NoPresenceProof
			: ((isOptionalType(inner.ty) && !innerNonNull) ? SwiftArrayPresenceFact.NoPresenceProof : SwiftArrayPresenceFact.SourceTypeRequired);
		var srcTyForBoundary = inner.ty;
		var srcResParams = SwiftType.stdResultParams(inner.ty, view.symtab);
		if (srcResParams != null && !SwiftType.isStdResultType(targetTy, view.symtab)) {
			srcTyForBoundary = srcResParams.ok;
		}
		var storage = SwiftArrayBoundary.sourceStorage(srcTyForBoundary, view.symtab, isEmptyLit, isNullLit);
		var operand:brbr.targets.swift.SwiftArrayBoundary.SwiftArrayPreparedOperand = {
			text: rendered,
			sourceType: inner.ty,
			storage: storage,
			optionality: srcOpt,
			presenceFact: fact
		};
		var plan = SwiftArrayBoundary.prepare(operand, targetTy, view.symtab);
		if (plan == null) {
			return rendered;
		}
		var dest:Destination = {
			type: targetTy,
			admitsAbsence: isOptionalType(targetTy),
			role: DestinationRole.Assignment("arrayBoundary"),
			errorSlot: null
		};
		var elemTy = SwiftArrayBoundary.elementType(targetTy, view.symtab);
		var elemText = elemTy != null ? types.of(elemTy) : null;
		var result = SwiftCoerce.coerceArrayBoundary(rendered, dest, srcOpt, plan, elemText, ctx);
		imports.runtime(SwiftRuntime.ARRAY_CLASS);
		return result.text;
	}

	/**
	 * Replaces legacy `Context.unify` check in SwiftExpr.hx:4104-4107 with
	 * `bir.IrQueries.isTransparentCast`.
	 */
	function castLaundersOptional(e:IrExpr):Bool {
		var didCast = false;
		var cur = e;
		var done = false;
		while (!done) {
			switch (cur.kind) {
				case EMeta(_, inner):
					cur = inner;
				case ECast(inner, targetTy, castKind):
					var isBoundary = SwiftArrayBoundary.isBoundary(inner.ty, targetTy, view.symtab);
					if (isBoundary || !IrQueries.isTransparentCast(castKind, inner.ty, targetTy, view.symtab)) {
						return false;
					}
					didCast = true;
					cur = inner;
				case _:
					done = true;
			}
		}
		return didCast && isOptionalType(cur.ty);
	}

	// ------------------------------------------------------------------
	// Statement emission
	// ------------------------------------------------------------------

	function blockBodyLines(body:IrExpr, indentLevel:Int, implicitReturn:Bool):Array<String> {
		var out:Array<String> = [];
		var savedNarrowed = saveNarrowed();
		switch (body.kind) {
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					var s = stmts[i];
					var isLast = (i == stmts.length - 1);
					var lines = isLast && implicitReturn && isValueExpr(s)
						? returnStmtLines(s, indentLevel)
						: stmtLines(s, indentLevel);
					appendAll(out, lines);
					if (stmtDiverges(s)) {
						break;
					}
					if (!isLast) {
						updateNarrowedAfterStmt(s);
					}
					i = i + 1;
				}
			case _:
				var lines = implicitReturn && isValueExpr(body)
					? returnStmtLines(body, indentLevel)
					: stmtLines(body, indentLevel);
				appendAll(out, lines);
		}
		restoreNarrowed(savedNarrowed);
		return out;
	}

	function emitReturnValue(value:IrExpr, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		var resultRet = SwiftType.stdResultParams(currentFuncReturnType, view.symtab);
		if (resultRet != null) {
			var ctor = resultCtorCall(value);
			if (ctor != null) {
				if (ctor.isOk) {
					if (!isOptionalType(resultRet.ok) && isNarrowedLocalRead(ctor.arg)) {
						return [pad + "return " + narrowedLocalText(ctor.arg)];
					}
					return [pad + "return " + coerceToDest(ctor.arg, resultRet.ok, DestinationRole.Return("return"))];
				} else {
					imports.runtime("BoringThrownErr");
					var origin = currentModule + (currentClass != null ? "." + currentClass.name : "");
					return [pad + "throw BoringThrownErr(payload: " + expr(ctor.arg) + ", origin: " + quoteSwiftString(origin) + ")"];
				}
			}
			if (SwiftType.isStdResultType(value.ty, view.symtab) && !isResultReturningCall(value)) {
				imports.runtime("BoringResult");
				imports.runtime("BoringThrownErr");
				var origin = currentModule + (currentClass != null ? "." + currentClass.name : "");
				return [
					pad + "switch " + expr(value) + " {",
					pad + "case .ok(let _v): return _v",
					pad + "case .err(let _e): throw BoringThrownErr(payload: _e, origin: " + quoteSwiftString(origin) + ")",
					pad + "}"
				];
			}
			var retText = coerceToDest(value, resultRet.ok, DestinationRole.Return("return"));
			if (!isOptionalType(resultRet.ok) && !StringTools.endsWith(retText, "!") && retText != "nil") {
				var retOptLocal = switch (unwrapMetaAndCast(value).kind) {
					case ELocal(v): (optionalLocalIds.indexOf(v.id) >= 0 || isOptionalType(v.ty)) && ifLetShadowedIds.indexOf(v.id) < 0;
					case _: false;
				};
				if (retOptLocal) {
					retText = retText + "!";
				}
			}
			return [pad + "return " + retText];
		}
		if (currentFuncIsResult) {
			var errCtor = resultCtorCall(value);
			if (errCtor != null && !errCtor.isOk) {
				imports.runtime("BoringThrownErr");
				var origin = currentModule + (currentClass != null ? "." + currentClass.name : "");
				return [pad + "throw BoringThrownErr(payload: " + expr(errCtor.arg) + ", origin: " + quoteSwiftString(origin) + ")"];
			}
		}
		var retText = coerceToDest(value, currentFuncReturnType, DestinationRole.Return("return"));
		if (currentFuncReturnType != null && isFloatLeafType(currentFuncReturnType) && isIfLetShadowed(value)) {
			retText = intToFloatText(retText);
		}
		if (currentFuncReturnType != null && !isOptionalType(currentFuncReturnType) && !StringTools.endsWith(retText, "!") && retText != "nil") {
			var retOptLocal = switch (unwrapMetaAndCast(value).kind) {
				case ELocal(v): (optionalLocalIds.indexOf(v.id) >= 0 || isOptionalType(v.ty)) && ifLetShadowedIds.indexOf(v.id) < 0;
				case _: false;
			};
			if (retOptLocal) {
				retText = retText + "!";
			}
		}
		switch (unwrapMeta(value).kind) {
			case EBinOp(BOAdd | BOSub | BOMul | BODiv | BOMod, _, _):
				retText = stripOuterParens(retText);
			case _:
		}
		return [pad + "return " + retText];
	}

	function unwrapMetaAndCast(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case ECast(inner, _, _): cur = inner;
				case _: return cur;
			}
		}
	}

	function unwrapInlinedThisBlock(e:IrExpr):IrExpr {
		var cur = unwrapMetaAndCast(e);
		return switch (cur.kind) {
			case EBlock(stmts) if (stmts.length == 2):
				switch (stmts[0].kind) {
					case EVar(v, init) if (v.name == "this" && init != null):
						switch (stmts[1].kind) {
							case ELocal(rv) if (rv.id == v.id):
								unwrapMetaAndCast(init);
							case _: cur;
						}
					case _: cur;
				}
			case _: cur;
		};
	}

	function returnStmtLines(e:IrExpr, indentLevel:Int):Array<String> {
		return switch (e.kind) {
			case EReturn(_), EThrow(_), EBreak, EContinue, EVar(_, _), EWhile(_, _, _), ERangeFor(_, _, _, _):
				stmtLines(e, indentLevel);
			case EMeta(_, inner):
				returnStmtLines(inner, indentLevel);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				switchStmtLinesWithTarget(subject, cases, defaultBody, isExhaustive, null, currentFuncReturnType, true, indentLevel);
			case _:
				emitReturnValue(e, indentLevel);
		};
	}

	function stmtDiverges(e:IrExpr):Bool {
		return switch (e.kind) {
			case EReturn(_), EThrow(_), EBreak, EContinue: true;
			case EMeta(_, inner): stmtDiverges(inner);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (stmtDiverges(stmts[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EIf(_, thenBranch, elseBranch):
				elseBranch != null && stmtDiverges(thenBranch) && stmtDiverges(elseBranch);
			case ESwitch(_, cases, defaultBody, isExhaustive):
				if (!isExhaustive && defaultBody == null) {
					false;
				} else {
					var i = 0;
					while (i < cases.length) {
						if (!stmtDiverges(cases[i].body)) {
							return false;
						}
						i = i + 1;
					}
					defaultBody == null ? true : stmtDiverges(defaultBody);
				}
			case _: false;
		};
	}

	function stmtLines(e:IrExpr, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		return switch (e.kind) {
			case EBlock(stmts):
				var out:Array<String> = [];
				var savedNarrowed = saveNarrowed();
				var i = 0;
				while (i < stmts.length) {
					appendAll(out, stmtLines(stmts[i], indentLevel));
					if (stmtDiverges(stmts[i])) {
						break;
					}
					if (i < stmts.length - 1) {
						updateNarrowedAfterStmt(stmts[i]);
					}
					i = i + 1;
				}
				restoreNarrowed(savedNarrowed);
				out;
			case EVar(v, init):
				varStmtLines(v, init, indentLevel);
			case EIf(cond, thenBranch, elseBranch):
				ifStmtLines(cond, thenBranch, elseBranch, indentLevel);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				rangeForStmtLines(iterVar, startExpr, endExpr, body, indentLevel);
			case EWhile(cond, body, isDoWhile):
				whileStmtLines(cond, body, isDoWhile, indentLevel);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				switchStmtLines(subject, cases, defaultBody, isExhaustive, indentLevel);
			case ETry(body, catches):
				tryStmtLines(body, catches, indentLevel);
			case EReturn(value):
				if (value == null) {
					[pad + "return"];
				} else if (isSwitchExpr(value)) {
					hoistValueToTargetLines(value, null, currentFuncReturnType, true, indentLevel);
				} else {
					emitReturnValue(value, indentLevel);
				}
			case EBinOp(BOAssign, lhs, rhs) if (isSwitchExpr(rhs)):
				var prevSup = suppressNarrowing;
				suppressNarrowing = true;
				var lhsText = expr(lhs);
				suppressNarrowing = prevSup;
				hoistValueToTargetLines(rhs, lhsText, lhs.ty, false, indentLevel);
			case EBreak:
				[pad + "break"];
			case EContinue:
				[pad + "continue"];
			case EThrow(value):
				throwStmtLines(value, indentLevel);
			case EMeta(_, inner):
				stmtLines(inner, indentLevel);
			case EUnOp(UOIncrement, _, operand):
				[pad + expr(operand) + " += 1"];
			case EUnOp(UODecrement, _, operand):
				[pad + expr(operand) + " -= 1"];
			case EConst(ICNull):
				[];
			case _:
				var text = expr(e);
				if (text.length > 0 && (text.charAt(0) == "(" || text.charAt(0) == "{")) {
					[pad + "_ = " + text];
				} else {
					[pad + text];
				}
		};
	}

	function varStmtLines(v:IrVar, init:Null<IrExpr>, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		var name = SwiftNameEscape.escape(v.name);
		if (reservedNames.indexOf(name) >= 0) {
			var suffix = 1;
			while (reservedNames.indexOf(name + "_" + Std.string(suffix)) >= 0) {
				suffix = suffix + 1;
			}
			name = name + "_" + Std.string(suffix);
		}
		bindLocalName(v, name);
		var initNarrowed = init != null && !isOptionalType(v.ty) && {
			var ik = nonNullKeyOf(init);
			ik != null && narrowedNonNullKeys.indexOf(ik) >= 0;
		};
		if ((isOptionalType(v.ty) || (!initNarrowed && init != null && (isOptionalType(init.ty) || isPossiblyNullExpr(init)))) && optionalLocalIds.indexOf(v.id) < 0) {
			optionalLocalIds.push(v.id);
		}
		if (init != null) {
			switch (unwrapMeta(init).kind) {
				case EFunction(fn) if (SwiftType.isStdResultType(fn.retTy, view.symtab) || (fn.body != null && containsThrowingCall(fn.body))):
					if (throwingLocalIds.indexOf(v.id) < 0) {
						throwingLocalIds.push(v.id);
					}
				case _:
			}
		}
		var kw = (mutatedVarIds.indexOf(v.id) >= 0) ? "var" : "let";
		var tyText = types.of(v.ty);
		if (init == null) {
			return [pad + kw + " " + name + ": " + tyText];
		}
		switch (unwrapMeta(init).kind) {
			case ETypeExpr(fullName):
				return [pad + "typealias " + name + " = " + typeExpr(fullName)];
			case _:
		}
		if (isSwitchExpr(init)) {
			if (!isOptionalType(v.ty)) {
				optionalLocalIds.remove(v.id);
			}
			var out:Array<String> = [pad + "var " + name + ": " + tyText];
			appendAll(out, hoistValueToTargetLines(init, name, v.ty, false, indentLevel));
			return out;
		}
		if (SwiftType.isStdResultType(v.ty, view.symtab) && isResultReturningCall(init)) {
			if (SwiftType.stdResultParams(currentFuncReturnType, view.symtab) == null && !isLocalUsedAsResult(v.id, currentFuncBody)) {
				return [pad + kw + " " + name + " = " + expr(init)];
			}
			imports.runtime("BoringResult");
			imports.runtime("boringCapture");
			return [pad + kw + " " + name + ": " + tyText + " = boringCapture { " + expr(init) + " }"];
		}
		var destTy = (!isOptionalType(v.ty) && optionalLocalIds.indexOf(v.id) >= 0 && (isSortedMapGetCall(init) || SwiftDecl.paramComparedWithNull(currentFuncBody, v.id)))
			? TNull(v.ty)
			: v.ty;
		var initText = coerceToDest(init, destTy, DestinationRole.Assignment(name));
		if (initText == "[:]" && StringTools.startsWith(tyText, "[") && StringTools.contains(tyText, ":")) {
			initText = tyText + "()";
		}
		var smValTy = sortedMapArrayValueType(init);
		if (smValTy != null && SwiftArrayBoundary.isReadOnlyArray(v.ty, view.symtab) && !isOptionalType(destTy)) {
			var isSmGet = isSortedMapGetCall(init);
			if (isSmGet && !isOptionalType(v.ty) && initText != "nil" && !StringTools.endsWith(initText, "!")) {
				initText = initText + "!";
			}
			initText = "ReadOnlyArray(" + initText + ")";
			imports.runtime("ReadOnlyArray");
			optionalLocalIds.remove(v.id);
		}
		var initForcedNonOpt = !isOptionalType(v.ty) && StringTools.endsWith(initText, "!");
		if (initForcedNonOpt) {
			optionalLocalIds.remove(v.id);
		}
		var isOptInit = !initForcedNonOpt && isPossiblyNullExpr(init);
		var tyAnnot = (isOptInit && !isOptionalType(v.ty)) ? tyText + "?" : tyText;
		if (StringTools.startsWith(initText, "SortedMapTableBuilder(") && tyAnnot == "Any") {
			var inferredKV = inferSortedMapBuilderTypeArgs(v.id, currentFuncBody);
			if (inferredKV != null) {
				var openIdx = initText.indexOf("(");
				initText = "SortedMapTableBuilder<" + inferredKV.k + ", " + inferredKV.v + ">" + initText.substr(openIdx);
				return [pad + kw + " " + name + " = " + initText];
			}
			return [pad + kw + " " + name + " = " + initText];
		}
		var initUnwrapped = unwrapMeta(init);
		switch (initUnwrapped.kind) {
			case EIf(_, tBr, eBr) if (eBr != null):
				var tTy = IrQueries.follow(IrQueries.unwrapNull(tBr.ty, view.symtab), view.symtab);
				var eTy = IrQueries.follow(IrQueries.unwrapNull(eBr.ty, view.symtab), view.symtab);
				var ifaceTy:Null<IrType> = null;
				var ifaceName:Null<String> = null;
				switch ([tTy, eTy]) {
					case [TInterface(inName, _), TClass(cn, _)] if (implementedInterfacesOf(cn).indexOf(inName) >= 0):
						ifaceTy = tTy;
						ifaceName = inName;
					case [TClass(cn, _), TInterface(inName, _)] if (implementedInterfacesOf(cn).indexOf(inName) >= 0):
						ifaceTy = eTy;
						ifaceName = inName;
					case _:
				}
				if (ifaceTy != null && ifaceName != null) {
					var keepOpt = isOptionalType(v.ty) || isOptInit;
					var ifaceAnnot = "any " + SwiftType.resolveTypeName(ifaceName);
					if (keepOpt) {
						ifaceAnnot = "(" + ifaceAnnot + ")?";
					}
					var targetTy = keepOpt ? TNull(ifaceTy) : ifaceTy;
					var widenedInit = coerceToDest(init, targetTy, DestinationRole.Assignment(name));
					return [pad + kw + " " + name + ": " + ifaceAnnot + " = " + widenedInit];
				}
			case _:
		}
		var arrElems = arrayLiteralElements(init);
		if (arrElems != null && !SwiftArrayBoundary.isReadOnlyArray(v.ty, view.symtab)) {
			var commonIface = commonInterfaceOfElements(arrElems);
			if (commonIface != null) {
				var ifaceTy = "BoringArray<any " + SwiftType.resolveTypeName(commonIface) + ">";
				if (isOptionalType(v.ty)) {
					ifaceTy = ifaceTy + "?";
				}
				return [pad + kw + " " + name + ": " + ifaceTy + " = " + initText];
			}
		}
		if (initText == "nil" || isArrayLiteral(init) || needsExplicitTypeAnnotation(v.ty, init) || SwiftType.isStdResultType(v.ty, view.symtab) || (isOptInit && isMultiBranchExpr(init)) || (isOptionalType(v.ty) && StringTools.endsWith(initText, "!")) || StringTools.startsWith(initText, "SortedMapTableBuilder(")) {
			return [pad + kw + " " + name + ": " + tyAnnot + " = " + initText];
		}
		return [pad + kw + " " + name + " = " + initText];
	}

	function isSwitchExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): isSwitchExpr(inner);
			case ESwitch(_, _, _, _): true;
			case EBlock(stmts) if (stmts.length > 0): isSwitchExpr(stmts[stmts.length - 1]);
			case EIf(_, thenBranch, elseBranch) if (elseBranch != null):
				alwaysExits(thenBranch) || alwaysExits(elseBranch)
				|| isSwitchExpr(thenBranch) || isSwitchExpr(elseBranch);
			case _: false;
		};
	}

	function hoistValueToTargetLines(
		e:IrExpr,
		targetName:Null<String>,
		targetTy:Null<IrType>,
		isReturn:Bool,
		indentLevel:Int
	):Array<String> {
		var pad = indent(indentLevel);
		return switch (e.kind) {
			case EMeta(_, inner):
				hoistValueToTargetLines(inner, targetName, targetTy, isReturn, indentLevel);
			case EReturn(_), EThrow(_), EBreak, EContinue:
				stmtLines(e, indentLevel);
			case EBlock(stmts):
				var out:Array<String> = [];
				var pushedCount = 0;
				var i = 0;
				while (i < stmts.length) {
					var s = stmts[i];
					if (i == stmts.length - 1) {
						appendAll(out, hoistValueToTargetLines(s, targetName, targetTy, isReturn, indentLevel));
					} else {
						appendAll(out, stmtLines(s, indentLevel));
						var guardKeys = guardNonNullKeysAfter(s);
						if (guardKeys.length > 0) {
							pushedCount = pushedCount + pushNarrowed(guardKeys);
						}
					}
					i = i + 1;
				}
				popNarrowed(pushedCount);
				out;
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				switchStmtLinesWithTarget(subject, cases, defaultBody, isExhaustive, targetName, targetTy, isReturn, indentLevel);
			case EIf(cond, thenBranch, elseBranch) if (elseBranch != null):
				var out:Array<String> = [];
				var thenKeys:Array<String> = [];
				var elseKeys:Array<String> = [];
				collectNullCheckKeys(cond, true, thenKeys);
				collectNullCheckKeys(cond, false, elseKeys);
				var condText = boolCondText(cond);
		if (StringTools.startsWith(condText, "{") || StringTools.startsWith(condText, "try {")) {
			condText = "(" + condText + ")";
		}
		out.push(pad + "if " + condText + " {");
				var pt = pushNarrowed(thenKeys);
				appendAll(out, hoistValueToTargetLines(thenBranch, targetName, targetTy, isReturn, indentLevel + 1));
				popNarrowed(pt);
				out.push(pad + "} else {");
				var pe = pushNarrowed(elseKeys);
				appendAll(out, hoistValueToTargetLines(elseBranch, targetName, targetTy, isReturn, indentLevel + 1));
				popNarrowed(pe);
				out.push(pad + "}");
				out;
			case _:
				if (isReturn) {
					if (targetTy != null && SwiftType.isStdResultType(targetTy, view.symtab) && currentFuncReturnType != null && SwiftType.isStdResultType(currentFuncReturnType, view.symtab)) {
						emitReturnValue(e, indentLevel);
					} else {
						[pad + "return " + coerceToDest(e, targetTy, DestinationRole.Return("return"))];
					}
				} else if (targetName != null) {
					[pad + targetName + " = " + coerceToDest(e, targetTy, DestinationRole.Assignment(targetName))];
				} else {
					[pad + expr(e)];
				}
		};
	}

	function unwrapMeta(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	function bindEnumIndexSubjectIfNeeded(subject:IrExpr, pad:String, out:Array<String>):Bool {
		switch (unwrapMeta(subject).kind) {
			case EEnumIndex(inner):
				var unwrappedInner = unwrapMeta(inner);
				var shouldBind = isResultReturningCall(unwrappedInner) || switch (unwrappedInner.kind) {
					case ECall(_, _), ENew(_, _): true;
					case _: false;
				};
				if (shouldBind) {
					var rawInner = expr(inner);
					if (lookupEnumSubjectBinding(rawInner) == null) {
						var tmp = "_esw" + Std.string(tempCounter);
						tempCounter = tempCounter + 1;
						var captured = rawInner;
						var innerTyText = types.of(inner.ty);
						if ((SwiftType.isStdResultType(inner.ty, view.symtab)) && (isResultReturningCall(unwrappedInner) || StringTools.startsWith(rawInner, "try "))) {
							imports.runtime("BoringResult");
							imports.runtime("boringCapture");
							var capBody = StringTools.startsWith(rawInner, "try ") ? rawInner : "try " + rawInner;
							captured = "boringCapture { " + capBody + " } as " + innerTyText;
						} else {
							switch (IrQueries.follow(inner.ty, view.symtab)) {
								case TEnum(fn, _) if (SwiftType.isStdResultEnum(fn) && (isResultReturningCall(unwrappedInner) || StringTools.startsWith(rawInner, "try "))):
									imports.runtime("BoringResult");
									imports.runtime("boringCapture");
									var capBody = StringTools.startsWith(rawInner, "try ") ? rawInner : "try " + rawInner;
									captured = "boringCapture { " + capBody + " } as " + innerTyText;
								case _:
							}
						}
						out.push(pad + "let " + tmp + ": " + innerTyText + " = " + captured);
						activeEnumSubjectBindings.push({ raw: rawInner, tmp: tmp });
						return true;
					}
				}
			case _:
		}
		return false;
	}

	function switchStmtLinesWithTarget(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		isExhaustive:Bool,
		targetName:Null<String>,
		targetTy:Null<IrType>,
		isReturn:Bool,
		indentLevel:Int
	):Array<String> {
		var pad = indent(indentLevel);
		var out:Array<String> = [];
		var pushedEnumBinding = bindEnumIndexSubjectIfNeeded(subject, pad, out);
		var subjText = stripOuterParens(expr(subject));
		if (isStringType(IrQueries.unwrapNull(subject.ty, view.symtab))) {
			if (isOptionalType(subject.ty)) {
				subjText = "(" + subjText + ").map { String(decoding: $0, as: UTF16.self) }";
			} else {
				subjText = "String(decoding: " + subjText + ", as: UTF16.self)";
			}
		} else if (StringTools.startsWith(subjText, "{")) {
			subjText = "(" + subjText + ")";
		}
		out.push(pad + "switch " + subjText + " {");
		var i = 0;
		while (i < cases.length) {
			var c = cases[i];
			var labels:Array<String> = [];
			var vi = 0;
			while (vi < c.values.length) {
				labels.push(switchPattern(c.values[vi], subject.ty));
				vi = vi + 1;
			}
			out.push(pad + "case " + labels.join(", ") + ":");
			var bodyLines = hoistValueToTargetLines(c.body, targetName, targetTy, isReturn, indentLevel + 1);
			if (bodyLines.length == 0) {
				out.push(indent(indentLevel + 1) + "break");
			} else {
				appendAll(out, bodyLines);
			}
			i = i + 1;
		}
		var isEnumIndexSubj = switch (subject.kind) {
			case EEnumIndex(_): true;
			case _: false;
		};
		if (defaultBody != null) {
			out.push(pad + "default:");
			var defLines = hoistValueToTargetLines(defaultBody, targetName, targetTy, isReturn, indentLevel + 1);
			if (defLines.length == 0) {
				out.push(indent(indentLevel + 1) + "break");
			} else {
				appendAll(out, defLines);
			}
		} else if (!isExhaustive || isEnumIndexSubj) {
			out.push(pad + "default:");
			out.push(indent(indentLevel + 1) + (isEnumIndexSubj ? "Swift.fatalError(\"unreachable enum index\")" : "break"));
		}
		out.push(pad + "}");
		if (pushedEnumBinding) {
			activeEnumSubjectBindings.pop();
		}
		return out;
	}

	function matchOptionalLocalNotNull(cond:IrExpr):Null<IrVar> {
		var c = unwrapMeta(cond);
		return switch (c.kind) {
			case EBinOp(BONotEq, lhs, rhs):
				var subj = if (isNullLiteral(rhs)) unwrapMetaAndCast(lhs) else if (isNullLiteral(lhs)) unwrapMetaAndCast(rhs) else null;
				if (subj == null) return null;
				switch (subj.kind) {
					case ELocal(v) if (isOptionalType(v.ty) || optionalLocalIds.indexOf(v.id) >= 0): v;
					case _: null;
				}
			case _: null;
		};
	}

	function exprAssignsLocal(e:IrExpr, varId:Int):Bool {
		var cur = unwrapMeta(e);
		return switch (cur.kind) {
			case EBinOp(BOAssign, lhs, rhs):
				var hit = switch (unwrapMetaAndCast(lhs).kind) {
					case ELocal(v): v.id == varId;
					case _: false;
				};
				hit || exprAssignsLocal(rhs, varId);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprAssignsLocal(stmts[i], varId)) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, el):
				exprAssignsLocal(c, varId) || exprAssignsLocal(t, varId) || (el != null && exprAssignsLocal(el, varId));
			case EWhile(c, b, _):
				exprAssignsLocal(c, varId) || exprAssignsLocal(b, varId);
			case ERangeFor(_, a, b, body):
				exprAssignsLocal(a, varId) || exprAssignsLocal(b, varId) || exprAssignsLocal(body, varId);
			case ESwitch(s, cases, def, _):
				if (exprAssignsLocal(s, varId)) return true;
				var i = 0;
				while (i < cases.length) {
					if (exprAssignsLocal(cases[i].body, varId)) return true;
					i = i + 1;
				}
				def != null && exprAssignsLocal(def, varId);
			case ECall(callee, args):
				if (exprAssignsLocal(callee, varId)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprAssignsLocal(args[i], varId)) return true;
					i = i + 1;
				}
				false;
			case EReturn(v):
				v != null && exprAssignsLocal(v, varId);
			case EVar(_, init):
				init != null && exprAssignsLocal(init, varId);
			case _: false;
		};
	}

	function ifStmtLines(cond:IrExpr, thenBranch:IrExpr, elseBranch:Null<IrExpr>, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		var out:Array<String> = [];
		var thenKeys:Array<String> = [];
		var elseKeys:Array<String> = [];
		collectNullCheckKeys(cond, true, thenKeys);
		collectNullCheckKeys(cond, false, elseKeys);
		var shadowVar = matchOptionalLocalNotNull(cond);
		var pushedShadow = false;
		if (shadowVar != null && ifLetShadowedIds.indexOf(shadowVar.id) < 0 && !exprAssignsLocal(thenBranch, shadowVar.id)) {
			var sName = localNameOf(shadowVar);
			out.push(pad + "if let " + sName + " = " + sName + " {");
			ifLetShadowedIds.push(shadowVar.id);
			pushedShadow = true;
		} else {
			var condText = boolCondText(cond);
			if (StringTools.startsWith(condText, "{") || StringTools.startsWith(condText, "try {")) {
				condText = "(" + condText + ")";
			}
			out.push(pad + "if " + condText + " {");
		}
		var pt = pushNarrowed(thenKeys);
		appendAll(out, blockBodyLines(thenBranch, indentLevel + 1, false));
		popNarrowed(pt);
		if (pushedShadow && shadowVar != null) {
			var sIdx = ifLetShadowedIds.indexOf(shadowVar.id);
			if (sIdx >= 0) ifLetShadowedIds.splice(sIdx, 1);
		}
		if (elseBranch != null) {
			var pe = pushNarrowed(elseKeys);
			switch (elseBranch.kind) {
				case EIf(subCond, subThen, subElse):
					var nested = ifStmtLines(subCond, subThen, subElse, indentLevel);
					if (nested.length > 0) {
						nested[0] = pad + "} else " + StringTools.ltrim(nested[0]);
						appendAll(out, nested);
					}
				case _:
					out.push(pad + "} else {");
					appendAll(out, blockBodyLines(elseBranch, indentLevel + 1, false));
					out.push(pad + "}");
			}
			popNarrowed(pe);
		} else {
			out.push(pad + "}");
		}
		return out;
	}

	function rangeForStmtLines(iterVar:IrVar, startExpr:IrExpr, endExpr:IrExpr, body:IrExpr, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		var name = SwiftNameEscape.escape(iterVar.name);
		bindLocalName(iterVar, name);
		var startText = isLengthFieldExpr(startExpr) ? "Int32(" + expr(startExpr) + ")" : expr(startExpr);
		var endText = isLengthFieldExpr(endExpr) ? "Int32(" + expr(endExpr) + ")" : expr(endExpr);
		if (isIntLiteralExpr(startExpr) && isIntLiteralExpr(endExpr) && !StringTools.startsWith(startText, "Int32(")) {
			startText = "Int32(" + startText + ")";
		}
		var out:Array<String> = [];
		out.push(pad + "for " + name + " in stride(from: " + startText + ", to: " + endText + ", by: 1) {");
		appendAll(out, blockBodyLines(body, indentLevel + 1, false));
		out.push(pad + "}");
		return out;
	}

	function whileStmtLines(cond:IrExpr, body:IrExpr, isDoWhile:Bool, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		var out:Array<String> = [];
		if (isDoWhile) {
			out.push(pad + "repeat {");
			appendAll(out, blockBodyLines(body, indentLevel + 1, false));
			out.push(pad + "} while " + stripOuterParens(expr(cond)));
		} else {
			out.push(pad + "while " + stripOuterParens(expr(cond)) + " {");
			appendAll(out, blockBodyLines(body, indentLevel + 1, false));
			out.push(pad + "}");
		}
		return out;
	}

	function switchStmtLines(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		isExhaustive:Bool,
		indentLevel:Int,
		isValue:Bool = false
	):Array<String> {
		var pad = indent(indentLevel);
		var out:Array<String> = [];
		var pushedEnumBinding = bindEnumIndexSubjectIfNeeded(subject, pad, out);
		var subjText = stripOuterParens(expr(subject));
		if (isStringType(IrQueries.unwrapNull(subject.ty, view.symtab))) {
			if (isOptionalType(subject.ty)) {
				subjText = "(" + subjText + ").map { String(decoding: $0, as: UTF16.self) }";
			} else {
				subjText = "String(decoding: " + subjText + ", as: UTF16.self)";
			}
		} else if (StringTools.startsWith(subjText, "{")) {
			subjText = "(" + subjText + ")";
		}
		out.push(pad + "switch " + subjText + " {");
		var i = 0;
		while (i < cases.length) {
			var c = cases[i];
			var labels:Array<String> = [];
			var vi = 0;
			while (vi < c.values.length) {
				labels.push(switchPattern(c.values[vi], subject.ty));
				vi = vi + 1;
			}
			out.push(pad + "case " + labels.join(", ") + ":");
			var bodyLines = blockBodyLines(c.body, indentLevel + 1, isValue);
			if (bodyLines.length == 0) {
				out.push(indent(indentLevel + 1) + "break");
			} else {
				appendAll(out, bodyLines);
			}
			i = i + 1;
		}
		var isEnumIndexSubj = switch (unwrapMeta(subject).kind) {
			case EEnumIndex(_): true;
			case _: false;
		};
		if (defaultBody != null) {
			out.push(pad + "default:");
			var defLines = blockBodyLines(defaultBody, indentLevel + 1, isValue);
			if (defLines.length == 0) {
				out.push(indent(indentLevel + 1) + "break");
			} else {
				appendAll(out, defLines);
			}
		} else if (!isExhaustive || isEnumIndexSubj) {
			out.push(pad + "default:");
			out.push(indent(indentLevel + 1) + (isEnumIndexSubj ? "Swift.fatalError(\"unreachable enum index\")" : "break"));
		}
		out.push(pad + "}");
		if (pushedEnumBinding) {
			activeEnumSubjectBindings.pop();
		}
		return out;
	}

	function switchPattern(pattern:IrExpr, subjectTy:IrType):String {
		return switch (pattern.kind) {
			case ELocal(v):
				"let " + SwiftNameEscape.escape(v.name);
			case EConst(ICInt(n)):
				Std.string(n);
			case EConst(ICString(s)):
				quoteSwiftString(s);
			case EConst(ICBool(b)):
				b ? "true" : "false";
			case EConst(ICNull):
				"nil";
			case EField(_, fieldName, _):
				"." + SwiftNameEscape.escape(SwiftDecl.lowerFirst(fieldName));
			case ECall(callee, args):
				var ctorName = switch (callee.kind) {
					case EField(_, name, _): "." + SwiftNameEscape.escape(SwiftDecl.lowerFirst(name));
					case _: expr(callee);
				};
				if (args.length == 0) {
					ctorName;
				} else {
					var argPats:Array<String> = [];
					var ai = 0;
					while (ai < args.length) {
						argPats.push(switchPattern(args[ai], args[ai].ty));
						ai = ai + 1;
					}
					ctorName + "(" + argPats.join(", ") + ")";
				}
			case EMeta(_, inner):
				switchPattern(inner, subjectTy);
			case EEnumIndex(inner):
				switch (inner.kind) {
					case EConst(ICInt(n)): Std.string(n);
					case _: switchPattern(inner, subjectTy);
				}
			case _:
				expr(pattern);
		};
	}

	function tryStmtLines(body:IrExpr, catches:Array<IrCatch>, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		var out:Array<String> = [];
		out.push(pad + "do {");
		appendAll(out, blockBodyLines(body, indentLevel + 1, false));
		var i = 0;
		while (i < catches.length) {
			var c = catches[i];
			var vName = SwiftNameEscape.escape(c.local.name);
			bindLocalName(c.local, vName);
			var isCatchAll = switch (IrQueries.follow(c.local.ty, view.symtab)) {
				case TAbstract(fullName, _, _) if (fullName == "Dynamic" || fullName == "Any"): true;
				case TClass(fullName, _) if (fullName == "haxe.Exception"): true;
				case _: false;
			};
			if (isCatchAll) {
				out.push(pad + "} catch let " + vName + " {");
			} else {
				out.push(pad + "} catch let " + vName + " as " + types.of(c.local.ty) + " {");
			}
			appendAll(out, blockBodyLines(c.body, indentLevel + 1, false));
			i = i + 1;
		}
		out.push(pad + "}");
		return out;
	}

	function throwStmtLines(value:IrExpr, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		var needsWrap = switch (IrQueries.follow(value.ty, view.symtab)) {
			case TString, TInt(_), TFloat(_), TBool: true;
			case _: false;
		};
		if (needsWrap) {
			imports.runtime("BoringThrownErr");
			var origin = currentModule + (currentClass != null ? "." + currentClass.name : "");
			return [pad + "throw BoringThrownErr(payload: " + expr(value) + ", origin: " + quoteSwiftString(origin) + ")"];
		}
		return [pad + "throw " + expr(value)];
	}

	// ------------------------------------------------------------------
	// Expression emission
	// ------------------------------------------------------------------

	function expr(e:IrExpr):String {
		return switch (e.kind) {
			case EConst(c):
				constExpr(c, e);
			case ELocal(v):
				var name = localNameOf(v);
				if (!suppressNarrowing && (isOptionalType(v.ty) || optionalLocalIds.indexOf(v.id) >= 0)) {
					if (ifLetShadowedIds.indexOf(v.id) >= 0) {
						return name;
					}
					var key = nonNullKeyOf(e);
					if (key != null && narrowedNonNullKeys.indexOf(key) >= 0) {
						return name + "!";
					}
				}
				var vtAbs = valueTypeAbstractOf(v.ty);
				if (vtAbs != null && !isVoidType(e.ty) && !isOptionalType(e.ty) && valueTypeAbstractOf(e.ty) == null) {
					var vtField = valueTypeFieldName(vtAbs);
					if (vtField != null) {
						return name + "." + vtField;
					}
				}
				name;
			case EArray(target, index):
				var prevSupArr = suppressNarrowing;
				suppressNarrowing = false;
				var idxText = expr(index);
				if (isIntType(index.ty) && !isLengthFieldExpr(index)) {
					idxText = "Int(" + idxText + ")";
				} else if (isOptionalType(index.ty) && isIntType(IrQueries.unwrapNull(index.ty, view.symtab))) {
					var unwrapped = (isIfLetShadowed(index) || StringTools.endsWith(idxText, "!")) ? idxText : idxText + "!";
					idxText = "Int(" + unwrapped + ")";
				}
				var arrText = expr(target);
				var unwrappedArrTarget = unwrapMeta(target);
				var arrOpt = !isIfLetShadowed(unwrappedArrTarget) && (isOptionalType(target.ty) || switch (unwrappedArrTarget.kind) {
					case ELocal(v): optionalLocalIds.indexOf(v.id) >= 0;
					case _: false;
				});
				if (arrOpt && !StringTools.endsWith(arrText, "!")) {
					arrText = arrText + "!";
				}
				suppressNarrowing = prevSupArr;
				arrText + "[" + idxText + "]";
			case EBinOp(op, lhs, rhs):
				binOpExpr(op, lhs, rhs, e);
			case EUnOp(op, isPostfix, operand):
				unOpExpr(op, isPostfix, operand);
			case EField(target, fieldName, isStatic):
				fieldExpr(target, fieldName, isStatic, e);
			case ETypeExpr(fullName):
				typeExpr(fullName);
			case ECall(callee, args):
				callExpr(callee, args, e);
			case ENew(classFullName, typeParams, args):
				newExpr(classFullName, typeParams, args, e);
			case EFunction(func):
				functionExpr(func, e);
			case EVar(v, init):
				varExprInline(v, init);
			case EBlock(stmts):
				blockExpr(stmts, e);
			case EIf(cond, thenBranch, elseBranch):
				ifExpr(cond, thenBranch, elseBranch, e);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				iife(rangeForStmtLines(iterVar, startExpr, endExpr, body, 1), isVoidType(e.ty), containsThrowingCall(e));
			case EWhile(cond, body, isDoWhile):
				iife(whileStmtLines(cond, body, isDoWhile, 1), isVoidType(e.ty), containsThrowingCall(e));
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				var isVoidSw = isVoidType(e.ty);
				var swRetTy = isVoidSw ? null : types.of(e.ty);
				var savedRetTy = currentFuncReturnType;
				if (!isVoidSw) {
					currentFuncReturnType = e.ty;
				}
				var swLines = switchStmtLines(subject, cases, defaultBody, isExhaustive, 1, !isVoidSw);
				currentFuncReturnType = savedRetTy;
				iife(swLines, isVoidSw, containsThrowingCall(e), swRetTy);
			case ETry(body, catches):
				iife(tryStmtLines(body, catches, 1), isVoidType(e.ty), false);
			case EReturn(value):
				value == null ? "return" : "return " + expr(value);
			case EBreak:
				"break";
			case EContinue:
				"continue";
			case EThrow(value):
				"throw " + expr(value);
			case ECast(inner, targetTy, castKind):
				castExpr(inner, targetTy, castKind);
			case EArrayDecl(elements):
				arrayDeclExpr(elements, e.ty);
			case EObjectDecl(typeId, fields):
				objectDeclExpr(typeId, fields, e.ty);
			case EMeta(_, inner):
				expr(inner);
			case EEnumIndex(inner):
				enumIndexExpr(inner);
			case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
				enumParamExpr(inner, enumFullName, ctorName, paramIndex, e.ty);
		};
	}

	function constExpr(c:IrConst, e:IrExpr):String {
		return switch (c) {
			case ICInt(n):
				if (isFloatLeafType(e.ty) && e.floatRole == FloatRole.FRValue) {
					n + ".0";
				} else if ((n : Float) > 2147483647.0 || (n : Float) < -2147483648.0) {
					"Int32(bitPattern: " + Std.string(n) + ")";
				} else {
					Std.string(n);
				}
			case ICFloat(s):
				normalizeFloatLiteral(s);
			case ICString(s):
				stringLiteralExpr(s);
			case ICBool(b):
				b ? "true" : "false";
			case ICNull:
				"nil";
			case ICThis:
				valueTypeReceiverName.length > 0 ? valueTypeReceiverName : "self";
			case ICSuper:
				"super";
		};
	}

	function binOpExpr(op:IrBinOp, lhs:IrExpr, rhs:IrExpr, whole:IrExpr):String {
		return switch (op) {
			case BOAdd:
				if (isStringType(whole.ty) || isStringType(lhs.ty) || isStringType(rhs.ty)) {
					var concatParts:Array<IrExpr> = [];
					collectStringConcatParts(whole, concatParts);
					if (concatParts.length >= 4) {
						var renderedParts:Array<String> = [];
						var ci = 0;
						while (ci < concatParts.length) {
							renderedParts.push(stringConcatPart(concatParts[ci]));
							ci = ci + 1;
						}
						"([" + renderedParts.join(", ") + "] as [[UInt16]]).flatMap { $0 }";
					} else {
						stringConcatPart(lhs) + " + " + stringConcatPart(rhs);
					}
				} else {
					renderBinNumeric("+", lhs, rhs, whole);
				}
			case BOSub:
				renderBinNumeric("-", lhs, rhs, whole);
			case BOMul:
				renderBinNumeric("*", lhs, rhs, whole);
			case BODiv:
				var lText = isIntType(lhs.ty) ? intToFloatText(expr(lhs)) : expr(lhs);
				var rText = isIntType(rhs.ty) ? intToFloatText(expr(rhs)) : expr(rhs);
				"(" + lText + " / " + rText + ")";
			case BOMod:
				if (isFloatLeafType(lhs.ty) || isFloatLeafType(rhs.ty)) {
					imports.foundation();
					"fmod(Double(" + expr(lhs) + "), Double(" + expr(rhs) + "))";
				} else {
					"(" + expr(lhs) + " % " + expr(rhs) + ")";
				}
			case BOAssign:
				var prevSup = suppressNarrowing;
				suppressNarrowing = true;
				var lhsText = expr(lhs);
				suppressNarrowing = prevSup;
				lhsText + " = " + coerceToDest(rhs, lhs.ty, DestinationRole.Assignment("assign"));
			case BOAssignOp(innerOp):
				var prevSup = suppressNarrowing;
				suppressNarrowing = true;
				var lhsText = expr(lhs);
				suppressNarrowing = prevSup;
				var sym = assignOpSymbol(innerOp);
				if (sym != null) {
					if (innerOp == BOAdd && isStringType(lhs.ty) && !isStringType(rhs.ty)) {
						lhsText + " += " + stringConcatPart(rhs);
					} else {
						lhsText + " " + sym + "= " + expr(rhs);
					}
				} else {
					lhsText + " = " + binOpExpr(innerOp, lhs, rhs, whole);
				}
			case BOEq:
				renderEquality(lhs, rhs, false);
			case BONotEq:
				renderEquality(lhs, rhs, true);
			case BOLt:
				renderOrderedCmp("<", lhs, rhs);
			case BOLtEq:
				renderOrderedCmp("<=", lhs, rhs);
			case BOGt:
				renderOrderedCmp(">", lhs, rhs);
			case BOGtEq:
				renderOrderedCmp(">=", lhs, rhs);
			case BOAnd:
				"(" + unwrapOptExpr(lhs) + " & " + unwrapOptExpr(rhs) + ")";
			case BOOr:
				"(" + unwrapOptExpr(lhs) + " | " + unwrapOptExpr(rhs) + ")";
			case BOXor:
				"(" + unwrapOptExpr(lhs) + " ^ " + unwrapOptExpr(rhs) + ")";
			case BOBoolAnd:
				var liftAnd = suppressResultPropTryDepth == 0 && (containsResultProp(lhs) || containsResultProp(rhs) || containsThrowingCall(lhs) || containsThrowingCall(rhs));
				if (liftAnd) {
					suppressResultPropTryDepth = suppressResultPropTryDepth + 1;
				}
				var lhsText = boolCondText(lhs);
				switch (unwrapMeta(lhs).kind) {
					case EBinOp(BOBoolOr, _, _): lhsText = "(" + lhsText + ")";
					case _:
				}
				var keys:Array<String> = [];
				collectNullCheckKeys(lhs, true, keys);
				var pushed = pushNarrowed(keys);
				var rhsText = boolCondText(rhs);
				switch (unwrapMeta(rhs).kind) {
					case EBinOp(BOBoolOr, _, _): rhsText = "(" + rhsText + ")";
					case _:
				}
				popNarrowed(pushed);
				if (liftAnd) {
					suppressResultPropTryDepth = suppressResultPropTryDepth - 1;
				}
				if (liftAnd) {
					if (StringTools.startsWith(lhsText, "try ")) lhsText = lhsText.substr(4);
					if (StringTools.startsWith(rhsText, "try ")) rhsText = rhsText.substr(4);
				}
				var andPrefix = liftAnd ? "try " : "";
				andPrefix + "(" + lhsText + " && " + rhsText + ")";
			case BOBoolOr:
				var liftOr = suppressResultPropTryDepth == 0 && (containsResultProp(lhs) || containsResultProp(rhs) || containsThrowingCall(lhs) || containsThrowingCall(rhs));
				if (liftOr) {
					suppressResultPropTryDepth = suppressResultPropTryDepth + 1;
				}
				var lhsText = boolCondText(lhs);
				var keys:Array<String> = [];
				collectNullCheckKeys(lhs, false, keys);
				var pushed = pushNarrowed(keys);
				var rhsText = boolCondText(rhs);
				popNarrowed(pushed);
				if (liftOr) {
					suppressResultPropTryDepth = suppressResultPropTryDepth - 1;
				}
				if (liftOr) {
					if (StringTools.startsWith(lhsText, "try ")) lhsText = lhsText.substr(4);
					if (StringTools.startsWith(rhsText, "try ")) rhsText = rhsText.substr(4);
				}
				var orPrefix = liftOr ? "try " : "";
				orPrefix + "(" + lhsText + " || " + rhsText + ")";
			case BOShl:
				"(" + unwrapOptExpr(lhs) + " << " + unwrapOptExpr(rhs) + ")";
			case BOShr:
				"(" + unwrapOptExpr(lhs) + " >> " + unwrapOptExpr(rhs) + ")";
			case BOUShr:
				"Int32(bitPattern: UInt32(bitPattern: " + unwrapOptExpr(lhs) + ") >> " + unwrapOptExpr(rhs) + ")";
			case BOInterval:
				expr(lhs) + "..<" + expr(rhs);
			case BOArrow:
				"(" + expr(lhs) + ": " + expr(rhs) + ")";
		};
	}

	function renderBinNumeric(sym:String, lhs:IrExpr, rhs:IrExpr, whole:IrExpr):String {
		var lText = expr(lhs);
		var rText = expr(rhs);
		if (isOptionalExpr(lhs) && !StringTools.endsWith(lText, "!") && lText != "nil") {
			lText = lText + "!";
		}
		if (isOptionalExpr(rhs) && !StringTools.endsWith(rText, "!") && rText != "nil") {
			rText = rText + "!";
		}
		if (isFloatLeafType(whole.ty)) {
			if (isIntType(lhs.ty)) {
				lText = intToFloatText(lText);
			}
			if (isIntType(rhs.ty)) {
				rText = intToFloatText(rText);
			}
		} else if (isIntType(whole.ty)) {
			if (isLengthFieldExpr(lhs)) {
				lText = "Int32(" + lText + ")";
			}
			if (isLengthFieldExpr(rhs)) {
				rText = "Int32(" + rText + ")";
			}
			if (isIntType(lhs.ty) && isIntType(rhs.ty)) {
				if (sym == "+") {
					imports.runtime("BoringArray");
					return "boringAdd(" + lText + ", " + rText + ")";
				}
				if (sym == "-") {
					imports.runtime("BoringArray");
					return "boringSub(" + lText + ", " + rText + ")";
				}
				if (sym == "*") {
					imports.runtime("BoringArray");
					return "boringMul(" + lText + ", " + rText + ")";
				}
			}
		}
		return "(" + lText + " " + sym + " " + rText + ")";
	}

	function isOptionalExpr(e:IrExpr):Bool {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: break;
			}
		}
		switch (cur.kind) {
			case EIf(cond, thenBranch, elseBranch) if (elseBranch != null):
				var thenKeys:Array<String> = [];
				var elseKeys:Array<String> = [];
				collectNullCheckKeys(cond, true, thenKeys);
				collectNullCheckKeys(cond, false, elseKeys);
				var pt = pushNarrowed(thenKeys);
				var thenOpt = isOptionalExpr(thenBranch);
				popNarrowed(pt);
				var pe = pushNarrowed(elseKeys);
				var elseOpt = isOptionalExpr(elseBranch);
				popNarrowed(pe);
				return thenOpt || elseOpt;
			case _:
		}
		if (!suppressNarrowing) {
			var key = nonNullKeyOf(cur);
			if (key != null && narrowedNonNullKeys.indexOf(key) >= 0) {
				return false;
			}
		}
		if (isOptionalType(cur.ty)) return true;
		return switch (cur.kind) {
			case ELocal(v): optionalLocalIds.indexOf(v.id) >= 0;
			case EField(target, "value", false) if (SwiftInterop.isOutParam(target.ty, view.symtab)):
				switch (IrQueries.follow(target.ty, view.symtab)) {
					case TClass(_, params) | TAbstract(_, params, _) if (params.length == 1): isOptionalType(params[0]);
					case _: false;
				}
			case ECall(callee, _):
				switch (unwrapMeta(callee).kind) {
					case EField(target, "charCodeAt", _): isStringType(IrQueries.unwrapNull(target.ty, view.symtab));
					case EField(target, "get", _):
						switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
							case TClass(fn, _):
								fn == "std.SortedMap" || fn == "SortedMap" || fn == "std.SortedMapTable" || fn == "SortedMapTable" || fn == "runtime.SortedTable.SortedMapTable" || fn == "runtime.SortedMapTable"
								|| fn == "haxe.ds.StringMap" || fn == "haxe.ds.IntMap" || fn == "haxe.ds.ObjectMap" || fn == "Map";
							case TAbstract(fn, _, _):
								fn == "std.SortedMap" || fn == "SortedMap" || fn == "Map" || fn == "haxe.ds.Map";
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
	}

	function unwrapOptExpr(e:IrExpr):String {
		var text = expr(e);
		if (isOptionalExpr(e) && !isIfLetShadowed(e) && !StringTools.endsWith(text, "!") && text != "nil") {
			return text + "!";
		}
		return text;
	}

	function boolCondText(cond:IrExpr):String {
		var text = stripOuterParens(expr(cond));
		if (isOptionalExpr(cond) && !StringTools.endsWith(text, "!") && text != "nil") {
			return "(" + text + " == true)";
		}
		switch (IrQueries.follow(IrQueries.unwrapNull(cond.ty, view.symtab), view.symtab)) {
			case TInterface(_, _):
				return "((" + text + " as AnyObject?) != nil)";
			case _:
		}
		return text;
	}

	function exprContainsFloat(e:IrExpr):Bool {
		var cur = unwrapMeta(e);
		switch (IrQueries.follow(IrQueries.unwrapNull(cur.ty, view.symtab), view.symtab)) {
			case TFloat(_): return true;
			case _:
		}
		return switch (cur.kind) {
			case EConst(ICFloat(_)): true;
			case ELocal(v):
				isFloatLeafType(IrQueries.unwrapNull(v.ty, view.symtab)) || localInitContainsFloat(v.id, currentFuncBody);
			case ECast(inner, _, _): exprContainsFloat(inner);
			case EBinOp(_, lhs, rhs): exprContainsFloat(lhs) || exprContainsFloat(rhs);
			case EUnOp(_, _, op): exprContainsFloat(op);
			case ECall(callee, _):
				switch (unwrapMeta(callee).kind) {
					case EField(t, name, _) if (name == "floor" || name == "ceil" || name == "round" || name == "fmod" || name == "abs" || name == "sqrt"):
						switch (unwrapMeta(t).kind) {
							case ETypeExpr("Math"): true;
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
	}

	function localInitContainsFloat(varId:Int, body:Null<IrExpr>):Bool {
		if (body == null) return false;
		var found = false;
		function walk(n:IrExpr):Void {
			if (found || n == null) return;
			switch (n.kind) {
				case EVar(lv, init) if (lv.id == varId && init != null):
					switch (unwrapMeta(init).kind) {
						case ECall(c, _):
							switch (unwrapMeta(c).kind) {
								case EField(t, name, _) if (name == "floor" || name == "ceil" || name == "round" || name == "fmod" || name == "abs" || name == "sqrt"):
									switch (unwrapMeta(t).kind) {
										case ETypeExpr("Math"): found = true;
										case _:
									}
								case _:
							}
						case EConst(ICFloat(_)): found = true;
						case _:
					}
				case EBlock(stmts): for (s in stmts) walk(s);
				case EWhile(c, b, _): walk(c); walk(b);
				case ERangeFor(_, s, e, b): walk(s); walk(e); walk(b);
				case EIf(c, t, el): walk(c); walk(t); if (el != null) walk(el);
				case ESwitch(subj, cases, def, _):
					walk(subj);
					for (cs in cases) walk(cs.body);
					if (def != null) walk(def);
				case ETry(b, catches):
					walk(b);
					for (ct in catches) walk(ct.body);
				case _:
			}
		}
		walk(body);
		return found;
	}

	function renderOrderedCmp(sym:String, lhs:IrExpr, rhs:IrExpr):String {
		var lText = expr(lhs);
		var rText = expr(rhs);
		if (isStringType(lhs.ty) && isStringType(rhs.ty)) {
			return switch (sym) {
				case "<": lText + ".lexicographicallyPrecedes(" + rText + ")";
				case "<=": "!" + rText + ".lexicographicallyPrecedes(" + lText + ")";
				case ">": rText + ".lexicographicallyPrecedes(" + lText + ")";
				case ">=": "!" + lText + ".lexicographicallyPrecedes(" + rText + ")";
				case _: "(" + lText + " " + sym + " " + rText + ")";
			};
		}
		var lOpt = isOptionalExpr(lhs) && !StringTools.endsWith(lText, "!");
		var rOpt = isOptionalExpr(rhs) && !StringTools.endsWith(rText, "!");
		if (lOpt && !rOpt) {
			return "((" + lText + ").map { $0 " + sym + " " + rText + " } ?? false)";
		}
		if (!lOpt && rOpt) {
			return "((" + rText + ").map { " + lText + " " + sym + " $0 } ?? false)";
		}
		if (lOpt && rOpt) {
			return "({ let _l = " + lText + "; let _r = " + rText + "; return _l != nil && _r != nil && (_l! " + sym + " _r!) }())";
		}
		return "(" + lText + " " + sym + " " + rText + ")";
	}

	function resolveEnumCtorAgainstType(e:IrExpr, otherTy:IrType):Null<String> {
		var ctorName = switch (unwrapMeta(e).kind) {
			case ETypeExpr(name) if (name.indexOf(".") < 0): name;
			case _: return null;
		};
		var otherFollowed = IrQueries.follow(IrQueries.unwrapNull(otherTy, view.symtab), view.symtab);
		var en = switch (otherFollowed) {
			case TEnum(enumName, _): view.symtab.findEnum(enumName);
			case _: null;
		};
		if (en == null) return null;
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].name == ctorName) {
				return "." + SwiftNameEscape.escape(SwiftDecl.lowerFirst(ctorName));
			}
			i = i + 1;
		}
		return null;
	}

	function renderEquality(lhs:IrExpr, rhs:IrExpr, negate:Bool):String {
		var op = negate ? "!=" : "==";
		var isNullCmp = isNullLiteral(lhs) || isNullLiteral(rhs);
		if (!isNullCmp && (types.usesIdentityEquality(lhs.ty) || types.usesIdentityEquality(rhs.ty))) {
			op = negate ? "!==" : "===";
		}
		if (isNullCmp) {
			var subject = isNullLiteral(lhs) ? rhs : lhs;
			// An 'if let x = x' guard has already shadowed this local to a
			// non-optional binding in Swift; comparing it to nil is a
			// compile-time error ("comparing non-optional value to nil").
			if (isIfLetShadowed(subject)) {
				return negate ? "true" : "false";
			}
			var prevSup = suppressNarrowing;
			suppressNarrowing = true;
			var lText = expr(lhs);
			var rText = expr(rhs);
			suppressNarrowing = prevSup;
			return "(" + wrapTryExpr(lText) + " " + op + " " + wrapTryExpr(rText) + ")";
		}
		var lEnum = resolveEnumCtorAgainstType(lhs, rhs.ty);
		var rEnum = resolveEnumCtorAgainstType(rhs, lhs.ty);
		var lText = lEnum != null ? lEnum : wrapTryExpr(expr(lhs));
		var rText = rEnum != null ? rEnum : wrapTryExpr(expr(rhs));
		if (isIntType(lhs.ty) && isFloatLeafType(rhs.ty)) {
			lText = intToFloatText(lText);
		} else if (isFloatLeafType(lhs.ty) && isIntType(rhs.ty)) {
			rText = intToFloatText(rText);
		}
		return "(" + lText + " " + op + " " + rText + ")";
	}

	function wrapTryExpr(s:String):String {
		return StringTools.startsWith(s, "try ") ? "(" + s + ")" : s;
	}

	function isNarrowedLocalRead(e:IrExpr):Bool {
		var cur = unwrapMetaAndCast(e);
		return switch (cur.kind) {
			case ELocal(v):
				var key = nonNullKeyOf(cur);
				key != null && narrowedNonNullKeys.indexOf(key) >= 0 && (isOptionalType(v.ty) || optionalLocalIds.indexOf(v.id) >= 0);
			case _: false;
		};
	}

	function narrowedLocalText(e:IrExpr):String {
		var cur = unwrapMetaAndCast(e);
		return switch (cur.kind) {
			case ELocal(v):
				var name = localNameOf(v);
				if (ifLetShadowedIds.indexOf(v.id) >= 0) {
					name;
				} else {
					StringTools.endsWith(name, "!") ? name : name + "!";
				}
			case _:
				expr(e);
		};
	}

	function isIfLetShadowed(e:IrExpr):Bool {
		var cur = unwrapMeta(e);
		return switch (cur.kind) {
			case ELocal(v): ifLetShadowedIds.indexOf(v.id) >= 0;
			case _: false;
		};
	}

	function containsResultProp(e:IrExpr):Bool {
		var cur = unwrapMeta(e);
		return switch (cur.kind) {
			case EConst(_), ELocal(_), ETypeExpr(_), EBreak, EContinue, ETry(_, _), EFunction(_):
				false;
			case ECall(callee, args):
				if (isResultReturningCall(cur)) {
					return true;
				}
				if (containsResultProp(callee)) {
					return true;
				}
				var i = 0;
				while (i < args.length) {
					if (containsResultProp(args[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EBinOp(_, lhs, rhs):
				containsResultProp(lhs) || containsResultProp(rhs);
			case EUnOp(_, _, operand):
				containsResultProp(operand);
			case EField(target, _, _):
				containsResultProp(target);
			case EArray(target, index):
				containsResultProp(target) || containsResultProp(index);
			case EIf(cond, thenBranch, elseBranch):
				containsResultProp(cond) || containsResultProp(thenBranch) || (elseBranch != null && containsResultProp(elseBranch));
			case ECast(inner, _, _):
				containsResultProp(inner);
			case EBlock(exprs):
				var i = 0;
				while (i < exprs.length) {
					if (containsResultProp(exprs[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case _:
				false;
		};
	}

	function coalescingExpr(lhs:IrExpr, rhs:IrExpr):String {
		var liftTry = suppressResultPropTryDepth == 0
			&& (containsResultProp(lhs) || containsResultProp(rhs) || containsThrowingCall(lhs) || containsThrowingCall(rhs));
		if (liftTry) {
			suppressResultPropTryDepth = suppressResultPropTryDepth + 1;
		}
		var lhsText = expr(lhs);
		var rhsText = expr(rhs);
		if (liftTry) {
			suppressResultPropTryDepth = suppressResultPropTryDepth - 1;
			if (StringTools.startsWith(lhsText, "try ")) lhsText = lhsText.substr(4);
			if (StringTools.startsWith(rhsText, "try ")) rhsText = rhsText.substr(4);
		}
		var body = lhsText + " ?? " + rhsText;
		return liftTry ? "try (" + body + ")" : "(" + body + ")";
	}

	function testMessageUnits(args:Array<IrExpr>, idx:Int):String {
		if (idx >= args.length || isNullLiteral(args[idx])) {
			return "[]";
		}
		return stdString(args[idx]);
	}

	function assignOpSymbol(op:IrBinOp):Null<String> {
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
			case _: null;
		};
	}

	function unOpExpr(op:IrUnOp, isPostfix:Bool, operand:IrExpr):String {
		var target = expr(operand);
		return switch (op) {
			case UOIncrement:
				if (isPostfix) {
					"{ let _prev = " + target + "; " + target + " += 1; return _prev }()";
				} else {
					"{ " + target + " += 1; return " + target + " }()";
				}
			case UODecrement:
				if (isPostfix) {
					"{ let _prev = " + target + "; " + target + " -= 1; return _prev }()";
				} else {
					"{ " + target + " -= 1; return " + target + " }()";
				}
			case UONot:
				StringTools.startsWith(target, "try ") ? "!(" + target + ")" : "!" + wrapUnaryOperand(operand, target);
			case UONeg:
				switch (operand.kind) {
					case EConst(ICInt(n)) if ((n : Float) == 2147483648.0 && !(isFloatLeafType(operand.ty) && operand.floatRole == FloatRole.FRValue)):
						"Int32.min";
					case _:
						(StringTools.startsWith(target, "try ") || StringTools.startsWith(target, "-")) ? "-(" + target + ")" : "-" + wrapUnaryOperand(operand, target);
				}
			case UONegBits:
				StringTools.startsWith(target, "try ") ? "~(" + target + ")" : "~" + wrapUnaryOperand(operand, target);
			case UOSpread:
				target;
		};
	}

	function fieldExpr(target:IrExpr, fieldName:String, isStatic:Bool, whole:IrExpr):String {
		if (isStatic) {
			switch (target.kind) {
				case ETypeExpr(fullName):
					if (fullName == "Math") {
						return switch (fieldName) {
							case "POSITIVE_INFINITY": "Double.infinity";
							case "NEGATIVE_INFINITY": "(-Double.infinity)";
							case "NaN": "Double.nan";
							case _:
								imports.foundation();
								"Foundation." + SwiftNameEscape.escape(fieldName);
						};
					}
					if (view.symtab.findEnum(fullName) != null) {
						return SwiftType.resolveTypeName(fullName) + "." + SwiftNameEscape.escape(SwiftDecl.lowerFirst(fieldName));
					}
					var extCls = view.symtab.findClass(fullName);
					if (extCls != null) {
						var sf = findField(extCls.statics, fieldName);
						if (sf != null) {
							if (IrTypeUtil.hasFlag(extCls.metaFlags, DeclMetaFlags.EXTERN)) {
								var extName = SwiftInterop.externalName(sf, ctx);
								if (extName != null) {
									return extName;
								}
							}
							if (IrView.hasMeta(sf.meta, ":topLevel")) {
								return SwiftNameEscape.escape(fieldName);
							}
						}
					}
				case _:
			}
			var typeName = expr(target);
			return typeName + "." + SwiftNameEscape.escape(fieldName);
		}
		var prevRecvSup = suppressNarrowing;
		suppressNarrowing = false;
		var recv = expr(target);
		suppressNarrowing = prevRecvSup;
		var recvOpt = isOptionalExpr(target);
		if (recvOpt && !StringTools.endsWith(recv, "!") && recv != "nil") {
			recv = recv + "!";
		}
		if (fieldName == "length") {
			var recvUnwrapped = IrQueries.unwrapNull(target.ty, view.symtab);
			var recvRes = SwiftType.stdResultParams(recvUnwrapped, view.symtab);
			if (recvRes != null) {
				recvUnwrapped = IrQueries.unwrapNull(recvRes.ok, view.symtab);
			}
			if (isStringType(recvUnwrapped)) {
				return "Int32(" + recv + ".count)";
			}
			if (SwiftArrayBoundary.isMutableArray(recvUnwrapped, view.symtab)
				|| SwiftArrayBoundary.isReadOnlyArray(recvUnwrapped, view.symtab)) {
				return "Int32(" + recv + ".count)";
			}
			switch (IrQueries.follow(recvUnwrapped, view.symtab)) {
				case TClass("haxe.io.Bytes", _):
					return "Int32(" + recv + ".count)";
				case _:
			}
		}
		if (fieldName == "code" && isStringType(target.ty)) {
			switch (target.kind) {
				case EConst(ICString(s)) if (s.length == 1):
					var c = s.charCodeAt(0);
					if (c != null) {
						return Std.string(c);
					}
				case _:
					return "Int32(" + recv + "[0])";
			}
		}
		var out = recv + "." + SwiftNameEscape.escape(fieldName);
		if (!suppressNarrowing && isOptionalType(whole.ty)) {
			var key = nonNullKeyOf(whole);
			if (key != null && narrowedNonNullKeys.indexOf(key) >= 0) {
				return out + "!";
			}
		}
		return out;
	}

	function typeExpr(fullName:String):String {
		if (fullName == "runtime.SortedTable.compareStrings" || fullName == "SortedTable.compareStrings") {
			imports.runtime("boringSortedCompareStrings");
			return "boringSortedCompareStrings";
		}
		if (fullName == "Math") {
			imports.foundation();
			return "Foundation";
		}
		if (fullName == "Std") {
			return "Std";
		}
		if (SwiftTestBinding.isTestPlatformExtern(fullName) || fullName == "TestCore" || fullName == "runtime.TestCore") {
			imports.runtimeTest("Test");
		}
		var absFull = valueTypeAbstractForImpl(fullName);
		if (absFull != null) {
			return SwiftType.resolveTypeName(absFull);
		}
		return SwiftType.resolveTypeName(fullName);
	}

	function callExpr(callee:IrExpr, args:Array<IrExpr>, whole:IrExpr):String {
		// Handle special static stdlib / host-edge lowerings first.
		switch (callee.kind) {
			case EField(target, fieldName, true):
				switch (target.kind) {
					case ETypeExpr(fullName):
						if (SwiftInterop.isArcManagedRelease(fieldName)) {
							ctx.error(fieldName + " is ARC-managed in Swift", whole.span);
						}
						if (SwiftType.shortNameOf(fullName) == "Opaque" && (fieldName == "takeRetained" || fieldName == "takeRetainedValue")) {
							ctx.error("takeRetainedValue is refused by default", whole.span);
						}
						var lowered = lowerStaticCall(fullName, fieldName, args, whole);
						if (lowered != null) {
							return lowered;
						}
						var absFull = valueTypeAbstractForImpl(fullName);
						if (absFull != null && args.length >= 1) {
							var absDecl = view.getAbstract(absFull);
							var implCls = view.symtab.findClass(fullName);
							if (absDecl != null && fieldName == "toString" && args.length == 1) {
								var recvStr = expr(args[0]) + ".description";
								return types.resident ? "Array(" + recvStr + ".utf16)" : recvStr;
							}
							if (absDecl != null && implCls != null && isAbstractInstanceMethod(implCls, fieldName)) {
								var restArgs:Array<String> = [];
								var ai = 1;
								while (ai < args.length) {
									restArgs.push(expr(args[ai]));
									ai = ai + 1;
								}
								return expr(args[0]) + "." + SwiftNameEscape.escape(fieldName) + "(" + restArgs.join(", ") + ")";
							}
						}
					case _:
				}
			case EField(target, fieldName, false):
				var loweredInst = lowerInstanceCall(target, fieldName, args, whole);
				if (loweredInst != null) {
					return loweredInst;
				}
			case ELocal(v) if (v.name == "trace" || v.name == "println"):
				var rendered = args.length > 0 ? stdString(args[0]) : '""';
				return "print(" + rendered + ")";
			case ETypeExpr(fullName) if ((fullName == "std.Console.println" || fullName == "Console.println" || fullName == "std.Console.log" || fullName == "Console.log" || fullName == "Sys.println") && args.length == 1):
				return "print(String(decoding: " + stdString(args[0]) + ", as: UTF16.self))";
			case ETypeExpr(fullName) if ((fullName == "std.Process.args" || fullName == "Process.args") && args.length == 0):
				imports.runtime("BoringArray");
				return "BoringArray(Array(CommandLine.arguments.dropFirst()).map { Array($0.utf16) })";
			case ETypeExpr(fullName) if ((fullName == "std.Process.exit" || fullName == "Process.exit") && args.length == 1):
				imports.hostEdge("Process.exit");
				return SwiftHostEdges.helperName("Process.exit") + "(" + expr(args[0]) + ")";
			case ETypeExpr(fullName) if (fullName == "runtime.SortedTable.mapBuilder" || fullName == "SortedTable.mapBuilder"):
				imports.runtime("SortedMapTableBuilder");
				var argTexts:Array<String> = [];
				var ai = 0;
				while (ai < args.length) {
					argTexts.push(expr(args[ai]));
					ai = ai + 1;
				}
				switch (IrQueries.follow(whole.ty, view.symtab)) {
					case TClass(_, params) if (params.length == 2):
						var _smbValRes = SwiftType.stdResultParams(params[1], view.symtab);
						if (argTexts.length == 0) {
							var _smbCmp = defaultSortedComparatorForKey(params[0]);
							if (_smbCmp != null) argTexts.push(_smbCmp);
						}
						return "SortedMapTableBuilder<" + types.of(params[0]) + ", " + types.of(_smbValRes != null ? _smbValRes.ok : params[1]) + ">(" + argTexts.join(", ") + ")";
					case _:
				}
				return "SortedMapTableBuilder(" + argTexts.join(", ") + ")";
			case ETypeExpr(fullName) if (fullName == "Test.fail" || fullName == "std.Test.fail"):
				imports.runtimeTest("Test");
				var msgExpr = args.length > 0 ? ("String(decoding: " + stdString(args[0]) + ", as: UTF16.self)") : '"Test failed"';
				return "Swift.fatalError(" + msgExpr + ")";
			case ETypeExpr(fullName) if ((fullName == "Test.equalsFloat" || fullName == "std.Test.equalsFloat") && args.length >= 3):
				imports.runtimeTest("Test");
				var tryPrefix = suppressResultPropTryDepth > 0 ? "" : "try ";
				return tryPrefix
					+ "TestCore.equalsFloatTolerance("
					+ expr(args[0])
					+ ", "
					+ expr(args[1])
					+ ", "
					+ expr(args[2])
					+ ", "
					+ testMessageUnits(args, 3)
					+ ")";
			case ETypeExpr(fullName) if ((fullName == "Test.expectErr" || fullName == "std.Test.expectErr") && args.length >= 1):
				imports.runtimeTest("Test");
				var tryPrefix = suppressResultPropTryDepth > 0 ? "" : "try ";
				var resText = if (isResultReturningCall(args[0])) {
					imports.runtime("BoringResult");
					imports.runtime("boringCapture");
					var rawRes = expr(args[0]);
					"boringCapture { return " + (StringTools.startsWith(rawRes, "try ") ? rawRes : "try " + rawRes) + " }";
				} else {
					expr(args[0]);
				};
				return tryPrefix + "Test.expectErr(" + resText + ", " + testMessageUnits(args, 1) + ")";
			case ETypeExpr(fullName) if (StringTools.endsWith(fullName, ".passUnretained") && args.length == 1):
				return "Unmanaged.passUnretained(" + expr(args[0]) + ").toOpaque()";
			case ETypeExpr(fullName) if (StringTools.endsWith(fullName, ".takeUnretained") && args.length == 1):
				var rawArg = expr(args[0]);
				if (isOptionalExpr(args[0]) && rawArg != "nil" && !StringTools.endsWith(rawArg, "!")) {
					rawArg = rawArg + "!";
				}
				return "Unmanaged<" + types.of(IrQueries.unwrapNull(whole.ty, view.symtab)) + ">.fromOpaque(" + rawArg + ").takeUnretainedValue()";
			case ETypeExpr(fullName) if (StringTools.endsWith(fullName, ".takeRetained") || StringTools.endsWith(fullName, ".takeRetainedValue")):
				ctx.error("takeRetainedValue is refused by default", whole.span);
				return "";
			case ETypeExpr(fullName) if ((fullName == "swift.Buffer.alloc" || fullName == "Buffer.alloc" || StringTools.endsWith(fullName, ".alloc")) && args.length == 2 && isBufferType(whole.ty)):
				return lowerBufferAlloc(args[0], args[1], whole.ty);
			case ETypeExpr(fullName) if ((fullName == "Ok" || fullName == "std.Result.Ok") && args.length == 1):
				imports.runtime("BoringResult");
				return ".ok(" + expr(args[0]) + ")";
			case ETypeExpr(fullName) if ((fullName == "Err" || fullName == "std.Result.Err") && args.length == 1):
				imports.runtime("BoringResult");
				return ".err(" + expr(args[0]) + ")";
			case EConst(ICSuper):
				var superArgs = renderCallArgs(callee, args);
				return "super.init(" + superArgs.join(", ") + ")";
			case _:
		}

		var scopedWraps:Array<{scope:String, value:String, bound:String}> = [];
		var renderedArgs = renderCallArgs(callee, args, scopedWraps);
		var calleeText = expr(callee);
		switch (callee.kind) {
			case EField(target, fieldName, true):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var en = view.symtab.findEnum(fullName);
						if (en != null && en.typeParams.length > 0) {
							var caseName = SwiftNameEscape.escape(SwiftDecl.lowerFirst(fieldName));
							var retEnum = switch (IrQueries.follow(whole.ty, view.symtab)) {
								case TEnum(rName, rParams) if (rName == fullName && rParams.length == en.typeParams.length):
									// Avoid unresolved type-param variables (like T0) in generic context.
									var concrete = true;
									var ri = 0;
									while (ri < rParams.length) {
										switch (IrQueries.follow(rParams[ri], view.symtab)) {
											case TParam(_): concrete = false;
											case _:
										}
										ri = ri + 1;
									}
									concrete ? types.of(whole.ty) : null;
								case _:
									null;
							};
							calleeText = retEnum != null ? (retEnum + "." + caseName) : ("." + caseName);
						} else {
							var extCls = view.symtab.findClass(fullName);
							if (extCls != null && renderedArgs.length >= 1 && args.length >= 1) {
								var sf = findField(extCls.statics, fieldName);
								if (sf != null && IrView.hasMeta(sf.meta, ":extension")) {
									var extRecv = renderedArgs[0];
									if (isOptionalExpr(args[0]) && !isIfLetShadowed(args[0]) && extRecv != "nil" && !StringTools.endsWith(extRecv, "!")) {
										extRecv = extRecv + "!";
									}
									var extMethod = SwiftInterop.externalName(sf, ctx);
									calleeText = extRecv + "." + (extMethod == null ? SwiftNameEscape.escape(fieldName) : extMethod);
									renderedArgs = renderedArgs.slice(1);
								}
							}
						}
					case _:
				}
			case _:
		}
		var throwsPrefix = (calleeCanThrow(callee) && suppressResultPropTryDepth == 0) ? "try " : "";
		var callText = throwsPrefix + calleeText + "(" + renderedArgs.join(", ") + ")";
		var wi = scopedWraps.length - 1;
		while (wi >= 0) {
			var wrap = scopedWraps[wi];
			callText = SwiftInterop.wrapScope(wrap.scope, wrap.value, wrap.bound, callText);
			wi = wi - 1;
		}
		return callText;
	}

	function renderCallArgs(callee:IrExpr, args:Array<IrExpr>, ?outWraps:Array<{scope:String, value:String, bound:String}>):Array<String> {
		var prevSup = suppressNarrowing;
		suppressNarrowing = false;
		var labels = resolveCalleeLabels(callee);
		var paramTypes = resolveCalleeParamTypes(callee);
		var scopedWraps = outWraps != null ? outWraps : [];
		var out:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			var pt = i < paramTypes.length ? paramTypes[i] : null;
			var t = "";
			var isMut = inoutParams.isMutatingCallArg(callee, i, view.symtab);

			if (pt != null) {
				var objDest = tryObjectDeclForDest(a, pt);
				var arrDest:Null<String> = null;
				if (objDest == null) {
					var curA = a;
					while (true) {
						switch (curA.kind) {
							case EMeta(_, inner): curA = inner;
							case _: break;
						}
					}
					switch (curA.kind) {
						case EArrayDecl(elements):
							switch (IrQueries.follow(pt, view.symtab)) {
								case TClass("Array", params) if (params.length == 1):
									arrDest = arrayDeclExpr(elements, pt);
								case _:
							}
						case _:
					}
				}
				if (objDest != null) {
					t = objDest;
				} else if (arrDest != null) {
					t = arrDest;
				} else if (SwiftType.isStdResultType(pt, view.symtab) && isResultReturningCall(a) && !isSortedMapBuilderPutCallee(callee)) {
					imports.runtime("BoringResult");
					imports.runtime("boringCapture");
					var capTy = SwiftType.isStdResultType(a.ty, view.symtab) ? " as " + types.of(IrQueries.unwrapNull(a.ty, view.symtab)) : "";
					t = "boringCapture { " + expr(a) + " }" + capTy;
				} else {
					var takeUnretArg:Null<IrExpr> = switch (unwrapMetaAndCast(a).kind) {
						case ECall({kind: ETypeExpr(fn)}, callArgs) if (StringTools.endsWith(fn, ".takeUnretained") && callArgs.length == 1):
							callArgs[0];
						case _: null;
					};
					if (takeUnretArg != null) {
						var rawArg = expr(takeUnretArg);
						if (isOptionalExpr(takeUnretArg) && rawArg != "nil" && !StringTools.endsWith(rawArg, "!")) {
							rawArg = rawArg + "!";
						}
						var aTyText = types.of(IrQueries.unwrapNull(a.ty, view.symtab));
						var targetTy = (aTyText == "Any" || aTyText == "AnyObject") ? IrQueries.unwrapNull(pt, view.symtab) : IrQueries.unwrapNull(a.ty, view.symtab);
						t = "Unmanaged<" + types.of(targetTy) + ">.fromOpaque(" + rawArg + ").takeUnretainedValue()";
					} else {
					t = expr(a);
					if (SwiftInterop.isOutParam(pt, view.symtab) && !isNullLiteral(a)) {
						if (!SwiftInterop.isStableLValue(unwrapMeta(a))) {
							ctx.error("an out parameter needs a plain local or field", a.span);
						} else {
							t = "&" + t + ".value";
						}
					}
					var bridge = interop.bridgeOf(pt, view, ctx);
					if (bridge != null
						&& types.of(IrQueries.unwrapNull(pt, view.symtab)) == bridge.native
						&& types.of(IrQueries.unwrapNull(a.ty, view.symtab)) != bridge.native
						&& IrQueries.matchesBridgeSource(a.ty, bridge.source, view.symtab)) {
						var valueText = SwiftInterop.applyValue(bridge, t);
						if (bridge.scope == null) {
							t = valueText;
						} else {
							scopedBridgeCounter = scopedBridgeCounter + 1;
							var bound = "_br" + scopedBridgeCounter;
							t = SwiftInterop.applyArgument(bridge, bound);
							scopedWraps.push({scope: bridge.scope, value: valueText, bound: bound});
						}
					} else if (SwiftArrayBoundary.isReadOnlyArray(pt, view.symtab) && sortedMapArrayValueType(a) != null) {
						if (isSortedMapGetCall(a) && !isOptionalType(pt) && t != "nil" && !StringTools.endsWith(t, "!")) {
							t = t + "!";
						}
						t = "ReadOnlyArray(" + t + ")";
						imports.runtime("ReadOnlyArray");
					} else if (SwiftArrayBoundary.isBoundary(a.ty, pt, view.symtab)) {
						if (!isOptionalType(pt) && isOptionalExpr(a) && t != "nil" && !StringTools.endsWith(t, "!")) {
							t = t + "!";
						}
						t = renderArrayBoundaryCast(a, pt, t);
					} else if (isFloatLeafType(pt) && isIntType(IrQueries.unwrapNull(a.ty, view.symtab))) {
						if (!isOptionalType(pt) && isOptionalExpr(a) && t != "nil" && !StringTools.endsWith(t, "!")) {
							t = t + "!";
						}
						t = intToFloatText(t);
					} else if (isIntType(pt) && isLengthFieldExpr(a)) {
						if (!StringTools.startsWith(t, "Int32(")) {
							t = "Int32(" + t + ")";
						}
					} else {
						var destAbs = valueTypeAbstractInfo(pt);
						var valEffectiveTy:IrType = switch (unwrapInlinedThisBlock(a).kind) {
							case ELocal(v): v.ty;
							case _: a.ty;
						};
						var valAbs = valueTypeAbstractInfo(valEffectiveTy);
						var valAlreadyUnwrapped = switch (unwrapInlinedThisBlock(a).kind) {
							case ELocal(v):
								valueTypeAbstractOf(v.ty) != null && !isVoidType(a.ty) && !isOptionalType(a.ty) && valueTypeAbstractOf(a.ty) == null;
							case _: false;
						};
						if (destAbs != null && valAbs == null && types.of(IrQueries.unwrapNull(valEffectiveTy, view.symtab)) == types.of(destAbs.underlying)) {
							t = destAbs.name + "(" + t + ")";
						} else if (valAbs != null && destAbs == null && !valAlreadyUnwrapped && types.of(IrQueries.unwrapNull(pt, view.symtab)) == types.of(valAbs.underlying)) {
							t = t + "." + valAbs.field;
						} else {
							var proj = tryProjectStructTypedef(a, pt, t);
							if (proj != null) {
								t = proj;
							} else if (!isOptionalType(pt) && isOptionalExpr(a) && t != "nil" && !StringTools.endsWith(t, "!")) {
								var ptConcreteNonNull = switch (IrQueries.follow(pt, view.symtab)) {
									case TParam(_), TVoid, TError: false;
									case _: true;
								};
								if (ptConcreteNonNull) {
									var defText = resolveCalleeParamDefault(callee, i);
									if (defText != null) {
										t = "(" + t + " ?? " + defText + ")";
									} else {
										t = t + "!";
									}
								}
							}
						}
					}
					}
				}
			} else {
				t = expr(a);
			}

			if (isMut && !StringTools.startsWith(t, "&")) {
				t = "&" + t;
			}
			var label = (labels != null && i < labels.length) ? labels[i] : null;
			if (label != null && label.length > 0 && label != "_") {
				out.push(label + ": " + t);
			} else {
				out.push(t);
			}
			i = i + 1;
		}
		suppressNarrowing = prevSup;
		return out;
	}

	function lowerStaticCall(fullName:String, fieldName:String, args:Array<IrExpr>, whole:IrExpr):Null<String> {
		if ((fullName == "runtime.SortedTable" || fullName == "SortedTable") && fieldName == "mapBuilder") {
			imports.runtime("SortedMapTableBuilder");
			var argTexts:Array<String> = [];
			var ai = 0;
			while (ai < args.length) {
				argTexts.push(expr(args[ai]));
				ai = ai + 1;
			}
			switch (IrQueries.follow(whole.ty, view.symtab)) {
				case TClass(_, params) if (params.length == 2):
					var _smbValRes = SwiftType.stdResultParams(params[1], view.symtab);
					if (argTexts.length == 0) {
						var _smbCmp = defaultSortedComparatorForKey(params[0]);
						if (_smbCmp != null) argTexts.push(_smbCmp);
					}
					return "SortedMapTableBuilder<" + types.of(params[0]) + ", " + types.of(_smbValRes != null ? _smbValRes.ok : params[1]) + ">(" + argTexts.join(", ") + ")";
				case _:
			}
			return "SortedMapTableBuilder(" + argTexts.join(", ") + ")";
		}
		if ((fullName == "runtime.SortedTable" || fullName == "SortedTable") && fieldName == "compareStrings") {
			imports.runtime("boringSortedCompareStrings");
			var argTexts:Array<String> = [];
			var ai = 0;
			while (ai < args.length) {
				argTexts.push(expr(args[ai]));
				ai = ai + 1;
			}
			return "boringSortedCompareStrings(" + argTexts.join(", ") + ")";
		}
		if ((fullName == "std.SortedMap" || fullName == "SortedMap") && fieldName == "builder") {
			imports.runtime("SortedMapTableBuilder");
			var argTexts:Array<String> = [];
			var ai = 0;
			while (ai < args.length) {
				argTexts.push(expr(args[ai]));
				ai = ai + 1;
			}
			switch (IrQueries.follow(whole.ty, view.symtab)) {
				case TClass(_, params) if (params.length == 2):
					var _smbValRes = SwiftType.stdResultParams(params[1], view.symtab);
					if (argTexts.length == 0) {
						var _smbCmp = defaultSortedComparatorForKey(params[0]);
						if (_smbCmp != null) argTexts.push(_smbCmp);
					}
					return "SortedMapTableBuilder<" + types.of(params[0]) + ", " + types.of(_smbValRes != null ? _smbValRes.ok : params[1]) + ">(" + argTexts.join(", ") + ")";
				case _:
			}
		}
		if ((fullName == "std.SortedSet" || fullName == "SortedSet") && fieldName == "builder") {
			imports.runtime("SortedSetTableBuilder");
			var argTexts:Array<String> = [];
			var ai = 0;
			while (ai < args.length) {
				argTexts.push(expr(args[ai]));
				ai = ai + 1;
			}
			switch (IrQueries.follow(whole.ty, view.symtab)) {
				case TClass(_, params) if (params.length == 1):
					if (argTexts.length == 0) {
						var _ssbCmp = defaultSortedComparatorForKey(params[0]);
						if (_ssbCmp != null) argTexts.push(_ssbCmp);
					}
					return "SortedSetTableBuilder<" + types.of(params[0]) + ">(" + argTexts.join(", ") + ")";
				case _:
			}
		}
		if (fullName == "Type" && fieldName == "allEnums" && args.length == 1) {
			imports.runtime("BoringArray");
			return "BoringArray(" + expr(args[0]) + ".allCases)";
		}
		if (fullName == "Type" && fieldName == "createEnum" && args.length == 2) {
			var enumName = expr(args[0]);
			var ctorExpr = unwrapOptExpr(args[1]);
			return "({ let _n = String(decoding: " + ctorExpr + ", as: UTF16.self); return " + enumName + "(rawValue: _n) ?? " + enumName + ".allCases.first { \"\\($0)\" == _n }! }())";
		}
		if (fullName == "Type" && fieldName == "enumConstructor" && args.length == 1) {
			var argExpr = args[0];
			var argText = expr(argExpr);
			var enumDecl = switch (IrQueries.follow(IrQueries.unwrapNull(argExpr.ty, view.symtab), view.symtab)) {
				case TEnum(enumName, _): view.symtab.findEnum(enumName);
				case _: null;
			};
			if (enumDecl != null) {
				var allSimple = true;
				var ci = 0;
				while (ci < enumDecl.ctors.length) {
					if (enumDecl.ctors[ci].args.length > 0) {
						allSimple = false;
						break;
					}
					ci = ci + 1;
				}
				if (allSimple) {
					return "Array(" + argText + ".rawValue.utf16)";
				}
				var cases:Array<String> = [];
				ci = 0;
				while (ci < enumDecl.ctors.length) {
					var c = enumDecl.ctors[ci];
					var casePat = SwiftNameEscape.escape(SwiftDecl.lowerFirst(c.name));
					if (c.args.length > 0) {
						var us:Array<String> = [];
						var ui = 0;
						while (ui < c.args.length) {
							us.push("_");
							ui = ui + 1;
						}
						casePat = casePat + "(" + us.join(", ") + ")";
					}
					cases.push("case ." + casePat + ": return Array(\"" + c.name + "\".utf16)");
					ci = ci + 1;
				}
				return "({ () -> [UInt16] in switch " + argText + " { " + cases.join("; ") + " } }())";
			}
			return "Array(" + argText + ".rawValue.utf16)";
		}
		if (fullName == "String" && fieldName == "fromCharCode" && args.length == 1) {
			var codeArg = unwrapOptExpr(args[0]);
			var isFloatCode = exprContainsFloat(args[0]);
			var codeExpr = isFloatCode ? "Int64(" + codeArg + ")" : codeArg;
			return "({ let _cp = " + codeExpr + "; return _cp <= 0xFFFF ? [UInt16(truncatingIfNeeded: _cp)] : [UInt16(truncatingIfNeeded: 0xD800 + ((_cp - 0x10000) >> 10)), UInt16(truncatingIfNeeded: 0xDC00 + ((_cp - 0x10000) & 0x3FF))] }())";
		}
		if (fullName == "haxe.Log" || fullName == "Log") {
			if (fieldName == "trace" && args.length >= 1) {
				return "print(String(decoding: " + stdString(args[0]) + ", as: UTF16.self))";
			}
		}
		if (fullName == "StringTools") {
			imports.foundation();
			return switch (fieldName) {
				case "replace" if (args.length == 3):
					"Array(String(decoding: " + expr(args[0]) + ", as: UTF16.self).replacingOccurrences(of: String(decoding: " + expr(args[1]) + ", as: UTF16.self), with: String(decoding: " + expr(args[2]) + ", as: UTF16.self)).utf16)";
				case "startsWith" if (args.length == 2):
					"String(decoding: " + unwrapOptExpr(args[0]) + ", as: UTF16.self).hasPrefix(String(decoding: " + unwrapOptExpr(args[1]) + ", as: UTF16.self))";
				case "endsWith" if (args.length == 2):
					"String(decoding: " + unwrapOptExpr(args[0]) + ", as: UTF16.self).hasSuffix(String(decoding: " + unwrapOptExpr(args[1]) + ", as: UTF16.self))";
				case "trim" if (args.length == 1):
					"Array(String(decoding: " + expr(args[0]) + ", as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines).utf16)";
				case "hex" if (args.length == 1):
					"Array(String(UInt32(bitPattern: Int32(" + unwrapOptExpr(args[0]) + ")), radix: 16, uppercase: true).utf16)";
				case "hex" if (args.length == 2):
					"({ let _h = String(UInt32(bitPattern: Int32(" + unwrapOptExpr(args[0]) + ")), radix: 16, uppercase: true); let _w = Int(" + expr(args[1]) + "); return Array((_h.count < _w ? String(repeating: \"0\", count: _w - _h.count) + _h : _h).utf16) }())";
				case "contains" if (args.length == 2):
					"String(decoding: " + expr(args[0]) + ", as: UTF16.self).contains(String(decoding: " + expr(args[1]) + ", as: UTF16.self))";
				case "isSpace" if (args.length == 2):
					"({ let _s = " + expr(args[0]) + "; let _i = Int(" + expr(args[1]) + "); guard _i >= 0 && _i < _s.count else { return false }; let _c = _s[_i]; return _c == 32 || (_c >= 9 && _c <= 13) }())";
				case "ltrim" if (args.length == 1):
					"({ () -> [UInt16] in let _s = " + expr(args[0]) + "; var _i = 0; while _i < _s.count && (_s[_i] == 32 || (_s[_i] >= 9 && _s[_i] <= 13)) { _i += 1 }; return Array(_s[_i...]) }())";
				case "rtrim" if (args.length == 1):
					"({ () -> [UInt16] in let _s = " + expr(args[0]) + "; var _i = _s.count; while _i > 0 && (_s[_i - 1] == 32 || (_s[_i - 1] >= 9 && _s[_i - 1] <= 13)) { _i -= 1 }; return Array(_s[..<_i]) }())";
				case "lpad" if (args.length == 3):
					"({ () -> [UInt16] in let _s = " + expr(args[0]) + "; let _c = " + expr(args[1]) + "; let _l = Int(" + expr(args[2]) + "); if _c.isEmpty || _s.count >= _l { return _s }; var _out: [UInt16] = []; while _out.count + _s.count < _l { _out.append(contentsOf: _c) }; return _out + _s }())";
				case _: null;
			};
		}
		if (fullName == "Std") {
			return switch (fieldName) {
				case "string" if (args.length == 1): stdString(args[0]);
				case "parseInt" if (args.length == 1):
					"parseIntRuntime(String(decoding: " + expr(args[0]) + ", as: UTF16.self))";
				case "parseFloat" if (args.length == 1):
					"(" + floatTypeName() + "(String(decoding: " + expr(args[0]) + ", as: UTF16.self)) ?? " + floatTypeName() + ".nan)";
				case "int" if (args.length == 1): "Int32(" + expr(args[0]) + ")";
				case "isOfType" if (args.length == 2): "(" + expr(args[0]) + " is " + expr(args[1]) + ")";
				case _: null;
			};
		}
		if (fullName == "Math") {
			imports.foundation();
			return switch (fieldName) {
				case "isNaN" if (args.length == 1): "(" + ensureFloatArg(args[0]) + ").isNaN";
				case "isFinite" if (args.length == 1): "(" + ensureFloatArg(args[0]) + ").isFinite";
				case "abs" if (args.length == 1): "abs(" + expr(args[0]) + ")";
				case "floor" if (args.length == 1): "Double(floor(" + ensureFloatArg(args[0]) + "))";
				case "ceil" if (args.length == 1): "Double(ceil(" + ensureFloatArg(args[0]) + "))";
				case "round" if (args.length == 1): "Int32(round(" + ensureFloatArg(args[0]) + "))";
				case "sqrt" if (args.length == 1): "sqrt(" + ensureFloatArg(args[0]) + ")";
				case "pow" if (args.length == 2): "pow(" + ensureFloatArg(args[0]) + ", " + ensureFloatArg(args[1]) + ")";
				case "min" if (args.length == 2):
					imports.runtime("BoringArray");
					"boringMathMin(" + ensureFloatArg(args[0]) + ", " + ensureFloatArg(args[1]) + ")";
				case "max" if (args.length == 2):
					imports.runtime("BoringArray");
					"boringMathMax(" + ensureFloatArg(args[0]) + ", " + ensureFloatArg(args[1]) + ")";
				case "sin" if (args.length == 1): "sin(" + ensureFloatArg(args[0]) + ")";
				case "cos" if (args.length == 1): "cos(" + ensureFloatArg(args[0]) + ")";
				case "tan" if (args.length == 1): "tan(" + ensureFloatArg(args[0]) + ")";
				case "log" if (args.length == 1): "log(" + ensureFloatArg(args[0]) + ")";
				case "exp" if (args.length == 1): "exp(" + ensureFloatArg(args[0]) + ")";
				case _: null;
			};
		}
		if ((fullName == "Sys" || fullName == "std.Console" || fullName == "Console") && (fieldName == "println" || fieldName == "log") && args.length == 1) {
			return "print(String(decoding: " + stdString(args[0]) + ", as: UTF16.self))";
		}
		if ((fullName == "std.Process" || fullName == "Process") && fieldName == "args" && args.length == 0) {
			imports.runtime("BoringArray");
			return "BoringArray(Array(CommandLine.arguments.dropFirst()).map { Array($0.utf16) })";
		}
		if (fullName == "haxe.io.Bytes") {
			if (fieldName == "ofString" && args.length == 1) {
				return "Array(String(decoding: " + expr(args[0]) + ", as: UTF16.self).utf8)";
			}
			if (fieldName == "alloc" && args.length == 1) {
				return "[UInt8](repeating: 0, count: Int(" + expr(args[0]) + "))";
			}
		}
		if (fullName == "haxe.crypto.Sha256" && fieldName == "make" && args.length == 1) {
			imports.runtime("boringSha256");
			return "boringSha256(" + expr(args[0]) + ")";
		}
		if (fullName == "haxe.io.FPHelper") {
			imports.runtime("FPHelper");
			return switch (fieldName) {
				case "doubleToI64" if (args.length == 1): "doubleToI64(" + expr(args[0]) + ")";
				case "i64ToDouble" if (args.length == 2): "i64ToDouble(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case "floatToI32" if (args.length == 1): "floatToI32(" + expr(args[0]) + ")";
				case "i32ToFloat" if (args.length == 1): "i32ToFloat(" + expr(args[0]) + ")";
				case _: null;
			};
		}
		if ((fullName == "haxe.Int64" || fullName == "Int64") && args.length == 1) {
			return switch (fieldName) {
				case "get_high": expr(args[0]) + ".high";
				case "get_low": expr(args[0]) + ".low";
				case _: null;
			};
		}
		if (fullName == "std.Fs" || fullName == "std.Process" || fullName == "std.Env") {
			var hk = hostEdgeKeyFor(fullName, fieldName);
			if (hk != null) {
				if (fullName == "std.Fs" && SwiftHostEdges.doesThrow(hk)) {
					imports.hostEdge("Fs.error");
				}
				imports.hostEdge(hk);
				var helper = SwiftHostEdges.helperName(hk);
				var rendered:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					rendered.push(expr(args[i]));
					i = i + 1;
				}
				var prefix = SwiftHostEdges.doesThrow(hk) ? "try " : "";
				var callText = prefix + helper + "(" + rendered.join(", ") + ")";
				if (hk == "Fs.readDir") {
					imports.runtime("BoringArray");
					return "BoringArray(" + callText + ")";
				}
				return callText;
			}
		}
		if (fullName == "std.Result") {
			if (fieldName == "Ok" && args.length == 1) {
				imports.runtime("BoringResult");
				return ".ok(" + expr(args[0]) + ")";
			}
			if (fieldName == "Err" && args.length == 1) {
				imports.runtime("BoringResult");
				return ".err(" + expr(args[0]) + ")";
			}
		}
		return null;
	}

	function lowerInstanceCall(target:IrExpr, fieldName:String, args:Array<IrExpr>, whole:IrExpr):Null<String> {
		if (isBufferType(target.ty)) {
			var recv = expr(target);
			if (fieldName == "get" && args.length == 1) {
				return recv + "[Int(" + expr(args[0]) + ")]";
			}
			if (fieldName == "set" && args.length == 2) {
				return recv + "[Int(" + expr(args[0]) + ")] = " + expr(args[1]);
			}
			if (fieldName == "free" && args.length == 1) {
				var countText = "Int(" + expr(args[0]) + ")";
				return recv + ".deinitialize(count: " + countText + "); " + recv + ".deallocate()";
			}
		}
		if (fieldName == "get_message" && args.length == 0) {
			var isException = switch (IrQueries.follow(target.ty, view.symtab)) {
				case TClass(fn, _) if (fn == "haxe.Exception"): true;
				case _: false;
			};
			if (isException) {
				return "Array(String(describing: " + expr(target) + ").utf16)";
			}
		}
		var instUnwrapped = IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab);
		var isBytes = switch (instUnwrapped) {
			case TClass("haxe.io.Bytes", _): true;
			case _: false;
		};
		if (isBytes) {
			var recv = expr(target);
			if (isOptionalType(target.ty) && !StringTools.endsWith(recv, "!") && recv != "nil") {
				recv = recv + "!";
			}
			return switch (fieldName) {
				case "get" if (args.length == 1):
					"Int32(" + recv + "[Int(" + expr(args[0]) + ")])";
				case "set" if (args.length == 2):
					recv + "[Int(" + expr(args[0]) + ")] = UInt8(truncatingIfNeeded: " + expr(args[1]) + ")";
				case "blit" if (args.length == 4):
					"({ let _d = Int(" + expr(args[0]) + "); let _s = " + expr(args[1]) + "; let _sp = Int(" + expr(args[2]) + "); let _n = Int(" + expr(args[3]) + "); " + recv + ".replaceSubrange(_d..<(_d + _n), with: Array(_s[_sp..<(_sp + _n)])) }())";
				case "sub" if (args.length == 2):
					"({ let _b = " + recv + "; let _p = Int(" + expr(args[0]) + "); let _l = Int(" + expr(args[1]) + "); return Array(_b[_p..<(_p + _l)]) }())";
				case "getString" if (args.length == 2):
					"({ let _b = " + recv + "; let _p = Int(" + expr(args[0]) + "); let _l = Int(" + expr(args[1]) + "); return Array(String(decoding: _b[_p..<(_p + _l)], as: UTF8.self).utf16) }())";
				case _:
					null;
			};
		}
		var isHashMap = switch (instUnwrapped) {
			case TClass("std.HashMap" | "HashMap" | "haxe.ds.Map" | "Map", _): true;
			case _: false;
		};
		if (isHashMap) {
			var recv = expr(target);
			if (isOptionalType(target.ty) && !StringTools.endsWith(recv, "!") && recv != "nil") {
				recv = recv + "!";
			}
			return switch (fieldName) {
				case "exists" if (args.length == 1):
					"(" + recv + "[" + expr(args[0]) + "] != nil)";
				case "get" if (args.length == 1):
					var hmHasOptVal = switch (instUnwrapped) {
						case TClass(_, params) if (params.length == 2): isOptionalType(params[1]);
						case _: false;
					};
					hmHasOptVal
						? recv + "[" + expr(args[0]) + "].flatMap { $0 }"
						: recv + "[" + expr(args[0]) + "]";
				case "set" if (args.length == 2):
					var hmKeyTy:Null<IrType> = null;
					var hmValTy:Null<IrType> = null;
					switch (instUnwrapped) {
						case TClass(_, params) if (params.length == 2):
							hmKeyTy = params[0];
							hmValTy = params[1];
						case _:
					}
					var kText = hmKeyTy != null ? coerceToDest(args[0], hmKeyTy, DestinationRole.Assignment("key")) : expr(args[0]);
					var vText = hmValTy != null ? coerceToDest(args[1], hmValTy, DestinationRole.Assignment("val")) : expr(args[1]);
					recv + "[" + kText + "] = " + vText;
				case "remove" if (args.length == 1):
					"(" + recv + ".removeValue(forKey: " + expr(args[0]) + ") != nil)";
				case "clear" if (args.length == 0):
					recv + ".removeAll()";
				case _:
					null;
			};
		}
		var isSortedMap = switch (instUnwrapped) {
			case TClass(fn, _) if (fn == "std.SortedMapTable" || fn == "SortedMapTable" || fn == "runtime.SortedTable.SortedMapTable" || fn == "runtime.SortedMapTable" || fn == "std.SortedMap" || fn == "SortedMap"): true;
			case _: false;
		};
		if (isSortedMap && fieldName == "get" && args.length == 1) {
			var smHasOptVal = switch (instUnwrapped) {
				case TClass(_, params) if (params.length == 2): isOptionalType(params[1]);
				case _: false;
			};
			if (smHasOptVal) {
				var recv = expr(target);
				if (isOptionalType(target.ty) && !StringTools.endsWith(recv, "!") && recv != "nil") {
					recv = recv + "!";
				}
				return recv + ".get(" + expr(args[0]) + ").flatMap { $0 }";
			}
		}
		var isBuf = switch (instUnwrapped) {
			case TClass(fn, _) if (fn == "StringBuf" || fn == "std.StringBuf"): true;
			case _: false;
		};
		if (isBuf) {
			var recv = expr(target);
			return switch (fieldName) {
				case "add" if (args.length == 1):
					var part = isStringType(args[0].ty) ? expr(args[0]) : stdString(args[0]);
					recv + ".append(contentsOf: " + part + ")";
				case "addChar" if (args.length == 1):
					var chText = expr(args[0]);
					if (isOptionalExpr(args[0]) && !StringTools.endsWith(chText, "!")) {
						chText = "(" + chText + ")!";
					}
					recv + ".append(UInt16(" + chText + "))";
				case "toString" if (args.length == 0):
					recv;
				case _:
					null;
			};
		}
		var isArr = SwiftArrayBoundary.isMutableArray(target.ty, view.symtab)
			|| SwiftArrayBoundary.isReadOnlyArray(target.ty, view.symtab);
		if (isArr) {
			var recv = expr(target);
			return switch (fieldName) {
				case "push" if (args.length == 1):
					var pushArg = args[0];
					while (true) {
						switch (pushArg.kind) {
							case EMeta(_, inner): pushArg = inner;
							case EReturn(inner):
								if (inner != null) {
									pushArg = inner;
								} else {
									break;
								}
							case _: break;
						}
					}
					var elemTy:Null<IrType> = switch (IrQueries.follow(target.ty, view.symtab)) {
						case TClass(fn, tp) if (tp.length == 1): tp[0];
						case _: null;
					};
					var argText:String = "";
					if (elemTy != null) {
						var objDest = tryObjectDeclForDest(pushArg, elemTy);
						if (objDest != null) {
							argText = objDest;
						} else if (SwiftType.isStdResultType(elemTy, view.symtab) && isResultReturningCall(pushArg)) {
							imports.runtime("BoringResult");
							imports.runtime("boringCapture");
							argText = "boringCapture { " + expr(pushArg) + " }";
						} else {
							argText = expr(pushArg);
							if (!isOptionalType(elemTy) && isOptionalType(pushArg.ty) && !isIfLetShadowed(pushArg) && argText != "nil" && !StringTools.endsWith(argText, "!")) {
								var concreteNonNull = switch (IrQueries.follow(elemTy, view.symtab)) {
									case TParam(_), TVoid, TError: false;
									case _: true;
								};
								if (concreteNonNull) {
									argText = argText + "!";
								}
							}
						}
					} else {
						argText = expr(pushArg);
					}
					recv + ".push(" + argText + ")";
				case "pop" if (args.length == 0):
					recv + ".pop()";
				case "shift" if (args.length == 0):
					recv + ".shift()";
				case "unshift" if (args.length == 1):
					recv + ".unshift(" + expr(args[0]) + ")";
				case "insert" if (args.length == 2):
					recv + ".insert(" + expr(args[1]) + ", at: Int(" + expr(args[0]) + "))";
				case "join" if (args.length == 1):
					var isStrArr = switch (IrQueries.follow(target.ty, view.symtab)) {
						case TClass(fn, tp) if ((fn == "Array" || fn == "haxe.ds.ReadOnlyArray") && tp.length == 1):
							isStringType(tp[0]);
						case _:
							false;
					};
					if (isStrArr) {
						imports.runtime("BoringArray");
						"boringJoinUtf16(" + recv + ", " + expr(args[0]) + ")";
					} else {
						"Array(" + recv + ".map { String(describing: $0) }.joined(separator: String(decoding: " + expr(args[0]) + ", as: UTF16.self)).utf16)";
					}
				case "slice":
					var rendered:Array<String> = [];
					var i = 0;
					while (i < args.length) {
						rendered.push(expr(args[i]));
						i = i + 1;
					}
					recv + ".slice(" + rendered.join(", ") + ")";
				case "copy" if (args.length == 0):
					recv + ".copy()";
				case _:
					null;
			};
		}
		if (isStringType(IrQueries.unwrapNull(target.ty, view.symtab))) {
			var recv = expr(target);
			if (isOptionalType(target.ty) && !StringTools.endsWith(recv, "!") && recv != "nil") {
				recv = recv + "!";
			}
			var iifeThrows = containsThrowingCall(target) || anyThrows(args);
			var iifeTry = (iifeThrows && suppressResultPropTryDepth == 0) ? "try " : "";
			var iifeThrowsKw = iifeThrows ? " throws" : "";
			return switch (fieldName) {
				case "toUpperCase" if (args.length == 0):
					"Array(String(decoding: " + recv + ", as: UTF16.self).uppercased().utf16)";
				case "toLowerCase" if (args.length == 0):
					"Array(String(decoding: " + recv + ", as: UTF16.self).lowercased().utf16)";
				case "charAt" if (args.length == 1):
					"[" + recv + "[Int(" + expr(args[0]) + ")]]";
				case "charCodeAt" if (args.length == 1):
					iifeTry + "({ ()" + iifeThrowsKw + " -> Int32? in let _s = " + recv + "; let _i = Int(" + expr(args[0]) + "); return (_i >= 0 && _i < _s.count) ? Int32(_s[_i]) : nil }())";
				case "substr" if (args.length == 1):
					iifeTry + "({ ()" + iifeThrowsKw + " -> [UInt16] in let _s = " + recv + "; let _p = Int(" + expr(args[0]) + "); let _start = _p < 0 ? Swift.max(0, _s.count + _p) : Swift.min(_s.count, _p); return Array(_s[_start...]) }())";
				case "substr" if (args.length == 2):
					iifeTry + "({ ()" + iifeThrowsKw + " -> [UInt16] in let _s = " + recv + "; let _p = Int(" + expr(args[0]) + "); let _l = Int(" + expr(args[1]) + "); let _start = _p < 0 ? Swift.max(0, _s.count + _p) : Swift.min(_s.count, _p); let _end = _l <= 0 ? _start : Swift.min(_s.count, _start + _l); return Array(_s[_start..<_end]) }())";
				case "indexOf" if (args.length == 1):
					iifeTry + "({ ()" + iifeThrowsKw + " -> Int32 in let _s = " + recv + "; let _sub = " + expr(args[0]) + "; if _sub.isEmpty { return 0 }; if _sub.count > _s.count { return -1 }; for _i in 0...(_s.count - _sub.count) { var _ok = true; for _j in 0..<_sub.count { if _s[_i + _j] != _sub[_j] { _ok = false; break } }; if _ok { return Int32(_i) } }; return -1 }())";
				case "indexOf" if (args.length == 2):
					iifeTry + "({ ()" + iifeThrowsKw + " -> Int32 in let _s = " + recv + "; let _sub = " + expr(args[0]) + "; let _from = Swift.max(0, Int(" + expr(args[1]) + ")); if _sub.isEmpty { return Int32(Swift.min(_from, _s.count)) }; if _from + _sub.count > _s.count { return -1 }; for _i in _from...(_s.count - _sub.count) { var _ok = true; for _j in 0..<_sub.count { if _s[_i + _j] != _sub[_j] { _ok = false; break } }; if _ok { return Int32(_i) } }; return -1 }())";
				case "lastIndexOf" if (args.length == 1):
					iifeTry + "({ ()" + iifeThrowsKw + " -> Int32 in let _s = " + recv + "; let _sub = " + expr(args[0]) + "; if _sub.isEmpty { return Int32(_s.count) }; if _sub.count > _s.count { return -1 }; var _i = _s.count - _sub.count; while _i >= 0 { var _ok = true; for _j in 0..<_sub.count { if _s[_i + _j] != _sub[_j] { _ok = false; break } }; if _ok { return Int32(_i) }; _i -= 1 }; return -1 }())";
				case "lastIndexOf" if (args.length == 2):
					iifeTry + "({ ()" + iifeThrowsKw + " -> Int32 in let _s = " + recv + "; let _sub = " + expr(args[0]) + "; let _start = Swift.min(Int(" + expr(args[1]) + "), _s.count - _sub.count); if _sub.isEmpty { return Int32(Swift.max(0, Swift.min(Int(" + expr(args[1]) + "), _s.count))) }; if _sub.count > _s.count || _start < 0 { return -1 }; var _i = _start; while _i >= 0 { var _ok = true; for _j in 0..<_sub.count { if _s[_i + _j] != _sub[_j] { _ok = false; break } }; if _ok { return Int32(_i) }; _i -= 1 }; return -1 }())";
				case "substring" if (args.length == 1):
					iifeTry + "({ ()" + iifeThrowsKw + " -> [UInt16] in let _s = " + recv + "; let _p = Swift.max(0, Swift.min(_s.count, Int(" + expr(args[0]) + "))); return Array(_s[_p...]) }())";
				case "substring" if (args.length == 2):
					iifeTry + "({ ()" + iifeThrowsKw + " -> [UInt16] in let _s = " + recv + "; var _a = Swift.max(0, Swift.min(_s.count, Int(" + expr(args[0]) + "))); var _b = Swift.max(0, Swift.min(_s.count, Int(" + expr(args[1]) + "))); if _a > _b { swap(&_a, &_b) }; return Array(_s[_a..<_b]) }())";
				case "split" if (args.length == 1):
					imports.runtime(SwiftRuntime.ARRAY_CLASS);
					iifeTry + "({ ()" + iifeThrowsKw + " -> BoringArray<[UInt16]> in let _s = " + recv + "; let _sep = " + expr(args[0]) + "; if _sep.isEmpty { return BoringArray(_s.map { [$0] }) }; var _out: [[UInt16]] = []; var _start = 0; var _i = 0; while _i + _sep.count <= _s.count { var _ok = true; for _j in 0..<_sep.count { if _s[_i + _j] != _sep[_j] { _ok = false; break } }; if _ok { _out.append(Array(_s[_start..<_i])); _i += _sep.count; _start = _i } else { _i += 1 } }; _out.append(Array(_s[_start...])); return BoringArray(_out) }())";
				case _: null;
			};
		}
		return null;
	}

	function defaultSortedComparatorForKey(keyTy:IrType):Null<String> {
		var resolved = IrQueries.follow(keyTy, view.symtab);
		switch (resolved) {
			case TClass(fullName, params) if (params.length == 0):
				var cls = view.symtab.findClass(fullName);
				if (cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
					return switch (SwiftComparisonPlan.selectSchema(cls, SwiftComparisonRequest.SortedKey, view.symtab)) {
						case SwiftComparisonPlanResult.SwiftComparisonPlanReady(plan): plan.name;
						case _: null;
					};
				}
			case _:
		}
		return null;
	}

	function newExpr(classFullName:String, typeParams:Array<IrType>, args:Array<IrExpr>, whole:IrExpr):String {
		if (classFullName == "Array") {
			imports.runtime(SwiftRuntime.ARRAY_CLASS);
			var elemTyNode:Null<IrType> = typeParams.length == 1 ? typeParams[0] : switch (IrQueries.follow(whole.ty, view.symtab)) {
				case TClass("Array", ps) if (ps.length == 1): ps[0];
				case _: null;
			};
			if (elemTyNode != null) {
				var elemTy = types.of(elemTyNode);
				if (elemTy != "Any") {
					return "BoringArray<" + elemTy + ">()";
				}
			}
			return "BoringArray()";
		}
		if (classFullName == "StringBuf" || classFullName == "std.StringBuf") {
			return "[UInt16]()";
		}
		if (classFullName == "std.HashMap" || classFullName == "HashMap" || classFullName == "haxe.ds.Map" || classFullName == "Map") {
			var kvParams:Array<IrType> = typeParams.length == 2 ? typeParams : switch (IrQueries.follow(whole.ty, view.symtab)) {
				case TClass(_, ps) if (ps.length == 2): ps;
				case TAbstract(_, ps, _) if (ps.length == 2): ps;
				case _: [];
			};
			if (kvParams.length == 2) {
				return "[" + types.of(kvParams[0]) + ": " + types.of(kvParams[1]) + "]()";
			}
			return "[:]";
		}
		if (classFullName == "std.SortedMap" || classFullName == "SortedMap") {
			imports.runtime("SortedMapTableBuilder");
			var kParams:Array<IrType> = typeParams.length == 2 ? typeParams : switch (IrQueries.follow(whole.ty, view.symtab)) {
				case TClass(_, ps) if (ps.length == 2): ps;
				case _: [];
			};
			if (kParams.length == 2) {
				var _smbKValRes = SwiftType.stdResultParams(kParams[1], view.symtab);
				var _smbKCmp = defaultSortedComparatorForKey(kParams[0]);
				return "SortedMapTableBuilder<" + types.of(kParams[0]) + ", " + types.of(_smbKValRes != null ? _smbKValRes.ok : kParams[1]) + ">(" + (_smbKCmp != null ? _smbKCmp : "") + ")";
			}
			return "SortedMapTableBuilder()";
		}
		var shortName = SwiftType.resolveTypeName(classFullName);
		var ctorArgs:Array<IrVar> = [];
		var clsDecl = view.symtab.findClass(classFullName);
		if (clsDecl != null && clsDecl.ctor != null) {
			switch (clsDecl.ctor.kind) {
				case IFKMethod(func): ctorArgs = func.args;
				case _:
			}
		}
		var rendered:Array<String> = [];
		var i = 0;
		var ci = 0;
		if (args.length < ctorArgs.length) {
			while (i < args.length && ci < ctorArgs.length) {
				var skipCount = 0;
				var maxSkip = (ctorArgs.length - ci) - (args.length - i);
				if (maxSkip > 0 && !isArgCompatibleWithParam(args[i], ctorArgs[ci].ty)) {
					var found = -1;
					var probe = 1;
					while (probe <= maxSkip) {
						if (!isOptionalType(ctorArgs[ci + probe - 1].ty)) {
							break;
						}
						if (isArgCompatibleWithParam(args[i], ctorArgs[ci + probe].ty)) {
							found = probe;
							break;
						}
						probe = probe + 1;
					}
					if (found > 0) {
						skipCount = found;
					}
				}
				while (skipCount > 0) {
					rendered.push("nil");
					ci = ci + 1;
					skipCount = skipCount - 1;
				}
				if (ci < ctorArgs.length) {
					rendered.push(coerceToDest(args[i], ctorArgs[ci].ty, DestinationRole.Argument(ctorArgs[ci].name)));
					ci = ci + 1;
				} else {
					rendered.push(expr(args[i]));
				}
				i = i + 1;
			}
		} else {
			while (i < args.length) {
				if (i < ctorArgs.length) {
					rendered.push(coerceToDest(args[i], ctorArgs[i].ty, DestinationRole.Argument(ctorArgs[i].name)));
				} else {
					rendered.push(expr(args[i]));
				}
				i = i + 1;
			}
		}
		var mod = types.moduleOf(classFullName);
		var isExternClass = clsDecl != null && IrTypeUtil.hasFlag(clsDecl.metaFlags, DeclMetaFlags.EXTERN);
		var shortName = isExternClass
			? SwiftType.shortNameOf(classFullName)
			: types.libraryTypeName(mod, SwiftType.shortNameOf(classFullName), classFullName);
		if (SwiftInterop.isOutParam(whole.ty, view.symtab) || classFullName == SwiftInterop.OUT_MODULE || mod == SwiftInterop.OUT_MODULE) {
			var outParams:Array<IrType> = typeParams.length == 1 ? typeParams : switch (IrQueries.follow(whole.ty, view.symtab)) {
				case TClass(_, ps) if (ps.length == 1): ps;
				case _: [];
			};
			if (outParams.length == 1) {
				shortName = shortName + "<" + types.of(outParams[0]) + ">";
			}
		}
		var ctorBodyThrows = false;
		if (clsDecl != null && clsDecl.ctor != null) {
			switch (clsDecl.ctor.kind) {
				case IFKMethod(ctorFunc) if (ctorFunc.body != null && containsThrowingCall(ctorFunc.body)):
					ctorBodyThrows = true;
				case _:
			}
		}
		var throwsPrefix = ((fallibility.callThrows(mod, SwiftType.shortNameOf(classFullName), "new", false) || ctorBodyThrows) && suppressResultPropTryDepth == 0) ? "try " : "";
		return throwsPrefix + shortName + "(" + rendered.join(", ") + ")";
	}

	function isArgCompatibleWithParam(arg:IrExpr, paramTy:IrType):Bool {
		switch (unwrapMeta(arg).kind) {
			case EConst(ICNull):
				return isOptionalType(paramTy);
			case EArrayDecl(elems) if (elems.length == 0):
				return switch (IrQueries.follow(IrQueries.unwrapNull(paramTy, view.symtab), view.symtab)) {
					case TClass("Array", _), TClass("std.ReadOnlyArray", _), TClass("ReadOnlyArray", _): true;
					case _: false;
				};
			case EArrayDecl(elems) if (elems.length > 0):
				return switch (IrQueries.follow(IrQueries.unwrapNull(paramTy, view.symtab), view.symtab)) {
					case TClass(tn, tp) if ((tn == "Array" || tn == "std.ReadOnlyArray" || tn == "ReadOnlyArray") && tp.length == 1):
						isTypeCompatibleWith(elems[0].ty, tp[0]);
					case TAbstract(tn, tp, _) if ((tn == "std.ReadOnlyArray" || tn == "ReadOnlyArray") && tp.length == 1):
						isTypeCompatibleWith(elems[0].ty, tp[0]);
					case _: false;
				};
			case EField(target, _, true):
				switch (unwrapMeta(target).kind) {
					case ETypeExpr(fullName) if (view.symtab.findEnum(fullName) != null):
						return isTypeCompatibleWith(TEnum(fullName, []), paramTy);
					case _:
				}
			case _:
		}
		return isTypeCompatibleWith(arg.ty, paramTy);
	}

	function isTypeCompatibleWith(srcTy:IrType, dstTy:IrType):Bool {
		var argTy = IrQueries.follow(IrQueries.unwrapNull(srcTy, view.symtab), view.symtab);
		var targetTy = IrQueries.follow(IrQueries.unwrapNull(dstTy, view.symtab), view.symtab);
		return switch ([argTy, targetTy]) {
			case [TClass(an, ap), TClass(tn, tp)]:
				var isArrA = (an == "Array" || an == "std.ReadOnlyArray" || an == "ReadOnlyArray");
				var isArrT = (tn == "Array" || tn == "std.ReadOnlyArray" || tn == "ReadOnlyArray");
				if (an == tn || (isArrA && isArrT)) {
					if (ap.length == tp.length && ap.length > 0) {
						var allMatch = true;
						var pi = 0;
						while (pi < ap.length) {
							if (!isTypeCompatibleWith(ap[pi], tp[pi])) {
								allMatch = false;
								break;
							}
							pi = pi + 1;
						}
						allMatch;
					} else {
						true;
					}
				} else {
					var cur = view.symtab.findClass(an);
					var ok = false;
					while (cur != null && cur.superClass != null) {
						switch (cur.superClass) {
							case TClass(sn, _):
								if (sn == tn) { ok = true; break; }
								cur = view.symtab.findClass(sn);
							case _: break;
						}
					}
					ok;
				}
			case [TClass(an, _), TInterface(tn, _)]:
				var cur = view.symtab.findClass(an);
				var ok = false;
				while (cur != null && !ok) {
					var ii = 0;
					while (ii < cur.interfaces.length) {
						switch (cur.interfaces[ii]) {
							case TInterface(inName, _) | TClass(inName, _) if (inName == tn):
								ok = true;
							case _:
						}
						ii = ii + 1;
					}
					if (!ok && cur.superClass != null) {
						switch (cur.superClass) {
							case TClass(sn, _): cur = view.symtab.findClass(sn);
							case _: cur = null;
						}
					} else {
						cur = null;
					}
				}
				ok;
			case [TInterface(an, _), TInterface(tn, _)]: an == tn;
			case [TEnum(an, _), TEnum(tn, _)]: an == tn;
			case [TString, TString]: true;
			case [TInt(_), TInt(_)]: true;
			case [TFloat(_), TFloat(_)]: true;
			case [TInt(_), TFloat(_)]: true;
			case [TBool, TBool]: true;
			case [TFn(_, _), TFn(_, _)]: true;
			case [_, TClass("Dynamic", _)]: true;
			case _: false;
		};
	}

	function functionExpr(func:IrFunc, whole:IrExpr):String {
		var resultRet = SwiftType.stdResultParams(func.retTy, view.symtab);
		var savedThrows = currentFuncThrows;
		var savedRet = currentFuncReturnType;
		var savedIsResult = currentFuncIsResult;
		currentFuncThrows = resultRet != null || (func.body != null && containsThrowingCall(func.body));
		currentFuncReturnType = func.retTy;
		currentFuncIsResult = resultRet != null;

		var params:Array<String> = [];
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			var name = SwiftNameEscape.escape(a.name);
			bindLocalName(a, name);
			if (isOptionalType(a.ty) && optionalLocalIds.indexOf(a.id) < 0) {
				optionalLocalIds.push(a.id);
			}
			params.push(name + ": " + types.of(a.ty));
			i = i + 1;
		}
		var throwsKw = currentFuncThrows ? " throws" : "";
		var retTyText = resultRet != null ? types.of(resultRet.ok) : types.of(func.retTy);
		var header = "{ (" + params.join(", ") + ")" + throwsKw + " -> " + retTyText + " in";
		var bodyLines = func.body != null ? blockBodyLines(func.body, 1, !isVoidType(func.retTy)) : [];

		currentFuncThrows = savedThrows;
		currentFuncReturnType = savedRet;
		currentFuncIsResult = savedIsResult;

		if (bodyLines.length == 0) {
			return header + " }";
		}
		if (bodyLines.length == 1) {
			return header + " " + StringTools.trim(bodyLines[0]) + " }";
		}
		return header + "\n" + bodyLines.join("\n") + "\n}";
	}

	function functionExprNonThrowing(func:IrFunc):String {
		var savedThrows = currentFuncThrows;
		var savedRet = currentFuncReturnType;
		var savedIsResult = currentFuncIsResult;
		currentFuncThrows = true;
		currentFuncReturnType = func.retTy;
		currentFuncIsResult = false;

		var params:Array<String> = [];
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			var name = SwiftNameEscape.escape(a.name);
			bindLocalName(a, name);
			if (isOptionalType(a.ty) && optionalLocalIds.indexOf(a.id) < 0) {
				optionalLocalIds.push(a.id);
			}
			params.push(name + ": " + types.of(a.ty));
			i = i + 1;
		}
		var retTyText = types.of(func.retTy);
		var header = "{ (" + params.join(", ") + ") -> " + retTyText + " in";
		var bodyLines = func.body != null ? blockBodyLines(func.body, 2, !isVoidType(func.retTy)) : [];

		currentFuncThrows = savedThrows;
		currentFuncReturnType = savedRet;
		currentFuncIsResult = savedIsResult;

		if (bodyLines.length == 0) {
			return header + " }";
		}
		return header + "\n    do {\n" + bodyLines.join("\n") + "\n    } catch {\n        Swift.fatalError(\"\\(error)\")\n    }\n}";
	}

	function wrapThrowingAsNonThrowing(renderedCallee:String, destArgs:Array<IrFnArg>, destRet:IrType):String {
		var paramDecls:Array<String> = [];
		var callArgs:Array<String> = [];
		var i = 0;
		while (i < destArgs.length) {
			var pName = "_a" + Std.string(i);
			paramDecls.push(pName + ": " + types.of(destArgs[i].ty));
			callArgs.push(pName);
			i = i + 1;
		}
		var retTyText = types.of(destRet);
		var retPrefix = isVoidType(destRet) ? "" : "return ";
		return "{ (" + paramDecls.join(", ") + ") -> " + retTyText + " in do { " + retPrefix + "try " + renderedCallee + "(" + callArgs.join(", ") + ") } catch { Swift.fatalError(\"\\(error)\") } }";
	}

	function varExprInline(v:IrVar, init:Null<IrExpr>):String {
		var lines = varStmtLines(v, init, 0);
		return lines.join("; ");
	}

	function blockExpr(stmts:Array<IrExpr>, whole:IrExpr):String {
		if (stmts.length == 0) {
			return "()";
		}
		if (stmts.length == 1) {
			return expr(stmts[0]);
		}
		if (stmts.length == 2) {
			switch (unwrapMeta(stmts[0]).kind) {
				case EVar(v, init) if (init != null && v.name == "this"):
					switch (unwrapMeta(stmts[1]).kind) {
						case ELocal(lv) if (lv.id == v.id):
							var rendered = expr(init);
							var abs = valueTypeAbstractInfo(init.ty);
							if (abs != null && valueTypeAbstractInfo(lv.ty) == null && types.of(IrQueries.unwrapNull(lv.ty, view.symtab)) == types.of(abs.underlying)) {
								return rendered + "." + abs.field;
							}
							return rendered;
						case EReturn(retExpr) if (retExpr != null):
							switch (unwrapMeta(retExpr).kind) {
								case ELocal(lv) if (lv.id == v.id):
									var rendered = expr(init);
									var abs = valueTypeAbstractInfo(init.ty);
									if (abs != null && valueTypeAbstractInfo(lv.ty) == null && types.of(IrQueries.unwrapNull(lv.ty, view.symtab)) == types.of(abs.underlying)) {
										return rendered + "." + abs.field;
									}
									return rendered;
								case _:
							}
						case _:
					}
				case _:
			}
		}
		var vtAbs = valueTypeAbstractOf(whole.ty);
		if (vtAbs != null) {
			var folded = inlineValueTypeCtorExpr(stmts, vtAbs);
			if (folded != null) {
				return folded;
			}
		}
		var out:Array<String> = [];
		var savedNarrowed = saveNarrowed();
		var builderVarIds:Array<Int> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (unwrapMeta(s).kind) {
				case EVar(v, init) if (init != null):
					switch (unwrapMeta(init).kind) {
						case ENew(clsFull, _, _) if (clsFull == "std.SortedMap" || clsFull == "SortedMap"):
							builderVarIds.push(v.id);
						case _:
					}
				case _:
			}
			var isLast = (i == stmts.length - 1);
			if (isLast && !isVoidType(whole.ty) && isValueExpr(s)) {
				var isBuilderReturn = switch (unwrapMeta(s).kind) {
					case ELocal(v): builderVarIds.indexOf(v.id) >= 0;
					case _: false;
				};
				if (isBuilderReturn) {
					out.push(indent(1) + "return " + expr(s) + ".build()");
				} else {
					var savedRetTy = currentFuncReturnType;
					currentFuncReturnType = whole.ty;
					appendAll(out, returnStmtLines(s, 1));
					currentFuncReturnType = savedRetTy;
				}
			} else {
				appendAll(out, stmtLines(s, 1));
				if (!isLast) {
					updateNarrowedAfterStmt(s);
				}
			}
			i = i + 1;
		}
		restoreNarrowed(savedNarrowed);
		var retTy = isBoolType(whole.ty) ? "Bool" : null;
		return iife(out, isVoidType(whole.ty), containsThrowingCall(whole), retTy);
	}

	function valueTypeAbstractOf(t:Null<IrType>):Null<IrAbstractDecl> {
		if (t == null) {
			return null;
		}
		return switch (t) {
			case TAbstract(fullName, _, _):
				var absDecl = view.getAbstract(fullName);
				(absDecl != null && SwiftType.isValueTypeAbstract(absDecl)) ? absDecl : null;
			case _:
				null;
		};
	}

	function valueTypeAbstractForImpl(fullName:String):Null<String> {
		var cls = view.symtab.findClass(fullName);
		if (cls == null) {
			return null;
		}
		return switch (cls.classKind) {
			case CKAbstractImpl(absFullName):
				var absDecl = view.getAbstract(absFullName);
				(absDecl != null && SwiftType.isValueTypeAbstract(absDecl)) ? absFullName : null;
			case _:
				null;
		};
	}

	function valueTypeFieldName(abs:IrAbstractDecl):Null<String> {
		var implCls = view.symtab.findClass(abs.implFullName);
		if (implCls == null) {
			return null;
		}
		var si = 0;
		while (si < implCls.statics.length) {
			var f = implCls.statics[si];
			if (f.name == "_new") {
				switch (f.kind) {
					case IFKMethod(func) if (func.args.length > 0):
						return SwiftNameEscape.escape(func.args[0].name);
					case _:
				}
			}
			si = si + 1;
		}
		return null;
	}

	function isAbstractInstanceMethod(cls:IrClassDecl, methodName:String):Bool {
		var si = 0;
		while (si < cls.statics.length) {
			var f = cls.statics[si];
			if (f.name == methodName) {
				switch (f.kind) {
					case IFKMethod(func):
						return func.args.length > 0 && func.args[0].name == "this";
					case _:
				}
			}
			si = si + 1;
		}
		return false;
	}

	function inlineValueTypeCtorExpr(stmts:Array<IrExpr>, absDecl:IrAbstractDecl):Null<String> {
		if (stmts.length < 3) {
			return null;
		}
		var thisId = -1;
		switch (stmts[0].kind) {
			case EVar(v, null) if (v.name == "this"):
				thisId = v.id;
			case _:
				return null;
		}
		var last = stmts[stmts.length - 1];
		var returnsThis = switch (last.kind) {
			case ELocal(lv) if (lv.id == thisId): true;
			case EConst(ICThis): true;
			case _: false;
		};
		if (!returnsThis) {
			return null;
		}
		var typeName = SwiftType.resolveTypeName(absDecl.fullName);
		if (stmts.length == 3) {
			switch (stmts[1].kind) {
				case EBinOp(BOAssign, lhs, rhs):
					var isThisAssign = switch (lhs.kind) {
						case ELocal(lv) if (lv.id == thisId): true;
						case EConst(ICThis): true;
						case _: false;
					};
					if (isThisAssign) {
						var rhsText = expr(rhs);
						if (isIntType(rhs.ty) && isFloatLeafType(absDecl.underlying)) {
							rhsText = intToFloatText(rhsText);
						}
						return typeName + "(" + rhsText + ")";
					}
				case _:
			}
		}
		if (stmts.length == 4) {
			switch (stmts[1].kind) {
				case EVar(tmpVar, init) if (init != null):
					switch (stmts[2].kind) {
						case EBinOp(BOAssign, lhs, rhs):
							var isThisAssign = switch (lhs.kind) {
								case ELocal(lv) if (lv.id == thisId): true;
								case EConst(ICThis): true;
								case _: false;
							};
							var isTmpRead = switch (rhs.kind) {
								case ELocal(rv) if (rv.id == tmpVar.id): true;
								case _: false;
							};
							if (isThisAssign && isTmpRead) {
								var initText = expr(init);
								if (isIntType(init.ty) && isFloatLeafType(absDecl.underlying)) {
									initText = intToFloatText(initText);
								}
								return typeName + "(" + initText + ")";
							}
						case _:
					}
				case _:
			}
		}
		return null;
	}

	function isSimpleLocalOrFieldRead(e:IrExpr):Bool {
		var cur = unwrapMetaAndCast(e);
		return switch (cur.kind) {
			case EField(target, _, _):
				switch (unwrapMetaAndCast(target).kind) {
					case ELocal(_): true;
					case _: false;
				}
			case _: false;
		};
	}

	function tryNilCoalescingTernary(cond:IrExpr, thenBranch:IrExpr, elseBranch:IrExpr, destTy:Null<IrType>):Null<String> {
		if (destTy != null && isOptionalType(destTy)) {
			return null;
		}
		var c = unwrapMeta(cond);
		var isEq = switch (c.kind) {
			case EBinOp(BOEq, _, _): true;
			case EBinOp(BONotEq, _, _): false;
			case _: return null;
		};
		var subj:Null<IrExpr> = switch (c.kind) {
			case EBinOp(_, lhs, rhs):
				if (isNullLiteral(rhs)) lhs else if (isNullLiteral(lhs)) rhs else null;
			case _: null;
		};
		if (subj == null || !isSimpleLocalOrFieldRead(subj) || !isOptionalExpr(subj)) {
			return null;
		}
		var nonNullArm = isEq ? elseBranch : thenBranch;
		var nullArm = isEq ? thenBranch : elseBranch;
		if (isNullLiteral(nullArm)) {
			return null;
		}
		var subjKey = nonNullKeyOf(subj);
		var armKey = nonNullKeyOf(nonNullArm);
		if (subjKey == null || armKey == null || subjKey != armKey) {
			return null;
		}
		var prevSup = suppressNarrowing;
		suppressNarrowing = true;
		var subjText = expr(subj);
		suppressNarrowing = prevSup;
		var fallbackText = destTy != null ? coerceToDest(nullArm, destTy, DestinationRole.Return("return")) : expr(nullArm);
		return "(" + subjText + " ?? " + fallbackText + ")";
	}

	function ifExpr(cond:IrExpr, thenBranch:IrExpr, elseBranch:Null<IrExpr>, whole:IrExpr, ?destTy:Null<IrType>, isReturn:Bool = false):String {
		if (elseBranch == null) {
			return iife(ifStmtLines(cond, thenBranch, null, 1), true, containsThrowingCall(cond) || containsThrowingCall(thenBranch));
		}
		if (destTy == null) {
			var tArr = switch (unwrapMeta(thenBranch).kind) {
				case EArrayDecl(elems) if (elems.length == 0): true;
				case _: false;
			};
			var eArr = switch (unwrapMeta(elseBranch).kind) {
				case EArrayDecl(elems) if (elems.length == 0): true;
				case _: false;
			};
			if (tArr && !eArr) {
				var eUnw = IrQueries.follow(IrQueries.unwrapNull(elseBranch.ty, view.symtab), view.symtab);
				switch (eUnw) {
					case TClass("Array", params) if (params.length == 1):
						destTy = eUnw;
					case _:
				}
			} else if (eArr && !tArr) {
				var tUnw = IrQueries.follow(IrQueries.unwrapNull(thenBranch.ty, view.symtab), view.symtab);
				switch (tUnw) {
					case TClass("Array", params) if (params.length == 1):
						destTy = tUnw;
					case _:
				}
			}
		}
		var thenKeys:Array<String> = [];
		var elseKeys:Array<String> = [];
		collectNullCheckKeys(cond, true, thenKeys);
		collectNullCheckKeys(cond, false, elseKeys);
		if (isSimpleExpr(thenBranch) && isSimpleExpr(elseBranch)) {
			var coal = tryNilCoalescingTernary(cond, thenBranch, elseBranch, destTy);
			if (coal != null) {
				return coal;
			}
			var condText = boolCondText(cond);
			var pt = pushNarrowed(thenKeys);
			var thenText = destTy != null ? coerceToDest(thenBranch, destTy, DestinationRole.Return("return")) : expr(thenBranch);
			popNarrowed(pt);
			var pe = pushNarrowed(elseKeys);
			var elseText = destTy != null ? coerceToDest(elseBranch, destTy, DestinationRole.Return("return")) : expr(elseBranch);
			popNarrowed(pe);
			if (destTy != null && !isOptionalType(destTy)) {
				var thenCastOpt = castLaundersOptional(thenBranch) || isOptionalType(unwrapMeta(thenBranch).ty) || switch (unwrapMeta(thenBranch).kind) {
					case ECast(inner, _, _): isOptionalType(inner.ty);
					case _: false;
				};
				if (thenCastOpt && StringTools.endsWith(thenText, "!") && !StringTools.endsWith(thenText, ")!")) {
					thenText = "(" + thenText.substr(0, thenText.length - 1) + ")!";
				}
				var elseCastOpt = castLaundersOptional(elseBranch) || isOptionalType(unwrapMeta(elseBranch).ty) || switch (unwrapMeta(elseBranch).kind) {
					case ECast(inner, _, _): isOptionalType(inner.ty);
					case _: false;
				};
				if (elseCastOpt && StringTools.endsWith(elseText, "!") && !StringTools.endsWith(elseText, ")!")) {
					elseText = "(" + elseText.substr(0, elseText.length - 1) + ")!";
				}
			}
			if (isReturn && destTy != null && !isOptionalType(destTy)) {
				var fatalText = "({ () -> " + types.of(destTy) + " in Swift.fatalError(\"unreachable nil\") }())";
				if (thenText == "nil" && elseText != "nil") {
					thenText = fatalText;
				} else if (elseText == "nil" && thenText != "nil") {
					elseText = fatalText;
				}
			}
			return "(" + condText + " ? " + thenText + " : " + elseText + ")";
		}
		var out:Array<String> = [];
		out.push("  if " + boolCondText(cond) + " {");
		var pt = pushNarrowed(thenKeys);
		if (destTy != null) {
			appendAll(out, hoistValueToTargetLines(thenBranch, null, destTy, true, 2));
		} else {
			appendAll(out, blockBodyLines(thenBranch, 2, true));
		}
		popNarrowed(pt);
		out.push("  } else {");
		var pe = pushNarrowed(elseKeys);
		if (destTy != null) {
			appendAll(out, hoistValueToTargetLines(elseBranch, null, destTy, true, 2));
		} else {
			appendAll(out, blockBodyLines(elseBranch, 2, true));
		}
		popNarrowed(pe);
		out.push("  }");
		var retTy:Null<String> = null;
		if (isBoolType(whole.ty)) {
			retTy = "Bool";
		} else {
			var ifaceCandidate:Null<IrType> = if (destTy != null) {
				switch (IrQueries.follow(IrQueries.unwrapNull(destTy, view.symtab), view.symtab)) {
					case TInterface(_, _): destTy;
					case _: null;
				}
			} else {
				switch (IrQueries.follow(IrQueries.unwrapNull(whole.ty, view.symtab), view.symtab)) {
					case TInterface(_, _): whole.ty;
					case _: null;
				}
			};
			if (ifaceCandidate != null) {
				var it = types.of(ifaceCandidate);
				if (it != "Any" && it != "Void") {
					retTy = it;
				}
			}
		}
		return iife(out, false, containsThrowingCall(cond) || containsThrowingCall(thenBranch) || containsThrowingCall(elseBranch), retTy);
	}

	function arrayDeclExpr(elements:Array<IrExpr>, arrayTy:IrType):String {
		imports.runtime(SwiftRuntime.ARRAY_CLASS);
		var isReadOnly = SwiftArrayBoundary.isReadOnlyArray(arrayTy, view.symtab);
		var elemTy:Null<IrType> = switch (IrQueries.follow(arrayTy, view.symtab)) {
			case TClass("Array", params) if (params.length == 1): params[0];
			case _: null;
		};
		if (elements.length == 1 && isArrayComprehensionLoop(elements[0])) {
			var elemTyText = elemTy != null ? types.of(elemTy) : "Any";
			var compName = "_comp";
			if (reservedNames.indexOf(compName) >= 0) {
				var cs = 1;
				while (reservedNames.indexOf(compName + "_" + Std.string(cs)) >= 0) {
					cs = cs + 1;
				}
				compName = compName + "_" + Std.string(cs);
			}
			reserveName(compName);
			var lines:Array<String> = [];
			lines.push("    let " + compName + ": BoringArray<" + elemTyText + "> = BoringArray([])");
			appendAll(lines, arrayComprehensionLines(elements[0], compName, elemTy, 1));
			lines.push("    return " + compName);
			var iifeText = iife(lines, false, containsThrowingCall(elements[0]), "BoringArray<" + elemTyText + ">");
			if (isReadOnly) {
				return "ReadOnlyArray(" + iifeText + ")";
			}
			return iifeText;
		}
		var rendered:Array<String> = [];
		var i = 0;
		while (i < elements.length) {
			if (elemTy != null) {
				rendered.push(coerceToDest(elements[i], elemTy, DestinationRole.Assignment("elem")));
			} else {
				rendered.push(expr(elements[i]));
			}
			i = i + 1;
		}
		if (isReadOnly) {
			return "ReadOnlyArray(BoringArray([" + rendered.join(", ") + "]))";
		}
		var declElemTy = elemTy;
		if (elements.length > 0 && (declElemTy == null || switch (IrQueries.follow(declElemTy, view.symtab)) { case TParam(_): true; case _: false; })) {
			declElemTy = elements[0].ty;
		}
		if (declElemTy != null) {
			var elemTyText = types.of(declElemTy);
			if (elemTyText != "Any" && (elements.length == 0 || elemTyText.indexOf(".") >= 0)) {
				return "BoringArray<" + elemTyText + ">([" + rendered.join(", ") + "])";
			}
		}
		return "BoringArray([" + rendered.join(", ") + "])";
	}

	function isArrayComprehensionLoop(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): isArrayComprehensionLoop(inner);
			case ERangeFor(_, _, _, _), EWhile(_, _, _): true;
			case EBlock(stmts) if (stmts.length > 0): isArrayComprehensionLoop(stmts[stmts.length - 1]);
			case _: false;
		};
	}

	function arrayComprehensionLines(e:IrExpr, compName:String, elemTy:Null<IrType>, indentLevel:Int):Array<String> {
		var pad = indent(indentLevel);
		return switch (e.kind) {
			case EMeta(_, inner):
				arrayComprehensionLines(inner, compName, elemTy, indentLevel);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				var name = SwiftNameEscape.escape(iterVar.name);
				bindLocalName(iterVar, name);
				var startText = isLengthFieldExpr(startExpr) ? "Int32(" + expr(startExpr) + ")" : expr(startExpr);
				var endText = isLengthFieldExpr(endExpr) ? "Int32(" + expr(endExpr) + ")" : expr(endExpr);
				if (isIntLiteralExpr(startExpr) && isIntLiteralExpr(endExpr) && !StringTools.startsWith(startText, "Int32(")) {
					startText = "Int32(" + startText + ")";
				}
				var out:Array<String> = [pad + "for " + name + " in stride(from: " + startText + ", to: " + endText + ", by: 1) {"];
				appendAll(out, arrayComprehensionLines(body, compName, elemTy, indentLevel + 1));
				out.push(pad + "}");
				out;
			case EWhile(cond, body, isDoWhile):
				var out:Array<String> = [];
				if (isDoWhile) {
					out.push(pad + "repeat {");
					appendAll(out, arrayComprehensionLines(body, compName, elemTy, indentLevel + 1));
					out.push(pad + "} while " + expr(cond));
				} else {
					out.push(pad + "while " + expr(cond) + " {");
					appendAll(out, arrayComprehensionLines(body, compName, elemTy, indentLevel + 1));
					out.push(pad + "}");
				}
				out;
			case EIf(cond, thenBranch, elseBranch):
				var out:Array<String> = [pad + "if " + expr(cond) + " {"];
				appendAll(out, arrayComprehensionLines(thenBranch, compName, elemTy, indentLevel + 1));
				if (elseBranch != null) {
					out.push(pad + "} else {");
					appendAll(out, arrayComprehensionLines(elseBranch, compName, elemTy, indentLevel + 1));
				}
				out.push(pad + "}");
				out;
			case EBlock(stmts):
				var out:Array<String> = [];
				var i = 0;
				while (i < stmts.length) {
					if (i == stmts.length - 1) {
						appendAll(out, arrayComprehensionLines(stmts[i], compName, elemTy, indentLevel));
					} else {
						appendAll(out, stmtLines(stmts[i], indentLevel));
					}
					i = i + 1;
				}
				out;
			case _:
				var valText = elemTy != null ? coerceToDest(e, elemTy, DestinationRole.Assignment("elem")) : expr(e);
				[pad + compName + ".push(" + valText + ")"];
		};
	}

	function objectDeclExpr(typeId:Int, fields:Array<IrObjectField>, objTy:IrType):String {
		var anonFields:Array<IrAnonField> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			anonFields.push({name: f.name, ty: f.expr.ty, isOptional: false, isFinal: false});
			i = i + 1;
		}
		var sig = SwiftDecl.structureSignature(anonFields);
		var nominal:Null<bir.IrAst.IrTypedefDecl> = structLookup != null ? structLookup(sig) : null;
		var targetFields:Null<Array<IrAnonField>> = switch (unwrapNullKeepingTypedef(objTy)) {
			case TTypedef(_, fullName, _, target):
				var td = view.symtab.findTypedef(fullName);
				var resolvedTarget = td != null ? td.target : target;
				resolvedTarget != null ? switch (IrQueries.follow(resolvedTarget, view.symtab)) {
					case TAnon(_, tf): tf;
					case _: null;
				} : null;
			case _:
				switch (IrQueries.follow(objTy, view.symtab)) {
					case TAnon(_, tf): tf;
					case _: null;
				};
		};
		var args:Array<String> = [];
		var fieldPairs:Array<{rawName:String, name:String, text:String}> = [];
		var fi = 0;
		while (fi < fields.length) {
			var f = fields[fi];
			var destFieldTy:IrType = f.expr.ty;
			if (targetFields != null) {
				var tfi = 0;
				while (tfi < targetFields.length) {
					if (targetFields[tfi].name == f.name) {
						destFieldTy = targetFields[tfi].ty;
						break;
					}
					tfi = tfi + 1;
				}
			}
			var valText = coerceToDest(f.expr, destFieldTy, DestinationRole.Assignment(f.name));
			fieldPairs.push({rawName: f.name, name: SwiftNameEscape.escape(f.name), text: valText});
			fi = fi + 1;
		}
		var sortedPairs = fieldPairs.copy();
		var si = 1;
		while (si < sortedPairs.length) {
			var cur = sortedPairs[si];
			var sj = si - 1;
			while (sj >= 0 && sortedPairs[sj].rawName > cur.rawName) {
				sortedPairs[sj + 1] = sortedPairs[sj];
				sj = sj - 1;
			}
			sortedPairs[sj + 1] = cur;
			si = si + 1;
		}
		var pi = 0;
		while (pi < sortedPairs.length) {
			args.push(sortedPairs[pi].name + ": " + sortedPairs[pi].text);
			pi = pi + 1;
		}
		switch (objTy) {
			case TTypedef(_, fullName, _, _):
				return SwiftType.resolveTypeName(fullName) + "(" + args.join(", ") + ")";
			case _:
		}
		if (nominal != null) {
			return SwiftType.resolveTypeName(nominal.fullName) + "(" + args.join(", ") + ")";
		}
		return switch (IrQueries.follow(objTy, view.symtab)) {
			case TTypedef(_, fullName, _, _):
				SwiftType.resolveTypeName(fullName) + "(" + args.join(", ") + ")";
			case _:
				"(" + args.join(", ") + ")";
		};
	}

	function resultCtorCall(e:IrExpr):Null<{isOk:Bool, arg:IrExpr}> {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: break;
			}
		}
		return switch (cur.kind) {
			case ECall({kind: EField({kind: ETypeExpr(fullName)}, fieldName, true)}, args)
				if (SwiftType.isStdResultEnum(fullName) && args.length == 1 && (fieldName == "Ok" || fieldName == "Err")):
				{isOk: fieldName == "Ok", arg: args[0]};
			case ECall({kind: ETypeExpr(fullName)}, args)
				if (args.length == 1 && (fullName == "Ok" || fullName == "std.Result.Ok" || fullName == "Err" || fullName == "std.Result.Err")):
				{isOk: fullName == "Ok" || fullName == "std.Result.Ok", arg: args[0]};
			case _:
				null;
		};
	}

	function isLocalUsedAsResult(varId:Int, node:Null<IrExpr>):Bool {
		if (node == null) {
			return false;
		}
		var isTargetLocal = function(e:IrExpr):Bool {
			return switch (unwrapMeta(e).kind) {
				case ELocal(v): v.id == varId;
				case _: false;
			};
		};
		return switch (node.kind) {
			case EEnumIndex(inner): isTargetLocal(inner) || isLocalUsedAsResult(varId, inner);
			case EEnumParameter(inner, _, _, _): isTargetLocal(inner) || isLocalUsedAsResult(varId, inner);
			case ESwitch(subject, cases, defaultBody, _):
				if (isTargetLocal(subject) || isLocalUsedAsResult(varId, subject)) {
					return true;
				}
				var i = 0;
				while (i < cases.length) {
					if (isLocalUsedAsResult(varId, cases[i].body)) {
						return true;
					}
					i = i + 1;
				}
				isLocalUsedAsResult(varId, defaultBody);
			case EReturn(value): value != null && (isTargetLocal(value) || isLocalUsedAsResult(varId, value));
			case EMeta(_, inner) | ECast(inner, _, _) | EUnOp(_, _, inner) | EField(inner, _, _) | EThrow(inner):
				isLocalUsedAsResult(varId, inner);
			case EVar(_, init): isLocalUsedAsResult(varId, init);
			case EBinOp(_, lhs, rhs) | EArray(lhs, rhs):
				isLocalUsedAsResult(varId, lhs) || isLocalUsedAsResult(varId, rhs);
			case EIf(cond, t, el):
				isLocalUsedAsResult(varId, cond) || isLocalUsedAsResult(varId, t) || isLocalUsedAsResult(varId, el);
			case EWhile(cond, body, _):
				isLocalUsedAsResult(varId, cond) || isLocalUsedAsResult(varId, body);
			case ERangeFor(_, s, en, body):
				isLocalUsedAsResult(varId, s) || isLocalUsedAsResult(varId, en) || isLocalUsedAsResult(varId, body);
			case EBlock(stmts) | EArrayDecl(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (isLocalUsedAsResult(varId, stmts[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case ECall(callee, args):
				if (isLocalUsedAsResult(varId, callee)) {
					return true;
				}
				var i = 0;
				while (i < args.length) {
					if (isLocalUsedAsResult(varId, args[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (isLocalUsedAsResult(varId, args[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (isLocalUsedAsResult(varId, fields[i].expr)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case ETry(body, catches):
				if (isLocalUsedAsResult(varId, body)) {
					return true;
				}
				var i = 0;
				while (i < catches.length) {
					if (isLocalUsedAsResult(varId, catches[i].body)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EFunction(fn):
				isLocalUsedAsResult(varId, fn.body);
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
				false;
		};
	}

	function isResultReturningCall(e:IrExpr):Bool {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: break;
			}
		}
		return switch (cur.kind) {
			case ECall({kind: EField(target, fieldName, true)}, _):
				switch (target.kind) {
					case ETypeExpr(fullName) if (!SwiftType.isStdResultEnum(fullName)):
						if ((fullName == "std.Fs" || fullName == "std.Process" || fullName == "std.Env") && SwiftType.isStdResultType(cur.ty, view.symtab)) {
							var hk = hostEdgeKeyFor(fullName, fieldName);
							if (hk != null && SwiftHostEdges.doesThrow(hk)) {
								return true;
							}
						}
						fallibility.isResultReturning(moduleOf(fullName), shortNameOf(fullName), fieldName, true);
					case _:
						switch (IrQueries.follow(target.ty, view.symtab)) {
							case TTypeRef(inner):
								switch (IrQueries.follow(inner, view.symtab)) {
									case TClass(fullName, _) | TInterface(fullName, _):
										fallibility.isResultReturning(moduleOf(fullName), shortNameOf(fullName), fieldName, true);
									case _:
										false;
								}
							case _:
								false;
						}
				}
			case ECall({kind: EField(target, fieldName, false)}, _):
				switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
					case TClass(fullName, _) | TInterface(fullName, _):
						fallibility.isResultReturning(moduleOf(fullName), shortNameOf(fullName), fieldName, false);
					case TTypeRef(inner):
						switch (IrQueries.follow(inner, view.symtab)) {
							case TClass(fullName, _) | TInterface(fullName, _):
								fallibility.isResultReturning(moduleOf(fullName), shortNameOf(fullName), fieldName, true);
							case _:
								false;
						}
					case _:
						false;
				}
			case ECall({kind: ELocal(v)}, _):
				switch (IrQueries.follow(IrQueries.unwrapNull(v.ty, view.symtab), view.symtab)) {
					case TFn(_, retTy):
						SwiftType.isStdResultType(retTy, view.symtab);
					case _:
						false;
				}
			case EBlock(stmts) if (stmts.length > 0):
				isResultReturningCall(stmts[stmts.length - 1]);
			case _:
				false;
		};
	}

	function lookupEnumSubjectBinding(raw:String):Null<String> {
		var i = activeEnumSubjectBindings.length - 1;
		while (i >= 0) {
			if (activeEnumSubjectBindings[i].raw == raw) {
				return activeEnumSubjectBindings[i].tmp;
			}
			i = i - 1;
		}
		return null;
	}

	function enumIndexExpr(inner:IrExpr):String {
		switch (inner.kind) {
			case EConst(ICInt(n)):
				return Std.string(n);
			case _:
		}
		var target = expr(inner);
		var bound = lookupEnumSubjectBinding(target);
		if (SwiftType.isStdResultType(inner.ty, view.symtab)) {
			if (bound != null) {
				target = bound;
			} else if (isResultReturningCall(inner)) {
				imports.runtime("BoringResult");
				imports.runtime("boringCapture");
				target = "(boringCapture { " + target + " } as " + types.of(inner.ty) + ")";
			}
			return "({ () -> Int32 in switch " + target + " { case .ok: return 0; case .err: return 1 } }())";
		}
		var en = switch (IrQueries.follow(inner.ty, view.symtab)) {
			case TEnum(fullName, _): view.symtab.findEnum(fullName);
			case _: null;
		};
		if (en == null) {
			return "0";
		}
		if (SwiftType.isStdResultEnum(en.fullName)) {
			if (bound != null) {
				target = bound;
			} else if (isResultReturningCall(inner)) {
				imports.runtime("BoringResult");
				imports.runtime("boringCapture");
				target = "(boringCapture { " + target + " } as " + types.of(inner.ty) + ")";
			}
			return "({ () -> Int32 in switch " + target + " { case .ok: return 0; case .err: return 1 } }())";
		}
		if (bound != null) {
			target = bound;
		}
		var arms:Array<String> = [];
		var i = 0;
		while (i < en.ctors.length) {
			var c = en.ctors[i];
			var pat = "." + SwiftNameEscape.escape(SwiftDecl.lowerFirst(c.name));
			arms.push("case " + pat + ": return " + c.index);
			i = i + 1;
		}
		return "({ () -> Int32 in switch " + target + " { " + arms.join("; ") + " } }())";
	}

	function enumParamExpr(inner:IrExpr, enumFullName:String, ctorName:String, paramIndex:Int, resultTy:IrType):String {
		var target = expr(inner);
		var bound = lookupEnumSubjectBinding(target);
		if (SwiftType.isStdResultEnum(enumFullName)) {
			if (bound != null) {
				target = bound;
			} else if (isResultReturningCall(inner)) {
				imports.runtime("BoringResult");
				imports.runtime("boringCapture");
				target = "(boringCapture { " + target + " } as " + types.of(inner.ty) + ")";
			}
			var caseName = ctorName == "Ok" ? ".ok" : ".err";
			var retTyText = types.of(resultTy);
			return "({ () -> " + retTyText + " in switch " + target + " { case " + caseName + "(let _v): return _v; default: Swift.fatalError(\"enum param mismatch\") } }())";
		}
		if (bound != null) {
			target = bound;
		}
		var en = view.symtab.findEnum(enumFullName);
		if (en == null) {
			return target;
		}
		var ctor:Null<IrEnumCtor> = null;
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].name == ctorName) {
				ctor = en.ctors[i];
				break;
			}
			i = i + 1;
		}
		if (ctor == null || paramIndex < 0 || paramIndex >= ctor.args.length) {
			return target;
		}
		var pats:Array<String> = [];
		var ai = 0;
		while (ai < ctor.args.length) {
			pats.push(ai == paramIndex ? "let _v" : "let _u" + Std.string(ai));
			ai = ai + 1;
		}
		var casePat = "." + SwiftNameEscape.escape(SwiftDecl.lowerFirst(ctorName)) + "(" + pats.join(", ") + ")";
		var retTyText = types.of(resultTy);
		if (en.ctors.length == 1) {
			return "({ () -> " + retTyText + " in switch " + target + " { case " + casePat + ": return _v } }())";
		}
		return "({ () -> " + retTyText + " in switch " + target + " { case " + casePat + ": return _v; default: Swift.fatalError(\"enum param mismatch\") } }())";
	}

	// ------------------------------------------------------------------
	// Helpers
	// ------------------------------------------------------------------

	function stdString(arg:IrExpr):String {
		var text = expr(arg);
		if (isStringType(arg.ty) && !isOptionalType(arg.ty)) {
			return text;
		}
		if (isOptionalType(arg.ty)) {
			var unwrapped = IrQueries.unwrapNull(arg.ty, view.symtab);
			var nnKey:Null<String> = nonNullKeyOf(arg);
			if (nnKey != null && narrowedNonNullKeys.indexOf(nnKey) >= 0) {
				if (isStringType(unwrapped)) {
					return text;
				}
				if (isFloatLeafType(unwrapped)) {
					imports.runtime("BoringArray");
					return "Array(boringFormatFloat(Double(" + text + ")).utf16)";
				}
				return "Array(String(describing: " + text + ").utf16)";
			}
			if (isStringType(unwrapped)) {
				return "(" + text + " ?? Array(\"null\".utf16))";
			}
			if (isFloatLeafType(unwrapped)) {
				imports.runtime("BoringArray");
				return "Array((" + text + ".map { boringFormatFloat(Double($0)) } ?? \"null\").utf16)";
			}
			return "Array((" + text + ".map { String(describing: $0) } ?? \"null\").utf16)";
		}
		if (isFloatLeafType(arg.ty)) {
			imports.runtime("BoringArray");
			return "Array(boringFormatFloat(Double(" + text + ")).utf16)";
		}
		return "Array(String(describing: " + text + ").utf16)";
	}

	function nullCheckLocalId(cond:IrExpr, isEqNull:Bool):Int {
		var targetOp = isEqNull ? BOEq : BONotEq;
		return switch (cond.kind) {
			case EMeta(_, inner):
				nullCheckLocalId(inner, isEqNull);
			case EBinOp(op, lhs, rhs) if (op == targetOp):
				if (isNullLiteral(rhs)) {
					localIdOf(lhs);
				} else if (isNullLiteral(lhs)) {
					localIdOf(rhs);
				} else {
					-1;
				}
			case _:
				-1;
		};
	}

	function localIdOf(e:IrExpr):Int {
		return switch (e.kind) {
			case ELocal(v): v.id;
			case EMeta(_, inner): localIdOf(inner);
			case _: -1;
		};
	}

	function collectStringConcatParts(e:IrExpr, out:Array<IrExpr>):Void {
		switch (e.kind) {
			case EMeta(_, inner):
				collectStringConcatParts(inner, out);
			case EBinOp(BOAdd, l, r) if (isStringType(e.ty) || isStringType(l.ty) || isStringType(r.ty)):
				collectStringConcatParts(l, out);
				collectStringConcatParts(r, out);
			case _:
				out.push(e);
		}
	}

	function stringConcatPart(e:IrExpr):String {
		var s = (isStringType(e.ty) && !isOptionalType(e.ty)) ? expr(e) : stdString(e);
		return StringTools.startsWith(s, "try ") ? "(" + s + ")" : s;
	}

	function ensureFloatArg(e:IrExpr):String {
		var text = expr(e);
		return isIntType(e.ty) ? intToFloatText(text) : text;
	}

	function nonNullKeyOf(e:IrExpr):Null<String> {
		return switch (e.kind) {
			case ELocal(v): "L:" + v.id;
			case EField(target, fieldName, false):
				var baseKey = nonNullKeyOf(target);
				if (baseKey != null) {
					baseKey + "." + fieldName;
				} else {
					var tCur = target;
					while (true) {
						switch (tCur.kind) {
							case EMeta(_, inner): tCur = inner;
							case _: break;
						}
					}
					switch (tCur.kind) {
						case EConst(ICThis): "T:" + fieldName;
						case _: null;
					}
				}
			case EMeta(_, inner): nonNullKeyOf(inner);
			case _: null;
		};
	}

	function collectNullCheckKeys(cond:IrExpr, isNotNull:Bool, out:Array<String>):Void {
		switch (cond.kind) {
			case EMeta(_, inner):
				collectNullCheckKeys(inner, isNotNull, out);
			case EBinOp(op, lhs, rhs):
				if (isNotNull && op == BONotEq) {
					var key = isNullLiteral(rhs) ? nonNullKeyOf(lhs) : (isNullLiteral(lhs) ? nonNullKeyOf(rhs) : null);
					if (key != null && out.indexOf(key) < 0) out.push(key);
				} else if (!isNotNull && op == BOEq) {
					var key = isNullLiteral(rhs) ? nonNullKeyOf(lhs) : (isNullLiteral(lhs) ? nonNullKeyOf(rhs) : null);
					if (key != null && out.indexOf(key) < 0) out.push(key);
				} else if (isNotNull && op == BOBoolAnd) {
					collectNullCheckKeys(lhs, true, out);
					collectNullCheckKeys(rhs, true, out);
				} else if (!isNotNull && op == BOBoolOr) {
					collectNullCheckKeys(lhs, false, out);
					collectNullCheckKeys(rhs, false, out);
				}
			case ECall(callee, args) if (isNotNull && args.length == 2):
				switch (unwrapMeta(callee).kind) {
					case EField(t, "isOfType", _):
						switch (unwrapMeta(t).kind) {
							case ETypeExpr("Std"):
								var key = nonNullKeyOf(args[0]);
								if (key != null && out.indexOf(key) < 0) out.push(key);
							case _:
						}
					case _:
				}
			case _:
		}
	}

	function pushNarrowed(keys:Array<String>):Int {
		var count = 0;
		var i = 0;
		while (i < keys.length) {
			var k = keys[i];
			if (narrowedNonNullKeys.indexOf(k) < 0) {
				narrowedNonNullKeys.push(k);
				count = count + 1;
			}
			i = i + 1;
		}
		return count;
	}

	function popNarrowed(count:Int):Void {
		var i = 0;
		while (i < count && narrowedNonNullKeys.length > 0) {
			narrowedNonNullKeys.pop();
			i = i + 1;
		}
	}

	function thenAssignsNonNull(stmt:IrExpr, key:String):Bool {
		return switch (stmt.kind) {
			case EMeta(_, inner): thenAssignsNonNull(inner, key);
			case EBlock(stmts):
				var i = stmts.length - 1;
				while (i >= 0) {
					if (thenAssignsNonNull(stmts[i], key)) {
						return true;
					}
					i = i - 1;
				}
				false;
			case EBinOp(BOAssign, lhs, rhs):
				nonNullKeyOf(lhs) == key && !isPossiblyNullExpr(rhs);
			case _: false;
		};
	}

	function guardNonNullKeysAfter(stmt:IrExpr):Array<String> {
		return switch (stmt.kind) {
			case EMeta(_, inner): guardNonNullKeysAfter(inner);
			case EIf(cond, thenBranch, null):
				var keys:Array<String> = [];
				collectNullCheckKeys(cond, false, keys);
				if (alwaysExits(thenBranch)) {
					return keys;
				}
				var result:Array<String> = [];
				var ki = 0;
				while (ki < keys.length) {
					if (thenAssignsNonNull(thenBranch, keys[ki])) {
						result.push(keys[ki]);
					}
					ki = ki + 1;
				}
				result;
			case _: [];
		};
	}

	function saveNarrowed():Array<String> {
		var copy:Array<String> = [];
		var i = 0;
		while (i < narrowedNonNullKeys.length) {
			copy.push(narrowedNonNullKeys[i]);
			i = i + 1;
		}
		return copy;
	}

	function restoreNarrowed(saved:Array<String>):Void {
		while (narrowedNonNullKeys.length > 0) {
			narrowedNonNullKeys.pop();
		}
		var i = 0;
		while (i < saved.length) {
			narrowedNonNullKeys.push(saved[i]);
			i = i + 1;
		}
	}

	function removeNarrowedKey(key:String):Void {
		var i = 0;
		while (i < narrowedNonNullKeys.length) {
			if (narrowedNonNullKeys[i] == key) {
				narrowedNonNullKeys.splice(i, 1);
				return;
			}
			i = i + 1;
		}
	}

	function isPossiblyNullExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): isPossiblyNullExpr(inner);
			case EConst(ICNull): true;
			case EIf(_, thenBranch, elseBranch):
				if (elseBranch == null) {
					isPossiblyNullExpr(thenBranch);
				} else {
					isPossiblyNullExpr(thenBranch) || isPossiblyNullExpr(elseBranch);
				}
			case EBlock(stmts) if (stmts.length > 0): isPossiblyNullExpr(stmts[stmts.length - 1]);
			case ECall(callee, _):
				var isMapGet = switch (unwrapMeta(callee).kind) {
					case EField(subj, "get", false):
						switch (IrQueries.follow(IrQueries.unwrapNull(subj.ty, view.symtab), view.symtab)) {
							case TClass(fn, _):
								fn == "runtime.SortedTable.SortedMapTable"
								|| fn == "runtime.SortedMapTable"
								|| fn == "std.SortedMapTable"
								|| fn == "SortedMapTable"
								|| fn == "std.SortedMap"
								|| fn == "SortedMap"
								|| fn == "std.HashMap"
								|| fn == "HashMap"
								|| fn == "haxe.ds.Map"
								|| fn == "Map";
							case _: false;
						}
					case _: false;
				};
				if (isMapGet || isOptionalType(e.ty) || isOptionalExpr(e)) {
					true;
				} else {
					switch (IrQueries.follow(IrQueries.unwrapNull(callee.ty, view.symtab), view.symtab)) {
						case TFn(_, ret): isOptionalType(ret);
						case _: false;
					}
				}
			case _: isOptionalType(e.ty);
		};
	}

	function isDefinitelyNonNull(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): isDefinitelyNonNull(inner);
			case EConst(ICNull): false;
			case EArrayDecl(_), EObjectDecl(_), ENew(_, _, _): true;
			case ELocal(v):
				var key = nonNullKeyOf(e);
				!isOptionalType(e.ty) && !isOptionalType(v.ty) && optionalLocalIds.indexOf(v.id) < 0
					|| (key != null && narrowedNonNullKeys.indexOf(key) >= 0);
			case EIf(cond, thenBranch, elseBranch) if (elseBranch != null):
				var thenKeys:Array<String> = [];
				var elseKeys:Array<String> = [];
				collectNullCheckKeys(cond, true, thenKeys);
				collectNullCheckKeys(cond, false, elseKeys);
				var pt = pushNarrowed(thenKeys);
				var tOk = isDefinitelyNonNull(thenBranch);
				popNarrowed(pt);
				var pe = pushNarrowed(elseKeys);
				var eOk = isDefinitelyNonNull(elseBranch);
				popNarrowed(pe);
				tOk && eOk;
			case EBlock(stmts) if (stmts.length > 0): isDefinitelyNonNull(stmts[stmts.length - 1]);
			case _: !isOptionalType(e.ty) && !isNullLiteral(e);
		};
	}

	function updateNarrowedAfterStmt(stmt:IrExpr):Void {
		switch (stmt.kind) {
			case EMeta(_, inner):
				updateNarrowedAfterStmt(inner);
			case EIf(_, _, null):
				var guardKeys = guardNonNullKeysAfter(stmt);
				if (guardKeys.length > 0) {
					pushNarrowed(guardKeys);
				}
			case EVar(v, init) if (init != null):
				var key = "L:" + v.id;
				if (isDefinitelyNonNull(init)) {
					if (narrowedNonNullKeys.indexOf(key) < 0) {
						narrowedNonNullKeys.push(key);
					}
				} else {
					removeNarrowedKey(key);
				}
			case EBinOp(BOAssign, lhs, rhs):
				var key = nonNullKeyOf(lhs);
				if (key != null) {
					if (isDefinitelyNonNull(rhs)) {
						if (narrowedNonNullKeys.indexOf(key) < 0) {
							narrowedNonNullKeys.push(key);
						}
					} else {
						removeNarrowedKey(key);
					}
				}
			case ESwitch(_, cases, defaultBody, _):
				var liveBody:Null<IrExpr> = null;
				var liveCount = 0;
				var ci = 0;
				while (ci < cases.length) {
					var cb = cases[ci].body;
					if (!alwaysExits(cb)) {
						liveBody = cb;
						liveCount = liveCount + 1;
					}
					ci = ci + 1;
				}
				if (defaultBody != null && !alwaysExits(defaultBody)) {
					liveBody = defaultBody;
					liveCount = liveCount + 1;
				}
				if (liveCount == 1 && liveBody != null) {
					switch (unwrapMeta(liveBody).kind) {
						case EBlock(bstmts):
							var bi = 0;
							while (bi < bstmts.length) {
								updateNarrowedAfterStmt(bstmts[bi]);
								bi = bi + 1;
							}
						case _:
							updateNarrowedAfterStmt(liveBody);
					}
				}
			case _:
		}
	}

	function alwaysExits(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): alwaysExits(inner);
			case EReturn(_), EThrow(_), EBreak, EContinue: true;
			case EBlock(stmts) if (stmts.length > 0): alwaysExits(stmts[stmts.length - 1]);
			case EIf(_, thenBranch, elseBranch) if (elseBranch != null): alwaysExits(thenBranch) && alwaysExits(elseBranch);
			case _: false;
		};
	}

	function isLengthFieldExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): isLengthFieldExpr(inner);
			case EField(target, "length", false):
				isStringType(target.ty)
					|| SwiftArrayBoundary.isMutableArray(target.ty, view.symtab)
					|| SwiftArrayBoundary.isReadOnlyArray(target.ty, view.symtab)
					|| (switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
						case TClass("haxe.io.Bytes", _): true;
						case _: false;
					});
			case _: false;
		};
	}

	function isIntLiteralExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): isIntLiteralExpr(inner);
			case EConst(ICInt(_)): true;
			case EUnOp(UONeg, _, operand): isIntLiteralExpr(operand);
			case _: false;
		};
	}

	static function unwrapNullKeepingTypedef(ty:IrType):IrType {
		var cur = ty;
		var depth = 0;
		while (depth < 16) {
			switch (cur) {
				case TNull(inner):
					cur = inner;
				case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
					cur = params[0];
				case _:
					return cur;
			}
			depth = depth + 1;
		}
		return cur;
	}

	function tryObjectDeclForDest(value:IrExpr, destTy:Null<IrType>):Null<String> {
		if (destTy == null) {
			return null;
		}
		var cur = value;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: break;
			}
		}
		var fields:Null<Array<IrObjectField>> = switch (cur.kind) {
			case EObjectDecl(_, f): f;
			case _: null;
		};
		if (fields == null) {
			return null;
		}
		var unwrappedDest = unwrapNullKeepingTypedef(destTy);
		var tdFullName:Null<String> = null;
		var embeddedTarget:Null<IrType> = null;
		switch (unwrappedDest) {
			case TTypedef(_, fullName, _, target):
				tdFullName = fullName;
				embeddedTarget = target;
			case _:
		}
		if (tdFullName == null) {
			return null;
		}
		var td = view.symtab.findTypedef(tdFullName);
		var resolvedTarget = td != null ? td.target : embeddedTarget;
		if (resolvedTarget == null) {
			return null;
		}
		var targetFields:Null<Array<IrAnonField>> = switch (IrQueries.follow(resolvedTarget, view.symtab)) {
			case TAnon(_, tf): tf;
			case _: null;
		};
		if (targetFields == null || targetFields.length != fields.length) {
			return null;
		}
		var fieldPairs:Array<{rawName:String, name:String, text:String}> = [];
		var fi = 0;
		while (fi < fields.length) {
			var f = fields[fi];
			var tf:Null<IrAnonField> = null;
			var tfi = 0;
			while (tfi < targetFields.length) {
				if (targetFields[tfi].name == f.name) {
					tf = targetFields[tfi];
					break;
				}
				tfi = tfi + 1;
			}
			if (tf == null) {
				return null;
			}
			var valText = coerceToDest(f.expr, tf.ty, DestinationRole.Assignment(f.name));
			fieldPairs.push({rawName: f.name, name: SwiftNameEscape.escape(f.name), text: valText});
			fi = fi + 1;
		}
		var si = 1;
		while (si < fieldPairs.length) {
			var pair = fieldPairs[si];
			var sj = si - 1;
			while (sj >= 0 && fieldPairs[sj].rawName > pair.rawName) {
				fieldPairs[sj + 1] = fieldPairs[sj];
				sj = sj - 1;
			}
			fieldPairs[sj + 1] = pair;
			si = si + 1;
		}
		var args:Array<String> = [];
		var pi = 0;
		while (pi < fieldPairs.length) {
			args.push(fieldPairs[pi].name + ": " + fieldPairs[pi].text);
			pi = pi + 1;
		}
		return SwiftType.resolveTypeName(tdFullName) + "(" + args.join(", ") + ")";
	}

	function typedefFullNameOf(ty:Null<IrType>):Null<String> {
		if (ty == null) return null;
		return switch (unwrapNullKeepingTypedef(ty)) {
			case TTypedef(_, fullName, _, _): fullName;
			case _: null;
		};
	}

	function structFieldsOf(ty:Null<IrType>):Null<Array<IrAnonField>> {
		if (ty == null) return null;
		return switch (unwrapNullKeepingTypedef(ty)) {
			case TTypedef(_, fullName, _, embedded):
				var td = view.symtab.findTypedef(fullName);
				var resolved = td != null ? td.target : embedded;
				if (resolved == null) null else switch (IrQueries.follow(resolved, view.symtab)) {
					case TAnon(_, tf): tf;
					case _: null;
				};
			case _:
				switch (IrQueries.follow(ty, view.symtab)) {
					case TAnon(_, tf): tf;
					case _: null;
				};
		};
	}

	function allAnonFieldsPresent(dst:Array<IrAnonField>, src:Array<IrAnonField>):Bool {
		var di = 0;
		while (di < dst.length) {
			var found = false;
			var si = 0;
			while (si < src.length) {
				if (src[si].name == dst[di].name) {
					found = true;
					break;
				}
				si = si + 1;
			}
			if (!found) return false;
			di = di + 1;
		}
		return true;
	}

	function isLocalOrThisIdent(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): isLocalOrThisIdent(inner);
			case ELocal(_), EConst(ICThis): true;
			case _: false;
		};
	}

	function isTypedefDest(ty:Null<IrType>):Bool {
		if (ty == null) return false;
		return switch (unwrapNullKeepingTypedef(ty)) {
			case TTypedef(_, _, _, _): true;
			case _: false;
		};
	}

	function tryProjectStructTypedef(value:IrExpr, destTy:Null<IrType>, rendered:String):Null<String> {
		if (destTy == null || isOptionalType(value.ty) || isOptionalType(destTy)) {
			return null;
		}
		var srcFields = structFieldsOf(value.ty);
		var dstFullName = typedefFullNameOf(destTy);
		var srcFullName = typedefFullNameOf(value.ty);
		if (srcFields == null || dstFullName == null || dstFullName == srcFullName) {
			return null;
		}
		var dstFields = structFieldsOf(destTy);
		if (dstFields == null || dstFields.length == 0 || !allAnonFieldsPresent(dstFields, srcFields)) {
			return null;
		}
		var dstName = SwiftType.resolveTypeName(dstFullName);
		var sortedDst = dstFields.copy();
		var si = 1;
		while (si < sortedDst.length) {
			var cur = sortedDst[si];
			var sj = si - 1;
			while (sj >= 0 && sortedDst[sj].name > cur.name) {
				sortedDst[sj + 1] = sortedDst[sj];
				sj = sj - 1;
			}
			sortedDst[sj + 1] = cur;
			si = si + 1;
		}
		var isSimpleId = isLocalOrThisIdent(value);
		var recv = isSimpleId ? rendered : "_st";
		var projArgs:Array<String> = [];
		var pi = 0;
		while (pi < sortedDst.length) {
			var esc = SwiftNameEscape.escape(sortedDst[pi].name);
			projArgs.push(esc + ": " + recv + "." + esc);
			pi = pi + 1;
		}
		var ctor = dstName + "(" + projArgs.join(", ") + ")";
		return isSimpleId ? ctor : "({ let _st = " + rendered + "; return " + ctor + " }())";
	}

	function valueTypeAbstractInfo(ty:IrType):Null<{name:String, field:String, underlying:IrType}> {
		var unwrapped = IrQueries.follow(IrQueries.unwrapNull(ty, view.symtab), view.symtab);
		return switch (unwrapped) {
			case TAbstract(fullName, params, underlying) if (params.length == 0):
				var abs = view.symtab.findAbstract(fullName);
				if (abs == null || abs.implFullName == "") return null;
				var impl = view.symtab.findClass(abs.implFullName);
				if (impl == null) return null;
				var ctorField:Null<String> = null;
				for (sf in impl.statics) {
					if (sf.name == "_new") {
						switch (sf.kind) {
							case IFKMethod(fn) if (fn.args.length >= 1):
								ctorField = SwiftNameEscape.escape(fn.args[0].name);
							case _:
						}
						break;
					}
				}
				if (ctorField == null) return null;
				var absTyText = types.of(unwrapped);
				var undTyText = types.of(underlying);
				if (absTyText == abs.name && absTyText != undTyText) {
					{name: abs.name, field: ctorField, underlying: underlying};
				} else {
					null;
				}
			case _: null;
		};
	}

	function coerceToDest(value:IrExpr, destTy:Null<IrType>, role:DestinationRole):String {
		if (destTy == null) {
			return expr(value);
		}
		if (SwiftType.isStdResultType(destTy, view.symtab) && isResultReturningCall(value)) {
			imports.runtime("BoringResult");
			imports.runtime("boringCapture");
			return "boringCapture { " + expr(value) + " }";
		}
		var objDest = tryObjectDeclForDest(value, destTy);
		if (objDest != null) {
			return objDest;
		}
		var curVal = value;
		while (true) {
			switch (curVal.kind) {
				case EMeta(_, inner): curVal = inner;
				case _: break;
			}
		}
		switch (curVal.kind) {
			case EArrayDecl(elements):
				var unwrappedDestArr = IrQueries.unwrapNull(destTy, view.symtab);
				switch (IrQueries.follow(unwrappedDestArr, view.symtab)) {
					case TClass("Array", params) if (params.length == 1):
						return arrayDeclExpr(elements, unwrappedDestArr);
					case _:
				}
			case EIf(cond, thenBranch, elseBranch) if (elseBranch != null):
				var isRetRole = switch (role) {
					case Return(_): true;
					case _: false;
				};
				return ifExpr(cond, thenBranch, elseBranch, curVal, destTy, isRetRole);
			case _:
		}
		var unwrappedDestFn = IrQueries.follow(IrQueries.unwrapNull(destTy, view.symtab), view.symtab);
		switch (unwrappedDestFn) {
			case TFn(destArgs, destRet):
				if (!SwiftType.isThrowingThunk(unwrappedDestFn, view.symtab)) {
					switch (curVal.kind) {
						case EFunction(func):
							if (func.body != null && containsThrowingCall(func.body)) {
								return functionExprNonThrowing(func);
							}
						case _:
							if (calleeCanThrow(curVal)) {
								return wrapThrowingAsNonThrowing(expr(value), destArgs, destRet);
							}
					}
				}
			case _:
		}
		var rendered = expr(value);
		var destAbs = valueTypeAbstractInfo(destTy);
		var valEffectiveTy:IrType = switch (curVal.kind) {
			case ELocal(v): v.ty;
			case _: value.ty;
		};
		var valAbs = valueTypeAbstractInfo(valEffectiveTy);
		var valAlreadyUnwrapped = switch (curVal.kind) {
			case ELocal(v):
				valueTypeAbstractOf(v.ty) != null && !isVoidType(value.ty) && !isOptionalType(value.ty) && valueTypeAbstractOf(value.ty) == null;
			case _: false;
		};
		if (destAbs != null && valAbs == null && types.of(IrQueries.unwrapNull(valEffectiveTy, view.symtab)) == types.of(destAbs.underlying)) {
			return destAbs.name + "(" + rendered + ")";
		}
		if (valAbs != null && destAbs == null && !valAlreadyUnwrapped && types.of(IrQueries.unwrapNull(destTy, view.symtab)) == types.of(valAbs.underlying)) {
			return rendered + "." + valAbs.field;
		}
		var projected = tryProjectStructTypedef(value, destTy, rendered);
		if (projected != null) {
			return projected;
		}
		var boundarySrcTy:IrType = value.ty;
		var valResParams = SwiftType.stdResultParams(value.ty, view.symtab);
		if (valResParams != null && !SwiftType.isStdResultType(destTy, view.symtab)) {
			boundarySrcTy = valResParams.ok;
		}
		if (SwiftArrayBoundary.isBoundary(boundarySrcTy, destTy, view.symtab)) {
			var srcRendered = rendered;
			if (!isOptionalType(destTy) && isOptionalExpr(value) && !isIfLetShadowed(value) && srcRendered != "nil" && !StringTools.endsWith(srcRendered, "!")) {
				srcRendered = srcRendered + "!";
			}
			return renderArrayBoundaryCast(value, destTy, srcRendered);
		}
		if (SwiftArrayBoundary.isMutableArray(value.ty, view.symtab) && SwiftArrayBoundary.isMutableArray(destTy, view.symtab)) {
			var srcElem = SwiftArrayBoundary.elementType(value.ty, view.symtab);
			var dstElem = SwiftArrayBoundary.elementType(destTy, view.symtab);
			if (srcElem != null && dstElem != null && IrQueries.isNullable(dstElem, view.symtab) && !IrQueries.isNullable(srcElem, view.symtab)) {
				var wrapped = stripOuterParens(rendered);
				if (isOptionalType(value.ty)) {
					return "(" + wrapped + ").map { $0.map { Optional($0) } }";
				}
				return wrapped + ".map { Optional($0) }";
			}
		}
		if (isFloatLeafType(IrQueries.unwrapNull(destTy, view.symtab)) && isIntType(value.ty)) {
			return intToFloatText(rendered);
		}
		if (isIntType(destTy) && isLengthFieldExpr(value)) {
			return "Int32(" + rendered + ")";
		}
		var valIsOptLocal = switch (unwrapMeta(value).kind) {
			case ELocal(v): optionalLocalIds.indexOf(v.id) >= 0 && ifLetShadowedIds.indexOf(v.id) < 0;
			case _: false;
		};
		if (!isOptionalType(destTy) && !isIfLetShadowed(value) && (isOptionalExpr(value) || valIsOptLocal) && rendered != "nil" && !StringTools.endsWith(rendered, "!")) {
			var srcUnwrapped = unwrapNullPreservingTypedef(value.ty);
			if ((srcUnwrapped != null && types.of(srcUnwrapped) == types.of(destTy)) || (valIsOptLocal && types.of(value.ty) == types.of(destTy))) {
				if (isSortedMapTableType(destTy)) {
					return "(" + rendered + " ?? SortedMapTable())";
				}
				var isCastWrapped = switch (unwrapMeta(value).kind) {
					case ECast(_, _, _): true;
					case _: false;
				};
				return isCastWrapped ? "(" + rendered + ")!" : rendered + "!";
			}
		}
		return rendered;
	}

	function isSortedMapTableType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(IrQueries.unwrapNull(t, view.symtab), view.symtab)) {
			case TClass("runtime.SortedMapTable", _) | TClass("SortedMapTable", _): true;
			case _: false;
		};
	}

	function unwrapNullPreservingTypedef(t:Null<IrType>):Null<IrType> {
		if (t == null) {
			return null;
		}
		return switch (t) {
			case TNull(inner): unwrapNullPreservingTypedef(inner);
			case TTypeRef(inner): unwrapNullPreservingTypedef(inner);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				unwrapNullPreservingTypedef(params[0]);
			case _: t;
		};
	}

	function isMultiBranchExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EMeta(_, inner): isMultiBranchExpr(inner);
			case EIf(_, _, _) | ESwitch(_, _, _) | ETry(_, _) | EBlock(_): true;
			case _: false;
		};
	}

	function needsExplicitTypeAnnotation(targetTy:IrType, init:IrExpr):Bool {
		return switch (IrQueries.follow(targetTy, view.symtab)) {
			case TNull(_): true;
			case TFloat(_): isIntType(init.ty);
			case TInt(_): isIntLiteralExpr(init) || isMultiBranchExpr(init);
			case TClass("Array", _): isMultiBranchExpr(init);
			case _: false;
		};
	}

	function isArrayLiteral(e:IrExpr):Bool {
		return switch (e.kind) {
			case EArrayDecl(_): true;
			case EMeta(_, inner): isArrayLiteral(inner);
			case _: false;
		};
	}

	function arrayLiteralElements(e:IrExpr):Null<Array<IrExpr>> {
		return switch (e.kind) {
			case EArrayDecl(elems): elems;
			case EMeta(_, inner): arrayLiteralElements(inner);
			case _: null;
		};
	}

	function implementedInterfacesOf(classFullName:String):Array<String> {
		var out:Array<String> = [];
		var cur = view.symtab.findClass(classFullName);
		while (cur != null) {
			for (iface in cur.interfaces) {
				switch (iface) {
					case TInterface(inName, _) | TClass(inName, _):
						if (out.indexOf(inName) < 0) {
							out.push(inName);
						}
					case _:
				}
			}
			var sc = cur.superClass;
			if (sc == null) {
				cur = null;
			} else {
				cur = switch (sc) {
					case TClass(sn, _): view.symtab.findClass(sn);
					case _: null;
				};
			}
		}
		return out;
	}

	function commonInterfaceOfElements(elems:Array<IrExpr>):Null<String> {
		if (elems.length < 2) {
			return null;
		}
		var firstName:Null<String> = null;
		var common:Array<String> = [];
		var hasDifferent = false;
		for (el in elems) {
			var clsName = switch (IrQueries.follow(IrQueries.unwrapNull(el.ty, view.symtab), view.symtab)) {
				case TClass(cn, _): cn;
				case _: return null;
			};
			if (firstName == null) {
				firstName = clsName;
				common = implementedInterfacesOf(clsName);
			} else {
				if (clsName != firstName) {
					hasDifferent = true;
				}
				var curIfaces = implementedInterfacesOf(clsName);
				var next:Array<String> = [];
				for (c in common) {
					if (curIfaces.indexOf(c) >= 0) {
						next.push(c);
					}
				}
				common = next;
			}
			if (common.length == 0) {
				return null;
			}
		}
		if (!hasDifferent || common.length == 0) {
			return null;
		}
		var firstCommon = common[0];
		return firstCommon != null ? firstCommon : null;
	}

	function isNullLiteral(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICNull): true;
			case EMeta(_, inner): isNullLiteral(inner);
			case _: false;
		};
	}

	function isSimpleExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(_), ELocal(_), EField(_, _, _), ETypeExpr(_), ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _), EArray(_, _), ECast(_, _, _): true;
			case EMeta(_, inner): isSimpleExpr(inner);
			case _: false;
		};
	}

	function isValueExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EVar(_, _), EWhile(_, _, _), ERangeFor(_, _, _, _), EBreak, EContinue, EReturn(_), EThrow(_): false;
			case _: !isVoidType(e.ty);
		};
	}

	function wrapUnaryOperand(operand:IrExpr, rendered:String):String {
		return switch (operand.kind) {
			case EBinOp(_, _, _): "(" + rendered + ")";
			case _: rendered;
		};
	}

	function stripOuterParens(s:String):String {
		if (s.length >= 2 && s.charAt(0) == "(" && s.charAt(s.length - 1) == ")") {
			var depth = 0;
			var i = 0;
			while (i < s.length) {
				var ch = s.charAt(i);
				if (ch == "(") depth = depth + 1;
				else if (ch == ")") depth = depth - 1;
				if (depth == 0 && i < s.length - 1) {
					return s;
				}
				i = i + 1;
			}
			return s.substr(1, s.length - 2);
		}
		return s;
	}

	function iife(lines:Array<String>, isVoid:Bool, mayThrow:Bool = false, returnType:Null<String> = null):String {
		if (lines.length == 0) {
			return "()";
		}
		var prefix = mayThrow ? "try " : "";
		var header = (returnType != null && !isVoid) ? " () -> " + returnType + " in\n" : "\n";
		return prefix + "{" + header + lines.join("\n") + "\n}()";
	}

	public static function normalizeFloatLiteral(s:String):String {
		var out = s;
		if (StringTools.startsWith(out, ".")) {
			out = "0" + out;
		} else if (StringTools.startsWith(out, "-.")) {
			out = "-0." + out.substr(2);
		} else if (StringTools.startsWith(out, "+.")) {
			out = "+0." + out.substr(2);
		}
		if (StringTools.endsWith(out, ".")) {
			out = out + "0";
		}
		return out;
	}

	public static function stringLiteralExpr(s:String):String {
		return "Array(" + quoteSwiftString(s) + ".utf16)";
	}

	public static function quoteSwiftString(s:String):String {
		var buf = new StringBuf();
		buf.add('"');
		var i = 0;
		while (i < s.length) {
			var code = s.charCodeAt(i);
			if (code == null) {
				i = i + 1;
				continue;
			}
			switch (code) {
				case 92: buf.add("\\\\");
				case 34: buf.add('\\"');
				case 10: buf.add("\\n");
				case 13: buf.add("\\r");
				case 9: buf.add("\\t");
				case 0: buf.add("\\0");
				case _:
					if (code < 32 || code == 127) {
						buf.add("\\u{" + StringTools.hex(code, 2).toLowerCase() + "}");
					} else {
						buf.addChar(code);
					}
			}
			i = i + 1;
		}
		buf.add('"');
		return buf.toString();
	}

	function resolveCalleeLabels(callee:IrExpr):Null<Array<String>> {
		return switch (callee.kind) {
			case EField(target, fieldName, true):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var cls = view.symtab.findClass(fullName);
						if (cls != null) {
							var f = findField(cls.statics, fieldName);
							if (f != null) {
								var labels = SwiftInterop.labelNames(f, ctx);
								if (labels.length > 0) return labels;
							}
						}
						var en = view.symtab.findEnum(fullName);
						if (en != null) {
							var ci = 0;
							while (ci < en.ctors.length) {
								if (en.ctors[ci].name == fieldName) {
									var ctor = en.ctors[ci];
									if (ctor.args.length > 0) {
										var elabels:Array<String> = [];
										var ai = 0;
										while (ai < ctor.args.length) {
											elabels.push(SwiftNameEscape.escape(ctor.args[ai].name));
											ai = ai + 1;
										}
										return elabels;
									}
									break;
								}
								ci = ci + 1;
							}
						}
						null;
					case _:
						null;
				}
			case _:
				null;
		};
	}

	function resolveCalleeParamDefault(callee:IrExpr, argIndex:Int):Null<String> {
		var pass = brbr.passes.DefaultArgPass.lastPass;
		if (pass == null) {
			return null;
		}
		var targetInfo:Null<{cls:String, field:String}> = switch (callee.kind) {
			case EField(target, fieldName, true):
				switch (target.kind) {
					case ETypeExpr(fullName): {cls: fullName, field: fieldName};
					case _: null;
				}
			case EField(target, fieldName, false):
				switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
					case TClass(fullName, _): {cls: fullName, field: fieldName};
					case _: null;
				}
			case _: null;
		};
		if (targetInfo == null) {
			return null;
		}
		var defaults = pass.findDefaults(targetInfo.cls, targetInfo.field);
		if (defaults == null || argIndex < 0 || argIndex >= defaults.length) {
			return null;
		}
		var dv = defaults[argIndex];
		if (dv == null) {
			return null;
		}
		return switch (dv) {
			case DAVNull: null;
			case _: SwiftParameterPlan.defaultValueText(dv, types.of);
		};
	}

	function resolveCalleeParamTypes(callee:IrExpr):Array<IrType> {
		var fnParamTypes:Array<IrType> = switch (IrQueries.follow(callee.ty, view.symtab)) {
			case TFn(args, _):
				var out:Array<IrType> = [];
				var i = 0;
				while (i < args.length) {
					out.push(args[i].ty);
					i = i + 1;
				}
				out;
			case _:
				[];
		};
		switch (callee.kind) {
			case EField({kind: ETypeExpr(fullName)}, ctorName, true):
				var en = view.symtab.findEnum(fullName);
				if (en != null) {
					var ci = 0;
					while (ci < en.ctors.length) {
						if (en.ctors[ci].name == ctorName) {
							var out:Array<IrType> = [];
							var ai = 0;
							while (ai < en.ctors[ci].args.length) {
								var declTy = en.ctors[ci].args[ai].ty;
								var useFnTy = ai < fnParamTypes.length && switch (IrQueries.follow(declTy, view.symtab)) {
									case TParam(_): true;
									case _: false;
								};
								out.push(useFnTy ? fnParamTypes[ai] : declTy);
								ai = ai + 1;
							}
							return out;
						}
						ci = ci + 1;
					}
				}
				var cls = view.symtab.findClass(fullName);
				if (cls != null) {
					var f = findField(cls.statics, ctorName);
					if (f != null) {
						switch (f.kind) {
							case IFKMethod(func):
								var out:Array<IrType> = [];
								var ai = 0;
								while (ai < func.args.length) {
									var declTy = func.args[ai].ty;
									var useFnTy = ai < fnParamTypes.length && switch (IrQueries.follow(declTy, view.symtab)) {
										case TParam(_): true;
										case _: false;
									};
									out.push(useFnTy ? fnParamTypes[ai] : declTy);
									ai = ai + 1;
								}
								return out;
							case _:
						}
					}
				}
			case EField(target, fieldName, false):
				var clsName:Null<String> = switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
					case TClass(fn, _) | TInterface(fn, _): fn;
					case _: null;
				};
				if (clsName != null) {
					var cls = view.symtab.findClass(clsName);
					if (cls != null) {
						var f = findField(cls.fields, fieldName);
						if (f != null) {
							switch (f.kind) {
								case IFKMethod(func):
									var out:Array<IrType> = [];
									var ai = 0;
									while (ai < func.args.length) {
										var declTy = func.args[ai].ty;
										var useFnTy = ai < fnParamTypes.length && switch (IrQueries.follow(declTy, view.symtab)) {
											case TParam(_): true;
											case _: false;
										};
										out.push(useFnTy ? fnParamTypes[ai] : declTy);
										ai = ai + 1;
									}
									return out;
								case _:
							}
						}
					}
				}
			case ETypeExpr(fullName):
				var dot = fullName.lastIndexOf(".");
				var resolvedField:Null<IrField> = null;
				if (dot > 0) {
					var ownerName = fullName.substr(0, dot);
					var methodName = fullName.substr(dot + 1);
					var cls = view.symtab.findClass(ownerName);
					if (cls != null) {
						resolvedField = findField(cls.statics, methodName);
					} else {
						var ei = 0;
						while (ei < view.symtab.entries.length && resolvedField == null) {
							switch (view.symtab.entries[ei].decl) {
								case IDClass(c) if (c.name == ownerName || c.fullName == ownerName):
									resolvedField = findField(c.statics, methodName);
								case _:
							}
							ei = ei + 1;
						}
					}
				} else {
					var ei = 0;
					while (ei < view.symtab.entries.length && resolvedField == null) {
						switch (view.symtab.entries[ei].decl) {
							case IDClass(c):
								var f = findField(c.statics, fullName);
								if (f != null && IrView.hasMeta(f.meta, ":topLevel")) {
									resolvedField = f;
								}
							case _:
						}
						ei = ei + 1;
					}
				}
				if (resolvedField != null) {
					switch (resolvedField.kind) {
						case IFKMethod(func):
							var out:Array<IrType> = [];
							var ai = 0;
							while (ai < func.args.length) {
								var declTy = func.args[ai].ty;
								var useFnTy = ai < fnParamTypes.length && switch (IrQueries.follow(declTy, view.symtab)) {
									case TParam(_): true;
									case _: false;
								};
								out.push(useFnTy ? fnParamTypes[ai] : declTy);
								ai = ai + 1;
							}
							return out;
						case _:
					}
				}
			case _:
		}
		return fnParamTypes;
	}

	function isBufferType(ty:IrType):Bool {
		return SwiftInterop.isMutableBuffer(ty, view.symtab) || SwiftInterop.isConstBuffer(ty, view.symtab);
	}

	function lowerBufferAlloc(countExpr:IrExpr, initExpr:IrExpr, resultTy:IrType):String {
		var elemTy:IrType = switch (IrQueries.follow(IrQueries.unwrapNull(resultTy, view.symtab), view.symtab)) {
			case TClass(_, params) | TAbstract(_, params, _) if (params.length == 1):
				params[0];
			case _:
				IrQueries.unwrapNull(initExpr.ty, view.symtab);
		};
		var elemText = types.of(elemTy);
		var countText = "Int(" + expr(countExpr) + ")";
		var initText = expr(initExpr);
		return "{ let _p = UnsafeMutablePointer<" + elemText + ">.allocate(capacity: " + countText + "); _p.initialize(repeating: " + initText + ", count: " + countText + "); return _p }()";
	}

	function findField(fields:Array<IrField>, name:String):Null<IrField> {
		var i = 0;
		while (i < fields.length) {
			if (fields[i].name == name) {
				return fields[i];
			}
			i = i + 1;
		}
		return null;
	}

	function hostEdgeKeyFor(fullName:String, fieldName:String):Null<String> {
		if (fullName == "std.Fs") {
			return switch (fieldName) {
				case "exists": "Fs.exists";
				case "isDirectory": "Fs.isDirectory";
				case "readText": "Fs.readText";
				case "writeText": "Fs.writeText";
				case "appendText": "Fs.appendText";
				case "makeDirs", "createDirectory": "Fs.makeDirs";
				case "readDir": "Fs.readDir";
				case "deleteFile": "Fs.deleteFile";
				case "deleteTree": "Fs.deleteTree";
				case "rename": "Fs.rename";
				case _: null;
			};
		}
		if (fullName == "std.Env") {
			return switch (fieldName) {
				case "get": "Env.get";
				case "set": "Env.set";
				case "remove": "Env.remove";
				case _: null;
			};
		}
		if (fullName == "std.Process") {
			return switch (fieldName) {
				case "exit": "Process.exit";
				case "platform": "Process.platform";
				case "run": "Process.run";
				case _: null;
			};
		}
		return null;
	}

	function resetBodyState(cls:IrClassDecl, fieldName:String, func:IrFunc):Void {
		this.currentClass = cls;
		this.currentModule = moduleOf(cls.fullName);
		this.currentFieldName = fieldName;
		this.currentFuncReturnType = func.retTy;
		this.currentFuncIsResult = SwiftType.stdResultParams(func.retTy, view.symtab) != null;
		this.currentFuncBody = func.body;
		this.currentFuncReturnsOptional = isOptionalType(func.retTy);
		this.currentFuncThrows = fallibility.isThrowing(currentModule, cls.name, fieldName, false)
			|| (func.body != null && containsThrowingCall(func.body));
		this.valueTypeReceiverId = -1;
		this.valueTypeReceiverName = "";
		this.suppressNarrowing = false;
		clearIntString(localNames);
		while (reservedNames.length > 0) {
			reservedNames.pop();
		}
		clearIntArray(mutatedVarIds);
		clearIntArray(usedVarIds);
		clearIntArray(declaredLocalIds);
		clearIntArray(optionalLocalIds);
		var ai = 0;
		while (ai < func.args.length) {
			var arg = func.args[ai];
			reserveName(SwiftNameEscape.escape(arg.name));
			if ((isOptionalType(arg.ty) || SwiftDecl.paramComparedWithNull(func.body, arg.id)) && optionalLocalIds.indexOf(arg.id) < 0) {
				optionalLocalIds.push(arg.id);
			}
			ai = ai + 1;
		}
		while (mutatedParamNames.length > 0) {
			mutatedParamNames.pop();
		}
		while (narrowedNonNullKeys.length > 0) {
			narrowedNonNullKeys.pop();
		}
		clearIntArray(ifLetShadowedIds);
		suppressResultPropTryDepth = 0;
	}

	function collectMutatedVars(body:Null<IrExpr>, args:Array<IrVar>):Void {
		if (body == null) {
			return;
		}
		scanExprUsage(body, true);
		var i = 0;
		while (i < args.length) {
			var p = args[i];
			if (mutatedVarIds.indexOf(p.id) >= 0) {
				var pName = localNameOf(p);
				if (mutatedParamNames.indexOf(pName) < 0) {
					mutatedParamNames.push(pName);
				}
			}
			i = i + 1;
		}
	}

	function isMutationThroughReferenceType(lhs:IrExpr):Bool {
		var cur = SwiftInoutParams.stripWrap(lhs);
		return switch (cur.kind) {
			case ELocal(_):
				false;
			case EArray(arr, _):
				var t = IrQueries.follow(IrQueries.unwrapNull(arr.ty, view.symtab), view.symtab);
				switch (t) {
					case TClass("Array" | "std.Array", _): true;
					case _: isMutationThroughReferenceType(arr);
				};
			case EField(subj, _, _):
				var t = IrQueries.follow(IrQueries.unwrapNull(subj.ty, view.symtab), view.symtab);
				switch (t) {
					case TClass(fullName, _):
						if (fullName == "Array" || fullName == "std.Array") {
							true;
						} else {
							var cls = view.symtab.findClass(fullName);
							(cls != null && !SwiftType.isValueTypeClass(cls)) || isMutationThroughReferenceType(subj);
						}
					case _: isMutationThroughReferenceType(subj);
				};
			case _:
				false;
		};
	}

	function scanExprUsage(e:IrExpr, trackMutations:Bool):Void {
		switch (e.kind) {
			case ELocal(v):
				if (usedVarIds.indexOf(v.id) < 0) usedVarIds.push(v.id);
			case EBinOp(BOAssign, lhs, rhs) | EBinOp(BOAssignOp(_), lhs, rhs):
				if (trackMutations) {
					var root = SwiftInoutParams.rootLocal(lhs);
					if (root != null && !isMutationThroughReferenceType(lhs) && mutatedVarIds.indexOf(root.id) < 0) {
						mutatedVarIds.push(root.id);
					}
				}
				scanExprUsage(lhs, trackMutations);
				scanExprUsage(rhs, trackMutations);
			case EUnOp(UOIncrement | UODecrement, _, operand):
				if (trackMutations) {
					var root = SwiftInoutParams.rootLocal(operand);
					if (root != null && !isMutationThroughReferenceType(operand) && mutatedVarIds.indexOf(root.id) < 0) {
						mutatedVarIds.push(root.id);
					}
				}
				scanExprUsage(operand, trackMutations);
			case EVar(v, init):
				if (declaredLocalIds.indexOf(v.id) < 0) declaredLocalIds.push(v.id);
				if (init != null) scanExprUsage(init, trackMutations);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					scanExprUsage(stmts[i], trackMutations);
					i = i + 1;
				}
			case EIf(cond, thenBranch, elseBranch):
				scanExprUsage(cond, trackMutations);
				scanExprUsage(thenBranch, trackMutations);
				if (elseBranch != null) scanExprUsage(elseBranch, trackMutations);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				if (declaredLocalIds.indexOf(iterVar.id) < 0) declaredLocalIds.push(iterVar.id);
				scanExprUsage(startExpr, trackMutations);
				scanExprUsage(endExpr, trackMutations);
				scanExprUsage(body, trackMutations);
			case EWhile(cond, body, _):
				scanExprUsage(cond, trackMutations);
				scanExprUsage(body, trackMutations);
			case ESwitch(subject, cases, defaultBody, _):
				scanExprUsage(subject, trackMutations);
				var i = 0;
				while (i < cases.length) {
					scanExprUsage(cases[i].body, trackMutations);
					i = i + 1;
				}
				if (defaultBody != null) scanExprUsage(defaultBody, trackMutations);
			case ETry(body, catches):
				scanExprUsage(body, trackMutations);
				var i = 0;
				while (i < catches.length) {
					scanExprUsage(catches[i].body, trackMutations);
					i = i + 1;
				}
			case ECall(callee, args):
				if (trackMutations) {
					switch (callee.kind) {
						case EField(target, fieldName, _) if (SwiftFallibility.isStringBufMethodCall(target, fieldName, view.symtab)):
							var root = SwiftInoutParams.rootLocal(target);
							if (root != null && mutatedVarIds.indexOf(root.id) < 0) {
								mutatedVarIds.push(root.id);
							}
						case EField(target, fieldName, _) if (fieldName == "set" || fieldName == "remove" || fieldName == "clear"):
							var isHm = switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
								case TClass("std.HashMap" | "HashMap" | "haxe.ds.Map" | "Map" | "haxe.io.Bytes", _): true;
								case _: false;
							};
							if (isHm) {
								var root = SwiftInoutParams.rootLocal(target);
								if (root != null && mutatedVarIds.indexOf(root.id) < 0) {
									mutatedVarIds.push(root.id);
								}
							}
						case _:
					}
				}
				scanExprUsage(callee, trackMutations);
				var i = 0;
				while (i < args.length) {
					if (trackMutations && inoutParams.isMutatingCallArg(callee, i, view.symtab)) {
						var argRoot = SwiftInoutParams.rootLocal(args[i]);
						if (argRoot != null && mutatedVarIds.indexOf(argRoot.id) < 0) {
							mutatedVarIds.push(argRoot.id);
						}
					}
					scanExprUsage(args[i], trackMutations);
					i = i + 1;
				}
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					scanExprUsage(args[i], trackMutations);
					i = i + 1;
				}
			case EArray(target, index):
				scanExprUsage(target, trackMutations);
				scanExprUsage(index, trackMutations);
			case EField(target, _, _):
				scanExprUsage(target, trackMutations);
			case EReturn(value):
				if (value != null) scanExprUsage(value, trackMutations);
			case EThrow(value):
				scanExprUsage(value, trackMutations);
			case ECast(inner, _, _), EMeta(_, inner), EEnumIndex(inner), EEnumParameter(inner, _, _, _):
				scanExprUsage(inner, trackMutations);
			case EArrayDecl(elements):
				var i = 0;
				while (i < elements.length) {
					scanExprUsage(elements[i], trackMutations);
					i = i + 1;
				}
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					scanExprUsage(fields[i].expr, trackMutations);
					i = i + 1;
				}
			case EBinOp(_, lhs, rhs):
				scanExprUsage(lhs, trackMutations);
				scanExprUsage(rhs, trackMutations);
			case EUnOp(_, _, operand):
				scanExprUsage(operand, trackMutations);
			case EFunction(fn):
				if (fn.body != null) {
					scanExprUsage(fn.body, trackMutations);
				}
			case EConst(_), ETypeExpr(_), EBreak, EContinue:
		}
	}

	static function indent(level:Int):String {
		var out = "";
		var i = 0;
		while (i < level) {
			out = out + "    ";
			i = i + 1;
		}
		return out;
	}

	static function appendAll(dst:Array<String>, src:Array<String>):Void {
		var i = 0;
		while (i < src.length) {
			dst.push(src[i]);
			i = i + 1;
		}
	}

	static function findIntString(items:Array<SwiftIntStringEntry>, id:Int):Null<String> {
		var i = 0;
		while (i < items.length) {
			if (items[i].id == id) return items[i].value;
			i = i + 1;
		}
		return null;
	}

	static function setIntString(items:Array<SwiftIntStringEntry>, id:Int, value:String):Void {
		var i = 0;
		while (i < items.length) {
			if (items[i].id == id) {
				items[i].value = value;
				return;
			}
			i = i + 1;
		}
		items.push({id: id, value: value});
	}

	static function clearIntString(items:Array<SwiftIntStringEntry>):Void {
		while (items.length > 0) items.pop();
	}

	static function clearIntArray(items:Array<Int>):Void {
		while (items.length > 0) items.pop();
	}

	function isSortedMapGetCall(e:IrExpr):Bool {
		return switch (unwrapMetaAndCast(e).kind) {
			case ECall(callee, _):
				switch (unwrapMeta(callee).kind) {
					case EField(_, "get", false): true;
					case _: false;
				}
			case _: false;
		};
	}

	function isSortedMapBuilderPutCallee(callee:IrExpr):Bool {
		return switch (unwrapMeta(callee).kind) {
			case EField(target, fieldName, false) if (fieldName == "put" || fieldName == "set"):
				switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
					case TClass(fullName, params) if (params.length == 2 && (fullName == "std.SortedMapBuilder" || fullName == "SortedMapBuilder")):
						true;
					case _: false;
				}
			case _: false;
		};
	}

	function sortedMapArrayValueType(e:IrExpr):Null<IrType> {
		return switch (unwrapMetaAndCast(e).kind) {
			case ECall(callee, _):
				switch (unwrapMeta(callee).kind) {
					case EField(target, fieldName, false) if (fieldName == "get" || fieldName == "valueAt"):
						switch (IrQueries.follow(IrQueries.unwrapNull(target.ty, view.symtab), view.symtab)) {
							case TClass(fullName, params) if (params.length == 2 && (fullName == "std.SortedMap" || fullName == "SortedMap" || fullName == "std.SortedMapTable" || fullName == "SortedMapTable" || fullName == "runtime.SortedTable.SortedMapTable" || fullName == "runtime.SortedMapTable" || fullName == "std.SortedMapBuilder" || fullName == "SortedMapBuilder")):
								SwiftArrayBoundary.isMutableArray(params[1], view.symtab) ? params[1] : null;
							case _: null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	function inferSortedMapBuilderTypeArgs(varId:Int, body:Null<IrExpr>):Null<{k:String, v:String}> {
		if (body == null) {
			return null;
		}
		var found:Null<{k:String, v:String}> = null;
		function walk(e:IrExpr):Void {
			if (found != null || e == null) {
				return;
			}
			switch (e.kind) {
				case ECall(callee, args) if (args.length == 2):
					switch (unwrapMeta(callee).kind) {
						case EField(target, name, false) if (name == "put" || name == "set"):
							switch (unwrapMeta(target).kind) {
								case ELocal(v) if (v.id == varId):
									var kRes = SwiftType.stdResultParams(args[0].ty, view.symtab);
									var vRes = SwiftType.stdResultParams(args[1].ty, view.symtab);
									var kt = types.of(kRes != null ? kRes.ok : args[0].ty);
									var vt = types.of(vRes != null ? vRes.ok : args[1].ty);
									if (kt != "Any" && vt != "Any") {
										found = {k: kt, v: vt};
										return;
									}
								case _:
							}
						case _:
					}
					walk(callee);
					for (a in args) walk(a);
				case EBlock(stmts):
					for (s in stmts) walk(s);
				case EVar(_, init) if (init != null):
					walk(init);
				case EIf(c, t, el):
					walk(c); walk(t); if (el != null) walk(el);
				case EWhile(c, b, _):
					walk(c); walk(b);
				case ERangeFor(_, s, en, b):
					walk(s); walk(en); walk(b);
				case ESwitch(subj, cases, def, _):
					walk(subj);
					for (cs in cases) walk(cs.body);
					if (def != null) walk(def);
				case ETry(b, catches):
					walk(b);
					for (ct in catches) walk(ct.body);
				case EReturn(v) if (v != null):
					walk(v);
				case EMeta(_, inner):
					walk(inner);
				case ECast(inner, _, _):
					walk(inner);
				case EBinOp(_, l, r):
					walk(l); walk(r);
				case EUnOp(_, _, op):
					walk(op);
				case _:
			}
		}
		walk(body);
		return found;
	}

	static function moduleOf(fullName:String):String {
		var idx = fullName.lastIndexOf(".");
		return idx >= 0 ? fullName.substr(0, idx) : "";
	}

	static function shortNameOf(fullName:String):String {
		var idx = fullName.lastIndexOf(".");
		return idx >= 0 ? fullName.substr(idx + 1) : fullName;
	}
}

package brbr.targets.dart;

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
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrQueries;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.passes.DefaultArgPass;
import brbr.passes.ExprNorm;
import brbr.pipeline.CompileContext;
import brbr.policy.Destination;
import brbr.policy.Destination.DestinationRole;
import brbr.policy.LoweredValue;
import brbr.policy.LoweredValue.Lowered;
import brbr.policy.LoweredValue.Presence;
import brbr.policy.PolicyQueries;
import brbr.policy.PolicyQueries.Int64Op;
import brbr.policy.PolicyQueries.StdStringCategory;
import brbr.targets.dart.DartDecl.DartConstructorParts;
import brbr.targets.dart.DartDecl.DartExprHooks;

typedef DartIntStringEntry = {
	id:Int,
	value:String
}

typedef DartStringIntEntry = {
	key:String,
	value:Int
}

typedef DartIntBoolEntry = {
	id:Int,
	value:Bool
}

typedef DartIntTypeEntry = {
	id:Int,
	ty:IrType
}

/**
 * Pure Boring statement and expression lowering from structured `bir.IrExpr`
 * to Dart.
 *
 * Preserves Dart semantics from the legacy Dart expression lowerer:
 * - 32-bit signed integer domain recovery (`.toSigned(32)` / `.toUnsigned(32)`)
 *   for `+`, `-`, `*`, `<<`, `>>>`, and `int.remainder(...)` for `%`
 * - Dart null safety with `DartCoerce` postfix `!` assertions and flow promotion
 * - Explicitly typed empty array literals (`<T>[]`)
 * - Exhaustive switch & enum pattern matching with Dart 3 sealed classes
 * - String interpolation & escaping (`$`, `"`, `\`, `\n`, `\r`, `\t`)
 * - `Std`, `Math`, `Array`, `String`, `Bytes`, `BytesBuffer`, `StringBuf`,
 *   `Int64`, `std.Result`, `std.Fs`, `std.Env`, `std.Process`, and `Test` lowerings
 * - Zero host macro, untyped, reflection, or hash-map dependencies
 */
class DartExpr {
	public final imports:DartImports;
	public final types:DartType;
	public final view:IrView;
	public final ctx:CompileContext;
	public final coerce:DartCoerce;
	public final testTypes:Null<DartTestTypes>;

	public var processArgsReferenced:Bool;

	var currentClass:Null<IrClassDecl>;
	var currentModule:String;
	var currentFieldName:Null<String>;
	var currentFuncReturnsNullable:Bool;
	var currentFuncReturnsVoid:Bool;
	var currentFuncRetTy:Null<IrType>;
	var currentResultOk:Null<IrType>;
	var currentResultErr:Null<IrType>;
	final switchScrutinees:Array<{exprText:String, varName:String}>;
	var valueTypeReceiverId:Int;
	var valueTypeReceiverName:String;
	var tempCounter:Int;
	var hiddenCounter:Int;
	var hoistLines:Null<Array<String>>;
	var hoistDepth:Int;

	final localAliases:Array<DartIntStringEntry>;
	final typeAliasLocals:Array<DartIntStringEntry>;
	final scopedLocalNames:Array<DartIntStringEntry>;
	final scopedNameCounts:Array<DartStringIntEntry>;
	final usedNames:Array<String>;
	final topLevelNames:Array<String>;
	final flowPromotedNonNull:Array<DartIntBoolEntry>;
	final mutatedIds:Array<Int>;
	final fpInt64HalvesIds:Array<Int>;
	final maybeAbsentLocalIds:Array<Int>;
	final catchVarIds:Array<Int>;
	final representationLookup:Null<String->String>;
	final structLookup:Null<Array<bir.IrTypes.IrAnonField>->Null<{module:String, name:String}>>;
	final isExtensionFallbackFn:Null<(IrClassDecl, String)->Bool>;
	final keepStaticsClassFn:Null<IrClassDecl->Bool>;

	static final dartKeywords:Array<String> = [
		"abstract", "as", "assert", "async", "await", "base", "break", "case", "catch", "class", "const", "continue",
		"covariant", "default", "deferred", "do", "dynamic", "else", "enum", "export", "extends", "extension", "external",
		"factory", "false", "final", "finally", "for", "function", "get", "hide", "if", "implements", "import", "in",
		"interface", "is", "late", "library", "mixin", "new", "null", "on", "operator", "part", "required", "rethrow",
		"return", "sealed", "set", "show", "static", "super", "switch", "sync", "this", "throw", "true", "try", "typedef",
		"var", "void", "when", "while", "with", "yield"
	];

	public function new(
		imports:DartImports,
		types:DartType,
		view:IrView,
		ctx:CompileContext,
		?testTypes:DartTestTypes,
		?representationLookup:String->String,
		?structLookup:Array<bir.IrTypes.IrAnonField>->Null<{module:String, name:String}>,
		?isExtensionFallbackFn:(IrClassDecl, String)->Bool,
		?keepStaticsClassFn:IrClassDecl->Bool
	) {
		this.imports = imports;
		this.types = types;
		this.view = view;
		this.ctx = ctx;
		this.coerce = new DartCoerce(ctx);
		this.testTypes = testTypes;
		this.representationLookup = representationLookup;
		this.structLookup = structLookup;
		this.isExtensionFallbackFn = isExtensionFallbackFn;
		this.keepStaticsClassFn = keepStaticsClassFn;

		this.processArgsReferenced = false;
		this.currentClass = null;
		this.currentModule = imports.selfModule;
		this.currentFieldName = null;
		this.currentFuncReturnsNullable = false;
		this.currentFuncReturnsVoid = false;
		this.currentFuncRetTy = null;
		this.currentResultOk = null;
		this.currentResultErr = null;
		this.switchScrutinees = [];
		this.valueTypeReceiverId = -1;
		this.valueTypeReceiverName = "";
		this.tempCounter = 0;
		this.hiddenCounter = 0;
		this.hoistLines = null;
		this.hoistDepth = 0;

		this.localAliases = [];
		this.typeAliasLocals = [];
		this.scopedLocalNames = [];
		this.scopedNameCounts = [];
		this.usedNames = [];
		this.topLevelNames = [];
		this.flowPromotedNonNull = [];
		this.mutatedIds = [];
		this.fpInt64HalvesIds = [];
		this.maybeAbsentLocalIds = [];
		this.catchVarIds = [];
	}

	/** Callback table matching `DartDecl.DartExprHooks`. */
	public function hooks():DartExprHooks {
		return {
			rawExpression: rawExpression,
			topLevelStatements: topLevelStatements,
			functionBody: functionBody,
			constructorParts: constructorParts,
			valueTypeConstructorBody: valueTypeConstructorBody,
			valueTypeFunctionBody: valueTypeFunctionBody,
			coalescedBodyFields: coalescedBodyFields,
			assignScopedLocalNames: assignScopedLocalNames,
			parameterName: parameterName,
			localName: localName,
			bindLocalName: bindLocalName,
			reserveName: reserveName,
			reserveTopLevelName: reserveTopLevelName,
			intToFloatText: intToFloatText
		};
	}

	public function reserveName(name:String):Void {
		if (usedNames.indexOf(name) < 0) {
			usedNames.push(name);
		}
	}

	public function reserveTopLevelName(name:String):Void {
		if (topLevelNames.indexOf(name) < 0) {
			topLevelNames.push(name);
		}
	}

	public function bindLocalName(v:IrVar, name:String):Void {
		setIntString(localAliases, v.id, name);
		reserveName(name);
	}

	public function parameterName(v:IrVar, fallback:String):String {
		var scoped = getIntString(scopedLocalNames, v.id);
		if (scoped != null) {
			return scoped;
		}
		var alias = getIntString(localAliases, v.id);
		if (alias != null) {
			return alias;
		}
		var raw = v.name.length > 0 ? v.name : fallback;
		return dartSafeLocalName(raw);
	}

	public function localName(v:IrVar):String {
		if (valueTypeReceiverId >= 0 && v.id == valueTypeReceiverId) {
			return valueTypeReceiverName;
		}
		var alias = getIntString(localAliases, v.id);
		if (alias != null) {
			return alias;
		}
		var scoped = getIntString(scopedLocalNames, v.id);
		if (scoped != null) {
			return scoped;
		}
		return dartSafeLocalName(v.name);
	}

	public function assignScopedLocalNames(func:IrFunc):Void {
		clearIntString(scopedLocalNames);
		clearStringInt(scopedNameCounts);
		var ai = 0;
		while (ai < func.args.length) {
			var arg = func.args[ai];
			var base = dartSafeLocalName(arg.name);
			var assigned = claimScopedName(base);
			setIntString(scopedLocalNames, arg.id, assigned);
			ai = ai + 1;
		}
		if (func.body != null) {
			assignLocalNamesInExpr(func.body);
		}
	}

	function assignLocalNamesInExpr(e:IrExpr):Void {
		switch (e.kind) {
			case EVar(v, init):
				if (init != null) {
					assignLocalNamesInExpr(init);
				}
				if (getIntString(scopedLocalNames, v.id) == null) {
					var base = dartSafeLocalName(v.name);
					setIntString(scopedLocalNames, v.id, claimScopedName(base));
				}
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					assignLocalNamesInExpr(stmts[i]);
					i = i + 1;
				}
			case EIf(cond, thenB, elseB):
				assignLocalNamesInExpr(cond);
				assignLocalNamesInExpr(thenB);
				if (elseB != null) {
					assignLocalNamesInExpr(elseB);
				}
			case ERangeFor(iterVar, startE, endE, body):
				assignLocalNamesInExpr(startE);
				assignLocalNamesInExpr(endE);
				if (getIntString(scopedLocalNames, iterVar.id) == null) {
					var rawIter = iterVar.name == "_" ? "_i" : dartSafeLocalName(iterVar.name);
					setIntString(scopedLocalNames, iterVar.id, claimScopedName(rawIter));
				}
				assignLocalNamesInExpr(body);
			case EWhile(cond, body, _):
				assignLocalNamesInExpr(cond);
				assignLocalNamesInExpr(body);
			case ESwitch(subj, cases, def, _):
				assignLocalNamesInExpr(subj);
				var ci = 0;
				while (ci < cases.length) {
					var vi = 0;
					while (vi < cases[ci].values.length) {
						assignLocalNamesInExpr(cases[ci].values[vi]);
						vi = vi + 1;
					}
					assignLocalNamesInExpr(cases[ci].body);
					ci = ci + 1;
				}
				if (def != null) {
					assignLocalNamesInExpr(def);
				}
			case ETry(body, catches):
				assignLocalNamesInExpr(body);
				var ti = 0;
				while (ti < catches.length) {
					var cv = catches[ti].local;
					if (getIntString(scopedLocalNames, cv.id) == null) {
						setIntString(scopedLocalNames, cv.id, claimScopedName(dartSafeLocalName(cv.name)));
					}
					assignLocalNamesInExpr(catches[ti].body);
					ti = ti + 1;
				}
			case EBinOp(_, l, r):
				assignLocalNamesInExpr(l);
				assignLocalNamesInExpr(r);
			case EUnOp(_, _, op):
				assignLocalNamesInExpr(op);
			case EArray(t, idx):
				assignLocalNamesInExpr(t);
				assignLocalNamesInExpr(idx);
			case EField(t, _, _):
				assignLocalNamesInExpr(t);
			case ECall(callee, args):
				assignLocalNamesInExpr(callee);
				var ai = 0;
				while (ai < args.length) {
					assignLocalNamesInExpr(args[ai]);
					ai = ai + 1;
				}
			case ENew(_, _, args):
				var ai = 0;
				while (ai < args.length) {
					assignLocalNamesInExpr(args[ai]);
					ai = ai + 1;
				}
			case EFunction(fn):
				var fi = 0;
				while (fi < fn.args.length) {
					var av = fn.args[fi];
					if (getIntString(scopedLocalNames, av.id) == null) {
						setIntString(scopedLocalNames, av.id, claimScopedName(dartSafeLocalName(av.name)));
					}
					fi = fi + 1;
				}
				if (fn.body != null) {
					assignLocalNamesInExpr(fn.body);
				}
			case EReturn(v):
				if (v != null) {
					assignLocalNamesInExpr(v);
				}
			case EThrow(v):
				assignLocalNamesInExpr(v);
			case ECast(inner, _, _):
				assignLocalNamesInExpr(inner);
			case EArrayDecl(elems):
				var ei = 0;
				while (ei < elems.length) {
					assignLocalNamesInExpr(elems[ei]);
					ei = ei + 1;
				}
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					assignLocalNamesInExpr(fields[fi].expr);
					fi = fi + 1;
				}
			case EMeta(_, inner):
				assignLocalNamesInExpr(inner);
			case EEnumIndex(inner):
				assignLocalNamesInExpr(inner);
			case EEnumParameter(inner, _, _, _):
				assignLocalNamesInExpr(inner);
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
		}
	}

	function claimScopedName(base:String):String {
		var blocked = topLevelNames.indexOf(base) >= 0 || imports.hasPrefix(base);
		var count = getStringInt(scopedNameCounts, base);
		if (count == 0) {
			setStringInt(scopedNameCounts, base, 1);
			if (!blocked) {
				return base;
			}
		}
		var n = count == 0 ? 2 : count + 1;
		var candidate = base + "_" + Std.string(n);
		while (topLevelNames.indexOf(candidate) >= 0 || imports.hasPrefix(candidate)) {
			n = n + 1;
			candidate = base + "_" + Std.string(n);
		}
		setStringInt(scopedNameCounts, base, n);
		return candidate;
	}

	/** Converts an int expression text to double in Dart. */
	public function intToFloatText(text:String):String {
		var trimmed = StringTools.trim(text);
		if (~/^-?[0-9]+$/.match(trimmed)) {
			return trimmed + ".0";
		}
		if (DartCoerce.isBareLocal(trimmed)) {
			return trimmed + ".toDouble()";
		}
		return "(" + trimmed + ").toDouble()";
	}

	public function topLevelStatements(e:IrExpr):String {
		var lines:Array<String> = [];
		emitStmt(e, lines, 0, false);
		return lines.join("\n");
	}

	public function rawExpression(e:IrExpr):String {
		return expr(e);
	}

	public function coalescedBodyFields(cls:IrClassDecl, funcFields:Array<brbr.targets.dart.DartDecl.DartMethodEntry>):Array<String> {
		var out:Array<String> = [];
		if (cls.ctor == null) {
			return out;
		}
		var ctorFunc = switch (cls.ctor.kind) {
			case IFKMethod(fn): fn;
			case _: null;
		};
		if (ctorFunc == null || ctorFunc.body == null) {
			return out;
		}
		var stmts = PolicyQueries.statementsOf(ctorFunc.body);
		var inBody = false;
		var i = 0;
		while (i < stmts.length) {
			var st = stmts[i];
			switch (st.kind) {
				case ECall(callee, _):
					switch (callee.kind) {
						case EConst(ICSuper): inBody = true;
						case _: inBody = true;
					}
				case EBinOp(BOAssign, lhs, rhs):
					switch (lhs.kind) {
						case EField(target, fieldName, false):
							switch (target.kind) {
								case EConst(ICThis):
									if (inBody || referencesThis(rhs)) {
										if (out.indexOf(fieldName) < 0) {
											out.push(fieldName);
										}
									}
								case _: inBody = true;
							}
						case _: inBody = true;
					}
				case _:
					inBody = true;
			}
			i = i + 1;
		}
		return out;
	}

	// ------------------------------------------------------------------
	// Function / constructor body lowering
	// ------------------------------------------------------------------

	public function functionBody(cls:IrClassDecl, f:IrField, func:IrFunc, depth:Int):Array<String> {
		var savedClass = currentClass;
		var savedField = currentFieldName;
		var savedNullable = currentFuncReturnsNullable;
		var savedVoid = currentFuncReturnsVoid;
		var savedRetTy = currentFuncRetTy;
		var savedOk = currentResultOk;
		var savedErr = currentResultErr;
		var savedMutated = mutatedIds.copy();
		var savedFlow = copyIntBool(flowPromotedNonNull);
		var savedHalves = fpInt64HalvesIds.copy();
		var savedMaybeAbsent = maybeAbsentLocalIds.copy();

		currentClass = cls;
		currentModule = imports.selfModule;
		currentFieldName = f.name;
		currentFuncReturnsNullable = DartType.isNullableType(func.retTy);
		currentFuncReturnsVoid = isVoidType(func.retTy);
		currentFuncRetTy = func.retTy;
		currentResultOk = null;
		currentResultErr = null;
		clearIntBool(flowPromotedNonNull);
		clearIntArray(mutatedIds);
		clearIntArray(fpInt64HalvesIds);
		clearIntArray(maybeAbsentLocalIds);

		var lines:Array<String> = [];
		if (func.body != null) {
			collectMutatedLocals(func.body);
			var returnTail = !currentFuncReturnsVoid;
			emitStmt(func.body, lines, depth, returnTail);
		}

		currentClass = savedClass;
		currentFieldName = savedField;
		currentFuncReturnsNullable = savedNullable;
		currentFuncReturnsVoid = savedVoid;
		currentFuncRetTy = savedRetTy;
		currentResultOk = savedOk;
		currentResultErr = savedErr;
		restoreIntArray(mutatedIds, savedMutated);
		restoreIntBool(flowPromotedNonNull, savedFlow);
		restoreIntArray(fpInt64HalvesIds, savedHalves);
		restoreIntArray(maybeAbsentLocalIds, savedMaybeAbsent);
		return lines;
	}

	public function valueTypeFunctionBody(cls:IrClassDecl, f:IrField, func:IrFunc, fieldName:String):Array<String> {
		var savedRecvId = valueTypeReceiverId;
		var savedRecvName = valueTypeReceiverName;
		if (func.args.length > 0 && (!f.isStatic || func.args[0].name == "this")) {
			valueTypeReceiverId = func.args[0].id;
			valueTypeReceiverName = fieldName;
		}
		var lines = functionBody(cls, f, func, 2);
		valueTypeReceiverId = savedRecvId;
		valueTypeReceiverName = savedRecvName;
		return lines;
	}

	public function valueTypeConstructorBody(cls:IrClassDecl, f:IrField, func:IrFunc):Array<String> {
		return functionBody(cls, f, func, 2);
	}

	public function constructorParts(cls:IrClassDecl, f:IrField, func:IrFunc):DartConstructorParts {
		var savedClass = currentClass;
		var savedField = currentFieldName;
		var savedVoid = currentFuncReturnsVoid;
		var savedMutated = mutatedIds.copy();
		var savedFlow = copyIntBool(flowPromotedNonNull);

		currentClass = cls;
		currentModule = imports.selfModule;
		currentFieldName = f.name;
		currentFuncReturnsVoid = true;
		clearIntBool(flowPromotedNonNull);
		clearIntArray(mutatedIds);

		var formalFields:Array<{paramName:String, fieldName:String}> = [];
		var fieldInits:Array<String> = [];
		var superCall:Null<String> = null;
		var bodyLines:Array<String> = [];

		if (func.body != null) {
			collectMutatedLocals(func.body);
			var stmts = PolicyQueries.statementsOf(func.body);
			var i = 0;
			while (i < stmts.length) {
				var st = stmts[i];
				var handled = false;
				switch (st.kind) {
					case ECall(callee, args):
						switch (callee.kind) {
							case EConst(ICSuper):
								var renderedArgs:Array<String> = [];
								var ai = 0;
								while (ai < args.length) {
									renderedArgs.push(expr(args[ai]));
									ai = ai + 1;
								}
								superCall = "super(" + renderedArgs.join(", ") + ")";
								handled = true;
							case _:
						}
					case EBinOp(BOAssign, lhs, rhs):
						switch (lhs.kind) {
							case EField(target, fieldName, false):
								switch (target.kind) {
									case EConst(ICThis):
										var dartField = resolveInstanceMemberName(TClass(cls.fullName, []), fieldName);
										var rhsCoerced = coerceStructToExpected(rhs, lhs.ty);
										var rhsText = rhsCoerced != null ? rhsCoerced : expr(rhs);
										var isSimpleParam = false;
										switch (rhs.kind) {
											case ELocal(rv):
												var pi = 0;
												while (pi < func.args.length) {
													if (func.args[pi].id == rv.id) {
														var pn = parameterName(rv, rv.name);
														if (pn == dartField && fieldInits.length == 0 && superCall == null && bodyLines.length == 0) {
															formalFields.push({paramName: pn, fieldName: dartField});
															isSimpleParam = true;
														}
														break;
													}
													pi = pi + 1;
												}
											case _:
										}
										if (!isSimpleParam) {
											var fieldDeclTy:Null<IrType> = null;
											var fdi = 0;
											while (fdi < cls.fields.length) {
												if (cls.fields[fdi].name == fieldName) {
													fieldDeclTy = cls.fields[fdi].ty;
													break;
												}
												fdi = fdi + 1;
											}
											if (fieldDeclTy != null && !DartType.isNullableType(fieldDeclTy) && DartType.isNullableType(rhs.ty) && rhsText != "null" && !StringTools.endsWith(rhsText, "!") && !isLocalFlowNonNull(rhs)) {
												rhsText = "(" + rhsText + ")!";
											}
											if (bodyLines.length == 0 && superCall == null && !referencesThis(rhs)) {
												fieldInits.push(dartField + " = " + rhsText);
											} else {
												bodyLines.push("    this." + dartField + " = " + rhsText + ";");
											}
										}
										handled = true;
									case _:
								}
							case _:
						}
					case _:
				}
				if (!handled) {
					emitStmt(st, bodyLines, 2, false);
				}
				i = i + 1;
			}
		}

		currentClass = savedClass;
		currentFieldName = savedField;
		currentFuncReturnsVoid = savedVoid;
		restoreIntArray(mutatedIds, savedMutated);
		restoreIntBool(flowPromotedNonNull, savedFlow);

		return {
			formalFields: formalFields,
			fieldInits: fieldInits,
			superCall: superCall,
			body: bodyLines
		};
	}

	function referencesThis(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICThis) | EConst(ICSuper): true;
			case EBinOp(_, l, r): referencesThis(l) || referencesThis(r);
			case EUnOp(_, _, op): referencesThis(op);
			case EArray(t, idx): referencesThis(t) || referencesThis(idx);
			case EField(t, _, _): referencesThis(t);
			case ECall(c, args):
				var found = referencesThis(c);
				var i = 0;
				while (!found && i < args.length) {
					found = referencesThis(args[i]);
					i = i + 1;
				}
				found;
			case ENew(_, _, args):
				var found = false;
				var i = 0;
				while (!found && i < args.length) {
					found = referencesThis(args[i]);
					i = i + 1;
				}
				found;
			case ECast(inner, _, _): referencesThis(inner);
			case EMeta(_, inner): referencesThis(inner);
			case EArrayDecl(elems):
				var found = false;
				var i = 0;
				while (!found && i < elems.length) {
					found = referencesThis(elems[i]);
					i = i + 1;
				}
				found;
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Statement emission
	// ------------------------------------------------------------------

	function isSwitchExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case ESwitch(_, _, _, _): true;
			case EMeta(_, inner): isSwitchExpr(inner);
			case _: false;
		};
	}

	function isSelfReferencingFuncInit(varId:Int, init:IrExpr):Bool {
		return switch (init.kind) {
			case EFunction(fn): fn.body != null && referencesLocal(fn.body, varId);
			case EMeta(_, inner): isSelfReferencingFuncInit(varId, inner);
			case _: false;
		};
	}

	function referencesLocal(e:IrExpr, varId:Int):Bool {
		return switch (e.kind) {
			case ELocal(v): v.id == varId;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (referencesLocal(stmts[i], varId)) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, el):
				referencesLocal(c, varId) || referencesLocal(t, varId) || (el != null && referencesLocal(el, varId));
			case ERangeFor(_, s, en, b):
				referencesLocal(s, varId) || referencesLocal(en, varId) || referencesLocal(b, varId);
			case EWhile(c, b, _):
				referencesLocal(c, varId) || referencesLocal(b, varId);
			case ESwitch(subj, cases, def, _):
				if (referencesLocal(subj, varId)) return true;
				var i = 0;
				while (i < cases.length) {
					if (referencesLocal(cases[i].body, varId)) return true;
					i = i + 1;
				}
				def != null && referencesLocal(def, varId);
			case ETry(b, catches):
				if (referencesLocal(b, varId)) return true;
				var i = 0;
				while (i < catches.length) {
					if (referencesLocal(catches[i].body, varId)) return true;
					i = i + 1;
				}
				false;
			case EVar(_, init):
				init != null && referencesLocal(init, varId);
			case EBinOp(_, l, r):
				referencesLocal(l, varId) || referencesLocal(r, varId);
			case EUnOp(_, _, op):
				referencesLocal(op, varId);
			case ECall(c, args):
				if (referencesLocal(c, varId)) return true;
				var i = 0;
				while (i < args.length) {
					if (referencesLocal(args[i], varId)) return true;
					i = i + 1;
				}
				false;
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (referencesLocal(args[i], varId)) return true;
					i = i + 1;
				}
				false;
			case EArray(a, idx):
				referencesLocal(a, varId) || referencesLocal(idx, varId);
			case EField(t, _, _):
				referencesLocal(t, varId);
			case EArrayDecl(elems):
				var i = 0;
				while (i < elems.length) {
					if (referencesLocal(elems[i], varId)) return true;
					i = i + 1;
				}
				false;
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (referencesLocal(fields[i].expr, varId)) return true;
					i = i + 1;
				}
				false;
			case EFunction(fn):
				fn.body != null && referencesLocal(fn.body, varId);
			case EReturn(v):
				v != null && referencesLocal(v, varId);
			case EThrow(v):
				referencesLocal(v, varId);
			case ECast(inner, _, _) | EMeta(_, inner) | EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				referencesLocal(inner, varId);
			case _: false;
		};
	}

	function findPutValueType(stmts:Array<IrExpr>, startIdx:Int, varId:Int):Null<{k:String, v:String}> {
		var i = startIdx;
		while (i < stmts.length) {
			var found = findPutValueTypeInExpr(stmts[i], varId);
			if (found != null) {
				return found;
			}
			i = i + 1;
		}
		return null;
	}

	function findPutValueTypeInExpr(e:IrExpr, varId:Int):Null<{k:String, v:String}> {
		return switch (e.kind) {
			case ECall(callee, args) if (args.length == 2):
				switch (callee.kind) {
					case EField(recv, "put", _):
						var isTarget = switch (recv.kind) {
							case ELocal(lv): lv.id == varId;
							case _: false;
						};
						if (isTarget) {
							var vTyStr = types.of(IrQueries.follow(args[1].ty, view.symtab));
							var kTyStr = types.of(IrQueries.follow(args[0].ty, view.symtab));
							if (vTyStr.length > 0 && vTyStr != "Object?" && vTyStr != "dynamic") {
								var rk = (kTyStr.length > 0 && kTyStr != "Object?" && kTyStr != "dynamic") ? kTyStr : "String";
								return {k: rk, v: vTyStr};
							}
						}
					case _:
				}
				for (a in args) {
					var r = findPutValueTypeInExpr(a, varId);
					if (r != null) return r;
				}
				null;
			case EBlock(ss):
				findPutValueType(ss, 0, varId);
			case EVar(_, init) if (init != null):
				findPutValueTypeInExpr(init, varId);
			case EBinOp(BOAssign, _, rhs):
				findPutValueTypeInExpr(rhs, varId);
			case EWhile(_, body, _) | ERangeFor(_, _, _, body):
				findPutValueTypeInExpr(body, varId);
			case EIf(_, t, f):
				var rt = findPutValueTypeInExpr(t, varId);
				rt != null ? rt : (f != null ? findPutValueTypeInExpr(f, varId) : null);
			case EMeta(_, inner):
				findPutValueTypeInExpr(inner, varId);
			case _: null;
		};
	}

	function emitStmt(e:IrExpr, lines:Array<String>, depth:Int, isReturn:Bool, ?assignTarget:String):Void {
		var pad = indent(depth);
		switch (e.kind) {
			case EMeta(_, inner):
				emitStmt(inner, lines, depth, isReturn, assignTarget);
			case EBlock(stmts):
				if ((isReturn || assignTarget != null) && valueTypeCtorWrapType(stmts, e.ty) != null) {
					var wrapped = expr(e);
					if (assignTarget != null) {
						lines.push(pad + assignTarget + " = " + wrapped + ";");
					} else {
						lines.push(pad + "return " + wrapped + ";");
					}
					return;
				}
				var i = 0;
				while (i < stmts.length) {
					var last = i == stmts.length - 1;
					switch (stmts[i].kind) {
						case EVar(v, init) if (init != null && !last):
							var name = localName(v);
							var kw = (!v.isMutable && !hasInt(mutatedIds, v.id)) ? "final " : "var ";
							var rhsPreview = switch (init.kind) {
								case ECall(callee, _):
									switch (callee.kind) {
										case ETypeExpr(n) if (n == "SortedTable.mapBuilder" || n == "runtime.SortedTable.mapBuilder"): true;
										case EField(_, "mapBuilder", _): true;
										case _: false;
									}
								case _: false;
							};
							if (rhsPreview) {
								var kv = findPutValueType(stmts, i + 1, v.id);
								if (kv != null) {
									var rhs = lowerForDest(init, Assignment(name), DartType.isNullableType(v.ty));
									var targetPrefix = runtimePrefix() + "SortedTable.mapBuilder(";
									if (StringTools.startsWith(rhs, targetPrefix)) {
										rhs = runtimePrefix() + "SortedTable.mapBuilder<" + kv.k + ", " + kv.v + ">(" + rhs.substr(targetPrefix.length);
										lines.push(pad + kw + name + " = " + rhs + ";");
										i = i + 1;
										continue;
									}
								}
							}
						case _:
					}
					emitStmt(stmts[i], lines, depth, isReturn && last, last ? assignTarget : null);
					i = i + 1;
				}
			case EVar(v, init):
				if (init != null && !isReturn) {
					switch (init.kind) {
						case ETypeExpr(fullName):
							var aliasCls = view.getClass(fullName);
							if (aliasCls != null && isFlattenedStaticsClass(aliasCls)) {
								setIntString(typeAliasLocals, v.id, fullName);
								return;
							}
						case _:
					}
				}
				var prevHoist = hoistLines;
				var prevDepth = hoistDepth;
				var localHoist:Array<String> = [];
				var stmtOut:Array<String> = [];
				hoistLines = localHoist;
				hoistDepth = depth;
				var name = localName(v);
				var kw = (!v.isMutable && !hasInt(mutatedIds, v.id)) ? "final " : "var ";
				var explicitType = "";
				if (init == null) {
					explicitType = types.of(v.ty) + " ";
					kw = "";
					stmtOut.push(pad + explicitType + name + ";");
				} else if (isEmptyArrayLiteral(init)) {
					var elemTy = arrayElementType(v.ty);
					stmtOut.push(pad + kw + name + " = " + types.emptyArrayLiteral(elemTy) + ";");
				} else if (switch (init.kind) {
					case EArrayDecl(elems) if (elems.length > 0 && elems.length == 1 && switch (elems[0].kind) { case EConst(ICNull): true; case _: false; }): true;
					case _: false;
				}) {
					var elemTy = arrayElementType(v.ty);
					stmtOut.push(pad + kw + name + " = <" + (elemTy != null ? types.of(elemTy) : "Object?") + ">[null];");
				} else if (isSwitchExpr(init)) {
					stmtOut.push(pad + types.of(v.ty) + " " + name + ";");
					emitStmt(init, stmtOut, depth, false, name);
				} else if (isSelfReferencingFuncInit(v.id, init)) {
					var rhs = lowerForDest(init, Assignment(name), DartType.isNullableType(v.ty));
					stmtOut.push(pad + "late " + types.of(v.ty) + " " + name + ";");
					stmtOut.push(pad + name + " = " + rhs + ";");
				} else {
					var coercedInit = coerceStructToExpected(init, v.ty);
					var rhs = coercedInit != null ? coercedInit : lowerForDest(init, Assignment(name), DartType.isNullableType(v.ty) || isDartNullableCall(init));
					rhs = unwrapAbstractIfNeeded(rhs, init.ty, v.ty);
					var arithAbsTy:Null<IrType> = switch (init.kind) {
						case EBinOp(BOAdd | BOSub | BOMul | BODiv, l, _):
							switch (l.kind) { case ELocal(lv): lv.ty; case _: l.ty; }
						case EUnOp(UONeg, _, l):
							switch (l.kind) { case ELocal(lv): lv.ty; case _: l.ty; }
						case _: null;
					};
					if (arithAbsTy != null) {
						rhs = unwrapAbstractIfNeeded(rhs, arithAbsTy, v.ty);
					}
					if (isFpHelperInt64HalvesExpr(init)) {
						addInt(fpInt64HalvesIds, v.id);
					}
					if (isDartNullableCall(init)) {
						addInt(maybeAbsentLocalIds, v.id);
					}
					if (!DartType.isNullableType(v.ty) && currentFuncReturnsNullable && blockReturnsNull(init)) {
						stmtOut.push(pad + kw + name + " = " + rhs + ";");
						stmtOut.push(pad + "if (" + name + " == null) {");
						stmtOut.push(pad + "  return null;");
						stmtOut.push(pad + "}");
					} else if (DartType.isNullableType(v.ty) && !DartType.isNullableType(init.ty)) {
						stmtOut.push(pad + types.of(v.ty) + " " + name + " = " + rhs + ";");
					} else if (switch (init.kind) { case EFunction(_): true; case _: false; }) {
						var vTyText = types.of(v.ty);
						var prefix = kw == "final " ? "final " : "";
						if (vTyText.length > 0 && vTyText.indexOf("Object?") < 0 && vTyText != "dynamic") {
							stmtOut.push(pad + prefix + vTyText + " " + name + " = " + rhs + ";");
						} else {
							stmtOut.push(pad + kw + name + " = " + rhs + ";");
						}
					} else if (rhs.indexOf("Map()") >= 0 && types.of(v.ty).indexOf("Map<") >= 0 && types.of(v.ty).indexOf("Object?") < 0) {
						var prefix = kw == "final " ? "final " : "";
						stmtOut.push(pad + prefix + types.of(v.ty) + " " + name + " = " + rhs + ";");
					} else if (kw == "var " && (DartType.isStdResultType(v.ty, view.symtab) || resolveEnumDecl(v.ty) != null)) {
						var vTyText = types.of(v.ty);
						if (!DartType.isNullableType(v.ty) && isDartNullableExpr(init)) {
							vTyText = vTyText + "?";
						}
						stmtOut.push(pad + vTyText + " " + name + " = " + rhs + ";");
					} else if (!DartType.isNullableType(v.ty) && DartType.isNullableType(init.ty)) {
						var initLocalMutated = switch (ExprNorm.stripWrap(init).kind) {
							case ELocal(lv): hasInt(mutatedIds, lv.id);
							case _: false;
						};
						if (initLocalMutated && !StringTools.endsWith(rhs, "!")) {
							stmtOut.push(pad + kw + name + " = " + rhs + "!;");
						} else {
							var vTyText = types.of(v.ty);
							var prefix = kw == "final " ? "final " : "";
							if (kw == "final " && vTyText != "Object?" && vTyText != "dynamic" && vTyText != "void") {
								stmtOut.push(pad + prefix + vTyText + " " + name + " = " + rhs + ";");
							} else {
								stmtOut.push(pad + kw + name + " = " + rhs + ";");
							}
						}
					} else if (kw == "final " && !DartType.isNullableType(v.ty) && switch (ExprNorm.stripWrap(init).kind) { case ELocal(_): true; case _: false; }) {
						var vTyText = types.of(v.ty);
						if (vTyText.length > 0 && vTyText != "Object?" && vTyText != "dynamic" && vTyText != "void") {
							stmtOut.push(pad + "final " + vTyText + " " + name + " = " + rhs + ";");
						} else {
							stmtOut.push(pad + kw + name + " = " + rhs + ";");
						}
					} else {
						stmtOut.push(pad + kw + name + " = " + rhs + ";");
					}
				}
				if (isReturn) {
					stmtOut.push(pad + "return " + name + ";");
				}
				hoistLines = prevHoist;
				hoistDepth = prevDepth;
				var hi = 0;
				while (hi < localHoist.length) {
					lines.push(localHoist[hi]);
					hi = hi + 1;
				}
				var soi = 0;
				while (soi < stmtOut.length) {
					lines.push(stmtOut[soi]);
					soi = soi + 1;
				}
			case EIf(cond, thenB, elseB):
				emitIfStmt(cond, thenB, elseB, lines, depth, isReturn, assignTarget);
			case ERangeFor(iterVar, startE, endE, body):
				var iv = localName(iterVar);
				var startText = expr(startE);
				var endText = expr(endE);
				lines.push(pad + "for (var " + iv + " = " + startText + "; " + iv + " < " + endText + "; " + iv + "++) {");
				emitStmt(body, lines, depth + 1, false);
				lines.push(pad + "}");
			case EWhile(cond, body, isDoWhile):
				if (isDoWhile) {
					lines.push(pad + "do {");
					emitStmt(body, lines, depth + 1, false);
					lines.push(pad + "} while (" + expr(cond) + ");");
				} else {
					var forIn = matchForInIterator(cond, body);
					if (forIn != null) {
						var iv = localName(forIn.loopVar);
						var ikw = (!forIn.loopVar.isMutable && !hasInt(mutatedIds, forIn.loopVar.id)) ? "final " : "var ";
						lines.push(pad + "for (" + ikw + iv + " in " + expr(forIn.iterable) + ") {");
						var bi = 1;
						while (bi < forIn.stmts.length) {
							emitStmt(forIn.stmts[bi], lines, depth + 1, false);
							bi = bi + 1;
						}
						lines.push(pad + "}");
					} else {
						lines.push(pad + "while (" + expr(cond) + ") {");
						emitStmt(body, lines, depth + 1, false);
						lines.push(pad + "}");
					}
				}
			case ESwitch(subj, cases, def, isExhaustive):
				emitSwitchStmt(subj, cases, def, isExhaustive, lines, depth, isReturn, assignTarget);
			case ETry(body, catches):
				lines.push(pad + "try {");
				emitStmt(body, lines, depth + 1, isReturn);
				var ci = 0;
				while (ci < catches.length) {
					var c = catches[ci];
					var cvName = localName(c.local);
					addInt(catchVarIds, c.local.id);
					var catchTy = types.of(c.local.ty);
					if (catchTy == "Object" || catchTy == "Object?" || catchTy == "dynamic") {
						lines.push(pad + "} catch (" + cvName + ") {");
					} else {
						lines.push(pad + "} on " + catchTy + " catch (" + cvName + ") {");
					}
					emitStmt(c.body, lines, depth + 1, isReturn);
					ci = ci + 1;
				}
				lines.push(pad + "}");
			case EReturn(val):
				if (val == null) {
					lines.push(pad + "return;");
				} else if (isSwitchExpr(val) || switch (val.kind) { case ETry(_, _): true; case _: false; }) {
					emitStmt(val, lines, depth, true);
				} else {
					var prevHoist = hoistLines;
					var prevDepth = hoistDepth;
					var localHoist:Array<String> = [];
					var stmtOut:Array<String> = [];
					hoistLines = localHoist;
					hoistDepth = depth;
					if (currentResultOk != null && isResultOkCall(val)) {
						switch (val.kind) {
							case ECall(_, args) if (args.length == 1):
								stmtOut.push(pad + "return " + expr(args[0]) + ";");
							case _:
								stmtOut.push(pad + "return " + expr(val) + ";");
						}
					} else if (currentResultErr != null && isResultErrCall(val)) {
						switch (val.kind) {
							case ECall(_, args) if (args.length == 1):
								var rp = runtimePrefix();
								var fn = currentFieldName;
								stmtOut.push(pad + "throw " + rp + "BoringThrownErr(" + expr(args[0]) + ", '" + escapeDartString(currentModule + "." + (fn != null ? fn : "")) + "');");
							case _:
								stmtOut.push(pad + "return " + expr(val) + ";");
						}
					} else if (currentFuncReturnsVoid) {
						stmtOut.push(pad + expr(val) + ";");
						stmtOut.push(pad + "return;");
					} else {
						var coerced = currentFuncRetTy != null ? coerceStructToExpected(val, currentFuncRetTy) : null;
						var fn = currentFieldName;
						var rText = coerced != null ? coerced : lowerForDest(val, Return(fn != null ? fn : ""), currentFuncReturnsNullable);
						if ((isIntExpr(val) || switch (val.kind) { case EIf(_, t, el) if (el != null && isIntExpr(t) && isIntExpr(el)): true; case _: false; }) && currentFuncRetTy != null && DartType.isFloatType(unwrapNullType(currentFuncRetTy), view.symtab)) {
							rText = intToFloatText(rText);
						}
						if (currentFuncRetTy != null) {
							var actualRetTy = switch (ExprNorm.stripWrap(val).kind) {
								case ELocal(lv): lv.ty;
								case _: val.ty;
							};
							rText = wrapAbstractIfNeeded(rText, actualRetTy, currentFuncRetTy);
							if (!currentFuncReturnsNullable && DartType.isNullableType(val.ty) && rText != "null" && !StringTools.endsWith(rText, "!") && !isLocalFlowNonNull(val)) {
								rText = "(" + rText + ")!";
							}
						}
						stmtOut.push(pad + "return " + rText + ";");
					}
					hoistLines = prevHoist;
					hoistDepth = prevDepth;
					var hi = 0;
					while (hi < localHoist.length) {
						lines.push(localHoist[hi]);
						hi = hi + 1;
					}
					var soi = 0;
					while (soi < stmtOut.length) {
						lines.push(stmtOut[soi]);
						soi = soi + 1;
					}
				}
			case EBreak:
				lines.push(pad + "break;");
			case EContinue:
				lines.push(pad + "continue;");
			case EThrow(val):
				lines.push(pad + "throw " + expr(val) + ";");
			case EConst(ICNull) if (isReturn && currentFuncReturnsVoid):
				// Void return: omit
			case EBinOp(BOAssign, lhs, rhs) if (!isReturn && assignTarget == null && isSwitchExpr(rhs)):
				emitStmt(rhs, lines, depth, false, expr(lhs));
			case _:
				var prevHoist = hoistLines;
				var prevDepth = hoistDepth;
				var localHoist:Array<String> = [];
				var stmtOut:Array<String> = [];
				hoistLines = localHoist;
				hoistDepth = depth;
				if (isReturn) {
					if (currentResultOk != null && isResultOkCall(e)) {
						switch (e.kind) {
							case ECall(_, args) if (args.length == 1):
								stmtOut.push(pad + "return " + expr(args[0]) + ";");
							case _:
								stmtOut.push(pad + "return " + expr(e) + ";");
						}
					} else if (currentResultErr != null && isResultErrCall(e)) {
						switch (e.kind) {
							case ECall(_, args) if (args.length == 1):
								var rp = runtimePrefix();
								var fn = currentFieldName;
								stmtOut.push(pad + "throw " + rp + "BoringThrownErr(" + expr(args[0]) + ", '" + escapeDartString(currentModule + "." + (fn != null ? fn : "")) + "');");
							case _:
								stmtOut.push(pad + "return " + expr(e) + ";");
						}
					} else {
						var coerced = currentFuncRetTy != null ? coerceStructToExpected(e, currentFuncRetTy) : null;
						var fn = currentFieldName;
						var valText = coerced != null ? coerced : lowerForDest(e, Return(fn != null ? fn : ""), currentFuncReturnsNullable);
						stmtOut.push(pad + "return " + valText + ";");
					}
				} else if (assignTarget != null) {
					stmtOut.push(pad + assignTarget + " = " + expr(e) + ";");
				} else {
					var stmtText = expr(e);
					if (stmtText.length > 0) {
						stmtOut.push(pad + stmtText + ";");
					}
				}
				hoistLines = prevHoist;
				hoistDepth = prevDepth;
				var hi = 0;
				while (hi < localHoist.length) {
					lines.push(localHoist[hi]);
					hi = hi + 1;
				}
				var soi = 0;
				while (soi < stmtOut.length) {
					lines.push(stmtOut[soi]);
					soi = soi + 1;
				}
		}
	}

	function isResultTryPropagationSwitch(subj:IrExpr, cases:Array<IrSwitchCase>):Bool {
		var eff = switch (subj.kind) {
			case EEnumIndex(inner): inner;
			case _: subj;
		};
		if (!DartType.isStdResultType(eff.ty, view.symtab)) {
			return false;
		}
		var ci = 0;
		while (ci < cases.length) {
			if (containsErrReturn(cases[ci].body)) {
				return true;
			}
			ci = ci + 1;
		}
		return false;
	}

	function containsErrReturn(e:IrExpr):Bool {
		if (isResultErrCall(e)) {
			return true;
		}
		return switch (e.kind) {
			case EReturn(v) if (v != null && isResultErrCall(v)):
				true;
			case EBlock(stmts):
				var found = false;
				var i = 0;
				while (i < stmts.length && !found) {
					if (containsErrReturn(stmts[i])) {
						found = true;
					}
					i = i + 1;
				}
				found;
			case ESwitch(_, cases, def, _):
				var ci = 0;
				while (ci < cases.length) {
					if (containsErrReturn(cases[ci].body)) {
						return true;
					}
					ci = ci + 1;
				}
				def != null && containsErrReturn(def);
			case EIf(_, t, f):
				containsErrReturn(t) || (f != null && containsErrReturn(f));
			case EVar(_, init):
				init != null && containsErrReturn(init);
			case EMeta(_, inner):
				containsErrReturn(inner);
			case _:
				false;
		};
	}

	function emitIfStmt(cond:IrExpr, thenB:IrExpr, elseB:Null<IrExpr>, lines:Array<String>, depth:Int, isReturn:Bool, ?assignTarget:String):Void {
		var pad = indent(depth);
		switch (cond.kind) {
			case EBinOp(BOBoolOr, orL, orR) if (nullGuardLocal(orL) != null && !isNotNullGuard(orL)):
				var lPrevHoist = hoistLines;
				var lPrevDepth = hoistDepth;
				var lHoist:Array<String> = [];
				hoistLines = lHoist;
				hoistDepth = depth;
				var lText = expr(orL);
				if (DartType.isNullableType(orL.ty)) {
					lText = "(" + lText + ") == true";
				}
				var rHoist:Array<String> = [];
				hoistLines = rHoist;
				hoistDepth = depth + 1;
				var savedFlowOr = copyIntBool(flowPromotedNonNull);
				var orG = nullGuardLocal(orL);
				if (orG != null) {
					setIntBool(flowPromotedNonNull, orG.id, true);
				}
				var rText = expr(orR);
				if (DartType.isNullableType(orR.ty)) {
					rText = "(" + rText + ") == true";
				}
				hoistLines = lPrevHoist;
				hoistDepth = lPrevDepth;
				if (rHoist.length > 0) {
					var lhi = 0;
					while (lhi < lHoist.length) {
						lines.push(lHoist[lhi]);
						lhi = lhi + 1;
					}
					lines.push(pad + "if (" + lText + ") {");
					emitStmt(thenB, lines, depth + 1, isReturn, assignTarget);
					lines.push(pad + "} else {");
					var rhi = 0;
					while (rhi < rHoist.length) {
						lines.push(rHoist[rhi]);
						rhi = rhi + 1;
					}
					lines.push(pad + "  if (" + rText + ") {");
					emitStmt(thenB, lines, depth + 2, isReturn, assignTarget);
					if (elseB != null) {
						lines.push(pad + "  } else {");
						emitStmt(elseB, lines, depth + 2, isReturn, assignTarget);
					}
					lines.push(pad + "  }");
					lines.push(pad + "}");
					restoreIntBool(flowPromotedNonNull, savedFlowOr);
					return;
				}
				restoreIntBool(flowPromotedNonNull, savedFlowOr);
			case _:
		}
		var prevHoist = hoistLines;
		var prevDepth = hoistDepth;
		var localHoist:Array<String> = [];
		hoistLines = localHoist;
		hoistDepth = depth;
		var condText = expr(cond);
		if (DartType.isNullableType(cond.ty)) {
			condText = "(" + condText + ") == true";
		} else if (isIntExpr(cond) || condText == "0" || condText == "1") {
			condText = "(" + condText + ") != 0";
		}
		hoistLines = prevHoist;
		hoistDepth = prevDepth;
		var hi = 0;
		while (hi < localHoist.length) {
			lines.push(localHoist[hi]);
			hi = hi + 1;
		}
		var savedFlow = copyIntBool(flowPromotedNonNull);
		var guard = nullGuardLocal(cond);
		var isNotNull = isNotNullGuard(cond);
		if (guard != null && isNotNull) {
			setIntBool(flowPromotedNonNull, guard.id, true);
		}
		lines.push(pad + "if (" + condText + ") {");
		emitStmt(thenB, lines, depth + 1, isReturn, assignTarget);
		restoreIntBool(flowPromotedNonNull, savedFlow);
		if (elseB != null) {
			if (guard != null && !isNotNull) {
				setIntBool(flowPromotedNonNull, guard.id, true);
			}
			switch (elseB.kind) {
				case EIf(eCond, eThen, eElse):
					var ePrevHoist = hoistLines;
					var ePrevDepth = hoistDepth;
					var eLocalHoist:Array<String> = [];
					hoistLines = eLocalHoist;
					hoistDepth = depth + 1;
					var eCondText = expr(eCond);
					hoistLines = ePrevHoist;
					hoistDepth = ePrevDepth;
					if (eLocalHoist.length > 0) {
						lines.push(pad + "} else {");
						var ehi = 0;
						while (ehi < eLocalHoist.length) {
							lines.push(eLocalHoist[ehi]);
							ehi = ehi + 1;
						}
						lines.push(pad + "  if (" + eCondText + ") {");
						emitStmt(eThen, lines, depth + 2, isReturn, assignTarget);
						if (eElse != null) {
							lines.push(pad + "  } else {");
							emitStmt(eElse, lines, depth + 2, isReturn, assignTarget);
						}
						lines.push(pad + "  }");
						lines.push(pad + "}");
					} else {
						lines.push(pad + "} else if (" + eCondText + ") {");
						emitStmt(eThen, lines, depth + 1, isReturn, assignTarget);
						if (eElse != null) {
							lines.push(pad + "} else {");
							emitStmt(eElse, lines, depth + 1, isReturn, assignTarget);
						}
						lines.push(pad + "}");
					}
				case _:
					lines.push(pad + "} else {");
					emitStmt(elseB, lines, depth + 1, isReturn, assignTarget);
					lines.push(pad + "}");
			}
			restoreIntBool(flowPromotedNonNull, savedFlow);
		} else {
			lines.push(pad + "}");
		}
	}

	function matchForInIterator(cond:IrExpr, body:IrExpr):Null<{loopVar:IrVar, iterable:IrExpr, stmts:Array<IrExpr>}> {
		var iterable:Null<IrExpr> = switch (cond.kind) {
			case ECall(callee, args) if (args.length == 0):
				switch (callee.kind) {
					case EField(recv, fname, _) if (fname == "iterator"): recv;
					case _: null;
				}
			case _: null;
		};
		if (iterable == null) {
			return null;
		}
		var stmts:Null<Array<IrExpr>> = switch (body.kind) {
			case EBlock(s) if (s.length > 0): s;
			case _: null;
		};
		if (stmts == null) {
			return null;
		}
		var loopVar:Null<IrVar> = switch (stmts[0].kind) {
			case EVar(v, init) if (init == null): v;
			case _: null;
		};
		if (loopVar == null) {
			return null;
		}
		return {loopVar: loopVar, iterable: iterable, stmts: stmts};
	}

	function emitSwitchStmt(
		subj:IrExpr,
		cases:Array<IrSwitchCase>,
		def:Null<IrExpr>,
		isExhaustive:Bool,
		lines:Array<String>,
		depth:Int,
		isReturn:Bool,
		?assignTarget:String
	):Void {
		var pad = indent(depth);
		var enumIndexSubj:Null<IrExpr> = switch (subj.kind) {
			case EEnumIndex(inner): inner;
			case _: null;
		};
		var effSubjExpr = enumIndexSubj != null ? enumIndexSubj : subj;
		if (DartType.isStdResultType(effSubjExpr.ty, view.symtab)) {
			var prevSwHoist = hoistLines;
			var prevSwDepth = hoistDepth;
			var swLocalHoist:Array<String> = [];
			hoistLines = swLocalHoist;
			hoistDepth = depth;
			var subjText = expr(effSubjExpr);
			hoistLines = prevSwHoist;
			hoistDepth = prevSwDepth;
			var swhi = 0;
			while (swhi < swLocalHoist.length) {
				lines.push(swLocalHoist[swhi]);
				swhi = swhi + 1;
			}
			var scrutineeName = freshTemp("_sw");
			var rp = runtimePrefix();
			lines.push(pad + "final " + scrutineeName + " = " + subjText + ";");
			lines.push(pad + "switch (" + scrutineeName + ") {");
			switchScrutinees.push({exprText: subjText, varName: scrutineeName});
			var ci = 0;
			while (ci < cases.length) {
				var c = cases[ci];
				var isWildcard = c.values.length == 1 && switch (c.values[0].kind) {
					case EConst(ICNull) | ELocal(_): true;
					case _: false;
				};
				if (isWildcard) {
					lines.push(pad + "  default:");
				} else {
					var patterns:Array<String> = [];
					var vi = 0;
					while (vi < c.values.length) {
						var v = c.values[vi];
						var ctorName = extractEnumCtorName(v);
						var ctorIdx:Null<Int> = switch (v.kind) {
							case EEnumIndex(inner):
								switch (inner.kind) {
									case EConst(ICInt(n)): n;
									case _: null;
								}
							case EConst(ICInt(n)): n;
							case _: null;
						};
						if (ctorName == "Ok" || ctorIdx == 0) {
							patterns.push(rp + "BoringOk()");
						} else if (ctorName == "Err" || ctorIdx == 1) {
							patterns.push(rp + "BoringErr()");
						} else {
							patterns.push(expr(v));
						}
						vi = vi + 1;
					}
					lines.push(pad + "  case " + patterns.join(" || ") + ":");
				}
				var beforeResultCaseLen = lines.length;
				emitStmt(c.body, lines, depth + 2, isReturn, assignTarget);
				if (lines.length == beforeResultCaseLen && (ci + 1 < cases.length || def != null)) {
					lines.push(pad + "    break;");
				}
				ci = ci + 1;
			}
			if (def != null) {
				lines.push(pad + "  default:");
				emitStmt(def, lines, depth + 2, isReturn, assignTarget);
			}
			switchScrutinees.pop();
			lines.push(pad + "}");
			return;
		}
		var enumDecl = resolveEnumDecl(enumIndexSubj != null ? enumIndexSubj.ty : subj.ty);
		var isVariantEnum = enumDecl != null && !PolicyQueries.isParameterlessEnum(enumDecl);

		if (isVariantEnum && enumDecl != null) {
			var subjText = expr(enumIndexSubj != null ? enumIndexSubj : subj);
			var scrutineeName = freshTemp("_sw");
			lines.push(pad + "final " + scrutineeName + " = " + subjText + ";");
			lines.push(pad + "switch (" + scrutineeName + ") {");
			switchScrutinees.push({exprText: subjText, varName: scrutineeName});
			var sortedCtors = PolicyQueries.sortedEnumCtors(enumDecl);
			var ci = 0;
			while (ci < cases.length) {
				var c = cases[ci];
				var isWildcard = c.values.length == 1 && switch (c.values[0].kind) {
					case EConst(ICNull) | ELocal(_): true;
					case _: false;
				};
				if (isWildcard) {
					lines.push(pad + "  default:");
				} else {
					var patterns:Array<String> = [];
					var vi = 0;
					while (vi < c.values.length) {
						var pat = enumCasePattern(enumDecl, c.values[vi], sortedCtors);
						patterns.push(pat);
						vi = vi + 1;
					}
					lines.push(pad + "  case " + patterns.join(" || ") + ":");
				}
				var beforeEnumCaseLen = lines.length;
				emitStmt(c.body, lines, depth + 2, isReturn, assignTarget);
				if (lines.length == beforeEnumCaseLen && (ci + 1 < cases.length || def != null)) {
					lines.push(pad + "    break;");
				}
				ci = ci + 1;
			}
			if (def != null) {
				lines.push(pad + "  default:");
				emitStmt(def, lines, depth + 2, isReturn, assignTarget);
			}
			switchScrutinees.pop();
			lines.push(pad + "}");
			return;
		}

		if (enumDecl != null && enumIndexSubj != null && PolicyQueries.isParameterlessEnum(enumDecl)) {
			var subjText = expr(enumIndexSubj);
			var sortedCtors = PolicyQueries.sortedEnumCtors(enumDecl);
			var prefix = imports.type(types.moduleOf(enumDecl.fullName), enumDecl.name);
			var enumHead = prefix.length > 0 ? prefix + "." + enumDecl.name : enumDecl.name;
			lines.push(pad + "switch (" + subjText + ") {");
			var ci = 0;
			while (ci < cases.length) {
				var c = cases[ci];
				var isWildcard = c.values.length == 1 && switch (c.values[0].kind) {
					case EConst(ICNull): true;
					case _: false;
				};
				if (isWildcard) {
					lines.push(pad + "  default:");
				} else {
					var vi = 0;
					while (vi < c.values.length) {
						var v = c.values[vi];
						var ctorIdx:Null<Int> = switch (v.kind) {
							case EEnumIndex(inner):
								switch (inner.kind) {
									case EConst(ICInt(n)): n;
									case _: null;
								}
							case EConst(ICInt(n)): n;
							case _: null;
						};
						var ctorName = extractEnumCtorName(v);
						if (ctorName != null) {
							lines.push(pad + "  case " + enumHead + "." + DartDecl.dartSafeName(DartDecl.lowerFirst(ctorName)) + ":");
						} else if (ctorIdx != null && ctorIdx >= 0 && ctorIdx < sortedCtors.length) {
							lines.push(pad + "  case " + enumHead + "." + DartDecl.dartSafeName(DartDecl.lowerFirst(sortedCtors[ctorIdx].name)) + ":");
						} else {
							lines.push(pad + "  case " + expr(v) + ":");
						}
						vi = vi + 1;
					}
				}
				emitStmt(c.body, lines, depth + 2, isReturn, assignTarget);
				if (!isReturn && !alwaysExits(c.body)) {
					lines.push(pad + "    break;");
				}
				ci = ci + 1;
			}
			if (def != null) {
				lines.push(pad + "  default:");
				emitStmt(def, lines, depth + 2, isReturn, assignTarget);
				if (!isReturn && !alwaysExits(def)) {
					lines.push(pad + "    break;");
				}
			}
			lines.push(pad + "}");
			return;
		}

		var subjText = expr(subj);
		lines.push(pad + "switch (" + subjText + ") {");
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var isWildcard = c.values.length == 1 && switch (c.values[0].kind) {
				case EConst(ICNull) | ELocal(_): true;
				case _: false;
			};
			if (isWildcard) {
				lines.push(pad + "  default:");
			} else {
				var vi = 0;
				while (vi < c.values.length) {
					lines.push(pad + "  case " + expr(c.values[vi]) + ":");
					vi = vi + 1;
				}
			}
			emitStmt(c.body, lines, depth + 2, isReturn, assignTarget);
			if (!isReturn && !alwaysExits(c.body)) {
				lines.push(pad + "    break;");
			}
			ci = ci + 1;
		}
		if (def != null) {
			lines.push(pad + "  default:");
			emitStmt(def, lines, depth + 2, isReturn, assignTarget);
			if (!isReturn && !alwaysExits(def)) {
				lines.push(pad + "    break;");
			}
		}
		lines.push(pad + "}");
	}

	function enumCasePattern(en:IrEnumDecl, val:IrExpr, sortedCtors:Array<IrEnumCtor>):String {
		var ctorName = extractEnumCtorName(val);
		if (ctorName != null) {
			var clsName = DartDecl.constructClassName(en.name, ctorName);
			var prefix = imports.type(types.moduleOf(en.fullName), en.name);
			var head = prefix.length > 0 ? prefix + "." + clsName : clsName;
			return head + "()";
		}
		var ctorIdx:Null<Int> = switch (val.kind) {
			case EEnumIndex(inner):
				switch (inner.kind) {
					case EConst(ICInt(n)): n;
					case _: null;
				}
			case EConst(ICInt(n)): n;
			case _: null;
		};
		if (ctorIdx != null && ctorIdx >= 0 && ctorIdx < sortedCtors.length) {
			var ctor = sortedCtors[ctorIdx];
			var clsName = DartDecl.constructClassName(en.name, ctor.name);
			var prefix = imports.type(types.moduleOf(en.fullName), en.name);
			var head = prefix.length > 0 ? prefix + "." + clsName : clsName;
			return head + "()";
		}
		return expr(val);
	}

	function extractEnumCtorName(e:IrExpr):Null<String> {
		return switch (e.kind) {
			case EField(_, name, true): name;
			case ECall(callee, _): extractEnumCtorName(callee);
			case EConst(ICInt(_)): null;
			case EMeta(_, inner): extractEnumCtorName(inner);
			case _: null;
		};
	}

	function alwaysExits(e:IrExpr):Bool {
		return switch (e.kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue: true;
			case EBlock(stmts): stmts.length > 0 && alwaysExits(stmts[stmts.length - 1]);
			case EIf(_, t, el): el != null && alwaysExits(t) && alwaysExits(el);
			case EMeta(_, inner): alwaysExits(inner);
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Expression lowering
	// ------------------------------------------------------------------

	function expr(e:IrExpr):String {
		return switch (e.kind) {
			case EConst(c):
				lowerConst(c, e.ty);
			case ELocal(v):
				localName(v);
			case ETypeExpr(fullName):
				lowerTypeExpr(fullName);
			case EArray(target, index):
				var tText = lowerForDest(target, Receiver("[]"), false);
				var idxText = expr(index);
				if (DartType.isNullableType(index.ty) && idxText != "null" && !StringTools.endsWith(idxText, "!") && !isLocalFlowNonNull(index)) {
					idxText = "(" + idxText + ")!";
				}
				tText + "[" + idxText + "]";
			case EBinOp(op, lhs, rhs):
				lowerBinOp(op, lhs, rhs, e.ty);
			case EUnOp(op, isPostfix, operand):
				lowerUnOp(op, isPostfix, operand, e.ty);
			case EField(target, fieldName, isStatic):
				lowerField(target, fieldName, isStatic, e.ty);
			case ECall(callee, args):
				lowerCall(callee, args, e.ty);
			case ENew(classFullName, typeParams, args):
				lowerNew(classFullName, typeParams, args, e.ty);
			case EFunction(func):
				lowerFunction(func);
			case EVar(v, init):
				var name = localName(v);
				if (init == null) {
					types.of(v.ty) + " " + name;
				} else {
					"final " + name + " = " + expr(init);
				}
			case EBlock(stmts):
				if (stmts.length == 0) {
					"null";
				} else if (stmts.length == 1) {
					expr(stmts[0]);
				} else if (stmts.length == 2 && switch (stmts[0].kind) {
					case EVar(v, init) if (init != null && (v.name == "this" || v.name == "this_")):
						switch (ExprNorm.stripWrap(stmts[1]).kind) {
							case ELocal(lv): lv.id == v.id;
							case EReturn(rv) if (rv != null):
								switch (ExprNorm.stripWrap(rv).kind) {
									case ELocal(lv): lv.id == v.id;
									case _: false;
								}
							case _: false;
						}
					case _: false;
				}) {
					switch (stmts[0].kind) {
						case EVar(_, init) if (init != null):
							var initStr = unwrapAbstractIfNeeded(expr(init), init.ty, e.ty);
							if (StringTools.startsWith(initStr, "(")) {
								var close = initStr.indexOf(").");
								if (close > 1 && initStr.indexOf("(", 1) < 0) {
									initStr = initStr.substr(1, close - 1) + initStr.substr(close + 1);
								}
							}
							initStr;
						case _: "null";
					}
				} else if (hoistLines != null && !isVoidType(e.ty) && containsErrReturn(e)) {
					var tmpName = freshTemp("_blk");
					var blkTy = types.of(e.ty);
					var pad = indent(hoistDepth);
					if (blkTy == "Object?" || blkTy == "dynamic") {
						hoistLines.push(pad + "var " + tmpName + ";");
					} else {
						hoistLines.push(pad + blkTy + " " + tmpName + ";");
					}
					emitStmt(e, hoistLines, hoistDepth, false, tmpName);
					tmpName;
				} else {
					var iifeLines:Array<String> = [];
					var i = 0;
					while (i < stmts.length) {
						emitStmt(stmts[i], iifeLines, 1, i == stmts.length - 1 && !isVoidType(e.ty));
						i = i + 1;
					}
					var iife = "(() {\n" + iifeLines.join("\n") + "\n})()";
					var wrapTy = valueTypeCtorWrapType(stmts, e.ty);
					if (wrapTy == null) {
						var thisId = -1;
						var absWrap:Null<String> = null;
						var wi = 0;
						while (wi < stmts.length - 1) {
							switch (stmts[wi].kind) {
								case EVar(v, null) if (v.name == "this" || v.name == "this_"):
									thisId = v.id;
								case EVar(_, init) if (init != null && absWrap == null):
									var opTy:Null<IrType> = switch (init.kind) {
										case EBinOp(BOAdd | BOSub | BOMul | BODiv, l, _):
											switch (l.kind) { case ELocal(lv): lv.ty; case _: l.ty; }
										case EUnOp(UONeg, _, l):
											switch (l.kind) { case ELocal(lv): lv.ty; case _: l.ty; }
										case _: null;
									};
									if (opTy != null) {
										switch (unwrapNullType(IrQueries.follow(opTy, view.symtab))) {
											case TAbstract(fn, _, _) if (!isBuiltinAbstractName(fn)):
												absWrap = types.of(opTy);
											case _:
										}
									}
								case _:
							}
							wi = wi + 1;
						}
						if (thisId >= 0 && absWrap != null) {
							var lastSt = stmts[stmts.length - 1];
							var retThis = switch (lastSt.kind) {
								case ELocal(lv): lv.id == thisId;
								case EReturn(rv) if (rv != null):
									switch (rv.kind) {
										case ELocal(lv): lv.id == thisId;
										case _: false;
									}
								case _: false;
							};
							if (retThis) {
								wrapTy = absWrap;
							}
						}
					}
					wrapTy != null ? (wrapTy + "(" + iife + ")") : iife;
				}
			case EIf(cond, thenB, elseB):
				var cStr = expr(cond);
				if (DartType.isNullableType(cond.ty)) {
					cStr = "(" + cStr + ") == true";
				}
				if (elseB != null) {
					var tc = coerceStructToExpected(thenB, e.ty);
					var ec = coerceStructToExpected(elseB, e.ty);
					var tStr = tc != null ? tc : expr(thenB);
					var eStr = ec != null ? ec : expr(elseB);
					if ((isFloatExpr(elseB) || eStr == "0.0") && tStr.indexOf("return 0;") >= 0) {
						tStr = StringTools.replace(tStr, "return 0;", "return 0.0;");
					} else if ((isFloatExpr(thenB) || tStr == "0.0") && eStr.indexOf("return 0;") >= 0) {
						eStr = StringTools.replace(eStr, "return 0;", "return 0.0;");
					} else if (isIntExpr(thenB) && isFloatExpr(elseB)) {
						tStr = intToFloatText(tStr);
					} else if (isFloatExpr(thenB) && isIntExpr(elseB)) {
						eStr = intToFloatText(eStr);
					}
					switch (cond.kind) {
						case EBinOp(BONotEq, lhs, rhs) if ((switch (rhs.kind) { case EConst(ICNull): true; case _: false; }) && (switch (lhs.kind) { case EField(_): true; case _: false; }) && expr(lhs) == tStr):
							"(" + tStr + " ?? " + eStr + ")";
						case EBinOp(BOEq, lhs, rhs) if ((switch (rhs.kind) { case EConst(ICNull): true; case _: false; }) && (switch (lhs.kind) { case EField(_): true; case _: false; }) && expr(lhs) == eStr):
							"(" + eStr + " ?? " + tStr + ")";
						case _:
							"(" + cStr + " ? " + tStr + " : " + eStr + ")";
					}
				} else {
					"(() { if (" + cStr + ") { " + expr(thenB) + "; } })()";
				}
			case EArrayDecl(elements):
				if (elements.length == 0) {
					types.emptyArrayLiteral(arrayElementType(e.ty));
				} else if (elements.length == 1) {
					var elemExpTy = arrayElementType(e.ty);
					var comp = tryLowerArrayComprehension(elements[0], elemExpTy);
					if (comp != null) {
						comp;
					} else {
						var ec = elemExpTy != null ? coerceStructToExpected(elements[0], elemExpTy) : null;
						"[" + (ec != null ? ec : expr(elements[0])) + "]";
					}
				} else {
					var elemExpTy = arrayElementType(e.ty);
					var parts:Array<String> = [];
					var i = 0;
					while (i < elements.length) {
						var ec = elemExpTy != null ? coerceStructToExpected(elements[i], elemExpTy) : null;
						var elStr = ec != null ? ec : expr(elements[i]);
						if (elemExpTy != null && !DartType.isNullableType(elemExpTy) && DartType.isNullableType(elements[i].ty) && elStr != "null" && !StringTools.endsWith(elStr, "!") && !isLocalFlowNonNull(elements[i])) {
							elStr = "(" + elStr + ")!";
						}
						parts.push(elStr);
						i = i + 1;
					}
					"[" + parts.join(", ") + "]";
				}
			case EObjectDecl(_, fields):
				lowerObjectDecl(fields, e.ty);
			case ECast(inner, targetTy, castKind):
				lowerCast(inner, targetTy, castKind);
			case EMeta(_, inner):
				expr(inner);
			case EEnumIndex(inner):
				switch (inner.kind) {
					case EConst(ICInt(n)): Std.string(n);
					case _:
						if (DartType.isStdResultType(inner.ty, view.symtab)) {
							"(" + expr(inner) + " is " + runtimePrefix() + "BoringOk ? 0 : 1)";
						} else {
							var ed = resolveEnumDecl(inner.ty);
							var prop = (ed != null && !PolicyQueries.isParameterlessEnum(ed)) ? ".enumIndex" : ".index";
							expr(inner) + prop;
						}
				}
			case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
				lowerEnumParameter(inner, enumFullName, ctorName, paramIndex);
			case EReturn(v):
				v != null ? ("return " + expr(v)) : "return";
			case EThrow(v):
				"throw " + expr(v);
			case EBreak:
				"break";
			case EContinue:
				"continue";
			case ERangeFor(_, _, _, _) | EWhile(_, _, _):
				var tmpLines:Array<String> = [];
				emitStmt(e, tmpLines, 1, false);
				"(() {\n" + tmpLines.join("\n") + "\n})()";
			case ESwitch(subj, cases, def, isExhaustive):
				if (hoistLines != null
					&& !isVoidType(e.ty)
					&& currentFuncRetTy != null
					&& DartType.isStdResultType(currentFuncRetTy, view.symtab)
					&& isResultTryPropagationSwitch(subj, cases)) {
					var hLines = hoistLines;
					var hDepth = hoistDepth;
					var hPad = indent(hDepth);
					var tryTmp = freshTemp("_try");
					var switchOut:Array<String> = [];
					emitSwitchStmt(subj, cases, def, isExhaustive, switchOut, hDepth, false, tryTmp);
					hLines.push(hPad + "late final " + types.of(e.ty) + " " + tryTmp + ";");
					var swi = 0;
					while (swi < switchOut.length) {
						hLines.push(switchOut[swi]);
						swi = swi + 1;
					}
					tryTmp;
				} else {
					var tmpLines:Array<String> = [];
					emitStmt(e, tmpLines, 1, !isVoidType(e.ty));
					var swBody = tmpLines.join("\n");
					var hasFloatCase = DartType.isFloatType(unwrapNullType(e.ty), view.symtab);
					if (!hasFloatCase) {
						var fci = 0;
						while (fci < cases.length) {
							if (isFloatExpr(cases[fci].body)) {
								hasFloatCase = true;
								break;
							}
							fci = fci + 1;
						}
						if (!hasFloatCase && def != null && isFloatExpr(def)) {
							hasFloatCase = true;
						}
					}
					if (hasFloatCase && swBody.indexOf("return 0;") >= 0) {
						swBody = StringTools.replace(swBody, "return 0;", "return 0.0;");
					}
					"(() {\n" + swBody + "\n})()";
				}
			case ETry(_, _):
				var tmpLines:Array<String> = [];
				emitStmt(e, tmpLines, 1, !isVoidType(e.ty));
				"(() {\n" + tmpLines.join("\n") + "\n})()";
		};
	}

	function lowerConst(c:IrConst, ty:IrType):String {
		return switch (c) {
			case ICInt(value):
				switch (ty) {
					case TInt(32):
						// Wrap 32-bit literals to signed int32 to match `.toSigned(32)` arithmetic.
						Std.string(value | 0);
					case _:
						Std.string(value);
				}
			case ICFloat(raw):
				if (raw.indexOf(".") < 0 && raw.indexOf("e") < 0 && raw.indexOf("E") < 0) {
					raw + ".0";
				} else if (raw.length > 0 && raw.charAt(raw.length - 1) == ".") {
					raw + "0";
				} else {
					raw;
				}
			case ICString(value):
				"'" + escapeDartString(value) + "'";
			case ICBool(value):
				value ? "true" : "false";
			case ICNull:
				"null";
			case ICThis:
				valueTypeReceiverId >= 0 ? valueTypeReceiverName : "this";
			case ICSuper:
				"super";
		};
	}

	function isGrowableArrayType(ty:IrType):Bool {
		return switch (ty) {
			case TClass("Array", _): true;
			case TNull(inner): isGrowableArrayType(inner);
			case _: false;
		};
	}

	function lowerTypeExpr(fullName:String):String {
		switch (fullName) {
			case "Math":
				imports.useDartMath();
				return "math";
			case "String":
				return "String";
			case "Std":
				return "Std";
			case "std.Env" | "std.Process":
				imports.platformHost();
				return "platform_host";
			case "std.Fs":
				imports.useDartIo();
				return "File";
			case "haxe.io.FPHelper":
				imports.runtime("FPHelper");
				return "runtime";
			case "runtime.SortedTable" | "SortedTable":
				imports.runtime("SortedTable");
				return runtimePrefix() + "SortedTable";
			case "haxe.io.Bytes":
				imports.useTypedData();
				return "Uint8List";
			case _:
				if (StringTools.startsWith(fullName, "runtime.SortedTable.")) {
					imports.runtime("SortedTable");
					return runtimePrefix() + "SortedTable." + fullName.substr("runtime.SortedTable.".length);
				}
				if (StringTools.startsWith(fullName, "SortedTable.")) {
					imports.runtime("SortedTable");
					return runtimePrefix() + "SortedTable." + fullName.substr("SortedTable.".length);
				}
				var modName = types.moduleOf(fullName);
				var shortName = DartType.shortNameOf(fullName);
				var prefix = imports.value(modName, shortName);
				return prefix.length > 0 ? prefix + "." + shortName : shortName;
		}
	}

	function lowerBinOp(op:IrBinOp, lhs:IrExpr, rhs:IrExpr, resTy:IrType):String {
		return switch (op) {
			case BOAssignOp(innerOp):
				var lText = expr(lhs);
				var rText = lowerBinOp(innerOp, lhs, rhs, resTy);
				lText + " = " + rText;
			case BOAssign:
				switch (lhs.kind) {
					case EArray(arrTarget, arrIndex) if (isGrowableArrayType(arrTarget.ty)):
						var tText = lowerForDest(arrTarget, Receiver("[]"), false);
						var idxText = expr(arrIndex);
						if (DartType.isNullableType(arrIndex.ty) && idxText != "null" && !StringTools.endsWith(idxText, "!") && !isLocalFlowNonNull(arrIndex)) {
							idxText = "(" + idxText + ")!";
						}
						var rText = lowerForDest(rhs, Assignment(tText + "[" + idxText + "]"), DartType.isNullableType(lhs.ty));
						if (isIntExpr(rhs) && isFloatExpr(lhs)) {
							rText = intToFloatText(rText);
						}
						rText = unwrapAbstractIfNeeded(rText, rhs.ty, lhs.ty);
						imports.runtime("listSetGrow");
						return runtimePrefix() + "listSetGrow(" + tText + ", " + idxText + ", " + rText + ")";
					case _:
				}
				var lText = expr(lhs);
				var coercedRhs = coerceStructToExpected(rhs, lhs.ty);
				var rText = coercedRhs != null ? coercedRhs : lowerForDest(rhs, Assignment(lText), DartType.isNullableType(lhs.ty));
				if (isIntExpr(rhs) && isFloatExpr(lhs)) {
					rText = intToFloatText(rText);
				}
				rText = unwrapAbstractIfNeeded(rText, rhs.ty, lhs.ty);
				lText + " = " + rText;
			case BOAdd:
				if (isStringExpr(lhs) || isStringExpr(rhs) || isStringType(resTy)) {
					return templateLiteral(lhs, rhs);
				}
				var lStr = operand(lhs, op, false);
				var rStr = operand(rhs, op, true);
				var lFinal = (isIntExpr(lhs) && isFloatExpr(rhs)) ? intToFloatText(lStr) : lStr;
				var rFinal = (isIntExpr(rhs) && isFloatExpr(lhs)) ? intToFloatText(rStr) : rStr;
				if (isIntExpr(lhs) && isIntExpr(rhs) && !isInt64Expr(lhs) && !isInt64Expr(rhs)) {
					return "(" + lFinal + " + " + rFinal + ").toSigned(32)";
				}
				lFinal + " + " + rFinal;
			case BOSub | BOMul:
				var sym = opSymbol(op);
				var lStr = operand(lhs, op, false);
				var rStr = operand(rhs, op, true);
				var lFinal = (isIntExpr(lhs) && isFloatExpr(rhs)) ? intToFloatText(lStr) : lStr;
				var rFinal = (isIntExpr(rhs) && isFloatExpr(lhs)) ? intToFloatText(rStr) : rStr;
				if (isIntExpr(lhs) && isIntExpr(rhs) && !isInt64Expr(lhs) && !isInt64Expr(rhs)) {
					return "(" + lFinal + " " + sym + " " + rFinal + ").toSigned(32)";
				}
				lFinal + " " + sym + " " + rFinal;
			case BODiv:
				var lStr = operand(lhs, op, false);
				var rStr = operand(rhs, op, true);
				var lFinal = isIntExpr(lhs) ? intToFloatText(lStr) : lStr;
				var rFinal = isIntExpr(rhs) ? intToFloatText(rStr) : rStr;
				lFinal + " / " + rFinal;
			case BOMod:
				var lStr = operand(lhs, op, false);
				var rStr = operand(rhs, op, true);
				if (isIntExpr(lhs) && isIntExpr(rhs)) {
					return "(" + lStr + ").remainder(" + rStr + ")";
				}
				lStr + " % " + rStr;
			case BOShl:
				var lStr = operand(lhs, op, false);
				var rStr = operand(rhs, op, true);
				"(" + lStr + " << " + rStr + ").toSigned(32)";
			case BOShr:
				var lStr = operand(lhs, op, false);
				var rStr = operand(rhs, op, true);
				"(" + lStr + " >> " + rStr + ")";
			case BOUShr:
				var lStr = operand(lhs, op, false);
				var rStr = operand(rhs, op, true);
				"(" + lStr + ".toUnsigned(32) >> " + rStr + ").toSigned(32)";
			case BOLt | BOLtEq | BOGt | BOGtEq:
				if (isStringExpr(lhs) && isStringExpr(rhs)) {
					expr(lhs) + ".compareTo(" + expr(rhs) + ") " + opSymbol(op) + " 0";
				} else {
					var lRel = operand(lhs, op, false);
					var rRel = operand(rhs, op, true);
					if (DartType.isNullableType(lhs.ty) && lRel != "null" && !StringTools.endsWith(lRel, "!") && !isLocalFlowNonNull(lhs)) {
						lRel = "(" + lRel + ")!";
					}
					if (DartType.isNullableType(rhs.ty) && rRel != "null" && !StringTools.endsWith(rRel, "!") && !isLocalFlowNonNull(rhs)) {
						rRel = "(" + rRel + ")!";
					}
					lRel + " " + opSymbol(op) + " " + rRel;
				}
			case BOEq | BONotEq:
				var eqL = qualifyBareEnumCtor(lhs, rhs.ty);
				var eqR = qualifyBareEnumCtor(rhs, lhs.ty);
				var lRendered = eqL != null ? eqL : operand(lhs, op, false);
				var rRendered = eqR != null ? eqR : operand(rhs, op, true);
				lRendered + " " + opSymbol(op) + " " + rRendered;
			case BOBoolOr:
				var savedFlow = copyIntBool(flowPromotedNonNull);
				var orL = operand(lhs, op, false);
				if (DartType.isNullableType(lhs.ty)) {
					orL = "(" + orL + " == true)";
				}
				var leftFlow = copyIntBool(flowPromotedNonNull);
				var orGuard = nullGuardLocal(lhs);
				if (orGuard != null && !isNotNullGuard(lhs)) {
					setIntBool(flowPromotedNonNull, orGuard.id, true);
				}
				var orR = operand(rhs, op, true);
				if (DartType.isNullableType(rhs.ty)) {
					orR = "(" + orR + " == true)";
				}
				restoreIntBool(flowPromotedNonNull, leftFlow.length > 0 ? leftFlow : savedFlow);
				orL + " || " + orR;
			case BOBoolAnd:
				var savedFlow = copyIntBool(flowPromotedNonNull);
				var andL = operand(lhs, op, false);
				if (DartType.isNullableType(lhs.ty)) {
					andL = "(" + andL + " == true)";
				}
				var andGuard = nullGuardLocal(lhs);
				if (andGuard != null && isNotNullGuard(lhs)) {
					setIntBool(flowPromotedNonNull, andGuard.id, true);
				}
				var andR = operand(rhs, op, true);
				if (DartType.isNullableType(rhs.ty)) {
					andR = "(" + andR + " == true)";
				}
				restoreIntBool(flowPromotedNonNull, savedFlow);
				andL + " && " + andR;
			case BOAnd | BOOr | BOXor:
				operand(lhs, op, false) + " " + opSymbol(op) + " " + operand(rhs, op, true);
			case BOInterval:
				operand(lhs, op, false) + ".." + operand(rhs, op, true);
			case BOArrow:
				operand(lhs, op, false) + " => " + operand(rhs, op, true);
		};
	}

	function lowerUnOp(op:IrUnOp, isPostfix:Bool, operandExpr:IrExpr, resTy:IrType):String {
		var inner = expr(operandExpr);
		return switch (op) {
			case UOIncrement: isPostfix ? (inner + "++") : ("++" + inner);
			case UODecrement: isPostfix ? (inner + "--") : ("--" + inner);
			case UONot: "!" + (needsUnaryParens(operandExpr) ? "(" + inner + ")" : inner);
			case UONeg:
				if (inner == "-2147483648" && switch (operandExpr.kind) { case EConst(ICInt(_)): true; case _: false; }) {
					return "-2147483648";
				}
				if (StringTools.startsWith(inner, "-")) {
					return "-(" + inner + ")";
				}
				"-" + (needsUnaryParens(operandExpr) ? "(" + inner + ")" : inner);
			case UONegBits: "~" + (needsUnaryParens(operandExpr) ? "(" + inner + ")" : inner);
			case UOSpread: "..." + inner;
		};
	}

	function lowerField(target:IrExpr, fieldName:String, isStatic:Bool, resTy:IrType):String {
		switch (target.kind) {
			case ELocal(tv):
				var aliasedFullName = getIntString(typeAliasLocals, tv.id);
				if (aliasedFullName != null) {
					var synthTarget:IrExpr = {kind: ETypeExpr(aliasedFullName), ty: target.ty, span: target.span, floatRole: target.floatRole, useMode: target.useMode};
					return lowerField(synthTarget, fieldName, true, resTy);
				}
			case _:
		}

		if (isStatic) {
			switch (target.kind) {
				case ETypeExpr(fullName):
					if (fullName == "Math") {
						imports.useDartMath();
						return switch (fieldName) {
							case "PI": "math.pi";
							case "NEGATIVE_INFINITY": "double.negativeInfinity";
							case "POSITIVE_INFINITY": "double.infinity";
							case "NaN": "double.nan";
							case _: "math." + fieldName;
						};
					}
					if (fullName == "std.Env" || fullName == "std.Process") {
						imports.platformHost();
						return "platform_host." + fieldName;
					}
					var enumDecl = view.getEnum(fullName);
					if (enumDecl != null) {
						var eModName = types.moduleOf(enumDecl.fullName);
						var ePrefix = imports.type(eModName, enumDecl.name);
						if (PolicyQueries.isParameterlessEnum(enumDecl)) {
							var eHead = ePrefix.length > 0 ? ePrefix + "." + enumDecl.name : enumDecl.name;
							return eHead + "." + DartDecl.dartSafeName(DartDecl.lowerFirst(fieldName));
						}
						var clsName = DartDecl.constructClassName(enumDecl.name, fieldName);
						var head = ePrefix.length > 0 ? ePrefix + "." + clsName : clsName;
						var ec = 0;
						while (ec < enumDecl.ctors.length) {
							if (enumDecl.ctors[ec].name == fieldName) {
								return enumDecl.ctors[ec].args.length == 0 ? head + "()" : head;
							}
							ec = ec + 1;
						}
						return head;
					}
					var modName = types.moduleOf(fullName);
					var shortName = DartType.shortNameOf(fullName);
					var prefix = imports.value(modName, shortName);
					var clsDecl = view.getClass(fullName);
					if (clsDecl != null && isFlattenedStaticsClass(clsDecl)) {
						var memberName = resolveStaticMemberName(clsDecl, fieldName);
						return prefix.length > 0 ? prefix + "." + memberName : memberName;
					}
					var owner = prefix.length > 0 ? prefix + "." + shortName : shortName;
					return owner + "." + resolveStaticMemberName(clsDecl, fieldName);
				case _:
			}
		}

		var targetEnum = resolveEnumDecl(target.ty);
		if (targetEnum != null && PolicyQueries.isParameterlessEnum(targetEnum)) {
			var prefix = imports.type(types.moduleOf(targetEnum.fullName), targetEnum.name);
			var head = prefix.length > 0 ? prefix + "." + targetEnum.name : targetEnum.name;
			return head + "." + DartDecl.dartSafeName(DartDecl.lowerFirst(fieldName));
		}

		var recv = lowerForDest(target, Receiver(fieldName), false);
		if (fieldName == "length" && (isStringExpr(target) || isStringBufExpr(target) || DartType.isListType(target.ty, view.symtab))) {
			return recv + ".length";
		}
		if (fieldName == "code" && isStringExpr(target)) {
			return recv + ".codeUnitAt(0)";
		}
		if (fieldName == "length" && isBytesExpr(target)) {
			return recv + ".length";
		}
		return recv + "." + resolveInstanceMemberName(target.ty, fieldName);
	}

	function lowerCall(callee:IrExpr, args:Array<IrExpr>, resTy:IrType):String {
		var i64op = PolicyQueries.int64OpOf(callee, args);
		if (i64op != null) {
			return lowerInt64Op(i64op);
		}

		switch (callee.kind) {
			case ETypeExpr(fullName):
				if ((fullName == "Ok" || fullName == "Err") && args.length == 1 && DartType.isStdResultType(resTy, view.symtab)) {
					return runtimePrefix() + (fullName == "Ok" ? "BoringOk(" : "BoringErr(") + expr(args[0]) + ")";
				}
				var dotIdx = fullName.lastIndexOf(".");
				if (dotIdx > 0) {
					var special = lowerStaticCall(fullName.substr(0, dotIdx), fullName.substr(dotIdx + 1), args, resTy);
					if (special != null) {
						return special;
					}
				}
			case EField(target, fieldName, true):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var special = lowerStaticCall(fullName, fieldName, args, resTy);
						if (special != null) {
							return special;
						}
						if (args.length > 0 && (view.getAbstract(fullName) != null || StringTools.endsWith(fullName, "_Impl_"))) {
							switch (unwrapNullType(IrQueries.follow(args[0].ty, view.symtab))) {
								case TAbstract(aName, _, _) if (aName == fullName || StringTools.endsWith(fullName, "_Impl_")):
									var rest:Array<String> = [];
									var ri = 1;
									while (ri < args.length) {
										rest.push(expr(args[ri]));
										ri = ri + 1;
									}
									var mName = fieldName == "toString" ? "toStringValue" : fieldName;
									return expr(args[0]) + "." + mName + "(" + rest.join(", ") + ")";
								case _:
							}
						}
						if (args.length > 0) {
							var clsForExt = view.getClass(fullName);
							if (clsForExt != null) {
								var esi = 0;
								while (esi < clsForExt.statics.length) {
									var esf = clsForExt.statics[esi];
									if (esf.name == fieldName && (IrView.hasMeta(esf.meta, "extension") || IrView.hasMeta(esf.meta, ":extension")) && (isExtensionFallbackFn == null || !isExtensionFallbackFn(clsForExt, esf.name))) {
										var rest:Array<String> = [];
										var ri = 1;
										while (ri < args.length) {
											rest.push(expr(args[ri]));
											ri = ri + 1;
										}
										var recvStr = expr(args[0]);
										if (DartType.isNullableType(args[0].ty) && !StringTools.endsWith(recvStr, "!") && !isLocalFlowNonNull(args[0])) {
											recvStr = "(" + recvStr + ")!";
										}
										return recvStr + "." + fieldName + "(" + rest.join(", ") + ")";
									}
									esi = esi + 1;
								}
							}
						}
						if (args.length > 0 && currentClass != null && (fullName == currentClass.fullName || types.moduleOf(fullName) == types.moduleOf(currentClass.fullName))) {
							switch (args[0].kind) {
								case EConst(ICThis):
									var hasInst = false;
									var fi = 0;
									while (fi < currentClass.fields.length) {
										if (currentClass.fields[fi].name == fieldName) {
											hasInst = true;
											break;
										}
										fi = fi + 1;
									}
									if (hasInst) {
										var rest:Array<String> = [];
										var ri = 1;
										while (ri < args.length) {
											rest.push(expr(args[ri]));
											ri = ri + 1;
										}
										return "this." + fieldName + "(" + rest.join(", ") + ")";
									}
								case _:
							}
						}
					case _:
				}
			case EField(target, fieldName, false):
				switch (target.kind) {
					case ELocal(tv):
						var aliasedFullName = getIntString(typeAliasLocals, tv.id);
						if (aliasedFullName != null) {
							var special = lowerStaticCall(aliasedFullName, fieldName, args, resTy);
							if (special != null) {
								return special;
							}
						}
					case _:
				}
				var instSpecial = lowerInstanceCall(target, fieldName, args, resTy);
				if (instSpecial != null) {
					return instSpecial;
				}
			case _:
		}

		var calleeText = expr(callee);
		var calleeParams:Null<Array<{ty:IrType, isOptional:Bool}>> = switch (IrQueries.follow(callee.ty, view.symtab)) {
			case TFn(fnArgs, _):
				var ps:Array<{ty:IrType, isOptional:Bool}> = [];
				var fi = 0;
				while (fi < fnArgs.length) {
					ps.push({ty: fnArgs[fi].ty, isOptional: fnArgs[fi].isOptional});
					fi = fi + 1;
				}
				ps;
			case _: null;
		};
		if (calleeParams == null) {
			calleeParams = switch (callee.kind) {
				case EField(target, fieldName, true):
					switch (target.kind) {
						case ETypeExpr(enumFullName):
							var ed = resolveEnumDeclByName(enumFullName);
							if (ed != null) {
								var ctors = PolicyQueries.sortedEnumCtors(ed);
								var found:Null<Array<{ty:IrType, isOptional:Bool}>> = null;
								var ci = 0;
								while (ci < ctors.length) {
									if (ctors[ci].name == fieldName) {
										found = [];
										var ai = 0;
										while (ai < ctors[ci].args.length) {
											found.push({ty: ctors[ci].args[ai].ty, isOptional: false});
											ai = ai + 1;
										}
										break;
									}
									ci = ci + 1;
								}
								found;
							} else {
								resolveClassMethodParams(enumFullName, fieldName, true);
							}
						case _: null;
					}
				case EField(target, fieldName, false):
					var clsName = switch (IrQueries.follow(unwrapNullType(target.ty), view.symtab)) {
						case TClass(fn, _): fn;
						case _: null;
					};
					clsName != null ? resolveClassMethodParams(clsName, fieldName, false) : null;
				case _: null;
			};
		}
		var callHead = calleeText;
		if (DartType.isNullableType(callee.ty)) {
			callHead = "(" + calleeText + ")!";
		}
		var aligned = calleeParams != null ? alignArgsToParams(args, calleeParams) : null;
		var renderedArgs:Array<String> = [];
		if (aligned != null && calleeParams != null) {
			var ai = 0;
			while (ai < aligned.length) {
				var matchedArg = aligned[ai];
				if (matchedArg == null) {
					renderedArgs.push("null");
				} else {
					var expArgTy = ai < calleeParams.length ? calleeParams[ai].ty : null;
					var coerced = expArgTy != null ? coerceStructToExpected(matchedArg, expArgTy) : null;
					if (coerced != null) {
						renderedArgs.push(coerced);
					} else {
						var arrElemExp = expArgTy != null ? arrayElementType(expArgTy) : null;
						var arrRendered:Null<String> = null;
						if (arrElemExp != null) {
							switch (matchedArg.kind) {
								case EArrayDecl(elems) if (elems.length > 0):
									var parts:Array<String> = [];
									var ei = 0;
									while (ei < elems.length) {
										var ec = coerceStructToExpected(elems[ei], arrElemExp);
										var eStr = ec != null ? ec : expr(elems[ei]);
										if (!DartType.isNullableType(arrElemExp) && (DartType.isNullableType(elems[ei].ty) || classifyPresence(elems[ei]) == MaybeAbsent) && eStr != "null" && !StringTools.endsWith(eStr, "!") && !isLocalFlowNonNull(elems[ei])) {
											eStr = "(" + eStr + ")!";
										}
										parts.push(eStr);
										ei = ei + 1;
									}
									arrRendered = "[" + parts.join(", ") + "]";
								case _:
							}
						}
						var matchedIsNullable = DartType.isNullableType(matchedArg.ty) || classifyPresence(matchedArg) == MaybeAbsent;
						var defArg = (expArgTy != null && !DartType.isNullableType(expArgTy) && !StringTools.endsWith(calleeText, ".indexOf") && matchedIsNullable && !isLocalFlowNonNull(matchedArg)) ? resolveCallDefaultArg(callee, ai) : null;
						var argStr = arrRendered != null ? arrRendered : lowerForDest(matchedArg, Argument(calleeText), (expArgTy != null ? DartType.isNullableType(expArgTy) : false) || defArg != null);
						if (expArgTy != null) {
							if (isIntExpr(matchedArg) && DartType.isFloatType(unwrapNullType(expArgTy), view.symtab)) {
								argStr = intToFloatText(argStr);
							}
							argStr = wrapAbstractIfNeeded(argStr, matchedArg.ty, expArgTy);
							argStr = unwrapAbstractIfNeeded(argStr, matchedArg.ty, expArgTy);
							if (defArg != null && argStr != "null" && !StringTools.endsWith(argStr, "!")) {
								argStr = "(" + argStr + " ?? " + defArg + ")";
							} else if ((!DartType.isNullableType(expArgTy) || StringTools.endsWith(calleeText, ".indexOf")) && matchedIsNullable && argStr != "null" && !StringTools.endsWith(argStr, "!") && !isLocalFlowNonNull(matchedArg)) {
								argStr = "(" + argStr + ")!";
							}
						}
						renderedArgs.push(argStr);
					}
				}
				ai = ai + 1;
			}
			return callHead + "(" + renderedArgs.join(", ") + ")";
		}
		var i = 0;
		while (i < args.length) {
			var expArgTy = (calleeParams != null && i < calleeParams.length) ? calleeParams[i].ty : null;
			var coerced = expArgTy != null ? coerceStructToExpected(args[i], expArgTy) : null;
			if (coerced != null) {
				renderedArgs.push(coerced);
			} else {
				var arrElemExp = expArgTy != null ? arrayElementType(expArgTy) : null;
				var arrRendered:Null<String> = null;
				if (arrElemExp != null) {
					switch (args[i].kind) {
						case EArrayDecl(elems) if (elems.length > 0):
							var parts:Array<String> = [];
							var ei = 0;
							while (ei < elems.length) {
								var ec = coerceStructToExpected(elems[ei], arrElemExp);
								var eStr = ec != null ? ec : expr(elems[ei]);
								if (!DartType.isNullableType(arrElemExp) && (DartType.isNullableType(elems[ei].ty) || classifyPresence(elems[ei]) == MaybeAbsent) && eStr != "null" && !StringTools.endsWith(eStr, "!") && !isLocalFlowNonNull(elems[ei])) {
									eStr = "(" + eStr + ")!";
								}
								parts.push(eStr);
								ei = ei + 1;
							}
							arrRendered = "[" + parts.join(", ") + "]";
						case _:
					}
				}
				var posIsNullable = DartType.isNullableType(args[i].ty) || classifyPresence(args[i]) == MaybeAbsent;
				var defArgPos = (expArgTy != null && !DartType.isNullableType(expArgTy) && posIsNullable && !isLocalFlowNonNull(args[i])) ? resolveCallDefaultArg(callee, i) : null;
				var argStr = arrRendered != null ? arrRendered : lowerForDest(args[i], Argument(calleeText), (expArgTy != null ? DartType.isNullableType(expArgTy) : false) || defArgPos != null);
				if (expArgTy != null) {
					if (isIntExpr(args[i]) && DartType.isFloatType(unwrapNullType(expArgTy), view.symtab)) {
						argStr = intToFloatText(argStr);
					}
					argStr = wrapAbstractIfNeeded(argStr, args[i].ty, expArgTy);
					argStr = unwrapAbstractIfNeeded(argStr, args[i].ty, expArgTy);
					if (defArgPos != null && argStr != "null" && !StringTools.endsWith(argStr, "!")) {
						argStr = "(" + argStr + " ?? " + defArgPos + ")";
					} else if (!DartType.isNullableType(expArgTy) && posIsNullable && argStr != "null" && !StringTools.endsWith(argStr, "!") && !isLocalFlowNonNull(args[i])) {
						argStr = "(" + argStr + ")!";
					}
				} else if (StringTools.endsWith(calleeText, ".indexOf") && posIsNullable && argStr != "null" && !StringTools.endsWith(argStr, "!") && !isLocalFlowNonNull(args[i])) {
					argStr = "(" + argStr + ")!";
				}
				renderedArgs.push(argStr);
			}
			i = i + 1;
		}
		return callHead + "(" + renderedArgs.join(", ") + ")";
	}

	function safeKeyComparator(ty:IrType):String {
		return switch (ty) {
			case TInt(_), TFloat(_):
				"(left, right) => left.compareTo(right)";
			case TBool:
				"(left, right) => (left == right) ? 0 : (left ? 1 : -1)";
			case TString:
				"(left, right) => left.compareTo(right)";
			case TClass(fullName, _) if (fullName == "String"):
				"(left, right) => left.compareTo(right)";
			case TEnum(fullName, _):
				var en = view.getEnum(fullName);
				if (en != null) {
					"(left, right) => " + DartComparisonPlan.enumOrdinal(en, "left", imports, view)
						+ ".compareTo(" + DartComparisonPlan.enumOrdinal(en, "right", imports, view) + ")";
				} else {
					"(left, right) => left.index.compareTo(right.index)";
				}
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				if (cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS) && DartComparisonPlan.schema(cls, view) != null) {
					DartComparisonPlan.comparatorForType(ty, imports, view, ctx);
				} else {
					"(left, right) => left.toString().compareTo(right.toString())";
				}
			case _:
				"(left, right) => left.toString().compareTo(right.toString())";
		};
	}

	function lowerStaticCall(fullName:String, fieldName:String, args:Array<IrExpr>, resTy:IrType):Null<String> {
		if (fullName == "Math") {
			imports.useDartMath();
			var a0 = args.length > 0 ? expr(args[0]) : "";
			var a1 = args.length > 1 ? expr(args[1]) : "";
			return switch (fieldName) {
				case "abs": "(" + a0 + ").abs()";
				case "sqrt": "math.sqrt(" + a0 + ")";
				case "floor": "(" + a0 + ").floor()";
				case "ceil": "(" + a0 + ").ceil()";
				case "round": "(" + a0 + ").round()";
				case "ffloor": "(" + a0 + ").floorToDouble()";
				case "fceil": "(" + a0 + ").ceilToDouble()";
				case "fround": "(" + a0 + ").roundToDouble()";
				case "min":
					var minCall = "math.min(" + a0 + ", " + a1 + ")";
					var minIsFloat = (switch (resTy) { case TFloat(_): true; case _: false; }) || (args.length >= 2 && (isFloatExpr(args[0]) || isFloatExpr(args[1])));
					minIsFloat ? (minCall + ".toDouble()") : minCall;
				case "max":
					var maxCall = "math.max(" + a0 + ", " + a1 + ")";
					var maxIsFloat = (switch (resTy) { case TFloat(_): true; case _: false; }) || (args.length >= 2 && (isFloatExpr(args[0]) || isFloatExpr(args[1])));
					maxIsFloat ? (maxCall + ".toDouble()") : maxCall;
				case "pow": "math.pow(" + a0 + ", " + a1 + ").toDouble()";
				case "sin": "math.sin(" + a0 + ")";
				case "cos": "math.cos(" + a0 + ")";
				case "tan": "math.tan(" + a0 + ")";
				case "asin": "math.asin(" + a0 + ")";
				case "acos": "math.acos(" + a0 + ")";
				case "atan": "math.atan(" + a0 + ")";
				case "atan2": "math.atan2(" + a0 + ", " + a1 + ")";
				case "exp": "math.exp(" + a0 + ")";
				case "log": "math.log(" + a0 + ")";
				case "isNaN": "(" + a0 + ").isNaN";
				case "isFinite": "(" + a0 + ").isFinite";
				case _: null;
			};
		}

		if (fullName == "Std") {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			return switch (fieldName) {
				case "string":
					args.length > 0 ? stringifyExpr(args[0]) : "''";
				case "int":
					(args.length > 0 && isFloatExpr(args[0])) ? ("(" + a0 + ").truncate()") : ("(" + a0 + ").toInt()");
				case "parseInt":
					"int.tryParse(" + a0 + ")";
				case "parseFloat":
					"(double.tryParse(" + a0 + ") ?? double.nan)";
				case "isOfType" if (args.length == 2):
					"(" + a0 + " is " + expr(args[1]) + ")";
				case _: null;
			};
		}

		if (fullName == "runtime.SortedTable" || fullName == "SortedTable") {
			imports.runtime("SortedTable");
			var rp = runtimePrefix();
			return switch (fieldName) {
				case "compareInts" if (args.length == 2):
					rp + "SortedTable.compareInts(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case "compareStrings" if (args.length == 2):
					rp + "SortedTable.compareStrings(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case "mapBuilder" if (args.length == 1):
					var tArgs = switch (resTy) {
						case TClass(_, ps) if (ps.length == 2): "<" + types.of(ps[0]) + ", " + types.of(ps[1]) + ">";
						case _:
							if (currentFuncRetTy != null) {
								switch (unwrapNullType(IrQueries.follow(currentFuncRetTy, view.symtab))) {
									case TClass(rc, rps) if ((rc == "runtime.SortedMapTable" || rc == "SortedMapTable" || rc == "std.SortedMap" || rc == "SortedMap") && rps.length == 2):
										"<" + types.of(rps[0]) + ", " + types.of(rps[1]) + ">";
									case _: "";
								}
							} else {
								"";
							}
					};
					rp + "SortedTable.mapBuilder" + tArgs + "(" + expr(args[0]) + ")";
				case "setBuilder" if (args.length == 1):
					var tArgs = switch (resTy) {
						case TClass(_, ps) if (ps.length == 1): "<" + types.of(ps[0]) + ">";
						case _: "";
					};
					rp + "SortedTable.setBuilder" + tArgs + "(" + expr(args[0]) + ")";
				case _: null;
			};
		}

		if ((fullName == "std.SortedMap" || fullName == "SortedMap") && fieldName == "builder" && args.length == 0) {
			imports.runtime("SortedTable");
			var rp = runtimePrefix();
			switch (resTy) {
				case TClass(_, ps) if (ps.length == 2):
					var cmp = safeKeyComparator(ps[0]);
					return rp + "SortedTable.mapBuilder<" + types.of(ps[0]) + ", " + types.of(ps[1]) + ">(" + cmp + ")";
				case _:
					return rp + "SortedTable.mapBuilder((left, right) => left.toString().compareTo(right.toString()))";
			}
		}

		if ((fullName == "std.SortedSet" || fullName == "SortedSet") && fieldName == "builder" && args.length == 0) {
			imports.runtime("SortedTable");
			var rp = runtimePrefix();
			switch (resTy) {
				case TClass(_, ps) if (ps.length == 1):
					var cmp = safeKeyComparator(ps[0]);
					return rp + "SortedTable.setBuilder<" + types.of(ps[0]) + ">(" + cmp + ")";
				case _:
					return rp + "SortedTable.setBuilder((left, right) => left.toString().compareTo(right.toString()))";
			}
		}

		if (fullName == "String") {
			if (fieldName == "fromCharCode" && args.length == 1) {
				return "String.fromCharCode(" + lowerForDest(args[0], Argument("String.fromCharCode"), false) + ")";
			}
			return null;
		}

		if (fullName == "StringTools") {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			var a1 = args.length > 1 ? expr(args[1]) : "";
			var a2 = args.length > 2 ? expr(args[2]) : "";
			return switch (fieldName) {
				case "startsWith": (args.length > 0 ? lowerForDest(args[0], Receiver("startsWith"), false) : a0) + ".startsWith(" + a1 + ")";
				case "endsWith": (args.length > 0 ? lowerForDest(args[0], Receiver("endsWith"), false) : a0) + ".endsWith(" + a1 + ")";
				case "contains": (args.length > 0 ? lowerForDest(args[0], Receiver("contains"), false) : a0) + ".contains(" + a1 + ")";
				case "trim": (args.length > 0 ? lowerForDest(args[0], Receiver("trim"), false) : a0) + ".trim()";
				case "ltrim": a0 + ".trimLeft()";
				case "rtrim": a0 + ".trimRight()";
				case "replace":
					var rTarget = (args.length > 0 && DartType.isNullableType(args[0].ty) && !StringTools.endsWith(a0, "!") && !isLocalFlowNonNull(args[0])) ? ("(" + a0 + ")!") : a0;
					rTarget + ".replaceAll(" + a1 + ", " + a2 + ")";
				case "lpad": a0 + ".padLeft(" + a2 + ", " + a1 + ")";
				case "rpad": a0 + ".padRight(" + a2 + ", " + a1 + ")";
				case "hex":
					var hexBase = "(" + a0 + ").toUnsigned(32).toRadixString(16).toUpperCase()";
					args.length > 1 ? hexBase + ".padLeft(" + a1 + ", '0')" : hexBase;
				case "isSpace" if (args.length == 2):
					"(() { final _s = " + a0 + "; final _i = " + a1 + "; if (_i < 0 || _i >= _s.length) return false; final _c = _s.codeUnitAt(_i); return (_c >= 9 && _c <= 13) || _c == 32; })()";
				case _: null;
			};
		}

		if (fullName == "std.Env") {
			imports.platformHost();
			return switch (fieldName) {
				case "get" if (args.length == 1): "platform_host.envGet(" + expr(args[0]) + ")";
				case "set" if (args.length == 2): "platform_host.envSet(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case "remove" if (args.length == 1): "platform_host.envRemove(" + expr(args[0]) + ")";
				case _: null;
			};
		}

		if ((fullName == "std.Process" || fullName == "Process") && fieldName == "args") {
			imports.platformHost();
			processArgsReferenced = true;
			return "platform_host.processArgs()";
		}

		if ((fullName == "std.Process" || fullName == "Process") && fieldName == "exit" && args.length == 1) {
			imports.platformHost();
			return "platform_host.processExit(" + expr(args[0]) + ")";
		}

		if ((fullName == "std.Console" || fullName == "Console") && (fieldName == "println" || fieldName == "log") && args.length == 1) {
			imports.platformHost();
			return "platform_host.consolePrintln(" + stringifyExpr(args[0]) + ")";
		}

		if (fullName == "std.UStringRT" || fullName == "UStringRT" || fullName == "std.UString" || fullName == "UString") {
			imports.runtime("uString");
			var rp = runtimePrefix();
			return switch (fieldName) {
				case "count" if (args.length == 1): rp + "uStringCount(" + expr(args[0]) + ")";
				case "at" if (args.length == 2): rp + "uStringAt(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case "slice" if (args.length == 2): rp + "uStringSlice(" + expr(args[0]) + ", " + expr(args[1]) + ", null)";
				case "slice" if (args.length == 3): rp + "uStringSlice(" + expr(args[0]) + ", " + expr(args[1]) + ", " + expr(args[2]) + ")";
				case "toCodePoints" if (args.length == 1): rp + "uStringToCodePoints(" + expr(args[0]) + ")";
				case "fromCodePoint" if (args.length == 1): rp + "uStringFromCodePoint(" + expr(args[0]) + ")";
				case "fromCodePoints" if (args.length == 1): rp + "uStringFromCodePoints(" + expr(args[0]) + ")";
				case _: null;
			};
		}

		if (fullName == "std.Fs" || fullName == "Fs") {
			imports.platformHost();
			var isRes = DartType.isStdResultType(resTy, view.symtab);
			return switch (fieldName) {
				case "exists" if (args.length == 1): "platform_host.fsExists(" + expr(args[0]) + ")";
				case "isDirectory" if (args.length == 1): "platform_host.fsIsDirectory(" + expr(args[0]) + ")";
				case "readDir" if (args.length == 1): "platform_host.fsReadDir(" + expr(args[0]) + ")";
				case "readText" if (args.length == 1): "platform_host.fsReadText(" + expr(args[0]) + ")";
				case "writeText" if (args.length == 2):
					var call = "platform_host.fsWriteText(" + expr(args[0]) + ", " + expr(args[1]) + ")";
					if (isRes) {
						imports.runtime("BoringResult");
						var rp = runtimePrefix();
						"(() { try { " + call + "; return " + rp + "BoringOk(null); } catch (e) { return " + rp + "BoringErr(e); } })()";
					} else {
						call;
					}
				case "createDirectory" if (args.length == 1):
					var call = "platform_host.fsCreateDirectory(" + expr(args[0]) + ")";
					if (isRes) {
						imports.runtime("BoringResult");
						var rp = runtimePrefix();
						"(() { try { " + call + "; return " + rp + "BoringOk(null); } catch (e) { return " + rp + "BoringErr(e); } })()";
					} else {
						call;
					}
				case "makeDirs" if (args.length == 1):
					var call = "platform_host.fsCreateDirectory(" + expr(args[0]) + ")";
					if (isRes) {
						imports.runtime("BoringResult");
						var rp = runtimePrefix();
						"(() { try { " + call + "; return " + rp + "BoringOk(null); } catch (e) { return " + rp + "BoringErr(e); } })()";
					} else {
						call;
					}
				case _: null;
			};
		}

		if ((fullName == "haxe.crypto.Sha256" || fullName == "Sha256") && fieldName == "make" && args.length == 1) {
			imports.runtime("boringSha256");
			return runtimePrefix() + "boringSha256(" + expr(args[0]) + ")";
		}

		if (fullName == "haxe.io.FPHelper") {
			imports.runtime("FPHelper");
			return switch (fieldName) {
				case "doubleToI64" if (args.length == 1): "runtime.doubleToI64(" + expr(args[0]) + ")";
				case "i64ToDouble" if (args.length == 2): "runtime.i64ToDouble(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case "floatToI32" if (args.length == 1): "runtime.floatToI32(" + expr(args[0]) + ")";
				case "i32ToFloat" if (args.length == 1): "runtime.i32ToFloat(" + expr(args[0]) + ")";
				case _: null;
			};
		}

		if (fullName == "haxe.io.Bytes") {
			imports.useTypedData();
			return switch (fieldName) {
				case "alloc" if (args.length == 1): "Uint8List(" + expr(args[0]) + ")";
				case "ofString" if (args.length == 1):
					imports.useConvert();
					"Uint8List.fromList(utf8.encode(" + expr(args[0]) + "))";
				case _: null;
			};
		}

		if (fullName == "haxe.Log" && fieldName == "trace" && args.length >= 1) {
			return "print(" + stringifyExpr(args[0]) + ")";
		}

		if (fullName == "Type") {
			return switch (fieldName) {
				case "enumConstructor" if (args.length == 1):
					var ed = resolveEnumDecl(args[0].ty);
					if (ed != null && PolicyQueries.isParameterlessEnum(ed)) {
						expr(args[0]) + ".label";
					} else {
						expr(args[0]) + ".runtimeType.toString()";
					}
				case "allEnums" if (args.length == 1):
					expr(args[0]) + ".values";
				case "createEnum" if (args.length >= 2):
					var enumRef = expr(args[0]);
					var ctorName = expr(args[1]);
					enumRef + ".values.firstWhere((e) => e.label == " + ctorName + ")";
				case _: null;
			};
		}

		if (fullName == "std.Test" || fullName == "Test") {
			return lowerTestCall(fieldName, args);
		}

		if (DartType.isStdResultEnum(fullName)) {
			var rp = DartType.stdResultParams(resTy, view.symtab);
			var retRp = (rp == null && currentFuncRetTy != null) ? DartType.stdResultParams(currentFuncRetTy, view.symtab) : null;
			var activeRp = rp != null ? rp : retRp;
			var typeArgs = activeRp != null ? "<" + types.of(activeRp.ok) + ", " + types.of(activeRp.err) + ">" : "";
			if (fieldName == "Ok" && args.length == 1) {
				var okExp:Null<IrType> = activeRp != null ? activeRp.ok : null;
				var coercedOk = okExp != null ? coerceStructToExpected(args[0], okExp) : null;
				var okArg = coercedOk != null ? coercedOk : lowerForDest(args[0], Argument("BoringOk"), okExp != null ? DartType.isNullableType(okExp) : true);
				return runtimePrefix() + "BoringOk" + typeArgs + "(" + okArg + ")";
			}
			if (fieldName == "Err" && args.length == 1) {
				var errExp:Null<IrType> = activeRp != null ? activeRp.err : null;
				var coercedErr = errExp != null ? coerceStructToExpected(args[0], errExp) : null;
				var errArg = coercedErr != null ? coercedErr : lowerForDest(args[0], Argument("BoringErr"), errExp != null ? DartType.isNullableType(errExp) : true);
				return runtimePrefix() + "BoringErr" + typeArgs + "(" + errArg + ")";
			}
		}

		return null;
	}

	function lowerInstanceCall(target:IrExpr, fieldName:String, args:Array<IrExpr>, resTy:IrType):Null<String> {
		var recv = lowerForDest(target, Receiver(fieldName), false);

		if (isStringExpr(target)) {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			var a1 = args.length > 1 ? expr(args[1]) : "";
			return switch (fieldName) {
				case "charAt": recv + "[" + a0 + "]";
				case "charCodeAt": recv + ".codeUnitAt(" + a0 + ")";
				case "indexOf":
					var idxArg = args.length > 0 ? lowerForDest(args[0], Argument("indexOf"), false) : a0;
					args.length > 1 ? recv + ".indexOf(" + idxArg + ", " + a1 + ")" : recv + ".indexOf(" + idxArg + ")";
				case "lastIndexOf":
					args.length > 1 ? recv + ".lastIndexOf(" + a0 + ", " + a1 + ")" : recv + ".lastIndexOf(" + a0 + ")";
				case "split": recv + ".split(" + a0 + ")";
				case "substr":
					imports.runtime("stringSubstr");
					args.length > 1 ? runtimePrefix() + "stringSubstr(" + recv + ", " + a0 + ", " + a1 + ")" : runtimePrefix() + "stringSubstr(" + recv + ", " + a0 + ")";
				case "substring":
					imports.runtime("stringSubstring");
					args.length > 1 ? runtimePrefix() + "stringSubstring(" + recv + ", " + a0 + ", " + a1 + ")" : runtimePrefix() + "stringSubstring(" + recv + ", " + a0 + ")";
				case "toLowerCase": recv + ".toLowerCase()";
				case "toUpperCase": recv + ".toUpperCase()";
				case "toString": recv;
				case _: null;
			};
		}

		if (isStringBufExpr(target)) {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			return switch (fieldName) {
				case "add": recv + ".write(" + a0 + ")";
				case "addChar": recv + ".writeCharCode(" + a0 + ")";
				case "toString": recv + ".toString()";
				case _: null;
			};
		}

		if (fieldName == "get_message" && args.length == 0 && isExceptionExpr(target)) {
			return recv + ".message";
		}

		if (DartType.isListType(target.ty, view.symtab)) {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			var a1 = args.length > 1 ? expr(args[1]) : "";
			return switch (fieldName) {
				case "concat" if (args.length == 1): "[..." + recv + ", ..." + a0 + "]";
				case "splice" if (args.length == 2):
					"(() { final _a = "
						+ recv
						+ "; final _sz = _a.length"
						+ "; final _p0 = "
						+ a0
						+ "; final _l = "
						+ a1
						+ "; final _p = _p0 < 0 ? (_sz + _p0 < 0 ? 0 : _sz + _p0) : (_p0 > _sz ? _sz : _p0);"
						+ " final _c = (_l < 0 || _p0 > _sz) ? 0 : (_l < _sz - _p ? _l : _sz - _p);"
						+ " final _r = _a.sublist(_p, _p + _c); _a.removeRange(_p, _p + _c); return _r; })()";
				case "push":
					var pushArg = if (args.length > 0) {
						var unwrapped = switch (args[0].kind) {
							case EReturn(rv) if (rv != null): rv;
							case _: args[0];
						};
						var elemExp = arrayElementType(target.ty);
						var coercedPush = elemExp != null ? coerceStructToExpected(unwrapped, elemExp) : null;
						coercedPush != null ? coercedPush : lowerForDest(unwrapped, Argument("add"), elemExp != null ? DartType.isNullableType(elemExp) : true);
					} else {
						a0;
					};
					recv + ".add(" + pushArg + ")";
				case "pop" if (args.length == 0):
					"(() { final _a = " + recv + "; return _a.isEmpty ? null : _a.removeLast(); })()";
				case "shift" if (args.length == 0):
					"(() { final _a = " + recv + "; return _a.isEmpty ? null : _a.removeAt(0); })()";
				case "unshift":
					var elemExp = arrayElementType(target.ty);
					var uArg = (args.length > 0 && elemExp != null && !DartType.isNullableType(elemExp) && DartType.isNullableType(args[0].ty) && !StringTools.endsWith(a0, "!") && !isLocalFlowNonNull(args[0])) ? ("(" + a0 + ")!") : a0;
					recv + ".insert(0, " + uArg + ")";
				case "insert": recv + ".insert(" + a0 + ", " + a1 + ")";
				case "remove": recv + ".remove(" + a0 + ")";
				case "contains": recv + ".contains(" + a0 + ")";
				case "indexOf":
					var idxArg2 = args.length > 0 ? lowerForDest(args[0], Argument("indexOf"), false) : a0;
					recv + ".indexOf(" + idxArg2 + ")";
				case "join": recv + ".join(" + a0 + ")";
				case "reverse" if (args.length == 0):
					recv + ".setAll(0, " + recv + ".reversed.toList())";
				case "copy": recv + ".toList()";
				case "resize": recv + ".length = " + a0;
				case "slice":
					imports.runtime("listSlice");
					args.length > 1 ? runtimePrefix() + "listSlice(" + recv + ", " + a0 + ", " + a1 + ")" : runtimePrefix() + "listSlice(" + recv + ", " + a0 + ")";
				case _: null;
			};
		}

		if (isBytesExpr(target)) {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			var a1 = args.length > 1 ? expr(args[1]) : "";
			var a2 = args.length > 2 ? expr(args[2]) : "";
			var a3 = args.length > 3 ? expr(args[3]) : "";
			return switch (fieldName) {
				case "get": recv + "[" + a0 + "]";
				case "set": recv + "[" + a0 + "] = " + a1;
				case "sub": recv + ".sublist(" + a0 + ", " + a0 + " + " + a1 + ")";
				case "blit" if (args.length == 4):
					recv + ".setRange((" + a0 + ").toInt(), (" + a0 + " + " + a3 + ").toInt(), " + a1 + ", (" + a2 + ").toInt())";
				case "getString" if (args.length == 2):
					imports.useConvert();
					"utf8.decode(" + recv + ".sublist(" + a0 + ", " + a0 + " + " + a1 + "))";
				case "toString":
					imports.useConvert();
					"utf8.decode(" + recv + ")";
				case _: null;
			};
		}

		if (isBytesBufferExpr(target)) {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			return switch (fieldName) {
				case "addByte" if (args.length == 1): recv + ".add((" + a0 + ") & 0xff)";
				case "addBytes" if (args.length == 3):
					recv + ".addAll(" + a0 + ".sublist(" + expr(args[1]) + ", " + expr(args[1]) + " + " + expr(args[2]) + "))";
				case "add" if (args.length == 1): recv + ".addAll(" + a0 + ")";
				case "getBytes" if (args.length == 0):
					imports.useTypedData();
					"Uint8List.fromList(" + recv + ")";
				case _: null;
			};
		}

		if (isHashMapExpr(target)) {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			var a1 = args.length > 1 ? expr(args[1]) : "";
			return switch (fieldName) {
				case "exists" if (args.length == 1): recv + ".containsKey(" + a0 + ")";
				case "get" | "get_" if (args.length == 1): recv + "[" + a0 + "]";
				case "set" | "set_" if (args.length == 2): recv + "[" + a0 + "] = " + a1;
				case "remove" if (args.length == 1): "(" + recv + ".remove(" + a0 + ") != null)";
				case "keys" if (args.length == 0): recv + ".keys";
				case "clear" if (args.length == 0): recv + ".clear()";
				case _: null;
			};
		}

		return null;
	}

	function resolveCallDefaultArg(callee:IrExpr, argIndex:Int):Null<String> {
		var dap = DefaultArgPass.lastPass;
		if (dap == null) {
			return null;
		}
		var ownerName:Null<String> = null;
		var methodName:Null<String> = null;
		switch (callee.kind) {
			case EField(target, fieldName, true):
				methodName = fieldName;
				switch (target.kind) {
					case ETypeExpr(fn):
						ownerName = fn;
					case _:
						ownerName = switch (IrQueries.follow(unwrapNullType(target.ty), view.symtab)) {
							case TClass(fn, _): fn;
							case _: null;
						};
				}
			case EField(target, fieldName, false):
				methodName = fieldName;
				ownerName = switch (IrQueries.follow(unwrapNullType(target.ty), view.symtab)) {
					case TClass(fn, _): fn;
					case _: null;
				};
			case _:
		}
		if (ownerName == null || methodName == null) {
			return null;
		}
		var defaults = dap.findDefaults(ownerName, methodName);
		if (defaults == null || argIndex >= defaults.length || defaults[argIndex] == null) {
			return null;
		}
		return switch (defaults[argIndex]) {
			case DAVInt(n): Std.string(n);
			case DAVFloat(s): s;
			case DAVBool(b): b ? "true" : "false";
			case DAVString(s):
				var esc = StringTools.replace(s, "\\", "\\\\");
				esc = StringTools.replace(esc, "'", "\\'");
				esc = StringTools.replace(esc, "\n", "\\n");
				esc = StringTools.replace(esc, "\r", "\\r");
				esc = StringTools.replace(esc, "\t", "\\t");
				"'" + esc + "'";
			case DAVEnum(enumFullName, ctorName, _):
				var modName = types.moduleOf(enumFullName);
				var shortName = DartType.shortNameOf(enumFullName);
				var prefix = imports.type(modName, shortName);
				var head = prefix.length > 0 ? prefix + "." + shortName : shortName;
				head + "." + DartDecl.dartSafeName(DartDecl.lowerFirst(ctorName));
			case DAVNull: null;
		};
	}

	function lowerInt64Op(op:Int64Op):String {
		return switch (op) {
			case Make(high, low):
				"(((" + expr(high) + ").toSigned(32) << 32) | ((" + expr(low) + ").toUnsigned(32))).toSigned(64)";
			case OfInt(value):
				"(" + expr(value) + ").toSigned(64)";
			case GetHigh(value):
				isFpHelperInt64HalvesExpr(value) ? (expr(value) + ".high") : ("((" + expr(value) + " >> 32).toSigned(32))");
			case GetLow(value):
				isFpHelperInt64HalvesExpr(value) ? (expr(value) + ".low") : ("(" + expr(value) + ").toSigned(32)");
			case Complement(value):
				"(~(" + expr(value) + ")).toSigned(64)";
			case Add(l, r):
				"((" + expr(l) + ") + (" + expr(r) + ")).toSigned(64)";
			case Sub(l, r):
				"((" + expr(l) + ") - (" + expr(r) + ")).toSigned(64)";
			case Mul(l, r) | MulInt(l, r):
				"((" + expr(l) + ") * (" + expr(r) + ")).toSigned(64)";
			case And(l, r):
				"((" + expr(l) + ") & (" + expr(r) + ")).toSigned(64)";
			case Or(l, r):
				"((" + expr(l) + ") | (" + expr(r) + ")).toSigned(64)";
			case Xor(l, r):
				"((" + expr(l) + ") ^ (" + expr(r) + ")).toSigned(64)";
			case Shl(l, r):
				"((" + expr(l) + ") << ((" + expr(r) + ") & 63)).toSigned(64)";
			case Shr(l, r):
				"((" + expr(l) + ") >> ((" + expr(r) + ") & 63)).toSigned(64)";
			case Ushr(l, r):
				"((" + expr(l) + ") >>> ((" + expr(r) + ") & 63)).toSigned(64)";
			case Eq(l, r):
				"((" + expr(l) + ") == (" + expr(r) + "))";
			case Neq(l, r):
				"((" + expr(l) + ") != (" + expr(r) + "))";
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

	function lowerTestCall(fieldName:String, args:Array<IrExpr>):Null<String> {
		if (fieldName == "fail" && args.length == 1) {
			return "throw StateError(" + expr(args[0]) + ")";
		}
		if (fieldName == "isTrue" && args.length >= 1) {
			imports.runtimeTest("TestFailure");
			var msg = args.length > 1 ? expr(args[1]) : "'expected true'";
			return "if (!(" + expr(args[0]) + ")) { throw test_host.TestFailure(" + msg + "); }";
		}
		if (fieldName == "ok" && args.length >= 1) {
			imports.runtimeTest("TestFailure");
			var msg = args.length > 1 ? expr(args[1]) : "'assertion failed'";
			return "if (!(" + expr(args[0]) + ")) { throw test_host.TestFailure(" + msg + "); }";
		}
		if (fieldName == "equalsFloat" && args.length >= 3) {
			imports.runtimeTest("TestCore");
			var msg = args.length > 3 ? expr(args[3]) : "''";
			return "test_host.TestCore.equalsFloatTolerance(" + expr(args[0]) + ", " + expr(args[1]) + ", " + expr(args[2]) + ", " + msg + ")";
		}
		if (fieldName == "expectErr" && args.length >= 1) {
			imports.runtimeTest("expectErr");
			var msg = args.length > 1 ? expr(args[1]) : "''";
			return "test_host.expectErr(" + expr(args[0]) + ", " + msg + ")";
		}
		if (fieldName == "equals" && args.length >= 2) {
			imports.runtimeTest("TestFailure");
			return "if (" + operand(args[0], BONotEq, false) + " != " + operand(args[1], BONotEq, true) + ") { throw test_host.TestFailure('expected ' + (" + expr(args[0]) + ").toString() + ', got ' + (" + expr(args[1]) + ").toString()); }";
		}
		return null;
	}

	function lowerNew(classFullName:String, typeParams:Array<IrType>, args:Array<IrExpr>, resTy:IrType):String {
		if (classFullName == "std.SortedMap" || classFullName == "SortedMap") {
			imports.runtime("SortedTable");
			var rp = runtimePrefix();
			return switch (resTy) {
				case TClass(_, ps) if (ps.length == 2):
					var cmp = safeKeyComparator(ps[0]);
					rp + "SortedTable.mapBuilder<" + types.of(ps[0]) + ", " + types.of(ps[1]) + ">(" + cmp + ").build()";
				case _ if (typeParams.length == 2):
					var cmp = safeKeyComparator(typeParams[0]);
					rp + "SortedTable.mapBuilder<" + types.of(typeParams[0]) + ", " + types.of(typeParams[1]) + ">(" + cmp + ").build()";
				case _:
					rp + "SortedTable.mapBuilder((left, right) => left.toString().compareTo(right.toString())).build()";
			};
		}
		if (classFullName == "Array") {
			var resElem = arrayElementType(resTy);
			var elemTy:Null<IrType> = resElem != null ? resElem : (typeParams.length > 0 ? typeParams[0] : null);
			return types.emptyArrayLiteral(elemTy);
		}
		if (classFullName == "std.StringBuf" || classFullName == "StringBuf") {
			return "StringBuffer()";
		}
		if (classFullName == "haxe.io.BytesBuffer") {
			return "<int>[]";
		}
		if (classFullName == "std.HashMap" || classFullName == "HashMap") {
			if (typeParams.length == 2) {
				return "<" + types.of(typeParams[0]) + ", " + types.of(typeParams[1]) + ">{}";
			}
			return switch (IrQueries.follow(resTy, view.symtab)) {
				case TClass(_, params) if (params.length == 2):
					"<" + types.of(params[0]) + ", " + types.of(params[1]) + ">{}";
				case _:
					"{}";
			};
		}
		if (classFullName == "haxe.Exception") {
			var rp = runtimePrefix();
			var a0 = args.length > 0 ? expr(args[0]) : "''";
			return rp + "BoringException(" + a0 + ")";
		}
		if (classFullName == "EReg") {
			imports.runtime("EReg");
			var rp = runtimePrefix();
			var a0 = args.length > 0 ? expr(args[0]) : "''";
			var a1 = args.length > 1 ? expr(args[1]) : "''";
			return rp + "EReg(" + a0 + ", " + a1 + ")";
		}
		var modName = types.moduleOf(classFullName);
		var shortName = DartType.shortNameOf(classFullName);
		var prefix = imports.value(modName, shortName);
		var head = prefix.length > 0 ? prefix + "." + shortName : shortName;
		var ctorParams:Null<Array<{ty:IrType, isOptional:Bool}>> = null;
		var clsDecl = view.getClass(classFullName);
		if (clsDecl != null && clsDecl.ctor != null) {
			switch (clsDecl.ctor.kind) {
				case IFKMethod(fn):
					ctorParams = [];
					var ci = 0;
					while (ci < fn.args.length) {
						ctorParams.push({ty: fn.args[ci].ty, isOptional: DartType.isNullableType(fn.args[ci].ty)});
						ci = ci + 1;
					}
				case _:
			}
		}
		var aligned = ctorParams != null ? alignArgsToParams(args, ctorParams) : null;
		var renderedArgs:Array<String> = [];
		if (aligned != null && ctorParams != null) {
			var ai = 0;
			while (ai < aligned.length) {
				var matchedArg = aligned[ai];
				if (matchedArg == null) {
					renderedArgs.push("null");
				} else {
					var expArgTy = ai < ctorParams.length ? ctorParams[ai].ty : null;
					var coerced = expArgTy != null ? coerceStructToExpected(matchedArg, expArgTy) : null;
					if (coerced != null) {
						renderedArgs.push(coerced);
					} else {
						var argStr = lowerForDest(matchedArg, Argument(head), expArgTy != null ? DartType.isNullableType(expArgTy) : false);
						if (expArgTy != null) {
							if (isIntExpr(matchedArg) && DartType.isFloatType(unwrapNullType(expArgTy), view.symtab)) {
								argStr = intToFloatText(argStr);
							}
							argStr = wrapAbstractIfNeeded(argStr, matchedArg.ty, expArgTy);
						}
						renderedArgs.push(argStr);
					}
				}
				ai = ai + 1;
			}
			return head + "(" + renderedArgs.join(", ") + ")";
		}
		var i = 0;
		while (i < args.length) {
			var expArgTy = (ctorParams != null && i < ctorParams.length) ? ctorParams[i].ty : null;
			var coerced = expArgTy != null ? coerceStructToExpected(args[i], expArgTy) : null;
			if (coerced != null) {
				renderedArgs.push(coerced);
			} else {
				var argStr = lowerForDest(args[i], Argument(head), expArgTy != null ? DartType.isNullableType(expArgTy) : false);
				if (expArgTy != null) {
					if (isIntExpr(args[i]) && DartType.isFloatType(unwrapNullType(expArgTy), view.symtab)) {
						argStr = intToFloatText(argStr);
					}
					argStr = wrapAbstractIfNeeded(argStr, args[i].ty, expArgTy);
					if (!DartType.isNullableType(expArgTy) && DartType.isNullableType(args[i].ty) && argStr != "null" && !StringTools.endsWith(argStr, "!") && !isLocalFlowNonNull(args[i])) {
						argStr = "(" + argStr + ")!";
					}
				}
				renderedArgs.push(argStr);
			}
			i = i + 1;
		}
		return head + "(" + renderedArgs.join(", ") + ")";
	}

	function blockReturnsNull(e:IrExpr):Bool {
		return switch (e.kind) {
			case EReturn(v): v != null && switch (v.kind) { case EConst(ICNull): true; case _: false; };
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (blockReturnsNull(stmts[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EIf(_, t, el): blockReturnsNull(t) || (el != null && blockReturnsNull(el));
			case ESwitch(_, cases, def, _):
				var i = 0;
				while (i < cases.length) {
					if (blockReturnsNull(cases[i].body)) {
						return true;
					}
					i = i + 1;
				}
				def != null && blockReturnsNull(def);
			case EMeta(_, inner): blockReturnsNull(inner);
			case _: false;
		};
	}

	function resolveEnumDeclByName(fullName:String):Null<IrEnumDecl> {
		return view.getEnum(fullName);
	}

	function resolveClassMethodArgTys(classFullName:String, methodName:String, isStatic:Bool):Null<Array<IrType>> {
		var ps = resolveClassMethodParams(classFullName, methodName, isStatic);
		if (ps == null) {
			return null;
		}
		var out:Array<IrType> = [];
		var i = 0;
		while (i < ps.length) {
			out.push(ps[i].ty);
			i = i + 1;
		}
		return out;
	}

	function resolveClassMethodParams(classFullName:String, methodName:String, isStatic:Bool):Null<Array<{ty:IrType, isOptional:Bool}>> {
		var cls = view.getClass(classFullName);
		if (cls == null) {
			return null;
		}
		var list = isStatic ? cls.statics : cls.fields;
		var i = 0;
		while (i < list.length) {
			if (list[i].name == methodName) {
				return switch (list[i].kind) {
					case IFKMethod(fn):
						var out:Array<{ty:IrType, isOptional:Bool}> = [];
						var ai = 0;
						while (ai < fn.args.length) {
							out.push({ty: fn.args[ai].ty, isOptional: DartType.isNullableType(fn.args[ai].ty)});
							ai = ai + 1;
						}
						out;
					case _: null;
				};
			}
			i = i + 1;
		}
		return null;
	}

	function valueTypeCtorWrapType(stmts:Array<IrExpr>, blockTy:IrType):Null<String> {
		if (stmts.length < 2) {
			return null;
		}
		var innerTy = unwrapNullType(IrQueries.follow(blockTy, view.symtab));
		switch (innerTy) {
			case TAbstract(fullName, _, underlying):
				if (fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray"
					|| fullName == "UInt" || fullName == "Int" || fullName == "Float" || fullName == "Bool"
					|| fullName == "String" || fullName == "Dynamic" || fullName == "Any") {
					return null;
				}
				var firstVarId = -1;
				var si = 0;
				while (si < stmts.length - 1) {
					switch (stmts[si].kind) {
						case EVar(v, null) if (v.name == "this" || v.name == "this_"):
							firstVarId = v.id;
							break;
						case _:
					}
					si = si + 1;
				}
				if (firstVarId < 0) {
					return null;
				}
				var last = stmts[stmts.length - 1];
				var returnsThis = switch (last.kind) {
					case ELocal(lv): lv.id == firstVarId;
					case EReturn(rv) if (rv != null):
						switch (rv.kind) {
							case ELocal(lv): lv.id == firstVarId;
							case _: false;
						}
					case _: false;
				};
				if (!returnsThis) {
					return null;
				}
				var absStr = types.of(innerTy);
				var undStr = types.of(underlying);
				if (absStr.length > 0 && absStr != "Object?" && absStr != undStr) {
					return absStr;
				}
			case _:
		}
		return null;
	}

	function isArgCompatibleWithParam(arg:IrExpr, paramTy:IrType):Bool {
		var pTyEarly = unwrapNullType(IrQueries.follow(paramTy, view.symtab));
		switch (arg.kind) {
			case EConst(ICNull):
				return true;
			case EArrayDecl(elems) if (elems.length > 0):
				var pElemTy = arrayElementType(pTyEarly);
				if (pElemTy != null) {
					return isArgCompatibleWithParam(elems[0], pElemTy);
				}
			case ENew(clsName, _, _):
				switch (pTyEarly) {
					case TClass(pn, _) | TInterface(pn, _):
						return pn == clsName || pn == "Dynamic" || pn == "Any" || isClassSubtypeOf(clsName, pn);
					case TParam(_) | TError:
						return true;
					case _:
						var pStrEarly = types.of(pTyEarly);
						return pStrEarly == "Object?" || pStrEarly == "Object" || pStrEarly == "dynamic";
				}
			case EField(recv, _):
				switch (recv.kind) {
					case ETypeExpr(recvName):
						var ed = view.getEnum(recvName);
						if (ed != null) {
							var eStr = types.of(IrType.TEnum(ed.fullName, []));
							var pStrEarly = types.of(pTyEarly);
							return pStrEarly == "Object?" || pStrEarly == "Object" || pStrEarly == "dynamic" || eStr == pStrEarly;
						}
					case _:
				}
			case _:
		}
		var aTy = unwrapNullType(IrQueries.follow(arg.ty, view.symtab));
		var pTy = unwrapNullType(IrQueries.follow(paramTy, view.symtab));
		switch (aTy) {
			case TError | TParam(_): return true;
			case _:
		}
		switch (pTy) {
			case TError | TParam(_): return true;
			case _:
		}
		var aStr = types.of(aTy);
		var pStr = types.of(pTy);
		if (aStr == pStr || pStr == "Object?" || pStr == "Object" || pStr == "dynamic" || aStr == "Never" || aStr == "Null") {
			return true;
		}
		if (isIntExpr(arg) && DartType.isFloatType(pTy, view.symtab)) {
			return true;
		}
		switch (pTy) {
			case TAbstract(_, _, underlying):
				if (types.of(unwrapNullType(underlying)) == aStr) {
					return true;
				}
			case _:
		}
		switch (aTy) {
			case TClass(aCls, aParams):
				switch (pTy) {
					case TClass(pCls, pParams) | TInterface(pCls, pParams):
						if (aCls == pCls) {
							return aStr == pStr || aParams.length == 0 || pParams.length == 0;
						}
						if (isClassSubtypeOf(aCls, pCls)) {
							return true;
						}
					case _:
				}
			case _:
		}
		return false;
	}

	function isClassSubtypeOf(subFullName:String, superFullName:String):Bool {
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
		// Simple forward DP: match args[ai] to params[pi] or skip optional params[pi] with null.
		var n = args.length;
		var m = params.length;
		var INF = 1000000;
		// cost[ai][pi] = min skips to align args[ai..] into params[pi..]
		var cost:Array<Array<Int>> = [];
		var take:Array<Array<Bool>> = [];
		var r = 0;
		while (r <= n) {
			var crow:Array<Int> = [];
			var trow:Array<Bool> = [];
			var c = 0;
			while (c <= m) {
				crow.push(INF);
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
				var best = INF;
				var bestTake = false;
				// Option 1: match args[ai] to params[pi]
				if (isArgCompatibleWithParam(args[ai], params[pi].ty) && cost[ai + 1][pi + 1] < INF) {
					var matchCost = cost[ai + 1][pi + 1];
					if (matchCost < best) {
						best = matchCost;
						bestTake = true;
					}
				}
				// Option 2: skip params[pi] if optional or nullable
				if ((params[pi].isOptional || DartType.isNullableType(params[pi].ty)) && cost[ai][pi + 1] < INF) {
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
		if (cost[0][0] >= INF) {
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

	function lowerFunction(func:IrFunc):String {
		var savedFlow = copyIntBool(flowPromotedNonNull);
		var savedVoid = currentFuncReturnsVoid;
		var savedNullable = currentFuncReturnsNullable;
		var savedRetTy = currentFuncRetTy;
		var savedHoist = hoistLines;
		var savedHoistDepth = hoistDepth;
		hoistLines = null;
		hoistDepth = 0;
		currentFuncReturnsVoid = isVoidType(func.retTy);
		currentFuncReturnsNullable = DartType.isNullableType(func.retTy);
		currentFuncRetTy = func.retTy;

		var argParts:Array<String> = [];
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			argParts.push(types.of(a.ty) + " " + localName(a));
			i = i + 1;
		}
		var bodyLines:Array<String> = [];
		if (func.body != null) {
			emitStmt(func.body, bodyLines, 1, !currentFuncReturnsVoid);
		}

		restoreIntBool(flowPromotedNonNull, savedFlow);
		currentFuncReturnsVoid = savedVoid;
		currentFuncReturnsNullable = savedNullable;
		currentFuncRetTy = savedRetTy;
		hoistLines = savedHoist;
		hoistDepth = savedHoistDepth;
		return "(" + argParts.join(", ") + ") {\n" + bodyLines.join("\n") + "\n}";
	}

	function isDartNullableExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICNull): true;
			case EIf(_, t, el): isDartNullableExpr(t) || (el != null && isDartNullableExpr(el));
			case EMeta(_, inner): isDartNullableExpr(inner);
			case _: DartType.isNullableType(e.ty);
		};
	}

	function lowerObjectDecl(fields:Array<IrObjectField>, resTy:IrType):String {
		var typeText = types.of(resTy);
		var expFields = resolveAnonFields(resTy);
		var parts:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var ef = expFields != null ? findAnonField(expFields, f.name) : null;
			var fVal = expr(f.expr);
			if (ef != null && types.of(unwrapNullType(ef.ty)) == "double" && isIntExpr(f.expr)) {
				fVal = intToFloatText(fVal);
			} else if (ef != null && isDartNullableExpr(f.expr) && !DartType.isNullableType(ef.ty) && !StringTools.endsWith(fVal, "!") && !isLocalFlowNonNull(f.expr)) {
				fVal = "(" + fVal + ")!";
			}
			parts.push(DartDecl.dartSafeName(f.name) + ": " + fVal);
			i = i + 1;
		}
		return typeText + "(" + parts.join(", ") + ")";
	}

	function isBuiltinAbstractName(fullName:String):Bool {
		return fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray" || fullName == "UInt" || fullName == "Int" || fullName == "Float" || fullName == "Bool" || fullName == "String" || fullName == "Dynamic" || fullName == "Any";
	}

	function abstractRepresentationField(fullName:String):String {
		if (representationLookup != null) {
			var registered = representationLookup(fullName);
			if (registered != null && registered.length > 0 && registered != "value") {
				return registered;
			}
		}
		var abs = view.getAbstract(fullName);
		var implCls:Null<IrClassDecl> = null;
		if (abs != null && abs.implFullName != null && abs.implFullName.length > 0) {
			implCls = view.getClass(abs.implFullName);
		}
		if (implCls == null && abs != null) {
			var modDecls = view.getModuleDecls(types.moduleOf(fullName));
			var di = 0;
			while (di < modDecls.length) {
				switch (modDecls[di]) {
					case IDClass(cls) if (cls.fullName == abs.implFullName || cls.name == abs.name + "_Impl_"):
						implCls = cls;
						break;
					case _:
				}
				di = di + 1;
			}
		}
		if (implCls == null) {
			implCls = view.getClass(fullName + "_Impl_");
		}
		if (implCls != null) {
			return DartDecl.valueTypeRepresentationFieldFromImpl(implCls);
		}
		return "value";
	}

	function unwrapAbstractIfNeeded(exprText:String, actualTy:IrType, expectedTy:IrType):String {
		if (exprText == "null") {
			return exprText;
		}
		var actInner = unwrapNullType(IrQueries.follow(actualTy, view.symtab));
		var expInner = unwrapNullType(IrQueries.follow(expectedTy, view.symtab));
		switch (actInner) {
			case TAbstract(fullName, _, underlying):
				if (isBuiltinAbstractName(fullName)) {
					return exprText;
				}
				var actStr = types.of(actInner);
				var expStr = types.of(expInner);
				var undStr = types.of(unwrapNullType(underlying));
				if (expStr != actStr && undStr == expStr && expStr.length > 0 && expStr != "Object?") {
					var rep = abstractRepresentationField(fullName);
					return "(" + exprText + ")." + rep;
				}
			case _:
		}
		return exprText;
	}

	function qualifyBareEnumCtor(candidate:IrExpr, peerTy:IrType):Null<String> {
		var ctorName:Null<String> = switch (candidate.kind) {
			case ETypeExpr(n) if (n.indexOf(".") < 0): n;
			case _: null;
		};
		if (ctorName == null) {
			return null;
		}
		var ed = resolveEnumDecl(peerTy);
		if (ed == null) {
			return null;
		}
		var ctors = PolicyQueries.sortedEnumCtors(ed);
		var ci = 0;
		while (ci < ctors.length) {
			if (ctors[ci].name == ctorName && ctors[ci].args.length == 0) {
				var modName = types.moduleOf(ed.fullName);
				var shortName = DartType.shortNameOf(ed.fullName);
				var prefix = imports.value(modName, shortName);
				var enumHead = prefix.length > 0 ? prefix + "." + shortName : shortName;
				var lowered = ctorName.length > 0 ? ctorName.charAt(0).toLowerCase() + ctorName.substr(1) : ctorName;
				return enumHead + "." + DartDecl.dartSafeName(lowered);
			}
			ci = ci + 1;
		}
		return null;
	}

	function wrapAbstractIfNeeded(exprText:String, actualTy:IrType, expectedTy:IrType):String {
		if (exprText == "null") {
			return exprText;
		}
		var expInner = unwrapNullType(IrQueries.follow(expectedTy, view.symtab));
		switch (expInner) {
			case TAbstract(fullName, _, underlying):
				if (isBuiltinAbstractName(fullName)) {
					return exprText;
				}
				var actInner = unwrapNullType(IrQueries.follow(actualTy, view.symtab));
				var expStr = types.of(expInner);
				var actStr = types.of(actInner);
				var undStr = types.of(underlying);
				if (expStr != actStr && undStr == actStr && expStr.length > 0 && expStr != "Object?") {
					return expStr + "(" + exprText + ")";
				}
			case _:
		}
		return unwrapAbstractIfNeeded(exprText, actualTy, expectedTy);
	}

	function isLocalFlowNonNull(e:IrExpr):Bool {
		return switch (e.kind) {
			case ELocal(v): getIntBool(flowPromotedNonNull, v.id);
			case EMeta(_, inner): isLocalFlowNonNull(inner);
			case _: false;
		};
	}

	function unwrapArrayCompLoop(e:IrExpr):Null<{prefix:Array<IrExpr>, loop:IrExpr}> {
		return switch (e.kind) {
			case ERangeFor(_, _, _, _) | EWhile(_, _, _):
				{prefix: [], loop: e};
			case EBlock(stmts) if (stmts.length > 0):
				var last = stmts[stmts.length - 1];
				switch (last.kind) {
					case ERangeFor(_, _, _, _) | EWhile(_, _, _):
						var pre:Array<IrExpr> = [];
						var i = 0;
						while (i < stmts.length - 1) {
							pre.push(stmts[i]);
							i = i + 1;
						}
						{prefix: pre, loop: last};
					case _: null;
				}
			case EMeta(_, inner):
				unwrapArrayCompLoop(inner);
			case _: null;
		};
	}

	function emitCompBody(body:IrExpr, listVar:String, lines:Array<String>, depth:Int, elemExpTy:Null<IrType>):Void {
		var pad = indent(depth);
		switch (body.kind) {
			case EBlock(stmts) if (stmts.length > 0):
				var i = 0;
				while (i < stmts.length - 1) {
					emitStmt(stmts[i], lines, depth, false);
					i = i + 1;
				}
				emitCompBody(stmts[stmts.length - 1], listVar, lines, depth, elemExpTy);
			case EIf(cond, thenB, elseB):
				lines.push(pad + "if (" + expr(cond) + ") {");
				emitCompBody(thenB, listVar, lines, depth + 1, elemExpTy);
				if (elseB != null) {
					lines.push(pad + "} else {");
					emitCompBody(elseB, listVar, lines, depth + 1, elemExpTy);
				}
				lines.push(pad + "}");
			case EMeta(_, inner):
				emitCompBody(inner, listVar, lines, depth, elemExpTy);
			case _:
				var savedHoist = hoistLines;
				var savedDepth = hoistDepth;
				var localHoist:Array<String> = [];
				hoistLines = localHoist;
				hoistDepth = depth;
				var coerced = elemExpTy != null ? coerceStructToExpected(body, elemExpTy) : null;
				var valText = coerced != null ? coerced : expr(body);
				if (elemExpTy != null && isIntExpr(body) && DartType.isFloatType(unwrapNullType(elemExpTy), view.symtab)) {
					valText = intToFloatText(valText);
				}
				hoistLines = savedHoist;
				hoistDepth = savedDepth;
				var hi = 0;
				while (hi < localHoist.length) {
					lines.push(localHoist[hi]);
					hi = hi + 1;
				}
				lines.push(pad + listVar + ".add(" + valText + ");");
		}
	}

	function tryLowerArrayComprehension(elem:IrExpr, elemExpTy:Null<IrType>):Null<String> {
		var info = unwrapArrayCompLoop(elem);
		if (info == null) {
			return null;
		}
		var listVar = freshTemp("_comp");
		var emptyLit = types.emptyArrayLiteral(elemExpTy);
		var savedHoist = hoistLines;
		var savedDepth = hoistDepth;
		hoistLines = null;
		hoistDepth = 0;
		var lines:Array<String> = ["(() {"];
		lines.push("  final " + listVar + " = " + emptyLit + ";");
		var pi = 0;
		while (pi < info.prefix.length) {
			emitStmt(info.prefix[pi], lines, 1, false);
			pi = pi + 1;
		}
		switch (info.loop.kind) {
			case ERangeFor(iterVar, startE, endE, body):
				var itName = localName(iterVar);
				lines.push("  for (var " + itName + " = " + expr(startE) + "; " + itName + " < " + expr(endE) + "; " + itName + "++) {");
				emitCompBody(body, listVar, lines, 2, elemExpTy);
				lines.push("  }");
			case EWhile(cond, body, _):
				lines.push("  while (" + expr(cond) + ") {");
				emitCompBody(body, listVar, lines, 2, elemExpTy);
				lines.push("  }");
			case _:
				hoistLines = savedHoist;
				hoistDepth = savedDepth;
				return null;
		}
		lines.push("  return " + listVar + ";");
		lines.push("})()");
		var rpErr = "return " + runtimePrefix() + "BoringErr";
		var li = 0;
		while (li < lines.length) {
			var ln = lines[li];
			var rIdx = ln.indexOf(rpErr);
			if (rIdx >= 0) {
				var pad = ln.substr(0, rIdx);
				var exprPart = StringTools.trim(ln.substr(rIdx + "return ".length));
				if (StringTools.endsWith(exprPart, ";")) {
					exprPart = exprPart.substr(0, exprPart.length - 1);
				}
				lines[li] = pad + "throw StateError((" + exprPart + ").toString());";
			}
			li = li + 1;
		}
		hoistLines = savedHoist;
		hoistDepth = savedDepth;
		return lines.join("\n");
	}

	function unwrapNullType(t:IrType):IrType {
		return switch (t) {
			case TNull(inner): unwrapNullType(inner);
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				unwrapNullType(params[0]);
			case TTypeRef(target): unwrapNullType(target);
			case _: t;
		};
	}

	function resolveAnonFields(t:IrType):Null<Array<bir.IrTypes.IrAnonField>> {
		return switch (IrQueries.follow(unwrapNullType(t), view.symtab)) {
			case TAnon(_, fields): fields;
			case _: null;
		};
	}

	function findAnonField(fields:Array<bir.IrTypes.IrAnonField>, name:String):Null<bir.IrTypes.IrAnonField> {
		var i = 0;
		while (i < fields.length) {
			if (fields[i].name == name) {
				return fields[i];
			}
			i = i + 1;
		}
		return null;
	}

	function sameAnonFieldNames(a:Array<bir.IrTypes.IrAnonField>, b:Array<bir.IrTypes.IrAnonField>):Bool {
		if (a.length != b.length) {
			return false;
		}
		var i = 0;
		while (i < a.length) {
			if (findAnonField(b, a[i].name) == null) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function isAnonFieldSuperset(actual:Array<bir.IrTypes.IrAnonField>, expected:Array<bir.IrTypes.IrAnonField>):Bool {
		var i = 0;
		while (i < expected.length) {
			if (findAnonField(actual, expected[i].name) == null) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function coerceStructToExpected(e:IrExpr, expectedTy:IrType):Null<String> {
		switch (e.kind) {
			case EConst(ICNull):
				return null;
			case _:
		}
		var expInner = unwrapNullType(expectedTy);
		if (isEmptyArrayLiteral(e) && DartType.isListType(expInner, view.symtab)) {
			return types.emptyArrayLiteral(arrayElementType(expInner));
		}
		if (DartType.isListType(expInner, view.symtab)) {
			switch (e.kind) {
				case EIf(cond, thenB, elseB) if (elseB != null):
					var tc = coerceStructToExpected(thenB, expectedTy);
					var ec = coerceStructToExpected(elseB, expectedTy);
					if (tc != null || ec != null) {
						return "(" + expr(cond) + " ? " + (tc != null ? tc : expr(thenB)) + " : " + (ec != null ? ec : expr(elseB)) + ")";
					}
				case _:
			}
		}
		var expFields = resolveAnonFields(expInner);
		if (expFields == null) {
			return null;
		}
		switch (e.kind) {
			case EIf(cond, thenB, elseB) if (elseB != null):
				var tc = coerceStructToExpected(thenB, expectedTy);
				var ec = coerceStructToExpected(elseB, expectedTy);
				if (tc != null || ec != null) {
					return "(" + expr(cond) + " ? " + (tc != null ? tc : expr(thenB)) + " : " + (ec != null ? ec : expr(elseB)) + ")";
				}
			case _:
		}
		switch (e.kind) {
			case EObjectDecl(_, objFields):
				var actFields = resolveAnonFields(e.ty);
				if (actFields != null && DartDecl.structureSignature(expFields) == DartDecl.structureSignature(actFields)) {
					return null;
				}
				if (objFields.length != expFields.length) {
					return null;
				}
				var oi = 0;
				while (oi < objFields.length) {
					if (findAnonField(expFields, objFields[oi].name) == null) {
						return null;
					}
					oi = oi + 1;
				}
				var targetText = types.of(expInner);
				var parts:Array<String> = [];
				var i = 0;
				while (i < objFields.length) {
					var f = objFields[i];
					var ef = findAnonField(expFields, f.name);
					var fc = ef != null ? coerceStructToExpected(f.expr, ef.ty) : null;
					var fVal = fc != null ? fc : expr(f.expr);
					if (ef != null && isDartNullableExpr(f.expr) && !DartType.isNullableType(ef.ty) && !StringTools.endsWith(fVal, "!") && !isLocalFlowNonNull(f.expr)) {
						fVal = "(" + fVal + ")!";
					}
					parts.push(DartDecl.dartSafeName(f.name) + ": " + fVal);
					i = i + 1;
				}
				return targetText + "(" + parts.join(", ") + ")";
			case _:
				var actFields = resolveAnonFields(e.ty);
				if (actFields == null || !isAnonFieldSuperset(actFields, expFields)) {
					return null;
				}
				if (DartDecl.structureSignature(expFields) == DartDecl.structureSignature(actFields)) {
					return null;
				}
				var targetText = types.of(expInner);
				var srcText = expr(e);
				var tmp = freshTemp("_st");
				var parts:Array<String> = [];
				var i = 0;
				while (i < expFields.length) {
					var ef = expFields[i];
					var af = findAnonField(actFields, ef.name);
					var safeName = DartDecl.dartSafeName(ef.name);
					var fExpr = tmp + "." + safeName;
					if (af != null && DartType.isNullableType(af.ty) && !DartType.isNullableType(ef.ty)) {
						fExpr = fExpr + "!";
					} else if (af != null && DartType.isListType(af.ty, view.symtab) && DartType.isListType(ef.ty, view.symtab)) {
						var afElem = arrayElementType(af.ty);
						var efElem = arrayElementType(ef.ty);
						if (afElem != null && efElem != null && types.of(afElem) != types.of(efElem)) {
							fExpr = fExpr + ".cast<" + types.of(efElem) + ">()";
						}
					}
					parts.push(safeName + ": " + fExpr);
					i = i + 1;
				}
				var constructed = targetText + "(" + parts.join(", ") + ")";
				if (DartType.isNullableType(e.ty) && DartType.isNullableType(expectedTy)) {
					return "(() { final " + tmp + " = " + srcText + "; return " + tmp + " == null ? null : " + constructed + "; })()";
				}
				return "(() { final " + tmp + " = " + srcText + "; return " + constructed + "; })()";
		}
	}

	function lowerCast(inner:IrExpr, targetTy:IrType, castKind:CastKind):String {
		var innerText = expr(inner);
		var targetText = types.of(targetTy);
		if (targetText == "double" && isIntExpr(inner)) {
			return intToFloatText(innerText);
		}
		if (targetText == "int" && isFloatExpr(inner)) {
			return "(" + innerText + ").truncate()";
		}
		return switch (castKind) {
			case CKDowncast:
				"(" + innerText + " as " + targetText + ")";
			case CKArrayBoundary:
				innerText;
			case CKNumericConvert:
				innerText;
			case CKTransparent:
				innerText;
		};
	}

	function isFlattenedStaticsClass(clsDecl:IrClassDecl):Bool {
		if (shouldKeepStaticsClass(clsDecl)) {
			return false;
		}
		if (clsDecl.ctor != null) {
			return false;
		}
		var i = 0;
		while (i < clsDecl.fields.length) {
			if (!clsDecl.fields[i].isStatic) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function resolveStaticMemberName(clsDecl:Null<IrClassDecl>, fieldName:String):String {
		if (clsDecl != null) {
			var si = 0;
			while (si < clsDecl.statics.length) {
				if (clsDecl.statics[si].name == fieldName) {
					return DartDecl.dartMemberName(clsDecl.statics[si]);
				}
				si = si + 1;
			}
		}
		return DartDecl.dartSafeName(fieldName);
	}

	function resolveInstanceMemberName(targetTy:Null<IrType>, fieldName:String):String {
		if (targetTy != null) {
			var followed = IrQueries.follow(targetTy, view.symtab);
			var clsName = switch (followed) {
				case TClass(fullName, _): fullName;
				case TInterface(fullName, _): fullName;
				case _: null;
			};
			var guard = 0;
			while (clsName != null && guard < 16) {
				var clsDecl = view.getClass(clsName);
				if (clsDecl == null) {
					break;
				}
				var fi = 0;
				while (fi < clsDecl.fields.length) {
					if (clsDecl.fields[fi].name == fieldName) {
						return IrTypeUtil.hasFlag(clsDecl.metaFlags, DeclMetaFlags.INTERFACE)
							? DartDecl.dartInterfaceMemberName(clsDecl.fields[fi])
							: DartDecl.dartMemberName(clsDecl.fields[fi]);
					}
					fi = fi + 1;
				}
				clsName = clsDecl.superClass != null ? switch (IrQueries.follow(clsDecl.superClass, view.symtab)) {
					case TClass(fn, _): fn;
					case _: null;
				} : null;
				guard = guard + 1;
			}
		}
		return DartDecl.dartSafeName(fieldName);
	}

	function lowerEnumParameter(inner:IrExpr, enumFullName:String, ctorName:String, paramIndex:Int):String {
		var innerText = expr(inner);
		var si = switchScrutinees.length - 1;
		while (si >= 0) {
			if (switchScrutinees[si].exprText == innerText) {
				innerText = switchScrutinees[si].varName;
				break;
			}
			si = si - 1;
		}
		if (DartType.isStdResultEnum(enumFullName)) {
			var rp = runtimePrefix();
			var clsName = ctorName == "Ok" ? (rp + "BoringOk") : (rp + "BoringErr");
			var fieldName = ctorName == "Ok" ? "value" : "error";
			var typeArgs = switch (IrQueries.follow(inner.ty, view.symtab)) {
				case TEnum(_, params) if (params.length == 2):
					"<" + types.of(params[0]) + ", " + types.of(params[1]) + ">";
				case _:
					"";
			};
			return "(" + innerText + " as " + clsName + typeArgs + ")." + fieldName;
		}
		var en = view.getEnum(enumFullName);
		var fieldName = "arg" + Std.string(paramIndex);
		if (en != null) {
			var ci = 0;
			while (ci < en.ctors.length) {
				if (en.ctors[ci].name == ctorName && paramIndex < en.ctors[ci].args.length) {
					fieldName = en.ctors[ci].args[paramIndex].name;
					break;
				}
				ci = ci + 1;
			}
			var clsName = DartDecl.constructClassName(en.name, ctorName);
			var prefix = imports.type(types.moduleOf(en.fullName), en.name);
			var head = prefix.length > 0 ? prefix + "." + clsName : clsName;
			var typeArgs = switch (IrQueries.follow(inner.ty, view.symtab)) {
				case TEnum(_, params) if (params.length > 0):
					var rendered:Array<String> = [];
					var pi = 0;
					while (pi < params.length) {
						rendered.push(types.of(params[pi]));
						pi = pi + 1;
					}
					"<" + rendered.join(", ") + ">";
				case _:
					"";
			};
			return "(" + innerText + " as " + head + typeArgs + ")." + fieldName;
		}
		return innerText + "." + fieldName;
	}

	// ------------------------------------------------------------------
	// Null safety & coercion
	// ------------------------------------------------------------------

	function lowerForDest(e:IrExpr, role:DestinationRole, admitsAbsence:Bool):String {
		var text = expr(e);
		var presence = classifyPresence(e);
		var dest:Destination = {
			type: e.ty,
			role: role,
			admitsAbsence: admitsAbsence,
			errorSlot: null
		};
		var lowered:Lowered = {
			text: text,
			storage: null,
			presence: presence,
			errorDomain: null,
			unit: null,
			origin: null,
			span: e.span
		};
		return coerce.coerce(lowered, dest);
	}

	function isDartNullableCall(e:IrExpr):Bool {
		return switch (e.kind) {
			case ECall(callee, _):
				switch (callee.kind) {
					case EField(_, "get" | "get_", _): true;
					case EField(t, "parseInt", true):
						switch (t.kind) {
							case ETypeExpr(n) if (n == "Std"): true;
							case _: false;
						}
					case ETypeExpr(n) if (n == "Std.parseInt"): true;
					case _: false;
				}
			case EMeta(_, inner):
				isDartNullableCall(inner);
			case _:
				false;
		};
	}

	function classifyPresence(e:IrExpr):Presence {
		switch (e.kind) {
			case EConst(ICNull):
				return NullLiteral;
			case ELocal(v):
				if (getIntBool(flowPromotedNonNull, v.id)) {
					return Present;
				}
				if (hasInt(maybeAbsentLocalIds, v.id)) {
					return MaybeAbsent;
				}
				return DartType.isNullableType(v.ty) ? MaybeAbsent : Present;
			case EMeta(_, inner):
				return classifyPresence(inner);
			case _:
				if (isDartNullableCall(e)) {
					return MaybeAbsent;
				}
				return DartType.isNullableType(e.ty) ? MaybeAbsent : Present;
		}
	}

	function nullGuardLocal(e:IrExpr):Null<IrVar> {
		return switch (e.kind) {
			case EBinOp(BOEq | BONotEq, l, r):
				switch (r.kind) {
					case EConst(ICNull):
						switch (l.kind) {
							case ELocal(v): v;
							case _: null;
						}
					case _:
						switch (l.kind) {
							case EConst(ICNull):
								switch (r.kind) {
									case ELocal(v): v;
									case _: null;
								}
							case _: null;
						}
				}
			case _: null;
		};
	}

	function isNotNullGuard(e:IrExpr):Bool {
		return switch (e.kind) {
			case EBinOp(BONotEq, _, _): true;
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// String interpolation & helpers
	// ------------------------------------------------------------------

	function templateLiteral(lhs:IrExpr, rhs:IrExpr):String {
		var parts:Array<IrExpr> = [];
		PolicyQueries.flattenAdd(lhs, parts);
		PolicyQueries.flattenAdd(rhs, parts);
		var b = new StringBuf();
		b.add('"');
		var i = 0;
		while (i < parts.length) {
			var p = parts[i];
			switch (p.kind) {
				case EConst(ICString(s)):
					b.add(escapeInterpolation(s));
				case ELocal(v) if (isStringExpr(p)):
					var n = localName(v);
					b.add("${" + n + "}");
				case _:
					b.add("${" + stringifyExpr(p) + "}");
			}
			i = i + 1;
		}
		b.add('"');
		return b.toString();
	}

	function stringifyExpr(e:IrExpr):String {
		if (isStringExpr(e)) {
			return expr(e);
		}
		if (isFloatExpr(e)) {
			return runtimePrefix() + "formatFloat(" + expr(e) + ")";
		}
		return "(" + expr(e) + ").toString()";
	}

	public static function escapeDartString(s:String):String {
		var b = new StringBuf();
		var i = 0;
		while (i < s.length) {
			switch (s.charCodeAt(i)) {
				case 39: b.add("\\'");
				case 92: b.add("\\\\");
				case 36: b.add("\\$");
				case 10: b.add("\\n");
				case 13: b.add("\\r");
				case 9: b.add("\\t");
				case c:
					if (c != null) {
						b.addChar(c);
					}
			}
			i = i + 1;
		}
		return b.toString();
	}

	public static function escapeInterpolation(s:String):String {
		var b = new StringBuf();
		var i = 0;
		while (i < s.length) {
			switch (s.charCodeAt(i)) {
				case 34: b.add('\\"');
				case 92: b.add("\\\\");
				case 36: b.add("\\$");
				case 10: b.add("\\n");
				case 13: b.add("\\r");
				case 9: b.add("\\t");
				case c:
					if (c != null) {
						b.addChar(c);
					}
			}
			i = i + 1;
		}
		return b.toString();
	}

	// ------------------------------------------------------------------
	// Operator precedence
	// ------------------------------------------------------------------

	static function isComparisonOp(op:IrBinOp):Bool {
		return switch (op) {
			case BOEq | BONotEq | BOLt | BOLtEq | BOGt | BOGtEq: true;
			case _: false;
		};
	}

	function operand(e:IrExpr, parent:IrBinOp, isRight:Bool):String {
		var text = expr(e);
		return switch (e.kind) {
			case EBinOp(childOp, _, _):
				var pTier = binOpPrecedence(parent);
				var cTier = binOpPrecedence(childOp);
				if (cTier < pTier || (isComparisonOp(parent) && isComparisonOp(childOp)) || (cTier == pTier && isRight && !isAssociative(parent))) {
					"(" + text + ")";
				} else {
					text;
				}
			case _: text;
		};
	}

	static function opSymbol(op:IrBinOp):String {
		return switch (op) {
			case BOAdd: "+";
			case BOSub: "-";
			case BOMul: "*";
			case BODiv: "/";
			case BOMod: "%";
			case BOAssign: "=";
			case BOEq: "==";
			case BONotEq: "!=";
			case BOLt: "<";
			case BOLtEq: "<=";
			case BOGt: ">";
			case BOGtEq: ">=";
			case BOAnd: "&";
			case BOOr: "|";
			case BOXor: "^";
			case BOBoolAnd: "&&";
			case BOBoolOr: "||";
			case BOShl: "<<";
			case BOShr: ">>";
			case BOUShr: ">>>";
			case BOAssignOp(inner): opSymbol(inner) + "=";
			case BOInterval: "..";
			case BOArrow: "=>";
		};
	}

	static function binOpPrecedence(op:IrBinOp):Int {
		return switch (op) {
			case BOMul | BODiv | BOMod: 10;
			case BOAdd | BOSub: 9;
			case BOShl | BOShr | BOUShr: 8;
			case BOAnd: 7;
			case BOXor: 6;
			case BOOr: 5;
			case BOLt | BOLtEq | BOGt | BOGtEq | BOEq | BONotEq: 4;
			case BOBoolAnd: 3;
			case BOBoolOr: 2;
			case _: 1;
		};
	}

	static function isAssociative(op:IrBinOp):Bool {
		return switch (op) {
			case BOAdd | BOMul | BOAnd | BOOr | BOXor | BOBoolAnd | BOBoolOr: true;
			case _: false;
		};
	}

	static function needsUnaryParens(e:IrExpr):Bool {
		return switch (e.kind) {
			case EBinOp(_, _, _): true;
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Mutation scan & type predicates
	// ------------------------------------------------------------------

	function collectMutatedLocals(e:IrExpr):Void {
		switch (e.kind) {
			case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
				switch (lhs.kind) {
					case ELocal(v): addInt(mutatedIds, v.id);
					case _:
				}
				collectMutatedLocals(lhs);
				collectMutatedLocals(rhs);
			case EUnOp(UOIncrement | UODecrement, _, op):
				switch (op.kind) {
					case ELocal(v): addInt(mutatedIds, v.id);
					case _:
				}
				collectMutatedLocals(op);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					collectMutatedLocals(stmts[i]);
					i = i + 1;
				}
			case EIf(c, t, el):
				collectMutatedLocals(c);
				collectMutatedLocals(t);
				if (el != null) {
					collectMutatedLocals(el);
				}
			case ERangeFor(_, s, en, b):
				collectMutatedLocals(s);
				collectMutatedLocals(en);
				collectMutatedLocals(b);
			case EWhile(c, b, _):
				collectMutatedLocals(c);
				collectMutatedLocals(b);
			case ESwitch(subj, cases, def, _):
				collectMutatedLocals(subj);
				var i = 0;
				while (i < cases.length) {
					collectMutatedLocals(cases[i].body);
					i = i + 1;
				}
				if (def != null) {
					collectMutatedLocals(def);
				}
			case ETry(b, catches):
				collectMutatedLocals(b);
				var i = 0;
				while (i < catches.length) {
					collectMutatedLocals(catches[i].body);
					i = i + 1;
				}
			case EVar(_, init):
				if (init != null) {
					collectMutatedLocals(init);
				}
			case EBinOp(_, l, r):
				collectMutatedLocals(l);
				collectMutatedLocals(r);
			case EUnOp(_, _, op):
				collectMutatedLocals(op);
			case ECall(c, args):
				collectMutatedLocals(c);
				var i = 0;
				while (i < args.length) {
					collectMutatedLocals(args[i]);
					i = i + 1;
				}
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					collectMutatedLocals(args[i]);
					i = i + 1;
				}
			case EReturn(v):
				if (v != null) {
					collectMutatedLocals(v);
				}
			case EThrow(v):
				collectMutatedLocals(v);
			case EArray(arr, idx):
				collectMutatedLocals(arr);
				collectMutatedLocals(idx);
			case EField(target, _, _):
				collectMutatedLocals(target);
			case EArrayDecl(elems):
				var i = 0;
				while (i < elems.length) {
					collectMutatedLocals(elems[i]);
					i = i + 1;
				}
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectMutatedLocals(fields[i].expr);
					i = i + 1;
				}
			case EFunction(fn):
				if (fn.body != null) {
					collectMutatedLocals(fn.body);
				}
			case EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				collectMutatedLocals(inner);
			case ECast(inner, _, _) | EMeta(_, inner):
				collectMutatedLocals(inner);
			case _:
		}
	}

	function isVoidType(t:Null<IrType>):Bool {
		if (t == null) {
			return true;
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TVoid: true;
			case TAbstract(name, _, _): name == "Void" || name == "StdTypes.Void";
			case _: false;
		};
	}

	function isStringType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TString: true;
			case TClass(name, _): name == "String";
			case _: false;
		};
	}

	function isStringExpr(e:IrExpr):Bool {
		return isStringType(e.ty);
	}

	function isFloatExpr(e:IrExpr):Bool {
		return DartType.isFloatType(e.ty, view.symtab);
	}

	function isIntExpr(e:IrExpr):Bool {
		return DartType.isIntType(e.ty, view.symtab);
	}

	function isInt64Expr(e:IrExpr):Bool {
		return switch (IrQueries.follow(e.ty, view.symtab)) {
			case TAbstract(name, _, _): name == "haxe.Int64";
			case _: false;
		};
	}

	function isStringBufExpr(e:IrExpr):Bool {
		return switch (IrQueries.follow(e.ty, view.symtab)) {
			case TClass(fullName, _): fullName == "std.StringBuf" || fullName == "StringBuf";
			case _: false;
		};
	}

	function isExceptionExpr(e:IrExpr):Bool {
		return switch (IrQueries.follow(e.ty, view.symtab)) {
			case TClass(fullName, _): fullName == "haxe.Exception";
			case _: false;
		};
	}

	function isBytesExpr(e:IrExpr):Bool {
		return switch (IrQueries.follow(e.ty, view.symtab)) {
			case TClass(name, _): name == "haxe.io.Bytes";
			case TTypedef(_, name, _, _): name == "haxe.io.Bytes";
			case _: false;
		};
	}

	function isBytesBufferExpr(e:IrExpr):Bool {
		return switch (IrQueries.follow(e.ty, view.symtab)) {
			case TClass(name, _): name == "haxe.io.BytesBuffer";
			case TTypedef(_, name, _, _): name == "haxe.io.BytesBuffer";
			case _: false;
		};
	}

	function isHashMapExpr(e:IrExpr):Bool {
		return switch (IrQueries.follow(unwrapNullType(e.ty), view.symtab)) {
			case TClass(name, _):
				name == "std.HashMap" || name == "HashMap" || name == "Map" || name == "haxe.ds.Map" || name == "haxe.ds.IntMap" || name == "haxe.ds.StringMap";
			case TAbstract(name, _, _):
				name == "std.HashMap" || name == "HashMap" || name == "Map" || name == "haxe.ds.Map" || name == "haxe.ds.IntMap" || name == "haxe.ds.StringMap";
			case _: false;
		};
	}

	function isEmptyArrayLiteral(e:IrExpr):Bool {
		return switch (e.kind) {
			case EArrayDecl(elems): elems.length == 0;
			case EMeta(_, inner): isEmptyArrayLiteral(inner);
			case _: false;
		};
	}

	function arrayElementType(t:Null<IrType>):Null<IrType> {
		if (t == null) {
			return null;
		}
		switch (t) {
			case TAbstract("std.ReadOnlyArray" | "ReadOnlyArray", params, _) if (params.length == 1):
				return params[0];
			case TNull(inner):
				return arrayElementType(inner);
			case _:
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TClass("Array" | "std.ReadOnlyArray" | "ReadOnlyArray", params) if (params.length == 1): params[0];
			case TAbstract("std.ReadOnlyArray" | "ReadOnlyArray", params, _) if (params.length == 1): params[0];
			case TNull(inner): arrayElementType(inner);
			case _: null;
		};
	}

	function resolveEnumDecl(t:Null<IrType>):Null<IrEnumDecl> {
		if (t == null) {
			return null;
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TEnum(fullName, _): view.getEnum(fullName);
			case TNull(inner): resolveEnumDecl(inner);
			case _: null;
		};
	}

	function isResultOkCall(e:IrExpr):Bool {
		return switch (e.kind) {
			case ECall(callee, _):
				switch (callee.kind) {
					case EField(target, "Ok", true):
						switch (target.kind) {
							case ETypeExpr(fullName): DartType.isStdResultEnum(fullName);
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
	}

	function isResultErrCall(e:IrExpr):Bool {
		return switch (e.kind) {
			case ECall(callee, _):
				switch (callee.kind) {
					case EField(target, "Err", true):
						switch (target.kind) {
							case ETypeExpr(fullName): DartType.isStdResultEnum(fullName);
							case _: false;
						}
					case ETypeExpr(fullName):
						fullName == "std.Result.Err" || fullName == "std.Result.Result.Err";
					case _: false;
				}
			case _: false;
		};
	}

	function isFpHelperInt64HalvesExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case ELocal(v): hasInt(fpInt64HalvesIds, v.id);
			case ECall(callee, _):
				switch (callee.kind) {
					case EField(_, "doubleToI64", _): true;
					case _: false;
				}
			case _: false;
		};
	}

	function shouldKeepStaticsClass(cls:IrClassDecl):Bool {
		return keepStaticsClassFn != null && keepStaticsClassFn(cls);
	}

	function runtimePrefix():String {
		var p = imports.runtimePrefix();
		return p.length > 0 ? p + "." : "";
	}

	function freshTemp(prefix:String):String {
		tempCounter = tempCounter + 1;
		return prefix + Std.string(tempCounter);
	}

	function indent(depth:Int):String {
		var b = new StringBuf();
		var i = 0;
		while (i < depth) {
			b.add("  ");
			i = i + 1;
		}
		return b.toString();
	}

	public static function dartSafeLocalName(name:String):String {
		if (dartKeywords.indexOf(name) >= 0) {
			return name + "_";
		}
		return name;
	}

	// ------------------------------------------------------------------
	// Array-backed lookup helpers (zero hash-map dependencies)
	// ------------------------------------------------------------------

	static function getIntString(arr:Array<DartIntStringEntry>, id:Int):Null<String> {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].id == id) {
				return arr[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	static function setIntString(arr:Array<DartIntStringEntry>, id:Int, value:String):Void {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].id == id) {
				arr[i].value = value;
				return;
			}
			i = i + 1;
		}
		arr.push({id: id, value: value});
	}

	static function clearIntString(arr:Array<DartIntStringEntry>):Void {
		while (arr.length > 0) {
			arr.pop();
		}
	}

	static function getStringInt(arr:Array<DartStringIntEntry>, key:String):Int {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].key == key) {
				return arr[i].value;
			}
			i = i + 1;
		}
		return 0;
	}

	static function setStringInt(arr:Array<DartStringIntEntry>, key:String, value:Int):Void {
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

	static function clearStringInt(arr:Array<DartStringIntEntry>):Void {
		while (arr.length > 0) {
			arr.pop();
		}
	}

	static function getIntBool(arr:Array<DartIntBoolEntry>, id:Int):Bool {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].id == id) {
				return arr[i].value;
			}
			i = i + 1;
		}
		return false;
	}

	static function setIntBool(arr:Array<DartIntBoolEntry>, id:Int, value:Bool):Void {
		var i = 0;
		while (i < arr.length) {
			if (arr[i].id == id) {
				arr[i].value = value;
				return;
			}
			i = i + 1;
		}
		arr.push({id: id, value: value});
	}

	static function clearIntBool(arr:Array<DartIntBoolEntry>):Void {
		while (arr.length > 0) {
			arr.pop();
		}
	}

	static function copyIntBool(arr:Array<DartIntBoolEntry>):Array<DartIntBoolEntry> {
		var out:Array<DartIntBoolEntry> = [];
		var i = 0;
		while (i < arr.length) {
			out.push({id: arr[i].id, value: arr[i].value});
			i = i + 1;
		}
		return out;
	}

	static function restoreIntBool(dst:Array<DartIntBoolEntry>, src:Array<DartIntBoolEntry>):Void {
		clearIntBool(dst);
		var i = 0;
		while (i < src.length) {
			dst.push({id: src[i].id, value: src[i].value});
			i = i + 1;
		}
	}

	static function hasInt(arr:Array<Int>, id:Int):Bool {
		return arr.indexOf(id) >= 0;
	}

	static function addInt(arr:Array<Int>, id:Int):Void {
		if (arr.indexOf(id) < 0) {
			arr.push(id);
		}
	}

	static function clearIntArray(arr:Array<Int>):Void {
		while (arr.length > 0) {
			arr.pop();
		}
	}

	static function restoreIntArray(dst:Array<Int>, src:Array<Int>):Void {
		clearIntArray(dst);
		var i = 0;
		while (i < src.length) {
			dst.push(src[i]);
			i = i + 1;
		}
	}
}

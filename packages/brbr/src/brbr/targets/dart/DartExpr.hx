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

	final localAliases:Array<DartIntStringEntry>;
	final scopedLocalNames:Array<DartIntStringEntry>;
	final scopedNameCounts:Array<DartStringIntEntry>;
	final usedNames:Array<String>;
	final topLevelNames:Array<String>;
	final flowPromotedNonNull:Array<DartIntBoolEntry>;
	final mutatedIds:Array<Int>;
	final fpInt64HalvesIds:Array<Int>;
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

		this.localAliases = [];
		this.scopedLocalNames = [];
		this.scopedNameCounts = [];
		this.usedNames = [];
		this.topLevelNames = [];
		this.flowPromotedNonNull = [];
		this.mutatedIds = [];
		this.fpInt64HalvesIds = [];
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
					setIntString(scopedLocalNames, iterVar.id, claimScopedName(dartSafeLocalName(iterVar.name)));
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
		return lines;
	}

	public function valueTypeFunctionBody(cls:IrClassDecl, f:IrField, func:IrFunc, fieldName:String):Array<String> {
		var savedRecvId = valueTypeReceiverId;
		var savedRecvName = valueTypeReceiverName;
		if (func.args.length > 0 && !f.isStatic) {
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
										var rhsText = expr(rhs);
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

	function emitStmt(e:IrExpr, lines:Array<String>, depth:Int, isReturn:Bool, ?assignTarget:String):Void {
		var pad = indent(depth);
		switch (e.kind) {
			case EMeta(_, inner):
				emitStmt(inner, lines, depth, isReturn, assignTarget);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					var last = i == stmts.length - 1;
					emitStmt(stmts[i], lines, depth, isReturn && last, last ? assignTarget : null);
					i = i + 1;
				}
			case EVar(v, init):
				var name = localName(v);
				var kw = (!v.isMutable && !hasInt(mutatedIds, v.id)) ? "final " : "var ";
				var explicitType = "";
				if (init == null) {
					explicitType = types.of(v.ty) + " ";
					kw = "";
					lines.push(pad + explicitType + name + ";");
				} else if (isEmptyArrayLiteral(init)) {
					var elemTy = arrayElementType(v.ty);
					lines.push(pad + kw + name + " = " + types.emptyArrayLiteral(elemTy) + ";");
				} else if (switch (init.kind) {
					case EArrayDecl(elems) if (elems.length > 0 && elems.length == 1 && switch (elems[0].kind) { case EConst(ICNull): true; case _: false; }): true;
					case _: false;
				}) {
					var elemTy = arrayElementType(v.ty);
					lines.push(pad + kw + name + " = <" + (elemTy != null ? types.of(elemTy) : "Object?") + ">[null];");
				} else if (isSwitchExpr(init)) {
					lines.push(pad + types.of(v.ty) + " " + name + ";");
					emitStmt(init, lines, depth, false, name);
				} else if (isSelfReferencingFuncInit(v.id, init)) {
					var rhs = lowerForDest(init, Assignment(name), DartType.isNullableType(v.ty));
					lines.push(pad + "late " + types.of(v.ty) + " " + name + ";");
					lines.push(pad + name + " = " + rhs + ";");
				} else {
					var coercedInit = coerceStructToExpected(init, v.ty);
					var rhs = coercedInit != null ? coercedInit : lowerForDest(init, Assignment(name), DartType.isNullableType(v.ty));
					if (isFpHelperInt64HalvesExpr(init)) {
						addInt(fpInt64HalvesIds, v.id);
					}
					if (!DartType.isNullableType(v.ty) && currentFuncReturnsNullable && blockReturnsNull(init)) {
						lines.push(pad + kw + name + " = " + rhs + ";");
						lines.push(pad + "if (" + name + " == null) {");
						lines.push(pad + "  return null;");
						lines.push(pad + "}");
					} else if (DartType.isNullableType(v.ty) && !DartType.isNullableType(init.ty)) {
						lines.push(pad + types.of(v.ty) + " " + name + " = " + rhs + ";");
					} else if (kw == "var " && (DartType.isStdResultType(v.ty, view.symtab) || resolveEnumDecl(v.ty) != null)) {
						lines.push(pad + types.of(v.ty) + " " + name + " = " + rhs + ";");
					} else {
						lines.push(pad + kw + name + " = " + rhs + ";");
					}
				}
				if (isReturn) {
					lines.push(pad + "return " + name + ";");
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
					lines.push(pad + "while (" + expr(cond) + ") {");
					emitStmt(body, lines, depth + 1, false);
					lines.push(pad + "}");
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
				} else if (currentResultOk != null && isResultOkCall(val)) {
					switch (val.kind) {
						case ECall(_, args) if (args.length == 1):
							lines.push(pad + "return " + expr(args[0]) + ";");
						case _:
							lines.push(pad + "return " + expr(val) + ";");
					}
				} else if (currentResultErr != null && isResultErrCall(val)) {
					switch (val.kind) {
						case ECall(_, args) if (args.length == 1):
							var rp = runtimePrefix();
							var fn = currentFieldName;
							lines.push(pad + "throw " + rp + "BoringThrownErr(" + expr(args[0]) + ", '" + escapeDartString(currentModule + "." + (fn != null ? fn : "")) + "');");
						case _:
							lines.push(pad + "return " + expr(val) + ";");
					}
				} else if (currentFuncReturnsVoid) {
					lines.push(pad + expr(val) + ";");
					lines.push(pad + "return;");
				} else {
					var coerced = currentFuncRetTy != null ? coerceStructToExpected(val, currentFuncRetTy) : null;
					var fn = currentFieldName;
					var rText = coerced != null ? coerced : lowerForDest(val, Return(fn != null ? fn : ""), currentFuncReturnsNullable);
					lines.push(pad + "return " + rText + ";");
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
				if (isReturn) {
					if (currentResultOk != null && isResultOkCall(e)) {
						switch (e.kind) {
							case ECall(_, args) if (args.length == 1):
								lines.push(pad + "return " + expr(args[0]) + ";");
								return;
							case _:
						}
					} else if (currentResultErr != null && isResultErrCall(e)) {
						switch (e.kind) {
							case ECall(_, args) if (args.length == 1):
								var rp = runtimePrefix();
								var fn = currentFieldName;
								lines.push(pad + "throw " + rp + "BoringThrownErr(" + expr(args[0]) + ", '" + escapeDartString(currentModule + "." + (fn != null ? fn : "")) + "');");
								return;
							case _:
						}
					}
					var coerced = currentFuncRetTy != null ? coerceStructToExpected(e, currentFuncRetTy) : null;
					var fn = currentFieldName;
					var valText = coerced != null ? coerced : lowerForDest(e, Return(fn != null ? fn : ""), currentFuncReturnsNullable);
					lines.push(pad + "return " + valText + ";");
				} else if (assignTarget != null) {
					lines.push(pad + assignTarget + " = " + expr(e) + ";");
				} else {
					var stmtText = expr(e);
					if (stmtText.length > 0) {
						lines.push(pad + stmtText + ";");
					}
				}
		}
	}

	function emitIfStmt(cond:IrExpr, thenB:IrExpr, elseB:Null<IrExpr>, lines:Array<String>, depth:Int, isReturn:Bool, ?assignTarget:String):Void {
		var pad = indent(depth);
		var condText = expr(cond);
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
					lines.push(pad + "} else if (" + expr(eCond) + ") {");
					emitStmt(eThen, lines, depth + 1, isReturn, assignTarget);
					if (eElse != null) {
						lines.push(pad + "} else {");
						emitStmt(eElse, lines, depth + 1, isReturn, assignTarget);
					}
					lines.push(pad + "}");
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
			var subjText = expr(effSubjExpr);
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
				emitStmt(c.body, lines, depth + 2, isReturn, assignTarget);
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
				emitStmt(c.body, lines, depth + 2, isReturn, assignTarget);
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
				tText + "[" + expr(index) + "]";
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
				} else {
					var iifeLines:Array<String> = [];
					var i = 0;
					while (i < stmts.length) {
						emitStmt(stmts[i], iifeLines, 1, i == stmts.length - 1 && !isVoidType(e.ty));
						i = i + 1;
					}
					"(() {\n" + iifeLines.join("\n") + "\n})()";
				}
			case EIf(cond, thenB, elseB):
				if (elseB != null) {
					var tc = coerceStructToExpected(thenB, e.ty);
					var ec = coerceStructToExpected(elseB, e.ty);
					"(" + expr(cond) + " ? " + (tc != null ? tc : expr(thenB)) + " : " + (ec != null ? ec : expr(elseB)) + ")";
				} else {
					"(() { if (" + expr(cond) + ") { " + expr(thenB) + "; } })()";
				}
			case EArrayDecl(elements):
				if (elements.length == 0) {
					types.emptyArrayLiteral(arrayElementType(e.ty));
				} else {
					var elemExpTy = arrayElementType(e.ty);
					var parts:Array<String> = [];
					var i = 0;
					while (i < elements.length) {
						var ec = elemExpTy != null ? coerceStructToExpected(elements[i], elemExpTy) : null;
						parts.push(ec != null ? ec : expr(elements[i]));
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
						var ed = resolveEnumDecl(inner.ty);
						var prop = (ed != null && !PolicyQueries.isParameterlessEnum(ed)) ? ".enumIndex" : ".index";
						expr(inner) + prop;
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
			case ESwitch(_, _, _, _) | ETry(_, _):
				var tmpLines:Array<String> = [];
				emitStmt(e, tmpLines, 1, !isVoidType(e.ty));
				"(() {\n" + tmpLines.join("\n") + "\n})()";
		};
	}

	function lowerConst(c:IrConst, ty:IrType):String {
		return switch (c) {
			case ICInt(value):
				Std.string(value);
			case ICFloat(raw):
				if (raw.indexOf(".") < 0 && raw.indexOf("e") < 0 && raw.indexOf("E") < 0) {
					raw + ".0";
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
			case "haxe.io.Bytes":
				imports.useTypedData();
				return "Uint8List";
			case _:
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
				var lText = expr(lhs);
				var rText = lowerForDest(rhs, Assignment(lText), DartType.isNullableType(lhs.ty));
				if (isIntExpr(rhs) && isFloatExpr(lhs)) {
					rText = intToFloatText(rText);
				}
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
					operand(lhs, op, false) + " " + opSymbol(op) + " " + operand(rhs, op, true);
				}
			case BOEq | BONotEq:
				operand(lhs, op, false) + " " + opSymbol(op) + " " + operand(rhs, op, true);
			case BOBoolOr:
				var savedFlow = copyIntBool(flowPromotedNonNull);
				var orL = operand(lhs, op, false);
				var leftFlow = copyIntBool(flowPromotedNonNull);
				var orGuard = nullGuardLocal(lhs);
				if (orGuard != null && !isNotNullGuard(lhs)) {
					setIntBool(flowPromotedNonNull, orGuard.id, true);
				}
				var orR = operand(rhs, op, true);
				restoreIntBool(flowPromotedNonNull, leftFlow.length > 0 ? leftFlow : savedFlow);
				orL + " || " + orR;
			case BOBoolAnd:
				var savedFlow = copyIntBool(flowPromotedNonNull);
				var andL = operand(lhs, op, false);
				var andGuard = nullGuardLocal(lhs);
				if (andGuard != null && isNotNullGuard(lhs)) {
					setIntBool(flowPromotedNonNull, andGuard.id, true);
				}
				var andR = operand(rhs, op, true);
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
			case UONeg: "-" + (needsUnaryParens(operandExpr) ? "(" + inner + ")" : inner);
			case UONegBits: "~" + (needsUnaryParens(operandExpr) ? "(" + inner + ")" : inner);
			case UOSpread: "..." + inner;
		};
	}

	function lowerField(target:IrExpr, fieldName:String, isStatic:Bool, resTy:IrType):String {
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
							return eHead + "." + DartDecl.lowerFirst(fieldName);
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
			return head + "." + DartDecl.lowerFirst(fieldName);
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
					case _:
				}
			case EField(target, fieldName, false):
				var instSpecial = lowerInstanceCall(target, fieldName, args, resTy);
				if (instSpecial != null) {
					return instSpecial;
				}
			case _:
		}

		var calleeText = expr(callee);
		var calleeArgTys:Null<Array<IrType>> = switch (IrQueries.follow(callee.ty, view.symtab)) {
			case TFn(fnArgs, _):
				var ts:Array<IrType> = [];
				var fi = 0;
				while (fi < fnArgs.length) {
					ts.push(fnArgs[fi].ty);
					fi = fi + 1;
				}
				ts;
			case _: null;
		};
		if (calleeArgTys == null) {
			calleeArgTys = switch (callee.kind) {
				case EField(target, fieldName, true):
					switch (target.kind) {
						case ETypeExpr(enumFullName):
							var ed = resolveEnumDeclByName(enumFullName);
							if (ed != null) {
								var ctors = PolicyQueries.sortedEnumCtors(ed);
								var found:Null<Array<IrType>> = null;
								var ci = 0;
								while (ci < ctors.length) {
									if (ctors[ci].name == fieldName) {
										found = [];
										var ai = 0;
										while (ai < ctors[ci].args.length) {
											found.push(ctors[ci].args[ai].ty);
											ai = ai + 1;
										}
										break;
									}
									ci = ci + 1;
								}
								found;
							} else {
								resolveClassMethodArgTys(enumFullName, fieldName, true);
							}
						case _: null;
					}
				case EField(target, fieldName, false):
					var clsName = switch (IrQueries.follow(unwrapNullType(target.ty), view.symtab)) {
						case TClass(fn, _): fn;
						case _: null;
					};
					clsName != null ? resolveClassMethodArgTys(clsName, fieldName, false) : null;
				case _: null;
			};
		}
		var callHead = calleeText;
		if (DartType.isNullableType(callee.ty)) {
			callHead = "(" + calleeText + ")!";
		}
		var renderedArgs:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			var expArgTy = (calleeArgTys != null && i < calleeArgTys.length) ? calleeArgTys[i] : null;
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
								parts.push(ec != null ? ec : expr(elems[ei]));
								ei = ei + 1;
							}
							arrRendered = "[" + parts.join(", ") + "]";
						case _:
					}
				}
				renderedArgs.push(arrRendered != null ? arrRendered : lowerForDest(args[i], Argument(calleeText), expArgTy != null ? DartType.isNullableType(expArgTy) : false));
			}
			i = i + 1;
		}
		return callHead + "(" + renderedArgs.join(", ") + ")";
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
				case "min": "math.min(" + a0 + ", " + a1 + ")";
				case "max": "math.max(" + a0 + ", " + a1 + ")";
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
				case _: null;
			};
		}

		if (fullName == "String") {
			if (fieldName == "fromCharCode" && args.length == 1) {
				return "String.fromCharCode(" + expr(args[0]) + ")";
			}
			return null;
		}

		if (fullName == "StringTools") {
			var a0 = args.length > 0 ? expr(args[0]) : "";
			var a1 = args.length > 1 ? expr(args[1]) : "";
			var a2 = args.length > 2 ? expr(args[2]) : "";
			return switch (fieldName) {
				case "startsWith": a0 + ".startsWith(" + a1 + ")";
				case "endsWith": a0 + ".endsWith(" + a1 + ")";
				case "contains": a0 + ".contains(" + a1 + ")";
				case "trim": a0 + ".trim()";
				case "ltrim": a0 + ".trimLeft()";
				case "rtrim": a0 + ".trimRight()";
				case "replace":
					var rTarget = (args.length > 0 && DartType.isNullableType(args[0].ty) && !StringTools.endsWith(a0, "!")) ? ("(" + a0 + ")!") : a0;
					rTarget + ".replaceAll(" + a1 + ", " + a2 + ")";
				case "lpad": a0 + ".padLeft(" + a2 + ", " + a1 + ")";
				case "rpad": a0 + ".padRight(" + a2 + ", " + a1 + ")";
				case "hex":
					var hexBase = "(" + a0 + ").toUnsigned(32).toRadixString(16).toUpperCase()";
					args.length > 1 ? hexBase + ".padLeft(" + a1 + ", '0')" : hexBase;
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

		if (fullName == "std.Fs" || fullName == "Fs") {
			imports.platformHost();
			return switch (fieldName) {
				case "exists" if (args.length == 1): "platform_host.fsExists(" + expr(args[0]) + ")";
				case "isDirectory" if (args.length == 1): "platform_host.fsIsDirectory(" + expr(args[0]) + ")";
				case "readDir" if (args.length == 1): "platform_host.fsReadDir(" + expr(args[0]) + ")";
				case "readText" if (args.length == 1): "platform_host.fsReadText(" + expr(args[0]) + ")";
				case "writeText" if (args.length == 2): "platform_host.fsWriteText(" + expr(args[0]) + ", " + expr(args[1]) + ")";
				case "createDirectory" if (args.length == 1): "platform_host.fsCreateDirectory(" + expr(args[0]) + ")";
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

		if (fullName == "std.Test") {
			return lowerTestCall(fieldName, args);
		}

		if (DartType.isStdResultEnum(fullName)) {
			var rp = DartType.stdResultParams(resTy, view.symtab);
			var retRp = (rp == null && currentFuncRetTy != null) ? DartType.stdResultParams(currentFuncRetTy, view.symtab) : null;
			var activeRp = rp != null ? rp : retRp;
			if (fieldName == "Ok" && args.length == 1) {
				var okExp:Null<IrType> = activeRp != null ? activeRp.ok : null;
				var coercedOk = okExp != null ? coerceStructToExpected(args[0], okExp) : null;
				var okArg = coercedOk != null ? coercedOk : lowerForDest(args[0], Argument("BoringOk"), okExp != null ? DartType.isNullableType(okExp) : true);
				return runtimePrefix() + "BoringOk(" + okArg + ")";
			}
			if (fieldName == "Err" && args.length == 1) {
				var errExp:Null<IrType> = activeRp != null ? activeRp.err : null;
				var coercedErr = errExp != null ? coerceStructToExpected(args[0], errExp) : null;
				var errArg = coercedErr != null ? coercedErr : lowerForDest(args[0], Argument("BoringErr"), errExp != null ? DartType.isNullableType(errExp) : true);
				return runtimePrefix() + "BoringErr(" + errArg + ")";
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
					args.length > 1 ? recv + ".indexOf(" + a0 + ", " + a1 + ")" : recv + ".indexOf(" + a0 + ")";
				case "lastIndexOf":
					args.length > 1 ? recv + ".lastIndexOf(" + a0 + ", " + a1 + ")" : recv + ".lastIndexOf(" + a0 + ")";
				case "split": recv + ".split(" + a0 + ")";
				case "substr":
					args.length > 1 ? recv + ".substring(" + a0 + ", " + a0 + " + " + a1 + ")" : recv + ".substring(" + a0 + ")";
				case "substring":
					args.length > 1 ? recv + ".substring(" + a0 + ", " + a1 + ")" : recv + ".substring(" + a0 + ")";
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
					var uArg = (args.length > 0 && elemExp != null && !DartType.isNullableType(elemExp) && DartType.isNullableType(args[0].ty) && !StringTools.endsWith(a0, "!")) ? ("(" + a0 + ")!") : a0;
					recv + ".insert(0, " + uArg + ")";
				case "insert": recv + ".insert(" + a0 + ", " + a1 + ")";
				case "remove": recv + ".remove(" + a0 + ")";
				case "contains": recv + ".contains(" + a0 + ")";
				case "indexOf": recv + ".indexOf(" + a0 + ")";
				case "join": recv + ".join(" + a0 + ")";
				case "reverse" if (args.length == 0):
					recv + ".setAll(0, " + recv + ".reversed.toList())";
				case "copy": recv + ".toList()";
				case "resize": recv + ".length = " + a0;
				case "slice":
					args.length > 1 ? recv + ".sublist(" + a0 + ", " + a1 + ")" : recv + ".sublist(" + a0 + ")";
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
				case "get" if (args.length == 1): recv + "[" + a0 + "]";
				case "set" if (args.length == 2): recv + "[" + a0 + "] = " + a1;
				case "remove" if (args.length == 1): "(" + recv + ".remove(" + a0 + ") != null)";
				case "keys" if (args.length == 0): recv + ".keys";
				case "clear" if (args.length == 0): recv + ".clear()";
				case _: null;
			};
		}

		return null;
	}

	function lowerInt64Op(op:Int64Op):String {
		return switch (op) {
			case Make(high, low):
				"(((" + expr(high) + ").toSigned(32) << 32) | ((" + expr(low) + ").toUnsigned(32))).toSigned(64)";
			case GetHigh(value):
				isFpHelperInt64HalvesExpr(value) ? (expr(value) + ".high") : ("((" + expr(value) + " >> 32).toSigned(32))");
			case GetLow(value):
				isFpHelperInt64HalvesExpr(value) ? (expr(value) + ".low") : ("(" + expr(value) + ").toSigned(32)");
			case _:
				"0";
		};
	}

	function lowerTestCall(fieldName:String, args:Array<IrExpr>):Null<String> {
		if (fieldName == "fail" && args.length == 1) {
			imports.runtimeTest("TestFailure");
			return "throw test_host.TestFailure(" + expr(args[0]) + ")";
		}
		if (fieldName == "isTrue" && args.length >= 1) {
			imports.runtimeTest("TestFailure");
			var msg = args.length > 1 ? expr(args[1]) : "'expected true'";
			return "if (!(" + expr(args[0]) + ")) { throw test_host.TestFailure(" + msg + "); }";
		}
		if (fieldName == "equals" && args.length >= 2) {
			imports.runtimeTest("TestFailure");
			return "if (" + expr(args[0]) + " != " + expr(args[1]) + ") { throw test_host.TestFailure('expected ' + (" + expr(args[0]) + ").toString() + ', got ' + (" + expr(args[1]) + ").toString()); }";
		}
		return null;
	}

	function lowerNew(classFullName:String, typeParams:Array<IrType>, args:Array<IrExpr>, resTy:IrType):String {
		if (classFullName == "Array") {
			var elemTy = typeParams.length > 0 ? typeParams[0] : arrayElementType(resTy);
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
					"<Object?, Object?>{}";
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
		var ctorArgTys:Null<Array<IrType>> = null;
		var clsDecl = view.getClass(classFullName);
		if (clsDecl != null && clsDecl.ctor != null) {
			switch (clsDecl.ctor.kind) {
				case IFKMethod(fn):
					ctorArgTys = [];
					var ci = 0;
					while (ci < fn.args.length) {
						ctorArgTys.push(fn.args[ci].ty);
						ci = ci + 1;
					}
				case _:
			}
		}
		var renderedArgs:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			var expArgTy = (ctorArgTys != null && i < ctorArgTys.length) ? ctorArgTys[i] : null;
			var coerced = expArgTy != null ? coerceStructToExpected(args[i], expArgTy) : null;
			if (coerced != null) {
				renderedArgs.push(coerced);
			} else {
				renderedArgs.push(lowerForDest(args[i], Argument(head), expArgTy != null ? DartType.isNullableType(expArgTy) : false));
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
						var out:Array<IrType> = [];
						var ai = 0;
						while (ai < fn.args.length) {
							out.push(fn.args[ai].ty);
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

	function lowerFunction(func:IrFunc):String {
		var savedFlow = copyIntBool(flowPromotedNonNull);
		var savedVoid = currentFuncReturnsVoid;
		var savedNullable = currentFuncReturnsNullable;
		var savedRetTy = currentFuncRetTy;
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
			} else if (ef != null && isDartNullableExpr(f.expr) && !DartType.isNullableType(ef.ty) && !StringTools.endsWith(fVal, "!")) {
				fVal = "(" + fVal + ")!";
			}
			parts.push(DartDecl.dartSafeName(f.name) + ": " + fVal);
			i = i + 1;
		}
		return typeText + "(" + parts.join(", ") + ")";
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
		var expInner = unwrapNullType(expectedTy);
		if (isEmptyArrayLiteral(e) && DartType.isListType(expInner, view.symtab)) {
			return types.emptyArrayLiteral(arrayElementType(expInner));
		}
		var expFields = resolveAnonFields(expInner);
		if (expFields == null) {
			return null;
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
					if (ef != null && isDartNullableExpr(f.expr) && !DartType.isNullableType(ef.ty) && !StringTools.endsWith(fVal, "!")) {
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
						return DartDecl.dartMemberName(clsDecl.fields[fi]);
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

	function classifyPresence(e:IrExpr):Presence {
		switch (e.kind) {
			case EConst(ICNull):
				return NullLiteral;
			case ELocal(v):
				if (getIntBool(flowPromotedNonNull, v.id)) {
					return Present;
				}
				return DartType.isNullableType(v.ty) ? MaybeAbsent : Present;
			case EMeta(_, inner):
				return classifyPresence(inner);
			case _:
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

	function operand(e:IrExpr, parent:IrBinOp, isRight:Bool):String {
		var text = expr(e);
		return switch (e.kind) {
			case EBinOp(childOp, _, _):
				var pTier = binOpPrecedence(parent);
				var cTier = binOpPrecedence(childOp);
				if (cTier < pTier || (cTier == pTier && isRight && !isAssociative(parent))) {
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
		return switch (IrQueries.follow(e.ty, view.symtab)) {
			case TClass(name, _): name == "std.HashMap" || name == "HashMap";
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
		return switch (IrQueries.follow(t, view.symtab)) {
			case TClass("Array", params) if (params.length == 1): params[0];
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

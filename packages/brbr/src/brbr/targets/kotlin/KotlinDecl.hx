package brbr.targets.kotlin;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataTable;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.passes.DefaultArgPass;
import brbr.passes.DefaultArgPass.DefaultArgValue;
import brbr.passes.ExprNorm;
import brbr.pipeline.CompileContext;
import brbr.policy.FloatPrecision;
import brbr.policy.PolicyQueries;
import brbr.targets.kotlin.KotlinComparisonPlan.KotlinCmpOp;

/**
 * Init-block lowering result returned by `KotlinExprHooks.initBlockStatements`.
 */
typedef KotlinInitBlock = {
	lines:Array<String>,
	assigned:Array<String>,
	superDelegation:Null<String>
}

/**
 * Callback interface supplied by Wave 3B's KotlinExpr so KotlinDecl compiles
 * standalone in Wave 3A with zero dependencies on an unmigrated KotlinExpr.
 */
typedef KotlinExprHooks = {
	resetLocalNames:Void->Void,
	reserveName:String->Void,
	localName:IrVar->String,
	bindLocalName:(IrVar, String)->Void,
	boundNameOf:IrVar->Null<String>,
	adoptParamName:(IrVar, String)->Void,
	rawExpression:IrExpr->String,
	rawArrayExpression:(IrExpr, String)->String,
	topLevelStatements:IrExpr->String,
	preparedInitializer:(IrClassDecl, IrField, IrExpr)->String,
	initBlockStatements:(IrClassDecl, IrField, IrFunc)->KotlinInitBlock,
	functionBody:(IrClassDecl, IrField, IrFunc, Bool)->Array<String>,
	returnWidening:(IrClassDecl, IrField, IrFunc, Bool)->Bool,
	valueTypeConstructorBody:(IrClassDecl, IrField, IrFunc)->Array<String>,
	valueTypeFunctionBody:(IrClassDecl, IrField, IrFunc, String)->Array<String>,
	defaultArgText:(DefaultArgValue, IrType)->String,
	constValFloatLiteral:String->String,
	payloadName:(String, String, Int)->String,
	setDecodeBoundary:Bool->Void,
	setTestRunnerLambda:Bool->Void,
	isFloatType:Null<IrType>->Bool,
	isIntOrLongType:Null<IrType>->Bool
}

typedef KotlinMethodEntry = {
	field:IrField,
	func:IrFunc
}

typedef KotlinVarEntry = {
	field:IrField,
	isStatic:Bool
}

typedef KotlinStringMapEntry = {
	key:String,
	value:String
}

/**
 * Declaration lowering for Kotlin: classes, objects, sealed error
 * hierarchies, data classes, `@JvmInline value class` value types, enums,
 * and typedefs. Decoupled from `KotlinExpr` via `KotlinExprHooks`.
 *
 * Pure Boring migration of the legacy Kotlin declaration emitter.
 */
class KotlinDecl {
	public final imports:KotlinImports;
	public final types:KotlinType;
	public final state:KotlinEmissionState;
	public final view:IrView;
	public final ctx:CompileContext;
	public final emittedAssets:Array<{path:String, content:String}> = [];

	final exprHooks:KotlinExprHooks;
	final defaultArgs:Null<DefaultArgPass>;

	public function new(
		selfModule:String,
		state:KotlinEmissionState,
		view:IrView,
		ctx:CompileContext,
		exprHooks:KotlinExprHooks,
		?defaultArgs:DefaultArgPass
	) {
		this.state = state;
		this.view = view;
		this.ctx = ctx;
		this.exprHooks = exprHooks;
		this.defaultArgs = defaultArgs != null ? defaultArgs : DefaultArgPass.lastPass;
		this.imports = new KotlinImports(selfModule, state, ctx);
		this.types = new KotlinType(imports, state, view, ctx);
	}

	public function renderImports():String {
		return imports.render();
	}

	public function topLevelStatements(e:IrExpr):String {
		return exprHooks.topLevelStatements(e);
	}

	public function rawExpression(e:IrExpr):String {
		return exprHooks.rawExpression(e);
	}

	// ------------------------------------------------------------------
	// Classes & Objects
	// ------------------------------------------------------------------

	public function classDecl(cls:IrClassDecl):String {
		exprHooks.resetLocalNames();

		var varFields:Array<KotlinVarEntry> = [];
		var funcFields:Array<KotlinMethodEntry> = [];
		collectClassMembers(cls, varFields, funcFields);

		// Drop synthesized record toString when Kotlin data class supplies the same form.
		var keptFuncs:Array<KotlinMethodEntry> = [];
		var ki = 0;
		while (ki < funcFields.length) {
			if (!isSynthesizedRecordToString(cls, funcFields[ki])) {
				keptFuncs.push(funcFields[ki]);
			}
			ki = ki + 1;
		}
		funcFields = keptFuncs;

		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)) {
			return interfaceDecl(cls, funcFields);
		}

		if (isExceptionSubclass(cls)) {
			var payload = payloadEnumOf(funcFields);
			if (payload == null) {
				if (isMessageOnlyException(cls)) {
					return messageOnlyExceptionDecl(cls);
				}
				ctx.error("exception subclass without a payload enum constructor has no Kotlin lowering", cls.span);
				return "";
			}
			return sealedExceptionDecl(cls, payload, funcFields);
		}

		var hasTestMethods = false;
		var ti = 0;
		while (ti < funcFields.length) {
			if (IrView.hasMeta(funcFields[ti].field.meta, ":test")) {
				hasTestMethods = true;
				break;
			}
			ti = ti + 1;
		}

		if (hasTestMethods) {
			return testClassDecl(cls, varFields, funcFields);
		}

		var extractedFuncs:Array<KotlinMethodEntry> = [];
		var ordinaryFuncs:Array<KotlinMethodEntry> = [];
		var fi = 0;
		while (fi < funcFields.length) {
			var m = funcFields[fi];
			if (isTopLevelMarked(m.field)) {
				extractedFuncs.push(m);
			} else {
				ordinaryFuncs.push(m);
			}
			fi = fi + 1;
		}

		var extractedVars:Array<KotlinVarEntry> = [];
		var remainingVars:Array<KotlinVarEntry> = [];
		var vi = 0;
		while (vi < varFields.length) {
			var v = varFields[vi];
			if (v.isStatic && isTopLevelFieldMarked(v.field)) {
				extractedVars.push(v);
			} else {
				remainingVars.push(v);
			}
			vi = vi + 1;
		}

		var extractedParts:Array<String> = [];
		var ei = 0;
		while (ei < extractedFuncs.length) {
			extractedParts.push(extractedFuncDecl(cls, extractedFuncs[ei]).join("\n"));
			ei = ei + 1;
		}
		var evi = 0;
		while (evi < extractedVars.length) {
			extractedParts.push(topLevelFieldDecl(cls, extractedVars[evi]).join("\n"));
			evi = evi + 1;
		}
		if (remainingVars.length == 0 && ordinaryFuncs.length == 0) {
			return extractedParts.join("\n\n");
		}

		validateAbiCollisions(cls, ordinaryFuncs);

		var isObject = isAllStatic(remainingVars, ordinaryFuncs);
		var lines:Array<String> = [];

		if (isObject) {
			lines.push("object " + cls.name + " {");
			var ovi = 0;
			while (ovi < remainingVars.length) {
				var vlines = objectVarDecl(remainingVars[ovi], cls);
				var li = 0;
				while (li < vlines.length) {
					lines.push(vlines[li]);
					li = li + 1;
				}
				ovi = ovi + 1;
			}
			var sep = remainingVars.length > 0 && ordinaryFuncs.length > 0;
			var ofi = 0;
			while (ofi < ordinaryFuncs.length) {
				if (sep) {
					lines.push("");
				}
				sep = true;
				var flines = funcDecl(cls, ordinaryFuncs[ofi], true);
				var li = 0;
				while (li < flines.length) {
					lines.push(flines[li]);
					li = li + 1;
				}
				ofi = ofi + 1;
			}
			lines.push("}");
			return withExtracted(extractedParts, lines.join("\n"));
		}

		return instanceClassDecl(cls, varFields, remainingVars, funcFields, ordinaryFuncs, extractedParts);
	}

	function interfaceDecl(cls:IrClassDecl, funcFields:Array<KotlinMethodEntry>):String {
		var lines:Array<String> = [];
		var sealed = IrView.hasMeta(cls.meta, ":sealed") ? "sealed " : "";
		lines.push(sealed + "interface " + cls.name + " {");

		var fi = 0;
		while (fi < cls.fields.length) {
			var field = cls.fields[fi];
			if (isGetterOnlyProperty(field) && hasInstanceGetter(funcFields, field.name)) {
				var vis = memberVisibility(field, false);
				var overrideStr = hasGetterPropertyInInterface(cls, field.name) ? "override " : "";
				var esc = KotlinNameEscape.escape(field.name);
				lines.push('    ${vis}${overrideStr}val ${esc}: ${types.of(field.ty)} get() = get_${esc}()');
			}
			fi = fi + 1;
		}

		var mi = 0;
		while (mi < funcFields.length) {
			var entry = funcFields[mi];
			var argParts:Array<String> = [];
			var ai = 0;
			while (ai < entry.func.args.length) {
				argParts.push(parameterText(cls, entry.field.name, ai, entry.func.args[ai], !isInterfaceMethod(cls, entry.field.name)));
				ai = ai + 1;
			}
			var retType = types.of(entry.func.retTy);
			var ret = retType == "Unit" ? "" : ": " + retType;
			var overridesAny = (entry.field.name == "toString" || entry.field.name == "hashCode") && entry.func.args.length == 0;
			var overrideStr = overridesAny ? "override " : "";
			lines.push('    ${overrideStr}fun ${KotlinNameEscape.escape(entry.field.name)}(${argParts.join(", ")})$ret');
			mi = mi + 1;
		}
		lines.push("}");
		return lines.join("\n");
	}

	function testClassDecl(cls:IrClassDecl, varFields:Array<KotlinVarEntry>, funcFields:Array<KotlinMethodEntry>):String {
		var vi = 0;
		while (vi < varFields.length) {
			ctx.error(
				"test class " + cls.name + " carries a non-test member " + varFields[vi].field.name + "; shared logic belongs in an ordinary class",
				varFields[vi].field.span
			);
			vi = vi + 1;
		}
		var lines:Array<String> = ["class " + cls.name + " {"];
		var sep = false;
		var staticHelpers:Array<KotlinMethodEntry> = [];
		var sortedFuncs = funcFields.copy();
		sortMethodsBySpan(sortedFuncs);
		var fi = 0;
		while (fi < sortedFuncs.length) {
			var f = sortedFuncs[fi];
			if (isFlushEntry(f)) {
				if (sep) {
					lines.push("");
				}
				sep = true;
				var flines = flushEntryDecl(cls, f);
				var li = 0;
				while (li < flines.length) {
					lines.push(flines[li]);
					li = li + 1;
				}
				fi = fi + 1;
				continue;
			}
			if (!IrView.hasMeta(f.field.meta, ":test")) {
				if (f.field.isStatic) {
					staticHelpers.push(f);
					fi = fi + 1;
					continue;
				}
				if (!f.field.isPublic) {
					if (sep) {
						lines.push("");
					}
					sep = true;
					var hlines = funcDecl(cls, f, false);
					var li = 0;
					while (li < hlines.length) {
						lines.push(hlines[li]);
						li = li + 1;
					}
					fi = fi + 1;
					continue;
				}
				ctx.error(
					"test class " + cls.name + " carries a non-test member " + f.field.name + "; shared logic belongs in an ordinary class",
					f.field.span
				);
			}
			if (sep) {
				lines.push("");
			}
			sep = true;
			var tlines = testFuncDecl(cls, f);
			var li = 0;
			while (li < tlines.length) {
				lines.push(tlines[li]);
				li = li + 1;
			}
			fi = fi + 1;
		}
		if (staticHelpers.length > 0) {
			if (sep) {
				lines.push("");
			}
			lines.push("    companion object {");
			var shi = 0;
			while (shi < staticHelpers.length) {
				if (shi > 0) {
					lines.push("");
				}
				var slines = funcDecl(cls, staticHelpers[shi], true);
				var li = 0;
				while (li < slines.length) {
					lines.push("    " + slines[li]);
					li = li + 1;
				}
				shi = shi + 1;
			}
			lines.push("    }");
		}
		lines.push("}");
		return lines.join("\n");
	}

	function instanceClassDecl(
		cls:IrClassDecl,
		varFields:Array<KotlinVarEntry>,
		remainingVars:Array<KotlinVarEntry>,
		funcFields:Array<KotlinMethodEntry>,
		ordinaryFuncs:Array<KotlinMethodEntry>,
		extractedParts:Array<String>
	):String {
		var lines:Array<String> = [];
		var constructorFunc = findConstructor(funcFields);
		var constructorArgNames:Array<String> = [];
		if (constructorFunc != null) {
			var ai = 0;
			while (ai < constructorFunc.func.args.length) {
				constructorArgNames.push(constructorFunc.func.args[ai].name);
				ai = ai + 1;
			}
		}

		var isDataClass = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS);
		var wasDataClass = isDataClass;
		var ctorInit:KotlinInitBlock = constructorFunc != null && constructorFunc.func.body != null
			? exprHooks.initBlockStatements(cls, constructorFunc.field, constructorFunc.func)
			: {lines: [], assigned: [], superDelegation: null};

		if (isDataClass && constructorFunc != null && !allCtorArgsPromoted(cls, constructorFunc, remainingVars)) {
			isDataClass = false;
		}

		var ctorHeader = constructorFunc != null
			? buildPrimaryConstructor(cls, constructorFunc, remainingVars, isDataClass ? [] : ctorInit.assigned)
			: "";

		var promotedCtorFields:Array<String> = [];
		if (constructorFunc != null) {
			var pai = 0;
			while (pai < constructorFunc.func.args.length) {
				var pa = constructorFunc.func.args[pai];
				var pvi = 0;
				while (pvi < remainingVars.length) {
					var pv = remainingVars[pvi];
					if (pv.field.name == pa.name) {
						var pBoundary = (!KotlinType.isNullableType(pv.field.ty)
							&& KotlinType.isNullableType(pa.ty)
							&& defaultAt(cls, constructorFunc.field.name, pai) == null)
							|| (!isDataClass && ctorInit.assigned.indexOf(pa.name) >= 0);
						if (!pBoundary) {
							promotedCtorFields.push(pa.name);
						}
						break;
					}
					pvi = pvi + 1;
				}
				pai = pai + 1;
			}
		}

		var ifaces:Array<String> = [];
		var ii = 0;
		while (ii < cls.interfaces.length) {
			switch (cls.interfaces[ii]) {
				case TInterface(fullName, _) | TClass(fullName, _):
					var modName = types.moduleOf(fullName);
					var shortName = KotlinType.shortNameOf(fullName);
					imports.requireType(modName, shortName);
					ifaces.push(shortName);
				case _:
			}
			ii = ii + 1;
		}
		var tableKind = sortedTableKind(cls);
		if (tableKind == "map") {
			ifaces.push("Map<K, V>");
		} else if (tableKind == "set") {
			ifaces.push("Set<K>");
		}
		var dataCmp = isDataClass ? dataClassComparator(cls) : "";
		var emitComparable = isDataClass
			&& cls.typeParams.length == 0
			&& dataCmp != ""
			&& findMethodByName(funcFields, "compareTo") == null;
		if (emitComparable) {
			ifaces.push("Comparable<" + cls.name + ">");
		}
		var ifaceStr = ifaces.length > 0 ? " : " + ifaces.join(", ") : "";

		var paramNames:Array<String> = [];
		var pi = 0;
		while (pi < cls.typeParams.length) {
			paramNames.push(cls.typeParams[pi].name);
			pi = pi + 1;
		}
		var classParams = paramNames.length > 0 ? "<" + paramNames.join(", ") + ">" : "";

		if (isDataClass) {
			if (constructorFunc == null || constructorFunc.func.args.length == 0) {
				ctx.error("@:dataClass requires at least one constructor parameter", cls.span);
			} else {
				var ai = 0;
				while (ai < constructorFunc.func.args.length) {
					var a = constructorFunc.func.args[ai];
					var isField = false;
					var vi = 0;
					while (vi < varFields.length) {
						if (varFields[vi].field.name == a.name) {
							isField = true;
							break;
						}
						vi = vi + 1;
					}
					if (!isField) {
						ctx.error("@:dataClass requires every constructor parameter to be a class field", cls.span);
					}
					ai = ai + 1;
				}
			}
		}

		var superDecl = "";
		if (ctorInit.superDelegation != null && cls.superClass != null) {
			switch (cls.superClass) {
				case TClass(parentFullName, _):
					var parentMod = types.moduleOf(parentFullName);
					var parentName = KotlinType.shortNameOf(parentFullName);
					imports.requireType(parentMod, parentName);
					superDecl = " : " + parentName + ctorInit.superDelegation;
				case _:
			}
		}

		var isFilePrivate = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.PRIVATE);
		lines.push((isFilePrivate ? "private " : "") + (isDataClass ? "data " : "") + "class " + cls.name + classParams + ctorHeader + ifaceStr + superDecl + " {");

		var explicitAccessorNames:Array<String> = [];
		var fi = 0;
		while (fi < funcFields.length) {
			var f = funcFields[fi];
			if (!f.field.isStatic && !isTopLevelMarked(f.field)) {
				explicitAccessorNames.push(f.field.name);
			}
			fi = fi + 1;
		}

		var vi = 0;
		while (vi < remainingVars.length) {
			var v = remainingVars[vi];
			if (v.isStatic) {
				vi = vi + 1;
				continue;
			}
			var ctorArgIdx = constructorFunc != null ? findArgIndexByName(constructorFunc.func.args, v.field.name) : -1;
			var boundary = constructorFunc != null && ctorArgIdx >= 0
				&& KotlinType.isNullableType(constructorFunc.func.args[ctorArgIdx].ty)
				&& !KotlinType.isNullableType(v.field.ty)
				&& defaultAt(cls, constructorFunc.field.name, ctorArgIdx) == null;
			var separateInit = !isDataClass && ctorInit.assigned.indexOf(v.field.name) >= 0;
			var isGetterFacade = isGetterOnlyProperty(v.field)
				|| isComputedGetterOnlyField(v.field, funcFields, constructorArgNames, ctorInit.assigned);
			if ((constructorArgNames.indexOf(v.field.name) >= 0 && !boundary && !separateInit) || isGetterFacade) {
				vi = vi + 1;
				continue;
			}
			if (ctorInit.assigned.indexOf(v.field.name) >= 0) {
				var decl = '    ${v.field.isFinal ? "val" : "var"} ${KotlinNameEscape.escape(v.field.name)}: ${types.of(v.field.ty)}';
				var renames = accessorRenameAnnotations(explicitAccessorNames, v.field.name, !v.field.isFinal);
				renames.push(decl);
				var li = 0;
				while (li < renames.length) {
					lines.push(renames[li]);
					li = li + 1;
				}
			} else {
				var vlines = classVarDecl(v, explicitAccessorNames);
				var li = 0;
				while (li < vlines.length) {
					lines.push(vlines[li]);
					li = li + 1;
				}
			}
			vi = vi + 1;
		}

		var initLines = ctorInitBlock(ctorInit.lines, promotedCtorFields);
		var ili = 0;
		while (ili < initLines.length) {
			lines.push(initLines[ili]);
			ili = ili + 1;
		}

		// Getter-only property facades
		var gfi = 0;
		while (gfi < cls.fields.length) {
			var field = cls.fields[gfi];
			var isGetterFacade = isGetterOnlyProperty(field)
				|| isComputedGetterOnlyField(field, funcFields, constructorArgNames, ctorInit.assigned);
			if (isGetterFacade && hasInstanceGetter(funcFields, field.name)) {
				var vis = memberVisibility(field, false);
				var overrideStr = hasGetterPropertyInInterface(cls, field.name) ? "override " : "";
				var esc = KotlinNameEscape.escape(field.name);
				lines.push('    ${vis}${overrideStr}val ${esc}: ${types.of(field.ty)} get() = get_${esc}()');
			}
			gfi = gfi + 1;
		}

		var instanceFuncs:Array<KotlinMethodEntry> = [];
		var staticFuncs:Array<KotlinMethodEntry> = [];
		var ofi = 0;
		while (ofi < ordinaryFuncs.length) {
			var f = ordinaryFuncs[ofi];
			if (f.field.isStatic) {
				staticFuncs.push(f);
			} else if (f.field.name != "new") {
				instanceFuncs.push(f);
			}
			ofi = ofi + 1;
		}

		var staticVars:Array<KotlinVarEntry> = [];
		var staticFunctionVars:Array<KotlinVarEntry> = [];
		var svi = 0;
		while (svi < remainingVars.length) {
			var v = remainingVars[svi];
			if (v.isStatic) {
				if (PolicyQueries.isFunctionType(v.field.ty, view.symtab)) {
					staticFunctionVars.push(v);
				} else {
					staticVars.push(v);
				}
			}
			svi = svi + 1;
		}

		var sep = remainingVars.length > 0 && instanceFuncs.length > 0;
		var ifi = 0;
		while (ifi < instanceFuncs.length) {
			if (sep) {
				lines.push("");
			}
			sep = true;
			var flines = funcDecl(cls, instanceFuncs[ifi], false);
			var li = 0;
			while (li < flines.length) {
				lines.push(flines[li]);
				li = li + 1;
			}
			ifi = ifi + 1;
		}

		var modName = moduleOf(cls);
		if (!isDataClass && !KotlinImports.isResidentModule(modName) && constructorFunc != null
			&& constructorFunc.func.args.length > 0 && recordShapeCtor(constructorFunc, varFields)
			&& !declaresCopyMember(instanceFuncs, varFields)) {
			lines.push("");
			var clines = recordCopyDecl(cls, constructorFunc, classParams, varFields);
			var li = 0;
			while (li < clines.length) {
				lines.push(clines[li]);
				li = li + 1;
			}
		}

		if (staticVars.length > 0 || staticFuncs.length > 0 || staticFunctionVars.length > 0) {
			if (instanceFuncs.length > 0 || remainingVars.length > 0) {
				lines.push("");
			}
			lines.push("    companion object {");
			var csep = false;
			var i1 = 0;
			while (i1 < staticVars.length) {
				if (csep) {
					lines.push("");
				}
				csep = true;
				var vl = objectVarDecl(staticVars[i1], cls);
				var li = 0;
				while (li < vl.length) {
					lines.push("    " + vl[li]);
					li = li + 1;
				}
				i1 = i1 + 1;
			}
			var i2 = 0;
			while (i2 < staticFunctionVars.length) {
				if (csep) {
					lines.push("");
				}
				csep = true;
				var fl = staticFunctionVarDecl(cls, staticFunctionVars[i2]);
				var li = 0;
				while (li < fl.length) {
					lines.push("    " + fl[li]);
					li = li + 1;
				}
				i2 = i2 + 1;
			}
			var i3 = 0;
			while (i3 < staticFuncs.length) {
				if (csep) {
					lines.push("");
				}
				csep = true;
				var sl = funcDecl(cls, staticFuncs[i3], true);
				var li = 0;
				while (li < sl.length) {
					lines.push("    " + sl[li]);
					li = li + 1;
				}
				i3 = i3 + 1;
			}
			lines.push("    }");
		}

		if (wasDataClass && constructorFunc != null) {
			appendDataClassManualHash(cls, constructorFunc, lines, !isDataClass);
		}

		if (tableKind == "map") {
			lines.push("");
			var ml = sortedMapInterfaceMembers();
			var li = 0;
			while (li < ml.length) {
				lines.push(ml[li]);
				li = li + 1;
			}
		} else if (tableKind == "set") {
			lines.push("");
			var sl = sortedSetInterfaceMembers();
			var li = 0;
			while (li < sl.length) {
				lines.push(sl[li]);
				li = li + 1;
			}
		}

		if (emitComparable) {
			lines.push("");
			lines.push('    override fun compareTo(other: ${cls.name}): Int = compare${cls.name}(this, other)');
		}

		lines.push("}");
		var result = withExtracted(extractedParts, lines.join("\n"));
		if (!isDataClass) {
			return result;
		}
		return dataCmp == "" ? result : result + "\n\n" + dataCmp;
	}

	function appendDataClassManualHash(cls:IrClassDecl, constructorFunc:KotlinMethodEntry, lines:Array<String>, force:Bool = false):Void {
		var needsManualHash = force;
		var ai = 0;
		while (!needsManualHash && ai < constructorFunc.func.args.length) {
			var t = constructorFunc.func.args[ai].ty;
			if (isSortedTable(t) || exprHooks.isFloatType(t)) {
				needsManualHash = true;
				break;
			}
			ai = ai + 1;
		}
		if (!needsManualHash) {
			return;
		}
		var eqTerms:Array<String> = [];
		var hashTerms:Array<String> = [];
		var i = 0;
		while (i < constructorFunc.func.args.length) {
			var a = constructorFunc.func.args[i];
			var name = KotlinNameEscape.escape(a.name);
			if (isSortedTable(a.ty)) {
				eqTerms.push("this." + name + ".contentEquals(other." + name + ")");
				hashTerms.push("this." + name + ".size.hashCode()");
			} else if (exprHooks.isFloatType(a.ty)) {
				eqTerms.push("this." + name + " == other." + name);
				var fieldTy = findFieldType(cls, a.name);
				hashTerms.push(floatHashBits("this." + name, KotlinType.isNullableType(fieldTy != null ? fieldTy : a.ty)));
			} else {
				eqTerms.push("this." + name + " == other." + name);
				hashTerms.push("this." + name + ".hashCode()");
			}
			i = i + 1;
		}
		lines.push("");
		lines.push("    override fun equals(other: Any?): Boolean {");
		lines.push("        if (this === other) return true");
		lines.push("        if (other !is " + cls.name + ") return false");
		lines.push("        return " + eqTerms.join(" && "));
		lines.push("    }");
		lines.push("");
		lines.push("    override fun hashCode(): Int {");
		lines.push("        var h = 1");
		var hi = 0;
		while (hi < hashTerms.length) {
			lines.push("        h = 31 * h + " + hashTerms[hi]);
			hi = hi + 1;
		}
		lines.push("        return h");
		lines.push("    }");
	}

	/**
	 * Canonical Haxe float hash bits (P-13), folded via `hashCode()`.
	 * Both signed zeroes hash to zero bits; nullable floats hash null to 0.
	 */
	function floatHashBits(access:String, nullable:Bool):String {
		var f32 = FloatPrecision.isF32(ctx);
		var zero = f32 ? "0.0f" : "0.0";
		var zeroBits = f32 ? "0" : "0L";
		var ref = nullable ? "__fv" : access;
		var canonical = "(if (" + ref + " == " + zero + ") " + zeroBits + " else " + ref + ".toBits()).hashCode()";
		if (!nullable) {
			return canonical;
		}
		return "(" + access + "?.let { __fv -> " + canonical + " } ?: 0)";
	}

	function dataClassComparator(cls:IrClassDecl):String {
		if (!KotlinType.canEmitDataClassComparator(cls, view.symtab)) {
			return "";
		}
		var planner = new KotlinComparisonPlan(imports, view.symtab, ctx);
		var fieldOps:Array<{name:String, op:KotlinCmpOp}> = [];
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					if (!KotlinType.isComputedGetterField(cls, f)) {
						var op = planner.operationForType(f.ty);
						if (op == null) {
							return "";
						}
						fieldOps.push({name: f.name, op: op});
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		var paramNames:Array<String> = [];
		var pi = 0;
		while (pi < cls.typeParams.length) {
			paramNames.push(cls.typeParams[pi].name);
			pi = pi + 1;
		}
		var typeParameters = paramNames.length == 0 ? "" : "<" + paramNames.join(", ") + "> ";
		var typeArguments = paramNames.length == 0 ? "" : "<" + paramNames.join(", ") + ">";
		var lines:Array<String> = [
			'fun ${typeParameters}compare${cls.name}(a: ${cls.name}$typeArguments, b: ${cls.name}$typeArguments): Int {',
			"    var cmp = 0"
		];
		var fi = 0;
		while (fi < fieldOps.length) {
			var entry = fieldOps[fi];
			var field = KotlinNameEscape.escape(entry.name);
			var compared = planner.render(entry.op, "a." + field, "b." + field, 0);
			lines.push("    cmp = " + compared);
			lines.push("    if (cmp != 0) return cmp");
			fi = fi + 1;
		}
		lines.push("    return 0");
		lines.push("}");
		return lines.join("\n");
	}

	// ------------------------------------------------------------------
	// Value Types (@JvmInline value class)
	// ------------------------------------------------------------------

	public function valueTypeDecl(abs:IrAbstractDecl, implCls:IrClassDecl):String {
		var varFields:Array<KotlinVarEntry> = [];
		var funcFields:Array<KotlinMethodEntry> = [];
		collectClassMembers(implCls, varFields, funcFields);

		var ctorEntry = findMethodByName(funcFields, "_new");
		var fieldName = ctorEntry != null && ctorEntry.func.args.length > 0
			? ctorEntry.func.args[0].name
			: "value";
		var representation = types.of(abs.underlying);
		imports.require("kotlin.jvm.JvmInline");

		var lines:Array<String> = [
			"@JvmInline\nvalue class " + abs.name + "(val " + KotlinNameEscape.escape(fieldName) + ": " + representation + ") {"
		];

		if (ctorEntry != null && ctorEntry.func.body != null && exprContainsThrow(ctorEntry.func.body)) {
			lines.push("    init {");
			var blines = exprHooks.valueTypeConstructorBody(implCls, ctorEntry.field, ctorEntry.func);
			var li = 0;
			while (li < blines.length) {
				lines.push(blines[li]);
				li = li + 1;
			}
			lines.push("    }");
		}

		var companionFuncs:Array<KotlinMethodEntry> = [];
		var fi = 0;
		while (fi < funcFields.length) {
			var f = funcFields[fi];
			if (f.field.name == "_new") {
				fi = fi + 1;
				continue;
			}
			var opName = kotlinOperatorName(f.field);
			var isOperator = opName != null;
			var hasReceiver = !f.field.isStatic || (f.func.args.length > 0 && f.func.args[0].name == "this");
			if (f.field.isStatic && !isOperator && !hasReceiver) {
				companionFuncs.push(f);
				fi = fi + 1;
				continue;
			}
			var start = hasReceiver ? 1 : 0;
			var argParts:Array<String> = [];
			var ai = start;
			while (ai < f.func.args.length) {
				var a = f.func.args[ai];
				var name = isOperator && ai == start ? "other" : KotlinNameEscape.escape(a.name);
				var tyText = isOperator && (opName == "equals" || opName == "compareTo") ? abs.name : types.of(a.ty);
				argParts.push(name + ": " + tyText);
				ai = ai + 1;
			}
			var ret = types.of(f.func.retTy);
			var vis = isOperator || f.field.isPublic ? "" : (IrView.hasMeta(f.field.meta, ":allow") ? "" : "private ");
			var emitName = opName != null ? opName : KotlinNameEscape.escape(f.field.name);
			var overrideKw = f.field.name == "toString" ? "override " : "";
			lines.push("");
			lines.push("    " + vis + overrideKw + (isOperator ? "operator " : "") + "fun " + emitName + "(" + argParts.join(", ") + "): " + ret + " {");
			var bodyLines = exprHooks.valueTypeFunctionBody(implCls, f.field, f.func, fieldName);
			var li = 0;
			while (li < bodyLines.length) {
				lines.push("    " + bodyLines[li]);
				li = li + 1;
			}
			lines.push("    }");
			fi = fi + 1;
		}

		var staticVars:Array<KotlinVarEntry> = [];
		var vi = 0;
		while (vi < varFields.length) {
			if (varFields[vi].isStatic) {
				staticVars.push(varFields[vi]);
			}
			vi = vi + 1;
		}
		if (staticVars.length > 0 || companionFuncs.length > 0) {
			lines.push("");
			lines.push("    companion object {");
			var svi = 0;
			while (svi < staticVars.length) {
				var v = staticVars[svi];
				if (v.field.init == null) {
					var hasAcc = false;
					if (implCls != null) {
						var ai = 0;
						while (ai < implCls.statics.length) {
							var cand = implCls.statics[ai];
							if (cand.name == "get_" + v.field.name || cand.name == "set_" + v.field.name) {
								switch (cand.kind) {
									case IFKMethod(_): hasAcc = true;
									case _:
								}
							}
							ai = ai + 1;
						}
					}
					if (!hasAcc) {
						ctx.error("value type static field must have an initializer", v.field.span);
					}
				} else {
					var vis = v.field.isPublic ? "" : "private ";
					var initText = exprHooks.rawExpression(v.field.init);
					lines.push("        " + vis + "val " + KotlinNameEscape.escape(v.field.name) + ": " + abs.name + " = " + initText);
				}
				svi = svi + 1;
			}
			var cfi = 0;
			while (cfi < companionFuncs.length) {
				lines.push("");
				var fl = funcDecl(implCls, companionFuncs[cfi], true);
				var li = 0;
				while (li < fl.length) {
					lines.push("    " + fl[li]);
					li = li + 1;
				}
				cfi = cfi + 1;
			}
			lines.push("    }");
		}
		lines.push("}");
		return lines.join("\n");
	}

	// ------------------------------------------------------------------
	// Sealed Exception Hierarchies
	// ------------------------------------------------------------------

	public static function isExceptionSubclass(cls:IrClassDecl):Bool {
		if (cls.superClass == null) {
			return false;
		}
		return switch (cls.superClass) {
			case TClass(fullName, _): fullName == "haxe.Exception";
			case _: false;
		};
	}

	public static function isMessageOnlyException(cls:IrClassDecl):Bool {
		if (!isExceptionSubclass(cls) || cls.ctor == null) {
			return false;
		}
		return switch (cls.ctor.kind) {
			case IFKMethod(func) if (func.args.length == 1):
				switch (func.args[0].ty) {
					case TString: true;
					case TClass(fullName, _): fullName == "String";
					case _: false;
				}
			case _: false;
		};
	}

	function messageOnlyExceptionDecl(cls:IrClassDecl):String {
		return 'class ${cls.name}(override val message: String) : RuntimeException(message)';
	}

	function payloadEnumOf(funcFields:Array<KotlinMethodEntry>):Null<IrEnumDecl> {
		var ctor = findConstructor(funcFields);
		if (ctor == null) {
			return null;
		}
		var i = 0;
		while (i < ctor.func.args.length) {
			switch (IrQueries.follow(ctor.func.args[i].ty, view.symtab)) {
				case TEnum(fullName, _):
					var en = view.getEnum(fullName);
					if (en != null) {
						return en;
					}
				case _:
			}
			i = i + 1;
		}
		return null;
	}

	function findMessageFunc(cls:IrClassDecl, funcFields:Array<KotlinMethodEntry>, payload:IrEnumDecl):Null<KotlinMethodEntry> {
		var found:Null<KotlinMethodEntry> = null;
		var i = 0;
		while (i < funcFields.length) {
			var f = funcFields[i];
			if (!f.field.isStatic || f.func.args.length != 1) {
				i = i + 1;
				continue;
			}
			switch (IrQueries.follow(f.func.args[0].ty, view.symtab)) {
				case TEnum(fullName, _) if (fullName == payload.fullName):
					if (found != null) {
						ctx.error("exception class carries more than one message function", cls.span);
						return null;
					}
					found = f;
				case _:
			}
			i = i + 1;
		}
		return found;
	}

	function sealedExceptionDecl(cls:IrClassDecl, payload:IrEnumDecl, funcFields:Array<KotlinMethodEntry>):String {
		var options = PolicyQueries.sortedEnumCtors(payload);
		var messageFunc = findMessageFunc(cls, funcFields, payload);
		if (messageFunc == null || messageFunc.func.body == null) {
			ctx.error("exception class carries no message function for its payload enum", cls.span);
			return "";
		}
		var messages:Array<KotlinStringMapEntry> = [];
		collectMessageCases(messageFunc.func.body, options, messages);

		var lines:Array<String> = [
			'sealed class ${cls.name}(override val message: String) : RuntimeException(message) {'
		];
		var i = 0;
		while (i < options.length) {
			var o = options[i];
			var message = findPair(messages, o.name);
			if (message == null) {
				ctx.error("message function misses a case for " + o.name, cls.span);
				return "";
			}
			if (o.args.length == 0) {
				lines.push('    data object ${o.name} : ${cls.name}($message)');
			} else {
				var params:Array<String> = [];
				var ai = 0;
				while (ai < o.args.length) {
					var arg = o.args[ai];
					var ov = arg.name == "message" ? "override " : "";
					params.push('${ov}val ${KotlinNameEscape.escape(arg.name)}: ${types.of(arg.ty)}');
					ai = ai + 1;
				}
				lines.push('    data class ${o.name}(${params.join(", ")}) :');
				lines.push('        ${cls.name}($message)');
			}
			i = i + 1;
		}
		lines.push("}");
		return lines.join("\n");
	}

	function collectMessageCases(e:IrExpr, options:Array<IrEnumCtor>, out:Array<KotlinStringMapEntry>):Void {
		switch (e.kind) {
			case EReturn(r) if (r != null):
				collectMessageCases(r, options, out);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					collectMessageCases(stmts[i], options, out);
					i = i + 1;
				}
				collectCollapsedCase(stmts, options, out);
			case EMeta(_, inner):
				collectMessageCases(inner, options, out);
			case ESwitch(_, cases, _, _):
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					var vi = 0;
					while (vi < c.values.length) {
						var name = caseConstructorName(c.values[vi], options);
						if (name != null) {
							bindPatternLocals(c.body);
							var body = unwrapReturn(c.body);
							var msg = switch (body.kind) {
								case EConst(ICString(s)): '"' + s + '"';
								case _: exprHooks.rawExpression(body);
							};
							setPair(out, name, msg);
						}
						vi = vi + 1;
					}
					ci = ci + 1;
				}
			case _:
		}
	}

	function collectCollapsedCase(stmts:Array<IrExpr>, options:Array<IrEnumCtor>, out:Array<KotlinStringMapEntry>):Void {
		if (options.length == 1 && options[0].args.length == 0 && stmts.length > 0) {
			var name = options[0].name;
			var last = stmts[stmts.length - 1];
			bindPatternLocals(last);
			var body = unwrapReturn(last);
			var msg = switch (stripDecorations(body).kind) {
				case EConst(ICString(s)): '"' + s + '"';
				case _: exprHooks.rawExpression(body);
			};
			setPair(out, name, msg);
			return;
		}
		if (stmts.length != 2) {
			return;
		}
		switch (stmts[0].kind) {
			case EVar(_, init) if (init != null):
				switch (stripDecorations(init).kind) {
					case EEnumParameter(_, _, ctorName, _):
						var oi = 0;
						while (oi < options.length) {
							if (options[oi].name == ctorName) {
								bindPatternLocals(stmts[0]);
								bindPatternLocals(stmts[1]);
								var body = unwrapReturn(stmts[1]);
								var msg = switch (body.kind) {
									case EConst(ICString(s)): '"' + s + '"';
									case _: exprHooks.rawExpression(body);
								};
								setPair(out, ctorName, msg);
							}
							oi = oi + 1;
						}
					case _:
				}
			case _:
		}
	}

	function bindPatternLocals(e:IrExpr):Void {
		switch (e.kind) {
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					bindPatternLocals(stmts[i]);
					i = i + 1;
				}
			case EVar(v, init) if (init != null):
				switch (stripDecorations(init).kind) {
					case EEnumParameter(_, enumFullName, ctorName, index):
						exprHooks.bindLocalName(v, exprHooks.payloadName(enumFullName, ctorName, index));
					case ELocal(source):
						var bound = exprHooks.boundNameOf(source);
						if (bound != null) {
							exprHooks.bindLocalName(v, bound);
						}
					case _:
				}
			case _:
		}
	}

	static function caseConstructorName(value:IrExpr, options:Array<IrEnumCtor>):Null<String> {
		return switch (value.kind) {
			case EEnumIndex(inner):
				caseConstructorName(inner, options);
			case EConst(ICInt(index)):
				var i = 0;
				while (i < options.length) {
					if (options[i].index == index) {
						return options[i].name;
					}
					i = i + 1;
				}
				null;
			case EField(_, fieldName, _):
				fieldName;
			case EEnumParameter(_, _, ctorName, _):
				ctorName;
			case _:
				null;
		};
	}

	// ------------------------------------------------------------------
	// Enums
	// ------------------------------------------------------------------

	public static function enumCtorTypeParamIndices(en:IrEnumDecl, ctor:IrEnumCtor):Array<Int> {
		if (en.typeParams.length == 0 || ctor.args.length == 0) {
			return [];
		}
		var used:Array<Int> = [];
		var pi = 0;
		while (pi < en.typeParams.length) {
			var tp = en.typeParams[pi];
			var found = false;
			var ai = 0;
			while (ai < ctor.args.length && !found) {
				if (typeUsesParam(ctor.args[ai].ty, tp.name, tp.ownerId)) {
					found = true;
				}
				ai = ai + 1;
			}
			if (found) {
				used.push(pi);
			}
			pi = pi + 1;
		}
		return used;
	}

	static function typeUsesParam(ty:IrType, name:String, ownerId:Int):Bool {
		return switch (ty) {
			case TParam(info): info.name == name && (ownerId == 0 || info.ownerId == 0 || info.ownerId == ownerId);
			case TNull(inner): typeUsesParam(inner, name, ownerId);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params):
				var i = 0;
				while (i < params.length) {
					if (typeUsesParam(params[i], name, ownerId)) return true;
					i = i + 1;
				}
				false;
			case TTypedef(_, _, params, target):
				var i = 0;
				while (i < params.length) {
					if (typeUsesParam(params[i], name, ownerId)) return true;
					i = i + 1;
				}
				typeUsesParam(target, name, ownerId);
			case TAbstract(_, params, repr):
				var i = 0;
				while (i < params.length) {
					if (typeUsesParam(params[i], name, ownerId)) return true;
					i = i + 1;
				}
				typeUsesParam(repr, name, ownerId);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (typeUsesParam(fields[i].ty, name, ownerId)) return true;
					i = i + 1;
				}
				false;
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					if (typeUsesParam(args[i].ty, name, ownerId)) return true;
					i = i + 1;
				}
				typeUsesParam(ret, name, ownerId);
			case _: false;
		};
	}

	public function enumDecl(en:IrEnumDecl):String {
		var sorted = PolicyQueries.sortedEnumCtors(en);
		if (PolicyQueries.isParameterlessEnum(en)) {
			var names:Array<String> = [];
			var i = 0;
			while (i < sorted.length) {
				names.push(sorted[i].name);
				i = i + 1;
			}
			var lines:Array<String> = [
				"enum class " + en.name + " {\n    " + names.join(",\n    ") + "\n}"
			];
			lines.push('fun compare${en.name}(a: ${en.name}, b: ${en.name}): Int = a.ordinal - b.ordinal');
			return lines.join("\n");
		}
		var hasTypeParams = en.typeParams.length > 0;
		var headerTypeParams = "";
		if (hasTypeParams) {
			var tpDecls:Array<String> = [];
			var pi = 0;
			while (pi < en.typeParams.length) {
				tpDecls.push("out " + en.typeParams[pi].name);
				pi = pi + 1;
			}
			headerTypeParams = "<" + tpDecls.join(", ") + ">";
		}
		var lines:Array<String> = ["sealed interface " + en.name + headerTypeParams + " {"];
		lines.push("    val ordinal: Int");
		var i = 0;
		while (i < sorted.length) {
			var o = sorted[i];
			var superType = en.name;
			var ctorTypeParams = "";
			if (hasTypeParams) {
				var usedIdx = enumCtorTypeParamIndices(en, o);
				if (usedIdx.length > 0) {
					var ctp:Array<String> = [];
					var ui = 0;
					while (ui < usedIdx.length) {
						ctp.push("out " + en.typeParams[usedIdx[ui]].name);
						ui = ui + 1;
					}
					ctorTypeParams = "<" + ctp.join(", ") + ">";
				}
				var superArgs:Array<String> = [];
				var pi = 0;
				while (pi < en.typeParams.length) {
					var isUsed = false;
					var ui = 0;
					while (ui < usedIdx.length) {
						if (usedIdx[ui] == pi) {
							isUsed = true;
							break;
						}
						ui = ui + 1;
					}
					superArgs.push(isUsed ? en.typeParams[pi].name : "Nothing");
					pi = pi + 1;
				}
				superType = en.name + "<" + superArgs.join(", ") + ">";
			}
			if (o.args.length == 0) {
				lines.push('    data object ${o.name} : ${superType} {');
				lines.push('        override val ordinal: Int get() = ${o.index}');
				lines.push('    }');
			} else {
				var params:Array<String> = [];
				var ai = 0;
				while (ai < o.args.length) {
					var arg = o.args[ai];
					params.push('val ${KotlinNameEscape.escape(arg.name)}: ${types.of(arg.ty)}');
					ai = ai + 1;
				}
				lines.push('    data class ${o.name}${ctorTypeParams}(${params.join(", ")}) : ${superType} {');
				lines.push('        override val ordinal: Int get() = ${o.index}');
				lines.push('    }');
			}
			i = i + 1;
		}
		lines.push("}");
		return lines.join("\n");
	}

	// ------------------------------------------------------------------
	// Typedefs
	// ------------------------------------------------------------------

	public function typedefDecl(def:IrTypedefDecl):String {
		return switch (def.target) {
			case TAnon(_, fields):
				var sorted = PolicyQueries.sortedAnonFields(fields);
				var fieldLines:Array<String> = [];
				var i = 0;
				while (i < sorted.length) {
					var f = sorted[i];
					fieldLines.push('    var ${KotlinNameEscape.escape(f.name)}: ${types.of(f.ty)}');
					i = i + 1;
				}
				var dataClassStr = "data class " + def.name + "(\n" + fieldLines.join(",\n") + "\n)";
				if (isStructKeyCandidate(sorted)) {
					var cmpLines:Array<String> = [
						'fun compare(a: ${def.name}, b: ${def.name}): Int {',
						"    if (a === b) return 0",
						"    var cmp = 0"
					];
					var fi = 0;
					while (fi < sorted.length) {
						var f = sorted[fi];
						var fn = KotlinNameEscape.escape(f.name);
						switch (IrQueries.follow(f.ty, view.symtab)) {
							case TInt(_) | TBool | TString:
								cmpLines.push('    cmp = a.$fn.compareTo(b.$fn)');
								cmpLines.push("    if (cmp != 0) return cmp");
							case TClass(fullName, _) if (fullName == "String"):
								cmpLines.push('    cmp = a.$fn.compareTo(b.$fn)');
								cmpLines.push("    if (cmp != 0) return cmp");
							case TTypedef(_, innerFullName, _, _):
								var innerMod = types.moduleOf(innerFullName);
								imports.requireType(innerMod, "compare");
								cmpLines.push('    cmp = compare(a.$fn, b.$fn)');
								cmpLines.push("    if (cmp != 0) return cmp");
							case _:
						}
						fi = fi + 1;
					}
					cmpLines.push("    return 0");
					cmpLines.push("}");
					dataClassStr + "\n\n" + cmpLines.join("\n");
				} else {
					dataClassStr;
				}
			case TTypedef(_, _, _, _) | TFn(_, _) | TClass(_, _) | TEnum(_, _) | TAbstract(_, _, _) | TTypeRef(_):
				'typealias ${def.name} = ${types.of(def.target)}';
			case _:
				"";
		};
	}

	// ------------------------------------------------------------------
	// Functions & Fields
	// ------------------------------------------------------------------

	function funcDecl(cls:IrClassDecl, entry:KotlinMethodEntry, isObject:Bool):Array<String> {
		exprHooks.resetLocalNames();
		var f = entry.field;
		var func = entry.func;
		var tableKind = sortedTableKind(cls);

		if (tableKind != "" && f.name == "size") {
			var ai = 0;
			while (ai < func.args.length) {
				exprHooks.reserveName(func.args[ai].name);
				ai = ai + 1;
			}
			var body = exprHooks.functionBody(cls, f, func, false);
			var out:Array<String> = ["    override val size: " + types.of(func.retTy) + " get() {"];
			var li = 0;
			while (li < body.length) {
				out.push("    " + body[li]);
				li = li + 1;
			}
			out.push("    }");
			return out;
		}

		var isIface = isInterfaceMethod(cls, f.name);
		if (isIface) {
			adoptInterfaceParamNames(cls, f.name, func.args);
		}
		var ai = 0;
		while (ai < func.args.length) {
			exprHooks.reserveName(func.args[ai].name);
			ai = ai + 1;
		}

		var argParts:Array<String> = [];
		var pi = 0;
		while (pi < func.args.length) {
			var paramArg = func.args[pi];
			var paramOverride:Null<IrType> = (!isIface && !KotlinType.isNullableType(paramArg.ty) && func.body != null && paramIsNullChecked(func.body, paramArg.id))
				? types.makeNullable(paramArg.ty)
				: null;
			argParts.push(parameterText(cls, f.name, pi, paramArg, !isIface, paramOverride));
			pi = pi + 1;
		}
		var retType = types.of(func.retTy);
		var mayWidenSafeCallReturn = !isIface;
		if (mayWidenSafeCallReturn && exprHooks.returnWidening(cls, f, func, mayWidenSafeCallReturn) && !KotlinType.isNullableType(func.retTy)) {
			retType = retType + "?";
		}
		var ret = retType == "Unit" ? "" : ": " + retType;

		var overridesAny = (f.name == "toString" || f.name == "hashCode") && func.args.length == 0;
		var overridesInjected = tableKind == "map" && f.name == "get";
		var overrideStr = (isIface || overridesAny || overridesInjected) ? "override " : "";
		var vis = overrideStr.length > 0
			? ""
			: (f.isPublic ? "" : (IrView.hasMeta(f.meta, ":allow") ? "" : "internal "));

		var methodParams = collectMethodTypeParams(cls, func);
		var genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + "> " : "";
		var head = '    ${vis}${overrideStr}fun ${genericStr}${KotlinNameEscape.escape(f.name)}(${argParts.join(", ")})$ret {';

		var assetPayload = extractAssetStringPayload(cls, f, func);
		if (assetPayload != null) {
			var assetIndex = emittedAssets.length;
			var fileName = cls.name + "__asset_" + Std.string(assetIndex) + ".txt";
			emittedAssets.push({path: "resources/" + fileName, content: assetPayload});
			var loaderExpr = 'checkNotNull(' + KotlinNameEscape.escape(cls.name)
				+ '::class.java.getResourceAsStream("/' + fileName
				+ '")) { "missing asset: ' + fileName
				+ '" }.bufferedReader(Charsets.UTF_8).use { it.readText() }';
			return [head, "        return " + loaderExpr, "    }"];
		}

		exprHooks.setDecodeBoundary(isReadOnlyArrayType(func.retTy));
		var body = exprHooks.functionBody(cls, f, func, mayWidenSafeCallReturn);
		exprHooks.setDecodeBoundary(false);

		var out:Array<String> = [head];
		var li = 0;
		while (li < body.length) {
			out.push("    " + body[li]);
			li = li + 1;
		}
		out.push("    }");
		return out;
	}

	static function extractAssetStringPayload(cls:IrClassDecl, f:IrField, func:IrFunc):Null<String> {
		if (!IrView.hasMeta(cls.meta, ":asset") || !f.isStatic || func.body == null) {
			return null;
		}
		var body = ExprNorm.stripWrap(func.body);
		var retExpr:Null<IrExpr> = switch (body.kind) {
			case EReturn(v): v;
			case EBlock(stmts) if (stmts.length == 1):
				switch (ExprNorm.stripWrap(stmts[0]).kind) {
					case EReturn(v): v;
					case _: null;
				}
			case _: null;
		};
		if (retExpr == null) {
			return null;
		}
		return switch (ExprNorm.stripWrap(retExpr).kind) {
			case EConst(ICString(s)): s;
			case _: null;
		};
	}

	function extractedFuncDecl(cls:IrClassDecl, entry:KotlinMethodEntry):Array<String> {
		exprHooks.resetLocalNames();
		var f = entry.field;
		var func = entry.func;
		var ai = 0;
		while (ai < func.args.length) {
			exprHooks.reserveName(func.args[ai].name);
			ai = ai + 1;
		}
		var isExtension = IrView.hasMeta(f.meta, ":extension");
		var firstArg = isExtension ? 1 : 0;
		var argParts:Array<String> = [];
		var pi = firstArg;
		while (pi < func.args.length) {
			var a = func.args[pi];
			var reg = defaultAt(cls, f.name, pi);
			var paramTy = reg != null ? defaultParameterType(reg, a.ty) : a.ty;
			var defaultText = reg != null ? " = " + exprHooks.defaultArgText(reg, paramTy) : "";
			argParts.push('${exprHooks.localName(a)}: ${types.of(paramTy)}$defaultText');
			pi = pi + 1;
		}
		var retType = types.of(func.retTy);
		var ret = retType == "Unit" ? "" : ": " + retType;
		var vis = memberVisibility(f, false);
		var methodParams = collectMethodTypeParams(cls, func);
		var genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + "> " : "";
		var receiver = isExtension && func.args.length > 0 ? types.of(func.args[0].ty) + "." : "";
		var head = '${vis}fun ${genericStr}${receiver}${KotlinNameEscape.escape(f.name)}(${argParts.join(", ")})$ret {';
		if (isExtension && func.args.length > 0) {
			exprHooks.bindLocalName(func.args[0], "this");
		}
		exprHooks.setDecodeBoundary(isReadOnlyArrayType(func.retTy));
		var body = exprHooks.functionBody(cls, f, func, true);
		exprHooks.setDecodeBoundary(false);
		var out:Array<String> = [head];
		var li = 0;
		while (li < body.length) {
			out.push(body[li]);
			li = li + 1;
		}
		out.push("}");
		return out;
	}

	public function flushEntryDecl(cls:IrClassDecl, entry:KotlinMethodEntry):Array<String> {
		exprHooks.resetLocalNames();
		var body = exprHooks.functionBody(cls, entry.field, entry.func, true);
		var out:Array<String> = ['    fun ${KotlinNameEscape.escape(entry.field.name)}() {'];
		var li = 0;
		while (li < body.length) {
			out.push("    " + body[li]);
			li = li + 1;
		}
		out.push("    }");
		return out;
	}

	public function testFuncDecl(cls:IrClassDecl, entry:KotlinMethodEntry):Array<String> {
		exprHooks.resetLocalNames();
		var f = entry.field;
		var func = entry.func;
		var modName = moduleOf(cls);
		var id = modName + "." + f.name;
		var desc:Null<String> = null;
		var meta = IrView.findMeta(f.meta, ":test");
		if (meta != null && meta.params.length > 0 && meta.params[0] != "") {
			desc = meta.params[0];
		}
		var runnerName = desc != null ? id + ": " + desc : id;
		var runtimePackage = imports.requireRuntimeImportName("test module " + modName);
		imports.require(runtimePackage + ".test.Test");
		state.markShimUsed("std.Test");

		if (isTestExcluded(f, "kotlin")) {
			return [
				KotlinTestMeta.annotationUsage,
				'    fun ${KotlinNameEscape.escape(f.name)}() {',
				'        Test.recordNotApplicable("${escapeKotlinString(id)}", "${escapeKotlinString(runnerName)}")',
				"    }"
			];
		}

		var resultParams = KotlinType.stdResultParams(func.retTy, view.symtab);
		if (resultParams != null) {
			imports.requireBoringResult();
			var resType = types.of(func.retTy);
			exprHooks.setTestRunnerLambda(false);
			var body = exprHooks.functionBody(cls, f, func, true);
			var out:Array<String> = [
				KotlinTestMeta.annotationUsage,
				'    fun ${KotlinNameEscape.escape(f.name)}() {',
				'        Test.run("${escapeKotlinString(id)}", "${escapeKotlinString(runnerName)}") {',
				'            fun __boring_test_body(): $resType {'
			];
			var li = 0;
			while (li < body.length) {
				out.push("                " + body[li]);
				li = li + 1;
			}
			out.push("            }");
			out.push("            when (val __boring_test_res = __boring_test_body()) {");
			out.push("                is BoringResult.Err<*> -> Test.fail(__boring_test_res.error.toString())");
			out.push("                is BoringResult.Ok<*> -> Unit");
			out.push("            }");
			out.push("        }");
			out.push("    }");
			return out;
		}

		exprHooks.setTestRunnerLambda(true);
		var body = exprHooks.functionBody(cls, f, func, true);
		exprHooks.setTestRunnerLambda(false);
		var out:Array<String> = [
			KotlinTestMeta.annotationUsage,
			'    fun ${KotlinNameEscape.escape(f.name)}() {',
			'        Test.run("${escapeKotlinString(id)}", "${escapeKotlinString(runnerName)}") {'
		];
		var li = 0;
		while (li < body.length) {
			out.push("            " + body[li]);
			li = li + 1;
		}
		out.push("        }");
		out.push("    }");
		return out;
	}

	function objectVarDecl(v:KotlinVarEntry, cls:IrClassDecl):Array<String> {
		var field = v.field;
		if (v.isStatic && PolicyQueries.isFunctionType(field.ty, view.symtab)) {
			return staticFunctionVarDecl(cls, v);
		}
		if (v.isStatic && IrView.hasMeta(field.meta, ":dataTable")) {
			var table = view.getModuleDataTable(moduleOf(cls), field.name);
			if (table != null) {
				return chunkedDataTableDecl(field.name, table);
			}
		}
		if (v.isStatic) {
			var init = field.init;
			var nullInitialized = false;
			if (init != null) {
				switch (init.kind) {
					case EConst(ICNull):
						nullInitialized = !KotlinType.isNullableType(field.ty) && isNullableReferenceType(field.ty);
					case _:
				}
			}
			if (nullInitialized) {
				state.registerNullInitializedField(moduleOf(cls) + ":" + field.name);
			}
			var vis = memberVisibility(field, false);
			if (init == null) {
				var type0 = types.of(field.ty);
				if (!field.isFinal && !StringTools.endsWith(type0, "?")) {
					return ['    ${vis}lateinit var ${KotlinNameEscape.escape(field.name)}: $type0'];
				}
				var nullableType0 = StringTools.endsWith(type0, "?") ? type0 : type0 + "?";
				return ['    ${vis}val ${KotlinNameEscape.escape(field.name)}: $nullableType0 = null'];
			}
			var intLitValues = extractLargeIntArrayLiteral(init, 2000);
			if (intLitValues != null) {
				return chunkedIntArrayDecl(field.name, intLitValues);
			}
			var rawInit = isNonEmptyArrayLiteral(init) && isReadOnlyArrayType(field.ty)
				? exprHooks.rawArrayExpression(init, "listOf")
				: exprHooks.rawExpression(init);
			var isConst = field.isFinal && isConstField(field) && isKotlinConstAllowed(field.ty) && isKotlinConstExpr(init);
			if (isConst) {
				vis = (field.isPublic || IrView.hasMeta(field.meta, ":allow") || IrView.hasMeta(field.meta, "allow")) ? "" : "private ";
			}
			var kw = isConst ? "const val" : (field.isFinal ? "val" : "var");
			var initStr = exprHooks.isIntOrLongType(init.ty) && exprHooks.isFloatType(field.ty)
				? (isPlainIntText(rawInit) ? exprHooks.constValFloatLiteral(rawInit) : "(" + rawInit + ").toDouble()")
				: rawInit;
			var typeText = nullInitialized ? types.of(field.ty) + "?" : types.of(field.ty);
			var decl = '    $vis$kw ${KotlinNameEscape.escape(field.name)}: $typeText = $initStr';
			var renames = isConst ? [] : accessorRenameAnnotations(staticMemberNames(cls), field.name);
			renames.push(decl);
			return renames;
		}
		return ['    val ${KotlinNameEscape.escape(field.name)}: ${types.of(field.ty)}'];
	}

	function chunkedDataTableDecl(fieldName:String, table:IrDataTable):Array<String> {
		return chunkedIntArrayDecl(fieldName, table.intValues);
	}

	function extractLargeIntArrayLiteral(init:IrExpr, minSize:Int):Null<Array<Int>> {
		return switch (ExprNorm.stripWrap(init).kind) {
			case EArrayDecl(elems) if (elems.length > minSize):
				var out:Array<Int> = [];
				var i = 0;
				while (i < elems.length) {
					switch (ExprNorm.stripWrap(elems[i]).kind) {
						case EConst(ICInt(v)):
							out.push(v);
						case _:
							return null;
					}
					i = i + 1;
				}
				out;
			case _:
				null;
		};
	}

	function chunkedIntArrayDecl(fieldName:String, intValues:Array<Int>):Array<String> {
		var formatted:Array<String> = [];
		var i = 0;
		while (i < intValues.length) {
			var x = intValues[i];
			formatted.push((x >= 0 && x <= 9) ? Std.string(x) : "0x" + StringTools.hex(x).toLowerCase());
			i = i + 1;
		}
		var chunk = 2000;
		var name = KotlinNameEscape.escape(fieldName);
		if (formatted.length > chunk) {
			var lines:Array<String> = ['    val $name: MutableList<Int> = build$name()'];
			lines.push('    private fun build$name(): MutableList<Int> {');
			lines.push('        val a = IntArray(${formatted.length})');
			var nChunks = Std.int(Math.ceil(formatted.length / chunk));
			var c = 0;
			while (c < nChunks) {
				lines.push('        fill${name}$c(a)');
				c = c + 1;
			}
			lines.push("        return a.toMutableList()");
			lines.push("    }");
			var c2 = 0;
			while (c2 < nChunks) {
				lines.push('    private fun fill${name}$c2(a: IntArray) {');
				var start = c2 * chunk;
				var end = Std.int(Math.min(start + chunk, formatted.length));
				var idx = start;
				while (idx < end) {
					lines.push('        a[$idx] = ${formatted[idx]}');
					idx = idx + 1;
				}
				lines.push("    }");
				c2 = c2 + 1;
			}
			return lines;
		}
		var rows:Array<String> = [];
		var pos = 0;
		while (pos < formatted.length) {
			var end = Std.int(Math.min(pos + 8, formatted.length));
			rows.push("        " + formatted.slice(pos, end).join(", "));
			pos = end;
		}
		return ['    val $name = mutableListOf(\n' + rows.join(",\n") + "\n    )"];
	}

	function topLevelFieldDecl(cls:IrClassDecl, v:KotlinVarEntry):Array<String> {
		var field = v.field;
		if (!isConstField(field) || field.init == null) {
			ctx.error("@:topLevel static field requires a compile-time constant initializer", field.span);
			return [];
		}
		var owner = moduleOf(cls) + ":" + field.name;
		var key = (cls.pack.length == 0 ? "" : cls.pack.join(".") + ".") + field.name;
		var existing = state.getTopLevelConstOwner(key);
		if (existing == null) {
			state.setTopLevelConstOwner(key, owner);
		} else if (existing != owner) {
			ctx.error("duplicate top-level declaration " + key + " from " + existing + " and " + owner, field.span);
		}
		var rawInit = exprHooks.rawExpression(field.init);
		var initStr = exprHooks.isIntOrLongType(field.init.ty) && exprHooks.isFloatType(field.ty)
			? exprHooks.constValFloatLiteral(rawInit)
			: rawInit;
		var isConst = field.init != null && isKotlinConstAllowed(field.ty) && isKotlinConstExpr(field.init);
		var kw = isConst ? "const val" : "val";
		var vis = (field.isPublic || IrView.hasMeta(field.meta, ":allow") || IrView.hasMeta(field.meta, "allow")) ? "" : "private ";
		return ['${vis}$kw ${KotlinNameEscape.escape(field.name)}: ${types.of(field.ty)} = $initStr'];
	}

	function staticFunctionVarDecl(cls:IrClassDecl, v:KotlinVarEntry):Array<String> {
		var field = v.field;
		if (field.init == null) {
			ctx.error("static function fields require initializers", field.span);
			return [];
		}
		return [
			'    val ${KotlinNameEscape.escape(field.name)}: ${types.of(field.ty)} = ${exprHooks.preparedInitializer(cls, field, field.init)}'
		];
	}

	function classVarDecl(v:KotlinVarEntry, methodNames:Array<String>):Array<String> {
		var field = v.field;
		var kw = field.isFinal ? "val" : "var";
		var vis = memberVisibility(field, false);
		var initStr = "";
		var lateStr = "";
		if (field.init != null) {
			initStr = " = " + exprHooks.rawExpression(field.init);
		} else {
		switch (IrQueries.follow(field.ty, view.symtab)) {
			case TInt(_):
				initStr = " = 0";
			case TClass(fullName, _) if (fullName == "haxe.io.BytesBuffer"):
				imports.requireType(types.moduleOf(fullName), "BytesBuffer");
				initStr = " = BytesBuffer()";
			case _:
				if (KotlinType.isNullableType(field.ty)) {
					initStr = " = null";
				} else if (!field.isFinal && acceptsLateinit(field.ty)) {
					lateStr = "lateinit ";
				} else if (!field.isFinal) {
					var defLit = defaultLiteralForType(field.ty);
					if (defLit != null) {
						initStr = " = " + defLit;
					}
				}
		}
		}
		var renames = accessorRenameAnnotations(methodNames, field.name, !field.isFinal);
		renames.push('    ${vis}${lateStr}${kw} ${KotlinNameEscape.escape(field.name)}: ${types.of(field.ty)}$initStr');
		return renames;
	}

	function buildPrimaryConstructor(
		cls:IrClassDecl,
		ctor:KotlinMethodEntry,
		varFields:Array<KotlinVarEntry>,
		ctorAssigned:Array<String>
	):String {
		if (ctor.func.args.length == 0) {
			return "";
		}
		var params:Array<String> = [];
		var i = 0;
		while (i < ctor.func.args.length) {
			var a = ctor.func.args[i];
			var isField = false;
			var isFinal = true;
			var isPublic = false;
			var fieldType:Null<IrType> = null;
			var vi = 0;
			while (vi < varFields.length) {
				if (varFields[vi].field.name == a.name) {
					isField = true;
					isFinal = varFields[vi].field.isFinal;
					isPublic = varFields[vi].field.isPublic;
					fieldType = varFields[vi].field.ty;
					break;
				}
				vi = vi + 1;
			}
			var boundary = (isField
				&& fieldType != null
				&& !KotlinType.isNullableType(fieldType)
				&& KotlinType.isNullableType(a.ty)
				&& defaultAt(cls, ctor.field.name, i) == null)
				|| (isField && ctorAssigned.indexOf(a.name) >= 0);
			var accessorClash = isField && !boundary && declaresAccessorNamed(cls, a.name);
			var privateField = isField && !boundary && !isPublic;
			var prefix = isField && !boundary
				? (accessorClash && !privateField ? "@JvmField " : "")
					+ (privateField ? "private " : "")
					+ (isFinal ? "val " : "var ")
				: "";
			var typeOverride = isField && !boundary && fieldType != null
				&& KotlinType.isNullableType(a.ty) && !KotlinType.isNullableType(fieldType)
				? fieldType
				: null;
			var pText = parameterText(cls, ctor.field.name, i, a, true, typeOverride);
			params.push(prefix + pText);
			i = i + 1;
		}
		return "(" + params.join(", ") + ")";
	}

	function recordCopyDecl(
		cls:IrClassDecl,
		ctor:KotlinMethodEntry,
		classParams:String,
		varFields:Array<KotlinVarEntry>
	):Array<String> {
		var params:Array<String> = [];
		var args:Array<String> = [];
		var i = 0;
		while (i < ctor.func.args.length) {
			var a = ctor.func.args[i];
			var fieldType:Null<IrType> = null;
			var vi = 0;
			while (vi < varFields.length) {
				if (!varFields[vi].isStatic && varFields[vi].field.name == a.name) {
					fieldType = varFields[vi].field.ty;
					break;
				}
				vi = vi + 1;
			}
			var typeOverride = fieldType;
			var name = exprHooks.localName(a);
			var paramTy = parameterKotlinType(cls, ctor.field.name, i, a.ty, typeOverride);
			var paramTyText = types.of(paramTy);
			var ctorTy = parameterKotlinType(cls, ctor.field.name, i, a.ty, null);
			var ctorTyText = types.of(ctorTy);
			params.push(name + ": " + paramTyText + " = this." + name);
			var argExpr = name;
			if (StringTools.startsWith(paramTyText, "List<") && StringTools.startsWith(ctorTyText, "MutableList<")) {
				var pNull = StringTools.endsWith(paramTyText, "?");
				var cNull = StringTools.endsWith(ctorTyText, "?");
				if (pNull && cNull) {
					argExpr = name + "?.toMutableList()";
				} else if (pNull && !cNull) {
					argExpr = name + "!!.toMutableList()";
				} else {
					argExpr = name + ".toMutableList()";
				}
			}
			args.push(argExpr);
			i = i + 1;
		}
		return ["    fun copy(" + params.join(", ") + "): " + cls.name + classParams + " = " + cls.name + "(" + args.join(", ") + ")"];
	}

	function paramIsNullChecked(body:IrExpr, paramId:Int):Bool {
		var found = false;
		var passedUnchecked = false;
		function isTargetParam(e:IrExpr):Bool {
			return switch (ExprNorm.stripWrap(e).kind) {
				case ELocal(v): v.id == paramId;
				case _: false;
			};
		}
		function isNullLit(e:IrExpr):Bool {
			return switch (ExprNorm.stripWrap(e).kind) {
				case EConst(ICNull): true;
				case _: false;
			};
		}
		function isNotNullCond(cond:IrExpr):Bool {
			return switch (ExprNorm.stripWrap(cond).kind) {
				case EBinOp(BONotEq, lhs, rhs):
					(isTargetParam(lhs) && isNullLit(rhs)) || (isTargetParam(rhs) && isNullLit(lhs));
				case _: false;
			};
		}
		function walk(node:IrExpr, narrowed:Bool):Void {
			switch (node.kind) {
				case EFunction(_):
					return;
				case EBinOp(BOEq | BONotEq, lhs, rhs):
					if ((isTargetParam(lhs) && isNullLit(rhs)) || (isTargetParam(rhs) && isNullLit(lhs))) {
						found = true;
						return;
					}
				case EIf(cond, thenB, elseB):
					walk(cond, narrowed);
					walk(thenB, narrowed || isNotNullCond(cond));
					if (elseB != null) {
						walk(elseB, narrowed);
					}
					return;
				case ECall(callee, args):
					walk(callee, narrowed);
					var ai = 0;
					while (ai < args.length) {
						if (!narrowed && isTargetParam(args[ai])) {
							passedUnchecked = true;
						}
						walk(args[ai], narrowed);
						ai = ai + 1;
					}
					return;
				case ENew(_, _, args):
					var ai = 0;
					while (ai < args.length) {
						if (!narrowed && isTargetParam(args[ai])) {
							passedUnchecked = true;
						}
						walk(args[ai], narrowed);
						ai = ai + 1;
					}
					return;
				case _:
			}
			ExprNorm.iterChildren(node, function(ch) { walk(ch, narrowed); });
		}
		walk(body, false);
		return found && !passedUnchecked;
	}

	function parameterKotlinType(cls:IrClassDecl, fieldName:String, argIndex:Int, rawTy:IrType, ?typeOverride:Null<IrType>):IrType {
		var reg = defaultAt(cls, fieldName, argIndex);
		var paramTy = typeOverride != null ? typeOverride : (reg != null ? defaultParameterType(reg, rawTy) : rawTy);
		if (reg != null && !KotlinType.isNullableType(paramTy)) {
			switch (reg) {
				case DAVNull:
					paramTy = types.makeNullable(paramTy);
				case _:
			}
		}
		return paramTy;
	}

	function parameterText(cls:IrClassDecl, fieldName:String, argIndex:Int, a:IrVar, emitDefault:Bool, ?typeOverride:Null<IrType>):String {
		var reg = defaultAt(cls, fieldName, argIndex);
		var effTy = parameterKotlinType(cls, fieldName, argIndex, a.ty, typeOverride);
		var defaultText = if (reg != null && emitDefault) {
			" = " + exprHooks.defaultArgText(reg, effTy);
		} else if (emitDefault && KotlinType.isNullableType(effTy)) {
			" = null";
		} else if (emitDefault && cls.ctor != null && fieldName == cls.ctor.name) {
			var inferred = inferFactoryCtorDefault(cls, a.name, argIndex, switch (cls.ctor.kind) {
				case IFKMethod(fn): fn.args.length;
				case _: -1;
			});
			var inferredText = inferred != null && exprHooks.isFloatType(effTy) && isPlainIntText(inferred)
				? exprHooks.constValFloatLiteral(inferred)
				: inferred;
			inferredText != null ? " = " + inferredText : "";
		} else {
			"";
		};
		var rawName = exprHooks.localName(a);
		var renderedName = sortedTableFieldName(cls, rawName);
		return renderedName + ": " + types.of(effTy) + defaultText;
	}

	function inferFactoryCtorDefault(cls:IrClassDecl, argName:String, argIndex:Int, argCount:Int):Null<String> {
		if (argCount < 0) {
			return null;
		}
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (sf.name == "create") {
				switch (sf.kind) {
					case IFKMethod(fn) if (fn.args.length == argCount && fn.args[argIndex].name == argName && fn.body != null):
						var isNullableParam = switch (IrQueries.follow(fn.args[argIndex].ty, view.symtab)) {
							case TNull(_): true;
							case _: false;
						};
						if (isNullableParam) {
							var found = findNullFallbackInBody(fn.body, argName);
							if (found != null) {
								return found;
							}
						}
					case _:
				}
			}
			si = si + 1;
		}
		return null;
	}

	function findNullFallbackInBody(body:IrExpr, argName:String):Null<String> {
		var cur = unwrapDeclMeta(body);
		switch (cur.kind) {
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					var st = unwrapDeclMeta(stmts[i]);
					switch (st.kind) {
						case EVar(_, init) if (init != null):
							var fallback = matchNullFallbackExpr(unwrapDeclMeta(init), argName);
							if (fallback != null) {
								return fallback;
							}
						case EReturn(retVal) if (retVal != null):
							var rCur = unwrapDeclMeta(retVal);
							switch (rCur.kind) {
								case ECall(_, callArgs) if (callArgs.length == 1):
									rCur = unwrapDeclMeta(callArgs[0]);
								case _:
							}
							switch (rCur.kind) {
								case ENew(_, _, newArgs):
									var ni = 0;
									while (ni < newArgs.length) {
										var fallback = matchNullFallbackExpr(unwrapDeclMeta(newArgs[ni]), argName);
										if (fallback != null) {
											return fallback;
										}
										ni = ni + 1;
									}
								case _:
							}
						case _:
					}
					i = i + 1;
				}
			case _:
		}
		return null;
	}

	function ctorBodyNullFallback(ctor:KotlinMethodEntry, argName:String):Null<String> {
		if (ctor.func.body == null) {
			return null;
		}
		var body = unwrapDeclMeta(ctor.func.body);
		var stmts = switch (body.kind) {
			case EBlock(list): list;
			case _: [body];
		};
		var i = 0;
		while (i < stmts.length) {
			var s = unwrapDeclMeta(stmts[i]);
			switch (s.kind) {
				case EBinOp(BOAssign, lhs, rhs):
					var isThisField = switch (unwrapDeclMeta(lhs).kind) {
						case EField(target, fName, _) if (fName == argName):
							switch (unwrapDeclMeta(target).kind) {
								case EConst(ICThis): true;
								case _: false;
							}
						case _: false;
					};
					if (isThisField) {
						var fb = matchNullFallbackExpr(unwrapDeclMeta(rhs), argName);
						if (fb != null) {
							return fb;
						}
					}
				case _:
			}
			i = i + 1;
		}
		return null;
	}

	function matchNullFallbackExpr(e:IrExpr, argName:String):Null<String> {
		return switch (e.kind) {
			case EIf(cond, thenE, elseE) if (elseE != null):
				var c = unwrapDeclMeta(cond);
				switch (c.kind) {
					case EBinOp(BOEq, l, r):
						if (((isLocalNamed(l, argName) && isNullConst(r)) || (isNullConst(l) && isLocalNamed(r, argName)))
							&& isLocalNamed(elseE, argName) && isSafeCtorDefaultExpr(thenE)) {
							exprHooks.rawExpression(unwrapDeclMeta(thenE));
						} else {
							null;
						}
					case EBinOp(BONotEq, l, r):
						if (((isLocalNamed(l, argName) && isNullConst(r)) || (isNullConst(l) && isLocalNamed(r, argName)))
							&& isLocalNamed(thenE, argName) && isSafeCtorDefaultExpr(elseE)) {
							exprHooks.rawExpression(unwrapDeclMeta(elseE));
						} else {
							null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	static function isPlainIntText(s:String):Bool {
		if (s.length == 0) {
			return false;
		}
		var i = s.charAt(0) == "-" ? 1 : 0;
		if (i >= s.length) {
			return false;
		}
		while (i < s.length) {
			var ch = s.charCodeAt(i);
			if (ch == null || ch < 48 || ch > 57) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function unwrapDeclMeta(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: return cur;
			}
		}
	}

	static function isLocalNamed(e:IrExpr, name:String):Bool {
		return switch (unwrapDeclMeta(e).kind) {
			case ELocal(v): v.name == name;
			case _: false;
		};
	}

	static function isNullConst(e:IrExpr):Bool {
		return switch (unwrapDeclMeta(e).kind) {
			case EConst(ICNull): true;
			case _: false;
		};
	}

	static function isSafeCtorDefaultExpr(e:IrExpr):Bool {
		var cur = unwrapDeclMeta(e);
		return switch (cur.kind) {
			case EConst(_): true;
			case EField(target, _, _):
				switch (unwrapDeclMeta(target).kind) {
					case ETypeExpr(_): true;
					case _: false;
				}
			case ETypeExpr(_): true;
			case ENew(_, _, newArgs) if (newArgs.length == 0): true;
			case EUnOp(_, _, inner): isSafeCtorDefaultExpr(inner);
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Validation & Helpers
	// ------------------------------------------------------------------

	function validateAbiCollisions(cls:IrClassDecl, funcFields:Array<KotlinMethodEntry>):Void {
		var seen:Array<KotlinStringMapEntry> = [];
		var i = 0;
		while (i < funcFields.length) {
			var f = funcFields[i];
			var paramParts:Array<String> = [];
			var ai = 0;
			while (ai < f.func.args.length) {
				paramParts.push(jvmErasure(f.func.args[ai].ty));
				ai = ai + 1;
			}
			var sig = (f.field.isStatic ? "static" : "instance") + ":" + f.field.name + "(" + paramParts.join("") + ")";
			var symbol = cls.name + "." + f.field.name;
			var existing = findPair(seen, sig);
			if (existing != null) {
				ctx.error("ABI collision: " + existing + " and " + symbol + " share JVM signature " + sig, f.field.span);
			} else {
				seen.push({key: sig, value: symbol});
			}
			i = i + 1;
		}
	}

	function jvmErasure(t:Null<IrType>):String {
		if (t == null) {
			return "Ljava/lang/Object;";
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TInt(_): "I";
			case TFloat(_): "F";
			case TBool: "Z";
			case TVoid: "V";
			case TString: "Ljava/lang/String;";
			case TNull(inner): jvmErasure(inner);
			case TAbstract(fullName, params, underlying):
				switch (fullName) {
					case "Int", "StdTypes.Int": "I";
					case "Float", "StdTypes.Float": "F";
					case "Bool", "StdTypes.Bool": "Z";
					case "Void", "StdTypes.Void": "V";
					case "Null", "StdTypes.Null" if (params.length == 1): jvmErasure(params[0]);
					case _: jvmErasure(underlying);
				}
			case TClass(fullName, params):
				if (fullName == "String") {
					"Ljava/lang/String;";
				} else if (fullName == "Array" && params.length > 0) {
					var e = jvmErasure(params[0]);
					(e == "I" || e == "F" || e == "Z") ? "[" + e : "Ljava/util/List;";
				} else {
					"L" + StringTools.replace(fullName, ".", "/") + ";";
				}
			case TEnum(fullName, _):
				"L" + StringTools.replace(fullName, ".", "/") + ";";
			case _:
				"Ljava/lang/Object;";
		};
	}

	function acceptsLateinit(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TClass(_, _), TInterface(_, _), TEnum(_, _), TFn(_, _): true;
			case TAbstract(fullName, _, underlying):
				switch (fullName) {
					case "Int" | "StdTypes.Int" | "Float" | "StdTypes.Float" | "Bool" | "StdTypes.Bool" | "Void" | "StdTypes.Void" | "haxe.Int64" | "Null" | "StdTypes.Null":
						false;
					case _:
						acceptsLateinit(underlying);
				}
			case _:
				false;
		};
	}

	function isNullableReferenceType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TClass(_, _), TInterface(_, _), TString, TEnum(_, _), TFn(_, _): true;
			case TAbstract(fullName, _, _):
				fullName != "Null" && fullName != "StdTypes.Null"
				&& fullName != "Int" && fullName != "StdTypes.Int"
				&& fullName != "Float" && fullName != "StdTypes.Float"
				&& fullName != "Bool" && fullName != "StdTypes.Bool";
			case _: false;
		};
	}

	function collectClassMembers(cls:IrClassDecl, varFields:Array<KotlinVarEntry>, funcFields:Array<KotlinMethodEntry>):Void {
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(func): funcFields.push({field: cls.ctor, func: func});
				case IFKVar(_, _):
			}
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			switch (f.kind) {
				case IFKVar(_, _): varFields.push({field: f, isStatic: f.isStatic});
				case IFKMethod(func): funcFields.push({field: f, func: func});
			}
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			var s = cls.statics[si];
			switch (s.kind) {
				case IFKVar(_, _): varFields.push({field: s, isStatic: true});
				case IFKMethod(func): funcFields.push({field: s, func: func});
			}
			si = si + 1;
		}
	}

	function collectMethodTypeParams(cls:IrClassDecl, func:IrFunc):Array<String> {
		var skip:Array<String> = [];
		var pi = 0;
		while (pi < cls.typeParams.length) {
			skip.push(cls.typeParams[pi].name);
			pi = pi + 1;
		}
		var found:Array<String> = [];
		var ordered:Array<String> = [];
		collectTypeParamsInto(func.retTy, skip, found, ordered);
		var ai = 0;
		while (ai < func.args.length) {
			collectTypeParamsInto(func.args[ai].ty, skip, found, ordered);
			ai = ai + 1;
		}
		if (func.body != null) {
			collectOrderedTypeParams(func.body, found, ordered);
		}
		var rendered:Array<String> = [];
		var fi = 0;
		while (fi < found.length) {
			var name = found[fi];
			rendered.push(ordered.indexOf(name) >= 0 ? name + " : Comparable<" + name + ">" : name);
			fi = fi + 1;
		}
		return rendered;
	}

	function collectOrderedTypeParams(e:IrExpr, candidateNames:Array<String>, ordered:Array<String>):Void {
		if (candidateNames.length == 0) {
			return;
		}
		switch (e.kind) {
			case EBinOp(op, lhs, rhs):
				switch (op) {
					case BOLt | BOLtEq | BOGt | BOGtEq:
						markOrderedParam(lhs.ty, candidateNames, ordered);
						markOrderedParam(rhs.ty, candidateNames, ordered);
					case _:
				}
				collectOrderedTypeParams(lhs, candidateNames, ordered);
				collectOrderedTypeParams(rhs, candidateNames, ordered);
			case EUnOp(_, _, inner):
				collectOrderedTypeParams(inner, candidateNames, ordered);
			case EField(target, _, _):
				collectOrderedTypeParams(target, candidateNames, ordered);
			case EArray(target, index):
				collectOrderedTypeParams(target, candidateNames, ordered);
				collectOrderedTypeParams(index, candidateNames, ordered);
			case ECall(callee, args):
				collectOrderedTypeParams(callee, candidateNames, ordered);
				var i = 0;
				while (i < args.length) {
					collectOrderedTypeParams(args[i], candidateNames, ordered);
					i = i + 1;
				}
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					collectOrderedTypeParams(args[i], candidateNames, ordered);
					i = i + 1;
				}
			case EFunction(fn):
				if (fn.body != null) {
					collectOrderedTypeParams(fn.body, candidateNames, ordered);
				}
			case EVar(_, init):
				if (init != null) {
					collectOrderedTypeParams(init, candidateNames, ordered);
				}
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					collectOrderedTypeParams(stmts[i], candidateNames, ordered);
					i = i + 1;
				}
			case EIf(cond, thenB, elseB):
				collectOrderedTypeParams(cond, candidateNames, ordered);
				collectOrderedTypeParams(thenB, candidateNames, ordered);
				if (elseB != null) {
					collectOrderedTypeParams(elseB, candidateNames, ordered);
				}
			case ESwitch(subject, cases, defaultBody, _):
				collectOrderedTypeParams(subject, candidateNames, ordered);
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					var vi = 0;
					while (vi < c.values.length) {
						collectOrderedTypeParams(c.values[vi], candidateNames, ordered);
						vi = vi + 1;
					}
					collectOrderedTypeParams(c.body, candidateNames, ordered);
					ci = ci + 1;
				}
				if (defaultBody != null) {
					collectOrderedTypeParams(defaultBody, candidateNames, ordered);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				collectOrderedTypeParams(startExpr, candidateNames, ordered);
				collectOrderedTypeParams(endExpr, candidateNames, ordered);
				collectOrderedTypeParams(body, candidateNames, ordered);
			case EWhile(cond, body, _):
				collectOrderedTypeParams(cond, candidateNames, ordered);
				collectOrderedTypeParams(body, candidateNames, ordered);
			case ETry(body, catches):
				collectOrderedTypeParams(body, candidateNames, ordered);
				var ci = 0;
				while (ci < catches.length) {
					collectOrderedTypeParams(catches[ci].body, candidateNames, ordered);
					ci = ci + 1;
				}
			case EReturn(val):
				if (val != null) {
					collectOrderedTypeParams(val, candidateNames, ordered);
				}
			case EThrow(val):
				collectOrderedTypeParams(val, candidateNames, ordered);
			case ECast(inner, _, _):
				collectOrderedTypeParams(inner, candidateNames, ordered);
			case EArrayDecl(elements):
				var i = 0;
				while (i < elements.length) {
					collectOrderedTypeParams(elements[i], candidateNames, ordered);
					i = i + 1;
				}
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectOrderedTypeParams(fields[i].expr, candidateNames, ordered);
					i = i + 1;
				}
			case EMeta(_, inner):
				collectOrderedTypeParams(inner, candidateNames, ordered);
			case EEnumIndex(inner):
				collectOrderedTypeParams(inner, candidateNames, ordered);
			case EEnumParameter(inner, _, _, _):
				collectOrderedTypeParams(inner, candidateNames, ordered);
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
		}
	}

	function markOrderedParam(t:Null<IrType>, candidateNames:Array<String>, ordered:Array<String>):Void {
		if (t == null) {
			return;
		}
		switch (IrQueries.follow(t, view.symtab)) {
			case TParam(info):
				if (candidateNames.indexOf(info.name) >= 0 && ordered.indexOf(info.name) < 0) {
					ordered.push(info.name);
				}
			case _:
		}
	}

	static function hasNumericConstraint(constraints:Array<IrType>):Bool {
		var i = 0;
		while (i < constraints.length) {
			switch (constraints[i]) {
				case TFloat(_) | TInt(_):
					return true;
				case TAbstract(fullName, _, _):
					if (fullName == "Float" || fullName == "StdTypes.Float" || fullName == "Int" || fullName == "StdTypes.Int") {
						return true;
					}
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	static function collectTypeParamsInto(t:Null<IrType>, skip:Array<String>, found:Array<String>, ordered:Array<String>):Void {
		if (t == null) {
			return;
		}
		switch (t) {
			case TParam(info):
				if (skip.indexOf(info.name) < 0 && found.indexOf(info.name) < 0) {
					found.push(info.name);
				}
				if (skip.indexOf(info.name) < 0 && ordered.indexOf(info.name) < 0 && hasNumericConstraint(info.constraints)) {
					ordered.push(info.name);
				}
			case TNull(inner):
				collectTypeParamsInto(inner, skip, found, ordered);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TAbstract(_, params, _) | TTypedef(_, _, params, _):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsInto(params[i], skip, found, ordered);
					i = i + 1;
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					collectTypeParamsInto(args[i].ty, skip, found, ordered);
					i = i + 1;
				}
				collectTypeParamsInto(ret, skip, found, ordered);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectTypeParamsInto(fields[i].ty, skip, found, ordered);
					i = i + 1;
				}
			case TTypeRef(target):
				collectTypeParamsInto(target, skip, found, ordered);
			case TVoid | TBool | TInt(_) | TFloat(_) | TString | TError:
		}
	}

	function isInterfaceMethod(cls:IrClassDecl, name:String):Bool {
		return inheritsInterfaceMethod(cls, name);
	}

	function inheritsInterfaceMethod(cls:IrClassDecl, name:String):Bool {
		var i = 0;
		while (i < cls.interfaces.length) {
			switch (cls.interfaces[i]) {
				case TInterface(fullName, _) | TClass(fullName, _):
					var iface = view.getClass(fullName);
					if (iface != null && interfaceDeclaresMethod(iface, name)) {
						return true;
					}
				case _:
			}
			i = i + 1;
		}
		if (cls.superClass == null) {
			return false;
		}
		return switch (cls.superClass) {
			case TClass(parentFullName, _):
				var parent = view.getClass(parentFullName);
				parent != null && inheritsInterfaceMethod(parent, name);
			case _: false;
		};
	}

	function interfaceDeclaresMethod(iface:IrClassDecl, name:String):Bool {
		var i = 0;
		while (i < iface.fields.length) {
			if (iface.fields[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		var pi = 0;
		while (pi < iface.interfaces.length) {
			switch (iface.interfaces[pi]) {
				case TInterface(fullName, _) | TClass(fullName, _):
					var parent = view.getClass(fullName);
					if (parent != null && interfaceDeclaresMethod(parent, name)) {
						return true;
					}
				case _:
			}
			pi = pi + 1;
		}
		return false;
	}

	function adoptInterfaceParamNames(cls:IrClassDecl, methodName:String, args:Array<IrVar>):Void {
		var ii = 0;
		while (ii < cls.interfaces.length) {
			switch (cls.interfaces[ii]) {
				case TInterface(fullName, _) | TClass(fullName, _):
					var iface = view.getClass(fullName);
					if (iface != null) {
						var fi = 0;
						while (fi < iface.fields.length) {
							var f = iface.fields[fi];
							if (f.name == methodName) {
								switch (f.kind) {
									case IFKMethod(ifaceFunc):
										var ai = 0;
										while (ai < args.length && ai < ifaceFunc.args.length) {
											if (ifaceFunc.args[ai].name != args[ai].name) {
												exprHooks.adoptParamName(args[ai], ifaceFunc.args[ai].name);
											}
											ai = ai + 1;
										}
										return;
									case _:
								}
							}
							fi = fi + 1;
						}
					}
				case _:
			}
			ii = ii + 1;
		}
	}

	function hasGetterPropertyInInterface(cls:IrClassDecl, name:String):Bool {
		var i = 0;
		while (i < cls.interfaces.length) {
			switch (cls.interfaces[i]) {
				case TInterface(fullName, _) | TClass(fullName, _):
					var iface = view.getClass(fullName);
					if (iface != null) {
						var fi = 0;
						while (fi < iface.fields.length) {
							if (iface.fields[fi].name == name && isGetterOnlyProperty(iface.fields[fi])) {
								return true;
							}
							fi = fi + 1;
						}
					}
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	function declaresAccessorNamed(cls:IrClassDecl, fieldName:String):Bool {
		if (fieldName.length == 0) {
			return false;
		}
		var cap = fieldName.charAt(0).toUpperCase() + fieldName.substr(1);
		var g = "get" + cap;
		var s = "set" + cap;
		var iz = "is" + cap;
		var cur:Null<IrClassDecl> = cls;
		while (cur != null) {
			var i = 0;
			while (i < cur.fields.length) {
				var n = cur.fields[i].name;
				if (n == g || n == s || n == iz) {
					return true;
				}
				i = i + 1;
			}
			var next:Null<IrClassDecl> = null;
			if (cur.superClass != null) {
				switch (cur.superClass) {
					case TClass(parentFullName, _):
						next = view.getClass(parentFullName);
					case _:
				}
			}
			cur = next;
		}
		return false;
	}

	function accessorRenameAnnotations(methodNames:Array<String>, fieldName:String, isMutable:Bool = true):Array<String> {
		var cap = fieldName.charAt(0).toUpperCase() + fieldName.substr(1);
		var lines:Array<String> = [];
		if (methodNames.indexOf("get" + cap) >= 0) {
			lines.push('    @get:JvmName("get_' + fieldName + '")');
		}
		if (isMutable && methodNames.indexOf("set" + cap) >= 0) {
			lines.push('    @set:JvmName("set_' + fieldName + '")');
		}
		return lines;
	}

	function defaultLiteralForType(ty:IrType):Null<String> {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TBool: "false";
			case TInt(_): "0";
			case TFloat(_): FloatPrecision.isF32(ctx) ? "0.0f" : "0.0";
			case TString: '""';
			case _: null;
		};
	}

	function isSynthesizedRecordToString(cls:IrClassDecl, entry:KotlinMethodEntry):Bool {
		if (!(IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)
			&& entry.field.name == "toString"
			&& IrView.hasMeta(entry.field.meta, ":recordMember"))) {
			return false;
		}
		if (hasHashMapCtorParam(cls)) {
			return false;
		}
		return constructorOrderMatchesFieldOrder(cls);
	}

	function hasHashMapCtorParam(cls:IrClassDecl):Bool {
		if (cls.ctor == null) {
			return false;
		}
		var args = switch (cls.ctor.kind) {
			case IFKMethod(func): func.args;
			case _: return false;
		};
		var i = 0;
		while (i < args.length) {
			var ft = findFieldType(cls, args[i].name);
			if (ft != null) {
				switch (IrQueries.follow(ft, view.symtab)) {
					case TClass(fullName, params) if (fullName == "std.HashMap" && params.length == 2):
						return true;
					case _:
				}
			}
			i = i + 1;
		}
		return false;
	}

	static function constructorOrderMatchesFieldOrder(cls:IrClassDecl):Bool {
		if (cls.ctor == null) {
			return true;
		}
		var args = switch (cls.ctor.kind) {
			case IFKMethod(func): func.args;
			case _: return true;
		};
		var last = -1;
		var ai = 0;
		while (ai < args.length) {
			var pos = -1;
			var fi = 0;
			while (fi < cls.fields.length) {
				if (cls.fields[fi].name == args[ai].name) {
					pos = cls.fields[fi].span.start;
					break;
				}
				fi = fi + 1;
			}
			if (pos >= 0) {
				if (pos < last) {
					return false;
				}
				last = pos;
			}
			ai = ai + 1;
		}
		return true;
	}

	function isSortedTable(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TClass(fullName, _): fullName == "std.SortedMap" || fullName == "std.SortedSet";
			case _: false;
		};
	}

	function isReadOnlyArrayType(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TAbstract(fullName, _, _): fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case _: false;
		};
	}

	function isStructKeyCandidate(fields:Array<IrAnonField>):Bool {
		if (fields.length == 0) {
			return false;
		}
		var i = 0;
		while (i < fields.length) {
			var ok = switch (IrQueries.follow(fields[i].ty, view.symtab)) {
				case TInt(_), TBool, TString: true;
				case TClass(fullName, _): fullName == "String";
				case TTypedef(_, _, _, _): true;
				case _: false;
			};
			if (!ok) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function defaultAt(cls:IrClassDecl, fieldName:String, argIndex:Int):Null<DefaultArgValue> {
		if (defaultArgs == null) {
			return null;
		}
		var defs = defaultArgs.findDefaults(cls.fullName, fieldName);
		if (defs != null && argIndex >= 0 && argIndex < defs.length && defs[argIndex] != null) {
			return defs[argIndex];
		}
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)) {
			return interfaceDefaultAt(cls, fieldName, argIndex);
		}
		return null;
	}

	function interfaceDefaultAt(iface:IrClassDecl, fieldName:String, argIndex:Int):Null<DefaultArgValue> {
		if (defaultArgs == null) {
			return null;
		}
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(impl) if (!IrTypeUtil.hasFlag(impl.metaFlags, DeclMetaFlags.INTERFACE) && classImplementsInterface(impl, iface.fullName)):
						var defs = defaultArgs.findDefaults(impl.fullName, fieldName);
						if (defs != null && argIndex >= 0 && argIndex < defs.length && defs[argIndex] != null) {
							return defs[argIndex];
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return null;
	}

	function classImplementsInterface(cls:IrClassDecl, ifaceFullName:String):Bool {
		var ii = 0;
		while (ii < cls.interfaces.length) {
			switch (cls.interfaces[ii]) {
				case TInterface(fn, _) | TClass(fn, _):
					if (fn == ifaceFullName) {
						return true;
					}
					var parent = view.getClass(fn);
					if (parent != null && classImplementsInterface(parent, ifaceFullName)) {
						return true;
					}
				case _:
			}
			ii = ii + 1;
		}
		return false;
	}

	function defaultParameterType(reg:DefaultArgValue, fallback:IrType):IrType {
		return switch (reg) {
			case DAVNull: types.makeNullable(fallback);
			case _: fallback;
		};
	}

	static function sortedTableKind(cls:IrClassDecl):String {
		var mod = moduleOf(cls);
		if (!KotlinImports.isResidentModule(mod)) {
			return "";
		}
		return switch (cls.name) {
			case "SortedMapTable": "map";
			case "SortedSetTable": "set";
			case _: "";
		};
	}

	static function sortedTableFieldName(cls:IrClassDecl, name:String):String {
		if (sortedTableKind(cls) == "") {
			return name;
		}
		return switch (name) {
			case "keys": "_keys";
			case "values": "_values";
			case _: name;
		};
	}

	static function sortedMapInterfaceMembers():Array<String> {
		return [
			"    override val keys: Set<K> = object : AbstractSet<K>() {",
			"        override val size: Int get() = this@SortedMapTable.size",
			"        override fun contains(element: K): Boolean = this@SortedMapTable.containsKey(element)",
			"        override fun iterator(): Iterator<K> = object : Iterator<K> {",
			"            private var index = 0",
			"            override fun hasNext(): Boolean = index < this@SortedMapTable.size",
			"            override fun next(): K = this@SortedMapTable.keyAt(index++)",
			"        }",
			"    }",
			"",
			"    override val values: Collection<V> = object : AbstractCollection<V>() {",
			"        override val size: Int get() = this@SortedMapTable.size",
			"        override fun contains(element: V): Boolean = this@SortedMapTable.containsValue(element)",
			"        override fun iterator(): Iterator<V> = object : Iterator<V> {",
			"            private var index = 0",
			"            override fun hasNext(): Boolean = index < this@SortedMapTable.size",
			"            override fun next(): V = this@SortedMapTable.valueAt(index++)",
			"        }",
			"    }",
			"",
			"    override val entries: Set<Map.Entry<K, V>> = object : AbstractSet<Map.Entry<K, V>>() {",
			"        override val size: Int get() = this@SortedMapTable.size",
			"        override fun iterator(): Iterator<Map.Entry<K, V>> = object : Iterator<Map.Entry<K, V>> {",
			"            private var index = 0",
			"            override fun hasNext(): Boolean = index < this@SortedMapTable.size",
			"            override fun next(): Map.Entry<K, V> {",
			"                val i = index++",
			"                val k = this@SortedMapTable.keyAt(i)",
			"                val v = this@SortedMapTable.valueAt(i)",
			"                return object : Map.Entry<K, V> {",
			"                    override val key: K get() = k",
			"                    override val value: V get() = v",
			"                }",
			"            }",
			"        }",
			"    }",
			"",
			"    override fun isEmpty(): Boolean = this._keys.isEmpty()",
			"    override fun containsKey(key: K): Boolean = this.locate(key) >= 0",
			"    override fun containsValue(value: V): Boolean = this._values.contains(value)"
		];
	}

	static function sortedSetInterfaceMembers():Array<String> {
		return [
			"    override fun isEmpty(): Boolean = this._keys.isEmpty()",
			"    override fun contains(element: K): Boolean = this.locate(element) >= 0",
			"    override fun containsAll(elements: Collection<K>): Boolean = elements.all { this.contains(it) }",
			"    override fun iterator(): Iterator<K> = object : Iterator<K> {",
			"        private var index = 0",
			"        override fun hasNext(): Boolean = index < this@SortedSetTable.size",
			"        override fun next(): K = this@SortedSetTable.at(index++)",
			"    }"
		];
	}

	function allCtorArgsPromoted(
		cls:IrClassDecl,
		ctor:KotlinMethodEntry,
		varFields:Array<KotlinVarEntry>
	):Bool {
		if (ctor.func.args.length == 0) {
			return false;
		}
		var i = 0;
		while (i < ctor.func.args.length) {
			var a = ctor.func.args[i];
			var found = false;
			var vi = 0;
			while (vi < varFields.length) {
				var v = varFields[vi];
				if (v.field.name == a.name) {
					found = true;
					var boundary = !KotlinType.isNullableType(v.field.ty)
						&& KotlinType.isNullableType(a.ty)
						&& defaultAt(cls, ctor.field.name, i) == null;
					if (boundary) {
						return false;
					}
					break;
				}
				vi = vi + 1;
			}
			if (!found) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function isRedundantPromotedInitLine(line:String, promotedFields:Array<String>):Bool {
		var trimmed = StringTools.trim(line);
		if (!StringTools.startsWith(trimmed, "this.")) {
			return false;
		}
		var i = 0;
		while (i < promotedFields.length) {
			var esc = KotlinNameEscape.escape(promotedFields[i]);
			if (trimmed == "this." + esc + " = " + esc) {
				return true;
			}
			if (trimmed == "this." + esc + " = if (" + esc + " == null) null else " + esc
				|| trimmed == "this." + esc + " = (if (" + esc + " == null) null else " + esc + ")") {
				return true;
			}
			var parenPrefix = "this." + esc + " = (if (" + esc + " == null) ";
			var parenSuffix = " else " + esc + ")";
			if (StringTools.startsWith(trimmed, parenPrefix) && StringTools.endsWith(trimmed, parenSuffix)) {
				return true;
			}
			var barePrefix = "this." + esc + " = if (" + esc + " == null) ";
			var bareSuffix = " else " + esc;
			if (StringTools.startsWith(trimmed, barePrefix) && StringTools.endsWith(trimmed, bareSuffix)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function ctorInitBlock(body:Array<String>, promotedFields:Array<String>):Array<String> {
		var kept:Array<String> = [];
		var i = 0;
		while (i < body.length) {
			if (!isRedundantPromotedInitLine(body[i], promotedFields)) {
				kept.push(body[i]);
			}
			i = i + 1;
		}
		if (kept.length == 0) {
			return [];
		}
		var out:Array<String> = ["    init {"];
		var j = 0;
		while (j < kept.length) {
			out.push(kept[j]);
			j = j + 1;
		}
		out.push("    }");
		return out;
	}

	static function memberVisibility(field:IrField, isOverride:Bool):String {
		if (isOverride || field.isPublic || IrView.hasMeta(field.meta, ":allow")) {
			return "";
		}
		return "internal ";
	}

	static function isTopLevelMarked(field:IrField):Bool {
		return IrView.hasMeta(field.meta, "topLevel") || IrView.hasMeta(field.meta, "extension")
			|| IrView.hasMeta(field.meta, ":topLevel") || IrView.hasMeta(field.meta, ":extension");
	}

	static function isTopLevelFieldMarked(field:IrField):Bool {
		return IrView.hasMeta(field.meta, "topLevel") || IrView.hasMeta(field.meta, ":topLevel");
	}

	static function isGetterOnlyProperty(field:IrField):Bool {
		return IrView.hasMeta(field.meta, ":getterOnly");
	}

	static function isFlushEntry(entry:KotlinMethodEntry):Bool {
		return entry.field.isStatic && entry.field.name == "flush" && entry.func.args.length == 0;
	}

	static function isConstField(field:IrField):Bool {
		return switch (field.kind) {
			case IFKVar(_, isConst): isConst;
			case IFKMethod(_): false;
		};
	}

	function isKotlinConstAllowed(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TBool, TInt(_), TFloat(_), TString: true;
			case TClass("String", _): true;
			case _: false;
		};
	}

	static function isKotlinConstExpr(e:IrExpr):Bool {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EConst(ICInt(_)) | EConst(ICFloat(_)) | EConst(ICBool(_)) | EConst(ICString(_)):
				true;
			case EUnOp(UONeg, _, inner):
				isKotlinConstExpr(inner);
			case EBinOp(op, lhs, rhs):
				switch (op) {
					case BOAdd | BOSub | BOMul | BODiv | BOMod | BOShl | BOShr | BOUShr | BOAnd | BOOr | BOXor:
						isKotlinConstExpr(lhs) && isKotlinConstExpr(rhs);
					case _:
						false;
				}
			case _:
				false;
		};
	}

	static function isNonEmptyArrayLiteral(e:IrExpr):Bool {
		return switch (e.kind) {
			case EArrayDecl(elems): elems.length > 0;
			case _: false;
		};
	}

	static function isAllStatic(varFields:Array<KotlinVarEntry>, funcFields:Array<KotlinMethodEntry>):Bool {
		var vi = 0;
		while (vi < varFields.length) {
			if (!varFields[vi].isStatic) {
				return false;
			}
			vi = vi + 1;
		}
		var fi = 0;
		while (fi < funcFields.length) {
			if (funcFields[fi].field.name == "new" || !funcFields[fi].field.isStatic) {
				return false;
			}
			fi = fi + 1;
		}
		return true;
	}

	static function findConstructor(funcFields:Array<KotlinMethodEntry>):Null<KotlinMethodEntry> {
		return findMethodByName(funcFields, "new");
	}

	static function findMethodByName(funcFields:Array<KotlinMethodEntry>, name:String):Null<KotlinMethodEntry> {
		var i = 0;
		while (i < funcFields.length) {
			if (funcFields[i].field.name == name) {
				return funcFields[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function findFieldType(cls:IrClassDecl, name:String):Null<IrType> {
		var i = 0;
		while (i < cls.fields.length) {
			if (cls.fields[i].name == name) {
				return cls.fields[i].ty;
			}
			i = i + 1;
		}
		return null;
	}

	static function findArgIndexByName(args:Array<IrVar>, name:String):Int {
		var i = 0;
		while (i < args.length) {
			if (args[i].name == name) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	static function hasInstanceGetter(funcFields:Array<KotlinMethodEntry>, fieldName:String):Bool {
		var wanted = "get_" + fieldName;
		var i = 0;
		while (i < funcFields.length) {
			if (!funcFields[i].field.isStatic && funcFields[i].field.name == wanted) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function hasInstanceSetter(funcFields:Array<KotlinMethodEntry>, fieldName:String):Bool {
		var wanted = "set_" + fieldName;
		var i = 0;
		while (i < funcFields.length) {
			if (!funcFields[i].field.isStatic && funcFields[i].field.name == wanted) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isComputedGetterOnlyField(
		field:IrField,
		funcFields:Array<KotlinMethodEntry>,
		constructorArgNames:Array<String>,
		ctorAssigned:Array<String>
	):Bool {
		if (field.isStatic) {
			return false;
		}
		return switch (field.kind) {
			case IFKVar(_, _):
				field.init == null
					&& hasInstanceGetter(funcFields, field.name)
					&& !hasInstanceSetter(funcFields, field.name)
					&& constructorArgNames.indexOf(field.name) < 0
					&& ctorAssigned.indexOf(field.name) < 0;
			case IFKMethod(_):
				false;
		};
	}

	static function recordShapeCtor(ctor:KotlinMethodEntry, varFields:Array<KotlinVarEntry>):Bool {
		var ai = 0;
		while (ai < ctor.func.args.length) {
			var found = false;
			var vi = 0;
			while (vi < varFields.length) {
				if (!varFields[vi].isStatic && varFields[vi].field.name == ctor.func.args[ai].name) {
					found = true;
					break;
				}
				vi = vi + 1;
			}
			if (!found) {
				return false;
			}
			ai = ai + 1;
		}
		return true;
	}

	static function declaresCopyMember(instanceFuncs:Array<KotlinMethodEntry>, varFields:Array<KotlinVarEntry>):Bool {
		var fi = 0;
		while (fi < instanceFuncs.length) {
			if (instanceFuncs[fi].field.name == "copy") {
				return true;
			}
			fi = fi + 1;
		}
		var vi = 0;
		while (vi < varFields.length) {
			if (!varFields[vi].isStatic && varFields[vi].field.name == "copy") {
				return true;
			}
			vi = vi + 1;
		}
		return false;
	}

	static function staticMemberNames(cls:IrClassDecl):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < cls.statics.length) {
			out.push(cls.statics[i].name);
			i = i + 1;
		}
		return out;
	}

	static function kotlinOperatorName(field:IrField):Null<String> {
		var meta = IrView.findMeta(field.meta, ":op");
		if (meta == null || meta.params.length == 0) {
			return null;
		}
		return switch (meta.params[0]) {
			case "A + B": "plus";
			case "A - B": "minus";
			case "A * B": "times";
			case "A / B": "div";
			case "A % B": "rem";
			case "A == B" | "A != B": "equals";
			case "A < B" | "A <= B" | "A > B" | "A >= B": "compareTo";
			case "-A": "unaryMinus";
			case "+A": "unaryPlus";
			case _: null;
		};
	}

	static function isTestExcluded(field:IrField, target:String):Bool {
		var meta = IrView.findMeta(field.meta, ":test");
		if (meta == null) {
			return false;
		}
		var i = 0;
		while (i < meta.params.length) {
			if (meta.params[i] == "except:" + target) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function exprContainsThrow(e:IrExpr):Bool {
		return switch (e.kind) {
			case EThrow(_): true;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprContainsThrow(stmts[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EIf(c, t, el):
				exprContainsThrow(c) || exprContainsThrow(t) || (el != null && exprContainsThrow(el));
			case EWhile(c, b, _):
				exprContainsThrow(c) || exprContainsThrow(b);
			case ERangeFor(_, s, en, b):
				exprContainsThrow(s) || exprContainsThrow(en) || exprContainsThrow(b);
			case ETry(b, _):
				exprContainsThrow(b);
			case EMeta(_, inner):
				exprContainsThrow(inner);
			case _: false;
		};
	}

	static function stripDecorations(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case ECast(inner, _, _) | EMeta(_, inner):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	static function unwrapReturn(e:IrExpr):IrExpr {
		return switch (e.kind) {
			case EReturn(r) if (r != null): unwrapReturn(r);
			case EBlock(stmts) if (stmts.length > 0): unwrapReturn(stmts[stmts.length - 1]);
			case _: e;
		};
	}

	static function withExtracted(extractedParts:Array<String>, classPart:String):String {
		return extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
	}

	static function moduleOf(cls:IrClassDecl):String {
		var dot = cls.fullName.lastIndexOf(".");
		return dot < 0 ? cls.fullName : cls.fullName.substr(0, dot);
	}

	static function escapeKotlinString(s:String):String {
		var out = new StringBuf();
		var i = 0;
		while (i < s.length) {
			var c = s.charAt(i);
			if (c == '"') {
				out.add('\\"');
			} else if (c == "\\") {
				out.add("\\\\");
			} else if (c == "\n") {
				out.add("\\n");
			} else if (c == "\r") {
				out.add("\\r");
			} else if (c == "\t") {
				out.add("\\t");
			} else if (c == "$") {
				out.add("\\$");
			} else {
				out.add(c);
			}
			i = i + 1;
		}
		return out.toString();
	}

	static function sortMethodsBySpan(items:Array<KotlinMethodEntry>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b].field.span.start > cur.field.span.start) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}

	static function setPair(table:Array<KotlinStringMapEntry>, key:String, value:String):Void {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				table[i].value = value;
				return;
			}
			i = i + 1;
		}
		table.push({key: key, value: value});
	}

	static function findPair(table:Array<KotlinStringMapEntry>, key:String):Null<String> {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				return table[i].value;
			}
			i = i + 1;
		}
		return null;
	}
}

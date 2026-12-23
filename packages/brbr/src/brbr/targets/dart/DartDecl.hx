package brbr.targets.dart;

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
import brbr.passes.EnumQueryPass;
import brbr.passes.ExprNorm;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;
import brbr.targets.dart.DartComparisonPlan.DartComparisonOp;
import brbr.targets.dart.DartComparisonPlan.DartRecordComparisonPlan;

/**
 * Constructor emission pieces returned by DartExprHooks.constructorParts.
 */
typedef DartConstructorParts = {
	formalFields:Array<{paramName:String, fieldName:String}>,
	fieldInits:Array<String>,
	superCall:Null<String>,
	body:Array<String>
}

/**
 * Callback interface supplied by Wave 3B's DartExpr so DartDecl compiles
 * standalone in Wave 3A with zero dependencies on an unmigrated DartExpr.
 */
typedef DartExprHooks = {
	rawExpression:IrExpr->String,
	topLevelStatements:IrExpr->String,
	functionBody:(IrClassDecl, IrField, IrFunc, Int)->Array<String>,
	constructorParts:(IrClassDecl, IrField, IrFunc)->DartConstructorParts,
	valueTypeConstructorBody:(IrClassDecl, IrField, IrFunc)->Array<String>,
	valueTypeFunctionBody:(IrClassDecl, IrField, IrFunc, String)->Array<String>,
	coalescedBodyFields:(IrClassDecl, Array<DartMethodEntry>)->Array<String>,
	assignScopedLocalNames:IrFunc->Void,
	parameterName:(IrVar, String)->String,
	localName:IrVar->String,
	bindLocalName:(IrVar, String)->Void,
	reserveName:String->Void,
	reserveTopLevelName:String->Void,
	intToFloatText:String->String
}

typedef DartMethodEntry = {
	field:IrField,
	func:IrFunc
}

typedef DartVarEntry = {
	field:IrField,
	isStatic:Bool
}

typedef DartExtensionEntry = {
	cls:IrClassDecl,
	entry:DartMethodEntry
}

typedef DartExtensionGroup = {
	receiverType:String,
	entries:Array<DartExtensionEntry>
}

typedef DartStructTypedefEntry = {
	signature:String,
	module:String,
	name:String,
	def:IrTypedefDecl
}

typedef DartRepresentationEntry = {
	key:String,
	fieldName:String
}

/**
 * Declaration lowering: classes, interfaces, value types (extension types),
 * variant sealed enums, value enums, and record typedefs for Dart.
 *
 * One DartDecl instance owns all per-module emission state (imports, types,
 * top-level claimed names, grouped extensions, struct typedef registry, and
 * expression hooks).
 */
class DartDecl {
	public final imports:DartImports;
	public final types:DartType;
	public final view:IrView;
	public final ctx:CompileContext;

	final exprHooks:DartExprHooks;
	final defaultArgs:Null<DefaultArgPass>;
	final enumQueries:Null<EnumQueryPass>;
	final isExtensionFallbackFn:Null<(IrClassDecl, String)->Bool>;
	final keepStaticsClassFn:Null<IrClassDecl->Bool>;

	final topLevelNames:Array<String>;
	final extensionGroups:Array<DartExtensionGroup>;
	final structTypedefs:Array<DartStructTypedefEntry>;
	final representationFields:Array<DartRepresentationEntry>;
	public final emittedAssets:Array<{path:String, content:String}>;
	var seqEqualsNeeded:Bool;

	/** Builtin Dart type names a member cannot carry without shadowing the type. */
	public static final builtinTypeNames:Array<String> = [
		"bool", "int", "double", "num", "String", "List", "Map", "Set", "Object", "dynamic", "Function"
	];

	static final dartKeywords:Array<String> = [
		"abstract", "as", "assert", "async", "await", "base", "break", "case", "catch", "class", "const", "continue",
		"covariant", "default", "deferred", "do", "dynamic", "else", "enum", "export", "extends", "extension", "external",
		"factory", "false", "final", "finally", "for", "function", "get", "hide", "if", "implements", "import", "in",
		"interface", "is", "late", "library", "mixin", "new", "null", "on", "operator", "part", "required", "rethrow",
		"return", "sealed", "set", "show", "static", "super", "switch", "sync", "this", "throw", "true", "try", "typedef",
		"var", "void", "when", "while", "with", "yield"
	];

	public function new(
		selfModule:String,
		view:IrView,
		ctx:CompileContext,
		exprHooks:DartExprHooks,
		?defaultArgs:DefaultArgPass,
		?enumQueries:EnumQueryPass,
		?isExtensionFallbackFn:(IrClassDecl, String)->Bool,
		?keepStaticsClassFn:IrClassDecl->Bool,
		?sharedStructTypedefs:Array<DartStructTypedefEntry>
	) {
		this.view = view;
		this.ctx = ctx;
		this.exprHooks = exprHooks;
		this.defaultArgs = defaultArgs != null ? defaultArgs : DefaultArgPass.lastPass;
		this.enumQueries = enumQueries != null ? enumQueries : EnumQueryPass.lastPass;
		this.isExtensionFallbackFn = isExtensionFallbackFn;
		this.keepStaticsClassFn = keepStaticsClassFn;

		this.topLevelNames = [];
		this.extensionGroups = [];
		this.structTypedefs = sharedStructTypedefs != null ? sharedStructTypedefs : [];
		this.representationFields = [];
		this.emittedAssets = [];
		this.seqEqualsNeeded = false;

		this.imports = new DartImports(selfModule, ctx);
		this.types = new DartType(imports, view, ctx, lookupStructByFields);
	}

	/** Whether this module references any runtime-package symbol. */
	public function usesRuntime():Bool {
		return imports.usesRuntime();
	}

	/** Whether this module references any test-host symbol. */
	public function usesRuntimeTest():Bool {
		return imports.usesRuntimeTest();
	}

	/** Whether this module needs the private list-equality helper. */
	public function needsSeqEquals():Bool {
		return seqEqualsNeeded;
	}

	public function topLevelStatements(e:IrExpr):String {
		return exprHooks.topLevelStatements(e);
	}

	public function rawExpression(e:IrExpr):String {
		return exprHooks.rawExpression(e);
	}

	// ------------------------------------------------------------------
	// Struct typedef registry (instance-based)
	// ------------------------------------------------------------------

	public function registerStructTypedef(def:IrTypedefDecl):Void {
		switch (def.target) {
			case TAnon(_, fields):
				var sig = structureSignature(fields);
				var modName = types.moduleOf(def.fullName);
				var isAnon = StringTools.startsWith(def.name, "AnonStruct_");
				var i = 0;
				while (i < structTypedefs.length) {
					var existing = structTypedefs[i];
					if (existing.signature == sig) {
						if (!isAnon && StringTools.startsWith(existing.name, "AnonStruct_")) {
							structTypedefs[i] = {signature: sig, module: modName, name: def.name, def: def};
						}
						return;
					}
					i = i + 1;
				}
				structTypedefs.push({signature: sig, module: modName, name: def.name, def: def});
			case _:
		}
	}

	public function lookupStructByFields(fields:Array<IrAnonField>):Null<{module:String, name:String}> {
		var sig = structureSignature(fields);
		var i = 0;
		while (i < structTypedefs.length) {
			if (structTypedefs[i].signature == sig) {
				return {module: structTypedefs[i].module, name: structTypedefs[i].name};
			}
			i = i + 1;
		}
		return null;
	}

	public static function structureSignature(fields:Array<IrAnonField>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			parts.push(fields[i].name + ":" + sigType(fields[i].ty));
			i = i + 1;
		}
		sortStrings(parts);
		return parts.join(";");
	}

	static function sigType(t:IrType):String {
		return switch (t) {
			case TFn(args, ret):
				var ap:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					ap.push((args[i].isOptional ? "?" : "") + sigType(args[i].ty));
					i = i + 1;
				}
				"fn(" + ap.join(",") + ")->" + sigType(ret);
			case TNull(inner):
				sigType(inner) + "?";
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				sigType(params[0]) + "?";
			case TTypeRef(target):
				sigType(target);
			case TClass(fullName, params):
				if (params.length == 0) {
					fullName;
				} else {
					var pp:Array<String> = [];
					var i = 0;
					while (i < params.length) {
						pp.push(sigType(params[i]));
						i = i + 1;
					}
					fullName + "<" + pp.join(",") + ">";
				}
			case _:
				IrTypeUtil.formatCanonical(t);
		};
	}

	// ------------------------------------------------------------------
	// Extension block grouping
	// ------------------------------------------------------------------

	public function extensionPlaceholder(receiverType:String):String {
		return "\u0001dart-extension:" + receiverType + "\u0001";
	}

	public function groupExtensions(cls:IrClassDecl, receiverType:String, funcs:Array<DartMethodEntry>):Null<String> {
		var group = findExtensionGroup(receiverType);
		if (group == null) {
			var entries:Array<DartExtensionEntry> = [];
			var i = 0;
			while (i < funcs.length) {
				entries.push({cls: cls, entry: funcs[i]});
				i = i + 1;
			}
			extensionGroups.push({receiverType: receiverType, entries: entries});
			return extensionPlaceholder(receiverType);
		}
		var i = 0;
		while (i < funcs.length) {
			group.entries.push({cls: cls, entry: funcs[i]});
			i = i + 1;
		}
		return null;
	}

	public function renderExtensionBlocks(body:String):String {
		var out = body;
		var i = 0;
		while (i < extensionGroups.length) {
			var g = extensionGroups[i];
			var placeholder = extensionPlaceholder(g.receiverType);
			if (out.indexOf(placeholder) >= 0) {
				out = StringTools.replace(out, placeholder, extensionDeclGroup(g.receiverType, g.entries).join("\n"));
			}
			i = i + 1;
		}
		return out;
	}

	// ------------------------------------------------------------------
	// Classes & Interfaces
	// ------------------------------------------------------------------

	public function classDecl(moduleName:String, cls:IrClassDecl):String {
		var varFields:Array<DartVarEntry> = [];
		var funcFields:Array<DartMethodEntry> = [];
		collectClassMembers(cls, varFields, funcFields);

		var vi = 0;
		while (vi < varFields.length) {
			imports.reserveName(dartMemberName(varFields[vi].field));
			vi = vi + 1;
		}
		var fi = 0;
		while (fi < funcFields.length) {
			imports.reserveName(dartMemberName(funcFields[fi].field));
			fi = fi + 1;
		}
		var gi = 0;
		while (gi < funcFields.length) {
			var f = funcFields[gi].field;
			if (StringTools.startsWith(f.name, "get_")) {
				var propName = f.name.substring(4);
				var cf = findInstanceField(cls, propName);
				if (cf != null && isGetterOnlyProperty(cf)) {
					imports.reserveName(propName);
				}
			}
			gi = gi + 1;
		}

		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)) {
			var lines:Array<String> = ["abstract class " + cls.name + classParamsOf(cls) + " {"];
			var mi = 0;
			while (mi < funcFields.length) {
				var entry = funcFields[mi];
				var getterProp = interfaceGetterOnlyProperty(cls, entry.field);
				if (getterProp != null) {
					lines.push("  " + types.of(entry.func.retTy) + " get " + dartInterfaceMemberName(getterProp) + ";");
				} else {
					lines.push("  " + methodSignature(cls, entry) + ";");
				}
				mi = mi + 1;
			}
			lines.push("}");
			return lines.join("\n");
		}

		var depth = PolicyQueries.exceptionDepth(cls, view.symtab);
		if (cls.superClass != null && depth == 0) {
			var parentPath = switch (cls.superClass) {
				case TClass(fullName, _): fullName;
				case _: IrTypeUtil.formatCanonical(cls.superClass);
			};
			ctx.error("super class has no Dart lowering in the subset: " + parentPath, cls.span);
		}

		var extractedFuncs:Array<DartMethodEntry> = [];
		var ordinaryFuncs:Array<DartMethodEntry> = [];
		var efi = 0;
		while (efi < funcFields.length) {
			var m = funcFields[efi];
			if (isMarkedStatic(m.field) || m.field.isStatic) {
				var name = dartMemberName(m.field);
				exprHooks.reserveTopLevelName(name);
				imports.reserveName(name);
			}
			var fallback = isExtensionFallbackFn != null && isExtensionFallbackFn(cls, m.field.name);
			if (isMarkedStatic(m.field) && !fallback) {
				extractedFuncs.push(m);
			} else {
				ordinaryFuncs.push(m);
			}
			efi = efi + 1;
		}

		var extractedVars:Array<DartVarEntry> = [];
		var remainingVars:Array<DartVarEntry> = [];
		var evi = 0;
		while (evi < varFields.length) {
			var v = varFields[evi];
			if (v.isStatic && isTopLevelStatic(v.field)) {
				extractedVars.push(v);
			} else {
				remainingVars.push(v);
			}
			evi = evi + 1;
		}

		var extractedParts:Array<String> = [];
		var x1 = 0;
		while (x1 < extractedVars.length) {
			extractedParts.push(topLevelConstDecl(cls, extractedVars[x1]));
			x1 = x1 + 1;
		}

		var localExtGroups:Array<{receiverType:String, funcs:Array<DartMethodEntry>}> = [];
		var x2 = 0;
		while (x2 < extractedFuncs.length) {
			var ef = extractedFuncs[x2];
			if (isTopLevelStatic(ef.field) || ef.func.args.length == 0) {
				extractedParts.push(funcDecl(moduleName, cls, ef, true).join("\n"));
			} else {
				var recTy = types.of(ef.func.args[0].ty);
				var lg = findLocalExtGroup(localExtGroups, recTy);
				if (lg == null) {
					localExtGroups.push({receiverType: recTy, funcs: [ef]});
				} else {
					lg.funcs.push(ef);
				}
			}
			x2 = x2 + 1;
		}
		var x3 = 0;
		while (x3 < localExtGroups.length) {
			var placeholder = groupExtensions(cls, localExtGroups[x3].receiverType, localExtGroups[x3].funcs);
			if (placeholder != null) {
				extractedParts.push(placeholder);
			}
			x3 = x3 + 1;
		}

		if (remainingVars.length == 0 && ordinaryFuncs.length == 0) {
			return extractedParts.join("\n\n");
		}

		var keepClass = keepStaticsClassFn != null && keepStaticsClassFn(cls);
		if (flattenStatics(cls) && isStaticsOnly(remainingVars, ordinaryFuncs) && !keepClass) {
			var rf = 0;
			while (rf < ordinaryFuncs.length) {
				var name = dartMemberName(ordinaryFuncs[rf].field);
				exprHooks.reserveTopLevelName(name);
				imports.reserveName(name);
				rf = rf + 1;
			}
			var lines:Array<String> = [];
			var tv = 0;
			while (tv < remainingVars.length) {
				var decl = varDeclTopLevel(cls, remainingVars[tv]);
				if (decl.length > 0) {
					if (lines.length > 0) {
						lines.push("");
					}
					appendLines(lines, decl);
				}
				tv = tv + 1;
			}
			var tf = 0;
			while (tf < ordinaryFuncs.length) {
				if (lines.length > 0) {
					lines.push("");
				}
				appendLines(lines, funcDecl(moduleName, cls, ordinaryFuncs[tf], true));
				tf = tf + 1;
			}
			var classPart = lines.join("\n");
			return extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
		}

		var extendsClause = "";
		if (depth == 1) {
			extendsClause = " extends " + runtimeBoringException();
		} else if (depth >= 2 && cls.superClass != null) {
			switch (cls.superClass) {
				case TClass(parentFullName, _):
					var parentMod = types.moduleOf(parentFullName);
					var parentShort = DartType.shortNameOf(parentFullName);
					extendsClause = " extends " + qualifiedRef(parentMod, parentShort);
				case _:
			}
		}

		var impls:Array<String> = [];
		var ii = 0;
		while (ii < cls.interfaces.length) {
			switch (cls.interfaces[ii]) {
				case TInterface(fullName, _) | TClass(fullName, _):
					impls.push(qualifiedRef(types.moduleOf(fullName), DartType.shortNameOf(fullName)));
				case _:
			}
			ii = ii + 1;
		}
		var implementsClause = impls.length > 0 ? " implements " + impls.join(", ") : "";
		var lines:Array<String> = [
			(depth >= 1 ? "class " : "final class ") + cls.name + classParamsOf(cls) + extendsClause + implementsClause + " {"
		];

		var lateFields = exprHooks.coalescedBodyFields(cls, ordinaryFuncs);
		var inlineInitFields:Array<String> = [];
		if (cls.ctor != null) {
			var ctorFunc = switch (cls.ctor.kind) {
				case IFKMethod(fn): fn;
				case _: null;
			};
			if (ctorFunc != null) {
				var cParts = exprHooks.constructorParts(cls, cls.ctor, ctorFunc);
				var ctorInited:Array<String> = [];
				var ffi = 0;
				while (ffi < cParts.formalFields.length) {
					ctorInited.push(cParts.formalFields[ffi].fieldName);
					ffi = ffi + 1;
				}
				var fii = 0;
				while (fii < cParts.fieldInits.length) {
					var fiStr = cParts.fieldInits[fii];
					var eqIdx = fiStr.indexOf("=");
					if (eqIdx > 0) {
						var lhs = StringTools.trim(fiStr.substr(0, eqIdx));
						if (StringTools.startsWith(lhs, "this.")) {
							lhs = lhs.substr(5);
						}
						ctorInited.push(lhs);
					}
					fii = fii + 1;
				}
				var rvi = 0;
				while (rvi < remainingVars.length) {
					var rvEntry = remainingVars[rvi];
					if (!rvEntry.isStatic) {
						var fName = rvEntry.field.name;
						var fDartName = dartMemberName(rvEntry.field);
						var inited = ctorInited.indexOf(fName) >= 0 || ctorInited.indexOf(fDartName) >= 0;
						if (rvEntry.field.init == null) {
							var nonNull = !DartType.isNullableType(rvEntry.field.ty);
							if (!inited && (nonNull || rvEntry.field.isFinal) && lateFields.indexOf(fName) < 0) {
								lateFields.push(fName);
							}
						} else if (!inited && inlineInitFields.indexOf(fName) < 0) {
							inlineInitFields.push(fName);
						}
					}
					rvi = rvi + 1;
				}
			}
		} else {
			var rvi = 0;
			while (rvi < remainingVars.length) {
				var rvEntry = remainingVars[rvi];
				if (!rvEntry.isStatic && !DartType.isNullableType(rvEntry.field.ty)) {
					if (rvEntry.field.init == null) {
						if (lateFields.indexOf(rvEntry.field.name) < 0) {
							lateFields.push(rvEntry.field.name);
						}
					} else if (inlineInitFields.indexOf(rvEntry.field.name) < 0) {
						inlineInitFields.push(rvEntry.field.name);
					}
				}
				rvi = rvi + 1;
			}
		}
		var rv = 0;
		while (rv < remainingVars.length) {
			var decl = varDecl(cls, remainingVars[rv], lateFields, inlineInitFields);
			if (decl.length > 0) {
				if (lines.length > 1) {
					lines.push("");
				}
				appendLines(lines, decl);
			}
			rv = rv + 1;
		}
		var ofi = 0;
		while (ofi < ordinaryFuncs.length) {
			var m = ordinaryFuncs[ofi];
			if (lines.length > 1) {
				lines.push("");
			}
			if (!m.field.isStatic && StringTools.startsWith(m.field.name, "get_")) {
				var propName = m.field.name.substring(4);
				var cf = findInstanceField(cls, propName);
				if (cf != null && isGetterOnlyProperty(cf)) {
					appendLines(lines, propertyDecl(cls, cf));
					lines.push("");
				}
			}
			appendLines(lines, funcDecl(moduleName, cls, m, false));
			ofi = ofi + 1;
		}

		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
			lines.push("");
			lines.push("  @override");
			lines.push("  bool operator ==(Object other) {");
			lines.push("    if (identical(this, other)) return true;");
			var comps:Array<String> = [];
			var cv = 0;
			while (cv < remainingVars.length) {
				var v = remainingVars[cv];
				if (!v.isStatic) {
					var fname = dartMemberName(v.field);
					if (DartType.isListType(v.field.ty, view.symtab)) {
						seqEqualsNeeded = true;
						if (DartType.isNullableType(v.field.ty)) {
							comps.push("(this." + fname + " == null ? other." + fname + " == null : (other." + fname + " != null && _seqEquals(this." + fname + "!, other." + fname + "!)))");
						} else {
							comps.push("_seqEquals(this." + fname + ", other." + fname + ")");
						}
					} else {
						comps.push("other." + fname + " == this." + fname);
					}
				}
				cv = cv + 1;
			}
			lines.push("    return other is " + cls.name + (comps.length > 0 ? " && " + comps.join(" && ") : "") + ";");
			lines.push("  }");
			lines.push("");
			lines.push("  @override");
			lines.push("  int get hashCode {");
			lines.push("    var hash = 17;");
			var hv = 0;
			while (hv < remainingVars.length) {
				var v = remainingVars[hv];
				if (!v.isStatic) {
					var fname = dartMemberName(v.field);
					var hashExpr = if (DartType.isListType(v.field.ty, view.symtab)) {
						DartType.isNullableType(v.field.ty)
							? "(this." + fname + " == null ? 0 : Object.hashAll(this." + fname + "!))"
							: "Object.hashAll(this." + fname + ")";
					} else if (DartType.isFloatType(v.field.ty, view.symtab)) {
						DartType.isNullableType(v.field.ty)
							? "(this." + fname + " == null ? 0 : " + runtimeHaxeFloatHashBits() + "(this." + fname + "!))"
							: runtimeHaxeFloatHashBits() + "(this." + fname + ")";
					} else {
						"this." + fname + ".hashCode";
					};
					lines.push("    hash = 37 * hash + " + hashExpr + ";");
				}
				hv = hv + 1;
			}
			lines.push("    return hash;");
			lines.push("  }");
		}

		if (moduleName == "runtime.SortedTable" && (cls.name == "SortedMapTable" || cls.name == "SortedSetTable")) {
			lines.push("");
			lines.push("  @override");
			lines.push("  bool operator ==(Object other) {");
			lines.push("    if (identical(this, other)) return true;");
			var stComps:Array<String> = [];
			var sv = 0;
			while (sv < varFields.length) {
				var v = varFields[sv];
				if (!v.isStatic && v.field.name != "compare") {
					var fname = dartMemberName(v.field);
					seqEqualsNeeded = true;
					stComps.push("_seqEquals(this." + fname + ", other." + fname + ")");
				}
				sv = sv + 1;
			}
			lines.push("    return other is " + cls.name + (stComps.length > 0 ? " && " + stComps.join(" && ") : "") + ";");
			lines.push("  }");
			lines.push("");
			lines.push("  @override");
			lines.push("  int get hashCode {");
			lines.push("    var hash = 17;");
			var shv = 0;
			while (shv < varFields.length) {
				var v = varFields[shv];
				if (!v.isStatic && v.field.name != "compare") {
					lines.push("    hash = 37 * hash + Object.hashAll(this." + dartMemberName(v.field) + ");");
				}
				shv = shv + 1;
			}
			lines.push("    return hash;");
			lines.push("  }");
		}

		lines.push("}");
		var classPart = lines.join("\n");
		var result = extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
		var plan = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS) ? DartComparisonPlan.schema(cls, view) : null;
		return plan == null ? result : result + "\n\n" + dataClassComparator(cls, plan);
	}

	function dataClassComparator(cls:IrClassDecl, plan:DartRecordComparisonPlan):String {
		var generic = classParamsOf(cls);
		var req = DartComparisonPlan.requiredArguments(plan, view);
		var callbacks:Array<String> = [];
		var ri = 0;
		while (ri < req.length) {
			var idx = req[ri];
			if (idx < cls.typeParams.length) {
				var pName = cls.typeParams[idx].name;
				callbacks.push("int Function(" + pName + ", " + pName + ") compareArg" + Std.string(idx));
			}
			ri = ri + 1;
		}
		var lines:Array<String> = [
			"int compare" + cls.name + generic + "(" + cls.name + generic + " a, " + cls.name + generic + " b"
				+ (callbacks.length == 0 ? "" : ", " + callbacks.join(", ")) + ") {"
		];
		var nextLocal = 0;
		function freshLocal():String {
			var n = "comparison" + Std.string(nextLocal);
			nextLocal = nextLocal + 1;
			return n;
		}
		function emit(op:DartComparisonOp, left:String, right:String, indent:String):Void {
			switch (op) {
				case IntegerOrder | Utf16StringOrder | FloatOrder:
					var res = freshLocal();
					lines.push(indent + "final " + res + " = " + left + ".compareTo(" + right + ");");
					lines.push(indent + "if (" + res + " != 0) return " + res + ";");
				case BooleanOrder:
					var res = freshLocal();
					lines.push(indent + "final " + res + " = (" + left + " == " + right + ") ? 0 : (" + left + " ? 1 : -1);");
					lines.push(indent + "if (" + res + " != 0) return " + res + ";");
				case EnumOrdinalOrder(en, ctors):
					var res = freshLocal();
					lines.push(indent + "final " + res + " = " + DartComparisonPlan.enumOrdinal(en, left, imports, view, ctors)
						+ ".compareTo(" + DartComparisonPlan.enumOrdinal(en, right, imports, view, ctors) + ");");
					lines.push(indent + "if (" + res + " != 0) return " + res + ";");
				case ParameterOrder(index):
					var res = freshLocal();
					lines.push(indent + "final " + res + " = compareArg" + Std.string(index) + "(" + left + ", " + right + ");");
					lines.push(indent + "if (" + res + " != 0) return " + res + ";");
				case RecordOrder(nestedCls, args):
					var nestedPlan = DartComparisonPlan.schema(nestedCls, view);
					var name = qualifiedRef(types.moduleOf(nestedCls.fullName), "compare" + nestedCls.name);
					var nestedCallbacks:Array<String> = [];
					if (nestedPlan != null) {
						var nReq = DartComparisonPlan.requiredArguments(nestedPlan, view);
						var ni = 0;
						while (ni < nReq.length) {
							var slot = nReq[ni];
							if (slot < args.length) {
								nestedCallbacks.push(DartComparisonPlan.comparatorForType(args[slot], imports, view, ctx, plan));
							}
							ni = ni + 1;
						}
					}
					var res = freshLocal();
					lines.push(indent + "final " + res + " = " + name + "(" + left + ", " + right
						+ (nestedCallbacks.length == 0 ? "" : ", " + nestedCallbacks.join(", ")) + ");");
					lines.push(indent + "if (" + res + " != 0) return " + res + ";");
				case NullBeforePresent(child):
					var nL = freshLocal();
					var nR = freshLocal();
					lines.push(indent + "final " + nL + " = " + left + ";");
					lines.push(indent + "final " + nR + " = " + right + ";");
					lines.push(indent + "if (" + nL + " == null && " + nR + " != null) return -1;");
					lines.push(indent + "if (" + nL + " != null && " + nR + " == null) return 1;");
					lines.push(indent + "if (" + nL + " != null && " + nR + " != null) {");
					emit(child, nL, nR, indent + "  ");
					lines.push(indent + "}");
				case Lexicographic(child):
					var idx = freshLocal();
					lines.push(indent + "for (var " + idx + " = 0; " + idx + " < " + left + ".length && " + idx + " < " + right + ".length; " + idx + "++) {");
					emit(child, left + "[" + idx + "]", right + "[" + idx + "]", indent + "  ");
					lines.push(indent + "}");
					var lenOrd = freshLocal();
					lines.push(indent + "final " + lenOrd + " = " + left + ".length.compareTo(" + right + ".length);");
					lines.push(indent + "if (" + lenOrd + " != 0) return " + lenOrd + ";");
				case HashMapOrder:
					lines.push(indent + "if (" + left + ".toString() != " + right + ".toString()) return 1;");
				case MapOrder(kOp, vOp):
					var idx = freshLocal();
					lines.push(indent + "for (var " + idx + " = 0; " + idx + " < " + left + ".size() && " + idx + " < " + right + ".size(); " + idx + "++) {");
					emit(kOp, left + ".keyAt(" + idx + ")", right + ".keyAt(" + idx + ")", indent + "  ");
					emit(vOp, left + ".valueAt(" + idx + ")", right + ".valueAt(" + idx + ")", indent + "  ");
					lines.push(indent + "}");
					var sizeOrd = freshLocal();
					lines.push(indent + "final " + sizeOrd + " = " + left + ".size().compareTo(" + right + ".size());");
					lines.push(indent + "if (" + sizeOrd + " != 0) return " + sizeOrd + ";");
				case SetOrder(eOp):
					var idx = freshLocal();
					lines.push(indent + "for (var " + idx + " = 0; " + idx + " < " + left + ".size() && " + idx + " < " + right + ".size(); " + idx + "++) {");
					emit(eOp, left + ".at(" + idx + ")", right + ".at(" + idx + ")", indent + "  ");
					lines.push(indent + "}");
					var sizeOrd = freshLocal();
					lines.push(indent + "final " + sizeOrd + " = " + left + ".size().compareTo(" + right + ".size());");
					lines.push(indent + "if (" + sizeOrd + " != 0) return " + sizeOrd + ";");
			}
		}
		var fi = 0;
		while (fi < plan.fields.length) {
			var f = plan.fields[fi];
			var l = freshLocal();
			var r = freshLocal();
			lines.push("  final " + l + " = a." + f.field.name + ";");
			lines.push("  final " + r + " = b." + f.field.name + ";");
			emit(f.operation, l, r, "  ");
			fi = fi + 1;
		}
		lines.push("  return 0;");
		lines.push("}");
		return lines.join("\n");
	}

	// ------------------------------------------------------------------
	// Value types (Dart extension type)
	// ------------------------------------------------------------------

	public function valueTypeDecl(abs:IrAbstractDecl, implCls:Null<IrClassDecl>):String {
		var fieldName = "value";
		var methods:Array<DartMethodEntry> = [];
		var statics:Array<IrField> = [];
		var ctorEntry:Null<DartMethodEntry> = null;
		if (implCls != null) {
			var si = 0;
			while (si < implCls.statics.length) {
				var sf = implCls.statics[si];
				switch (sf.kind) {
					case IFKMethod(func):
						if (sf.name == "_new") {
							ctorEntry = {field: sf, func: func};
						} else {
							methods.push({field: sf, func: func});
						}
					case IFKVar(_, _):
						statics.push(sf);
				}
				si = si + 1;
			}
			fieldName = valueTypeRepresentationFieldFromParts(ctorEntry, methods);
		}
		setRepresentationField(abs.fullName, fieldName);

		var lines:Array<String> = [
			"extension type " + abs.name + "(" + types.of(abs.underlying) + " " + fieldName + ") {"
		];
		var toStringEntry:Null<DartMethodEntry> = null;
		var mi = 0;
		while (mi < methods.length) {
			var m = methods[mi];
			if (m.field.name == "toString") {
				toStringEntry = m;
				mi = mi + 1;
				continue;
			}
			if (isInlineHelper(m.field) && !IrView.hasMeta(m.field.meta, ":op")) {
				mi = mi + 1;
				continue;
			}
			var hasReceiver = m.func.args.length > 0 && m.func.args[0].name == "this";
			var start = hasReceiver ? 1 : 0;
			var retText = resultReturnType(m.func.retTy);
			if (implCls != null) {
				exprHooks.assignScopedLocalNames(m.func);
			}
			var argParts:Array<String> = [];
			var ai = start;
			while (ai < m.func.args.length) {
				var a = m.func.args[ai];
				argParts.push(types.of(a.ty) + " " + exprHooks.parameterName(a, a.name));
				ai = ai + 1;
			}
			var stat = hasReceiver ? "" : "static ";
			lines.push("");
			lines.push("  " + stat + retText + " " + m.field.name + "(" + argParts.join(", ") + ") {");
			if (m.field.name == "plus" && !hasReceiver && m.func.args.length == 2 && retText == abs.name) {
				var aName = exprHooks.parameterName(m.func.args[0], m.func.args[0].name);
				var bName = exprHooks.parameterName(m.func.args[1], m.func.args[1].name);
				lines.push("    return " + abs.name + "(" + aName + "." + fieldName + " + " + bName + "." + fieldName + ");");
			} else if (m.field.name == "unaryMinus" && !hasReceiver && m.func.args.length == 1 && retText == abs.name) {
				var aName = exprHooks.parameterName(m.func.args[0], m.func.args[0].name);
				lines.push("    return " + abs.name + "(-" + aName + "." + fieldName + ");");
			} else if (implCls != null) {
				appendLines(lines, exprHooks.valueTypeFunctionBody(implCls, m.field, m.func, fieldName));
			}
			lines.push("  }");
			if (m.field.name == "plus" && !hasReceiver && m.func.args.length == 2 && retText == abs.name) {
				lines.push("");
				lines.push("  " + abs.name + " operator +(" + abs.name + " other) => " + abs.name + "(" + fieldName + " + other." + fieldName + ");");
			} else if (m.field.name == "unaryMinus" && !hasReceiver && m.func.args.length == 1 && retText == abs.name) {
				lines.push("");
				lines.push("  " + abs.name + " operator -() => " + abs.name + "(-" + fieldName + ");");
			}
			mi = mi + 1;
		}
		if (toStringEntry != null && implCls != null) {
			lines.push("");
			lines.push("  String toStringValue() {");
			appendLines(lines, exprHooks.valueTypeFunctionBody(implCls, toStringEntry.field, toStringEntry.func, fieldName));
			lines.push("  }");
		}
		var svi = 0;
		while (svi < statics.length) {
			var sf = statics[svi];
			if (sf.init == null) {
				var hasAcc = false;
				if (implCls != null) {
					var ai = 0;
					while (ai < implCls.statics.length) {
						var cand = implCls.statics[ai];
						if (cand.name == "get_" + sf.name || cand.name == "set_" + sf.name) {
							switch (cand.kind) {
								case IFKMethod(_): hasAcc = true;
								case _:
							}
						}
						ai = ai + 1;
					}
				}
				if (!hasAcc) {
					ctx.error("value type static field must have an initializer", sf.span);
				}
			} else {
				var initText = constValFloatInit(sf.init, sf.ty);
				if (StringTools.startsWith(initText, "(() {") && !StringTools.startsWith(initText, abs.name + "(")) {
					initText = abs.name + "(" + initText + ")";
				}
				lines.push("");
				lines.push("  static final " + abs.name + " " + sf.name + " = " + initText + ";");
			}
			svi = svi + 1;
		}
		lines.push("}");

		if (ctorEntry != null && implCls != null && hasThrowingBody(ctorEntry.func)) {
			lines.push("");
			lines.push(abs.name + " new" + abs.name + "(" + types.of(abs.underlying) + " " + fieldName + ") {");
			appendLines(lines, exprHooks.valueTypeConstructorBody(implCls, ctorEntry.field, ctorEntry.func));
			lines.push("  return " + abs.name + "(" + fieldName + ");");
			lines.push("}");
		}
		return lines.join("\n");
	}

	public function representationField(fullName:String):String {
		var i = 0;
		while (i < representationFields.length) {
			if (representationFields[i].key == fullName) {
				return representationFields[i].fieldName;
			}
			i = i + 1;
		}
		return "value";
	}

	function setRepresentationField(fullName:String, fieldName:String):Void {
		var i = 0;
		while (i < representationFields.length) {
			if (representationFields[i].key == fullName) {
				representationFields[i].fieldName = fieldName;
				return;
			}
			i = i + 1;
		}
		representationFields.push({key: fullName, fieldName: fieldName});
	}

	public static function valueTypeRepresentationFieldFromImpl(implCls:IrClassDecl):String {
		var methods:Array<DartMethodEntry> = [];
		var ctorEntry:Null<DartMethodEntry> = null;
		var si = 0;
		while (si < implCls.statics.length) {
			var sf = implCls.statics[si];
			switch (sf.kind) {
				case IFKMethod(func):
					if (sf.name == "_new") {
						ctorEntry = {field: sf, func: func};
					} else {
						methods.push({field: sf, func: func});
					}
				case IFKVar(_, _):
			}
			si = si + 1;
		}
		return valueTypeRepresentationFieldFromParts(ctorEntry, methods);
	}

	static function valueTypeRepresentationFieldFromParts(ctorEntry:Null<DartMethodEntry>, methods:Array<DartMethodEntry>):String {
		if (ctorEntry != null && ctorEntry.func.args.length > 0) {
			var base = ctorEntry.func.args[0].name;
			var rendered = renderedValueTypeMemberNames(methods);
			if (rendered.indexOf(base) < 0) {
				return base;
			}
			var candidate = "representation";
			var suffix = 0;
			while (rendered.indexOf(candidate) >= 0) {
				suffix = suffix + 1;
				candidate = "representation" + Std.string(suffix);
			}
			return candidate;
		}
		return "value";
	}

	static function renderedValueTypeMemberNames(methods:Array<DartMethodEntry>):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < methods.length) {
			var m = methods[i];
			if (m.field.name == "toString") {
				out.push("toString");
				out.push("toStringValue");
			} else if (!isInlineHelper(m.field) || IrView.hasMeta(m.field.meta, ":op")) {
				out.push(m.field.name);
			}
			i = i + 1;
		}
		return out;
	}

	// ------------------------------------------------------------------
	// Variant enums & value enums
	// ------------------------------------------------------------------

	public function enumDecl(en:IrEnumDecl):String {
		var sorted = PolicyQueries.sortedEnumCtors(en);
		if (PolicyQueries.isParameterlessEnum(en)) {
			if (sorted.length == 0) {
				var clsName = claimTopLevel(en.name);
				return "class " + clsName + " {\n  final String label;\n  final int index;\n  const " + clsName + "(this.label, [this.index = 0]);\n}\n\nint compare" + en.name + "(" + en.name + " a, " + en.name + " b) => a.index.compareTo(b.index);";
			}
			var lines:Array<String> = ["enum " + claimTopLevel(en.name) + " {"];
			var i = 0;
			while (i < sorted.length) {
				var o = sorted[i];
				var term = i == sorted.length - 1 ? ";" : ",";
				var valName = dartSafeName(lowerFirst(o.name));
				if (valName == "index") {
					valName = "index_";
				}
				lines.push("  " + valName + '("' + o.name + '")' + term);
				i = i + 1;
			}
			lines.push("");
			lines.push("  final String label;");
			lines.push("  const " + en.name + "(this.label);");
			lines.push("  @override");
			lines.push("  String toString() => label;");
			lines.push("}");
			lines.push("");
			lines.push("int compare" + en.name + "(" + en.name + " a, " + en.name + " b) => a.index.compareTo(b.index);");
			if (enumQueries != null) {
				var use = enumQueries.usage(en.fullName);
				if (use != null && use.lookup) {
					var fn = lowerFirst(en.name) + "OfName";
					lines.push("");
					lines.push(en.name + "? " + fn + "(String name) {");
					var j = 0;
					while (j < sorted.length) {
						var o = sorted[j];
						lines.push('  if (name == "' + o.name + '") return ' + en.name + "." + dartSafeName(lowerFirst(o.name)) + ";");
						j = j + 1;
					}
					lines.push("  return null;");
					lines.push("}");
				}
			}
			return lines.join("\n");
		}
		var typeParams = enumParamsOf(en);
		var lines:Array<String> = [
			"sealed class " + claimTopLevel(en.name) + typeParams + " {",
			"  int get enumIndex;",
			"}"
		];
		var ci = 0;
		while (ci < sorted.length) {
			lines.push("");
			appendLines(lines, constructDecl(en, sorted[ci], ci));
			ci = ci + 1;
		}
		return lines.join("\n");
	}

	function enumParamsOf(en:IrEnumDecl):String {
		if (en.typeParams.length == 0) {
			return "";
		}
		var names:Array<String> = [];
		var i = 0;
		while (i < en.typeParams.length) {
			names.push(en.typeParams[i].name);
			i = i + 1;
		}
		return "<" + names.join(", ") + ">";
	}

	function constructDecl(en:IrEnumDecl, ctor:IrEnumCtor, ctorIndex:Int):Array<String> {
		var clsName = constructClassName(en.name, ctor.name);
		var typeParams = enumParamsOf(en);
		var lines:Array<String> = [
			"final class " + claimTopLevel(clsName) + typeParams + " extends " + en.name + typeParams + " {",
			"  @override",
			"  int get enumIndex => " + Std.string(ctorIndex) + ";"
		];
		if (ctor.args.length > 0) {
			lines.push("");
			var pi = 0;
			while (pi < ctor.args.length) {
				var arg = ctor.args[pi];
				lines.push("  final " + types.of(arg.ty) + " " + arg.name + ";");
				pi = pi + 1;
			}
			lines.push("");
			var ctorArgs:Array<String> = [];
			var ai = 0;
			while (ai < ctor.args.length) {
				ctorArgs.push("this." + ctor.args[ai].name);
				ai = ai + 1;
			}
			lines.push("  " + clsName + "(" + ctorArgs.join(", ") + ");");
		}
		var comps:Array<String> = [];
		var ci = 0;
		while (ci < ctor.args.length) {
			var arg = ctor.args[ci];
			comps.push("other." + arg.name + " == " + arg.name);
			ci = ci + 1;
		}
		lines.push("");
		lines.push("  @override");
		lines.push("  bool operator ==(Object other) {");
		lines.push("    if (identical(this, other)) {");
		lines.push("      return true;");
		lines.push("    }");
		lines.push("    return other is " + clsName + (comps.length > 0 ? " && " + comps.join(" && ") : "") + ";");
		lines.push("  }");
		lines.push("");
		lines.push("  @override");
		lines.push("  int get hashCode {");
		if (ctor.args.length == 0) {
			lines.push("    return 17;");
		} else {
			lines.push("    var hash = 17;");
			var hi = 0;
			while (hi < ctor.args.length) {
				lines.push("    hash = 37 * hash + " + ctor.args[hi].name + ".hashCode;");
				hi = hi + 1;
			}
			lines.push("    return hash;");
		}
		lines.push("  }");
		lines.push("}");
		return lines;
	}

	// ------------------------------------------------------------------
	// Record typedefs
	// ------------------------------------------------------------------

	public function typedefDecl(def:IrTypedefDecl):String {
		return switch (def.target) {
			case TAnon(_, rawFields):
				var sig = structureSignature(rawFields);
				var canonical:Null<DartStructTypedefEntry> = null;
				var si = 0;
				while (si < structTypedefs.length) {
					if (structTypedefs[si].signature == sig) {
						canonical = structTypedefs[si];
						break;
					}
					si = si + 1;
				}
				var selfMod = types.moduleOf(def.fullName);
				if (canonical != null
					&& (canonical.module != selfMod || canonical.name != def.name)
					&& canonical.def.typeParams.length == def.typeParams.length) {
					var targetPrefix = imports.type(canonical.module, canonical.name);
					var targetRef = targetPrefix.length > 0 ? targetPrefix + "." + canonical.name : canonical.name;
					return "typedef " + claimTopLevel(def.name) + " = " + targetRef + ";";
				}
				var fields = PolicyQueries.sortedAnonFields(rawFields);
				var tparamNames:Array<String> = [];
				var tpi = 0;
				while (tpi < def.typeParams.length) {
					tparamNames.push(def.typeParams[tpi].name);
					tpi = tpi + 1;
				}
				var tparamDecl = tparamNames.length > 0 ? "<" + tparamNames.join(", ") + ">" : "";
				var lines:Array<String> = ["class " + claimTopLevel(def.name) + tparamDecl + " {"];
				var i = 0;
				while (i < fields.length) {
					lines.push("  " + types.of(fields[i].ty) + " " + fields[i].name + ";");
					i = i + 1;
				}
				lines.push("");
				var ctorArgs:Array<String> = [];
				var ai = 0;
				while (ai < fields.length) {
					ctorArgs.push("required this." + fields[ai].name);
					ai = ai + 1;
				}
				lines.push("  " + def.name + "(" + (ctorArgs.length > 0 ? "{" + ctorArgs.join(", ") + "}" : "") + ");");
				lines.push("");
				lines.push("  @override");
				lines.push("  bool operator ==(Object other) {");
				lines.push("    if (identical(this, other)) {");
				lines.push("      return true;");
				lines.push("    }");
				var comps:Array<String> = [];
				var ci = 0;
				while (ci < fields.length) {
					var f = fields[ci];
					if (DartType.isListType(f.ty, view.symtab)) {
						seqEqualsNeeded = true;
						if (DartType.isNullableType(f.ty)) {
							comps.push("((" + f.name + " == null && other." + f.name + " == null) || (" + f.name + " != null && other." + f.name + " != null && _seqEquals(" + f.name + "!, other." + f.name + "!)))");
						} else {
							comps.push("_seqEquals(" + f.name + ", other." + f.name + ")");
						}
					} else {
						comps.push("other." + f.name + " == " + f.name);
					}
					ci = ci + 1;
				}
				lines.push("    return other is " + def.name + (comps.length > 0 ? " && " + comps.join(" && ") : "") + ";");
				lines.push("  }");
				lines.push("");
				lines.push("  @override");
				lines.push("  int get hashCode {");
				lines.push("    var hash = 17;");
				var hi = 0;
				while (hi < fields.length) {
					var f = fields[hi];
					var hExpr = DartType.isListType(f.ty, view.symtab)
						? (DartType.isNullableType(f.ty) ? "(" + f.name + " == null ? 0 : Object.hashAll(" + f.name + "!))" : "Object.hashAll(" + f.name + ")")
						: f.name + ".hashCode";
					lines.push("    hash = 37 * hash + " + hExpr + ";");
					hi = hi + 1;
				}
				lines.push("    return hash;");
				lines.push("  }");
				lines.push("}");
				if (isStructKeyCandidate(fields)) {
					lines.join("\n") + "\n\n" + comparatorDecl(def, fields).join("\n");
				} else {
					lines.join("\n");
				}
			case TFn(_, _):
				"typedef " + claimTopLevel(def.name) + " = " + types.of(def.target) + ";";
			case TClass(_, _) | TEnum(_, _) | TTypedef(_, _, _, _) | TInterface(_, _) | TAbstract(_, _, _):
				var aliasTarget = types.of(def.target);
				aliasTarget.length > 0 ? ("typedef " + claimTopLevel(def.name) + " = " + aliasTarget + ";") : "";
			case _:
				ctx.error("typedef alias has no lowering; name the structure instead", def.span);
				"";
		};
	}

	function comparatorDecl(def:IrTypedefDecl, fields:Array<IrAnonField>):Array<String> {
		var fnName = claimTopLevel("compare" + def.name);
		var lines:Array<String> = ["int " + fnName + "(" + def.name + " a, " + def.name + " b) {"];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			switch (IrQueries.follow(f.ty, view.symtab)) {
				case TInt(_):
					lines.push("  if (a." + f.name + " != b." + f.name + ") {");
					lines.push("    return a." + f.name + " - b." + f.name + ";");
					lines.push("  }");
				case TBool:
					lines.push("  if (a." + f.name + " != b." + f.name + ") {");
					lines.push("    return a." + f.name + " ? 1 : -1;");
					lines.push("  }");
				case TString:
					lines.push("  if (a." + f.name + " != b." + f.name + ") {");
					lines.push("    return a." + f.name + ".compareTo(b." + f.name + ");");
					lines.push("  }");
				case TTypedef(_, innerFull, _, _):
					var innerName = DartType.shortNameOf(innerFull);
					var orderName = "order" + upperFirst(f.name);
					lines.push("  final " + orderName + " = compare" + innerName + "(a." + f.name + ", b." + f.name + ");");
					lines.push("  if (" + orderName + " != 0) {");
					lines.push("    return " + orderName + ";");
					lines.push("  }");
				case _:
			}
			i = i + 1;
		}
		lines.push("  return 0;");
		lines.push("}");
		return lines;
	}

	/** Emitted once per Dart library when any equality compares a List field. */
	public static function seqEqualsSource():String {
		return [
			"bool _seqEquals(List<Object?> a, List<Object?> b) {",
			"  if (a.length != b.length) {",
			"    return false;",
			"  }",
			"  for (var i = 0; i < a.length; i++) {",
			"    final x = a[i];",
			"    final y = b[i];",
			"    if (x is List<Object?> && y is List<Object?>) {",
			"      if (!_seqEquals(x, y)) {",
			"        return false;",
			"      }",
			"    } else if (x != y) {",
			"      return false;",
			"    }",
			"  }",
			"  return true;",
			"}"
		].join("\n");
	}

	// ------------------------------------------------------------------
	// Test function emission
	// ------------------------------------------------------------------

	public function testFuncDecl(cls:IrClassDecl, f:IrField, func:IrFunc):Array<String> {
		exprHooks.assignScopedLocalNames(func);
		var i = 0;
		while (i < func.args.length) {
			exprHooks.reserveName(func.args[i].name);
			i = i + 1;
		}
		var resultRet = DartType.stdResultParams(func.retTy, view.symtab);
		var name = claimTopLevel(f.name);
		if (resultRet == null) {
			var out:Array<String> = ["void " + name + "() {"];
			appendLines(out, exprHooks.functionBody(cls, f, func, 1));
			out.push("}");
			return out;
		}
		imports.runtime("BoringResult");
		imports.runtime("BoringErr");
		imports.runtime("BoringOk");
		imports.runtimeTest("TestFailure");
		var rp = imports.runtimePrefix() + ".";
		var out:Array<String> = [
			"void " + name + "() {",
			"  " + types.of(func.retTy) + " _boringTestBody() {"
		];
		appendLines(out, exprHooks.functionBody(cls, f, func, 2));
		out.push("  }");
		out.push("  switch (_boringTestBody()) {");
		out.push("    case " + rp + "BoringErr(:final error):");
		out.push("      throw test_host.TestFailure(error.toString());");
		out.push("    case " + rp + "BoringOk():");
		out.push("      break;");
		out.push("  }");
		out.push("}");
		return out;
	}

	// ------------------------------------------------------------------
	// Variables & functions
	// ------------------------------------------------------------------

	function topLevelConstDecl(cls:IrClassDecl, v:DartVarEntry):String {
		var field = v.field;
		if (!field.isFinal || field.init == null) {
			ctx.error("top-level static field must be final with an initializer", field.span);
			return "";
		}
		var name = claimTopLevel(dartMemberName(field));
		exprHooks.reserveTopLevelName(name);
		imports.reserveName(name);
		return "const " + name + " = " + constValFloatInit(field.init, field.ty) + ";";
	}

	function lookupDataTable(cls:IrClassDecl, name:String):Null<bir.IrModule.IrDataTable> {
		var modName = types.moduleOf(cls.fullName);
		var table = view.getModuleDataTable(modName, name);
		if (table != null) {
			return table;
		}
		var qualified = view.getModuleDataTable(cls.fullName, name);
		if (qualified != null) {
			return qualified;
		}
		return view.getDataTable(name);
	}

	function varDecl(cls:IrClassDecl, v:DartVarEntry, lateFields:Array<String>, ?inlineInitFields:Array<String>):Array<String> {
		var field = v.field;
		if (v.isStatic && isDataTableField(field)) {
			var table = lookupDataTable(cls, field.name);
			if (table != null) {
				return [
					"  static final List<int> " + claimTopLevel(dartMemberName(field)) + " = [" + renderDataTableElements(table) + "];"
				];
			}
		}
		if (v.isStatic && isFunctionType(field.ty)) {
			if (field.init == null) {
				ctx.error("static function fields require initializers", field.span);
				return [];
			}
			return ["  static final " + types.of(field.ty) + " " + dartMemberName(field) + " = " + exprHooks.rawExpression(field.init) + ";"];
		}
		if (v.isStatic) {
			if (field.init == null) {
				if (hasStaticAccessor(cls, field.name)) {
					return [];
				}
				ctx.error("static field requires an initializer: " + field.name, field.span);
				return [];
			}
			var kw = field.isFinal ? "final " : "";
			return ["  static " + kw + types.of(field.ty) + " " + dartMemberName(field) + " = " + constValFloatInit(field.init, field.ty) + ";"];
		}
		if (isGetterOnlyProperty(field)) {
			return [];
		}
		if (lateFields.indexOf(field.name) >= 0) {
			var getterName = findInstanceGetterName(cls, field.name);
			if (getterName != null) {
				return ["  " + types.of(field.ty) + " get " + dartMemberName(field) + " => " + getterName + "();"];
			}
		}
		var late = lateFields.indexOf(field.name) >= 0 ? "late " : "";
		var kw = field.isFinal ? "final " : "";
		var initSuffix = (inlineInitFields != null && inlineInitFields.indexOf(field.name) >= 0 && field.init != null)
			? (" = " + constValFloatInit(field.init, field.ty))
			: "";
		return ["  " + late + kw + types.of(field.ty) + " " + dartMemberName(field) + initSuffix + ";"];
	}

	function varDeclTopLevel(cls:IrClassDecl, v:DartVarEntry):Array<String> {
		var field = v.field;
		if (v.isStatic && isDataTableField(field)) {
			var table = lookupDataTable(cls, field.name);
			if (table != null) {
				return [
					"final List<int> " + claimTopLevel(dartMemberName(field)) + " = [" + renderDataTableElements(table) + "];"
				];
			}
		}
		if (v.isStatic && isFunctionType(field.ty)) {
			if (field.init == null) {
				ctx.error("static function fields require initializers", field.span);
				return [];
			}
			return ["final " + types.of(field.ty) + " " + claimTopLevel(dartMemberName(field)) + " = " + constValFloatInit(field.init, field.ty) + ";"];
		}
		if (v.isStatic) {
			if (field.init == null) {
				if (hasStaticAccessor(cls, field.name)) {
					return [];
				}
				ctx.error("static field requires an initializer: " + field.name, field.span);
				return [];
			}
			var kw = field.isFinal ? "final " : "";
			var nullable = !field.isFinal && isNullLiteralExpr(field.init) && !DartType.isNullableType(field.ty);
			return [
				kw + types.of(field.ty) + (nullable ? "?" : "") + " " + dartMemberName(field) + " = " + constValFloatInit(field.init, field.ty) + ";"
			];
		}
		ctx.error("a statics-only class carries data tables and inline constants only", field.span);
		return [];
	}

	static function findInstanceGetterName(cls:IrClassDecl, name:String):Null<String> {
		var i = 0;
		while (i < cls.fields.length) {
			var cand = cls.fields[i];
			if (cand.name == "get_" + name) {
				switch (cand.kind) {
					case IFKMethod(_): return dartMemberName(cand);
					case _:
				}
			}
			i = i + 1;
		}
		return null;
	}

	static function hasStaticAccessor(cls:IrClassDecl, name:String):Bool {
		var i = 0;
		while (i < cls.statics.length) {
			var cand = cls.statics[i];
			if (cand.name == "get_" + name || cand.name == "set_" + name) {
				switch (cand.kind) {
					case IFKMethod(_): return true;
					case _:
				}
			}
			i = i + 1;
		}
		return false;
	}

	function propertyDecl(cls:IrClassDecl, field:IrField):Array<String> {
		var accessor = "get_" + field.name;
		var getter = accessor;
		var i = 0;
		while (i < cls.fields.length) {
			if (cls.fields[i].name == accessor) {
				getter = cls.fields[i].isPublic ? cls.fields[i].name : "_" + cls.fields[i].name;
				break;
			}
			i = i + 1;
		}
		return ["  " + types.of(field.ty) + " get " + dartMemberName(field) + " => " + getter + "();"];
	}

	function funcDecl(moduleName:String, cls:IrClassDecl, m:DartMethodEntry, topLevel:Bool):Array<String> {
		var f = m.field;
		var func = m.func;
		exprHooks.assignScopedLocalNames(func);
		if (f.name == "new") {
			var ai = 0;
			while (ai < func.args.length) {
				exprHooks.reserveName(func.args[ai].name);
				ai = ai + 1;
			}
			var parts = exprHooks.constructorParts(cls, f, func);
			var params = constructorParamList(cls, f, func, parts.formalFields);
			var inits = parts.fieldInits.copy();
			var sc = parts.superCall;
			if (sc != null) {
				inits.push(sc);
			}
			var head = "  " + cls.name + "(" + params + ")" + (inits.length > 0 ? " : " + inits.join(", ") : "") + " {";
			var out:Array<String> = [head];
			appendLines(out, parts.body);
			out.push("  }");
			return out;
		}
		var ai = 0;
		while (ai < func.args.length) {
			exprHooks.reserveName(func.args[ai].name);
			types.of(func.args[ai].ty);
			ai = ai + 1;
		}
		var retText = resultReturnType(func.retTy);
		exprHooks.assignScopedLocalNames(func);
		var methodParams = collectMethodTypeParams(cls, func);
		var genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
		var name = dartMemberName(f);
		var assetPayload = extractAssetStringPayload(cls, f, func);
		if (assetPayload != null) {
			var assetIndex = emittedAssets.length;
			var fileName = cls.name + "__asset_" + Std.string(assetIndex) + ".txt";
			var assetPath = "assets/" + fileName;
			emittedAssets.push({path: assetPath, content: assetPayload});
			imports.useDartIo();
			var loaderLine = "return File('" + assetPath + "').readAsStringSync();";
			if (topLevel) {
				claimTopLevel(name);
				return [
					retText + " " + name + genericStr + paramList(cls, f, func, 0) + " {",
					"  " + loaderLine,
					"}"
				];
			}
			var stat = f.isStatic ? "static " : "";
			return [
				"  " + stat + retText + " " + name + genericStr + paramList(cls, f, func, 0) + " {",
				"    " + loaderLine,
				"  }"
			];
		}
		if (topLevel) {
			claimTopLevel(name);
			if (name == "main" && func.args.length == 0) {
				imports.platformHost();
				var out:Array<String> = [
					"void main(List<String> _cliArgs) {",
					"  platform_host.storeArgs(_cliArgs);"
				];
				appendLines(out, exprHooks.functionBody(cls, f, func, 1));
				out.push("}");
				return out;
			}
			var head = retText + " " + name + genericStr + paramList(cls, f, func, 0) + " {";
			var out:Array<String> = [head];
			appendLines(out, exprHooks.functionBody(cls, f, func, 1));
			out.push("}");
			return out;
		}
		var stat = f.isStatic ? "static " : "";
		var head = "  " + stat + retText + " " + name + genericStr + paramList(cls, f, func, 0) + " {";
		var out:Array<String> = [head];
		appendLines(out, exprHooks.functionBody(cls, f, func, 2));
		out.push("  }");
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

	function extensionDeclGroup(receiverType:String, entries:Array<DartExtensionEntry>):Array<String> {
		var lines:Array<String> = ["extension " + dartExtensionName(receiverType) + " on " + receiverType + " {"];
		var seenNames:Array<String> = [];
		var i = 0;
		while (i < entries.length) {
			var cls = entries[i].cls;
			var f = entries[i].entry.field;
			var func = entries[i].entry.func;
			var name = dartMemberName(f);
			if (seenNames.indexOf(name) >= 0) {
				i = i + 1;
				continue;
			}
			seenNames.push(name);
			var ai = 0;
			while (ai < func.args.length) {
				exprHooks.reserveName(func.args[ai].name);
				ai = ai + 1;
			}
			exprHooks.assignScopedLocalNames(func);
			var methodParams = collectMethodTypeParams(cls, func);
			var genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
			lines.push("  " + resultReturnType(func.retTy) + " " + name + genericStr + paramList(cls, f, func, 1) + " {");
			if (func.args.length > 0) {
				exprHooks.bindLocalName(func.args[0], "this");
			}
			appendLines(lines, exprHooks.functionBody(cls, f, func, 2));
			lines.push("  }");
			i = i + 1;
		}
		lines.push("}");
		return lines;
	}

	function methodSignature(cls:IrClassDecl, m:DartMethodEntry):String {
		var name = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)
			? dartInterfaceMemberName(m.field)
			: dartMemberName(m.field);
		return resultReturnType(m.func.retTy) + " " + name + paramList(cls, m.field, m.func, 0);
	}

	function paramList(cls:IrClassDecl, f:IrField, func:IrFunc, start:Int):String {
		var defaults = defaultArgs != null ? defaultArgs.findDefaults(cls.fullName, f.name) : null;
		var required:Array<String> = [];
		var optional:Array<String> = [];
		var optionalStarted = false;
		var i = start;
		while (i < func.args.length) {
			var a = func.args[i];
			if (!optionalStarted && isTrailingOptionalGroup(cls, f, func, i)) {
				optionalStarted = true;
			}
			var defVal = (defaults != null && i < defaults.length) ? renderDefaultArg(defaults[i]) : null;
			var tyText = types.of(a.ty);
			if (!StringTools.endsWith(tyText, "?") && tyText != "int" && tyText != "double" && tyText != "bool" && tyText != "dynamic" && tyText != "void" && func.body != null && isParamComparedWithNull(func.body, a.id) && !isParamUsedAsCallArgOutsideGuard(func.body, a.id)) {
				tyText = DartType.wrapOptional(tyText);
			}
			var part = "";
			if (optionalStarted) {
				if (defVal != null) {
					var baseTy = StringTools.endsWith(tyText, "?") ? tyText.substr(0, tyText.length - 1) : tyText;
					part = baseTy + " " + exprHooks.parameterName(a, a.name) + " = " + defVal;
				} else {
					part = DartType.wrapOptional(tyText) + " " + exprHooks.parameterName(a, a.name);
				}
				optional.push(part);
			} else {
				part = tyText + " " + exprHooks.parameterName(a, a.name);
				required.push(part);
			}
			i = i + 1;
		}
		var groups = required.copy();
		if (optional.length > 0) {
			groups.push("[" + optional.join(", ") + "]");
		}
		return "(" + groups.join(", ") + ")";
	}

	function isParamComparedWithNull(e:IrExpr, paramId:Int):Bool {
		if (e == null) {
			return false;
		}
		return switch (e.kind) {
			case EBinOp(BOEq | BONotEq, l, r):
				var lIsP = switch (l.kind) { case ELocal(v): v.id == paramId; case _: false; };
				var rIsP = switch (r.kind) { case ELocal(v): v.id == paramId; case _: false; };
				var lIsN = switch (l.kind) { case EConst(ICNull): true; case _: false; };
				var rIsN = switch (r.kind) { case EConst(ICNull): true; case _: false; };
				(lIsP && rIsN) || (rIsP && lIsN) || isParamComparedWithNull(l, paramId) || isParamComparedWithNull(r, paramId);
			case EBinOp(_, l, r):
				isParamComparedWithNull(l, paramId) || isParamComparedWithNull(r, paramId);
			case EUnOp(_, _, operand) | EReturn(operand) | EThrow(operand) | EMeta(_, operand):
				operand != null && isParamComparedWithNull(operand, paramId);
			case EVar(_, init):
				init != null && isParamComparedWithNull(init, paramId);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (isParamComparedWithNull(stmts[i], paramId)) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, f):
				isParamComparedWithNull(c, paramId) || isParamComparedWithNull(t, paramId) || (f != null && isParamComparedWithNull(f, paramId));
			case EWhile(c, b, _):
				isParamComparedWithNull(c, paramId) || isParamComparedWithNull(b, paramId);
			case ECall(c, args):
				if (isParamComparedWithNull(c, paramId)) return true;
				var i = 0;
				while (i < args.length) {
					if (isParamComparedWithNull(args[i], paramId)) return true;
					i = i + 1;
				}
				false;
			case EField(t, _, _):
				isParamComparedWithNull(t, paramId);
			case ESwitch(subj, cases, def, _):
				if (isParamComparedWithNull(subj, paramId)) return true;
				var ci = 0;
				while (ci < cases.length) {
					if (isParamComparedWithNull(cases[ci].body, paramId)) return true;
					ci = ci + 1;
				}
				def != null && isParamComparedWithNull(def, paramId);
			case _:
				false;
		};
	}

	function isParamUsedAsCallArgOutsideGuard(e:IrExpr, paramId:Int):Bool {
		if (e == null) {
			return false;
		}
		return switch (e.kind) {
			case EIf(cond, thenB, elseB):
				var isNotNullGuard = switch (cond.kind) {
					case EBinOp(BONotEq, l, r):
						var lp = switch (l.kind) { case ELocal(v): v.id == paramId; case _: false; };
						var rn = switch (r.kind) { case EConst(ICNull): true; case _: false; };
						lp && rn;
					case _: false;
				};
				if (isNotNullGuard) {
					elseB != null && isParamUsedAsCallArgOutsideGuard(elseB, paramId);
				} else {
					isParamUsedAsCallArgOutsideGuard(cond, paramId)
						|| isParamUsedAsCallArgOutsideGuard(thenB, paramId)
						|| (elseB != null && isParamUsedAsCallArgOutsideGuard(elseB, paramId));
				}
			case ECall(callee, args):
				var i = 0;
				while (i < args.length) {
					switch (args[i].kind) {
						case ELocal(v) if (v.id == paramId): return true;
						case _:
					}
					if (isParamUsedAsCallArgOutsideGuard(args[i], paramId)) return true;
					i = i + 1;
				}
				isParamUsedAsCallArgOutsideGuard(callee, paramId);
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					switch (args[i].kind) {
						case ELocal(v) if (v.id == paramId): return true;
						case _:
					}
					if (isParamUsedAsCallArgOutsideGuard(args[i], paramId)) return true;
					i = i + 1;
				}
				false;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (isParamUsedAsCallArgOutsideGuard(stmts[i], paramId)) return true;
					i = i + 1;
				}
				false;
			case EVar(_, init):
				init != null && isParamUsedAsCallArgOutsideGuard(init, paramId);
			case EReturn(v) | EThrow(v) | EUnOp(_, _, v) | EMeta(_, v):
				v != null && isParamUsedAsCallArgOutsideGuard(v, paramId);
			case EBinOp(_, l, r):
				isParamUsedAsCallArgOutsideGuard(l, paramId) || isParamUsedAsCallArgOutsideGuard(r, paramId);
			case EWhile(c, b, _):
				isParamUsedAsCallArgOutsideGuard(c, paramId) || isParamUsedAsCallArgOutsideGuard(b, paramId);
			case ERangeFor(_, _, _, b):
				isParamUsedAsCallArgOutsideGuard(b, paramId);
			case ESwitch(subj, cases, def, _):
				if (isParamUsedAsCallArgOutsideGuard(subj, paramId)) return true;
				var ci = 0;
				while (ci < cases.length) {
					if (isParamUsedAsCallArgOutsideGuard(cases[ci].body, paramId)) return true;
					ci = ci + 1;
				}
				def != null && isParamUsedAsCallArgOutsideGuard(def, paramId);
			case _:
				false;
		};
	}

	function constructorParamList(
		cls:IrClassDecl,
		f:IrField,
		func:IrFunc,
		formalFields:Array<{paramName:String, fieldName:String}>
	):String {
		var defaults = defaultArgs != null ? defaultArgs.findDefaults(cls.fullName, f.name) : null;
		var required:Array<String> = [];
		var optional:Array<String> = [];
		var optionalStarted = false;
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			if (!optionalStarted && isTrailingOptionalGroup(cls, f, func, i)) {
				optionalStarted = true;
			}
			var formal = findFormalField(formalFields, a.name);
			var defVal = (defaults != null && i < defaults.length) ? renderDefaultArg(defaults[i]) : null;
			var part = "";
			if (formal != null) {
				part = "this." + formal + (optionalStarted && defVal != null ? " = " + defVal : "");
			} else if (optionalStarted) {
				var tyText = types.of(a.ty);
				if (defVal != null) {
					var baseTy = StringTools.endsWith(tyText, "?") ? tyText.substr(0, tyText.length - 1) : tyText;
					part = baseTy + " " + exprHooks.parameterName(a, a.name) + " = " + defVal;
				} else {
					part = DartType.wrapOptional(tyText) + " " + exprHooks.parameterName(a, a.name);
				}
			} else {
				part = types.of(a.ty) + " " + exprHooks.parameterName(a, a.name);
			}
			if (optionalStarted) {
				optional.push(part);
			} else {
				required.push(part);
			}
			i = i + 1;
		}
		var groups = required.copy();
		if (optional.length > 0) {
			groups.push("[" + optional.join(", ") + "]");
		}
		return groups.join(", ");
	}

	function renderDefaultArg(v:Null<brbr.passes.DefaultArgPass.DefaultArgValue>):Null<String> {
		if (v == null) {
			return null;
		}
		return switch (v) {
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
				head + "." + dartSafeName(lowerFirst(ctorName));
			case DAVNull: null;
		};
	}

	function isTrailingOptionalGroup(cls:IrClassDecl, f:IrField, func:IrFunc, fromIndex:Int):Bool {
		var defaults = defaultArgs != null ? defaultArgs.findDefaults(cls.fullName, f.name) : null;
		var i = fromIndex;
		while (i < func.args.length) {
			var hasDefault = defaults != null && i < defaults.length && defaults[i] != null;
			if (!hasDefault && !DartType.isNullableType(func.args[i].ty)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function resultReturnType(t:Null<IrType>):String {
		return types.of(t);
	}

	function constValFloatInit(init:IrExpr, fieldType:IrType):String {
		var text = exprHooks.rawExpression(init);
		if (DartType.isIntType(init.ty, view.symtab) && DartType.isFloatType(fieldType, view.symtab)) {
			return exprHooks.intToFloatText(text);
		}
		return text;
	}

	// ------------------------------------------------------------------
	// Naming & utility helpers
	// ------------------------------------------------------------------

	public static function builtinValueName(name:String):String {
		return builtinTypeNames.indexOf(name) >= 0 ? name + "Value" : name;
	}

	public static function hasBirMeta(meta:Array<bir.IrAst.IrMetaEntry>, name:String):Bool {
		return IrView.hasMeta(meta, name) || IrView.hasMeta(meta, ":" + name);
	}

	public static function dartMemberName(field:IrField):String {
		var base = field.name == "hashCode" ? "hashCodeValue" : builtinValueName(field.name);
		var isAccessor = StringTools.startsWith(field.name, "get_") || StringTools.startsWith(field.name, "set_");
		return field.isPublic || isAccessor || hasBirMeta(field.meta, "allow") ? dartSafeName(base) : "_" + base;
	}

	public static function dartInterfaceMemberName(field:IrField):String {
		var base = field.name == "hashCode" ? "hashCodeValue" : builtinValueName(field.name);
		return dartSafeName(base);
	}

	public static function constructClassName(enumName:String, constructName:String):String {
		return enumName + upperFirst(constructName);
	}

	public static function lowerFirst(s:String):String {
		if (s.length == 0) {
			return s;
		}
		return s.charAt(0).toLowerCase() + s.substr(1);
	}

	public static function upperFirst(s:String):String {
		if (s.length == 0) {
			return s;
		}
		return s.charAt(0).toUpperCase() + s.substr(1);
	}

	public static function dartSafeName(name:String):String {
		return dartKeywords.indexOf(name) >= 0 ? name + "_" : name;
	}

	public static function snakeCase(s:String):String {
		return DartImports.snakeCase(s);
	}

	function dartExtensionName(receiverType:String):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < receiverType.length) {
			var c = receiverType.charCodeAt(i);
			if ((c >= "A".code && c <= "Z".code)
				|| (c >= "a".code && c <= "z".code)
				|| (c >= "0".code && c <= "9".code)
				|| c == "_".code) {
				buf.addChar(c);
			}
			i = i + 1;
		}
		return buf.toString() + "Extension";
	}

	function qualifiedRef(moduleName:String, name:String):String {
		var prefix = imports.value(moduleName, name);
		return prefix.length > 0 ? prefix + "." + name : name;
	}

	function runtimeBoringException():String {
		var prefix = imports.runtimePrefix();
		return prefix.length > 0 ? prefix + ".BoringException" : "BoringException";
	}

	function runtimeHaxeFloatHashBits():String {
		imports.runtime("haxeFloatHashBits");
		var prefix = imports.runtimePrefix();
		return prefix.length > 0 ? prefix + ".haxeFloatHashBits" : "haxeFloatHashBits";
	}

	function classParamsOf(cls:IrClassDecl):String {
		if (cls.typeParams.length == 0) {
			return "";
		}
		var names:Array<String> = [];
		var i = 0;
		while (i < cls.typeParams.length) {
			names.push(cls.typeParams[i].name);
			i = i + 1;
		}
		return "<" + names.join(", ") + ">";
	}

	function collectMethodTypeParams(cls:IrClassDecl, func:IrFunc):Array<String> {
		var skip:Array<String> = [];
		var i = 0;
		while (i < cls.typeParams.length) {
			skip.push(cls.typeParams[i].name);
			i = i + 1;
		}
		var found:Array<String> = [];
		collectTypeParamsInto(func.retTy, skip, found);
		var j = 0;
		while (j < func.args.length) {
			collectTypeParamsInto(func.args[j].ty, skip, found);
			j = j + 1;
		}
		return found;
	}

	function collectTypeParamsInto(t:Null<IrType>, skip:Array<String>, found:Array<String>):Void {
		if (t == null) {
			return;
		}
		switch (IrQueries.follow(t, view.symtab)) {
			case TParam(info):
				if (skip.indexOf(info.name) < 0 && found.indexOf(info.name) < 0) {
					found.push(info.name);
				}
			case TNull(inner):
				collectTypeParamsInto(inner, skip, found);
			case TAbstract(_, params, _) | TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TTypedef(_, _, params, _):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsInto(params[i], skip, found);
					i = i + 1;
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					collectTypeParamsInto(args[i].ty, skip, found);
					i = i + 1;
				}
				collectTypeParamsInto(ret, skip, found);
			case TTypeRef(target):
				collectTypeParamsInto(target, skip, found);
			case _:
		}
	}

	function collectClassMembers(cls:IrClassDecl, varFields:Array<DartVarEntry>, funcFields:Array<DartMethodEntry>):Void {
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(func):
					funcFields.push({field: cls.ctor, func: func});
				case IFKVar(_, _):
			}
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			switch (f.kind) {
				case IFKVar(_, _):
					varFields.push({field: f, isStatic: false});
				case IFKMethod(func):
					funcFields.push({field: f, func: func});
			}
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			switch (sf.kind) {
				case IFKVar(_, _):
					varFields.push({field: sf, isStatic: true});
				case IFKMethod(func):
					funcFields.push({field: sf, func: func});
			}
			si = si + 1;
		}
	}

	function claimTopLevel(name:String):String {
		if (topLevelNames.indexOf(name) >= 0) {
			ctx.error("top-level name " + name + " is claimed twice in " + imports.selfModule);
		} else {
			topLevelNames.push(name);
		}
		return name;
	}

	function renderDataTableElements(table:IrDataTable):String {
		var elems = table.intValues;
		var formatted:Array<String> = [];
		var i = 0;
		while (i < elems.length) {
			var x = elems[i];
			formatted.push((x >= 0 && x <= 9) ? Std.string(x) : "0x" + StringTools.hex(x).toLowerCase());
			i = i + 1;
		}
		var chunks:Array<String> = [];
		var idx = 0;
		while (idx < formatted.length) {
			var end = idx + 8;
			if (end > formatted.length) {
				end = formatted.length;
			}
			chunks.push("\n    " + formatted.slice(idx, end).join(", "));
			idx = end;
		}
		return chunks.join(",") + "\n  ";
	}

	function interfaceGetterOnlyProperty(cls:IrClassDecl, f:IrField):Null<IrField> {
		if (f.isStatic || !StringTools.startsWith(f.name, "get_")) {
			return null;
		}
		var propName = f.name.substring(4);
		var cf = findInstanceField(cls, propName);
		return (cf != null && isGetterOnlyProperty(cf)) ? cf : null;
	}

	function isStructKeyCandidate(fields:Array<IrAnonField>):Bool {
		var i = 0;
		while (i < fields.length) {
			if (!isFieldKeyCandidate(fields[i].ty)) {
				return false;
			}
			i = i + 1;
		}
		return fields.length > 0;
	}

	function isFieldKeyCandidate(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, view.symtab)) {
			case TInt(_), TBool, TString: true;
			case TTypedef(_, _, _, _): true;
			case _: false;
		};
	}

	static function isNullLiteralExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICNull): true;
			case _: false;
		};
	}

	static function hasThrowingBody(func:IrFunc):Bool {
		if (func.body == null) {
			return false;
		}
		return exprHasThrow(func.body);
	}

	static function exprHasThrow(e:IrExpr):Bool {
		return switch (e.kind) {
			case EThrow(_): true;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasThrow(stmts[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EIf(cond, t, el):
				exprHasThrow(cond) || exprHasThrow(t) || (el != null && exprHasThrow(el));
			case EWhile(cond, body, _):
				exprHasThrow(cond) || exprHasThrow(body);
			case ESwitch(subj, cases, def, _):
				if (exprHasThrow(subj) || (def != null && exprHasThrow(def))) {
					return true;
				}
				var i = 0;
				while (i < cases.length) {
					if (exprHasThrow(cases[i].body)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case ETry(body, catches):
				if (exprHasThrow(body)) {
					return true;
				}
				var i = 0;
				while (i < catches.length) {
					if (exprHasThrow(catches[i].body)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case _: false;
		};
	}

	static function isMarkedStatic(f:IrField):Bool {
		return hasBirMeta(f.meta, "topLevel") || hasBirMeta(f.meta, "extension");
	}

	static function isTopLevelStatic(f:IrField):Bool {
		return hasBirMeta(f.meta, "topLevel");
	}

	static function isInlineHelper(f:IrField):Bool {
		return hasBirMeta(f.meta, "inline");
	}

	static function isGetterOnlyProperty(f:IrField):Bool {
		return hasBirMeta(f.meta, "getterOnly");
	}

	static function isDataTableField(f:IrField):Bool {
		return hasBirMeta(f.meta, "dataTable");
	}

	static function isFunctionType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TFn(_, _): true;
			case _: false;
		};
	}

	static function flattenStatics(cls:IrClassDecl):Bool {
		var dot = cls.fullName.lastIndexOf(".");
		var modName = dot < 0 ? cls.fullName : cls.fullName.substr(0, dot);
		return !DartImports.isResidentModule(modName);
	}

	static function isStaticsOnly(vars:Array<DartVarEntry>, funcs:Array<DartMethodEntry>):Bool {
		var i = 0;
		while (i < vars.length) {
			if (!vars[i].isStatic) {
				return false;
			}
			i = i + 1;
		}
		var j = 0;
		while (j < funcs.length) {
			if (!funcs[j].field.isStatic) {
				return false;
			}
			j = j + 1;
		}
		return true;
	}

	static function findInstanceField(cls:IrClassDecl, name:String):Null<IrField> {
		var i = 0;
		while (i < cls.fields.length) {
			if (cls.fields[i].name == name) {
				return cls.fields[i];
			}
			i = i + 1;
		}
		return null;
	}

	function findExtensionGroup(receiverType:String):Null<DartExtensionGroup> {
		var i = 0;
		while (i < extensionGroups.length) {
			if (extensionGroups[i].receiverType == receiverType) {
				return extensionGroups[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function findLocalExtGroup(
		groups:Array<{receiverType:String, funcs:Array<DartMethodEntry>}>,
		receiverType:String
	):Null<{receiverType:String, funcs:Array<DartMethodEntry>}> {
		var i = 0;
		while (i < groups.length) {
			if (groups[i].receiverType == receiverType) {
				return groups[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function findFormalField(
		formals:Array<{paramName:String, fieldName:String}>,
		paramName:String
	):Null<String> {
		var i = 0;
		while (i < formals.length) {
			if (formals[i].paramName == paramName) {
				return formals[i].fieldName;
			}
			i = i + 1;
		}
		return null;
	}

	static function appendLines(dst:Array<String>, src:Array<String>):Void {
		var i = 0;
		while (i < src.length) {
			dst.push(src[i]);
			i = i + 1;
		}
	}

	static function sortStrings(items:Array<String>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b] > cur) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}
}
